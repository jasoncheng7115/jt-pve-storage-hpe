#!/usr/bin/perl
# Adverse conditions, against a real socket.
#
# Ported from jt-pve-storage-dellemc's t/12-adverse.t (commit c39f785), for
# the MSA client only.
#
# The fake user agent in t/09 checks request shape. It cannot tell you what
# happens when the thing on the other end is not a working array: a management
# interface that accepts the connection and then says nothing, one that closes
# mid-body, one that answers 200 with HTML because a proxy intercepted the
# request. Those are the states a storage array is actually found in, and the
# only outcome that matters for each is the same: fail, quickly, with
# something the operator can act on. Never hang.
#
# So this starts a real HTTP server that behaves badly on purpose.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

# State goes to a temporary directory unless the caller chose one. `make unit`
# sets PVE_HPE_STATE_DIR; a test run by hand with `prove` did not, and wrote a
# WWID record into the node's own /var/lib/pve-storage-hpe (0.5.0).
# t/11-imports.t checks that every test file carries this.
BEGIN {
    unless ($ENV{PVE_HPE_STATE_DIR}) {
        require File::Temp;
        my $d = File::Temp::tempdir(CLEANUP => 1);
        @ENV{qw(PVE_HPE_STATE_DIR PVE_HPE_RUN_DIR)} = ("$d/lib", "$d/run");
        mkdir $_ for @ENV{qw(PVE_HPE_STATE_DIR PVE_HPE_RUN_DIR)};
    }
}

use Test::More;
use IO::Socket::INET;
use POSIX ();
use Time::HiRes qw(time);

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::HPE::MSA::API;

my $MSA = 'PVE::Storage::Custom::HPE::MSA::API';

my $LOGIN_OK = '{"status":[{"response-type":"Success","response-type-numeric":0,'
    . '"response":"0123456789abcdef0123456789abcdef","return-code":1}]}';
my $SHOW_OK = '{"status":[{"response-type":"Success","response-type-numeric":0,'
    . '"response":"Command completed successfully.","return-code":0}],'
    . '"system":[{"system-name":"FAKE"}]}';

sub http {
    my ($status, $type, $body) = @_;
    return "HTTP/1.0 $status\r\nContent-Type: $type\r\n"
         . "Content-Length: " . length($body) . "\r\n\r\n$body";
}

# ---------------------------------------------------------------------------
# A server that misbehaves in a chosen way
# ---------------------------------------------------------------------------

# Returns ($port, $pid, $counter). The child serves one connection per accept.
# Logins are answered normally unless the mode is about the login; every other
# request gets what $mode says. Each non-login request line is written to the
# counter pipe, so a test can ask how many times a command was SENT.
sub start_server {
    my ($mode) = @_;

    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,
        Proto     => 'tcp',
        Listen    => 16,
        ReuseAddr => 1,
    ) or return;

    my $port = $listener->sockport;
    pipe(my $count_r, my $count_w) or return;

    my $pid = fork();
    return unless defined $pid;

    if ($pid == 0) {
        close($count_r);
        $count_w->autoflush(1);
        $SIG{ALRM} = sub { POSIX::_exit(0) };
        alarm(60);

        while (my $client = $listener->accept()) {
            $client->autoflush(1);

            my $request_line = <$client> // '';
            while (my $line = <$client>) {
                last if $line =~ /^\r?\n$/;
            }
            my ($path) = $request_line =~ m{^GET (\S+)};
            $path //= '';

            if ($path =~ m{/api/login}) {
                if ($mode eq 'refused_login') {
                    # What a wrong password looks like here: 200, and an
                    # Error status object with no key in it.
                    print $client http('200 OK', 'application/json',
                        '{"status":[{"response-type":"Error","response-type-numeric":1,'
                      . '"response":"Authentication Unsuccessful","return-code":2}]}');
                } elsif ($mode eq 'unauthorized') {
                    print $client http('401 Unauthorized', 'text/plain', 'no');
                } elsif ($mode eq 'no_key') {
                    print $client http('200 OK', 'application/json',
                        '{"status":[{"response-type":"Success","response-type-numeric":0,'
                      . '"response":"Command completed successfully.","return-code":1}]}');
                } else {
                    print $client http('200 OK', 'application/json', $LOGIN_OK);
                }
                close($client);
                next;
            }

            if ($path =~ m{/api/exit}) {
                print $client http('200 OK', 'application/json', '{}');
                close($client);
                next;
            }

            print $count_w "$path\n";

            if ($mode eq 'silent') {
                sleep 60;
            } elsif ($mode eq 'truncated') {
                print $client "HTTP/1.0 200 OK\r\n"
                    . "Content-Type: application/json\r\n"
                    . "Content-Length: 400\r\n\r\n"
                    . '{"volumes":[{"volume-name":"pve-';
            } elsif ($mode eq 'html') {
                print $client http('200 OK', 'text/html',
                    '<html><body>Authentication portal</body></html>');
            } elsif ($mode eq 'empty') {
                # Close without writing a byte.
            } elsif ($mode eq 'server_error') {
                print $client http('500 Internal Server Error', 'text/plain', 'oops');
            } elsif ($mode eq 'refused_login' || $mode eq 'unauthorized'
                     || $mode eq 'no_key') {
                print $client http('200 OK', 'application/json', $SHOW_OK);
            }

            close($client);
        }

        POSIX::_exit(0);
    }

    close($count_w);
    close($listener);
    return ($port, $pid, $count_r);
}

sub stop_server {
    my ($pid, $count_r) = @_;
    return () unless $pid;

    kill('KILL', $pid);
    waitpid($pid, 0);

    my @sent;
    if ($count_r) {
        # The writer is gone, so this reads to EOF and cannot block.
        while (my $line = <$count_r>) { chomp $line; push @sent, $line }
        close($count_r);
    }
    return @sent;
}

sub msa_on {
    my ($port, %args) = @_;
    return $MSA->new(
        portal   => '127.0.0.1',
        port     => $port,
        scheme   => 'http',
        username => 'manage',
        password => 'secret',
        storeid  => 'msa1',
        type     => 'hpemsa',
        timeout  => $args{timeout} // 3,
        retries  => $args{retries} // 1,
        retry_delay => 0,
        %args,
    );
}

# Run $code and return (elapsed_seconds, error_or_undef). Fails the test if it
# takes longer than $limit — a hang is the one outcome that is never
# acceptable, whatever the array is doing.
sub timed_failure {
    my ($code, $limit, $name) = @_;

    my $started = time();
    my $ok = eval { $code->(); 1 };
    my $err = $@;
    my $elapsed = time() - $started;

    ok(!$ok, "$name: fails rather than returning something made up");
    cmp_ok($elapsed, '<', $limit, "$name: gives up within ${limit}s (took "
        . sprintf('%.1f', $elapsed) . "s)");

    return ($elapsed, $err);
}

# ---------------------------------------------------------------------------
# The array accepts the connection and then says nothing
#
# What a management controller looks like when it is overloaded rather than
# down, and the case a plain TCP check cannot detect.
# ---------------------------------------------------------------------------

{
    my ($port, $pid, $count) = start_server('silent');

    SKIP: {
        skip 'cannot start a local server', 4 unless $port;

        my $api = msa_on($port, timeout => 2);
        my ($elapsed, $err) = timed_failure(
            sub { $api->system_get() }, 10, 'a silent array');

        like($err // '', qr/msa1|hpemsa/, 'the error names the storage it belongs to');
        unlike($err // '', qr/at \S+ line \d+/,
            'and does not carry a Perl file and line number');

        stop_server($pid, $count);
    }
}

# ---------------------------------------------------------------------------
# The response stops mid-body
# ---------------------------------------------------------------------------

{
    my ($port, $pid, $count) = start_server('truncated');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = msa_on($port);
        my ($elapsed, $err) = timed_failure(
            sub { $api->volume_list('pve-msa1-') }, 15, 'a truncated response');

        # Half a JSON object must never be read as "no volumes": the orphan
        # reaper would take that as every volume having been deleted.
        ok(defined $err && length $err, 'the failure is reported, not swallowed');

        stop_server($pid, $count);
    }
}

# ---------------------------------------------------------------------------
# Something answers 200 with HTML
#
# A captive portal, a proxy, or the wrong port.
# ---------------------------------------------------------------------------

{
    my ($port, $pid, $count) = start_server('html');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = msa_on($port);
        my ($elapsed, $err) = timed_failure(
            sub { $api->system_get() }, 15, 'an HTML response');

        like($err // '', qr/JSON/i, 'and says what was wrong with it');

        stop_server($pid, $count);
    }
}

# ---------------------------------------------------------------------------
# The connection is closed without a response at all
# ---------------------------------------------------------------------------

{
    my ($port, $pid, $count) = start_server('empty');

    SKIP: {
        skip 'cannot start a local server', 2 unless $port;

        my $api = msa_on($port);
        timed_failure(sub { $api->system_get() }, 15, 'a closed connection');

        stop_server($pid, $count);
    }
}

# ---------------------------------------------------------------------------
# Credentials the array keeps refusing
#
# A retry cannot fix a wrong password, and hammering an array with logins is
# how an account gets locked out. The MSA refuses with HTTP 200 and an Error
# status; a proxy in front of it might use 401. Both must fail, quickly, and
# point at the credentials.
# ---------------------------------------------------------------------------

for my $mode ('refused_login', 'unauthorized') {
    my ($port, $pid, $count) = start_server($mode);

    SKIP: {
        skip 'cannot start a local server', 4 unless $port;

        my $api = msa_on($port, retries => 3);
        my ($elapsed, $err) = timed_failure(
            sub { $api->system_get() }, 20, "refused credentials ($mode)");

        like($err // '', qr/authentication|credential|hpe-username/i,
            "$mode: the message points at the credentials");

        my @sent = stop_server($pid, $count);
        is(scalar(@sent), 0, "$mode: and no command was sent without a session");
    }
}

# ---------------------------------------------------------------------------
# A login that succeeds but hands back no session key
# ---------------------------------------------------------------------------

{
    my ($port, $pid, $count) = start_server('no_key');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = msa_on($port);
        my ($elapsed, $err) = timed_failure(
            sub { $api->system_get() }, 15, 'a login with no session key');

        like($err // '', qr/session key|authentication/i,
            'and says there was no session key');

        stop_server($pid, $count);
    }
}

# ---------------------------------------------------------------------------
# A command that changes something is sent ONCE
#
# Every MSA command is a GET, the ones that create, delete and expand too, so
# the HTTP method cannot tell the transport which requests are safe to repeat.
# A 5xx or a timeout is not proof the command did not run, and 'expand volume
# size <delta>' is additive: run twice, the volume grows twice. A 'show' is
# safe to repeat, and still is.
# ---------------------------------------------------------------------------

{
    my ($port, $pid, $count) = start_server('server_error');

    SKIP: {
        skip 'cannot start a local server', 5 unless $port;

        my $api = msa_on($port, retries => 3);

        my $ok = eval {
            $api->volume_expand('pve-msa1-100-d0', 2 * 1024 ** 3,
                current_size => 1024 ** 3);
            1;
        };
        ok(!$ok, 'an expand answered with 5xx is reported as a failure');

        $ok = eval { $api->volume_create('pve-msa1-101-d0', 1024 ** 3, pool => 'A'); 1 };
        ok(!$ok, 'and so is a create');

        eval { $api->system_get() };

        my @sent = stop_server($pid, $count);
        is(scalar(grep { m{/api/expand/volume/} } @sent), 1,
            'the expand was sent exactly once, never retried')
            or diag(join("\n", @sent));
        is(scalar(grep { m{/api/create/volume/} } @sent), 1,
            'the create was sent exactly once');
        is(scalar(grep { m{/api/show/system} } @sent), 3,
            'a show is still retried, up to the configured attempts');
    }
}

{
    # The same over a timeout: the command reached the array and no answer
    # came back, which is exactly when it may have run.
    my ($port, $pid, $count) = start_server('silent');

    SKIP: {
        skip 'cannot start a local server', 2 unless $port;

        my $api = msa_on($port, retries => 3, timeout => 1);
        ok(!eval { $api->snapshot_create('pve-msa1-100-d0', 'abcdefgh-x'); 1 },
            'a snapshot create that timed out is a failure');

        my @sent = stop_server($pid, $count);
        is(scalar(grep { m{/api/create/snapshots/} } @sent), 1,
            '... and was sent once, not once per attempt');
    }
}

# ---------------------------------------------------------------------------
# HTTP 200 is not success
# ---------------------------------------------------------------------------

{
    my $api = $MSA->new(
        portal => '127.0.0.1', username => 'u', password => 'p',
        storeid => 'msa1', type => 'hpemsa',
    );

    is($api->_status_ok({ 'response-type' => 'Error', 'return-code' => -10058 }), 0,
        'an error status is a failure however the HTTP code looked');
    is($api->_status_ok({ 'response-type' => 'Success', 'return-code' => 0 }), 1,
        'and a success status is a success');
    is($api->_status_ok({ 'return-code' => 1 }), 1,
        'return code 1 is what login answers with on the ME');
    is($api->_status_ok({ 'return-code' => 2 }), 0,
        'anything else is a failure even without a response type');
    is($api->_status_ok({}), 1,
        'a reply with no status object at all is not treated as an error');
}

# ---------------------------------------------------------------------------
# A portal that is simply not there
#
# The TCP pre-check exists so that a node cabled to only half the array's
# ports does not spend 30s discovery plus 60s login on each unreachable one.
# ---------------------------------------------------------------------------

{
    require PVE::Storage::Custom::HPE::Common::ISCSI;

    my $probe = \&PVE::Storage::Custom::HPE::Common::ISCSI::probe_portal;

    # RFC 5737 documentation address: routed nowhere.
    my $started = time();
    my $reachable = $probe->('192.0.2.1', 3260, timeout => 2);
    my $elapsed = time() - $started;

    is($reachable, 0, 'an unreachable portal is reported unreachable');
    cmp_ok($elapsed, '<', 5,
        'within the probe timeout, not the iscsiadm one (took '
        . sprintf('%.1f', $elapsed) . 's)');

    is($probe->('192.0.2.1', 3260, timeout => 0), 1,
        'a timeout of 0 disables the pre-check, as documented');
}

done_testing();

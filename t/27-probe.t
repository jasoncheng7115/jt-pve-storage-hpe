#!/usr/bin/perl
# pve-hpe-api-probe: read-only, against both refusing fakes.
#
# The tool exists to be run against a production array by someone who
# agreed to a read-only look, so the property that matters most is the one
# tested first: every write method of both API classes, called on the
# probe's client, dies with nothing sent. The fake Nimble logs every request;
# the fake MSA's volumes, maps and sessions are compared before and after.
#
# Then: the captures, the plugin view, the session given back, no credential
# in any file written (including the login hash, which the transport's own
# error text carries when a login is refused), numbers kept as numbers, the
# node view against a fake /sys, and the command line with every option
# passed rather than read out of --help.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use IPC::Open2;
use POSIX ();

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI;
           require LWP::Protocol::https; 1 }
        or plan skip_all => 'libwww-perl with https, libjson-perl or liburi-perl is missing';

    # State goes to a test directory, never the node's own (CLAUDE.md).
    # Each one on its own: `make unit` sets the first two and not the third.
    # PVE_HPE_PRIV_DIR stands in for /etc/pve/priv/storage, the CLUSTER file
    # system: a test of 0.8.0 wrote a host file there before this existed.
    my $d;
    for my $var (qw(PVE_HPE_STATE_DIR PVE_HPE_RUN_DIR PVE_HPE_PRIV_DIR)) {
        next if $ENV{$var};
        require File::Temp;
        $d //= File::Temp::tempdir(CLEANUP => 1);
        $ENV{$var} = "$d/$var";
        mkdir $ENV{$var};
    }
}

use JSON;
use Digest::SHA qw(sha256_hex);
use PVE::Storage::Custom::HPE::Probe;

my $PR = 'PVE::Storage::Custom::HPE::Probe';

for my $tool ('python3', 'openssl', 'tar') {
    plan skip_all => "$tool is not installed"
        unless grep { -x "$_/$tool" } split /:/, ($ENV{PATH} // '');
}

# ---------------------------------------------------------------------------
# The fakes
# ---------------------------------------------------------------------------

my $dir  = tempdir(CLEANUP => 1);
my $cert = "$dir/fake.pem";
system("openssl req -x509 -newkey rsa:2048 -keyout $cert -out $cert"
              . " -days 1 -nodes -subj /CN=127.0.0.1 2>/dev/null") == 0
    or BAIL_OUT('openssl could not make a certificate');

my %PID;
sub start_fake {
    my ($script) = @_;
    my ($out, $in);
    my $pid = open2($out, $in, 'python3', $script, '--port', '0', '--cert', $cert);
    my $ready = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm(15);
        my $line = <$out>;
        alarm(0);
        $line;
    };
    alarm(0);
    my ($port) = ($ready // '') =~ /^READY (\d+)/;
    BAIL_OUT("$script did not start") unless $port;
    $PID{$script} = $pid;
    return $port;
}

END {
    local $?;
    for my $pid (values %PID) {
        kill('TERM', $pid);
        for (1 .. 20) { last if waitpid($pid, POSIX::WNOHANG()) == $pid; select(undef, undef, undef, 0.1) }
        kill('KILL', $pid);
        waitpid($pid, POSIX::WNOHANG());
    }
}

my $MSA = start_fake('t/fake/msa.py');
my $NIM = start_fake('t/fake/nimble.py');

my $UA = LWP::UserAgent->new(timeout => 5, ssl_opts => {
    verify_hostname => 0, SSL_verify_mode => 0 });

sub fake_state {
    my ($port) = @_;
    my $r = $UA->get("https://127.0.0.1:$port/fake/state");
    die "fake state: " . $r->status_line unless $r->is_success;
    return decode_json($r->decoded_content(charset => 'none'));
}

sub nimble_control {
    my (%c) = @_;
    my $r = $UA->post("https://127.0.0.1:$NIM/fake/control",
        'Content-Type' => 'application/json', Content => encode_json({ data => \%c }));
    die "control failed: " . $r->status_line . "\n" unless $r->is_success;
    return;
}

my %CRED = (
    msa    => { port => $MSA, username => 'manage', password => 'Abcd_1234' },
    nimble => { port => $NIM, username => 'admin',  password => 'Nimble_1234' },
);

sub client {
    my ($family) = @_;
    my $class = $family eq 'msa' ? 'PVE::Storage::Custom::HPE::Probe::MSA'
                                 : 'PVE::Storage::Custom::HPE::Probe::Nimble';
    return $class->new(portal => "127.0.0.1:$CRED{$family}{port}",
        username => $CRED{$family}{username}, password => $CRED{$family}{password},
        storeid => 'probe', retries => 1, timeout => 5,
        logger => sub { });
}

sub slurp {
    my ($f) = @_;
    open(my $fh, '<:raw', $f) or return undef;
    local $/;
    my $c = <$fh>;
    close($fh);
    return $c;
}

sub files_of {
    my ($d) = @_;
    opendir(my $dh, $d) or return ();
    my @f = sort grep { !/\A\./ } readdir($dh);
    closedir($dh);
    return @f;
}

# ---------------------------------------------------------------------------
# 1. Read-only: every write method dies with nothing sent
# ---------------------------------------------------------------------------

# Each write needs a real object to act on: most of them look the object up
# first, and a write refused because its volume does not exist proves
# nothing about the guard. The objects are made with the plugin's ordinary
# client; the probe's client is then asked to change them.

my $PIQN  = 'iqn.1993-08.org.debian:01:probe';
my $PIQN2 = 'iqn.1993-08.org.debian:01:probe2';

{
    require PVE::Storage::Custom::HPE::MSA::API;
    my $api = PVE::Storage::Custom::HPE::MSA::API->new(portal => "127.0.0.1:$MSA",
        username => 'manage', password => 'Abcd_1234', storeid => 'setup',
        retries => 1, timeout => 5, logger => sub { });
    $api->volume_create('probe-x', 1024 ** 3, pool => 'A');
    $api->host_create('probe-h', [ $PIQN ]);
    $api->volume_map('probe-x', 'probe-h', lun => 3);
    $api->_logout();

    my $before = fake_state($MSA);
    ok(exists $before->{volumes}{'probe-x'}, 'msa: the volume the writes are aimed at exists');
    my $c = client('msa');

    # A read works, and opens a session.
    ok(eval { $c->system_get(); 1 }, 'msa: a read goes through the probe client')
        or diag($@);

    for my $call (
        [ volume_create => sub { $c->volume_create('probe-y', 1024 ** 3, pool => 'A') } ],
        [ volume_delete => sub { $c->volume_delete('probe-x') } ],
        [ volume_expand => sub { $c->volume_expand('probe-x', 2 * 1024 ** 3) } ],
        [ volume_map    => sub { $c->volume_map('probe-x', 'probe-h', lun => 4) } ],
        [ volume_unmap  => sub { $c->volume_unmap('probe-x', 'probe-h') } ],
        [ host_create   => sub { $c->host_create('probe-h2', [ $PIQN2 ]) } ],
        [ snapshot_create => sub { $c->snapshot_create('probe-x', 'probe-s') } ],
        [ 'a raw non-show command' => sub { $c->_request('GET', '/delete/volumes/probe-x') } ],
        [ 'a show path climbing out' => sub { $c->_request('GET', '/show/../delete/volumes/x') } ],
        [ 'a POST' => sub { $c->_request('POST', '/show/system', {}) } ],
        [ 'an exit outside logout' => sub { $c->_request('GET', '/exit') } ],
    ) {
        my ($name, $code) = @$call;
        my $ok = eval { $code->(); 1 };
        my $err = $@;
        ok(!$ok && $err =~ /read-only/, "msa: $name is refused by the read-only client")
            or diag($err || 'it succeeded');
    }

    $c->_logout();
    my $after = fake_state($MSA);
    is_deeply($after->{volumes}, $before->{volumes}, 'msa: the volumes are unchanged');
    is_deeply($after->{maps}, $before->{maps}, 'msa: the maps are unchanged');
    is_deeply($after->{hosts}, $before->{hosts}, 'msa: the hosts are unchanged');
    is($after->{sessions}, 0, 'msa: the session was given back');
}

{
    require PVE::Storage::Custom::HPE::Nimble::API;
    my $api = PVE::Storage::Custom::HPE::Nimble::API->new(portal => "127.0.0.1:$NIM",
        username => 'admin', password => 'Nimble_1234', storeid => 'setup',
        retries => 1, timeout => 5, logger => sub { });
    my $pool_id = '0a' . ('1' x 40);
    $api->volume_create('probe-x', 1024 ** 3, pool_id => $pool_id);
    $api->host_create('probe-h', [ $PIQN ], protocol => 'iscsi');
    $api->volume_map('probe-x', 'probe-h');
    my $vol = $api->volume_get_by_name('probe-x');
    my ($acr) = @{ $api->acr_list(vol_id => $vol->{id}) };
    ok($vol && $acr, 'nimble: the volume and the access record the writes are aimed at exist');
    $api->_logout();

    nimble_control(reset_log => 1);
    my $c = client('nimble');
    ok(eval { $c->group_settings(); 1 }, 'nimble: a read goes through the probe client')
        or diag($@);
    my $sid = $c->{_session}{id};

    for my $call (
        [ volume_create => sub { $c->volume_create('probe-y', 1024 ** 3, pool_id => $pool_id) } ],
        [ volume_delete => sub { $c->volume_delete('probe-x') } ],
        [ volume_set_online => sub { $c->volume_set_online('probe-x', 0) } ],
        [ volume_expand => sub { $c->volume_expand('probe-x', 2 * 1024 ** 3) } ],
        [ snapshot_create => sub { $c->snapshot_create('probe-x', 'probe-s') } ],
        [ volume_unmap => sub { $c->volume_unmap('probe-x', 'probe-h') } ],
        [ acr_delete => sub { $c->acr_delete($acr->{id}) } ],
        [ host_create => sub { $c->host_create('probe-h2', [ $PIQN2 ], protocol => 'iscsi') } ],
        [ 'a DELETE of the token outside logout' => sub { $c->_request('DELETE', "/tokens/$sid") } ],
        [ 'a DELETE of another token' => sub {
            local $c->{_logging_out} = 1;
            $c->_request('DELETE', '/tokens/' . ('9' x 42));
        } ],
        [ 'a PUT' => sub { $c->_request('PUT', '/groups/x', { data => {} }) } ],
        [ 'a login POST that is not one' => sub { $c->_request('POST', '/tokens', {}) } ],
    ) {
        my ($name, $code) = @$call;
        my $ok = eval { $code->(); 1 };
        my $err = $@;
        ok(!$ok && $err =~ /read-only/, "nimble: $name is refused by the read-only client")
            or diag($err || 'it succeeded');
    }

    $c->_logout();
    my $s = fake_state($NIM);
    my @writes = grep {
        $_->{method} ne 'GET'
        && !($_->{method} eq 'POST' && $_->{path} eq '/v1/tokens')
        && !($_->{method} eq 'DELETE' && $_->{path} =~ m{\A/v1/tokens/\w+\z})
    } @{ $s->{log} };
    is_deeply(\@writes, [], 'nimble: the fake received no request but reads, the login and the logout');
    ok((grep { $_->{method} eq 'DELETE' && $_->{path} eq "/v1/tokens/$sid" } @{ $s->{log} }),
        'nimble: the logout named this session\'s own token');
    my ($still) = grep { $_->{name} eq 'probe-x' } @{ $s->{volumes} };
    ok($still && $still->{online}, 'nimble: the volume is still there and still online');
    is($s->{sessions}, 0, 'nimble: the session was given back');
}

# ---------------------------------------------------------------------------
# 2. A whole run, each family
# ---------------------------------------------------------------------------

sub run_probe {
    my ($family, %extra) = @_;
    my @lines;
    my $out = "$dir/$family-" . (0 + keys %extra) . '-' . int(rand(1e9));
    my $r = eval {
        $PR->can('run')->(
            family   => $family,
            portal   => "127.0.0.1:$CRED{$family}{port}",
            username => $CRED{$family}{username},
            password => $CRED{$family}{password},
            output   => $out,
            timeout  => 5,
            version  => 'test',
            host     => 0,
            progress => sub { push @lines, $_[0] },
            %extra,
        );
    };
    return ($r, $@, $out, \@lines);
}

sub no_secret_in {
    my ($label, $d, @secrets) = @_;
    my @hit;
    for my $f (files_of($d)) {
        my $c = slurp("$d/$f") // next;
        for my $s (@secrets) {
            push @hit, "$f has '$s'" if index($c, $s) >= 0;
        }
    }
    is_deeply(\@hit, [], "$label: no credential in any file written");
    return;
}

{
    my $before = fake_state($MSA);
    my ($r, $err, $out) = run_probe('msa');
    ok($r && !$err, 'msa: the probe ran') or diag($err);
    my @files = files_of($out);
    for my $want (qw(index.json summary.txt plugin-view.json host-view.json
                     show_system.json show_pools.json show_volumes_details.json
                     show_maps.json show_ports_detail.json show_sessions.json)) {
        ok((grep { $_ eq $want } @files), "msa: $want written");
    }
    ok($r && $r->{archive} && -s $r->{archive}, 'msa: the archive was made');
    my $mode = (stat("$out/index.json"))[2] & 07777;
    is($mode, 0600, 'msa: files are 0600');
    is((stat($out))[2] & 07777, 0700, 'msa: the directory is 0700');

    my $view = decode_json(slurp("$out/plugin-view.json"));
    my %c = map { $_->{name} => $_ } @{ $view->{checks} };
    for my $name (qw(system pools capacity dp_plus snapshot_licence volumes
                     snapshots initiators hosts mappings iscsi_portals fc_ports)) {
        ok($c{$name} && !defined $c{$name}{error}, "msa: plugin view '$name' read")
            or diag(explain($c{$name}));
    }
    is_deeply($c{pools}{result}{names}, ['A', 'B'], 'msa: the pools the fake has');
    is_deeply($c{dp_plus}{result}, { A => 0, B => 1 }, 'msa: pool B is MSA-DP+');
    # A count written as "2" would hide what type the array sent.
    like(slurp("$out/plugin-view.json"), qr/"count" : 2\b/, 'msa: numbers stay numbers');
    ok(!exists $c{volumes}{result}{_wwids}, 'msa: the WWID map used by the host view is not written');

    my $index = decode_json(slurp("$out/index.json"));
    is($index->{logout}, 'sent', 'msa: the logout was sent');
    my $after = fake_state($MSA);
    is($after->{sessions}, 0, 'msa: no session left behind on the fake');
    is_deeply($after->{volumes}, $before->{volumes}, 'msa: a run leaves the volumes as they were');
    is_deeply($after->{maps}, $before->{maps}, 'msa: a run leaves the maps as they were');

    no_secret_in('msa', $out, 'Abcd_1234', sha256_hex('manage_Abcd_1234'));

    my ($r2, $err2) = run_probe('msa', output => $out);
    like($err2, qr/already exists/, 'msa: an existing output directory is refused');
    is_deeply([ files_of($out) ], \@files, 'msa: ...and nothing in it changed');
}

{
    # A refused login: the transport's message carries the login URL, and the
    # URL carries SHA-256 of user_password - password-equivalent.
    local $CRED{msa}{password} = 'Wrong_pass9';
    my ($r, $err, $out) = run_probe('msa');
    ok($r && !$err, 'msa wrong password: the run still finishes') or diag($err);
    ok($r && $r->{login_error}, 'msa wrong password: the login error is reported');
    like(slurp("$out/summary.txt") // '', qr/NO SESSION/, 'msa wrong password: summary says so');
    no_secret_in('msa wrong password', $out, 'Wrong_pass9', sha256_hex('manage_Wrong_pass9'));
}

{
    nimble_control(reset_log => 1);
    my ($r, $err, $out) = run_probe('nimble');
    ok($r && !$err, 'nimble: the probe ran') or diag($err);
    my @files = files_of($out);
    for my $want (qw(groups.json pools.json volumes.json initiator_groups.json
                     access_control_records.json not-found.json plugin-view.json)) {
        ok((grep { $_ eq $want } @files), "nimble: $want written");
    }
    my $index = decode_json(slurp("$out/index.json"));
    my ($nf) = grep { $_->{name} eq 'not-found' } @{ $index->{captures} };
    is($nf && $nf->{http}, 404, 'nimble: the not-found capture recorded its 404');

    my $view = decode_json(slurp("$out/plugin-view.json"));
    my %c = map { $_->{name} => $_ } @{ $view->{checks} };
    ok($c{group_settings} && $c{group_settings}{result}{group_target_enabled},
        'nimble: plugin view read the group settings');
    ok(ref($c{capacity}{result}) eq 'HASH' && keys %{ $c{capacity}{result} } >= 2,
        'nimble: capacity is read per pool, a failing pool beside a working one');
    ok(ref($c{iscsi_portals}{result}) eq 'ARRAY' && @{ $c{iscsi_portals}{result} },
        'nimble: plugin view found the iSCSI portals');

    my $s = fake_state($NIM);
    my @writes = grep {
        $_->{method} ne 'GET'
        && !($_->{method} eq 'POST' && $_->{path} eq '/v1/tokens')
        && !($_->{method} eq 'DELETE' && $_->{path} =~ m{\A/v1/tokens/\w+\z})
    } @{ $s->{log} };
    is_deeply(\@writes, [], 'nimble: a whole run sends nothing but reads, the login and the logout');
    ok((grep { $_->{path} eq '/versions' } @{ $s->{log} }),
        'nimble: /versions was asked at the root, beside /v1');
    is($s->{sessions}, 0, 'nimble: no session left behind');
    no_secret_in('nimble', $out, 'Nimble_1234');

    # A volume to read the snapshots of: the name filter and the snapshot
    # listing are added for it.
    my ($r2, $err2, $out2) = run_probe('nimble', volume => 'some-volume');
    ok($r2 && !$err2, 'nimble --volume: the probe ran') or diag($err2);
    my @f2 = files_of($out2);
    ok((grep { /\Asnapshots\./ } @f2) && (grep { /\Aname-filter-case\./ } @f2),
        'nimble --volume: the snapshot and name-filter captures were made');
}

# ---------------------------------------------------------------------------
# 3. Redaction
# ---------------------------------------------------------------------------

{
    my $redact = $PR->can('_redact');
    my $data = {
        data => [ {
            session_token => 'abcdefgh12345678',
            source_ip     => '192.0.2.44',
            v6            => 'fe80::1',
            when          => '12:34:56',
            wwpn          => '56:c9:ce:90:00:00:00:01',
            note          => 'token SeKrEt99 used',
            count         => 3,
            chap_secret   => 'x',
        } ],
    };
    my $r = $redact->($data, ['SeKrEt99'], 1);
    my $row = $r->{data}[0];
    is($row->{session_token}, 'REDACTED', 'redact: a session_token value');
    is($row->{chap_secret}, 'REDACTED', 'redact: a *_secret value');
    is($row->{source_ip}, 'REDACTED-ADDRESS', 'redact: an IPv4 address in a session listing');
    is($row->{v6}, 'REDACTED-ADDRESS', 'redact: an IPv6 address in a session listing');
    is($row->{when}, '12:34:56', 'redact: a time of day is not an address');
    is($row->{wwpn}, '56:c9:ce:90:00:00:00:01', 'redact: a WWPN is kept');
    is($row->{note}, 'token REDACTED used', 'redact: a known secret inside text');
    is(encode_json([$row->{count}]), '[3]', 'redact: a number stays a number');

    my $plain = $redact->({ ip => '192.0.2.44' }, [], 0);
    is($plain->{ip}, '192.0.2.44', 'redact: addresses outside session listings are kept (portals)');
}

{
    # An answer that echoes the credentials back. No fake does that by
    # itself, and without this every "no credential in any file" above would
    # pass whether or not anything was redacted.
    no warnings 'redefine';
    my $orig = \&PVE::Storage::Custom::HPE::Probe::_capture;
    my %seen;
    my $echo = sub {
        my $r = $orig->(@_);
        my ($client, $endpoint) = @_;
        if (defined $r->{bytes} && $endpoint eq '/show/system') {
            my $key = $client->{_session}{key} // '';
            $seen{key} = $key;
            $r->{bytes} = "<html>login manage/Abcd_1234 session $key</html>";
        }
        return $r;
    };

    {
        local *PVE::Storage::Custom::HPE::Probe::_capture = $echo;
        my ($r, $err, $out) = run_probe('msa');
        ok($r && !$err, 'echo: the run finishes') or diag($err);
        ok(length($seen{key} // '') >= 8, 'echo: the session key was put into an answer');
        like(slurp("$out/show_system.txt") // '', qr/login manage\/REDACTED session REDACTED/,
            'echo: password and session key replaced in a non-JSON answer');
        no_secret_in('echo', $out, 'Abcd_1234', $seen{key});
    }

    {
        # The final scan on its own: redaction switched off, the run must
        # refuse to leave the file behind.
        local *PVE::Storage::Custom::HPE::Probe::_capture = $echo;
        local *PVE::Storage::Custom::HPE::Probe::_redact_text = sub { $_[0] };
        my ($r, $err, $out) = run_probe('msa');
        like($err, qr/credential was found in .*show_system\.txt/,
            'leak scan: a credential left in a file stops the run');
        ok(!-e "$out/show_system.txt", 'leak scan: ...and the file is deleted');
        no_secret_in('leak scan', $out, 'Abcd_1234', $seen{key});
    }
}

# ---------------------------------------------------------------------------
# 4. The node's view, against a fake /sys
# ---------------------------------------------------------------------------

{
    my $root = "$dir/root";
    my $mk = sub {
        my ($path, $content) = @_;
        my $full = "$root$path";
        (my $d = $full) =~ s{/[^/]+\z}{};
        system('mkdir', '-p', $d) == 0 or die "mkdir $d";
        open(my $fh, '>', $full) or die "$full: $!";
        print {$fh} $content;
        close($fh);
    };
    my $dev = sub {
        my ($sd, $session, %f) = @_;
        my $target = "/sys/devices/platform/host9/session$session/target9:0:0/9:0:0:$session";
        $mk->("$target/$_", $f{$_}) for keys %f;
        system('mkdir', '-p', "$root/sys/block/$sd/holders") == 0 or die;
        symlink("$root$target", "$root/sys/block/$sd/device") or die "symlink: $!";
    };

    $dev->('sda', 3, vendor => "HPE     \n", model => "MSA 2070 SAN    \n",
           rev => "I210\n", wwid => "naa.600c0ff000aaaa000000000000000001\n");
    $dev->('sdb', 4, vendor => "NETAPP  \n", model => "LUN C-Mode      \n",
           wwid => "naa.600a0980000000000000000000000001\n");
    $dev->('sdc', 5, vendor => "HP      \n", model => "LOGICAL VOLUME  \n",
           wwid => "naa.600508b1000000000000000000000001\n");
    $dev->('sdd', 6, vendor => "Nimble  \n", model => "Server          \n",
           wwid => "eui.0000000000000000000000000000000a\n");
    $mk->('/sys/block/dm-0/dm/uuid', "mpath-3600c0ff000aaaa000000000000000001\n");
    $mk->('/sys/block/dm-0/dm/name', "3600c0ff000aaaa000000000000000001\n");
    symlink('../../dm-0', "$root/sys/block/sda/holders/dm-0") or die;

    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::Probe::get_session_states = sub {
        return [
            { session => 'session3', state => 'LOGGED_IN',
              target => "iqn.2015-11.com.hpe:storage.msa2070.x\n", portal => '192.0.2.11' },
            { session => 'session4', state => 'LOGGED_IN',
              target => 'iqn.1992-08.com.netapp:sn.other', portal => '192.0.2.99' },
        ];
    };
    local *PVE::Storage::Custom::HPE::Probe::get_fc_wwpns = sub { [] };
    local *PVE::Storage::Custom::HPE::Probe::get_initiator_name = sub { 'iqn.1993-08.org.debian:01:node' };

    my $view = {
        _wwids => { '3600c0ff000aaaa000000000000000001' => 'pve-msa1-100-d0' },
        _iqns  => [ 'iqn.2015-11.com.hpe:storage.msa2070.x',
                    'iqn.2015-11.com.hpe:storage.msa2070.other' ],
    };
    my $h = $PR->can('_host_view')->('msa', $view, sub { }, $root);
    my %d = map { $_->{dev} => $_ } @{ $h->{devices} };

    is_deeply([ sort keys %d ], [qw(sda sdc sdd)],
        'host view: HP, HPE and Nimble devices are recorded; the NetApp one is not');
    is($d{sda}{vendor}, 'HPE', 'host view: the vendor string, trimmed');
    is($d{sda}{model}, 'MSA 2070 SAN', 'host view: the model string, trimmed');
    is($d{sda}{gate}{msa}, 1, 'host view: the MSA device passes the msa gate');
    is($d{sda}{gate}{nimble}, 0, '...and not the nimble one');
    is($d{sdc}{gate}{msa}, 0, 'host view: an HP Smart Array volume passes no gate');
    is($d{sdd}{gate}{nimble}, 1, 'host view: the Nimble device passes the nimble gate');
    is($d{sda}{multipath_wwid}, '3600c0ff000aaaa000000000000000001', 'host view: the multipath WWID');
    is($d{sda}{array_volume}, 'pve-msa1-100-d0', 'host view: matched to the array volume by WWID');
    is($d{sda}{session}, 'session3', 'host view: the iSCSI session of the device');
    is($h->{array_volumes_seen_here}, 1, 'host view: one array volume is visible here');

    # Found on the node: a count came out of a whole run as "0". Asked of the
    # file a run writes, not of _host_view's return value, which was fine.
    my ($r, $err, $out) = run_probe('msa', host => 1, sysroot => $root);
    ok($r && !$err, 'host view through a whole run') or diag($err);
    my $raw = slurp("$out/host-view.json") // '';
    like($raw, qr/"vendor" : "HPE"/, 'host view file: the fake /sys was read');
    like($raw, qr/"array_volumes_seen_here" : \d/, 'host view file: a count is a JSON number');
    like($raw, qr/"array_volumes_with_wwid" : \d/, 'host view file: ...and so is the other');

    # The node's case: NO device at all. grep over an empty list returns a
    # string "0" in scalar context, where over a list with no match it
    # returns the number.
    system('mkdir', '-p', "$dir/emptyroot/sys/block") == 0 or die;
    ($r, $err, $out) = run_probe('msa', host => 1, sysroot => "$dir/emptyroot");
    $raw = slurp("$out/host-view.json") // '';
    like($raw, qr/"array_volumes_seen_here" : 0\b/,
        'host view file, no devices: the count is the number 0, not "0"');
    is_deeply([ map { $_->{session} } @{ $h->{iscsi_sessions} } ], ['session3'],
        'host view: another vendor\'s session is not recorded');
    is_deeply($h->{array_target_vs_kernel}, [
        { array_iqn => 'iqn.2015-11.com.hpe:storage.msa2070.x', session_with_exact_name => 1 },
        { array_iqn => 'iqn.2015-11.com.hpe:storage.msa2070.other', session_with_exact_name => 0 },
    ], 'host view: each array target name compared with the kernel\'s exactly');
    is($h->{this_node_iqn}, 'iqn.1993-08.org.debian:01:node', 'host view: this node\'s IQN');
}

# ---------------------------------------------------------------------------
# 5. The command line, every option passed
# ---------------------------------------------------------------------------

{
    my $bin = 'bin/pve-hpe-api-probe';
    my $pw = "$dir/pw";
    open(my $fh, '>', $pw) or die;
    print {$fh} "Abcd_1234\n";
    close($fh);

    my $cli = sub {
        my (@args) = @_;
        my $out = `$^X -Ilib $bin @args 2>&1 </dev/null`;
        return ($? >> 8, $out);
    };

    my ($rc, $out) = $cli->('--help');
    is($rc, 0, 'cli: --help exits 0');
    ($rc, $out) = $cli->('--version');
    like($out, qr/\Apve-hpe-api-probe \S+\n\z/, 'cli: --version');
    ($rc, $out) = $cli->('--portal', 'x', '--username', 'u');
    is($rc, 2, 'cli: a missing --family exits 2');
    ($rc, $out) = $cli->('--family', 'threepar', '--portal', 'x', '--username', 'u');
    is($rc, 2, 'cli: an unknown family exits 2');
    ($rc, $out) = $cli->('-f', 'msa', '-p', 'x', '-u', 'u', '--timeout', '0');
    is($rc, 2, 'cli: --timeout 0 is refused');
    ($rc, $out) = $cli->('-f', 'msa', '-p', 'x', '-u', 'u');
    like($out, qr/--password-file/, 'cli: no terminal and no --password-file says what to use');
    is($rc, 2, '...and exits 2');

    my $o = "$dir/cli-out";
    ($rc, $out) = $cli->('--family', 'msa', '--portal', '127.0.0.1', '--port', $MSA,
        '--username', 'manage', '--password-file', $pw, '--output', $o,
        '--no-host', '--timeout', '5');
    is($rc, 0, 'cli: a full run with every option exits 0') or diag($out);
    like($out, qr/Archive: \S+\.tar\.gz/, 'cli: the archive is named');
    my $h = decode_json(slurp("$o/host-view.json") // '{}');
    like($h->{skipped} // '', qr/no-host/, 'cli: --no-host skipped the node view');
    my $idx = decode_json(slurp("$o/index.json") // '{}');
    is($idx->{portal}, '127.0.0.1', 'cli: --portal reached the probe');
    ok(!(grep { defined $_->{error} } @{ $idx->{captures} // [1] }),
        'cli: --port reached the client (every capture answered)');
    no_secret_in('cli', $o, 'Abcd_1234');

    # The password file holds the MSA's password: the Nimble refuses it.
    ($rc, $out) = $cli->('-f', 'nimble', '-p', "127.0.0.1:$NIM", '-u', 'admin',
        '--password-file', $pw, '-o', "$dir/cli-bad", '--no-host');
    is($rc, 3, 'cli: a refused login exits 3') or diag($out);
    ok(-s "$dir/cli-bad/summary.txt", '...with the files written');

    # The fake's certificate is self-signed: verifying it must fail.
    open($fh, '>', $pw) or die;
    print {$fh} "Nimble_1234\n";
    close($fh);
    ($rc, $out) = $cli->('-f', 'nimble', '-p', "127.0.0.1:$NIM", '-u', 'admin',
        '--password-file', $pw, '-o', "$dir/cli-tls", '--no-host', '--verify-ssl');
    is($rc, 3, 'cli: --verify-ssl reached the client (a self-signed certificate is refused)')
        or diag($out);
    ($rc, $out) = $cli->('-f', 'nimble', '-p', "127.0.0.1:$NIM", '-u', 'admin',
        '--password-file', $pw, '-o', "$dir/cli-vol", '--no-host', '--volume', 'v1');
    is($rc, 0, 'cli: --volume run exits 0') or diag($out);
    my $vi = decode_json(slurp("$dir/cli-vol/index.json") // '{}');
    is($vi->{snapshot_volume}, 'v1', 'cli: --volume reached the probe');
}

done_testing();

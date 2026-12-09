#!/usr/bin/perl
# HPE Nimble / Alletra 5000-6000 REST client (Nimble::API), against a stub
# user agent.
#
# The request SHAPES, and the places where this family fails silently if
# they are wrong (spec chapter 13): a write sent twice, a 401 reported as an
# expired session, a refusal recognised by its words, a job that failed
# read as done, a listing read one page deep, a name filter believed, an ACR
# that grants every initiator, a clone that inherits its template's hosts.
# t/23-fake-nimble.t drives the same client over HTTPS against the fake.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

# State goes to a temporary directory unless the caller chose one. `make unit`
# sets PVE_HPE_STATE_DIR; a test run by hand with `prove` did not, and wrote a
# WWID record into the node's own /var/lib/pve-storage-hpe (0.5.0).
# t/11-imports.t checks that every test file carries this.
BEGIN {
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

use Test::More;
use HTTP::Response;
use HTTP::Headers;
use JSON;
use URI;

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::HPE::Nimble::API;

my $API = 'PVE::Storage::Custom::HPE::Nimble::API';

my $TOKEN = 'AbCdEf0123456789AbCdEf0123456789';
my $TOKID = '1f' . ('0' x 40);

sub id { my ($k, $n) = @_; return $k . sprintf('%040x', $n) }

{
    package FakeNimble;

    sub new {
        my ($class, %args) = @_;
        return bless { timeout => 15, requests => [], handler => $args{handler} }, $class;
    }
    sub timeout { my ($s, $v) = @_; $s->{timeout} = $v if defined $v; return $s->{timeout} }
    sub default_header { return }
    sub request {
        my ($self, $req) = @_;
        push @{ $self->{requests} }, $req;
        my $body = $req->content;
        my $data = (defined $body && length $body) ? eval { JSON::decode_json($body) } : undef;
        my $uri = $req->uri;
        my %q = $uri->query_form;
        return $self->{handler}->($req->method, $uri->path, \%q, $data, $req, $self);
    }
    sub requests { return $_[0]{requests} }
    # 'METHOD /path?query' of every request except the login and logout.
    sub sent {
        my ($self) = @_;
        return [ map { $_->method . ' ' . $_->uri->path_query }
                 grep { $_->uri->path !~ m{^/v1/tokens} } @{ $self->{requests} } ];
    }
    sub bodies {
        my ($self, $method, $path) = @_;
        return [ map { JSON::decode_json($_->content) }
                 grep { $_->method eq $method && $_->uri->path eq $path }
                 @{ $self->{requests} } ];
    }
    sub count {
        my ($self, $method, $re) = @_;
        return scalar grep { $_->method eq $method && $_->uri->path =~ $re }
            @{ $self->{requests} };
    }
}

sub reply {
    my ($body, $code) = @_;
    my $h = HTTP::Headers->new('Content-Type' => 'application/json');
    return HTTP::Response->new($code // 200, undef, $h,
        defined $body ? encode_json($body) : '');
}

sub refuse {
    my ($http, @codes) = @_;
    return reply({ messages => [ map { { code => $_, severity => 'error',
        text => "refused: $_", arguments => {} } } @codes ] }, $http);
}

sub listing {
    my (@rows) = @_;
    return reply({ startRow => 0, endRow => scalar(@rows), totalRows => scalar(@rows),
                   data => \@rows });
}

sub object { return reply({ data => $_[0] }, $_[1] // 200) }

sub accepted {
    my ($job) = @_;
    return reply({ messages => [
        { code => 'SM_ok', severity => 'info', text => 'x', arguments => {} },
        { code => 'SM_async_job_id', severity => 'info', text => "Job id: $job",
          arguments => { job_id => $job } } ] }, 202);
}

sub make_api {
    my (%args) = @_;
    my $inner = delete $args{handler};
    my $login = delete $args{login};

    my $ua = FakeNimble->new(handler => sub {
        my ($method, $path, $q, $data, $req, $self) = @_;
        if ($method eq 'POST' && $path eq '/v1/tokens') {
            return $login->($data, $req) if $login;
            return object({ session_token => $TOKEN, id => $TOKID }, 201);
        }
        return reply({}) if $method eq 'DELETE' && $path =~ m{^/v1/tokens/};
        return $inner->(@_) if $inner;
        return reply({});
    });

    my @warnings;
    my $api = $API->new(
        portal => '10.0.0.9', username => 'admin', password => 'secret',
        storeid => 'nim1', type => 'hpenimble', ua => $ua, retry_delay => 0,
        logger => sub { push @warnings, $_[0] }, %args,
    );

    return ($api, $ua, \@warnings);
}

# The volume rows most tests look up by name.
my $VOL_ID  = id('06', 1);
my $POOL_ID = id('0a', 1);
my $VOLROW  = { id => $VOL_ID, name => 'pve-nim1-100-disk0', size => 1024,
                serial_number => 'ABCDEF0123456789abcdef0123456789',
                online => JSON::true, num_snaps => 0, pool_id => $POOL_ID,
                iscsi_target_scope => 'group' };

# A handler that answers volume lookups by name from @$vols, and hands the
# rest to $next.
sub with_volumes {
    my ($vols, $next) = @_;
    return sub {
        my ($method, $path, $q) = @_;
        if ($method eq 'GET' && $path eq '/v1/volumes/detail') {
            my @rows = grep { !defined $q->{name} || $_->{name} eq $q->{name} } @$vols;
            return listing(@rows);
        }
        if ($method eq 'GET' && $path =~ m{^/v1/volumes/(\w+)\z}) {
            my ($v) = grep { $_->{id} eq $1 } @$vols;
            return $v ? object($v) : refuse(404, 'SM_enoent');
        }
        return $next ? $next->(@_) : reply({});
    };
}

# ---------------------------------------------------------------------------
# Login, the token, the logout
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub { listing({ id => id('00', 1), name => 'g' }) });
    $api->system_get();

    my $login = $ua->requests->[0];
    is($login->method . ' ' . $login->uri->path, 'POST /v1/tokens', 'login is POST /v1/tokens');
    is($login->uri->port, 5392, 'on port 5392');
    is_deeply(decode_json($login->content),
        { data => { username => 'admin', password => 'secret', app_name => 'jt-pve-storage-hpe' } },
        'with {"data":{username,password,app_name}}');
    ok(!defined $login->header('X-Auth-Token'), 'and no token of course');

    my $get = $ua->requests->[1];
    is($get->uri->path, '/v1/groups/detail', 'then the request, under /v1');
    is($get->header('X-Auth-Token'), $TOKEN, 'carrying X-Auth-Token');

    $api->_logout();
    my $out = $ua->requests->[-1];
    is($out->method . ' ' . $out->uri->path, "DELETE /v1/tokens/$TOKID",
        'logout is DELETE /v1/tokens/<id>');
    is($out->header('X-Auth-Token'), $TOKEN,
        '... and carries the token it ends (dellemc lesson 79)');
    ok(!$api->{_session}, '... and the session is gone');
}

for my $bad ('', 'abc def', 'x' x 4, "tok\nen", '../../x', undef) {
    my ($api, $ua) = make_api(login => sub {
        object({ session_token => $bad, id => $TOKID }, 201) });
    my $ok = eval { $api->system_get(); 1 };
    my $err = $@;
    my $show = defined $bad ? "'$bad'" : 'undef';
    ok(!$ok, "a login answering token $show is a failed login");
    like($err, qr/nim1.*authentication failed/s, '... naming the storage and the cause');
    is(scalar(@{ $ua->sent }), 0, '... and nothing is sent with it');
}

{
    my ($api, $ua, $warn) = make_api(
        login => sub { object({ session_token => $TOKEN }, 201) },
        handler => sub { listing({ id => id('00', 1), name => 'g' }) });
    ok(eval { $api->system_get(); 1 }, 'a login without a token id still works');
    like(join('', @$warn), qr/without a token id/, '... and says the session cannot be ended');
    my $before = scalar @{ $ua->requests };
    $api->_logout();
    is(scalar @{ $ua->requests }, $before, '... and no logout is sent to a made-up id');
}

{
    my ($api, $ua) = make_api(login => sub { refuse(401, 'SM_http_unauthorized') },
                              retries => 3);
    ok(!eval { $api->system_get(); 1 }, 'a refused login fails');
    like($@, qr/authentication failed.*hpe-username/s, '... pointing at the credentials');
    is($ua->count('POST', qr{^/v1/tokens\z}), 1,
        '... after ONE login: a wrong password does not become right by retrying');
}

# ---------------------------------------------------------------------------
# A write is sent once; a 401 is answered by one fresh login
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(retries => 3, handler => with_volumes([], sub {
        my ($method, $path) = @_;
        return refuse(500, 'SM_einternal') if $method eq 'POST';
        return reply({});
    }));
    ok(!eval { $api->volume_create('pve-nim1-100-disk0', 2**30, pool_id => $POOL_ID); 1 },
        'a create answered with 5xx fails');
    is($ua->count('POST', qr{^/v1/volumes\z}), 1, '... and was sent exactly once');

    ok(!eval { $api->snapshot_create('pve-nim1-100-disk0', 's1'); 1 },
        'a snapshot of a volume that is not there fails');
}

{
    my $calls = 0;
    my ($api, $ua) = make_api(retries => 3, handler => sub {
        my ($method, $path, $q) = @_;
        $calls++ if $method eq 'GET';
        return reply('', 500) if $method eq 'GET' && $calls <= 2;
        return listing({ id => id('00', 1), name => 'g' });
    });
    ok(eval { $api->system_get(); 1 }, 'a GET is retried after a 5xx');
    is($ua->count('GET', qr{^/v1/groups/detail\z}), 3, '... up to the configured attempts');
}

{
    my $posts = 0;
    my ($api, $ua) = make_api(handler => with_volumes([], sub {
        my ($method, $path) = @_;
        if ($method eq 'POST' && $path eq '/v1/volumes') {
            return refuse(401, 'SM_http_unauthorized') if ++$posts == 1;
            return object({ %$VOLROW }, 201);
        }
        return reply({});
    }));
    my $row = eval { $api->volume_create('pve-nim1-100-disk0', 2**30, pool_id => $POOL_ID) };
    ok($row, 'a create refused with 401 is resent after a fresh login') or diag($@);
    is($ua->count('POST', qr{^/v1/tokens\z}), 2, '... one fresh login');
    is($ua->count('POST', qr{^/v1/volumes\z}), 2, '... and one resend, no more');
}

{
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method) = @_;
        return refuse(401, 'SM_http_unauthorized') if $method eq 'DELETE';
        return reply({});
    }));
    ok(!eval { $api->volume_delete('pve-nim1-100-disk0'); 1 },
        'a second 401 is final');
    my $err = $@;
    like($err, qr/role/, '... and says the role may not allow it');
    unlike($err, qr/expired|verify the username/i,
        '... not that a session expired, nor that the password is wrong');
    is($ua->count('DELETE', qr{^/v1/volumes/}), 2, '... after exactly one resend');
}

{
    # The health client has one attempt. A GET refused with 401 must give
    # its token up, or every status() poll fails on it until the TTL ends.
    my $n = 0;
    my ($api, $ua) = make_api(retries => 1, handler => sub {
        my ($method, $path) = @_;
        return refuse(401, 'SM_http_unauthorized') if $path eq '/v1/groups/detail' && ++$n == 1;
        return listing({ id => id('00', 1), name => 'g' });
    });
    ok(!eval { $api->system_get(); 1 }, 'a GET refused with 401 on the one-attempt client fails');
    ok(!$api->{_session}, '... and the token is given up');
    is($ua->count('DELETE', qr{^/v1/tokens/}), 1, '... and given back, not dropped');
    ok(eval { $api->system_get(); 1 }, 'the next poll logs in again and works');
    is($ua->count('POST', qr{^/v1/tokens\z}), 2, '... with a fresh login');
}

# ---------------------------------------------------------------------------
# Refusals are recognised by code, from every message, never by text
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method) = @_;
        return reply({ messages => [
            { code => 'SM_partial', text => 'one thing' },
            { code => 'SM_vol_has_connections', text => 'Initiators are connected' } ] }, 409)
            if $method eq 'PUT';
        return reply({});
    }));
    ok(!eval { $api->volume_set_online('pve-nim1-100-disk0', 0); 1 },
        'offline refused because of connections fails');
    my $err = $@;
    like($err, qr/SM_vol_has_connections/, '... naming the code');
    like($err, qr/never forces/, '... and what to do, read from the code');
    is_deeply($api->last_error_codes, ['SM_partial', 'SM_vol_has_connections'],
        '... and every code is kept, not the first (rule 25)');
    my $put = $ua->bodies('PUT', "/v1/volumes/$VOL_ID")->[0];
    is_deeply($put, { data => { online => JSON::false } }, 'the request was online:false only');
    ok(!exists $put->{data}{force}, '... never force');
    like($ua->requests->[-1]->content, qr/"online":false/, '... as a JSON boolean');
}

{
    # Words that say "already exists", a code that does not.
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path) = @_;
        return listing({ id => id('02', 1), name => 'pve-c1-n1', access_protocol => 'iscsi' })
            if $path eq '/v1/initiator_groups/detail';
        return listing() if $path eq '/v1/access_control_records/detail';
        return reply({ messages => [{ code => 'SM_acl_scope_overlap',
            text => 'Object already exists' }] }, 409) if $method eq 'POST';
        return reply({});
    }));
    ok(!eval { $api->volume_map('pve-nim1-100-disk0', 'pve-c1-n1'); 1 },
        "a refusal whose TEXT says 'already exists' is not taken as mapped (rule 30)");
}

{
    # The code that means it, in a language the client cannot read.
    my $acr = { id => id('0e', 1), vol_id => $VOL_ID, initiator_group_id => id('02', 1),
                initiator_group_name => 'pve-c1-n1', lun => 7, apply_to => 'volume' };
    my $posted = 0;
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path) = @_;
        return listing({ id => id('02', 1), name => 'pve-c1-n1', access_protocol => 'iscsi' })
            if $path eq '/v1/initiator_groups/detail';
        return listing($posted ? $acr : ()) if $path eq '/v1/access_control_records/detail';
        if ($method eq 'POST') {
            $posted = 1;
            return reply({ messages => [{ code => 'SM_eexist',
                text => "\x{7269}\x{4ef6}\x{5df2}\x{5b58}\x{5728}" }] }, 409);
        }
        return reply({});
    }));
    is($api->volume_map('pve-nim1-100-disk0', 'pve-c1-n1'), 7,
        'SM_eexist, whatever its words, is checked against the listing and returns the LUN');
}

{
    # SM_eexist on a map that the listing does NOT confirm.
    my ($api) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path) = @_;
        return listing({ id => id('02', 1), name => 'pve-c1-n1', access_protocol => 'iscsi' })
            if $path eq '/v1/initiator_groups/detail';
        return listing() if $path eq '/v1/access_control_records/detail';
        return refuse(409, 'SM_eexist') if $method eq 'POST';
        return reply({});
    }));
    ok(!eval { $api->volume_map('pve-nim1-100-disk0', 'pve-c1-n1'); 1 },
        "SM_eexist with no such mapping listed is a failure, not 'already mapped'");
}

{
    # A login that fails with the very code a caller tolerates must not be
    # read as that caller's expected refusal.
    my ($api, $ua) = make_api(login => sub { refuse(404, 'SM_enoent') });
    ok(!eval { $api->acr_delete(id('0e', 1)); 1 },
        'an ACR delete whose LOGIN failed with SM_enoent is a failure, not "already gone"');
    is($ua->count('DELETE', qr{^/v1/access_control_records/}), 0, '... and nothing was deleted');
}

{
    my ($api, $ua) = make_api(handler => sub { refuse(404, 'SM_enoent') });
    is($api->acr_delete(id('0e', 1)), 1, 'an ACR delete answered SM_enoent is "already gone"');
}

# ---------------------------------------------------------------------------
# Asynchronous jobs: 202, the job id, and the RESULT
# ---------------------------------------------------------------------------

for my $case (
    [ 'succeeded', [ { state => 'inprogress' }, { state => 'done', result => 'succeeded', object_id => $VOL_ID } ], 1 ],
    [ 'failed',    [ { state => 'done', result => 'failed',
                       response => encode_json({ messages => [{ code => 'SM_enospc' }] }) } ], 0 ],
    [ 'partial',   [ { state => 'done', result => 'partial' } ], 0 ],
    [ 'unknown',   [ { state => 'done', result => 'unknown' } ], 0 ],
    [ 'no result', [ { state => 'done' } ], 0 ],
    [ 'canceled',  [ { state => 'canceled' } ], 0 ],
) {
    my ($what, $states, $good) = @$case;
    my $job = id('3c', 1);
    my @queue = @$states;
    my ($api, $ua) = make_api(job_timeout => 30, handler => sub {
        my ($method, $path) = @_;
        return accepted($job) if $method eq 'POST' && $path eq '/v1/volumes';
        return object({ id => $job, %{ @queue > 1 ? shift @queue : $queue[0] } })
            if $path eq "/v1/jobs/$job";
        return object($VOLROW) if $path eq "/v1/volumes/$VOL_ID";
        return listing();
    });
    { no warnings 'redefine'; *PVE::Storage::Custom::HPE::Nimble::API::_job_sleep = sub { }; }

    my $row = eval { $api->volume_create('pve-nim1-100-disk0', 2**30, pool_id => $POOL_ID) };
    my $err = $@;
    if ($good) {
        is(($row // {})->{id}, $VOL_ID, "a job that $what is a success, its object read by id")
            or diag($err);
    } else {
        ok(!$row, "a job that finished '$what' is NOT a success");
        like($err, qr/job \Q$job\E/, '... and the message names the job');
        is($ua->count('POST', qr{^/v1/volumes\z}), 1, '... and the create was not resent');
    }
    like($err, qr/SM_enospc/, '... with the code from the job\'s response') if $what eq 'failed';
}

{
    my ($api, $ua) = make_api(job_timeout => 0, handler => sub {
        my ($method, $path) = @_;
        return accepted(id('3c', 2)) if $method eq 'DELETE';
        return object({ id => id('3c', 2), state => 'inprogress' }) if $path =~ m{^/v1/jobs/};
        return listing();
    });
    # A DELETE answered 202 whose job never finishes.
    ok(!eval { $api->_send('DELETE', '/access_control_records/' . id('0e', 9)); 1 },
        'a job that does not finish in time is a failure');
    like($@, qr/did not finish.*not known/s, '... that says the outcome is not known');
}

{
    my ($api, $ua) = make_api(handler => sub {
        return reply({ messages => [{ code => 'SM_async_job_id', arguments => { job_id => '../x' } }] }, 202);
    });
    ok(!eval { $api->_send('POST', '/snapshots', { name => 'x' }); 1 },
        'a 202 without a usable job id is a failure');
    like($@, qr/without a job id.*not known/s, '... that says the outcome is not known');
    is($ua->count('GET', qr{^/v1/jobs/}), 0, '... and no job URL is built from the junk');
}

# ---------------------------------------------------------------------------
# Absent and unreachable
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub { refuse(404, 'SM_enoent') });
    is($api->volume_get($VOL_ID), undef, "a 404 in the array's own body is absent");
}
{
    my ($api) = make_api(handler => sub {
        HTTP::Response->new(404, undef, HTTP::Headers->new('Content-Type' => 'text/html'),
            '<html>Not Found</html>') });
    ok(!eval { $api->volume_get($VOL_ID); 1 },
        'a 404 from something that is not the array is NOT absent (rule 21a)');
}
{
    my ($api) = make_api(handler => sub { reply('', 503) }, retries => 1);
    ok(!eval { $api->volume_get_by_name('pve-nim1-100-disk0'); 1 },
        'a lookup that could not ask dies, rather than returning "absent"');
}
for my $bad ('../x', 'a/b', 'a?b=c', '', undef, 'x' x 65) {
    my ($api, $ua) = make_api();
    ok(!eval { $api->volume_get($bad); 1 },
        'an id like ' . (defined $bad ? "'$bad'" : 'undef') . ' never reaches a URL');
    is(scalar @{ $ua->sent }, 0, '... nothing sent');
}

# ---------------------------------------------------------------------------
# Listings: pages, partial answers, filters checked locally
# ---------------------------------------------------------------------------

{
    my @rows = map { { id => id('06', $_), name => "v$_" } } 1 .. 7;
    my ($api, $ua) = make_api(handler => sub {
        my ($method, $path, $q) = @_;
        my $start = $q->{startRow} // 0;
        my @page = @rows[$start .. ($start + 2 > $#rows ? $#rows : $start + 2)];
        return reply({ startRow => $start, endRow => $start + @page,
                       totalRows => scalar(@rows), data => \@page });
    });
    my $got = $api->volume_list(undef);
    is(scalar(@$got), 7, 'a listing is followed to totalRows');
    is_deeply($ua->sent, [ 'GET /v1/volumes/detail', 'GET /v1/volumes/detail?startRow=3',
                           'GET /v1/volumes/detail?startRow=6' ],
        '... by startRow, advanced by what arrived');
    ok(!grep({ /pageSize/ } @{ $ua->sent }), '... and no pageSize is ever sent');
}

{
    my ($api) = make_api(handler => sub {
        my ($method, $path, $q) = @_;
        return reply({ startRow => 0, totalRows => 10,
            data => ($q->{startRow} ? [] : [ { id => id('06', 1), name => 'a' } ]) });
    });
    ok(!eval { $api->volume_list(undef); 1 }, 'a listing that stops short of totalRows dies');
    like($@, qr/incomplete/, '... saying it is incomplete');
}

{
    my $n = 0;
    my ($api, $ua) = make_api(handler => sub {
        my ($method, $path, $q) = @_;
        $n++;
        return reply({ startRow => 0, totalRows => 4 + $n,
            data => [ { id => id('06', $n), name => "v$n" } ] });
    });
    ok(!eval { $api->volume_list(undef); 1 }, 'a listing whose total keeps changing dies');
}

{
    my ($api) = make_api(handler => sub {
        reply({ totalRows => 1, data => [ { id => id('06', 1), name => 'a' } ],
                messages => [ { code => 'SM_partial_response' } ] });
    });
    ok(!eval { $api->volume_list(undef); 1 }, 'a 200 GET that carries messages is partial, and dies');
}

{
    my ($api) = make_api(handler => sub { reply({ data => { id => 'x' } }) });
    ok(!eval { $api->volume_list(undef); 1 }, 'a listing whose data is not a list dies');
}

{
    # The filter matched by prefix: the exact row only.
    my ($api) = make_api(handler => sub {
        my ($method, $path, $q) = @_;
        return listing({ id => id('06', 2), name => 'pve-nim1-100-disk10' },
                       { id => id('06', 1), name => 'pve-nim1-100-disk1' });
    });
    is($api->volume_get_by_name('pve-nim1-100-disk1')->{id}, id('06', 1),
        'a filtered answer is checked for the exact name (rule 38)');
}

{
    # The filter ignored: every row comes back.
    my ($api) = make_api(handler => sub {
        listing({ id => id('06', 2), name => 'other' }, { id => id('06', 3), name => 'pve-x' });
    });
    is($api->volume_get_by_name('pve-nim1-100-disk1'), undef,
        'a filter the array ignored does not hand back a neighbour');
}

{
    # The filter returns nothing; the unfiltered listing has it.
    my ($api, $ua, $warn) = make_api(handler => sub {
        my ($method, $path, $q) = @_;
        return listing() if defined $q->{name};
        return listing({ id => id('06', 1), name => 'pve-nim1-100-disk1' });
    });
    is(($api->volume_get_by_name('pve-nim1-100-disk1') // {})->{id}, id('06', 1),
        'an empty filtered answer is confirmed without the filter (rule 26)');
    like(join('', @$warn), qr/filter/, '... and the log says the filter misread');
    $api->volume_get_by_name('pve-nim1-100-disk1');
    is(scalar(grep { /filter/ } @$warn), 1, '... once');
}

{
    my ($api) = make_api(handler => sub {
        listing({ id => id('06', 1), name => 'dup' }, { id => id('06', 2), name => 'dup' });
    });
    ok(!eval { $api->volume_get_by_name('dup'); 1 }, 'two rows with one name: cannot tell, dies');
}

# ---------------------------------------------------------------------------
# Volumes
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => with_volumes([], sub {
        my ($method, $path, $q, $data) = @_;
        return object({ %{ $data->{data} }, id => $VOL_ID }, 201) if $method eq 'POST';
        return reply({});
    }));
    $api->volume_create('pve-nim1-100-disk0', 2**30 + 1, pool_id => $POOL_ID,
        description => "Proxmox VE nim1 vm-100-disk-0 \x{4e2d}\t" . ('x' x 300),
        iscsi_target_scope => 'group');
    my $req = $ua->requests->[-1];
    my $body = decode_json($req->content)->{data};
    is($body->{size}, 1025, 'size is whole MiB, rounded UP');
    like($req->content, qr/"size":1025[,}]/, '... sent as a number, not a string (lesson 70)');
    is($body->{pool_id}, $POOL_ID, 'pool_id');
    is($body->{iscsi_target_scope}, 'group', 'iscsi_target_scope group when asked');
    unlike($body->{description}, qr/[^\x20-\x7e]/, 'description is printable ASCII only');
    cmp_ok(length($body->{description}), '<=', 255, '... and at most 255');
    is_deeply([ sort keys %$body ], [ sort qw(name size pool_id description iscsi_target_scope) ],
        'and nothing else: no agent_type, force, reserve, limit, warn_level');

    ok(!eval { $api->volume_create('x', 2**30); 1 }, 'no pool id: refused before sending');
    ok(!eval { $api->volume_create('x', 0, pool_id => $POOL_ID); 1 }, 'size 0: refused');
}

{
    my @deleted;
    my ($api, $ua) = make_api(handler => with_volumes([], sub {
        my ($method, $path, $q, $data) = @_;
        return object({ %{ $data->{data} }, name => 'transformed-1', id => $VOL_ID }, 201)
            if $method eq 'POST';
        push @deleted, $path if $method eq 'DELETE';
        return reply({});
    }));
    ok(!eval { $api->volume_create('pve-nim1-100-disk0', 2**30, pool_id => $POOL_ID); 1 },
        'a volume the array created under another name is a failed create');
    like($@, qr/transformed-1.*unique_name_enabled.*deleted again/s,
        '... saying so, and that it was removed');
    is_deeply(\@deleted, ["/v1/volumes/$VOL_ID"], '... by the id the array returned for it');
}

{
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW]));
    is($api->volume_expand('pve-nim1-100-disk0', 2 * 2**30), 1, 'a larger size is applied');
    is_deeply(decode_json($ua->requests->[-1]->content), { data => { size => 2048 } },
        '... as the new TOTAL in MiB, not a delta');
    my $n = scalar @{ $ua->requests };
    is($api->volume_expand('pve-nim1-100-disk0', 512 * 2**20), 0, 'a smaller size is not');
    is($api->volume_expand('pve-nim1-100-disk0', 2**30), 0, 'nor the same size');
    is(scalar(grep { $_->method eq 'PUT' } @{ $ua->requests }[$n .. $#{ $ua->requests }]), 0,
        '... and nothing is sent: never a shrink, never force');
}

{
    my ($api, $ua) = make_api(handler => with_volumes([]));
    is($api->volume_delete('pve-nim1-100-disk0'), 1, 'deleting a volume that is not there is done');
    is($ua->count('DELETE', qr{^/v1/volumes/}), 0, '... without a DELETE');
}

for my $code (qw(SM_vol_has_clone SM_vol_has_online_snap SM_vol_assoc_volcoll)) {
    my ($api) = make_api(handler => with_volumes([$VOLROW], sub {
        $_[0] eq 'DELETE' ? refuse(409, $code) : reply({}) }));
    ok(!eval { $api->volume_delete('pve-nim1-100-disk0'); 1 }, "a delete refused with $code fails");
    like($@, qr/\Q$code\E/, '... and says which');
}

{
    my ($api) = make_api(handler => with_volumes([$VOLROW], sub {
        $_[0] eq 'DELETE' ? refuse(404, 'SM_enoent') : reply({}) }));
    is($api->volume_delete('pve-nim1-100-disk0'), 1, 'a delete answered SM_enoent is done');
}

{
    # Already offline: SM_ealready is not believed until the volume says so.
    my $state = JSON::false;
    my $vol = { %$VOLROW, online => JSON::true };
    my ($api) = make_api(handler => with_volumes([$vol], sub {
        my ($method, $path) = @_;
        return refuse(409, 'SM_ealready') if $method eq 'PUT';
        return reply({});
    }));
    ok(!eval { $api->volume_set_online('pve-nim1-100-disk0', 0); 1 },
        'SM_ealready for a volume that still reads online is a failure');
    $vol->{online} = JSON::false;
    ok(eval { $api->volume_set_online('pve-nim1-100-disk0', 0); 1 },
        '... and done when the volume reads offline');
}

# ---------------------------------------------------------------------------
# Snapshots
# ---------------------------------------------------------------------------

{
    my $vol = { %$VOLROW, num_snaps => 2 };
    my ($api, $ua) = make_api(handler => with_volumes([$vol], sub {
        my ($method, $path, $q) = @_;
        return listing({ id => id('04', 1), name => 's1', vol_id => $VOL_ID },
                       { id => id('04', 2), name => 's2', vol_id => id('06', 99) },
                       { id => id('04', 3), name => 's3' })
            if $path eq '/v1/snapshots/detail';
        return reply({});
    }));
    my $rows = $api->snapshot_list(volume => 'pve-nim1-100-disk0');
    is_deeply([ map { $_->{name} } @$rows ], [ 's1', 's3' ],
        "a snapshot row of another volume is dropped; one that does not say is kept (rule 38)");
    like($ua->sent->[-1], qr{snapshots/detail\?vol_id=\Q$VOL_ID\E}, '... and the listing was filtered by vol_id');
    ok(!eval { $api->snapshot_list(); 1 }, 'a snapshot listing without a volume is refused');
}

{
    my $vol = { %$VOLROW, num_snaps => 3 };
    my ($api, $ua) = make_api(handler => with_volumes([$vol], sub {
        my ($method, $path) = @_;
        return listing() if $path eq '/v1/snapshots/detail';
        return reply({});
    }));
    ok(!eval { $api->snapshot_list(volume => 'pve-nim1-100-disk0'); 1 },
        'no snapshots listed for a volume that reports 3 is NOT "no snapshots"');
    is($ua->count('GET', qr{^/v1/snapshots/detail}), 2, '... after asking by vol_name too');
}

{
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path, $q, $data) = @_;
        return object({ %{ $data->{data} }, id => id('04', 1) }, 201) if $method eq 'POST';
        return reply({});
    }));
    my $r = $api->snapshot_create('pve-nim1-100-disk0', 'pve-nim1-100-disk0.pve-snap-s1',
        never_expire => 1, description => 'x');
    my $body = $ua->bodies('POST', '/v1/snapshots')->[0]{data};
    is_deeply($body, { name => 'pve-nim1-100-disk0.pve-snap-s1', vol_id => $VOL_ID,
                       online => JSON::false, expiry_after => 0, description => 'x' },
        'snapshot create: name, vol_id, online false, expiry_after 0');
    is($r->{id}, id('04', 1), '... returning the id');
    is($r->{expiry_after_refused}, 0, '... and expiry_after was accepted');
}

{
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path, $q, $data) = @_;
        if ($method eq 'POST') {
            return refuse(400, 'SM_unexpected_arg') if exists $data->{data}{expiry_after};
            return object({ %{ $data->{data} }, id => id('04', 1) }, 201);
        }
        return reply({});
    }));
    my $r = $api->snapshot_create('pve-nim1-100-disk0', 's1', never_expire => 1);
    is($r->{expiry_after_refused}, 1, 'an array that refuses expiry_after: the caller is TOLD');
    is($ua->count('POST', qr{^/v1/snapshots\z}), 2, '... after one request without it');
    ok(!exists $ua->bodies('POST', '/v1/snapshots')->[1]{data}{expiry_after}, '... which did not carry it');
}

{
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        $_[0] eq 'POST' ? refuse(409, 'SM_limit_snap_vol') : reply({}) }));
    ok(!eval { $api->snapshot_create('pve-nim1-100-disk0', 's1', never_expire => 1); 1 },
        'any other refusal of a snapshot is a failure');
    is($ua->count('POST', qr{^/v1/snapshots\z}), 1, '... sent once');
}

{
    my $snap = { id => id('04', 1), name => 's1', vol_id => $VOL_ID };
    my ($api, $ua) = make_api(handler => with_volumes([{ %$VOLROW, online => JSON::false }], sub {
        my ($method, $path) = @_;
        return listing($snap) if $path eq '/v1/snapshots/detail';
        return reply({});
    }));
    $api->snapshot_rollback('pve-nim1-100-disk0', 's1');
    is_deeply($ua->sent->[-1], "POST /v1/volumes/$VOL_ID/actions/restore", 'rollback is the restore action');
    is_deeply($ua->bodies('POST', "/v1/volumes/$VOL_ID/actions/restore")->[0],
        { data => { id => $VOL_ID, base_snap_id => id('04', 1) } }, '... with id and base_snap_id');
    is($ua->count('PUT', qr{^/v1/volumes/}), 0, '... and nothing else: the online/offline sequence is the caller\'s');

    $api->snapshot_delete('pve-nim1-100-disk0', 's1');
    is($ua->sent->[-1], 'DELETE /v1/snapshots/' . id('04', 1), 'snapshot delete by the id its volume listed');
    is($api->snapshot_delete('pve-nim1-100-disk0', 'not-there'), 1, 'a snapshot not listed is already gone');
}

{
    my $snap = { id => id('04', 1), name => 's1', vol_id => $VOL_ID };
    for my $old (0, 1) {
        my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
            my ($method, $path, $q, $data) = @_;
            return listing($snap) if $path eq '/v1/snapshots/detail';
            if ($method eq 'POST') {
                return refuse(400, 'SM_unexpected_arg') if $old && exists $data->{data}{inherit_acl};
                return object({ %{ $data->{data} }, id => id('06', 7) }, 201);
            }
            return reply({});
        }));
        my $r = $api->volume_clone('pve-nim1-100-disk0', 's1', 'pve-nim1-101-disk0');
        my $first = $ua->bodies('POST', '/v1/volumes')->[0]{data};
        is_deeply($first, { name => 'pve-nim1-101-disk0', clone => JSON::true,
                            base_snap_id => id('04', 1), inherit_acl => JSON::false },
            'a clone asks not to inherit its parent\'s ACRs' . ($old ? ' (old NimbleOS)' : ''));
        is($r->{inherit_acl_refused}, $old, $old
            ? '... and when the array refuses the argument, the caller is told to remove them'
            : '... and nothing is left for the caller');
        is($ua->count('POST', qr{^/v1/volumes\z}), 1 + $old, '... ' . (1 + $old) . ' request(s)');
    }
}

# ---------------------------------------------------------------------------
# Initiator groups and access control records
# ---------------------------------------------------------------------------

{
    my ($api) = make_api();
    my $row = { iscsi_initiators => [ { iqn => 'iqn.1993-08.org.debian:01:ABC' } ],
                fc_initiators => [ { wwpn => '10:00:00:90:fa:00:00:01' } ] };
    ok($api->host_has_initiator($row, 'iqn.1993-08.org.debian:01:abc'), 'an IQN compares without case');
    ok($api->host_has_initiator($row, '0x10000090FA000001'), 'a WWPN from sysfs matches the colon form');
    ok($api->host_has_initiator($row, '10:00:00:90:FA:00:00:01'), '... and the upper-case colon form');
    ok(!$api->host_has_initiator($row, '10:00:00:90:fa:00:00:02'), 'another WWPN does not');
    ok(!$api->host_has_initiator($row, 'iqn.1993-08.org.debian:01:ab'), 'a prefix of an IQN does not');
    is($api->format_wwpn('0x10000090FA000001'), '10:00:00:90:fa:00:00:01', 'the WWPN the array is sent');
    is($api->format_wwpn('10000090FA00000'), undef, 'fifteen digits are not a WWPN');

    is_deeply($api->_initiator_body('iscsi', id('02', 1), 'iqn.1993-08.org.debian:01:abc'),
        { access_protocol => 'iscsi', initiator_group_id => id('02', 1),
          label => 'iqn.1993-08.org.debian:01:abc', iqn => 'iqn.1993-08.org.debian:01:abc' },
        'an iSCSI initiator: iqn and label, never ip_address');
    is_deeply($api->_initiator_body('fc', id('02', 1), '0x10000090fa000001'),
        { access_protocol => 'fc', initiator_group_id => id('02', 1),
          wwpn => '10:00:00:90:fa:00:00:01' }, 'an FC initiator: the colon form, no alias');
    ok(!eval { $api->_initiator_body('iscsi', undef, 'iqn.x:y'); 1 },
        'an initiator without a group is refused before anything is built');
}

{
    my $g = { id => id('02', 1), name => 'pve-c1-n1', access_protocol => 'iscsi',
              iscsi_initiators => [] };
    my $other = 0;
    my ($api, $ua) = make_api(handler => sub {
        my ($method, $path) = @_;
        return listing($g) if $path eq '/v1/initiator_groups/detail';
        return refuse(409, 'SM_duplicate_initiator') if $method eq 'POST';
        return reply({});
    });
    ok(!eval { $api->host_add_initiators('pve-c1-n1', ['iqn.1993-08.org.debian:01:abc']); 1 },
        'an initiator refused as duplicate and NOT in this igroup is a failure');
    like($@, qr/another initiator group/, '... saying it belongs elsewhere');

    $g->{iscsi_initiators} = [ { iqn => 'iqn.1993-08.org.debian:01:abc' } ];
    my $n = $ua->count('POST', qr{^/v1/initiators\z});
    ok(eval { $api->host_add_initiators('pve-c1-n1', ['iqn.1993-08.org.debian:01:abc']); 1 },
        'an initiator already in this igroup is not added again');
    is($ua->count('POST', qr{^/v1/initiators\z}), $n, '... nothing sent');
}

{
    my $g = { id => id('02', 1), name => 'pve-c1-n1', access_protocol => 'iscsi' };
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path, $q, $data) = @_;
        return listing($g) if $path eq '/v1/initiator_groups/detail';
        return object({ %{ $data->{data} }, id => id('0e', 1), lun => 3 }, 201) if $method eq 'POST';
        return listing();
    }));
    is($api->volume_map('pve-nim1-100-disk0', 'pve-c1-n1', protocol => 'iscsi',
        require_group_scope => 1), 3, 'map returns the LUN the array chose');
    is_deeply($ua->bodies('POST', '/v1/access_control_records')->[0],
        { data => { vol_id => $VOL_ID, initiator_group_id => id('02', 1), apply_to => 'volume' } },
        "the ACR names its igroup, applies to the volume only, and sends no lun");

    ok(!eval { $api->volume_map('pve-nim1-100-disk0', 'pve-c1-n1', protocol => 'fc'); 1 },
        'an igroup of the other protocol is refused before sending');
    ok(!eval { $api->_acr_body($VOL_ID, undef); 1 }, 'an ACR body without an igroup cannot be built');
    like($@, qr/EVERY initiator/, '... and says why');
    ok(!eval { $api->_acr_body($VOL_ID, ''); 1 }, '... nor with an empty one');
    is($ua->count('POST', qr{^/v1/access_control_records\z}), 1, 'and only the good map was sent');
}

{
    my $g = { id => id('02', 1), name => 'pve-c1-n1', access_protocol => 'iscsi' };
    my $vol = { %$VOLROW, iscsi_target_scope => 'volume' };
    my ($api, $ua) = make_api(handler => with_volumes([$vol], sub {
        my ($method, $path) = @_;
        return listing($g) if $path eq '/v1/initiator_groups/detail';
        return listing();
    }));
    ok(!eval { $api->volume_map('pve-nim1-100-disk0', 'pve-c1-n1', require_group_scope => 1); 1 },
        'a volume-scoped target is refused when the group scope is required');
    is($ua->count('POST', qr{^/v1/access_control_records}), 0, '... before sending');
}

{
    my @acrs = (
        { id => id('0e', 1), vol_id => $VOL_ID, initiator_group_id => id('02', 1),
          initiator_group_name => 'pve-c1-n1', lun => 1 },
        { id => id('0e', 2), vol_id => $VOL_ID, initiator_group_id => id('02', 2),
          initiator_group_name => 'pve-c1-n2', lun => 1 },
        { id => id('0e', 3), vol_id => id('06', 99), initiator_group_id => id('02', 1),
          initiator_group_name => 'pve-c1-n1', lun => 2 },
        { id => id('0e', 4), vol_id => $VOL_ID, lun => 0 },
    );
    my ($api, $ua) = make_api(handler => with_volumes([$VOLROW], sub {
        my ($method, $path) = @_;
        return listing(@acrs) if $path eq '/v1/access_control_records/detail';
        return reply({});
    }));
    my $m = $api->volume_mappings('pve-nim1-100-disk0');
    is(scalar(@$m), 3, "an ACR of another volume is dropped (rule 38)");
    is_deeply([ map { $_->{everyone} } @$m ], [0, 0, 1], '... and one with no igroup is marked everyone');
    ok($api->is_mapped('pve-nim1-100-disk0', 'PVE-C1-N1'), 'is_mapped by igroup name');
    ok(!$api->is_mapped('pve-nim1-100-disk0', 'pve-c1-n3'), '... and not for another');

    $api->volume_unmap('pve-nim1-100-disk0', 'pve-c1-n1');
    is_deeply([ grep { /^DELETE/ } @{ $ua->sent } ], [ 'DELETE /v1/access_control_records/' . id('0e', 1) ],
        'unmap deletes only that igroup\'s ACR of THIS volume');

    ok(!eval { $api->volume_unmap('pve-nim1-100-disk0', undef, target => id('0e', 3)); 1 },
        'an ACR id that is not one of this volume\'s is refused');

    is($api->volume_remove_mappings('pve-nim1-100-disk0'), 3,
        'remove_mappings deletes every ACR of the volume, the everyone-ACR too');
}

# ---------------------------------------------------------------------------
# Transport discovery
# ---------------------------------------------------------------------------

{
    my $group = { id => id('00', 1), name => 'g', group_target_enabled => JSON::true,
                  group_target_name => 'iqn.2007-11.com.nimblestorage:g-g1' };
    my @configs = ({
        role => 'active',
        subnet_list => [ { label => 'mgmt', type => 'mgmt' },
                         { label => 'd1', type => 'data' },
                         { label => 'd2', type => 'mgmt,data' },
                         { label => 'd3', type => 'mgmt', allow_iscsi => JSON::true },
                         { label => 'v6', type => 'data' } ],
        array_list => [ { nic_list => [
            { data_ip => '10.0.0.1', subnet_label => 'mgmt' },
            { data_ip => '10.1.0.1', subnet_label => 'd1' },
            { data_ip => '10.1.0.1', subnet_label => 'd1' },
            { data_ip => '10.2.0.1', subnet_label => 'd2' },
            { data_ip => '10.3.0.1', subnet_label => 'd3' },
            { data_ip => '0.0.0.0', subnet_label => 'd1' },
            { data_ip => 'fd00::1', subnet_label => 'v6' },
            { data_ip => '10.9.0.1', subnet_label => 'unknown' } ] } ] },
        { role => 'backup', subnet_list => [ { label => 'd1', type => 'data' } ],
          array_list => [ { nic_list => [ { data_ip => '10.8.0.1', subnet_label => 'd1' } ] } ] });
    my ($api, $ua, $warn) = make_api(handler => sub {
        my ($method, $path) = @_;
        return listing($group) if $path eq '/v1/groups/detail';
        return listing(@configs) if $path eq '/v1/network_configs/detail';
        return listing();
    });
    my $p = $api->iscsi_portals();
    is_deeply([ map { $_->{portal} } @$p ],
        [ '10.1.0.1:3260', '10.2.0.1:3260', '10.3.0.1:3260', '[fd00::1]:3260' ],
        'portals: data subnets of the ACTIVE config, once each; never mgmt-only, never backup');
    is($p->[0]{iqn}, 'iqn.2007-11.com.nimblestorage:g-g1', '... with the group target');
    like($ua->sent->[-1], qr{role=active}, '... asked with role=active');
    like(join('', @$warn), qr/10\.0\.0\.1/, '... and the skipped address is logged');
    is_deeply([ map { $_->{portal} } @{ $api->iscsi_portals(subnet => 'd2') } ], [ '10.2.0.1:3260' ],
        'a subnet label narrows it');

    # The plugin hands in the settings its ping just read (rule 19): then the
    # group is not read again.
    my $before = grep { m{/v1/groups/detail} } @{ $ua->sent };
    my $held = $api->group_settings();
    my $after_read = grep { m{/v1/groups/detail} } @{ $ua->sent };
    is_deeply([ map { $_->{portal} } @{ $api->iscsi_portals(settings => $held) } ],
        [ '10.1.0.1:3260', '10.2.0.1:3260', '10.3.0.1:3260', '[fd00::1]:3260' ],
        'held settings: same portals');
    is(scalar(grep { m{/v1/groups/detail} } @{ $ua->sent }), $after_read,
        '... without reading the group again');
    ok($after_read > $before, '(the counter does see a group read)');
    ok(!eval { $api->iscsi_portals(settings => { %$held, group_target_enabled => JSON::false }); 1 },
        'held settings without GST: still refused');

    $group->{group_target_enabled} = JSON::false;
    ok(!eval { $api->iscsi_portals(); 1 }, 'no group-scoped target: refused');
    like($@, qr/group_target_enabled/, '... naming the setting');
}

{
    my ($api) = make_api(handler => sub {
        listing({ wwpn => '56:C9:CE:90:00:00:00:01', online => JSON::true },
                { wwpn => '56:c9:ce:90:00:00:00:01', online => JSON::true },
                { wwpn => '56:c9:ce:90:00:00:00:02', online => JSON::false },
                { wwpn => 'junk', online => JSON::true });
    });
    is_deeply($api->fc_target_wwpns(), [ '56c9ce9000000001' ],
        'FC targets: online, normalised, once each, junk dropped');
}

# ---------------------------------------------------------------------------
# Values
# ---------------------------------------------------------------------------

is($API->serial_to_wwid('ABCDEF0123456789abcdef0123456789'), '2abcdef0123456789abcdef0123456789',
    "WWID is '2' . lc(serial_number)");
for my $bad ('abc', 'g' x 32, '0' x 31, '0' x 33, '', undef, ['0' x 32], " " . ('0' x 32)) {
    is($API->serial_to_wwid($bad), undef, 'no WWID from a serial that is not 32 hex digits');
}
is($API->align_size(1), 2**20, 'one byte is one MiB');
is($API->align_size(2**20), 2**20, 'a MiB is a MiB');
is($API->align_size(540672), 2**20, 'the PVE EFI disk is one MiB (lesson 80)');
ok(!eval { $API->align_size(0); 1 }, 'size 0 is refused');

{
    my ($api) = make_api(handler => sub {
        listing({ id => id('0a', 1), name => 'p', capacity => 100, usage => 40, free_space => 60,
                  usage_valid => JSON::true },
                { id => id('0a', 2), name => 'q', capacity => 100, usage => 40,
                  usage_valid => JSON::false },
                { id => id('0a', 3), name => 'r', capacity => 'lots', usage => 40 });
    });
    is_deeply([ $api->get_managed_capacity(pool => 'p') ], [100, 40, 60], 'pool capacity in bytes');
    ok(!eval { $api->get_managed_capacity(pool => 'q'); 1 }, 'usage the array calls not valid is not used');
    ok(!eval { $api->get_managed_capacity(pool => 'r'); 1 }, 'a capacity that is not a number is not used');
    ok(!eval { $api->get_managed_capacity(pool => 'none'); 1 }, 'a pool that is not there is not used');
    ok(!eval { $api->get_managed_capacity(); 1 }, 'and no pool means no default pool');
}

{
    my ($api) = make_api(handler => sub { listing({ id => id('00', 1) }, { id => id('00', 2) }) });
    ok(!eval { $api->system_get(); 1 }, 'two groups behind one address: refused');
}

done_testing();

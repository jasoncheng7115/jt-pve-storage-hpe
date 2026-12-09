#!/usr/bin/perl
# The real Nimble client, over real HTTPS, against the refusing fake group
# (t/fake/nimble.py).
#
# Two halves, and the second is the point:
#
#   1. What the client sends is accepted: login, group, pool, create, list
#      past one page, snapshot, clone, igroup, map, portals, expand, rename,
#      offline, restore, delete, logout.
#
#   2. The fake REFUSES what the spec says the array refuses, and each refusal
#      is proven here by sending the mistake on purpose: a logout without its
#      token, an offline with connections, a delete of an online volume or of
#      one with an online snapshot or a clone, a restore of an online volume,
#      an inherit_acl an old NimbleOS does not know, a job that fails. A fake
#      that accepted these would confirm whatever the client did
#      (dellemc lesson 79). And the client is shown to stay on the right side
#      of each: never force, never an ACR without an igroup, never pageSize.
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
use File::Temp qw(tempdir);
use IPC::Open2;
use POSIX ();
use Time::HiRes qw(time);
use JSON;

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI;
           require LWP::Protocol::https; 1 }
        or plan skip_all => 'libwww-perl with https, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::HPE::Nimble::API;
use PVE::Storage::Custom::HPE::Nimble::Naming;

my $API = 'PVE::Storage::Custom::HPE::Nimble::API';
my $N   = 'PVE::Storage::Custom::HPE::Nimble::Naming';

for my $tool ('python3', 'openssl') {
    plan skip_all => "$tool is not installed"
        unless grep { -x "$_/$tool" } split /:/, ($ENV{PATH} // '');
}

# ---------------------------------------------------------------------------
# Start the fake
# ---------------------------------------------------------------------------

my $dir  = tempdir(CLEANUP => 1);
my $cert = "$dir/fake.pem";
system("openssl req -x509 -newkey rsa:2048 -keyout $cert -out $cert"
              . " -days 1 -nodes -subj /CN=127.0.0.1 2>/dev/null") == 0
    or BAIL_OUT('openssl could not make a certificate');

my ($out, $in);
my $pid = open2($out, $in, 'python3', 't/fake/nimble.py', '--port', '0',
                '--cert', $cert, '--max-sessions', '4', '--page-size', '3');
my $ready = eval {
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm(15);
    my $line = <$out>;
    alarm(0);
    $line;
};
alarm(0);
my ($port) = ($ready // '') =~ /^READY (\d+)/;
BAIL_OUT('the fake Nimble did not start') unless $port;

END {
    local $?;    # waitpid below would otherwise become the test's exit status
    if ($pid) {
        kill('TERM', $pid);
        # WNOHANG only (CLAUDE.md rule 8), then make sure.
        for (1 .. 20) { last if waitpid($pid, POSIX::WNOHANG()) == $pid; select(undef, undef, undef, 0.1) }
        kill('KILL', $pid);
        waitpid($pid, POSIX::WNOHANG());
    }
}

my @WARN;

sub client {
    my (%args) = @_;
    return $API->new(
        portal => '127.0.0.1', port => $port, username => 'admin',
        password => $args{password} // 'Nimble_1234', storeid => 'nim1',
        type => 'hpenimble', ssl_verify => 0, timeout => 5, retries => 1,
        retry_delay => 0, logger => sub { push @WARN, $_[0] }, %args,
    );
}

my $UA = LWP::UserAgent->new(timeout => 5, ssl_opts => {
    verify_hostname => 0, SSL_verify_mode => 0 });

sub state {
    my $resp = $UA->get("https://127.0.0.1:$port/fake/state");
    return decode_json($resp->decoded_content(charset => 'none'));
}

sub control {
    my (%c) = @_;
    my $resp = $UA->post("https://127.0.0.1:$port/fake/control",
        'Content-Type' => 'application/json', Content => encode_json({ data => \%c }));
    die "control failed: " . $resp->status_line . "\n" unless $resp->is_success;
    return;
}

# A raw request with an optional token, for the mistakes the client will not
# make. Returns (HTTP code, decoded body).
sub raw {
    my ($method, $path, $body, $token) = @_;
    my $req = HTTP::Request->new($method => "https://127.0.0.1:$port/v1$path");
    $req->header('X-Auth-Token' => $token) if defined $token;
    if ($body) {
        $req->header('Content-Type' => 'application/json');
        $req->content(encode_json({ data => $body }));
    }
    my $resp = $UA->request($req);
    my $data = eval { decode_json($resp->decoded_content(charset => 'none')) };
    return ($resp->code, $data);
}

sub codes_of { [ map { $_->{code} } @{ ($_[0] // {})->{messages} // [] } ] }

sub vol_state {
    my ($name) = @_;
    my ($v) = grep { $_->{name} eq $name } @{ state()->{volumes} };
    return $v;
}

sub refused {
    my ($code, $run, $name) = @_;
    my $ok = eval { $run->(); 1 };
    my $err = $@;
    ok(!$ok, $name);
    like($err // '', qr/\Q$code\E/, "... with $code") if $code;
    like($err // '', qr/nim1/, '... naming the storage');
    return $err;
}

require HTTP::Request;

my $api  = client();
my $pool = $api->pool_get_by_name('default');
my $PID  = $pool->{id};

my %V = map { $_ => $N->encode_volume_name('nim1', 100, $_) } 0 .. 9;
my $host = $N->encode_host_name('c1', 'node1');
my $IQN  = 'iqn.1993-08.org.debian:01:node1';

# ---------------------------------------------------------------------------
# 1. What the client sends is accepted
# ---------------------------------------------------------------------------

{
    my $g = $api->group_settings();
    ok($g->{group_target_enabled}, 'group settings: the group-scoped target is on');
    is($g->{autoclean_unmanaged_snapshots_enabled}, 1, '... autoclean is read as a boolean');
    is($g->{version}, '6.1.2.0-fake', '... and the version');

    is_deeply([ $api->get_managed_capacity(pool => 'default') ],
        [ 10 * 2**40, 2 * 2**40, 8 * 2**40 ], 'pool capacity in bytes');
    ok(!eval { $api->get_managed_capacity(pool => 'pool2'); 1 },
        'a pool whose usage is not valid is not reported');

    for my $i (0 .. 6) {
        my $row = $api->volume_create($V{$i}, 2**30 + 1, pool_id => $PID,
            iscsi_target_scope => 'group', description => "Proxmox VE nim1 vm-100-disk-$i");
        is($row->{name}, $V{$i}, "created $V{$i}") if $i == 0;
    }
    is(vol_state($V{0})->{size}, 1025, 'the size reached the array in MiB, rounded up');
    like($api->volume_wwid($api->volume_get_by_name($V{0})), qr/\A2[0-9a-f]{32}\z/,
        "the WWID is '2' and the serial number");

    my $list = $api->volume_list('pve-nim1-');
    is(scalar(@$list), 7, 'a listing of seven volumes over pages of three is whole');
    is(scalar(@{ $api->volume_list('pve-nim1-', pool_id => $PID) }), 7,
        '... and filtered by pool too');

    is($api->volume_get_by_name($V{1})->{name}, $V{1}, 'lookup by name');
    is($api->volume_get_by_name($V{9}), undef, 'a volume that is not there is undef');

    is($api->volume_expand($V{1}, 2 * 2**30), 1, 'expand');
    is(vol_state($V{1})->{size}, 2048, '... to the new total');
    is(eval { $api->volume_expand($V{1}, 2**30) }, 0, 'a smaller size is not sent');

    $api->volume_rename($V{6}, $V{7});
    ok(vol_state($V{7}) && !vol_state($V{6}), 'rename');
}

my ($snap, $clone);
{
    $snap = $api->snapshot_create($V{0}, $N->encode_snapshot_name($V{0}, 'before_up'),
        never_expire => 1);
    ok($snap->{id}, 'snapshot created');
    is($snap->{expiry_after_refused}, 0, '... with expiry_after accepted');
    my ($s) = grep { $_->{name} eq $snap->{name} } @{ state()->{snapshots} };
    is($s->{expiry_after}, 0, '... set to never expire');
    ok(!$s->{online}, '... and offline');
    is_deeply([ map { $_->{name} } @{ $api->snapshot_list(volume => $V{0}) } ], [ $snap->{name} ],
        'listed under its volume');
    is(scalar @{ $api->snapshot_list(volume => $V{1}) }, 0, '... and not under another');
}

{
    my $g = $api->host_create($host, [ $IQN ], protocol => 'iscsi');
    is($g->{name}, $host, 'igroup created');
    ok($api->host_has_initiator($g, uc $IQN), '... with the node\'s initiator');
    is($api->host_create_or_exists($host, [ $IQN ], protocol => 'iscsi'), 0,
        'a second create finds it exists');

    my $fc = $api->host_create('pve-c1-node2', [ '0x10000090FA000001' ], protocol => 'fc');
    ok($api->host_has_initiator($fc, '10:00:00:90:fa:00:00:01'), 'an FC igroup, WWPN in the colon form');
    my ($i) = grep { $_->{access_protocol} eq 'fc' } @{ state()->{initiators} };
    is($i->{wwpn}, '10:00:00:90:fa:00:00:01', '... which is what the array was sent');

    my $lun = $api->volume_map($V{0}, $host, protocol => 'iscsi', require_group_scope => 1);
    like($lun, qr/\A\d+\z/, "mapped at LUN $lun");
    ok($api->is_mapped($V{0}, $host), '... and listed as mapped');
    is($api->volume_map($V{0}, $host), $lun, 'mapping again finds the existing LUN');

    $clone = $api->volume_clone($V{0}, $snap->{name}, $N->encode_volume_name('nim1', 101, 0));
    is($clone->{inherit_acl_refused}, 0, 'a clone of a mapped volume');
    is(scalar @{ $api->volume_mappings($clone->{row}{name}) }, 0,
        '... inherits no mapping from it (inherit_acl false)');
    is($clone->{row}{size}, 1025, '... and has its parent\'s size');

    my @p = map { $_->{portal} } @{ $api->iscsi_portals() };
    is_deeply(\@p, [ '127.0.0.21:3260', '127.0.0.22:3260', '127.0.0.31:3260' ],
        'portals: the active data addresses, not mgmt, not the backup config');
    is_deeply($api->fc_target_wwpns(), [ '56c9ce9000000001', '56c9ce9000000002' ],
        'FC targets: online ones, normalised');
}

# ---------------------------------------------------------------------------
# 2. The refusals
# ---------------------------------------------------------------------------

# Tokens.
{
    my $c = client();
    $c->system_get();
    my $token = $c->{_session}{token};
    my $id    = $c->{_session}{id};
    like($token, qr/\A[A-Za-z0-9]{32}\z/, 'the fake issues 32-alphanumeric tokens');

    my ($code, $body) = raw('DELETE', "/tokens/$id");
    is($code, 401, 'a logout without the token is refused');
    is_deeply(codes_of($body), ['SM_http_unauthorized'], '... SM_http_unauthorized');
    ok(grep({ $_ eq $token } @{ state()->{tokens} }), '... and the session is kept (lesson 79)');

    my $before = state()->{sessions};
    $c->_logout();
    is(state()->{sessions}, $before - 1, 'the client\'s own logout ends it');

    ($code) = raw('GET', '/groups/detail', undef, $token);
    is($code, 401, 'and the ended token is refused');
}

{
    my $err = refused('authentication failed', sub { client(password => 'wrong')->system_get() },
        'a wrong password fails');
    like($err, qr/hpe-username/, '... pointing at the credentials');
}

{
    my @held = map { my $c = client(); $c->system_get(); $c } 1 .. 3;
    my $err = refused('SM_err_max_sessions_reached', sub { client()->system_get() },
        'the session cap is enforced');
    $_->_logout() for @held;
    ok(eval { client()->system_get(); 1 }, 'and released sessions free it');
}

{
    # An expired token: the one-attempt (health) client fails once and gives
    # the token up; a write is resent once after a fresh login.
    my $c = client();
    $c->system_get();
    control(expire_tokens => JSON::true);
    ok(!eval { $c->system_get(); 1 }, 'an expired token fails the one-attempt GET');
    ok(!$c->{_session}, '... which gives the token up');
    ok(eval { $c->system_get(); 1 }, '... so the next poll works');

    control(expire_tokens => JSON::true, reset_log => JSON::true);
    my $row = eval { $c->volume_create($V{8}, 2**30, pool_id => $PID) } // {};
    is($row->{name}, $V{8}, 'a create after the token expired is resent after a fresh login');
    my @creates = grep { $_->{method} eq 'POST' && $_->{path} eq '/v1/volumes' } @{ state()->{log} };
    is(scalar(@creates), 2, '... the refused one and one resend');
    is(scalar(grep { $_->{name} eq $V{8} } @{ state()->{volumes} }), 1, '... and one volume');
    $_->_logout() for $c;
}

{
    control(forbid => [ 'DELETE /volumes' ]);
    my $err = refused('SM_http_unauthorized', sub { $api->volume_delete($V{5}) },
        'a 401 that survives a fresh login is final');
    like($err, qr/role/, '... and blamed on the role, not an expired session');
    control(forbid => []);
    ok(vol_state($V{5}), '... and nothing was deleted');
}

# Offline with connections; never force.
{
    control(connections => { $V{0} => 1 });
    refused('SM_vol_has_connections', sub { $api->volume_set_online($V{0}, 0) },
        'offline of a volume with connected initiators is refused');
    ok(vol_state($V{0})->{online}, '... and the volume stays online');
    is($api->volume_num_connections($api->volume_get_by_name($V{0})), 1,
        'the connection count is read from the volume');
    control(connections => {});
}

# Delete: online, online snapshot, clone, volume collection.
{
    refused('', sub { $api->volume_delete($V{2}) }, 'deleting an online volume is refused');
    ok(vol_state($V{2}), '... it is still there');

    my $s2 = $api->snapshot_create($V{2}, $N->encode_snapshot_name($V{2}, 's'));
    control(snap_online => [ $s2->{name} ]);
    $api->volume_set_online($V{2}, 0);
    refused('SM_vol_has_online_snap', sub { $api->volume_delete($V{2}) },
        'deleting a volume with an online snapshot is refused');
    control(snap_online => []);

    $api->volume_set_online($V{0}, 0);
    refused('SM_vol_has_clone', sub { $api->volume_delete($V{0}) },
        'deleting a volume a clone was made from is refused');
    refused('SM_snap_has_clone', sub { $api->snapshot_delete($V{0}, $snap->{name}) },
        'deleting the snapshot a clone was made from is refused');

    control(volcoll => [ $V{2} ]);
    refused('SM_vol_assoc_volcoll', sub { $api->volume_delete($V{2}) },
        'deleting a volume in a volume collection is refused');
    control(volcoll => []);

    is($api->volume_delete($V{2}), 1, 'offline, no clone, no collection: deleted');
    ok(!vol_state($V{2}), '... gone, its snapshot with it');
    is($api->volume_delete($V{2}), 1, 'and deleting it again is done, not an error');
}

# Restore.
{
    $api->volume_set_online($V{0}, 1);
    refused('SM_err_vol_not_offline_on_restore', sub { $api->snapshot_rollback($V{0}, $snap->{name}) },
        'a restore of an online volume is refused');
    control(restore_busy_code => JSON::true);
    my $err = refused('SM_ebusy', sub { $api->snapshot_rollback($V{0}, $snap->{name}) },
        '... with SM_ebusy on an older NimbleOS');
    control(restore_busy_code => JSON::false);

    control(connections => { $V{0} => 0 });
    $api->volume_set_online($V{0}, 0);
    ok(eval { $api->snapshot_rollback($V{0}, $snap->{name}); 1 }, 'offline: the restore runs')
        or diag($@);
    is(vol_state($V{0})->{restored_from}, $snap->{name}, '... from that snapshot');
    $api->volume_set_online($V{0}, 1);
}

# Clones on an older NimbleOS.
{
    control(old_inherit_acl => JSON::true);
    my $name = $N->encode_volume_name('nim1', 102, 0);
    my $c = $api->volume_clone($V{0}, $snap->{name}, $name);
    is($c->{inherit_acl_refused}, 1, 'an old NimbleOS refuses inherit_acl; the caller is told');
    is(scalar @{ $api->volume_mappings($name) }, 1, '... and the clone DID inherit the mapping');
    is($api->volume_remove_mappings($name), 1, '... which the caller removes');
    is(scalar @{ $api->volume_mappings($name) }, 0, '... and it is gone');
    control(old_inherit_acl => JSON::false);
}

{
    control(old_expiry => JSON::true);
    my $s = $api->snapshot_create($V{1}, $N->encode_snapshot_name($V{1}, 'x'), never_expire => 1);
    is($s->{expiry_after_refused}, 1, 'an array that refuses expiry_after: the caller is told');
    ok($s->{id}, '... and the snapshot exists');
    control(old_expiry => JSON::false);
}

# Jobs.
{
    control(async => { 'POST /volumes' => 'ok', 'POST /snapshots' => 'ok',
                       'POST /access_control_records' => 'ok' });
    my $row = $api->volume_create($V{9}, 2**30, pool_id => $PID);
    is($row->{name}, $V{9}, 'a create answered with a job is followed to its object');
    my $s = $api->snapshot_create($V{9}, $N->encode_snapshot_name($V{9}, 'j'));
    ok($s->{id}, '... and so is a snapshot');
    ok(defined $api->volume_map($V{9}, $host), '... and a map');

    control(async => { 'POST /volumes' => 'fail' });
    refused('SM_enospc', sub { $api->volume_create($N->encode_volume_name('nim1', 103, 0), 2**30, pool_id => $PID) },
        'a job that finished with result failed is a failure');
    ok(!vol_state($N->encode_volume_name('nim1', 103, 0)), '... and nothing was created');

    control(async => { 'POST /volumes' => 'cancel' });
    refused('canceled', sub { $api->volume_create($N->encode_volume_name('nim1', 104, 0), 2**30, pool_id => $PID) },
        'a canceled job is a failure');

    control(async => { 'DELETE /access_control_records' => 'stuck' });
    my $c = client(job_timeout => 1);
    my $t0 = time();
    refused('not known', sub { $c->volume_unmap($V{9}, $host) },
        'a job that never finishes is a failure that says the outcome is not known');
    cmp_ok(time() - $t0, '<', 6, '... within its bound');
    $c->_logout();
    control(async => {});
}

# Name filters.
{
    control(name_filter => 'ignore');
    is($api->volume_get_by_name($V{3})->{name}, $V{3},
        'a ?name= the array ignores: the exact row is still the one returned');
    is($api->volume_get_by_name($N->encode_volume_name('nim1', 999, 0)), undef,
        '... and a missing name is undef, not the first row');

    control(name_filter => 'prefix');
    is($api->volume_get_by_name($N->encode_volume_name('nim1', 100, 1))->{id},
       vol_state($N->encode_volume_name('nim1', 100, 1))->{id},
       'a ?name= read as a prefix: the exact row');

    @WARN = ();
    control(name_filter => 'empty');
    my $c = client();
    is(($c->volume_get_by_name($V{3}) // {})->{name}, $V{3},
        'a ?name= that finds nothing: confirmed without the filter (rule 26)');
    like(join('', @WARN), qr/filter/, '... and the log says so');
    $c->_logout();
    control(name_filter => 'exact');
}

{
    control(partial_get => JSON::true);
    refused('partial', sub { $api->volume_list('pve-nim1-') },
        'a listing that carries messages is partial and not used');
    control(partial_get => JSON::false);
}

{
    control(transform_names => JSON::true);
    my $name = $N->encode_volume_name('nim1', 105, 0);
    refused('unique_name_enabled', sub { $api->volume_create($name, 2**30, pool_id => $PID) },
        'a group that transforms names: the create fails');
    ok(!grep({ index($_->{name}, $name) == 0 } @{ state()->{volumes} }),
        '... and the transformed volume was deleted again');
    control(transform_names => JSON::false);
}

{
    # An initiator already in another igroup.
    refused('another initiator group', sub {
        $api->host_create('pve-c1-node3', [ $IQN ], protocol => 'iscsi') },
        'an initiator that belongs to another igroup is not taken as added');
}

# The fake's own refusals, sent raw: the client never makes these mistakes,
# so these prove the fake would catch them if it did.
{
    my $c = client();
    $c->system_get();
    my $tok = $c->{_session}{token};

    my ($code, $body) = raw('POST', '/volumes', { name => 'bad_name', size => 10, pool_id => $PID }, $tok);
    is_deeply(codes_of($body), ['FAKE_invalid_name'], "a name with '_' is refused");
    ($code, $body) = raw('POST', '/volumes', { name => 'ok', size => '10', pool_id => $PID }, $tok);
    is_deeply(codes_of($body), ['SM_invalid_arg_value'], 'a size given as a string is refused');
    ($code, $body) = raw('POST', '/volumes', { name => 'ok', size => 10, pool_id => $PID, colour => 1 }, $tok);
    is_deeply(codes_of($body), ['SM_unexpected_arg'], 'an argument the array does not know is refused');
    ($code, $body) = raw('GET', '/snapshots/detail', undef, $tok);
    is_deeply(codes_of($body), ['FAKE_missing_filter'], 'a snapshot listing without a volume is refused');
    ($code, $body) = raw('GET', '/volumes/detail?pageSize=5000', undef, $tok);
    is_deeply(codes_of($body), ['SM_too_large_page_size'], 'a page size above the maximum is refused');

    my $vid = vol_state($V{4})->{id};
    ($code, $body) = raw('PUT', "/volumes/$vid", { size => 10 }, $tok);
    is_deeply(codes_of($body), ['SM_vol_size_decreased'], 'a shrink without force is refused');

    # What the client must never do, done here once, to prove it is recorded.
    my $v = state()->{violations};
    is_deeply([ @{$v}{qw(force_sent acr_without_igroup forbidden_create_fields
                         initiator_ip_address initiator_alias page_size_sent acr_lun_sent)} ],
              [ [], [], [], [], [], ['5000'], [] ],
        'the client never sent force, an ACR without an igroup, agent_type, an'
        . ' initiator address or alias, a LUN, or a page size (only the raw probe did)');
    ok(!grep({ !defined $_ || $_ ne 'volume' } @{ $v->{acr_apply_to} }),
        'every ACR the client created applies to the volume only');

    ($code) = raw('PUT', "/volumes/$vid", { online => JSON::false, force => JSON::true }, $tok);
    raw('POST', '/access_control_records', { vol_id => $vid }, $tok);
    $v = state()->{violations};
    is(scalar @{ $v->{force_sent} }, 1, "the fake records a 'force' when one is sent");
    is_deeply($v->{acr_without_igroup}, [ $vid ], '... and an ACR that grants every initiator');
    is_deeply($v->{acr_apply_to}[-1], undef, '... and an apply_to left to its default (both)');
    $c->_logout();
}

$api->_logout();
is(state()->{sessions}, 0, 'every session this test opened was given back');

done_testing();

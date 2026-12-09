#!/usr/bin/perl
# The real MSA client, over real HTTPS, against the refusing fake MSA
# (t/fake/msa.py, ADR-005).
#
# Two halves, and the second is the point:
#
#   1. The client's own commands are accepted: login, create, list, snapshot,
#      map, unmap, delete, logout. That proves the requests are ones the fake
#      understands — which, for a fake written from HPE's guide, is only as
#      good as the fake.
#
#   2. The fake REFUSES the mistakes this family has already made once, sent
#      on purpose through the same transport: a logout without its session key
#      (lesson 79), a bare host name where '<host>.*' belongs (rule 37), a
#      'type all' HPE does not document, a 25-byte snapshot name, a delete
#      with a child snapshot, a rollback without 'prompt yes'. A fake that
#      accepted these would confirm whatever the client did.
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
use JSON;

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI;
           require LWP::Protocol::https; 1 }
        or plan skip_all => 'libwww-perl with https, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::HPE::MSA::API;
use PVE::Storage::Custom::HPE::MSA::Naming;

my $API = 'PVE::Storage::Custom::HPE::MSA::API';
my $N   = 'PVE::Storage::Custom::HPE::MSA::Naming';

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
my $pid = open2($out, $in, 'python3', 't/fake/msa.py', '--port', '0',
                '--cert', $cert, '--max-sessions', '3');
my $ready = eval {
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm(15);
    my $line = <$out>;
    alarm(0);
    $line;
};
alarm(0);
my ($port) = ($ready // '') =~ /^READY (\d+)/;
BAIL_OUT('the fake MSA did not start') unless $port;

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

sub client {
    my (%args) = @_;
    return $API->new(
        portal => '127.0.0.1', port => $port, username => 'manage',
        password => $args{password} // 'Abcd_1234', storeid => 'msa1',
        type => 'hpemsa', ssl_verify => 0, timeout => 5, retries => 1, %args,
    );
}

sub state {
    my $ua = LWP::UserAgent->new(timeout => 5, ssl_opts => {
        verify_hostname => 0, SSL_verify_mode => 0 });
    my $resp = $ua->get("https://127.0.0.1:$port/fake/state");
    return decode_json($resp->decoded_content(charset => 'none'));
}

# ---------------------------------------------------------------------------
# 1. What the client sends is accepted
# ---------------------------------------------------------------------------

my $vol  = $N->encode_volume_name('msa1', 100, 0);
my $snap = $N->encode_snapshot_name($vol, 'before_upgrade');
my $host = $N->encode_host_name('c1', 'node1');

{
    my $api = client();

    my $sys = $api->system_get();
    is($sys->{'system-name'}, 'FAKE-MSA', 'login and a show over HTTPS');
    is(state()->{sessions}, 1, 'one session is open');

    $api->volume_create($vol, 10 * 1024 ** 3 + 1, pool => 'A',
        snapshot_retention => 'never-delete');
    my $row = $api->volume_get_by_name($vol);
    ok($row, 'the created volume is found by its exact name');
    cmp_ok($api->volume_size($row), '>=', 10 * 1024 ** 3 + 1,
        'the array rounded DOWN, the client UP: never smaller than asked');
    is($api->volume_size($row) % (4 * 1024 ** 2), 0, '... and 4 MiB aligned');
    ok($api->volume_wwid($row), 'a WWID is read from the wwn field');

    is($api->volume_get_by_name("${vol}9"), undef,
        'a name that is a prefix-extension of ours is not ours');

    ok($api->volume_expand($vol, 12 * 1024 ** 3), 'expand by the difference');
    is($api->volume_size($api->volume_get_by_name($vol)), 12 * 1024 ** 3,
        '... and the array applied a delta, landing exactly on the target');

    my $rows = $api->volume_list('pve-msa1-');
    is(scalar(@$rows), 1, 'a pattern listing finds it');

    $api->snapshot_create($vol, $snap);
    my $snaps = $api->snapshot_list(volume => $vol);
    is(scalar(@$snaps), 1, 'the snapshot is listed under its volume');
    ok($N->snapshot_belongs_to($snaps->[0]{name}, $api->snapshot_parent($snaps->[0])),
        "and proves it belongs to it from the array's volume-parent");

    ok(!eval { $api->volume_delete($vol); 1 },
        'a volume with a child snapshot cannot be deleted');

    $api->snapshot_rollback($vol, $snap);
    pass('rollback with prompt yes');

    ok($api->host_create_or_exists($host, ['iqn.1993-08.org.debian:01:aaaa']),
        'the host is created');
    is($api->host_create_or_exists($host, ['iqn.1993-08.org.debian:01:aaaa']), 0,
        "creating it again is recognised as 'exists' by its return code");
    ok($api->host_get_by_name($host), 'and found again in the nested host listing');

    my $lun = $api->volume_map($vol, $host, lun_base => 1);
    is($lun, 1, 'mapped at the lowest free LUN');
    is($api->is_mapped($vol, $host), 1, 'the mapping is seen');
    is(scalar(@{ $api->volume_mappings($vol) }), 1,
        "the 'all other initiators' placeholder is not counted as a mapping");

    my $vol2 = $N->encode_volume_name('msa1', 100, 1);
    $api->volume_create($vol2, 1024 ** 3, pool => 'A');
    is($api->volume_map($vol2, $host, lun_base => 1), 2,
        'a second volume gets the next LUN, not a collision');

    ok(!eval { $api->volume_delete($vol2); 1 }, 'a mapped volume cannot be deleted');
    $api->volume_unmap($vol2, $host);
    is($api->is_mapped($vol2, $host), 0, 'unmapped');
    $api->volume_delete($vol2);
    is($api->volume_get_by_name($vol2), undef, 'deleted');

    $api->volume_unmap($vol, $host);
    $api->snapshot_delete($snap);
    $api->volume_delete($vol);
    is_deeply(state()->{volumes}, {}, 'everything this test made is gone');

    my $portals = $api->iscsi_portals();
    is(scalar(@$portals), 2, 'both iSCSI portals are read from port-details');
}

is(state()->{sessions}, 0,
    'the client went out of scope and its logout ENDED the session');

{
    # Sessions are scarce: three here. Each client that is done gives its
    # slot back, so far more than three can come and go.
    for my $i (1 .. 6) {
        my $api = client();
        $api->system_get();
    }
    is(state()->{sessions}, 0, 'six clients in turn leave no session behind');
}

# ---------------------------------------------------------------------------
# 2. The fake refuses what the real array refuses
#
# Each of these is a defect this family has had, or would have had, sent on
# purpose. If the fake accepted one of them, every test above would be
# confirming the client rather than checking it.
# ---------------------------------------------------------------------------

{
    # A wrong password.
    my $api = client(password => 'wrong');
    ok(!eval { $api->system_get(); 1 }, 'a wrong password is refused');
}

{
    my $api = client();
    $api->system_get();

    # A logout WITHOUT the session key (lesson 79): refused, session kept.
    my $ua = LWP::UserAgent->new(timeout => 5, ssl_opts => {
        verify_hostname => 0, SSL_verify_mode => 0 });
    my $resp = $ua->get("https://127.0.0.1:$port/api/exit");
    my $body = decode_json($resp->decoded_content(charset => 'none'));
    is($body->{status}[0]{'response-type'}, 'Error',
        'a logout without the sessionKey is refused');
    is(state()->{sessions}, 1, '... and the session it did not name stays open');

    # A command without a session at all.
    $resp = $ua->get("https://127.0.0.1:$port/api/show/system");
    $body = decode_json($resp->decoded_content(charset => 'none'));
    is($body->{status}[0]{'response-type'}, 'Error', 'a command with no session is refused');
    is($resp->code, 200, '... with HTTP 200, the verdict in the status object');

    my $refused = sub {
        my ($tokens, $what) = @_;
        my $ok = eval { $api->_cmd($tokens); 1 };
        ok(!$ok, "refused: $what") or diag('sent: ' . join(' ', @$tokens));
    };

    $refused->(['show', 'volumes', 'type', 'all'], "'type all', which HPE does not document");
    $refused->(['create', 'volume', 'size', '1GiB', 'pve-msa1-1-d0'],
        "'create volume' without a pool");

    $api->volume_create($vol, 1024 ** 3, pool => 'A');
    $refused->(['create', 'snapshots', 'volumes', $vol, 'x' x 25],
        'a 25-byte snapshot name');
    $refused->(['create', 'snapshots', 'volumes', $vol, 'a:b'],
        "a snapshot name with ':', which the 2070 excludes");
    $refused->(['create', 'volume', 'pool', 'A', 'size', '1GiB', 'v' x 33],
        'a 33-byte volume name');
    $refused->(['create', 'volume', 'pool', 'A', 'size', '1GiB', $vol],
        'a name already in use');

    $api->snapshot_create($vol, $snap);
    $refused->(['rollback', 'volume', 'snapshot', $snap, $vol],
        "a rollback without 'prompt yes'");
    $refused->(['delete', 'volumes', $vol], 'a volume with a child snapshot');

    $host = $N->encode_host_name('c1', 'node2');
    $api->host_create($host, ['iqn.1993-08.org.debian:01:bbbb']);
    $refused->(['map', 'volume', 'access', 'rw', 'initiator', $host, 'lun', '5', $vol],
        "a BARE host name where '<host>.*' belongs (rule 37)");
    $refused->(['map', 'volume', 'access', 'rw', 'initiator', "$host.*", $vol],
        'a map with no LUN');
    $refused->(['unmap', 'volume', $vol], 'an unmap that names no initiator');

    # And the client itself never sends the refused shapes.
    $api->volume_map($vol, $host, lun => 5);
    is($api->is_mapped($vol, $host), 1, "the client's own map, with '<host>.*', is accepted");
    my $vol3 = $N->encode_volume_name('msa1', 101, 0);
    $api->volume_create($vol3, 1024 ** 3, pool => 'A');
    $refused->(['map', 'volume', 'access', 'rw', 'initiator', "$host.*", 'lun', '5', $vol3],
        'a LUN that host already uses');
}

is(state()->{sessions}, 0, 'and that client logged out too');

done_testing();

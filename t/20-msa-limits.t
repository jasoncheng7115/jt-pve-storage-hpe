#!/usr/bin/perl
# The MSA's own limits (spec 4.1), each one through the real plugin, client
# and HTTPS transport against the refusing fake MSA, and each one's parsing
# against the answers that could go wrong.
#
#   - MSA-DP+ minimum volume size, 8 GiB. dellemc lesson 80 again: PVE's EFI
#     disk (540672 bytes), TPM state and cloud-init disks are all under it,
#     and all already aligned to the 4 MiB granularity, so a size check that
#     knows only the granularity passes them. The fake REFUSES a smaller
#     volume in its DP+ pool; the real array may refuse or raise it, and HPE
#     does not say which.
#   - The snapshot licence: 64 snapshots without Advanced Data Services, a
#     linked clone among them. A refusal is explained as the licence only
#     when the array's own count says so.
#   - 1024 volumes per system, reported before it is reached, from the pools
#     listing status() already makes.
#   - Snapshot retention 'never-delete', so the array's 'limit-policy delete'
#     never removes a snapshot PVE still lists.
#   - 24-byte names, no dot.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use IPC::Open2;
use POSIX ();

BEGIN {
    eval { require PVE::Storage::Plugin; 1 }
        or plan skip_all => 'PVE::Storage::Plugin is not available (not a Proxmox VE node)';
    eval { require LWP::UserAgent; require JSON; require URI;
           require LWP::Protocol::https; 1 }
        or plan skip_all => 'libwww-perl with https, libjson-perl or liburi-perl is missing';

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
use PVE::Storage::Custom::HPEMSAPlugin;
use PVE::Storage::Custom::HPE::MSA::API;
use PVE::Storage::Custom::HPE::MSA::Naming;

my $P   = 'PVE::Storage::Custom::HPEMSAPlugin';
my $API = 'PVE::Storage::Custom::HPE::MSA::API';
my $N   = 'PVE::Storage::Custom::HPE::MSA::Naming';

for my $tool ('python3', 'openssl') {
    plan skip_all => "$tool is not installed"
        unless grep { -x "$_/$tool" } split /:/, ($ENV{PATH} // '');
}

my $GiB = 1024 ** 3;
my $MiB = 1024 ** 2;

# ---------------------------------------------------------------------------
# The fake, with a snapshot licence of 3 so the limit is quick to reach
# ---------------------------------------------------------------------------

my $dir  = tempdir(CLEANUP => 1);
my $cert = "$dir/fake.pem";
system("openssl req -x509 -newkey rsa:2048 -keyout $cert -out $cert"
              . " -days 1 -nodes -subj /CN=127.0.0.1 2>/dev/null") == 0
    or BAIL_OUT('openssl could not make a certificate');

my ($out, $in);
my $pid = open2($out, $in, 'python3', 't/fake/msa.py', '--port', '0',
                '--cert', $cert, '--max-sessions', '8', '--max-snapshots', '3');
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
    local $?;
    if ($pid) {
        kill('TERM', $pid);
        for (1 .. 20) { last if waitpid($pid, POSIX::WNOHANG()) == $pid; select(undef, undef, undef, 0.1) }
        kill('KILL', $pid);
        waitpid($pid, POSIX::WNOHANG());
    }
}

sub state {
    my $ua = LWP::UserAgent->new(ssl_opts => { verify_hostname => 0, SSL_verify_mode => 0 },
                                 timeout => 5);
    my $r = $ua->get("https://127.0.0.1:$port/fake/state");
    die "fake state: " . $r->status_line unless $r->is_success;
    return decode_json($r->decoded_content(charset => 'none'));
}
sub obj { return state()->{volumes}{ $_[0] } }

no warnings 'redefine', 'once';
local *PVE::Storage::Custom::HPEMSAPlugin::_password = sub { 'Abcd_1234' };
local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids =
    sub { [ 'iqn.1993-08.org.debian:01:limits' ] };
local *PVE::Storage::Custom::HPE::Common::BlockBase::cleanup_lun_devices = sub { 1 };
local *PVE::Storage::Custom::HPE::Common::BlockBase::get_multipath_device = sub { undef };
local *PVE::Storage::Custom::HPE::Common::BlockBase::get_multipath_slaves = sub { [] };
local *PVE::Storage::Custom::HPE::Common::BlockBase::is_block_device = sub { 0 };
local *PVE::Storage::Custom::HPE::Common::BlockBase::is_device_in_use = sub { 0 };
local *PVE::Storage::Custom::HPE::Common::BlockBase::_spawn_background_reaper = sub { 1 };
use warnings 'redefine';

sub scfg {
    my ($pool) = @_;
    return { 'hpe-portal' => "127.0.0.1:$port", 'hpe-username' => 'manage',
             'hpe-cluster-name' => 'pve', 'hpe-protocol' => 'iscsi',
             'msa-pool' => $pool };
}

# Warnings are part of what is tested: what the operator is told.
my @WARN;
local $SIG{__WARN__} = sub { push @WARN, $_[0] };

my $dp  = scfg('B');    # the fake's MSA-DP+ pool
my $r6  = scfg('A');    # the fake's RAID6 pool
ok($P->_array_ensure_host($dp, 'dp1'), "activation creates this node's host");

# ---------------------------------------------------------------------------
# 1. MSA-DP+: 8 GiB minimum
# ---------------------------------------------------------------------------

{
    # PVE's own sizes, in KiB as alloc_image receives them.
    my %pve = (
        'the EFI disk (540672 bytes)' => [ 540672 / 1024, 'vm-100-disk-0' ],
        'a TPM state disk (4 MiB)'    => [ 4096,          'vm-100-disk-1' ],
        'a 1 GiB disk'                => [ 1024 * 1024,   'vm-100-disk-2' ],
    );

    for my $what (sort keys %pve) {
        my ($kib, $volname) = @{ $pve{$what} };
        @WARN = ();
        my $made = eval { $P->alloc_image('dp1', $dp, 100, 'raw', undef, $kib) };
        ok($made, "$what can be created on an MSA-DP+ pool, which refuses under 8 GiB")
            or diag($@);
        my $array = $made ? $N->pve_volname_to_array('dp1', $made) : undef;
        is($array && obj($array) ? obj($array)->{size} : undef, 8 * $GiB,
            '... raised to the 8 GiB minimum');
        like(join('', @WARN), qr/raising .* to 8 GiB, the smallest volume an MSA-DP\+ pool allows/,
            '... and the task log says why it is bigger than asked');
    }

    # The same disks on a pool without DP+ keep their own size.
    @WARN = ();
    my $efi = $P->alloc_image('r61', $r6, 101, 'raw', undef, 540672 / 1024);
    is(obj($N->pve_volname_to_array('r61', $efi))->{size}, 4 * $MiB,
        'on a RAID6 pool the EFI disk is only rounded up to the 4 MiB granularity');
    unlike(join('', @WARN), qr/raising/, '... with nothing to explain');

    # And a disk larger than the minimum is left alone on DP+.
    my $big = $P->alloc_image('dp1', $dp, 102, 'raw', undef, 10 * 1024 * 1024);
    is(obj($N->pve_volname_to_array('dp1', $big))->{size}, 10 * $GiB,
        'a disk above the minimum keeps its size on DP+');
}

# ---------------------------------------------------------------------------
# 2. The snapshot licence: the fake allows 3
# ---------------------------------------------------------------------------

{
    my $vol = $P->alloc_image('r61', $r6, 200, 'raw', undef, 1024 * 1024);
    my $snaps_before = grep { $_->{parent} } values %{ state()->{volumes} };

    my $ok = 0;
    my $err;
    for my $n (1 .. 4) {
        if (eval { $P->volume_snapshot($r6, 'r61', $vol, "s$n"); 1 }) { $ok++ }
        else { $err = $@; last }
    }
    cmp_ok($ok, '>=', 1, 'snapshots are taken while the licence allows');
    ok($err, 'and one past the licence limit is refused');
    like($err // '', qr/(\d+) of \1 licensed snapshots in use: the snapshot licence limit is reached/,
        "... and the message says so, from the array's own count");
    like($err // '', qr/linked clone counts/, '... including that a linked clone is one');

    # A refusal for another reason is not blamed on the licence.
    $P->volume_snapshot_delete($r6, 'r61', $vol, 's1');
    my $other = eval { $P->_api($r6, storeid => 'r61')->snapshot_create('no-such-volume', 'zz-x'); 1 } ? '' : $@;
    ok($other, 'a snapshot of a volume that does not exist is refused');
    unlike($other, qr/licen/i, '... and the licence is not named when it is not the cause');
}

# ---------------------------------------------------------------------------
# 3. The licence answer, read off what 'show license' could carry
# ---------------------------------------------------------------------------

{
    my $answer;
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::MSA::API::_cmd = sub { $answer };
    my $api = $API->new(portal => '127.0.0.1', username => 'u', password => 'p',
                        storeid => 'x', type => 'hpemsa');

    my @cases = (
        [ 'a licensed count',        { 'max-snapshots' => 512, 'in-use-snapshots' => 10 }, { max => 512, in_use => 10 } ],
        [ 'an unlicensed system',    { 'max-snapshots' => 0, 'base-max-snapshots' => 64, 'in-use-snapshots' => 64 }, { max => 64, in_use => 64 } ],
        [ 'no count in use',         { 'max-snapshots' => 64 }, undef ],
        [ 'a text count',            { 'max-snapshots' => 'N/A', 'in-use-snapshots' => 3 }, undef ],
        [ 'a structured count',      { 'max-snapshots' => [64], 'in-use-snapshots' => 3 }, undef ],
        [ 'no license object',       undef, undef ],
    );
    for my $c (@cases) {
        my ($what, $row, $want) = @$c;
        $answer = { license => [ $row // () ] };
        is_deeply($api->snapshot_licence, $want, "show license: $what");
    }
}

# ---------------------------------------------------------------------------
# 4. pool_is_dp_plus, read off what 'show disk-groups' could carry
# ---------------------------------------------------------------------------

{
    my $answer;
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::MSA::API::_cmd = sub { $answer };
    my $api = $API->new(portal => '127.0.0.1', username => 'u', password => 'p',
                        storeid => 'x', type => 'hpemsa');

    my $dg = sub { { 'object-name' => 'disk-group', name => 'dg', @_ } };
    my @cases = (
        [ 'a DP+ group by its number',     [ $dg->(pool => 'A', 'raidtype-numeric' => 2) ], 1 ],
        [ 'a DP+ group by its name',       [ $dg->(pool => 'A', raidtype => 'MSA-DP+') ], 1 ],
        [ 'a RAID6 group',                 [ $dg->(pool => 'A', raidtype => 'RAID6', 'raidtype-numeric' => 11) ], 0 ],
        [ 'one DP+ group among others',    [ $dg->(pool => 'A', 'raidtype-numeric' => 5),
                                             $dg->(pool => 'A', 'raidtype-numeric' => 2) ], 1 ],
        [ 'DP+ only in ANOTHER pool',      [ $dg->(pool => 'B', 'raidtype-numeric' => 2),
                                             $dg->(pool => 'A', 'raidtype-numeric' => 11) ], 0 ],
        [ 'a row that names no pool',      [ $dg->('raidtype-numeric' => 2) ], 1 ],
        [ 'no disk group at all',          [], undef ],
        [ 'only another pool\'s groups',   [ $dg->(pool => 'B', 'raidtype-numeric' => 11) ], undef ],
        [ 'a RAID number that is text',    [ $dg->(pool => 'A', 'raidtype-numeric' => 'x2') ], 0 ],
    );
    for my $c (@cases) {
        my ($what, $rows, $want) = @$c;
        $answer = { 'disk-groups' => $rows };
        is($api->pool_is_dp_plus('A'), $want, "show disk-groups: $what");
    }

    ok(!eval { $api->pool_is_dp_plus(''); 1 }, 'a pool name is required, never sent empty');
}

# ---------------------------------------------------------------------------
# 5. When DP+ cannot be established, the minimum applies anyway
# ---------------------------------------------------------------------------

{
    my $fake = bless {}, 'Test::DPApi';
    my $answer;
    { no strict 'refs'; *{'Test::DPApi::pool_is_dp_plus'} = sub { ref($answer) eq 'CODE' ? $answer->() : $answer } }

    my %seen;
    for my $c ([ 'DP+', 1, 8 * $GiB ], [ 'not DP+', 0, 0 ],
               [ 'no disk group listed', undef, 8 * $GiB ],
               [ 'could not ask', sub { die "timeout\n" }, 8 * $GiB ]) {
        my ($what, $a, $want) = @$c;
        $answer = $a;
        my $scfg = { 'hpe-portal' => "x$what", 'msa-pool' => 'A' };    # its own cache entry
        @WARN = ();
        is($P->_min_volume_size($scfg, $fake, storeid => "s$what"), $want,
            "minimum when the pool is $what");
        if (!defined $a || ref $a) {
            like(join('', @WARN), qr/cannot tell whether pool 'A' is MSA-DP\+/,
                '... and the operator is told it could not be established');
        }
    }

    # A failed answer is asked again next time, not remembered.
    my $calls = 0;
    $answer = sub { $calls++; die "timeout\n" };
    my $scfg = { 'hpe-portal' => 'retry', 'msa-pool' => 'A' };
    $P->_min_volume_size($scfg, $fake, storeid => 'retry') for 1 .. 2;
    is($calls, 2, 'a failure is not cached: the next allocation asks again');

    $calls = 0;
    $answer = sub { $calls++; 0 };
    $scfg = { 'hpe-portal' => 'cached', 'msa-pool' => 'A' };
    $P->_min_volume_size($scfg, $fake, storeid => 'cached') for 1 .. 3;
    is($calls, 1, 'a real answer is remembered, so an allocation burst asks once');
}

# ---------------------------------------------------------------------------
# 6. 1024 volumes per system
# ---------------------------------------------------------------------------

{
    my $answer;
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::MSA::API::_cmd = sub { $answer };
    my $api = $API->new(portal => '127.0.0.1', username => 'u', password => 'p',
                        storeid => 'x', type => 'hpemsa');

    my $pool = sub { my ($n, $v) = @_;
        { name => $n, 'total-size-numeric' => 2 ** 30, 'total-avail-numeric' => 2 ** 29,
          (defined $v ? (volumes => $v) : ()) } };

    $answer = { pools => [ $pool->('A', 600), $pool->('B', 330) ] };
    $api->get_managed_capacity(pool => 'A');
    is($api->system_volume_count, 930,
        'the count is summed over EVERY pool, not only this storage\'s: the ceiling is per system');

    $answer = { pools => [ $pool->('A'), $pool->('B', 'many') ] };
    $api->get_managed_capacity(pool => 'A');
    is($api->system_volume_count, undef, 'no numeric count is no count, not zero');

    my %warned;
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPEMSAPlugin::_warn_once = sub { $warned{ $_[2] } = $_[3] };
    for my $c ([ 500, 0 ], [ 921, 1 ], [ 1024, 1 ], [ undef, 0 ]) {
        my ($count, $want) = @$c;
        %warned = ();
        $P->_check_volume_ceiling({}, $count, storeid => 'ceil');
        is(exists $warned{'volume-ceiling'} ? 1 : 0, $want,
            'volume count ' . ($count // 'unknown') . ($want ? ' is reported' : ' is not'));
        like($warned{'volume-ceiling'}, qr/1024 volumes in its pools, of the 1024/,
            '... with the count and the ceiling in the message')
            if defined $count && $count == 1024;
    }
}

{
    # Through status(), from the listing it already makes: no extra call.
    my $seen = 0;
    my %calls;
    no warnings 'redefine';
    my $orig = \&PVE::Storage::Custom::HPE::MSA::API::_cmd;
    local *PVE::Storage::Custom::HPE::MSA::API::_cmd = sub {
        my ($self, $tokens) = @_;
        $calls{ join(' ', @$tokens[0, 1]) }++;
        return $orig->(@_);
    };
    my ($total, $free, $used, $active) = $P->status('r61', $r6, {});
    ok($active, 'status() works against the fake');
    ok(!$calls{'show volumes'} && !$calls{'show disk-groups'} && !$calls{'show license'},
        'and reading the volume count adds no call to the poll (rule 18)')
        or diag(join(', ', sort keys %calls));
}

# ---------------------------------------------------------------------------
# 7. Retention, names
# ---------------------------------------------------------------------------

{
    my $vol = $P->alloc_image('r61', $r6, 300, 'raw', undef, 1024 * 1024);
    is(obj($N->pve_volname_to_array('r61', $vol))->{retention}, 'never-delete',
        "every new volume's snapshots are never-delete by default");

    my $s = { %$r6, 'msa-snapshot-retention' => 'low' };
    my $low = $P->alloc_image('r61', $s, 301, 'raw', undef, 1024 * 1024);
    is(obj($N->pve_volname_to_array('r61', $low))->{retention}, 'low',
        '... and msa-snapshot-retention sets another when the operator asks');

    my @names = keys %{ state()->{volumes} };
    ok(scalar(@names) > 0, 'the array holds the names this file made');
    is_deeply([ grep { length($_) > 24 } @names ], [], 'every one fits 24 bytes');
    is_deeply([ grep { /\./ } @names ], [], 'and none has a dot, which <name>.* would make ambiguous');
}

# ---------------------------------------------------------------------------
# 8. RAM-state names: shortened names never collide, and never get reclaimed
#
# alloc_image reclaims an existing volume with a RAM-state volume's array
# name as the leftover of a failed attempt. When the name was truncated to
# 24 bytes, 'before-upgrade' and 'before-update' were the same array volume:
# taking the second snapshot DELETED the first one's RAM state.
# ---------------------------------------------------------------------------

{
    # alloc_image waits for a dictated volume's device at once, because PVE
    # writes into it the moment the call returns; there is no device here.
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::Common::BlockBase::wait_for_multipath_device =
        sub { '/dev/mapper/' . $_[0] };
    local *PVE::Storage::Custom::HPEMSAPlugin::_rescan_transport = sub { 1 };

    my $state = sub { 'vm-400-state-' . $_[0] };
    my $array = sub { $N->pve_volname_to_array('r61', $state->($_[0])) };

    isnt($array->('before-upgrade'), $array->('before-update'),
        'two snapshot names alike in their first characters get different RAM-state volumes');
    ok($N->state_name_is_exact('r61', 400, 'snap1'), 'a short name is kept as it is');
    ok(!$N->state_name_is_exact('r61', 400, 'before-upgrade'), '... a long one is not');

    # Disjoint by length: no exact name equals a digest, whatever it spells.
    my ($prefix_len) = length($N->volume_prefix('r61') . '400-st-');
    my $budget = $N->max_volume_name_length - $prefix_len;
    for my $n (map { "x$_" } 1 .. 300) {
        my $e = $N->encode_state_name('r61', 400, $n);
        my $exact = $N->state_name_is_exact('r61', 400, $n);
        my $suffix = length($e) - $prefix_len;
        if ($exact) { die "exact '$n' at budget length" if $suffix >= $budget }
        else        { die "digest '$n' not at budget length" if $suffix != $budget }
    }
    pass('every exact name is shorter than the budget, every digest fills it');

    my $first = $P->alloc_image('r61', $r6, 400, 'raw', $state->('before-upgrade'), 4096);
    my $second = eval { $P->alloc_image('r61', $r6, 400, 'raw', $state->('before-update'), 4096) };
    ok($second, 'the second snapshot\'s RAM state is created') or diag($@);
    ok(obj($array->('before-upgrade')), "... and the first snapshot's RAM state is still on the array");

    # A leftover whose name was shortened is never reclaimed: it cannot be
    # told apart from another snapshot's state.
    @WARN = ();
    my $again = eval { $P->alloc_image('r61', $r6, 400, 'raw', $state->('before-upgrade'), 4096); 1 };
    my $err = $@;
    ok(!$again, 'a RAM-state volume whose shortened name exists is refused, not reclaimed');
    like($err, qr/shortened to fit .* not reclaimed/s, '... and the message says why');
    ok(obj($array->('before-upgrade')), '... and the volume is untouched');
    unlike(join('', @WARN), qr/Reclaiming/, '... with no reclaim attempted');

    # An exact name proves whose leftover it is, and is reclaimed as before.
    $P->alloc_image('r61', $r6, 400, 'raw', $state->('snap1'), 4096);
    @WARN = ();
    ok(eval { $P->alloc_image('r61', $r6, 400, 'raw', $state->('snap1'), 4096); 1 },
        'a leftover with an exact RAM-state name is reclaimed') or diag($@);
    like(join('', @WARN), qr/Reclaiming orphaned volume/, '... and the task log says so');
}

done_testing();

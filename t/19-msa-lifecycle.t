#!/usr/bin/perl
# A whole VM's life on an HPE MSA: the real plugin, the real client and the
# real HTTPS transport, against the refusing fake MSA (t/fake/msa.py).
#
# Only the node's own devices are stubbed — there is no LUN to find. Every
# array call goes over the wire, and the fake refuses what HPE's CLI Reference
# Guide says the MSA refuses: a name over 24 bytes for a snapshot, a delete
# while a child snapshot exists, a mapped delete, a bare host name where
# '<host>.*' belongs, a rollback without 'prompt yes'. Those refusals are what
# this test is for; dellemc's lifecycle tests found defects only where the
# fake array said no.
#
# What is specific to this family and checked here:
#
#   - a PVE snapshot's name does not carry its volume's (24 bytes), so which
#     volume it belongs to comes from the array's 'volume-parent' in the
#     SNAPSHOTS basetype — the VOLUMES basetype's field of the same name is a
#     serial number, and the fake reports it that way;
#   - a snapshot this plugin did not make is never listed, never purged and
#     never deleted, even when it hangs off a volume this storage owns;
#   - 'msa-snapshot-retention' reaches 'create volume'.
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
use PVE::Storage::Custom::HPEMSAPlugin;
use PVE::Storage::Custom::HPE::MSA::Naming;

my $P = 'PVE::Storage::Custom::HPEMSAPlugin';
my $N = 'PVE::Storage::Custom::HPE::MSA::Naming';
my $B = 'PVE::Storage::Custom::HPE::Common::BlockBase';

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
                '--cert', $cert, '--max-sessions', '6');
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

sub on_array { return [ sort keys %{ state()->{volumes} } ] }
sub obj      { return state()->{volumes}{ $_[0] } }

# The operator's own hand, through the same transport: a command this plugin
# would never send.
sub operator {
    my ($scfg, @tokens) = @_;
    return $P->_api($scfg, storeid => 'operator')->_cmd(\@tokens);
}

# ---------------------------------------------------------------------------
# The node: no devices, one initiator
# ---------------------------------------------------------------------------

no warnings 'redefine', 'once';
local *PVE::Storage::Custom::HPEMSAPlugin::_password = sub { 'Abcd_1234' };
local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids =
    sub { [ 'iqn.1993-08.org.debian:01:lifecycle' ] };
local *PVE::Storage::Custom::HPE::Common::BlockBase::cleanup_lun_devices = sub { 1 };
local *PVE::Storage::Custom::HPE::Common::BlockBase::get_multipath_device = sub { undef };
local *PVE::Storage::Custom::HPE::Common::BlockBase::get_multipath_slaves = sub { [] };
local *PVE::Storage::Custom::HPE::Common::BlockBase::is_block_device = sub { 0 };
local *PVE::Storage::Custom::HPE::Common::BlockBase::is_device_in_use = sub { 0 };
# status() forks a background orphan pass that would outlive the fake.
local *PVE::Storage::Custom::HPE::Common::BlockBase::_spawn_background_reaper = sub { 1 };
use warnings 'redefine';

my $store = 'msa1';
my $scfg  = {
    'hpe-portal'       => "127.0.0.1:$port",
    'hpe-username'     => 'manage',
    'hpe-cluster-name' => 'pve',
    'hpe-protocol'     => 'iscsi',
    'msa-pool'         => 'A',
};

# activate_storage creates this node's host object before anything is
# allocated (BlockBase::_ensure_host_throttled); alloc_image maps straight
# away, and the fake refuses a map to a host that does not exist.
my $HOST = $P->_array_ensure_host($scfg, $store);
ok($HOST && state()->{hosts}{$HOST}, "activation creates this node's host on the array");

# ---------------------------------------------------------------------------
# 1. A disk, a snapshot, a resize, a rollback, and the disk deleted with its
#    snapshot
# ---------------------------------------------------------------------------

my $disk = $P->alloc_image($store, $scfg, 100, 'raw', undef, 1024 * 1024);
is($disk, 'vm-100-disk-0', 'the first disk is disk-0');
my $vol = 'pve-msa1-100-d0';
is_deeply(on_array(), [$vol], 'it exists on the array under the compact name');
cmp_ok(length($vol), '<=', 24, 'within 24 bytes, so a clone of it can be made');
is(obj($vol)->{pool}, 'A', "in the storage's pool");
is(obj($vol)->{retention}, 'never-delete',
    "with snapshot-retention-priority never-delete, so the array never drops a PVE snapshot");
is(obj($vol)->{size}, 1024 ** 3, 'and the size PVE asked for');

$P->volume_snapshot($scfg, $store, $disk, 'before');
my $snap = $N->encode_snapshot_name($vol, 'before');
cmp_ok(length($snap), '<=', 24, "the snapshot's name fits 24 bytes");
is(obj($snap)->{parent}, $vol, 'and the array has it as a child of the disk');

my $images = $P->list_images($store, $scfg, 100);
is_deeply([ map { $_->{volid} } @$images ], ['msa1:vm-100-disk-0'],
    'a snapshot is a volume on the array, but is not listed as a disk');

my $snaps = $P->volume_snapshot_list($scfg, $store, $disk);
is_deeply([ map { $_->{name} // $_ } (ref($snaps) eq 'HASH' ? sort keys %$snaps : @$snaps) ],
    ['before'], "PVE's snapshot list names it as PVE did, though the array name does not carry the disk's");

$P->volume_resize($scfg, $store, $disk, 2 * 1024 ** 3, 0);
is(obj($vol)->{size}, 2 * 1024 ** 3,
    'a resize ends at the size asked for, though the MSA takes the amount to ADD');

ok(eval { $P->volume_snapshot_rollback($scfg, $store, $disk, 'before'); 1 },
    "rollback is accepted by an array that requires 'prompt yes'")
    or diag($@);

$P->free_image($store, $scfg, $disk, 0, 'raw');
is_deeply(on_array(), [],
    'deleting the disk deletes its snapshot first; the array refuses the other order');

# ---------------------------------------------------------------------------
# 2. Template and linked clone: a clone IS a snapshot here
# ---------------------------------------------------------------------------

$P->alloc_image($store, $scfg, 200, 'raw', undef, 1024 * 1024);
my $base = $P->create_base($store, $scfg, 'vm-200-disk-0');
is($base, 'base-200-disk-0', 'the disk becomes a base image');
my $bvol   = 'pve-msa1-200-d0';
my $marker = $N->encode_base_snapshot_name($bvol);
ok(obj($marker), 'with its template marker on the array');
is(obj($marker)->{parent}, $bvol, '... as a snapshot of the template');

my $clone = $P->clone_image($scfg, $store, $base, 201);
is($clone, 'base-200-disk-0/vm-201-disk-0', 'the clone carries its base');
is(obj('pve-msa1-201-d0')->{parent}, $marker,
    'and on the array it is a snapshot of the marker, with no data copied');
is(scalar(@{ $P->list_images($store, $scfg, 201) }), 1,
    'a clone has a volume-shaped name and is listed as a disk');

ok(!eval { $P->free_image($store, $scfg, $base, 1, 'raw'); 1 },
    'the template cannot be deleted while a clone hangs off it');
ok(obj($bvol) && obj($marker), '... and it survives, marker and all');

$P->free_image($store, $scfg, $clone, 0, 'raw');
ok(!obj('pve-msa1-201-d0'), 'the clone deletes');
$P->free_image($store, $scfg, $base, 1, 'raw');
is_deeply(on_array(), [], 'and then the template, marker included');

# ---------------------------------------------------------------------------
# 3. Reading a snapshot (vzdump's snapshot mode) and deleting it
# ---------------------------------------------------------------------------

$P->alloc_image($store, $scfg, 300, 'raw', undef, 1024 * 1024);
$P->volume_snapshot($scfg, $store, 'vm-300-disk-0', 'vzdump');
my ($temp) = $P->_prepare_snapshot_access($scfg, $store, 'vm-300-disk-0', 'vzdump');
ok($temp && obj($temp), 'reading a snapshot makes a temporary clone of it');
cmp_ok(length($temp // ''), '<=', 24, '... whose name also fits');

$P->volume_snapshot_delete($scfg, $store, 'vm-300-disk-0', 'vzdump');
ok(!obj($temp), 'deleting the snapshot releases that clone first (rule 16)');
is_deeply(on_array(), ['pve-msa1-300-d0'], 'leaving only the disk');

# ---------------------------------------------------------------------------
# 4. A snapshot this plugin did not make
# ---------------------------------------------------------------------------

{
    # The operator snapshots a PVE disk by hand.
    operator($scfg, 'create', 'snapshots', 'volumes', 'pve-msa1-300-d0', 'operator-snap');

    my $list = $P->volume_snapshot_list($scfg, $store, 'vm-300-disk-0');
    my @names = ref($list) eq 'HASH' ? keys %$list : map { $_->{name} // $_ } @$list;
    is_deeply(\@names, [], "an operator's snapshot is not reported to PVE as one of its own");

    ok(!eval { $P->free_image($store, $scfg, 'vm-300-disk-0', 0, 'raw'); 1 },
        'the disk cannot be deleted while it carries it');
    ok(obj('operator-snap'), "and the operator's snapshot was not purged to make way");
    ok(obj('pve-msa1-300-d0'), '... nor the disk deleted');

    # A name that decodes as ours — this storage's tag, a plausible key —
    # but was not made for this volume. The tag is ten bits; it is not
    # authority to delete.
    my $tag = $N->storage_tag($store);
    my $fake = $tag . 'aaaaaa-x';
    isnt($N->encode_snapshot_name('pve-msa1-300-d0', 'x'), $fake,
        '(the forged name is not the real one)');
    operator($scfg, 'create', 'snapshots', 'volumes', 'pve-msa1-300-d0', $fake);
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $fake); 1 },
        "a snapshot carrying this storage's tag but not this volume's key is not deleted");
    like($@, qr/Refusing to delete snapshot/, '... and the refusal says why');
    ok(obj($fake), '... and it is still there');

    operator($scfg, 'delete', 'snapshot', $fake);
    operator($scfg, 'delete', 'snapshot', 'operator-snap');
    $P->free_image($store, $scfg, 'vm-300-disk-0', 0, 'raw');
    is_deeply(on_array(), [], 'with them gone, the disk deletes');
}

# ---------------------------------------------------------------------------
# 5. Two storages on one pool do not see each other
# ---------------------------------------------------------------------------

{
    $P->alloc_image('msa1', $scfg, 400, 'raw', undef, 1024 * 1024);
    $P->alloc_image('msa2', $scfg, 400, 'raw', undef, 1024 * 1024);
    $P->volume_snapshot($scfg, 'msa1', 'vm-400-disk-0', 'snap1');

    is_deeply([ map { $_->{volid} } @{ $P->list_images('msa2', $scfg) } ],
        ['msa2:vm-400-disk-0'], "a storage lists only its own disks");

    my $other = $N->encode_snapshot_name('pve-msa1-400-d0', 'snap1');
    ok(!$N->is_pve_managed_volume($other, 'msa2'),
        "msa2's ownership gate refuses msa1's snapshot by its tag");

    $P->free_image('msa2', $scfg, 'vm-400-disk-0', 0, 'raw');
    ok(obj($other) && obj('pve-msa1-400-d0'), "deleting msa2's disk leaves msa1's alone");
    $P->free_image('msa1', $scfg, 'vm-400-disk-0', 0, 'raw');
    is_deeply(on_array(), [], 'and msa1 cleans up its own');
}

# ---------------------------------------------------------------------------
# 6. Hosts and mappings
# ---------------------------------------------------------------------------

{
    my $host = $P->_array_ensure_host($scfg, $store);
    ok($host, 'the node gets a host object');
    ok(state()->{hosts}{$host}, '... which exists on the array');
    is($P->_array_ensure_host($scfg, $store), $host, 'and a second activation reuses it');

    $P->alloc_image($store, $scfg, 500, 'raw', undef, 1024 * 1024);
    $P->alloc_image($store, $scfg, 500, 'raw', undef, 1024 * 1024);

    ok($P->_array_map_to_host($scfg, 'pve-msa1-500-d0', $host), 'a volume maps');
    ok($P->_array_map_to_host($scfg, 'pve-msa1-500-d1', $host), 'and a second one');
    my %lun = map { $_->{volume} => $_->{lun} } @{ state()->{maps} };
    isnt($lun{'pve-msa1-500-d0'}, $lun{'pve-msa1-500-d1'},
        'on different LUNs, which the array insists on');

    ok($P->_array_is_mapped($scfg, 'pve-msa1-500-d0', $host),
        "'show maps' is read back as mapped, through the placeholder row");
    ok($P->_array_map_to_host($scfg, 'pve-msa1-500-d0', $host),
        'mapping again is a no-op, not a LUN collision');
    is(scalar(@{ state()->{maps} }), 2, '... and adds nothing');

    # The array refuses to delete a mapped volume; free_image unmaps from
    # every host first (rule 12), so the delete goes through.
    ok(eval { $P->free_image($store, $scfg, 'vm-500-disk-0', 0, 'raw'); 1 },
        'a mapped disk deletes')
        or diag($@);
    ok(!obj('pve-msa1-500-d0'), '... and is gone from the array');
    ok(!grep({ $_->{volume} eq 'pve-msa1-500-d0' } @{ state()->{maps} }),
        '... with no mapping left behind');

    ok($P->_array_unmap_from_host($scfg, 'pve-msa1-500-d1', $host), 'a volume unmaps');
    ok(!$P->_array_is_mapped($scfg, 'pve-msa1-500-d1', $host), '... and reads back as unmapped');
    ok($P->_array_unmap_from_host($scfg, 'pve-msa1-500-d1', $host),
        'unmapping again succeeds without asking the array to');

    $P->free_image($store, $scfg, 'vm-500-disk-1', 0, 'raw');
    is_deeply(on_array(), [], 'the second disk deletes too');
    is_deeply(state()->{maps}, [], 'and no mapping is left');
}

# A node that already is a host under another name, over the wire: the real
# client against a fake that refuses a second membership with the code and in
# the language the first real MSA did (2070 FC, 2026-12-30).
{
    no warnings 'redefine';
    my @ww = ('10000090fa000a01', '10000090fa000a02');
    local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids = sub { [@ww] };
    use warnings 'redefine';
    my $fc  = { %$scfg, 'hpe-protocol' => 'fc', 'hpe-cluster-name' => 'c2' };
    my $api = $P->_api($fc, storeid => $store);

    $api->host_create('LAB_SRV_B', \@ww);
    ok(!eval { $api->host_create('pve-c2-x', \@ww); 1 }, 'an initiator is in one host only');
    is($api->last_return_code, -10388, '... refused with the code a real MSA gave');

    is($P->_array_ensure_host($fc, $store), 'LAB_SRV_B', "the node's existing host is used");
    ok(!state()->{hosts}{ $P->_generated_host_name($fc) }, '... and no second one created');
    $P->alloc_image($store, $fc, 510, 'raw', undef, 1024 * 1024);
    is_deeply([ map { $_->{host} } grep { $_->{volume} eq 'pve-msa1-510-d0' } @{ state()->{maps} } ],
        ['LAB_SRV_B'], '... where a new disk is mapped');
    ok(eval { $P->free_image($store, $fc, 'vm-510-disk-0', 0, 'raw'); 1 }, '... and deletes again')
        or diag($@);
    $P->_forget_resolved_host($store);
    $P->_unpublish_resolved_host($store);
}

# ---------------------------------------------------------------------------
# 7. Capacity, and the sessions given back
# ---------------------------------------------------------------------------

{
    my ($total, $free, $used, $active) = $P->status($store, $scfg, {});
    ok($active, 'status() reports the storage active');
    cmp_ok($total, '>', 0, '... with the pool\'s capacity');

    # One client per storage (msa1, msa2), one health client, and this
    # test's own 'operator': each holds one session, and no more. Before
    # 0.4.0 the data-path clients were wrongly shared between storages, which
    # is why four used to be enough.
    cmp_ok(state()->{sessions}, '<=', 6,
        'one session per client, never more than the array allows');
}

# ---------------------------------------------------------------------------
# 8. The host exists, but this plugin cannot see it (dellemc, from an ME4024)
# ---------------------------------------------------------------------------

{
    my $API = 'PVE::Storage::Custom::HPE::MSA::API';
    my @added;

    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::MSA::API::host_get_by_name = sub { undef };
    local *PVE::Storage::Custom::HPE::MSA::API::host_create_or_exists = sub { 0 };
    local *PVE::Storage::Custom::HPE::MSA::API::host_add_initiators =
        sub { push @added, @{ $_[2] }; 1 };

    my $name = eval { $P->_array_ensure_host($scfg, $store) };
    is($@, '', 'activation is not failed by a host the plugin cannot read');
    ok($name && @added, "... once this node's initiators are attached to it");

    local *PVE::Storage::Custom::HPE::MSA::API::host_add_initiators =
        sub { die "refused by the array\n" };
    $name = eval { $P->_array_ensure_host($scfg, $store) };
    ok(!$name, 'and when even that is refused, the host is not used');
    like($@, qr/cannot read it back/, '... and the operator is told what to look at');
}

done_testing();

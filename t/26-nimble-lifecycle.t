#!/usr/bin/perl
# A whole VM's life on an HPE Nimble / Alletra 5000/6000 group: the real
# plugin, the real client and the real HTTPS transport, against the refusing
# fake group (t/fake/nimble.py).
#
# Only the node's own devices are stubbed - there is no LUN to find. Every
# array call goes over the wire, and the fake refuses what spec chapter 13
# says NimbleOS refuses: an online volume deleted or restored, an offline
# while an initiator is connected (unless 'force', which it records as a
# violation), a volume whose snapshot was cloned deleted, a snapshot listing
# without a volume. It also does what the real one does that a careless
# client would not notice: a clone inherits its parent's access control
# records, an ACR without an igroup grants every initiator, and apply_to
# defaults to 'both'. Each of those is recorded, and asserted never to have
# happened.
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
use PVE::Storage::Custom::HPENimblePlugin;
use PVE::Storage::Custom::HPE::Nimble::Naming;

my $P = 'PVE::Storage::Custom::HPENimblePlugin';
my $N = 'PVE::Storage::Custom::HPE::Nimble::Naming';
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
my $pid = open2($out, $in, 'python3', 't/fake/nimble.py', '--port', '0',
                '--cert', $cert, '--max-sessions', '8');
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
    local $?;
    if ($pid) {
        kill('TERM', $pid);
        for (1 .. 20) { last if waitpid($pid, POSIX::WNOHANG()) == $pid; select(undef, undef, undef, 0.1) }
        kill('KILL', $pid);
        waitpid($pid, POSIX::WNOHANG());
    }
}

my $UA = LWP::UserAgent->new(timeout => 5, ssl_opts => {
    verify_hostname => 0, SSL_verify_mode => 0 });

sub state {
    my $r = $UA->get("https://127.0.0.1:$port/fake/state");
    die "fake state: " . $r->status_line unless $r->is_success;
    return decode_json($r->decoded_content(charset => 'none'));
}

sub control {
    my (%c) = @_;
    my $r = $UA->post("https://127.0.0.1:$port/fake/control",
        'Content-Type' => 'application/json', Content => encode_json({ data => \%c }));
    die "control failed: " . $r->status_line . "\n" unless $r->is_success;
    return;
}

sub vol  { my ($n) = @_; my ($v) = grep { $_->{name} eq $n } @{ state()->{volumes} }; return $v }
sub vols { return [ sort map { $_->{name} } @{ state()->{volumes} } ] }
sub snaps_of {
    my ($n) = @_;
    my $s = state();
    my ($v) = grep { $_->{name} eq $n } @{ $s->{volumes} } or return [];
    return [ sort map { $_->{name} } grep { $_->{vol_id} eq $v->{id} } @{ $s->{snapshots} } ];
}
sub acr_groups {
    my ($n) = @_;
    my $s = state();
    my ($v) = grep { $_->{name} eq $n } @{ $s->{volumes} } or return [];
    return [ sort map { $_->{initiator_group_name} // '(none)' }
             grep { $_->{vol_id} eq $v->{id} } @{ $s->{acrs} } ];
}

# ---------------------------------------------------------------------------
# The node: no devices, one initiator
# ---------------------------------------------------------------------------

my $IQN = 'iqn.1993-08.org.debian:01:lifecycle';

no warnings 'redefine', 'once';
*PVE::Storage::Custom::HPENimblePlugin::_password = sub { 'Nimble_1234' };
*PVE::Storage::Custom::HPENimblePlugin::_initiator_ids = sub { [ $IQN ] };
# The real wait is 30s; the refusal cases below need it to run out.
*PVE::Storage::Custom::HPENimblePlugin::_connection_wait = sub { 2 };
for my $ns ($B, $P) {
    no strict 'refs';
    *{"${ns}::cleanup_lun_devices"}  = sub { 1 };
    *{"${ns}::get_multipath_device"} = sub { undef };
    *{"${ns}::get_multipath_slaves"} = sub { [] };
    *{"${ns}::get_device_by_wwid"}   = sub { undef };
    *{"${ns}::is_block_device"}      = sub { 0 };
    *{"${ns}::is_device_in_use"}     = sub { 0 };
    *{"${ns}::remove_scsi_device"}   = sub { 1 };
}
# status() forks a background orphan pass that would outlive the fake.
*PVE::Storage::Custom::HPE::Common::BlockBase::_spawn_background_reaper = sub { 1 };
# activate_storage's node-side steps: nothing on this node is touched.
my @NODE;
*PVE::Storage::Custom::HPE::Common::BlockBase::_ensure_multipath_config = sub { push @NODE, 'drop-in'; 1 };
*PVE::Storage::Custom::HPE::Common::BlockBase::get_sessions = sub { [] };
*PVE::Storage::Custom::HPE::Common::BlockBase::is_portal_logged_in = sub { push @NODE, "login $_[0] $_[1]"; 1 };
use warnings 'redefine';

my @WARN;
$SIG{__WARN__} = sub { push @WARN, $_[0] };

# Its own storage id: the run directory, and the warn-once flags in it, are
# shared by every test file of one 'make unit'.
my $ST   = 'nlc1';
my $SCFG = {
    'hpe-portal'       => "127.0.0.1:$port",
    'hpe-username'     => 'admin',
    'hpe-cluster-name' => 'c1',
    'hpe-protocol'     => 'iscsi',
    'nimble-pool'      => 'default',
};
my $HOST = $N->encode_host_name('c1', PVE::INotify::nodename());

sub api { return $P->_api($SCFG, storeid => 'operator') }

# Each section runs in its own block, so that one that dies - which is what
# a seeded defect usually does - is reported as a failure and the sections
# after it still run.
sub block {
    my ($code) = @_;
    my (undef, undef, $line) = caller;
    return if eval { $code->(); 1 };
    my $err = $@;
    fail("the section starting at line $line ran to the end without dying");
    diag($err);
    return;
}

# ---------------------------------------------------------------------------
# 0. Activation, against the group's settings
# ---------------------------------------------------------------------------

ok(eval { $P->activate_storage($ST, $SCFG); 1 }, 'the storage activates') or diag($@);
ok((grep { /^login 127\.0\.0\.2[12]:3260 iqn\.2007-11\.com\.nimblestorage:fake-group/ } @NODE),
    'it logs in to the group target on the data addresses of the active configuration');
ok(!(grep { /127\.0\.0\.(?:5|99)\b/ } @NODE),
    'never to a management-only or a backup-configuration address');
my ($ig) = grep { $_->{name} eq $HOST } @{ state()->{igroups} };
ok($ig, "this node's initiator group was created: $HOST");
is($ig->{access_protocol}, 'iscsi', '... for iSCSI');
is_deeply([ map { $_->{iqn} } @{ $ig->{iscsi_initiators} } ], [$IQN], "... holding this node's IQN");

for my $case ([ { group_target_enabled => JSON::false }, qr/group_target_enabled/ ],
              [ { unique_name_enabled => JSON::true }, qr/unique_name_enabled/ ]) {
    my ($set, $re) = @$case;
    control(group => $set);
    @NODE = ();
    ok(!eval { $P->activate_storage('nim-x', $SCFG); 1 }, 'refused: ' . join(',', keys %$set));
    like($@, $re, '... naming the setting');
    is_deeply(\@NODE, [], '... before any login or drop-in');
    control(group => { group_target_enabled => JSON::true, unique_name_enabled => JSON::false });
}

# ---------------------------------------------------------------------------
# 1. A disk, a snapshot, a resize, a rollback
# ---------------------------------------------------------------------------

my $disk = $P->alloc_image($ST, $SCFG, 100, 'raw', undef, 1024 * 1024);
is($disk, 'vm-100-disk-0', 'the first disk is disk-0');
my $VOL = $N->encode_volume_name($ST, 100, 0);
my $v = vol($VOL);
ok($v, "it exists on the array as $VOL");
is($v->{size}, 1024, 'its size in MiB');
is($v->{pool_name}, 'default', 'in the pool nimble-pool names');
is($v->{iscsi_target_scope}, 'group', 'exported under the group-scoped target');
like($v->{description}, qr/Proxmox VE storage \Q$ST\E/, 'described as this storage');
is_deeply(acr_groups($VOL), [$HOST], 'mapped to this node through its initiator group');

my @images = map { $_->{volid} } @{ $P->list_images($ST, $SCFG, 100) };
is_deeply(\@images, ["$ST:vm-100-disk-0"], 'listed');

my ($total, $free, $used, $active) = $P->status($ST, $SCFG);
is($total, 10 * 2**40, "status() reports the pool's capacity");
ok($active, '... and the storage active');

$P->volume_snapshot($SCFG, $ST, $disk, 'before');
my $SNAP = $N->encode_snapshot_name($VOL, 'before');
is_deeply(snaps_of($VOL), [$SNAP], 'the snapshot exists under the volume');
my ($srow) = grep { $_->{name} eq $SNAP } @{ state()->{snapshots} };
is($srow->{expiry_after}, 0, 'with expiry_after 0: the group autoclean never deletes it');
is_deeply([ map { $_->{name} } @{ $P->volume_snapshot_list($SCFG, $ST, $disk) } ], ['before'],
    "PVE's snapshot list names it as PVE did");

$P->volume_resize($SCFG, $ST, $disk, 2 * 1024 ** 3, 0);
is(vol($VOL)->{size}, 2048, 'resized to the absolute size asked for');

# Rollback while the array still counts a connection: refused, and nothing
# restored. The plugin removed every mapping first, so the volume is left
# online and unmapped - the next activate_volume maps it again.
control(connections => { $VOL => 1 });
ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, $disk, 'before'); 1 },
    'rollback while the array counts a connection is refused');
like($@, qr/still counts 1 connection/, '... saying so');
ok(!vol($VOL)->{restored_from}, '... nothing was restored');
ok(vol($VOL)->{online}, '... the volume is still online');

control(connections => {});
$P->_array_map_to_host($SCFG, $VOL, $HOST, storeid => $ST);
ok(eval { $P->volume_snapshot_rollback($SCFG, $ST, $disk, 'before'); 1 }, 'rollback')
    or diag($@);
is(vol($VOL)->{restored_from}, $SNAP, 'the array restored the snapshot');
ok(vol($VOL)->{online}, 'the volume is online again');
is_deeply(acr_groups($VOL), [], 'and unmapped: the next start of the guest maps it');

# ---------------------------------------------------------------------------
# 2. Template and linked clone: the clone carries none of the template's
#    mappings, even when the array would inherit them
# ---------------------------------------------------------------------------

my $op = api();

block(sub {
    $op->host_create('esx-by-hand', ['iqn.1998-01.com.vmware:esx1'], protocol => 'iscsi');

    $P->alloc_image($ST, $SCFG, 200, 'raw', undef, 1024 * 1024);
    my $BVOL = $N->encode_volume_name($ST, 200, 0);
    $op->volume_map($BVOL, 'esx-by-hand', protocol => 'iscsi');
    is_deeply(acr_groups($BVOL), [sort('esx-by-hand', $HOST)],
        'the template is also mapped to a group an operator made');

    my $base = $P->create_base($ST, $SCFG, 'vm-200-disk-0');
    is($base, 'base-200-disk-0', 'the disk becomes a template');
    my $MARKER = $N->encode_base_snapshot_name($BVOL);
    is_deeply(snaps_of($BVOL), [$MARKER], 'with its marker snapshot');

    my $clone = $P->clone_image($SCFG, $ST, $base, 201);
    is($clone, 'base-200-disk-0/vm-201-disk-0', 'a linked clone carries its base');
    my $CVOL = $N->encode_volume_name($ST, 201, 0);
    is(vol($CVOL)->{base_snap_name}, $MARKER, 'the array made it from the marker');
    is_deeply(acr_groups($CVOL), [$HOST],
        "it is mapped to this node only: not to the template's other host");

    control(old_inherit_acl => JSON::true);
    my $clone2 = $P->clone_image($SCFG, $ST, $base, 202);
    my $C2VOL = $N->encode_volume_name($ST, 202, 0);
    is_deeply(acr_groups($C2VOL), [$HOST],
        'a firmware that refuses inherit_acl: the inherited records are removed');
    like(join('', @WARN), qr/refused 'inherit_acl'/, '... and the operator is told once');
    control(old_inherit_acl => JSON::false);

    my %listed = map { $_->{volid} => 1 } @{ $P->list_images($ST, $SCFG) };
    ok($listed{"$ST:base-200-disk-0"}, 'the template is listed as a base image');
    ok($listed{"$ST:base-200-disk-0/vm-201-disk-0"}, 'the clone under the volid PVE stores');

    # The template cannot go while a clone depends on its marker - and it must
    # be left ONLINE, because the clones still read through it.
    ok(!eval { $P->free_image($ST, $SCFG, 'base-200-disk-0', 1, 'raw'); 1 },
        'the template is not deleted while a clone exists');
    ok(vol($BVOL), '... it is still there');
    ok(vol($BVOL)->{online}, '... and online again after the refused delete');
    is_deeply(snaps_of($BVOL), [$MARKER], '... with its marker');

    $P->free_image($ST, $SCFG, 'base-200-disk-0/vm-201-disk-0', 0, 'raw');
    $P->free_image($ST, $SCFG, 'base-200-disk-0/vm-202-disk-0', 0, 'raw');
    ok(!vol($CVOL) && !vol($C2VOL), 'the clones are deleted');
    $op->volume_unmap($BVOL, 'esx-by-hand');
    ok(eval { $P->free_image($ST, $SCFG, 'base-200-disk-0', 1, 'raw'); 1 },
        'then the template goes, marker and all') or diag($@);
    ok(!vol($BVOL), '... gone');
});

# ---------------------------------------------------------------------------
# 3. A clone of a named snapshot is a volume of its own, of the source's size
# ---------------------------------------------------------------------------

block(sub {
    my $copy = $P->clone_image($SCFG, $ST, $disk, 300, 'before');
    is($copy, 'vm-300-disk-0', 'a clone of a snapshot is a plain disk');
    my $COPY = $N->encode_volume_name($ST, 300, 0);
    is(vol($COPY)->{size}, vol($VOL)->{size}, "the source's size");

    ok(!eval { $P->free_image($ST, $SCFG, $disk, 0, 'raw'); 1 },
        'the source cannot go while a clone reads its snapshot');
    ok(vol($VOL)->{online}, '... and it is left online');

    $P->free_image($ST, $SCFG, $copy, 0, 'raw');
});

# ---------------------------------------------------------------------------
# 4. Delete with snapshots; and an operator's snapshot is not this plugin's
# ---------------------------------------------------------------------------

block(sub {
    $op->snapshot_create($VOL, 'operator-made');
    ok(!eval { $P->free_image($ST, $SCFG, $disk, 0, 'raw'); 1 },
        "a volume with a snapshot this plugin did not make is not deleted");
    like($@, qr/operator-made/, '... naming it');
    ok(vol($VOL)->{online}, '... the volume is online');
    is_deeply(snaps_of($VOL), ['operator-made'],
        "... though this plugin's own snapshot was purged first, as the order requires");
    $op->snapshot_delete($VOL, 'operator-made');

    $P->volume_snapshot($SCFG, $ST, $disk, 'again');
    ok(eval { $P->free_image($ST, $SCFG, $disk, 0, 'raw'); 1 }, 'a disk with snapshots is deleted')
        or diag($@);
    ok(!vol($VOL), '... the volume is gone');
    is_deeply([ grep { index($_->{name}, $VOL) == 0 } @{ state()->{snapshots} } ], [],
        '... and its snapshots');

    # Delete while a connection is counted: refused, online, and nothing lost.
    my $d2 = $P->alloc_image($ST, $SCFG, 400, 'raw', undef, 1024 * 1024);
    my $V2 = $N->encode_volume_name($ST, 400, 0);
    control(connections => { $V2 => 1 });
    ok(!eval { $P->free_image($ST, $SCFG, $d2, 0, 'raw'); 1 },
        'a delete while the array counts a connection is refused');
    ok(vol($V2) && vol($V2)->{online}, '... the volume is there and online');
    control(connections => {});

    control(hide_num_connections => JSON::true);
    ok(!eval { $P->free_image($ST, $SCFG, $d2, 0, 'raw'); 1 },
        'a delete when the array does not report connections is refused');
    like($@, qr/does not report how many initiators/, '... saying it cannot tell');
    ok(vol($V2) && vol($V2)->{online}, '... the volume is there and online');
    control(hide_num_connections => JSON::false);

    ok(eval { $P->free_image($ST, $SCFG, $d2, 0, 'raw'); 1 }, 'and deleted once it does') or diag($@);
});

# ---------------------------------------------------------------------------
# 5. Absent and unreachable are different answers (rule 21a)
# ---------------------------------------------------------------------------

block(sub {
    @WARN = ();
    ok(eval { $P->free_image($ST, $SCFG, 'vm-999-disk-0', 0, 'raw'); 1 },
        'freeing a disk the array does not have succeeds');
    like(join('', @WARN), qr/not on the array/, '... with a warning');

    my $dead = { %$SCFG, 'hpe-portal' => '127.0.0.1:1' };
    ok(!eval { $P->free_image('nim-dead', $dead, 'vm-100-disk-0', 0, 'raw'); 1 },
        'freeing a disk on an unreachable array fails');
    like($@, qr/did not answer/, '... and is not reported as deleted');
});

# ---------------------------------------------------------------------------
# 6. nimble-folder
# ---------------------------------------------------------------------------

block(sub {
    my $fcfg = { %$SCFG, 'nimble-folder' => 'pve' };
    my $d3 = $P->alloc_image('nimf', $fcfg, 500, 'raw', undef, 1024 * 1024);
    my $V3 = $N->encode_volume_name('nimf', 500, 0);
    is(vol($V3)->{folder_id}, '2f' . '1' x 40,
        "created in folder 'pve' of the storage's pool, not the other pool's folder of that name");
    $P->free_image('nimf', $fcfg, $d3, 0, 'raw');

    ok(!eval { $P->alloc_image('nimg', { %$SCFG, 'nimble-folder' => 'other' }, 501, 'raw', undef, 1024); 1 },
        'a folder that exists only in another pool is refused');
    like($@, qr/Folder 'other'.*pool 'default'/, '... naming both');
});

# ---------------------------------------------------------------------------
# What the plugin must never have sent
# ---------------------------------------------------------------------------

my $viol = state()->{violations};
is_deeply($viol->{force_sent}, [], "'force' was never sent");
is_deeply($viol->{acr_without_igroup}, [], 'no access control record without an initiator group');
is_deeply($viol->{acr_lun_sent}, [], 'no LUN was ever chosen by the client');
is_deeply([ grep { !defined $_ || $_ ne 'volume' } @{ $viol->{acr_apply_to} } ], [],
    "every record applies to the volume only, never 'both'");
is_deeply($viol->{forbidden_create_fields}, [], 'no reserve, limit, force or agent_type on a create');
is_deeply(vols(), [], 'nothing is left on the array');

done_testing();

#!/usr/bin/perl
# HPE Nimble / Alletra 5000-6000 naming (Nimble::Naming).
#
# What these protect is the property every destructive path leans on: one
# array name belongs to exactly one PVE object, and reads back as that object
# and nothing else. Common::Naming's '_' substitution and run-collapsing do
# not hold it on this family (the array has no '_'), and the first design of
# the specification did not either — 'x_pve-snap-y' encoded to a name that
# decoded as a snapshot of another snapshot (spec 13.10.3). So the names here
# are adversarial on purpose, and then random.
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

use PVE::Storage::Custom::HPE::Nimble::Naming;

my $N = 'PVE::Storage::Custom::HPE::Nimble::Naming';

# What the ARRAY accepts (spec 13.4). Every generated name is checked against
# it, and against the narrower rule this module keeps (no ':').
my $ARRAY_NAME = qr/\A[A-Za-z0-9][A-Za-z0-9:.-]{0,214}\z/;
my $OURS       = qr/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/;

sub fits_array {
    my ($name, $what) = @_;
    like($name, $ARRAY_NAME, "$what: '$name' is a name the array accepts");
    unlike($name, qr/[_:]/, "$what: and has neither '_' nor ':'");
}

# How many ways a name decodes. Exactly one is the property.
sub readings {
    my ($name) = @_;
    my @r;
    push @r, 'volume'   if defined $N->decode_volume_name($name);
    push @r, 'snapshot' if defined $N->decode_snapshot_name($name);
    push @r, 'temp'     if $N->is_temp_clone_name($name);
    return @r;
}

# ---------------------------------------------------------------------------
# The limits and the examples of spec 13.10.3
# ---------------------------------------------------------------------------

is($N->max_volume_name_length, 215, 'volume names: 215 (NsVolSnapName)');
is($N->max_snapshot_name_length, 215, 'snapshot names: 215');
is($N->max_host_name_length, 64, 'igroup names: 64 (NsObjectName)');
is($N->max_storeid_length, 64, 'the storage id is kept whole up to 64');

is($N->encode_volume_name('nimble1', 100, 0), 'pve-nimble1-100-disk0', 'vm-100-disk-0');
is($N->encode_volume_name('nim_a', 100, 0), 'pve-nim.a-100-disk0', "storeid 'nim_a' folds '_' to '.'");
is($N->encode_volume_name('nim-a', 100, 0), 'pve-nim.a-100-disk0', "and so does '-'");
is($N->encode_cloudinit_name('nimble1', 100), 'pve-nimble1-100-cloudinit', 'cloud-init');
is($N->encode_efidisk_name('nimble1', 100, 0), 'pve-nimble1-100-efidisk0', 'EFI disk');
is($N->encode_tpmstate_name('nimble1', 100, 1), 'pve-nimble1-100-tpmstate1', 'TPM state');
is($N->encode_efi_enroll_name('nimble1', 100), 'pve-nimble1-100-efienroll', 'EFI enrollment');
is($N->encode_fleece_name('nimble1', 100, 2), 'pve-nimble1-100-fleece2', 'fleecing image');
is($N->encode_state_name('nimble1', 100, 'before_up'),
    'pve-nimble1-100-state-before.up', "RAM state: '_' becomes '.'");

my $vol = 'pve-nimble1-100-disk0';
is($N->encode_snapshot_name($vol, 'before_up'),
    'pve-nimble1-100-disk0.pve-snap-before.up', 'snapshot, as in 13.10.3');
is($N->encode_base_snapshot_name($vol), 'pve-nimble1-100-disk0.pve-base', 'template marker');
is($N->encode_temp_clone_name($vol, 'k3x9'), 'pve-nimble1-100-disk0-tmpsnap-k3x9',
    'temporary clone');
is($N->encode_host_name('c1', 'node1'), 'pve-c1-node1', 'igroup per node');
is($N->encode_host_name('c1', undef), 'pve-c1-shared', 'the shared igroup');

# BlockBase lists igroups by this prefix (BlockBase: 'pve-' . sanitize($c, 20)
# . '-'). If the two disagree, a node's own igroup is never found and a
# second one is created on every activation.
for my $cluster ('c1', 'my_cluster', 'a' x 30, 'Prod.Cluster-01', '-lead') {
    my $prefix = 'pve-' . $N->sanitize($cluster, 20) . '-';
    is(index($N->encode_host_name($cluster, 'node1'), $prefix), 0,
        "cluster '$cluster': the igroup name starts with BlockBase's listing prefix");
}

# ---------------------------------------------------------------------------
# Every name PVE constructs, there and back, through the gate
# ---------------------------------------------------------------------------

for my $case (
    ['vm-100-disk-0',            'disk'],
    ['vm-100-cloudinit',         'cloudinit'],
    ['vm-100-efidisk0',          'efidisk'],
    ['vm-100-tpmstate0',         'tpmstate'],
    ['vm-100-efi-enroll',        'efienroll'],
    ['vm-100-fleece-3',          'fleece'],
    ['vm-100-state-before',      'state'],
    ['vm-100-state-before_up',   'state'],
    ['vm-100-state-x_pve-snap-y','state'],
    ['vm-100-state-a__b',        'state'],
) {
    my ($volname, $type) = @$case;
    for my $sid ('nimble1', 'nim_a', 'Nim-B.c') {
        my $array = $N->pve_volname_to_array($sid, $volname);
        is(($N->decode_volume_name($array) // {})->{type}, $type,
            "$sid: '$volname' -> '$array' decodes as $type");
        is($N->array_to_pve_volname($array), $volname, "... and back to '$volname'");
        ok($N->is_pve_managed_volume($array, $sid), '... and the ownership gate accepts it');
        ok(!$N->is_pve_managed_volume($array, "${sid}x"), '... for its own storage only');
        is_deeply([readings($array)], ['volume'], '... and it reads as a volume only');
    }
}

is($N->pve_volname_to_array('nimble1', 'base-100-disk-0/vm-101-disk-0'),
    'pve-nimble1-101-disk0', 'a linked clone is its own half');

# ---------------------------------------------------------------------------
# Adversarial snapshot names
#
# Each is a legal PVE snapshot name ([A-Za-z][A-Za-z0-9_-]+, at most 40). Each
# must come back as itself from the snapshot name AND from the RAM-state
# volume of that snapshot, and neither may read as anything else.
# ---------------------------------------------------------------------------

my @hostile = (
    'x_pve-snap-y', 'pve-snap-', 'pve-snap-x', 'a_pve-snap-b_pve-snap-c',
    'x_pve-base', 'pve-base', 'a__b', 'a___b', 'a_b', 'a-b', 'a_-_b',
    'trailing_', 'trailing-', 'trailing__', 'a_', 'A', 'Snap', 'snap',
    'tmpsnap', 'x-tmpsnap-k3', 'state', 'disk0', 'x-state-y', 'vmconf',
    'z' . ('_' x 39), 'a' x 40, 'a' . ('-' x 39), 's',
    'vzdump', 'before_upgrade', 'pve-snap-pve-snap-', 'B_A_S_E',
);

my (%snap_seen, %state_seen);
for my $s (@hostile) {
    for my $v ($vol, 'pve-nim.a-999999999-tpmstate99', 'pve-n-1-cloudinit') {
        my $snap = $N->encode_snapshot_name($v, $s);
        fits_array($snap, "snapshot '$s'");
        is_deeply($N->decode_snapshot_name($snap),
            { volume => $v, snapname => $s, is_base => 0 },
            "'$snap' decodes to volume '$v' and snapshot '$s'");
        is_deeply([readings($snap)], ['snapshot'], '... and only as a snapshot');
        ok(!exists $snap_seen{$snap}, '... and no other input made this name');
        $snap_seen{$snap} = "$v/$s";
    }

    my $state = $N->encode_state_name('nimble1', 100, $s);
    fits_array($state, "state '$s'");
    my $d = $N->decode_volume_name($state) // {};
    is($d->{type}, 'state', "'$state' is a RAM-state volume");
    is($d->{snapname}, $s, "... of snapshot '$s'");
    is_deeply([readings($state)], ['volume'],
        '... and is NOT read as a snapshot, whatever the name contains');
    ok(!exists $state_seen{$state}, '... and no other snapshot name made it');
    $state_seen{$state} = $s;
    ok($N->state_name_is_exact('nimble1', 100, $s), '... and is exact, never shortened');
}

# The state volume's name contains '.pve-snap-' and must still not be
# treated as a snapshot OF a volume called 'pve-nimble1-100-state-x'.
is($N->decode_snapshot_name('pve-nimble1-100-state-x.pve-snap-y'), undef,
    'a state volume whose snapshot name contained the infix is not a snapshot');
is($N->decode_snapshot_name('pve-nimble1-100-state-x.pve-base'), undef,
    '... nor a template marker');

# '_' and '-' and '.' are three different things to PVE; they stay three.
isnt($N->encode_snapshot_name($vol, 'a_b'), $N->encode_snapshot_name($vol, 'a-b'),
    "'a_b' and 'a-b' are different names");
isnt($N->encode_snapshot_name($vol, 'a__b'), $N->encode_snapshot_name($vol, 'a_b'),
    "'a__b' and 'a_b' are different names (no collapsing)");
isnt($N->encode_snapshot_name($vol, 'trailing_'), $N->encode_snapshot_name($vol, 'trailing'),
    "a trailing '_' is kept");

# A '.' cannot be in a PVE snapshot name. If one ever arrived, encoding it
# unchanged would make it indistinguishable from an encoded '_'. Refused.
for my $bad ('a.b', 'a b', "a\nb", 'a/b', 'a:b', "caf\x{e9}", '', undef,
             '-', '___', '_a', '1a', '-a') {
    my $show = defined $bad ? "'$bad'" : 'undef';
    ok(!eval { $N->encode_snapshot_name($vol, $bad); 1 },
        "snapshot name $show is refused, not substituted");
    ok(!eval { $N->encode_state_name('nimble1', 100, $bad); 1 },
        "... and so is a state volume for it");
}

# ---------------------------------------------------------------------------
# Only a fixed-kind volume can have a snapshot, a marker, a temporary clone
# ---------------------------------------------------------------------------

for my $notfixed ('pve-nimble1-100-state-x', 'pve-nimble1-100-vmconf-x',
                  'production-lun', $N->encode_snapshot_name($vol, 's'),
                  "$vol-tmpsnap-k3", 'pve-nimble1-0100-disk0', 'pve-nimble1-100-disk00') {
    ok(!eval { $N->encode_snapshot_name($notfixed, 's'); 1 },
        "no snapshot of '$notfixed'");
    ok(!eval { $N->encode_base_snapshot_name($notfixed); 1 },
        "... no template marker");
    ok(!eval { $N->encode_temp_clone_name($notfixed, 'k3'); 1 },
        "... no temporary clone");
}

ok(!eval { $N->encode_temp_clone_name($vol, 'k_3'); 1 }, "a token with '_' is refused");
ok(!eval { $N->encode_temp_clone_name($vol, 'k.3'); 1 }, "a token with '.' is refused");

my $temp = $N->encode_temp_clone_name($vol, 'k3x9');
is_deeply([readings($temp)], ['temp'], 'a temporary clone reads as one, and only as one');
ok($N->is_pve_managed_volume($temp, 'nimble1'), '... and passes the gate');
ok(!$N->is_pve_managed_volume($temp, 'nimble2'), '... for its own storage only');

my $base = $N->encode_base_snapshot_name($vol);
is_deeply($N->decode_snapshot_name($base), { volume => $vol, snapname => undef, is_base => 1 },
    'the template marker decodes as one');
isnt($N->encode_snapshot_name($vol, 'base'), $base, "a snapshot called 'base' is not the marker");
is($N->decode_snapshot_name($N->encode_snapshot_name($vol, 'base'))->{is_base}, 0,
    '... and does not decode as one');
is($N->decode_snapshot_name("$vol.pve-snap-a.pve-base")->{is_base}, 0,
    "a snapshot named 'a_pve-base' is not a marker");

# ---------------------------------------------------------------------------
# Canonical numbers, and names the gate must refuse
# ---------------------------------------------------------------------------

for my $bad ('pve-nimble1-0100-disk0', 'pve-nimble1-100-disk00', 'pve-nimble1-0-disk0',
             'pve-nimble1-100-disk', 'pve-nimble1-1000000000-disk0',
             'pve-nimble1-100-disk0.pve-snap-', 'pve-nimble1-100-disk0.pve-snap-a_b',
             'pve-nimble1-100-disk0.pve-snap-.', 'pve-nimble1-100-disk0.pve-snap-1a',
             'pve-nimble1-100-disk0.pve-snap--a', 'pve-nimble1-100-disk0-tmpsnap-',
             'pve-nimble1-100-state-', 'pve-nimble1-100-state-a_b', 'pve--100-disk0',
             'pve-nim-a-100-disk0', 'pve-nimble1-100-disk0x', 'production-lun', '',
             'pve-nimble1-100-disk0.pve-base.pve-base') {
    ok(!$N->is_pve_managed_volume($bad, 'nimble1'), "the gate refuses '$bad'");
    is_deeply([readings($bad)], [], '... and it reads as nothing');
}

ok(!eval { $N->encode_volume_name('nimble1', '0100', 0); 1 }, "vmid '0100' is refused");
ok(!eval { $N->encode_volume_name('nimble1', 100, '01'); 1 }, "disk '01' is refused");
ok(!eval { $N->encode_volume_name('nimble1', 0, 0); 1 }, 'vmid 0 is refused');

# ---------------------------------------------------------------------------
# Storage ids: 'ms' and 'ms-a' must not overlap
# ---------------------------------------------------------------------------

my %pfx;
for my $sid (qw(ms ms-a ms_a ms.a msa m s-a MS a1 a-1 a_1)) {
    $pfx{$sid} = $N->volume_prefix($sid);
    unlike($pfx{$sid}, qr/\A[^-]+-[^-]*-[^-]*-/, "'$sid': the storage field has no '-'");
}
is($pfx{'ms-a'}, $pfx{'ms_a'}, "'ms-a' and 'ms_a' share a prefix (refused at pvesm add)");
is($pfx{'ms-a'}, $pfx{'ms.a'}, "... and so does 'ms.a'");
for my $a (keys %pfx) {
    for my $b (keys %pfx) {
        next if $pfx{$a} eq $pfx{$b};
        ok(index($pfx{$b}, $pfx{$a}) != 0, "'$a' prefix does not cover '$b'")
            or diag("$pfx{$a} vs $pfx{$b}");
    }
}
ok(!$N->is_pve_managed_volume($N->encode_volume_name('ms-a', 1, 0), 'ms'),
    "a disk of 'ms-a' is not one of 'ms'");
ok(!$N->is_pve_managed_volume($N->encode_volume_name('ms', 1, 0), 'ms-a'),
    "and the other way round");

# The longest everything PVE allows still fits: no name is ever shortened.
{
    local $PVE::Storage::Custom::HPE::Common::Naming::NAME_PREFIX = 'p' . ('a' x 15);
    my $sid = 'a' . ('b' x 70);
    my $v = $N->encode_tpmstate_name($sid, 999999999, 999999999);
    my @names = (
        $v, $N->encode_snapshot_name($v, 'a' x 40),
        $N->encode_state_name($sid, 999999999, 'a' x 40),
        $N->encode_temp_clone_name($v, 'z' x 12),
        $N->encode_base_snapshot_name($v),
    );
    for my $name (@names) {
        cmp_ok(length($name), '<=', 215, 'a worst-case name fits: ' . length($name));
        fits_array($name, 'worst case');
    }
    is(scalar(readings($names[1])), 1, 'and the worst-case snapshot still reads one way');
}

# ---------------------------------------------------------------------------
# igroup names
# ---------------------------------------------------------------------------

{
    my %seen;
    for my $node ('node1', 'Node1', 'node_1', 'node-1', 'node.1', 'shared', 'SHARED',
                  'n' x 58, 'n' x 59, 'n' x 60, 'n' x 80, ('n' x 80) . 'x', undef) {
        my $h = $N->encode_host_name('cluster', $node);
        my $show = defined $node ? "'$node'" : 'undef';
        cmp_ok(length($h), '<=', 64, "igroup for node $show fits 64: '$h'");
        like($h, qr/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/, '... and has only what the array allows');
        push @{ $seen{$h} }, $show;
    }
    my @shared = grep { $_ eq 'pve-cluster-shared' } keys %seen;
    is_deeply($seen{'pve-cluster-shared'}, ['undef'],
        "only the shared group is called 'pve-cluster-shared' — a node named 'shared' is not");
    my @dups = grep { @{ $seen{$_} } > 1 } keys %seen;
    is_deeply([sort map { join(',', sort @{ $seen{$_} }) } @dups], ["'node.1','node_1'"],
        "the only collision is node names differing in '_' vs '.' (documented)");
    isnt($N->encode_host_name('cluster', 'n' x 80), $N->encode_host_name('cluster', ('n' x 80) . 'x'),
        'two long node names get different digests');
}

# ---------------------------------------------------------------------------
# Random round trip and injectivity
#
# A seeded generator, so a failure can be replayed; the seed is printed.
# ---------------------------------------------------------------------------

{
    my $seed = $ENV{NIMBLE_NAMING_SEED} // 20261209;
    srand($seed);
    note("random seed $seed (NIMBLE_NAMING_SEED to replay)");

    my @alpha = ('a' .. 'z', 'A' .. 'Z', '0' .. '9', ('_') x 12, ('-') x 12);
    my @tokens = ('_pve-snap-', 'pve-snap', '-tmpsnap-', '_pve-base', '__', '-state-', 'disk0');
    my $rand_snap = sub {
        my $s = ('a' .. 'z', 'A' .. 'Z')[int rand 52];
        while (length($s) < 1 + int(rand 40)) {
            $s .= rand() < 0.15 ? $tokens[int rand @tokens] : $alpha[int rand @alpha];
        }
        return substr($s, 0, 40);
    };
    my @sids = qw(nimble1 nim_a nim-b n.c x9 Ab-c_d.e);

    my %by_name;
    my ($bad_round, $bad_read, $collide, $n) = (0, 0, 0, 0);
    for (1 .. 4000) {
        my $sid  = $sids[int rand @sids];
        my $vmid = 1 + int(rand 999999999);
        my $s    = $rand_snap->();
        my @kinds = (
            [ 'disk',  $N->encode_volume_name($sid, $vmid, int rand 30) ],
            [ 'tpm',   $N->encode_tpmstate_name($sid, $vmid, int rand 3) ],
            [ 'ci',    $N->encode_cloudinit_name($sid, $vmid) ],
        );
        my ($kind, $v) = @{ $kinds[int rand @kinds] };

        my %made = (
            "snap|$v|$s"  => $N->encode_snapshot_name($v, $s),
            "state|$sid|$vmid|$s" => $N->encode_state_name($sid, $vmid, $s),
            "vol|$v"      => $v,
            "base|$v"     => $N->encode_base_snapshot_name($v),
        );
        for my $input (keys %made) {
            my $name = $made{$input};
            $n++;
            # Inputs that differ only in a storage id folding to the same
            # prefix are the same storage as far as names go (refused at
            # pvesm add); compare by prefix.
            (my $key = $input) =~ s/\|\Q$sid\E\|/'|' . $N->storeid_to_prefix($sid) . '|'/e;
            if (exists $by_name{$name} && $by_name{$name} ne $key) {
                $collide++;
                diag("collision: '$name' from '$by_name{$name}' and '$key'") if $collide < 5;
            }
            $by_name{$name} = $key;

            my @r = readings($name);
            $bad_read++, diag("'$name' reads as (@r)") if @r != 1 && $bad_read < 5;
            $bad_read++ if @r != 1 && $bad_read >= 5;

            if ($input =~ /^snap\|/) {
                my $d = $N->decode_snapshot_name($name) // {};
                $bad_round++ unless ($d->{snapname} // '') eq $s && ($d->{volume} // '') eq $v;
            } elsif ($input =~ /^state\|/) {
                my $d = $N->decode_volume_name($name) // {};
                $bad_round++ unless ($d->{snapname} // '') eq $s && $d->{vmid} == $vmid;
            }
            $bad_round++ unless $name =~ $OURS && length($name) <= 215;
        }
    }
    is($collide, 0, "$n random names: no two different inputs share a name");
    is($bad_read, 0, '... every one reads exactly one way');
    is($bad_round, 0, '... and decodes back to what made it');
}

done_testing();

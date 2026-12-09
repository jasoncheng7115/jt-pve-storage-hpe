#!/usr/bin/perl
# Hostile and degraded inputs, for the HPE MSA family.
#
# Three things that are not exotic in production and that a plugin has to
# survive without doing damage:
#
#   1. Its own state files are corrupt. They live in /var/run and /var/lib,
#      and a node that lost power mid-write leaves half a file behind.
#   2. The array holds objects this storage does not own — another storage's,
#      another cluster's, a human's. Every destructive path is gated on the
#      name, so the gate is the thing to attack. On this family a snapshot's
#      name does not carry its volume (24 bytes), so the gate has a second
#      half: the array's 'volume-parent', checked by snapshot_belongs_to.
#   3. Several PVE workers allocate at the same time. The disk id is chosen by
#      reading the array and then creating, which is not atomic.
#
# Ported from jt-pve-storage-dellemc's t/13-hostile.t (PowerVault ME parts
# only; PowerStore, Unity and PowerFlex have no counterpart here).
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use File::Basename ();
use IPC::Open2;
use POSIX ();

BEGIN {
    eval { require PVE::Storage::Plugin; 1 }
        or plan skip_all => 'PVE::Storage::Plugin is not available (not a Proxmox VE node)';
    eval { require JSON; 1 }
        or plan skip_all => 'libjson-perl is missing';

    # State goes to a test directory, never the node's own (CLAUDE.md). The
    # storeids below are realistic ones, and the reaper section writes
    # temporary-clone records that the real reaper would act on.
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
use PVE::Storage::Custom::HPE::Common::WwidState;
use PVE::Storage::Custom::HPE::Common::Health;
use PVE::Storage::Custom::HPE::MSA::Naming;
use PVE::Storage::Custom::HPE::MSA::API;

my $P   = 'PVE::Storage::Custom::HPEMSAPlugin';
my $W   = 'PVE::Storage::Custom::HPE::Common::WwidState';
my $H   = 'PVE::Storage::Custom::HPE::Common::Health';
my $N   = 'PVE::Storage::Custom::HPE::MSA::Naming';
my $API = 'PVE::Storage::Custom::HPE::MSA::API';

my $TMP = tempdir(CLEANUP => 1);

# A belt to the BEGIN block's braces: nothing below may reach the node's own
# state directories, whatever the environment said.
unlike($W->state_dir, qr{^/var/}, 'WWID state is written under a test directory');
unlike($H->state_dir, qr{^/var/}, 'health state is written under a test directory');
$W->ensure_dirs();

# ---------------------------------------------------------------------------
# Corrupt state files
#
# Every one of these must read as "no state yet" rather than take the process
# down. A tracking file that cannot be parsed is a lost cleanup pass; a
# tracking file that kills pvestatd is a lost node.
# ---------------------------------------------------------------------------

{
    my @corruptions = (
        ['empty file',            ''],
        ['whitespace',            "   \n\n"],
        ['truncated object',      '{"3600abc":{"first_seen":17850'],
        ['not JSON at all',       "\x00\x01\x02binary garbage"],
        ['JSON but an array',     '[1,2,3]'],
        ['JSON but a string',     '"hello"'],
        ['a very deep structure', '{"a":' . ('[' x 200) . (']' x 200) . '}'],
    );

    for my $case (@corruptions) {
        my ($what, $content) = @$case;
        my $storeid = 'corrupt';

        open(my $fh, '>', $W->state_file($storeid)) or die $!;
        print $fh $content;
        close($fh);

        my $state = eval { $W->read_state($storeid) };
        is(ref($state), 'HASH', "WWID state survives $what");
        is($@, '', "... without dying on $what");

        # And it must still be usable afterwards.
        ok(eval { $W->track_wwid($storeid, '3600c0ff0000000000000000000000001'); 1 },
            "... and can be written again after $what");
    }

    # The same for the health file, which is read on every poll.
    for my $case (@corruptions) {
        my ($what, $content) = @$case;

        open(my $fh, '>', $H->state_file('corrupt2')) or die $!;
        print $fh $content;
        close($fh);

        my $state = eval { $H->read_state('corrupt2') };
        is(ref($state), 'HASH', "health state survives $what");
    }

    # And for the temporary-clone record, which the reaper acts on.
    for my $case (@corruptions) {
        my ($what, $content) = @$case;

        open(my $fh, '>', $W->temp_clone_file('corrupt3')) or die $!;
        print $fh $content;
        close($fh);

        is_deeply(eval { $W->stale_temp_clones('corrupt3') }, [],
            "a temporary-clone record that is $what yields no reap candidates");
    }
}

# ---------------------------------------------------------------------------
# A state directory that cannot be written
# ---------------------------------------------------------------------------

{
    my $readonly = "$TMP/readonly";
    mkdir $readonly;
    chmod 0500, $readonly;

    no warnings 'redefine', 'once';
    local *PVE::Storage::Custom::HPE::Common::WwidState::state_dir = sub { $readonly };
    local *PVE::Storage::Custom::HPE::Common::WwidState::lock_dir  = sub { $readonly };

    SKIP: {
        skip 'running as root, permissions do not apply', 2 if $> == 0;

        my $ok = eval { $W->track_wwid('ro', '3600c0ff0000000000000000000000002'); 1 };
        ok($ok, 'a state directory that cannot be written does not raise');
        is_deeply($W->tracked_wwids('ro'), {},
            'and reads back as empty rather than as garbage');
    }

    chmod 0700, $readonly;
}

# ---------------------------------------------------------------------------
# The ownership gate: volume names
#
# is_pve_managed_volume decides whether a destructive path may touch an
# object. Everything here is a name that must NOT be accepted for storage
# 'msa1' — a near miss is the dangerous case, not an obviously foreign one.
# ---------------------------------------------------------------------------

{
    my @foreign = (
        'production-lun-7',              # a human's volume
        'pve-msa2-100-d0',               # another storage on the same array
        'pve-msa1x-100-d0',              # prefix that merely starts the same
        'pve-msa-100-d0',                # prefix that is a prefix of ours
        'PVE-MSA1-100-d0',               # our shape, wrong case
        'xpve-msa1-100-d0',              # our name with something in front
        ' pve-msa1-100-d0',              # leading space
        "pve-msa1-100-d0\n",             # trailing newline ('$' would allow it)
        'pve-msa1-100-d0-extra',         # our name with something appended
        'pve-msa1-abc-d0',               # vmid that is not a number
        'pve-msa1-0-d0',                 # vmid 0, which PVE never assigns
        'pve-msa1--100-d0',              # empty storage component
        'pve-msa1-100-disk0',            # dellemc's ME shape, not this family's
        'pve-msa1-100-d',                # disk without an id
        'pve-msa2-100-d0-tabc',          # another storage's temporary clone
        'pve-msa1-100-dx-tabc',          # temp-clone shape whose owner is no volume
        'production-tabc',               # a human's name with the infix
        '',                              # empty
    );

    for my $name (@foreign) {
        (my $shown = length($name) ? $name : '(empty)') =~ s/\n/\\n/g;
        is($N->is_pve_managed_volume($name, 'msa1'), 0,
            "ownership gate refuses '$shown'");
    }

    is($N->is_pve_managed_volume(undef, 'msa1'), 0, 'ownership gate refuses undef');

    # Names the plugin never generates, but which decode to the same PVE
    # volume as one it does. Accepting them puts a second 'vm-100-disk-0' in
    # list_images, and freeing that entry encodes the canonical name again —
    # it deletes the REAL disk, not the one that was listed.
    {
        for my $name ('pve-msa1-0100-d0', 'pve-msa1-100-d00') {
            is($N->is_pve_managed_volume($name, 'msa1'), 0,
                "ownership gate refuses the non-canonical '$name'");
        }
    }

    # And the ones it must accept: one of every kind this family generates.
    # The TPM disk is the one to watch — its '-t{n}' is also the temporary
    # clone infix (lesson 3).
    for my $name ('pve-msa1-100-d0', 'pve-msa1-100-ci', 'pve-msa1-100-e0',
                  'pve-msa1-100-t0', 'pve-msa1-100-ee', 'pve-msa1-100-f0',
                  'pve-msa1-100-st-before',
                  $N->encode_temp_clone_name('pve-msa1-100-d0', 'abc'),
                  $N->encode_temp_clone_name('pve-msa1-100-t0', '12')) {
        is($N->is_pve_managed_volume($name, 'msa1'), 1,
            "ownership gate accepts our own '$name'");
    }

    isnt($N->volume_prefix('ms-1'), $N->volume_prefix('ms'),
        'a storage id that is a prefix of another does not share its namespace');
    isnt($N->volume_prefix('msa1'), $N->volume_prefix('msa10'),
        'nor does one that is a numeric prefix of another');

    # The folding IS lossy, and these pairs really do collide. '-' is the
    # separator inside a volume name, so a storage id containing one has to
    # be folded — which is why on_add_hook refuses a second storage that would
    # land on an existing prefix.
    for my $pair (['ms-1', 'ms_1'], ['ms.1', 'ms_1'], ['ms+1', 'ms_1'],
                  ['msa1_', 'msa1'], ['_msa1', 'msa1']) {
        my ($a, $b) = @$pair;
        is($N->volume_prefix($a), $N->volume_prefix($b),
            "'$a' and '$b' fold to one prefix, which is what the hook catches");
    }

    # This family adds a second way to collide: 24 bytes leaves six for the
    # storage id, and a longer one is TRUNCATED rather than refused. Two
    # storages that differ only after the sixth character share every name.
    # A truncating namespace has to be asked what two different inputs
    # truncate to (dellemc 0.8.27).
    is($N->volume_prefix('storage1'), $N->volume_prefix('storage2'),
        "'storage1' and 'storage2' truncate to one prefix");
    is($N->encode_volume_name('storage1', 100, 0),
       $N->encode_volume_name('storage2', 100, 0),
       '... so the two would name the same volume');
    is($N->is_pve_managed_volume($N->encode_volume_name('storage2', 100, 0), 'storage1'), 1,
        "... and one storage's gate accepts the other's volume");

    # The consequence above is only acceptable because 'pvesm add' refuses
    # the second storage. Ask the hook, with storage.cfg holding the first.
    {
        no warnings 'redefine', 'once';
        my %ids = (storage1 => { type => 'hpemsa' }, msa1 => { type => 'hpemsa' },
                   'ms-1' => { type => 'hpemsa' });
        local *PVE::Storage::config = sub { { ids => \%ids } };
        local *PVE::Storage::Plugin::lookup = sub { $P };

        ok(!eval { $P->_check_prefix_collision('storage2', {}); 1 },
            'adding a storage whose id truncates onto an existing one is refused');
        like($@, qr/same volume-name prefix as the existing storage 'storage1'/,
            '... naming the storage it would collide with');

        ok(!eval { $P->_check_prefix_collision('ms_1', {}); 1 },
            'and so is one whose id folds onto an existing one');

        ok(eval { $P->_check_prefix_collision('msa2', {}); 1 },
            'while a storage with a prefix of its own is accepted')
            or diag($@);
    }
}

# ---------------------------------------------------------------------------
# The ownership gate: snapshot names
#
# A PVE snapshot is '{tag2}{key6}-{snapname}'. The name-only gate checks the
# tag, ten bits of the storage's prefix: enough to refuse a neighbour's
# snapshots without asking the array, not enough to authorise a delete. What
# authorises a delete is snapshot_belongs_to against the volume the ARRAY says
# the snapshot was taken of. Each case below is a name the tag lets through
# and something else must stop.
# ---------------------------------------------------------------------------

my $VOL  = 'pve-msa1-100-d0';
my $VOL2 = 'pve-msa1-101-d0';
my $SNAP = $N->encode_snapshot_name($VOL, 'snap');
my $TAG  = $N->storage_tag('msa1');

{
    is($N->is_pve_managed_volume($SNAP, 'msa1'), 1, "the gate accepts msa1's own snapshot");
    is($N->snapshot_belongs_to($SNAP, $VOL), 1, '... and the snapshot proves its volume');

    is($N->is_pve_managed_volume($N->encode_base_snapshot_name($VOL), 'msa1'), 1,
        'the gate accepts the template marker');
    is($N->snapshot_belongs_to($N->encode_base_snapshot_name($VOL), $VOL), 1,
        '... which proves its volume too');

    my $msa2_snap = $N->encode_snapshot_name('pve-msa2-100-d0', 'snap');
    isnt($N->storage_tag('msa2'), $TAG, '(msa1 and msa2 carry different tags)');
    is($N->is_pve_managed_volume($msa2_snap, 'msa1'), 0,
        "the gate refuses msa2's snapshot by its tag alone");

    # A snapshot of one of OUR volumes is still not a snapshot of another.
    is($N->snapshot_belongs_to($SNAP, $VOL2), 0,
        "msa1's snapshot of one disk does not belong to another msa1 disk");

    # A name the tag accepts, written by hand: this storage's tag, a key of
    # the right length, not the key of any volume asked about.
    my $forged = $TAG . 'aaaaaa-snap';
    isnt($forged, $SNAP, '(the forged name is not the real one)');
    is($N->is_pve_managed_volume($forged, 'msa1'), 1,
        'a forged name with our tag passes the name-only gate — that is its limit');
    is($N->snapshot_belongs_to($forged, $VOL), 0,
        '... and snapshot_belongs_to refuses it against the volume');

    # An operator's VOLUME whose name happens to be eight base32 letters and a
    # dash. With this storage's tag in front, it is snapshot-shaped.
    my $human = $TAG . 'backup-daily';
    is($N->is_pve_managed_volume($human, 'msa1'), 1,
        "an operator's volume shaped like our snapshot passes the name-only gate");
    is($N->snapshot_belongs_to($human, $VOL), 0,
        '... and belongs to no volume of ours');

    # The parent as a 'show volumes' row reports it: a serial number. A
    # client reading the wrong basetype hands this over (rule 27).
    is($N->snapshot_belongs_to($SNAP, '00c0ff3c4f1b000000000000000000000'), 0,
        'a parent given as a serial number proves nothing');
    is($N->snapshot_belongs_to($SNAP, undef), 0, 'nor does a missing parent');
    is($N->snapshot_belongs_to($SNAP, ''), 0, 'nor an empty one');
    is($N->snapshot_belongs_to($SNAP, 'production-lun-7'), 0,
        'nor a volume this plugin did not name');

    # Ten bits collide. Two realistic storage ids that share a tag see each
    # other's snapshots through the name-only gate; the volume half must
    # still keep them apart.
    my %by_tag;
    my ($a, $b);
    for my $i (1 .. 5000) {
        my $id = "s$i";
        my $tag = $N->storage_tag($id);
        if (my $seen = $by_tag{$tag}) {
            ($a, $b) = ($seen, $id);
            last;
        }
        $by_tag{$tag} = $id;
    }
    ok(defined $b, 'two storage ids sharing a tag exist (ten bits)')
        or BAIL_OUT('no tag collision found; the search space is wrong');
    isnt($N->volume_prefix($a), $N->volume_prefix($b),
        "'$a' and '$b' have different prefixes but the same tag");

    my $theirs = $N->encode_snapshot_name("pve-$b-100-d0", 'snap');
    is($N->is_pve_managed_volume($theirs, $a), 1,
        "'$a''s name-only gate accepts '$b''s snapshot — the documented limit");
    is($N->snapshot_belongs_to($theirs, "pve-$a-100-d0"), 0,
        "... and it does not belong to '$a''s disk of the same vmid");
}

# _decode_snapshot_row is the hook BlockBase's purge and listing go through.
# Whatever comes back here is treated as one of this volume's snapshots, and
# the purge before a delete removes it.
{
    is($P->_decode_snapshot_row({ name => $SNAP }), undef,
        'a snapshot row without a parent is not ours');
    is($P->_decode_snapshot_row({ name => $SNAP, parent => $VOL2 }), undef,
        "a row naming another disk as its parent is not this one's");
    is($P->_decode_snapshot_row({ name => $TAG . 'aaaaaa-snap', parent => $VOL }), undef,
        'a forged name is not ours whatever its parent');
    is($P->_decode_snapshot_row({ name => $SNAP, parent => '00c0ff3c4f1b0000' }), undef,
        'a parent that is a serial number decodes to nothing');
    is(($P->_decode_snapshot_row({ name => $SNAP, parent => $VOL }) // {})->{volume}, $VOL,
        'and the real pair decodes, with the volume taken from the row');
}

# ---------------------------------------------------------------------------
# The plugin's snapshot delete, against an array that holds things it should
# not touch
#
# _array_snapshot_delete is what every snapshot delete reaches after the
# name-only gate. The array is an in-process stand-in behind the real client:
# only _cmd is replaced, so the real parsing reads its rows.
# ---------------------------------------------------------------------------

{
    my (%VOLUMES, %SNAPSHOTS, @deleted, %fail);

    my $api = $API->new(portal => '192.0.2.1', username => 'manage',
                        password => 'unused', storeid => 'msa1', type => 'hpemsa');

    no warnings 'redefine', 'once';
    local *PVE::Storage::Custom::HPE::MSA::API::_cmd = sub {
        my ($self, $tokens) = @_;
        my @t = @$tokens;

        if ($t[0] eq 'show' && $t[1] eq 'volumes') {
            die "the array did not answer\n" if $fail{volumes};
            my $want;
            if (@t >= 5 && $t[3] eq 'pattern') {
                (my $p = $t[4]) =~ s/\*//g;
                # 'pattern' is a CONTAINS match on the MSA.
                return { volumes => [ map { $VOLUMES{$_} }
                                      grep { index($_, $p) >= 0 } sort keys %VOLUMES ] };
            }
            $want = $t[3];
            die "volume '$want' not found\n" unless $VOLUMES{$want};
            return { volumes => [ $VOLUMES{$want} ] };
        }
        if ($t[0] eq 'show' && $t[1] eq 'snapshots') {
            die "the array did not answer\n" if $fail{snapshots};
            return { snapshots => [ map { $SNAPSHOTS{$_} } sort keys %SNAPSHOTS ] };
        }
        if ($t[0] eq 'delete' && $t[1] eq 'snapshot') {
            push @deleted, $t[2];
            return {};
        }
        die "unexpected command: @t\n";
    };
    local *PVE::Storage::Custom::HPEMSAPlugin::_api = sub { $api };

    my $scfg = { 'msa-pool' => 'A' };

    # A snapshot is a volume object too: present in both listings.
    my $put = sub {
        my ($name, %row) = @_;
        $VOLUMES{$name} = { 'object-name' => 'volume', 'volume-name' => $name,
                            'volume-parent' => '00c0ff3c4f1b0000000000000000beef',
                            'size-numeric' => 8192 };
        $SNAPSHOTS{$name} = { 'object-name' => 'snapshots', name => $name, %row };
    };
    my $reset = sub { %VOLUMES = (); %SNAPSHOTS = (); @deleted = (); %fail = () };

    # The real thing goes, so the refusals below are refusals and not a
    # delete that never works.
    $reset->();
    $put->($SNAP, 'volume-parent' => $VOL);
    ok(eval { $P->_array_snapshot_delete($scfg, 'msa1', $SNAP); 1 },
        "msa1's own snapshot, reported as a child of its disk, is deleted")
        or diag($@);
    is_deeply(\@deleted, [$SNAP], '... with one delete command for it');

    my @refuse = (
        ['the array does not say what it was taken of',
            $SNAP, {}],
        ['the parent is given as a serial number',
            $SNAP, { 'volume-parent' => '00c0ff3c4f1b0000000000000000beef' }],
        ['the parent is another msa1 disk',
            $SNAP, { 'volume-parent' => $VOL2 }],
        ['the name is forged with our tag',
            $TAG . 'aaaaaa-snap', { 'volume-parent' => $VOL }],
        ["the parent is a human's volume",
            $SNAP, { 'volume-parent' => 'production-lun-7' }],
    );
    for my $case (@refuse) {
        my ($what, $name, $row) = @$case;
        $reset->();
        $VOLUMES{$name} = { 'object-name' => 'volume', 'volume-name' => $name };
        $SNAPSHOTS{$name} = { 'object-name' => 'snapshots', name => $name, %$row };

        ok(!eval { $P->_array_snapshot_delete($scfg, 'msa1', $name); 1 },
            "refused when $what");
        like($@, qr/Refusing to delete snapshot/, '... saying so');
        is_deeply(\@deleted, [], '... and nothing was sent');
    }

    # A snapshot-shaped VOLUME: in 'show volumes', not in 'show snapshots'.
    $reset->();
    my $human = $TAG . 'backup-daily';
    $VOLUMES{$human} = { 'object-name' => 'volume', 'volume-name' => $human };
    ok(!eval { $P->_array_snapshot_delete($scfg, 'msa1', $human); 1 },
        "an operator's volume shaped like our snapshot is not deleted as one");
    is_deeply(\@deleted, [], '... and nothing was sent');

    # Two storages that share a tag (found above): msa1's tag is not the
    # point, the parent is. The parent here is the other storage's disk.
    $reset->();
    my %by_tag;
    my ($a, $b);
    for my $i (1 .. 5000) {
        my $tag = $N->storage_tag("s$i");
        if ($by_tag{$tag}) { ($a, $b) = ($by_tag{$tag}, "s$i"); last }
        $by_tag{$tag} = "s$i";
    }
    my $theirs = $N->encode_snapshot_name("pve-$b-100-d0", 'snap');
    $VOLUMES{$theirs} = { 'object-name' => 'volume', 'volume-name' => $theirs };
    $SNAPSHOTS{$theirs} = { 'object-name' => 'snapshots', name => $theirs,
                            'volume-parent' => "pve-$b-100-d0" };
    ok(!eval { $P->_array_snapshot_delete($scfg, $a, $theirs); 1 },
        "storage '$a' does not delete '$b''s snapshot, though their tags agree");
    is_deeply(\@deleted, [], '... and nothing was sent');

    # "Could not ask" must never read as "gone" (rule 21a): a delete reported
    # as done for a snapshot still on the array is a snapshot PVE forgets.
    $reset->();
    $put->($SNAP, 'volume-parent' => $VOL);
    $fail{volumes} = 1;
    ok(!eval { $P->_array_snapshot_delete($scfg, 'msa1', $SNAP); 1 },
        'an existence check that cannot reach the array is an error, not a completed delete');
    is_deeply(\@deleted, [], '... and nothing was sent');

    $reset->();
    $put->($SNAP, 'volume-parent' => $VOL);
    $fail{snapshots} = 1;
    ok(!eval { $P->_array_snapshot_delete($scfg, 'msa1', $SNAP); 1 },
        'a snapshot listing that fails refuses the delete');
    is_deeply(\@deleted, [], '... and nothing was sent');

    # The disk listing: 'pattern' is CONTAINS, so a filtered answer can carry
    # names that merely contain the prefix (rule 26).
    $reset->();
    $VOLUMES{$_} = { 'object-name' => 'volume', 'volume-name' => $_ }
        for ($VOL, 'xpve-msa1-100-d0', 'old-pve-msa1-100-d1', $human, $SNAP,
             $N->encode_base_snapshot_name($VOL));
    my $listed = $P->_array_list_volumes($scfg, 'msa1', $N->volume_prefix('msa1'));
    is_deeply([ map { $_->{name} } @$listed ], [$VOL],
        'the disk listing keeps only names that START with the prefix, and no snapshot');
}

# ---------------------------------------------------------------------------
# Hostile storage ids
#
# The storage id comes from the operator and ends up inside array object
# names, inside server-side filters, and inside file names in /var/lib.
# ---------------------------------------------------------------------------

{
    my @ids = (
        'a',                        # shortest possible
        'x' x 200,                  # far longer than any array allows
        'has.dots',
        'has-hyphens',
        'has_underscores',
        'MiXeDcAsE',
        '../../etc/passwd',         # path traversal
        "tab\there",
        'quote"and\'quote',
        'semi;colon',
        'dollar$sign',
        '${brace}',                 # the pair the MSA CLI forbids in a name
        'comma,lt<back\\',          # the characters it forbids singly
        'star*glob?question',
        'percent%25',
        'newline' . "\n" . 'after',
        "\x{4e2d}\x{6587}",          # non-ASCII
    );

    my $MAX = $N->max_volume_name_length;
    is($MAX, 24, 'every generated name is held to 24 bytes, the snapshot limit');

    for my $id (@ids) {
        (my $shown = $id) =~ s/\s+/ /g;
        $shown = substr($shown, 0, 30);
        $shown = 'non-ASCII' if $shown =~ /[^\x00-\x7f]/;

        my $prefix = eval { $N->volume_prefix($id) };
        ok(defined $prefix, "a prefix can be built for '$shown'");
        like($prefix // '', qr/^pve-[A-Za-z0-9_]{1,6}-\z/,
            "... and it holds six safe characters at most ('$shown')");

        # It also has to be usable as part of a file name, in the directory
        # it was meant for.
        my $safe = $W->safe_storeid($id);
        unlike($safe, qr{[/\\\s\0.]}, "... and the state file name is safe ('$shown')");
        is(File::Basename::dirname($W->state_file($id)), $W->state_dir,
            "... and stays in the state directory ('$shown')");

        # And every name the plugin builds from it has to survive the
        # family's limits — including the largest vmid PVE allows, which is
        # what max_storeid_length promises.
        my $volume = eval { $N->encode_volume_name($id, 100, 0) };
        ok(defined $volume && length($volume) <= $MAX && $volume !~ /[^A-Za-z0-9_-]/,
            "... and a volume name is built within $MAX bytes ('$shown')");
        my $worst = eval { $N->encode_volume_name($id, 999999999, 99) };
        ok(defined $worst && length($worst) <= $MAX,
            "... even for vmid 999999999 disk 99 ('$shown')")
            or diag($@);

        # A volume the plugin creates for this id must pass this id's own
        # gate, or it can be created and never deleted.
        is($N->is_pve_managed_volume($volume, $id), 1,
            "... and its own gate accepts it ('$shown')");

        my $snap = eval { $N->encode_snapshot_name($volume, 'before') };
        ok(defined $snap && $N->is_valid_snapshot_name($snap),
            "... and its snapshot name is one the MSA accepts ('$shown')");
        is($N->snapshot_belongs_to($snap, $volume), 1,
            "... and proves its volume ('$shown')");
        is($N->is_pve_managed_volume($snap, $id), 1,
            "... and passes its storage's gate ('$shown')");
    }

    # A temporary clone needs two bytes and a token on top of the volume
    # name. Where the volume name leaves no room, the error has to name the
    # storage id as the thing to shorten, never truncate into a name that
    # could be another VM's.
    my $long = $N->encode_volume_name('abcdef', 999999999, 99);
    my $temp = eval { $N->encode_temp_clone_name($long, '1234567890') };
    if (defined $temp) {
        cmp_ok(length($temp), '<=', $MAX, 'a temporary clone name is within the limit');
    } else {
        like($@, qr/shorter storage id/,
            'or the error names the storage id as the thing to shorten');
    }
    my $short = $N->encode_temp_clone_name('pve-msa1-100-d0', '1234567890');
    cmp_ok(length($short), '<=', $MAX, 'a realistic temporary clone name fits');
    is($N->is_pve_managed_volume($short, 'msa1'), 1, '... and passes the gate');

    # Snapshot names come from the user. A long one is shortened (PVE allows
    # 40 characters; the whole name here is 24); one the array would ALTER is
    # refused, because the snapshot would then be listed under another name.
    my $longsnap = $N->encode_snapshot_name($VOL, 'x' x 40);
    cmp_ok(length($longsnap), '<=', $MAX, 'a 40-character snapshot name is made to fit');
    is($N->snapshot_belongs_to($longsnap, $VOL), 1, '... deterministically, so it is found again');

    for my $bad ('a;b', 'trailing-', 'a,b', 'a${b}') {
        ok(!eval { $N->encode_snapshot_name($VOL, $bad); 1 },
            "a snapshot name the array would alter ('$bad') is refused");
        like($@, qr/cannot be stored on this array under that name/, '... saying why');
    }
}

# ---------------------------------------------------------------------------
# Concurrent allocation
#
# Disk ids are chosen by listing the array and taking the lowest free one,
# then creating. That is not atomic, and PVE runs workers in parallel. Real
# processes, a real shared array, no cooperation between them. The plugin is
# the real HPEMSAPlugin with only its array calls replaced, so the names and
# the retry loop are this family's.
# ---------------------------------------------------------------------------

{
    my $array_file = "$TMP/array.json";

    {
        package Test::SharedPlugin;
        use base 'PVE::Storage::Custom::HPEMSAPlugin';
        use Fcntl qw(:flock O_RDWR O_CREAT);
        use JSON;

        our $FILE;

        # The array's whole state, under an exclusive lock. A real array
        # serialises creates; this stands in for that.
        sub _with_array {
            my ($class, $code) = @_;

            sysopen(my $fh, $FILE, O_RDWR | O_CREAT) or die "open: $!";
            flock($fh, LOCK_EX) or die "flock: $!";

            local $/;
            seek($fh, 0, 0);
            my $raw = <$fh> // '';
            my $state = length($raw) ? (eval { decode_json($raw) } // {}) : {};

            my @ret = $code->($state);

            seek($fh, 0, 0);
            truncate($fh, 0);
            print $fh encode_json($state);
            close($fh);

            return wantarray ? @ret : $ret[0];
        }

        sub _array_list_volumes {
            my ($class, $scfg, $storeid, $prefix) = @_;
            return $class->_with_array(sub {
                my ($state) = @_;
                return [ map { { name => $_, size => 4194304, used => 0 } }
                         grep { !defined $prefix || index($_, $prefix) == 0 }
                         grep { !/^__/ } sort keys %$state ];
            });
        }

        # Some workers, the first time they find their name free, wait before
        # creating it. Meanwhile the others take that name and the ones after
        # it, so each slow worker's create is refused: a lost race between
        # check and create, guaranteed rather than hoped for. Without this the
        # lock serialises the workers so well that the race never happens,
        # and a retry loop that does not retry passes.
        #
        # Not every worker, and no start barrier: sixteen released at the
        # same instant all choose the same lowest free id, round after round,
        # and need sixteen rounds against a budget of ten. That measures
        # lockstep, not the retry loop; PVE's workers start when their tasks
        # do.
        our $WIDENED = 0;

        sub _array_get_volume {
            my ($class, $scfg, $name) = @_;
            my $found = $class->_with_array(sub {
                my ($state) = @_;
                return $state->{$name} ? { name => $name, size => 4194304 } : undef;
            });
            select(undef, undef, undef, 0.3) unless $found || $WIDENED++;
            return $found;
        }

        # The refusal is worded the way BlockBase recognises. Whether the MSA
        # client's refusal reaches BlockBase in a form it recognises is a
        # separate question, asked against the fake MSA further down.
        sub _array_create_volume {
            my ($class, $scfg, $storeid, $name, $size) = @_;
            my $taken = $class->_with_array(sub {
                my ($state) = @_;
                # Counted, so the test can show the race really happened.
                return ++$state->{__refused} if $state->{$name};
                $state->{$name} = 1;
                return 0;
            });
            die "already exists\n" if $taken;
            return $name;
        }

        sub _array_get_wwid { return undef }
        sub _host_name { return 'pve-pve-node1' }
        sub _published_hosts { return [] }
        sub _array_list_hosts { return [] }
        sub _array_is_mapped { return 1 }
        sub _array_map_to_host { return 1 }
    }

    $Test::SharedPlugin::FILE = $array_file;

    my $workers = 16;
    my $scfg = { 'hpe-portal' => '192.0.2.1', 'msa-pool' => 'A' };

    my @pids;
    my %result_pipe;

    for my $i (1 .. $workers) {
        pipe(my $r, my $w) or die "pipe: $!";
        my $pid = fork();
        die "fork: $!" unless defined $pid;

        if ($pid == 0) {
            close($r);
            # The first four forked are the slow ones; by the time they wake,
            # the rest have run.
            $Test::SharedPlugin::WIDENED = ($i <= 4) ? 0 : 1;
            local $SIG{__WARN__} = sub {};
            my $name = eval {
                Test::SharedPlugin->alloc_image('msa1', $scfg, 100, 'raw', undef, 4096);
            };
            my $err = $@;
            my $out = defined($name) && length($name) ? $name
                    : 'ERROR: ' . ($err || 'returned nothing');
            $out =~ s/\s+/ /g;
            print $w $out;
            close($w);
            POSIX::_exit(0);
        }

        close($w);
        push @pids, $pid;
        $result_pipe{$pid} = $r;
    }

    my @names;
    for my $pid (@pids) {
        my $fh = $result_pipe{$pid};
        my $line = do { local $/; <$fh> } // '';
        close($fh);
        waitpid($pid, 0);
        push @names, $line;
    }

    my @errors = grep { /^ERROR/ } @names;
    my @ok     = grep { !/^ERROR/ && length } @names;

    is(scalar(@errors), 0, 'every concurrent allocation succeeds')
        or diag("  $errors[0]");

    my %seen;
    $seen{$_}++ for @ok;
    my @duplicates = grep { $seen{$_} > 1 } keys %seen;

    is(scalar(@duplicates), 0, 'and no two of them get the same disk id')
        or diag("duplicated: @duplicates");

    is(scalar(@ok), $workers, "all $workers workers got a volume");

    for my $name (@ok) {
        like($name, qr/^vm-100-disk-\d+$/, "'$name' is a well-formed disk name");
    }

    # And on the array, under this family's names.
    # The race has to have happened for any of the above to mean anything.
    my $refused = Test::SharedPlugin->_with_array(sub { $_[0]{__refused} // 0 });
    cmp_ok($refused, '>', 0, "the array refused creates that lost the race ($refused)");

    my $on_array = Test::SharedPlugin->_with_array(sub { [ grep { !/^__/ } sort keys %{ $_[0] } ] });
    is(scalar(@$on_array), $workers, "the array holds $workers volumes");
    is(scalar(grep { /^pve-msa1-100-d\d+\z/ } @$on_array), $workers,
        '... every one named pve-msa1-100-d<n>');
}

# ---------------------------------------------------------------------------
# Size alignment
#
# The array rounds a size DOWN to 4 MiB ("if the resulting size would be
# greater than 4.2 MB it will be decreased to the nearest 4.2 MB boundary"),
# so the client rounds UP first. Rounding the wrong way is silent: PVE
# believes the disk is the size it asked for, the guest fills it, and the
# write past the end is the first anyone hears of it.
#
# EFI_DISK_BYTES is the smallest thing PVE ever asks for: an OVMF EFI disk is
# allocated at the size of OVMF_VARS_4M.fd. It is asked about by name because
# on PowerStore it was already aligned, nothing lifted it, and every UEFI
# guest failed to migrate (dellemc issue #1).
#
# The MSA-DP+ 8 GiB minimum is not asserted here (Phase 4); the minimum below
# is the one granule every pool type needs.
# ---------------------------------------------------------------------------

use constant EFI_DISK_BYTES => 540672;

{
    my $unit = 4 * 1024 * 1024;
    my $min  = $unit;

    for my $request ($unit - 1, $unit, $unit + 1, 1, 1024, 4096,
                     EFI_DISK_BYTES, $min + 1, 2 * $unit - 1,
                     1024 ** 3 + 512, 32 * 1024 ** 3, 128 * 1024 ** 4 - 1) {
        my $aligned = eval { $API->align_size($request) };
        ok(defined $aligned, "MSA: $request bytes is accepted") or diag($@);
        next unless defined $aligned;

        cmp_ok($aligned, '>=', $request, "MSA: $request bytes never rounds DOWN");
        is($aligned % $unit, 0, "MSA: $request bytes lands on the granularity");
        cmp_ok($aligned, '>=', $min, "MSA: $request bytes is never below one granule");

        # Over-allocation is bounded by one granule once the request has
        # cleared the minimum.
        cmp_ok($aligned - $request, '<', $unit,
            "MSA: $request bytes is not over-allocated by a whole unit")
            if $request >= $min;
    }

    cmp_ok($API->align_size(EFI_DISK_BYTES), '>=', $min,
        'MSA: a PVE EFI disk (540672 bytes) reaches a whole granule');

    # The CLI argument is what the array sees; it must carry the aligned
    # size, in bytes, with a unit that leaves no decimal/binary doubt.
    is($API->_size_arg(EFI_DISK_BYTES), "${unit}B",
        'the EFI disk is sent as one granule, in bytes');

    # 'create volume' documents a 128 TiB ceiling. Asking for more has to be
    # an error naming the limit, not a silently truncated volume — and that
    # includes a request that only crosses it by being rounded up.
    is($API->align_size(128 * 1024 ** 4), 128 * 1024 ** 4, 'exactly 128 TiB is accepted');
    for my $over (128 * 1024 ** 4 + 1, 200 * 1024 ** 4) {
        ok(!eval { $API->align_size($over); 1 },
            "MSA refuses $over bytes, beyond what the array supports");
        like($@, qr/maximum volume size/i, '... naming the limit');
    }
}

# ---------------------------------------------------------------------------
# Expand takes a delta, not a total
#
# The CLI's 'expand volume size <n>' ADDS n. PVE asks for the new total. Get
# this backwards and asking for 33 GiB on a 32 GiB volume produces 65 GiB.
# ---------------------------------------------------------------------------

{
    my @sent;
    my $api = bless {}, $API;
    my $gib = 1024 ** 3;
    my $unit = 4 * 1024 * 1024;

    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::MSA::API::_cmd = sub {
        my ($self, $tokens) = @_;
        push @sent, join(' ', @$tokens);
        return {};
    };

    # 32 GiB volume, grown to 33 GiB: the array must be told 1 GiB.
    $api->volume_expand('vol', 33 * $gib, current_size => 32 * $gib);
    like($sent[-1] // '', qr/^expand volume size (\d+)B vol\z/,
        'expand names the size and the volume');

    my ($delta) = ($sent[-1] // '') =~ /size (\d+)B/;
    is($delta, $gib, 'and the size it sends is the difference, not the total');

    # A target that is not on the granularity: the volume must end at least
    # as large as asked, which means the delta rounds UP, not down.
    @sent = ();
    $api->volume_expand('vol', 33 * $gib + 1, current_size => 32 * $gib);
    ($delta) = ($sent[-1] // '') =~ /size (\d+)B/;
    cmp_ok(32 * $gib + ($delta // 0), '>=', 33 * $gib + 1,
        'an unaligned target is reached, not fallen short of');
    is(($delta // 1) % $unit, 0, '... with a delta the array will not round down');

    # A volume created elsewhere at a decimal size, off the granularity.
    @sent = ();
    $api->volume_expand('vol', 2 * $gib, current_size => 1_000_000_000);
    ($delta) = ($sent[-1] // '') =~ /size (\d+)B/;
    cmp_ok(1_000_000_000 + ($delta // 0), '>=', 2 * $gib,
        'growing a volume whose current size is off the granularity still reaches the target');

    # Same size: nothing to do, and nothing sent.
    @sent = ();
    is($api->volume_expand('vol', 32 * $gib, current_size => 32 * $gib), 0,
        'growing to the size it already is does nothing');
    is(scalar(@sent), 0, 'and sends no command at all');

    # Smaller: also nothing. Shrinking is refused a layer up, but this must
    # not turn into a negative delta if it ever gets here.
    @sent = ();
    is($api->volume_expand('vol', 16 * $gib, current_size => 32 * $gib), 0,
        'a smaller size is a no-op, never a negative delta');
    is(scalar(@sent), 0, 'and sends nothing');
}

# ---------------------------------------------------------------------------
# Locale
# ---------------------------------------------------------------------------

# strerror is rendered in the node's locale. Code that asks "does this path
# exist" by matching $! against English text finds nothing on a node running
# with a non-English LC_MESSAGES, and then reports a missing directory as a
# failure to read it — on every poll.
{
    require PVE::Storage::Custom::HPE::Common::ISCSI;

    my ($sessions, $err, $absent) =
        PVE::Storage::Custom::HPE::Common::ISCSI::_session_dirs();

    ok(ref($sessions) eq 'ARRAY', 'session enumeration returns a list');
    ok(defined($absent), 'and says whether iSCSI is configured at all')
        or diag('the absent flag is what the caller uses instead of reading $!');

    # Whatever this node has, the two answers must agree with each other.
    ok(!($absent && !$err), 'absent is only ever set alongside the error');
}

# Every command whose output this plugin parses must run in the C locale.
# util-linux ships translations, so 'fuser -v' on a zh_TW node answers in
# Chinese — and the nodes this plugin is written for are as likely to run
# zh_TW as en_US. A parser that silently matches nothing is the failure.
#
# Found by path, so a file that is not there FAILS: after a rename, a skip
# here would be a guard testing nothing.
{
    my $read = 0;
    for my $file (qw(
        lib/PVE/Storage/Custom/HPE/Common/Multipath.pm
        lib/PVE/Storage/Custom/HPE/Common/ISCSI.pm
    )) {
        my $source = '';
        if (open(my $fh, '<', $file)) {
            local $/;
            $source = <$fh>;
            close($fh);
        }
        ok(length $source, "$file was read") or next;
        $read++;

        like($source, qr/local\s+\$ENV\{LC_ALL\}\s*=\s*'C'/,
            "$file pins the C locale before running a command")
            or diag('a translated tool answers in the node\'s language and'
                  . ' every parser here silently matches nothing');

        # Comments are allowed to name the string; code is not.
        (my $code = $source) =~ s/^\s*#.*$//mg;
        unlike($code, qr/No such file or directory/,
            "$file decides nothing by matching strerror text");
    }
    cmp_ok($read, '>', 0, 'the locale guard read more than zero files');
}

# ---------------------------------------------------------------------------
# A corrupt temporary-clone record must not delete a real disk
#
# The reaper runs unattended in the background of a poll and deletes array
# volumes. Its gate used to be "does the name start with this storage's
# prefix" — which every VM disk on the storage also satisfies. A record
# naming a real disk was therefore enough to delete it with nobody watching.
#
# On this family the infix is '-t', two bytes, and that is also how a TPM
# state disk is spelt ('-t{n}', lesson 3) — and how a storage id that starts
# with 't' appears inside every one of its names ('pve-tank-...'). So the
# question asked here is not "does the name carry the infix" but "is it a
# temporary clone and not a volume", and it is asked of the reaper itself.
# ---------------------------------------------------------------------------

{
    my $prefix = $N->volume_prefix('msa1');
    my $infix  = $N->temp_clone_infix;

    # What the reaper is for.
    my $temp = $N->encode_temp_clone_name("${prefix}100-d0", 'abc');
    ok(index($temp, $prefix) == 0, 'a temporary clone carries the prefix');
    ok(index($temp, $infix) > 0, 'and the infix that identifies it as one');
    ok(!defined $N->decode_volume_name($temp), '... and decodes as no volume');

    # What must never be mistaken for one. Each decodes as a volume, which is
    # the property a correct gate checks.
    for my $real ("${prefix}100-d0", "${prefix}101-d3", "${prefix}100-ci",
                  "${prefix}100-t0", "${prefix}100-st-pre-test", 'pve-tank-100-d0') {
        ok(defined $N->decode_volume_name($real),
            "'$real' decodes as a volume, so it is not a temporary clone");
    }

    {
        package Test::ReapPlugin;
        use base 'PVE::Storage::Custom::HPEMSAPlugin';

        our %ON_ARRAY;
        our @RELEASED;

        sub _array_get_volume {
            my ($class, $scfg, $name) = @_;
            return $ON_ARRAY{$name} ? { name => $name, size => 4194304 } : undef;
        }
        sub _array_get_wwid { return undef }
        sub _release_volume {
            my ($class, $scfg, $storeid, $name) = @_;
            push @RELEASED, $name;
            delete $ON_ARRAY{$name};
            return 1;
        }
    }

    # A record as a corrupt or hand-edited file would leave it: old, and no
    # live pid.
    my $record = sub {
        my ($storeid, @names) = @_;
        open(my $fh, '>', $W->temp_clone_file($storeid)) or die $!;
        print $fh encode_json({ map { $_ => { created => 1 } } @names });
        close($fh);
    };

    my $scfg = { 'msa-pool' => 'A' };

    my @cases = (
        # storeid, a real temporary clone, the real disks the record names
        ['msa1', 'pve-msa1-100-d0-tabc',
            ['pve-msa1-100-d0', 'pve-msa1-100-ci'], []],
        ['msa1', 'pve-msa1-100-t0-tabc',
            [], ['pve-msa1-100-t0', 'pve-msa1-100-st-pre-test']],
        ['tank', 'pve-tank-100-d0-t9',
            [], ['pve-tank-100-d0', 'pve-tank-101-ci']],
    );

    for my $case (@cases) {
        my ($storeid, $clone, $safe, $real_disks) = @$case;

        %Test::ReapPlugin::ON_ARRAY = map { $_ => 1 } ($clone, @$safe, @$real_disks);
        @Test::ReapPlugin::RELEASED = ();
        $record->($storeid, $clone, @$safe, @$real_disks);

        {
            local $SIG{__WARN__} = sub {};
            Test::ReapPlugin->_reap_temp_clones($storeid, $scfg);
        }
        my %released = map { $_ => 1 } @Test::ReapPlugin::RELEASED;

        # The positive control: without it, a reaper that never runs passes
        # every refusal below.
        ok($released{$clone}, "[$storeid] the reaper removes the real temporary clone '$clone'");

        for my $real (@$safe) {
            ok(!$released{$real}, "[$storeid] a record naming the disk '$real' does not delete it")
                or diag('this disk would be deleted unattended');
        }

        for my $real (@$real_disks) {
            ok(!$released{$real}, "[$storeid] a record naming the disk '$real' does not delete it")
                or diag('this disk would be deleted unattended');
        }
    }

    # The same gate sits in _remove_temp_clone, which the snapshot-access
    # path reaches directly, and in the release of a snapshot's clones before
    # the snapshot is deleted (rule 16).
    {
        %Test::ReapPlugin::ON_ARRAY = ('pve-msa1-100-t0' => 1);
        @Test::ReapPlugin::RELEASED = ();
        {
            local $SIG{__WARN__} = sub {};
            Test::ReapPlugin->_remove_temp_clone($scfg, 'msa1', 'pve-msa1-100-t0');
        }
        is_deeply(\@Test::ReapPlugin::RELEASED, [],
            '_remove_temp_clone refuses a TPM disk named as a temporary clone');
    }
    {
        %Test::ReapPlugin::ON_ARRAY = ('pve-msa1-100-t0' => 1);
        @Test::ReapPlugin::RELEASED = ();
        open(my $fh, '>', $W->temp_clone_file('msa1')) or die $!;
        print $fh encode_json({ 'pve-msa1-100-t0' => { created => time(), pid => $$,
                                                       snapshot => $SNAP } });
        close($fh);
        {
            local $SIG{__WARN__} = sub {};
            Test::ReapPlugin->_release_snapshot_clones($scfg, 'msa1', $SNAP);
        }
        is_deeply(\@Test::ReapPlugin::RELEASED, [],
            'deleting a snapshot does not delete a TPM disk recorded as its clone');
    }
    unlink($W->temp_clone_file($_)) for qw(msa1 tank);
}

# ---------------------------------------------------------------------------
# Against the fake MSA: the lost race, and the EFI disk end to end
#
# The real plugin, client and HTTPS transport against t/fake/msa.py. Two
# questions the in-process stand-ins above cannot answer, because both depend
# on how the array's answer travels through the client:
#
#   - When another worker takes the disk id between the existence check and
#     the create, the array refuses the create. The allocation must move on
#     to the next id, not fail: that is what keeping check-then-create inside
#     the retry loop is for (rule 22).
#   - A 540672-byte request reaches an array that rounds DOWN and refuses
#     anything under one granule.
# ---------------------------------------------------------------------------

SKIP: {
    my @missing = grep { my $t = $_; !grep { -x "$_/$t" } split /:/, ($ENV{PATH} // '') }
                  qw(python3 openssl);
    skip "@missing not installed; the fake MSA cannot run", 8 if @missing;
    skip 'libwww-perl with https is missing', 8
        unless eval { require LWP::UserAgent; require LWP::Protocol::https; 1 };

    my $dir  = tempdir(CLEANUP => 1);
    my $cert = "$dir/fake.pem";
    system("openssl req -x509 -newkey rsa:2048 -keyout $cert -out $cert"
                  . " -days 1 -nodes -subj /CN=127.0.0.1 2>/dev/null") == 0
        or skip 'openssl could not make a certificate', 8;

    my ($out, $in);
    my $pid = open2($out, $in, 'python3', 't/fake/msa.py', '--port', '0',
                    '--cert', $cert, '--max-sessions', '4');
    my $ready = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm(15);
        my $line = <$out>;
        alarm(0);
        $line;
    };
    alarm(0);
    my ($port) = ($ready // '') =~ /^READY (\d+)/;
    ok($port, 'the fake MSA started') or skip 'the fake MSA did not start', 7;

    my $state = sub {
        my $ua = LWP::UserAgent->new(ssl_opts => { verify_hostname => 0, SSL_verify_mode => 0 },
                                     timeout => 5);
        my $r = $ua->get("https://127.0.0.1:$port/fake/state");
        die "fake state: " . $r->status_line unless $r->is_success;
        return decode_json($r->decoded_content(charset => 'none'));
    };

    no warnings 'redefine', 'once';
    local *PVE::Storage::Custom::HPEMSAPlugin::_password = sub { 'Abcd_1234' };
    local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids =
        sub { [ 'iqn.1993-08.org.debian:01:hostile' ] };
    local *PVE::Storage::Custom::HPE::Common::BlockBase::cleanup_lun_devices = sub { 1 };
    local *PVE::Storage::Custom::HPE::Common::BlockBase::get_multipath_device = sub { undef };
    local *PVE::Storage::Custom::HPE::Common::BlockBase::get_multipath_slaves = sub { [] };
    local *PVE::Storage::Custom::HPE::Common::BlockBase::is_block_device = sub { 0 };
    local *PVE::Storage::Custom::HPE::Common::BlockBase::is_device_in_use = sub { 0 };
    local *PVE::Storage::Custom::HPE::Common::BlockBase::_spawn_background_reaper = sub { 1 };

    my $store = 'msa1';
    my $scfg  = {
        'hpe-portal'       => "127.0.0.1:$port",
        'hpe-username'     => 'manage',
        'hpe-cluster-name' => 'pve',
        'hpe-protocol'     => 'iscsi',
        'msa-pool'         => 'A',
    };
    $P->_array_ensure_host($scfg, $store);

    # The EFI disk: PVE passes KiB.
    my $efi = eval { $P->alloc_image($store, $scfg, 120, 'raw', undef, EFI_DISK_BYTES / 1024) };
    is($efi, 'vm-120-disk-0', 'a 540672-byte disk is allocated on an array that rounds down')
        or diag($@);
    my $size = ($state->()->{volumes}{'pve-msa1-120-d0'} // {})->{size} // 0;
    cmp_ok($size, '>=', EFI_DISK_BYTES, '... and is at least as large as PVE asked');

    my $odd = eval { $P->alloc_image($store, $scfg, 121, 'raw', undef, 1024 * 1024 + 1) };
    $size = ($state->()->{volumes}{'pve-msa1-121-d0'} // {})->{size} // 0;
    cmp_ok($size, '>=', (1024 * 1024 + 1) * 1024,
        'a size one KiB past a granule is not rounded down by the array');

    # The lost race, made deterministic: the competitor creates the very name
    # this worker chose, after its existence check and before its create.
    my $orig = \&PVE::Storage::Custom::HPEMSAPlugin::_array_create_volume;
    my $raced = 0;
    local *PVE::Storage::Custom::HPEMSAPlugin::_array_create_volume = sub {
        my ($class, $cfg, $sid, $name, $bytes, %opts) = @_;
        unless ($raced++) {
            $class->_api($cfg, storeid => 'competitor')
                  ->volume_create($name, 4 * 1024 * 1024, pool => 'A');
        }
        return $orig->(@_);
    };

    my $won = eval {
        local $SIG{__WARN__} = sub {};
        $P->alloc_image($store, $scfg, 130, 'raw', undef, 4096);
    };
    my $err = $@;
    ok($raced, '(the competitor took the name between check and create)');
    ok($state->()->{volumes}{'pve-msa1-130-d0'}, "(the competitor's volume is on the array)");
    {
        is($won, 'vm-130-disk-1',
            'a worker that loses the race for a disk id moves on to the next one')
            or diag($err);
    }

    kill('TERM', $pid);
    for (1 .. 20) { last if waitpid($pid, POSIX::WNOHANG()) == $pid; select(undef, undef, undef, 0.1) }
    kill('KILL', $pid);
    waitpid($pid, POSIX::WNOHANG());
}


# ===========================================================================
# HPE Nimble / Alletra 5000/6000 (hpenimble)
#
# The same three questions for the second family: what an operator's storage
# id becomes on the array, what the ownership gate lets through, and what a
# corrupt state file or a hostile row from the array can make the plugin do.
# Nimble names are exact (no truncation, so no digest form) and carry their
# volume; the hostile part is that a name is only half of the proof, and the
# array's vol_id / listing is the other half.
# ===========================================================================

use PVE::Storage::Custom::HPENimblePlugin;
use PVE::Storage::Custom::HPE::Nimble::Naming;

my $NP = 'PVE::Storage::Custom::HPENimblePlugin';
my $NN = 'PVE::Storage::Custom::HPE::Nimble::Naming';

# Hostile storage ids and cluster names.
{
    my @ids = ('a', 'x' x 200, 'has.dots', 'has_under', '../../etc/passwd',
               "tab\there", 'quote"\'q', 'semi;colon', 'dollar$sign', '${brace}',
               'star*?', "new\nline", "\x{4e2d}\x{6587}");
    my $max = $NN->max_volume_name_length;

    for my $id (@ids) {
        (my $shown = $id) =~ s/\s+/ /g;
        $shown = substr($shown, 0, 30);
        $shown = 'non-ASCII' if $shown =~ /[^\x00-\x7f]/;

        my $prefix = eval { $NN->volume_prefix($id) };
        if (defined $prefix) {
            like($prefix, qr/\Apve-[A-Za-z0-9][A-Za-z0-9.:-]*-\z/,
                "[nimble] the prefix for '$shown' holds only characters NimbleOS allows");
            my $vol = eval { $NN->encode_volume_name($id, 100, 0) };
            ok(!defined $vol || length($vol) <= $max,
                "[nimble] ... and a volume name built on it fits $max");
        } else {
            pass("[nimble] '$shown' is refused rather than turned into a name");
            pass('[nimble] (nothing to fit)');
        }

        my $host = eval { $NN->encode_host_name($id, $id) };
        ok(!defined $host || $host =~ /\A[A-Za-z0-9][A-Za-z0-9.:-]{0,63}\z/,
            "[nimble] an initiator group name from cluster and node '$shown' is safe and fits 64");
    }
}

# The ownership gate (rule 17).
{
    my $mine  = $NN->encode_volume_name('nim1', 100, 0);
    my $other = $NN->encode_volume_name('nim2', 100, 0);
    my $snap  = $NN->encode_snapshot_name($mine, 'before');

    ok($NN->is_pve_managed_volume($mine, 'nim1'), '[nimble] own volume: managed');
    ok(!$NN->is_pve_managed_volume($other, 'nim1'), "[nimble] another storage's volume: not");
    ok(!$NN->is_pve_managed_volume("${mine}x", 'nim1'), '[nimble] a name that only STARTS like one: not');
    ok(!$NN->is_pve_managed_volume('pve-nim1-anything', 'nim1'), '[nimble] the prefix alone: not');
    ok(!$NN->is_pve_managed_volume('pve-nim10-100-disk0', 'nim1'),
        "[nimble] a storage whose id merely extends this one's: not");
    ok($NN->is_pve_managed_volume($snap, 'nim1'), '[nimble] own snapshot: managed');
    ok(!$NN->is_pve_managed_volume($NN->encode_snapshot_name($other, 'before'), 'nim1'),
        "[nimble] a snapshot of another storage's volume: not");
}

# The plugin's destructive entry points, against names and rows that should
# not pass. Nothing here reaches an array: each refusal happens first.
{
    no warnings 'redefine', 'once';
    my @sent;
    local *PVE::Storage::Custom::HPENimblePlugin::_api = sub {
        return bless {}, 'Test::NimbleDeadAPI';
    };
    {
        package Test::NimbleDeadAPI;
        our $AUTOLOAD;
        sub AUTOLOAD { push @sent, $AUTOLOAD; die "no array here\n" }
        sub DESTROY {}
    }
    use warnings 'redefine';

    my $mine   = $NN->encode_volume_name('nim1', 100, 0);
    my $other  = $NN->encode_volume_name('nim2', 100, 0);
    my $scfg   = { 'nimble-pool' => 'default', 'hpe-protocol' => 'iscsi' };

    ok(!eval { $NP->_array_snapshot_delete($scfg, 'nim1', 'operator-snapshot'); 1 },
        '[nimble] a snapshot name this plugin does not generate is never deleted');
    ok(!eval { $NP->_array_snapshot_delete($scfg, 'nim1',
        $NN->encode_snapshot_name($other, 'x')); 1 },
        "[nimble] nor a snapshot of another storage's volume");
    ok(!eval { $NP->_array_clone($scfg, 'nim1', $other, $mine); 1 },
        '[nimble] a clone source that is not one of our snapshots is refused');
    ok(!eval { $NP->_array_clone($scfg, 'nim1', $NN->encode_snapshot_name($mine, 'x'),
        'operator-volume'); 1 }, '[nimble] a clone TARGET this storage does not name is refused');
    ok(!eval { $NP->_array_map_to_host($scfg, 'operator-volume', 'g', storeid => 'nim1'); 1 },
        "[nimble] a volume this storage did not name is never mapped");
    ok(!eval { $NP->_array_snapshot_create($scfg, 'nim1', $mine,
        $NN->encode_snapshot_name($other, 'x')); 1 },
        "[nimble] a snapshot is never created under a name that decodes to another volume");
    ok(!eval { $NP->_array_snapshot_rollback($scfg, 'nim1', $mine,
        $NN->encode_snapshot_name($other, 'x')); 1 },
        "[nimble] nor restored from one");
    is_deeply(\@sent, [], '[nimble] ... and not one of those refusals reached the array');

    # A snapshot row the array lists under volume A whose name says volume B
    # is not one of A's snapshots, whatever the name looks like.
    my $row = $NP->_snapshot_row({ name => $NN->encode_snapshot_name($other, 'x') }, $mine);
    ok(!$NP->_decode_snapshot_row($row),
        '[nimble] a row listed under one volume and named for another is not decoded');
    ok(!$NP->_snapshot_row({ name => $NN->encode_snapshot_name($mine, 'x'),
        vol_name => $other }, $mine), "[nimble] a row whose vol_name is another volume's is dropped");
    ok(!$NP->_snapshot_row({ name => { evil => 1 } }, $mine), '[nimble] a name that is not a string is dropped');

    # A clone that names a marker of ANOTHER storage is not this storage's
    # linked clone.
    my $parents = $NP->_array_clone_parents($scfg, 'nim1', [
        { name => $mine, base_snap_name => $NN->encode_base_snapshot_name($other) },
        { name => $mine, base_snap_name => { x => 1 } },
        { name => $mine, base_snap_name => $NN->encode_base_snapshot_name(
              $NN->encode_volume_name('nim1', 200, 0)), parent_vol_name => $other },
    ]);
    is_deeply($parents, {}, '[nimble] no clone parent from a foreign, malformed or contradictory row');
}

# Hostile values for the counts the destructive paths decide on: anything
# that is not a plain non-negative integer is "cannot tell", never 0.
{
    my $api = bless {}, 'PVE::Storage::Custom::HPE::Nimble::API';
    for my $v (undef, '', 'zero', '-1', '1e3', [], {}, '0 ') {
        my $shown = defined $v ? (ref $v ? ref($v) : "'$v'") : 'undef';
        ok(!defined $api->volume_num_connections({ num_connections => $v }),
            "[nimble] num_connections $shown reads as unknown");
    }
    is($api->volume_num_connections({ num_connections => 0 }), 0, '[nimble] 0 reads as 0');
}

# A corrupt temporary-clone record must not delete a real disk. Nimble's
# temp clones are '<volume>-tmpsnap-<token>': a record naming a real disk,
# a snapshot or a template marker must not reach a delete.
{
    {
        package Test::NimbleReap;
        use base 'PVE::Storage::Custom::HPENimblePlugin';
        our (%ON_ARRAY, @RELEASED);
        sub _array_get_volume { my ($c, $s, $n) = @_; return $ON_ARRAY{$n} ? { name => $n, size => 1 } : undef }
        sub _array_get_wwid { return undef }
        sub _release_volume { my ($c, $s, $st, $n) = @_; push @RELEASED, $n; delete $ON_ARRAY{$n}; 1 }
    }

    my $disk  = $NN->encode_volume_name('nim1', 100, 0);
    my $ci    = $NN->encode_cloudinit_name('nim1', 100);
    my $temp  = $NN->encode_temp_clone_name($disk, 'abc');
    my @real  = ($disk, $ci, $NN->encode_snapshot_name($disk, 'x'),
                 $NN->encode_base_snapshot_name($disk),
                 $NN->encode_volume_name('nim2', 100, 0) . '-tmpsnap-abc');

    %Test::NimbleReap::ON_ARRAY = map { $_ => 1 } ($temp, @real);
    @Test::NimbleReap::RELEASED = ();
    open(my $fh, '>', $W->temp_clone_file('nim1')) or die $!;
    print $fh encode_json({ map { $_ => { created => 1 } } ($temp, @real) });
    close($fh);
    {
        local $SIG{__WARN__} = sub {};
        Test::NimbleReap->_reap_temp_clones('nim1', { 'nimble-pool' => 'default' });
    }
    my %released = map { $_ => 1 } @Test::NimbleReap::RELEASED;
    ok($released{$temp}, '[nimble] the reaper removes the real temporary clone');
    ok(!$released{$_}, "[nimble] a record naming '$_' does not delete it") for @real;
    unlink($W->temp_clone_file('nim1'));
}

done_testing();

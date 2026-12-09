#!/usr/bin/perl
# The contract with the PVE version installed on this machine.
#
# Everything here is read off `/usr/share/perl5/PVE/` rather than remembered.
# The point is to fail when a PVE upgrade changes something underneath the
# plugin — a raised API version, a new base method that dies, a base method
# that reaches for a path this plugin cannot provide — instead of finding out
# from a customer.
#
# Ported from jt-pve-storage-dellemc (c39f785).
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

BEGIN {
    eval { require PVE::Storage; require PVE::Storage::Plugin; 1 }
        or plan skip_all => 'PVE::Storage is not available (not a Proxmox VE node)';
}

use PVE::Storage::Custom::HPEMSAPlugin;
use PVE::Storage::Custom::HPENimblePlugin;

# Both of this package's plugins, in one process, beside every third-party
# plugin installed on the node: that is how PVE loads them.
my @PLUGINS = qw(
    PVE::Storage::Custom::HPEMSAPlugin
    PVE::Storage::Custom::HPENimblePlugin
);
my %OURS = map { $_->type() => 1 } @PLUGINS;

# PVE::Storage registers every plugin INSTALLED under
# /usr/share/perl5/PVE/Storage/Custom when it loads — on this node that
# includes jt-pve-storage-dellemc's, which this file never names (t/11). The
# plugin under test comes from lib/ and is not installed while it is being
# developed, so it is registered here the way PVE would, and the schema is
# rebuilt with every plugin on the node in it.
{
    my $registered = PVE::Storage::Plugin->private()->{plugins} // {};
    for my $plugin (@PLUGINS) {
        $plugin->register() unless $registered->{ $plugin->type() };
    }
}

# The generic type of a guest volume type: 'vm-vol' and 'vm-state' are
# 'images', 'ct-vol' is 'rootdir'. PVE before 9.3 has neither the types nor
# the helper, and answers 'images' anyway.
sub _generic_vtype {
    my ($vtype) = @_;
    my $generic = eval {
        require PVE::Storage::Common;
        PVE::Storage::Common->can('generic_vtype')
            ? PVE::Storage::Common::generic_vtype($vtype) : undef;
    };
    return $generic // $vtype;
}

# ---------------------------------------------------------------------------
# API version
# ---------------------------------------------------------------------------

my $APIVER = PVE::Storage::APIVER();
my $APIAGE = PVE::Storage::APIAGE();

diag("PVE::Storage APIVER=$APIVER APIAGE=$APIAGE (accepts "
    . ($APIVER - $APIAGE) . "..$APIVER)");

for my $plugin (@PLUGINS) {
    my $claim = $plugin->api();

    cmp_ok($claim, '<=', $APIVER,
        "$plugin claims no more than this PVE offers")
        or diag("A plugin claiming more is REJECTED and every storage of this"
              . " type disappears from the node");

    cmp_ok($claim, '>=', $APIVER - $APIAGE,
        "$plugin claims no less than this PVE accepts");

    is($claim, $APIVER, "$plugin matches exactly, so PVE stays quiet")
        or diag("Anything lower makes PVE warn on every load of PVE::Storage,"
              . " which is once per pvesm call. If this fails because PVE is"
              . " newer than APIVERSION_MAX, implement that version's delta"
              . " and raise it.");
}

# ---------------------------------------------------------------------------
# Base methods this plugin must not inherit
#
# Read out of the installed Plugin.pm: any method whose body reaches for
# filesystem_path (which needs a storeid PVE never provides here) or that
# simply dies. Inheriting one of those means an operation fails with a message
# about a method the caller never asked for.
# ---------------------------------------------------------------------------

my $plugin_source = do {
    my $file = $INC{'PVE/Storage/Plugin.pm'};
    open(my $fh, '<', $file) or die "cannot read $file: $!";
    local $/;
    <$fh>;
};

# Split into subs. Good enough for a source that indents its closing braces at
# column zero, which this one does.
my %body;
for my $chunk (split /^sub /m, $plugin_source) {
    next unless $chunk =~ /\A(\w+)\s*(?:\([^)]*\))?\s*\{/;
    $body{$1} = $chunk;
}

ok(scalar(keys %body) > 50, 'the installed Plugin.pm parsed into subs')
    or BAIL_OUT('cannot read the base plugin; the rest of this file is void');

# Methods PVE only calls for a content type this plugin does not declare.
# Each one is paired with the content type that would make it reachable, and
# that pairing is asserted below — so declaring the content type later forces
# the override rather than silently inheriting a broken implementation.
my %ONLY_FOR_CONTENT = (
    prune_backups => 'backup',
);

my @dangerous;
for my $method (sort keys %body) {
    next if $method eq 'filesystem_path';       # the one we already refuse
    next if $method =~ /^(?:parse|verify|encode|decode)_/;   # pure helpers
    next if $ONLY_FOR_CONTENT{$method};

    my $text = $body{$method};
    push @dangerous, [$method, 'reaches filesystem_path']
        if $text =~ /\$class->filesystem_path\(/;
    push @dangerous, [$method, 'dies by default']
        if $text =~ /die\s+["'][^"']*not implemented/;
}

diag("base methods that must be overridden: "
    . join(', ', map { $_->[0] } @dangerous));

for my $entry (@dangerous) {
    my ($method, $why) = @$entry;

    for my $plugin (@PLUGINS) {
        my $ours = $plugin->can($method);
        my $base = PVE::Storage::Plugin->can($method);

        isnt($ours, $base, "$plugin overrides $method (base $why)")
            or diag("PVE would call the base implementation, which $why."
                  . " Implement it, or die with a message that says what the"
                  . " operation was.");
    }
}

# The exceptions above hold only while the content type stays undeclared.
for my $method (sort keys %ONLY_FOR_CONTENT) {
    my $content = $ONLY_FOR_CONTENT{$method};

    for my $plugin (@PLUGINS) {
        my $declared = $plugin->plugindata()->{content}[0] // {};

        ok(!$declared->{$content},
            "$plugin does not declare '$content' content, which is the only"
          . " way PVE would call the inherited $method")
            or diag("Declaring '$content' makes PVE call the base $method,"
                  . " which reaches filesystem_path. Override it first.");
    }
}

# ---------------------------------------------------------------------------
# Property declaration
#
# PVE::SectionConfig::init dies on a duplicate property name, and the failure
# is not scoped to the plugin that caused it: it happens while PVE builds the
# storage schema, so every storage on the node stops working.
# ---------------------------------------------------------------------------

{
    my %seen;
    my @duplicates;

    for my $plugin (@PLUGINS) {
        my $props = $plugin->properties();
        for my $name (sort keys %$props) {
            push @duplicates, "$name (also in $seen{$name})" if $seen{$name};
            $seen{$name} = $plugin;
        }
    }

    is_deeply(\@duplicates, [],
        'no property name is declared by two of our plugins')
        or diag('PVE dies with "duplicate property" while building the schema,'
              . ' and every storage on the node stops working');

    # Every option must resolve to a declared property, or PVE complains about
    # an unknown one at parse time.
    for my $plugin (@PLUGINS) {
        my $options = $plugin->options();
        my @undeclared = grep { !$seen{$_} && !PVE::Storage::Plugin->can('') }
            grep { !exists $seen{$_} } sort keys %$options;

        # PVE's own generic options are declared by the base class.
        my $base_props = PVE::Storage::Plugin->private()->{propertyList} // {};
        @undeclared = grep { !exists $base_props->{$_} } @undeclared;

        is_deeply(\@undeclared, [],
            "$plugin declares every option it uses");
    }
}

# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------

{
    my $registered = PVE::Storage::Plugin->private()->{plugins} // {};

    for my $plugin (@PLUGINS) {
        my $type = $plugin->type();
        ok($registered->{$type}, "$type is registered with PVE")
            or diag('PVE registers custom plugins itself; the module must not'
                  . ' call register() on its own');
    }

    # ADR-002, at the level where it bites. SectionConfig::init dies on a
    # duplicate property name while building the schema for EVERY type, so a
    # collision with another installed plugin — jt-pve-storage-dellemc on
    # this node — takes every storage on the node down, not only ours.
    my @others = sort grep { !$OURS{$_} }
                 grep { ($registered->{$_} // '') =~ /::Custom::/ } keys %$registered;
    diag('other third-party storage types in this process: '
        . (@others ? join(', ', @others) : 'none'));

    ok(eval { PVE::Storage::Plugin->init(); 1 },
        'the storage schema builds with this plugin and every installed one'
      . ' registered together')
        or diag("SectionConfig::init died: $@ — on a node, every storage stops");

    # And storage.cfg round-trips through the schema PVE just built: what an
    # operator writes is what the plugin receives.
    my $cfg = PVE::Storage::Plugin->parse_config('storage.cfg', <<'CFG');
hpemsa: msa1
	hpe-portal 10.0.0.1,10.0.0.2
	hpe-username manage
	hpe-protocol iscsi
	msa-pool A
	msa-snapshot-retention never-delete
	content images

hpenimble: nimble1
	hpe-portal 10.0.0.9
	hpe-username admin
	hpe-protocol iscsi
	hpe-host-mode per-node
	nimble-pool default
	nimble-folder pve
	nimble-subnet data1
	content images
CFG
    my $ids = $cfg->{ids} // {};
    is($ids->{msa1}{type}, 'hpemsa', 'an hpemsa section parses');
    is($ids->{msa1}{'msa-pool'}, 'A', '... with its family option');
    is($ids->{msa1}{shared}, 1,
        '... and PVE marks it shared, which live migration needs');
    is($ids->{nimble1}{type}, 'hpenimble', 'an hpenimble section parses beside it');
    is($ids->{nimble1}{'nimble-pool'}, 'default', '... with its family options');
    is($ids->{nimble1}{'nimble-folder'}, 'pve', '... all of them');
    is($ids->{nimble1}{'hpe-host-mode'}, 'per-node',
        '... and a shared option, declared by whichever plugin PVE asked first');
    is($ids->{nimble1}{shared}, 1, '... and PVE marks it shared too');

    # Shared storage: PVE forces `shared 1` for these types in parse_config,
    # which is what makes live migration possible.
    no warnings 'once';
    for my $plugin (@PLUGINS) {
        my $type = $plugin->type();
        ok(scalar(grep { $_ eq $type } @PVE::Storage::Plugin::SHARED_STORAGE),
            "$type is marked as shared storage");
    }
}

# ---------------------------------------------------------------------------
# The abstract interface between BlockBase and its families
#
# BlockBase dies with "must implement" when a family is missing one of these,
# and that only happens when the operation is first tried — which for several
# of them means the first time anyone deletes a disk or reads a snapshot.
# ---------------------------------------------------------------------------

{
    my $base = 'PVE::Storage::Custom::HPE::Common::BlockBase';

    # Every _array_* method the base class declares abstract.
    my $file = $INC{'PVE/Storage/Custom/HPE/Common/BlockBase.pm'};
    my $source = do {
        open(my $fh, '<', $file) or die "cannot read $file: $!";
        local $/;
        <$fh>;
    };

    my @abstract;
    while ($source =~ /^sub (_array_\w+)\s*\{\s*\$_\[0\]->_abstract/gm) {
        push @abstract, $1;
    }

    cmp_ok(scalar(@abstract), '>=', 15,
        'the abstract interface was found in the base class');

    for my $family (@PLUGINS) {
        my @missing = grep {
            ($family->can($_) // 0) == ($base->can($_) // 1)
        } @abstract;

        is_deeply(\@missing, [], "$family implements every abstract method")
            or diag("still abstract: @missing — these die with 'must implement'"
                  . " the first time the operation is tried, which for some of"
                  . " them is the first delete or the first snapshot read");
    }
}

# ---------------------------------------------------------------------------
# plugindata
# ---------------------------------------------------------------------------

for my $plugin (@PLUGINS) {
    my $data = $plugin->plugindata();

    ok(ref($data->{content}) eq 'ARRAY', "$plugin declares content types");
    ok($data->{content}[0]{images}, "$plugin holds VM disks");
    ok($data->{format}[0]{raw}, "$plugin holds raw volumes");
    is($data->{format}[1], 'raw', "$plugin defaults to raw");

    # A format this plugin cannot produce must not be offered.
    ok(!$data->{format}[0]{qcow2}, "$plugin does not claim qcow2");
    ok(!$data->{format}[0]{subvol}, "$plugin does not claim subvol");
}

# ---------------------------------------------------------------------------
# parse_volname, against how PVE actually consumes it
# ---------------------------------------------------------------------------

# PVE::Storage::storage_migrate builds the target volume name for a move to a
# storage of another type out of element 1, and for a storage without a
# 'path' it uses that string as the whole volume name. RBDPlugin — the plugin
# whose 'base-X/vm-Y' volname form this one copies — returns the LEAF there.
# Returning the whole volname instead would make the target name refer to a
# base image the target storage has never heard of, and the failure would
# name the wrong volume.
{
    my $rbd = 'PVE::Storage::RBDPlugin';

  SKIP: {
        skip 'RBDPlugin is not installed', 1 + scalar(@PLUGINS)
            unless eval { require PVE::Storage::RBDPlugin; 1 };

        my @rbd = $rbd->parse_volname('base-100-disk-0/vm-101-disk-0');
        is($rbd[1], 'vm-101-disk-0',
            'RBD, the reference for this volname form, returns the leaf name');

        for my $plugin (@PLUGINS) {
            my @ours = $plugin->parse_volname('base-100-disk-0/vm-101-disk-0');

            # isBase is compared as a truth value: RBD leaves it undef for a
            # clone where this plugin returns 0, and every consumer asks
            # `if ($isBase)`.
            #
            # The vtype is compared by its generic type. From PVE 9.3 (storage
            # API 17) RBD answers 'vm-vol' and this plugin keeps answering
            # 'images', which the ApiChangeLog allows and which every check in
            # PVE accepts through PVE::Storage::Common::vtype_matches — see
            # the note on APIVERSION_MAX in Common::BlockBase.
            is_deeply(
                [_generic_vtype($ours[0]), @ours[1 .. 4], ($ours[5] ? 1 : 0), $ours[6]],
                [_generic_vtype($rbd[0]),  @rbd[1 .. 4],  ($rbd[5]  ? 1 : 0), $rbd[6]],
                "$plugin parses a linked clone the way RBDPlugin does")
                or diag("ours: @{[ map { $_ // 'undef' } @ours ]}\n"
                      . " rbd: @{[ map { $_ // 'undef' } @rbd  ]}");
        }
    }
}

# ---------------------------------------------------------------------------
# volume_has_feature, against how PVE actually consumes it
# ---------------------------------------------------------------------------

# PVE::API2::Qemu refuses a snapshot, a rename or a clone outright when the
# plugin answers no, so a feature table that misreads its own volname turns
# into "the feature is not available on this storage" with nothing to debug.
for my $plugin (@PLUGINS) {
    my $scfg = {};
    my $clone = 'base-100-disk-0/vm-101-disk-0';

    ok($plugin->volume_has_feature($scfg, 'snapshot', 'st', $clone),
        "$plugin allows a snapshot of a linked clone");
    ok(!$plugin->volume_has_feature($scfg, 'snapshot', 'st', 'base-100-disk-0'),
        "$plugin does not offer to snapshot a base image itself");
}

# ---------------------------------------------------------------------------
# Methods PVE calls that the base class answers uselessly for a storage
# without a 'path'
# ---------------------------------------------------------------------------

for my $plugin (@PLUGINS) {
    my $scfg = {};

    # LXC freezes a container's filesystem before a snapshot only if the
    # storage asks it to. A container's root is mounted on THIS host and is
    # being written to while the array snapshots it; without the freeze the
    # snapshot is crash-consistent at best. ZFSPlugin, the other plugin where
    # an external appliance takes the snapshot, answers 1.
    ok($plugin->volume_snapshot_needs_fsfreeze(),
        "$plugin asks LXC to freeze a container before a snapshot")
        or diag('PVE::LXC::Config only freezes mountpoints when this is true;'
              . ' 0 means container snapshots are taken of a live filesystem');

    # storage_migrate asks both storages for their common transfer formats.
    # The base class answers "none" for a storage without a 'path', which
    # refuses every disk move to another storage type, pvesm export/import,
    # and remote migration before any code here is reached.
    my @export = $plugin->volume_export_formats($scfg, 'st', 'vm-100-disk-0',
        undef, undef, 0);
    is_deeply(\@export, ['raw+size'],
        "$plugin offers a transfer format, as LVM and RBD do");

    my @import = $plugin->volume_import_formats($scfg, 'st', 'vm-100-disk-0',
        undef, undef, 0);
    is_deeply(\@import, ['raw+size'], "$plugin accepts the same one");

    # What must still be refused.
    is_deeply([$plugin->volume_export_formats($scfg, 'st', 'vm-100-disk-0',
        undef, undef, 1)], [],
        "$plugin does not claim to transfer snapshots with the volume");
    is_deeply([$plugin->volume_export_formats($scfg, 'st',
        'base-100-disk-0/vm-101-disk-0', undef, 'base-100-disk-0', 0)], [],
        "$plugin does not claim to transfer a linked clone on its own");
    is_deeply([$plugin->volume_export_formats($scfg, 'st', 'vm-100-disk-0',
        'snap1', undef, 0)], [],
        "$plugin does not claim to export a snapshot directly");
}

# And the same answers as the plugins PVE ships for raw block volumes, read
# off the installed source rather than remembered.
SKIP: {
    skip 'LVMPlugin is not installed', 1
        unless eval { require PVE::Storage::LVMPlugin; 1 };

    my @lvm = PVE::Storage::LVMPlugin->volume_import_formats(
        {}, 'st', 'vm-100-disk-0', undef, undef, 0);
    is_deeply([$PLUGINS[0]->volume_import_formats({}, 'st', 'vm-100-disk-0',
        undef, undef, 0)], \@lvm,
        'the transfer format matches what LVMPlugin offers for a raw volume');
}

# ---------------------------------------------------------------------------
# A protocol this plugin does not implement is refused when it is configured
#
# 'hpe-protocol' offers iscsi and fc. SAS is not implemented — the MSA has SAS
# models — and a hand-written storage.cfg can name anything, so on_add_hook
# checks too (dellemc lesson 41). Without it the mistake survives until first
# use, with the storage already added.
# ---------------------------------------------------------------------------

{
    for my $plugin (@PLUGINS) {
        my %ok = map { $_ => 1 } qw(iscsi fc);

        for my $protocol (qw(iscsi fc sas sdc nvme)) {
            my $accepted = eval {
                $plugin->on_add_hook('st', { 'hpe-protocol' => $protocol });
                1;
            };

            if ($ok{$protocol}) {
                ok($accepted, "$plugin accepts '$protocol'")
                    or diag("refused with: $@");
            } else {
                ok(!$accepted, "$plugin refuses '$protocol' when it is added")
                    or diag('the storage would be created and then either fail'
                          . ' on every operation or silently use another path');
                like($@ // '', qr/\Q$protocol\E/,
                    "... naming the protocol that was asked for");
            }
        }

        ok(eval { $plugin->on_update_hook('st', { 'hpe-username' => 'manage' }); 1 },
            "$plugin allows an update that does not touch the protocol");

        ok(!eval { $plugin->on_update_hook('st', { 'hpe-protocol' => 'sas' }); 1 },
            "$plugin refuses 'sas' on an update too");
    }
}

# Two storage ids that fold to one prefix must be refused at creation. Volume
# names are built from the prefix, so on one array the two storages would list
# each other's disks and either could delete the other's. Each family folds
# with its own naming, so each is asked with a storage of its own type.
{
    no warnings 'redefine', 'once';

    my %existing = (
        'PVE::Storage::Custom::HPEMSAPlugin'    => [ 'msa-1', 'hpemsa',    'msa_1', 'msa2' ],
        'PVE::Storage::Custom::HPENimblePlugin' => [ 'nim-1', 'hpenimble', 'nim_1', 'nim2' ],
    );

    for my $plugin (@PLUGINS) {
        my ($have, $type, $folds, $differs) = @{ $existing{$plugin} };

        local *PVE::Storage::config = sub {
            return { ids => {
                $have   => { type => $type },
                'other' => { type => 'dir', path => '/tmp' },
            } };
        };

        ok(!eval { $plugin->_check_prefix_collision($folds, {}); 1 },
            "$plugin refuses a storage id that folds onto an existing prefix");
        like($@ // '', qr/same volume-name prefix/, '... saying why');
        like($@ // '', qr/\Q$have\E/, '... and naming the storage it collides with');

        ok(eval { $plugin->_check_prefix_collision($differs, {}); 1 },
            "$plugin allows one that does not collide");

        # Re-adding the same id is an update, not a collision with itself.
        ok(eval { $plugin->_check_prefix_collision($have, {}); 1 },
            "$plugin does not collide a storage with itself");
    }
}

# ---------------------------------------------------------------------------
# What the other two path-less block plugins both found necessary
#
# LVMPlugin and RBDPlugin are the two PVE plugins that are also block storage
# with no filesystem path, so a base method that BOTH of them override is a
# base method whose default does not fit that shape. Inheriting it here is
# therefore a question to answer, not a default to accept.
#
# It is the general form of two defects. volume_export/volume_import (0.7.88):
# the FORMATS methods were overridden to advertise a transfer and the
# transfer itself left to a base class that refuses it for a storage with no
# path, so every disk move was offered and then refused one call later — and
# LVM and RBD both override all four. qemu_blockdev_options (0.7.89): the
# base implementation works, but reaches the device through an unbounded
# File::stat::stat on a path under /dev, which is the uninterruptible sleep
# rule 9 exists for, in the worker starting a VM. LVM and RBD both answer
# 'host_device' without stat'ing anything.
#
# An entry in %BASE_DEFAULT_IS_RIGHT is a decision that has been made and can
# be read back. Anything else is a question nobody has asked yet.
# ---------------------------------------------------------------------------

my %BASE_DEFAULT_IS_RIGHT = (
    # Returns 'qemu' for qcow2 and 'storage' otherwise. Every volume here is
    # raw, so the base always answers 'storage', which is what this plugin
    # wants: the array takes the snapshot, not QEMU. LVM overrides it for
    # qcow2-on-LVM and RBD for the non-krbd case; neither exists here.
    volume_qemu_snapshot_method => 'always raw, so the base answers "storage"',

    # Storage API 16 (PVE 9.3). PVE reaches it only through
    # volname_for_format(), which only the base alloc_image() and
    # rename_volume() call. Both are overridden here and neither calls SUPER,
    # so the base default is never consulted. LVM and RBD override it because
    # their own alloc_image() does call volname_for_format(). If an override
    # here ever starts calling it, this entry is wrong: an array volume name
    # carries no file extension, and the base reads one as the format.
    get_parsed_format => 'only reached through the base alloc_image and'
                       . ' rename_volume, which are both overridden',
);

{
    require PVE::Storage::LVMPlugin;
    require PVE::Storage::RBDPlugin;

    my $base = 'PVE::Storage::Plugin';
    my @both;

    for my $method (sort keys %body) {
        my $bc = $base->can($method) or next;
        next if ($method =~ /^_/);
        next if (PVE::Storage::LVMPlugin->can($method) // 0) == $bc;
        next if (PVE::Storage::RBDPlugin->can($method) // 0) == $bc;
        push @both, $method;
    }

    ok(scalar(@both) > 0, 'LVMPlugin and RBDPlugin were both readable')
        or diag('the comparison found nothing to compare, which means it is'
              . ' not testing anything');

    for my $method (@both) {
        for my $plugin (@PLUGINS) {
            my $inherited = ($plugin->can($method) // 0) == $base->can($method);

            if (my $why = $BASE_DEFAULT_IS_RIGHT{$method}) {
                ok(1, "$plugin: $method inherits the base on purpose — $why");
                next;
            }

            ok(!$inherited,
                "$plugin overrides $method, which LVMPlugin and RBDPlugin"
              . " both found necessary")
                or diag("Both of the other path-less block plugins override"
                      . " $method. Either this one needs it too, or the"
                      . " reason it does not belongs in"
                      . " %BASE_DEFAULT_IS_RIGHT, where the next person can"
                      . " read it.");
        }
    }
}

# ---------------------------------------------------------------------------
# get_identity answers whether two storages are the same thing
# ---------------------------------------------------------------------------

{
    for my $plugin (@PLUGINS) {
        my $scfg = { 'hpe-portal' => '10.0.0.1,10.0.0.2' };
        my $swapped = { 'hpe-portal' => '10.0.0.2, 10.0.0.1 ' };

        is($plugin->get_identity($swapped, 's1'),
           $plugin->get_identity($scfg, 's1'),
            "$plugin: the same array written the other way round is the same"
          . " identity — 'hpe-portal' is a list, and a list has no order");

        my $one = { 'hpe-portal' => '10.0.0.1' };
        isnt($plugin->get_identity($one, 's1'),
             $plugin->get_identity($scfg, 's1'),
            "$plugin: a different set of addresses is a different identity");

    }
}

# ---------------------------------------------------------------------------
# The API client cache is keyed on the storage, not only on the array
#
# The client carries the storeid it names in every message, and the password
# read out of /etc/pve/priv/storage/<storeid>.pw. Two storages on one array
# with the same username are an ordinary setup — two pools — and a key
# without the storeid hands the second one the first one's client.
# ---------------------------------------------------------------------------

{
    for my $plugin (@PLUGINS) {
        my $scfg = {
            'hpe-portal'   => '10.0.0.1',
            'hpe-username' => 'admin',
            'hpe-password' => 'x',
            'msa-pool'      => 'A',
        };

        my $a = eval { $plugin->_api($scfg, storeid => 'msa-a') };
        my $b = eval { $plugin->_api($scfg, storeid => 'msa-b') };

      SKIP: {
            skip "$plugin: no client could be built here", 2 unless $a && $b;

            isnt($a, $b, "$plugin: two storages on one array get their own"
                       . " client");
            like($b->log_prefix, qr/msa-b/,
                "$plugin: and the second one names ITSELF in its messages,"
              . " not the storage that happened to ask first");
        }
    }
}

# ---------------------------------------------------------------------------
# sparseinit is a claim about the array's provisioning
#
# PVE acts on it by NOT writing zeroes — drive-mirror is told the target is
# zero-initialized, pbs-restore gets --skip-zero. That holds for a thin
# volume, whose unmapped LBAs read as zeroes, and not for a thick one, whose
# extents are whatever the array last had there. Answering yes for a thick
# volume puts the array's previous contents inside a guest's disk where its
# source had zeroes. Same claim 0.7.90 removed from the import path's
# dd conv=sparse, reached through QEMU instead.
# ---------------------------------------------------------------------------

{
    # No MSA option makes a volume thick: that is the pool's property, and
    # this plugin inherits BlockBase's NO for sparseinit rather than guess.
    my %thick = ();

    for my $plugin (@PLUGINS) {
        my $ask = sub {
            my ($scfg) = @_;
            return $plugin->volume_has_feature($scfg, 'sparseinit', 's1',
                'vm-100-disk-0', undef, 0, {});
        };

        if (my $cfg = $thick{$plugin}) {
            ok(!$ask->($cfg),
                "$plugin refuses sparseinit when the storage is configured"
              . " thick — those extents are whatever the array last had"
              . " there, and PVE would skip writing over them");
            ok($ask->({}),
                "$plugin still offers it for the thin default, which is"
              . " where the copy is worth skipping");
        } else {
            ok(defined $ask->({}),
                "$plugin answers sparseinit one way or the other");
        }

        ok(!$plugin->volume_has_feature({}, 'sparseinit', 's1',
                'vm-100-disk-0', 'a-snapshot', 0, {}),
            "$plugin never claims it for a snapshot");
    }
}

# ---------------------------------------------------------------------------
# The FC identifier
#
# The run-together WWPN is the form a Dell ME4024 — the same controller
# lineage — accepted for 'create host'. Whether an MSA accepts it is NOT
# VERIFIED (spec 4.2, question 7); this pins the form so that a change to it
# is a decision, not an accident. PowerStore refused this very form, which is
# why it is not assumed to be universal.
# ---------------------------------------------------------------------------

{
    no warnings 'redefine', 'once';
    no strict 'refs';

    my $MSA = 'PVE::Storage::Custom::HPEMSAPlugin';
    local *{"${MSA}::get_fc_wwpns_raw"} = sub { ['2100000e1e1d2b3c'] };

    is_deeply($MSA->_initiator_ids({ 'hpe-protocol' => 'fc' }), ['2100000e1e1d2b3c'],
        'the MSA plugin sends the run-together WWPN');

    # NimbleOS documents the colon-separated form for an FC initiator
    # (spec 13.2.2); the plugin hands over what the node reports and
    # Nimble::API formats it, so the conversion lives in one place.
    my $NIMBLE = 'PVE::Storage::Custom::HPENimblePlugin';
    local *{"${NIMBLE}::get_fc_wwpns_raw"} = sub { ['2100000e1e1d2b3c'] };
    is_deeply($NIMBLE->_initiator_ids({ 'hpe-protocol' => 'fc' }), ['2100000e1e1d2b3c'],
        'the Nimble plugin hands the node\'s WWPN to the API unchanged');
    is(PVE::Storage::Custom::HPE::Nimble::API->format_wwpn('2100000e1e1d2b3c'),
        '21:00:00:0e:1e:1d:2b:3c', '... which sends it colon-separated');
}

# ---------------------------------------------------------------------------
# The shared options are declared by exactly ONE of the two plugins, whichever
# PVE asks first (Common::Schema's OWNER rule). PVE's order is its own: the
# order the plugins happen to be registered in. Each order is tried in a
# fresh child, because the owner is fixed for the life of a process.
# ---------------------------------------------------------------------------

{
    my $common = PVE::Storage::Custom::HPE::Common::Schema->common_properties();
    my @shared = sort keys %$common;
    cmp_ok(scalar(@shared), '>=', 10, 'the shared options were found');

    for my $order ([@PLUGINS], [reverse @PLUGINS]) {
        my ($fh, $file) = File::Temp::tempfile(UNLINK => 1);
        close $fh;

        my $pid = fork();
        if (!defined $pid) {
            fail('fork failed');
            next;
        }
        if ($pid == 0) {
            PVE::Storage::Custom::HPE::Common::Schema->_reset_owner();
            my @lines;
            for my $plugin (@$order) {
                my $props = $plugin->properties();
                my $n = grep { exists $props->{$_} } @shared;
                push @lines, "$plugin $n";
            }
            # And twice: PVE asks again on every init().
            for my $plugin (@$order) {
                my $props = $plugin->properties();
                my $n = grep { exists $props->{$_} } @shared;
                push @lines, "$plugin $n";
            }
            if (open(my $out, '>', $file)) {
                print {$out} join("\n", @lines), "\n";
                close $out;
            }
            POSIX::_exit(0);
        }
        waitpid($pid, 0);

        open(my $in, '<', $file) or die $!;
        my @got = map { chomp; [ split / / ] } <$in>;
        close $in;

        my $first = $order->[0];
        my $label = join(' then ', map { $_->type() } @$order);
        is(scalar(@got), 2 * @PLUGINS, "$label: every plugin answered");
        for my $row (@got) {
            my ($plugin, $n) = @$row;
            is($n, ($plugin eq $first ? scalar(@shared) : 0),
                "$label: $plugin declares "
              . ($plugin eq $first ? 'every shared option' : 'none of them'));
        }
    }
}

# ---------------------------------------------------------------------------
# A worker's client is not cached, because a worker cannot clean up
#
# PVE::RESTEnvironment::fork_worker ends the child with POSIX::_exit, which
# skips END blocks and global destruction alike — measured on a customer's ME
# at 0.8.9, where the END block added for exactly this never ran. So nothing
# at exit can give the session back, and the only moment left is when the
# client is freed. Keeping it in a package hash is what prevents that.
# ---------------------------------------------------------------------------

{
    for my $plugin (@PLUGINS) {
        my $scfg = {
            'hpe-portal'   => '10.0.0.1',
            'hpe-username' => 'u',
            'hpe-password' => 'p',
            'msa-pool'      => 'A',
        };

        no warnings 'redefine', 'once';

        my $is_worker = 0;
        local *PVE::RESTEnvironment::is_worker = sub { $is_worker };

        my $a = eval { $plugin->_api($scfg, storeid => 'w1') };
        my $b = eval { $plugin->_api($scfg, storeid => 'w1') };

      SKIP: {
            skip "$plugin: no client could be built here", 2 unless $a && $b;

            is($a, $b, "$plugin reuses one client in a long-lived process");

            $is_worker = 1;
            my $c = eval { $plugin->_api($scfg, storeid => 'w1') };
            my $d = eval { $plugin->_api($scfg, storeid => 'w1') };

            isnt($c, $d,
                "$plugin gives a worker its own client each time — a cached"
              . " one lives until POSIX::_exit, and its session is never"
              . " given back");
        }
    }
}

# ---------------------------------------------------------------------------
# A forked child does not cache its client
#
# A client kept in a package hash lives until the process ends, and a PVE
# worker ends with POSIX::_exit — no DESTROY, no END, so the session is never
# given back. is_worker covers PVE's own workers; it does not cover run_fork,
# a timeout wrapper, or a future change to how pvestatd polls. Any of those
# leaks one session per call, which is what a customer measured on a real
# ME4024: one management session per poll, none returned, ~180 in steady
# state against the array's session ceiling.
#
# So the rule is the process, not PVE's label for it: cache only where this
# module was compiled. Anything else got here through fork.
# ---------------------------------------------------------------------------

{
    use POSIX ();
    use File::Temp qw(tempfile);

    for my $plugin (@PLUGINS) {
        my $scfg = {
            'hpe-portal'   => '10.0.0.1',
            'hpe-username' => 'u',
            'hpe-password' => 'p',
            'msa-pool'      => 'A',
        };

        # Warm the cache here, as a long-lived process does.
        my $parent = eval { $plugin->_api($scfg, storeid => 'f1') };

      SKIP: {
            skip "$plugin: no client could be built here", 2 unless $parent;

            is($plugin->_api($scfg, storeid => 'f1'), $parent,
                "$plugin reuses its client in the process that built it");

            my ($fh, $file) = tempfile(UNLINK => 1);
            close $fh;

            my $pid = fork();
            if (!defined $pid) {
                fail("$plugin: fork failed");
            } elsif ($pid == 0) {
                my $a = eval { $plugin->_api($scfg, storeid => 'f1') };
                my $b = eval { $plugin->_api($scfg, storeid => 'f1') };
                my $same = ($a && $b && $a == $b) ? 'same' : 'different';
                if (open(my $out, '>', $file)) {
                    print {$out} $same;
                    close $out;
                }
                POSIX::_exit(0);
            }
            waitpid($pid, 0);

            my $answer = do {
                open my $in, '<', $file or die $!;
                local $/;
                <$in> // '';
            };

            is($answer, 'different',
                "$plugin gives a forked child a fresh client each call, so it"
              . " is freed on return and its session goes back — a cached one"
              . " lives until POSIX::_exit and is never returned");
        }
    }
}

# ---------------------------------------------------------------------------
# PVE 9.3's generated storage dialog
#
# PVE 9.3 builds the add/edit dialog for a third-party type from plugindata()
# and the property schemas. A name in 'advanced-properties' that the type does
# not offer would be a field that silently never appears, and a property
# without a title is labelled with its raw name. Older PVE ignores all of it,
# which is why this is checked here rather than seen in a browser.
# ---------------------------------------------------------------------------

{
    my $common = PVE::Storage::Custom::HPE::Common::Schema->common_properties();
    for my $plugin (@PLUGINS) {
        my $pd = $plugin->plugindata();
        my $options = $plugin->options();
        my %props = (%$common, %{ $plugin->family_properties() });

        my $name = $pd->{meta}{'display-name'};
        like($name // '', ($plugin->type() eq 'hpemsa' ? qr/^HPE MSA/ : qr/^HPE Alletra .*Nimble/),
            "$plugin names itself in the dialog")
            or diag("got: " . ($name // 'undef'));

        my @unknown = grep { !$options->{$_} }
                      sort keys %{ $pd->{'advanced-properties'} // {} };
        is_deeply(\@unknown, [],
            "$plugin lists only options it offers as advanced");

        ok(!$pd->{'advanced-properties'}{'hpe-portal'}
            && !$pd->{'advanced-properties'}{'hpe-password'}
            && !$pd->{'advanced-properties'}{'msa-pool'}
            && !$pd->{'advanced-properties'}{'nimble-pool'},
            "$plugin keeps the address, password and pool on the first page");

        ok(!exists $pd->{'hidden-properties'},
            "$plugin hides nothing: a hidden option cannot be set from the"
          . " dialog at all");

        my @untitled = grep { !defined $props{$_}{title} }
                       grep { $props{$_} } sort keys %$options;
        is_deeply(\@untitled, [], "$plugin gives every option of its own a title");
    }
}

# ---------------------------------------------------------------------------
# PVE 9.3's SAN code, read as it is installed: setting 'target' on one of
# these storages is what makes it refuse to wipe our LUNs or build a volume
# group on them. The device helpers are stubbed; the decision is PVE's own.
# ---------------------------------------------------------------------------
SKIP: {
    skip "this Proxmox VE has no PVE::Storage::SAN (before 9.3)", 6
        unless eval { require PVE::Storage::SAN; 1 };

    no warnings 'redefine', 'once';
    my $IQN = 'iqn.2007-11.com.nimblestorage:g-1234';
    local *PVE::Storage::LVMPlugin::lun_volume_groups = sub { [] };
    local *PVE::Storage::SAN::lun_partitions          = sub { [] };
    local *PVE::Storage::SAN::lun_paths               = sub { ['/dev/sdzz'] };
    local *PVE::ISCSI::Topology::device_map           = sub { { sdzz => { target => $IQN } } };

    my $lun = { devpath => '/dev/mapper/2deadbeef', wwid => '2deadbeef' };
    for my $type (qw(hpemsa hpenimble)) {
        my $plugin = PVE::Storage::Plugin->lookup($type);
        ok($plugin->options()->{target}, "$type lists 'target' in its options");

        my $cfg = { ids => { st1 => { type => $type, content => { images => 1 } } } };
        my $ok = eval { PVE::Storage::SAN::assert_lun_unreferenced($cfg, $lun); 1 };
        my $err = $@;
        ok($ok || $err !~ /st1/, "$type without 'target': PVE does not recognise the LUN as ours")
            or diag($err);

        $cfg->{ids}{st1}{target} = $IQN;
        ok(!eval { PVE::Storage::SAN::assert_lun_unreferenced($cfg, $lun); 1 }
                && $@ =~ /storage 'st1' serves images from this target/,
            "$type with 'target': PVE refuses the LUN, naming the storage") or diag($@);
    }
}

done_testing();

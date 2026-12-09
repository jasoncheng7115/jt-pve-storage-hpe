# HPE storage plugins for Proxmox VE - shared storage.cfg schema
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Common layer ported from jt-pve-storage-dellemc; keep it close to the
# original so fixes can be carried between the two (ADR-001).
# Licensed under the MIT License

package PVE::Storage::Custom::HPE::Common::Schema;

use strict;
use warnings;

# The hpe-* options, and the rule that decides which plugin declares them.
#
# PVE merges every registered plugin's properties() into ONE schema and dies
# with "duplicate property" if two plugins declare the same name — see
# PVE::SectionConfig::init. That failure is not scoped to the offending
# plugin: it happens while PVE builds the storage schema, so every storage on
# the node stops working.
#
# So exactly one registered class may declare the shared options. Whichever
# family PVE asks first takes the job; the rest declare only their own. Two
# families exist: hpemsa (HPE MSA) and hpenimble (HPE Nimble / Alletra
# 5000/6000). PVE asks them in its own order, and the descriptions below are
# therefore shown for BOTH types whichever declared them: each one has to be
# true of both families (spec 13.10.2).
#
# The names must never collide with jt-pve-storage-dellemc's, which is likely
# installed on the same node: its options are dell-* and pvault-*, these are
# hpe-*, msa-* and nimble-* (ADR-002).

my $OWNER;

sub common_properties {
    return {
        'hpe-portal' => {
            title => "Management Address",
            description => "Management address(es) of the array,"
                . " comma-separated. An HPE MSA has no floating management"
                . " address - each controller has its own - so list both"
                . " controllers, and management survives a controller"
                . " failover. An HPE Nimble / Alletra 5000/6000 group has one"
                . " floating group management address: give that one. The"
                . " data path needs nothing here: dm-multipath handles it on"
                . " its own.",
            type => 'string',
        },
        'hpe-username' => {
            title => "Username",
            description => "Username for the array's management API.",
            type => 'string',
        },
        'hpe-password' => {
            title => "Password",
            description => "Password for the array's management API.",
            type => 'string',
        },
        'hpe-ssl-verify' => {
            title => "Verify SSL Certificate",
            description => "Verify the array's SSL certificate.",
            type => 'boolean',
            default => 0,
        },
        'hpe-protocol' => {
            title => "Protocol",
            description => "Data path: 'iscsi' or 'fc'. SAS is not"
                . " implemented. On an HPE Nimble / Alletra 5000/6000, iSCSI"
                . " needs the group-scoped target (GST) enabled on the group.",
            type => 'string',
            enum => ['iscsi', 'fc'],
            default => 'iscsi',
        },
        'hpe-name-prefix' => {
            title => "Name Prefix",
            description => "Leading component of every volume name this"
                . " storage creates on the array, so 'pve-<storage>-<vmid>-...'"
                . " becomes '<prefix>-<storage>-<vmid>-...'. Defaults to"
                . " 'pve' and normally needs no thought. It exists for two"
                . " Proxmox CLUSTERS attached to one array: the namespace is"
                . " otherwise the storage id, so two clusters that both call"
                . " a storage 'san1' share every volume name. Set at 'pvesm"
                . " add' time only - changing it later would make this plugin"
                . " stop recognising the volumes it has already created, so an"
                . " update that changes it is refused.",
            type => 'string',
            pattern => '[a-z][a-z0-9]{1,15}',
            default => 'pve',
            optional => 1,
        },
        'hpe-host-mode' => {
            title => "Host Mode",
            description => "How this node is registered on the array: as a"
                . " host object on an HPE MSA, as an initiator group on an HPE"
                . " Nimble / Alletra 5000/6000. 'per-node' registers one per"
                . " PVE node, which is what lets the array report per-node"
                . " connectivity. 'shared' registers a SINGLE one for the whole"
                . " cluster, with every node's initiators in it. On an MSA it"
                . " is not an array host group, and a host that is already a"
                . " member of a host group is left there and mapped through"
                . " that group, because a host in a group cannot be mapped any"
                . " other way. On a Nimble, an initiator group this plugin did"
                . " not create is never changed.",
            type => 'string',
            enum => ['per-node', 'shared'],
            default => 'per-node',
        },
        'hpe-cluster-name' => {
            title => "Cluster Name",
            description => "Cluster name used when naming host objects or"
                . " initiator groups on the array. Distinguishes several PVE"
                . " clusters sharing one array.",
            type => 'string',
            default => 'pve',
            optional => 1,
        },
        'hpe-device-timeout' => {
            title => "Device Timeout (s)",
            description => "Seconds to wait for a volume's device to appear"
                . " after it has been mapped.",
            type => 'integer',
            minimum => 10,
            maximum => 300,
            default => 60,
        },
        'hpe-portal-probe-timeout' => {
            title => "Portal Probe Timeout (s)",
            description => "Seconds for the TCP pre-check that skips iSCSI"
                . " portals this node cannot reach, before iscsiadm discovery"
                . " and login are attempted. Arrays routinely publish more"
                . " portal addresses than a given node is cabled for, and each"
                . " unreachable one otherwise costs 30s discovery plus 60s"
                . " login. Set to 0 to disable the pre-check.",
            type => 'integer',
            minimum => 0,
            maximum => 30,
            default => 2,
        },
        'hpe-status-timeout' => {
            title => "Status Timeout (s)",
            description => "API timeout in seconds on the pvestatd health path"
                . " (activate_storage and the foreground of status). That path"
                . " is polled roughly every 10 seconds and PVE processes"
                . " storages sequentially, so a slow array would otherwise back"
                . " up the whole cycle and starve sibling storages on the node"
                . " into 'inactive'. The health client makes a single attempt:"
                . " the next poll is the retry.",
            type => 'integer',
            minimum => 2,
            maximum => 60,
            default => 5,
        },
        'hpe-activate-deadline' => {
            title => "Activation Deadline (s)",
            description => "Cumulative wall-clock budget in seconds for the"
                . " iSCSI portal discovery and login loop in activate_storage."
                . " Once the budget is spent AND at least one portal is logged"
                . " in, the rest are deferred to a later activation. Never"
                . " enforced while zero paths are up. Set to 0 to disable.",
            type => 'integer',
            minimum => 0,
            maximum => 300,
            default => 30,
        },
        'hpe-rollback-any-snapshot' => {
            title => "Rollback to Any Snapshot",
            description => "Allow rolling back to a snapshot that is not the"
                . " most recent one. Off by default: HPE does not document"
                . " what a restore does to the snapshots taken after the one"
                . " being restored, and on an array that discards them PVE"
                . " would go on listing restore points that no longer exist."
                . " Turn this on only if you have verified the behaviour on"
                . " your own array and model.",
            type => 'boolean',
            default => 0,
            optional => 1,
        },
        'hpe-rescan-interval' => {
            title => "Rescan Interval (s)",
            description => "Minimum seconds between the periodic SAN rescans"
                . " activate_storage performs. PVE calls activate_storage on"
                . " every pvestatd poll, so running a host-wide multipath"
                . " reconfigure and udev trigger unconditionally means doing it"
                . " six times a minute on every node, which keeps device-mapper"
                . " in flux while other operations are trying to discover"
                . " devices. A rescan always happens immediately when this node"
                . " logs in to a new portal. Set to 0 to rescan on every"
                . " activation.",
            type => 'integer',
            minimum => 0,
            maximum => 3600,
            default => 300,
            optional => 1,
        },
    };
}

sub common_options {
    return {
        'hpe-portal'                => { fixed => 1 },
        'hpe-username'              => {},
        # Optional in the OPTION list because it is a sensitive property: PVE
        # strips it out of the parameters before validating them against this
        # schema, so a required entry here fails every 'pvesm add' with
        # "missing value for required option". PBS declares its password the
        # same way, for the same reason. The password is not optional in
        # practice - _api dies without one - it is simply never in the config.
        'hpe-password'              => { optional => 1 },
        'hpe-ssl-verify'            => { optional => 1 },
        'hpe-protocol'              => { optional => 1 },
        'hpe-name-prefix'           => { optional => 1 },
        'hpe-host-mode'             => { optional => 1 },
        'hpe-cluster-name'          => { optional => 1 },
        'hpe-device-timeout'        => { optional => 1 },
        'hpe-portal-probe-timeout'  => { optional => 1 },
        'hpe-status-timeout'        => { optional => 1 },
        'hpe-activate-deadline'     => { optional => 1 },
        'hpe-rollback-any-snapshot' => { optional => 1 },
        'hpe-rescan-interval'       => { optional => 1 },
        # ISCSIPlugin's property, listed here and never declared: a second
        # declaration makes SectionConfig::init die and takes every storage
        # on the node down. The array's iSCSI target name; PVE 9.3's SAN code
        # recognises this storage's LUNs by it. See BlockBase
        # _check_san_target.
        target  => { optional => 1 },
        nodes   => { optional => 1 },
        disable => { optional => 1 },
        content => { optional => 1 },
        shared  => { optional => 1 },
    };
}

# The shared options PVE 9.3's generated add/edit dialog puts under
# "Advanced" rather than on the first page. Tuning knobs with defaults that
# fit, and the two names that must not change after 'pvesm add'. Nothing is
# HIDDEN: a hidden option cannot be set from the dialog at all, and every one
# of these is something an operator may need. Older PVE ignores the key.
sub advanced_properties {
    return {
        map { $_ => 1 } qw(
            hpe-name-prefix hpe-cluster-name
            hpe-device-timeout hpe-portal-probe-timeout hpe-status-timeout
            hpe-activate-deadline hpe-rescan-interval
            hpe-rollback-any-snapshot target
        )
    };
}

# The plugindata() keys PVE 9.3 reads to build a third-party plugin's dialog:
# the advanced section and the type's display name. A family adds its own
# advanced options. Ignored by PVE before 9.3, which has no such dialog.
sub ui_plugindata {
    my ($class, $display_name, @family_advanced) = @_;
    return (
        'advanced-properties' => {
            %{ $class->advanced_properties() },
            map { $_ => 1 } @family_advanced,
        },
        meta => { 'display-name' => $display_name },
    );
}

# What a family plugin's properties() should return: its own, plus the shared
# ones if it is the family that got asked first.
sub properties {
    my ($class, $family_class, $family_properties) = @_;

    my $props = { %{ $family_properties // {} } };

    $OWNER = $family_class unless defined $OWNER;
    if ($OWNER eq $family_class) {
        my $common = $class->common_properties();
        $props->{$_} //= $common->{$_} for keys %$common;
    }

    return $props;
}

# Options are safe to repeat: PVE looks each one up in the merged property
# list and only complains when nothing declared it.
sub options {
    my ($class, $family_options) = @_;

    return {
        %{ $class->common_options() },
        %{ $family_options // {} },
    };
}

# Which class declared the shared options. Tests use this; nothing else
# should need it.
sub owner { return $OWNER }

# Test seam only.
sub _reset_owner { $OWNER = undef; return }

1;

__END__

=head1 NAME

PVE::Storage::Custom::HPE::Common::Schema - the shared storage.cfg
options and the rule for declaring them once

=head1 DESCRIPTION

PVE merges every plugin's C<properties()> into one schema and dies on a
duplicate name, which takes down every storage on the node rather than just
the offending plugin. The shared C<hpe-*> options are therefore declared by
whichever family class PVE asks first.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut

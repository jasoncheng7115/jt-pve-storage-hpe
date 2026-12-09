# HPE Nimble / Alletra 5000-6000 storage plugin for Proxmox VE
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Licensed under the MIT License

package PVE::Storage::Custom::HPENimblePlugin;

use strict;
use warnings;

use base qw(PVE::Storage::Custom::HPE::Common::BlockBase);

use PVE::Storage::Custom::HPE::Nimble::API;
use PVE::Storage::Custom::HPE::Nimble::Naming;
use PVE::Storage::Custom::HPE::Common::FC qw(get_fc_wwpns_raw);
use PVE::Storage::Custom::HPE::Common::ISCSI qw(get_initiator_name);
use PVE::Storage::Custom::HPE::Common::Multipath qw(
    cleanup_lun_devices
    get_multipath_device
    get_multipath_slaves
    remove_scsi_device
    is_block_device
    is_device_in_use
);

our $VERSION = '0.9.1~beta1';

# HPE Nimble Storage and HPE Alletra 5000/6000 (NimbleOS), over NimbleOS REST
# on port 5392. The host-side work is BlockBase's, exactly as for the MSA;
# this module translates PVE's names into the array's objects and adds what
# NimbleOS requires around them. Development specification chapter 13 is the
# source of every array fact used here; NOTHING here has run against an array
# (13.9 lists what only an array can answer).
#
# What shapes the code below, and differs from the MSA:
#
#   1. A volume must be OFFLINE to be deleted or restored, and taking it
#      offline is refused while initiators are connected - unless 'force',
#      which this plugin never sends (13.5, 13.7). So deleting and rolling
#      back are sequences: unmap everywhere, wait for the array's own
#      connection count (num_connections) to read 0, offline, act, and on a
#      refusal put the volume back online and say what state it is in. A
#      connection count the array does not report is "cannot tell", which
#      refuses (rule 20a).
#   2. A clone is a new volume from a SNAPSHOT that keeps depending on it,
#      and it INHERITS its parent's access control records unless told not
#      to (13.3). A linked clone or a temporary snapshot-access clone would
#      otherwise be mapped to every host the template is mapped to, the
#      moment it exists. Every clone is read back and stripped of mappings.
#   3. iSCSI through the Group Scoped Target only (13.6.3). activate_storage
#      refuses a group without it - enabling it is a group-wide decision that
#      belongs to the array's operator, and this plugin never changes it -
#      and a volume exported under a volume-scoped target is never mapped.
#   4. Names carry their volume and are exact (Nimble::Naming), so a
#      snapshot's volume is read from its name AND proved by the array's
#      vol_id, through the volume's own snapshot listing.

push @PVE::Storage::Plugin::SHARED_STORAGE, 'hpenimble';

sub type { 'hpenimble' }

sub naming { 'PVE::Storage::Custom::HPE::Nimble::Naming' }

# The drop-in's device section (spec 13.6.2). multipath-tools' built-in entry
# for these arrays queues forever (no_path_retry queue) and HPE's own
# recommendation adds dev_loss_tmo infinity: both are what rule 4 forbids
# this plugin to write. HPE's own number for no_path_retry (30 x the default
# 5s polling interval, 150s) and a dev_loss_tmo above it. hardware_handler
# is left to the kernel (multipath-tools: handled automatically since 4.3).
# NOT VERIFIED: the strings an array sends (13.9 question 11).
sub multipath_vendor  { '^Nimble' }
sub multipath_product { '^Server' }
# The device gate's (vendor, product) pair: Common::Multipath's %FAMILY.
sub multipath_family  { 'nimble' }

sub multipath_defaults {
    return {
        path_grouping_policy => 'group_by_prio',
        prio                 => 'alua',
        failback             => 'immediate',
        path_selector        => 'service-time 0',
        path_checker         => 'tur',
        fast_io_fail_tmo     => 5,
        # Never 'queue' (rule 4): with every path down, queued I/O that can
        # never complete puts processes into uninterruptible sleep.
        no_path_retry        => 30,
        # Never 'infinity' (rule 4).
        dev_loss_tmo         => 180,
    };
}

sub multipath_config_version { 1 }

# Not offered (lesson 82: no option without code behind it). The MSA's reason
# does not apply here; the feature is simply not ported for this family.
sub supports_config_backup { return 0 }

# The pool is required, so capacity is always the pool's.
sub capacity_scope { return 'pool' }

sub identity_suffix {
    my ($class, $scfg) = @_;
    return $scfg->{'nimble-pool'} // '';
}

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

sub display_name { "HPE Alletra 5000/6000 (Nimble)" }

sub advanced_family_properties {
    return ('nimble-folder', 'nimble-perfpolicy', 'nimble-subnet');
}

sub family_properties {
    return {
        'nimble-pool' => {
            title => "Pool",
            description => "Pool that new volumes are created in. Required,"
                . " although every group has one called 'default': a storage"
                . " that silently used 'default' would report and fill a pool"
                . " nobody chose. Capacity is the pool's.",
            type => 'string',
            pattern => '[A-Za-z0-9][A-Za-z0-9.:-]*',
            maxLength => 64,
        },
        'nimble-folder' => {
            title => "Folder",
            description => "Create every volume of this storage in this folder."
                . " The folder must already exist in the storage's pool; it is"
                . " never created or changed here.",
            type => 'string',
            pattern => '[A-Za-z0-9][A-Za-z0-9.:-]*',
            maxLength => 64,
            optional => 1,
        },
        'nimble-perfpolicy' => {
            title => "Performance Policy",
            description => "Performance policy given to new volumes, by name."
                . " Unset, nothing is sent and the array applies its own"
                . " default. It sets the volume's block size, which cannot be"
                . " changed afterwards.",
            type => 'string',
            pattern => '[A-Za-z0-9][A-Za-z0-9 ._:+()/-]*',
            maxLength => 64,
            optional => 1,
        },
        'nimble-subnet' => {
            title => "iSCSI Subnet",
            description => "Log in only to the data addresses of the subnet"
                . " with this label. Unset, every data address of every subnet"
                . " the array reports as carrying iSCSI is used. Ignored for"
                . " 'hpe-protocol fc'.",
            type => 'string',
            pattern => '[A-Za-z0-9][A-Za-z0-9 ._:-]*',
            maxLength => 64,
            optional => 1,
        },
    };
}

sub family_options {
    return {
        # Fixed: the pool and the folder are where this storage's volumes
        # ARE. Moving either would make every existing volume belong
        # somewhere the storage no longer describes.
        'nimble-pool'       => { fixed => 1 },
        'nimble-folder'     => { optional => 1, fixed => 1 },
        'nimble-perfpolicy' => { optional => 1 },
        'nimble-subnet'     => { optional => 1 },
    };
}

# ---------------------------------------------------------------------------
# API client
# ---------------------------------------------------------------------------

my %API_CACHE;
my $BOOT_PID = $$;
use constant API_CACHE_TTL => 300;

# How long to wait for an object the array has accepted but does not yet
# report (rule 23).
use constant AWAIT_OBJECT_TIMEOUT => 30;

# How long to wait for the array's connection count to reach 0 after this
# plugin removed every mapping, before a delete or a restore. cinder sleeps a
# fixed 5s after an unmap (nimble.py:1271); how long the array really takes
# under a Group Scoped Target is spec 13.9 question 2.
use constant CONNECTION_WAIT => 30;
sub _connection_wait { return CONNECTION_WAIT }

# Group settings read by activate_storage, kept for the steps that follow it
# in the same process. Never consulted for a decision older than this.
use constant GROUP_TTL => 60;
my %GROUP_SEEN;

# Pool, folder and performance-policy ids, on the create path only.
use constant ID_CACHE_TTL => 300;
my %ID_CACHE;

# Volumes this plugin created, could not finish and could not remove again.
# BlockBase's retry loops read "the name exists now" as "another worker took
# it" and move on to the next id; for these that is not true, and retrying
# would make another one (see _name_taken_after_refusal).
my %LEFT_BEHIND;

sub _storeid_of {
    my ($class, %opts) = @_;
    return $opts{storeid}
        // $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID // '';
}

sub _api {
    my ($class, $scfg, %opts) = @_;

    my $health = $opts{status} ? 1 : 0;

    # BlockBase passes no storeid to most _array_* methods; see the MSA
    # plugin's _api for why the fallback matters (dellemc 0.7.86).
    $opts{storeid} //= $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID;

    # Cache only in the process that loaded this module: a PVE worker ends
    # with POSIX::_exit, so a cached client in a forked child is a session
    # the array never gets back.
    my $forked = ($$ != $BOOT_PID) ? 1 : 0;
    my $worker = $forked || (eval { PVE::RESTEnvironment->is_worker() } ? 1 : 0);

    # The storeid and the credential are part of the key (dellemc 0.7.86).
    my $key = join("\0",
        $opts{storeid} // '',
        $scfg->{'hpe-portal'}   // '',
        $scfg->{'hpe-username'} // '',
        $scfg->{'hpe-ssl-verify'} // 0,
        $health,
        $health ? $class->_status_timeout($scfg) : '',
    );

    if (!$worker && (my $cached = $API_CACHE{$key})) {
        if ((time() - $cached->{created}) < API_CACHE_TTL && $cached->{pid} == $$) {
            return $cached->{api};
        }
    }

    my %args = (
        portal     => $scfg->{'hpe-portal'},
        username   => $scfg->{'hpe-username'},
        password   => $class->_password($scfg, $opts{storeid}),
        ssl_verify => $scfg->{'hpe-ssl-verify'} // 0,
        type       => $class->type(),
        storeid    => $opts{storeid},
    );

    if ($health) {
        $args{timeout} = $class->_status_timeout($scfg);
        $args{retries} = 1;
    }

    my $api = PVE::Storage::Custom::HPE::Nimble::API->new(%args);

    $API_CACHE{$key} = { api => $api, created => time(), pid => $$ }
        unless $worker;

    return $api;
}

# ---------------------------------------------------------------------------
# Rows in the shape BlockBase expects
# ---------------------------------------------------------------------------

sub _epoch {
    my ($value) = @_;
    return 0 unless defined $value && !ref($value) && $value =~ /\A\d{1,12}\z/;
    return 0 + $value;
}

sub _volume_row {
    my ($class, $api, $row) = @_;

    return undef unless ref($row) eq 'HASH';
    my $name = $row->{name};
    return undef unless defined $name && !ref($name) && length $name;

    my $str = sub { (defined $_[0] && !ref($_[0]) && length $_[0]) ? $_[0] : undef };

    return {
        name  => $name,
        size  => $api->volume_size($row),
        used  => $api->volume_used($row),
        wwid  => $api->volume_wwid($row),
        ctime => _epoch($row->{creation_time}),
        # What a clone was made from, for _array_clone_parents.
        base_snap_name  => $str->($row->{base_snap_name}),
        parent_vol_name => $str->($row->{parent_vol_name}),
    };
}

# A snapshot row, with 'parent': the volume it was LISTED under. The listing
# is always filtered by that volume's id and every row checked against it
# (Nimble::API::snapshot_list, rule 38), so the parent is the array's answer,
# not the name's. A row that names another volume is dropped.
sub _snapshot_row {
    my ($class, $row, $volume) = @_;

    return undef unless ref($row) eq 'HASH';
    my $name = $row->{name};
    return undef unless defined $name && !ref($name) && length $name;

    my $vol_name = $row->{vol_name};
    return undef if defined $vol_name && !ref($vol_name) && length($vol_name)
                 && $vol_name ne $volume;

    return {
        name   => $name,
        parent => $volume,
        ctime  => _epoch($row->{creation_time}),
    };
}

# BlockBase's purge and listing read a snapshot through this. The name says
# which volume it belongs to (Nimble::Naming) and the listing says which one
# it was found under; both must agree, or it is not one of this plugin's
# snapshots of that volume.
sub _decode_snapshot_row {
    my ($class, $row) = @_;

    return undef unless ref($row) eq 'HASH';
    my $decoded = $class->naming->decode_snapshot_name($row->{name}) or return undef;

    return undef unless defined $row->{parent} && $row->{parent} eq $decoded->{volume};

    return $decoded;
}

sub _is_own_snapshot_of {
    my ($class, $snapshot, $volume) = @_;

    my $decoded = $class->naming->decode_snapshot_name($snapshot) or return 0;
    return $decoded->{volume} eq $volume ? 1 : 0;
}

# ---------------------------------------------------------------------------
# Group settings and activation
# ---------------------------------------------------------------------------

# The activation health check: one GET of the group, on the short-timeout
# client (rule 20). The settings it carries are kept for the checks that
# follow in the same activation, so the group is read once per poll.
sub _array_ping {
    my ($class, $scfg, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $group = $api->system_get(%opts);
    my $settings = $api->group_settings(%opts, group => $group);

    my $storeid = $class->_storeid_of(%opts);
    $GROUP_SEEN{$storeid} = { at => time(), settings => $settings };

    # Logged, never branched on (spec 13.8): what a first tester's report
    # needs to say which NimbleOS answered.
    $class->_warn_once($storeid, 'nimbleos-version',
        "Storage '$storeid': NimbleOS " . ($settings->{version} // 'version not reported')
      . " on group '" . ($settings->{name} // '?') . "'. This plugin has not been"
      . " verified against any NimbleOS release.") if length $storeid;

    return 1;
}

sub _group_settings {
    my ($class, $scfg, $storeid) = @_;

    my $seen = $GROUP_SEEN{$storeid // ''};
    return $seen->{settings}
        if $seen && $seen->{at} <= time() && (time() - $seen->{at}) < GROUP_TTL;

    my $api = $class->_api($scfg, status => 1, storeid => $storeid);
    my $settings = $api->group_settings(status => 1);
    $GROUP_SEEN{$storeid // ''} = { at => time(), settings => $settings };

    return $settings;
}

# What this plugin needs of the GROUP, checked before activation changes
# anything on the node (no iSCSI login, no drop-in, no initiator group).
# Every refusal names the setting and leaves it to the operator: these are
# group-wide settings, and changing one affects every host of the group
# (spec 13.6.3, 13.7).
sub _check_group {
    my ($class, $storeid, $scfg) = @_;

    my $s = eval { $class->_group_settings($scfg, $storeid) };
    if (my $err = $@) {
        chomp $err;
        die "Storage '$storeid': could not read the group's settings, which"
          . " this plugin checks before it uses the array: $err\n";
    }

    die "Storage '$storeid': the group has unique_name_enabled set, which"
      . " transforms the names of new volumes. This plugin finds every volume"
      . " by the name it chose, and what the group turns names into is not"
      . " documented, so it does not use such a group. The setting is"
      . " group-wide and is the array operator's decision.\n"
        if $s->{unique_name_enabled};

    if ($class->_is_fc($scfg)) {
        die "Storage '$storeid': the group reports Fibre Channel as disabled"
          . " (fc_enabled), and this storage is configured for 'hpe-protocol"
          . " fc'.\n" if defined $s->{fc_enabled} && !$s->{fc_enabled};
        return 1;
    }

    die "Storage '$storeid': the group reports iSCSI as disabled"
      . " (iscsi_enabled), and this storage is configured for 'hpe-protocol"
      . " iscsi'.\n" if defined $s->{iscsi_enabled} && !$s->{iscsi_enabled};

    die "Storage '$storeid': the group does not have the group-scoped iSCSI"
      . " target enabled (group_target_enabled is "
      . (defined $s->{group_target_enabled} ? 'false' : 'not reported') . ")."
      . " This plugin supports iSCSI through the Group Scoped Target only."
      . " Enabling it is a group-wide setting that also changes how new"
      . " volumes of every other host are exported, so this plugin never"
      . " changes it: that is the array operator's decision. Use 'hpe-protocol"
      . " fc' if the group has Fibre Channel.\n"
        unless $s->{group_target_enabled};

    die "Storage '$storeid': the group reports the group-scoped iSCSI target as"
      . " enabled but gives no group_target_name, so there is no target to log"
      . " in to.\n" unless defined $s->{group_target_name};

    return 1;
}

# The group is checked first, then BlockBase does what it does for every
# family. BlockBase's activate_storage dies with whatever these die with.
sub _activate_iscsi {
    my ($class, $storeid, $scfg) = @_;
    $class->_check_group($storeid, $scfg);
    return $class->SUPER::_activate_iscsi($storeid, $scfg);
}

sub _activate_fc {
    my ($class, $storeid, $scfg) = @_;
    $class->_check_group($storeid, $scfg);
    return $class->SUPER::_activate_fc($storeid, $scfg);
}

# ---------------------------------------------------------------------------
# Capacity
# ---------------------------------------------------------------------------

# status(): ONE request, the pool's row (rule 18), on the health client.
# Never a per-volume call, and never volume_get_by_name, which reads every
# volume of the group on a miss.
sub _array_get_capacity {
    my ($class, $scfg, %opts) = @_;

    return $class->_api($scfg, %opts)->get_managed_capacity(
        pool => $scfg->{'nimble-pool'}, %opts);
}

# ---------------------------------------------------------------------------
# Volumes
# ---------------------------------------------------------------------------

sub _array_get_volume {
    my ($class, $scfg, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->volume_get_by_name($name, %opts) or return undef;

    return $class->_volume_row($api, $row);
}

# Every volume of the group whose name carries this storage's prefix. Names
# are unique in the group, so one an operator moved to another pool is still
# this storage's (Nimble::API::volume_list).
sub _array_list_volumes {
    my ($class, $scfg, $storeid, $prefix, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $rows = $api->volume_list($prefix, %opts) // [];

    my @out;
    for my $row (@$rows) {
        my $volume = $class->_volume_row($api, $row) or next;
        next if defined $prefix && length $prefix && index($volume->{name}, $prefix) != 0;
        push @out, $volume;
    }

    return \@out;
}

# A linked clone is reported to PVE as 'base-X-disk-N/vm-Y-disk-M', the
# volid PVE keeps in the configuration. Read from the volume rows the listing
# already returned (rule 18): a clone's row names the snapshot it was made
# from (base_snap_name) and its parent (parent_vol_name). Only a clone of this
# storage's TEMPLATE MARKER is a linked clone; a clone of an ordinary
# snapshot is a volume in its own right and keeps its plain name.
sub _array_clone_parents {
    my ($class, $scfg, $storeid, $volumes) = @_;

    my %out;
    my $naming = $class->naming;
    for my $vol (@{ $volumes // [] }) {
        next unless ref($vol) eq 'HASH';
        my $base = $vol->{base_snap_name} // next;
        my $decoded = $naming->decode_snapshot_name($base) or next;
        next unless $decoded->{is_base};
        # Both fields, when both are there, must name the same parent.
        my $parent = $vol->{parent_vol_name};
        next if defined $parent && $parent ne $decoded->{volume};
        next unless $naming->is_pve_managed_volume($decoded->{volume}, $storeid);
        $out{ $vol->{name} } = $decoded->{volume};
    }

    return \%out;
}

sub _pool_id {
    my ($class, $scfg, $api, %opts) = @_;

    my $pool = $scfg->{'nimble-pool'};
    die "Storage '" . $class->_storeid_of(%opts) . "' has no 'nimble-pool'.\n"
        unless defined $pool && length $pool;

    return $class->_cached_id($scfg, 'pool', $pool, sub {
        my $row = $api->pool_get_by_name($pool, %opts)
            or die "Pool '$pool' (nimble-pool) does not exist on the array.\n";
        return $row->{id};
    }, %opts);
}

sub _cached_id {
    my ($class, $scfg, $kind, $name, $lookup, %opts) = @_;

    my $key = join("\0", $class->_storeid_of(%opts), $scfg->{'hpe-portal'} // '',
                   $kind, $name, $scfg->{'nimble-pool'} // '');
    my $hit = $ID_CACHE{$key};
    return $hit->{id} if $hit && $hit->{at} <= time() && (time() - $hit->{at}) < ID_CACHE_TTL;

    my $id = $lookup->();
    die "The array's row for $kind '$name' carries no usable id.\n"
        unless defined $id && !ref($id) && $id =~ /\A[0-9A-Za-z]{1,64}\z/;

    $ID_CACHE{$key} = { id => $id, at => time() };

    return $id;
}

sub _description {
    my ($class, %opts) = @_;
    return "Proxmox VE storage " . $class->_storeid_of(%opts);
}

sub _array_create_volume {
    my ($class, $scfg, $storeid, $name, $size, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    my %args = (
        pool_id     => $class->_pool_id($scfg, $api, %opts),
        description => $class->_description(%opts, storeid => $storeid),
    );

    # Only this volume's export, never the group default (13.6.3).
    $args{iscsi_target_scope} = 'group' unless $class->_is_fc($scfg);

    if (defined(my $folder = $scfg->{'nimble-folder'})) {
        $args{folder_id} = $class->_cached_id($scfg, 'folder', $folder, sub {
            my $row = $api->folder_get($folder, $args{pool_id}, %opts)
                or die "Folder '$folder' (nimble-folder) does not exist in pool '"
                     . $scfg->{'nimble-pool'} . "' on the array.\n";
            return $row->{id};
        }, %opts, storeid => $storeid) if length $folder;
    }

    if (defined(my $policy = $scfg->{'nimble-perfpolicy'})) {
        $args{perfpolicy_id} = $class->_cached_id($scfg, 'perfpolicy', $policy, sub {
            my $row = $api->perfpolicy_get_by_name($policy, %opts)
                or die "Performance policy '$policy' (nimble-perfpolicy) does not"
                     . " exist on the array.\n";
            return $row->{id};
        }, %opts, storeid => $storeid) if length $policy;
    }

    $api->volume_create($name, $size, %args, %opts);

    # Every caller maps or queries the volume straight after this returns.
    $class->_await_volume($scfg, $name, %opts);

    return $name;
}

sub _await_volume {
    my ($class, $scfg, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $deadline = time() + AWAIT_OBJECT_TIMEOUT;

    while (1) {
        return 1 if eval { $api->volume_get_by_name($name, %opts) };
        last if time() >= $deadline;
        sleep(1);
    }

    die "The array accepted the request but '$name' was still not listed after "
      . AWAIT_OBJECT_TIMEOUT . "s. Check on the array whether it exists before"
      . " retrying.\n";
}

# A name the array refused, or one that exists now: BlockBase moves on to the
# next disk id when the name is TAKEN. A volume this plugin created itself,
# could not finish and could not remove again is not taken by anyone else -
# moving on would create another one, and the message about the first would
# be lost.
sub _name_taken_after_refusal {
    my ($class, $scfg, $name, $error) = @_;

    return 0 if delete $LEFT_BEHIND{$name // ''};

    return $class->SUPER::_name_taken_after_refusal($scfg, $name, $error);
}

# Wait until the ARRAY counts no connection to the volume. Dies when it
# cannot tell (num_connections not reported: rule 20a) or when connections
# remain at the deadline. $row, when given, is a fresh row to start from.
sub _await_no_connections {
    my ($class, $api, $name, $what, %opts) = @_;

    my $row = delete $opts{row};
    my $timeout = $class->_connection_wait;
    my $deadline = time() + $timeout;
    my $count;

    while (1) {
        $row //= $api->volume_get_by_name($name, %opts);
        die "Cannot $what: volume '$name' is no longer listed by the array.\n"
            unless $row;

        $count = $api->volume_num_connections($row);
        die "Cannot $what: the array does not report how many initiators are"
          . " connected to volume '$name' (num_connections), so whether a host"
          . " is still using it cannot be established. Refusing rather than"
          . " assuming none.\n" unless defined $count;

        return 1 if $count == 0;
        last if time() >= $deadline;

        sleep(1);
        $row = undef;
    }

    die "Cannot $what: the array still counts $count connection(s) to volume"
      . " '$name' ${timeout}s after every mapping this plugin knows of was"
      . " removed. A host the array still counts as connected may be using it;"
      . " this plugin never forces a volume offline. Check the volume's"
      . " connections on the array.\n";
}

# Delete one volume (spec 13.7). BlockBase's free_image has already unmapped
# it from every host, cleaned up this node's devices and purged this
# plugin's own snapshots (rule 12). What NimbleOS adds is done here, in this
# order:
#
#   1. it must have no access control record left - a volume deleted while
#      still mapped is a dead device on every host it was mapped to (rule 13);
#   2. no snapshot this plugin did not make: the MSA refuses the delete of a
#      volume with child snapshots, and NimbleOS documents only that they
#      must be offline, which reads as "deleted with it" (13.9 question 5).
#      An operator's snapshot is not this plugin's to delete;
#   3. the array's own connection count must read 0 (rule 20a);
#   4. offline, WITHOUT force;
#   5. delete. If the array refuses, the volume is set back online and the
#      message says so - or says that it could not be, and is offline.
#
# Absent is a completed delete; "could not ask" dies (rule 21a).
sub _array_delete_volume {
    my ($class, $scfg, $storeid, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    my $row = $api->volume_get_by_name($name, %opts);
    return 1 unless $row;

    my $what = "delete volume '$name'";

    my $maps = $api->volume_mappings($name, %opts, volume_row => $row);
    if (@$maps) {
        my @to = map { $_->{everyone} ? 'every initiator (a record with no'
                                        . ' initiator group)'
                                      : ($_->{host} // '?') } @$maps;
        die "Cannot $what: it is still mapped (" . join(', ', @to) . ")"
          . " after this plugin unmapped it from every host it knows of."
          . " Deleting a mapped volume leaves every host it was mapped to with"
          . " a device that answers nothing. Remove the access control records"
          . " on the array, or retry.\n";
    }

    my $snaps = $api->snapshot_list(%opts, volume_row => $row);
    my @foreign = sort grep { !$class->_is_own_snapshot_of($_, $name) }
                  map  { $_->{name} // '(unnamed)' }
                  grep { ref($_) eq 'HASH' } @$snaps;
    die "Cannot $what: it has snapshot(s) this plugin did not make: "
      . join(', ', @foreign) . ". NimbleOS would delete them with the volume,"
      . " and they are not this plugin's to delete. Delete or keep them on the"
      . " array first; if one was made by the array itself during a restore"
      . " or a resize, it is safe to delete there.\n" if @foreign;

    $class->_await_no_connections($api, $name, $what, %opts, row => $row);

    my $online = $api->volume_is_online($row);
    my $took_offline = 0;
    if (!defined $online || $online) {
        eval { $api->volume_set_online($name, 0, %opts) };
        if (my $err = $@) {
            chomp $err;
            die "Cannot $what: the array refused to take it offline, so it was"
              . " not deleted and is still online.\n  Array error: $err\n";
        }
        $took_offline = 1;
    }

    eval { $api->volume_delete($name, %opts) };
    my $err = $@;
    return 1 unless $err;
    chomp $err;

    my $state = "It was already offline before this attempt and is left so.";
    if ($took_offline) {
        if (eval { $api->volume_set_online($name, 1, %opts); 1 }) {
            $state = "It has been set back online and is otherwise unchanged.";
        } else {
            my $online_err = $@;
            chomp $online_err;
            $state = "It could NOT be set back online and is OFFLINE on the"
                   . " array: set it online there before using it"
                   . " ($online_err).";
        }
    }

    die "The array refused to delete volume '$name'. $state\n  Array error: $err\n";
}

sub _array_resize_volume {
    my ($class, $scfg, $storeid, $name, $size, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->volume_get_by_name($name, %opts)
        or die "Volume '$name' does not exist on the array\n";

    # Absolute, grow only (13.2.2): Nimble::API never sends a smaller size,
    # and never 'force'.
    return $api->volume_expand($name, $size,
        current_size => $api->volume_size($row), %opts);
}

# A snapshot's name carries its volume's (Nimble::Naming), so renaming a
# volume that has snapshots would leave them under names that decode to a
# volume that no longer exists: PVE would stop seeing them, and nothing
# would ever delete them. Refused instead.
sub _array_rename_volume {
    my ($class, $scfg, $storeid, $from, $to, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->volume_get_by_name($from, %opts)
        or die "Volume '$from' does not exist on the array\n";

    my $snaps = $api->snapshot_list(%opts, volume_row => $row);
    die "Cannot rename volume '$from': it has " . scalar(@$snaps) . " snapshot(s),"
      . " and on this array a snapshot's name is built from its volume's. Delete"
      . " the snapshots first.\n" if @$snaps;

    return $api->volume_rename($from, $to, %opts);
}

sub _array_get_wwid {
    my ($class, $scfg, $name, %opts) = @_;

    my $volume = $class->_array_get_volume($scfg, $name, %opts);

    return $volume ? $volume->{wwid} : undef;
}

# ---------------------------------------------------------------------------
# Snapshots
# ---------------------------------------------------------------------------

# Inside PVE's guest fs-freeze (lesson 81): nothing here reads the group.
# expiry_after 0 is always asked for. It means "never expires", which is what
# a PVE snapshot is whatever the group does; on a group that deletes
# unmanaged snapshots after a TTL it is what keeps the array from deleting
# PVE's (13.7). A firmware that refuses the field gets the snapshot without
# it, and the operator is told - in terms of what is known about this group.
sub _array_snapshot_create {
    my ($class, $scfg, $storeid, $volume, $snapshot, %opts) = @_;

    die "Internal error: '$snapshot' is not a snapshot name this plugin gives"
      . " volume '$volume'.\n" unless $class->_is_own_snapshot_of($snapshot, $volume);

    my $api = $class->_api($scfg, %opts);
    my $res = $api->snapshot_create($volume, $snapshot,
        never_expire => 1,
        description  => $class->_description(%opts, storeid => $storeid),
        %opts);

    if ($res && $res->{expiry_after_refused}) {
        my $seen = $GROUP_SEEN{$storeid // ''};
        my $autoclean = $seen ? $seen->{settings}{autoclean_unmanaged_snapshots_enabled} : undef;

        if (!defined $autoclean || $autoclean) {
            my $ttl = $seen ? $seen->{settings}{group_snapshot_ttl} : undef;
            $class->_warn_once($storeid, 'expiry-refused',
                "Storage '$storeid': the array refused 'expiry_after' when"
              . " snapshot '$snapshot' was created, so it was created without"
              . " it. "
              . (defined $autoclean
                    ? "This group deletes unmanaged snapshots after its"
                    . " snapshot TTL (autoclean_unmanaged_snapshots_enabled"
                    . (defined $ttl ? ", group_snapshot_ttl $ttl" : '') . "),"
                    . " and every PVE snapshot is unmanaged: the array WILL"
                    . " delete PVE's snapshots while PVE still lists them."
                    : "If this group has autoclean_unmanaged_snapshots_enabled"
                    . " on, the array will delete PVE's snapshots after its"
                    . " TTL while PVE still lists them.")
              . " Turn the setting off on the group, or do not rely on"
              . " snapshots of this storage.");
        }
    }

    return $snapshot;
}

sub _array_snapshot_get {
    my ($class, $scfg, $storeid, $snapshot, %opts) = @_;

    my $decoded = $class->naming->decode_snapshot_name($snapshot) or return undef;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->snapshot_get_by_name($decoded->{volume}, $snapshot, %opts)
        or return undef;

    return $class->_snapshot_row($row, $decoded->{volume});
}

# BlockBase's name gate has accepted this snapshot by its storage prefix.
# The volume part of the name must also be one of this storage's volumes,
# and the snapshot is found through THAT volume's listing, which is filtered
# and checked by its vol_id: only a snapshot the array says belongs to it is
# deleted.
sub _array_snapshot_delete {
    my ($class, $scfg, $storeid, $snapshot, %opts) = @_;

    my $decoded = $class->naming->decode_snapshot_name($snapshot);
    die "Refusing to delete snapshot '$snapshot': it is not a snapshot name"
      . " this plugin generates.\n" unless $decoded;
    die "Refusing to delete snapshot '$snapshot': its volume"
      . " '$decoded->{volume}' is not one of storage '$storeid'.\n"
        unless $class->naming->is_pve_managed_volume($decoded->{volume}, $storeid);

    return $class->_api($scfg, %opts)->snapshot_delete($decoded->{volume}, $snapshot, %opts);
}

# Snapshots of one volume, or of every volume of this storage whose name
# starts with $prefix. Errors propagate: a failed listing must not read as
# "no snapshots" to the purge before a delete (rule 21a). A volume that is
# not there has none.
#
# The snapshot listing has to name a volume (13.2.2), so the prefix form
# asks once per volume that can have snapshots. It is reached from
# list_images (the template markers), never from status() (rule 18).
sub _array_snapshot_list {
    my ($class, $scfg, $storeid, $volume, $prefix, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    my @volumes;
    if (defined $volume && length $volume) {
        my $row = $api->volume_get_by_name($volume, %opts) or return [];
        @volumes = ($row);
    } else {
        my %fixed = map { $_ => 1 } qw(disk cloudinit efidisk tpmstate efienroll fleece);
        for my $row (@{ $api->volume_list($prefix, %opts) // [] }) {
            next unless ref($row) eq 'HASH';
            my $decoded = $class->naming->decode_volume_name($row->{name}) or next;
            next unless $fixed{ $decoded->{type} };
            # A volume that says it has no snapshot is not asked. Only this
            # listing (template markers for list_images) skips: the purge
            # before a delete asks by name, and an empty answer there is
            # checked against num_snaps the other way round.
            my $n = $row->{num_snaps};
            next if defined $n && !ref($n) && $n =~ /\A0+\z/;
            push @volumes, $row;
        }
    }

    my @out;
    for my $row (@volumes) {
        my $name = $row->{name};
        for my $snap (@{ $api->snapshot_list(%opts, volume_row => $row) }) {
            my $s = $class->_snapshot_row($snap, $name) or next;
            push @out, $s;
        }
    }

    return \@out;
}

# Whatever about the VOLUME would make the restore fail or do harm, asked
# while PVE can still refuse cheaply (BlockBase::volume_rollback_is_possible,
# before the guest is stopped): a volume collection (whose replication and
# schedules a restore would cut across, and which this plugin never sets up),
# and an online snapshot (spec 13.5, step 1).
sub _array_rollback_precheck {
    my ($class, $scfg, $storeid, $array_name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->volume_get_by_name($array_name, %opts)
        or die "volume '$array_name' is not on the array.\n";

    my $volcoll = $row->{volcoll_id};
    die "volume '$array_name' belongs to a volume collection"
      . (defined $row->{volcoll_name} && !ref($row->{volcoll_name})
            ? " ('$row->{volcoll_name}')" : '')
      . ", which this plugin never sets up. Its schedules and replication"
      . " are the operator's; remove it from the collection on the array"
      . " first.\n"
        if defined $volcoll && !ref($volcoll) && length $volcoll;

    my $online = $row->{online_snaps};
    die "volume '$array_name' has an online snapshot. Set it offline on the"
      . " array first.\n" if ref($online) eq 'ARRAY' && @$online;

    return 1;
}

# The array half of a rollback (spec 13.5, step 4): the connection count
# must read 0, then offline (no force), restore, online. Any failure after
# the volume went offline tries to bring it back, and says which state it is
# in. The volume is not remapped here: the next activate_volume does that.
sub _array_snapshot_rollback {
    my ($class, $scfg, $storeid, $volume, $snapshot, %opts) = @_;

    die "Internal error: '$snapshot' is not a snapshot of '$volume'.\n"
        unless $class->_is_own_snapshot_of($snapshot, $volume);

    my $api = $class->_api($scfg, %opts);
    my $what = "roll back volume '$volume'";

    my $row = $api->volume_get_by_name($volume, %opts)
        or die "Cannot $what: it is not on the array.\n";

    $class->_await_no_connections($api, $volume, $what, %opts, row => $row);

    eval { $api->volume_set_online($volume, 0, %opts) };
    if (my $err = $@) {
        chomp $err;
        die "Cannot $what: the array refused to take it offline, so nothing was"
          . " restored. It is unmapped from every host; the next start of the"
          . " guest maps it again.\n  Array error: $err\n";
    }

    eval { $api->snapshot_rollback($volume, $snapshot, %opts) };
    my $restore_err = $@;

    my $online = eval { $api->volume_set_online($volume, 1, %opts); 1 };
    my $online_err = $@;
    chomp $online_err if $online_err;

    if ($restore_err) {
        chomp $restore_err;
        die "The array refused to restore volume '$volume' to snapshot"
          . " '$snapshot'; its contents are unchanged. "
          . ($online ? "It has been set back online."
                     : "It could NOT be set back online and is OFFLINE on the"
                     . " array: set it online there ($online_err).")
          . "\n  Array error: $restore_err\n";
    }

    die "Volume '$volume' was restored to snapshot '$snapshot', but could not be"
      . " set back online and is OFFLINE on the array: set it online there"
      . " before starting the guest ($online_err).\n" unless $online;

    return 1;
}

# PVE's rollback, in the order NimbleOS needs (spec 13.5):
#
#   1. the volume and the snapshot exist, and the volume passes the precheck;
#   2. nothing on this node uses the device - undef refuses (rule 20a) - and
#      the host cache is flushed BEFORE the array restores (rule 14);
#   3. this node's device is removed, so no dirty page and no cached read of
#      the old contents survives the restore;
#   4. unmapped from every host, so the array's connection count can reach 0;
#   5. _array_snapshot_rollback: wait for 0, offline, restore, online.
#
# Not remapped: the next activate_volume maps it to the node that starts the
# guest, and finds a device built after the restore.
sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    local $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID = $storeid;
    local $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_NAME_PREFIX =
        $class->_name_prefix($scfg);

    my $array_name = $class->_array_volname($storeid, $volname);
    my $snap_name  = $class->naming->encode_snapshot_name($array_name, $snap);

    die "Cannot roll back: volume '$array_name' is not on the array\n"
        unless eval { $class->_array_get_volume($scfg, $array_name) };
    die "Cannot roll back: snapshot '$snap' of volume '$volname' is not on the array\n"
        unless eval { $class->_array_snapshot_get($scfg, $storeid, $snap_name) };

    eval { $class->_array_rollback_precheck($scfg, $storeid, $array_name) };
    die "Cannot roll back '$storeid:$volname' to '$snap': $@" if $@;

    my $wwid = eval { $class->_array_get_wwid($scfg, $array_name) };
    unless ($wwid) {
        $class->_warn_once($storeid, 'rollback-no-wwid',
            "Rolling back '$volname' without checking local use: the array"
          . " reported no usable serial number for it, so nothing on this node"
          . " can have a device for it. Device discovery cannot work for this"
          . " storage either; see docs/TESTING.md on serial_number.");
    }

    my $device = $class->_confirmed_device($wwid, 'roll back');
    if ($device) {
        my $in_use = is_device_in_use($device);

        die "Cannot roll back volume '$volname': whether device $device is in"
          . " use could not be determined. Refusing rather than assuming it is"
          . " free.\n" unless defined $in_use;

        die "Cannot roll back volume '$volname': device $device is still in"
          . " use. Stop the VM first.\n" if $in_use;

        # Rule 14: flush BEFORE the array restores. A bare sync on purpose
        # (CLAUDE.md, "A bare sync is deliberate").
        eval { PVE::Tools::run_command(['/bin/sync'], timeout => 10) };
        eval { PVE::Tools::run_command(['/sbin/blockdev', '--flushbufs', $device],
            timeout => 10) };
    }

    # This node's device goes, paths captured first (free_image's order).
    if ($wwid) {
        my @slaves;
        my $mpath = eval { get_multipath_device($wwid) };
        if ($mpath) {
            my $list = eval { get_multipath_slaves($mpath) } // [];
            @slaves = @$list;
        }

        eval { cleanup_lun_devices($wwid) };
        my $cleanup_err = $@;
        for my $slave (@slaves) {
            eval { remove_scsi_device($slave) } if is_block_device($slave);
        }

        if (my $left = eval { get_multipath_device($wwid) }) {
            chomp $cleanup_err if $cleanup_err;
            die "Cannot roll back volume '$volname': this node's device $left"
              . " for it could not be removed"
              . ($cleanup_err ? " ($cleanup_err)" : '') . ". Nothing on the"
              . " array was changed.\n";
        }
    }

    my $hosts = eval { $class->_array_mapped_hosts($scfg, $array_name) };
    if (my $err = $@) {
        chomp $err;
        die "Cannot roll back volume '$volname': the array did not answer which"
          . " hosts it is mapped to. This node's device was removed; nothing on"
          . " the array was changed, and the next start of the guest brings the"
          . " device back.\n  Array error: $err\n";
    }

    for my $host (@{ $hosts // [] }) {
        eval { $class->_array_unmap_from_host($scfg, $array_name, $host) };
        if (my $err = $@) {
            chomp $err;
            die "Cannot roll back volume '$volname': unmapping it from '$host'"
              . " failed, so the array would refuse to take it offline. Nothing"
              . " was restored; the next start of the guest maps it again.\n"
              . "  Array error: $err\n";
        }
    }

    eval { $class->_array_snapshot_rollback($scfg, $storeid, $array_name, $snap_name) };
    die "Failed to roll back volume '$volname' to snapshot '$snap': $@" if $@;

    return 1;
}

# Linked clones come from a snapshot - the template marker - and so do
# clones of a named snapshot. A clone straight from a LIVE volume would need
# a snapshot made for it, which the clone then depends on for its whole life
# and which nothing here would ever delete; it is not offered (RBDPlugin does
# not offer it either).
sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running, $opts) = @_;

    if ($feature eq 'clone' && !$snapname) {
        my $isBase = eval { ($class->parse_volname($volname))[5] };
        return $isBase ? 1 : 0;
    }

    return $class->SUPER::volume_has_feature($scfg, $feature, $storeid, $volname,
        $snapname, $running, $opts);
}

# A clone, from one of this plugin's snapshots (the template marker for a
# linked clone, a PVE snapshot for a temporary snapshot-access clone or a
# clone of a named snapshot).
#
# A NimbleOS clone INHERITS its parent's access control records (13.3), so
# it is asked for without them (inherit_acl false), and whatever it has is
# removed anyway: it is the volume this call just created, and until the
# records are gone it is visible to every host its parent is mapped to. If
# they cannot be removed, the clone is not handed back: it is deleted again,
# and if even that fails the error names it.
sub _array_clone {
    my ($class, $scfg, $storeid, $source, $target, %opts) = @_;

    my $decoded = $class->naming->decode_snapshot_name($source);
    die "Cannot clone '$source': on this array a clone is made from a"
      . " snapshot, and '$source' is not one of this plugin's.\n" unless $decoded;
    die "Cannot clone '$source': its volume is not one of storage '$storeid'.\n"
        unless $class->naming->is_pve_managed_volume($decoded->{volume}, $storeid);
    die "Refusing to create clone '$target': not a name storage '$storeid'"
      . " generates.\n" unless $class->naming->is_pve_managed_volume($target, $storeid);

    my $api = $class->_api($scfg, %opts);

    my $res = $api->volume_clone($decoded->{volume}, $source, $target,
        description => $class->_description(%opts, storeid => $storeid), %opts);

    if ($res && $res->{inherit_acl_refused}) {
        $class->_warn_once($storeid, 'inherit-acl-refused',
            "Storage '$storeid': the array refused 'inherit_acl' on a clone, so"
          . " each new clone briefly carries its parent's mappings until this"
          . " plugin removes them.");
    }

    my $left = eval {
        $api->volume_remove_mappings($target, %opts);
        $api->volume_mappings($target, %opts);
    };
    my $err = $@;

    if ($err || !$left || @$left) {
        chomp $err if $err;
        my $why = $err ? "removing them failed ($err)"
                       : "the array still lists " . scalar(@{ $left // [] })
                       . " of them";
        my $gone = $class->_discard_new_volume($api, $target, %opts);
        die "Clone '$target' was created with its parent's mappings, and $why."
          . " A clone mapped to its template's hosts is not handed out. "
          . ($gone ? "The clone was deleted again."
                   : "It could NOT be deleted again: delete '$target' on the"
                   . " array.") . "\n";
    }

    # The caller maps it at once (rule 23).
    $class->_await_volume($scfg, $target, %opts);

    return $target;
}

# Delete a volume this plugin has just created and not handed out. Best
# effort, and never with 'force': a refusal leaves it, recorded, for the
# caller to report.
sub _discard_new_volume {
    my ($class, $api, $name, %opts) = @_;

    my $done = eval {
        $api->volume_remove_mappings($name, %opts);
        $api->volume_set_online($name, 0, %opts);
        $api->volume_delete($name, %opts);
        !$api->volume_get_by_name($name, %opts);
    };

    $LEFT_BEHIND{$name} = 1 unless $done;

    return $done ? 1 : 0;
}

# ---------------------------------------------------------------------------
# Initiator groups ("hosts") and access control records ("mappings")
# ---------------------------------------------------------------------------

sub _initiator_ids {
    my ($class, $scfg) = @_;

    if ($class->_is_fc($scfg)) {
        my $wwpns = get_fc_wwpns_raw(online_only => 1);
        die "No online FC HBA ports found on this node.\n" unless @$wwpns;
        return $wwpns;
    }

    return [ get_initiator_name() ];
}

sub _protocol_name {
    my ($class, $scfg) = @_;
    return $class->_is_fc($scfg) ? 'fc' : 'iscsi';
}

# The initiators of an igroup row, normalised for comparison: lower-case
# IQNs, bare-hex WWPNs (rule 37: both sides change together).
sub _igroup_members {
    my ($class, $api, $row) = @_;

    my %m;
    for my $i (ref($row->{iscsi_initiators}) eq 'ARRAY' ? @{ $row->{iscsi_initiators} } : ()) {
        next unless ref($i) eq 'HASH' && defined $i->{iqn} && !ref($i->{iqn});
        $m{ lc($i->{iqn}) } = 1;
    }
    for my $i (ref($row->{fc_initiators}) eq 'ARRAY' ? @{ $row->{fc_initiators} } : ()) {
        next unless ref($i) eq 'HASH';
        my $w = $api->normalize_wwpn($i->{wwpn}) // next;
        $m{$w} = 1;
    }

    return \%m;
}

sub _normalise_initiator {
    my ($class, $api, $id) = @_;
    return $api->normalize_wwpn($id) // lc($id);
}

# Which initiator group this node is (spec 13.3, 13.9 question 9).
#
# The generated name (pve-<cluster>-<node>, or pve-<cluster>-shared) is this
# plugin's: created here, initiators ADDED to it when this node has new ones,
# never removed.
#
# An initiator group this plugin did not create is never changed. Whether one
# initiator can be in two groups is not documented, and an access control
# record grants a volume to EVERY initiator of its group. So when this node's
# initiators are already in an operator's group:
#
#   - per-node mode, ONE such group, holding exactly this node's initiators
#     and nothing else, for this storage's protocol: it is used as this
#     node's - a mapping to it reaches this node and no other host. Recorded
#     and published the way BlockBase does for an adopted host;
#   - anything else - a group that also holds other initiators, some of this
#     node's in one group and some in another, or 'shared' mode - is refused,
#     naming the group: mapping a VM disk to it would also give it to hosts
#     this plugin knows nothing about.
sub _array_ensure_host {
    my ($class, $scfg, $storeid, %opts) = @_;

    my $api   = $class->_api($scfg, %opts);
    my $proto = $class->_protocol_name($scfg);
    my $want  = $class->_initiator_ids($scfg);
    my %want  = map { $class->_normalise_initiator($api, $_) => $_ } @$want;

    my $generated = $class->_generated_host_name($scfg);
    my $rows = $api->host_list(%opts);

    my ($own) = grep { ($api->host_name($_) // '') eq $generated } @$rows;

    if ($own) {
        my $have = lc($own->{access_protocol} // '');
        die "Initiator group '$generated' exists on the array for '"
          . ($have || 'an unreported protocol') . "', and this storage uses"
          . " '$proto'. One cluster's initiator group names are the same for"
          . " both protocols: give this storage another 'hpe-cluster-name', or"
          . " use the same protocol as the other storage.\n"
            unless $have eq $proto;

        my $members = $class->_igroup_members($api, $own);
        my @missing = map { $want{$_} } grep { !$members->{$_} } sort keys %want;

        if (@missing) {
            eval { $api->host_add_initiators($own, \@missing, %opts, protocol => $proto) };
            if (my $err = $@) {
                die "Failed to add this node's initiator(s) " . join(', ', @missing)
                  . " to initiator group '$generated'.\n  Array error: $err";
            }
        }

        if ($class->_host_mode($scfg) eq 'per-node') {
            my @extra = grep { !$want{$_} } sort keys %$members;
            $class->_warn_once($storeid, 'igroup-extra',
                "Storage '$storeid': initiator group '$generated' also holds "
              . join(', ', @extra) . ", which this node does not have. Every"
              . " volume mapped to this node is visible to them too. This"
              . " plugin never removes members: if they are a replaced HBA or a"
              . " reinstalled node's old name, remove them on the array.") if @extra;
        }

        if (defined(my $recorded = $class->_resolved_host_name($storeid))) {
            if ($recorded ne $generated) {
                $class->_forget_resolved_host($storeid);
                $class->_unpublish_resolved_host($storeid);
            }
        }

        return $generated;
    }

    # Groups this plugin did not create that hold any of this node's
    # initiators.
    my @holders;
    for my $row (@$rows) {
        my $name = $api->host_name($row) // next;
        my $members = $class->_igroup_members($api, $row);
        push @holders, { name => $name, row => $row, members => $members }
            if grep { $members->{$_} } keys %want;
    }

    unless (@holders) {
        $api->host_create($generated, $want, %opts, protocol => $proto,
            description => "Proxmox VE " . ($class->_host_mode($scfg) eq 'shared'
                ? "cluster '" . $class->_cluster_name($scfg) . "'"
                : "node of cluster '" . $class->_cluster_name($scfg) . "'"));

        if (defined $class->_resolved_host_name($storeid)) {
            $class->_forget_resolved_host($storeid);
            $class->_unpublish_resolved_host($storeid);
        }

        return $generated;
    }

    my $names = join(', ', map { "'$_->{name}'" } @holders);

    if ($class->_host_mode($scfg) eq 'per-node' && @holders == 1) {
        my $h = $holders[0];
        my %members = %{ $h->{members} };
        my $exact = (keys(%members) == keys(%want))
                 && !grep { !$want{$_} } keys %members;
        my $have = lc($h->{row}{access_protocol} // '');

        if ($exact && $have eq $proto) {
            my $recorded = $class->_resolved_host_name($storeid);
            unless (defined $recorded && $recorded eq $h->{name}) {
                $class->_record_resolved_host($storeid, $h->{name});
                $class->_warn_once($storeid, 'igroup-adopted',
                    "Storage '$storeid': this node's initiators are already in"
                  . " initiator group '$h->{name}', which holds exactly them and"
                  . " nothing else. It is used as this node's group and is not"
                  . " changed.");
            }
            $class->_publish_resolved_host($storeid, $h->{name});
            return $h->{name};
        }

        die "This node's initiator(s) are in initiator group $names on the"
          . " array, which this plugin did not create and which "
          . ($exact ? "is for '" . ($have || 'an unreported protocol')
                      . "', not '$proto'"
                    : "does not hold exactly this node's initiators")
          . ". A volume mapped to it would be given to every initiator in it."
          . " This plugin never changes an initiator group it did not create:"
          . " make that group hold exactly this node's initiators, or remove"
          . " them from it so that '$generated' can be created.\n";
    }

    die "This node's initiator(s) are in initiator group(s) $names on the array,"
      . " which this plugin did not create. "
      . ($class->_host_mode($scfg) eq 'shared'
            ? "In 'hpe-host-mode shared' the cluster's group is '$generated',"
            . " and an initiator already in another group cannot be added to it."
            : "They are spread over several groups.")
      . " This plugin never changes an initiator group it did not create:"
      . " remove the initiators from those groups on the array, or use"
      . " 'hpe-host-mode per-node' with one group per node that holds exactly"
      . " that node's initiators.\n";
}

# The igroups this plugin's naming produced for this cluster, of this
# storage's protocol: the others are not where a new volume of this storage
# can be mapped (SM_multi_protocol_access_not_supported).
sub _array_list_hosts {
    my ($class, $scfg, $prefix, %opts) = @_;

    my $api   = $class->_api($scfg, %opts);
    my $proto = $class->_protocol_name($scfg);
    my $rows  = eval { $api->host_list(%opts) } // [];

    my @out;
    for my $row (@$rows) {
        my $name = $api->host_name($row) // next;
        next if defined $prefix && length $prefix && index($name, $prefix) != 0;
        next unless lc($row->{access_protocol} // '') eq $proto;
        push @out, { name => $name };
    }

    return \@out;
}

# Always an initiator group, always apply_to 'volume', never a LUN
# (Nimble::API::_acr_body). The volume must be one of this storage's, and on
# iSCSI it must be exported under the group-scoped target.
sub _array_map_to_host {
    my ($class, $scfg, $name, $host, %opts) = @_;

    my $storeid = $class->_storeid_of(%opts);
    die "Refusing to map '$name': it is not a volume this plugin"
      . (length $storeid ? " created for storage '$storeid'" : " names") . ".\n"
        unless $class->naming->is_pve_managed_volume($name,
                   (length $storeid ? $storeid : undef));

    my $api = $class->_api($scfg, %opts);

    return 1 if $api->is_mapped($name, $host, %opts);

    my $lun = $api->volume_map($name, $host,
        protocol            => $class->_protocol_name($scfg),
        require_group_scope => ($class->_is_fc($scfg) ? 0 : 1),
        %opts);

    return defined $lun ? $lun : 1;
}

# An access control record with no initiator group grants the volume to
# EVERY initiator. This plugin never makes one, but one made by hand still
# has to be removed before a delete; it is named by its record id.
use constant ACR_HOST_PREFIX => 'acr:';

sub _array_unmap_from_host {
    my ($class, $scfg, $name, $host, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    return 1 unless $api->volume_get_by_name($name, %opts);

    if (defined $host && index($host, ACR_HOST_PREFIX) == 0) {
        my $id = substr($host, length(ACR_HOST_PREFIX));
        return $api->volume_unmap($name, undef, target => $id, %opts);
    }

    return $api->volume_unmap($name, $host, %opts);
}

sub _array_is_mapped {
    my ($class, $scfg, $name, $host, %opts) = @_;
    return $class->_api($scfg, %opts)->is_mapped($name, $host, %opts);
}

sub _array_mapped_hosts {
    my ($class, $scfg, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->volume_get_by_name($name, %opts) or return [];

    my (%seen, @hosts);
    for my $m (@{ $api->volume_mappings($name, %opts, volume_row => $row) }) {
        my $host = $m->{everyone}
            ? (defined $m->{target} ? ACR_HOST_PREFIX . $m->{target} : undef)
            : $m->{host};
        next unless defined $host;
        push @hosts, $host unless $seen{$host}++;
    }

    return \@hosts;
}

sub _array_get_portals {
    my ($class, $scfg, %opts) = @_;

    my $subnet = $scfg->{'nimble-subnet'};
    $subnet = undef unless defined $subnet && length $subnet;

    # The group as the ping of this same activation read it (cached for
    # GROUP_TTL), so a poll reads the group once, not twice (rule 19).
    my $storeid = $class->_storeid_of(%opts);
    my $held = length($storeid) ? eval { $class->_group_settings($scfg, $storeid) } : undef;

    my $portals = $class->_api($scfg, %opts)->iscsi_portals(%opts,
        (defined $subnet ? (subnet => $subnet) : ()),
        (ref($held) eq 'HASH' ? (settings => $held) : ()));

    if (defined $subnet && !@$portals) {
        $class->_warn_once($storeid, 'subnet-empty',
            "Storage '$storeid': the array reports no iSCSI data address on a"
          . " subnet labelled '$subnet' (nimble-subnet). Check the label on the"
          . " array's network configuration.");
    }

    return $portals;
}

1;

__END__

=head1 NAME

PVE::Storage::Custom::HPENimblePlugin - HPE Nimble Storage / HPE Alletra
5000 and 6000 storage plugin for Proxmox VE

=head1 SYNOPSIS

    pvesm add hpenimble nimble1 \
        --hpe-portal 192.168.1.50 \
        --hpe-username admin \
        --hpe-password 'SecurePassword' \
        --hpe-protocol iscsi \
        --nimble-pool default \
        --content images,rootdir \
        --shared 1

=head1 DESCRIPTION

One PVE disk is one NimbleOS volume, over iSCSI (Group Scoped Target only) or
Fibre Channel, with dm-multipath. A linked clone is a NimbleOS clone of the
template's marker snapshot. A volume is deleted or rolled back only after
every mapping is removed and the array counts no connection to it, and is
never forced offline.

=head1 STATUS

Not verified against hardware. Everything array-facing follows HPE's NimbleOS
REST API Reference, HPE's SDKs and the Cinder driver; see the development
specification, chapter 13.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut

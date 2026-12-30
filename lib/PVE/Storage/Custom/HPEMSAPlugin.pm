# HPE MSA storage plugin for Proxmox VE
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Ported from jt-pve-storage-dellemc's DellPowerVaultPlugin (commit c39f785).
# Licensed under the MIT License

package PVE::Storage::Custom::HPEMSAPlugin;

use strict;
use warnings;

use base qw(PVE::Storage::Custom::HPE::Common::BlockBase);

use PVE::Storage::Custom::HPE::MSA::API;
use PVE::Storage::Custom::HPE::MSA::Naming;
use PVE::Storage::Custom::HPE::Common::FC qw(get_fc_wwpns_raw);
use PVE::Storage::Custom::HPE::Common::ISCSI qw(get_initiator_name);

our $VERSION = '0.9.3~beta1';

# HPE MSA 2070/2072 (Gen7), and 2060/2062/1060 (Gen6) expected to work. The
# host-side work is BlockBase's; this module translates between PVE's names
# and the array's CLI-over-HTTPS interface.
#
# Three things shape the code below, all shared with the PowerVault ME this
# was ported from:
#
#   1. Objects are addressed by name, not by id, so there is no lookup step.
#   2. A snapshot is a first-class volume that can be mapped and written to.
#      A PVE linked clone is therefore a snapshot given a volume-shaped name,
#      with no copy involved.
#   3. Names are short. On the MSA 2070 a snapshot name is 24 bytes, which is
#      why a PVE snapshot's name does not carry its volume's, and why this
#      module asks the array which volume a snapshot belongs to
#      (_decode_snapshot_row).
#
# Nothing here has run against an MSA. See docs/TESTING.md.

push @PVE::Storage::Plugin::SHARED_STORAGE, 'hpemsa';

sub type { 'hpemsa' }

sub naming { 'PVE::Storage::Custom::HPE::MSA::Naming' }

# The drop-in's device section, as multipath regular expressions.
#
# multipath-tools 0.11 ships, for the MSA 1040 to 2070 families:
#     vendor "(HP|HPE)"  product "MSA [12]0[4567]0 (SAN|SAS|FC|iSCSI)"
#     group_by_prio, prio alua, failback immediate, no_path_retry 18
# which does not match a 2072 or a 2062. This section names exactly the
# models this plugin covers, so it can never match another vendor's devices
# or an older MSA. NOT VERIFIED: the strings a real 2070 sends. Confirm with
#     sg_inq /dev/sdX
# before relying on it.
sub multipath_vendor  { '(HP|HPE)' }
sub multipath_product { 'MSA (1060|2060|2062|2070|2072)' }
# The device gate's (vendor, product) pair: Common::Multipath's %FAMILY.
sub multipath_family  { 'msa' }

# The built-in entry's values where it has one (no_path_retry 18, ALUA,
# group_by_prio, failback immediate), and the timings the dellemc project ran
# a PowerVault ME4024 — the same controller lineage — with.
sub multipath_defaults {
    return {
        path_selector        => 'queue-length 0',
        path_grouping_policy => 'group_by_prio',
        prio                 => 'alua',
        hardware_handler     => '1 alua',
        failback             => 'immediate',
        # Never 'queue': with every path down, queued I/O that can never
        # complete puts processes into uninterruptible sleep.
        no_path_retry        => 18,
        fast_io_fail_tmo     => 5,
        dev_loss_tmo         => 60,
        detect_prio          => 'yes',
        rr_min_io_rq         => 1,
    };
}

sub multipath_config_version { 1 }

# Not offered on this family. Without the Advanced Data Services licence an
# MSA holds 64 snapshots in total, and every snapshot of a VM would spend a
# second object on a copy of its configuration.
sub supports_config_backup { return 0 }

# The pool is required ('create volume' requires it), so capacity is always
# the pool's.
sub capacity_scope { return 'pool' }

# Left at the inherited NO for thin provisioning on purpose: whether an MSA
# volume is thin depends on its pool, and asking the array would put a call on
# a path that runs per volume (rule 18).
sub identity_suffix {
    my ($class, $scfg) = @_;
    return $scfg->{'msa-pool'} // '';
}

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

sub display_name { "HPE MSA" }
sub advanced_family_properties {
    return ('msa-lun-id-base', 'msa-tier-affinity', 'msa-snapshot-retention')
}

sub family_properties {
    return {
        'msa-pool' => {
            title => "Pool",
            description => "Pool that new volumes are created in: A or B on a"
                . " virtual-storage MSA. Required: the MSA's 'create volume'"
                . " needs one.",
            type => 'string',
            pattern => '[A-Za-z0-9_.-]+',
            maxLength => 32,
        },
        'msa-volume-group' => {
            title => "Volume Group",
            description => "Put every volume of this storage in the volume"
                . " group with this name. Normally left empty. This is a label"
                . " for a set of volumes, NOT the disk group: 'dgA01' is a disk"
                . " group, and belongs nowhere here - the pool is what chooses"
                . " the disks. A group that does not exist is created by the"
                . " array.",
            type => 'string',
            optional => 1,
        },
        'msa-tier-affinity' => {
            title => "Tier Affinity",
            description => "Tier affinity for new volumes on an array with"
                . " tiered storage.",
            type => 'string',
            enum => ['no-affinity', 'archive', 'performance'],
            default => 'no-affinity',
            optional => 1,
        },
        'msa-snapshot-retention' => {
            title => "Snapshot Retention",
            description => "Retention priority given to the snapshots of new"
                . " volumes. When the pool's snapshot space is full and its"
                . " limit policy is 'delete', the array deletes snapshots by"
                . " this priority, and PVE goes on listing a snapshot that is"
                . " gone. 'never-delete' prevents that.",
            type => 'string',
            enum => ['never-delete', 'high', 'medium', 'low'],
            default => 'never-delete',
            optional => 1,
        },
        'msa-lun-id-base' => {
            title => "Lowest LUN ID",
            description => "Lowest LUN id this plugin assigns when mapping a"
                . " volume. The array requires a LUN whenever a host is"
                . " named, so the plugin picks the lowest free one rather than"
                . " letting the numbering drift upward over time.",
            type => 'integer',
            minimum => 1,
            maximum => 200,
            default => 1,
            optional => 1,
        },
    };
}

sub family_options {
    return {
        # Not optional, and fixed: the pool is part of what this storage IS.
        # Moving it would orphan every volume already created in the old one.
        'msa-pool'               => { fixed => 1 },
        'msa-volume-group'       => { optional => 1 },
        'msa-tier-affinity'      => { optional => 1 },
        'msa-snapshot-retention' => { optional => 1 },
        'msa-lun-id-base'        => { optional => 1 },
    };
}

# ---------------------------------------------------------------------------
# API client
# ---------------------------------------------------------------------------

my %API_CACHE;

# The process this module was compiled in; see _api.
my $BOOT_PID = $$;
use constant API_CACHE_TTL => 300;

# How long to wait for an object the array has accepted but does not yet
# report. A successful create is not a promise that the next query can see it.
use constant AWAIT_OBJECT_TIMEOUT => 30;

sub _api {
    my ($class, $scfg, %opts) = @_;

    my $health = $opts{status} ? 1 : 0;

    # BlockBase passes no storeid to the _array_* methods; every public entry
    # point sets $CURRENT_STOREID instead, and _password already falls back
    # to it. Without the same fallback here the cache key's storeid was '' on
    # every data-path call, and two storages on one array with one username
    # shared whichever client was built first — and with it the first one's
    # password (dellemc 0.7.86, found again by t/10-msa-plugin.t, 0.4.0).
    $opts{storeid} //= $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID;

    # Cache only in the process that loaded this module. A PVE worker ends
    # with POSIX::_exit, which runs no DESTROY, so a cached client in a forked
    # child is a session the array never gets back.
    my $forked = ($$ != $BOOT_PID) ? 1 : 0;
    my $worker = $forked || (eval { PVE::RESTEnvironment->is_worker() } ? 1 : 0);

    # The storeid and the credential are part of the key, not only of the
    # object: a client built for storage A must never authenticate storage B
    # with A's password (dellemc 0.7.86).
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

    my $api = PVE::Storage::Custom::HPE::MSA::API->new(%args);

    $API_CACHE{$key} = { api => $api, created => time(), pid => $$ }
        unless $worker;

    return $api;
}

# A row from `show volumes` or `show snapshots` in the shape BlockBase
# expects.
sub _volume_row {
    my ($class, $api, $row) = @_;

    return undef unless ref($row) eq 'HASH';

    my $name = $row->{'volume-name'} // $row->{name};
    return undef unless defined $name && !ref($name) && length $name;

    return {
        name   => $name,
        size   => $api->volume_size($row),
        used   => $api->volume_used($row),
        wwid   => $api->volume_wwid($row),
        type   => $row->{'volume-type'} // $row->{type},
        ctime  => $class->_to_epoch($row->{'creation-date-time-numeric'}),
    };
}

# A row from `show snapshots`, with 'parent': the NAME of the volume the
# snapshot was taken of, which _decode_snapshot_row needs. Only this basetype
# carries the name; a `show volumes` row's 'volume-parent' is a serial number
# (MSA::API::snapshot_parent).
sub _snapshot_row {
    my ($class, $api, $row) = @_;

    my $out = $class->_volume_row($api, $row) or return undef;
    $out->{parent} = $api->snapshot_parent($row);

    return $out;
}

# The `show snapshots` row for one snapshot, or undef when the listing
# succeeded without it. Read from the pool's whole listing rather than with
# 'pattern': this answer authorises a delete, and an unverified filter must
# not be what stands between the plugin and it (rule 26).
sub _snapshot_record {
    my ($class, $scfg, $api, $name, %opts) = @_;

    my $rows = $api->snapshot_list(pool => $scfg->{'msa-pool'}, %opts) // [];
    for my $row (@$rows) {
        next unless ref($row) eq 'HASH';
        # Every candidate, not the first defined one (rule 25).
        return $row if grep { defined && !ref && $_ eq $name } @$row{qw(name volume-name)};
    }

    return undef;
}

sub _to_epoch {
    my ($class, $value) = @_;

    return 0 unless defined $value && !ref($value);
    return $value + 0 if $value =~ /^\d+$/;

    return 0;
}

# A PVE snapshot's name on this family does not carry its volume's (24
# bytes). The array's 'volume-parent' says which volume it belongs to, and
# MSA::Naming::snapshot_belongs_to proves the pair by recomputing the name.
# A row without a parent, or one that does not recompute, is not ours.
sub _decode_snapshot_row {
    my ($class, $row) = @_;

    return undef unless ref($row) eq 'HASH';

    my $name   = $row->{name};
    my $parent = $row->{parent};
    return undef unless defined $name && defined $parent;

    my $decoded = $class->naming->decode_snapshot_name($name) or return undef;
    return undef unless $class->naming->snapshot_belongs_to($name, $parent);

    return { %$decoded, volume => $parent };
}

# ---------------------------------------------------------------------------
# Array operations
# ---------------------------------------------------------------------------

sub _array_ping {
    my ($class, $scfg, %opts) = @_;

    my $system = $class->_api($scfg, %opts)->system_get(%opts);
    die "the array did not report a system object\n" unless $system;

    return 1;
}

sub _array_get_capacity {
    my ($class, $scfg, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my @capacity = $api->get_managed_capacity(pool => $scfg->{'msa-pool'}, %opts);

    $class->_check_volume_ceiling($scfg, $api->system_volume_count, %opts);

    return @capacity;
}

# An MSA holds at most 1024 volumes per system, and every PVE disk, template
# marker and linked clone is one — perhaps every snapshot too (NOT VERIFIED,
# spec 4.2). Reaching the ceiling turns into refused allocations and refused
# snapshots with nothing in PVE to say why, so the count is reported before
# it is reached. From the pools listing status() already read, through
# _warn_once (rule 35): this runs on every poll.
use constant VOLUME_CEILING_WARN => 0.9;

sub _check_volume_ceiling {
    my ($class, $scfg, $count, %opts) = @_;

    return unless defined $count;

    my $max = PVE::Storage::Custom::HPE::MSA::API::MAX_SYSTEM_VOLUMES();
    return if $count < int($max * VOLUME_CEILING_WARN);

    my $storeid = $opts{storeid}
        // $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID // '?';

    $class->_warn_once($storeid, 'volume-ceiling',
        "Storage '$storeid': the array reports $count volumes in its pools, of"
      . " the $max an MSA allows per system. New disks, clones and snapshots"
      . " will be refused once it is full. Delete unused volumes, templates or"
      . " snapshots on this array.");

    return;
}

sub _array_get_volume {
    my ($class, $scfg, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    my $row = $api->volume_get_by_name($name, %opts) or return undef;

    return $class->_volume_row($api, $row);
}

sub _array_list_volumes {
    my ($class, $scfg, $storeid, $prefix, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    # 'pattern' matches names that CONTAIN the string on the MSA, so the
    # prefix is enforced here as well (rule 26).
    my $pattern = (defined $prefix && length $prefix) ? "${prefix}*" : undef;
    my $rows = $api->volume_list($pattern, %opts) // [];

    my @out;
    for my $row (@$rows) {
        my $volume = $class->_volume_row($api, $row) or next;

        next if defined $prefix && index($volume->{name}, $prefix) != 0;

        # Snapshots share the namespace. A snapshot with a volume-shaped name
        # is a linked clone and belongs in the list; a PVE snapshot or a
        # template marker does not.
        next if $class->naming->decode_snapshot_name($volume->{name});

        push @out, $volume;
    }

    return \@out;
}

sub _array_create_volume {
    my ($class, $scfg, $storeid, $name, $size, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    my %args = (
        pool               => $scfg->{'msa-pool'},
        snapshot_retention => $scfg->{'msa-snapshot-retention'} // 'never-delete',
        # What the array's own interface shows as the volume's purpose.
        usage_type         => 'virtualization',
    );
    $args{volume_group} = $scfg->{'msa-volume-group'}
        if defined $scfg->{'msa-volume-group'} && length $scfg->{'msa-volume-group'};
    $args{tier_affinity} = $scfg->{'msa-tier-affinity'}
        if defined $scfg->{'msa-tier-affinity'}
        && $scfg->{'msa-tier-affinity'} ne 'no-affinity';

    my $min = $class->_min_volume_size($scfg, $api, %opts);
    if ($min && $size < $min) {
        warn "Volume '$name': raising " . _human($size) . " to " . _human($min)
           . ", the smallest volume an MSA-DP+ pool allows\n";
        $size = $min;
    }

    $api->volume_create($name, $size, %args, %opts);

    # Every caller maps or queries the volume straight after this returns.
    $class->_await_volume($scfg, $name, %opts);

    return $name;
}

# A RAM-state name is reclaimable only in its exact form: the digest form
# (MSA::Naming::encode_state_name) cannot prove which snapshot it was made
# for. cloud-init, EFI enrollment and fleecing names carry no free text and
# are always exact.
sub _may_reclaim_dictated {
    my ($class, $storeid, $name) = @_;

    my ($vmid, $snap) = ($name // '') =~ /\Avm-([1-9]\d*)-state-(.+)\z/
        or return 1;
    return $class->naming->state_name_is_exact($storeid, $vmid, $snap);
}

# The smallest volume the storage's pool takes, in bytes: 8 GiB when the pool
# holds an MSA-DP+ disk group (spec 4.1), otherwise 0 (only the 4 MiB
# granularity, which the client applies).
#
# dellemc lesson 80, a second time: PVE's EFI disk is 540672 bytes and its
# TPM state and cloud-init disks 4 MiB, all under the minimum, and every one
# of them is already aligned to the granularity — a size check that knows
# only the granularity passes them. HPE's guide does not say whether the
# array refuses a smaller volume or silently raises it, so this plugin raises
# it first and says so.
#
# When the answer cannot be had — the listing failed, or named no disk group
# of this pool — the minimum is applied anyway. MSA pools are virtual, so a
# larger small volume costs no physical space; a refused one fails a VM
# creation, and a silently resized one is a size PVE did not ask for.
#
# Asked on the allocation path only, never from status() (rule 18), and
# remembered per storage and pool for five minutes.
my %MIN_SIZE_CACHE;
use constant MIN_SIZE_TTL => 300;

sub _min_volume_size {
    my ($class, $scfg, $api, %opts) = @_;

    my $pool = $scfg->{'msa-pool'};
    my $dp_min = PVE::Storage::Custom::HPE::MSA::API::DP_PLUS_MIN_SIZE();
    return $dp_min unless defined $pool && length $pool;

    my $storeid = $opts{storeid}
        // $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID // '';
    my $key = join("\0", $storeid, $scfg->{'hpe-portal'} // '', $pool);

    my $hit = $MIN_SIZE_CACHE{$key};
    return $hit->{min} if $hit && (time() - $hit->{at}) < MIN_SIZE_TTL && $hit->{at} <= time();

    my $dp = eval { $api->pool_is_dp_plus($pool, %opts) };
    my $err = $@;

    my $min;
    if ($err || !defined $dp) {
        my $why = $err ? do { my $e = $err; chomp $e; "the array could not be asked: $e" }
                       : "the array listed no disk group in pool '$pool'";
        $class->_warn_once($storeid, 'dp-plus-unknown',
            "Storage '$storeid': cannot tell whether pool '$pool' is MSA-DP+ ($why)."
          . " Volumes smaller than " . _human($dp_min) . " are raised to it.");
        $min = $dp_min;
    } else {
        $min = $dp ? $dp_min : 0;
    }

    # A failed answer is not remembered: the next allocation asks again.
    $MIN_SIZE_CACHE{$key} = { min => $min, at => time() } unless $err;

    return $min;
}

sub _human {
    my ($bytes) = @_;
    return "$bytes bytes" unless defined $bytes && $bytes =~ /\A\d+\z/;
    for my $u (['GiB', 1024 ** 3], ['MiB', 1024 ** 2], ['KiB', 1024]) {
        return sprintf('%g %s', $bytes / $u->[1], $u->[0]) if $bytes >= $u->[1];
    }
    return "$bytes bytes";
}

# Wait for a named object to become visible. Returns 1 as soon as it is;
# dies naming the object if it never appears.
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
      . AWAIT_OBJECT_TIMEOUT . "s. Check in the MSA's web interface whether it"
      . " exists before retrying.\n";
}

sub _array_delete_volume {
    my ($class, $scfg, $storeid, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    # Deletion is idempotent: PVE retries, and a volume that is already gone
    # must not turn into an error. volume_get_by_name dies when it could not
    # ASK, so "could not ask" never reaches this as "gone" (rule 21a).
    return 1 unless $api->volume_get_by_name($name, %opts);

    return $api->volume_delete($name, %opts);
}

sub _array_resize_volume {
    my ($class, $scfg, $storeid, $name, $size, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    my $row = $api->volume_get_by_name($name, %opts)
        or die "Volume '$name' does not exist on the array\n";

    return $api->volume_expand($name, $size,
        current_size => $api->volume_size($row), %opts);
}

sub _array_rename_volume {
    my ($class, $scfg, $storeid, $from, $to, %opts) = @_;

    return $class->_api($scfg, %opts)->volume_rename($from, $to, %opts);
}

sub _array_get_wwid {
    my ($class, $scfg, $name, %opts) = @_;

    my $volume = $class->_array_get_volume($scfg, $name, %opts);

    return $volume ? $volume->{wwid} : undef;
}

# ---------------------------------------------------------------------------
# Snapshots
# ---------------------------------------------------------------------------

sub _array_snapshot_create {
    my ($class, $scfg, $storeid, $volume, $snapshot, %opts) = @_;

    return $class->_api($scfg, %opts)->snapshot_create($volume, $snapshot, %opts);
}

sub _array_snapshot_get {
    my ($class, $scfg, $storeid, $snapshot, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    # A snapshot is a volume object, so the exact-name lookup finds it.
    my $row = $api->volume_get_by_name($snapshot, %opts) or return undef;

    return $class->_volume_row($api, $row);
}

# The name-only gate in BlockBase has already accepted this snapshot by its
# storage tag, which is ten bits and no authority on its own. Before deleting,
# the array is asked what the snapshot was taken of, and the name is
# recomputed from that answer: only a snapshot this plugin made of a volume
# this storage owns is deleted.
sub _array_snapshot_delete {
    my ($class, $scfg, $storeid, $snapshot, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    # Exact-name lookup for existence: absent is a completed delete. It dies
    # when the array could not be asked, which must not read as absent.
    return 1 unless $api->volume_get_by_name($snapshot, %opts);

    my $row = $class->_snapshot_record($scfg, $api, $snapshot, %opts);
    my $parent = $row ? $api->snapshot_parent($row) : undef;
    my $naming = $class->naming;

    die "Refusing to delete snapshot '$snapshot': the array does not say which"
      . " volume it was taken of, so it cannot be proved to be one this storage"
      . " made.\n" unless defined $parent;

    die "Refusing to delete snapshot '$snapshot': the array says it was taken"
      . " of '$parent', which is not a volume of storage '$storeid', or the"
      . " name is not one this plugin would give a snapshot of it.\n"
        unless $naming->is_pve_managed_volume($parent, $storeid)
            && $naming->snapshot_belongs_to($snapshot, $parent);

    return $api->snapshot_delete($snapshot, %opts);
}

# Snapshots of one volume ($volume), or of every volume whose name starts
# with $prefix. Errors propagate: a listing that failed must not read as "no
# snapshots" to the purge that runs before a delete (rule 21a).
sub _array_snapshot_list {
    my ($class, $scfg, $storeid, $volume, $prefix, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    my %query = (pool => $scfg->{'msa-pool'});
    $query{volume} = $volume if defined $volume && length $volume;

    my $rows = $api->snapshot_list(%query, %opts) // [];

    my @out;
    for my $row (@$rows) {
        my $snapshot = $class->_snapshot_row($api, $row) or next;
        my $parent = $snapshot->{parent};

        # Scoped by what the ARRAY says the snapshot belongs to, never by its
        # name, which on this family does not carry the volume's.
        if (defined $volume && length $volume) {
            next unless defined $parent && $parent eq $volume;
        }
        if (defined $prefix && length $prefix) {
            next unless defined $parent && index($parent, $prefix) == 0;
        }

        push @out, $snapshot;
    }

    return \@out;
}

sub _array_snapshot_rollback {
    my ($class, $scfg, $storeid, $volume, $snapshot, %opts) = @_;

    return $class->_api($scfg, %opts)->snapshot_rollback($volume, $snapshot, %opts);
}

# A clone here is a snapshot given a volume-shaped name. MSA snapshots are
# writable and mappable, so this is the array's thin clone: no data is copied.
sub _array_clone {
    my ($class, $scfg, $storeid, $source, $target, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    die "Clone source '$source' does not exist on the array\n"
        unless $api->volume_get_by_name($source, %opts);

    $api->snapshot_create($source, $target, %opts);

    # The caller maps it immediately; a snapshot the array has not published
    # yet would fail that map and take the clone down with it.
    $class->_await_volume($scfg, $target, %opts);

    return $target;
}

# ---------------------------------------------------------------------------
# Hosts and mappings
# ---------------------------------------------------------------------------

sub _initiator_ids {
    my ($class, $scfg) = @_;

    if ($class->_is_fc($scfg)) {
        # The run-together WWPN form, which a Dell ME4024 accepted for
        # 'create host'. NOT VERIFIED on an MSA (spec 4.2, question 7).
        my $wwpns = get_fc_wwpns_raw(online_only => 1);
        die "No online FC HBA ports found on this node.\n" unless @$wwpns;
        return $wwpns;
    }

    return [ get_initiator_name() ];
}

# Everything that is this node: its data-path initiators, the FC ports that
# are down right now, and its IQN. An existing host object may list any of
# them, and none of them makes it somebody else's.
sub _own_initiators {
    my ($class, $want) = @_;

    my @ids = @$want;
    my $ports = eval { get_fc_wwpns_raw() } // [];
    my $iqn   = eval { get_initiator_name() };
    push @ids, @$ports;
    push @ids, $iqn if defined $iqn && length $iqn;

    return \@ids;
}

# The hosts on the array, other than $except, that hold any of $want: a list
# of [ name, the array's row, those of $want it holds ].
sub _hosts_holding {
    my ($class, $api, $want, $except, %opts) = @_;

    my @holders;
    for my $row (@{ $api->host_list(%opts) }) {
        my $name = $api->host_name($row) // next;
        next if lc($name) eq lc($except);
        my @held = grep { $api->host_has_initiator($row, $_) } @$want;
        push @holders, [ $name, $row, \@held ] if @held;
    }

    return \@holders;
}

# The host object this node already is, or undef when it is none.
#
# "An initiator can be a member of only one host" (HPE's Storage Management
# Guide), and on an array that is already in use the node usually IS a host,
# built by whoever zoned the fabric, with LUNs mapped to it. The first MSA
# this plugin met was one, and 'create host' was refused with -10388. Taking
# that host apart to please this plugin would take its LUNs away from a
# running node, so it is used as it is:
#
#   - 'per-node' mode, ONE host, whose initiators are all this node's: a
#     mapping to it reaches this node and nothing else. Recorded for this node
#     and published for the others (BlockBase::_publish_resolved_host). It is
#     never changed: no initiator is added to it, and none removed;
#   - anything else is refused, naming the host and the way out. A host that
#     also holds an initiator this node does not have would give every VM disk
#     to whatever that initiator belongs to.
sub _existing_host {
    my ($class, $scfg, $storeid, $api, $generated, $want, %opts) = @_;

    my $holders = $class->_hosts_holding($api, $want, $generated, %opts);
    return undef unless @$holders;

    my $names  = join(', ', map { "'$_->[0]'" } @$holders);
    my $shared = $class->_host_mode($scfg) eq 'shared';

    my $careful = "Do not delete a host object that is in use: its volumes"
        . " would disappear from the servers using them.";

    die "This node's initiator(s) are already in host object(s) $names on the"
      . " array, and an initiator can be in only one. In 'hpe-host-mode"
      . " shared' the whole cluster is one host object named '$generated'. If"
      . " $names already holds every node of this cluster and nothing else,"
      . " rename it to '$generated'; otherwise use 'hpe-host-mode per-node'."
      . " $careful\n" if $shared;

    die "This node's initiators are spread over several host objects on the"
      . " array: " . join('; ', map { "'$_->[0]' has "
                                    . join(', ', @{ $_->[2] }) } @$holders)
      . ". A node has to be one host object: put them together on the array"
      . " before adding this storage. $careful\n" if @$holders > 1;

    my ($name, $row) = @{ $holders->[0] };
    my $members = $api->host_initiators($row);

    die "This node's initiator(s) are already in host '$name' on the array,"
      . " and what else is in that host could not be read with certainty, so it"
      . " is not used. Rename it to '$generated' if it holds this node's"
      . " initiators and no others, and please report the output of 'show"
      . " host-groups'. $careful\n" unless $members;

    my %own   = map { $_ => 1 } grep { defined }
        map { $api->normalize_initiator($_) } @{ $class->_own_initiators($want) };
    my @extra = grep { !$own{$_} } @$members;

    die "This node's initiator(s) are already in host '$name' on the array,"
      . " which also holds " . join(', ', @extra) . ". This node does not have"
      . " those, and a volume mapped to '$name' would be given to whatever"
      . " does. Give each node a host object of its own on the array. If"
      . " '$name' is meant to be this whole cluster, and holds nothing else,"
      . " rename it to '" . $class->naming->encode_host_name($class->_cluster_name($scfg), undef)
      . "' and use 'hpe-host-mode shared'. $careful\n" if @extra;

    # The name goes into a file the other nodes read, and into commands.
    die "This node's initiators are already in host '$name' on the array, and"
      . " that host holds nothing else, but its name has characters this"
      . " plugin does not use in a command. Rename it on the array to letters,"
      . " digits, '.', '_' and '-', for example '$generated'. $careful\n"
        unless $name =~ /\A[A-Za-z0-9][A-Za-z0-9._\-]{0,31}\z/;

    my $recorded = $class->_resolved_host_name($storeid);
    unless (defined $recorded && $recorded eq $name) {
        # Everything that maps asks _host_name, which reads this record. Going
        # on without it would map to a host that does not exist.
        die "Storage '$storeid': could not record that this node is host"
          . " '$name' on the array: $!\n"
            unless $class->_record_resolved_host($storeid, $name);

        $class->_warn_once($storeid, 'host-adopted',
            "Storage '$storeid': this node's initiators are already in host"
          . " '$name' on the array, which holds nothing else. Volumes are"
          . " mapped to it instead of creating '$generated'. The host itself"
          . " is not changed.");
    }
    $class->_publish_resolved_host($storeid, $name);

    my %have    = map { $_ => 1 } @$members;
    my @missing = grep { !$have{ $api->normalize_initiator($_) // '' } } @$want;
    $class->_warn_once($storeid, 'host-adopted-missing',
        "Storage '$storeid': host '$name' on the array does not hold this"
      . " node's " . join(', ', @missing) . ", so there are no paths through"
      . " it. This plugin did not create '$name' and does not change it: add"
      . " the initiator to it on the array.") if @missing;

    return $name;
}

sub _array_ensure_host {
    my ($class, $scfg, $storeid, %opts) = @_;

    my $api  = $class->_api($scfg, %opts);
    my $name = $class->_generated_host_name($scfg);
    my $want = $class->_initiator_ids($scfg);

    my $host = eval { $api->host_get_by_name($name, %opts) };

    unless ($host) {
        my $existing = $class->_existing_host($scfg, $storeid, $api, $name, $want, %opts);
        return $existing if defined $existing;

        my $existed = eval { $api->host_create_or_exists($name, $want, %opts) };
        my $err = $@;
        if ($err) {
            my $code = $api->last_return_code;
            die "Failed to create host '$name' on the array: it says an"
              . " initiator of this node is already in another host object, and"
              . " 'show host-groups' did not show this plugin which one. Look"
              . " for " . join(', ', @$want) . " in the MSA's web interface. If"
              . " that host holds this node's initiators and no others, rename"
              . " it to '$name'. Do not delete a host object that is in use:"
              . " its volumes would disappear from the servers using them.\n"
              . "  Array error: $err"
                if defined $code
                    && $code == PVE::Storage::Custom::HPE::MSA::API::RC_INITIATOR_IN_HOST();
            die "Failed to create host '$name' on the array: $err\n";
        }

        if ($existed) {
            $class->_settle_own_host($storeid, $name);
            return $name;
        }

        # The array refused because it already has this host, but the lookup
        # above did not find it. Mapping a volume to a host belonging to
        # another node is how two nodes end up writing to one disk, so the
        # only safe way on is to attach THIS node's initiators to it and have
        # the array accept that.
        $host = eval { $api->host_get_by_name($name, %opts) };
        unless ($host) {
            eval { $api->host_add_initiators($name, $want, %opts) };
            my $add_err = $@;
            die "The array already has a host named '$name', but this plugin"
              . " cannot read it back from 'show host-groups' and could not"
              . " attach this node's initiator(s) to it either. Check in the"
              . " MSA's web interface whether '$name' belongs to another node,"
              . " and please report this array's firmware version.\n"
              . "  Array error: $add_err"
                if $add_err;

            $class->_warn_once($storeid, 'host-unreadable',
                "Storage '$storeid': the array has host '$name' but does not"
              . " report it in 'show host-groups'. This node's initiator(s)"
              . " were attached to it, so mapping will work; please report"
              . " this array's firmware version.");

            $class->_settle_own_host($storeid, $name);
            return $name;
        }
    }

    # A reinstalled node, or one that gained an HBA port, has initiators the
    # host object does not know about yet.
    my @missing = grep { !$api->host_has_initiator($host, $_) } @$want;
    if (@missing) {
        eval { $api->host_add_initiators($name, \@missing, %opts) };
        if (my $err = $@) {
            my $holders = eval { $class->_hosts_holding($api, \@missing, $name, %opts) } // [];
            my $where = @$holders
                ? "The array has them in another host: "
                  . join('; ', map { join(', ', @{ $_->[2] }) . " in '$_->[0]'" } @$holders)
                : "They are most likely attached to another host on the array";
            die "Failed to attach this node's initiator(s) to host '$name': "
              . join(', ', @missing) . ". $where.\n  Array error: $err";
        }
    }

    # A host renamed to this plugin's name by hand may hold more than this
    # node. In per-node mode that is worth saying: every volume mapped to this
    # node is visible to those as well.
    if ($class->_host_mode($scfg) eq 'per-node') {
        my %own = map { $_ => 1 } grep { defined }
            map { $api->normalize_initiator($_) } @{ $class->_own_initiators($want) };
        my @extra = grep { !$own{$_} } @{ $api->host_initiators($host) // [] };
        $class->_warn_once($storeid, 'host-extra',
            "Storage '$storeid': host '$name' on the array also holds "
          . join(', ', @extra) . ", which this node does not have. Every volume"
          . " mapped to this node is visible to them too. This plugin never"
          . " removes an initiator: if they are a replaced HBA or a reinstalled"
          . " node's old name, remove them on the array.") if @extra;
    }

    $class->_settle_own_host($storeid, $name);
    return $name;
}

# This node is the host with this plugin's own name - perhaps because the one
# it used before was renamed to it. A record of another name would keep every
# mapping going there.
sub _settle_own_host {
    my ($class, $storeid, $name) = @_;

    my $recorded = $class->_resolved_host_name($storeid);
    return 1 if !defined $recorded || $recorded eq $name;

    $class->_forget_resolved_host($storeid);
    $class->_unpublish_resolved_host($storeid);

    return 1;
}

sub _array_list_hosts {
    my ($class, $scfg, $prefix, %opts) = @_;

    my $api   = $class->_api($scfg, %opts);
    my $hosts = eval { $api->host_list(%opts) } // [];

    my @out;
    for my $host (@$hosts) {
        my $name = $api->host_name($host) // next;
        next if defined $prefix && length $prefix && index($name, $prefix) != 0;
        push @out, { name => $name };
    }

    return \@out;
}

sub _array_map_to_host {
    my ($class, $scfg, $name, $host, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    return 1 if $api->is_mapped_to_any($name,
        $class->_mapping_identities($scfg, $host), %opts);

    # This node's initiators when $host is this node, and none otherwise: see
    # next_free_lun.
    my (undef, @initiators) = @{ $class->_mapping_identities($scfg, $host) };

    return $api->volume_map($name, $host,
        lun_base => $scfg->{'msa-lun-id-base'} // 1,
        initiators => \@initiators, %opts);
}

sub _array_unmap_from_host {
    my ($class, $scfg, $name, $host, %opts) = @_;

    my $api = $class->_api($scfg, %opts);

    return 1 unless $api->volume_get_by_name($name, %opts);

    # Every row that is this host — by its name, or by this node's own
    # initiators when $host is this node — is unmapped in the form the array
    # reported it: '<host>.*' for a host, the bare id for an initiator an
    # operator mapped directly. $host itself may be an initiator id, which
    # is what _array_mapped_hosts returns for a row without a host nickname.
    my %want = map { $_ => 1 } grep { defined && length }
        @{ $class->_mapping_identities($scfg, $host) };

    my %seen;
    my @targets = grep { defined && !$seen{$_}++ }
        map  { $_->{target} }
        grep { my $m = $_; grep { $want{$_} } @{ $m->{names} // [] } }
        @{ $api->volume_mappings($name, %opts) };

    return 1 unless @targets;

    $api->volume_unmap($name, $host, target => $_, %opts) for @targets;

    return 1;
}

# A mapping row names the host as '<host>.*' in its nickname, or only an
# initiator id. So "is this volume mapped to this node" looks for the host
# name OR any of this node's own initiator ids among the rows.
#
# This node's initiators, and only when the host asked about IS this node's.
# _map_to_all_hosts asks the same question about every other node's host, and
# with this node's initiators always added, a volume mapped here read as
# mapped THERE: the other node never got its mapping, and a live migration
# would arrive at a node that cannot see the disk (t/10-msa-plugin.t, 0.4.0).
sub _mapping_identities {
    my ($class, $scfg, $host) = @_;

    my @identities = ($host);

    my $mine = eval { $class->_host_name($scfg) };
    if (defined $mine && defined $host && $host eq $mine) {
        my $initiators = eval { $class->_initiator_ids($scfg) } // [];
        push @identities, @$initiators;
    }

    return \@identities;
}

sub _array_is_mapped {
    my ($class, $scfg, $name, $host, %opts) = @_;

    return $class->_api($scfg, %opts)->is_mapped_to_any(
        $name, $class->_mapping_identities($scfg, $host), %opts);
}

sub _array_mapped_hosts {
    my ($class, $scfg, $name, %opts) = @_;

    my $api = $class->_api($scfg, %opts);
    return [] unless $api->volume_get_by_name($name, %opts);

    my %seen;
    my @hosts;
    for my $mapping (@{ $api->volume_mappings($name, %opts) }) {
        my $host = $mapping->{host} // next;
        push @hosts, $host unless $seen{$host}++;
    }

    return \@hosts;
}

sub _array_get_portals {
    my ($class, $scfg, %opts) = @_;

    return $class->_api($scfg, %opts)->iscsi_portals(%opts);
}

1;

__END__

=head1 NAME

PVE::Storage::Custom::HPEMSAPlugin - HPE MSA storage plugin for Proxmox VE

=head1 SYNOPSIS

    pvesm add hpemsa msa1 \
        --hpe-portal 192.168.1.60,192.168.1.61 \
        --hpe-username manage \
        --hpe-password 'SecurePassword' \
        --hpe-protocol iscsi \
        --msa-pool A \
        --content images,rootdir \
        --shared 1

=head1 DESCRIPTION

Covers the HPE MSA 2070/2072, and is expected to work on the 2060/2062/1060.
Fibre Channel and iSCSI; SAS is not implemented.

A linked clone on this family is a snapshot with a volume-shaped name: MSA
snapshots are writable and mappable, so no data is copied. Every name fits in
24 bytes, the MSA 2070's limit for a snapshot.

=head1 STATUS

Not verified against hardware. Everything array-facing follows the HPE MSA
2070/2072 CLI Reference Guide; see docs/TESTING.md.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut

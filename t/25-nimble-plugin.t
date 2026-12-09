#!/usr/bin/perl
# HPENimblePlugin, one flow at a time, against a stub of Nimble::API.
#
# The stub replaces the methods that reach the array and keeps the real
# client's row readers (volume_size, volume_num_connections, volume_wwid,
# normalize_wwpn, ...), so what the plugin reads out of a row is read the
# way it will be read from an array. Every call the plugin makes is
# recorded, and the ORDER is what most of this file asserts: NimbleOS
# requires a volume to be offline before a delete or a restore, refuses to
# take it offline while an initiator is connected, and the only safe
# sequence is unmap everywhere -> the array counts 0 connections -> offline
# (never forced) -> act -> back online on a refusal (spec 13.5, 13.7).
#
# The same flows over HTTPS, against the refusing fake group, are
# t/26-nimble-lifecycle.t.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Test::More;
use File::Temp ();

our $CLOCK_OFFSET = 0;
our $FAST_CLOCK   = 1;

BEGIN {
    eval { require PVE::Storage::Plugin; 1 }
        or plan skip_all => 'PVE::Storage::Plugin is not available (not a Proxmox VE node)';
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';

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

    # The connection wait and _await_volume poll with sleep(1). A virtual
    # clock lets "never reaches 0" be tested without waiting 30 seconds.
    no warnings 'once';
    *CORE::GLOBAL::time  = sub () { CORE::time() + $main::CLOCK_OFFSET };
    *CORE::GLOBAL::sleep = sub (;$) {
        my $n = @_ ? $_[0] : 0;
        if ($main::FAST_CLOCK) { $main::CLOCK_OFFSET += $n; return $n }
        return CORE::sleep($n);
    };
}

use PVE::Storage::Custom::HPENimblePlugin;
use PVE::Storage::Custom::HPE::Nimble::API;
use PVE::Storage::Custom::HPE::Nimble::Naming;

my $P = 'PVE::Storage::Custom::HPENimblePlugin';
my $N = 'PVE::Storage::Custom::HPE::Nimble::Naming';
my $B = 'PVE::Storage::Custom::HPE::Common::BlockBase';

sub block {
    my ($code) = @_;
    my (undef, undef, $line) = caller;
    return if eval { $code->(); 1 };
    my $err = $@;
    fail("the checks starting at line $line ran to the end without dying");
    diag($err);
    return;
}

# ---------------------------------------------------------------------------
# The stub array
# ---------------------------------------------------------------------------

package StubNimble {
    use parent -norequire, 'PVE::Storage::Custom::HPE::Nimble::API';

    my $SEQ = 0;

    sub new {
        my ($class) = @_;
        return bless {
            vols => {}, snaps => {}, maps => {}, igroups => [], calls => [],
            fail => {}, folders => [], policies => {},
            group => {
                name => 'g', version => '6.1.2.0', group_target_enabled => 1,
                group_target_name => 'iqn.2007-11.com.nimblestorage:g',
                iscsi_enabled => 1, fc_enabled => 1, unique_name_enabled => 0,
                autoclean_unmanaged_snapshots_enabled => 1, group_snapshot_ttl => 24,
            },
        }, $class;
    }

    sub call {
        my ($self, $what, @args) = @_;
        push @{ $self->{calls} }, join(' ', $what, map { defined $_ ? $_ : 'undef' } @args);
        if (defined(my $f = $self->{fail}{$what})) {
            die(ref($f) eq 'CODE' ? $f->($self, @args) : "$f\n")
                if ref($f) ne 'CODE' || $f->($self, @args);
        }
        return;
    }

    sub calls { return @{ $_[0]{calls} } }
    sub clear { $_[0]{calls} = [] }

    sub add_volume {
        my ($self, $name, %f) = @_;
        $self->{vols}{$name} = {
            id => sprintf('06%040d', ++$SEQ), name => $name, size => 1024,
            serial_number => sprintf('%032x', $SEQ), online => JSON::true,
            num_connections => 0, iscsi_target_scope => 'group',
            creation_time => 1700000000 + $SEQ, num_snaps => 0, %f,
        };
        $self->{snaps}{$name} //= [];
        $self->{maps}{$name}  //= [];
        return $self->{vols}{$name};
    }

    sub add_snapshot {
        my ($self, $vol, $name) = @_;
        push @{ $self->{snaps}{$vol} }, {
            id => sprintf('04%040d', ++$SEQ), name => $name, vol_name => $vol,
            vol_id => $self->{vols}{$vol}{id}, creation_time => 1700000000 + $SEQ,
        };
        $self->{vols}{$vol}{num_snaps} = scalar @{ $self->{snaps}{$vol} };
        return;
    }

    sub add_map {
        my ($self, $vol, $host, %f) = @_;
        push @{ $self->{maps}{$vol} }, {
            id => sprintf('0d%040d', ++$SEQ), target => sprintf('0d%040d', $SEQ),
            host => $host, names => [ grep { defined } $host ], snapshot => 0,
            everyone => defined($host) ? 0 : 1, %f,
        };
        return;
    }

    # --- group and pool ---
    sub system_get     { my $s = shift; $s->call('system_get'); return { name => 'g' } }
    sub group_settings { my $s = shift; $s->call('group_settings'); return { %{ $s->{group} } } }
    sub get_managed_capacity {
        my ($s, %o) = @_;
        $s->call('get_managed_capacity', $o{pool});
        return (100, 40, 60);
    }
    sub pool_get_by_name {
        my ($s, $n) = @_;
        $s->call('pool_get_by_name', $n);
        return $n eq 'default' ? { id => '0a' . '1' x 40, name => $n } : undef;
    }
    sub folder_get {
        my ($s, $n, $pool) = @_;
        $s->call('folder_get', $n, $pool);
        my ($f) = grep { $_->{name} eq $n && $_->{pool_id} eq $pool } @{ $s->{folders} };
        return $f;
    }
    sub perfpolicy_get_by_name {
        my ($s, $n) = @_;
        $s->call('perfpolicy_get_by_name', $n);
        return $s->{policies}{$n};
    }

    # --- volumes ---
    sub volume_get_by_name {
        my ($s, $n) = @_;
        $s->call('volume_get_by_name', $n);
        my $v = $s->{vols}{$n} or return undef;
        my %row = %$v;
        $row{num_connections} = $v->{num_connections}->($s) if ref($v->{num_connections}) eq 'CODE';
        delete $row{num_connections} if exists $v->{num_connections} && !defined $v->{num_connections};
        return \%row;
    }
    sub volume_list {
        my ($s, $prefix) = @_;
        $s->call('volume_list', $prefix);
        return [ map { { %{ $s->{vols}{$_} } } } grep { index($_, $prefix // '') == 0 } sort keys %{ $s->{vols} } ];
    }
    sub volume_create {
        my ($s, $n, $size, %o) = @_;
        $s->call('volume_create', $n, map { "$_=" . ($o{$_} // 'undef') }
            grep { !/^(?:storeid|status)\z/ } sort keys %o);
        $s->{last_create} = { %o };
        return $s->add_volume($n, size => int(($size + 1048575) / 1048576),
            iscsi_target_scope => $o{iscsi_target_scope} // 'volume');
    }
    sub volume_delete {
        my ($s, $n) = @_;
        $s->call('volume_delete', $n);
        my $v = $s->{vols}{$n} or return 1;
        die "FAKE_vol_online: the volume must be offline\n" if $v->{online};
        delete $s->{vols}{$n};
        delete $s->{snaps}{$n};
        delete $s->{maps}{$n};
        return 1;
    }
    sub volume_set_online {
        my ($s, $n, $on, %o) = @_;
        $s->call('volume_set_online', $n, $on ? 1 : 0, ($o{force} ? 'FORCE' : ()));
        my $v = $s->{vols}{$n} or die "no such volume '$n'\n";
        my $c = ref($v->{num_connections}) eq 'CODE' ? $v->{num_connections}->($s) : $v->{num_connections};
        die "SM_vol_has_connections\n" if !$on && $c;
        $v->{online} = $on ? JSON::true : JSON::false;
        return 1;
    }
    sub volume_expand {
        my ($s, $n, $size, %o) = @_;
        $s->call('volume_expand', $n, $size, "current=" . ($o{current_size} // 'undef'));
        return 1;
    }
    sub volume_rename {
        my ($s, $from, $to) = @_;
        $s->call('volume_rename', $from, $to);
        $s->{vols}{$to} = delete $s->{vols}{$from};
        $s->{vols}{$to}{name} = $to;
        return 1;
    }

    # --- snapshots ---
    sub snapshot_list {
        my ($s, %o) = @_;
        my $vol = $o{volume} // $o{volume_row}{name};
        $s->call('snapshot_list', $vol);
        return [ map { { %$_ } } @{ $s->{snaps}{$vol} // [] } ];
    }
    sub snapshot_get_by_name {
        my ($s, $vol, $name) = @_;
        $s->call('snapshot_get_by_name', $vol, $name);
        my ($snap) = grep { $_->{name} eq $name } @{ $s->{snaps}{$vol} // [] };
        return $snap ? { %$snap } : undef;
    }
    sub snapshot_create {
        my ($s, $vol, $name, %o) = @_;
        $s->call('snapshot_create', $vol, $name, 'never_expire=' . ($o{never_expire} // 0));
        $s->add_snapshot($vol, $name);
        return { name => $name, expiry_after_refused => $s->{expiry_refused} ? 1 : 0 };
    }
    sub snapshot_delete {
        my ($s, $vol, $name) = @_;
        $s->call('snapshot_delete', $vol, $name);
        die "SM_snap_has_clone\n"
            if grep { ($_->{base_snap_name} // '') eq $name } values %{ $s->{vols} };
        $s->{snaps}{$vol} = [ grep { $_->{name} ne $name } @{ $s->{snaps}{$vol} // [] } ];
        return 1;
    }
    sub snapshot_rollback {
        my ($s, $vol, $name) = @_;
        $s->call('snapshot_rollback', $vol, $name);
        die "SM_err_vol_not_offline_on_restore\n" if $s->{vols}{$vol}{online};
        $s->{vols}{$vol}{restored_from} = $name;
        return 1;
    }
    sub volume_clone {
        my ($s, $vol, $snap, $target, %o) = @_;
        $s->call('volume_clone', $vol, $snap, $target);
        my $parent = $s->{vols}{$vol} or die "no such volume\n";
        $s->add_volume($target, size => $parent->{size},
            iscsi_target_scope => $parent->{iscsi_target_scope},
            base_snap_name => $snap, parent_vol_name => $vol);
        # A NimbleOS clone INHERITS its parent's ACRs unless inherit_acl is
        # false - and this stub keeps them when told to, so the plugin's own
        # removal is what is tested.
        if ($s->{clone_inherits}) {
            $s->add_map($target, $_->{host}) for @{ $s->{maps}{$vol} };
        }
        return { row => { %{ $s->{vols}{$target} } },
                 inherit_acl_refused => $s->{clone_inherits} ? 1 : 0 };
    }

    # --- mappings and igroups ---
    sub volume_mappings {
        my ($s, $vol) = @_;
        $s->call('volume_mappings', $vol);
        return [ map { { %$_ } } @{ $s->{maps}{$vol} // [] } ];
    }
    sub volume_remove_mappings {
        my ($s, $vol) = @_;
        $s->call('volume_remove_mappings', $vol);
        my $n = scalar @{ $s->{maps}{$vol} // [] };
        $s->{maps}{$vol} = [] unless $s->{sticky_acrs};
        return $n;
    }
    sub is_mapped {
        my ($s, $vol, $host) = @_;
        $s->call('is_mapped', $vol, $host);
        return (grep { ($_->{host} // '') eq $host } @{ $s->{maps}{$vol} // [] }) ? 1 : 0;
    }
    sub volume_map {
        my ($s, $vol, $host, %o) = @_;
        $s->call('volume_map', $vol, $host, 'protocol=' . ($o{protocol} // 'undef'),
            'gst=' . ($o{require_group_scope} ? 1 : 0));
        my $v = $s->{vols}{$vol} or die "no such volume\n";
        die "volume '$vol' is exported under a volume-scoped iSCSI target\n"
            if $o{require_group_scope} && ($v->{iscsi_target_scope} // '') ne 'group';
        $s->add_map($vol, $host);
        return 7;
    }
    sub volume_unmap {
        my ($s, $vol, $host, %o) = @_;
        $s->call('volume_unmap', $vol, $host // 'undef', 'target=' . ($o{target} // 'undef'));
        $s->{maps}{$vol} = [ grep {
            defined $o{target} ? $_->{target} ne $o{target} : ($_->{host} // '') ne $host
        } @{ $s->{maps}{$vol} // [] } ];
        # The array's connection count drops once nothing grants the volume.
        my $v = $s->{vols}{$vol};
        $v->{num_connections} = 0 if $v && !@{ $s->{maps}{$vol} }
            && !ref($v->{num_connections}) && defined $v->{num_connections}
            && !$s->{connections_stay};
        return 1;
    }
    sub host_list { my $s = shift; $s->call('host_list'); return [ map { { %$_ } } @{ $s->{igroups} } ] }
    sub host_create {
        my ($s, $name, $inits, %o) = @_;
        $s->call('host_create', $name, "protocol=$o{protocol}", @$inits);
        push @{ $s->{igroups} }, {
            id => sprintf('02%040d', ++$SEQ), name => $name, access_protocol => $o{protocol},
            iscsi_initiators => [ map { { iqn => $_ } } grep { /^iqn\./ } @$inits ],
            fc_initiators    => [ map { { wwpn => $_ } } grep { !/^iqn\./ } @$inits ],
        };
        return 1;
    }
    sub host_add_initiators {
        my ($s, $row, $inits, %o) = @_;
        $s->call('host_add_initiators', $row->{name}, @$inits);
        my ($g) = grep { $_->{name} eq $row->{name} } @{ $s->{igroups} };
        push @{ $g->{iscsi_initiators} }, map { { iqn => $_ } } @$inits;
        return 1;
    }
    sub iscsi_portals {
        my ($s, %o) = @_;
        $s->call('iscsi_portals', 'subnet=' . ($o{subnet} // 'undef'),
            'held=' . (ref($o{settings}) eq 'HASH' ? 1 : 0));
        return defined $o{subnet} && $o{subnet} eq 'none' ? []
             : [ { portal => '192.0.2.21:3260', iqn => $s->{group}{group_target_name} } ];
    }
}

package main;

my $IQN = 'iqn.1993-08.org.debian:01:node1';
my $A;   # the stub array of the current block

no warnings 'redefine', 'once';
*PVE::Storage::Custom::HPENimblePlugin::_api = sub { $A };
*PVE::Storage::Custom::HPENimblePlugin::_password = sub { 'x' };
*PVE::Storage::Custom::HPENimblePlugin::_initiator_ids = sub { [ $IQN ] };
*PVE::Storage::Custom::HPENimblePlugin::_connection_wait = sub { 5 };

# The node's devices: none, unless a block puts one there.
our %DEV;   # wwid => device
our $IN_USE = 0;
our @DEVICE_LOG;
for my $ns ($B, $P) {
    no strict 'refs';
    *{"${ns}::get_device_by_wwid"}   = sub { $DEV{ $_[0] } };
    *{"${ns}::get_multipath_device"} = sub { $DEV{ $_[0] } };
    *{"${ns}::get_multipath_slaves"} = sub { $_[0] ? ['/dev/sdx'] : [] };
    *{"${ns}::is_block_device"}      = sub { my $d = $_[0] // ''; scalar grep { $_ eq $d } values %DEV };
    *{"${ns}::device_matches_wwid"}  = sub { 1 };
    *{"${ns}::is_device_in_use"}     = sub { $IN_USE };
    *{"${ns}::cleanup_lun_devices"}  = sub { push @DEVICE_LOG, "cleanup $_[0]"; delete $DEV{ $_[0] }; 1 };
    *{"${ns}::remove_scsi_device"}   = sub { push @DEVICE_LOG, "remove $_[0]"; 1 };
}
*PVE::Storage::Custom::HPE::Common::BlockBase::_spawn_background_reaper = sub { 1 };
# An adopted initiator group is published to the CLUSTER filesystem, under
# /etc/pve/priv/storage. A test must never write there: an earlier draft of
# this file did, on the node that ran it. Kept in memory instead, and
# _published_host_file is pointed at the test directory as a second belt.
our %PUBLISHED;
*PVE::Storage::Custom::HPE::Common::BlockBase::_publish_resolved_host =
    sub { $PUBLISHED{ $_[1] } = $_[2]; 1 };
*PVE::Storage::Custom::HPE::Common::BlockBase::_unpublish_resolved_host =
    sub { delete $PUBLISHED{ $_[1] }; return };
*PVE::Storage::Custom::HPE::Common::BlockBase::_published_hosts =
    sub { [ grep { defined } $PUBLISHED{ $_[1] } ] };
*PVE::Storage::Custom::HPE::Common::BlockBase::_published_host_file =
    sub { "$ENV{PVE_HPE_RUN_DIR}/published-$_[1]" };
*PVE::Storage::Custom::HPE::Common::BlockBase::_ensure_multipath_config = sub { push @DEVICE_LOG, 'multipath-config'; 1 };
*PVE::Storage::Custom::HPE::Common::BlockBase::_ensure_host_throttled = sub { push @DEVICE_LOG, 'ensure-host'; 1 };
*PVE::Storage::Custom::HPE::Common::BlockBase::get_sessions = sub { [] };
*PVE::Storage::Custom::HPE::Common::BlockBase::is_portal_logged_in = sub { 1 };
*PVE::Storage::Custom::HPE::Common::BlockBase::is_fc_available = sub { 1 };
*PVE::Storage::Custom::HPE::Common::BlockBase::get_fc_targets = sub { [ { is_target => 1, port_state => 'Online' } ] };
*PVE::Storage::Custom::HPE::Common::BlockBase::_should_rescan = sub { 0 };
*PVE::Tools::run_command = sub { 1 };
use warnings 'redefine';

my @WARN;
$SIG{__WARN__} = sub { push @WARN, $_[0] };

my $ST   = 'nim1';
my $SCFG = {
    'hpe-portal' => '192.0.2.50', 'hpe-username' => 'admin',
    'hpe-protocol' => 'iscsi', 'hpe-cluster-name' => 'c1',
    'nimble-pool' => 'default',
};
my $VOL  = $N->encode_volume_name($ST, 100, 0);
my $SNAP = $N->encode_snapshot_name($VOL, 'before');
my $HOST = $N->encode_host_name('c1', PVE::INotify::nodename());

sub fresh {
    $A = StubNimble->new;
    @DEVICE_LOG = ();
    @WARN = ();
    %DEV = ();
    $IN_USE = 0;
    return $A;
}

# Index of the first call matching $re, or -1.
sub at {
    my ($re) = @_;
    my @c = $A->calls;
    for my $i (0 .. $#c) { return $i if $c[$i] =~ $re }
    return -1;
}

# ---------------------------------------------------------------------------
# Registration, schema, multipath
# ---------------------------------------------------------------------------

block(sub {
    ok($P->isa($B), 'derived from the Common BlockBase');
    is($P->type, 'hpenimble', "storage type is 'hpenimble'");
    is($P->naming, $N, 'uses the Nimble naming');
    ok((grep { $_ eq 'hpenimble' } @PVE::Storage::Plugin::SHARED_STORAGE),
        'registered as shared storage');
    is($P->plugindata->{meta}{'display-name'}, 'HPE Alletra 5000/6000 (Nimble)',
        "PVE 9.3's dialog names the type as spec 13.10.2 does");

    my $props = $P->family_properties;
    is_deeply([ sort keys %$props ],
        [qw(nimble-folder nimble-perfpolicy nimble-pool nimble-subnet)],
        'four family options, all nimble-*');
    my $opts = $P->family_options;
    ok(!$opts->{'nimble-pool'}{optional} && $opts->{'nimble-pool'}{fixed},
        'nimble-pool is required and fixed');
    ok($opts->{'nimble-folder'}{optional} && $opts->{'nimble-folder'}{fixed},
        'nimble-folder is optional and fixed');
    is($P->supports_config_backup, 0, 'no config backup, and so no option for it');
});

block(sub {
    my $d = $P->multipath_defaults;
    is($d->{no_path_retry}, 30, 'no_path_retry 30 (spec 13.6.2)');
    is($d->{dev_loss_tmo}, 180, 'dev_loss_tmo 180');
    unlike(join(' ', values %$d), qr/\bqueue\b|infinity/, 'never queue, never infinity (rule 4)');
    ok(!exists $d->{hardware_handler}, 'hardware_handler is left to the kernel');
    is($P->multipath_family, 'nimble', "the device gate is Common::Multipath's nimble pair");
    like($P->_multipath_config_file, qr{/hpenimble\.conf\z}, 'drop-in hpenimble.conf');
    my $c = $P->_multipath_config_content;
    like($c, qr/vendor\s+"\^Nimble"/, 'vendor ^Nimble');
    like($c, qr/product\s+"\^Server"/, 'product ^Server');
    like($c, qr/path_selector\s+"service-time 0"/, 'path_selector quoted');
});

# ---------------------------------------------------------------------------
# Activation: the group is checked before anything on the node changes
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    ok(eval { $P->activate_storage($ST, $SCFG); 1 }, 'a group with GST activates')
        or diag($@);
    is_deeply(\@DEVICE_LOG, ['multipath-config', 'ensure-host'],
        '... and then writes the drop-in and registers the host');
    is(scalar(grep { /^system_get/ } $A->calls), 1, 'the group is read once per activation');
    ok((grep { /^iscsi_portals subnet=undef/ } $A->calls), 'portals from the API, no subnet filter');
    ok((grep { /^iscsi_portals .*held=1/ } $A->calls),
        '... handed the group the ping read, so the API does not read it again');

    for my $case (
        [ { unique_name_enabled => 1 }, qr/unique_name_enabled/, 'unique names' ],
        [ { group_target_enabled => 0 }, qr/group-scoped iSCSI target.*never/s, 'GST off' ],
        [ { group_target_enabled => undef }, qr/not reported/, 'GST not reported' ],
        [ { group_target_name => undef }, qr/no group_target_name/, 'no target name' ],
        [ { iscsi_enabled => 0 }, qr/iSCSI as disabled/, 'iSCSI disabled' ],
    ) {
        my ($set, $re, $what) = @$case;
        fresh();
        $A->{group}{$_} = $set->{$_} for keys %$set;
        ok(!eval { $P->activate_storage($ST, $SCFG); 1 }, "refused: $what");
        like($@, $re, '... naming the setting');
        is_deeply(\@DEVICE_LOG, [], '... before the drop-in or the host was touched');
        ok(!(grep { /^(?:host_|volume_)/ } $A->calls), '... and without changing the array');
    }

    fresh();
    $A->{group}{group_target_enabled} = 0;
    $A->{group}{fc_enabled} = 1;
    ok(eval { $P->activate_storage($ST, { %$SCFG, 'hpe-protocol' => 'fc' }); 1 },
        'Fibre Channel does not need the group-scoped target') or diag($@);

    fresh();
    $A->{group}{fc_enabled} = 0;
    ok(!eval { $P->activate_storage($ST, { %$SCFG, 'hpe-protocol' => 'fc' }); 1 },
        'Fibre Channel on a group that reports FC disabled is refused');

    fresh();
    ok(eval { $P->activate_storage($ST, { %$SCFG, 'nimble-subnet' => 'data1' }); 1 }, 'nimble-subnet');
    ok((grep { /^iscsi_portals subnet=data1/ } $A->calls), '... is passed as the subnet filter');
});

# ---------------------------------------------------------------------------
# status(): one call, never a per-volume lookup (rule 18)
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    $A->add_volume($VOL);
    my ($total, $free, $used, $active) = $P->status($ST, $SCFG);
    is($total, 100, 'capacity from the pool row');
    is_deeply([ $A->calls ], ['get_managed_capacity default'],
        'status() makes exactly one array call: the pool');
    ok(!(grep { /^volume_get_by_name|^volume_list/ } $A->calls),
        '... never volume_get_by_name, which reads every volume on a miss');
});

# ---------------------------------------------------------------------------
# Create
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    $P->_array_create_volume($SCFG, $ST, $VOL, 1024 ** 3, storeid => $ST);
    my ($c) = grep { /^volume_create/ } $A->calls;
    like($c, qr/iscsi_target_scope=group/, 'iSCSI: created under the group-scoped target');
    like($c, qr/pool_id=0a1{40}/, 'in the pool nimble-pool names, by id');
    like($c, qr/description=Proxmox VE storage nim1/, 'described as this storage');
    unlike($c, qr/folder_id|perfpolicy_id/, 'no folder or policy unless configured');

    fresh();
    $P->_array_create_volume({ %$SCFG, 'hpe-protocol' => 'fc' }, $ST, $VOL, 1024 ** 3, storeid => $ST);
    unlike(join("\n", $A->calls), qr/iscsi_target_scope/, 'FC: no iSCSI scope sent');

    fresh();
    push @{ $A->{folders} }, { id => '2f' . '9' x 40, name => 'pve', pool_id => '0a' . '2' x 40 },
                             { id => '2f' . '1' x 40, name => 'pve', pool_id => '0a' . '1' x 40 };
    $A->{policies}{fast} = { id => '03' . '1' x 40, name => 'fast' };
    $P->_array_create_volume({ %$SCFG, 'nimble-folder' => 'pve', 'nimble-perfpolicy' => 'fast' },
        $ST, $VOL, 1024 ** 3, storeid => $ST);
    like(join("\n", $A->calls), qr/folder_id=2f1{40}/,
        "the folder of THIS pool, not another pool's folder of the same name");
    like(join("\n", $A->calls), qr/perfpolicy_id=031{40}/, 'the performance policy by id');

    fresh();
    ok(!eval { $P->_array_create_volume({ %$SCFG, 'nimble-folder' => 'nope' },
        "$VOL-x", 1024 ** 3, storeid => 'other'); 1 }, 'a missing folder refuses the create');
    like($@, qr/Folder 'nope'.*does not exist in pool 'default'/, '... naming it and the pool');
    ok(!(grep { /^volume_create/ } $A->calls), '... before anything is created');

    fresh();
    ok(!eval { $P->_array_create_volume({ %$SCFG, 'nimble-pool' => 'nope' },
        $VOL, 1024 ** 3, storeid => 'other2'); 1 }, 'a missing pool refuses the create');
    like($@, qr/Pool 'nope'/, '... naming it');
});

# ---------------------------------------------------------------------------
# Mapping
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    $A->add_volume($VOL);
    $P->_array_map_to_host($SCFG, $VOL, $HOST, storeid => $ST);
    my ($m) = grep { /^volume_map/ } $A->calls;
    like($m, qr/protocol=iscsi/, 'mapped for the storage protocol');
    like($m, qr/gst=1/, 'iSCSI: the volume must be exported under the group target');

    fresh();
    $A->add_volume($VOL, iscsi_target_scope => 'volume');
    ok(!eval { $P->_array_map_to_host($SCFG, $VOL, $HOST, storeid => $ST); 1 },
        'a volume under a volume-scoped target is never mapped');
    is_deeply($A->{maps}{$VOL}, [], '... and nothing was mapped');

    fresh();
    $A->add_volume($VOL, iscsi_target_scope => 'volume');
    ok(eval { $P->_array_map_to_host({ %$SCFG, 'hpe-protocol' => 'fc' }, $VOL, $HOST, storeid => $ST); 1 },
        'FC has no target scope to check') or diag($@);

    fresh();
    $A->add_volume('someone-elses-volume');
    ok(!eval { $P->_array_map_to_host($SCFG, 'someone-elses-volume', $HOST, storeid => $ST); 1 },
        "a volume this storage did not name is never mapped");

    fresh();
    $A->add_volume($VOL);
    $A->add_map($VOL, $HOST);
    $A->add_map($VOL, undef);
    my $hosts = $P->_array_mapped_hosts($SCFG, $VOL);
    is(scalar(@$hosts), 2, 'a record with no igroup is listed too, so a delete removes it');
    like($hosts->[1], qr/^acr:/, '... by its record id');
    $P->_array_unmap_from_host($SCFG, $VOL, $_) for @$hosts;
    is_deeply($A->{maps}{$VOL}, [], 'and both are removed');
});

# ---------------------------------------------------------------------------
# Delete: free_image's whole order, and _array_delete_volume's refusals
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    $A->add_volume($VOL, num_connections => 1);
    $A->add_map($VOL, $HOST);
    $A->add_snapshot($VOL, $SNAP);

    ok(eval { $P->free_image($ST, $SCFG, 'vm-100-disk-0', 0, 'raw'); 1 }, 'free_image deletes')
        or diag($@);
    ok(!$A->{vols}{$VOL}, '... the volume is gone');

    my $unmap   = at(qr/^volume_unmap \Q$VOL\E/);
    my $snapdel = at(qr/^snapshot_delete \Q$VOL\E \Q$SNAP\E/);
    my $offline = at(qr/^volume_set_online \Q$VOL\E 0/);
    my $delete  = at(qr/^volume_delete \Q$VOL\E/);
    cmp_ok($unmap, '>=', 0, 'it was unmapped');
    cmp_ok($unmap, '<', $offline, 'unmapped BEFORE it was taken offline');
    cmp_ok($snapdel, '<', $delete, "this plugin's snapshot purged before the delete");
    cmp_ok($offline, '<', $delete, 'offline BEFORE the delete: NimbleOS requires it');
    cmp_ok($unmap, '<', $delete, 'and never deleted while mapped (rule 13)');
    ok(!(grep { /FORCE/ } $A->calls), 'never with force');
});

block(sub {
    # The array cannot say how many initiators are connected.
    fresh();
    $A->add_volume($VOL, num_connections => undef);
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'num_connections absent: refused');
    like($@, qr/does not report how many initiators/, '... saying it cannot be established');
    ok(!(grep { /^volume_set_online|^volume_delete/ } $A->calls),
        '... and the volume was neither taken offline nor deleted (rule 20a)');
    ok($A->{vols}{$VOL}{online}, '... it is still online');

    # Connections that never drop.
    fresh();
    $A->add_volume($VOL, num_connections => 2);
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'connections that stay: refused');
    like($@, qr/still counts 2 connection/, '... naming the count');
    like($@, qr/never forces/, '... and that nothing is forced');
    ok(!(grep { /^volume_set_online|^volume_delete/ } $A->calls), '... nothing was changed');

    # Connections that drop while it waits.
    fresh();
    my $polls = 0;
    $A->add_volume($VOL, num_connections => sub { $polls++ < 3 ? 1 : 0 });
    ok(eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 },
        'connections that drop within the wait: deleted') or diag($@);

    # Still mapped after the unmap pass.
    fresh();
    $A->add_volume($VOL);
    $A->add_map($VOL, 'operator-group');
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'a remaining mapping refuses the delete');
    like($@, qr/still mapped \(operator-group\)/, '... naming it');
    ok(!(grep { /^volume_set_online|^volume_delete/ } $A->calls), '... nothing was changed');

    # A snapshot this plugin did not make.
    fresh();
    $A->add_volume($VOL);
    $A->add_snapshot($VOL, 'operator-snap');
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 },
        "a snapshot that is not this plugin's refuses the delete");
    like($@, qr/operator-snap/, '... naming it');
    ok($A->{vols}{$VOL}, '... the volume is still there');

    # Absent is a completed delete.
    fresh();
    ok(eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'an absent volume is deleted');
    ok(!(grep { /^volume_set_online|^volume_delete/ } $A->calls), '... with nothing sent');

    # Could not ask is not absent (rule 21a).
    fresh();
    $A->{fail}{volume_get_by_name} = 'connection refused';
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'an unreachable array is not "absent"');
});

block(sub {
    # The array refuses the delete: the volume goes back online.
    fresh();
    $A->add_volume($VOL);
    $A->{fail}{volume_delete} = 'SM_vol_has_clone: Volume has clones';
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'a refused delete fails');
    my $err = $@;
    like($err, qr/refused to delete volume/, '... saying the array refused');
    like($err, qr/set back online/, '... and that the volume was set back online');
    like($err, qr/SM_vol_has_clone/, "... quoting the array's answer");
    ok($A->{vols}{$VOL}{online}, 'the volume IS online again');
    cmp_ok(at(qr/^volume_set_online \Q$VOL\E 1/), '>', at(qr/^volume_delete/),
        '... set online after the refusal');

    # ... and when even that fails, the message says it is offline.
    fresh();
    $A->add_volume($VOL);
    $A->{fail}{volume_delete} = 'SM_vol_has_clone';
    $A->{fail}{volume_set_online} = sub { $_[2] ? 'still busy' : 0 };
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'both refused');
    like($@, qr/could NOT be set back online and is OFFLINE/, '... and the message says so');

    # The offline itself refused: nothing deleted, still online.
    fresh();
    $A->add_volume($VOL);
    $A->{fail}{volume_set_online} = 'SM_vol_has_connections';
    ok(!eval { $P->_array_delete_volume($SCFG, $ST, $VOL); 1 }, 'a refused offline fails the delete');
    like($@, qr/refused to take it offline.*still online/s, '... and says it is still online');
    ok(!(grep { /^volume_delete/ } $A->calls), '... without trying to delete');
});

# ---------------------------------------------------------------------------
# Rollback (spec 13.5)
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    $A->add_volume($VOL, num_connections => 1);
    $A->add_snapshot($VOL, $SNAP);
    $A->add_map($VOL, $HOST);
    $A->add_map($VOL, 'pve-c1-node2');
    my $wwid = $A->volume_wwid($A->{vols}{$VOL});
    $DEV{$wwid} = '/dev/mapper/' . $wwid;

    ok(eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'rollback succeeds') or diag($@);
    is($A->{vols}{$VOL}{restored_from}, $SNAP, 'the array restored the snapshot');
    ok($A->{vols}{$VOL}{online}, 'and the volume is online again');

    like(join(',', @DEVICE_LOG), qr/cleanup \Q$wwid\E/, "this node's device was removed first");
    my $unmap1  = at(qr/^volume_unmap \Q$VOL\E \Q$HOST\E/);
    my $unmap2  = at(qr/^volume_unmap \Q$VOL\E pve-c1-node2/);
    my $offline = at(qr/^volume_set_online \Q$VOL\E 0/);
    my $restore = at(qr/^snapshot_rollback/);
    my $online  = at(qr/^volume_set_online \Q$VOL\E 1/);
    cmp_ok($unmap1, '>=', 0, 'unmapped from this node');
    cmp_ok($unmap2, '>=', 0, 'and from every other host');
    cmp_ok($unmap2, '<', $offline, 'before going offline');
    cmp_ok($offline, '<', $restore, 'offline BEFORE the restore');
    cmp_ok($restore, '<', $online, 'online after it');
    ok(!(grep { /^volume_map / } $A->calls), 'not remapped: the next activate_volume does that');
    ok(!(grep { /FORCE/ } $A->calls), 'never forced');
});

block(sub {
    my $setup = sub {
        fresh();
        $A->add_volume($VOL, @_);
        $A->add_snapshot($VOL, $SNAP);
        $A->add_map($VOL, $HOST);
    };

    $setup->();
    my $wwid = $A->volume_wwid($A->{vols}{$VOL});
    $DEV{$wwid} = '/dev/mapper/x';
    $IN_USE = undef;
    ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'in-use cannot be determined: refused');
    like($@, qr/could not be determined/, '... saying so');
    ok(!(grep { /^volume_unmap|^volume_set_online|^snapshot_rollback/ } $A->calls),
        '... before anything on the array changed');

    $setup->();
    $DEV{ $A->volume_wwid($A->{vols}{$VOL}) } = '/dev/mapper/x';
    $IN_USE = 1;
    ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'a device in use: refused');

    $setup->(num_connections => undef);
    ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'num_connections not reported: refused');
    like($@, qr/does not report how many initiators/, '... saying it cannot be established');
    ok(!(grep { /^volume_set_online|^snapshot_rollback/ } $A->calls), '... never offline, never restored');

    $setup->(num_connections => 3);
    $A->{connections_stay} = 1;
    ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'connections that stay after the unmap: refused');
    like($@, qr/still counts 3/, '... naming the count');
    ok(!(grep { /^volume_set_online|^snapshot_rollback/ } $A->calls), '... never offline, never restored');

    $setup->();
    $A->{fail}{snapshot_rollback} = 'SM_ebusy';
    ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'a refused restore fails');
    like($@, qr/contents are unchanged.*set back online/s, '... and says it is back online');
    ok($A->{vols}{$VOL}{online}, '... and it is');

    $setup->();
    $A->{fail}{snapshot_rollback} = 'SM_ebusy';
    $A->{fail}{volume_set_online} = sub { $_[2] ? 'refused' : 0 };
    ok(!eval { $P->volume_snapshot_rollback($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'restore and online both refused');
    like($@, qr/OFFLINE on the array/, '... and the message says it is offline');

    $setup->(volcoll_id => '07' . '9' x 40, volcoll_name => 'daily');
    ok(!eval { $P->volume_rollback_is_possible($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'a volume in a volume collection is not rolled back');
    like($@, qr/volume collection \('daily'\)/, '... naming it');

    $setup->(online_snaps => [ { name => 'x' } ]);
    ok(!eval { $P->volume_rollback_is_possible($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'a volume with an online snapshot is not rolled back');

    $setup->();
    $A->add_snapshot($VOL, $N->encode_snapshot_name($VOL, 'after'));
    ok(!eval { $P->volume_rollback_is_possible($SCFG, $ST, 'vm-100-disk-0', 'before'); 1 },
        'not the latest snapshot: refused by default (creation_time)');
    ok(eval { $P->volume_rollback_is_possible({ %$SCFG, 'hpe-rollback-any-snapshot' => 1 },
        $ST, 'vm-100-disk-0', 'before'); 1 }, '... allowed with hpe-rollback-any-snapshot');
});

# ---------------------------------------------------------------------------
# Snapshots
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    $A->add_volume($VOL);
    $P->volume_snapshot($SCFG, $ST, 'vm-100-disk-0', 'snap1');
    ok((grep { /^snapshot_create .* never_expire=1/ } $A->calls),
        'every snapshot is asked never to expire (expiry_after 0)');
    ok(!(grep { /^system_get|^group_settings/ } $A->calls),
        'nothing reads the group inside the guest freeze (lesson 81)');

    fresh();
    $A->add_volume($VOL);
    $A->{expiry_refused} = 1;
    $P->_array_snapshot_create($SCFG, 'nimx', $VOL, $SNAP);
    like(join('', @WARN), qr/refused 'expiry_after'/, 'a refused expiry_after is warned about');

    fresh();
    ok(!eval { $P->_array_snapshot_delete($SCFG, $ST, 'not-ours'); 1 },
        'a snapshot name this plugin does not generate is never deleted');
    my $other = $N->encode_snapshot_name($N->encode_volume_name('elsewhere', 100, 0), 'x');
    ok(!eval { $P->_array_snapshot_delete($SCFG, $ST, $other); 1 },
        "... nor one of another storage's volume");

    fresh();
    $A->add_volume($VOL);
    $A->add_snapshot($VOL, $SNAP);
    $A->add_snapshot($VOL, 'operator-snap');
    push @{ $A->{snaps}{$VOL} }, { name => $N->encode_snapshot_name($VOL, 'stray'), vol_name => 'other-vol' };
    my $list = $P->volume_snapshot_list($SCFG, $ST, 'vm-100-disk-0');
    is_deeply([ map { $_->{name} } @$list ], ['before'],
        "only this plugin's snapshots, and only those the listing puts under this volume");

    fresh();
    $A->add_volume($VOL);
    $A->add_snapshot($VOL, $SNAP);
    ok(!eval { $P->_array_rename_volume($SCFG, $ST, $VOL, "$VOL-new"); 1 },
        'a volume with snapshots is not renamed: their names carry the old one');
});

# ---------------------------------------------------------------------------
# Clones
# ---------------------------------------------------------------------------

block(sub {
    my $base   = $N->encode_volume_name($ST, 200, 0);
    my $marker = $N->encode_base_snapshot_name($base);
    my $target = $N->encode_volume_name($ST, 201, 0);

    fresh();
    $A->add_volume($base);
    $A->add_snapshot($base, $marker);
    $A->add_map($base, $HOST);
    $A->add_map($base, 'pve-c1-node2');
    $A->{clone_inherits} = 1;

    $P->_array_clone($SCFG, $ST, $marker, $target, storeid => $ST);
    is_deeply($A->{maps}{$target}, [], 'a clone carries none of its parent\'s mappings');
    cmp_ok(at(qr/^volume_remove_mappings \Q$target\E/), '>', at(qr/^volume_clone/),
        '... they were removed after the clone was made');
    like(join('', @WARN), qr/inherit_acl/, 'a refused inherit_acl is warned about');

    fresh();
    $A->add_volume($base);
    $A->add_snapshot($base, $marker);
    $A->add_map($base, $HOST);
    $A->{clone_inherits} = 1;
    $A->{sticky_acrs} = 1;
    ok(!eval { $P->_array_clone($SCFG, $ST, $marker, $target, storeid => $ST); 1 },
        'a clone whose inherited mappings cannot be removed is not handed out');
    like($@, qr/still lists 1/, '... saying what is left');

    fresh();
    $A->add_volume($base);
    ok(!eval { $P->_array_clone($SCFG, $ST, $base, $target, storeid => $ST); 1 },
        'a clone straight from a volume is refused: a clone needs a snapshot');
    ok(!(grep { /^volume_clone/ } $A->calls), '... before anything is sent');

    ok($P->volume_has_feature($SCFG, 'clone', $ST, 'base-200-disk-0'), 'clone of a template: yes');
    ok($P->volume_has_feature($SCFG, 'clone', $ST, 'vm-100-disk-0', 'snap1'), 'clone of a snapshot: yes');
    ok(!$P->volume_has_feature($SCFG, 'clone', $ST, 'vm-100-disk-0'), 'clone of a live volume: no');
    ok($P->volume_has_feature($SCFG, 'copy', $ST, 'vm-100-disk-0'), 'copy: yes');

    # list_images reports a clone of a template marker as a linked clone.
    fresh();
    $A->add_volume($base);
    $A->add_snapshot($base, $marker);
    $A->add_volume($target, base_snap_name => $marker, parent_vol_name => $base);
    my $other = $N->encode_volume_name($ST, 202, 0);
    $A->add_volume($other, base_snap_name => $N->encode_snapshot_name($base, 'plain'),
        parent_vol_name => $base);
    my %ids = map { $_->{volid} => 1 } @{ $P->list_images($ST, $SCFG) };
    ok($ids{"$ST:base-200-disk-0"}, 'the template is listed as base');
    ok($ids{"$ST:base-200-disk-0/vm-201-disk-0"}, 'its clone as a linked clone');
    ok($ids{"$ST:vm-202-disk-0"}, 'a clone of an ordinary snapshot as a disk of its own');
});

# ---------------------------------------------------------------------------
# Initiator groups (spec 13.9 question 9)
# ---------------------------------------------------------------------------

block(sub {
    fresh();
    is($P->_array_ensure_host($SCFG, $ST), $HOST, 'no group yet: this node gets its own');
    like(join("\n", $A->calls), qr/^host_create \Q$HOST\E protocol=iscsi \Q$IQN\E$/m,
        '... created for the storage protocol, with this node\'s IQN');

    fresh();
    push @{ $A->{igroups} }, { name => $HOST, access_protocol => 'iscsi', iscsi_initiators => [] };
    $P->_array_ensure_host($SCFG, $ST);
    ok((grep { /^host_add_initiators \Q$HOST\E \Q$IQN\E/ } $A->calls),
        "a new initiator is ADDED to this plugin's own group");

    fresh();
    push @{ $A->{igroups} }, { name => $HOST, access_protocol => 'fc', fc_initiators => [] };
    ok(!eval { $P->_array_ensure_host($SCFG, $ST); 1 }, "this plugin's group for another protocol: refused");

    fresh();
    push @{ $A->{igroups} }, { name => 'esx-cluster', access_protocol => 'iscsi',
        iscsi_initiators => [ { iqn => $IQN }, { iqn => 'iqn.1998-01.com.vmware:esx1' } ] };
    ok(!eval { $P->_array_ensure_host($SCFG, $ST); 1 },
        "this node's IQN in an operator's group with other initiators: refused");
    like($@, qr/'esx-cluster'.*never changes an initiator group it did not create/s, '... naming it');
    ok(!(grep { /^host_(?:create|add)/ } $A->calls), "... and the operator's group was not touched");

    fresh();
    push @{ $A->{igroups} }, { name => 'node1-by-hand', access_protocol => 'iscsi',
        iscsi_initiators => [ { iqn => uc($IQN) } ] };
    is($P->_array_ensure_host($SCFG, 'adopt1'), 'node1-by-hand',
        "per-node: an operator's group holding exactly this node's initiators is used");
    ok(!(grep { /^host_(?:create|add)/ } $A->calls), '... unchanged');
    is($P->_host_name($SCFG, 'adopt1'), 'node1-by-hand', '... and mappings go to it');
    is($PUBLISHED{adopt1}, 'node1-by-hand', '... and published for the other nodes');
    $P->_forget_resolved_host('adopt1');

    fresh();
    push @{ $A->{igroups} }, { name => 'node1-by-hand', access_protocol => 'iscsi',
        iscsi_initiators => [ { iqn => $IQN } ] };
    ok(!eval { $P->_array_ensure_host({ %$SCFG, 'hpe-host-mode' => 'shared' }, $ST); 1 },
        'shared mode: an initiator already in an operator\'s group is refused');
});

# Nothing above may have reached the cluster filesystem.
SKIP: {
    skip 'no /etc/pve/priv/storage on this machine', 1 unless -d '/etc/pve/priv/storage';
    opendir(my $dh, '/etc/pve/priv/storage') or skip 'cannot read it', 1;
    my @ours = grep { /^hpe-(?:adopt1|nim1)-host-/ } readdir($dh);
    closedir($dh);
    is_deeply(\@ours, [], 'no file of this test was written under /etc/pve/priv/storage');
}

done_testing();

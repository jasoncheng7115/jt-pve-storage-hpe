#!/usr/bin/perl
# HPEMSAPlugin, one method at a time.
#
# The plugin half of jt-pve-storage-dellemc's t/09-powervault.t (commit
# c39f785), plus the plugin-level checks dellemc kept in t/19 with an
# in-process fake. The API half is t/09-msa-api.t; the end-to-end life of a VM
# against the fake MSA over HTTPS is t/19-msa-lifecycle.t. This file sits
# between them: the real plugin and the real MSA::API client, with only the
# client's _cmd replaced by an in-memory array, so that every parser the
# plugin relies on is the real one and every refusal can be staged exactly.
#
# What is specific to this family and checked here:
#
#   - 'msa-pool' is required and fixed, and capacity is always the pool's;
#   - 'msa-snapshot-retention' reaches 'create volume', never-delete by default;
#   - the multipath section names the MSA models this plugin covers and
#     nothing else — not a Dell PowerVault, which runs the same firmware, and
#     not an older MSA;
#   - a snapshot's name does not carry its volume (24 bytes), so which volume
#     it belongs to comes from the SNAPSHOTS basetype's 'volume-parent', and a
#     delete is refused unless that parent is a volume of this storage and the
#     snapshot's name recomputes from it;
#   - the client cache is keyed by storage and credential, not only by array.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Test::More;
use File::Temp ();

our $CLOCK_OFFSET = 0;
our $FAST_CLOCK   = 0;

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

    # _await_volume polls for 30 seconds before it gives up. The clock is made
    # virtual so that "never appears" can be tested without waiting for it:
    # with $FAST_CLOCK set, sleep advances time() instead of sleeping. It has
    # to be installed before the plugin is compiled, which is why it is here.
    no warnings 'once';
    *CORE::GLOBAL::time  = sub () { CORE::time() + $main::CLOCK_OFFSET };
    *CORE::GLOBAL::sleep = sub (;$) {
        my $n = @_ ? $_[0] : 0;
        if ($main::FAST_CLOCK) { $main::CLOCK_OFFSET += $n; return $n }
        return CORE::sleep($n);
    };
}

use PVE::Storage::Custom::HPEMSAPlugin;
use PVE::Storage::Custom::HPE::MSA::API;
use PVE::Storage::Custom::HPE::MSA::Naming;

my $P   = 'PVE::Storage::Custom::HPEMSAPlugin';
my $API = 'PVE::Storage::Custom::HPE::MSA::API';
my $N   = 'PVE::Storage::Custom::HPE::MSA::Naming';
my $B   = 'PVE::Storage::Custom::HPE::Common::BlockBase';

# Each group of checks runs in its own block, so that one that dies — which
# is what a seeded defect usually does — is reported as a failure and the
# groups after it still run.
sub block {
    my ($code) = @_;
    my (undef, undef, $line) = caller;
    return if eval { $code->(); 1 };
    my $err = $@;
    fail("the checks starting at line $line ran to the end without dying");
    diag($err);
    return;
}

my $IQN  = 'iqn.1993-08.org.debian:01:node1';
my $IQN2 = 'iqn.1993-08.org.debian:01:node1-second';

# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------

ok($P->isa('PVE::Storage::Plugin'), 'derived from PVE::Storage::Plugin');
ok($P->isa($B), '... through the Common BlockBase');
is($P->type, 'hpemsa', "storage type is 'hpemsa'");
is($P->naming, $N, 'uses the MSA naming, with its 24-byte limit');
ok((grep { $_ eq 'hpemsa' } @PVE::Storage::Plugin::SHARED_STORAGE),
    'the type is registered as shared storage');

block(sub {
    my $api = $P->api;
    like($api, qr/^\d+\z/, "the storage API version is a number ($api)");
    my $pve = eval { require PVE::Storage; PVE::Storage::APIVER() };
    cmp_ok($api, '<=', $pve, "... and never more than this node's PVE offers ($pve)")
        if defined $pve;
});

# ---------------------------------------------------------------------------
# plugindata
#
# PVE reads the sensitive-properties list from plugindata, not from a method:
# a password missing from it is written to storage.cfg in clear text.
# ---------------------------------------------------------------------------

block(sub {
    my $pd = $P->plugindata;

    is_deeply($pd->{content}, [ { images => 1, rootdir => 1 }, { images => 1 } ],
        'VM disks and container root filesystems, VM disks by default');
    is_deeply($pd->{format}, [ { raw => 1 }, 'raw' ], 'raw only');
    ok($pd->{'sensitive-properties'}{'hpe-password'},
        'the array password is a sensitive property, kept out of storage.cfg');
    is($pd->{meta}{'display-name'}, 'HPE MSA', "PVE 9.3's dialog names the type 'HPE MSA'");

    my $adv   = $pd->{'advanced-properties'} // {};
    my $props = $P->properties;
    ok($adv->{$_}, "'$_' is under Advanced in the dialog")
        for qw(msa-lun-id-base msa-tier-affinity msa-snapshot-retention);
    ok(!$adv->{'msa-pool'},
        "'msa-pool' is on the first page, with the other options 'pvesm add' requires");
    # 'target' is ISCSIPlugin's property: listed in options(), never declared
    # here (a second declaration kills SectionConfig::init on the node).
    require PVE::Storage::ISCSIPlugin;
    ok(PVE::Storage::ISCSIPlugin->properties()->{target},
        "'target' is declared by PVE's ISCSIPlugin");
    ok(!$props->{target}, '... and not by this plugin');
    ok($adv->{target}, "'target' is under Advanced in the dialog");
    my @undeclared = grep { !$props->{$_} && $_ ne 'target' } sort keys %$adv;
    is_deeply(\@undeclared, [], 'every Advanced entry names a declared property');
});

# ---------------------------------------------------------------------------
# properties and options
# ---------------------------------------------------------------------------

block(sub {
    my $props = $P->properties;
    my $opts  = $P->options;
    my $base  = PVE::Storage::Plugin->private()->{propertyList} // {};

    cmp_ok(scalar(keys %$props), '>', 5, 'properties were declared')
        or BAIL_OUT('no properties: every check below would pass on nothing');

    my @bad = grep { !/^(?:hpe|msa)-/ } sort keys %$props;
    is_deeply(\@bad, [],
        "every property is namespaced hpe- or msa-, so it cannot collide with"
      . " jt-pve-storage-dellemc's dell-/pvault- on the same node");

    my @unresolved = grep { !$props->{$_} && !$base->{$_} } sort keys %$opts;
    is_deeply(\@unresolved, [], 'every option resolves to a property');

    # The pool is what this storage IS: required, and fixed after 'pvesm add'.
    ok($props->{'msa-pool'}, 'msa-pool is declared');
    ok(!$props->{'msa-pool'}{optional}, '... and not optional as a property');
    ok($opts->{'msa-pool'}{fixed}, '... fixed: moving it would orphan every volume');
    ok(!$opts->{'msa-pool'}{optional}, '... and required as an option');

    my $re = $props->{'msa-pool'}{pattern};
    ok(defined $re, 'the pool name has a pattern');
    for my $good ('A', 'B', 'pool_1', 'dg-01.a') {
        like($good, qr/^(?:$re)$/, "pool '$good' is accepted");
    }
    for my $bad ('A B', 'a/b', 'A,B', "A\nB", '') {
        unlike($bad, qr/^(?:$re)$/,
            "pool '" . ($bad =~ s/\n/\\n/r) . "' is refused: a separator to the CLI"
          . ' or to the URL path the command travels in');
    }
    is($props->{'msa-pool'}{maxLength}, 32, 'and limited to 32 bytes');

    my $ret = $props->{'msa-snapshot-retention'};
    ok($ret, 'msa-snapshot-retention is declared');
    is($ret->{default}, 'never-delete',
        'never-delete by default, so the array never drops a snapshot PVE still lists');
    is_deeply([ sort @{ $ret->{enum} } ], [ sort qw(never-delete high medium low) ],
        '... and its values are the CLI\'s snapshot-retention-priority values');
    ok($opts->{'msa-snapshot-retention'}{optional}, '... optional');

    for my $opt (qw(msa-volume-group msa-tier-affinity msa-lun-id-base)) {
        ok($opts->{$opt} && $opts->{$opt}{optional}, "$opt is an optional option");
    }

    ok(!$props->{'hpe-config-backup'} && !$opts->{'hpe-config-backup'},
        'no config-backup option: the feature is off on this family, and an'
      . ' option that does nothing must not exist (dellemc lesson 82)');

    my $proto = $props->{'hpe-protocol'};
    is_deeply([ sort @{ $proto->{enum} // [] } ], ['fc', 'iscsi'],
        'hpe-protocol offers iscsi and fc only; SAS is not implemented');
    my $mode = $props->{'hpe-host-mode'};
    is_deeply([ sort @{ $mode->{enum} // [] } ], ['per-node', 'shared'],
        'hpe-host-mode offers per-node and shared only');
});

block(sub {
    ok(eval { $P->_check_protocol('msa1', { 'hpe-protocol' => $_ }); 1 },
        "protocol '$_' is accepted") for qw(iscsi fc);
    ok(!eval { $P->_check_protocol('msa1', { 'hpe-protocol' => 'sas' }); 1 },
        'a hand-written SAS section is refused');
    like($@, qr/not implemented/, '... as not implemented, not as unverified');

    ok(!eval { $P->_check_host_mode('msa1', { 'hpe-host-mode' => 'host-group' }); 1 },
        'host-group mode is refused on this family');
});

# ---------------------------------------------------------------------------
# Class-level choices
# ---------------------------------------------------------------------------

is($P->supports_config_backup, 0, 'config backup is not offered');
is($P->_config_backup_enabled({}), 0, '... so it is off by default');
is($P->_config_backup_enabled({ 'hpe-config-backup' => 1 }), 0,
    '... and stays off when a hand-edited section asks for it');

is($P->capacity_scope({ 'msa-pool' => 'A' }), 'pool', "capacity is the pool's");
is($P->capacity_scope({}), 'pool',
    '... always: the pool is required, so there is no array-wide fallback');
is($P->identity_suffix({ 'msa-pool' => 'B' }), 'B',
    'two storages on one array and different pools are different identities');

# ---------------------------------------------------------------------------
# Multipath
#
# The drop-in's device section decides which devices multipathd applies these
# settings to; the vendor gate decides which devices this plugin will ever
# flush or remove. Neither may reach a Dell PowerVault — the same controller
# firmware, likely on the same node — or an MSA this plugin does not cover.
# ---------------------------------------------------------------------------

block(sub {
    my $mp = $P->multipath_defaults;
    is($mp->{no_path_retry}, 18, "no_path_retry 18, multipath-tools' own MSA value");
    like($mp->{no_path_retry}, qr/^\d+\z/, '... a number, never queue');
    isnt($mp->{dev_loss_tmo}, 'infinity', 'dev_loss_tmo is never infinity');
    is($mp->{prio}, 'alua', 'ALUA priorities');
    is($mp->{path_grouping_policy}, 'group_by_prio', 'grouped by priority');

    is($P->multipath_vendor, '(HP|HPE)', 'vendor (HP|HPE)');
    is($P->multipath_product, 'MSA (1060|2060|2062|2070|2072)', 'the covered models, by name');

    my $conf = $P->_multipath_config_content;
    like($conf, qr/^\s*vendor\s+"\(HP\|HPE\)"$/m, 'the drop-in carries the vendor');
    like($conf, qr/^\s*product\s+"MSA \(1060\|2060\|2062\|2070\|2072\)"$/m,
        '... and the product');
    like($conf, qr/^\s*no_path_retry\s+18$/m, '... and no_path_retry 18');
    unlike($conf, qr/no_path_retry\s+"?queue/, 'never writes queueing');
    unlike($conf, qr/dev_loss_tmo\s+"?infinity/, 'never writes an infinite dev_loss_tmo');
    like($conf, qr/jt-pve-storage-hpe/, 'and says which package wrote it');
    unlike($conf, qr/dellemc/i, 'not the package it was ported from');

    # multipathd matches these as unanchored regular expressions, which is how
    # they are applied here.
    my $v = $P->multipath_vendor;
    my $p = $P->multipath_product;
    for my $ours (['HPE', 'MSA 2070 FC'], ['HPE', 'MSA 2072 SAN'], ['HP', 'MSA 2060 iSCSI'],
                  ['HPE', 'MSA 2062 SAN'], ['HPE', 'MSA 1060 FC']) {
        ok($ours->[0] =~ /$v/ && $ours->[1] =~ /$p/,
            "the drop-in applies to '$ours->[0]' '$ours->[1]'");
    }
    for my $theirs (['DellEMC', 'ME5'], ['DELL', 'ME4'], ['HP', 'MSA 2050 SAN'],
                    ['HP', 'MSA 2040 SAN'], ['HP', 'P2000 G3 FC'], ['NETAPP', 'LUN C-Mode']) {
        ok(!($theirs->[0] =~ /$v/ && $theirs->[1] =~ /$p/),
            "and not to '$theirs->[0]' '$theirs->[1]'");
    }

    # The plugin's own gate is Common::Multipath's vendor AND product. The
    # dellemc original widened the vendor alone here; doing that on this
    # family would let the plugin flush any HPE device on the node.
    my $gv = $P->_vendor_re;
    my $gp = $P->_product_re;
    is("$gv", "" . PVE::Storage::Custom::HPE::Common::Multipath::default_vendor_re(),
        "the plugin's vendor gate is Common's");
    is("$gp", "" . PVE::Storage::Custom::HPE::Common::Multipath::default_product_re(),
        "... and so is its product gate");
    ok('HPE     ' =~ $gv && 'MSA 2070 SAN    ' =~ $gp, 'an MSA 2070 passes the gate');
    ok(!('HPE     ' =~ $gv && 'OPEN-V          ' =~ $gp),
        'another HPE product does not: the vendor alone is not enough');
    ok('DellEMC' !~ $gv && 'DELL EMC' !~ $gv, 'a Dell vendor id does not');
});

# ---------------------------------------------------------------------------
# The API client cache
#
# The key carries the storeid and the credential. A key without the storeid
# hands storage B the client built for storage A, which then authenticates B
# with A's password: two storages on one array, a password rotated on one of
# them, and the array account locks out under both (dellemc 0.7.86).
# ---------------------------------------------------------------------------

block(sub {
    # The real _password, reading per-storage files from a test directory
    # instead of /etc/pve/priv/storage.
    my $pwdir = File::Temp::tempdir(CLEANUP => 1);
    for my $id (qw(msa1 msa2)) {
        open(my $fh, '>', "$pwdir/$id.pw") or die "$pwdir/$id.pw: $!";
        print $fh "pw-$id\n";
        close($fh);
    }
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPEMSAPlugin::_password_file =
        sub { my ($class, $storeid) = @_; return "$pwdir/$storeid.pw" };
    use warnings 'redefine';

    # 192.0.2.0/24 is TEST-NET-1; nothing here sends a request anyway.
    my $s = { 'hpe-portal' => '192.0.2.10', 'hpe-username' => 'manage', 'msa-pool' => 'A' };

    my $a1 = $P->_api($s, storeid => 'msa1');
    isa_ok($a1, $API);
    is($P->_api($s, storeid => 'msa1'), $a1, 'the same storage gets the cached client');

    my $a2 = $P->_api($s, storeid => 'msa2');
    isnt($a2, $a1, 'another storage on the same array and account gets its own');
    is($a2->{storeid}, 'msa2', '... naming its own storage in every message');
    is($a2->{password}, 'pw-msa2', "... and authenticating with its own password");
    is($a1->{password}, 'pw-msa1', "while the first keeps the first's");

    isnt($P->_api({ %$s, 'hpe-username' => 'other' }, storeid => 'msa1'), $a1,
        'another account is another client');
    isnt($P->_api({ %$s, 'hpe-portal' => '192.0.2.11' }, storeid => 'msa1'), $a1,
        'another portal is another client');
    isnt($P->_api({ %$s, 'hpe-ssl-verify' => 1 }, storeid => 'msa1'), $a1,
        'and so is another TLS policy');

    my $h = $P->_api($s, storeid => 'msa1', status => 1);
    isnt($h, $a1, 'the health client is not the data-path client');
    is($h->{retries}, 1, '... it makes a single attempt (rule 20)');
    is($h->{timeout}, 5, '... within the default status timeout');
    my $h7 = $P->_api({ %$s, 'hpe-status-timeout' => 7 }, storeid => 'msa1', status => 1);
    isnt($h7, $h, 'a different status timeout is a different client');
    is($h7->{timeout}, 7, '... with that timeout');

    # Every _array_* method except ping, capacity and portals builds its client
    # with _api($scfg, %opts), and BlockBase passes no storeid in %opts. The key
    # then carries '' for every storage, and the password is read for whichever
    # storage asked first (via $CURRENT_STOREID). The assertion below states
    # what the cache key exists to guarantee.
    my %seen;
    {
        no warnings 'redefine';
        local *PVE::Storage::Custom::HPE::MSA::API::volume_get_by_name = sub {
            my ($self, $name) = @_;
            $seen{$name} = $self->{password};
            return undef;
        };
        use warnings 'redefine';

        my $shared = { 'hpe-portal' => '192.0.2.20', 'hpe-username' => 'manage',
                       'msa-pool' => 'A' };
        for my $store (qw(msa1 msa2)) {
            local $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID = $store;
            $P->_array_delete_volume($shared, $store, "pve-$store-100-d0");
        }
    }
    is($seen{'pve-msa1-100-d0'}, 'pw-msa1', 'a data-path call for msa1 uses msa1\'s password');
    {
        is($seen{'pve-msa2-100-d0'}, 'pw-msa2',
            "and one for msa2, on the same array and account, uses msa2's");
    }
});

# ---------------------------------------------------------------------------
# An in-memory MSA
#
# The real MSA::API with only _cmd replaced, so the plugin is tested through
# the client's real parsers: snapshot_parent, volume_mappings, _host_arg,
# _collect_hosts. Row shapes follow t/fake/msa.py, which follows HPE's
# basetype tables: the VOLUMES basetype's 'volume-parent' is the parent's
# SERIAL NUMBER (Table 151), the SNAPSHOTS basetype's is its NAME.
#
# Refused, as the MSA refuses: an empty argument; a name already in use; a
# delete with child snapshots or a mapping; a map or unmap naming a host
# without '<name>.*' or an initiator that does not exist; an unmap of a
# mapping that is not there; a host name already in use; an initiator that is
# already in another host. 'show volumes <name>' fails for a name that is not
# there, and 'pattern' matches names that CONTAIN it.
# ---------------------------------------------------------------------------

our (%VOL, @MAPS, %HOSTS, %INITIATORS, @FAIL, @LOG, %HIDDEN, %ROW_EXTRA, $SERIAL, $CTIME);

sub reset_array {
    %VOL = (); @MAPS = (); %HOSTS = (); %INITIATORS = (); @FAIL = (); @LOG = ();
    %HIDDEN = (); %ROW_EXTRA = ();
    $SERIAL = 0; $CTIME = 1_700_000_000;
    return;
}

sub add_volume {
    my ($name, %a) = @_;
    my $n = ++$SERIAL;
    $VOL{$name} = {
        name   => $name,
        serial => sprintf('00c0ff5a%024x', $n),
        wwn    => sprintf('600c0ff0%024x', $n),
        size   => 1024 ** 3,
        pool   => 'A',
        ctime  => $CTIME++,
        %a,
    };
    return $name;
}

sub add_snapshot {
    my ($name, $parent, %a) = @_;
    return add_volume($name, parent => $parent, size => $VOL{$parent}{size},
                      pool => $VOL{$parent}{pool}, %a);
}

sub children { my ($n) = @_; return grep { ($VOL{$_}{parent} // '') eq $n } keys %VOL }
sub mapped   { my ($n) = @_; return grep { $_->{volume} eq $n } @MAPS }

sub volume_row {
    my ($name) = @_;
    my $v = $VOL{$name};
    my $blocks = int($v->{size} / 512);
    return {
        'object-name'       => 'volume',
        'volume-name'       => $name,
        'serial-number'     => $v->{serial},
        'storage-pool-name' => $v->{pool},
        wwn                 => $v->{wwn},
        'size-numeric'      => $blocks,
        'total-size-numeric' => $blocks,
        'allocated-size-numeric' => 0,
        'volume-parent'     => $v->{parent} ? $VOL{ $v->{parent} }{serial} : '',
        'volume-type'       => $v->{parent} ? 'snapshot' : 'base',
        'creation-date-time-numeric' => $v->{ctime},
        %{ $ROW_EXTRA{volume}{$name} // {} },
    };
}

sub snapshot_row {
    my ($name) = @_;
    my $v = $VOL{$name};
    return {
        'object-name'       => 'snapshots',
        name                => $name,
        'serial-number'     => $v->{serial},
        'storage-pool-name' => $v->{pool},
        'volume-parent'     => $v->{parent},
        'num-children'      => scalar(children($name)),
        'total-size-numeric' => int($v->{size} / 512),
        'creation-date-time-numeric' => $v->{ctime},
        %{ $ROW_EXTRA{snapshot}{$name} // {} },
    };
}

sub contains_re {
    my ($pattern) = @_;
    my $re = quotemeta($pattern);
    $re =~ s/\\\*/.*/g;
    $re =~ s/\\\?/./g;
    return qr/$re/i;
}

# The options of the command being answered, so that a refusal the caller
# listed in allow_codes (or tolerate) is returned as undef, as _cmd does.
our $CMD_OPTS = {};

my $LAST_CODE;
sub refuse {
    my ($line, $message, $code) = @_;
    my $o = $CMD_OPTS;
    $LAST_CODE = $code // -1;
    die { undef => 1 } if defined $code && ref($o->{allow_codes}) eq 'ARRAY'
                       && grep { $_ == $code } @{ $o->{allow_codes} };
    die { undef => 1 } if $o->{tolerate} && $message =~ $o->{tolerate};
    die "MSA command '$line' failed: $message (return code " . ($code // -1) . ")\n";
}

sub host_rows {
    my $i = 0;
    return [ map {
        my $h = $_;
        { 'object-name' => 'host', 'durable-id' => 'H' . $i++, name => $h,
          initiator => [ map { { 'object-name' => 'initiator', id => $_, nickname => '' } }
                         @{ $HOSTS{$h} } ] }
    } sort keys %HOSTS ];
}

sub host_of_initiator {
    my ($id) = @_;
    for my $h (keys %HOSTS) {
        return $h if grep { lc($_) eq lc($id) } @{ $HOSTS{$h} };
    }
    return undef;
}

sub resolve_target {
    my ($line, $target) = @_;
    if ($target =~ /\A(.+)\.\*\z/) {
        my $host = $1;
        refuse($line, "The specified host '$host' was not found.", -10386)
            unless $HOSTS{$host};
        return "host:$host";
    }
    refuse($line, "The specified initiator nickname or identifier was not found"
                . " in the system.", -10386)
        unless $INITIATORS{lc $target} || host_of_initiator($target);
    return 'initiator:' . lc($target);
}

sub map_rows {
    my ($name) = @_;
    my @rows;
    for my $m (mapped($name)) {
        if ($m->{target} =~ /\Ahost:(.+)\z/) {
            my $host = $1;
            push @rows, map { { 'object-name' => 'host-view', lun => $m->{lun},
                                access => 'read-write', 'access-numeric' => 3,
                                identifier => $_, nickname => "$host.*" } }
                        @{ $HOSTS{$host} };
        } else {
            my ($id) = $m->{target} =~ /\Ainitiator:(.+)\z/;
            push @rows, { 'object-name' => 'host-view', lun => $m->{lun},
                          access => 'read-write', 'access-numeric' => 3,
                          identifier => $id, nickname => '' };
        }
    }
    # Every volume carries its default-mapping placeholder (rule 39).
    push @rows, { 'object-name' => 'host-view', lun => '', access => 'not-mapped',
                  'access-numeric' => 0, identifier => 'all other initiators',
                  nickname => '' };
    return { 'object-name' => 'volume-view', 'volume-name' => $name,
             'volume-serial' => $VOL{$name}{serial}, 'volume-view-mappings' => \@rows };
}

sub fake_cmd {
    my ($tokens, $opts) = @_;
    local $CMD_OPTS = $opts;
    my $r = eval { answer($tokens, $opts) };
    my $err = $@;
    return undef if ref($err) eq 'HASH' && $err->{undef};
    die $err if $err;
    return $r;
}

sub answer {
    my ($tokens, $opts) = @_;

    # The transport refuses an empty argument; so does this.
    for my $t (@$tokens) {
        die "refusing to send a command with an empty argument\n"
            unless defined $t && length $t;
    }

    my $line = join(' ', @$tokens);
    push @LOG, $line;

    for my $f (@FAIL) {
        my ($re, $message, $code) = @$f;
        refuse($line, $message, $code) if $line =~ $re;
    }

    my @t = @$tokens;
    my $verb = shift @t;
    my $obj  = shift @t;

    if ($verb eq 'show' && $obj eq 'system') {
        return { system => [ { 'object-name' => 'system', 'system-name' => 'FAKE-MSA' } ] };
    }
    if ($verb eq 'show' && $obj eq 'pools') {
        return { pools => [
            { name => 'A', 'total-size-numeric' => 2_000_000, 'total-avail-numeric' => 1_500_000 },
            { name => 'B', 'total-size-numeric' => 8_000_000, 'total-avail-numeric' => 8_000_000 },
        ] };
    }
    if ($verb eq 'show' && $obj eq 'disk-groups') {
        # As t/fake/msa.py: pool A is RAID6, pool B MSA-DP+ (t/20 tests the
        # minimum that follows from it).
        my %o = @t;
        return { 'disk-groups' => [
            grep { !defined $o{pool} || $_->{pool} eq $o{pool} }
            { 'object-name' => 'disk-group', name => 'dgA01', pool => 'A',
              raidtype => 'RAID6', 'raidtype-numeric' => 11 },
            { 'object-name' => 'disk-group', name => 'dgB01', pool => 'B',
              raidtype => 'MSA-DP+', 'raidtype-numeric' => 2 },
        ] };
    }
    if ($verb eq 'show' && $obj eq 'volumes') {
        shift @t if @t && $t[0] eq 'details';
        my (%kw, @pos);
        while (@t) {
            my $k = shift @t;
            if ($k =~ /\A(?:pattern|pool|type)\z/) { $kw{$k} = shift @t } else { push @pos, $k }
        }
        if (@pos) {
            my @rows;
            for my $n (split /,/, $pos[0]) {
                my $hidden = $HIDDEN{$n};
                $HIDDEN{$n}-- if defined $hidden && $hidden > 0;
                refuse($line, "The volume '$n' was not found.", -10004)
                    if !$VOL{$n} || ($hidden && $hidden != 0);
                push @rows, volume_row($n);
            }
            return { volumes => \@rows };
        }
        my @names = grep { !$HIDDEN{$_} } sort keys %VOL;
        if (defined $kw{pattern}) {
            my $re = contains_re($kw{pattern});
            @names = grep { /$re/ } @names;
        }
        @names = grep { lc $VOL{$_}{pool} eq lc $kw{pool} } @names if defined $kw{pool};
        return { volumes => [ map { volume_row($_) } @names ] };
    }
    if ($verb eq 'show' && $obj eq 'snapshots') {
        my %kw = @t;
        my @names = grep { defined $VOL{$_}{parent} && !$HIDDEN{$_} } sort keys %VOL;
        if (defined $kw{pattern}) {
            my $re = contains_re($kw{pattern});
            @names = grep { /$re/ } @names;
        }
        @names = grep { lc $VOL{$_}{pool} eq lc $kw{pool} } @names if defined $kw{pool};
        @names = grep { $VOL{$_}{parent} eq $kw{volume} } @names if defined $kw{volume};
        return { snapshots => [ map { snapshot_row($_) } @names ] };
    }
    if ($verb eq 'create' && $obj eq 'volume') {
        my $name = pop @t;
        my %kw = @t;
        refuse($line, "'pool' is required.", -10001) unless $kw{pool};
        refuse($line, 'The name is already in use.', -10019) if $VOL{$name};
        my ($bytes) = ($kw{size} // '') =~ /\A(\d+)B\z/;
        add_volume($name, size => $bytes // 0, pool => $kw{pool},
                   retention => $kw{'snapshot-retention-priority'} // 'medium',
                   tier => $kw{'tier-affinity'}, group => $kw{'volume-group'});
        return {};
    }
    if ($verb eq 'create' && $obj eq 'snapshots') {
        my (undef, $source, $name) = @t;
        refuse($line, "The volume '$source' was not found.", -10004) unless $VOL{$source};
        refuse($line, 'The name is already in use.', -10019) if $VOL{$name};
        add_snapshot($name, $source);
        return {};
    }
    if ($verb eq 'delete' && ($obj eq 'snapshot' || $obj eq 'volumes')) {
        my $name = $t[0];
        refuse($line, "The volume '$name' was not found.", -10004) unless $VOL{$name};
        refuse($line, 'The volume has child snapshots.', -10183) if children($name);
        refuse($line, 'The volume is mapped.', -10180) if mapped($name);
        delete $VOL{$name};
        return {};
    }
    if ($verb eq 'expand' && $obj eq 'volume') {
        my (undef, $size, $name) = @t;
        my ($bytes) = $size =~ /\A(\d+)B\z/;
        $VOL{$name}{size} += $bytes;
        return {};
    }
    if ($verb eq 'set' && $obj eq 'volume') {
        my (undef, $new, $old) = @t;
        refuse($line, 'The name is already in use.', -10019) if $VOL{$new};
        $VOL{$new} = delete $VOL{$old};
        $VOL{$new}{name} = $new;
        return {};
    }
    if ($verb eq 'rollback' && $obj eq 'volume') {
        refuse($line, "'prompt yes' is required for a scripted rollback.", -10001)
            unless "@t" =~ /\Aprompt yes /;
        return {};
    }
    if ($verb eq 'show' && $obj eq 'maps') {
        my @names = @t ? split(/,/, $t[0]) : sort keys %VOL;
        for (@names) { refuse($line, "The volume '$_' was not found.", -10004) unless $VOL{$_} }
        return { 'volume-view' => [ map { map_rows($_) } @names ], 'volume-group-view' => [] };
    }
    if ($verb eq 'map' && $obj eq 'volume') {
        my $volume = pop @t;
        my %kw = @t;
        refuse($line, "The volume '$volume' was not found.", -10004) unless $VOL{$volume};
        my $target = resolve_target($line, $kw{initiator});
        for my $m (@MAPS) {
            refuse($line, 'The specified LUN overlaps a previously defined LUN.', -3177)
                if $m->{target} eq $target && $m->{lun} eq $kw{lun} && $m->{volume} ne $volume;
        }
        @MAPS = grep { !($_->{target} eq $target && $_->{volume} eq $volume) } @MAPS;
        push @MAPS, { volume => $volume, target => $target, lun => $kw{lun} };
        return {};
    }
    if ($verb eq 'unmap' && $obj eq 'volume') {
        my $volume = pop @t;
        my %kw = @t;
        refuse($line, 'this fake refuses an unmap without initiator', -10001)
            unless defined $kw{initiator};
        my $target = resolve_target($line, $kw{initiator});
        my $before = @MAPS;
        @MAPS = grep { !($_->{target} eq $target && $_->{volume} eq $volume) } @MAPS;
        refuse($line, "The volume '$volume' is not mapped to '$kw{initiator}'.", -10007)
            if @MAPS == $before;
        return {};
    }
    if ($verb eq 'show' && $obj eq 'host-groups') {
        return { 'host-group' => [ { 'object-name' => 'host-group',
                                     'durable-id' => 'UNGROUPEDHOSTS', name => '-ungrouped-',
                                     host => host_rows() } ] };
    }
    if ($verb eq 'create' && $obj eq 'host') {
        my $name = pop @t;
        my %kw = @t;
        refuse($line, 'The specified host name is already in use.', -10389)
            if grep { lc($_) eq lc($name) } keys %HOSTS;
        my @ids = split /,/, $kw{initiators};
        for (@ids) {
            my $owner = host_of_initiator($_);
            # Code and language as a real MSA 2070 answered, 2026-12-30.
            refuse($line, "\x{555f}\x{52d5}\x{5668}\x{50c5}\x{80fd}\x{5c6c}\x{65bc}"
                        . "\x{55ae}\x{4e00}\x{4e3b}\x{6a5f}\x{3002}", -10388)
                if defined $owner;
        }
        $HOSTS{$name} = [@ids];
        return {};
    }
    if ($verb eq 'add' && $obj eq 'host-members') {
        my $name = pop @t;
        my %kw = @t;
        refuse($line, "The host '$name' was not found.", -10386) unless $HOSTS{$name};
        for (split /,/, $kw{initiators}) {
            my $owner = host_of_initiator($_);
            next unless defined $owner;
            refuse($line, "The initiator '$_' is already a member of the host.", -10062)
                if $owner eq $name;
            refuse($line, "The initiator '$_' is in use by host '$owner'.", -10388);
        }
        push @{ $HOSTS{$name} }, split(/,/, $kw{initiators});
        return {};
    }
    if ($verb eq 'show' && $obj eq 'ports') {
        return { port => [
            { 'object-name' => 'port', port => 'A1', media => 'iSCSI', status => 'Up',
              'target-id' => 'iqn.2015-11.com.hpe:storage.msa2070.fake',
              'port-details' => [ { 'object-name' => 'iscsi-port', 'ip-address' => '10.0.0.11' } ] },
            { 'object-name' => 'port', port => 'B1', media => 'iSCSI', status => 'Disconnected',
              'target-id' => 'iqn.2015-11.com.hpe:storage.msa2070.fake',
              'port-details' => [ { 'object-name' => 'iscsi-port', 'ip-address' => '10.0.0.12' } ] },
        ] };
    }

    refuse($line, 'the in-memory MSA does not know this command', -10000);
}

{
    package Test::MSA;
    our @ISA = ('PVE::Storage::Custom::HPE::MSA::API');
    sub _cmd { my ($self, $tokens, %opts) = @_; return main::fake_cmd($tokens, \%opts) }
    sub last_return_code { return $LAST_CODE }
}

my $FAKE = Test::MSA->new(portal => '192.0.2.1', username => 'manage', password => 'x',
                          storeid => 'msa1', type => 'hpemsa');

my $REAL_INITIATOR_IDS = \&PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids;

no warnings 'redefine', 'once';
local *PVE::Storage::Custom::HPEMSAPlugin::_api = sub { $FAKE };
local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids = sub { [$IQN] };
use warnings 'redefine';

my $store = 'msa1';
my $scfg  = {
    'hpe-portal'       => '192.0.2.1',
    'hpe-username'     => 'manage',
    'hpe-cluster-name' => 'pve',
    'hpe-protocol'     => 'iscsi',
    'msa-pool'         => 'A',
};
my $HOST = $P->_host_name($scfg, $store);
like($HOST, qr/\Apve-pve-/, "this node's host name is generated ($HOST)");

sub sent      { my ($re) = @_; return grep { $_ =~ $re } @LOG }
sub sent_none { my ($re) = @_; return !scalar(sent($re)) }

# ---------------------------------------------------------------------------
# Ping and capacity
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    ok($P->_array_ping($scfg, status => 1), 'the array answers a ping');

    my ($total, $used, $avail) = $P->_array_get_capacity($scfg);
    is($total, 2_000_000 * 512, "capacity is pool A's, the storage's pool");
    is($avail, 1_500_000 * 512, "... and its free space, from total-avail");
    is($used,    500_000 * 512, '... not the sum of every pool on the array');

    my ($total_b) = $P->_array_get_capacity({ %$scfg, 'msa-pool' => 'B' });
    is($total_b, 8_000_000 * 512, 'a storage on pool B reports pool B');

    ok(!eval { $P->_array_get_capacity({ %$scfg, 'msa-pool' => 'C' }); 1 },
        'a pool the array does not have is an error, not zero');

    no warnings 'redefine';
    local *Test::MSA::system_get = sub { undef };
    use warnings 'redefine';
    ok(!eval { $P->_array_ping($scfg); 1 }, 'an answer without a system object is not a ping');
});

# ---------------------------------------------------------------------------
# Volumes
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0', size => 4 * 1024 ** 3);

    my $vol = $P->_array_get_volume($scfg, 'pve-msa1-100-d0');
    is($vol->{name}, 'pve-msa1-100-d0', 'a volume is found by its exact name');
    is($vol->{size}, 4 * 1024 ** 3, '... with its size from size-numeric');
    is($vol->{wwid}, '3' . $VOL{'pve-msa1-100-d0'}{wwn}, "... and the WWID '3' + wwn");
    is($vol->{ctime}, $VOL{'pve-msa1-100-d0'}{ctime}, '... and its creation time');

    is($P->_array_get_volume($scfg, 'pve-msa1-100-d1'), undef,
        'a volume the array says is not there is undef');
    is($P->_array_get_wwid($scfg, 'pve-msa1-100-d0'), $vol->{wwid}, '_array_get_wwid agrees');
    is($P->_array_get_wwid($scfg, 'pve-msa1-100-d1'), undef, '... and is undef for an absent one');

    push @FAIL, [qr/^show volumes/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_get_volume($scfg, 'pve-msa1-100-d0'); 1 },
        'an array that cannot be asked is an error, never "absent" (rule 21a)');
});

block(sub {
    # 'pattern' CONTAINS on the MSA, so the prefix must be enforced locally.
    reset_array();
    add_volume('pve-msa1-100-d0');
    add_volume('pve-msa1-101-d0');
    add_volume('pve-msa10-100-d0');
    add_volume('old-pve-msa1-100-d0');               # an operator's, containing the prefix
    add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'snap1'), 'pve-msa1-100-d0');
    add_snapshot($N->encode_base_snapshot_name('pve-msa1-101-d0'), 'pve-msa1-101-d0');
    add_snapshot('pve-msa1-102-d0', $N->encode_base_snapshot_name('pve-msa1-101-d0'));  # linked clone

    my $list = $P->_array_list_volumes($scfg, $store, 'pve-msa1-');
    is_deeply([ sort map { $_->{name} } @$list ],
        ['pve-msa1-100-d0', 'pve-msa1-101-d0', 'pve-msa1-102-d0'],
        "only this storage's volumes: not another storage's, not an operator's"
      . ' name that merely contains the prefix, not a snapshot, but a linked clone');
    ok(sent(qr/^show volumes details pattern pve-msa1-\*$/),
        'the prefix is still sent as a pattern, so the array filters first (rule 18)');
});

block(sub {
    reset_array();
    $P->_array_create_volume($scfg, $store, 'pve-msa1-100-d0', 1024 ** 3);
    my ($create) = sent(qr/^create volume /);
    is($create, 'create volume pool A size 1073741824B snapshot-retention-priority'
              . ' never-delete usage-type virtualization pve-msa1-100-d0',
        "the pool and never-delete reach 'create volume', the name last");
    is($VOL{'pve-msa1-100-d0'}{retention}, 'never-delete',
        '... so the array will not delete a snapshot PVE still lists');

    $P->_array_create_volume({ %$scfg, 'msa-snapshot-retention' => 'low',
                               'msa-tier-affinity' => 'performance',
                               'msa-volume-group' => 'pvegroup' },
        $store, 'pve-msa1-101-d0', 1024 ** 3);
    ($create) = sent(qr/^create volume .* pve-msa1-101-d0$/);
    like($create, qr/ snapshot-retention-priority low /, 'a configured retention is sent as given');
    like($create, qr/ tier-affinity performance /, 'so is a tier affinity');
    like($create, qr/ volume-group pvegroup /, 'and a volume group');

    $P->_array_create_volume({ %$scfg, 'msa-tier-affinity' => 'no-affinity',
                               'msa-volume-group' => '' },
        $store, 'pve-msa1-102-d0', 1024 ** 3);
    ($create) = sent(qr/^create volume .* pve-msa1-102-d0$/);
    unlike($create, qr/tier-affinity|volume-group/,
        'no-affinity and an empty group send nothing, rather than an empty argument');

    # 540672 bytes is the PVE EFI disk; the array rounds DOWN to 4 MiB.
    $P->_array_create_volume($scfg, $store, 'pve-msa1-103-e0', 540672);
    ($create) = sent(qr/^create volume .* pve-msa1-103-e0$/);
    like($create, qr/ size 4194304B /, 'a size below 4 MiB is rounded UP, not to zero');

    my $before = scalar(@LOG);
    push @FAIL, [qr/^create volume .* pve-msa1-104-d0$/, 'Insufficient space.', -10028];
    ok(!eval { $P->_array_create_volume($scfg, $store, 'pve-msa1-104-d0', 1024 ** 3); 1 },
        'a refused create is an error');
    is(scalar(grep { /^show volumes/ } @LOG[$before .. $#LOG]), 0,
        '... and nothing waits for a volume the array refused');
});

block(sub {
    # Rule 23: a create the array accepted may not be listed yet.
    reset_array();
    local $FAST_CLOCK = 1;
    $HIDDEN{'pve-msa1-100-d0'} = 3;
    ok(eval { $P->_array_create_volume($scfg, $store, 'pve-msa1-100-d0', 1024 ** 3); 1 },
        'a volume the array lists only after a few seconds is waited for')
        or diag($@);
    cmp_ok(scalar(sent(qr/^show volumes details pve-msa1-100-d0$/)), '>=', 3,
        '... by asking again until it is there');

    reset_array();
    no warnings 'redefine';
    local *Test::MSA::volume_get_by_name = sub { undef };
    use warnings 'redefine';
    my $t0 = time();
    ok(!eval { $P->_array_create_volume($scfg, $store, 'pve-msa1-101-d0', 1024 ** 3); 1 },
        'a volume that never appears is an error');
    like($@, qr/'pve-msa1-101-d0' was still not listed/, '... naming the volume');
    cmp_ok(time() - $t0, '>=', 30, '... after the 30 seconds it promises');
});

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0');

    ok($P->_array_delete_volume($scfg, $store, 'pve-msa1-100-d1'),
        'deleting a volume that is already gone succeeds');
    ok(sent_none(qr/^delete /), '... without asking the array to delete anything');

    ok($P->_array_delete_volume($scfg, $store, 'pve-msa1-100-d0'), 'a volume deletes');
    ok(sent(qr/^delete volumes pve-msa1-100-d0$/), "... with 'delete volumes <name>'");
    ok(!$VOL{'pve-msa1-100-d0'}, '... and is gone');

    reset_array();
    add_volume('pve-msa1-100-d0');
    push @FAIL, [qr/^show volumes/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_delete_volume($scfg, $store, 'pve-msa1-100-d0'); 1 },
        'when the array cannot say whether the volume exists, the delete fails'
      . ' rather than reporting success (rule 21a)');
    ok($VOL{'pve-msa1-100-d0'} && sent_none(qr/^delete /), '... and nothing was deleted');
});

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0', size => 4 * 1024 ** 3);

    $P->_array_resize_volume($scfg, $store, 'pve-msa1-100-d0', 6 * 1024 ** 3);
    ok(sent(qr/^expand volume size 2147483648B pve-msa1-100-d0$/),
        'a resize sends the amount to ADD, read from the current size');
    is($VOL{'pve-msa1-100-d0'}{size}, 6 * 1024 ** 3, '... ending at the size asked for');

    @LOG = ();
    $P->_array_resize_volume($scfg, $store, 'pve-msa1-100-d0', 6 * 1024 ** 3);
    ok(sent_none(qr/^expand /), 'resizing to the current size sends nothing');

    ok(!eval { $P->_array_resize_volume($scfg, $store, 'pve-msa1-100-d9', 8 * 1024 ** 3); 1 },
        'resizing a volume that is not there is an error');
    like($@, qr/does not exist/, '... saying so');

    $P->_array_rename_volume($scfg, $store, 'pve-msa1-100-d0', 'pve-msa1-200-d0');
    ok(sent(qr/^set volume name pve-msa1-200-d0 pve-msa1-100-d0$/),
        "a rename is 'set volume name <new> <old>'");
    ok($VOL{'pve-msa1-200-d0'} && !$VOL{'pve-msa1-100-d0'}, '... and the volume has the new name');
});

# ---------------------------------------------------------------------------
# Snapshot rows and the BlockBase hook
#
# BlockBase decodes snapshot rows through _decode_snapshot_row at three
# places and compares 'volume'. A name decode alone gives undef there on this
# family, which matches nothing: safe, but every purge and listing would find
# nothing. The override takes the volume from the array's 'parent' and proves
# the pair by recomputing the name from it.
# ---------------------------------------------------------------------------

block(sub {
    my $vol  = 'pve-msa1-100-d0';
    my $snap = $N->encode_snapshot_name($vol, 'before');
    my $mark = $N->encode_base_snapshot_name($vol);

    is_deeply($P->_decode_snapshot_row({ name => $snap, parent => $vol }),
        { volume => $vol, snapname => 'before', is_base => 0,
          tag => substr($snap, 0, 2), stem => substr($snap, 0, 8) },
        "a snapshot row decodes with the array's parent as its volume");
    ok($P->_decode_snapshot_row({ name => $mark, parent => $vol })->{is_base},
        'the template marker decodes as one');

    is($P->_decode_snapshot_row({ name => $snap }), undef,
        'a row without a parent is not ours: the name alone cannot say');
    is($P->_decode_snapshot_row({ name => $snap, parent => 'pve-msa1-101-d0' }), undef,
        'nor is a row whose parent the name does not recompute from');
    is($P->_decode_snapshot_row({ name => 'operator-snap', parent => $vol }), undef,
        "nor an operator's snapshot of one of our volumes");

    my $forged = $N->storage_tag($store) . 'aaaaaa-before';
    isnt($forged, $snap, '(the forged name differs from the real one)');
    is($P->_decode_snapshot_row({ name => $forged, parent => $vol }), undef,
        "nor a name carrying this storage's tag that was not made for this volume");

    is($P->_decode_snapshot_row(undef), undef, 'undef is not a row');
    is($P->_decode_snapshot_row('x'), undef, 'nor is a string');
    is($P->_decode_snapshot_row({ name => $snap, parent => undef }), undef,
        'an undefined parent proves nothing');
});

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0');
    my $snap = add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'a'), 'pve-msa1-100-d0');

    my $row = $P->_snapshot_row($FAKE, snapshot_row($snap));
    is($row->{parent}, 'pve-msa1-100-d0', "a snapshots-basetype row carries its parent's NAME");
    is($row->{name}, $snap, '... and its own');

    my $vrow = $P->_snapshot_row($FAKE, volume_row($snap));
    is($vrow->{parent}, undef,
        "a volumes-basetype row gives no parent: its 'volume-parent' is a serial number");

    is($P->_snapshot_record($scfg, $FAKE, $snap)->{'volume-parent'}, 'pve-msa1-100-d0',
        "_snapshot_record finds the snapshot's row in the pool's listing");
    is($P->_snapshot_record($scfg, $FAKE, 'nosuch'), undef, '... and undef for one not there');
    ok(sent(qr/^show snapshots pool A$/), '... by listing the pool');
    ok(sent_none(qr/^show snapshots .*pattern/),
        '... never by pattern: this answer authorises a delete (rule 26)');
});

# ---------------------------------------------------------------------------
# _array_snapshot_list: scoped by the parent the array reports
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0');
    add_volume('pve-msa1-101-d0');
    add_volume('pve-msa2-100-d0');
    my $s0 = add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'a'), 'pve-msa1-100-d0');
    my $s1 = add_snapshot($N->encode_snapshot_name('pve-msa1-101-d0', 'a'), 'pve-msa1-101-d0');
    my $s2 = add_snapshot($N->encode_snapshot_name('pve-msa2-100-d0', 'a'), 'pve-msa2-100-d0');
    my $op = add_snapshot('operator-snap', 'pve-msa1-100-d0');

    my $list = $P->_array_snapshot_list($scfg, $store, 'pve-msa1-100-d0');
    is_deeply([ sort map { $_->{name} } @$list ], [ sort $s0, $op ],
        "a volume's snapshots are the rows whose parent is that volume");
    ok(sent(qr/^show snapshots pool A volume pve-msa1-100-d0$/),
        '... asked for by pool and volume');
    is((grep { $_->{name} eq $s0 } @$list)[0]{parent}, 'pve-msa1-100-d0',
        '... each carrying its parent for the decode');

    # A firmware that ignores the volume filter, and a row naming no parent.
    {
        no warnings 'redefine';
        local *Test::MSA::snapshot_list = sub {
            return [ (map { snapshot_row($_) } $s0, $s1, $s2),
                     { %{ snapshot_row($s0) }, name => 'orphan', 'volume-parent' => undef } ];
        };
        use warnings 'redefine';
        my $l = $P->_array_snapshot_list($scfg, $store, 'pve-msa1-100-d0');
        is_deeply([ map { $_->{name} } @$l ], [$s0],
            "another volume's snapshot never reaches the caller, nor one with no parent");
    }

    # The name says nothing about the volume; the parent decides.
    $VOL{$s1}{parent} = 'pve-msa1-100-d0';
    $list = $P->_array_snapshot_list($scfg, $store, 'pve-msa1-101-d0');
    is_deeply($list, [], "a snapshot named for 101 but taken of 100 is not 101's");
    $VOL{$s1}{parent} = 'pve-msa1-101-d0';

    $list = $P->_array_snapshot_list($scfg, $store, undef, 'pve-msa1-');
    is_deeply([ sort map { $_->{name} } @$list ], [ sort $s0, $s1, $op ],
        "by prefix: the snapshots of this storage's volumes, by parent");

    push @FAIL, [qr/^show snapshots/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_snapshot_list($scfg, $store, 'pve-msa1-100-d0'); 1 },
        'a listing that failed is an error, not "no snapshots" — the purge before'
      . ' a delete relies on it (rule 21a)');
});

block(sub {
    # The BlockBase entry points that go through the hook.
    reset_array();
    add_volume('pve-msa1-100-d0');
    add_volume('pve-msa1-200-d0');
    add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'before'), 'pve-msa1-100-d0');
    add_snapshot($N->encode_base_snapshot_name('pve-msa1-100-d0'), 'pve-msa1-100-d0');
    add_snapshot('operator-snap', 'pve-msa1-100-d0');
    add_snapshot($N->storage_tag($store) . 'aaaaaa-x', 'pve-msa1-100-d0');
    # A marker-shaped name hung off the wrong volume.
    add_snapshot($N->encode_base_snapshot_name('pve-msa1-100-d0') =~ s/\A../zz/r,
                 'pve-msa1-200-d0');

    my $snaps = $P->volume_snapshot_list($scfg, $store, 'vm-100-disk-0');
    is_deeply([ map { $_->{name} } @$snaps ], ['before'],
        "PVE sees its own snapshot by the name it gave, and not the marker or an operator's");

    is_deeply($P->_array_list_base_snapshots($scfg, $store, 'pve-msa1-'), ['pve-msa1-100-d0'],
        'the template is found by its marker, through the parent');
});

# ---------------------------------------------------------------------------
# _array_snapshot_delete
#
# BlockBase's name gate has accepted the snapshot by its storage tag: ten
# bits, enough to refuse a neighbour's snapshot without asking the array, not
# enough to authorise a delete. The plugin asks the array what the snapshot
# was taken of — from 'show snapshots', whose 'volume-parent' is a NAME, never
# from a 'show volumes' row, whose 'volume-parent' is a serial number — and
# deletes only when that parent is a volume of this storage AND the snapshot's
# name recomputes from it.
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0');
    my $snap = add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'a'), 'pve-msa1-100-d0');
    my $mark = add_snapshot($N->encode_base_snapshot_name('pve-msa1-100-d0'), 'pve-msa1-100-d0');

    ok(eval { $P->_array_snapshot_delete($scfg, $store, $snap); 1 },
        'our snapshot of our volume deletes')
        or diag($@);
    ok(!$VOL{$snap}, '... and is gone');
    ok(sent(qr/^delete snapshot \Q$snap\E$/), "... with 'delete snapshot <name>'");

    ok(eval { $P->_array_snapshot_delete($scfg, $store, $mark); 1 },
        'so does our template marker') or diag($@);

    delete $VOL{$snap};
    @LOG = ();
    ok($P->_array_snapshot_delete($scfg, $store, $snap),
        'a snapshot that is already gone is a completed delete');
    ok(sent_none(qr/^delete /), '... without asking the array to delete anything');
});

block(sub {
    # The volumes row's 'volume-parent' is a serial number. If it were read
    # instead of the snapshots row, a genuine snapshot could never be proved
    # and every delete would be refused; and a volumes row that happened to
    # carry a name would be trusted over the basetype that defines it.
    reset_array();
    add_volume('pve-msa1-100-d0');
    add_volume('pve-msa1-101-d0');
    my $snap = add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'a'), 'pve-msa1-100-d0');

    like(volume_row($snap)->{'volume-parent'}, qr/\A00c0ff5a/,
        "(the volumes row's volume-parent is the parent's serial number)");

    # Now the snapshots basetype says 101, and a volumes row says 100.
    $VOL{$snap}{parent} = 'pve-msa1-101-d0';
    $ROW_EXTRA{volume}{$snap} = { 'volume-parent' => 'pve-msa1-100-d0' };
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $snap); 1 },
        "the parent is read from 'show snapshots', and a volumes row naming a"
      . ' parent that would pass is not believed');
    like($@, qr/taken of 'pve-msa1-101-d0'/, '... and the refusal names what the array said');
    ok($VOL{$snap}, '... and the snapshot is still there');
});

block(sub {
    # A snapshot correctly named for a volume of ANOTHER storage. The name
    # recomputes from its parent, so only the ownership gate on the parent
    # stands between this storage and another storage's data.
    reset_array();
    add_volume('pve-msa2-100-d0');
    my $theirs = add_snapshot($N->encode_snapshot_name('pve-msa2-100-d0', 'a'), 'pve-msa2-100-d0');
    ok($N->snapshot_belongs_to($theirs, 'pve-msa2-100-d0'), '(it does belong to its parent)');

    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $theirs); 1 },
        "another storage's snapshot is refused by this one");
    like($@, qr/Refusing to delete snapshot.*not a volume of storage 'msa1'/s, '... saying why');
    ok($VOL{$theirs} && sent_none(qr/^delete /), '... and nothing was deleted');

    # Nor an operator's volume that merely looks like one of ours to a prefix.
    add_volume('pve-msa1-oper');
    my $op = add_snapshot('ab' . 'cdefgh-a', 'pve-msa1-oper');
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $op); 1 },
        'a snapshot of a volume this plugin did not name is refused');
});

block(sub {
    # A name of the right shape, with this storage's tag, hung off a volume of
    # this storage — but not the name this plugin would give a snapshot of it.
    reset_array();
    add_volume('pve-msa1-100-d0');
    my $forged = add_snapshot($N->storage_tag($store) . 'aaaaaa-a', 'pve-msa1-100-d0');
    ok($N->is_pve_managed_volume($forged, $store),
        "(BlockBase's name gate would let it through)");
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $forged); 1 },
        'a snapshot whose name does not recompute from its parent is refused');
    ok($VOL{$forged}, '... and stays');
});

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0');
    my $snap = add_snapshot($N->encode_snapshot_name('pve-msa1-100-d0', 'a'), 'pve-msa1-100-d0');

    # Exists by its exact name, but the pool's listing does not carry it.
    $ROW_EXTRA{snapshot}{$snap} = { name => 'something-else' };
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $snap); 1 },
        "a snapshot the pool's listing does not report is refused");
    like($@, qr/does not say which volume/, '... because nothing says what it was taken of');
    %ROW_EXTRA = ();

    # The row is there but names no parent.
    $ROW_EXTRA{snapshot}{$snap} = { 'volume-parent' => '' };
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $snap); 1 },
        'a row without a parent is refused');
    %ROW_EXTRA = ();

    # The snapshot is in pool A; a storage on pool B does not see it there.
    ok(!eval { $P->_array_snapshot_delete({ %$scfg, 'msa-pool' => 'B' }, $store, $snap); 1 },
        "a storage on another pool cannot prove it and does not delete it");

    # The listing fails: "could not ask" is not "not ours, skip" and not "gone".
    push @FAIL, [qr/^show snapshots/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $snap); 1 },
        'a failed snapshot listing fails the delete');
    @FAIL = ();
    push @FAIL, [qr/^show volumes/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_snapshot_delete($scfg, $store, $snap); 1 },
        'and so does a failed existence check, which must not read as "already gone"');
    @FAIL = ();
    ok($VOL{$snap} && sent_none(qr/^delete /), '... and nothing was deleted by any of them');
});

# ---------------------------------------------------------------------------
# Snapshot create, get, rollback; clone
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    add_volume('pve-msa1-100-d0');
    my $snap = $N->encode_snapshot_name('pve-msa1-100-d0', 'a');

    $P->_array_snapshot_create($scfg, $store, 'pve-msa1-100-d0', $snap);
    ok(sent(qr/^create snapshots volumes pve-msa1-100-d0 \Q$snap\E$/),
        "a snapshot is 'create snapshots volumes <volume> <name>'");
    is($P->_array_snapshot_get($scfg, $store, $snap)->{name}, $snap,
        'and is found again by its exact name');
    is($P->_array_snapshot_get($scfg, $store, 'nosuch'), undef, 'an absent one is undef');

    ok(eval { $P->_array_snapshot_rollback($scfg, $store, 'pve-msa1-100-d0', $snap); 1 },
        "a rollback is accepted by an array that requires 'prompt yes'") or diag($@);
    ok(sent(qr/^rollback volume prompt yes snapshot \Q$snap\E pve-msa1-100-d0$/),
        '... with the snapshot before the volume, as documented');
});

block(sub {
    reset_array();
    add_volume('pve-msa1-200-d0');
    my $mark = add_snapshot($N->encode_base_snapshot_name('pve-msa1-200-d0'), 'pve-msa1-200-d0');

    is($P->_array_clone($scfg, $store, $mark, 'pve-msa1-201-d0'), 'pve-msa1-201-d0',
        'a clone is made');
    is($VOL{'pve-msa1-201-d0'}{parent}, $mark,
        '... as a snapshot of the marker, so no data is copied');

    @LOG = ();
    ok(!eval { $P->_array_clone($scfg, $store, 'nosuch', 'pve-msa1-202-d0'); 1 },
        'a clone of a source that is not there is an error');
    ok(sent_none(qr/^create /), '... and nothing was created');

    reset_array();
    local $FAST_CLOCK = 1;
    add_volume('pve-msa1-200-d0');
    $HIDDEN{'pve-msa1-201-d0'} = 2;
    ok(eval { $P->_array_clone($scfg, $store, 'pve-msa1-200-d0', 'pve-msa1-201-d0'); 1 },
        'a clone the array is slow to list is waited for before it is mapped (rule 23)')
        or diag($@);
});

# ---------------------------------------------------------------------------
# Initiators and identities
# ---------------------------------------------------------------------------

block(sub {
    no warnings 'redefine';
    my @wwpns;
    local *PVE::Storage::Custom::HPEMSAPlugin::get_initiator_name = sub { $IQN };
    local *PVE::Storage::Custom::HPEMSAPlugin::get_fc_wwpns_raw = sub { [@wwpns] };
    # The real _initiator_ids, with only the node's ports stubbed.
    local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids = $REAL_INITIATOR_IDS;
    use warnings 'redefine';

    is_deeply($P->_initiator_ids($scfg), [$IQN], "on iSCSI, the node's IQN");

    @wwpns = ('100000109b643c08', '100000109b643c09');
    is_deeply($P->_initiator_ids({ %$scfg, 'hpe-protocol' => 'fc' }), \@wwpns,
        "on FC, the node's online WWPNs, run together");

    @wwpns = ();
    ok(!eval { $P->_initiator_ids({ %$scfg, 'hpe-protocol' => 'fc' }); 1 },
        'FC with no online port is an error, not an empty host');
    like($@, qr/No online FC HBA ports/, '... saying so');

    is_deeply($P->_mapping_identities({ %$scfg, 'hpe-protocol' => 'fc' }, $HOST), [$HOST],
        'an identity list survives a node without initiators: the host name alone');
});

is_deeply($P->_mapping_identities($scfg, $HOST), [$HOST, $IQN],
    "a mapping is recognised by the host name or by this node's initiator");

# ---------------------------------------------------------------------------
# _array_ensure_host
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    is($P->_array_ensure_host($scfg, $store), $HOST, 'a node without a host gets one');
    ok(sent(qr/^create host initiators \Q$IQN\E \Q$HOST\E$/),
        "... 'create host initiators <ids> <name>', the name last");
    is_deeply($HOSTS{$HOST}, [$IQN], '... holding this node\'s initiator');

    @LOG = ();
    is($P->_array_ensure_host($scfg, $store), $HOST, 'a second activation finds it');
    ok(sent_none(qr/^(?:create|add) /), '... and sends no change');
});

block(sub {
    # A node that gained an initiator.
    reset_array();
    $HOSTS{$HOST} = [$IQN];
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids = sub { [$IQN, $IQN2] };
    use warnings 'redefine';

    is($P->_array_ensure_host($scfg, $store), $HOST, 'a host missing an initiator is reused');
    ok(sent(qr/^add host-members initiators \Q$IQN2\E \Q$HOST\E$/),
        '... and only the missing initiator is added to it');
    ok(sent_none(qr/^create host/), '... without creating another host');

    # The missing one belongs to another node's host.
    reset_array();
    $HOSTS{$HOST} = [$IQN];
    $HOSTS{'pve-pve-other'} = [$IQN2];
    ok(!eval { $P->_array_ensure_host($scfg, $store); 1 },
        "an initiator held by another node's host is not taken");
    like($@, qr/Failed to attach.*\Q$IQN2\E.*another host/s, '... and the error names it');
    is_deeply($HOSTS{'pve-pve-other'}, [$IQN2], '... which keeps it');
});

block(sub {
    reset_array();
    push @FAIL, [qr/^create host/, 'The command is not supported.', -10001];
    ok(!eval { $P->_array_ensure_host($scfg, $store); 1 }, 'any other refusal fails too');
    like($@, qr/Failed to create host '\Q$HOST\E' on the array/, '... naming the host');
    unlike($@, qr/another\s+host object/, '... without guessing at a cause');
});

# ---------------------------------------------------------------------------
# The node already is a host object, under a name somebody else chose, with a
# volume mapped to it - the state the first real MSA was in. Names and ids here
# are made up.
# ---------------------------------------------------------------------------
my @WW = ('10000090fa000a01', '10000090fa000a02');
my @OTHER = ('10000090fa000b01', '10000090fa000b02');
my $fc = { %$scfg, 'hpe-protocol' => 'fc' };

# $want: what this node logs in with. $all: every FC port it has, up or not.
sub adopting {
    my ($want, $all, $code) = @_;
    reset_array();
    $P->_forget_resolved_host($store);
    $P->_unpublish_resolved_host($store);
    my @warned;
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPEMSAPlugin::_initiator_ids = sub { [@$want] };
    local *PVE::Storage::Custom::HPEMSAPlugin::get_fc_wwpns_raw = sub { [@$all] };
    local *PVE::Storage::Custom::HPEMSAPlugin::get_initiator_name = sub { $IQN };
    local *PVE::Storage::Custom::HPEMSAPlugin::_warn_once =
        sub { push @warned, "$_[2]: $_[3]"; 1 };
    local $PVE::Storage::Custom::HPE::Common::BlockBase::CURRENT_STOREID = $store;
    use warnings 'redefine';
    block(sub { $code->(\@warned) });
    $P->_forget_resolved_host($store);
    $P->_unpublish_resolved_host($store);
    return;
}

adopting(\@WW, \@WW, sub {
    my ($warned) = @_;
    $HOSTS{LAB_SRV_A} = [@OTHER];
    $HOSTS{LAB_SRV_B} = [map { uc } @WW];
    add_volume('existing-vol');
    push @MAPS, map { { volume => 'existing-vol', target => "host:$_", lun => 1 } }
                    qw(LAB_SRV_A LAB_SRV_B);

    is($P->_array_ensure_host($fc, $store), 'LAB_SRV_B',
        "the host that holds exactly this node's initiators is used");
    ok(sent_none(qr/^(?:create|add|remove|set|delete|map|unmap) /),
        '... and nothing on the array was changed to do it');
    is($P->_host_name($fc, $store), 'LAB_SRV_B', '... and is where mappings now go');
    is_deeply($P->_published_hosts($store), ['LAB_SRV_B'], '... published for the other nodes');
    is(scalar(grep { /^host-adopted: .*LAB_SRV_B/s } @$warned), 1, '... and said once');

    $P->_array_ensure_host($fc, $store);
    is(scalar(grep { /^host-adopted:/ } @$warned), 1, '... not again on the next check');

    # The other node, as it would publish itself.
    my $file = $P->_published_host_file($store, 'other-node');
    open(my $fh, '>', $file) or die "$file: $!";
    print {$fh} "LAB_SRV_A\n";
    close($fh);

    add_volume('pve-msa1-100-d0');
    my ($mapped, $failed) = $P->_map_to_all_hosts($fc, $store, 'pve-msa1-100-d0');
    is_deeply([ sort @$mapped ], [qw(LAB_SRV_A LAB_SRV_B)],
        'a new disk is mapped to both nodes, under the names the array has for them');
    is_deeply($failed, [], '... with none refused');
    my %lun = map { ("$_->{volume} $_->{target}" => $_->{lun}) } @MAPS;
    is($lun{'pve-msa1-100-d0 host:LAB_SRV_B'}, 2, "... past the LUN the customer's volume has");
    is(scalar(grep { $_->{volume} eq 'existing-vol' } @MAPS), 2, "... whose own mappings are untouched");
    unlink($file);
});

adopting([$WW[0]], \@WW, sub {
    # One port down: the host still lists it, and it is still this node's.
    $HOSTS{LAB_SRV_B} = [@WW];
    is($P->_array_ensure_host($fc, $store), 'LAB_SRV_B',
        'a port that is down does not make the host somebody else\'s');
});

adopting(\@WW, \@WW, sub {
    my ($warned) = @_;
    $HOSTS{LAB_SRV_B} = [$WW[0]];
    is($P->_array_ensure_host($fc, $store), 'LAB_SRV_B', 'a host with one of two ports is used');
    is_deeply($HOSTS{LAB_SRV_B}, [$WW[0]], '... and not changed');
    ok(scalar(grep { /^host-adopted-missing:.*\Q$WW[1]\E/s } @$warned), '... and the missing port is named');
});

adopting(\@WW, \@WW, sub {
    $HOSTS{'ALL-NODES'} = [@WW, $OTHER[0]];
    ok(!eval { $P->_array_ensure_host($fc, $store); 1 },
        "a host that also holds another machine's initiator is NOT used");
    like($@, qr/'ALL-NODES'.*\Q$OTHER[0]\E/s, '... naming the host and that initiator');
    like($@, qr/Do not delete/, '... and warning against deleting a host in use');
    is($P->_resolved_host_name($store), undef, '... and nothing is recorded');
    ok(sent_none(qr/^(?:create|add|map) /), '... and nothing is sent');
});

adopting(\@WW, \@WW, sub {
    $HOSTS{h1} = [$WW[0]];
    $HOSTS{h2} = [$WW[1]];
    ok(!eval { $P->_array_ensure_host($fc, $store); 1 }, 'a node spread over two hosts is refused');
    like($@, qr/'h1' has \Q$WW[0]\E.*'h2' has \Q$WW[1]\E/s, '... saying which is where');
});

adopting(\@WW, \@WW, sub {
    $HOSTS{LAB_SRV_B} = [@WW];
    ok(!eval { $P->_array_ensure_host({ %$fc, 'hpe-host-mode' => 'shared' }, $store); 1 },
        "'shared' mode does not take one node's host for the cluster's");
    like($@, qr/per-node/, '... and names the mode that would');
});

for my $bad ('my host', "\x{4e3b}\x{6a5f}", '-x') {
    adopting(\@WW, \@WW, sub {
        $HOSTS{$bad} = [@WW];
        ok(!eval { $P->_array_ensure_host($fc, $store); 1 }, 'a name unfit for a command is refused');
        like($@, qr/Rename it/, '... with what to do');
    });
}

adopting(\@WW, \@WW, sub {
    # The listing leaves out a member: what else is in it is not known.
    $HOSTS{LAB_SRV_B} = [@WW];
    no warnings 'redefine';
    my $real = \&host_rows;
    local *main::host_rows = sub { my $r = $real->(); $_->{'member-count'} = 3 for @$r; $r };
    use warnings 'redefine';
    ok(!eval { $P->_array_ensure_host($fc, $store); 1 },
        'a host whose member count does not match its members is not used');
    like($@, qr/could not be read with certainty/, '... and says so');
});

adopting(\@WW, \@WW, sub {
    # Refused for the initiator, with the holder nowhere in the listing.
    $HOSTS{hidden} = [@WW];
    no warnings 'redefine';
    local *main::host_rows = sub { [] };
    use warnings 'redefine';
    ok(!eval { $P->_array_ensure_host($fc, $store); 1 }, 'a refusal with -10388 fails');
    like($@, qr/already in another host object/,
        '... and is explained by its code, though its words are Chinese');
});

adopting(\@WW, \@WW, sub {
    # The operator renames the host to this plugin's own name afterwards.
    $HOSTS{LAB_SRV_B} = [@WW];
    $P->_array_ensure_host($fc, $store);
    $HOSTS{$HOST} = delete $HOSTS{LAB_SRV_B};
    is($P->_array_ensure_host($fc, $store), $HOST, 'a host renamed to the generated name is found');
    is($P->_host_name($fc, $store), $HOST, '... and the old name is no longer mapped to');
    is_deeply($P->_published_hosts($store), [], '... nor published');
});

adopting(\@WW, \@WW, sub {
    # Somebody mapped a volume to the bare WWPN of an adopted host.
    $HOSTS{LAB_SRV_B} = [@WW];
    $P->_array_ensure_host($fc, $store);
    add_volume('by-hand');
    push @MAPS, { volume => 'by-hand', target => "initiator:$WW[0]", lun => 1 };
    add_volume('pve-msa1-101-d0');
    $P->_array_map_to_host($fc, 'pve-msa1-101-d0', 'LAB_SRV_B');
    my ($m) = grep { $_->{volume} eq 'pve-msa1-101-d0' } @MAPS;
    is($m->{lun}, 2, "a LUN taken by one of this node's bare initiators is not handed out");
});

block(sub {
    # The array refuses the create because the name is taken, and the second
    # lookup finds the host after all: carry on, and settle the initiators.
    reset_array();
    $HOSTS{$HOST} = [];
    $INITIATORS{lc $IQN} = 1;
    my $calls = 0;
    my @warnings;
    no warnings 'redefine';
    local *Test::MSA::host_get_by_name = sub {
        my $self = shift;
        return undef if $calls++ == 0;
        return $self->PVE::Storage::Custom::HPE::MSA::API::host_get_by_name(@_);
    };
    use warnings 'redefine';
    local $SIG{__WARN__} = sub { push @warnings, @_ };

    is($P->_array_ensure_host($scfg, $store), $HOST,
        'a host the first lookup missed is used once the array says it exists');
    is($calls, 2, '... found by looking a second time');
    ok(sent(qr/^add host-members initiators \Q$IQN\E \Q$HOST\E$/),
        "... and this node's initiator is attached to it");
    is_deeply([ grep { /does not report it/ } @warnings ], [],
        '... without the warning meant for a host that stays invisible');
});

block(sub {
    reset_array();
    $HOSTS{$_} = [] for ('pve-pve-a', 'pve-pve-b', 'other-host');
    is_deeply([ sort map { $_->{name} } @{ $P->_array_list_hosts($scfg, 'pve-pve-') } ],
        ['pve-pve-a', 'pve-pve-b'], 'listing hosts by prefix leaves out the rest');
    is(scalar(@{ $P->_array_list_hosts($scfg) }), 3, '... and without one returns them all');
});

# ---------------------------------------------------------------------------
# Mapping
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    $HOSTS{$HOST} = [$IQN];
    $HOSTS{'pve-pve-other'} = [$IQN2];
    add_volume($_) for map { "pve-msa1-100-d$_" } 0 .. 3;

    ok($P->_array_map_to_host($scfg, 'pve-msa1-100-d0', $HOST), 'a volume maps');
    ok(sent(qr/^map volume access rw initiator \Q$HOST\E\.\* lun 1 pve-msa1-100-d0$/),
        "... to '<host>.*', never the bare name, at the lowest LUN");

    @LOG = ();
    ok($P->_array_map_to_host($scfg, 'pve-msa1-100-d0', $HOST), 'mapping it again succeeds');
    ok(sent_none(qr/^map /), '... without sending another map, which would take a second LUN');

    $P->_array_map_to_host($scfg, 'pve-msa1-100-d1', $HOST);
    ok(sent(qr/^map volume .* lun 2 pve-msa1-100-d1$/),
        "the next volume takes the next LUN, past this host's LUN 1");

    $P->_array_map_to_host({ %$scfg, 'msa-lun-id-base' => 10 }, 'pve-msa1-100-d2', $HOST);
    ok(sent(qr/^map volume .* lun 10 pve-msa1-100-d2$/), 'msa-lun-id-base is honoured');

    ok($P->_array_is_mapped($scfg, 'pve-msa1-100-d0', $HOST), 'a mapped volume reads as mapped');
    ok(!$P->_array_is_mapped($scfg, 'pve-msa1-100-d3', $HOST),
        'an unmapped one does not, its default-mapping placeholder notwithstanding');

    # _map_to_all_hosts pre-maps a new volume to the OTHER nodes' hosts, and
    # asks _array_is_mapped / _array_map_to_host about each of them by name.
    # _mapping_identities adds THIS node's initiators whatever host is asked
    # about, so a volume mapped to this node reads as mapped to every node.
    {
        ok(!$P->_array_is_mapped($scfg, 'pve-msa1-100-d0', 'pve-pve-other'),
            'a volume mapped to this node is not reported as mapped to another');
        @LOG = ();
        $P->_array_map_to_host($scfg, 'pve-msa1-100-d0', 'pve-pve-other');
        ok(sent(qr/^map volume access rw initiator pve-pve-other\.\* lun \d+ pve-msa1-100-d0$/),
            "... so mapping it to another node's host sends that map");
    }
    @MAPS = grep { $_->{target} ne 'host:pve-pve-other' } @MAPS;

    # The same thing seen from BlockBase: a new disk mapped to this node and,
    # best effort, to the other node's host.
    add_volume('pve-msa1-100-d4');
    my ($ok_hosts) = $P->_map_to_all_hosts($scfg, $store, 'pve-msa1-100-d4');
    ok((grep { $_ eq 'pve-pve-other' } @$ok_hosts),
        '(_map_to_all_hosts reports the other node as mapped)');
    {
        ok((grep { $_->{volume} eq 'pve-msa1-100-d4' && $_->{target} eq 'host:pve-pve-other' }
                 @MAPS),
            '... and the array has that mapping');
    }

    # An operator mapped this node's initiator directly: the row has no host
    # nickname, only the IQN. The node can use it, so it is mapped.
    push @MAPS, { volume => 'pve-msa1-100-d3', target => 'initiator:' . lc($IQN), lun => 20 };
    ok($P->_array_is_mapped($scfg, 'pve-msa1-100-d3', $HOST),
        "a mapping to this node's initiator counts as mapped to this node");
    @LOG = ();
    ok($P->_array_map_to_host($scfg, 'pve-msa1-100-d3', $HOST),
        '... and mapping it to this node is then a no-op');
    ok(sent_none(qr/^map /), '... which sends nothing');
});

block(sub {
    reset_array();
    $HOSTS{$HOST} = [$IQN, $IQN2];
    $HOSTS{'pve-pve-other'} = ['iqn.1993-08.org.debian:01:other'];
    $INITIATORS{'iqn.1993-08.org.debian:01:loose'} = 1;
    add_volume('pve-msa1-100-d0');
    push @MAPS, { volume => 'pve-msa1-100-d0', target => "host:$HOST", lun => 1 },
                { volume => 'pve-msa1-100-d0', target => 'host:pve-pve-other', lun => 1 },
                { volume => 'pve-msa1-100-d0',
                  target => 'initiator:iqn.1993-08.org.debian:01:loose', lun => 5 };

    is_deeply([ sort @{ $P->_array_mapped_hosts($scfg, 'pve-msa1-100-d0') } ],
        [ sort $HOST, 'pve-pve-other', 'iqn.1993-08.org.debian:01:loose' ],
        'every host the volume is mapped to, once each though a host has two initiators,'
      . ' an initiator mapped on its own by its id, and never the placeholder row');

    @LOG = ();
    is_deeply($P->_array_mapped_hosts($scfg, 'pve-msa1-100-d9'), [],
        'a volume that is not there is mapped to nothing');
    ok(sent_none(qr/^show maps/), '... and its mappings are not asked for');

    push @FAIL, [qr/^show volumes/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_mapped_hosts($scfg, 'pve-msa1-100-d0'); 1 },
        'when the array cannot be asked, that is an error: free_image refuses on it'
      . ' rather than deleting a volume still mapped somewhere');
});

# ---------------------------------------------------------------------------
# _array_unmap_from_host
#
# free_image unmaps from every name _array_mapped_hosts returned, and that is
# a host name OR an initiator id. The CLI tells the two apart by a suffix:
# '<name>.*' is a host, a bare name an initiator (rule 37; HPE 2070 CLI
# Reference, "Specifying initiators and hosts").
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    $HOSTS{$HOST} = [$IQN];
    add_volume('pve-msa1-100-d0');
    add_volume('pve-msa1-100-d1');
    push @MAPS, { volume => 'pve-msa1-100-d0', target => "host:$HOST", lun => 1 };

    ok($P->_array_unmap_from_host($scfg, 'pve-msa1-100-d0', $HOST), 'a mapped volume unmaps');
    ok(sent(qr/^unmap volume initiator \Q$HOST\E\.\* pve-msa1-100-d0$/),
        "... from '<host>.*'");
    ok(!mapped('pve-msa1-100-d0'), '... and the mapping is gone');

    @LOG = ();
    ok($P->_array_unmap_from_host($scfg, 'pve-msa1-100-d0', $HOST),
        'unmapping a volume that is already unmapped succeeds');
    ok(sent_none(qr/^unmap /), '... without asking the array to');

    @LOG = ();
    ok($P->_array_unmap_from_host($scfg, 'pve-msa1-100-d9', $HOST),
        'unmapping a volume that is not there succeeds');
    ok(sent_none(qr/^unmap |^show maps/), '... without asking about its mappings');

    push @FAIL, [qr/^show volumes/, 'Unable to communicate with the storage controller.', -10500];
    ok(!eval { $P->_array_unmap_from_host($scfg, 'pve-msa1-100-d1', $HOST); 1 },
        'an array that cannot say whether the volume exists is an error, not "unmapped"');
});

block(sub {
    # An initiator mapped by its id, with no host nickname: free_image hands
    # _array_unmap_from_host the id, as _array_mapped_hosts reported it.
    my $loose = 'iqn.1993-08.org.debian:01:loose';
    reset_array();
    $INITIATORS{$loose} = 1;
    add_volume('pve-msa1-100-d0');
    push @MAPS, { volume => 'pve-msa1-100-d0', target => "initiator:$loose", lun => 5 };

    is_deeply($P->_array_mapped_hosts($scfg, 'pve-msa1-100-d0'), [$loose],
        '(the mapping is reported by the initiator id)');

    my $ok = eval { $P->_array_unmap_from_host($scfg, 'pve-msa1-100-d0', $loose); 1 };
    my $err = $@;
    my ($cmd) = sent(qr/^unmap volume /);
    {
        is($cmd, "unmap volume initiator $loose pve-msa1-100-d0",
            'an initiator id is sent bare, which is how the CLI names an initiator');
        ok($ok, '... and the unmap succeeds') or diag($err);
        ok(!mapped('pve-msa1-100-d0'), '... leaving the volume unmapped');
    }

    # This node's initiator, mapped by an operator without a host: the row
    # matches this node only through _mapping_identities, and unmapping the
    # host name addresses a mapping that does not exist.
    reset_array();
    $HOSTS{$HOST} = [$IQN];
    add_volume('pve-msa1-100-d1');
    push @MAPS, { volume => 'pve-msa1-100-d1', target => 'initiator:' . lc($IQN), lun => 6 };
    $ok = eval { $P->_array_unmap_from_host($scfg, 'pve-msa1-100-d1', $HOST); 1 };
    $err = $@;
    {
        ok($ok && !mapped('pve-msa1-100-d1'),
            "a mapping found through this node's initiator is removed through it")
            or diag($err);
    }
});

# ---------------------------------------------------------------------------
# Portals
# ---------------------------------------------------------------------------

block(sub {
    reset_array();
    my $portals = $P->_array_get_portals($scfg, status => 1);
    is_deeply([ map { $_->{portal} } @$portals ], ['10.0.0.11:3260'],
        "the array's usable iSCSI portals, from the embedded iscsi-port address");
    is($portals->[0]{iqn}, 'iqn.2015-11.com.hpe:storage.msa2070.fake', '... with the target IQN');
});

done_testing();

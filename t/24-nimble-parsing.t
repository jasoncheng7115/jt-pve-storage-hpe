#!/usr/bin/perl
# HPE Nimble rows with missing, renamed and wrongly typed fields.
#
# Every field name in Nimble::API comes from HPE's documentation and SDKs,
# not from an array, so some of them will be wrong or arrive as another type.
# What this asks, field by field, is that a wrong one FAILS SAFE: an unknown
# size is undef rather than 0, an unreadable 'online' is "not known" rather
# than false, a WWID is built only from a real serial number, a mapping with
# no igroup is reported as granting everyone rather than as nobody's, a job
# with a junk result is not a success. And that nothing dies on junk where
# "unknown" is an answer. (The t/14-parsing.t of this family.)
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
use HTTP::Response;
use HTTP::Headers;
use JSON;

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::HPE::Nimble::API;

my $API = 'PVE::Storage::Custom::HPE::Nimble::API';
my $MIB = 1024 * 1024;

# What a JSON decoder can put in a field, and a few things it cannot.
my @JUNK = (
    undef, '', ' ', 0, '0', -1, '-1', 'null', 'undefined', 'N/A', '-',
    [], {}, [1], { a => 1 }, "\n", "\0", 'x' x 10_000, '0 but true',
    '1e10', 'NaN', 'Infinity', '12abc', '1.5', JSON::true, JSON::false,
    [ 'ABCDEF0123456789abcdef0123456789' ], { serial => 'x' },
);

sub describe {
    my ($v) = @_;
    return 'undef' unless defined $v;
    return 'JSON ' . ($v ? 'true' : 'false') if JSON::is_bool($v);
    return ref($v) . ' ref' if ref($v);
    (my $shown = substr($v, 0, 12)) =~ s/([^\x20-\x7e])/sprintf('\\x%02x', ord $1)/ge;
    return "'$shown'" . (length($v) > 12 ? '...' : '');
}

{
    package StubUA;
    sub new { bless { handler => $_[1] }, $_[0] }
    sub timeout { 15 }
    sub default_header { return }
    sub request {
        my ($self, $req) = @_;
        my %q = $req->uri->query_form;
        return $self->{handler}->($req->method, $req->uri->path, \%q);
    }
}

sub reply {
    my ($body, $code) = @_;
    return HTTP::Response->new($code // 200, undef,
        HTTP::Headers->new('Content-Type' => 'application/json'), encode_json($body));
}

sub api_with {
    my ($handler) = @_;
    my $ua = StubUA->new(sub {
        my ($method, $path, $q) = @_;
        return reply({ data => { session_token => 'AbCdEf0123456789AbCdEf0123456789',
                                 id => '1f' . ('0' x 40) } }, 201)
            if $method eq 'POST' && $path eq '/v1/tokens';
        return reply({}) if $method eq 'DELETE' && $path =~ m{^/v1/tokens/};
        return $handler->($method, $path, $q);
    });
    return $API->new(portal => '10.0.0.9', username => 'u', password => 'p',
        storeid => 'nim1', type => 'hpenimble', ua => $ua, retries => 1,
        logger => sub { });
}

sub listing { reply({ startRow => 0, totalRows => scalar(@_), data => [ @_ ] }) }

my $api = api_with(sub { listing() });

# ---------------------------------------------------------------------------
# Values read off one row
# ---------------------------------------------------------------------------

for my $v (@JUNK) {
    my $d = describe($v);
    my $plain_digits = defined($v) && !ref($v) && $v =~ /\A\d+\z/;

    my $size = $api->volume_size({ size => $v });
    if ($plain_digits) {
        is($size, $v * $MIB, "size $d is read as MiB");
    } else {
        is($size, undef, "size $d is unknown, not 0");
    }

    my $used = $api->volume_used({ vol_usage_mapped_bytes => $v, total_usage_bytes => $v });
    ok(!defined($used) || $plain_digits, "used $d is unknown unless it is a number");

    my $conn = $api->volume_num_connections({ num_connections => $v });
    ok(!defined($conn) || $plain_digits,
        "num_connections $d is unknown unless it is a number — never 0 by default");

    my $online = $api->volume_is_online({ online => $v });
    ok(!defined($online) || $online == 0 || $online == 1, "online $d is 0, 1 or unknown");
    ok(!($online // 0) || (JSON::is_bool($v) && $v) || (defined $v && !ref $v && $v =~ /\A(?:1|true)\z/i),
        "online $d is not taken as true");

    is($api->volume_wwid({ serial_number => $v }), undef, "serial $d makes no WWID");

    my $name = $api->host_name({ name => $v });
    ok(!defined($name) || (!ref($v) && length $v), "igroup name $d is a string or nothing");

    ok(!$api->host_has_initiator({ iscsi_initiators => $v, fc_initiators => $v },
        'iqn.1993-08.org.debian:01:abc'), "initiator lists $d contain nothing");
    ok(!$api->host_has_initiator({ iscsi_initiators => [ { iqn => $v } ],
        fc_initiators => [ { wwpn => $v } ] }, '10:00:00:90:fa:00:00:01'),
        "an initiator $d matches nothing");
    ok(!$api->host_has_initiator({ iscsi_initiators => [ { iqn => 'iqn.x:y' } ] }, $v),
        "nothing matches the initiator $d");

    is($api->normalize_wwpn($v), undef, "WWPN $d is not a WWPN");
}

ok(!$api->volume_size(undef) && !$api->volume_size('row') && !$api->volume_size([]),
    'a row that is not a hash has no size');

# ---------------------------------------------------------------------------
# The group's settings
# ---------------------------------------------------------------------------

for my $v (@JUNK) {
    my $d = describe($v);
    my $s = $api->group_settings(group => {
        map { $_ => $v } qw(group_target_enabled group_target_name iscsi_enabled
            fc_enabled unique_name_enabled autoclean_unmanaged_snapshots_enabled
            group_snapshot_ttl version_current name default_iscsi_target_scope) });
    for my $flag (qw(group_target_enabled unique_name_enabled autoclean_unmanaged_snapshots_enabled)) {
        my $got = $s->{$flag};
        ok(!defined($got) || $got eq '0' || $got eq '1', "$flag from $d is 0, 1 or unknown");
        ok(!$got || (JSON::is_bool($v) && $v), "$flag from $d is not taken as on")
            if defined $v && !(defined $v && !ref $v && $v =~ /\A(?:1|true)\z/i);
    }
    ok(!defined($s->{group_target_name}) || !ref($s->{group_target_name}),
        "group_target_name from $d is a string or nothing");
}

# ---------------------------------------------------------------------------
# Rows in listings
# ---------------------------------------------------------------------------

my $VOL = '06' . ('0' x 39) . '1';
my $VOLROW = { id => $VOL, name => 'pve-nim1-100-disk0', num_snaps => 0 };

for my $v (@JUNK) {
    my $d = describe($v);
    my $a = api_with(sub {
        my ($method, $path) = @_;
        return listing($VOLROW) if $path eq '/v1/volumes/detail';
        return listing($v, { id => '0e' . ('0' x 40), vol_id => $VOL,
            initiator_group_id => $v, initiator_group_name => $v, lun => $v })
            if $path eq '/v1/access_control_records/detail';
        return listing($v, { id => '04' . ('0' x 40), name => 's', vol_id => $v })
            if $path eq '/v1/snapshots/detail';
        return listing();
    });

    my $m = eval { $a->volume_mappings('pve-nim1-100-disk0') };
    ok($m, "ACR rows with $d do not break the mapping listing") or diag($@);
    for my $row (@{ $m // [] }) {
        ok(!defined($row->{lun}) || $row->{lun} =~ /\A\d+\z/, "... a LUN from $d is a number or unknown");
        if (!defined $row->{host}) {
            is($row->{everyone}, 1, "... an ACR whose igroup is $d is reported as granting EVERY initiator");
        }
    }
    ok(!$a->is_mapped('pve-nim1-100-disk0', 'pve-c1-n1'),
        "... and is not mistaken for a mapping to this node");

    my $snaps = eval { $a->snapshot_list(volume => 'pve-nim1-100-disk0') };
    ok($snaps, "snapshot rows with vol_id $d do not break the listing") or diag($@);
    my $plain = defined($v) && !ref($v) && length($v);
    # A junk HASH is itself a row that does not say which volume it is of.
    is(scalar(@{ $snaps // [] }), ($plain ? 0 : 1) + (ref($v) eq 'HASH' ? 1 : 0),
        $plain ? "... a row naming another volume ($d) is dropped"
               : "... a row that does not say ($d) is kept (rule 38)");
}

# Portals and FC targets out of junk.
for my $v (@JUNK) {
    my $d = describe($v);
    my $a = api_with(sub {
        my ($method, $path) = @_;
        return listing({ id => '00a', group_target_enabled => JSON::true,
                         group_target_name => 'iqn.2007-11.com.nimblestorage:g' })
            if $path eq '/v1/groups/detail';
        return listing($v, { role => 'active', subnet_list => [ $v, { label => 'd', type => 'data' },
                                                                 { label => $v, type => $v } ],
                             array_list => [ $v, { nic_list => $v },
                                 { nic_list => [ $v, { data_ip => $v, subnet_label => 'd' },
                                                     { data_ip => '10.1.0.1', subnet_label => $v },
                                                     { data_ip => '10.2.0.1', subnet_label => 'd' } ] } ] })
            if $path eq '/v1/network_configs/detail';
        return listing($v, { wwpn => $v, online => JSON::true },
                       { wwpn => '56:c9:ce:90:00:00:00:01', online => $v })
            if $path eq '/v1/fibre_channel_interfaces/detail';
        return listing();
    });
    my $p = eval { $a->iscsi_portals() };
    ok($p, "network rows with $d do not break portal discovery") or diag($@);
    is_deeply([ map { $_->{portal} } @{ $p // [] } ], [ '10.2.0.1:3260' ],
        "... and only the address on a known data subnet is used");

    my $w = eval { $a->fc_target_wwpns() } // [];
    ok(!grep({ !/\A[0-9a-f]{16}\z/ } @$w), "FC rows with $d give only WWPNs");
    is(scalar(@$w), (JSON::is_bool($v) && $v) || (defined $v && !ref $v && $v =~ /\A(?:1|true)\z/i) ? 1 : 0,
        "... and a port whose 'online' is $d is not used");
}

# ---------------------------------------------------------------------------
# Jobs whose fields are junk
# ---------------------------------------------------------------------------

{
    no warnings 'redefine';
    *PVE::Storage::Custom::HPE::Nimble::API::_job_sleep = sub { };
}

for my $v (@JUNK) {
    my $d = describe($v);
    for my $field ('state', 'result') {
        my $a = api_with(sub {
            my ($method, $path) = @_;
            return reply({ data => { id => '3c1', state => ($field eq 'state' ? $v : 'done'),
                                     result => ($field eq 'result' ? $v : 'succeeded') } })
                if $path =~ m{^/v1/jobs/};
            return listing();
        });
        $a->{job_timeout} = 0;
        my $ok = eval { $a->wait_for_job('3c1'); 1 };
        ok(!$ok, "a job whose $field is $d is not a success");
    }
}

done_testing();

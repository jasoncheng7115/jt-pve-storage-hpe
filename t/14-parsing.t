#!/usr/bin/perl
# What the parsers do with input they were not promised.
#
# Ported from jt-pve-storage-dellemc's t/14-parsing.t (commit c39f785), HPE
# MSA only. Every field name in this client is written from HPE's CLI
# Reference Guide, not read off an MSA; no MSA has answered any of it yet. Some
# of the names will be wrong. The question this file asks is not "does the
# happy path work" (t/09 and t/19 cover that) but "when a field is missing,
# renamed, or a different type than expected, does the plugin fail safe or
# does it act on nonsense".
#
# Failing safe means: return nothing, or die. Never return a value that a
# destructive path would then use: a size of 0, a WWID built from garbage, an
# empty listing that reads as "it is not there", a mapping row that is really
# the placeholder for "no mapping", a snapshot's parent read from the wrong
# basetype.
#
# The API parts need no Proxmox VE and always run. Only the plugin's row
# shaping needs PVE::Storage::Plugin, and only those blocks skip without it.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Test::More;
use File::Temp ();

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';

    # Loading the plugin must never touch the node's own state directories.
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

use JSON ();
use PVE::Storage::Custom::HPE::MSA::API;
use PVE::Storage::Custom::HPE::MSA::Naming;

my $API = 'PVE::Storage::Custom::HPE::MSA::API';
my $N   = 'PVE::Storage::Custom::HPE::MSA::Naming';

# The plugin needs PVE to load; the API does not. Decided once, here, so that
# `make unit-nopve` runs everything above the plugin blocks.
my $P = 'PVE::Storage::Custom::HPEMSAPlugin';
my $HAVE_PVE = eval {
    require PVE::Storage::Plugin;
    require PVE::Storage::Custom::HPEMSAPlugin;
    1;
};
my $NO_PVE = 'PVE::Storage::Plugin is not available (not a Proxmox VE node)';

# Values that turn up when a field is absent, renamed, or of another type.
my @JUNK = (
    undef, '', ' ', 0, '0', -1, 'null', 'undefined', 'N/A', '-',
    [], {}, [1], { a => 1 }, \'scalar ref', sub { 1 },
    "\n", "\0", 'x' x 10_000, '0 but true', '1e10', 'NaN', 'Infinity',
);

# What a JSON decoder can actually put in a field: no code or scalar refs,
# but booleans, which are objects.
my @JSON_JUNK = (
    grep({ !ref($_) || ref($_) eq 'ARRAY' || ref($_) eq 'HASH' } @JUNK),
    JSON::true, JSON::false,
    [ '600c0ff000446d15fb922a6a01000000' ],
    { wwn => '600c0ff000446d15fb922a6a01000000' },
);

sub describe {
    my ($value) = @_;
    return 'undef' unless defined $value;
    return ref($value) . ' ref' if ref($value);
    (my $shown = substr($value, 0, 12)) =~ s/([^\x20-\x7e])/sprintf('\\x%02x', ord $1)/ge;
    return "'$shown'" . (length($value) > 12 ? '...' : '');
}

sub plain { my ($v) = @_; return defined($v) && !ref($v) && length($v) }

# ---------------------------------------------------------------------------
# A client whose transport is a table
#
# The real parsers, the real _objects, the real tree walks; only _cmd is
# replaced, so a test can hand the client exactly the body it wants to see.
# The real _cmd checks the status object and nothing else about the body (a
# body with no status at all passes, t/12), so a status-less answer here is
# what the parsers would really be given.
# ---------------------------------------------------------------------------

{
    package StubMSA;
    our @ISA = ('PVE::Storage::Custom::HPE::MSA::API');

    sub _cmd {
        my ($self, $tokens, %opts) = @_;

        push @{ $self->{sent} }, join(' ', @$tokens);
        my $key = join(' ', grep { defined } @{$tokens}[0, 1]);
        die "stub: nothing scripted for '$key'\n"
            unless exists $self->{answers}{$key};

        my $answer = $self->{answers}{$key};
        return ref($answer) eq 'CODE' ? $answer->($tokens) : $answer;
    }
}

my @LOGGED;

sub stub_api {
    my (%answers) = @_;
    return bless { storeid => 'msa1', type => 'hpemsa', answers => \%answers,
                   sent => [], logger => sub { push @LOGGED, $_[0] } }, 'StubMSA';
}

sub sent_matching {
    my ($api, $re) = @_;
    return scalar grep { $_ =~ $re } @{ $api->{sent} };
}

sub fixture {
    my ($name) = @_;

    my $path = "t/fixtures/me4024/$name.json";
    open(my $fh, '<', $path) or die "cannot read $path: $!\n";
    my $raw = do { local $/; <$fh> };
    close($fh);

    return JSON::decode_json($raw);
}

# ---------------------------------------------------------------------------
# WWN to WWID
#
# The WWID decides which device on this host is which volume. A wrong one
# means acting on someone else's device, so anything that is not clearly a
# WWN has to come back undef.
# ---------------------------------------------------------------------------

for my $junk (@JUNK) {
    next if ref($junk);   # volume_wwid is the caller; refs are tested there

    my $wwid = eval { $API->wwn_to_wwid($junk) };
    is($@, '', 'wwn_to_wwid survives ' . describe($junk));

    next unless defined $wwid;
    like($wwid, qr/^3[0-9a-f]{16,}$/,
        'anything it does return is a plausible WWID (' . describe($junk) . ')');
}

# A real one, the spellings a WWN is printed in, and near misses.
is($API->wwn_to_wwid('600C0FF000446D15FB922A6A01000000'),
    '3600c0ff000446d15fb922a6a01000000', 'a documented WWN converts as documented');
for my $spelling ('naa.600c0ff000446d15fb922a6a01000000',
                  '0x600C0FF000446D15FB922A6A01000000',
                  '60:0c:0f:f0:00:44:6d:15:fb:92:2a:6a:01:00:00:00',
                  '600C0FF0-00446D15-FB922A6A-01000000') {
    is($API->wwn_to_wwid($spelling), '3600c0ff000446d15fb922a6a01000000',
        "'$spelling' is the same WWN with its separators");
}
is($API->wwn_to_wwid('3600c0ff000446d15fb922a6a01000000'),
    '3600c0ff000446d15fb922a6a01000000',
    'a value that already carries the NAA type prefix does not gain a second');

is($API->wwn_to_wwid('naa.600c'), undef, 'a WWN too short to be one is refused');
is($API->wwn_to_wwid('naa.zzzzzzzzzzzzzzzz'), undef, 'a WWN that is not hex is refused');

{

    # Stripping ':' and '-' is reading a WWN's separators. Stripping 'r', 'i'
    # and 'l' is reading a sentence as hex: the a-f letters of the words stay
    # in, and the result names no device on any host.
    for my $prose ('serial:00c0ff446d150000fb922a6a01000000',
                   'not-a-wwn-but-has-hex-deadbeefcafe1234') {
        is($API->wwn_to_wwid($prose), undef,
            "'$prose' is not a WWN with separators, so no WWID");
    }
}

# volume_wwid reads a JSON field, so it is what sees the wrongly-typed values.
for my $junk (@JSON_JUNK) {
    my $wwid = eval { $API->volume_wwid({ wwn => $junk }) };
    is($@, '', 'volume_wwid survives wwn = ' . describe($junk));
    is($wwid, undef, '... and invents no WWID from it (' . describe($junk) . ')')
        unless plain($junk) && $junk =~ /^[0-9a-f]{16,}$/i;
}

is($API->volume_wwid({}), undef, 'a row without a wwn has no WWID');
is($API->volume_wwid({ 'volume-wwn' => '600C0FF000446D15FB922A6A01000000' }),
    '3600c0ff000446d15fb922a6a01000000', "'volume-wwn' is read when 'wwn' is absent");
is($API->volume_wwid({ 'serial-number' => '00c0ff446d150000fb922a6a01000000',
                       'durable-id' => 'V12', name => '600c0ff000446d15fb922a6a01000000' }),
    undef, 'no WWID from serial-number, durable-id or a hex-looking name');
{
    # 'wwn' empty and 'volume-wwn' set: either the second is used or there is
    # no WWID. Never a WWID made from the empty one.
    my $wwid = $API->volume_wwid({ wwn => '', 'volume-wwn' => '600C0FF000446D15FB922A6A01000000' });
    ok(!defined($wwid) || $wwid eq '3600c0ff000446d15fb922a6a01000000',
        'an empty wwn beside a real volume-wwn yields that WWID or none');
}

# ---------------------------------------------------------------------------
# The CLI's status object
#
# HTTP 200 is not success on this array: the status object is the verdict,
# and a failure read as success is a delete reported done while the volume
# stays (CLAUDE.md rule 21a).
# ---------------------------------------------------------------------------

{
    my $api = bless {}, $API;

    for my $junk (@JUNK) {
        my $status = eval { $api->_status_of($junk) };
        is($@, '', '_status_of survives ' . describe($junk));
        is(ref($status), 'HASH', '... and always returns a hash');

        $status = eval { $api->_status_of({ status => $junk }) };
        is(ref($status), 'HASH', '... also when the status member is ' . describe($junk));
    }

    is_deeply($api->_status_of({ status => ['a string'] }), {},
        'a status entry that is not an object yields an empty status');

    # The verdict is the LAST status object: the array appends one per command.
    my $data = {
        status => [
            { 'response-type' => 'Success', 'return-code' => 0 },
            { 'response-type' => 'Error',   'return-code' => -10058,
              response => 'The volume was not found.' },
        ],
    };
    is($api->_status_of($data)->{'return-code'}, -10058,
        'the last status object is the verdict, not the first');
    is($api->_status_ok($api->_status_of($data)), 0, '... so the command counts as failed');

    # Each field of a warning-range status, replaced by junk.
    my %warning = ('response-type' => 'Warning', 'response-type-numeric' => 3,
                   'return-code' => -1500, response => 'r');
    for my $field ('response-type', 'response-type-numeric', 'return-code') {
        for my $junk (@JUNK) {
            my %status = (%warning, $field => $junk);
            my $ok = eval { $api->_status_ok(\%status) };
            is($@, '', "_status_ok survives $field = " . describe($junk));
            ok(defined $ok && ($ok eq '0' || $ok eq '1'), '... and answers 0 or 1');

            # A warning-range code is success only when the response-type text
            # says Warning, Info or Success. No junk value says that.
            is($ok, 0, '... and a warning code with that response-type is a failure')
                if $field eq 'response-type';

            # A return code that is present but not an integer is not a
            # success. A missing one is (t/12: no code is not an error), and
            # so is 0.
            if ($field eq 'return-code') {
                my $want = (!defined($junk) || (!ref($junk) && $junk =~ /\A0\z/)) ? 1 : 0;
                is($ok, $want, '... and only a missing code or 0 counts as success ('
                    . describe($junk) . ')');
            }
        }
    }

    # Error wins over any code at all.
    for my $code (0, 1, -1000, -1500, -1999, '0', undef) {
        is($api->_status_ok({ 'response-type' => 'Error', 'return-code' => $code }), 0,
            'response-type Error is a failure with return-code ' . describe($code));
    }

    for my $junk (@JUNK) {
        my $text = eval { $api->_status_warning({ 'return-code' => $junk }) };
        is($@, '', '_status_warning survives return-code = ' . describe($junk));
        is($text, undef, '... and finds no warning in it') unless !ref($junk) && defined $junk
            && $junk =~ /\A-\d+\z/ && $junk >= -1999 && $junk <= -1000;
    }
    like($api->_status_warning({ 'return-code' => -1500 }), qr/no message.*-1500/,
        'a warning with no text still says which code it was');

    # Object extraction.
    for my $junk (@JUNK) {
        my $rows = eval { $api->_objects($junk, 'volumes') };
        is($@, '', '_objects survives ' . describe($junk));
        is(ref($rows), 'ARRAY', '... and always returns a list');

        $rows = eval { $api->_objects({ volumes => $junk }, 'volumes') };
        is(ref($rows), 'ARRAY', '... also when the basetype is ' . describe($junk));
    }

    is_deeply($api->_objects({ volumes => 'not a list' }, 'volumes'), [],
        'a basetype that is not a list yields no rows');
}

# ---------------------------------------------------------------------------
# Sizes
#
# A size of 0 is the dangerous answer: volume_resize compares against the
# current size, so a zero makes every request look like growth.
# ---------------------------------------------------------------------------

{
    my $api = bless {}, $API;

    for my $junk (@JUNK) {
        my $bytes = eval { $api->_blocks_to_bytes({ size => $junk }, 'size') };
        is($@, '', 'size parsing survives ' . describe($junk));
        ok(defined $bytes && $bytes =~ /^\d+$/,
            '... and returns a whole number of bytes (' . describe($junk) . ')');

        $bytes = eval { $api->_blocks_to_bytes({ 'size-numeric' => $junk }, 'size') };
        is($@, '', 'numeric size parsing survives ' . describe($junk));
        ok(defined $bytes && $bytes =~ /^\d+$/,
            '... and returns a whole number of bytes (' . describe($junk) . ')');
    }

    # The numeric field is in 512-byte blocks and is preferred over anything
    # else, including a formatted string that disagrees with it.
    is($api->_blocks_to_bytes({ 'size-numeric' => 2048, size => '99GB' }, 'size'),
        1024 * 1024, 'the numeric field wins over the formatted one');
    is($api->_blocks_to_bytes({ 'size-numeric' => 'abc', size => '4.2MB' }, 'size'),
        4200000, 'a numeric field that is not a number falls back to the formatted one');

    # A negative or fractional numeric field is not a size.
    is($api->_blocks_to_bytes({ 'size-numeric' => -5 }, 'size'), 0,
        'a negative block count is not a size');
    is($api->_blocks_to_bytes({ 'size-numeric' => '2.5' }, 'size'), 0,
        'a fractional block count is not a size');

    # Formatted strings, when that is all there is. The CLI's 'GB' is 10**9.
    my %expected = (
        '1996.7GB' => 1996700000000,
        '4.2MB'    => 4200000,
        '1.5TiB'   => int(1.5 * 1024 ** 4),
        '512B'     => 512,
        '0B'       => 0,
        ' 8GB '    => 8000000000,
    );
    for my $text (sort keys %expected) {
        is($api->_parse_size_string($text), $expected{$text},
            "'$text' parses as $expected{$text}");
    }

    for my $bad ('lots', '12 GB extra', 'GB', '--5GB', '', '5XB', '-5GB', [], {}) {
        is($api->_parse_size_string($bad), undef, describe($bad) . ' is not a size');
    }

    {
        local $SIG{__WARN__} = sub { };   # perl's own "isn't numeric", expected here
        for my $bad ('.GB', '1.2.3GB', '...5MB') {
            is($api->_parse_size_string($bad), undef, "'$bad' is not a size");
        }
    }

    # The snapshots basetype carries 'total-size', not 'size'; the volumes
    # basetype 'size'. volume_size reads both, numeric first.
    is($api->volume_size({ 'total-size-numeric' => 8192 }), 8192 * 512,
        "a snapshot row's total-size is its size");
    is($api->volume_size({ 'size-numeric' => 'junk', 'total-size-numeric' => 8192 }),
        8192 * 512, '... and a junk size-numeric does not hide it');
    is($api->volume_used({ 'allocated-size-numeric' => 10 }), 5120, 'used from allocated-size');
    is($api->volume_used({}), 0, 'a row that says nothing about use is 0, not undef');
}

# Capacity: a pool row with junk figures must refuse, or report figures that
# add up. "100% full" is the safe wrong answer (PVE refuses to allocate);
# "empty" is not.
{
    for my $junk (@JUNK) {
        my $api = stub_api('show pools' => { pools => [
            { name => 'A', 'total-size' => $junk, 'total-size-numeric' => $junk,
              'total-avail-numeric' => 100 } ] });
        my @got = eval { $api->get_managed_capacity(pool => 'A') };
        my $err = $@;
        ok($err || ($got[0] > 0 && $got[1] >= 0 && $got[2] <= $got[0]),
            'a pool whose total is ' . describe($junk) . ' refuses or adds up');
    }
    for my $junk (@JUNK) {
        my $api = stub_api('show pools' => { pools => [
            { name => 'A', 'total-size-numeric' => 2048,
              'total-avail' => $junk, 'total-avail-numeric' => $junk } ] });
        my ($total, $used, $avail) = eval { $api->get_managed_capacity(pool => 'A') };
        ok(!$@ && defined $avail && $avail <= $total && $used + $avail == $total,
            'a pool whose available figure is ' . describe($junk)
            . ' never reports more free than total');
    }
    for my $junk (grep { !plain($_) } @JUNK) {
        my $api = stub_api('show pools' => { pools => $junk });
        ok(!eval { $api->get_managed_capacity(pool => 'A'); 1 },
            'a pools answer of ' . describe($junk) . ' is refused, not read as zero');
    }
}

# ---------------------------------------------------------------------------
# A snapshot's parent
#
# 'volume-parent' is the parent's NAME in the snapshots basetype and its
# SERIAL NUMBER in the volumes basetype (2070 CLI Reference, Tables 121 and
# 151). A serial number compared with names matches nothing at best; read
# into the wrong place it is the authority for deleting a snapshot.
# ---------------------------------------------------------------------------

{
    my $api = bless {}, $API;
    my $vol = 'pve-msa1-100-d0';

    is($api->snapshot_parent({ 'object-name' => 'snapshots', 'volume-parent' => $vol }),
        $vol, 'a snapshots row names its parent');
    is($api->snapshot_parent({ 'object-name' => 'Snapshots', 'volume-parent' => $vol }),
        $vol, '... whatever the case of object-name');
    is($api->snapshot_parent({ 'volume-parent' => $vol }), $vol,
        '... and a row that does not name its basetype is read');
    # object-name is the XML object's name, documented only by example and
    # not always the basetype ('port' rows are named 'ports'). Refusing the
    # singular would make every snapshot vanish from PVE on such an array.
    is($api->snapshot_parent({ 'object-name' => 'snapshot', 'volume-parent' => $vol }),
        $vol, '... and so is a row named in the singular, snapshot');

    for my $kind ('volumes', 'volume', '', ' ', 'host-view', '0', 'snapshots-x') {
        is($api->snapshot_parent({ 'object-name' => $kind,
                                   'volume-parent' => '00c0ff446d150000fb922a6a01000000' }),
            undef, "a row whose object-name is '$kind' gives no parent");
        is($api->snapshot_parent({ 'object-name' => $kind, 'volume-parent' => $vol }),
            undef, '... not even one that looks like a volume name');
    }

    for my $junk (@JUNK) {
        my $parent = eval { $api->snapshot_parent({ 'object-name' => 'snapshots',
                                                    'volume-parent' => $junk }) };
        is($@, '', 'snapshot_parent survives volume-parent = ' . describe($junk));
        ok(!defined($parent) || plain($parent),
            '... and gives nothing or a plain name (' . describe($junk) . ')');
        is($parent, undef, '... nothing, for a missing, empty or structured parent')
            if !defined($junk) || ref($junk) || !length($junk);

        is(eval { $api->snapshot_parent($junk) }, undef,
            'a row that is ' . describe($junk) . ' has no parent');
    }

    # A numeric parent is a legal MSA volume name and is passed on as one.
    # Whether it is OURS is decided later, by recomputing the snapshot name
    # from it, which a number never survives.
    is($api->snapshot_parent({ 'volume-parent' => 12345 }), 12345,
        'a numeric parent is passed on verbatim');
    ok(!$N->snapshot_belongs_to($N->encode_snapshot_name($vol, 'before'), 12345),
        '... and proves nothing about a snapshot of ours');

    # snapshot_list with a volume filter: rule 38, checked to have filtered.
    my $rows_for = sub {
        my (@rows) = @_;
        my $s = stub_api('show snapshots' => { snapshots => \@rows });
        return $s->snapshot_list(volume => $vol, pool => 'A');
    };
    my $listed = $rows_for->(
        { name => 'aaaaaaaa-x', 'volume-parent' => $vol },
        { name => 'bbbbbbbb-x', 'volume-parent' => 'pve-msa1-101-d0' },
        { name => 'cccccccc-x', 'volume-parent' => [] },
        { name => 'dddddddd-x', 'volume-parent' => '' },
        { name => 'eeeeeeee-x' },
        'not a row', undef,
    );
    ok(!(grep { ref($_) eq 'HASH' && ($_->{name} // '') eq 'bbbbbbbb-x' } @$listed),
        "snapshot_list drops a row that names another volume");
    ok((grep { ref($_) eq 'HASH' && ($_->{name} // '') eq 'aaaaaaaa-x' } @$listed),
        '... and keeps the one that names this volume');
    is(scalar(grep { ref($_) eq 'HASH' && defined $api->snapshot_parent($_)
                     && $api->snapshot_parent($_) ne $vol } @$listed), 0,
        '... and nothing it keeps has a parent other than the volume asked about');
}

# ---------------------------------------------------------------------------
# iSCSI ports
#
# The address is on the port row OR in the embedded 'port-details' (the
# iscsi-port basetype), which arrives as a list or as one object. 0.0.0.0 is
# the documented "not set"; '::' its IPv6 counterpart.
# ---------------------------------------------------------------------------

{
    my $api = bless {}, $API;

    is($api->_port_ip({ 'ip-address' => '10.0.0.1' }), '10.0.0.1', 'an address on the row');
    is($api->_port_ip({ 'port-details' => [ { 'ip-address' => '10.0.0.2' } ] }),
        '10.0.0.2', '... in port-details as a list');
    is($api->_port_ip({ 'port-details' => { 'ip-address' => '10.0.0.3' } }),
        '10.0.0.3', '... in port-details as one object');
    is($api->_port_ip({ 'ip-address' => '10.0.0.4',
                        'port-details' => { 'ip-address' => '10.0.0.5' } }),
        '10.0.0.4', 'the row is read before port-details');
    is($api->_port_ip({ 'port-details' => { 'primary-ip-address' => '10.0.0.6' } }),
        '10.0.0.6', "'primary-ip-address' is read too");

    for my $unset ('0.0.0.0', '::') {
        is($api->_port_ip({ 'ip-address' => $unset }), undef, "'$unset' is not an address");
        is($api->_port_ip({ 'ip-address' => $unset,
                            'port-details' => { 'ip-address' => '10.0.0.7' } }),
            '10.0.0.7', "... and a '$unset' on the row does not hide port-details");
    }

    is($api->_port_ip({ 'port-details' => [ 'string', 42, [ { 'ip-address' => '10.9.9.9' } ],
                                            undef, { 'ip-address' => '10.0.0.8' } ] }),
        '10.0.0.8', 'port-details entries that are not objects are skipped');

    for my $junk (@JUNK) {
        my $ip = eval { $api->_port_ip({ 'ip-address' => $junk }) };
        is($@, '', '_port_ip survives ip-address = ' . describe($junk));
        ok(!defined($ip) || plain($ip), '... and gives nothing or a plain string');
        is($ip, undef, '... nothing, for a missing, empty or structured address')
            if !defined($junk) || ref($junk) || !length($junk);

        my $from = eval { $api->_port_ip({ 'port-details' => $junk }) };
        is($@, '', '_port_ip survives port-details = ' . describe($junk));
        is($from, undef, '... and finds no address in it');
    }

    {

        # Each of these would be probed, resolved and logged in to on every
        # activation, as if it were a portal.
        for my $junk ('N/A', '-', 'null', 'undefined', ' ', "\n", 'NaN', 'none') {
            is($api->_port_ip({ 'ip-address' => $junk }), undef,
                describe($junk) . ' is not an IP address');
        }
    }

    # The whole listing, through iscsi_portals. Every portal it offers must be
    # an address and a port, with an IQN that is a plain string.
    my @ports = (
        { media => 'iSCSI', 'target-id' => 'iqn.2015-11.com.hpe:msa.a', status => 'Up',
          'port-details' => [ { 'ip-address' => '10.1.1.10' } ] },
        { media => 'iSCSI', 'target-id' => 'iqn.2015-11.com.hpe:msa.a', status => 'Up',
          'port-details' => { 'ip-address' => 'fd00::10' } },
        { media => 'iSCSI', 'target-id' => 'iqn.2015-11.com.hpe:msa.a',
          'port-details' => [ { 'ip-address' => '0.0.0.0' } ] },
        { media => 'iSCSI', 'ip-address' => '10.1.1.11' },               # no IQN at all
        { media => 'FC(P)', 'ip-address' => '10.1.1.12', 'target-id' => '207000c0ff000001' },
        { media => [ 'iSCSI' ], 'ip-address' => '10.1.1.13', 'target-id' => 'iqn.x' },
        'not a port', undef, [ 'iSCSI' ],
    );
    my $s = stub_api('show ports' => { port => \@ports });
    my $portals = eval { $s->iscsi_portals() };
    is($@, '', 'iscsi_portals survives a listing full of junk');
    is_deeply([ map { $_->{portal} } @{ $portals // [] } ],
        [ '10.1.1.10:3260', '[fd00::10]:3260' ],
        '... and offers only the iSCSI ports with an address and an IQN, IPv6 bracketed');

    for my $junk (grep { !plain($_) } @JSON_JUNK) {
        my $s2 = stub_api('show ports' => { port => $junk });
        my $got = eval { $s2->iscsi_portals() };
        is_deeply($got, [], 'a port list that is ' . describe($junk) . ' yields no portals');
    }

    {

        for my $junk ('', [], {}, ' ') {
            my $s3 = stub_api('show ports' => { port => [
                { media => 'iSCSI', 'ip-address' => '10.1.1.20', 'target-id' => $junk,
                  iqn => 'iqn.2015-11.com.hpe:msa.b' } ] });
            my ($portal) = @{ $s3->iscsi_portals() };
            ok(!$portal || (plain($portal->{iqn}) && $portal->{iqn} =~ /\S/),
                'a target-id of ' . describe($junk) . ' never becomes the IQN');
        }
    }
}

# ---------------------------------------------------------------------------
# 'show maps': a tree, and a placeholder row
#
# The rows sit under 'volume-view' -> 'volume-view-mappings'. Every volume
# carries one row describing its DEFAULT mapping, present when there is none,
# recognised by access-numeric 0 (rule 39), never by its display string.
# ---------------------------------------------------------------------------

{
    my $maps = fixture('me4024-show-maps');
    my $s = stub_api('show maps' => $maps);

    my $mappings = $s->volume_mappings('pve-me4_SSD-999-d0');
    is(scalar(@$mappings), 1,
        'the ME4024 answer yields one real mapping for its volume, not the placeholder');
    is($mappings->[0]{host}, 'pve-pve-host15', '... named by its host, without the .* suffix');

    for my $junk (@JUNK) {
        my $s2 = stub_api('show maps' => $junk);
        my $rows = eval { $s2->mapping_list() };
        is($@, '', 'mapping_list survives an answer of ' . describe($junk));
        is_deeply($rows, [], '... and finds no mappings in it');

        $s2 = stub_api('show maps' => { 'volume-view' => [ { 'volume-name' => 'v',
                                        'volume-view-mappings' => $junk } ] });
        $rows = eval { $s2->volume_mappings('v') };
        is($@, '', 'volume_mappings survives nested mappings of ' . describe($junk));
        is_deeply($rows, [], '... and finds no mappings in them');
    }

    my $view = sub {
        my ($volume, @rows) = @_;
        return { 'object-name' => 'volume-view', 'volume-name' => $volume,
                 'volume-view-mappings' => \@rows };
    };
    my $real = { 'object-name' => 'host-view', lun => '4', access => 'read-write',
                 'access-numeric' => 3, identifier => 'iqn.1993-08.org.debian:01:node1',
                 nickname => 'pve-msa1-node1.*' };

    # The placeholder, as the ME4024 sent it and as a translated or reworded
    # firmware might. access-numeric 0 is what makes it not a mapping.
    my @placeholders = (
        { lun => '', access => 'not-mapped', 'access-numeric' => 0,
          identifier => 'all other initiators', nickname => '' },
        { lun => '', access => '未對應', 'access-numeric' => 0,
          identifier => '所有其他啟動器', nickname => '' },
        { lun => '', access => 'no-access', 'access-numeric' => '0',
          identifier => 'All Other Initiators', nickname => '' },
        { lun => '', access => 'NOT-MAPPED',
          identifier => 'every other initiator', nickname => '' },
    );
    for my $i (0 .. $#placeholders) {
        my $s3 = stub_api('show maps' => { 'volume-view' => [
            $view->('pve-msa1-100-d0', $real, $placeholders[$i]) ] });
        my $got = $s3->volume_mappings('pve-msa1-100-d0');
        is_deeply([ map { $_->{host} } @$got ], [ 'pve-msa1-node1' ],
            "placeholder form $i is not a mapping to unmap");
    }

    # Rule 38: 'show maps <volume>' was asked to filter; check that it did.
    my $other = { %$real, nickname => 'pve-msa1-node2.*', identifier => 'iqn.node2' };
    my $s4 = stub_api('show maps' => { 'volume-view' => [
        $view->('pve-msa1-100-d0', $real),
        $view->('pve-msa1-101-d0', $other),
        { 'volume-view-mappings' => [ { %$real, nickname => 'pve-msa1-node3.*',
                                        identifier => 'iqn.node3' } ] },
        { 'volume-name' => [], 'volume-view-mappings' => [ { %$real,
            nickname => 'pve-msa1-node4.*', identifier => 'iqn.node4' } ] },
    ] });
    my %hosts = map { $_->{host} => 1 } @{ $s4->volume_mappings('pve-msa1-100-d0') };
    ok($hosts{'pve-msa1-node1'}, "this volume's mapping is reported");
    ok(!$hosts{'pve-msa1-node2'}, "another volume's mapping is not (rule 38)");
    ok($hosts{'pve-msa1-node3'} && $hosts{'pve-msa1-node4'},
        '... while a row that does not say which volume is kept, not read as unmapped');

    # Names: every candidate, and nothing structured among them.
    for my $junk (grep { !plain($_) } @JSON_JUNK) {
        my $s5 = stub_api('show maps' => { 'volume-view' => [ $view->('v',
            { %$real, nickname => $junk, identifier => 'iqn.only' }) ] });
        my ($m) = @{ $s5->volume_mappings('v') };
        is_deeply($m && $m->{names}, [ 'iqn.only' ],
            'a nickname of ' . describe($junk) . ' is not a name; the identifier still is');

        $s5 = stub_api('show maps' => { 'volume-view' => [ $view->('v',
            { %$real, nickname => $junk, identifier => $junk }) ] });
        is_deeply($s5->volume_mappings('v'), [],
            '... and a row with no usable name at all is not a mapping');
    }

    ok(!$s->is_mapped_to_any('pve-me4_SSD-999-d0', $_),
        'is_mapped_to_any with identities ' . describe($_) . ' answers no')
        for (undef, [], [undef, ''], 'pve-pve-host15', { a => 1 });
    ok(!$s->is_mapped_to_any('pve-me4_SSD-999-d0', ['all other initiators']),
        "the placeholder's display string never matches as a host");
}

# next_free_lun: junk LUNs and names must not crash it, and nothing it hands
# out may be one this host, or a group it may be in, already uses.
{
    my @rows = (
        { lun => '1',  'access-numeric' => 3, nickname => 'pve-msa1-node1.*' },
        { lun => 2,    'access-numeric' => 3, nickname => 'other-host.*', identifier => 'iqn.other' },
        { lun => '3',  'access-numeric' => 3, nickname => 'some-group.*.*' },
        { lun => '5',  'access-numeric' => 3, identifier => 'PVE-MSA1-NODE1' },
        (map { { lun => $_, 'access-numeric' => 3, nickname => 'pve-msa1-node1.*' } }
            ('', undef, [], {}, 'abc', '-1', '2.5', '1e1', ' 4')),
        { lun => '6',  'access-numeric' => 3, nickname => [], identifier => {} },
    );
    my $s = stub_api('show maps' => { 'volume-view' => [
        { 'volume-name' => 'v', 'volume-view-mappings' => \@rows } ] });

    my $lun = eval { $s->next_free_lun('pve-msa1-node1') };
    is($@, '', 'next_free_lun survives rows with junk LUNs and names');
    is($lun, 2, "... and skips this host's LUNs (1, 5) and the group's (3), not another host's (2)");

    is($s->next_free_lun('pve-msa1-node1', base => 3), 4,
        "a group's LUN is used on every host that may be in the group");
    is($s->next_free_lun('pve-msa1-node1', base => 4), 4,
        'a LUN that only a junk lun field might have meant is not counted as used');
    is($s->next_free_lun('pve-msa1-node1', base => -7), 2, 'a base below 1 is raised to 1');
}

# ---------------------------------------------------------------------------
# 'show host-groups': a tree
#
# Hosts sit inside groups, initiators inside hosts. Returning nothing is
# always better than returning a neighbouring object type (rule 33).
# ---------------------------------------------------------------------------

{
    my $api = bless { storeid => 'msa1', type => 'hpemsa' }, $API;

    for my $junk (@JUNK) {
        my $hosts = eval { $api->_collect_hosts($junk) };
        is($@, '', '_collect_hosts survives ' . describe($junk));
        is_deeply($hosts, [], '... and finds no host in it');

        $hosts = eval { $api->_collect_hosts({ 'host-group' => [ { name => 'g', host => $junk } ] }) };
        is($@, '', '... nor in a group whose hosts are ' . describe($junk));
        is_deeply($hosts, [], '... and does not hand back the group instead');
    }

    my $tree = fixture('me4024-show-host-groups');
    my $hosts = $api->_collect_hosts($tree);
    is_deeply([ map { $_->{name} } @$hosts ], ['pve16'], 'the ME4024 tree yields its host');

    # The same tree, mutated the ways a firmware could differ.
    my $group = $tree->{'host-group'}[0];
    my ($host) = @{ $group->{host} };

    my $as_hash = { 'host-group' => [ { %$group, host => $host } ] };
    is_deeply([ map { $_->{name} } @{ $api->_collect_hosts($as_hash) } ], ['pve16'],
        'a single host given as an object, not a list, is still found');

    my $imposter = { 'host-group' => [ { %$group, host => [
        $host, { 'object-name' => 'host-group', name => 'pvegroup01', 'durable-id' => 'HG5' } ] } ] };
    is_deeply([ map { $_->{name} } @{ $api->_collect_hosts($imposter) } ], ['pve16'],
        'a row under the host key that names itself a host-group is not a host');

    for my $junk (grep { !plain($_) } @JSON_JUNK) {
        my $odd = { 'host-group' => [ { %$group, host => [ { %$host, name => $junk } ] } ] };
        is_deeply($api->_collect_hosts($odd), [],
            'a host whose name is ' . describe($junk) . ' is not a host');

        $odd = { 'host-group' => [ { %$group, host => [
            { %$host, name => $junk, 'host-name' => 'pve16' } ] } ] };
        is_deeply([ map { $api->host_name($_) } @{ $api->_collect_hosts($odd) } ], ['pve16'],
            "... but with a usable 'host-name' beside it, it is that host");
    }

    for my $junk (@JUNK) {
        my $has = eval { $api->host_has_initiator($host, $junk) };
        is($@, '', 'host_has_initiator survives an initiator of ' . describe($junk));
        is($has, 0, '... and says no');

        $has = eval { $api->host_has_initiator($junk, '100000109b643c08') };
        is($@, '', '... and a host of ' . describe($junk));
        is($has, 0, '... and says no');
    }
    is($api->host_has_initiator($host, '100000109B643C08'), 1,
        "the fixture host's initiator is found, in either case");

    my $s = stub_api('show host-groups' => $tree);
    for my $junk (grep { !ref } @JUNK) {
        is(eval { $s->host_get_by_name($junk) }, undef,
            'host_get_by_name of ' . describe($junk) . ' finds nothing');
    }
    is($s->host_get_by_name('pvegroup01'), undef, 'a group name does not resolve to a host');
}

# ---------------------------------------------------------------------------
# "Not there" and "could not ask" (rule 21a)
#
# free_image reports success when the volume is absent, and PVE then drops
# the disk from the VM. So absence has to be PROVED by a listing that
# succeeded; a lookup that could not ask must die.
# ---------------------------------------------------------------------------

{
    my $name = 'pve-msa1-100-d1';
    my $lookup = sub {
        my ($exact, $listing) = @_;
        my $s = stub_api('show volumes' => sub {
            my ($tokens) = @_;
            my $answer = (grep { $_ eq 'pattern' } @$tokens) ? $listing : $exact;
            die $answer if !ref($answer) && defined $answer && $answer =~ /^DIE/;
            return $answer;
        });
        my $row = eval { $s->volume_get_by_name($name) };
        return ($row, $@);
    };

    my ($row, $err) = $lookup->({ volumes => [
        'junk', undef, [], { 'volume-name' => [] }, { 'volume-name' => 'pve-msa1-100-d10' },
        { name => 'pve-msa1-100-d1x' } ] });
    ok(!$err && !defined $row,
        'a listing of junk and near names is not the volume, and that is an answer');

    ($row, $err) = $lookup->({ volumes => [ { 'volume-name' => '', name => $name } ] });
    is(ref($row) && $row->{name}, $name,
        "an empty 'volume-name' does not hide a matching 'name' (rule 25)");

    ($row, $err) = $lookup->("DIE exact\n", { volumes => [ { 'volume-name' => 'other' } ] });
    ok(!$err && !defined $row, 'exact lookup refused, listing succeeded without it: absent');

    ($row, $err) = $lookup->("DIE exact\n", "DIE listing\n");
    like($err, qr/exact/, 'exact lookup refused and listing failed: dies with the first error');

    ($row, $err) = $lookup->("DIE exact\n", { volumes => [ { 'volume-name' => $name } ] });
    is(ref($row) && $row->{'volume-name'}, $name, 'exact lookup refused, listing has it: found');

    {

        # The same shape as rule 21a's swallowed fallback error: a body that
        # does not carry the basetype at all is not a listing of zero
        # volumes. A firmware that names it differently would make every
        # refused lookup read as "absent".
        for my $body ({}, { volume => [ { 'volume-name' => $name } ] }, { volumes => 'x' }) {
            ($row, $err) = $lookup->("DIE exact\n", $body);
            ok($err, 'a fallback body of ' . JSON->new->canonical->encode($body)
                . ' is not proof of absence');
        }
    }
}

# ---------------------------------------------------------------------------
# Names from the array
#
# decode_volume_name and decode_snapshot_name are the other half of the
# ownership gate. Anything they accept, destructive paths will act on.
# ---------------------------------------------------------------------------

{
    for my $junk (@JUNK) {
        next if ref($junk);

        my $decoded = eval { $N->decode_volume_name($junk) };
        is($@, '', 'decode_volume_name survives ' . describe($junk));
        ok(!defined($decoded) || ref($decoded) eq 'HASH',
            '... and returns a hash or nothing (' . describe($junk) . ')');

        my $snap = eval { $N->decode_snapshot_name($junk) };
        is($@, '', 'decode_snapshot_name survives ' . describe($junk));
        is($snap, undef, '... and none of these is a snapshot name');

        my $owned = eval { $N->is_pve_managed_volume($junk, 'msa1') };
        is($@, '', 'is_pve_managed_volume survives ' . describe($junk));
        is($owned, 0, '... and owns none of them');

        my $belongs = eval { $N->snapshot_belongs_to($junk, $junk) };
        is($@, '', 'snapshot_belongs_to survives ' . describe($junk));
        is($belongs, 0, '... and proves nothing');
    }

    # A name of our shape with an absurd vmid must not become a vmid PVE
    # would choke on later.
    for my $digits ('9' x 30, '0', '1234567890') {
        my $d = $N->decode_volume_name("pve-msa1-$digits-d0");
        ok(!defined($d) || ($d->{vmid} =~ /^\d{1,9}$/ && $d->{vmid} >= 1),
            "a vmid of '" . substr($digits, 0, 12) . "' is refused or still a PVE vmid");
    }

    # Round trip: everything this plugin generates must decode back.
    for my $case ([100, 0], [999999999, 99], [1, 1]) {
        my ($vmid, $diskid) = @$case;
        my $name = $N->encode_volume_name('msa1', $vmid, $diskid);
        my $back = $N->decode_volume_name($name);
        ok($back, "'$name' decodes");
        is($back->{vmid}, $vmid, '... to the right vmid');
        is($back->{diskid}, $diskid, '... and the right disk id');
        is($N->is_pve_managed_volume($name, 'msa1'), 1, '... and is ours');
    }

    # A snapshot name of the right shape proves only its storage; the volume
    # is proved by recomputing it from the parent the array names.
    my $snap = $N->encode_snapshot_name('pve-msa1-100-d0', 'before');
    for my $parent (@JUNK, 'pve-msa1-101-d0', 'pve-msa2-100-d0', '00c0ff446d150000fb922a6a01000000') {
        next if ref($parent);
        is(eval { $N->snapshot_belongs_to($snap, $parent) }, 0,
            'a parent of ' . describe($parent) . ' does not own our snapshot');
    }
    is($N->snapshot_belongs_to($snap, 'pve-msa1-100-d0'), 1, '... and the real one does');
}

# ---------------------------------------------------------------------------
# PVE volume names
#
# These come from PVE, but PVE is not the only thing that can put a string
# here: a hand-edited VM configuration reaches the plugin unchanged.
# ---------------------------------------------------------------------------

{
    my @bad = (
        'vm-100-disk-0/../../etc/passwd',
        '../vm-100-disk-0',
        'vm-100-disk-0; rm -rf /',
        'vm--100-disk-0',
        'vm-100-disk-',
        'vm-abc-disk-0',
        'base-100-disk-0/base-101-disk-0/vm-102-disk-0',
        'vm-100-disk-0 ',
        ' vm-100-disk-0',
        "vm-100-disk-0\n",
        'vm-100-efidisk',
        'vm-100-fleece-',
        '',
    );

    for my $volname (@bad) {
        (my $shown = $volname) =~ s/\s+/ /g;

        my $array_name = eval { $N->pve_volname_to_array('msa1', $volname) };
        ok(!defined($array_name),
            "'$shown' does not translate to an array object name");
        like($@, qr/Unrecognized|required/,
            "... and says so rather than dying obscurely ('$shown')");
    }

    # And the shapes PVE really does produce.
    for my $volname (qw(
        vm-100-disk-0 base-100-disk-0 vm-100-cloudinit vm-100-state-snap1
        vm-100-efidisk0 vm-100-tpmstate0 vm-100-efi-enroll vm-100-fleece-0
    )) {
        my $array_name = eval { $N->pve_volname_to_array('msa1', $volname) };
        ok(defined $array_name, "'$volname' translates");
        is($N->is_pve_managed_volume($array_name, 'msa1'), 1,
            "... to something this storage owns ('$volname')");
    }

    # A state volume carries a free-form tail. Whatever it is, the result is a
    # name the array accepts, within 24 bytes, owned by this storage.
    for my $tail ('x; rm -rf /', '../../etc', "a\nb", 'a' x 60, '$(id)', '${x}') {
        my $array_name = eval { $N->pve_volname_to_array('msa1', "vm-100-state-$tail") };
        ok(!defined($array_name)
           || ($N->is_valid_volume_name($array_name)
               && $N->is_pve_managed_volume($array_name, 'msa1')),
            'a state name ending ' . describe($tail) . ' is refused or made safe');
    }

    # A linked clone translates to the clone half only.
    is($N->pve_volname_to_array('msa1', 'base-100-disk-0/vm-101-disk-0'),
        $N->encode_volume_name('msa1', 101, 0),
        'a linked clone names the clone, not the base');
}

# ---------------------------------------------------------------------------
# The plugin's row shaping
#
# _volume_row is what every array listing passes through. A row it cannot
# make sense of must become undef, not a half-built object that later code
# treats as a real volume.
# ---------------------------------------------------------------------------

SKIP: {
    skip $NO_PVE, 1 unless $HAVE_PVE;

    my $api = bless {}, $API;

    for my $junk (@JUNK) {
        my $row = eval { $P->_volume_row($api, $junk) };
        is($@, '', '_volume_row survives ' . describe($junk));
        is($row, undef, '... and yields nothing (' . describe($junk) . ')');

        for my $field ('volume-name', 'name') {
            $row = eval { $P->_volume_row($api, { $field => $junk }) };
            is($@, '', "_volume_row survives $field = " . describe($junk));
            ok(!defined($row) || (ref($row) eq 'HASH' && plain($row->{name})),
                '... and yields nothing or a volume with a plain name');
        }
    }

    # A row with a name but nothing else must still be usable, with zeroes
    # rather than undef, because the caller does arithmetic on these.
    my $sparse = $P->_volume_row($api, { 'volume-name' => 'pve-msa1-100-d0' });
    ok($sparse, 'a row with only a name is still a volume');
    is($sparse->{size}, 0, '... with a size of 0 rather than undef');
    is($sparse->{used}, 0, '... and a used of 0');
    is($sparse->{ctime}, 0, '... and a ctime of 0, which the rollback check reads as unknown');
    is($sparse->{wwid}, undef, '... and no WWID at all, rather than a made-up one');

    my $full = $P->_volume_row($api, { 'volume-name' => 'pve-msa1-100-d0',
        'size-numeric' => 2097152, wwn => '600C0FF000446D15FB922A6A01000000',
        'creation-date-time-numeric' => 1765000000, 'serial-number' => 'ignored' });
    is($full->{size}, 1024 ** 3, 'a complete row: size from size-numeric');
    is($full->{wwid}, '3600c0ff000446d15fb922a6a01000000', '... WWID from wwn');
    is($full->{ctime}, 1765000000, '... ctime from creation-date-time-numeric');

    for my $junk (@JSON_JUNK) {
        my $row = $P->_volume_row($api, { 'volume-name' => 'v', wwn => $junk });
        is($row->{wwid}, undef, 'a row whose wwn is ' . describe($junk) . ' has no WWID')
            unless plain($junk) && $junk =~ /^[0-9a-f]{16,}$/i;
    }
}

SKIP: {
    skip $NO_PVE, 1 unless $HAVE_PVE;

    # _to_epoch reads the numeric field only. The formatted
    # 'creation-date-time' carries no zone, and reading it would date every
    # snapshot wrong by the node's distance from the array's clock.
    is($P->_to_epoch(1765000000), 1765000000, 'an epoch is an epoch');
    is($P->_to_epoch('1765000000'), 1765000000, '... also as a string');
    for my $junk (@JUNK, '2026-08-06 10:00:00', '2026-08-06T10:00:00Z', '12abc', '-5', '1.5') {
        my $t = eval { $P->_to_epoch($junk) };
        is($@, '', '_to_epoch survives ' . describe($junk));
        is($t, 0, '... and dates it to 0, which no check reads as older')
            unless !ref($junk) && defined $junk && $junk =~ /\A\d+\z/;
    }
}

SKIP: {
    skip $NO_PVE, 1 unless $HAVE_PVE;

    my $api = bless {}, $API;
    my $vol = 'pve-msa1-100-d0';
    my $snap = $N->encode_snapshot_name($vol, 'before');
    my $base = $N->encode_base_snapshot_name($vol);

    # _snapshot_row: the parent from the snapshots basetype only.
    my $row = $P->_snapshot_row($api, { 'object-name' => 'snapshots', name => $snap,
                                        'volume-parent' => $vol });
    is($row->{parent}, $vol, 'a snapshots row carries its parent');
    $row = $P->_snapshot_row($api, { 'object-name' => 'volumes', 'volume-name' => $snap,
                                     'volume-parent' => '00c0ff446d150000fb922a6a01000000' });
    ok($row && !defined $row->{parent},
        "a volumes row's volume-parent (a serial number) is not a parent");
    is($P->_snapshot_row($api, $_), undef, '_snapshot_row of ' . describe($_) . ' is nothing')
        for (undef, 'x', [], { 'volume-parent' => $vol });

    # _decode_snapshot_row: the volume comes only from a parent that recomputes.
    is_deeply($P->_decode_snapshot_row({ name => $snap, parent => $vol }),
        { %{ $N->decode_snapshot_name($snap) }, volume => $vol },
        'our snapshot with its real parent decodes, with the volume filled in');
    ok($P->_decode_snapshot_row({ name => $base, parent => $vol })->{is_base},
        '... and so does the template marker');

    for my $junk (@JUNK, 'pve-msa1-101-d0', 'pve-msa2-100-d0', '00c0ff446d150000fb922a6a01000000', 12345) {
        my $d = eval { $P->_decode_snapshot_row({ name => $snap, parent => $junk }) };
        is($@, '', '_decode_snapshot_row survives parent = ' . describe($junk));
        is($d, undef, '... and does not attribute our snapshot to it');

        $d = eval { $P->_decode_snapshot_row({ name => $junk, parent => $vol }) };
        is($@, '', '_decode_snapshot_row survives name = ' . describe($junk));
        is($d, undef, '... and decodes nothing');

        is(eval { $P->_decode_snapshot_row($junk) }, undef,
            'a row that is ' . describe($junk) . ' decodes to nothing');
    }
}

# The two plugin paths that act on what the parsers above return: listing a
# volume's snapshots (the purge before a delete reads it) and deleting one.
SKIP: {
    skip $NO_PVE, 1 unless $HAVE_PVE;

    my $vol  = 'pve-msa1-100-d0';
    my $snap = $N->encode_snapshot_name($vol, 'before');
    my $scfg = { 'msa-pool' => 'A' };
    my $stub;
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPEMSAPlugin::_api = sub { return $stub };

    $stub = stub_api('show snapshots' => { snapshots => [
        { name => $snap, 'volume-parent' => $vol },
        { name => 'x1', 'volume-parent' => 'pve-msa1-101-d0' },
        { name => 'x2', 'object-name' => 'volumes', 'volume-parent' => $vol },
        { name => 'x3', 'volume-parent' => [] },
        { name => 'x4' },
        { name => [], 'volume-parent' => $vol },
        'not a row', undef,
    ] });
    my $listed = $P->_array_snapshot_list($scfg, 'msa1', $vol, undef);
    is_deeply([ map { $_->{name} } @$listed ], [ $snap ],
        "a volume's snapshots: only rows whose snapshots-basetype parent is that volume");

    $listed = $P->_array_snapshot_list($scfg, 'msa1', undef, 'pve-msa1-');
    is_deeply([ sort map { $_->{name} } @$listed ], [ sort $snap, 'x1' ],
        '... and by prefix, only rows whose parent carries it');

    $stub = stub_api('show snapshots' => sub { die "unreachable\n" });
    ok(!eval { $P->_array_snapshot_list($scfg, 'msa1', $vol, undef); 1 },
        'a listing that failed is an error, not "no snapshots"');

    # _array_snapshot_delete: the array's record of the parent is what
    # authorises the delete, and every unreadable form of it refuses.
    my $try_delete = sub {
        my (%answers) = @_;
        $stub = stub_api(
            'show volumes'    => { volumes => [ { 'volume-name' => $snap } ] },
            'delete snapshot' => { status => [ { 'return-code' => 0 } ] },
            %answers,
        );
        my $ok = eval { $P->_array_snapshot_delete($scfg, 'msa1', $snap); 1 };
        return ($ok, $@, sent_matching($stub, qr/^delete snapshot/));
    };

    my ($ok, $err, $deletes) = $try_delete->('show snapshots' => { snapshots => [
        { name => $snap, 'volume-parent' => $vol } ] });
    ok($ok && $deletes == 1, 'our snapshot with its real parent is deleted') or diag($err);

    for my $case (
        [ 'no parent',                     { name => $snap } ],
        [ 'an empty parent',               { name => $snap, 'volume-parent' => '' } ],
        [ 'a structured parent',           { name => $snap, 'volume-parent' => { name => $vol } } ],
        [ 'a numeric parent',              { name => $snap, 'volume-parent' => 12345 } ],
        [ 'a serial number from volumes',  { name => $snap, 'object-name' => 'volumes',
                                             'volume-parent' => '00c0ff446d150000fb922a6a01000000' } ],
        [ 'a volumes row naming the volume', { name => $snap, 'object-name' => 'volumes',
                                               'volume-parent' => $vol } ],
        [ 'another volume of this storage', { name => $snap, 'volume-parent' => 'pve-msa1-101-d0' } ],
        [ "another storage's volume",      { name => $snap, 'volume-parent' => 'pve-msa2-100-d0' } ],
        [ 'a name that is a structure',    { name => [ $snap ], 'volume-parent' => $vol } ],
    ) {
        my ($what, $record) = @$case;
        ($ok, $err, $deletes) = $try_delete->('show snapshots' => { snapshots => [
            'junk', undef, $record ] });
        ok(!$ok && $deletes == 0, "a snapshot record with $what refuses the delete");
    }

    ($ok, $err, $deletes) = $try_delete->('show snapshots' => { snapshots => [] });
    ok(!$ok && $deletes == 0, 'a snapshot missing from the listing is not deleted');

    ($ok, $err, $deletes) = $try_delete->('show snapshots' => {});
    ok(!$ok && $deletes == 0, 'nor is one from a listing that carries no snapshots at all');

    ($ok, $err, $deletes) = $try_delete->('show snapshots' => sub { die "unreachable\n" });
    ok(!$ok && $deletes == 0, 'a snapshot listing that failed refuses the delete');

    ($ok, $err, $deletes) = $try_delete->(
        'show volumes' => sub { die "unreachable\n" },
        'show snapshots' => { snapshots => [ { name => $snap, 'volume-parent' => $vol } ] });
    ok(!$ok && $deletes == 0, 'an existence check that could not ask is not "already gone"');

    ($ok, $err, $deletes) = $try_delete->(
        'show volumes' => sub {
            my ($tokens) = @_;
            die "not found\n" unless grep { $_ eq 'pattern' } @$tokens;
            return { volumes => [] };
        });
    ok($ok && $deletes == 0, 'a snapshot proved absent is a completed delete, with nothing sent');

    # _array_list_volumes: the MSA's 'pattern' is a CONTAINS match, so the
    # prefix is enforced again on what comes back (rule 26).
    $stub = stub_api('show volumes' => { volumes => [
        { 'volume-name' => 'pve-msa1-100-d0' },
        { 'volume-name' => 'xpve-msa1-100-d0' },
        { 'volume-name' => $snap },
        { 'volume-name' => [] }, 'not a row', undef,
    ] });
    is_deeply([ map { $_->{name} } @{ $P->_array_list_volumes($scfg, 'msa1', 'pve-msa1-') } ],
        [ 'pve-msa1-100-d0' ],
        'a volume listing keeps only names that START with the prefix and are not snapshots');
}

done_testing();

#!/usr/bin/perl
# HPE MSA naming and API tests.
#
# Ported from jt-pve-storage-dellemc's t/09-powervault.t (commit c39f785). The
# array is replaced by a fake user agent. What these tests protect is the
# handful of places where this family fails silently if got wrong: a 24-byte
# snapshot name, a size the array rounds DOWN, an expand that takes a delta
# rather than a total, an error that arrives with HTTP 200, and a warning
# that is not an error.
#
# The plugin half of dellemc's file is t/10-msa-plugin.t.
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
use Digest::SHA qw(sha256_hex);
use JSON;
use URI;

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::HPE::MSA::API;
use PVE::Storage::Custom::HPE::MSA::Naming;

my $API = 'PVE::Storage::Custom::HPE::MSA::API';
my $N   = 'PVE::Storage::Custom::HPE::MSA::Naming';

# ---------------------------------------------------------------------------
# Naming
#
# HPE's 2070 guide: a volume name is 32 bytes, a snapshot name 24, and a clone
# is created as a snapshot. So every generated name fits in 24.
# ---------------------------------------------------------------------------

is($N->max_volume_name_length, 24, 'generated volume names fit a snapshot name');
is($N->max_snapshot_name_length, 24, 'the 2070 snapshot limit');
is($N->max_storeid_length, 6, 'the storeid budget leaves room for a nine-digit vmid');

is($N->encode_volume_name('msa1', 100, 0), 'pve-msa1-100-d0', 'volume name is compact');
is($N->encode_cloudinit_name('msa1', 100), 'pve-msa1-100-ci', 'cloud-init');
is($N->encode_efidisk_name('msa1', 100, 0), 'pve-msa1-100-e0', 'EFI disk');
is($N->encode_tpmstate_name('msa1', 100, 1), 'pve-msa1-100-t1', 'TPM state');
is($N->encode_efi_enroll_name('msa1', 100), 'pve-msa1-100-ee', 'EFI enrollment');
is($N->encode_fleece_name('msa1', 100, 2), 'pve-msa1-100-f2', 'fleecing image');
is($N->encode_state_name('msa1', 100, 'snap1'), 'pve-msa1-100-st-snap1', 'RAM state');

# The worst case BlockBase's name-prefix check probes.
ok(length($N->encode_volume_name('abcdefghij', 999999999, 99)) <= 24,
    'the longest vmid and disk number fit with the longest storeid');

# Every name PVE constructs itself, there and back, and through the gate.
for my $case (
    ['vm-100-disk-0',        'disk'],
    ['vm-100-cloudinit',     'cloudinit'],
    ['vm-100-efidisk0',      'efidisk'],
    ['vm-100-tpmstate0',     'tpmstate'],
    ['vm-100-efi-enroll',    'efienroll'],
    ['vm-100-fleece-3',      'fleece'],
    ['vm-100-state-before',  'state'],
) {
    my ($volname, $type) = @$case;
    my $array = $N->pve_volname_to_array('msa1', $volname);
    is(($N->decode_volume_name($array) // {})->{type}, $type, "'$volname' decodes as $type");
    is($N->array_to_pve_volname($array), $volname, '... and back to the name PVE gave');
    ok($N->is_pve_managed_volume($array, 'msa1'), '... and the ownership gate accepts it');
    ok(!$N->is_pve_managed_volume($array, 'msa2'), '... for its own storage only');
}

# A snapshot is named after a key of its volume.
my $vol  = 'pve-msa1-100-d0';
my $snap = $N->encode_snapshot_name($vol, 'before');
like($snap, qr/\A[a-z2-7]{8}-before\z/, "snapshot name '$snap' is stem-snapname");
ok(length($snap) <= 24, 'and fits');
is($N->encode_snapshot_name($vol, 'before'), $snap, 'deterministic');
isnt($N->encode_snapshot_name('pve-msa1-101-d0', 'before'), $snap,
    "another volume's snapshot of the same name is a different name");
isnt($N->encode_snapshot_name('pve-msa2-100-d0', 'before'), $snap,
    "and so is another storage's");

my $base = $N->encode_base_snapshot_name($vol);
like($base, qr/\A[a-z2-7]{8}_b\z/, 'the template marker is stem_b');
is(substr($base, 0, 8), substr($snap, 0, 8), 'one volume, one stem');

is_deeply($N->decode_snapshot_name($snap),
    { volume => undef, tag => substr($snap, 0, 2), stem => substr($snap, 0, 8),
      snapname => 'before', is_base => 0 },
    'a snapshot name does NOT name its volume');
ok($N->decode_snapshot_name($base)->{is_base}, 'the template marker decodes as one');
is($N->decode_volume_name($snap), undef, 'a snapshot is not decoded as a volume');
is($N->decode_volume_name($base), undef, 'nor is the template marker');
is($N->decode_snapshot_name($vol), undef, 'a volume is not decoded as a snapshot');

# snapshot_belongs_to is what authorises acting on a snapshot: the volume the
# ARRAY says it was taken of, recomputed.
ok($N->snapshot_belongs_to($snap, $vol), 'a snapshot belongs to its volume');
ok($N->snapshot_belongs_to($base, $vol), 'so does its template marker');
ok(!$N->snapshot_belongs_to($snap, 'pve-msa1-101-d0'), 'and to no other volume');
ok(!$N->snapshot_belongs_to($snap, undef), 'an unknown parent proves nothing');
ok(!$N->snapshot_belongs_to('operator-snap', $vol), "an operator's own snapshot is not ours");

# The name-only gate: the tag says which storage.
ok($N->is_pve_managed_volume($snap, 'msa1'), 'the gate accepts our snapshot');
ok(!$N->is_pve_managed_volume($snap, 'msa2'), "and refuses it for another storage");
ok(!$N->is_pve_managed_volume('production-lun', 'msa1'), 'and a foreign volume');
ok(!$N->is_pve_managed_volume('pve-msa1-100-d0', 'msa2'), 'and another storage of ours');

# The TPM disk and a temporary clone both use '-t'.
my $tpm = $N->encode_tpmstate_name('msa1', 100, 0);
ok($N->is_pve_managed_volume($tpm, 'msa1'), "a TPM disk ('$tpm') passes the gate");
my $temp = $N->encode_temp_clone_name($tpm, 'k3x9');
like($temp, qr/\A\Q$tpm\E-t/, "a temporary clone of it is '$temp'");
ok(length($temp) <= 24, '... and fits');
ok($N->is_pve_managed_volume($temp, 'msa1'), '... and passes the gate');
ok(!$N->is_pve_managed_volume($temp, 'msa2'), '... for its own storage only');
ok(!$N->is_pve_managed_volume('pve-msa1-100-t', 'msa1'), 'a bare infix with no owner does not');

# 24 bytes, whatever the snapshot is called.
for my $name ('vzdump', 'before_upgrade', 'a' x 40, 'x') {
    my $enc = $N->encode_snapshot_name($vol, $name);
    ok(length($enc) <= 24 && $N->is_valid_snapshot_name($enc), "'$name' -> '$enc'");
    ok($N->snapshot_belongs_to($enc, $vol), '... and it belongs to the volume');
}

# A snapshot name the array's character rules would ALTER is refused rather
# than folded: the snapshot would be listed under a name that does not match
# the VM configuration.
ok(!eval { $N->encode_snapshot_name($vol, 'v1.2.3'); 1 },
    'a snapshot name a dot would change is refused, not folded');

# Characters the 2070 excludes from a snapshot name: " ' , : < > \ ${
for my $bad ('"', "'", ',', ':', '<', '>', '\\', '${') {
    my $name = $N->encode_volume_name("a${bad}b", 100, 0);
    ok($N->is_valid_volume_name($name) && index($name, $bad) < 0,
        "'$bad' never reaches a generated name");
}

# A name that will not fit must fail loudly. Truncating silently would let two
# VMs share one volume name.
{
    local $PVE::Storage::Custom::HPE::Common::Naming::NAME_PREFIX = 'cluster_b';
    eval { $N->encode_volume_name('msa2070', 999999999, 99) };
    like($@, qr/24/, 'an over-long name reports the limit');
}
ok(!eval { $N->snapshot_stem('production-lun'); 1 },
    'a volume this plugin did not name has no snapshot names');

# ---------------------------------------------------------------------------
# Fake array
# ---------------------------------------------------------------------------

{
    package FakeMSA;

    sub new {
        my ($class, %args) = @_;
        return bless { timeout => 15, requests => [], handler => $args{handler} }, $class;
    }
    sub timeout { my ($s, $v) = @_; $s->{timeout} = $v if defined $v; return $s->{timeout} }
    sub default_header { return }
    sub request {
        my ($self, $req) = @_;
        push @{ $self->{requests} }, $req;
        return $self->{handler}->($req, $req->uri->path, $self);
    }
    sub requests { return $_[0]{requests} }
    sub last_request { return $_[0]{requests}[-1] }
    sub paths { return [ map { $_->uri->path } @{ $_[0]{requests} } ] }
}

sub reply {
    my ($body, $code) = @_;
    my $h = HTTP::Headers->new('Content-Type' => 'application/json');
    return HTTP::Response->new($code // 200, undef, $h, encode_json($body));
}

# The array answers 200 for everything; the status object decides.
sub ok_status { return { status => [{ 'response-type' => 'Success', response => 'ok', 'return-code' => 0 }] } }
sub err_status {
    my ($message, $code) = @_;
    return { status => [{ 'response-type' => 'Error', response => $message,
                          'return-code' => $code // 1 }] };
}

sub make_api {
    my (%args) = @_;
    my $inner = delete $args{handler};

    my $ua = FakeMSA->new(handler => sub {
        my ($req, $path, $self) = @_;
        if ($path =~ m{^/api/login}) {
            return reply({ status => [{ 'response-type' => 'Success',
                                        response => 'abcdef0123456789abcdef0123456789',
                                        'return-code' => 1 }] });
        }
        return $inner->($req, $path, $self) if $inner;
        return reply(ok_status());
    });

    my $api = $API->new(
        portal => '10.0.0.9', username => 'manage', password => 'secret',
        storeid => 'msa1', type => 'hpemsa', ua => $ua, %args,
    );

    return ($api, $ua);
}

# ---------------------------------------------------------------------------
# Login
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api();
    $api->system_get();

    my $login = $ua->requests->[0];
    is($login->uri->path, '/api/login/' . sha256_hex('manage_secret'),
        'logs in with the SHA-256 of username_password, as documented');
    is($login->header('dataType'), 'json', 'asks for JSON');

    my $call = $ua->requests->[1];
    is($call->header('sessionKey'), 'abcdef0123456789abcdef0123456789',
        'later calls carry the session key header');
    is($call->header('dataType'), 'json', 'and keep asking for JSON');
}

{
    # SHA-256 is documented as incompatible with LDAP accounts, so a refusal
    # must fall back to Basic rather than failing outright.
    my @paths;
    my $ua = FakeMSA->new(handler => sub {
        my ($req, $path) = @_;
        push @paths, $path;
        if ($path =~ m{^/api/login/}) {
            return reply(err_status('Authentication failed'));
        }
        if ($path eq '/api/login') {
            return reply({ status => [{ 'response-type' => 'Success',
                                        response => 'f00dcafef00dcafef00dcafef00dcafe',
                                        'return-code' => 1 }] });
        }
        return reply(ok_status());
    });

    my $api = $API->new(portal => 'x', username => 'ldapuser', password => 'p', ua => $ua);
    $api->system_get();

    is($paths[0], '/api/login/' . sha256_hex('ldapuser_p'), 'hashed login tried first');
    is($paths[1], '/api/login', 'then Basic authentication');
    my ($basic) = grep { $_->uri->path eq '/api/login' } @{ $ua->requests };
    like($basic->header('Authorization'), qr/^Basic /, 'with an Authorization header');
}

{
    # Both methods refused: the message must name both, not just the last.
    my $ua = FakeMSA->new(handler => sub { reply(err_status('Authentication failed')) });
    my $api = $API->new(portal => 'x', username => 'u', password => 'p',
        storeid => 'msa1', type => 'hpemsa', ua => $ua);
    eval { $api->system_get() };
    like($@, qr/authentication failed/i, 'a total failure is reported');
    like($@, qr/Basic/, 'mentioning both methods');
    like($@, qr/hpe-username/, 'and what to check');
}

# ---------------------------------------------------------------------------
# HTTP 200 is not success
#
# The CLI answers 200 and puts the verdict in the status object. Treating the
# HTTP code as the answer would make a failed volume create look like it
# worked, and PVE would then record a disk that does not exist.
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub {
        return reply(err_status('The volume name is already in use.', 1));
    });

    eval { $api->volume_create('pve-msa1-100-d0', 1024 ** 3, pool => 'A') };
    like($@, qr/already in use/, 'the array message is surfaced');
    like($@, qr/create volume/, 'with the command that failed');
    like($@, qr/return code 1/, 'and the return code');
    like($@, qr/unique system-wide/, 'plus a hint about the shared namespace');
    like($@, qr/\[hpemsa:msa1\]/, 'tagged with the storage');
}

{
    my ($api) = make_api(handler => sub {
        return reply(err_status('Not enough free space in the pool.'));
    });
    eval { $api->volume_create('v', 1024 ** 4, pool => 'A') };
    like($@, qr/msa-pool/, 'a space failure points at the pool option');
}

{
    my ($api) = make_api(handler => sub {
        return reply(err_status('The volume is mapped and cannot be deleted.'));
    });
    eval { $api->volume_delete('v') };
    like($@, qr/Unmap it/, 'a mapped volume says what to do first');
}

{
    my ($api) = make_api(handler => sub {
        return reply(err_status('This command requires a license.'));
    });
    eval { $api->snapshot_create('v', 's') };
    my $err = $@;
    like($err, qr/requires a license/, "a refusal carries the array's own words");
    unlike($err, qr/licen[cs]e limit|Advanced Data Services/,
        '... and no licence explanation is guessed from them: that is only given'
      . " when 'show license' says the limit is reached (t/20)");
}

{
    # An expired session looks like an ordinary command error here.
    my $calls = 0;
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(ok_status()) unless $path =~ m{/show/system};
        $calls++;
        return reply(err_status('The session key is invalid.')) if $calls == 1;
        return reply({ %{ ok_status() }, system => [{ 'system-name' => 'msa1' }] });
    });

    my $system;
    {
        local $SIG{__WARN__} = sub { };
        $system = $api->system_get();
    }
    is($system->{'system-name'}, 'msa1', 'an expired session recovers transparently');
    is(scalar(grep { m{^/api/login} } @{ $ua->paths }), 2, 'by logging in again');
}

# ---------------------------------------------------------------------------
# Sizes
#
# "Volume sizes are aligned to 4.2 MB (4 MiB) boundaries [...] if the
# resulting size would be greater than 4.2 MB it will be decreased to the
# nearest 4.2 MB boundary." The array rounds DOWN, so the client must round
# UP or hand back less than PVE asked for.
# ---------------------------------------------------------------------------

my $MiB4 = 4 * 1024 * 1024;

is($API->align_size($MiB4), $MiB4, 'an aligned size is unchanged');
is($API->align_size(1), $MiB4, 'a tiny size becomes one granule');
is($API->align_size($MiB4 + 1), $MiB4 * 2, 'an unaligned size rounds UP');
is($API->align_size(32 * 1024 ** 3), 32 * 1024 ** 3, '32 GiB is already aligned');
ok($API->align_size(1024 ** 3 + 12345) >= 1024 ** 3 + 12345,
    'alignment never returns less than requested');

eval { $API->align_size(200 * 1024 ** 4) };
like($@, qr/128 TiB/, 'a size beyond the array maximum is refused');

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });
    $api->volume_create('pve-msa1-100-d0', 1024 ** 3 + 1, pool => 'A');
    my $path = $ua->last_request->uri->path;
    like($path, qr{/api/create/volume/}, 'create volume is a CLI path');
    like($path, qr{/size/1077936128B/}, 'the size is aligned and carries a unit');
    like($path, qr{/pve-msa1-100-d0$}, 'the name comes last, as the CLI expects');
}

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });
    $api->volume_create('v1', 1024 ** 3, pool => 'A', volume_group => 'pve');
    my $path = $ua->last_request->uri->path;
    like($path, qr{/pool/A/}, 'the pool is passed');
    like($path, qr{/volume-group/pve/}, 'and the volume group');
}

# ---------------------------------------------------------------------------
# Expand takes a delta, not a total
#
# PVE asks for the new absolute size. Passing that straight through would grow
# a 32 GiB volume to 64 GiB when the user asked for 33.
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });

    $api->volume_expand('pve-msa1-100-d0', 48 * 1024 ** 3,
        current_size => 32 * 1024 ** 3);

    my $path = $ua->last_request->uri->path;
    like($path, qr{/api/expand/volume/size/}, 'expand volume');
    like($path, qr{/size/17179869184B/}, 'sends the difference, not the total');
    like($path, qr{/pve-msa1-100-d0$}, 'for the right volume');
}

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });
    my $before = scalar @{ $ua->requests };
    is($api->volume_expand('v', 32 * 1024 ** 3, current_size => 32 * 1024 ** 3), 0,
        'expanding to the current size does nothing');
    is(scalar @{ $ua->requests }, $before, 'and sends no command');
}

# ---------------------------------------------------------------------------
# Listing
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        # The volumes basetype documents size, total-size and
        # allocated-size, each with a -numeric twin in 512-byte blocks.
        # Total Size and Alloc Size are only the printed column headings.
        return reply({ %{ ok_status() }, volumes => [
            { 'volume-name' => 'pve-msa1-100-d0',
              'size-numeric' => 67108864,
              'total-size-numeric' => 67108864,
              'allocated-size-numeric' => 2048,
              wwn => '600c0ff0001234560000000000000001' },
        ]}) if $path =~ m{/show/volumes};
        return reply(ok_status());
    });

    my $volumes = $api->volume_list('pve-msa1-');
    is(scalar @$volumes, 1, 'volumes returned');

    my $path = $ua->last_request->uri->path;
    # 'show volumes [details] [pattern <string>] [pool <pool>] [type ...]',
    # in the order the CLI Reference gives them.
    like($path, qr{/show/volumes/details/pattern/pve-msa1-},
        'filtered on the array by pattern, in the documented argument order');
    like($path, qr{/show/volumes/details/},
        'details requested, which is where the WWN lives');
    # MSA: 'show volumes' documents no 'type all' (dellemc's ME client sends
    # it). With no 'type' every type is listed; an undocumented keyword would
    # fail every listing.
    unlike($path, qr{/type/}, "no 'type' keyword unless asked for, so every type is listed");

    my $row = $volumes->[0];
    is($api->volume_size($row), 67108864 * 512,
        'the size comes from the documented property, in 512-byte blocks');
    is($api->volume_used($row), 2048 * 512,
        'and so does the allocated size');

    # A zero here is the damaging answer, not an error: volume_resize compares
    # against the current size, so every request would look like growth, and
    # PVE would show the disk as empty.
    cmp_ok($api->volume_size($row), '>', 0, 'a size never silently reads as zero');

    # Older spellings stay behind the documented ones rather than being
    # dropped: a firmware that answers with them still works.
    is($api->volume_size({ 'total-size-numeric' => 100 }), 100 * 512,
        'total-size answers when size is absent');
    is($api->volume_used({ 'alloc-size-numeric' => 8 }), 8 * 512,
        'and the printed column heading is accepted as a last resort');
    is($api->volume_wwid($row), '3600c0ff0001234560000000000000001',
        'the WWID is the WWN with the NAA prefix');
}

is($API->wwn_to_wwid('600c0ff000123456'), '3600c0ff000123456', 'short WWN still prefixed');
is($API->wwn_to_wwid('naa.600C0FF0001234560000000000000001'),
    '3600c0ff0001234560000000000000001', 'naa. form and case');
is($API->wwn_to_wwid('nonsense'), undef, 'an unusable WWN yields nothing');
is($API->wwn_to_wwid(undef), undef, 'undef WWN');

{
    # An exact lookup must not match a longer name: 'd1' is a prefix of 'd10'.
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, volumes => [
            { 'volume-name' => 'pve-msa1-100-d10', 'size-numeric' => 1 },
        ]}) if $path =~ m{/show/volumes};
        return reply(ok_status());
    });

    is($api->volume_get_by_name('pve-msa1-100-d1'), undef,
        'a near-miss name is not accepted as a match');
}

{
    # The CLI reports a missing volume as an ERROR, not an empty list, and
    # the only thing separating that error from a real one is the wording
    # the array chose. So the wording is not read: a pattern listing that
    # succeeds and does not contain the name settles it.
    my @paths;
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        push @paths, $path;
        return reply(ok_status()) unless $path =~ m{/show/volumes};
        # The exact-name form fails; the pattern listing works and is empty.
        return reply({ %{ ok_status() }, volumes => [] })
            if $path =~ m{/pattern/};
        return reply(err_status('The volume was not found.'));
    });

    is($api->volume_get_by_name('gone'), undef, 'a missing volume reads as undef');
    ok((grep { m{/pattern/gone} } @paths),
        'and the answer came from a listing, not from reading the message');
}

{
    # An array whose wording happens to contain 'not found' for a reason that
    # has nothing to do with this volume must not be read as "it is gone".
    # If the listing cannot settle it either, the original error is what the
    # caller gets — creating a second volume is the one unacceptable outcome.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(err_status('Storage pool not found.'))
            if $path =~ m{/show/volumes};
        return reply(ok_status());
    });

    my $answer = eval { $api->volume_get_by_name('pve-msa1-100-d0') };
    ok(!defined($answer) && $@, 'an unexplained failure is raised, not read as absent')
        or diag('answered: ' . (defined $answer ? 'a row' : 'undef'));
    like($@ // '', qr/Storage pool not found/,
        'and the array\'s own words are what the operator sees');
}

# ---------------------------------------------------------------------------
# Mapping
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, 'volume-view-mappings' => [
            { identifier => 'pve-c1-node1', lun => 1 },
            { identifier => 'pve-c1-node1', lun => 3 },
        ]}) if $path =~ m{/show/maps};
        return reply(ok_status());
    });

    is($api->next_free_lun('pve-c1-node1'), 2, 'the gap is filled first');
    is($api->next_free_lun('pve-c1-node1', base => 5), 5, 'a base can be raised');
    is($api->next_free_lun('other-host'), 1, 'another host starts at 1');

    $api->volume_map('pve-msa1-100-d0', 'pve-c1-node1');
    my $path = $ua->last_request->uri->path;
    like($path, qr{/api/map/volume/access/rw/initiator/pve-c1-node1\.%2A/lun/2/pve-msa1-100-d0$},
        'the mapping names the initiator and an explicit LUN, which the CLI requires');

    is($api->is_mapped('pve-msa1-100-d0', 'pve-c1-node1'), 1, 'existing mapping found');
    is($api->is_mapped('pve-msa1-100-d0', 'pve-c1-node9'), 0, 'another host is not');
}

{
    # A realistic row. The volume-view-mappings basetype gives 'nickname' as
    # the host or host group name and 'identifier' as the initiator's IQN or
    # WWPN, and a real array fills in both. Picking whichever field is defined
    # first then answers with the IQN for every row, so no LUN ever looks
    # used and the second volume mapped to a host collides with the first.
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, 'volume-view-mappings' => [
            { nickname => 'pve-c1-node1', lun => 1,
              identifier => 'iqn.1993-08.org.debian:01:node1' },
            { nickname => 'pve-c1-node1', lun => 3,
              identifier => 'iqn.1993-08.org.debian:01:node1' },
            { nickname => 'pve-c1-node2', lun => 2,
              identifier => 'iqn.1993-08.org.debian:01:node2' },
        ]}) if $path =~ m{/show/maps};
        return reply(ok_status());
    });

    is($api->next_free_lun('pve-c1-node1'), 2,
        'a LUN in use by this host is not handed out again');
    is($api->next_free_lun('PVE-C1-NODE1'), 2,
        'and the name is matched without regard to case');
    is($api->next_free_lun('iqn.1993-08.org.debian:01:node1'), 2,
        'the initiator id identifies the same host');
    is($api->next_free_lun('pve-c1-node2'), 1,
        "another host's LUNs are its own");

    is($api->is_mapped('pve-msa1-100-d0', 'pve-c1-node1'), 1,
        'the host name in nickname is a mapping');
    is($api->is_mapped('pve-msa1-100-d0', 'iqn.1993-08.org.debian:01:node2'), 1,
        'and so is an initiator id in identifier');
    is($api->is_mapped('pve-msa1-100-d0', 'pve-c1-node9'), 0,
        'a host that is not there is not');
}

{
    my @full = map { { identifier => 'h1', lun => $_ } } (1 .. 255);
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, 'volume-view-mappings' => \@full })
            if $path =~ m{/show/maps};
        return reply(ok_status());
    });
    eval { $api->next_free_lun('h1') };
    like($@, qr/every LUN/, 'LUN exhaustion is reported');
    like($@, qr/msa-lun-id-base/, 'with the option to change');
}

# ---------------------------------------------------------------------------
# Snapshots and clones
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });

    $api->snapshot_create('pve-msa1-100-d0', 'pve-msa1-100-d0-s-x');
    like($ua->last_request->uri->path,
        qr{/api/create/snapshots/volumes/pve-msa1-100-d0/pve-msa1-100-d0-s-x$},
        'create snapshots takes the source and the new name, as documented');

    # 'rollback volume [prompt yes|no] snapshot <snapshot> <volume>', per the
    # CLI Reference. Without 'prompt yes' the array waits for a confirmation
    # that a script is never going to give it.
    $api->snapshot_rollback('pve-msa1-100-d0', 'pve-msa1-100-d0-s-x');
    like($ua->last_request->uri->path,
        qr{/api/rollback/volume/prompt/yes/snapshot/pve-msa1-100-d0-s-x/pve-msa1-100-d0$},
        'rollback answers the confirmation prompt and names snapshot then volume');
}

# ---------------------------------------------------------------------------
# Capacity
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, pools => [
            { name => 'A', 'total-size-numeric' => 2000000000, 'total-avail-numeric' => 500000000 },
            { name => 'B', 'total-size-numeric' => 1000000000, 'total-avail-numeric' => 400000000 },
        ]}) if $path =~ m{/show/pools};
        return reply(ok_status());
    });

    my ($total, $used, $avail) = $api->get_managed_capacity();
    is($total, 3000000000 * 512, 'capacity sums every pool by default');
    is($avail, 900000000 * 512, 'available too');
    is($used, $total - $avail, 'used is derived');

    ($total, $used, $avail) = $api->get_managed_capacity(pool => 'A');
    is($total, 2000000000 * 512, 'a single pool can be selected');

    eval { $api->get_managed_capacity(pool => 'Z') };
    like($@, qr/pool 'Z' does not exist/, 'an unknown pool is reported');
    like($@, qr/A, B/, 'listing the ones that do');
}

{
    # No pools at all: fail loudly. Reporting zero would let PVE believe the
    # array is empty and allow allocations into nothing.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, pools => [] }) if $path =~ m{/show/pools};
        return reply(ok_status());
    });
    eval { $api->get_managed_capacity() };
    like($@, qr/no pools/, 'an array without pools is an error, not zero capacity');
}

{
    # Reported from an ME4024: 'pvesm status' showed the storage 100.00% used
    # with nothing available, and PVE refuses to allocate into a full pool.
    #
    # The pools basetype documents 'total-avail'. 'Avail' is the heading
    # 'show pools' PRINTS, and this file had read the heading — the second
    # time that has cost a release. A field the array does not carry reads as
    # 0, which is indistinguishable from a genuinely full pool.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, pools => [{
            name                  => 'A',
            'total-size'          => '2000.0GB',
            'total-size-numeric'  => 4000000000,
            'total-avail'         => '1500.0GB',
            'total-avail-numeric' => 3000000000,
        }]}) if $path =~ m{/show/pools};
        return reply(ok_status());
    });

    my ($total, $used, $avail) = $api->get_managed_capacity();
    is($total, 4000000000 * 512, 'total comes from total-size');
    is($avail, 3000000000 * 512, 'available comes from total-avail, not a heading');
    isnt($avail, 0, 'a real pool never reports itself full');
    is($used, $total - $avail, 'used is what is left over');
}

{
    # Older firmware spelling it 'avail' keeps working: this is a widening.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, pools => [
            { name => 'A', 'total-size-numeric' => 1000, 'avail-numeric' => 400 },
        ]}) if $path =~ m{/show/pools};
        return reply(ok_status());
    });
    my (undef, undef, $avail) = $api->get_managed_capacity();
    is($avail, 400 * 512, "the older 'avail' spelling is still read");
}

# ---------------------------------------------------------------------------
# Host commands, as the CLI Reference documents them
#
# These run on the first activation of the storage, so getting them wrong
# means the storage never comes up at all. Both were guessed before being
# checked against Dell's guide, and both guesses were wrong: the keyword is
# 'initiators', not 'id', and attaching an initiator to an existing host is
# 'add host-members', not 'set initiator' — which is a different command that
# names an initiator and does not attach it to anything.
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api();

    $api->host_create('pve-pve-node1',
        ['iqn.1993-08.org.debian:01:aaaa', 'iqn.1993-08.org.debian:01:bbbb']);

    my $path = $ua->last_request->uri->path;
    like($path, qr{/api/create/host/initiators/},
        "create host uses the 'initiators' keyword");
    like($path, qr{/pve-pve-node1$},
        '... and the host name comes last, after every parameter');
    like($path, qr{aaaa%2Ciqn|aaaa,iqn},
        '... with the initiators as one comma-separated list');

    $api->host_add_initiators('pve-pve-node1',
        ['iqn.1993-08.org.debian:01:cccc']);

    $path = $ua->last_request->uri->path;
    like($path, qr{/api/add/host-members/initiators/},
        'adding an initiator to an existing host uses add host-members');
    like($path, qr{/pve-pve-node1$}, '... with the host name last');
    unlike($path, qr{set/initiator},
        '... and never set initiator, which does something else entirely');

    # Nothing to add is not a command.
    my $before = scalar @{ $ua->requests };
    $api->host_add_initiators('pve-pve-node1', []);
    is(scalar @{ $ua->requests }, $before,
        'an empty initiator list sends nothing at all');
}

# ---------------------------------------------------------------------------
# map volume: one documented order, the volume last
#
# dellemc's ME client falls back to the ME4 order (volume first) when the ME5
# one is refused. HPE documents only the volume-last form, so a refusal is
# reported, never retried in a shape the array does not document.
# ---------------------------------------------------------------------------

{
    my @paths;
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        push @paths, $path;
        return reply({ status => [{ 'response-type' => 'Success',
                                    'return-code' => 0 }],
                       'volume-view-mappings' => [] })
            if $path =~ m{/show/maps};
        return reply(ok_status());
    });

    my $lun = $api->volume_map('pve-msa1-100-d0', 'pve-pve-node1', lun => 7);
    is($lun, 7, 'the LUN chosen is the one reported back');

    my ($map_path) = grep { m{/map/volume/} } @paths;
    like($map_path, qr{/map/volume/access/rw/initiator/pve-pve-node1\.%2A/lun/7/pve-msa1-100-d0$},
        'the volume comes last, after the lun');
    is(scalar(grep { m{/map/volume/} } @paths), 1, 'one command');
}

{
    my @map_paths;
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        if ($path =~ m{/map/volume/}) {
            push @map_paths, $path;
            return reply(err_status('Invalid parameter', -10001));
        }
        return reply(ok_status());
    });

    ok(!eval { $api->volume_map('pve-msa1-100-d0', 'pve-pve-node1', lun => 1); 1 },
        'a refused map is a failure');
    is(scalar(@map_paths), 1, '... and is not retried in another argument order');
    like($@, qr/Invalid parameter/, "... reported with the array's reason");
}

# ---------------------------------------------------------------------------
# A mapping row names an initiator, not a host
#
# 'show maps' reports Serial Number, Name, Ports, LUN, Access, Identifier,
# Nickname and Profile — there is no host-name column. Asking "is this volume
# mapped to host X" by comparing against a host name alone therefore always
# answers no, and the plugin would remap on every activation, taking a new LUN
# each time.
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({
            status => [{ 'response-type' => 'Success', 'return-code' => 0 }],
            'volume-view-mappings' => [
                { identifier => 'iqn.1993-08.org.debian:01:node1',
                  nickname   => 'pve-pve-node1',
                  lun => '3', access => 'read-write' },
            ],
        }) if $path =~ m{/show/maps};
        return reply(ok_status());
    });

    ok($api->is_mapped_to_any('pve-msa1-100-d0', ['pve-pve-node1']),
        'a row is matched by the nickname, which is the host name here');

    ok($api->is_mapped_to_any('pve-msa1-100-d0',
            ['iqn.1993-08.org.debian:01:node1']),
        'and by the initiator id, which is what Identifier holds');

    ok($api->is_mapped_to_any('pve-msa1-100-d0',
            ['pve-other-node', 'iqn.1993-08.org.debian:01:node1']),
        'any one of the identities is enough');

    ok(!$api->is_mapped_to_any('pve-msa1-100-d0', ['pve-some-other-node']),
        'and a node that is not there is not matched');

    ok(!$api->is_mapped_to_any('pve-msa1-100-d0', []),
        'an empty identity list matches nothing');

    # Case: initiator ids are compared without regard to it.
    ok($api->is_mapped_to_any('pve-msa1-100-d0',
            ['IQN.1993-08.ORG.DEBIAN:01:NODE1']),
        'initiator ids match regardless of case');

    my $mappings = $api->volume_mappings('pve-msa1-100-d0');
    is($mappings->[0]{host}, 'pve-pve-node1',
        'the friendliest name is what is reported back for unmapping');
    is($mappings->[0]{lun}, '3', 'and the LUN comes with it');
}

# ---------------------------------------------------------------------------
# show ports: the array says which ports are usable
#
# The documented fields are Media (FC(P), FC(L), SAS, iSCSI), Target ID — the
# node name for an iSCSI port — Status (Up, Warning, Error, Not Present,
# Disconnected), IP Address and Health. Offering a port the array calls Not
# Present to the login loop costs this node a probe at best, and a discovery
# plus a login timeout at worst.
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({
            status => [{ 'response-type' => 'Success', 'return-code' => 0 }],
            port => [
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.11', status => 'Up', health => 'OK' },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.12', status => 'Disconnected' },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.13', status => 'Not Present' },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '0.0.0.0', status => 'Up' },
                { media => 'FC(P)', 'target-id' => '207000c0ff1a2b3c',
                  status => 'Up' },
                { media => 'SAS', 'target-id' => '500c0ff1a2b3c000', status => 'Up' },
                # An unfamiliar firmware that reports no status at all must
                # not make the storage unusable.
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.14' },
                # Only the numbers (Table 98): Not Present (3), Disconnected
                # (6), Error (2), and a Fault health (2). Reading the text
                # first and then comparing the number as text kept these.
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.15', 'status-numeric' => 3 },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.16', 'status-numeric' => 6 },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.17', 'status-numeric' => 2 },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.18', status => 'Up', 'status-numeric' => 0,
                  'health-numeric' => 2 },
                # The text and the number disagreeing: either one saying
                # unusable is enough.
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.19', status => 'Up', 'status-numeric' => 6 },
                # Up (0) and Warning (1) by number alone are usable.
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.20', 'status-numeric' => 0 },
                { media => 'iSCSI', 'target-id' => 'iqn.1988-11.com.dell:01.me5',
                  'ip-address' => '10.0.0.21', 'status-numeric' => 1 },
            ],
        }) if $path =~ m{/show/ports};
        return reply(ok_status());
    });

    my $portals = $api->iscsi_portals();

    is_deeply([map { $_->{portal} } @$portals],
        ['10.0.0.11:3260', '10.0.0.14:3260', '10.0.0.20:3260', '10.0.0.21:3260'],
        'only usable iSCSI ports with a real address are offered, by text or by number');

    is($portals->[0]{iqn}, 'iqn.1988-11.com.dell:01.me5',
        "the target IQN comes from 'Target ID', as documented");

    my $fc = $api->fc_ports();
    is(scalar(@$fc), 1, 'FC ports are picked out by media, which reads FC(P)');
    isnt($fc->[0]{media}, 'SAS', 'and SAS is not mistaken for one');
}

# ---------------------------------------------------------------------------
# Is this initiator already on this host?
#
# 'show host-groups' nests initiators inside hosts, and the JSON shape varies
# by firmware. Answering "no" when the answer is yes means re-adding a member
# on every host check, which the array refuses — and a refusal there fails
# activate_storage, so a working storage would go inactive.
# ---------------------------------------------------------------------------

{
    my ($api) = make_api();

    my $iqn = 'iqn.1993-08.org.debian:01:node1';

    # Whatever the firmware nests it in, the id is findable.
    my @shapes = (
        { name => 'h1', initiator => [{ id => $iqn, nickname => 'node1' }] },
        { name => 'h1', initiators => { initiator => [{ 'initiator-id' => $iqn }] } },
        { name => 'h1', 'host-members' => [{ id => uc($iqn) }] },
        { name => 'h1', id => $iqn },
    );

    for my $i (0 .. $#shapes) {
        ok($api->host_has_initiator($shapes[$i], $iqn),
            "the initiator is found however the firmware nests it (shape $i)");
    }

    ok(!$api->host_has_initiator({ name => 'h1', initiator => [{ id => 'iqn.other' }] },
            $iqn),
        'and a host without it says so');

    ok(!$api->host_has_initiator({ name => 'h1' }, $iqn),
        'as does a host with no initiators at all');

    ok(!$api->host_has_initiator({ name => 'h1', id => $iqn }, ''),
        'an empty initiator id matches nothing');

    # A structure that refers to itself must not spin.
    my $loop = { name => 'h1' };
    $loop->{self} = $loop;
    my $done = eval { $api->host_has_initiator($loop, $iqn); 1 };
    ok($done, 'a self-referential structure terminates');
}

# ---------------------------------------------------------------------------
# Finding a host the array already has
#
# Reported from an ME4024: the plugin created the host, then could never find
# it again, so every activation asked for it once more and the array refused
# with -10389. The storage went inactive and stayed there.
#
# The cause is the shape of the answer. 'show host-groups' does not carry a
# top-level list of hosts: the hosts are NESTED inside the groups, under their
# own key. Reading only a top-level 'hosts' array found nothing, and the
# fallback then returned the GROUPS — whose names are group names, so no
# lookup could ever match.
# ---------------------------------------------------------------------------

{
    # The shape an ME4 actually sends: groups at the top, hosts inside them.
    my $nested = sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() },
            'host-group' => [{
                'durable-id' => 'HGU',
                name         => 'UNGROUPED',
                host         => [
                    { 'durable-id' => 'HV0', name => 'pve-pve-node1',
                      initiator => [{ id => 'iqn.1993-08.org.debian:01:n1' }] },
                    { 'durable-id' => 'HV1', name => 'other-node' },
                ],
            }],
        }) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    };

    my ($api) = make_api(handler => $nested);

    my $hosts = $api->host_list();
    is(scalar(@$hosts), 2, 'hosts nested inside a host group are found');
    is_deeply([sort map { $_->{name} } @$hosts],
        ['other-node', 'pve-pve-node1'], '... and they are hosts, not groups');

    ok(!grep({ ($_->{name} // '') eq 'UNGROUPED' } @$hosts),
        'the group itself is never returned as a host');

    my $host = $api->host_get_by_name('pve-pve-node1');
    ok($host, 'the host this node created is found again');
    is($host->{'durable-id'}, 'HV0', '... and it is the right object');

    # The array's uniqueness check on a host name ignores case, so an exact
    # comparison answering "no" is how the plugin asks for a host that is
    # already there.
    ok($api->host_get_by_name('PVE-PVE-NODE1'),
        'a name differing only in case is the same host to the array');

    ok(!$api->host_get_by_name('pve-pve-node2'), 'a host that is absent is absent');
    ok(!$api->host_get_by_name(''), 'an empty name matches nothing');
}

{
    # A flat answer, and the host-view spelling of the name field, both still
    # work: this is a widening, not a replacement.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() },
            hosts => [{ 'host-name' => 'pve-pve-node1', 'durable-id' => 'HV0' }],
        }) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    });

    my $host = $api->host_get_by_name('pve-pve-node1');
    ok($host, "a flat 'hosts' array with the host-view spelling still resolves");
}

{
    # An array with groups but no hosts must answer "no hosts". Handing back
    # the groups is what made a group name look like a host name.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() },
            'host-group' => [{ name => 'UNGROUPED', 'durable-id' => 'HGU' }],
        }) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    });

    is_deeply($api->host_list(), [], 'a group is never mistaken for a host');
    ok(!$api->host_get_by_name('UNGROUPED'),
        'and a group name does not resolve to a host object');
}

{
    # An answer that refers to itself must terminate rather than spin.
    my ($api) = make_api();
    my $loop = { 'host-group' => [] };
    push @{ $loop->{'host-group'} }, { name => 'g', host => [ $loop ] };
    my $done = eval { $api->_collect_hosts($loop); 1 };
    ok($done, 'a self-referential answer terminates');
}

# ---------------------------------------------------------------------------
# The array's own answers, kept verbatim
#
# Captured from a customer's PowerVault ME4024 running GT280R011-01. Every
# other field name in these clients came from Dell's documentation; these two
# came from hardware, so they are stored as they arrived and read from disk
# rather than retyped. If a future change breaks against the shape a real
# array sends, that is what should fail.
# ---------------------------------------------------------------------------

sub fixture {
    my ($name) = @_;

    my $path = "t/fixtures/me4024/$name.json";
    open(my $fh, '<', $path) or die "cannot read $path: $!\n";
    my $raw = do { local $/; <$fh> };
    close($fh);

    return decode_json($raw);
}

{
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(fixture('me4024-show-host-groups')) if $path =~ m{/show/host-groups};
        return reply(fixture('me4024-show-pools'))       if $path =~ m{/show/pools};
        return reply(ok_status());
    });

    my $hosts = $api->host_list();
    is(scalar(@$hosts), 1, 'the ME4024 answer yields its one host');
    is($hosts->[0]{name}, 'pve16', '... by its host name, not its group name');
    is($hosts->[0]{'durable-id'}, 'H2', '... and it is the host object');

    my $host = $api->host_get_by_name('pve16');
    ok($host, 'the host is found by name');
    ok($api->host_has_initiator($host, '100000109b643c08'),
        '... with its FC initiator nested two levels down');

    ok(!$api->host_get_by_name('pvegroup01'),
        'the enclosing group is not reachable as a host');

    # The numbers the customer measured, from the payload they measured them
    # from. 512-byte blocks throughout.
    my ($total, $used, $avail) = $api->get_managed_capacity();
    is($total, (29913776128 + 5552865280) * 512, 'both pools are summed');
    is($avail, (13716258816 + 79929344) * 512, 'available comes from total-avail');

    ($total, $used, $avail) = $api->get_managed_capacity(pool => 'B');
    is($total, 5552865280 * 512, "pool B's total matches the array");
    is($avail, 79929344 * 512, "... and its 40.9GB free is not 0");
    cmp_ok($used / $total, '>', 0.98, '... which is 98.56% used, as measured');
    cmp_ok($used / $total, '<', 0.99, '... and not the 100% that blocked it');
}

# ---------------------------------------------------------------------------
# 'show maps' on real hardware
#
# Three defects, each hidden by the one before it, all found on an ME4024
# running GT280R011-01 once the storage could finally come up.
#
#  1. The identifier grammar. 'map'/'unmap' take an INITIATOR by bare name; a
#     host is '<name>.*' and a host group '<name>.*.*'. The bare host name was
#     sent, looked up as an initiator, and refused with -10386 — so no volume
#     could ever be mapped.
#  2. The answer nests. Top level is 'volume-view', one per volume, each
#     carrying its rows under 'volume-view-mappings'. Indexing the top level
#     found nothing, every LUN looked free, and the SECOND volume mapped to a
#     host was refused with -3177.
#  3. Every volume carries a placeholder row for its default mapping, whose
#     identifier is the display string 'all other initiators'. It was read as
#     a host and unmapped on every delete, failing with -10007.
#
# The payload below is that array's, kept verbatim.
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(fixture('me4024-show-maps')) if $path =~ m{/show/maps};
        return reply(ok_status());
    });

    my $rows = $api->mapping_list();
    is(scalar(@$rows), 3, 'rows nested inside each volume-view are found');

    my %by_volume;
    push @{ $by_volume{ $_->{'volume-name'} // '?' } }, $_ for @$rows;
    ok($by_volume{'pve-me4_SSD-999-d0'},
        "each row carries down the volume it belongs to");
    is(scalar(@{ $by_volume{'pve-sas'} }), 1, '... for every volume in the answer');

    # The placeholder is present in the raw rows and absent from the mappings.
    my $mappings = $api->volume_mappings('pve-me4_SSD-999-d0');
    is(scalar(@$mappings), 1, 'the default-mapping placeholder is not a mapping');
    is($mappings->[0]{host}, 'pve-pve-host15',
        '... and the real row is named by its host, with the suffix dropped');

    ok(!grep({ ($_->{host} // '') =~ /all other initiators/ } @$mappings),
        'a display string is never handed back as a host to unmap');

    # The LUN the array actually gave out must not be handed out again.
    is($api->next_free_lun('pve-pve-host15', base => 4), 5,
        'LUN 4 is in use by this host, so the next volume gets 5');

    ok($api->is_mapped_to_any('pve-me4_SSD-999-d0', ['pve-pve-host15']),
        'the volume is seen as mapped to this node');
    ok(!$api->is_mapped_to_any('pve-me4_SSD-999-d0', ['pve-pve-host16']),
        "... and not to a host that does not hold it");

    # 'show maps <volume>' is asked to filter; this proves the plugin does not
    # rely on it having done so. The fake above answers with every volume's
    # rows whatever it is asked about — which is what a firmware that ignores
    # the argument would do — and the unmap path must not act on a neighbour's
    # mapping.
    ok(!grep({ ($_->{host} // '') =~ /pvegroup01/ }
             @{ $api->volume_mappings('pve-me4_SSD-999-d0') }),
        "another volume's mapping never reaches the unmap path");

    ok(!$api->is_mapped_to_any('pve-me4_SSD-999-d0', ['pvegroup01']),
        '... and never makes an unmapped volume look mapped');
}

{
    # A mapping recorded against a host GROUP occupies that LUN on every host
    # in the group, and nothing here can tell whether this node is one of
    # them. It counts as used: being wrong that way costs one id out of 255,
    # being wrong the other way is the -3177 the array answers with.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(fixture('me4024-show-maps')) if $path =~ m{/show/maps};
        return reply(ok_status());
    });

    is($api->next_free_lun('some-other-host', base => 2), 3,
        'a group-level mapping holds its LUN against everyone');
}

# ---------------------------------------------------------------------------
# The identifier grammar, both directions
# ---------------------------------------------------------------------------

{
    my ($api) = make_api();

    is($api->_host_arg('pve-pve-host15'), 'pve-pve-host15.*',
        'a host is addressed as <name>.*');
    is($api->_host_arg('pve-pve-host15.*'), 'pve-pve-host15.*',
        '... and never doubled if it already carries it');
    is($api->_host_arg(''), '', 'an empty name is left alone for _cmd to refuse');
    is($api->_host_arg(undef), undef, '... as is no name at all');

    # '$' also matches before a trailing newline, so a name that ends in one
    # would be judged to carry the suffix when it does not.
    is($api->_host_arg("pve-host\n"), "pve-host\n.*",
        'the suffix check is anchored at the end of the string, not the line');

    is($api->_strip_map_suffix('pve-pve-host15.*'), 'pve-pve-host15',
        'a host nickname loses its one suffix');
    is($api->_strip_map_suffix('pvegroup01.*.*'), 'pvegroup01',
        'a host group loses both');
    is($api->_strip_map_suffix('100000109b643c08'), '100000109b643c08',
        'a WWPN is untouched');
    is($api->_strip_map_suffix(undef), undef, 'and nothing stays nothing');
}

{
    # The placeholder is recognised by its access, not by the words in it: a
    # display string can be translated or reworded, "no access" cannot.
    my ($api) = make_api();

    ok(!$api->_is_real_mapping({ 'access-numeric' => 0, access => 'not-mapped',
                                 identifier => 'all other initiators' }),
        'access-numeric 0 is not a mapping');
    ok(!$api->_is_real_mapping({ access => 'not-mapped' }),
        '... nor is not-mapped without the numeric twin');
    ok(!$api->_is_real_mapping({ access => 'Not-Mapped' }),
        '... whatever case the array uses');
    ok($api->_is_real_mapping({ 'access-numeric' => 3, access => 'read-write' }),
        'read-write is');
    ok($api->_is_real_mapping({ 'access-numeric' => 1, access => 'read-only' }),
        'and so is read-only');
    ok($api->_is_real_mapping({ nickname => 'h.*' }),
        'a row that says nothing about access is kept, not dropped');
}

# ---------------------------------------------------------------------------
# A host belonging to no group
#
# The one shape nobody has captured. The ME CLI prints ungrouped hosts in a
# separate block, and which key they arrive under in JSON is unknown — so the
# key list must not be what decides. Every object in an ME answer names its
# own type in 'object-name', and a row that says it is a host is a host
# whichever key it came under.
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() },
            # A key this plugin has never heard of.
            'unattached-hosts' => [{
                'object-name' => 'host',
                'durable-id'  => 'H9',
                name          => 'pve-pve-host15',
                initiator     => [{ 'object-name' => 'initiator',
                                    id => '100000109b643bca' }],
            }],
        }) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    });

    my $host = $api->host_get_by_name('pve-pve-host15');
    ok($host, 'a host under an unknown key is still found, because it says it is one');
    ok($api->host_has_initiator($host, '100000109b643bca'),
        '... with its initiators intact');
}

{
    # And the converse: a row reached through a host key that names itself
    # something else is that other thing, never a host.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() },
            host => [{ 'object-name' => 'host-group', name => 'pvegroup01' }],
        }) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    });

    is_deeply($api->host_list(), [],
        'a group under the host key is still not a host');
}

# ---------------------------------------------------------------------------
# A refusal recognised by its return code
#
# When the lookup cannot see the host, the array's own refusal is the only
# evidence left that it exists. It is read from the return code and never from
# the wording: the wording is localised, and the rendered message also carries
# the command this plugin sent.
# ---------------------------------------------------------------------------

{
    my $refuse = sub {
        my ($req, $path) = @_;
        return reply({ status => [{
            'response-type' => 'Error',
            'return-code'   => -10389,
            response        => 'The specified host name is already in use.',
        }]}) if $path =~ m{/create/host};
        return reply(ok_status());
    };

    my ($api) = make_api(handler => $refuse);

    is($api->host_create_or_exists('pve-pve-node1', ['iqn.x']), 0,
        'the array refusing -10389 is reported as "it already exists"');

    ($api) = make_api(handler => $refuse);
    ok(!eval { $api->host_create('pve-pve-node1', ['iqn.x']); 1 },
        'without allow_codes the same refusal still dies');
    like($@, qr/-10389/, '... naming the code');

    # A different failure is still a failure.
    ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ status => [{
            'response-type' => 'Error',
            'return-code'   => -10058,
            response        => 'The specified initiator does not exist.',
        }]}) if $path =~ m{/create/host};
        return reply(ok_status());
    });
    ok(!eval { $api->host_create_or_exists('pve-pve-node1', ['iqn.x']); 1 },
        'a refusal for any other reason is not swallowed');
}

{
    # Adding an initiator that is already a member is the state we wanted —
    # but that is established by reading the host back, never by the words of
    # the refusal (rule 30). The refusal for an initiator that belongs to
    # ANOTHER host may say "already" just the same, and taking that as
    # success would attach this node to a host that is not this node.
    my $groups = sub {
        my (@initiators) = @_;
        return { %{ ok_status() }, 'host-group' => [{
            'object-name' => 'host-group', name => '-ungrouped-',
            host => [{ 'object-name' => 'host', name => 'pve-pve-node1',
                       initiator => [ map { { 'object-name' => 'initiator',
                                              id => $_, nickname => '' } } @initiators ] }],
        }] };
    };

    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(err_status('The initiator is already a member of the host', -1))
            if $path =~ m{/add/host-members};
        return reply($groups->('iqn.test')) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    });
    ok(eval { $api->host_add_initiators('pve-pve-node1', ['iqn.test']); 1 },
        'a refused add is success when the host, read back, carries the initiator')
        or diag($@);

    my ($api1) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(err_status('The initiator is already in use by host other', -1))
            if $path =~ m{/add/host-members};
        return reply($groups->('iqn.someone-else')) if $path =~ m{/show/host-groups};
        return reply(ok_status());
    });
    ok(!eval { $api1->host_add_initiators('pve-pve-node1', ['iqn.test']); 1 },
        'a refusal that says "already" is NOT success when the initiator is not on this host');

    my ($api2) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply(err_status('No such host', -10058))
            if $path =~ m{/add/host-members};
        return reply(ok_status());
    });

    ok(!eval { $api2->host_add_initiators('pve-pve-node1', ['iqn.test']); 1 },
        'but a real failure still is one');
}

# ---------------------------------------------------------------------------
# What else is in a host: a list that is complete, or none
# ---------------------------------------------------------------------------

{
    my ($api) = make_api();
    my $row = sub { return { 'object-name' => 'initiator', id => $_[0], nickname => 'n' } };
    my $w = '10000090fa000a01';

    is_deeply($api->host_initiators({ name => 'h', 'member-count' => 2,
            initiator => [ $row->('10:00:00:90:FA:00:0A:01'), $row->('IQN.1993-08.org.debian:01:A') ] }),
        [ $w, 'iqn.1993-08.org.debian:01:a' ], 'the members of a host, in one spelling');
    is_deeply($api->host_initiators({ name => 'h', initiator => $row->($w) }), [ $w ],
        '... a single member that is not in a list');

    is($api->host_initiators({ name => 'h', 'member-count' => 3, initiator => [ $row->($w) ] }), undef,
        'fewer members than the host says it has is not an answer');
    is($api->host_initiators({ name => 'h', initiator => [ $row->($w), { nickname => 'x' } ] }), undef,
        '... nor is a member without an id');
    is($api->host_initiators({ name => 'h', 'member-count' => 0 }), undef, '... nor no members at all');
    is($api->host_initiators($_), undef, '... nor a row that is not one') for undef, 'h', [];
}

# ---------------------------------------------------------------------------
# Pool capacity
#
# 'show pools' reports Total Size, Avail and Snap Size. Reading the wrong
# spelling of Avail leaves available at 0, which makes every pool look full:
# PVE then refuses to allocate and the capacity alert fires on the first poll.
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({
            status => [{ 'response-type' => 'Success', 'return-code' => 0 }],
            pools => [
                { name => 'A', 'total-size-numeric' => 2_000_000,
                  'avail-numeric' => 1_500_000, 'snap-size-numeric' => 100_000 },
            ],
        }) if $path =~ m{/show/pools};
        return reply(ok_status());
    });

    my ($total, $used, $avail) = $api->get_managed_capacity();

    is($total, 2_000_000 * 512, 'the total comes from Total Size');
    is($avail, 1_500_000 * 512, 'the available comes from Avail');
    is($used,  500_000 * 512,   'and used is what is left over');
    cmp_ok($avail, '>', 0, 'a healthy pool never reads as full');
}

{
    # Two pools, and only one of them asked for.
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({
            status => [{ 'response-type' => 'Success', 'return-code' => 0 }],
            pools => [
                { name => 'A', 'total-size-numeric' => 1000, 'avail-numeric' => 400 },
                { name => 'B', 'total-size-numeric' => 3000, 'avail-numeric' => 3000 },
            ],
        }) if $path =~ m{/show/pools};
        return reply(ok_status());
    });

    my ($total, $used, $avail) = $api->get_managed_capacity(pool => 'B');
    is($total, 3000 * 512, 'only the named pool is counted');

    ($total, $used, $avail) = $api->get_managed_capacity();
    is($total, 4000 * 512, 'and without a name, all of them are');

    ok(!eval { $api->get_managed_capacity(pool => 'nosuch'); 1 },
        'a pool that does not exist is an error');
    like($@, qr/does not exist.*A, B|Available pools/s,
        '... listing the pools that do');
}

# ---------------------------------------------------------------------------
# A name must never be able to act as a wildcard
#
# `show volumes` documents pattern as taking *, ? and [], so those characters
# have to survive escaping in that one argument. They were surviving in EVERY
# argument — and `delete volumes` takes the name positionally, so a name of
# 'pve-msa1-*' would have asked the array to delete every volume of the
# storage. Nothing generates such a name and the ownership gate would refuse
# it; the transport still should not be able to express it.
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });

    $api->volume_delete('pve-msa1-*');
    my $path = $ua->last_request->uri->path;
    unlike($path, qr/\*/, 'a wildcard in a delete target is escaped')
        or diag("the array would have been asked to delete: $path");
    like($path, qr/%2A/i, 'and sent as a literal character');

    $api->volume_delete('pve-msa1-100-d0');
    like($ua->last_request->uri->path, qr{/delete/volumes/pve-msa1-100-d0$},
        'an ordinary name is untouched');
}

{
    # The pattern argument still gets its wildcards, or listing by prefix
    # stops working.
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, volumes => [] })
            if $path =~ m{/show/volumes};
        return reply(ok_status());
    });

    $api->volume_list('pve-msa1-*');
    my $path = $ua->last_request->uri->path;
    like($path, qr{/pattern/pve-msa1-\*}, 'the pattern argument keeps its wildcard');

    # And only the argument that follows the literal 'pattern' token.
    $api->volume_list('pve-msa1-*', pool => 'A*B');
    unlike($ua->last_request->uri->path, qr/A\*B/,
        'a wildcard anywhere else is still escaped');
}

# ---------------------------------------------------------------------------
# An empty argument shifts every argument after it
#
# The ME CLI is positional. 'unmap volume initiator <host> <volume>' with an
# empty host becomes 'unmap volume initiator <volume>', and Dell's guide is
# explicit that omitting the initiator removes the DEFAULT mapping — from
# every host on the array, not just this node.
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });

    for my $empty (undef, '') {
        my $shown = defined $empty ? "''" : 'undef';

        ok(!eval { $api->volume_unmap('pve-msa1-100-d0', $empty); 1 },
            "an unmap with a $shown initiator is refused")
            or diag('this would have removed the DEFAULT mapping, which'
                  . ' affects every host on the array');
        like($@ // '', qr/is empty/, "... saying which argument ($shown)");
    }

    # The same protection for every other command, since it lives in the
    # transport rather than in one caller.
    ok(!eval { $api->volume_delete(''); 1 },
        'and a delete with an empty name is refused too');

    # An ordinary command is unaffected.
    ok(eval { $api->volume_unmap('pve-msa1-100-d0', 'pve-c1-node1'); 1 },
        'a complete command still goes through');
    like($ua->last_request->uri->path,
        qr{/unmap/volume/initiator/pve-c1-node1\.%2A/pve-msa1-100-d0$},
        'with the initiator in its own position');
}

# ---------------------------------------------------------------------------
# MSA: a warning is not an error, and an error is never a warning
#
# HPE's API chapter: "-1000 to -1999: The command completed with a warning."
# The same guide's status basetype says any non-zero code failed. A warning
# read as a failure reports a create that succeeded as failed; a failure read
# as success reports a delete done while the volume stays (rule 21a). So a
# warning-range code passes only when response-type agrees.
# ---------------------------------------------------------------------------

{
    my $cases = [
        # response-type, numeric, code, ok?, what
        ['Success', 0,     0, 1, 'code 0 is success'],
        ['Warning', 3, -1500, 1, 'a warning-range code with response-type Warning'],
        ['Info',    2, -1000, 1, '... or Info, at the top of the range'],
        ['Warning', 3, -1999, 1, '... at the bottom of the range'],
        ['Error',   1, -1500, 0, 'a warning-range code with response-type Error is a failure'],
        [undef,     undef, -1500, 0, '... and so is one with no response-type at all'],
        ['Warning', 3, -2000, 0, 'just outside the range is a failure'],
        ['Warning', 3,  -999, 0, '... on either side'],
        ['Error',   1, -10001, 0, 'an ordinary failure'],
        ['Success', 1,     0, 0, 'response-type-numeric 1 (Error) outranks the text'],
        ['Success', 0, 'abc', 0, 'a code that is not a number is a failure'],
    ];

    for my $case (@$cases) {
        my ($type, $numeric, $code, $want, $what) = @$case;
        my %status = ('return-code' => $code, response => 'r');
        $status{'response-type'} = $type if defined $type;
        $status{'response-type-numeric'} = $numeric if defined $numeric;
        is($API->_status_ok(\%status) ? 1 : 0, $want, $what);
    }
}

{
    my @warned;
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ status => [{ 'response-type' => 'Warning',
            'response-type-numeric' => 3, 'return-code' => -1234,
            response => 'Volume created; pool is overcommitted' }] })
            if $path =~ m{/create/volume/};
        return reply(ok_status());
    });
    no warnings 'redefine';
    local *PVE::Storage::Custom::HPE::Common::REST::log_warn = sub { push @warned, $_[1] };

    ok(eval { $api->volume_create('pve-msa1-100-d0', 1024 ** 3, pool => 'A'); 1 },
        'a create that completed with a warning is a create that completed')
        or diag($@);
    ok((grep { /overcommitted/ && /-1234/ } @warned),
        "... and the array's warning reaches the log");
}

{
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ status => [{ 'response-type' => 'Error',
            'response-type-numeric' => 1, 'return-code' => -1234,
            response => 'it failed' }] })
            if $path =~ m{/delete/volumes/};
        return reply(ok_status());
    });

    ok(!eval { $api->volume_delete('pve-msa1-100-d0'); 1 },
        'a delete the array calls an Error is a failure, whatever range its code is in');
}

# ---------------------------------------------------------------------------
# MSA: create volume needs a pool, and keeps its snapshots
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub { reply(ok_status()) });

    my $before = scalar @{ $ua->requests };
    ok(!eval { $api->volume_create('pve-msa1-100-d0', 1024 ** 3); 1 },
        "'pool' is required by 'create volume'");
    like($@, qr/msa-pool/, '... and the message names the option');
    is(scalar @{ $ua->requests }, $before, '... and nothing was sent');

    $api->volume_create('pve-msa1-100-d0', 1024 ** 3, pool => 'B',
        snapshot_retention => 'never-delete', tier_affinity => 'performance',
        usage_type => 'virtualization', volume_group => 'vg1');
    my $path = $ua->last_request->uri->path;
    like($path,
        qr{/api/create/volume/pool/B/size/1073741824B/snapshot-retention-priority/never-delete/tier-affinity/performance/usage-type/virtualization/volume-group/vg1/pve-msa1-100-d0$},
        'the parameters go in the documented order, the name last');
}

# ---------------------------------------------------------------------------
# MSA: the iSCSI address is in port-details
#
# The port basetype embeds fc-port / iscsi-port under 'port-details', and
# 'ip-address' is an iscsi-port property. Reading only the port row finds no
# address and the storage has no portals.
# ---------------------------------------------------------------------------

{
    my ($api) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, port => [
            { port => 'A0', 'port-type' => 'iSCSI', media => 'iSCSI',
              'target-id' => 'iqn.2015-11.com.hpe:storage.msa2070.a', status => 'Up',
              health => 'OK',
              'port-details' => [ { 'object-name' => 'iscsi-port',
                                    'ip-version' => 'IPv4',
                                    'ip-address' => '10.1.1.10' } ] },
            { port => 'B0', 'port-type' => 'iSCSI', media => 'iSCSI',
              'target-id' => 'iqn.2015-11.com.hpe:storage.msa2070.a', status => 'Up',
              'port-details' => { 'ip-address' => 'fd00::10' } },
            { port => 'A1', 'port-type' => 'iSCSI', media => 'iSCSI',
              'target-id' => 'iqn.x', status => 'Up',
              'port-details' => [ { 'ip-address' => '0.0.0.0' } ] },
            { port => 'A2', 'port-type' => 'FC', media => 'FC(P)',
              'target-id' => '207000c0ff000001', status => 'Up' },
        ] }) if $path =~ m{/show/ports};
        return reply(ok_status());
    });

    my $portals = $api->iscsi_portals();
    is_deeply([ map { $_->{portal} } @$portals ], ['10.1.1.10:3260', '[fd00::10]:3260'],
        'addresses are read from port-details, an IPv6 one bracketed, an unset one skipped');
    is($portals->[0]{iqn}, 'iqn.2015-11.com.hpe:storage.msa2070.a', 'with the target IQN');

    my $fc = $api->fc_ports();
    is_deeply([ map { $_->{port} } @$fc ], ['A2'], 'FC ports are told apart by media');
}

# ---------------------------------------------------------------------------
# MSA: snapshots, and the volume they belong to
# ---------------------------------------------------------------------------

{
    my ($api, $ua) = make_api(handler => sub {
        my ($req, $path) = @_;
        return reply({ %{ ok_status() }, snapshots => [
            { name => 'aaaaaaaa-x', 'volume-parent' => 'pve-msa1-100-d0' },
            { name => 'bbbbbbbb-x', 'volume-parent' => 'pve-msa1-101-d0' },
            { name => 'cccccccc-x' },
        ] }) if $path =~ m{/show/snapshots};
        return reply(ok_status());
    });

    my $rows = $api->snapshot_list(volume => 'pve-msa1-100-d0', pool => 'A');
    like($ua->last_request->uri->path,
        qr{/show/snapshots/pool/A/volume/pve-msa1-100-d0$}, 'documented parameter order');
    is_deeply([ map { $_->{name} } @$rows ], ['aaaaaaaa-x', 'cccccccc-x'],
        "a row naming another volume is dropped (rule 38); one that does not say is kept");
    is($api->snapshot_parent($rows->[0]), 'pve-msa1-100-d0', 'snapshot_parent reads volume-parent');
    is($api->snapshot_parent($rows->[1]), undef, '... and is undef when the row does not say');
}

# 'serial-number' is not a WWN, and a WWID made from it names no device.
is($API->volume_wwid({ 'serial-number' => '00c0ff446d150000fb922a6a01000000' }), undef,
    'no WWID is invented from a serial number');
is($API->volume_wwid({ wwn => '600C0FF000446D15FB922A6A01000000' }),
    '3600c0ff000446d15fb922a6a01000000', 'the documented wwn field');

done_testing();

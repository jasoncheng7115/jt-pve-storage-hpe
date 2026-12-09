# HPE Nimble / Alletra 5000-6000 storage plugin for Proxmox VE - naming
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Licensed under the MIT License

package PVE::Storage::Custom::HPE::Nimble::Naming;

use strict;
use warnings;

use Digest::SHA qw(sha256_hex);

use base qw(PVE::Storage::Custom::HPE::Common::Naming);

# What the array accepts (development specification 13.4, from HPE's NimbleOS
# REST API Reference; NOT VERIFIED against an array):
#
#   volume, snapshot   NsVolSnapName: at most 215 characters, alphanumerics,
#                      '-', ':' and '.'; must not START with '-', ':' or '.'.
#                      There is NO underscore.
#   initiator group    NsObjectName: at most 64 alphanumerics, '-', '.' and
#                      ':' allowed after the first character.
#
# ':' is never generated: a multi-tenant group's full_name may use it to
# separate a folder from the name (spec 13.10.3, a guess, so it is avoided).
#
# The names this produces:
#
#     volume            {np}-{sid}-{vmid}-disk{n}
#     cloud-init        {np}-{sid}-{vmid}-cloudinit
#     EFI disk          {np}-{sid}-{vmid}-efidisk{n}
#     TPM state         {np}-{sid}-{vmid}-tpmstate{n}
#     EFI enrollment    {np}-{sid}-{vmid}-efienroll
#     fleecing image    {np}-{sid}-{vmid}-fleece{n}
#     RAM state         {np}-{sid}-{vmid}-state-{E(snapname)}
#     snapshot          {volume}.pve-snap-{E(snapname)}
#     template marker   {volume}.pve-base
#     temporary clone   {volume}-tmpsnap-{token}
#     igroup            pve-{cluster}-{node}, pve-{cluster}-shared
#
# {np} is the name prefix (hpe-name-prefix, '[a-z][a-z0-9]{1,15}', 'pve' by
# default), {sid} the storage id with '-', '_' and '.' all folded to '.'.
#
# WHY THE ENCODING IS ONE-TO-ONE, AND WHY IT DECODES ONE WAY ONLY
#
# Common::Naming replaces what the array refuses with '_' and collapses runs
# of it. Neither works here. '_' is itself what the array refuses, and
# collapsing is not injective: 'a__b' and 'a_b' become one name, so two PVE
# snapshots would share one array snapshot (spec 13.10.3).
#
# E, the encoding of free text (a PVE snapshot name), maps '_' to '.' and
# keeps every other character. PVE snapshot names are pve-configid,
# [A-Za-z][A-Za-z0-9_-]+, and never contain '.', so E is a bijection between
# [A-Za-z][A-Za-z0-9_-]* and [A-Za-z][A-Za-z0-9.-]* — 'before_up' is 'before.up' and only
# 'before.up' comes back as 'before_up'. Text outside that alphabet is
# REFUSED rather than substituted, so no two inputs can ever meet.
#
# The ambiguity the specification found (13.10.3, 2026-12-09): E turns
# 'x_pve-snap-y' into 'x.pve-snap-y', which contains the snapshot infix, and
# a RAM-state volume of that snapshot contains it too. Common decodes with a
# greedy match on the LAST infix, which cuts the volume in the wrong place.
#
# It is solved by structure, not by a rarer infix:
#
#   1. A volume name is parsed field by field. {sid} cannot contain '-', so
#      the first '-' after {np} ends it; {vmid} is canonical digits, so the
#      next '-' ends that; what follows is the kind. Exactly one parse.
#   2. Only a volume of a FIXED kind — disk, cloudinit, efidisk, tpmstate,
#      efienroll, fleece — can have a snapshot, a template marker or a
#      temporary clone. Those are the kinds PVE snapshots; a RAM-state volume
#      is never snapshotted. The encoders refuse anything else.
#   3. A fixed-kind volume name contains no '.pve-snap-' (its only '.' are in
#      {sid}, which has no '-'), so in '{volume}.pve-snap-{E(s)}' the infix
#      is the FIRST occurrence, whatever E(s) contains. The decoder does not
#      search for it: it matches the fixed-kind grammar and then expects the
#      infix immediately.
#   4. A state volume's free text follows '-state-', directly after {vmid},
#      where a snapshot has a fixed kind word. So
#      'pve-s-100-state-a.pve-snap-b' is the state volume of snapshot
#      'a_pve-snap-b' and nothing else: its volume part,
#      'pve-s-100-state-a', is not a fixed kind, so it is not a snapshot.
#
# Every generated name is therefore exactly one of: a volume, a snapshot, a
# template marker, a temporary clone — and decodes back to the input that
# made it. t/21-nimble-naming.t proves both with adversarial and random names.
#
# What still maps two inputs onto one name is the storage id: 'ms-a', 'ms_a'
# and 'ms.a' are all 'ms.a'. BlockBase::_check_prefix_collision refuses the
# second such storage at 'pvesm add', as it does for the MSA. Folding to '.'
# rather than keeping '-' is what keeps 'ms' and 'ms-a' apart: their
# prefixes are 'pve-ms-' and 'pve-ms.a-', and neither starts with the other.
#
# Names are case-sensitive here. Whether the ARRAY treats 'Snap' and 'snap'
# as one name is not documented (spec 13.9, question 18); if it does, the
# second create is refused as a duplicate, never applied to the first.

use constant {
    MAX_NAME      => 215,
    MAX_HOST_NAME => 64,
    MAX_STOREID   => 64,

    # BlockBase builds the host-listing prefix as
    #     'pve-' . $naming->sanitize($cluster, 20) . '-'
    # so the cluster part of an igroup name is cut at the same 20, or the
    # listing would not find the igroups this module names.
    MAX_CLUSTER   => 20,
};

sub max_volume_name_length   { MAX_NAME }
sub max_snapshot_name_length { MAX_NAME }
sub max_host_name_length     { MAX_HOST_NAME }

# 64, not MSA's 6: there is room, and every storage id PVE users actually
# choose fits whole, so truncation never makes two of them collide.
sub max_storeid_length { MAX_STOREID }

# Anything outside this becomes '.'. Not '_', which the array refuses.
sub name_charclass_re { qr/[^A-Za-z0-9.-]/ }

sub _valid_vmid {
    return PVE::Storage::Custom::HPE::Common::Naming::_valid_vmid($_[0]);
}

# A storage id, an operator's cluster or node name: made acceptable to the
# array. Not used for snapshot names, which are encoded exactly (E) or
# refused. No collapsing of runs: see the top of this file.
sub sanitize {
    my ($class, $str, $max_len) = @_;

    return '' unless defined $str && length($str);

    my $re  = $class->name_charclass_re;
    my $out = $str;
    $out =~ s/$re/./g;
    # The array refuses a name that starts with anything but an alphanumeric.
    $out =~ s/^[^A-Za-z0-9]+//;
    $out = substr($out, 0, $max_len) if $max_len && length($out) > $max_len;
    $out =~ s/[.-]+\z//;

    return length($out) ? $out : 'pve';
}

sub storeid_to_prefix {
    my ($class, $storeid) = @_;

    die "storeid is required\n" unless defined $storeid;

    my $prefix = $class->sanitize($storeid, $class->max_storeid_length);
    # '-' is the field separator, so it cannot appear inside the field.
    $prefix =~ s/-/./g;

    return $prefix;
}

# ---------------------------------------------------------------------------
# Patterns
# ---------------------------------------------------------------------------

my $SID  = qr/[A-Za-z0-9.]+/;
# A vmid and a disk number in their canonical spelling only: '0100' would
# otherwise fold onto 100 and a hand-made volume would pass the ownership
# gate as a second copy of a real disk (MSA t/13-hostile.t, 0.4.0).
my $VMID = qr/[1-9]\d{0,8}/;
my $NUM  = qr/0|[1-9]\d{0,8}/;
# E(snapname): what free text looks like once encoded. It starts with a
# letter because a PVE snapshot name does (pve-configid); without that,
# '{volume}.pve-snap-.' would decode as a snapshot called '_', which no PVE
# could have made, and pass the ownership gate.
my $ENC  = qr/[A-Za-z][A-Za-z0-9.-]*/;

# The kinds that can have snapshots, a template marker and temporary clones.
my $FIXED_KIND = qr/(?:disk(?:$NUM)|cloudinit|efidisk(?:$NUM)|tpmstate(?:$NUM)|efienroll|fleece(?:$NUM))/;

use constant SNAPSHOT_INFIX => '.pve-snap-';
use constant BASE_SUFFIX    => '.pve-base';
use constant TEMP_INFIX     => '-tmpsnap-';

# Built per call: the leading component is configurable (Common::Naming).
sub _re {
    my ($class, $body) = @_;
    my $p = quotemeta($class->name_prefix);
    return qr/\A$p-($SID)-$body/;
}

sub _RE_DISK      { $_[0]->_re(qr/($VMID)-disk($NUM)\z/) }
sub _RE_CLOUDINIT { $_[0]->_re(qr/($VMID)-cloudinit\z/) }
sub _RE_EFIDISK   { $_[0]->_re(qr/($VMID)-efidisk($NUM)\z/) }
sub _RE_TPMSTATE  { $_[0]->_re(qr/($VMID)-tpmstate($NUM)\z/) }
sub _RE_EFIENROLL { $_[0]->_re(qr/($VMID)-efienroll\z/) }
sub _RE_FLEECE    { $_[0]->_re(qr/($VMID)-fleece($NUM)\z/) }
sub _RE_STATE     { $_[0]->_re(qr/($VMID)-state-($ENC)\z/) }
# The VM configuration backup is not offered (BlockBase's
# supports_config_backup is 0, lesson 82), so nothing has this shape. It is
# still recognised, so that a name of that shape is never taken for a disk.
sub _RE_VMCONF    { $_[0]->_re(qr/($VMID)-vmconf-($ENC)\z/) }

# A whole fixed-kind volume name, captured, with nothing after it allowed by
# the caller's own anchor.
sub _fixed_volume_re {
    my ($class) = @_;
    my $p = quotemeta($class->name_prefix);
    return qr/$p-$SID-$VMID-$FIXED_KIND/;
}

# ---------------------------------------------------------------------------
# Free text: E and its inverse
# ---------------------------------------------------------------------------

# E. Dies on anything PVE would not have produced, rather than substituting:
# a substitution is how two names meet.
sub encode_text {
    my ($class, $text, $what) = @_;

    $what //= 'snapshot name';
    die "$what is required\n" unless defined $text && !ref($text) && length $text;

    die "The $what '$text' cannot be stored on this array: it must start with"
      . " a letter and contain only letters, digits, '-' and '_', which is what"
      . " Proxmox VE itself allows; anything else could not be encoded without"
      . " two names becoming one.\n"
        unless $text =~ /\A[A-Za-z][A-Za-z0-9_-]*\z/;

    (my $out = $text) =~ tr/_/./;

    return $out;
}

sub decode_text {
    my ($class, $enc) = @_;

    return undef unless defined $enc && !ref($enc) && $enc =~ /\A$ENC\z/;

    (my $out = $enc) =~ tr/./_/;

    return $out;
}

# ---------------------------------------------------------------------------
# Encoding
# ---------------------------------------------------------------------------

sub _check_ids {
    my ($vmid, $diskid) = @_;

    die "vmid is required\n" unless defined $vmid;
    die "vmid '$vmid' is not a Proxmox VE vmid\n"
        unless !ref($vmid) && $vmid =~ /\A$VMID\z/;

    if (@_ > 1) {
        die "diskid is required\n" unless defined $diskid;
        die "disk number '$diskid' is not in its canonical form\n"
            unless !ref($diskid) && $diskid =~ /\A(?:$NUM)\z/;
    }

    return 1;
}

# A name that does not fit is refused, never shortened: a shortened name is
# the premise lesson 9 lost a snapshot's RAM state to. With 215 characters
# nothing PVE generates comes near it, so this is a bug guard.
sub _fit_name {
    my ($class, $name) = @_;

    my $max = $class->max_volume_name_length;
    return $name if length($name) <= $max;

    die "Generated name '$name' is " . length($name) . " characters, but an"
      . " HPE Nimble / Alletra name holds at most $max. Use a shorter storage"
      . " id.\n";
}

sub encode_volume_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    die "storeid is required\n" unless defined $storeid;
    _check_ids($vmid, $diskid);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-disk${diskid}");
}

sub encode_cloudinit_name {
    my ($class, $storeid, $vmid) = @_;
    _check_ids($vmid);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-cloudinit");
}

sub encode_efidisk_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    _check_ids($vmid, $diskid);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-efidisk${diskid}");
}

sub encode_tpmstate_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    _check_ids($vmid, $diskid);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-tpmstate${diskid}");
}

sub encode_efi_enroll_name {
    my ($class, $storeid, $vmid) = @_;
    _check_ids($vmid);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-efienroll");
}

sub encode_fleece_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    _check_ids($vmid, $diskid);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-fleece${diskid}");
}

# A RAM-state volume, 'vm-{vmid}-state-{snapname}' in PVE. Exact, never
# shortened or digested: BlockBase reclaims one it finds already on the array
# as a failed attempt's leftover, and that is only safe while two snapshot
# names can never produce one state name (lesson 9).
sub encode_state_name {
    my ($class, $storeid, $vmid, $snapname) = @_;
    _check_ids($vmid);
    my $enc = $class->encode_text($snapname);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-state-$enc");
}

# Always exact on this family (see encode_state_name). Kept for the plugin's
# _may_reclaim_dictated, which asks it on the MSA.
sub state_name_is_exact {
    my ($class, $storeid, $vmid, $snapname) = @_;
    return eval { $class->encode_state_name($storeid, $vmid, $snapname); 1 } ? 1 : 0;
}

sub encode_config_volume_name {
    my ($class, $storeid, $vmid, $snapname) = @_;
    _check_ids($vmid);
    my $enc = $class->encode_text($snapname);
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-vmconf-$enc");
}

# The volume part of a snapshot, a marker or a temporary clone has to be a
# volume of a fixed kind (rule 2 at the top of this file).
sub _require_fixed_volume {
    my ($class, $volume, $what) = @_;

    die "volume is required\n" unless defined $volume && !ref($volume) && length $volume;

    my $re = $class->_fixed_volume_re;
    die "'$volume' is not a disk volume this plugin names, so it cannot have"
      . " $what on this family\n" unless $volume =~ /\A$re\z/;

    return 1;
}

sub encode_snapshot_name {
    my ($class, $volume, $snapname) = @_;

    $class->_require_fixed_volume($volume, 'a snapshot');
    my $enc = $class->encode_text($snapname);

    return $class->_fit_name($volume . SNAPSHOT_INFIX . $enc);
}

sub encode_base_snapshot_name {
    my ($class, $volume) = @_;

    $class->_require_fixed_volume($volume, 'a template marker');

    return $class->_fit_name($volume . BASE_SUFFIX);
}

sub temp_clone_infix { TEMP_INFIX }

# BlockBase hands a token of [0-9a-z] (_short_token). Anything else is
# refused rather than substituted, for the same reason as E.
sub encode_temp_clone_name {
    my ($class, $volume, $token) = @_;

    $class->_require_fixed_volume($volume, 'a temporary clone');
    $token = 'x' unless defined $token && length $token;
    die "temporary clone token '$token' is not alphanumeric\n"
        unless !ref($token) && $token =~ /\A[A-Za-z0-9]+\z/;

    return $class->_fit_name($volume . TEMP_INFIX . $token);
}

# pve-{cluster}-{node}, or pve-{cluster}-shared.
#
# The node part is kept exact while it fits. One that does not — or one that
# IS the word 'shared', which would otherwise be the shared igroup's name — is
# replaced by a digest that fills the budget exactly. No exact name is that
# long, so the two forms cannot meet (the same construction as the MSA's
# RAM-state names).
sub encode_host_name {
    my ($class, $cluster, $node) = @_;

    $cluster = 'pve' unless defined $cluster && length($cluster);
    my $c = $class->sanitize($cluster, MAX_CLUSTER);

    my $prefix = "pve-${c}-";
    return "${prefix}shared" unless defined $node && length($node);

    my $budget = $class->max_host_name_length - length($prefix);
    my $n = $class->sanitize($node, 0);

    if (length($n) >= $budget || lc($n) eq 'shared') {
        $n = 'h' . substr(sha256_hex("node\0$node"), 0, $budget - 1);
    }

    return $prefix . $n;
}

# ---------------------------------------------------------------------------
# Decoding
# ---------------------------------------------------------------------------

sub decode_volume_name {
    my ($class, $name) = @_;

    return undef unless defined $name && !ref($name);

    if ($name =~ $class->_RE_DISK) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => int($3), type => 'disk' };
    }
    if ($name =~ $class->_RE_CLOUDINIT) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, type => 'cloudinit' };
    }
    if ($name =~ $class->_RE_EFIDISK) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => int($3), type => 'efidisk' };
    }
    if ($name =~ $class->_RE_TPMSTATE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => int($3), type => 'tpmstate' };
    }
    if ($name =~ $class->_RE_EFIENROLL) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, type => 'efienroll' };
    }
    if ($name =~ $class->_RE_FLEECE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => int($3), type => 'fleece' };
    }
    if ($name =~ $class->_RE_STATE) {
        my ($sid, $digits, $enc) = ($1, $2, $3);
        my $vmid = _valid_vmid($digits) or return undef;
        # The snapshot name PVE gave, not the array's spelling of it: it is
        # what array_to_pve_volname hands back as 'vm-N-state-<snap>'.
        my $snap = $class->decode_text($enc) // return undef;
        return { storage => $sid, vmid => $vmid, snapname => $snap, type => 'state' };
    }
    if ($name =~ $class->_RE_VMCONF) {
        my ($sid, $digits, $enc) = ($1, $2, $3);
        my $vmid = _valid_vmid($digits) or return undef;
        my $snap = $class->decode_text($enc) // return undef;
        return { storage => $sid, vmid => $vmid, snapname => $snap, type => 'vmconf' };
    }

    return undef;
}

# '{volume}.pve-snap-{E(s)}' -> { volume, snapname => s, is_base => 0 }
# '{volume}.pve-base'        -> { volume, snapname => undef, is_base => 1 }
#
# The name carries its volume, unlike the MSA's, so there is no
# snapshot_belongs_to here; the plugin still checks the array's vol_id
# (spec 13.10.3), which proves the pair independently of the name.
sub decode_snapshot_name {
    my ($class, $name) = @_;

    return undef unless defined $name && !ref($name);

    my $vol = $class->_fixed_volume_re;
    my $infix = quotemeta(SNAPSHOT_INFIX);
    my $base  = quotemeta(BASE_SUFFIX);

    if ($name =~ /\A($vol)$infix($ENC)\z/) {
        my ($volume, $enc) = ($1, $2);
        my $snap = $class->decode_text($enc) // return undef;
        return { volume => $volume, snapname => $snap, is_base => 0 };
    }
    if ($name =~ /\A($vol)$base\z/) {
        return { volume => $1, snapname => undef, is_base => 1 };
    }

    return undef;
}

sub is_temp_clone_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && !ref($name) && length $name;

    my $vol   = $class->_fixed_volume_re;
    my $infix = quotemeta(TEMP_INFIX);

    return $name =~ /\A$vol$infix[A-Za-z0-9]+\z/ ? 1 : 0;
}

# The name-only ownership gate (CLAUDE.md rule 17). Every shape is matched
# whole; a prefix alone proves only the storage.
sub is_pve_managed_volume {
    my ($class, $name, $storeid) = @_;

    return 0 unless defined $name && !ref($name) && length $name;

    if (defined $storeid) {
        return 0 unless index($name, $class->volume_prefix($storeid)) == 0;
    }

    return 1 if defined $class->decode_volume_name($name);
    return 1 if defined $class->decode_snapshot_name($name);
    return 1 if $class->is_temp_clone_name($name);

    return 0;
}

sub is_config_volume {
    my ($class, $name) = @_;
    return 0 unless defined $name && !ref($name);
    return $name =~ $class->_RE_VMCONF ? 1 : 0;
}

sub is_state_volume {
    my ($class, $name) = @_;
    return 0 unless defined $name && !ref($name);
    return $name =~ $class->_RE_STATE ? 1 : 0;
}

# The ARRAY's rules, so a name an operator gave an object is judged by what
# the array would accept. What this module generates is narrower (no ':').
sub is_valid_volume_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && !ref($name) && length($name);
    return 0 if length($name) > $class->max_volume_name_length;
    return $name =~ /\A[A-Za-z0-9][A-Za-z0-9:.-]*\z/ ? 1 : 0;
}

sub is_valid_snapshot_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && !ref($name) && length($name);
    return 0 if length($name) > $class->max_snapshot_name_length;
    return $name =~ /\A[A-Za-z0-9][A-Za-z0-9:.-]*\z/ ? 1 : 0;
}

sub is_valid_host_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && !ref($name) && length($name);
    return 0 if length($name) > $class->max_host_name_length;
    return $name =~ /\A[A-Za-z0-9][A-Za-z0-9:.-]*\z/ ? 1 : 0;
}

1;

__END__

=head1 NAME

PVE::Storage::Custom::HPE::Nimble::Naming - array object names for HPE
Nimble Storage and HPE Alletra 5000/6000

=head1 DESCRIPTION

The array allows 215 characters but no underscore. A PVE snapshot name is
encoded exactly, C<_> to C<.>, and decoded back; text outside PVE's own
alphabet is refused, never substituted. Only a disk-like volume can have a
snapshot, a template marker or a temporary clone, which is what makes every
name decode one way only. See the comment at the top of the source.

=head1 STATUS

The name rules come from HPE's NimbleOS REST API Reference; none has been
checked against an array. See the development specification, chapter 13.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut

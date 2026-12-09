# HPE MSA storage plugin for Proxmox VE - MSA naming
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Ported from jt-pve-storage-dellemc's PowerVault::Naming; the snapshot scheme
# is new (see below).
# Licensed under the MIT License

package PVE::Storage::Custom::HPE::MSA::Naming;

use strict;
use warnings;

use Digest::SHA qw(sha256 sha1_hex);

use base qw(PVE::Storage::Custom::HPE::Common::Naming);

# MSA names are tightly constrained, and the constraints are documented rather
# than guessed (HPE MSA 2070/2072 CLI Reference Guide, ED4):
#
#   volume    "a maximum of 32 1-byte characters [...] printable UTF-8
#             characters except " , < \ or the character pair ${"
#                                                   -- create volume
#   snapshot  "a maximum of 24 1-byte characters [...] except " ' , : < > \
#             or the character pair ${"             -- create snapshots
#   host      32 1-byte characters, except " , . < \ and ${  -- create host
#
# The MSA 2060 guide (ED5) gives 32 bytes and fewer excluded characters for a
# snapshot. One storage type covers both generations, so the stricter rule is
# the one used, and everything here generates only [A-Za-z0-9_-].
#
# Snapshot and volume names share one namespace, unique across the system.
#
# 24 bytes changes the design in two places:
#
# 1. EVERY VOLUME NAME THIS PLUGIN GENERATES FITS IN 24, not 32. A clone on
#    this family is a snapshot given a volume-shaped name (an MSA snapshot is
#    writable and mappable), and it is created with `create snapshots`, so it
#    is held to the snapshot limit. A disk that could exist as a volume but not
#    as a clone would make "clone this VM" fail only for some VMs.
#
# 2. A PVE SNAPSHOT'S NAME CANNOT CONTAIN ITS VOLUME'S NAME. dellemc's ME
#    scheme, '{volume}-s-{snapname}', needs up to 24 bytes for the volume
#    alone. So the volume is represented by a key instead:
#
#        {tag}{key}-{snapname}        a PVE snapshot
#        {tag}{key}_b                 the template marker
#
#    {tag} is 2 base32 characters derived from the storage's volume prefix
#    (the configured name prefix plus the storeid), {key} is 6 derived from
#    the volume's full name. A key is ONE-WAY: the name no longer says which
#    volume it belongs to. The array does — 'show snapshots' reports
#    'volume-parent', "the name of the volume of which the snapshot was taken"
#    (snapshots basetype) — and snapshot_belongs_to() proves the pair by
#    recomputing the name from it. That recomputation, not the tag, is what
#    authorises acting on a snapshot; the tag is what lets the name-only
#    ownership gate refuse another storage's snapshots without asking the
#    array.
#
#    30 bits of key: two volumes on one storage sharing a key AND a snapshot
#    name collide, and the second 'create snapshots' is refused because the
#    name is taken. A refusal, never a snapshot of the wrong volume.
#
# Temporary snapshot-access clones keep dellemc's shape, {volume}-t{token}:
# the token shrinks to fit, and BlockBase identifies them by the volume prefix.
#
# The names this produces:
#
#     volume            pve-{prefix}-{vmid}-d{n}
#     cloud-init        pve-{prefix}-{vmid}-ci
#     EFI disk          pve-{prefix}-{vmid}-e{n}
#     TPM state         pve-{prefix}-{vmid}-t{n}
#     EFI enrollment    pve-{prefix}-{vmid}-ee
#     fleecing image    pve-{prefix}-{vmid}-f{n}
#     RAM state         pve-{prefix}-{vmid}-st-{snapname}, or -st-{hash}
#                       when the snapshot name does not fit (see below)
#     snapshot          {tag}{key}-{snapname}
#     template marker   {tag}{key}_b
#     temporary clone   {volume}-t{token}

use constant {
    MAX_NAME      => 24,
    MAX_HOST_NAME => 32,
    TAG_LEN       => 2,
    KEY_LEN       => 6,
    SNAP_SEP      => '-',
    BASE_SUFFIX   => '_b',
};

sub max_volume_name_length   { MAX_NAME }
sub max_snapshot_name_length { MAX_NAME }
sub max_host_name_length     { MAX_HOST_NAME }

# 'pve-' + storeid + '-' + the largest vmid PVE allows (nine digits) + '-d99'
# has to fit in 24. BlockBase's name-prefix check probes exactly that case.
sub max_storeid_length { 6 }

sub name_charclass_re { qr/[^A-Za-z0-9_-]/ }

my $PFX = qr/[A-Za-z0-9_]+/;

sub _valid_vmid {
    return PVE::Storage::Custom::HPE::Common::Naming::_valid_vmid($_[0]);
}

# Built per call, not compiled once: the leading component is configurable and
# a constant here would decode nothing for a storage that sets it.
sub _re {
    my ($class, $body) = @_;
    my $p = quotemeta($class->name_prefix);
    return qr/^$p-($PFX)-$body/;
}

# Numbers in their canonical spelling only: no leading zero. The encoder
# never writes one, and int() would fold 'pve-msa1-0100-d0' and
# 'pve-msa1-100-d00' onto vm-100-disk-0 — a hand-made volume would pass the
# ownership gate as a second copy of a real disk, and freeing it would free
# the real one (t/13-hostile.t, 0.4.0).
sub _RE_DISK      { $_[0]->_re(qr/([1-9]\d*)-d(0|[1-9]\d*)\z/) }
sub _RE_CLOUDINIT { $_[0]->_re(qr/([1-9]\d*)-ci\z/) }
sub _RE_EFIDISK   { $_[0]->_re(qr/([1-9]\d*)-e(0|[1-9]\d*)\z/) }
sub _RE_TPMSTATE  { $_[0]->_re(qr/([1-9]\d*)-t(0|[1-9]\d*)\z/) }
sub _RE_STATE     { $_[0]->_re(qr/([1-9]\d*)-st-(.+)\z/) }
sub _RE_EFIENROLL { $_[0]->_re(qr/([1-9]\d*)-ee\z/) }
sub _RE_FLEECE    { $_[0]->_re(qr/([1-9]\d*)-f(0|[1-9]\d*)\z/) }

# The VM configuration backup is not offered on this family (lesson 82: no
# inert options), so nothing ever has this shape. It is still recognised, so
# that a name of that shape is never mistaken for a disk.
sub _RE_VMCONF    { $_[0]->_re(qr/([1-9]\d*)-vc-(.+)\z/) }

# base32, lower case: [a-z2-7]. No character a volume name begins with
# ('pve-...') is excluded, but the shape below ('-' or '_' at a fixed offset
# of 8) is what separates the two.
my $B32 = 'abcdefghijklmnopqrstuvwxyz234567';

sub _b32 {
    my ($bytes, $len) = @_;

    my $bits = unpack('B*', $bytes);
    my $out  = '';
    for (my $i = 0; length($out) < $len; $i += 5) {
        $out .= substr($B32, oct('0b' . substr($bits, $i, 5)), 1);
    }

    return $out;
}

my $RE_SNAP = qr/\A([a-z2-7]{2})([a-z2-7]{6})(?:-([A-Za-z0-9][A-Za-z0-9_-]*)|(_b))\z/;

# The storage's tag, from the prefix its volume names start with.
sub storage_tag {
    my ($class, $storeid) = @_;
    return $class->_tag_of_prefix($class->volume_prefix($storeid));
}

sub _tag_of_prefix {
    my ($class, $prefix) = @_;
    return _b32(sha256("storage\0$prefix"), TAG_LEN);
}

# The {tag}{key} that stands in for a volume in its snapshots' names.
#
# Only a volume this plugin named has one. The tag is taken from the prefix
# the name actually starts with, so the key does not depend on which storage
# context happens to be current.
sub snapshot_stem {
    my ($class, $volume) = @_;

    die "volume is required\n" unless defined $volume && length $volume;

    my $decoded = $class->decode_volume_name($volume);
    die "'$volume' is not a volume name this plugin generates, so it has no"
      . " snapshot names\n" unless $decoded;

    my $prefix = $class->name_prefix . '-' . $decoded->{storage} . '-';

    return $class->_tag_of_prefix($prefix)
         . _b32(sha256("volume\0$volume"), KEY_LEN);
}

# ---------------------------------------------------------------------------
# Encoding
# ---------------------------------------------------------------------------

sub encode_volume_name {
    my ($class, $storeid, $vmid, $diskid) = @_;

    die "storeid is required\n" unless defined $storeid;
    die "vmid is required\n"    unless defined $vmid;
    die "diskid is required\n"  unless defined $diskid;

    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-d${diskid}");
}

sub encode_cloudinit_name {
    my ($class, $storeid, $vmid) = @_;
    die "vmid is required\n" unless defined $vmid;
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-ci");
}

sub encode_efidisk_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    die "vmid is required\n"   unless defined $vmid;
    die "diskid is required\n" unless defined $diskid;
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-e${diskid}");
}

sub encode_tpmstate_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    die "vmid is required\n"   unless defined $vmid;
    die "diskid is required\n" unless defined $diskid;
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-t${diskid}");
}

# A RAM-state volume's name is dictated by PVE: vm-{vmid}-state-{snapname}.
# BlockBase reclaims one it finds already on the array as the leftover of a
# failed attempt, on the reasoning that the name "cannot belong to anything
# else". With 24 bytes that is only true if two snapshot names can never
# encode alike, and Common's _fit_suffix truncates: 'before-upgrade' and
# 'before-update' both became '-st-before', so taking the second deleted the
# first snapshot's RAM state and a rollback to it would have resumed the
# guest from the other snapshot's memory.
#
# So the two forms are disjoint BY LENGTH. A snapshot name that fits
# unaltered and is SHORTER than the budget is used as it is. Any other is
# replaced by a hex digest that fills the budget exactly. No unaltered name
# can therefore equal a digest form, and state_name_is_exact tells a caller
# which one a name is — only an exact one can be proved to be this
# snapshot's own leftover.
sub _state_budget {
    my ($class, $storeid, $vmid) = @_;
    my $prefix = $class->volume_prefix($storeid) . "${vmid}-st-";
    my $budget = $class->max_volume_name_length - length($prefix);
    die "name prefix '$prefix' leaves no room for a RAM-state name\n" if $budget < 1;
    return ($prefix, $budget);
}

sub state_name_is_exact {
    my ($class, $storeid, $vmid, $snapname) = @_;

    return 0 unless defined $snapname && length $snapname;
    my (undef, $budget) = $class->_state_budget($storeid, $vmid);
    return 0 unless length($snapname) < $budget;
    # sanitize with no length limit: only a name it leaves untouched is exact.
    return $class->sanitize($snapname, 0) eq $snapname ? 1 : 0;
}

sub encode_state_name {
    my ($class, $storeid, $vmid, $snapname) = @_;

    die "vmid is required\n"     unless defined $vmid;
    die "snapname is required\n" unless defined $snapname;

    my ($prefix, $budget) = $class->_state_budget($storeid, $vmid);
    return $prefix . $snapname
        if $class->state_name_is_exact($storeid, $vmid, $snapname);

    # 40 hex digits; a budget is never longer than the 24-byte name.
    return $prefix . substr(sha1_hex($snapname), 0, $budget);
}

sub encode_config_volume_name {
    my ($class, $storeid, $vmid, $snapname) = @_;

    die "vmid is required\n"     unless defined $vmid;
    die "snapname is required\n" unless defined $snapname;

    my $prefix = $class->volume_prefix($storeid) . "${vmid}-vc-";
    return $prefix . $class->_fit_suffix($prefix, $snapname);
}

# The two names PVE constructs itself and hands to alloc_image, besides
# cloudinit and state (see Common::Naming). Common spells their kinds out in
# full, which does not fit here, so this family abbreviates them like the rest.
# Not overriding these would generate 'pve-...-efienroll', a name the decoder
# below would not recognise: a volume this plugin could create but never list,
# free or delete.
sub encode_efi_enroll_name {
    my ($class, $storeid, $vmid) = @_;
    die "vmid is required\n" unless defined $vmid;
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-ee");
}

sub encode_fleece_name {
    my ($class, $storeid, $vmid, $diskid) = @_;
    die "vmid is required\n"   unless defined $vmid;
    die "diskid is required\n" unless defined $diskid;
    return $class->_fit_name($class->volume_prefix($storeid) . "${vmid}-f${diskid}");
}

# A generated name that does not fit is a bug, not something to paper over: a
# silently truncated volume name can collide with another VM's.
sub _fit_name {
    my ($class, $name) = @_;

    my $max = $class->max_volume_name_length;

    return $name if length($name) <= $max;

    die "Generated name '$name' is " . length($name) . " bytes, but this"
      . " plugin keeps every volume name within $max, the length of a"
      . " snapshot name on an MSA 2070 (a clone is created as a snapshot)."
      . " Use a shorter storage id or name prefix.\n";
}

sub encode_snapshot_name {
    my ($class, $volume, $snapname) = @_;

    die "volume is required\n"   unless defined $volume;
    die "snapname is required\n" unless defined $snapname;

    my $prefix = $class->snapshot_stem($volume) . SNAP_SEP;
    my $budget = $class->max_snapshot_name_length - length($prefix);

    my $snap = $class->sanitize($snapname, $budget);
    $snap = substr($snap, 0, $budget);
    $snap =~ s/[-_]+$//;
    $snap = 's' unless length $snap;

    $class->_assert_snapname_survives($snapname, $snap, $budget);

    return $prefix . $snap;
}

# Two characters: on a 24-byte name the infix is most of the budget.
sub temp_clone_infix { '-t' }

sub encode_base_snapshot_name {
    my ($class, $volume) = @_;

    die "volume is required\n" unless defined $volume;

    return $class->snapshot_stem($volume) . BASE_SUFFIX;
}

# ---------------------------------------------------------------------------
# Decoding
# ---------------------------------------------------------------------------

sub decode_volume_name {
    my ($class, $name) = @_;

    return undef unless defined $name;
    return undef if $name =~ $RE_SNAP;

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
    if ($name =~ $class->_RE_STATE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, snapname => $3, type => 'state' };
    }
    if ($name =~ $class->_RE_EFIENROLL) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, type => 'efienroll' };
    }
    if ($name =~ $class->_RE_FLEECE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => int($3), type => 'fleece' };
    }
    if ($name =~ $class->_RE_VMCONF) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, snapname => $3, type => 'vmconf' };
    }

    return undef;
}

# What the NAME alone says. 'volume' is always undef: a snapshot name on this
# family does not carry its volume's name (see the top of this file), and a
# caller that compares it against a volume therefore matches nothing until it
# has asked the array — which is the safe direction to be wrong in. Use
# snapshot_belongs_to() with the 'volume-parent' the array reported.
sub decode_snapshot_name {
    my ($class, $name) = @_;

    return undef unless defined $name && $name =~ $RE_SNAP;

    return {
        volume   => undef,
        tag      => $1,
        stem     => "$1$2",
        snapname => $3,
        is_base  => defined($4) ? 1 : 0,
    };
}

# Is $name a snapshot this plugin made of $volume?
#
# Recomputes the name from the volume and compares, so it answers yes only
# for the exact pair — not for another volume whose key happens to match, and
# not for a name of the right shape that an operator typed by hand. $volume
# must be what the ARRAY says the snapshot was taken of ('volume-parent'),
# never something derived from the snapshot's own name.
sub snapshot_belongs_to {
    my ($class, $name, $volume) = @_;

    return 0 unless defined $name && defined $volume && length $volume;

    my $decoded = $class->decode_snapshot_name($name) or return 0;

    my $expected = eval {
        $decoded->{is_base}
            ? $class->encode_base_snapshot_name($volume)
            : $class->encode_snapshot_name($volume, $decoded->{snapname});
    };

    return (defined $expected && $expected eq $name) ? 1 : 0;
}

# The name-only ownership gate (CLAUDE.md rule 17).
#
# A snapshot name proves only its storage, through the tag: 10 bits, enough to
# refuse a neighbouring storage's snapshots without asking the array, not
# enough to authorise a delete on its own. Every family path that deletes a
# snapshot also proves the volume with snapshot_belongs_to().
sub is_pve_managed_volume {
    my ($class, $name, $storeid) = @_;

    return 0 unless defined $name;

    if (my $snap = $class->decode_snapshot_name($name)) {
        return 1 unless defined $storeid;
        return $snap->{tag} eq $class->storage_tag($storeid) ? 1 : 0;
    }

    if (defined $storeid) {
        return 0 unless index($name, $class->volume_prefix($storeid)) == 0;
    }

    # A volume first. Common's gate looks for the temporary-clone infix
    # before anything else, and on this family the infix is '-t' — which is
    # also how a TPM state disk is spelt. 'pve-msa1-100-t0' would be split at
    # '-t' into an owner that decodes as nothing, and the TPM disk refused.
    return 1 if defined $class->decode_volume_name($name);

    # A temporary snapshot-access clone, '{volume}-t{token}': the LAST '-t',
    # because the volume in front may itself be a TPM disk.
    my $infix = quotemeta($class->temp_clone_infix);
    if ($name =~ /\A(.+)$infix[A-Za-z0-9]+\z/) {
        return defined($class->decode_volume_name($1)) ? 1 : 0;
    }

    return 0;
}

sub is_config_volume {
    my ($class, $name) = @_;
    return 0 unless defined $name;
    return $name =~ $class->_RE_VMCONF ? 1 : 0;
}

sub is_state_volume {
    my ($class, $name) = @_;
    return 0 unless defined $name;
    return $name =~ $class->_RE_STATE ? 1 : 0;
}

sub is_valid_volume_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && length($name);
    return 0 if length($name) > $class->max_volume_name_length;
    return 0 unless $name =~ /^[A-Za-z0-9][A-Za-z0-9_-]*\z/;

    return 1;
}

sub is_valid_snapshot_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && length($name);
    return 0 if length($name) > $class->max_snapshot_name_length;
    return 0 unless $name =~ /^[A-Za-z0-9][A-Za-z0-9_-]*\z/;

    return 1;
}

1;

__END__

=head1 NAME

PVE::Storage::Custom::HPE::MSA::Naming - array object names for HPE MSA

=head1 DESCRIPTION

Every name fits in 24 bytes, the MSA 2070 limit for a snapshot name. A PVE
snapshot is named after a key of its volume rather than the volume itself;
the array's C<volume-parent> field says which volume it belongs to, and
C<snapshot_belongs_to> checks the pair. See the comment at the top of the
source for why.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut

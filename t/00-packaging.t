#!/usr/bin/perl
#
# Packaging must never reach jt-pve-storage-dellemc's files (ADR-002).
#
# This project was ported from jt-pve-storage-dellemc, and that package is
# very likely installed on the same node. Three places, copied verbatim,
# would damage it: `make uninstall` removed .../Custom/DellEMC/ and
# Dell*Plugin.pm, and postrm purged /var/lib/pve-storage-dellemc. Each is one
# missed line in a global search-and-replace, and nothing else would notice
# until someone's Dell storage disappeared.
#
# Every check also asserts it found what it scans. A guard that reads zero
# lines passes, and a renamed target or file would make it read zero.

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

my $ROOT = '.';

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', "$ROOT/$path") or die "cannot read $path: $!\n";
    local $/;
    my $s = <$fh>;
    close $fh;
    return $s;
}

# Lines that execute, not prose about them: comments name the Dell paths on
# purpose, to say why they are absent.
sub code_lines {
    my ($text) = @_;
    return grep { !/^\s*(?:#|\@#)/ && /\S/ } split /\n/, $text;
}

# Anything that names the other package's files, state or plugin classes.
my $FOREIGN = qr{DellEMC|dellemc|Dell[A-Za-z]*Plugin|pve-storage-dell|PVE_DELLEMC}i;

sub foreign_hits { return grep { $_ =~ $FOREIGN } @_ }

sub make_recipe {
    my ($makefile, $target) = @_;
    my ($body) = $makefile =~ /^\Q$target\E:[^\n]*\n((?:\t[^\n]*\n)+)/m;
    return defined $body ? split(/\n/, $body) : ();
}

# --- the checker itself must be able to fail --------------------------------
{
    my @seeded = foreign_hits(code_lines(
        "\trm -rf \$(PERL5DIR)/PVE/Storage/Custom/Dell" . "EMC/\n"
        . "STATE_DIR=\"/var/lib/pve-storage-dellemc\"\n"
        . "# a comment naming DellEMC is fine\n"));
    is(scalar @seeded, 2,
        'the foreign-path check catches a seeded Dell path and ignores comments');
}

# --- Makefile uninstall ----------------------------------------------------
{
    my $mk = slurp('Makefile');
    my @recipe = make_recipe($mk, 'uninstall');
    my @rm = grep { /\brm\b/ } code_lines(join("\n", @recipe));
    cmp_ok(scalar @rm, '>', 0, 'make uninstall has rm lines to check');
    is_deeply([ foreign_hits(@rm) ], [], 'make uninstall names no Dell path');
    for my $line (@rm) {
        next if $line =~ /\$\(BINDIR\)/;
        like($line, qr{\$\(PERL5DIR\)/PVE/Storage/Custom/HPE(?:MSAPlugin\.pm|NimblePlugin\.pm|/)\s*$},
            "uninstall removes only HPE paths: $line");
    }

    like($mk, qr/^export PVE_HPE_STATE_DIR\b/m, 'tests use PVE_HPE_STATE_DIR');
    like($mk, qr/^export PVE_HPE_RUN_DIR\b/m,   'tests use PVE_HPE_RUN_DIR');
    is_deeply([ foreign_hits(code_lines($mk)) ], [],
        'no executable Makefile line names a Dell path or variable');
}

# --- maintainer scripts ------------------------------------------------------
for my $script (qw(debian/postinst debian/postrm debian/prerm)) {
    my @code = code_lines(slurp($script));
    cmp_ok(scalar @code, '>', 0, "$script has lines to check");
    is_deeply([ foreign_hits(@code) ], [], "$script names no Dell path");
}

{
    my $postrm = slurp('debian/postrm');
    my @dirs = $postrm =~ /^\s*(?:STATE|LOCK)_DIR="([^"]+)"/mg;
    is_deeply([ sort @dirs ], [ '/var/lib/pve-storage-hpe', '/var/run/pve-storage-hpe' ],
        'postrm purges exactly this package\'s two state directories');
    # The purge itself must use those variables, not a literal that could
    # drift away from them.
    my @purge = grep { /\brm\b/ } code_lines($postrm);
    is_deeply(\@purge, [ '        rm -rf "$STATE_DIR" "$LOCK_DIR"' ],
        'postrm removes only $STATE_DIR and $LOCK_DIR');
}

{
    my $prerm = slurp('debian/prerm');
    like($prerm, qr/\^hpemsa:/, 'prerm lists hpemsa storages');
    like($prerm, qr/\^hpenimble:/, 'prerm lists hpenimble storages');
}

# --- debian/rules installs into this package's own tree ----------------------
{
    my $rules = slurp('debian/rules');
    like($rules, qr{DESTDIR=\$\(CURDIR\)/debian/jt-pve-storage-hpe\b},
        'debian/rules installs into debian/jt-pve-storage-hpe');
}

done_testing();

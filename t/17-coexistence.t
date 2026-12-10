#!/usr/bin/perl
#
# Coexistence with jt-pve-storage-dellemc on the same node (ADR-002).
#
# PVE::SectionConfig::init dies on a duplicate property name, and the failure
# is not scoped to the offending plugin: it happens while PVE builds the
# storage schema, so every storage on the node stops working. This project
# was ported from dellemc by renaming, and one missed rename is exactly that
# failure, on a node that runs both packages.
#
# Two layers:
#
#   1. Everywhere, CI included: every option this project declares starts
#      with hpe- or msa-, and every name it writes to the node (state
#      directories, multipath drop-in marker, password-side files, log prefix)
#      is its own.
#   2. Where dellemc is installed (this node): dellemc's declared option names
#      are read out of its installed files - as TEXT, never loaded - and
#      must not intersect ours.
#
# The PVE-level check, every installed plugin registered in one process and
# the schema built, is in t/15-pve-contract.t.
#
# This file is the one place allowed to name dellemc's files: t/11-imports.t
# forbids it everywhere else, because elsewhere it would mean testing Dell's
# installed code instead of ours.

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
use File::Find;

use PVE::Storage::Custom::HPE::Common::Schema;
use PVE::Storage::Custom::HPE::Common::WwidState;
use PVE::Storage::Custom::HPE::Common::REST;

my $SCHEMA = 'PVE::Storage::Custom::HPE::Common::Schema';

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or return undef;
    local $/;
    my $s = <$fh>;
    close $fh;
    return $s;
}

# --- 1. our names, everywhere ------------------------------------------------

my %ours = map { $_ => 1 } keys %{ $SCHEMA->common_properties() };
ok(scalar(keys %ours) >= 10, 'our shared options were found')
    or diag('found ' . scalar(keys %ours));

# Each family's own options, when the plugins can be loaded (they subclass
# PVE::Storage::Plugin). Without Proxmox VE only the shared ones are checked.
my %FAMILY_PREFIX = (
    'PVE::Storage::Custom::HPEMSAPlugin'    => 'msa',
    'PVE::Storage::Custom::HPENimblePlugin' => 'nimble',
);
my $have_pve = eval { require PVE::Storage::Plugin; 1 } ? 1 : 0;
SKIP: {
    skip 'Proxmox VE is not installed; the family options are not loaded', 4
        unless $have_pve;

    for my $class (sort keys %FAMILY_PREFIX) {
        (my $file = "$class.pm") =~ s{::}{/}g;
        require $file;
        my @names = keys %{ $class->family_properties() };
        my $p = $FAMILY_PREFIX{$class};
        ok(scalar(@names) >= 1, "$class declares family options");
        is_deeply([ grep { !/^\Q$p\E-[a-z0-9-]+\z/ } sort @names ], [],
            "every $class family option is $p-*");
        $ours{$_} = 1 for @names;
    }
}

my @foreign = grep { !/^(?:hpe|msa|nimble)-[a-z0-9-]+\z/ } sort keys %ours;
is_deeply(\@foreign, [], 'every option we declare is hpe-*, msa-* or nimble-*');

# The options list may also name PVE's own (nodes, disable, content, shared,
# and ISCSIPlugin's target, which PVE 9.3's SAN code reads for any type);
# those are not declared by us and do not collide.
my @opt_foreign = grep { !/^(?:hpe|msa|nimble)-/ && !/^(?:nodes|disable|content|shared|target)\z/ }
    sort keys %{ $SCHEMA->common_options() };
is_deeply(\@opt_foreign, [], 'the options list names nothing else of a third party');
ok($SCHEMA->common_options()->{target}, "'target' is in the options list");
ok(!$SCHEMA->common_properties()->{target},
    "... and never declared: ISCSIPlugin owns it, and a second declaration kills SectionConfig::init");

{
    local $ENV{PVE_HPE_STATE_DIR};
    local $ENV{PVE_HPE_RUN_DIR};
    my $W = 'PVE::Storage::Custom::HPE::Common::WwidState';
    is($W->state_dir, '/var/lib/pve-storage-hpe', 'state directory is our own');
    is($W->lock_dir,  '/var/run/pve-storage-hpe', 'runtime directory is our own');
}

{
    my $bb = slurp('lib/PVE/Storage/Custom/HPE/Common/BlockBase.pm');
    ok(defined $bb, 'BlockBase source was read') or BAIL_OUT('cannot read BlockBase');

    like($bb, qr/MULTIPATH_CONF_MARKER\s*=>\s*'hpe-multipath-config-version: '/,
        'the multipath drop-in marker is our own, so neither package rewrites'
      . " the other's drop-in");
    like($bb, qr{_priv_storage_dir \. '/hpe-'}, 'cluster-wide host files carry our prefix');
    like($bb, qr{\$ENV\{PVE_HPE_PRIV_DIR\} \|\| '/etc/pve/priv/storage'},
        '... in /etc/pve/priv/storage unless the test suite points it elsewhere');
    unlike($bb, qr{^[^#\n]*dellemc}m, 'no executable BlockBase line names dellemc');

    my $health = slurp('lib/PVE/Storage/Custom/HPE/Common/Health.pm');
    unlike($health, qr/"dellemc:/, 'journal lines are not tagged as dellemc\'s');
    like($health, qr/"hpe: \[/, '... they are tagged hpe:');
}

{
    my $rest = PVE::Storage::Custom::HPE::Common::REST->new(
        portal => '192.0.2.1', username => 'u', password => 'p');
    like($rest->log_prefix, qr/^\[hpe\]/, 'an untyped client calls itself hpe');
}

{
    # /usr/bin is shared by every package on the node, and dpkg refuses to
    # install a file another package owns. Our commands carry our name; on
    # this node, none is a name another package's file already has.
    opendir(my $dh, 'bin') or BAIL_OUT('cannot read bin/');
    my @bins = sort grep { !/\A\./ && -f "bin/$_" } readdir($dh);
    closedir($dh);
    ok(scalar(@bins) >= 1, 'our commands were found in bin/');
    for my $b (@bins) {
        like($b, qr/\Apve-hpe-[a-z0-9-]+\z/, "bin/$b carries this project's name");
        my $owner = ($b =~ /\A[a-z0-9-]+\z/ && -e "/usr/bin/$b")
            ? (`dpkg -S /usr/bin/$b 2>/dev/null` =~ /\A([^:\s]+):/ ? $1 : 'an unknown owner')
            : undef;
        ok(!defined $owner || $owner eq 'jt-pve-storage-hpe',
            "/usr/bin/$b is not another package's file") or diag("owned by $owner");
    }
}

# --- 2. against an installed dellemc ----------------------------------------

my $dell_root;
for my $dir (@INC, '/usr/share/perl5') {
    next if ref $dir;
    if (-d "$dir/PVE/Storage/Custom/DellEMC") { $dell_root = $dir; last }
}

SKIP: {
    skip 'jt-pve-storage-dellemc is not installed here; layer 1 still ran', 3
        unless $dell_root;

    my @files;
    find({ no_chdir => 1, wanted => sub { push @files, $File::Find::name if /\.pm\z/ } },
        "$dell_root/PVE/Storage/Custom/DellEMC");
    push @files, glob("$dell_root/PVE/Storage/Custom/Dell*Plugin.pm");
    ok(scalar(@files) >= 5, "dellemc's installed modules were found under $dell_root");

    # A property declaration: 'name' => { ... description => (title first or
    # not). Read as text: loading them would make this test depend on
    # dellemc's code compiling here.
    my %theirs;
    for my $f (@files) {
        my $src = slurp($f) // next;
        while ($src =~ /'([a-z][a-z0-9]*-[a-z0-9-]+)'\s*=>\s*\{\s*\n(?:\s*title\s*=>[^\n]*\n)?\s*description\s*=>/g) {
            $theirs{$1} = 1;
        }
    }
    ok(scalar(keys %theirs) >= 10, "dellemc's option declarations were parsed")
        or diag('found ' . scalar(keys %theirs) . '; the pattern no longer matches their source');

    my @clash = grep { $theirs{$_} } sort keys %ours;
    is_deeply(\@clash, [],
        'no option name is declared by both packages - a clash takes down every'
      . ' storage on the node');
}

done_testing();

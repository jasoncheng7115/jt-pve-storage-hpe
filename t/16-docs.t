#!/usr/bin/perl
# Documentation that has drifted from the code.
#
# A storage of this type is configured by hand from docs/CONFIGURATION.md. An
# option that exists but is not documented cannot be found; an option that is
# documented but does not exist is worse, because the operator writes it into
# storage.cfg and PVE refuses the whole storage.
#
# The bilingual rule is the other half: both languages exist, and both are
# reachable from each other.
#
# Ported from jt-pve-storage-dellemc's t/16. What changed: one plugin, not
# four, so the family-enumeration and family-count checks became a check on
# the one type's example and on the SAS wording; the recovery tool does not
# exist here; the config backup is unreachable (CLAUDE.md, port decisions),
# so the documents must not name its options at all; the site has no
# sidebar, so its links are checked for a target instead.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;
use utf8;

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

BEGIN {
    eval { require PVE::Storage::Plugin; 1 }
        or plan skip_all => 'PVE::Storage::Plugin is not available (not a Proxmox VE node)';
}

use PVE::Storage::Custom::HPEMSAPlugin;
use PVE::Storage::Custom::HPENimblePlugin;
use PVE::Storage::Custom::HPE::Common::Schema;

my @PLUGINS = qw(
    PVE::Storage::Custom::HPEMSAPlugin
    PVE::Storage::Custom::HPENimblePlugin
);
my $OPTION_RE = qr/^(?:hpe|msa|nimble)-/;

my $DOCS = 'docs';

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:encoding(UTF-8)', $path) or return undef;
    local $/;
    my $content = <$fh>;
    close($fh);
    return $content;
}

# ---------------------------------------------------------------------------
# Every option this plugin accepts is documented, in both languages
# ---------------------------------------------------------------------------

my %declared;
for my $plugin (@PLUGINS) {
    my $props = $plugin->properties();
    $declared{$_} = 1 for grep { $_ =~ $OPTION_RE } keys %$props;
}

ok(scalar(keys %declared) > 15, 'the plugin declares a set of options')
    or BAIL_OUT('no options found; the rest of this file is void');

for my $language ('', '_zh-TW') {
    my $file = "$DOCS/CONFIGURATION$language.md";
    my $text = slurp($file);

    ok(defined $text, "$file exists") or next;

    my @missing = grep { $text !~ /\Q`$_`\E/ } sort keys %declared;

    is_deeply(\@missing, [], "$file documents every option")
        or diag("undocumented: @missing");

    # And nothing documented that does not exist. An operator who copies one
    # of these into storage.cfg gets the whole storage refused.
    my %mentioned;
    while ($text =~ /^\|\s*`((?:hpe|msa|nimble)-[a-z0-9-]+)`/gm) {
        $mentioned{$1} = 1;
    }

    my @phantom = grep { !$declared{$_} } sort keys %mentioned;
    is_deeply(\@phantom, [], "$file documents no option that does not exist")
        or diag("documented but not declared: @phantom");
}

# ---------------------------------------------------------------------------
# Both languages exist and point at each other
# ---------------------------------------------------------------------------

my @ALL_DOCS;
{
    opendir(my $dh, $DOCS) or BAIL_OUT("cannot read $DOCS");
    my @docs = sort grep { /\.md$/ } readdir($dh);
    closedir($dh);
    @ALL_DOCS = @docs;

    my @english = grep { !/_zh-TW\.md$/ } @docs;

    ok(scalar(@english) > 5, 'there is a documentation set to check');

    for my $doc (@english) {
        (my $chinese = $doc) =~ s/\.md$/_zh-TW.md/;

        ok(-f "$DOCS/$chinese", "$doc has a Traditional Chinese counterpart");

        my $en = slurp("$DOCS/$doc")     // '';
        my $zh = slurp("$DOCS/$chinese") // '';

        like($en, qr/\Q$chinese\E/, "$doc links to $chinese");
        like($zh, qr/\Q$doc\E/, "$chinese links back to $doc") if length $zh;
    }

    # And no Chinese document without an English one.
    for my $doc (grep { /_zh-TW\.md$/ } @docs) {
        (my $english = $doc) =~ s/_zh-TW\.md$/.md/;
        ok(-f "$DOCS/$english", "$doc has an English counterpart");
    }

    for my $pair (['README.md', 'README_zh-TW.md'],
                  ['CHANGELOG.md', 'CHANGELOG_zh-TW.md']) {
        my ($en_file, $zh_file) = @$pair;
        ok(-f $en_file && -f $zh_file, "$en_file and $zh_file both exist");
    }
}

# ---------------------------------------------------------------------------
# The documentation must not offer what the code does not have
#
# The config backup volume is the related projects' feature. Its code came
# over with the Common layer and is unreachable here: supports_config_backup
# answers 0 and its options are not declared (lesson 82: no inert options).
# A document that names hpe-config-backup sends an operator to write an
# option PVE then refuses.
# ---------------------------------------------------------------------------

{
    for my $plugin (@PLUGINS) {
        is($plugin->supports_config_backup(), 0,
            "$plugin does not offer the config backup volume");
        ok(!exists $plugin->properties()->{'hpe-config-backup'},
            '... and does not declare its option');
    }

    my @offenders;
    for my $file ('README.md', 'README_zh-TW.md', "$DOCS/index.html",
                  map { "$DOCS/$_" } @ALL_DOCS) {
        my $text = slurp($file) // next;
        push @offenders, $file if $text =~ /hpe-config-backup/;
    }
    is_deeply(\@offenders, [], 'no document names an hpe-config-backup option');
}

# ---------------------------------------------------------------------------
# Claims about the multipath rules stay in the documentation
# ---------------------------------------------------------------------------

{
    # The README must keep telling operators to never run the system-wide
    # flush. Naming the command here is what the flush guard's never-rule
    # allowance is for.
    for my $file ('README.md', 'README_zh-TW.md') {
        my $text = slurp($file) // '';
        ok(length $text, "$file is readable") or next;

        like($text, qr/multipath\s+-F/,   # never run this; see check-multipath-flush
            "$file still carries the rule about the system-wide flush");
    }

    for my $file ("$DOCS/TROUBLESHOOTING.md", "$DOCS/TROUBLESHOOTING_zh-TW.md") {
        my $trouble = slurp($file) // '';
        like($trouble, qr/disablequeueing/,
            "$file still gives the safe flush sequence");
    }
}

# ---------------------------------------------------------------------------
# The field-name table in TESTING.md must not drift
#
# Every field name in this client comes from HPE's guide, not from an array.
# The table exists so a first tester can compare it against one real
# response; a field the code reads but the table omits is a field nobody
# will check.
# ---------------------------------------------------------------------------

{
    my $testing = slurp("$DOCS/TESTING.md") // '';
    my $testing_zh = slurp("$DOCS/TESTING_zh-TW.md") // '';

    ok(length $testing, 'docs/TESTING.md is readable');

    my @sources = (
        'lib/PVE/Storage/Custom/HPE/MSA/API.pm',
        'lib/PVE/Storage/Custom/HPEMSAPlugin.pm',
    );

    # Names this code writes or keeps for itself rather than reads back from
    # the array: its own hash keys, storage.cfg options, request parameters.
    my %not_a_response_field = map { $_ => 1 } qw(
        name size wwid parent volume serial target names lun pool
        in_use max storeid portal portals username password type
        timeout status health session created hosts host access
        snapshot_retention tier_affinity volume_group usage_type
        require_listing initiators members ports
        api min pid at
    );

    my %seen;
    my $files = 0;
    for my $file (@sources) {
        my $text = slurp($file) // '';
        next unless length $text;
        $files++;

        my @fields;
        while ($text =~ /->\{'?([a-zA-Z][a-zA-Z0-9_.-]{2,})'?\}/g) {
            push @fields, $1;
        }
        # A field read through a list: qw(object-name volume-name ...). Only
        # hyphenated words, the CLI's own convention; nothing else in these
        # files looks like that.
        while ($text =~ /\bqw\(\s*([^)]*?)\s*\)/gs) {
            my $list = $1;
            next unless $list =~ /^[\sA-Za-z0-9_.-]+$/;
            push @fields, grep { length($_) > 3 && /-/ } split /\s+/, $list;
        }

        for my $field (@fields) {
            next if $not_a_response_field{$field};
            next if $field =~ $OPTION_RE;          # storage.cfg, not the array
            next if $field =~ /^_/;
            next if $field !~ /-/ && $field =~ /^[a-z_]+$/ && $field =~ /_/;   # perl_style keys are ours
            $seen{$field}++;
        }
    }

    is($files, scalar(@sources), 'both sources were read (a scan of none passes)');
    cmp_ok(scalar(keys %seen), '>', 15, 'the scan found the fields the client reads');

    my @undocumented = grep { $testing !~ /\Q$_\E/ } sort keys %seen;
    is_deeply(\@undocumented, [],
        'every array field the client reads appears in docs/TESTING.md')
        or diag("missing from docs/TESTING.md: @undocumented");

    my @undocumented_zh = grep { $testing_zh !~ /\Q$_\E/ } sort keys %seen;
    is_deeply(\@undocumented_zh, [],
        '... and in docs/TESTING_zh-TW.md')
        or diag("missing from docs/TESTING_zh-TW.md: @undocumented_zh");
}

# The same for HPE Nimble / Alletra 5000/6000. NimbleOS fields are
# snake_case, which is also how this code names its own hash keys, so the
# MSA scan's "perl_style keys are ours" rule would skip every one of them.
# Instead every key the two sources read is taken, and this code's OWN keys
# are named below: a new array field is undocumented until it is in the
# table, and a new key of our own has to be added here on purpose.
{
    my $testing    = slurp("$DOCS/TESTING.md") // '';
    my $testing_zh = slurp("$DOCS/TESTING_zh-TW.md") // '';

    my @sources = (
        'lib/PVE/Storage/Custom/HPE/Nimble/API.pm',
        'lib/PVE/Storage/Custom/HPENimblePlugin.pm',
    );

    my %ours = map { $_ => 1 } qw(
        absent api at codes created everyone expiry_after_refused host
        http inherit_acl_refused is_base job_timeout login members names
        parent pid row settings snapshot target volume wwid version
        description password username
    );

    my (%seen, $files);
    for my $file (@sources) {
        my $text = slurp($file) // '';
        next unless length $text;
        $files++;

        my @fields;
        while ($text =~ /->\{'?([a-zA-Z][a-zA-Z0-9_.-]{2,})'?\}/g) {
            push @fields, $1;
        }
        # A field read through a list: for my $field (qw(a_b c_d)). The
        # parenthesis before qw is what tells it from an import list.
        while ($text =~ /\(\s*qw\(\s*([a-z_\s]+?)\s*\)\s*\)/gs) {
            push @fields, grep { /_/ } split /\s+/, $1;
        }

        for my $field (@fields) {
            next if $ours{$field};
            next if $field =~ $OPTION_RE;
            next if $field =~ /^_/;
            $seen{$field}++;
        }
    }

    is($files, scalar(@sources), 'both Nimble sources were read (a scan of none passes)');
    cmp_ok(scalar(keys %seen), '>', 30, 'the scan found the fields the Nimble client reads');

    my @undocumented = grep { $testing !~ /`\Q$_\E`/ } sort keys %seen;
    is_deeply(\@undocumented, [],
        'every NimbleOS field the client reads appears in docs/TESTING.md')
        or diag("missing from docs/TESTING.md: @undocumented");

    my @undocumented_zh = grep { $testing_zh !~ /`\Q$_\E`/ } sort keys %seen;
    is_deeply(\@undocumented_zh, [], '... and in docs/TESTING_zh-TW.md')
        or diag("missing from docs/TESTING_zh-TW.md: @undocumented_zh");
}

# ---------------------------------------------------------------------------
# The one type has a working example in both READMEs and the quick start
# ---------------------------------------------------------------------------

{
    my @types = map { $_->type() } @PLUGINS;
    for my $file ('README.md', 'README_zh-TW.md',
                  "$DOCS/QUICKSTART.md", "$DOCS/QUICKSTART_zh-TW.md") {
        my $text = slurp($file) // '';
        my @missing = grep { $text !~ /pvesm add \Q$_\E/ } @types;
        is_deeply(\@missing, [], "$file carries a pvesm-add example for every type")
            or diag("missing: @missing");

        # Every option an example passes exists.
        my @phantom;
        while ($text =~ /pvesm add .*?(?=\n\n|```)/gs) {
            my $cmd = $&;
            push @phantom, grep { !$declared{$_} } $cmd =~ /--((?:hpe|msa|nimble)-[a-z0-9-]+)/g;
        }
        is_deeply(\@phantom, [], "$file: every option in an example exists")
            or diag("not declared: @phantom");
    }
}

# ---------------------------------------------------------------------------
# The documentation site's links
#
# Every in-page link has a target, and every link to a document is an
# absolute GitHub URL (the site is served from /docs, so a relative link
# resolves to a Pages URL that serves the raw Markdown or nothing) naming a
# file that exists. Anchors only into English documents: Chinese heading
# slugs are unstable.
# ---------------------------------------------------------------------------

{
    my $html = slurp("$DOCS/index.html") // '';
    ok(length $html, 'the docs site is readable');

    my %id = map { $_ => 1 } $html =~ /\bid="([^"]+)"/g;
    my @internal = $html =~ /href="#([^"]+)"/g;
    my @dangling = grep { !$id{$_} } @internal;
    is_deeply(\@dangling, [], 'every in-page link on the site has a target')
        or diag("  @dangling");

    my @doc_links = $html =~ /href="([^"]*\.md(?:#[^"]*)?)"/g;
    cmp_ok(scalar(@doc_links), '>', 10, 'the site links to the documents');

    my (@relative, @missing, @zh_anchor);
    for my $link (@doc_links) {
        if ($link !~ m{^https://github\.com/jasoncheng7115/jt-pve-storage-hpe/blob/main/}) {
            push @relative, $link;
            next;
        }
        my ($path, $anchor) = $link =~ m{/blob/main/([^#]+)(?:#(.*))?$};
        push @missing, $link unless -f $path;
        push @zh_anchor, $link if defined $anchor && $path =~ /_zh-TW\.md$/;
    }
    is_deeply(\@relative, [], 'every document link is an absolute GitHub URL')
        or diag("  @relative");
    is_deeply(\@missing, [], '... to a file that exists')
        or diag("  @missing");
    is_deeply(\@zh_anchor, [], '... and no anchor points into a Chinese document')
        or diag("  @zh_anchor");

    # Every document is reachable from the site.
    my %linked = map { m{/blob/main/docs/([^#]+)} ? ($1 => 1) : () } @doc_links;
    my @unlinked = grep { !$linked{$_} } @ALL_DOCS;
    is_deeply(\@unlinked, [], 'every document is linked from the site')
        or diag("  @unlinked");

    like($html, qr{<meta property="og:image" content="https://[^"]+/og-image\.png(?:\?v=[^"]+)?"},
        'og:image is an absolute URL');
    like($html, qr{<meta property="og:image:width" content="1200"}, '... 1200 wide');
    like($html, qr{<meta property="og:image:height" content="630"}, '... 630 high');
    ok(-f "$DOCS/og-image.png", 'the og image exists');
    ok(-f "$DOCS/scripts/gen_og_image.py", '... and so does the script that makes it');
}

# ---------------------------------------------------------------------------
# The site's layout is the related projects' layout
#
# The jt-pve-storage sites share one layout: top navigation, a sidebar of
# sidebar__link entries, a hero, and doc-section blocks (Jason, 2026-12-09:
# only the palette is HPE's). A first version of this site was a page of its
# own design, and nothing failed. Ported from dellemc's navigation check: a
# link without the class renders as bare text between the styled ones; a
# link to a missing section scrolls nowhere; a section no link reaches is
# one nobody finds.
# ---------------------------------------------------------------------------

{
    my $html = slurp("$DOCS/index.html") // '';

    for my $part (qw(top-nav sidebar__search sidebar__heading main-content
                     hero__title content-wrap section-title footer)) {
        like($html, qr/class="[^"]*\b\Q$part\E\b/, "the site has the shared layout's $part");
    }
    like($html, qr/<nav class="sidebar" id="sidebar">/, '... and its sidebar');

    my @targets;
    my @unstyled;
    my ($sidebar) = $html =~ m{<nav class="sidebar" id="sidebar">(.*?)</nav>}s;
    $sidebar //= '';
    while ($sidebar =~ /<a href="#([^"]+)"([^>]*)>/g) {
        my ($target, $attrs) = ($1, $2);
        if ($attrs =~ /\bsidebar__link\b/) { push @targets, $target }
        else                                { push @unstyled, $target }
    }
    is_deeply(\@unstyled, [], 'every sidebar link carries sidebar__link')
        or diag("  @unstyled");
    cmp_ok(scalar(@targets), '>', 10, 'the sidebar was actually parsed');

    my %section = map { $_ => 1 }
        ($html =~ /<section class="doc-section" id="([^"]+)"/g),
        ($html =~ /<section class="hero" id="(hero)"/g);
    my @dangling = grep { !$section{$_} } @targets;
    is_deeply(\@dangling, [], 'every sidebar link points at a section that exists')
        or diag("  @dangling");

    my %linked = map { $_ => 1 } @targets;
    my @unreachable = grep { !$linked{$_} } sort keys %section;
    is_deeply(\@unreachable, [], 'every section is reachable from the sidebar')
        or diag("  @unreachable");

    # The palette is the one thing that differs, and it must be HPE's.
    my $css = slurp("$DOCS/style.css") // '';
    like($css, qr/--indigo:\s*#01a982/i, "the accent is HPE green");
    unlike($css, qr/#0076ce/i, "and Dell blue is gone");
}

# ---------------------------------------------------------------------------
# A document may not offer a data path the code has no option for
#
# SAS is not implemented: hpe-protocol's enum has no 'sas', so a SAS-attached
# MSA cannot be configured at all. "Not verified" and "not implemented" are
# different claims, and a reader plans differently around each (dellemc
# lesson 82). The enum is what the documents are checked against.
# ---------------------------------------------------------------------------

{
    my $schema = PVE::Storage::Custom::HPE::Common::Schema->common_properties();
    my $enum = $schema->{'hpe-protocol'}{enum} // [];
    my %configurable = map { lc($_) => 1 } @$enum;

    ok(scalar(keys %configurable) > 1, 'hpe-protocol declares an enum')
        or diag('nothing was read, so this test is not testing anything');
    ok(!$configurable{sas}, '... and SAS is not in it, which is what the documents must say');

    my @claimable = qw(iscsi fc sas nvme sdc fcoe infiniband);
    my @unbacked = grep { !$configurable{$_} } @claimable;

    my @docs = grep { -f $_ } ('README.md', 'README_zh-TW.md', "$DOCS/index.html",
                               map { "$DOCS/$_" } @ALL_DOCS);
    ok(scalar(@docs) >= 10, 'the documents to check exist');

    for my $file (@docs) {
        my $src = slurp($file) // '';
        my (@bad, @sas_unverified);
        my $lineno = 0;
        for my $line (split /\n/, $src, -1) {
            $lineno++;

            # SAS described as merely awaiting hardware, anywhere.
            push @sas_unverified, "line $lineno: $line"
                if $line =~ /(?<![A-Za-z])SAS(?![A-Za-z])/
                && $line =~ /not verified|unverified|未驗證|尚未驗證/i
                && $line !~ /not implemented|尚未實作|沒有實作|未實作/i;

            # A DATA PATH cell, where a reader reads an offer.
            next unless $line =~ m{dm-multipath}i;
            next if $line =~ m{not implemented|not supported|尚未實作|沒有實作|未實作|不支援}i;

            for my $word (@unbacked) {
                next unless $line =~ /(?<![A-Za-z])\Q$word\E(?![A-Za-z])/i;
                push @bad, "line $lineno names '$word': $line";
            }
        }

        is(scalar(@bad), 0, "$file offers no data path hpe-protocol cannot be set to")
            or diag("  " . join("\n  ", @bad));
        is(scalar(@sas_unverified), 0, "$file never calls SAS merely unverified")
            or diag("  " . join("\n  ", @sas_unverified));
    }
}

# ---------------------------------------------------------------------------
# The probe's options: what GetOptions accepts, documented in both languages
#
# Read from the GetOptions call itself, not from --help: the usage text and
# the option table are two places, and an option can be in one only.
# ---------------------------------------------------------------------------

{
    my $src = slurp('bin/pve-hpe-api-probe') // '';
    my ($spec) = $src =~ /GetOptions\((.*?)\)\s*or usage/s;
    my @opts = grep { $_ ne 'help' && $_ ne 'version' }
        map { (split /[|=]/, $_)[0] } ($spec // '') =~ /'([a-z][a-z-]*(?:\|[a-zA-Z])?(?:=[si])?)'/g;
    ok(scalar(@opts) >= 8, 'the probe\'s options were read from its GetOptions call')
        or diag('found: ' . join(', ', @opts));

    for my $doc ('docs/FIRST_RUN.md', 'docs/FIRST_RUN_zh-TW.md') {
        my $text = slurp($doc) // '';
        my @missing = grep { $text !~ /`--\Q$_\E[ `]/ } @opts;
        is_deeply(\@missing, [], "$doc documents every option of pve-hpe-api-probe");
    }

    my @usage_missing = grep { $src !~ /^\s+(?:-\w, )?--\Q$_\E\b/m } @opts;
    is_deeply(\@usage_missing, [], 'the probe\'s --help names every option it accepts');
}

done_testing();

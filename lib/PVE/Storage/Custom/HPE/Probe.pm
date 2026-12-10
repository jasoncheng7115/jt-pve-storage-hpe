package PVE::Storage::Custom::HPE::Probe;

# pve-hpe-api-probe: a read-only look at an MSA or a Nimble group, for the
# first tester to send back.
#
# Nothing in this package has run against real hardware. Every field name,
# every code, every WWID rule came from HPE's documentation, and
# docs/TESTING.md lists what is still a guess. FIRST_RUN's step 0 asked a
# tester to paste a page of curl; this does the same captures in one command
# and adds the two things curl cannot:
#
#   - what THE PLUGIN'S OWN CLIENT makes of the answers (plugin-view.json):
#     the same login, the same parsers, the same warnings, with the result
#     of each read recorded instead of acted on;
#   - what this NODE sees (host-view.json): the SCSI vendor and model strings
#     of the HP / HPE / Nimble devices, their WWIDs, and the iSCSI session
#     target names. Comparing those against the array's own answers settles
#     the vendor gate, the WWID rule and the 'target' question (TESTING:
#     MSA row 22, Nimble N29) in one run.
#
# It writes nothing to the array: the client classes in Probe/ refuse every
# request that is not a read, before the transport sees it. It writes
# nothing on the node outside the output directory, which it creates and
# refuses to reuse.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use B ();
use Cwd ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use File::Basename qw(basename dirname);
use JSON ();
use POSIX ();

use PVE::Storage::Custom::HPE::Probe::MSA;
use PVE::Storage::Custom::HPE::Probe::Nimble;
use PVE::Storage::Custom::HPE::Common::Multipath qw(
    sysfs_read_with_timeout family_vendor_re family_product_re
);
use PVE::Storage::Custom::HPE::Common::ISCSI qw(get_session_states get_initiator_name);
use PVE::Storage::Custom::HPE::Common::FC qw(get_fc_wwpns);

use constant {
    LIST_SAMPLE     => 5,      # rows of a listing shown in plugin-view.json
    HOST_BUDGET     => 30,     # seconds for the whole /sys walk
    HOST_MAX_DEVS   => 1024,
    SYSFS_TIMEOUT   => 2,
    MIN_SECRET_LEN  => 4,      # shorter strings are not replaced everywhere
};

my %CLIENT = (
    msa    => 'PVE::Storage::Custom::HPE::Probe::MSA',
    nimble => 'PVE::Storage::Custom::HPE::Probe::Nimble',
);

sub families { my @f = sort keys %CLIENT; return @f }

# ---------------------------------------------------------------------------
# What is captured
#
# The lists of FIRST_RUN step 0 (MSA) and N0 (Nimble). A file name, and the
# request. Everything here is a read; the client would refuse anything else.
# ---------------------------------------------------------------------------

my @MSA_CAPTURES = map { my $n = $_; (my $f = $n) =~ s/ /_/g; [ $f, '/' . ($n =~ s{ }{/}gr) ] }
    'show system', 'show versions', 'show pools', 'show disk-groups',
    'show volumes details', 'show snapshots', 'show maps', 'show host-groups',
    'show initiators', 'show ports detail', 'show license',
    'show snapshot-space', 'show sessions', 'show inquiry';

my @NIMBLE_CAPTURES = (
    [ 'versions',                 '/versions', root => 1 ],
    [ 'groups',                   '/groups/detail' ],
    [ 'arrays',                   '/arrays/detail' ],
    [ 'pools',                    '/pools/detail' ],
    [ 'folders',                  '/folders/detail' ],
    [ 'volumes',                  '/volumes/detail?pageSize=20' ],
    [ 'access_control_records',   '/access_control_records/detail' ],
    [ 'initiator_groups',         '/initiator_groups/detail' ],
    [ 'initiators',               '/initiators/detail' ],
    [ 'network_configs',          '/network_configs/detail?role=active' ],
    [ 'subnets',                  '/subnets/detail' ],
    [ 'fibre_channel_interfaces', '/fibre_channel_interfaces/detail' ],
    [ 'performance_policies',     '/performance_policies/detail' ],
    [ 'jobs',                     '/jobs/detail?pageSize=20' ],
    [ 'tokens',                   '/tokens' ],
);

# Files whose rows describe other people's management sessions. Their client
# addresses are not the tester's to send (FIRST_RUN step 0).
my %SESSION_FILES = map { $_ => 1 } qw(show_sessions tokens);

# Keys whose values are credentials, wherever they appear.
my $SECRET_KEY = qr/\A(?:session[-_]?(?:token|key)|password|passwd|
                       (?:chap[-_]?)?secret|.*[-_]secret|.*[-_]password)\z/xi;

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

# run(%args) -> { dir, archive, summary }
#   family     msa | nimble
#   portal     management address(es), comma-separated
#   username, password
#   port       optional
#   ssl_verify 0 (default) | 1
#   timeout    seconds per request, default 15
#   output     directory to create; default ./hpe-<family>-probe-<UTC time>
#   volume     Nimble: a volume with snapshots, for the snapshot and name
#              filter captures; default the first volume listed
#   host       1 (default): also record what this node sees
#   version    the tool's version, recorded
#   progress   coderef called with one line per step
#   ua         a prepared LWP::UserAgent (tests)
#   sysroot    a directory standing in for / in the host view (tests)
sub run {
    my (%a) = @_;

    my $family = $a{family} // '';
    my $class = $CLIENT{$family}
        or die "unknown family '$family'; use one of: " . join(', ', families()) . "\n";
    my $say = $a{progress} // sub { };

    my $dir = $a{output} // ('hpe-' . $family . '-probe-'
        . POSIX::strftime('%Y%m%d-%H%M%S', gmtime()));
    $dir =~ s{/+\z}{};
    die "'$dir' already exists; give another --output, nothing is overwritten\n"
        if -e $dir || -l $dir;
    mkdir($dir, 0700) or die "cannot create '$dir': $!\n";

    my @warnings;
    my $client = $class->new(
        portal     => $a{portal},
        username   => $a{username},
        password   => $a{password},
        (defined $a{port} ? (port => $a{port}) : ()),
        ssl_verify => $a{ssl_verify} ? 1 : 0,
        timeout    => $a{timeout} // 15,
        retries    => 1,
        storeid    => 'probe',
        type       => "hpe$family",
        logger     => sub { my ($m) = @_; chomp $m; push @warnings, $m },
        ($a{ua} ? (ua => $a{ua}) : ()),
    );

    my %index = (
        tool       => 'pve-hpe-api-probe',
        version    => $a{version} // 'unknown',
        family     => $family,
        portal     => $a{portal},
        started    => _now(),
        captures   => [],
        read_only  => 'every request was checked by ' . $class
                    . '::_request before it was sent',
    );
    my %files;   # name -> content (bytes) to write

    # --- the array's own answers -------------------------------------------
    my $captures = $family eq 'msa' ? \@MSA_CAPTURES : \@NIMBLE_CAPTURES;
    my $login_error;
    for my $c (@$captures) {
        my ($name, $endpoint, %o) = @$c;
        my $r = _capture($client, $endpoint, %o);
        if (defined $r->{error} && !$client->{_session}) {
            # Nothing was reached, or the login was refused: every further
            # request would say the same.
            $login_error = $r->{error};
            push @{ $index{captures} }, { name => $name, endpoint => $endpoint,
                error => $r->{error} };
            $say->("  $name: $r->{error}");
            last;
        }
        _record(\%index, \%files, $name, $endpoint, $r, $say);
    }

    my $vol;
    if (!defined $login_error && $family eq 'nimble') {
        $vol = $a{volume} // _first_name($files{volumes});
        if (defined $vol) {
            my $q = _query_value($vol);
            my $upper = _query_value(uc $vol);
            for my $c (
                [ 'snapshots',        "/snapshots/detail?vol_name=$q" ],
                [ 'name-filter',      "/volumes/detail?name=$q" ],
                [ 'name-filter-case', "/volumes/detail?name=$upper" ],
            ) {
                _record(\%index, \%files, @$c, _capture($client, $c->[1]), $say);
            }
        } else {
            $say->('  no volume to read snapshots of; give --volume to add them');
        }
        # 42 digits: an id of the documented shape that names nothing.
        my $missing = '/volumes/' . ('0' x 42);
        _record(\%index, \%files, 'not-found', $missing, _capture($client, $missing), $say);
    }
    $index{snapshot_volume} = $vol if defined $vol;

    # --- what the plugin's client makes of them ----------------------------
    my $view = defined $login_error
        ? { skipped => "no session: $login_error" }
        : _plugin_view($family, $client, $say);

    # --- the session is given back before anything slow runs on the node ---
    if ($client->{_session}) {
        my $ok = eval { $client->_logout(); 1 };
        $index{logout} = $ok ? ($client->{_session} ? 'not confirmed' : 'sent')
                             : "failed: " . _one_line($@);
    } else {
        $index{logout} = 'no session was open';
    }

    # --- what this node sees ------------------------------------------------
    my $host = ($a{host} // 1)
        ? _host_view($family, $view, $say, $a{sysroot})
        : { skipped => 'not requested (--no-host)' };

    $view->{warnings} = \@warnings;
    $index{finished} = _now();

    # --- redact and write ---------------------------------------------------
    my @secrets = sort { length($b) <=> length($a) }
        grep { length($_) >= MIN_SECRET_LEN } @{ $client->probe_secrets() };

    for my $name (sort keys %files) {
        my $f = $files{$name};
        my $content;
        if ($f->{json}) {
            my $data = _redact($f->{json}, \@secrets, $SESSION_FILES{ $f->{base} });
            $content = JSON->new->utf8->canonical->pretty->encode($data);
        } else {
            $content = _redact_text($f->{bytes} // '', \@secrets, $SESSION_FILES{ $f->{base} });
        }
        _write($dir, $name, $content);
    }
    _write($dir, 'plugin-view.json',
        JSON->new->utf8->canonical->pretty->allow_nonref->encode(_redact($view, \@secrets)));
    _write($dir, 'host-view.json',
        JSON->new->utf8->canonical->pretty->allow_nonref->encode(_redact($host, \@secrets)));
    _write($dir, 'index.json',
        JSON->new->utf8->canonical->pretty->encode(_redact(\%index, \@secrets)));

    my $summary = _summary(\%index, $view, $host, $login_error);
    _write($dir, 'summary.txt', _redact_text($summary, \@secrets));

    # Belt and braces: a credential in any file written is a defect in the
    # redaction above, and the file does not leave the node with it.
    my @leaked = _scan_for_secrets($dir, \@secrets);
    if (@leaked) {
        unlink("$dir/$_") for @leaked;
        die "a credential was found in " . join(', ', @leaked) . " after"
            . " redaction; those files were deleted. Please report this.\n";
    }

    my $archive = _archive($dir);

    return { dir => $dir, archive => $archive, summary => $summary,
             login_error => $login_error };
}

# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------

# One read, the answer kept whatever its status. Only a request that never
# got an answer is an error.
sub _capture {
    my ($client, $endpoint, %o) = @_;

    # The login is made under /v1 like every other request, so it happens
    # here, before the base path is switched for the one request outside it.
    if ($o{root}) {
        my $ok = eval { $client->ensure_session(); 1 };
        return { error => _one_line($@) } unless $ok;
    }
    local $client->{_probe_root} = 1 if $o{root};

    my $resp = eval {
        $client->_request('GET', $endpoint, undef,
            raw => 1, allow_status => [ 400 .. 599 ]);
    };
    my $err = $@;
    return { error => _one_line($err) } if $err;
    return { error => 'no response' } unless $resp;

    return { http => $resp->code, bytes => $client->_response_bytes($resp) // '' };
}

sub _record {
    my ($index, $files, $name, $endpoint, $r, $say) = @_;

    my %entry = (name => $name, endpoint => $endpoint);
    if (defined $r->{error}) {
        $entry{error} = $r->{error};
        $say->("  $name: $r->{error}");
    } else {
        my $data = eval { JSON->new->utf8->decode($r->{bytes}) };
        my $file = $name . (ref($data) ? '.json' : '.txt');
        $files->{$file} = { base => $name, (ref($data) ? (json => $data) : (bytes => $r->{bytes})) };
        @entry{qw(http file bytes)} = ($r->{http}, $file, length $r->{bytes});
        $say->(sprintf('  %-26s HTTP %s', $name, $r->{http}));
    }
    push @{ $index->{captures} }, \%entry;

    return;
}

sub _first_name {
    my ($f) = @_;
    return undef unless $f && ref($f->{json}) eq 'HASH';
    my $rows = $f->{json}{data};
    return undef unless ref($rows) eq 'ARRAY';
    for my $row (@$rows) {
        return $row->{name} if ref($row) eq 'HASH' && defined $row->{name}
            && !ref($row->{name}) && length $row->{name};
    }
    return undef;
}

sub _query_value {
    my ($v) = @_;
    require URI::Escape;
    return URI::Escape::uri_escape($v);
}

# ---------------------------------------------------------------------------
# The plugin's view
#
# The same methods the plugin calls, through the same client, each in its
# own eval: one wrong field name must not hide what the others found.
# ---------------------------------------------------------------------------

sub _plugin_view {
    my ($family, $c, $say) = @_;

    my @checks = $family eq 'msa' ? _msa_checks($c) : _nimble_checks($c);

    my %view = (checks => []);
    for my $check (@checks) {
        my ($name, $code) = @$check;
        my $result = eval { $code->() };
        my $err = $@;
        my %entry = (name => $name);
        if ($err) {
            $entry{error} = _one_line($err);
            $say->("  plugin view: $name FAILED: $entry{error}");
        } else {
            $entry{result} = $result;
        }
        push @{ $view{checks} }, \%entry;
    }

    # The IQNs the plugin would compare against the kernel's sessions, and
    # the WWIDs it would wait for, for the host view.
    for my $entry (@{ $view{checks} }) {
        my $r = $entry->{result};
        if ($entry->{name} eq 'iscsi_portals' && ref($r) eq 'ARRAY') {
            my %iqn;
            $iqn{ $_->{iqn} } = 1 for grep { ref($_) eq 'HASH' && defined $_->{iqn} } @$r;
            $view{_iqns} = [ sort keys %iqn ];
        }
        if ($entry->{name} eq 'volumes' && ref($r) eq 'HASH') {
            $view{_wwids} = $r->{_wwids};
            delete $r->{_wwids};
        }
    }

    return \%view;
}

sub _sample {
    my ($rows, $map) = @_;
    $rows = [] unless ref($rows) eq 'ARRAY';
    my @first = grep { defined } @$rows[0 .. ($#$rows < LIST_SAMPLE - 1 ? $#$rows : LIST_SAMPLE - 1)];
    return { count => 0 + scalar(@$rows), first => [ map { $map ? $map->($_) : $_ } @first ] };
}

# Every row's WWID, and the name it belongs to, for the host view to match
# against the node's devices. Only the WWIDs leave; plugin-view.json carries
# the sample.
sub _volume_view {
    my ($c, $rows, $map) = @_;
    my $view = _sample($rows, $map);
    my %wwid;
    for my $row (ref($rows) eq 'ARRAY' ? @$rows : ()) {
        next unless ref($row) eq 'HASH';
        my $w = $c->volume_wwid($row);
        $wwid{$w} = $row->{name} if defined $w;
    }
    $view->{_wwids} = \%wwid;
    $view->{with_wwid} = 0 + scalar(keys %wwid);
    return $view;
}

sub _msa_checks {
    my ($c) = @_;

    my @pools;
    return (
        [ system => sub { $c->system_get() } ],
        [ pools => sub {
            my $rows = $c->pool_list();
            @pools = grep { defined && !ref && length }
                map { ref($_) eq 'HASH' ? $_->{name} : undef } @$rows;
            return { count => 0 + scalar(@$rows), names => [ @pools ] };
        } ],
        [ capacity => sub {
            my @r = $c->get_managed_capacity();
            return { figures => \@r, system_volume_count => $c->system_volume_count() };
        } ],
        [ dp_plus => sub { return { map { $_ => $c->pool_is_dp_plus($_) } @pools } } ],
        [ snapshot_licence => sub { $c->snapshot_licence() } ],
        [ volumes => sub {
            _volume_view($c, $c->volume_list(undef, require_listing => 1), sub {
                my ($r) = @_;
                return { name => $r->{name}, wwid => $c->volume_wwid($r),
                         size => $c->volume_size($r), used => $c->volume_used($r) };
            });
        } ],
        [ snapshots => sub {
            _sample($c->snapshot_list(), sub {
                my ($r) = @_;
                return { name => $r->{name}, parent => $c->snapshot_parent($r) };
            });
        } ],
        [ initiators => sub { _sample($c->initiator_list()) } ],
        [ hosts => sub {
            _sample($c->host_list(), sub { return { name => $c->host_name($_[0]) } });
        } ],
        [ mappings => sub { _sample($c->mapping_list()) } ],
        [ iscsi_portals => sub { $c->iscsi_portals() } ],
        [ fc_ports => sub { $c->fc_ports() } ],
    );
}

sub _nimble_checks {
    my ($c) = @_;

    my ($settings, @pools);
    return (
        [ group_settings => sub { $settings = $c->group_settings(); $settings } ],
        [ pools => sub {
            my $rows = $c->pool_list();
            @pools = grep { defined && !ref && length }
                map { ref($_) eq 'HASH' ? $_->{name} : undef } @$rows;
            return { count => 0 + scalar(@$rows), names => [ @pools ] };
        } ],
        [ capacity => sub {
            # Per pool, each on its own: the plugin reads one pool, and one
            # pool whose figures are not valid says nothing about another.
            my %by_pool;
            for my $pool (@pools) {
                my @r = eval { $c->get_managed_capacity(pool => $pool) };
                $by_pool{$pool} = $@ ? { error => _one_line($@) } : \@r;
            }
            return \%by_pool;
        } ],
        [ volumes => sub {
            _volume_view($c, $c->volume_list(undef), sub {
                my ($r) = @_;
                return { name => $r->{name}, wwid => $c->volume_wwid($r),
                         size => $c->volume_size($r), used => $c->volume_used($r),
                         online => $c->volume_is_online($r),
                         num_connections => $c->volume_num_connections($r) };
            });
        } ],
        [ hosts => sub {
            _sample($c->host_list(), sub { return { name => $c->host_name($_[0]) } });
        } ],
        [ iscsi_portals => sub {
            $c->iscsi_portals(ref($settings) eq 'HASH' ? (settings => $settings) : ());
        } ],
        [ fc_ports => sub { _sample($c->fc_ports()) } ],
        [ fc_target_wwpns => sub { $c->fc_target_wwpns() } ],
    );
}

# ---------------------------------------------------------------------------
# The node's view
#
# Read from /sys only, every read bounded (rule 5), the walk bounded as a
# whole. A device is looked at when its vendor string is HP, HPE or Nimble -
# wider than the plugin's own gate on purpose: if the product string is not
# what the documentation says, the plugin's gate matches nothing, and this is
# how that would be found out.
# ---------------------------------------------------------------------------

sub _host_view {
    my ($family, $view, $say, $root) = @_;

    # $root: a directory standing in for / (tests). Unset on a node.
    $root //= '';

    my $deadline = time() + HOST_BUDGET;
    my %array_wwids = %{ $view->{_wwids} // {} };
    my @array_iqns  = @{ $view->{_iqns} // [] };
    delete @$view{qw(_wwids _iqns)};

    my (@devices, %sessions_used);
    my $bailed = 0;
    if (opendir(my $dh, "$root/sys/block")) {
        my @blocks = sort grep { /\Asd[a-z]+\z/ } readdir($dh);
        closedir($dh);
        splice(@blocks, HOST_MAX_DEVS) if @blocks > HOST_MAX_DEVS;

        for my $entry (@blocks) {
            if (time() >= $deadline) { $bailed = 1; last }
            my ($b) = $entry =~ /\A(sd[a-z]+)\z/ or next;

            my $vendor = _sysfs("$root/sys/block/$b/device/vendor");
            next unless defined $vendor && $vendor =~ /\A(?:HPE?|Nimble)\z/i;
            my $model = _sysfs("$root/sys/block/$b/device/model");
            my %dev = (
                dev    => $b,
                vendor => $vendor,
                model  => $model,
                rev    => _sysfs("$root/sys/block/$b/device/rev"),
                wwid   => _sysfs("$root/sys/block/$b/device/wwid"),
                gate   => {
                    map {
                        my $f = $_;
                        ($f => (defined $model
                            && $vendor =~ family_vendor_re($f)
                            && $model  =~ family_product_re($f)) ? 1 : 0)
                    } PVE::Storage::Custom::HPE::Common::Multipath::families()
                },
            );

            my $link = readlink("$root/sys/block/$b/device");
            if (defined $link && $link =~ m{/session(\d+)/}) {
                $dev{session} = "session$1";
                $sessions_used{"session$1"} = 1;
            }

            if (opendir(my $hh, "$root/sys/block/$b/holders")) {
                my @holders = grep { /\Adm-\d+\z/ } readdir($hh);
                closedir($hh);
                for my $h (@holders) {
                    my ($dm) = $h =~ /\A(dm-\d+)\z/ or next;
                    my $uuid = _sysfs("$root/sys/block/$dm/dm/uuid");
                    next unless defined $uuid;
                    $dev{multipath_uuid} = $uuid;
                    $dev{multipath_name} = _sysfs("$root/sys/block/$dm/dm/name");
                    if ($uuid =~ /\Ampath-(\S+)\z/) {
                        $dev{multipath_wwid} = $1;
                        $dev{array_volume} = $array_wwids{$1} if exists $array_wwids{$1};
                    }
                }
            }
            push @devices, \%dev;
        }
    }

    # Sessions: only those to a target the array named, or carrying one of
    # the devices above. Other storage on this node is not this report's.
    my %wanted_iqn = map { $_ => 1 } @array_iqns;
    my $states = eval { get_session_states() } // [];
    my @sessions = map { +{ %$_ } } grep {
        ref($_) eq 'HASH'
        && ((defined $_->{target} && $wanted_iqn{ _trim($_->{target}) })
            || $sessions_used{ $_->{session} // '' })
    } @$states;
    $_->{target} = _trim($_->{target}) for @sessions;

    my %have_target = map { ($_->{target} // '') => 1 } @sessions;
    my @iqn_check = map { +{ array_iqn => $_, session_with_exact_name => ($have_target{$_} ? 1 : 0) } } @array_iqns;

    my %fc;
    my $wwpns = eval { get_fc_wwpns() };
    $fc{this_node_wwpns} = $wwpns if ref($wwpns) eq 'ARRAY';

    my $iqn = _initiator_iqn();

    $say->(sprintf('  host view: %d device(s) from HP/HPE/Nimble, %d session(s)',
        scalar(@devices), scalar(@sessions)));

    return {
        family                => $family,
        devices               => \@devices,
        scan_budget_exceeded  => $bailed,
        iscsi_sessions        => \@sessions,
        array_target_vs_kernel => \@iqn_check,
        this_node_iqn         => $iqn,
        %fc,
        array_volumes_with_wwid => 0 + scalar(keys %array_wwids),
        array_volumes_seen_here => 0 + scalar(grep { defined $_->{array_volume} } @devices),
    };
}

sub _initiator_iqn {
    my $iqn = eval { get_initiator_name() };
    return $iqn;
}

sub _sysfs {
    my ($path) = @_;
    my $v = sysfs_read_with_timeout($path, SYSFS_TIMEOUT);
    return undef unless defined $v;
    return _trim($v);
}

sub _trim {
    my ($v) = @_;
    return undef unless defined $v;
    $v =~ s/\A\s+|\s+\z//g;
    return $v;
}

# ---------------------------------------------------------------------------
# Redaction
# ---------------------------------------------------------------------------

my $IPV4 = qr/\b(?:\d{1,3}\.){3}\d{1,3}\b/;
# An IPv6 address has a '::' or seven colons; a time of day has neither. A
# WWPN (eight pairs) has seven colons too, and is kept: it is evidence.
my $IPV6 = qr/(?<![\w:.])(?!(?:[0-9A-Fa-f]{2}:){7}[0-9A-Fa-f]{2}(?![\w:]))(?=[0-9A-Fa-f:]*::|(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4})[0-9A-Fa-f:]{2,39}(?![\w:])/;

sub _redact {
    my ($data, $secrets, $addresses) = @_;

    if (ref($data) eq 'HASH') {
        my %out;
        for my $k (keys %$data) {
            $out{$k} = ($k =~ $SECRET_KEY && defined $data->{$k} && !ref($data->{$k}))
                ? 'REDACTED'
                : _redact($data->{$k}, $secrets, $addresses);
        }
        return \%out;
    }
    if (ref($data) eq 'ARRAY') {
        return [ map { _redact($_, $secrets, $addresses) } @$data ];
    }
    return $data if !defined $data || ref($data);

    # A number is left as it is. Matching a pattern against it would give it
    # a string value, and JSON would then write 2 as "2": the capture would
    # no longer show what TYPE the array sent, which is one of the things a
    # field table in TESTING.md asks (lesson 70 of dellemc).
    my $flags = B::svref_2object(\$data)->FLAGS;
    return $data if !($flags & B::SVp_POK()) && ($flags & (B::SVp_IOK() | B::SVp_NOK()));

    return _redact_text($data, $secrets, $addresses);
}

sub _redact_text {
    my ($text, $secrets, $addresses) = @_;

    return $text unless defined $text && length $text;
    for my $s (@$secrets) {
        $text =~ s/\Q$s\E/REDACTED/g;
    }
    if ($addresses) {
        $text =~ s/$IPV4/REDACTED-ADDRESS/g;
        $text =~ s/$IPV6/REDACTED-ADDRESS/g;
    }
    return $text;
}

sub _scan_for_secrets {
    my ($dir, $secrets) = @_;

    my @hit;
    opendir(my $dh, $dir) or return ();
    for my $f (sort grep { !/\A\./ } readdir($dh)) {
        open(my $fh, '<:raw', "$dir/$f") or next;
        my $bytes = do { local $/; <$fh> };
        close($fh);
        push @hit, $f if grep { index($bytes, $_) >= 0 } @$secrets;
    }
    closedir($dh);
    return @hit;
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

sub _write {
    my ($dir, $name, $content) = @_;

    die "refusing to write '$name'\n" unless $name =~ /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/;
    sysopen(my $fh, "$dir/$name", O_WRONLY | O_CREAT | O_EXCL, 0600)
        or die "cannot create $dir/$name: $!\n";
    binmode($fh);
    print {$fh} $content or die "cannot write $dir/$name: $!\n";
    close($fh) or die "cannot write $dir/$name: $!\n";

    return;
}

sub _archive {
    my ($dir) = @_;

    my $abs = Cwd::abs_path($dir) // return undef;
    my $archive = "$abs.tar.gz";
    return undef if -e $archive;

    # tar writes nothing to stdout with -f; LC_ALL=C for any message it
    # prints (rule 32).
    local $ENV{LC_ALL} = 'C';
    system('tar', '-czf', $archive, '-C', dirname($abs), basename($abs));
    return ($? == 0 && -s $archive) ? $archive : undef;
}

sub _summary {
    my ($index, $view, $host, $login_error) = @_;

    my @l;
    push @l, "pve-hpe-api-probe $index->{version}, family $index->{family}",
             "started $index->{started}, finished $index->{finished}", '';

    if (defined $login_error) {
        push @l, "NO SESSION: $login_error", '',
            'Nothing past the login could be read. The error above is itself',
            'an answer worth sending.', '';
    }

    push @l, 'Array captures (HTTP status, file):';
    for my $c (@{ $index->{captures} }) {
        push @l, defined $c->{error}
            ? sprintf('  %-26s ERROR %s', $c->{name}, $c->{error})
            : sprintf('  %-26s %s  %s', $c->{name}, $c->{http}, $c->{file});
    }
    push @l, "logout: $index->{logout}", '';

    if (ref($view->{checks}) eq 'ARRAY') {
        push @l, "What the plugin's client read (plugin-view.json):";
        for my $c (@{ $view->{checks} }) {
            push @l, defined $c->{error}
                ? "  $c->{name}: FAILED - $c->{error}"
                : "  $c->{name}: ok";
        }
        push @l, '  warnings: ' . scalar(@{ $view->{warnings} // [] });
        push @l, '';
    }

    if (ref($host->{devices}) eq 'ARRAY') {
        push @l, 'What this node sees (host-view.json):';
        push @l, sprintf('  %d HP/HPE/Nimble device(s); %d match an array volume by WWID',
            scalar(@{ $host->{devices} }), $host->{array_volumes_seen_here} // 0);
        for my $d (@{ $host->{devices} }) {
            push @l, sprintf('  %s vendor "%s" model "%s" gate %s wwid %s',
                $d->{dev}, $d->{vendor} // '?', $d->{model} // '?',
                join(',', map { "$_=$d->{gate}{$_}" } sort keys %{ $d->{gate} }),
                $d->{multipath_wwid} // $d->{wwid} // '?');
        }
        for my $t (@{ $host->{array_target_vs_kernel} // [] }) {
            push @l, sprintf('  array target %s: %s', $t->{array_iqn},
                $t->{session_with_exact_name} ? 'a session carries exactly this name'
                                              : 'no session with exactly this name');
        }
        push @l, '';
    }

    push @l,
        'Before sending: session keys, tokens and the password were replaced',
        'with REDACTED, and client addresses in the session listings with',
        'REDACTED-ADDRESS. WWNs, serial numbers, IQNs and WWPNs were kept on',
        'purpose: matching them against what the node sees is what this is',
        'for. Read the files; remove anything else your site considers',
        'confidential, consistently, so the same value still matches across',
        'files.';

    return join("\n", @l) . "\n";
}

sub _now { return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime()) }

sub _one_line {
    my ($m) = @_;
    $m //= '';
    $m =~ s/\s+\z//;
    $m =~ s/\s*\n\s*/ /g;
    return $m;
}

1;

# HPE Nimble / Alletra 5000-6000 storage plugin for Proxmox VE - REST client
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Licensed under the MIT License

package PVE::Storage::Custom::HPE::Nimble::API;

use strict;
use warnings;

use base qw(PVE::Storage::Custom::HPE::Common::REST);

use JSON;
use Time::HiRes ();

# NimbleOS REST API v1, as described in the development specification,
# chapter 13 (sources in 13.A). Nothing here has run against an array: every
# request, field and code is NOT VERIFIED until one has, and 13.9 lists what
# only an array can answer.
#
#   address    https://<group management IP>:5392/v1/...
#   login      POST /v1/tokens {"data":{username,password,app_name}}
#              -> 201 {"data":{"session_token","id",...}}
#   session    header X-Auth-Token: <session_token>
#   logout     DELETE /v1/tokens/<id>, carrying the token
#   bodies     every request body is {"data":{...}}; a single object comes
#              back as {"data":{...}}, a listing as {"data":[...],
#              "startRow","endRow","totalRows"}
#   errors     {"messages":[{"code","severity","text","arguments"},...]}
#   async      202, with the job id in some message's arguments.job_id; then
#              GET /v1/jobs/<id> until state 'done', and the RESULT decides
#
# HOW THIS CLIENT DIFFERS FROM MSA::API (what HPENimblePlugin, Phase N3, has
# to know; the method names are the MSA's where the meaning is the same):
#
#   * Objects are addressed by ID on the array. The public methods still take
#     NAMES, like the MSA's, and look the id up every time (spec 13.2.2: the
#     plugin never stores an id). A lookup returns undef for "absent" and
#     DIES for "could not ask" (rule 21a).
#   * snapshot_delete, snapshot_rollback, snapshot_get_by_name take the
#     VOLUME as well as the snapshot: a snapshot is found through its
#     volume's listing, which is how its vol_id is proved (13.10.3).
#   * snapshot_create returns a hash, not a name: { name, id, row,
#     expiry_after_refused }. The last says the array refused expiry_after:0
#     and the snapshot was made without it — the caller must warn (13.7).
#   * volume_clone is the Nimble clone (a new volume from a snapshot), not a
#     snapshot with a volume-shaped name. It returns { row,
#     inherit_acl_refused }; when set, the clone may have inherited its
#     parent's access control records and the CALLER removes them
#     (volume_remove_mappings).
#   * volume_set_online is new: deleting and restoring need the volume
#     offline, and the sequencing is the plugin's (13.5, 13.7). Never with
#     'force'.
#   * The array picks the LUN; there is no next_free_lun. volume_map returns
#     the LUN the array reports.
#   * A "host" is an initiator group (igroup); host_create needs a protocol.
#   * No snapshot_licence, pool_is_dp_plus, system_volume_count: NimbleOS
#     documents no such limits (13.4); refusals are explained by code.
#   * New: group_settings, volume_num_connections, volume_is_online,
#     volume_remove_mappings, acr_list, acr_delete, fc_target_wwpns,
#     serial_to_wwid (the MSA's wwn_to_wwid), wait_for_job, job_get,
#     last_error_codes, folder_get, perfpolicy_get_by_name (N3: for
#     nimble-folder and nimble-perfpolicy).
#
# EXPECTED REFUSALS are recognised by the array's message CODES, collected
# from every message into a set (rules 25, 30, 34), never by the text. The
# transport's 'once' path does not hand back the response of a refused
# request, so the codes are recorded by translate_error, which the transport
# calls on every failure with the decoded body, and read by _expect.

use constant {
    DEFAULT_PORT => 5392,
    BASE_PATH    => '/v1',

    # The token's idle lifetime is not documented (13.1, 13.9 question 8).
    # Re-login well before any plausible one; a 401 in between is answered
    # by one fresh login (reauth_401).
    SESSION_TTL  => 600,

    MIB => 1024 * 1024,

    # How long an asynchronous operation may take before this client stops
    # waiting and says it does not know the outcome. The Go SDK waits 300s.
    JOB_TIMEOUT  => 300,
    JOB_POLL_MAX => 2,

    # A listing that needs more pages than this is not finished, and an
    # unfinished listing must not be returned as if it were the whole (rule
    # 21a: a volume missing from a listing reads as "absent").
    MAX_PAGES => 1000,

    APP_NAME => 'jt-pve-storage-hpe',
};

# Codes this client recognises (spec 13.2.2; [HPE 文件] error-code pages,
# 4.4.0.0, unless noted). Each is a refusal the caller can act on.
use constant {
    SM_ENOENT          => 'SM_enoent',
    SM_EEXIST          => 'SM_eexist',
    SM_EALREADY        => 'SM_ealready',
    SM_DUPLICATE_VOL   => 'SM_duplicate_vol',
    SM_DUP_INITIATOR   => 'SM_duplicate_initiator',
    SM_UNEXPECTED_ARG  => 'SM_unexpected_arg',
    SM_VOL_HAS_CONN    => 'SM_vol_has_connections',
};

# Code -> what the operator can do about it. Read by code only.
my %HINT = (
    SM_vol_has_connections =>
        'Initiators are connected to the volume. This plugin never forces a'
      . ' volume offline: disconnect every host from it first.',
    SM_vol_has_clone =>
        'A clone depends on this volume (a linked clone of a template, or a'
      . ' temporary snapshot-access clone). Delete the clone first.',
    SM_snap_has_clone =>
        'A clone was made from this snapshot (a linked clone, or a temporary'
      . ' snapshot-access clone). Delete the clone first.',
    SM_vol_has_online_snap =>
        'One of the volume\'s snapshots is online. Set it offline on the'
      . ' array first.',
    SM_vol_assoc_volcoll =>
        'The volume belongs to a volume collection, which this plugin never'
      . ' creates. It does not remove it either: remove the volume from the'
      . ' collection on the array first.',
    SM_limit_snap_vol =>
        'The array\'s snapshot limit for this volume is reached. Delete'
      . ' snapshots of it, including ones the array made itself.',
    SM_limit_snap_pool =>
        'The array\'s snapshot limit for this pool is reached. Delete'
      . ' snapshots in the pool.',
    SM_limit_snap_group =>
        'The array\'s snapshot limit for the group is reached. Delete'
      . ' snapshots on the array.',
    SM_too_many =>
        'The array reports that an object limit is reached.',
    SM_no_available_lun =>
        'The array has no free LUN for this initiator group.',
    SM_err_vol_not_offline_on_restore =>
        'A volume must be offline for a restore.',
    SM_vol_not_offline_on_restore =>
        'A volume must be offline for a restore.',
    SM_vol_size_decreased =>
        'The array refused a size smaller than the current one. This plugin'
      . ' never shrinks a volume.',
    SM_err_max_sessions_reached =>
        'The array\'s limit on management sessions is reached. Sessions held'
      . ' by other tools or stale ones occupy it; end them on the array.',
    SM_encryption_group_cipher_override =>
        'The group enforces encryption, which this plugin does not configure.',
    SM_eexist =>
        'An object with that name already exists on the array.',
    SM_duplicate_vol =>
        'A volume with that name already exists on the array.',
    SM_multi_protocol_access_not_supported =>
        'The initiator group\'s protocol does not match the volume\'s access'
      . ' protocol.',
);

sub base_path { BASE_PATH }

# new(%args): Common::REST's, plus
#   job_timeout   seconds to wait for an asynchronous job, default 300
sub new {
    my ($class, %args) = @_;

    $args{port}        //= DEFAULT_PORT;
    $args{session_ttl} //= SESSION_TTL;
    my $job_timeout = delete $args{job_timeout};

    my $self = $class->SUPER::new(%args);
    $self->{job_timeout} = $job_timeout // JOB_TIMEOUT;

    return $self;
}

# ---------------------------------------------------------------------------
# Small helpers for values out of a JSON body
#
# Every field here was named by documentation, not read off an array, so some
# will be wrong or of another type. These return undef for anything that is
# not what was promised; the callers treat undef as "not known", never as 0.
# ---------------------------------------------------------------------------

sub _plain {
    my ($v) = @_;
    return (defined $v && !ref($v) && length($v)) ? 1 : 0;
}

sub _uint {
    my ($v) = @_;
    return undef unless defined $v && !ref($v) && $v =~ /\A\d{1,18}\z/;
    return 0 + $v;
}

# true / false out of a JSON boolean, or the strings an older firmware might
# use. Anything else is undef: "the array did not say".
sub _bool {
    my ($v) = @_;

    return undef unless defined $v;
    return ($v ? 1 : 0) if JSON::is_bool($v);
    return undef if ref $v;
    return 1 if $v =~ /\A(?:true|1)\z/i;
    return 0 if $v =~ /\A(?:false|0)\z/i;

    return undef;
}

# An object id, safe to put in a URL path. NimbleOS documents ids as 42 hex
# digits (NsObjectID); this only insists on what keeps a path a path, so a
# firmware with another length still works and nothing like '../' or '?'
# can reach the transport.
sub _id_ok {
    my ($id) = @_;
    return (defined $id && !ref($id) && $id =~ /\A[0-9A-Za-z]{1,64}\z/) ? 1 : 0;
}

sub _warn_once {
    my ($self, $key, $text) = @_;

    return if $self->{_warned}{$key}++;
    $self->log_warn($text);

    return;
}

# ---------------------------------------------------------------------------
# Authentication
# ---------------------------------------------------------------------------

sub _login {
    my ($self) = @_;

    my $resp = eval {
        $self->_request('POST', '/tokens', {
            data => {
                username => $self->{username},
                password => $self->{password},
                app_name => APP_NAME,
            },
        }, no_auth => 1, once => 1, raw => 1);
    };
    my $err = $@;

    if ($err) {
        my $failure = $self->{_failure} // {};
        # Never mistaken for a refusal of whatever request needed the login.
        $failure->{login} = 1;
        $self->{_failure} = $failure;

        chomp $err;
        my $prefix = $self->log_prefix;
        $err =~ s/^\Q$prefix\E\s*//;

        if (($failure->{http} // 0) == 401 || $failure->{codes}{SM_auth}) {
            die $self->_msg("authentication failed: the array refused the"
                . " login ($err). Verify hpe-username and hpe-password, and"
                . " that the account is not locked out.") . "\n";
        }
        die $self->_msg("authentication failed: could not log in ($err)") . "\n";
    }

    my $body = eval { decode_json($self->_response_bytes($resp) // '') };
    my $data = ref($body) eq 'HASH' ? $body->{data} : undef;
    my $token = ref($data) eq 'HASH' ? $data->{session_token} : undef;
    my $id    = ref($data) eq 'HASH' ? $data->{id} : undef;

    # The token goes into a header. Anything but a plain alphanumeric run is
    # not a token this client will send (13.1: 31-32 alphanumerics).
    die $self->_msg("authentication failed: the login answered without a"
        . " session token") . "\n"
        unless defined $token && !ref($token) && $token =~ /\A[A-Za-z0-9]{8,256}\z/;

    # Without the token's id it cannot be given back (DELETE /v1/tokens/<id>),
    # and the array's session limit is real (SM_err_max_sessions_reached).
    # The login still counts: refusing it would make the storage unusable
    # over a field that only matters to the logout.
    unless (_id_ok($id)) {
        $self->_warn_once('no-token-id', "the login answered without a token"
            . " id; this session cannot be ended from here and will occupy"
            . " a session on the array until it times out");
        $id = undef;
    }

    $self->_mark_session({ token => $token, id => $id });

    return 1;
}

sub _auth_headers {
    my ($self) = @_;
    return ('X-Auth-Token' => $self->{_session}{token});
}

# The logout carries the token it ends: _release_request reads it from
# _auth_headers explicitly, because no_auth skips them (dellemc lesson 79).
sub _logout {
    my ($self) = @_;

    my $session = $self->_session_to_release or return;

    unless (defined $session->{id}) {
        $self->_clear_session();
        return;
    }

    $self->_release_request('DELETE', "/tokens/$session->{id}", undef);

    return;
}

# The transport, with two things added.
#
# The failure record is reset per request, so _expect never reads a previous
# request's codes.
#
# A request that finally failed with 401 gives its token up. The transport
# re-logs in after a 401 only while it has attempts left, and the health
# client has exactly one: without this, an expired token stayed cached and
# every status() poll failed on it until SESSION_TTL ran out — ten minutes of
# an inactive storage for a token the next login would have replaced. It is
# given back rather than dropped, because on NimbleOS a 401 also means "this
# account's role may not do that" (4.4.0.0 Errors), with the token still
# valid and still occupying a session.
sub _request {
    my ($self, $method, $endpoint, $data, %opts) = @_;

    $self->{_failure} = undef;

    my $resp = eval { $self->SUPER::_request($method, $endpoint, $data, %opts) };
    my $err = $@;
    return $resp unless $err;

    my $failure = $self->{_failure};
    if ($failure && ($failure->{http} // 0) == 401 && !$opts{no_auth}
        && $self->{_session}) {
        eval { $self->_logout() };
        $self->_clear_session();
        # The logout made a request of its own; the caller asks about THIS one.
        $self->{_failure} = $failure;
    }

    die $err;
}

# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

sub _codes_of {
    my ($data) = @_;

    return () unless ref($data) eq 'HASH' && ref($data->{messages}) eq 'ARRAY';

    return grep { _plain($_) }
        map { ref($_) eq 'HASH' ? $_->{code} : undef } @{ $data->{messages} };
}

# One line for the operator, and the record _expect reads.
sub translate_error {
    my ($self, $code, $body, $data) = @_;

    my @codes = _codes_of($data);
    $self->{_failure} = { http => $code, codes => { map { $_ => 1 } @codes } };

    my $line;
    if (ref($data) eq 'HASH' && ref($data->{messages}) eq 'ARRAY') {
        my @parts;
        for my $m (@{ $data->{messages} }) {
            next unless ref($m) eq 'HASH';
            my $text = _plain($m->{text}) ? $m->{text} : '';
            my $mc   = _plain($m->{code}) ? $m->{code} : '';
            push @parts, length($mc) ? (length($text) ? "$text ($mc)" : $mc) : $text
                if length($text) || length($mc);
        }
        $line = "HTTP $code" . (@parts ? ': ' . join('; ', @parts) : '');
    } else {
        $line = $self->SUPER::translate_error($code, $body, $data);
    }

    my %seen;
    my @hints = grep { defined && !$seen{$_}++ } map { $HINT{$_} } @codes;

    # 13.1: a 401 that survived one fresh login is not an expired session.
    # It is a token the array would not issue or honour, or a role that may
    # not do this — and saying "session expired" sends the operator to the
    # wrong half of the problem.
    push @hints, 'The array refused the request with 401 after a fresh login:'
        . ' the account\'s role does not allow this operation, or the array'
        . ' would not issue a usable token. Check the account\'s role on the'
        . ' array.' if $code == 401;

    return @hints ? "$line\n  " . join("\n  ", @hints) : $line;
}

# 401 is explained by translate_error; Common's wording ("verify the
# username and password") is wrong for a refusal that followed a successful
# login.
sub error_hint {
    my ($self, $code) = @_;

    return undef if $code == 401;
    return $self->SUPER::error_hint($code);
}

# The array's codes from the most recent failed request, sorted. For a caller
# that has to choose its own wording; never for deciding what is safe.
sub last_error_codes {
    my ($self) = @_;

    my $f = $self->{_failure} or return [];
    return [ sort keys %{ $f->{codes} // {} } ];
}

# Run $run. If it fails with one of @$codes among the array's message codes,
# return (undef, $code, $error); any other failure is rethrown. A failure of
# the LOGIN is never an expected refusal of the request that needed it.
sub _expect {
    my ($self, $codes, $run) = @_;

    $self->{_failure} = undef;

    my $result = eval { $run->() };
    my $err = $@;
    return ($result, undef, undef) unless $err;

    my $failure = $self->{_failure};
    if ($failure && !$failure->{login}) {
        for my $c (@$codes) {
            return (undef, $c, $err) if $failure->{codes}{$c};
        }
    }

    die $err;
}

# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------

# One request. Returns { http, data } for a completed request, { http => 404,
# absent => 1 } for a GET of an object the array says is not there (only with
# absent_ok), and { http => 202, data, job } once an asynchronous job
# succeeded. Everything else dies.
#
# Every POST, PUT and DELETE is sent ONCE (lesson 1): a timeout or a 5xx is
# not proof the request did not run, and a create sent twice is two volumes.
# A 401 is the one exception — refused at the door, so nothing ran — and is
# answered by one fresh login and one resend (spec 13.1). GETs keep the
# transport's ordinary retry.
sub _send {
    my ($self, $method, $path, $body, %opts) = @_;

    my $endpoint = $opts{query} ? $self->_with_query($path, $opts{query}) : $path;

    my %send = (raw => 1);
    $send{timeout} = $opts{timeout} if $opts{timeout};

    if ($method eq 'GET') {
        $send{allow_status} = [404] if $opts{absent_ok};
    } else {
        $send{once}       = 1;
        $send{reauth_401} = 1;
    }

    my $resp = $self->_request($method, $endpoint,
        (defined $body ? { data => $body } : undef), %send);
    my $code = $resp->code;

    if ($code == 404 && $opts{absent_ok}) {
        # Absent only when the array itself says so, in its own error body.
        # A 404 from anything else — a proxy, a web server on the wrong port,
        # a firmware without this collection — says nothing about the object,
        # and "absent" is the answer that ends in a second create or a
        # dropped disk (rule 21a).
        my $parsed = eval { decode_json($self->_response_bytes($resp) // '') };
        die $self->_msg("$method $endpoint answered 404 without the array's"
            . " error body; cannot tell whether the object exists") . "\n"
            unless ref($parsed) eq 'HASH' && ref($parsed->{messages}) eq 'ARRAY'
                && grep { ref($_) eq 'HASH' } @{ $parsed->{messages} };
        return { http => 404, absent => 1 };
    }

    my $data = $self->_decode_success($resp, $method, $endpoint);

    if ($method eq 'GET') {
        die $self->_msg("GET $endpoint answered with something that is not a"
            . " NimbleOS object") . "\n" unless ref($data) eq 'HASH';

        # The SDK treats messages on a successful GET as a partial answer
        # (restclient.py: "Treat partial response as an error"). A partial
        # listing read as whole is volumes that seem not to exist.
        if (ref($data->{messages}) eq 'ARRAY' && @{ $data->{messages} }) {
            my @codes = _codes_of($data);
            die $self->_msg("GET $endpoint answered with messages ("
                . (@codes ? join(', ', @codes) : 'no codes') . "); a partial"
                . " answer is not used") . "\n";
        }
        return { http => $code, data => $data };
    }

    if ($code == 202) {
        # Judged by the status, not by the code's name: HPE's error-code page
        # spells it SM_info_async_job_id, both SDKs SM_async_job_id (13.2.1).
        my $job_id = $self->_job_id_of($data);
        die $self->_msg("$method $endpoint was accepted for asynchronous"
            . " processing (202) without a job id; whether it took effect is"
            . " not known. Check on the array before retrying.") . "\n"
            unless defined $job_id;

        my $job = $self->wait_for_job($job_id, %opts);
        return { http => 202, data => $data, job => $job };
    }

    return { http => $code, data => $data };
}

sub _job_id_of {
    my ($self, $data) = @_;

    return undef unless ref($data) eq 'HASH' && ref($data->{messages}) eq 'ARRAY';

    for my $m (@{ $data->{messages} }) {
        next unless ref($m) eq 'HASH' && ref($m->{arguments}) eq 'HASH';
        my $id = $m->{arguments}{job_id};
        return $id if _id_ok($id);
    }

    return undef;
}

# The object a successful request returned: {"data":{...}}.
sub _object_of {
    my ($r) = @_;
    my $d = ref($r) eq 'HASH' ? $r->{data} : undef;
    return (ref($d) eq 'HASH' && ref($d->{data}) eq 'HASH') ? $d->{data} : undef;
}

# Overridable so tests do not wait out the polling.
sub _job_sleep {
    my ($self, $seconds) = @_;
    Time::HiRes::sleep($seconds) if $seconds > 0;
    return;
}

sub job_get {
    my ($self, $id, %opts) = @_;

    die $self->_msg("job id '" . ($id // '') . "' is not an id") . "\n" unless _id_ok($id);

    my $r = $self->_send('GET', "/jobs/$id", undef, %opts, absent_ok => 1);
    return undef if $r->{absent};

    return _object_of($r);
}

# Wait for an asynchronous job and return it once it SUCCEEDED.
#
# Two defects of HPE's own SDK are not repeated here (13.2.1): a job that is
# 'done' is not a success until its result says 'succeeded' — the SDK
# returns a failed job as if it had worked (restclient.py:485-488) — and the
# deadline is a point in time, not a time of day, so it does not stop
# working at midnight (restclient.py:490).
#
# Anything short of a positive answer is a failure that says the outcome is
# NOT KNOWN, which is the truth: a job the array would not report on may
# well have run.
sub wait_for_job {
    my ($self, $id, %opts) = @_;

    my $timeout  = $opts{job_timeout} // $self->{job_timeout} // JOB_TIMEOUT;
    my $deadline = Time::HiRes::time() + $timeout;
    my $delay    = 0.2;
    my $state    = 'not reported';

    while (1) {
        my $job = eval { $self->job_get($id, %opts) };
        my $err = $@;
        if ($err) {
            chomp $err;
            die $self->_msg("could not read the state of array job $id ($err);"
                . " whether the operation took effect is not known. Check on"
                . " the array before retrying.") . "\n";
        }
        die $self->_msg("array job $id is no longer listed; whether the"
            . " operation took effect is not known. Check on the array before"
            . " retrying.") . "\n" unless $job;

        $state = _plain($job->{state}) ? lc($job->{state}) : 'not reported';

        if ($state eq 'done') {
            my $result = _plain($job->{result}) ? lc($job->{result}) : 'not reported';
            return $job if $result eq 'succeeded';

            # The job's own report of why, for _expect and for the message.
            my $response = $job->{response};
            $response = eval { decode_json($response) } if _plain($response);
            my @codes = _codes_of($response);
            $self->{_failure} = { http => 202, job => $id,
                                  codes => { map { $_ => 1 } @codes } };

            die $self->_msg("array job $id finished with result '$result'"
                . (@codes ? " (" . join(', ', @codes) . ")" : '')
                . "; the operation is not treated as done"
                . join('', map { "\n  $HINT{$_}" } grep { $HINT{$_} } @codes))
                . "\n";
        }

        if ($state eq 'canceled' || $state eq 'cancelled') {
            $self->{_failure} = { http => 202, job => $id, codes => {} };
            die $self->_msg("array job $id was canceled; the operation is not"
                . " treated as done") . "\n";
        }

        last if Time::HiRes::time() >= $deadline;

        $self->_job_sleep($delay);
        $delay *= 2;
        $delay = JOB_POLL_MAX if $delay > JOB_POLL_MAX;
    }

    $self->{_failure} = { http => 202, job => $id, codes => {} };
    die $self->_msg("array job $id did not finish within ${timeout}s (last"
        . " state: $state); whether the operation took effect is not known."
        . " Check on the array before retrying.") . "\n";
}

# ---------------------------------------------------------------------------
# Listings
# ---------------------------------------------------------------------------

# Every row of GET /v1/<collection>/detail, followed page by page.
#
# Paged by what the array reports (totalRows), advancing startRow by the rows
# that actually arrived. No pageSize is sent: a size the array thinks too
# large is refused (SM_too_large_page_size), and its own default always
# works. A page that comes back empty before totalRows is reached, a listing
# past MAX_PAGES, or one whose total keeps changing while it is read, dies:
# an incomplete listing used as complete is a volume that looks deleted.
sub _list {
    my ($self, $collection, $query, %opts) = @_;

    for my $try (1 .. 3) {
        my (@rows, %seen);
        my ($start, $first_total, $changed) = (0, undef, 0);
        my $done = 0;

        for my $page (1 .. MAX_PAGES) {
            my %q = %{ $query // {} };
            $q{startRow} = $start if $start;

            my $r = $self->_send('GET', "/$collection/detail", undef, %opts,
                query => \%q);
            my $body  = $r->{data};
            my $batch = $body->{data};

            die $self->_msg("GET /$collection/detail answered without a"
                . " listing; cannot tell what exists") . "\n"
                unless ref($batch) eq 'ARRAY';

            my $total = _uint($body->{totalRows});
            $first_total //= $total;
            $changed = 1 if defined $total && defined $first_total
                         && $total != $first_total;

            for my $row (@$batch) {
                next unless ref($row) eq 'HASH';
                my $id = _plain($row->{id}) ? $row->{id} : undef;
                next if defined $id && $seen{$id}++;
                push @rows, $row;
            }
            $start += scalar(@$batch);

            # An answer that does not page is the whole answer (the SDK's
            # reading too: no totalRows, no more pages).
            if (!defined $total) { $done = 1; last }
            if ($start >= $total) { $done = 1; last }

            die $self->_msg("GET /$collection/detail stopped at $start of"
                . " $total rows; an incomplete listing is not used") . "\n"
                unless @$batch;
        }

        die $self->_msg("GET /$collection/detail needed more than " . MAX_PAGES
            . " pages; an incomplete listing is not used") . "\n" unless $done;

        return \@rows unless $changed;
    }

    die $self->_msg("GET /$collection/detail kept changing while it was being"
        . " read; try again") . "\n";
}

# The one row of $collection named exactly $name, or undef when the array
# positively has none. Dies when it could not be asked.
#
# '?name=' is the documented filter, but whether it matches exactly, by
# prefix or ignoring case is not (13.2.1, 13.9 question 18). So every row is
# compared here (rule 38), and an answer without the name is not taken as
# proof of absence on its own (rule 26): the unfiltered listing is read and
# searched too. If THAT finds the name, the filter is wrong for this array
# and the log says so once.
sub _find_by_name {
    my ($self, $collection, $name, %opts) = @_;

    die $self->_msg("looking up a $collection object needs a name") . "\n"
        unless _plain($name);

    my $pick = sub {
        my ($rows) = @_;
        my @hit = grep { ref($_) eq 'HASH' && _plain($_->{name}) && $_->{name} eq $name } @$rows;
        die $self->_msg("the array lists " . scalar(@hit) . " $collection"
            . " objects named '$name'; cannot tell which is meant") . "\n"
            if @hit > 1;
        return $hit[0];
    };

    my $found = $pick->($self->_list($collection, { name => $name }, %opts));
    return $found if $found;

    $found = $pick->($self->_list($collection, {}, %opts));
    if ($found) {
        $self->_warn_once("name-filter-$collection", "the array's '?name='"
            . " filter on $collection did not return '$name', but the"
            . " unfiltered listing does. This array reads the filter"
            . " differently than documented; lookups fall back to reading the"
            . " whole listing, which is correct but slower. Please report it.");
    }

    return $found;
}

# GET /v1/<collection>/<id>, or undef when the array says it does not exist.
sub _get_by_id {
    my ($self, $collection, $id, %opts) = @_;

    die $self->_msg("'" . ($id // '') . "' is not an object id") . "\n"
        unless _id_ok($id);

    my $r = $self->_send('GET', "/$collection/$id", undef, %opts, absent_ok => 1);
    return undef if $r->{absent};

    my $obj = _object_of($r);
    die $self->_msg("GET /$collection/$id answered without the object") . "\n"
        unless $obj;

    return $obj;
}

# ---------------------------------------------------------------------------
# Group and pools
# ---------------------------------------------------------------------------

# The group: one row of GET /v1/groups/detail. The MSA's system_get.
sub system_get {
    my ($self, %opts) = @_;

    my $rows = $self->_list('groups', {}, %opts);
    die $self->_msg("the array listed " . scalar(@$rows) . " groups; a"
        . " NimbleOS management address answers for exactly one") . "\n"
        unless @$rows == 1;

    return $rows->[0];
}

# The group settings the plugin decides on, read as tri-state: 1, 0, or undef
# when the array did not say (13.2.2 group settings; groups.md).
sub group_settings {
    my ($self, %opts) = @_;

    my $g = $opts{group} // $self->system_get(%opts);

    my $str = sub { _plain($_[0]) ? $_[0] : undef };

    return {
        name                     => $str->($g->{name}),
        group_target_enabled     => _bool($g->{group_target_enabled}),
        group_target_name        => $str->($g->{group_target_name}),
        default_iscsi_target_scope => $str->($g->{default_iscsi_target_scope}),
        iscsi_enabled            => _bool($g->{iscsi_enabled}),
        fc_enabled               => _bool($g->{fc_enabled}),
        unique_name_enabled      => _bool($g->{unique_name_enabled}),
        autoclean_unmanaged_snapshots_enabled
                                 => _bool($g->{autoclean_unmanaged_snapshots_enabled}),
        group_snapshot_ttl       => _uint($g->{group_snapshot_ttl}),
        version                  => $str->($g->{version_current}),
    };
}

sub pool_list {
    my ($self, %opts) = @_;
    return $self->_list('pools', {}, %opts);
}

sub pool_get_by_name {
    my ($self, $name, %opts) = @_;
    return $self->_find_by_name('pools', $name, %opts);
}

# The folder named $name IN the pool $pool_id (nimble-folder), or undef when
# that pool positively has none. Folder names are unique per pool, not per
# group (folders.md: fqn is "in the pool", full_name "in the group"), so a
# name alone can name several folders and the pool decides. The whole
# listing is read and matched here: no filter stands between the answer and
# "absent" (rule 26), and a folder of another pool is never taken for this
# one. Asked on the create path only.
sub folder_get {
    my ($self, $name, $pool_id, %opts) = @_;

    die $self->_msg("looking up a folder needs a name") . "\n" unless _plain($name);
    die $self->_msg("looking up a folder needs a pool id") . "\n" unless _id_ok($pool_id);

    my @hit = grep {
        ref($_) eq 'HASH' && _plain($_->{name}) && $_->{name} eq $name
        && _plain($_->{pool_id}) && $_->{pool_id} eq $pool_id
    } @{ $self->_list('folders', {}, %opts) };

    die $self->_msg("the array lists " . scalar(@hit) . " folders named"
        . " '$name' in one pool; cannot tell which is meant") . "\n" if @hit > 1;

    return $hit[0];
}

# The performance policy named $name (nimble-perfpolicy), or undef.
sub perfpolicy_get_by_name {
    my ($self, $name, %opts) = @_;
    return $self->_find_by_name('performance_policies', $name, %opts);
}

# ($total, $used, $available) in bytes for one pool (pools.md: capacity,
# usage, free_space, all bytes). The pool is required: a NimbleOS group always
# has one called 'default', and falling back to it silently is how a storage
# ends up reporting someone else's pool (spec 13.10.2).
sub get_managed_capacity {
    my ($self, %opts) = @_;

    my $want = delete $opts{pool};
    die $self->_msg("capacity is read per pool, and no pool was named") . "\n"
        unless _plain($want);

    my $pool = $self->pool_get_by_name($want, %opts)
        or die $self->_msg("pool '$want' does not exist on this array") . "\n";

    my $valid = _bool($pool->{usage_valid});
    die $self->_msg("the array reports the usage figures of pool '$want' as"
        . " not valid right now") . "\n" if defined $valid && !$valid;

    my $total = _uint($pool->{capacity});
    my $used  = _uint($pool->{usage});
    my $free  = _uint($pool->{free_space});

    die $self->_msg("could not read capacity figures for pool '$want'"
        . " (capacity, usage); these field names are not verified against an"
        . " array yet") . "\n"
        unless defined $total && $total > 0 && defined $used;

    $free //= $total > $used ? $total - $used : 0;

    return ($total, $used, $free);
}

# ---------------------------------------------------------------------------
# Volumes
# ---------------------------------------------------------------------------

# Sizes are whole MiB on the wire (volumes.md: "mebibytes"; the REST page
# says megabytes — 13.9 question 12). Round UP: a volume smaller than PVE
# asked for is filled and then fails.
sub align_size {
    my ($class, $bytes) = @_;

    die "size must be a positive number of bytes\n"
        unless defined $bytes && !ref($bytes) && $bytes =~ /\A\d+\z/ && $bytes > 0;

    my $mib = int(($bytes + MIB - 1) / MIB);

    return $mib * MIB;
}

sub _size_mib {
    my ($class, $bytes) = @_;
    return 0 + ($class->align_size($bytes) / MIB);
}

# Bytes, or undef when the row carries no usable size. Never 0 for "unknown":
# a resize compares against it and PVE would show the disk as empty.
sub volume_size {
    my ($self, $row) = @_;

    return undef unless ref($row) eq 'HASH';
    my $mib = _uint($row->{size});

    return defined $mib ? $mib * MIB : undef;
}

sub volume_used {
    my ($self, $row) = @_;

    return undef unless ref($row) eq 'HASH';

    # Every candidate, the first that is a number (rule 25 is about
    # comparisons; here any one of them answers the same question).
    for my $field (qw(vol_usage_mapped_bytes total_usage_bytes)) {
        my $v = _uint($row->{$field});
        return $v if defined $v;
    }

    return undef;
}

# The host's WWID for a volume: '2' . lc(serial_number), 33 characters
# (13.6.1, from HPE's common-host-libs; NOT VERIFIED). Anything but exactly
# 32 hex digits is not a serial number this rule applies to, and a WWID
# built from it would be waited for and never appear — or worse, match
# something else.
sub serial_to_wwid {
    my ($class, $serial) = @_;

    return undef unless defined $serial && !ref($serial)
        && $serial =~ /\A([0-9a-fA-F]{32})\z/;

    return '2' . lc($1);
}

sub volume_wwid {
    my ($self, $row) = @_;
    return undef unless ref($row) eq 'HASH';
    return $self->serial_to_wwid($row->{serial_number});
}

# How many connections the ARRAY counts on this volume (volumes.md
# num_connections), from every host, PVE or not. undef when not reported:
# a destructive caller must treat that as "cannot tell" (rule 20a).
sub volume_num_connections {
    my ($self, $row) = @_;
    return undef unless ref($row) eq 'HASH';
    return _uint($row->{num_connections});
}

sub volume_is_online {
    my ($self, $row) = @_;
    return undef unless ref($row) eq 'HASH';
    return _bool($row->{online});
}

# Every volume in the group whose name starts with $prefix.
#
# Volume names are unique in the group (SM_duplicate_vol), and a volume of
# this storage is one whose NAME says so, wherever it lives: one an operator
# moved to another pool is still this storage's. So the listing is not
# filtered by pool unless the caller asks, and the prefix is applied here —
# NimbleOS documents no prefix filter.
#
# With pool_id, the filter is sent and checked to have filtered (rule 38),
# and an empty answer is read again unfiltered (rule 26).
sub volume_list {
    my ($self, $prefix, %opts) = @_;

    my $pool_id = delete $opts{pool_id};
    my $keep = sub {
        my ($row) = @_;
        return 0 unless ref($row) eq 'HASH' && _plain($row->{name});
        return 0 if defined $prefix && length $prefix && index($row->{name}, $prefix) != 0;
        return 1;
    };

    unless (defined $pool_id) {
        return [ grep { $keep->($_) } @{ $self->_list('volumes', {}, %opts) } ];
    }

    die $self->_msg("'$pool_id' is not a pool id") . "\n" unless _id_ok($pool_id);

    my @rows = grep {
        $keep->($_) && !(_plain($_->{pool_id}) && $_->{pool_id} ne $pool_id)
    } @{ $self->_list('volumes', { pool_id => $pool_id }, %opts) };
    return \@rows if @rows;

    my @all = grep {
        $keep->($_) && !(_plain($_->{pool_id}) && $_->{pool_id} ne $pool_id)
    } @{ $self->_list('volumes', {}, %opts) };

    $self->_warn_once('pool-filter', "the array's 'pool_id' filter on volumes"
        . " returned nothing, but " . scalar(@all) . " volume(s) of that pool"
        . " are listed without it; filtering locally instead. Please report"
        . " it.") if @all;

    return \@all;
}

sub volume_get_by_name {
    my ($self, $name, %opts) = @_;
    return $self->_find_by_name('volumes', $name, %opts);
}

sub volume_get {
    my ($self, $id, %opts) = @_;
    return $self->_get_by_id('volumes', $id, %opts);
}

# The volume row for $name, or a death that names it. For the paths where
# absence is an error.
sub _volume_or_die {
    my ($self, $name, %opts) = @_;

    return $self->volume_get_by_name($name, %opts)
        // die $self->_msg("volume '$name' does not exist on the array") . "\n";
}

sub _volume_id {
    my ($self, $row, $name) = @_;

    my $id = ref($row) eq 'HASH' ? $row->{id} : undef;
    die $self->_msg("the array's row for volume '$name' carries no usable id")
        . "\n" unless _id_ok($id);

    return $id;
}

# description: at most 255 printable ASCII characters (13.4; cinder drops
# anything else, commit 23ac0ab4e).
sub _description {
    my ($text) = @_;

    return undef unless defined $text && !ref($text);
    (my $out = $text) =~ s/[^\x20-\x7e]//g;

    return length($out) ? substr($out, 0, 255) : undef;
}

# The created object: from the response, or through the job's object_id.
sub _created_object {
    my ($self, $r, $collection, $name, %opts) = @_;

    my $obj = _object_of($r);
    return $obj if $obj && _id_ok($obj->{id});

    if ($r->{job}) {
        my $id = $r->{job}{object_id};
        if (_id_ok($id)) {
            my $got = $self->_get_by_id($collection, $id, %opts);
            return $got if $got;
        }
    }

    # Neither said which object it was. The name finds it, if it is there.
    return $self->_find_by_name($collection, $name, %opts)
        // die $self->_msg("the array accepted the request for '$name' but"
            . " does not list it") . "\n";
}

# A group with unique_name_enabled may TRANSFORM a new volume's name
# (groups.md: "Are new volume and volume collection names transformed").
# What it turns names into is not documented (13.9 question 15). A volume
# this plugin cannot find again under its own name is one it will never list,
# map or delete, so it is removed again — it is the object this call just
# created, by the id the array returned for it — and the create fails.
sub _check_created_name {
    my ($self, $row, $name, %opts) = @_;

    my $got = $row->{name};
    return 1 unless _plain($got) && $got ne $name;

    my $id = $row->{id};
    my $cleaned = _id_ok($id) && eval {
        $self->_send('PUT', "/volumes/$id", { online => JSON::false }, %opts);
        $self->_send('DELETE', "/volumes/$id", undef, %opts);
        1;
    };

    die $self->_msg("the array created the volume as '$got', not '$name'. The"
        . " group transforms new volume names (unique_name_enabled), and this"
        . " plugin can only manage names it chose. "
        . ($cleaned ? "The volume was deleted again."
                    : "It could NOT be deleted again: delete '$got' on the"
                      . " array.")) . "\n";
}

# POST /v1/volumes. Returns the volume row.
#
# opts: pool_id (required), description, iscsi_target_scope ('group' for an
# iSCSI storage, 13.6.3), perfpolicy_id, folder_id.
#
# Never sent: agent_type (an OpenStack value would hand the volume to HPE's
# OpenStack tooling and change its LUN and ACL rules, 13.3), force, reserve,
# thinly_provisioned, limit, warn_level (13.7: the group's defaults are the
# operator's choice). Numbers go in as numbers (lesson 70).
sub volume_create {
    my ($self, $name, $size, %opts) = @_;

    die $self->_msg("creating a volume needs a name") . "\n" unless _plain($name);
    die $self->_msg("creating a volume needs a pool id (nimble-pool)") . "\n"
        unless _id_ok($opts{pool_id});

    my $body = {
        name    => $name,
        size    => $self->_size_mib($size),
        pool_id => $opts{pool_id},
    };
    my $desc = _description($opts{description});
    $body->{description} = $desc if defined $desc;
    $body->{iscsi_target_scope} = $opts{iscsi_target_scope}
        if _plain($opts{iscsi_target_scope});
    for my $key (qw(perfpolicy_id folder_id)) {
        next unless defined $opts{$key};
        die $self->_msg("'$opts{$key}' is not a $key") . "\n" unless _id_ok($opts{$key});
        $body->{$key} = $opts{$key};
    }

    my $r = $self->_send('POST', '/volumes', $body, %opts);
    my $row = $self->_created_object($r, 'volumes', $name, %opts);

    $self->_check_created_name($row, $name, %opts);

    return $row;
}

# DELETE /v1/volumes/<id>. 1 when it is gone, including "was not there".
#
# The array requires the volume and every snapshot of it to be offline
# (13.2.2, Delete). Taking it offline, and putting it back online when the
# delete is refused, is the plugin's sequence (13.7); this only refuses
# loudly, with the reason the array's code gives.
sub volume_delete {
    my ($self, $name, %opts) = @_;

    my $row = $self->volume_get_by_name($name, %opts) or return 1;
    my $id  = $self->_volume_id($row, $name);

    $self->_expect([SM_ENOENT], sub {
        $self->_send('DELETE', "/volumes/$id", undef, %opts);
    });

    return 1;
}

# PVE asks for a new TOTAL size, and so does NimbleOS: size is absolute
# (13.2.2, Update). Never smaller: shrinking needs 'force', which this plugin
# never sends.
sub volume_expand {
    my ($self, $name, $new_size, %opts) = @_;

    my $row = $self->_volume_or_die($name, %opts);
    my $id  = $self->_volume_id($row, $name);

    my $current = $opts{current_size} // $self->volume_size($row);
    die $self->_msg("cannot read the current size of volume '$name'") . "\n"
        unless defined $current;

    my $target = $self->align_size($new_size);
    return 0 if $target <= $current;

    $self->_send('PUT', "/volumes/$id", { size => $self->_size_mib($new_size) }, %opts);

    return 1;
}

sub volume_rename {
    my ($self, $name, $new_name, %opts) = @_;

    die $self->_msg("renaming a volume needs a new name") . "\n" unless _plain($new_name);

    my $row = $self->_volume_or_die($name, %opts);
    my $id  = $self->_volume_id($row, $name);

    $self->_send('PUT', "/volumes/$id", { name => $new_name }, %opts);

    return 1;
}

# Set a volume online (1) or offline (0). Never with 'force': force takes a
# volume with connected initiators offline under them (13.5; cinder always
# sends it, nimble.py:2128, which is exactly what is not copied). A refusal
# with SM_vol_has_connections dies with that code in the message and in
# last_error_codes.
#
# "Already in that state" is not read from the refusal's words (rule 30):
# the volume is read back, and only a volume that IS in the asked state
# counts as done.
sub volume_set_online {
    my ($self, $name, $online, %opts) = @_;

    my $row = $self->_volume_or_die($name, %opts);
    my $id  = $self->_volume_id($row, $name);
    my $want = $online ? 1 : 0;

    my (undef, $refused, $err) = $self->_expect([SM_EALREADY], sub {
        $self->_send('PUT', "/volumes/$id",
            { online => ($want ? JSON::true : JSON::false) }, %opts);
    });
    return 1 unless $refused;

    my $now = $self->volume_get($id, %opts);
    my $state = $now ? _bool($now->{online}) : undef;
    return 1 if defined $state && $state == $want;

    die $err;
}

# ---------------------------------------------------------------------------
# Snapshots
# ---------------------------------------------------------------------------

# Snapshots of ONE volume. The listing is always filtered by volume — the
# snapshots API is documented (by HPE's own tests and a community answer,
# NOT VERIFIED) to need one — and every row is checked to be of that volume
# (rule 38): a row naming another vol_id is dropped, a row that does not say
# is kept.
#
# An empty answer is checked against the volume's own count (num_snaps,
# "live, non-hidden snapshots"): when the volume says it has some, the other
# documented filter (vol_name) is tried, and if that finds none either the
# listing is refused rather than reported as "no snapshots" (rule 26). The
# purge before a delete reads this.
#
# opts: volume => name, or volume_row => the volume's row.
sub snapshot_list {
    my ($self, %opts) = @_;

    my $row  = delete $opts{volume_row};
    my $name = delete $opts{volume};
    $row //= $self->_volume_or_die($name, %opts) if defined $name;
    die $self->_msg("listing snapshots needs a volume") . "\n"
        unless ref($row) eq 'HASH';

    $name //= $row->{name};
    my $vol_id = $self->_volume_id($row, $name // '?');

    my $of_volume = sub {
        my ($rows) = @_;
        return [ grep {
            ref($_) eq 'HASH'
            && !(_plain($_->{vol_id}) && $_->{vol_id} ne $vol_id)
        } @$rows ];
    };

    my $rows = $of_volume->($self->_list('snapshots', { vol_id => $vol_id }, %opts));
    return $rows if @$rows;

    my $count = _uint($row->{num_snaps});
    return $rows unless $count;

    $rows = $of_volume->($self->_list('snapshots', { vol_name => $row->{name} }, %opts))
        if _plain($row->{name});

    die $self->_msg("the array reports $count snapshot(s) of volume '"
        . ($name // $vol_id) . "' but lists none; the snapshot listing is not"
        . " trusted") . "\n" unless @$rows;

    $self->_warn_once('snapshot-filter', "the array's 'vol_id' filter on"
        . " snapshots returned nothing for a volume with snapshots; 'vol_name'"
        . " found them. Please report it.");

    return $rows;
}

sub snapshot_get_by_name {
    my ($self, $volume, $snapshot, %opts) = @_;

    die $self->_msg("looking up a snapshot needs its name") . "\n" unless _plain($snapshot);

    my $row = $opts{volume_row} // $self->volume_get_by_name($volume, %opts);
    return undef unless $row;

    my @hit = grep { _plain($_->{name}) && $_->{name} eq $snapshot }
        @{ $self->snapshot_list(%opts, volume_row => $row) };

    die $self->_msg("volume '$volume' has " . scalar(@hit) . " snapshots named"
        . " '$snapshot'") . "\n" if @hit > 1;

    return $hit[0];
}

# POST /v1/snapshots. Returns { name, id, row, expiry_after_refused }.
#
# online false: a snapshot ACR'd with apply_to 'both' would otherwise appear
# on hosts as a LUN of its own (13.3). It is the documented default and is
# sent anyway.
#
# never_expire sends expiry_after 0. A group with
# autoclean_unmanaged_snapshots_enabled deletes unmanaged snapshots after its
# TTL, and every PVE snapshot is unmanaged (13.7 — the MSA's never-delete,
# again). The 5.2.1.0 Create page does not list the field; an array that
# refuses it with SM_unexpected_arg gets the snapshot without it, and the
# CALLER is told so (expiry_after_refused), because a snapshot that may be
# deleted by the array behind PVE's back is something the operator must hear
# about.
sub snapshot_create {
    my ($self, $volume, $snapshot, %opts) = @_;

    die $self->_msg("creating a snapshot needs a name") . "\n" unless _plain($snapshot);

    my $row = $self->_volume_or_die($volume, %opts);
    my $vol_id = $self->_volume_id($row, $volume);

    my $body = { name => $snapshot, vol_id => $vol_id, online => JSON::false };
    my $desc = _description($opts{description});
    $body->{description} = $desc if defined $desc;

    my $refused_expiry = 0;
    my $r;

    if ($opts{never_expire}) {
        my ($res, $refused, $err) = $self->_expect([SM_UNEXPECTED_ARG], sub {
            $self->_send('POST', '/snapshots', { %$body, expiry_after => 0 }, %opts);
        });
        if ($refused) {
            # A 400 for an argument the array does not know: refused at
            # validation, nothing was created, so the second request is a
            # different request, not a repeat of one that may have run.
            $refused_expiry = 1;
            $r = $self->_send('POST', '/snapshots', $body, %opts);
        } else {
            $r = $res;
        }
    } else {
        $r = $self->_send('POST', '/snapshots', $body, %opts);
    }

    my $snap = _object_of($r);
    if (!$snap && $r->{job} && _id_ok($r->{job}{object_id})) {
        $snap = $self->_get_by_id('snapshots', $r->{job}{object_id}, %opts);
    }
    $snap //= $self->snapshot_get_by_name($volume, $snapshot, %opts, volume_row => $row);

    return {
        name                 => $snapshot,
        id                   => (ref($snap) eq 'HASH' ? $snap->{id} : undef),
        row                  => $snap,
        expiry_after_refused => $refused_expiry,
    };
}

# DELETE /v1/snapshots/<id>, for a snapshot found through its volume. 1 when
# it is gone, including "was not there". A snapshot a clone was made from is
# refused by the array (SM_snap_has_clone) and the refusal is reported.
sub snapshot_delete {
    my ($self, $volume, $snapshot, %opts) = @_;

    my $snap = $self->snapshot_get_by_name($volume, $snapshot, %opts) or return 1;
    my $id = $snap->{id};
    die $self->_msg("the array's row for snapshot '$snapshot' carries no usable"
        . " id") . "\n" unless _id_ok($id);

    $self->_expect([SM_ENOENT], sub {
        $self->_send('DELETE', "/snapshots/$id", undef, %opts);
    });

    return 1;
}

# POST /v1/volumes/<id>/actions/restore {id, base_snap_id}.
#
# Only the restore. The volume has to be offline first and online again
# after (13.5): set_online is the plugin's to sequence, because it alone knows
# whether the hosts were disconnected. An online volume is refused with
# SM_err_vol_not_offline_on_restore, SM_vol_not_offline_on_restore (HPE's own
# test spells it so, 13.5) or, on older NimbleOS, SM_ebusy.
sub snapshot_rollback {
    my ($self, $volume, $snapshot, %opts) = @_;

    my $row = $self->_volume_or_die($volume, %opts);
    my $vol_id = $self->_volume_id($row, $volume);

    my $snap = $self->snapshot_get_by_name($volume, $snapshot, %opts, volume_row => $row)
        or die $self->_msg("snapshot '$snapshot' of volume '$volume' does not"
            . " exist on the array") . "\n";
    die $self->_msg("the array's row for snapshot '$snapshot' carries no usable"
        . " id") . "\n" unless _id_ok($snap->{id});

    $self->_send('POST', "/volumes/$vol_id/actions/restore",
        { id => $vol_id, base_snap_id => $snap->{id} }, %opts);

    return 1;
}

# A new volume from a snapshot: POST /v1/volumes {name, clone: true,
# base_snap_id, inherit_acl: false}. Returns { row, inherit_acl_refused }.
#
# A clone INHERITS its parent's access control records ("Clones inherit
# their parent's records", volumes Create), so without inherit_acl false a
# linked clone is mapped to every host its template was mapped to the moment
# it exists (13.3). An older NimbleOS that does not know the argument refuses
# it with SM_unexpected_arg; then the clone is made without it and the CALLER
# removes what it inherited (volume_remove_mappings) — the clone is the
# object it just created. NOT VERIFIED (13.9 question 6).
#
# The size comes from the snapshot and cannot be given; grow it afterwards.
sub volume_clone {
    my ($self, $volume, $snapshot, $target, %opts) = @_;

    die $self->_msg("a clone needs a name") . "\n" unless _plain($target);

    my $snap = $self->snapshot_get_by_name($volume, $snapshot, %opts)
        or die $self->_msg("snapshot '$snapshot' of volume '$volume' does not"
            . " exist on the array") . "\n";
    die $self->_msg("the array's row for snapshot '$snapshot' carries no usable"
        . " id") . "\n" unless _id_ok($snap->{id});

    my $body = { name => $target, clone => JSON::true, base_snap_id => $snap->{id} };
    my $desc = _description($opts{description});
    $body->{description} = $desc if defined $desc;

    my ($r, $refused) = $self->_expect([SM_UNEXPECTED_ARG], sub {
        $self->_send('POST', '/volumes', { %$body, inherit_acl => JSON::false }, %opts);
    });
    if ($refused) {
        $r = $self->_send('POST', '/volumes', $body, %opts);
    }

    my $row = $self->_created_object($r, 'volumes', $target, %opts);
    $self->_check_created_name($row, $target, %opts);

    return { row => $row, inherit_acl_refused => ($refused ? 1 : 0) };
}

# ---------------------------------------------------------------------------
# Initiator groups ("hosts")
# ---------------------------------------------------------------------------

# A WWPN as 16 lower-case hex digits without separators, or undef. Both
# sides of every comparison go through this (rule 37): the array reports
# 'aa:bb:...', the host's sysfs '0xaabb...'.
sub normalize_wwpn {
    my ($class, $wwpn) = @_;

    return undef unless defined $wwpn && !ref($wwpn);
    my $w = lc($wwpn);
    $w =~ s/^\s+|\s+\z//g;
    $w =~ s/^0x//;
    $w =~ s/[:\-]//g;

    return $w =~ /\A[0-9a-f]{16}\z/ ? $w : undef;
}

# The form the array documents for a WWPN: 'aa:bb:cc:dd:ee:ff:00:11'.
sub format_wwpn {
    my ($class, $wwpn) = @_;

    my $w = $class->normalize_wwpn($wwpn) // return undef;

    return join(':', $w =~ /(..)/g);
}

sub host_list {
    my ($self, %opts) = @_;
    return $self->_list('initiator_groups', {}, %opts);
}

sub host_name {
    my ($self, $row) = @_;
    return (ref($row) eq 'HASH' && _plain($row->{name})) ? $row->{name} : undef;
}

sub host_get_by_name {
    my ($self, $name, %opts) = @_;
    return undef unless _plain($name);
    return $self->_find_by_name('initiator_groups', $name, %opts);
}

# Does the igroup row contain this initiator? An IQN compared without
# regard to case (RFC 3720 makes them case-insensitive); a WWPN normalised on
# both sides.
sub host_has_initiator {
    my ($self, $row, $initiator) = @_;

    return 0 unless ref($row) eq 'HASH' && _plain($initiator);

    my $wwpn = $self->normalize_wwpn($initiator);

    for my $i (ref($row->{iscsi_initiators}) eq 'ARRAY' ? @{ $row->{iscsi_initiators} } : ()) {
        next unless ref($i) eq 'HASH' && _plain($i->{iqn});
        return 1 if lc($i->{iqn}) eq lc($initiator);
    }
    for my $i (ref($row->{fc_initiators}) eq 'ARRAY' ? @{ $row->{fc_initiators} } : ()) {
        next unless ref($i) eq 'HASH';
        my $have = $self->normalize_wwpn($i->{wwpn});
        return 1 if defined $wwpn && defined $have && $have eq $wwpn;
    }

    return 0;
}

sub _protocol {
    my ($self, $proto) = @_;

    my $p = _plain($proto) ? lc($proto) : '';
    die $self->_msg("access protocol '" . ($proto // '') . "' is neither"
        . " 'iscsi' nor 'fc'") . "\n" unless $p eq 'iscsi' || $p eq 'fc';

    return $p;
}

# The body of POST /v1/initiators. The group id is checked BEFORE anything is
# built: an initiator that belongs to no group is not what this plugin wants
# to create, and the request is never sent without one.
#
# iSCSI: iqn and a label (required; the IQN itself, as cinder does — its
# length and character rules are 13.9 question 10). Never ip_address: with
# one, the array authenticates by IQN AND address. FC: the WWPN in the
# documented colon form, never an alias (aliases are group-unique,
# SM_conflicting_initiator_alias).
sub _initiator_body {
    my ($self, $proto, $group_id, $initiator, %opts) = @_;

    die $self->_msg("refusing to add initiator '" . ($initiator // '') . "'"
        . " without an initiator group id") . "\n" unless _id_ok($group_id);

    if ($proto eq 'iscsi') {
        die $self->_msg("'" . ($initiator // '') . "' is not an iSCSI name")
            . "\n" unless _plain($initiator) && $initiator =~ /\A(?:iqn|eui|naa)\.\S+\z/i;
        return {
            access_protocol    => 'iscsi',
            initiator_group_id => $group_id,
            label              => $opts{label} // $initiator,
            iqn                => $initiator,
        };
    }

    my $wwpn = $self->format_wwpn($initiator)
        // die $self->_msg("'" . ($initiator // '') . "' is not a WWPN") . "\n";

    return {
        access_protocol    => 'fc',
        initiator_group_id => $group_id,
        wwpn               => $wwpn,
    };
}

# Add the initiators the igroup does not have yet. Returns 1.
#
# A refusal that may mean "already there" (SM_duplicate_initiator,
# SM_eexist) is not taken at its word — the same refusal is what an
# initiator that belongs to ANOTHER igroup produces, and reading it as
# success would map this node's disks to a group that is not this node
# (rule 30). The igroup is read back; only if every initiator is in THIS
# igroup is it success.
sub host_add_initiators {
    my ($self, $host, $initiators, %opts) = @_;

    return 1 unless ref($initiators) eq 'ARRAY' && @$initiators;

    my $row = ref($host) eq 'HASH' ? $host : $self->host_get_by_name($host, %opts);
    die $self->_msg("initiator group '" . ($host // '') . "' does not exist on"
        . " the array") . "\n" unless $row;

    my $name = $row->{name} // '?';
    my $proto = $self->_protocol(_plain($row->{access_protocol})
        ? $row->{access_protocol} : $opts{protocol});

    my @missing = grep { !$self->host_has_initiator($row, $_) } @$initiators;
    return 1 unless @missing;

    for my $initiator (@missing) {
        my $body = $self->_initiator_body($proto, $row->{id}, $initiator, %opts);
        my (undef, $refused, $err) = $self->_expect([SM_DUP_INITIATOR, SM_EEXIST], sub {
            $self->_send('POST', '/initiators', $body, %opts);
        });
        next unless $refused;

        my $now = $self->host_get_by_name($name, %opts);
        next if $now && $self->host_has_initiator($now, $initiator);

        chomp $err;
        die "$err\n  Initiator '$initiator' is already registered in another"
          . " initiator group on the array. Remove it there, or use that"
          . " group.\n";
    }

    return 1;
}

# POST /v1/initiator_groups, then each initiator (older NimbleOS refuses
# fc_initiators in the create itself; cinder e73ae91). No target_subnets: an
# igroup restricted to subnets is the operator's design, not this plugin's.
# Returns the igroup row as read back.
sub host_create {
    my ($self, $name, $initiators, %opts) = @_;

    die $self->_msg("creating an initiator group needs a name") . "\n" unless _plain($name);
    die $self->_msg("creating an initiator group needs at least one initiator")
        . "\n" unless ref($initiators) eq 'ARRAY' && @$initiators;

    my $proto = $self->_protocol($opts{protocol});

    my $body = { name => $name, access_protocol => $proto };
    my $desc = _description($opts{description});
    $body->{description} = $desc if defined $desc;

    my $r = $self->_send('POST', '/initiator_groups', $body, %opts);
    my $row = $self->_created_object($r, 'initiator_groups', $name, %opts);

    $self->host_add_initiators($row, $initiators, %opts, protocol => $proto);

    return $self->host_get_by_name($name, %opts) // $row;
}

# 1 when created, 0 when the array refused because the name is taken
# (SM_eexist); anything else dies.
sub host_create_or_exists {
    my ($self, $name, $initiators, %opts) = @_;

    my (undef, $refused) = $self->_expect([SM_EEXIST], sub {
        $self->host_create($name, $initiators, %opts);
    });

    return $refused ? 0 : 1;
}

# ---------------------------------------------------------------------------
# Access control records ("mappings")
# ---------------------------------------------------------------------------

# ACRs of one volume, checked to be of that volume (rule 38).
sub acr_list {
    my ($self, %opts) = @_;

    my $vol_id = delete $opts{vol_id};
    die $self->_msg("listing access control records needs a volume id") . "\n"
        unless _id_ok($vol_id);

    return [ grep {
        ref($_) eq 'HASH' && !(_plain($_->{vol_id}) && $_->{vol_id} ne $vol_id)
    } @{ $self->_list('access_control_records', { vol_id => $vol_id }, %opts) } ];
}

# DELETE /v1/access_control_records/<id>. 1 when it is gone; SM_enoent is
# "already gone" (cinder remove_acl).
sub acr_delete {
    my ($self, $id, %opts) = @_;

    die $self->_msg("'" . ($id // '') . "' is not an access control record id")
        . "\n" unless _id_ok($id);

    $self->_expect([SM_ENOENT], sub {
        $self->_send('DELETE', "/access_control_records/$id", undef, %opts);
    });

    return 1;
}

# The mappings of one volume, in the shape MSA::API::volume_mappings gives:
# [ { host, target, names, lun, ... } ]. 'host' is the igroup name, 'target'
# the ACR id (what volume_unmap deletes). A record with no igroup — one that
# grants EVERY initiator, which this plugin never creates — is listed with
# 'everyone' set so that a delete still removes it.
#
# An empty ACR listing is checked against the volume row's own
# access_control_records (volumes.md): if the volume says it has some, those
# are used and the log says so once (rule 26).
sub volume_mappings {
    my ($self, $volume, %opts) = @_;

    my $row = delete($opts{volume_row}) // $self->volume_get_by_name($volume, %opts);
    return [] unless $row;
    my $vol_id = $self->_volume_id($row, $volume);

    my $acrs = $self->acr_list(%opts, vol_id => $vol_id);

    if (!@$acrs && ref($row->{access_control_records}) eq 'ARRAY') {
        my @own = grep { ref($_) eq 'HASH' } @{ $row->{access_control_records} };
        if (@own) {
            $self->_warn_once('acr-filter', "the array's access control"
                . " record listing returned nothing for a volume whose own row"
                . " lists " . scalar(@own) . "; using the volume's. Please"
                . " report it.");
            $acrs = \@own;
        }
    }

    my @out;
    for my $acr (@$acrs) {
        my $gname = _plain($acr->{initiator_group_name}) ? $acr->{initiator_group_name} : undef;
        my $gid   = _id_ok($acr->{initiator_group_id})    ? $acr->{initiator_group_id}   : undef;

        push @out, {
            id        => $acr->{id},
            target    => (_id_ok($acr->{id}) ? $acr->{id} : undef),
            host      => $gname // $gid,
            igroup_id => $gid,
            names     => [ grep { defined } $gname, $gid ],
            lun       => _uint($acr->{lun}),
            apply_to  => (_plain($acr->{apply_to}) ? $acr->{apply_to} : undef),
            snapshot  => (_plain($acr->{snap_id}) ? 1 : 0),
            everyone  => (defined($gname) || defined($gid)) ? 0 : 1,
        };
    }

    return \@out;
}

sub is_mapped_to_any {
    my ($self, $volume, $identities, %opts) = @_;

    return 0 unless ref($identities) eq 'ARRAY' && @$identities;

    my %want = map { lc($_) => 1 } grep { _plain($_) } @$identities;

    for my $m (@{ $self->volume_mappings($volume, %opts) }) {
        next if $m->{snapshot};
        for my $name (@{ $m->{names} }) {
            return 1 if $want{ lc($name) };
        }
    }

    return 0;
}

sub is_mapped {
    my ($self, $volume, $host, %opts) = @_;
    return $self->is_mapped_to_any($volume, [$host], %opts);
}

# The body of POST /v1/access_control_records, built so that it CANNOT go
# out without an igroup (the audit checklist's "either A or B" rule): the
# array's default for a missing or empty initiator_group_id is "allows any
# initiators" (13.7, ACR Create). apply_to is always 'volume': the default,
# 'both', also exposes every online snapshot as a LUN of its own (13.3). No
# 'lun': the array chooses.
sub _acr_body {
    my ($self, $vol_id, $group_id) = @_;

    die $self->_msg("refusing to create an access control record without an"
        . " initiator group: the array would grant the volume to EVERY"
        . " initiator") . "\n" unless _id_ok($group_id);
    die $self->_msg("refusing to create an access control record without a"
        . " volume id") . "\n" unless _id_ok($vol_id);

    return {
        vol_id             => $vol_id,
        initiator_group_id => $group_id,
        apply_to           => 'volume',
    };
}

# Map a volume to an igroup. Returns the LUN the array chose (undef if it
# did not report one).
#
# opts: protocol — the igroup must have this access_protocol
#       (SM_multi_protocol_access_not_supported otherwise, 13.7);
#       require_group_scope — refuse a volume whose iscsi_target_scope is not
#       'group' (13.6.3: this plugin supports the Group Scoped Target only).
#
# Already mapped (SM_eexist, SM_ealready) is checked by reading the volume's
# mappings, not taken from the refusal (rule 30).
sub volume_map {
    my ($self, $volume, $host, %opts) = @_;

    my $row = $self->_volume_or_die($volume, %opts);
    my $vol_id = $self->_volume_id($row, $volume);

    my $group = $self->host_get_by_name($host, %opts)
        or die $self->_msg("initiator group '" . ($host // '') . "' does not exist"
            . " on the array") . "\n";

    if (defined $opts{protocol}) {
        my $want = $self->_protocol($opts{protocol});
        my $have = _plain($group->{access_protocol}) ? lc($group->{access_protocol}) : '';
        die $self->_msg("initiator group '$host' is for '"
            . ($have || 'an unreported protocol') . "', this storage for"
            . " '$want'") . "\n" unless $have eq $want;
    }

    if ($opts{require_group_scope}) {
        my $scope = _plain($row->{iscsi_target_scope}) ? lc($row->{iscsi_target_scope}) : '';
        die $self->_msg("volume '$volume' is exported under a volume-scoped"
            . " iSCSI target ('" . ($scope || 'not reported') . "'); this"
            . " plugin supports the group-scoped target only") . "\n"
            unless $scope eq 'group';
    }

    my $body = $self->_acr_body($vol_id, $group->{id});

    my ($r, $refused, $err) = $self->_expect([SM_EEXIST, SM_EALREADY], sub {
        $self->_send('POST', '/access_control_records', $body, %opts);
    });

    my $acr = $r ? _object_of($r) : undef;
    return _uint($acr->{lun}) if $acr && defined _uint($acr->{lun});

    for my $m (@{ $self->volume_mappings($volume, %opts, volume_row => $row) }) {
        next if $m->{snapshot};
        next unless grep { $_ eq $group->{name} || $_ eq $group->{id} } @{ $m->{names} };
        return $m->{lun};
    }

    die $err if $refused;
    return undef;
}

# Remove a volume's mapping to one igroup: every ACR of the volume that
# names it, or exactly the ACR 'target' names — which must be one of THIS
# volume's (volume_mappings), or nothing is deleted.
sub volume_unmap {
    my ($self, $volume, $host, %opts) = @_;

    my $target = delete $opts{target};
    my $row = $self->volume_get_by_name($volume, %opts) or return 1;

    my $mappings = $self->volume_mappings($volume, %opts, volume_row => $row);

    my @ids;
    if (defined $target) {
        die $self->_msg("refusing to delete access control record '$target':"
            . " it is not one of volume '$volume'") . "\n"
            unless grep { defined $_->{target} && $_->{target} eq $target } @$mappings;
        @ids = ($target);
    } else {
        die $self->_msg("unmapping needs an initiator group") . "\n" unless _plain($host);
        @ids = map { $_->{target} }
               grep { defined $_->{target}
                      && grep { lc($_) eq lc($host) } @{ $_->{names} } } @$mappings;
    }

    $self->acr_delete($_, %opts) for @ids;

    return 1;
}

# Every ACR on a volume, whoever made it: before a delete (rule 12, "unmap
# from every host"), and after a clone that may have inherited its parent's
# (volume_clone). Returns how many were removed.
sub volume_remove_mappings {
    my ($self, $volume, %opts) = @_;

    my $row = $self->volume_get_by_name($volume, %opts) or return 0;

    my @ids = grep { defined } map { $_->{target} }
        @{ $self->volume_mappings($volume, %opts, volume_row => $row) };

    $self->acr_delete($_, %opts) for @ids;

    return scalar(@ids);
}

# ---------------------------------------------------------------------------
# Transport
# ---------------------------------------------------------------------------

sub _ip_ok {
    my ($ip) = @_;
    return 0 unless _plain($ip);
    return 0 if $ip eq '0.0.0.0' || $ip eq '::';
    return 1 if $ip =~ /\A\d{1,3}(?:\.\d{1,3}){3}\z/;
    return 1 if $ip =~ /:/ && $ip =~ /\A[0-9A-Fa-f:.]+\z/;
    return 0;
}

# Can this subnet carry iSCSI? 'type' is 'mgmt', 'data' or 'mgmt,data'
# (subnets.md); 'allow_iscsi' says it directly. Either is enough; neither is
# "not known", and an address on a subnet nobody vouched for is not offered.
sub _subnet_is_data {
    my ($subnet) = @_;

    my $allow = _bool($subnet->{allow_iscsi});
    return 1 if $allow;

    my $type = _plain($subnet->{type}) ? lc($subnet->{type}) : '';
    return 1 if $type =~ /(?:\A|,)\s*data\s*(?:,|\z)/;

    return 0;
}

# [ { portal => 'ip:3260', iqn => <group target> }, ... ]
#
# Group Scoped Target only (13.6.3): the target is the group's
# group_target_name, the addresses are the data IPs of the ACTIVE network
# configuration's arrays (array_list[].nic_list[].data_ip), on subnets that
# carry iSCSI, optionally one subnet label (opts subnet; cinder's
# nimble_subnet_label). The discovery IP is not used: with automatic
# connection method on, a connection to it is redirected (13.9 question 16).
#
# opts settings: group_settings() the caller already holds. activate_storage
# runs every ~10s on every node (rule 19) and its ping has just read the
# group; reading it again here was one GET per poll per node for nothing.
sub iscsi_portals {
    my ($self, %opts) = @_;

    my $label = delete $opts{subnet};
    my $held  = delete $opts{settings};

    my $s = ref($held) eq 'HASH' ? $held : $self->group_settings(%opts);
    die $self->_msg("the group does not have the group-scoped iSCSI target"
        . " enabled (group_target_enabled). This plugin supports only that"
        . " mode; enabling it is a group-wide decision for the array's"
        . " operator.") . "\n" unless $s->{group_target_enabled};
    die $self->_msg("the group reports no group target name") . "\n"
        unless defined $s->{group_target_name};
    my $iqn = $s->{group_target_name};

    my $configs = $self->_list('network_configs', { role => 'active' }, %opts);

    my (%portal, @order, @skipped);
    for my $cfg (@$configs) {
        next if _plain($cfg->{role}) && lc($cfg->{role}) ne 'active';

        my %subnet;
        for my $sn (ref($cfg->{subnet_list}) eq 'ARRAY' ? @{ $cfg->{subnet_list} } : ()) {
            next unless ref($sn) eq 'HASH' && _plain($sn->{label});
            $subnet{ $sn->{label} } = $sn;
        }

        for my $array (ref($cfg->{array_list}) eq 'ARRAY' ? @{ $cfg->{array_list} } : ()) {
            next unless ref($array) eq 'HASH' && ref($array->{nic_list}) eq 'ARRAY';
            for my $nic (@{ $array->{nic_list} }) {
                next unless ref($nic) eq 'HASH' && _ip_ok($nic->{data_ip});
                my $ip = $nic->{data_ip};
                my $sl = _plain($nic->{subnet_label}) ? $nic->{subnet_label} : undef;

                next if defined $label && !(defined $sl && $sl eq $label);

                my $sn = defined $sl ? $subnet{$sl} : undef;
                unless ($sn && _subnet_is_data($sn)) {
                    push @skipped, $ip;
                    next;
                }

                my $host = $ip =~ /:/ ? "[$ip]" : $ip;
                my $p = "$host:3260";
                push @order, $p unless $portal{$p}++;
            }
        }
    }

    $self->_warn_once('portal-skipped', "not using " . scalar(@skipped)
        . " data address(es) whose subnet the array does not report as"
        . " carrying iSCSI: " . join(', ', @skipped)) if @skipped;

    return [ map { { portal => $_, iqn => $iqn } } @order ];
}

sub fc_ports {
    my ($self, %opts) = @_;
    return $self->_list('fibre_channel_interfaces', {}, %opts);
}

# The array's online FC target ports, as normalised WWPNs. Every array of
# the group: a pool may span several (13.6.4).
sub fc_target_wwpns {
    my ($self, %opts) = @_;

    my %seen;
    return [ grep { !$seen{$_}++ }
             map  { $self->normalize_wwpn($_->{wwpn}) // () }
             grep { ref($_) eq 'HASH' && _bool($_->{online}) }
             @{ $self->fc_ports(%opts) } ];
}

1;

__END__

=head1 NAME

PVE::Storage::Custom::HPE::Nimble::API - HPE Nimble Storage / HPE Alletra
5000 and 6000 (NimbleOS) REST client

=head1 DESCRIPTION

JSON REST on port 5392, token authentication. Objects are addressed by id;
the public methods take names and look the id up each time.

=over 4

=item * Every POST, PUT and DELETE is sent once. A 401 is answered by one
fresh login and one resend; a second 401 is final and is not reported as an
expired session.

=item * Expected refusals are recognised by the array's message codes,
collected from every message, never by the text.

=item * A 202 is followed to its job, and a finished job is a success only
when its result is C<succeeded>.

=item * A lookup returns undef only when the array positively has no such
object; a name filter is checked locally and an empty answer is confirmed
without the filter.

=back

=head1 STATUS

Written from HPE's NimbleOS REST API Reference, HPE's SDKs and the Cinder
driver; nothing has run against an array. See the development specification,
chapter 13.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut

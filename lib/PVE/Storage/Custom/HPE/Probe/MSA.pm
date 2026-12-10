package PVE::Storage::Custom::HPE::Probe::MSA;

# The MSA client, unable to send anything but a read.
#
# pve-hpe-api-probe runs the plugin's own client against a production array
# whose owner agreed to a read-only look. "Read-only" is a property of the
# requests, so it is enforced where the requests are made: every one passes
# through _request, and this one refuses before the transport sees it.
# Calling a write method on this object - volume_delete, volume_map - dies
# with nothing sent (t/27-probe.t calls them to prove it).
#
# On the MSA the HTTP method says nothing (lesson 1: every command is a GET),
# so the PATH decides: a 'show' command, the login, and the logout of the
# session this client holds.
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use MIME::Base64 qw(encode_base64);

use parent 'PVE::Storage::Custom::HPE::MSA::API';

sub _request {
    my ($self, $method, $endpoint, $data, %opts) = @_;

    my ($path) = split /\?/, ($endpoint // ''), 2;

    my $ok = ($method // '') eq 'GET' && $path !~ m{/\.\.?(?:/|\z)} && (
        $path =~ m{\A/show/[^/]}
        || ($opts{no_auth} && $path =~ m{\A/login(?:/[0-9a-f]{64})?\z})
        || ($self->{_logging_out} && $path eq '/exit')
    );

    die "pve-hpe-api-probe is read-only: refusing to send "
        . ($method // '?') . " $path\n" unless $ok;

    return $self->SUPER::_request($method, $endpoint, $data, %opts);
}

# Everything that would let someone else act as this account: the session
# key, and both login forms - the hash is password-equivalent, and the
# transport's own error text carries it ("GET /login/<hash> failed").
sub _mark_session {
    my ($self, $session) = @_;

    $self->{_probe_secrets}{ $session->{key} } = 1
        if ref($session) eq 'HASH' && defined $session->{key} && length $session->{key};

    return $self->SUPER::_mark_session($session);
}

sub probe_secrets {
    my ($self) = @_;

    my %s = %{ $self->{_probe_secrets} // {} };
    my $user = $self->{username} // '';
    my $pass = $self->{password} // '';
    if (length $pass) {
        $s{$pass} = 1;
        $s{ sha256_hex("${user}_$pass") } = 1;
        $s{ encode_base64("$user:$pass", '') } = 1;
    }

    return [ grep { length } keys %s ];
}

1;

package PVE::Storage::Custom::HPE::Probe::Nimble;

# The Nimble client, unable to send anything but a read.
#
# See Probe/MSA.pm for why this lives in _request. NimbleOS is REST, so a GET
# reads; the only other requests allowed are the login (POST /v1/tokens) and
# the logout of the token this client holds (DELETE /v1/tokens/<its id>).
# Every write method of the API - volume_delete, acr_delete, volume_set_online
# - dies here with nothing sent (t/27-probe.t).
#
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

use parent 'PVE::Storage::Custom::HPE::Nimble::API';

sub _request {
    my ($self, $method, $endpoint, $data, %opts) = @_;

    my ($path) = split /\?/, ($endpoint // ''), 2;
    $method //= '?';

    my $sid = ref($self->{_session}) eq 'HASH' ? $self->{_session}{id} : undef;

    my $ok = $path =~ m{\A/} && $path !~ m{/\.\.?(?:/|\z)} && (
        $method eq 'GET'
        || ($method eq 'POST' && $opts{no_auth} && $path eq '/tokens')
        || ($method eq 'DELETE' && $self->{_logging_out}
            && defined $sid && $path eq "/tokens/$sid")
    );

    die "pve-hpe-api-probe is read-only: refusing to send $method $path\n"
        unless $ok;

    return $self->SUPER::_request($method, $endpoint, $data, %opts);
}

# GET /versions sits beside /v1, not under it.
sub base_path {
    my ($self) = @_;
    return '' if ref($self) && $self->{_probe_root};
    return $self->SUPER::base_path();
}

sub _mark_session {
    my ($self, $session) = @_;

    $self->{_probe_secrets}{ $session->{token} } = 1
        if ref($session) eq 'HASH' && defined $session->{token} && length $session->{token};

    return $self->SUPER::_mark_session($session);
}

sub probe_secrets {
    my ($self) = @_;

    my %s = %{ $self->{_probe_secrets} // {} };
    $s{ $self->{password} } = 1 if defined $self->{password} && length $self->{password};

    return [ grep { length } keys %s ];
}

1;

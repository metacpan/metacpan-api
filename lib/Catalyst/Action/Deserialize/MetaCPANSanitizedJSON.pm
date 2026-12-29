package Catalyst::Action::Deserialize::MetaCPANSanitizedJSON;

use Moose;
use namespace::autoclean;
use Try::Tiny qw( catch try );

extends 'Catalyst::Action::Deserialize::JSON';

# The body is only decoded here. The search action checks what it holds
# before passing it on: see MetaCPAN::Server::Controller.
around execute => sub {
    my ( $orig, $self, $controller, $c ) = @_;
    my $result;

    try {
        $result = $self->$orig( $controller, $c );
    }
    catch {

        # this will return a 400 (text) through Catalyst::Action::Deserialize
        $result = $_[0];
    };

    return $result;
};

__PACKAGE__->meta->make_immutable;

1;

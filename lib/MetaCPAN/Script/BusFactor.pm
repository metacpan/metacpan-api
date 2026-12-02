package MetaCPAN::Script::BusFactor;

use Moose;
use namespace::autoclean;

use Log::Contextual qw( :log );
use MetaCPAN::Types qw( Uri );

with 'MetaCPAN::Role::Script', 'MooseX::Getopt';

# A separate with, so Role::Script's ua, es and handle_error satisfy its
# requires
with 'MetaCPAN::Script::Role::DistributionFeed';

has bus_factor_url => (
    is       => 'ro',
    isa      => Uri,
    coerce   => 1,
    required => 1,
    default  =>
        'https://metacpan.github.io/metacpan-bus-factor/bus_factor.json.gz',
);

my $FEED_SCHEMA = {
    type                 => 'object',
    additionalProperties => {
        type       => 'object',
        properties => { bus_factor => { type => 'integer', minimum => 0 } },
    },
};

sub run {
    my $self = shift;
    my $data = $self->retrieve_bus_factor_data;
    $self->index_bus_factor_data($data);

    return 1;
}

sub index_bus_factor_data {
    my ( $self, $data ) = @_;

    $self->check_feed( 'Bus factor', $data, $FEED_SCHEMA );

    my @dists = sort keys %{$data};
    log_info { scalar(@dists) . ' distributions decoded' };

    # The schema already rejects null, so this only drops missing keys
    my @with_bus_factor = grep { defined $data->{$_}{bus_factor} } @dists;
    log_info {
        ( @dists - @with_bus_factor )
            . ' distributions without bus_factor skipped'
    };

    # die_always: an empty or reshaped feed must not look like success
    $self->handle_error( 'Bus factor feed has no bus_factor entries', 1 )
        unless @with_bus_factor;

    $self->update_distributions(
        'Bus factor',
        {
            map {
                $_ => { river => { bus_factor => $data->{$_}{bus_factor} } }
            } @with_bus_factor
        }
    );
}

sub retrieve_bus_factor_data {
    my $self = shift;
    return $self->fetch_feed( 'Bus factor', $self->bus_factor_url );
}

__PACKAGE__->meta->make_immutable;

1;

=pod

=head1 SYNOPSIS

 # bin/metacpan bus_factor

=head1 DESCRIPTION

Retrieves the CPAN bus factor data from its source and
updates our ES information.

The bus factor for a distribution is taken from the feed's C<bus_factor>
field.

The feed is rejected if it, or its decompressed content, exceeds
C<--max_feed_size> bytes.

Only distributions already in the index are updated; names that are not
are skipped and counted. Entries without a C<bus_factor> are skipped.

The run fails, writing nothing, if the feed is not valid JSON, is not a JSON
object of JSON objects, has a C<bus_factor> that is not a non-negative
integer, or has no C<bus_factor> entries. A null C<bus_factor> fails the run
too: the upstream generator always writes an integer, so null means a broken
feed. It also fails on a non-2xx response, a truncated download or an
unsupported C<Content-Encoding>. The run also fails if any update fails, or
if no indexed distribution matched; updates that succeeded remain written.
Update counts are logged.

This can then be accessed here:

http://fastapi.metacpan.org/v1/distribution/Moose
http://fastapi.metacpan.org/v1/distribution/HTTP-BrowserDetect

=cut

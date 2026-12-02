package MetaCPAN::Script::River;

use Moose;
use namespace::autoclean;

use MetaCPAN::Types qw( Uri );
use MetaCPAN::Util  qw( false );

with 'MetaCPAN::Role::Script', 'MooseX::Getopt';

# A separate with, so Role::Script's ua, es and handle_error satisfy its
# requires
with 'MetaCPAN::Script::Role::DistributionFeed';

has river_url => (
    is       => 'ro',
    isa      => Uri,
    coerce   => 1,
    required => 1,
    default  => 'https://metacpan.github.io/metacpan-river/river.json.gz',
);

# The upstream generator writes exactly these three counts, and the summary
# is stored whole, so anything else means a broken feed
my $COUNT       = { type => 'integer', minimum => 0 };
my $FEED_SCHEMA = {
    type                 => 'object',
    additionalProperties => {
        type       => 'object',
        properties => {
            total     => $COUNT,
            immediate => $COUNT,
            bucket    => $COUNT,
        },
        required             => [qw( total immediate bucket )],
        additionalProperties => false,
    },
};

sub run {
    my $self = shift;
    $self->index_river_summaries(
        $self->fetch_feed( 'River', $self->river_url ) );

    return 1;
}

sub index_river_summaries {
    my ( $self, $summaries ) = @_;

    $self->check_feed( 'River', $summaries, $FEED_SCHEMA );

    # die_always: an empty feed must not look like success
    $self->handle_error( 'River feed has no entries', 1 )
        unless %{$summaries};

    $self->update_distributions( 'River',
        { map { $_ => { river => $summaries->{$_} } } keys %{$summaries} } );
}

__PACKAGE__->meta->make_immutable;

1;

=pod

=head1 SYNOPSIS

 # bin/metacpan river

=head1 DESCRIPTION

Retrieves the CPAN river data from its source and
updates our ES information.

The feed is rejected if it, or its decompressed content, exceeds
C<--max_feed_size> bytes.

Only distributions already in the index are updated; names that are not
are skipped and counted.

The run fails, writing nothing, if the feed is not valid JSON, is empty, or
is not a JSON object whose entries each hold exactly the non-negative
integers C<total>, C<immediate> and C<bucket>. It also fails on a non-2xx
response, a truncated download or an unsupported C<Content-Encoding>. The
run also fails if any update fails, or if no indexed distribution matched;
updates that succeeded remain written. Update counts are logged.

This can then be accessed here:

http://fastapi.metacpan.org/v1/distribution/Moose
http://fastapi.metacpan.org/v1/distribution/HTTP-BrowserDetect

=cut

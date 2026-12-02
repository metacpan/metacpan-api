package MetaCPAN::Script::BusFactor;

use Moose;
use namespace::autoclean;

use Cpanel::JSON::XS     qw( decode_json );
use JSON::Schema::Modern ();
use Log::Contextual      qw( :log :dlog );
use MetaCPAN::ESConfig   qw( es_doc_path );
use MetaCPAN::Types      qw( Int Uri );
use Try::Tiny            qw( catch try );

with 'MetaCPAN::Role::Script', 'MooseX::Getopt';

has bus_factor_url => (
    is       => 'ro',
    isa      => Uri,
    coerce   => 1,
    required => 1,
    default  =>
        'https://metacpan.github.io/metacpan-bus-factor/bus_factor.json.gz',
);

# Real feed is ~1.3MB gzipped: generous headroom that still bounds input size
has max_feed_size => (
    is      => 'ro',
    isa     => Int,
    default => 200 * 1024 * 1024,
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

    # Checked before any write so a reshaped feed changes nothing;
    # short_circuit stops at the first bad entry so the message stays short
    my $result = JSON::Schema::Modern->new(
        specification_version => 'draft2020-12',
        short_circuit         => 1,
    )->evaluate( $data, $FEED_SCHEMA );
    $self->handle_error(
        'Bus factor feed does not match schema: '
            . join( '; ', $result->errors ),
        1
    ) unless $result->valid;

    my @dists = sort keys %{$data};
    log_info { scalar(@dists) . ' distributions decoded' };

    my @with_bus_factor = grep { defined $data->{$_}{bus_factor} } @dists;
    log_info {
        ( @dists - @with_bus_factor )
            . ' distributions without bus_factor skipped'
    };

    # die_always: an empty or reshaped feed must not look like success
    $self->handle_error( 'Bus factor feed has no bus_factor entries', 1 )
        unless @with_bus_factor;

    my ( $successes, $unknown, $failures ) = ( 0, 0, 0 );
    my $bulk = $self->es->bulk_helper(
        es_doc_path('distribution'),
        on_success => sub { $successes++ },
        on_error   => sub {
            my ( $action, $result ) = @_;

            # Only distributions we already index get a bus factor
            if ( ( $result->{error}{type} // '' ) eq
                'document_missing_exception' )
            {
                $unknown++;
                log_debug {
                    "Bus factor for unknown distribution $result->{_id}"
                };
                return;
            }
            $failures++;
            Dlog_error {"Bus factor bulk error [$action]: $_"} $result;
        },
    );

    for my $dist (@with_bus_factor) {
        $bulk->update( {
            id  => $dist,
            doc => { river => { bus_factor => $data->{$dist}{bus_factor} } },
        } );
    }
    $bulk->flush;

    log_info {
        "$successes bus factor updates succeeded, "
            . "$unknown unknown distributions skipped, $failures failed"
    };
    $self->handle_error( "Bus factor updates failed: $failures", 1 )
        if $failures;
}

sub retrieve_bus_factor_data {
    my $self = shift;

    $self->ua->max_size( $self->max_feed_size );
    log_info { 'Fetching bus factor feed ' . $self->bus_factor_url };
    my $resp = $self->ua->get( $self->bus_factor_url );

    $self->handle_error( $resp->status_line, 1 ) unless $resp->is_success;

    # die_always: indexing a truncated body would be worse than stopping
    if ( my $aborted = $resp->header('Client-Aborted') ) {
        $self->handle_error(
            $aborted eq 'max_size'
            ? 'Bus factor feed is larger than '
                . $self->max_feed_size
                . ' bytes'
            : 'Bus factor feed download aborted: '
                . ( $resp->header('X-Died') // $aborted ),
            1
        );
    }

    # Fix up headers so that HTTP::Message::decoded_content knows to
    # decompress, since .json.gz is served as gzip type rather than
    # json encoded with gzip
    if ( ( $resp->header('Content-Type') // '' )
        =~ m{^application/(x-)?gzip$} )
    {
        $resp->header( 'Content-Type'     => 'application/json' );
        $resp->header( 'Content-Encoding' => 'gzip' );
    }

    # only gzip is expected; decoded_content does not cap e.g. deflate
    my $ce = $resp->header('Content-Encoding') // '';
    $self->handle_error(
        "Bus factor feed has unsupported Content-Encoding '$ce'", 1 )
        unless $ce =~ m{\A\s*(?:identity|none|x-gzip|gzip)?\s*\z}i;

    my $content = $resp->decoded_content(
        max_body_size => $self->max_feed_size,
        raise_error   => 1,
    );
    log_info { 'Bus factor feed decoded length: ' . length($content) };

    return try { decode_json($content) }
    catch {
        $self->handle_error( "Bus factor feed is not valid JSON: $_", 1 );
    };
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
feed. The run also fails if any update fails; updates that succeeded remain
written.

This can then be accessed here:

http://fastapi.metacpan.org/v1/distribution/Moose
http://fastapi.metacpan.org/v1/distribution/HTTP-BrowserDetect

=cut

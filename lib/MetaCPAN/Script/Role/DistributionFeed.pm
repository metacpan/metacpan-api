package MetaCPAN::Script::Role::DistributionFeed;

use Moose::Role;

use Cpanel::JSON::XS     qw( decode_json );
use JSON::Schema::Modern ();
use Log::Contextual      qw( :log :dlog );
use MetaCPAN::ESConfig   qw( es_doc_path );
use MetaCPAN::Types      qw( Int );
use Try::Tiny            qw( catch try );

requires qw( ua handle_error es );

# The bus factor feed is ~1.3MB gzipped: generous headroom that still bounds
# input size
has max_feed_size => (
    is      => 'ro',
    isa     => Int,
    default => 200 * 1024 * 1024,
);

sub fetch_feed {
    my ( $self, $label, $url ) = @_;

    $self->ua->max_size( $self->max_feed_size );
    log_info {"Fetching \l$label feed $url"};
    my $resp = $self->ua->get($url);

    $self->handle_error( $resp->status_line, 1 ) unless $resp->is_success;

    # die_always: indexing a truncated body would be worse than stopping
    if ( my $aborted = $resp->header('Client-Aborted') ) {
        $self->handle_error(
            $aborted eq 'max_size'
            ? "$label feed is larger than " . $self->max_feed_size . ' bytes'
            : "$label feed download aborted: "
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
    $self->handle_error( "$label feed has unsupported Content-Encoding '$ce'",
        1 )
        unless $ce =~ m{\A\s*(?:identity|none|x-gzip|gzip)?\s*\z}i;

    my $content = $resp->decoded_content(
        max_body_size => $self->max_feed_size,
        raise_error   => 1,
    );
    log_info { "$label feed decoded length: " . length($content) };

    return try { decode_json($content) }
    catch {
        $self->handle_error( "$label feed is not valid JSON: $_", 1 );
    };
}

sub check_feed {
    my ( $self, $label, $data, $schema ) = @_;

    # Checked before any write so a reshaped feed changes nothing;
    # short_circuit stops at the first bad entry so the message stays short
    my $result = JSON::Schema::Modern->new(
        specification_version => 'draft2020-12',
        short_circuit         => 1,
    )->evaluate( $data, $schema );
    $self->handle_error(
        "$label feed does not match schema: " . join( '; ', $result->errors ),
        1
    ) unless $result->valid;
}

sub update_distributions {
    my ( $self, $label, $docs ) = @_;

    my ( $successes, $unknown, $failures ) = ( 0, 0, 0 );
    my $bulk = $self->es->bulk_helper(
        es_doc_path('distribution'),
        on_success => sub { $successes++ },
        on_error   => sub {
            my ( $action, $result ) = @_;

            # Only distributions we already index are updated
            if ( ( $result->{error}{type} // '' ) eq
                'document_missing_exception' )
            {
                $unknown++;
                log_debug {"$label for unknown distribution $result->{_id}"};
                return;
            }
            $failures++;
            Dlog_error {"$label bulk error [$action]: $_"} $result;
        },
    );

    for my $dist ( sort keys %{$docs} ) {

        # Release indexing upserts the same documents concurrently
        $bulk->update( {
            id                => $dist,
            doc               => $docs->{$dist},
            retry_on_conflict => 3,
        } );
    }
    $bulk->flush;

    log_info {
        "$successes \l$label updates succeeded, "
            . "$unknown unknown distributions skipped, $failures failed"
    };
    $self->handle_error( "$label updates failed: $failures", 1 )
        if $failures;

    # A feed naming only unknown distributions is as broken as an empty one
    $self->handle_error( "$label feed matched no indexed distributions", 1 )
        unless $successes;
}

no Moose::Role;
1;

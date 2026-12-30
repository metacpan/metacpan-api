use strict;
use warnings;
use lib 't/lib';

use HTTP::Response              ();
use IO::Compress::Deflate       qw( deflate $DeflateError );
use IO::Compress::Gzip          qw( gzip $GzipError );
use MetaCPAN::ESConfig          qw( es_doc_path );
use MetaCPAN::Script::BusFactor ();
use MetaCPAN::Server::Config    ();
use MetaCPAN::TestHelpers       qw(
    capture_logs
    like_logged_exception
    multiline_diag
);
use Path::Tiny  qw( tempdir );
use Test::Fatal qw( exception );
use Test::More;
use URI::file ();

my $dir  = tempdir();
my $json = '{"Foo-Bar":{"bus_factor":1,"pad":"' . ( 'x' x 5000 ) . '"}}';

sub script_for {
    my ( $file, %args ) = @_;
    my $script = MetaCPAN::Script::BusFactor->new(
        %{ MetaCPAN::Server::Config::config() },
        bus_factor_url => URI::file->new("$file")->as_string,
        max_feed_size  => 1000,
        %args,
    );

    $script->set_logger_once;
    return $script;
}

sub stored_bus_factor {
    my ( $script, $dist ) = @_;
    return $script->es->get( es_doc_path('distribution'), id => $dist )
        ->{_source}{river}{bus_factor};
}

is(
    stored_bus_factor(
        script_for( $dir->child('never-fetched') ),
        'Binary-Data'
    ),
    5,
    'precondition: Binary-Data has bus_factor 5'
);

subtest(
    'gzip that decompresses past the limit' => sub {
        my $file = $dir->child('bus_factor.json.gz');
        gzip \$json => "$file" or die $GzipError;
        cmp_ok( -s $file, '<', 1000, 'compressed file is under the limit' );

        like( exception { script_for($file)->retrieve_bus_factor_data },
            qr/Decoded content would be larger than 1000 octets/, 'dies' );
    }
);

subtest(
    'raw body past the limit' => sub {
        my $file = $dir->child('bus_factor.json');
        $file->spew_raw($json);

        like_logged_exception(
            sub { script_for($file)->retrieve_bus_factor_data },
            qr/Bus factor feed is larger than 1000 bytes/, 'dies' );
    }
);

subtest(
    'deflate, which decoded_content does not cap' => sub {
        deflate \$json => \my $deflated or die $DeflateError;
        my $script = script_for( $dir->child('never-fetched') );
        $script->ua->add_handler(
            request_send => sub {
                HTTP::Response->new(
                    200, 'OK',
                    [
                        'Content-Type'     => 'application/json',
                        'Content-Encoding' => 'deflate',
                    ],
                    $deflated
                );
            }
        );

        like_logged_exception( sub { $script->retrieve_bus_factor_data },
            qr/unsupported Content-Encoding 'deflate'/, 'dies' );
    }
);

subtest(
    'HTTP error' => sub {
        my $script
            = script_for( $dir->child('never-fetched'), die_on_error => 0 );
        $script->ua->add_handler( request_send =>
                sub { HTTP::Response->new( 500, 'Internal Server Error' ) } );

        like_logged_exception( sub { $script->retrieve_bus_factor_data },
            qr/500 Internal Server Error/, 'dies' );
    }
);

subtest(
    'feed without bus_factor entries' => sub {
        my $file = $dir->child('empty.json');
        $file->spew_raw('{}');

        like_logged_exception( sub { script_for($file)->run },
            qr/Bus factor feed has no bus_factor entries/, 'dies' );
    }
);

subtest(
    'entries without bus_factor are skipped' => sub {
        my $file = $dir->child('mixed.json');

        $file->spew_raw(
            '{"File-Duplicates":{"bus_factor":0},"Binary-Data":{}}');
        my $script = script_for($file);

        is( stored_bus_factor( $script, 'File-Duplicates' ),
            undef, 'no bus_factor before the run' );
        is( exception { $script->run }, undef, 'lives' );
        is( stored_bus_factor( $script, 'File-Duplicates' ),
            0, 'update applied' );
        is( stored_bus_factor( $script, 'Binary-Data' ),
            5, 'entry without bus_factor is untouched' );
    }
);

subtest(
    'gzipped feed' => sub {
        my $file = $dir->child('valid.json.gz');

        gzip \'{"File-Duplicates":{"bus_factor":2}}' => "$file"
            or die $GzipError;
        my $script = script_for($file);

        is( exception { $script->run }, undef, 'lives' );
        is( stored_bus_factor( $script, 'File-Duplicates' ),
            2, 'update applied' );
    }
);

subtest(
    'failed update' => sub {
        my $file = $dir->child('bad.json');

        $file->spew_raw('{"Binary-Data":{"bus_factor":2147483648}}');
        my $script = script_for($file);

        my $error;
        my @logs = capture_logs {
            $error = exception { $script->run }
        };
        like( $error, qr/Bus factor updates failed: 1/, 'dies' );
        is( scalar @logs, 2, 'logs two messages' )
            or multiline_diag( 'captured logs' => join q{}, @logs );
        like(
            $logs[0],
            qr/Bus factor bulk error \[update\]/,
            'logs the bulk error'
        );
        like(
            $logs[1],
            qr/Bus factor updates failed: 1/,
            'logs the failure count'
        );
        is( stored_bus_factor( $script, 'Binary-Data' ),
            5, 'stored bus_factor is untouched' );
    }
);

subtest(
    'unknown distribution' => sub {
        my $file = $dir->child('unknown.json');
        $file->spew_raw(
            '{"Binary-Data":{"bus_factor":5},"No-Such-Dist-1539":{"bus_factor":3}}'
        );
        my $script = script_for($file);

        is( exception { $script->run }, undef, 'lives' );
        ok(
            !$script->es->exists(
                es_doc_path('distribution'),
                id => 'No-Such-Dist-1539',
            ),
            'unknown distribution is not created'
        );
    }
);

subtest(
    'invalid JSON' => sub {
        my $file = $dir->child('invalid.json');
        $file->spew_raw('{');

        like_logged_exception( sub { script_for($file)->run },
            qr/Bus factor feed is not valid JSON/, 'dies' );
    }
);

subtest(
    'feed that does not match the schema' => sub {
        my $file = $dir->child('array.json');
        $file->spew_raw('[]');
        like_logged_exception(
            sub { script_for($file)->run },
            qr/does not match schema: '': got array, not object/,
            'non-object feed dies'
        );

        my %bad = (
            '3'    => qr{'/Foo-1539': got integer, not object},
            'null' => qr{'/Foo-1539': got null, not object},
            '{"bus_factor":"not-a-number"}' =>
                qr{'/Foo-1539/bus_factor': got string, not integer},
            '{"bus_factor":-1}' =>
                qr{'/Foo-1539/bus_factor': value is less than 0},
            '{"bus_factor":null}' =>
                qr{'/Foo-1539/bus_factor': got null, not integer},
        );
        for my $entry ( sort keys %bad ) {
            $file = $dir->child('bad-entry.json');
            $file->spew_raw(
                qq({"Binary-Data":{"bus_factor":7},"Foo-1539":$entry}));
            my $script = script_for($file);

            like_logged_exception( sub { $script->run },
                $bad{$entry}, "$entry dies" );
            is( stored_bus_factor( $script, 'Binary-Data' ),
                5, "$entry: nothing is written" );
        }

        $file->spew_raw(
            '{"A-1539":{"bus_factor":"x"},"B-1539":{"bus_factor":"x"}}');
        my $error;
        my @logs = capture_logs {
            $error = exception { script_for($file)->run }
        };
        is( scalar @logs, 1, 'two bad entries log one message' )
            or multiline_diag( 'captured logs' => join q{}, @logs );
        my @named = $error =~ m{'/([AB]-1539)/bus_factor'}g;
        is( scalar @named, 1, 'only one of two bad entries is reported' );
    }
);

done_testing();

use strict;
use warnings;
use lib 't/lib';

use MetaCPAN::ESConfig       qw( es_doc_path );
use MetaCPAN::Script::River  ();
use MetaCPAN::Server::Config ();
use MetaCPAN::TestHelpers    qw( like_logged_exception );
use Path::Tiny               qw( tempdir );
use Test::Fatal              qw( exception );
use Test::More;
use URI::file ();

my $dist   = 'Multiple-Releases';
my $dir    = tempdir();
my $counts = '{"total":3,"immediate":2,"bucket":1}';

sub script_for {
    my $feed = shift;
    my $file = $dir->child('river.json');
    $file->spew_raw($feed);
    my $script = MetaCPAN::Script::River->new(
        %{ MetaCPAN::Server::Config::config() },
        river_url => URI::file->new("$file")->as_string,
    );

    $script->set_logger_once;
    return $script;
}

sub stored_river {
    my ( $script, $name ) = @_;
    return $script->es->get( es_doc_path('distribution'), id => $name )
        ->{_source}{river};
}

subtest(
    'successful update' => sub {
        my $script = script_for(qq({"$dist":$counts}));

        is( stored_river( $script, $dist ), undef,
            'no river before the run' );
        is( exception { $script->run }, undef, 'lives' );
        is_deeply(
            stored_river( $script, $dist ),
            { total => 3, immediate => 2, bucket => 1 },
            'update applied'
        );
    }
);

subtest(
    'unknown distribution' => sub {
        my $script
            = script_for(qq({"$dist":$counts,"No-Such-Dist-1539":$counts}));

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
    'only unknown distributions' => sub {
        like_logged_exception(
            sub {
                script_for(qq({"No-Such-Dist-1539":$counts}))->run;
            },
            qr/River feed matched no indexed distributions/,
            'dies'
        );
    }
);

subtest(
    'feed that does not match the schema' => sub {
        my $before = stored_river( script_for('{}'), $dist );
        my %bad    = (
            '{"total":1,"immediate":1,"bucket":1,"extra":1}' =>
                qr{'/Foo-1539/extra': additional property not permitted},
            '{"total":-1,"immediate":1,"bucket":1}' =>
                qr{'/Foo-1539/total': value is less than 0},
            '{"total":1,"immediate":1}' =>
                qr{'/Foo-1539': object is missing property: bucket},
        );
        my $valid = q({"total":9,"immediate":9,"bucket":9});
        for my $entry ( sort keys %bad ) {
            my $script = script_for(qq({"$dist":$valid,"Foo-1539":$entry}));

            like_logged_exception( sub { $script->run },
                $bad{$entry}, "$entry dies" );
            is_deeply( stored_river( $script, $dist ),
                $before, "$entry: nothing is written" );
        }
    }
);

subtest(
    'invalid JSON' => sub {
        like_logged_exception( sub { script_for('{')->run },
            qr/River feed is not valid JSON/, 'dies' );
    }
);

subtest(
    'empty feed' => sub {
        like_logged_exception( sub { script_for('{}')->run },
            qr/River feed has no entries/, 'dies' );
    }
);

done_testing();

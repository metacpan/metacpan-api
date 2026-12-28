use strict;
use warnings;
use lib 't/lib';

use Cpanel::JSON::XS         ();
use MetaCPAN::Server::Config ();
use MetaCPAN::Server::Test   qw( app GET test_psgi );
use MetaCPAN::TestHelpers    qw( test_cache_headers );
use Path::Tiny               qw( path );
use Test::More;

my %tests = (
    '/source' => {
        code          => 404,
        cache_control => 'private',
        surrogate_key =>
            'content_type=application/json content_type=application',
        surrogate_control => undef
    },
    '/source/' => {
        code          => 404,
        cache_control => 'private',
        surrogate_key =>
            'content_type=application/json content_type=application',
        surrogate_control => undef
    },
    '/source/DOESNEXIST' => {
        code          => 404,
        cache_control => 'private',
        surrogate_key =>
            'content_type=application/json content_type=application',
        surrogate_control => undef
    },
    '/source/DOY/Moose-0.01' => {
        code          => 301,
        cache_control => undef,
        surrogate_key =>
            'author=DOY content_type=application/json content_type=application',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000'
    },
    '/source/DOY/Moose-0.01/' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=DOY content_type=text/html content_type=text',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000'
    },
    '/source/DOY/Moose-0.01/Changes' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=DOY content_type=text/plain content_type=text',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000',
    },
    '/source/DOY/Moose-0.01/Changes?callback=foo' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=DOY content_type=text/javascript content_type=text',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000',
    },
    '/source/DOY/Moose-0.01/MANIFEST' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=DOY content_type=text/plain content_type=text',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000',
    },
    '/source/DOY/Moose-0.01/MANIFEST?callback=foo' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=DOY content_type=text/javascript content_type=text',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000',
    },
    '/source/RWSTAUNER/Versions-1.01/logo.svg' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=RWSTAUNER content_type=text/plain content_type=text',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000',
    },
    '/source/RWSTAUNER/Versions-1.01/logo.png' => {
        code          => 200,
        cache_control => undef,
        surrogate_key =>
            'author=RWSTAUNER content_type=image/png content_type=image',
        surrogate_control =>
            'max-age=31556952, stale-while-revalidate=86400, stale-if-error=2592000',
    },
    '/source/Moose' => {
        code          => 200,
        cache_control => 'private',
        surrogate_key =>
            'author=DOY content_type=text/plain content_type=text',
        surrogate_control => undef
    },
);

test_psgi app, sub {
    my $cb = shift;
    while ( my ( $k, $v ) = each %tests ) {
        ok( my $res = $cb->( GET $k ), "GET $k" );
        is( $res->code, $v->{code}, "code " . $v->{code} );

        test_cache_headers( $res, $v );

        if ( $k eq '/source/DOY/Moose-0.01' ) {
            is(
                $res->header('location'),
                'http://localhost/source/DOY/Moose-0.01/',
                'redirect adds trailing slash'
            );
        }
        elsif ( $k eq '/source/Moose' ) {
            like( $res->content, qr/package Moose/, 'Moose source' );
            is( $res->header('content-type'), 'text/plain', 'Content-type' );

            # Used for fastly on st.aticpan.org
            is( $res->header('X-Content-Type'),
                'text/x-script.perl-module', 'X-Content-Type' );

        }
        elsif ( $k =~ /MANIFEST/ ) {

            # No EOL.
            my $manifest = join(
                "\n", qw(
                    MANIFEST
                    lib/Moose.pm
                    Makefile.PL
                    t/00-nop.t
                    META.json
                    META.yml
                )
            );
            if ( $k =~ /callback=foo/ ) {
                ok(
                    my ($function_args)
                        = $res->content =~ /^\/\*\*\/foo\((.*)\)/s,
                    'JSONP wrapper'
                );
                ok(
                    my $jsdata = Cpanel::JSON::XS->new->allow_nonref->decode(
                        $function_args),
                    'decode json'
                );
                is( $jsdata, $manifest, 'JSONP-wrapped manifest' );
                is(
                    $res->header('content-type'),
                    'text/javascript; charset=UTF-8',
                    'Content-type'
                );
            }
            else {
                is( $res->content, $manifest, 'Plain text manifest' );
                is( $res->header('content-type'),
                    'text/plain', 'Content-type' );
            }
        }
        elsif ( $k eq '/source/DOY/Moose-0.01/Changes' ) {
            is( $res->header('content-type'), 'text/plain', 'Content-type' );
            like(
                $res->decoded_content,
                qr/codename 'M\x{fc}nchen'/,
                'Change-log content'
            );
        }
        elsif ( $k eq '/source/DOY/Moose-0.01/Changes?callback=foo' ) {
            is(
                $res->header('content-type'),
                'text/javascript; charset=UTF-8',
                'Content-type'
            );
            ok(
                my ($function_args)
                    = $res->content =~ /^\/\*\*\/foo\((.*)\)/s,
                'JSONP wrapper'
            );
            ok(
                my $jsdata = JSON->new->allow_nonref->decode($function_args),
                'decode json'
            );
            like(
                $jsdata,
                qr/codename 'M\x{fc}nchen'/,
                'JSONP-wrapped change-log'
            );
        }
        elsif ( $k eq '/source/RWSTAUNER/Versions-1.01/logo.svg' ) {
            is( $res->header('content-type'), 'text/plain', 'Content-type' );
            is( $res->header('X-Content-Type'),
                'image/svg+xml', 'X-Content-Type' );
            like( $res->content, qr/<svg/, 'SVG source' );
        }
        elsif ( $k eq '/source/RWSTAUNER/Versions-1.01/logo.png' ) {
            is( $res->header('content-type'), 'image/png', 'Content-type' );
            is( $res->header('X-Content-Type'),
                'image/png', 'X-Content-Type' );
        }
        elsif ( $v->{code} eq 200 ) {
            like( $res->content, qr/Index of/, 'Index of' );
            is(
                $res->header('content-type'),
                'text/html; charset=UTF-8',
                'Content-type'
            );

        }
        else {
            is(
                $res->header('content-type'),
                'application/json; charset=utf-8',
                'Content-type'
            );
        }
    }
};

subtest 'paths stay inside the release' => sub {
    test_psgi app, sub {
        my $cb   = shift;
        my $code = sub { $cb->( GET $_[0] )->code };

        # make sure the release has been extracted
        is( $code->('/source/DOY/Moose-0.01/Changes'), 200, 'plain file' );

        for my $dots ( '..', '%2E%2E', '%252E%252E' ) {
            is( $code->("/source/$dots/$dots/"),
                404, "parent dir as author and release ($dots)" );
            is( $code->("/source/DOY/$dots/"),
                404, "parent dir as release ($dots)" );
            is( $code->("/source/DOY/Moose-0.01/$dots/$dots/$dots/"),
                404, "parent dir in file path ($dots)" );
            is( $code->("/source/DOY/Moose-0.01/lib%2F$dots%2F$dots"),
                404, "parent dir inside one path part ($dots)" );
        }

        is( $code->('/source/DOY/Moose-0.01/lib/../Changes'),
            404, 'parent dir in file path that stays in the release' );
        is( $code->('/source/DOY/Moose-0.01//Changes'),
            404, 'empty part in file path' );
        is( $code->('/diff/release/DOY/Moose-0.01/DOY/..'),
            404, 'diff with parent dir as release' );

        my $model = MetaCPAN::Server->model('Source');
        ok( $model->path( 'DOY', 'Moose-0.01', 'lib/Moose.pm' ),
            'path with a slash in one part' );
        my %refused = (
            'parent dir inside one part' => [ 'DOY', 'Moose-0.01', 'lib/..' ],
            'null byte in file path'     => [ 'DOY', 'Moose-0.01', "lib\0" ],
            'parent dir as author'   => [ '..',  'Moose-0.01', 'Changes' ],
            'current dir as author'  => [ '.',   'Moose-0.01', 'Changes' ],
            'empty author'           => [ q{},   'Moose-0.01', 'Changes' ],
            'current dir as release' => [ 'DOY', '.',          'Changes' ],
            'slash in release'       => [ 'DOY', 'Moose-0.01/lib' ],
            'null byte in release'   => [ 'DOY', "Moose-0.01\0" ],
        );
        is( $model->path( @{ $refused{$_} } ), undef, $_ )
            for sort keys %refused;

        my $source_dir
            = path( MetaCPAN::Server::Config::config()->{source_dir} );
        my $release_dir = $source_dir->child(qw( DOY Moose-0.01 Moose-0.01 ));
        my $outside_file = Path::Tiny->tempfile;
        $outside_file->spew("not part of the release\n");
        my $outside_dir = Path::Tiny->tempdir;
        $outside_dir->child('Changes')->spew("not part of the release\n");

        # shares a name prefix with the release directory
        my $sibling_dir = $release_dir->sibling('Moose-0.01-extra');

        # a release whose directory is itself a link
        my $linked_base = $source_dir->child(qw( DOY Linked-0.01 ));

        my %links = (
            'link-inside'      => 'Changes',
            'link-outside'     => $outside_file->stringify,
            'link-outside-dir' => $outside_dir->stringify,
            'link-sibling'     => '../Moose-0.01-extra',
            'link-up'          => '../..',
        );
        my $cleanup = sub {
            $release_dir->child($_)->remove for keys %links;
            $_->remove_tree for $sibling_dir, $linked_base;
        };
        $cleanup->();

        $sibling_dir->mkpath;
        $linked_base->mkpath;
        symlink $outside_dir, $linked_base->child('Linked-0.01')
            or die "symlink Linked-0.01: $!";
        for my $name ( sort keys %links ) {
            symlink $links{$name}, $release_dir->child($name)
                or die "symlink $name: $!";
        }

        is( $code->('/source/DOY/Moose-0.01/link-inside'),
            200, 'symlink to a file in the release' );
        is( $code->('/source/DOY/Moose-0.01/link-outside'),
            404, 'symlink to a file outside of the release' );
        is( $code->('/source/DOY/Moose-0.01/link-outside-dir/'),
            404, 'symlink to a directory outside of the release' );
        is( $code->('/source/DOY/Moose-0.01/link-sibling/'),
            404, 'symlink to a directory next to the release' );
        is( $code->('/source/DOY/Moose-0.01/link-up/'),
            404, 'symlink to a parent directory' );
        is( $code->('/source/DOY/Linked-0.01/Changes'),
            404, 'file in a release directory that is a symlink' );
        is( $code->('/source/DOY/Linked-0.01/'),
            404, 'release directory that is a symlink' );

        $cleanup->();
    };
};

done_testing;

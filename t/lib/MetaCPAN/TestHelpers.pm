package MetaCPAN::TestHelpers;

use strict;
use warnings;

package    # no_index
    MetaCPAN::TestHelpers;

use Cpanel::JSON::XS              qw( decode_json );
use Log::Contextual               qw( with_logger );
use Log::Contextual::SimpleLogger ();
use MetaCPAN::Server::Config      ();
use MetaCPAN::Util                qw( root_dir );
use Path::Tiny                    qw( path );
use Test::Fatal                   qw( exception );
use Test::More;
use Test::Routine::Util qw( run_tests );
use Try::Tiny           qw( try );

use Exporter qw( import );
our @EXPORT = qw(
    capture_logs
    decode_json_ok
    testdata_dir
    fakecpan_dir
    get_config
    hex_escape
    like_logged_exception
    multiline_diag
    run_tests
    test_cache_headers
    test_distribution
    test_release
    tmp_dir
);

=head1 EXPORTS

=head2 multiline_diag

    multiline_diag(file1 => $mutliple_lines, file2 => $long_text);

Prints out multiline text blobs in an way that's (hopefully) easier to read.
Passes strings through L</hex_escape>.

=cut

sub multiline_diag {
    while ( my ( $name, $str ) = splice( @_, 0, 2 ) ) {
        $str =~ s/^/ |/mg;
        diag "$name:\n" . hex_escape($str) . "\n";
    }
}

=head2 hex_escape

Replaces many uncommon bytes with the equivalent \x{deadbeef} escape.

=cut

sub hex_escape {
    my $s = shift;
    $s =~ s/([^a-zA-Z0-9[:punct:] \t\n])/sprintf("\\x{%x}", ord $1)/ge;
    $s;
}

=head2 capture_logs

    my @logs = capture_logs { $script->run };

Runs a block and returns the messages it logged through L<Log::Contextual> at
C<warn> and above, each in the form C<"[level] message\n">.

The first C<set_logger_once> call in a process must happen outside the block,
or the logger it sets is lost when the block ends.

=cut

sub capture_logs (&) {
    my ($code) = @_;
    my @logs;
    my $logger = Log::Contextual::SimpleLogger->new( {
        levels_upto => 'warn',
        coderef     => sub { push @logs, @_ },
    } );
    with_logger $logger, $code;
    return @logs;
}

=head2 like_logged_exception

    like_logged_exception( sub { $script->run }, qr/no entries/, 'dies' );

Tests that the code dies with an error matching the regex, and that it logs
exactly one message, matching the same regex. See L</capture_logs>.

=cut

sub like_logged_exception {
    my ( $code, $re, $desc ) = @_;
    my $error;
    my @logs = capture_logs {
        $error = exception { $code->() }
    };

    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my @results = (
        like( $error, $re, $desc ),
        is( scalar @logs, 1, "$desc: logs one message" ),
        like( $logs[0], $re, "$desc: logs the error" ),
    );
    multiline_diag( 'captured logs' => join q{}, @logs )
        if grep { !$_ } @results;
}

sub decode_json_ok {
    my ($json) = @_;
    $json = $json->content
        if try { $json->isa('HTTP::Response') };
    ok( my $obj = try { decode_json($json) }, 'valid json' );
    return $obj;
}

sub test_distribution {
    my ( $name, $args, $desc ) = @_;
    run_tests(
        $desc || "Distribution data for $name",
        ['MetaCPAN::Tests::Distribution'],
        { name => $name, %$args }
    );
}

sub test_release {
    my $release = {};

    # If the first arg is a string, treat it like 'AUTHOR/Release-Name'.
    if ( !ref( $_[0] ) ) {
        my ( $author, $name ) = split m{/}, shift;
        $release = { name => $name, author => $author };
    }

    my ( $args, $desc ) = @_;
    $args = { %$release, %$args };
    run_tests( $desc || "Release data for $args->{author}/$args->{name}",
        ['MetaCPAN::Tests::Release'], $args, );
}

sub get_config {
    return MetaCPAN::Server::Config::config();
}

sub tmp_dir {
    my $dir = path( root_dir(), 'var', 't', 'tmp' );
    $dir->mkpath;
    return $dir;
}

sub fakecpan_dir {
    my $dir      = tmp_dir();
    my $fakecpan = $dir->child('fakecpan');
    $fakecpan->mkpath;
    return $fakecpan;
}

sub testdata_dir {
    my $source = path( root_dir(), 'test-data' );
    return $source;
}

sub test_cache_headers {
    my ( $res, $conf ) = @_;

    is(
        $res->header('Cache-Control'),
        $conf->{cache_control},
        "Cache Header: Cache-Control ok"
    ) if exists $conf->{cache_control};

    is(
        $res->header('Surrogate-Key'),
        $conf->{surrogate_key},
        "Cache Header: Surrogate-Key ok"
    ) if exists $conf->{surrogate_key};

    is(
        $res->header('Surrogate-Control'),
        $conf->{surrogate_control},
        "Cache Header: Surrogate-Control ok"
    ) if exists $conf->{surrogate_control};
}

1;

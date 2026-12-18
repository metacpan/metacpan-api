package MetaCPAN::Server::Controller::Source;

use strict;
use warnings;

use Moose;
use Plack::App::Directory ();
use Plack::MIME           ();

BEGIN { extends 'MetaCPAN::Server::Controller' }

with 'MetaCPAN::Server::Role::JSONP';

sub index : Chained('/') : PathPart('source') : CaptureArgs(0) {
}

# /source/ with no args has no search endpoint
sub all : Chained('index') : PathPart('') : Args(0) {
    my ( $self, $c ) = @_;
    $c->detach( '/not_found', [] );
}

# e.g. /source/DOY/Moose-0.01/MANIFEST or /source/DOY/Moose-0.01/
sub get : Chained('index') : PathPart('') : Args {
    my ( $self, $c, $author, $release, @path ) = @_;

    $c->add_author_key($author);
    $c->cdn_max_age('1y');

    my $file = $c->model('Source')->path( $author, $release, @path )
        or $c->detach( '/not_found', [] );
    if ( $file->is_dir ) {
        my $uri      = $c->req->uri;
        my $req_path = $uri->path;
        if ( $req_path !~ m{/\z} ) {
            $uri->path( $uri->path . '/' );
            $c->res->redirect( $uri->as_string, 301 );
            $c->detach;
        }
        my $path = '/source/' . join( '/', $author, $release, @path );
        my $env  = $c->req->env;
        local $env->{PATH_INFO}   = '/';
        local $env->{SCRIPT_NAME} = $path;
        my $res = Plack::App::Directory->new( { root => $file->stringify } )
            ->to_app->($env);

        $c->res->content_type('text/html');
        $c->res->body( $res->[2]->[0] );
    }
    else {
        $c->stash->{path} = $file;

        # Add X-Content-Type header, for fastly to rewrite on st.aticpan.org
        my $type = Plack::MIME->mime_type($file) || 'text/plain';
        $c->res->header( 'X-Content-Type' => $type );

        # SVG is XML text and can carry script, so match it
        # before the image/ branch
        if ( $type
            =~ m{^(?:text/.*|application/javascript|application/json|image/svg\+xml)$}
        ) {
            $c->res->content_type('text/plain');
        }
        elsif ( $type =~ m{^image/} ) {
            $c->res->content_type($type);
        }
        else {
            $c->res->content_type('application/octet-stream');
        }
        $c->res->body( $file->openr );
    }
}

# e.g. /source/Moose
sub module : Chained('index') : PathPart('') : Args(1) {
    my ( $self, $c, $module ) = @_;

    $c->cdn_never_cache(1);

    my $file
        = $c->model('ESQuery')
        ->file->find_module( $module, [qw(author release path)] )
        or $c->detach( '/not_found', [] );

    $c->forward( 'get', [ map { $file->{$_} } qw(author release path) ] );
}

1;

use strict;
use warnings;
use lib 't/lib';

use Cpanel::JSON::XS       qw( encode_json );
use MetaCPAN::Server::Test qw( app GET POST test_psgi );
use MetaCPAN::TestHelpers  qw( decode_json_ok );
use Test::More;
use URI       ();
use Try::Tiny qw( catch try );

sub uri {
    my $uri = URI->new(shift);
    $uri->query_form( {@_} );
    return $uri->as_string;
}

sub like_if_defined {
    my ( $val, $exp, $desc ) = @_;
    defined($exp) ? like( $val, $exp, $desc ) : is( $val, undef, $desc );
}

my %errors = (
    'filter:script' => [
        '{"query":{"match_all":{}},"filter":{"script":{"script":"true"}}}',
        'script',
    ],
    'filtered query custom_score' => [
        {
            filtered => {
                query => {
                    custom_score => {
                        query  => { who => 'cares' },
                        script => 'anything',
                    },
                },
                filter => { dont => 'care' },
            }
        },
        'script',
    ],
    'terms with a document reference' => [
        '{"query":{"terms":{"pauseid":{"index":"author","id":"DOY","path":"pauseid"}}}}',
        'terms',
    ],
    'unsupported query type' =>
        [ '{"query":{"wrapper":{"query":"e30="}}}', 'wrapper', ],
    'runtime_mappings' => [
        '{"query":{"match_all":{}},"runtime_mappings":{"id":{"type":"keyword"}}}',
        'runtime_mappings',
    ],
    'profile' => [ '{"query":{"match_all":{}},"profile":true}', 'profile', ],
);

my %allowed = (
    'match_all' => '{"query":{"match_all":{}},"size":0}',
    'bool'      => {
        query => {
            bool => {
                must   => [ { term => { pauseid => 'DOY' } } ],
                filter => { terms => { pauseid => [ 'DOY', 'MO' ] } },
                should => [
                    { wildcard => { name    => 'D*' } },
                    { exists   => { field   => 'email' } },
                    { range    => { updated => { gte => '1970-01-01' } } },
                ],
                must_not             => { prefix => { pauseid => 'X' } },
                minimum_should_match => 0,
            }
        },
        post_filter => { query_string => { query => 'pauseid:D*' } },
        aggs        => {
            ids => {
                terms => { field => 'pauseid', size => 5 },
                aggs  =>
                    { count => { value_count => { field => 'pauseid' } } },
            },
            doy => { filter => { term => { pauseid => 'DOY' } } },
        },
        sort    => [ 'pauseid', { pauseid => { order => 'desc' } } ],
        _source => [ 'pauseid', 'name' ],
        fields  => ['pauseid'],
        size    => 2,
        from    => 0,
    },
);

test_psgi app, sub {
    my $cb = shift;
    for my $desc ( sort keys %errors ) {
        my ( $search, $param ) = @{ $errors{$desc} };
        test_all_methods(
            $search,
            sub {
                my ($req) = shift;
                test_bad_request( $cb, $desc, $param, $req );
            }
        );
    }

    my %check = (
        match_all => sub {
            my ( $json, $name ) = @_;
            ok $json->{hits}{total} > 1, "$name finds all authors";
            is_deeply $json->{hits}{hits}, [], "$name applies the size";
        },
        bool => sub {
            my ( $json, $name ) = @_;
            is $json->{hits}{total}, 1, "$name applies the query";
            is_deeply $json->{hits}{hits}[0]{_source},
                { pauseid => 'DOY', name => 'Who Knows' },
                "$name applies the source filter";
            is $json->{aggregations}{ids}{buckets}[0]{key}, 'DOY',
                "$name runs the terms aggregation";
            is $json->{aggregations}{doy}{doc_count}, 1,
                "$name runs the filter aggregation";
        },
    );

    for my $desc ( sort keys %allowed ) {
        test_all_methods(
            $allowed{$desc},
            sub {
                my ($req) = shift;
                my $name  = join q{ }, $req->method, $req->uri->path, $desc;
                my $res   = $cb->($req);
                is $res->code, 200, "$name is accepted"
                    or diag $res->content;
                my $json = decode_json_ok($res);

                # without a request body "q" replaces the query there, and
                # the rest still applies
                if ( $req->uri->path ne q{/author} || $req->method eq 'POST' )
                {
                    $check{$desc}->( $json, $name );
                }
                elsif ( $desc eq 'bool' ) {
                    is $json->{aggregations}{doy}{doc_count}, 1,
                        "$name runs the filter aggregation";
                }
                else {
                    is_deeply $json->{hits}{hits}, [],
                        "$name applies the size";
                }
            }
        );
    }

    my $res = $cb->(
        POST uri( '/author/_search', source => '{"size":2}' ),
        Content => '{"size":1}'
    );
    is scalar @{ decode_json_ok($res)->{hits}{hits} }, 1,
        'request body is used in preference to source';

    $res = $cb->( POST '/author/_search', Content => '["query"]' );
    is $res->code, 400, 'body that is not an object is a bad request';
    is_deeply decode_json_ok($res),
        { message => 'search body must be a JSON object' }, 'and says so';

    {
        no warnings 'redefine';
        local *MetaCPAN::Server::QuerySanitizer::new = sub { die "boom\n" };
        my @logs;
        local *Log::Log4perl::Catalyst::error = sub { push @logs, $_[1] };
        for my $req (
            POST( '/author/_search', Content => '{"size":1}' ),
            GET( uri( '/author/_search', source => '{"size":1}' ) ),
        ) {
            my $name = join q{ }, $req->method, 'when the check fails';
            @logs = ();
            my $res = $cb->($req);
            is $res->code, 500, "$name is an error";
            is_deeply decode_json_ok($res),
                { message => 'unable to check the search body' },
                "$name does not search";
            is_deeply \@logs, ["search body check failed: boom\n"],
                "$name logs only the failure";
        }
    }

    my %bad_source = (
        'not JSON'      => 'source=%7B%22query%22%3A',
        'not an object' => 'source=%5B%22query%22%5D',
        'given twice'   => 'source=%7B%7D&source=%7B%7D',
    );
    for my $desc ( sort keys %bad_source ) {
        my $res = $cb->( GET "/author/_search?$bad_source{$desc}" );
        is $res->code, 400, "source that is $desc is a bad request";
        is_deeply decode_json_ok($res),
            { message => 'source parameter must be a JSON object' },
            "and says so when $desc";
    }

    $res = $cb->( GET '/author/_search?source=' );
    is $res->code, 200, 'empty source is ignored' or diag $res->content;

    $res = $cb->( GET uri( '/author/_search', source => '{"size":5001}' ) );
    is $res->code, 416, 'size limit applies to the source parameter';

    $res = $cb->( GET uri( '/author/_search', source => '{"size":2}' ) );
    is scalar @{ decode_json_ok($res)->{hits}{hits} }, 2,
        'size below the limit is applied';

    $res = $cb->(
        GET '/author/_search?size=1&path=%2Fdistribution%2F_search' );
    is $res->code, 200, 'path parameter is ignored' or diag $res->content;
    is decode_json_ok($res)->{hits}{hits}[0]{_index}, 'author',
        'and the author index is searched';

    $res = $cb->( GET uri(
        '/author/_search',
        source => encode_json( {
            size => 0,
            aggs => {
                ids => {
                    terms => { field => 'pauseid' },
                    meta  => { text  => "J\x{e9}sse" },
                }
            },
        } )
    ) );
    is $res->code, 200, 'source may hold non-ASCII text'
        or diag $res->content;
    is decode_json_ok($res)->{aggregations}{ids}{meta}{text}, "J\x{e9}sse",
        'and it is decoded as text';
};

# the body, or the "source" parameter in its place, with any request method
sub test_all_methods {
    my ( $search, $sub ) = @_;
    $search = encode_json($search) if ref($search) eq 'HASH';

    foreach my $req (
        POST( '/author/_search', Content => $search ),
        POST( '/author',         Content => $search ),
        GET( uri( '/author/_search', source => $search ) ),
        GET( uri( '/author',         source => $search ) ),
        HTTP::Request->new(
            PATCH => uri( '/author/_search', source => $search )
        ),
        HTTP::Request->new(
            REPORT => uri( '/author/_search', source => $search )
        ),
    ) {
        $sub->($req);
    }
}

sub test_bad_request {
    my ( $cb, $desc, $param, $req ) = @_;
    my $method = $req->method;
    subtest "bad request for $method '$desc'" => sub {
        if ( $req->uri->query ) {
            like $req->uri, qr/\?source=%7B%22(query|filtered)%22%3A/,
                'uri has json in querystring';
        }
        else {
            like $req->content, qr/{"(query|filtered)":/, 'body is json';
        }

        ok( my $res = $cb->($req), "$method request" );

        is $res->code, 403, 'Not allowed';

        my $json = decode_json_ok($res)
            or diag explain $res;

        is_deeply $json, { message => qq[Parameter "$param" not allowed] },
            "error returned for $desc";
    };
}

hash_key_rejected( script => { script => 'foobar' } );
hash_key_rejected(
    script => { tree => { of => 'many', hashes => { script => 'foobar' } } }
);
hash_key_rejected(
    script => {
        with => { arrays => [ { of => 'hashes' }, { script => 'foobar' } ] }
    }
);

hash_key_rejected( script => { $_ => {} } )
    for qw( script_fields _script scripted_metric bucket_script script_score
    scriptFields bucketScript );

my $term = { term => { status => 'latest' } };

# [ expected parameter in the error, search body ]
my @rejected = (
    [ suggest          => { suggest          => {} } ],
    [ rescore          => { rescore          => {} } ],
    [ pit              => { pit              => { id => 'abc' } } ],
    [ runtime_mappings => { runtime_mappings => {} } ],
    [ profile          => { profile          => \1 } ],
    [ size             => { size             => { a => 1 } } ],
    [ query            => { query            => 'status:latest' } ],
    [ query => { query => { bool  => { must   => ['x'] } } } ],
    [ terms => { query => { terms => { author => { id => 'DOY' } } } } ],
    [ terms => { query => { terms => { author => [ ['DOY'] ] } } } ],
    [ more_like_this => { query => { more_like_this => {} } } ],
    [ percolate      => { query => { percolate      => {} } } ],
    [ has_child      => { query => { has_child      => {} } } ],
    [
        wrapper => {
            query => { bool => { filter => [ { wrapper => {} } ] } }
        }
    ],
    [
        wrapper => {
            query => {
                function_score =>
                    { functions => [ { filter => { wrapper => {} } } ] }
            }
        }
    ],
    [ wrapper => { post_filter => { wrapper => {} } } ],
    [
        rescore => {
            query => {
                nested => {
                    path       => 'module',
                    query      => $term,
                    inner_hits => { rescore => {} },
                }
            },
        }
    ],
    [
        wrapper => {
            query => {
                nested => {
                    path       => 'module',
                    query      => $term,
                    inner_hits => {
                        sort => [ {
                            date => {
                                nested => {
                                    path   => 'module',
                                    filter => { wrapper => {} }
                                }
                            }
                        } ]
                    },
                }
            },
        }
    ],
    (
        map {
            my ( $type, $clause ) = @$_;
            [
                wrapper => {
                    query => { $type => { $clause => [ { wrapper => {} } ] } }
                }
            ]
        } (
            [ bool           => 'must' ],
            [ bool           => 'must_not' ],
            [ bool           => 'should' ],
            [ boosting       => 'positive' ],
            [ boosting       => 'negative' ],
            [ constant_score => 'filter' ],
            [ dis_max        => 'queries' ],
            [ function_score => 'query' ],
            [ nested         => 'query' ],
        )
    ),

    # only the listed arguments of a compound query are accepted
    [ mustNot => { query => { bool => { mustNot => [$term] } } } ],
    [ extra   => { query => { bool => { must    => $term, extra => 1 } } } ],
    [
        extra => {
            query => {
                function_score => { functions => [ { extra => {} } ] }
            }
        }
    ],
    [ index  => { query => { term => { author => { index  => 'x' } } } } ],
    [ _index => { query => { ids  => { values => { _index => 'x' } } } } ],
    [
        indexed_shape => {
            query =>
                { geo_distance => { location => { indexed_shape => {} } } }
        }
    ],
    [
        highlight_query => {
            highlight => { highlight_query => $term },
        }
    ],
    [
        highlightQuery => {
            highlight => { highlightQuery => $term },
        }
    ],
    [
        rescore => {
            collapse =>
                { field => 'author', inner_hits => { rescore => {} } },
        }
    ],
    [ search_after => { search_after => [ { a => 1 } ] } ],
    [
        wrapper => {
            aggs =>
                { a => { filters => { filters => [ { wrapper => {} } ] } } }
        }
    ],
    [ significant_terms => { aggs => { a => { significant_terms => {} } } } ],
    [ wrapper => { aggs => { a => { filter => { wrapper => {} } } } } ],
    [
        wrapper => {
            aggs => {
                a => { filters => { filters => { b => { wrapper => {} } } } }
            }
        }
    ],
    [
        rescore => {
            aggs => {
                a => {
                    terms => {},
                    aggs  => { b => { top_hits => { rescore => {} } } }
                }
            }
        }
    ],
    [
        wrapper => {
            sort => [ {
                'module.name' => {
                    nested =>
                        { path => 'module', filter => { wrapper => {} } }
                }
            } ],
        }
    ],
);

# names that are refused in any options
push @rejected,
    map { [ $_ => { highlight => { $_ => {} } } ] }
    qw( inner_hits more_like_this must must_not percolate should
    target_index wrapper queries filter filters );

# options are checked wherever they are taken
push @rejected,
    map { [ index => $_ ] } (
    { aggs  => { a => { terms => { field => { index => 'x' } } } } },
    { query => { function_score => { gauss => { index => 'x' } } } },
    {
        query => {
            function_score =>
                { functions => [ { gauss => { index => 'x' } } ] }
        }
    },
    { collapse => { field => { index => 'x' } } },
    {
        aggs => {
            a => { filters => { filters => [], x => { index => 1 } } }
        }
    },
    { sort => [ { date => { x      => { index => 1 } } } ] },
    { sort => [ { date => { nested => { x     => { index => 1 } } } } ] },
    );

# values of the wrong shape
push @rejected,
    (
    [ bool => { query => { bool => [] } } ],
    [
        functions => { query => { function_score => { functions => ['x'] } } }
    ],
    [
        functions =>
            { query => { function_score => { functions => [undef] } } }
    ],
    [ aggs  => { aggs  => [] } ],
    [ aggs  => { aggs  => { a     => [] } } ],
    [ terms => { query => { terms => [] } } ],
    [ sort  => { sort  => [ ['date'] ] } ],
    );

for (@rejected) {
    my ( $param, $search ) = @$_;
    hash_key_rejected( $param, $search );
}

my @accepted = (
    {},
    { query => { match_all => {} }, size => 10, from => 20 },
    { query => { terms     => { author => [ 'DOY', 'MO' ], boost => 2 } } },
    { query => { terms     => { author => 'DOY' } }, track_total_hits => \1 },
    {
        query => {
            bool => {
                must     => $term,
                must_not => [ { exists => { field => 'x' } } ],
                should   => [ {
                    constant_score => { filter => $term, boost => 2 }
                } ],
                filter => [ {
                    nested => {
                        path  => 'module',
                        query => { match => { 'module.name' => 'Moose' } },
                        inner_hits =>
                            { size => 1, _source => ['module.name'] },
                    }
                } ],
            }
        },
        post_filter => { dis_max  => { queries => [ $term, $term ] } },
        _source     => { includes => ['name'], excludes => ['pod'] },
        fields => [ 'name', { field => 'date', format => 'epoch_millis' } ],
        sort   => [
            '_score',
            { date => 'desc' },
            {
                'module.name' => {
                    order  => 'asc',
                    nested => { path => 'module', filter => $term }
                }
            },
        ],
        search_after => [ 1, 'abc' ],
        highlight    => { fields => { name => {} } },
        collapse     => {
            field      => 'distribution',
            inner_hits => { name => 'latest', size => 1 },
        },
    },
    {
        query => {
            boosting => {
                positive => { match => { description => 'postscript' } },
                negative => $term,
                negative_boost => 0.5,
            }
        },
        post_filter => {
            geo_distance => { distance => '10km', location => [ 1, 2 ] }
        },
        sort => [ {
            _geo_distance => { location => [ 1, 2 ], order => 'asc' }
        } ],
        aggregations => {
            top_scripts => {
                terms => { field => 'postscript' },
                meta  => { query => {} }
            },
        },
    },
    {
        query => {
            function_score => {
                query     => $term,
                functions => [ {
                    filter => $term,
                    weight => 2,
                } ],
                field_value_factor => { field => 'stat.size' },
            }
        },
        aggs => {
            authors => {
                terms => { field => 'author', order => { _count => 'desc' } },
                aggs  => {
                    latest => {
                        top_hits =>
                            { size => 1, sort => [ { date => 'desc' } ] }
                    },
                    sizes  => { stats => { field => 'stat.size' } },
                    spread => {
                        percentiles_bucket => { buckets_path => 'sizes.avg' }
                    },
                },
                meta => { any => { thing => 1 } },
            },
            both => {
                filters => {
                    filters          => { a => $term, b => $term },
                    other_bucket_key => 'rest',
                }
            },
            listed => { filters => { filters => [ $term, $term ] } },
        },
    },
    {
        query => {
            bool => {
                must                 => $term,
                _name                => 'a',
                adjust_pure_negative => \1,
                boost                => 1,
                minimum_should_match => 1,
            }
        },
        min_score           => 1,
        timeout             => '1s',
        terminate_after     => 10,
        explain             => \1,
        docvalue_fields     => ['date'],
        stored_fields       => ['name'],
        track_scores        => \1,
        version             => \1,
        seq_no_primary_term => \1,
        sort                => 'date',
    },
    {
        query => {
            dis_max => {
                queries     => [$term],
                tie_breaker => 0.3,
                boost       => 1,
                _name       => 'a',
            }
        },
        sort     => { date => 'desc' },
        collapse => {
            field      => 'author',
            inner_hits => [ { name => 'a' }, { name => 'b' } ],
        },
    },
    {
        query => {
            function_score => {
                query        => $term,
                functions    => undef,
                score_mode   => 'sum',
                boost_mode   => 'multiply',
                max_boost    => 3,
                min_score    => 1,
                boost        => 1,
                random_score => {},
            }
        },
        sort => [ {
            'module.name' => {
                nested => {
                    path   => 'module',
                    nested => { path => 'module.x', filter => $term },
                }
            }
        } ],
    },
    {
        query => {
            nested => {
                path            => 'module',
                query           => $term,
                score_mode      => 'avg',
                ignore_unmapped => \1,
                inner_hits      => undef,
            }
        }
    },
);

# every supported query and aggregation that takes plain options
push @accepted, map { +{ query => { $_ => { field => 'x' } } } } qw(
    combined_fields exists fuzzy geo_bounding_box geo_distance ids match
    match_all match_bool_prefix match_none match_phrase match_phrase_prefix
    multi_match prefix query_string range regexp simple_query_string term
    wildcard
);
push @accepted, map { +{ aggs => { a => { $_ => { field => 'x' } } } } } qw(
    auto_date_histogram avg avg_bucket bucket_sort cardinality composite
    cumulative_sum date_histogram date_range derivative extended_stats
    extended_stats_bucket global histogram max max_bucket min min_bucket
    missing nested percentile_ranks percentiles percentiles_bucket range
    rare_terms reverse_nested stats stats_bucket sum sum_bucket terms
    value_count weighted_avg
);

for my $search (@accepted) {
    my $json = encode_json($search);
    my $error;
    try {
        MetaCPAN::Server::QuerySanitizer->new( query => $search );
    }
    catch {
        $error = $_[0];
    };
    is $error,               undef, "accepted: $json";
    is encode_json($search), $json, 'and left unchanged';
}

done_testing;

sub hash_key_rejected {
    my ( $key, $hash ) = @_;
    my $e;
    try {
        MetaCPAN::Server::QuerySanitizer->new( query => $hash )->query;
    }
    catch {
        $e = $_[0];
    };

    if ( defined $e ) {
        like $e, qr/Parameter "$key" not allowed/, "died for bad key '$key'";
    }
    else {
        ok 0, 'error expected but not found';
    }
}

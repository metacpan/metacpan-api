package MetaCPAN::Server::QuerySanitizer;

use strict;
use warnings;

use Moose;
use MetaCPAN::Types qw( HashRef Maybe );
use Ref::Util       qw( is_arrayref is_hashref );

has query => (
    is      => 'ro',
    isa     => Maybe [HashRef],
    trigger => \&_build_clean_query,
);

# A search body is accepted only if its keys, query types and aggregation types
# are listed here, so a new Elasticsearch feature stays unavailable until it
# has been added on purpose. Every place that can hold a query is checked as a
# query. What remains (the arguments of leaf queries and of plain
# aggregations, highlighting, source filtering) is treated as plain options:
# see _check_options.

# Parts of a body that also apply to "top_hits" and "inner_hits".
my %HITS = (
    (
        map { $_ => \&_check_options }
            qw( _source docvalue_fields fields highlight stored_fields )
    ),
    (
        map { $_ => \&_check_scalar }
            qw( explain from seq_no_primary_term size track_scores version )
    ),
    sort => \&_check_sort,
);

my %INNER_HITS
    = ( %HITS, map { $_ => \&_check_scalar } qw( ignore_unmapped name ) );

my %BODY = (
    %HITS,
    ( map { $_ => \&_check_query } qw( post_filter query ) ),
    ( map { $_ => \&_check_aggs } qw( aggregations aggs ) ),
    (
        map { $_ => \&_check_scalar }
            qw( min_score terminate_after timeout track_total_hits )
    ),
    collapse     => \&_check_collapse,
    search_after => \&_check_values,
);

# Queries whose arguments are fields and plain options.
my %LEAF_QUERY = map { $_ => 1 } qw(
    combined_fields
    exists
    fuzzy
    geo_bounding_box
    geo_distance
    ids
    match
    match_all
    match_bool_prefix
    match_none
    match_phrase
    match_phrase_prefix
    multi_match
    prefix
    query_string
    range
    regexp
    simple_query_string
    term
    wildcard
);

# Queries that contain other queries: the arguments that hold them, and the
# other arguments they take.
my %COMPOUND_QUERY = (
    bool => {
        queries => [qw( filter must must_not should )],
        options =>
            [qw( _name adjust_pure_negative boost minimum_should_match )],
    },
    boosting => {
        queries => [qw( negative positive )],
        options => [qw( _name boost negative_boost )],
    },
    constant_score => {
        queries => [qw( filter )],
        options => [qw( _name boost )],
    },
    dis_max => {
        queries => [qw( queries )],
        options => [qw( _name boost tie_breaker )],
    },
    function_score => {
        queries => [qw( query )],
        options => [ qw(
            _name boost boost_mode exp field_value_factor gauss linear
            max_boost min_score random_score score_mode weight
        ) ],
    },
    nested => {
        queries => [qw( query )],
        options => [qw( _name boost ignore_unmapped path score_mode )],
    },
);

# What one entry of function_score's "functions" may hold besides "filter".
my @SCORE_FUNCTION
    = qw( exp field_value_factor gauss linear random_score weight );

# Aggregations whose arguments are fields and plain options.
my %PLAIN_AGG = map { $_ => 1 } qw(
    auto_date_histogram
    avg
    avg_bucket
    bucket_sort
    cardinality
    composite
    cumulative_sum
    date_histogram
    date_range
    derivative
    extended_stats
    extended_stats_bucket
    global
    histogram
    max
    max_bucket
    min
    min_bucket
    missing
    nested
    percentile_ranks
    percentiles
    percentiles_bucket
    range
    rare_terms
    reverse_nested
    stats
    stats_bucket
    sum
    sum_bucket
    terms
    value_count
    weighted_avg
);

# Options that are never accepted, whatever they belong to. Keys are compared
# in lower case and without underscores, to cover alternative spellings.
my %FORBIDDEN_OPTION = map { $_ => 1 } qw(
    index
    indexedshape
    innerhits
    morelikethis
    must
    mustnot
    percolate
    should
    targetindex
    wrapper
);

sub _build_clean_query {
    my ($self) = @_;
    my $search = $self->query
        or return;

    _scan_hash_tree($search);
    _check_keys( $search, \%BODY, 'body' );

    return $search;
}

sub _reject {
    my ($name) = @_;
    MetaCPAN::Server::QuerySanitizer::Error->throw(
        message => qq[Parameter "$name" not allowed], );
}

# Scripts are refused wherever they appear: "script", "script_fields",
# "script_score", "scripted_metric", "bucket_script", "_script", ...
sub _scan_hash_tree {
    my ($struct) = @_;

    if ( is_hashref($struct) ) {
        for my $k ( keys %$struct ) {
            _reject('script')
                if $k
                =~ /(?:(?:\A|_)script|(?<=[a-z])Script)(?:ed)?(?:_|\z|(?=[A-Z]))/;
            _scan_hash_tree( $struct->{$k} );
        }
    }
    elsif ( is_arrayref($struct) ) {
        _scan_hash_tree($_) for @$struct;
    }
}

# JSON booleans are objects, and count as scalars here.
sub _is_struct {
    my ($value) = @_;
    return is_hashref($value) || is_arrayref($value);
}

sub _list {
    my ($value) = @_;
    return is_arrayref($value) ? @$value : $value;
}

sub _check_keys {
    my ( $hash, $known, $name ) = @_;
    _reject($name) if !is_hashref($hash);
    for my $key ( keys %$hash ) {
        my $check = $known->{$key} or _reject($key);
        $check->( $hash->{$key}, $key );
    }
}

sub _check_scalar {
    my ( $value, $name ) = @_;
    _reject($name) if _is_struct($value);
}

sub _check_values {
    my ( $value, $name ) = @_;
    _check_scalar( $_, $name ) for _list($value);
}

# Plain data: field names, values and settings. The keys are not checked
# against a list, but it must not hold anything that Elasticsearch would read
# as a query or as a reference to another index.
sub _check_options {
    my ($data) = @_;

    if ( is_hashref($data) ) {
        for my $key ( keys %$data ) {
            my $value = $data->{$key};
            ( my $plain = lc $key ) =~ tr/_//d;
            _reject($key)
                if $FORBIDDEN_OPTION{$plain}
                || ( $plain =~ /(?:query|queries|filters?)\z/
                && _is_struct($value) );
            _check_options($value);
        }
    }
    elsif ( is_arrayref($data) ) {
        _check_options($_) for @$data;
    }
}

sub _check_query {
    my ($query) = @_;
    _reject('query') if !is_hashref($query);

    for my $type ( keys %$query ) {
        my $args = $query->{$type};
        if ( $LEAF_QUERY{$type} ) {
            _check_options($args);
        }
        elsif ( $type eq 'terms' ) {
            _check_terms($args);
        }
        elsif ( $COMPOUND_QUERY{$type} ) {
            _check_compound_query( $type, $args );
        }
        else {
            _reject($type);
        }
    }
}

# { terms => { field => [ values ], boost => 1 } }
sub _check_terms {
    my ($args) = @_;
    _reject('terms') if !is_hashref($args);
    _check_values( $_, 'terms' ) for values %$args;
}

sub _check_compound_query {
    my ( $type, $args ) = @_;
    _reject($type) if !is_hashref($args);

    my $known = $COMPOUND_QUERY{$type};
    my %rest  = %$args;
    _check_query($_)
        for map { _list($_) }
        grep {defined} delete @rest{ @{ $known->{queries} } };

    if ( $type eq 'function_score' ) {
        my $functions = delete $rest{functions};
        for my $function ( defined $functions ? _list($functions) : () ) {
            _reject('functions') if !is_hashref($function);
            my %function = %$function;
            _check_query( delete $function{filter} )
                if defined $function{filter};
            _check_known_options( \%function, \@SCORE_FUNCTION );
        }
    }

    if ( $type eq 'nested' ) {
        my $inner_hits = delete $rest{inner_hits};
        _check_keys( $inner_hits, \%INNER_HITS, 'inner_hits' )
            if defined $inner_hits;
    }

    _check_known_options( \%rest, $known->{options} );
}

# Plain options whose names must be among those given.
sub _check_known_options {
    my ( $options, $known ) = @_;
    my %known = map { $_ => 1 } @$known;
    $known{$_} or _reject($_) for keys %$options;
    _check_options($options);
}

# { field => "name", inner_hits => { ... } or [ { ... } ] }
sub _check_collapse {
    my ( $collapse, $name ) = @_;
    _reject($name) if !is_hashref($collapse);

    my %rest = %$collapse;
    _check_keys( $_, \%INNER_HITS, 'inner_hits' )
        for grep {defined} _list( delete $rest{inner_hits} );
    _check_options( \%rest );
}

# { name => { type => { ... }, aggs => { ... } } }
sub _check_aggs {
    my ( $aggs, $name ) = @_;
    _reject($name) if !is_hashref($aggs);

    for my $agg ( values %$aggs ) {
        _reject($name) if !is_hashref($agg);

        for my $type ( keys %$agg ) {
            my $args = $agg->{$type};
            if ( $type eq 'aggs' || $type eq 'aggregations' ) {
                _check_aggs( $args, $type );
            }
            elsif ( $type eq 'meta' ) {

                # the caller's own data, which Elasticsearch only echoes
            }
            elsif ( $PLAIN_AGG{$type} ) {
                _check_options($args);
            }
            elsif ( $type eq 'filter' ) {
                _check_query($args);
            }
            elsif ( $type eq 'filters' ) {
                _reject($type) if !is_hashref($args);
                my %rest    = %$args;
                my $filters = delete $rest{filters};
                _check_query($_)
                    for is_hashref($filters)
                    ? values %$filters
                    : _list($filters);
                _check_options( \%rest );
            }
            elsif ( $type eq 'top_hits' ) {
                _check_keys( $args, \%HITS, $type );
            }
            else {
                _reject($type);
            }
        }
    }
}

# "field", { field => "desc" } or { field => { order => "desc", ... } }
sub _check_sort {
    my ($sort) = @_;

    for my $item ( _list($sort) ) {
        next            if !_is_struct($item);
        _reject('sort') if !is_hashref($item);

        for my $spec ( grep { _is_struct($_) } values %$item ) {
            _reject('sort') if !is_hashref($spec);
            my %rest = %$spec;
            _check_sort_nested( delete $rest{nested} )
                if defined $rest{nested};
            _check_options( \%rest );
        }
    }
}

sub _check_sort_nested {
    my ($nested) = @_;
    _reject('nested') if !is_hashref($nested);

    my %rest = %$nested;
    _check_query( delete $rest{filter} ) if defined $rest{filter};
    _check_sort_nested( delete $rest{nested} )
        if defined $rest{nested};
    _check_options( \%rest );
}

__PACKAGE__->meta->make_immutable;

{

    package MetaCPAN::Server::QuerySanitizer::Error;
    use Moose;
    extends 'Throwable::Error';
    __PACKAGE__->meta->make_immutable;
}

1;

use strict;
use warnings;
use experimental 'postderef';

use lib 't/lib';

use MetaCPAN::Server::Test qw( query );
use Test::More;

my $query = query()->author;

{
    my $email_authors = $query->by_email('test.user@example.com');

    is $email_authors->{authors}->@*, 1, 'found 1 author by email';

    is $email_authors->{authors}[0]{pauseid}, 'LOCAL',
        '... found correct author';
}

{
    my $email_authors = $query->by_email('local@cpan.org');

    is $email_authors->{authors}->@*, 1, 'found 1 author by cpan.org email';

    is $email_authors->{authors}[0]{pauseid}, 'LOCAL',
        '... found correct author';
}

done_testing();

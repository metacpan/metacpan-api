use strict;
use warnings;

## no critic (Modules::RequireFilenameMatchesPackage)
package Author;

use MetaCPAN::Moose;

use MetaCPAN::Types qw( ArrayRef Str );

has name => (
    is       => 'ro',
    isa      => Str,
    init_arg => 'name',
);

has email => (
    is       => 'ro',
    isa      => ArrayRef [Str],
    required => 1,
);

__PACKAGE__->meta->make_immutable;
1;

package main;

BEGIN { $ENV{EMAIL_SENDER_TRANSPORT} = 'Test' }

use Test::More;

use MetaCPAN::Model::Email::PAUSE ();

my $transport;
{
    my $new = Email::Sender::Transport::SMTP->can('new');
    no warnings 'redefine';
    *Email::Sender::Transport::SMTP::new = sub { $transport = $new->(@_) };
}

my $author = Author->new(
    name  => 'Olaf Alders',
    email => ['oalders@metacpan.org'],
);

my $email = MetaCPAN::Model::Email::PAUSE->new(
    author => $author,
    url    => URI->new('http://example.com'),
);

ok( $email->_email_body, 'email_body' );
like(
    $email->_email_body,
    qr/expire in 24 hours/,
    'email body mentions link expiry',
);
ok( $email->send, 'send email' );
note $email->_email_body;

my @messages = Email::Sender::Simple->default_transport->deliveries;
is( @messages, 1, '1 message sent' );

isa_ok( $transport, 'Email::Sender::Transport::SMTP', 'transport' );
ok( !$transport->debug, 'SMTP debug output is off' );

done_testing();
1;

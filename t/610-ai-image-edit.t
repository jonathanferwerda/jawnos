# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Intelligence.pm perl/help.pl
# covers:    ai_image_edit - the image-to-image half of the AI filter. The loader
#           maps the sub, an empty call and a missing model are reported as
#           errors, a model that goes through the chat layer is handed the
#           picture and its image part comes back as bytes, and the Plat Test
#           button for the Image-editing role proves the model returned a picture.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Mojo::UserAgent;
use Test::More;

require JawnOS::Domain::Loader;

ok( subs::provides('ai_image_edit'), 'the domain loader maps ai_image_edit' );

# Nothing to edit, or nothing to edit with.
my ( undef, undef, $err ) = subs::ai_image_edit({});
like( $err || '', qr/no prompt/, 'an empty request is refused for want of a prompt' );

{
	local *subs::setting_grabber = sub { '' };
	local *subs::settings_grabber = sub { {} };
	my ( undef, undef, $missing ) = subs::ai_image_edit({ prompt => 'Make the square blue.', image => 'QUJD' });
	like( $missing || '', qr/no image editing model is set/, 'a request with no model and no setting explains where to set one' );
}

# Any model that is not one of the dedicated editors goes through the chat
# layer: the message must carry the image, and its image part is the answer.
{
	my @calls;
	local *subs::ai_chat_parts = sub {
		push @calls, [ @_ ];
		return ( [ { type => 'image', data => 'QUJD', mime => 'image/png' } ], undef );
	};
	my ( $bytes, $mime, $chat_err ) = subs::ai_image_edit({
		prompt => 'Make the square blue.',
		image  => 'QUJD',
		mime   => 'image/png',
		model  => 'openrouter:google/gemini-2.5-flash-image',
	});
	is( $bytes, 'ABC', 'the image part is decoded to the edited picture' );
	is( $mime, 'image/png', 'and keeps its mime type' );
	ok( !defined $chat_err, 'with no error' );
	ok( @calls == 1, 'the chat layer was asked once' );
	my $message = $calls[0][1][0] || {};
	ok( ref $message->{'images'} eq 'ARRAY' && @{ $message->{'images'} },
		'the message carried the picture to edit' );
}

# The Plat Test button for the Image-editing role reports a returned picture.
{
	local *subs::ai_image_edit = sub { return ( 'PNG', 'image/png', undef ) };
	my ( $ok, $message ) = subs::ai_model_test('openai:gpt-image-1', 'image_edit_assistant');
	ok( $ok, 'the image-edit test passes when the model answers with a picture' );
	like( $message || '', qr/returned an image/, 'and says the model returned an image' );
}

done_testing();

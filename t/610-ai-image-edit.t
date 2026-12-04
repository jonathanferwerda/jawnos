# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Intelligence.pm perl/help.pl
# covers:    ai_image_edit - the image-to-image half of the AI filter. The loader
#           maps the sub, an empty call and a missing model are reported as
#           errors, a model that goes through the chat layer is handed the
#           picture and its image part comes back as bytes, the "how much to
#           change" strength is spelled out as a percentage for the models that
#           only read the prompt, and the Plat Test button for the Image-editing
#           role proves the model returned a picture.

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

# The "how much to change" slider has to reach the models that have no native
# strength field. The chat layer is handed the composed instruction, with the
# percentage rounded from the same 0.05..0.95 range Cloudflare is sent.
{
	my @contents;
	local *subs::ai_chat_parts = sub {
		push @contents, $_[1][0]{'content'};
		return ( [ { type => 'image', data => 'QUJD', mime => 'image/png' } ], undef );
	};
	my %base = (
		prompt => 'Make the square blue.',
		image  => 'QUJD',
		mime   => 'image/png',
		model  => 'openrouter:google/gemini-2.5-flash-image',
	);
	subs::ai_image_edit({ %base, strength => 0.65 });
	like( $contents[0] || '', qr/Change about 65% of the picture/,
		'an explicit strength is spelled out as a percentage' );
	like( $contents[0] || '', qr/Keep the composition and every part of the picture the request does not mention unchanged\./,
		'and the unchanged-composition sentence still follows it' );

	subs::ai_image_edit({ %base });
	unlike( $contents[1] || '', qr/Change about \d+% of the picture/,
		'no strength supplied adds no percentage sentence' );
	like( $contents[1] || '', qr/Keep the composition and every part/,
		'while the request itself still carries the unchanged-composition rule' );
	like( $contents[1] || '', qr/^Make the square blue\./, 'and the caller\'s words lead the prompt' );

	subs::ai_image_edit({ %base, strength => 0.02 });
	like( $contents[2] || '', qr/Change about 5% of the picture/,
		'a strength below the range is described as the 5% floor' );
	subs::ai_image_edit({ %base, strength => 1.5 });
	like( $contents[3] || '', qr/Change about 95% of the picture/,
		'and one above it as the 95% ceiling' );
}

# OpenAI's edit endpoint and Google's generateContent have no seam to stub
# without a network, so pin them at the source: each branch sends the composed
# prompt, and Cloudflare keeps its native strength field beside it.
{
	open my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Evaluation.pm" or die "open Evaluation.pm: $!";
	my $source = do { local $/; <$fh> };
	close $fh;
	my $start = index( $source, 'sub ai_image_edit' );
	my $end   = index( $source, 'sub ai_text_to_media', $start );
	ok( $start >= 0 && $end > $start, 'the ai_image_edit source is there to inspect' );
	my $fn = substr( $source, $start, $end - $start );
	like( $fn, qr/prompt\s*=>\s*\$ask\b/, 'the OpenAI edit body sends the composed prompt' );
	like( $fn, qr/text\s*=>\s*\$ask\b/, 'the Google turn sends the composed prompt' );
	like( $fn, qr/content\s*=>\s*\$ask\b/, 'and so does the chat fallback' );
	like( $fn, qr/prompt\s*=>\s*\$ask,\s*image\s*=>\s*\$image,\s*strength\s*=>\s*\$strength/,
		'Cloudflare keeps its native strength field alongside the composed prompt' );
}

# The Plat Test button for the Image-editing role reports a returned picture.
{
	local *subs::ai_image_edit = sub { return ( 'PNG', 'image/png', undef ) };
	my ( $ok, $message ) = subs::ai_model_test('openai:gpt-image-1', 'image_edit_assistant');
	ok( $ok, 'the image-edit test passes when the model answers with a picture' );
	like( $message || '', qr/returned an image/, 'and says the model returned an image' );
}

done_testing();

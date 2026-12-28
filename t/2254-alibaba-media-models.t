#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/Device2.pm
# covers:    the Alibaba Token Plan subscription's native media endpoints: image
#           generation and image editing through multimodal-generation, speech
#           synthesis through SpeechSynthesizer, and video through the async
#           video-synthesis submit plus /api/v1/tasks poll. Each returns bytes
#           from the downloaded media URL, and the request carries the right
#           model, prompt, headers and payload shape.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Mojo::UserAgent;
use Test::More;
use MIME::Base64 ();
use JSON::PP ();

# The media download guard resolves the returned host; keep this test offline by
# answering every lookup with one public address.
no warnings 'redefine';
local *Socket::getaddrinfo = sub { return (0, { addr => 'public' }); };
local *Socket::getnameinfo = sub { return (0, '93.184.216.34'); };

require JawnOS::Domain::Loader;

package FakeMediaRes;
sub new { my ( $class, $code, $body, $json, $ct ) = @_; bless { code => $code, body => $body, json => $json, ct => $ct || 'application/json' }, $class }
sub is_success { $_[0]->{'code'} >= 200 && $_[0]->{'code'} < 300 }
sub code { $_[0]->{'code'} }
sub body { $_[0]->{'body'} }
sub json { $_[0]->{'json'} }
sub headers { $_[0] }
sub content_type { $_[0]->{'ct'} }

package FakeMediaTx;
sub new { my ( $class, $res, $err ) = @_; bless { res => $res, err => $err }, $class }
sub res { $_[0]->{'res'} }
sub error { $_[0]->{'err'} }

package FakeMediaUA;
sub new { my ( $class, @responses ) = @_; bless { responses => [ @responses ], requests => [], max_redirects => 5 }, $class }
sub queue { my $self = shift; push @{ $self->{'responses'} }, @_; return $self }
sub requests { $_[0]->{'requests'} }
sub max_redirects { my ( $self, $value ) = @_; $self->{'max_redirects'} = $value if defined $value; return $self->{'max_redirects'} }
sub post {
	my ( $self, $url, $headers, $format, $payload ) = @_;
	push @{ $self->{'requests'} }, { method => 'post', url => $url, headers => $headers, payload => $payload };
	my $res = shift @{ $self->{'responses'} };
	return FakeMediaTx->new( $res, undef );
}
sub get {
	my ( $self, $url, $headers ) = @_;
	push @{ $self->{'requests'} }, { method => 'get', url => $url, headers => $headers };
	my $res = shift @{ $self->{'responses'} };
	return FakeMediaTx->new( $res, undef );
}

package main;

# ---- image generation -------------------------------------------------------
{
	my $ua = FakeMediaUA->new(
		FakeMediaRes->new( 200, '', { output => { choices => [ { message => { content => [ { image => 'https://example.com/img.png' } ] } } ] } } ),
		FakeMediaRes->new( 200, 'PNG-BYTES', undef, 'image/png' ),
	);
	local *Mojo::UserAgent::new = sub { return $ua };
	local *subs::ai_key_settings = sub { ('alibaba_subscription_key') };
	local *subs::settings_grabber = sub { { alibaba_subscription_key => 'sk-sp-test' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	my ( $bytes, $mime, $err ) = subs::ai_text_to_image({
		prompt => 'a red square',
		model  => 'alibaba_subscription:qwen-image-3.0-pro',
		width  => 1024,
		height => 1024,
	});
	ok( !$err, 'image generation answers without an error' ) or diag('image error: ' . ( $err // 'undef' ));
	is( $bytes, 'PNG-BYTES', 'the image bytes were fetched from the returned URL' );
	is( $mime, 'image/png', 'with its mime type' );
	my $post = $ua->requests->[0];
	like( $post->{'url'}, qr{/api/v1/services/aigc/multimodal-generation/generation\z},
		'it posts to the multimodal-generation endpoint' );
	is( $post->{'headers'}->{'Authorization'}, 'Bearer sk-sp-test', 'with the subscription key' );
	is( $post->{'payload'}->{'model'}, 'qwen-image-3.0-pro', 'and the bare model id' );
	is( $post->{'payload'}->{'input'}->{'messages'}->[0]->{'content'}->[0]->{'text'}, 'a red square',
		'with the prompt in the message content' );
	is( $post->{'payload'}->{'parameters'}->{'size'}, '1024*1024', 'and the requested canvas size' );
}

# ---- image editing ----------------------------------------------------------
{
	my $ua = FakeMediaUA->new(
		FakeMediaRes->new( 200, '', { output => { choices => [ { message => { content => [ { image => 'https://example.com/edited.png' } ] } } ] } } ),
		FakeMediaRes->new( 200, 'EDITED', undef, 'image/png' ),
	);
	local *Mojo::UserAgent::new = sub { return $ua };
	local *subs::ai_key_settings = sub { ('alibaba_subscription_key') };
	local *subs::settings_grabber = sub { { alibaba_subscription_key => 'sk-sp-test' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	my ( $bytes, $mime, $err ) = subs::ai_image_edit({
		prompt => 'Make the square blue.',
		image  => 'QUJD',
		mime   => 'image/png',
		model  => 'alibaba_subscription:qwen-image-3.0-pro',
	});
	ok( !$err, 'image editing answers without an error' ) or diag('edit error: ' . ( $err // 'undef' ));
	is( $bytes, 'EDITED', 'the edited picture comes back' );
	is( $mime, 'image/png', 'with its mime type' );
	my $post = $ua->requests->[0];
	like( $post->{'url'}, qr{/api/v1/services/aigc/multimodal-generation/generation\z},
		'editing uses the multimodal-generation endpoint' );
	my $content = $post->{'payload'}->{'input'}->{'messages'}->[0]->{'content'};
	is( $content->[0]->{'image'}, 'data:image/png;base64,QUJD', 'the picture rides as a data URL' );
	like( $content->[1]->{'text'}, qr/^Make the square blue\./, 'and the instruction follows it' );
}

# ---- speech synthesis -------------------------------------------------------
{
	my $ua = FakeMediaUA->new(
		FakeMediaRes->new( 200, '', { output => { audio => { url => 'https://example.com/ok.mp3' } } } ),
		FakeMediaRes->new( 200, 'MP3-BYTES', undef, 'audio/mpeg' ),
	);
	local *Mojo::UserAgent::new = sub { return $ua };
	local *subs::ai_key_settings = sub { ('alibaba_subscription_key') };
	local *subs::settings_grabber = sub { { alibaba_subscription_key => 'sk-sp-test' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	my ( $bytes, $mime, $err ) = subs::ai_text_to_media('audio', {
		prompt => 'Say the word OK.',
		model  => 'alibaba_subscription:qwen-audio-3.0-tts-plus',
	});
	ok( !$err, 'speech synthesis answers without an error' ) or diag('audio error: ' . ( $err // 'undef' ));
	is( $bytes, 'MP3-BYTES', 'the audio bytes were fetched from the returned URL' );
	is( $mime, 'audio/mpeg', 'with its mime type' );
	my $post = $ua->requests->[0];
	like( $post->{'url'}, qr{/api/v1/services/audio/tts/SpeechSynthesizer\z},
		'it posts to the SpeechSynthesizer endpoint' );
	is( $post->{'payload'}->{'model'}, 'qwen-audio-3.0-tts-plus', 'with the speech model id' );
	is( $post->{'payload'}->{'input'}->{'text'}, 'Say the word OK.', 'and the text to synthesize' );
	is( $post->{'payload'}->{'input'}->{'format'}, 'mp3', 'asking for mp3 by default' );
}

# ---- video generation -------------------------------------------------------
{
	my $ua = FakeMediaUA->new(
		FakeMediaRes->new( 200, '', { output => { task_id => 'task-1', task_status => 'PENDING' } } ),
		FakeMediaRes->new( 200, '', { output => { task_status => 'SUCCEEDED', video_url => 'https://example.com/clip.mp4' } } ),
		FakeMediaRes->new( 200, 'MP4-BYTES', undef, 'video/mp4' ),
	);
	local *Mojo::UserAgent::new = sub { return $ua };
	local *subs::ai_key_settings = sub { ('alibaba_subscription_key') };
	local *subs::settings_grabber = sub { { alibaba_subscription_key => 'sk-sp-test' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	my ( $bytes, $mime, $err ) = subs::ai_text_to_media('video', {
		prompt => 'a red square for one second',
		model  => 'alibaba_subscription:happyhorse-1.1-t2v',
	});
	ok( !$err, 'video generation answers without an error' ) or diag('video error: ' . ( $err // 'undef' ));
	is( $bytes, 'MP4-BYTES', 'the video bytes were fetched from the returned URL' );
	is( $mime, 'video/mp4', 'with its mime type' );
	my $submit = $ua->requests->[0];
	like( $submit->{'url'}, qr{/api/v1/services/aigc/video-generation/video-synthesis\z},
		'it submits to the video-synthesis endpoint' );
	is( $submit->{'headers'}->{'X-DashScope-Async'}, 'enable', 'with async mode enabled' );
	is( $submit->{'payload'}->{'model'}, 'happyhorse-1.1-t2v', 'and the video model id' );
	is( $submit->{'payload'}->{'input'}->{'prompt'}, 'a red square for one second', 'carrying the prompt' );
	my $poll = $ua->requests->[1];
	like( $poll->{'url'}, qr{/api/v1/tasks/task-1\z}, 'it polls the returned task id' );
	is( $poll->{'headers'}->{'Authorization'}, 'Bearer sk-sp-test', 'with the subscription key' );
}

# ---- Cloudflare Workers AI image generation keeps the provider's mime ----------
{
	my $ua = FakeMediaUA->new(
		FakeMediaRes->new( 200, 'JPEG-BYTES', undef, 'image/jpeg' ),
	);
	local *Mojo::UserAgent::new = sub { return $ua };
	local *subs::ai_key_settings = sub { ('cloudflare_account', 'cloudflare_token') };
	local *subs::settings_grabber = sub { { text_to_image_assistant => '@cf/leonardo/phoenix-1.0', cloudflare_account => 'acct', cloudflare_token => 'tok' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	my ( $bytes, $mime, $err ) = subs::ai_text_to_image({
		prompt => 'a red square',
		model  => '@cf/leonardo/phoenix-1.0',
	});
	ok( !$err, 'Cloudflare image generation answers without an error' ) or diag('cloudflare error: ' . ( $err // 'undef' ));
	is( $bytes, 'JPEG-BYTES', 'the provider bytes come back untouched' );
	is( $mime, 'image/jpeg', 'with the content type the provider declared, not always PNG' );
	my $post = $ua->requests->[0];
	like( $post->{'url'}, qr{/ai/run/\@cf/leonardo/phoenix-1\.0\z}, 'it posts to the Workers AI run endpoint' );
	is( $post->{'headers'}->{'Authorization'}, 'Bearer tok', 'with the token' );
	is( $post->{'payload'}->{'prompt'}, 'a red square', 'and the prompt' );
}

# ---- a JSON-envelope Cloudflare model (flux) decodes result.image ------------
{
	my $jpeg = "\xff\xd8\xff\xe0" . ( 'J' x 16 );
	my $ua = FakeMediaUA->new(
		FakeMediaRes->new( 200, JSON::PP::encode_json({ result => { image => MIME::Base64::encode_base64( $jpeg, '' ) }, success => JSON::PP::true }), undef, 'application/json' ),
	);
	local *Mojo::UserAgent::new = sub { return $ua };
	local *subs::ai_key_settings = sub { ('cloudflare_account', 'cloudflare_token') };
	local *subs::settings_grabber = sub { { text_to_image_assistant => '@cf/black-forest-labs/flux-1-schnell', cloudflare_account => 'acct', cloudflare_token => 'tok' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	my ( $bytes, $mime, $err ) = subs::ai_text_to_image({
		prompt => 'a sunny landscape',
		model  => '@cf/black-forest-labs/flux-1-schnell',
	});
	ok( !$err, 'the JSON-envelope model answers without an error' ) or diag('flux error: ' . ( $err // 'undef' ));
	is( $bytes, $jpeg, 'the base64 result.image is decoded to the image bytes' );
	is( $mime, 'image/jpeg', 'and the format is read from the bytes' );
}

done_testing();

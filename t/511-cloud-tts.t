# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Say.pm templates/configure/misc_setting_list.html.ep perl/help/topics_configure.pl perl/utility_jobs.pl perl/gb/01_state_and_defaults.pl
# covers:    The pure text-to-speech registry and request builder - which models
#           each provider offers, the OpenAI-compatible and Cloudflare payload
#           shapes, the base64 audio decode, and the audio-gen task mapping.
#           No network and no real secrets: the settings reader is stubbed.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use MIME::Base64 qw(encode_base64);
use File::Slurp qw(read_file);

require JawnOS::Domain::Device2;
require JawnOS::Domain::Evaluation;

my %fixture = (
	openai_key         => 'sk-fixture-openai',
	groq_key           => 'gsk-fixture-groq',
	cloudflare_account => 'acct-fixture',
	cloudflare_token   => 'cf-fixture-token',
);

{
	no warnings 'redefine';
	local *subs::suds_grabber    = sub { return {} };
	local *subs::note_decrypter  = sub { return $_[1] };
	local *subs::settings_grabber = sub { return { %fixture } };
	# A process with the Domain Loader loaded reads settings through setting_grabber
	# (Device2's live branch now loads Name.pm instead of taking the dead fallback),
	# so stub that reader with the same fixture too.
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		my $key = ref($o) eq 'HASH' ? ($o->{'setting'} // '') : '';
		return exists $fixture{$key} ? $fixture{$key} : undef;
	};

	# --- the registry lists every known model, keyed by provider ---------------
	is( scalar @{ $subs::ai_tts_models{'openai'} }, 3, 'OpenAI offers three speech models' );
	is( scalar @{ $subs::ai_tts_models{'groq'} },   1, 'Groq offers Orpheus' );
	is( scalar @{ $subs::ai_tts_models{'cloudflare'} }, 4, 'Cloudflare offers four speech models' );

	# --- an OpenAI-compatible request looks like /audio/speech -----------------
	{
		my $req = subs::ai_text_to_speech_request('openai:tts-1', 'hello there');
		isa_ok($req, 'HASH');
		is( $req->{'provider'}, 'openai', 'a prefixed model names OpenAI' );
		is( $req->{'model'}, 'tts-1', 'and carries the real model' );
		like( $req->{'url'}, qr{api\.openai\.com/v1/audio/speech\z}, 'at the speech endpoint' );
		is( $req->{'headers'}{'Authorization'}, 'Bearer sk-fixture-openai', 'with the OpenAI key' );
		is( $req->{'decode'}, 'raw', 'the body is the audio itself' );
		is( $req->{'payload'}{'model'}, 'tts-1', 'the payload names the model' );
		is( $req->{'payload'}{'input'}, 'hello there', 'and carries the words unchanged' );
		is( $req->{'payload'}{'voice'}, 'alloy', 'with the OpenAI default voice' );
		is( $req->{'payload'}{'response_format'}, 'wav', 'and asks for a WAV' );
	}

	# --- a bare model is still OpenAI ------------------------------------------
	{
		my $req = subs::ai_text_to_speech_request('gpt-4o-mini-tts', 'hi');
		is( $req->{'provider'}, 'openai', 'a bare model is OpenAI' );
		is( $req->{'payload'}{'model'}, 'gpt-4o-mini-tts', 'and keeps its name' );
	}

	# --- Groq Orpheus ----------------------------------------------------------
	{
		my $req = subs::ai_text_to_speech_request('groq:canopylabs/orpheus-v1-english', 'hi');
		is( $req->{'provider'}, 'groq', 'a prefixed model names Groq' );
		like( $req->{'url'}, qr{api\.groq\.com/openai/v1/audio/speech\z}, 'at Groq\'s speech endpoint' );
		is( $req->{'headers'}{'Authorization'}, 'Bearer gsk-fixture-groq', 'with the Groq key' );
		is( $req->{'payload'}{'model'}, 'canopylabs/orpheus-v1-english', 'the payload names Orpheus' );
		is( $req->{'payload'}{'voice'}, 'hannah', 'with an Orpheus voice' );
	}

	# --- the retired PlayAI name still resolves --------------------------------
	{
		my ($provider, $real) = subs::ai_tts_provider('groq:playai-tts');
		is( $provider, 'groq', 'PlayAI is a Groq model' );
		is( $real, 'canopylabs/orpheus-v1-english', 'mapped to its replacement' );
	}

	# --- Cloudflare Workers AI ------------------------------------------------
	{
		my $req = subs::ai_text_to_speech_request('cloudflare:@cf/myshell-ai/melotts', 'hello');
		isa_ok($req, 'HASH');
		is( $req->{'provider'}, 'cloudflare', 'the model names Cloudflare' );
		like( $req->{'url'}, qr{api\.cloudflare\.com/client/v4/accounts/acct-fixture/ai/run/\@cf/myshell-ai/melotts\z},
			'at the account\'s ai/run path' );
		is( $req->{'headers'}{'Authorization'}, 'Bearer cf-fixture-token', 'with the Cloudflare token' );
		is( $req->{'headers'}{'Content-Type'}, 'application/json', 'and a JSON content type' );
		is( $req->{'decode'}, 'json_audio', 'the body is JSON holding audio' );
		is( $req->{'payload'}{'prompt'}, 'hello', 'MeloTTS takes a prompt' );
		is( $req->{'payload'}{'lang'}, 'en', 'and an English language' );

		my $aura = subs::ai_text_to_speech_request('cloudflare:@cf/deepgram/aura-2-es', 'hola');
		is( $aura->{'payload'}{'text'}, 'hola', 'an Aura model takes text' );
		ok( !exists $aura->{'payload'}{'prompt'}, 'and not a prompt' );
		like( $aura->{'url'}, qr{/ai/run/\@cf/deepgram/aura-2-es\z}, 'at the Aura model path' );
	}

	# --- a missing key forms no request ---------------------------------------
	{
		local *subs::settings_grabber = sub { return { cloudflare_account => 'acct-fixture' } };
		my @none = subs::ai_text_to_speech_request('cloudflare:@cf/myshell-ai/melotts', 'hi');
		is( scalar @none, 0, 'a Cloudflare account without a token makes no request' );
	}

	# --- the options list offers only populated providers ---------------------
	{
		my $options = subs::ai_tts_options();
		isa_ok($options, 'ARRAY');
		my %value = map { $_->{'value'} => $_ } @$options;
		ok( $value{'openai:tts-1'},                'OpenAI speech is offered' );
		ok( $value{'openai:gpt-4o-mini-tts'},      'including the mini model' );
		ok( $value{'groq:canopylabs/orpheus-v1-english'}, 'Groq speech is offered' );
		ok( $value{'cloudflare:@cf/myshell-ai/melotts'},  'Cloudflare speech is offered' );
		like( $value{'openai:tts-1'}{'label'}, qr/^OpenAI · /, 'the label names the provider' );

		local *subs::settings_grabber = sub { return {} };
		local *subs::setting_grabber = sub { return undef };
		is_deeply( subs::ai_tts_options(), [], 'no keys means no speech options' );
	}

	# --- the label the Misc panel shows for a saved model ----------------------
	is( subs::ai_tts_label('groq:playai-tts'), 'Groq · Orpheus v1 English',
		'a retired PlayAI value is labelled as the Orpheus model that answers' );
	is( subs::ai_tts_label('cloudflare:@cf/deepgram/aura-2-en'), 'Cloudflare · Deepgram Aura 2 English',
		'and an Aura-2 value gets its picker label' );
	is( subs::ai_tts_label('tts-1'), 'OpenAI · TTS 1', 'a bare OpenAI model too' );
	is( subs::ai_tts_label(''), '', 'no model has no label' );

	# --- the picker follows the daily live list --------------------------------
	{
		local *subs::cache_get = sub { return {
			checked => { cloudflare => 1, groq => 1 },
			models  => {
				cloudflare => { '@cf/deepgram/aura-2-en' => 1 },
				groq       => { 'canopylabs/orpheus-v1-english' => 1 },
			},
		} };
		my %v = map { $_->{'value'} => 1 } @{ subs::ai_tts_options() };
		ok( $v{'cloudflare:@cf/deepgram/aura-2-en'}, 'a model on the live Cloudflare list is offered' );
		ok( !$v{'cloudflare:@cf/myshell-ai/melotts'}, 'MeloTTS drops out when Cloudflare no longer lists it' );
		ok( $v{'groq:canopylabs/orpheus-v1-english'}, 'a model on the live Groq list is offered' );
		ok( $v{'openai:tts-1'}, 'a provider not yet probed keeps its static shelf' );
	}

	# --- the daily refresh caches what each provider lists ---------------------
	{
		my $saved;
		local *subs::ai_key_settings = sub { return () };
		local *subs::rightNow = sub { return 1_700_000_000_000 };
		local *subs::cache_get = sub { return undef };
		local *subs::settings_grabber = sub { return { cloudflare_account => 'acct', cloudflare_token => 'tok' } };
		local *subs::suds_grabber = sub { return {} };
		local *subs::note_decrypter = sub { return $_[1] };
		local *subs::cloudflare_model_list = sub { return [
			{ name => '@cf/deepgram/aura-2-en', model => '@cf/deepgram/aura-2-en' },
			{ name => '@cf/deepgram/aura-1',    model => '@cf/deepgram/aura-1' },
		] };
		local *subs::cache_set = sub { $saved = $_[1]; return 1 };
		my $r = subs::ai_tts_models_refresh();
		ok( $r->{'checked'}->{'cloudflare'}, 'Cloudflare is marked checked' );
		ok( $r->{'models'}->{'cloudflare'}->{'@cf/deepgram/aura-2-en'}, 'Aura 2 is kept' );
		ok( !$r->{'models'}->{'cloudflare'}->{'@cf/myshell-ai/melotts'}, 'MeloTTS is not' );
		ok( $saved && $saved->{'checked'}->{'cloudflare'}, 'and the result is cached for the picker' );
	}
}

# --- decoding the response body ---------------------------------------------
{
	my $raw = "ID3\x00\x01raw-audio-bytes";
	my $b64 = encode_base64($raw, '');

	my ($bytes, $mime, $err) = subs::ai_tts_decode_body('audio/mpeg', $raw);
	is( $bytes, $raw, 'a body the provider labels audio survives unchanged' );
	is( $mime, 'audio/mpeg', 'with its own mime type' );
	is( $err, undef, 'and no error' );

	($bytes, $mime, $err) = subs::ai_tts_decode_body('application/octet-stream', $raw);
	is( $bytes, $raw, 'a non-JSON body is already audio' );

	($bytes, $mime, $err) = subs::ai_tts_decode_body('application/json', '{"result":{"audio":"' . $b64 . '"}}');
	is( $bytes, $raw, 'JSON result.audio decodes to the raw bytes' );
	is( $mime, 'audio/wav', 'with a WAV default' );

	($bytes) = subs::ai_tts_decode_body('application/json', '{"result":"' . $b64 . '"}');
	is( $bytes, $raw, 'a bare result string decodes too' );

	($bytes) = subs::ai_tts_decode_body('application/json', '{"audio":"' . $b64 . '"}');
	is( $bytes, $raw, 'and a top-level audio field' );

	($bytes, $mime, $err) = subs::ai_tts_decode_body('application/json', '{"success":true}');
	is( $bytes, undef, 'a JSON answer without audio has no bytes' );
	like( $err, qr/no audio/, 'and says so' );
}

# --- TTS is audio generation, not speech-in --------------------------------
is( join('+', subs::ai_model_caps_by_task('text-to-speech')), 'audio-gen',
	'the text-to-speech task is audio-gen' );
is( join('+', subs::ai_model_caps_by_task('Text-to-Speech')), 'audio-gen',
	'even in title case' );
is( join('+', subs::ai_model_caps_by_task('tts')), 'audio-gen',
	'and the short tts task' );
is( join('+', subs::ai_model_caps_by_task('speech recognition')), 'audio',
	'plain speech recognition is still speech-in' );

# --- the fallback is named, and a provider failure is logged -----------------
my $ui = read_file('templates/configure/misc_setting_list.html.ep');
like($ui, qr/<b>Fallback voice<\/b>/, 'Misc names the fallback voice');
like($ui, qr/subs::ai_tts_label\(\$reply_fallback\)/, 'including the reply cloud fallback label');
like($ui, qr/misc_voice_note/, 'with a note on what a cloud failure falls back to');
my $say = read_file('lib/JawnOS/Domain/Say.pm');
like($say, qr/voice: cloud .* failed:/, 'the desktop logs why a cloud voice fell back');
like($say, qr/voice: chosen cloud .* failed:/, 'and so does the reply path');
my $help = read_file('perl/help/topics_configure.pl');
like($help, qr/Fallback voice names this machine/, 'the Help topic explains it too');
like($help, qr/checked against live model lists once a day/, 'and that the cloud list is refreshed daily');
like($ui, qr/refreshed from each provider daily/, 'the Misc note says the cloud list is refreshed');
my $util = read_file('perl/utility_jobs.pl');
like($util, qr/ai_tts_models_refresh/, 'the daily utility job refreshes the provider lists');
my $state = read_file('perl/gb/01_state_and_defaults.pl');
like($state, qr/'ai_models_refresh' => \{ interval => 24 \* 60 \* 60/, 'on a 24-hour interval');

done_testing();

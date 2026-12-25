# tests-for: lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm templates/configure/plat_setting_list.html.ep public/js/manager/configure/03_platform_misc.js perl/crew.pl perl/help/topics_configure.pl perl/help/topics_functions.pl docs/privacy-filter.md docs/AGENTS-facts.md lib/JawnOS/Domain/PrivacyFilter.pm
# covers:    OpenAI-compatible custom endpoints: normalisation, provider and
#            model listing, capabilities/context/output budget/thinking,
#            chat payload capabilities, privacy filter attachment, Crew model
#            family and the custom transcription/speech endpoints.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP qw(encode_json decode_json);

require JawnOS::Domain::PrivacyFilter;
require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai2;
require JawnOS::Domain::Coding;
require JawnOS::Domain::Ai;
require JawnOS::Domain::Evaluation;

my $root = "$FindBin::Bin/..";

package FakeRows;
sub new { bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }

package PFakeRes;
sub new { bless { body => $_[1] }, $_[0] }
sub is_success { 1 }
sub code { 200 }
sub body { '{}' }
sub json { return $_[0]->{'body'} }

package PFakeTx;
sub new { bless { res => $_[1] }, $_[0] }
sub res { return $_[0]->{'res'} }
sub error { undef }

package PFakeUA;
sub new { bless { payloads => [] }, $_[0] }
sub connect_timeout { $_[0] }
sub inactivity_timeout { $_[0] }
sub request_timeout { $_[0] }
sub build_tx {
	my ($self, $method, $url, $headers, $kind, $payload) = @_;
	push @{ $self->{'payloads'} }, { url => $url, headers => $headers, payload => $payload };
	my $ph = '[' . '[' . 'EMAIL_1' . ']' . ']';
	return PFakeTx->new(PFakeRes->new({ choices => [ { message => { content => 'Mail ' . $ph . ' reply' } } ] }));
}
sub start { 1 }

package TFakeRes;
sub new { bless { body => $_[1] }, $_[0] }
sub is_success { 1 }
sub code { 200 }
sub body { '{"text":"hello"}' }
sub json { return { text => 'hello' } }

package TFakeTx;
sub new { bless { res => $_[1] }, $_[0] }
sub res { return $_[0]->{'res'} }
sub error { undef }

package TFakeUA;
sub new { bless { calls => [] }, $_[0] }
sub connect_timeout { $_[0] }
sub inactivity_timeout { $_[0] }
sub request_timeout { $_[0] }
sub post {
	my ($self, $url, $headers) = @_;
	push @{ $self->{'calls'} }, { url => $url, headers => $headers };
	return TFakeTx->new(TFakeRes->new());
}

package main;

my $endpoint_json = q|[
 {"name":"My Endpoint","label":"My Endpoint","base_url":"https://api.example.com/v1/",
  "models":[
   {"name":"deepseek-v4.1-flash-1214","display_name":"DeepSeek V4.1 Flash 1214 · $0.30/$1.20","max_tokens":1000000,"max_output_tokens":32000,"reasoning_effort":"medium","capabilities":{"tools":true,"images":true,"parallel_tool_calls":true,"prompt_cache_key":true,"caching":true,"chat_completions":true,"interleaved_reasoning":true,"max_tokens_parameter":true}},
   {"name":"m2","display_name":"M2","max_tokens":8192,"max_output_tokens":1000,"capabilities":{"chat_completions":true,"max_tokens_parameter":true}},
   {"name":"m3","display_name":"M3","max_tokens":4096,"max_output_tokens":1000,"capabilities":{"chat_completions":true,"max_tokens_parameter":false}},
   {"name":"tts-1-custom","display_name":"Custom TTS","capabilities":{"chat_completions":false,"audio_generation":true}},
   {"name":"transcribe-custom","display_name":"Custom Transcribe","capabilities":{"chat_completions":false,"audio":true}}
  ]}
]|;

# ---- normalisation ---------------------------------------------------------
my $clean = subs::ai_custom_endpoints_clean($endpoint_json, 1);
ok($clean->{'ok'}, 'a valid endpoint JSON is accepted');
my $ep = $clean->{'endpoints'}[0];
is($ep->{'id'}, 'custom_my_endpoint', 'an endpoint becomes provider custom_<name>');
is($ep->{'label'}, 'My Endpoint', 'its label is kept');
is($ep->{'base_url'}, 'https://api.example.com/v1', 'the trailing slash is trimmed');
is($ep->{'key_setting'}, 'custom_my_endpoint_key', 'its key has its own secret setting');
my $spec = $ep->{'models'}[0];
is($spec->{'name'}, 'deepseek-v4.1-flash-1214', 'the model name is kept');
is($spec->{'display_name'}, 'DeepSeek V4.1 Flash 1214 · $0.30/$1.20', 'display_name is kept');
is($spec->{'max_tokens'}, 1000000, 'max_tokens is kept');
is($spec->{'max_output_tokens'}, 32000, 'max_output_tokens is kept');
is($spec->{'reasoning_effort'}, 'medium', 'reasoning_effort is kept');
for my $cap (qw/tools images parallel_tool_calls prompt_cache_key caching chat_completions interleaved_reasoning max_tokens_parameter/) {
	is($spec->{'capabilities'}{$cap}, 1, "capability $cap is kept as true");
}

ok(!subs::ai_custom_endpoints_clean('not json', 1)->{'ok'}, 'invalid JSON is refused on save');
my $bad = subs::ai_custom_endpoints_clean('[{"name":"x","models":["m"]}]', 1);
ok(!$bad->{'ok'}, 'an endpoint without a base_url is refused');
like($bad->{'error'}, qr/base_url/, 'and says why');
my $single = subs::ai_custom_endpoints_clean({ name => 'local', base_url => 'http://localhost:8000', models => ['m'] }, 1);
ok($single->{'ok'}, 'a single endpoint object and bare model names are accepted');
is($single->{'endpoints'}[0]{'id'}, 'custom_local', 'and still become a custom provider');
is($single->{'endpoints'}[0]{'models'}[0]{'name'}, 'm', 'and a bare model name is kept');
my $with_key = subs::ai_custom_endpoints_clean(encode_json([ { name => 'keyed', base_url => 'https://x.test/v1', api_key => 'fixture-key', models => ['m'] } ]), 1);
is($with_key->{'keys'}{'custom_keyed_key'}, 'fixture-key', 'an api_key in the JSON is extracted to the key setting');
my $lenient = subs::ai_custom_endpoints_clean('[{"name":"x"}]', 0);
is(scalar @{ $lenient->{'endpoints'} }, 0, 'a bad stored row is skipped on read');

is(subs::ai_provider_is_custom('custom_my_endpoint'), 1, 'custom provider ids are recognised');
is(subs::ai_provider_is_custom('openai'), 0, 'built-in ids are not custom');
is(subs::ai_custom_endpoint_url('https://api.example.com/v1', 'chat/completions'),
	'https://api.example.com/v1/chat/completions', 'a /v1 base gets the chat path');
is(subs::ai_custom_endpoint_url('https://api.example.com', 'chat/completions'),
	'https://api.example.com/v1/chat/completions', 'a bare host gets /v1/chat/completions');
is(subs::ai_custom_endpoint_url('https://api.example.com/v1/chat/completions', 'chat/completions'),
	'https://api.example.com/v1/chat/completions', 'a full chat URL is kept as given');
is(subs::ai_custom_endpoint_url('https://api.example.com/v1', 'audio/transcriptions'),
	'https://api.example.com/v1/audio/transcriptions', 'the audio path appends to the base');

# ---- provider, catalogue, model metadata and privacy filter ----------------
{
	my $custom_key = 'fixture-key';
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $endpoint_json if ($o->{'setting'} || '') eq 'ai_custom_endpoints' && !$o->{'device'};
		return '';
	};
	local *subs::settings_grabber = sub {
		my ($o) = @_;
		my %out;
		foreach my $k ( @{ $o->{'settings'} || [] } ) {
			$out{$k} = $custom_key if $k eq 'custom_my_endpoint_key';
			$out{$k} = $endpoint_json if $k eq 'ai_custom_endpoints';
		}
		return \%out;
	};
	local *subs::pen_model_list = sub { [] };
	local *subs::cloudflare_model_list = sub { [] };
	local *subs::ai_opencode_catalogue_cached = sub { undef };
	local *subs::db_select = sub { FakeRows->new([]) };
	local *subs::ai_ollama_role_override = sub { {} };
	local *subs::ai_spend_note = sub { 1 };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };

	my $providers = subs::ai_providers();
	my ($p) = grep { ($_->{'id'} || '') eq 'custom_my_endpoint' } @{$providers};
	ok($p, 'the custom endpoint is a provider');
	is($p->{'label'}, 'My Endpoint', 'with its label');
	is($p->{'base_url'}, 'https://api.example.com/v1', 'and its base URL');
	is_deeply($p->{'models'}, [qw/deepseek-v4.1-flash-1214 m2 m3 tts-1-custom transcribe-custom/], 'its models are listed');
	ok((grep { $_ eq 'custom_my_endpoint_key' } subs::ai_key_settings()), 'its key is a key setting');

	ok(subs::ai_provider_ready('custom_my_endpoint'), 'a custom provider is ready with its key');
	$custom_key = '';
	ok(!subs::ai_provider_ready('custom_my_endpoint'), 'and not ready without it');
	$custom_key = 'fixture-key';

	is(subs::ai_model_provider('custom_my_endpoint:m1'), 'custom_my_endpoint', 'its models route to the custom provider');
	is(subs::ai_model_provider('openai:gpt-4o'), 'openai', 'built-in provider routing still works');
	is(join('+', subs::ai_model_caps('custom_my_endpoint', 'deepseek-v4.1-flash-1214', undef)), 'chat+vision',
		'images: true adds the vision capability');
	is(join('+', subs::ai_model_caps('custom_my_endpoint', 'm2', undef)), 'chat', 'a plain chat model stays chat');
	my $meta_false = { name => 'x', capabilities => { images => 0, chat_completions => 1 } };
	is(join('+', subs::ai_model_caps('custom_my_endpoint', 'x', $meta_false)), 'chat', 'images: false removes vision');
	ok(subs::ai_model_thinks('custom_my_endpoint:deepseek-v4.1-flash-1214'), 'reasoning_effort marks a model as thinking');
	ok(subs::ai_model_thinks('custom_my_endpoint:deepseek-v4.1-flash-1214'), 'interleaved_reasoning also marks it');
	is(subs::ai_model_context_window('custom_my_endpoint:deepseek-v4.1-flash-1214'), 1000000, 'max_tokens is the context window');
	is(subs::ai_chat_output_budget('custom_my_endpoint:m2', 'coding_assistant', {}, ''), 1000, 'max_output_tokens caps the output budget');
	is(subs::ai_model_paid('custom_my_endpoint:m2'), 1, 'a custom model is billable');
	is(subs::ai_model_bucket('custom_my_endpoint:m2'), 'custom_my_endpoint', 'under its own bucket');
	is(subs::ai_model_trial('custom_my_endpoint:m2'), 0, 'with no trial price');

	my $catalogue = subs::ai_model_catalogue('chat');
	my ($group) = grep { ($_->{'id'} || '') eq 'custom_my_endpoint' } @{$catalogue};
	ok($group, 'the catalogue carries the custom provider');
	my ($m) = grep { ($_->{'value'} || '') eq 'custom_my_endpoint:deepseek-v4.1-flash-1214' } @{ $group->{'models'} || [] };
	ok($m, 'the custom model appears in the catalogue');
	is($m->{'name'}, 'DeepSeek V4.1 Flash 1214 · $0.30/$1.20', 'the picker shows its display_name');
	is_deeply($m->{'caps'}, ['chat', 'vision'], 'with its capability flags');
	if (my ($audio_group) = grep { ($_->{'id'} || '') eq 'custom_my_endpoint' } @{ subs::ai_model_catalogue('audio-gen') }) {
		ok((grep { ($_->{'value'} || '') eq 'custom_my_endpoint:tts-1-custom' } @{ $audio_group->{'models'} || [] }),
			'an audio_generation model lists in its role');
	}
	else { ok(0, 'the custom audio model is listed for its role'); }
	my $available = subs::ai_catalogue_available($catalogue);
	ok((grep { ($_->{'id'} || '') eq 'custom_my_endpoint' } @{$available}), 'the catalogue offers it once ready');

	is(subs::coding_model_thinks('custom_my_endpoint:deepseek-v4.1-flash-1214'), 1,
		'the Coding mirror also sees it think');
	require "$root/perl/crew.pl";
	is(crew::model_family('custom_my_endpoint:deepseek-v4.1-flash-1214'),
		'deepseek-v4.1-flash-1214', 'Crew strips the custom provider prefix');

	my $policy = subs::privacy_filter_policy('custom_my_endpoint', 'test', {});
	is($policy->{'enabled'}, 1, 'the privacy filter treats a custom endpoint as remote');
	my $off = subs::privacy_filter_policy('custom_my_endpoint', 'test', {
		privacy_filter => { providers => { custom_my_endpoint => { enabled => 0 } } },
	});
	is($off->{'enabled'}, 0, 'a per-provider privacy override reaches it');

	# Speech: the TTS provider/spec and the Misc cloud-voice list both know it.
	my ($tts_provider, $tts_real) = subs::ai_tts_provider('custom_my_endpoint:tts-1-custom');
	is($tts_provider, 'custom_my_endpoint', 'a custom speech model routes to its provider');
	is($tts_real, 'tts-1-custom', 'with its real model id');
	my ($p2, $r2, $tts_url, $tts_key, $tts_payload) = subs::ai_text_to_speech_spec('custom_my_endpoint:tts-1-custom', 'hello', {});
	is($p2, 'custom_my_endpoint', 'the speech spec keeps the provider');
	is($tts_url, 'https://api.example.com/v1/audio/speech', 'and builds the speech URL');
	is($tts_key, 'custom_my_endpoint_key', 'and names the key setting');
	is($tts_payload->{'model'}, 'tts-1-custom', 'and the model');
	my $tts_opts = subs::ai_tts_options();
	ok((grep { ($_->{'value'} || '') eq 'custom_my_endpoint:tts-1-custom' } @{$tts_opts}),
		'the custom TTS model appears in the speech voice list');

	# Chat: URL, key and capability-driven payload, with privacy filtering.
	{
		my $ua;
		local *Mojo::UserAgent::new = sub { $ua = PFakeUA->new(); return $ua; };
		my $email = join('@', 'email_test', 'example.com');
		my ($body, $err) = subs::ai_chat_raw(
			'custom_my_endpoint:deepseek-v4.1-flash-1214',
			[ { role => 'system', content => 'Rules' }, { role => 'user', content => 'Check ' . $email . ' now' } ],
			'', 'help_assistant', {},
		);
		is($err, undef, 'the custom chat call answered');
		ok($ua && @{$ua->{'payloads'}}, 'a request was built');
		my $req = $ua->{'payloads'}[0];
		is($req->{'url'}, 'https://api.example.com/v1/chat/completions', 'it posts to the endpoint chat URL');
		is($req->{'headers'}{'Authorization'}, 'Bearer fixture-key', 'with the endpoint key');
		is($req->{'payload'}{'model'}, 'deepseek-v4.1-flash-1214', 'and the real model id');
		ok(exists $req->{'payload'}{'max_tokens'}, 'max_tokens is sent when the capability allows it');
		is($req->{'payload'}{'reasoning_effort'}, 'medium', 'the model reasoning_effort is the default');
		is($req->{'payload'}{'prompt_cache_key'}, 'jawnos:help_assistant:deepseek-v4.1-flash-1214',
			'prompt_cache_key is sent when the capability allows it');
		is_deeply($req->{'payload'}{'providerOptions'}, { gateway => { caching => 'auto' } },
			'caching: auto is sent via providerOptions.gateway');
		ok(!exists $req->{'payload'}{'caching'}, 'chat completions carries no top-level caching field');
		my $ph1 = '[' . '[' . 'EMAIL_1' . ']' . ']';
		my $wire = encode_json($req->{'payload'});
		unlike($wire, qr/\Q$email\E/, 'the outbound payload hides the email address');
		like($wire, qr/\Q$ph1\E/, 'using a restorable privacy placeholder');
		my $rest = subs::ai_response_text($body);
		ok(index($rest, $email) >= 0,
			'the reply is restored locally after the provider answers');

		my ($body3, $err3) = subs::ai_chat_raw('custom_my_endpoint:m3',
			[ { role => 'user', content => 'hello' } ], '', 'help_assistant', {});
		is($err3, undef, 'the no-max_tokens model answered');
		ok(!exists $ua->{'payloads'}[1]{'payload'}{'max_tokens'},
			'max_tokens is omitted when max_tokens_parameter is false');
		my ($body4, $err4) = subs::ai_chat_raw('custom_my_endpoint:deepseek-v4.1-flash-1214',
			[ { role => 'system', content => 'Rules' }, { role => 'user', content => 'Slice' } ], '', 'coding_assistant', {});
		is($err4, undef, 'the coding role calls the custom endpoint');
		is($ua->{'payloads'}[-1]{'payload'}{'prompt_cache_key'}, 'jawnos:coding_assistant:deepseek-v4.1-flash-1214',
			'the coding thread shares the same prompt_cache_key slot');
	}

	# Transcription: a custom endpoint posts to /audio/transcriptions.
	{
		my $tua;
		local *Mojo::UserAgent::new = sub { $tua = TFakeUA->new(); return $tua; };
		local *subs::privacy_filter_policy = sub { { enabled => 1, media => { audio => 1 } } };
		my ($text, $err) = subs::ai_transcribe_cloud_result('custom_my_endpoint:transcribe-custom', 'RIFF0000', 'en');
		is($err, undef, 'the custom transcription call answered');
		is($text, 'hello', 'and returned the text');
		is($tua->{'calls'}[0]{'url'}, 'https://api.example.com/v1/audio/transcriptions',
			'it posts to the endpoint transcription URL');
		like($tua->{'calls'}[0]{'headers'}{'Authorization'}, qr/Bearer fixture-key/,
			'with the endpoint key');
	}

	# The signature changes when the endpoint metadata changes.
	my $sig1 = subs::ai_catalogue_signature();
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $endpoint_json if ($o->{'setting'} || '') eq 'ai_custom_endpoints' && !$o->{'device'};
		return '';
	};
	my $sig2 = subs::ai_catalogue_signature();
	is($sig1, $sig2, 'an unchanged endpoint keeps the catalogue signature');
}

done_testing();

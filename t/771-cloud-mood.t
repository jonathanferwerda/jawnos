# tests-for: lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/Loader.pm
# covers:    Cloud TTS carries the persona's mood where the provider supports
#            it. The OpenAI /audio/speech payload gains a speed factor (clamped)
#            and, on gpt-4o-mini-tts only, a short delivery instruction; Groq
#            ignores both and Cloudflare's Aura-2 payload stays text-only.
#            say_cloud_mood_options maps each prosody profile to those fields
#            and returns nothing for providers with no speed or style field.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Device2;
require JawnOS::Domain::Evaluation;
require JawnOS::Domain::Say;

my $tolerance = 1e-9;

sub near {
	my ($got, $want, $label) = @_;
	ok(defined $got && abs($got - $want) < $tolerance,
		$label . ' (' . (defined $got ? $got : 'undef') . ')');
}

# ---------------------------------------------------- the OpenAI-compatible payload

{
	my $p = subs::ai_tts_openai_payload('openai', 'tts-1', 'hello', { speed => 1.05 });
	is_deeply($p, {
		model           => 'tts-1',
		input           => 'hello',
		voice           => 'alloy',
		response_format => 'wav',
		speed           => 1.05,
	}, 'OpenAI carries the speed in its payload');

	is(subs::ai_tts_openai_payload('openai', 'tts-1', 'hi', { speed => 0.01 })->{'speed'}, 0.25,
		'a too-slow speed clamps up to 0.25');
	is(subs::ai_tts_openai_payload('openai', 'tts-1', 'hi', { speed => 9 })->{'speed'}, 4,
		'a too-fast speed clamps down to 4');
	ok(!exists subs::ai_tts_openai_payload('openai', 'tts-1', 'hi', {})->{'speed'},
		'no speed supplied means no speed field');

	my $mini = subs::ai_tts_openai_payload('openai', 'gpt-4o-mini-tts', 'hi',
		{ speed => 1, instructions => 'Speak warmly.' });
	is($mini->{'instructions'}, 'Speak warmly.', 'gpt-4o-mini-tts carries the instructions');
	is($mini->{'speed'}, 1, 'and still carries the speed');

	my $plain = subs::ai_tts_openai_payload('openai', 'tts-1', 'hi',
		{ speed => 1, instructions => 'Speak warmly.' });
	ok(!exists $plain->{'instructions'}, 'a model without instruction support drops them');
}

# ---------------------------------------------------------------- Groq ignores them

{
	my $g = subs::ai_tts_openai_payload('groq', 'canopylabs/orpheus-v1-english', 'hi',
		{ speed => 0.5, instructions => 'Speak warmly.' });
	is($g->{'voice'}, 'hannah', 'Groq keeps its own voice');
	ok(!exists $g->{'speed'}, 'Groq ignores the speed');
	ok(!exists $g->{'instructions'}, 'Groq ignores the instructions');
}

# ---------------------------------------------------- Cloudflare stays text-only

{
	is_deeply(subs::ai_tts_cloudflare_payload('@cf/deepgram/aura-2-en', 'hello'),
		{ text => 'hello' }, 'Aura-2 takes text and nothing else');
	is_deeply(subs::ai_tts_cloudflare_payload('@cf/myshell-ai/melotts', 'hello'),
		{ prompt => 'hello', lang => 'en' }, 'MeloTTS still takes prompt + lang');
}

# --------------------------------------------------- the mood options by profile

{
	my $natural = subs::say_cloud_mood_options('openai:tts-1', 'natural');
	near($natural->{'speed'}, 1, 'a natural mood speaks at speed 1');
	ok(!exists $natural->{'instructions'}, 'tts-1 gets no instructions');

	my $warm = subs::say_cloud_mood_options('openai:tts-1', 'warm');
	near($warm->{'speed'}, 1 / 1.03, 'the speed follows the profile length_scale');
	ok(!exists $warm->{'instructions'}, 'tts-1 still gets no instructions');

	foreach my $profile (qw(natural warm calm excited sad)) {
		my $speed = subs::say_cloud_mood_options('openai:gpt-4o-mini-tts', $profile)->{'speed'};
		ok(defined $speed && $speed >= 0.9 && $speed <= 1.1,
			"$profile: the speed stays inside 0.9..1.1 ($speed)");
	}

	my $mini = subs::say_cloud_mood_options('openai:gpt-4o-mini-tts', 'warm');
	near($mini->{'speed'}, 1 / 1.03, 'the mini model still carries the speed');
	ok(defined $mini->{'instructions'} && length $mini->{'instructions'},
		'the mini model carries one delivery instruction');

	foreach my $profile (qw(natural warm calm excited sad)) {
		my $opts = subs::say_cloud_mood_options('gpt-4o-mini-tts', $profile);
		ok(defined $opts->{'instructions'} && length $opts->{'instructions'},
			"$profile: the mini model has an instruction line");
	}

	# The profile is read without regard to case.
	my $upper = subs::say_cloud_mood_options('openai:tts-1', 'Warm');
	near($upper->{'speed'}, 1 / 1.03, 'a capitalized profile is understood');
}

# ------------------------------------------------------ providers with no mood fields

is_deeply(subs::say_cloud_mood_options('cloudflare:@cf/deepgram/aura-2-en', 'warm'), {},
	'Aura-2 gets no mood options');
is_deeply(subs::say_cloud_mood_options('groq:canopylabs/orpheus-v1-english', 'warm'), {},
	'Groq gets no mood options');
is_deeply(subs::say_cloud_mood_options('cloudflare:@cf/myshell-ai/melotts', 'warm'), {},
	'MeloTTS gets no mood options');

# ------------------------------------------------------------- an unknown profile

is_deeply(subs::say_cloud_mood_options('openai:tts-1', 'bogus'), {},
	'an unknown profile returns nothing');
is_deeply(subs::say_cloud_mood_options('openai:tts-1', ''), {},
	'an empty profile returns nothing');
is_deeply(subs::say_cloud_mood_options('openai:tts-1', undef), {},
	'a missing profile returns nothing');
is_deeply(subs::say_cloud_mood_options(undef, 'warm'), {},
	'a missing model returns nothing');

# ------------------------------------------------------------------ the loader

require JawnOS::Domain::Loader;
ok(subs::provides('say_cloud_mood_options'), 'the cloud mood options are registered');

done_testing();

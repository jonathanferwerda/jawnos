# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    the system prompt as a cacheable payload - the stable prefix in an
#           ephemeral block, the dynamic "Right now it is" tail outside it, the
#           providers that need no marker, and the cached token counts.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;

# A stable prefix long enough to be worth caching (Anthropic's floor).
my $rule = "You are the coding agent. Keep the tree safe: read before you write, and never touch a generated directory.\n";
my $stable = $rule x 40;
ok length($stable) >= 4000, 'the stable fixture is over the cacheable minimum';

# Manager::coding_system_prompt closes with the changing line; keeping it out of
# the cached block is what makes the cache hit on the next turn.
my $tail = 'Right now it is Tuesday, November 2, 2026 at 17:43.';
my $long = $stable . $tail;
my $short = "You are helpful.\n" . $tail;

# ---- Anthropic: an explicit block on the stable prefix ----------------------
my $blocks = &subs::ai_system_payload('anthropic', 'claude-sonnet-4-5', $long);
is ref $blocks, 'ARRAY', 'a long Anthropic prompt is sent as blocks';
is scalar @$blocks, 2, 'the stable prefix and the dynamic tail are two blocks';
is $blocks->[0]{'type'}, 'text', 'the first block is text';
is $blocks->[0]{'text'}, $stable, 'the first block is the stable prefix';
unlike $blocks->[0]{'text'}, qr/Right now it is/, 'the cached block does not carry the date line';
is_deeply $blocks->[0]{'cache_control'}, { type => 'ephemeral' },
	'the first block carries the ephemeral cache marker';
is $blocks->[1]{'text'}, $tail, 'the second block is the dynamic tail';
ok !exists $blocks->[1]{'cache_control'}, 'the dynamic tail carries no cache marker';

my $no_tail = &subs::ai_system_payload('anthropic', 'claude-sonnet-4-5', $stable);
is ref $no_tail, 'ARRAY', 'a long prompt without a date line is still a block';
is scalar @$no_tail, 1, 'and has no empty second block';

# A short prompt is not worth a marker: it goes out exactly as it came in.
my $short_out = &subs::ai_system_payload('anthropic', 'claude-sonnet-4-5', $short);
ok !ref $short_out, 'a short Anthropic prompt stays a plain string';
is $short_out, $short, 'and is returned unchanged';

# ---- OpenRouter: the same blocks, as the system message's content -----------
my $or_blocks = &subs::ai_system_payload('openrouter', 'anthropic/claude-sonnet-4.5', $long);
is ref $or_blocks, 'ARRAY', 'a Claude model on OpenRouter gets blocks';
is_deeply $or_blocks, $blocks, 'and they are the same cached-prefix blocks';

my $or_claude = &subs::ai_system_payload('openrouter', 'claude-3.5-sonnet', $long);
is ref $or_claude, 'ARRAY', 'a bare claude model name is recognised too';

my $or_short = &subs::ai_system_payload('openrouter', 'anthropic/claude-sonnet-4.5', $short);
is $or_short, $short, 'a short Claude prompt on OpenRouter stays a string';

my $or_llama = &subs::ai_system_payload('openrouter', 'meta-llama/llama-3.3-70b-instruct', $long);
ok !ref $or_llama, 'a non-Claude OpenRouter model stays a plain string';
is $or_llama, $long, 'and is returned unchanged';

# ---- every other provider is left alone -------------------------------------
for my $provider (qw(openai deepseek xai mistral groq cohere google ollama cloudflare)) {
	my $out = &subs::ai_system_payload($provider, 'some-model', $long);
	ok !ref $out, "$provider keeps a plain string system prompt";
	is $out, $long, "${provider}'s system prompt is unchanged";
}

# ---- usage: cached input is still input -------------------------------------
my ($in, $out) = &subs::ai_usage_tokens({
	usage => {
		input_tokens => 100,
		cache_creation_input_tokens => 20,
		cache_read_input_tokens => 30,
		output_tokens => 5,
	},
});
is $in, 150, 'the input count includes cache creation and cache read';
is $out, 5, 'the output count is untouched';

my ($partial_in) = &subs::ai_usage_tokens({ usage => { input_tokens => 100, cache_read_input_tokens => 30, output_tokens => 5 } });
is $partial_in, 130, 'a missing cache field counts as zero';

my ($plain_in, $plain_out) = &subs::ai_usage_tokens({ usage => { prompt_tokens => 100, completion_tokens => 5 } });
is $plain_in, 100, 'an OpenAI usage with no cache fields is unchanged';
is $plain_out, 5, 'and its output count is unchanged';

my ($anthropic_in, $anthropic_out) = &subs::ai_usage_tokens({ usage => { input_tokens => 100, output_tokens => 5 } });
is $anthropic_in, 100, 'an Anthropic usage without cache fields is unchanged';
is $anthropic_out, 5, 'and its output count is unchanged';

# ---- usage: the cached share is counted, not guessed ------------------------
my ($a_in, $a_out, $a_cached, $a_write) = &subs::ai_usage_tokens({
	usage => { input_tokens => 100, cache_creation_input_tokens => 20, cache_read_input_tokens => 30, output_tokens => 5 },
});
is $a_in, 150, 'Anthropic input is new plus cache write plus cache read';
is $a_cached, 30, 'the cache read is reported as the cached share';
is $a_write, 20, 'and the cache creation as the write';

my ($o_in, $o_out, $o_cached) = &subs::ai_usage_tokens({
	usage => { prompt_tokens => 100, completion_tokens => 5, prompt_tokens_details => { cached_tokens => 64 } },
});
is $o_in, 100, 'an OpenAI prompt_tokens already includes the cached share';
is $o_cached, 64, 'and prompt_tokens_details names it';

my ($d_in, $d_out, $d_cached) = &subs::ai_usage_tokens({
	usage => { prompt_tokens => 100, completion_tokens => 5, prompt_cache_hit_tokens => 40 },
});
is $d_cached, 40, 'DeepSeek names the cache hit directly';

my ($plain_in2, $plain_out2, $plain_cached) = &subs::ai_usage_tokens({ usage => { prompt_tokens => 100, completion_tokens => 5 } });
is $plain_cached, 0, 'a provider that says nothing about cache reports 0';

my ($s_in, $s_out, $s_cached, $s_write) = &subs::ai_stream_usage('anthropic', {
	type => 'message_start',
	message => { usage => { input_tokens => 100, cache_read_input_tokens => 30, cache_creation_input_tokens => 20, output_tokens => 1 } },
});
is $s_in, 150, 'a streamed Anthropic start adds its cache halves to the input';
is $s_cached, 30, 'and reports the read share';
is $s_write, 20, 'and the write share';

my ($ol_in, $ol_out, $ol_cached) = &subs::ai_usage_tokens({
	prompt_eval_count => 12045, prompt_eval_cached_count => 12032, eval_count => 14,
});
is $ol_in, 12045, 'Ollama input is prompt_eval_count, cached share included';
is $ol_cached, 12032, 'Ollama names its cache hit prompt_eval_cached_count';

my ($os_in, $os_out, $os_cached) = &subs::ai_stream_usage('ollama_cloud', {
	prompt_eval_count => 12045, prompt_eval_cached_count => 12032, eval_count => 14,
});
is $os_cached, 12032, 'a streamed Ollama Cloud frame reports the same cache hit';

my ($g_in, $g_out, $g_cached) = &subs::ai_stream_usage('google', {
	usageMetadata => { promptTokenCount => 100, candidatesTokenCount => 5, cachedContentTokenCount => 35 },
});
is $g_cached, 35, 'Gemini names the cached part of promptTokenCount';

# ---- the message breakpoint sits on the latest stable message ---------------
my @wire = (
	{ role => 'user', content => 'A' x 1500 },
	{ role => 'assistant', content => 'B' x 1500 },
	{ role => 'user', content => 'short tail' },
	{ role => 'user', content => 'changing instruction' },
);
&subs::ai_wire_cache_mark('anthropic', 'claude-sonnet-4-5', \@wire);
is(ref($wire[0]{'content'}), '', 'an earlier long message is left plain when a later one is stable');
is($wire[0]{'content'}, 'A' x 1500, 'and its text is untouched');
is(ref($wire[2]{'content'}), 'ARRAY', 'the latest message before the instruction is the breakpoint');
is($wire[2]{'content'}[0]{'text'}, 'short tail', 'carrying the short tail text');
is_deeply($wire[2]{'content'}[0]{'cache_control'}, { type => 'ephemeral' },
	'with the ephemeral marker');
is(ref($wire[3]{'content'}), '', 'the changing instruction stays outside the cached block');

my @tiny = (
	{ role => 'user', content => 'hi' },
	{ role => 'assistant', content => 'yo' },
	{ role => 'user', content => 'changing instruction' },
);
&subs::ai_wire_cache_mark('anthropic', 'claude-sonnet-4-5', \@tiny);
is(ref($tiny[1]{'content'}), '', 'a prefix under the cacheable floor gets no marker');

my @plain = (
	{ role => 'user', content => 'A' x 3000 },
	{ role => 'user', content => 'changing instruction' },
);
&subs::ai_wire_cache_mark('openai', 'gpt-5', \@plain);
is(ref($plain[0]{'content'}), '', 'an automatic-prefix provider is left as plain strings');

done_testing();

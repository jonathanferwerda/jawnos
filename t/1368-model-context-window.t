# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Coding.pm
# covers:    the model's context window - a hosted family's published window, a
#            local daemon's own answer (read once, bounded, with its fallback),
#            the model window as the base for a local request and a coding
#            budget, a peer call carrying the caller's window, and the fixed
#            fallback when the model is unknown.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;
require JawnOS::Domain::Device2;
require JawnOS::Domain::Coding;

my $GB = 1024 * 1024 * 1024;

# The local daemon's model-info read is stubbed: a test must never depend on a
# daemon, or on what this box happens to have pulled. %answer is the daemon's
# catalogue for the test; $reads counts how often it was asked.
my %answer;
my $reads = 0;
no warnings 'redefine', 'once';
local *subs::ai_model_context_show = sub {
	my ($model) = @_;
	$reads++;
	return $answer{$model};
};
local %subs::ai_model_context_memo = ();
local @subs::ai_model_context_memo_order = ();
# The machine figure is fixed, so the ceiling does not depend on this box.
local *subs::ai_mem_available = sub { 64 * $GB };
# A role's stored setting is a database read, not the model window this test is
# about; the empty override keeps the test off the live settings row.
local *subs::ai_ollama_role_override = sub { {} };

# ---- a hosted model's family window ----------------------------------------
is(subs::ai_model_context_window('openai:gpt-4o'), 128000, 'OpenAI GPT-4o');
is(subs::ai_model_context_window('openai:gpt-4.1'), 1047576, 'OpenAI GPT-4.1');
is(subs::ai_model_context_window('openai:gpt-5.2-codex'), 400000, 'the GPT-5 family');
is(subs::ai_model_context_window('anthropic:claude-sonnet-4-20250514'), 200000, 'Anthropic Claude');
is(subs::ai_model_context_window('google:gemini-2.5-flash'), 1048576, 'Google Gemini');
is(subs::ai_model_context_window('deepseek:deepseek-flash'), 131072, 'DeepSeek');
is(subs::ai_model_context_window('xai:grok-3'), 131072, 'xAI Grok 3');
is(subs::ai_model_context_window('xai:grok-4.7'), 256000, 'xAI Grok 4');
is(subs::ai_model_context_window('alibaba:qwen3.8-flash'), 262144, 'Alibaba Qwen');
is(subs::ai_model_context_window('openrouter:openai/gpt-4o'), 128000,
	'a gateway id is matched by its model name');
is(subs::ai_model_context_window('openai:my-in-house-model'), undef,
	'an unknown model is unknown, not an invented number');
is(subs::ai_model_context_window('gemma4:cloud'), 1000000,
	'a :cloud alias keeps the cloud window');
is(subs::ai_model_context_window('ollama_cloud:gemma4:31b'), 1000000,
	'the direct cloud transport keeps it too');
is($reads, 0, 'a hosted model is answered from the table, with no daemon read');

# ---- a local model is what the daemon says, read once ----------------------
$answer{'my-model:7b'} = 8192;
is(subs::ai_model_context_window('my-model:7b'), 8192, 'a local model reads the daemon');
is($reads, 1, 'one read');
is(subs::ai_model_context_window('my-model:7b'), 8192, 'the answer is remembered');
is($reads, 1, 'and not read twice');
is(subs::ai_model_context_window('missing:3b'), undef,
	'a model the daemon does not hold is unknown');
is($reads, 2, 'the miss is asked once');
is(subs::ai_model_context_window('missing:3b'), undef, 'and remembered as unknown');
is($reads, 2, 'so the miss is not asked again');

# The bounded cache: a new model past the limit evicts the oldest, which is then
# read again rather than silently forgotten.
{
	local $subs::ai_model_context_memo_limit = 2;
	local %subs::ai_model_context_memo = ();
	local @subs::ai_model_context_memo_order = ();
	$answer{'a:1b'} = 4096;
	$answer{'b:1b'} = 8192;
	is(subs::ai_model_context_window('a:1b'), 4096, 'the first model is read');
	is(subs::ai_model_context_window('b:1b'), 8192, 'the second is read');
	is(subs::ai_model_context_window('missing:3b'), undef, 'a third fills the cache');
	my $before = $reads;
	is(subs::ai_model_context_window('a:1b'), 4096, 'the oldest is evicted');
	is($reads, $before + 1, 'and is read again, not remembered');
}

# ---- the model-info parse, without a daemon -------------------------------
is(subs::ai_model_context_show_window({
	model_info => { 'general.architecture' => 'llama', 'llama.context_length' => 131072 },
}), 131072, 'model_info names the architecture window');
is(subs::ai_model_context_show_window({
	model_info => { 'general.architecture' => 'qwen2', 'qwen2.context_length' => 32768 },
	parameters => "num_ctx 65536\n",
}), 32768, 'the architecture window outranks a pinned num_ctx');
is(subs::ai_model_context_show_window({ parameters => "stop \"x\"\nnum_ctx 16384\n" }), 16384,
	'a model whose parameters pin num_ctx states its window there');
is(subs::ai_model_context_show_window({ model_info => {} }), undef, 'an empty answer is unknown');
is(subs::ai_model_context_show_window({}), undef, 'so is an answer with no window');
is(subs::ai_model_context_show_window(undef), undef, 'and no answer at all');

# ---- the model window is the base, the role only the fallback --------------
is(subs::ai_ollama_num_ctx('my-model:7b', 64 * $GB), 8192,
	'a local model window wins over the 32K role-less default');
is(subs::ai_ollama_num_ctx('my-model:7b', 64 * $GB, 'help_assistant'), 8192,
	'and over the Guide 16K profile');
is(subs::ai_ollama_num_ctx('my-model:7b', 2 * $GB, 'help_assistant'), 4096,
	'the machine ceiling still narrows the model window on a small box');
is(subs::ai_ollama_num_ctx('my-model:7b', 64 * $GB, 'help_assistant', { num_ctx => 12288 }), 12288,
	'a caller override still wins over the model window');
is(subs::ai_ollama_num_ctx('my-model:7b', 64 * $GB, 'help_assistant', { num_ctx => 512 }), 4096,
	'and is still raised to the 4K floor');
is(subs::ai_ollama_num_ctx('missing:3b', 64 * $GB), 32768,
	'an unknown local model falls back to the role-less default');
is(subs::ai_ollama_num_ctx('missing:3b', 64 * $GB, 'help_assistant'), 16384,
	'and to the Guide profile when a role is named');
$answer{'big-model:70b'} = 131072;
is(subs::ai_ollama_num_ctx('big-model:70b', 64 * $GB), 32768,
	'a published 128K window is narrowed to what this machine can hold');
is_deeply(
	subs::ai_ollama_options('my-model:7b', 8, 64 * $GB, 'help_assistant'),
	{ num_thread => 7, num_ctx => 8192, num_predict => 2048, temperature => 0.2 },
	'the local body carries the model window and the role budget'
);

# ---- the coding budget follows the selected model -------------------------
my $cloud_cap = subs::coding_window_budget(400000, 12000, 8192);
is(subs::coding_window_cap_for('openai:gpt-5', 12000, ''), $cloud_cap,
	'a cloud coding budget is sized from its published window');
cmp_ok($cloud_cap, '>', 60000, 'which is far more than the fixed fallback');
is(subs::coding_window_cap_for('my-model:7b', 12000, ''),
	subs::coding_window_budget(8192, 12000, 8192),
	'a local coding budget is sized from the daemon window the call sends');
is(subs::coding_window_cap_for('missing:3b', 12000, ''),
	$subs::coding_window_cap, 'a model whose window is unknown keeps the fixed fallback');
is(subs::coding_window_cap_for(undef, 12000, ''), $subs::coding_window_cap,
	'a run with no model keeps it too');

# ---- a peer call carries the caller's window ------------------------------
$answer{'peer-model:7b'} = 122880;
is(subs::ai_model_context_window('@phone/peer-model:7b'), 122880,
	'a @device/model id resolves the model here, not on the peer');
my @wire = ( { role => 'user', content => 'hello' } );
is(subs::ai_ollama_remote_payload('peer-model:7b', 'system', \@wire, undef)->{'options'}{'num_ctx'},
	122880, 'the peer body carries the selected model window from this machine');
is(subs::ai_ollama_remote_payload('missing:3b', 'system', \@wire, undef)->{'options'}{'num_ctx'},
	32768, 'an unknown peer model keeps the role-less fallback');

done_testing();

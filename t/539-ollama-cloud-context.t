# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    The Ollama context window: a :cloud model (and a dated -cloud snapshot) asks for the model's 1M window, while a local window is sized from what the machine has free; the threads a local daemon is handed (never zero, one kept for the house); and the two together as the options a call sends.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;
# ai_model_context_provider is Device2's map; the window resolver reads it.
require JawnOS::Domain::Device2;

# The local daemon's model-info read is stubbed: a test must not depend on what
# this box happens to have pulled. Every model here is unknown to the daemon, so
# the window falls back to the role profile and the machine ceiling.
no warnings 'redefine', 'once';
local *subs::ai_model_context_show = sub { undef };
local %subs::ai_model_context_memo = ();
local @subs::ai_model_context_memo_order = ();

# Ollama runs a model in the window it is handed. A cloud model advertises 1M and
# runs on Ollama's hardware, so a long agent turn should not be cut to 32K; a
# local model keeps the modest default so it does not exhaust the machine.

is( subs::ai_ollama_num_ctx('deepseek-v4.1-flash:cloud'),     1000000, 'a :cloud model gets the 1M window' );
is( subs::ai_ollama_num_ctx('deepseek-v4.1-flash:1017-cloud'), 1000000, 'a dated -cloud snapshot gets the 1M window' );
is( subs::ai_ollama_num_ctx('gemma4:cloud'),                  1000000, 'another :cloud model gets 1M' );
is( subs::ai_ollama_num_ctx('llama3.2'),                        32768, 'a local model keeps the 32K window' );
is( subs::ai_ollama_num_ctx('llama3.2:latest'),                32768, 'a local tagged model keeps 32K' );
is( subs::ai_ollama_num_ctx(undef),                             32768, 'no model name falls back to 32K' );

# A local window shares the machine with the model's own weights and with
# Ollama's prompt cache. A flat 32K took a 13 GB model and the daemon down on a
# 40 GB box (2026-12-05); the same prompts ran cleanly at 8K.
my $GB = 1024 * 1024 * 1024;

is( subs::ai_ollama_num_ctx('llama3.2', 64 * $GB),  32768, 'a roomy machine gets the full 32K' );
is( subs::ai_ollama_num_ctx('llama3.2', 32 * $GB),  32768, 'the 32 GB edge keeps 32K' );
is( subs::ai_ollama_num_ctx('llama3.2', 20 * $GB),  16384, 'a 20 GB machine gets 16K' );
is( subs::ai_ollama_num_ctx('llama3.2', 12 * $GB),  16384, 'the 12 GB edge gets 16K' );
is( subs::ai_ollama_num_ctx('llama3.2', 11 * $GB),   8192, 'just under 12 GB gets 8K' );
is( subs::ai_ollama_num_ctx('llama3.2',  7 * $GB),   8192, 'a tablet-sized 7 GB machine gets 8K' );
is( subs::ai_ollama_num_ctx('llama3.2',  2 * $GB),   4096, 'a phone-sized 2 GB machine gets 4K' );
is( subs::ai_ollama_num_ctx('llama3.2',  undef),    32768, 'a caller that cannot know the memory keeps the 32K ceiling' );
is( subs::ai_ollama_num_ctx('deepseek-v4.1-flash:cloud', 2 * $GB), 1000000, 'a cloud model keeps 1M whatever the machine has' );

is( subs::ai_ollama_options('llama3.2', 8, 20 * $GB)->{'num_predict'}, 8192,
	'a thinking turn still has room for its answer after the reasoning' );

# Threads: one is kept for the house, and never fewer than one. nproc-2 asked
# for -1 on a one-core device and 0 on a two-core one, which Ollama refuses.
is( subs::ai_ollama_threads(8),      7, '8 logical CPUs leaves one for the house' );
is( subs::ai_ollama_threads(4),      3, '4 CPUs leaves one' );
is( subs::ai_ollama_threads(3),      2, '3 CPUs leaves one' );
is( subs::ai_ollama_threads(2),      1, '2 CPUs keeps a thread rather than asking for none' );
is( subs::ai_ollama_threads(1),      1, '1 CPU keeps one thread, never zero' );
is( subs::ai_ollama_threads(0),      1, 'a machine that reports nothing keeps one thread' );
is( subs::ai_ollama_threads(undef),  1, 'an unknown count keeps one thread' );
is( subs::ai_ollama_threads('many'), 1, 'a nonsensical count keeps one thread' );

# The options a call puts on the wire carry both machine facts together.
is_deeply(
	subs::ai_ollama_options('llama3.2', 8, 20 * $GB),
	{ num_thread => 7, num_ctx => 16384, num_predict => 8192 },
	'a local call sends the sized window and the floored thread count'
);
is_deeply(
	subs::ai_ollama_options('gemma4:cloud', 8, 2 * $GB),
	{ num_thread => 7, num_ctx => 1000000, num_predict => 8192 },
	'a cloud model keeps its 1M window on a small machine'
);
is_deeply(
	subs::ai_ollama_options('llama3.2', 1, 2 * $GB),
	{ num_thread => 1, num_ctx => 4096, num_predict => 8192 },
	'a one-core phone asks for one thread and a 4K window'
);

done_testing();

# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    The Ollama context window: a :cloud model (and a dated -cloud snapshot) asks for the model's 1M window, while a local model keeps the 32K default.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;

# Ollama runs a model in the window it is handed. A cloud model advertises 1M and
# runs on Ollama's hardware, so a long agent turn should not be cut to 32K; a
# local model keeps the modest default so it does not exhaust the machine.

is( subs::ai_ollama_num_ctx('deepseek-v4.1-flash:cloud'),     1000000, 'a :cloud model gets the 1M window' );
is( subs::ai_ollama_num_ctx('deepseek-v4.1-flash:1017-cloud'), 1000000, 'a dated -cloud snapshot gets the 1M window' );
is( subs::ai_ollama_num_ctx('gemma4:cloud'),                  1000000, 'another :cloud model gets 1M' );
is( subs::ai_ollama_num_ctx('llama3.2'),                        32768, 'a local model keeps the 32K window' );
is( subs::ai_ollama_num_ctx('llama3.2:latest'),                32768, 'a local tagged model keeps 32K' );
is( subs::ai_ollama_num_ctx(undef),                             32768, 'no model name falls back to 32K' );

done_testing();

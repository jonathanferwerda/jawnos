# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    the local, peer and hosted Ollama bodies ask for JSON only when a
#            caller opts in, and the Guide/associate/voice opt reaches the local
#            body through the wrappers.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;

my @wire = ( { role => 'user', content => 'hello' } );
my $GB = 1024 * 1024 * 1024;

# No daemon read in this test: the bodies' shape is what is pinned here, and an
# unknown model keeps the role-less fallback window (t/1368 covers a known one).
no warnings 'redefine', 'once';
local *subs::ai_model_context_show = sub { undef };
local %subs::ai_model_context_memo = ();
local @subs::ai_model_context_memo_order = ();

# A prose caller (the default) is unchanged: no format field at all.
my $plain = &subs::ai_ollama_payload('llama3.2', 'system text', \@wire, 8, 64 * $GB, undef);
ok !exists $plain->{'format'}, 'no opt-in leaves the body without a format';
is $plain->{'model'}, 'llama3.2', 'the model is carried';
is $plain->{'messages'}[0]{'role'}, 'system', 'the system prompt leads';
is $plain->{'messages'}[0]{'content'}, 'system text', 'the system prompt is carried';
is $plain->{'messages'}[1]{'content'}, 'hello', 'the wire messages follow';
ok ref $plain->{'stream'}, 'the local body keeps its false stream marker';
is $plain->{'options'}{'num_ctx'}, 32768, 'the machine-sized window is still set';
is $plain->{'options'}{'num_predict'}, 8192, 'the local body carries the output budget';

# A control-surface caller opts in and gets the JSON constraint.
my $json = &subs::ai_ollama_payload('llama3.2', 'system text', \@wire, 8, 64 * $GB, { json => 1 });
is $json->{'format'}, 'json', 'json opt-in asks the daemon for one JSON value';

# Any other option hash, a false flag, or a non-hash is left alone.
ok !exists &subs::ai_ollama_payload('m', 's', [], 4, undef, {})->{'format'}, 'an empty opt does not force JSON';
ok !exists &subs::ai_ollama_payload('m', 's', [], 4, undef, { json => 0 })->{'format'}, 'json => 0 does not force JSON';
ok !exists &subs::ai_ollama_payload('m', 's', [], 4, undef, 'not a hash')->{'format'}, 'a non-hash opt is ignored';

# The wrappers the surfaces use must carry the opt down to ai_chat_parts, or it
# never reaches the body. Mock that layer and inspect what it was handed.
{
	no warnings 'redefine', 'once';
	my $seen;
	local *subs::ai_chat_parts = sub {
		my (undef, undef, undef, undef, $opt) = @_;
		$seen = $opt;
		return ([ { type => 'text', text => 'ok' } ], undef);
	};
	my ($text) = &subs::evaluation_model_call('m', 'sys', 'user', undef, 'help_assistant', { json => 1 });
	is $text, 'ok', 'evaluation_model_call answers through the mocked layer';
	is_deeply $seen, { json => 1 }, 'evaluation_model_call carries the opt';
}

{
	no warnings 'redefine', 'once';
	my $seen;
	local *subs::ai_chat_parts = sub {
		my (undef, undef, undef, undef, $opt) = @_;
		$seen = $opt;
		return ([ { type => 'text', text => 'ok' } ], undef);
	};
	my ($text) = &subs::evaluation_model_call_with_fallback('m', 'f', 'sys', 'user', undef, 'help_assistant', { json => 1 });
	is $text, 'ok', 'evaluation_model_call_with_fallback answers through the mocked layer';
	is_deeply $seen, { json => 1 }, 'evaluation_model_call_with_fallback carries the opt';
}

{
	no warnings 'redefine', 'once';
	my $seen;
	local *subs::ai_chat_parts = sub {
		my (undef, undef, undef, undef, $opt) = @_;
		$seen = $opt;
		return ([ { type => 'text', text => 'ok' } ], undef);
	};
	my ($parts, $err) = &subs::ai_chat_parts_with_fallback('m', 'f', [ { role => 'user', content => 'hi' } ], undef, 'help_assistant', { json => 1 });
	ok !$err, 'ai_chat_parts_with_fallback answers through the mocked layer';
	is_deeply $seen, { json => 1 }, 'ai_chat_parts_with_fallback carries the opt';
}

# The peer body carries the same opt-in, and sizes the peer's window here
# because this machine cannot know what the peer has free.
my $remote = &subs::ai_ollama_remote_payload('llama3.2', 'system text', \@wire, { json => 1 });
is $remote->{'format'}, 'json', 'a peer body asks for JSON on opt-in';
is $remote->{'options'}{'num_ctx'}, 32768, 'a peer body carries its window';
is $remote->{'options'}{'num_predict'}, 8192, 'the peer body carries the output budget';
ok !exists $remote->{'think'}, 'the base peer body has no thinking field to retry';
ok !exists &subs::ai_ollama_remote_payload('llama3.2', 'system text', \@wire, undef)->{'format'}, 'a peer body is prose without the opt';

# The hosted body has no local machine options, but it carries the output
# budget: a thinking model needs room for its answer after the reasoning.
my $cloud = &subs::ai_ollama_cloud_payload('gemma4:cloud', 'system text', \@wire, { json => 1 });
is $cloud->{'format'}, 'json', 'the hosted body asks for JSON on opt-in';
is_deeply $cloud->{'options'}, { num_predict => 8192 }, 'the hosted body carries only the output budget';
ok !exists &subs::ai_ollama_cloud_payload('gemma4:cloud', 'system text', \@wire, {})->{'format'}, 'the hosted body is prose without the opt';

done_testing();

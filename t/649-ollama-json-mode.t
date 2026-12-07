# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    the local Ollama body asks for JSON only when a caller opts in, and
#            the Guide/associate/voice opt reaches that body through the wrappers.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;

my @wire = ( { role => 'user', content => 'hello' } );
my $GB = 1024 * 1024 * 1024;

# A prose caller (the default) is unchanged: no format field at all.
my $plain = &subs::ai_ollama_payload('llama3.2', 'system text', \@wire, 8, 64 * $GB, undef);
ok !exists $plain->{'format'}, 'no opt-in leaves the body without a format';
is $plain->{'model'}, 'llama3.2', 'the model is carried';
is $plain->{'messages'}[0]{'role'}, 'system', 'the system prompt leads';
is $plain->{'messages'}[0]{'content'}, 'system text', 'the system prompt is carried';
is $plain->{'messages'}[1]{'content'}, 'hello', 'the wire messages follow';
ok ref $plain->{'stream'}, 'the local body keeps its false stream marker';
is $plain->{'options'}{'num_ctx'}, 32768, 'the machine-sized window is still set';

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
	no warnings 'redefine';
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
	no warnings 'redefine';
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
	no warnings 'redefine';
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

done_testing();

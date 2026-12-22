# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    the local Ollama request profile - the per-role window and output
#            budget, the temperature pinned on the JSON surfaces, keep_alive,
#            the caller/role override chain, the stall timeout, and the bounded
#            note line that says what the daemon was asked for.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Ai2;
# ai_model_thinks reads the provider list; the test loads the part that holds it
# rather than relying on the server's lazy Loader.
require JawnOS::Domain::Device2;

my $GB = 1024 * 1024 * 1024;

# No daemon and no machine memory in this test: the model's own window is
# unknown, so the role profile and the ceiling are what is being pinned here
# (t/1368 covers the model's window). The memory figure is fixed, so the ceiling
# does not depend on the box the test runs on.
no warnings 'redefine', 'once';
local *subs::ai_model_context_show = sub { undef };
local %subs::ai_model_context_memo = ();
local @subs::ai_model_context_memo_order = ();
local *subs::ai_mem_available = sub { undef };

# A logger the note test can read: the note is what the manager log gets, and
# the point is that it is said once per profile, not once per call.
{
	package TestLog;
	sub new { bless { lines => [] }, shift }
	sub info { my ($self, $line) = @_; push @{ $self->{lines} }, $line; return 1 }
}

# ---- the built-in per-role profile -----------------------------------------

is( subs::ai_ollama_role_defaults('help_assistant')->{'num_ctx'}, 16384,
	'the Guide asks for a smaller window than the machine ceiling' );
is( subs::ai_ollama_role_defaults('help_assistant')->{'num_predict'}, 2048,
	'the Guide gets a short output budget for one action' );
is( subs::ai_ollama_role_defaults('help_assistant')->{'temperature'}, 0.2,
	'the Guide pins a low temperature for its JSON action' );
is( subs::ai_ollama_role_defaults('coding_assistant')->{'num_predict'}, 8192,
	'coding keeps the long runway a patch needs' );
is( subs::ai_ollama_role_defaults('coding_assistant')->{'num_ctx'}, 32768,
	'coding keeps the full ceiling' );
ok( !exists subs::ai_ollama_role_defaults('chatbot_model')->{'temperature'},
	'a prose surface is left to the daemon sampling' );
is( subs::ai_ollama_role_defaults('unknown_role')->{'num_predict'}, 8192,
	'an unknown role keeps the old global budget' );

# A roomy box lets a role ask for less than its ceiling, but the memory ceiling
# still wins on a small one.
is( subs::ai_ollama_num_ctx('llama3.2', 64 * $GB, 'help_assistant'), 16384,
	'a roomy box gives the Guide its 16K profile window' );
is( subs::ai_ollama_num_ctx('llama3.2', 64 * $GB, 'coding_assistant'), 32768,
	'a roomy box gives coding the full 32K' );
is( subs::ai_ollama_num_ctx('llama3.2', 7 * $GB, 'coding_assistant'), 8192,
	'the machine ceiling still wins over a role on a small box' );
is( subs::ai_ollama_num_ctx('llama3.2', 64 * $GB, undef), 32768,
	'no role keeps the old machine-sized window' );
is( subs::ai_ollama_num_ctx('gemma4:cloud', 2 * $GB, 'help_assistant'), 1000000,
	'a cloud model still gets its 1M window whatever the role' );

is_deeply(
	subs::ai_ollama_options('llama3.2', 8, 64 * $GB, 'help_assistant'),
	{ num_thread => 7, num_ctx => 16384, num_predict => 2048, temperature => 0.2 },
	'the Guide body carries the role profile'
);
is_deeply(
	subs::ai_ollama_options('llama3.2', 8, 64 * $GB),
	{ num_thread => 7, num_ctx => 32768, num_predict => 8192 },
	'a caller that names no role sends exactly the old options'
);

# ---- a caller's override wins ----------------------------------------------

is_deeply(
	subs::ai_ollama_options('llama3.2', 8, 64 * $GB, 'help_assistant',
		{ num_ctx => 8192, num_predict => 512, temperature => 0.9 }),
	{ num_thread => 7, num_ctx => 8192, num_predict => 512, temperature => 0.9 },
	'a per-call opt wins over the role profile'
);
is( subs::ai_ollama_num_ctx('llama3.2', 7 * $GB, 'help_assistant', { num_ctx => 65536 }), 8192,
	'an override can never ask for more than the machine ceiling' );
is( subs::ai_ollama_num_ctx('llama3.2', 64 * $GB, 'help_assistant', { num_ctx => 512 }), 4096,
	'a window smaller than the floor is raised to 4K' );
is( subs::ai_ollama_temperature(3), 2, 'a temperature above 2 is clamped' );
is( subs::ai_ollama_temperature(-1), 0, 'a negative temperature is clamped' );
is( subs::ai_ollama_temperature('warm'), undef, 'a non-number is dropped' );
ok( !exists subs::ai_ollama_options('llama3.2', 8, 64 * $GB, 'help_assistant',
	{ temperature => 'warm' })->{'temperature'},
	'a bad temperature does not reach the body' );

# ---- thinking raises the budget, and only for a thinking model -------------

is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'help_assistant', {}, 'high'),
	8192, 'a thinking Guide turn keeps room for the answer after the reasoning' );
is( subs::ai_ollama_predict_budget('llama3.2', 'help_assistant', {}, 'high'),
	2048, 'a model that does not think keeps the short budget even with a level set' );
is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'help_assistant', {}, ''),
	2048, 'a reasoning model with no level is told not to think, so it keeps the short budget' );

# A Coding turn must land a JSON action after its reasoning, and the two share
# the one Ollama ceiling. 8K of thought under an 8K ceiling left no room for the
# action, so five of a run's twenty-one calls came back empty.
is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'coding_assistant', {}, 'high'),
	16384, 'a coding thinking turn keeps room for its action beside the reasoning' );
is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'coding_assistant', {}, 'max'),
	16384, 'the max rung takes the same coding floor' );
is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'coding_assistant', {}, 'low'),
	8192, 'a low coding turn keeps the short runway' );
is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'coding_assistant', {}, ''),
	8192, 'and a coding turn with no level keeps the role budget' );

# ---- every provider gets the same budget (ai_chat_output_budget) ----------
# The hosted paths used to ignore the role profile: Anthropic and Cloudflare
# were fixed at 2048 and Google/OpenAI-compatible sent no ceiling at all, so
# a Coding action was cut off mid-JSON wherever it was answered.

is( subs::ai_chat_output_budget('llama3.2', 'coding_assistant', {}, ''),
	8192, 'a hosted coding turn gets the coding runway, not a provider default' );
is( subs::ai_chat_output_budget('llama3.2', 'help_assistant', {}, ''),
	2048, 'a hosted Guide turn keeps its short budget' );
is( subs::ai_chat_output_budget('llama3.2', 'coding_assistant', { num_predict => 16384 }, ''),
	16384, 'a caller escalation (the Coding parse retry) reaches every provider' );
is( subs::ai_chat_output_budget('llama3.2', 'coding_assistant', { num_predict => 999999 }, ''),
	32768, 'an escalation is still capped at the house ceiling' );
is( subs::ai_chat_output_budget('deepseek-v4.1-flash:1017', 'help_assistant', {}, 'high'),
	8192, 'a thinking hosted turn keeps room for its answer after the reasoning' );
is( subs::ai_chat_output_budget('deepseek-v4.1-flash:1017', 'coding_assistant', {}, 'high'),
	16384, 'a hosted coding thinking turn gets the same room for its action' );

# The peer and hosted Ollama bodies carry the shared budget now, role and
# all, instead of the flat global 8192/8192 regardless of who asked.
my @budget_wire = ( { role => 'user', content => 'hello' } );
is( subs::ai_ollama_cloud_payload('llama3.2', 's', \@budget_wire, { num_predict => 16384 }, 'coding_assistant')->{'options'}{'num_predict'},
	16384, 'the hosted Ollama body carries a caller escalation' );
is( subs::ai_ollama_cloud_payload('llama3.2', 's', \@budget_wire, undef, 'help_assistant')->{'options'}{'num_predict'},
	2048, 'the hosted Ollama body carries the role budget' );
is( subs::ai_ollama_remote_payload('llama3.2', 's', \@budget_wire, undef, 'help_assistant')->{'options'}{'num_predict'},
	2048, 'the peer Ollama body carries the role budget' );
is( subs::ai_ollama_remote_payload('llama3.2', 's', \@budget_wire, { num_predict => 16384 }, 'coding_assistant')->{'options'}{'num_predict'},
	16384, 'the peer Ollama body carries a caller escalation' );
is( subs::ai_ollama_remote_payload('llama3.2', 's', \@budget_wire, undef, 'help_assistant')->{'keep_alive'}, '4h',
	'the peer Ollama body carries keep_alive, so the peer daemon holds the model too' );

# ---- keep_alive ------------------------------------------------------------

is( subs::ai_ollama_keep_alive('help_assistant', {}), '4h',
	'a local call asks the daemon to hold the model past the default five minutes' );
is( subs::ai_ollama_keep_alive('help_assistant', { keep_alive => '30m' }), '30m',
	'a caller can ask for a different hold' );
is( subs::ai_ollama_keep_alive('help_assistant', { keep_alive => 0 }), '0',
	'a zero hold (unload when done) is honoured' );
is( subs::ai_ollama_keep_alive('help_assistant', { keep_alive => 'forever' }), '4h',
	'a nonsense hold falls back to the default' );

my @wire = ( { role => 'user', content => 'hello' } );
my $payload = subs::ai_ollama_payload('llama3.2', 'system text', \@wire, 8, 64 * $GB, undef,
	'help_assistant');
is( $payload->{'keep_alive'}, '4h', 'the local body carries keep_alive' );
is( $payload->{'options'}{'num_ctx'}, 16384, 'the local body carries the role window' );
is( $payload->{'options'}{'num_predict'}, 2048, 'the local body carries the role budget' );
is( $payload->{'options'}{'temperature'}, 0.2, 'the local body carries the pinned temperature' );
is( $payload->{'messages'}[0]{'content'}, 'system text', 'the system prompt still leads' );

# ---- a role's own setting is the middle rung ------------------------------

{
	no warnings 'redefine';
	local *subs::settings_grabber = sub {
		my ($ask) = @_;
		my %got = (
			'ollama_help_assistant_num_ctx'     => '8192',
			'ollama_help_assistant_num_predict' => '1024',
			'ollama_help_assistant_temperature' => '0.4',
			'ollama_help_assistant_keep_alive'  => '5m',
		);
		my %out = (app => 'mail');
		foreach my $key ( @{ $ask->{'settings'} || [] } ) {
			$out{$key} = $got{$key} if exists $got{$key};
		}
		return \%out;
	};
	local %subs::ai_ollama_override_memo = ();

	my $over = subs::ai_ollama_role_override('help_assistant');
	is( $over->{'num_ctx'}, 8192, 'a role setting is read' );
	is( $over->{'keep_alive'}, '5m', 'the keep_alive setting is read too' );

	my %merged = ( %{$over} );
	my $opts = subs::ai_ollama_options('llama3.2', 8, 64 * $GB, 'help_assistant', \%merged);
	is( $opts->{'num_ctx'}, 8192, 'the role setting wins over the built-in window' );
	is( $opts->{'num_predict'}, 1024, 'the role setting wins over the built-in budget' );
	is( $opts->{'temperature'}, 0.4, 'the role setting wins over the built-in temperature' );

	# A per-turn opt is closer than the stored setting.
	my %over_then_opt = ( %{$over}, num_predict => 256 );
	is( subs::ai_ollama_options('llama3.2', 8, 64 * $GB, 'help_assistant', \%over_then_opt)->{'num_predict'},
		256, 'a per-call opt still wins over the role setting' );
}

# ---- the prompt estimate and the bounded note -----------------------------

my $tokens = subs::ai_ollama_prompt_tokens('x' x 4000, [ { role => 'user', content => 'y' x 4000 } ]);
ok( $tokens >= 2000 && $tokens <= 2100,
	'the estimate is about four bytes a token plus message framing (' . $tokens . ')' );

{
	no warnings 'redefine';
	my $log = TestLog->new;
	local $subs::log = $log;
	local %subs::ai_ollama_note_seen = ();
	my $opts = { num_ctx => 16384, num_predict => 2048, temperature => 0.2 };
	is( subs::ai_ollama_note('llama3.2', 'help_assistant', $opts, '15m', 4000), 1,
		'the first call for a profile is noted' );
	is( subs::ai_ollama_note('llama3.2', 'help_assistant', $opts, '15m', 4100), 0,
		'a second call on the same profile is not repeated' );
	is( scalar @{ $log->{lines} }, 1, 'one line, not one per call' );
	like( $log->{lines}[0], qr/ctx=16384 predict=2048 prompt~4000 tok .*keep_alive=15m/,
		'the line names the window, budget and prompt size' );

	# Prompt + budget past the window is the silent truncation warning.
	my $tight = { num_ctx => 8192, num_predict => 4096 };
	is( subs::ai_ollama_note('llama3.2', 'help_assistant', $tight, '15m', 6000), 1,
		'a tight window is noted' );
	like( join("\n", @{ $log->{lines} }), qr/exceed the 8192 window/,
		'the note says the daemon will drop the oldest tokens' );
}

# ---- fail fast -------------------------------------------------------------

is_deeply( subs::ai_ollama_timeout('coding_assistant'),
	{ connect => 5, inactivity => 300, request => 600 },
	'a coding turn keeps the long silence ceiling for a large-window prompt eval' );
is_deeply( subs::ai_ollama_timeout('help_assistant'),
	{ connect => 5, inactivity => 120, request => 600 },
	'a Guide turn is declared stalled after two minutes of silence' );
is_deeply( subs::ai_ollama_timeout(undef),
	{ connect => 5, inactivity => 120, request => 600 },
	'an unnamed role gets the short stall ceiling' );


# ---- caller-bounded model calls --------------------------------------------

# A voice or Guide turn can tighten its wire timeout without widening the
# provider default; invalid values are ignored.
{
	package TimeoutUA;
	sub new { return bless { calls => {} }, shift }
	sub connect_timeout { my ($s, $v) = @_; $s->{calls}{connect_timeout} = $v if @_ > 1; return $s }
	sub inactivity_timeout { my ($s, $v) = @_; $s->{calls}{inactivity_timeout} = $v if @_ > 1; return $s }
	sub request_timeout { my ($s, $v) = @_; $s->{calls}{request_timeout} = $v if @_ > 1; return $s }
	package main;
	my $ua = TimeoutUA->new;
	subs::_ai_apply_opt_timeout($ua, {
		connect_timeout => 5, inactivity_timeout => 12, request_timeout => 20,
	});
	is_deeply($ua->{calls}, { connect_timeout => 5, inactivity_timeout => 12, request_timeout => 20 },
		'a caller can bound all three wire timeouts');
	subs::_ai_apply_opt_timeout($ua, { request_timeout => 0, inactivity_timeout => 'bad' });
	is_deeply($ua->{calls}, { connect_timeout => 5, inactivity_timeout => 12, request_timeout => 20 },
		'zero and malformed bounds are ignored');
	my $ai2 = do {
		local $/;
		open my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Ai2.pm" or die $!;
		<$fh>;
	};
	like($ai2, qr/\$role eq 'help_assistant'[\s\S]*?request_timeout\(60\)/,
		'a Guide role call is bounded on a cloud provider as well as the local daemon');
}


# ---- a keep-warm ping keeps the slot but spends one token -----------------

is( subs::ai_ollama_predict_budget('deepseek-v4.1-flash:1017', 'coding_assistant',
	{ ping => 1, num_predict => 1 }, 'high'), 1,
	'a keep-warm ping asks for one token even on a thinking rung' );
is( subs::ai_ollama_options('llama3.2', 8, 64 * $GB, 'coding_assistant',
	{ ping => 1, num_predict => 1 }, 'high')->{'num_predict'}, 1,
	'a local ping body keeps its one-token budget beside the thinking slot' );
is( subs::ai_chat_output_budget('llama3.2', 'coding_assistant', { ping => 1 }, 'high'), 1,
	'a hosted ping body keeps one token as well' );
is( subs::ai_ollama_cloud_payload('llama3.2', 's', \@budget_wire, { ping => 1 },
	'coding_assistant', 'high')->{'options'}{'num_predict'}, 1,
	'and the cloud body does too' );
is( subs::ai_ollama_remote_payload('llama3.2', 's', \@budget_wire, { ping => 1 },
	'coding_assistant', 'high')->{'options'}{'num_predict'}, 1,
	'and a peer body as well' );

# ---- per-provider ping interval and concurrency ----------------------------

{
	no warnings 'redefine';
	my %cfg = (
		ai_openai_ping_seconds => '45',
		ai_ollama_ping_seconds => '0',
		ai_openai_concurrency  => '3',
		ai_ollama_concurrency  => '2',
	);
	local *subs::setting_grabber = sub {
		my ($ask) = @_;
		my $name = ref $ask eq 'HASH' ? ($ask->{'setting'} // '') : '';
		return exists $cfg{$name} ? $cfg{$name} : undef;
	};
	is( subs::ai_provider_ping_seconds('openai'), 45, 'a provider reads its own ping interval' );
	is( subs::ai_provider_ping_seconds('ollama'), 0, '0 turns pings off for that provider' );
	is( subs::ai_provider_ping_seconds('anthropic'), 120, 'an unset provider keeps the 120s default' );
	is( subs::ai_model_ping_seconds('openai:gpt-4o'), 45, 'a model resolves its provider ping setting' );
	is( subs::ai_model_ping_seconds('ollama_cloud:deepseek-v4.1-flash:1214'), 120,
		'ollama cloud is its own provider id' );
	is( subs::ai_provider_concurrency('openai'), 3, 'a provider reads its own concurrency cap' );
	is( subs::ai_provider_concurrency('ollama'), 2, 'a stored concurrency wins over the default' );
	is( subs::ai_provider_concurrency('anthropic'), 0, 'an unset provider is unlimited' );
	is( subs::ai_provider_default_concurrency('ollama'), 0,
		'local Ollama defaults to unlimited too' );
	is( subs::ai_provider_default_concurrency('openai'), 0, 'a hosted provider defaults to no cap' );
	is( subs::ai_provider_concurrency('unknown_provider'), 0, 'an unknown provider is ungated' );
	foreach my $pid (qw(ollama ollama_cloud cloudflare openai anthropic google xai deepseek alibaba alibaba_subscription mistral cohere groq openrouter opencode ollama_remote)) {
		is( subs::ai_provider_default_concurrency($pid), 0, "$pid defaults to unlimited" );
	}
	$cfg{'ai_google_ping_seconds'} = '99999';
	$cfg{'ai_google_concurrency'} = '999';
	is( subs::ai_provider_ping_seconds('google'), 3600, 'a huge ping interval is clamped' );
	is( subs::ai_provider_concurrency('google'), 64, 'a huge concurrency is clamped' );
	$cfg{'ai_google_ping_seconds'} = 'bad';
	$cfg{'ai_google_concurrency'} = 'bad';
	is( subs::ai_provider_ping_seconds('google'), 120, 'a malformed ping interval falls back' );
	is( subs::ai_provider_concurrency('google'), 0, 'a malformed concurrency falls back' );
}

# Concurrency slots are flock-ed files, so the cap holds across processes.
{
	require File::Temp;
	my $tmp = File::Temp::tempdir(CLEANUP => 1);
	my %cfg = ( ai_slotprov_concurrency => '1' );
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($ask) = @_;
		my $name = ref $ask eq 'HASH' ? ($ask->{'setting'} // '') : '';
		return $cfg{$name};
	};
	local *subs::home = sub { my $p = shift; $p = '' unless defined $p; $p =~ s{^~}{$tmp}; return $p };
	my ($g1, $e1) = subs::ai_provider_slot_acquire('slotprov', { slot_wait => 0 });
	ok( ref $g1, 'the first call takes the only slot' );
	is( $e1, '', 'with no error' );
	my ($g2, $e2) = subs::ai_provider_slot_acquire('slotprov', { slot_wait => 0 });
	ok( !defined $g2, 'a second call is refused while the slot is held' );
	is( $e2, 'busy', 'and says the provider is busy' );
	undef $g1;
	my ($g3, $e3) = subs::ai_provider_slot_acquire('slotprov', { slot_wait => 0 });
	ok( ref $g3, 'leaving scope releases the slot' );
	is( $e3, '', 'with no error' );
	undef $g3;
	$cfg{'ai_slotprov_concurrency'} = '0';
	my ($g4, $e4) = subs::ai_provider_slot_acquire('slotprov', { slot_wait => 0 });
	ok( !defined $g4, 'a zero concurrency takes no slot' );
	is( $e4, '', 'and reports no error, so the call proceeds ungated' );
}
{
	my $src = do {
		local $/;
		open my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Ai2.pm" or die $!;
		<$fh>;
	};
	like( $src, qr/ai_provider_slot_acquire\(\$provider, \$opt\)/,
		'ai_chat_raw takes a provider slot before the request' );
	like( $src, qr/sub ai_chat_parts_role\b.*?ai_chat_parts\(/s,
		'the Guide role path goes through the shared model call' );
	like( $src, qr/sub ai_chat_parts_with_fallback\b.*?ai_chat_parts\(/s,
		'the Coding fallback path goes through the shared model call' );
	like( $src, qr/sub evaluation_model_call_with_fallback\b.*?ai_chat_with_fallback\(/s,
		'the Evaluation path goes through the shared model call' );
}

done_testing();

# tests-for: perl/gb/03_engines_and_tools.pl lib/JawnOS/Manager/Part29.pm perl/help.pl lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm
# covers:    One capability registry for the local Guide, its associate and the
#           voice. The read-only `capabilities` tool searches the declared app
#           actions, the approved bindings and the learned verbs and answers with
#           the matches; the prompt tells the Guide to ask it before refusing. The
#           voice offers the same live registry plus every binding even when a
#           topic's scoped set is smaller, and falls back to the Guide's executor
#           for a live verb or binding it does not special-case (speaking a string,
#           holding a confirm/staged hash for the next yes).

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require JawnOS::Domain::Loader;

my $root = JawnOSTest::root();
require "$root/perl/gb.pl";
require "$root/perl/help.pl";
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	unformat_name format_name setting_grabber setting_setter
	agent_tool_active_bindings rightNow controller_builder
	voice_brain ai_role_models ai_role_thinking_effective
	evaluation_model_call_role json_from_model guide_resolve_action
	voice_card_show voice_last_reply_store say_it watch_reply
	voice_funnel_enabled voice_funnel_scope voice_funnel_fast voice_funnel_router
);

# ---------------------------------------------------------------- the registry
my $live = help::live_verb_names();
ok($live->{'capabilities'}, 'capabilities is a live Guide verb');
ok($live->{'money'}, 'money is live');
ok($live->{'weather'}, 'weather is live');
ok($live->{'travel'}, 'travel is live');
ok($live->{'request_tool'}, 'request_tool is live');

# ---------------------------------------------------------------- the prompt
{
	local *subs::setting_grabber = sub { return '' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	my $prompt = help::actions_prompt(undef, 0, '');
	like($prompt, qr/"action":"capabilities"/, 'the prompt offers capabilities');
	like($prompt, qr/capabilities is a lookup for choosing an action, never an answer/,
		'the prompt says to ask capabilities before refusing, and never as the answer');
	like($prompt, qr/Do not read its list back/, 'and forbids reading the capability list back');
	like($prompt, qr/Keep a spoken answer to one or two sentences/, 'the default prompt asks for a brief answer');
	like($prompt, qr/When a read returns an error or says it has no data/,
		'and asks for the read error itself, not an explanation');
	my $contract = help::guide_contract_prompt('guide', '', 'principal', '', 0);
	like($contract, qr/"action":"capabilities"/, 'the contract prompt offers capabilities');
	like($contract, qr/capabilities is a lookup for choosing an action, never the answer/,
		'and says the lookup is never the answer');
	like($contract, qr/"action":"consult_coding"/, 'and the Coding agent consult');

	my $binding = { name => 'volume_down', desc => 'lower the volume',
		words => 'turn the volume down', params => { app => 'sound', do => 'set_target' },
		args => { delta => '-10' } };
	local *subs::agent_tool_active_bindings = sub { return [ $binding ] };
	my $voice = help::actions_prompt({ say => 1, ask => 1 }, 0, '', 1);
	like($voice, qr/"action":"volume_down"/, 'a scoped voice prompt lists an active binding');
	like($voice, qr/LIVE ABILITIES/, 'and its live-abilities block');
	my $remote = help::actions_prompt({ say => 1, ask => 1 }, 0, '');
	unlike($remote, qr/"action":"volume_down"/, 'the remote channel keeps its smaller list');
	unlike($remote, qr/LIVE ABILITIES/, 'and is not handed the bindings');
}

# The Brief answers tick turns the sentence limit off without weakening the
# rule that a capability list is never the answer.
{
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return 'off' if (($q->{'setting'} // '') eq 'guide_brief');
		return '';
	};
	local *subs::agent_tool_active_bindings = sub { return [] };
	my $prompt = help::actions_prompt(undef, 0, '');
	unlike($prompt, qr/Keep a spoken answer to one or two sentences/, 'Brief answers off drops the sentence limit');
	like($prompt, qr/Do not pad an answer with what you could do instead/,
		'and keeps the answer-not-the-tool rule');
	like($prompt, qr/capabilities is a lookup for choosing an action, never an answer/,
		'and the no-capability-dump rule');
}

# ---------------------------------------------------------------- capabilities
{
	my $learned = encode_json([
		{ name => 'flip_lights', primitive => 'toggle', desc => 'flip the house lights',
		  params => { app => 'house' }, args => { state => 'on' } },
	]);
	my $binding = { name => 'volume_down', desc => 'lower the volume',
		words => 'turn the volume down', params => { app => 'sound', do => 'set_target' },
		args => { delta => '-10' } };
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return $learned if ($s->{'setting'} // '') eq 'guide_verbs';
		return '';
	};
	my $other = { name => 'market_milk', desc => 'add milk to the market list',
		words => 'add milk to the shopping list', params => { app => 'market', do => 'add_item' } };
	local *subs::agent_tool_active_bindings = sub { return [ $binding, $other ] };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};

	my $c = bless {}, 'FakeCapController';
	my $out = Manager::guide_verb_execute($c, { action => 'capabilities', query => 'turn down the volume' });
	like($out, qr/sound set_target \([^)]*delta[^)]*\) - turn the volume/, 'the declared sound action is listed with its params');
	like($out, qr/volume_down - turn the volume down/, 'the approved binding is listed');
	unlike($out, qr/I can do that:/, 'the Guide is not handed a spoken claim to read back');
	like($out, qr/lookup matches for choosing an action/, 'it is told the rows are lookup matches, not an answer');
	unlike($out, qr/flip_lights/, 'an unrelated learned verb is not listed');

	my $lights = Manager::guide_verb_execute($c, { action => 'capabilities', query => 'flip the lights' });
	like($lights, qr/flip_lights - flip the house lights/, 'the learned verb is found by its description');

	my $app = Manager::guide_verb_execute($c, { action => 'capabilities', app => 'sound' });
	like($app, qr/sound set_target/, 'naming the app lists its actions');
	unlike($app, qr/market_milk/, 'but not a binding that belongs to another app');

	my $none = Manager::guide_verb_execute($c, { action => 'capabilities', query => 'zibble the florp' });
	like($none, qr/^I can't do that\.$/, 'a miss is a plain refusal instead of a guess');
	unlike($none, qr/I found no action|I can do that/, 'with no list and no offer');
}

# A capability term matches a whole word, never a parameter's substring: "time"
# must not surface every action that carries a "timestamp" argument. Voice gets
# the short spoken summary, never the raw catalogue (it has no follow-up turn).
{
	local @gb::app_actions = (
		{ app => 'budget', do => 'account_balance', desc => 'read the balance',
		  params => { timestamp => 'the moment to read it' } },
		{ app => 'meals', do => 'usual', desc => 'read the usual meal time',
		  params => {} },
	);
	local *subs::setting_grabber = sub { return '' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	my $c = bless {}, 'FakeCapController';

	my $out = Manager::guide_verb_execute($c, { action => 'capabilities', query => 'usual lunch time' });
	like($out, qr/meals usual/, 'a whole word still matches its action');
	unlike($out, qr/budget account_balance/, '"time" no longer matches the timestamp parameter');

	my $voice = Manager::guide_verb_execute($c, { action => 'capabilities', query => 'usual lunch time' }, { voice => 1 });
	like($voice, qr/I can do that:/, 'voice keeps the short spoken summary');
	unlike($voice, qr/ - /, 'voice is not handed the description catalogue');
	unlike($voice, qr/\(/, 'voice is not handed the parameter list');
}

# One shared generic word is not an ability: a specific request that only
# grazes one word of several is refused plainly, never answered with a tour of
# the catalogue. Only a real (or app-scoped) match speaks "I can do that".
{
	local @gb::app_actions = (
		{ app => 'gallery', do => 'show', desc => 'open the picture viewer', params => {} },
		{ app => 'music', do => 'theatre', desc => 'switch the picture to the theatre', params => {} },
	);
	local *subs::setting_grabber = sub { return '' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	my $c = bless {}, 'FakeCapController';
	my $vague = Manager::guide_verb_execute($c,
		{ action => 'capabilities', query => 'make the picture bigger in the window' }, { voice => 1 });
	is($vague, "I can't do that.", 'a loose one-word match is refused, not claimed');
	my $guide = Manager::guide_verb_execute($c,
		{ action => 'capabilities', query => 'make the picture bigger in the window' });
	is($guide, "I can't do that.", 'the Guide gets the same plain refusal with no list');
	my $general = Manager::guide_verb_execute($c,
		{ action => 'capabilities', query => 'what can you do' }, { voice => 1 });
	like($general, qr/^I can: .*gallery show/s, 'a general catalogue question still lists abilities');
	unlike($general, qr/I can do that/, 'without claiming a specific request');
}

# The read verbs the browser runs as GET routes answer a voice turn the same way.
{
	my $seen;
	local *Manager::_guide_read_route = sub {
		my ($controller, $method, $path, $params) = @_;
		$seen = { method => $method, path => $path, params => $params };
		return 'It will be cold and clear.';
	};
	my $out = Manager::guide_verb_execute(bless({}, 'FakeCapController'),
		{ action => 'weather', when => 'tomorrow', what => 'highlow' });
	is($out, 'It will be cold and clear.', 'the weather read is spoken');
	is($seen->{'method'}, 'get', 'as a GET');
	is($seen->{'path'}, '/manager/help/weather', 'to the same route the browser uses');
	is_deeply($seen->{'params'}, { when => 'tomorrow', what => 'highlow' },
		'with the declared arguments');
}

# ---------------------------------------------------------------- voice parity
package TestLog;
sub info { }
sub warn { }
sub error { }
package main;

local $subs::log = bless {}, 'TestLog';
local *Manager::app_action_pending_take = sub { return undef };
local *Manager::app_action_pending_peek = sub { return 0 };
local *subs::controller_builder = sub { return bless {}, 'FakeCapController' };
local *subs::rightNow = sub { return 1766000000000 };
local *subs::ai_role_models = sub { return ('test-model', '') };
local *subs::ai_role_thinking_effective = sub { return 'off' };
local *subs::setting_grabber = sub { return '' };
local *subs::voice_funnel_enabled = sub { return 1 };
local *subs::voice_funnel_fast = sub { return undef };
local *subs::voice_funnel_router = sub { return undef };
local *subs::voice_card_show = sub { return 1 };
local *subs::voice_last_reply_store = sub { return 1 };
local *subs::say_it = sub { return 1 };

my $binding = { name => 'volume_down', desc => 'lower the volume',
	words => 'turn the volume down', params => { app => 'sound', do => 'set_target' },
	args => { delta => '-10' } };

{
	my (@captured, @replied);
	local *subs::agent_tool_active_bindings = sub { return [ $binding ] };
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	# A topic's scoped set is deliberately small; the live registry and the binding
	# must still be offered.
	local *subs::voice_funnel_scope = sub {
		return { ok => 1, id => 'weather', app => 'weather', title => 'Weather',
			briefing => 'Title: Weather', score => 90,
			verbs => { map { $_ => 1 } qw/say ask done where_when/ } };
	};
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user) = @_;
		push @captured, $system;
		return ('{"action":"say","text":"ok"}', undef);
	};
	local *Manager::guide_verb_execute = sub { return 'not reached' };
	my $out = subs::voice_brain("what's the weather", { chip_id => 'watch-test', ts => 1766000000000 });
	ok($out && $out->{'handled'}, 'the scoped turn still answers');
	like($captured[0] // '', qr/\{"verb":"read"/, 'the voice prompt offers the contract read shape for a live verb the topic did not list');
	like($captured[0] // '', qr/\{"verb":"act"/, 'and the contract act shape');
	like($captured[0] // '', qr/"action":"volume_down"/, 'and the approved binding by name');
}

{
	my @replied;
	local *subs::agent_tool_active_bindings = sub { return [ $binding ] };
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	# This case pins the binding path through the spoken model; the panel's
	# deterministic intent chain has its own cases.
	local *help::guide_intent_plan = sub { return undef };
	local *subs::voice_funnel_scope = sub {
		return { ok => 1, app => 'test', title => 'Test',
			verbs => { map { $_ => 1 } qw/say ask done/ } };
	};
	local *Manager::guide_verb_execute = sub {
		my ($c, $action, $opts) = @_;
		return 'You have 42 dollars available.'
			if ($action->{'action'} // '') eq 'money';
		return 'Turned it down.' if ($action->{'action'} // '') eq 'volume_down';
		return 'no such command: ' . ($action->{'action'} // '');
	};
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { return ('{"action":"money","mode":"available"}', undef) };
	my $out = subs::voice_brain('how much money do I have', { chip_id => 'watch-test', ts => 1766000000000 });
	ok($out && $out->{'handled'}, 'a money turn the topic did not list is handled');
	is($replied[0] // '', 'You have 42 dollars available.', 'the server read is spoken');

	@replied = ();
	local *subs::evaluation_model_call_role = sub { return ('{"action":"volume_down","delta":"-10"}', undef) };
	my $bound = subs::voice_brain('turn the volume down', { chip_id => 'watch-test', ts => 1766000000000 });
	ok($bound && $bound->{'handled'}, 'a binding is allowed even when the topic never listed it');
	is($replied[0] // '', 'Turned it down.', 'and its answer is spoken');

	@replied = ();
	local *Manager::guide_verb_execute = sub {
		return { confirm => 1, staged => 'held-1', speech => 'I can change the volume. Say yes.' };
	};
	local *subs::evaluation_model_call_role = sub { return ('{"action":"volume_down","delta":"-10"}', undef) };
	my $held = subs::voice_brain('turn the volume down', { chip_id => 'watch-test', ts => 1766000000000 });
	ok($held && $held->{'handled'}, 'a write binding is held for the next yes');
	is($held->{'staged'} // '', 'held-1', 'the held id rides on the result');
	is($replied[0] // '', 'I can change the volume. Say yes.', 'and the confirmation is spoken');

	@replied = ();
	local *Manager::guide_verb_execute = sub { return 'not reached' };
	local *subs::evaluation_model_call_role = sub { return ('{"action":"made_up_verb"}', undef) };
	my $unknown = subs::voice_brain('do something unknown', { chip_id => 'watch-test', ts => 1766000000000 });
	ok(!defined $unknown, 'an unknown verb is still refused');
	is(scalar @replied, 0, 'and says nothing');
}

done_testing();

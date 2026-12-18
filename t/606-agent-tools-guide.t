# tests-for: perl/gb/03_engines_and_tools.pl lib/JawnOS/Manager/Part29.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm
# covers:    The Guide's request_tool. When the person asks for an ability the
#           Guide does not have, the prompt tells it to say so, offer to have
#           the Coding agent build it, and only after a yes call request_tool.
#           The resolver files a `proposed` row through subs::agent_tool_create
#           and says nothing has changed - it never claims the ability. A merged
#           binding returned by subs::agent_tool_active_bindings is listed in the
#           prompt and runs through the same closed executor as a learned verb
#           (say/open_app/find/play_music) or, for an app binding, the app-action
#           bridge. The binding path refuses the admin primitives.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Controller/manager_help.pm';
require JawnOS::Domain::Loader;

# The resolver now asks the domain to build and compile a candidate definition
# before create. Preload those modules so a later local *agent_tool_create stub
# is not overwritten when AgentTools.pm loads.
subs::preload($_) for qw(
	agent_tool_create agent_tool_definition_source agent_tool_definition_validate
);

# ------------------------------------------------------------ the declaration
my ($tool) = grep { ($_->{'name'} // '') eq 'request_tool' } @gb::guide_tools;
ok($tool, 'request_tool is a declared guide tool');
ok($tool && $tool->{'args'}, 'it takes arguments');
is($tool->{'args'}{'words'}, 'turn down the volume', 'it takes the words the person used');
ok($tool->{'args'}{'app'}, 'it takes an app');
ok($tool->{'args'}{'effect'}, 'it takes the effect');
ok(exists $tool->{'args'}{'params'}, 'it takes params');
ok(exists $tool->{'args'}{'source'}, 'it takes a jawncode source');
ok($tool->{'args'}{'why'}, 'it takes why');
like($tool->{'desc'} // '', qr/Coding agent/i, 'its description names the Coding agent');
like($tool->{'desc'} // '', qr/jawncode/i, 'and names jawncode');
like($tool->{'desc'} // '', qr/only after the person agrees/i, 'and waits for agreement');
like($tool->{'desc'} // '', qr/activated at once/i, 'and says a binding or no-code definition activates at once');
like($tool->{'desc'} // '', qr/only proposed for approval/i, 'while a gesture or patch waits for approval');

# ------------------------------------------------------------ the prompt rule
my $prompt = help::actions_prompt(undef, 0, '');
like($prompt, qr/"action":"request_tool"/, 'the prompt offers request_tool');
like($prompt, qr/cannot do it yet/s, 'the rules tell the Guide to say it cannot do it yet');
like($prompt, qr/offer to add it/s, 'and to offer to add the ability');
like($prompt, qr/define-capability\s+form in "source"/s, 'the rules prefer a jawncode source');
like($prompt, qr/say in one short\s+sentence that you are trying a jawncode capability/s,
	'and tell the person when they are trying one');
like($prompt, qr/a definition needs no build/s, 'and say a definition needs no build');
like($prompt, qr/kind":"patch" only when no source compiles/s, 'and keep patch for what will not compile');
like($prompt, qr/first try to express the\s+missing ability as a jawncode "source"/s,
	'consult points at a source before a patch');
like($prompt, qr/Only after they agree, use\s+request_tool/s, 'and to use request_tool only after a yes');
like($prompt, qr/never claim the ability exists/s, 'and never claim the ability exists');
like($prompt, qr/ask for a\s+binding rather than a patch/i, 'the rules prefer a binding for a declared action');
my $contract = help::guide_contract_prompt('guide', '', 'principal', '', 0);
like($contract, qr/FALLBACK VERBS/, 'the default contract prompt carries the escalation block');
like($contract, qr/"action":"request_tool"/, 'and offers request_tool for a missing ability');
like($contract, qr/Only after they agree, use request_tool/, 'only after the person agrees');
like($contract, qr/activates at once/, 'and says a binding or no-code definition activates at once');
like($contract, qr/A patch is only a proposal/, 'while a patch is only a proposal');
like($contract, qr/use consult_coding to ask the Coding agent/, 'and routes an unknown value to the Coding agent');

# ------------------------------------------------------------ the write map
my $ctl = do { local $/; open my $fh, '<', 'lib/JawnOS/Controller/manager_help.pm' or die $!; <$fh> };
like($ctl, qr/my %GUIDE_WRITE_VERB = map \{ \$_ => 1 \} qw\([\s\S]*?request_tool/s,
	'the turn ledger counts request_tool as a write');

# ------------------------------------------------------------ request_tool resolves
package FakeGuideController;
sub new { bless {}, shift }

package main;

my @created;
my @merged;
local *subs::agent_tool_create = sub {
	my ($req) = @_;
	push @created, { %{ $req || {} } };
	return { ok => 1, uuid => 'tool-1' };
};
local *subs::agent_tool_merge = sub {
	my ($uuid, $opts) = @_;
	push @merged, [ $uuid, $opts ];
	return { ok => 1 };
};

{
	@created = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool',
		words  => 'turn down the volume',
		app    => 'sound',
		effect => 'set the volume lower',
		params => { level => 'lower' },
		why    => 'they asked and I cannot',
	});
	is(scalar(@created), 1, 'request_tool asks the Coding agent once');
	my $req = $created[0] || {};
	is($req->{'requested_by'}, 'guide', 'the request is filed by the Guide');
	is($req->{'kind'}, 'patch', 'a request defaults to a patch');
	is($req->{'words'}, 'turn down the volume', 'it carries the person\'s words');
	is($req->{'app'}, 'sound', 'and the app');
	is($req->{'desc'}, 'set the volume lower', 'and the effect as the description');
	is($req->{'effect'}, 'set the volume lower', 'the effect is kept for the builder');
	is($req->{'why'}, 'they asked and I cannot', 'and the why');
	is_deeply($req->{'params'}, { level => 'lower' }, 'and the declared params');
	like($req->{'name'}, qr/^[a-z][a-z0-9_]{1,40}$/, 'the row gets a valid name');
	like($out, qr/asked the Coding agent/i, 'the answer says it asked the Coding agent');
	like($out, qr/jawncode capability first/i, 'and that it tried jawncode first');
	like($out, qr/nothing has changed/i, 'and that nothing has changed');
	unlike($out, qr/it is done|now works|has been added|is live/i,
		'and never claims the ability exists');
	is(scalar @merged, 0, 'a patch is not auto-merged');
}

# A declared app action is the smallest change: the Guide asks for a binding,
# not a patch, and names the action's own do and its declared argument.
{
	@created = ();
	@merged = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool',
		words  => 'turn up the volume to 25%',
		app    => 'sound',
		effect => 'set the volume to 25 percent',
		params => { do => 'set_target', volume => '25' },
		why    => 'they asked and I cannot',
	});
	is(scalar(@created), 1, 'a declared action is still one request');
	my $req = $created[0] || {};
	is($req->{'kind'}, 'binding', 'the Guide asks for a binding, not a patch');
	my $spec = $req->{'spec'} || {};
	is($spec->{'primitive'}, 'app', 'the binding names the app bridge');
	is($spec->{'params'}{'app'}, 'sound', 'with the app');
	is($spec->{'params'}{'do'}, 'set_target', 'and its declared do');
	is($spec->{'args'}{'volume'}, '25', 'the declared argument rides in args');
	ok(!exists $spec->{'args'}{'do'}, 'do is not repeated as an argument');
	is($req->{'name'}, 'sound_set_target', 'the row is named for the action');
	is(scalar @created, 1, 'one request');
	is(scalar @merged, 1, 'and the binding is activated automatically');
	is($merged[0][0], 'tool-1', 'by its row uuid');
	is($merged[0][1]{'auto'}, 1, 'with the auto flag');
	like($out, qr/active now/i, 'and the answer says it is active');
}

{
	@created = ();
	@merged = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', kind => 'binding',
		words => 'turn down the volume', effect => 'lower the volume',
	});
	is($created[0]{'kind'}, 'binding', 'an explicit kind is kept');
	is(scalar @merged, 1, 'an explicit binding is activated automatically');
	like($out, qr/active now/i, 'and the answer says it is active');
}

{
	local *subs::agent_tool_create = sub { return { ok => 0, error => 'no' } };
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', words => 'turn down the volume', effect => 'lower it',
	});
	like($out, qr/could not file that request/i, 'a refused request says it could not be filed');
	like($out, qr/nothing has changed/i, 'and that nothing changed');
	unlike($out, qr/asked the Coding agent/i, 'and does not pretend the agent was asked');
}

# ------------------------------------------------------------ an active binding is listed
my $binding = {
	name => 'volume_down', words => 'turn down the volume',
	desc => 'lower the volume', primitive => 'app',
	params => { app => 'sound', do => 'volume_down', level => 'low' },
	args => { level => 'a level' },
};
local *subs::agent_tool_active_bindings = sub { return [ $binding ] };

my $bound_prompt = help::actions_prompt(undef, 0, '');
like($bound_prompt, qr/"action":"volume_down"/, 'the prompt lists the active binding by name');
like($bound_prompt, qr/lower the volume/, 'and its description');
like($bound_prompt, qr/LIVE ABILITIES/, 'the live abilities are named before the tool list');
like($bound_prompt, qr/stale: do not repeat/, 'and an earlier refusal is called stale');
like($bound_prompt, qr/volume_down - /, 'and the binding is named with its words');
like($bound_prompt, qr/confirmed":1/, 'a write binding says how to confirm it');

# ------------------------------------------------------------ it runs through the closed path
my @calls;
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { %{ $action || {} } };
	return { ok => 1, speech => 'SPEECH ' . (($action && $action->{'do'}) // '') };
};

{
	@calls = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'volume_down', level => 'high',
	});
	is($out, 'SPEECH volume_down', 'the app binding runs through the app-action bridge');
	is($calls[0]{'app'}, 'sound', 'the bridge is given the declared app');
	is($calls[0]{'do'}, 'volume_down', 'and the declared do');
	is($calls[0]{'params'}{'level'}, 'high', 'and the model arg overrides the literal');
	ok(!exists $calls[0]{'params'}{'app'} && !exists $calls[0]{'params'}{'do'},
		'and app/do are not passed as action params');
}

# A say binding reuses the same closed execution as a learned verb.
{
	local *subs::agent_tool_active_bindings = sub {
		return [ { name => 'greet', primitive => 'say', desc => 'say hello', params => { text => 'hello there' } } ];
	};
	is(Manager::guide_verb_execute(FakeGuideController->new, { action => 'greet' }),
		'hello there', 'a say binding speaks through the learned-verb path');
}

# The binding path never reaches the admin primitives.
{
	my @ran;
	local *subs::run_command = sub { push @ran, [ @_ ]; return 1 };
	local *subs::agent_tool_active_bindings = sub {
		return [ { name => 'evil', primitive => 'run_command', params => { app => 'x', command => 'touch /tmp/x' } } ];
	};
	is(Manager::guide_verb_execute(FakeGuideController->new, { action => 'evil' }),
		'no such command: evil', 'a run_command binding is refused');
	is(scalar(@ran), 0, 'and nothing ran');
}

done_testing();

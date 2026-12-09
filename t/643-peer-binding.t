# tests-for: lib/JawnOS/Manager/Part28.pm perl/help.pl lib/JawnOS/Domain/AgentTools.pm docs/jawncode.md
# covers:    An approved binding is part of the peer rail's one surface. The
#            prompt lists it and the verb gate accepts it, and the peer runs its
#            closed primitive through the same executor the Guide uses (a merged
#            `app` binding reaches the app bridge; a `say` binding speaks). A
#            binding that is not in the active set is neither offered nor
#            accepted. A compiled peer definition and a learned verb still run,
#            and the set the prompt offers is exactly the set the gate accepts.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings
	agent_tool_definition_validate capability_lang_hash
	setting_grabber guide_rules_read rightNow
	evaluation_model_call_role json_from_model ai_role_thinking_effective
);

package TestController;
sub new { return bless {}, shift }

package main;

# ------------------------------------------------------------ the records
# One merged `app` binding (a closed declared action), one `say` binding, a
# learned verb, and a compiled peer definition. `guide_only` is a compiled
# definition whose surfaces do not include `peer`, and `quiet_hours` is the name
# of a binding that is not active - disabled or unapproved - so it is in neither
# the prompt nor the gate.
my @BINDINGS = (
	{
		name => 'volume_down', words => 'turn down the volume',
		desc => 'lower the volume', primitive => 'app',
		params => { app => 'sound', do => 'volume_down' },
		args => { level => 'a level' },
	},
	{
		name => 'greet', words => 'say hello', desc => 'say hello',
		primitive => 'say', params => { text => 'hello there' },
	},
);
my $DISABLED_NAME = 'quiet_hours';
my $LEARNED = { name => 'my_learned', primitive => 'say', params => { text => 'learned says hi' }, desc => 'a learned verb' };

my $peer_source = '(define-capability (peer_note)'
	. ' (words "peer note") (desc "peer note")'
	. ' (surfaces :guide :peer) (does (say "peer says hi")))';
my $peer_valid = subs::agent_tool_definition_validate($peer_source);
ok($peer_valid->{'ok'}, 'the peer definition compiles');
my $peer_def = {
	name => $peer_valid->{'name'}, source => $peer_valid->{'source'},
	compiled => $peer_valid->{'compiled'}, spec_hash => $peer_valid->{'hash'},
};
my $guide_only = {
	name => 'guide_only',
	compiled => {
		kind => 'capability',
		capability => {
			name => 'guide_only', surfaces => ['guide'], slots => {},
			desc => 'guide only', words => ['guide only'],
		},
	},
};

my @DEFS = ($peer_def, $guide_only);
# The peer built-ins are the registry rows carrying `peer`; the rail derives
# them at call time, so the test reads the same live registry the gate does.
my @declared = map { $_->{'name'} // '' }
	grep { ref $_ eq 'HASH' && $_->{'peer'} && !$_->{'planned'} } @gb::guide_tools;

my $c = TestController->new;

# ------------------------------------------------------------ shared stubs
my (@prompts, @calls, @replies);
{
	local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
	local *subs::agent_tool_active_bindings = sub { return [ @BINDINGS ] };
	local *subs::setting_grabber = sub { return '' };
	local *subs::guide_rules_read = sub { return [] };
	local *subs::rightNow = sub { return 1766000000000 };
	local *help::learned_verbs = sub { return [$LEARNED] };
	local *subs::ai_role_thinking_effective = sub { return 'off' };
	local *subs::evaluation_model_call_role = sub {
		my (undef, $system) = @_;
		push @prompts, $system;
		return ('{"action":"say","text":"ok"}', undef);
	};
	local *subs::json_from_model = sub { return { action => 'say', text => 'ok' } };
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *Manager::app_action_execute = sub {
		my (undef, $action) = @_;
		push @calls, { %{ $action || {} } };
		return { ok => 1, speech => 'did ' . (($action && $action->{'do'}) // 'it') };
	};
	local *Websocket::console_command = sub { return 'console' };
	local *Websocket::send = sub { return 1 };

	# ---- the prompt and the gate read one set -----------------------------
	# Hold the executor so a gate probe or the text turn cannot have an effect;
	# this block is about which names the rail accepts and offers.
	{
		local *Manager::remote_command_execute = sub {
			my (undef, $action) = @_;
			push @replies, $action->{'action'} // '';
			return 'ran ' . ($action->{'action'} // '');
		};

		my @probe = (@declared, 'volume_down', 'greet', 'my_learned', 'peer_note',
			'guide_only', $DISABLED_NAME, 'find', 'create', 'money', 'weather');
		my %accepted;
		foreach my $verb (@probe) {
			my $r = Manager::remote_command_run($c, { verb => $verb });
			$accepted{$verb} = 1 if $r->{'ok'};
		}
		is_deeply(
			[ sort keys %accepted ],
			[ sort(@declared, 'volume_down', 'greet', 'my_learned', 'peer_note') ],
			'the gate accepts the declared verbs, the active bindings, the learned verb and the peer definition only',
		);
		ok(!$accepted{$DISABLED_NAME}, 'a binding outside the active set is refused by the gate');
		ok(!$accepted{'guide_only'}, 'a definition without a peer surface is refused by the gate');

		@prompts = ();
		my $turn = Manager::remote_command_run($c, { text => 'do the thing', model => 'test-model' });
		ok($turn->{'ok'}, 'a text command is read by the peer guide');
		my $prompt = $prompts[0] // '';

		# The prompt's action examples are the two-space tool/ability lines; the
		# rules below them mention actions in prose but never at that indent.
		my %offered;
		while ($prompt =~ /^  \{"action":"([^"]+)"/mg) {
			$offered{$1} = 1;
		}
		is_deeply(
			[ sort keys %offered ],
			[ sort keys %accepted ],
			'the set the prompt offers is exactly the set the gate accepts',
		);
		like($prompt, qr/"action":"volume_down"/, 'the merged app binding is offered');
		like($prompt, qr/"action":"greet"/, 'the say binding is offered');
		like($prompt, qr/"action":"my_learned"/, 'the learned verb is still offered');
		like($prompt, qr/"action":"peer_note"/, 'the peer definition is still offered');
		unlike($prompt, qr/"action":"guide_only"/, 'the guide-only definition is not offered');
		unlike($prompt, qr/"action":"\Q$DISABLED_NAME\E"/, 'the inactive binding is not offered');
	}

	# ---- an approved binding runs over the peer ---------------------------
	@calls = ();
	my $app_run = Manager::remote_command_run($c, { verb => 'volume_down', args => '{"level":"low"}' });
	ok($app_run->{'ok'}, 'the app binding is accepted by the gate');
	is($app_run->{'observation'}, 'did volume_down', 'and the peer reports the bridge speech');
	is($calls[0]{'app'}, 'sound', 'the app binding reaches the declared app');
	is($calls[0]{'do'}, 'volume_down', 'and the declared do');
	is($calls[0]{'params'}{'level'}, 'low', 'the model argument fills the declared arg');
	ok(!exists $calls[0]{'params'}{'app'} && !exists $calls[0]{'params'}{'do'},
		'app and do are not passed as action params');

	my $say_run = Manager::remote_command_run($c, { verb => 'greet' });
	ok($say_run->{'ok'}, 'the say binding is accepted by the gate');
	is($say_run->{'observation'}, 'hello there', 'and speaks through the shared executor');

	my $learned_run = Manager::remote_command_run($c, { verb => 'my_learned' });
	ok($learned_run->{'ok'}, 'a learned verb is still accepted');
	is($learned_run->{'observation'}, 'learned says hi', 'and still runs');

	my $def_run = Manager::remote_command_run($c, { verb => 'peer_note' });
	ok($def_run->{'ok'}, 'a peer definition is still accepted');
	is($def_run->{'observation'}, 'peer says hi', 'and still runs through the peer surface');

	# ---- an inactive binding is refused and never runs --------------------
	@calls = ();
	@replies = ();
	my $off = Manager::remote_command_run($c, { verb => $DISABLED_NAME });
	ok(!$off->{'ok'}, 'a disabled or unapproved binding is refused by the gate');
	like($off->{'error'} // '', qr/unknown verb/, 'and the refusal names the verb');
	is(scalar @calls, 0, 'no app action ran for it');
	is(scalar @replies, 0, 'and the peer executor was never reached');
}

# ------------------------------------------------------------ docs
my $doc = read_file('docs/jawncode.md');
like($doc, qr/approved binding/, 'the peer section names approved bindings');
like($doc, qr/help::binding_verb_names/, 'and says the peer set reads the same binding list');

done_testing();

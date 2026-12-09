# tests-for: lib/JawnOS/Manager/Part28.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/CapabilityLang.pm perl/help.pl perl/gb/03_engines_and_tools.pl
# covers:    The peer rail has one control surface. Its allow-list is the
#            registry-flagged guide tools plus every compiled definition whose
#            capabilities declare `peer` plus the approved bindings plus the
#            learned verbs; the same hash feeds the prompt and the verb gate, so
#            neither offers a verb the other refuses. The eight built-ins are the
#            guide-tool rows that carry the registry `peer` flag (the compiler
#            still keeps `tool` off `peer`, so it is data, not a compiled
#            surface). The wrist's voice_command_parse is pinned as a generic
#            on/off fast lane with no app vocabulary, and the voice allow-list
#            keeps no second literal.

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

subs::preload($_) for qw(
	voice_command_parse
	agent_tool_active_definitions agent_tool_active_bindings
	setting_grabber guide_rules_read rightNow
	evaluation_model_call_role json_from_model ai_role_thinking_effective
	capability_lang_emit_guide_tool capability_lang_compile
);

package TestController;
sub new { return bless {}, shift }

package main;

# ------------------------------------------------------------ the wrist lane
# voice_command_parse is a generic fast lane, not a command surface: the words
# are on/off synonyms and the target is any app name, resolved later by that
# app's own settings. There is no app vocabulary to compare against a registry.
my $on = subs::voice_command_parse('hey jawn start zorblax machine', 0);
is($on->{'status'}, 'ok', 'an on word after the wake phrase parses');
is($on->{'want'}, 'on', 'and means on');
is($on->{'target'}, 'zorblax machine', 'the target is any words, not a registry app');

my $off = subs::voice_command_parse('hey jawn stop the flux capacitor', 0);
is($off->{'status'}, 'ok', 'an off word parses');
is($off->{'want'}, 'off', 'and means off');
is($off->{'target'}, 'the flux capacitor', 'with the same free target');

my $no = subs::voice_command_parse('hey jawn fly away', 0);
is($no->{'status'}, 'no_verb', 'a word outside the on/off synonyms is not a command');

my $wake = subs::voice_command_parse('begin zorblax', 1);
is($wake->{'status'}, 'ok', 'a wake-word clip needs no spoken phrase');
is($wake->{'target'}, 'zorblax', 'and still treats the rest as a free target');

# ------------------------------------------------------------ the peer surface
my %tool = map { ($_->{'name'} // '') => $_ } @gb::guide_tools;

# Exactly the eight tools remote_command_execute runs, and exactly the registry
# rows that carry `peer` - the projection never widens the set.
my @flagged = sort map { $_->{'name'} // '' }
	grep { ref $_ eq 'HASH' && $_->{'peer'} && !$_->{'planned'} } @gb::guide_tools;
ok(scalar @flagged, 'the peer built-in surface is derived from the registry');
is_deeply(
	[ @flagged ],
	[ sort qw(open_app close_app play_music measure where_when say ask done) ],
	'the peer built-in surface is exactly the eight tools remote_command_execute runs');
foreach my $name (@flagged) {
	ok($tool{$name} && !$tool{$name}{'planned'}, "$name is a live guide tool");
}

# The peer flag is registry data. The compiler still emits a guide tool through
# the generic `tool` primitive, and %CAP_PRIM_SURFACE keeps `tool` off `peer`, so
# a compiled guide tool carries no peer surface. The projection remains because
# the compiled record cannot carry it; the emitter copies the flag into the
# generated module instead.
{
	my $source = subs::capability_lang_emit_guide_tool($tool{'open_app'});
	my $compiled = subs::capability_lang_compile($source);
	my ($cap) = @{ $compiled->{'capabilities'} || [] };
	ok($compiled->{'ok'}, 'a peer-flagged guide tool still compiles');
	ok(!grep({ $_ eq 'peer' } @{ $cap->{'surfaces'} || [] }),
		'the compiled guide tool carries no peer surface; the registry flag is the projection');
}

# A compiled cap bundle: `definition_visible_on` reads the capability's own
# surfaces, so these three exercise the real filter, not a stub of it.
my $definition = sub {
	my ($name, $surfaces, $desc) = @_;
	return {
		name => $name,
		compiled => {
			kind => 'capability',
			capability => {
				name => $name,
				surfaces => $surfaces,
				slots => {},
				desc => $desc,
				words => [$desc],
			},
		},
	};
};
my @DEFS = (
	$definition->('peer_note', [ 'peer', 'guide' ], 'peer note'),
	$definition->('guide_only', ['guide'], 'guide only'),
	$definition->('voice_note', [ 'voice', 'guide' ], 'voice note'),
);
my $LEARNED = { name => 'my_learned', primitive => 'say', params => { text => 'hi' }, desc => 'a learned verb' };
my $BINDING = { name => 'my_binding', words => 'do the bound thing', desc => 'a bound ability',
	primitive => 'say', params => { text => 'bound says hi' } };

my (@prompts, @ran);
{
	local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
	local *subs::agent_tool_active_bindings = sub { return [$BINDING] };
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
	local *Manager::remote_command_execute = sub {
		my (undef, $action) = @_;
		push @ran, $action->{'action'} // '';
		return 'ran ' . ($action->{'action'} // '');
	};

	my $c = TestController->new;

	# ---- the allow-list: flagged guide tools + peer definitions + binding + learned
	# Probe the verb gate itself so the assertion is about what the rail
	# accepts, not a copy of the helper's own logic.
	my @probe = (@flagged, 'peer_note', 'guide_only', 'voice_note', 'my_learned', 'my_binding',
		'find', 'create', 'money', 'weather');
	my %accepted;
	foreach my $verb (@probe) {
		my $r = Manager::remote_command_run($c, { verb => $verb });
		$accepted{$verb} = 1 if $r->{'ok'};
	}
	is_deeply(
		[ sort keys %accepted ],
		[ sort(@flagged, 'peer_note', 'my_learned', 'my_binding') ],
		'the peer set is the flagged guide tools, compiled peer definitions, bindings and learned verbs',
	);
	ok(!$accepted{'find'}, 'a guide tool without the peer flag is refused by the gate');
	ok(!$accepted{'guide_only'}, 'a guide-only definition is refused by the gate');
	ok(!$accepted{'voice_note'}, 'a voice-only definition is refused by the gate');

	# ---- derived at call time, not when Part28 loaded ---------------------
	# A harness may load Part28 before perl/gb/03. Start with an empty registry
	# and set it afterwards: the gate reads the list it sees now, not a snapshot
	# taken at load.
	{
		local @gb::guide_tools = ();
		ok(!Manager::remote_command_run($c, { verb => 'open_app' })->{'ok'},
			'an empty registry offers no built-in peer verb');
		local @gb::guide_tools = ({ name => 'open_app', peer => 1 });
		ok(Manager::remote_command_run($c, { verb => 'open_app' })->{'ok'},
			'a peer row set after load is seen by the next gate check');
	}
	{
		my @saved = @gb::guide_tools;
		local @gb::guide_tools = (@saved, { name => 'late_peer_tool', peer => 1 });
		ok(Manager::remote_command_run($c, { verb => 'late_peer_tool' })->{'ok'},
			'a peer row added at runtime is accepted');
	}

	foreach my $verb (qw(qa_install qa_retime qa_run_now release_probe release_now)) {
		ok(Manager::remote_command_run($c, { verb => $verb })->{'ok'},
			"$verb stays a machine action, not a Guide verb");
	}

	# ---- the prompt reads the same set -------------------------------------
	@prompts = ();
	my $turn = Manager::remote_command_run($c, { text => 'do the thing', model => 'test-model' });
	ok($turn->{'ok'}, 'a text command is read by the peer guide');
	my $prompt = $prompts[0] // '';
	# The action-example lines are the two-space tool/ability lines; the rules
	# below them mention actions in prose but never at that indent.
	my %offered;
	while ($prompt =~ /^  \{"action":"([^"]+)"/mg) {
		$offered{$1} = 1;
	}
	is_deeply(
		[ sort keys %offered ],
		[ sort keys %accepted ],
		'the set the prompt offers is exactly the set the gate accepts',
	);
	foreach my $verb (@flagged) {
		like($prompt, qr/\{"action":"\Q$verb\E"/, "the prompt offers $verb");
	}
	foreach my $verb (qw(find create money weather)) {
		unlike($prompt, qr/\{"action":"\Q$verb\E"/, "the prompt does not offer $verb");
	}
	like($prompt, qr/\{"action":"peer_note"/, 'a compiled peer definition is offered');
	unlike($prompt, qr/\{"action":"guide_only"/, 'a guide-only definition is not offered');
	unlike($prompt, qr/\{"action":"voice_note"/, 'a voice-only definition is not offered');
	like($prompt, qr/\{"action":"my_learned"/, 'a learned verb is offered');
	like($prompt, qr/\{"action":"my_binding"/, 'an approved binding is offered');
}


# ------------------------------------------------------------ no second list
# The peer prompt and gate now share one derived hash, and the voice reads the
# compiled registry instead of a second literal in the brain.
unlike(read_file('lib/JawnOS/Manager/Part28.pm'), qr/my\s+%remote_verbs\b/,
	'the peer rail no longer builds a local verb hash');
unlike(read_file('lib/JawnOS/Domain/Ai.pm'),
	qr/qw\/say ask done program measure where_when create remind generate/,
	'the voice allow-list is not a second hand-written vocabulary');

done_testing();

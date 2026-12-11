# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/help.pl
# covers:    The Guide's multi-intent `program` action. A plan of independent
#           steps runs in the person's order; a program with a write is staged
#           exactly once for the whole list and runs every step on resume; a
#           program of only reads runs immediately; and a step that fails stops
#           the rest and the result names it (failed_step / steps_done). The
#           model bridge is exercised through voice_brain with a stubbed model
#           reply, so no Ollama or network is needed. The per-step executors are
#           stubbed and their call order is recorded.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

&subs::preload('voice_brain');

package ProgramTestController;
sub new { return bless {}, shift }
sub param { return undef }
sub session { return undef }
package TestLog;
sub info { }
sub warn { }
sub error { }
package main;

# A minimal controller the executor can pass to the app bridge.
sub controller { return ProgramTestController->new }

# ---- one model reply carrying two steps runs both, in order ----------------
{
	my @order;
	my $program = {
		action => 'program',
		steps => [
			{ action => 'app', app => 'music', do => 'transport' },
			{ action => 'app', app => 'mail', do => 'read' },
		],
	};
	my @replied;
	local *Manager::app_action_pending_take = sub { return undef };
	local *Manager::app_action_pending_peek = sub { return 0 };
	local *subs::voice_card_show = sub { return 1 };
	local *subs::voice_last_reply_store = sub { return 1 };
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::say_it = sub { return 1 };
	local *subs::rightNow = sub { return 1766000000000 };
	local *subs::controller_builder = sub { return controller() };
	local *subs::voice_controls_for = sub { return { level => 'full', types => {} } };
	local *subs::voice_conversation_for = sub { return 'program-test-conversation' };
	local *subs::voice_funnel_enabled = sub { return 0 };
	local *subs::voice_funnel_fast = sub { return undef };
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	local *subs::voice_speaker_prompt = sub { return '' };
	local *subs::voice_conversation_prompt = sub { return '' };
	local *subs::voice_lessons_prompt = sub { return '' };
	local *subs::ai_role_models = sub { return ('test-model', '') };
	local *subs::ai_role_thinking_effective = sub { return 'off' };
	local *subs::setting_grabber = sub { return '' };
	local *subs::guide_resolve_action = sub { return $_[0] };
	local *subs::evaluation_model_call_role = sub {
		my (undef, $system, $user) = @_;
		like($system, qr/one program when the person asks for several/i,
			'the voice prompt tells the model to answer several things with one program');
		return (encode_json($program), undef);
	};
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'app'} // '') . ':' . ($step->{'do'} // '');
		return { ok => 1, speech => 'did ' . ($step->{'app'} // '') };
	};
	local $subs::log = bless {}, 'TestLog';

	my $out = &subs::voice_brain('play some music and remind me to call alex at five',
		{ chip_id => 'watch-test', ts => 1766000000000 });
	ok($out && $out->{'handled'}, 'the model program is handled by the voice');
	is($out->{'action'}, 'program', 'and is recorded as a program');
	is_deeply(\@order, [ 'music:transport', 'mail:read' ],
		'both steps ran in the model\'s order');
	like($out->{'said'} // '', qr/did music.*did mail/,
		'both step answers are joined into one reply');
	like($replied[0] // '', qr/did music.*did mail/,
		'and the person hears the joined answer');
}

# ---- a program with a write asks once for the whole list -------------------
{
	my (@staged, @order);
	local *subs::setting_grabber = sub { return 'on' };
	local *subs::guide_rule_confirmation_waived = sub { return 0 };
	local *subs::rightNow = sub { return 1766000000000 };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		my $kind = $do eq 'add' ? 'write' : 'read';
		return { app => $app, do => $do, kind => $kind, desc => "$do $app" };
	};
	local *Manager::app_action_pending_store = sub {
		my ($opts, $payload) = @_;
		push @staged, { %{ $payload || {} } };
		return 'program-test-key';
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'do'} // '');
		return { ok => 1, speech => 'did ' . ($step->{'do'} // '') };
	};
	my $steps = [
		{ action => 'app', app => 'music', do => 'transport' },
		{ action => 'app', app => 'notes', do => 'add' },
	];
	my $ask = Manager::_guide_program_execute(controller(),
		{ action => 'program', steps => $steps }, { voice => 1 });
	is($ask->{'ok'}, 0, 'a write program is not run before confirmation');
	is($ask->{'confirm'}, 1, 'it asks for one confirmation');
	is($ask->{'staged'}, 'program-test-key', 'the whole list is staged under one key');
	like($ask->{'speech'} // '', qr/Confirm that and I will run them in order/,
		'the question covers the whole list');
	is(scalar @staged, 1, 'exactly one pending row is stored');
	is($staged[0]{'kind'}, 'program', 'the row is a program');
	is(scalar @{ $staged[0]{'steps'} || [] }, 2, 'the row carries the whole list');
	is_deeply(\@order, [], 'no step ran before the yes');

	# The one confirmation is for the list; resume runs every step in order.
	my $ran = Manager::_guide_program_execute(controller(),
		{ action => 'program', steps => $steps }, { voice => 1, resume => 1 });
	is($ran->{'ok'}, 1, 'the resumed program runs');
	is($ran->{'steps'}, 2, 'both steps ran');
	is_deeply(\@order, [ 'transport', 'add' ], 'in the person\'s order');
	like($ran->{'speech'} // '', qr/did transport.*did add/, 'and both are reported');
}

# ---- a program of only reads runs immediately ------------------------------
{
	my (@staged, @order);
	local *subs::setting_grabber = sub { return 'on' };
	local *Manager::app_action_pending_store = sub { push @staged, 1; return 'x' };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'do'} // '');
		return { ok => 1, speech => 'read ' . ($step->{'do'} // '') };
	};
	my $r = Manager::_guide_program_execute(controller(), {
		action => 'program',
		steps => [
			{ action => 'app', app => 'mail', do => 'read' },
			{ action => 'app', app => 'clock', do => 'read' },
		],
	}, { voice => 1 });
	is($r->{'ok'}, 1, 'a read-only program runs without confirmation');
	is($r->{'confirm'}, undef, 'it never asks');
	is(scalar @staged, 0, 'and nothing is staged');
	is_deeply(\@order, [ 'read', 'read' ], 'both reads ran in order');
}

# ---- a failing step stops the rest and is named ----------------------------
{
	my @order;
	local *subs::setting_grabber = sub { return 'on' };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'do'} // '');
		return { ok => 0, error => 'the shelf is empty' } if ($step->{'do'} // '') eq 'middle';
		return { ok => 1, speech => 'did ' . ($step->{'do'} // '') };
	};
	my $r = Manager::_guide_program_execute(controller(), {
		action => 'program',
		steps => [
			{ action => 'app', app => 'mail', do => 'first' },
			{ action => 'app', app => 'mail', do => 'middle' },
			{ action => 'app', app => 'mail', do => 'last' },
		],
	}, {});
	is($r->{'ok'}, 0, 'the program fails at the bad step');
	is($r->{'failed_step'}, 2, 'and names step 2');
	like($r->{'error'} // '', qr/^Step 2 did not run/, 'the error names the step');
	like($r->{'error'} // '', qr/the shelf is empty/, 'and carries the reason');
	is_deeply($r->{'steps_done'}, [ 'did first' ], 'the earlier step is reported done');
	is_deeply(\@order, [ 'first', 'middle' ], 'the later step never ran');
}

done_testing();

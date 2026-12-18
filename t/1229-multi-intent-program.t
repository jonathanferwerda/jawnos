# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/help.pl
# covers:    The Guide's multi-intent `program` action. A plan of independent
#           steps runs in the person's order; a program with a write is staged
#           exactly once for the whole list and runs every step on resume; a
#           program of only reads runs immediately. A failed write stops the rest
#           and names the step (failed_step / steps_done / results); a failed
#           read does not stop the steps after it unless it carries a `bind`, and
#           the partial result names every failure (partial / failed); a program
#           whose every step failed returns ok 0 with the first error. The model
#           bridge is exercised through voice_brain with a stubbed model reply,
#           so no Ollama or network is needed. The per-step executors are stubbed
#           and their call order is recorded.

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
		like($system, qr/Use plan when one sentence asks for several things/i,
			'the voice prompt tells the model to answer several things with one plan');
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
	is($r->{'partial'}, undef, 'an all-success run is not partial');
	is($r->{'failed'}, undef, 'and names no failure');
	is_deeply(\@order, [ 'read', 'read' ], 'both reads ran in order');
}

# ---- a failed write stops the rest and is named ----------------------------
{
	my @order;
	local *subs::setting_grabber = sub { return 'on' };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		my $kind = $do eq 'add' ? 'write' : 'read';
		return { app => $app, do => $do, kind => $kind, desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'do'} // '');
		return { ok => 0, error => 'the shelf is full' } if ($step->{'do'} // '') eq 'add';
		return { ok => 1, speech => 'did ' . ($step->{'do'} // '') };
	};
	my $r = Manager::_guide_program_execute(controller(), {
		action => 'program',
		steps => [
			{ action => 'app', app => 'mail', do => 'read' },
			{ action => 'app', app => 'notes', do => 'add' },
			{ action => 'app', app => 'mail', do => 'read' },
		],
	}, {});
	is($r->{'ok'}, 0, 'a failed write fails the program');
	is($r->{'partial'}, undef, 'and is not reported as a partial success');
	is($r->{'failed_step'}, 2, 'it names the write step');
	like($r->{'error'} // '', qr/^Step 2 did not run/, 'the error names the step');
	like($r->{'error'} // '', qr/the shelf is full/, 'and carries the reason');
	is_deeply($r->{'steps_done'}, [ 'did read' ], 'the earlier step is reported done');
	is_deeply(\@order, [ 'read', 'add' ], 'the later step never ran');
}

# ---- a failed unbound read continues and the speech names it ---------------
{
	my @order;
	local *subs::setting_grabber = sub { return 'on' };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'app'} // '');
		return { ok => 0, error => 'the clock is unplugged' } if ($step->{'app'} // '') eq 'clock';
		return { ok => 1, speech => 'read ' . ($step->{'app'} // '') };
	};
	my $r = Manager::_guide_program_execute(controller(), {
		action => 'program',
		steps => [
			{ action => 'app', app => 'mail', do => 'read' },
			{ action => 'app', app => 'clock', do => 'read' },
			{ action => 'app', app => 'power', do => 'read' },
		],
	}, {});
	is($r->{'ok'}, 1, 'a failed read does not fail the program');
	is($r->{'partial'}, 1, 'the run is marked partial');
	is_deeply($r->{'failed'}, [ { step => 2, error => 'the clock is unplugged' } ],
		'the failure names the step and the reason');
	is($r->{'failed_step'}, undef, 'a partial run has no single failed_step');
	is_deeply($r->{'steps_done'}, [ 'read mail', 'read power' ], 'the successes are reported');
	is_deeply(\@order, [ 'mail', 'clock', 'power' ], 'the steps after the failure still ran');
	like($r->{'speech'} // '', qr/I could not read clock: the clock is unplugged\./,
		'the speech names the failed step in the confirmation card\'s words');
	like($r->{'speech'} // '', qr/read mail.*read power/, 'the successes come first');
	unlike($r->{'speech'} // '', qr/\bDone\b/, 'and the speech never claims the whole list was done');
}

# ---- a failed read carrying a bind stops the steps after it ----------------
{
	my @order;
	local *subs::setting_grabber = sub { return 'on' };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'app'} // '');
		return { ok => 0, error => 'no such mailbox' } if ($step->{'app'} // '') eq 'mail';
		return { ok => 1, speech => 'read ' . ($step->{'app'} // '') };
	};
	my $r = Manager::_guide_program_execute(controller(), {
		action => 'program',
		steps => [
			{ action => 'app', app => 'mail', do => 'read', bind => 'inbox' },
			{ action => 'app', app => 'clock', do => 'read' },
		],
	}, {});
	is($r->{'ok'}, 0, 'a failed bound read fails the program');
	is($r->{'failed_step'}, 1, 'and names the bound step');
	like($r->{'error'} // '', qr/no such mailbox/, 'carrying its reason');
	is_deeply(\@order, ['mail'], 'the step that would consume the value never ran');
}

# ---- every step failed: ok 0 with the first error --------------------------
{
	my @order;
	local *subs::setting_grabber = sub { return 'on' };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $step) = @_;
		push @order, ($step->{'app'} // '');
		return { ok => 0, error => ($step->{'app'} // '') . ' is unavailable' };
	};
	my $r = Manager::_guide_program_execute(controller(), {
		action => 'program',
		steps => [
			{ action => 'app', app => 'mail', do => 'read' },
			{ action => 'app', app => 'clock', do => 'read' },
		],
	}, {});
	is($r->{'ok'}, 0, 'a program where nothing succeeded is not ok');
	is($r->{'partial'}, undef, 'and is not called partial');
	is($r->{'error'}, 'mail is unavailable', 'the first error is the answer');
	is($r->{'failed_step'}, 1, 'the first failed step is named');
	is_deeply($r->{'steps_done'}, [], 'nothing is reported done');
	is_deeply(\@order, [ 'mail', 'clock' ], 'the later read still ran before the list was judged');
}

done_testing();

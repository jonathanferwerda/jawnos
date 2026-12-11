# tests-for: lib/JawnOS/Controller/manager_help.pm perl/help.pl perl/help/topics_functions.pl perl/gb/app_actions.jawncode
# covers:    A ledger write asked in words ("I sold a tablet for $275",
#           "make a transaction ... income") is read as an intent and keeps the
#           Accounting actions in the prompt even when another app (Music) is
#           the window in front. The transaction topic names the budget app, the
#           record_spend action carries income/expense/transfer, and a read
#           ("how much did I spend") is not a write.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# ---------------------------------------------------------------- the intent
{
	ok(help::ledger_write_intent(q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it}),
		'a sale with an amount is a ledger write');
	ok(help::ledger_write_intent(q{make a transaction for tablet for $275, income, facebook marketplace vendor, no tax, paid}),
		'a transaction with income and an amount is a ledger write');
	ok(help::ledger_write_intent(q{record a $12 expense at the hardware store}),
		'an expense with an amount is a ledger write');
	ok(help::ledger_write_intent(q{make a transaction for the tablet}),
		'a named transaction is a write even without an amount');
	ok(!help::ledger_write_intent(q{how much did I spend this week}),
		'a read question is not a write');
	ok(!help::ledger_write_intent(q{what bills are due}),
		'a bills-due read is not a write');
	ok(!help::ledger_write_intent(q{play music}),
		'an unrelated command is not a write');
}

# ---------------------------------------------------------------- the action
{
	my $t = help::get('transactions');
	is($t->{'app'}, 'budget', 'the transaction topic names the Accounting app');

	my $scope = subs::voice_funnel_scope(q{make a transaction for tablet for $275, income, facebook marketplace vendor, no tax, paid});
	is($scope->{'app'}, 'budget', 'the same words scope to Accounting');

	my $lines = help::app_action_lines('budget');
	like($lines, qr/"record_spend"/, 'Accounting offers the transaction write');
	like($lines, qr/income/, 'and names income');
	like($lines, qr/movement/, 'with the direction parameter');
	like($lines, qr/has_tax/, 'and the tax switch');
	like($lines, qr/record_vendor/, 'and the remember-vendor switch');
}

# ---------------------------------------------------------------- the prompt
# The window in front is Music; the question is a ledger write. The action must
# follow the question's intent, not the window's app.
{
	package LedgerTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

our $CAPTURED = '';

sub act_prompt {
	my ($question, $context) = @_;
	$CAPTURED = '';
	my $c = LedgerTestController->new(param => {
		model => 'test-model',
		topic => '',
		context => encode_json($context || {}),
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local *subs::rightNow = sub { 1800000000000 };
		local *subs::device_setter = sub { 'ledger-test' };
		local *subs::setting_grabber = sub { undef };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *help::prompt_tool_set = sub { undef };
		local *help::live_verb_names = sub { { say => 1, app => 1 } };
		local *help::binding_verb_names = sub { [] };
		local *help::data_plan_question = sub { undef };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *subs::appointment_names = sub { {} };
		local *subs::unformat_name = sub { lc $_[0] };
		local *subs::guide_name_normalize = sub { lc $_[0] };
		local *subs::guide_aka_read = sub { {} };
		local *subs::guide_aliases_read = sub { {} };
		local *subs::data_catalog_table = sub { undef };
		local *subs::data_catalog_search = sub { [] };
		local *subs::data_query_run = sub { { ok => 1, rows => [], row_count => 0, columns => [] } };
		local *subs::usual_times_for = sub { () };
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($model, $fallback, $messages) = @_;
			$CAPTURED = $messages->[0]{'content'} // '';
			return ([], undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $kind) = @_;
			return $kind eq 'text' ? '{"action":"say","text":"ok"}' : '';
		};
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$cb->($cc, $job->());
		};
		Manager::action_34818($c);
	}
	return $c->{'rendered'};
}

{
	my $out = act_prompt(q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it},
		{ app => 'music', title => 'Music' });
	ok($out, 'the turn answers');
	like($CAPTURED, qr/APP ACTIONS for budget/, 'Accounting actions are in the prompt while Music is in front');
	like($CAPTURED, qr/"record_spend"/, 'and the ledger transaction write is offered');
	like($CAPTURED, qr/income/, 'with the income direction');
	like($CAPTURED, qr/APP ACTIONS for music/, 'the front window actions are still there');
}

done_testing();

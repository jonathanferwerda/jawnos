# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm
# covers:    the deterministic multi-entry ledger narrative planner: the
#            cash-to-e-transfer wash, account-to-account transfer, service
#            charge and Koho Pay Later fee become one program of record_spend
#            steps; single writes and reads stay with their existing paths; and
#            the Controller turns the intent into one server-run program.

use strict;
use warnings;
use utf8;
use Test::More;
use Mojo::JSON qw(encode_json);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use JawnOSTest;

require './perl/help.pl';
require 'JawnOS/Domain/Loader.pm';
require 'JawnOS/Domain/BatchPlan.pm';

my $prompt = q{I gave mom 200 in cash, so she would e-transfer me 200 to my libro chequing account. She did. And then I sent $215 from libro chequing to koho, which also cost me a $1.50 e-transfer fee from libro. I was then out of overdraft, which I had gotten into a few days ago with Koho's pay later and a fee of $15 for not having the money in the account.};
my @accounts = qw(cash libro_chequing koho);

my $plan = help::ledger_batch_intent_plan($prompt, { accounts => \@accounts });
ok(ref $plan eq 'HASH', 'the multi-entry narrative becomes a plan');
is($plan->{'action'}, 'program', 'the plan is one program');
my $steps = $plan->{'steps'};
is(ref $steps, 'ARRAY', 'the program carries steps');
is(scalar @{$steps}, 4, 'all four money events are planned');
my @kinds = map { ($_->{'action'} // '') . ':' . ($_->{'app'} // '') . '/' . ($_->{'do'} // '') } @{$steps};
is_deeply(\@kinds,
	[ ('app:budget/record_spend') x 4 ], 'every step is a budget record_spend action');

my ($cash, $move, $fee, $plfee) = @{$steps};
is($cash->{'params'}->{'movement'}, 'transfer', 'cash to mom repaid by e-transfer is a transfer');
is($cash->{'params'}->{'account'}, 'cash', 'from cash');
is($cash->{'params'}->{'to_account'}, 'libro_chequing', 'to libro chequing');
is($cash->{'params'}->{'total'}, '200.00', 'for $200');
is($cash->{'params'}->{'app'}, 'e-transfer', 'filed under e-transfer');
like($cash->{'params'}->{'notes'} // '', qr/mom/i, 'the note names mom');

is($move->{'params'}->{'movement'}, 'transfer', 'libro to koho is a transfer');
is($move->{'params'}->{'account'}, 'libro_chequing', 'from libro chequing');
is($move->{'params'}->{'to_account'}, 'koho', 'to koho');
is($move->{'params'}->{'total'}, '215.00', 'for $215');

is($fee->{'params'}->{'movement'}, 'expense', 'the e-transfer fee is an expense');
is($fee->{'params'}->{'account'}, 'libro_chequing', 'from libro chequing');
is($fee->{'params'}->{'total'}, '-1.50', 'for $1.50');
is($fee->{'params'}->{'vendor'}, 'libro', 'vendor libro');
is($fee->{'params'}->{'app'}, 'e-transfer', 'filed under e-transfer');

is($plfee->{'params'}->{'movement'}, 'expense', 'the Pay Later fee is an expense');
is($plfee->{'params'}->{'account'}, 'koho', 'on koho');
is($plfee->{'params'}->{'total'}, '-15.00', 'for $15');
is($plfee->{'params'}->{'app'}, 'pay_later', 'filed under pay_later');
is($plfee->{'params'}->{'item'}, 'pay_later_fee', 'as the Pay Later fee');

my $prepared = subs::batch_plan_prepare_steps($steps);
is($prepared->{'ok'}, 1, 'the planned program passes the batch plan engine');
is(join('; ', map { $_->{'label'} } @{ $prepared->{'entries'} || [] }),
	'transfer $200.00 from cash to libro_chequing; transfer $215.00 from libro_chequing to koho; expense $1.50 from libro_chequing (e-transfer); expense $15.00 from koho (pay_later)',
	'the preview names every entry in order');

ok(!defined help::ledger_batch_intent_plan('record a $12 expense at the hardware store', { accounts => [ 'cash', 'koho' ] }),
	'a single expense stays with the single-entry path');
ok(!defined help::ledger_batch_intent_plan('how much did I spend today', { accounts => [ 'cash', 'koho' ] }),
	'a read is not a batch plan');
ok(!defined help::ledger_batch_intent_plan('transfer $50 from cash to koho', { accounts => [ 'cash', 'koho' ] }),
	'a single transfer is not a multi-entry batch');

# --- the Controller turns the intent into one server-run program -------------
{
	package LedgerBatchController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}{ $_[1] } }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
	package main;

	my ($called, $program, $opts);
	my $c = LedgerBatchController->new(param => {
		model => 'test-model',
		topic => '',
		context => encode_json({}),
		transcript => encode_json([ { role => 'user', content => $prompt } ]),
	});
	subs::preload('guide_turn_open');
	local *subs::rightNow = sub { 1800000000000 };
	local *subs::device_setter = sub { 'batch-test' };
	local *subs::setting_grabber = sub { 'off' };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *help::live_verb_names = sub { { say => 1, app => 1, program => 1 } };
	local *help::binding_verb_names = sub { [] };
	local *help::ledger_accounts = sub { \@accounts };
	local *help::data_plan_question = sub { undef };
	local *subs::accessibility_screen_context = sub { { ok => 0, error => 'unused' } };
	local *subs::guide_turn_open = sub {
		my ($turn) = @_;
		push @{ $c->{'turns'} ||= [] }, $turn;
		return 'turn-batch-1';
	};
	local *Manager::guide_verb_execute = sub {
		my ($ctl, $action, $o) = @_;
		$called = 1;
		$program = $action;
		$opts = $o;
		return { ok => 1, speech => 'Recorded the batch.', steps => scalar @{ $action->{'steps'} || [] } };
	};
	require(root() . '/lib/JawnOS/Controller/manager_help.pm');
	Manager::action_34818($c);
	ok($called, 'the deterministic program runs server-side');
	is($program->{'action'}, 'program', 'through the program verb');
	is(scalar @{ $program->{'steps'} || [] }, 4, 'with all four steps');
	is($opts->{'hold'}, 1, 'held for the one confirmation when confirmation is required');
	is($c->{'rendered'}{'action'}{'action'}, 'say', 'the reply is the program speech');
	is($c->{'rendered'}{'action'}{'text'}, 'Recorded the batch.', 'showing what ran');
	is($c->{'rendered'}{'final'}, 1, 'and the turn is final');
	my $turn = $c->{'turns'}[0] || {};
	is($turn->{'action'}, 'program', 'the turn ledger names the program');
	is($turn->{'path'}, 'intent', 'and the deterministic intent path');
	is($turn->{'action_args'}{'steps'}, 4, 'with the step count');
}

done_testing();

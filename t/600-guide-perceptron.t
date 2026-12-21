# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part18.pm perl/gb/03_engines_and_tools.pl perl/help.pl
# covers:    The Guide's label-free money rule and pure-Perl perceptron. The rule
#           answers a clear available/cash or balance question with no ledger and
#           no labels, names one account after "balance of", and refuses a
#           write-intent or a different money figure. The act controller runs it
#           before the learned fast path, so the 0-label money questions answer in
#           one say turn. The perceptron (hashed features, 4096 buckets, 8 epochs,
#           deterministic LCG) predicts the action for the prompt hint once eight
#           successful acting turns span two actions; below that the weighted
#           memory is the fallback. The money balance mode carries a named account
#           as a one-item accounts list and reads every account without one.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

require './perl/help.pl';
require './perl/gb/03_engines_and_tools.pl';

subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_action_hint guide_turn_action_rule
	_guide_learn_train_perceptron _guide_learn_predict_perceptron _guide_fast_params
	update_database
);
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-perceptron-test' });
subs::update_database({});

# The money rule validates a named account against the ledger; seed the two
# accounts these cases name so the read reaches them.
subs::db_query('delete from ledger_accounts');
subs::db_insert('ledger_accounts', {
	uuid => 'fixture-cash', code => '9000', name => 'Cash', app => 'cash', type => 'asset',
});
subs::db_insert('ledger_accounts', {
	uuid => 'fixture-koho', code => '9001', name => 'Koho', app => 'koho', type => 'asset',
});
subs::db_insert('ledger_accounts', {
	uuid => 'fixture-libro', code => '9002', name => 'Libro Chequing',
	app => 'libro_chequing', type => 'asset',
});

sub reset_turns { subs::db_query('delete from guide_turn') }
sub add_turn {
	my (%over) = @_;
	return subs::guide_turn_open({
		surface => 'act', path => 'model', timestamp => 1800000000000,
		%over,
	});
}
sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}

# ------------------------------------------------------------ the clear-intent rule
reset_turns();
my @clear = (
	[ 'how much cash do i have?',                { mode => 'balance', account => 'cash' } ],
	[ 'what is my cash balance?',                { mode => 'balance', account => 'cash' } ],
	[ 'how much money is in the koho account?',  { mode => 'balance', account => 'koho' } ],
	[ 'how much is in koho',                     { mode => 'balance', account => 'koho' } ],
	[ "what's in the koho account",              { mode => 'balance', account => 'koho' } ],
	[ 'koho account balance',                    { mode => 'balance', account => 'koho' } ],
	[ "what's the balance of libro chequing?",   { mode => 'balance', account => 'libro chequing' } ],
	[ 'libro chequing balance',                  { mode => 'balance', account => 'libro chequing' } ],
	[ 'the balance of my libro chequing',        { mode => 'balance', account => 'libro chequing' } ],
	[ 'how much money do i have in my accounts?', { mode => 'balance' } ],
	[ 'how much money is in cash and libro chequing?', { mode => 'balance', accounts => [ 'cash', 'libro chequing' ] } ],
	[ 'how much money do i have available?',     { mode => 'available' } ],
	[ 'available cash',                          { mode => 'available' } ],
	[ 'how much money do i have?',               { mode => 'balance' } ],
	[ "what's the available balance of koho?",   { mode => 'available', account => 'koho' } ],
	[ "what's my deepseek balance?",             { mode => 'provider', account => 'deepseek' } ],
	[ "what's my ollama balance?",               { mode => 'provider', account => 'ollama' } ],
	[ "that's the balance, what's the available balance?", { mode => 'available' } ],
	[ "what's my balance?",                      { mode => 'balance' } ],
);
for my $case (@clear) {
	my ($q, $want) = @$case;
	is_deeply(subs::guide_turn_action_rule({ question => $q }),
		{ action => 'money', params => $want }, "$q is a clear money read");
}

for my $q (
	'what did i spend on groceries',
	'what did i pay last month',
	'when is my payment due',
	'what bills do i owe',
	'what is my net worth',
	'how long is my runway',
	'what was my biggest expense',
	'what is my crypto worth',
	'show my holdings',
	'add cash',
	'pay my bills',
) {
	is(subs::guide_turn_action_rule({ question => $q }), undef,
		"$q never takes the clear-intent rule");
}

# The learned fast path agrees on the money default and stays conservative.
is_deeply(subs::_guide_fast_params('money', 'how much cash do i have?'),
	{ mode => 'balance', account => 'cash' }, 'the fast path maps cash to the cash account');
is_deeply(subs::_guide_fast_params('money', 'available cash'),
	{ mode => 'available' }, 'available wins over cash in the fast path');
is_deeply(subs::_guide_fast_params('money', 'how much money is in the koho account'),
	{ mode => 'balance', account => 'koho' }, 'the fast path carries a named account');
is_deeply(subs::_guide_fast_params('money', "what's my balance"),
	{ mode => 'balance' }, 'a plain balance is every account');
is_deeply(subs::_guide_fast_params('money', "what's the available balance of koho?"),
	{ mode => 'available', account => 'koho' }, 'available keeps the named account too');
is_deeply(subs::_guide_fast_params('money', "what's my deepseek balance?"),
	{ mode => 'provider', account => 'deepseek' }, 'a provider name selects the provider balance');
is_deeply(subs::_guide_fast_params('money', "what's my ollama balance?"),
	{ mode => 'provider', account => 'ollama' }, 'another provider name works too');
is(subs::_guide_fast_params('money', 'what did i spend'), undef,
	'a wrong figure never takes the learned default');
is_deeply(subs::_guide_fast_params('money', 'how much money do i have'),
	{ mode => 'balance' }, 'the bare money question sums every account through the default too');

# ------------------------------------------------------------ the perceptron, directly
my @rows;
push @rows, { question => 'available cash balance', action => 'money' } for 1 .. 5;
push @rows, { question => 'calendar today agenda', action => 'agenda' } for 1 .. 5;
my $model = subs::_guide_learn_train_perceptron(\@rows, dim => 4096, epochs => 8);
is(scalar @{ $model->{'classes'} }, 2, 'the perceptron learns both classes');
is(subs::_guide_learn_predict_perceptron($model, { question => 'available cash' }),
	'money', 'a separable cash question predicts money');
is(subs::_guide_learn_predict_perceptron($model, { question => 'calendar today' }),
	'agenda', 'a separable calendar question predicts agenda');

# ------------------------------------------------------------ the hint uses it
reset_turns();
for my $i (1 .. 5) {
	add_turn(question => 'available cash balance', answer => 'PRIVATE 999',
		action => 'money', action_args => { token => 'sekret' }, verdict => 1);
	add_turn(question => 'calendar today agenda', answer => 'PRIVATE 999',
		action => 'agenda', action_args => { token => 'sekret' }, verdict => 1);
}
like(subs::guide_turn_action_hint({ question => 'how much cash do i have' }),
	qr/action "money"/, 'with enough labels the perceptron names money');
like(subs::guide_turn_action_hint({ question => 'what is on my calendar today' }),
	qr/action "agenda"/, 'and names agenda for the other class');
unlike(subs::guide_turn_action_hint({ question => 'how much cash do i have' }),
	qr/PRIVATE|sekret/, 'the hint carries no earlier answer or action_args');

# Below eight labelled turns, the weighted memory is the fallback and abstains
# on a question that shares no words (a perceptron would still return a class).
reset_turns();
add_turn(question => 'available cash balance', action => 'money', verdict => 1) for 1 .. 4;
add_turn(question => 'calendar today agenda', action => 'agenda', verdict => 1) for 1 .. 3;
is(subs::guide_turn_action_hint({ question => 'weather forecast' }), '',
	'fewer than eight turns falls back and the weighted memory abstains');

# ------------------------------------------------------------ the money executor
require 'JawnOS/Manager/Part29.pm';

{
	package GuidePerceptronMoneyController;
	sub new { bless {}, shift }
}

my @calls;
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { %{ $action || {} } };
	return { ok => 1, speech => 'SPEECH' };
};

for my $pair ( [ 'cash', 'cash' ], [ 'koho', 'koho' ], [ 'libro chequing', 'libro_chequing' ] ) {
	my ($spoken, $key) = @$pair;
	my $before = subs::rightNow();
	Manager::guide_verb_execute(GuidePerceptronMoneyController->new,
		{ action => 'money', mode => 'balance', account => $spoken });
	my $after = subs::rightNow();
	is($calls[-1]{'app'}, 'budget', "$spoken reads the budget app");
	is($calls[-1]{'do'}, 'account_balance', "$spoken goes through account_balance");
	is($calls[-1]{'params'}{'display'}, 'account_activity', "$spoken keeps the activity display");
	is_deeply(decode_json($calls[-1]{'params'}{'accounts'}), [ $key ],
		"$spoken normalizes to the app key $key");
	ok(defined $calls[-1]{'params'}{'timestamp'}, "$spoken carries a timestamp");
	cmp_ok($calls[-1]{'params'}{'timestamp'}, '>=', $before, "$spoken reads from now, not a stale scope");
	cmp_ok($calls[-1]{'params'}{'timestamp'}, '<=', $after, "$spoken reads at the request instant");
}

Manager::guide_verb_execute(GuidePerceptronMoneyController->new,
	{ action => 'money', mode => 'balance' });
is($calls[-1]{'params'}{'display'}, 'account_activity', 'a plain balance keeps the activity display');
is_deeply(decode_json($calls[-1]{'params'}{'accounts'}), [ 'all' ],
	'no account reads every account');
ok(defined $calls[-1]{'params'}{'timestamp'}, 'a plain balance also reads at now');

my $nw_before = subs::rightNow();
Manager::guide_verb_execute(GuidePerceptronMoneyController->new,
	{ action => 'money', mode => 'net_worth' });
my $nw_after = subs::rightNow();
is($calls[-1]{'app'}, 'budget', 'net worth reads the budget app');
is($calls[-1]{'do'}, 'balance_sheet', 'net worth goes through balance_sheet');
is($calls[-1]{'params'}{'display'}, 'balance_sheet', 'net worth keeps the balance sheet display');
is_deeply(decode_json($calls[-1]{'params'}{'accounts'}), [ 'all' ],
	'net worth reads every account');
ok(defined $calls[-1]{'params'}{'timestamp'}, 'net worth carries a timestamp');
cmp_ok($calls[-1]{'params'}{'timestamp'}, '>=', $nw_before, 'net worth equity is read at now');
cmp_ok($calls[-1]{'params'}{'timestamp'}, '<=', $nw_after, 'net worth reads at the request instant');

my ($tool) = grep { ($_->{'name'} // '') eq 'money' } @gb::guide_tools;
ok($tool && exists $tool->{'args'}{'account'}, 'the money tool declares the account arg');
my ($cap) = grep { ($_->{'app'} // '') eq 'budget' && ($_->{'do'} // '') eq 'account_balance' } @gb::app_actions;
ok($cap && exists $cap->{'params'}{'accounts'},
	'budget/account_balance accepts the accounts list');
like($cap->{'speech'}->({ reports => { activity => [ { app => 'cash', closing => 102.37 } ] } }, {}),
	qr/Cash/, 'the real cash balance speech names the Cash account');
like($cap->{'speech'}->({ reports => { activity => [ { app => 'koho', closing => 50 } ] } }, {}),
	qr/Koho/, 'the real koho balance speech names Koho');

# The balance is the latest inventory anchor plus every later movement. A stale
# budget window that ends before the anchor is what reported 0.00; asking at
# rightNow() makes the window reach the anchor. This fixture pins both.
require 'JawnOS/Manager/Part18.pm';
{
	subs::db_query('delete from warehouse');
	subs::db_query("delete from appointments where account = 'fixture cash'");
	my $anchor = 1790000000000;
	subs::db_insert('appointments', {
		app => 'fixture cash', account => 'fixture cash', type => 'transaction',
		movement => 'inventory', amount => '100.00', timestamp => "$anchor",
		uuid => 'fixture-cash-anchor',
	});
	subs::db_insert('warehouse', {
		kind => 'money', type => 'transaction', movement => 'transaction',
		account => 'fixture cash', total => '5.63', timestamp => ($anchor + 86400000),
		item => 'fixture', uuid => 'fixture-cash-move',
	});
	is(sprintf('%.2f', Manager::bank_ledger_balance('fixture cash', $anchor + 2 * 86400000)),
		'105.63', 'the balance is the anchor plus the later movement');
	is(sprintf('%.2f', Manager::bank_ledger_balance('fixture cash', $anchor - 1000)),
		'0.00', 'a stale window ending before the anchor reads 0.00');
}

# ------------------------------------------------------------ the act controller
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

{
	package GuidePerceptronActController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub act_controller {
	my ($question) = @_;
	return GuidePerceptronActController->new(param => {
		model => '',
		topic => '',
		context => '{}',
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
}

# Zero labelled turns: the rule answers every clear money phrase without a model.
my @acts = (
	[ 'how much cash do i have?',                { mode => 'balance', account => 'cash' } ],
	[ 'what is my cash balance?',                { mode => 'balance', account => 'cash' } ],
	[ 'how much money is in the koho account?',  { mode => 'balance', account => 'koho' } ],
	[ 'how much is in koho',                     { mode => 'balance', account => 'koho' } ],
	[ "what's in the koho account",              { mode => 'balance', account => 'koho' } ],
	[ 'koho account balance',                    { mode => 'balance', account => 'koho' } ],
	[ "what's the balance of libro chequing?",   { mode => 'balance', account => 'libro chequing' } ],
	[ 'libro chequing balance',                  { mode => 'balance', account => 'libro chequing' } ],
	[ 'how much money do i have available?',     { mode => 'available' } ],
	[ 'available cash',                          { mode => 'available' } ],
	[ 'how much money do i have?',               { mode => 'balance' } ],
	[ "what's the available balance of koho?",   { mode => 'available', account => 'koho' } ],
	[ "what's my deepseek balance?",             { mode => 'provider', account => 'deepseek' } ],
	[ "what's my ollama balance?",               { mode => 'provider', account => 'ollama' } ],
	[ "that's the balance, what's the available balance?", { mode => 'available' } ],
	[ "what's my balance?",                      { mode => 'balance' } ],
);
for my $case (@acts) {
	my ($q, $want) = @$case;
	reset_turns();
	my (@seen, $got);
	{
		local *Manager::guide_verb_execute = sub {
			my ($ctl, $action) = @_;
			push @seen, { %{ $action || {} } };
			if (($action->{'mode'} // '') eq 'balance') {
				my $app = (defined $action->{'account'} && length $action->{'account'})
					? &subs::unformat_name($action->{'account'}) : 'all';
				return $cap->{'speech'}->({ reports => { activity => [ { app => $app, closing => 102.37 } ] } }, {});
			}
			my $named = (defined $action->{'account'} && length $action->{'account'})
				? &subs::format_name(&subs::unformat_name($action->{'account'})) : '';
			return length $named
				? "You have 102.37 available in $named."
				: 'You have 102.37 available.';
		};
		my $c = act_controller($q);
		Manager::action_34818($c);
		$got = $c->{'rendered'};
	}
	is($got->{'action'}{'action'}, 'say', "$q answers in one say turn with no model");
	is($got->{'learned'}, 1, "$q is marked learned");
	is($seen[0]{'mode'}, $want->{'mode'}, "$q uses mode $want->{'mode'}");
	is($seen[0]{'account'}, $want->{'account'}, "$q names the right account");
	my $row = turn_by_uuid($got->{'turn'});
	is($row->{'path'}, 'fast', "$q writes path fast");
	is($row->{'action_ok'}, '1', "$q is recorded ok");
	my $args = decode_json($row->{'action_args'});
	is($args->{'mode'}, $want->{'mode'}, "$q stores its mode");
	is($args->{'account'}, $want->{'account'}, "$q stores its account");
	if ($want->{'account'}) {
		my $label = &subs::format_name(&subs::unformat_name($want->{'account'}));
		like($got->{'action'}{'text'}, qr/\Q$label\E/, "$q names $label in its speech");
	}
}

done_testing();

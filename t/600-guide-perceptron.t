# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/help.pl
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
	_guide_learn_train_perceptron _guide_learn_predict_perceptron
	update_database
);
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-perceptron-test' });
subs::update_database({});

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
is_deeply(subs::guide_turn_action_rule({ question => 'how much cash do i have' }),
	{ action => 'money', params => { mode => 'available' } },
	'a cash question is an available read with no ledger');
is_deeply(subs::guide_turn_action_rule({ question => "what's my balance" }),
	{ action => 'money', params => { mode => 'balance' } },
	'a balance question reads the closing balances');
is_deeply(subs::guide_turn_action_rule({ question => "what's the balance of libro chequing" }),
	{ action => 'money', params => { mode => 'balance', account => 'libro chequing' } },
	'a named account rides with the balance read');
is_deeply(subs::guide_turn_action_rule({ question => 'the balance of my libro chequing' }),
	{ action => 'money', params => { mode => 'balance', account => 'libro chequing' } },
	'possessive wording still names the account');

is(subs::guide_turn_action_rule({ question => 'what did i spend on groceries' }), undef,
	'a spend question is not a clear-intent read');
is(subs::guide_turn_action_rule({ question => 'what did i pay last month' }), undef,
	'a paid question is not a clear-intent read');
is(subs::guide_turn_action_rule({ question => 'what is my net worth' }), undef,
	'a net worth question is not a clear-intent read');
is(subs::guide_turn_action_rule({ question => 'add cash' }), undef,
	'a write-intent question never takes the rule');
is(subs::guide_turn_action_rule({ question => 'pay my bills' }), undef,
	'a write-intent money question never takes the rule');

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

Manager::guide_verb_execute(GuidePerceptronMoneyController->new,
	{ action => 'money', mode => 'balance', account => 'libro chequing' });
is($calls[-1]{'app'}, 'budget', 'a balance reads the budget app');
is($calls[-1]{'do'}, 'account_balance', 'through account_balance');
is_deeply(decode_json($calls[-1]{'params'}{'accounts'}), [ 'libro_chequing' ],
	'a named account becomes a one-item accounts list, normalized to the app key');

Manager::guide_verb_execute(GuidePerceptronMoneyController->new,
	{ action => 'money', mode => 'balance' });
is_deeply(decode_json($calls[-1]{'params'}{'accounts'}), [ 'all' ],
	'no account reads every account');

my ($tool) = grep { ($_->{'name'} // '') eq 'money' } @gb::guide_tools;
ok($tool && exists $tool->{'args'}{'account'}, 'the money tool declares the account arg');
my ($cap) = grep { ($_->{'app'} // '') eq 'budget' && ($_->{'do'} // '') eq 'account_balance' } @gb::app_actions;
ok($cap && exists $cap->{'params'}{'accounts'},
	'budget/account_balance accepts the accounts list');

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

# Zero labelled turns: the rule answers a cash question without a model.
reset_turns();
my (@exec, $c);
{
	local *Manager::guide_verb_execute = sub {
		my ($ctl, $action) = @_;
		push @exec, { %{ $action || {} } };
		return 'You have 42.00 on hand.';
	};
	$c = act_controller('how much cash do i have');
	Manager::action_34818($c);
}
my $r = $c->{'rendered'};
is($r->{'action'}{'action'}, 'say', 'a clear cash question answers in words with no model');
is($r->{'action'}{'text'}, 'You have 42.00 on hand.', 'the speech is the answer');
is($r->{'learned'}, 1, 'the rule turn is marked learned on the wire');
is($exec[0]{'action'}, 'money', 'the rule runs money server-side');
is($exec[0]{'mode'}, 'available', 'with the available mode');
my $row = turn_by_uuid($r->{'turn'});
is($row->{'path'}, 'fast', 'the rule writes a path fast turn');
is($row->{'action'}, 'money', 'the rule turn records money');
is($row->{'action_ok'}, '1', 'the read is recorded ok');
is(decode_json($row->{'action_args'})->{'mode'}, 'available', 'the mode rides as action_args');

# A named-account balance answers in one turn with zero labels.
reset_turns();
{
	local *Manager::guide_verb_execute = sub {
		my ($ctl, $action) = @_;
		push @exec, { %{ $action || {} } };
		return 'Libro chequing holds 10.00.';
	};
	$c = act_controller("what's the balance of libro chequing");
	Manager::action_34818($c);
}
$r = $c->{'rendered'};
is($r->{'action'}{'action'}, 'say', 'a named balance answers in words');
is($exec[-1]{'mode'}, 'balance', 'with the balance mode');
is($exec[-1]{'account'}, 'libro chequing', 'and the named account');
$row = turn_by_uuid($r->{'turn'});
is(decode_json($row->{'action_args'})->{'account'}, 'libro chequing',
	'the account rides as action_args');

done_testing();

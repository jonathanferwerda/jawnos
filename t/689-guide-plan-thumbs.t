# tests-for: lib/JawnOS/Domain/DataPlanRegistry.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/help.js
# covers:    A thumbs-down is correction evidence. When the deterministic
#            planner can read the question, data_plan_propose_from_turn files a
#            proposed plan rule whose pattern is the exact phrase and whose plan
#            is the house's own safe answer. A deterministic-path turn, an
#            already-matching rule, or a question the planner cannot read files
#            nothing. The Guide proposes; a person still approves and merges.
#            The feedback route returns the proposed name for the thumbs note.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;
require 'JawnOS/Controller/manager_help.pm';

subs::preload($_) for qw(
	data_plan_propose_from_turn data_plan_rule_match data_plan_rule_hash
	db_select agent_tool_create rightNow
);

our %TURN;
my $CREATE;
my $MATCH;
my $PLANNED;
my $MONEY;
my $RESULT = { ok => 1, uuid => 'tool-1' };
my $NOW = 1_800_000_000_000;

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }

package ThumbsController;
sub new { my ($class, $params) = @_; return bless { params => $params, rendered => undef }, $class }
sub param { return $_[0]->{'params'}{ $_[1] } }
sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return $self }

package main;

{
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		my $want = ($params || {})->{'uuid'} // '';
		my $rows = (length $want && $want eq ($TURN{'uuid'} // '')) ? [ { %TURN } ] : [];
		return FakeRows->new($rows);
	};
	local *subs::agent_tool_create = sub {
		my ($req) = @_;
		$CREATE = { %{ $req || {} } };
		return $RESULT;
	};
	local *subs::data_plan_rule_match = sub { return $MATCH };
	local *subs::rightNow = sub { return $NOW };
	local *help::data_plan_question = sub { return $PLANNED };
	local *help::money_spend_plan = sub { return $MONEY };

	sub reset_case {
		$CREATE = undef;
		$MATCH = undef;
		$PLANNED = undef;
		$MONEY = undef;
		$RESULT = { ok => 1, uuid => 'tool-1' };
	}

	# ---- a data question the planner can read ------------------------------
	%TURN = ( uuid => 'turn-1', question => 'how many cigarettes this year', path => 'model' );
	$PLANNED = {
		plan => {
			table   => 'appointments',
			metric  => 'count',
			filters => [ { column => 'app', op => '=', value => 'cigarette' } ],
			range   => { column => 'timestamp', from => 1_767_225_600_000, to => 1_796_621_858_308 },
		},
		confidence => 0.85,
	};
	my $r = subs::data_plan_propose_from_turn('turn-1');
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'a planner-readable thumbs-down files a proposed rule');
	is($r->{'name'}, $CREATE->{'spec'}{'name'}, 'the answer names the row it proposed');
	is($CREATE->{'requested_by'}, 'guide', 'the Guide files it');
	is($CREATE->{'kind'}, 'plan', 'as a plan kind');
	my $spec = $CREATE->{'spec'} || {};
	like($spec->{'name'} // '', qr/^learned_[0-9a-f]{8}$/, 'the name is stable and bounded');
	is_deeply($spec->{'words'}, [ $TURN{'question'} ], 'the person\'s words are the trigger');
	is_deeply($spec->{'pattern'}, { all => [ 'how many cigarettes this year' ] },
		'the pattern is the exact normalized phrase');
	is($spec->{'kind'}, 'data', 'the rule is a data plan');
	is_deeply($spec->{'data'}, $PLANNED->{'plan'}, 'it reuses the deterministic plan');
	is($spec->{'format'}, 'count', 'a count plan is formatted as a count');
	is_deeply($spec->{'examples'}, [ {
		question => $TURN{'question'},
		expect   => { table => 'appointments', metric => 'count' },
	} ], 'the example carries the question and the plan shape');
	is($spec->{'source'}, 'thumbs', 'the source records the correction signal');
	is($spec->{'requested_turn'}, 'turn-1', 'the turn is the evidence');
	is($spec->{'read_only'}, 1, 'the rule is read-only');
	is($spec->{'review_after'}, $NOW + 30 * 86_400_000, 'a learned rule has a 30-day review date');
	like($spec->{'notes'} // '', qr/turn-1/, 'the note names the turn');

	# ---- a money question the planner can read -----------------------------
	reset_case();
	%TURN = ( uuid => 'turn-2', question => 'how much did I spend on cigarettes this year', path => 'model' );
	$MONEY = {
		action => 'money',
		params => { mode => 'spend', period => 'this_year', vendor => 'cigarettes' },
	};
	$r = subs::data_plan_propose_from_turn('turn-2');
	ok($r->{'ok'}, 'a money question files an action rule');
	$spec = $CREATE->{'spec'} || {};
	is($spec->{'kind'}, 'action', 'the rule is an action');
	is_deeply($spec->{'action'}, {
		action => 'money', mode => 'spend', period => 'this_year', vendor => 'cigarettes',
	}, 'it reuses the money action');
	is($spec->{'format'}, 'money_speech', 'a money action is spoken as money');
	is_deeply($spec->{'examples'}[0]{'expect'}, { action => 'money', period => 'this_year' },
		'the example expects the money action');

	# ---- a deterministic-path turn is not a missing rule --------------------
	reset_case();
	%TURN = ( uuid => 'turn-3', question => 'how many cigarettes this year', path => 'data' );
	$PLANNED = { plan => { table => 'appointments', metric => 'count' } };
	$r = subs::data_plan_propose_from_turn('turn-3');
	is($r->{'error'}, 'already_planned', 'a turn the data path answered is not proposed');
	ok(!defined $CREATE, 'and nothing is filed');

	# ---- an existing rule is a miss, not a missing rule ---------------------
	reset_case();
	%TURN = ( uuid => 'turn-4', question => 'how many cigarettes this year', path => 'model' );
	$PLANNED = { plan => { table => 'appointments', metric => 'count' } };
	$MATCH = { rule => { name => 'existing_rule' } };
	$r = subs::data_plan_propose_from_turn('turn-4');
	is($r->{'error'}, 'rule_exists', 'a matching rule is reported, not duplicated');
	ok(!defined $CREATE, 'and nothing is filed');

	# ---- a question the planner cannot read --------------------------------
	reset_case();
	%TURN = ( uuid => 'turn-5', question => 'why is the sky blue', path => 'model' );
	$r = subs::data_plan_propose_from_turn('turn-5');
	is($r->{'error'}, 'no_plan', 'a question with no safe plan is left alone');
	ok(!defined $CREATE, 'and nothing is filed');

	# ---- a name that already exists ----------------------------------------
	reset_case();
	%TURN = ( uuid => 'turn-6', question => 'how many cigarettes this year', path => 'model' );
	$PLANNED = { plan => { table => 'appointments', metric => 'count' } };
	$RESULT = { ok => 0, error => 'name_taken' };
	$r = subs::data_plan_propose_from_turn('turn-6');
	ok($r->{'ok'} && ($r->{'skipped'} // '') eq 'exists', 'a repeated thumbs-down is idempotent');

	# ---- the feedback route returns the proposed name ----------------------
	reset_case();
	local *subs::guide_turn_verdict = sub { return 1 };
	local *subs::guide_turn_prune = sub { return 0 };
	local *subs::data_plan_propose_from_turn = sub {
		return { ok => 1, name => 'learned_deadbeef' };
	};
	my $c = ThumbsController->new({ good => 0, turn => 'turn-1', question => 'q', answer => 'a' });
	Manager::action_34799($c);
	is($c->{'rendered'}{'plan'}, 'learned_deadbeef',
		'a bad thumb returns the proposed plan name');
	is($c->{'rendered'}{'ok'}, 1, 'and the verdict still counts as recorded');

	local *subs::data_plan_propose_from_turn = sub { return { ok => 0, error => 'no_plan' } };
	my $n = ThumbsController->new({ good => 0, turn => 'turn-2', question => 'q', answer => 'a' });
	Manager::action_34799($n);
	ok(!exists $n->{'rendered'}{'plan'}, 'a bad thumb with no safe plan returns no plan name');
}

done_testing();

# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/File.pm public/js/manager/help.js
# covers:    The Guide's short-TTL answer cache. A repeated read question does not
#           pay a model turn again: the act route folds the question to its words
#           (case, spacing and punctuation ignored) and binds it to the act
#           surface, the window and the device, and answers a live entry as a
#           plain `say` without calling the model. The verb route stores the
#           observation of a successful *terminal* read for 30 seconds only - a
#           find (non-terminal), a failed read and a staged action never land in
#           it. A successful write drops every cached answer at once, and an
#           expired entry falls through to the model.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';

# The domain layer is lazy: load the real definitions before any local stub, or a
# later module load would replace the stub (t/660's rule).
subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_prune
	guide_turn_action_rule guide_turn_action_fast guide_resolve_action
	cache_get cache_set cache_delete
	db_select_simple db_query update_database
	setting_setter setting_grabber rightNow device_setter
	voice_funnel_resolve clock_zone_house clock_zone_text
	ai_role_thinking_effective render_in_subprocess json_from_model ago_calc
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# Force one schema pass: this guarantees `cache` and `guide_turn` exist in the
# sandbox and leaves a clean ledger and no cached answers behind.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'answer-cache-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');

my $CLOCK = 1_800_000_000_000;
my $DEVICE = 'answer-cache-test';

sub clear_cache {
	subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');
}

sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}

{
	package AnswerCacheTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# One /help/act turn with every outside reader stubbed: the model is the only
# thing that can run, and it is counted instead.
sub run_act {
	my ($question, $model_text) = @_;
	my $model_calls = 0;
	my $c = AnswerCacheTestController->new(param => {
		model      => 'test-model',
		topic      => '',
		context    => '{}',
		page       => '',
		controls   => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { $CLOCK };
		local *subs::device_setter = sub { $DEVICE };
		local *subs::guide_turn_action_rule = sub { undef };
		local *subs::guide_turn_action_fast = sub { undef };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::setting_grabber = sub { undef };
		local *subs::ago_calc = sub { $_[1] // $CLOCK };
		local *help::actions_prompt = sub { '' };
		local *help::prompt_tool_set = sub { undef };
		local *help::data_plan_question = sub { undef };
		# The clear spend planner is the same kind of deterministic fast path;
		# this test exercises the model path, so it is stubbed out like the rest.
		local *help::money_spend_plan = sub { undef };
		local *help::binding_verb_names = sub { [] };
		local *help::live_verb_names = sub {
			return { say => 1, money => 1, create => 1, find => 1, data => 1 };
		};
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *Manager::_guide_music_now = sub { '' };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$model_calls++;
			$cb->($cc, { text => $model_text, thinking => '' });
		};
		Manager::action_34818($c);
	}
	return ($c->{'rendered'} || {}, $model_calls);
}

# One /help/verb call with the executors stubbed to a fixed reply.
sub run_verb {
	my ($action, $turn, $reply) = @_;
	my $c = AnswerCacheTestController->new(param => {
		action => encode_json($action),
		turn   => defined $turn ? $turn : '',
		app    => '',
	});
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { $CLOCK };
		local *subs::device_setter = sub { $DEVICE };
		local *Manager::guide_verb_execute = sub { return $reply };
		local *Manager::app_action_execute = sub { return $reply };
		Manager::action_36856($c);
	}
	return $c->{'rendered'} || {};
}

# ---- the key folds case, spacing and punctuation ---------------------------
{
	my $a = Manager::_guide_answer_key('How much money do I have?', 'act', 'music', $DEVICE);
	my $b = Manager::_guide_answer_key('how  much   money do i have', 'act', 'music', $DEVICE);
	is($a, $b, 'case, spacing and a sentence-ending ? do not split the key');
	my $other = Manager::_guide_answer_key('How much money do I have?', 'act', 'email', $DEVICE);
	isnt($a, $other, 'a different window app is a different key');
	my $device = Manager::_guide_answer_key('How much money do I have?', 'act', 'music', 'mobile');
	isnt($a, $device, 'a different device is a different key');
}

# ---- the hit, then a write that clears it ---------------------------------
{
	clear_cache();

	my ($first, $calls) = run_act('How much money do I have?',
		'{"action":"money","mode":"available"}');
	is($calls, 1, 'the first question reaches the model');
	is($first->{'action'}{'action'}, 'money', 'the model picked a read');
	my $turn = $first->{'turn'};
	ok(defined $turn && length $turn, 'the model turn is written');

	my $verb = run_verb({ action => 'money', mode => 'available' }, $turn,
		'You have $42.00 available.');
	is($verb->{'ok'}, 1, 'the read succeeds');
	is($verb->{'terminal'}, 1, 'a money read is terminal');
	is($verb->{'observation'}, 'You have $42.00 available.', 'the observation is the answer');

	my ($second, $calls2) = run_act('how much money do i have',
		'{"action":"money","mode":"available"}');
	is($calls2, 0, 'the same question answers from the cache without the model');
	is($second->{'action'}{'action'}, 'say', 'the cached turn answers with say');
	is($second->{'action'}{'text'}, 'You have $42.00 available.', 'it carries the stored observation');
	is($second->{'cached'}, 1, 'the reply is marked cached');

	my $row = turn_by_uuid($second->{'turn'});
	is($row->{'surface'}, 'act', 'the cached turn is an act turn');
	is($row->{'path'}, 'cache', 'the cached turn names path cache');
	is($row->{'action'}, 'say', 'the cached turn records say');
	is($row->{'action_ok'}, '1', 'the cached turn is recorded ok');
	is($row->{'outcome'}, 'verified', 'the cached turn is a proven read answered again');
	is($row->{'answer'}, 'You have $42.00 available.', 'the cached answer is kept on the turn');
	is($row->{'cache_hit'}, '1', 'the cached turn marks a cache hit');

	# A successful write moves the house, so the entry is gone at once.
	my $write = run_verb({ action => 'create', app => 'notes' }, $turn,
		{ ok => 1, speech => 'Made a note.' });
	is($write->{'ok'}, 1, 'the write succeeds');
	isnt($write->{'terminal'}, 1, 'a write is not a terminal read');

	my ($third, $calls3) = run_act('How much money do I have?',
		'{"action":"money","mode":"available"}');
	is($calls3, 1, 'a write clears the cache, so the next question reaches the model');
}

# ---- an expired entry falls through ---------------------------------------
{
	clear_cache();
	my ($first, $calls) = run_act('what is on my agenda today',
		'{"action":"agenda","period":"today"}');
	is($calls, 1, 'the agenda question reaches the model');
	my $verb = run_verb({ action => 'agenda', period => 'today' }, $first->{'turn'},
		'Two appointments today.');
	is($verb->{'terminal'}, 1, 'an agenda read is terminal');
	is($verb->{'observation'}, 'Two appointments today.', 'the observation is the answer');

	$CLOCK += 31_000;   # past the 30s TTL
	my ($second, $calls2) = run_act('what is on my agenda today',
		'{"action":"agenda","period":"today"}');
	is($calls2, 1, 'an expired entry falls through to the model');
	isnt($second->{'cached'}, 1, 'and is not marked cached');
	$CLOCK -= 31_000;
}

# ---- a non-terminal read is not cached ------------------------------------
{
	clear_cache();
	my ($first, $calls) = run_act('find my programming sessions',
		'{"action":"find","query":"programming sessions"}');
	is($calls, 1, 'the find question reaches the model');
	is($first->{'action'}{'action'}, 'find', 'the model picked a find');

	my $verb = run_verb({ action => 'find', query => 'programming sessions' }, $first->{'turn'},
		'Found 3 appointments.');
	is($verb->{'ok'}, 1, 'the find succeeds');
	isnt($verb->{'terminal'}, 1, 'a find is not terminal');

	my ($second, $calls2) = run_act('find my programming sessions',
		'{"action":"find","query":"programming sessions"}');
	is($calls2, 1, 'a non-terminal read is not cached, so the next question reaches the model');
	isnt($second->{'cached'}, 1, 'and is not marked cached');
}

# ---- a failed read is not cached ------------------------------------------
{
	clear_cache();
	my ($first, $calls) = run_act('how much money do I have',
		'{"action":"money","mode":"available"}');
	is($calls, 1, 'the money question reaches the model');

	my $verb = run_verb({ action => 'money', mode => 'available' }, $first->{'turn'},
		{ ok => 0, speech => 'The ledger is unavailable.' });
	is($verb->{'ok'}, 0, 'the read fails');
	is($verb->{'error'}, 'The ledger is unavailable.', 'the failure carries its speech');

	my ($second, $calls2) = run_act('how much money do I have',
		'{"action":"money","mode":"available"}');
	is($calls2, 1, 'a failed read is not cached, so the next question reaches the model');
	isnt($second->{'cached'}, 1, 'and is not marked cached');
}

# ---- a read that says it could not answer is a failure --------------------
# The money read can return ok while its speech is "I could not read the
# accounts." That line is not an answer: it must not be terminal, must not be
# cached, and must clear any answer an earlier success left under the key.
{
	clear_cache();
	my $question = 'how much did I spend on cigarettes in 2026?';
	my ($first, $calls) = run_act($question,
		'{"action":"money","mode":"spend","period":"year","vendor":"cigarettes"}');
	is($calls, 1, 'the spend question reaches the model');
	my $turn = $first->{'turn'};
	ok(defined $turn && length $turn, 'the spend turn is written');

	# Seed a cached answer as an earlier terminal read would have left one.
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { $CLOCK };
		my $ckey = Manager::_guide_answer_key($question, 'act', '', $DEVICE);
		subs::cache_set(
			{
				app => '__president',
				context => 'guide_answer',
				subcontext => Manager::_guide_answer_subcontext($ckey),
			},
			{
				answer => 'You spent $99.00 on cigarettes in 2026.',
				question => $question,
				expires => $CLOCK + 30_000,
			}
		);
	}

	my $verb = run_verb(
		{ action => 'money', mode => 'spend', period => 'year', vendor => 'cigarettes' },
		$turn,
		{ ok => 1, speech => 'I could not read the accounts.' },
	);
	is($verb->{'ok'}, 0, 'a read whose speech says it could not answer is a failure');
	ok(!$verb->{'terminal'}, 'a negative read is not terminal');
	is($verb->{'error'}, 'I could not read the accounts.', 'the failure carries its speech');

	my $row = turn_by_uuid($turn);
	is($row->{'action_ok'}, '0', 'the ledger records the negative read as failed');
	is($row->{'outcome'}, 'failed', 'the ledger outcome is failed');

	my ($second, $calls2) = run_act($question,
		'{"action":"money","mode":"spend","period":"year","vendor":"cigarettes"}');
	is($calls2, 1, 'a negative read clears the cached answer, so the model runs again');
	isnt($second->{'cached'}, 1, 'and the next ask is not a cache hit');
}

done_testing();

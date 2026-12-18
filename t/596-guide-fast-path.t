# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part29.pm perl/help.pl
# covers:    The confident learned fast path for the Guide. guide_turn_action_fast
#           takes the action that won guide_turn_action_hint and returns it only
#           when it is a defaultable read (money available, weather now, agenda
#           today, brief, and the widened safe reads: records, recall, measure,
#           history, person, place, media, find, lookup, task and note), the score
#           is at least 0.75 and the margin at least 0.25, and the question has no
#           write-intent word. travel is never fast. It never carries an
#           earlier answer, error or action_args. A thumbs-down, a failed/undone
#           outcome, a low-confidence match or a non-whitelisted action is
#           refused. The act controller answers a fast money question with the
#           server-side speech and returns any other fast read to the browser,
#           writing one surface act / path fast turn whose thumbs attach to it.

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

subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_action_hint guide_turn_action_fast
	update_database
);
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-fast-path-test' });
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

# ------------------------------------------------------------ the domain predicate
reset_turns();
add_turn(
	question => 'money available',
	answer => 'You hold 100.00 in the ledger.',
	action => 'money', verdict => 1,
);
my $fast = subs::guide_turn_action_fast({ question => 'money available', topic => 'budget' });
ok($fast, 'a successful money turn makes a money question fast');
is($fast->{'action'}, 'money', 'the top action is money');
is_deeply($fast->{'params'}, { mode => 'available' }, 'money carries the available default');
cmp_ok($fast->{'score'}, '>=', 0.75, 'the score clears the fast threshold');
cmp_ok($fast->{'margin'}, '>=', 0.25, 'the margin clears the fast threshold');
is_deeply([ sort keys %{$fast} ], [ qw(action margin params score) ],
	'the predicate carries only action, params, score and margin - never an answer');

# Low confidence: one overlap in a long earlier question scores far below 0.75.
reset_turns();
add_turn(
	question => 'how much money do i have available in my chequing account for the car repair',
	action => 'money', verdict => 1,
);
is(subs::guide_turn_action_fast({ question => 'money' }), undef,
	'a thin match is not confident enough');

# A write-intent word cancels the fast path, inflections included.
reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 1);
ok(subs::guide_turn_action_fast({ question => 'money available' }),
	'the same read question is fast on its own');
is(subs::guide_turn_action_fast({ question => 'add money available' }), undef,
	'a write-intent question is never fast-pathed');
is(subs::guide_turn_action_fast({ question => 'adding money available' }), undef,
	'an inflected write word also cancels it');

# Only a defaultable read is eligible; a successful travel turn still hints,
# not fast.
reset_turns();
add_turn(question => 'how far did i drive today', action => 'travel', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'how far did i drive today' }), undef,
	'a non-whitelisted action is not fast-pathed');
like(subs::guide_turn_action_hint({ question => 'how far did i drive today' }), qr/travel/,
	'but the prompt hint still names it');

# The other whitelisted reads carry their safe defaults.
reset_turns();
add_turn(question => 'weather now', action => 'weather', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'weather now' })->{'params'},
	{ when => 'now' }, 'weather carries when now');

reset_turns();
add_turn(question => 'agenda today', action => 'agenda', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'agenda today' })->{'params'},
	{ period => 'today' }, 'agenda carries today');

reset_turns();
add_turn(question => 'briefing', action => 'brief', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'briefing' })->{'params'},
	{}, 'brief carries no arguments');

# The default answers only its own intent: a different mode, time or period
# falls through to the model instead of receiving the wrong coarse default.
reset_turns();
add_turn(question => 'money spend groceries', action => 'money', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'money spend groceries' }), undef,
	'a spend question does not take the available default');

reset_turns();
add_turn(question => 'money paid last month', action => 'money', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'money paid last month' }), undef,
	'a paid question does not take the available default');

reset_turns();
add_turn(question => 'money net worth', action => 'money', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'money net worth' }), undef,
	'a net worth question does not take the available default');

reset_turns();
add_turn(question => 'weather tomorrow', action => 'weather', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'weather tomorrow' }), undef,
	'a tomorrow question is not answered with weather now');

reset_turns();
add_turn(question => 'weather last year', action => 'weather', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'weather last year' }), undef,
	'a past weather question is not answered with weather now');

reset_turns();
add_turn(question => 'agenda tomorrow', action => 'agenda', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'agenda tomorrow' }), undef,
	'an agenda tomorrow question is not answered with today');

# The accepted intents still take their defaults; money picks the mode from
# the words, so a balance question never receives the available figure.
reset_turns();
add_turn(question => 'money balance', action => 'money', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'money balance' })->{'params'},
	{ mode => 'balance' }, 'a balance question selects the closing balances');

reset_turns();
add_turn(question => "what's my balance", action => 'money', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => "what's my balance" })->{'params'},
	{ mode => 'balance' }, '"what\'s my balance" selects the closing balances');

reset_turns();
add_turn(question => 'how much money is available', action => 'money', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'how much money is available' })->{'params'},
	{ mode => 'available' }, 'available money selects the available figure');

reset_turns();
add_turn(question => 'how much cash do i have', action => 'money', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'how much cash do i have' })->{'params'},
	{ mode => 'balance', account => 'cash' }, 'a cash question selects the cash account balance');

reset_turns();
add_turn(question => 'weather current', action => 'weather', verdict => 1);
ok(subs::guide_turn_action_fast({ question => 'weather current' }),
	'a current weather question takes the now default');

# A bad verdict or a failed/undone outcome never teaches the fast path.
reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 0);
is(subs::guide_turn_action_fast({ question => 'money available' }), undef,
	'a thumbs-down turn is ignored');

reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 1, outcome => 'failed');
is(subs::guide_turn_action_fast({ question => 'money available' }), undef,
	'a failed outcome is ignored');

reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 1, outcome => 'undone');
is(subs::guide_turn_action_fast({ question => 'money available' }), undef,
	'an undone outcome is ignored');

reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 1, outcome => 'confirmed');
ok(subs::guide_turn_action_fast({ question => 'money available' }),
	'a confirmed outcome still teaches the fast path');

# ------------------------------------------------------------ play_music
# A labelled, verified play turn lets the same imperative play request skip the
# model. The query is the person's remaining words, never an earlier answer.
reset_turns();
add_turn(
	question => 'play the test band',
	answer => 'Playing the test band.',
	action => 'play_music', verdict => 1, outcome => 'verified',
);
$fast = subs::guide_turn_action_fast({ question => 'play the test band' });
ok($fast, 'a labelled play turn makes a similar play question fast');
is($fast->{'action'}, 'play_music', 'the top action is play_music');
is_deeply($fast->{'params'}, { query => 'the test band' },
	'play_music carries the person\'s own words as the query');
cmp_ok($fast->{'score'}, '>=', 0.75, 'the play score clears the fast threshold');
cmp_ok($fast->{'margin'}, '>=', 0.25, 'the play margin clears the fast threshold');
is_deeply([ sort keys %{$fast} ], [ qw(action margin params score) ],
	'the play predicate carries only action, params, score and margin');

# The play verb may be "play", "put on", "listen to", "watch" or "start",
# after an optional polite prefix. Polite prefixes and trailing politeness are
# not part of the query.
foreach my $case (
	[ 'put on the test band',       'the test band' ],
	[ 'listen to the test band',    'the test band' ],
	[ 'watch the test show',        'the test show' ],
	[ 'can you play the test band', 'the test band' ],
	[ 'start the test band',        'the test band' ],
	[ 'please play the test band',  'the test band' ],
	[ "i'd like to play the test band", 'the test band' ],
	[ "let's play the test band",  'the test band' ],
	[ 'play the test band for me',  'the test band' ],
	[ 'play the test band right now', 'the test band' ],
) {
	my ($question, $query) = @{$case};
	reset_turns();
	add_turn(question => $question, action => 'play_music', verdict => 1);
	my $play = subs::guide_turn_action_fast({ question => $question });
	ok($play, "$question takes the play fast path");
	is_deeply($play && $play->{'params'}, { query => $query },
		"$question carries its own query");
}

# A play that names nothing, a transport/control, a question, or a second
# intent still falls through to the model.
foreach my $case (
	'play music',
	'play something',
	'play it',
	'what am I playing?',
	'is music playing?',
	'stop playing the test band',
	'pause the test band',
	'play the test band and remind me',
	'play the test band and add it to the playlist',
	'play the next song',
) {
	reset_turns();
	add_turn(question => $case, action => 'play_music', verdict => 1);
	is(subs::guide_turn_action_fast({ question => $case }), undef,
		"$case is not a fast play");
}

# A real name is kept, article and all: only a query with no meaningful word is
# refused.
reset_turns();
add_turn(question => 'play a nonexistent thing', action => 'play_music', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'play a nonexistent thing' })->{'params'},
	{ query => 'a nonexistent thing' }, 'a real name is not refused');

# A play question with no similar labelled turn still goes to the model.
reset_turns();
add_turn(question => 'could you play something for the party later tonight in the garden',
	action => 'play_music', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'play the test band' }), undef,
	'a low-confidence play question still falls through');

# ------------------------------------------------------------ the act controller
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

{
	package GuideFastPathController;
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
	return GuideFastPathController->new(param => {
		model => 'test-model',
		topic => '',
		context => '{}',
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
}

# money runs server-side: the speech is the answer and the turn is path fast.
reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 1);
my (@exec, $c);
{
	local *Manager::guide_verb_execute = sub {
		my ($ctl, $action) = @_;
		push @exec, { %{ $action || {} } };
		return 'You have 42.00 available.';
	};
	$c = act_controller('money available');
	Manager::action_34818($c);
}
my $r = $c->{'rendered'};
is($r->{'action'}{'action'}, 'say', 'a fast money turn answers in words');
is($r->{'action'}{'text'}, 'You have 42.00 available.', 'the speech is the answer');
is($r->{'learned'}, 1, 'the reply is marked learned');
ok($r->{'turn'}, 'the reply names its turn');
is(scalar @exec, 1, 'the money executor runs once');
is($exec[0]->{'action'}, 'money', 'the executor runs money');
is($exec[0]->{'mode'}, 'available', 'with the available default');
my $row = turn_by_uuid($r->{'turn'});
is($row->{'surface'}, 'act', 'the fast turn is an act turn');
is($row->{'path'}, 'fast', 'the fast turn names path fast');
is($row->{'action'}, 'money', 'the fast turn records money');
is($row->{'model'}, 'learned', 'the fast turn records the learned model');
is($row->{'action_ok'}, '1', 'the read is recorded ok');
is($row->{'outcome'}, 'verified', 'a server-side read is its own read-back, so it is verified');
is($row->{'answer'}, 'You have 42.00 available.', 'the answer is the speech');
is($row->{'question'}, 'money available', 'the question is kept');
is(decode_json($row->{'action_args'})->{'mode'}, 'available', 'the params ride as action_args');

# A non-money read goes back to the browser and runs no server-side verb.
reset_turns();
add_turn(question => 'agenda today', action => 'agenda', verdict => 1);
my $ran = 0;
{
	local *Manager::guide_verb_execute = sub { $ran++; return 'should not run' };
	$c = act_controller('agenda today');
	Manager::action_34818($c);
}
$r = $c->{'rendered'};
is($r->{'action'}{'action'}, 'agenda', 'a fast agenda turn returns the action');
is($r->{'action'}{'period'}, 'today', 'with today as its period');
is($r->{'learned'}, 1, 'the agenda reply is marked learned');
is($ran, 0, 'the browser-run read does not run server-side');
$row = turn_by_uuid($r->{'turn'});
is($row->{'path'}, 'fast', 'the agenda turn is path fast');
is($row->{'action'}, 'agenda', 'the agenda turn records its action');
is($row->{'answer'}, '', 'a browser-run read has no server answer yet');
ok(!defined $row->{'outcome'}, 'a browser-run read is not labelled before the browser reports');
is(decode_json($row->{'action_args'})->{'period'}, 'today', 'the period rides as action_args');

# A learned read answers without a model selected: the fast branch runs before
# the model guard, which only the model path reaches.
reset_turns();
add_turn(question => 'money available', action => 'money', verdict => 1);
{
	local *Manager::guide_verb_execute = sub { return 'No model needed.' };
	$c = GuideFastPathController->new(param => {
		model => '',
		topic => '',
		context => '{}',
		page => '',
		transcript => encode_json([ { role => 'user', content => 'money available' } ]),
	});
	Manager::action_34818($c);
}
$r = $c->{'rendered'};
is($r->{'action'}{'action'}, 'say', 'a learned read answers with no model selected');
is($r->{'learned'}, 1, 'and is still marked learned');
is(turn_by_uuid($r->{'turn'})->{'path'}, 'fast', 'and writes a path fast turn');

# ------------------------------------------------------------ money accounts
# The clear-intent rule and the fast path both choose a money mode from the
# words. "Available" wins over a word that only looked like an account, a
# provider name selects the provider mode, and an account the ledger does not
# keep is dropped rather than read as zero.
is_deeply(subs::guide_turn_action_rule({ question => 'the available balance' }),
	{ action => 'money', params => { mode => 'available' } },
	'the available balance selects the available figure');
is_deeply(subs::guide_turn_action_rule({ question => 'the balance of ollama' }),
	{ action => 'money', params => { mode => 'provider', account => 'ollama' } },
	'a provider balance selects the provider mode');
is_deeply(subs::guide_turn_action_rule({ question => 'the balance of nowhere' }),
	{ action => 'money', params => { mode => 'balance' } },
	'an account the ledger does not keep is dropped');

reset_turns();
add_turn(question => 'the balance of ollama', action => 'money', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'the balance of ollama' })->{'params'},
	{ mode => 'provider', account => 'ollama' },
	'the fast path maps a provider too');

reset_turns();
add_turn(question => 'the available balance', action => 'money', verdict => 1);
is_deeply(subs::guide_turn_action_fast({ question => 'the available balance' })->{'params'},
	{ mode => 'available' },
	'the fast path reads the available balance as available');

# The trained perceptron is reused while the rows it learned from are unchanged.
{
	reset_turns();
	for my $i (1 .. 9) {
		add_turn(
			question => "question about thing $i",
			action => ($i % 2 ? 'money' : 'weather'),
			verdict => 1,
			timestamp => 1800000000000 + $i,
		);
	}
	my $orig = \&subs::_guide_learn_train_perceptron;
	my $calls = 0;
	no warnings 'redefine';
	local *subs::_guide_learn_train_perceptron = sub { $calls++; return $orig->(@_); };
	my $one = subs::guide_turn_action_hint({ question => 'question about thing 9' });
	my $two = subs::guide_turn_action_hint({ question => 'question about thing 8' });
	is($calls, 1, 'the perceptron trains once for the same ledger rows');
	ok(length $one && length $two, 'and both hints answer');
	add_turn(question => 'question about thing 10', action => 'money', verdict => 1, timestamp => 1800000000010);
	subs::guide_turn_action_hint({ question => 'question about thing 10' });
	is($calls, 2, 'a new successful row retrains');
	reset_turns();
}

done_testing();

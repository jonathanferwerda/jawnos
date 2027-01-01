# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Memory.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Controller/manager_health_app.pm perl/help/topics_apps.pl
# covers:    the acting Guide reads a feeling with the Health window's own parser:
#            the same one short follow-up when the words are too vague to name a
#            body part, the answer merged with the words that raised it, and the
#            feeling written once per conversation per day with source `guide`.
#            A neutral turn never reaches the parser, the switch turns the read
#            off, the follow-up is stored in the conversation memory and spent by
#            the next turn (or expires), and the rule reader stands down for the
#            parser path but still works as its fallback.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter update_database db_query db_insert db_select
	guide_active_character guide_conversation_key guide_memory_load guide_memory_save
	guide_character_normalize guide_character_shuffle_id
	memory_new memory_normalize memory_focus_update memory_storage_form
);
require(root() . '/lib/JawnOS/Domain/Feel.pm');
require(root() . '/lib/JawnOS/Domain/Guide.pm');

local $subs::device = 'guide-feel-followup-test';
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-feel-followup-test' });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'health');
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { return $NOW };
local *subs::controller_builder = sub { return {} };
my @writes;
local *subs::health_feel_write = sub {
	my ($c, $p) = @_;
	push @writes, { %{ $p || {} } };
	return { ok => 1, appointment => { uuid => 'feel-' . scalar @writes } };
};

# The Health window's parser and merge, stubbed in Manager exactly as the
# controller defines them; the test counts every call so a neutral turn can
# prove it never reached the model.
our $PARSER_CALLS = 0;
our $PARSER = sub { return { feelings => [], ask => '' } };
our @PARSE_ARGS;
package Manager;
sub health_feel_parse_for_guide {
	my ($text, $context) = @_;
	$main::PARSER_CALLS++;
	push @main::PARSE_ARGS, [ $text, $context ];
	return $main::PARSER->($text, $context);
}
sub health_feel_merge_for_guide {
	my ($context, $text) = @_;
	$context = '' unless defined $context;
	$text = '' unless defined $text;
	return $text unless length $context;
	return $context unless length $text;
	return $context . ' ' . $text;
}
package main;

subtest 'a neutral turn never reaches the parser' => sub {
	$PARSER_CALLS = 0;
	@writes = ();
	my $r = subs::health_guide_feel_turn({ question => 'what is the weather tomorrow?', conversation => 'c-neutral' });
	is($r->{'skipped'}, 'neutral', 'the word gate stops it');
	is($PARSER_CALLS, 0, 'the parser model is not called');
	is(scalar @writes, 0, 'nothing is written');
};

subtest 'a vague feeling asks exactly one question and stores it' => sub {
	$PARSER_CALLS = 0;
	@writes = ();
	$PARSER = sub { return { feelings => [], ask => 'Where on your body does it hurt?' } };
	my $r = subs::health_guide_feel_turn({ question => 'my body hurts all over', conversation => 'c-ask' });
	ok(!$r->{'ok'}, 'nothing is written yet');
	is($r->{'ask'}, 'Where on your body does it hurt?', 'the parser\'s one question is the answer');
	is($PARSER_CALLS, 1, 'one parse');
	is(scalar @writes, 0, 'nothing is guessed');
	my $pending = $r->{'pending'};
	is(ref $pending, 'HASH', 'the follow-up is handed back to store');
	is($pending->{'context'}, 'my body hurts all over', 'with the words that raised it');
	is($pending->{'asked_at'}, $NOW, 'and the moment it was asked');
	is($pending->{'conversation'}, 'c-ask', 'and the thread');

	ok(subs::guide_memory_pending_feel_set('c-ask', $pending), 'the follow-up is stored in the conversation memory');
	my $got = subs::guide_memory_pending_feel_get('c-ask');
	is(ref $got, 'HASH', 'and read back fresh');
	is($got->{'ask'}, $pending->{'ask'}, 'with its question');
	my $taken = subs::guide_memory_pending_feel_take('c-ask');
	is(ref $taken, 'HASH', 'the next turn takes it');
	is($taken->{'context'}, 'my body hurts all over', 'with the same words');
	is(subs::guide_memory_pending_feel_get('c-ask'), undef, 'and it is spent');
};

subtest 'the answer is merged with the words that asked and written once' => sub {
	@writes = ();
	@PARSE_ARGS = ();
	$PARSER = sub {
		return {
			feelings => [ { feeling => 'itchy_hand', subtype => 'physical', zone => 'hand_left', intensity => 50, polarity => 30 } ],
			ask => 'Shall I ask again?',
		};
	};
	my $pending = {
		context => 'my hand is itchy', ask => 'Which hand?',
		asked_at => $NOW, conversation => 'c-merge',
	};
	my $r = subs::health_guide_feel_turn({
		question => 'the left one', conversation => 'c-merge', pending => $pending,
	});
	ok($r->{'consumed'}, 'the pending follow-up is consumed');
	ok(!defined $r->{'ask'}, 'it does not ask a second question');
	is($PARSE_ARGS[0][0], 'the left one', 'the answer is this turn\'s words');
	is($PARSE_ARGS[0][1], 'my hand is itchy', 'read against the description that asked');
	is(scalar @writes, 1, 'the feeling is written');
	is($writes[0]{'source'}, 'guide', 'from the Guide');
	is($writes[0]{'feeling'}, 'itchy_hand', 'under the parser\'s name');
	is($writes[0]{'zone'}, 'hand_left', 'with the place the answer named');
	like($writes[0]{'notes'}, qr/my hand is itchy the left one/, 'with both phrases kept as the person\'s words');
};

subtest 'a clear feeling is written with no question' => sub {
	@writes = ();
	@PARSE_ARGS = ();
	$PARSER = sub {
		return {
			feelings => [ { feeling => 'headache', subtype => 'physical', zone => 'head', kind => 'headache', intensity => 70, polarity => 20 } ],
			ask => '',
		};
	};
	my $r = subs::health_guide_feel_turn({ question => 'I have a headache', conversation => 'c-clear' });
	ok($r->{'ok'}, 'the feeling is noted');
	ok(!defined $r->{'ask'}, 'no question is asked');
	ok(!defined $r->{'pending'}, 'and nothing is left waiting');
	is(scalar @writes, 1, 'one row');
	is($writes[0]{'feeling'}, 'headache', 'as a headache');
	is($writes[0]{'notes'}, 'said to the Guide: I have a headache', 'with the words said');

	$PARSER_CALLS = 0;
	my $again = subs::health_guide_feel_turn({ question => 'I have a headache', conversation => 'c-clear' });
	is($again->{'skipped'}, 'already', 'the same feeling is not written twice in a day');
	is(scalar @writes, 1, 'no second row');
	is($PARSER_CALLS, 1, 'the words are still read, the write is what is skipped');
};

subtest 'a stored follow-up expires or belongs to the newest turn' => sub {
	subs::guide_memory_pending_feel_set('c-old', {
		context => 'my back aches', ask => 'Where on your back?',
		asked_at => $NOW - 601_000, conversation => 'c-old',
	});
	is(subs::guide_memory_pending_feel_get('c-old'), undef, 'an old question is not fresh');
	is(subs::guide_memory_pending_feel_take('c-old'), undef, 'and the next turn drops it');

	my $memory = subs::guide_memory_load('c-turn');
	$memory->{'pending_feel'} = {
		context => 'my back aches', ask => 'Where on your back?',
		asked_at => $NOW, turn_uuid => 'turn-ask',
	};
	$memory->{'archive'}{'last_uuid'} = 'turn-ask';
	subs::guide_memory_save('c-turn', $memory);
	my $fresh = subs::guide_memory_pending_feel_get('c-turn');
	is(ref $fresh, 'HASH', 'the question belongs to the newest folded turn');
	is($fresh->{'ask'}, 'Where on your back?', 'with its question');
	my $later = subs::guide_memory_load('c-turn');
	$later->{'archive'}{'last_uuid'} = 'turn-later';
	subs::guide_memory_save('c-turn', $later);
	is(subs::guide_memory_pending_feel_get('c-turn'), undef, 'a later turn makes it stale');
};

subtest 'the switch turns the read off, and a pending answer too' => sub {
	subs::setting_setter({ app => 'health', setting => 'guide_feel', device => 'all', value => 'off' });
	$PARSER_CALLS = 0;
	@writes = ();
	my $r = subs::health_guide_feel_turn({ question => 'I am so exhausted', conversation => 'c-off' });
	is($r->{'skipped'}, 'off', 'the read is off');
	is($PARSER_CALLS, 0, 'the parser is not called');
	is(scalar @writes, 0, 'nothing is written');
	my $answer = subs::health_guide_feel_turn({
		question => 'the left one', conversation => 'c-off',
		pending => { context => 'my hand is itchy', ask => 'Which hand?' },
	});
	is($answer->{'skipped'}, 'off', 'an answer to a stored question is not read either');
	is(scalar @writes, 0, 'and still writes nothing');
	subs::setting_setter({ app => 'health', setting => 'guide_feel', device => 'all', value => 'on' });
};

subtest 'the rules stand down for the turn the parser read, and still work alone' => sub {
	@writes = ();
	$PARSER = sub {
		return { feelings => [ { feeling => 'headache', subtype => 'physical' } ], ask => '' };
	};
	my $read = subs::health_guide_feel_turn({ question => 'I have a headache today', conversation => 'c-hook' });
	ok($read->{'ok'}, 'the parser read the turn');
	my $rows = scalar @writes;
	my $hook = subs::health_guide_feel({ question => 'I have a headache today', conversation => 'c-hook' });
	is($hook->{'skipped'}, 'parser', 'the completed-turn hook leaves that turn to the parser');
	is(scalar @writes, $rows, 'and writes nothing itself');
	my $alone = subs::health_guide_feel({ question => 'I am exhausted', conversation => 'c-hook-alone' });
	ok($alone->{'ok'}, 'a turn the parser never read still reads with the rules');
	# The physical symptom read (HealthVocabulary) now really runs: the dead
	# defined-&subs:: guard hid it in a fresh worker (job 00001233), so a word
	# it knows may add its own row beside tired.
	ok((grep { $_ eq 'tired' } @{ $alone->{'feelings'} || [] }), 'as tired');
	is($writes[-1]{'source'}, 'guide', 'from the Guide');
};

subtest 'the wiring is the same parser, the stored follow-up and the help words' => sub {
	my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_health_app.pm');
	like($controller, qr/sub health_feel_parse_for_guide/, 'the window exposes its parser to the Guide');
	like($controller, qr/sub health_feel_merge_for_guide/, 'and its merge');
	like($controller, qr/return _health_feel_parse\(\$text, \$context\)/, 'the wrapper calls the one parser');

	my $route = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like($route, qr/guide_memory_pending_feel_take\(\$conversation\)/, 'the act route takes a stored follow-up');
	like($route, qr/health_guide_feel_turn\(\{/, 'and reads the turn before it answers');
	like($route, qr/action => \{ action => 'ask', text => \$ask \}/, 'the follow-up question is the reply');

	my $guide = read_file(root() . '/lib/JawnOS/Domain/Guide.pm');
	like($guide, qr/sub guide_memory_pending_feel_take/, 'the follow-up is per-conversation memory');
	like($guide, qr/\$memory->\{'pending_feel'\}/, 'stored beside the pending choice');

	my $topic = read_file(root() . '/perl/help/topics_apps.pl');
	like($topic, qr/reads those words with this window/, 'the help topic says the Guide reads like the window');
	like($topic, qr/same one short follow-up/, 'and asks the same one follow-up');
};

done_testing();

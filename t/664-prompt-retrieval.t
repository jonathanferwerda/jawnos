# tests-for: perl/help.pl lib/JawnOS/Domain/Guide.pm
# covers:    The Guide's question-scoped tool set and the widened confident fast
#           path. prompt_tool_set scores the live tools against the question and
#           hands actions_prompt only the ones that carry it, plus the verbs
#           every turn needs; a question with no content, or none that score,
#           keeps the full prompt, page rides only when the turn has a page, a
#           voice turn shares consult_coding, and a read-only question does
#           not carry a write tool it did not name. A bounded process cache
#           answers a repeated question. guide_turn_action_fast still needs the
#           learned score and margin, and now takes safe defaults for records,
#           recall, measure, history, person, place, media, find, lookup, task
#           and note; travel is never fast, and a write-intent word still sends
#           the question to the model.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

# ------------------------------------------------------------ the tool set
my %ALWAYS = map { $_ => 1 } qw(
	say ask done capabilities request_tool consult_coding program
);

my $cash = help::prompt_tool_set('how much cash do i have', 'guide', '');
ok($cash, 'a cash question narrows the tool list');
is($cash->{$_}, 1, "the cash set keeps $_") foreach sort keys %ALWAYS;
ok($cash->{'money'}, 'it keeps money');
ok(!$cash->{'weather'}, 'and drops an unrelated read');
ok(!$cash->{'play_music'}, 'and the media verb');

my $full = help::actions_prompt(undef, 0, '');
my $narrow = help::actions_prompt($cash, 0, '');
cmp_ok(length($narrow), '<', length($full), 'the scoped prompt is shorter than the full one');
cmp_ok(length($narrow), '<', length($full) * 0.8, 'and materially so');
like($narrow, qr/"action":"money"/, 'the scoped prompt offers money');
unlike($narrow, qr/"action":"weather"/, 'and does not offer weather');

# A voice turn keeps the always-on verbs, including the Coding consult.
my $voice = help::prompt_tool_set('how much cash do i have', 'voice', '');
ok($voice, 'a voice question still narrows');
ok($voice->{'program'}, 'voice keeps program');
ok($voice->{'consult_coding'}, 'voice shares consult_coding too');

# Music selects the media verb, not the ledger.
my $music = help::prompt_tool_set('play music', 'guide', '');
ok($music, 'a music question narrows');
ok($music->{'play_music'}, 'it keeps play_music');
ok(!$music->{'money'}, 'and drops money');
my $music_app = help::prompt_tool_set('play music', 'guide', 'music');
ok($music_app && $music_app->{'play_music'}, 'the same holds with the Music window open');

# Weather selects weather.
my $weather = help::prompt_tool_set("what's the weather tomorrow", 'guide', '');
ok($weather && $weather->{'weather'}, 'a weather question keeps weather');
ok(!$weather->{'money'}, 'and drops money');

# A broad or empty question keeps the full prompt.
is(help::prompt_tool_set('what can you do', 'guide', ''), undef,
	'a broad question keeps the full prompt');
is(help::prompt_tool_set('', 'guide', ''), undef,
	'an empty question keeps the full prompt');

# page rides only with a page.
my $no_page = help::prompt_tool_set('fill this page', 'guide', '', 0);
ok(!$no_page || !$no_page->{'page'}, 'page is not offered without a page');
my $with_page = help::prompt_tool_set('fill this page', 'guide', '', 1);
ok($with_page && $with_page->{'page'}, 'page is offered when the turn has one');

# The browser tool rides with a browser turn, even when the words alone
# would narrow elsewhere ("play episode 4" must not become play_music).
my $episode = help::prompt_tool_set('play episode 4', 'guide', '');
ok($episode && $episode->{'browser'}, 'an episode follow-up keeps the browser tool');
my $asked = help::prompt_tool_set('what is the weather tomorrow', 'guide', '', 0, 1);
ok($asked && $asked->{'browser'}, 'a browser turn keeps it when the caller says so');
my $plain = help::prompt_tool_set('what is the weather tomorrow', 'guide', '');
ok(!$plain || !$plain->{'browser'}, 'and a plain weather question does not force it in');

# A read-only question never carries a write tool it did not name.
my $photos = help::prompt_tool_set('how many photos', 'guide', '');
ok($photos, 'a photos question narrows');
ok(!$photos->{'create'} && !$photos->{'delete'} && !$photos->{'remind'},
	'a read-only question carries no unnamed write tool');
my $create = help::prompt_tool_set('create an appointment for lunch', 'guide', '');
ok($create && $create->{'create'}, 'a write question keeps the write tool it names');

# "start an appointment" is create's own verb even though the tool is not
# named. A write-intent word keeps create in the narrowed set instead of
# leaving the model with only read tools (which made it answer with help).
ok(subs::_guide_write_intent('start an appointment for brian coulbeck jan 14 at 3pm'),
	'"start an appointment" is read as a write intent');
my $start = help::prompt_tool_set('start an appointment for brian coulbeck jan 14 at 3pm', 'guide', '');
ok(!$start || $start->{'create'}, 'and the narrowed prompt still offers create');
my $book = help::prompt_tool_set('book a dental appointment on friday', 'guide', '');
ok(!$book || $book->{'create'}, 'the same holds for "book"');

# The cache answers the same question the same way.
my $again = help::prompt_tool_set('how much cash do i have', 'guide', '');
is_deeply($again, $cash, 'a repeated question is answered from the cache');

# ------------------------------------------------------------ the fast path
subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_action_fast update_database
);
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'prompt-retrieval-test' });
subs::update_database({});

sub reset_turns { subs::db_query('delete from guide_turn') }
sub add_turn {
	my (%over) = @_;
	return subs::guide_turn_open({
		surface => 'act', path => 'model', timestamp => 1800000000000,
		%over,
	});
}

my @cases = (
	[ 'how much cash do i have', 'money', { mode => 'balance', account => 'cash' } ],
	[ 'when did i last see Alex Morgan', 'history',
		{ query => 'alex morgan', which => 'last', kind => 'person' } ],
	[ "what's Alex Morgan's phone number", 'person',
		{ query => 'alex morgan', field => 'phone' } ],
	[ 'where did i go yesterday', 'place', { mode => 'day', period => 'yesterday' } ],
	[ 'how many photos from the trip', 'media', { mode => 'count', query => 'the trip' } ],
	[ 'how many steps this week', 'measure', { measure => 'steps', period => 'week' } ],
	[ 'who have i seen this week', 'recall', { mode => 'people', period => 'this week' } ],
	[ 'show my appointment log', 'records',
		{ kind => 'appointment', sort => 'newest', limit => '20' } ],
	[ 'find my car keys', 'find', { query => 'my car keys' } ],
	[ 'what is my address', 'lookup', { query => 'address' } ],
	[ 'what is due today', 'task', { mode => 'due' } ],
	[ 'read my last note', 'note', { last => 1 } ],
);

foreach my $case ( @cases ) {
	my ($question, $action, $params) = @{$case};
	reset_turns();
	add_turn(question => $question, action => $action, verdict => 1);
	my $fast = subs::guide_turn_action_fast({ question => $question });
	ok($fast, "$question takes the fast path");
	is($fast && $fast->{'action'}, $action, "$question runs $action");
	is_deeply($fast && $fast->{'params'}, $params, "$question carries its safe params");
	cmp_ok($fast && $fast->{'score'}, '>=', 0.75, "$question clears the score guard");
	cmp_ok($fast && $fast->{'margin'}, '>=', 0.25, "$question clears the margin guard");
}

# Travel is never fast; a write-intent word still goes to the model; a thin
# match stays with the model; and no learned turn means no fast path.
reset_turns();
add_turn(question => 'how far did i drive today', action => 'travel', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'how far did i drive today' }), undef,
	'a travel question is never fast');

reset_turns();
add_turn(question => 'what is due today', action => 'task', verdict => 1);
is(subs::guide_turn_action_fast({ question => 'what is due today and add milk' }), undef,
	'a write-intent word still sends the question to the model');

reset_turns();
add_turn(
	question => 'how much money do i have available in my chequing account for the car repair',
	action => 'money', verdict => 1,
);
is(subs::guide_turn_action_fast({ question => 'money' }), undef,
	'a thin match stays with the model');

reset_turns();
is(subs::guide_turn_action_fast({ question => 'where did i go yesterday' }), undef,
	'no learned turn means no fast path');

done_testing();

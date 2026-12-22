# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part28.pm perl/help/topics_apps.pl perl/help/topics_people.pl perl/help/topics_functions.pl perl/help/topics_mail.pl perl/help/topics_configure.pl perl/help/topics_features.pl
# covers:    A spoken request is funnelled to one help topic before the Guide is
#           asked, so the prompt carries one app's help instead of every app's.
#           The deterministic matcher must not match a short app name inside a
#           longer word, a weak match goes to the tiny router agent, the scoped
#           verb set is smaller than the full Guide vocabulary, and a help topic
#           may declare aliases ("calendar" for appointments) that the catalog
#           carries into the match, house slang rides those aliases, and a
#           bounded edit-distance fallback corrects a misspelled token only
#           after exact and prefix matching miss. "me" reads
#           as Jonathan Ferwerda when the house has no my_name row. Weather is
#           the first resolver that answers without a model at all. The person
#           resolver answers who/contact/relationship/birthday questions from the
#           same name lookup, and leaves history its "when did I last see" turn.
#           The place resolver answers where am I, where did I go in a period,
#           and which place I visit most from the fixes and measured places. The
#           note and task resolvers read the Notes rows and the task lists
#           without a model, honouring deletion and app visibility and stating
#           the open/due rules they use. The agenda resolver reads a day or week
#           of appointments, groups a week by local day, and names the next one.
#           The measure resolver reads the person's own readings: the last
#           weigh-in, the weight trend, steps in a day or week, the step goal,
#           what was measured today, a named measure's latest value and last
#           night's sleep, leaving a shape with no reading to the Guide.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use Time::Piece;
use Time::Local qw(timelocal);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';

# A throwaway database holds only what the identity and measure paths read.
my $dbfile = "$JawnOSTest::SANDBOX/voice-funnel-unit.sqlite";
unlink $dbfile if -e $dbfile;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table people (app text, name text, status text)');
$db->query('create table settings (app text, setting text, value text, device text, server_time text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query("insert into people (app, name, status) values ('jon_ferwerda', 'Jonathan Ferwerda', 'active')");
$db->query("insert into people (app, name, status) values ('jon_ferwerda', 'Jonathan Ferwerda', 'active')");
$db->query("insert into people (app, name, status) values ('alex_morgan', 'Alex Morgan', 'active')");
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
$subs::sync_table_cache = undef;
# These fixtures are pinned to UTC; the house-zone day boundary is covered by
# t/601-day-boundary-zone.t. Load Clock first so its own definition cannot
# replace this stub when the loader reaches it.
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

# ------------------------------------------------------------ the matcher
my @weather = &subs::voice_funnel_match("what's the weather tomorrow");
ok(@weather, 'weather words produce candidates');
is($weather[0]->{'id'}, 'weather', 'the weather topic wins a weather question');
cmp_ok($weather[0]->{'score'}, '>=', 40, 'a clear app word scores well');

my @market = &subs::voice_funnel_match('add milk to the shopping list');
ok(@market, 'shopping words produce candidates');
is($market[0]->{'id'}, 'market', 'the shopping list is Market');

my @spend = &subs::voice_funnel_match('how much did i spend this month');
ok(!(grep { $_->{'id'} eq 'pen' && $_->{'score'} > 20 } @spend),
	'a short app name is not matched inside a longer word');

my @weight = &subs::voice_funnel_match('what do i weigh');
ok(@weight, 'a weight question produces candidates');
is($weight[0]->{'id'}, 'measures', 'the measures page is the best deterministic match');

# ------------------------------------------------------------ the scope
my $scope = &subs::voice_funnel_scope("what's the weather tomorrow");
ok($scope->{'ok'}, 'a clear question gets a scope');
is($scope->{'id'}, 'weather', 'the scope names the weather topic');
like($scope->{'briefing'}, qr/Title: Weather/, 'the scoped prompt carries the weather help');
ok($scope->{'verbs'}->{'where_when'}, 'the weather scope may read a place');
ok(!($scope->{'verbs'}->{'create'}), 'the weather scope is not offered the appointment verbs');
ok(!($scope->{'verbs'}->{'agenda'}), 'the weather scope is not offered the agenda verb');
	# Eleven is the core nine plus where_when and weather's own now action
	# (v0.1.4390). The guard is against a scope ballooning, not at exactly ten.
	cmp_ok(scalar(keys %{ $scope->{'verbs'} }), '<=', 11, 'the scoped verb set stays small');

my $appt_verbs = &subs::voice_funnel_verbs({ app => 'appointments' }, 'appointments');
ok($appt_verbs->{'agenda'}, 'the appointment topic may choose agenda');
my $clock_verbs = &subs::voice_funnel_verbs({ app => 'clock' }, 'clock');
ok($clock_verbs->{'agenda'}, 'the clock topic may choose agenda');

my $market_scope = &subs::voice_funnel_scope('add milk to the shopping list');
ok($market_scope->{'ok'}, 'the shopping list gets a scope');
is($market_scope->{'id'}, 'market', 'the scope names Market');
like($market_scope->{'briefing'}, qr/Title: Market/, 'the Market help is the prompt context');

# A help topic may declare the words people use for it; the catalog carries
# them, so the lexical matcher and the semantic head both see "calendar" for
# the appointments page.
{
	my ($appt) = grep { ($_->{'id'} // '') eq 'appointments' } @{ &subs::voice_funnel_catalog() };
	ok($appt, 'the appointments topic is in the catalog');
	ok((grep { $_ eq 'calendar' } @{ $appt->{'aliases'} || [] }),
		'and carries its declared calendar alias');
}

# ------------------------------------------------------------ slang and typos
# House slang lives on the topic's aliases, so the same words the semantic head
# sees also reach the lexical matcher.
my %slang = (
	'damage'         => 'budget',
	'brass'          => 'budget',
	'skint'          => 'budget',
	'cost'           => 'budget',
	'bill'           => 'budget',
	'spent'          => 'budget',
	'run me through' => 'appointments',
	'lowdown'        => 'appointments',
	'dentist thing'  => 'appointments',
	'schedule'       => 'appointments',
	'telly'          => 'video',
	'box'            => 'video',
	'tunes'          => 'music',
	'bangers'        => 'music',
	'kill the music' => 'music',
	'messages'       => 'email',
	'mail'           => 'email',
	'to-dos'         => 'tasks',
	'chores'         => 'tasks',
	'translate'      => 'translation',
);
foreach my $q (sort keys %slang) {
	my @c = &subs::voice_funnel_match($q);
	is($c[0]{'id'} // '', $slang{$q}, "slang '$q' routes to $slang{$q}");
}

# A bounded typo fallback corrects one token toward the app, title or alias
# words, but only after the exact and prefix passes miss. It should reach every
# word on the hard set without a model or an index.
my %typo = (
	'calender'  => 'appointments',
	'apointmnt' => 'appointments',
	'volumne'   => 'sound',
	'weathr'    => 'weather',
	'picutres'  => 'gallery',
	'mesages'   => 'email',
	'tsks'      => 'tasks',
	'trnslate'  => 'translation',
	'wrhouse'   => 'warehouse',
	'mesure'    => 'measures',
	'notse'     => 'notes',
	'plai'      => 'music',
);
foreach my $q (sort keys %typo) {
	my @c = &subs::voice_funnel_match($q);
	is($c[0]{'id'} // '', $typo{$q}, "typo '$q' routes to $typo{$q}");
}

# A corrected typo is a candidate at all only because of the fallback, so it
# is strong enough for a scope (12) rather than left to the router.
my $typo_scope = &subs::voice_funnel_scope('calender');
ok($typo_scope->{'ok'}, 'a corrected typo gets a scope without a model');
is($typo_scope->{'id'}, 'appointments', 'the typo scope names appointments');

# The fallback is not a replacement: a short word never reaches a longer name,
# and a real alias still outranks a corrected one.
my @short = &subs::voice_funnel_match('tsk');
ok(!(grep { ($_->{'id'} // '') eq 'tasks' && $_->{'score'} >= 12 } @short),
	'a three-letter token does not fuzzy-match tasks');
my @car = &subs::voice_funnel_match('car');
ok(!(grep { ($_->{'id'} // '') eq 'cards' && $_->{'score'} >= 12 } @car),
	'a short word is not fuzzy-matched inside a longer name');
my @exact = &subs::voice_funnel_match('messages');
my @near = &subs::voice_funnel_match('mesages');
is($exact[0]{'id'} // '', 'email', 'the exact alias messages names email');
cmp_ok($exact[0]{'score'}, '>', $near[0]{'score'},
	'an exact alias outscores the same word misspelled');
my @mixed = &subs::voice_funnel_match('tunes calender');
is($mixed[0]{'id'} // '', 'music', 'an exact alias beats another app\'s corrected typo');

# ------------------------------------------------------------ the router agent
# The real router is one model call; here it is a stub so the test is offline
# and proves only the contract: a tiny catalogue in, one topic id out.
&subs::preload('json_from_model');
&subs::preload('evaluation_model_call_role');
local *subs::evaluation_model_call_role = sub {
	return ('{"id":"market","confidence":0.91}', undef);
};
my $routed = &subs::voice_funnel_router('add milk to the list', 'test-router');
ok($routed->{'ok'}, 'the router returns a scope');
is($routed->{'id'}, 'market', 'the router picked the topic it answered');
is($routed->{'why'}, 'router', 'the scope records how it was chosen');

# ------------------------------------------------------------ identity
my $identity = &subs::voice_funnel_identity();
is($identity->{'app'}, 'jon_ferwerda', 'the self person is jon_ferwerda');
is($identity->{'name'}, 'Jonathan Ferwerda', 'the display name is read from people');
ok((grep { $_ eq 'jon' } @{ $identity->{'aliases'} || [] }), 'both Jon and Jonathan answer for the person');
is(&subs::voice_funnel_self_app(), 'jon_ferwerda', 'the measure fallback can name the self app');
like(&subs::voice_funnel_identity_prompt(), qr/Jonathan Ferwerda/,
	'the Guide prompt names the person');

ok(&subs::voice_funnel_enabled(), 'the funnel is on by default');
{
	local *subs::setting_grabber = sub { return 'off' };
	ok(!&subs::voice_funnel_enabled(), 'the voice_funnel setting can turn it off');
}

my $block = &subs::voice_funnel_prompt_block($scope);
like($block, qr/MATCHED HELP TOPIC: Weather/, 'the prompt block names the matched topic');
like($block, qr/Jonathan Ferwerda/, 'the prompt block carries the person');

# ------------------------------------------------------------ weather fast path
my $key = &subs::weather_day_key(&subs::rightNow() + 86400000);
local *subs::signatorial_designer = sub { return 'test-device' };
local *subs::weather_device_fix = sub { return { lat => 42.97, lon => -82.40 } };
local *subs::weather_fetch = sub {
	return {
		current => { temperature => 4, feels_like => 1, condition => 'Cloudy', wind_speed => 12 },
		daily => [ { date => $key, high => 6, low => -1, condition => 'Light rain', precip_prob => 70 } ],
		hourly => [],
	};
};
my $answer = &subs::voice_funnel_weather_answer('tomorrow', 'now', 'what is the weather tomorrow');
ok($answer && $answer->{'handled'}, 'weather is answered without a Guide model');
like($answer->{'speech'}, qr/Tomorrow/, 'the answer names tomorrow');
like($answer->{'speech'}, qr/high 6/, 'the answer carries the high');

# ------------------------------------------------------------ person fast path
# The person resolver reads the same name resolver as the Guide and the person
# app's own settings, so a spoken "who is", contact, relationship or birthday
# question needs no model. It claims only its own shapes; history keeps
# "when did I last see <name>".
{
	my $target = { ok => 1, target => { app => 'alex_morgan', name => 'Alex Morgan' } };
	local *subs::guide_resolve_target = sub { return $target };
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::format_name = sub { return 'Alex Morgan' };
	local *subs::person_relationship_value = sub { return 'friend' };
	local *subs::relationship_label = sub { return 'Friend' };
	local *subs::saved_birthday_ms = sub { return 1709500000000 };
	local *subs::contact_lines = sub {
		my ($kind) = @_;
		return $kind eq 'phone'
			? { alex_morgan => [ { value => '555-0100', primary => 1 } ] }
			: { alex_morgan => [ { value => 'test@example.test', primary => 1 } ] };
	};
	my $who = &subs::voice_funnel_person_answer('who is alex morgan', { chip_id => 'watch-test' });
	ok($who && $who->{'handled'}, 'a who question is answered without a model');
	is($who->{'kind'}, 'person', 'the person answer is kind person');
	is($who->{'app'}, 'alex_morgan', 'the answer names the person app');
	like($who->{'speech'}, qr/Alex Morgan is a friend/, 'who names the relationship');
	like($who->{'speech'}, qr/555-0100/, 'who carries the saved phone');
	like($who->{'speech'}, qr/test\@example\.test/, 'who carries the saved email');

	my $phone = &subs::voice_funnel_person_answer("what's alex morgan's phone number");
	ok($phone && $phone->{'handled'}, 'a phone question is answered');
	like($phone->{'speech'}, qr/555-0100/, 'the primary phone line is spoken');

	my $email = &subs::voice_funnel_person_answer("what is alex morgan's email");
	ok($email && $email->{'handled'}, 'an email question is answered');
	like($email->{'speech'}, qr/test\@example\.test/, 'the primary email line is spoken');

	my $rel = &subs::voice_funnel_person_answer('how do i know alex morgan');
	ok($rel && $rel->{'handled'}, 'a relationship question is answered');
	like($rel->{'speech'}, qr/as a friend/, 'the relationship word is spoken');

	my $bday = &subs::voice_funnel_person_answer("when is alex morgan's birthday");
	ok($bday && $bday->{'handled'}, 'a birthday question is answered');
	like($bday->{'speech'}, qr/birthday is /, 'the birthday is spoken');

	ok(!&subs::voice_funnel_person_answer('when did i last see alex morgan'),
		'history keeps its when-did-i-see turn');
	ok(!&subs::voice_funnel_person_answer("what's the weather tomorrow"),
		'weather is not a person question');
	ok(!&subs::voice_funnel_person_answer('add milk to the shopping list'),
		'a non-person request is not claimed');

	$target = { ok => 0, reason => 'ambiguous', candidates => [] };
	ok(!&subs::voice_funnel_person_answer('who is alex'),
		'an ambiguous name is left to the Guide');
	$target = { ok => 1, target => { app => 'alex_morgan', name => 'Alex Morgan' } };

	local *Manager::help_app_visible = sub { return 0 };
	ok(!&subs::voice_funnel_person_answer('who is alex morgan'),
		'a hidden person is left to the Guide');
}

# The fast path reaches the person resolver before the history resolver.
{
	local *subs::voice_funnel_person_answer = sub { return { handled => 1, kind => 'person', speech => 'Person.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after person claimed the turn' };
	my $fast_person = &subs::voice_funnel_fast('who is alex morgan');
	is($fast_person->{'kind'}, 'person', 'the fast path tries person before history');
}

# ------------------------------------------------------------ place fast path
# The place resolver answers "where am I" from the newest fix and the nearest
# measured place, "where did I go" from the continent fixes in one period, and
# "which place do I visit most" from the past stop appointments. Hidden places
# are not named, and a shape another resolver owns is left alone.
sub FakeQuery::hashes { return $_[0]->{'rows'} }
{
	require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";
	local *Manager::help_where = sub {
		return { found => 1, place => 'Demo City', place_km => '0.045', at => 'Tuesday, December 02 2026 at 3:40PM' };
	};
	local *Manager::help_app_visible = sub { return 1 };
	my $here = &subs::voice_funnel_place_answer('where am i', { chip_id => 'watch-test' });
	ok($here && $here->{'handled'}, 'where am i is answered without a model');
	is($here->{'kind'}, 'place', 'the place answer is kind place');
	like($here->{'speech'}, qr/Demo City/, 'the nearest place is spoken');
	like($here->{'speech'}, qr/50 metres/, 'the distance is spoken');

	local *Manager::help_where = sub { return { found => 0 } };
	ok(!&subs::voice_funnel_place_answer('where am i', { chip_id => 'watch-test' }),
		'no place fix leaves the turn to the Guide');
}

# The day and most-visited answers read the house's own fixes and rows, so the
# database is stubbed with only the fixtures each shape needs.
{
	my $now = &subs::rightNow();
	my ($today_begin) = &subs::period_bounds('day', $now);
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) {
			$rows = [ { app => 'demo_city' }, { app => 'test_park' }, { app => 'hidden_place' } ];
		}
		elsif ($sql =~ /from continent/) {
			$rows = (($args[0] // -1) == $today_begin) ? [
				{ app => 'demo_city',    latitude => '42.9700', longitude => '-82.4000', timestamp => $today_begin + 2000 },
				{ app => 'demo_city',    latitude => '42.9700', longitude => '-82.4001', timestamp => $today_begin + 3000 },
				{ app => 'test_park',    latitude => '42.9800', longitude => '-82.4100', timestamp => $today_begin + 4000 },
				{ app => 'walk',         latitude => '42.9750', longitude => '-82.4050', timestamp => $today_begin + 5000 },
				{ app => 'hidden_place', latitude => '42.9900', longitude => '-82.4200', timestamp => $today_begin + 6000 },
			] : [];
		}
		elsif ($sql =~ /from appointments/) {
			$rows = [
				(map { { app => 'demo_city', type => 'stop', timestamp => '1600000000000', uuid => 'd' . $_ } } 1 .. 3),
				{ app => 'test_park', type => 'stop', timestamp => '1600000000001', uuid => 't1' },
				(map { { app => 'hidden_place', type => 'stop', timestamp => '1600000000002', uuid => 'h' . $_ } } 1 .. 9),
				(map { { app => 'walk', type => 'stop', timestamp => '1600000000003', uuid => 'w' . $_ } } 1 .. 12),
			];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	local *Manager::help_app_visible = sub { return ($_[0] // '') ne 'hidden_place' };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };

	my $day = &subs::voice_funnel_place_answer('where did i go today', { chip_id => 'watch-test' });
	ok($day && $day->{'handled'}, 'where did i go today is answered');
	like($day->{'speech'}, qr/Today you went to/, 'the day answer names the period');
	like($day->{'speech'}, qr/Demo City/, 'a place from today is named');
	like($day->{'speech'}, qr/Test Park/, 'the other place is named');
	unlike($day->{'speech'}, qr/\bWalk\b/, 'the walk track is not a place');
	unlike($day->{'speech'}, qr/Hidden Place/, 'a hidden place is not named');

	ok(!&subs::voice_funnel_place_answer('where did i go yesterday', { chip_id => 'watch-test' }),
		'a period with no fixes leaves the turn to the Guide');

	my $most = &subs::voice_funnel_place_answer('which place do i visit most', { chip_id => 'watch-test' });
	ok($most && $most->{'handled'}, 'the most-visited place is answered');
	like($most->{'speech'}, qr/Demo City/, 'the most-visited measured place is named');
	like($most->{'speech'}, qr/3 visits/, 'the visit count is spoken');
	unlike($most->{'speech'}, qr/Hidden Place/, 'a hidden place is not named');
	unlike($most->{'speech'}, qr/\bWalk\b/, 'a non-place track is not named');
}

# A tie for the most visits has no single answer; the Guide keeps its turn.
{
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = $sql =~ /from settings/
			? [ { app => 'demo_city' }, { app => 'test_park' } ]
			: [ (map { { app => 'demo_city', type => 'stop', timestamp => '1', uuid => 'd' . $_ } } 1 .. 2),
			    (map { { app => 'test_park', type => 'stop', timestamp => '2', uuid => 't' . $_ } } 1 .. 2) ];
		return bless { rows => $rows }, 'FakeQuery';
	};
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	ok(!&subs::voice_funnel_place_answer('which place do i visit most', { chip_id => 'watch-test' }),
		'a tied count is left to the Guide');
}

# Shapes another resolver owns are not place questions.
ok(!&subs::voice_funnel_place_answer("what's the weather tomorrow"), 'weather is not a place question');
ok(!&subs::voice_funnel_place_answer('add milk to the shopping list'), 'a non-place request is not claimed');
ok(!&subs::voice_funnel_place_answer("what's alex morgan's phone number"), 'a person question is not claimed');
ok(!&subs::voice_funnel_place_answer('when did i last see alex morgan'), 'history keeps its when-did-i-see turn');

# The fast path reaches the place resolver before the history resolver.
{
	local *subs::voice_funnel_person_answer = sub { return undef };
	local *subs::voice_funnel_place_answer = sub { return { handled => 1, kind => 'place', speech => 'Place.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after place claimed the turn' };
	my $fast_place = &subs::voice_funnel_fast('where am i');
	is($fast_place->{'kind'}, 'place', 'the fast path tries place before history');
}

# ------------------------------------------------------------ note fast path
# The note resolver reads the rows the Notes app lists: newest first, the
# tombstoned rows skipped in the query, a hidden Notes app left to the Guide.
my $note_now = &subs::rightNow();
my ($today_begin) = &subs::period_bounds('day', $note_now);
my ($yday_begin) = &subs::period_bounds('day', $note_now - 86400000);
my @note_rows = (
	[ 'n1', $today_begin + 60000, 'Roof quote from email_test: replace the shingles.', '', 'notes' ],
	[ 'n2', $today_begin + 50000, 'The roof gutters need cleaning.', '', 'notes' ],
	[ 'n3', $yday_begin + 3600000, 'Roof inspection notes from yesterday.', '', 'notes' ],
	[ 'n4', $today_begin + 40000, 'Buy milk.', '', 'notes' ],
	[ 'n5', $today_begin + 30000, 'Roof secret.', 'deleting', 'notes' ],
	[ 'n6', $today_begin + 20000, 'The proof is in the reading.', '', 'notes' ],
	[ 'n7', $today_begin + 10000, 'Roof plan for the hidden app.', '', 'hidden_app' ],
);
$db->query('delete from notes');
foreach my $row (@note_rows) {
	$db->query("insert into notes (uuid, timestamp, app, text, ost) values (?, ?, ?, ?, ?)", $row->[0], $row->[1], $row->[4], $row->[2], $row->[3]);
}
{
	local *Manager::help_app_visible = sub { return ($_[0] // '') ne 'hidden_app' };
	my $about = &subs::voice_funnel_note_answer('what did i note about the roof', { chip_id => 'watch-test' });
	ok($about && $about->{'handled'}, 'what did i note about the roof is answered without a model');
	is($about->{'kind'}, 'note', 'the note answer is kind note');
	like($about->{'speech'}, qr/3 notes about the roof/, 'the count is spoken when more than one matches');
	like($about->{'speech'}, qr/replace the shingles/, 'the newest matching note is spoken');
	unlike($about->{'speech'}, qr/Roof secret/, 'a tombstoned note is not read');
	unlike($about->{'speech'}, qr/plan for the hidden app/, 'a hidden app\'s note is not read');
	unlike($about->{'speech'}, qr/proof/, 'a match is whole-word, not a word inside another');

	my $last = &subs::voice_funnel_note_answer('read my last note', { chip_id => 'watch-test' });
	ok($last && $last->{'handled'}, 'read my last note is answered');
	like($last->{'speech'}, qr/your last note .* replace the shingles/i, 'the newest note is read');

	my $yday = &subs::voice_funnel_note_answer('what did i write yesterday', { chip_id => 'watch-test' });
	ok($yday && $yday->{'handled'}, 'what did i write yesterday is answered');
	like($yday->{'speech'}, qr/from yesterday/, 'the period is named');
	like($yday->{'speech'}, qr/inspection notes/, 'that day\'s newest note is read');

	ok(!&subs::voice_funnel_note_answer('what did i note about the submarine'),
		'no matching note leaves the turn to the Guide');
	ok(!&subs::voice_funnel_note_answer('what are my open tasks'),
		'a task question is not a note question');

	local *Manager::help_app_visible = sub { my $a = $_[0] // ''; return $a ne 'notes' && $a ne 'hidden_app'; };
	ok(!&subs::voice_funnel_note_answer('what did i note about the roof'),
		'a hidden Notes app is left to the Guide');
}

# ------------------------------------------------------------ task fast path
# "Open" is the app's own Open filter: not ticked done, with an expired task
# excluded (and a recurring task whose renewal elapsed open again). "Due today"
# is the task's own renewal falling on today's local day.
my $task_now = &subs::rightNow();
my ($day_begin) = &subs::period_bounds('day', $task_now);
my %task_json = (
	email_test => encode_json([
		{ uuid => 'e1', task => 'take_out_garbage', completed => 'off', renew_freq => 0 },
		{ uuid => 'e2', task => 'water_plants', completed => 'on', renew_freq => 0 },
		{ uuid => 'e3', task => 'clean_gutters', completed => 'off', renew_freq => 86400000, last_completed => $day_begin - 86400000 + 3600000 },
		{ uuid => 'e4', task => 'old_chore', completed => 'off', expired => 1, renew_freq => 0 },
		{ uuid => 'e5', task => 'pay_rent', completed => 'on', renew_freq => 86400000, last_completed => $day_begin - 3 * 86400000 },
	]),
	demo_home => encode_json([
		{ uuid => 'h1', task => 'sweep_floor', completed => 'off', renew_freq => 0 },
		{ uuid => 'h2', task => 'mow_lawn', completed => 'on', renew_freq => 86400000, last_completed => $task_now - 2 * 86400000 },
	]),
	hidden_app => encode_json([
		{ uuid => 'x1', task => 'secret_task', completed => 'off', renew_freq => 0 },
	]),
	empty_app => '[]',
);
$db->query('delete from settings where setting = ?', 'tasks');
foreach my $app (sort keys %task_json) {
	$db->query("insert into settings (app, setting, value, device, server_time) values (?, 'tasks', ?, '', '')", $app, $task_json{$app});
}
{
	local *Manager::help_app_visible = sub { return ($_[0] // '') ne 'hidden_app' };
	local *subs::setting_grabber = sub { my ($s) = @_; return $task_json{ $s->{'app'} } // '' };
	local *subs::task_expiry_scan = sub { return $_[1] };
	local *subs::task_renewal_anchor = sub { return 0 + ($_[0] || 0) };

	my $open = &subs::voice_funnel_task_answer('what are my open tasks', { chip_id => 'watch-test' });
	ok($open && $open->{'handled'}, 'open tasks are answered without a model');
	is($open->{'kind'}, 'task', 'the task answer is kind task');
	like($open->{'speech'}, qr/5 open tasks/, 'every visible list is read');
	like($open->{'speech'}, qr/Take Out Garbage/, 'an unticked task is open');
	like($open->{'speech'}, qr/Mow Lawn/, 'a recurring task past its renewal is open again');
	unlike($open->{'speech'}, qr/Water Plants/, 'a ticked task is not open');
	unlike($open->{'speech'}, qr/Old Chore/, 'an expired task is not open');
	unlike($open->{'speech'}, qr/Secret Task/, 'a hidden app\'s list is not read');

	my $scoped = &subs::voice_funnel_task_answer('what are my open tasks for email test', { chip_id => 'watch-test' });
	ok($scoped && $scoped->{'handled'}, 'a named task list is answered');
	like($scoped->{'speech'}, qr/3 open tasks for Email Test/, 'only the named list is read');
	unlike($scoped->{'speech'}, qr/Sweep Floor/, 'another app\'s task is not named');

	my $due = &subs::voice_funnel_task_answer("what's due today", { chip_id => 'watch-test' });
	ok($due && $due->{'handled'}, 'what is due today is answered');
	like($due->{'speech'}, qr/one task is due today: Clean Gutters/i, 'the renewal due today is named');
	unlike($due->{'speech'}, qr/Pay Rent/, 'a task whose renewal is not today is not named');

	my $scoped_due = &subs::voice_funnel_task_answer("what's due today for email test", { chip_id => 'watch-test' });
	ok($scoped_due && $scoped_due->{'handled'}, 'a named list can answer due today');
	like($scoped_due->{'speech'}, qr/Email Test has one task due today/, 'the named list scopes the due answer');

	ok(!&subs::voice_funnel_task_answer('what are my open tasks for hidden app'),
		'a hidden list is left to the Guide');
	ok(!&subs::voice_funnel_task_answer("what's due tomorrow"),
		'a period this resolver does not read is left to the Guide');
	ok(!&subs::voice_funnel_task_answer('what did i note about the roof'),
		'a note question is not a task question');
}

# ------------------------------------------------------------ agenda fast path
# The agenda reads the appointments in a day or week, or the next one, and
# groups a week by local day. A hidden app and a private appointment are not
# named; the private rows appear only while the private grant is open.
my $agenda_now = timelocal(0, 0, 15, 2, 11, 2026) * 1000; # Wednesday, December 2 2026, 3pm
{
	local *subs::rightNow = sub { return $agenda_now };
	my ($today_begin, $today_end) = &subs::period_bounds('day', $agenda_now);
	my ($tomorrow_begin, $tomorrow_end) = &subs::period_bounds('day', $agenda_now + 86400000);
	my ($week_begin, $week_end) = &subs::period_bounds('week', $agenda_now);
	my @today_rows = (
		{ uuid => 'a1', app => 'email_test', type => 'start', timestamp => $today_begin + 9 * 3600000, notes => 'Dentist visit' },
		{ uuid => 'a2', app => 'hidden_app', type => 'start', timestamp => $today_begin + 10 * 3600000, notes => 'Hidden event' },
		{ uuid => 'p1', app => 'email_test', type => 'start', timestamp => $today_begin + 11 * 3600000, notes => 'Private event' },
		{ uuid => 'a3', app => 'demo_team', type => 'start', timestamp => $today_begin + 15 * 3600000, notes => '' },
		{ uuid => 's1', app => 'email_test', type => 'stop', timestamp => $today_begin + 13 * 3600000, notes => 'Session stop' },
		{ uuid => 'f1', app => 'email_test', type => 'invoice', timestamp => $today_begin + 12 * 3600000, notes => 'Invoice 1042' },
		{ uuid => 'f2', app => 'email_test', type => 'image', timestamp => $today_begin + 14 * 3600000, notes => 'Roof photo' },
		{ uuid => 'u1', app => 'email_test', type => 'usual', timestamp => $today_begin + 16 * 3600000, notes => 'Usual check-in' },
	);
	my @tomorrow_rows = (
		{ uuid => 'h2', app => 'hidden_app', type => 'start', timestamp => $tomorrow_begin + 3600000, notes => 'Hidden future' },
		{ uuid => 'p2', app => 'email_test', type => 'start', timestamp => $tomorrow_begin + 13 * 3600000, notes => 'Private future' },
		{ uuid => 'a4', app => 'demo_team', type => 'start', timestamp => $tomorrow_begin + 14 * 3600000, notes => 'Team sync' },
		{ uuid => 'm1', app => 'measures', type => 'measure', timestamp => $tomorrow_begin + 17 * 3600000, notes => 'Weight' },
		{ uuid => 'f3', app => 'email_test', type => 'invoice', timestamp => $tomorrow_begin + 2 * 3600000, notes => 'Invoice 1043' },
		{ uuid => 'f4', app => 'email_test', type => 'image', timestamp => $tomorrow_begin + 3 * 3600000, notes => 'Roof photo future' },
	);
	my $week_opener = { uuid => 'w1', app => 'week_app', type => 'start', timestamp => $week_begin + 3600000, notes => 'Week opener' };
	my $week_second = { uuid => 'w2', app => 'week_app', type => 'start', timestamp => $week_begin + 25 * 3600000, notes => 'Week second' };
	my %window = (
		"$today_begin:$today_end" => \@today_rows,
		"$tomorrow_begin:$tomorrow_end" => \@tomorrow_rows,
		"$week_begin:$week_end" => [ $today_rows[0], $today_rows[3], $tomorrow_rows[2], $week_opener, $week_second, $today_rows[5], $today_rows[6] ],
	);
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		my $rows = [];
		if ($sql =~ /from appointments/) {
			my @bounds = grep { defined $_ && $_ =~ /^\d+$/ } @args;
			my @all;
			if (@bounds >= 2) { @all = @{ $window{"$bounds[0]:$bounds[1]"} || [] }; }
			else { @all = map { @{$_} } values %window; }
			# The types the resolver bound: a start, stop, record or command by
			# default, or whatever set the house chose. A bill or a picture is
			# only ever read when it is bound.
			my %event = map { $_ => 1 } grep { defined $_ && $_ !~ /^\d+$/ } @args;
			my @visible_type = grep { $event{$_->{'type'} // ''} } @all;
			if (@bounds >= 2) {
				$rows = [ sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @visible_type ];
			}
			else {
				my $after = $bounds[0] // 0;
				$rows = [ sort { $a->{'timestamp'} <=> $b->{'timestamp'} }
					grep { $_->{'timestamp'} >= $after } @visible_type ];
			}
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	local *Manager::help_app_visible = sub { return ($_[0] // '') ne 'hidden_app' };
	local *subs::appointment_private_now = sub { return (($_[0]->{'uuid'} // '') =~ /^p/) ? 1 : 0 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::format_name = sub {
		my $app = $_[0] // '';
		$app =~ s/_/ /g;
		return join ' ', map { ucfirst } split / /, $app;
	};

	my $today = &subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
	ok($today && $today->{'handled'}, 'what is on today is answered without a model');
	is($today->{'kind'}, 'agenda', 'the agenda answer is kind agenda');
	like($today->{'speech'}, qr/Today you have 3 appointments/, 'the day count is spoken');
	like($today->{'speech'}, qr/Dentist visit at 9am/, 'the named entry and its clock time are spoken');
	like($today->{'speech'}, qr/Session stop at 1pm/, 'a stop event is included');
	like($today->{'speech'}, qr/Demo Team at 3pm/, 'an entry with no note is named by its app');
	unlike($today->{'speech'}, qr/Invoice 1042|Roof photo/, 'an invoice and a picture are not events');
	unlike($today->{'speech'}, qr/Hidden event/, 'a hidden app\'s appointment is not named');
	unlike($today->{'speech'}, qr/Private event/, 'a private appointment is not named');

	my $tomorrow = &subs::voice_funnel_agenda_answer("what's on tomorrow", { chip_id => 'watch-test' });
	ok($tomorrow && $tomorrow->{'handled'}, 'what is on tomorrow is answered');
	like($tomorrow->{'speech'}, qr/Tomorrow you have one appointment: Team sync at 2pm/, 'tomorrow\'s one visible entry is spoken');
	unlike($tomorrow->{'speech'}, qr/Hidden future|Private future|Weight|Invoice 1043|Roof photo future/, 'hidden, private, measurement, invoice and picture rows are left out');

	my $week = &subs::voice_funnel_agenda_answer("what's on this week", { chip_id => 'watch-test' });
	ok($week && $week->{'handled'}, 'what is on this week is answered');
	like($week->{'speech'}, qr/This week you have 5 appointments/, 'the week count is spoken');
	unlike($week->{'speech'}, qr/Invoice 1042|Roof photo/, 'the week list leaves out a bill and a picture');
	my $sun = localtime(($week_begin + 3600000) / 1000)->strftime('%A');
	my $mon = localtime(($week_begin + 25 * 3600000) / 1000)->strftime('%A');
	my $wed = localtime($agenda_now / 1000)->strftime('%A');
	like($week->{'speech'}, qr/\Q$sun\E, Week opener at 1am/, 'a week entry is grouped under its local day');
	like($week->{'speech'}, qr/\Q$mon\E, Week second at 1am/, 'the next local day gets its own group');
	like($week->{'speech'}, qr/\Q$wed\E, Dentist visit at 9am and Demo Team at 3pm/, 'a day with two entries lists both');
	cmp_ok(index($week->{'speech'}, $sun), '<', index($week->{'speech'}, $wed), 'the days are spoken in order');

	my $next = &subs::voice_funnel_agenda_answer("what's my next appointment", { chip_id => 'watch-test' });
	ok($next && $next->{'handled'}, 'the next appointment is answered');
	is($next->{'which'}, 'next', 'the answer records the next shape');
	my $tom = localtime(($tomorrow_begin + 14 * 3600000) / 1000)->strftime('%A');
	like($next->{'speech'}, qr/Your next appointment is Team sync at 2pm on /, 'the earliest visible future event is spoken');
	like($next->{'speech'}, qr/\Q$tom\E/, 'and carries its local day');
	unlike($next->{'speech'}, qr/Invoice 1043|Roof photo future/, 'next skips a bill and a picture');
	unlike($next->{'speech'}, qr/Private future|Hidden future/, 'a hidden or private future row does not answer');

	# The rule is bound on the query itself, not only simulated by the fake above:
	# both shapes carry the closed event set.
	{
		my @calls;
		local *subs::db_query = sub {
			my ($sql, @args) = @_;
			push @calls, \@args if $sql =~ /from appointments/;
			return bless { rows => [] }, 'FakeQuery';
		};
		&subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
		&subs::voice_funnel_agenda_answer("what's my next appointment", { chip_id => 'watch-test' });
		my @types = grep { defined $_ && $_ !~ /^\d+$/ } map { @{$_} } @calls;
		is_deeply(\@types, [ qw(start stop record command start stop record command) ],
			'both agenda queries bind only the calendar event types');
	}

	# The house may choose which appointment types count as events: the setting
	# replaces the default set for both the list and the next appointment.
	{
		local *subs::setting_grabber = sub {
			my ($s) = @_;
			return 'Usual, start' if ($s->{'setting'} // '') eq 'agenda_types';
			return '';
		};
		my $custom = &subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
		like($custom->{'speech'}, qr/Today you have 3 appointments/, 'the custom set is used for the day list');
		like($custom->{'speech'}, qr/Usual check-in at 4pm/, 'a type the house added is spoken');
		unlike($custom->{'speech'}, qr/Session stop/, 'a type the house left out is not spoken');
		my $custom_next = &subs::voice_funnel_agenda_answer("what's my next appointment", { chip_id => 'watch-test' });
		like($custom_next->{'speech'}, qr/Usual check-in/, 'the next appointment reads the same custom set');

		my @calls;
		local *subs::db_query = sub {
			my ($sql, @args) = @_;
			push @calls, \@args if $sql =~ /from appointments/;
			return bless { rows => [] }, 'FakeQuery';
		};
		&subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
		&subs::voice_funnel_agenda_answer("what's my next appointment", { chip_id => 'watch-test' });
		my @custom_types = grep { defined $_ && $_ !~ /^\d+$/ } map { @{$_} } @calls;
		is_deeply(\@custom_types, [ qw(usual start usual start) ],
			'both agenda queries bind the custom set');
	}

	# An empty or unusable value keeps the shipped set, so a typo never hides the day.
	{
		local *subs::setting_grabber = sub { return '   ' };
		my $blank = &subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
		like($blank->{'speech'}, qr/Dentist visit at 9am/, 'an empty setting falls back to the default types');

		local *subs::setting_grabber = sub { return '123 !!!' };
		my $junk = &subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
		like($junk->{'speech'}, qr/Dentist visit at 9am/, 'an unusable setting falls back to the default types');
	}

	ok(!&subs::voice_funnel_agenda_answer('what are my open tasks'), 'a task question is not an agenda question');
	ok(!&subs::voice_funnel_agenda_answer("what's due today"), 'a task due today is not an agenda question');
	ok(!&subs::voice_funnel_agenda_answer('when did i last see alex morgan'), 'history keeps its when-did-i-see turn');
	ok(!&subs::voice_funnel_agenda_answer("what's the weather tomorrow"), 'weather is not an agenda question');
	ok(!&subs::voice_funnel_agenda_answer('where did i go today'), 'a place question is not an agenda question');
	ok(!&subs::voice_funnel_agenda_answer('what time is it'), 'a clock question is not an agenda question');
	ok(!&subs::voice_funnel_agenda_answer('what did i note about the roof'), 'a note question is not an agenda question');

	{
		local *subs::private_reachable_now = sub { return 1 };
		local *subs::private_revealed = sub { return 1 };
		my $open = &subs::voice_funnel_agenda_answer("what's on today", { chip_id => 'watch-test' });
		like($open->{'speech'}, qr/Private event at 11am/, 'the private grant reveals the private appointment');
	}

	{
		local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
		my $none = &subs::voice_funnel_agenda_answer("what's on tomorrow", { chip_id => 'watch-test' });
		ok($none && $none->{'handled'}, 'an empty period is still answered');
		is($none->{'speech'}, 'Nothing on tomorrow.', 'and says nothing is on');
		ok(!&subs::voice_funnel_agenda_answer("what's my next appointment", { chip_id => 'watch-test' }),
			'no future row leaves the next appointment to the Guide');
	}
}

# The fast path reaches the note and task resolvers before history.
{
	local *subs::voice_funnel_note_answer = sub { return { handled => 1, kind => 'note', speech => 'Note.' } };
	local *subs::voice_funnel_weather_answer = sub { die 'weather ran before note' };
	my $fast_weather_note = &subs::voice_funnel_fast('what did i note about the weather');
	is($fast_weather_note->{'kind'}, 'note', 'a note about the weather is a note, not a forecast');
}
{
	local *subs::voice_funnel_person_answer = sub { return undef };
	local *subs::voice_funnel_place_answer = sub { return undef };
	local *subs::voice_funnel_note_answer = sub { return { handled => 1, kind => 'note', speech => 'Note.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after note claimed the turn' };
	my $fast_note = &subs::voice_funnel_fast('what did i note about the roof');
	is($fast_note->{'kind'}, 'note', 'the fast path tries note before history');
}
{
	local *subs::voice_funnel_person_answer = sub { return undef };
	local *subs::voice_funnel_place_answer = sub { return undef };
	local *subs::voice_funnel_note_answer = sub { return undef };
	local *subs::voice_funnel_task_answer = sub { return { handled => 1, kind => 'task', speech => 'Task.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after task claimed the turn' };
	my $fast_task = &subs::voice_funnel_fast('what are my open tasks');
	is($fast_task->{'kind'}, 'task', 'the fast path tries task before history');
}

{
	local *subs::voice_funnel_person_answer = sub { return undef };
	local *subs::voice_funnel_place_answer = sub { return undef };
	local *subs::voice_funnel_note_answer = sub { return undef };
	local *subs::voice_funnel_task_answer = sub { return undef };
	local *subs::voice_funnel_agenda_answer = sub { return { handled => 1, kind => 'agenda', speech => 'Agenda.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after agenda claimed the turn' };
	my $fast_agenda = &subs::voice_funnel_fast("what's on today");
	is($fast_agenda->{'kind'}, 'agenda', 'the fast path tries agenda before history');
}

# ------------------------------------------------------------ measure fast path
# The measure resolver answers the wrist from the person's own readings: the
# last weigh-in and its date, the weight trend, the steps taken in a day or
# week, the step goal, what was measured today, a named measure's latest
# reading, and last night's sleep. A shape another resolver owns, or one with no
# reading, is left to the Guide.
require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";
{
	my $now = &subs::rightNow();
	my ($today_begin) = &subs::period_bounds('day', $now);
	my ($week_begin)  = &subs::period_bounds('week', $now);
	my ($yday_begin)  = &subs::period_bounds('day', $now - 86400000);
	# The sleep reading must be both today and already past for "last night":
	# a fixture an hour after midnight was in the future when the suite ran just
	# after midnight, so the 24-hour window excluded it. Keep it one minute after
	# the day starts, or a minute ago when the day has only just started.
	my $sleep_ts = $today_begin + 60000;
	$sleep_ts = $now - 60000 if $sleep_ts >= $now;
	$sleep_ts = $today_begin + 1 if $sleep_ts < $today_begin;
	my @mrows = (
		{ uuid => 'mw1',  app => 'jon_ferwerda', timestamp => $yday_begin + 3600000,  measures => encode_json([ { weight => 172.4, ts => $yday_begin + 3600000 } ]) },
		{ uuid => 'mw2',  app => 'jon_ferwerda', timestamp => $today_begin + 4000000, measures => encode_json([ { weight => 171.8, ts => $today_begin + 4000000 } ]) },
		{ uuid => 'mst1', app => 'jon_ferwerda', timestamp => $today_begin + 5000000, measures => encode_json([ { steps => 1200, timestamp => $today_begin + 5000000 } ]) },
		{ uuid => 'mst2', app => 'jon_ferwerda', timestamp => $today_begin + 6000000, measures => encode_json([ { steps => 3400, timestamp => $today_begin + 6000000 } ]) },
		{ uuid => 'msl1', app => 'jon_ferwerda', timestamp => $sleep_ts, measures => encode_json([ { sleep => 7.5, ts => $sleep_ts } ]) },
	);
	push @mrows, { uuid => 'mst0', app => 'jon_ferwerda', timestamp => $week_begin + 1000, measures => encode_json([ { steps => 900, timestamp => $week_begin + 1000 } ]) }
		if $week_begin < $today_begin;
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		return bless { rows => [] }, 'FakeQuery' unless $sql =~ /from appointments/;
		my $app  = $args[0];
		my $from = $args[2];
		my $to   = $args[3];
		my @rows = grep {
			(!defined $app || ($_->{'app'} // '') eq $app)
				&& (!defined $from || $_->{'timestamp'} >= $from)
				&& (!defined $to || $_->{'timestamp'} < $to)
		} @mrows;
		return bless { rows => \@rows }, 'FakeQuery';
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $setting = $q->{'setting'} // '';
		return '8000steps/day' if $setting eq 'budget';
		return '{"weight":{"unit":"lb"},"steps":{"unit":"steps"},"sleep":{"unit":"hours"}}' if $setting eq 'app_measures';
		return '';
	};
	local *subs::settings_grabber = sub { return {} };
	local *subs::budget_calculator = sub {
		return { budgeted => '8000', value => 4600, scope_name => 'day', on_track => 'no', measure_readings => 2, measures_read => 1, no_data => 0 };
	};
	my $num = sub {
		my $s = sprintf('%.0f', $_[0]);
		$s =~ s/(\d)(?=(\d{3})+$)/$1,/g;
		return $s;
	};

	my $last = &subs::voice_funnel_measure_answer('when did i last weigh myself');
	ok($last && $last->{'handled'}, 'the last weigh-in is answered without a model');
	is($last->{'kind'}, 'measure', 'the measure answer is kind measure');
	like($last->{'speech'}, qr/171\.8 lb/, 'the latest weight is spoken');
	like($last->{'speech'}, qr/weighed yourself on/, 'the date is spoken');

	my $trend = &subs::voice_funnel_measure_answer("what's my weight trend this month");
	ok($trend && $trend->{'handled'}, 'the weight trend is answered');
	like($trend->{'speech'}, qr/171\.8 lb/, 'the trend speaks the latest weight');

	my $steps = &subs::voice_funnel_measure_answer('how many steps did i take today');
	ok($steps && $steps->{'handled'}, 'the steps taken today are answered');
	like($steps->{'speech'}, qr/4,600 steps today/, 'the day sum is spoken');

	my $week_steps = 4600 + ($week_begin < $today_begin ? 900 : 0);
	my $week_label = $num->($week_steps);
	my $week = &subs::voice_funnel_measure_answer('how many steps did i take this week');
	ok($week && $week->{'handled'}, 'the steps taken this week are answered');
	like($week->{'speech'}, qr/steps this week/, 'the week period is spoken');
	like($week->{'speech'}, qr/\Q$week_label\E/, 'the week sum is spoken');

	my $goal = &subs::voice_funnel_measure_answer('am i on track for my step goal');
	ok($goal && $goal->{'handled'}, 'the step goal is answered');
	like($goal->{'speech'}, qr/8,000 a day/, 'the step goal target is spoken');
	like($goal->{'speech'}, qr/4,600 today/, 'the actual steps are spoken');
	like($goal->{'speech'}, qr/behind/, 'the standing is spoken');

	my $today = &subs::voice_funnel_measure_answer('what did i measure today');
	ok($today && $today->{'handled'}, 'the day\'s measurements are answered');
	like($today->{'speech'}, qr/Weight 171\.8 lb/, 'the weight reading is named');
	like($today->{'speech'}, qr/Steps 4,600/, 'the steps are summed');
	like($today->{'speech'}, qr/Sleep 7\.5 hours/, 'the sleep reading is named');

	my $reading = &subs::voice_funnel_measure_answer("what's my latest reading for weight");
	ok($reading && $reading->{'handled'}, 'the latest reading of a named measure is answered');
	like($reading->{'speech'}, qr/171\.8 lb/, 'the latest named reading is spoken');

	my $reading2 = &subs::voice_funnel_measure_answer("what's my latest weight reading");
	ok($reading2 && $reading2->{'handled'}, 'a measure named before "reading" is answered too');

	my $sleep = &subs::voice_funnel_measure_answer('how much did i sleep last night');
	ok($sleep && $sleep->{'handled'}, 'last night\'s sleep is answered when it is recorded');
	like($sleep->{'speech'}, qr/You slept 7\.5 hours last night/, 'the sleep is spoken');
}

# ------------------------------------------------------------ measure spans
# The shapes a single reading cannot answer: the per-day step average, a day by
# part of the day, an all-time weight low or high, and a weight change over a
# named span. Each is answered without a model.
{
	my $now = &subs::rightNow();
	my $day = 86400000;
	my ($today_begin) = &subs::period_bounds('day', $now);
	my @rows = (
		{ uuid => 'sp1', app => 'jon_ferwerda', timestamp => $now - 180 * $day, measures => encode_json([ { weight => 180.0, ts => $now - 180 * $day } ]) },
		{ uuid => 'sp2', app => 'jon_ferwerda', timestamp => $now - 2 * $day,   measures => encode_json([ { weight => 170.0, ts => $now - 2 * $day } ]) },
		{ uuid => 'sp3', app => 'jon_ferwerda', timestamp => $now - 1 * $day,   measures => encode_json([ { weight => 172.0, ts => $now - 1 * $day } ]) },
		{ uuid => 'sp4', app => 'jon_ferwerda', timestamp => $now,              measures => encode_json([ { weight => 174.0, ts => $now } ]) },
		{ uuid => 'ss1', app => 'jon_ferwerda', timestamp => $now - 1 * $day,   measures => encode_json([ { steps => 4000, ts => $now - 1 * $day } ]) },
		{ uuid => 'ss2', app => 'jon_ferwerda', timestamp => $today_begin + 3600000,  measures => encode_json([ { steps => 1000, ts => $today_begin + 3600000 } ]) },
		{ uuid => 'ss3', app => 'jon_ferwerda', timestamp => $today_begin + 13 * 3600000, measures => encode_json([ { steps => 3000, ts => $today_begin + 13 * 3600000 } ]) },
	);
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		return bless { rows => [] }, 'FakeQuery' unless $sql =~ /from appointments/;
		my $app = $args[0];
		my ($from, $to) = @args[2, 3];
		my @sel = grep {
			(!defined $app || ($_->{'app'} // '') eq $app)
				&& (!defined $from || $_->{'timestamp'} >= $from)
				&& (!defined $to || $_->{'timestamp'} < $to)
		} @rows;
		return bless { rows => \@sel }, 'FakeQuery';
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $setting = $q->{'setting'} // '';
		return '8000steps/day' if $setting eq 'budget';
		return '{"weight":{"unit":"lb"},"steps":{"unit":"steps"}}' if $setting eq 'app_measures';
		return '';
	};
	local *subs::settings_grabber = sub { return {} };
	local *subs::db_select = sub {
		my ($table, $cols, $params) = @_;
		return bless { rows => [ { app => 'jon_ferwerda', name => 'Jonathan Ferwerda' } ] }, 'FakeQuery' if ($table // '') eq 'people';
		return bless { rows => [] }, 'FakeQuery' unless ($table // '') eq 'settings';
		return bless { rows => [ { value => 'lb' } ] }, 'FakeQuery' if (($params || {})->{'setting'} // '') eq 'unit';
		return bless { rows => [ { value => '8000steps/day' } ] }, 'FakeQuery' if (($params || {})->{'setting'} // '') eq 'budget';
		return bless { rows => [] }, 'FakeQuery';
	};

	my $change = &subs::voice_funnel_measure_answer('how much weight have i gained in the last 6 months');
	ok($change && $change->{'handled'}, 'a weight change over a span is answered');
	like($change->{'speech'}, qr/over the last 6 months/, 'the span is spoken');
	like($change->{'speech'}, qr/lost 6 lb/, 'the difference is spoken');

	my $low = &subs::voice_funnel_measure_answer("what is the least i've ever weighed");
	ok($low && $low->{'handled'}, 'the all-time low is answered');
	like($low->{'speech'}, qr/lowest recorded weight was 170 lb/, 'the low is spoken');

	my $high = &subs::voice_funnel_measure_answer('can you tell me the most i have ever weighed');
	ok($high && $high->{'handled'}, 'the all-time high is answered');
	like($high->{'speech'}, qr/highest recorded weight was 180 lb/, 'the high is spoken');

	my $avg = &subs::voice_funnel_measure_answer('how many steps on average do i take a day');
	ok($avg && $avg->{'handled'}, 'the per-day step average is answered');
	like($avg->{'speech'}, qr/4,000 steps a day this month/, 'the average is spoken');

	my $parts = &subs::voice_funnel_measure_answer('what time did i walk today');
	ok($parts && $parts->{'handled'}, 'the day by part of the day is answered');
	like($parts->{'speech'}, qr/steps in the (?:morning|afternoon|evening|night)/, 'the parts are spoken');
}

# The measure verb hands its when and reading to help_measure; the executor
# used to drop them, so "what do I currently weigh" read the projection.
{
	require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *Manager::help_measure = sub {
		return { text => 'Measure ' . join('|', map { defined $_ ? $_ : '' } @_) };
	};
	my $out = Manager::remote_command_execute({}, {
		action => 'measure', measure => 'weight', period => 'year', when => 'last', reading => 'weight',
	});
	like($out, qr/weight\|year\|\|last\|weight/, 'the measure action passes period, when and reading');
}

# No reading is not an answer: the Guide keeps the turn.
{
	local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
	local *subs::setting_grabber = sub { return '' };
	local *subs::settings_grabber = sub { return {} };
	ok(!&subs::voice_funnel_measure_answer('when did i last weigh myself'), 'no weight reading leaves the turn');
	ok(!&subs::voice_funnel_measure_answer('what did i measure today'), 'no reading today leaves the turn');
	ok(!&subs::voice_funnel_measure_answer('how much did i sleep last night'), 'no sleep reading leaves the turn');
	ok(!&subs::voice_funnel_measure_answer("what's my latest reading for weight"), 'a named measure with no readings leaves the turn');
	ok(!&subs::voice_funnel_measure_answer('how many steps did i take today'), 'no step reading leaves the turn');
}

# Shapes another resolver owns, and a plain weigh-in, are not claimed here.
{
	ok(!&subs::voice_funnel_measure_answer("what's the weather tomorrow"), 'weather is not a measure question');
	ok(!&subs::voice_funnel_measure_answer('add milk to the shopping list'), 'a shopping request is not a measure');
	ok(!&subs::voice_funnel_measure_answer('when did i last see alex morgan'), 'history keeps its when-did-i-see turn');
	ok(!&subs::voice_funnel_measure_answer('what do i weigh'), 'a plain weigh-in question is left to the Guide');
}

# The fast path reaches the measure resolver before history.
{
	local *subs::voice_funnel_note_answer = sub { return undef };
	local *subs::voice_funnel_task_answer = sub { return undef };
	local *subs::voice_funnel_measure_answer = sub { return { handled => 1, kind => 'measure', speech => 'Measure.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after measure claimed the turn' };
	my $fast_measure = &subs::voice_funnel_fast('how many steps did i take today');
	is($fast_measure->{'kind'}, 'measure', 'the fast path tries measure before history');
}

# ------------------------------------------------------------ measure identity fallback
# help_measure used to require me/my_name; the funnel self app is the fallback.
require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";
local *subs::settings_grabber = sub { return {} };
local *Manager::help_weight_projection = sub {
	return { readings => 1, latest => 172, target => 180, slope_per_week => '-0.1', days => 30, when => 'December 27, 2026' };
};
my $measure = &Manager::help_measure('weight', 'month', '');
ok($measure->{'text'}, 'weight is answered without a my_name row');
like($measure->{'text'}, qr/172/, 'the reading comes from the self person');

# A named person's question and a house album resolve through the declared
# aliases ("who is" on People, "cottage" on Gallery).
{
	my $rel = &subs::voice_funnel_scope('who is casey');
	ok($rel && $rel->{'ok'}, 'who is <name> gets a scope');
	is($rel->{'app'}, 'people', 'and names the People directory');
	my $gal = &subs::voice_funnel_scope('picutres from the cottage');
	ok($gal && $gal->{'ok'}, 'a typo and an album get a scope');
	is($gal->{'app'}, 'gallery', 'and names Gallery');
}

# ---- stacked commands are not claimed by one fast resolver ----------------
{
	my @clauses = &help::guide_command_split('start Anzuko, play music, and put music in full screen.');
	is_deeply(\@clauses, ['start Anzuko', 'play music', 'put music in full screen.'],
		'the splitter keeps the clauses and the person\'s order');

	@clauses = &help::guide_command_split('start lay down and start and zup go.');
	is_deeply(\@clauses, ['start lay down', 'start and zup go.'],
		'and with no command verb stays in its own start');

	is(&subs::voice_funnel_fast('play music and go full screen.'), undef,
		'a stacked command is left to the program planner, not one fast resolver');

	local *subs::voice_media_answer = sub { return { handled => 1, kind => 'media', speech => 'single' } };
	my $one = &subs::voice_funnel_fast('go full screen');
	ok($one && ($one->{'speech'} // '') eq 'single',
		'a single command still reaches the fast resolver');
}

# ------------------------------------------------------------ voice_brain wiring
# The funnel is only useful if voice_brain actually uses it. Stub the model and
# observe the system prompt: it must carry the matched topic, not the full set
# of apps.
package TestLog;
sub info { }
sub warn { }
sub error { }
package main;

&subs::preload('voice_brain');
&subs::preload('ai_role_models');
&subs::preload('evaluation_model_call_role');
&subs::preload('ai_role_thinking_effective');
&subs::preload('json_from_model');
&subs::preload('guide_resolve_action');

my @captured;
my @replied;
local $subs::log = bless {}, 'TestLog';
local *subs::voice_funnel_fast = sub { return undef };
local *subs::voice_funnel_scope = sub {
	return {
		ok => 1, id => 'weather', app => 'weather', title => 'Weather',
		briefing => 'Title: Weather\nSummary: The forecast.', why => 'match', score => 90,
		verbs => { map { $_ => 1 } qw/say ask done find open_app alias unalias where_when/ },
	};
};
local *subs::ai_role_models = sub { return ('test-model', '') };
local *subs::evaluation_model_call_role = sub {
	my ($role, $system, $user) = @_;
	push @captured, $system;
	return ('{"action":"say","text":"It is cold."}', undef);
};
local *subs::ai_role_thinking_effective = sub { return 'off' };
local *subs::setting_grabber = sub { return '' };
local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
my $wired = &subs::voice_brain("what's the weather", { chip_id => 'watch-test', ts => &subs::rightNow() });
ok($wired && $wired->{'handled'}, 'voice_brain claims a scoped turn');
like($captured[0] // '', qr/MATCHED HELP TOPIC: Weather/,
	'the Guide prompt carries the matched topic');
like($captured[0] // '', qr/Only the actions listed above exist on this turn/,
	'the prompt says the scoped list is the whole list');
is($replied[0] // '', 'It is cold.', 'the Guide answer is spoken back');

# The weather fast path claims the turn before the model is chosen.
my @fast_replied;
local *subs::voice_funnel_fast = sub {
	return { handled => 1, kind => 'weather', speech => 'It is 4 degrees.' };
};
local *subs::watch_reply = sub { push @fast_replied, $_[1]; return 1 };
my $fast = &subs::voice_brain('what is the weather', { chip_id => 'watch-test', ts => &subs::rightNow() });
ok($fast && $fast->{'action'} eq 'funnel', 'the fast weather path claims the turn');
is($fast_replied[0] // '', 'It is 4 degrees.', 'the fast answer is spoken directly');

# A long list answer is clipped before it is spoken or returned: the voice
# never reads the database back at length.
{
	my $long = 'Gallery (100): ' . join('; ', map { 'Oct 15, 2026 Family Room clip' . $_ . '.mp4.enc (video), 7s' } 1 .. 30) . '.';
	local *subs::voice_funnel_fast = sub { return { handled => 1, kind => 'gallery', speech => $long }; };
	my @trimmed;
	local *subs::watch_reply = sub { push @trimmed, $_[1]; return 1 };
	my $out = &subs::voice_brain('show my videos', { chip_id => 'watch-test', ts => &subs::rightNow() });
	ok($out && $out->{'action'} eq 'funnel', 'the long list still claims the turn');
	cmp_ok(length($trimmed[0] // ''), '<=', 323, 'the spoken reply is clipped');
	cmp_ok(length($out->{'said'} // ''), '<=', 323, 'the returned answer is clipped');
	like($trimmed[0] // '', qr/\.\.\.$/, 'the clipped reply ends with an ellipsis');
	is($out->{'said'}, $trimmed[0], 'the spoken and returned words match');
}

# Turning the funnel off restores the old unscoped prompt; the fast resolvers
# must not run either.
@captured = ();
{
	local *subs::voice_funnel_enabled = sub { return 0 };
	local *subs::voice_funnel_fast = sub { die 'fast resolver ran with the funnel off' };
	local *subs::voice_funnel_scope = sub { die 'scope ran with the funnel off' };
	my $off = &subs::voice_brain("what's the weather", { chip_id => 'watch-test', ts => &subs::rightNow() });
	ok($off && $off->{'handled'}, 'voice still answers with the funnel off');
	unlike($captured[0] // '', qr/MATCHED HELP TOPIC/,
		'the off path keeps the old unscoped prompt');
}

# The unscoped fallback still offers the agenda verb, and a model that chooses
# it runs the same resolver the fast path uses.
{
	@captured = ();
	local *subs::voice_funnel_fast = sub { return undef };
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	local *subs::voice_funnel_router = sub { return undef };
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user) = @_;
		push @captured, $system;
		return ('{"action":"say","text":"ok"}', undef);
	};
	my $plain = &subs::voice_brain("what's on today", { chip_id => 'watch-test', ts => &subs::rightNow() });
	ok($plain && $plain->{'handled'}, 'an unscoped turn still answers');
	like($captured[0] // '', qr/\{"verb":"read"/, 'the unscoped fallback offers the contract read shapes');
	unlike($captured[0] // '', qr/\{"action":"agenda"/, 'and no longer the legacy verb list');
}
{
	my @said;
	local *subs::voice_funnel_fast = sub { return undef };
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	local *subs::voice_funnel_router = sub { return undef };
	local *subs::voice_funnel_agenda_answer = sub {
		my ($text, $meta) = @_;
		return { handled => 1, kind => 'agenda', speech => 'Asked: ' . $text };
	};
	local *subs::evaluation_model_call_role = sub { return ('{"action":"agenda","period":"tomorrow"}', undef) };
	local *subs::watch_reply = sub { push @said, $_[1]; return 1 };
	my $out = &subs::voice_brain("what's on tomorrow", { chip_id => 'watch-test', ts => &subs::rightNow() });
	ok($out && $out->{'action'} eq 'agenda', 'the model-chosen agenda is run by voice_brain');
	is($said[0] // '', "Asked: what's on tomorrow", 'the resolver reads the model\'s period');
}

done_testing();

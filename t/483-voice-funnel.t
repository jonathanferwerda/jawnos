# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Manager/Part28.pm perl/help/topics_features.pl
# covers:    A spoken request is funnelled to one help topic before the Guide is
#           asked, so the prompt carries one app's help instead of every app's.
#           The deterministic matcher must not match a short app name inside a
#           longer word, a weak match goes to the tiny router agent, the scoped
#           verb set is smaller than the full Guide vocabulary, and "me" reads
#           as Jonathan Ferwerda when the house has no my_name row. Weather is
#           the first resolver that answers without a model at all. The person
#           resolver answers who/contact/relationship/birthday questions from the
#           same name lookup, and leaves history its "when did I last see" turn.
#           The place resolver answers where am I, where did I go in a period,
#           and which place I visit most from the fixes and measured places.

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
$db->query("insert into people (app, name, status) values ('jon_ferwerda', 'Jonathan Ferwerda', 'active')");
$db->query("insert into people (app, name, status) values ('jon_ferwerda', 'Jonathan Ferwerda', 'active')");
$db->query("insert into people (app, name, status) values ('jordan_blake', 'Jordan Blake', 'active')");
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
cmp_ok(scalar(keys %{ $scope->{'verbs'} }), '<=', 10, 'the scoped verb set stays small');

my $market_scope = &subs::voice_funnel_scope('add milk to the shopping list');
ok($market_scope->{'ok'}, 'the shopping list gets a scope');
is($market_scope->{'id'}, 'market', 'the scope names Market');
like($market_scope->{'briefing'}, qr/Title: Market/, 'the Market help is the prompt context');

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
	my $target = { ok => 1, target => { app => 'jordan_blake', name => 'Jordan Blake' } };
	local *subs::guide_resolve_target = sub { return $target };
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::format_name = sub { return 'Jordan Blake' };
	local *subs::person_relationship_value = sub { return 'friend' };
	local *subs::relationship_label = sub { return 'Friend' };
	local *subs::saved_birthday_ms = sub { return 1709500000000 };
	local *subs::contact_lines = sub {
		my ($kind) = @_;
		return $kind eq 'phone'
			? { jordan_blake => [ { value => '555-0100', primary => 1 } ] }
			: { jordan_blake => [ { value => 'test@example.test', primary => 1 } ] };
	};
	my $who = &subs::voice_funnel_person_answer('who is jordan blake', { chip_id => 'watch-test' });
	ok($who && $who->{'handled'}, 'a who question is answered without a model');
	is($who->{'kind'}, 'person', 'the person answer is kind person');
	is($who->{'app'}, 'jordan_blake', 'the answer names the person app');
	like($who->{'speech'}, qr/Jordan Blake is a friend/, 'who names the relationship');
	like($who->{'speech'}, qr/555-0100/, 'who carries the saved phone');
	like($who->{'speech'}, qr/test\@example\.test/, 'who carries the saved email');

	my $phone = &subs::voice_funnel_person_answer("what's jordan blake's phone number");
	ok($phone && $phone->{'handled'}, 'a phone question is answered');
	like($phone->{'speech'}, qr/555-0100/, 'the primary phone line is spoken');

	my $email = &subs::voice_funnel_person_answer("what is jordan blake's email");
	ok($email && $email->{'handled'}, 'an email question is answered');
	like($email->{'speech'}, qr/test\@example\.test/, 'the primary email line is spoken');

	my $rel = &subs::voice_funnel_person_answer('how do i know jordan blake');
	ok($rel && $rel->{'handled'}, 'a relationship question is answered');
	like($rel->{'speech'}, qr/as a friend/, 'the relationship word is spoken');

	my $bday = &subs::voice_funnel_person_answer("when is jordan blake's birthday");
	ok($bday && $bday->{'handled'}, 'a birthday question is answered');
	like($bday->{'speech'}, qr/birthday is /, 'the birthday is spoken');

	ok(!&subs::voice_funnel_person_answer('when did i last see jordan blake'),
		'history keeps its when-did-i-see turn');
	ok(!&subs::voice_funnel_person_answer("what's the weather tomorrow"),
		'weather is not a person question');
	ok(!&subs::voice_funnel_person_answer('add milk to the shopping list'),
		'a non-person request is not claimed');

	$target = { ok => 0, reason => 'ambiguous', candidates => [] };
	ok(!&subs::voice_funnel_person_answer('who is jordan'),
		'an ambiguous name is left to the Guide');
	$target = { ok => 1, target => { app => 'jordan_blake', name => 'Jordan Blake' } };

	local *Manager::help_app_visible = sub { return 0 };
	ok(!&subs::voice_funnel_person_answer('who is jordan blake'),
		'a hidden person is left to the Guide');
}

# The fast path reaches the person resolver before the history resolver.
{
	local *subs::voice_funnel_person_answer = sub { return { handled => 1, kind => 'person', speech => 'Person.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after person claimed the turn' };
	my $fast_person = &subs::voice_funnel_fast('who is jordan blake');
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
ok(!&subs::voice_funnel_place_answer("what's jordan blake's phone number"), 'a person question is not claimed');
ok(!&subs::voice_funnel_place_answer('when did i last see jordan blake'), 'history keeps its when-did-i-see turn');

# The fast path reaches the place resolver before the history resolver.
{
	local *subs::voice_funnel_person_answer = sub { return undef };
	local *subs::voice_funnel_place_answer = sub { return { handled => 1, kind => 'place', speech => 'Place.' } };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after place claimed the turn' };
	my $fast_place = &subs::voice_funnel_fast('where am i');
	is($fast_place->{'kind'}, 'place', 'the fast path tries place before history');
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

done_testing();

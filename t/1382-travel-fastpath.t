# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideTravel.pm
# covers:    the fast path for travel questions: spoken and typed
#           questions about the route through places in a period,
#           the measured places and a period's visited places, the
#           trips, the cached branch searches, the home-plate
#           duties, the most visited list, the counts and the
#           distance travelled settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned
#           fast path, while the parser declines the place funnel's
#           where-am-I, where-did-I-go and which-place-most shapes,
#           TravelVoice's named-moment where, drive distance,
#           nearest place, named place-to-place distance and
#           last-leave-home shapes, weather at a place, a person's
#           last-seen visits, open-the-map commands and every duty
#           command.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-travelfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, stop_timestamp text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table continent (uuid text, app text, latitude text, longitude text, accuracy text, timestamp text, operator text, operator_door text, server_time text, type text, scope text, warranty text, ost text, signatorial text)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table mailbox (uuid text, timestamp text, status text, subject text, body text, seen text, starred text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, status text, title text, warranty text, teaser text)');
$db->query('create table warehouse (uuid text, timestamp text, server_time text, item text, quantity text, place text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);
my $set_n = 0;
sub setting {
	my ($app, $setting, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now);
}
sub plate {
	my ($app, $lat, $lon) = @_;
	setting($app, 'home_plate', encode_json({
		app => $app, type => 'home_plate', uuid => 'plate-' . $app,
		latitude => $lat, longitude => $lon, timestamp => $now, server_time => $now,
	}));
}
plate('home',       '42.9700', '-82.4000');
plate('testing',    '42.9710', '-82.4000');
plate('testings',   '42.9800', '-82.4000');
plate('testingser', '42.9000', '-82.4000');
plate('email_test', '42.9700', '-82.4100');
setting('music', 'home_plate_duties', encode_json([
	{ action => 'stop', placement => 'outside', distance => '0.2', latitude => '42.9700', longitude => '-82.4000' },
]));
$db->query('insert into cache (app, context, subcontext, server_time, data) values (?,?,?,?,?)',
	'travel', 'home_plate_branches', 'testingmart|42.970,-82.400|50000', $now,
	encode_json({ at => $now, branches => [
		{ name => 'Testing Mart North', brand => 'testingmart', lat => 42.975, lon => -82.4, id => 1 },
	] }));

sub appt {
	my ($uuid, $app, $type, $at, $stop) = @_;
	$db->query('insert into appointments (uuid, app, type, timestamp, stop_timestamp, server_time, duration) values (?,?,?,?,?,?,?)',
		$uuid, $app, $type, $at, $stop, $at, 3600000);
}
appt('trip-home-1',        'home',       'record', ts(2026, 11, 7, 8, 0),  ts(2026, 11, 7, 9, 15));
appt('trip-testing-1',     'testing',    'start',  ts(2026, 11, 7, 8, 15), ts(2026, 11, 7, 8, 35));
appt('trip-testings-1',    'testings',   'start',  ts(2026, 11, 7, 8, 35), ts(2026, 11, 7, 8, 55));
appt('trip-testing-yday',  'testing',    'start',  ts(2026, 11, 6, 8, 30), ts(2026, 11, 6, 9, 10));
appt('trip-testingser-old','testingser', 'start',  ts(2026, 11, 6, 14, 30), '');
my $visit_n = 0;
sub visit {
	my ($app, $at) = @_;
	$visit_n++;
	appt('visit-' . $visit_n, $app, 'stop', $at, $at + 3600000);
}
visit('testing', ts(2026, 10, 1, 9));
visit('testing', ts(2026, 10, 2, 9));
visit('home',    ts(2026, 10, 1, 18));

sub fix {
	my ($uuid, $app, $lat, $lon, $at) = @_;
	$db->query('insert into continent (uuid, app, latitude, longitude, timestamp, server_time, type, signatorial) values (?,?,?,?,?,?,?,?)',
		$uuid, $app, $lat, $lon, $at, $at, '', 'testsig');
}
fix('trip-home-1-a',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 8, 0));
fix('trip-home-1-b',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 8, 10));
fix('trip-testing-1-a', 'testing', '42.9710', '-82.4000', ts(2026, 11, 7, 8, 20));
fix('trip-testing-1-b', 'testing', '42.9710', '-82.4000', ts(2026, 11, 7, 8, 30));
fix('trip-testings-1-a','testings','42.9800', '-82.4000', ts(2026, 11, 7, 8, 40));
fix('trip-testings-1-b','testings','42.9800', '-82.4000', ts(2026, 11, 7, 8, 50));
fix('trip-home-1-c',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 9, 0));
fix('trip-home-1-d',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 9, 10));
fix('trip-home-1-e',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 11, 30));
fix('trip-testing-yday-a',   'testing',    '42.9710', '-82.4000', ts(2026, 11, 6, 9, 0));
fix('trip-testingser-old-a', 'testingser', '42.9000', '-82.4000', ts(2026, 11, 6, 15, 0));

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ travel_query, spoken
my @travel_questions = (
	[ 'What was my route today?', qr/Today route: Home at 08:00 AM, then Testing/ ],
	[ 'Show my route yesterday.', qr/Yesterday route: Testing at 09:00 AM/ ],
	[ 'List the measured places.', qr/Measured places \(5\): Email Test; Home; Testing/ ],
	[ 'What places did I visit today?', qr/Places visited today \(3\): Home; Testings; Testing\./ ],
	[ 'How many trips did I take today?', qr/Trips today \(3\):/ ],
	[ 'List my trips today.', qr/Trips today \(3\):/ ],
	[ 'What home-plate duties do I have?', qr/Home-plate duties \(1\): Music: stop outside\./ ],
	[ 'What branch searches are cached?', qr/Cached branch searches: testingmart: 1 branch/ ],
	[ 'How many fixes and places do I have today?', qr/Travel holds 9 fixes today/ ],
	[ 'How many places have I measured?', qr/Measured places \(5\)/ ],
	[ 'List my most visited places.', qr/Most visited places: Testing \(2 visits\); Home \(1 visit\)\./ ],
	[ 'How far have I travelled today?', qr/You travelled about 2\.\d km today \(9 fixes\)\./ ],
);
foreach my $case (@travel_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_travel_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'travel_query', "travel fast path handles: $text");
	like($r->{'speech'} // '', $expect, "travel fast path answers: $text");
}
foreach my $text (
	'Where am I now?',
	'Where are we?',
	'Where did I go today?',
	'Which place do I visit most?',
	'Where was I yesterday at 3pm?',
	'How far did I drive today?',
	'How far is testing from home?',
	'What is the nearest place?',
	'What is the closest place to me?',
	'When did I last leave home?',
	'What is the weather at testing?',
	'Will it rain at testing today?',
	'When did I last see testing?',
	'Where is testing now?',
	'Show testing on the map.',
	'Open the travel map.',
	'Stop the music when I leave home.',
	'Turn the music off when I leave home.',
	'Find branches near home.',
	'Play the music.',
	'How many unread emails do I have?',
	'What are the latest headlines?',
) {
	my $params = eval { &subs::_voice_funnel_travel_params($text, { chip_id => $device }) };
	ok(!$params, "travel fast path declines (params): $text");
	my $r = eval { &subs::voice_funnel_travel_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "travel fast path declines (answer): $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('What was my route today?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'travel_query', 'the chain hands the route question to travel_query');
}
{
	my $r = eval { &subs::voice_funnel_fast('List the measured places.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'travel_query', 'the chain hands the places list to travel_query');
}
{
	my $r = eval { &subs::voice_funnel_fast('Where am I now?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'travel_query', 'the chain leaves where-am-I to the place funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('What is the weather at testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'travel_query', 'the chain leaves weather-at-a-place to weather');
}
{
	my $r = eval { &subs::voice_funnel_fast('When did I last see testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'travel_query', 'the chain leaves a last-seen person to history');
}
{
	my $r = eval { &subs::voice_funnel_fast('How far is testing from home?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'travel_query', 'the chain leaves a named distance to TravelVoice');
}
{
	my $r = eval { &subs::voice_funnel_fast('What is the nearest place?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'travel_query', 'the chain leaves the nearest place to TravelVoice');
}
{
	my $r = eval { &subs::voice_funnel_fast('Stop the music when I leave home.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'travel_query', 'the chain leaves a leave duty to its staged lane');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|email|gallery|news|music|travel_query)$/, 'a money question is not claimed by travel_query (or any panel)');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What was my route today?' }) };
	is($rule->{'action'} // '', 'travel_query', 'the Guide rule routes the route question');
	is($rule->{'params'}->{'mode'} // '', 'route', 'as a route');
	is($rule->{'params'}->{'period'} // '', 'today', 'for today');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List the measured places.' }) };
	is($rule->{'action'} // '', 'travel_query', 'the Guide rule routes the places list');
	is($rule->{'params'}->{'mode'} // '', 'places', 'as the places list');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many trips did I take today?' }) };
	is($rule->{'action'} // '', 'travel_query', 'the Guide rule routes the trips question');
}
foreach my $text (
	'Where am I now?',
	'What is the weather at testing?',
	'When did I last see testing?',
	'Stop the music when I leave home.',
	'How far did I drive today?',
	'What is the balance of my koho account?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'travel_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-trv-1', ?, 'act', 'what was my route today', 'Today route: Home, then Testing.', 'travel_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-trv-2', ?, 'act', 'list the measured places', 'Measured places (5).', 'travel_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What was my route today?' }) };
	is($fast->{'action'} // '', 'travel_query', 'a labelled route turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'route', 'with the mode the extractor settled');
	is($fast->{'params'}->{'period'} // '', 'today', 'with the period the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'List the measured places.' }) };
	is($fast->{'action'} // '', 'travel_query', 'a labelled places turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'places', 'with the mode the extractor settled');
}

done_testing();

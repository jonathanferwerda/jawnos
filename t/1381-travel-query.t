# tests-for: lib/JawnOS/Domain/GuideTravel.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    statements a normal person would use on the Travel
#           panel: where the latest fix puts them and where they were
#           at a moment, one measured place and its distances, the
#           distance between places, the distance travelled in a
#           period, the nearest measured place, the measured places
#           and the places visited in a period, the most visited
#           places, the route through places in a period, the trips
#           a track was filed under, the cached branch searches, the
#           home-plate duties, the fix and place counts and the last
#           departure from home - and the leave/arrive duty commands
#           routed to their staged travel action on the Guide screen,
#           with the map, weather, person-visit and no-ground shapes
#           declining. Plus declaration, route, controller, browser
#           branch and read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Sereal::Encoder qw(encode_sereal);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-travelq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, stop_timestamp text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, status text, notes text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table continent (uuid text, app text, latitude text, longitude text, accuracy text, timestamp text, operator text, operator_door text, server_time text, type text, scope text, warranty text, ost text, signatorial text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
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

# The measured places: home and four testing grounds north, south and west.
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

# The duties a departure or arrival triggers.
setting('music', 'home_plate_duties', encode_json([
	{ action => 'stop',  placement => 'outside', distance => '0.2', latitude => '42.9700', longitude => '-82.4000' },
	{ action => 'start', placement => 'within',  distance => '0.2', latitude => '42.9700', longitude => '-82.4000' },
]));
setting('testing', 'home_plate_duties', encode_json([
	{ action => 'record', placement => 'outside', distance => '0.2', latitude => '42.9710', longitude => '-82.4000' },
]));

# The branch searches the map cached: two brands, nearest first.
$db->query('insert into cache (app, context, subcontext, server_time, data) values (?,?,?,?,?)',
	'travel', 'home_plate_branches', 'testingmart|42.970,-82.400|50000', $now,
	encode_json({ at => $now, branches => [
		{ name => 'Testing Mart North', brand => 'testingmart', lat => 42.975, lon => -82.4, id => 1 },
		{ name => 'Testing Mart South', brand => 'testingmart', lat => 42.965, lon => -82.4, id => 2 },
	] }));
$db->query('insert into cache (app, context, subcontext, server_time, data) values (?,?,?,?,?)',
	'travel', 'home_plate_branches', 'testingshop|42.970,-82.400|50000', $now,
	encode_json({ at => $now, branches => [
		{ name => 'Testing Shop', brand => 'testingshop', lat => 42.972, lon => -82.4, id => 3 },
	] }));

sub appt {
	my ($uuid, $app, $type, $at, $stop) = @_;
	$db->query('insert into appointments (uuid, app, type, timestamp, stop_timestamp, server_time) values (?,?,?,?,?,?)',
		$uuid, $app, $type, $at, $stop, $at);
}
appt('trip-home-1',        'home',       'record', ts(2026, 11, 7, 8, 0),  ts(2026, 11, 7, 9, 15));
appt('trip-testing-1',     'testing',    'start',  ts(2026, 11, 7, 8, 15), ts(2026, 11, 7, 8, 35));
appt('trip-testings-1',    'testings',   'start',  ts(2026, 11, 7, 8, 35), ts(2026, 11, 7, 8, 55));
appt('trip-testing-yday',  'testing',    'start',  ts(2026, 11, 6, 8, 30), ts(2026, 11, 6, 9, 10));
appt('trip-testingser-old','testingser', 'start',  ts(2026, 11, 6, 14, 30), '');
appt('trip-testing-old',   'testing',    'start',  ts(2026, 11, 5, 9, 30), ts(2026, 11, 5, 10, 15));
my $visit_n = 0;
sub visit {
	my ($app, $at) = @_;
	$visit_n++;
	appt('visit-' . $visit_n, $app, 'stop', $at, $at + 3600000);
}
visit('testing', ts(2026, 10, 1, 9));
visit('testing', ts(2026, 10, 2, 9));
visit('testing', ts(2026, 10, 3, 9));
visit('home',    ts(2026, 10, 1, 18));
visit('home',    ts(2026, 10, 5, 18));
visit('testings', ts(2026, 10, 4, 12));

my $fix_n = 0;
sub fix {
	my ($uuid, $app, $lat, $lon, $at) = @_;
	$fix_n++;
	$db->query('insert into continent (uuid, app, latitude, longitude, timestamp, server_time, type, signatorial) values (?,?,?,?,?,?,?,?)',
		$uuid, $app, $lat, $lon, $at, $at, '', 'testsig');
}
# A saved Travel look (slice 1) for the Guide's saved-looks read: one cache row
# in the travel_look context, kept a year ahead and keyed by the tile cell.
$db->query('insert into cache (app, context, subcontext, device, server_time, warranty, data) values (?,?,?,?,?,?,?)',
	'travel', 'travel_look', 'z15:1:2', $device, $now, $now + 365 * 86400 * 1000,
	encode_sereal({ key => 'z15:1:2', name => 'Home ground', nw => { lat => 42.98, lon => -82.41 },
		se => { lat => 42.96, lon => -82.39 }, z => 15, provider => 'osm', placed => 1, fixes => 8, visits => 2, at => $now }));
# Today: home, then testing, then testings, then home again, ten minutes apart.
fix('trip-home-1-a',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 8, 0));
fix('trip-home-1-b',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 8, 10));
fix('trip-testing-1-a', 'testing', '42.9710', '-82.4000', ts(2026, 11, 7, 8, 20));
fix('trip-testing-1-b', 'testing', '42.9710', '-82.4000', ts(2026, 11, 7, 8, 30));
fix('trip-testings-1-a','testings','42.9800', '-82.4000', ts(2026, 11, 7, 8, 40));
fix('trip-testings-1-b','testings','42.9800', '-82.4000', ts(2026, 11, 7, 8, 50));
fix('trip-home-1-c',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 9, 0));
fix('trip-home-1-d',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 9, 10));
fix('trip-home-1-e',    'home',    '42.9700', '-82.4000', ts(2026, 11, 7, 11, 30));
# Yesterday and the day before.
fix('trip-testing-yday-a',   'testing',    '42.9710', '-82.4000', ts(2026, 11, 6, 9, 0));
fix('trip-testingser-old-a', 'testingser', '42.9000', '-82.4000', ts(2026, 11, 6, 15, 0));
fix('trip-testing-old-a',    'testing',    '42.9710', '-82.4000', ts(2026, 11, 5, 10, 0));
fix('trip-testing-old-b',    'testing',    '42.9710', '-82.4000', ts(2026, 11, 5, 10, 10));

local *subs::rightNow = sub { $now };

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}
sub refused_args {
	my ($args) = @_;
	my $mode = $args->{'mode'} // '';
	return 1 if $mode =~ /^(?:teleport|weather|person|history)$/;
	return 1 if length(($args->{'person'} // ''));
	return 1 if (($args->{'period'} // '') eq 'banana');
	return 0;
}

my @reads = (
	# now (1-12)
	[ 'Where now?', qa({ mode => 'now' }), qr/You are at Home/ ],
	[ 'Where mode?', qa({ mode => 'where' }), qr/You are at Home/ ],
	[ 'Current mode?', qa({ mode => 'current' }), qr/You are at Home/ ],
	[ 'Here mode?', qa({ mode => 'here' }), qr/You are at Home/ ],
	[ 'Position mode?', qa({ mode => 'position' }), qr/You are at Home/ ],
	[ 'No mode at all?', qa({}), qr/You are at Home/ ],
	[ 'Now, shouted mode.', qa({ mode => ' NOW ' }), qr/You are at Home/ ],
	[ 'Now with a count?', qa({ mode => 'now', count => 3 }), qr/You are at Home/ ],
	[ 'Now with a timestamp?', qa({ mode => 'now', timestamp => $now }), qr/You are at Home/ ],
	[ 'Now at yesterday noon?', qa({ mode => 'now', timestamp => ts(2026, 11, 6, 12) }), qr/You are at Testing/ ],
	[ 'Now names the fix time?', qa({ mode => 'now' }), qr/at Saturday, November 07 2026 at 11:30am/ ],
	[ 'Now names the distance?', qa({ mode => 'now' }), qr/about 0 m away/ ],
	# where_at (13-24)
	[ 'Where at a moment?', qa({ mode => 'where_at', timestamp => ts(2026, 11, 6, 12) }), qr/You were at Testing/ ],
	[ 'Where at, when in ms?', qa({ mode => 'where_at', when => ts(2026, 11, 6, 12) }), qr/You were at Testing/ ],
	[ 'Where at, ISO when?', qa({ mode => 'where_at', when => '2026-11-06 09:30' }), qr/You were at Testing/ ],
	[ 'Where at today at 9?', qa({ mode => 'where_at', timestamp => ts(2026, 11, 7, 9, 5) }), qr/You were at Home/ ],
	[ 'At mode?', qa({ mode => 'at', timestamp => ts(2026, 11, 6, 12) }), qr/You were at Testing/ ],
	[ 'Then mode?', qa({ mode => 'then', timestamp => ts(2026, 11, 6, 12) }), qr/You were at Testing/ ],
	[ 'Was mode?', qa({ mode => 'was', timestamp => ts(2026, 11, 6, 12) }), qr/You were at Testing/ ],
	[ 'Where_at with a count?', qa({ mode => 'where_at', timestamp => ts(2026, 11, 6, 12), count => 2 }), qr/You were at Testing/ ],
	[ 'Where_at, shouted mode.', qa({ mode => ' WHERE_AT ', timestamp => ts(2026, 11, 6, 12) }), qr/You were at Testing/ ],
	[ 'Where_at in the future?', qa({ mode => 'where_at', timestamp => ts(2027, 1, 1, 12) }), qr/You were at Home/ ],
	[ 'Where_at with no moment?', qa({ mode => 'where_at', timestamp => '' }), qr/What moment should I read/ ],
	[ 'Where_at before any fix?', qa({ mode => 'where_at', timestamp => ts(2020, 1, 1, 12) }), qr/I have no place fix yet/ ],
	# distance (25-37)
	[ 'Distance testings from home?', qa({ mode => 'distance', place => 'testings', from => 'home' }), qr/Testings is about 1\.\d km from home\./ ],
	[ 'Distance testing from home?', qa({ mode => 'distance', place => 'testing', from => 'home' }), qr/Testing is about 11\d m from home\./ ],
	[ 'Distance testingser from home?', qa({ mode => 'distance', place => 'testingser', from => 'home' }), qr/Testingser is about 7\.\d km from home\./ ],
	[ 'Distance email_test from home?', qa({ mode => 'distance', place => 'email_test', from => 'home' }), qr/Email Test is about 8\d\d m from home\./ ],
	[ 'Distance home from testing?', qa({ mode => 'distance', place => 'home', from => 'testing' }), qr/Home is about 11\d m from Testing\./ ],
	[ 'Distance testings to here?', qa({ mode => 'distance', place => 'testings' }), qr/Testings is about 1\.\d km from where you are\./ ],
	[ 'Distance again?', qa({ mode => 'distance', place => 'testings', from => 'home' }), qr/Testings is about/ ],
	[ 'Distance with a count?', qa({ mode => 'distance', place => 'testing', from => 'home', count => 4 }), qr/Testing is about 11\d m/ ],
	[ 'Distance with a timestamp?', qa({ mode => 'distance', place => 'testings', from => 'home', timestamp => $now }), qr/from home\./ ],
	[ 'Distance, shouted mode.', qa({ mode => ' DISTANCE ', place => 'testing', from => 'home' }), qr/Testing is about/ ],
	[ 'Distance to an unknown place?', qa({ mode => 'distance', place => 'zzznope', from => 'home' }), qr/could not find one measured place called zzznope/ ],
	[ 'Distance from an unknown place?', qa({ mode => 'distance', place => 'testing', from => 'zzznope' }), qr/could not find one measured place called zzznope/ ],
	[ 'Distance with no place?', qa({ mode => 'distance' }), qr/Which place should I measure to/ ],
	# nearest (38-46)
	[ 'Nearest to testings?', qa({ mode => 'nearest', place => 'testings' }), qr/The nearest measured place is Testing, about 1\.\d km away\./ ],
	[ 'Nearest to home?', qa({ mode => 'nearest', from => 'home' }), qr/The nearest measured place is Testing, about 11\d m away\./ ],
	[ 'Nearest to where I am?', qa({ mode => 'nearest' }), qr/The nearest measured place is Home, about 0 m away\./ ],
	[ 'Closest alias?', qa({ mode => 'closest', from => 'home' }), qr/nearest measured place is Testing/ ],
	[ 'Nearest again?', qa({ mode => 'nearest', place => 'testings' }), qr/about 1\.\d km away/ ],
	[ 'Nearest with a count?', qa({ mode => 'nearest', place => 'testings', count => 9 }), qr/Testing, about/ ],
	[ 'Nearest with a timestamp?', qa({ mode => 'nearest', place => 'testings', timestamp => $now }), qr/Testing/ ],
	[ 'Nearest, shouted mode.', qa({ mode => ' NEAREST ', from => 'home' }), qr/Testing, about 11\d m/ ],
	[ 'Nearest to an unknown place?', qa({ mode => 'nearest', place => 'zzznope' }), qr/could not find one measured place called zzznope/ ],
	# travelled (47-57)
	[ 'Travelled today?', qa({ mode => 'travelled', period => 'today' }), qr/You travelled about 2\.\d km today \(9 fixes\)\./ ],
	[ 'Travelled yesterday?', qa({ mode => 'travelled', period => 'yesterday' }), qr/You travelled about 0 m yesterday \(2 fixes\)\./ ],
	[ 'Travelled this week?', qa({ mode => 'travelled', period => 'this_week' }), qr/You travelled about 2\.\d km this week/ ],
	[ 'Travelled overall?', qa({ mode => 'travelled' }), qr/You travelled about 2\.\d km overall \(13 fixes\)\./ ],
	[ 'Track alias?', qa({ mode => 'track', period => 'today' }), qr/You travelled about/ ],
	[ 'Driven alias?', qa({ mode => 'driven', period => 'today' }), qr/You travelled about/ ],
	[ 'Travelled again?', qa({ mode => 'travelled', period => 'today' }), qr/\(9 fixes\)/ ],
	[ 'Travelled with a count?', qa({ mode => 'travelled', period => 'today', count => 3 }), qr/today \(9 fixes\)/ ],
	[ 'Travelled with a timestamp?', qa({ mode => 'travelled', period => 'today', timestamp => $now }), qr/2\.\d km today/ ],
	[ 'Travelled, shouted mode.', qa({ mode => ' TRAVELLED ', period => 'today' }), qr/You travelled about/ ],
	[ 'Travelled, bogus period?', qa({ mode => 'travelled', period => 'banana' }), qr/could not read that period/ ],
	# places (58-73)
	[ 'Measured places?', qa({ mode => 'places' }), qr/Measured places \(5\): Email Test; Home; Testing; Testings; Testingser\./ ],
	[ 'List alias?', qa({ mode => 'list' }), qr/Measured places \(5\)/ ],
	[ 'Known alias?', qa({ mode => 'known' }), qr/Email Test; Home; Testing/ ],
	[ 'Places, two of them.', qa({ mode => 'places', count => 2 }), qr/Email Test; Home; and 3 more\./ ],
	[ 'Places, twenty asked.', qa({ mode => 'places', count => 20 }), qr/Testingser\./ ],
	[ 'Places, bogus count?', qa({ mode => 'places', count => 'banana' }), qr/Measured places \(5\)/ ],
	[ 'Places matching testingser?', qa({ mode => 'places', q => 'testingser' }), qr/Measured places \(1\): Testingser\./ ],
	[ 'Places matching testing?', qa({ mode => 'places', q => 'testing' }), qr/Measured places \(3\): Testing; Testings; Testingser\./ ],
	[ 'Places visited today?', qa({ mode => 'places', period => 'today' }), qr/Places visited today \(3\): Home; Testings; Testing\./ ],
	[ 'Places visited yesterday?', qa({ mode => 'places', period => 'yesterday' }), qr/Places visited yesterday \(2\): Testingser; Testing\./ ],
	[ 'Visited alias, today?', qa({ mode => 'visited', period => 'today' }), qr/Places visited today/ ],
	[ 'Places with a timestamp?', qa({ mode => 'places', timestamp => $now }), qr/Measured places \(5\)/ ],
	[ 'Places, shouted mode.', qa({ mode => ' PLACES ' }), qr/Measured places/ ],
	[ 'Places matching nothing?', qa({ mode => 'places', q => 'zzznope' }), qr/No measured places match\./ ],
	[ 'Places, bogus period?', qa({ mode => 'places', period => 'banana' }), qr/could not read that period/ ],
	[ 'Places visited again?', qa({ mode => 'places', period => 'today' }), qr/Home; Testings; Testing/ ],
	# most_visited (74-81)
	[ 'Most visited places?', qa({ mode => 'most_visited' }), qr/Most visited places: Testing \(3 visits\); Home \(2 visits\); Testings \(1 visit\)\./ ],
	[ 'Most visited, one of them.', qa({ mode => 'most_visited', count => 1 }), qr/Testing \(3 visits\); and 2 more\./ ],
	[ 'Most visited, twenty asked.', qa({ mode => 'most_visited', count => 20 }), qr/Testings \(1 visit\)\./ ],
	[ 'Most alias?', qa({ mode => 'most' }), qr/Most visited places: Testing/ ],
	[ 'Popular alias?', qa({ mode => 'popular' }), qr/Most visited places/ ],
	[ 'Most visited again?', qa({ mode => 'most_visited' }), qr/Home \(2 visits\)/ ],
	[ 'Most visited with a timestamp?', qa({ mode => 'most_visited', timestamp => $now }), qr/Testing \(3 visits\)/ ],
	[ 'Most visited, shouted mode.', qa({ mode => ' MOST_VISITED ' }), qr/Most visited places/ ],
	# place (82-95)
	[ 'One place, testing?', qa({ mode => 'place', place => 'testing' }), qr/Testing is at 42\.971, -82\.4/ ],
	[ 'One place again?', qa({ mode => 'place', place => 'testing' }), qr/about 11\d m from home/ ],
	[ 'One place, testings?', qa({ mode => 'place', place => 'testings' }), qr/Testings is at 42\.98, -82\.4/ ],
	[ 'One place, testings distance?', qa({ mode => 'place', place => 'testings' }), qr/about 1\.\d km from home/ ],
	[ 'One place, testingser?', qa({ mode => 'place', place => 'testingser' }), qr/Testingser is at 42\.9, -82\.4/ ],
	[ 'One place, testingser distance?', qa({ mode => 'place', place => 'testingser' }), qr/about 7\.\d km from home/ ],
	[ 'One place, visits?', qa({ mode => 'place', place => 'testing' }), qr/3 visits/ ],
	[ 'One place, fixes?', qa({ mode => 'place', place => 'testing' }), qr/\d+ fixes recorded/ ],
	[ 'Find alias?', qa({ mode => 'find', place => 'testing' }), qr/Testing is at/ ],
	[ 'Search alias?', qa({ mode => 'search', place => 'testings' }), qr/Testings is at/ ],
	[ 'Detail alias?', qa({ mode => 'detail', q => 'testing' }), qr/Testing is at/ ],
	[ 'Place by app?', qa({ mode => 'place', app => 'testing' }), qr/Testing is at/ ],
	[ 'Place, unknown?', qa({ mode => 'place', place => 'zzznope' }), qr/could not find one measured place called zzznope/ ],
	[ 'Place, ambiguous?', qa({ mode => 'place', place => 'test' }), qr/More than one measured place matches test: Testing, Testings, Testingser/ ],
	# route (96-106)
	[ 'Today route?', qa({ mode => 'route', period => 'today' }), qr/Today route: Home at 08:00 AM, then Testing at 08:20 AM, then Testings at 08:40 AM, then Home at 09:00 AM\./ ],
	[ 'Route, default period?', qa({ mode => 'route' }), qr/Today route:/ ],
	[ 'Route again?', qa({ mode => 'route', period => 'today' }), qr/then Testings at 08:40 AM/ ],
	[ 'Route yesterday?', qa({ mode => 'route', period => 'yesterday' }), qr/Yesterday route: Testing at 09:00 AM, then Testingser at 03:00 PM\./ ],
	[ 'Day route alias?', qa({ mode => 'day_route', period => 'today' }), qr/Today route:/ ],
	[ 'Journey alias?', qa({ mode => 'journey', period => 'today' }), qr/Today route:/ ],
	[ 'Route with a count?', qa({ mode => 'route', period => 'today', count => 2 }), qr/then Testing at 08:20 AM/ ],
	[ 'Route with a timestamp?', qa({ mode => 'route', period => 'today', timestamp => $now }), qr/Home at 09:00 AM/ ],
	[ 'Route, shouted mode.', qa({ mode => ' ROUTE ', period => 'today' }), qr/Today route:/ ],
	[ 'Route this week?', qa({ mode => 'route', period => 'this_week' }), qr/This week route:/ ],
	[ 'Route, bogus period?', qa({ mode => 'route', period => 'banana' }), qr/could not read that period/ ],
	# trips (107-115)
	[ 'Trips today?', qa({ mode => 'trips', period => 'today' }), qr/Trips today \(3\):/ ],
	[ 'Trips today names?', qa({ mode => 'trips', period => 'today', count => 20 }), qr/Home at.*/s ],
	[ 'Trips today, testing?', qa({ mode => 'trips', period => 'today', count => 20 }), qr/Testing at.*\n|Testing at.*;.*Testings/s ],
	[ 'Trips yesterday?', qa({ mode => 'trips', period => 'yesterday' }), qr/Trips yesterday \(2\):/ ],
	[ 'Trips overall?', qa({ mode => 'trips', count => 20 }), qr/Trips overall \(6\):/ ],
	[ 'Trips, one of them.', qa({ mode => 'trips', period => 'today', count => 1 }), qr/Trips today \(3\): .*; and 2 more\./s ],
	[ 'Trips again?', qa({ mode => 'trips', period => 'today' }), qr/Trips today \(3\)/ ],
	[ 'Trips with a timestamp?', qa({ mode => 'trips', period => 'today', timestamp => $now }), qr/Trips today/ ],
	[ 'Trips, shouted mode.', qa({ mode => ' TRIPS ', period => 'today' }), qr/Trips today/ ],
	# branches (116-124)
	[ 'Cached branches?', qa({ mode => 'branches' }), qr/Cached branch searches: testingmart: 2 branches, nearest Testing Mart North/ ],
	[ 'Branches again?', qa({ mode => 'branches' }), qr/testingshop: 1 branch, nearest Testing Shop/ ],
	[ 'Branches for one brand?', qa({ mode => 'branches', brand => 'testingmart' }), qr/testingmart: 2 branches/ ],
	[ 'Branches, other brand?', qa({ mode => 'branches', brand => 'testingshop' }), qr/testingshop: 1 branch/ ],
	[ 'Branches, unknown brand?', qa({ mode => 'branches', brand => 'zzznope' }), qr/No branch searches are cached\./ ],
	[ 'Branch alias?', qa({ mode => 'branch' }), qr/Cached branch searches:/ ],
	[ 'Branches, one of them.', qa({ mode => 'branches', count => 1 }), qr/testingmart: 2 branches.*and 1 more/s ],
	[ 'Branches with a timestamp?', qa({ mode => 'branches', timestamp => $now }), qr/Cached branch searches/ ],
	[ 'Branches, shouted mode.', qa({ mode => ' BRANCHES ' }), qr/Cached branch searches/ ],
	# duties (125-131)
	[ 'Home-plate duties?', qa({ mode => 'duties' }), qr/Home-plate duties \(3\):/ ],
	[ 'Duties name music stop?', qa({ mode => 'duties', count => 20 }), qr/Music: stop outside/ ],
	[ 'Duties name music start?', qa({ mode => 'duties', count => 20 }), qr/Music: start within/ ],
	[ 'Duties name testing record?', qa({ mode => 'duties', count => 20 }), qr/Testing: record outside/ ],
	[ 'Duties, one of them.', qa({ mode => 'duties', count => 1 }), qr/Home-plate duties \(3\): .*; and 2 more\./s ],
	[ 'Plates alias?', qa({ mode => 'plates' }), qr/Home-plate duties \(3\)/ ],
	[ 'Duties, shouted mode.', qa({ mode => ' DUTIES ' }), qr/Home-plate duties/ ],
	# counts (132-141)
	[ 'Counts today?', qa({ mode => 'counts', period => 'today' }), qr/Travel holds 9 fixes today; 5 measured places; 3 home-plate duties; 3 trips today\./ ],
	[ 'Counts yesterday?', qa({ mode => 'counts', period => 'yesterday' }), qr/Travel holds 2 fixes yesterday; 5 measured places; 3 home-plate duties; 2 trips yesterday\./ ],
	[ 'Counts overall?', qa({ mode => 'counts' }), qr/Travel holds 13 fixes overall; 5 measured places; 3 home-plate duties; 6 trips overall\./ ],
	[ 'Summary alias?', qa({ mode => 'summary', period => 'today' }), qr/Travel holds 9 fixes today/ ],
	[ 'Status alias?', qa({ mode => 'status', period => 'today' }), qr/3 trips today\./ ],
	[ 'Totals alias?', qa({ mode => 'totals', period => 'today' }), qr/5 measured places/ ],
	[ 'Counts again?', qa({ mode => 'counts', period => 'today' }), qr/9 fixes today/ ],
	[ 'Counts with a timestamp?', qa({ mode => 'counts', period => 'today', timestamp => $now }), qr/Travel holds 9 fixes/ ],
	[ 'Counts, shouted mode.', qa({ mode => ' COUNTS ', period => 'today' }), qr/Travel holds/ ],
	[ 'Counts, bogus period?', qa({ mode => 'counts', period => 'banana' }), qr/could not read that period/ ],
	# left_home (142-147)
	[ 'Last left home?', qa({ mode => 'left_home' }), qr/You last left home on/ ],
	[ 'Last left home names?', qa({ mode => 'left_home', count => 20 }), qr/You last left home on Saturday, November 07 2026 at 08:40am\./ ],
	[ 'Leave alias?', qa({ mode => 'leave' }), qr/You last left home on/ ],
	[ 'Departure alias?', qa({ mode => 'departure' }), qr/You last left home on/ ],
	[ 'Left_home with a timestamp?', qa({ mode => 'left_home', timestamp => $now }), qr/last left home/ ],
	[ 'Left_home, shouted mode.', qa({ mode => ' LEFT_HOME ' }), qr/You last left home on/ ],
	# looks (148-153)
	[ 'Saved looks?', qa({ mode => 'looks' }), qr/Saved looks \(1\): Home ground/ ],
	[ 'Look alias?', qa({ mode => 'look' }), qr/Saved looks \(1\)/ ],
	[ 'Saved maps alias?', qa({ mode => 'saved_maps' }), qr/Saved looks \(1\)/ ],
	[ 'Looks matching temp?', qa({ mode => 'looks', place => 'home' }), qr/Saved looks \(1\): Home ground/ ],
	[ 'Looks matching nothing?', qa({ mode => 'looks', place => 'zzznope' }), qr/No saved Travel looks yet\./ ],
	[ 'Looks, shouted mode.', qa({ mode => ' LOOKS ' }), qr/Saved looks \(1\)/ ],
	# usual_paths and once (154-161)
	[ 'Usual paths?', qa({ mode => 'usual_paths' }), qr/Usual paths \(1\): Testing \(3 days\)\./ ],
	[ 'Usual alias?', qa({ mode => 'usual' }), qr/Usual paths/ ],
	[ 'Paths alias?', qa({ mode => 'paths' }), qr/Usual paths/ ],
	[ 'Usual paths, shouted mode.', qa({ mode => ' USUAL_PATHS ' }), qr/Usual paths/ ],
	[ 'One-time spots?', qa({ mode => 'once' }), qr/One-time spots \(3\): Home; Testings; Testingser\./ ],
	[ 'One-time alias?', qa({ mode => 'one_time' }), qr/One-time spots/ ],
	[ 'Once spots alias?', qa({ mode => 'only_once' }), qr/One-time spots/ ],
	[ 'Once, shouted mode.', qa({ mode => ' ONCE ' }), qr/One-time spots/ ],
	# edges (162-170)
	[ 'A mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that travel question/ ],
	[ 'Weather is not a travel read.', qa({ mode => 'weather' }), qr/Weather at a place is weather/ ],
	[ 'A person is not a travel read.', qa({ mode => 'person' }), qr/person.*visits are history|visits are history/ ],
	[ 'History mode declines.', qa({ mode => 'history' }), qr/visits are history/ ],
	[ 'A person argument declines.', qa({ mode => 'now', person => 'testing' }), qr/visits are history/ ],
	[ 'No place named for place mode.', qa({ mode => 'place', place => '' }), qr/Which measured place did you mean/ ],
	[ 'Distance with no place asks.', qa({ mode => 'distance', place => '' }), qr/Which place should I measure to/ ],
	[ 'Nearest to a bogus place?', qa({ mode => 'nearest', place => 'zzznope' }), qr/could not find one measured place called zzznope/ ],
	[ 'Place with no name asks.', qa({ mode => 'place' }), qr/Which measured place did you mean/ ],
);

# One entry above asks for a place through the mode filter; the empty-place
# statements below carry the asks directly, as the mode would.
is(scalar @reads, 170, 'the hundred and seventy travel read statements are present (counted with commands below)');

foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_travel_answer($args);
	my $refused = refused_args($args);
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ commands
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	my $plan = help::travel_intent_plan('stop the music when I leave home');
	is($plan->{'app'} // '', 'travel', 'stop music on leaving plans the travel app');
	is($plan->{'do'} // '', 'leave_duty', 'as a leave_duty');
	is($plan->{'params'}->{'app'} // '', 'music', 'for the music app');
	is($plan->{'params'}->{'action'} // '', 'stop', 'to stop it');
	is($plan->{'params'}->{'placement'} // '', 'outside', 'on leaving');
	is($plan->{'params'}->{'latitude'} // '', '42.97', 'on the home plate ground');
	is($plan->{'params'}->{'radius'} // '', '200', 'at the route reach');
	command('stop the music when I leave home');

	$plan = help::travel_intent_plan('turn the music off when I leave home');
	is($plan->{'params'}->{'action'} // '', 'stop', 'turn off is a stop');
	command('turn the music off when I leave home');
	$plan = help::travel_intent_plan('when I leave home, stop the music');
	is($plan->{'params'}->{'placement'} // '', 'outside', 'when-first leaving is outside');
	is($plan->{'params'}->{'app'} // '', 'music', 'when-first names music');
	command('when I leave home, stop the music');
	$plan = help::travel_intent_plan('when I leave the house, turn the music off');
	is($plan->{'params'}->{'action'} // '', 'stop', 'house leaving turn off is a stop');
	command('when I leave the house, turn the music off');
	$plan = help::travel_intent_plan('start the testingser when I arrive at home');
	is($plan->{'params'}->{'action'} // '', 'start', 'arrive start is a start');
	is($plan->{'params'}->{'placement'} // '', 'within', 'on arriving');
	command('start the testingser when I arrive at home');
	$plan = help::travel_intent_plan('stop the music when I leave testing');
	is($plan->{'params'}->{'latitude'} // '', '42.971', 'on the testing ground');
	is($plan->{'params'}->{'longitude'} // '', '-82.4', 'at the testing longitude');
	command('stop the music when I leave testing');
	$plan = help::travel_intent_plan('record the testings when I arrive at testings');
	is($plan->{'params'}->{'action'} // '', 'record', 'arrive record is a record');
	is($plan->{'params'}->{'latitude'} // '', '42.98', 'on the testings ground');
	command('record the testings when I arrive at testings');
	$plan = help::travel_intent_plan('play the testing when I arrive home');
	is($plan->{'params'}->{'action'} // '', 'start', 'play on arriving is a start');
	command('play the testing when I arrive home');

	$plan = help::travel_intent_plan('show testing on the map');
	ok(!$plan, 'open-the-map declines (show_place owns it)');
	command('decline show testing on the map');
	$plan = help::travel_intent_plan('where am I now');
	ok(!$plan, 'a where read declines');
	command('decline where am I now');
	$plan = help::travel_intent_plan('what is the weather at testing');
	ok(!$plan, 'weather at a place declines (weather owns it)');
	command('decline weather at testing');
	$plan = help::travel_intent_plan('when did I last see testing');
	ok(!$plan, 'a person visit declines (history owns it)');
	command('decline when did I last see testing');
	$plan = help::travel_intent_plan('stop the music');
	ok(!$plan, 'a duty with no departure declines');
	command('decline stop the music with no trigger');
	$plan = help::travel_intent_plan('stop the music when I leave zzznope');
	ok(!$plan, 'a duty on unknown ground declines');
	command('decline stop music leaving unknown ground');
	$plan = help::travel_intent_plan('turn the volume up when I leave home');
	ok(!$plan, 'a volume duty declines (the sound app owns volume)');
	command('decline volume duty');
	$plan = help::travel_intent_plan('how many places have I measured');
	ok(!$plan, 'a counts read declines');
	command('decline counts read');
	$plan = help::travel_intent_plan('stop the music when I leave home please');
	is($plan->{'params'}->{'action'} // '', 'stop', 'trailing please still plans');
	command('stop music leaving home please');
}

is(scalar(@reads) + scalar(@commands), 187, 'a hundred and eighty-seven travel statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'travel_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds travel_query');
like($tool->{'desc'} // '', qr/measured places/, 'its words name the measured places');
ok($tool && ($tool->{'args'} // {})->{'place'}, 'it takes a place');
my ($fallback) = grep { ($_->{'name'} // '') eq 'travel_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('travel_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/travel_query'}, 'action_37739', 'the travel route names its action');
ok(defined &main::Manager::action_37739, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/travel_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'travel_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/travel_query => \{ path => '\/manager\/help\/travel_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?travel_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/travel_query');
$c->req->url->query({ mode => 'now', timestamp => $now });
&main::Manager::action_37739($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/You are at Home/, 'with the latest fix place');

$c = $controller->('/manager/help/travel_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37739($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();

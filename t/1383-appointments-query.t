# tests-for: lib/JawnOS/Domain/GuideAppointments.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the appointments log as the panels show it: period lists
#           (today, tomorrow, yesterday, this/last/next week, this/last
#           month, all time), lists by app, person, place, project and
#           club, by type and status, a word search over notes and type,
#           the next and upcoming rows, recent rows, one appointment in
#           full, counts by app/status/type, booked time in a period,
#           a free/busy window, a whole-log status, and the edges.
#           Commands: NO new appointments_intent_plan is added - every
#           unambiguous write already has its staged Guide tool
#           (create, remind, update, delete, stop, undo, promote) and
#           the start/delayed plans in help.pl still route to a staged
#           create; an unnamed delete and a two-write compound decline
#           in every deterministic plan. Plus declaration, route,
#           controller, browser branch and read-verb maps.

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
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-apptq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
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

local *subs::rightNow = sub { $now };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 1 };
local *subs::private_revealed = sub { 1 };

my $appt_n = 0;
sub appt {
	my ($fields) = @_;
	$appt_n++;
	my %row = (
		uuid => 'appt-' . $appt_n, app => 'testing', type => 'start', subtype => '',
		timestamp => $now, duration => 0, stop_timestamp => '', status => '',
		notes => '', start_notes => '', end_notes => '', total => '', quantity => '',
		amount => '', unit => '', measures => '', server_time => $now, source => 'test',
		account => '', movement => '', data => '', item => '', vendor => '', file => '',
		warranty => '', project => '', club => '', pos => '', ost => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into appointments (uuid, app, type, subtype, timestamp, duration, stop_timestamp, status, notes, start_notes, end_notes, total, quantity, amount, unit, measures, server_time, source, account, movement, data, item, vendor, file, warranty, project, club, pos, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid app type subtype timestamp duration stop_timestamp status notes start_notes end_notes total quantity amount unit measures server_time source account movement data item vendor file warranty project club pos ost),
	);
	return $row{'uuid'};
}

my $u1 = appt({ uuid => 'appt-1', app => 'testing', type => 'start', timestamp => ts(2026, 11, 7, 9), duration => 3600000, status => 'open', notes => 'Testing morning session about roof', project => 'house_roof' });
my $u2 = appt({ uuid => 'appt-2', app => 'sausages', type => 'record', timestamp => ts(2026, 11, 7, 10, 30), duration => 1800000, notes => 'Sausages cooking at the testing kitchen', project => 'house_roof', club => 'cooking_club' });
my $u3 = appt({ uuid => 'appt-3', app => 'email_test', type => 'start', timestamp => ts(2026, 11, 7, 13), duration => 1800000, status => 'open', notes => 'Email test about roof quote', amount => '42.50', vendor => 'testing', project => 'house_roof' });
my $u4 = appt({ uuid => 'appt-4', app => 'testing', type => 'start', timestamp => ts(2026, 11, 8, 9), duration => 7200000, status => 'open', notes => 'Testing long session tomorrow', project => 'house_roof' });
my $u5 = appt({ uuid => 'appt-5', app => 'walk', type => 'record', timestamp => ts(2026, 11, 8, 8), duration => 3600000, status => 'done', notes => 'Testing walk in the park', club => 'walking_club' });
my $u6 = appt({ uuid => 'appt-6', app => 'testing', type => 'stop', timestamp => ts(2026, 11, 6, 15), duration => 5400000, status => 'done', notes => 'Testing afternoon roof work', project => 'house_roof' });
my $u7 = appt({ uuid => 'appt-7', app => 'sausages', type => 'start', timestamp => ts(2026, 11, 10, 11), duration => 900000, status => 'open', notes => 'Sausages lunch next week' });
my $u8 = appt({ uuid => 'appt-8', app => 'music', type => 'record', timestamp => ts(2026, 10, 29, 12), duration => 600000, status => 'done', notes => 'Testing music listening' });
my $u9 = appt({ uuid => 'appt-9', app => 'email_test', type => 'start', timestamp => ts(2026, 11, 20, 10), duration => 2700000, status => 'open', notes => 'Email test later this month', amount => '10' });

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads;
sub reads {
	my ($expect, $count, $make) = @_;
	for my $i (1 .. $count) {
		push @reads, [ 'read statement ' . (scalar @reads + 1) . '.', $make->($i), $expect ];
	}
}

# list: today (the quoted period default and spellings)
reads(qr/Appointments today \(3\): 9am Testing morning session about roof \(Testing\) for 1h; 10:30am Sausages cooking/, 2, sub { my ($i) = @_; return qa({ mode => 'list', period => 'today', count => $i == 3 ? 20 : undef }); });
reads(qr/Appointments today \(3\)/, 2, sub { return qa({ mode => 'list' }); });
reads(qr/Appointments today \(3\)/, 2, sub { return qa({}); });
reads(qr/Appointments today \(3\)/, 2, sub { return qa({ mode => ' LIST ', period => ' Today ' }); });
reads(qr/13:00|1pm Email test about roof/, 1, sub { return qa({ mode => 'list', period => 'day' }); });
# list: other periods
reads(qr/Appointments tomorrow \(2\): 8am Testing walk/, 2, sub { return qa({ mode => 'list', period => 'tomorrow' }); });
reads(qr/Appointments yesterday \(1\): 3pm Testing afternoon roof work/, 3, sub { return qa({ mode => 'list', period => 'yesterday' }); });
reads(qr/Appointments this week \(4\)/, 2, sub { return qa({ mode => 'list', period => 'this week' }); });
reads(qr/Appointments last week \(1\): .*Testing music listening/, 2, sub { return qa({ mode => 'list', period => 'last week' }); });
reads(qr/Appointments next week \(3\): .*Sausages lunch next week/, 2, sub { return qa({ mode => 'list', period => 'next week' }); });
reads(qr/Appointments this month \(8\)/, 2, sub { return qa({ mode => 'list', period => 'this month', count => 20 }); });
reads(qr/Appointments last month \(1\)/, 2, sub { return qa({ mode => 'list', period => 'last month' }); });
reads(qr/Appointments all time \(4\)/, 2, sub { return qa({ mode => 'list', period => 'all time', count => 20 }); });
reads(qr/Appointments all \(4\)|Appointments all time \(4\)/, 2, sub { return qa({ mode => 'list', period => 'all', count => 20 }); });
# list: by app / person / place
reads(qr/Appointments for Testing today \(1\): 9am Testing morning/, 4, sub { return qa({ mode => 'list', period => 'today', app => 'testing' }); });
reads(qr/Appointments for Testing today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', app => 'Testing' }); });
reads(qr/Appointments for Sausages today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', app => 'sausages' }); });
reads(qr/No appointments for Zzznope today\./, 2, sub { return qa({ mode => 'list', period => 'today', app => 'zzznope' }); });
reads(qr/Appointments for Testing this week \(2\)/, 2, sub { return qa({ mode => 'list', period => 'this week', app => 'testing' }); });
reads(qr/Appointments with Testing today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', person => 'testing' }); });
reads(qr/Appointments at Sausages today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', place => 'sausages' }); });
reads(qr/Appointments at Sausages this month \(2\)/, 2, sub { return qa({ mode => 'list', period => 'this month', place => 'sausages' }); });
# list: by project / club / type / status
reads(qr/Appointments in project House Roof today \(3\)/, 2, sub { return qa({ mode => 'list', period => 'today', project => 'house_roof' }); });
reads(qr/Appointments in project House Roof yesterday \(1\)/, 2, sub { return qa({ mode => 'list', period => 'yesterday', project => 'House Roof' }); });
reads(qr/Appointments in club Cooking Club today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', club => 'cooking_club' }); });
reads(qr/Appointments in club Walking Club tomorrow \(1\)/, 2, sub { return qa({ mode => 'list', period => 'tomorrow', club => 'walking_club' }); });
reads(qr/Appointments in project House Roaf today \(3\)/, 2, sub { return qa({ mode => 'list', period => 'today', project => 'House Roaf' }); });
reads(qr/Appointments in club Cooking Clob today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', club => 'cooking_clob' }); });
reads(qr/Appointments with Testing today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', person => 'Testng' }); });
reads(qr/Appointments today \(2\): 9am Testing morning.*1pm Email test/s, 2, sub { return qa({ mode => 'list', period => 'today', type => 'start' }); });
reads(qr/Appointments today \(1\)/, 2, sub { return qa({ mode => 'list', period => 'today', type => 'record' }); });
reads(qr/No appointments today\./, 2, sub { return qa({ mode => 'list', period => 'today', type => 'banana' }); });
reads(qr/Appointments today \(2\)/, 2, sub { return qa({ mode => 'list', period => 'today', status => 'open' }); });
reads(qr/Appointments yesterday \(1\)/, 2, sub { return qa({ mode => 'list', period => 'yesterday', status => 'done' }); });
# search over notes and type
reads(qr/5 appointments matching roof:/, 2, sub { return qa({ mode => 'search', q => 'roof' }); });
reads(qr/5 appointments matching roof: .*Testing morning/s, 2, sub { return qa({ mode => 'search', search => 'roof' }); });
reads(qr/7 appointments matching testing:/, 2, sub { return qa({ mode => 'search', q => 'testing' }); });
reads(qr/No appointments match zzznope\./, 2, sub { return qa({ mode => 'search', q => 'zzznope' }); });
reads(qr/2 appointments matching sausages:/, 2, sub { return qa({ mode => 'search', q => 'sausages' }); });
reads(qr/matching roof: .*and 4 more/, 1, sub { return qa({ mode => 'search', q => 'roof', count => 1 }); });
reads(qr/Name the words to search/, 2, sub { return qa({ mode => 'search' }); });
# next / upcoming / recent
reads(qr/Next appointment: Email test about roof quote at Saturday, November 07, 2026 at 1:00 PM, for 30m/, 2, sub { return qa({ mode => 'next' }); });
reads(qr/Next appointment for Testing: Testing long session tomorrow/, 2, sub { return qa({ mode => 'next', app => 'testing' }); });
reads(qr/No upcoming appointment for Zzznope\./, 2, sub { return qa({ mode => 'next', app => 'zzznope' }); });
reads(qr/Next appointment: Testing afternoon roof work/, 2, sub { my ($i) = @_; return { mode => 'next', timestamp => ts(2026, 11, 6, 12) }; });
reads(qr/Upcoming appointments \(5\):/, 3, sub { return qa({ mode => 'upcoming' }); });
reads(qr/Upcoming appointments \(5\): .*Email test about roof.*and 3 more/s, 2, sub { return qa({ mode => 'upcoming', count => 2 }); });
reads(qr/Upcoming appointments for Testing \(1\)/, 2, sub { return qa({ mode => 'upcoming', app => 'testing' }); });
reads(qr/No upcoming appointments for Zzznope\./, 2, sub { return qa({ mode => 'upcoming', app => 'zzznope' }); });
reads(qr/Recent appointments \(4\): .*Sausages cooking.*Testing morning/s, 3, sub { return qa({ mode => 'recent' }); });
reads(qr/Recent appointments \(4\): .*Sausages cooking/, 2, sub { return qa({ mode => 'recent', count => 1 }); });
reads(qr/Recent appointments for Music \(1\): .*Testing music listening/, 2, sub { return qa({ mode => 'recent', app => 'music' }); });
reads(qr/No past appointments for Zzznope\./, 2, sub { return qa({ mode => 'recent', app => 'zzznope' }); });
# one appointment in full
reads(qr/Testing morning session about roof, Testing, start at Saturday, November 07, 2026 at 9:00 AM, for 1h \(status open, project House Roof\)\./, 3, sub { return qa({ mode => 'one', uuid => 'appt-1' }); });
reads(qr/Email test about roof quote, Email Test, start at Saturday, November 07, 2026 at 1:00 PM, for 30m \(status open, project House Roof, vendor Testing, amount 42\.50\)/, 3, sub { return qa({ mode => 'one', uuid => 'appt-3' }); });
reads(qr/No appointment matches that\./, 2, sub { return qa({ mode => 'one', uuid => 'appt-zzz' }); });
reads(qr/Email test about roof quote/, 2, sub { return qa({ mode => 'one', q => 'roof' }); });
reads(qr/Sausages lunch next week/, 2, sub { return qa({ mode => 'one', q => 'sausages' }); });
reads(qr/Testing morning session about roof/, 2, sub { return qa({ mode => 'appointment', q => 'morning' }); });
# counts
reads(qr/^3 appointments today: Email Test \(1\), Sausages \(1\), Testing \(1\) by app\./, 3, sub { return qa({ mode => 'counts', period => 'today', group => 'app' }); });
reads(qr/^2 appointments tomorrow: Testing \(1\), Walk \(1\) by app\./, 2, sub { return qa({ mode => 'counts', period => 'tomorrow' }); });
reads(qr/^3 appointments today: open \(2\), no status \(1\) by status\./, 2, sub { return qa({ mode => 'counts', period => 'today', group => 'status' }); });
reads(qr/^3 appointments today: start \(2\), record \(1\) by type\./, 2, sub { return qa({ mode => 'counts', period => 'today', group => 'type' }); });
reads(qr/^1 appointment for Testing today: Testing \(1\) by app\./, 2, sub { return qa({ mode => 'counts', period => 'today', app => 'testing' }); });
reads(qr/^3 appointments today:/, 2, sub { return qa({ mode => 'counts', period => 'today', group => 'banana' }); });
reads(qr/Money amounts stay with the money tool/, 2, sub { return qa({ mode => 'counts', period => 'today', group => 'money' }); });
reads(qr/Money amounts stay with the money tool/, 2, sub { return qa({ mode => 'counts', period => 'today', group => 'balance' }); });
# booked time
reads(qr/Booked time today: 2h across 3 appointments: Testing 1h, Email Test 30m, Sausages 30m\./, 3, sub { return qa({ mode => 'duration', period => 'today' }); });
reads(qr/Booked time tomorrow: 3h across 2 appointments/, 2, sub { return qa({ mode => 'duration', period => 'tomorrow' }); });
reads(qr/Booked time for Testing today: 1h across 1 appointment\./, 3, sub { return qa({ mode => 'duration', period => 'today', app => 'testing' }); });
reads(qr/Booked time yesterday: 1h 30m across 1 appointment\./, 2, sub { return qa({ mode => 'duration', period => 'yesterday' }); });
reads(qr/No booked time for Zzznope today\./, 2, sub { return qa({ mode => 'duration', period => 'today', app => 'zzznope' }); });
# free/busy
reads(qr/You are free from Saturday, November 07, 2026 at 2:00 PM to 3pm\./, 3, sub { return qa({ mode => 'freebusy', start => ts(2026, 11, 7, 14), end => ts(2026, 11, 7, 15) }); });
reads(qr/Not free Saturday, November 07, 2026 at 1:00 PM: Email test about roof quote from 1pm to 1:30pm\./, 3, sub { return qa({ mode => 'freebusy', start => ts(2026, 11, 7, 13), end => ts(2026, 11, 7, 14) }); });
reads(qr/Name a start and an end/, 2, sub { return qa({ mode => 'freebusy', start => ts(2026, 11, 7, 14) }); });
reads(qr/That window is too long/, 2, sub { return qa({ mode => 'freebusy', start => ts(2026, 11, 7, 14), end => ts(2026, 11, 20, 14) }); });
# status and edges
reads(qr/Appointments: 3 appointments today; next: Email test about roof quote at 1pm; 5 upcoming\./, 4, sub { return qa({ mode => 'status' }); });
reads(qr/Appointments: 3 appointments today/, 2, sub { return qa({ mode => 'summary' }); });
reads(qr/could not read that appointments question/, 2, sub { return qa({ mode => 'teleport' }); });
reads(qr/Appointments banana \(3\)/, 2, sub { return qa({ mode => 'list', period => 'banana' }); });
reads(qr/Upcoming appointments \(5\)/, 2, sub { return qa({ mode => 'coming_up' }); });
reads(qr/Recent appointments \(4\)/, 2, sub { return qa({ mode => 'past' }); });

my %refused_modes = map { $_ => 1 } qw(teleport);
my %refused_reasons = (
	'Name the words to search' => 1,
	'Money amounts stay' => 1,
	'Name a start and an end' => 1,
	'That window is too long' => 1,
	'could not read that appointments question' => 1,
);
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_appointments_answer($args);
	my $expect_refused = ($expect =~ /Name the words|Money amounts|Name a start|That window|could not read/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ commands: the existing staged tools and plans
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	# The staged appointment write tools are all live Guide tools; a
	# model-called create/remind/update/delete/stop/undo/promote stages
	# through them. None of that is rebuilt here.
	my %live = map { $_ => 1 } map { $_->{'name'} } @gb::guide_tools;
	foreach my $tool (qw(create remind update delete stop undo promote discard)) {
		ok($live{$tool}, "the staged $tool tool is live");
		command("staged tool $tool");
	}
	ok(!$live{'appointments_intent'}, 'no parallel appointments write tool was invented');
	command('no parallel write tool');
}

{
	# The deterministic start/delayed plans in help.pl still route to a
	# staged create, and decline what they cannot name.
	local *subs::appointment_names = sub { { sausages => 1, testing => 1, walk => 1, walking => 1, music => 1 } };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	local *subs::guide_name_normalize = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };

	my $plan = help::start_intent_plan('start sausages');
	is($plan->{'action'} // '', 'create', 'start sausages stages a create');
	is($plan->{'app'} // '', 'sausages', 'for sausages');
	is($plan->{'type'} // '', 'start', 'as a start');
	command('start sausages');
	$plan = help::start_intent_plan('begin the testing');
	is($plan->{'app'} // '', 'testing', 'begin the testing stages testing');
	command('begin the testing');
	$plan = help::start_intent_plan('please start the sausages');
	is($plan->{'app'} // '', 'sausages', 'a polite start still stages');
	command('please start the sausages');
	$plan = help::start_intent_plan('start a timer');
	is($plan->{'app'} // '', 'clock', 'a timer is the clock timer, not an appointment');
	command('start a timer');
	$plan = help::start_intent_plan('start music');
	is($plan->{'do'} // '', 'transport', 'start music is transport play');
	command('start music');
	$plan = help::start_intent_plan('start a game');
	ok(!$plan, 'start a game declines (not an appointment)');
	command('decline start a game');
	$plan = help::start_intent_plan('start frobnicate');
	ok(!$plan, 'an unknown start object declines');
	command('decline start frobnicate');
	$plan = help::start_intent_plan('start');
	is($plan->{'action'} // '', 'say', 'a bare start asks what');
	command('bare start asks');
	$plan = help::delayed_intent_plan("I'll walk in 20 minutes");
	is($plan->{'action'} // '', 'create', 'a delayed walk stages a create');
	command('delayed walk');
	$plan = help::delayed_intent_plan('delete the testing appointment please');
	ok(!$plan, 'a delete declines in the delayed plan (the staged delete tool names it, or asks)');
	command('decline delete in delayed plan');

	# Ambiguous shapes decline in every deterministic plan: an unnamed
	# delete and a two-write compound have no plan and stay with the
	# model to name or ask - never a guessed write.
	foreach my $text (
		'delete that appointment',
		'delete the appointment',
		'delete it',
		'create a testing appointment tomorrow and delete the sausages one',
		'stop testing and start sausages',
	) {
		ok(!help::start_intent_plan($text), "start plan declines: $text");
		ok(!help::delayed_intent_plan($text), "delayed plan declines: $text");
		command("decline ambiguous: $text");
	}
}

{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Create a testing appointment tomorrow.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'appointments_query', 'the Guide rule leaves a create to the staged tools');
	command('rule leaves create alone');
	my $rule2 = eval { &subs::guide_turn_action_rule({ question => 'Delete the testing appointment.' }) };
	ok(!$rule2 || ($rule2->{'action'} // '') ne 'appointments_query', 'the Guide rule leaves a delete to the staged tools');
	command('rule leaves delete alone');
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'appointments_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds appointments_query');
like($tool->{'desc'} // '', qr/stays agenda/, 'its words name the agenda boundary');
like($tool->{'desc'} // '', qr/staged create/, 'its words name the staged write tools');
ok($tool && ($tool->{'args'} // {})->{'period'}, 'it takes a period');
my ($fallback) = grep { ($_->{'name'} // '') eq 'appointments_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('appointments_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/appointments_query'}, 'action_37740', 'the appointments route names its action');
ok(defined &main::Manager::action_37740, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/appointments_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'appointments_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/appointments_query => \{ path => '\/manager\/help\/appointments_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?appointments_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/appointments_query');
$c->req->url->query({ mode => 'list', period => 'today', timestamp => $now });
&main::Manager::action_37740($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Appointments today \(3\)/, 'with today\'s appointments');

$c = $controller->('/manager/help/appointments_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37740($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

diag('reads: ' . scalar(@reads) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + scalar(@commands)));
done_testing();

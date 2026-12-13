# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideAppointments.pm
# covers:    the fast path for appointments questions: spoken and typed
#           period lists, counts, word search, app/person/place/project/
#           club filters, upcoming and recent lists, booked time and
#           one appointment in full settle without the model in the
#           watch funnel, the Guide's deterministic rule and its
#           learned fast path, while the parser declines agenda's
#           spoken today/next shapes, recall's spent/doing/longest
#           analytics, history's last-saw shapes, money questions,
#           spoken free/busy, other panels' shapes and every command.
#           The parser is kept tight: a shape it cannot settle returns
#           undef so the Guide keeps the turn.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-apptfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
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

appt({ uuid => 'appt-1', app => 'testing', type => 'start', timestamp => ts(2026, 11, 7, 9), duration => 3600000, status => 'open', notes => 'Testing morning session about roof', project => 'house_roof' });
appt({ uuid => 'appt-2', app => 'sausages', type => 'record', timestamp => ts(2026, 11, 7, 10, 30), duration => 1800000, notes => 'Sausages cooking at the testing kitchen', project => 'house_roof', club => 'cooking_club' });
appt({ uuid => 'appt-3', app => 'email_test', type => 'start', timestamp => ts(2026, 11, 7, 13), duration => 1800000, status => 'open', notes => 'Email test about roof quote', amount => '42.50', vendor => 'testing', project => 'house_roof' });
appt({ uuid => 'appt-4', app => 'testing', type => 'start', timestamp => ts(2026, 11, 8, 9), duration => 7200000, status => 'open', notes => 'Testing long session tomorrow', project => 'house_roof' });
appt({ uuid => 'appt-5', app => 'walk', type => 'record', timestamp => ts(2026, 11, 8, 8), duration => 3600000, status => 'done', notes => 'Testing walk in the park', club => 'walking_club' });
appt({ uuid => 'appt-6', app => 'testing', type => 'stop', timestamp => ts(2026, 11, 6, 15), duration => 5400000, status => 'done', notes => 'Testing afternoon roof work', project => 'house_roof' });

# ------------------------------------------------------------ appointments, spoken
my @appt_questions = (
	[ 'List my appointments for today.', qr/Appointments today \(3\)/ ],
	[ 'List my appointments today.', qr/Appointments today \(3\)/ ],
	[ 'Show my appointments this week.', qr/Appointments this week \(4\)/ ],
	[ 'List appointments tomorrow.', qr/Appointments tomorrow \(2\)/ ],
	[ 'List appointments yesterday.', qr/Appointments yesterday \(1\)/ ],
	[ 'How many appointments do I have today?', qr/^3 appointments today:/ ],
	[ 'How many appointments by status today?', qr/open \(2\)/ ],
	[ 'Search my appointments for roof.', qr/matching roof/ ],
	[ 'Find appointments mentioning roof.', qr/matching roof/ ],
	[ 'List appointments for testing.', qr/Appointments for Testing today \(1\)/ ],
	[ 'List appointments for testing today.', qr/Appointments for Testing today \(1\)/ ],
	[ 'Show upcoming appointments.', qr/Upcoming appointments \(3\)/ ],
	[ 'Show my recent appointments.', qr/Recent appointments \(3\)/ ],
	[ 'How much booked time do I have today?', qr/Booked time today: 2h across 3 appointments/ ],
	[ 'What is the total time in appointments today?', qr/Booked time today: 2h/ ],
	[ 'Read the appointment mentioning roof.', qr/Email test about roof quote/ ],
	[ 'List appointments in project house roof today.', qr/Appointments in project House Roof today \(3\)/ ],
	[ 'List appointments in club cooking club today.', qr/Appointments in club Cooking Club today \(1\)/ ],
);
foreach my $case (@appt_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_appointments_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'appointments', "appointments fast path handles: $text");
	like($r->{'speech'} // '', $expect, "appointments fast path answers: $text");
}

my @declines = (
	# agenda's spoken shapes
	"What's on today?",
	'What is on tomorrow?',
	"What's on this week?",
	"What's my next appointment?",
	'When is my next appointment?',
	'What do I have today?',
	'What is my calendar today?',
	"What's next?",
	# recall's spoken analytics
	'How much time did I spend on testing this week?',
	'How long did I spend on testing?',
	'How much time have I spent testing today?',
	'What was I doing at 3pm yesterday?',
	'Who did I spend the most time with today?',
	'Who did I see today?',
	'What is the longest testing session?',
	"How much testing am I on pace to do this week?",
	# history's last-saw shapes
	'When did I last see testing?',
	'When did I last talk to testing?',
	'When did I last visit testing?',
	'How many times have I seen testing?',
	'When did I first see testing?',
	'How long did my last testing visit last?',
	# money stays money/accounting_query's
	'What is the balance of my testing account?',
	'How much money did I spend today?',
	'How much did I pay for testing?',
	'What did I spend on testing today?',
	# spoken free/busy is LifeVoice's
	'Am I free at 3pm tomorrow?',
	'Do I have a conflict at three tomorrow?',
	# commands stay with the staged appointment tools
	'Create a testing appointment tomorrow.',
	'Delete the testing appointment.',
	'Stop testing.',
	'Schedule a meeting tomorrow.',
	'Move the testing appointment to tomorrow.',
	# other panels
	'List my notes.',
	'What tasks do I have today?',
	'How many unread emails do I have?',
	'What are the latest headlines?',
	'Show my latest photo.',
	'How is testing doing against its budget?',
	'What is the weather today?',
	'How many steps did I take today?',
	'Where was I yesterday?',
	# people_query's shapes (people runs before appointments)
	'List my people.',
	'Who are my people?',
	'Whose birthday is coming up?',
	"When is testing's birthday?",
	'Show my contacts.',
	'What groups is testing in?',
	"What is testing's role?",
	# travel_query's shapes (travel runs before appointments)
	'Show my travel fixes for today.',
	'List my trips this month.',
	'What places have I visited this week?',
	'How far did I travel today?',
	'Show the route to testing.',
);
foreach my $text (@declines) {
	my $r = eval { &subs::voice_funnel_appointments_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "appointments fast path declines: $text");
	my $p = eval { &subs::_voice_funnel_appointments_params($text, {}) };
	ok(!$p, "appointments parser declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('List my appointments for today.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'appointments', 'the chain hands the period list to appointments');
}
{
	my $r = eval { &subs::voice_funnel_fast('How many appointments do I have today?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'appointments', 'the chain hands the counts question to appointments');
}
{
	my $r = eval { &subs::voice_funnel_fast("What's on today?", { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'appointments', 'the chain leaves what\'s-on-today to agenda');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much time did I spend on testing this week?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'appointments', 'the chain leaves the spent shape to recall');
}
{
	my $r = eval { &subs::voice_funnel_fast('When did I last see testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'appointments', 'the chain leaves last-saw to history');
}
{
	my $r = eval { &subs::voice_funnel_fast('What is the balance of my testing account?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'appointments', 'the chain leaves balances to money');
}
{
	my $r = eval { &subs::voice_funnel_fast('Am I free at 3pm tomorrow?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'appointments', 'the chain leaves spoken free/busy to its own lane');
}
{
	my $r = eval { &subs::voice_funnel_fast('Create a testing appointment tomorrow.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'appointments', 'the chain leaves a create to the staged tools');
}

# ------------------------------------------------------------ the seams: sibling parsers decline these shapes
foreach my $text (
	'List my appointments for today.',
	'How many appointments do I have today?',
	'Search my appointments for roof.',
	'List appointments for testing today.',
	'Show upcoming appointments.',
	'How much booked time do I have today?',
) {
	my $people = eval { &subs::_voice_funnel_people_params($text, {}) };
	ok(!$people, "people parser declines the appointments shape: $text");
	my $travel = eval { &subs::_voice_funnel_travel_params($text, {}) };
	ok(!$travel, "travel parser declines the appointments shape: $text");
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List my appointments for today.' }) };
	is($rule->{'action'} // '', 'appointments_query', 'the Guide rule routes the period list');
	is($rule->{'params'}->{'mode'} // '', 'list', 'as a list');
	is($rule->{'params'}->{'period'} // '', 'today', 'for today');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many appointments do I have today?' }) };
	is($rule->{'action'} // '', 'appointments_query', 'the Guide rule routes the counts question');
	is($rule->{'params'}->{'mode'} // '', 'counts', 'as counts');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Search my appointments for roof.' }) };
	is($rule->{'action'} // '', 'appointments_query', 'the Guide rule routes the search');
	is($rule->{'params'}->{'mode'} // '', 'search', 'as a search');
	is($rule->{'params'}->{'q'} // '', 'roof', 'for roof');
}
foreach my $text (
	"What's on today?",
	"What's my next appointment?",
	'How much time did I spend on testing this week?',
	'When did I last see testing?',
	'What is the balance of my testing account?',
	'Create a testing appointment tomorrow.',
	'Delete the testing appointment.',
	'List my notes.',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'appointments_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-appt-1', ?, 'act', 'list my appointments for today', 'Appointments today (3).', 'appointments_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-appt-2', ?, 'act', 'how many appointments do i have today', '3 appointments today.', 'appointments_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'List my appointments for today.' }) };
	is($fast->{'action'} // '', 'appointments_query', 'a labelled appointments turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'list', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How many appointments do I have today?' }) };
	is($fast->{'action'} // '', 'appointments_query', 'a labelled counts turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'counts', 'with the counts mode the extractor settled');
}

done_testing();

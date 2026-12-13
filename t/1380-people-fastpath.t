# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuidePeople.pm
# covers:    the fast path for people questions: spoken and typed
#           questions about the roster and its search, who is in a
#           named group, which groups a person is in, the coming
#           birthdays, counts, the groups, the staff roles and one
#           person read whole settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned
#           fast path, while the parser declines the person and
#           history answers' own who-is and last-seen shapes, health
#           feelings and the relational board, agenda, mail, photo,
#           news and money shapes, and every command.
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
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-peoplefp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, notes text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (uuid text, name text, privilege text, status text, created text, ost text, server_time text, app text, roles text, pin_hash text, pin_salt text, pin_set_at text, till_token_hash text, till_token_at text)');
$db->query('create table roles (uuid text, name text, department text, permissions text, builtin integer, server_time text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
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

# The constructs the index reads: people, a club, a team, a project,
# and one club another house keeps.
foreach my $app (qw(testing email_test testings testingser testing_two)) {
	setting($app, 'pos', 'person');
	setting($app, 'uuid', 'uuid-' . $app);
}
setting('testing_club', 'pos', 'club');
setting('testing_club', 'uuid', 'uuid-testing_club');
setting('testing_team', 'pos', 'team');
setting('testing_team', 'uuid', 'uuid-testing_team');
setting('testing_project', 'pos', 'project');
setting('testing_project', 'uuid', 'uuid-testing_project');
setting('other_club', 'pos', 'club');
setting('other_club', 'uuid', 'uuid-other_club');
setting('other_club', 'house_uuid', 'house-other');
setting('other_club', 'house_name', 'Other House');
# Memberships, the arrays the chips and the group tabs read.
setting('testing', 'sc_club', encode_json(['uuid-testing_club']));
setting('testing', 'sc_team', encode_json(['uuid-testing_team']));
setting('email_test', 'sc_club', encode_json(['uuid-testing_club']));
setting('testings', 'sc_team', encode_json(['uuid-testing_team']));
setting('testings', 'sc_project', encode_json(['uuid-testing_project']));

sub person_row {
	my ($app, $name, $uuid, $roles, $pin, $tag) = @_;
	$db->query('insert into people (uuid, name, privilege, status, created, app, roles, pin_hash, till_token_hash) values (?,?,?,?,?,?,?,?,?)',
		$uuid, $name, 'resident', 'active', $now, $app, encode_json($roles || []), $pin || '', $tag || '');
}
person_row('testing', 'Testing', 'p-testing', ['role-testing'], 'fixture-pin-hash', '');
person_row('email_test', 'Email Test', 'p-email', [], '', 'fixture-tag-hash');
person_row('testings', 'Testings', 'p-testings');
person_row('testingser', 'Testingser', 'p-testingser');
person_row('testing_two', 'Testing', 'p-testing-two');

setting('testing', 'relationship', 'friend');
setting('email_test', 'relationship', 'stranger');
setting('testings', 'relationship', 'friend');
setting('testing_two', 'relationship', 'enemy');
# testingser keeps no relationship row: the panel reads it as a stranger.
setting('testing', 'phone', '555-0100');
setting('testing', 'phones', encode_json([{ value => '555-0101', type => 'work' }]));
setting('testing', 'email', 'test@example.test');
setting('email_test', 'phone', '555-0102');

setting('testing', 'birthday', 'November 15, 1996');
setting('email_test', 'birthday', 'November 7, 1990');
setting('testings', 'birthday', 'December 25');
setting('testingser', 'birthday', 'January 5, 2000');

$db->query('insert into roles (uuid, name, department, permissions, builtin, server_time) values (?,?,?,?,?,?)',
	'role-testing', 'Testing Role', 'Testing Department', encode_json([qw(people store)]), 0, $now);
$db->query('insert into roles (uuid, name, department, permissions, builtin, server_time) values (?,?,?,?,?,?)',
	'role-other', 'Other Role', '', encode_json([qw(market)]), 0, $now);

my $appt_n = 0;
sub appointment {
	my ($app, $type, $when, $notes) = @_;
	$appt_n++;
	$db->query('insert into appointments (uuid, app, type, timestamp, duration, notes, server_time) values (?,?,?,?,?,?,?)',
		'appt-' . $appt_n, $app, $type, $when, '', $notes || '', $when);
}
appointment('testing', 'start', ts(2026, 10, 1, 10));
appointment('testing', 'stop', ts(2026, 10, 20, 10), 'A noted visit with Testing.');
appointment('testing', 'start', ts(2026, 11, 5, 10));
appointment('testing', 'start', ts(2026, 12, 1, 10));
appointment('testings', 'stop', ts(2026, 9, 15, 10));

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ people, spoken
my @people_questions = (
	[ 'List my people.', qr/^People \(5\): Email Test \(stranger; Club: Testing Club\)/ ],
	[ 'Show me my people.', qr/^People \(5\):/ ],
	[ 'Who are my people?', qr/^People \(5\):/ ],
	[ 'Who are my friends?', qr/^People who are friend \(2\): Testing \(friend/ ],
	[ 'Who are my strangers?', qr/^People who are stranger \(2\):/ ],
	[ 'Who is on my people list?', qr/^People \(5\):/ ],
	[ 'Find people for email.', qr/^1 match for email: Email Test/ ],
	[ 'Search my people for testing club.', qr/^2 matches for testing club:/ ],
	[ 'Show me people named Testingser.', qr/^1 match for testingser: Testingser/ ],
	[ 'People in clubs.', qr/^People in clubs \(2\):/ ],
	[ 'People in teams.', qr/^People in teams \(2\):/ ],
	[ 'Who is in Testing Club?', qr/^Testing Club \(club; 2 members\): Email Test, Testing\./ ],
	[ 'Who are the members of Testing Team?', qr/^Testing Team \(team; 2 members\): Testing, Testings\./ ],
	[ 'Which clubs are there?', qr/^Clubs \(2\): Other Club/ ],
	[ 'Show my clubs and teams.', qr/^Groups: Clubs \(2\): Other Club, Testing Club; Teams \(1\): Testing Team/ ],
	[ 'Which clubs is Email Test in?', qr/^Email Test is in Testing Club \(club\)\./ ],
	[ 'What groups is Testings in?', qr/^Testings's groups: Testing Team \(team\); Testing Project \(project\)\./ ],
	[ 'Whose birthday is coming up?', qr/^Upcoming birthdays in the next 30 days \(2\): Email Test on \w+, November 07 \(today\), turning 36/ ],
	[ 'Any birthdays this week?', qr/in the next 7 days \(1\): Email Test/ ],
	[ 'Who has a birthday today?', qr/Upcoming birthdays today \(1\): Email Test/ ],
	[ 'What birthdays are coming up in the next 60 days?', qr/in the next 60 days \(4\):/ ],
	[ 'How many people do I have?', qr/^People: 5 people \(2 friends, 2 strangers, 1 enemy\)/ ],
	[ 'How many friends do I have?', qr/2 friends, 2 strangers, 1 enemy/ ],
	[ 'How many clubs are there?', qr/2 clubs, 1 team, 1 project/ ],
	[ 'What staff roles are there?', qr/^Staff roles \(2\): Other Role \(surfaces: market\); Testing Role/ ],
	[ 'List the roles.', qr/^Staff roles \(2\):/ ],
	[ 'Who holds the Testing Role?', qr/^Testing Role \(Testing Department\): surfaces people, store\. Held by Testing\.$/ ],
	[ 'Tell me about Email Test.', qr/^Email Test is a stranger\. Phone 555-0102\./ ],
	[ 'What roles does Testings have?', qr/^Testings is a friend\./ ],
);
foreach my $case (@people_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_people_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'people', "people fast path handles: $text");
	like($r->{'speech'} // '', $expect, "people fast path answers: $text");
}
foreach my $text (
	'Who is Testing?',
	"What's Testing's phone number?",
	"What's Testing's email address?",
	"What's Testing's birthday?",
	'How old is Testing?',
	'When was Testing born?',
	'How do I know Testing?',
	'What is my relationship to Testing?',
	'When did I last see Testing?',
	'When did I first see Testing?',
	'When do I next see Testing?',
	'How many times did I see Testing?',
	'How is Testing feeling today?',
	'How do I feel about Testing?',
	'Show me the relational board.',
	'Make Testings a friend.',
	'Add a person called Testing.',
	'Delete Testing.',
	'When is my next appointment with Testing?',
	'What is on my agenda today?',
	'How many unread emails do I have?',
	'Show my latest photo.',
	'What are the latest headlines?',
	'How much money do I have left?',
	'What did I note about Testing?',
) {
	my $r = eval { &subs::voice_funnel_people_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "people fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('List my people.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'people', 'the chain hands the roster question to people');
}
{
	my $r = eval { &subs::voice_funnel_fast('Whose birthday is coming up?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'people', 'the chain hands the birthdays question to people');
}
{
	my $r = eval { &subs::voice_funnel_fast('Who is in Testing Club?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'people', 'the chain hands the membership question to people');
}
{
	my $r = eval { &subs::voice_funnel_fast('Who is Testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'people', 'the chain leaves the who-is shape to the person answer');
}
{
	my $r = eval { &subs::voice_funnel_fast('When did I last see Testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'people', 'the chain leaves the last-seen shape to the history answer');
}
{
	my $r = eval { &subs::voice_funnel_fast('How is Testing feeling today?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'people', 'the chain leaves a health feeling shape alone');
}
{
	my $r = eval { &subs::voice_funnel_fast('Make Testings a friend.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'people', 'the chain leaves a relationship command to the Guide screen plan');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|email|gallery|news|music|people)$/, 'a money question is not claimed by people (or any panel)');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List my people.' }) };
	is($rule->{'action'} // '', 'people_query', 'the Guide rule routes the roster question');
	is($rule->{'params'}->{'mode'} // '', 'list', 'as the list');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Whose birthday is coming up?' }) };
	is($rule->{'action'} // '', 'people_query', 'the Guide rule routes the birthdays question');
	is($rule->{'params'}->{'mode'} // '', 'birthdays', 'as birthdays');
	is($rule->{'params'}->{'days'} // '', '30', 'for the next thirty days');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Who is in Testing Club?' }) };
	is($rule->{'action'} // '', 'people_query', 'the Guide rule routes the membership question');
	is($rule->{'params'}->{'name'} // '', 'testing club', 'for the named club');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What staff roles are there?' }) };
	is($rule->{'action'} // '', 'people_query', 'the Guide rule routes the roles question');
}
foreach my $text (
	'Who is Testing?',
	'When did I last see Testing?',
	'Make Testings a friend.',
	'How is Testing feeling today?',
	'What is the balance of my account?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'people_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-ppl-1', ?, 'act', 'list my people', 'People (5): Email Test.', 'people_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-ppl-2', ?, 'act', 'whose birthday is coming up', 'Upcoming birthdays in the next 30 days (2).', 'people_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'List my people.' }) };
	is($fast->{'action'} // '', 'people_query', 'a labelled people turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'list', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Whose birthday is coming up?' }) };
	is($fast->{'action'} // '', 'people_query', 'a labelled birthdays turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'birthdays', 'with the birthdays mode the extractor settled');
}

done_testing();

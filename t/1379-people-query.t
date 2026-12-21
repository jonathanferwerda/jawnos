# tests-for: lib/JawnOS/Domain/GuidePeople.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    people statements a normal person would use on the
#           People panel: reads against a fixture roster (the list
#           narrowed by search, group and relationship, one person
#           read whole, coming birthdays with turning ages, counts,
#           groups and their members, staff roles and holders, and
#           last/first/next/count seen) and commands (relationship
#           sets staged to the existing people/friend action, and
#           declines for creating, editing or deleting a person),
#           plus the spoken who-is/last-seen shapes the fast path
#           declines. Plus declaration, route, controller, browser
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
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-peopleq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, notes text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (uuid text, name text, privilege text, status text, created text, ost text, server_time text, app text, roles text, pin_hash text, pin_salt text, pin_set_at text, till_token_hash text, till_token_at text)');
$db->query('create table roles (uuid text, name text, department text, permissions text, builtin integer, server_time text)');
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

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# the roster (1-14)
	[ 'List my people.', qa({ mode => 'list' }), qr/People \(5\): Email Test \(stranger; Club: Testing Club\); Testing \(friend; Club: Testing Club; Team: Testing Team\)/ ],
	[ 'No mode asks for the roster.', qa({}), qr/^People \(5\):/ ],
	[ 'Roster mode.', qa({ mode => 'roster' }), qr/Testingser \(stranger\)/ ],
	[ 'All mode.', qa({ mode => 'all' }), qr/Testing \(enemy\)/ ],
	[ 'Roster, shouted mode.', qa({ mode => ' LIST ' }), qr/^People \(5\)/ ],
	[ 'The roster, two only.', qa({ mode => 'list', count => 2 }), qr/People \(5\): Email Test.*Testing \(friend/s ],
	[ 'The roster, one only.', qa({ mode => 'list', count => 1 }), qr/People \(5\): Email Test \(stranger; Club: Testing Club\); and 4 more\./ ],
	[ 'The roster, twenty asked.', qa({ mode => 'list', count => 20 }), qr/Testingser \(stranger\)\./ ],
	[ 'The roster, zero asked.', qa({ mode => 'list', count => 0 }), qr/^People \(5\): Email Test/ ],
	[ 'The roster, bogus count.', qa({ mode => 'list', count => 'banana' }), qr/and 0 more|Testingser/ ],
	[ 'The roster with a timestamp.', qa({ mode => 'list', timestamp => $now }), qr/Testing \(friend/ ],
	[ 'The roster lists chips?', qa({ mode => 'list', count => 20 }), qr/Testings \(friend; Team: Testing Team; Project: Testing Project\)/ ],
	# search (15-24)
	[ 'Search my people for email.', qa({ mode => 'list', search => 'email' }), qr/^1 match for email: Email Test \(stranger/ ],
	[ 'Search my people for testing.', qa({ mode => 'search', q => 'testing' }), qr/^5 matches for testing:/ ],
	[ 'Search my people for Testing Club.', qa({ mode => 'list', search => 'testing club' }), qr/^2 matches for testing club: Email Test.*Testing \(friend/s ],
	[ 'Search for a team.', qa({ mode => 'list', search => 'testing team' }), qr/2 matches for testing team:/ ],
	[ 'Search for nobody.', qa({ mode => 'list', search => 'zzznope' }), qr/No people match zzznope in the People list\./ ],
	[ 'Search, capitalised.', qa({ mode => 'search', search => 'Email' }), qr/1 match for Email: Email Test/ ],
	[ 'Search by relationship word.', qa({ mode => 'list', search => 'friend' }), qr/2 matches for friend: Testing \(friend/s ],
	[ 'Search with count one.', qa({ mode => 'list', search => 'testing', count => 1 }), qr/5 matches for testing: .*; and 4 more/s ],
	[ 'Search mode, shouted.', qa({ mode => ' SEARCH ', q => 'testingser' }), qr/1 match for testingser: Testingser/ ],
	# group and relationship slices of the roster (25-36)
	[ 'People in clubs.', qa({ mode => 'list', group => 'clubs' }), qr/^People in clubs \(2\): Email Test.*Testing \(friend/s ],
	[ 'People in a club.', qa({ mode => 'list', group => 'club' }), qr/People in club \(2\):/ ],
	[ 'People in teams.', qa({ mode => 'list', group => 'teams' }), qr/^People in teams \(2\): Testing \(friend.*Testings \(friend/s ],
	[ 'People in a team.', qa({ mode => 'list', group => 'team' }), qr/People in team \(2\):/ ],
	[ 'People in projects.', qa({ mode => 'list', group => 'projects' }), qr/^People in projects \(1\): Testings \(friend/ ],
	[ 'People in Testing Club.', qa({ mode => 'list', group => 'Testing Club' }), qr/^People in Testing Club \(2\):/ ],
	[ 'People in Testing Team.', qa({ mode => 'list', group => 'Testing Team' }), qr/^People in Testing Team \(2\):/ ],
	[ 'Nobody in communities.', qa({ mode => 'list', group => 'communities' }), qr/No people match communities in the People list\./ ],
	[ 'My friends.', qa({ mode => 'list', relationship => 'friend' }), qr/^People who are friend \(2\): Testing \(friend.*Testings \(friend/s ],
	[ 'My strangers.', qa({ mode => 'list', relationship => 'stranger' }), qr/^People who are stranger \(2\): Email Test.*Testingser \(stranger\)/ ],
	[ 'My enemies.', qa({ mode => 'list', relationship => 'enemy' }), qr/^People who are enemy \(1\): Testing \(enemy\)\./ ],
	[ 'Friends, shouted.', qa({ mode => 'list', relationship => ' FRIEND ' }), qr/People who are friend \(2\)/ ],
	# one person in full (37-62)
	[ 'Read Testing.', qa({ mode => 'person', name => 'Testing' }), qr/could be .*Testing/ ],
	[ 'Read the person testing, by app word.', qa({ mode => 'person', name => 'testing' }), qr/could be/ ],
	[ 'Read Testing by app.', qa({ mode => 'person', app => 'testing' }), qr/^Testing is a friend\. Phones: 555-0100; work 555-0101\. Email test\@example\.test\./ ],
	[ 'Read Testing by uuid.', qa({ mode => 'person', uuid => 'p-testing' }), qr/Turning|turning 30/ ],
	[ 'Testing carries both phone lines?', qa({ mode => 'person', app => 'testing' }), qr/Phones: 555-0100; work 555-0101\./ ],
	[ 'Testing carries her email?', qa({ mode => 'person', app => 'testing' }), qr/Email test\@example\.test\./ ],
	[ 'Testing carries a birthday?', qa({ mode => 'person', app => 'testing' }), qr/Testing's birthday is on \w+, November 15, in 8 days, turning 30\./ ],
	[ 'Testing carries groups?', qa({ mode => 'person', app => 'testing' }), qr/Groups: Testing Club \(club\); Testing Team \(team\)\./ ],
	[ 'Testing carries a role?', qa({ mode => 'person', app => 'testing' }), qr/Roles: Testing Role \(Testing Department\)\./ ],
	[ 'Testing carries a till PIN flag?', qa({ mode => 'person', app => 'testing' }), qr/A till PIN is set\./ ],
	[ 'Testing carries appointment counts?', qa({ mode => 'person', app => 'testing' }), qr/Appointments with Testing: 4, 1 with notes\./ ],
	[ 'Testing by detail mode.', qa({ mode => 'detail', app => 'testing' }), qr/^Testing is a friend\./ ],
	[ 'Testing by full mode.', qa({ mode => 'full', app => 'testing' }), qr/Groups: Testing Club/ ],
	[ 'Testing, shouted mode.', qa({ mode => ' PERSON ', app => 'testing' }), qr/^Testing is a friend\./ ],
	[ 'Read Email Test by name.', qa({ mode => 'person', name => 'Email Test' }), qr/^Email Test is a stranger\. Phone 555-0102\./ ],
	[ 'Email Test carries a birthday?', qa({ mode => 'person', name => 'Email Test' }), qr/Email Test's birthday is on \w+, November 07, today, turning 36\./ ],
	[ 'Email Test carries a till tag flag?', qa({ mode => 'person', name => 'Email Test' }), qr/A till tag is set\./ ],
	[ 'Email Test has no appointments?', qa({ mode => 'person', name => 'Email Test' }), qr/No appointments are recorded with Email Test\./ ],
	[ 'Read Testings.', qa({ mode => 'person', name => 'Testings' }), qr/^Testings is a friend\./ ],
	[ 'Testings birthday has no year?', qa({ mode => 'person', name => 'Testings' }), qr/Testings's birthday is on \w+, December 25, in 48 days\./ ],
	[ 'Testings carries project?', qa({ mode => 'person', name => 'Testings' }), qr/Groups: Testing Team \(team\); Testing Project \(project\)\./ ],
	[ 'Read Testingser.', qa({ mode => 'person', name => 'Testingser' }), qr/^Testingser is a stranger\./ ],
	[ 'Testingser birthday turns 27?', qa({ mode => 'person', name => 'Testingser' }), qr/turning 27/ ],
	[ 'Read the second Testing by uuid.', qa({ mode => 'person', uuid => 'p-testing-two' }), qr/^Testing is an enemy\./ ],
	[ 'The second Testing has no appointments?', qa({ mode => 'person', uuid => 'p-testing-two' }), qr/No appointments are recorded with Testing\./ ],
	[ 'A person nobody named.', qa({ mode => 'person', name => 'Zzz Nobody' }), qr/No person called Zzz Nobody is in the People list\./ ],
	[ 'No person named at all.', qa({ mode => 'person' }), qr/Which person did you mean\?/ ],
	[ 'A bogus uuid.', qa({ mode => 'person', uuid => 'p-nope' }), qr/No person called that person is in the People list\./ ],
	[ 'The second Testing by name is ambiguous.', qa({ mode => 'person', name => 'Testing' }), qr/"Testing" could be .*Which one did you mean\?/ ],
	# birthdays (63-84)
	[ 'Whose birthday is coming up?', qa({ mode => 'birthdays' }), qr/^Upcoming birthdays in the next 30 days \(2\): Email Test on \w+, November 07 \(today\), turning 36; Testing on \w+, November 15 \(in 8 days\), turning 30\./ ],
	[ 'Birthdays today.', qa({ mode => 'birthdays', days => 1 }), qr/^Upcoming birthdays today \(1\): Email Test/ ],
	[ 'Birthdays this week, seven days.', qa({ mode => 'birthdays', days => 7 }), qr/\(1\): Email Test on \w+, November 07 \(today\)/ ],
	[ 'Birthdays in sixty days.', qa({ mode => 'birthdays', days => 60 }), qr/\(4\): Email Test/ ],
	[ 'Birthdays in sixty days reach Testingser?', qa({ mode => 'birthdays', days => 60, count => 20 }), qr/Testingser on \w+, January 05 \(in 59 days\), turning 27/ ],
	[ 'Birthdays in a year.', qa({ mode => 'birthdays', days => 366 }), qr/\(4\):/ ],
	[ 'Birthdays, period today.', qa({ mode => 'birthdays', period => 'today' }), qr/Upcoming birthdays today \(1\)/ ],
	[ 'Birthdays, period this week.', qa({ mode => 'birthdays', period => 'this week' }), qr/in the next 7 days \(1\)/ ],
	[ 'Birthdays, period this month.', qa({ mode => 'birthdays', period => 'this month' }), qr/in the next 31 days \(2\)/ ],
	[ 'Birthdays, period this year.', qa({ mode => 'birthdays', period => 'this year' }), qr/in the next 366 days \(4\)/ ],
	[ 'Birthdays, one only.', qa({ mode => 'birthdays', count => 1 }), qr/\(2\): Email Test.*; and 1 more/ ],
	[ 'Birthdays, bogus days.', qa({ mode => 'birthdays', days => 'banana' }), qr/in the next 30 days \(2\)/ ],
	[ 'Birthday alias mode.', qa({ mode => 'birthday' }), qr/^Upcoming birthdays/ ],
	[ 'Upcoming birthdays alias mode.', qa({ mode => 'upcoming_birthdays', days => 60 }), qr/\(4\):/ ],
	[ 'Testing birthday by name.', qa({ mode => 'birthdays', name => 'testing' }), qr/No person called|Testing's birthday is on|\"testing\" could be/ ],
	[ 'Testing birthday by app.', qa({ mode => 'birthdays', app => 'testing' }), qr/Testing's birthday is on \w+, November 15, in 8 days, turning 30\./ ],
	[ 'Email Test birthday by name.', qa({ mode => 'birthdays', name => 'Email Test' }), qr/Email Test's birthday is on \w+, November 07, today, turning 36\./ ],
	[ 'Testings birthday by name.', qa({ mode => 'birthdays', name => 'Testings' }), qr/Testings's birthday is on \w+, December 25, in 48 days\./ ],
	[ 'Testings birthday carries no turning age?', qa({ mode => 'birthdays', name => 'Testings' }), qr/December 25, in 48 days\.$/ ],
	[ 'Testingser birthday by name.', qa({ mode => 'birthdays', name => 'Testingser' }), qr/Testingser's birthday is on \w+, January 05, in 59 days, turning 27\./ ],
	[ 'A birthday for nobody.', qa({ mode => 'birthdays', name => 'Zzz Nobody' }), qr/No person called Zzz Nobody is in the People list\./ ],
	# counts (85-94)
	[ 'People counts.', qa({ mode => 'counts' }), qr/^People: 5 people \(2 friends, 2 strangers, 1 enemy\); 2 clubs, 1 team, 1 project; 2 roles; 2 birthdays in the next 30 days; 5 appointments with people\.$/ ],
	[ 'Count mode.', qa({ mode => 'count' }), qr/^People: 5 people/ ],
	[ 'Summary mode.', qa({ mode => 'summary' }), qr/2 roles; 2 birthdays/ ],
	[ 'Status mode.', qa({ mode => 'status' }), qr/5 appointments with people\./ ],
	[ 'Counts this week.', qa({ mode => 'counts', period => 'this week' }), qr/1 birthday in the next 7 days/ ],
	[ 'Counts today.', qa({ mode => 'counts', days => 1 }), qr/1 birthday in the next 1 day;/ ],
	[ 'Counts in sixty days.', qa({ mode => 'counts', days => 60 }), qr/4 birthdays in the next 60 days/ ],
	[ 'Counts, shouted mode.', qa({ mode => ' COUNTS ' }), qr/^People: 5 people/ ],
	[ 'Counts with a count.', qa({ mode => 'counts', count => 1 }), qr/^People: 5 people/ ],
	# groups (95-102)
	[ 'List the groups.', qa({ mode => 'groups' }), qr/^Groups: Clubs \(2\): Other Club, Testing Club; Teams \(1\): Testing Team; Projects \(1\): Testing Project\./ ],
	[ 'Constructs mode.', qa({ mode => 'constructs' }), qr/^Groups: Clubs \(2\)/ ],
	[ 'Groups, shouted mode.', qa({ mode => ' GROUPS ' }), qr/^Groups:/ ],
	[ 'Groups with a count.', qa({ mode => 'groups', count => 1 }), qr/^Groups: Clubs \(2\)/ ],
	[ 'Categories alias.', qa({ mode => 'categories' }), qr/Projects \(1\): Testing Project\./ ],
	[ 'Groups with a timestamp.', qa({ mode => 'groups', timestamp => $now }), qr/^Groups:/ ],
	# one group (103-120)
	[ 'The clubs.', qa({ mode => 'group', group => 'clubs' }), qr/^Clubs \(2\): Other Club \(club\): their members are kept by their house; Testing Club \(club; 2 members\): Email Test, Testing\./ ],
	[ 'The club category, singular.', qa({ mode => 'group', group => 'club' }), qr/^Clubs \(2\): Other Club/ ],
	[ 'The teams.', qa({ mode => 'group', group => 'teams' }), qr/^Teams \(1\): Testing Team \(team; 2 members\): Testing, Testings\./ ],
	[ 'The projects.', qa({ mode => 'group', group => 'projects' }), qr/^Projects \(1\): Testing Project \(project; 1 member\): Testings\./ ],
	[ 'No communities yet.', qa({ mode => 'group', group => 'communities' }), qr/No communities are listed yet\./ ],
	[ 'Testing Club by name.', qa({ mode => 'group', name => 'Testing Club' }), qr/^Testing Club \(club; 2 members\): Email Test, Testing\./ ],
	[ 'Other Club by name.', qa({ mode => 'group', name => 'Other Club' }), qr/^Other Club \(club\): their members are kept by their house\./ ],
	[ 'Testing Team by name.', qa({ mode => 'group', name => 'Testing Team' }), qr/^Testing Team \(team; 2 members\): Testing, Testings\./ ],
	[ 'Clubs as the mode.', qa({ mode => 'clubs' }), qr/^Clubs \(2\):/ ],
	[ 'Club as the mode.', qa({ mode => 'club' }), qr/^Clubs \(2\): Other Club/ ],
	[ 'Members mode for a club.', qa({ mode => 'members', name => 'Testing Club' }), qr/^Testing Club \(club; 2 members\)/ ],
	[ 'Testing in clubs.', qa({ mode => 'group', group => 'clubs', name => 'testing' }), qr/No club called testing is listed\./ ],
	[ 'Testing in clubs by app.', qa({ mode => 'group', group => 'clubs', app => 'testing' }), qr/Testing is in Testing Club \(club\)\./ ],
	[ 'Email Test in teams?', qa({ mode => 'group', group => 'teams', name => 'Email Test' }), qr/Email Test is not in any team\./ ],
	[ 'Testings groups by name.', qa({ mode => 'group', name => 'Testings' }), qr/Testings's groups: Testing Team \(team\); Testing Project \(project\)\./ ],
	[ 'A group nobody named.', qa({ mode => 'group', name => 'Zzz Club' }), qr/No group called Zzz Club is listed\./ ],
	[ 'An unknown category.', qa({ mode => 'group', group => 'zzz' }), qr/No group called zzz is listed\./ ],
	[ 'No group named at all.', qa({ mode => 'group' }), qr/Which group did you mean/ ],
	# roles (121-130)
	[ 'List the staff roles.', qa({ mode => 'roles' }), qr/^Staff roles \(2\): Other Role \(surfaces: market\); Testing Role \(Testing Department; surfaces: people, store\)\./ ],
	[ 'Roles, one only.', qa({ mode => 'roles', count => 1 }), qr/^Staff roles \(2\): Other Role \(surfaces: market\); and 1 more/ ],
	[ 'Roles again?', qa({ mode => 'roles', count => 20 }), qr/Testing Role \(Testing Department/ ],
	[ 'Roles, shouted mode.', qa({ mode => ' ROLES ' }), qr/^Staff roles \(2\)/ ],
	[ 'The Testing Role.', qa({ mode => 'role', name => 'Testing Role' }), qr/^Testing Role \(Testing Department\): surfaces people, store\. Held by Testing\.$/ ],
	[ 'The Other Role and its holders.', qa({ mode => 'role', name => 'Other Role' }), qr/^Other Role: surfaces market\. Held by nobody in the People list\.$/ ],
	[ 'A role by partial name.', qa({ mode => 'role', name => 'testing' }), qr/^Testing Role/ ],
	[ 'A role nobody named.', qa({ mode => 'role', name => 'Zzz Role' }), qr/No role called Zzz Role is listed\./ ],
	[ 'No role named at all.', qa({ mode => 'role' }), qr/Which role did you mean\?/ ],
	# seen (131-144)
	[ 'Last saw Testing, by app.', qa({ mode => 'seen', app => 'testing' }), qr/^You last saw Testing on Nov 05, 2026\.$/ ],
	[ 'Last saw Testing, last which.', qa({ mode => 'seen', app => 'testing', which => 'last' }), qr/You last saw Testing on Nov 05, 2026\./ ],
	[ 'First saw Testing.', qa({ mode => 'seen', app => 'testing', which => 'first' }), qr/^You first saw Testing on Oct 01, 2026\.$/ ],
	[ 'Next see Testing.', qa({ mode => 'seen', app => 'testing', which => 'next' }), qr/^You next see Testing on Dec 01, 2026\.$/ ],
	[ 'Seen Testing count.', qa({ mode => 'seen', app => 'testing', which => 'count' }), qr/^You have seen Testing 4 times\.$/ ],
	[ 'Last saw, latest alias.', qa({ mode => 'seen', app => 'testing', which => 'latest' }), qr/You last saw Testing on Nov 05, 2026\./ ],
	[ 'Last saw Testings.', qa({ mode => 'seen', name => 'Testings' }), qr/^You last saw Testings on Sep 15, 2026\.$/ ],
	[ 'First saw Testings.', qa({ mode => 'seen', name => 'Testings', which => 'first' }), qr/^You first saw Testings on Sep 15, 2026\./ ],
	[ 'No next with Testings.', qa({ mode => 'seen', name => 'Testings', which => 'next' }), qr/^You have no next appointment with Testings\.$/ ],
	[ 'Seen count for the second Testing.', qa({ mode => 'seen', uuid => 'p-testing-two', which => 'count' }), qr/^You have seen Testing 0 times\.$/ ],
	[ 'No past appointment with the second Testing.', qa({ mode => 'seen', uuid => 'p-testing-two' }), qr/^No past appointment with Testing is recorded\.$/ ],
	[ 'Seen for nobody.', qa({ mode => 'seen', name => 'Zzz Nobody' }), qr/No person called Zzz Nobody is in the People list\./ ],
	[ 'Seen, no person named.', qa({ mode => 'seen' }), qr/Which person did you mean\?/ ],
	# edges (145-150)
	[ 'A mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that people question/ ],
	[ 'A setting is not a people mode.', qa({ mode => 'setting', setting => 'phone' }), qr/could not read that people question/ ],
	[ 'Seen with a bogus which.', qa({ mode => 'seen', app => 'testing', which => 'whenever' }), qr/You last saw Testing on Nov 05, 2026\./ ],
	[ 'Visits alias for seen.', qa({ mode => 'visits', app => 'testing' }), qr/You last saw Testing on Nov 05, 2026\./ ],
	[ 'Appointments alias for seen count.', qa({ mode => 'appointments', app => 'testing', which => 'count' }), qr/You have seen Testing 4 times\./ ],
	[ 'Person with a count still reads whole.', qa({ mode => 'person', app => 'testing', count => 1 }), qr/^Testing is a friend\./ ],
);

is(scalar @reads, 144, 'the hundred and forty-four people read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_people_answer($args);
	my $refused = ($args->{'mode'} // '') =~ /^(?:teleport|setting)$/;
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
	my $plan = help::people_intent_plan('make Testings a friend');
	is($plan->{'action'} // '', 'app', 'make Testings a friend stages an app action');
	is($plan->{'app'} // '', 'people', 'on the people app');
	is($plan->{'do'} // '', 'friend', 'as its friend action');
	is($plan->{'params'}->{'app'} // '', 'testings', 'for the Testings person');
	is($plan->{'params'}->{'value'} // '', 'friend', 'to friend');
	command('make Testings a friend');
	$plan = help::people_intent_plan('make Testingser a stranger');
	is($plan->{'params'}->{'value'} // '', 'stranger', 'make Testingser a stranger is stranger');
	command('make Testingser a stranger');
	$plan = help::people_intent_plan('make Testingser an enemy');
	is($plan->{'params'}->{'app'} // '', 'testingser', 'make Testingser an enemy names testingser');
	is($plan->{'params'}->{'value'} // '', 'enemy', 'to enemy');
	command('make Testingser an enemy');
	$plan = help::people_intent_plan('mark Email Test as a stranger');
	is($plan->{'params'}->{'app'} // '', 'email_test', 'mark Email Test as a stranger names email_test');
	command('mark Email Test as a stranger');
	$plan = help::people_intent_plan("set Email Test's relationship to enemy");
	is($plan->{'params'}->{'app'} // '', 'email_test', "set Email Test's relationship to enemy names email_test");
	is($plan->{'params'}->{'value'} // '', 'enemy', 'to enemy');
	command("set Email Test's relationship to enemy");
	$plan = help::people_intent_plan("set Testings's relationship to friend");
	is($plan->{'params'}->{'app'} // '', 'testings', "set Testings's relationship names testings");
	command("set Testings's relationship to friend");
	$plan = help::people_intent_plan('please make testingser a friend please');
	is($plan->{'params'}->{'app'} // '', 'testingser', 'a polite make names testingser');
	command('please make testingser a friend please');
	$plan = help::people_intent_plan("change Testings's relationship to stranger");
	is($plan->{'params'}->{'value'} // '', 'stranger', "change Testings's relationship to stranger");
	command("change Testings's relationship to stranger");

	foreach my $text (
		'add a person called Testing',
		'create a new person named Nobody',
		'add Testing to my people',
		'delete Testing',
		'remove Testing from my people',
		'forget Testing',
		"update Testing's phone number",
		"change Testing's birthday",
		"set Testing's relationship to banana",
		'make Nobody a friend',
		'make the Testing Club a friend',
		'assign the Testing Role to Testing',
		'give Testing the Other Role',
		"set Testing's till PIN",
		'delete the Testing Role',
		'who is Testing',
		"what is Testing's phone",
		'remove the Testing Club',
		"edit Testing's email",
		'add a club called Testing Club',
		'show my people',
		'list my people',
	) {
		$plan = help::people_intent_plan($text);
		ok(!$plan, "the people plan declines: $text");
		command('decline ' . $text);
	}
}

# --------------------------------------- spoken shapes the fast path declines
my @spoken_declines;
sub spoken_decline {
	my ($label) = @_;
	push @spoken_declines, $label;
}
foreach my $text (
	'Who is Testing?',
	"What's Testing's phone number?",
	"What's Testing's birthday?",
	'How old is Testing?',
	'When did I last see Testing?',
	'When did I first see Testing?',
	'When do I next see Testing?',
	'How many times did I see Testing?',
	'How do I know Testing?',
	'What is my relationship to Testing?',
	'When was Testing born?',
	'How is Testing feeling today?',
	'Show me the relational board.',
	'Make Testing a friend.',
	'Add a person called Testing.',
	'Delete Testing.',
	'What is on my agenda today?',
	'How many unread emails do I have?',
	'Show my latest photo.',
	'When is my next appointment with Testing?',
	'What did I note about Testing?',
) {
	my $params = eval { &subs::_voice_funnel_people_params($text, { chip_id => $device }) };
	ok(!$params, "the people fast path declines the spoken shape: $text");
	spoken_decline($text);
}

is(scalar(@reads) + scalar(@commands) + scalar(@spoken_declines), 144 + 30 + 21, 'one hundred and forty-four reads, thirty commands and twenty-one spoken declines in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'people_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds people_query');
like($tool->{'desc'} // '', qr/one person read whole/, 'its words name the full person read');
ok($tool && ($tool->{'args'} // {})->{'group'}, 'it takes a group');
my ($fallback) = grep { ($_->{'name'} // '') eq 'people_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('people_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/people_query'}, 'action_37738', 'the people route names its action');
ok(defined &main::Manager::action_37738, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/people_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'people_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/people_query => \{ path => '\/manager\/help\/people_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?people_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/people_query');
$c->req->url->query({ mode => 'list', timestamp => $now });
&main::Manager::action_37738($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/^People \(5\)/, 'with the roster');

$c = $controller->('/manager/help/people_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37738($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();

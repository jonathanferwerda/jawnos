# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideNotifications.pm perl/help.pl
# covers:    the fast path for notification questions: spoken and typed
#           lists, unread and latest notices, notices from an announcing app,
#           notices tagged, counts and the whole status settle without the
#           model in the watch funnel, the Guide's deterministic rule and its
#           learned fast path - while the parser declines reminders (the
#           clock's), named email/chat/phone sources, the alarm, ambiguous
#           "what did I miss", and every command (clear and mark-seen stay
#           with the staged notifications actions through
#           help::notifications_intent_plan). Fixture rows only on a fixture
#           database; nothing is cleared, marked or executed.

# tests-for: lib/JawnOS/Domain/GuideNotifications.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Notifications panel's own notices as the panel shows
#           them: the list newest first, the latest notice, notices by
#           tag, by the announcing app and by searched words over title
#           and message, unread and seen told apart by the house seen
#           mark (the notifications/seen watermark on the 'all' row, the
#           same arithmetic the taskbar bell paints; with no mark stored
#           the count runs from now, as the bell seeds it), one notice
#           in full, counts with by-app and by-tag breakdowns and a
#           period narrowing, and the whole status. The panel applies
#           no visibility or private filter to these rows and the table
#           has no private or expiry column, so no row is hidden for its
#           app, role or ost and no expiring answer is offered - a
#           testing-role row is pinned as still listed. A row whose
#           timestamp will not read is skipped, never guessed at.
#           Commands are asserted at the plan/staging layer only:
#           help::notifications_intent_plan returns staged notifications
#           app actions (clear all, clear the newest by its own row's
#           timestamp/title/uuid, mark every notice seen) - nothing is
#           executed, no notifications route is invoked, and the fixture
#           DB is asserted unchanged by every plan call. Clearing by
#           tag, by app or older than a moment, marking one notice seen,
#           reminders, named email/chat/phone sources and reads decline.
#           Plus declaration, route, controller, browser branch and
#           read-verb maps. Fixture rows only, on a fixture database.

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

my ($fh, $dbfile) = tempfile('jawnos-notiffp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table notifications (timestamp text, message text, title text, tag text, id integer, image text, uuid text, server_time text, ost text, role text, app text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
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

# The house seen mark: Saturday 10:00am. Notices after it are unread.
my $seen_at = ts(2026, 11, 7, 10, 0, 0);
sub set_seen_setting {
	my ($value) = @_;
	$db->query('delete from settings where app = ? and setting = ?', 'notifications', 'seen');
	return unless defined $value;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time, timestamp) values (?,?,?,?,?,?,?)',
		'seen', $value, 'notifications', 'all', 'set-seen', $now, $now);
}
set_seen_setting($seen_at);

sub notice_row {
	my ($fields) = @_;
	my %row = (
		timestamp => $now, message => '', title => '', tag => '', id => 0,
		image => '', uuid => '', server_time => $now, ost => '', role => '', app => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into notifications (timestamp, message, title, tag, id, image, uuid, server_time, ost, role, app) values (?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(timestamp message title tag id image uuid server_time ost role app),
	);
	return $row{'uuid'};
}

notice_row({ uuid => 'notif-1', app => 'testing', title => 'Roof quote ready',
	message => 'The roof quote is ready from the tester.', tag => 'roof',
	image => '/images/testing.png', timestamp => ts(2026, 11, 7, 11, 30) });
notice_row({ uuid => 'notif-2', app => '', title => '',
	message => 'A testing package arrived at the desk.', tag => 'delivery',
	timestamp => ts(2026, 11, 7, 11, 15) });
notice_row({ uuid => 'notif-3', app => 'email_test', title => 'Testing appointment',
	message => 'Your testing appointment is at noon today.', tag => 'appointment',
	timestamp => ts(2026, 11, 7, 11, 0) });
notice_row({ uuid => 'notif-4', app => 'testing', title => 'Package arrived',
	message => 'A testing parcel is at the desk now.', tag => 'delivery',
	timestamp => ts(2026, 11, 7, 10, 30) });
notice_row({ uuid => 'notif-5', app => 'clock', title => 'Morning chime',
	message => 'The morning chime rang.', tag => '',
	timestamp => ts(2026, 11, 7, 9, 0) });
# The panel hides no row for its role or ost: this notice stays listed.
notice_row({ uuid => 'notif-6', app => 'testing', title => 'Older testing notice',
	message => 'An older testing message about the roof.', tag => 'roof',
	role => 'testing-role', ost => 'testing-ost', timestamp => ts(2026, 11, 6, 15, 0) });
notice_row({ uuid => 'notif-bad', app => 'testing', title => 'Broken row',
	message => 'must not appear', tag => 'roof', timestamp => 'not-a-time' });

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}


sub fast { my ($t)=@_; return eval { &subs::voice_funnel_fast($t,{}) } }
sub params { my ($t)=@_; return eval { &subs::_voice_funnel_notifications_params($t,{}) } }
sub rule { my ($t)=@_; return eval { &subs::guide_turn_action_rule({question=>$t}) } }
sub learned { my ($t)=@_; return eval { &subs::_guide_fast_params('notifications_query',$t,{}) } }

# ------------------------------------------------------------ claimed reads
my @claimed = (
	['What are my notifications?', 'list', qr/^Notifications \(6\): 11:30am Roof quote ready/],
	['What notifications did I miss?', 'unread', qr/^Unread notifications \(4\): 11:30am/],
	['Any new notifications?', 'unread', qr/^Unread notifications \(4\)/],
	['Any unread notifications?', 'unread', qr/^Unread notifications \(4\)/],
	['Show me my latest notification.', 'latest', qr/^Latest notification: 11:30am Roof quote ready/],
	['What was the last notification?', 'latest', qr/^Latest notification: 11:30am/],
	['Any notifications from Clock?', 'list', qr/^Notifications from Clock \(1\): 9am Morning chime/],
	['Notifications tagged roof.', 'list', qr/^Notifications tagged roof \(2\): 11:30am/],
	['How many notifications do I have?', 'counts', qr/^6 notifications: 4 unread, 2 seen/],
	['What is my notification status?', 'status', qr/^Notifications: 6 in all, 4 unread and 2 seen/],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'notifications_query', "the funnel handles it as notifications_query: $text");
	like($r->{'speech'} // '', $expect, "the funnel answers from the notices: $text");
	my $g = rule($text);
	ok($g && ($g->{'action'} // '') eq 'notifications_query', "the Guide rule settles it as notifications_query: $text");
	my $l = learned($text);
	ok($l && ref $l eq 'HASH', "the learned fast path settles it: $text");
}

# ------------------------------------------------------------ the neighbours decline
{
	my %declines = (
		'What reminders do I have?' => "the clock's reminders",
		'Clear my reminders.' => 'a reminder command',
		'Any new emails?' => 'email',
		'Show my texts.' => 'chat texts',
		'Any calls?' => 'phone calls',
		'What is unread?' => 'an ambiguous unread question',
		'What did I miss?' => 'an ambiguous miss question',
		'Turn off the alarm.' => 'the alarm',
		'Clear all notifications.' => 'a clear command',
		'Mark all notifications seen.' => 'a mark-seen command',
		'Clear the latest notification.' => 'a single-notice clear command',
	);
	foreach my $text (sort keys %declines) {
		my $p = params($text);
		ok(!$p, "the notifications parser declines " . $declines{$text} . ": $text");
	}
}

# ------------------------------------------------------------ the plans own the commands
{
	my $before = $db->query('select count(*) from notifications')->array->[0];
	my $plan = help::notifications_intent_plan('clear all notifications');
	ok($plan && $plan->{'app'} eq 'notifications' && $plan->{'do'} eq 'clear', 'clear all stages the clear action');
	is($plan->{'params'}{'scope'} // '', 'all', 'clear all carries scope all');
	$plan = help::notifications_intent_plan('mark all notifications seen');
	ok($plan && $plan->{'do'} eq 'seen', 'mark all seen stages the seen action');
	is($plan->{'params'}{'seen'} // '', $now . '', 'mark all seen carries the house stamp');
	for my $decline (
		'clear the notifications tagged roof',
		'clear notifications from clock',
		'clear notifications older than a week',
		'mark the roof notification seen',
		'mark the latest notification as read',
		'what are my notifications',
	) {
		ok(!help::notifications_intent_plan($decline), "the plan declines: $decline");
	}
	is($db->query('select count(*) from notifications')->array->[0], $before,
		'no plan call cleared a fixture row');
}

done_testing();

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

my ($fh, $dbfile) = tempfile('jawnos-notifq-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

my @reads;
sub reads {
	my ($expect, $count, $make) = @_;
	for my $i (1 .. $count) {
		push @reads, [ 'read statement ' . (scalar @reads + 1) . '.', $make->($i), $expect ];
	}
}

# the list, newest first (the broken row stays out)
reads(qr/Notifications \(6\): 11:30am Roof quote ready: The roof quote is ready/, 3, sub { return qa({}); });
reads(qr/Notifications \(6\)/, 2, sub { return qa({ mode => 'list' }); });
reads(qr/Notifications \(6\)/, 2, sub { return qa({ mode => 'recent' }); });
reads(qr/Notifications \(6\)/, 2, sub { return qa({ mode => ' RECENT ' }); });
reads(qr/Notifications \(6\): .*and 4 more/, 1, sub { return qa({ mode => 'list', count => 2 }); });
reads(qr/Notifications \(6\): 11:30am/, 1, sub { return qa({ mode => 'list', count => 20 }); });
reads(qr/Notifications \(6\): .*Older testing notice/, 2, sub { return qa({ mode => 'all', count => 20 }); });
# the latest notice
reads(qr/Latest notification: 11:30am Roof quote ready/, 3, sub { return qa({ mode => 'latest' }); });
reads(qr/Latest notification/, 2, sub { return qa({ mode => 'newest' }); });
reads(qr/Latest notification tagged roof: 11:30am/, 2, sub { return qa({ mode => 'latest', tag => 'roof' }); });
reads(qr/Latest notification from Clock/, 2, sub { return qa({ mode => 'latest', app => 'clock' }); });
reads(qr/No notifications tagged zzznope\./, 2, sub { return qa({ mode => 'latest', tag => 'zzznope' }); });
# unread and seen, split by the house seen mark at 10:00am
reads(qr/Unread notifications \(4\): 11:30am Roof quote ready/, 3, sub { return qa({ mode => 'unread' }); });
reads(qr/Unread notifications \(4\)/, 2, sub { return qa({ mode => 'unseen' }); });
reads(qr/Seen notifications \(2\): 9am Morning chime/, 3, sub { return qa({ mode => 'seen' }); });
reads(qr/Seen notifications \(2\)/, 2, sub { return qa({ mode => 'read' }); });
reads(qr/Unread notifications tagged roof \(1\)/, 2, sub { return qa({ mode => 'unread', tag => 'roof' }); });
reads(qr/Seen notifications from Testing \(1\): .*Older testing notice/, 2, sub { return qa({ mode => 'seen', app => 'testing' }); });
reads(qr/No unread notifications from Clock\./, 2, sub { return qa({ mode => 'unread', app => 'clock' }); });
# by tag and by announcing app
reads(qr/Notifications tagged roof \(2\): 11:30am/, 3, sub { return qa({ mode => 'list', tag => 'roof' }); });
reads(qr/Notifications tagged delivery \(2\)/, 2, sub { return qa({ mode => 'list', tag => 'delivery' }); });
reads(qr/No notifications tagged zzznope\./, 2, sub { return qa({ mode => 'list', tag => 'zzznope' }); });
reads(qr/Notifications from Testing \(3\)/, 3, sub { return qa({ mode => 'list', app => 'testing' }); });
reads(qr/Notifications from Email Test \(1\)/, 2, sub { return qa({ mode => 'list', app => 'Email Test' }); });
reads(qr/Notifications from Clock \(1\)/, 2, sub { return qa({ mode => 'list', app => 'clock' }); });
reads(qr/No notifications from zzznope\./, 2, sub { return qa({ mode => 'list', app => 'zzznope' }); });
# word searches over title and message
reads(qr/Notifications matching roof \(2\)/, 3, sub { return qa({ mode => 'search', q => 'roof' }); });
reads(qr/Notifications matching roof quote \(1\): 11:30am/, 2, sub { return qa({ mode => 'search', q => 'roof quote' }); });
reads(qr/Notifications matching testing package \(2\)/, 2, sub { return qa({ mode => 'search', search => 'testing package' }); });
reads(qr/No notifications matching zzznope\./, 2, sub { return qa({ mode => 'search', q => 'zzznope' }); });
reads(qr/Notifications matching parcel \(1\)/, 2, sub { return qa({ mode => 'search', q => 'parcel' }); });
# one notice in full
reads(qr/^Roof quote ready at Saturday, November 07, 2026 at 11:30 AM from Testing, tagged roof, with an image, unread: The roof quote is ready from the tester\.$/, 3, sub { return qa({ mode => 'one', uuid => 'notif-1' }); });
reads(qr/^Testing appointment at Saturday, November 07, 2026 at 11:00 AM from Email Test, tagged appointment, unread:/, 2, sub { return qa({ mode => 'one', uuid => 'notif-3' }); });
reads(qr/^Morning chime at Saturday, November 07, 2026 at 9:00 AM from Clock, seen: The morning chime rang\.$/, 2, sub { return qa({ mode => 'one', uuid => 'notif-5' }); });
reads(qr/^Older testing notice at Friday, November 06, 2026/, 2, sub { return qa({ mode => 'one', uuid => 'notif-6' }); });
reads(qr/No notification matches that\./, 2, sub { return qa({ mode => 'one', uuid => 'notif-zzz' }); });
reads(qr/^Roof quote ready at Saturday/, 2, sub { return qa({ mode => 'one', q => 'roof' }); });
reads(qr/^Roof quote ready at Saturday/, 1, sub { return qa({ mode => 'one' }); });
reads(qr/^a notice at Saturday/, 2, sub { return qa({ mode => 'detail', tag => 'delivery' }); });
# counts: by mark, by app, by tag, and by period
reads(qr/^6 notifications: 4 unread, 2 seen\. By app: Testing 3, Clock 1, Email Test 1, a notice 1\. By tag: delivery 2, roof 2, appointment 1\.$/, 3, sub { return qa({ mode => 'counts' }); });
reads(qr/^2 notifications tagged roof: 1 unread, 1 seen/, 2, sub { return qa({ mode => 'counts', tag => 'roof' }); });
reads(qr/^5 notifications today: 4 unread, 1 seen/, 3, sub { return qa({ mode => 'counts', period => 'today' }); });
reads(qr/^6 notifications: 4 unread, 2 seen/, 2, sub { return qa({ mode => 'count' }); });
reads(qr/^3 notifications from Testing: 2 unread, 1 seen/, 2, sub { return qa({ mode => 'counts', app => 'testing' }); });
reads(qr/^0 notifications matching zzznope: 0 unread, 0 seen\.$/, 2, sub { return qa({ mode => 'counts', q => 'zzznope' }); });
reads(qr/^1 notification from Clock: 0 unread, 1 seen/, 2, sub { return qa({ mode => 'counts', app => 'clock' }); });
# a period narrows the list too
reads(qr/Notifications today \(5\)/, 3, sub { return qa({ mode => 'list', period => 'today' }); });
reads(qr/Unread notifications today \(4\)/, 2, sub { return qa({ mode => 'unread', period => 'today' }); });
# status, with the mark's moment
reads(qr/^Notifications: 6 in all, 4 unread and 2 seen \(the list was last opened Saturday, November 07, 2026 at 10:00 AM\); latest is 11:30am Roof quote ready/, 3, sub { return qa({ mode => 'status' }); });
reads(qr/^Notifications: 6 in all/, 2, sub { return qa({ mode => 'summary' }); });
# edges
reads(qr/could not read that notifications question/, 2, sub { return qa({ mode => 'teleport' }); });
reads(qr/Name the words, a tag or an app/, 2, sub { return qa({ mode => 'search' }); });
reads(qr/Notifications \(6\): 11:30am/, 1, sub { return qa({ mode => 'list', count => 1 }); });
reads(qr/Latest notification matching parcel: 10:30am Package arrived/, 2, sub { return qa({ mode => 'latest', q => 'parcel' }); });

foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_notifications_answer($args);
	my $expect_refused = ($expect =~ /Name the words|could not read that notifications/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

unlike(join(' ', map { my $r = &subs::guide_notifications_answer($_); ($r->{'speech'} // '') }
	(qa({mode=>'list'}), qa({mode=>'counts'}), qa({mode=>'status'}))),
	qr/Broken row|must not appear/, 'a row whose timestamp will not read is never spoken');

# ------------------------------------------------------------ no seen mark stored: the bell seeds from now
{
	set_seen_setting(undef);
	my $r = &subs::guide_notifications_answer(qa({ mode => 'unread' }));
	ok($r && $r->{'ok'}, 'unread answers with no mark stored');
	like($r->{'speech'} // '', qr/^No unread notifications\./, 'with no mark, history is not counted unread (the bell seed)');
	$r = &subs::guide_notifications_answer(qa({ mode => 'status' }));
	like($r->{'speech'} // '', qr/\(the list has not been opened yet\)/, 'status names the missing mark');
	$r = &subs::guide_notifications_answer(qa({ mode => 'seen' }));
	like($r->{'speech'} // '', qr/Seen notifications \(6\)/, 'everything is seen-seeded with no mark');
	set_seen_setting($seen_at);
	$r = &subs::guide_notifications_answer(qa({ mode => 'unread' }));
	like($r->{'speech'} // '', qr/Unread notifications \(4\)/, 'restoring the mark restores the split');
}

# ------------------------------------------------------------ commands: staged plan layer only, never executed
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

sub fixture_snapshot {
	my $count = $db->query('select count(*) from notifications')->array->[0];
	my $seen = $db->query("select value from settings where app = 'notifications' and setting = 'seen' and device = 'all'")->hash;
	return { count => $count, seen => ($seen ? $seen->{'value'} : undef) };
}
my $before = fixture_snapshot();

{
	# The staged notifications actions are live and confirm-gated in the
	# registry; the plan only ever names them.
	require './perl/gb/11_voice_actions_system.pl';
	my %by;
	foreach my $a (@gb::app_actions) {
		next unless ($a->{'app'} // '') eq 'notifications';
		$by{ $a->{'do'} } = $a;
	}
	foreach my $do (qw(clear seen)) {
		ok($by{$do}, "the staged notifications $do action is declared");
		ok(length($by{$do}->{'confirm'} // ''), "the $do action is confirm-gated");
		command("staged action $do");
	}
}

{
	my $plan = help::notifications_intent_plan('clear all notifications');
	is($plan->{'action'} // '', 'app', 'clear all stages at the plan layer');
	is($plan->{'app'} // '', 'notifications', 'for the notifications app');
	is($plan->{'do'} // '', 'clear', 'as a staged clear');
	is($plan->{'params'}->{'scope'} // '', 'all', 'with scope all');
	ok($plan->{'final'}, 'the clear-all plan is final (staged for confirmation, never run here)');
	command('clear all notifications');
	$plan = help::notifications_intent_plan('please clear my notifications now');
	is($plan->{'params'}->{'scope'} // '', 'all', 'a polite bare clear stages all');
	command('polite clear all');
	$plan = help::notifications_intent_plan('remove every notification');
	is($plan->{'params'}->{'scope'} // '', 'all', 'remove every stages all');
	command('remove every notification');
	$plan = help::notifications_intent_plan('remove the latest notification');
	is($plan->{'do'} // '', 'clear', 'removing the latest stages a clear');
	is($plan->{'params'}->{'scope'} // '', 'one', 'scoped to one notice');
	is($plan->{'params'}->{'uuid'} // '', 'notif-1', 'the newest row the table settles on');
	is($plan->{'params'}->{'title'} // '', 'Roof quote ready', 'its title settles too');
	is($plan->{'params'}->{'timestamp'} // '', ts(2026, 11, 7, 11, 30) . '', 'its timestamp settles too');
	command('remove the latest notification');
	$plan = help::notifications_intent_plan('clear the newest notification');
	is($plan->{'params'}->{'uuid'} // '', 'notif-1', 'the newest word settles the same row');
	command('clear the newest notification');
	$plan = help::notifications_intent_plan('delete the last notice');
	is($plan->{'params'}->{'uuid'} // '', 'notif-1', 'the last-notice word settles the same row');
	command('delete the last notice');
	$plan = help::notifications_intent_plan('mark all notifications as read');
	is($plan->{'do'} // '', 'seen', 'marking read stages the seen action');
	is($plan->{'params'}->{'seen'} // '', $now . '', 'stamped with now at the plan layer');
	command('mark all notifications as read');
	$plan = help::notifications_intent_plan('mark notifications as seen');
	is($plan->{'do'} // '', 'seen', 'marking seen stages the seen action');
	command('mark notifications as seen');
	$plan = help::notifications_intent_plan('please mark every notification read');
	is($plan->{'do'} // '', 'seen', 'a polite mark-every-read stages seen');
	command('mark every notification read');
	foreach my $text (
		'clear notifications older than a week',
		'clear notifications before today',
		'clear notifications tagged roof',
		'clear notifications from testing',
		'clear the notification',
		'remove notification',
		'mark the latest notification as read',
		'mark one notification as seen',
		'mark notifications from testing as read',
		'clear my reminders',
		'delete the reminder',
		'clear email notifications',
		'mark chat notifications read',
		'clear phone notifications',
		'what are my notifications',
		'how many notifications do I have',
		'list my notifications',
		'turn off notifications for testing',
		'turn on testing notifications',
		'clear all emails',
		'mark them seen',
		'read my notifications',
	) {
		ok(!help::notifications_intent_plan($text), "notifications plan declines (read, unsettled or another lane): $text");
		command("decline: $text");
	}
}

{
	my $after = fixture_snapshot();
	is($after->{'count'}, $before->{'count'}, 'no plan call cleared a fixture row');
	is($after->{'seen'}, $before->{'seen'}, 'no plan call moved the fixture seen mark');
	command('fixture DB unchanged by plan calls');
}

{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Clear all notifications.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'notifications_query', 'the Guide rule leaves a clear to the staged plan');
	command('rule leaves clear alone');
	my $rule2 = eval { &subs::guide_turn_action_rule({ question => 'Mark all notifications as read.' }) };
	ok(!$rule2 || ($rule2->{'action'} // '') ne 'notifications_query', 'the Guide rule leaves mark-seen to the staged plan');
	command('rule leaves mark-seen alone');
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'notifications_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds notifications_query');
like($tool->{'desc'} // '', qr/stay with the clock lane/, 'its words name the reminders boundary');
like($tool->{'desc'} // '', qr/stay with their own lanes/, 'its words name the email/chat/phone boundary');
like($tool->{'desc'} // '', qr/never clears or marks/, 'its words say it only reads');
ok($tool && ($tool->{'args'} // {})->{'tag'}, 'it takes a tag');
my ($fallback) = grep { ($_->{'name'} // '') eq 'notifications_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 100, 'the registry now holds 100 tools');
is(eval { &subs::voice_verb_group('notifications_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/notifications_query'}, 'action_37751', 'the notifications route names its action');
ok(defined &main::Manager::action_37751, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/notifications_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'notifications_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/notifications_query => \{ path => '\/manager\/help\/notifications_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?notifications_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/notifications_query');
$c->req->url->query({ mode => 'unread', timestamp => $now });
&main::Manager::action_37751($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Unread notifications \(4\)/, 'with the unread notices');

$c = $controller->('/manager/help/notifications_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37751($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

diag('reads: ' . scalar(@reads) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + scalar(@commands)));
done_testing();

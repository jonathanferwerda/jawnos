# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideClock.pm perl/help.pl
# covers:    the fast path for Clock questions: spoken and typed timer,
#           reminder, alarm, next-alarm, snooze, format/time-zone, chime,
#           finished-timer, count, named-alarm and status questions settle
#           without the model in the watch funnel, the Guide's deterministic
#           rule and its learned fast path - while the parser declines creating
#           a reminder or an alarm (remind/schedule owns them), every timer or
#           alarm command, the agenda and a free/busy window, the browser's
#           world clock and stopwatch, the notifications app's notices and the
#           neighbouring panels. Commands stay at the plan layer:
#           help::clock_intent_plan stages a timer start with the duration the
#           words settle, a stop of the one running timer, and a snooze of the
#           one ringing alarm; everything else declines. Fixtures are a temp
#           database with a frozen clock: nothing starts, stops, snoozes or
#           rings, and no staged plan changes a row.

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
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-clockfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table remote_machines (hostname text, fqdn text, signatorial text, device text)');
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

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my $now = ts(2026, 12, 13, 12, 0, 0);    # a Sunday, noon UTC
local *subs::rightNow = sub { $now };
local *subs::clock_zone_house = sub { 'UTC' };
local *subs::signatorial_designer = sub { 'test-machine' };
local *Manager::help_app_visible = sub { 1 };

sub setting_row {
	my ($app, $setting, $device, $value) = @_;
	$db->query('insert into settings (setting,value,app,server_time,device,timestamp) values (?,?,?,?,?,?)',
		$setting, $value, $app, $now, $device, $now);
}

setting_row('misc', 'clock_format', 'all', '24');
setting_row('misc', 'clock_timezone', 'all', 'UTC');

my @alarms = (
	{
		uuid => 'alarm-ring', label => 'Ringing', hour => 6, minute => 0,
		days => [1], enabled => 1, ringing => 1, sound => 'notifications/ring.mp3',
		volume => 70, ramp => 60, snooze => 5, machines => ['test-machine'],
		updated => $now, created => $now,
	},
	{
		uuid => 'alarm-wake', label => 'Wake', hour => 7, minute => 30,
		days => [1], enabled => 1, sound => 'notifications/ring.mp3',
		volume => 70, ramp => 60, snooze => 5, machines => ['test-machine'],
		updated => $now, created => $now,
	},
);
setting_row('clock', 'alarms', 'house', encode_json(\@alarms));

my @timers = (
	{
		uuid => 'timer-soup', label => 'Soup', seconds => 300,
		started_at => $now - 60000, ends_at => $now + 240000, state => 'running',
		sound => 'notifications/chime.mp3', volume => 70, silent => 0,
		chime => 1, speak => 1, kind => 'timer', machines => [], created => $now - 60000,
	},
);
setting_row('clock', 'timers', 'computer', encode_json(\@timers));
setting_row('clock', 'notifications', 'house', encode_json([]));

sub fast { my ($t) = @_; return eval { &subs::voice_funnel_fast($t, {}) } }
sub params { my ($t) = @_; return eval { &subs::_voice_funnel_clock_params($t, {}) } }
sub rule { my ($t) = @_; return eval { &subs::guide_turn_action_rule({ question => $t }) } }
sub learned { my ($t) = @_; return eval { &subs::_guide_fast_params('clock_query', $t, {}) } }

# ------------------------------------------------------------ claimed reads
my @claimed = (
	[ 'What alarms do I have?', 'alarms', qr/^Alarms \(2\): / ],
	[ 'List my timers.', 'timers', qr/^Running timers \(1\): 'Soup'/ ],
	[ 'How much time is left on my timer?', 'remaining', qr/^Time left: 'Soup'/ ],
	[ 'What reminders do I have?', 'reminders', qr/^No reminder is running\.$/ ],
	[ 'When is my next alarm?', 'next', qr/^Next alarm: / ],
	[ 'Is my alarm snoozed?', 'snooze', qr/^No alarm is snoozed\.$/ ],
	[ 'What is my clock format?', 'settings', qr/^Clock: 24-hour format, UTC time zone\.$/ ],
	[ 'What chime does my alarm use?', 'chimes', qr/^Alarm sounds: / ],
	[ 'What timers have finished?', 'history', qr/^No finished timer is kept\.$/ ],
	[ 'How many alarms do I have?', 'counts', qr/^Clock: 2 alarms/ ],
	[ 'What is the wake alarm?', 'alarm', qr/^Alarm 'Wake'/ ],
	[ 'What is my clock status?', 'status', qr/^Clock: 2 alarms/ ],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'clock_query', "the funnel handles it as clock_query: $text");
	like($r->{'speech'} // '', $expect, "the funnel answers from the stored state: $text");
	my $g = rule($text);
	ok($g && ($g->{'action'} // '') eq 'clock_query', "the Guide rule settles it as clock_query: $text");
	my $l = learned($text);
	ok($l && ref $l eq 'HASH', "the learned fast path settles it: $text");
}

# ------------------------------------------------------------ the seams decline
{
	my %declines = (
		'Set an alarm for 7am.' => 'alarm creation',
		'Wake me at 7.' => 'an alarm wake',
		'Remind me in 10 minutes.' => 'a reminder',
		'Schedule a reminder for tomorrow.' => 'a scheduled reminder',
		'Start a timer for 5 minutes.' => 'a timer start',
		'Stop my timer.' => 'a timer stop',
		'Cancel the countdown.' => 'a timer cancel',
		'Snooze my alarm.' => 'a snooze command',
		'Dismiss the alarm.' => 'an alarm dismiss',
		'Delete my timer.' => 'a timer delete',
		'Am I free at 3pm?' => 'a free/busy window',
		'What appointments do I have?' => 'the agenda',
		'What time is it in Tokyo?' => 'the world clock',
		'What is my stopwatch time?' => 'the stopwatch',
		'What notifications do I have?' => 'the notifications app',
		'What is playing?' => 'music playback',
		'Any new emails?' => 'mail',
		'What is the weather?' => 'weather',
		'What time is it?' => 'a bare time question',
	);
	foreach my $text (sort keys %declines) {
		my $p = params($text);
		ok(!$p, 'the clock parser declines ' . $declines{$text} . ": $text");
	}
	# The seam is pinned both ways: Sound and Notifications already decline
	# the Clock's chime and reminder words, and the clock lane declines their
	# shapes in return (the declines above).
	my $sound = eval { &subs::_voice_funnel_sound_params('What chime does my alarm use?', {}) };
	ok(!$sound, 'sound declines the clock chime question');
	my $notices = eval { &subs::_voice_funnel_notifications_params('What reminders do I have?', {}) };
	ok(!$notices, 'notifications declines the clock reminders question');
}

# ------------------------------------------------------------ the plan owns every command
{
	my $plan = help::clock_intent_plan('Start a timer for 5 minutes.');
	ok($plan && $plan->{'action'} eq 'app' && $plan->{'app'} eq 'clock' && $plan->{'do'} eq 'timer',
		'a timer start stages the clock timer action');
	is($plan->{'params'}{'action'} // '', 'start', 'the plan starts the timer');
	is($plan->{'params'}{'seconds'} // '', '300', 'the plan carries the five minutes in seconds');
	ok($plan->{'final'}, 'the timer start plan is final');

	$plan = help::clock_intent_plan('Set a timer for 1 hour 30 minutes.');
	ok($plan && ($plan->{'params'}{'seconds'} // '') eq '5400', 'a compound duration settles in seconds');
	$plan = help::clock_intent_plan('Start a 90 second timer.');
	ok($plan && ($plan->{'params'}{'seconds'} // '') eq '90', 'a seconds-only duration settles');
	$plan = help::clock_intent_plan('Start a timer for 1000 seconds.');
	ok($plan && ($plan->{'params'}{'seconds'} // '') eq '1000', 'a four-digit seconds duration settles');
	$plan = help::clock_intent_plan('Start a timer.');
	ok(!$plan, 'a timer start with no duration is not staged');
	$plan = help::clock_intent_plan('Start a 5 minute tea timer.');
	ok(!$plan, 'a named activity is not treated as a bare duration');
	$plan = help::clock_intent_plan('Start a timer for 100 hours.');
	ok(!$plan, 'a duration beyond the timer cap declines');

	$plan = help::clock_intent_plan('Stop the timer.');
	ok($plan && $plan->{'do'} eq 'timer' && ($plan->{'params'}{'action'} // '') eq 'stop',
		'a stop stages the clock timer action');
	is($plan->{'params'}{'uuid'} // '', 'timer-soup', 'the one running timer settles the uuid');
	$plan = help::clock_intent_plan('Cancel my countdown.');
	ok($plan && ($plan->{'params'}{'uuid'} // '') eq 'timer-soup', 'the countdown alias settles the same timer');

	my $timer_row = $db->query('select id from settings where app = ? and setting = ? and device = ?', 'clock', 'timers', 'computer')->hash;
	my @two = (@timers, {
		uuid => 'timer-tea', label => 'Tea', seconds => 120,
		started_at => $now, ends_at => $now + 120000, state => 'running',
		sound => 'notifications/chime.mp3', volume => 70, silent => 0,
		chime => 1, speak => 1, kind => 'timer', machines => [], created => $now,
	});
	$db->query('update settings set value = ? where id = ?', encode_json(\@two), $timer_row->{'id'});
	$plan = help::clock_intent_plan('Stop the timer.');
	ok(!$plan, 'two running timers are ambiguous and decline');
	$db->query('update settings set value = ? where id = ?', encode_json(\@timers), $timer_row->{'id'});

	$plan = help::clock_intent_plan('Snooze the alarm.');
	ok($plan && $plan->{'do'} eq 'alarm' && ($plan->{'params'}{'action'} // '') eq 'snooze',
		'a snooze stages the clock alarm action');
	is($plan->{'params'}{'uuid'} // '', 'alarm-ring', 'the one ringing alarm settles the uuid');
	$plan = help::clock_intent_plan('Snooze the alarm for 10 minutes.');
	ok($plan && ($plan->{'params'}{'minutes'} // '') eq '10', 'the snooze length rides along');
	$plan = help::clock_intent_plan('Snooze the alarm for 90 minutes.');
	ok(!$plan, 'a snooze beyond an hour declines');

	my $alarm_row = $db->query('select id from settings where app = ? and setting = ? and device = ?', 'clock', 'alarms', 'house')->hash;
	my @quiet = map { my %copy = %{$_}; $copy{'ringing'} = 0; \%copy } @alarms;
	$db->query('update settings set value = ? where id = ?', encode_json(\@quiet), $alarm_row->{'id'});
	$plan = help::clock_intent_plan('Snooze the alarm.');
	ok(!$plan, 'a snooze with no ringing alarm declines');
	$db->query('update settings set value = ? where id = ?', encode_json(\@alarms), $alarm_row->{'id'});

	for my $decline (
		'Set an alarm for 7am.',
		'Wake me at 7.',
		'Remind me in ten minutes.',
		'Dismiss the alarm.',
		'Delete the alarm.',
		'Stop the alarm.',
		'Turn off my alarm.',
		'mark all as read',
		'What timers are running?',
		'List my alarms.',
		'Am I free tomorrow?',
		'What appointments do I have?',
		'Start the timer music.',
	) {
		ok(!help::clock_intent_plan($decline), "the plan declines: $decline");
	}

	require './perl/gb/11_voice_actions_system.pl';
	my %declared = map { ($_->{'app'} // '') . '/' . ($_->{'do'} // '') => $_ } @gb::app_actions;
	ok($declared{'clock/timer'}, 'clock/timer is a declared clock action');
	is($declared{'clock/timer'}{'kind'} // '', 'write', 'the timer action is a write, so it needs confirmation');
	ok($declared{'clock/alarm'}, 'clock/alarm is a declared clock action');
	is($declared{'clock/alarm'}{'kind'} // '', 'write', 'the alarm action is a write, so it needs confirmation');

	my $alarms_after = $db->query('select value from settings where app = ? and setting = ? and device = ?', 'clock', 'alarms', 'house')->hash;
	is($alarms_after->{'value'}, encode_json(\@alarms), 'the plan layer never changed the alarm row');
	my $timers_after = $db->query('select value from settings where app = ? and setting = ? and device = ?', 'clock', 'timers', 'computer')->hash;
	is($timers_after->{'value'}, encode_json(\@timers), 'the plan layer never changed the timer row');
}

done_testing();

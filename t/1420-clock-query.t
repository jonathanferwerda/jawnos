# tests-for: lib/JawnOS/Domain/GuideClock.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Guide's clock_query tool: the Clock panel's own stored state -
#           the running timers on this machine, the shared Reminders, the time
#           left, the house alarms with their days/on-off/next ring, one named
#           alarm in full, the next alarm, a snoozed alarm, the clock's 12/24
#           format and house time zone, the stored chime choice, the finished
#           and cancelled timers, counts and the whole status. The unbacked
#           modes (world clock, stopwatch, free/busy, a live ring) decline with
#           their reasons. Fixtures are a temp database only, with a frozen
#           clock: nothing starts, stops, snoozes or rings an alarm, and the
#           settings rows are asserted unchanged.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-clockq-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

setting_row('misc', 'clock_format', 'all', '12');
setting_row('misc', 'clock_timezone', 'all', 'UTC');

my @alarms = (
	{
		uuid => 'alarm-wake', label => 'Wake', hour => 7, minute => 30,
		days => [1, 3], enabled => 1, app => 'programming',
		sound => 'notifications/ring.mp3', volume => 70, ramp => 60, snooze => 5,
		machines => ['test-machine'], updated => $now, created => $now,
	},
	{
		uuid => 'alarm-nap', label => 'Nap', hour => 13, minute => 0,
		days => [], date => '2026-12-15', enabled => 0,
		sound => 'notifications/chime.mp3', volume => 40, ramp => 0, snooze => 10,
		machines => ['test-machine'], updated => $now, created => $now,
	},
	{
		uuid => 'alarm-snooze', label => 'Snooze Me', hour => 6, minute => 15,
		days => [2], enabled => 1, sound => 'notifications/ring.mp3',
		volume => 55, ramp => 30, snooze => 5, snooze_until => $now + 5 * 60000,
		machines => ['test-machine'], updated => $now, created => $now,
	},
);
setting_row('clock', 'alarms', 'house', encode_json(\@alarms));

my @timers = (
	{
		uuid => 'timer-soup', label => 'Soup', seconds => 300,
		started_at => $now - 48000, ends_at => $now + 252000, state => 'running',
		sound => 'notifications/chime.mp3', volume => 70, silent => 0,
		chime => 1, speak => 1, kind => 'timer', machines => [], created => $now - 48000,
	},
	{
		uuid => 'timer-tea', label => 'Tea', seconds => 600,
		started_at => $now - 700000, ends_at => $now - 100000, ended_at => $now - 100000,
		state => 'done', sound => 'notifications/chime.mp3', volume => 70,
		silent => 0, chime => 1, speak => 1, kind => 'timer', machines => [],
		created => $now - 700000,
	},
	{
		uuid => 'timer-old', label => 'Old', seconds => 300,
		started_at => $now - 3900000, ends_at => $now - 3600000, ended_at => $now - 3600000,
		state => 'cancelled', sound => 'notifications/chime.mp3', volume => 70,
		silent => 0, chime => 1, speak => 1, kind => 'timer', machines => [],
		created => $now - 3900000,
	},
);
setting_row('clock', 'timers', 'computer', encode_json(\@timers));

my @reminders = (
	{
		uuid => 'rem-shower', label => 'Shower', seconds => 3600,
		started_at => $now, ends_at => $now + 3600000, state => 'running',
		sound => 'notifications/chime.mp3', volume => 70, silent => 0,
		chime => 1, speak => 0, kind => 'notification', machines => ['all'],
		created => $now,
	},
	{
		uuid => 'rem-pill', label => 'Pill', seconds => 60,
		started_at => $now - 7260000, ends_at => $now - 7200000, ended_at => $now - 7200000,
		state => 'done', sound => 'notifications/chime.mp3', volume => 70,
		silent => 0, chime => 1, speak => 1, kind => 'notification',
		machines => ['all'], created => $now - 7260000,
	},
);
setting_row('clock', 'notifications', 'house', encode_json(\@reminders));

sub qa {
	my ($extra) = @_;
	return &subs::guide_clock_answer({ timestamp => $now, %{ $extra || {} } });
}

my $before = join '|', map { ($_->{'setting'} // '') . '=' . ($_->{'value'} // '') }
	@{ $db->query('select setting, value from settings order by setting, device')->hashes };

# ------------------------------------------------------------ status and counts
{
	my $r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/^Clock: 3 alarms \(2 on\), 1 timer running, 1 reminder running, 3 finished/,
		'the status counts alarms, timers, reminders and finished rows');
	like($r->{'speech'}, qr/; 1 snoozed/, 'the status names the snoozed alarm count');
	like($r->{'speech'}, qr/next is 'Snooze Me' on Sunday, December 13, 2026 at 12:05 PM/,
		'a snooze is the next ring');
	like($r->{'speech'}, qr/12-hour format, UTC time zone/, 'the status carries the stored format and zone');
	for my $alias (qw(summary overview)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Clock: 3 alarms/, "the status answers through '$alias'");
	}
	$r = qa({});
	like($r->{'speech'}, qr/^Clock: /, 'an empty mode answers the status');

	$r = qa({ mode => 'counts' });
	like($r->{'speech'}, qr/^Clock: 3 alarms \(2 on, 1 snoozed\), 1 running timer, 1 running reminder, 3 finished\.$/,
		'counts carry every list and the snooze');
	for my $alias (qw(count)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Clock: 3 alarms/, "counts answer through '$alias'");
	}
	$r = qa({ mode => 'teleport' });
	ok($r && !$r->{'ok'}, 'an unknown mode declines');
	like($r->{'error'} // '', qr/could not read that clock question/, 'the unknown mode says so');
}

# ------------------------------------------------------------ timers, reminders, remaining
{
	my $r = qa({ mode => 'timers' });
	like($r->{'speech'}, qr/^Running timers \(1\): 'Soup' timer with 4 minutes 12 seconds left/,
		'the running timer carries its time left');
	like($r->{'speech'}, qr/at Sunday, December 13, 2026 at 12:04 PM/, 'the timer names its end');
	for my $alias (qw(timer running countdowns)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Running timers \(1\)/, "the timer list answers through '$alias'");
	}
	$r = qa({ mode => 'timers', q => 'zzz' });
	like($r->{'speech'}, qr/^No timer matching zzz is running\.$/, 'an unmatched timer filter says so');

	$r = qa({ mode => 'reminders' });
	like($r->{'speech'}, qr/^Running reminders \(1\): 'Shower' reminder with 1 hour left/,
		'the running reminder carries its time left');
	like($r->{'speech'}, qr/rings Every machine/, 'the reminder names where it rings');
	$r = qa({ mode => 'reminder' });
	like($r->{'speech'}, qr/^Running reminders \(1\)/, 'the reminder list answers through its singular');

	$r = qa({ mode => 'remaining' });
	like($r->{'speech'}, qr/^Time left: 'Soup' timer with 4 minutes 12 seconds left/,
		'the time left reads the timer first');
	like($r->{'speech'}, qr/'Shower' reminder with 1 hour left/, 'the time left includes the reminder');
	$r = qa({ mode => 'time_left' });
	like($r->{'speech'}, qr/^Time left: /, 'the time left answers through its alias');
	$r = qa({ mode => 'remaining', q => 'soup' });
	like($r->{'speech'}, qr/^Time left matching soup: 'Soup'/, 'a name narrows the time left');
	$r = qa({ mode => 'remaining', q => 'zzz' });
	like($r->{'speech'}, qr/^No timer matching zzz is running\.$/, 'an unmatched name says so');
}

# ------------------------------------------------------------ alarms, one alarm, next, snooze
{
	my $r = qa({ mode => 'alarms' });
	like($r->{'speech'}, qr/^Alarms \(3\): 'Wake' at 7:30 AM, on Monday and Wednesday/,
		'the alarm list names the time, days and on state');
	like($r->{'speech'}, qr/next Monday, December 14, 2026 at 7:30 AM/, 'the alarm list carries the next ring');
	like($r->{'speech'}, qr/'Nap' at 1:00 PM, on 2026-12-15 \(off\)/, 'a dated alarm reads once and off');
	like($r->{'speech'}, qr/'Snooze Me'[^;]*, snoozed until Sunday, December 13, 2026 at 12:05 PM/,
		'the snoozed alarm says until when');
	for my $alias (qw(list alarm_list)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Alarms \(3\)/, "the alarm list answers through '$alias'");
	}
	$r = qa({ mode => 'alarms', q => 'wake' });
	like($r->{'speech'}, qr/^Alarms matching wake \(1\): 'Wake'/, 'a filter narrows the alarm list');
	$r = qa({ mode => 'alarms', q => 'zzz' });
	like($r->{'speech'}, qr/^No alarm matching zzz is set\.$/, 'an unmatched alarm filter says so');

	$r = qa({ mode => 'alarm', name => 'wake' });
	like($r->{'speech'}, qr/^Alarm 'Wake' at 7:30 AM, on Monday and Wednesday, enabled;/,
		'one named alarm reads in full');
	like($r->{'speech'}, qr/linked to Programming/, 'one alarm names its linked app');
	like($r->{'speech'}, qr/sound Ring/, 'one alarm names its stored chime');
	like($r->{'speech'}, qr/volume 70%, ramp 60 seconds, snooze 5 minutes/, 'one alarm carries its volume and ramps');
	like($r->{'speech'}, qr/shared with Me/, 'one alarm names its sharing');
	for my $alias (qw(one detail)) {
		$r = qa({ mode => $alias, name => 'wake' });
		like($r->{'speech'}, qr/^Alarm 'Wake'/, "one alarm answers through '$alias'");
	}
	$r = qa({ mode => 'alarm', uuid => 'alarm-nap' });
	like($r->{'speech'}, qr/^Alarm 'Nap'/, 'one alarm reads by its uuid');
	$r = qa({ mode => 'alarm', name => 'zzz' });
	like($r->{'speech'}, qr/^No alarm matches that\.$/, 'an unknown alarm says so');
	$r = qa({ mode => 'alarm' });
	ok($r && !$r->{'ok'}, 'a nameless one-alarm read declines');
	like($r->{'error'} // '', qr/Name an alarm/, 'the nameless read says what is missing');

	$r = qa({ mode => 'next' });
	like($r->{'speech'}, qr/^Next alarm: 'Snooze Me' on Sunday, December 13, 2026 at 12:05 PM\.$/,
		'the next alarm is the snoozed one');
	$r = qa({ mode => 'next_alarm' });
	like($r->{'speech'}, qr/^Next alarm: /, 'the next alarm answers through its alias');

	$r = qa({ mode => 'snooze' });
	like($r->{'speech'}, qr/^Snoozed alarms \(1\): 'Snooze Me' until Sunday, December 13, 2026 at 12:05 PM\.$/,
		'the snooze state names the alarm and its moment');
	$r = qa({ mode => 'snoozed' });
	like($r->{'speech'}, qr/^Snoozed alarms \(1\)/, 'the snooze state answers through its alias');
}

# ------------------------------------------------------------ settings, chimes, history
{
	my $r = qa({ mode => 'settings' });
	is($r->{'speech'}, 'Clock: 12-hour format, UTC time zone.', 'the settings carry the stored format and zone');
	for my $alias (qw(setting format timezone)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Clock: 12-hour format, UTC time zone\.$/, "the settings answer through '$alias'");
	}

	$r = qa({ mode => 'chimes' });
	like($r->{'speech'}, qr/^Alarm sounds: 'Wake' Ring, 'Nap' Chime, 'Snooze Me' Ring\./,
		'the chimes name each alarm\'s stored sound');
	like($r->{'speech'}, qr/Timers: 'Soup' chimes and says it; 'Shower' chimes\./,
		'the chimes carry each timer\'s chime and speak flags');
	for my $alias (qw(chime sounds)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Alarm sounds: /, "the chimes answer through '$alias'");
	}

	$r = qa({ mode => 'history' });
	like($r->{'speech'}, qr/^Finished timers \(3\): 'Tea' finished at Sunday, December 13, 2026 at 11:58 AM after 10 minutes/,
		'the history lists the finished timer first');
	like($r->{'speech'}, qr/'Old' cancelled at Sunday, December 13, 2026 at 11:00 AM after 5 minutes/,
		'a cancelled timer keeps its state');
	like($r->{'speech'}, qr/'Pill' finished at Sunday, December 13, 2026 at 10:00 AM after 1 minute/,
		'a finished reminder is kept too');
	for my $alias (qw(finished timer_history)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Finished timers \(3\)/, "the history answers through '$alias'");
	}
	$r = qa({ mode => 'history', q => 'tea' });
	like($r->{'speech'}, qr/^Finished timers \(1\): 'Tea'/, 'a filter narrows the history');
	$r = qa({ mode => 'history', q => 'zzz' });
	like($r->{'speech'}, qr/^No finished timer matching zzz is kept\.$/, 'an unmatched history filter says so');
}

# ------------------------------------------------------------ the unbacked modes decline
{
	for my $mode (qw(world world_clock stopwatch freebusy ring live)) {
		my $r = qa({ mode => $mode });
		ok($r && !$r->{'ok'}, "the '$mode' mode declines");
		like($r->{'error'} // '', qr/browser|calendar|operating-system|live/i,
			"the '$mode' decline names the real source");
	}
	my $src = do { local $/; open my $srcfh, '<:encoding(UTF-8)', "$FindBin::Bin/../lib/JawnOS/Domain/GuideClock.pm" or die $!; <$srcfh> };
	like($src, qr/localStorage/, 'the module documents the browser-kept world clock and stopwatch');
	like($src, qr/appointment\/freebusy/, 'the module documents the free/busy boundary');
	like($src, qr/read-only/i, 'the module documents that it only reads');
}

# ------------------------------------------------------------ the empty shapes
{
	my $alarm_row = $db->query('select id from settings where app = ? and setting = ? and device = ?', 'clock', 'alarms', 'house')->hash;
	my $timer_row = $db->query('select id from settings where app = ? and setting = ? and device = ?', 'clock', 'timers', 'computer')->hash;
	my $rem_row = $db->query('select id from settings where app = ? and setting = ? and device = ?', 'clock', 'notifications', 'house')->hash;
	my @off = map { my %copy = %{$_}; $copy{'enabled'} = 0; $copy{'snooze_until'} = 0; \%copy } @alarms;
	$db->query('update settings set value = ? where id = ?', encode_json(\@off), $alarm_row->{'id'});
	my $r = qa({ mode => 'next' });
	is($r->{'speech'}, 'No alarm is armed.', 'no enabled alarm answers honestly');
	$r = qa({ mode => 'snooze' });
	is($r->{'speech'}, 'No alarm is snoozed.', 'no snoozed alarm answers honestly');
	$r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/no alarm is armed/, 'the status says no alarm is armed');
	$db->query('update settings set value = ? where id = ?', encode_json(\@alarms), $alarm_row->{'id'});

	$db->query('update settings set value = ? where id = ?', encode_json([ $timers[0] ]), $timer_row->{'id'});
	$db->query('update settings set value = ? where id = ?', encode_json([ $reminders[0] ]), $rem_row->{'id'});
	$r = qa({ mode => 'history' });
	is($r->{'speech'}, 'No finished timer is kept.', 'a list with only running rows keeps no history');
	$db->query('update settings set value = ? where id = ?', encode_json(\@timers), $timer_row->{'id'});
	$db->query('update settings set value = ? where id = ?', encode_json(\@reminders), $rem_row->{'id'});
}

# ------------------------------------------------------------ the small helpers
{
	is(&subs::_guide_clock_span(3600), '1 hour', 'an hour reads in the singular');
	is(&subs::_guide_clock_span(60), '1 minute', 'a minute reads in the singular');
	is(&subs::_guide_clock_span(61), '1 minute 1 second', 'minutes and seconds join');
	is(&subs::_guide_clock_span(0), '0 seconds', 'nothing left reads as zero seconds');
	is(&subs::_guide_clock_time_text({ hour => 0, minute => 5 }, '24'), '00:05', 'the 24-hour form keeps its leading zero');
	is(&subs::_guide_clock_time_text({ hour => 0, minute => 5 }, '12'), '12:05 AM', 'midnight reads 12 in the 12-hour form');
	is(&subs::_guide_clock_time_text({ hour => 13, minute => 0 }, '12'), '1:00 PM', 'the 12-hour afternoon reads');
	is(&subs::_guide_clock_days_text({ days => [] }), 'once', 'no days reads once');
	is(&subs::_guide_clock_days_text({ days => [0] }), 'every Sunday', 'one day reads every');
	is(&subs::_guide_clock_days_text({ days => [0, 6] }), 'on Sunday and Saturday', 'two days join with and');
	is(&subs::_guide_clock_sound_name('notifications/chime.mp3'), 'Chime', 'a shipped chime reads its label');
	like(&subs::_guide_clock_sound_name('notifications/weird-name.ogg'), qr/^Weird name$/, 'an unknown file reads its cleaned name');
	my $found = &subs::_guide_clock_find_alarm([ { label => 'Wake', uuid => 'a' }, { label => 'Wake Two', uuid => 'b' } ], 'wak', '');
	ok($found->{'ambiguous'}, 'two loose alarm matches are ambiguous');
	$found = &subs::_guide_clock_find_alarm(\@alarms, '', 'no-such-uuid');
	ok($found->{'ok'} && !$found->{'alarm'}, 'an unknown uuid matches no alarm');
	$found = &subs::_guide_clock_find_alarm([ { label => 'Nap', uuid => 'a' }, { label => 'Naps', uuid => 'b' } ], 'na', '');
	ok($found->{'ambiguous'}, 'a short loose name with two matches declines');
}

# ------------------------------------------------------------ filters and aliases
{
	my $r = qa({ mode => 'reminders', q => 'zzz' });
	like($r->{'speech'}, qr/^No reminder matching zzz is running\.$/, 'an unmatched reminder filter says so');
	$r = qa({ mode => 'timers', q => 'soup' });
	like($r->{'speech'}, qr/^Running timers matching soup \(1\): 'Soup'/, 'a name narrows the timer list');
	$r = qa({ mode => 'alarms', q => 'WAKE' });
	like($r->{'speech'}, qr/^Alarms matching WAKE \(1\): 'Wake'/, 'the alarm filter ignores case');
	$r = qa({ mode => 'summary' });
	like($r->{'speech'}, qr/^Clock: 3 alarms/, 'the status answers through summary');
	$r = qa({ mode => 'left' });
	like($r->{'speech'}, qr/^Time left: /, 'the time left answers through left');
}

# ------------------------------------------------------------ the fixture never moved
{
	my $after = join '|', map { ($_->{'setting'} // '') . '=' . ($_->{'value'} // '') }
		@{ $db->query('select setting, value from settings order by setting, device')->hashes };
	is($after, $before, 'no read or mode changed a stored settings row');
	my $alarms_after = $db->query('select value from settings where app = ? and setting = ? and device = ?', 'clock', 'alarms', 'house')->hash;
	my $timers_after = $db->query('select value from settings where app = ? and setting = ? and device = ?', 'clock', 'timers', 'computer')->hash;
	is($alarms_after->{'value'}, encode_json(\@alarms), 'the house alarm row is unchanged byte for byte');
	is($timers_after->{'value'}, encode_json(\@timers), 'the timer row is unchanged byte for byte');
}

# ------------------------------------------------------------ declaration, route and wiring
{
	my $tools = read_file('perl/gb/guide_tools.jawncode');
	like($tools, qr/\(define-capability \(clock_query\)/, 'the jawncode source declares clock_query');
	my $fallback = read_file('perl/gb/03_engines_and_tools.pl');
	like($fallback, qr/name => 'clock_query'/, 'the fallback row declares clock_query');
	my $generated = read_file('perl/gb/guide_tools_generated.pl');
	like($generated, qr/'clock_query'/, 'the generated module carries clock_query');
	my $routes = read_file('lib/JawnOS/Routes/manager_help.pm');
	like($routes, qr{\[37755, 'get', '/manager/help/clock_query', 'action_37755'\]}, 'the route is 37755');
	my $controller = read_file('lib/JawnOS/Controller/manager_help.pm');
	like($controller, qr/sub action_37755/, 'the controller carries action_37755');
	like($controller, qr/clock_query/, 'the controller read-verb map names clock_query');
	like($controller, qr/clock_intent_plan/, 'the controller chain reaches the clock plan');
	my $js = read_file('public/js/manager/help.js');
	like($js, qr/clock_query/, 'the browser branch names clock_query');
	my $help = help_source();
	like($help, qr/sub clock_intent_plan/, 'the plan layer declares clock_intent_plan');
	my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
	like($part29, qr/clock_query/, 'the program read-route carries clock_query');
	my $ai = read_file('lib/JawnOS/Domain/Ai.pm');
	like($ai, qr/clock_query/, 'the voice read verbs carry clock_query');
	my $loader = read_file('lib/JawnOS/Domain/Loader.pm');
	like($loader, qr/guide_clock_answer/, 'the domain loader maps guide_clock_answer');
	my $clock = read_file('lib/JawnOS/Domain/GuideClock.pm');
	like($clock, qr/sub guide_clock_answer/, 'the module defines guide_clock_answer');
}

sub read_file {
	my ($path) = @_;
	open my $readfh, '<:encoding(UTF-8)', "$FindBin::Bin/../$path" or die "$path: $!";
	local $/;
	my $text = <$readfh>;
	close $readfh;
	return $text;
}

done_testing();

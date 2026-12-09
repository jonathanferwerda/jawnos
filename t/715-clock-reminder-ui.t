# tests-for: templates/apps/clock/body.html.ep templates/apps/clock/style.html.ep public/js/manager/clock/01_alarms_timers.js public/js/manager/clock.js public/js/manager/notifications.js
# covers:    The Clock timer form carries Repeat and First at, and Chime/Say it beside Mute; a repeat reminder posts to /manager/appointment/reminder_repeat with its schedule and epoch start; a plain timer still sends chime and speak; the alarm editor carries Speak the name in its save; and the Reminders list marks Mute, Chime and Speaks.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
my $body = read_file("$root/templates/apps/clock/body.html.ep");
my $style = read_file("$root/templates/apps/clock/style.html.ep");
my $alarms = read_file("$root/public/js/manager/clock/01_alarms_timers.js");
my $clock = read_file("$root/public/js/manager/clock.js");
my $notes = read_file("$root/public/js/manager/notifications.js");

# --- the repeat fields sit in the timer form --------------------------------
like($body, qr/<input type="text" class="clock_timer_repeat"[^>]*placeholder="<%= &subs::ui\('every Tuesday at 7pm for 2 months'\) %>"/,
	'the timer form carries a Repeat text input with its example');
like($body, qr/<input type="datetime-local" class="clock_timer_first"/,
	'the timer form carries a First at datetime-local input');
like($body, qr/data-clock-panel="timer"[\s\S]*?clock_timer_repeat_field[\s\S]*?clock_timer_first_field[\s\S]*?clock_add_timer/,
	'Repeat and First at sit in the timer form before Add');
like($body, qr/clock_timer_repeat_field[^>]*>\s*<span><%= &subs::ui\('Repeat'\) %>/,
	'the Repeat control is labelled Repeat');
like($body, qr/clock_timer_first_field[^>]*>\s*<span><%= &subs::ui\('First at'\) %>/,
	'the First at control is labelled First at');

# --- Chime and Say it are beside Mute and on by default ---------------------
like($body, qr/<input type="checkbox" class="clock_timer_chime".*?checked>/,
	'the timer form carries a Chime checkbox checked by default');
like($body, qr/<input type="checkbox" class="clock_timer_speak".*?checked>/,
	'the timer form carries a Say it checkbox checked by default');
like($body, qr/clock_timer_switches[\s\S]*?clock_timer_silent_field[\s\S]*?clock_timer_chime_field[\s\S]*?clock_timer_speak_field/,
	'the switches share one row');

# --- the add handler routes a repeat to the repeat route --------------------
like($alarms, qr/var repeat = \$\.trim\(panel\.find\('\.clock_timer_repeat'\)\.val\(\) \|\| ''\);/,
	'the add handler reads the Repeat field');
like($alarms, qr/if \(kind == 'notification' && repeat\) \{/,
	'a repeat is used only when the Reminder checkbox is on');
like($alarms, qr/url: '\/manager\/appointment\/reminder_repeat'/,
	'the repeat posts to the reminder_repeat route');
like($alarms, qr/var start = first \? new Date\(first\)\.getTime\(\) : Date\.now\(\);/,
	'First at converts the local datetime to epoch milliseconds');
like($alarms, qr/schedule: repeat, start: start/,
	'the repeat POST carries the schedule and the epoch start');
like($alarms, qr/chime: chime, speak: speak, silent: silent, machines: repeat_machines\.join\(','\)/,
	'the repeat POST carries the switches and the machine list');

# --- a plain timer still sends the switches --------------------------------
like($alarms, qr/var chime = panel\.find\('\.clock_timer_chime'\)\.is\(':checked'\) \? 1 : 0;/,
	'the add handler reads the Chime checkbox');
like($alarms, qr/var speak = panel\.find\('\.clock_timer_speak'\)\.is\(':checked'\) \? 1 : 0;/,
	'the add handler reads the Say it checkbox');
like($alarms, qr/action: 'start', kind: 'timer', .*?chime: chime, speak: speak/,
	'the timer POST includes chime and speak');

# --- the alarm editor carries Speak the name -------------------------------
like($clock, qr/class="clock_alarm_speak"/,
	'the opened alarm body carries a Speak the name checkbox');
like($clock, qr/var speak_on = \(alarm\.speak == null\) \? 1 : \(alarm\.speak \? 1 : 0\);/,
	'Speak the name is checked by default when the field is absent');
like($clock, qr/speak: row\.find\('\.clock_alarm_speak'\)\.is\(':checked'\) \? 1 : 0,/,
	'the alarm save payload includes speak');
like($clock, qr/\.clock_alarm_nfc_action, \.clock_alarm_speak', function \(\) \{/,
	'the Speak the name checkbox saves on change');

# --- the Reminders list marks the switches ---------------------------------
like($notes, qr/function notificationsAppRemindersOn\(value\)/,
	'the list reads an absent switch as on');
like($notes, qr/notifications_app_reminder_chime/,
	'the list carries a Chime marker');
like($notes, qr/notifications_app_reminder_speaks/,
	'the list carries a Speaks marker');
like($notes, qr/jawnosT\('Chime'\)/, 'the Chime marker is translated on demand');
like($notes, qr/jawnosT\('Speaks'\)/, 'the Speaks marker is translated on demand');

# --- the repeat fields and switch row are styled ---------------------------
like($style, qr/\.clock_timer_switches \{/, 'the switch row is laid out');
like($style, qr/\.clock_timer_repeat_field, \.clock_timer_new \.clock_timer_first_field/, 'the repeat fields span the form');

done_testing();

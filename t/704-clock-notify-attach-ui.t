# tests-for: templates/apps/clock/body.html.ep templates/apps/clock/style.html.ep public/js/manager/clock/01_alarms_timers.js perl/help/topics_apps.pl
# covers:    The Clock timer form carries a Reminder checkbox beside Mute; checking it sends kind=notification and turns the appointment picker into "start when it fires"; a notification shows a Reminder marker on the first paint and in the live list; and the help topic explains the distinction.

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
my $help = read_file("$root/perl/help/topics_apps.pl");

# --- the form has a Reminder control beside Mute ----------------------------
like($body, qr/<input type="checkbox" class="clock_timer_notification"/,
	'the timer form carries a Reminder checkbox');
like($body, qr/data-clock-panel="timer"[\s\S]*?clock_timer_notification[\s\S]*?clock_add_timer/,
	'the Reminder control sits in the timer form');
like($body, qr/clock_timer_notification_field[^>]*>\s*<span><%= &subs::ui\('Reminder'\) %>/,
	'the Reminder control is labelled with subs::ui(Reminder)');

# --- a notification shows a marker on the first paint ----------------------
like($body, qr/<% if \(\(\$timer->\{'kind'\} \|\| ''\) eq 'notification'\) \{ %>.*?clock_timer_notification_text.*?subs::ui\('Reminder'\)/s,
	'the server draws the Reminder marker on a notification');

# --- and the live list draws the same marker -------------------------------
like($alarms, qr/if \(timer\.kind == 'notification'\) \{ html \+= '<span class="clock_timer_notification_text">' \+ jawnosClockEsc\(jawnosT\('Reminder'\)\) \+ '<\/span>'; \}/,
	'the live timer list draws the Reminder marker');

# --- the add handler sends the chosen kind ----------------------------------
like($alarms, qr/var kind = panel\.find\('\.clock_timer_notification'\)\.is\(':checked'\) \? 'notification' : 'timer';/,
	'the add handler reads the Reminder checkbox');
like($alarms, qr/action: 'start', kind: 'timer', .*?silent: silent/,
	'the timer parameters default to kind timer');
like($alarms, qr/if \(kind == 'notification'\) \{ params\.kind = 'notification'; \}/,
	'the add handler sends kind notification when Reminder is ticked');
like($alarms, qr/panel\.find\('\.clock_timer_notification'\)\.prop\('checked', false\);/,
	'and clears the Reminder checkbox after a successful add');

# --- the picker label toggles with the Reminder checkbox --------------------
like($alarms, qr/function jawnosClockTimerReminderLabels\(panel, reminder\)/,
	'the reminder label helper is present');
like($alarms, qr/var phrase = reminder \? jawnosT\('Start this appointment when it fires'\) : jawnosT\('link_appointment'\);/,
	'the picker switches between Link appointment and Start this appointment when it fires');
like($alarms, qr/input\.attr\('placeholder', phrase\)\.attr\('aria-label', phrase\);/,
	'the toggle rewrites the picker placeholder and aria-label');
like($alarms, qr/\$\(document\)\.on\('change', '\.clock_timer_notification', function \(\) \{/,
	'the Reminder checkbox toggles the picker');

# --- the marker and control are styled --------------------------------------
like($style, qr/\.clock_timer_new \.clock_timer_notification_field/,
	'the Reminder field spans the timer form');
like($style, qr/\.clock_timer_notification_row input\[type=checkbox\]/,
	'the Reminder checkbox keeps its natural width');
like($style, qr/\.clock_timer_notification_text \{/,
	'the Reminder marker is styled');

# --- the help topic names and explains the option --------------------------
my ($clock_help) = $help =~ /(\$topic\{'clock'\} = \{.*?\n\t\};)/s;
ok(defined $clock_help && length $clock_help, 'the clock help topic is present');
like($clock_help, qr/'Reminder'/, 'the Clock controls list names Reminder');
like($clock_help, qr/linked appointment then starts when the notification fires/,
	'the Clock topic explains that a reminder starts the appointment when it fires');

done_testing();

# tests-for: templates/apps/clock/body.html.ep templates/apps/clock/style.html.ep public/js/manager/clock/01_alarms_timers.js perl/help/topics_apps.pl
# covers:    The Clock timer form carries a Mute checkbox beside Volume, with Chime and Say it beside it; a silent timer shows a Mute marker on the first paint and in the live list; Mute is the master switch that clears and disables Chime and Say it; the add handler sends silent, chime and speak and kind; and the help topic names the option.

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

# --- the form has a Mute control beside Volume ------------------------------
like($body, qr/<input type="checkbox" class="clock_timer_silent"/,
	'the timer form carries a Mute checkbox');
like($body, qr/data-clock-panel="timer"[\s\S]*?clock_timer_silent[\s\S]*?clock_add_timer/,
	'the Mute control sits in the timer form');
like($body, qr/clock_timer_silent_field[^>]*>\s*<span><%= &subs::ui\('Mute'\) %>/,
	'the Mute control is labelled with subs::ui(Mute)');

# --- Chime and Say it sit beside Mute, on by default -------------------------
like($body, qr/<input type="checkbox" class="clock_timer_chime".*?checked>/,
	'the timer form carries a Chime checkbox checked by default');
like($body, qr/<input type="checkbox" class="clock_timer_speak".*?checked>/,
	'the timer form carries a Say it checkbox checked by default');
like($body, qr/clock_timer_chime_field[^>]*>\s*<span><%= &subs::ui\('Chime'\) %>/,
	'the Chime control is labelled Chime');
like($body, qr/clock_timer_speak_field[^>]*>\s*<span><%= &subs::ui\('Say it'\) %>/,
	'the Say it control is labelled Say it');
like($body, qr/clock_timer_switches[\s\S]*?clock_timer_silent_field[\s\S]*?clock_timer_chime_field[\s\S]*?clock_timer_speak_field/,
	'the three switches share one row');

# --- a silent timer shows a marker on the first paint -----------------------
like($body, qr/<% if \(\$timer->\{'silent'\}\) \{ %>.*?clock_timer_silent_text.*?subs::ui\('Mute'\)/s,
	'the server draws the Mute marker on a silent timer');

# --- and the live list draws the same marker --------------------------------
like($alarms, qr/if \(timer\.silent\) \{ html \+= '<span class="clock_timer_silent_text">' \+ jawnosClockEsc\(jawnosT\('Mute'\)\) \+ '<\/span>'; \}/,
	'the live timer list draws the Mute marker');

# --- the add handler sends the new parameters -------------------------------
like($alarms, qr/var silent = panel\.find\('\.clock_timer_silent'\)\.is\(':checked'\) \? 1 : 0;/,
	'the add handler reads the Mute checkbox');
like($alarms, qr/var chime = panel\.find\('\.clock_timer_chime'\)\.is\(':checked'\) \? 1 : 0;/,
	'the add handler reads the Chime checkbox');
like($alarms, qr/var speak = panel\.find\('\.clock_timer_speak'\)\.is\(':checked'\) \? 1 : 0;/,
	'the add handler reads the Say it checkbox');
like($alarms, qr/action: 'start', kind: 'timer', .*?silent: silent, chime: chime, speak: speak/,
	'the add handler sends kind, silent, chime and speak with the timer');
like($alarms, qr/panel\.find\('\.clock_timer_chime, \.clock_timer_speak'\)[\s\S]*?\.prop\('checked', !muted\)[\s\S]*?\.prop\('disabled', muted\)/,
	'Mute clears and disables Chime and Say it');
like($alarms, qr/panel\.find\('\.clock_timer_silent'\)\.prop\('checked', false\);\n\tpanel\.find\('\.clock_timer_chime, \.clock_timer_speak'\)\.prop\('checked', true\)\.prop\('disabled', false\);/,
	'and the form resets Mute, Chime and Say it after a successful add');

# --- the marker and control are styled --------------------------------------
like($style, qr/\.clock_timer_silent_row input\[type=checkbox\]/,
	'the Mute checkbox keeps its natural width');
like($style, qr/\.clock_timer_silent_text \{/,
	'the Mute marker is styled');
like($style, qr/\.clock_timer_chime_row input\[type=checkbox\]/,
	'the Chime checkbox keeps its natural width');
like($style, qr/\.clock_timer_switches \{/,
	'the switch row is laid out');

# --- the help topic names the option ---------------------------------------
my ($clock_help) = $help =~ /(\$topic\{'clock'\} = \{.*?\n\t\};)/s;
ok(defined $clock_help && length $clock_help, 'the clock help topic is present');
like($clock_help, qr/'Mute'/, 'the Clock controls list names Mute');
like($clock_help, qr/[Ss]ilent/, 'the Clock topic explains a silent timer');

done_testing();

# tests-for: templates/apps/clock/body.html.ep templates/apps/clock/style.html.ep public/js/manager/clock/01_alarms_timers.js perl/help/topics_apps.pl
# covers:    A Clock Reminder can be shared with Me, Every machine, or named machines. The timer form carries a hidden machine picker that appears when Reminder is ticked and defaults to Me; the add handler sends machines only for a notification; the row shows its targets on the first paint and in the live list; and the help topic explains the difference from a local timer.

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

# --- the form has a machine picker, hidden until Reminder is ticked ---------
like($body, qr/class="clock_field clock_timer_machines_field" style="display:none;"/,
	'the timer form carries a hidden machine picker');
like($body, qr/clock_timer_machines_field[\s\S]*?class="clock_machine_list"[\s\S]*?clock_add_timer/,
	'the machine picker sits in the timer form and uses the alarm machine list');
like($body, qr/data-machine="all"[^>]*><%= &subs::ui\('Every machine'\) %>/,
	'the picker offers an Every machine button');
like($body, qr/<% my \$on = \$m->\{'me'\} \? 1 : 0; %>/,
	'Me (the entry with me) is the default machine');
like($body, qr/class="clock_machine<%= \$on \? ' on' : '' %>"/,
	'the default machine is drawn on');
like($body, qr/data-me="1"/,
	'the Me button is marked so the client can restore it');

# --- the row shows its targets on the first paint ---------------------------
like($body, qr/\(\$timer->\{'kind'\} \|\| ''\) eq 'notification'[\s\S]*?clock_timer_machines_text[\s\S]*?subs::ui\('Rings'\)/s,
	'the server draws the Rings line on a notification');
like($body, qr/\$machine_label\{\$_\} \|\| \$_/,
	'the server maps a stored machine value to its label');
like($body, qr/\$_ eq 'all' \? &subs::ui\('Every machine'\)/,
	'the server maps all to Every machine');

# --- and the live list draws the same line ----------------------------------
like($alarms, qr/if \(timer\.kind == 'notification'\) \{ html \+= '<span class="clock_timer_machines_text">' \+ jawnosClockEsc\(jawnosT\('Rings'\) \+ ': ' \+ jawnosClockTimerTargets\(timer\)\) \+ '<\/span>'; \}/,
	'the live timer list draws the Rings line');
like($alarms, qr/jawnosClockMachineLabels\[m\.value\] = m\.label;/,
	'the live list captures the machine labels from the state');
like($alarms, qr/if \(value == 'all'\) \{ names\.push\(jawnosT\('Every machine'\)\); \}/,
	'the live list maps all to Every machine');

# --- the picker appears with the Reminder checkbox --------------------------
like($alarms, qr/var reminder = \$\(this\)\.is\(':checked'\);/,
	'the Reminder toggle reads the checkbox');
like($alarms, qr/panel\.find\('\.clock_timer_machines_field'\)\.toggle\(reminder\);/, 
	'the Reminder toggle shows and hides the machine picker');

# --- Every machine is one choice, not a chip beside the others --------------
like($alarms, qr/var every = button\.attr\('data-machine'\) == 'all';/,
	'the chip handler recognises the Every machine button');
like($alarms, qr/if \(every\) \{\s*group\.find\('\.clock_machine'\)\.not\(button\)\.removeClass\('on'\)/s,
	'Every machine clears the named machines');
like($alarms, qr/group\.find\('\.clock_machine\[data-machine="all"\]'\)\.removeClass\('on'\)/,
	'a named machine clears Every machine');

# --- the add handler sends machines for a notification only -----------------
like($alarms, qr/if \(kind == 'notification'\) \{ params\.kind = 'notification'; \}\s*if \(kind == 'notification'\) \{\s*var machines = \[\];/,
	'the add handler reads the machines only when Reminder is ticked');
like($alarms, qr/panel\.find\('\.clock_timer_machines_field \.clock_machine\.on'\)/,
	'the add handler reads the chosen machine chips');
like($alarms, qr/params\.machines = machines\.join\(','\);/,
	'the add handler sends machines as a comma-separated list');

# --- a successful add resets to Me only and hides the picker ----------------
like($alarms, qr/machine_field\.find\('\.clock_machine'\)\.removeClass\('on'\)/,
	'a successful add clears every machine chip');
like($alarms, qr/machine_field\.find\('\.clock_machine\[data-me="1"\]'\)\.addClass\('on'\)/,
	'a successful add turns Me back on');
like($alarms, qr/machine_field\.hide\(\);/, 'a successful add hides the machine picker');

# --- the field and line are styled ------------------------------------------
like($style, qr/\.clock_timer_new \.clock_timer_machines_field/,
	'the machine field spans the timer form');
like($style, qr/\.clock_timer_machines_text \{/,
	'the Rings line is styled');

# --- the help topic names and explains the option --------------------------
my ($clock_help) = $help =~ /(\$topic\{'clock'\} = \{.*?\n\t\};)/s;
ok(defined $clock_help && length $clock_help, 'the clock help topic is present');
like($clock_help, qr/'Shared with'/, 'the Clock controls list names Shared with');
like($clock_help, qr/'Every machine'/, 'the Clock controls list names Every machine');
like($clock_help, qr/A Reminder can be shared with Me, Every machine, or the machines you name/,
	'the Clock topic explains that a Reminder can be shared');
like($clock_help, qr/a timer stays on this machine/,
	'the Clock topic explains that a timer stays on this machine');

done_testing();

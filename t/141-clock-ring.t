# tests-for: public/js/manager/clock.js public/js/manager/clock/01_alarms_timers.js public/js/manager/clock/02_stopwatch_world_ring.js public/js/manager/taskbar.js lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Domain/Clock3.pm lib/JawnOS/Domain/Pay2.pm lib/JawnOS/Controller/manager_clock.pm templates/apps/clock/body.html.ep templates/apps/clock/style.html.ep templates/apps/clock/nav.html.ep public/css/manager.css
# covers:    The ring card belongs to every open Manager window, and a ring on one machine reaches the others; a ring stays until it is answered; a snoozed alarm shows its next chime and a Dismiss in the Clock app; pressing the taskbar clock opens its menu with the time-machine field focused, so a time can be typed straight away; the field updates on Enter and on blur, Escape cancels...

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

# The alarm's sound is local to the machines that carry it, but the answer is
# not. Two things used to keep the card to one window: the "seen" claim lived
# in localStorage, which every window on a machine shares, and the backstop
# filtered the ringing alarm by the machines that carry it. A ring also never
# left the machine that sounded it, so a Manager window on another machine
# could not offer Dismiss or Snooze. This test pins those fixes, and the newer
# promise: the card and the phone's face stay until the alarm is answered.

my $root = repo_root();
my $clock = read_file("$root/public/js/manager/clock.js");
my $alarms = read_file("$root/public/js/manager/clock/01_alarms_timers.js");
my $ring = read_file("$root/public/js/manager/clock/02_stopwatch_world_ring.js");
my $clock2 = read_file("$root/lib/JawnOS/Domain/Clock2.pm");
my $tick = read_file("$root/lib/JawnOS/Domain/Clock3.pm");
my $route = read_file("$root/lib/JawnOS/Controller/manager_clock.pm");
my $pay2 = read_file("$root/lib/JawnOS/Domain/Pay2.pm");
my $body = read_file("$root/templates/apps/clock/body.html.ep");
my $style = read_file("$root/templates/apps/clock/style.html.ep");
my $nav = read_file("$root/templates/apps/clock/nav.html.ep");
my $taskbar = read_file("$root/public/js/manager/taskbar.js");
my $css = read_file("$root/public/css/manager.css");

# --- the claim is per window ---------------------------------------------------
unlike($ring, qr/localStorage\.(?:get|set)Item\(\s*'jawnos_clock_ring_/,
	'the ring claim no longer lives in localStorage (shared by every window)');
like($ring, qr/var jawnosClockRingSeen = \{\};/,
	'each window keeps its own seen map');
like($ring, qr/jawnosClockRingSeen\[uuid\]/,
	'the per-window map still suppresses a duplicate notice for one alarm');

# --- the clock's taskbar menu unfolds like a widget panel ----------------------
like($ring, qr/function jawnosClockNavOpen\(\)[\s\S]{0,400}jawnosWidgetPanelUnfold\(nav/,
	'the clock menu unfolds from its widget');
like($ring, qr/nav\.attr\('data-below', below \? 1 : 0\)/,
	'and from the bar edge it hangs on');

# --- pressing the clock opens the menu ready to type a time into -------------
# The menu used to be display-only: the press-to-type editor on the plate had
# no caller left, so reaching the time machine took the Clock window. The
# menu now carries the field at its head, focused on open, and Enter commits
# through the plate editor's own commit.
like($nav, qr/<input type="text" class="clock_nav_input".*?aria-label="<%=\s*&subs::lang\('time_machine'\)\s*%>"/,
	'the clock menu carries a time-machine field at its head');
like($ring, qr/function jawnosClockNavOpen\(\)[\s\S]{0,900}input\.val\(current\)\.focus\(\);/,
	'opening the menu focuses the field');
like($ring, qr/input\[0\]\.select\(\)/,
	'and selects what it carries, so typing replaces it');
like($ring, qr/function jawnosClockNavCommitInput\(input\) \{[\s\S]{0,700}jawnosClockTimeMachineCommit\(value\)/,
	'the field commits through the shared time-machine commit');
like($ring, qr/\$\(document\)\.on\('keydown keypress keyup', '\.clock_nav_input',[\s\S]{0,400}jawnosClockNavCommitInput\(\$\(this\)\)/,
	'Enter in the field commits');
like($ring, qr/\$\(document\)\.on\('focusout', '\.clock_nav_input', function \(\) \{\s*jawnosClockNavCommitInput\(\$\(this\)\);/,
	'and leaving the field (blur) commits the same way');
like($ring, qr/e\.keyCode == 27\) \{[\s\S]{0,200}clock_nav_cancelled/,
	'Escape flags the field cancelled before closing');
like($ring, qr/if \(input\.data\('clock_nav_cancelled'\)\) \{/,
	'so the blur Escape causes cannot commit behind its back');
like($ring, qr/if \(value === String\(current \|\| ''\)\.replace/,
	'an unchanged entry commits nothing, so Enter-then-blur fetches once');
like($taskbar, qr/\$\(document\)\.on\('keydown', '#time_machine', function \(e\) \{[\s\S]{0,200}trigger\('change'\)/,
	'Enter in the desk time-machine field commits through its change, as blur does');
like($taskbar, qr/function jawnosClockTimeMachineCommit\(value\) \{[\s\S]{0,600}localStorage\.setItem\('time_machine', value\)/,
	'the shared commit stores the time machine');
like($taskbar, qr/function jawnosClockTimeMachineCommit\(value\) \{[\s\S]{0,900}calculator\(\)/,
	'and redraws the view at the new centre');
like($css, qr/\.clock_nav_input \{\s*grid-column: 1 \/ -1;/,
	'the field spans the menu head');

# --- every machine draws the card, and stale rows do not close it --------------
unlike($clock, qr/jawnosClockTargetsMe/,
	'the ring backstop no longer asks whether this machine carries the alarm');
like($clock, qr/var ringing = \$\.grep\(alarms, function \(a\) \{ return a\.ringing; \}\);/,
	'the backstop follows the shared ringing flag on every machine');
like($clock, qr/stopAt && at && stopAt >= at/,
	'only a stop at or after this ring closes a card from a stale shared row');

# --- the five-minute guard stops a ring nobody answers -------------------------
is(subs::clock_alarm_ring_length({}), 300000, 'the house stops an unanswered ring after five minutes');
like($ring, qr/function jawnosClockRingGuardArm\(\)/,
	'the card carries its own five-minute guard');
like($ring, qr/300000 - \(Date\.now\(\) - at\)/,
	'and measures it from this ring, not from whenever the card was drawn');
like($tick, qr/my \$expired = \$guard > 0 && \$elapsed >= \$guard;/,
	'the firing loop expires a ringing alarm at its guard');
like($ring, qr/if \(state && state\.ok !== 0\) \{ jawnosClockAlarmStop\(\); \}/,
	'the card comes down only after the server confirms the answer');

# --- a snoozed alarm shows its next chime and its own Dismiss -------------------
like($clock, qr/var snoozed = snooze_until > jawnosClockNow\(\);/,
	'the row knows it is sleeping until its next chime');
like($clock, qr/clock_alarm_snoozed/,
	'the row carries the Snoozed badge');
like($clock, qr/clock_alarm_dismiss/,
	'the row carries a Dismiss button');
like($alarms, qr/action: 'dismiss', uuid: row\.attr\('data-uuid'\)/,
	'that Dismiss answers the same alarm route');
like($alarms, qr/snoozed \? jawnosT\('snoozed'\) \+ ' · ' : ''/,
	'the countdown names the snooze as well as the next time');
like($body, qr/<% if \(\$is_snoozed\) \{ %>.*clock_alarm_snoozed/s,
	'the server draws the badge on the first paint too');
like($body, qr/class="clock_alarm_dismiss"/,
	'the server draws the Dismiss on the first paint too');
like($style, qr/\.clock_alarm\.snoozed \.clock_alarm_dismiss/,
	'Dismiss is only shown while the alarm is asleep or ringing');

# --- a ring notice reaches the other machines ---------------------------------
like($clock2, qr/clock_relay\('ring_notice',/,
	'ringing tells the peers that the alarm is sounding');
like($route, qr/if \(\$action eq 'ring_notice'\)/,
	'the clock route accepts a ring notice');
like($route, qr/&subs::clock_alarm_cmd\(\$alarm, \$at, \$now\);/,
	'a ring notice draws the same card through the standard ring payload');
like($route, qr/my \$everywhere = \(\$action eq 'stop_all' \|\| \$action eq 'dismiss' \|\| \$action eq 'snooze'\);/,
	'dismiss and snooze reach every machine showing the card, not only the ringers');

# --- a zero Volume is a mute, and the slider can reach it ---------------------
like($body, qr/<input type="range" min="0"[^>]*class="clock_alarm_volume"/,
	'the alarm Volume slider can reach mute');
like($clock, qr/<input type="range" min="0"[^>]*class="clock_alarm_volume"/,
	'the opened alarm draws the same zero step');
like($clock, qr/alarm\.volume == null \? 70 : alarm\.volume/,
	'a 0% Volume is kept instead of replaced by the 70% default');

# --- the phone's broadcasts name the user they run as ---------------------------
# `am` started by an app UID defaults to user -2 (USER_ALL), which Android
# refuses without INTERACT_ACROSS_USERS: the ring, sync and dismiss broadcasts
# were dropped with a SecurityException and only the exact wake survived.
like($pay2, qr/am broadcast --user /,
	'the phone broadcast names a user instead of defaulting to all users');
like($pay2, qr/my \$user = int\(\$< \/ 100000\);/,
	'and takes it from the app uid (u0_aXXX -> 0), not a fixed number');

# --- the scripts still parse ---------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	for my $file ("$root/public/js/manager/clock.js",
	              "$root/public/js/manager/clock/01_alarms_timers.js",
	              "$root/public/js/manager/clock/02_stopwatch_world_ring.js",
	              "$root/public/js/manager/taskbar.js") {
		my $out = `$node --check "$file" 2>&1`;
		my $status = $?;
		diag($out) if $status != 0;
		is($status, 0, "node --check accepts $file");
	}
}
else {
	diag('node is not installed; the syntax check is skipped');
}

done_testing();

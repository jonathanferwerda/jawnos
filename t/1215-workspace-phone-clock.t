# tests-for: public/js/manager/phone.js public/js/manager/clock.js public/js/manager/clock/01_alarms_timers.js public/js/manager/clock/02_stopwatch_world_ring.js public/js/manager/calendarprinter.js
# covers:    Phone and Clock keep their view state in a slot keyed by the
#            `.wind` id and query the DOM through that window. The dial draft,
#            pane, list scroll and open IVR panels are per window; a live call
#            and the server records stay shared. Clock's face and unfolded alarm
#            are per window while the alarms, the one ring and the house's
#            time-machine moment stay shared. The calendar printer is a shared
#            canvas view, so it has no window state to key.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $phone  = read_file("$root/public/js/manager/phone.js");
my $clock  = read_file("$root/public/js/manager/clock.js");
my $alarms = read_file("$root/public/js/manager/clock/01_alarms_timers.js");
my $ring   = read_file("$root/public/js/manager/clock/02_stopwatch_world_ring.js");
my $calendar = read_file("$root/public/js/manager/calendarprinter.js");

# --- Phone -------------------------------------------------------------------
like($phone, qr/var jawnPhoneWindows = \{\};/, 'Phone keeps one view slot per window');
like($phone, qr/function jawnPhoneNewState\(\)/, 'with a slot shape of its own');
like($phone, qr/function jawnPhoneState\(win\)/, 'resolved by the window');
like($phone, qr/var id = w\.length \? String\(w\.attr\('id'\) \|\| ''\) : '';/, 'keyed by the .wind id');
like($phone, qr/function jawnPhoneFind\(selector, win\)/, 'every lookup goes through the window');
like($phone, qr/var app = w\.find\('\.phone_app'\)\.first\(\);/, 'inner ids are queried inside that window');
like($phone, qr/function jawnPhoneFindAll\(selector\)/, 'and shared server truth is drawn into every window');
like($phone, qr/return \{ id: '', pane: 'known', number: '', scroll: \{\}, flowOpen: \{\}, flowDefs: null \};/,
	'the pane, dial draft, scroll and open panels live in the slot');
like($phone, qr/st\.pane = pane;/, 'the chosen pane is the window\'s');
like($phone, qr/localStorage\.setItem\('phone_pane_' \+ w\.attr\('id'\), pane\)/, 'a second window gets its own pane key');
like($phone, qr/st\.scroll\[pane\] = this\.scrollTop;/, 'the list scroll is saved per window');
like($phone, qr/jawnPhoneFlowOpen = st\.flowOpen;/, 'the open IVR panels are bound to the window');
like($phone, qr/a live call and its status are the\n\/\/ device's/, 'the shared live-call truth is named in a comment');

# --- Clock -------------------------------------------------------------------
like($clock, qr/var jawnosClockWindows = \{\};/, 'Clock keeps one view slot per window');
like($clock, qr/function jawnosClockNewWindowState\(\)/, 'with a slot shape of its own');
like($clock, qr/return \{ id: '', tab: 'alarm', openAlarm: null, hydrated: false \};/,
	'the face and the unfolded alarm live in the slot');
like($clock, qr/function jawnosClockSlot\(win\)/, 'resolved by the window');
like($clock, qr/var id = w\.length \? \(w\.attr\('id'\) \|\| ''\) : '';/, 'keyed by the .wind id');
like($clock, qr/function jawnosClockSelect\(win, selector\)/, 'every lookup goes through the window');
like($clock, qr/function jawnosClockAlarmHtml\(alarm, state, open_uuid\)/, 'each window draws its own unfolded alarm');
like($alarms, qr/slot\.openAlarm = open \? null : row\.attr\('data-uuid'\);/, 'a caret press writes the window\'s open alarm');
like($clock, qr/jawnos_clock_tab_' \+ w\.attr\('id'\)/, 'a second window remembers its own face');
like($clock, qr/jawnosClockRenderStopwatch\(w\)/, 'the stopwatch render is aimed at one window');
like($clock, qr/the ring card follows one house-wide ring, and/, 'the shared ring is named in a comment');
like($clock, qr/the house's time-machine moment \(clothesline\.js\) is page-wide/, 'the shared time-machine moment is named');

# --- the clock part that renders shared state into every window -------------
like($alarms, qr/function jawnosClockRenderTimers\(state\)[\s\S]{0,700}?jawnosClockApp\(\)\.each/,
	'both timers and alarms are drawn into every open window');
like($ring, qr/jawnosClockApp\(jawnosClockWindowFor\(\)\)\.find\('\.clock_tab\[data-clock-tab="machine"\]'\)/,
	'the time-machine tab is opened in the window that was asked for');

# --- Calendar is a shared canvas printer, not a window app -------------------
like($calendar, qr/function calendarPrinter\(appts,sort\)/, 'the calendar is the canvas printer');
unlike($calendar, qr/jawnosCalendarWindows|function calendarWind|function calendarSelect/,
	'the printer keeps no per-window state of its own');

done_testing();

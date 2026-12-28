# tests-for: templates/apps/clock/machine.html.ep public/js/manager/keyboard/02_music_and_handlers.js public/js/manager/taskbar.js public/js/chunks/printer_common.js public/js/manager/leaderboardprinter.js public/js/manager/clothesline/01_timeline.js lib/JawnOS/Controller/manager_misc6.pm public/js/manager/manager/07_timeshift.js
# covers:    A fresh browser starts on the desk with the time machine on All,
#            15 minutes and a 3 s interval, and the header and taskbar clocks
#            tick every second unless the view is held on one moment.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

# A fresh browser - the live USB and a first install - had no layout, scope or
# interval yet, and initializer() seeded layout 'leaderboard', scope 'hour',
# update_frequency 'no', and project/account 'def'. 'def' matched no row and
# never matched 'all' either, so the first view came up empty until the dropdowns
# were touched. The seed is now the desk, All/All/All, 15 minutes and 3 seconds,
# and the template marks the same choices for the first paint before the script
# runs.
#
# The second half pins the one-second clock: the poll may be 3 s (or off), but the
# header and taskbar faces are anchored on the view's centre and advanced here
# every second. A time machine that names one fixed moment is stationary and its
# face stands still, which the server now marks in __specs.

my $root    = repo_root();
my $keyboard = read_file("$root/templates/apps/clock/machine.html.ep");
my $maker    = read_file("$root/public/js/manager/keyboard/02_music_and_handlers.js");
my $taskbar  = read_file("$root/public/js/manager/taskbar.js");
my $universal = read_file("$root/public/js/universal.js");
my $header   = read_file("$root/public/js/chunks/printer_common.js");
my $board    = read_file("$root/public/js/manager/leaderboardprinter.js");
my $timeline = read_file("$root/public/js/manager/clothesline/01_timeline.js");
my $viewer   = read_file("$root/lib/JawnOS/Controller/manager_misc6.pm");

# A tasks write from a tab left open since the backfill posted the clock it was
# served: the row landed in the bulk hour (lunch) or the incident hour (vape)
# with a timestamp and ost from today, and every pull re-read that whole hour.
# A live write cannot precede the task's own timestamp.
like($viewer, qr/\$server_time \+ 0 < \$task_ts \+ 0 - 60000/,
	'a stale tasks server_time is taken as now');
like($viewer, qr/setting_setter\(\{ app => \$app, setting => 'tasks', value => \$tasks_json, server_time => \$server_time, browser_tab_id =>/,
	'and the tasks row wears the clamped stamp');

# --- the fresh-browser defaults ---------------------------------------------
like($maker, qr/\blayout = 'desk';\s*\n\s*localStorage\.setItem\('layout', layout\);/,
	'the first view is the desk');
like($maker, qr/\bscope = 'fifteenminute';\s*\n\s*localStorage\.setItem\('scope', scope\);/,
	'the first scope is fifteen minutes');
like($maker, qr/\bupdate_frequency = '3000';\s*\n\s*localStorage\.setItem\('update_frequency', update_frequency\);/,
	'the first view refresh is 3 seconds');
like($maker, qr/\bfilter = 'all';\s*\n\s*localStorage\.setItem\('filter', filter\);/,
	'the first type is All, not the string "null"');
like($maker, qr/\bproject = 'all';\s*\n\s*localStorage\.setItem\('project',project\);/,
	'the first project is All, not the dead "def"');
like($maker, qr/\baccount = 'all';\s*\n\s*localStorage\.setItem\('account',account\);/,
	'the first account is All, not the dead "def"');
unlike($maker, qr/\b(?:project|account) = 'def';/,
	'the unmatched "def" filter is gone');

# --- and the template's own first paint carries the same choices ------------
like($keyboard, qr/<option value="desk" selected>/,
	'the layout select marks the desktop');
like($keyboard, qr/<option value="3000" selected>/,
	'the interval select marks 3 seconds');
like($keyboard, qr/<option value="<%=\s*\$span\s*%>"<%=\s*\$span eq 'fifteenminute' \? ' selected' : ''\s*%>>/,
	'the scope select marks fifteen minutes');
like($keyboard, qr/<select name="filter" id="filter">.*?\$m eq 'all' \? ' selected' : ''/s,
	'the type select marks All');
like($keyboard, qr/<select id="accounts"[^>]*>\s*\n\s*<option value="all" selected>All<\/option>/,
	'the account select keeps All selected');
like($keyboard, qr/<select id="projects"[^>]*>\s*\n\s*<option value="all" selected>All<\/option>/,
	'the project select keeps All selected');

# --- the header and taskbar clock tick every second -------------------------
like($taskbar, qr/var jawnosClockAnchor = null;/,
	'the taskbar clock keeps an anchor');
like($taskbar, qr/jawnosClockAnchor = \{ timestamp: timestamp, at: Date\.now\(\), moving: !stationary \};/,
	'the anchor records the view moment, the wall moment and whether it moves');
like($taskbar, qr/if \(!jawnosClockAnchor \|\| !jawnosClockAnchor\.moving\) \{ return; \}/,
	'a stationary anchor leaves the face alone');
like($taskbar, qr/var stamp = jawnosClockAnchor\.timestamp \+ \(Date\.now\(\) - jawnosClockAnchor\.at\);/,
	'a moving face advances from the anchored moment by the wall clock');
like($taskbar, qr/if \(header\.text\(\) != header_text\) \{ header\.text\(header_text\); \}/,
	'the header face is redrawn from the same stamp only when its text changed');
# A formatter built per tick is the expensive half of a one-second clock; the
# taskbar now keeps one per zone and rebuilds only when the setting changes.
like($taskbar, qr/function jawnosClockFormatFor\(zone\)/,
	'the clock reuses one Intl formatter per zone');
like($taskbar, qr/jawnosClockFormatCache\.zone === key/,
	'and rebuilds it only when the zone setting changes');
like($taskbar, qr/jawnos_tick_register\('taskbar_clock', jawnosClockFaceTick\)/,
	'the once-a-second job is registered with the shared tick');
like($taskbar, qr/typeof desk_visible != 'undefined' && desk_visible/,
	"the desk's own tick is left to own the face");
unlike($taskbar, qr/function jawnosClockInTaskbar\(\) \{[^}]*bar\.is\(':visible'\)/s,
	'the per-second taskbar clock check avoids jQuery :visible/getComputedStyle');
like($taskbar, qr/\(bar\.getAttribute\('position'\) \|\| ''\) === 'hidden'/,
	'a hidden taskbar position counts as absent');
like($taskbar, qr/classList\.contains\('host_native_coordinator'\)/,
	'the native coordinator marker counts as absent');
# The 1 Hz tick still walks the same jobs, but an unchanged face, astray flag or
# added bar clock is no longer rewritten (or its HTML rebuilt) every second.
like($taskbar, qr/function jawnosClockPaint\(clock, text\)/,
	'the clock face has a paint helper that touches only what changed');
like($taskbar, qr/if \(el\.textContent != text\) \{ el\.textContent = text; \}/,
	'the plain face writes its text only when the reading moved');
like($taskbar, qr/nodes\[0\]\.nodeType === 3 && nodes\[1\]\.nodeType === 1 && nodes\[1\]\.nodeName === 'BR' && nodes\[2\]\.nodeType === 3/,
	"the phone's two-line face updates its text nodes and keeps its <br>");
unlike($taskbar, qr/\$\('#taskbar_clock'\)\.html\(jawnosClockText/,
	'the taskbar clock no longer rebuilds its HTML every second');
unlike($taskbar, qr/clock\.html\(primary_clock\.html\(\)\)/,
	'an added taskbar clock is no longer re-copied from the primary every second');
like($taskbar, qr/jawnosClockPaint\(primary_clock, text\);/,
	'the primary face is painted from the formatted reading');
like($taskbar, qr/jawnosClockPaint\(clock, text\);/,
	'and each added taskbar clock is painted from the same reading');
like($taskbar, qr/if \(clock\.attr\('astray'\) != flag\) \{ clock\.attr\('astray', flag\); \}/,
	'copies write the astray flag only when it changed');
like($taskbar, qr/function jawnosClockAstrayApply\(\) \{\s*\n\tvar clock = \$\('#taskbar_clock'\);\s*\n\tif \(!clock\.length\) \{ return; \}\s*\n\tvar flag = jawnosClockAstray\(\) \? 'yes' : 'no';\s*\n\tif \(clock\.attr\('astray'\) != flag\) \{ clock\.attr\('astray', flag\); \}/,
	'the primary astray flag is written only on change');
like($taskbar, qr/if \(jawnosClockEditing\(\)\) \{ jawnosClockAstrayApply\(\); return; \}/,
	'editing still keeps the poll from clobbering the typed time');
like($universal, qr/if \(mode != saved_mode\) \{\s*\n\s*mode = saved_mode;\s*\n\s*header\.attr\('mode', saved_mode\);/,
	'the saved display mode is written only when the element wears another');
like($universal, qr/if \(header\.attr\('mode'\) != 'dynamic'\) \{ header\.attr\('mode', 'dynamic'\); \}/,
	'a dynamic clock leaves an unchanged mode attribute alone');
like($universal, qr/if \(header\.attr\('mode'\) != mode\) \{ header\.attr\('mode', mode\); \}/,
	'an hours/minutes clock leaves an unchanged mode attribute alone');
like($universal, qr/if \(header\[0\] && header\[0\]\.style && header\[0\]\.style\.backgroundColor\) \{ header\.css\(\{'background-color': ''\}\); \}/,
	'the background clear is skipped when no fixed colour is worn');

like($header, qr/var clock_stationary = \(appts\['__specs'\]\['time_machine_stationary'\] == 1\);/,
	'the printer reads the server\'s stationary flag');
like($header, qr/jawnosClockAnchorSet\(clock_stamp, clock_stationary\)/,
	'and anchors the face with it on every payload');
like($timeline, qr/response\.appts\['__specs'\]\['time_machine_stationary'\] = 1;/,
	'a timeline slide leaves a stationary face where it was put');

# --- the server says whether the view is stationary -------------------------
like($viewer, qr/my \$anchor = \(defined \$timestamp && \$timestamp =~ \/\\S\/\) \? \$timestamp : &subs::rightNow\(\);/,
	'the viewer keeps the anchor before the time machine resolves');
like($viewer, qr/my \$later = &time_machine_resolve\(\$time_machine, \$anchor \+ 3600000\);/,
	'it resolves the words an hour later to see whether they move');
like($viewer, qr/\$time_machine_stationary = 1 if abs\(\$later - \$time_machine_timestamp\) < 1000;/,
	'a moment that does not move is stationary');
like($viewer, qr/\$appts->\{'__specs'\}->\{'time_machine_stationary'\} = \$time_machine_stationary;/,
	'and the flag travels with the payload');

# --- the dock's strip, not the background, calls it back ---------------------
like($header, qr/typeof pseudonymHomeTapper == 'function'/,
	'a background tap asks whether it landed on the dock');
like($header, qr/pseudonymHomeTapper\(e\.clientX, e\.clientY\)/,
	'and only the strip the tucked dock keeps on screen brings it back');

# --- the legacy wallpaper controls are gone -------------------------------
unlike($keyboard, qr/id="background_images"/,
	'the clock pill no longer carries the legacy Background checkbox');
unlike($maker, qr/background_images/,
	'the clock bind no longer touches the legacy background toggle');
my $timeshift = read_file("$root/public/js/manager/manager/07_timeshift.js");
unlike($timeshift, qr/#background_images/,
	'the legacy toggle handlers are gone from the time machine');

# --- the scripts still parse ------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	for my $file (qw(
		public/js/manager/keyboard/02_music_and_handlers.js
		public/js/manager/taskbar.js
		public/js/chunks/printer_common.js
		public/js/manager/leaderboardprinter.js
		public/js/manager/clothesline/01_timeline.js
	)) {
		my $out = `$node --check "$root/$file" 2>&1`;
		my $status = $?;
		diag($out) if $status != 0;
		is($status, 0, "node --check accepts $file");
	}
}
else {
	diag('node is not installed; the syntax checks are skipped');
}

like($timeshift, qr/!\(typeof desk_visible != 'undefined' && desk_visible\) && typeof deskShow == 'function'/, 'the desk calculator poll skips deskShow when the desk is already up');
like($taskbar, qr/document\.getElementsByClassName\('jawnos_taskbar'\)\.length > 1/, 'the extra-taskbar clock sync runs only with added taskbars');

done_testing();

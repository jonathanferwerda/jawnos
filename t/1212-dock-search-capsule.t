# tests-for: public/js/manager/keyboard.js public/js/manager/keyboard/01_side_dock.js public/js/manager/shell_layout.js public/js/manager/taskbar.js public/js/manager/taskbar/01_inputs.js public/js/manager/soft_keyboard/04_eval_text.js public/js/manager/manager/04_search.js public/js/manager/manager/06_appointment_distance.js public/css/manager.css templates/pseudonyms.html.ep perl/help/topics_features.pl
# covers:    on a phone or tablet the search that lives in a row dock is a small
#            floating pill instead of an always-open input. The pill stays in
#            reach while the icons tuck, opens the full search row and its
#            keyboard on a tap, and collapses back when the field is left, the
#            person taps away, the keyboard is put away, a result is chosen or
#            a new appointment is started from it. A desk keeps the inline
#            row it had.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $dock_js   = read_file("$root/public/js/manager/keyboard.js");
my $side_js   = read_file("$root/public/js/manager/keyboard/01_side_dock.js");
my $shell_js  = read_file("$root/public/js/manager/shell_layout.js");
my $bar_js    = read_file("$root/public/js/manager/taskbar.js");
my $input_js  = read_file("$root/public/js/manager/taskbar/01_inputs.js");
my $kb_js     = read_file("$root/public/js/manager/soft_keyboard/04_eval_text.js");
my $search_js = read_file("$root/public/js/manager/manager/04_search.js");
my $timed_js  = read_file("$root/public/js/manager/manager/06_appointment_distance.js");
my $css       = read_file("$root/public/css/manager.css");
my $template  = read_file("$root/templates/pseudonyms.html.ep");
my $help      = read_file("$root/perl/help/topics_features.pl");

# --- the handheld rule ------------------------------------------------------
like($dock_js, qr/function pseudonymDockSearchCapsule\(\)/,
	'the finder asks one helper whether the search is a handheld pill');
like($dock_js, qr/if \(typeof softKbHandheld == 'function'\)/,
	'it speaks the keyboard\'s own handheld rule');
like($dock_js, qr/jawnosBars\.dock == 'floating' \|\| jawnosBars\.dock == 'hidden'/,
	'a floating or hidden dock is not a row');
like($dock_js, qr/jawnosSideDock\(\)\) \{ return false; \}/,
	'a side dock keeps its own search button and panel');
like($dock_js, qr/function pseudonymDockSearchCapsuleClear\(\)/,
	'the mode has one place that takes it back off');

# --- the dock lays out the icons only while the pill is collapsed -----------
like($dock_js, qr/var capsule_mode = search_in_dock && pseudonymDockSearchCapsule\(\);/,
	'the finder turns the pill mode on for a handheld row dock');
like($dock_js, qr/var reserve_search = search_in_dock && !capsule_mode;/,
	'and stops reserving the search band');
like($dock_js, qr/home\.toggleClass\('dock_search_capsule', capsule_mode\);/,
	'the home wears the mode');
like($dock_js, qr/var search_row = reserve_search \? Math\.round/,
	'the home is sized for the icons while the pill is collapsed');
like($dock_js, qr/function pseudonymDockCapsulePlace\(\)/,
	'the pill has one placer');
like($dock_js, qr/'bottom': dock_top \? 'auto' : \(dock_edge \+ gap\) \+ 'px'/,
	'it sits just off the dock edge');
like($dock_js, qr/\$\('#search_capsule'\)\.css\(\{/,
	'and its place is written onto the pill');
like($side_js, qr/\.pseudonym, #search_entanglement, #search_capsule/,
	'a tap on the pill counts as a tap on the dock');
like($shell_js, qr/pseudonymDockSearchCapsuleClear\(\)/,
	'a floating dock drops the pill mode the shell no longer places');

# --- opening and closing ----------------------------------------------------
like($bar_js, qr/function jawnosSearchCapsuleOpen\(open\)/,
	'the pill has its own open/close door');
like($bar_js, qr/home\.addClass\('search_capsule_open'\);/,
	'opening marks the row as shown');
like($bar_js, qr/input\.focus\(\{ preventScroll: true \}\)/,
	'and puts the caret in the field, which raises the keyboard');
like($bar_js, qr/home\.removeClass\('search_open'\)\.removeClass\('search_capsule_open'\);/,
	'the cancel button puts the row back');
like($bar_js, qr/\$\(document\)\.trigger\('jawnos:search-capsule-open'\)/,
	'the opened row announces the open instead of reaching into the companion');
like($bar_js, qr/\}, 320\);/, 'the announcement waits for the keyboard to settle');
unlike($bar_js, qr/thejawnCompanionObstacles|thejawnCompanionAvoid|thejawnBubblePlace/,
	'the shell no longer calls the companion directly');
like($input_js, qr/on\(.click., .#search_capsule./,
	'the pill has a press handler');
like($input_js, qr/\$\(document\)\.on\(.focusout., .#search./,
	'leaving the field closes the row');
like($input_js, qr/#jawn_soft_keyboard/,
	'taps on the keyboard are not taps away');

# --- putting the keyboard away collapses the row ----------------------------
# A keyboard put away by its own close key (or a platform keyboard dismissed
# with its down key) leaves the field focused, so neither the focusout nor
# the tap-away above fires and the opened row sat over the dock until a tap
# on the background.
my ($kb_press) = $kb_js =~ /function softKbPress\(b\) \{(.*?)\n\}/s;
ok(defined $kb_press && length $kb_press, 'the keyboard press handler is found');
like($kb_press, qr/var kb_field = jawnSoftField;[\s\S]*?softKbHide\(\);[\s\S]*?kb_field\.id == 'search'[\s\S]*?jawnosSearchCapsuleOpen\(0\)/,
	'the keyboard close key collapses the pill row it was typing in');
like($input_js, qr/window\.visualViewport\.addEventListener\('resize'/,
	'a platform keyboard shrinking the visual viewport is watched');
like($input_js, qr/jawnosSearchCapsuleKbDown = 1; jawnosSearchCapsuleKbWidth = vv\.width;/,
	'and the shrunk viewport at that width is remembered while the row is open');
like($input_js, qr/vv\.height < window\.innerHeight - 120/,
	'the shrink is measured against the layout height');
like($input_js, qr/if \(jawnosSearchCapsuleKbDown && Math\.abs\(vv\.width - jawnosSearchCapsuleKbWidth\) < 2\) \{[\s\S]*?jawnosSearchCapsuleOpen\(0\);/,
	'the viewport growing back at the same width collapses the row');
like($help, qr/putting the keyboard away, choosing a result or starting a new appointment collapses the row back to the pill/,
	'the dock topic records the keyboard put-away, the chosen result and the new appointment');

# --- choosing a result collapses the row and tucks the dock -----------------
# A tap on a result neither blurred the field nor moved the shared pointer
# (the recorder keeps only real mousemoves), so the opener's idle-interval
# hider read the finger as still on the dock and the pill row stayed open
# over the window it had just opened. Leaving the search is one door:
# jawnosSearchLeave collapses the row, moves the shared pointer off the
# dock and tucks it outright, and both ways out of the box call it.
my ($search_leave) = $search_js =~ /function jawnosSearchLeave\(\) \{(.*?)\n\}/s;
ok(defined $search_leave && length $search_leave, 'the leave-the-search door is found');
like($search_leave, qr/jawnosSearchCapsuleOpen\(0\)/,
	'leaving collapses the pill row');
like($search_leave, qr/jawnosSideSearchVisible\(\) && typeof jawnosSideSearchShow == 'function'\) \{ jawnosSideSearchShow\(0\);/,
	'and puts a side dock panel away with it');
like($search_leave, qr/mouse_position_set\(\$\(window\)\.width\(\) \/ 2, \$\(window\)\.height\(\) \/ 2\)/,
	'the shared pointer is moved off the dock, as a background tap moves it');
like($search_leave, qr/pseudonymHomeHider\(1\)/,
	'and the dock tucks outright instead of waiting out the idle interval');
unlike($search_leave, qr/pseudonymHomeHider\(pseudonymHIntervals\)/,
	'the touch path the idle ask could never satisfy is gone');
# Choosing a result or Enter-opening a window empties the box, so the next
# search starts without backspacing the previous query. The pending Enter
# claim is left for the keyup to consume, not reset by the leave door.
like($search_leave, qr/\$\('#search'\)\.val\(''\)/,
	'leaving the search empties the dock input');
like($search_leave, qr/\$\('#search_results'\)\.hide\(\)/,
	'and puts the results list away');
like($search_leave, qr/jawnosSearchSelected = -1/,
	'and resets the walked row');
unlike($search_leave, qr/jawnosSearchEnterConsumed = false/,
	'it does not clear the Enter claim the keyup still has to consume');
my ($search_open) = $search_js =~ /function jawnosSearchOpen\(app\) \{(.*?)\n\}/s;
ok(defined $search_open && length $search_open, 'the search opener is found');
like($search_open, qr/jawnosSearchLeave\(\);/,
	'choosing a result leaves through that door');
like($timed_js, qr/centreViewWriter\(response\.cv\);[\s\S]*?if \(i\.is\('#search'\) && typeof jawnosSearchLeave == 'function'\) \{ jawnosSearchLeave\(\); \}/,
	'Enter adding a new name from the dock search leaves through it too, once its view is written');

# --- the markup and the styling --------------------------------------------
like($template, qr/<button type="button" id="search_capsule"/,
	'the dock carries the pill');
like($template, qr/&subs::ui\('Search'\)/,
	'its word is translated for the hint and label');
unlike($template, qr/<span><%= &subs::ui\('Search'\) %>/,
	'the pill carries the magnifier alone, not a word');
like($css, qr/#pseudonym_home\.dock_search_capsule #search_capsule \{/,
	'the pill is a fixed floating control');
like($css, qr/#pseudonym_home\.dock_search_capsule #search_capsule \{[^}]*width: 44px;[^}]*border-radius: 50%/s,
	'it is an icon-only circle');
like($css, qr/#pseudonym_home\.dock_search_capsule:not\(\.search_capsule_open\) #search_entanglement \{ display: none !important; \}/,
	'the full row is hidden while the pill is collapsed');
like($css, qr/#pseudonym_home\.dock_search_capsule\.search_capsule_open #search_entanglement \{/,
	'and drawn full width when it is opened');
like($css, qr/#pseudonym_home\.dock_search_capsule\.search_capsule_open #search_cancel/,
	'the opened row offers its cancel');
like($help, qr/small magnifier pill floats above the dock/,
	'the dock topic records the pill');

like($dock_js, qr/pseudonymDockSearchCapsule... { return pseudonymDockSliver/, "the icons may tuck to the sliver because the pill stays on screen");
done_testing();

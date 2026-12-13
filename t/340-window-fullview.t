# tests-for: lib/JawnOS/Manager/Part22.pm public/css/manager.css public/js/manager/windows.js public/js/manager/windows/02_fit.js public/js/manager/manager/09_app_back.js templates/ide.html.ep public/icons/sets/ perl/help/topics_features.pl perl/help/topics_apps.pl t/340-window-fullview.t
# covers:    A window given the whole glass: a title-bar control beside the pin,
#            the title bar put away, a corner button that reveals itself as the
#            way back, the box saved on the way in, a fresh glyph in every set,
#            help that names all of it, and the phone: a phone desk may enter
#            (only a launcher-dealt whole-glass window may not), the corner
#            button stands visible on touch, and Back - a popstate in the desk
#            or jawnosAppBack in the single-app activity - leaves full screen.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

# Maximising stops at the taskbar and the dock, which is what most windows want.
# A double-press used to fill the rest of the screen, but the single-click
# maximise always won the race with the double, so the gesture never felt
# reliable. It is now a control beside the pin, on every window: the box is kept
# before the class goes on, the title bar is hidden, and the button that leaves
# waits in the top right corner until the pointer reaches it.

my $root = repo_root();
my $maker = read_file("$root/lib/JawnOS/Manager/Part22.pm");
my $css = read_file("$root/public/css/manager.css");
my $windows = read_file("$root/public/js/manager/windows.js");
my $fit = read_file("$root/public/js/manager/windows/02_fit.js");
my $app_back = read_file("$root/public/js/manager/manager/09_app_back.js");
my $ide_template = read_file("$root/templates/ide.html.ep");
my $build = read_file("$root/public/icons/sets/build.js");
my $help_features = read_file("$root/perl/help/topics_features.pl");
my $help_apps = read_file("$root/perl/help/topics_apps.pl");

# --- the control sits beside the pin, in the bar's revealed group -----------
like($maker, qr/my \$navbar_fullview_control = .*?_fullview_button window_action fullview_button/s,
	'every window wears a full-screen control');
like($maker, qr/navbar_agent_control \. \$navbar_place_control \. \$navbar_fullview_control/,
	'full screen sits next to the pin in the revealed group');
like($maker, qr/\$window_control->\('fullview',/, 'the control wears the set\'s full-screen icon');
like($maker, qr/window_fullview_exit fullview_exit_button/, 'the way back is a button of its own');
like($maker, qr/\$window_control->\('fullview_exit',/, 'and wears the set\'s leave-full-screen icon');

# --- the whole glass, and the title bar put away ----------------------------
like($css, qr/\.wind\.window_full_viewport\s*\{[^}]*position:\s*fixed !important/s,
	'the window is fixed to the screen');
like($css, qr/\.wind\.window_full_viewport\s*\{[^}]*inset:\s*0 !important/s,
	'it fills the viewport');
like($css, qr/\.wind\.window_full_viewport\s*\{[^}]*z-index:\s*40000 !important/s,
	'it covers the dock and taskbar');
like($css, qr/#browser:has\(> \.wind\.window_full_viewport/, 'the stacking context the window lives in is raised');
like($css, qr/\.wind\.window_full_viewport > \.top_navbar\s*\{\s*display:\s*none !important/,
	'its title bar is put away');
like($css, qr/\.wind\.window_full_viewport > \.window_contents\s*\{[^}]*height:\s*100% !important/s,
	'its contents take the whole height');
like($css, qr/\.wind\.window_full_viewport > \.window_contents\s*\{[^}]*padding-top:\s*0 !important/s,
	'the tuck under the missing title bar is taken back');
like($css, qr/\.window_fullview_exit\s*\{[^}]*opacity:\s*0/s,
	'the corner button waits invisible');
like($css, qr/\.wind\.window_full_viewport > \.window_fullview_exit\s*\{\s*display:\s*flex/,
	'it is only in the layout while the window fills the screen');
like($css, qr/\.window_fullview_exit:hover,\s*\n\.window_fullview_exit:focus\s*\{\s*opacity:\s*1/,
	'reaching the corner reveals it');

# --- the contents follow the window, IDE included ---------------------------
# The IDE root used to take a pixel height at open (.height(windHeight)), which
# outranked its own height:100% forever after: fullscreening or maximizing the
# IDE left a dead band under it, the window full and the inside short.
unlike($ide_template, qr/\.ide_root'\)\.height\(windHeight\)/,
	'the IDE root takes no frozen pixel height at open');
like($ide_template, qr/#ide \{[^}]*height: 100%;/s,
	'it is height:100% of the contents, like every other app root');
like($css, qr/\.wind\.window_full_viewport > \.window_contents\s*\{[^}]*height:\s*100% !important/s,
	'and the contents it is a share of takes the whole glass in full screen');

# --- the box is kept, and the class is the state ---------------------------
like($fit, qr/function jawnosWindowFullViewportBox\(win\)/, 'the box is read in one place');
like($fit, qr/win\.data\('window-full-viewport-box', jawnosWindowFullViewportBox\(win\)\)/,
	'entering saves the box the window leaves');
like($fit, qr/win\.addClass\('window_full_viewport'\)/, 'entering is the named class');
like($fit, qr/var box = win\.data\('window-full-viewport-box'\)/, 'leaving reads the saved box back');
like($fit, qr/win\.removeClass\('window_full_viewport'\)\.removeData\('window-full-viewport-box'\)/,
	'leaving clears the state and the saved box');
like($fit, qr/win\.css\(\{ 'position': 'fixed', 'left': box\.left, 'top': box\.top, 'width': box\.width, 'height': box\.height \}\)/,
	'and puts the window back where it was');
like($fit, qr/if \(win\.hasClass\('window_music_full'\)\) \{ return; \}/,
	'a viewport fit leaves the restored Music dress alone');
like($fit, qr/if \(win\.hasClass\('window_full_viewport'\)[\s\S]{0,300}win\.addClass\('soft_kb_shrunk_full'\)/,
	'a whole-glass window wears soft_kb_shrunk_full while the keys are up, instead of a fit it cannot take');
like($css, qr/\.wind\.window_full_viewport\.soft_kb_shrunk_full \{\s*height: calc\(100% - var\(--soft_kb_h, 0px\)\) !important;/,
	'and the stylesheet takes the keys\' band off its height, so its input stays above them');
like($css, qr/body\.full_app_mode \.wind\.full_app_window\.soft_kb_shrunk_full \{\s*height: calc\(100vh - var\(--soft_kb_h, 0px\)\) !important;/,
	'a launcher-dealt whole-glass window gives up the same band');
like($fit, qr/function windowFullViewportEnter\(win\) \{[\s\S]{0,1600}win\.addClass\('soft_kb_shrunk_full'\)/,
	'entering full screen with the keys up shrinks at once, not on the next reserve');
like($fit, qr/var foot = viewH - \(\(typeof windowBottomClearance == 'function'\) \? windowBottomClearance\(\) : 0\)/,
	'the fit stops above the taskbar and dock');
like($fit, qr/if \(\(!windowPhoneChecker\(\) \|\| \$\('body'\)\.hasClass\('soft_kb_open'\)\) && winTop \+ win\.height\(\) > foot\)/,
	'and a piled window is clamped too, not only a free one (a phone window too while the keys are up)');
like($fit, qr/\$\(document\)\.on\('click', '\.fullview_button'/, 'the title-bar control enters full screen');
like($fit, qr/\$\(document\)\.on\('click', '\.fullview_exit_button'/, 'the corner control leaves it');
like($fit, qr/if \(win\.hasClass\('full_app_window'\)\) \{ return; \}/,
	'a launcher-dealt whole-glass window cannot enter full screen again');
like($fit, qr/controller\|games/,
	'nor can a window on a standalone controller/games page');
like($fit, qr/location\.pathname\.replace/,
	'that refusal reads the page path, not the phone');
unlike($fit, qr/jawnosLauncherShell\(\)/,
	'a phone desk is not refused as a launcher shell (it read every phone as one)');
like($css, qr/body\.full_app_mode \.fullview_button,[\s\S]{0,200}body\.full_app_mode \.window_fullview_exit \{ display: none !important; \}/s,
	'a launcher-dealt whole-glass app hides the full-screen control');
unlike($css, qr/body\.jawnos_launcher_shell \.fullview_button/,
	'the shell class every phone wears no longer hides it');
like($css, qr/\@media \(hover: none\) \{\s*\n\t\.wind\.window_full_viewport > \.window_fullview_exit \{\s*\n\t\topacity: 1;/s,
	'on touch, with no hover to reveal it, the corner button stands visible');

# --- Back leaves full screen, and the stack stays balanced -------------------
like($fit, qr/history\.pushState\(\{ jawnosWindowFullViewport: true \}/,
	'entering pushes one history entry, so Back reaches the page');
like($fit, qr/var first = !\$\('\.wind\.window_full_viewport'\)\.length;/,
	'only the first whole-glass window pushes it');
like($fit, qr/\$\(window\)\.on\('popstate'/, 'a popstate - Back in a browser or the desk WebView - is answered');
like($fit, qr/function windowFullViewportBack\(\).*?jawnosWindowFullViewportOut\(false\)/s,
	'the native-Back hook pops the entry it spends');
like($fit, qr/jawnos_window_full_viewport_quiet_pops\+\+;\s*\n\t\ttry \{ history\.back\(\); \}/,
	'leaving by the corner button pops its own entry and counts the popstate it raises');
like($fit, qr/if \(jawnos_window_full_viewport_quiet_pops > 0\) \{\s*\n\t\tjawnos_window_full_viewport_quiet_pops--;\s*\n\t\treturn;/s,
	'and that counted popstate is ignored, not read as a Back');
like($app_back, qr/function jawnosAppBack\(app\) \{\s*\n\t\/\/ A window given the whole glass leaves it on Back/s,
	'the single-app activity\'s Back hook leaves full screen before any app history');
like($app_back, qr/if \(windowFullViewportBack\(\)\) \{ return true; \}/,
	'and spends the press there');

# --- the single-click maximize owns the double no longer -------------------
unlike($windows, qr/studioWindowFullSelector/, 'no window binds a full-screen double-press');
unlike($windows, qr/\$\(document\)\.on\('dblclick', [^;]*window_full_viewport/s,
	'the maximize control carries no full-screen gesture');

# --- a fresh glyph in every set --------------------------------------------
like($build, qr/window_full_viewport: '<path d="M6\.5 17\.5 17\.5 6\.5"/,
	'entering wears a double-headed diagonal arrow');
like($build, qr/window_full_viewport_exit: '<path d="M19\.5 4\.5 14 10"/,
	'leaving wears two diagonal arrows pointing at each other');
like($build, qr/'fullview': 'window_full_viewport'/, 'the icon is named for the button');
like($build, qr/'fullview_exit': 'window_full_viewport_exit'/, 'the way back has its own name');

opendir(my $sets_dh, "$root/public/icons/sets") or die "cannot read the icon sets: $!";
my @sets = sort grep { $_ ne '.' && $_ ne '..' && -d "$root/public/icons/sets/$_" } readdir($sets_dh);
closedir $sets_dh;
is(scalar(@sets), 32, 'the generator ships sixteen styles in a light and a dark cut');
for my $set (@sets) {
	ok(-s "$root/public/icons/sets/$set/fullview.svg", "$set has the full-screen icon");
	ok(-s "$root/public/icons/sets/$set/fullview_exit.svg", "$set has the leave-full-screen icon");
}

# --- and the help says so ---------------------------------------------------
like($help_features, qr/Full screen in the window menu - the two diagonal arrows/, 'Windows names the full-screen control');
like($help_features, qr/top right corner of the screen/, 'Windows names the corner button');
like($help_features, qr/phone.{0,2}s Back button leaves full screen/, 'Windows names the phone Back way out');
like($help_apps, qr/full-screen button - behind the app icon/, 'Studio points at the shared control');

done_testing();

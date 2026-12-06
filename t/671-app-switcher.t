# tests-for: public/js/manager/keyboard/03_editor_switcher.js public/js/manager/windows.js public/js/manager/windows/06_emerge.js public/css/manager.css templates/manager.html.ep perl/help.pl
# covers:    Super+Shift's app switcher is a Manager surface, not a light-blue
#            placeholder: a picture of each open window's contents, the window
#            frame's border and corner, an accent selection instead of hard-coded
#            yellow, a click or the Super release to choose, Escape to put it
#            away, and an empty state. The picture is a clone rendered at the
#            window's size and scaled down, dressed by the same scoped
#            stylesheet the press preview uses.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root  = repo_root();
my $keys  = read_file("$root/public/js/manager/keyboard/03_editor_switcher.js");
my $wins  = read_file("$root/public/js/manager/windows.js");
my $emerge = read_file("$root/public/js/manager/windows/06_emerge.js");
my $css   = read_file("$root/public/css/manager.css");
my $tpl   = read_file("$root/templates/manager.html.ep");
my $help  = read_file("$root/perl/help.pl");
my $doc   = read_file("$root/docs/KEYBOARD-SHORTCUTS.md");

# --- the placeholder is gone -------------------------------------------------
like($tpl, qr/<div id="app_switcher" style="display:none;"><\/div>/,
	'the app switcher is an empty themed surface');
unlike($tpl, qr/lightblue|I am the app switcher/,
	'no placeholder colour or copy is left in the page');

# --- the panel wears the window frame's rules --------------------------------
like($css, qr/#app_switcher\s*\{[^}]*border:\s*var\(--window_border, 3px\) solid var\(--window_border_colour, var\(--line\)\)/s,
	'the panel takes the Window Border colour and width');
like($css, qr/#app_switcher\s*\{[^}]*border-radius:\s*var\(--window_radius, var\(--jawnos-corner, 12px\)\)/s,
	'and the window corner radius');
like($css, qr/#app_switcher \.app\s*\{[^}]*border:\s*var\(--window_border, 3px\) solid transparent/s,
	'each cell carries the same border as a window');
like($css, qr/#app_switcher \.app\.selected\s*\{[^}]*border-color:\s*var\(--accent-line, var\(--accent\)\)/s,
	'the chosen cell is marked with the theme accent, not yellow');
like($css, qr/#app_switcher \.app_switcher_shot\s*\{[^}]*border-radius:\s*calc\(var\(--window_radius, var\(--jawnos-corner, 12px\)\) \* \.6\)/s,
	'the picture is clipped to a rounded window corner');
unlike($css, qr/#app_switcher[^}]*background-color:\s*yellow/s,
	'no hard-coded yellow selection is left under the switcher');

# --- the picture is the window's own contents --------------------------------
like($keys, qr/function appSwitcherShot\(win\) \{/,
	'the switcher builds a picture of a window');
like($keys, qr/win\.cloneNode\(true\)/,
	'from a clone of the window itself');
like($keys, qr/jawnosEmergePreviewSanitize\(node\)/,
	'with scripts and live media stripped, as the press preview does');
like($keys, qr/jawnosEmergePreviewMount\(node, host\)/,
	'and dressed by the same scoped stylesheet the preview uses');
like($keys, qr/function appSwitcherCopyCanvases\(win, node\) \{/,
	'a canvas keeps its painted pixels');
like($keys, qr/ctx\.drawImage\(src, 0, 0\)/,
	'which a clone alone would not copy');
like($keys, qr/stage\.style\.transform = 'scale\(' \+ scale \+ '\)'/,
	'the finished layout is scaled down as a whole, so a narrow thumbnail never reflows it');
like($keys, qr/Math\.min\(APP_SWITCHER_SHOT_W \/ w, APP_SWITCHER_SHOT_H \/ h, 1\)/,
	'the picture keeps the window\'s own aspect ratio');
like($keys, qr/jawnosWindowsPublicNow\(win, \{ allow_private_place: true \}\)/,
	'a private window is not shown as a picture');
like($keys, qr/node\.style\.display = 'block'/,
	'a minimised window still paints its picture');

# --- the switch itself is themed and keyboard/click driven -------------------
like($keys, qr/function appSwitcherBuild\(\) \{/,
	'the cells are built by the switcher, not the old start-menu table');
like($keys, qr/function appSwitcherPaint\(\) \{/,
	'one painter marks the chosen cell');
like($keys, qr/addClass\('selected'\)/,
	'with the selected class');
like($keys, qr/if \(!open\) \{[\s\S]{0,260}?appSwitcherSelected = 0;/,
	'the first press opens on the first cell instead of stepping past it');
like($keys, qr/function appSwitcherDismiss\(\) \{/,
	'Escape can put the switcher away');
like($keys, qr/keyCode == 27[\s\S]{0,1500}?appSwitcherDismiss\(\)/,
	'and Escape reaches it');
like($keys, qr/\$\(document\)\.on\('click', '#app_switcher \.app'/,
	'a click on a cell chooses it');
like($keys, qr/'No open windows'/,
	'an empty switcher says so');
like($keys, qr/chosen\.attr\('app'\)/,
	'the chosen cell names its window app directly');

# --- the legacy table and its global label pass are gone ---------------------
unlike($wins, qr/\.window_toggle'\)\.each\(function\(i,v\) \{\s*\n\s*var app = \$\(v\)\.attr\('app'\);\s*\n\s*var label/,
	'the old destination displayer no longer labels every toggle on the page');
like($wins, qr/function startMenuDisplayer\(\) \{\s*\n\treturn taskbarDisplayer\(\);\s*\n\}/,
	'it is a thin alias for the taskbar displayer now');

# --- the shared preview mount is the one both callers use --------------------
like($emerge, qr/if \(el\.closest && el\.closest\('#app_switcher'\)\) \{ return; \}/,
	'a press on a switcher cell is not read as a window open');
like($emerge, qr/function jawnosEmergePreviewMount\(node, host\) \{/,
	'the preview mount is a named, reusable function');
like($emerge, qr/var scope = jawnosEmergePreviewMount\(node, host\);/,
	'the ghost build comes through it');
like($emerge, qr/function jawnosEmergePreviewBuild\(origin, host\)/,
	'and the ghost build still exists');

# --- the shortcut sheet says what the switcher shows -------------------------
like($help, qr/'Super\+Shift', 'Open the app switcher, which shows a picture of each open window/,
	'the help registry names the pictures');
like($doc, qr/^\| `Super\+Shift` \| Open the app switcher, which shows a picture of each open window/m,
	'and the generated cheat sheet carries the same words');

done_testing();

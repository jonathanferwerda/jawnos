# tests-for: public/js/manager/windows/08_zoom.js public/js/manager/windows.js public/css/manager.css perl/help.pl perl/help/topics_apps.pl docs/KEYBOARD-SHORTCUTS.md
# covers:    Ctrl+Shift+plus/minus scales the text of the window in front and
#            leaves the rest of the desk alone; the choice is remembered per app
#            and Ctrl+Shift+0 resets it. The window keeps its frame: the
#            contents are zoomed and their width, height and navbar tuck are
#            divided by the same factor, including a full-viewport window.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

my $zoom = read_file("$root/public/js/manager/windows/08_zoom.js");
my $wins = read_file("$root/public/js/manager/windows.js");
my $css  = read_file("$root/public/css/manager.css");
my $help = read_file("$root/perl/help.pl");
my $topics = read_file("$root/perl/help/topics_apps.pl");
my $doc  = read_file("$root/docs/KEYBOARD-SHORTCUTS.md");

# --- the part is a real part --------------------------------------------------
like($wins, qr/^\s*08_zoom\.js\b/m, 'the windows index names the zoom part');
like($zoom, qr/function jawnosWindowZoomApply\(win\)/,
	'the part has one applier for a window');
like($zoom, qr/function jawnosWindowZoomSet\(app, pct\)/,
	'and one setter for a remembered value');
like($zoom, qr/function jawnosWindowZoomGet\(app\)/,
	'and one reader');
like($zoom, qr/'jawnos_window_zoom_' \+/, 'the key is namespaced per app');
like($wins, qr/jawnosWindowZoomApply\(\$\('#' \+ window_id\)\)/,
	'a window wears its remembered zoom on the first paint');

# --- Ctrl+Shift+ plus/minus/0, on the front window ---------------------------
like($zoom, qr/e\.ctrlKey \|\| e\.metaKey/, 'the shortcut takes Ctrl (or Command)');
like($zoom, qr/!e\.shiftKey/, 'with Shift required');
like($zoom, qr/key === '\+' \|\| key === '=' \|\| code === 'Equal' \|\| code === 'NumpadAdd'/,
	'plus, the plus key or the keypad add zooms in');
like($zoom, qr/key === '-' \|\| key === '_' \|\| code === 'Minus' \|\| code === 'NumpadSubtract'/,
	'minus, the underscore key or the keypad subtract zooms out');
like($zoom, qr/key === '0' \|\| key === '\)' \|\| code === 'Digit0' \|\| code === 'Numpad0'/,
	'and zero resets it');
like($zoom, qr/function jawnosWindowZoomTarget\(\)/, 'one helper picks the window in front');
like($zoom, qr/active\.closest\('\.wind'\)/, 'the focus window wins first');
like($zoom, qr/jawnosWindowOnScreen/, 'and a hidden window is never the target');
like($zoom, qr/e\.preventDefault\(\);/, 'the browser\'s own zoom does not also fire');
like($zoom, qr/e\.stopPropagation\(\);/, 'and the key does not reach the page');
like($zoom, qr/jawnosWindowZoomSet\(app, next\)/, 'the shortcut saves and applies the new value');

# --- the frame is kept: the contents are compensated -------------------------
like($css, qr/\.wind\[data-window-zoom\] > \.window_contents \{/,
	'the stylesheet zooms the contents of a zoomed window');
like($css, qr/zoom: var\(--window_zoom, 1\);/, 'by the window\'s own factor');
like($css, qr/width: calc\(100% \/ var\(--window_zoom, 1\)\) !important;/,
	'its width is divided by the factor');
like($css, qr/height: calc\(\(100% - var\(--navbar_h, 36px\) \+ 2px\) \/ var\(--window_zoom, 1\)\) !important;/,
	'its height too, navbar tuck included');
like($css, qr/padding-top: calc\(\(var\(--navbar_h, 36px\) - 2px\) \/ var\(--window_zoom, 1\)\) !important;/,
	'and the tuck under the title bar');
like($css, qr/\.wind\.window_full_viewport\[data-window-zoom\] > \.window_contents,/,
	'a full-viewport window gets a pair with no tuck');
like($css, qr/body\.full_app_mode \.wind\.full_app_window\[data-window-zoom\] > \.window_contents/,
	'and so does an app dealt by a launcher');
like($zoom, qr/w\.removeAttr\('data-window-zoom'\)/, '100% leaves the server\'s own sizing alone');
like($zoom, qr/app !== 'dialog'/, 'a dialog is not an app with a remembered size');

# --- the shortcut is in the sheet and the Display help -----------------------
like($help, qr/'Ctrl\+Shift\+\+ \/ Ctrl\+Shift\+-'/, 'the keyboard sheet names the zoom keys');
like($help, qr/'Ctrl\+Shift\+0'/, 'and the reset');
like($doc, qr/\| `Ctrl\+Shift\+\+ \/ Ctrl\+Shift\+-` \| Zoom the text in the front window in or out/,
	'the generated sheet carries the row');
like($doc, qr/\| `Ctrl\+Shift\+0` \| Reset the front window's text zoom/,
	'and the reset row');
like($topics, qr/Ctrl\+Shift\+plus or minus zooms the text in the window in front/,
	'the Display topic explains the per-window zoom');

done_testing();

# tests-for: public/js/manager/windows/08_zoom.js public/js/manager/windows.js public/css/manager.css perl/help.pl perl/help/topics_apps.pl docs/KEYBOARD-SHORTCUTS.md
# covers:    Ctrl+Shift+plus/minus zooms the contents of the window in front -
#            its words and controls scale inside the same frame, and the window
#            itself (frame, position and size) does not resize - and leaves the
#            rest of the desk alone; the choice is remembered per app and
#            Ctrl+Shift+0 resets it. A full-viewport window is left to the
#            page zoom.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

my $zoom = read_file("$root/public/js/manager/windows/08_zoom.js");
my $wins = read_file("$root/public/js/manager/windows.js");
my $help = read_file("$root/perl/help.pl");
my $topics = read_file("$root/perl/help/topics_apps.pl");
my $doc  = read_file("$root/docs/KEYBOARD-SHORTCUTS.md");
my $css  = read_file("$root/public/css/manager.css");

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

# --- the contents carry the zoom; the window itself does not resize ----------
like($zoom, qr/w\.attr\('data-window-zoom', pct\)/, 'the window records its zoom');
like($zoom, qr/setProperty\('--window_zoom', String\(pct \/ 100\)\)/,
	'the window carries the zoom factor for its contents');
like($zoom, qr/setProperty\('--window_zoom_inv', String\(100 \/ pct\)\)/,
	'and its reciprocal, to counter-size the zoomed contents');
unlike($zoom, qr/\.css\('zoom', pct \/ 100\)/,
	'the window element itself is never zoomed, so it cannot resize');
like($zoom, qr/w\.removeAttr\('data-window-zoom'\)\.css\('zoom', ''\)/,
	'100% leaves the window exactly as the server sized it');
like($css, qr/\.wind\[data-window-zoom\] > \.window_contents \{\s*zoom: var\(--window_zoom, 1\);/,
	'the contents carry the zoom, not the window');
like($css, qr/height: calc\(100% - \(var\(--navbar_h, 36px\) - 2px\) \* var\(--window_zoom_inv, 1\)\) !important;/,
	'only the pixel part of the contents height is countered by the reciprocal');
unlike($css, qr/width: calc\(100% \* var\(--window_zoom_inv/,
	'the width percentage is not countered - percentages resolve against the unzoomed window, so countering them shrank the painted container');
like($css, qr/padding-top: calc\(\(var\(--navbar_h, 36px\) - 2px\) \* var\(--window_zoom_inv, 1\)\) !important;/,
	'and the navbar tuck is countered with it, so no gap opens under the bar');
like($css, qr/\.wind\.window_full_viewport\[data-window-zoom\] > \.window_contents/,
	'a window given the whole glass keeps its whole-frame sizing over the zoom rule');
like($css, qr/\.wind\.window_music_full\[data-window-zoom\] > \.window_contents/,
	'and so does the music window given the whole glass');
like($zoom, qr/window_full_viewport/, 'a full-viewport window is skipped');
like($zoom, qr/window_music_full/, 'and so is a full-viewport music window');
like($zoom, qr/full_app_mode/, 'and an app dealt by a launcher');
like($zoom, qr/app === 'dialog'/, 'a dialog is not an app with a remembered size');
like($zoom, qr/'Contents ' \+ next \+ '%'/, 'the corner note names the contents scale');

# --- the shortcut is in the sheet and the Display help -----------------------
like($help, qr/'Ctrl\+Shift\+\+ \/ Ctrl\+Shift\+-'/, 'the keyboard sheet names the zoom keys');
like($help, qr/'Ctrl\+Shift\+0'/, 'and the reset');
like($doc, qr/\| `Ctrl\+Shift\+\+ \/ Ctrl\+Shift\+-` \| Zoom the contents of the front window in or out \(the window itself stays the same size\), remembered per app/,
	'the generated sheet carries the contents zoom row');
like($doc, qr/\| `Ctrl\+Shift\+0` \| Reset the front window's zoom to 100%/,
	'and the reset row');
like($topics, qr/Ctrl\+Shift\+plus or minus zooms the contents of the window in front instead/,
	'the Display topic explains the per-window zoom');
like($topics, qr/the window itself stays the size and place it was/,
	'and says the window does not resize');

done_testing();

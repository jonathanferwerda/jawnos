# tests-for: public/js/universal/05_theme_ink_icon_swap.js public/js/manager/desk.js
# covers:    A real theme change repaints the desk in place: the icon swap and the start-menu/taskbar chrome follow the new dressing, but no app window is re-opened, so Music keeps playing and Configure keeps its place. A room-only push (a running appointment's background/accent) does not re-request every SVG source or reap the kept prediction pictures; only an icon-set/cut or base-signature change does.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = "$FindBin::Bin/..";

# Starting or stopping an appointment whose theme differs from the current one
# pushes a new theme bundle over the websocket. The old path then called
# appWindowOpener on every .wind, which re-fetched each app's route: Music's
# musicInit tore down the player (playback stopped), and Configure re-rendered
# and lost its scroll/section state.
#
# The paint itself is CSS - the body colour, --jawnos-font, the corner, the
# texture, the dark-theme wash and the ink pass - and a window's title bar and
# drawer wear the app's own colour plus --appt-dark, not the theme's. So the
# only server-rendered chrome that needs asking again is the start menu (whose
# markup bakes icon paths and theme colours) and the taskbar. These pins keep
# the repaint live and keep any future change from re-introducing the re-render.

my $js = js_source('public/js/universal/05_theme_ink_icon_swap.js');

# --- no window contents are replaced ----------------------------------------

unlike($js, qr/\$\(\s*['"]\.wind['"]\s*\)\s*\.each\s*\(.*?appWindowOpener/s,
	'the theme refresh does not re-open every .wind');

my ($reload_body) = $js =~ /function\s+jawnosReloadIcons\s*\(\s*(?:icons_changed)?\s*\)\s*\{(.*?)\n\}/s;
ok(defined $reload_body && length $reload_body, 'the reload-icons body is found');
unlike($reload_body // '', qr/appWindowOpener|appointmentGrabber/,
	'the reload-icons body re-renders no window, so stateful apps keep their state');

# --- the chrome still follows the theme -------------------------------------

like($js, qr{url:\s*['"]/manager/icons['"]},
	'the icons already on screen are re-mapped through /manager/icons');
like($js, qr/\{[^}]*paths:\s*JSON\.stringify\(paths\),\s*refresh:\s*1\s*\}/,
	'every current icon path is asked for, with the cache refreshed');
like($js, qr/startMenuHtmlFlush\s*\(/,
	'the per-tab start-menu markup cache is flushed');
like($js, qr/startMenuToggle\(\s*\{\s*source:\s*['"]icon_refresh['"]\s*\}\s*\)/,
	'an open start menu is refreshed in place');
like($js, qr/startMenuListify\s*\(/,
	'the start-menu list is rebuilt');
like($js, qr/taskbarDisplayer\s*\(/,
	'the taskbar chips are refreshed');

# --- the theme bundle still filters an unchanged signature ------------------

like($js, qr/function\s+jawnosThemeBundleApply\s*\(/,
	'the websocket theme entry point exists');
like($js, qr/var\s+current\s*=\s*document\.body\.getAttribute\(\s*['"]data-theme-sig['"]\s*\)\s*\|\|\s*['"]{2}/,
	'the bundle reads the signature the body is wearing');
like($js, qr/if\s*\(\s*sig\s*&&\s*sig\s*===\s*current\s*\)\s*\{\s*return;\s*\}/,
	'an unchanged signature is a no-op before any repaint');
like($js, qr/document\.body\.setAttribute\(\s*['"]data-theme-sig['"]\s*,\s*sig\s*\)/,
	'a landed bundle records its signature');
like($js, qr/document\.body\.setAttribute\(\s*['"]data-theme-base-sig['"]\s*,\s*base_sig\)/,
	'and the stable base, so a running appointment does not reap the predictions');
like($js, qr/var\s+before_icon_set\s*=\s*document\.body\.getAttribute\(\s*['"]data-icon-set['"]\s*\)/,
	'the current icon set is captured before the push');
like($js, qr/var\s+icons_changed\s*=\s*false;/,
	'the push starts with the glyphs unchanged');
like($js, qr/if\s*\(\s*icons_changed\s*!==\s*false\s*\)\s*\{/,
	'a room-only push does not re-request every SVG source');
like($js, qr/var\s+base_changed\s*=\s*!base_sig\s*\|\|\s*base_sig\s*!==\s*current_base;/,
	'the stable base signature decides the prediction reset');
like($js, qr/if\s*\(\s*base_changed\s*\)\s*\{\s*jawnosThemeEmergeReset\(\);\s*\}/,
	'a room-only push keeps the kept prediction pictures');

# --- the bundle still drives the live paint and the chrome refresh ----------

like($js, qr/jawnosApplyInk\(\s*bundle\.accent\s*\|\|\s*['"]{2}\s*\)/,
	'the ink pass still repaints the live variables');
like($js, qr/setTimeout\(\s*function\s*\(\s*\)\s*\{\s*jawnosReloadIcons\(\s*icons_changed\s*\);\s*\}\s*,\s*60\s*\)/,
	'a real theme change still asks for the icon/chrome refresh');

# --- the layout canvas follows the theme as well ----------------------------
# The wallpaper and the drawn rows are painted from the theme's computed colours,
# not styled by CSS. Without a repaint the desk keeps the old room while the CSS
# chrome crosses over: starting an appointment changed the buttons and left the
# background (and the desk's drawn surface) exactly as it was.

my $desk = js_source('public/js/manager/desk.js');

like($js, qr/function\s+jawnosThemeLayoutRepaint\s*\(/,
	'a live theme change has one place that repaints the layout canvas');
my ($repaint_body) = $js =~ /function\s+jawnosThemeLayoutRepaint\s*\(\s*\)\s*\{(.*?)\n\}/s;
ok(defined $repaint_body && length $repaint_body, 'the layout repaint body is found');
like($repaint_body // '', qr/graphicalize\s*\(/,
	'the poll\'s own layout painter is reused when a payload is in hand');
like($repaint_body // '', qr/deskPrinter\s*\(\s*\)/,
	'the desk wallpaper can repaint before the first poll');
like($repaint_body // '', qr/clotheslineHanger\s*\(/,
	'the rail is re-hung after the wallpaper clears it');
unlike($repaint_body // '', qr/appWindowOpener|appointmentGrabber/,
	'the repaint re-opens no window');
like($js, qr/jawnosApplyInk\(\);\s*\n\s*jawnosThemeLayoutRepaint\(\);/,
	'a Misc paint (jawnosThemeApply) repaints the layout');
like($js, qr/window\.jawnos_theme_suppress_icon_reload\s*=\s*false;\s*\n(?:\s*\/\/[^\n]*\n)*\s*jawnosThemeLayoutRepaint\(\);/,
	'a theme bundle push repaints the layout');

# --- a hidden canvas does not keep a full-screen backing store --------------
# The desk shows no timeline, so the layout's full-screen canvas is released
# while hidden and sized again by the printer that next shows it. A hidden
# backdrop forgets its picture for the same reason: the watchdog must not wake
# to repaint what nobody sees.

like($desk, qr/function deskReleaseCanvas\(id\) \{/, 'a hidden canvas can drop its backing store');
like($desk, qr/if \(v === 'timeline'\) \{ deskReleaseCanvas\(v\); \}/,
	'the desk releases the timeline canvas it hides');
like($desk, qr/function deskHideBackdrop\(\) \{/, 'hiding the backdrop is one guarded step');
like($desk, qr/window\.backgroundLastPictureAppts = null;/, 'the hidden backdrop forgets its picture');
like($desk, qr/deskReleaseCanvas\('background'\)/, 'and releases its backing store');

# --- the wallpaper reads the theme's values, not the light defaults --------
like($desk, qr/getComputedStyle\(document\.body\)\.getPropertyValue/,
	'the wallpaper reads its surfaces from the body, where a theme writes them');
unlike($desk, qr/getComputedStyle\(document\.documentElement\)\.getPropertyValue/,
	'and not from :root, whose values are only the light defaults');

# --- canvas text takes the picture's own light/dark face --------------------
# A picture of the other tone can hide the theme's ink (a dark scheme's near
# white on a pale photo, a light theme's black on a night sky). The painter
# publishes the picture's tone; these helpers give canvas text its face.
like($js, qr/function\s+jawnosBackgroundTone\s*\(/, 'the wallpaper tone has a reader');
like($js, qr/function\s+jawnosDeskDark\s*\(/, 'the desk can be darker than its theme');
like($js, qr/function\s+jawnosPrinterInk\s*\(/, 'canvas text has a picture-aware ink');

my $node_bin = `command -v node 2>/dev/null`;
chomp $node_bin if defined $node_bin;
if ($node_bin && -x $node_bin) {
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs'), vm = require('vm');
const src = fs.readFileSync(process.argv[2], 'utf8');
let pictures = 'off';
const sandbox = {
	window: {},
	localStorage: { getItem(k) { return k === 'background_images' ? pictures : ''; }, setItem() {} },
	document: {
		body: { classList: { contains() { return false; } }, setAttribute() {} },
		getElementById() { return null; }, documentElement: {}
	},
	getComputedStyle() { return { getPropertyValue() { return '#111111'; }, backgroundColor: 'rgb(250,250,250)' }; },
	Math, parseFloat, parseInt, isNaN, Object, String, Number, Array, Date, console,
	$() { return { on() {}, each() { return this; }, css() { return this; }, length: 0 }; },
	jQuery() { return { on() {}, each() { return this; }, css() { return this; }, length: 0 }; },
	jawnosTextureDark() { return true; }
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const out = {};
sandbox.window.jawnosWallpaperTone = '';
out.theme_ink = sandbox.jawnosPrinterInk();
out.theme_dark = sandbox.jawnosDeskDark();
sandbox.window.jawnosWallpaperTone = 'dark';
out.dark_ink = sandbox.jawnosPrinterInk(); out.dark_dark = sandbox.jawnosDeskDark();
sandbox.window.jawnosWallpaperTone = 'light';
out.light_ink = sandbox.jawnosPrinterInk(); out.light_dark = sandbox.jawnosDeskDark();
console.log(JSON.stringify(out));
JS
	close $fh;
	my $out = `$node_bin $harness $root/public/js/universal/05_theme_ink_icon_swap.js 2>&1`;
	my $run = eval { require JSON::PP; JSON::PP::decode_json($out) };
	ok(ref $run eq 'HASH', 'the ink harness answered JSON') or diag($out);
	is($run && $run->{'theme_ink'}, '#111111', 'with no picture the themed ink is used');
	ok($run && $run->{'theme_dark'}, 'and the theme alone says whether the desk is dark');
	is($run && $run->{'dark_ink'}, '#f0f4f8', 'a dark picture gives canvas text light ink');
	ok($run && $run->{'dark_dark'}, 'and reports the desk dark');
	is($run && $run->{'light_ink'}, '#000000', 'a light picture gives canvas text black ink');
	ok($run && !$run->{'light_dark'}, 'and reports the desk light');
}
else {
	diag('node is not installed; the ink harness is skipped');
}

done_testing();

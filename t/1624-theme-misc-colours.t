# tests-for: lib/JawnOS/Domain/Contrast.pm lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Render.pm lib/JawnOS/Controller/manager_configure.pm perl/help/topics_features.pl templates/configure/misc_setting_list.html.ep templates/layouts/manager.html.ep public/js/universal/05_theme_ink_icon_swap.js public/js/manager/configure/03_platform_misc.js
# covers:    Misc no longer shows the 22 individual per-surface colour chips at
#            the bottom of each device block; a theme is edited with broad
#            colour strokes instead - background, panels, windows and accent -
#            and a preset can be copied into a new custom theme, darkened and
#            saved. The saved strokes paint the surfaces, panel/window chrome,
#            live push and page-load ink pass.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

# Load the lazy domain module first: its own subs would otherwise replace the
# stubs below.
&subs::contrast_ink('#000000');
subs::preload('wallpaper_current_for_theme');

# --- a custom theme's broad strokes drive its bundle and paint --------------
{
	no warnings 'redefine';
	local *subs::theme_registry = sub {
		return {
			darker => {
				name => 'Darker Deepjawn', scheme => 'Blue Dark',
				background => '#101014', panel => '#18181c', window => '#202026',
				text => '#f0ead8', text_size => '17', heading_size => '26', small_size => '12',
				texture => 'soft', corner => '10px',
			},
		};
	};
	my $custom = &subs::theme_bundle('darker');
	is($custom->{'background'}, '#101014', 'the custom background overrides the scheme manager colour');
	is($custom->{'panel'}, '#18181c', 'the custom panel is carried in the bundle');
	is($custom->{'window'}, '#202026', 'the custom window is carried in the bundle');
	is($custom->{'custom'}, 1, 'the bundle is marked as carrying custom colour strokes');
	is($custom->{'text'}, '#f0ead8', 'the custom text colour is carried in the bundle');
	is($custom->{'ink'}, '#f0ead8', 'and paints the ink');
	like($custom->{'ink_muted'}, qr/^#[0-9a-f]{6}$/, 'with a muted companion derived from it');
	is($custom->{'text_size'}, 17, 'the base text size is carried in the bundle');
	is($custom->{'heading_size'}, 26, 'and the heading size');
	is($custom->{'small_size'}, 12, 'and the small helper text size');
	ok(ref $custom->{'palette'} eq 'ARRAY' && scalar @{$custom->{'palette'}} == 6,
		'a custom theme gets a six-step palette from its strokes');
	is(lc($custom->{'palette'}[2]), '#101014', 'the palette centre is the custom background');
	is(lc($custom->{'palette'}[3]), '#202026', 'and its window step is the custom window');
	is(lc($custom->{'palette'}[5]), '#4897d0', 'the scheme accent still supplies the accent step');

	local *subs::active_theme_bundle = sub { return $custom };
	my $css = &subs::theme_panel_css('#101014');
	like($css, qr/--panel:#18181c;/, 'theme_panel_css paints the custom panel');
	like($css, qr/--window:#202026;/, 'and the custom window');
	like($css, qr/--line:#[0-9a-fA-F]{6};/, 'with a line derived from the custom panel');
	like($css, qr/--ink:#f0ead8;/, 'and the custom text colour paints --ink');

	local *subs::theme_state = sub { return (1, undef, '#101014', $custom, undef, 0) };
	local *subs::theme_is_dark = sub { return 1 };
	is(&subs::theme_surface_colour('homepage'), $custom->{'palette'}[0],
		'app surfaces cycle through the custom palette');
	is(&subs::theme_surface_colour('manager'), $custom->{'palette'}[2],
		'including the manager background');
}

# --- the loaded background becomes the saved theme's wallpaper --------------
{
	no warnings 'redefine';
	local *subs::wallpaper_pick = sub { return { value => 'shuffle', kind => 'landscape', file => 'astronomy-01-andromeda.jpg' } };
	is(&subs::wallpaper_current_for_theme(), 'landscape:astronomy-01-andromeda.jpg',
		'the currently loaded landscape/shuffled picture becomes a theme wallpaper value');
	local *subs::wallpaper_pick = sub { return { value => 'house:abc123', kind => 'house', house => { uuid => 'abc123' } } };
	is(&subs::wallpaper_current_for_theme(), 'house:abc123',
		'a loaded house picture keeps its catalog id');
	local *subs::wallpaper_pick = sub { return { value => 'theme', kind => 'plain' } };
	is(&subs::wallpaper_current_for_theme(), 'plain',
		'a desk with no picture saves plain');
}

# --- the panel offers broad strokes, not the per-surface chip list ----------
my $root = repo_root();
my $tpl = read_file("$root/templates/configure/misc_setting_list.html.ep");
my $js  = read_file("$root/public/js/manager/configure/03_platform_misc.js");
my $theme_js = read_file("$root/public/js/universal/05_theme_ink_icon_swap.js");
my $manager_tpl = read_file("$root/templates/layouts/manager.html.ep");
my $save_pm = read_file("$root/lib/JawnOS/Controller/manager_configure.pm");

unlike($tpl, qr/misc_colour_chip/, 'the per-device 22-chip Colours section is gone');
unlike($tpl, qr/setting="<%= \$k %>_background_colour"/, 'no individual surface colour picker remains in Misc');
unlike($tpl, qr/data-misc-colour/, 'the old stored-colour chip fallback is gone');
like($tpl, qr/id="theme_background"/, 'the theme editor offers a background stroke');
like($tpl, qr/id="theme_panel"/, 'a panels stroke');
like($tpl, qr/id="theme_window"/, 'a windows stroke');
like($tpl, qr/id="theme_accent"/, 'the accent');
like($tpl, qr/id="theme_text"/, 'a text colour');
like($tpl, qr/id="theme_text_size"/, 'a text size');
like($tpl, qr/id="theme_heading_size"/, 'a heading size');
like($tpl, qr/id="theme_small_size"/, 'and a small helper text size');
like($tpl, qr/<%= \$b->\{'builtin'\} \? &subs::ui\('Edit as new'\) : &subs::lang\('configure.edit_theme'\) %>/,
	'preset cards offer Edit as new so Deepjawn can be copied and changed');
like($tpl, qr/background: \$\('#theme_background'\)\.val\(\),/s,
	'the editor sends the background to theme_save');
like($tpl, qr/panel: \$\('#theme_panel'\)\.val\(\),/s,
	'the panel with it');
like($tpl, qr/window: \$\('#theme_window'\)\.val\(\),/s,
	'and the window');
like($tpl, qr/palette: r\.bundle\.palette \|\| \[\]/,
	'a saved theme card takes the returned custom palette');
like($tpl, qr/function jawnosThemeColourDefaults\(scheme\)/,
	'opening the editor starts from the selected scheme when no custom strokes exist');
like($save_pm, qr/foreach my \$field \( qw\(background panel window accent text\) \)/,
	'the save route validates the broad colour strokes including text');
like($save_pm, qr/background => \$colour\{'background'\}, panel => \$colour\{'panel'\},/,
	'and stores them in the theme row');
like($save_pm, qr/text => \$colour\{'text'\},/, 'with the custom text colour');
like($save_pm, qr/my \$text_size = &subs::theme_safe_text_size\(/, 'and validates the base text size');
like($save_pm, qr/my \$heading_size = &subs::theme_safe_heading_size\(/, 'and the heading size');
like($save_pm, qr/my \$small_size = &subs::theme_safe_small_size\(/, 'and the small text size');
like($manager_tpl, qr/my \$chrome_values = \$desk->\{'theme_chrome_json'\};/,
	'the manager page takes the custom theme chrome from the bootstrap');
like($manager_tpl, qr/var jawnos_theme_chrome = <%== \$chrome_values %>;/,
	'and seeds it for the load-time ink pass');
like($theme_js, qr/function jawnosThemeChromeApply\(chrome\)/,
	'the live repaint applies custom panel/window/line/ink values');
like($theme_js, qr/if \(bundle\.custom\) \{ jawnosThemeChromeApply\(bundle\);/,
	'and a pushed custom bundle carries them too');
unlike($js, qr/data-misc-colour/, 'the old chip stored-colour bookkeeping is gone');

# --- the editor previews unsaved strokes and reverts on cancel/leave --------
like($tpl, qr/function jawnosThemePreviewSnapshot\(\)/,
	'the editor snapshots the chosen theme before previewing');
like($tpl, qr/function jawnosThemePreviewApply\(\)/,
	'and repaints the desk from the unsaved strokes');
like($tpl, qr/function jawnosThemePreviewRestore\(\)/,
	'with a restore path for the snapshot');
like($tpl, qr/jawnosThemePreviewState = jawnosThemePreviewSnapshot\(\);/,
	'opening the editor arms the preview');
like($tpl, qr/'#theme_background, #theme_panel, #theme_window, #theme_text, #theme_accent, #theme_accent_auto, #theme_text_size, #theme_heading_size, #theme_small_size', function \(\) \{\s*jawnosThemePreviewQueue\(\);/s,
	'editing a colour stroke or type size queues a live preview');
like($tpl, qr/text: \$\('#theme_text'\)\.val\(\),\s*text_size: \$\('#theme_text_size'\)\.val\(\),\s*heading_size: \$\('#theme_heading_size'\)\.val\(\),\s*small_size: \$\('#theme_small_size'\)\.val\(\),/s,
	'the editor sends the text colour and all three sizes to theme_save');
like($tpl, qr/min-height:116px; box-sizing:border-box;/, 'theme cards reserve enough height for the name, meta and edit button');
like($theme_js, qr/function jawnosThemeTypeApply\(textSize, headingSize, smallSize\)/,
	'the live repaint has a helper for the theme font sizes');
like($theme_js, qr/jawnosThemeTypeApply\(bundle\.text_size, bundle\.heading_size, bundle\.small_size\);/, 'and a pushed bundle applies them');
like($manager_tpl, qr/--jawnos-font-size: <%= \$theme_bundle->\{'text_size'\} %>px;/, 'the manager page seeds the theme text size');
like($manager_tpl, qr/--jawnos-heading-size: <%= \$theme_bundle->\{'heading_size'\} %>px;/, 'the heading size');
like($manager_tpl, qr/--jawnos-small-size: <%= \$theme_bundle->\{'small_size'\} %>px;/, 'and the small helper text size');
my $universal_css = read_file("$root/public/css/universal.css");
my $configure_tpl = read_file("$root/templates/configure/configure.html.ep");
like($universal_css, qr/\.jawn_help_body p \{[^}]*font-size: var\(--jawnos-small-size, 12\.5px\)/s,
	'helper paragraphs under controls follow the small text size');
like($configure_tpl, qr/\.cfg \.cfg-note \{[^}]*font-size:var\(--jawnos-small-size, 12\.5px\)/s,
	'configure instruction notes follow the small text size too');
like($tpl, qr/\$\('#theme_cancel'\)[^\n]*\n\t\tjawnosThemePreviewRestore\(\);/s,
	'Cancel restores the chosen theme');
like($tpl, qr/off\('click\.themeui-leave', '\.configure_toggle'\)/,
	'leaving the Misc tab reverts the preview');
like($tpl, qr/off\('click\.themeui-close', '\.close_button'\)/,
	'closing Configure reverts the preview');
like($tpl, qr/jawnosThemePreviewState = null;/,
	'a successful save keeps the painted result instead of reverting it');
like($tpl, qr/use_current_wallpaper: use_current_wallpaper,/,
	'saving a theme without changing its wallpaper choice sends the loaded background as its wallpaper');
like($save_pm, qr/if \(\$c->param\('use_current_wallpaper'\)\)/,
	'the save route accepts the loaded-background flag');
like($save_pm, qr/my \$current = &subs::wallpaper_current_for_theme\(\);/,
	'and resolves the picture currently on the desk for the theme');
my $name_pm = read_file("$root/lib/JawnOS/Domain/Name.pm");
like($name_pm, qr/sub wallpaper_current_for_theme \{/,
	'the wallpaper helper lives beside wallpaper_pick');
like($name_pm, qr/return &theme_safe_wallpaper\('landscape:' \. \$pick->\{'file'\}\);/,
	'it turns the loaded picture into a theme-safe landscape value');
like($name_pm, qr/return 'plain' if \(\$pick->\{'kind'\} \/\/ ''\) eq 'plain';/,
	'and keeps a plain background plain');

done_testing();

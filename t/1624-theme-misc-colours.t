# tests-for: lib/JawnOS/Domain/Contrast.pm lib/JawnOS/Domain/Render.pm lib/JawnOS/Controller/manager_configure.pm templates/configure/misc_setting_list.html.ep templates/layouts/manager.html.ep public/js/universal/05_theme_ink_icon_swap.js public/js/manager/configure/03_platform_misc.js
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

# --- a custom theme's broad strokes drive its bundle and paint --------------
{
	no warnings 'redefine';
	local *subs::theme_registry = sub {
		return {
			darker => {
				name => 'Darker Deepjawn', scheme => 'Blue Dark',
				background => '#101014', panel => '#18181c', window => '#202026',
				texture => 'soft', corner => '10px',
			},
		};
	};
	my $custom = &subs::theme_bundle('darker');
	is($custom->{'background'}, '#101014', 'the custom background overrides the scheme manager colour');
	is($custom->{'panel'}, '#18181c', 'the custom panel is carried in the bundle');
	is($custom->{'window'}, '#202026', 'the custom window is carried in the bundle');
	is($custom->{'custom'}, 1, 'the bundle is marked as carrying custom colour strokes');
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

	local *subs::theme_state = sub { return (1, undef, '#101014', $custom, undef, 0) };
	local *subs::theme_is_dark = sub { return 1 };
	is(&subs::theme_surface_colour('homepage'), $custom->{'palette'}[0],
		'app surfaces cycle through the custom palette');
	is(&subs::theme_surface_colour('manager'), $custom->{'palette'}[2],
		'including the manager background');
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
like($tpl, qr/id="theme_accent"/, 'and the accent');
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
like($save_pm, qr/foreach my \$field \( qw\(background panel window accent\) \)/,
	'the save route validates all four broad colour strokes');
like($save_pm, qr/background => \$colour\{'background'\}, panel => \$colour\{'panel'\},/,
	'and stores them in the theme row');
like($manager_tpl, qr/var jawnos_theme_chrome = <%== encode_json\(\$chrome_values\) %>;/,
	'the manager page seeds a custom theme chrome for the load-time ink pass');
like($theme_js, qr/function jawnosThemeChromeApply\(chrome\)/,
	'the live repaint applies custom panel/window/line/ink values');
like($theme_js, qr/if \(bundle\.custom\) \{ jawnosThemeChromeApply\(bundle\);/,
	'and a pushed custom bundle carries them too');
unlike($js, qr/data-misc-colour/, 'the old chip stored-colour bookkeeping is gone');

done_testing();

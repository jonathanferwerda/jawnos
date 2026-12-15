# tests-for: templates/configure/misc_setting_list.html.ep public/js/manager/configure/03_platform_misc.js
# covers:    the Colours section at the end of Misc reflects the active theme's
#            palette, not the stale stored Misc swatches: the server renders
#            each swatch through theme_surface_colour while keeping the stored
#            colour for Follow system, a gallery pick moves the swatches and
#            scheme dropdown to the theme's palette without a reload, and a
#            saved Misc colour keeps that stored fallback current.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $tpl = read_file("$root/templates/configure/misc_setting_list.html.ep");
my $js  = read_file("$root/public/js/manager/configure/03_platform_misc.js");

like($tpl, qr/my \$shown_colour = &subs::theme_surface_colour\(\$k, \$dt\) \/\/ \$stored_colour;/,
	'a Misc colour swatch renders the active theme surface colour');
like($tpl, qr/my \$stored_colour = \$config->\{\$dt\}->\{\$k\}->\{'background_colour'\} \/\/ '';/,
	'and keeps the stored Misc colour beside it');
like($tpl, qr/data-misc-colour="<%= \$stored_colour %>"/,
	'the swatch carries the stored colour for restoring Follow system');
like($tpl, qr/window\.jawnosColourSchemeSync = syncSchemeDropdown;/,
	'the colour scheme dropdown can be resynced after a theme pick');
like($tpl, qr/function jawnosThemeColoursPanel\(slug\)/,
	'the theme gallery has a panel refresh for the Colours section');
like($tpl, qr/colour = palette\[\(index < 0 \? 0 : index\) % palette\.length\];/,
	'which paints each swatch from the theme scheme palette by misc key index');
like($tpl, qr/\$\.post\('\/manager\/configure\/misc_setting', \{\s*setting: 'appearance_theme', value: slug[^\n]*\n\t\t\}, function \(\) \{\s*jawnosThemeColoursPanel\(slug\);/s,
	'a gallery pick refreshes the Colours section');
like($tpl, qr/jawnosThemeColoursPanel\(r\.slug\);/,
	'saving and choosing a theme also refreshes the Colours section');
like($tpl, qr/jawnosThemeColoursPanel\(''\);/,
	'deleting the selected theme restores the stored Misc colours');
like($tpl, qr/\.attr\('data-misc-colour', colour\)/,
	'picking a colour scheme keeps the stored fallback in step');
like($js, qr/saved_field\.attr\('data-misc-colour', v\.value\)/,
	'a saved Misc colour updates the stored fallback');

done_testing();

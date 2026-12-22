# tests-for: lib/JawnOS/Domain/Desk.pm templates/layouts/manager.html.ep templates/configure/misc_setting_list.html.ep public/js/manager/windows.js public/js/manager/windows/02_fit.js public/js/manager/configure/03_platform_misc.js perl/help/topics_configure.pl perl/help/topics_features.pl
# covers:    Windows Cover Clotheslines is a per-device Misc setting in the Bars
#            section: off (the default) keeps windows under the clothesline,
#            on lets them cover the rail and clear only the top bar. The
#            setting is seeded into jawnos_bar_settings, applied by windowTopLimit,
#            kept while the soft keyboard climbs, and takes effect live when the
#            checkbox changes on this machine's signatorial or device row.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $desk  = read_file("$root/lib/JawnOS/Domain/Desk.pm");
my $layout = read_file("$root/templates/layouts/manager.html.ep");
my $misc   = read_file("$root/templates/configure/misc_setting_list.html.ep");
my $windows = read_file("$root/public/js/manager/windows.js");
my $fit    = read_file("$root/public/js/manager/windows/02_fit.js");
my $misc_js = read_file("$root/public/js/manager/configure/03_platform_misc.js");
my $help   = read_file("$root/perl/help/topics_configure.pl");
my $clothes_help = read_file("$root/perl/help/topics_features.pl");

like($desk, qr/windows_cover_clotheslines => &subs::misc_setting\('windows_cover_clotheslines'\) \|\| 'off'/,
	'Desk reads the per-device cover switch, defaulting to off');
like($layout, qr/windows_cover_clotheslines: '<%= \$bar->\{'windows_cover_clotheslines'\} %>'/,
	'the manager layout seeds the cover switch for this device');

like($misc, qr/setting="windows_cover_clotheslines"/,
	'Misc carries the Windows Cover Clotheslines checkbox');
like($misc, qr/class="misc_setting" device="<%= \$dt %>" setting="windows_cover_clotheslines"/,
	'and it is saved on each device tab\'s own row');
like($misc, qr/&subs::ui\('Windows Cover Clotheslines'\)/,
	'with the on-screen label');
like($misc, qr/my \$cover_clotheslines = \(&subs::misc_setting\('windows_cover_clotheslines', \$dt\) \|\| 'off'\) eq 'on'/,
	'and the tick follows the device cascade');

like($windows, qr/function jawnosWindowsCoverClotheslines\(\)/,
	'one helper reads the cover switch');
like($windows, qr/jawnos_bar_settings\['windows_cover_clotheslines'\] === 'on'/,
	'from the seeded bar settings');
like($windows, qr/function jawnosWindowsCoverClotheslinesApply\(value\)/,
	'and one live setter applies a change');
like($windows, qr/if \(!jawnosWindowsCoverClotheslines\(\) && typeof clothesLineHeight != 'undefined' && clothesLineHeight > 0\)/,
	'windowTopLimit keeps the rail band only when windows do not cover it');
like($windows, qr/jawnosWindowsCoverClotheslinesApply[\s\S]{0,400}windowTopLineApply[\s\S]{0,200}jawnosWindowFootApply/,
	'the live setter lays the piles and fitted windows out again');

like($fit, qr/typeof jawnosWindowsCoverClotheslines == 'function' && jawnosWindowsCoverClotheslines\(\)/,
	'the soft-keyboard climb does not subtract the rail twice when cover is on');

like($misc_js, qr/v\.setting == 'windows_cover_clotheslines'[\s\S]{0,400}signatorial[\s\S]{0,200}jawnosWindowsCoverClotheslinesApply/,
	'the Misc panel applies the switch live for this machine');

like($help, qr/Windows Cover Clotheslines/,
	'the Configure help names the checkbox');
like($help, qr/windows may cover the clothesline and clear only the top bar/,
	'and says what ticking it does');
like($clothes_help, qr/tick Windows Cover Clotheslines under Configure → Misc/,
	'the clothesline help points at the per-device switch');

done_testing();

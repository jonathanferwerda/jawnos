# tests-for: lib/JawnOS/Manager/Part22.pm public/css/manager.css public/js/manager/windows/01_storage.js public/js/manager/windows/02_fit.js public/js/manager/windows/03_stack.js public/js/manager/windows.js public/js/manager/taskbar_edit/01_window_events.js public/js/manager/manager/09_app_back.js public/icons/sets/build.js perl/help/topics_features.pl perl/help/topics_apps.pl
# covers:    The title-bar icon opens the window menu (Help, pin, full screen,
#            always on top and the window controls), always on top keeps a window
#            in a z band above the rest, and a phone's tap on the icon is not
#            lost to the title-bar drag.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $maker  = read_file("$root/lib/JawnOS/Manager/Part22.pm");
my $fit    = read_file("$root/public/js/manager/windows/02_fit.js");
my $stack  = read_file("$root/public/js/manager/windows/03_stack.js");
my $storage = read_file("$root/public/js/manager/windows/01_storage.js");
my $windows = read_file("$root/public/js/manager/windows.js");
my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
my $back   = read_file("$root/public/js/manager/manager/09_app_back.js");
my $css    = read_file("$root/public/css/manager.css");
my $build  = read_file("$root/public/icons/sets/build.js");
my $help_features = read_file("$root/perl/help/topics_features.pl");
my $help_apps = read_file("$root/perl/help/topics_apps.pl");
my $help = help_source();

# --- the icon opens the window menu ---------------------------------------
like($maker, qr/action => 'window-menu'/,
	'the app icon asks the delegated handler to open the window menu');
unlike($maker, qr/navbarReveal/,
	'the old inline reveal is gone');
like($fit, qr/function jawnosWindowMenuOpen\(el, ev\)/,
	'one entry point opens the menu');
like($fit, qr/ev\.stopPropagation\(\)/,
	'the press does not also reach the bar or the outside-click close');
like($fit, qr/jawnosWindowMenuAt\(win, rect\.left, rect\.bottom \+ 2\)/,
	'the menu lands under the icon');

# --- the quiet controls are the buttons the menu presses ------------------
like($maker, qr/class="navbar_quiet">' \. \$navbar_agent_control \. \$navbar_place_control \. \$navbar_fullview_control \. \$navbar_ontop_control/,
	'Help, the pin, full screen and always on top are the menu controls');
like($maker, qr/_fullview_button window_action fullview_button/,
	'full screen is still a control of its own');
like($maker, qr/_ontop_button window_action ontop_button/,
	'every window wears an always-on-top control');
like($maker, qr/\$window_control->\('ontop',/,
	'the control wears the set\'s always-on-top icon');
like($css, qr/\.top_navbar \.navbar_quiet \{ display: none; \}/,
	'the controls stay out of the bar');
like($events, qr/function jawnosWindowMenuBuild\(win\)/,
	'the menu is built from the exact window');
like($events, qr/win_help.*win_place.*win_fullview.*win_ontop/s,
	'and carries all four quiet rows');
like($events, qr/act == 'win_help' \|\| act == 'win_place' \|\| act == 'win_fullview' \|\| act == 'win_ontop'/,
	'each row presses its own control');
like($events, qr/ctx_win\.find\('\.page_agent_button, \.help_button'\)/,
	'Help presses the page agent or the help button');
like($events, qr/ctx_win\.find\('\.ontop_button'\)/, 'always on top presses its control');
like($fit, qr/jawnosWindowAlwaysOnTopToggle\(\$\(this\)\.closest\('\.wind'\)\)/, 'which toggles the window');
like($events, qr/\.on\('contextmenu', '\.wind > \.top_navbar'/,
	'a right-click on the title bar opens the same menu');
like($events, qr/jawnosContextMenuOn\('\.wind > \.top_navbar'\)/,
	'and a long press on a phone does too');
# A hold that starts on one of the bar's controls belongs to that control: a
# phone's Maximize press also raised the window menu over itself.
like($events, qr/if \(\$\(e\.target\)\.closest\('\.navbar_buttons, \.navbar_quiet'\)\.length\) \{ return; \}/,
	'a hold on a window control does not open the window menu');
like($events, qr/\.on\('touchstart', '\.wind > \.top_navbar \.navbar_buttons, \.wind > \.top_navbar \.navbar_quiet'/,
	'and its long-press timer is cleared before it can fire');

# --- a tap on the icon is not a drag --------------------------------------
like($fit, qr/cancel: 'input,textarea,button,select,option,\.window_icon_holder,\.window_icon,/,
	'the icon is outside the drag handle');
like($back, qr/closest\('\.navbar_buttons, \.navbar_quiet, \.window_icon_holder'\)/,
	'a phone tap on the icon does not also walk the pile');

# --- always on top is a z band above the ordinary raise counter -----------
like($stack, qr/function jawnosWindowAlwaysOnTopApply\(\)/,
	'there is one function for the band');
like($stack, qr/var jawnos_always_on_top_base = jawnosWindowStackTune\('--window_always_on_top_base', 200000\);/,
	'the band starts above the ordinary z counter, from a CSS value');
like($stack, qr/if \(\$\(v\)\.attr\('always_on_top'\) == 'yes'\) \{ return; \}/,
	'ordinary raises do not count the on-top band');
like($windows, qr/if \(\$\(this\)\.attr\('always_on_top'\) == 'yes'\) \{ return; \}/,
	'and a pile relayout does not either');
like($stack, qr/function jawnosWindowAlwaysOnTopSet\(win, on\)/,
	'there is one way to set the state');
like($stack, qr/function jawnosWindowAlwaysOnTopToggle\(win\)/,
	'the control toggles the window');
like($stack, qr/win\.toggleClass\('window_always_on_top', !!on\)/,
	'the class is the state');
like($stack, qr/win\.attr\('always_on_top', on \? 'yes' : 'no'\)/,
	'and the attribute is kept for a re-render');
like($stack, qr/if \(ta !== tb\) \{ return ta - tb; \}/,
	'the last raised on-top window is in front of the others');
like($stack, qr/jawnosWindowAlwaysOnTopApply\(\);\n\t\/\/ the taskbar's window tiles/,
	'every ordinary raise re-lays the band');
like($storage, qr/ontop: \$\(v\)\.attr\('always_on_top'\) == 'yes' \? 1 : 0/,
	'the on-top state is saved with the window');
like($storage, qr/jawnosWindowAlwaysOnTopSet\(window, true\)/,
	'and a restore puts the window back in the band');
like($fit, qr/\$\(document\)\.on\('click', '\.ontop_button'/,
	'the hidden control answers a press');
like($css, qr/\.taskbar_context \.window_menu_icon/,
	'a menu row shows the control\'s glyph');

# --- the icon is in every set ---------------------------------------------
like($build, qr/window_always_on_top: /, 'the generator knows the glyph');
like($build, qr/'ontop': 'window_always_on_top'/, 'and names it for the button');
opendir(my $sets_dh, "$root/public/icons/sets") or die "cannot read the icon sets: $!";
my @sets = sort grep { $_ ne '.' && $_ ne '..' && -d "$root/public/icons/sets/$_" } readdir($sets_dh);
closedir $sets_dh;
is(scalar(@sets), 32, 'the generator ships sixteen styles in a light and a dark cut');
for my $set (@sets) {
	ok(-s "$root/public/icons/sets/$set/ontop.svg", "$set has the always-on-top icon");
}

# --- and the help says so -------------------------------------------------
like($help_features, qr/icon for the window menu/, 'the Windows topic names the icon\'s menu');
like($help_features, qr/Always on top/, 'and names always on top');
like($help_apps, qr/full-screen button - behind the app icon/, 'Studio still points at the shared control');

# --- the contents tuck under the bar even when the dressing script cannot run -
# The padding-top that tucks .window_contents under the title bar was set only
# by the inline script window_maker appends. A render relayed from another
# machine carries that machine's CSP nonce, so this page refuses the script
# and the app's own top bar hid behind the title bar (Folders switched to a
# peer showed its files with no toolbar and a navbar-sized gap at the foot).
# The server render now carries the padding itself, and windowMaker dresses
# parsed markup the way the emerge preview does.
like($maker, qr/class="window_contents" style="display:flex;background-color:var\(--window, var\(--panel\)\);height:calc\(100% - var\(--navbar_h, 36px\) \+ 2px\);padding-top:calc\(var\(--navbar_h, 36px\) - 2px\);"/,
	'the server render carries the navbar padding itself, not only its script');
like($windows, qr/jawnosEmergePreviewWindowFit\(dressed_win\)/,
	'windowMaker dresses a parsed window the same way, so a relayed render still tucks');

done_testing();

# tests-for: public/js/manager/help/05_labels.js public/js/manager/help.js templates/apps/help.html.ep perl/help.pl perl/help/topics_devices.pl
# covers:    The Help labels overlay: Alt+Shift+L (or the Help window's Labels
#            button) names every control on the front window and the desktop
#            around it, saying what each one does and how to name it. Only a
#            label chip takes a press, and pressing it opens that control's Help
#            topic; the page works underneath everywhere else. The labels follow
#            the window in front, and the Help window and the keyboard sheet
#            offer them. Static only.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $labels = read_file("$root/public/js/manager/help/05_labels.js");
my $index  = read_file("$root/public/js/manager/help.js");
my $tmpl   = read_file("$root/templates/apps/help.html.ep");
my $hpl    = read_file("$root/perl/help.pl");
my $topics = read_file("$root/perl/help/topics_devices.pl");

# ------------------------------------------------------------ the overlay itself
like($labels, qr/function jawnosHelpLabelsToggle\(\)/, 'the toggle exists');
like($labels, qr/function jawnosHelpLabelsOn\(\)/, 'turning it on exists');
like($labels, qr/function jawnosHelpLabelsOff\(\)/, 'turning it off exists');
like($labels, qr/function jawnosHelpLabelsRefresh\(\)/, 'the redraw exists');
like($labels, qr/HELP_LABELS_SELECTOR/, 'the set of controls to name is one constant');
like($labels, qr/'button'/, 'buttons are named');
like($labels, qr/'input'/, 'fields are named');
like($labels, qr/'textarea'/, 'text areas are named');
like($labels, qr/'select'/, 'selects are named');
like($labels, qr/'\[hint\]'/, 'anything carrying a hint is named, icons included');
like($labels, qr/'\[role="button"\]'/, 'role buttons are named');
like($labels, qr/'\[data-jw-action\]'/, 'delegated-action controls are named');

# What it says: the house's own hint first, then the field's label, placeholder,
# name or id. How to name it: id, name or class.
like($labels, qr/\$e\.attr\('hint'\)/, 'the hint is read');
like($labels, qr/\$e\.attr\('aria-label'\)/, 'the aria label is read');
like($labels, qr/\$e\.attr\('placeholder'\)/, 'the placeholder is read');
like($labels, qr/el\.labels/, 'a field reads its own <label>');
like($labels, qr/\$e\.attr\('name'\)/, 'the name is read');
like($labels, qr/\$e\.attr\('id'\)/, 'the id is read');
like($labels, qr/return '#' \+ id;/, 'the selector prefers an id');
like($labels, qr/tag \+ '\[name="' \+ name \+ '"\]'/, 'then a name');
like($labels, qr/tag \+ '\.' \+ classes\[0\]/, 'then a class');
like($labels, qr/\$e\.find\('img\[alt\], \[aria-label\], \[title\], \[hint\]'\)/, 'an icon child names its control');

# One control, one label: an icon inside a button is not a second control.
like($labels, qr/function helpLabelsKeep\(candidates\)/, 'nested controls are collapsed');
like($labels, qr/HELP_LABELS_ACTIONABLE/, 'an actionable ancestor owns its icon');
like($labels, qr/\$\(el\)\.is\('label'\)/, 'a wrapping label yields to its control');

# Scope: the front window and the surrounding desktop, never a window behind.
like($labels, qr/function helpLabelsFrontWindow\(\)/, 'the front window is found');
like($labels, qr/var z = parseInt\(\$w\.css\('z-index'\), 10\);/, 'by its z-index');
like($labels, qr/function helpLabelsInScope\(el, front\)/, 'scope is one test');
like($labels, qr/\$\(el\)\.closest\('\.wind'\)/, 'a control knows its window');
like($labels, qr/owner\[0\] !== front/, 'a window behind the front one is left out');
like($labels, qr/return true;\s*\}\s*$/m, 'desktop chrome with no window is in scope');

# The layer must not block the page. Only a label chip takes a press (to open
# its Help topic); everything else goes through. Its own nodes are excluded from
# the scan.
like($labels, qr/pointer-events:none/, 'the layer takes no press');
like($labels, qr/pointer-events:auto/, 'a label chip takes a press');
like($labels, qr/closest\('#jawnos_help_labels'\)/, 'the overlay ignores itself');
like($labels, qr/aria-hidden="true"|setAttribute\('aria-hidden', 'true'\)/, 'the overlay is hidden from assistive tech');
like($labels, qr/layer\.innerHTML = ''/, 'the old labels are cleared');
like($labels, qr/clearInterval\(jawnos_help_labels_timer\)/, 'turning it off stops the timer');
like($labels, qr/setInterval\(jawnosHelpLabelsRefresh, 700\)/, 'while on, it keeps following the page');
like($labels, qr/jawnos_help_labels_sig/, 'a still page is not redrawn');

# The shortcut: Alt+Shift+L, physical key included, and it wins the press.
my ($key) = $labels =~ /(\$\(document\)\.on\('keydown', function \(e\) \{.*?\n\}\);)/s;
ok($key, 'the keydown binding is found');
like($key, qr/e\.altKey && e\.shiftKey/, 'it needs Alt and Shift');
like($key, qr/!e\.ctrlKey && !e\.metaKey/, 'and no Ctrl or Meta');
like($key, qr/e\.code !== 'KeyL'/, 'the physical L is checked for other layouts');
like($key, qr/e\.preventDefault\(\)/, 'the press is consumed');
like($key, qr/jawnosHelpLabelsToggle\(\)/, 'and toggles the labels');

# A chip names its own topic, which opens Help for the right page.
like($labels, qr/function helpLabelsTopic\(el\)/, 'a label resolves its Help topic');
like($labels, qr/String\(win\.attr\('app'\) \|\| 'windows'\)/, 'a window control uses its app');
like($labels, qr/return 'start_menu';/, 'a start-menu control opens the start menu topic');
like($labels, qr/return 'taskbar';/, 'a taskbar control opens the taskbar topic');
like($labels, qr/return 'dock';/, 'a dock control opens the dock topic');
like($labels, qr/return 'assistant';/, 'an associate control opens the associate topic');
like($labels, qr/return 'windows';/, 'the desktop falls back to Windows');
like($labels, qr/closest\('\[help\]'\)/, 'a control can name its own help topic');
like($labels, qr/data-help-label-topic/, 'the chip carries its topic');
like($labels, qr/data-help-label-app/, 'and its app for the Help window context');
like($labels, qr/click a label for Help/, 'the status pill says a chip opens Help');

my ($click) = $labels =~ /(\$\(document\)\.on\('click', '#jawnos_help_labels \.jawnos_help_label'.*?\n\}\);)/s;
ok($click, 'the label click binding is found');
like($click, qr/e\.preventDefault\(\)/, 'the chip owns the press');
like($click, qr/e\.stopPropagation\(\)/, 'the click does not reach the page');
like($click, qr/jawnosHelpLabelsOff\(\)/, 'the overlay gets out of the way');
like($click, qr/helpOpener\(topic\)/, 'and opens the control\'s Help topic');
like($click, qr/helpSourceFrom\(owner\)/, 'the Help window says which app it is looking at');

# ------------------------------------------------------------ the Help window
like($tmpl, qr/id="help_labels_toggle"/, 'the Help window carries a Labels button');
like($tmpl, qr/aria-pressed="false"/, 'it says whether the labels are on');
like($tmpl, qr/&subs::ui\('Labels'\)/, 'its label is translatable');
like($tmpl, qr/Alt\+Shift\+L/, 'its hint names the shortcut');
like($labels, qr/\$\('#help_labels_toggle'\)\.attr\('aria-pressed'/, 'the button tracks the state');

# The split index names the new part, so the bundle loads it.
like($index, qr/05_labels\.js/, 'help.js names the labels part');

# The shortcut sheet is built from the registry, so the row lives there.
like($hpl, qr/'Alt\+Shift\+L'[^\n]*Show or hide labels on the front window/, 'the shortcut registry carries the row');
like($hpl, qr/Show or hide labels on the front window, naming each control and what it does/,
	'the row says what the keys do');

# The topic that explains the Help window names the button and the file.
like($topics, qr/'public\/js\/manager\/help\/05_labels\.js'/, 'the Help topic claims the new source');
like($topics, qr/'Labels'/, 'the Help topic lists the Labels control');
like($topics, qr/Alt\+Shift\+L/, 'the Help topic names the shortcut');
like($topics, qr/pressing it opens that control.*Help topic/, 'the Help topic says a chip opens Help');

done_testing();

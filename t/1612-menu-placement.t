# tests-for: public/js/manager/taskbar_edit/01_window_events.js public/js/manager/taskbar_panel.js public/js/manager/keyboard.js public/js/universal/07_hints_long_press_multiselect.js
# covers:    A context menu opened near the foot of the screen grows upward with
#            its bottom edge at the press, and a press inside a menu or a
#            panel never dismisses it - even when a row rebuilt the panel and
#            detached the node the click started on. The first moment after
#            opening is ignored so a touch press cannot open and close it.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
my $panel = read_file("$root/public/js/manager/taskbar_panel.js");
my $keyboard = read_file("$root/public/js/manager/keyboard.js");
my $universal = read_file("$root/public/js/universal/07_hints_long_press_multiselect.js");

sub has {
	my ($src, $text) = @_;
	return index($src // '', $text) >= 0;
}

# --- the taskbar/window/dock context menu flips above the press --------------
ok(has($events, 'var vh = $(window).height();'), 'the menu measures the viewport height');
ok(has($events, 'var top = (y + h > vh - 4) ? (y - h) : y;'), 'near the foot it grows upward');
ok(has($events, 'top = Math.max(4, Math.min(top, vh - h - 4));'), 'and is still kept on screen');
ok(has($events, 'jawnosTaskbarContextOpenedAt = Date.now();'), 'the opening moment is recorded');

# --- the dock menu has the same rule ----------------------------------------
ok(has($keyboard, 'var top = (y + h > vh - 4) ? (y - h) : y;'), 'the dock menu grows upward too');
ok(has($keyboard, "'max-height': (vh - top - 4) + 'px'"), 'its scroll room follows the placed top');
ok(has($keyboard, 'jawnosTaskbarContextOpenedAt = Date.now();'), 'the dock menu records its opening moment too');

# --- a press inside the menu is not an outside press ------------------------
ok(has($events, 'function jawnosTaskbarContextHasPoint(e)'), 'the close handler can test the press point');
ok(has($events, 'getBoundingClientRect()'), 'it reads the menu rectangle');
ok(has($events, 'if (jawnosTaskbarContextHasPoint(e)) { return; }'), 'a press inside keeps the menu');
ok(has($events, 'Date.now() - jawnosTaskbarContextOpenedAt < 350'), 'the opening press cannot dismiss it');

# --- a press inside a panel is not an outside press -------------------------
ok(has($panel, 'var jawnosTaskbarPanelOpenedAt = 0;'), 'the panel records when it opened');
ok(has($panel, 'jawnosTaskbarPanelOpenedAt = Date.now();'), 'and stamps it on open');
ok(has($panel, 'function jawnosTaskbarPanelHasPoint(e)'), 'the panel can test the press point');
ok(has($panel, 'if (jawnosTaskbarPanelHasPoint(e)) { return; }'), 'a press inside keeps the panel');
ok(has($panel, 'Date.now() - jawnosTaskbarPanelOpenedAt < 350'), 'the opening press cannot dismiss it');

# --- the delayed touch click is swallowed even without a point --------------
ok(has($universal, 'function jawnosFreshMenuOpen()'), 'the press killer knows a fresh menu');
ok(has($universal, 'jawnosTaskbarContextOpenedAt'), 'it reads the context menu opening stamp');
ok(has($universal, 'jawnosTaskbarPanelOpenedAt'), 'and the panel opening stamp');
ok(has($universal, 'if (!near && !jawnosFreshMenuOpen()) { return; }'), 'a press with no point is still swallowed');
ok(has($universal, "if (jawnos_click_killer) { jawnosUnsuppressClick(); }"), 'a fresh touch clears the one-shot');

done_testing();

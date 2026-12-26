# tests-for: desktop/jawnos_desktop/widget.py desktop/wayland/sway.conf docs/desktop-wayland.md
# covers:    the floating Jawn on Wayland: a wlr-layer-shell overlay with no
#            focus steal and margin placement instead of X11's notification
#            hint/keep-above/stick/window.move(); local pointer events for gaze
#            and drag (no global pointer on Wayland); the circle overlay on the
#            same layer; and the Sway rule that keeps the widget from taking
#            focus while leaving the Guide panel focusable.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");
my $sway = read_file("$root/desktop/wayland/sway.conf");
my $doc = read_file("$root/docs/desktop-wayland.md");

{
	my $out = qx{cd "$root" && "$python" -m py_compile desktop/jawnos_desktop/widget.py 2>&1};
	is($? >> 8, 0, 'the widget module compiles');
	is($out, '', 'with no syntax warnings');
}

like($widget, qr/gi\.require_version\("GtkLayerShell", "0\.1"\)/,
	'gtk-layer-shell is imported when it is installed');
like($widget, qr/def _init_layer_shell\(self, window, namespace, keyboard=False, edges=None\):/,
	'one helper attaches a GTK window to wlr-layer-shell');
like($widget, qr/GtkLayerShell\.set_layer\(window, GtkLayerShell\.Layer\.OVERLAY\)/,
	'the face rides the overlay layer above native windows');
like($widget, qr/GtkLayerShell\.set_exclusive_zone\(window, -1\)/,
	'and reserves no desk space');
like($widget, qr/GtkLayerShell\.KeyboardMode\.ON_DEMAND if keyboard/,
	'keyboard mode is opt-in, not a focus steal');like($widget, qr/def _window_origin\(self\):/, 'the widget tracks its own origin on Wayland');
like($widget, qr/def _move_window\(self, left, top\):/,
	'and moves by layer margins instead of window.move()');
like($widget, qr/GtkLayerShell\.set_margin\(\n\s+self\.window, GtkLayerShell\.Edge\.LEFT, left\)/,
	'the left/top margins are the window origin');
like($widget, qr/self\._init_layer_shell\(window, "jawnos-voice"\)/,
	'the face window takes the jawnos-voice layer surface');
like($widget, qr/self\._move_window\(left, top\)/, 'restore/place move through the helper');
like($widget, qr/self\._move_window\(target_left, target_top\)/,
	'a face size change keeps the face under the pointer');
like($widget, qr/self\._move_window\(int\(left - ax\), int\(top - ay\)\)/,
	'a drag and a drop use the same move helper');
like($widget, qr/self\._window_origin\(\)\n\s+alloc = self\.portrait\.get_allocation\(\)\n\s+except Exception:\n\s+return None\n\s+return wx \+ alloc\.x/,
	'the face screen position comes from the tracked origin');

# Wayland drag: no global pointer, follow the local pointer inside the surface.
like($widget, qr/self\.drag_press_local = \(event\.x, event\.y\) if self\.layer_shell else None/,
	'the press records the local pointer offset on Wayland');
like($widget, qr/start_x = event\.x if self\.layer_shell else event\.x_root/,
	'the drag starts from local coordinates on Wayland');
like($widget, qr/l0x, l0y = self\.drag_press_local or \(event\.x, event\.y\)/,
	'motion follows the local pointer delta');
like($widget, qr/raw_left = wx \+ ax \+ \(event\.x - l0x\)/,
	'the window origin follows the face under the pointer');
like($widget, qr/if self\.layer_shell:\n\s+left, top = self\.drag_left, self\.drag_top/,
	'a Wayland drop uses the last clamped drag spot');

# Pointer gaze: local motion events instead of X11 RECORD/poll.
like($widget, qr/def _on_local_pointer_motion\(self, _widget, event\):/,
	'the face looks at local pointer motion on Wayland');
like($widget, qr/window\.connect\("motion-notify-event", self\._on_local_pointer_motion\)/,
	'the window connects that handler');
like($widget, qr/def _on_local_pointer_leave\(self, \*_args\):/,
	'and rests its gaze when the pointer leaves the surface');
like($widget, qr/if self\.layer_shell:\n\s+# Wayland hides the global pointer from clients/,
	'Wayland does not start the X11 pointer listener or poll');
like($widget, qr/looking at local pointer events, not a timer/,
	'and logs which gaze source is running');

# The full-screen circle gesture overlay uses the same layer on Wayland.
like($widget, qr/GtkLayerShell\.set_namespace\(win, "jawnos-voice-circle"\)/,
	'the circle overlay is its own overlay layer surface');
like($widget, qr/for edge in \(GtkLayerShell\.Edge\.LEFT, GtkLayerShell\.Edge\.RIGHT,\n\s+GtkLayerShell\.Edge\.TOP, GtkLayerShell\.Edge\.BOTTOM\):/,
	'anchored to the whole output');
like($widget, qr/if self\.layer_shell and GtkLayerShell is not None:\n\s+GtkLayerShell\.init_for_window\(win\)/,
	'instead of X11 move/resize');

# The companion menu is its own layer-shell surface: a Gtk.Menu popup from a
# layer-shell window is an xdg_popup with no xdg_surface parent.
like($widget, qr/GtkLayerShell\.set_namespace\(win, "jawnos-voice-menu"\)/,
	'the right-click menu is its own layer-shell surface');
like($widget, qr/GtkLayerShell\.set_keyboard_mode\(\s*win, GtkLayerShell\.KeyboardMode\.EXCLUSIVE\)/,
	'taking the layer keyboard while it is open');
like($widget, qr/def _menu_close\(self\):/, 'and handing it back when it closes');
like($widget, qr/def _menu_key\(self, _widget, event\):/, 'Escape closes the menu');
like($widget, qr/set_propagate_natural_height\(True\)/,
	'a long menu scrolls inside its surface');
like($widget, qr/self\._menu_close\(\)\n\s+self\._menu_act\(row_id\)/,
	'choosing a row closes the menu first');
like($widget, qr/GtkLayerShell\.set_namespace\(\s*win, "jawnos-voice-menu-backdrop"\)/,
	'a fullscreen backdrop layer surface closes the menu on an outside press');
like($widget, qr/def _menu_backdrop_press/, 'a press on the backdrop closes the menu');
like($widget, qr/self\.menu_backdrop\.hide\(\)/, 'and _menu_close hides the backdrop');
unlike($widget, qr/Gtk\.Menu\(\)/, 'the widget no longer builds a Gtk.Menu popup');
unlike($widget, qr/popup_at_pointer/, 'nor pops up an unparented xdg_popup');

# Typing focus: layer keyboard mode instead of an X11 window hint re-map.
like($widget, qr/if self\.layer_shell and GtkLayerShell is not None:\n\s+# Layer-shell keyboard mode replaces the X11 window hint/,
	'the bubble entry uses layer keyboard mode on Wayland');
like($widget, qr/GtkLayerShell\.KeyboardMode\.EXCLUSIVE if want/,
	'asking to type takes the layer keyboard');
like($widget, qr/so _on_local_pointer_leave and _hide_bubble\n\s+# hand the keyboard back/,
	'and the keyboard is handed back when the pointer leaves or the bubble hides');
like($widget, qr/if not self\.window or self\.layer_shell:\n\s+return False\n\s+try:\n\s+self\.window\.set_keep_above\(True\)/,
	'the periodic X11 restack does nothing on the layer surface');

like($sway, qr/^no_focus \[app_id="\^\(jawnos-voice-widget\|jawnos-voice\)\$" title="\^Jawn\$"\]/m,
	'only the face title is kept from taking focus; the Guide panel can still take it');
like($doc, qr/gtk-layer-shell/, 'the desktop plan records the layer-shell voice widget');

done_testing();

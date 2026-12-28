# tests-for: desktop/compositor/wm.h desktop/compositor/wm.c desktop/compositor/wm_test.c desktop/compositor/config.h desktop/compositor/config.c desktop/compositor/background.h desktop/compositor/background.c desktop/compositor/titlebar.h desktop/compositor/titlebar.c desktop/compositor/input_config.h desktop/compositor/input_config.c desktop/compositor/main.c desktop/compositor/build.sh desktop/compositor/README.md desktop/compositor/.gitignore desktop/compositor/wlr-layer-shell-unstable-v1.xml
# covers:    jawnos-compositor first slice: the pure window-manager model
#            (page fills the usable area, native windows float, desks, stack
#            order, focus, fullscreen/floating restore), the wlroots 0.20 glue
#            (xdg-shell toplevels, layer-shell bar, seat/cursor, headless
#            smoke mode) and the build script.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $dir = "$root/desktop/compositor";
my $wm_h = read_file("$dir/wm.h");
my $wm_c = read_file("$dir/wm.c");
my $config_h = read_file("$dir/config.h");
my $config_c = read_file("$dir/config.c");
my $main_c = read_file("$dir/main.c");
my $titlebar_c = read_file("$dir/titlebar.c");
my $input_config_h = read_file("$dir/input_config.h");
my $input_config_c = read_file("$dir/input_config.c");
my $background_c = read_file("$dir/background.c");
my $build = read_file("$dir/build.sh");
my $readme = read_file("$dir/README.md");
my $proto = read_file("$dir/wlr-layer-shell-unstable-v1.xml");

my $cc = $ENV{'CC'} || '';
if (!length $cc) {
	my $found = `command -v cc 2>/dev/null`;
	chomp $found;
	$cc = length $found ? $found : 'gcc';
}

subtest 'window-manager model compiles and its unit tests pass' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $bin = "$tmp/wm_test";
	my $cmd = "$cc -std=c11 -Wall -Wextra -Werror -I'$dir' '$dir/wm.c' '$dir/config.c' '$dir/background.c' '$dir/titlebar.c' '$dir/input_config.c' '$dir/wm_test.c' -o '$bin'";
	my $out = `$cmd 2>&1`;
	is($? >> 8, 0, 'wm.c + wm_test.c compile') or diag($out);
	my $run = `'$bin' 2>&1`;
	is($? >> 8, 0, 'wm_test exits 0') or diag($run);
	like($run, qr/wm tests: ok/, 'the model tests pass');
};

like($wm_h, qr/^#define JW_MAX_WINDOWS 128$/m, 'the model has a fixed window table');
like($wm_h, qr/^void jw_wm_init\(jw_wm \*wm, int width, int height\);$/m,
	'and a pure initialization');
like($wm_h, qr/char focused_page_id\[JW_PAGE_ID_MAX\];/,
	'the model remembers the focused page row id');
like($wm_h, qr/^void jw_wm_page_settle_focus\(jw_wm \*wm\);$/m,
	'and settles page focus after a report');
like($wm_c, qr/^void jw_wm_page_settle_focus\(jw_wm \*wm\) \{$/m,
	'implemented in the model');
like($wm_c, qr/Keep focus on the row across a clear and re-report/,
	'page focus survives a clear and re-report');
like($wm_c, qr/A hidden focused row gives focus to the top visible row/,
	'and a hidden focused row gives focus away');
like($wm_c, qr/Follow a page window to its desk/,
	'page-focus follows the row to its desk');
like($wm_c, qr/^bool jw_is_page_app\(const char \*app_id\) \{$/m,
	'the JawnOS page is recognised by app id');
like($wm_c, qr/strcmp\(app_id, "jawnos"\) == 0/m, 'the page app id is jawnos');
like($wm_h, qr/#define JW_COORDINATOR_APP "jawnos-coordinator"/, 'the native coordinator bar has its own app id');
like($wm_c, qr/^bool jw_is_coordinator_app\(const char \*app_id\) \{$/m, 'the model recognises the coordinator bar');
like($wm_h, qr/jw_wm_coordinator_bar_rect\(struct jw_rect usable\);/, 'with a pure bar-geometry helper');
like($wm_c, qr/if \(jw_is_coordinator_app\(win->app_id\)\) \{\s+win->floating = false;\s+win->fullscreen = false;\s+win->minimized = false;\s+win->geometry = jw_wm_coordinator_bar_rect\(usable\);/, 'the layout pins the coordinator bar to the usable bottom strip and never floats it');
like($wm_c, qr/if \(jw_is_coordinator_app\(win->app_id\)\s+\|\| !visible_on\(win, wm->active_desk\)\) \{/, 'the cycle and stack order skip the coordinator bar');
like($wm_c, qr/\.stack = jw_is_coordinator_app\(wm->windows\[i\]\.app_id\)\s+\? UINT64_MAX/, 'the coordinator bar sorts top-most for restack and hit-testing');
like($wm_c, qr/jw_is_page_app\(win->app_id\)\s+\|\| jw_is_coordinator_app\(win->app_id\)/, 'a desk switch keeps the coordinator bar on the active desk');
like($main_c, qr/if \(jw_is_coordinator_app\(win->app_id\)\) \{\s+if \(toplevel->frame_tree != NULL\) \{/, 'the coordinator bar draws no frame or title bar');
like($main_c, qr/\|\| jw_is_coordinator_app\(win->app_id\)\s+\|\| !toplevel->server->animate/, 'and skips the open animation');
like($wm_c, qr/^bool jw_wm_focus\(jw_wm \*wm, uint32_t id\) \{$/m,
	'the model exposes focus');
like($wm_c, qr/^bool jw_wm_switch_desk\(jw_wm \*wm, uint32_t desk\) \{$/m,
	'desks are part of the model');
like($wm_c, qr/^void jw_wm_layout\(jw_wm \*wm\) \{$/m,
	'and a single layout pass');
like($wm_c, qr/^static void clamp_floating_windows\(jw_wm \*wm\) \{$/m,
	'floating windows are clamped into the usable area');
like($wm_c, qr/^jw_window \*jw_wm_resize_at\(jw_wm \*wm, int x, int y, int border,/m,
	'floating windows expose pure resize-edge hit-testing');
like($wm_h, qr/#define JW_EDGE_TOP/, 'with edge bits in the header');
like($main_c, qr/jw_wm_resize_at\(&server->wm,/,
	'pointer presses start a floating resize from the edges');
like($main_c, qr/begin_interactive\(edge_toplevel, JW_CURSOR_RESIZE,/,
	'through the compositor resize grab');

like($main_c, qr/wlr_backend_autocreate\(/, 'the compositor creates a wlroots backend');
like($main_c, qr/sigprocmask\(SIG_UNBLOCK, &unblocked, NULL\);/,
	'the --startup child unblocks SIGINT/SIGTERM inherited from the compositor signalfd');
like($main_c, qr/wlr_xdg_shell_create\(/, 'and an xdg-shell');
like($main_c, qr/if \(xdg_popup->parent != NULL\) \{\s*parent = wlr_xdg_surface_try_from_wlr_surface\(xdg_popup->parent\);\s*\}/,
	'an unparented xdg_popup never passes NULL to wlroots');
like($main_c, qr/struct wlr_scene_tree \*parent_tree = server->windows_tree;/,
	'and falls back to the windows tree instead of crashing the session');
like($main_c, qr/wlr_layer_shell_v1_create\(/, 'and the layer-shell global for the bar');
like($main_c, qr/wlr_scene_create\(/, 'and uses the wlroots scene graph');
like($main_c, qr/wlr_headless_add_output\(/, 'a headless output is available for smoke tests');
like($main_c, qr/jw_wm_add\(&server->wm, 0,/, 'xdg toplevels enter the window model');
like($main_c, qr/apply_wm\(server\);/, 'the model layout is pushed to the scene');
like($main_c, qr/ls->initial_commit/, 'layer surfaces configure on their initial commit');
like($main_c, qr/--headless/, 'the CLI documents headless mode');
like($main_c, qr/SIGTERM/, 'SIGTERM exits the event loop cleanly');
like($main_c, qr/wl_display_run\(server\.wl_display\);\n\tserver\.shutting_down = true;/,
	'and marks shutdown when the event loop returns');
like($main_c, qr/if \(!server->shutting_down\) \{/,
	'output teardown skips layout work once the scene is freed');
like($config_h, qr/^bool jw_config_mode_for_output\(/m,
	'per-machine output-mode config is declared');
like($config_c, qr/"output %63s mode %dx%d"/,
	'and parses the Sway-style output mode line');
like($config_c, qr/JAWNOS_COMPOSITOR_CONFIG_DIR/,
	'from a per-machine config dir override');
like($config_h, qr/^bool jw_config_for_output\(/m,
	'per-machine output config also carries position and scale');
like($config_h, qr/^bool jw_parse_output_line\(/m,
	'parsed by one output-line function');
like($config_c, qr/"output %63s %31s%n"/,
	'from the Sway-style output line');
like($config_c, qr/strcmp\(option, "position"\) == 0/,
	'including position');
like($config_c, qr/strcmp\(option, "scale"\) == 0/,
	'and scale');
like($config_h, qr/\tbool has_transform;/,
	'plus a per-output transform');
like($config_c, qr/strcmp\(option, "transform"\) == 0/,
	'parsed from the Sway transform line');
like($main_c, qr/wlr_output_state_set_transform\(&state,/,
	'implemented by the output state builder');
like($config_c, qr/qsort\(names, count, sizeof\(names\[0\]\), compare_names\)/,
	'and config.d files apply in sorted name order');
like($main_c, qr/jw_config_for_output\(wlr_output->name, &cfg\)/,
	'the output picks its configured mode, position and scale');
like($main_c, qr/wlr_output_state_set_scale\(&state, cfg\.scale\)/,
	'setting the configured scale');
like($main_c, qr/wlr_output_layout_add\(\s*server->output_layout,/,
	'and placing the output at the configured position');
like($main_c, qr/wlr_output_layout_add_auto\(\s*server->output_layout,/,
	'falling back to auto placement when unconfigured');
like($main_c, qr/primary_contains_origin/,
	'and the primary usable area is the output containing the origin');
like($main_c, qr/wlr_scene_output_destroy\(output->scene_output\)/,
	'output removal destroys its scene output');
like($main_c, qr/wlr_output_layout_remove\(server->output_layout,/,
	'and drops its layout entry before re-arranging');
like($main_c, qr/wlr_xwayland_surface_close\(t->x11_surface\)/,
	'and Super+Q also closes focused X11 windows');
like($main_c, qr/static bool ipc_outputs_cb\(/,
	'with an IPC outputs listing');
like($main_c, qr/static bool ipc_output_mode_cb\(void \*data, const char \*name, int width,/,
	'and a runtime output-mode change');
like($main_c, qr/static bool ipc_output_enable_cb\(void \*data, const char \*name,/,
	'and a runtime output enable/disable');
like($main_c, qr/static bool ipc_output_transform_cb\(void \*data, const char \*name,/,
	'and a runtime output transform');
like($main_c, qr/\.output_transform = ipc_output_transform_cb,/,
	'the runtime output transform callback is registered');
like($main_c, qr/output_attach_layout_scene\(server, output, &cfg,/,
	'with a shared attach helper that honours the configured position');
like($main_c, qr/output_detach_layout_scene\(server, output\)/,
	'and a detach helper removing the scene output and layout entry');
like($config_h, qr/\tbool has_enabled;/,
	'per-output enable rules live beside mode/position/scale');
like($config_c, qr/strcmp\(name, "\*"\) == 0/,
	'with a wildcard selector applying to every output');
like($main_c, qr/disabled by config/,
	'an output disabled by config is not enabled on add');
like($main_c, qr/static void output_request_state/, 'hotplug/mode requests re-arrange' );
like($main_c, qr/wlr_xdg_decoration_manager_v1_create\(\s*server\.wl_display\)/,
	'xdg-decoration is exposed to clients');
like($main_c, qr/static void server_new_xdg_decoration\(/,
	'and each toplevel decoration is forced server-side');
like($main_c, qr/WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE/,
	'with the server-side mode');
like($main_c, qr/static void xdg_decoration_commit\(/,
	'waiting for the initial commit when the surface is not initialized yet');
like($main_c, qr/wlr_screencopy_manager_v1_create\(/,
	'wlr-screencopy is exposed for capture clients');
like($main_c, qr/wlr_ext_image_copy_capture_manager_v1_create\(/,
	'with ext-image-copy-capture for modern portal captures');
like($main_c, qr/wlr_ext_output_image_capture_source_manager_v1_create\(/,
	'and output capture sources');
like($main_c, qr/wlr_xdg_output_manager_v1_create\(/,
	'plus xdg-output so clients know output names and geometry');
like($main_c, qr/static void stop_startup_child\(pid_t pid\)/,
	'and the compositor stops its startup child on exit');
like($main_c, qr/server\.startup_pid = pid/, 'tracking the --startup child pid');
like($main_c, qr/wlr_layer_surface_v1_try_from_wlr_surface/,
	'pointer clicks can target a layer-shell surface');
like($main_c, qr/static void focus_layer\(struct jw_server \*server, struct jw_layer \*layer\)/,
	'and interactive layer surfaces take keyboard focus');
like($main_c, qr/ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE/,
	'honouring layer-shell keyboard interactivity none');
like($main_c, qr/wlr_idle_notifier_v1_create\(/,
	'the compositor exposes ext-idle-notify-v1');
like($main_c, qr/wlr_idle_notifier_v1_notify_activity\(/,
	'and resets idle on input activity');
like($main_c, qr/wlr_idle_inhibit_v1_create\(/,
	'and implements idle-inhibit');
like($main_c, qr/wlr_session_lock_manager_v1_create\(/,
	'the compositor exposes ext-session-lock-v1');
like($main_c, qr/static void server_new_session_lock\(/,
	'and handles a session lock request');
like($main_c, qr/wlr_session_lock_v1_send_locked\(/,
	'sending the locked event after a frame is presented');
like($main_c, qr/static void session_lock_unlock\(/, 'and restores the content on unlock');
like($main_c, qr/struct jw_session_lock/, 'tracking the lock and its surfaces');
like($main_c, qr/server->windows_tree/, 'with a separate windows tree hidden while locked');
like($main_c, qr/server->overlay_tree/, 'and an overlay tree above it');
like($main_c, qr/server->background_tree/, 'and a named background tree');
like($main_c, qr/server->chrome_tree/, 'and a named chrome tree');
like($main_c, qr/wlr_scene_rect_create\(server\.background_tree,/, 'the background is a scene rect');
like($main_c, qr/static void background_update_layout\(/, 'that covers the output layout');
like($main_c, qr/static bool ipc_background_colour_cb\(/, 'with an IPC colour command');
like($main_c, qr/static bool ipc_background_image_cb\(/, 'and an image command');
like($wm_h, qr/^#define JW_MAX_PAGE_WINDOWS 128$/m,
	'page windows have a fixed table beside native ones');
like($wm_c, qr/^bool jw_wm_page_set\(jw_wm \*wm, const jw_page_window \*row\) \{$/m,
	'the model registers a page window');
like($wm_c, qr/^size_t jw_wm_stack_rows\(/m,
	'and orders page and native rows together by stack');
like($wm_h, qr/^#define JW_PAGE_SURFACE_PREFIX "jawnos-window:"$/m,
	'page content surfaces advertise a window id prefix');
like($wm_c, qr/^bool jw_page_surface_id\(const char \*app_id,/m,
	'and the model parses that app id');
like($wm_c, qr/^bool jw_wm_page_is_visible\(/m,
	'with effective page visibility for the active desk');
like($wm_c, qr/^bool jw_wm_page_set_surface\(/m,
	'and a surface binding flag per row');
like($wm_c, qr/^bool jw_wm_page_focus\(/m,
	'and page focus that clears native focus');
like($wm_c, qr/bound page content surface joins the cycle/,
	'focus cycling walks bound page surfaces beside native windows');
like($wm_c, qr/Cycling walks the stack order without raising the choice/,
	'without moving the cycle order on each step');
like($wm_c, qr/if \(page != NULL && \(next == NULL \|\| page->stack > next->stack\)\)/,
	'refocus hands focus to a higher bound page surface');
like($main_c, qr/static struct jw_toplevel \*toplevel_by_page\(/,
	'the compositor finds the toplevel bound to a page window');
like($main_c, qr/static void toplevel_sync_role\(/, 'and adopts that role from app_id');
like($main_c, qr/jw_page_surface_id\(toplevel->xdg_toplevel->app_id,/, 'using the shared parser');
like($main_c, qr/static void restack_windows\(struct jw_server \*server\)/,
	'page and native scene nodes are restacked by the merged rows');
like($main_c, qr/row->surface = mapped;/, 
	'and the row reports its bound surface');
like($wm_c, qr/^bool jw_page_surface_title_id\(/m,
	'the model also parses a title binding prefix');
like($main_c, qr/jw_page_surface_title_id\(toplevel->xdg_toplevel->title,/,
	'and legacy content views bind by title');
like($wm_c, qr/out\[i\]\.occluded = true;/, 'higher yes covering rows mark occlusion');
like($main_c, qr/static void frame_create\(struct jw_toplevel \*toplevel\)/,
	'native toplevels get a JawnOS frame');
like($main_c, qr/static void refresh_frames\(struct jw_server \*server\)/,
	'that follows focus, geometry and visibility');
like($titlebar_c, qr/^bool jw_titlebar_render\(/m, 'the pure titlebar renderer exists');
like($titlebar_c, qr/^jw_titlebar_layout jw_titlebar_geometry\(/m, 'with pure bar geometry');
like($titlebar_c, qr/^bool jw_titlebar_button_rect\(/m,
	'and per-button control rects');
like($titlebar_c, qr/^jw_titlebar_button jw_titlebar_button_at\(/m,
	'that hit-test bar-local pointer positions');
like($main_c, qr/static void titlebar_update\(/, 'the compositor draws per-window title bars');
like($main_c, qr/static struct jw_toplevel \*titlebar_toplevel_at\(/,
	'title-bar presses map back to their toplevel');
like($main_c, qr/static void titlebar_click\(/,
	'and clicks drive close/minimize/fullscreen or drag');
like($main_c, qr/jw_titlebar_button_at\(/,
	'using the pure control hit test');
like($input_config_h, qr/^size_t jw_input_config_parse_text\(/m,
	'compositor input settings come from the Sway config');
like($input_config_c, qr/"type:", 5/,
	'with type selectors alongside device names and the wildcard');
like($input_config_h, qr/\tbool click_method_set;/,
	'touchpad click_method is part of the input rule');
like($input_config_h, qr/JW_SCROLL_ON_BUTTON_DOWN/,
	'and scroll_method with its Sway values');
like($input_config_c, qr/strcmp\(key, "click_method"\) == 0/,
	'parsed from the Sway input block');
like($input_config_c, qr/strcmp\(key, "scroll_method"\) == 0/,
	'and the scroll method line');
like($input_config_h, qr/\tbool repeat_rate_set;/,
	'repeat_rate and repeat_delay live on the input config');
like($input_config_c, qr/strncmp\(s, "repeat_rate", 11\) == 0/,
	'parsed from the top-level Sway commands');
like($input_config_c, qr/strncmp\(s, "repeat_delay", 12\) == 0/,
	'and repeat_delay');
like($input_config_c, qr/strcmp\(want, "pointer"\) == 0/,
	'type:pointer also selects touchpads');
like($main_c, qr/server->input_config\.repeat_rate_set/,
	'keyboards take the configured repeat rate');
like($main_c, qr/wlr_keyboard_set_repeat_info\(wlr_keyboard, repeat_rate,/,
	'and repeat delay');
like($input_config_h, qr/typedef enum jw_tap_button_map/,
	'tap_button_map is part of the input rule');
like($input_config_h, qr/\tbool drag_lock_set;/, 'with drag and drag_lock');
like($input_config_h, qr/^bool jw_input_button_parse\(/m,
	'and a scroll_button parser');
like($input_config_c, qr/strcmp\(key, "tap_button_map"\) == 0/,
	'parsed from the Sway input block');
like($input_config_c, qr/strcmp\(key, "scroll_button"\) == 0/,
	'including scroll_button');
like($main_c, qr/libinput_device_config_tap_set_button_map\(li,/,
	'libinput takes the tap button map');
like($main_c, qr/libinput_device_config_tap_set_drag_enabled\(li,/,
	'drag and drag lock');
like($main_c, qr/libinput_device_config_scroll_set_button\(li,/,
	'and the on-button-down scroll button');
like($main_c, qr/libinput_device_config_click_set_method\(li, method\)/,
	'applied through libinput');
like($main_c, qr/libinput_device_config_scroll_set_method\(li, method\)/,
	'for both click and scroll methods');
like($main_c, qr/jw_input_config_load\(&server\.input_config\)/,
	'loaded once at startup');
like($main_c, qr/server_configure_pointer\(server, device\)/,
	'and pointer/touchpad devices apply the libinput settings');
like($main_c, qr/xkb_keymap_new_from_names\(context,\s*&names/,
	'while keyboards take the configured xkb layout');
like($main_c, qr/case WLR_INPUT_DEVICE_TOUCH:/,
	'touch devices attach to the cursor and join the seat');
like($main_c, qr/WL_SEAT_CAPABILITY_TOUCH/,
	'and the seat advertises touch while one is present');
like($main_c, qr/wlr_seat_touch_notify_down\(server->seat, surface,/,
	'touch presses forward to wl_touch');
like($main_c, qr/wlr_seat_touch_notify_motion\(seat,/,
	'with drag motion in surface coordinates');
like($main_c, qr/server_cursor_touch_cancel/, 'and cancel/up end the point');
like($main_c, qr/static bool titlebar_touch_press\(struct jw_server \*server, double lx,\n\t\tdouble ly, int32_t touch_id\)/,
	'a touch title-bar press tracks the touch id');
like($main_c, qr/server->touch_drag_id = touch_id;/,
	'and starts a drag from the title bar');
like($main_c, qr/static void process_cursor_move_at\(struct jw_server \*server, double cx,/,
	'moving a window from layout coordinates');
like($main_c, qr/server->touch_drag\n\t\t\t&& event->touch_id == server->touch_drag_id/,
	'touch motion drags the grabbed window');
like($main_c, qr/if \(server->touch_drag && event->touch_id == server->touch_drag_id\) \{\n\t\treset_cursor_mode\(server\);/,
	'and touch up/cancel ends the drag');
like($main_c, qr/case WLR_INPUT_DEVICE_TABLET:/,
	'tablet tools attach to the cursor too');
like($main_c, qr/server_cursor_tablet_tip/,
	'and emulating the pen tip as a left pointer press');
like($main_c, qr/server_cursor_tablet_proximity/,
	'with proximity enter/leave around the tool');
like($main_c, qr/#include <wlr\/types\/wlr_tablet_v2\.h>/,
	'the compositor exposes the tablet-v2 protocol');
like($main_c, qr/server\.tablet_v2 = wlr_tablet_v2_create\(server\.wl_display\);/,
	'creating the tablet-v2 manager global');
like($main_c, qr/wlr_tablet_create\(server->tablet_v2, server->seat,/,
	'each tablet registers a v2 tablet');
like($main_c, qr/wlr_tablet_tool_create\(server->tablet_v2, server->seat,/,
	'and a v2 tool is created lazily per tool');
like($main_c, qr/static void server_new_tablet_pad\(struct jw_server \*server,/,
	'tablet pads get a v2 pad beside their buttons and rings');
like($main_c, qr/wlr_tablet_pad_create\(server->tablet_v2, server->seat,/,
	'registering the pad with the tablet-v2 manager');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_proximity_in\(tool->v2,/,
	'tool proximity forwards to tablet-v2');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_motion\(tool->v2, sx, sy\)/,
	'with surface-local motion');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_pressure\(tool->v2,/,
	'and pressure');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_distance\(tool->v2,/,
	'distance');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_tilt\(tool->v2,/,
	'tilt');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_rotation\(tool->v2,/,
	'rotation');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_slider\(tool->v2,/,
	'slider');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_wheel\(tool->v2,/,
	'and wheel');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_down\(tool->v2\);/,
	'the pen tip sends tablet-v2 down');
like($main_c, qr/wlr_tablet_tool_v2_start_implicit_grab\(tool->v2\);/,
	'holding an implicit grab while drawing');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_up\(tool->v2\);/,
	'and up releases it');
like($main_c, qr/wlr_tablet_v2_tablet_tool_notify_button\(tool->v2,/,
	'tool buttons forward to tablet-v2');
like($main_c, qr/wlr_surface_accepts_tablet_v2\(surface, tool->tablet->v2\)/,
	'only surfaces that bind tablet-v2 get tablet events');
like($main_c, qr/wlr_tablet_v2_tablet_pad_notify_enter\(pad->v2,/,
	'pads enter the focused tablet surface');
like($main_c, qr/wlr_tablet_v2_tablet_pad_notify_leave\(pad->v2,/,
	'and leave it on focus change');
like($main_c, qr/wlr_tablet_v2_tablet_pad_notify_button\(pad->v2,/,
	'pad buttons forward to tablet-v2');
like($main_c, qr/wlr_tablet_v2_tablet_pad_notify_ring\(pad->v2,/,
	'with pad rings');
like($main_c, qr/wlr_tablet_v2_tablet_pad_notify_strip\(pad->v2,/,
	'strips');
like($main_c, qr/wlr_tablet_v2_tablet_pad_notify_mode\(pad->v2,/,
	'and mode switches');
like($main_c, qr/libinput_device_get_device_group\(handle\)/,
	'the pad pairs with its sibling tablet through the libinput device group');
like($main_c, qr/static void tablet_tool_set_cursor\(struct wl_listener \*listener,/,
	'a tablet tool can supply its cursor surface');
like($main_c, qr/wlr_xwayland_create\(server\.wl_display,/,
	'XWayland is created beside the Wayland display');like($main_c, qr/wlr_xwayland_set_seat\(server\.xwayland, server\.seat\)/,
	'with the seat attached through the wlroots setter so teardown is clean');
like($main_c, qr/setenv\("DISPLAY", server\.xwayland->display_name/,
	'and DISPLAY is exported for clients');
like($main_c, qr/#include <wlr\/types\/wlr_export_dmabuf_v1\.h>/,
	'and export-dmabuf-unstable-v1');
like($main_c, qr/server\.export_dmabuf_mgr = wlr_export_dmabuf_manager_v1_create\(/,
	'creating the export-dmabuf manager for the portal');
like($main_c, qr/server_new_xwayland_surface/,
	'X11 windows enter the same toplevel list');
like($main_c, qr/x11_surface_associate/,
	'associating a scene surface and frame on their Wayland surface');
like($main_c, qr/wlr_xwayland_surface_configure\(toplevel->x11_surface,/,
	'with geometry pushed back through XWM');
like($main_c, qr/x11_surface_destroy/,
	'and X11 window teardown removing the model row');
like($main_c, qr/if \(toplevel != NULL && toplevel->scene_tree != NULL\) \{/,
	'restack skips a dissociated X11 toplevel with no scene tree');
like($main_c, qr/toplevel->animating = false;\n\ttoplevel->anim_open = false;\n\ttoplevel->scene_surface = NULL;/,
	'X11 scene teardown clears the open/move animation state');
like($main_c, qr/if \(toplevel->scene_tree == NULL\) \{\n\t\ttoplevel->animating = false;/,
	'and the animation timer skips a toplevel without a scene tree');
like($build, qr/"\$HERE\/input_config\.c"/,
	'and the build compiles input_config.c');
like($main_c, qr/wlr_scene_buffer_set_opacity\(ghost->buffer,/, 'closing ghosts fade out');
like($main_c, qr/static void ghost_add\(/, 'a close animation outlives client unmap');
like($main_c, qr/start_move_anim\(page, tx, ty \+ 24, tx, ty, 200, true\)/,
	'page surfaces animate open and pile moves');
like($main_c, qr/JW_TITLEBAR_MARKER/, 'title bars stay out of snapshot capture');
like($main_c, qr/static int anim_tick\(void \*data\)/,
	'and a timer drives open and move animations');
like($main_c, qr/wl_event_loop_add_timer\(/, 'on the compositor event loop');
like($main_c, qr/JAWNOS_COMPOSITOR_ANIMATIONS/, 'with a per-session off switch');
like($main_c, qr/start_open_anim\(toplevel, win\);/, 'a mapped native window animates open');
like($main_c, qr/static bool ipc_page_set_cb\(/, 'and page windows arrive over IPC');
like($background_c, qr/bool jw_load_ppm\(/, 'the pure PPM loader exists');
like($main_c, qr/static bool ipc_dpms_cb\(/, 'and an output DPMS IPC action');
like($build, qr/"\$HERE\/config\.c"/, 'and the build compiles config.c');
like($build, qr/"\$HERE\/titlebar\.c"/, 'and titlebar.c');

like($build, qr/pkg-config --exists "\$PKG"/, 'the build checks for wlroots');
like($build, qr/--if-stale/, 'the build supports --if-stale for a pull restage');
like($build, qr/echo "built: /, 'and prints the built line the git watcher logs');
like($build, qr/wlroots-0\.20/, 'and targets wlroots 0.20');
like($build, qr/wayland-scanner server-header/, 'it generates the layer-shell protocol header');
like($proto, qr/<protocol name="wlr_layer_shell_unstable_v1">/, 'the vendored layer-shell XML is present');
like($readme, qr/jawnos-compositor/, 'the README names the compositor');
like($readme, qr/Next slices/i, 'and names the next slices');

subtest '--if-stale accepts a fresh binary without a compiler' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $out = "$tmp/jawnos-compositor";
	open(my $fh, '>', $out) or die "$out: $!";
	print {$fh} "#!/bin/sh\nexit 0\n";
	close $fh;
	chmod 0755, $out;
	my $future = time + 30;
	utime($future, $future, $out);
	my $o = `cd '$root' && CC=/bin/false sh desktop/compositor/build.sh --if-stale '$out' 2>&1`;
	is($? >> 8, 0, 'a fresh binary exits 0 without invoking the compiler') or diag($o);
	like($o, qr/^fresh: /m, 'and says fresh: with the path');
};

subtest 'wlroots 0.20 build check' => sub {
	my $pkg = $ENV{'WLROOTS_PC'} || 'wlroots-0.20';
	plan skip_all => "$pkg is not installed here"
		unless system("pkg-config --exists $pkg 2>/dev/null") == 0;
	my $tmp = tempdir(CLEANUP => 1);
	my $out = `cd '$root' && sh desktop/compositor/build.sh '$tmp/jawnos-compositor' 2>&1`;
	is($? >> 8, 0, 'desktop/compositor/build.sh builds the compositor') or diag($out);
	ok(-x "$tmp/jawnos-compositor", 'the compositor executable exists');
};

done_testing();

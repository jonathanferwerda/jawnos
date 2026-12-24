# tests-for: desktop/compositor/ipc.h desktop/compositor/ipc.c desktop/jawnos_desktop/compositor_ipc.py desktop/jawnos_desktop/compositor_ctl.py desktop/jawnos_desktop/native_windows.py desktop/tests/test_compositor_ipc.py desktop/tests/test_jawnos_display.py desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-display desktop/compositor/main.c desktop/compositor/build.sh scripts/desktop_x11.pl public/js/manager/taskbar/03_page_windows.js desktop/jawnos_desktop/bridge.py
# covers:    the JawnOS compositor window IPC socket: the C server's command
#            whitelist and JSON list, its wiring in main.c/build.sh, the Python
#            client, and native_windows preferring the compositor when its
#            socket exists with Sway kept as the interim fallback.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $compositor = "$root/desktop/compositor";
my $ipc_h = read_file("$compositor/ipc.h");
my $ipc_c = read_file("$compositor/ipc.c");
my $main_c = read_file("$compositor/main.c");
my $build = read_file("$compositor/build.sh");
my $client = read_file("$root/desktop/jawnos_desktop/compositor_ipc.py");
my $desktop = read_file("$root/scripts/desktop_x11.pl");
my $native = read_file("$root/desktop/jawnos_desktop/native_windows.py");
my $page_js = read_file("$root/public/js/manager/taskbar/03_page_windows.js");
my $bridge_py = read_file("$root/desktop/jawnos_desktop/bridge.py");
my $ctl_py = read_file("$root/desktop/jawnos_desktop/compositor_ctl.py");
my $display = read_file("$root/desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-display");
my $python = $ENV{'PYTHON'} || 'python3';

subtest 'Python IPC client and native_windows route through the compositor' => sub {
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_compositor_ipc.py' 2>&1};
	is($? >> 8, 0, 'test_compositor_ipc.py passes') or diag($out);
	unlike($out, qr/FAILED|ERROR/, 'the compositor IPC unit tests have no failures');
	my $native_out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_native_windows.py' 2>&1};
	is($? >> 8, 0, 'the existing native-window unit tests pass') or diag($native_out);
	unlike($native_out, qr/FAILED|ERROR/, 'and have no failures');
	my $display_out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_jawnos_display.py' 2>&1};
	is($? >> 8, 0, 'jawnos-display compositor tests pass') or diag($display_out);
	unlike($display_out, qr/FAILED|ERROR/, 'and have no failures');
};

# --- the C socket ----------------------------------------------------------
like($ipc_h, qr/^struct jw_ipc \*jw_ipc_create\(/m, 'the IPC header creates the socket');
like($ipc_h, qr/^void jw_ipc_default_socket_path\(/m, 'and resolves the default path');
like($ipc_h, qr/bool \(\*focus\)\(void \*data, uint32_t id\);/,
	'and carries whitelisted action callbacks');
like($ipc_h, qr/bool \(\*snapshot\)\(void \*data, uint32_t id, const char \*path, int scale,/,
	'including the per-window snapshot callback with a scale');
like($ipc_h, qr/bool \(\*screenshot\)\(void \*data, const char \*path, const char \*output,/,
	'and the whole-output screenshot callback');
like($ipc_h, qr/bool \(\*dpms\)\(void \*data, bool on\);/, 'and the display-power callback');
like($ipc_h, qr/bool \(\*background_colour\)\(void \*data, const char \*colour,/,
	'and the background colour callback');
like($ipc_h, qr/bool \(\*background_image\)\(void \*data, const char \*path,/,
	'and the background image callback');
like($ipc_c, qr/JAWNOS_COMPOSITOR_SOCKET/, 'the socket honours the explicit env path');
like($ipc_c, qr/jawnos-compositor\.sock/, 'and uses the runtime-dir default');
like($ipc_c, qr/wl_event_loop_add_fd\(/, 'it is served from the wlroots event loop');
like($ipc_c, qr/chmod\(ipc->path, 0600\)/, 'the socket is user-only');
like($ipc_c, qr/unlink\(ipc->path\)/, 'a stale socket path is removed');
like($ipc_c, qr/strcmp\(cmd, "list"\) == 0/, 'list is a command');
like($ipc_c, qr/strcmp\(cmd, "focus"\) == 0/, 'focus is a command');
like($ipc_c, qr/strcmp\(cmd, "move"\) == 0/, 'move is a command');
like($ipc_c, qr/strcmp\(cmd, "desk"\) == 0/, 'desk is a command');
like($ipc_c, qr/strcmp\(cmd, "cycle"\) == 0/, 'cycle is a command');
like($ipc_c, qr/strcmp\(cmd, "snapshot"\) == 0/, 'snapshot is a command');
like($ipc_c, qr/snapshot <id> <path> \[scale\]/, 'snapshot documents its arguments');
like($ipc_c, qr/strcmp\(cmd, "screenshot"\) == 0/, 'screenshot is a command');
like($ipc_c, qr/strcmp\(cmd, "dpms"\) == 0/, 'dpms is a command');
like($ipc_c, qr/strcmp\(cmd, "background"\) == 0/, 'background is a command');like($ipc_c, qr/background plain\|colour/, 'background documents its plain form');
like($ipc_c, qr/background image <path>/, 'and its image form');
like($ipc_c, qr/backend/, 'list names a backend');
like($ipc_c, qr/jawnos-compositor/, 'the compositor backend is named');
like($ipc_c, qr/sbuf_json_string/, 'window names are JSON-escaped');
like($ipc_c, qr/if \(!rows\[i\]\.page\s+&& jw_is_coordinator_app\(rows\[i\]\.window->app_id\)\) \{/, 'the IPC list leaves the coordinator bar out');
like($ipc_c, qr/JW_IPC_LINE_MAX/, 'requests are bounded');
like($ipc_h, qr/bool \(\*page_clear\)\(void \*data\);/, 'page-window clear is an IPC callback');
like($ipc_h, qr/bool \(\*page_set\)\(void \*data, const char \*id, const char \*app,/, 'and page-window set');
like($ipc_h, qr/bool \(\*page_focus\)\(void \*data, const char \*id\);/, 'page focus is an IPC callback');
like($ipc_h, qr/bool \(\*page_snapshot\)\(void \*data, const char \*id, const char \*path,/, 'and page-window capture');
like($ipc_c, qr/strcmp\(cmd, "page-focus"\) == 0/, 'page-focus is a command');
like($ipc_c, qr/usage: page-focus <id>/, 'page-focus documents its argument');
like($ipc_c, qr/strcmp\(cmd, "page-snapshot"\) == 0/, 'page-snapshot is a command');
like($ipc_c, qr/page-snapshot <id> <path> \[scale\]/, 'page-snapshot documents its arguments');
like($ipc_c, qr/\\"surface\\":%s/, 'list marks whether a page row has a bound surface');
like($main_c, qr/static bool ipc_page_focus_cb\(void \*data, const char \*id\)/, 'main focuses a page surface');
like($ipc_c, qr/strcmp\(cmd, "page-actions"\) == 0/, 'page-actions drains the page control queue');
like($ipc_c, qr/strcmp\(cmd, "page-action"\) == 0/, 'page-action queues one page control');
like($ipc_c, qr/page-action <id> <close\|minimize\|fullscreen>/, 'and documents the page-action grammar');
like($ipc_c, qr/jw_wm_page_action_take\(ipc->wm/, 'page-actions takes from the wm queue');
like($ipc_c, qr/jw_wm_page_action_add\(ipc->wm/, 'page-action adds to the wm queue');
like($client, qr/def page_actions\(path=None\)/, 'the client drains the page actions');
like($client, qr/def page_action\(window_id, action, path=None\)/, 'and queues one page action');
like($native, qr/"actions": compositor_ipc\.page_actions\(path=path\)/, 'page-window reporting returns the queued actions');
like($page_js, qr/res\.actions/, 'the page applies the actions returned by the bridge');
like($page_js, qr/jawnosPageWindowAction\(a\.id, a\.action\)/, 'through the coordinator DOM action helper');
like($main_c, qr/static bool ipc_page_snapshot_cb\(void \*data, const char \*id,/, 'and captures it per window');
like($main_c, qr/\.page_focus = ipc_page_focus_cb,/, 'the page-focus callback is registered');
like($main_c, qr/action = "close";/, 'page-surface title-bar close queues the page action');
like($main_c, qr/jw_wm_page_action_add\(&server->wm,/, 'page-surface controls queue a page action');
like($main_c, qr/row->app_id, row->title\[0\] != '\\0'\s*\? row->title : row->app_id, true\)/s, 'page title bars render controls');
like($main_c, qr/\.page_snapshot = ipc_page_snapshot_cb,/, 'and page-snapshot is registered');
like($client, qr/PAGE_SURFACE_PREFIX = "jawnos-window:"/, 'the Python client knows the page-surface app id');
like($client, qr/def page_surface_app_id\(/, 'and builds one from a window id');
like($client, qr/def page_focus\(/, 'and wraps page-focus');
like($client, qr/def page_snapshot\(/, 'and page-snapshot');
like($client, qr/def supports_page_surfaces\(/, 'and the page-surface capability from status');
like($ipc_c, qr/\\"occluded\\":%s/, 'list reports occluded rows');
like($ipc_c, qr/\\"page_surfaces\\":true/, 'and the page-surfaces capability');
like($ipc_c, qr/strcmp\(cmd, "page-windows"\) == 0/, 'page-windows is a command');
like($ipc_c, qr/strcmp\(cmd, "page-window"\) == 0/, 'page-window is a command');
like($ipc_c, qr/strcmp\(cmd, "page-window-fullscreen"\) == 0/, 'page-window-fullscreen is a command');
like($ipc_c, qr/page-window-fullscreen <id> <0\|1>/, 'and documents its grammar');
like($ipc_c, qr/page_fullscreen_set\(ipc, tokens\[1\], fullscreen != 0\)/, 'it stores the reported state');
like($ipc_c, qr/page_fullscreen\(ipc, page->id\)/, 'list reports the page fullscreen flag');
like($ipc_c, qr/page_state_clear\(ipc\);/, 'and page-windows clear resets it');
like($client, qr/^def page_window_fullscreen\(window_id, fullscreen, path=None\):/m,
	'the client wraps page-window-fullscreen');
like($native, qr/page_window_fullscreen\(/, 'page-window reporting sends fullscreen');
like($native, qr/"fullscreen": bool\(row\.get\("fullscreen", False\)\)/, 'shaping the snapshot fullscreen flag');
like($page_js, qr/fullscreen: \(el\.hasClass\('window_full_viewport'\)/, 'the page reports its full-viewport state');
like($ipc_c, qr/page-window <id> <app> <desk> <x> <y> <w> <h> <z> <visible> \[title\]/, 'the page-window grammar is documented');
like($ipc_c, qr/\\"kind\\":\\"page\\"/, 'list marks page rows');
like($ipc_c, qr/\\"kind\\":\\"native\\"/, 'and native rows');
like($main_c, qr/static bool ipc_page_clear_cb\(void \*data\)/, 'main clears page rows');
like($main_c, qr/static bool ipc_page_set_cb\(void \*data, const char \*id, const char \*app,/, 'and translates page geometry to the page origin');
like($main_c, qr/\.page_set = ipc_page_set_cb,/, 'the page-window callbacks are registered');

# --- wiring in the compositor ---------------------------------------------
like($main_c, qr/#include "ipc\.h"/, 'main.c includes the IPC header');
like($main_c, qr/static bool ipc_focus_cb\(void \*data, uint32_t id\)/,
	'main.c implements the focus callback');
like($main_c, qr/static bool ipc_close_cb\(void \*data, uint32_t id\)/,
	'and the close callback');
like($main_c, qr/static bool ipc_move_cb\(void \*data, uint32_t id, int x, int y, int w, int h\)/,
	'and move');
like($main_c, qr/ipc_start\(&server\);/, 'main starts the IPC socket');
like($main_c, qr/jw_ipc_destroy\(server\.ipc\);/, 'and removes it on exit');
like($main_c, qr/static bool ipc_snapshot_cb\(void \*data, uint32_t id, const char \*path,/,
	'main.c implements the per-window snapshot callback');
like($main_c, qr/wlr_texture_read_pixels\(texture, &options\)/,
	'reading the window texture pixels');
like($main_c, qr/static bool write_ppm\(/,
	'and writes a PPM snapshot');
like($main_c, qr/wlr_scene_node_for_each_buffer\(/, 'capture walks the scene tree');
like($main_c, qr/wlr_texture_from_buffer\(/, 'and reads each scene buffer');
like($main_c, qr/static bool capture_region_ppm\(/, 'composing a capture region');
like($main_c, qr/static bool ipc_screenshot_cb\(/, 'and implements the output screenshot');
like($main_c, qr/static bool ipc_dpms_cb\(/, 'and output DPMS');
like($main_c, qr/static bool ipc_background_colour_cb\(/, 'and the background colour');
like($main_c, qr/static bool ipc_background_image_cb\(/, 'and background image callbacks');
like($main_c, qr/wlr_scene_node_for_each_buffer\(&toplevel->scene_tree->node,/,
	'window capture includes subsurfaces and popups');
like($main_c, qr/\.snapshot = ipc_snapshot_cb,/, 'the snapshot callback is registered');
like($main_c, qr/\.screenshot = ipc_screenshot_cb,/, 'the screenshot callback is registered');
like($main_c, qr/\.dpms = ipc_dpms_cb,/, 'the dpms callback is registered');
like($main_c, qr/\.background_colour = ipc_background_colour_cb,/,
	'the background colour callback is registered');
like($main_c, qr/\.background_image = ipc_background_image_cb,/,
	'and the background image callback');
like($build, qr/"\$HERE\/ipc\.c"/, 'the build compiles ipc.c');
like($page_js, qr/jawnosDesktopCall\('page_windows', snapshot, 4000\)/,
	'the page reports its .wind windows to the compositor');
like($page_js, qr/function jawnosPageWindowsSnapshot\(\)/,
	'building id/app/title/desk/rect/z/visible rows');
like($page_js, qr/jawnosPageDeskNumber\(/,
	'with page workspace ids mapped to compositor desk numbers');
like($bridge_py, qr/window\.JawnDesktop\.hostWindows = true;/,
	'the compositor session advertises page-window reporting');

# --- the Python client and native_windows routing --------------------------
like($client, qr/^def socket_path\(/m, 'the client resolves the socket path');
like($client, qr/^def available\(/m, 'and reports availability');
like($client, qr/stat\.S_ISSOCK\(/, 'available requires a real Unix socket');
like($client, qr/^def page_rows_from_response\(/m,
	'and normalizes a list reply into page rows');
like($client, qr/^def request\(command, timeout=2\.0, path=None\)/m,
	'and sends one request');
like($client, qr/^def windows\(active_only=True, path=None\)/m,
	'and exposes window rows');
like($client, qr/"focus": "focus"/, 'the client whitelists focus');
like($client, qr/^def action\(con_id, name, path=None\)/m, 'and actions');
like($client, qr/^def switch_desk\(desk_id, path=None\)/m, 'and desk switches');
like($client, qr/^def snapshot\(con_id, output_path=None, scale=1, timeout=5\.0, ipc_path=None\)/m,
	'and per-window snapshots');
like($client, qr/^def screenshot\(/m, 'and whole-output screenshots');
like($ipc_h, qr/^struct jw_output_row \{/m,
	'the IPC header describes one output row');
like($ipc_h, qr/bool \(\*outputs\)\(void \*data, struct jw_output_row \*rows, size_t max,/,
	'and lists outputs through a callback');
like($ipc_h, qr/bool \(\*output_mode\)\(void \*data, const char \*name, int width, int height,/,
	'and sets an output mode');
like($ipc_h, qr/bool \(\*output_enable\)\(void \*data, const char \*name, bool enabled,/,
	'and enables or disables an output');
like($ipc_h, qr/bool \(\*output_scale\)\(void \*data, const char \*name, double scale,/,
	'and sets an output scale');
like($ipc_c, qr/strcmp\(cmd, "outputs"\) == 0/, 'outputs is a command');
like($ipc_c, qr/strcmp\(cmd, "output"\) == 0/, 'output is a command');
like($ipc_c, qr/usage: output <name> mode <WxH>/, 'output documents its grammar');
like($ipc_c, qr/\| output <name> enable\|disable/, 'and the enable/disable form');
like($ipc_c, qr/strcmp\(tokens\[2\], "scale"\) == 0/,
	'output also takes a scale factor');
like($ipc_c, qr/bad scale \(want 0\.5\.\.4\)/, 'with a 0.5..4 range check');
like($ipc_c, qr/parse_mode_wh\(tokens\[3\], &w, &h\)/, 'and validates the WxH mode');
like($ipc_c, qr/\\"mode_width\\":%d/, 'outputs reports the current mode');
like($ipc_c, qr/\\"modes\\":\[/, 'and the offered modes');
like($main_c, qr/snprintf\(row->transform, sizeof\(row->transform\)/,
	'main fills the output transform name');
like($main_c, qr/static bool ipc_outputs_cb\(/, 'main lists outputs');
like($main_c, qr/static bool ipc_output_mode_cb\(void \*data, const char \*name, int width,/,
	'and sets one output mode');
like($main_c, qr/static bool ipc_output_enable_cb\(void \*data, const char \*name,/,
	'and enables or disables one output');
like($main_c, qr/static bool ipc_output_scale_cb\(void \*data, const char \*name, double scale,/,
	'and sets one output scale');
like($main_c, qr/wlr_output_state_set_custom_mode\(&state, width, height, 0\)/,
	'with a custom mode fallback');
like($main_c, qr/\.outputs = ipc_outputs_cb,/, 'the outputs callback is registered');
like($main_c, qr/\.output_mode = ipc_output_mode_cb,/, 'and the output-mode callback');
like($main_c, qr/\.output_enable = ipc_output_enable_cb,/, 'and the output-enable callback');
like($main_c, qr/\.output_scale = ipc_output_scale_cb,/, 'and the output-scale callback');
like($ipc_h, qr/bool \(\*output_transform\)\(void \*data, const char \*name,/,
	'and a runtime output transform callback');
like($ipc_c, qr/strcmp\(tokens\[2\], "transform"\) == 0/,
	'output accepts a transform setting');
like($ipc_c, qr/jw_output_transform_from_string\(tokens\[3\],/,
	'validated against the known transform names');
like($ipc_c, qr/jw_wm_page_settle_focus\(ipc->wm\);/, 'draining page actions settles page focus');
like($main_c, qr/static bool ipc_output_transform_cb\(void \*data, const char \*name,/,
	'main applies a runtime output transform');
like($main_c, qr/\.output_transform = ipc_output_transform_cb,/,
	'and registers the transform callback');
like($client, qr/^OUTPUT_TRANSFORMS = \(/m, 'the client knows the transform names');
like($client, qr/^def output_transform\(name, transform, path=None, timeout=2\.0\):/m,
	'and sets an output transform');
like($ctl_py, qr/def parse_transform\(text\):/, 'compositor-ctl parses a transform');
like($ctl_py, qr/scale %g transform %s/, 'outputs text rows show scale and transform');
like($ctl_py, qr/compositor_ipc\.output_transform\(/, 'and sends transform through the client');
like($display, qr/^compositor_transform\(\) \{/m, 'jawnos-display can set a compositor transform');
like($client, qr/"transform": str\(row\.get\("transform"\)/, 'and reads the output transform');
like($client, qr/^def outputs\(path=None\):/m, 'the client lists outputs');
like($client, qr/^def output_mode\(name, width, height, path=None, timeout=2\.0\):/m,
	'and sets an output mode');
like($client, qr/^def output_enable\(name, enabled, path=None, timeout=2\.0\):/m,
	'and enables or disables one');
like($client, qr/^def output_scale\(name, scale, path=None, timeout=2\.0\):/m,
	'and sets an output scale');
like($ctl_py, qr/sub\.add_parser\("outputs"/, 'compositor-ctl prints outputs');
like($ctl_py, qr/sub\.add_parser\("output"/, 'and sets an output mode');
like($ctl_py, qr/def parse_scale\(text\):/, 'and parses a scale factor');
like($ctl_py, qr/^def window_action\(con_id, name, path=None\):/m,
	'and runs one window action');
like($ctl_py, qr/sub\.add_parser\("window"/, 'with the window subcommand');
like($ctl_py, qr/sub\.add_parser\("desk"/, 'a desk subcommand');
like($ctl_py, qr/sub\.add_parser\("cycle"/, 'a cycle subcommand');
like($ctl_py, qr/sub\.add_parser\("snapshot"/, 'a per-window snapshot subcommand');
like($ctl_py, qr/sub\.add_parser\("screenshot"/, 'and a whole-output screenshot subcommand');
like($ctl_py, qr/sub\.add_parser\("pages"/, 'a pages listing subcommand');
like($ctl_py, qr/sub\.add_parser\("page"/, 'and a page control action subcommand');
like($ctl_py, qr/compositor_ipc\.request\("list", path=args\.socket\)/, 'pages checks the list reply');
like($ctl_py, qr/compositor_ipc\.page_rows_from_response\(res\)/, 'and reads the page rows from it');
like($ctl_py, qr/compositor_ipc\.page_action\(args\.id, args\.action,/, 'page queues the control action');
like($ctl_py, qr/compositor_ipc\.switch_desk\(/, 'desk switches go through the client');
like($ctl_py, qr/compositor_ipc\.snapshot\(/, 'snapshots go through the client');
like($display, qr/COMPOSITOR_SOCKET=/, 'jawnos-display finds the compositor socket');
like($display, qr/^compositor_once\(\) \{/m, 'and configures outputs through the compositor');
like($display, qr/^compositor_enable_output\(\) \{/m,
	'enabling a disabled output before setting its mode');
like($display, qr/^compositor_cycle\(\) \{/m, 'including safe-mode cycling');
like($display, qr/PY_COMPOSITOR_OUTPUTS=/, 'parsing the compositor output rows');
like($display, qr/jawnos-compositor-ctl/, 'using the compositor control');
like($client, qr/^def dpms\(/m, 'and display power');
like($client, qr/^def background_colour\(/m, 'and the background colour');
like($client, qr/^def background_image\(/m, 'and the background image');
like($client, qr/^def page_rows\(/m, 'the client exposes page rows separately');
like($client, qr/^def page_windows_clear\(/m, 'and clears the page-window registry');
like($client, qr/^def page_window_set\(/m, 'and sets one page window');
like($native, qr/^def page_window_rows\(windows\):/m, 'native_windows shapes the page snapshot');
like($native, qr/^def report_page_windows\(/m, 'and reports it to the compositor');
unlike($desktop, qr/next if \(\$w->\{'kind'\} \/\/ ''\) eq 'page';/,
	'the Guide backend no longer skips page rows');
like($client, qr/snapshot %d %s/, 'sending the snapshot verb');
like($native, qr/from \. import compositor_ipc, usage/,
	'native_windows imports the compositor client');
like($native, qr/elif compositor_ipc\.available\(\):/,
	'windows prefers the compositor when it is available');
like($native, qr/if runner is None and compositor_ipc\.available\(\):/,
	'actions and desk switches prefer the compositor too');

# --- Guide desktop adapter -------------------------------------------------
like($desktop, qr/^use IO::Socket::UNIX \(\);/m, 'the Guide reader can use the Unix socket');
like($desktop, qr/^sub resolve_compositor_socket \{/m, 'it resolves the compositor socket');
like($desktop, qr/^sub compositor_request \{/m, 'and sends one command');
like($desktop, qr/^sub parse_compositor_windows \{/m, 'and maps the IPC list to window rows');
like($desktop, qr/my \$kind = .*'page'.*'native'/,
	'including page-window content surfaces');
like($desktop, qr/\$is_page \? "page-snapshot \$wid \$ppm" : "snapshot \$wid \$ppm"/,
	'and captures a page surface with page-snapshot');
like($desktop, qr/return "page-focus \$id"/,
	'and focuses it with page-focus');
like($desktop, qr/^sub live_compositor_windows \{/m, 'with a windows backend');
like($desktop, qr/^sub live_compositor_window_info \{/m, 'and a focused-window backend');
like($desktop, qr/my \$snap = compositor_request\(/,
	'--read snapshots the focused window over the IPC socket');
like($desktop, qr/tesseract, \$ppm, 'stdout', '--psm', '11', 'tsv'/,
	'and OCRs the snapshot');
unlike($desktop, qr/does not expose window capture yet/,
	'and no longer reports capture as pending');
like($desktop, qr/^sub do_act_compositor \{/m, 'and compositor window actions');
like($desktop, qr/return 'jawnos' if !length\(\$want\) && length resolve_compositor_socket\(\);/,
	'auto picks the compositor when its socket exists');
my $selftest = qx{cd "$root" && perl scripts/desktop_x11.pl --selftest 2>&1};
is($? >> 8, 0, 'desktop_x11.pl --selftest passes') or diag($selftest);
like($selftest, qr/"ok":1/, 'and reports ok');

# --- compile checks --------------------------------------------------------
my $cc = $ENV{'CC'} || '';
if (!length $cc) {
	my $found = `command -v cc 2>/dev/null`;
	chomp $found;
	$cc = length $found ? $found : 'gcc';
}
my $wayland_ok = system('pkg-config --exists wayland-server 2>/dev/null') == 0;
SKIP: {
	skip 'wayland-server development files not installed', 2 unless $wayland_ok;
	my $tmp = tempdir(CLEANUP => 1);
	my $cflags = `pkg-config --cflags wayland-server 2>/dev/null`;
	chomp $cflags;
	my $out = `cd "$root" && $cc -std=c11 -Wall -Wextra -Werror -I "$compositor" $cflags -c "$compositor/ipc.c" -o "$tmp/ipc.o" 2>&1`;
	is($? >> 8, 0, 'ipc.c compiles cleanly') or diag($out);
	ok(-f "$tmp/ipc.o", 'and produces an object file');
}

my $wlroots_ok = system('pkg-config --exists wlroots-0.20 2>/dev/null') == 0;
SKIP: {
	skip 'wlroots-0.20 development files not installed', 2 unless $wlroots_ok;
	my $tmp = tempdir(CLEANUP => 1);
	my $out = `cd "$root" && sh desktop/compositor/build.sh "$tmp/jawnos-compositor" 2>&1`;
	is($? >> 8, 0, 'build.sh compiles the compositor with IPC') or diag($out);
	ok(-x "$tmp/jawnos-compositor", 'and produces the executable');
}

done_testing();

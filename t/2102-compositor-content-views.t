# tests-for: desktop/jawnos_desktop/content_views.py desktop/tests/test_content_views.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/compositor_ipc.py desktop/compositor/wm.h desktop/compositor/wm.c desktop/compositor/main.c desktop/compositor/ipc.c desktop/compositor/wm_test.c scripts/desktop_x11.pl lib/JawnOS/Controller/manager_misc4.pm templates/layouts/manager.html.ep public/css/universal.css public/js/manager/manager.js public/js/manager/windows/01_storage.js public/js/manager/websocket.js public/js/manager/taskbar/03_page_windows.js docs/jawnos-compositor-handoff.md docs/compositor-backed-engine.md docs/desktop-wayland.md desktop/compositor/README.md
# covers:    the compositor content-view half of slice 3: legacy Manager views
#            produced as one solo page per page-window row, bound by the xdg
#            title prefix, with occlusion reporting and hidden/occluded views
#            unmapped; the pure planner, solo Manager mode and Qt shell wiring.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $planner = read_file("$root/desktop/jawnos_desktop/content_views.py");
my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
my $client = read_file("$root/desktop/jawnos_desktop/compositor_ipc.py");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
my $layout = read_file("$root/templates/layouts/manager.html.ep");
my $css = read_file("$root/public/css/universal.css");
my $manager_js = read_file("$root/public/js/manager/manager.js");
my $storage_js = read_file("$root/public/js/manager/windows/01_storage.js");
my $ws_js = read_file("$root/public/js/manager/websocket.js");
my $page_js = read_file("$root/public/js/manager/taskbar/03_page_windows.js");
my $fit_js = read_file("$root/public/js/manager/windows/02_fit.js");
my $wm_c = read_file("$root/desktop/compositor/wm.c");
my $main_c = read_file("$root/desktop/compositor/main.c");
my $ipc_c = read_file("$root/desktop/compositor/ipc.c");
my $python = $ENV{'PYTHON'} || 'python3';

subtest 'content view planner unit tests pass' => sub {
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_content_views.py' 2>&1};
	is($? >> 8, 0, 'test_content_views.py passes') or diag($out);
	unlike($out, qr/FAILED|ERROR/, 'and has no failures');
};

like($planner, qr{^def solo_url\(manager_base, row\):}m,
	'the planner builds a solo-view URL per row');
like($planner, qr{^def row_stamp\(row\):}m,
	'and the row timestamp from its id or stamp field');
like($page_js, qr/stamp: String\(el\.attr\('timestamp'\) \|\| ''\)/,
	'the page snapshot carries the element timestamp');
like($planner, qr{^def surface_title\(row\):}m,
	'and the legacy binding title');
like($planner, qr{^def should_show\(row\):}m,
	'and decides visibility from visible/occluded');
like($planner, qr{^def plan\(rows, existing_ids\):}m,
	'and plans open/update/close');
like($planner, qr{browser_tab_id.*solo_}, 'solo views get their own tab id');
like($planner, qr{occluded}, 'occluded rows are not shown');

like($qt, qr{content_views}, 'qt_shell imports the content-view planner');
like($qt, qr{def content_views_enabled\(}, 'it enables content views on the compositor session');
like($qt, qr{compositor_ipc\.supports_page_surfaces\(\)},
	'only against a compositor that binds page surfaces');
like($qt, qr{def _content_view_open\(row\)}, 'it opens a solo Manager view per row');
like($qt, qr{content_views\.solo_url\(}, 'using the planner URL');
like($qt, qr{solo\.setWindowTitle\(content_views\.surface_title\(row\)\)},
	'and the title prefix that binds the surface');
like($qt, qr{window\.jawnos_solo_view = 1;},
	'marking the solo page before document scripts run');
like($qt, qr{def content_views_refresh\(}, 'it refreshes visibility from the compositor');
like($qt, qr{def _content_view_title\(entry, row\):}, 'and keeps each solo view title in step with its row');
like($qt, qr{_content_view_title\(entry, row\)}, 'on page-window updates');
like($qt, qr{_content_view_title\(entry, comp\)}, 'and on compositor refreshes');
like($qt, qr{_content_view_show\(entry, content_views\.should_show\(comp\)\)},
	'hiding occluded or hidden views');
like($qt, qr{window\.jawnosHostSurfaceSet},
	'and hiding the coordinator DOM window while the surface is bound');
like($qt, qr{content_views_sync\(merged},
	'the page_windows bridge action drives content_views_sync with merged rows');
like($qt, qr{content_views\.merge_rows\(\*sources\)},
	'and merges self-reported solo rows before reporting');
like($qt, qr{content_views\.self_report_js\(\)},
	'solo views receive the self-report marker');
like($qt, qr{native_coordinator\.page_retirable\(},
	'and the coordinator page retires once the views cover the rows');
like($page_js, qr/JawnDesktop\.hostSoloView/, 'the page accepts the solo self-report marker');

like($client, qr{def supports_page_surfaces\(},
	'the IPC client exposes the page_surfaces capability');
like($ipc_c, qr{\\"page_surfaces\\":true}, 'the compositor advertises it in status');
like($ipc_c, qr{\\"occluded\\":%s}, 'and occluded in both row kinds');
like($wm_c, qr{^bool jw_page_surface_title_id\(}m,
	'the model parses the title binding prefix');
like($wm_c, qr{\.occluded = false,}, 'and marks occluded stack rows');
like($main_c, qr{jw_page_surface_title_id\(toplevel->xdg_toplevel->title,},
	'the compositor adopts the title binding');
like($main_c, qr{\trestack_windows\(server\);\n\tif \(toplevel->xdg_toplevel != NULL\) \{\n\t\twlr_xdg_toplevel_set_activated},
	'focus restacks by the reported row order instead of raising blindly');

like($controller, qr{my \$solo_view = }, 'the Manager route accepts solo mode');
like($controller, qr{\$solo_view \? \('', ''\) : &website_preloader\(\$c\)},
	'and skips the normal page preload for it');
like($controller, qr{solo_view => \$solo_view}, 'and stashes the solo config');
like($layout, qr{var jawnos_solo_view = }, 'the layout knows it is a solo view');
like($css, qr{^html\.host_native_coordinator #taskbar, body\.host_native_coordinator #taskbar \{$}m, 'the native coordinator handoff withdraws the Qt taskbar');
like($layout, qr{'solo_view'}, 'and puts solo_view on the body');
like($layout, qr{appWindowOpener\(jawnos_solo_app, timestamp, solo_v\)},
	'the solo page opens its one window through the normal opener');
like($css, qr{^body\.solo_view \{ overflow: hidden !important; \}$}m,
	'solo chrome hides the desk');
like($css, qr{^\.wind\.host_surface_window \{ visibility: hidden !important; \}$}m,
	'and a surface-bound coordinator window stops painting');
like($manager_js, qr{if \(!window\.jawnos_solo_view\) \{ windowRetriever\(\); \}},
	'a solo view restores no saved windows');
like($storage_js, qr{if \(window\.jawnos_solo_view\) \{ return; \}},
	'and its retriever is inert');
like($storage_js, qr/!window\.jawnos_solo_view && typeof jawnosWorkspaceRosterSync/,
	'and it does not push the desk roster');
like($ws_js, qr{!window\.jawnos_solo_view &&}, 'and its heartbeat ships no window blob');
like($page_js, qr/res\.actions/, 'the page applies queued surface control actions');
like($fit_js, qr/^function jawnosPageWindowAction\(id, action\) \{/m,
	'through the coordinator DOM window-action helper');
like($fit_js, qr/do_this === 'close'.*closeWindow\(ts\)/s,
	'closing the matching DOM window');
like($fit_js, qr/do_this === 'minimize'.*windowMinimizer\(ts/s,
	'minimizing it');
like($fit_js, qr/do_this === 'fullscreen'.*windowFullViewportEnter\(win\)/s,
	'and toggling its full viewport');
like($page_js, qr{window\.jawnosHostSurfaceSet = jawnosHostSurfaceSet;},
	'the coordinator exposes the surface-hide hook');
like($page_js, qr{terminal_id: String\(el\.attr\('data-terminal-id'\)},
	'and reports multi-window instance identity');

done_testing();

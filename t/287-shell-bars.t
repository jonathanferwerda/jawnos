# tests-for: public/js/manager/shell_layout.js public/js/manager/shell_workspaces.js public/js/manager/taskbar.js public/js/manager/taskbar_panel.js public/js/manager/taskbar_edit.js public/js/manager/taskbar_edit/01_window_events.js public/js/manager/keyboard.js public/js/manager/windows.js public/js/manager/windows/00_store.js public/js/manager/windows/01_storage.js public/js/manager/windows/03_stack.js public/css/manager.css templates/manager.html.ep templates/pseudonyms.html.ep templates/layouts/manager.html.ep lib/JawnOS/Manager/Core1_tables_hooks.pm lib/JawnOS/Routes/manager_misc13.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Controller/manager_misc4.pm public/icons/workspaces.svg perl/help/topics_features.pl public/js/manager/websocket/01_message_handler.js
# suite: slots 2
# covers:    More than one workspace, taskbar and dock. A bar added in edit mode
#            takes the next free edge; every bar can be dragged by the grip on
#            its left side to an edge (locked) or into the open (floating), and
#            the layout is kept in the shell_layout misc setting.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $shell = read_file("$root/public/js/manager/shell_layout.js");
my $edit = read_file("$root/public/js/manager/taskbar_edit.js");
my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
my $dock = read_file("$root/public/js/manager/keyboard.js");
my $taskbar = read_file("$root/public/js/manager/taskbar.js");
my $panel = read_file("$root/public/js/manager/taskbar_panel.js");
my $css = read_file("$root/public/css/manager.css");
my $page = read_file("$root/templates/manager.html.ep");
my $pseudonyms = read_file("$root/templates/pseudonyms.html.ep");
my $layout = read_file("$root/templates/layouts/manager.html.ep");
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
my $routes13 = read_file("$root/lib/JawnOS/Routes/manager_misc13.pm");
my $ctrl13 = read_file("$root/lib/JawnOS/Controller/manager_misc13.pm");
my $ctrl4 = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
my $ws_handler = read_file("$root/public/js/manager/websocket/01_message_handler.js");

# --- the state: workspaces, each with its own bars --------------------------
like($shell, qr/var jawnosShell = \{/, 'the shell layer has its own state');
like($shell, qr/function jawnosShellLayout\(\)/, 'the layout has one reader');
like($shell, qr/function jawnosShellSeed\(\)/, 'a first load seeds one workspace');
like($shell, qr/workspaces: \[\s*\{ id: 'ws-main', name: 'Main', bars: \[taskbar, dock\] \}/s,
	'with the page\'s own taskbar and dock');
like($shell, qr/function jawnosShellWorkspaceAdd\(kind, extra\)/, 'a workspace can be added');
like($shell, qr/function jawnosShellWorkspaceSet\(id\)/, 'and switched');
like($shell, qr/function jawnosShellWorkspaceRows\(context\)/, 'the menus list the workspaces');
like($shell, qr/act="shell_ws"/, 'with a row per workspace');
like($shell, qr/act="shell_ws_add"/, 'and an Add workspace row');
like($shell, qr/var jawnosShellMaxWorkspaces = 7;/, 'the switcher offers seven workspaces at most');
like($shell, qr/layout\.workspaces\.length >= jawnosShellMaxWorkspaces/, 'the cap is enforced when one is added');
like($shell, qr/function jawnosShellWorkspaceRemove\(id\)/, 'a workspace beyond the first can be removed');
like($shell, qr/act="shell_ws_remove"/, 'and the menu offers it');
like($shell, qr/jawnosTaskbarSave\('shell_layout'/, 'the layout is written as shell_layout');
like($layout, qr/shell_layout: <%== \$bar->\{'shell_layout_json'\} %>/,
	'and seeded into the page as JSON');

# --- add a taskbar from the taskbar menu, add a dock from the dock menu -----
like($edit, qr/if \(editing\) \{\s*context\.append\('<div class="taskbar_context_selection" act="shell_add_bar" kind="taskbar">' \+ jawnosT\('Add taskbar'\)/s,
	'Add taskbar is offered in edit mode');
like($edit, qr/act="shell_remove_bar"/, 'an added bar can be removed');
like($dock, qr/if \(jawnosDockEditing\(\)\) \{\s*context\.append\('<div class="taskbar_context_selection" act="shell_add_bar" kind="dock">'/s,
	'Add dock is offered in Edit dock');
like($dock, qr/jawnosDockText\('dock\.add_dock', 'Add dock'\)/, 'and named on screen');
like($events, qr/act == 'shell_add_bar'/, 'the press adds the bar kind it names');
like($events, qr/jawnosShellBarAdd\(\$\(this\)\.attr\('kind'\) \|\| 'taskbar'\)/, 'through the shell');
like($events, qr/act == 'shell_ws_remove'/, 'the menu\'s remove row is handled');
like($events, qr/jawnosShellWorkspaceRemove\(ws\.id\)/, 'and removes the desk in front');
like($shell, qr/function jawnosShellBarAdd\(kind\)/, 'the shell adds a bar');
like($shell, qr/function jawnosShellFreeEdge\(workspace, kind\)/, 'on the next free edge');
like($shell, qr/var edges = kind == 'taskbar' \? \['bottom', 'top'\] : jawnosShellEdges;/,
	'a taskbar looks for a horizontal edge only');
like($shell, qr/function jawnosShellBarRemove\(id\)/, 'and removes an added one');

# --- the drag handle, on the left side, in edit mode only -------------------
like($shell, qr/function jawnosShellHandleEnsure\(el\)/, 'every bar gets a grip');
like($shell, qr/class="jawnos_bar_handle"/, 'the grip is a handle');
like($shell, qr/function jawnosShellDragStart\(x, y, handle\)/, 'the grip starts a drag');
like($shell, qr/function jawnosShellDragMove\(x, y\)/, 'follows the pointer');
like($shell, qr/function jawnosShellDragEnd\(\)/, 'and settles on release');
like($shell, qr/function jawnosShellSnapEdge\(x, y, kind, el\)/, 'the pointer can snap to an edge');
like($shell, qr/jawnosBars\.taskbar = 'floating';/, 'a legacy side-pinned taskbar is rescued to a float');
like($shell, qr/jawnosTaskbarSave\('taskbar_position', 'floating'\)/, 'and the legacy setting is corrected');
like($shell, qr/if \(kind != 'taskbar'\) \{.*?near\.left = x;/s,
	'a taskbar only takes a top or bottom edge');
like($shell, qr/near\.bottom = h - rect\.bottom;/, 'a dock is judged by its own box');
like($shell, qr/function jawnosShellSnapFor\(kind, x, y, el\)/, 'a drag asks where it would land');
like($shell, qr/align = 'left'/, 'a dock near the left of its edge snaps left');
like($shell, qr/align = 'right'/, 'near the right it snaps right');
like($shell, qr/align = 'center'/, 'near the centre it snaps centre');
like($shell, qr/else \{ edge = null; \}/, 'between the anchors the dock stays free');
like($shell, qr/function jawnosShellSnapShow\(edge, align\)/, 'the edge and its anchor are previewed');
like($shell, qr/if \(drag\.edge\) \{/, 'a drop near an edge locks the bar there');
like($shell, qr/desc\.mode = 'floating';/, 'an open drop floats it');
like($css, qr/\.jawnos_bar_handle\s*\{[^}]*position: absolute/s, 'the grip sits on the bar');
like($css, qr/left: 3px;/, 'on its left side');
like($css, qr/\.jawnos_taskbar\.taskbar_edit > \.jawnos_bar_handle,/, 'a taskbar grip shows in edit mode');
like($css, qr/\.jawnos_dock\.dock_edit > \.jawnos_bar_handle/, 'and a dock grip in Edit dock');
like($css, qr/\.jawnos_dock:not\(#pseudonym_home\)\[position="bottom"\]\[align="left"\]/,
	'an added dock can sit at the left of its edge');
like($css, qr/\.jawnos_dock:not\(#pseudonym_home\)\[position="bottom"\]\[align="right"\]/,
	'or at its right');
like($shell, qr/desc\.align = \(drag\.edge == 'top' \|\| drag\.edge == 'bottom'\)/,
	'a dock keeps the anchor the drop chose');
like($shell, qr/found\.bar\.align = found\.bar\.align \|\| 'center'/, 'a dock position defaults its anchor to centre');
unlike($edit, qr/\['top', 'bottom', 'left', 'right', 'hidden'\]/, 'a taskbar menu offers no side edge');
like($css, qr/\.jawnos_snap_preview\.on\s*\{\s*display: block/, 'the snap preview is drawn');

# --- an edge bar and a floating bar are placed differently ------------------
like($shell, qr/function jawnosShellPlace\(el, desc\)/, 'a bar has one placement function');
like($shell, qr/el\.attr\('position', 'floating'\)/, 'a floating bar carries the floating position');
like($shell, qr/el\.attr\('position', edge\);/, 'an edge bar carries its edge');
like($css, qr/#taskbar\[position="left"\], \.jawnos_taskbar\[position="left"\]/,
	'a taskbar can take a side edge');
like($css, qr/#taskbar\[position="floating"\], \.jawnos_taskbar\[position="floating"\]/,
	'a floating taskbar keeps a box');
like($css, qr/\.jawnos_dock:not\(#pseudonym_home\)\[position="bottom"\]/,
	'an added dock is centred on its edge');
like($css, qr/\.jawnos_dock:not\(#pseudonym_home\)\[position="left"\]/,
	'and stacks on a side edge');

# --- the added bars carry the desk's live content ---------------------------
like($shell, qr/function jawnosShellTaskbarSync\(\)/, 'added taskbars are kept current');
like($shell, qr/taskbarDisplayer\(windows\)/, 'each reads the same open windows');
like($shell, qr/clone\(true\)/, 'and copies the pins and widgets with their handlers');
like($shell, qr/data-role="icons"/, 'an added taskbar carries the start and lock slot');
like($shell, qr/start_menu_toggle_copy/, 'and copies the start button');
like($shell, qr/lock_session_copy/, 'and the lock');
like($taskbar, qr/start_menu_toggle_copy:visible/, 'the menu hangs from the visible start button');
like($css, qr/\.start_menu_toggle_copy\.start/, 'the copied start button keeps its frame');
like($shell, qr/function jawnosShellDockSync\(\)/, 'added docks are kept current');
like($shell, qr/row\.html\(source\.html\(\)\)/, 'from the first dock\'s faces');
like($shell, qr/row\.find\('\[id\]'\)\.removeAttr\('id'\)/, 'without repeating its ids');
like($events, qr/jawnosShellTaskbarSync\(\)/, 'the window displayer feeds the extra bars');
like($dock, qr/jawnosShellDockSync\(\)/, 'the dock renderer feeds the extra docks');
like($taskbar, qr/typeof jawnosShellApply == 'function'/, 'the legacy bar layout ends with the shell');
like($taskbar, qr/jawnosBars\.dock == 'floating'/, 'a floating dock reserves no window space');

# --- each workspace owns its windows and its piles --------------------------
my $windows = read_file("$root/public/js/manager/windows.js");
my $storage = read_file("$root/public/js/manager/windows/01_storage.js");
my $store = read_file("$root/public/js/manager/windows/00_store.js");
my $stack = read_file("$root/public/js/manager/windows/03_stack.js");
my $space = read_file("$root/public/js/manager/shell_workspaces.js");
# --- the switcher's close is on its sticky head and leaves with it
like($space, qr/\$\(['"]<button[^>]*class="taskbar_panel_close"/, 'the switcher has a corner close');
like($space, qr/\.appendTo\(top\);/, 'the close lives on the sticky head, not the scrolling body');
unlike($space, qr/\.appendTo\(document\.body\);/, 'so closing the panel cannot leave it floating on the desk');
like($panel, qr/function jawnosTaskbarPanelClose\(\) \{\s*\$\(['"]\.taskbar_panel_close['"]\)\.remove\(\);/, 'every panel close takes the corner close with it');
like($space, qr/function jawnosWorkspaceWidgetPanelRebuild\(\) \{[\s\S]*?panel\.hasClass\(['"]open['"]\)[\s\S]*?jawnosWorkspaceWidgetPanelBuild\(panel\)/,
	'a rebuild after the panel closed leaves no stray close');
like($css, qr/\.taskbar_panel_close\s*\{[^}]*position:\s*absolute/s, 'the close sits in the panel head');
like($css, qr/\.taskbar_panel_top\s*\{[^}]*position:\s*sticky/s, 'the head stays on screen while the panel body scrolls');
like($css, qr/\.taskbar_panel_close\s*\{[^}]*z-index:\s*5/s, 'above the panel head content');
like($css, qr/\.taskbar_panel\s*\{[^}]*z-index:\s*40002/s, 'and the panel above the bars');
like($space, qr/function jawnosWorkspaceApplyWindows/, 'switching lays out the windows of the desk it reaches');
like($space, qr/function jawnosWorkspaceWindowApplyOne/, 'a window is laid back on its desk');
like($space, qr/function jawnosWorkspaceWindowHere/, 'the window list asks which desk a window is on');
like($space, qr/classList|hasClass\('jawnos_ws_away'\)/, 'a switch hides with its own class, not a minimise');
like($space, qr/ws_visible/, 'a manually minimised window keeps its own state');
like($space, qr/function jawnosWorkspaceStackDefault/, 'each desk gets its own default pile');
like($windows, qr/jawnosWorkspaceWindowStack\(win\)/, 'the tiler asks the desk for the pile');
like($windows, qr/jawnosWorkspaceWindowNew\(\$\('#/, 'a new window is tagged before it is tiled');
like($windows, qr/\(p\.stack \|\| windowTiledDefaultStack\) !== stack/, 'a reserved slot is counted in its own desk\'s pile');
like($shell, qr/win\.attr\('workspace', keep\)/, 'removing a desk hands its windows to the first');
like($storage, qr/workspace: \(typeof jawnosWorkspaceActiveId/, 'the saved window record carries its desk');
like($storage, qr/ws_visible:/, 'and the state its own minimise left it in');
like($space, qr/function jawnosWorkspaceWindowRestore/, 'a restored window takes its desk back');
like($storage, qr/jawnosWorkspaceWindowRestore\(window, v\)/, 'and the openers call it');
like($storage, qr/function windowRetriever\(saved\)/, 'a room can hand its own windows to the retriever');
like($dock, qr/jawnosWorkspaceWindowHere/, 'the dock lists only this desk\'s windows');

# --- a new desk keeps the bar places, and a window can stand on several desks
like($shell, qr/function jawnosShellWorkspaceCloneBars\(source\)/, 'a new desk clones the bars of the desk in front');
like($shell, qr/bars: jawnosShellWorkspaceCloneBars\(jawnosShellActiveWorkspace\(\)\)/, 'so its taskbars and docks open where they were');
like($shell, qr/var active = jawnosShellActiveWorkspace\(\);[\s\S]*?var foundActive = null;/s,
	'the desk in front owns a bar id another desk also names');
# The primary ids are the page's own pair, whichever desk names them. A house
# layout can name them on two desks and normalize can only leave one flagged,
# so placement must go by the id; reading the flag let the active desk's
# non-primary descriptor wipe the dock's finder geometry (and its tuck).
like($shell, qr/function jawnosShellBarIsPrimary\(id\) \{\s*if \(!id\) \{ return false; \}[\s\S]{0,400}id == jawnosShellPrimaryId\('taskbar'\) \|\| id == jawnosShellPrimaryId\('dock'\)/s,
	'the page\'s own bar ids are primary even when the desk in front holds the other descriptor');
like($shell, qr/if \(jawnosShellBarIsPrimary\(desc\.id\) && mode == 'edge'\)/,
	'the first pair keeps the finder and tuck geometry on its edge');
unlike($shell, qr/if \(desc\.primary && mode == 'edge'\)/,
	'a descriptor flag another desk can hold no longer decides it');
like($shell, qr/if \(jawnosShellBarIsPrimary\(found\.bar\.id\)\) \{\s*var key = found\.bar\.kind == 'taskbar'/s,
	'a position change on the first pair still writes the misc setting');
like($shell, qr/if \(!found \|\| jawnosShellBarIsPrimary\(found\.bar\.id\)\) \{ return; \}/,
	'the page\'s own pair cannot be removed as an added bar');
like($shell, qr/if \(jawnosShellBarIsPrimary\(desc\.id\)\) \{\s*var key = desc\.kind == 'taskbar'/s,
	'a drag of the first pair writes the misc setting too');
like($shell, qr/jawnosShellWorkspaceCloneBars\(jawnosShellSeed\(\)\.workspaces\[0\]\)/,
	'a new desk inherits the misc taskbar and dock when the desk in front has none');
like($shell, qr/if \(!ws\.bars\.length\) \{\s*ws\.bars = jawnosShellWorkspaceCloneBars\(jawnosShellSeed\(\)\.workspaces\[0\]\);/, 'a bare desk takes the seed pair, not an empty glass');
like($shell, qr/var taskbar_edge = jawnosShellLegacyEdge\('taskbar'\);[\s\S]*?var dock_edge = jawnosShellLegacyEdge\('dock'\);/, 'the seed follows the misc taskbar and dock edges');
like($shell, qr/mode: bar\.mode == 'floating' \? 'floating' : 'edge'/, 'an edge stays an edge');
like($shell, qr/copy\.align = bar\.align \|\| 'center'/, 'a dock keeps its anchor');
like($shell, qr/typeof bar\[key\] == 'number'/, 'a floating box keeps its place and size');
like($space, qr/function jawnosWorkspaceWindowIds\(win\)/, 'a window reads back the desks that show it');
like($space, qr/function jawnosWorkspaceWindowOn\(win, id\)/, 'where it stands is a membership, not one id');
like($space, qr/jawnosWorkspaceWindowOn\(win, jawnosWorkspaceActiveId\(\)\)/, 'the desk in front asks the same');
like($space, qr/function jawnosWorkspaceWindowShow\(win, id, on\)/, 'the window menu can add or drop a desk');
like($space, qr/windowTiledLeave\(win, true\)/, 'a window on several desks floats free of their piles');
like($space, qr/removeAttr\('workspaces'\)/, 'moving it to a desktop leaves that one only');
like($events, qr/act="win_ws_show"/, 'the window menu ticks the window on each desk');
like($events, qr/jawnosWorkspaceWindowOn\(wind, desk\)/, 'each desk is ticked where the window shows');
like($storage, qr/workspaces: \(shown_on && shown_on\.length > 1\)/, 'the saved record keeps the set of desks');
like($storage, qr/var storage_key = app \+ '\|' \+ instance \+ '\|' \+ storage_desk;/, 'several windows of one app are saved apart');
like($storage, qr/window_id: \$\(v\)\.attr\('data-window-id'\)/, 'with the instance that names it');
like($windows, qr/function jawnosWindowRestoreKey\(app, v\)/, 'a restore record waits under its instance too');
like($windows, qr/windowTiledRestore\[restore_key\]/, 'the tiler consumes the same key');
like($storage, qr/restore_key = \(typeof jawnosWindowRestoreKey/, 'a restored window hands its record under that key');
like($storage, qr/instance_apps\[key\]/, 'a plain record left by an older build is not restored twice');
like($stack, qr/var desk_key = app \+ '\|' \+ instance \+ '\|' \+ close_desk;/, 'closing one of several windows drops its own record (unless parked, below)');
like($store, qr/jawnosWindowRestoreKey\(app, v\)/, 'the stored shell is found under the instance key too');
like($shell, qr/jawnosWorkspaceWindowIds\(win\)/, 'removing a desk drops it from a window set');

# --- the desks are the house's, the desk in front is this machine's ---------
like($shell, qr/function jawnosShellHouse\(\)/,
	'the house keeps one copy of the workspaces');
like($shell, qr/function jawnosShellHouseSave\(\)/,
	'and the shell can save it');
like($shell, qr/delete house\.active;/,
	'the desk in front is left out of the shared copy');
like($shell, qr/jawnosTaskbarSave\('workspace_house', text, 'all'\)/,
	'which is written as workspace_house for the whole house');
like($shell, qr/function jawnosShellLayout\(\) \{[\s\S]*?var house = jawnosShellHouse\(\)[\s\S]*?house\.workspaces\.length/,
	'the layout prefers the house\'s desks');
like($shell, qr/jawnos_bar_settings\.house_workspace/,
	'which are read from the workspace_house setting');
like($shell, qr/var local = jawnosShellLocalHost\(\);/,
	'a new desk computes the host once');
like($shell, qr/host: local\.sig,/,
	'and records the machine that hosts it');
like($shell, qr/x = Math\.min\(Math\.max\(0, x\), Math\.max\(0, vw - w\)\)/,
	'a floating bar is clamped to the viewport');
like($edit, qr/function jawnosTaskbarSave\(setting, value, device_scope\)[\s\S]*?device: device_scope \|\|/,
	'the save takes a device scope and writes to it');
like($layout, qr/house_workspace: <%== \$bar_house_workspace %>/,
	'the page embeds the house workspaces from the per-desk helper');
like($layout, qr/machine_hostname: <%== \$bar->\{'machine_hostname_json'\} %>/,
	'and this machine\'s name for a desk\'s host_name');

# --- a desk's host owns its roster; a mirrored desk is another machine's ----
like($space, qr/function jawnosWorkspaceSignatorial\(\)/,
	'the roster layer knows this machine\'s signatorial');
like($space, qr/function jawnosWorkspaceHostOnline\(host\)/,
	'and whether a desk\'s host is online');
like($space, qr/function jawnosWorkspaceDeskRemote\(ws\)/,
	'a desk hosted by another online machine is remote');
like($space, qr/function jawnosWorkspaceRoster\(deskId\)/,
	'a desk\'s open windows are named as a roster');
like($space, qr/function jawnosWorkspaceRosterSync\(\)/,
	'a roster change is queued');
like($space, qr/function jawnosWorkspaceRosterPush\(\)/,
	'every machine pushes its own desk roster');
like($space, qr{/manager/shell/workspace_roster},
	'to the per-machine roster route');
like($space, qr/desk: desk_id,[\s\S]*?signatorial: sig,[\s\S]*?host_name: name,[\s\S]*?windows: windows/s,
	'with the desk, machine and its windows');
like($space, qr/jawnosWorkspaceRosterSent\[desk_id\] === key/,
	'deduped per desk');
unlike($space, qr/function jawnosWorkspaceRosterPush\(\) \{(?:(?!\n\}).)*?ws\.host = sig/s,
	'and it does not claim the desk');
unlike($space, qr/function jawnosWorkspaceRosterPush\(\) \{(?:(?!\n\}).)*?ws\.windows = roster/s,
	'and it does not overwrite the desk\'s legacy roster');
like($space, qr/function jawnosWorkspaceDeskAdopt\(ws\)/,
	'an unclaimed or abandoned desk can be taken over');
like($space, qr/function jawnosWorkspaceDeskEnter\(ws\)/,
	'entering a desk mirrors it or takes it over');
like($space, qr/function jawnosWorkspaceHostResume\(\)/,
	'a host with no saved windows resumes its own desk');
like($space, qr/function jawnosWorkspaceHouseRefresh\(\)/,
	'and reads the house row again for another machine\'s desk');
like($space, qr/function jawnosWorkspaceRemoteRoster\(\)/,
	'the bar asks for the active remote desk\'s roster');

# --- the roster is semantic: the app and its instance, never the pixel ------
like($space, qr/key: app \+ '\|' \+ \(terminal_id \|\| window_id \|\| ''\)/,
	'a roster key names the app and its instance');
like($space, qr/app: app,/,
	'the roster names the app');
like($space, qr/terminal_id: terminal_id,/,
	'and the terminal instance');
like($space, qr/window_id: window_id,/,
	'and the window instance');
like($space, qr/visible: win\.hasClass\('jawnos_ws_away'\)/,
	'with the state a minimise left it in');
like($space, qr/size: \(win\.attr\('view'\) == 'max'/,
	'and whether it was maximised');
like($space, qr/var entry = \{[^}]*?key: app[^}]*?app: app,[^}]*?terminal_id: terminal_id,[^}]*?window_id: window_id,[^}]*?title: [^}]*?visible:[^}]*?size:/,
	'the whole roster record is key, app, instance, title, state and size');
unlike($space, qr/var entry = \{[^}]*?\b(?:x|y|w|h): /,
	'and it carries no window pixel');

# --- the host writes one desk; the client reads the house row ----------------
like($space, qr/workspace_desk/, 'a desk is written to its own route');
like($space, qr/expected_host/, 'and a takeover names the host it is replacing');
like($space, qr!\$\.getJSON\('/manager/shell/workspace_house'!,
	'and the house row is read back');
like($space, qr/function jawnosWorkspaceDeskEnter\(ws\) \{[\s\S]*?if \(jawnosWorkspaceDeskRemote\(ws\)\) \{[\s\S]*?return;[\s\S]*?\}[\s\S]*?jawnosWorkspaceDeskAdopt\(ws\);/,
	'a remote desk is mirrored, never adopted as this machine\'s own');

# --- the switcher pools a remote machine's windows ----------------------------
like($space, qr/function jawnosWorkspaceRemotePool\(\)/,
	'the switcher asks for the remote desks and their rosters');
like($space, qr/rosters: rosters/,
	'and pools every machine\'s roster for a desk');
like($space, qr/signatorial: rsig,/,
	'each roster names its machine');
like($space, qr/windows: \$\.isArray\(r\.windows\) \? r\.windows : \[\]/,
	'with that machine\'s windows');
like($space, qr/online: rsig \? jawnosWorkspaceHostOnline\(rsig\) : false/,
	'and its own liveness');
like($space, qr/machine: machine/,
	'and the house machine record a press opens');
like($space, qr/else if \(\$\.isArray\(ws\.windows\) && ws\.windows\.length\)/,
	'a legacy desk falls back to its host\'s roster');
like($space, qr/Remote windows/,
	'and draws them as a pool, not on the bar');
unlike($windows, qr/'remote:' \+ \(w\.key \|\| w\.app\)/,
	'the bar no longer paints a remote roster as tiles');
like($space, qr/data-remote-roster/,
	'each machine\'s window is a row in its own sub-group');
like($space, qr/icon: icon,/,
	'and carries the window\'s own themed icon');
like($space, qr/jawnosRemoteManagerOpen\(uuid, manager\)/,
	'a press opens the window on its machine');
like($space, qr/jawnosWorkspaceDeskRehost\(group\.desk, jawnosWorkspaceSignatorial\(\), name\)/,
	'Host here gives the desk to this machine');
like($space, qr/data-remote-host-here/,
	'and offers it on a desk another machine hosts');
like($space, qr/jawnosWorkspaceDeskRehost\(group\.desk, '', group\.desk\.host_name \|\| ''\)/,
	'Release clears the host so another machine can claim it');
like($space, qr/data-remote-release/,
	'and is offered wherever a desk has a host');
like($space, qr/function jawnosWorkspaceDeskRehost\(ws, host, name\)/,
	'one action writes the new host');
like($space, qr/delete desk\.windows;[\s\S]*?delete desk\.rosters;/,
	'without sending either roster');
like($space, qr/offline/,
	'and an offline host is marked unavailable');
like($css, qr/\.taskbar_panel_icon/, 'the pool row styles its icon');

# --- a cached roster is stale, not missing; a push and Forget are live -------
like($space, qr/jawnos_workspace_rosters/, 'the roster cache is kept in localStorage');
like($space, qr/var jawnosWorkspaceRosterTTL = 15 \* 60 \* 1000;/, 'with a fifteen-minute TTL');
like($space, qr/function jawnosWorkspaceRosterCacheRead/, 'the cache is read best effort');
like($space, qr/function jawnosWorkspaceRosterCacheMerge/, 'fresh house rosters are merged into it');
like($space, qr/desks: \{\}/, 'per machine the cache keeps a map of desks');
like($space, qr/entry\.desks\[String\(desk\.id\)\] = \$\.isArray\(r\.windows\)/,
	'each desk names that machine\'s windows');
like($space, qr/entry\.at = at;/, 'each fresh roster stamps its age');
like($space, qr/jawnosWorkspaceRosterCacheMerge\(house\.workspaces\);/, 'every house refresh merges the fresh rosters');
like($space, qr/jawnosWorkspaceRosterCacheMerge\(jawnosShellLayout\(\)\.workspaces\);/, 'and the embedded house seeds it at load');
like($space, qr/function jawnosWorkspaceRosterPushReceived/, 'a live roster push has its own handler');
like($space, qr/window\.jawnosWorkspaceRosterPushReceived = jawnosWorkspaceRosterPushReceived;/,
	'exposed for the websocket dispatcher');
like($ws_handler, qr/data\['type'\] === 'workspace_roster' && typeof window\.jawnosWorkspaceRosterPushReceived === 'function'/,
	'the websocket dispatches a workspace roster push');
like($ws_handler, qr/window\.jawnosWorkspaceRosterPushReceived\(data\);/, 'to that handler');
like($space, qr/jawnosWorkspaceRosterCacheSet\(sig, desk, data\.name, windows\)/, 'a push writes its cache entry');
like($space, qr/jawnosWorkspaceRosterCacheDrop\(sig, desk\);/, 'a removed push deletes its cache entry');
like($space, qr/cached: true,/, 'a cached-only roster is marked cached');
like($space, qr/stale: row_stale/, 'and stale when its age is past the TTL');
like($space, qr/now - entry\.at\) > jawnosWorkspaceRosterTTL/, 'the TTL decides staleness');
like($space, qr/if \(stale && \(!jawnosWorkspaceStaleRefreshAt/, 'a stale cache asks for one background refresh');
like($space, qr/roster\.stale.*jawnosT\('stale'\)/s, 'a stale row says so');
like($space, qr/roster\.cached.*jawnosT\('cached'\)/s, 'and a cached row says so');
like($space, qr/data-remote-forget/, 'each machine roster offers Forget');
like($space, qr/jawnosWorkspaceRosterForget\(/, 'which runs one forget action');
like($space, qr/windows: '\[\]',\s*remove: 1/s, 'tombstoning only that roster');
like($space, qr/jawnosWorkspaceRosterCacheForget\(sig\);/, 'and dropping that machine\'s cache');
like($space, qr/'#taskbar_workspaces_panel \[data-remote-forget\]'/, 'the Forget button is handled');
unlike($space, qr/function jawnosWorkspaceRosterForget\(sig, desk, name\) \{(?:(?!\n\}).)*?jawnosWorkspaceDeskRemove/s,
	'Forget never removes the desk');


# --- the saved windows refresh the roster; the house save pushes each desk --
like($storage, qr/if \(!window\.jawnos_solo_view && typeof jawnosWorkspaceRosterSync == 'function'\) \{ jawnosWorkspaceRosterSync\(\); \}/,
	'a window change refreshes the desk roster (not from a solo view)');
like($shell, qr/function jawnosShellHouseSave\(\) \{[\s\S]*?delete desk\.windows;[\s\S]*?delete desk\.rosters;[\s\S]*?jawnosWorkspaceDeskPush\(desk, false\);/,
	'the house save writes each desk without either roster');
like($shell, qr/jawnosWorkspaceDeskEnter\(found\);/,
	'switching to a desk enters it');
like($shell, qr/jawnosWorkspaceDeskRemove\(id\);/,
	'removing a desk drops it from the house');

# --- each machine owns its first desk; a remote desk is in addition ----------
like($shell, qr/Each machine owns its first desk/,
	'with no chosen desk the front desk is this machine\'s own, not the house\'s first');
like($shell, qr/local_layout && local_layout\.active && local_layout\.active_pick/,
	'an explicit desk pick is remembered and stays in front');
like($shell, qr/layout\.active_pick = 1;/,
	'switching a desk records the pick');
like($shell, qr/String\(ws\.host \|\| ''\) == own_sig/,
	'and an unpicked open prefers the desk this machine hosts');
like($space, qr/function jawnosWorkspaceOwnRosterWindows\(ws\)/,
	'and this machine\'s own roster for a desk is named');
like($space, qr/function jawnosWorkspaceDeskMirror\(ws\)/,
	'a remote-hosted desk can be mirrored here on an explicit press');
like($space, qr/data-remote-mirror/, 'the Remote pool offers Mirror windows here');
like($space, qr/jawnosWorkspaceDeskMirror\(group\.desk\);/,
	'in addition to our own desks, without claiming the desk');
unlike($space, qr/function jawnosWorkspaceDeskEnter\(ws\) \{[\s\S]*?jawnosWorkspaceDeskMirror\(ws\);[\s\S]*?\n\}/,
	'entering a remote desk never mirrors its windows by itself');
like($space, qr/function jawnosWorkspaceDeskMirrorClose\(ws\)/,
	'and Stop mirroring closes the guest copies');
like($space, qr/data-remote-unmirror/, 'which the Remote pool offers while guest copies are open');
like($space, qr/guest: guest \? 1 : 0/,
	'as guest copies, marked so they are never saved or rostered as ours');
like($space, qr/if \(win\.attr\('data-ws-guest'\) === 'yes'\) \{ return; \}/,
	'and the roster skips a guest copy');
like($storage, qr/if \(\$\(v\)\.attr\('data-ws-guest'\) === 'yes'\) \{ return; \}/,
	'and the saved windows skip a guest copy too');
unlike($space, qr/function jawnosWorkspaceHouseRefresh\(\) \{[\s\S]*?wid\.indexOf\('window_'\) === 0/s,
	'another machine claiming a desk never closes this machine\'s windows on it');

# --- a reload pulls this machine\'s windows from the desk it was on ----------
like($storage, qr/browser_tab_id: sessionStorage\.getItem\('browser_tab_id'\) \|\| '',[\s\S]*?user_agent: navigator\.userAgent/,
	'the tab restore names its tab and user agent, so the server can match it');
like($storage, qr/jawnosWorkspaceOwnRosterRetriever\(\);/,
	'with no saved tab set the reload rebuilds from this machine\'s own rosters');
like($space, qr/function jawnosWorkspaceOwnRosterRetriever\(\)/,
	'from its own roster on every desk');
like($space, qr/function jawnosWorkspaceRosterStorage\(\)/,
	'keyed by app, instance and desk, so each desk keeps its own windows');

# --- a desk nobody is looking at is parked, not running ----------------------
like($space, qr/function jawnosWorkspaceParkAway\(\)/,
	'leaving a desk parks its windows');
like($space, qr/v\.parked = 1;/,
	'their saved records are marked parked');
like($space, qr/closeWindow\(a\.timestamp\)/,
	'and they are closed, so their timers and polls stop spending the machine');
like($space, qr/if \(playing\) \{ return; \}/,
	'a window playing media stays live');
like($space, qr/var guest = win\.attr\('data-ws-guest'\) === 'yes'/,
	'a guest copy parks even when its player was running');
like($space, qr/this\.autoplay = false; this\.pause\(\);/,
	'and a guest copy keeps its media paused');
like($shell, qr/jawnosWorkspaceParkAway\(\)/,
	'switching desks parks the desk just left');
like($storage, qr/if \(!v\.parked && !jawnosWindowRecordLive\(v, i\)\)/,
	'a parked record survives the saver\'s pruning until its desk returns');
like($storage, qr/if \(v\.parked && typeof jawnosWorkspaceActiveId == 'function'/,
	'a reload restores only the desk in front, not every parked desk');
like($space, qr/function jawnosWorkspaceDeskRestoreStored\(ws\)/,
	'entering a parked desk reopens its saved records');
like($space, qr/delete copy\.parked;/,
	'unmarked as it comes back');
like($stack, qr/if \(!desk_parked\) \{ delete open_windows\[desk_key\]; \}/,
	'and the close teardown keeps a parked window\'s record instead of deleting it');
like($space, qr/var own = jawnosWorkspaceOwnRosterWindows\(ws\);[\s\S]*?jawnosWorkspaceDeskOpenWindows\(ws, own, false\);/,
	'entering a desk whose records were lost reopens this machine\'s own roster');
like($ctrl4, qr/if \(defined \$browser_tab_id && length \$browser_tab_id\)/,
	'the tab restore matches a named tab id instead of `= NULL`');
like($ctrl4, qr/\$returner->\{\$ws->\{'app'\}\} = \$ws;\s*last;/,
	'and takes the newest saved tab set, not the oldest');

# --- the machine list names the signatorial a desk host is matched by --------
like($ctrl13, qr/sub action_45302 \{[\s\S]*?signatorial => \(\$rm->\{'signatorial'\} \|\| ''\),/,
	'the machine response carries the signatorial a desk host is matched by');

# --- the switcher widget ----------------------------------------------------
like($edit, qr/workspaces: \{ hint: 'Workspaces'/, 'Workspaces is a taskbar widget');
like($edit, qr/w == 'workspaces'/, 'and builds its slot glyph');
like($space, qr/function jawnosWorkspaceWidgetPanelBuild/, 'it opens a panel of desks');
like($space, qr/data-workspace-add/, 'with an Add workspace row');
like($space, qr/data-workspace-remove/, 'and a Remove this workspace row');
like($space, qr{/manager/shell/rooms}, 'the panel reads the console rooms');
like($space, qr{/manager/shell/machines}, 'and the house machines');
like($space, qr/function jawnosWorkspaceRoomEnter/, 'a room becomes a desk with its windows restored');
like($space, qr{/manager/past_life_recall}, 'through the console\'s own recall route');
like($space, qr/function jawnosWorkspaceMachineDesk/, 'a machine becomes a desk');
like($space, qr/jawnosRemoteManagerOpen\(machine\.uuid/, 'that opens the peer\'s live Manager');
like($space, qr/data-room-index/, 'the saved rooms are rows');
like($space, qr/data-machine-index/, 'and so are the machines');

# --- a window moves to another desk from its own menu ----------------------
like($events, qr/act="win_ws"/, 'a window can be sent to another desktop');
like($events, qr/jawnosWorkspaceWindowMove/, 'through the workspace layer');
like($events, qr/jawnosT\('Desks'\)/, 'the menu has one Desks section');
like($events, qr/jawnosT\('move here'\)/, 'with a small move action on each row');
like($events, qr/ws\.kind != 'peer'/, 'a peer desktop is left out of the list');
like($events, qr/can_move = false/, 'and a desk already holding the same single-window app');
like($space, qr/function jawnosWorkspaceWindowMove/, 'the move re-homes the window');
like($space, qr/windowTiledLeave\(win, free\)/, 'closing the pile it leaves');
like($space, qr/windowTiledInsertAt/, 'and joining the target desktop\'s pile');
like($windows, qr/\.attr\('timestamp', \$\(v\)\.attr\('timestamp'\)/, 'a window tile carries its own stamp');
like($shell, qr/found\.kind == 'peer'.*jawnosRemoteManagerOpen/s, 'choosing a peer desk opens its Manager');
like($core, qr{/js/manager/shell_workspaces\.js}, 'the window side is in the core bundle');
like($routes13, qr{/manager/shell/rooms.*action_45301}s, 'the panel can list the console rooms');
like($routes13, qr{/manager/shell/machines.*action_45302}s, 'and the house machines');
like($ctrl13, qr/sub action_45301/, 'the room list has its action');
like($ctrl13, qr/sub action_45302/, 'and the machine list');
ok(-e "$root/public/icons/workspaces.svg", 'the widget icon exists');
like($css, qr/\.taskbar_widget_workspaces \.taskbar_workspaces_glyph/, 'the glyph is styled');
like($css, qr/\.taskbar_panel button\.taskbar_panel_workspace/, 'and the panel row');

# --- the first bars keep their ids and gain the shell classes ---------------
like($page, qr/id="taskbar" class="theme_surface_soft jawnos_bar jawnos_taskbar"/,
	'the first taskbar keeps its id and wears the shell classes');
like($page, qr/data-role="windows"/, 'its window list has a role');
like($pseudonyms, qr/id="pseudonym_home" class="theme_surface jawnos_bar jawnos_dock"/,
	'the first dock keeps its id and wears the shell classes');
like($pseudonyms, qr/<span id="pseudonym_bar" class="pseudonym_bar">/, 'and its face row has a class');
like($events, qr/on\('contextmenu', '\.jawnos_taskbar'/, 'an added taskbar opens the same menu');
like($dock, qr/on\('contextmenu', '\.jawnos_dock'/, 'an added dock opens the dock menu');
like($dock, qr/on\('contextmenu', '\.pseudonym_bar \.pseudonym'/, 'and so does a copied face');
like($core, qr{/js/manager/shell_layout\.js}, 'the shell layer is in the core bundle');

# --- the desk's top line keeps a revealed bar off the clothesline -----------
# A top taskbar's height has to be on the root before headerHeight is measured;
# the first pass otherwise measures the default 44px bar and hands the desk a
# line a taller bar covers when the pointer calls it out.
like($taskbar, qr/function jawnosTopBarLine\(bar, dock\)/,
	'the top line is one pure measurement');
like($taskbar, qr/headerHeight = jawnosTopBarLine\(jawnosTaskbarEdge\('top'\), jawnosTopDockReach\(\)\)/,
	'the bars apply it from the taskbar edge and the dock\'s box');
ok(index($taskbar, "root.setProperty('--taskbar_h'") < index($taskbar, 'headerHeight = jawnosTopBarLine('),
	'the bar height reaches the CSS before the line is measured');
like($taskbar, qr/function jawnosTopDockReach\(\)[\s\S]{0,600}home\.style\.top/,
	'the dock reach reads the offset it is going to, not a box caught mid-move');
like($taskbar, qr/function jawnosTopBarRedraw\(\)[\s\S]{0,400}graphicalize\(\)/,
	'a moved line redraws the desk instead of sliding the canvas');
like($taskbar, qr/function jawnosTopBarLineApply\(\)[\s\S]{0,500}if \(next === headerHeight\) \{ return 0; \}/,
	'and nothing is repainted when the line has not moved');
like($taskbar, qr/function jawnosDockTopOffset\(\) \{\s*return jawnosTaskbarEdge\('top'\);\s*\}/,
	'the dock hangs from the bar edge, not from the room it reserves');
like($taskbar, qr/new MutationObserver/, 'the dock\'s own tuck and reveal are watched');
like($taskbar, qr/body\.classList\.add\('jawnos_shell_ready'\)/,
	'the bar slide is armed only after the first layout');

like($css, qr/body\.jawnos_shell_ready:not\(\[data-window-effects="off"\]\) #taskbar\[autohide=on\]\s*\{[^}]*transition: transform var\(--jm-bar-time/s,
	'the autohide bar slides at the level\'s own pace');
like($css, qr/body\.jawnos_shell_ready:not\(\[data-window-effects="off"\]\) #pseudonym_home\[position=bottom\]\s*\{[^}]*transition: bottom var\(--jm-bar-time/s,
	'and a bottom dock slides into its tuck, in its own direction');
like($css, qr/body\.jawnos_shell_ready:not\(\[data-window-effects="off"\]\) #pseudonym_home\[position=left\],\s*body\.jawnos_shell_ready:not\(\[data-window-effects="off"\]\) #pseudonym_home\[position=right\]\s*\{[^}]*transition: left var\(--jm-bar-time/s,
	'and a side dock slides at the same pace as its faces');
like($css, qr/body\.jawnos_shell_ready:not\(\[data-window-effects="off"\]\) #pseudonym_home\[position=top\]\s*\{[^}]*transition: top var\(--jm-bar-time/s,
	'a top dock slides on the same beat, now its finder reads the resting edge');
like($css, qr/body\.jawnos_shell_ready:not\(\[data-window-effects="off"\]\) #pseudonym_home\[position=bottom\] #pseudonym_bar \.pseudonym\.bar,[\s\S]{0,180}transition:[^}]*transform var\(--jm-bar-time/s,
	'a row dock\'s faces ride the tuck with their backing');
like($css, qr/\@media \(prefers-reduced-motion: reduce\) \{[\s\S]{0,800}#taskbar\[autohide=on\][\s\S]{0,400}transition: none !important/s,
	'reduced motion takes the bar slide away');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the top-line measurement', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/function jawnosTopBarLine\(bar, dock\) \{[\s\S]*?\n\}/);
if (!m) { console.log('missing helper'); process.exit(2); }
eval(m[0]);
const cases = [
	[[44, 0], 44],      // a top taskbar alone
	[[60, 0], 60],      // a taller bar is not capped at the default
	[[44, 171], 171],   // a revealed top dock reaches further
	[[0, 0], 0],        // no top furniture claims nothing
	[[0, 91], 91],      // a tucked dock keeps its search strip over the desk
	[[44, -10], 44],    // a negative measurement cannot pull the line up
	[[], 0]             // a missing measurement is no claim
];
let bad = 0;
for (const [args, want] of cases) {
	const got = jawnosTopBarLine.apply(null, args);
	if (got !== want) { bad++; console.log('FAIL', JSON.stringify(args), got, '!=', want); }
}
console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/manager/taskbar.js 2>&1`;
	is($? >> 8, 0, 'the line is the deeper of the taskbar and the dock, never negative');
}

SKIP: {
	skip 'node is needed to play the workspace bar seed and clone', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
function grab(name) {
	const re = new RegExp('function ' + name + '\\([^)]*\\) \\{[\\s\\S]*?\\n\\}');
	const m = src.match(re);
	if (!m) { throw new Error('missing ' + name); }
	return m[0];
}
function load() {
	var jawnosBars = { taskbar: 'top', dock: 'bottom' };
	var $ = { each: function (list, fn) { for (var i = 0; i < (list || []).length; i++) { fn(i, list[i]); } } };
	function jawnosShellPrimaryId(kind) { return kind == 'taskbar' ? 'bar-taskbar-main' : 'bar-dock-main'; }
	var n = 0;
	function jawnosShellNewId(kind) { return 'bar-' + kind + '-new-' + (++n); }
	eval(grab('jawnosShellLegacyEdge'));
	eval(grab('jawnosShellSeed'));
	eval(grab('jawnosShellWorkspaceCloneBars'));
	return { seed: jawnosShellSeed, clone: jawnosShellWorkspaceCloneBars };
}
let bad = 0;
function check(ok, name) { if (!ok) { bad++; console.log('FAIL ' + name); } }
try {
	const app = load();
	const seed = app.seed();
	const pair = seed.workspaces[0].bars;
	check(pair.length === 2, 'the seed has the pair');
	check(pair[0].kind === 'taskbar' && pair[0].edge === 'top', 'the taskbar takes the misc top edge');
	check(pair[1].kind === 'dock' && pair[1].edge === 'bottom', 'the dock takes the misc bottom edge');
	const clone = app.clone(seed.workspaces[0]);
	check(clone.length === 2, 'a clone has the pair');
	check(clone[0].kind === 'taskbar' && clone[0].edge === 'top' && !clone[0].primary,
		'its taskbar keeps the edge without the primary flag');
	check(clone[1].kind === 'dock' && clone[1].edge === 'bottom' && clone[1].align === 'center' && !clone[1].primary,
		'its dock keeps the edge and anchor');
	check(clone[0].id !== pair[0].id && clone[1].id !== pair[1].id, 'the pair gets new ids');
	check(app.clone({ bars: [] }).length === 0, 'a bare source hands the add fallback its cue');
}
catch (e) { bad++; console.log('FAIL ' + e.message); }
console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/manager/shell_layout.js 2>&1`;
	is($? >> 8, 0, 'the seed and clone hand a new desk the misc taskbar and dock edges');
}

# --- the help topic is in the on-screen words -------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'taskbar'};
ok($topic, 'the taskbar topic exists');
my $body = join(' ', @{ $topic->{body} || [] });
like($body, qr/Add taskbar/, 'the topic names Add taskbar');
like($body, qr/workspaces/, 'and the workspaces');
like($body, qr/grip on its left side/, 'and the grip');
like($body, qr/It can lock to the top or bottom edge/, 'the taskbar only takes a horizontal edge');
like($body, qr/taskbar stays horizontal/, 'and stays horizontal when it floats');
like($body, qr/floating/, 'and the floating state');
my $dock_topic = $help::topic{'dock'};
my $dock_body = join(' ', @{ $dock_topic->{body} || [] });
like($dock_body, qr/Add dock/, 'the dock topic names Add dock');
like($dock_body, qr/snaps to that edge\'s left, centre or right/, 'and the dock\'s edge anchors');
like($dock_body, qr/floating box/, 'and its floating box');

# --- each desk may hold its own copy of a single-window app ------------------
my $share_host = read_file("$root/public/js/manager/window_share_host.js");
like($windows, qr/var windowTiledOpenDesk = \{\};/, 'a render names the desk it is for');
like($windows, qr/windowTiledOpenDesk\[open_stamp\]/, 'windowMaker reads the desk it is for');
like($windows, qr/== open_desk/, 'and refreshes only that desk\'s copy');
like($windows, qr/jawnosWorkspaceWindowNew\(\$\('#' \+ window_id\), open_desk\)/, 'a new copy is tagged with its desk');
like($windows, qr/jawnosWorkspaceWindowOn\(this, here\)/, 'a press raises only the copy on this desk');
like($windows, qr/node\.attr\('workspace'\) \|\| ''/, 'the pile identity carries the desk');
like($storage, qr/windowTiledOpenDesk\[String\(timestamp\)\] = open_desk/, 'the opener names its desk before the render');
like($storage, qr/var storage_desk =/, 'and the saved record is keyed by it');
unlike($storage, qr/jawnosShellWorkspaceSet\(there\)/, 'a press no longer walks to another desk');

# --- a shared window can be beamed live -------------------------------------
like($share_host, qr/jawnosWindowShareFor/, 'the host reports the share a window offers');
like($space, qr/entry\.share_url = share\.url/, 'the roster carries the live-view invite');
like($windows, qr/data-remote-share-url/, 'a guest tile carries the invite');
like($windows, qr/jawnosRemoteManagerWindow\(remote_share/, 'and opens the live picture');
like($events, qr/act == 'win_share'/, 'the window menu offers Share live');
like($events, qr/jawnosWindowShareHost\(sharewin/, 'which starts the capture from the press');
like($core, qr{/js/manager/window_share_host\.js}, 'the host capture is in the core bundle');

done_testing();

# tests-for: public/js/manager/shell_workspaces.js public/js/manager/taskbar_edit/01_window_events.js public/css/manager.css perl/help/topics_features.pl
# covers:    The Workspaces panel's four tabs, the state a live rebuild keeps,
#            the status read and its fallback, the semantic mini-map, the
#            window menu's one Desks section, and a remote tile's own menu.
#            The panel is read, not scrolled: a desk row carries a thumbnail,
#            the window names, counts and health, and remote machines stay
#            folded until opened.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $space = read_file("$root/public/js/manager/shell_workspaces.js");
my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
my $css = read_file("$root/public/css/manager.css");
my $help = read_file("$root/perl/help/topics_features.pl");

# --- the panel's information architecture ----------------------------------
like($space, qr/function jawnosWorkspacePanelTabs\(\)/, 'the panel has one tab strip');
like($space, qr/\['desks', 'Desks', 'Workspaces'\]/, 'Desks is a tab');
like($space, qr/\['remote', 'Remote', 'Remote windows'\]/, 'Remote is a tab, still named for the pool');
like($space, qr/\['saved', 'Saved', 'Saved rooms'\]/, 'Saved is a tab');
like($space, qr/\['machines', 'Machines', 'Machines'\]/, 'Machines is a tab');
like($space, qr/data-ws-tab/, 'each tab names the panel it opens');
like($space, qr/jawnosWorkspaceUiState = \{[\s\S]*?tab: 'desks'/, 'the panel opens on Desks');
like($space, qr/jawnosWorkspaceUiState\.tab = tab;/, 'a tab press is kept outside the build');
like($space, qr/jawnosWorkspaceUiState\.expanded\[key\]/, 'an opened machine group is kept too');
like($space, qr/jawnosWorkspaceUiState\.expanded\[key \+ ':all'\]/, 'and so is Show all');
like($space, qr/var scroll = panel\.scrollTop\(\);[\s\S]*?jawnosWorkspaceWidgetPanelBuild\(panel\);[\s\S]*?panel\.scrollTop\(scroll\);/,
	'a rebuild keeps the scroll position');
like($space, qr/jawnosWorkspaceRosterScheduleRebuild\(\);/, 'a roster push schedules a coalesced panel rebuild instead of building at once');
like($space, qr/var jawnosWorkspaceRosterRebuildTimer = null;/, 'the coalesce timer is module state');
like($space, qr/clearTimeout\(jawnosWorkspaceRosterRebuildTimer\)/, 'a further push cancels the pending rebuild so a burst renders once');
like($space, qr/setTimeout\(function \(\) \{[\s\S]*?jawnosWorkspaceWidgetPanelRebuild\(\);[\s\S]*?\}, 60\);/, 'the burst settles into one guarded panel rebuild');
like($space, qr/function jawnosWorkspacePanelHead\(/, 'the active desk heads the panel');
like($space, qr/taskbar_panel_close/, 'the corner close stays');
like($css, qr/\.taskbar_panel_top\s*\{[^}]*position: sticky/s, 'the head and tabs stick while the body scrolls');
like($css, qr/\.taskbar_panel_tabs\s*\{[^}]*display: flex/s, 'the tab strip sits inside the sticky head');
like($css, qr/#taskbar_workspaces_panel\s*\{\s*width: 420px/, 'the panel gets a desktop width');
like($css, qr/\.taskbar_panel button\.taskbar_panel_tab\[aria-selected="true"\]/, 'the selected tab is painted');

# --- the Desks tab ----------------------------------------------------------
like($space, qr/function jawnosWorkspacePanelDeskRow\(/, 'a desk is one row');
like($space, qr/function jawnosWorkspaceDeskSummary\(/, 'the row has a window summary');
like($space, qr/jawnosT\('windows'\)/, 'it counts the windows');
like($space, qr/jawnosT\('minimized'\)/, 'and the minimised ones');
like($space, qr/var rosters = \(desk && desk\.rosters\) \|\| \[\];/, 'a desk summary reads the machine rosters');
like($space, qr/if \(rosters\.length\) \{[\s\S]*?else \{ list = \(desk && desk\.windows\) \|\| \[\]; \}/,
	'and uses the legacy windows only when no roster exists');
like($space, qr/function jawnosWorkspaceRosterClear\(\)/, 'clearing the desk writes empty rosters');
like($space, qr/jawnosWorkspaceRosterPushReceived\(\{ desk: ws\.id, signatorial: sig, name: name, windows: \[\] \}\)/,
	'and clears this machine\'s rosters in memory at once');
like($space, qr/function jawnosWorkspaceDeskWindowList\(desk\)/, 'a desk lists its windows by name');
like($space, qr/taskbar_desk_windows/, 'the desk row shows the window names');
like($space, qr/\.attr\('title', label\)/, 'with the full list in its title');
like($css, qr/\.taskbar_desk_windows\s*\{[^}]*font-size: 10px/s, 'the window names are a compact line');
like($help, qr/windows by name/, 'the help topic names the window list');
like($space, qr/function jawnosWorkspaceRosterStale\(roster\)/, 'a roster ages into stale');
like($space, qr/jawnosWorkspaceRosterRefreshMs = 5 \* 60 \* 1000/, 'a live page refreshes its roster every five minutes');
like($space, qr/jawnosWorkspaceRosterSentAt\[desk_id\]/, 'the push remembers when it last wrote');
like($space, qr/if \(jawnosWorkspaceRosterStale\(roster\)\) \{ return; \}/, 'a stale roster is skipped in the desk summary and mini-map');
like($space, qr/var row_stale = jawnosWorkspaceRosterStale\(r\);/, 'the Remote pool marks a stale roster stale');
like($help, qr/A machine roster that has not been reported for fifteen minutes is stale/, 'the help topic explains stale rosters');
like($space, qr/function jawnosWorkspaceHealthText\(/, 'the host has a health line');
like($space, qr/jawnosT\('CPU'\)[\s\S]{0,200}jawnosT\('RAM'\)[\s\S]{0,200}jawnosT\('battery'\)/,
	'with CPU, RAM and battery in that order');
like($space, qr/cpu_scope[\s\S]{0,220}\(JawnOS\)/,
	'a JawnOS-only CPU reading names whose figure it is');
like($space, qr/cpu_hot[\s\S]{0,200}cpu >= 85 && cpu_hot/,
	'a JawnOS-only reading cannot mark the whole machine hot');
like($space, qr/function jawnosWorkspaceMachineStatus\(/, 'the host is matched to its machine reading');
like($space, qr/jawnosWorkspaceMachineStatus\(desk\.host/, 'a desk asks for its host\'s health');
like($space, qr/jawnosWorkspaceHostOnline\(host\) \? '1' : '0'/, 'the row carries the host\'s online dot');
like($space, qr/data-workspace-add/, 'Add workspace stays');
like($space, qr/data-workspace-remove/, 'Remove this workspace stays');

# --- the Remote tab ---------------------------------------------------------
like($space, qr/function jawnosWorkspacePanelRemote\(/, 'the remote pool has a tab');
like($space, qr/data-remote-toggle/, 'a machine group folds');
like($space, qr/aria-expanded/, 'and says whether it is open');
like($space, qr/Math\.min\(6, list\.length\)/, 'a group shows six windows first');
like($space, qr/jawnosT\('Show all'\)/, 'with a Show all action');
like($space, qr/data-remote-showall/, 'that opens the rest');
like($space, qr/jawnosT\('online'\) : jawnosT\('offline'\)/, 'the machine header names its liveness');
like($space, qr/roster\.stale.*jawnosT\('stale'\)/s, 'a stale roster says so');
like($space, qr/roster\.cached.*jawnosT\('cached'\)/s, 'and a cached one says so');
like($space, qr/data-remote-host-here/, 'Host here stays');
like($space, qr/data-remote-release/, 'Release this desk stays');
like($space, qr/data-remote-forget/, 'Forget stays');
like($space, qr/data-remote-index.*data-remote-roster.*data-remote-window/s, 'a window row keeps its pool identity');
like($space, qr/jawnosT\('No remote windows'\)/, 'an empty pool says so');

# --- Saved and Machines -----------------------------------------------------
like($space, qr/function jawnosWorkspacePanelSaved\(/, 'the Saved tab has its own list');
like($space, qr/jawnosWorkspaceAgo\(room\.timestamp\)/, 'a room shows its age');
like($space, qr/function jawnosWorkspacePanelMachines\(/, 'the Machines tab has its own list');
like($space, qr/jawnosT\('Open Manager'\)/, 'a machine offers Open Manager');
like($space, qr/data-machine-index/, 'and keeps its press handler');
like($space, qr/jawnosWorkspaceAgo\(machine\.seen\)/, 'a machine shows when it was last seen');
like($space, qr/jawnosT\('this machine'\)/, 'this machine has a row of its own');

# --- the status read, its polling and its fallback -------------------------
like($space, qr{/manager/shell/workspace_status}, 'the panel reads the status route');
like($space, qr/function jawnosWorkspaceStatusLoad\(/, 'through one loader');
like($space, qr/function jawnosWorkspaceStatusMerge\(/, 'whose answer is merged into the state');
like($space, qr/status\.machines/, 'the machines come from the status');
like($space, qr/status\.rooms/, 'and so do the rooms');
like($space, qr/status\.local/, 'and this machine\'s own reading');
like($space, qr/\}, 10000\);/, 'the panel polls every ten seconds');
like($space, qr/document\.hidden/, 'but never while the page is hidden');
like($space, qr/clearInterval\(jawnosWorkspaceUiState\.poll\)/, 'and stops its poll');
like($space, qr/jawnosTaskbarPanelIsOpen\('taskbar_workspaces_panel'\)/, 'when the panel is no longer open');
like($space, qr/\.fail\(function \(\) \{[\s\S]{0,400}status_fallback = true/, 'a missing route is a fallback, not an error');
like($space, qr{/manager/shell/workspace_house}, 'the fallback keeps the house desk read');
like($space, qr{/manager/shell/rooms}, 'and the rooms read');
like($space, qr{/manager/shell/machines}, 'and the machines read');

# --- the mini-map -----------------------------------------------------------
like($space, qr/function jawnosWorkspaceMiniMap\(desk, opts\)/, 'a desk gets a mini-map');
like($space, qr/workspace_minimap/, 'built from DOM elements');
like($space, qr/getBoundingClientRect\(\)/, 'the local desk scales the real rectangles');
like($space, qr/workspace_minimap_strip/, 'minimised windows fall to a bottom strip');
like($space, qr/workspace_minimap_grid/, 'a remote desk is a grid of its roster');
like($space, qr/workspace_minimap_count/, 'a remote grid carries its count');
like($space, qr/jawnosWorkspacePrivateWindow\(win\)/, 'a private window is skipped');
like($space, qr/function jawnosWorkspaceMachinesMerge/, 'the status health and machines identity merge by signatorial');
like($space, qr/jawnosWorkspaceMachinesMerge\(machines\)/, 'the status read merges into the machines list');
like($space, qr/String\(m\.signatorial\) == String\(me\)/, 'the peer list leaves this machine to its own row');
like($space, qr/attr\('data-private'\) == 'yes'/, 'the private window attribute is read');
like($space, qr/getAttribute\('data-private-mode'\) == 'yes'/, 'private mode is skipped');
like($space, qr/getAttribute\('data-private-place'\) == 'yes'/, 'and a private place too');
unlike($space, qr/<canvas/, 'the thumbnail is never a canvas');
like($css, qr/\.workspace_minimap\s*\{[^}]*width: 120px;[^}]*height: 68px;/s, 'the thumbnail is 120x68');
like($css, qr/\.workspace_minimap_tile\.is-front/, 'the active window is outlined');
like($css, qr/\.taskbar_panel_chip\.hot/, 'a hot health chip is marked');

# --- the window menu --------------------------------------------------------
like($events, qr/function jawnosWindowContextBuild\(/, 'the window menu is built in one place');
like($events, qr/taskbar_context_summary/, 'the menu opens with a summary');
like($events, qr/on_desks\.join/, 'that names the desks the window is on');
like($events, qr/jawnosT\('sharing live'\)/, 'and says when it is shared live');
like($events, qr/jawnosT\('Desks'\)/, 'the menu has one Desks section');
unlike($events, qr/Move to desktop/, 'the old move list is gone');
unlike($events, qr/Show on desktops/, 'the old show list is gone');
like($events, qr/act="win_ws_show"/, 'the tick rows toggle the shown desks');
like($events, qr/act="win_ws"/, 'the move rows keep their handler');
like($events, qr/jawnosT\('move here'\)/, 'a row carries its small move action');
like($events, qr/can_move = false/, 'a single-window app still avoids a desk that holds it');
like($events, qr/jawnosT\('More'\)/, 'rare rows are under More');
like($events, qr/act="win_more"/, 'which opens them in place');
like($events, qr/taskbar_context_more/, 'the rare rows are a folded group');
like($events, qr/row\('win_share', 'Share live'\)/, 'Share live is kept');
like($events, qr/row\('pin_app'/, 'and the pin');

# --- a remote tile's own menu ----------------------------------------------
like($events, qr/function jawnosRemoteTileMenu\(/, 'a remote tile has its own menu');
like($events, qr/function jawnosRemoteTileRoster\(/, 'and can match itself to a roster');
like($events, qr/hasClass\('remote_window_toggle'\)/, 'the remote tile is recognised');
like($events, qr/jawnosT\('Open live view'\)/, 'it offers the live view');
like($events, qr/jawnosT\('Open Manager'\)/, 'and Open Manager');
like($events, qr/jawnosT\('Forget roster'\)/, 'and Forget roster when the identity is there');
like($events, qr/jawnosWorkspaceRosterForget\(/, 'through the roster forget function');
like($events, qr/data-share/, 'the live row carries its share url');
like($events, qr/act == 'remote_live'/, 'the live row is handled');
like($events, qr/act == 'remote_manager'/, 'the Manager row is handled');
like($events, qr/act == 'remote_forget'/, 'and the forget row');

# --- the styles -------------------------------------------------------------
like($css, qr/\.taskbar_context\s*\{[^}]*font-size: 13px/s, 'the window menu reads at 13px');
like($css, qr/\.taskbar_context_selection\s*\{[^}]*padding: 6px 10px/s, 'its rows have menu padding');
like($css, qr/\@media \(hover: none\), \(max-width: 700px\)/, 'a phone gets its own row size');
like($css, qr/min-height: 44px/, 'with a 44px touch target');
like($css, qr/\.taskbar_remote_group\[hidden\]/, 'a folded remote group takes no room');

# --- the help topic speaks the same words ----------------------------------
like($help, qr/four tabs: Desks, Remote, Saved and Machines/, 'the taskbar topic names the tabs');
like($help, qr/under Desks, tick every desktop/, 'and the window menu\'s one desk list');
like($help, qr/move here row/, 'including the small move action');
like($help, qr/Mirror windows here/, 'the topic names the explicit mirror action');
like($help, qr/Stop mirroring/, 'and the way to put the guest copies away');
like($space, qr/data-remote-mirror/, 'the Remote pool offers Mirror windows here');
like($space, qr/data-remote-unmirror/, 'and Stop mirroring while guest copies are open');
like($space, qr/\[data-remote-mirror\]/, 'the mirror button is handled');
like($space, qr/\[data-remote-unmirror\]/, 'and the stop button');

done_testing();

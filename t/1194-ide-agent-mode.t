# tests-for: templates/ide.html.ep templates/apps/ide_agent.html.ep public/js/manager/ide_agent.js public/js/manager/ide_land.js public/js/manager/coding.js public/js/manager/coding/02_panels.js lib/JawnOS/Manager/Part24.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Manager/Core1_tables_hooks.pm perl/help/topics_apps.pl
# covers:    the IDE's agent mode - the ide.mode setting, the mode route, the
#           Files/Agent switch, the conversation rail and the inline coding chat
#           that reuses the existing codingChat* run renderers.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return $body // '';
}

# --- ide_opener reads the setting and passes the mode ------------------------
my $part24 = source('lib/JawnOS/Manager/Part24.pm');
my $opener = sub_body($part24, 'ide_opener');
like($opener, qr/\$settings->\{'mode'\}/, 'ide_opener reads the mode setting');
like($opener, qr/eq 'agent'/, 'agent is an accepted non-default mode');
like($opener, qr/eq 'claims'/, 'claims is an accepted non-default mode');
like($opener, qr/eq 'land'/, 'a legacy land setting is still recognised');
like($opener, qr/\$initial_panel = \(\$saved_mode eq 'land'\) \? 'land' : ''/, 'legacy land opens Claims on the Land subpill');
like($opener, qr/setting_setter[^\n]*'mode', value => 'claims'/, 'and the legacy setting is migrated to claims');
like($opener, qr/intelligence_claim_board/, 'claims mode reads the shared claim board');
like($opener, qr/intelligence_claim_board\(live\s*=>\s*1,\s*prefer_cache\s*=>\s*1\)/, 'claims mode first paint prefers the relayed cached board');
like($opener, qr/mode\s*=>\s*\$mode/, 'the template is handed the mode');

# --- the mode route ----------------------------------------------------------
my $controller = source('lib/JawnOS/Controller/manager_misc9.pm');
my $action = sub_body($controller, 'action_30891');
like($action, qr/setting_setter/, 'the action saves the mode');
like($action, qr/app => 'ide', setting => 'mode'/, 'it saves ide.mode');
like($action, qr/\$mode eq 'files' \|\| \$mode eq 'agent' \|\| \$mode eq 'claims'/, 'files, agent and claims are the top-level modes');
like($action, qr/\$mode = 'claims' if \$mode eq 'land'/, 'a legacy land request maps to claims');
like($action, qr/mode must be files, agent or claims/, 'the closed-set error names the three modes');
like($action, qr/ok => 1, mode => \$mode/, 'it answers with the saved mode');

require JawnOS::Routes::manager_misc9;
my $routes = [ JawnOS::Routes::manager_misc9::routes() ];
my ($mode_route) = grep { ($_->[2] // '') eq '/manager/ide/mode' } @$routes;
ok($mode_route, 'the mode route is registered');
is($mode_route->[1], 'post', 'the mode route is a POST');
is($mode_route->[3], 'action_30891', 'the mode route names its action');
is($mode_route->[0], 30891, 'the mode route keeps its unique id');

my ($vote_route) = grep { ($_->[2] // '') eq '/manager/ide/claims/vote' } @$routes;
ok($vote_route, 'the job vote route is registered');
is($vote_route->[1], 'post', 'the vote route is a POST');
is($vote_route->[3], 'action_30892', 'the vote route names its action');
is($vote_route->[0], 30892, 'the vote route keeps its unique id');
my ($del_route) = grep { ($_->[2] // '') eq '/manager/ide/claims/delete' } @$routes;
ok($del_route, 'the job delete route is registered');
is($del_route->[1], 'post', 'the delete route is a POST');
is($del_route->[3], 'action_30893', 'the delete route names its action');
is($del_route->[0], 30893, 'the delete route keeps its unique id');
my $vote_action = sub_body($controller, 'action_30892');
like($vote_action, qr/intelligence_claim_job_vote/, 'the vote action saves through the domain');
like($vote_action, qr/vote eq 'up' \|\| \$vote eq 'down'/, 'the vote is a closed set');
my $del_action = sub_body($controller, 'action_30893');
like($del_action, qr/intelligence_claim_job_delete/, 'the delete action removes through the domain');
like($del_action, qr/removed =>/, 'the delete answer names every removed job');

# --- the IDE lazy chunk names the new script, after coding.js ----------------
my $core = source('lib/JawnOS/Manager/Core1_tables_hooks.pm');
my ($bundle_block) = $core =~ /our \@manager_bundle_files = qw\((.*?)\);/s;
like($bundle_block // '', qr{/js/manager/ide_agent\.js}, 'the new script is in the bundle entry list');
my ($apps_block) = $core =~ /our %manager_app_scripts = \((.*?)\n\);/s;
my ($ide_row) = ($apps_block // '') =~ /ide\s*=>\s*\[qw\(([^)]*)\)\]/;
like($ide_row // '', qr{/js/manager/ide_agent\.js}, 'the IDE chunk loads ide_agent.js');
ok(index($ide_row // '', '/js/manager/ide_agent.js') > index($ide_row // '', '/js/manager/ide_code.js'),
	'ide_agent.js comes after the editor parts');
like($ide_row // '', qr{/js/manager/ide_land\.js}, 'the IDE chunk loads ide_land.js');
ok(index($ide_row // '', '/js/manager/ide_land.js') > index($ide_row // '', '/js/manager/ide_agent.js'),
	'ide_land.js comes after ide_agent.js');
my $coding_core = source('lib/JawnOS/Manager/Core1_tables_hooks.pm');
like($coding_core, qr{/js/manager/coding\.js}, 'coding.js stays in the core bundle, so its renderers are already there');

# --- the template's switch and its two surfaces ------------------------------
my $ide = source('templates/ide.html.ep');
like($ide, qr/data-mode="files"/, 'the switch has a Files button');
like($ide, qr/data-mode="agent"/, 'the switch has an Agent button');
like($ide, qr/data-mode="claims"/, 'the switch has a Claims button');
unlike($ide, qr/data-mode="land"/, 'the switch no longer has a separate Land button');
like($ide, qr/id="ide_claims"/, 'claims mode renders a claims pane');
like($ide, qr{include 'apps/intelligence/claim_board'}, 'the claims pane reuses the shared board partial');
like($ide, qr/data-signature=/, 'the pane carries the board signature for a no-flash first poll');
like($ide, qr/\.ide_mode_loading\b/, 'the IDE styles the mode-switch loading pane');
like($ide, qr/\.ide_mode_loading_spinner/, 'the loading pane has a spinner');
like($ide, qr/#ide_navbar\s*\{[^}]*overflow-x:\s*(?:auto|scroll)\s*;/s, 'the navbar row scrolls sideways when the window is too narrow for its buttons');
like($ide, qr/#ide_navbar\s*\{[^}]*overflow-y:\s*hidden\s*;/s, 'the scrolling navbar keeps the vertical axis clipped instead of showing a second bar');
like($ide, qr/ideClaimsBoot/, 'the template boots the claims poll in claims mode');
like($ide, qr/\.claim_progress_project/, 'the Progress project cards are styled');
like($ide, qr/\.claim_progress_bar/, 'the Progress bars are styled');
like($ide, qr/\.claim_progress_children/, 'the nested sub-slice details are styled');
like($ide, qr/\.claim_progress_menu_btn/, 'the job menu button is styled');
like($ide, qr/\.claim_progress_summary/, 'the report summary is styled');
like($ide, qr/\.claim_progress_others/, 'the other jobs list is styled');
like($ide, qr/\.claim_graph_blocked/, 'a blocked slice row is styled');
like($ide, qr/\.claim_graph_ready/, 'a ready slice row is styled');
like($ide, qr/\.claim_graph_node\[data-job-detail\]/, 'a Progress row shows it opens the detail');
like($ide, qr/ide_claim_pills/, 'the claims pane styles the pill row');
like($ide, qr/\.ide_claim_vote/, 'the vote buttons are styled');
like($ide, qr/\.claim_progress_project/, 'the Progress project cards are styled');
like($ide, qr/\.claim_progress_bar > span/, 'the Progress bars are styled');
like($ide, qr/\.claim_progress_children/, 'the nested sub-slice details are styled');
like($ide, qr/\.claim_progress_menu_btn/, 'the job menu button is styled');
like($ide, qr/\.ide_claim_vote/, 'the vote buttons are styled');

# --- Progress report search, status filter and sort --------------------------
my $audit_board = source('templates/apps/intelligence/claim_board.html.ep');
like($audit_board, qr/class="claim_filter_search"/, 'the Progress panel has a job search box');
like($audit_board, qr/data-panel-filter-status="all"/, 'the Progress panel has job status filter buttons');
like($audit_board, qr/data-status-group=/, 'progress rows carry a status group for filtering');
like($audit_board, qr/data-type=/, 'progress rows carry their canonical type labels');
like($audit_board, qr/data-search=/, 'progress rows carry a flattened search blob');
like($audit_board, qr/claim_filter_no_match/, 'the Progress panel has a no-match message');
like($audit_board, qr/key => 'feature'/, 'jobs have a feature type');
like($audit_board, qr/key => 'bug'/, 'jobs have a bug type');
like($audit_board, qr/key => 'vulnerability'/, 'jobs have a vulnerability type');
like($audit_board, qr/data-date=/, 'progress rows carry a created date for sorting');
like($audit_board, qr/data-priority=/, 'progress rows carry a vote-derived priority');
like($audit_board, qr/data-panel-filter-sort="priority"/, 'the Progress panel has a Priority sort');
like($audit_board, qr/data-panel-filter-sort="newest"/, 'the Progress panel has a Newest date sort');
like($audit_board, qr/data-panel-filter-sort="oldest"/, 'the Progress panel has an Oldest date sort');
like($ide, qr/data-ide-mode=/, 'the window carries the current mode');
like($ide, qr/data-ide-folder=/, 'the current folder rides the switch, so the tree is not reset');
like($ide, qr/data-workspace-section="<%= \$ide_mode %>"/, 'the IDE reports its current pill as the roster section');
like($ide, qr/jawnosWorkspaceRosterSync/, 'the template syncs the roster so claim and land relays see the open pill');
like($ide, qr/hint="Files"/, 'the Files control keeps its on-screen word');
like($ide, qr/hint="Agent"/, 'the Agent control keeps its on-screen word');
like($ide, qr/include 'apps\/ide_agent'/, 'agent mode includes the new pane');
like($ide, qr/include 'apps\/coding_chat', mount => 'ide'/, 'files mode still mounts the floating panel');
like($ide, qr/if \(\$ide_mode eq 'files'\)/, 'the floating panel is behind the files-mode branch');
like($ide, qr/if \(\$ide_mode eq 'agent'\)|else \{/, 'agent mode is the other branch');
like($ide, qr/ideAgentBoot/, 'the template boots the rail in agent mode');
like($ide, qr/typeof ideAgentBoot === 'function'/, 'the boot degrades if the chunk is absent');

# --- the agent pane ----------------------------------------------------------
my $agent = source('templates/apps/ide_agent.html.ep');
like($agent, qr/id="coding_chat_ide_agent"/, 'the chat keeps its own id');
like($agent, qr/mount="ide_agent"/, 'the chat names its mount');
like($agent, qr/inline="1"/, 'the chat is marked inline, never floated');
like($agent, qr/class="coding_chat"/, 'the container is the renderers\' coding_chat');
like($agent, qr/coding_chat_log/, 'the renderers\' log is present');
like($agent, qr/coding_chat_input/, 'the renderers\' input is present');
like($agent, qr/coding_chat_send/, 'the renderers\' send control is present');
like($agent, qr/coding_chat_stop/, 'the renderers\' stop control is present');
like($agent, qr/coding_chat_forget/, 'the renderers\' forget control is present');
like($agent, qr/ide_agent_send/, 'the direct send control has its own class');
like($agent, qr/ide_agent_input/, 'the direct input has its own class');
like($agent, qr/ide_agent_stop/, 'the direct stop control has its own class');
like($agent, qr/ide_agent_forget/, 'the direct forget control has its own class');
like($agent, qr/ide_agent_rail/, 'the conversation rail is on the left');
like($agent, qr/ide_agent_rows/, 'the rail has its rows');
like($agent, qr/ide_agent_main/, 'the chat pane is on the right');
like($agent, qr/ide_agent_empty/, 'an empty state is drawn when nothing is selected');
like($ide, qr/ide_agent_host_indicator/, 'the toolbar names the host');
like($ide, qr/ide_agent_host_pick/, 'the toolbar has a machine picker on every pill');
ok(index($ide, '<select class="ide_agent_host_indicator ide_agent_host_pick"') < index($ide, '<span class="ide_mode_switch"'),
	'the machine picker sits beside the mode switch, so Files, Agent and Claims all show it');
like($ide, qr/ideHostPickBoot/, 'the template fills the picker in the non-agent pills too');
like($agent, qr/class="ide_agent_new hover"[^>]*aria-label="New conversation"/, 'the New conversation button keeps its accessible name');
like($agent, qr/<img class="ide_agent_new_icon"[^>]*icon_for\('\/images\/make believe\/add\.png'\)/, 'the New button is the theme icon set add icon');
unlike($agent, qr/>\+ New</, 'the New button carries no text');
like($agent, qr/position:static/, 'the inline panel is not positioned like the floating one');
like($agent, qr/max-width:100%/, 'the panel overrides the floating panel\'s max-width');
unlike($agent, qr/position:absolute;right:10px;bottom:48px/, 'the floating offset is not reused');

# --- the browser -------------------------------------------------------------
my $js = source('public/js/manager/ide_agent.js');
like($js, qr/function ideAgentSelect\b/, 'ideAgentSelect exists');
like($js, qr/function ideAgentSend\b/, 'ideAgentSend exists');
like($js, qr/function ideAgentRefresh\b/, 'the rail refreshes');
like($js, qr/function ideAgentModeSet\b/, 'the mode switch saves through the route');
like($js, qr/function ideModeLoadingPaint\b/, 'a mode switch paints a loading pane at once');
like($js, qr/ide_mode_loading_spinner/, 'the loading pane draws its spinner');
like($js, qr/Loading the claim board/, 'the claims mode has its own loading message');
like($js, qr/ideAgentModeSet\(\$\(this\)\.attr\('data-mode'\), \$\(this\)\.closest\('\.wind'\)\)/, 'the mode button hands its own window to the switch');
like($js, qr/ideModeLoadingClear\(w\)/, 'a refused mode switch clears the loading pane');
like($js, qr{/manager/agents/list}, 'the rail reads the agents list');
like($js, qr{/manager/agents/thread}, 'a selected conversation replays its turns');
like($js, qr{/manager/coding/heal}, 'send goes through the coding run route');
like($js, qr{/manager/coding/cancel}, 'stop goes through the cancel route');
like($js, qr{/manager/coding/forget}, 'forget goes through the forget route');
like($js, qr{/manager/ide/mode}, 'the mode switch posts its own route');
like($js, qr/mode !== 'claims'/, 'the mode switch accepts claims as a mode');
unlike($js, qr/mode !== 'land'/, 'land is no longer a top-level mode');
unlike($js, qr/mode === 'land'/, 'the post-redraw boot wait no longer handles a land mode');
like($js, qr/function ideClaimsBoot/, 'claims mode boots a board poller');
like($js, qr/function ideRosterSectionSync\b/, 'the mode switch keeps the roster section in step');
like($js, qr/ideRosterSectionSync\(mode\)/, 'every pill boots through the roster section sync');
like($js, qr/function ideClaimsPushed/, 'a relayed board nudge refreshes an open claims pane');
like($js, qr{/manager/intelligence/claims}, 'the claims poller reads the shared board route');
like($js, qr/data: \{ sig: \(box\.attr\('data-signature'\) \|\| ''\) \}/, 'the claims poll sends the signature the pane already holds');
like($js, qr/var ideClaimsInterval = 15000;/, 'the claims poll is a slow fallback to the websocket push');
like($js, qr/typeof response\.html !== 'string' \|\| !response\.html/, 'an unchanged answer without HTML leaves the pane alone');
like($js, qr/mode === 'claims'/, 'the post-redraw boot wait handles claims mode');
like($js, qr/function ideClaimsPanelPaint/, 'the claims pane paints the chosen pill');
like($js, qr/ideClaimsPanelNames = \{ claims: 1, progress: 1, teams: 1, land: 1 \}/, 'the panel list includes Progress, Teams and Land');
like($js, qr/landQueueMaybeStart\(w\)/, 'the claims pill paint starts or stops the Land poll');
like($js, qr/landPanel\.detach\(\)/, 'the claims poll preserves the Land panel across swaps');
like($js, qr/function idePanelApplyProgress\b/, 'the Progress panel filters and sorts its cards');
like($js, qr/claim_progress_menu_btn/, 'the visible menu button opens the shared job menu');
like($js, qr/claim_graph_node\[data-job-detail\]/, 'a Progress project or slice opens the job detail on click');
like($js, qr/closest\('\[data-job-detail\]'\)/, 'a click on a nested subjob opens that subjob, not its project root');
like($js, qr/closest\('button, a, input, select, textarea, summary, details'\)/, 'summary toggles and buttons do not open the detail');
like($js, qr/ideClaimsPanelSet/, 'the pill switch remembers the panel');
like($js, qr/\.claim_progress_menu_btn/, 'a visible job menu button is bound');
like($js, qr/ideClaimMenuShow\(r\.left, r\.bottom \+ 2, id/, 'the menu button opens the shared job menu beside the button');
like($js, qr/function ideClaimsCollapsedApply/, 'collapsed project and group state is restored on paint');
like($js, qr/function ideClaimsCollapsedToggle/, 'a collapse toggle is remembered in localStorage');
like($js, qr/ide_claims_collapsed/, 'the collapse map has its own localStorage key');
like($js, qr/\.claim_progress_collapse/, 'the collapse button clicks are bound');
like($js, qr/data-sort-id/, 'the sort comparator falls back to a stable job id');
like($js, qr/if \(!inOrder\)/, 'an already ordered project list is not moved on a poll');
like($js, qr/function ideClaimReportOpen\b/, 'the report overlay has an open function');
like($js, qr/function ideClaimReportSubmit\b/, 'the report overlay has a submit function');
like($js, qr{/manager/intelligence/claims/report}, 'the report overlay posts the report route');
like($js, qr/ide_claim_report_btn/, 'the Report button click is bound by delegation');
like($js, qr/claim_audit_chip\[data-panel-filter-priority\]/, 'the Progress Priority filter clicks are bound');
like($js, qr/data-priority-level/, 'the panel matcher reads the priority level');
like($audit_board, qr/ide_claim_report_btn/, 'the Claims pill row carries the Report button');
like($audit_board, qr/data-claim-report="open"/, 'the Report button opens the overlay');
like($audit_board, qr/data-panel-filter-priority="all" data-panel-filter-for="progress"/, 'the Progress panel has a Priority filter');
like($audit_board, qr/data-panel-filter-priority="<%= \$pl->\{'key'\} %>"/, 'the Priority filter has a chip per level');
like($audit_board, qr/data-priority-level=/, 'progress rows carry a priority level for the filter');
like($audit_board, qr/claim_priority_chip/, 'progress rows show a priority chip');
like($ide, qr/id="ide_claim_report"/, 'the report overlay lives beside the polled board');
like($ide, qr/name="priority"/, 'the overlay has a priority field');
like($ide, qr/name="team"/, 'the overlay has a team field');
like($audit_board, qr/claim_progress_kind/, 'project cards carry a root-job badge');
like($audit_board, qr/data-updated=/, 'project cards carry the last-worked-on time the sort reads');
like($audit_board, qr/data-panel-filter-sort="recent"/, 'the Progress panel sorts by recency by default');
like($audit_board, qr/data-panel-filter-status="not-done"/, 'the Progress panel hides done projects by default');
like($ide, qr/\.claim_progress_project\.is_collapsed \.claim_progress_slices/, 'a collapsed project hides its slices');
like($audit_board, qr/class="claim_progress_bar_row"/, 'project cards group the bar and counts as one row');
like($ide, qr/#ide_claims \.claim_progress_project > \.claim_progress_project_head \{[^}]*flex-direction:row;/, 'a project header lays its controls out in a row, not the graph node column');
like($ide, qr/\.claim_progress_project\.is_collapsed > \.claim_progress_project_head \{ flex-wrap:nowrap;/, 'a collapsed project keeps its header on one line');
like($ide, qr/\.claim_progress_project\.is_collapsed > \.claim_progress_project_head \.claim_progress_title \{[^}]*text-overflow:ellipsis;/, 'a collapsed project ellipsises its title on one line');
like($ide, qr/\.claim_progress_project\.is_collapsed \.claim_progress_bar_row \{ flex-direction:row;/, 'a collapsed project puts the bar and counts on its second line');
like($ide, qr/\.claim_progress_project\.is_collapsed \.claim_progress_bar_row \.claim_progress_meta \{[^}]*flex-wrap:nowrap;/, 'a collapsed project keeps its counts on one line');
like($ide, qr/\.claim_progress_project\.is_collapsed > \.claim_progress_no_slices \{ display:none;/, 'a collapsed project hides its no-slices line too');
like($audit_board, qr/class="claim_progress_claimed"/, 'the claimed-by meta span is marked for truncation');
like($ide, qr/\.claim_progress_project\.is_collapsed \.claim_progress_bar_row \.claim_progress_meta \.claim_progress_claimed \{[^}]*text-overflow:ellipsis;/, 'a collapsed project ellipsises a long claimed-by name');
like($ide, qr/\@media \(max-width:480px\)/, 'a narrow collapsed project hides its secondary header detail');
like($ide, qr/\.claim_progress_collapse/, 'the collapse toggle is styled');
like($ide, qr/\.claim_progress_head_line \{ display:contents; \}/, 'the progress header line groups keep the desktop flex row');
like($ide, qr/\@media \(max-width:620px\)[\s\S]{0,300}\.claim_progress_project_head \.claim_progress_head_line \{[^}]*flex:0 0 100%;/, 'a narrow progress project header wraps to two lines');
like($audit_board, qr/claim_progress_head_top/, 'the project header groups its badge, status and title on the top line');
like($audit_board, qr/claim_progress_head_bottom/, 'the project header groups its time, counts and actions on the bottom line');
like($js, qr/function ideClaimSliceFilterApply\b/, 'the detail modal has a slice status filter applier');
like($js, qr/data-slice-filter/, 'the slice filter chips are handled in the IDE script');
# --- Claims and Progress carry the same search/filter/sort tools -------------
like($audit_board, qr/data-panel-filter-bar="claims"/, 'the Claims panel has a filter bar');
like($audit_board, qr/data-panel-filter-bar="progress"/, 'the Progress panel has a filter bar');
like($audit_board, qr/data-panel-filter-search="progress"/, 'the Progress panel has a search box');
like($audit_board, qr/data-panel-filter-search="claims"/, 'the Claims panel has a search box');
like($audit_board, qr/data-panel-filter-status="all" data-panel-filter-for="progress"/, 'the Progress panel has Status filter buttons');
like($audit_board, qr/data-panel-filter-status="stale" data-panel-filter-for="claims"/, 'the Claims panel has an Active/Stale Status filter');
like($audit_board, qr/data-panel-filter-sort="priority" data-panel-filter-for="progress"/, 'the Progress panel has a Priority sort');
like($audit_board, qr/data-panel-filter-sort="newest" data-panel-filter-for="progress"/, 'the Progress panel has a Newest sort');
like($audit_board, qr/data-panel-filter-sort="oldest" data-panel-filter-for="claims"/, 'the Claims panel has an Oldest sort');
like($audit_board, qr/data-claim-pill="teams"/, 'the Claims pane has a Teams pill');
like($audit_board, qr/data-claim-pill="land"/, 'the Claims pane has a Land subpill');
like($audit_board, qr/data-claim-panel="land"/, 'the Land panel sits beside the claim board');
like($audit_board, qr/id="ide_land"/, 'the Land panel holds the landing queue');
like($audit_board, qr/data-claim-panel="teams"/, 'the Teams panel sits beside the claim board');
unlike($audit_board, qr/data-claim-pill="peasants"/, 'peasantry is merged into the Teams pill, with no separate Peasants pill');
like($audit_board, qr/claim_peasantry_commons/, 'the Teams panel centres the peasantry commons');
like($audit_board, qr/claim_peasantry_pool/, 'the Teams panel shows the idle-worker pool');
like($audit_board, qr/claim_peasant_token/, 'each parked peasant is a token');
like($audit_board, qr/claim_team_members/, 'the Teams panel lists the roster');
like($audit_board, qr/claim_team_assign/, 'the Teams panel lists in-flight assignments');
like($audit_board, qr/claim_team_message/, 'the Teams panel shows the team mailbox');
my $prog_board_line = ($audit_board =~ /(<div class="claim_progress_project<%= [^\n]*>)/)[0] // '';
like($prog_board_line, qr/data-search=/, 'project cards carry a search blob');
like($prog_board_line, qr/data-type=/, 'project cards carry their job type');
like($prog_board_line, qr/data-status-group=/, 'project cards carry a status group');
like($prog_board_line, qr/data-date=/, 'project cards carry a created date');
like($audit_board, qr/data-panel-filter-no-match="progress"/, 'the Progress panel has a no-match message');
my $graph_node = source('templates/apps/intelligence/claim_progress_node.html.ep');
like($graph_node, qr/class="claim_progress_node_row"/, 'slice rows group the bar, dependencies and claimed-by as one row');
like($ide, qr/\.claim_progress_node\.is_collapsed > \.claim_progress_node_head \{ flex-wrap:nowrap;/, 'a collapsed slice keeps its header on one line');
like($ide, qr/\.claim_progress_node\.is_collapsed > \.claim_progress_node_head \.claim_progress_title \{[^}]*text-overflow:ellipsis;/, 'a collapsed slice ellipsises its title on one line');
like($ide, qr/\.claim_progress_node\.is_collapsed \.claim_progress_node_row \{ flex-direction:row;/, 'a collapsed slice puts its bar and notes on a second line');
like($ide, qr/\.claim_progress_node\.is_collapsed \.claim_progress_node_row > div:not\(\.claim_progress_bar\) \{[^}]*text-overflow:ellipsis;/, 'a collapsed slice ellipsises a long blocked or claimed note');
like($graph_node, qr/data-search=/, 'slice rows carry a search blob');
like($graph_node, qr/data-type=/, 'slice rows carry their job type');
like($graph_node, qr/data-status-group=/, 'slice rows carry a status group');
like($graph_node, qr/claim_progress_collapse/, 'a slice group carries its collapse toggle');
like($graph_node, qr/data-sort-id=/, 'slice rows carry a stable sort id');
like($graph_node, qr/data-priority-level=/, 'slice rows carry a priority level for the filter');
like($graph_node, qr/claim_priority_chip/, 'slice rows show a priority chip');
like($js, qr/var idePanelFilter = \{/, 'the panel filter state is kept across poll swaps');
like($js, qr/function idePanelFiltersApply\b/, 'the panel filters have one apply function');
like($js, qr/function idePanelApplyClaims\b/, 'the Claims panel filters and sorts its claims');
like($js, qr/function idePanelApplyProgress\b/, 'the Progress panel filters and sorts its cards');
like($js, qr/function idePanelSortCmp\b/, 'the panels share one priority and date comparator');
like($js, qr/on\('input', '#ide_claims \.claim_filter_search'/, 'the panel search boxes are bound by delegation');
like($js, qr/claim_audit_chip\[data-panel-filter-status\]/, 'panel status filter clicks are bound');
like($js, qr/claim_audit_chip\[data-panel-filter-sort\]/, 'panel sort chip clicks are bound');
like($js, qr/idePanelFiltersApply\(w\)/, 'a board poll re-applies the panel filters after swapping the partial');
like($js, qr/idePanelApplyProgress\(pane, w\)/, 'the filters are applied to the Progress panel');
like($js, qr/claim_progress_children/, 'a filter walks nested sub-slices');
like($js, qr/claim_progress_others/, 'the other jobs list follows the filter');
like($js, qr{/manager/ide/claims/vote}, 'a thumb posts the vote route');
like($js, qr{/manager/ide/claims/delete}, 'the trash posts the delete route');
like($js, qr/\$\(document\)\.on\('click', '\.ide_claim_trash'/, 'the trash removes on a single click');
like($js, qr/jawnosConfirm\(ideAgentT\('Remove this job and its slices from the board\?'\)/, 'the trash asks before removing the job and its slices');
like($js, qr/var win = btn\.closest\('\.wind'\);/, 'the trash keeps the window across a board poll and the confirm');
like($js, qr/claim_progress_project\[data-project-id=.*?claim_progress_node\[data-job-id=/, 'a deleted roadmap and its slices leave the pane at once');
like($js, qr/\.attr\('aria-pressed', on \? 'true' : 'false'\)/, 'a vote paints its buttons before the board poll returns');
like($js, qr/ideAgentNoteError\(\(xhr && xhr\.responseJSON\) \|\| \{\}, 'could not save the vote'\)/, 'a failed vote says so instead of failing silently');
like($js, qr/ideAgentNoteError\(\(xhr && xhr\.responseJSON\) \|\| \{\}, 'could not remove the job'\)/, 'a failed delete says so instead of failing silently');
like($js, qr{/manager/intelligence/claims/job}, 'a roadmap card asks for its job detail');
like($js, qr{/manager/intelligence/claims/job.*?error: function \(xhr\).*?responseJSON}s, 'a failed job read surfaces the server error body instead of only a generic message');
like($js, qr/xhr\.status/, 'a failed job read names the HTTP status when the response carries no error body');
like($js, qr/function ideClaimDetailOpen/, 'the drawer has one open function');
like($js, qr/function ideClaimDetailClose/, 'the drawer has one close function');
like($js, qr/wb_card\[data-job-detail\]/, 'clicking a roadmap card opens the detail');
like($js, qr/keydown[^\n]*wb_card\[data-job-detail\]/, 'a roadmap card is keyboard-openable');
like($js, qr/claim_slice_open, \.claim_job_ancestor/, 'slice and ancestor rows open their own job');
like($js, qr/\.claim_job_close/, 'the detail drawer has a close control');
like($js, qr/#ide_claim_detail/, 'the drawer is a separate stable element');
like($js, qr/appendTo\(document\.body\)/, 'the detail modal portals to body so a zoomed window does not crop it');
like($ide, qr/#ide_claim_detail \{[^}]*--ide-accent/, 'the portaled modal carries the IDE accent');
like($js, qr/function ideClaimDecompose/, 'Break into slices has one open function');
like($js, qr/function ideClaimProposalAccept/, 'the proposal has one accept function');
like($js, qr/function ideClaimProposalCancel/, 'the proposal has one cancel function');
like($js, qr{/manager/intelligence/claims/decompose}, 'the decompose button posts the preview route');
like($js, qr{/manager/intelligence/claims/decompose/accept}, 'accepting the preview posts the accept route');
like($js, qr/\.claim_job_decompose/, 'the decompose button is bound');
like($js, qr/\.claim_proposal_accept/, 'the proposal accept button is bound');
like($js, qr/\.claim_proposal_cancel/, 'the proposal cancel button is bound');
like($js, qr/claim_proposal_check:checked/, 'accept posts only the ticked slices');
like($js, qr/function ideClaimPromptOpen/, 'Make prompt has one open function');
like($js, qr/function ideClaimThreadStart/, 'Start thread has one function');
like($js, qr/function ideClaimThreadOpen/, 'Open thread has one function');
like($js, qr{/manager/intelligence/claims/prompt}, 'Make prompt posts the prompt builder route');
like($js, qr{/manager/intelligence/claims/thread}, 'Start thread posts the thread route');
like($js, qr/\.claim_job_prompt_open/, 'the Make prompt button is bound');
like($js, qr/\.claim_job_thread_start/, 'the Start thread button is bound');
like($js, qr/\.claim_job_thread_open/, 'the Open thread button is bound');
like($js, qr/ideAgentRemember/, 'starting a thread remembers the new conversation');
like($js, qr/ideAgentModeSet\('agent'\)/, 'starting a thread opens Agent mode');
like($js, qr/ide_agent_selected/, 'the source conversation is read for config copy');
like($js, qr/function ideClaimReadyOpen/, 'Start ready slices has one open function');
like($js, qr/function ideClaimReadyStart/, 'Start selected threads has one start function');
like($js, qr/function ideClaimReadyCancel/, 'the ready panel has one cancel function');
like($js, qr{/manager/intelligence/claims/ready/start}, 'the ready start posts the ready start route');
like($js, qr{/manager/intelligence/claims/ready}, 'Start ready slices posts the ready route');
like($js, qr/\.claim_job_ready_open/, 'the Start ready slices button is bound');
like($js, qr/\.claim_ready_start/, 'the Start selected threads button is bound');
like($js, qr/\.claim_ready_cancel/, 'the ready cancel button is bound');
like($js, qr/\.claim_ready_check:checked/, 'only ticked ready slices are started');
like($js, qr/\.claim_ready_prompt/, 'the reviewed prompt is read per slice');

# --- Send to Agent and Prompt to Agent from the Claims pane ------------------
# Both entry points keep the cacheable coding run: Send posts the existing slice
# thread route, Prompt stages the deterministic prompt (no model call) and
# Enter sends it through the normal coding chat path.
my $claim_job_tpl_agent = source('templates/apps/intelligence/claim_job.html.ep');
like($claim_job_tpl_agent, qr/claim_job_send_agent/, 'the drawer offers Send to Agent');
like($claim_job_tpl_agent, qr/claim_job_prompt_agent/, 'the drawer offers Prompt to Agent');
like($claim_job_tpl_agent, qr/Send to Agent/, 'the drawer Send to Agent button is named');
like($claim_job_tpl_agent, qr/Prompt to Agent/, 'the drawer Prompt to Agent button is named');
like($claim_job_tpl_agent, qr/View Agent/, 'a threaded slice offers View Agent');
like($claim_job_tpl_agent, qr/<% if \(length\(\$j->\{'thread'\} \/\/ ''\)\) \{ %>[\s\S]{0,800}claim_job_thread_open[\s\S]{0,800}<% \} else \{ %>[\s\S]{0,800}claim_job_prompt_agent/, 'View Agent replaces Send/Prompt when a thread exists');
like($claim_job_tpl_agent, qr/data-thread=/, 'the drawer carries the job thread for the menu');
my $claim_board_agent = source('templates/apps/intelligence/claim_board.html.ep');
like($claim_board_agent, qr/claim_progress_project_head[\s\S]{0,900}?data-thread=/, 'project cards carry their thread for the menu');
my $claim_prog_agent = source('templates/apps/intelligence/claim_progress_node.html.ep');
like($claim_prog_agent, qr/claim_progress_node[\s\S]{0,500}?data-thread=/, 'slice rows carry their thread for the menu');
like($claim_prog_agent, qr/claim_progress_menu_btn/, 'slice rows carry their visible menu button');
my $claim_node_agent = source('templates/apps/intelligence/claim_job_node.html.ep');
like($claim_node_agent, qr/claim_slice[\s\S]{0,400}?data-thread=/, 'drawer slice rows carry their thread for the menu');
like($js, qr/function ideClaimMenuShow\(x, y, id, thread, host\)/, 'the claim menu receives the job thread and host');
like($js, qr/ideClaimMenuButton\('View Agent'/, 'a threaded slice menu offers View Agent');
like($js, qr/el\.attr\('data-thread'\)/, 'the menu reads the job thread from the card or slice');
like($js, qr/ideClaimThreadOpen\(thread, host\)/, 'View Agent opens the linked agent thread');
like(source('perl/help/topics_apps.pl'), qr/'Make prompt', 'Prompt to Agent', 'Send to Agent', 'View Agent'/, 'the help controls list View Agent');
like($js, qr/function ideClaimSendToAgent\b/, 'Send to Agent has one start function');
like($js, qr/function ideClaimPromptToAgent\b/, 'Prompt to Agent has one stage function');
like($js, qr/function ideClaimMenuShow\b/, 'the Claims context menu has one show function');
like($js, qr/function ideClaimMenuClose\b/, 'and one close function');
like($js, qr/ide_claim_menu_sel = '\.claim_graph_node\[data-job-id\], \.claim_slice\[data-job-id\]/,
	'the context menu covers progress rows and drawer slices');
like($js, qr/\$\(document\)\.on\('contextmenu', ide_claim_menu_sel/, 'the context menu is delegated so the board poll cannot drop it');
my $sel_at = index($js, "var ide_claim_menu_sel =");
my $bind_at = index($js, "\$(document).on('contextmenu', ide_claim_menu_sel");
ok($sel_at >= 0 && $bind_at >= 0 && $sel_at < $bind_at,
	'the selector is assigned before the delegated binding (a var hoists only the declaration)');
like($js, qr/nearest = \$\(e\.target\)\.closest\(ide_claim_menu_sel\)/, 'a nested graph slice answers for itself, not its parent');
like($js, qr/jawnosContextMenuOn\(ide_claim_menu_sel\)/, 'a touch long press opens the same menu');
like($js, qr/\$\(document\)\.on\('click', '\.claim_job_send_agent'/, 'the drawer Send to Agent button is bound');
like($js, qr/\$\(document\)\.on\('click', '\.claim_job_prompt_agent'/, 'the drawer Prompt to Agent button is bound');
like($js, qr/data\.prompt = prompt/, 'Send uses the edited prompt when Make prompt is open');
like($js, qr{/manager/intelligence/claims/thread}, 'Send to Agent reuses the slice thread route and its cacheable run');
like($js, qr{/manager/intelligence/claims/prompt}, 'Prompt to Agent reuses the prompt builder route');
like($js, qr/function ideClaimPromptFetch\b/, 'the claim menu shares one prompt fetch');
like($js, qr/data: \{ id: id \},\s*\n\s*success: function \(r\) \{\s*\n\s*if \(r && r\.ok\) \{ done\(String\(r\.prompt/, 'the prompt fetch calls no model');
like($js, qr/function ideAgentPendingDraftPut\b/, 'a staged prompt rides sessionStorage across the mode switch');
like($js, qr/function ideAgentPendingDraftApply\b/, 'and the Agent pane applies it to the matching conversation');
like($js, qr/codingChatDraftRestore\(panel\); \}\s*\n\s*ideAgentPendingDraftApply\(panel\);/, 'the staged prompt lands after the normal draft restore');
like($js, qr/jawnosDraftPut\(key, prompt\)/, 'the staged draft is saved in the normal draft store');
like($js, qr/function ideClaimConfigCopy\b/, 'the new conversation settings can be saved before its pane exists');
like($js, qr/ideClaimConfigCopy\(name, host, function/, 'Prompt to Agent copies the conversation settings before switching');
like($js, qr/'model', 'thinking', 'thinking_level', 'folder', 'access', 'auto_approve'/, 'it copies the same settings Start thread copies');
like($js, qr{/manager/agents/thread.*?/manager/coding/config}s, 'it reads the source config and posts it to the new conversation');
like($js, qr/ideAgentModeSet\('agent', win \|\| undefined\)/, 'Prompt to Agent switches the IDE to Agent mode');
like($js, qr/\$\(document\)\.on\('keydown', function \(e\) \{/, 'the claim menu shares the document key handler');
like($ide, qr/\.ide_claim_menu\b/, 'the Claims mode styles the context menu on body');
like($js, qr/ideClaimThreadOpen\(r\.conversation, r\.host \|\| 'local'\)/, 'Send to Agent opens the started slice thread in Agent mode');
like($js, qr/ideAgentRegister\(conversation, host\)/, 'Send-to-Agent open registers the slice thread and host before the pane mounts');
like($js, qr/ideAgentSelect\(conversation, host\)/, 'Send-to-Agent open selects the started thread on a live Agent panel instead of leaving the old conversation on screen');
unlike($js, qr/function ideClaimPromptToAgent[\s\S]{0,1800}ai_chat_raw/, 'Prompt to Agent makes no model call');
like($js, qr/function ideAgentClaimJobSet\b/, 'Prompt to Agent remembers the slice for the conversation');
like($js, qr/function ideAgentClaimJobLink\b/, 'the first send links that conversation back to the slice');
like($js, qr{/manager/intelligence/claims/link}, 'the link uses the claims link route');
like($js, qr/ideAgentClaimJobLink\(conversation, host, task\);/, 'a successful heal send triggers the slice link');
like($js, qr/ideAgentClaimJobSet\(name, id\);/, 'the staged Prompt-to-Agent conversation records its job id');
like($js, qr/sessionStorage\.setItem\(ide_agent_claim_jobs_key/, 'the job mapping survives a reload');
like(source('lib/JawnOS/Routes/manager_intelligence.pm'), qr{/manager/intelligence/claims/link}, 'the claims link route is registered');
like(source('lib/JawnOS/Controller/manager_intelligence.pm'), qr/sub action_92028\b/, 'the claims link action exists');
like(source('lib/JawnOS/Controller/manager_intelligence.pm'), qr/intelligence_claim_thread_link/, 'the link action uses the domain link');
like(source('lib/JawnOS/Domain/Loader.pm'), qr/intelligence_claim_thread_link/, 'the link sub is in the domain map');
like(source('lib/JawnOS/Domain/Intelligence.pm'), qr/sub intelligence_claim_thread_link\b/, 'the domain link exists');
like(source('perl/help/topics_apps.pl'), qr/links the slice to that conversation|linked to that conversation|slice is linked/, 'the help topic says Prompt to Agent links the slice on send');
like($js, qr/host: host/, 'send carries the host');
like($js, qr/ideAgentHostsShow/, 'the rail fills the machine picker from the roster');
like($js, qr/change\.ide_agent.*ide_agent_host_pick/, 'changing the picker keeps the chosen host');
like($js, qr/\$\(document\)\.on\('change\.ide_agent', '\.ide_agent_host_pick'/, 'the toolbar picker is bound at document level');
like($js, qr/function ideHostPickBoot\b/, 'the toolbar picker boots in every IDE mode');
like($js, qr/\$\('\.ide_agent_host_pick'\)\.length\) \{ ideHostPickBoot\(\); \}/, 'the picker also boots when the chunk arrives after the template');
like($js, qr/data\('coding_host'\)/, 'the selected row carries its host');
like($js, qr/sessionStorage\.setItem\('ide_agent_selected'/, 'the selection survives a reload');
like($js, qr/codingChatPoll/, 'the existing poller draws the steps');
like($js, qr/codingChatReattach/, 'the run is picked back up after a reload');
like($js, qr/codingChatAdd/, 'the existing log renderer is reused');
like($js, qr/e\.stopPropagation\(\)/, 'the direct handlers keep the document handlers from firing twice');
like($js, qr/setInterval/, 'the rail refreshes on a timer');
like($js, qr/typeof codingChatReattach === 'function'/, 'a missing renderer degrades instead of throwing');

# --- the default host and the shared rail -----------------------------------
like($js, qr/default_host/, 'the rail reads the default host');
like($js, qr/ideAgentHostsShow\(r && r\.hosts, r && r\.default_host\)/, 'the picker is handed default_host');
like($js, qr/ide_agent_selected && ide_agent_selected\.host/, 'a selected conversation keeps its stored host');
like($js, qr/data\('ide_agent_host_chosen'\)/, 'a hand-picked host is kept for a new conversation');
like($js, qr/ideAgentT\('nightly'\)/, 'the default row is marked in the picker');

my $coding_js = source('public/js/manager/coding.js');
like($coding_js, qr/data: \{ conversation: conv, host: codingChatHost\(panel\) \}/, 'reattach carries the host');
like($coding_js, qr/data: \{ task: task, conversation: [^}]*host: codingChatHost\(panel\)/, 'a send carries the host');
like($coding_js, qr/data: \{[\s\S]*?id: run,[\s\S]*?host: codingChatHost\(panel\)/,
	'stop carries the run id and the host');
like($coding_js, qr!/manager/coding/forget', \{ conversation: [^}]*host: codingChatHost\(panel\)!, 'forget carries the host');

# A new ask starts quietly: the person's words, then the run's real steps. The
# old placeholder said the same thing on every ask and pushed the first step down.
unlike($js, qr/codingChatAdd\('ide_agent', 'step',[^\n]*reading and changing/,
	'the IDE chat starts without a placeholder line');
unlike($coding_js, qr/codingChatAdd\(mount, 'step',[^\n]*reading and changing/,
	'and the floating panel does too');

my $panels = source('public/js/manager/coding/02_panels.js');
like($panels, qr/data: \{\s*id: run,\s*from: parseInt\(p\.data\('coding_steps_shown'\), 10\) \|\| 0,\s*host: codingChatHost\(p\)\s*\}/s,
	'the poll carries the host and the step the panel already holds');
like($panels, qr/data: \{ id: run, host: codingChatHost\(panel\) \}/, 'a review post carries the host');
like($panels, qr/data: \{ conversation: conv, host: codingChatHost\(panel\) \}/, 'the awaiting-approval reattach carries the host');
like($panels, qr/function codingChatHost\b/, 'the coding panels share a host helper');
like($panels, qr/localStorage\.getItem\('ide_host_chosen'\)/, 'the helper reads the IDE machine picker choice');
like($panels, qr/coding_host_default/, 'the helper falls back to the house default coding host');
like($panels, qr{\$\.get\('/manager/agents/list'}, 'the default host is read from the agents list');
like($js, qr/\$\('\.coding_chat'\)\.each\(function \(\) \{ \$\(this\)\.data\('coding_host', host\); \}\);/, 'the IDE machine picker applies to every coding panel');
ok(index($panels, ':not([inline])') >= 0, 'the inline guard is kept');

# --- switching threads must not be pulled back to the running one -------------
# Reported: looking at another conversation (or starting a new one) while a run
# was active was undone on that run's next change. Three guards close it:
# ideAgentSelect retires the old poll generation, so an answer already in
# flight cannot re-arm the old run's poller in the new thread; applying a
# snapshot whose run the panel does not own (owner 0 included) draws nothing,
# in the index and in the panels wrapper alike; and a reattach answer that
# lands after a switch belongs to the thread it was asked for, not this one.
my ($select_body) = $js =~ /(function ideAgentSelect\b.*?)\nfunction ideAgent(?:New|Send|Stop)/s;
like($select_body // '', qr/coding_poll_gen.*parseInt\(panel\.data\('coding_poll_gen'\)/,
	'a thread switch bumps the poll generation, retiring the old run\'s poll chain');
like($coding_js, qr/\(parseInt\(panel\.data\('coding_run'\), 10\) \|\| 0\) !== \(parseInt\(run, 10\) \|\| 0\)\) \{ return false; \}/,
	'the index drops a snapshot for a run the panel does not own, owner 0 included');
my ($apply_body) = $panels =~ /(codingChatPollApply = function\b.*?)\n\tvar again = codingChatPollApplyCore/s;
like($apply_body // '', qr/\(parseInt\(panel\.data\('coding_run'\), 10\) \|\| 0\) !== \(parseInt\(run, 10\) \|\| 0\)\) \{ return false; \}/,
	'the panels wrapper drops it before drawing any live line of its own');
like($coding_js, qr/\(p\.attr\('conversation'\) \|\| p\.attr\('mount'\)\) !== conv/,
	'the index reattach refuses a run asked for another thread');
like($panels, qr/\(p\.attr\('conversation'\) \|\| p\.attr\('mount'\)\) !== conv/,
	'the awaiting-approval reattach refuses it too');

# --- an unreachable host is retried, then the prompt comes back -------------
my ($send_body) = $js =~ /(function ideAgentSend\b.*?)\nfunction ideAgentHealAttempt/s;
my ($heal_body) = $js =~ /(function ideAgentHealAttempt\b.*?)\nfunction ideAgentStop/s;
my ($stop_body) = $js =~ /(function ideAgentStop\b.*?)\nfunction ideAgentForget/s;
like($js, qr/function ideAgentHealAttempt\b/, 'the heal send is one retryable attempt function');
like($send_body // '', qr/ideAgentHealAttempt\(panel, conversation, host, task, 0\)/, 'send starts the heal at attempt 0');
like($send_body // '', qr/clearTimeout\(retry_waiting\)/, 'a new send cancels a retry left pending by the last one');
like($heal_body // '', qr/\[2000, 3000, 5000\]/, 'retries wait 2s, 3s and 5s (about 10s in all)');
like($heal_body // '', qr{/peer did not answer\|did not return JSON\|could not be reached/i},
	'only a peer or transport failure is retried');
like($heal_body // '', qr/codingChatAdd\('ide_agent', 'step', ideAgentT\('The coding agent did not answer, trying again \(\{0\}\/3\)\./,
	'each retry says it is trying again');
like($heal_body // '', qr/p\.data\('ide_agent_retry_timer', handle\)/, 'the pending retry timer is kept on the panel');
like($heal_body // '', qr/if \(!retry_panel\.data\('coding_running'\)\)/, 'a retry fires only while the send is still running');
like($heal_body // '', qr/retryOrGiveUp\(ideAgentT\('The coding agent could not be reached\.'\)\)/, 'a transport failure retries too');
like($heal_body // '', qr/codingChatAdd\('ide_agent', 'guide', message\);/, 'a validation error still answers at once');
like($heal_body // '', qr/Gave up after 3 tries/, 'the final failure says it gave up');
like($heal_body // '', qr/\.coding_chat_input'\)\.val\(task\)/, 'the final give-up puts the prompt back in the input');
like($heal_body // '', qr/jawnosDraftPut\(codingChatDraftKey\(p\), task\)/, 'and back in the draft');
like($select_body // '', qr/clearTimeout\(retry_waiting\)/, 'switching threads cancels a pending heal retry');
like($select_body // '', qr/removeData\('ide_agent_retry_timer'\)/, 'and clears its timer handle');
like($stop_body // '', qr/clearTimeout\(retry_waiting\)/, 'Stop cancels a pending heal retry');
like($stop_body // '', qr/removeData\('ide_agent_retry_timer'\)/, 'and clears its timer handle');

# --- defaults for new conversations -----------------------------------------
# The navbar carries a Defaults toggle beside Detach (the rail head is already
# crowded with New/host/Trash); it opens the shut defaults row in the rail
# (model, think, level, auto-approve, an explicit Save) for the house defaults
# a new conversation starts from. The defaults ride thread replies as
# config.defaults and are saved only through the '__defaults__' conversation,
# never through the open thread's own save.
my ($defaults_block) = $agent =~ /(<div class="ide_agent_defaults closed".*?)(?=<div class="ide_agent_select_bar">)/s;
like($ide, qr/class="ide_hold".*?Detach.*?\n.*?class="ide_agent_defaults_toggle[^"]*"[^>]*aria-expanded="false"[^>]*aria-controls="ide_agent_defaults_row"/s,
	'the navbar carries a Defaults toggle beside Detach for the defaults row');
like($ide, qr/ide_agent_defaults_toggle[^>]*hint="Defaults for new conversations"/,
	'and the toggle keeps its on-screen hint');
like($ide, qr/&subs::ui\('Defaults'\)/, 'and its label is translatable');
unlike($agent, qr/<button[^>]*ide_agent_defaults_toggle/, 'and the crowded rail head no longer carries the button');
ok($defaults_block, 'below the rail head is a defaults row');
like($defaults_block // '', qr/id="ide_agent_defaults_row"/, 'the defaults row has its own id');
like($defaults_block // '', qr/class="ide_agent_defaults_model"/, 'the defaults carry a model picker');
like($defaults_block // '', qr/class="ide_agent_defaults_think"/, 'and a thinking on/off switch');
like($defaults_block // '', qr/class="ide_agent_defaults_think_level"/, 'and a thinking level picker');
like($defaults_block // '', qr/<option value="">Default<\/option>/, 'the level offers the house Default');
like($defaults_block // '', qr/<option value="low">Low<\/option>/, 'and Low');
like($defaults_block // '', qr/<option value="high">High<\/option>/, 'and High');
like($defaults_block // '', qr/<option value="max">Max<\/option>/, 'and Max');
like($defaults_block // '', qr/class="ide_agent_defaults_auto[^"]*"[^>]*aria-pressed="false"/,
	'and an auto-approve toggle that starts unpressed');
like($defaults_block // '', qr/class="ide_agent_defaults_save/, 'and an explicit Save defaults button');
like($defaults_block // '', qr/&subs::ui\('Save defaults'\)/, 'whose label is translatable');
like($defaults_block // '', qr/&subs::ui\('New conversations start with these, unless a conversation chose its own\.'\)/,
	'and a note that a conversation own choices win');
my $defaults_region = $js =~ /(function ideAgentDefaultsControls\b.*?)\n\/\/ The provider a model belongs/s ? $1 : '';
my ($defaults_paint_body) = $js =~ /(function ideAgentDefaultsPaint\b.*?)\nfunction ideAgentDefaultsToggle/s;
my ($defaults_controls_body) = $js =~ /(function ideAgentDefaultsControls\b.*?)\nfunction ideAgentDefaultsAutoPaint/s;
my ($defaults_toggle_body) = $js =~ /(function ideAgentDefaultsToggle\b.*?)\nfunction ideAgentDefaultsAutoToggle/s;
my ($defaults_save_body) = $js =~ /(function ideAgentDefaultsSave\b.*?)(?=\n\$\(document\)\.on\('click', '\.ide_agent_defaults_toggle')/s;
my ($config_apply_body) = $js =~ /(function ideAgentConfigApply\b.*?)\nfunction ideAgentConfigControls/s;
like($js, qr/var ide_agent_defaults = null;/, 'the stored defaults start unset');
like($js, qr/function ideAgentDefaultsPaint\b/, 'the defaults paint exists');
like($config_apply_body // '', qr/config\.defaults/, 'a config apply consumes config.defaults');
like($config_apply_body // '', qr/ide_agent_defaults = config\.defaults/, 'and stores it as the defaults');
like($config_apply_body // '', qr/ideAgentDefaultsPaint\(\)/, 'and repaints the defaults row from it');
like($defaults_paint_body // '', qr/\$\('#ide_agent \.ide_agent_model'\)/,
	'defaults model options are cloned from the thread model select');
like($defaults_paint_body // '', qr/data-thinks/, 'and the clone keeps whether each model can think');
like($defaults_paint_body // '', qr/optgroup/, 'and the clone keeps the provider groups, as the Plat -> AI picker groups them');
like($agent, qr/\.ide_agent_defaults \{[^}]*position: fixed/s,
	'the defaults row is a fixed overlay, not a rail row that pushes the thread down');
like($js, qr/function ideAgentDefaultsPlace\b/, 'and it is placed under the navbar toggle on open');
like($js, qr/getBoundingClientRect/, 'by the toggle own rect');
like($js, qr/click\.ide_agent_defaults/, 'and a click elsewhere closes it');
like($js, qr/keydown\.ide_agent_defaults/, 'as does Escape');
like($js, qr/\$\(e\.target\)\.closest\('\.ide_agent_defaults, \.ide_agent_defaults_toggle, \.model_picker_panel'\)\.length/,
	'choosing a model in the portaled picker panel is not an outside click that shuts the defaults overlay');
like($js, qr/function ideAgentDefaultsUniqueRow\b/, 'a canonical-row helper collapses duplicate portaled defaults rows');
like($js, qr/bodyRows\.length \? bodyRows\.first\(\) : rows\.first\(\)/,
	'keeping the portaled body row drops a fresh in-app duplicate after a template re-render');
like($defaults_paint_body // '', qr/var row = ideAgentDefaultsUniqueRow\(\);/,
	'the paint portals the single canonical row');
like($defaults_toggle_body // '', qr/var row = ideAgentDefaultsUniqueRow\(\);/,
	'and the toggle dedups before it opens, so two stacked panels cannot both un-hide');
like($defaults_paint_body // '', qr/\.ide_agent_defaults_think'\)\.val\(\s*defaults\.thinking === 'on'/s,
	'the paint sets the defaults thinking switch from the stored defaults');
like($defaults_paint_body // '', qr/defaults\.thinking === 'off' \? 'off' : ''\)/,
	'an unset defaults thinking paints as Default, not an explicit Off');
like($defaults_block // '', qr/<option value="">Default<\/option>\s*<option value="off">Off<\/option>/,
	'and the defaults thinking picker offers Default (unset) beside Off');
like($defaults_paint_body // '', qr/\.ide_agent_defaults_think_level'\)\.val\(defaults\.thinking_level/,
	'and the defaults thinking level');
like($defaults_paint_body // '', qr/defaults\.auto_approve === 'on'/,
	'and paints auto-approve only when the stored default is on');
like($defaults_controls_body // '', qr/var think = \$\('\.ide_agent_defaults_think'\);[\s\S]*?think\.prop\('disabled', !thinks\)/,
	'a model that cannot think disables the defaults thinking switch');
like($defaults_controls_body // '', qr/var level = \$\('\.ide_agent_defaults_think_level'\);[\s\S]*?level\.prop\('disabled', !thinks \|\| think\.val\(\) !== 'on'\)/,
	'and the defaults thinking level');
like($defaults_toggle_body // '', qr/toggleClass\('closed', !open\)/, 'the Defaults toggle shuts and opens the row');
like($defaults_toggle_body // '', qr/aria-expanded/, 'and keeps aria-expanded in step');
like($defaults_toggle_body // '', qr/ideAgentDefaultsPaint\(\)/, 'and paints on open');
like($js, qr/\$\(document\)\.on\('click', '\.ide_agent_defaults_toggle'/, 'the Defaults toggle is bound (in the navbar, outside #ide_agent)');
like($js, qr/\$\(document\)\.on\('click', '\.ide_agent_defaults_auto'/, 'the defaults auto-approve toggle is bound');
like($js, qr/data-auto-approve/, 'its held value rides on the button, as the thread toggle does');
like($js, qr/\$\(document\)\.on\('click', '\.ide_agent_defaults_save'/, 'Save defaults is bound');
like($js, qr/\$\(document\)\.on\('change', '\.ide_agent_defaults_model'/,
	'the defaults model picker is bound');
like($defaults_paint_body // '', qr/\$\('body'\)\.append\(row\)/,
	'the paint portals the row to body, out from under the rail overflow/stacking context');
like($js, qr/function ideAgentDefaultsPlace\b/, 'and placing the overlay under the toggle is its own step');
like($js, qr/function ideAgentDefaultsClose\b/, 'with a close the mode switch, sidebar and resize can share');
like($js, qr/ide_agent_defaults_model'.*?\n\tideAgentDefaultsControls\(\);/s,
	'changing the defaults model only repaints the thinking controls until Save');
like($defaults_save_body // '', qr/conversation:\s*'__defaults__'/,
	'saving defaults posts the __defaults__ conversation');
like($defaults_save_body // '', qr{/manager/coding/config}, 'to the coding config route');
like($defaults_save_body // '', qr/host: panel\.data\('coding_host'\) \|\| 'local'/,
	'and names the host the panel runs on, as a thread save does');
like($defaults_save_body // '', qr/model:.*ide_agent_defaults_model/s, 'carrying the defaults model');
like($defaults_save_body // '', qr/thinking:.*ide_agent_defaults_think'/s, 'the defaults thinking switch');
like($defaults_save_body // '', qr/thinking_level:.*ide_agent_defaults_think_level/s, 'the defaults level');
like($defaults_save_body // '', qr/auto_approve: auto/, 'and the held auto-approve choice');
like($defaults_block // '', qr/class="ide_agent_defaults_access[^"]*"/,
	'and the defaults carry an access picker');
like($defaults_paint_body // '', qr/\.ide_agent_defaults_access'\)\.val\(access\)/,
	'and the paint sets the defaults access from the stored defaults');
like($defaults_save_body // '', qr/access:.*ide_agent_defaults_access/s,
	'and saving carries the defaults access');
like($defaults_save_body // '', qr/ide_agent_defaults = r\.defaults/, 'and takes the answered defaults back');
like($defaults_save_body // '', qr/Defaults saved .* new conversations start with these\./,
	'and says the defaults were saved');
unlike($defaults_save_body // '', qr/ideAgentConfigSave\s*\(/,
	'saving defaults does not go through the open conversation save');
unlike($defaults_save_body // '', qr/jawnosDraftPut/, 'saving defaults needs no draft write');
unlike($defaults_region, qr/setTimeout|setInterval/, 'the defaults row needs no timer or delay');

# --- the help topic moves with the UI ---------------------------------------
my $help = source('perl/help/topics_apps.pl');
like($help, qr/\$topic\{'ide_agent'\}/, 'the new pane has its own help topic');
like($help, qr/app => 'ide_agent'/, 'the topic resolves the app page');
like($help, qr/Files and Agent switch/, 'the IDE topic explains the switch');
like($help, qr/conversation rail/, 'the IDE topic names the rail');
like($help, qr/'Files', 'Agent'/, 'the controls list the switch labels');
like($help, qr/'Files', 'Agent', 'Claims'/, 'the controls list the Claims tab');
like($help, qr/claim board/i, 'the IDE topic describes the Claims board');
like($help, qr/'Progress', 'Root', 'Not done', 'Recent'/, 'the controls list the Progress report');
like($help, qr/'sub-slices', 'Teams'/, 'the controls list the Teams pill');
like($help, qr/'Teams', 'Peasantry'/, 'the controls list Peasantry in the merged Teams pill');
like($help, qr/Claims mode has a Progress report, Claims, Teams and Land panels/, 'the IDE topic summary names the Progress, Teams and Land panels');
like($help, qr/Land subpill is the developer landing queue/, 'the IDE topic says Land is a Claims subpill');
like($help, qr/Teams shows the peasantry commons and the agent teams together/, 'the IDE topic describes the merged Teams view');
like($help, qr/no separate Peasants pill/, 'the IDE topic says the peasantry pill was merged into Teams');
like($help, qr/Progress is the project report/, 'the help topic explains the Progress panel');
like($help, qr/'Thumbs up', 'Thumbs down'/, 'the controls list the thumbs');
like($help, qr/Remove this job/, 'the controls name the trash can');
like($help, qr/Status row narrows to Not done/, 'the help topic explains the Progress filters');
like($help, qr/The machine this agent runs on/, 'the controls list the machine picker');

done_testing();

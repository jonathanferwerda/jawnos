# tests-for: templates/ide.html.ep templates/apps/ide_agent.html.ep public/js/manager/ide_agent.js public/js/manager/coding.js public/js/manager/coding/02_panels.js lib/JawnOS/Manager/Part24.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Manager/Core1_tables_hooks.pm perl/help/topics_apps.pl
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
like($opener, qr/eq 'agent'/, 'agent is the only non-default mode');
like($opener, qr/mode\s*=>\s*\$mode/, 'the template is handed the mode');

# --- the mode route ----------------------------------------------------------
my $controller = source('lib/JawnOS/Controller/manager_misc9.pm');
my $action = sub_body($controller, 'action_30891');
like($action, qr/setting_setter/, 'the action saves the mode');
like($action, qr/app => 'ide', setting => 'mode'/, 'it saves ide.mode');
like($action, qr/\$mode eq 'files' \|\| \$mode eq 'agent'/, 'only files and agent are accepted');
like($action, qr/ok => 1, mode => \$mode/, 'it answers with the saved mode');

require JawnOS::Routes::manager_misc9;
my $routes = [ JawnOS::Routes::manager_misc9::routes() ];
my ($mode_route) = grep { ($_->[2] // '') eq '/manager/ide/mode' } @$routes;
ok($mode_route, 'the mode route is registered');
is($mode_route->[1], 'post', 'the mode route is a POST');
is($mode_route->[3], 'action_30891', 'the mode route names its action');
is($mode_route->[0], 30891, 'the mode route keeps its unique id');

# --- the IDE lazy chunk names the new script, after coding.js ----------------
my $core = source('lib/JawnOS/Manager/Core1_tables_hooks.pm');
my ($bundle_block) = $core =~ /our \@manager_bundle_files = qw\((.*?)\);/s;
like($bundle_block // '', qr{/js/manager/ide_agent\.js}, 'the new script is in the bundle entry list');
my ($apps_block) = $core =~ /our %manager_app_scripts = \((.*?)\n\);/s;
my ($ide_row) = ($apps_block // '') =~ /ide\s*=>\s*\[qw\(([^)]*)\)\]/;
like($ide_row // '', qr{/js/manager/ide_agent\.js}, 'the IDE chunk loads ide_agent.js');
ok(index($ide_row // '', '/js/manager/ide_agent.js') > index($ide_row // '', '/js/manager/ide_code.js'),
	'ide_agent.js comes after the editor parts');
my $coding_core = source('lib/JawnOS/Manager/Core1_tables_hooks.pm');
like($coding_core, qr{/js/manager/coding\.js}, 'coding.js stays in the core bundle, so its renderers are already there');

# --- the template's switch and its two surfaces ------------------------------
my $ide = source('templates/ide.html.ep');
like($ide, qr/data-mode="files"/, 'the switch has a Files button');
like($ide, qr/data-mode="agent"/, 'the switch has an Agent button');
like($ide, qr/data-ide-mode=/, 'the window carries the current mode');
like($ide, qr/data-ide-folder=/, 'the current folder rides the switch, so the tree is not reset');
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
like($agent, qr/ide_agent_host_indicator/, 'the rail names the host');
like($agent, qr/ide_agent_host_pick/, 'the rail has a machine picker');
like($agent, qr/position:static/, 'the inline panel is not positioned like the floating one');
like($agent, qr/max-width:100%/, 'the panel overrides the floating panel\'s max-width');
unlike($agent, qr/position:absolute;right:10px;bottom:48px/, 'the floating offset is not reused');

# --- the browser -------------------------------------------------------------
my $js = source('public/js/manager/ide_agent.js');
like($js, qr/function ideAgentSelect\b/, 'ideAgentSelect exists');
like($js, qr/function ideAgentSend\b/, 'ideAgentSend exists');
like($js, qr/function ideAgentRefresh\b/, 'the rail refreshes');
like($js, qr/function ideAgentModeSet\b/, 'the mode switch saves through the route');
like($js, qr{/manager/agents/list}, 'the rail reads the agents list');
like($js, qr{/manager/agents/thread}, 'a selected conversation replays its turns');
like($js, qr{/manager/coding/heal}, 'send goes through the coding run route');
like($js, qr{/manager/coding/cancel}, 'stop goes through the cancel route');
like($js, qr{/manager/coding/forget}, 'forget goes through the forget route');
like($js, qr{/manager/ide/mode}, 'the mode switch posts its own route');
like($js, qr/host: host/, 'send carries the host');
like($js, qr/ideAgentHostsShow/, 'the rail fills the machine picker from the roster');
like($js, qr/change\.ide_agent.*ide_agent_host_pick/, 'changing the picker keeps the chosen host');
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
like($coding_js, qr/data: \{ conversation: conv, host: panel\.data\('coding_host'\) \|\| 'local' \}/, 'reattach carries the host');
like($coding_js, qr/data: \{ task: task, conversation: [^}]*host: panel\.data\('coding_host'\)/, 'a send carries the host');
like($coding_js, qr/data: \{[\s\S]*?id: run,[\s\S]*?host: panel\.data\('coding_host'\)/,
	'stop carries the run id and the host');
like($coding_js, qr!/manager/coding/forget', \{ conversation: [^}]*host: panel\.data\('coding_host'\)!, 'forget carries the host');

# A new ask starts quietly: the person's words, then the run's real steps. The
# old placeholder said the same thing on every ask and pushed the first step down.
unlike($js, qr/codingChatAdd\('ide_agent', 'step',[^\n]*reading and changing/,
	'the IDE chat starts without a placeholder line');
unlike($coding_js, qr/codingChatAdd\(mount, 'step',[^\n]*reading and changing/,
	'and the floating panel does too');

my $panels = source('public/js/manager/coding/02_panels.js');
like($panels, qr/data: \{\s*id: run,\s*from: parseInt\(p\.data\('coding_steps_shown'\), 10\) \|\| 0,\s*host: p\.data\('coding_host'\) \|\| 'local'\s*\}/s,
	'the poll carries the host and the step the panel already holds');
like($panels, qr/data: \{ id: run, host: panel\.data\('coding_host'\) \|\| 'local' \}/, 'a review post carries the host');
like($panels, qr/data: \{ conversation: conv, host: panel\.data\('coding_host'\) \|\| 'local' \}/, 'the awaiting-approval reattach carries the host');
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

# --- the help topic moves with the UI ---------------------------------------
my $help = source('perl/help/topics_apps.pl');
like($help, qr/\$topic\{'ide_agent'\}/, 'the new pane has its own help topic');
like($help, qr/app => 'ide_agent'/, 'the topic resolves the app page');
like($help, qr/Files and Agent switch/, 'the IDE topic explains the switch');
like($help, qr/conversation rail/, 'the IDE topic names the rail');
like($help, qr/'Files', 'Agent'/, 'the controls list the switch labels');
like($help, qr/The machine this agent runs on/, 'the controls list the machine picker');

done_testing();

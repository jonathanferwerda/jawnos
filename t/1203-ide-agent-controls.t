#!/usr/bin/perl
# tests-for: templates/apps/ide_agent.html.ep public/js/manager/ide_agent.js templates/ide.html.ep public/js/manager/ide.js lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_misc11.pm lib/JawnOS/Routes/manager_agent_host.pm perl/help/topics_apps.pl perl/help.pl templates/configure/plat_setting_list.html.ep lib/JawnOS/Domain/AgentHost.pm public/js/manager/coding/02_panels.js
# covers:    the IDE agent's per-conversation model, thinking, working folder and
#           host; the archive/trash rail and its ticked bulk actions; the
#           collapsible file and conversation sidebars; and the cacheable
#           prompt shape the coding run sends.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub js_source {
	my ($rel) = @_;
	my $index = "$root/$rel";
	my @files = -f $index ? ($index) : ();
	(my $dir = $index) =~ s{\.js$}{};
	push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
	return join '', map { read_file($_) } @files;
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return defined $body ? $body : '';
}

my $agent_tpl  = source('templates/apps/ide_agent.html.ep');
my $agent_js   = js_source('public/js/manager/ide_agent.js');
my $files_tpl  = source('templates/ide.html.ep');
my $files_js   = js_source('public/js/manager/ide.js');
my $coding     = module_source('lib/JawnOS/Domain/Coding.pm');
my $ai2        = source('lib/JawnOS/Domain/Ai2.pm');
my $loader     = source('lib/JawnOS/Domain/Loader.pm');
my $misc_ctrl  = source('lib/JawnOS/Controller/manager_misc11.pm');
my $host_ctrl  = source('lib/JawnOS/Controller/manager_agent_host.pm');
my $misc_rts   = source('lib/JawnOS/Routes/manager_misc11.pm');
my $host_rts   = source('lib/JawnOS/Routes/manager_agent_host.pm');
my $help       = source('perl/help/topics_apps.pl');
my $help_prompt = help_source();
my $agent_host = source('lib/JawnOS/Domain/AgentHost.pm');
my $panels = source('public/js/manager/coding/02_panels.js');

# ---- the pane's per-conversation controls -----------------------------------
like($agent_tpl, qr/class="ide_agent_model"/, 'the chat carries a model picker');
like($agent_tpl, qr/class="ide_agent_think"/, 'and a thinking on/off switch');
like($agent_tpl, qr/class="ide_agent_think_level"/, 'and a thinking level picker');
like($agent_tpl, qr/class="ide_agent_folder"/, 'and a working-folder box');
like($agent_tpl, qr/id="ide_agent_folder_list"/, 'the folder box offers the configured locations');
like($agent_tpl, qr/class="ide_agent_trash[ "]/s, 'the rail has a trash button');
like($agent_tpl, qr/Choose a conversation, or start a new one/, 'an empty pane still points at the rail');
like($agent_tpl, qr/class="ide_agent_empty_open/, 'and offers a Conversations button for a phone');
like($files_tpl, qr/<option value="\.\/">jawnos<\/option>/, 'the files side names its own tree jawnos');
unlike($files_tpl, qr/>President</, 'and not by the old President name');
like($files_tpl, qr/ide_project_add_toggle/, 'the files side can add a project folder');
like($agent_tpl, qr/ide_agent_project_add_toggle/, 'and the agent side can add one beside Folder');
like($files_tpl, qr/ide_project_create_prompt/, 'a missing folder is asked about before it is made');
like($agent_tpl, qr/ide_agent_project_create_prompt/, 'on the agent side too');
like($agent_tpl, qr/ide_agent_auto_approve/, 'the Configure row carries an Auto approve toggle');
like($agent_js, qr/ideAgentAutoApprovePaint/, 'painted from the thread config');
like($agent_tpl, qr/\.ide_agent_auto_approve\[aria-pressed="true"\][^{]*\{[^}]*background/, 'the pressed state gives the toggle a lit background');
unlike($agent_tpl, qr/class="ide_agent_auto_approve[^"]*"[^>]*style="[^"]*opacity/, 'the inline style no longer pins opacity over the pressed rule');
like($agent_tpl, qr/\.ide_agent_defaults\s*\{[^}]*--ide-accent:/s,
	'the portaled defaults row carries the accent itself, so its pressed rule resolves');
like($agent_tpl, qr/\.ide_agent_defaults_auto\s*\{[^}]*border: 1px solid var\(--line\)/s,
	'the defaults Auto approve base border lives in CSS');
like($agent_tpl, qr/\.ide_agent_defaults_auto\[aria-pressed="true"\][^{]*\{[^}]*background/,
	'and its pressed state lights');
unlike($agent_tpl, qr/class="ide_agent_defaults_auto[^"]*"[^>]*style="/,
	'with no inline style to outrank the pressed rule');
like($agent_tpl, qr/class="coding_chat_stats"/, 'the inline chat has the run stats line');
like($agent_tpl, qr/coding_chat_stats_elapsed.*coding_chat_stats_rate/s,
	'with elapsed, tokens up and down, and the rate');
ok(index($agent_tpl, 'coding_chat_stats') < index($agent_tpl, 'coding_chat_composer'),
	'and it sits right above the input panel');

# ---- Configure folds the settings row away -----------------------------------
like($agent_tpl, qr/class="ide_agent_config_toggle/, 'the name row carries a Configure button');
like($agent_tpl, qr/class="ide_agent_config closed"/, 'the settings row starts shut to save the thread height');
my ($agent_header) = $agent_tpl =~ /(coding_chat_header.*?)(?=<div class="ide_agent_config)/s;
like($agent_header, qr/ide_agent_config_toggle/, 'Configure sits on the row with the thread name');
unlike($agent_header, qr/coding_chat_compact/, 'compact moved off the name row');
unlike($agent_header, qr/ide_agent_access/, 'guard moved off the name row');
unlike($agent_header, qr/ide_agent_forget/, 'forget moved off the name row');
my $agent_config_row = substr($agent_tpl, index($agent_tpl, 'id="ide_agent_config_row"'));
like($agent_config_row, qr/class="ide_agent_model"/, 'the Configure row carries the model picker');
like($agent_config_row, qr/class="ide_agent_think"/, 'and the thinking switch');
like($agent_config_row, qr/class="ide_agent_think_level"/, 'and the thinking level');
like($agent_config_row, qr/coding_chat_compact/, 'and compact');
like($agent_config_row, qr/class="ide_agent_access/, 'and guard');
like($agent_config_row, qr/ide_agent_forget/, 'and forget');
like($agent_js, qr/function ideAgentConfigToggle\b/, 'Configure opens and shuts the settings row');
like($agent_js, qr/click\.ide_agent.*ide_agent_config_toggle/, 'the Configure button is bound');
like($help, qr/'Configure'/, 'the help topic names the Configure control');

# ---- defaults for new conversations ------------------------------------------
# This file reads sources only and has no JS runner to drive a fake config
# through, so the defaults paint is pinned by source instead: a config apply
# that carries defaults stores and paints them into the defaults controls,
# the paint never writes the thread's own pickers, and saving posts the
# '__defaults__' conversation rather than the open thread.
my ($defaults_block) = $agent_tpl =~ /(<div class="ide_agent_defaults closed".*?)(?=<div class="ide_agent_select_bar">)/s;
like($files_tpl, qr/class="ide_agent_defaults_toggle[^"]*"[^>]*aria-controls="ide_agent_defaults_row"/,
	'the navbar beside Detach carries the Defaults toggle');
like($defaults_block // '', qr/id="ide_agent_defaults_row"/, 'and the shut defaults row below it');
like($defaults_block // '', qr/class="ide_agent_defaults_model"/, 'the defaults carry a model picker');
like($defaults_block // '', qr/class="ide_agent_defaults_think"/, 'and a thinking switch');
like($defaults_block // '', qr/class="ide_agent_defaults_think_level"/, 'and a thinking level picker');
like($defaults_block // '', qr/class="ide_agent_defaults_auto[^"]*"[^>]*aria-pressed="false"/,
	'and an auto-approve toggle');
like($defaults_block // '', qr/class="ide_agent_defaults_save/, 'and a Save defaults button');
my ($defaults_apply_body) = $agent_js =~ /(function ideAgentConfigApply\b.*?)\nfunction ideAgentConfigControls/s;
my ($defaults_paint_body) = $agent_js =~ /(function ideAgentDefaultsPaint\b.*?)\nfunction ideAgentDefaultsToggle/s;
my ($defaults_controls_body) = $agent_js =~ /(function ideAgentDefaultsControls\b.*?)\nfunction ideAgentDefaultsAutoPaint/s;
my ($defaults_save_body) = $agent_js =~ /(function ideAgentDefaultsSave\b.*?)(?=\n\$\(document\)\.on\('click', '\.ide_agent_defaults_toggle')/s;
like($agent_js, qr/function ideAgentDefaultsPaint\b/, 'the defaults have their own paint');
like($defaults_apply_body // '', qr/config\.defaults/, 'a config carrying defaults is consumed on apply');
like($defaults_apply_body // '', qr/ide_agent_defaults = config\.defaults/, 'and stored as the defaults');
like($defaults_apply_body // '', qr/ideAgentDefaultsPaint\(\)/, 'and painted into the defaults row on apply');
like($defaults_paint_body // '', qr/\$\('#ide_agent \.ide_agent_model'\)/,
	'the defaults model options are cloned from the thread model select');
like($defaults_paint_body // '', qr/var dmodel = \$\('\.ide_agent_defaults_model'\);[\s\S]*?dmodel\.val\(want\)/,
	'the paint sets the defaults model from the stored defaults');
like($defaults_paint_body // '', qr/\.ide_agent_defaults_think'\)\.val\(\s*defaults\.thinking/s,
	'and the defaults thinking switch');
like($defaults_paint_body // '', qr/\.ide_agent_defaults_think_level'\)\.val\(defaults\.thinking_level/,
	'and the defaults level');
like($defaults_paint_body // '', qr/defaults\.auto_approve === 'on'/,
	'and auto-approve pressed only from the stored default');
unlike($defaults_paint_body // '', qr/\$\('#ide_agent \.ide_agent_model'\)\.val\(/,
	'painting defaults does not set the thread model picker');
unlike($defaults_paint_body // '', qr/\$\('#ide_agent \.ide_agent_think'\)\.val\(/,
	'nor the thread thinking switch');
unlike($defaults_paint_body // '', qr/\$\('#ide_agent \.ide_agent_think_level'\)\.val\(/,
	'nor the thread level picker');
unlike($defaults_paint_body // '', qr/\.ide_agent_auto_approve/,
	'nor the thread auto-approve button');
like($defaults_controls_body // '', qr/var think = \$\('\.ide_agent_defaults_think'\);[\s\S]*?think\.prop\('disabled', !thinks\)/,
	'the defaults thinking controls follow whether the defaults model can think');
like($defaults_controls_body // '', qr/var level = \$\('\.ide_agent_defaults_think_level'\);[\s\S]*?level\.prop\('disabled'/,
	'and the defaults level follows the defaults thinking switch');
like($defaults_save_body // '', qr/conversation:\s*'__defaults__'/,
	'saving defaults posts the __defaults__ conversation');
like($defaults_save_body // '', qr/host: panel\.data\('coding_host'\) \|\| 'local'/,
	'with the panel host, as a thread save does');
unlike($defaults_save_body // '', qr/ideAgentConfigSave\s*\(/,
	'and does not save through the open conversation');

like($agent_js, qr/function ideAgentModelsShow\b/, 'the model catalogue renders into the picker');
like($agent_js, qr/function ideAgentConfigSave\b/, 'a change is saved against the conversation');
like($agent_js, qr/function ideAgentFolderChanged\b/, 'the working folder has its own save');
like($agent_js, qr/function ideAgentArchive\b/, 'a conversation can be archived');
like($agent_js, qr/function ideAgentDelete\b/, 'and deleted from the trash');
like($agent_js, qr/function ideAgentTrashToggle\b/, 'the trash is a view of the rail');
like($agent_js, qr{/manager/coding/config}, 'the pane writes the conversation config route');
like($agent_js, qr{/manager/agents/archive}, 'and the archive route');
like($agent_js, qr{/manager/agents/models}, 'and reads the model catalogue');
like($agent_js, qr/model: panel\.data\('coding_model'\)/, 'a task carries the chosen model');
like($agent_js, qr/folder: panel\.data\('coding_folder'\)/, 'and the chosen working folder');

# ---- the ticked selection and bulk actions ----------------------------------
like($agent_tpl, qr/class="ide_agent_check_all"/, 'the rail has a Select all tick box');
like($agent_tpl, qr/&subs::ui\('Select all'\)/, 'Select all is a translatable label');
like($agent_tpl, qr/ide_agent_bulk_btn ide_agent_bulk_archive/, 'the bulk bar can archive the ticked threads');
like($agent_tpl, qr/ide_agent_bulk_btn ide_agent_bulk_restore/, 'and restore them from the trash');
like($agent_tpl, qr/ide_agent_bulk_btn ide_agent_bulk_delete/, 'and delete them');
like($agent_tpl, qr/class="ide_agent_selected_count"/, 'the bulk bar counts the ticked threads');
like($agent_js, qr/function ideAgentSelectionSync\b/, 'the bulk bar is kept in step with the ticks');
like($agent_js, qr/function ideAgentBulkRun\b/, 'one bulk action acts on the ticked set');
like($agent_js, qr/function ideAgentCheckedList\b/, 'the ticked set is read back as name and host pairs');
like($agent_js, qr/ide_agent_row_check/, 'each row carries its own tick box');
like($agent_js, qr/ide_agent_bulk_archive'\)\.toggle\([^;]*n > 0\)/, 'Archive stays hidden until a thread is ticked');
like($agent_js, qr/ide_agent_bulk_delete, #ide_agent \.ide_agent_bulk_clear'\)\.toggle\(n > 0\)/, 'Delete and Clear stay hidden until a thread is ticked');
like($agent_js, qr/prop\('checked', true\)/, 'a rebuilt row comes back ticked');
like($agent_js, qr/change\.ide_agent.*ide_agent_row_check/, 'ticking a row joins the selection');
like($agent_js, qr/change\.ide_agent.*ide_agent_check_all/, 'Select all ticks every shown row');
like($agent_js, qr/click\.ide_agent.*ide_agent_bulk_archive/, 'the Archive button runs the bulk archive');
like($agent_js, qr/click\.ide_agent.*ide_agent_bulk_delete/, 'the Delete button runs the bulk delete');
like($agent_js, qr/ideAgentBulkRun\('restore', this\)/, 'in the trash the bulk bar restores instead');
like($agent_js, qr/\/manager\/agents\/archive/, 'bulk archive reuses the per-thread archive route');
like($agent_js, qr/\/manager\/agents\/delete/, 'bulk delete reuses the per-thread delete route');
like($agent_js, qr/jawnosArmDelete\(button, run\)/, 'bulk delete arms the button red instead of asking in a dialog');
like($agent_js, qr/function ideAgentDiscardEmpty/, 'leaving an empty started thread discards it');
like($agent_js, qr/data-turns/, 'rows carry their turn count for the empty check');
like($agent_js, qr/ide_agent_sent/, 'a sent message marks the thread as existing');
like($agent_js, qr/function ideAgentRowRemove/, 'a confirmed delete takes the row out at once');
my $del_action = sub_body($misc_ctrl, 'action_37256');
like($del_action, qr/coding_conversation_delete\(\$kind, \$name, \$c->param\('host'\)\)/,
	'the delete route resolves the host the row names, not only the stored one');
my $delete_local = sub_body($coding, 'coding_conversation_delete_local');
ok(index($delete_local, 'agent_registry_forget') < index($delete_local, 'coding_conversation_epoch_bump'),
	'and forgets the registry row before the settings cleanup that could strand it');
my $delete_remote = sub_body($coding, 'coding_conversation_delete');
like($delete_remote, qr/agent_host_forward\b[\s\S]*coding_conversation_delete_local\(\$kind, \$name\)/,
	'a remote delete also forgets the gateway\'s own rail row and choices');
like($delete_local, qr/setting => 'agent_host_' \. \$name, device => 'all'/,
	'delete clears the house-wide stored host row');
like($delete_local, qr/\baccess_v2\b/, 'delete clears the current access-mode setting key');
like($delete_local, qr/setting => 'coding_' \. \$key \. '_' \. \$name, device => 'all'/,
	'per-conversation choices are cleared as house-wide rows too');
my $part30 = source('lib/JawnOS/Manager/Part30.pm');
$part30 =~ s/[^\x00-\x7F]/ /g;
my $adopt = sub_body($part30, 'agent_registry_adopt');
like($adopt, qr/coding_conversation_delete\(\$kind, \$name, undef\)/,
	'the rail listing sweeps empty untitled threads');
like($adopt, qr/agent_adopt_swept_at/, 'throttled to one attempt per name per minute');
like($adopt, qr/_conversation_load\(\$name\)/, 'only when the store really has no turns for it');
like($adopt, qr/probe/i, 'titled rows sweep only when probe-named');
like($agent_host, qr/sub agent_host_agents_forget/, 'the peer-list memo can be busted after a delete');
like($misc_ctrl, qr/scalar \@\{\$transcript\} \? &agent_registry_note/,
	'an empty transcript save does not resurrect a deleted thread');
like($agent_js, qr/ideAgentEmptyShow[\s\S]{0,600}attr\('conversation', ''\)/,
	'emptying the panel forgets its conversation so it cannot re-register');
like($agent_js, qr/indeterminate/, 'Select all shows a partly-ticked list as indeterminate');
like($agent_js, qr/closest\('\.ide_agent_row_menu, \.ide_agent_row_delete, \.ide_agent_row_check'\)/, 'ticking a row does not open that thread');

# ---- the collapsible sidebars ----------------------------------------------
like($files_tpl, qr/id="ide_body"/, 'the file tree and editor share a body');
like($files_tpl, qr/data-ide-sidebar="open"/, 'the window records whether the sidebar is open');
like($files_tpl, qr/\@media \(max-width: 760px\)/, 'a phone breakpoint exists for the tree');
like($files_js, qr/function ideSidebarSet\b/, 'the file sidebar can be hidden');
like($files_js, qr/function ideSidebarToggle\b/, 'the menu button toggles it');
like($agent_tpl, qr{\@media \(max-width: 760px\)}, 'the agent rail follows the same breakpoint');

# ---- routes and the peer half ----------------------------------------------
like($misc_rts, qr{\[37257, 'post', '/manager/agents/archive', 'action_37257'\]}, 'the archive route is registered');
like($misc_rts, qr{\[37573, 'post', '/manager/coding/config', 'action_37573'\]}, 'the conversation config route is registered');
like($misc_rts, qr{\[37574, 'get', '/manager/agents/models', 'action_37574'\]}, 'the model catalogue route is registered');
like($host_rts, qr{/manager/agent/host/archive}, 'the host can archive its own thread');
like($host_rts, qr{/manager/agent/host/delete}, 'and delete it');
like($host_rts, qr{/manager/agent/host/config}, 'and receive the gateway\'s choices');

like($misc_ctrl, qr/sub action_37257\b/, 'the archive action exists');
like($misc_ctrl, qr/sub action_37573\b/, 'the config action exists');
like($misc_ctrl, qr/sub action_37574\b/, 'the models action exists');

# ---- a new thread is in the rail before its first task ---------------------
like($misc_rts, qr{\[37581, 'post', '/manager/agents/open', 'action_37581'\]}, 'the open-a-thread route is registered');
like($misc_ctrl, qr/sub action_37581\b/, 'the open action exists');
my $open = sub_body($misc_ctrl, 'action_37581');
like($open, qr/agent_registry_note\('coding', \$conversation, \[\]\)/, 'it gives a new thread its rail row with no turns yet');
like($open, qr/if \(\$existing\)/, 'a thread that already has a row is left alone');
like($agent_js, qr/function ideAgentRegister\b/, 'the rail registers a new conversation');
like($agent_js, qr{/manager/agents/open}, 'through the open route');
like($agent_js, qr/ideAgentRegister\(name, host\)/, 'the New conversation button registers the thread it starts');
like($agent_js, qr/on\('input\.ide_agent', '\.coding_chat_input'/, 'and the first prompt typed into an unlisted thread registers it');
like($agent_js, qr/ideAgentT\('Untitled conversation'\)/, 'a thread with no title yet reads as Untitled conversation');
like($help, qr/appears in the rail as soon as it is started/, 'the topic says a new thread is listed as soon as it is started');
like($misc_ctrl, qr/coding_conversation_archived/, 'the list carries the archive flag');
like($misc_ctrl, qr/agent_host_forward\(\$host, 'post', '\/manager\/agent\/host\/config'/, 'a remote host receives the config');
like($agent_js, qr/host: panel\.data\('coding_host'\) \|\| 'local'/, 'the config save names the host the thread runs on');
like($misc_ctrl, qr/agent_host_resolve\(\$conversation, undef, \$c->param\('host'\)\)/, 'the config route resolves the host the panel named');
like($misc_ctrl, qr/\$reply->\{'config'\}/, 'and answers with the host\'s own config');
like($misc_ctrl, qr/folder => \$config->\{'folder'\}/, 'the task forwards the working folder to the host');

like($host_ctrl, qr/sub action_41210\b/, 'the host archive action exists');
like($host_ctrl, qr/sub action_41211\b/, 'the host delete action exists');
like($host_ctrl, qr/sub action_41212\b/, 'the host config action exists');

# ---- the conversation settings and the worktree ----------------------------
my $config = sub_body($coding, 'coding_conversation_config');
like($config, qr/coding_model_/, 'the model is stored per conversation');
like($config, qr/coding_thinking_/, 'so is the thinking switch');
like($config, qr/coding_thinking_level_/, 'and its level');
like($config, qr/folder\s*=>/, 'the answer names the working folder');
like($config, qr/thinks\s*=>/, 'and whether the model can reason');

my $folder = sub_body($coding, 'coding_conversation_folder');
like($folder, qr/coding_folder_/, 'the working folder is stored per conversation');
like($folder, qr/Cwd::abs_path/, 'the path is resolved');
like($folder, qr/-d \$abs/, 'and must be a real directory');

my $set = sub_body($coding, 'coding_conversation_config_set');
like($set, qr/folder/, 'the setter accepts a folder');
like($set, qr/coding_thinking_level_/, 'and writes the level');
like($set, qr/agent_host_/, 'and the host');

my $repo = $coding;
like($repo, qr/coding_conversation_folder\(\$conversation\)/, 'the worktree is rooted at the chosen folder');
like($repo, qr/rev-parse', '--show-toplevel'/, 'a git folder is resolved to its repository');
like($repo, qr/return \$folder unless/, 'a folder that is not a git repository is worked in place');
like($repo, qr/\$base_ref = 'origin\/working'/, 'this tree still branches from origin/working');
like($repo, qr/\$base_ref = 'HEAD'/, 'another repository branches from its current commit');

like($loader, qr/coding_conversation_folder\b/, 'the folder helper is in the domain map');
like($loader, qr/coding_conversation_config\b/, 'the config helper is in the domain map');
like($loader, qr/coding_model_thinks\b/, 'the model test is in the domain map');
like($loader, qr/ai_wire_cache_mark\b/, 'the message cache marker is in the transport map');

# ---- the cacheable prompt shape --------------------------------------------
my $part29 = source('lib/JawnOS/Manager/Part29.pm');
my $system = sub_body($part29, 'coding_system_prompt');
unlike($system, qr/Right now it is/, 'the system prompt no longer carries a changing clock');
like($system, qr/Time and timestamps: stored date.times are Unix epoch milliseconds/, 'the stable prefix states the timestamp/zone rule');
like($system, qr/clock_zone_house|America.New_York/, 'and names the house zone source/default');
like($part29, qr/Working folder:/, 'it names the folder the run is in');
like($part29, qr/coding_conversation_folder/, 'read from the conversation');

like($system, qr/never tests_for --staged/,
	'the system prompt overrides the baked --staged rule for this surface');
my $job = sub_body($coding, 'coding_run_job');
like($job, qr/my \$system_full = &Manager::coding_system_prompt\(\$conversation, \{ phase => \$phase \}\)/,
	'the full system prompt is built once for the run');
like($job, qr/my \$system = \$system_full;/, 'and every call sends that same prompt');
unlike($job, qr/system_digest|coding_protocols_call/, 'the head no longer swaps to a digest mid-run');
like($job, qr/\{ role => 'user', content => \$call_win->\{'text'\} \}/,
	'the history is its own message so it can be cached');
like($job, qr/coding_model_window\(\\\@lines/, 'and it is the bounded window, not the whole stream');
like($job, qr/Reply with one actions-batch of every independent read/, 'the instruction is the volatile tail');
like($job, qr/coding_time_line\(\)/, 'the clock rides the tail, not the prefix');

like($ai2, qr/sub ai_wire_cache_mark\b/, 'the wire marks a conversation cache breakpoint');
like($ai2, qr/cache_control => \{ type => 'ephemeral' \}/, 'with the provider\'s ephemeral marker');
like($ai2, qr/ai_wire_cache_mark\(\$provider, \$real, \\\@wire\)/, 'and it is applied to every call');

# ---- the coding agent's own workflow instructions --------------------------
like($help_prompt, qr/Before the commit, run the tests for every file you changed/, 'the prompt sends the agent to the scoped tests before commit');
like($help_prompt, qr/"tests_for --staged" before the commit/, 'and warns that --staged sees nothing before the commit action');
like($help_prompt, qr/bounded number of turns/, 'and states that the turn budget is finite');
my $plat = source('templates/configure/plat_setting_list.html.ep');
like($plat, qr/Turns per run/, 'Plat offers the coding run turn budget');
like($plat, qr/setting="coding_turns"/, 'and saves it as coding_turns');
like($loader, qr/coding_run_turn_max/, 'the turn budget helper is in the domain map');
like($coding, qr/coding_run_turns = 60/, 'the default budget is 60 turns');
like($coding, qr/turn budget without finishing/, 'a capped run says it ran out rather than finishing silently');
like($plat, qr/Minutes per run/, 'Plat offers the coding run wall-clock budget');
like($plat, qr/setting="coding_run_minutes"/, 'and saves it as coding_run_minutes');
like($loader, qr/coding_run_wall_seconds/, 'the wall-clock helper is in the domain map');
like($coding, qr/coding_run_minutes = 30/, 'the default wall-clock budget is 30 minutes');
like($coding, qr/wall-clock budget without finishing/, 'a run that spends the clock says so');

# ---- the conversation's choices are shared and the poll survives a restart --
like($coding, qr/sub coding_conv_setting\b/, 'conversation choices are read house-wide');
like($coding, qr/device => 'all'/, 'and written house-wide');
like($agent_host, qr/device\s*=>\s*'all'/, 'the conversation host is house-wide');
like($agent_host, qr/return 'local' if length \$me && \$host_name eq \$me;/, 'the host machine resolves its own identity as local');
like($misc_ctrl, qr/local_at/, 'a local rail row keeps its peer data');
like($misc_ctrl, qr/\$local->\{'host'\}/, 'when it points at that peer');
like($panels, qr/function codingChatPollRetry\b/, 'a transient poll error retries');
like($panels, qr/coding_poll_errors/, 'with a bounded failure count');
like($panels, qr/errors <= 40/, 'a version-bump restart gets a longer retry window');
like($panels, qr/keeps going in its own process/, 'the panel says the run survives the restart');
like($panels, qr/visibilitychange/, 'and reconnects when the window comes back');
like($panels, qr/r\.error && !r\.state/, 'and a peer error is not read as a dead run');

# ---- the help topic keeps up with the controls -----------------------------
like($help, qr/'Model', 'Access', 'Auto approve', 'Think', 'Level', 'Trash'/, 'the IDE topic names the new controls');
like($help, qr/'Folder'/, 'and the working folder');
like($help, qr/Trash beside the add button/, 'the trash is described in the on-screen words');
like($help, qr/the add button \(New conversation\)/, 'the help names the add-icon New conversation button');
like($help, qr/'Select all', 'Archive', 'Restore', 'Delete', 'Clear'/, 'the IDE topics name the bulk bar controls');
like($help, qr/Select all to tick every conversation shown/, 'and explain that Select all covers the shown rows');
like($help, qr/'Steer the running agent'/, 'the IDE topic names the steer control');
like($help, qr/reads Steer while that run is going/, 'and says the compose button reads Steer during a run');
like($help, qr/While a run is going the button reads Steer/, 'the steps explain Enter steering a live run');
like(source('lib/JawnOS/Routes/manager_agent_host.pm'), qr{/manager/agent/host/steer}, 'the peer rail carries a steer route');

done_testing();

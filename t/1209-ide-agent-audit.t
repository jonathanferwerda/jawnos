# tests-for: public/js/manager/ide_agent.js public/js/manager/coding.js public/js/manager/coding/02_panels.js public/js/manager/websocket/01_message_handler.js lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/AgentHost.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_agent_host.pm lib/JawnOS/Domain/Loader.pm perl/Coding.pl lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_misc11.pm
# covers:    the IDE agent audit - provider-grouped models, a task and run that
#           survive a restart and another device, unconfined tool calls whose full
#           answer is available, folded thinking, Zed-style collapsible subagents,
#           a windowed rail and log, and ordered realtime run frames.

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

require JawnOS::Domain::Coding;

my $root = "$FindBin::Bin/..";

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return defined $body ? $body : '';
}

my $agent_js = source('public/js/manager/ide_agent.js');
my $panels   = source('public/js/manager/coding/02_panels.js');
my $coding_js = source('public/js/manager/coding.js');
my $msg_js   = source('public/js/manager/websocket/01_message_handler.js');
my $coding   = module_source('lib/JawnOS/Domain/Coding.pm');
my $agent_host = source('lib/JawnOS/Domain/AgentHost.pm');
my $host_ctrl = source('lib/JawnOS/Controller/manager_agent_host.pm');
my $misc11   = source('lib/JawnOS/Controller/manager_misc11.pm');
my $host_routes = source('lib/JawnOS/Routes/manager_agent_host.pm');
my $loader   = source('lib/JawnOS/Domain/Loader.pm');
my $worker   = source('perl/Coding.pl');
my $part29   = source('lib/JawnOS/Manager/Part29.pm');

# ---- the model list is grouped by provider ---------------------------------
like($agent_js, qr/function ideAgentModelGroup\b/,
	'a model the catalogue did not stamp still gets a provider');
like($agent_js, qr/m\.group \|\| ideAgentModelGroup\(m\)/,
	'the catalogue group wins, and the fallback fills a missing one');
like($agent_js, qr/optgroup/, 'the picker draws the provider as an optgroup');
like($agent_js, qr/m\.short \|\| m\.name/,
	'under a provider header the option names only the model');
like($agent_js, qr/ollama: 'Ollama \(local\)'/,
	'the fallback names the local provider, not a bare id');

# ---- the ask and the run survive a restart and another device --------------
{
	my $job = sub_body($coding, 'coding_run_job');
	my $user_pushes = () = $job =~ /push \@\{\$remembered\}, \{ role => 'user'/g;
	is($user_pushes, 1, 'the ask joins the thread exactly once');
	like($job, qr/coding_thread_lines\(\$carried, \$remembered, \$task\).*?push \@\{\$remembered\}, \{ role => 'user'.{0,300}?&Manager::coding_conversation_save\(/s,
		'the ask is saved before the first model turn, so a dead worker loses no ask');
	like($job, qr/The ask joins the thread before the model runs/,
		'the reason is written down next to the save');
	like($job, qr/&Manager::agent_registry_note\('coding', \$conversation, \$remembered\)/,
		'and the rail lists a new thread while it is still going');
}
{
	my $set = sub_body($coding, 'coding_conversation_config_set');
	like($set, qr/agent_host_sig\(\)/, 'a local host is stored as this machine\'s signatorial');
	like($set, qr/&subs::agent_host_set\(\$name, \$host\)/, 'the host is written through the host module');
	like($set, qr/lc\(\$host\) eq 'local'/, 'and only the word local is replaced');
}
{
	like($worker, qr/sub coding_fail_orphaned_runs\b/,
		'the worker has a boot repair for an active job left by a dead worker');
	like($worker, qr/states => \['active'\]/, 'it looks for active jobs');
	like($worker, qr/&coding_fail_orphaned_runs\(\$minion\)/, 'and runs it before taking new work');
	like($worker, qr/restarted while this run was in flight/,
		'with a reason the re-opened thread can show');
}
{
	my $misc_ctrl = source('lib/JawnOS/Controller/manager_misc11.pm');
	my $heal = sub_body($misc_ctrl, 'action_37291');
	like($heal, qr/if \(\$host eq 'local'\) \{/,
		'a local run stamps its thread with the machine that ran it');
	like($heal, qr/agent_host_set\(\$conversation, \$mine\)/,
		'so a thread from before the change becomes addressable from another device');
}

# ---- tool calls reach the machine and hand the model everything ------------
{
	my $exec = sub_body($part29, 'coding_execute');
	unlike($exec, qr/\b(?:bwrap|firejail|chroot|unshare|seccomp|nsjail)\b/,
		'tool calls are not confined to an OS sandbox');
	like($exec, qr/\$coding_tool_run->\(\[ '\/bin\/sh', '-c', \$cmd \], \$run_timeout, \$repo, \$ping_tick->\('long run'\)\)/,
		'a run reaches the machine in the run\'s worktree, as the user, under a finite timeout');
	like($coding, qr/our \$coding_step_view_bytes = 1200/,
		'the panel copy is bounded separately from what the model received');
}

# ---- thinking and commands are plain flow; only subagents keep containers ---
like($panels, qr/function codingChatStepDetailText\b/, 'a step can show its whole answer');
like($panels, qr/function codingChatStepToggle\b/, 'and opens from one line');
like($panels, qr/coding_chat_step_detail/, 'the detail is a fold in the log');
like($panels, qr/class="coding_chat_step" style="margin:2px 0;"/,
	'a tool call is a plain line, not a framed container');
unlike($panels, qr/class="coding_chat_step"[^>]*border:1px/,
	'and carries no card border');
like($panels, qr/coding_chat_step_ms/, 'and carries the time it took on its line');
like($panels, qr/function codingChatOpenResults\b/, 'a web step extracts its public result URLs for the Open result buttons');
like($panels, qr/function codingChatOpenResult\b/, 'the button opens the result in the browser');
like($panels, qr/coding_chat_open_result/, 'the button has its own class and click handler');
like($panels, qr/act === 'web_fetch'/, 'a fetch offers its final URL');
like($panels, qr/act === 'web_search'/, 'a search offers each result URL');
like($panels, qr/internetLaunch\(url, 'browse', '', ''\)/, 'it uses the house browser launcher when present');
like($panels, qr/window\.open\(url, '_blank', 'noopener'\)/, 'and falls back to a safe new tab');
like($panels, qr/\^https\?:\\\/\\\//, 'only http(s) URLs are accepted');
like($panels, qr/coding_chat_now_ms/, 'a tool call still running shows its clock on its line');
like($panels, qr/function codingChatDuration\b/, 'a duration reads in one voice across the lines and the stats line');
like($panels, qr/JSON\.stringify\(copy, null, 2\)/,
	'the action is shown as the model sent it, a write\'s whole content included');
like($panels, qr/coding_chat_live_reasoning_toggle/, 'live thinking has its own toggle');
like($panels, qr/coding_chat_live_reasoning" style="white-space:pre-wrap/,
	'and opens with the turn while the answer streams');
like($panels, qr/if \(whyOpen === undefined\) \{ whyOpen = true; \}/,
	'the live thinking starts open until a person closes it');
like($panels, qr/coding_live_reasoning_open/, 'closing it is remembered for that turn');
like($panels, qr/coding_chat_thought_toggle" role="button" tabindex="0" aria-expanded="true"/,
	'a finished turn\'s thinking opens with the log');
like($panels, qr/coding_chat_thought" style="white-space:pre-wrap/,
	'and its body is the flowing text');
like($panels, qr/if \(was === undefined\) \{ was = true; \}/,
	'a click folds it away, and the next one opens it again');
like($panels, qr/coding_chat_thought_frame/, 'a finished turn\'s thinking keeps its wrapper');
like($panels, qr/coding_chat_live_reasoning_frame/, 'and live thinking is wrapped the same way');
unlike($panels, qr/thought_frame" style="[^"]*border:/,
	'but thinking is not drawn as a card container');
unlike($panels, qr/live_reasoning_frame" style="[^"]*border:/,
	'live thinking is not a card either');
unlike($panels, qr/coding_chat_live_text" style="[^"]*background:/,
	'and the streaming answer has no box around it');
unlike($panels, qr/coding_chat_thought" style="[^"]*max-height/,
	'the whole thought flows with the log rather than scrolling in a capped box');
unlike($panels, qr/coding_chat_live_reasoning" style="[^"]*max-height/,
	'live thinking is not capped either');
like($panels, qr/class="coding_chat_subagent_frame"[^>]*border:1px solid var\(--line\)/,
	'a finished subagent keeps its container');
like($panels, qr/class="coding_chat_subagent_row"[^>]*border:1px solid var\(--line\)/,
	'each live child subagent keeps its container');
like($panels, qr/coding_chat_subagent_body" style="display:[^"]*max-height:260px;overflow:auto/,
	'and its body scrolls inside the frame');
like($panels, qr/closest\('\.coding_chat_thought_frame'\)/,
	'the thinking header finds its own wrapper');
like($panels, qr/frame\.find\('\.coding_chat_thought'\)/,
	'and opens the body inside it');
like($panels, qr/closest\('\.coding_chat_subagent_frame'\)/,
	'a subagent header finds its own frame');
like($panels, qr/frame\.find\('\.coding_chat_subagent'\)/,
	'and opens its body inside it');
like($coding_js, qr/class="coding_chat_msg_text"[^>]*height:auto;max-height:none[^>]*border:1px solid var\(--line\)/,
	'inputs and final statements sit in containers that grow with their text');
like($coding_js, qr/background:var\(--chat-bubble-me\)/, 'the person\'s input has its own bubble colour');
like($coding_js, qr/background:var\(--chat-bubble-them\)/, 'and the final statement has the other');

# ---- subagent cards name their thread, model, elapsed time and Stop ---------
like($panels, qr/coding_child_name|sub\.name/, 'a subagent card names its thread');
like($panels, qr/coding_chat_subagent_model/, 'shows the model it runs on');
like($panels, qr/coding_chat_subagent_elapsed/, 'shows its elapsed time');
like($panels, qr/function codingChatSubagentElapsedSpan\b/, 'the elapsed span is shared by live and finished cards');
like($panels, qr/data-live="1"/, 'a running child\'s elapsed clock ticks');
like($panels, qr/coding_chat_subagent_elapsed\[data-live="1"\]/, 'and the one-second tick updates it');
like($panels, qr/coding_chat_subagent_stop/, 'a running child carries a Stop button');
like($panels, qr/slot: slot/, 'Stop asks the server to cancel just that slot');
like($panels, qr/coding_chat_subagent_stop'\)\.length\) \{ return; \}/,
	'and pressing it does not fold the card');

# ---- thinking and subagent frames take the room they are given --------------
like($panels, qr/function codingChatFrameWays\b/, 'a subagent frame can be sized');
like($panels, qr/coding_chat_frame_grip/, 'with a grip to drag it taller');
like($panels, qr/coding_chat_frame_max/, 'and a mark to maximize it');
like($panels, qr/codingChatFrameWays\(frame, head, box\)/, 'a finished subagent takes both');
like($panels, qr/codingChatFrameWays\(row, head, body, fstate\)/, 'and a live child row');
unlike($panels, qr/codingChatFrameWays\(frame, head, body\)/, 'thinking is not a sized frame anymore');
unlike($panels, qr/codingChatFrameWays\(whyFrame, whyHead, whyBody\)/, 'nor is live thinking');
like($panels, qr/coding_subagents_frame_states/, 'whose size survives the row rebuild as it streams');
like($panels, qr/data-coding-frame-default-max/, 'and whose default height survives Show earlier');
like($panels, qr/codingChatFrameSync\(row\)/, 'opening a child row reveals its controls');
like($panels, qr/on\('click', '\.coding_chat_frame_max'/, 'maximizing is delegated, so a restored frame keeps it');
like($panels, qr/on\('mousedown', '\.coding_chat_frame_grip'/, 'and so is the resize grip');

# ---- subagents are Zed-style collapsible cards -----------------------------
like($panels, qr/coding_chat_subagent_head/, 'a live subagent has a header card');
like($panels, qr/coding_chat_subagent_body/, 'and a body that folds away');
like($panels, qr/function codingChatSubagentRowToggle\b/, 'the header opens and closes it');
like($panels, qr/coding_subagents_open/, 'the open set is kept while the batch rebuilds');
like($panels, qr/coding_chat_subagent_chev/, 'the card shows an open/closed mark');
like($panels, qr/coding_chat_subagent_why_toggle/, 'each child\'s reasoning is folded too');

# ---- ordered realtime frames, with the poll as the watchdog -----------------
{
	my @frames;
	no warnings 'redefine';
	local *Websocket::send = sub { push @frames, $_[1]; return 1; };
	my $state = {
		conversation => 'pushconv',
		seq => 7,
		state => 'thinking',
		steps => [ { action => { action => 'read', path => 'a' }, observation => 'a' } ],
		current => { state => 'thinking', live_text => 'hi' },
		updated => 1,
	};
	&subs::coding_run_push(99001, 'pushconv', $state);
	is(scalar @frames, 1, 'a push frame is sent');
	is($frames[0]{'coding_seq'}, 7, 'it carries the snapshot sequence');
	is($frames[0]{'coding_step_start'}, 0, 'the first frame starts at zero');
	is($frames[0]{'coding_steps_len'}, 1, 'and names the step count');
	is(scalar @{ $frames[0]{'coding_steps'} }, 1, 'and carries the new step');
	is($frames[0]{'coding_current'}{'live_text'}, 'hi', 'and the live line');
	ok(exists $frames[0]{'coding_tokens_in'}, 'and the tokens up, so the stats line moves on a push');
	ok(exists $frames[0]{'coding_tokens_out'}, 'and down');
	ok(exists $frames[0]{'coding_started'}, 'and the run clock');
	ok(exists $frames[0]{'coding_cost_text'}, 'and the conversation cost');
	ok(exists $frames[0]{'coding_run_cost_text'}, 'and the run cost beside it');
	push @{ $state->{'steps'} }, { action => { action => 'done' }, observation => 'b' };
	$state->{'seq'} = 8;
	&subs::coding_run_push(99001, 'pushconv', $state);
	is($frames[1]{'coding_step_start'}, 1, 'the next frame is a delta');
	is(scalar @{ $frames[1]{'coding_steps'} }, 1, 'with only the new step');
}
{
	no warnings 'redefine';
	local *subs::setting_setter = sub { 1 };
	local *subs::agent_store_run_save = sub { 1 };
	my $state = { run => 99002, state => 'active' };
	is(&subs::coding_run_state_save(99002, $state), 1, 'the snapshot saves');
	is($state->{'seq'}, 1, 'and gets a sequence');
	&subs::coding_run_state_save(99002, $state);
	is($state->{'seq'}, 2, 'which moves forward on every save');
}
{
	like(sub_body($coding, 'coding_run_view'), qr/seq\s*=>/, 'the poll snapshot carries the sequence');
	like(sub_body($coding, 'coding_run_view'), qr/diff\s*=>\s*&coding_diff_tally/, 'and the worktree line tally');
	like(sub_body($coding, 'coding_run_view'), qr/tokens_in\s*=>/, 'and the tokens up');
	like(sub_body($coding, 'coding_run_view'), qr/tokens_out\s*=>/, 'and down');
	like(sub_body($coding, 'coding_run_view'), qr/model_ms\s*=>/, 'and the model time behind tok/s');
	like(sub_body($coding, 'coding_run_view'), qr/coding_conversation_cost/, 'and the thread\'s estimated cost');
	like(sub_body($coding, 'coding_run_view'), qr/coding_tokens_cost/, 'and the run\'s estimated cost');
	like(sub_body($coding, 'coding_run_spend'), qr/from ai_spend where run = \?/,
		'the token counts include a subagent\'s metered calls');
	like(sub_body($coding, 'coding_run_push'), qr/coding_cost_text/, 'the push carries the conversation cost too');
	like(sub_body($coding, 'coding_run_push'), qr/coding_run_cost_text/, 'and the run cost');
	like(sub_body($coding, 'coding_run_push'), qr/coding_diff\s*=>/, 'and the worktree line tally');
	like(sub_body($coding, 'coding_run_state_save'), qr/\$state->\{'seq'\}/, 'the save advances it');
	like(sub_body($coding, 'coding_run_push'), qr/coding_step_start/, 'the push names the step index');
	like(sub_body($coding, 'coding_run_push'), qr/coding_seq/, 'and the sequence');
	like(sub_body($coding, 'coding_run_push'), qr/coding_current/, 'and the live line');
}
like($msg_js, qr/jawnosCodingRunPushed\(data\['coding_run'\], data\['coding_conversation'\], data\)/,
	'the socket hands the whole frame to the panel');
like($panels, qr/function codingChatPushApply\b/, 'the panel applies a push frame');
like($panels, qr/function codingChatPushWatch\b/, 'and falls back to the poll after ten seconds of silence');
like($panels, qr/coding_step_start/, 'a push delta is placed by its start index');
like($panels, qr/coding_seq/, 'and ordered by the sequence');

# ---- the host relay carries a remote run's frames to the gateway -------------
like($agent_host, qr/sub agent_host_relay\b/, 'the host can relay a frame');
like($agent_host, qr/sub agent_host_relay_subscribe\b/, 'a gateway subscribes for a run');
like($agent_host, qr/sub agent_host_relay_targets\b/, 'and the targets are read per run');
like($agent_host, qr/sub agent_host_relay_forget\b/, 'the subscription is dropped at the end');
like(sub_body($coding, 'coding_run_push'), qr/agent_host_relay\(\$id, \$frame\)/, 'the push relays the frame');
like($host_ctrl, qr/sub action_41213\b/, 'the gateway relay route exists');
like($host_ctrl, qr/agent_host_relay_subscribe\(\$run, \$signatorial\)/, 'the host subscribes the gateway that forwarded');
like($host_ctrl, qr/coding_relay\s*=>\s*1/, 'the relayed frame is marked as a relay');
like($host_routes, qr{/manager/agent/host/relay}, 'the relay route is registered');
like($loader, qr/agent_host_relay\b/, 'the relay helper is in the domain map');
like($panels, qr/coding_relay/, 'the browser accepts a relayed frame');
{
	my %set;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $set{ $a->{'setting'} }; };
	local *subs::setting_setter = sub { my ($a) = @_; $set{ $a->{'setting'} } = $a->{'value'}; 1 };
	local *subs::setting_deleter = sub { my ($a) = @_; delete $set{ $a->{'setting'} }; 1 };
	local *subs::agent_host_sig = sub { 'me' };
	is(&subs::agent_host_relay_subscribe(99003, 'phone'), 1, 'a gateway subscribes');
	is((&subs::agent_host_relay_targets(99003))->[0], 'phone', 'and is first in the target list');
	is(&subs::agent_host_relay_subscribe(99003, 'tablet'), 1, 'a second gateway subscribes');
	is_deeply(&subs::agent_host_relay_targets(99003), ['tablet', 'phone'], 'the newest watcher leads');
	is(&subs::agent_host_relay_subscribe(99003, 'me'), 0, 'the host does not relay to itself');
	&subs::agent_host_relay_forget(99003);
	is_deeply(&subs::agent_host_relay_targets(99003), [], 'forgetting drops the list');
}

# ---- the poll carries only the step tail the panel has not drawn ------------
{
	my $view = sub_body($coding, 'coding_run_view');
	like($view, qr/step_start\s*=>\s*\$from/, 'the view names where its step tail starts');
	like($view, qr/steps_len\s*=>\s*scalar \@\{\$all_steps\}/, 'and how many steps the run has');
	like($view, qr/\@\{\$all_steps\}\[ \$from \.\. \$#\{\$all_steps\} \]/,
		'and slices the list from that step');
	like($misc11, qr/coding_run_view\(\$id, \{ from => \$c->param\('from'\) \}\)/,
		'the poll hands the step count it holds to the view');
	like($host_ctrl, qr/coding_run_view\(\$id, \{ from => \$c->param\('from'\) \}\)/,
		'and a peer-hosted run does the same over the rail');
	like($panels, qr/from: parseInt\(p\.data\('coding_steps_shown'\), 10\) \|\| 0/,
		'the poller sends its own step count');
	like($coding_js, qr/var start = parseInt\(r\.step_start, 10\)/,
		'and the reply is drawn from where it starts');
	like($coding_js, qr/var total = parseInt\(r\.steps_len, 10\)/,
		'with the run total kept for the step count and the batching line');
}

# ---- the history is a window, not a document --------------------------------
like($panels, qr/function codingChatTrim\b/, 'the log keeps a window');
like($panels, qr/coding_chat_earlier/, 'with Show earlier');
like($panels, qr/coding_chat_step_group/, 'a step and its folds are one group');
like($panels, qr/function codingChatLabel\b/, 'a fold label survives a trim');
like($coding_js, qr/codingChatTrim/, 'every message append trims the window');
like($panels, qr/coding_chat_text_budget/, 'the window caps the rendered text, not only the node count');
like($panels, qr/function codingChatAtBottom\b/, 'and only trims above a reader who is following the live end');
like($agent_js, qr/ide_agent_rail_limit/, 'the rail is a window too');
like($agent_js, qr/ide_agent_sig/, 'and skips a rebuild that changes nothing');
like($agent_js, qr/function ideAgentUpdatedSync\b/, 'a moving timestamp is painted in place instead of rebuilding the rail');
like($agent_js, qr/ide_agent_more_button/, 'with Show more');
like($agent_js, qr/ide_agent_host_sig/, 'the host picker is not rebuilt every poll');

# ---- a live run writes a field only when it changed -------------------------
like($panels, qr/function codingChatWrite\b/, 'one writer compares before it touches the DOM');
like($panels, qr/first\.appendData\(text\.slice\(have\.length\)\)/,
	'a streaming field grows by its new tail, not a whole-block rewrite');
like($panels, qr/codingChatWrite\(whyEl, why\)/, 'the live thinking is spliced');
like($panels, qr/codingChatWrite\(saidEl, said\)/, 'and so is the live answer');
like($panels, qr/codingChatWrite\(bar\.find\('\.coding_chat_stats_elapsed'\)/,
	'the one-second clock writes only when its text changes');
like($panels, qr/coding_chat_scan_timer/, 'the panel watcher coalesces its scan');
like($panels, qr/function codingChatNodeCouldMatter\b/,
	'and scans only when a window or a panel was added or removed');
unlike($panels, qr/new MutationObserver\(function \(\) \{ codingChatReap/,
	'a chat write no longer re-queries the whole document');

# ---- the stats line above the composer --------------------------------------
like($panels, qr/function codingChatStatsShow\b/, 'a run snapshot feeds the stats line');
like($panels, qr/function codingChatStatsPaint\b/, 'which paints elapsed, tokens and rate');
like($panels, qr/coding_chat_stats_elapsed/, 'the total elapsed clock');
like($panels, qr/coding_chat_stats_in/, 'tokens up');
like($panels, qr/coding_chat_stats_out/, 'tokens down');
like($panels, qr/coding_chat_stats_rate/, 'and tok/s');
like($panels, qr/setInterval\(function \(\) \{/, 'a one-second tick keeps the clocks moving between snapshots');
like($agent_js, qr/codingChatStatsBegin\(panel\)/, 'the IDE starts the clock with the ask');
like($agent_js, qr/codingChatStatsReset\(panel\)/, 'and clears it when a thread is selected');
like($panels, qr/codingChatStatsBegin\(mount\)/, 'the floating panel starts its clock the same way');

# ---- and the history lives on the server, not in the browser ----------------
like($part29, qr/sub coding_conversation_save\b/, 'the transcript is saved by the coding conversation');
like($coding, qr/our \$coding_step_view_bytes = 1200/, 'the panel copy stays bounded');
{
	my $job = sub_body($coding, 'coding_run_job');
	like($job, qr/role => 'user', content => \$task, run_id => \$id/,
		'each ask turn links to its run id');
	like($job, qr/role => 'assistant', content => \$said, run_id => \$id/,
		'and its answer turn carries the same run id');
}
like($panels, qr/function codingChatThreadShow\b/, 'a thread replays through one renderer');
like($panels, qr/url: '\/manager\/coding\/run'/, 'each past run is fetched for its steps');
like($panels, qr/codingChatStepsShow\(mount, view\.steps\)/,
	'and its thinking, commands and subagents are drawn between the messages');
like($agent_js, qr/codingChatThreadShow\('ide_agent', transcript, host, finish\)/,
	'the IDE uses that replay when a thread is selected');
like($panels, qr/codingChatThreadShow\(mount, \(r && r\.transcript\)/,
	'as does the floating Coding panel');

# ---- server child cards carry the model, name, elapsed time and Stop --------
{
	my $subagent = sub_body($coding, 'coding_run_subagent');
	like($subagent, qr/name    => &coding_child_name/,
		'a child record carries its thread name');
	like($subagent, qr/model   => \(\$opt->\{'model'\} \/\/ ''\)/,
		'and the model it ran on');
	like($subagent, qr/started => &subs::rightNow\(\)/,
		'and when it started');
	like($subagent, qr/coding_child_cancel_requested\(\$child_run, \$child_slot\)/,
		'and checks its own Stop flag between turns');
	my $merge = sub_body($coding, 'coding_child_events_merge');
	like($merge, qr/model     => \(\$ev->\{'model'\}/,
		'the live child stream carries the model');
	like($merge, qr/\$kid->\{'ms'\}/, 'and the elapsed time on done');
	like($subagent, qr/coding_child_cancel_requested/,
		'Stop is per child, not the whole run');
	my $misc = source('lib/JawnOS/Controller/manager_misc11.pm');
	like($misc, qr/coding_child_cancel\(\$id, \$slot\)/,
		'the cancel route passes a slot to the child cancel');
	my $host_cancel = source('lib/JawnOS/Controller/manager_agent_host.pm');
	like($host_cancel, qr/coding_child_cancel\(\$id, \$slot\)/,
		'and a peer-hosted run does the same over the rail');
	like($panels, qr/slot: slot/, 'the browser sends the child slot');
}


done_testing();

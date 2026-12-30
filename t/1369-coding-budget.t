#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Coding2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm perl/help.pl perl/help/code_02_runtime.pl perl/help/topics_configure.pl templates/apps/ide_agent.html.ep templates/apps/coding_chat.html.ep templates/configure/plat_setting_list.html.ep public/js/manager/coding.js public/js/manager/ide_agent.js perl/help/topics_apps.pl
# covers:    The coding run's turn budget is visible to the model, the shell can
#           carry a whole survey in Guard/Off, a long thread compacts itself
#           before a run, and the handoff reads like a checkpoint. `/compact`
#           in the composer runs the same compaction as the button.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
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
use Test::More;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";
sub source { my ($p) = @_; open(my $fh, '<', "$root/$p") or die "$p: $!"; local $/; my $s = <$fh>; close $fh; return $s; }

# --- the turn note names the turn and turns decisive past half ---------------
is(&subs::coding_turn_note(1, 250), 'Turn 1 of 250.',
	'the first turn names itself and the budget');
unlike(&subs::coding_turn_note(125, 250), qr/past half/,
	'exactly half is not past half');
like(&subs::coding_turn_note(126, 250), qr/You are past half the turn budget/,
	'past half says so');
like(&subs::coding_turn_note(126, 250), qr/write what you have now/,
	'and tells the agent to write');
like(&subs::coding_turn_note(126, 250), qr/Do not survey further/,
	'and not to survey');
is(&subs::coding_turn_note(0, 250), '', 'no turn is no note');
is(&subs::coding_turn_note(3, 0), '', 'no budget is no note');

like(&subs::coding_turn_note(61, 60), qr/turn budget for this cycle is spent/,
	'a spent turn cycle says so and asks for a write');
like(&subs::coding_turn_note(1, 60, 61, 240), qr/Run total: 61 of 240 turns\./,
	'the note names the run total against the lifetime cap');
like(&subs::coding_wall_note(120, 1800, 3600, 7200), qr/Run total: 60m of 120m left\./,
	'the wall note names the lifetime time left');
is(&subs::coding_run_turn_lifetime(), 240, 'the lifetime turn cap is four times the cycle');
is(&subs::coding_run_wall_lifetime_seconds(), 120 * 60, 'the lifetime wall cap is four times the cycle');
like(&subs::coding_wall_lifetime_stop_text(7200), qr/120-minute lifetime wall-clock budget across writes/,
	'a spent lifetime says it is across writes');
like(&subs::coding_turn_lifetime_stop_text(240), qr/240-turn lifetime budget across writes/,
	'a spent lifetime turn cap says so too');
like(&subs::coding_cycle_refusal(61, 60, 0, 1800), qr/^refused: the 60-turn budget for this cycle is spent/,
	'the cycle refusal names the spent turn budget');
like(&subs::coding_cycle_refusal(5, 60, 0, 1800), qr/^refused: the 30-minute wall-clock budget for this cycle is spent/,
	'and the spent wall budget');
is(&subs::coding_action_cycle_ok({ action => 'write', path => 'lib/x.pl' }), 1, 'a write is allowed past the cycle');
is(&subs::coding_action_cycle_ok({ action => 'patch', path => 'lib/x.pl' }), 1, 'a patch is allowed past the cycle');
is(&subs::coding_action_cycle_ok({ action => 'read', path => 'lib/x.pl' }), 0, 'a read is refused past the cycle');
is(&subs::coding_action_cycle_ok({ action => 'test' }), 1, 'a test is exempt past the cycle');
is(&subs::coding_action_cycle_ok({ action => 'say', text => 'done' }), 1, 'a final answer is allowed past the cycle');
is(&subs::coding_action_cycle_ok({ action => 'write', path => '.shots/AGENT-CHECKPOINT.md' }), 0,
	'a scratch/checkpoint write does not reset or pass the cycle');

# --- the configured budget is capped at 300 ----------------------------------
{
	local *subs::setting_grabber = sub { '999' };
	is(&subs::coding_run_turn_max(), 300, 'a saved 500 or more is capped at 300');
}
{
	local *subs::setting_grabber = sub { '250' };
	is(&subs::coding_run_turn_max(), 250, 'a saved 250 runs at 250');
}

# --- the wall-clock budget: note, setting, stop wording ----------------------
# --- the wall-clock budget: note, setting, stop wording ----------------------
like(&subs::coding_wall_note(0, 1800), qr/time budget for this cycle is spent/,
	'no time left says the cycle budget is spent and to write');
like(&subs::coding_wall_note(0, 1800), qr/a changed write resets the turn and time budget/,
	'and names what resets it');
is(&subs::coding_wall_note(300, 0), '', 'no wall budget is no note');
like(&subs::coding_wall_note(1700, 1800), qr/Time left in this run: 29m of 30m\./,
	'the note names the time left and the budget');
unlike(&subs::coding_wall_note(1700, 1800), qr/past half/,
	'most of the budget left is not past half');
like(&subs::coding_wall_note(900, 1800), qr/past half the time budget/,
	'past half the time budget says so');
like(&subs::coding_wall_note(900, 1800), qr/write what you have now/,
	'and tells the agent to write');
like(&subs::coding_wall_stop_text(1800), qr/30-minute wall-clock budget without finishing/,
	'a spent wall clock says which budget ran out');
{
	local *subs::setting_grabber = sub { '999' };
	is(&subs::coding_run_wall_seconds(), 240 * 60, 'a saved minutes budget is capped at 240 minutes');
}
{
	local *subs::setting_grabber = sub { '45' };
	is(&subs::coding_run_wall_seconds(), 45 * 60, 'a saved 45 minutes runs at 45 minutes');
}
{
	local *subs::setting_grabber = sub { 'nope' };
	is(&subs::coding_run_wall_seconds(), 30 * 60, 'a bad minutes value falls back to 30 minutes');
}
{
	my $opt = &subs::coding_wall_model_opt({ privacy_scope => 's' }, time() + 40);
	is($opt->{'privacy_scope'}, 's', 'the wall opt keeps the caller options');
	ok($opt->{'request_timeout'} && $opt->{'request_timeout'} <= 40,
		'and clips the model request timeout to the time left');
	is(&subs::coding_wall_model_opt({ request_timeout => 30 }, time() + 600)->{'request_timeout'}, 30,
		'a short caller timeout is left alone');
	is(&subs::coding_wall_model_opt({ request_timeout => 30 }, 0)->{'request_timeout'}, 30,
		'no deadline leaves the options unchanged');
}

# --- a long thread compacts itself before the run ----------------------------
is(&subs::coding_compact_wanted([ ( { role => 'user', content => 'x' } ) x 19 ]), 0,
	'a thread under twenty turns is left alone');
is(&subs::coding_compact_wanted([ ( { role => 'user', content => 'x' } ) x 20 ]), 0,
	'twenty short turns are still left alone');
is(&subs::coding_compact_wanted([ ( { role => 'user', content => 'x' } ) x 24 ]), 1,
	'twenty-four turns compact');
is(&subs::coding_compact_wanted([ ( { role => 'user', content => ('x' x 30_000) } ) x 20 ]), 1,
	'or twenty huge turns do');
is(&subs::coding_compact_wanted([ ( { role => 'user', content => ('x' x 50_000) } ) x 2 ]), 1,
	'a two-turn thread carrying a large log compacts too');
is(&subs::coding_compact_wanted([ ( { role => 'user', content => ('x' x 30_000) } ) x 3 ]), 0,
	'while a small three-turn thread is left alone');
is(&subs::coding_compact_wanted([ ( { role => 'user', content => ('x' x 40_000) } ) x 3 ]), 1,
	'and three turns past the size gate compact');

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/coding_conversation_compact\(\$conversation, \{ force => 1 \}\)/,
	'the run job compacts its own queued thread');
like($coding, qr/coding_compact_wanted\(\$prior\)/,
	'the run job asks whether the thread should compact first');
like($coding, qr/action\s+=> \{ action => 'compact' \}/,
	'and the compaction is a step the person can see');
like($coding, qr/coding_turn_note\(\$cycle_turns, \$turn_max, \$tries, \$turn_lifetime\)/,
	'every run call carries the cycle turn note and the run total');
like($coding, qr/coding_turn_note\(\$child_cycle_turns, \$child_turns, \$turns, \$child_turn_lifetime\)/,
	'and a subagent call carries its own');
like($coding, qr/coding_run_wall_seconds\(\)/, 'the run job reads the wall-clock budget');
like($coding, qr/coding_wall_note\(\$wall_left->\(\), \$wall_budget, \$wall_lifetime_left->\(\), \$wall_lifetime\)/, 'every run call carries the time-left note and the lifetime left');
like($coding, qr/coding_wall_note\(\$child_wall_left->\(\), \$child_wall_budget\)/, 'and every subagent call carries it too');
like($coding, qr/coding_action_progress\(\$action, \$obs\)\s*\)\s*\{\s*\n\s*my \$used = \$wall_budget - \$wall_left->\(\);/, 'a progress write folds the cycle time into the lifetime and resets the cycle');
like($coding, qr/\$cycle_turns = 0;/, 'and resets the cycle turn count');
like($coding, qr/\$wall_lifetime_left->\(\) <= 0/, 'the loop checks the lifetime wall cap');
like($coding, qr/\$tries >= \$turn_lifetime/, 'and the lifetime turn cap');
like($coding, qr/coding_action_cycle_ok\(\$action\)/, 'a spent cycle refuses looks through the cycle-ok predicate');
like($coding, qr/coding_cycle_refusal\(\$cycle_turns, \$turn_max/, 'and names the spent budget');
like($coding, qr/\$child_cycle_turns = 0;/, 'a write child resets its cycle on a progress write too');
like($coding, qr/wall_stop_now/, 'the loop has a wall-clock stop helper');
like($coding, qr/'stop_reason'\}\s*=\s*'wall clock'/, 'a spent wall clock is recorded on the run');
like($coding, qr/wall_deadline => \$wall_deadline->\(\)/, 'tool calls carry the run deadline');
like($coding, qr/wall_deadline => \(\$child_wall_deadline > 0 \? \$child_wall_deadline \+ \$child_wall_extra : 0\)/, 'subagent tool calls carry it too, with the exempt test/land time added back');
like($coding, qr/\$wall_pause->\(sub \{ &coding_await_terminal/, 'a terminal approval wait pauses the wall clock');
like($coding, qr/\$wall_pause->\(sub \{ &coding_await_commit/, 'a commit review wait pauses the wall clock');
my $part29 = source('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/our \$coding_tool_wall_deadline;/, 'the tool runner has a wall-clock deadline');
like($part29, qr/\$timeout = \$left if !\$timeout \|\| \$timeout > \$left;/, 'every tool timeout is clipped to the time left');
like($part29, qr/our \$coding_run_tool_seconds = 600;/, 'the run verb has a finite timeout');
like($part29, qr/our \$coding_team_wait_max = 600;/, 'a team wait has its own 600 s bound');
like($part29, qr/&& !&subs::coding_action_wait\(\$action\)/, 'a team wait is not refused by a spent wall clock');
like($part29, qr/\$coding_tool_run->\(\[ '\/bin\/sh', '-c', \$cmd \], \$run_timeout/, 'and run passes it instead of zero');
like($part29, qr/refused: the run wall-clock budget is spent/, 'a spent wall clock refuses new actions');
like($part29, qr/\$a ne 'test' && \$a ne 'land'/, 'test and land are not refused by a spent wall clock');
like($part29, qr/if \(!\$coding_tool_wall_exempt && defined \$coding_tool_wall_deadline/, 'the shared runner skips the wall clip for an exempt tool');
like($part29, qr/local \$coding_tool_wall_exempt = 1;/, 'test and land set the exempt flag');
is(&subs::coding_action_wait({ action => 'team', do => 'wait' }), 1, 'a team wait is a wait action');
is(&subs::coding_action_wait({ action => 'team', do => 'wait', joins => 2 }), 1, 'a joins wait is a wait action too');
is(&subs::coding_action_wait({ action => 'team', do => 'receive', wait => 30 }), 1, 'receive with wait is a wait action');
is(&subs::coding_action_wait({ action => 'team', do => 'receive' }), 0, 'a plain receive is not a wait');
is(&subs::coding_action_wait({ action => 'team', do => 'peasant', op => 'await' }), 1, 'peasant await is a wait action');
is(&subs::coding_action_wait({ action => 'team', do => 'peasant', op => 'park_and_wait' }), 1, 'peasant park_and_wait is a wait action too');
is(&subs::coding_action_wait({ action => 'team', do => 'peasant', op => 'list' }), 0, 'peasant list is not a wait');
is(&subs::coding_action_wait({ action => 'team', do => 'send' }), 0, 'sending is not a wait');
is(&subs::coding_action_wait({ action => 'read', path => 'x' }), 0, 'a read is not a wait');
is(&subs::coding_action_wait({ actions => [ { action => 'team', do => 'wait' } ] }), 0, 'a wait never batches');
is(&subs::coding_wait_refund(120, 0), 120, 'a wait inside the cap is refunded in full');
is(&subs::coding_wait_refund(120, 1750), 50, 'a wait that crosses the cap refunds only the room left');
is(&subs::coding_wait_refund(120, 1800), 0, 'a wait past the cap is not refunded');
like($coding, qr/\$wall_exempt \+= \$elapsed;/, 'a test run or landing adds its time back to the wall budget');
like($coding, qr/my \$is_wait = &subs::coding_action_wait\(\$action\);/, 'a team wait turn is recognised as idle time');
like($coding, qr/my \$add = &subs::coding_wait_refund\(\$elapsed, \$wait_exempt\);/, 'and refunds its wall time up to the per-run cap');
like($coding, qr/\$tries-- if \$tries > 0;/, 'and frees its turn');
like($coding, qr/\$wall_budget - \(\(time\(\) - \$wall_start\) - \$wall_paused - \$wall_exempt\)/, 'the wall clock subtracts the exempt time');
my $plat = source('templates/configure/plat_setting_list.html.ep');
like($plat, qr/Minutes per run/, 'Plat offers the coding run wall-clock budget');
like($plat, qr/setting="coding_run_minutes"/, 'and saves it as coding_run_minutes');
like(source('lib/JawnOS/Domain/Loader.pm'), qr/coding_run_wall_seconds/, 'the wall-clock helpers are in the domain map');
like(source('perl/help/topics_configure.pl'), qr/Minutes per run/, 'the Configure topic names the wall-clock row');
like(source('perl/help/code_02_runtime.pl'), qr/wall-clock time\s+budget/, 'the prompt says the run has a wall-clock budget');
like($coding, qr/Objective; Requirements; Decisions; Work state; Next move; Files; Context/,
	'the handoff prompt asks for a checkpoint, not a paragraph');

# --- the shell is a turn saver when it is there ------------------------------
{
	local *subs::code_index_enabled = sub { 1 };
	my $guard = help::coding_prompt('guard', 'write');
	like($guard, qr/One terminal call may carry a whole\s+survey/,
		'Guard says one shell call can carry a survey');
	like($guard, qr/chain independent reads with `;`/,
		'and shows how to chain them');
	like($guard, qr/That\s+replaces several turns/,
		'because it saves turns');
	like($guard, qr/A single terminal call can run a whole survey/,
		'and the last word repeats it');
	like($guard, qr/You have a bounded number of turns, and the instruction beside each turn/,
		'the prompt says the turn count is in the instruction');
	like($guard, qr/Past half the\s+budget, write with what you have/,
		'and past half the agent writes rather than surveys');

	my $off = help::coding_prompt('off', 'write');
	like($off, qr/One terminal call may carry a whole\s+survey/,
		'Off carries the same survey rule');
	like($off, qr/There is no guard on rm/, 'and still says nothing is staged');

	my $sandbox = help::coding_prompt('sandbox', 'write');
	unlike($sandbox, qr/whole survey/, 'Sandbox has no shell and no survey rule');
	like($sandbox, qr/Guard or Off/, 'and names the two levels that would give one');
}

# The prompt builder must not turn Guard back into Sandbox: the executor and
# the tool list accept both, so the system prompt has to as well.
like(source('lib/JawnOS/Manager/Part29.pm'),
	qr/\$access = 'sandbox' unless defined \$access && \(\$access eq 'off' \|\| \$access eq 'guard'\)/,
	'the prompt keeps Guard as Guard');

# --- /compact is the same press as the button --------------------------------
my $coding_js = source('public/js/manager/coding.js');
like($coding_js, qr/function codingChatCompact\b/, 'the compaction is one helper');
like($coding_js, qr{/\^\\/compact\$/i\.test\(task\)}, 'a /compact task is recognised');
like($coding_js, qr/codingChatCompact\(panel\);/, 'and runs the helper');
like($coding_js, qr/codingChatAdd\(mount, 'user', task\);/, 'the command is shown as the ask');
like($coding_js, qr{'/manager/coding/compact'}, 'the helper posts to the compact route');

my $ide_js = source('public/js/manager/ide_agent.js');
like($ide_js, qr{/\^\\/compact\$/i\.test\(task\)}, 'the IDE composer recognises /compact');
like($ide_js, qr/codingChatCompact\(panel\)/, 'and calls the same helper');

like(source('templates/apps/ide_agent.html.ep'), qr/class="coding_chat_compact\b/,
	'the IDE bar carries the compact button');
like(source('templates/apps/coding_chat.html.ep'), qr/hint="Type \/compact/,
	'the composer hint names /compact');
unlike(source('templates/apps/coding_chat.html.ep'), qr/placeholder="[^"]*\/compact/,
	'and the placeholder itself stays short');
like(source('templates/configure/plat_setting_list.html.ep'), qr/max="300"/,
	'Plat offers at most 300 turns');

# --- the thread agent's name beside the diff tally and on the claim board ---
is(&subs::coding_agent_name(''), '', 'no conversation is no agent name');
like(source('templates/apps/ide_agent.html.ep'), qr/class="ide_agent_chat_agent"/,
	'the IDE header carries the agent name beside the diff tally');
like(source('templates/apps/coding_chat.html.ep'), qr/class="coding_chat_agent"/,
	'the floating chat header carries it too');
like(source('public/js/manager/coding.js'), qr/function codingChatAgentNameShow\b/,
	'one helper paints the agent name');
like(source('public/js/manager/ide_agent.js'), qr/codingChatAgentNameShow\(p, \(r && r\.agent_name\)/,
	'the thread reply paints it');
like(source('lib/JawnOS/Controller/manager_misc11.pm'),
	qr/agent_name => \(\$kind eq 'coding' \? &subs::coding_agent_name\(\$name\)/,
	'the thread route carries the agent name');
like(source('lib/JawnOS/Domain/Coding.pm'),
	qr/agent_name\s+=> &coding_agent_name\(\$state->\{'conversation'\} \/\/ ''\)/,
	'the run view carries it too');
{
	require File::Temp;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	open(my $fh, '>:raw', "$dir/names.json") or die $!;
	print $fh '{"maeve":{"agent":"mcp:zed/abc123","name":"Maeve"}}';
	close $fh;
	my $board = &subs::intelligence_claim_board(
		raw => { claims => [ { id => '00000001', agent => 'mcp:zed/abc123', task => 't', updated => time() } ],
			overlaps => [], worktrees => [], jobs => [], teams => [], peasants => [] },
		dir => $dir, now => time(), ttl => 3600,
	);
	my $row = $board->{'active'}[0] || {};
	is($row->{'name'}, 'Maeve', 'the claim board shows the agent name instead of the uuid');
	is($row->{'agent'}, 'mcp:zed/abc123', 'and keeps the agent id for the tooltip');
}

my $help = source('perl/help/topics_apps.pl');
like($help, qr/typing \/compact in the composer/,
	'the help topic names the command');
like($help, qr/compacted on its own before the next run/,
	'and the automatic compaction');

done_testing();

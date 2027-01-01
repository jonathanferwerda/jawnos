#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/agent_write.pl lib/JawnOS/Domain/McpSurvey.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/AgentTeams.pm scripts/agent_teams.pl templates/configure/plat_setting_list.html.ep perl/help/topics_configure.pl docs/agent-write-mcp.md
# covers:    the MCP survey budget - every read/run answer names the turns and
#            minutes left before a write is required, the soft line asks for a
#            write, the hard limit refuses read-side tools until a changed write
#            to a tracked or new file resets it (a checkpoint/scratch write, a no-op,
#            dry-run, refused write, claim or write-scope spawn does not), a
#            lifetime ceiling bounds a thread across writes, intent "research"
#            keeps a question-only thread counted but never refused, a third
#            identical request is refused, and the limits come from the
#            Configure -> Plat -> Coding rows

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/McpSurvey.pm";
my $L = subs::mcp_survey_limits({});
is($L->{turns_soft}, 12, 'default soft turn budget is 12');
is($L->{turns_hard}, 30, 'default hard turn budget is 30');
is($L->{minutes_soft}, 10, 'default soft minute budget is 10');
is($L->{minutes_hard}, 25, 'default hard minute budget is 25');
is($L->{turns_total_hard}, 120, 'default lifetime turn cap is four times hard (120)');
is($L->{minutes_total_hard}, 100, 'default lifetime minute cap is four times hard (100)');
is($L->{owner_topups_max}, 4, 'owner top-ups default to four per thread');

my $A = subs::mcp_survey_agent_limits(60, 30);
is($A->{turns_hard}, 60, 'the shared Turns per run setting is the hard turn budget');
is($A->{minutes_hard}, 30, 'the shared Minutes per run setting is the hard minute budget');
is($A->{turns_soft}, 24, 'the soft turn warning is 40 percent of hard');
is($A->{minutes_soft}, 12, 'the soft minute warning is 40 percent of hard');
my $A2 = subs::mcp_survey_agent_limits(30, 45);
is($A2->{turns_hard}, 30, '30 turns sets the MCP hard turn limit');
is($A2->{turns_soft}, 12, 'and its soft turn warning');
is($A2->{minutes_hard}, 45, '45 minutes sets the MCP hard minute limit');
is($A2->{minutes_soft}, 18, 'and its soft minute warning');
is(subs::mcp_survey_agent_limits(9999, 9999)->{turns_hard}, 300, 'a huge shared turn setting is clamped to 300');
is(subs::mcp_survey_agent_limits(1, 9999)->{turns_hard}, 8, 'a tiny shared turn setting is clamped to 8');
is(subs::mcp_survey_agent_limits('bad', 'bad')->{minutes_hard}, 30, 'a bad shared minute setting falls back to 30');
my $AL = subs::mcp_survey_limits(subs::mcp_survey_agent_limits(30, 45));
is($AL->{turns_total_hard}, 120, 'the lifetime turn cap is four times the shared hard limit');
is($AL->{minutes_total_hard}, 180, 'and the lifetime minute cap four times the shared hard limit');
is(subs::mcp_survey_limits({ minutes_soft => 1, minutes_hard => 999 })->{minutes_hard}, 240, 'a hard minute budget is clamped to 240');

my $C = subs::mcp_survey_limits({ turns_soft => 999, turns_hard => 9999, minutes_soft => 'x', minutes_hard => 0 });
is($C->{turns_soft}, 120, 'a huge soft turn budget is clamped to 120');
is($C->{turns_hard}, 300, 'a huge hard turn budget is clamped to 300');
is($C->{minutes_soft}, 10, 'a bad soft minute value falls back to the default');
is($C->{minutes_hard}, 11, 'a hard minute value below soft is pushed above it');
my $C2 = subs::mcp_survey_limits({ turns_soft => 20, turns_hard => 5 });
is($C2->{turns_hard}, 21, 'a hard turn budget not above soft is pushed above it');
my $CT = subs::mcp_survey_limits({ turns_soft => 2, turns_hard => 5, turns_total => 9, minutes_soft => 1, minutes_hard => 25, minutes_total => 60 });
is($CT->{turns_total_hard}, 9, 'a saved total turn row sets the lifetime cap');
is($CT->{minutes_total_hard}, 60, 'a saved total minute row sets the lifetime cap');
is(subs::mcp_survey_limits($CT)->{turns_total_hard}, 9, 'limits on an already-computed limits hash keeps the configured total');
my $CT2 = subs::mcp_survey_limits({ turns_soft => 2, turns_hard => 5, turns_total => 3, minutes_soft => 1, minutes_hard => 25, minutes_total => 5 });
is($CT2->{turns_total_hard}, 6, 'a total turn cap at or below hard is pushed above it');
is($CT2->{minutes_total_hard}, 26, 'a total minute cap at or below hard is pushed above it');
is(subs::mcp_survey_limits({ owner_topups => 2 })->{owner_topups_max}, 2, 'an owner top-up count is read from the raw row');
is(subs::mcp_survey_limits({ owner_topups_max => 99 })->{owner_topups_max}, 20, 'owner top-ups are clamped at 20');
is(subs::mcp_survey_limits({ owner_topups => 0 })->{owner_topups_max}, 0, 'zero disables owner top-ups');
is(subs::mcp_survey_limits({})->{agent_grants_max}, 2, 'agent survey allowances default to two per thread');
is(subs::mcp_survey_limits({ agent_grants => 0 })->{agent_grants_max}, 0, 'zero disables agent survey allowances');
is(subs::mcp_survey_limits({ agent_grants_max => 99 })->{agent_grants_max}, 6, 'agent survey allowances are clamped at six');
is(subs::mcp_survey_limits({})->{leader_grants_max}, 4, 'team-leader survey extensions default to four per thread');
is(subs::mcp_survey_limits({ leader_grants => 0 })->{leader_grants_max}, 0, 'zero disables team-leader survey extensions');
is(subs::mcp_survey_limits({ leader_grants_max => 99 })->{leader_grants_max}, 8, 'team-leader survey extensions are clamped at eight');

my $base_limits = { turns_soft => 3, turns_hard => 5, minutes_soft => 10, minutes_hard => 25, turns_total => 20, minutes_total => 100 };
my $cyc = subs::mcp_survey_cycle_limits({ grant_turns => 2, grant_minutes => 6 }, $base_limits);
is($cyc->{turns_hard}, 7, 'a cycle grant raises the hard turn limit');
is($cyc->{minutes_hard}, 31, 'and the hard minute limit');
is($cyc->{turns_soft}, 5, 'and shifts the soft turn warning by the same grant');
is($cyc->{minutes_soft}, 16, 'and the soft minute warning');
is($cyc->{turns_total_hard}, 20, 'without changing the lifetime turn cap');
is($cyc->{minutes_total_hard}, 100, 'or the lifetime minute cap');
my $rec = subs::mcp_survey_allowance_recommend({}, { files => 2, chunks => 50 });
is($rec->{turns}, 12, 'two files and fifty chunks recommend 12 turns');
is($rec->{minutes}, 7, 'and 7 minutes');
my $rec_cap = subs::mcp_survey_allowance_recommend({}, { files => 100, chunks => 100000 });
is($rec_cap->{turns}, 15, 'the turn recommendation is bounded to half the hard window');
is($rec_cap->{minutes}, 12, 'and the minute recommendation too');
my $spent = { turns => 5, started => 100, last => 100, intent => 'build', total => 5, spent => 0 };
my $fresh = { turns => 1, started => 100, last => 100, intent => 'build', total => 1, spent => 0 };
my $lg1 = subs::mcp_survey_leader_grant($spent, 100, $base_limits, 3, 7);
is($lg1->{ok}, 1, 'a team leader can grant a spent member an extension');
is($lg1->{turns}, 3, 'with the requested turns');
is($lg1->{minutes}, 7, 'and minutes');
is($lg1->{grants}, 1, 'counting one leader grant');
is($lg1->{grants_left}, 3, 'with three left');
is($lg1->{state}{leader_turns}, 3, 'stored as a thread-wide leader turn extension');
is($lg1->{state}{leader_minutes}, 7, 'and minute extension');
is(subs::mcp_survey_refusal($lg1->{state}, $base_limits, 100), '', 'the leader extension reopens the spent cycle');
my $lg_cyc = subs::mcp_survey_cycle_limits($lg1->{state}, $base_limits);
is($lg_cyc->{turns_hard}, 8, 'the leader extension raises the cycle hard turn limit');
is($lg_cyc->{turns_soft}, 6, 'and the soft turn warning');
is($lg_cyc->{minutes_hard}, 32, 'and the cycle hard minute limit');
my $lg_life = subs::mcp_survey_lifetime_allowance($lg1->{state}, $base_limits);
is($lg_life->{turns_hard}, 23, 'and extends the overall turn cap by the same turns');
is($lg_life->{minutes_hard}, 107, 'and the overall minute cap by the same minutes');
my $lg_default = subs::mcp_survey_leader_grant($spent, 100, $base_limits);
is($lg_default->{turns}, 2, 'an unquantified leader grant defaults to half a hard turn window');
is($lg_default->{minutes}, 12, 'and half a hard minute window');
my $lg_keep = subs::mcp_survey_step($lg1->{state}, 'progress', 200, 5);
is($lg_keep->{leader_turns}, 3, 'a progress write keeps the leader extension');
is($lg_keep->{leader_grants}, 1, 'and its grant count');
my $lg_maxed = { %{ $lg1->{state} }, leader_grants => 4 };
my $lg_over = subs::mcp_survey_leader_grant($lg_maxed, 100, $base_limits, 1, 1);
is($lg_over->{ok}, 0, 'no leader extension remains past the per-thread cap');
like($lg_over->{error}, qr/no team-leader survey extension remains/, 'naming the spent grant count');
is($lg_over->{state}, $lg_maxed, 'and leaving the state ref unchanged');
my $lg_res = subs::mcp_survey_leader_grant({ %{ $spent }, intent => 'research' }, 100, $base_limits, 1, 1);
is($lg_res->{ok}, 0, 'a research thread needs no leader extension');
my $lg_lead = subs::mcp_survey_leader_grant({ %{ $spent }, intent => 'leader' }, 100, $base_limits, 1, 1);
is($lg_lead->{ok}, 0, 'a team leader needs no leader extension');
my $lg_clamp = subs::mcp_survey_leader_grant($spent, 100, $base_limits, 99, 99);
is($lg_clamp->{turns}, 5, 'a leader grant is clamped to one hard turn window');
is($lg_clamp->{minutes}, 25, 'and one hard minute window');


my $notyet = subs::mcp_survey_agent_grant($fresh, 100, $base_limits, { files => 2, chunks => 50 });
is($notyet->{ok}, 0, 'an allowance is refused before the current cycle is spent');
like($notyet->{error}, qr/not spent yet \(4 turns and 25 min left\)/, 'naming the remaining current allowance');
is($notyet->{state}, $fresh, 'and leaving the state ref unchanged');
my $g1 = subs::mcp_survey_agent_grant($spent, 100, $base_limits, { files => 2, chunks => 50 });
is($g1->{ok}, 1, 'a spent cycle gets an allowance');
is($g1->{turns}, 2, 'bounded to half the hard turn window');
is($g1->{minutes}, 7, 'and the recommended minute allowance');
is($g1->{grants}, 1, 'counting one request');
is($g1->{grants_left}, 1, 'with one left');
is($g1->{lifetime_turns_hard}, 20, 'not extending the lifetime turn cap');
is($g1->{state}{grant_turns}, 2, 'adding the grant to the cycle state');
is($g1->{state}{grant_minutes}, 7, 'on both axes');
is(subs::mcp_survey_refusal($g1->{state}, $base_limits, 100), '', 'the granted cycle allows more reads');
my $g1read = subs::mcp_survey_step($g1->{state}, 'read', 106, 5);
is($g1read->{turns}, 6, 'a read spends a granted turn');
is($g1read->{grant_turns}, 2, 'and keeps the granted turns');
is($g1read->{grants}, 1, 'and the request count');
my $notspent2 = subs::mcp_survey_agent_grant($g1->{state}, 100, $base_limits, { files => 1, chunks => 0 });
is($notspent2->{ok}, 0, 'a second request waits until the granted allowance is spent');
like($notspent2->{error}, qr/not spent yet \(2 turns and 32 min left\)/, 'naming the granted allowance left');
my $spent2 = { %{ $g1->{state} }, turns => 7 };
my $g2 = subs::mcp_survey_agent_grant($spent2, 100, $base_limits, { files => 1, chunks => 0 });
is($g2->{ok}, 1, 'a second request after that is granted');
is($g2->{grants}, 2, 'counting two requests');
is($g2->{grants_left}, 0, 'with none left');
my $spent3 = { %{ $g2->{state} }, turns => 9 };
my $g3 = subs::mcp_survey_agent_grant($spent3, 100, $base_limits, { files => 1, chunks => 0 });
is($g3->{ok}, 0, 'a third request is refused by the per-thread cap');
like($g3->{error}, qr/no agent survey allowance remains for this thread \(2 of 2 used\)/, 'naming the cap');
my $research_g = subs::mcp_survey_agent_grant({ turns => 5, started => 100, last => 100, intent => 'research', total => 5 }, 100, $base_limits, { files => 1 });
is($research_g->{ok}, 0, 'a research thread needs no allowance');
like($research_g->{error}, qr/research thread/, 'and says so');
my $lifetime_g = subs::mcp_survey_agent_grant({ turns => 5, started => 100, last => 100, total => 20 }, 100, $base_limits, { files => 1 });
is($lifetime_g->{ok}, 0, 'a lifetime-spent thread gets no allowance');
like($lifetime_g->{error}, qr/overall survey budget spent/, 'and is told the lifetime cap cannot be extended');
my $clamped_g = subs::mcp_survey_agent_grant({ turns => 5, started => 100, last => 100, total => 19 }, 100, $base_limits, { files => 2, chunks => 50 });
is($clamped_g->{ok}, 1, 'a grant is clamped to the remaining lifetime allowance');
is($clamped_g->{turns}, 1, 'with one lifetime turn left it grants one turn');
my $off_g = subs::mcp_survey_agent_grant($spent, 100, { %$base_limits, agent_grants => 0 }, { files => 1 });
is($off_g->{ok}, 0, 'zero agent grants disables the request');
my $progressed = subs::mcp_survey_step($g1->{state}, 'progress', 200, 5);
is($progressed->{grant_turns}, 0, 'a changed write clears the cycle grant');
is($progressed->{grants}, 1, 'but keeps the request count for the thread');
my $owner_reset = subs::mcp_survey_owner_turn_reset($g1->{state}, 100 + 20 * 60);
is($owner_reset->{grant_turns}, 0, 'an idle owner reset clears the cycle grant');
is($owner_reset->{grants}, 1, 'and keeps the request count');
my $owner_topup = subs::mcp_survey_owner_grant({ %{ $g1->{state} }, total => 9 }, 120, $base_limits);
is($owner_topup->{grant_turns}, 0, 'an owner top-up opens a cycle without the old grant');
is($owner_topup->{grants}, 1, 'and keeps the request count');

my $sum = subs::mcp_survey_summary({ turns => 2, started => 100, last => 100, intent => 'build', total => 9, spent => 3 }, 220);
is($sum->{turns}, 9, 'the landing summary carries the lifetime turn total');
is($sum->{minutes}, 5, 'and the lifetime minutes spent reading');
is($sum->{cycle_turns}, 2, 'with the current cycle turns');
is($sum->{topups}, 0, 'and the owner top-ups used');
is($sum->{intent}, 'build', 'and the declared intent');
my $rsum = subs::mcp_survey_summary({ turns => 1, started => 100, last => 100, intent => 'research', total => 4, spent => 0, topups => 1 }, 160);
is($rsum->{intent}, 'research', 'a research thread summary keeps its intent');
is($rsum->{minutes}, 1, 'and rounds its minutes to one decimal');
is($rsum->{topups}, 1, 'and keeps its top-ups');
is(subs::mcp_survey_summary(undef, 220)->{turns}, 0, 'an absent survey state has no turns');

is(subs::mcp_survey_tool_kind('jawnos_write', {}), 'progress', 'a write keeps the legacy progress label so old scripts understand it');
is(subs::mcp_survey_tool_kind('jawnos_patch', {}), 'progress', 'a patch keeps it too');
is(subs::mcp_survey_tool_kind('jawnos_cat', { mode => 'write' }), 'progress', 'jawnos_cat write mode gets the progress label like write and patch');
is(subs::mcp_survey_tool_kind('jawnos_cat', { mode => 'append' }), 'progress', 'jawnos_cat append mode is progress too');
is(subs::mcp_survey_tool_kind('jawnos_cat', { content => 'x' }), 'progress', 'jawnos_cat with content defaults to append progress');
is(subs::mcp_survey_tool_kind('jawnos_cat', { mode => 'read' }), 'read', 'jawnos_cat read mode is a survey read, never progress');
is(subs::mcp_survey_tool_kind('jawnos_cat', {}), 'read', 'jawnos_cat with no content or mode defaults to read mode');
is(subs::mcp_survey_tool_kind('jawnos_claim', { action => 'claim' }), 'none', 'a claim is neutral bookkeeping, not a reset');
is(subs::mcp_survey_tool_kind('jawnos_claim', { action => 'message' }), 'none', 'a claim message is neutral too');
is(subs::mcp_survey_tool_kind('spawn_agent', { scope => 'write' }), 'read', 'a write-scope subagent is a survey turn, not a reset');
is(subs::mcp_survey_tool_kind('spawn_agent', {}), 'read', 'a read-scope subagent is a read');
is(subs::mcp_survey_tool_kind('jawnos_read', {}), 'read', 'a read is a read');
is(subs::mcp_survey_tool_kind('jawnos_run', {}), 'read', 'a run is a read');
is(subs::mcp_survey_tool_kind('jawnos_run', { command => 'git commit -m "msg"' }), 'progress',
	'a jawnos_run git commit is a progress candidate');
is(subs::mcp_survey_tool_kind('jawnos_run', { command => 'git status' }), 'read',
	'a plain git status run is still a survey read');
is(subs::mcp_survey_tool_kind('jawnos_run', { command => 'git commit --dry-run' }), 'read',
	'a git commit dry run is a survey read, never progress');
is(subs::mcp_survey_git_commit('cd /x && git add -A && git commit -q -m "msg"'), 1,
	'a chained git commit command is recognised');
is(subs::mcp_survey_git_commit('git -C dir commit --amend --no-edit'), 1,
	'a git commit with global options is recognised');
is(subs::mcp_survey_git_commit('/usr/bin/git commit -m x'), 1,
	'an absolute git path is recognised');
is(subs::mcp_survey_git_commit('FOO=1 git commit -m x'), 1,
	'an environment prefix still invokes git commit');
is(subs::mcp_survey_git_commit('git commit -m "--dry-run"'), 1,
	'a message value that looks like an option is still a commit');
is(subs::mcp_survey_git_commit('git log --grep "git commit"'), 0,
	'a git log search for git commit is not a commit');
is(subs::mcp_survey_git_commit('echo git commit'), 0,
	'an echo that mentions git commit is not a commit');
is(subs::mcp_survey_git_commit('git commit --dry-run'), 0,
	'a git commit dry run is not a commit');
is(subs::mcp_survey_git_commit('git commit --help'), 0,
	'a git commit help is not a commit');
is(subs::mcp_survey_git_commit('git commit-graph write'), 0,
	'git commit-graph is not a commit');
is(subs::mcp_survey_git_commit(undef), 0, 'an absent command is not a commit');
is(subs::mcp_survey_commit_progress({ ok => 1, text => '[working abc1234] survey commit' }), 1,
	'a successful git commit is progress even with -q empty output');
is(subs::mcp_survey_commit_progress({ ok => 0, text => 'nothing to commit, working tree clean' }), 0,
	'a failed git commit is not progress');
is(subs::mcp_survey_commit_progress({ ok => 1, text => "On branch working\nnothing to commit, working tree clean\n" }), 0,
	'git reporting nothing to commit is not progress');
is(subs::mcp_survey_commit_progress({ ok => 1, text => 'no changes added to commit (use "git add")' }), 0,
	'no staged changes is not progress');
is(subs::mcp_survey_tool_kind('jawnos_privacy_scope', {}), 'none', 'the scope tool is neutral');
is(subs::mcp_survey_tool_kind('jawnos_survey', {}), 'none', 'jawnos_survey is neutral so a spent thread can ask');
is(subs::mcp_survey_repeat_key('jawnos_survey', { reason => 'x' }), '', 'a survey request is not repeat-tracked');
is(subs::mcp_survey_tool_kind('jawnos_time', {}), 'none', 'the clock tool is neutral');
is(subs::mcp_survey_tool_kind('jawnos_land', {}), 'none', 'the landing tool is neutral bookkeeping and exempt from the survey budget');
is(subs::mcp_survey_tool_kind('jawnos_tests', { run => 1 }), 'none', 'running tests is exempt from the survey budget');
is(subs::mcp_survey_tool_kind('jawnos_tests', { run => 0 }), 'read', 'listing tests is still a survey read');
is(subs::mcp_survey_exempt_time('jawnos_land', {}), 1, 'landing time is exempt from the survey clock');
is(subs::mcp_survey_exempt_time('jawnos_tests', { run => 1 }), 1, 'test-run time is exempt from the survey clock');
is(subs::mcp_survey_exempt_time('jawnos_tests', { run => 0 }), 0, 'a test list is not clock-exempt');
is(subs::mcp_survey_exempt_time('jawnos_read', {}), 0, 'a read is not clock-exempt');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'wait' }), 1, 'a team wait is a blocking wait');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'wait', joins => 2 }), 1, 'a wait for joiners is a blocking wait too');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'receive', wait => 30 }), 1, 'receive with wait is a blocking wait');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'receive' }), 0, 'a plain receive reads the mailbox and is not a wait');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'peasant', op => 'await' }), 1, 'peasant await is a blocking wait');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'peasant', op => 'park_and_wait' }), 1, 'peasant park_and_wait is a blocking wait too');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'peasant', op => 'list' }), 0, 'peasant list is not a wait');
is(subs::mcp_survey_team_wait('jawnos_team', { action => 'list' }), 0, 'a team list is not a wait');
is(subs::mcp_survey_team_wait('jawnos_team', {}), 0, 'an actionless jawnos_team call defaults to list and is not a wait');
is(subs::mcp_survey_team_wait('jawnos_claims', { action => 'inbox' }), 0, 'a claims inbox is not a wait');
is(subs::mcp_survey_tool_kind('jawnos_team', { action => 'wait' }), 'none', 'a team wait is exempt from the survey budget');
is(subs::mcp_survey_tool_kind('jawnos_team', { action => 'receive' }), 'read', 'a plain receive is still a survey read');
is(subs::mcp_survey_tool_kind('jawnos_team', { action => 'receive', wait => 20 }), 'none', 'receive with wait is exempt');
is(subs::mcp_survey_tool_kind('jawnos_team', { action => 'peasant', op => 'await' }), 'none', 'peasant await is exempt');
is(subs::mcp_survey_exempt_time('jawnos_team', { action => 'wait' }), 1, 'a team wait does not spend survey minutes');
is(subs::mcp_survey_exempt_time('jawnos_team', { action => 'list' }), 0, 'a team list still does');
is(subs::mcp_survey_repeat_key('jawnos_team', { action => 'wait', id => 'web' }), '', 'a team wait is not repeat-tracked');
is(subs::mcp_survey_loiter_wait('jawnos_loiter', { for => 'message' }), 1, 'a loiter wait is a blocking wait');
is(subs::mcp_survey_loiter_wait('jawnos_read', {}), 0, 'a read is not a loiter wait');
is(subs::mcp_survey_exempt_time('jawnos_loiter', { for => 'time', seconds => 5 }), 1, 'loiter time is exempt from the survey clock');
is(subs::mcp_survey_exempt_time('jawnos_loiter', { for => 'file', path => 'x' }), 1, 'loiter file time is exempt too');
is(subs::mcp_survey_tool_kind('jawnos_loiter', { for => 'landing' }), 'none', 'loiter is exempt from the survey budget');
is(subs::mcp_survey_repeat_key('jawnos_loiter', { for => 'time', seconds => 5 }), '', 'a loiter wait is not repeat-tracked');

my $jp_true = JSON::PP::true;
my $jp_false = JSON::PP::false;
is(subs::mcp_survey_write_progress({ ok => $jp_true, files => [ { changed => $jp_true, ignored => $jp_false } ] }), 1,
	'a changed tracked write is progress');
is(subs::mcp_survey_write_progress({ ok => $jp_true, files => [ { new => $jp_true, changed => $jp_true, ignored => $jp_false } ] }), 1,
	'a new file in a worktree is progress even though git does not track it yet');
is(subs::mcp_survey_write_progress({ ok => $jp_true, files => [ { new => $jp_true, ignored => $jp_false } ] }), 1,
	'a created file counts as progress by its new flag alone');
is(subs::mcp_survey_write_progress({ ok => $jp_true, files => [ { new => $jp_true, ignored => $jp_true } ] }), 0,
	'but a new gitignored scratch file still does not');
is(subs::mcp_survey_write_progress({ ok => $jp_true, files => [ { changed => $jp_true, ignored => $jp_true } ] }), 0,
	'a changed gitignored scratch write is not progress');
is(subs::mcp_survey_write_progress({ ok => $jp_true, files => [ { changed => $jp_false, ignored => $jp_false } ] }), 0,
	'a no-op write is not progress');
is(subs::mcp_survey_write_progress({ ok => $jp_false, error => 'refused' }), 0,
	'a refused write is not progress');
is(subs::mcp_survey_write_progress({ ok => $jp_true, dry_run => $jp_true, files => [ { changed => $jp_true, ignored => $jp_false } ] }), 0,
	'a dry-run is not progress');

my $st = subs::mcp_survey_step(undef, 'read', 1000, 5);
is($st->{turns}, 1, 'the first read is turn 1');
is($st->{started}, 1000, 'the clock starts at the first read');
$st = subs::mcp_survey_step($st, 'read', 1003, 5);
is($st->{turns}, 1, 'a parallel read within the gap is the same turn');
$st = subs::mcp_survey_step($st, 'read', 1010, 5);
is($st->{turns}, 2, 'a read after the gap is a new turn');
is($st->{started}, 1000, 'the clock does not move on later turns');
my $rst = subs::mcp_survey_step($st, 'progress', 1011, 5);
is($rst->{turns}, 0, 'progress resets the turns');
is($rst->{started}, 0, 'progress resets the clock');
is($rst->{intent}, 'build', 'progress returns the thread to build');
is($st->{total}, 2, 'the lifetime turn total counts the read turns');
is($rst->{total}, 2, 'progress does not clear the lifetime turn total');
ok($rst->{spent} > 0, 'progress folds the cycle into lifetime spent minutes');

# --- a test run or a landing pauses the survey clock -------------------------
{
	my $cycle = subs::mcp_survey_step(undef, 'read', 1000, 5);
	my $paused = subs::mcp_survey_pause($cycle, 60);
	is($paused->{started}, 1060, 'a pause advances the cycle start by the elapsed seconds');
	is($paused->{last}, 1060, 'and the last-call stamp');
	is($cycle->{started}, 1000, 'and does not mutate the old state');
	is(subs::mcp_survey_minutes_used($paused, 1120), 1, 'a 60s exempt call does not count its wall time as surveying');
	is(subs::mcp_survey_minutes_used($cycle, 1120), 2, 'the same 60s not paused would count');
	is(subs::mcp_survey_pause({ turns => 0, started => 0, last => 0, total => 0, spent => 0 }, 60)->{started}, 0,
		'a fresh or post-progress cycle is not paused');
	is(subs::mcp_survey_pause($cycle, 0)->{started}, 1000, 'a zero-second pause changes nothing');
}

my $lim = { turns_soft => 3, turns_hard => 5, minutes_soft => 10, minutes_hard => 25 };
is(subs::mcp_survey_verdict({ turns => 2, started => 100, last => 100, intent => 'build' }, $lim, 200), 'ok', 'below both limits is ok');
is(subs::mcp_survey_verdict({ turns => 3, started => 100, last => 100, intent => 'build' }, $lim, 200), 'soft', 'at the soft turn limit is soft');
is(subs::mcp_survey_verdict({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 200), 'hard', 'at the hard turn limit is hard');
is(subs::mcp_survey_verdict({ turns => 1, started => 100, last => 100, intent => 'build' }, $lim, 100 + 10 * 60), 'soft', 'at the soft minute limit is soft');
is(subs::mcp_survey_verdict({ turns => 1, started => 100, last => 100, intent => 'build' }, $lim, 100 + 25 * 60), 'hard', 'at the hard minute limit is hard');
is(subs::mcp_survey_verdict({ turns => 99, started => 100, last => 100, intent => 'research' }, $lim, 100 + 99 * 60), 'research', 'research never trips a limit');
is(subs::mcp_survey_verdict({ turns => 0, started => 0, last => 0, intent => 'build', total => 20 }, $lim, 200), 'hard',
	'the lifetime turn total trips hard even with a fresh cycle');
is(subs::mcp_survey_verdict({ turns => 0, started => 0, last => 0, intent => 'build', spent => 100 }, $lim, 200), 'hard',
	'the lifetime spent minutes trip hard too');
like(subs::mcp_survey_refusal({ turns => 0, started => 0, last => 0, intent => 'build', total => 20 }, $lim, 200),
	qr/overall survey budget/, 'the lifetime refusal names the overall budget');

like(subs::mcp_survey_note({ turns => 2, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/^Survey: 3 turns and 24 min left before a write is required/,
	'a read answer names the turns and minutes left');
like(subs::mcp_survey_note({ turns => 3, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/^Survey low: 2 turns and 24 min left before a write is required/,
	'the soft line names what is left and asks for a write');
like(subs::mcp_survey_note({ turns => 4, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/a changed write to a tracked or new file resets it/, 'the note says what resets the budget');
like(subs::mcp_survey_note({ turns => 1, started => 100, last => 100, intent => 'research' }, $lim, 160),
	qr/^Survey \(research\): 1 turns and 1 min surveyed; no write is required/,
	'a research thread is told its totals and that no write is required');
is(subs::mcp_survey_refusal({ turns => 4, started => 100, last => 100, intent => 'build' }, $lim, 160), '',
	'no refusal below the hard limit');
like(subs::mcp_survey_refusal({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/^refused: survey budget spent \(5 turns and 1 min without a write\)/,
	'the hard refusal names the numbers');
like(subs::mcp_survey_refusal({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/intent "research"/, 'the refusal names the research declaration');

# --- an owner turn / long-op idle reopens the cycle window -----------------
{
	local $subs::mcp_survey_owner_turn_gap = 600;
	my $busy = { turns => 5, started => 100, last => 100, intent => 'build', total => 9, spent => 0 };
	my $idle = subs::mcp_survey_owner_turn_reset($busy, 100 + 20 * 60);
	is(ref $idle, 'HASH', 'a long idle returns a state');
	isnt($idle, $busy, 'a long idle returns a fresh state ref');
	is($idle->{turns}, 0, 'owner-turn reset clears cycle turns');
	is($idle->{started}, 0, 'owner-turn reset clears the cycle clock');
	is($idle->{last}, 0, 'owner-turn reset clears last');
	is($idle->{total}, 9, 'owner-turn reset preserves lifetime turn total');
	is($idle->{spent}, 20, 'owner-turn reset folds the cycle minutes into lifetime spent');
	is($idle->{intent}, 'build', 'owner-turn reset stays a build thread');
	my $quick = subs::mcp_survey_owner_turn_reset($busy, 100 + 120);
	is($quick, $busy, 'a short gap does not reset (same state ref)');
	my $fresh = { turns => 0, started => 0, last => 0, intent => 'build', total => 9, spent => 3 };
	is(subs::mcp_survey_owner_turn_reset($fresh, 5000), $fresh, 'a fresh/post-progress cycle is unchanged');
	my $res = { turns => 9, started => 100, last => 100, intent => 'research', total => 9, spent => 0 };
	is(subs::mcp_survey_owner_turn_reset($res, 100 + 99 * 60), $res, 'research threads are unchanged');
	my $lim2 = { turns_soft => 3, turns_hard => 5, minutes_soft => 10, minutes_hard => 25 };
	my $hard_cycle = { turns => 5, started => 100, last => 100, intent => 'build', total => 9, spent => 0 };
	like(subs::mcp_survey_refusal($hard_cycle, $lim2, 100 + 26 * 60), qr/survey budget spent/, 'precondition: a hard cycle refuses');
	my $rescued = subs::mcp_survey_owner_turn_reset($hard_cycle, 100 + 26 * 60 + 600);
	is(subs::mcp_survey_refusal($rescued, $lim2, 100 + 26 * 60 + 600), '', 'a long owner idle clears the cycle refusal');
	is($rescued->{spent}, 36, 'and its elapsed cycle minutes fold into lifetime spent');
	my $lifetime = { turns => 5, started => 100, last => 100, intent => 'build', total => 999, spent => 999 };
	my $lt_reset = subs::mcp_survey_owner_turn_reset($lifetime, 100 + 99 * 60);
	like(subs::mcp_survey_refusal($lt_reset, $lim2, 100 + 99 * 60), qr/overall survey budget/, 'lifetime exhaustion is not rescued by owner idle');
}

# --- an explicit owner-continue grant reopens the cycle and extends the cap --
{
	local $subs::mcp_survey_owner_turn_gap = 600;
	my $lim = { turns_soft => 3, turns_hard => 5, minutes_soft => 10, minutes_hard => 25 };
	my $busy = { turns => 5, started => 100, last => 100, intent => 'build', total => 9, spent => 0 };
	is(subs::mcp_survey_owner_turn_reset($busy, 120), $busy, 'precondition: a quick gap is not an idle reset');
	my $grant = subs::mcp_survey_owner_grant($busy, 120, $lim);
	is(ref $grant, 'HASH', 'owner grant returns a state');
	isnt($grant, $busy, 'owner grant returns a fresh state ref');
	is($grant->{turns}, 0, 'owner grant clears cycle turns');
	is($grant->{started}, 0, 'owner grant clears the cycle clock');
	is($grant->{last}, 0, 'owner grant clears last');
	is($grant->{total}, 9, 'owner grant keeps the lifetime turn total');
	cmp_ok($grant->{spent}, '>', 0, 'owner grant folds the cycle minutes into lifetime spent');
	cmp_ok(abs($grant->{spent} - 20 / 60), '<', 0.000001, 'the folded minutes are the cycle elapsed time');
	is($grant->{topups}, 1, 'owner grant records one overall top-up');
	is($grant->{intent}, 'build', 'owner grant stays a build thread');
	is(subs::mcp_survey_refusal($grant, $lim, 120), '', 'the granted cycle no longer refuses reads');
	my $ga = subs::mcp_survey_lifetime_allowance($grant, $lim);
	is($ga->{turns_hard}, 25, 'one hard window is added to the overall turn allowance');
	is($ga->{minutes_hard}, 125, 'and one hard window to the overall minute allowance');
	is($ga->{topups_left}, 3, 'four top-ups per thread remain three');
	my $res = { turns => 9, started => 100, last => 100, intent => 'research', total => 9, spent => 0 };
	is(subs::mcp_survey_owner_grant($res, 120, $lim), $res, 'research threads are unchanged by owner grant');
	my $zero = { turns => 0, started => 0, last => 0, intent => 'build', total => 0, spent => 0 };
	is(subs::mcp_survey_owner_grant($zero, 120, $lim), $zero, 'a fully fresh state with no lifetime use is unchanged by owner grant');
	my $midlife = { turns => 0, started => 0, last => 0, intent => 'build', total => 9, spent => 3 };
	my $mg = subs::mcp_survey_owner_grant($midlife, 120, $lim);
	isnt($mg, $midlife, 'an owner request extends a post-progress mid-life window');
	is($mg->{turns}, 0, 'mid-life grant keeps the fresh cycle');
	is($mg->{total}, 9, 'mid-life grant keeps the lifetime turn total');
	is($mg->{spent}, 3, 'mid-life grant keeps the lifetime spent');
	is($mg->{topups}, 1, 'mid-life grant records one top-up');
	my $at_cap = { turns => 0, started => 0, last => 0, intent => 'build', total => 22, spent => 0, topups => 0 };
	like(subs::mcp_survey_refusal($at_cap, $lim, 200), qr/overall survey budget/, 'precondition: the base overall turn cap refuses');
	like(subs::mcp_survey_refusal($at_cap, $lim, 200), qr/extends the overall budget by one window/, 'the lifetime refusal names the owner top-up');
	like(subs::mcp_survey_refusal($at_cap, $lim, 200), qr/owner_continue/, 'and tells the agent to relay the new owner message');
	my $extended = subs::mcp_survey_owner_grant($at_cap, 200, $lim);
	is($extended->{topups}, 1, 'the owner grant records the top-up');
	is(subs::mcp_survey_refusal($extended, $lim, 200), '', 'and one window reopens the overall budget');
	is(subs::mcp_survey_verdict($extended, $lim, 200), 'ok', 'the extended thread reads again');
	my $maxed = { turns => 0, started => 0, last => 0, intent => 'build', total => 41, spent => 0, topups => 4 };
	is(subs::mcp_survey_owner_grant($maxed, 200, $lim), $maxed, 'a thread with every top-up used is unchanged by another owner request');
	is(subs::mcp_survey_lifetime_allowance($maxed, $lim)->{turns_hard}, 40, 'the overall turn allowance caps at the base plus four windows');
	like(subs::mcp_survey_refusal($maxed, $lim, 200), qr/overall survey budget/, 'the exhausted thread stays refused');
	like(subs::mcp_survey_refusal($maxed, $lim, 200), qr/Every owner top-up is used/, 'and says the top-ups are used');
	like(subs::mcp_survey_refusal($maxed, $lim, 200), qr/start a fresh thread/, 'so the thread starts fresh');
	unlike(subs::mcp_survey_refusal($maxed, $lim, 200), qr/owner_continue/, 'and no longer promises an owner_continue extension');
	my $lim2 = { turns_soft => 3, turns_hard => 5, minutes_soft => 10, minutes_hard => 25, owner_topups => 0 };
	is(subs::mcp_survey_owner_grant($at_cap, 200, $lim2), $at_cap, 'with top-ups off an owner request leaves a post-progress spent state unchanged');
	my $life = { turns => 5, started => 100, last => 100, intent => 'build', total => 999, spent => 999 };
	my $lg = subs::mcp_survey_owner_grant($life, 120, $lim);
	isnt($lg, $life, 'owner grant returns a fresh state for a lifetime-capped thread');
	is($lg->{turns}, 0, 'lifetime grant clears the cycle');
	is($lg->{total}, 999, 'owner grant keeps the lifetime turn total');
	cmp_ok($lg->{spent}, '>=', 999, 'owner grant keeps the lifetime spent');
	is($lg->{topups}, 1, 'owner grant still counts the top-up on a thread far past the cap');
	like(subs::mcp_survey_refusal($lg, $lim, 120), qr/overall survey budget/, 'lifetime exhaustion beyond every top-up is not rescued');
	like(subs::mcp_survey_refusal($lg, $lim, 120), qr/owner_continue/, 'the lifetime refusal names the relay while top-ups remain');
	like(subs::mcp_survey_refusal({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 160),
		qr/owner_continue/, 'the hard refusal tells a blocked agent how to record the owner continue');
	my $after_write = { turns => 0, started => 0, last => 0, intent => 'build', total => 22, spent => 0, topups => 0 };
	my $aw = subs::mcp_survey_owner_grant($after_write, 200, $lim);
	is($aw->{topups}, 1, 'a post-write spent thread takes the owner top-up too');
	is(subs::mcp_survey_refusal($aw, $lim, 200), '', 'and reads again after it');
	my $keep = { turns => 1, started => 100, last => 100, intent => 'build', total => 1, spent => 0, topups => 2 };
	is(subs::mcp_survey_step($keep, 'read', 200, 5)->{topups}, 2, 'a read keeps the top-up count');
	is(subs::mcp_survey_step($keep, 'progress', 200, 5)->{topups}, 2, 'a progress write keeps the top-up count');
	is(subs::mcp_survey_owner_turn_reset({ turns => 5, started => 100, last => 100, topups => 2, total => 9 }, 100 + 20 * 60)->{topups}, 2, 'the idle reset keeps the top-up count');
}

# --- the repeat-answer breaker ----------------------------------------------
my $rk1 = subs::mcp_survey_repeat_key('jawnos_read', { path => 'a.txt', offset => 1, scope => 's' });
my $rk2 = subs::mcp_survey_repeat_key('jawnos_read', { scope => 's', offset => 1, path => 'a.txt' });
is($rk1, $rk2, 'the request key ignores key order and the scope');
isnt($rk1, subs::mcp_survey_repeat_key('jawnos_read', { path => 'b.txt', offset => 1 }), 'a different path is a different key');
is(subs::mcp_survey_repeat_key('jawnos_run', { command => 'x', job => 'abc' }), '', 'a job wait is not repeat-tracked');
is(subs::mcp_survey_repeat_key('jawnos_write', {}), '', 'a write is not repeat-tracked');
is(subs::mcp_survey_repeat_key('jawnos_time', {}), '', 'the clock tool is not repeat-tracked');
is(subs::mcp_survey_repeat_key('jawnos_read', { path => 'a.txt' }), subs::mcp_survey_repeat_key('jawnos_read', { path => 'a.txt', scope => 't' }),
	'another thread repeats the same request shape');

my $seen = subs::mcp_survey_repeat_record([], 'k1', 3);
is(subs::mcp_survey_repeat_count($seen, 'k1'), 1, 'the first request is recorded once');
$seen = subs::mcp_survey_repeat_record($seen, 'k1', 3);
is(subs::mcp_survey_repeat_count($seen, 'k1'), 2, 'the second record counts twice');
$seen = subs::mcp_survey_repeat_record($seen, 'k2', 3);
$seen = subs::mcp_survey_repeat_record($seen, 'k3', 3);
$seen = subs::mcp_survey_repeat_record($seen, 'k4', 3);
is(subs::mcp_survey_repeat_count($seen, 'k1'), 0, 'the oldest fingerprint is evicted past the cap');
is(subs::mcp_survey_repeat_count($seen, 'k4'), 1, 'the newest fingerprint is kept');
is(subs::mcp_survey_repeat_refusal(1, 'jawnos_read', 'build'), '', 'the second look is still answered');
like(subs::mcp_survey_repeat_refusal(2, 'jawnos_read', 'build'),
	qr/^refused: this is the same request this thread already answered 2 times \(jawnos_read\)/,
	'the third identical request is refused with its numbers');
like(subs::mcp_survey_repeat_refusal(2, 'jawnos_read', 'build'), qr/write with what you have/,
	'the build refusal asks for a write');
unlike(subs::mcp_survey_repeat_refusal(2, 'jawnos_read', 'research'), qr/write with what you have/,
	'a research thread is not told to write');
like(subs::mcp_survey_repeat_refusal(2, 'jawnos_read', 'research'), qr/stop and answer with what you have/,
	'it is told to change the request or answer');
like(subs::mcp_survey_unscoped_note(), qr/no scope on this call - it is not counted/,
	'an unscoped call is told it is not counted');
like(subs::mcp_survey_unscoped_note(), qr/call jawnos_privacy_scope/,
	'and to declare the thread scope');

# --- the Configure -> Plat rows and the help topic --------------------------
my $plat = '';
{
	open(my $fh, '<', "$root/templates/configure/plat_setting_list.html.ep") or die $!;
	local $/;
	$plat = <$fh> // '';
	close $fh;
}
unlike($plat, qr/mcp_survey_turns_soft/, 'Plat no longer saves a separate MCP survey turn row');
unlike($plat, qr/mcp_survey_minutes_hard/, 'or a separate MCP survey minute row');
unlike($plat, qr/mcp_survey_turns_total/, 'or a lifetime MCP survey row');
like($plat, qr/MCP survey budget/, 'Plat notes the MCP survey budget');
like($plat, qr/Follows Turns per run and Minutes per run/, 'and names the coding settings it follows');
like($plat, qr/\$turns = 300 if \$turns > 300/, 'Plat displays a saved turn budget up to the 300 runtime cap');
unlike($plat, qr/\$turns = 200 if \$turns > 200/, 'and no longer hides a saved turn budget above 200');
my $help = '';
{
	open(my $fh, '<', "$root/perl/help/topics_configure.pl") or die $!;
	local $/;
	$help = <$fh> // '';
	close $fh;
}
like($help, qr/follows Turns per run and Minutes per run/, 'the Configure help topic says the MCP survey follows the run settings');
like($help, qr/soft warning is 40% of each/, 'and names the soft warning ratio');
like($help, qr/lifetime cap across writes is four times the hard limits/, 'and names the lifetime cap');
like($help, qr/owner_continue/, 'the Configure help topic names the owner_continue cycle top-up');
like($help, qr/thread lifetime totals carry/, 'and says the lifetime totals carry across owner turns');
like($help, qr/extends the overall cap by one hard window/, 'and says an owner message extends the overall cap');
like($help, qr/four top-ups per thread/, 'and caps the top-ups per thread');

# --- the server end to end ---------------------------------------------------
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub git_in {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Thing.txt", "line one\nline two\nline three\n");
for my $name (qw(agent_write_mcp.pl agent_claim.pl agent_teams.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
for my $mod (qw(PrivacyFilter.pm ClaimMessages.pm McpSurvey.pm Loiter.pm AgentTeams.pm)) {
	copy("$root/lib/JawnOS/Domain/$mod", "$repo/lib/JawnOS/Domain/$mod") or die "copy $mod: $!";
}
copy("$root/lib/JawnOS/DB.pm", "$repo/lib/JawnOS/DB.pm") or die "copy DB.pm: $!";

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'claim-test@example.test');
git_in($repo, 'config', 'user.name', 'survey test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'fixture worktree task');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task2", '-b', 'agent/task2'), 0, 'fixture worktree task2');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task3", '-b', 'agent/task3'), 0, 'fixture worktree task3');

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

# $env overrides the base survey env for one server process; a key mapped to
# undef is removed (the settings test turns the survey env off).
sub run_mcp_steps {
	my ($cwd, $env, @requests) = @_;
	$env = {} unless ref $env eq 'HASH';
	my %want = (
		JAWNOS_MCP_SURVEY_TURNS_SOFT => '3',
		JAWNOS_MCP_SURVEY_TURNS_HARD => '5',
		JAWNOS_MCP_SURVEY_MINUTES_SOFT => '10',
		JAWNOS_MCP_SURVEY_MINUTES_HARD => '25',
		JAWNOS_MCP_SURVEY_TURNS_TOTAL => undef,
		JAWNOS_MCP_SURVEY_MINUTES_TOTAL => undef,
		JAWNOS_MCP_SURVEY_TURN_GAP => '0',
		JAWNOS_MCP_LOG_OFF => '1',
		JAWNOS_WHERE_DB => undef,
	);
	$want{$_} = $env->{$_} for keys %{$env};
	my @saved;
	for my $k (keys %want) {
		push @saved, [ $k, defined $ENV{$k} ? $ENV{$k} : undef ];
		if (defined $want{$k}) { $ENV{$k} = $want{$k} }
		else { delete $ENV{$k} }
	}
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $mcp = -f "$cwd/scripts/agent_write_mcp.pl" ? "$cwd/scripts/agent_write_mcp.pl" : "$repo/scripts/agent_write_mcp.pl";
	my $pid = open3($in, $out, $err, $^X, $mcp);
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
	my $se = '';
	my @msgs;
	for my $req (@requests) {
		my $line = mcp_line($req);
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($in, $line, length($line) - $off, $off);
			die "write mcp request: $!" unless defined $n && $n > 0;
			$off += $n;
		}
		my $buf = '';
		my $sel = IO::Select->new($out, $err);
		while ($buf !~ /\n/) {
			my @ready = $sel->can_read(20);
			die 'timed out waiting for MCP response' unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				if (fileno($fh) == fileno($out)) { $buf .= $chunk }
				else { $se .= $chunk }
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	close $in;
	my $sel = IO::Select->new($out, $err);
	while ($sel->count) {
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			$se .= $chunk if fileno($fh) == fileno($err);
		}
	}
	waitpid($pid, 0);
	for my $s (@saved) {
		if (defined $s->[1]) { $ENV{$s->[0]} = $s->[1] }
		else { delete $ENV{$s->[0]} }
	}
	return ($? >> 8, \@msgs, $se);
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

sub text { my ($m) = @_; return $m && $m->{result}{content}[0]{text} // '' }

my $S = 'surveyscope0001';
my $R = 'researchscope001';
my $P = 'repeatscope0001';
my $Q = 'researchrep001';
# Each read carries a distinct limit so the repeat breaker sees a new request.
my $read = sub {
	my ($id, $scope, $n) = @_;
	return call($id, 'jawnos_read', { path => 'lib/Thing.txt', offset => 1, limit => 1 + ($n // 0), scope => $scope });
};

# --- budget progression, reset and research intent ---------------------------
my ($code, $msgs, $err) = run_mcp_steps($repo, {},
	{ jsonrpc => '2.0', id => 1, method => 'initialize',
	  params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed-test' } } },
	call(2, 'jawnos_privacy_scope', { id => $S }),
	$read->(3, $S, 1),
	$read->(4, $S, 2),
	$read->(5, $S, 3),
	$read->(6, $S, 4),
	$read->(7, $S, 5),
	$read->(8, $S, 6),
	call(9, 'jawnos_run', { command => 'printf hi', scope => $S }),
	call(10, 'jawnos_claim', { action => 'claim', goal => 'x', paths => [ 'lib/Camera.pm' ], worktree => 'task', scope => $S }),
	$read->(11, $S, 7),
	call(12, 'jawnos_privacy_scope', { id => $R, intent => 'research' }),
	$read->(13, $R, 1),
	$read->(14, $R, 2),
	$read->(15, $R, 3),
	$read->(16, $R, 4),
	$read->(17, $R, 5),
	$read->(18, $R, 6),
	$read->(19, $R, 7),
	call(20, 'jawnos_privacy_scope', { id => $R, intent => 'bogus' }),
);

is($code, 0, 'survey MCP session exits 0') or diag("stderr: $err");

my $scope_text = text($msgs->[1]);
like($scope_text, qr/survey: 5 turns and 25 min of read\/run time before a write is required/,
	'the scope answer names the survey budget');
like($scope_text, qr/intent: build/, 'and the default build intent');
like($scope_text, qr/thread cap: 20 turns \/ 100 min across writes/, 'the scope answer names the lifetime thread cap');

like(text($msgs->[2]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'the first read names the turns and minutes left');
like(text($msgs->[3]), qr/Survey: 3 turns and \d+ min left before a write is required/,
	'the second read counts the next turn');
like(text($msgs->[4]), qr/Survey low: 2 turns and \d+ min left before a write is required - write with what you have now/,
	'the soft limit asks for a write on the read answer');
like(text($msgs->[5]), qr/Survey low: 1 turns and \d+ min left/, 'the last turn before the hard limit is still low');
like(text($msgs->[6]), qr/Survey budget spent: 5 turns and 0 min without a write; read-only and run tools are closed until you write a changed tracked or new file/,
	'the read that spends the hard limit names it');
is($msgs->[7]{result}{isError}, 0, 'the refusal is a plain result, not a protocol error');
like(text($msgs->[7]), qr/^refused: survey budget spent \(5 turns and 0 min without a write\)/,
	'the next read is refused with the numbers');
like(text($msgs->[7]), qr/intent "research"/, 'the refusal names the research declaration');
like(text($msgs->[8]), qr/^refused: survey budget spent/, 'a run is refused too');
like(text($msgs->[9]), qr/claimed 00000001/, 'a claim is allowed and succeeds');
like(text($msgs->[10]), qr/^refused: survey budget spent/,
	'a claim is neutral bookkeeping and does not reset the spent survey');

like(text($msgs->[11]), qr/intent: research/, 'a research thread declares its intent');
like(text($msgs->[12]), qr/\nSurvey \(research\): 1 turns and \d+ min surveyed; no write is required/,
	'a research read answer says no write is required');
my $research_refused = 0;
for my $i (12 .. 18) {
	$research_refused++ if text($msgs->[$i]) =~ /^refused:/;
}
is($research_refused, 0, 'a research thread is never refused a read');
like(text($msgs->[18]), qr/Survey \(research\): 7 turns/, 'the research thread keeps counting its turns');

ok($msgs->[19]{error}, 'an unknown intent is a protocol error');
like($msgs->[19]{error}{message} // '', qr/intent must be "build" or "research"/, 'and names the two intents');

# --- landing and a test run are exempt from the spent survey -----------------
my $S2 = 'landscope0001';
my ($c4, $m4, $e4) = run_mcp_steps($repo, {},
	call(1, 'jawnos_privacy_scope', { id => $S2 }),
	$read->(2, $S2, 1),
	$read->(3, $S2, 2),
	$read->(4, $S2, 3),
	$read->(5, $S2, 4),
	$read->(6, $S2, 5),
	call(7, 'jawnos_land', { worktree => 'task', scope => $S2 }),
	call(8, 'jawnos_tests', { cwd => "$repo/.worktrees/task", run => JSON::PP::true, scope => $S2 }),
	call(9, 'jawnos_loiter', { for => 'file', path => 'lib/Thing.txt', mode => 'exists', scope => $S2 }),
	$read->(10, $S2, 6),
);
is($c4, 0, 'exempt survey session exits 0') or diag("stderr: $e4");
like(text($m4->[5]), qr/Survey budget spent: 5 turns/, 'the budget is spent after five reads');
like(text($m4->[6]), qr/no scripts\/land_enqueue\.pl/, 'jawnos_land is not refused by a spent survey');
unlike(text($m4->[6]), qr/survey budget spent/, 'and its answer does not mention the survey refusal');
like(text($m4->[7]), qr/no tests_for\.pl/, 'a jawnos_tests run is not refused by a spent survey');
unlike(text($m4->[7]), qr/survey budget spent/, 'and its answer does not mention the survey refusal either');
like(text($m4->[8]), qr/loiter: file lib\/Thing\.txt exists/, 'a jawnos_loiter wait is not refused by a spent survey');
unlike(text($m4->[8]), qr/survey budget spent/, 'and its answer does not mention the survey refusal');
like(text($m4->[9]), qr/^refused: survey budget spent/,
	'the next read is still refused - no exempt call reset the survey');

# --- the same request is answered twice, then refused ------------------------
my ($c2, $m2, $e2) = run_mcp_steps($repo, {},
	$read->(1, $P, 1),
	$read->(2, $P, 1),
	$read->(3, $P, 1),
	$read->(4, $P, 2),
	call(5, 'jawnos_claim', { action => 'claim', goal => 'y', paths => [ 'lib/Repeat.pm' ], worktree => 'task2', scope => $P }),
	$read->(6, $P, 1),
);
is($c2, 0, 'repeat MCP session exits 0') or diag("stderr: $e2");
like(text($m2->[0]), qr/Survey: 4 turns and \d+ min left/, 'the first request is answered');
like(text($m2->[1]), qr/Survey: 3 turns and \d+ min left/, 'its repeat is still answered once');
is($m2->[2]{result}{isError}, 0, 'the repeat refusal is a plain result, not a protocol error');
like(text($m2->[2]), qr/^refused: this is the same request this thread already answered 2 times \(jawnos_read\); the answer will not change/,
	'the third identical request is refused');
like(text($m2->[2]), qr/write with what you have, change the request, or stop and say what is still missing/,
	'and says what to do instead');
like(text($m2->[3]), qr/Survey low: 2 turns and \d+ min left/, 'the refusal does not spend a turn and a new request still reads');
like(text($m2->[4]), qr/claimed 00000002/, 'a claim succeeds');
like(text($m2->[5]), qr/^refused: this is the same request this thread already answered 2 times \(jawnos_read\)/,
	'a claim does not reset the repeat fingerprints, so the identical request stays refused');

# --- a research thread's repeat is refused without a write instruction ------
my ($c3, $m3, $e3) = run_mcp_steps($repo, {},
	call(1, 'jawnos_privacy_scope', { id => $Q, intent => 'research' }),
	$read->(2, $Q, 1),
	$read->(3, $Q, 1),
	$read->(4, $Q, 1),
);
is($c3, 0, 'research repeat session exits 0') or diag("stderr: $e3");
like(text($m3->[3]), qr/^refused: this is the same request this thread already answered 2 times \(jawnos_read\)/,
	'a research thread is still cut out of an identical loop');
like(text($m3->[3]), qr/change the request or stop and answer with what you have/,
	'and is told to change the request or answer, not to write');
unlike(text($m3->[3]), qr/write with what you have/, 'no write instruction on a research thread');

# --- saved Configure -> Plat rows set the budget -----------------------------
my $have_sqlite = eval { require DBI; require DBD::SQLite; 1 };
SKIP: {
	skip 'DBI/DBD::SQLite not available', 6 unless $have_sqlite;
	my $sdb = "$tmp/settings.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$sdb", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table settings (setting text, value text, app text, device text, id integer)');
	my @rows = (
		[ 'coding_turns', '20', 'mail', 'all', 1 ],
		[ 'coding_run_minutes', '45', 'mail', 'all', 2 ],
	);
	for my $r (@rows) {
		$dbh->do('insert into settings (setting, value, app, device, id) values (?, ?, ?, ?, ?)', undef, @$r);
	}
	$dbh->disconnect;
	my ($c4, $m4, $e4) = run_mcp_steps($repo, {
		JAWNOS_WHERE_DB => $sdb,
		JAWNOS_MCP_SURVEY_TURNS_SOFT => undef,
		JAWNOS_MCP_SURVEY_TURNS_HARD => undef,
		JAWNOS_MCP_SURVEY_MINUTES_SOFT => undef,
		JAWNOS_MCP_SURVEY_MINUTES_HARD => undef,
	}, call(1, 'jawnos_privacy_scope', { id => 'settingprobe001' }));
	is($c4, 0, 'settings session exits 0') or diag("stderr: $e4");
	like(text($m4->[0]), qr/survey: 20 turns and 45 min of read\/run time before a write is required/,
		'the shared coding_rows set the MCP hard limits');
	like(text($m4->[0]), qr/intent: build/, 'and the scope answer still names the intent');
	like(text($m4->[0]), qr/thread cap: 80 turns \/ 180 min across writes/, 'the lifetime cap is four times the shared hard limits');
	my ($c4b, $m4b, $e4b) = run_mcp_steps($repo, {
		JAWNOS_WHERE_DB => $sdb,
		JAWNOS_MCP_SURVEY_TURNS_SOFT => undef,
		JAWNOS_MCP_SURVEY_TURNS_HARD => undef,
		JAWNOS_MCP_SURVEY_MINUTES_SOFT => undef,
		JAWNOS_MCP_SURVEY_MINUTES_HARD => undef,
		JAWNOS_MCP_SURVEY_TURNS_TOTAL => '95',
	}, call(1, 'jawnos_privacy_scope', { id => 'settingprobe003' }));
	is($c4b, 0, 'total override session exits 0') or diag("stderr: $e4b");
	like(text($m4b->[0]), qr/thread cap: 95 turns \/ 180 min across writes/, 'the env override replaces the derived total turn cap');
}

# The claim board is a read: its answer carries the survey line.
my ($c5, $m5, $e5) = run_mcp_steps($repo, {},
	call(1, 'jawnos_claims', { action => 'list', scope => $S }),
);
is($c5, 0, 'claims session exits 0') or diag("stderr: $e5");
like(text($m5->[0]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'the claim board answer carries the survey line');

# --- an unscoped call is not counted and cannot refuse a later thread -------
my $U = 'unscopedprobe01';
my ($c6, $m6, $e6) = run_mcp_steps($repo, {},
	map { call($_, 'jawnos_read', { path => 'lib/Thing.txt', offset => 1, limit => $_ }) } (1 .. 7)
);
is($c6, 0, 'unscoped session exits 0') or diag("stderr: $e6");
my $unscoped_refused = 0;
for my $i (0 .. 6) { $unscoped_refused++ if text($m6->[$i]) =~ /^refused:/; }
is($unscoped_refused, 0, 'unscoped reads past the hard limit are still answered');
like(text($m6->[6]), qr/no scope on this call - it is not counted/,
	'and say the call is not counted');
my ($c7, $m7, $e7) = run_mcp_steps($repo, {},
	call(1, 'jawnos_privacy_scope', { id => $U }),
	$read->(2, $U, 1),
);
is($c7, 0, 'fresh scope session exits 0') or diag("stderr: $e7");
like(text($m7->[1]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'a new thread scope starts with a fresh budget after unscoped calls');

# --- a write resets only when it changed or created a tree file --------------
my $wrepo = "$tmp/writerepo";
make_path("$wrepo/scripts", "$wrepo/lib", "$wrepo/lib/JawnOS/Domain");
put_file("$wrepo/.gitignore", "/.worktrees/" . chr(10) . ".shots/" . chr(10));
put_file("$wrepo/lib/Thing.txt", "line one" . chr(10));
for my $name (qw(agent_write_mcp.pl agent_write.pl)) {
	copy("$root/scripts/$name", "$wrepo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$wrepo/scripts/$name");
}
for my $mod (qw(PrivacyFilter.pm ClaimMessages.pm McpSurvey.pm Loiter.pm AgentTeams.pm)) {
	copy("$root/lib/JawnOS/Domain/$mod", "$wrepo/lib/JawnOS/Domain/$mod") or die "copy $mod: $!";
}
copy("$root/lib/JawnOS/DB.pm", "$wrepo/lib/JawnOS/DB.pm") or die "copy DB.pm: $!";
is(git_in($wrepo, 'init', '-q'), 0, 'write fixture repo initialised');
git_in($wrepo, 'config', 'user.email', 'survey@test');
git_in($wrepo, 'config', 'user.name', 'survey write');
git_in($wrepo, 'checkout', '-q', '-b', 'working');
git_in($wrepo, 'add', '.');
is(git_in($wrepo, 'commit', '-q', '-m', 'seed'), 0, 'write fixture seed commit');
is(git_in($wrepo, 'worktree', 'add', '-q', "$wrepo/.worktrees/task", '-b', 'agent/task'), 0, 'write fixture worktree');

my $W1 = 'writescope00001';
my $W2 = 'writescope00002';
my $W3 = 'writescope00003';
my $wread = sub {
	my ($id, $scope, $n) = @_;
	return call($id, 'jawnos_read', { path => 'lib/Thing.txt', offset => 1, limit => 1 + ($n // 0), scope => $scope });
};
my $five_reads = sub {
	my ($scope) = @_;
	my @r = (call(1, 'jawnos_privacy_scope', { id => $scope }));
	push @r, $wread->(1 + $_, $scope, $_) for 1 .. 5;
	return @r;
};

# A scratch/checkpoint write does not reset a spent budget.
my ($w1c, $w1m, $w1e) = run_mcp_steps($wrepo, {}, $five_reads->($W1),
	call(7, 'jawnos_write', { path => '.shots/AGENT-CHECKPOINT.md', content => 'goal: x' . chr(10) . 'next: y' . chr(10), scope => $W1 }),
	$wread->(8, $W1, 6));
is($w1c, 0, 'scratch write session exits 0') or diag("stderr: $w1e");
like(text($w1m->[5]), qr/Survey budget spent: 5 turns/, 'five reads spend the hard budget');
my $w1json = eval { JSON::PP->new->decode(text($w1m->[6])) };
ok($w1json && $w1json->{ok}, 'the scratch write itself succeeds') or diag('text: ' . text($w1m->[6]));
ok($w1json && $w1json->{files}[0]{changed}, 'and reports changed');
ok($w1json && $w1json->{files}[0]{ignored}, 'and reports the path is gitignored scratch');
like(text($w1m->[7]), qr/^refused: survey budget spent/,
	'so the next read is still refused: the checkpoint did not buy a survey');

# A changed write to a tracked file resets the budget.
my ($w2c, $w2m, $w2e) = run_mcp_steps($wrepo, {}, $five_reads->($W2),
	call(7, 'jawnos_write', { path => "$wrepo/.worktrees/task/lib/Thing.txt", content => 'line one' . chr(10) . 'line two' . chr(10), scope => $W2 }),
	$wread->(8, $W2, 6));
is($w2c, 0, 'tracked write session exits 0') or diag("stderr: $w2e");
my $w2json = eval { JSON::PP->new->decode(text($w2m->[6])) };
ok($w2json && $w2json->{ok}, 'the tracked write succeeds') or diag('text: ' . text($w2m->[6]));
ok($w2json && $w2json->{files}[0]{changed}, 'and reports changed');
ok($w2json && !$w2json->{files}[0]{ignored}, 'and that the path is tracked, not scratch');
like(text($w2m->[7]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'a changed tracked write resets the budget for the next read');

my $W4 = 'writescope00004';

# A new (untracked) file in the worktree resets the budget: it is the work.
my ($w4c, $w4m, $w4e) = run_mcp_steps($wrepo, {}, $five_reads->($W4),
	call(7, 'jawnos_write', { path => "$wrepo/.worktrees/task/lib/New.txt", content => 'brand new' . chr(10), scope => $W4 }),
	$wread->(8, $W4, 6));
is($w4c, 0, 'new-file write session exits 0') or diag("stderr: $w4e");
my $w4json = eval { JSON::PP->new->decode(text($w4m->[6])) };
ok($w4json && $w4json->{ok}, 'the new-file write succeeds') or diag('text: ' . text($w4m->[6]));
ok($w4json && $w4json->{files}[0]{new}, 'and reports the file is new');
ok($w4json && $w4json->{files}[0]{changed}, 'and changed');
ok($w4json && !$w4json->{files}[0]{ignored}, 'and that a worktree new file is not scratch');
like(text($w4m->[7]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'a new file written in the worktree resets the budget for the next read');

my $W5 = 'writescope00005';
my ($w5c, $w5m, $w5e) = run_mcp_steps($wrepo, {}, $five_reads->($W5),
	call(7, 'jawnos_cat', { path => "$wrepo/.worktrees/task/lib/Cat.txt", content => 'cat tail' . chr(10), mode => 'append', scope => $W5 }),
	$wread->(8, $W5, 6));
is($w5c, 0, 'cat append session exits 0') or diag("stderr: $w5e");
my $w5json = eval { JSON::PP->new->decode(text($w5m->[6])) };
ok($w5json && $w5json->{ok}, 'the cat append succeeds') or diag('text: ' . text($w5m->[6]));
ok($w5json && $w5json->{files}[0]{new} && $w5json->{files}[0]{changed}, 'and reports a new changed file');
like(text($w5m->[7]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'a changed jawnos_cat write/append resets the budget for the next read');

my $W6 = 'writescope00006';
my ($w6c, $w6m, $w6e) = run_mcp_steps($wrepo, {}, $five_reads->($W6),
	call(7, 'jawnos_cat', { path => "$wrepo/.worktrees/task/lib/Cat.txt", mode => 'read', scope => $W6 }),
	$wread->(8, $W6, 6));
is($w6c, 0, 'cat read session exits 0') or diag("stderr: $w6e");
like(text($w6m->[6]), qr/^refused: survey budget spent/,
	'jawnos_cat read mode is a survey read: it is refused when the budget is spent and never resets it');
like(text($w6m->[7]), qr/^refused: survey budget spent/,
	'and the next read stays refused too');

# A no-op, a dry-run and a refused write do not reset it either.
my ($w3c, $w3m, $w3e) = run_mcp_steps($wrepo, {}, $five_reads->($W3),
	call(7, 'jawnos_write', { path => "$wrepo/.worktrees/task/lib/Thing.txt", content => 'line one' . chr(10) . 'line two' . chr(10), scope => $W3 }),
	call(8, 'jawnos_write', { path => "$wrepo/.worktrees/task/lib/Thing.txt", content => 'line one' . chr(10) . 'line two' . chr(10) . 'X' . chr(10), dry_run => JSON::PP::true, scope => $W3 }),
	call(9, 'jawnos_write', { path => "$wrepo/lib/Thing.txt", content => 'changed' . chr(10), scope => $W3 }),
	$wread->(10, $W3, 6));
is($w3c, 0, 'non-progress write session exits 0') or diag("stderr: $w3e");
my $njson = eval { JSON::PP->new->decode(text($w3m->[6])) };
ok($njson && $njson->{ok} && !$njson->{files}[0]{changed}, 'a no-op tracked write succeeds but is not a change');
my $djson = eval { JSON::PP->new->decode(text($w3m->[7])) };
ok($djson && $djson->{ok} && $djson->{dry_run}, 'a dry-run write reports dry_run');
my $rjson = eval { JSON::PP->new->decode(text($w3m->[8])) };
ok($rjson && !$rjson->{ok}, 'a refused write returns ok false');
like(text($w3m->[9]), qr/^refused: survey budget spent/,
	'no-op, dry-run and refused writes leave the budget spent');

# A successful git commit run through jawnos_run resets a spent budget; a failed
# commit (nothing to commit) and a dry run do not.
my $CG1 = 'commitscope0001';
my $CG2 = 'commitscope0002';
is(git_in($wrepo, 'worktree', 'add', '-q', "$wrepo/.worktrees/commit", '-b', 'agent/commit'), 0, 'commit fixture worktree');
put_file("$wrepo/.worktrees/commit/lib/Thing.txt", 'line one' . chr(10) . 'line two committed' . chr(10));
my ($cg1c, $cg1m, $cg1e) = run_mcp_steps($wrepo, {}, $five_reads->($CG1),
	call(7, 'jawnos_run', { command => 'git add -A && git commit -q -m "survey commit"', cwd => "$wrepo/.worktrees/commit", scope => $CG1 }),
	$wread->(8, $CG1, 6));
is($cg1c, 0, 'git commit session exits 0') or diag("stderr: $cg1e");
like(text($cg1m->[5]), qr/Survey budget spent: 5 turns/, 'five reads spend the hard budget before the commit');
unlike(text($cg1m->[6]), qr/^refused:/, 'a git commit run is not refused by the spent survey');
like(text($cg1m->[7]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'a successful git commit run resets the survey budget for the next read');
my ($cg2c, $cg2m, $cg2e) = run_mcp_steps($wrepo, {}, $five_reads->($CG2),
	call(7, 'jawnos_run', { command => 'git commit -m "nothing here"', cwd => "$wrepo/.worktrees/commit", scope => $CG2 }),
	$wread->(8, $CG2, 6));
is($cg2c, 0, 'failed commit session exits 0') or diag("stderr: $cg2e");
like(text($cg2m->[6]), qr/nothing to commit/, 'the clean worktree reports nothing to commit');
like(text($cg2m->[7]), qr/^refused: survey budget spent/,
	'a failed git commit does not reset the spent survey budget');

# The lifetime ceiling refuses reads across a real write too.
my $W4 = 'writescope00004';
my ($w4c, $w4m, $w4e) = run_mcp_steps($wrepo, { JAWNOS_MCP_SURVEY_TURNS_TOTAL => '7' }, $five_reads->($W4),
	call(7, 'jawnos_write', { path => "$wrepo/.worktrees/task/lib/Thing.txt", content => 'line one' . chr(10) . 'line two' . chr(10) . 'line three' . chr(10), scope => $W4 }),
	$wread->(8, $W4, 6),
	$wread->(9, $W4, 7),
	$wread->(10, $W4, 8));
is($w4c, 0, 'lifetime session exits 0') or diag("stderr: $w4e");
like(text($w4m->[7]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'the changed write reopens a fresh cycle');
like(text($w4m->[8]), qr/Survey budget spent for this thread: 7 turns/,
	'the lifetime turn cap trips across writes');
like(text($w4m->[9]), qr/^refused: this thread has spent its overall survey budget/,
	'and reads stay refused even after the write');

# An explicit owner message extends the overall cap by one window across calls.
my $W7 = 'writescope00007';
my ($w7c, $w7m, $w7e) = run_mcp_steps($wrepo, { JAWNOS_MCP_SURVEY_TURNS_TOTAL => '7' }, $five_reads->($W7),
	call(7, 'jawnos_write', { path => "$wrepo/.worktrees/task/lib/Thing.txt", content => 'line one' . chr(10) . 'line two' . chr(10) . 'line three' . chr(10) . 'line four' . chr(10), scope => $W7 }),
	$wread->(8, $W7, 6),
	$wread->(9, $W7, 7),
	$wread->(10, $W7, 9),
	call(11, 'jawnos_privacy_scope', { id => $W7, owner_continue => JSON::PP::true }),
	$wread->(12, $W7, 8));
is($w7c, 0, 'owner top-up session exits 0') or diag("stderr: $w7e");
like(text($w7m->[8]), qr/Survey budget spent for this thread: 7 turns/, 'the lifetime turn cap trips before the top-up');
like(text($w7m->[9]), qr/^refused: this thread has spent its overall survey budget/, 'the next read refuses at the spent overall cap');
like(text($w7m->[10]), qr/overall thread budget allows 12 turns \/ 125 min across writes/, 'the owner message extends the overall cap by one window');
like(text($w7m->[10]), qr/3 top-ups left/, 'and counts the top-ups left');
like(text($w7m->[10]), qr/\+5 turns \/ 25 min per new owner message, 3 left/, 'the scope line names the top-up rule');
like(text($w7m->[11]), qr/Survey: 4 turns and \d+ min left before a write is required/, 'the next read is open again after the top-up');

# --- a spent build thread can request one bounded allowance -------------------
my $G = 'grantscope0001';
my ($gc, $gm, $ge) = run_mcp_steps($repo, {},
	call(1, 'jawnos_privacy_scope', { id => $G }),
	call(2, 'jawnos_claim', { action => 'claim', goal => 'survey grant test', paths => [ 'lib/Thing.txt' ], worktree => 'task3', scope => $G }),
	$read->(3, $G, 1),
	$read->(4, $G, 2),
	$read->(5, $G, 3),
	$read->(6, $G, 4),
	$read->(7, $G, 5),
	call(8, 'jawnos_survey', { scope => $G, reason => 'finish reading the landing tests before editing' }),
	$read->(9, $G, 6),
	call(10, 'jawnos_survey', { scope => $G, reason => 'second request before spending' }),
	$read->(11, $G, 7),
	call(12, 'jawnos_survey', { scope => $G, reason => 'request the second bounded allowance' }),
	call(13, 'jawnos_survey', { scope => $G, reason => 'third request over the cap' }),
	call(14, 'jawnos_survey', { scope => $G, reason => '' }),
);
is($gc, 0, 'grant MCP session exits 0') or diag("stderr: $ge");
like(text($gm->[0]), qr/self-allowance: 2 bounded jawnos_survey request\(s\)/, 'the scope answer names the self-allowance rule');
like(text($gm->[1]), qr/claimed 00000003/, 'the grant test claims its worktree') or diag(text($gm->[1]));
like(text($gm->[6]), qr/Survey budget spent: 5 turns/, 'the five reads spend the hard limit');
is($gm->[7]{result}{isError}, 0, 'the allowance grant is not an error result') or diag(text($gm->[7]));
like(text($gm->[7]), qr/survey allowance granted: \+2 turns and \+6 min/, 'the spent cycle gets a bounded allowance');
like(text($gm->[7]), qr/1 file\(s\), 0 code chunk\(s\) recommended/, 'sized from the live claim path and code-index chunks');
like(text($gm->[7]), qr/request 1 of 2 for this thread, 1 left/, 'and says how many requests remain');
like(text($gm->[7]), qr/overall cap unchanged at 20 turns \/ 100 min/, 'without extending the lifetime cap');
like(text($gm->[8]), qr/Survey low: 1 turns and \d+ min left/, 'the next read uses the granted allowance');
like(text($gm->[9]), qr/^refused: the current survey allowance is not spent yet \(1 turns/, 'a request before the granted allowance is spent is refused');
is($gm->[9]{result}{isError}, 1, 'as an error result');
like(text($gm->[11]), qr/survey allowance granted: \+2 turns and \+6 min/, 'a second request after it is spent is granted');
like(text($gm->[11]), qr/request 2 of 2 for this thread, none left/, 'with the per-thread cap now reached');
like(text($gm->[12]), qr/^refused: no agent survey allowance remains for this thread \(2 of 2 used\)/, 'a third request is refused by the cap');
is($gm->[12]{result}{isError}, 1, 'as an error result');
ok($gm->[13]{error}, 'an empty reason is a protocol error');
like($gm->[13]{error}{message} // '', qr/reason must be a non-empty string/, 'naming the missing reason');


# --- a team leader grants a member an extended survey budget ------------------
my $TM = 'leadgrantmember1';
my $TL = 'leadgrantleader1';
my $init = { jsonrpc => '2.0', id => 1, method => 'initialize',
	params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed' } } };
my $member_agent = "mcp:zed/$TM";
my $leader_agent = "mcp:zed/$TL";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
my $common = "$repo/.git";
my ($t1, $terr) = subs::agent_team_create($common, id => 'grantteam', leader => $leader_agent);
is($terr || '', '', 'test team created');
my ($tm1, $tmerr) = subs::agent_team_add_member($common, 'grantteam', $member_agent, role => 'worker');
is($tmerr || '', '', 'member added to the test team');
my ($gcode, $gmsgs, $gerr) = run_mcp_steps($repo, {}, $init,
	call(2, 'jawnos_privacy_scope', { id => $TL }),
	call(3, 'jawnos_team', { action => 'grant', id => 'grantteam', member => $member_agent,
		turns => 3, minutes => 7, reason => 'finish the landing tests', scope => $TL }),
);
is($gcode, 0, 'leader grant session exits 0') or diag("stderr: $gerr");
like(text($gmsgs->[2]), qr/"turns":3/, 'the team leader grants the member a bounded survey extension');
like(text($gmsgs->[2]), qr/"minutes":7/, 'with the requested minutes');
like(text($gmsgs->[2]), qr/"message_id":/, 'and notices the member');
my ($mcode, $mmsgs, $merr) = run_mcp_steps($repo, {}, $init,
	call(2, 'jawnos_privacy_scope', { id => $TM }),
	$read->(3, $TM, 1),
	$read->(4, $TM, 2),
	$read->(5, $TM, 3),
	$read->(6, $TM, 4),
	$read->(7, $TM, 5),
	$read->(8, $TM, 6),
	$read->(9, $TM, 7),
	$read->(10, $TM, 8),
	$read->(11, $TM, 9),
);
is($mcode, 0, 'member grant session exits 0') or diag("stderr: $merr");
like(text($mmsgs->[1]), qr/team leader survey extension applied: \+3 turns and \+7 min/,
	'the member consumes the leader grant on its next scope call');
like(text($mmsgs->[1]), qr/team-leader extension: \+3 turns \/ \+7 min/,
	'the scope line reports the leader extension');
like(text($mmsgs->[2]), qr/Survey: 7 turns/, 'the extended cycle starts with the raised hard limit');
unlike(text($mmsgs->[8]), qr/^refused:/, 'a read past the base hard limit is allowed by the extension');
like(text($mmsgs->[8]), qr/Survey low: 1 turns/, 'the seventh read is one turn from the extended hard limit');
like(text($mmsgs->[9]), qr/Survey budget spent: 8 turns/, 'the eighth read spends the extended hard limit');
like(text($mmsgs->[10]), qr/^refused: survey budget spent/, 'the ninth read is refused at the extended limit');

done_testing();

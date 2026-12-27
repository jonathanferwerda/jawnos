# tests-for: lib/JawnOS/Domain/Coding.pm perl/help.pl perl/help/topics_apps.pl perl/gb/coding_tools.jawncode
# covers:    A write run cannot read forever. Six turns that only read earn a
#           warning, twelve make a read-only reply refused until the agent
#           writes; a patch, write, bump or commit to a tracked path (or a new
#           file in a worktree, alone or inside a batch) resets the
#           budget (a scratch/checkpoint write, a refused or rolled-back write
#           or a write-scope subagent does not). A Guard shell does not mistake 2>/dev/null for
#           a destructive redirect. The batch rules are stated in the prompt,
#           custom survey limits still warn and spend, and a stopped run hands
#           over what it read.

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

# The newer survey helpers may not be in Coding.pm yet; calling one through
# eval turns a missing sub into a failed case below instead of dying here.
sub survey_call {
	my ($name, @args) = @_;
	no strict 'refs';
	my $code = \&{"subs::$name"};
	return eval { $code->(@args) };
}

# --- the note tightens at six and closes the read at twelve -----------------
is(&subs::coding_survey_note(0), '', 'the first turns are free');
is(&subs::coding_survey_note(5), '', 'five read-only turns are still free');
like(&subs::coding_survey_note(6), qr/Stop the\s+broad survey/,
	'six says to stop surveying');
like(&subs::coding_survey_note(6), qr/one more targeted read/,
	'with one targeted read allowed');
like(&subs::coding_survey_note(6), qr/a terminal survey\s+counts as a read/,
	'and a shell survey counts as that read');
like(&subs::coding_survey_note(11), qr/Stop the\s+broad survey/, 'eleven still warns');
like(&subs::coding_survey_note(12), qr/Survey budget spent: 12 turns without a write/,
	'twelve says the budget is spent');
like(&subs::coding_survey_note(12), qr/Read-only\s+replies \(a batch, a terminal survey, a read\) are refused/,
	'and that reads, including a terminal survey, are refused');

# --- which actions count as a look, and which reset the budget ---------------
ok(&subs::coding_action_read_only({ action => 'read' }), 'a read is a look');
ok(&subs::coding_action_read_only({ action => 'grep' }), 'a grep is a look');
ok(&subs::coding_action_read_only({ actions => [ { action => 'read' } ] }),
	'a read-only batch is a look');
ok(&subs::coding_action_read_only({ action => 'terminal', command => 'cat some/file.pl' }),
	'a shell survey is a look');
ok(!&subs::coding_action_read_only({ action => 'terminal', command => 'cargo test --features serve' }),
	'a shell check is not a look');
ok(&subs::coding_action_read_only({ action => 'agent', scope => 'read' }),
	'a read-scope subagent is a look');
ok(!&subs::coding_action_read_only({ action => 'agent', scope => 'write' }),
	'a write-scope subagent is not');
ok(!&subs::coding_action_read_only({ action => 'patch' }), 'a patch is not a look');
ok(!&subs::coding_action_read_only({ action => 'run' }), 'a check is not a read to refuse');
ok(&subs::coding_action_read_only({ action => 'cat' }), 'cat defaults to read mode and is a look');
ok(&subs::coding_action_read_only({ action => 'cat', mode => 'read' }), 'cat read mode is a look');
ok(!&subs::coding_action_read_only({ action => 'cat', mode => 'write' }), 'cat write mode is not a look');
ok(!&subs::coding_action_read_only({ action => 'cat', mode => 'append' }), 'cat append mode is not a look');

ok(&subs::coding_action_progress({ action => 'patch' }), 'a patch resets the budget');
ok(&subs::coding_action_progress({ action => 'write' }), 'a write resets it');
ok(&subs::coding_action_progress({ action => 'bump' }), 'a bump resets it');
ok(&subs::coding_action_progress({ action => 'commit' }), 'a commit resets it');
ok(!&subs::coding_action_progress({ action => 'cat', path => 'lib/Real.pm' }),
	'cat in default read mode on a tracked path NEVER counts as progress');
ok(!&subs::coding_action_progress({ action => 'cat', path => 'lib/Real.pm', mode => 'read' }),
	'explicit cat read mode on a tracked path does not count as progress either');
ok(&subs::coding_action_progress({ action => 'cat', path => 'lib/Real.pm', mode => 'append' }),
	'cat append to a tracked path resets the budget');
ok(&subs::coding_action_progress({ action => 'cat', path => 'lib/New.pm', mode => 'write' },
	'wrote 5 bytes to lib/New.pm'),
	'cat write of a new file resets it');
ok(!&subs::coding_action_progress({ action => 'cat', path => '.shots/AGENT-CHECKPOINT.md', mode => 'append' }),
	'cat append to the .shots checkpoint does not reset the budget');
ok(!&subs::coding_action_progress({ action => 'cat', path => 'lib/Real.pm', mode => 'append' },
	'no change to lib/Real.pm'),
	'a no-op cat append does not reset it');
ok(!&subs::coding_action_progress({ actions => [
		{ action => 'cat', path => 'lib/Real.pm', mode => 'read' },
		{ action => 'read', path => 'lib/Real.pm' },
	] }), 'a batch of cat read and read is not progress');
ok(!&subs::coding_action_progress({ action => 'agent', scope => 'write' }),
	'a write-scope subagent is delegation and does not reset it');
ok(!&subs::coding_action_progress({ action => 'read' }), 'a read does not');
ok(!&subs::coding_action_progress({ action => 'terminal' }), 'the shell does not');
ok(!&subs::coding_action_progress({ action => 'patch', path => '.shots/AGENT-CHECKPOINT.md' }),
	'a patch to the .shots checkpoint does not reset the budget');
ok(!&subs::coding_action_progress({ action => 'write', path => '.shots/AGENT-CHECKPOINT.md' }),
	'neither does a write there');
ok(!&subs::coding_action_progress({ action => 'write', path => '/tmp/scratch.txt' }),
	'a write to /tmp does not reset it');
ok(&subs::coding_action_progress({ action => 'patch', path => 'lib/Real.pm' }),
	'a patch to a tracked file does reset it');
ok(&subs::coding_action_progress({ action => 'write', path => '.worktrees/task/t/new.t' },
	'wrote 40 bytes to .worktrees/task/t/new.t'),
	'a new (untracked) file in a worktree counts as a write');
ok(&subs::coding_action_progress({ action => 'write', path => 'lib/New.pm' },
	'wrote 40 bytes to lib/New.pm'),
	'a new file at the repo root counts as a write too');
ok(!&subs::coding_action_progress({ action => 'write', path => '.worktrees/task/.shots/AGENT-CHECKPOINT.md' }),
	'a scratch checkpoint inside a worktree still does not count');
ok(&subs::coding_action_progress({ actions => [
		{ action => 'write', path => '.worktrees/task/t/new.t' },
		{ action => 'run', command => 'perl -Ilib t/new.t' },
	] }, "[1/2] write .worktrees/task/t/new.t\nwrote 40 bytes\n[2/2] run\nok"),
	'a batch that writes a new file counts as progress');
ok(!&subs::coding_action_progress({ actions => [
		{ action => 'write', path => '.shots/AGENT-CHECKPOINT.md' },
		{ action => 'read', path => 'lib/Real.pm' },
	] }, 'wrote and read'),
	'a batch of only a scratch write and a read is not progress');
ok(!&subs::coding_action_progress({ actions => [
		{ action => 'write', path => '.worktrees/task/t/new.t' },
	] }, "[1/1] write .worktrees/task/t/new.t\nwrote 40 bytes\n\n[batch rolled back: 1 file(s) restored - nothing from this batch was kept]"),
	'a rolled-back batch write does not reset it');
ok(!&subs::coding_action_progress({ action => 'patch', path => 'lib/Real.pm' }, 'refused: no match'),
	'a refused patch does not reset it');
ok(!&subs::coding_action_progress({ action => 'write', path => 'lib/Real.pm' }, 'no change to lib/Real.pm'),
	'a no-op write does not reset it');
ok(survey_call('coding_path_scratch', '.shots/AGENT-CHECKPOINT.md'), 'the checkpoint path is scratch');
ok(!survey_call('coding_path_scratch', 'lib/JawnOS/Domain/Coding.pm'), 'a tracked source path is not scratch');

# --- the loop uses both halves ----------------------------------------------
my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/coding_survey_note\(\$read_streak, \$survey_soft, \$survey_hard\)/,
	'each turn carries the survey note at this conversation limits');
like($coding, qr/\$read_streak >= \$survey_hard/,
	'and the hard limit is checked');
like($coding, qr/refused: the survey budget is spent/,
	'with a refusal that says why');
like($coding, qr/Read-only actions \(including terminal\) are closed/,
	'and names the shell as closed too');
like($coding, qr/coding_survey_streak\(\$read_streak, \$action, \$refused_turn, \$obs\)/,
	'the streak moves only through coding_survey_streak with the observation: progress resets, a look advances, a refusal or a check leaves it');
like($coding, qr/\$survey_refusals >= 2/,
	'and two survey refusals in a row end the run');
like($coding, qr/NOTE:/,
	'and each turn carries one line of its reasoning forward');
like($coding, qr/coding_thinking_for_turn\(\$thinking, \$last_action/,
	'and each turn chooses its thinking level from the configured level and the last action');
like($coding, qr/\$last_action = \$action/,
	'and the last action is remembered for the next turn');
like($coding, qr/coding_thinking_for_turn\(\$opt->\{'thinking'\}/,
	'and a child turn chooses its thinking level from its own configured level');

# --- the prompt states the rule --------------------------------------------
{
	local *subs::code_index_enabled = sub { 1 };
	my $write = help::coding_prompt('guard', 'write');
	like($write, qr/A write task has a survey budget/,
		'a write prompt states the survey budget');
	like($write, qr/a read-only reply \(including a terminal survey\) is\s+refused/,
		'and that a read, including a shell survey, is refused when it is spent');
	my $read = help::coding_prompt('guard', 'read');
	unlike($read, qr/A write task has a survey budget/,
		'a read-only task has no such budget');
}

# --- /dev/null is not a destructive redirect --------------------------------
is(&subs::coding_terminal_destructive('git status 2>/dev/null'), '',
	'a redirect to /dev/null is benign');
is(&subs::coding_terminal_destructive('git diff 2>/dev/null | head -20'), '',
	'even when it feeds a pipe');
like(&subs::coding_terminal_destructive('echo x > /dev/sda'),
	qr/writes to a disk device/, 'a redirect to a disk device is staged');
like(&subs::coding_terminal_destructive('echo x > /etc/hosts'),
	qr/redirects output into a system path/, 'a redirect into a system path is staged');
like(source('perl/gb/coding_tools.jawncode'), qr/or to a disk device/,
	'the terminal description names the disk case');

like(source('perl/help/topics_apps.pl'), qr/stops surveying after a few read-only turns/,
	'the IDE help says the agent stops surveying');

# --- custom survey limits on the note ----------------------------------------
is(&subs::coding_survey_note(1, 2, 4), '', 'one read turn is below a custom soft limit of two');
like(&subs::coding_survey_note(3, 2, 4), qr/Stop the\s+broad survey/,
	'a custom soft limit warns at three turns');
unlike(&subs::coding_survey_note(3, 2, 4), qr/Survey budget spent/,
	'but three is not spent yet under a hard limit of four');
like(&subs::coding_survey_note(4, 2, 4), qr/Survey budget spent: 4 turns without a write/,
	'a custom hard limit spends at four and names the count');
like(&subs::coding_survey_note(0, 0, 1), qr/(?:Survey budget spent|Stop the\s+broad survey)/,
	'a zero soft limit is not free at once');
like(&subs::coding_survey_note(1, 0, 1), qr/Survey budget spent: 1 turns without a write/,
	'a hard limit of one spends on the first read turn');

my $bad_limits = eval { &subs::coding_survey_note(5, 6, 6) };
is($@, '', 'equal soft and hard limits do not crash the note');
is($bad_limits, '', 'five turns is still below an equal soft and hard limit of six');
like(&subs::coding_survey_note(6, 6, 6), qr/(?:Survey budget spent|Stop the\s+broad survey)/,
	'at an equal soft and hard limit it warns or spends, never silently passes');

# --- which terminal commands are only reads ----------------------------------
is(survey_call('coding_terminal_read_only', 'cat foo.pl'), 1, 'cat is a read-only terminal command');
is(survey_call('coding_terminal_read_only', 'sed -n 1,40p foo'), 1, 'a printing sed is read-only');
is(survey_call('coding_terminal_read_only', 'git status'), 1, 'git status is read-only');
is(survey_call('coding_terminal_read_only', 'grep -rn x lib/'), 1, 'a grep in the shell is read-only');
is(survey_call('coding_terminal_read_only', 'cargo test --features serve'), 0,
	'a cargo test is a check, not a read');
is(survey_call('coding_terminal_read_only', 'make -j4'), 0, 'a make is a check, not a read');
is(survey_call('coding_terminal_read_only', 'perl scripts/run_tests.pl'), 0,
	'a test script is a check, not a read');
is(survey_call('coding_terminal_read_only', 'cat foo > out.txt'), 0,
	'a redirect makes cat a write in the shell');
is(survey_call('coding_terminal_read_only', 'sed -i s/a/b/ foo'), 0, 'an in-place sed edits in place');
is(survey_call('coding_terminal_read_only', ''), 0, 'an empty command is not a read');

# --- how a turn moves the survey streak --------------------------------------
is(survey_call('coding_survey_streak', 3, { action => 'patch' }, 0), 0,
	'a patch resets the streak to zero');
is(survey_call('coding_survey_streak', 3, { action => 'cat', path => 'lib/Real.pm', mode => 'read' }, 0), 4,
	'cat read mode advances the survey streak as a look');
is(survey_call('coding_survey_streak', 3, { action => 'cat', path => 'lib/Real.pm', mode => 'append' }, 0), 0,
	'cat append mode resets the streak as progress');
is(survey_call('coding_survey_streak', 3, { action => 'read' }, 1), 3,
	'a refused read leaves the streak unchanged');
is(survey_call('coding_survey_streak', 3, { action => 'read' }, 0), 4,
	'a read increments the streak');
is(survey_call('coding_survey_streak', 3, { action => 'run', command => 'perl -Ilib t/1370-coding-survey.t' }, 0), 3,
	'a run check leaves the streak unchanged');
is(survey_call('coding_survey_streak', 3, { action => 'terminal', command => 'cat foo.pl' }, 0), 4,
	'a terminal read increments the streak');
is(survey_call('coding_survey_streak', 3, { action => 'terminal', command => 'cargo test --features serve' }, 0), 3,
	'a terminal check leaves the streak unchanged');
is(survey_call('coding_survey_streak', 3, { action => 'patch', path => '.shots/AGENT-CHECKPOINT.md' }, 0), 3,
	'a scratch patch leaves the streak unchanged');
is(survey_call('coding_survey_streak', 3, { action => 'patch', path => 'lib/Real.pm' }, 1), 3,
	'a refused patch leaves the streak unchanged');
is(survey_call('coding_survey_streak', 3, { action => 'write', path => '.worktrees/task/t/new.t' }, 0), 0,
	'a new file in a worktree resets the streak');
is(survey_call('coding_survey_streak', 3, { actions => [ { action => 'write', path => '.worktrees/task/t/new.t' } ] }, 0, 'wrote'), 0,
	'a batch write to a new file resets the streak');
is(survey_call('coding_survey_streak', 3, { action => 'agent', scope => 'write' }, 0), 3,
	'a write-scope subagent leaves the streak unchanged');
is(survey_call('coding_survey_streak', 3, { action => 'write', path => 'lib/Real.pm' }, 0, 'no change to lib/Real.pm'), 3,
	'a no-op write leaves the streak unchanged');

# --- the thinking level adapts per turn ---------------------------------------
is(survey_call('coding_thinking_for_turn', 'high', undef, 0, 6), 'high',
	'a first turn thinks at the configured level');
is(survey_call('coding_thinking_for_turn', 'high', { action => 'read' }, 1, 6), 'low',
	'a survey continuation after a read thinks low');
is(survey_call('coding_thinking_for_turn', 'high', { action => 'terminal', command => 'cat x' }, 2, 6), 'low',
	'a survey continuation after a terminal read thinks low');
is(survey_call('coding_thinking_for_turn', 'high', { action => 'read' }, 6, 6), 'high',
	'a decision turn at the soft survey limit thinks at the configured level');
is(survey_call('coding_thinking_for_turn', 'high', { action => 'patch', path => 'x' }, 0, 6), 'high',
	'a turn after a patch thinks at the configured level');
is(survey_call('coding_thinking_for_turn', 'high', { action => 'run', command => 'make' }, 3, 6), 'high',
	'a turn after a run check thinks at the configured level');
is(survey_call('coding_thinking_for_turn', '', { action => 'read' }, 0, 6), '',
	'no configured thinking stays off');
is(survey_call('coding_thinking_for_turn', 'low', { action => 'read' }, 0, 6), 'low',
	'a configured low stays low');
is(survey_call('coding_thinking_for_turn', 'max', { actions => [ { action => 'read' } ] }, 0, 6), 'low',
	'a survey continuation after a read-only batch thinks low');

# --- an escalated level latches, so the level stops flipping ------------------
# Flipping low/high between turns puts each call in a different provider
# cache slot (Ollama Cloud: 0% cached on a flip, 97% on a repeat), so one
# escalation sticks for the run; the first turn does not latch.
{
	my %state;
	is(&subs::coding_thinking_for_turn('high', undef, 0, 6, \%state), 'high',
		'with state, a first turn still thinks at the configured level');
	ok !$state{'latched'}, 'and the first turn does not latch it';
	is(&subs::coding_thinking_for_turn('high', { action => 'read' }, 1, 6, \%state), 'low',
		'a survey continuation still drops to low');
	is(&subs::coding_thinking_for_turn('high', { action => 'patch', path => 'x' }, 0, 6, \%state), 'high',
		'a turn after a patch escalates to the configured level');
	is($state{'latched'}, 'high', 'and that escalation latches');
	is(&subs::coding_thinking_for_turn('high', { action => 'read' }, 1, 6, \%state), 'high',
		'a later survey continuation keeps the latched level instead of flipping back to low');
}

# --- the task phase keeps the previous one when no keyword speaks ------------
is(&subs::coding_task_phase('can you build it?'), 'write', 'build is a write word now');
is(&subs::coding_task_phase('okay do those', 'write'), 'write',
	'no keyword keeps a write phase');
is(&subs::coding_task_phase('okay do those', 'read'), 'read',
	'no keyword keeps a read phase');
is(&subs::coding_task_phase('check the file', 'write'), 'read',
	'a read keyword overrides the previous write phase');
is(&subs::coding_task_phase('what changed', undef), 'read',
	'a question with no previous phase is a read');
is(&subs::coding_task_phase('fix it', 'read'), 'write',
	'a write keyword overrides the previous read phase');

# --- the reasoning digest keeps the last word, briefly -----------------------
is(survey_call('coding_reasoning_digest', ''), '', 'empty reasoning digests to nothing');
is(survey_call('coding_reasoning_digest', "  \n\t  "), '', 'whitespace-only reasoning digests to nothing');
is(survey_call('coding_reasoning_digest',
		"First paragraph is here and it is also fairly long.\n\nSecond paragraph is the last one here.\n\nThird paragraph is the actual last paragraph."),
	'Third paragraph is the actual last paragraph.',
	'the digest picks the last paragraph');
is(survey_call('coding_reasoning_digest',
		"An earlier paragraph that is definitely long enough to count.\n\ntiny"),
	'An earlier paragraph that is definitely long enough to count.',
	'a trailing paragraph too short to count is skipped');
is(survey_call('coding_reasoning_digest', "  hello   world\n  this is   reasoning  "),
	'hello world this is reasoning',
	'a single short paragraph is returned collapsed to one line');

my $long_digest = survey_call('coding_reasoning_digest', 'reasoning ' x 100);
ok(defined $long_digest && length($long_digest) <= 320,
	'a long reasoning is capped at 320 characters');

# --- a stopped run hands over what it did ------------------------------------
# Stored steps flatten a batch into one step per item, so the ranged and
# plain reads appear both inside their batch and as the single steps the
# record keeps; either shape the handoff reads, both paths are there.
my $handoff_steps = [
	{ action => { actions => [
			{ action => 'read', path => 'lib/JawnOS/Domain/Coding.pm', offset => 10, limit => 40 },
			{ action => 'read', path => 't/1370-coding-survey.t' },
		] }, observation => 'looked' },
	{ action => { action => 'read', path => 'lib/JawnOS/Domain/Coding.pm', offset => 10, limit => 40 },
		observation => 'looked' },
	{ action => { action => 'read', path => 't/1370-coding-survey.t' },
		observation => 'looked' },
	{ action => { action => 'patch', path => 'lib/JawnOS/Manager/Part29.pm' },
		observation => 'patched' },
];
my $handoff = survey_call('coding_run_handoff', $handoff_steps, 'survey budget spent');
like($handoff // '', qr/Reads:/, 'the handoff lists what was read');
like($handoff // '', qr/lib\/JawnOS\/Domain\/Coding\.pm/, 'with the first read path');
like($handoff // '', qr/t\/1370-coding-survey\.t/, 'and the second read path');
ok(defined $handoff && $handoff =~ /\b10\b/ && $handoff =~ /\b40\b/,
	'the ranged read keeps its offset and limit');
like($handoff // '', qr/Writes:/, 'the handoff lists what was written');
like($handoff // '', qr/lib\/JawnOS\/Manager\/Part29\.pm/, 'with the patch path');
like($handoff // '', qr/Stopped:\s*survey budget spent/,
	'and says why the run stopped');
ok(defined $handoff && length($handoff) <= 1650, 'the handoff stays within its length bound');
is(survey_call('coding_run_handoff', [], ''), '', 'no steps and no reason hand over nothing');
is(survey_call('coding_run_handoff', [], undef), '', 'no steps and no reason hand over nothing, undef too');

# --- the prompt states the batch rules ---------------------------------------
# A batch refusal costs a whole turn to discover, so semantic alone, locate
# for a name and the verbs that may batch are said before the first turn.
my $part29 = source('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/semantic goes alone in its own turn/,
	'the system prompt says semantic goes alone');
like($part29, qr/locate with body:true rather than grep/,
	'and to locate a named symbol with its body rather than grep it');
like($part29, qr/grep is for literals/, 'with grep kept for literals');
like($part29, qr/batch only the read\/check verbs plus write\/patch\/cat\/test\/run\/terminal/,
	'and names the verbs that may batch');

done_testing();

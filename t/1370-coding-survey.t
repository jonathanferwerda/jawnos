# tests-for: lib/JawnOS/Domain/Coding.pm perl/help.pl perl/help/topics_apps.pl perl/gb/coding_tools.jawncode
# covers:    A write run cannot read forever. Six turns that only read earn a
#           warning, twelve make a read-only reply refused until the agent
#           writes; a patch, write, bump or commit resets the budget. A Guard
#           shell does not mistake 2>/dev/null for a destructive redirect.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";
sub source { my ($p) = @_; open(my $fh, '<', "$root/$p") or die "$p: $!"; local $/; my $s = <$fh>; close $fh; return $s; }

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
ok(&subs::coding_action_read_only({ action => 'terminal' }), 'the shell is a look');
ok(&subs::coding_action_read_only({ action => 'agent', scope => 'read' }),
	'a read-scope subagent is a look');
ok(!&subs::coding_action_read_only({ action => 'agent', scope => 'write' }),
	'a write-scope subagent is not');
ok(!&subs::coding_action_read_only({ action => 'patch' }), 'a patch is not a look');
ok(!&subs::coding_action_read_only({ action => 'run' }), 'a check is not a read to refuse');

ok(&subs::coding_action_progress({ action => 'patch' }), 'a patch resets the budget');
ok(&subs::coding_action_progress({ action => 'write' }), 'a write resets it');
ok(&subs::coding_action_progress({ action => 'bump' }), 'a bump resets it');
ok(&subs::coding_action_progress({ action => 'commit' }), 'a commit resets it');
ok(&subs::coding_action_progress({ action => 'agent', scope => 'write' }),
	'a write-scope subagent resets it');
ok(!&subs::coding_action_progress({ action => 'read' }), 'a read does not');
ok(!&subs::coding_action_progress({ action => 'terminal' }), 'the shell does not');

# --- the loop uses both halves ----------------------------------------------
my $coding = source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/coding_survey_note\(\$read_streak\)/,
	'each turn carries the survey note');
like($coding, qr/\$read_streak >= \$coding_survey_hard/,
	'and the hard limit is checked');
like($coding, qr/refused: the survey budget is spent/,
	'with a refusal that says why');
like($coding, qr/Read-only actions \(including terminal\) are closed/,
	'and names the shell as closed too');
like($coding, qr/\$read_streak = &coding_action_progress\(\$action\) \? 0 : \$read_streak \+ 1/,
	'a progress turn resets the counter, a look advances it');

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

done_testing();

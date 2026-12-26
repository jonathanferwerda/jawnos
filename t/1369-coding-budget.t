# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm perl/help.pl templates/apps/ide_agent.html.ep templates/apps/coding_chat.html.ep templates/configure/plat_setting_list.html.ep public/js/manager/coding.js public/js/manager/ide_agent.js perl/help/topics_apps.pl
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

# --- the configured budget is capped at 300 ----------------------------------
{
	local *subs::setting_grabber = sub { '999' };
	is(&subs::coding_run_turn_max(), 300, 'a saved 500 or more is capped at 300');
}
{
	local *subs::setting_grabber = sub { '250' };
	is(&subs::coding_run_turn_max(), 250, 'a saved 250 runs at 250');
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
like($coding, qr/coding_turn_note\(\$tries, \$turn_max\)/,
	'every run call carries the turn note');
like($coding, qr/coding_turn_note\(\$turns, \$child_turns\)/,
	'and a subagent call carries its own');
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

my $help = source('perl/help/topics_apps.pl');
like($help, qr/typing \/compact in the composer/,
	'the help topic names the command');
like($help, qr/compacted on its own before the next run/,
	'and the automatic compaction');

done_testing();

# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Loader.pm public/js/manager/coding.js
# covers:    the two Coding-context savings - the protocols sent in full on a
#           run's first model call and as a digest after it, and the model
#           window that elides old observations in the prompt while the run
#           record keeps them whole, with a sticky elision boundary that makes
#           the prompt append-only between compactions, a cap sized from the
#           role's context and a staged action kept verbatim; and the trim
#           counters the run view carries and the panel's window line draws.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp ();
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use Test::More;

my $root = "$FindBin::Bin/..";

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;
require "$root/lib/JawnOS/Manager/Part29.pm";

# ---- the protocols: full on the first call, a digest after it ---------------
my $tmp = File::Temp->newdir;
open my $fh, '>', "$tmp/AGENTS.md" or die "AGENTS.md: $!";
print $fh "# House protocols\n\nPROTOCOL-MARKER: work only in this run's worktree.\n";
# A file the size of the real one, so the saving is measured, not assumed.
print $fh "- rule $_: keep the tree safe and the run bounded.\n" for 1 .. 300;
close $fh;

no warnings 'redefine', 'once';
local *subs::coding_conversation_access = sub { 'sandbox' };
local *subs::coding_conversation_folder = sub { "$tmp" };
local *subs::home = sub { '/nonexistent-for-this-test' };
local *help::coding_prompt = sub { 'BASE-RULES' };

my $full = Manager::coding_system_prompt('coding', { phase => 'write' });
my $digest = Manager::coding_system_prompt('coding', { phase => 'write', protocols => 'digest' });

like($full, qr/^BASE-RULES/s, 'the full form starts with the common rules');
like($full, qr/Codebase protocols \(follow these\):/, 'the first call carries the protocols heading');
like($full, qr/PROTOCOL-MARKER/, 'and the protocols file itself');
like($digest, qr/^BASE-RULES/s, 'the digest form starts with the same rules');
like($digest, qr/sent in full on this run's first call; they still apply/,
	'the later calls say the full text was already sent and still applies');
unlike($digest, qr/PROTOCOL-MARKER/, 'the digest does not re-send the file');
like($digest, qr/Full text: \Q$tmp\E\/AGENTS\.md\./, 'it points at the file to re-read');
ok(length($digest) < length($full) - 3000, 'the digest saves thousands of characters per call');
like($full, qr/never tests_for --staged/, 'the per-surface tests override survives in the full form');
like($digest, qr/never tests_for --staged/, 'and in the digest');
like($full, qr/Working folder: \Q$tmp\E/, 'the working folder is named in both forms');
like($digest, qr/Working folder: \Q$tmp\E/, 'including the digest');

# The choice is by call, and a two-call run never pays for a swap.
is(subs::coding_protocols_call(1, 60), 'full', 'the first call carries the full protocols');
is(subs::coding_protocols_call(2, 60), 'digest', 'the second call carries the digest');
is(subs::coding_protocols_call(30, 60), 'digest', 'and every call after it');
is(subs::coding_protocols_call(1, 2), 'full', 'a two-call run opens full');
is(subs::coding_protocols_call(2, 2), 'full', 'and never swaps, because no call follows to gain');
is(subs::coding_protocols_call(2, 3), 'digest', 'a three-call run swaps at its second call');
is(subs::coding_protocols_call(undef, undef), 'full', 'a missing turn is the first call');

my $coding_src = read_file("$root/lib/JawnOS/Domain/Coding.pm");
like($coding_src, qr/my \$system = &coding_protocols_call\(\$tries, \$turn_max\)/,
	'the run picks the form by its turn');
like($coding_src, qr/my \$system = &coding_protocols_call\(\$turns, \$coding_child_turns\)/,
	'a subagent does the same across its own turns');
like($coding_src, qr/protocols => 'digest'/, 'and builds the digest prompt');
like($coding_src, qr/my \$window_now = sub \{/, 'the model window is built instead of the whole stream');
like($coding_src, qr/coding_model_window\(\\\@lines, \{ protect => \[ keys %staged_turn \], cap => \$window_cap, keep_from => \$window_keep_from \}\)/,
	'the staged turns are protected and the elision boundary is carried forward');
like($coding_src, qr/log_writer\('coding run ' \. \$id \. ': model window trimmed to '/,
	'a trim is logged');
my $loader_src = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader_src, qr/coding_protocols_call coding_semantic_hint_wanted/, 'the protocol choice is in the domain map');
like($loader_src, qr/coding_window_label coding_window_summary coding_window_budget coding_window_cap_for coding_window_trim_note coding_model_window/,
	'and the window helpers are too');

# ---- the window: old observations elided, the record whole ------------------
my $filler = 'x' x 400;
my (@lines, @steps);
push @lines, 'USER: earlier ask', 'AGENT: earlier answer', 'TASK: TASK-MARKER: make the change';
for my $i (1 .. 24) {
	my $action = { action => 'read', path => "lib/file$i.pm" };
	my $obs = "OBS-$i-HEAD\n$filler OBS-$i-TAIL";
	push @lines, 'ACTION: ' . encode_json($action);
	push @lines, 'OBSERVATION: ' . $obs;
	# the durable record the run keeps beside the stream
	push @steps, { action => $action, observation => subs::coding_step_view($obs) };
}
my $stream = join("\n", @lines);
my $w = subs::coding_model_window(\@lines, { cap => 11000 });
like($w->{text}, qr/TASK-MARKER/, 'the current task stays in the window');
like($w->{text}, qr/OBS-24-TAIL/, 'the newest observation stays verbatim');
like($w->{text}, qr/OBS-20-TAIL/, 'the recent turns stay verbatim');
unlike($w->{text}, qr/OBS-1-TAIL/, 'an old observation is no longer sent whole');
like($w->{text}, qr/STEP \(elided\): read lib\/file1\.pm -> OBS-1-HEAD/,
	'an old step is one line: what was tried and what came back');
ok($w->{chars} < length($stream), 'the window is smaller than the run stream');
cmp_ok($w->{elided}, '>', 0, 'and it says how many steps it elided');
is($w->{steps}, 24, 'every step is still counted');
cmp_ok($w->{keep_from}, '>', 0, 'the elision boundary is reported for the next call');

# The boundary is sticky: a run that carries keep_from forward gets an
# append-only prompt, which is what lets a provider cache reach the whole
# conversation instead of only the system prompt.
my $stable = subs::coding_model_window(\@lines, { cap => 11000, keep_from => $w->{keep_from} });
is($stable->{text}, $w->{text}, 'the same stream and boundary make the same window');
my @more = (@lines,
	'ACTION: ' . encode_json({ action => 'read', path => 'lib/file25.pm' }),
	'OBSERVATION: OBS-25-HEAD ' . ('y' x 100) . ' OBS-25-TAIL');
my $grown = subs::coding_model_window(\@more, { cap => 11000, keep_from => $w->{keep_from} });
is(index($grown->{text}, $w->{text}), 0,
	'the next turn extends the previous window byte for byte while under budget');

# Under a generous budget nothing is elided at all, so a cloud model's prompt
# is append-only for the whole run.
my $roomy = subs::coding_model_window(\@lines, { cap => 1_000_000 });
is($roomy->{keep_from}, 0, 'a window with room keeps every turn from the first');
like($roomy->{text}, qr/OBS-1-TAIL/, 'including the oldest observation');
ok(!$roomy->{trimmed}, 'and reports no trim');

# A long run on a cloud-sized window is a strict prefix chain: every turn adds
# its own ACTION/OBSERVATION and changes nothing behind it, which is what the
# provider cache needs.
my (@long, $keep) = ('TASK: LONG-RUN');
my $prev = subs::coding_model_window(\@long, { cap => 2_900_000 });
for my $i (1 .. 12) {
	push @long, 'ACTION: ' . encode_json({ action => 'read', path => "lib/long$i.pm" }),
		'OBSERVATION: ' . ('z' x 200) . " LONG-TAIL-$i";
	my $cur = subs::coding_model_window(\@long, { cap => 2_900_000, keep_from => $keep });
	$keep = $cur->{keep_from};
	is($keep, 0, "long turn $i keeps the whole run");
	is(index($cur->{text}, $prev->{text}), 0, "long turn $i extends the previous prompt byte for byte");
	$prev = $cur;
}

# The durable record is untouched: only the prompt shrank.
is(scalar @steps, 24, 'the run record still holds every step');
like($steps[0]{observation}, qr/OBS-1-HEAD/, 'including the oldest observation, whole');
like($stream, qr/OBS-1-TAIL/, 'the run stream itself keeps every byte');

# A step that staged something for the person's yes is never elided.
my $staged = subs::coding_model_window(\@lines, { protect => [1], cap => 11000 });
like($staged->{text}, qr/OBS-2-TAIL/, 'a staged step stays verbatim while the rest elide');
unlike($staged->{text}, qr/OBS-1-TAIL/, 'its neighbours still elide');

# ---- the hard cap ----------------------------------------------------------
my $capped = subs::coding_model_window(\@lines, { cap => 6000 });
cmp_ok($capped->{chars}, '<=', 6000, 'the window never exceeds its cap');
ok($capped->{trimmed}, 'and reports that it trimmed');
like($capped->{text}, qr/TASK-MARKER/, 'the task survives the cap');
like($capped->{text}, qr/OBS-24-TAIL/, 'and the newest observation does too');

my @huge = (
	'TASK: TASK-MARKER: a pathological run',
	'ACTION: ' . encode_json({ action => 'read', path => 'huge.bin' }),
	'OBSERVATION: ' . ('z' x 60000),
);
my $big = subs::coding_model_window(\@huge, { cap => 4000 });
cmp_ok($big->{chars}, '<=', 4000, 'a single oversized observation is bounded too');
ok($big->{capped}, 'and the cap is what bounded it');

# ---- the cost ceilings ------------------------------------------------------
# The thread head follows the model window: a big window keeps it whole, while
# the unknown-context fallback still bounds it.
my @big_head = (
	'USER: ' . ('u' x 50000),
	'AGENT: ' . ('a' x 50000),
	'TASK: TASK-MARKER: a long thread',
	'ACTION: ' . encode_json({ action => 'read', path => 'tail.txt' }),
	'OBSERVATION: HEAD ' . ('h' x 100) . ' TAIL-MARKER',
);
my $head_window = subs::coding_model_window(\@big_head, { cap => 1_000_000 });
cmp_ok($head_window->{chars}, '>', 90000, 'a large model window keeps the whole thread head');
like($head_window->{text}, qr/TASK-MARKER/, 'the task survives in the whole head');
like($head_window->{text}, qr/TAIL-MARKER/, 'and the newest step does too');
my $head_capped = subs::coding_model_window(\@big_head, { cap => 60000 });
cmp_ok($head_capped->{chars}, '<', 40000, 'the unknown-context fallback still bounds the head');
like($head_capped->{text}, qr/TASK-MARKER/, 'its task survives');
like($head_capped->{text}, qr/TAIL-MARKER/, 'and its newest step');

# One observation is bounded before the window cap, with its tail kept.
my $one = subs::coding_window_turn(
	'ACTION: ' . encode_json({ action => 'read', path => 'big.txt' })
	. "\nOBSERVATION: " . ('a' x 9000) . 'MIDDLE' . ('z' x 9000) . 'TAIL-MARKER');
cmp_ok(length($one), '<=', 12000 + 250, 'a huge observation is bounded');
like($one, qr/observation trimmed to 12000 chars/, 'and says how to get the rest');
like($one, qr/TAIL-MARKER/, 'the tail survives the observation cap');

# An empty or task-only stream stays as it is.
is(subs::coding_model_window([], {})->{'text'}, '', 'no lines make an empty window');
is(subs::coding_model_window([ 'TASK: only'], {})->{'text'}, 'TASK: only',
	'a task with no steps is sent unchanged');
ok(!subs::coding_model_window([ 'TASK: only'], {})->{'trimmed'}, 'and is not called trimmed');

# ---- the cap is sized from the role's context ------------------------------
# (num_ctx - system-prompt tokens - output budget) * 3 chars per token, with
# the system prompt's characters converted at the same conservative ratio.
is(subs::coding_window_budget(32768, 12000, 8192), 3 * (32768 - 4004 - 8192),
	'the cap is the context left after the system prompt and output budget');
my $cap_16 = subs::coding_window_budget(16384, 12000, 8192);
my $cap_32 = subs::coding_window_budget(32768, 12000, 8192);
my $cap_64 = subs::coding_window_budget(65536, 12000, 8192);
cmp_ok($cap_64, '>', $cap_32, 'a larger context gets a larger window');
cmp_ok($cap_32, '>', $cap_16, 'a smaller context gets a smaller window');
cmp_ok(subs::coding_window_budget(32768, 24000, 8192), '<', $cap_32,
	'a longer system prompt leaves the history less room');
cmp_ok(subs::coding_window_budget(32768, 12000, 16384), '<', $cap_32,
	'a larger output budget leaves the history less room');
is(subs::coding_window_budget(8192, 12000, 8192), 4000,
	'a context with no room left still gets the task-and-tail floor');
is(subs::coding_window_budget(undef, 12000, 8192), 60000,
	'an unknown context keeps the 60,000 fallback');
is(subs::coding_window_budget(0, 0, 0), 60000, 'a context of zero is unknown too');
is(subs::coding_window_cap_for('openai:gpt-5', 12000, ''),
	subs::coding_window_budget(400000, 12000, 8192),
	'a cloud model is sized from its own published window');
cmp_ok(subs::coding_window_cap_for('openai:gpt-5', 12000, ''), '>', 60000,
	'which is far more than the fixed fallback');
is(subs::coding_window_cap_for('openai:my-in-house-model', 12000, ''),
	60000, 'a model whose window this house cannot know keeps the fallback');
is(subs::coding_window_cap_for(undef, 12000, ''), 60000, 'a run with no model keeps it too');

# ---- the counters ----------------------------------------------------------
is_deeply(
	subs::coding_window_trim_note(undef, 50000, 8000),
	{ trims => 1, chars_elided => 42000, tokens_saved => 10500 },
	'one trim counts the elided characters and their tokens');
my $once = subs::coding_window_trim_note(undef, 50000, 8000);
is_deeply(
	subs::coding_window_trim_note($once, 60000, 30000),
	{ trims => 2, chars_elided => 72000, tokens_saved => 18000 },
	'a second trim adds to the run totals');
is(subs::coding_window_trim_note(undef, 100, 200)->{'chars_elided'}, 0,
	'a window larger than the stream saved nothing');
is($w->{'full_chars'}, length($stream), 'the window reports the stream it started from');
cmp_ok($w->{'chars'}, '<', $w->{'full_chars'}, 'and the bytes a trim kept out of the prompt');

# ---- the panel reads them --------------------------------------------------
my $view = do {
	no warnings 'redefine';
	local *subs::coding_run_state_load = sub {
		{
			conversation => 'coding', state => 'finished', steps => [],
			window_trim => { trims => 3, chars_elided => 42180, tokens_saved => 10545 },
		}
	};
	local *subs::coding_run_spend = sub { { calls => 6, tokens_in => 100, tokens_out => 50, tokens_cached => 0 } };
	local *subs::coding_conversation_cost = sub { {} };
	local *subs::coding_minion = sub { die "no database in this test\n" };
	local *subs::coding_worker_alive = sub { 0 };
	subs::coding_run_view(7);
};
is_deeply($view->{'window_trim'},
	{ trims => 3, chars_elided => 42180, tokens_saved => 10545 },
	'the run view exposes the trim counters');
my $plain = do {
	no warnings 'redefine';
	local *subs::coding_run_state_load = sub { { conversation => 'coding', state => 'finished', steps => [] } };
	local *subs::coding_run_spend = sub { { calls => 1, tokens_in => 1, tokens_out => 1 } };
	local *subs::coding_conversation_cost = sub { {} };
	local *subs::coding_minion = sub { die "no database in this test\n" };
	local *subs::coding_worker_alive = sub { 0 };
	subs::coding_run_view(8);
};
is_deeply($plain->{'window_trim'}, { trims => 0, chars_elided => 0, tokens_saved => 0 },
	'a run that never trimmed reads zeros');

my $js = read_file("$root/public/js/manager/coding.js");
like($js, qr/function codingChatWindowLine\(mount, run, trim\)/, 'the panel has a window summary line');
like($js, qr/var trims = parseInt\(t\.trims, 10\) \|\| 0;\n\tif \(trims < 1\) \{ return; \}/,
	'it draws nothing when the run never trimmed');
like($js, qr/trims, codingChatCount\(chars\), codingChatCount\(tok\)/,
	'and otherwise names the trims, the characters and the tokens');
like($js, qr/codingChatWindowLine\(mount, run \|\| r\.run, r\.window_trim\)/,
	'a finished run draws it from the run view');
like($js, qr/codingChatWindowLine\(p, r\.run, r\.window_trim\)/,
	'a restored run draws it too');
like($coding_src, qr/my \$window_cap = &coding_window_cap_for\(\$model, length \$system_full, \$thinking\)/,
	'the run sizes its window from the role context');
like($coding_src, qr/cap => \$window_cap, keep_from => \$window_keep_from \}/,
	'and the window is built with that cap and the carried boundary');
like($coding_src, qr/coding_window_trim_note\(\n?\s*\$state->\{'window_trim'\}/,
	'a trim updates the run counters');
my $loader_now = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader_now, qr/coding_window_budget coding_window_cap_for coding_window_trim_note/,
	'the new window helpers are in the domain map');

done_testing();

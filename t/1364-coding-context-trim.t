# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Loader.pm public/js/manager/coding.js
# covers:    the Coding context shape - the full protocols ride every call so
#           the head never changes mid-run, and the model window elides old
#           observations only on a real overflow while the run record keeps
#           them whole, with a sticky elision boundary that makes the prompt
#           append-only between compactions, a cap sized from the role's context
#           and a staged action kept verbatim; the window a pass hands to the
#           next pass so a follow-up run extends the last request, and the
#           thinking slot that keeps the boundary call in the same cache slot;
#           and the trim counters the run view carries and the panel's window
#           line draws.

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
use File::Temp ();
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use Test::More;

my $root = "$FindBin::Bin/..";

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;
require JawnOS::Domain::AgentStore;
require "$root/lib/JawnOS/Manager/Part29.pm";

# Load Key (home's module) before the *subs::home stub below: the first
# coding_project_list read reaches setting_grabber, which lazy-loads Key and
# would redefine the real home over the stub, so the first prompt built here
# would differ from every later one (see Loader::preload).
subs::preload('home');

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
# The old digest option is accepted and ignored: the head cannot change mid-run.
my $again = Manager::coding_system_prompt('coding', { phase => 'write', protocols => 'digest' });

like($full, qr/^BASE-RULES/s, 'the prompt starts with the common rules');
like($full, qr/Codebase protocols \(follow these\):/, 'the first call carries the protocols heading');
like($full, qr/PROTOCOL-MARKER/, 'and the protocols file itself');
is($again, $full, 'a digest request no longer changes the prompt');
like($again, qr/PROTOCOL-MARKER/, 'the full protocols stay in the stable head');
like($full, qr/never tests_for --staged/, 'the per-surface tests override survives');
like($full, qr/Working folder: \Q$tmp\E/, 'the working folder is named');

my $coding_src = module_source('lib/JawnOS/Domain/Coding.pm');
unlike($coding_src, qr/coding_protocols_call/, 'there is no per-call protocols swap');
unlike($coding_src, qr/system_digest/, 'and no digest prompt is built');
like($coding_src, qr/my \$system = \$system_full;/, 'the run always sends the full system prompt');
like($coding_src, qr/my \$window_now = sub \{/, 'the model window is built instead of the whole stream');
like($coding_src, qr/coding_model_window\(\\\@lines, \{ protect => \[ keys %staged_turn \], cap => \$window_cap, keep_from => \$window_keep_from \}\)/,
	'the staged turns are protected and the elision boundary is carried forward');
like($coding_src, qr/log_writer\('coding run ' \. \$id \. ': model window trimmed to '/,
	'a trim is logged');
my $loader_src = read_file("$root/lib/JawnOS/Domain/Loader.pm");
unlike($loader_src, qr/coding_protocols_call/, 'the removed swap is out of the domain map');
for my $helper (qw(coding_window_label coding_window_summary coding_window_budget coding_window_cap_for coding_window_trim_note coding_model_window)) {
	like($loader_src, qr/\b\Q$helper\E\b/, "the window helper $helper is in the domain map");
}
like($loader_src, qr/coding_thread_lines/, 'the thread/window seam is in the domain map');
like($loader_src, qr/agent_store_window_save agent_store_window_load agent_store_window_forget/,
	'and the window store is in the AgentStore map');
like($coding_src, qr/agent_store_window_load\(\$conversation\)/,
	'a run reads the carried window before it builds its history');
like($coding_src, qr/agent_store_window_save\(\$conversation, \$history_sent, \$window_turns, \$id, \$history_thinking, \$history_lines, \$semantic_hint\)/,
	'and hands the next pass its window, logical records, thinking slot and system hint');
like($coding_src, qr/\? \$opt->\{'system'\}\n\s+: &Manager::coding_system_prompt\(\$opt->\{'conversation'\}, \{ phase => \$opt->\{'phase'\} \}\)/,
	'the subagent uses the parent run\'s exact system prompt when passed one');
like($coding_src, qr/\. \$child_tail;/,
	'and its subagent tail rides in the first user message instead of the shared head');
like($coding_src, qr/conversation => \$conversation,\n\s+phase\s+=> \$phase,\n\s+system\s+=> \$system_full,/,
	'and the run passes its phase and exact system prompt to the subagent batch');
like($coding_src, qr/agent_store_window_forget\(\$conversation\)/,
	'a compaction drops the window it replaced');
like($coding_src, qr/\$window_used && ref \$carried eq 'HASH'/,
	'only a carried window seeds the boundary slot');
like($coding_src, qr/\$think_state\{'first'\} = \$carried->\{'thinking'\}/,
	'with the level its last call ran at');
like(read_file("$root/lib/JawnOS/Domain/AgentStore.pm"), qr/sub agent_store_window_save\b/,
	'the store keeps one window per conversation');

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

# ---- a pass hands its window to the next pass -------------------------------
# A conversation's follow-up run starts from the previous run's history text,
# not from the thread alone: the request extends the last request, so the
# provider's prefix cache reaches the prior pass and its observations stay in
# the prompt.
my $thread = [ { role => 'user', content => 'first ask' } ];
my ($pass1, $carry1, $used1) = subs::coding_thread_lines(undef, $thread, 'task one');
is($carry1, 2, 'a first pass records the thread once its task is saved');
is($used1, 0, 'and says it did not carry a window');
is_deeply([ @{$pass1}[ -2 .. -1 ] ], [ 'USER: task one', 'TASK: task one' ],
	'the task is the last thing the first pass sends');
my $win1 = subs::coding_model_window($pass1, { cap => 1_000_000 });

# The caller saves the task and, when the pass ends, the answer to the thread.
push @{$thread}, { role => 'user', content => 'task one' };
push @{$thread}, { role => 'assistant', content => 'first answer' };
my ($pass2, $carry2, $used2) = subs::coding_thread_lines(
	{ text => $win1->{text}, turns => $carry1, thinking => 'high' }, $thread, 'task two');
my $win2 = subs::coding_model_window($pass2, { cap => 1_000_000 });
is($used2, 1, 'a follow-up pass says it carried the window');
is(index($win2->{text}, $win1->{text}), 0,
	'the second pass extends the first pass window byte for byte');
like($win2->{text}, qr/^AGENT: first answer$/m, 'it carries the answer saved since');
like($win2->{text}, qr/^TASK: task two$/m, 'and appends the new task last');
is($carry2, 4, 'the next cursor includes the new task');

# A compacted or forgotten thread is shorter than the window's cursor: the
# window belongs to a history that no longer exists, so rebuild from the thread.
my ($pass3, undef, $used3) = subs::coding_thread_lines(
	{ text => 'OLD-WINDOW', turns => 9 }, $thread, 'task three');
is($used3, 0, 'a compacted thread says the window was not used');
unlike(join("\n", @{$pass3}), qr/OLD-WINDOW/, 'a compacted thread drops the stale window');
like(join("\n", @{$pass3}), qr/^AGENT: first answer$/m, 'and still carries the thread');

# A window more than 40 turns behind is not worth replaying either.
my @long_thread = map { { role => ($_ % 2 ? 'assistant' : 'user'), content => "turn $_" } } 1 .. 60;
my ($pass4) = subs::coding_thread_lines(
	{ text => 'OLD-WINDOW', turns => 1 }, \@long_thread, 'task four');
unlike(join("\n", @{$pass4}), qr/OLD-WINDOW/, 'a window 40+ turns behind is dropped');
unlike(join("\n", @{$pass4}), qr/^USER: turn 1$/m, 'and the old thread head is not replayed');

# ---- a carried trimmed window keeps its elided block in the prefix zone -----
# The old carried text was re-parsed as thread head when it started with
# summaries, so the next pass spent the prefix budget again beside the frozen
# block and fell back to a trimmed tail. The block is now marked and counted
# once, and the thread head stays the only head-trimmed region.
{
	my $small = 4000;
	my @stream = ('USER: task one', 'TASK: task one');
	for my $i (1 .. 30) {
		push @stream,
			'ACTION: ' . encode_json({ action => 'read', path => "lib/file$i.pm" }),
			'OBSERVATION: OBS-' . $i . ' ' . ('x' x 300) . " END$i";
	}
	my ($keep, $last) = (0, undef);
	for my $n (1 .. 30) {
		my @cur = @stream[ 0 .. 1 + 2 * $n ];
		$last = subs::coding_model_window(\@cur, { cap => $small, keep_from => $keep });
		$keep = $last->{keep_from};
	}
	my $saved = $last->{text};
	ok($last->{elided} > 0, 'the first pass compacted with summaries');
	like($saved, qr/^===JAWNOS-ELIDED-PREFIX===$/m, 'the elided block is marked in the saved window');
	my @reparsed = split /\n/, $saved;
	my $same = subs::coding_model_window(\@reparsed, { cap => $small });
	is($same->{text}, $saved, 'a saved window re-reads byte for byte before new turns');

	# A follow-up that stays under the cap extends the saved window exactly.
	my $room_keep = 0;
	my $room_win;
	for my $n (1 .. 9) {
		my @cur = @stream[ 0 .. 1 + 2 * $n ];
		$room_win = subs::coding_model_window(\@cur, { cap => $small, keep_from => $room_keep });
		$room_keep = $room_win->{keep_from};
	}
	ok(!$room_win->{trimmed}, 'the shorter pass has no elided block to carry');
	my @room2 = split /\n/, $room_win->{text};
	push @room2, 'AGENT: answer one', 'USER: task two', 'TASK: task two',
		'ACTION: ' . encode_json({ action => 'read', path => 'lib/next.pm' }),
		'OBSERVATION: NEXT-MARKER ' . ('y' x 100);
	my $room_carry = subs::coding_model_window(\@room2, { cap => $small });
	is(index($room_carry->{text}, $room_win->{text}), 0,
		'the follow-up extends the previous pass window byte for byte');

	# A follow-up that must compact keeps the old summaries, stays under the
	# cap, and then grows append-only again instead of trimming the tail.
	my @next = split /\n/, $saved;
	push @next, 'AGENT: answer one', 'USER: task two', 'TASK: task two';
	for my $i (31 .. 33) {
		push @next,
			'ACTION: ' . encode_json({ action => 'read', path => "lib/file$i.pm" }),
			'OBSERVATION: OBS-' . $i . ' ' . ('y' x 300) . " END$i";
	}
	my ($next_keep, @seen) = (0);
	for my $n (0 .. 2) {
		my @cur = @next[ 0 .. $#next - 2 * (2 - $n) ];
		my $w = subs::coding_model_window(\@cur, { cap => $small, keep_from => $next_keep });
		$next_keep = $w->{keep_from};
		push @seen, $w;
	}
	is($seen[0]{capped}, 0, 'the follow-up compacts instead of tripping the hard cap');
	like($seen[0]{text}, qr/STEP \(elided\):/, 'the old summaries survive the compaction');
	like($seen[0]{text}, qr/TASK: task two/, 'and the new task survives');
	ok($seen[0]{text} !~ /^\.\.\. \[window trimmed to fit\]/m, 'the task and head are not replaced by a tail');
	is($seen[1]{keep_from}, $seen[0]{keep_from}, 'the new boundary stays put after compaction');
	is(index($seen[1]{text}, $seen[0]{text}), 0, 'the next turn extends the compacted window byte for byte');
	cmp_ok($seen[2]{chars}, '<=', $small, 'and the whole follow-up stays inside the cap');

	# A window written before the markers is read the same way once.
	my @legacy = grep { $_ ne '===JAWNOS-ELIDED-PREFIX===' && $_ ne '===JAWNOS-END-ELIDED-PREFIX===' } split /\n/, $saved;
	my $legacy_win = subs::coding_model_window(\@legacy, { cap => $small });
	is($legacy_win->{text}, $saved, 'an unmarked legacy window is lifted back into the same block');

	# The head and the elided block share half the cap, so a long thread plus
	# summaries still leaves the body room to compact.
	my @big_head = ('USER: ' . ('u' x 1800), 'TASK: BIG-HEAD', 'ACTION: ' . encode_json({ action => 'read', path => 'a.pm' }), 'OBSERVATION: ' . ('o' x 200));
	for my $i (2 .. 20) {
		push @big_head,
			'ACTION: ' . encode_json({ action => 'read', path => "b$i.pm" }),
			'OBSERVATION: ' . ('o' x 320);
	}
	my $big_win = subs::coding_model_window(\@big_head, { cap => $small });
	is($big_win->{capped}, 0, 'a long thread head and many steps still compact inside the cap');
	cmp_ok($big_win->{chars}, '<=', $small, 'without exceeding the window cap');
}

# ---- the boundary call keeps the pass's cache slot --------------------------
# The window carries the level its last call ran at. The first call of the next
# pass takes that slot, so the request extends the predecessor in both bytes
# and options; the next turn adapts (and may latch) as usual.
is(subs::coding_thinking_for_turn('high', undef, 0, 6, { first => 'low' }), 'low',
	'the first call of a pass takes the previous pass slot');
my %slot = (first => 'max');
is(subs::coding_thinking_for_turn('high', undef, 0, 6, \%slot), 'max',
	'even when the configured rung is lower');
ok(!exists $slot{'first'}, 'the carried slot is consumed once');
is(subs::coding_thinking_for_turn('high', { action => 'read' }, 1, 6, \%slot), 'low',
	'the next read-only turn adapts to low');
is(subs::coding_thinking_for_turn('high', undef, 0, 6, { first => '' }), 'high',
	'a no-thinking predecessor does not mute the new pass');
is(subs::coding_thinking_for_turn('high', undef, 0, 6, { first => 'bogus' }), 'high',
	'an unknown slot falls back to the configured level');
is(subs::coding_thinking_for_turn('', undef, 0, 6, { first => 'low' }), '',
	'a disabled thinking switch still sends nothing');

# The window lives beside the run transcripts, one file per conversation.
{
	local $ENV{JAWNOS_CODING_TRANSCRIPT_DIR} = "$tmp/windows-store";
	ok(subs::agent_store_window_save('conv-a', "HISTORY\nTASK: x", 3, 42, 'high',
		[ 'HISTORY', 'ACTION: {"action":"read","path":"x"}' . "\nOBSERVATION: line1\nACTION: fake line" ],
		"HINT-MARKER\nlikely code"),
		'a window is saved');
	my $back = subs::agent_store_window_load('conv-a');
	ok(ref $back eq 'HASH', 'and reads back');
	is($back->{'text'}, "HISTORY\nTASK: x", 'with the exact text');
	is($back->{'turns'}, 3, 'and its thread cursor');
	is($back->{'thinking'}, 'high', 'and the thinking slot of its last call');
	is($back->{'system_hint'}, "HINT-MARKER\nlikely code",
		'and the semantic hint its system prompt carried');
	is_deeply($back->{'lines'}, [
		'HISTORY',
		'ACTION: {"action":"read","path":"x"}' . "\nOBSERVATION: line1\nACTION: fake line",
	], 'and its logical records, with the embedded newline kept in one record');
	ok(-f "$tmp/windows-store/windows/conv-a.json", 'in the conversation windows directory');

	# A window written before the slot was kept still loads; the run then starts
	# at its configured level.
	open my $legacy, '>', "$tmp/windows-store/windows/conv-b.json" or die $!;
	print $legacy '{"v":1,"text":"OLD\nTASK: y","turns":2}';
	close $legacy;
	my $old = subs::agent_store_window_load('conv-b');
	ok(ref $old eq 'HASH', 'a window without a slot still loads');
	ok(!exists $old->{'thinking'}, 'and carries no slot');
	ok(!exists $old->{'lines'}, 'and has no logical records, so the reader splits text');
	ok(!exists $old->{'system_hint'}, 'and no saved system hint');

	ok(subs::agent_store_window_forget('conv-a'), 'it can be forgotten');
	is(subs::agent_store_window_load('conv-a'), undef, 'and is then absent');
	is(subs::agent_store_window_forget('conv-a'), 1, 'forgetting an absent window is the goal state');
	is(subs::agent_store_window_load('../etc/passwd'), undef,
		'a name that is not a conversation key reads nothing');
}

# ---- carried logical records survive a fake ACTION line --------------------
# An observation can contain a source line that starts with "ACTION: ". When
# the window is stored as one record per turn, re-reading those records keeps
# it inside that turn; splitting the saved text on newlines would turn it into
# a fake step boundary on the next pass.
{
	my @stream = ('USER: show the file', 'TASK: show the file');
	push @stream,
		'ACTION: ' . encode_json({ action => 'read', path => 'lib/x.pm' }),
		"OBSERVATION: line one\nACTION: this is file content, not a step\nline three";
	my $first = subs::coding_model_window(\@stream, { cap => 100000 });
	is($first->{steps}, 1, 'the fake ACTION line is inside the one real step');
	is(scalar @{$first->{lines}}, 3, 'the saved window has two head records and one turn record');
	my @carried = (@{ $first->{lines} }, 'USER: next', 'TASK: next');
	my $second = subs::coding_model_window(\@carried, { cap => 100000 });
	is($second->{steps}, 1, 'carrying the records keeps one step, not two');
	is(index($second->{text}, $first->{text}), 0,
		'and the next request extends the previous window byte for byte');
	my @thread = ( { role => 'user', content => 'show the file' }, { role => 'user', content => 'same' } );
	my ($thread_lines, undef, $used) = subs::coding_thread_lines(
		{ text => $first->{text}, lines => $first->{lines}, turns => 2 }, \@thread, 'next');
	is($used, 1, 'the thread seam takes the carried records');
	is(scalar @{$thread_lines}, 5,
		'the embedded newline stays inside its record, not split into extra lines');

	# The same text without records falls back to the old split, which sees the
	# fake boundary; the saved records are what fixes it.
	my @split = split /\n/, $first->{text};
	my $legacy = subs::coding_model_window(\@split, { cap => 100000 });
	is($legacy->{steps}, 2, 'the old text-only fallback misreads the embedded line (hence the records)');
}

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

# ---- keeping the model context warm while the run waits --------------------

is(subs::coding_ping_due(100, 219, 120), 0, 'a quiet stretch under the interval does not ping');
is(subs::coding_ping_due(100, 220, 120), 1, 'the interval reached pings');
is(subs::coding_ping_due(100, 400, 0), 0, 'a zero interval disables pings');
is(subs::coding_ping_due(undef, 200), 1, 'an unknown last call is due once the interval has passed');

ok(subs::coding_action_evicts_cache({ action => 'semantic', query => 'x' }),
	'an embedding query can evict the local model cache');
ok(subs::coding_action_evicts_cache({ action => 'screen' }), 'a vision call can too');
ok(subs::coding_action_evicts_cache({ action => 'webui' }), 'and webui diagnostics');
ok(subs::coding_action_evicts_cache({ action => 'agent', task => 'x' }),
	'a subagent runs another context of the coding model');
ok(subs::coding_action_evicts_cache({ actions => [
	{ action => 'read', path => 'a' }, { action => 'webui', mode => 'errors' } ] }),
	'a batch containing one of those is evicting too');
ok(!subs::coding_action_evicts_cache({ action => 'read', path => 'a' }), 'a plain read does not');
ok(!subs::coding_action_evicts_cache({ action => 'terminal', command => 'ls' }), 'a terminal is warmed by its tick instead');
ok(!subs::coding_action_evicts_cache('semantic'), 'a non-hash action is not evicting');
{
	my @calls;
	no warnings 'redefine';
	local *subs::ai_model_provider = sub { $_[0] =~ /^ollama/ ? 'ollama_cloud' : 'openai' };
	local *subs::ai_chat_parts_with_fallback = sub {
		push @calls, [ @_ ];
		return ([ { type => 'text', text => '.' } ], undef);
	};
	is(subs::coding_model_ping('ollama_cloud:deepseek-v4.1-flash:1214', 'SYS', 'HIST', 'high',
		{ run => 12, why => 'long terminal' }), 1, 'the ping reports that it ran');
	is(scalar @calls, 1, 'one model request is made');
	my ($model, $fallback, $msgs, $slot, $role, $opt) = @{ $calls[0] };
	is($model, 'ollama_cloud:deepseek-v4.1-flash:1214', 'to the same model');
	is($fallback, '', 'with no fallback model, which would have a cold cache');
	is($role, 'coding_assistant', 'under the coding role');
	is($slot, 'high', 'in the same thinking slot the last call used');
	is($msgs->[0]{'content'}, 'SYS', 'the system prompt is the shared prefix');
	is($msgs->[1]{'content'}, 'HIST', 'the history is the shared prefix');
	is($msgs->[2]{'content'}, 'ping', 'with only a tiny trailing message');
	is($opt->{'ping'}, 1, 'the call is marked as a ping');
	is($opt->{'num_predict'}, 1, 'and bounded to one output token');
	is($opt->{'slot_wait'}, 3, 'and gives up rather than holding a tool wait on a busy provider');
	is($opt->{'run'}, 12, 'the spend is filed against the run');
	like($opt->{'cache_note'}, qr/keep-warm ping \(long terminal\)/, 'the note names why it pinged');
	is(subs::coding_model_ping('openai:gpt-4o', 'SYS', 'HIST', 'high', {}), 1,
		'a hosted prose model also pings');
	is($calls[1][3], '', 'without a thinking level on a content-cached provider');
	local *subs::ai_chat_parts_with_fallback = sub { return (undef, 'offline') };
	is(subs::coding_model_ping('openai:gpt-4o', 'SYS', 'HIST', '', {}), 0,
		'a failed ping is swallowed, not raised');
}
like($coding_src, qr/coding_action_evicts_cache\(\$action\)/,
	'the run loop refreshes its prefix after a cache-evicting tool');
like($coding_src, qr/coding_await_terminal\(\$id, \$conversation, \$action, \$why, undef, \$ping_run\)/,
	'a review wait gets the run ping too');
like($coding_src, qr/coding_model_ping\(\$model, \$keep_system, \$keep_history, \$keep_thinking/,
	'the main loop pings with its own stable prefix');
like($coding_src, qr/ai_model_ping_seconds\(\$model\)/,
	'and reads the provider\'s own ping interval');
like($coding_src, qr/return 0 if \$ping_seconds <= 0;/,
	'where 0 turns pings off for that provider');
like($coding_src, qr/ping => \$ping_run/,
	'and hands the ping to the tool executor');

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
for my $helper (qw(coding_window_budget coding_window_cap_for coding_window_trim_note)) {
	like($loader_now, qr/\b\Q$helper\E\b/, "the new window helper $helper is in the domain map");
}

done_testing();

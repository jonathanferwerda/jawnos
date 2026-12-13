# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Loader.pm
# covers:    the two Coding-context savings - the protocols sent in full on a
#           run's first model call and as a digest after it, and the model
#           window that elides old observations in the prompt while the run
#           record keeps them whole, with a hard cap and a staged action kept
#           verbatim.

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
like($coding_src, qr/coding_model_window\(\\\@lines, \{ protect => \[ keys %staged_turn \] \}\)/,
	'the staged turns are protected from elision');
like($coding_src, qr/log_writer\('coding run ' \. \$id \. ': model window trimmed to '/,
	'a trim is logged');
my $loader_src = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader_src, qr/coding_protocols_call coding_semantic_hint_wanted/, 'the protocol choice is in the domain map');
like($loader_src, qr/coding_window_label coding_window_summary coding_model_window/,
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
my $w = subs::coding_model_window(\@lines, {});
like($w->{text}, qr/TASK-MARKER/, 'the current task stays in the window');
like($w->{text}, qr/OBS-24-TAIL/, 'the newest observation stays verbatim');
like($w->{text}, qr/OBS-20-TAIL/, 'the recent turns stay verbatim');
unlike($w->{text}, qr/OBS-1-TAIL/, 'an old observation is no longer sent whole');
like($w->{text}, qr/STEP \(elided\): read lib\/file1\.pm -> OBS-1-HEAD/,
	'an old step is one line: what was tried and what came back');
ok($w->{chars} < length($stream), 'the window is smaller than the run stream');
cmp_ok($w->{elided}, '>', 0, 'and it says how many steps it elided');
is($w->{steps}, 24, 'every step is still counted');

# The durable record is untouched: only the prompt shrank.
is(scalar @steps, 24, 'the run record still holds every step');
like($steps[0]{observation}, qr/OBS-1-HEAD/, 'including the oldest observation, whole');
like($stream, qr/OBS-1-TAIL/, 'the run stream itself keeps every byte');

# A step that staged something for the person's yes is never elided.
my $staged = subs::coding_model_window(\@lines, { protect => [1], cap => 30000 });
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

# An empty or task-only stream stays as it is.
is(subs::coding_model_window([], {})->{'text'}, '', 'no lines make an empty window');
is(subs::coding_model_window([ 'TASK: only'], {})->{'text'}, 'TASK: only',
	'a task with no steps is sent unchanged');
ok(!subs::coding_model_window([ 'TASK: only'], {})->{'trimmed'}, 'and is not called trimmed');

done_testing();

# tests-for: scripts/guide_audit.pl
# covers:    The Guide's read-only turn-ledger audit. guide_audit_report() takes
#           fixture guide_turn rows (no database) and computes volume by surface
#           and path, the cache-hit rate, latency count/avg/p50/p95 and the
#           average by path, the fast/funnel vs model/remote share, verdict,
#           outcome and action_ok counts, top topics and verbs with failures,
#           repeated question signatures, the miss list with short excerpts and
#           the named error each failed turn kept, the semantic-pressure verdict,
#           and passes guide_rule_candidates()
#           through. A verified outcome is counted and printed; an unverified one
#           gets its own count and line but is not a failed/undone miss, and its
#           read-back sentence is printed under the question when the turn is a
#           miss for another reason. The JSON shape carries the same report, and --help exits 0
#           without opening a database. The Pen answer-cache counter rides beside
#           the Guide's windowed cache-hit block, printed as its own line. The
#           Guide's cache-hit block is also cut by the device that checked the
#           cache (volume.cache_hit.by_device), local machine first when the
#           caller names it, printed as a by-machine line only when more than
#           one device has counted. Each entry carries the house's machine label
#           when the caller passes its map, and the raw device when it does not.
#           An injected completion fixture prints the folded == COMPLETION block
#           (nine-flag summary and findings) and an unavailable one prints its
#           error line. Injected persona and legacy fixtures print the folded
#           == PERSONA and == LEGACY blocks (rate, drift, neediness, persona
#           name/active version, surface lines, retired verbs and non-zero
#           counts, and the zero-count case) and unavailable ones print their
#           error lines; the JSON carries both additively with no answer text.
#           The taxonomy fixture covers the voice_brain/intent/draft/
#           cache/data/feel paths, the embedded surface, blank outcomes as
#           missing, asked/discarded/handoff outcomes, misses.verify_miss, the
#           asks.apps breakdown with failures, and choice_rescue.total 0 instead
#           of null. The human report also ends with the RELATED AUDITS commands,
#           --help names the completion, persona and legacy blocks and companion
#           audits, and --db drives the CLI and its sibling completion, persona
#           and legacy audits against a throwaway SQLite store without touching
#           the house database.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);

my $root = "$FindBin::Bin/..";
require "$root/scripts/guide_audit.pl";

# --------------------------------------------------------------- fixtures
# Every timestamp is inside the seven-day window except $old, which must be
# dropped. The rows cover ask/act/voice/legacy/remote, fast/funnel/model/remote/
# legacy paths, numeric and missing latency, cache hits, good/bad verdicts, and
# the confirmed/ran/failed/undone/repeated outcomes.
my $now = 2_000_000_000_000;
my $at = sub { return $now - $_[0] * 1000 };
my $old = $now - 8 * 86400 * 1000 - 1000;

my @rows = (
	{   # 1 - a fast cached ask, good, and the first "play music" repeat
		timestamp => $at->(1), surface => 'ask', path => 'fast', device => 'machine-a',
		topic => 'music', question => 'How do I play music?',
		latency_ms => 100, cache_hit => '1', verdict => '1', outcome => 'confirmed',
		answer => 'SECRETANSWER', action_args => '{"password":"SECRETARGS"}',
	},
	{   # 2 - the same question, uncached, unrated, on another machine
		timestamp => $at->(2), surface => 'ask', path => 'fast', device => 'machine-b',
		topic => 'music', question => 'how do I play music',
		latency_ms => 200, cache_hit => '0',
	},
	{   # 3 - an acting turn on the funnel that ran
		timestamp => $at->(3), surface => 'act', path => 'funnel',
		topic => 'music', question => 'start the jazz playlist',
		latency_ms => 300, verdict => '1', action => 'start',
		action_ok => '1', outcome => 'ran',
	},
	{   # 4 - a voice ask with a bad verdict and a "weather today" repeat
		timestamp => $at->(4), surface => 'voice', path => 'fast', device => 'machine-b',
		topic => 'weather', question => 'what is the weather today?',
		latency_ms => 400, cache_hit => '0', verdict => '0',
	},
	{   # 5 - a model action that failed, with the named refusal it spoke
		timestamp => $at->(5), surface => 'act', path => 'model',
		topic => 'mail', question => 'send a message to testing',
		latency_ms => 500, action => 'message', action_ok => '0', outcome => 'failed',
		error => "no such command 'message'",
	},
	{   # 6 - a model ask with a bad verdict and an undone outcome
		timestamp => $at->(6), surface => 'ask', path => 'model',
		topic => 'music', question => 'Why is music broken??',
		latency_ms => 600, verdict => '0', outcome => 'undone',
	},
	{   # 7 - a legacy row with no usable latency
		timestamp => $at->(7), surface => 'legacy', path => 'legacy',
		topic => 'mail', question => 'How do I send mail?',
		latency_ms => '', verdict => '1',
	},
	{   # 8 - a remote turn with a repeated outcome and a "weather today" repeat
		timestamp => $at->(8), surface => 'remote', path => 'remote', device => 'machine-b',
		topic => 'weather', question => 'what is the weather today',
		latency_ms => 700, cache_hit => '1', outcome => 'repeated',
	},
	{   # 9 - outside the window, so it must not be counted
		timestamp => $old, surface => 'ask', path => 'fast',
		topic => 'music', question => 'an old question', latency_ms => 999, verdict => '0',
	},
);

my $candidates = [
	{ match => [qw(play music)], rule => 'when they ask about play music, answer with the steps that worked',
		app => 'music', good => 2, bad => 0, evidence => 2 },
	{ match => [qw(send mail)], rule => 'when they ask about send mail, avoid the answer that failed',
		app => 'mail', good => 0, bad => 2, evidence => 2 },
];

my $report = guide_audit_report(\@rows, $now,
	days => 7, limit => 10, candidates => $candidates, database => '/tmp/jawnos.db',
	pen_answer_cache => { hits => 7, misses => 3, updated => 1_900_000_000_000 });

# --------------------------------------------------------------- volume
is($report->{'total'}, 8, 'the window holds eight turns and drops the old one');
is($report->{'volume'}{'surfaces'}{'ask'}, 3, 'three ask turns');
is($report->{'volume'}{'surfaces'}{'act'}, 2, 'two act turns');
is($report->{'volume'}{'surfaces'}{'voice'}, 1, 'one voice turn');
is($report->{'volume'}{'surfaces'}{'legacy'}, 1, 'one legacy turn');
is($report->{'volume'}{'surfaces'}{'remote'}, 1, 'one remote turn');
is($report->{'volume'}{'paths'}{'fast'}, 3, 'three fast turns');
is($report->{'volume'}{'paths'}{'funnel'}, 1, 'one funnel turn');
is($report->{'volume'}{'paths'}{'model'}, 2, 'two model turns');
is($report->{'volume'}{'paths'}{'remote'}, 1, 'one remote turn');
is($report->{'volume'}{'paths'}{'legacy'}, 1, 'one legacy turn');
is($report->{'volume'}{'cache_hit'}{'hits'}, 2, 'two cache hits');
is($report->{'volume'}{'cache_hit'}{'known'}, 4, 'four turns say whether they hit');
is($report->{'volume'}{'cache_hit'}{'rate'}, 50, 'the cache-hit rate is 50 percent');

# The same window cut by the device that checked the cache. One row with no
# device (none in this fixture) would count in the total but name no machine.
my $guide_by_device = $report->{'volume'}{'cache_hit'}{'by_device'};
is(ref $guide_by_device, 'ARRAY', 'the Guide cache carries a per-device cut');
is(scalar @{ $guide_by_device || [] }, 2, 'one entry per device that checked the cache');
is($guide_by_device->[0]{'device'}, 'machine-a', 'sorted by name without a local hint');
is($guide_by_device->[0]{'hits'}, 1, 'the first device has one hit');
is($guide_by_device->[0]{'known'}, 1, 'of one turn that checked the cache');
is($guide_by_device->[0]{'rate'}, 100, 'so its rate is 100 percent');
is($guide_by_device->[1]{'device'}, 'machine-b', 'the second device follows');
is($guide_by_device->[1]{'hits'}, 1, 'with its own hit');
is($guide_by_device->[1]{'known'}, 3, 'of three turns');
is($guide_by_device->[1]{'rate'}, 33, 'and its own rounded rate');
my $device_known = 0;
$device_known += $_->{'known'} for @{ $guide_by_device };
is($device_known, $report->{'volume'}{'cache_hit'}{'known'},
	'the device rows add up to the house total, so no turn is lost or double-counted');
is($guide_by_device->[0]{'label'}, 'machine-a',
	'a caller with no machine map labels an entry with its raw device');

# The house's own machine labels: a key the map places gets its machine name,
# a key it cannot place keeps the raw device, and the raw key still sorts and
# leads. The report never invents a name of its own.
my $labelled = guide_audit_report(\@rows, $now,
	days => 7, limit => 10,
	device_labels => { 'machine-b' => 'Phone (mobile)' },
	local_device => 'machine-b');
my $labelled_devices = $labelled->{'volume'}{'cache_hit'}{'by_device'};
is($labelled_devices->[0]{'device'}, 'machine-b', 'the raw device still sorts and leads the cut');
is($labelled_devices->[0]{'label'}, 'Phone (mobile)',
	'a device key the house knows prints its machine label');
is($labelled_devices->[1]{'device'}, 'machine-a', 'the second key is untouched');
is($labelled_devices->[1]{'label'}, 'machine-a',
	'a device key no machine claims keeps the raw device as its label');
is($labelled->{'volume'}{'cache_hit'}{'hits'}, $report->{'volume'}{'cache_hit'}{'hits'},
	'a label changes no hit');
is($labelled->{'volume'}{'cache_hit'}{'known'}, $report->{'volume'}{'cache_hit'}{'known'},
	'and no denominator');

# The local machine leads the cut when the caller names it, whatever its name
# sorts as; the report echoes the name it led with.
my $local_first = guide_audit_report(\@rows, $now, days => 7, limit => 10, local_device => 'machine-b');
is($local_first->{'volume'}{'cache_hit'}{'local_device'}, 'machine-b',
	'the report names the local device it ordered by');
is($local_first->{'volume'}{'cache_hit'}{'by_device'}[0]{'device'}, 'machine-b',
	'and the local device leads the cut');

# A turn with no device still counts in the house total; it just cannot name a
# machine, and one machine alone does not earn a breakdown line.
my $no_device = guide_audit_report(
	[ { timestamp => $at->(1), cache_hit => '1' },
	  { timestamp => $at->(2), cache_hit => '0', device => 'machine-a' } ],
	$now, days => 7, limit => 10, local_device => 'machine-a');
is($no_device->{'volume'}{'cache_hit'}{'known'}, 2, 'a row with no device still counts in the total');
is(scalar @{ $no_device->{'volume'}{'cache_hit'}{'by_device'} }, 1,
	'but only the named device appears in the cut');

# ---- the Pen answer cache rides beside the Guide's figures -----------------
is($report->{'pen_answer_cache'}{'hits'}, 7, 'the Pen answer-cache hits are carried');
is($report->{'pen_answer_cache'}{'misses'}, 3, 'with its misses');
is($report->{'pen_answer_cache'}{'known'}, 10, 'the total is hits plus misses, so both denominate the rate');
is($report->{'pen_answer_cache'}{'rate'}, 70, 'the Pen hit rate is 70 percent');
is($report->{'pen_answer_cache'}{'updated'}, 1_900_000_000_000, 'and when it was last written rides along');
{
	my $bare = guide_audit_report(\@rows, $now, days => 7, limit => 10);
	is($bare->{'pen_answer_cache'}{'known'}, 0, 'a caller that passes no counter gets a zero block');
	is($bare->{'pen_answer_cache'}{'rate'}, 0, 'and a zero rate rather than a divide-by-zero');
	ok(!exists $bare->{'pen_answer_cache'}{'updated'}, 'with no made-up update time');
}

# --------------------------------------------------------------- speed
is($report->{'speed'}{'count'}, 7, 'seven turns carry a numeric latency');
is($report->{'speed'}{'avg'}, 400, 'the average latency is 400 ms');
is($report->{'speed'}{'p50'}, 400, 'p50 is 400 ms');
is($report->{'speed'}{'p95'}, 700, 'p95 is 700 ms');
is($report->{'speed'}{'by_path'}{'fast'}{'count'}, 3, 'fast has three timed turns');
is($report->{'speed'}{'by_path'}{'fast'}{'avg'}, 233, 'the fast average is 233 ms');
is($report->{'speed'}{'by_path'}{'model'}{'avg'}, 550, 'the model average is 550 ms');
is($report->{'speed'}{'by_path'}{'remote'}{'avg'}, 700, 'the remote average is 700 ms');
ok(!exists $report->{'speed'}{'by_path'}{'legacy'}, 'a legacy turn with no latency has no path average');
is($report->{'speed'}{'fast_share'}, 50, 'half the turns are on fast/funnel');
is($report->{'speed'}{'model_share'}, 38, '37.5 percent rounds to 38 on model/remote');

# --------------------------------------------------------------- quality
is($report->{'quality'}{'verdict'}{'good'}, 3, 'three good verdicts');
is($report->{'quality'}{'verdict'}{'bad'}, 2, 'two bad verdicts');
is($report->{'quality'}{'verdict'}{'unrated'}, 3, 'three unrated turns');
is($report->{'quality'}{'outcome'}{'confirmed'}, 1, 'one confirmed outcome');
is($report->{'quality'}{'outcome'}{'ran'}, 1, 'one ran outcome');
is($report->{'quality'}{'outcome'}{'failed'}, 1, 'one failed outcome');
is($report->{'quality'}{'outcome'}{'undone'}, 1, 'one undone outcome');
is($report->{'quality'}{'outcome'}{'repeated'}, 1, 'one repeated outcome');
is($report->{'quality'}{'outcome'}{'staged'}, 0, 'an unset outcome label is still reported as zero');
is($report->{'quality'}{'action_ok'}{'ok'}, 1, 'one action worked');
is($report->{'quality'}{'action_ok'}{'failed'}, 1, 'one action failed');
is($report->{'quality'}{'action_ok'}{'unknown'}, 6, 'six turns have no action result');

# --------------------------------------------------------------- what people ask
my @topics = @{ $report->{'asks'}{'topics'} };
is(scalar @topics, 3, 'three topics are named');
is($topics[0]{'topic'}, 'music', 'music is the top topic');
is($topics[0]{'n'}, 4, 'music was asked four times');
is($topics[1]{'topic'}, 'mail', 'mail sorts before weather on the tie');
is($topics[2]{'topic'}, 'weather', 'weather is the third topic');

my %verbs = map { $_->{'verb'} => $_ } @{ $report->{'asks'}{'verbs'} };
is($verbs{'start'}{'n'}, 1, 'start was attempted once');
is($verbs{'start'}{'failed'}, 0, 'the start action did not fail');
is($verbs{'message'}{'n'}, 1, 'message was attempted once');
is($verbs{'message'}{'failed'}, 1, 'the message action failed');

my %repeats = map { $_->{'signature'} => $_ } @{ $report->{'asks'}{'repeats'} };
is(scalar keys %repeats, 2, 'two question signatures repeat');
is($repeats{'play music'}{'count'}, 2, '"play music" was asked twice');
is($repeats{'weather today'}{'count'}, 2, '"weather today" was asked twice');
is($repeats{'play music'}{'question'}, 'How do I play music?',
	'a repeat shows the newest turn in the person\'s own words');

# --------------------------------------------------------------- misses
my $misses = $report->{'misses'};
is($misses->{'total'}, 6, 'six rows miss');
is($misses->{'verdict_bad'}, 2, 'two rows carry a bad verdict');
is($misses->{'outcome_bad'}, 2, 'two rows carry a failed or undone outcome');
is($misses->{'repeated'}, 4, 'four rows belong to a repeated question');
is($misses->{'repeated_signatures'}, 2, 'in two repeated signatures');
is(scalar @{ $misses->{'items'} }, 6, 'every miss fits under the default limit');
is_deeply($misses->{'items'}[0]{'kinds'}, ['verdict', 'repeat'],
	'a bad verdict leads the miss list, with its repeat noted');
my ($failed_item) = grep { ($_->{'question'} // '') =~ /send a message/ } @{ $misses->{'items'} };
ok($failed_item, 'the failed action is listed');
is_deeply($failed_item->{'kinds'}, ['outcome'], 'and is marked as an outcome miss');
is($failed_item->{'topic'}, 'mail', 'with its topic');
is($failed_item->{'error'}, "no such command 'message'",
	'and the named error the turn kept, so the cause needs no args');
is($misses->{'with_error'}, 1, 'one miss carries a recorded error');
is($report->{'quality'}{'errors'}{'turns'}, 1, 'one turn in the window recorded an error');
is($report->{'quality'}{'errors'}{'distinct'}, 1, 'with one distinct error');
is($report->{'quality'}{'errors'}{'top'}[0]{'n'}, 1, 'and the top list counts it');
is($report->{'quality'}{'errors'}{'top'}[0]{'error'}, "no such command 'message'",
	'the top list carries the error text');
is($misses->{'semantic_pressure'}{'sufficient'}, 0,
	'misses mean the lexical/fast path is not called sufficient');
like($misses->{'semantic_pressure'}{'text'}, qr/6 miss\(es\)/,
	'the pressure verdict names the number of misses');
like($misses->{'semantic_pressure'}{'text'}, qr/semantic retrieval/,
	'and suggests semantic retrieval');

# The human report names the recorded error twice: a count beside action_ok and
# the sentence on the miss line, so a reader does not have to dig into args.
my $report_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$report_text) or die "capture stdout: $!";
	guide_audit_print($report);
}
like($report_text, qr/turns with a recorded error: 1/,
	'the human report counts turns with an error');
like($report_text, qr/no such command 'message'/, 'and prints the error sentence');
like($report_text, qr/^    error: no such command 'message'$/m,
	'the miss list names the error under its question');
like($report_text, qr/^== RELATED AUDITS$/m,
	'the report ends with a related-audits section');
unlike($report_text, qr/^\s+perl scripts\/persona_audit\.pl/m,
	'the persona audit is a folded block, not a pointer');
unlike($report_text, qr/^\s+perl scripts\/guide_legacy_audit\.pl/m,
	'and the legacy audit is a folded block too');
like($report_text, qr/^\s+perl scripts\/guide_test\.pl --strict$/m,
	'and the verify-coverage audit');
like($report_text, qr/^\s+perl scripts\/data_plan_audit\.pl --days 7$/m,
	'and the data-plan audit with the same window');
like($report_text, qr/^\s+qa\/guide-replay\/bench\.pl --ledger$/m,
	'and the replay bench over the ledger');

# --------------------------------------------------------------- learned signal
is(scalar @{ $report->{'candidates'} }, 2, 'both rule candidates pass through');
is($report->{'candidates'}[0]{'rule'}, $candidates->[0]{'rule'},
	'the candidate rule is unchanged');
is($report->{'candidates'}[1]{'bad'}, 2, 'the bad candidate keeps its evidence');

# --------------------------------------------------------------- limits and excerpts
my $capped = guide_audit_report(\@rows, $now, days => 7, limit => 1);
is(scalar @{ $capped->{'asks'}{'topics'} }, 1, 'the limit caps the topic list');
is(scalar @{ $capped->{'asks'}{'repeats'} }, 1, 'the limit caps the repeat list');
is(scalar @{ $capped->{'misses'}{'items'} }, 1, 'the limit caps the miss list');

my $long_question = 'tell me about the very long thing ' . ('x' x 300);
my @long_rows = map {
	{ timestamp => $now - $_ * 1000, surface => 'ask', path => 'fast',
		question => $long_question }
} (1, 2);
my $long = guide_audit_report(\@long_rows, $now, days => 7);
cmp_ok(length($long->{'asks'}{'repeats'}[0]{'question'}), '<=', 123,
	'a repeated question is clipped to about 120 characters');
cmp_ok(length($long->{'misses'}{'items'}[0]{'question'}), '<=', 123,
	'a miss excerpt is clipped too');

my $empty = guide_audit_report([], $now, days => 7);
is($empty->{'total'}, 0, 'an empty window has no turns');
is($empty->{'speed'}{'count'}, 0, 'and no latency sample');
like($empty->{'misses'}{'semantic_pressure'}{'text'}, qr/not enough to judge/,
	'an empty window does not recommend semantic retrieval');

# --------------------------------------------------------------- verified outcomes
# The Guide now records outcome 'verified' when an app write read its state back
# and matched, and 'unverified' when the write ran but the read-back could not
# confirm it. Verified belongs in the histogram; unverified is inconclusive, so
# it is counted separately and never folded into the failed/undone miss count.
my @verified_rows = (
	{   # 1 - a write that read back and matched
		timestamp => $at->(1), surface => 'act', path => 'funnel',
		topic => 'music', question => 'start the jazz playlist',
		action => 'start', action_ok => '1', outcome => 'verified',
	},
	{   # 2 - a write that ran but could not be confirmed
		timestamp => $at->(2), surface => 'act', path => 'funnel',
		topic => 'music', question => 'stop the jazz playlist',
		action => 'stop', action_ok => '1', outcome => 'unverified',
	},
	{   # 3 - an unverified write the person also rated bad: a miss, and the
		#     read-back sentence rides beside the question
		timestamp => $at->(3), surface => 'act', path => 'model',
		topic => 'music', question => 'resume music', verdict => '0',
		action => 'app', action_ok => '1', outcome => 'unverified',
		verify_miss => 'the player did not resume',
	},
);
my $verified_report = guide_audit_report(\@verified_rows, $now, days => 7);
is($verified_report->{'quality'}{'outcome'}{'verified'}, 1,
	'a verified outcome is counted in the histogram');
is($verified_report->{'quality'}{'outcome'}{'unverified'}, 2,
	'an unverified outcome is counted in the histogram');
is($verified_report->{'misses'}{'outcome_bad'}, 0,
	'neither verified nor unverified is a failed/undone miss');
is($verified_report->{'misses'}{'unverified'}, 2,
	'unverified has its own count in the report');
is(scalar @{ $verified_report->{'misses'}{'items'} }, 1,
	'only the bad-verdict unverified turn is listed as a miss');
is($verified_report->{'misses'}{'items'}[0]{'verify_miss'}, 'the player did not resume',
	'the miss carries the read-back sentence');

my $verified_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$verified_text) or die "capture stdout: $!";
	guide_audit_print($verified_report);
}
like($verified_text, qr/outcome:.*verified 1.*unverified 2/,
	'the human outcome line prints verified and unverified');
like($verified_text, qr/outcome unverified \(inconclusive\): 2/,
	'the human report labels unverified on its own line');
like($verified_text, qr/^    read-back: the player did not resume$/m,
	'and names the state the read-back missed on under its question');

# --------------------------------------------------------------- completion block
my $completion_fixture = {
	ok => 1, days => 7, since => $now - 7 * 86400 * 1000, device => '',
	total => 8, runs => 4,
	findings => [
		{ conversation => 'c1', question => 'turn it up', started_at => $at->(1),
		  actions => [], flags => ['cap', 'no_terminal'], terminal => undef },
	],
	summary => {
		cap => 1, repeat_failed => 0, retry_after_success => 0, claimed_unverified => 0,
		staged_loop => 0, no_terminal => 1, waived_but_staged => 0,
		pronoun_failed => 0, recall_failed => 0,
	},
};
my $with_completion = guide_audit_report(\@rows, $now,
	days => 7, limit => 10, completion => $completion_fixture);
my $completion_json = decode_json(encode_json($with_completion));
ok(!exists $report->{'completion'}, 'a report with no completion supplied omits the key');
is($completion_json->{'completion'}{'ok'}, 1, 'an injected completion audit rides in JSON');
is($completion_json->{'completion'}{'summary'}{'cap'}, 1, 'with its nine-flag summary');
is($completion_json->{'completion'}{'summary'}{'no_terminal'}, 1, 'and each count');
is(scalar @{ $completion_json->{'completion'}{'findings'} || [] }, 1, 'and its findings');
my $completion_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$completion_text) or die "capture stdout: $!";
	guide_audit_print($with_completion);
}
like($completion_text, qr/^== COMPLETION$/m, 'the human report has a completion block');
like($completion_text,
	qr/^findings: 1 \(cap 1, repeat_failed 0, retry_after_success 0, claimed_unverified 0, staged_loop 0, no_terminal 1, waived_but_staged 0, pronoun_failed 0, recall_failed 0\)$/m,
	'printing all nine summary counts and the finding count');
like($completion_text, qr/^  \[cap,no_terminal\] turn it up - terminal: none$/m,
	'and the finding with its flags and terminal answer');
my $unavailable = guide_audit_report(\@rows, $now, days => 7,
	completion => { ok => 0, error => 'the completion audit could not start' });
my $unavailable_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$unavailable_text) or die "capture stdout: $!";
	guide_audit_print($unavailable);
}
like($unavailable_text,
	qr/^completion audit unavailable: the completion audit could not start$/m,
	'an unavailable completion audit prints its reason');

# --------------------------------------------------------------- persona and legacy blocks
my $persona_fixture = {
	ok => 1, days => 7, turns => 4, rated => 3, liked => 2, rate => 67, handoffs => 1,
	persona => { name => 'Jawn', active_version => 3 },
	surfaces => [
		{ surface => 'guide', turns => 3, landed => 2, rated => 3, liked => 2, rate => 67 },
		{ surface => 'voice', turns => 1, landed => 1, rated => 0, liked => 0, rate => 0 },
		{ surface => 'peer', turns => 1, landed => 0, rated => 0, liked => 0, rate => 0 },
	],
	drift => [ { surface => 'voice', rated => 4, rate => 25 } ],
	neediness => {
		hits => 2,
		by_phrase => { 'i missed you' => 1, "please don't go" => 1 },
		turns => [ { surface => 'voice', at => $at->(1), phrases => [ 'i missed you' ] } ],
	},
};
my $legacy_fixture = {
	ok => 1, device => 'computer',
	retired => [ qw(say find app) ],
	map => { say => 'answer', find => 'search', app => 'act' },
	counts => { say => 3, find => 0, app => 2 },
	total => 5,
};
my $with_blocks = guide_audit_report(\@rows, $now,
	days => 7, limit => 10, persona => $persona_fixture, legacy => $legacy_fixture);
my $blocks_json = decode_json(encode_json($with_blocks));
ok(!exists $report->{'persona'}, 'a report with no persona supplied omits the key');
ok(!exists $report->{'legacy'}, 'a report with no legacy supplied omits the key');
is($blocks_json->{'persona'}{'ok'}, 1, 'an injected persona audit rides in JSON');
is($blocks_json->{'persona'}{'rate'}, 67, 'with its rate');
is($blocks_json->{'persona'}{'persona'}{'active_version'}, 3, 'active version');
is($blocks_json->{'persona'}{'neediness'}{'hits'}, 2, 'neediness count');
is($blocks_json->{'persona'}{'drift'}[0]{'surface'}, 'voice', 'and drift block');
is($blocks_json->{'legacy'}{'ok'}, 1, 'an injected legacy audit rides in JSON');
is($blocks_json->{'legacy'}{'total'}, 5, 'with its total counted');
is($blocks_json->{'legacy'}{'counts'}{'say'}, 3, 'and its non-zero count');
my $blocks_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$blocks_text) or die "capture stdout: $!";
	guide_audit_print($with_blocks);
}
like($blocks_text, qr/^== PERSONA$/m, 'the human report has a persona block');
like($blocks_text,
	qr/^turns: 4\s+rated: 3\s+liked: 2\s+rate: 67%\s+handoffs: 1$/m,
	'printing turns, rated, liked, rate and handoffs');
like($blocks_text, qr/^persona: Jawn\s+active v3$/m, 'the persona name and active version');
like($blocks_text, qr/^surface guide: turns 3, landed 2, rated 3, liked 2, 67%$/m,
	'and a surface line');
unlike($blocks_text, qr/^surface peer:/m, 'with the surface list kept compact to two lines');
like($blocks_text, qr/^drift: voice 25% of 4 rated$/m, 'the drift line');
like($blocks_text,
	qr/^neediness: 2 turn\(s\) carry a dependency phrase \(i missed you x1, please don't go x1\)$/m,
	'and the neediness hits with each phrase counted');
like($blocks_text, qr/^== LEGACY$/m, 'the human report has a legacy block');
like($blocks_text, qr/^retired verbs: 3\s+total counted: 5$/m,
	'printing the retired verb count and total counted');
like($blocks_text, qr/^  say -> answer: 3$/m, 'and each non-zero verb with its count');
like($blocks_text, qr/^  app -> act: 2$/m, 'including the second non-zero verb');
unlike($blocks_text, qr/^  find/m, 'leaving a zero-count verb out');
my $zero_legacy = guide_audit_report(\@rows, $now, days => 7,
	legacy => { ok => 1, device => 'computer', retired => [ qw(say find) ],
		map => { say => 'answer', find => 'search' }, counts => {}, total => 0 });
my $zero_legacy_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$zero_legacy_text) or die "capture stdout: $!";
	guide_audit_print($zero_legacy);
}
like($zero_legacy_text, qr/^retired verbs: 2\s+total counted: 0$/m,
	'a zero total prints the counts');
like($zero_legacy_text, qr/^none counted$/m, 'and says none counted');
my $unavailable_blocks = guide_audit_report(\@rows, $now, days => 7,
	persona => { ok => 0, error => 'the persona audit could not start' },
	legacy => { ok => 0, error => 'the legacy audit returned invalid JSON' });
my $unavailable_blocks_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$unavailable_blocks_text) or die "capture stdout: $!";
	guide_audit_print($unavailable_blocks);
}
like($unavailable_blocks_text,
	qr/^persona audit unavailable: the persona audit could not start$/m,
	'an unavailable persona audit prints its reason');
like($unavailable_blocks_text,
	qr/^legacy audit unavailable: the legacy audit returned invalid JSON$/m,
	'an unavailable legacy audit prints its reason');
unlike(encode_json($with_blocks), qr/SECRETANSWER/,
	'no answer text reaches the persona or legacy blocks');

# --------------------------------------------------------------- taxonomy and app cuts
my @tax_rows = (
	{ timestamp => $at->(1), surface => 'embedded', path => 'voice_brain', device => 'machine-a',
	  topic => 'music', question => 'turn up the volume', latency_ms => 50,
	  action => 'volume', action_app => 'music', action_ok => '1', outcome => 'asked' },
	{ timestamp => $at->(2), surface => 'ask', path => 'intent',
	  topic => 'music', question => 'play the album', latency_ms => 60,
	  action => 'app', action_app => 'music', action_ok => '0', outcome => 'failed',
	  verify_miss => 'the album did not start' },
	{ timestamp => $at->(3), surface => 'ask', path => 'draft',
	  topic => 'mail', question => 'draft a note', latency_ms => 70,
	  action => 'app', action_app => 'notes', action_ok => '1', outcome => 'handoff' },
	{ timestamp => $at->(4), surface => 'act', path => 'cache',
	  topic => 'music', question => 'play the album', latency_ms => 80,
	  action => 'app', action_app => 'music', action_ok => '0', outcome => 'discarded' },
	{ timestamp => $at->(5), surface => 'ask', path => 'data',
	  topic => 'weather', question => 'show the data', latency_ms => 90, outcome => ' ' },
	{ timestamp => $at->(6), surface => 'ask', path => 'feel',
	  topic => 'weather', question => 'how are you', latency_ms => 100, outcome => 'verified' },
);
my $tax = guide_audit_report(\@tax_rows, $now, days => 7, limit => 10);
foreach my $p ( qw(voice_brain intent draft cache data feel) ) {
	is($tax->{'volume'}{'paths'}{$p}, 1, "the $p path lands in its own key");
}
is($tax->{'volume'}{'paths'}{'other'}, 0, 'no new path collapses into other');
is($tax->{'volume'}{'surfaces'}{'embedded'}, 1, 'the embedded surface is counted');
is($tax->{'quality'}{'outcome'}{'asked'}, 1, 'the asked outcome is counted');
is($tax->{'quality'}{'outcome'}{'discarded'}, 1, 'the discarded outcome is counted');
is($tax->{'quality'}{'outcome'}{'handoff'}, 1, 'the handoff outcome is counted');
is($tax->{'quality'}{'outcome'}{'missing'}, 1, 'a blank outcome counts as missing');
is($tax->{'misses'}{'verify_miss'}, 1, 'a turn with a verify_miss sentence is counted');
my %apps = map { $_->{'app'} => $_ } @{ $tax->{'asks'}{'apps'} || [] };
is($apps{'music'}{'n'}, 3, 'the app breakdown counts action_app rows');
is($apps{'music'}{'failed'}, 2, 'and marks action_ok 0 or failed/undone as failed');
is($apps{'notes'}{'n'}, 1, 'a second app gets its own row');
is($apps{'notes'}{'failed'}, 0, 'with its own failure count');
is($tax->{'memory'}{'choice_rescue'}{'total'}, 0, 'choice rescue total starts at 0, not null');
is($tax->{'memory'}{'choice_rescue'}{'rate'}, 0, 'with a zero rate');
is($tax->{'speed'}{'by_path'}{'voice_brain'}{'avg'}, 50, 'a new path keeps its own speed average');
my $tax_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$tax_text) or die "capture stdout: $!";
	guide_audit_print($tax);
}
like($tax_text, qr/^paths:\s+voice_brain 1, intent 1, draft 1, cache 1, data 1, feel 1$/m,
	'the paths line prints the new path names');
like($tax_text, qr/^surfaces: ask 4, act 1, embedded 1$/m,
	'and the embedded surface');
like($tax_text, qr/^outcome: verified 1, failed 1, asked 1, discarded 1, handoff 1, missing 1$/m,
	'the outcome line prints the new states and missing');
like($tax_text, qr/^verify_miss: 1 turn\(s\)$/m, 'the verify_miss count prints when > 0');
like($tax_text, qr/^apps: music 3 \(2 failed\), notes 1 \(0 failed\)$/m,
	'the asks block prints the per-app line');
like($tax_text, qr/^choice rescue: 0 turn\(s\), 0% \(none\)$/m,
	'the choice-rescue line prints 0% without a division warning');

# --------------------------------------------------------------- the cache text
my $cache_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$cache_text) or die "capture stdout: $!";
	guide_audit_print($report);
}
like($cache_text, qr/guide answer cache: 2 hit\(s\) of 4 turn\(s\) that checked it \(50%\)/,
	'the Guide line counts the hits of the turns that checked the cache');
like($cache_text, qr/by machine: machine-a 1\/1 \(100%\), machine-b 1\/3 \(33%\)/,
	'and is cut by machine when more than one has checked the cache');
like($cache_text, qr/pen answer cache:\s+7 hit\(s\) of 10 solo turn\(s\) \(70%\)/,
	'the Pen line carries its own counter and rate');

# The print names a placed device by its machine label and leaves an unknown
# one raw, with the local device still leading.
my $label_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$label_text) or die "capture stdout: $!";
	guide_audit_print($labelled);
}
like($label_text, qr/by machine: Phone \(mobile\) 1\/3 \(33%\), machine-a 1\/1 \(100%\)/,
	'the human line prints the machine label and the raw device side by side');

# One device's share is already the Guide's line, so the cut is omitted; a
# device with no lookups never earns a row of its own.
my $single_text = '';
{
	my $single = guide_audit_report(
		[ { timestamp => $at->(1), cache_hit => '1', device => 'machine-a' },
		  { timestamp => $at->(2), cache_hit => '0', device => 'machine-a' } ],
		$now, days => 7, limit => 10, local_device => 'machine-a');
	local *STDOUT;
	open(STDOUT, '>', \$single_text) or die "capture stdout: $!";
	guide_audit_print($single);
}
like($single_text, qr/guide answer cache: 1 hit\(s\) of 2 turn\(s\) that checked it \(50%\)/,
	'the single-device Guide line still prints');
unlike($single_text, qr/by machine: machine-a/,
	'but a single device gets no breakdown line');

# The Pen counter is per machine now: the local figures are the line, and the
# map beside them names each machine when more than one has counted.
my $per_device = guide_audit_report(\@rows, $now,
	days => 7, limit => 10,
	pen_answer_cache => {
		hits => 4, misses => 1, known => 5, rate => 80,
		device => 'machine-a',
		devices => {
			'machine-a' => { hits => 4, misses => 1, updated => 1_900_000_000_100 },
			'machine-b' => { hits => 2, misses => 2, updated => 1_900_000_000_200 },
		},
	});
my $pd = $per_device->{'pen_answer_cache'};
is($pd->{'device'}, 'machine-a', 'the report names the machine whose figures it shows');
is(scalar @{ $pd->{'devices'} || [] }, 2, 'and carries one block per machine');
is($pd->{'devices'}[0]{'device'}, 'machine-a', 'sorted, the local machine first');
is($pd->{'devices'}[1]{'known'}, 4, 'a peer\'s known count is its own hits plus misses');
is($pd->{'devices'}[1]{'rate'}, 50, 'with its own rate');

my $device_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$device_text) or die "capture stdout: $!";
	guide_audit_print($per_device);
}
like($device_text, qr/pen answer cache:\s+4 hit\(s\) of 5 solo turn\(s\) \(80%\) on machine-a/,
	'the print names the local machine');
like($device_text, qr/by machine: machine-a 4\/5 \(80%\), machine-b 2\/4 \(50%\)/,
	'and lists each machine when more than one has counted');

# A voice turn that checked the cache is in the same known denominator as the
# screen's turns: the fixture's voice row carries an explicit zero.
my $voice_report = guide_audit_report(
	[ { timestamp => $at->(1), surface => 'voice', path => 'model', question => 'what is the weather', cache_hit => '0' },
	  { timestamp => $at->(2), surface => 'voice', path => 'model', question => 'what is the weather', cache_hit => '1' } ],
	$now, days => 7, limit => 10);
is($voice_report->{'volume'}{'cache_hit'}{'known'}, 2,
	'a voice miss and a voice hit both count in the denominator');
is($voice_report->{'volume'}{'cache_hit'}{'hits'}, 1, 'and the hit is the one hit');

# --------------------------------------------------------------- --db throwaway store
SKIP: {
	eval { require DBI; require DBD::SQLite; 1 }
		or skip 'DBI/DBD::SQLite is not installed', 14;
	my $dir = tempdir('guide-audit-db-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $db_path = "$dir/guide.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do(q{
		create table guide_turn (
			uuid text, timestamp text, conversation text, question text, answer text,
			action text, action_args text, action_ok text, action_app text,
			outcome text, path text, device text, verify_miss text
		)
	});
	$dbh->do(q{
		create table settings (
			setting text, value text, timestamp text, id integer primary key autoincrement,
			app text, server_time text, device text
		)
	});
	my $now_ms = int(time() * 1000);
	my @columns = qw(timestamp conversation question action action_args action_ok action_app outcome path);
	my $insert = sub {
		my (%row) = @_;
		$dbh->do('insert into guide_turn (' . join(',', @columns) . ') values ('
			. join(',', ('?') x @columns) . ')', undef, @row{@columns});
	};
	$insert->(timestamp => $now_ms - 2000, conversation => 'c1', question => 'turn it up',
		action => 'volume', action_args => '{}', action_ok => '0', action_app => 'music',
		outcome => 'failed', path => 'model');
	$insert->(timestamp => $now_ms - 1000, conversation => 'c1', question => 'turn it up',
		action => 'volume', action_args => '{}', action_ok => '0', action_app => 'music',
		outcome => 'failed', path => 'model');
	$dbh->disconnect;

	my $out = '';
	open(my $fh, '-|', $^X, "$root/scripts/guide_audit.pl", '--json', '--days', '1', '--db', $db_path)
		or die "cannot run guide_audit.pl: $!";
	{
		local $/;
		$out = <$fh> || '';
	}
	close $fh;
	my $code = $? >> 8;
	is($code, 0, 'guide_audit.pl --db exits 0 against a throwaway store');
	my $decoded = eval { decode_json($out) };
	ok(ref $decoded eq 'HASH', 'the CLI prints one JSON object') or BAIL_OUT($out);
	is($decoded->{'database'}, $db_path, 'and names the throwaway database it read');
	is($decoded->{'completion'}{'ok'}, 1, 'carrying the sibling completion audit');
	is($decoded->{'completion'}{'summary'}{'no_terminal'}, 1, 'with its summary folded in');
	is($decoded->{'completion'}{'summary'}{'pronoun_failed'}, 1, 'including the pronoun flag');
	is($decoded->{'persona'}{'ok'}, 1, 'carrying the sibling persona audit');
	is($decoded->{'persona'}{'turns'}, 2, 'reading the same throwaway turn ledger');
	is($decoded->{'persona'}{'persona'}{'name'}, 'Jawn', 'and keeping the default persona when the table is absent');
	is($decoded->{'legacy'}{'ok'}, 1, 'carrying the sibling legacy audit');
	is($decoded->{'legacy'}{'total'}, 0, 'reading the same throwaway counter');
	ok(scalar @{ $decoded->{'legacy'}{'retired'} || [] } > 0, 'with its retired verb list');
	my $app_entry = ($decoded->{'asks'}{'apps'} || [])->[0] || {};
	is($app_entry->{'app'}, 'music', 'the app breakdown sees action_app');
	is($app_entry->{'n'}, 2, 'and counts the two actions');
}

# --------------------------------------------------------------- JSON shape
my $json = encode_json($report);
my $decoded = decode_json($json);
is(ref $decoded, 'HASH', '--json prints one object');
is($decoded->{'database'}, '/tmp/jawnos.db', 'the database path is in the object');
is(ref $decoded->{'volume'}{'paths'}, 'HASH', 'volume carries the paths hash');
is(ref $decoded->{'speed'}, 'HASH', 'speed is a block');
is(ref $decoded->{'quality'}{'outcome'}, 'HASH', 'quality carries the outcome counts');
is(ref $decoded->{'asks'}{'repeats'}, 'ARRAY', 'asks carries the repeat list');
is(ref $decoded->{'misses'}{'semantic_pressure'}, 'HASH', 'misses carries the pressure verdict');
is(ref $decoded->{'candidates'}, 'ARRAY', 'the learned signal passes through JSON');
is($decoded->{'speed'}{'p95'}, 700, 'the percentiles survive the JSON round trip');
is($decoded->{'volume'}{'cache_hit'}{'rate'}, 50, 'the cache rate survives the JSON round trip');
is(ref $decoded->{'volume'}{'cache_hit'}{'by_device'}, 'ARRAY',
	'the Guide\'s per-device cut survives the JSON round trip');
is($decoded->{'volume'}{'cache_hit'}{'by_device'}[1]{'device'}, 'machine-b',
	'with each device named');
my $labelled_json = decode_json(encode_json($labelled));
is($labelled_json->{'volume'}{'cache_hit'}{'by_device'}[0]{'device'}, 'machine-b',
	'the raw device survives the JSON round trip beside the label');
is($labelled_json->{'volume'}{'cache_hit'}{'by_device'}[0]{'label'}, 'Phone (mobile)',
	'and the machine label survives it too');
is($decoded->{'pen_answer_cache'}{'rate'}, 70, 'the Pen answer-cache rate survives too');
unlike($json, qr/SECRETANSWER/, 'an answer never reaches the report');
unlike($json, qr/SECRETARGS/, 'action_args never reach the report');

# --------------------------------------------------------------- --help
my $help = '';
{
	open(my $fh, '-|', $^X, "$root/scripts/guide_audit.pl", '--help')
		or die "cannot run --help: $!";
	local $/;
	$help = <$fh> || '';
	close $fh;
}
is($?, 0, '--help exits 0');
like($help, qr/guide_audit\.pl/, 'the help names the script');
like($help, qr/--days N/, 'the help lists the window option');
like($help, qr/--db PATH/, 'the help lists the database option');
like($help, qr/--json/, 'the help lists the JSON option');
like($help, qr/Pen/, 'the help names the Pen answer cache it also reads');
like($help, qr/COMPLETION/, 'the help names the completion block');
like($help, qr/PERSONA/, 'the help names the persona block');
like($help, qr/LEGACY/, 'and the legacy block');
like($help, qr/GUIDE TIMING/, 'and the guide-timing block');
like($help, qr/MEMORY \/ RECALL/, 'and the memory/recall block');
like($help, qr/RELATED AUDITS/, 'and the related-audits section');
like($help, qr/guide_test\.pl --strict/, 'the verify-coverage audit');
like($help, qr/data_plan_audit\.pl/, 'the data-plan audit');
like($help, qr/qa\/guide-replay\/bench\.pl --ledger/, 'and the replay bench');

done_testing();

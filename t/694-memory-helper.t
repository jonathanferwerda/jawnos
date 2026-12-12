# tests-for: lib/JawnOS/Domain/Memory.pm
# covers:    The shared memory model behind the Guide and Pen: the per-conversation
#           JSON shape, focus replacement and the capped referent stack, topic
#           switch detection (an ellipsis stays put, a new subject moves), the
#           recent window over messages and turn rows, recall query extraction,
#           lexical ranking with recency, the summary trigger, and the bounded
#           prompt block. A long conversation sends a short view, and a turn-5
#           fact is still reachable through RECALLED. A data turn keeps a bounded
#           copy of its plan beside the turn before it, so a bare period follow-up
#           can refine the adjacent plan; the list is capped and a say turn adds
#           none.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;
subs::preload($_) for qw(
	memory_new memory_recall_query memory_recall_period memory_recall_bounds
	memory_rank period_bounds clock_zone_house
);

my $NOW = 1_766_000_000_000;

sub tms { my ($n) = @_; return $NOW + $n * 60_000 }

# ---------------------------------------------------------------- shape
{
	my $m = subs::memory_new('guide', 'conv-1', $NOW);
	is($m->{'kind'}, 'guide', 'a guide memory names its kind');
	is($m->{'conversation'}, 'conv-1', 'and its conversation');
	is_deeply($m->{'referents'}, [], 'it starts with no referents');
	is_deeply($m->{'segments'}, [], 'and no segments');
	is($m->{'archive'}{'last_turn'}, 0, 'the archive starts empty');
	is($m->{'archive'}{'source'}, 'guide_turn', 'the guide archive is guide_turn');
	is(subs::memory_new('pen', 'p', $NOW)->{'archive'}{'source'}, 'mailbox', 'the pen archive is mailbox');
}

# ---------------------------------------------------------------- focus + referents
{
	my $m = subs::memory_new('guide', 'c', $NOW);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => tms(1), question => 'play voyager', app => 'music',
		action => 'play_music', action_app => 'music', action_ok => 1,
		action_result_uuid => 'ep-1',
	});
	is($m->{'focus'}{'id'}, 'music', 'the first turn sets the focus app');
	is($m->{'focus'}{'last_action'}{'action'}, 'play_music', 'the action rides on the focus');
	is($m->{'focus'}{'last_action'}{'ok'}, 1, 'with its success');
	is($m->{'_switch'}, 0, 'the first subject is not a switch');
	is(scalar @{ $m->{'segments'} }, 1, 'it opens the first segment');

	# the same subject refreshes
	$m = subs::memory_focus_update($m, {
		turn => 2, timestamp => tms(2), question => 'pause it', app => 'music',
		action => 'transport', action_app => 'music', action_ok => 1,
	});
	is($m->{'focus'}{'id'}, 'music', 'the same app stays the focus');
	is($m->{'focus'}{'turn'}, 2, 'its turn is refreshed');
	is($m->{'focus'}{'last_action'}{'action'}, 'transport', 'the newest action replaces the older one');
	is(scalar @{ $m->{'referents'} }, 0, 'refreshing does not push a referent');
	is($m->{'_switch'}, 0, 'and is not a switch');
	is(scalar @{ $m->{'segments'} }, 1, 'it extends the open segment');
	is($m->{'segments'}[0]{'end_turn'}, 2, 'the segment now ends at turn 2');

	# a new subject moves the old focus onto the stack
	$m = subs::memory_focus_update($m, {
		turn => 3, timestamp => tms(3), question => 'check my balance', app => 'money',
		action => 'money', action_app => 'money', action_ok => 1,
	});
	is($m->{'focus'}{'id'}, 'money', 'the new app is the focus');
	is($m->{'referents'}[0]{'id'}, 'music', 'the old focus is the newest referent');
	is($m->{'_switch'}, 1, 'and the turn is marked a switch');
	is($m->{'_switch_prev'}, 'music', 'the switch names the subject it left');
	is(scalar @{ $m->{'segments'} }, 2, 'a new segment opens');
	ok($m->{'segments'}[0]{'closed'}, 'the old segment is closed');
	like($m->{'segments'}[0]{'summary'}, qr/music|play|pause/i, 'and carries a cheap summary');

	# cap and dedupe the referent stack at three, newest first
	$m = subs::memory_focus_update($m, { turn => 4, timestamp => tms(4), app => 'weather', action_app => 'weather' });
	$m = subs::memory_focus_update($m, { turn => 5, timestamp => tms(5), app => 'calendar', action_app => 'calendar' });
	$m = subs::memory_focus_update($m, { turn => 6, timestamp => tms(6), app => 'music', action_app => 'music' });
	is(scalar @{ $m->{'referents'} }, 3, 'the referent stack is capped at three');
	is($m->{'referents'}[0]{'id'}, 'calendar', 'the newest referent is first');
	my %ids = map { $_->{'id'} => 1 } @{ $m->{'referents'} };
	ok(!$ids{'music'}, 'the old music subject was evicted rather than duplicated');
	ok(length(subs::memory_summary_text($m)), 'a summary is derived from the segment list');
	my $roll = subs::memory_new('guide', 'roll', $NOW);
	for my $n (1 .. 16) {
		$roll = subs::memory_focus_update($roll, { turn => $n, timestamp => tms($n), app => 'app' . $n, action_app => 'app' . $n });
	}
	like($roll->{'summary'}, qr/app1/, 'a segment that rolls off the list stays in the stored summary');
}

# ---------------------------------------------------------------- switches
{
	my $m = subs::memory_new('guide', 'c', $NOW);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => tms(1), question => 'pause it', app => 'music', action_app => 'music',
	});
	$m = subs::memory_focus_update($m, {
		turn => 2, timestamp => tms(2), question => 'pause the volume', app => 'music', action_app => 'music',
	});
	is(subs::memory_switch_detected($m, 'turn it up', { now => tms(3) }), 0, 'an ellipsis stays with a fresh focus');
	is(subs::memory_switch_detected($m, 'what about that', { now => tms(3) }), 0, 'so does "that"');
	is(subs::memory_switch_detected($m, "what's the weather tomorrow", { now => tms(3) }), 1, 'a named new subject is a switch');
	is(subs::memory_switch_detected($m, 'pause the volume', { now => tms(3) }), 0, 'words that share the recent line are not a switch');

	my $stale = { %$m, archive => { %{ $m->{'archive'} }, last_turn => 9 } };
	$stale->{'focus'} = { %{ $m->{'focus'} }, turn => 5 };
	is(subs::memory_switch_detected($stale, 'pause the volume', { now => tms(10) }), 1, 'a stale focus is a switch');
	ok(!subs::memory_focus_fresh($stale, { now => tms(10) }), 'and reads as stale');
	ok(subs::memory_focus_fresh($m, { now => tms(3) }), 'the same focus at once is fresh');
}

# ---------------------------------------------------------------- windows
{
	my @msgs = map { { role => ($_ % 2 ? 'user' : 'assistant'), content => "m$_" } } 1 .. 30;
	my $w = subs::memory_window(\@msgs, 3);
	ok(@$w >= 3, 'a message window keeps at least the requested exchanges');
	is($w->[-1]{'content'}, 'm30', 'and ends on the newest message');
	my @user = grep { ($_->{'role'} || '') eq 'user' } @$w;
	cmp_ok(scalar @user, '<=', 3, 'no more than the requested number of USER lines');

	my @rows = map { { question => "q$_", answer => "a$_", action => 'say' } } 1 .. 20;
	my $rw = subs::memory_window(\@rows, 5);
	is(scalar @$rw, 5, 'a turn-row window keeps the last five turns');
	is($rw->[0]{'question'}, 'q16', 'starting at the right turn');
	is($rw->[-1]{'question'}, 'q20', 'and ending at the newest');
	is_deeply(subs::memory_window([], 5), [], 'an empty list is an empty window');
}

# ---------------------------------------------------------------- recall query + rank
{
	my $q = subs::memory_recall_query('what did I say about Cigarettes earlier?');
	is($q->{'explicit'}, 1, 'an explicit recall phrase is recognised');
	ok(grep({ $_ eq 'cigarettes' } @{ $q->{'terms'} }), 'the content word is a term');
	ok(grep({ $_ eq 'Cigarettes' } @{ $q->{'entities'} }), 'the named entity is kept');
	is($q->{'explicit'}, 1, 'the explicit flag survives');

	my $when = subs::memory_recall_query('what did I say yesterday');
	ok(grep({ $_ eq 'yesterday' } @{ $when->{'dates'} }), 'a date word is extracted');

	my @rows;
	push @rows, { uuid => 'u5', timestamp => $NOW - 10 * 86_400_000,
		question => 'how much did I spend on cigarettes', answer => '$285.73 in 2026', topic => 'money' };
	for my $i (6 .. 120) {
		push @rows, { uuid => "u$i", timestamp => $NOW - (120 - $i) * 60_000,
			question => "weather forecast number $i", answer => 'Cold and clear.', topic => 'weather' };
	}
	my $ranked = subs::memory_rank(\@rows, 'what did I say about cigarettes earlier', { now => $NOW, limit => 5 });
	ok(@$ranked >= 1, 'the archive ranks at least one turn');
	is($ranked->[0]{'uuid'}, 'u5', 'the turn-5 cigarette fact ranks first');
	cmp_ok(scalar @$ranked, '<=', 5, 'the top-k is bounded');

	my $thin = subs::memory_rank(\@rows, 'completely unrelated xylophone', { now => $NOW });
	is(scalar @$thin, 0, 'a query with no overlap recalls nothing');

	my $excluded = subs::memory_rank(\@rows, 'cigarettes', { now => $NOW, exclude_uuid => 'u5' });
	ok(!grep({ $_->{'uuid'} eq 'u5' } @$excluded), 'an excluded turn is not recalled');
}

# ---------------------------------------------------------------- recall periods
# A named period is an explicit recall, and its bounds come off the house calendar
# (period_bounds), so "yesterday" is a day and "last week" is the week before.
{
	local *subs::clock_zone_house = sub { 'UTC' };
	my $one = subs::memory_recall_query('the one from yesterday');
	is($one->{'explicit'}, 1, '"the one from yesterday" is an explicit recall');
	is($one->{'period'}, 'yesterday', 'and names yesterday');
	my $mentioned = subs::memory_recall_query('I mentioned last week');
	is($mentioned->{'explicit'}, 1, '"I mentioned last week" is an explicit recall');
	is($mentioned->{'period'}, 'last week', 'and names last week');

	my $yesterday = $NOW - 86_400_000;
	my ($yf, $yt) = subs::memory_recall_bounds($one, $NOW);
	my ($day_from, $day_to) = subs::period_bounds('day', $yesterday);
	is($yf, $day_from, 'yesterday bounds open at the house day start');
	is($yt, $day_to, 'and close at the next day start');
	ok($yesterday >= $yf && $yesterday < $yt, 'yesterday lies inside its bounds');
	ok(!($NOW >= $yf && $NOW < $yt), 'today is outside the yesterday bounds');

	my ($wf, $wt) = subs::memory_recall_bounds($mentioned, $NOW);
	my ($week_from, $week_to) = subs::period_bounds('week', $NOW - 7 * 86_400_000);
	is($wf, $week_from, 'last week bounds open at the previous week start');
	is($wt, $week_to, 'and close at this week start');
	ok($NOW - 7 * 86_400_000 >= $wf && $NOW - 7 * 86_400_000 < $wt,
		'a turn from last week lies inside the last week bounds');
	ok(!($yesterday >= $wf && $yesterday < $wt), 'yesterday is not in last week on a mid-week day');

	my @period_rows = (
		{ uuid => 'p1', timestamp => $yesterday, question => 'something else entirely', answer => '' },
	);
	my $default = subs::memory_rank(\@period_rows, $one, { now => $NOW });
	is(scalar @{$default}, 0, 'a period row with no term match is dropped by default');
	my $kept = subs::memory_rank(\@period_rows, $one, { now => $NOW, include_unscored => 1 });
	is(scalar @{$kept}, 1, 'include_unscored keeps the period row');
	is($kept->[0]{'uuid'}, 'p1', 'the kept row is the period row');
}

# ---------------------------------------------------------------- summary + storage
{
	my $seg = { start_turn => 1, end_turn => 2, summary => '', lines => [ 'play voyager', 'pause it' ], subject => 'Music' };
	ok(subs::memory_summary_should_refresh($seg), 'a segment with no summary refreshes');
	$seg->{'summary'} = 'played and paused';
	ok(!subs::memory_summary_should_refresh($seg), 'a fresh short segment does not');
	$seg->{'end_turn'} = 12;
	ok(subs::memory_summary_should_refresh($seg), 'a segment of ten turns refreshes');
	ok(subs::memory_summary_should_refresh($seg, { closed => 1 }), 'a closed segment refreshes regardless');

	my $m = subs::memory_new('guide', 'c', $NOW);
	$m->{'_switch'} = 1;
	$m->{'_switch_prev'} = 'music';
	my $stored = subs::memory_storage_form($m);
	ok(!exists $stored->{'_switch'}, 'the stored form drops the transient switch flag');
	ok(!exists $stored->{'_switch_prev'}, 'and its previous subject');
}

# ---------------------------------------------------------------- the prompt block
{
	my $m = subs::memory_new('guide', 'long', $NOW);
	for my $n (1 .. 120) {
		my $app = $n == 5 ? 'money' : ($n % 3 == 0 ? 'weather' : 'music');
		my $q = $n == 5 ? 'how much did I spend on cigarettes' : "turn $n about $app";
		my $a = $n == 5 ? '$285.73 in 2026' : "answer $n";
		$m = subs::memory_focus_update($m, {
			turn => $n, timestamp => $NOW + $n * 60_000, question => $q,
			app => $app, action_app => $app, action => 'say', answer => $a,
		});
	}
	my @msgs = map { { role => ($_ % 2 ? 'user' : 'assistant'), content => "recent line $_" } } 1 .. 20;
	my $recalled = [ { turn => 5, timestamp => $NOW + 5 * 60_000,
		question => 'how much did I spend on cigarettes', answer => '$285.73 in 2026' } ];
	my $block = subs::memory_prompt_block($m, subs::memory_window(\@msgs, 10), $recalled, { now => $NOW + 120 * 60_000 });
	like($block, qr/^CURRENT FOCUS:/m, 'the block opens with the current focus');
	like($block, qr/^REFERENTS \(newest first\):/m, 'it carries the referent stack');
	like($block, qr/^LAST ACTION:/m, 'and the last action');
	like($block, qr/^RECENT \(verbatim, oldest to newest\):/m, 'and the recent window');
	like($block, qr/^EARLIER \(summary\):/m, 'and the rolling summary');
	like($block, qr/^RECALLED \(from earlier in this conversation\):/m, 'and the recalled turns');
	like($block, qr/\Qhow much did I spend on cigarettes\E/, 'the turn-5 fact is in RECALLED');
	like($block, qr/Answer only the newest USER line/, 'the final guard remains');
	cmp_ok(length($block), '<', 8000, 'the block stays bounded across 120 turns');
	unlike($block, qr/\bturn 40 about weather\b/, 'old turns are not sent whole');

	my $empty = subs::memory_prompt_block(subs::memory_new('guide', 'e', $NOW), [], [], { now => $NOW });
	like($empty, qr/RULES:/, 'an empty memory still carries the rules');
	unlike($empty, qr/^CURRENT FOCUS:/m, 'and invents no focus');
	my $voice = subs::memory_prompt_block($m, [], [], { now => $NOW, omit_final_guard => 1 });
	like($voice, qr/Use CURRENT FOCUS/, 'a voice block keeps the focus rule');
	unlike($voice, qr/Answer only the newest USER line/,
		'but leaves the final guard to the voice user message');
}

# ---------------------------------------------------------------- subject position
{
	my $m = subs::memory_new('guide', 'pos-passing', $NOW);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => tms(1), question => 'I was watching Voyager and need money',
		window_app => 'video', app => 'video', action => 'say',
	});
	isnt($m->{'focus'}{'id'}, 'Voyager', 'a passing mention in an object position is not the focus');

	my $open = subs::memory_new('guide', 'pos-open', $NOW);
	$open = subs::memory_focus_update($open, {
		turn => 1, timestamp => tms(1), question => 'open Music', window_app => 'weather',
	});
	is($open->{'focus'}{'label'}, 'Music', '"open Music" is a subject position');

	my $in = subs::memory_new('guide', 'pos-in', $NOW);
	$in = subs::memory_focus_update($in, {
		turn => 1, timestamp => tms(1), question => "in Music, what's next", window_app => 'weather',
	});
	is($in->{'focus'}{'label'}, 'Music', '"in Music, ..." is a subject position');

	my $short = subs::memory_new('guide', 'pos-short', $NOW);
	$short = subs::memory_focus_update($short, {
		turn => 1, timestamp => tms(1), question => 'Music.', window_app => 'weather',
	});
	is($short->{'focus'}{'label'}, 'Music', 'a short "Music." is still the subject');

	my $sub = subs::memory_new('guide', 'pos-sub', $NOW);
	$sub = subs::memory_focus_update($sub, {
		turn => 1, timestamp => tms(1),
		question => 'check the weather while I open Voyager',
		window_app => 'weather', app => 'weather', action => 'say',
	});
	isnt($sub->{'focus'}{'id'}, 'Voyager', 'a subordinate-clause mention is not the focus');

	my $money = subs::memory_new('guide', 'pos-money', $NOW);
	$money = subs::memory_focus_update($money, {
		turn => 1, timestamp => tms(1), question => 'check my balance',
		window_app => 'music', app => 'music', action => 'app',
		action_args => { app => 'money', do => 'money' },
	});
	is($money->{'focus'}{'id'}, 'money', 'the resolved money action beats a Music window');
}

# ---------------------------------------------------------------- recall trigger
{
	is(subs::memory_recall_query('before')->{'explicit'}, 0,
		'a bare "before" is not a recall trigger');
	is(subs::memory_recall_query('what did I say about cigarettes before that')->{'explicit'}, 1,
		'"before that" is a temporal recall phrase');
	is(subs::memory_recall_query('the other day')->{'explicit'}, 1,
		'"the other day" triggers recall');
	is(subs::memory_recall_query('earlier today')->{'explicit'}, 1,
		'"earlier today" triggers recall');
}

# ---------------------------------------------------------------- the cap after RECENT
{
	my $m = subs::memory_new('guide', 'cap-hard', $NOW);
	$m->{'summary'} = 'S' x 1200;
	my @msgs = map { { role => 'user', content => ('R' x 400) . " $_" } } 1 .. 20;
	my @recalled;
	for my $i (1 .. 40) {
		push @recalled, {
			turn => $i, timestamp => $NOW - $i * 60_000,
			question => ('Q' x 240) . " $i", answer => ('A' x 320) . " $i",
		};
	}
	my $block = subs::memory_prompt_block($m, subs::memory_window(\@msgs, 10), \@recalled,
		{ now => $NOW });
	cmp_ok(length($block), '<=', 8000, 'the prompt block is hard-capped after RECENT is trimmed');
	like($block, qr/^RULES:/m, 'the rules survive the cap');
}

# ---------------------------------------------------------------- pending choice
# The shortlist a disambiguation question leaves behind: an optional hash that
# survives normalize and the storage form, caps its options at four, drops an
# empty option (and an empty list), and reaches the prompt only while it is
# fresh.
{
	my $m = subs::memory_new('guide', 'pending', $NOW);
	$m->{'archive'}{'last_uuid'} = 'turn-ask';
	$m->{'pending_choice'} = {
		question => 'Which one did you mean?',
		action => { action => 'open_app', app => 'music', model => 'drop', nested => { deep => 1 } },
		candidates => [
			{ kind => 'club', app => 'club_north', uuid => 'u-n', name => 'North Club', construct => 'club', label => 'North Club', score => 100, extra => 'drop' },
			{ kind => 'club', app => 'club_south', uuid => 'u-s', name => 'South Club', construct => 'club', label => 'South Club', score => 95 },
			{ kind => 'app', app => 'music', uuid => 'u-m', name => 'Music', construct => '', label => 'Music', score => 90 },
			{ kind => 'person', app => 'alex', uuid => 'u-a', name => 'Alex', construct => 'person', label => 'Alex', score => 85 },
			{ kind => 'app', app => 'fifth', uuid => 'u-5', name => 'Fifth', construct => '', label => 'Fifth', score => 80 },
			{ kind => 'app', app => 'sixth', uuid => 'u-6', name => 'Sixth', construct => '', label => 'Sixth', score => 75 },
			{},
			{ kind => 'app', app => '', uuid => '', name => '', construct => '', label => '', score => 0 },
		],
		single => 0,
		asked_at => $NOW,
		turn_uuid => 'turn-ask',
	};
	my $n = subs::memory_normalize($m);
	my $pc = $n->{'pending_choice'};
	ok(ref $pc eq 'HASH', 'a pending choice survives normalize');
	is($pc->{'question'}, 'Which one did you mean?', 'the question survives');
	is($pc->{'action'}{'action'}, 'open_app', 'the pending action keeps its scalars');
	is($pc->{'action'}{'app'}, 'music', 'including the app');
	ok(!exists $pc->{'action'}{'nested'}, 'a nested value is not stored');
	is(scalar @{ $pc->{'candidates'} }, 4, 'the candidate list is capped at four');
	is($pc->{'candidates'}[0]{'name'}, 'North Club', 'the first contender is kept');
	is($pc->{'candidates'}[0]{'construct'}, 'club', 'with its construct');
	ok(!exists $pc->{'candidates'}[0]{'extra'}, 'and only the known fields');
	is($pc->{'single'}, 0, 'a multi choice is not single');
	is($pc->{'asked_at'}, $NOW, 'asked_at is an integer');
	is($pc->{'turn_uuid'}, 'turn-ask', 'turn_uuid survives');

	my $stored = subs::memory_storage_form($m);
	is($stored->{'pending_choice'}{'question'}, 'Which one did you mean?',
		'the storage form keeps the pending choice');
	is(scalar @{ $stored->{'pending_choice'}{'candidates'} }, 4, 'with four candidates');
	my $again = subs::memory_normalize($stored);
	is_deeply($again->{'pending_choice'}, $stored->{'pending_choice'},
		'normalize(storage_form) round-trips the pending choice');

	# An empty option does not occupy one of the four slots.
	my $gap = subs::memory_new('guide', 'pending-gap', $NOW);
	$gap->{'pending_choice'} = {
		question => 'Which?',
		candidates => [
			{},
			{ kind => 'app', app => 'first', uuid => 'u-1', name => 'First', label => 'First', score => 100 },
			{ kind => 'app', app => '', uuid => '', name => '', label => '', score => 0 },
			{ kind => 'app', app => 'second', uuid => 'u-2', name => 'Second', label => 'Second', score => 90 },
		],
		single => 0, asked_at => $NOW,
	};
	my $gap_pc = subs::memory_normalize($gap)->{'pending_choice'};
	is(scalar @{ $gap_pc->{'candidates'} }, 2, 'empty options are dropped, not counted');
	is($gap_pc->{'candidates'}[0]{'app'}, 'first', 'the first real option is first');
	is($gap_pc->{'candidates'}[1]{'app'}, 'second', 'and the second real option follows');

	my $empty = subs::memory_new('guide', 'pending-empty', $NOW);
	$empty->{'pending_choice'} = {
		question => 'x', candidates => [ {}, { app => '' } ], single => 1, asked_at => $NOW,
	};
	ok(!exists subs::memory_normalize($empty)->{'pending_choice'},
		'a pending choice with no usable option is dropped');
}

# ---------------------------------------------------------------- the pending prompt
{
	my $m = subs::memory_new('guide', 'pending-prompt', $NOW);
	$m->{'archive'}{'last_uuid'} = 'turn-ask';
	$m->{'pending_choice'} = {
		question => 'Which one?',
		action => { action => 'open_app', app => 'club' },
		candidates => [
			{ kind => 'club', app => 'club_north', uuid => 'u-n', name => 'North Club', construct => 'club', label => 'North Club', score => 100 },
			{ kind => 'club', app => 'club_south', uuid => 'u-s', name => 'South Club', construct => 'club', label => 'South Club', score => 95 },
		],
		single => 0, asked_at => $NOW, turn_uuid => 'turn-ask',
	};
	my $block = subs::memory_prompt_block($m, [], [], { now => $NOW });
	like($block, qr/^PENDING CHOICE:/m, 'a fresh pending choice reaches the prompt');
	like($block, qr/^  1\. .*North Club/m, 'numbered option 1');
	like($block, qr/^  2\. .*South Club/m, 'numbered option 2');
	like($block, qr/app key: club_north/, 'with the app key the resolver needs');

	my $untied = { %$m, pending_choice => { %{ $m->{'pending_choice'} }, turn_uuid => '' } };
	like(subs::memory_prompt_block($untied, [], [], { now => $NOW }), qr/^PENDING CHOICE:/m,
		'a fresh pending choice with no turn_uuid is still shown');

	my $wrong = { %$m, pending_choice => { %{ $m->{'pending_choice'} }, turn_uuid => 'another-turn' } };
	unlike(subs::memory_prompt_block($wrong, [], [], { now => $NOW }), qr/^PENDING CHOICE:/m,
		'a pending choice tied to another turn is omitted');

	my $old = { %$m, pending_choice => { %{ $m->{'pending_choice'} }, asked_at => $NOW - 601_000 } };
	unlike(subs::memory_prompt_block($old, [], [], { now => $NOW }), qr/^PENDING CHOICE:/m,
		'a pending choice older than ten minutes is omitted');

	my $single = { %$m, pending_choice => { %{ $m->{'pending_choice'} }, single => 1 } };
	like(subs::memory_prompt_block($single, [], [], { now => $NOW }),
		qr/Did you mean North Club\?/, 'a single contender is a yes/no question in the prompt');
}

# ---------------------------------------------------------------- data plans
# The turn ledger redacts structured action args, so the memory keeps a bounded
# copy of each data turn's plan. A follow-up needs the plan the immediately
# previous turn ran, so every entry names the turn before it.
{
	my $m = subs::memory_new('guide', 'data-plans', $NOW);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => tms(1),
		question => 'how many appointments last month', app => 'calendar',
		action => 'data', action_ok => 1, uuid => 'turn-a',
		action_args => {
			table => 'appointments', metric => 'count',
			range => { column => 'timestamp', from => '2026-11-01', to => '2026-12-01' },
			filters => [ { column => 'app', op => '=', value => 'music' } ],
			group => ['app'], limit => 10,
			explain => 'not a plan key',
			password => 'not kept',
		},
	});
	is(scalar @{ $m->{'data_plans'} }, 1, 'a data turn keeps its plan');
	my $entry = $m->{'data_plans'}[0];
	is($entry->{'uuid'}, 'turn-a', 'the plan is keyed by its turn');
	is($entry->{'after'}, '', 'the first plan names no turn before it');
	is($entry->{'plan'}{'table'}, 'appointments', 'the table survives');
	is($entry->{'plan'}{'metric'}, 'count', 'and the metric');
	is($entry->{'plan'}{'range'}{'column'}, 'timestamp', 'and the range column');
	is_deeply($entry->{'plan'}{'filters'},
		[ { column => 'app', op => '=', value => 'music' } ], 'and its filters');
	is_deeply($entry->{'plan'}{'group'}, ['app'], 'and its grouping');
	is($entry->{'plan'}{'limit'}, 10, 'and its limit');
	ok(!exists $entry->{'plan'}{'explain'}, 'a key outside the plan is dropped');
	ok(!exists $entry->{'plan'}{'password'}, 'a payload outside the plan is not kept');

	$m = subs::memory_focus_update($m, {
		turn => 2, timestamp => tms(2), question => "just this week's",
		app => 'calendar', action => 'data', action_ok => 1, uuid => 'turn-b',
		action_args => { table => 'notes', metric => 'count' },
	});
	is(scalar @{ $m->{'data_plans'} }, 2, 'a second data turn adds its plan');
	is($m->{'data_plans'}[1]{'uuid'}, 'turn-b', 'newest last');
	is($m->{'data_plans'}[1]{'after'}, 'turn-a', 'and it names the turn before it');

	$m = subs::memory_focus_update($m, {
		turn => 3, timestamp => tms(3), question => 'thanks',
		app => 'calendar', action => 'say', uuid => 'turn-say',
	});
	is(scalar @{ $m->{'data_plans'} }, 2, 'a say turn adds no plan');

	my $stored = subs::memory_normalize($m);
	is_deeply($stored->{'data_plans'}, $m->{'data_plans'},
		'a stored memory keeps its bounded plans');

	for my $n (4 .. 8) {
		$m = subs::memory_focus_update($m, {
			turn => $n, timestamp => tms($n), question => "and the month $n",
			app => 'calendar', action => 'data', uuid => "turn-$n",
			action_args => { table => 'notes', metric => 'count' },
		});
	}
	is(scalar @{ $m->{'data_plans'} }, 4, 'the plan list is capped');
	is($m->{'data_plans'}[-1]{'uuid'}, 'turn-8', 'the newest plan is kept');
	isnt($m->{'data_plans'}[0]{'uuid'}, 'turn-a', 'and the oldest is dropped');
}

done_testing();

# tests-for: lib/JawnOS/Domain/Memory.pm
# covers:    The shared memory model behind the Guide and Pen: the per-conversation
#           JSON shape, focus replacement and the capped referent stack, topic
#           switch detection (an ellipsis stays put, a new subject moves), the
#           recent window over messages and turn rows, recall query extraction,
#           lexical ranking with recency, the summary trigger, and the bounded
#           prompt block. A long conversation sends a short view, and a turn-5
#           fact is still reachable through RECALLED.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;
subs::preload('memory_new');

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

done_testing();

# tests-for: lib/JawnOS/Domain/Memory.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Ai.pm
# covers:    The hardening pass on the conversation memory. The newest-line
#           parser accepts an app/entity mention only in a subject position, so
#           a passing mention in an object or subordinate clause is not the
#           focus, while "open Music", "in Music, ..." and a bare "Music." are.
#           A resolved action app beats a stale window. A bare "before" is not
#           a recall trigger; a temporal "before that" is. The prompt block is
#           hard-capped after RECENT and RECALLED are trimmed. The voice and
#           recent-window integrations live in t/695 and t/696.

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

# ---------------------------------------------------------------- the focus risk
{
	my $m = subs::memory_new('guide', 'hard-passing', $NOW);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => tms(1), question => 'I was watching Voyager and need money',
		window_app => 'video', app => 'video', action => 'say',
	});
	isnt($m->{'focus'}{'id'}, 'Voyager',
		'a passing mention in an object position is not the focus');

	my $open = subs::memory_new('guide', 'hard-open', $NOW);
	$open = subs::memory_focus_update($open, {
		turn => 1, timestamp => tms(1), question => 'open Music', window_app => 'weather',
	});
	is($open->{'focus'}{'label'}, 'Music', '"open Music" is a subject position');

	my $in = subs::memory_new('guide', 'hard-in', $NOW);
	$in = subs::memory_focus_update($in, {
		turn => 1, timestamp => tms(1), question => "in Music, what's next",
		window_app => 'weather',
	});
	is($in->{'focus'}{'label'}, 'Music', '"in Music, ..." is a subject position');

	my $short = subs::memory_new('guide', 'hard-short', $NOW);
	$short = subs::memory_focus_update($short, {
		turn => 1, timestamp => tms(1), question => 'Music.', window_app => 'weather',
	});
	is($short->{'focus'}{'label'}, 'Music', 'a short "Music." is still the subject');

	# A mention can look like a subject position (after "open") yet sit inside
	# a subordinate clause; it is a passing mention, not the focus.
	my $sub = subs::memory_new('guide', 'hard-sub', $NOW);
	$sub = subs::memory_focus_update($sub, {
		turn => 1, timestamp => tms(1),
		question => 'check the weather while I open Voyager',
		window_app => 'weather', app => 'weather', action => 'say',
	});
	isnt($sub->{'focus'}{'id'}, 'Voyager', 'a subordinate-clause mention is not the focus');

	my $money = subs::memory_new('guide', 'hard-money', $NOW);
	$money = subs::memory_focus_update($money, {
		turn => 1, timestamp => tms(1), question => 'check my balance',
		window_app => 'music', app => 'music', action => 'app',
		action_args => { app => 'money', do => 'money' },
	});
	is($money->{'focus'}{'id'}, 'money', 'the resolved money action beats a Music window');
}

# ---------------------------------------------------------------- the recall trigger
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

# ---------------------------------------------------------------- the prompt cap
{
	my $m = subs::memory_new('guide', 'hard-cap', $NOW);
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
	cmp_ok(length($block), '<=', 8000,
		'the prompt block is hard-capped after RECENT and RECALLED are trimmed');
	like($block, qr/^RULES:/m, 'the rules survive the cap');
}

done_testing();

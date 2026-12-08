package subs;

# Health initiative: the one unprompted line the Handbook's Today page carries
# when the Health derivation says rest is suggested for the day. It is a nudge
# toward logging how the person feels, not a read of the Health records: it
# writes nothing, adds no fact, and returns empty unless the caller's own door
# is open.
#
# The derivation itself lives in HealthLogic.pm. `$opts->{derived}` is the test
# seam: when it is a hash the hint is read from it and no database is touched.
use strict;
use warnings;

my $WINDOW_MS = 7 * 24 * 3600 * 1000;

# An unlocked Today render asks for the hint on every request, and the derivation
# reads the week's records each time. Remember its answer for the day for a
# minute: a nudge that lags a rest logged a moment ago is harmless, and a burst
# of renders no longer re-derives every one. A supplied `derived` bypasses it.
my %HINT_MEMO;
my $HINT_MEMO_MS = 60_000;

# The hint for one day, or {} when rest is not suggested or the door is shut.
# `allow` is the caller's privacy gate; `derived` is the already-computed
# health_logic_derive/1 result.
sub health_initiative_hint {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return {} unless $opts->{allow};

	my $now = defined $opts->{now} ? $opts->{now} : &subs::rightNow();
	my $day = defined $opts->{day} ? $opts->{day} : &subs::day_key($now);

	# Only the un-injected, allowed path memoizes: a supplied derivation is a
	# caller's own read and is answered as-is.
	my $memo = ref $opts->{derived} eq 'HASH' ? 0 : 1;
	if ($memo && $HINT_MEMO{$day} && $HINT_MEMO{$day}{at} > $now - $HINT_MEMO_MS) {
		return { %{ $HINT_MEMO{$day}{hint} } };
	}
	my $finish = sub {
		my ($hint) = @_;
		$HINT_MEMO{$day} = { at => $now, hint => $hint } if $memo;
		return $hint;
	};

	my $derived;
	if (ref $opts->{derived} eq 'HASH') {
		$derived = $opts->{derived};
	} else {
		eval { require JawnOS::Domain::HealthLogic; 1 }
			unless defined &subs::health_logic_derive;
		return $finish->({}) unless defined &subs::health_logic_derive;
		my $day_of = ref $opts->{day_of} eq 'CODE' ? $opts->{day_of} : \&subs::day_key;
		$derived = eval {
			&subs::health_logic_derive({
				since  => $now - $WINDOW_MS,
				now    => $now,
				day_of => $day_of,
			});
		} || {};
	}
	return $finish->({}) unless ref $derived eq 'HASH';

	my $terms = $derived->{suggest_rest};
	return $finish->({}) unless ref $terms eq 'ARRAY';

	for my $term ( @$terms ) {
		next unless ref $term eq 'ARRAY';
		next unless defined $term->[0] && $term->[0] eq 'suggest_rest';
		next unless defined $term->[2] && "$term->[2]" eq "$day";
		return $finish->({
			ok   => 1,
			app  => 'health',
			day  => $day,
			text => &subs::ui("You've sounded flat today - want to log it?"),
		});
	}
	return $finish->({});
}

1;

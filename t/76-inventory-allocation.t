# tests-for: lib/JawnOS/Manager/Part16.pm
# covers:    The inventory panel's Share wheel is a scope split into its own parts: a week into days, a day into hours.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Time::Local;
use RepoSource qw(repo_root);

# The inventory panel's Share wheel is a scope split into its own parts: a week
# into days, a day into hours. The percentages have to add up to 100, the parts
# have to be in time order, and a scope with nothing recorded has to come back
# as empty rather than as a wheel of nothing. The helper is a plain sub in
# Manager/Part16.pm, so it is read and called without the app. The parts are
# found by bisection over the ordered edges, so the tests below also compare the
# result with a plain linear scan on thousands of readings.

my $part16 = repo_root() . '/lib/JawnOS/Manager/Part16.pm';
require $part16;

sub window {
	my ($y, $m, $d, $days) = @_;
	my $start = timelocal(0, 0, 0, $d, $m, $y) * 1000;
	my $end = timelocal(0, 0, 0, $d + $days, $m, $y) * 1000;
	return ($start, $end);
}

sub percent_sum {
	my $slices = shift;
	my $sum = 0;
	$sum += $_->{'percent'} for @{$slices};
	return $sum;
}

subtest 'a week splits into seven days that add up to 100' => sub {
	my ($start, $end) = window(2026, 5, 7, 7);	# Sun 7 June 2026
	my @appts;
	for my $d (0 .. 6) {
		push @appts, {
			timestamp => timelocal(0, 0, 12, 7 + $d, 5, 2026) * 1000,
			duration => 3600000,
		};
	}
	my $allocation = Manager::inventory_allocation(\@appts, 'duration', 'week', $start, $end);
	is($allocation->{'scope'}, 'week', 'the answer names its scope');
	ok(!$allocation->{'empty'}, 'a busy week is not empty');
	is(scalar @{$allocation->{'slices'}}, 7, 'one slice for each day of the week');
	is(percent_sum($allocation->{'slices'}), 100, 'the percentages add up to 100');
	is($allocation->{'total'}, 7 * 3600000, 'the total is the whole window');

	my $previous = 0;
	for my $slice ( @{$allocation->{'slices'}} ) {
		cmp_ok($slice->{'start'}, '>', $previous, 'the slices are in time order');
		$previous = $slice->{'start'};
		like($slice->{'label'}, qr{^\d+/\d+$}, "a day is labelled by its date ($slice->{'label'})");
	}
	is($allocation->{'slices'}->[0]->{'label'}, '6/7', 'the first slice is the week\'s first day');
	is($allocation->{'slices'}->[6]->{'label'}, '6/13', 'the last slice is the week\'s last day');
};

subtest 'a session across midnight gives each day its own part' => sub {
	my ($start, $end) = window(2026, 5, 7, 7);
	my @appts = ({
		timestamp => timelocal(0, 0, 23, 7, 5, 2026) * 1000,
		duration => 2 * 3600000,
	});
	my $allocation = Manager::inventory_allocation(\@appts, 'duration', 'week', $start, $end);
	is(scalar @{$allocation->{'slices'}}, 2, 'two days hold time');
	is($allocation->{'slices'}->[0]->{'percent'}, 50, 'the first day holds half the session');
	is($allocation->{'slices'}->[1]->{'percent'}, 50, 'the second day holds the other half');
	is(percent_sum($allocation->{'slices'}), 100, 'the halves add up to 100');
};

subtest 'a day is labelled by its hours' => sub {
	my ($start, $end) = window(2026, 5, 7, 1);
	my @appts = (
		{ timestamp => $start + 9 * 3600000, duration => 3600000 },
		{ timestamp => $start + 9 * 3600000 + 60000, duration => 1800000 },
		{ timestamp => $start + 15 * 3600000, duration => 3600000 },
	);
	my $allocation = Manager::inventory_allocation(\@appts, 'duration', 'day', $start, $end);
	is(scalar @{$allocation->{'slices'}}, 2, 'only the hours that hold time are slices');
	is_deeply([ map { $_->{'label'} } @{$allocation->{'slices'}} ], [ '09:00', '15:00' ], 'the hours are named as clock times');
	is($allocation->{'slices'}->[0]->{'percent'}, 60, 'the hour holding the two sessions is 60% of the day');
	is(percent_sum($allocation->{'slices'}), 100, 'the hours add up to 100');
};

subtest 'rounding never loses or adds a point' => sub {
	my ($start, $end) = window(2026, 5, 7, 1);
	my @appts = map {
		{ timestamp => $start + $_ * 3600000, duration => 1000 }
	} (0, 1, 2);
	my $allocation = Manager::inventory_allocation(\@appts, 'duration', 'day', $start, $end);
	is_deeply([ map { $_->{'percent'} } @{$allocation->{'slices'}} ], [ 34, 33, 33 ], 'three equal parts are rounded to a whole 100');
};

subtest 'occurrences count once in the part they open' => sub {
	my ($start, $end) = window(2026, 5, 7, 7);
	my @appts = map {
		{ timestamp => timelocal(0, 0, 12, 7 + $_, 5, 2026) * 1000, duration => 0 }
	} (0, 2, 4);
	my $allocation = Manager::inventory_allocation(\@appts, 'occurences', 'week', $start, $end);
	is(scalar @{$allocation->{'slices'}}, 3, 'only the days that hold an occurrence are slices');
	is($allocation->{'total'}, 3, 'the total is the three occurrences');
	is(percent_sum($allocation->{'slices'}), 100, 'the occurrences add up to 100');
};

subtest 'a scope with nothing recorded is gracefully empty' => sub {
	my ($start, $end) = window(2026, 5, 7, 7);
	my $allocation = Manager::inventory_allocation([], 'duration', 'week', $start, $end);
	ok($allocation->{'empty'}, 'the empty flag is set');
	is($allocation->{'total'}, 0, 'the total is nothing');
	is_deeply($allocation->{'slices'}, [], 'there are no slices to draw');

	my $outside = Manager::inventory_allocation([
		{ timestamp => $start - 3600000, duration => 3600000 },
	], 'duration', 'week', $start, $end);
	ok($outside->{'empty'}, 'a session outside the scope leaves it empty');

	my $unknown = Manager::inventory_allocation([], 'duration', 'fortnight', $start, $end);
	ok($unknown->{'empty'}, 'an unknown scope comes back empty rather than guessed');
};

subtest 'a year splits into its months' => sub {
	my $start = timelocal(0, 0, 0, 1, 0, 2026) * 1000;
	my $end = timelocal(0, 0, 0, 1, 0, 2027) * 1000;
	my @appts = map {
		{ timestamp => timelocal(0, 0, 12, 15, $_, 2026) * 1000, duration => 3600000 }
	} (0, 5, 11);
	my $allocation = Manager::inventory_allocation(\@appts, 'duration', 'year', $start, $end);
	is(scalar @{$allocation->{'slices'}}, 3, 'three months hold time');
	is(percent_sum($allocation->{'slices'}), 100, 'the months add up to 100');
	cmp_ok($allocation->{'slices'}->[0]->{'start'}, '<', $allocation->{'slices'}->[1]->{'start'}, 'the months are in time order');
};

subtest 'an instant lands in the part its edge opens, half-open' => sub {
	my ($start, $end) = window(2026, 5, 7, 1);
	my @appts = (
		{ timestamp => $start, count => 1 },
		{ timestamp => $start + 3600000, count => 2 },	# exactly on the 01:00 edge
		{ timestamp => $end - 1, count => 4 },
	);
	my $allocation = Manager::inventory_allocation(\@appts, 'count', 'day', $start, $end);
	is_deeply([ map { $_->{'label'} } @{$allocation->{'slices'}} ], [ '00:00', '01:00', '23:00' ],
		'an instant on an edge opens the part to its right, not the one to its left');
	is_deeply([ map { $_->{'value'} } @{$allocation->{'slices'}} ], [ 1, 2, 4 ], 'each instant is counted once');
	is($allocation->{'total'}, 7, 'the instants add up');

	my $at_end = Manager::inventory_allocation([
		{ timestamp => $end, count => 1 },
	], 'count', 'day', $start, $end);
	ok($at_end->{'empty'}, 'an instant exactly at the closing edge is outside the window');
};

subtest 'a span gives every part only the time it overlaps' => sub {
	my ($start, $end) = window(2026, 5, 7, 1);
	# 09:30 to 12:30, three hours crossing four hour buckets
	my $allocation = Manager::inventory_allocation([
		{ timestamp => $start + 9 * 3600000 + 1800000, duration => 3 * 3600000 },
	], 'duration', 'day', $start, $end);
	is_deeply([ map { $_->{'label'} } @{$allocation->{'slices'}} ], [ '09:00', '10:00', '11:00', '12:00' ],
		'only the four hours the span touches are slices');
	is_deeply([ map { $_->{'value'} } @{$allocation->{'slices'}} ],
		[ 1800000, 3600000, 3600000, 1800000 ],
		'the half hour at each end and the full hours in between are split by overlap');
	is($allocation->{'total'}, 3 * 3600000, 'the parts add back up to the whole span');
	is(percent_sum($allocation->{'slices'}), 100, 'the crossed span still adds to 100');
};

subtest 'a zero or unreadable amount adds nothing; a negative counts as its size' => sub {
	my ($start, $end) = window(2026, 5, 7, 1);
	my @appts = (
		{ timestamp => $start, count => 0 },
		{ timestamp => $start + 3600000, count => -5 },
		{ timestamp => $start + 7200000, count => 'x' },
	);
	my $allocation = Manager::inventory_allocation(\@appts, 'count', 'day', $start, $end);
	is(scalar @{$allocation->{'slices'}}, 1, 'only the negative amount contributes');
	is($allocation->{'slices'}->[0]->{'value'}, 5, 'a negative amount is counted by its size');
	is($allocation->{'total'}, 5, 'the zero and unreadable amounts are ignored');
	is($allocation->{'slices'}->[0]->{'label'}, '01:00', 'the surviving instant holds its own hour');

	my $empty_span = Manager::inventory_allocation([
		{ timestamp => $start, duration => 0 },
	], 'duration', 'day', $start, $end);
	ok($empty_span->{'empty'}, 'a zero-length session leaves the scope empty');
};

subtest 'every unit splits one reading into its own first part' => sub {
	my $midnight = timelocal(0, 0, 0, 7, 5, 2026);	# Sun 7 June 2026
	my $ms = $midnight * 1000;
	my @cases = (
		[ minute => $ms, $ms + 120000, 1000, qr/^\d{2}s$/ ],
		[ hour => $ms, $ms + 120000, 30000, qr/^\d{2}:\d{2}$/ ],
		[ day => $ms, $ms + 86400000, 3600000, qr/^\d{2}:\d{2}$/ ],
		[ week => $ms, $ms + 7 * 86400000, 3600000, qr/^\d+\/\d+$/ ],
		[ month => timelocal(0, 0, 0, 1, 5, 2026) * 1000, timelocal(0, 0, 0, 1, 6, 2026) * 1000, 3600000, qr/^\d+\/\d+$/ ],
		[ year => timelocal(0, 0, 0, 1, 0, 2026) * 1000, timelocal(0, 0, 0, 1, 0, 2027) * 1000, 3600000, qr/^.+$/ ],
	);
	for my $case ( @cases ) {
		my ($unit, $start, $end, $duration, $label_re) = @{$case};
		my $allocation = Manager::inventory_allocation([
			{ timestamp => $start, duration => $duration },
		], 'duration', $unit, $start, $end);
		is(scalar @{$allocation->{'slices'}}, 1, "$unit: one reading makes one slice");
		is($allocation->{'slices'}->[0]->{'value'}, $duration, "$unit: the reading is its own share");
		is($allocation->{'total'}, $duration, "$unit: the total is the reading length");
		is($allocation->{'slices'}->[0]->{'percent'}, 100, "$unit: a lone reading is the whole wheel");
		is($allocation->{'slices'}->[0]->{'start'}, $start, "$unit: the slice opens at the window start");
		like($allocation->{'slices'}->[0]->{'label'}, $label_re, "$unit: its label has the unit's shape");
	}
};

subtest 'many instants agree with a linear scan' => sub {
	my $start = timelocal(0, 0, 12, 7, 5, 2026) * 1000;
	my $end = $start + 120000;
	my $state = 7;
	my (@appts, %expect);
	for my $n ( 1 .. 3000 ) {
		$state = ($state * 1103515245 + 12345) % 2147483648;
		my $at = $start + ($state % 120000);
		push @appts, { timestamp => $at, count => 1 };
		$expect{ $start + int(($at - $start) / 1000) * 1000 }++;
	}
	my $allocation = Manager::inventory_allocation(\@appts, 'count', 'minute', $start, $end);
	my %got = map { $_->{'start'} => $_->{'value'} } @{$allocation->{'slices'}};
	is_deeply(\%got, \%expect, 'every instant landed in the bucket its edge opens');
	is(scalar @{$allocation->{'slices'}}, scalar(keys %expect), 'only the occupied buckets are slices');
	is($allocation->{'total'}, 3000, 'all 3000 instants are counted');
	is(percent_sum($allocation->{'slices'}), 100, 'the wheel still adds to 100');
};

subtest 'spans crossing buckets agree with a linear scan' => sub {
	my $start = timelocal(0, 0, 12, 7, 5, 2026) * 1000;
	my $end = $start + 120000;
	my $buckets = 120;
	my @edges = map { $start + $_ * 1000 } ( 0 .. $buckets );
	my $state = 42;
	my @appts;
	my @expected = (0) x $buckets;
	for my $n ( 1 .. 2000 ) {
		$state = ($state * 1103515245 + 12345) % 2147483648;
		my $at = $start + ($state % 120000);
		my $duration = 5000;	# five one-second buckets, shifted by a random offset
		push @appts, { timestamp => $at, duration => $duration };
		my $from = $at;
		my $to = $at + $duration;
		next if $to <= $start || $from >= $end;
		$from = $start if $from < $start;
		$to = $end if $to > $end;
		my $span = $to - $from;
		for my $i ( 0 .. $buckets - 1 ) {
			my $b_from = $edges[$i];
			my $b_to = $edges[$i + 1];
			next if $b_to <= $from;
			last if $b_from >= $to;
			my $over = ($to < $b_to ? $to : $b_to) - ($from > $b_from ? $from : $b_from);
			$expected[$i] += $span * ($over / $span) if $over > 0;
		}
	}
	my $allocation = Manager::inventory_allocation(\@appts, 'duration', 'minute', $start, $end);
	my %got = map { $_->{'start'} => $_->{'value'} } @{$allocation->{'slices'}};
	for my $i ( 0 .. $buckets - 1 ) {
		my $have = $got{ $edges[$i] } || 0;
		cmp_ok(abs($have - $expected[$i]), '<', 1e-6, "bucket $i matches the linear scan");
	}
	ok(!$allocation->{'empty'}, 'the spanning wheel is not empty');
	is(percent_sum($allocation->{'slices'}), 100, 'the crossed spans add to 100');
};

done_testing();

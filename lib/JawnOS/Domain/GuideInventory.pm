package subs;

# The Guide's inventory answers: questions about the same data the inventory
# panel at /manager/inventory/details shows (Manager::inventory_details in
# Manager/Part16.pm) - an app's appointments read as occurrences, duration,
# quantity, total and its custom measures over calendar periods. This sub
# computes the spoken sentence directly from the appointments rows with the
# panel's semantics (duration stored negative, split across a period edge by
# appointment_overlap; money read as a magnitude; a measure's own remembered
# calc), without rendering the panel or writing any setting. Read-only.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_inventory_num {
	my ($value) = @_;
	return undef unless defined $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value + 0 if $value =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return undef;
}

sub _guide_inventory_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
}

sub _guide_inventory_display_label {
	my ($display) = @_;
	return 'records' if $display eq 'occurences';
	return 'time' if $display eq 'duration';
	return $display if $display =~ /^(?:quantity|total|amount)$/;
	my $label = eval { &subs::format_name($display) };
	return (defined $label && length $label) ? lc($label) : $display;
}

sub _guide_inventory_fmt {
	my ($display, $value, $unit) = @_;
	return 'nothing' unless defined $value;
	if ($display eq 'duration') {
		my $text = eval { &subs::duration_sayer($value / 1000) };
		return (defined $text && length $text) ? $text : sprintf('%.0fms', $value);
	}
	return &subs::price_formatter($value) if $display eq 'total' || $display eq 'amount';
	my $number;
	if ($value =~ /^-?[0-9]+$/) {
		$number = sprintf('%d', $value);
	}
	else {
		$number = sprintf('%.2f', $value);
		$number =~ s/0+$//;
		$number =~ s/\.$/.0/;
	}
	$number .= ' ' . $unit if defined $unit && length $unit && $display ne 'occurences';
	return $number;
}

sub _guide_inventory_rows {
	my ($app, $movement) = @_;
	# The panel's own row selection (Part16.pm): the app's rows, in time order.
	my $rows = eval {
		&subs::db_query(
			'select uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source from appointments where app = ? or model = ? order by timestamp',
			$app, $app)->hashes;
	} || [];
	return $rows unless defined $movement && length $movement && $movement ne 'all';
	my %want = map { $_ => 1 } grep { length $_ } map { s/^\s+|\s+$//gr } split /,/, $movement;
	return $rows unless keys %want;
	return [ grep { $want{ $_->{'type'} // '' } } @{$rows} ];
}

sub _guide_inventory_settings {
	my ($app) = @_;
	my $settings = eval { &subs::settings_grabber({ app => $app }) };
	return ref $settings eq 'HASH' ? $settings : {};
}

# A running start/record session reads to the anchor moment, the way the panel
# reads it to the request's timestamp; every other row carries its own length.
sub _guide_inventory_effective_duration {
	my ($row, $anchor) = @_;
	my $type = $row->{'type'} // '';
	my $ts = _guide_inventory_num($row->{'timestamp'}) || 0;
	if (($type eq 'start' || $type eq 'record') && $ts < $anchor) {
		return $anchor - $ts;
	}
	return abs(_guide_inventory_num($row->{'duration'}) || 0);
}

sub _guide_inventory_running {
	my ($rows, $anchor) = @_;
	my $running;
	foreach my $row (@{$rows}) {
		my $type = $row->{'type'} // '';
		my $ts = _guide_inventory_num($row->{'timestamp'});
		next unless defined $ts && ($type eq 'start' || $type eq 'record') && $ts < $anchor;
		$running = $row if !$running || $ts > ($running->{'timestamp'} + 0);
	}
	return $running;
}

# Calendar bucket bounds for an offset from the bucket holding the anchor:
# 0 this, -1 last, +1 next, -2 two back, and so on. Each step asks
# period_bounds for the bucket holding a moment just outside the last one, so
# months and years keep their real lengths.
sub _guide_inventory_bounds_for_offset {
	my ($length, $offset, $anchor) = @_;
	my ($begin, $end) = &subs::period_bounds($length, $anchor);
	return ($begin, $end) if $offset == 0;
	if ($offset < 0) {
		my $probe = $begin;
		for (1 .. abs($offset)) {
			($begin, $end) = &subs::period_bounds($length, $probe - 1);
			$probe = $begin;
		}
		return ($begin, $end);
	}
	my $probe = $end;
	for (1 .. $offset) {
		($begin, $end) = &subs::period_bounds($length, $probe);
		$probe = $end;
	}
	return ($begin, $end);
}

sub _guide_inventory_scope_offset {
	my ($scope) = @_;
	return 0 if $scope eq 'this' || $scope eq 'current';
	return -1 if $scope eq 'last' || $scope eq 'previous';
	return 1 if $scope eq 'next';
	return -$1 if $scope =~ /^([0-9]+)last$/;
	return $1 if $scope =~ /^([0-9]+)next$/;
	return undef;
}

sub _guide_inventory_window_label {
	my ($length, $offset) = @_;
	return 'this ' . $length if $offset == 0;
	return 'last ' . $length if $offset == -1;
	return 'next ' . $length if $offset == 1;
	return abs($offset) . ' ' . $length . 's ago' if $offset < 0;
	return 'in ' . $offset . ' ' . $length . 's';
}

# The readings one display takes from a set of rows inside [begin, end), as
# [timestamp, value] pairs: occurrences count the rows that start there,
# duration is the overlap spent there, quantity/total/amount read the row
# starting there (money as a magnitude), and a custom measure reads its JSON
# readings stamped inside the window.
sub _guide_inventory_entries {
	my ($rows, $begin, $end, $display, $anchor) = @_;
	my @entries;
	foreach my $row (@{$rows}) {
		my $ts = _guide_inventory_num($row->{'timestamp'});
		next unless defined $ts;
		if ($display eq 'occurences') {
			push @entries, [ $ts, 1 ] if $ts >= $begin && $ts < $end;
		}
		elsif ($display eq 'duration') {
			my $effective = { %{$row}, duration => _guide_inventory_effective_duration($row, $anchor) };
			my $overlap = &subs::appointment_overlap($effective, $begin, $end);
			push @entries, [ $ts, $overlap ] if $overlap > 0;
		}
		elsif ($display eq 'quantity' || $display eq 'total' || $display eq 'amount') {
			next unless $ts >= $begin && $ts < $end;
			my $value = _guide_inventory_num($row->{$display});
			next unless defined $value;
			$value = abs($value) if $display ne 'quantity';
			push @entries, [ $ts, $value ];
		}
		else {
			my $readings = eval { decode_json($row->{'measures'} // '') };
			next unless ref $readings eq 'ARRAY';
			foreach my $reading (@{$readings}) {
				next unless ref $reading eq 'HASH';
				my $value = _guide_inventory_num($reading->{$display});
				next unless defined $value;
				my $rts = _guide_inventory_num($reading->{'ts'} // $reading->{'timestamp'}) // $ts;
				push @entries, [ $rts, $value ] if $rts >= $begin && $rts < $end;
			}
		}
	}
	return \@entries;
}

sub _guide_inventory_detail {
	my ($rows, $begin, $end, $display, $anchor) = @_;
	my $entries = _guide_inventory_entries($rows, $begin, $end, $display, $anchor);
	my $detail = { sum => 0, n => scalar @{$entries}, high => undef, low => undef, high_ts => undef, low_ts => undef };
	foreach my $entry (@{$entries}) {
		my ($ts, $value) = @{$entry};
		$detail->{'sum'} += $value;
		if (!defined $detail->{'high'} || $value > $detail->{'high'}) {
			$detail->{'high'} = $value;
			$detail->{'high_ts'} = $ts;
		}
		if (!defined $detail->{'low'} || $value < $detail->{'low'}) {
			$detail->{'low'} = $value;
			$detail->{'low_ts'} = $ts;
		}
	}
	return $detail;
}

sub _guide_inventory_calc_value {
	my ($detail, $calc) = @_;
	return undef unless $detail && $detail->{'n'};
	return $detail->{'n'} if $calc eq 'count';
	return $detail->{'sum'} if $calc eq 'sum';
	return $detail->{'sum'} / $detail->{'n'} if $calc eq 'average';
	return $detail->{'high'} if $calc eq 'high';
	return $detail->{'low'} if $calc eq 'low';
	return $detail->{'sum'};
}

sub _guide_inventory_measures {
	my ($rows, $settings) = @_;
	my %seen;
	my @names;
	my $add = sub {
		my ($name) = @_;
		push @names, $name if defined $name && length $name && !$seen{$name}++;
	};
	my $modes = eval q{$gb::budget_modes} || {};
	$add->($_) for sort keys %{$modes};
	my $am = eval { decode_json($settings->{'app_measures'} // '') } || {};
	$add->($_) for sort keys %{$am};
	foreach my $row (@{$rows}) {
		my $readings = eval { decode_json($row->{'measures'} // '') };
		next unless ref $readings eq 'ARRAY';
		foreach my $reading (@{$readings}) {
			next unless ref $reading eq 'HASH';
			foreach my $key (keys %{$reading}) {
				next if $key =~ /^(?:ts|timestamp|server_time|uuid)$/;
				$add->($key) if defined _guide_inventory_num($reading->{$key});
			}
		}
	}
	return \@names;
}

sub _guide_inventory_unit_for {
	my ($display, $settings) = @_;
	return $settings->{'unit'} if $display eq 'quantity';
	my $am = eval { decode_json($settings->{'app_measures'} // '') } || {};
	my $entry = $am->{$display};
	return (ref $entry eq 'HASH') ? $entry->{'unit'} : undef;
}

# Answer one inventory question. $args: app (required, in the person's words),
# mode, display, calc, length, scope, movement, period, count, timestamp
# (epoch milliseconds the question is anchored at; now when it is not given),
# and optional from/to epoch-millisecond bounds for a custom window.
# Returns { ok, speech } or { ok => 0, error }. See t/1353 for the hundred
# questions this answers.
sub guide_inventory_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $app_words = $clean->($args->{'app'});
	return { ok => 0, error => 'Name the app to read its inventory.' } unless length $app_words;
	my $app = eval { &subs::unformat_name($app_words) } || $app_words;
	my $anchor = _guide_inventory_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'summary' unless length $mode;
	$mode = 'statistic' if $mode eq 'count';
	my %known = map { $_ => 1 } qw(
		summary statistic compare series trend share profile_hour profile_weekday
		running first last next span gap extreme movements measures budget streak active empty
	);
	return { ok => 0, error => 'I could not read that inventory question.' } unless $known{$mode};

	my $settings = _guide_inventory_settings($app);
	my $movement = lc($clean->($args->{'movement'}));
	my $rows = _guide_inventory_rows($app, length $movement ? $movement : undef);
	my $name = eval { &subs::format_name($app) } || $app;
	$name = $app unless defined $name && length $name;

	my $display = lc($clean->($args->{'display'}));
	$display =~ s/\s+/_/g;
	$display = eval { &subs::unformat_name($display) } || $display if length $display;
	$display = $settings->{'s_display'} if !length $display && ($settings->{'s_display'} // '') ne '';
	$display = 'occurences' unless length $display;

	my $calc = lc($clean->($args->{'calc'}));
	$calc = 'average' if $calc eq 'avg';
	$calc = 'high' if $calc =~ /^(?:maximum|max|highest)$/;
	$calc = 'low' if $calc =~ /^(?:minimum|min|lowest)$/;
	$calc = 'sum' if $calc eq 'total';
	$calc = 'count' if $mode eq 'statistic' && $args->{'mode'} && lc($args->{'mode'}) eq 'count';
	unless ($calc =~ /^(?:sum|average|high|low|count)$/) {
		if ($display eq 'occurences') {
			$calc = 'count';
		}
		elsif ($display =~ /^(?:duration|quantity|total|amount)$/) {
			$calc = ($settings->{'s_calc'} // '') =~ /^(?:sum|average|high|low)$/ ? $settings->{'s_calc'} : 'sum';
		}
		else {
			my $remembered = eval { &subs::measure_calc_for($app, $display, $settings->{'s_calc'}) };
			$calc = (defined $remembered && $remembered =~ /^(?:sum|average|high|low)$/) ? $remembered : 'sum';
		}
	}
	$calc = 'high' if $mode eq 'extreme' && $calc eq 'sum';
	$calc = 'average' if $mode eq 'gap' && $calc eq 'sum';

	my $length = lc($clean->($args->{'length'}));
	$length =~ s/s$// if $length =~ /^(?:minutes|hours|days|weeks|months|years)$/;
	$length = 'day' unless $length =~ /^(?:minute|hour|day|week|month|year)$/;

	my $scope = lc($clean->($args->{'scope'}));
	$scope =~ s/\s+/_/g;
	$scope = 'current' if $scope eq 'now';
	$scope = 'this' unless length $scope;

	my $period = lc($clean->($args->{'period'}));
	$period =~ s/\s+/_/g;
	$period =~ s/^the_//;
	my $all_time = 0;
	if (length $period) {
		my %periods = (
			today => [ 'day', 'this' ], yesterday => [ 'day', 'last' ], tomorrow => [ 'day', 'next' ],
			this_day => [ 'day', 'this' ], last_day => [ 'day', 'last' ],
			this_week => [ 'week', 'this' ], last_week => [ 'week', 'last' ], next_week => [ 'week', 'next' ],
			this_month => [ 'month', 'this' ], last_month => [ 'month', 'last' ], next_month => [ 'month', 'next' ],
			this_year => [ 'year', 'this' ], last_year => [ 'year', 'last' ], next_year => [ 'year', 'next' ],
			this_hour => [ 'hour', 'this' ], last_hour => [ 'hour', 'last' ],
			this_minute => [ 'minute', 'this' ], last_minute => [ 'minute', 'last' ],
			day => [ 'day', 'this' ], week => [ 'week', 'this' ], month => [ 'month', 'this' ], year => [ 'year', 'this' ],
		);
		if ($period eq 'all_time' || $period eq 'all' || $period eq 'ever') {
			$all_time = 1;
		}
		elsif ($periods{$period}) {
			($length, $scope) = @{ $periods{$period} };
		}
		else {
			# "three weeks ago", "2 days ago", "in 2 weeks", "a fortnight ago":
			# a count (digits or a small word) of calendar periods from now,
			# which is exactly the scope offsets the windows above read.
			my %wordnum = (a => 1, an => 1, one => 1, two => 2, three => 3, four => 4, five => 5,
				six => 6, seven => 7, eight => 8, nine => 9, ten => 10,
				eleven => 11, twelve => 12);
			my $count_word = qr/([0-9]+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)/;
			my $unit_word = qr/(minute|hour|day|week|month|year)/;
			if ($period =~ /^(?:a_|an_)?fortnight(?:_ago)?$/) {
				($length, $scope) = ('week', '2last');
			}
			elsif ($period =~ /^${count_word}_${unit_word}s?_ago$/) {
				my ($count_part, $unit_part) = ($1, $2);
				my $n = ($count_part =~ /^[0-9]+$/) ? $count_part : $wordnum{$count_part};
				($length, $scope) = ($unit_part, $n . 'last');
			}
			elsif ($period =~ /^(?:in_)?${count_word}_${unit_word}s?(?:_from_now)?$/) {
				my ($count_part, $unit_part) = ($1, $2);
				my $n = ($count_part =~ /^[0-9]+$/) ? $count_part : $wordnum{$count_part};
				($length, $scope) = ($unit_part, $n . 'next');
			}
		}
	}

	my $count = _guide_inventory_num($args->{'count'});
	$count = 7 unless defined $count && $count >= 1;
	$count = 30 if $count > 30;

	my $unit = _guide_inventory_unit_for($display, $settings);
	my $label = _guide_inventory_display_label($display);
	my $fmt = sub { _guide_inventory_fmt($display, $_[0], $unit) };

	return { ok => 1, speech => $name . ' has no records yet.' } unless @{$rows};

	if ($mode eq 'measures') {
		my $names = _guide_inventory_measures($rows, $settings);
		my @spoken;
		foreach my $n (@{$names}) {
			my $u = _guide_inventory_unit_for($n, $settings);
			push @spoken, _guide_inventory_display_label($n) . ((defined $u && length $u) ? ' (' . $u . ')' : '');
		}
		return { ok => 1, speech => $name . ' readings: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'movements') {
		my %counts;
		$counts{ $_->{'type'} // '' }++ foreach @{$rows};
		my @spoken = map { $_ . ' ' . $counts{$_} } sort { $counts{$b} <=> $counts{$a} || $a cmp $b } keys %counts;
		return { ok => 1, speech => $name . ' events: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'summary') {
		my $n = scalar @{$rows};
		my $total_duration = 0;
		$total_duration += _guide_inventory_effective_duration($_, $anchor) foreach @{$rows};
		my $readout = _guide_inventory_fmt('duration', $total_duration, undef);
		my $speech = $name . ' has ' . $n . ' record' . ($n == 1 ? '' : 's') . ', totaling ' . $readout;
		if ($n > 1) {
			my $first_ts = $rows->[0]->{'timestamp'} + 0;
			my $last_ts = $rows->[-1]->{'timestamp'} + 0;
			$speech .= '; first recorded ' . _guide_inventory_when($first_ts);
			$speech .= ', last recorded ' . _guide_inventory_when($last_ts);
			$speech .= ', ' . _guide_inventory_fmt('duration', ($last_ts - $first_ts) / $n, undef) . ' between records on average';
		}
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'running') {
		my $running = _guide_inventory_running($rows, $anchor);
		return { ok => 1, speech => $name . ' is not running.' } unless $running;
		my $so_far = _guide_inventory_fmt('duration', $anchor - ($running->{'timestamp'} + 0), undef);
		return { ok => 1, speech => $name . ' is running since ' . _guide_inventory_when($running->{'timestamp'} + 0) . ', about ' . $so_far . ' so far.' };
	}

	if ($mode eq 'first' || $mode eq 'last' || $mode eq 'next') {
		my $pick;
		if ($mode eq 'first') {
			$pick = $rows->[0];
		}
		elsif ($mode eq 'last') {
			foreach my $row (@{$rows}) {
				$pick = $row if ($row->{'timestamp'} + 0) <= $anchor;
			}
		}
		else {
			foreach my $row (@{$rows}) {
				if (($row->{'timestamp'} + 0) > $anchor) { $pick = $row; last; }
			}
		}
		return { ok => 1, speech => $name . ' has no ' . $mode . ' record to name.' } unless $pick;
		my $detail = _guide_inventory_detail([ $pick ], 0, 1e18, $display, $anchor);
		my $value = _guide_inventory_calc_value($detail, $calc);
		my $speech = $name . "'s " . $mode . ' record was ' . _guide_inventory_when($pick->{'timestamp'} + 0);
		$speech .= ' (' . $label . ' ' . $fmt->($value) . ')' if defined $value;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'span') {
		my $first_ts = $rows->[0]->{'timestamp'} + 0;
		my $last_ts = $rows->[-1]->{'timestamp'} + 0;
		my $speech = $name . ' first to last spans ' . _guide_inventory_fmt('duration', $last_ts - $first_ts, undef)
			. ', from ' . _guide_inventory_when($first_ts) . ' to ' . _guide_inventory_when($last_ts);
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'gap') {
		return { ok => 1, speech => $name . ' has only one record, so there is no gap to read.' } if @{$rows} < 2;
		my @gaps;
		for (my $i = 1; $i < @{$rows}; $i++) {
			push @gaps, [ $rows->[$i]->{'timestamp'} + 0, ($rows->[$i]->{'timestamp'} + 0) - ($rows->[$i - 1]->{'timestamp'} + 0) ];
		}
		my $total = 0;
		$total += $_->[1] foreach @gaps;
		my $pick;
		if ($calc eq 'high') {
			$pick = $gaps[0];
			foreach my $gap (@gaps) { $pick = $gap if $gap->[1] > $pick->[1]; }
			return { ok => 1, speech => 'The longest gap for ' . $name . ' is ' . _guide_inventory_fmt('duration', $pick->[1], undef) . ', ending ' . _guide_inventory_when($pick->[0]) . '.' };
		}
		if ($calc eq 'low') {
			$pick = $gaps[0];
			foreach my $gap (@gaps) { $pick = $gap if $gap->[1] < $pick->[1]; }
			return { ok => 1, speech => 'The shortest gap for ' . $name . ' is ' . _guide_inventory_fmt('duration', $pick->[1], undef) . ', ending ' . _guide_inventory_when($pick->[0]) . '.' };
		}
		my $average = @gaps ? $total / @gaps : 0;
		if ($calc eq 'average') {
			return { ok => 1, speech => 'For ' . $name . ', records come about ' . _guide_inventory_fmt('duration', $average, undef) . ' apart on average.' };
		}
		return { ok => 1, speech => 'The gaps for ' . $name . ' add up to ' . _guide_inventory_fmt('duration', $total, undef) . '.' };
	}

	if ($mode eq 'extreme') {
		my $detail = _guide_inventory_detail($rows, 0, 1e18, $display, $anchor);
		return { ok => 1, speech => $name . ' has nothing recorded for ' . $label . '.' } unless $detail->{'n'};
		my $word = $calc eq 'low' ? 'lowest' : 'highest';
		my $value = _guide_inventory_calc_value($detail, $calc);
		my $ts = $calc eq 'low' ? $detail->{'low_ts'} : $detail->{'high_ts'};
		my $when = _guide_inventory_when($ts);
		return { ok => 1, speech => 'The ' . $word . ' ' . $label . ' for ' . $name . ' is ' . $fmt->($value) . ', on ' . $when . '.' };
	}

	if ($mode eq 'profile_hour' || $mode eq 'profile_weekday') {
		my $is_hour = $mode eq 'profile_hour';
		my @buckets = (0) x ($is_hour ? 24 : 7);
		foreach my $row (@{$rows}) {
			my $ts = _guide_inventory_num($row->{'timestamp'});
			next unless defined $ts;
			my @lt = localtime(int($ts / 1000));
			$buckets[$is_hour ? $lt[2] : $lt[6]]++;
		}
		my $peak = 0;
		foreach my $i (0 .. $#buckets) { $peak = $i if $buckets[$i] > $buckets[$peak]; }
		my $peak_name = $is_hour
			? sprintf('%d %s', ($peak % 12) || 12, $peak >= 12 ? 'PM' : 'AM')
			: do { my @days = qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday); $days[$peak] };
		return { ok => 1, speech => $name . ' happens most often at ' . $peak_name . ' (' . $buckets[$peak] . ' record' . ($buckets[$peak] == 1 ? '' : 's') . ').' };
	}

	if ($mode eq 'streak' || $mode eq 'active' || $mode eq 'empty') {
		my %starts;
		foreach my $row (@{$rows}) {
			my $ts = _guide_inventory_num($row->{'timestamp'});
			next unless defined $ts && $ts <= $anchor;
			my ($b) = &subs::period_bounds($length, $ts);
			$starts{$b}++;
		}
		if ($mode eq 'active') {
			my $n = scalar keys %starts;
			return { ok => 1, speech => $name . ' has records on ' . $n . ' distinct ' . $length . ($n == 1 ? '' : 's') . '.' };
		}
		my ($this_begin) = _guide_inventory_bounds_for_offset($length, 0, $anchor);
		if ($mode eq 'empty') {
			my @empty;
			for (my $i = 0; $i < $count; $i++) {
				my ($b, $e) = _guide_inventory_bounds_for_offset($length, -$i, $anchor);
				my $detail = _guide_inventory_detail($rows, $b, $e, $display, $anchor);
				push @empty, _guide_inventory_window_label($length, -$i) if !$detail->{'n'};
			}
			return { ok => 1, speech => $name . ' has nothing recorded in ' . scalar(@empty) . ' of the last ' . $count . ' ' . $length . 's' . (@empty ? ': ' . join(', ', @empty) : '') . '.' };
		}
		# streak: walk the buckets from the first record to this one
		my ($first_begin) = &subs::period_bounds($length, $rows->[0]->{'timestamp'} + 0);
		my @begins;
		my $probe = $first_begin;
		my $guard = 0;
		while ($probe <= $this_begin && $guard++ < 10000) {
			push @begins, $probe;
			my (undef, $e) = &subs::period_bounds($length, $probe);
			last unless $e > $probe;
			$probe = $e;
		}
		my ($current, $longest, $run) = (0, 0, 0);
		foreach my $b (@begins) {
			if ($starts{$b}) { $run++; $longest = $run if $run > $longest; }
			else { $run = 0; }
		}
		$current = $run;
		my $unit_word = sub { $_[0] . ' ' . $length . ($_[0] == 1 ? '' : 's') };
		return { ok => 1, speech => $name . "'s current streak is " . $unit_word->($current) . '; its longest streak is ' . $unit_word->($longest) . '.' };
	}

	# An explicit "since" lower bound reads [from, to] (to defaults to the anchor)
	# instead of a calendar bucket, so "since 9pm last night" counts the whole
	# span rather than the whole day.
	my $from = _guide_inventory_num($args->{'from'});
	my $to = _guide_inventory_num($args->{'to'});
	if ($mode eq 'statistic' && defined $from && $from > 0) {
		$to = $anchor unless defined $to && $to > $from;
		my $detail = _guide_inventory_detail($rows, $from, $to, $display, $anchor);
		my $value = _guide_inventory_calc_value($detail, $calc);
		my $when_label = 'since ' . _guide_inventory_when($from);
		return { ok => 1, speech => $name . ' has nothing recorded ' . $when_label . '.' } unless defined $value;
		my $calc_word = { sum => 'totals', count => 'is', average => 'averages', high => 'tops at', low => 'bottoms at' }->{$calc} || 'is';
		return { ok => 1, speech => $name . ' ' . $label . ' ' . $when_label . ' ' . $calc_word . ' ' . $fmt->($value) . '.' };
	}

	# The remaining modes read one window (or a run of windows) of one length:
	# statistic, compare, series, trend, share and budget.
	my $win_detail = sub {
		my ($offset) = @_;
		my ($b, $e) = _guide_inventory_bounds_for_offset($length, $offset, $anchor);
		return _guide_inventory_detail($rows, $b, $e, $display, $anchor);
	};
	my $window_value = sub {
		my ($offset) = @_;
		return _guide_inventory_calc_value($win_detail->($offset), $calc);
	};

	if ($mode eq 'series' || $mode eq 'trend') {
		my %patterns = (
			minute => '%I:%M %p', hour => '%a %I:%M %p', day => '%a %b %d',
			week => '%b %d', month => '%b %Y', year => '%Y',
		);
		my @parts;
		my @values;
		for (my $offset = -($count - 1); $offset <= 0; $offset++) {
			my ($b) = _guide_inventory_bounds_for_offset($length, $offset, $anchor);
			my $value = $window_value->($offset);
			push @values, $value || 0;
			push @parts, localtime(int($b / 1000))->strftime($patterns{$length}) . ' ' . $fmt->($value);
		}
		if ($mode eq 'series') {
			return { ok => 1, speech => $name . ' ' . $label . ' over the last ' . $count . ' ' . $length . 's: ' . join('; ', @parts) . '.' };
		}
		my $half = int(@values / 2) || 1;
		my ($s1, $s2, $n2) = (0, 0, 0);
		$s1 += $_ foreach @values[0 .. $half - 1];
		foreach my $v (@values[$half .. $#values]) { $s2 += $v; $n2++; }
		my $a1 = $s1 / $half;
		my $a2 = $n2 ? $s2 / $n2 : 0;
		my $direction = 'flat';
		if ($a1 == 0) { $direction = $a2 > 0 ? 'rising' : 'flat'; }
		elsif ($a2 > $a1 * 1.05) { $direction = 'rising'; }
		elsif ($a2 < $a1 * 0.95) { $direction = 'falling'; }
		return { ok => 1, speech => $name . ' ' . $label . ' is ' . $direction . ' over the last ' . $count . ' ' . $length . 's (' . $parts[0] . ' to ' . $parts[-1] . ').' };
	}

	if ($mode eq 'share') {
		my %sublength = ( minute => 'second', hour => 'minute', day => 'hour', week => 'day', month => 'day', year => 'month' );
		my $sub = $sublength{$length};
		my ($begin, $end) = _guide_inventory_bounds_for_offset($length, 0, $anchor);
		my @parts;
		my $total = 0;
		my $probe = $begin;
		my $guard = 0;
		while ($probe < $end && $guard++ < 400) {
			my ($sb, $se) = &subs::period_bounds($sub, $probe);
			$se = $end if $se > $end;
			my $detail = _guide_inventory_detail($rows, $sb, $se, $display, $anchor);
			if ($detail->{'n'}) {
				my $pattern = $sub eq 'day' && $length eq 'week' ? '%A'
					: $sub eq 'hour' ? '%I %p'
					: $sub eq 'minute' ? '%H:%M'
					: $sub eq 'month' ? '%b'
					: $sub eq 'second' ? '%H:%M:%S'
					: '%b %d';
				push @parts, [ localtime(int($sb / 1000))->strftime($pattern), $detail->{'sum'} ];
				$total += $detail->{'sum'};
			}
			$probe = $se;
			last unless $se > $sb;
		}
		return { ok => 1, speech => $name . ' has nothing recorded this ' . $length . '.' } unless @parts && $total > 0;
		my @spoken = map { $_->[0] . ' ' . $fmt->($_->[1]) . ' (' . sprintf('%.0f%%', $total ? 100 * $_->[1] / $total : 0) . ')' } @parts;
		return { ok => 1, speech => 'This ' . $length . ', ' . $name . ' ' . $label . ' splits as: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'compare') {
		# One period against the period before it. "scope" anchors the pair:
		# this (the default) reads this period against last, 3last reads three
		# periods ago against four, next reads next period against this one.
		my $base_offset = _guide_inventory_scope_offset($scope);
		$base_offset = 0 unless defined $base_offset;
		my $now_value = $window_value->($base_offset);
		my $last_value = $window_value->($base_offset - 1);
		my $this_label = _guide_inventory_window_label($length, $base_offset);
		my $last_label = _guide_inventory_window_label($length, $base_offset - 1);
		if (!defined $now_value && !defined $last_value) {
			return { ok => 1, speech => $name . ' has nothing recorded ' . $this_label . ' or ' . $last_label . '.' };
		}
		if (!defined $last_value) {
			return { ok => 1, speech => $name . ': ' . $this_label . ' ' . $label . ' is ' . $fmt->($now_value) . '; ' . $last_label . ' had nothing recorded.' };
		}
		if (!defined $now_value) {
			return { ok => 1, speech => $name . ': ' . $last_label . ' ' . $label . ' was ' . $fmt->($last_value) . '; ' . $this_label . ' has nothing recorded yet.' };
		}
		my $speech = $name . ': ' . $this_label . ' ' . $label . ' is ' . $fmt->($now_value) . ' vs ' . $fmt->($last_value) . ' ' . $last_label;
		# The difference in the reading's own units, as asked ("how many more
		# hours"), beside the percentage.
		my $diff = $now_value - $last_value;
		if ($last_value != 0) {
			my $pct = 100 * $diff / abs($last_value);
			if ($diff > 0) {
				$speech .= sprintf(', up %.0f%% (%s more)', $pct, $fmt->($diff));
			}
			elsif ($diff < 0) {
				$speech .= sprintf(', down %.0f%% (%s less)', abs($pct), $fmt->(abs($diff)));
			}
			else {
				$speech .= ', unchanged (' . $fmt->(0) . ' difference)';
			}
		}
		else {
			$speech .= ', up from nothing (' . $fmt->($diff) . ' more)';
		}
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'budget') {
		my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'budget' }) };
		$raw = $settings->{'budget'} unless defined $raw && length $raw;
		return { ok => 1, speech => $name . ' has no budget set for ' . $label . '.' } unless defined $raw && length $raw;
		my ($b, $e, $value_label);
		if ($all_time) {
			my $detail = _guide_inventory_detail($rows, 0, 1e18, $display, $anchor);
			$value_label = $fmt->($detail->{'sum'});
			$b = eval {
				&subs::budget_calculator({
					app => $app, budget => $raw, circumstance => $display,
					value => $detail->{'sum'}, scope => $length, ts => 'this',
					settings => $settings, timestamp => $anchor,
				});
			};
		}
		else {
			my $offset = _guide_inventory_scope_offset($scope);
			$offset = 0 unless defined $offset;
			($b, $e) = _guide_inventory_bounds_for_offset($length, $offset, $anchor);
			my $detail = _guide_inventory_detail($rows, $b, $e, $display, $anchor);
			$value_label = $fmt->($detail->{'sum'});
			$b = eval {
				&subs::budget_calculator({
					app => $app, budget => $raw, circumstance => $display,
					value => $detail->{'sum'}, scope => $length,
					ts => ($offset == 0 ? 'this' : $scope),
					settings => $settings, timestamp => $anchor,
				});
			};
		}
		my $speech = $name . ' ' . $label . ' is ' . $value_label . ' against its budget';
		if ($b && ref $b eq 'HASH' && defined $b->{'budgeted'}) {
			$speech .= ' of ' . _guide_inventory_fmt($display, $b->{'budgeted'}, $unit);
		}
		else {
			$speech .= ' (' . $raw . ')';
		}
		$speech .= ' - ' . $b->{'status'} if $b && ref $b eq 'HASH' && ($b->{'status'} // '') ne '';
		return { ok => 1, speech => $speech . '.' };
	}

	# statistic
	if ($all_time) {
		my $detail = _guide_inventory_detail($rows, 0, 1e18, $display, $anchor);
		my $value = _guide_inventory_calc_value($detail, $calc);
		return { ok => 1, speech => $name . ' has nothing recorded for ' . $label . ' all time.' } unless defined $value;
		return { ok => 1, speech => $name . ' all-time ' . $label . ' is ' . $fmt->($value) . '.' };
	}
	if ($scope eq 'average' || $scope eq 'total') {
		my @values;
		for (my $i = 0; $i < $count; $i++) {
			my $value = $window_value->(-$i);
			push @values, $value if defined $value;
		}
		if ($scope eq 'total') {
			my $sum = 0;
			$sum += $_ foreach @values;
			return { ok => 1, speech => $name . ' ' . $label . ' over the last ' . $count . ' ' . $length . 's (including this one) totals ' . $fmt->($sum) . '.' };
		}
		return { ok => 1, speech => $name . ' has nothing recorded in the last ' . $count . ' ' . $length . 's.' } unless @values;
		my $sum = 0;
		$sum += $_ foreach @values;
		my $average = $sum / $count;
		return { ok => 1, speech => $name . ' averages ' . $fmt->($average) . ' of ' . $label . ' per ' . $length . ' over the last ' . $count . ' ' . $length . 's (including this one).' };
	}
	my $offset = _guide_inventory_scope_offset($scope);
	$offset = 0 unless defined $offset;
	my $value = $window_value->($offset);
	my $when_label = _guide_inventory_window_label($length, $offset);
	return { ok => 1, speech => $name . ' has nothing recorded ' . $when_label . '.' } unless defined $value;
	my $calc_word = { sum => 'totals', count => 'is', average => 'averages', high => 'tops at', low => 'bottoms at' }->{$calc} || 'is';
	my $speech = $name . ' ' . $when_label . ' ' . $label . ' ' . $calc_word . ' ' . $fmt->($value);
	return { ok => 1, speech => $speech . '.' };
}

# The house's tracked apps with their record count and total time, read-only
# for the native Inventory screen. A row counts when the appointment carries
# time, money, quantity or a measures batch; model names the app when app is
# blank, matching the panel's own row selection (_guide_inventory_rows).
sub inventory_app_overview {
	my $rows = eval {
		&subs::db_query(
			"select coalesce(nullif(app,''), model) as app_name, count(*) as records, coalesce(sum(abs(cast(duration as integer))),0) as duration, coalesce(sum(abs(cast(total as real))),0) as total from appointments where coalesce(nullif(app,''), nullif(model,'')) is not null and (coalesce(duration,0) != 0 or coalesce(total,0) != 0 or coalesce(quantity,0) != 0 or (measures is not null and measures != '')) group by coalesce(nullif(app,''), model) order by records desc, app_name limit 200"
		)->hashes;
	} || [];
	my @out;
	foreach my $r (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
		next unless ref $r eq 'HASH';
		my $app = defined $r->{'app_name'} ? "$r->{'app_name'}" : '';
		$app =~ s/^\s+|\s+$//g;
		next unless length $app;
		my $name = eval { &subs::format_name($app) };
		$name = $app unless defined $name && length $name;
		my $duration = int($r->{'duration'} || 0);
		my $duration_text = _guide_inventory_fmt('duration', $duration, undef);
		push @out, {
			app => $app,
			name => $name,
			records => int($r->{'records'} || 0),
			duration => $duration,
			duration_text => defined $duration_text ? "$duration_text" : '',
			total => 0 + ($r->{'total'} || 0),
		};
	}
	return \@out;
}

# One tracked app's measures for the native Inventory screen: the measure
# keys the panel reads (_guide_inventory_measures) over the app's own rows,
# each with its reading count, total, range and latest value. Read-only.
sub inventory_app_measures {
	my ($app_words) = @_;
	$app_words = defined $app_words && !ref $app_words ? "$app_words" : '';
	$app_words =~ s/^\s+|\s+$//g;
	return [] unless length $app_words;
	my $app = eval { &subs::unformat_name($app_words) } || $app_words;
	my $settings = _guide_inventory_settings($app);
	my $rows = _guide_inventory_rows($app);
	my $names = _guide_inventory_measures($rows, $settings);
	my @out;
	foreach my $name (@{ ref $names eq 'ARRAY' ? $names : [] }) {
		next unless defined $name && length $name;
		my ($count, $sum, $high, $low, $last, $last_ts) = (0, 0, undef, undef, undef, -1);
		foreach my $row (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
			next unless ref $row eq 'HASH';
			my $readings = eval { decode_json($row->{'measures'} // '') };
			next unless ref $readings eq 'ARRAY';
			foreach my $reading (@{$readings}) {
				next unless ref $reading eq 'HASH';
				my $value = _guide_inventory_num($reading->{$name});
				next unless defined $value;
				$count++;
				$sum += $value;
				$high = $value if !defined $high || $value > $high;
				$low = $value if !defined $low || $value < $low;
				my $rts = _guide_inventory_num($reading->{'ts'} // $reading->{'timestamp'});
				$rts = _guide_inventory_num($row->{'timestamp'}) // 0 if !defined $rts;
				if ($rts > $last_ts) { $last_ts = $rts; $last = $value; }
			}
		}
		next if $count == 0;
		push @out, {
			name => $name,
			count => $count,
			total => $sum,
			high => $high,
			low => $low,
			last => $last,
			last_ts => ($last_ts > -1 ? $last_ts : 0),
			unit => (_guide_inventory_unit_for($name, $settings) // ''),
		};
	}
	return \@out;
}

1;

package subs;

# The Guide's budget answers: how one app is doing against the budgets it
# has set - the same reading the per-app budget light and panel show
# (budget_calculator over the app's `budget` setting entries: a floor to
# reach or a ceiling to stay under, scoped per hour/day/week/month/year or
# as a fixed level). The value read for a window is the inventory panel's
# own bucket reading (GuideInventory's detail over the same appointments),
# so the spoken figure and the panel's figure are one figure; the target
# spoken is the calculator's formatted_budgeted, scaled to the window
# asked about, never the per-millisecond pace rates.
#
# Calculator traps respected here: a passed value of 0 is falsy and makes
# the calculator recompute over the wrong window, so a true zero is sent
# as a hair above zero while the spoken figure stays the real zero; pace
# fields (expected/actual/eval) are per-millisecond rates and are never
# spoken - threshold, on_target and projected are plain amounts.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_budget_entries {
	my ($raw) = @_;
	return [] unless defined $raw && $raw =~ /\S/;
	my @entries;
	foreach my $entry (split ',', $raw) {
		$entry =~ s/^\s+|\s+$//g;
		next unless length $entry;
		my $direction = 'floor';
		my $text = $entry;
		if ($text =~ s/^<=//) { $direction = 'ceiling'; }
		elsif ($text =~ s/^>=//) { $direction = 'floor'; }
		my @parts = split '/', $text;
		my $amount_part = $parts[0] // '';
		my $scope_part = @parts > 1 ? $parts[-1] : undef;
		my $display;
		if ($amount_part =~ /^\$/) {
			$display = 'total';
		}
		elsif ($amount_part =~ /[a-zA-Z]/) {
			my $name = lc($amount_part);
			$name =~ s/[^a-z]//g;
			if ($name eq 'quantity') {
				$display = 'quantity';
			}
			elsif ($amount_part =~ /[0-9]\s*(?:ms|s|m|h|d|w|y)\b/i
				&& $name =~ /^(?:ms|s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days|w|wk|wks|week|weeks|mo|month|months|y|yr|yrs|year|years)$/) {
				$display = 'duration';
			}
			else {
				$display = $name;
			}
		}
		else {
			$display = 'occurences';
		}
		push @entries, {
			raw => $entry, text => $text, direction => $direction,
			fixed => (@parts == 1 ? 1 : 0), display => $display,
			amount => $amount_part, scope_part => $scope_part,
		};
	}
	return \@entries;
}

sub _guide_budget_length_from_scope {
	my ($scope_part) = @_;
	return undef unless defined $scope_part && $scope_part =~ /\S/;
	my $unit = eval { &subs::time_abbrev_unit(($scope_part =~ /([a-zA-Z]+)$/) ? $1 : $scope_part) } // '';
	return $unit if $unit =~ /^(?:minute|hour|day|week|month|year)$/;
	return $scope_part if $scope_part =~ /^(?:minute|hour|day|week|month|year)$/;
	return undef;
}

sub _guide_budget_amount_plain {
	my ($entry, $anchor) = @_;
	my $amount = $entry->{'amount'} // '';
	if ($entry->{'display'} eq 'total') {
		$amount =~ s/^\$//;
		return abs(_guide_budget_num($amount) || 0);
	}
	if ($entry->{'display'} eq 'duration') {
		my $text = $amount =~ /[0-9]/ ? $amount : '1' . $amount;
		return eval { &subs::time_abbrev_translator($text, $anchor) } || 0;
	}
	$amount =~ s/[^0-9.]//g;
	return _guide_budget_num($amount) || 0;
}

sub _guide_budget_num {
	my ($value) = @_;
	return undef unless defined $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value + 0 if $value =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return undef;
}

# One budget reading: the panel's bucket value for the window, and the
# calculator's verdict on it. Returns {value, calc_value, detail, budget}.
sub _guide_budget_read {
	my ($app, $raw, $display, $length, $ts_word, $begin, $end, $anchor, $settings, $rows) = @_;
	my $detail = &subs::_guide_inventory_detail($rows, $begin, $end, $display, $anchor);
	my $is_measure = !eval { my $modes = eval q{$gb::budget_modes}; $modes && $modes->{$display} };
	my $calc;
	if (!$is_measure) {
		$calc = 'sum';
	}
	else {
		my $remembered = eval { &subs::measure_calc_for($app, $display, $settings->{'s_calc'}) };
		$calc = (defined $remembered && $remembered =~ /^(?:average|sum)$/) ? $remembered : 'sum';
	}
	my $value = &subs::_guide_inventory_calc_value($detail, $calc);
	$value = 0 unless defined $value;
	my $for_calc = $value == 0 ? 1e-9 : $value;
	my $budget = eval {
		&subs::budget_calculator({
			app => $app, budget => $raw, circumstance => $display,
			value => $for_calc, scope => $length, ts => $ts_word,
			settings => $settings, timestamp => $anchor,
		});
	};
	# A fixed quantity budget reads the shelf, not the stream: the
	# calculator has already replaced the value with the on-hand figure.
	my $spoken_value = $value;
	if ($budget && ref $budget eq 'HASH' && $budget->{'fixed'} && $display eq 'quantity'
		&& defined $budget->{'value'}) {
		$spoken_value = $budget->{'value'} + 0;
	}
	return { value => $spoken_value, calc_value => $value, detail => $detail, calc => $calc, budget => $budget };
}

sub _guide_budget_target_text {
	my ($read, $entry, $display, $unit, $caller_length) = @_;
	my $b = $read->{'budget'};
	if ($b && ref $b eq 'HASH' && defined $b->{'budgeted'}) {
		# The target scaled to the window actually asked about: the
		# calculator's budgeted is per its own scope, so a monthly reading
		# against a weekly budget would otherwise quote the weekly figure.
		# The suffix names the asked-about window, not the budget's own.
		my $scaled = $b->{'budgeted'};
		if (!$entry->{'fixed'} && ($b->{'duration'} || 0) > 0 && ($b->{'scope'} || 0) > 0) {
			$scaled = $b->{'budgeted'} * $b->{'scope'} / $b->{'duration'};
		}
		my $text = &subs::_guide_inventory_fmt($display, $scaled, $unit);
		my $suffix = $caller_length || $b->{'scope_name'};
		$text .= '/' . $suffix if ($suffix // '') ne '' && !$entry->{'fixed'};
		return $text;
	}
	return $entry ? $entry->{'raw'} : '';
}

sub _guide_budget_status_text {
	my ($read) = @_;
	my $b = $read->{'budget'};
	return '' unless $b && ref $b eq 'HASH';
	return $b->{'status'} // '';
}

# Answer one budget question. $args: app (required), mode (status, pace,
# remaining, budgets, scopes, compare, autocalc, goal, target), display,
# length, scope, period, count, movement, timestamp. Returns {ok, speech}
# or {ok => 0, error}.
sub guide_budget_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $app_words = $clean->($args->{'app'});
	return { ok => 0, error => 'Name the app to read its budget.' } unless length $app_words;
	my $app = eval { &subs::unformat_name($app_words) } || $app_words;
	my $anchor = _guide_budget_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'target' if $mode eq 'fixed' || $mode eq 'level';
	my %known = map { $_ => 1 } qw(status pace remaining budgets scopes compare autocalc goal target);
	return { ok => 0, error => 'I could not read that budget question.' } unless $known{$mode};

	my $settings = &subs::_guide_inventory_settings($app);
	my $name = eval { &subs::format_name($app) } || $app;
	$name = $app unless defined $name && length $name;

	my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'budget' }) };
	$raw = $settings->{'budget'} unless defined $raw && length $raw;
	my $entries = _guide_budget_entries($raw);

	my $display = lc($clean->($args->{'display'}));
	$display =~ s/\s+/_/g;
	$display = eval { &subs::unformat_name($display) } || $display if length $display;
	if (!length $display) {
		$display = $entries->[0]->{'display'} if @{$entries};
		$display = $settings->{'s_display'} if !length($display // '') && ($settings->{'s_display'} // '') ne '';
		$display = 'occurences' unless length($display // '');
	}
	my ($entry) = grep { $_->{'display'} eq $display } @{$entries};

	if ($mode eq 'budgets') {
		return { ok => 1, speech => $name . ' has no budget set.' } unless @{$entries};
		my @list = grep { !length($clean->($args->{'display'})) || $_->{'display'} eq $display } @{$entries};
		return { ok => 1, speech => $name . ' has no ' . &subs::_guide_inventory_display_label($display) . ' budget set.' } unless @list;
		my @spoken = map {
			$_->{'raw'} . ' (' . &subs::_guide_inventory_display_label($_->{'display'}) . ($_->{'fixed'} ? ' level' : '') . ')'
		} @list;
		return { ok => 1, speech => $name . ' budgets: ' . join(', ', @spoken) . '.' };
	}

	return { ok => 1, speech => $name . ' has no budget set.' } unless @{$entries} || $mode eq 'goal' || $mode eq 'autocalc';
	# No entry for this reading: the windowed value is still spoken against
	# the raw entries, with no status invented for it (handled at the
	# status speech below).

	if ($mode eq 'goal') {
		my $label = &subs::_guide_inventory_display_label($display);
		my $goals_raw = eval { &subs::setting_grabber({ app => $app, setting => 'goals' }) };
		my $goal_entries = _guide_budget_entries($goals_raw);
		my ($goal_entry) = grep { $_->{'display'} eq $display } @{$goal_entries};
		return { ok => 1, speech => $name . ' has no ' . $label . ' goal set.' } unless $goal_entry;
		# The panel's goal read (Manager::goal_reading), on domain
		# primitives: the calculator's own reading for the goal entry, and
		# the same least-squares trend over the readings to the anchor.
		my $reading = eval {
			&subs::budget_calculator({
				app => $app, circumstance => $display, budget => $goal_entry->{'raw'},
				settings => $settings, timestamp => $anchor,
			});
		};
		return { ok => 1, speech => $name . ' has no ' . $label . ' goal set.' } unless $reading && ref $reading eq 'HASH' && defined $reading->{'budgeted'};
		my $unit = &subs::_guide_inventory_unit_for($display, $settings);
		my $target = $reading->{'budgeted'} + 0;
		my $current = ($reading->{'value'} // 0) + 0;
		my $speech = $name . ' goal for ' . $label . ': ' . &subs::_guide_inventory_fmt($display, $current, $unit)
			. ' against ' . &subs::_guide_inventory_fmt($display, $target, $unit);
		if (!$goal_entry->{'fixed'}) {
			$speech .= '; a rate per its own period.';
		}
		else {
			my $need = $goal_entry->{'direction'} eq 'ceiling' ? $current - $target : $target - $current;
			if ($need <= 0) {
				$speech .= ' - reached.';
			}
			else {
				my $slope = _guide_budget_goal_slope($app, $display, $anchor);
				my $toward = $goal_entry->{'direction'} eq 'ceiling' ? -$slope : $slope;
				if (defined $toward && $toward > 0) {
					my $eta = localtime(int(($anchor + ($need / $toward) * 86400000) / 1000))->strftime('%b %d, %Y at %I:%M %p');
					$speech .= '; at the current pace, by ' . $eta . '.';
				}
				else {
					$speech .= '; not trending toward it.';
				}
			}
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'autocalc') {
		my $label = &subs::_guide_inventory_display_label($display);
		my $cache = eval { &subs::cache_get({ app => $app, context => 'autocalc', subcontext => $display }) };
		my $scope_key = lc($clean->($args->{'length'}));
		$scope_key = $entry->{'scope_part'} if !length $scope_key && $entry && !$entry->{'fixed'};
		$scope_key = _guide_budget_length_from_scope($scope_key) || $scope_key;
		my $slot = ($cache && ref $cache eq 'HASH' && length $scope_key) ? $cache->{$scope_key} : undef;
		if (!$slot && $cache && ref $cache eq 'HASH') {
			($slot) = map { $cache->{$_} } sort keys %{$cache};
		}
		return { ok => 1, speech => $name . ' has no autocalc typical banked for ' . $label . '.' }
			unless $slot && ref $slot eq 'HASH' && ($slot->{'formatted_result'} // '') ne '';
		return { ok => 1, speech => $name . ' typical ' . $label . ' is ' . $slot->{'formatted_result'} . ' (autocalc).' };
	}

	# The window: length/scope offsets, a period word, or the entry's own
	# scope as the default caller column.
	my $length = lc($clean->($args->{'length'}));
	$length =~ s/s$// if $length =~ /^(?:minutes|hours|days|weeks|months|years)$/;
	$length = _guide_budget_length_from_scope($entry->{'scope_part'}) if !length($length) && $entry && !$entry->{'fixed'};
	$length = 'month' if !length $length && $entry && $entry->{'fixed'};
	$length = 'day' unless $length =~ /^(?:minute|hour|day|week|month|year)$/;

	my $scope = lc($clean->($args->{'scope'}));
	$scope =~ s/\s+/_/g;
	$scope = 'this' unless length $scope;

	my $period = lc($clean->($args->{'period'}));
	my ($begin, $end, $window_label, $ts_word, $offset);
	my $count = _guide_budget_num($args->{'count'});
	$count = 7 unless defined $count && $count >= 1;
	$count = 30 if $count > 30;

	if (length $period && $period ne 'all time' && $period ne 'all') {
		my ($b0, $e0, $label0) = &subs::_guide_warehouse_period_bounds($period, $anchor);
		($begin, $end, $window_label) = ($b0, $e0, $label0);
		$ts_word = ($label0 =~ /^this|^today/) ? 'this' : ($label0 =~ /^next|^tomorrow/) ? 'next' : 'last';
		$offset = $ts_word eq 'this' ? 0 : $ts_word eq 'last' ? -1 : 1;
	}
	elsif ($period =~ /^(?:all time|all)$/) {
		($begin, $end, $window_label, $ts_word, $offset) = (0, 1e18, 'all time', 'this', 0);
	}
	elsif ($scope eq 'average' || $scope eq 'total') {
		($begin, $end) = &subs::_guide_inventory_bounds_for_offset($length, 0, $anchor);
		$window_label = 'over the last ' . $count . ' ' . $length . 's';
		$ts_word = 'last';
		$offset = 0;
	}
	else {
		$offset = &subs::_guide_inventory_scope_offset($scope);
		$offset = 0 unless defined $offset;
		($begin, $end) = &subs::_guide_inventory_bounds_for_offset($length, $offset, $anchor);
		$window_label = &subs::_guide_inventory_window_label($length, $offset);
		$ts_word = $offset == 0 ? 'this' : $offset == -1 ? 'last' : $offset == 1 ? 'next'
			: $offset < 0 ? abs($offset) . 'last' : $offset . 'next';
	}

	my $rows = _guide_budget_rows($app, $args, $settings);
	my $unit = &subs::_guide_inventory_unit_for($display, $settings);
	my $label = &subs::_guide_inventory_display_label($display);
	my $fmt = sub { &subs::_guide_inventory_fmt($display, $_[0], $unit) };
	my $target_of = sub { _guide_budget_target_text($_[0], $entry, $display, $unit, $length) };

	my $read_window = sub {
		my ($b, $e, $ts) = @_;
		return _guide_budget_read($app, $raw, $display, $length, $ts, $b, $e, $anchor, $settings, $rows);
	};

	if ($scope eq 'average' || $scope eq 'total') {
		my $sum = 0;
		my $n = 0;
		for (my $i = 0; $i < $count; $i++) {
			my ($b, $e) = &subs::_guide_inventory_bounds_for_offset($length, -$i, $anchor);
			my $r = $read_window->($b, $e, 'last');
			$sum += $r->{'calc_value'};
			$n++;
		}
		my $value = $scope eq 'total' ? $sum : ($n ? $sum / $n : 0);
		return { ok => 1, speech => $name . ' ' . $label . ' ' . $window_label . ' is ' . $fmt->($value) . '.' };
	}

	if ($mode eq 'scopes') {
		my @order = qw(minute hour day week month year);
		my $start = 0;
		$start = $_ for grep { $order[$_] eq $length } 0 .. $#order;
		my @lengths = @order[$start .. ($start + 2 > $#order ? $#order : $start + 2)];
		my @spoken;
		foreach my $len (@lengths) {
			my ($b, $e) = &subs::_guide_inventory_bounds_for_offset($len, 0, $anchor);
			my $r = _guide_budget_read($app, $raw, $display, $len, 'this', $b, $e, $anchor, $settings, $rows);
			my $status = _guide_budget_status_text($r);
			push @spoken, $len . ': ' . $fmt->($r->{'value'}) . ' of ' . ($entry ? _guide_budget_target_text($r, $entry, $display, $unit, $len) : '(' . $raw . ')')
				. (($status ne '') ? ' - ' . $status : '');
		}
		return { ok => 1, speech => $name . ' ' . $label . ' by scope: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'compare') {
		my $base = $offset;
		my ($b1, $e1) = &subs::_guide_inventory_bounds_for_offset($length, $base, $anchor);
		my ($b2, $e2) = &subs::_guide_inventory_bounds_for_offset($length, $base - 1, $anchor);
		my $word1 = $base == 0 ? 'this' : $base == -1 ? 'last' : $base == 1 ? 'next' : $base < 0 ? abs($base) . 'last' : $base . 'next';
		my $word2 = ($base - 1) == 0 ? 'this' : ($base - 1) == -1 ? 'last' : ($base - 1) == 1 ? 'next'
			: ($base - 1) < 0 ? abs($base - 1) . 'last' : ($base - 1) . 'next';
		my $r1 = $read_window->($b1, $e1, $word1);
		my $r2 = $read_window->($b2, $e2, $word2);
		my $l1 = &subs::_guide_inventory_window_label($length, $base);
		my $l2 = &subs::_guide_inventory_window_label($length, $base - 1);
		my $s1 = _guide_budget_status_text($r1);
		my $s2 = _guide_budget_status_text($r2);
		my $speech = $name . ': ' . $l1 . ' ' . $label . ' is ' . $fmt->($r1->{'value'}) . ' (' . ($s1 ne '' ? $s1 : 'no status') . ')'
			. ' vs ' . $fmt->($r2->{'value'}) . ' ' . $l2 . ' (' . ($s2 ne '' ? $s2 : 'no status') . ')';
		my $diff = $r1->{'value'} - $r2->{'value'};
		if ($r2->{'value'} != 0) {
			my $pct = 100 * $diff / abs($r2->{'value'});
			if ($diff > 0) { $speech .= sprintf(', up %.0f%% (%s more)', $pct, $fmt->($diff)); }
			elsif ($diff < 0) { $speech .= sprintf(', down %.0f%% (%s less)', abs($pct), $fmt->(abs($diff))); }
			else { $speech .= ', unchanged (' . $fmt->(0) . ' difference)'; }
		}
		else {
			$speech .= ', up from nothing (' . $fmt->($diff) . ' more)';
		}
		return { ok => 1, speech => $speech . '.' };
	}

	my $read = $read_window->($begin, $end, $ts_word);
	my $b = $read->{'budget'};
	my $status = _guide_budget_status_text($read);
	my $target_text = $target_of->($read);

	if (!$entry) {
		return { ok => 1, speech => $name . ' ' . $window_label . ' ' . $label . ': ' . $fmt->($read->{'value'}) . ' against its budget (' . $raw . ').' };
	}

	if ($mode eq 'target') {
		my $amount = _guide_budget_amount_plain($entry, $anchor);
		$amount = ($b && defined $b->{'budgeted'}) ? $b->{'budgeted'} + 0 : $amount;
		my $diff = $read->{'value'} - $amount;
		my $where;
		if ($entry->{'direction'} eq 'ceiling') {
			$where = $diff > 0 ? $fmt->($diff) . ' over the limit' : $diff < 0 ? $fmt->(abs($diff)) . ' under the limit' : 'at the limit';
		}
		else {
			$where = $diff >= 0 ? $fmt->($diff) . ' above the target' : $fmt->(abs($diff)) . ' below the target';
		}
		my $speech = $name . ' ' . $label . ' reads ' . $fmt->($read->{'value'}) . ' against a level of ' . $target_text;
		$speech .= ' - ' . $status if $status ne '';
		$speech .= '; ' . $where . '.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'remaining') {
		my $amount = _guide_budget_amount_plain($entry, $anchor);
		my $scaled = $amount;
		if (!$entry->{'fixed'} && $b && ($b->{'duration'} || 0) > 0 && ($b->{'scope'} || 0) > 0) {
			$scaled = $amount * $b->{'scope'} / $b->{'duration'};
		}
		$scaled = $b->{'budgeted'} if $entry->{'fixed'} && $b && defined $b->{'budgeted'};
		my $speech;
		if ($entry->{'direction'} eq 'ceiling') {
			my $over = $read->{'value'} - $scaled;
			$speech = $over > 0
				? $name . ': ' . $fmt->($over) . ' over the ' . $label . ' budget (' . $target_text . ')'
				: $name . ': ' . $fmt->($scaled - $read->{'value'}) . ' left under the ' . $label . ' budget (' . $target_text . ')';
		}
		else {
			my $left = $scaled - $read->{'value'};
			$speech = $left >= 0
				? $name . ': ' . $fmt->($left) . ' left of the ' . $label . ' budget (' . $target_text . ')'
				: $name . ': ' . $fmt->(abs($left)) . ' over the ' . $label . ' budget (' . $target_text . ')';
		}
		$speech .= ' - ' . $status if $status ne '';
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'pace') {
		my $elapsed = ($b && defined $b->{'elapsed'}) ? $b->{'elapsed'} : 1;
		if ($entry->{'fixed'}) {
			return { ok => 1, speech => $name . ' ' . $label . ' reads as a level, no pace: ' . $fmt->($read->{'value'}) . ' against ' . $target_text . ($status ne '' ? ' - ' . $status : '') . '.' };
		}
		if ($ts_word ne 'this' || $elapsed >= 1) {
			return { ok => 1, speech => $name . ' ' . $window_label . ' ' . $label . ': ' . $fmt->($read->{'value'}) . ' against ' . $target_text
				. ($status ne '' ? ' - ' . $status : '') . ' (the full window, no part-period pace).' };
		}
		my $due = $b->{'on_target'};
		my $diff = defined $due ? $read->{'value'} - $due : 0;
		my $speech = $name . ' ' . $window_label . ' ' . $label . ': ' . sprintf('%.0f%%', $elapsed * 100) . ' through the ' . $length
			. ', ' . $fmt->($due || 0) . ' due by now, ' . $fmt->($read->{'value'}) . ' done - '
			. $fmt->(abs($diff)) . ($diff >= 0 ? ' ahead of pace' : ' behind pace');
		$speech .= '; pace projects ' . $fmt->($b->{'projected'} || 0) if defined $b->{'projected'};
		$speech .= ' - ' . $status if $status ne '';
		return { ok => 1, speech => $speech . '.' };
	}

	# status (the default reading, in the panel's own words)
	my $speech = $name . ' ' . $window_label . ' ' . $label . ': ' . $fmt->($read->{'value'}) . ' of ' . $target_text;
	$speech .= ' - ' . $status if $status ne '';
	if ($b && ($b->{'elapsed'} // 1) < 1 && defined $b->{'on_target'} && !$entry->{'fixed'}) {
		$speech .= sprintf(' (%s due by now, pace projects %s)', $fmt->($b->{'on_target'}), $fmt->($b->{'projected'} || 0));
	}
	return { ok => 1, speech => $speech . '.' };
}

# The trend of a measure's readings to the anchor, per day: the panel's
# measure_trend fit (Manager::Part20) - readings widened to about a dozen
# when the median gap is long, least squares from the first reading.
sub _guide_budget_goal_slope {
	my ($app, $measure, $anchor) = @_;
	my $floor = 90 * 86400000;
	my $appts = eval {
		&subs::db_query('select timestamp,measures from appointments where app = ? and measures is not null order by timestamp desc limit 600', $app)->hashes;
	} || [];
	my @pts;
	foreach my $a (@{$appts}) {
		my $ms = eval { decode_json($a->{'measures'} // '') } || [];
		next unless ref $ms eq 'ARRAY';
		foreach my $m (@{$ms}) {
			next unless ref $m eq 'HASH' && defined $m->{$measure} && $m->{$measure} =~ /[0-9]/;
			my $ts = ($a->{'timestamp'} || 0) + 0;
			next if $ts > $anchor;
			push @pts, [ $ts, ($m->{$measure} + 0) ];
		}
	}
	@pts = sort { $a->[0] <=> $b->[0] } @pts;
	return undef if scalar @pts < 2;
	my @gaps;
	for (my $i = $#pts; $i > 0 && scalar @gaps < 50; $i--) {
		my $g = $pts[$i][0] - $pts[$i - 1][0];
		push @gaps, $g if $g > 0;
	}
	my $window = $floor;
	if (scalar @gaps) {
		my @sorted = sort { $a <=> $b } @gaps;
		my $gap = $sorted[int($#sorted / 2)];
		my $span = $gap * 12;
		$window = $span if $span > $window;
	}
	my $cut = $pts[-1][0] - $window;
	my @fit = grep { $_->[0] >= $cut } @pts;
	@fit = @pts if scalar @fit < 2;
	my $t0 = $fit[0][0];
	my ($n, $sx, $sy, $sxx, $sxy) = (0, 0, 0, 0, 0);
	foreach my $p (@fit) {
		my $x = $p->[0] - $t0;
		$n++; $sx += $x; $sy += $p->[1]; $sxx += $x * $x; $sxy += $x * $p->[1];
	}
	my $denom = $n * $sxx - $sx * $sx;
	return undef if $denom == 0;
	my $slope = ($n * $sxy - $sx * $sy) / $denom;
	return $slope * 86400000;
}

sub _guide_budget_rows {
	my ($app, $args, $settings) = @_;
	my $movement = '';
	if ($args && ref $args eq 'HASH') {
		my $m = $args->{'movement'} // '';
		$m =~ s/^\s+|\s+$//g;
		$movement = $m if !ref $m && length $m && $m ne 'all';
	}
	if (!length $movement) {
		my $stored = $settings->{'s_movement'};
		my $list = ref $stored eq 'ARRAY' ? $stored : eval { decode_json($stored // '') };
		if ($list && ref $list eq 'ARRAY' && @{$list} && !grep { $_ eq 'all' } @{$list}) {
			$movement = join ',', @{$list};
		}
	}
	return &subs::_guide_inventory_rows($app, length $movement ? $movement : undef);
}

1;

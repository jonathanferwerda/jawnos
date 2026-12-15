package subs;

# The Guide's warehouse answers: questions about the shelf and money ledger
# the Warehouse app shows - physical stock by item, unit and place (the
# warehouse table's signed stock rows), what is running low, recent
# movements, purchases at a vendor, anchored account balances, shelf lives
# and an item's history. The readings are the house's own: on-hand sums,
# stock_days_for's days-left rule, warehouse_low_stock, and the Levels /
# Moves groupings mirror Manager::warehouse_grabber and
# Manager::warehouse_moves. Read-only; stock_in stays the app's own write.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_warehouse_numfmt {
	my ($value, $unit) = @_;
	return 'nothing' unless defined $value;
	my $number;
	if ($value =~ /^-?[0-9]+$/) {
		$number = sprintf('%d', $value);
	}
	else {
		$number = sprintf('%.2f', $value);
		$number =~ s/0+$//;
		$number =~ s/\.$/.0/;
	}
	$number .= ' ' . $unit if defined $unit && length $unit;
	return $number;
}

sub _guide_warehouse_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
}

sub _guide_warehouse_short_when {
	my ($ms) = @_;
	return 'sometime' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d %I:%M %p');
}

sub _guide_warehouse_name {
	my ($item) = @_;
	my $name = eval { &subs::format_name($item) };
	return (defined $name && length $name) ? $name : $item;
}

# Calendar bounds for a period word and its offset from the anchor's own
# period: 0 this, -1 last, -3 three ago, +1 next. The step asks
# period_bounds for the bucket holding a moment just outside the last one,
# so months and years keep their real lengths.
sub _guide_warehouse_offset_bounds {
	my ($unit, $offset, $anchor) = @_;
	my ($begin, $end) = &subs::period_bounds($unit, $anchor);
	return ($begin, $end) if $offset == 0;
	if ($offset < 0) {
		my $probe = $begin;
		for (1 .. abs($offset)) {
			($begin, $end) = &subs::period_bounds($unit, $probe - 1);
			$probe = $begin;
		}
		return ($begin, $end);
	}
	my $probe = $end;
	for (1 .. $offset) {
		($begin, $end) = &subs::period_bounds($unit, $probe);
		$probe = $end;
	}
	return ($begin, $end);
}

# A period in words ("today", "last week", "three weeks ago", "in 2
# months") to [begin, end, label]. Default today.
sub _guide_warehouse_period_bounds {
	my ($period, $anchor) = @_;
	$period = lc(defined $period ? $period : '');
	$period =~ s/\s+/_/g;
	$period =~ s/^the_//;
	my ($unit, $offset) = ('day', 0);
	my %fixed = (
		today => [ 'day', 0 ], day => [ 'day', 0 ], yesterday => [ 'day', -1 ], tomorrow => [ 'day', 1 ],
		this_week => [ 'week', 0 ], week => [ 'week', 0 ], last_week => [ 'week', -1 ], next_week => [ 'week', 1 ],
		this_month => [ 'month', 0 ], month => [ 'month', 0 ], last_month => [ 'month', -1 ], next_month => [ 'month', 1 ],
		this_year => [ 'year', 0 ], year => [ 'year', 0 ], last_year => [ 'year', -1 ], next_year => [ 'year', 1 ],
	);
	if ($fixed{$period}) {
		($unit, $offset) = @{ $fixed{$period} };
	}
	else {
		my %wordnum = (a => 1, an => 1, one => 1, two => 2, three => 3, four => 4, five => 5,
			six => 6, seven => 7, eight => 8, nine => 9, ten => 10, eleven => 11, twelve => 12);
		my $count_word = qr/([0-9]+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)/;
		my $unit_word = qr/(minute|hour|day|week|month|year)/;
		if ($period =~ /^(?:a_|an_)?fortnight(?:_ago)?$/) {
			($unit, $offset) = ('week', -2);
		}
		elsif ($period =~ /^${count_word}_${unit_word}s?_ago$/) {
			my ($count_part, $unit_part) = ($1, $2);
			$offset = -(($count_part =~ /^[0-9]+$/) ? $count_part : $wordnum{$count_part});
			$unit = $unit_part;
		}
		elsif ($period =~ /^(?:in_)?${count_word}_${unit_word}s?(?:_from_now)?$/) {
			my ($count_part, $unit_part) = ($1, $2);
			$offset = ($count_part =~ /^[0-9]+$/) ? $count_part : $wordnum{$count_part};
			$unit = $unit_part;
		}
	}
	my ($begin, $end) = _guide_warehouse_offset_bounds($unit, $offset, $anchor);
	my $label;
	if ($offset == 0) { $label = $unit eq 'day' ? 'today' : 'this ' . $unit; }
	elsif ($offset == -1) { $label = $unit eq 'day' ? 'yesterday' : 'last ' . $unit; }
	elsif ($offset == 1) { $label = $unit eq 'day' ? 'tomorrow' : 'next ' . $unit; }
	elsif ($offset < 0) { $label = abs($offset) . ' ' . $unit . 's ago'; }
	else { $label = 'in ' . $offset . ' ' . $unit . 's'; }
	return ($begin, $end, $label);
}

# Shelf entries: place -> item -> unit sums over the stock rows, the same
# derivation the Levels view reads (usage rows are history, money rows and
# balance anchors are not stock).
sub _guide_warehouse_levels {
	my ($search, $place, $under) = @_;
	my $where = "where coalesce(nullif(kind,''),'stock') = 'stock' and coalesce(type,'') != 'inventory' and coalesce(account,'') = ''";
	my @args;
	if (defined $search && length $search) {
		$where .= ' and item like ?';
		push @args, '%' . $search . '%';
	}
	if (defined $place && length $place) {
		$where .= ' and place = ?';
		push @args, $place;
	}
	my $rows = eval {
		&subs::db_query(
			"select coalesce(nullif(place,''),'unplaced') as place, item, coalesce(nullif(unit,''),'each') as unit, sum(cast(quantity as real)) as qty from warehouse $where group by place, item, unit",
			@args)->hashes;
	} || [];
	my @entries = map {
		{ place => $_->{'place'}, item => $_->{'item'}, unit => $_->{'unit'}, qty => ($_->{'qty'} || 0) + 0 }
	} @{$rows};
	if (defined $under && $under =~ /^-?[0-9]+(?:\.[0-9]+)?$/) {
		@entries = grep { $_->{'qty'} < $under } @entries;
	}
	@entries = sort { $a->{'place'} cmp $b->{'place'} || $a->{'item'} cmp $b->{'item'} || $a->{'unit'} cmp $b->{'unit'} } @entries;
	return \@entries;
}

sub _guide_warehouse_days_word {
	my ($days) = @_;
	return 'no recent draw' unless defined $days;
	my $n = ($days =~ /^-?[0-9]+$/) ? sprintf('%d', $days) : do {
		my $s = sprintf('%.1f', $days);
		$s =~ s/\.0$//;
		$s;
	};
	return $n . ' day' . ($n == 1 ? '' : 's') . ' left';
}

# Answer one warehouse question. $args: mode, item, place, search, vendor,
# period, target, count, under, timestamp (epoch milliseconds; now when it
# is not given). Returns { ok, speech } or { ok => 0, error }.
sub guide_warehouse_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $ts_raw = $args->{'timestamp'};
	my $anchor = (defined $ts_raw && !ref $ts_raw && $ts_raw =~ /^[0-9]+$/) ? $ts_raw + 0 : undef;
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'on_hand' unless length $mode;
	$mode = 'levels' if $mode eq 'list' || $mode eq 'shelf';
	$mode = 'days' if $mode eq 'item_days' || $mode eq 'stock_days';
	my %known = map { $_ => 1 } qw(on_hand levels low days restock moves arrivals purchases accounts places expiry history);
	return { ok => 0, error => 'I could not read that warehouse question.' } unless $known{$mode};

	my $item_words = $clean->($args->{'item'});
	$item_words = $clean->($args->{'search'}) if !length $item_words && $mode eq 'on_hand';
	my $item = length $item_words ? (eval { &subs::unformat_name($item_words) } || $item_words) : '';
	my $place_words = $clean->($args->{'place'});
	my $place = length $place_words ? (eval { &subs::unformat_name($place_words) } || $place_words) : '';
	my $search = $clean->($args->{'search'});
	$search = eval { &subs::unformat_name($search) } || $search if length $search && $mode ne 'moves';
	my $count = $clean->($args->{'count'});
	$count = 5 unless $count =~ /^[0-9]+$/ && $count >= 1;
	$count = 50 if $count > 50;
	my $under = $clean->($args->{'under'});

	if ($mode eq 'low') {
		my $low = eval { &subs::warehouse_low_stock($anchor) } || { count => 0, items => [] };
		my @items = @{ $low->{'items'} || [] };
		return { ok => 1, speech => 'Nothing is running low.' } unless @items;
		my @spoken = map {
			_guide_warehouse_name($_->{'item'}) . ' (' . ($_->{'state'} || 'low') . ', ' . _guide_warehouse_days_word($_->{'days_left'}) . ')'
		} @items;
		return { ok => 1, speech => scalar(@items) . ($low->{'count'} == 1 ? ' item' : ' items') . ' running low: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'levels') {
		my $entries = _guide_warehouse_levels(length $search ? $search : undef, length $place ? $place : undef,
			($under =~ /^-?[0-9]+(?:\.[0-9]+)?$/) ? $under : undef);
		my $what = length $search ? $search : length $place ? $place : 'the shelf';
		return { ok => 1, speech => 'Nothing on ' . $what . ' matches that.' } unless @{$entries};
		my %items_seen;
		$items_seen{ $_->{'item'} } = 1 foreach @{$entries};
		my $shown = @{$entries} > 20 ? 20 : scalar @{$entries};
		my @spoken = map {
			$_->{'place'} . ': ' . _guide_warehouse_name($_->{'item'}) . ' ' . _guide_warehouse_numfmt($_->{'qty'}, $_->{'unit'})
		} @{$entries}[0 .. $shown - 1];
		my $speech = 'On the shelf: ' . scalar(@{$entries}) . ' entr' . (@{$entries} == 1 ? 'y' : 'ies')
			. ' across ' . scalar(keys %items_seen) . ' item' . ((keys %items_seen) == 1 ? '' : 's')
			. ' - ' . join(', ', @spoken);
		$speech .= ', and ' . (@{$entries} - $shown) . ' more' if @{$entries} > $shown;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'accounts') {
		my $rows = eval {
			&subs::db_query(
				"select coalesce(nullif(account,''), coalesce(nullif(item,''),'cash')) as acct, coalesce(nullif(currency,''), coalesce(nullif(unit,''),'each')) as cur, sum(cast(quantity as real)) as qty from warehouse where coalesce(nullif(kind,''),'stock') = 'inventory' or (coalesce(kind,'') = '' and type = 'inventory') group by acct, cur",
			)->hashes;
		} || [];
		return { ok => 1, speech => 'No account balances are anchored in the warehouse.' } unless @{$rows};
		my @spoken = map { $_->{'acct'} . ' ' . _guide_warehouse_numfmt(($_->{'qty'} || 0) + 0, $_->{'cur'}) } @{$rows};
		return { ok => 1, speech => scalar(@{$rows}) . ' anchored account balance' . (@{$rows} == 1 ? '' : 's') . ': ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'places') {
		my $entries = _guide_warehouse_levels(undef, undef, undef);
		my %by_place;
		foreach my $e (@{$entries}) {
			$by_place{ $e->{'place'} }{ $e->{'item'} } = 1;
		}
		return { ok => 1, speech => 'Nothing is kept on the shelf yet.' } unless keys %by_place;
		my @spoken = map { $_ . ' (' . scalar(keys %{ $by_place{$_} }) . ' item' . ((keys %{ $by_place{$_} }) == 1 ? '' : 's') . ')' } sort keys %by_place;
		return { ok => 1, speech => 'Stock is kept at: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'purchases') {
		my $vendor = $clean->($args->{'vendor'});
		return { ok => 0, error => 'Name the vendor to read its purchases.' } unless length $vendor;
		my ($begin, $end, $label) = _guide_warehouse_period_bounds($clean->($args->{'period'}), $anchor);
		my $canonical = $vendor;
		my $vendor_name = eval { &subs::format_name(eval { &subs::unformat_name($vendor) } || $vendor) } || $vendor;
		my $resolved_vendor = 0;
		my $resolved = eval { &subs::guide_resolve_vendor($vendor) };
		if (ref $resolved eq 'HASH' && $resolved->{'ok'}
			&& ref $resolved->{'target'} eq 'HASH'
			&& length($resolved->{'target'}->{'vendor'} // '')) {
			$canonical = $resolved->{'target'}->{'vendor'};
			$vendor_name = $resolved->{'target'}->{'name'} // $vendor_name;
			$resolved_vendor = 1;
		}
		elsif (ref $resolved eq 'HASH' && ($resolved->{'reason'} // '') eq 'ambiguous') {
			return { ok => 0, error => 'I could not tell which vendor you meant.' };
		}
		my ($vendor_sql, $vendor_arg) = $resolved_vendor
			? ('lower(vendor) = ?', lc $canonical)
			: ('lower(vendor) like ?', '%' . join('%', split /[\s_]+/, lc $canonical) . '%');
		my $rows = eval {
			&subs::db_query(
				"select item, total, timestamp from warehouse where kind = 'money' and type = 'transaction' and movement = 'expense' and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? and $vendor_sql order by cast(timestamp as integer) desc",
				$begin, $end, $vendor_arg)->hashes;
		} || [];
		my ($n, $total) = (0, 0);
		my (%seen, @items);
		foreach my $r (@{$rows}) {
			$n++;
			$total += abs(($r->{'total'} || 0) + 0);
			my $it = $r->{'item'} // '';
			$it =~ s/^\s+|\s+$//g;
			push @items, _guide_warehouse_name($it) if length $it && !$seen{ lc $it }++ && @items < 8;
		}
		my $speech = 'At ' . $vendor_name . ' ' . $label . ': ' . $n . ' purchase' . ($n == 1 ? '' : 's') . ' totaling ' . &subs::price_formatter($total);
		$speech .= ' (' . join(', ', @items) . ')' if @items;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'arrivals') {
		my ($begin, $end, $label) = _guide_warehouse_period_bounds($clean->($args->{'period'}), $anchor);
		my $where = "where coalesce(nullif(kind,''),'stock') = 'stock' and coalesce(type,'') != 'inventory' and coalesce(account,'') = '' and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? and cast(quantity as real) > 0";
		my @qargs = ($begin, $end);
		if (length $item) {
			$where .= ' and item = ?';
			push @qargs, $item;
		}
		if (length $place) {
			$where .= ' and place = ?';
			push @qargs, $place;
		}
		my $rows = eval {
			&subs::db_query("select item, quantity, unit, place, timestamp from warehouse $where order by cast(timestamp as integer) asc limit 500", @qargs)->hashes;
		} || [];
		my $who = length $item ? _guide_warehouse_name($item) . ' ' : '';
		return { ok => 1, speech => 'Nothing arrived ' . $label . '.' } unless @{$rows};
		my @spoken = map {
			_guide_warehouse_name($_->{'item'}) . ' '
				. _guide_warehouse_numfmt(($_->{'quantity'} || 0) + 0, $_->{'unit'} || 'each')
				. ((($_->{'place'} // '') ne '') ? ' at ' . $_->{'place'} : '')
				. ' on ' . _guide_warehouse_short_when($_->{'timestamp'} + 0)
		} @{$rows};
		return { ok => 1, speech => 'Arrived ' . $label . ': ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'moves') {
		my $term = length $search ? $search : $item;
		my @moves;
		my @stock_args;
		my $stock_where = "where kind = 'stock'";
		if (length $place) { $stock_where .= ' and place = ?'; push @stock_args, $place; }
		if (length $term) { $stock_where .= ' and item like ?'; push @stock_args, '%' . $term . '%'; }
		my $stock_rows = eval { &subs::db_query("select * from warehouse $stock_where order by timestamp desc limit ?", @stock_args, $count)->hashes } || [];
		foreach my $r (@{$stock_rows}) {
			my $j = eval { decode_json($r->{'data'} // '') } || {};
			push @moves, { ts => $r->{'timestamp'} + 0, text => _guide_warehouse_name($r->{'item'})
				. ' ' . _guide_warehouse_numfmt(($r->{'quantity'} || 0) + 0, $r->{'unit'} || 'each')
				. ((($r->{'place'} // '') ne '') ? ' at ' . $r->{'place'} : '')
				. ((($j->{'reason'} // '') ne '') ? ' (' . $j->{'reason'} . ')' : '') };
		}
		my $usage_rows = eval { &subs::db_query("select * from warehouse where kind = 'usage'" . (length $place ? ' and place = ?' : '') . (length $term ? ' and item like ?' : '') . " order by timestamp desc limit ?", (length $place ? ($place) : ()), (length $term ? ('%' . $term . '%') : ()), $count)->hashes } || [];
		foreach my $r (@{$usage_rows}) {
			push @moves, { ts => $r->{'timestamp'} + 0, text => _guide_warehouse_name($r->{'item'})
				. ' used ' . _guide_warehouse_numfmt(abs(($r->{'quantity'} || 0) + 0), $r->{'unit'} || 'each')
				. ((($r->{'place'} // '') ne '') ? ' at ' . $r->{'place'} : '') };
		}
		my @money_args;
		my $money_where = "where kind = 'money' and type = 'transaction'";
		if (length $term) { $money_where .= ' and (account like ? or app like ?)'; push @money_args, ('%' . $term . '%') x 2; }
		my $money_rows = eval { &subs::db_query("select * from warehouse $money_where order by timestamp desc limit ?", @money_args, $count)->hashes } || [];
		foreach my $r (@{$money_rows}) {
			my $amt = ($r->{'total'} // $r->{'amount'} // 0) + 0;
			next unless $amt;
			my $what = ($r->{'account'} // '') ne '' ? $r->{'account'} : _guide_warehouse_name($r->{'item'});
			push @moves, { ts => $r->{'timestamp'} + 0, text => $what . ' ' . &subs::price_formatter($amt)
				. ((($r->{'movement'} // '') ne '') ? ' (' . $r->{'movement'} . ')' : '') };
		}
		@moves = sort { $b->{'ts'} <=> $a->{'ts'} } @moves;
		@moves = @moves[0 .. $count - 1] if @moves > $count;
		return { ok => 1, speech => 'No recent movements match that.' } unless @moves;
		my @spoken = map { _guide_warehouse_short_when($_->{'ts'}) . ' ' . $_->{'text'} } @moves;
		return { ok => 1, speech => 'Recent movements: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'expiry' && !length $item) {
		my $items = eval {
			&subs::db_query(
				"select distinct item from warehouse where item is not null and item != '' and coalesce(nullif(kind,''),'stock') = 'stock' and coalesce(type,'') != 'inventory' and coalesce(account,'') = '' order by item",
			)->hashes;
		} || [];
		my @expired;
		foreach my $r (@{$items}) {
			my $it = $r->{'item'};
			my $shelf_life = eval { &subs::warehouse_item_expires($it) } // '';
			next unless length $shelf_life;
			my $span = eval { &subs::time_abbrev_translator($shelf_life, $anchor) } || 0;
			next unless $span > 0;
			my $lrows = eval {
				&subs::db_query("select max(cast(timestamp as integer)) as latest from warehouse where item = ? and coalesce(nullif(kind,''),'stock') = 'stock'", $it)->hashes;
			} || [];
			my $latest = $lrows->[0] ? ($lrows->[0]->{'latest'} || 0) + 0 : 0;
			push @expired, _guide_warehouse_name($it) if $latest > 0 && ($anchor - $latest) > $span;
		}
		return { ok => 1, speech => 'Nothing on the shelf has passed its shelf life.' } unless @expired;
		return { ok => 1, speech => scalar(@expired) . ' item' . (@expired == 1 ? '' : 's') . ' past its shelf life: ' . join(', ', @expired) . '.' };
	}

	# The remaining modes read one named item.
	return { ok => 0, error => 'Name the item to read its stock.' } unless length $item;
	my $name = _guide_warehouse_name($item);

	if ($mode eq 'on_hand') {
		if (length $place) {
			my $rows = eval {
				&subs::db_query(
					"select coalesce(nullif(unit,''),'each') as unit, sum(cast(quantity as real)) as qty from warehouse where item = ? and place = ? and coalesce(nullif(kind,''),'stock') = 'stock' and coalesce(type,'') != 'inventory' and coalesce(account,'') = '' group by unit",
					$item, $place)->hashes;
			} || [];
			return { ok => 1, speech => $name . ' has nothing on the shelf at ' . $place . '.' } unless @{$rows};
			my @spoken = map { _guide_warehouse_numfmt(($_->{'qty'} || 0) + 0, $_->{'unit'}) } @{$rows};
			return { ok => 1, speech => $name . ' at ' . $place . ': ' . join(', ', @spoken) . ' on hand.' };
		}
		my $stock = eval { &subs::warehouse_stock_for($item) } || {};
		return { ok => 1, speech => $name . ' has nothing on the shelf.' } unless keys %{$stock};
		my @spoken = map { _guide_warehouse_numfmt($stock->{$_}, $_) } sort keys %{$stock};
		return { ok => 1, speech => $name . ': ' . join(', ', @spoken) . ' on hand.' };
	}

	if ($mode eq 'days') {
		my $shelf = eval { &subs::stock_days_for($item, $anchor) };
		if (!$shelf || !@{ $shelf->{'units'} || [] }) {
			my $stock = eval { &subs::warehouse_stock_for($item) } || {};
			return { ok => 1, speech => $name . ' has nothing on the shelf.' } unless keys %{$stock};
			my @spoken = map { _guide_warehouse_numfmt($stock->{$_}, $_) } sort keys %{$stock};
			return { ok => 1, speech => $name . ': ' . join(', ', @spoken) . ' on hand.' };
		}
		my @spoken = map {
			$name . ' (' . $_->{'unit'} . '): '
				. _guide_warehouse_numfmt($_->{'on_hand'}, $_->{'unit'}) . ' on hand, '
				. _guide_warehouse_numfmt($_->{'in'}, $_->{'unit'}) . ' in, '
				. _guide_warehouse_numfmt($_->{'out'}, $_->{'unit'}) . ' out, '
				. _guide_warehouse_numfmt($_->{'out_30'}, $_->{'unit'}) . ' drawn in the last 30 days, '
				. _guide_warehouse_days_word($_->{'days_left'})
				. ((($_->{'stock_state'} // '') ne '') ? ', ' . $_->{'stock_state'} : '')
		} @{ $shelf->{'units'} };
		return { ok => 1, speech => join('; ', @spoken) . '.' };
	}

	if ($mode eq 'restock') {
		my $target = $clean->($args->{'target'});
		return { ok => 0, error => 'Name the target quantity to restock to.' } unless $target =~ /^[0-9]+(?:\.[0-9]+)?$/;
		my $plan = eval { &subs::warehouse_restock_for($item, $target + 0) };
		return { ok => 0, error => 'I could not read that item\'s stock.' } unless $plan;
		my $unit = '';
		my $settings = eval { &subs::settings_grabber({ app => $item }) } || {};
		$unit = $settings->{'unit'} if ($settings->{'unit'} // '') ne '';
		my $speech = $name . ' has ' . _guide_warehouse_numfmt($plan->{'on_hand'}, $unit) . ' on hand';
		if (($plan->{'short'} || 0) <= 0) {
			return { ok => 1, speech => $speech . '; no need to buy to reach ' . _guide_warehouse_numfmt($plan->{'target'}, $unit) . '.' };
		}
		my $buy = $plan->{'buy'} || {};
		$speech .= '; to reach ' . _guide_warehouse_numfmt($plan->{'target'}, $unit) . ' buy '
			. _guide_warehouse_numfmt($buy->{'count'} // 0, undef) . ' ' . ($buy->{'name'} || 'each')
			. ' (' . _guide_warehouse_numfmt($buy->{'units'} // 0, $unit) . ').';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'expiry') {
		my $shelf_life = eval { &subs::warehouse_item_expires($item) } // '';
		my $rows = eval {
			&subs::db_query(
				"select max(cast(timestamp as integer)) as latest from warehouse where item = ? and coalesce(nullif(kind,''),'stock') = 'stock'",
				$item)->hashes;
		} || [];
		my $latest = $rows->[0] ? ($rows->[0]->{'latest'} || 0) + 0 : 0;
		return { ok => 1, speech => $name . ' has no shelf life declared.' } unless length $shelf_life;
		my $span = eval { &subs::time_abbrev_translator($shelf_life, $anchor) } || 0;
		my $expired = $span > 0 && $latest > 0 && ($anchor - $latest) > $span;
		my $speech = $name . ' keeps ' . $shelf_life . '; last stocked ' . _guide_warehouse_when($latest);
		$speech .= $expired ? ' - past its shelf life.' : ' - still in date.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'history') {
		my $rows = eval {
			&subs::db_query(
				"select min(cast(timestamp as integer)) as first_ts, max(cast(timestamp as integer)) as last_ts from warehouse where item = ? and coalesce(nullif(kind,''),'stock') = 'stock' and coalesce(type,'') != 'inventory' and coalesce(account,'') = ''",
				$item)->hashes;
		} || [];
		my $first = $rows->[0] ? ($rows->[0]->{'first_ts'} || 0) + 0 : 0;
		my $last = $rows->[0] ? ($rows->[0]->{'last_ts'} || 0) + 0 : 0;
		return { ok => 1, speech => $name . ' has no stock movements recorded.' } unless $first > 0;
		my $shelf = eval { &subs::stock_days_for($item, $anchor) };
		my $in_out = '';
		if ($shelf && @{ $shelf->{'units'} || [] }) {
			$in_out = ' In and out since: ' . join(', ', map {
				$_->{'unit'} . ' ' . _guide_warehouse_numfmt($_->{'in'}, undef) . ' in, ' . _guide_warehouse_numfmt($_->{'out'}, undef) . ' out'
			} @{ $shelf->{'units'} }) . '.';
		}
		return { ok => 1, speech => $name . ' first moved ' . _guide_warehouse_when($first) . '; last moved ' . _guide_warehouse_when($last) . '.' . $in_out };
	}

	return { ok => 0, error => 'I could not read that warehouse question.' };
}

1;

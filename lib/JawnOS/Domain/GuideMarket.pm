package subs;

# The Guide's market answers: what is on the shopping list, what is needed
# or wanted, what is due to buy (the shelf's own days-left and keep-level
# tests, the same reads the Market panel annotates), one item's place on
# the list and its last purchase, kept receipts, barcode lookups, the
# vendors and named lists the house shops. The list itself is the Market
# app's own setting (market/shopping_list), read as stored; due is
# computed at the asked-about moment, never stored. Adding, removing and
# moving items stays with the market app actions, staged for confirmation.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_market_rows {
	my $raw = eval { &subs::setting_grabber({ app => 'market', setting => 'shopping_list' }) };
	my $list = eval { decode_json($raw // '[]') } || [];
	return [] unless ref $list eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{$list} ];
}

sub _guide_market_name {
	my ($key) = @_;
	my $name = eval { &subs::format_name($key) };
	return (defined $name && length $name) ? lc($name) : $key;
}

# Why an item is due to buy, the panel's two tests in its own words: a
# shelf unit drawn on in the last thirty days whose days left has run into
# the item's low-stock days (reason "days"), else a fixed quantity level
# the shelf is below (reason "budget").
sub _guide_market_due {
	my ($text, $anchor) = @_;
	my $key = eval { &subs::unformat_name($text) } || $text;
	my $shelf = eval { &subs::stock_days_for($key, $anchor) };
	if ($shelf && ref $shelf eq 'HASH' && ref $shelf->{'units'} eq 'ARRAY') {
		my @due = grep { ($_->{'out_30'} || 0) > 0 && ($_->{'stock_state'} // '') ne '' && defined $_->{'days_left'} } @{ $shelf->{'units'} };
		if (@due) {
			my @sorted = sort { $a->{'days_left'} <=> $b->{'days_left'} } @due;
			return { reason => 'days', days_left => $sorted[0]->{'days_left'} };
		}
	}
	my $raw = eval { &subs::setting_grabber({ app => $key, setting => 'budget' }) };
	my $entries = _guide_budget_entries($raw);
	foreach my $entry (@{$entries}) {
		next unless $entry->{'fixed'} && $entry->{'display'} eq 'quantity';
		my $level = _guide_budget_amount_plain($entry, $anchor);
		my $settings = eval { &subs::settings_grabber({ app => $key }) } || {};
		my $on_hand = eval { &subs::warehouse_on_hand($key, $settings) };
		next unless defined $on_hand;
		return { reason => 'budget', days_left => undef } if $on_hand < $level;
	}
	return {};
}

sub _guide_market_due_word {
	my ($due) = @_;
	return '' unless $due && ref $due eq 'HASH' && ($due->{'reason'} // '') ne '';
	if ($due->{'reason'} eq 'budget') {
		return 'below keep level';
	}
	my $days = $due->{'days_left'};
	my $n = ($days =~ /^-?[0-9]+$/) ? sprintf('%d', $days) : do {
		my $s = sprintf('%.1f', $days);
		$s =~ s/\.0$//;
		$s;
	};
	return 'due in ' . $n . ' day' . ($n == 1 ? '' : 's');
}

sub _guide_market_item_text {
	my ($row, $due) = @_;
	my $text = $row->{'text'} // '';
	my @notes;
	push @notes, $row->{'kind'} if ($row->{'kind'} // '') ne '';
	push @notes, 'list ' . _guide_market_name($row->{'list'}) if ($row->{'list'} // '') ne '';
	push @notes, 'from ' . _guide_market_name($row->{'vendor'}) if ($row->{'vendor'} // '') ne '';
	push @notes, 'in cart' if $row->{'cart'};
	push @notes, 'picked off' if $row->{'picked'};
	push @notes, _guide_market_due_word($due) if ($due->{'reason'} // '') ne '';
	return $text . (@notes ? ' (' . join(', ', @notes) . ')' : '');
}

sub _guide_market_match {
	my ($rows, $words, $substring) = @_;
	return () unless defined $words && length $words;
	my $key = lc $words;
	my $slug = eval { &subs::unformat_name($words) } // '';
	return grep {
		ref $_ eq 'HASH'
			&& ($substring
				? (index(lc($_->{'text'} // ''), $key) >= 0
					|| (length $slug && index((eval { &subs::unformat_name($_->{'text'} // '') } || ''), $slug) >= 0))
				: (lc($_->{'text'} // '') eq $key
					|| (length $slug && ((eval { &subs::unformat_name($_->{'text'} // '') } || '') eq $slug))))
	} @{$rows};
}

# Answer one market question. $args: mode (list, needs, wants, due, item,
# counts, receipts, purchases, cart, vendors, lists, barcode), item,
# search, vendor, list, kind, code, period, count, timestamp. Returns
# {ok, speech} or {ok => 0, error}.
sub guide_market_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $anchor = _guide_accounting_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'list' unless length $mode;
	$mode = 'needs' if $mode eq 'need';
	$mode = 'wants' if $mode eq 'want' || $mode eq 'wish_list' || $mode eq 'wishlist';
	$mode = 'purchases' if $mode eq 'bought' || $mode eq 'history';
	my %known = map { $_ => 1 } qw(list needs wants due item counts receipts purchases cart vendors lists barcode);
	return { ok => 0, error => 'I could not read that market question.' } unless $known{$mode};

	my $count = _guide_accounting_num($args->{'count'});
	$count = 10 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;

	my $rows = _guide_market_rows();

	if ($mode eq 'vendors') {
		my %seen;
		my @vendors;
		my $from_settings = eval {
			&subs::db_query("select distinct app from settings where setting in ('pos','mab') and value = 'vendor'")->hashes;
		} || [];
		foreach my $r (@{$from_settings}) {
			push @vendors, $r->{'app'} if length($r->{'app'} // '') && !$seen{ $r->{'app'} }++;
		}
		foreach my $row (@{$rows}) {
			push @vendors, $row->{'vendor'} if ($row->{'vendor'} // '') ne '' && !$seen{ $row->{'vendor'} }++;
		}
		return { ok => 1, speech => 'No vendors are set up yet.' } unless @vendors;
		return { ok => 1, speech => 'Vendors: ' . join(', ', map { _guide_market_name($_) } sort @vendors) . '.' };
	}

	if ($mode eq 'lists') {
		my $raw = eval { &subs::setting_grabber({ app => 'market', setting => 'market_lists' }) };
		my $learned = eval { decode_json($raw // '{}') } || {};
		my %seen;
		my @lists;
		if (ref $learned eq 'HASH') {
			foreach my $key (sort keys %{$learned}) {
				my $name = $learned->{$key}->{'name'} // $key;
				push @lists, $name if !$seen{ lc $name }++;
			}
		}
		my $cats = eval {
			&subs::db_query("select distinct app from settings where setting in ('pos','mab') and value = 'category'")->hashes;
		} || [];
		foreach my $r (@{$cats}) {
			my $name = _guide_market_name($r->{'app'});
			push @lists, $name if !$seen{ lc $name }++;
		}
		foreach my $row (@{$rows}) {
			next if ($row->{'list'} // '') eq '';
			my $name = _guide_market_name($row->{'list'});
			push @lists, $name if !$seen{ lc $name }++;
		}
		return { ok => 1, speech => 'No shopping lists are set up yet.' } unless @lists;
		return { ok => 1, speech => 'Lists: ' . join(', ', @lists) . '.' };
	}

	if ($mode eq 'barcode') {
		my $code = $clean->($args->{'code'});
		$code = $clean->($args->{'item'}) if !length $code;
		return { ok => 0, error => 'Name the barcode code to look up.' } unless length $code;
		my $cache_raw = eval { &subs::setting_grabber({ app => 'market', setting => 'barcodes' }) };
		my $cache = eval { decode_json($cache_raw // '{}') } || {};
		my $hit = (ref $cache eq 'HASH') ? $cache->{$code} : undef;
		if ($hit && ref $hit eq 'HASH' && ($hit->{'item'} // '') ne '') {
			my $speech = 'Code ' . $code . ' is ' . _guide_market_name($hit->{'item'});
			$speech .= ' (' . $hit->{'category'} . ')' if ($hit->{'category'} // '') ne '';
			$speech .= ' in ' . $hit->{'unit'} if ($hit->{'unit'} // '') ne '';
			return { ok => 1, speech => $speech . '.' };
		}
		my $house = eval {
			&subs::db_query("select app from settings where setting in ('barcode','product_code') and value = ? limit 1", $code)->hashes;
		} || [];
		if (@{$house}) {
			return { ok => 1, speech => 'Code ' . $code . ' is ' . _guide_market_name($house->[0]->{'app'}) . ', its product code.' };
		}
		return { ok => 1, speech => 'No item is remembered for code ' . $code . '.' };
	}

	if ($mode eq 'receipts') {
		my $raw = eval { &subs::setting_grabber({ app => 'market', setting => 'receipts' }) };
		my $receipts = eval { decode_json($raw // '[]') } || [];
		$receipts = [] unless ref $receipts eq 'ARRAY';
		my $vendor_words = lc($clean->($args->{'vendor'}));
		my $category = lc($clean->($args->{'category'} // $args->{'app'}));
		my @list = grep { ref $_ eq 'HASH' } @{$receipts};
		if (length $vendor_words) {
			my @tokens = grep { length } split /[\s_]+/, $vendor_words;
			@list = grep {
				my $hay = lc($_->{'vendor'} // '');
				my $ok = 1;
				$ok = 0 if grep { index($hay, $_) < 0 } @tokens;
				$ok;
			} @list;
		}
		if (length $category) {
			my $slug = eval { &subs::unformat_name($category) } || $category;
			@list = grep { lc($_->{'category'} // '') eq $slug } @list;
		}
		return { ok => 1, speech => 'No receipts are kept.' } unless @list;
		@list = sort { (($b->{'at'} || 0) + 0) <=> (($a->{'at'} || 0) + 0) } @list;
		my @spoken;
		foreach my $r (@list[0 .. (@list < $count ? $#list : $count - 1)]) {
			my $when = ($r->{'date'} // '') ne '' ? $r->{'date'}
				: ($r->{'at'} ? _guide_accounting_when($r->{'at'} + 0) : 'an unknown date');
			my $lines = ref $r->{'lines'} eq 'ARRAY' ? scalar @{ $r->{'lines'} } : 0;
			my $text = $when . ' ' . ($r->{'vendor'} // 'a receipt') . ' ' . _guide_accounting_money(($r->{'total'} || 0) + 0);
			my @notes;
			push @notes, $r->{'category'} if ($r->{'category'} // '') ne '';
			push @notes, $lines . ' line' . ($lines == 1 ? '' : 's');
			push @notes, 'paid by ' . $r->{'account'} if ($r->{'account'} // '') ne '';
			$text .= ' (' . join(', ', @notes) . ')' if @notes;
			push @spoken, $text;
		}
		my $speech = scalar(@list) . ' kept receipt' . (@list == 1 ? '' : 's') . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@list - $count) . ' more' if @list > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'purchases') {
		my $period = $clean->($args->{'period'});
		$period = 'trailing_year' unless length $period;
		my ($begin, $end, $label) = @{ _guide_accounting_period($period, $anchor) };
		my %filters;
		my $item_words = $clean->($args->{'item'});
		$filters{'item'} = eval { &subs::unformat_name($item_words) } || $item_words if length $item_words;
		my $vendor_words = $clean->($args->{'vendor'});
		$filters{'vendor'} = $vendor_words if length $vendor_words;
		$filters{'movement'} = 'expense';
		my $prows = _guide_accounting_rows($begin, $end, \%filters);
		my $total = 0;
		$total += abs(($_->{'total'} || 0) + 0) foreach @{$prows};
		my $what = length $item_words ? _guide_market_name($filters{'item'}) : 'purchases';
		$what = 'at ' . _guide_market_name($vendor_words) if !length $item_words && length $vendor_words;
		if (!@{$prows}) {
			return { ok => 1, speech => length $item_words
				? 'No purchases of ' . $what . ' ' . (lcfirst $label) . '.'
				: 'No purchases ' . (lcfirst $label) . '.' };
		}
		my $last = $prows->[0];
		my $speech = 'Last bought ' . $what . ' on ' . _guide_accounting_when($last->{'timestamp'})
			. ' for ' . _guide_accounting_money(abs(($last->{'total'} || 0) + 0))
			. ((($last->{'vendor'} // '') ne '') ? ' at ' . _guide_market_name($last->{'vendor'}) : '')
			. '. ' . scalar(@{$prows}) . ' purchase' . (@{$prows} == 1 ? '' : 's') . ' totaling ' . _guide_accounting_money($total) . ' ' . (lcfirst $label) . '.';
		return { ok => 1, speech => $speech };
	}

	# List-shaped modes over the shopping list setting itself.
	my $item_words = $clean->($args->{'item'});
	my $search_words = $clean->($args->{'search'});
	my $vendor_words = $clean->($args->{'vendor'});
	my $list_words = $clean->($args->{'list'});
	my $kind_words = lc($clean->($args->{'kind'}));

	if ($mode eq 'counts') {
		my %by_kind;
		my ($cart, $picked) = (0, 0);
		foreach my $row (@{$rows}) {
			$by_kind{ lc($row->{'kind'} // '') }++ if ($row->{'kind'} // '') ne '';
			$cart++ if $row->{'cart'};
			$picked++ if $row->{'picked'};
		}
		return { ok => 1, speech => 'Your shopping list is empty.' } unless @{$rows};
		my $speech = 'Your shopping list has ' . scalar(@{$rows}) . ' item' . (@{$rows} == 1 ? '' : 's')
			. ': ' . ($by_kind{'need'} || 0) . ' needed, ' . ($by_kind{'want'} || 0) . ' wanted'
			. ', ' . $cart . ' in your cart, ' . $picked . ' picked off.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'cart') {
		my @in_cart = grep { $_->{'cart'} } @{$rows};
		my @picked = grep { $_->{'picked'} } @{$rows};
		return { ok => 1, speech => 'Nothing is in your cart yet.' } unless @in_cart || @picked;
		my $speech = 'In your cart: ' . join(', ', map { $_->{'text'} } @in_cart) . '.';
		$speech .= ' Picked off: ' . join(', ', map { $_->{'text'} } @picked) . '.' if @picked;
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'item') {
		my $words = length $item_words ? $item_words : $search_words;
		return { ok => 0, error => 'Name the item to read.' } unless length $words;
		my @found = _guide_market_match($rows, $words);
		my $name = _guide_market_name(eval { &subs::unformat_name($words) } || $words);
		my $key = eval { &subs::unformat_name($words) } || $words;
		my $prows = eval {
			&subs::db_query(
				"select * from appointments where type = 'transaction' and movement = 'expense' and item = ? order by cast(timestamp as integer) desc limit 1",
				$key)->hashes;
		} || [];
		my $purchase = '';
		if (@{$prows}) {
			my $p = $prows->[0];
			$purchase = ' Last bought ' . _guide_accounting_when($p->{'timestamp'})
				. ' for ' . _guide_accounting_money(abs(($p->{'total'} || 0) + 0))
				. ((($p->{'vendor'} // '') ne '') ? ' at ' . _guide_market_name($p->{'vendor'}) : '') . '.';
		}
		return { ok => 1, speech => ucfirst($name) . ' is not on your shopping list.' . $purchase } unless @found;
		my $row = $found[0];
		my $due = _guide_market_due($row->{'text'}, $anchor);
		my $speech = ucfirst($name) . ' is on your list as a ' . ($row->{'kind'} || 'want');
		$speech .= ', list ' . _guide_market_name($row->{'list'}) if ($row->{'list'} // '') ne '';
		$speech .= ', from ' . _guide_market_name($row->{'vendor'}) if ($row->{'vendor'} // '') ne '';
		$speech .= ', in your cart' if $row->{'cart'};
		$speech .= ', picked off' if $row->{'picked'};
		if (defined $row->{'quantity'} && $row->{'quantity'} ne '') {
			$speech .= ', ' . _guide_accounting_num($row->{'quantity'}) . ' wanted';
		}
		if (defined $row->{'price'} && $row->{'price'} ne '') {
			$speech .= ' at ' . _guide_accounting_money($row->{'price'});
		}
		my $due_word = _guide_market_due_word($due);
		$speech .= ', ' . $due_word if $due_word ne '';
		$speech .= '.' . $purchase;
		$speech .= ' ' . scalar(@found) . ' rows match that name.' if @found > 1;
		return { ok => 1, speech => $speech };
	}

	# list / needs / wants / due share the filtered list reading.
	my @filtered = @{$rows};
	if ($mode eq 'needs') {
		@filtered = grep { lc($_->{'kind'} // '') eq 'need' } @filtered;
	}
	elsif ($mode eq 'wants') {
		@filtered = grep { lc($_->{'kind'} // '') eq 'want' } @filtered;
	}
	elsif (length $kind_words && $kind_words =~ /^(?:need|want)$/) {
		@filtered = grep { lc($_->{'kind'} // '') eq $kind_words } @filtered;
	}
	if (length $vendor_words) {
		my $slug = eval { &subs::unformat_name($vendor_words) } || $vendor_words;
		@filtered = grep { ($_->{'vendor'} // '') eq $slug } @filtered;
	}
	if (length $list_words) {
		my $slug = eval { &subs::unformat_name($list_words) } || $list_words;
		@filtered = grep { ($_->{'list'} // '') eq $slug } @filtered;
	}
	my $term = length $search_words ? $search_words : $item_words;
	if (length $term) {
		@filtered = _guide_market_match(\@filtered, $term, 1);
	}

	if ($mode eq 'due') {
		my @due_rows;
		foreach my $row (@filtered) {
			my $due = _guide_market_due($row->{'text'}, $anchor);
			push @due_rows, [ $row, $due ] if ($due->{'reason'} // '') ne '';
		}
		return { ok => 1, speech => 'Nothing on the list is due to buy yet.' } unless @due_rows;
		my @spoken = map { _guide_market_item_text($_->[0], $_->[1]) } @due_rows;
		return { ok => 1, speech => 'Due to buy: ' . join('; ', @spoken) . '.' };
	}

	my $empty_speech = $mode eq 'needs' ? 'You do not need anything from the store.'
		: $mode eq 'wants' ? 'Your wish list is empty.'
		: 'The shopping list is empty.';
	my $filtered_speech = length($term) || length($vendor_words) || length($list_words) || length($kind_words);
	return { ok => 1, speech => $filtered_speech ? 'Nothing on the list matches that.' : $empty_speech }
		unless @filtered;

	my @due_cache;
	foreach my $row (@filtered) {
		push @due_cache, _guide_market_due($row->{'text'}, $anchor);
	}
	my $shown = @filtered < $count ? scalar @filtered : $count;
	my @spoken = map { _guide_market_item_text($filtered[$_], $due_cache[$_]) } 0 .. $shown - 1;
	my $prefix = $mode eq 'needs' ? 'You need ' . scalar(@filtered) . ' thing' . (@filtered == 1 ? '' : 's') . ' from the store'
		: $mode eq 'wants' ? 'Your wish list has ' . scalar(@filtered) . ' thing' . (@filtered == 1 ? '' : 's')
		: 'On your shopping list (' . scalar(@filtered) . ' items)';
	my $speech = $prefix . ': ' . join('; ', @spoken);
	$speech .= '; and ' . (@filtered - $shown) . ' more' if @filtered > $shown;
	return { ok => 1, speech => $speech . '.' };
}

1;

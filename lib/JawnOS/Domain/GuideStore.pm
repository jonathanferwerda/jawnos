package subs;

# The Guide's store answers: what is on the open register orders and what
# they total (the till's own store_register_orders/store_register_totals
# helpers, read with no sweep so a read never archives an order), what an
# item in the catalogue costs (the register's items route: settings pos/mab
# rows through the store merchandiser), what the till sold in a period
# (completed type=sale appointments, each carrying its own numbers), who is
# on shift and what the drawer should hold (store_shift rows and the shift
# report), customers and their documents (the settings uuid rows and the
# invoice/sale journal), quotes, the catalogue categories, the floor plan
# and its taken seats, and the printers the receipt can use. Read-only:
# ringing an item up and completing a sale stay with the staged store app
# actions, and _guide_store_command_parse below only ever plans them.
#
# Modes (closed): open, find, item, sales, breakdown, shifts, shift,
# customers, customer, quotes, quote, categories, floor, printers, counts.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_store_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_store_types {
	my $types = eval { \@gb::store_types };
	return (ref $types eq 'ARRAY' && @{$types}) ? $types : [qw(product service event place media)];
}

sub _guide_store_name {
	my ($app) = @_;
	$app = '' unless defined $app;
	my $name = eval { &subs::format_name($app) };
	return (defined $name && length $name) ? lc($name) : lc("$app");
}

sub _guide_store_money {
	my ($value) = @_;
	return _guide_accounting_money((defined $value && $value =~ /^-?[0-9.]+$/) ? $value + 0 : 0);
}

# The till's totals, through its own helper and tax settings. A settings
# read that cannot be made degrades to the untaxed multiplier rather than
# failing the whole answer.
sub _guide_store_totals {
	my ($items) = @_;
	my $settings = eval { &subs::store_tax_settings() };
	my $totals = eval { &subs::store_register_totals($items, ref $settings eq 'HASH' ? $settings : 1) };
	return $totals if ref $totals eq 'HASH';
	return eval { &subs::store_register_totals($items, 1) } || { subtotal => 0, tax => 0, total => 0, quantity => 0, count => 0 };
}

# Open orders on this device, without the archive sweep: a read must never
# be the thing that clears the counter.
sub _guide_store_orders {
	my $orders = eval { &subs::store_register_orders({ no_sweep => 1 }) };
	return [] unless ref $orders eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{$orders} ];
}

sub _guide_store_order_text {
	my ($order, $totals) = @_;
	$totals ||= _guide_store_totals($order->{'items'} || []);
	my $who = ($order->{'customer'} || {})->{'name'} // '';
	$who = _guide_store_name(($order->{'customer'} || {})->{'app'} // '')
		unless length $who;
	my @lines = map {
		my $qty = (defined $_->{'quantity'} && $_->{'quantity'} ne '') ? $_->{'quantity'} + 0 : 1;
		my $name = $_->{'name'} // '';
		$name = _guide_store_name($_->{'item'} // '') unless length $name;
		($qty == 1 ? '' : $qty . ' x ') . $name . ' at ' . _guide_store_money($_->{'price'})
	} @{ $order->{'items'} || [] };
	my $head = length($order->{'label'} // '') ? $order->{'label'} : 'order';
	my $text = $head . ' for ' . $who;
	$text .= ' at seat ' . $order->{'seat'} if length($order->{'seat'} // '');
	$text .= ': ' . ($totals->{'count'} || 0) . ' line' . (($totals->{'count'} || 0) == 1 ? '' : 's')
		. ', total ' . _guide_store_money($totals->{'total'});
	$text .= ' (' . join('; ', @lines) . ')' if @lines;
	return $text;
}

# Catalogue items matching words, the register items route's own read:
# settings pos/mab rows naming an app like the words, one row per item
# through the store types, priced by the merchandiser. The price fallback
# mirrors the merchandiser's own first-model/worth reading when the Manager
# helper is not loaded in this process.
sub _guide_store_find_items {
	my ($words, $limit) = @_;
	$words = _guide_store_clean($words);
	return [] if length $words < 2;
	my $search = eval { &subs::unformat_name($words) } || lc $words;
	my $device = eval { &subs::device_setter() } || '';
	my $rows = eval {
		&subs::db_query('select distinct(app) as app, * from settings where (setting = ? or setting = ?) and app like ? and device = ?', 'pos', 'mab', '%' . $search . '%', $device)->hashes;
	} || [];
	my %seen;
	my @candidates;
	my %type_ok = map { $_ => 1 } @{ _guide_store_types() };
	foreach my $type (keys %type_ok) {
		push @candidates, grep { ($_->{'value'} || '') eq $type && !$seen{ $_->{'app'} }++ } @{$rows};
	}
	# Any row the type pass missed (a value outside the known types) still
	# names a catalogue item; the merchandiser falls back to product.
	push @candidates, grep { !$seen{ $_->{'app'} }++ } @{$rows};
	my $items = eval { &Manager::store_item_merchandiser(\@candidates, []) };
	if (!(ref $items eq 'ARRAY' && @{$items})) {
		$items = [];
		foreach my $row (@candidates) {
			my $app = $row->{'app'} // '';
			next unless length $app;
			my $settings = eval { &subs::settings_grabber({ app => $app }) } || {};
			my $type = $settings->{'pos'} || $settings->{'mab'} || 'product';
			$type = 'product' unless $type_ok{$type};
			my $models = eval { &subs::db_query('select * from model where app = ? order by price', $app)->hashes } || [];
			my $options = eval { &subs::db_query('select * from option where app = ?', $app)->hashes } || [];
			my $markup = $settings->{'markup'} || eval { &subs::setting_grabber({ app => 'me', setting => 'markup' }) } || '5%';
			$markup = &Manager::markup_adjuster($markup) if eval { defined &Manager::markup_adjuster };
			my $price = 0;
			my $seen_priced = 0;
			foreach my $mo (@{$models}, @{$options}) {
				next unless ref $mo eq 'HASH' && ($mo->{'def'} // '') eq 'on';
				my $qty = eval { &subs::numeric_formatter($mo->{'quantity'}) } || 0;
				$qty = 1 unless $qty;
				if (($mo->{'price'} // '') ne '') { $price += $mo->{'price'} * $qty; $seen_priced++; }
				elsif (($mo->{'cost'} // '') ne '') { $price += $mo->{'cost'} * $qty * ($markup || 1); $seen_priced++; }
			}
			if (!$seen_priced && @{$models}) {
				my $first = $models->[0];
				if (($first->{'price'} // '') ne '') { $price = $first->{'price'}; }
				elsif (($first->{'cost'} // '') ne '') { $price = $first->{'cost'} * ($markup || 1); }
			}
			if (!$seen_priced && !$price) {
				$price = (($settings->{'worth'} // '') ne '' ? $settings->{'worth'} : 0) * ($markup || 1);
			}
			push @{$items}, {
				app => $app,
				settings => $settings,
				type => $type,
				subcategory => $settings->{'subcategory'} || '',
				price => eval { &subs::numeric_formatter($price) } || $price,
				name => _guide_store_name($app),
			};
		}
	}
	$limit = 30 unless defined $limit && $limit >= 1;
	my @out = sort { lc($a->{'app'} // '') cmp lc($b->{'app'} // '') } grep { ref $_ eq 'HASH' && length($_->{'app'} // '') } @{$items};
	@out = @out[0 .. $limit - 1] if @out > $limit;
	foreach my $item (@out) {
		$item->{'name'} = _guide_store_name($item->{'app'})
			unless length($item->{'name'} // '');
		$item->{'type'} ||= 'product';
	}
	return \@out;
}

# One catalogue item's settled match for spoken words: exact first, then a
# unique substring; undef when the words do not settle on one item.
sub _guide_store_match_one {
	my ($words) = @_;
	my $items = _guide_store_find_items($words, 30);
	return undef unless @{$items};
	my $key = lc(_guide_store_clean($words));
	my $slug = eval { &subs::unformat_name($key) } || '';
	my @exact = grep { lc($_->{'app'} // '') eq $slug || lc($_->{'name'} // '') eq $key } @{$items};
	return $exact[0] if @exact == 1;
	return $items->[0] if @exact > 1 && 0;
	return undef if @exact;
	return $items->[0] if @{$items} == 1;
	return undef;
}

sub _guide_store_item_text {
	my ($item) = @_;
	my $text = _guide_store_name($item->{'app'});
	my @notes;
	push @notes, $item->{'type'} if length($item->{'type'} // '');
	push @notes, $item->{'subcategory'} if length($item->{'subcategory'} // '');
	my $price = $item->{'price'};
	$text .= ' at ' . _guide_store_money($price)
		if defined $price && $price ne '' && $price =~ /^-?[0-9.]+$/;
	$text .= ' (' . join(', ', @notes) . ')' if @notes;
	return $text;
}

# Completed sales in a window: type=sale appointments, each with its own
# numbers hash (the sales/today route's read).
sub _guide_store_sales {
	my ($begin, $end) = @_;
	my $rows = eval {
		&subs::db_query('select uuid, app, timestamp, data from appointments where type = ? and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? order by cast(timestamp as integer) desc', 'sale', $begin, $end)->hashes;
	} || [];
	my @sales;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $data = eval { decode_json($row->{'data'} || '') } || {};
		$data = {} unless ref $data eq 'HASH';
		my $numbers = ref $data->{'numbers'} eq 'HASH' ? $data->{'numbers'} : {};
		my $register = ref $data->{'register'} eq 'HASH' ? $data->{'register'} : {};
		my $lines = ref $register->{'items'} eq 'ARRAY' ? scalar @{ $register->{'items'} } : 0;
		push @sales, {
			uuid => $row->{'uuid'} // '',
			app => $row->{'app'} // '',
			timestamp => $row->{'timestamp'},
			data => $data,
			 numbers => $numbers,
			register => $register,
			total => ($numbers->{'total'} || 0) + 0,
			items => $lines,
			customer => $register->{'customer'} // $row->{'app'} // '',
			payment => $register->{'payment'} // '',
		};
	}
	return \@sales;
}

sub _guide_store_shift_rows {
	my ($begin, $end, $anchor) = @_;
	my $rows = eval {
		&subs::db_query('select * from store_shift where cast(opened_at as integer) >= ? and cast(opened_at as integer) < ? order by cast(opened_at as integer)', $begin, $end)->hashes;
	} || [];
	# A shift still open belongs to the window that contains the asked
	# moment (the shifts-today route's "still open from before"), never to
	# a finished period that merely precedes it.
	if (defined $anchor && $anchor >= $begin && $anchor < $end) {
		my $open = eval {
			&subs::db_query("select * from store_shift where status = 'open' and cast(opened_at as integer) < ? order by cast(opened_at as integer)", $begin)->hashes;
		} || [];
		my %seen = map { $_->{'uuid'} => 1 } grep { ref $_ eq 'HASH' } @{$rows};
		push @{$rows}, grep { ref $_ eq 'HASH' && !$seen{ $_->{'uuid'} }++ } @{$open};
		@{$rows} = sort { ($a->{'opened_at'} || 0) <=> ($b->{'opened_at'} || 0) } @{$rows};
	}
	return [ grep { ref $_ eq 'HASH' } @{$rows} ];
}

sub _guide_store_customers_search {
	my ($words, $limit) = @_;
	$words = _guide_store_clean($words);
	return [] if length $words < 2;
	my $search = eval { &subs::unformat_name($words) } || $words;
	$limit = 20 unless defined $limit && $limit >= 1;
	my $rows = eval {
		&subs::db_query("select distinct app, value from settings where setting = 'uuid' and app like ? and app <> 'me' order by app limit ?", '%' . $search . '%', $limit + 0)->hashes;
	} || [];
	my (%seen, @out);
	foreach my $row (@{$rows}) {
		my $app = $row->{'app'} // '';
		my $cx = $row->{'value'} // '';
		next unless length $app && length $cx && !$seen{$app}++;
		push @out, { cx => $cx, app => $app, name => _guide_store_name($app) };
	}
	return \@out;
}

sub _guide_store_customer_app {
	my ($words, $cx) = @_;
	if (defined $cx && length $cx) {
		my $row = eval { &subs::db_select('settings', undef, { setting => 'uuid', value => $cx })->hashes->[0] };
		return ($row->{'app'}, $row) if $row && length($row->{'app'} // '');
		return (undef, undef);
	}
	my $hits = _guide_store_customers_search($words, 5);
	return ($hits->[0]->{'app'}, $hits->[0]) if @{$hits} == 1;
	# An exact app name in the words settles even when a substring search
	# found neighbours.
	if (@{$hits}) {
		my $slug = eval { &subs::unformat_name($words) } || '';
		my ($exact) = grep { lc($_->{'app'}) eq lc $slug } @{$hits};
		return ($exact->{'app'}, $exact) if $exact;
	}
	return (undef, undef);
}

# A customer's journal figures, the customer register route's own sums:
# invoice/sale documents, superseded ones excluded, totals out of each
# document's numbers hash.
sub _guide_store_customer_figures {
	my ($app) = @_;
	my $rows = eval { &subs::db_select('appointments', undef, { app => $app })->hashes } || [];
	my ($count, $total, $paid, $balance) = (0, 0, 0, 0);
	my @docs;
	foreach my $r (@{$rows}) {
		next unless ($r->{'type'} // '') eq 'invoice' || ($r->{'type'} // '') eq 'sale';
		next if ($r->{'status'} // '') eq 'superseded';
		my $d = eval { decode_json($r->{'data'} || '') } || {};
		my $n = ref $d->{'numbers'} eq 'HASH' ? $d->{'numbers'} : {};
		my $t = (defined $n->{'total'} && $n->{'total'} ne '') ? $n->{'total'} + 0 : 0;
		my $b = (defined $n->{'balance'} && $n->{'balance'} ne '') ? $n->{'balance'} + 0 : $t;
		$b = 0 if ($r->{'type'} // '') eq 'sale';
		$count++;
		$total += $t;
		$balance += $b;
		$paid += $t - $b;
		push @docs, { type => $r->{'type'}, timestamp => $r->{'timestamp'}, total => $t, balance => $b, id => $d->{'id'} // '', uuid => $r->{'uuid'} // '' };
	}
	@docs = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @docs;
	return { count => $count, total => $total, paid => $paid, balance => $balance, docs => \@docs };
}

sub _guide_store_quote_rows {
	my ($begin, $end) = @_;
	$begin = 0 unless defined $begin;
	$end = &subs::rightNow() unless defined $end;
	my $rows = eval {
		&subs::db_query("select uuid, app, timestamp, status, data from appointments where type = 'quote' and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? order by cast(timestamp as integer) desc", $begin, $end)->hashes;
	} || [];
	my @out;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $d = eval { decode_json($row->{'data'} || '') } || {};
		$d = {} unless ref $d eq 'HASH';
		my $n = ref $d->{'numbers'} eq 'HASH' ? $d->{'numbers'} : {};
		push @out, {
			uuid => $row->{'uuid'} // '',
			app => $row->{'app'} // '',
			timestamp => $row->{'timestamp'},
			status => $row->{'status'} // '',
			data => $d,
			id => $d->{'id'} // '',
			total => (defined $n->{'total'} && $n->{'total'} ne '') ? $n->{'total'} + 0 : undef,
		};
	}
	return \@out;
}

sub _guide_store_quote_text {
	my ($q) = @_;
	my $text = _guide_accounting_when($q->{'timestamp'});
	$text .= ' quote ' . $q->{'id'} if length($q->{'id'} // '');
	$text .= ' for ' . _guide_store_name($q->{'app'}) if length($q->{'app'} // '');
	$text .= ' totalling ' . _guide_store_money($q->{'total'}) if defined $q->{'total'};
	my $lines = ref $q->{'data'}->{'lines'} eq 'ARRAY' ? scalar @{ $q->{'data'}->{'lines'} } : 0;
	$text .= ', ' . $lines . ' line' . ($lines == 1 ? '' : 's') if $lines;
	return $text;
}

# Plan one clear till command, or undef. The item must settle on one
# catalogue row (or carry a spoken price) so a ring never lands at a
# guessed price, and a sale completion names its payment only when spoken.
# This parse never writes: callers stage it through the store app actions.
sub _guide_store_command_parse {
	my ($text) = @_;
	return undef unless defined $text && length "$text";
	my $flat = lc "$text";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/[.!]+$//;
	return undef unless length $flat;
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|show|read|find|search)\b/;

	my %wordnum = (one => 1, two => 2, three => 3, four => 4, five => 5, six => 6, seven => 7, eight => 8, nine => 9, ten => 10);
	my $speak_num = sub {
		my ($w) = @_;
		return $w + 0 if defined $w && $w =~ /^[0-9]+$/;
		return $wordnum{$w} if defined $wordnum{$w};
		return undef;
	};

	# Complete the sale.
	if ($flat =~ /^(?:please\s+)?(?:complete|finish|close out|checkout|check out|ring up|settle)\s+(?:the\s+|my\s+)?(?:sale|order|till|bill)\b/
		|| $flat eq 'checkout' || $flat eq 'check out') {
		my %params;
		my @payments;
		push @payments, 'cash' if $flat =~ /\bcash\b/;
		push @payments, 'credit' if $flat =~ /\b(?:credit|card)\b/;
		push @payments, 'interac' if $flat =~ /\binterac\b/;
		push @payments, 'bitcoin' if $flat =~ /\bbitcoin\b/;
		push @payments, 'cheque' if $flat =~ /\b(?:cheque|check)\b/;
		return undef if @payments > 1;
		$params{'payment'} = $payments[0] if @payments;
		if ($flat =~ /\b\$?\s*([0-9]+(?:\.[0-9]{1,2})?)\s*(?:dollars?)?\s+(?:cash|received|handed over|paid|tendered)\b/
			|| $flat =~ /\b(?:received|tendered|handed over|paid)\s+\$?\s*([0-9]+(?:\.[0-9]{1,2})?)/
			|| $flat =~ /\b(?:cash|credit|card|interac|bitcoin|cheque|check)\s+\$?\s*([0-9]+(?:\.[0-9]{1,2})?)\b/) {
			$params{'received'} = $1;
			$params{'payment'} = 'cash' unless exists $params{'payment'};
		}
		return { do => 'sale', params => \%params, label => 'complete the sale' };
	}

	# Ring an item onto the open order.
	my $rest;
	if ($flat =~ /^(?:please\s+)?(?:ring up|ring|sell|add)\s+(.+)$/) {
		$rest = $1;
	}
	elsif ($flat =~ /^(?:please\s+)?put\s+(.+?)\s+(?:on|onto)\s+(?:the\s+)?(?:open\s+)?(?:order|till|register)\b/) {
		$rest = $1;
	}
	return undef unless defined $rest && length $rest;
	return undef if $rest =~ /\b(?:shopping\s+)?list\b/;
	$rest =~ s/^\s+|\s+$//g;
	$rest =~ s/\s+(?:to|on|onto)\s+(?:the\s+|my\s+)?(?:open\s+)?(?:order|till|register)(?:\s+.*)?$//;
	$rest =~ s/^\s+|\s+$//g;
	$rest =~ s/^(?:the|my|our|a|an|some)\s+//;

	my $quantity;
	if ($rest =~ /^(one|two|three|four|five|six|seven|eight|nine|ten|[0-9]+)\s+(.+)$/) {
		$quantity = $speak_num->($1);
		$rest = $2;
	}
	elsif ($rest =~ /^(.+?)\s+(?:x|times)\s*(one|two|three|four|five|six|seven|eight|nine|ten|[0-9]+)$/) {
		$rest = $1;
		$quantity = $speak_num->($2);
	}
	elsif ($rest =~ /\btwice\b/) {
		$quantity = 2;
		$rest =~ s/\s*\btwice\b//;
	}
	my $price;
	if ($rest =~ /\bfor\s+\$?\s*([0-9]+(?:\.[0-9]{1,2})?)\s*(?:dollars?|each)?\s*$/) {
		$price = $1;
		$rest =~ s/\s*\bfor\s+\$?\s*[0-9]+(?:\.[0-9]{1,2})?\s*(?:dollars?|each)?\s*$//;
	}
	$rest =~ s/\s+/ /g;
	$rest =~ s/^\s+|\s+$//g;
	$rest =~ s/^(?:the|my|our|a|an|some)\s+//;
	return undef unless length $rest;
	return undef if $rest =~ /^(?:it|them|that|this|these|those)\b/;
	# A trailing plural s on a one-word item ("two coffees") is tried as
	# spoken first through the match, which slugs to the catalogue name.
	my $hit = _guide_store_match_one($rest);
	if (!$hit && $rest =~ /s$/ && $rest !~ /ss$/) {
		$hit = _guide_store_match_one(substr($rest, 0, -1));
	}
	return undef unless $hit || (defined $price && $price > 0);
	my %params = (name => $hit ? _guide_store_name($hit->{'app'}) : $rest);
	if ($hit) {
		$params{'item'} = $hit->{'app'};
		$params{'price'} = _guide_store_money_plain($hit->{'price'})
			if defined $hit->{'price'} && $hit->{'price'} ne '';
		if (defined $hit->{'settings'}->{'tax_codes'} && length $hit->{'settings'}->{'tax_codes'}) {
			$params{'tax_codes'} = $hit->{'settings'}->{'tax_codes'};
		}
	}
	$params{'price'} = $price if defined $price;
	$params{'quantity'} = $quantity if defined $quantity && $quantity >= 1;
	return { do => 'sell', params => \%params, label => 'ring up ' . $params{'name'} };
}

sub _guide_store_money_plain {
	my ($value) = @_;
	return sprintf('%.2f', ($value || 0) + 0);
}

# Answer one store question. $args: mode (open, find, item, sales,
# breakdown, shifts, shift, customers, customer, quotes, quote,
# categories, floor, printers, counts), item, search, q, order, customer,
# cx, uuid, period, group, type, category, count, timestamp. Returns
# {ok, speech} or {ok => 0, error}.
sub guide_store_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = \&_guide_store_clean;
	my $anchor = _guide_accounting_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'open' unless length $mode;
	$mode = 'open' if $mode eq 'orders' || $mode eq 'order';
	$mode = 'find' if $mode eq 'items' || $mode eq 'search' || $mode eq 'find_items' || $mode eq 'catalogue' || $mode eq 'catalog';
	$mode = 'sales' if $mode eq 'sales_today' || $mode eq 'till' || $mode eq 'today';
	$mode = 'customers' if $mode eq 'customer_search' || $mode eq 'search_customers';
	$mode = 'customer' if $mode eq 'customer_list' || $mode eq 'customer_load' || $mode eq 'customer_register' || $mode eq 'register';
	$mode = 'quote' if $mode eq 'quote_load';
	$mode = 'quotes' if $mode eq 'quote_list';
	$mode = 'floor' if $mode eq 'seats' || $mode eq 'seat' || $mode eq 'floorplan';
	$mode = 'printers' if $mode eq 'printer';
	my %known = map { $_ => 1 } qw(open find item sales breakdown shifts shift customers customer quotes quote categories floor printers counts);
	return { ok => 0, error => 'I could not read that store question.' } unless $known{$mode};

	my $count = _guide_accounting_num($args->{'count'});
	$count = 10 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;

	my $period_words = $clean->($args->{'period'});

	if ($mode eq 'printers') {
		my $printers = eval { &subs::cups_printers() } || [];
		$printers = [] unless ref $printers eq 'ARRAY';
		my $default = eval { &subs::printer_default_get() } || '';
		return { ok => 1, speech => 'No printers are set up for store printing.' } unless @{$printers};
		my @names = map { ref $_ eq 'HASH' ? ($_->{'name'} // $_->{'printer'} // $_->{'id'} // '') : "$_" } @{$printers};
		@names = grep { length } @names;
		my $speech = 'Store printers: ' . join(', ', @names);
		$speech .= '; default is ' . $default if length $default;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'categories') {
		my $rows = eval {
			&subs::db_query("select value, count(distinct app) as n from settings where setting in ('pos','mab') and value <> '' group by value")->hashes;
		} || [];
		my %known_type = map { $_ => 1 } @{ _guide_store_types() };
		my @cats = grep { $known_type{ $_->{'value'} // '' } } @{$rows};
		@cats = @{$rows} unless @cats;
		return { ok => 1, speech => 'No store categories are set up yet.' } unless @cats;
		@cats = sort { lc($a->{'value'}) cmp lc($b->{'value'}) } @cats;
		return { ok => 1, speech => 'Categories: ' . join(', ', map { $_->{'value'} . ' (' . ($_->{'n'} || 0) . ')' } @cats) . '.' };
	}

	if ($mode eq 'floor') {
		my $plan = eval { &subs::store_floorplan() } || {};
		my $seats = ref $plan->{'seats'} eq 'ARRAY' ? $plan->{'seats'} : [];
		my $orders = _guide_store_orders();
		my %taken = map { ($_->{'seat'} // '') => 1 } grep { length($_->{'seat'} // '') } @{$orders};
		my @spoken;
		foreach my $seat (@{$seats}) {
			next unless ref $seat eq 'HASH';
			my $name = $seat->{'name'} // $seat->{'id'} // 'seat';
			push @spoken, $name . ($taken{ $seat->{'id'} // '' } ? ' (taken)' : '');
		}
		my $head = 'The floor';
		$head .= ' (' . $plan->{'name'} . ')' if length($plan->{'name'} // '');
		return { ok => 1, speech => $head . ' has no seats placed.' } unless @spoken;
		my $free = grep { $_ !~ /\(taken\)$/ } @spoken;
		return { ok => 1, speech => $head . ': ' . join(', ', @spoken) . '; ' . $free . ' free of ' . scalar(@spoken) . '.' };
	}

	if ($mode eq 'find' || $mode eq 'item') {
		my $words = $clean->($args->{'item'});
		$words = $clean->($args->{'search'} // $args->{'q'}) unless length $words;
		my $type = lc($clean->($args->{'type'} // $args->{'category'}));
		if ($mode eq 'find' && !length $words && length $type) {
			$words = $type;
		}
		return { ok => 0, error => 'Name the item to look for in the store.' } unless length $words;
		my $items = _guide_store_find_items($words, 30);
		if (length $type) {
			my $slug = eval { &subs::unformat_name($type) } || $type;
			my @typed = grep { lc($_->{'type'} // '') eq lc $slug } @{$items};
			$items = \@typed if @typed || $mode eq 'find';
		}
		if ($mode eq 'item') {
			my $hit = _guide_store_match_one($words);
			return { ok => 1, speech => ucfirst(_guide_store_name(eval { &subs::unformat_name($words) } || $words)) . ' is not in the store catalogue.' }
				unless $hit;
			return { ok => 1, speech => ucfirst(_guide_store_item_text($hit)) . '.' };
		}
		return { ok => 1, speech => 'Nothing in the store matches ' . $words . '.' } unless @{$items};
		my $shown = @{$items} < $count ? scalar @{$items} : $count;
		my $speech = 'In the store: ' . join('; ', map { _guide_store_item_text($items->[$_]) } 0 .. $shown - 1);
		$speech .= '; and ' . (@{$items} - $shown) . ' more' if @{$items} > $shown;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'open') {
		my $orders = _guide_store_orders();
		return { ok => 1, speech => 'No orders are open on the register.' } unless @{$orders};
		my $want = lc($clean->($args->{'order'}));
		my @view = @{$orders};
		if (length $want) {
			my $slug = eval { &subs::unformat_name($want) } || '';
			@view = grep {
				lc($_->{'id'} // '') eq $want
					|| lc($_->{'label'} // '') eq $want
					|| lc(($_->{'customer'} || {})->{'name'} // '') eq $want
					|| lc(($_->{'customer'} || {})->{'app'} // '') eq lc $slug
					|| lc($_->{'seat'} // '') eq $want
			} @view;
			return { ok => 1, speech => 'No open order matches that.' } unless @view;
		}
		my @spoken;
		my $total_all = 0;
		foreach my $order (@view) {
			my $totals = _guide_store_totals($order->{'items'} || []);
			$total_all += ($totals->{'total'} || 0) + 0;
			push @spoken, _guide_store_order_text($order, $totals);
		}
		my $shown = @view < $count ? scalar @view : $count;
		my $speech = scalar(@view) . ' open order' . (@view == 1 ? '' : 's') . ' totalling ' . _guide_store_money($total_all) . ': '
			. join('; ', @spoken[0 .. $shown - 1]);
		$speech .= '; and ' . (@view - $shown) . ' more' if @view > $shown;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'sales' || $mode eq 'breakdown') {
		my $period = length $period_words ? $period_words : 'today';
		my $w = _guide_accounting_period($period, $anchor);
		my ($begin, $end, $label) = @{$w};
		my $sales = _guide_store_sales($begin, $end);
		my $customer = $clean->($args->{'customer'});
		if (length $customer) {
			my $slug = eval { &subs::unformat_name($customer) } || $customer;
			$sales = [ grep { lc($_->{'app'} // '') eq lc $slug || lc(_guide_store_name($_->{'customer'} // '')) eq lc($customer) } @{$sales} ];
		}
		my $total = 0;
		my $items = 0;
		$total += $_->{'total'} + 0 foreach @{$sales};
		$items += $_->{'items'} + 0 foreach @{$sales};
		my $where = (lcfirst $label);
		if (!@{$sales}) {
			return { ok => 1, speech => length $customer
				? 'The till has sold nothing to that customer ' . $where . '.'
				: 'The till has not sold anything ' . $where . '.' };
		}
		if ($mode eq 'breakdown') {
			my $group = lc($clean->($args->{'group'}));
			$group = 'item' unless $group =~ /^(?:item|customer|payment)$/;
			my %by;
			foreach my $sale (@{$sales}) {
				if ($group eq 'item') {
					my $lines = ref $sale->{'register'}->{'items'} eq 'ARRAY' ? $sale->{'register'}->{'items'} : [];
					foreach my $line (@{$lines}) {
						my $key = $line->{'name'} // _guide_store_name($line->{'item'} // 'item');
						my $amt = (($line->{'price'} || 0) + 0) * (($line->{'quantity'} || 1) + 0);
						$by{$key} += $amt;
					}
				}
				elsif ($group eq 'customer') {
					my $key = length($sale->{'customer'} // '') && $sale->{'customer'} ne 'Customer'
						? _guide_store_name($sale->{'customer'}) : _guide_store_name($sale->{'app'} // 'walk-in');
					$by{$key} += $sale->{'total'};
				}
				else {
					my $key = length($sale->{'payment'} // '') ? $sale->{'payment'} : 'unknown';
					$by{$key} += $sale->{'total'};
				}
			}
			my @rows = sort { $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] } map { [$_, $by{$_}] } keys %by;
			return { ok => 1, speech => 'No sale lines to break down ' . $where . '.' } unless @rows;
			my $speech = 'Sales by ' . $group . ' ' . $where . ': '
				. join(', ', map { $_->[0] . ' ' . _guide_store_money($_->[1]) } @rows[0 .. (@rows < $count ? $#rows : $count - 1)]);
			$speech .= '; and ' . (@rows - $count) . ' more' if @rows > $count;
			return { ok => 1, speech => $speech . '.' };
		}
		my $speech = scalar(@{$sales}) . ' sale' . (@{$sales} == 1 ? '' : 's') . ' ' . $where
			. ' for ' . _guide_store_money($total) . ' (' . $items . ' item' . ($items == 1 ? '' : 's') . ').';
		if ($count >= 1 && @{$sales}) {
			my @spoken;
			foreach my $sale (@{$sales}[0 .. (@{$sales} < $count ? $#{$sales} : $count - 1)]) {
				push @spoken, _guide_accounting_when($sale->{'timestamp'}) . ' ' . _guide_store_money($sale->{'total'})
					. ' (' . $sale->{'items'} . ' items)';
			}
			$speech .= ' Newest: ' . join('; ', @spoken) . '.';
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'shifts') {
		my $period = length $period_words ? $period_words : 'today';
		my $w = _guide_accounting_period($period, $anchor);
		my $rows = _guide_store_shift_rows($w->[0], $w->[1], $anchor);
		return { ok => 1, speech => 'No one has opened a till ' . (lcfirst $w->[2]) . '.' } unless @{$rows};
		my (%seen, @people);
		foreach my $row (@{$rows}) {
			my $name = length($row->{'associate'} // '') ? $row->{'associate'} : 'Someone';
			my $key = length($row->{'associate_uuid'} // '') ? $row->{'associate_uuid'} : lc $name;
			next if $seen{$key}++;
			push @people, $name . (($row->{'status'} // '') eq 'open' ? ' (open)' : ' (closed)');
		}
		my $open = grep { / \(open\)$/ } @people;
		return { ok => 1, speech => scalar(@people) . (@people == 1 ? ' person' : ' people') . ' on the till ' . (lcfirst $w->[2]) . ', ' . $open . ' open: ' . join(', ', @people) . '.' };
	}

	if ($mode eq 'shift') {
		my $current = eval { &subs::shift_current(&subs::device_setter()) };
		my $report = $current ? eval { &subs::shift_report($current) } : undef;
		if ($report && ref $report eq 'HASH') {
			my $speech = 'The open till is ' . (length($report->{'associate'} // '') ? $report->{'associate'} : 'unassigned')
				. ' since ' . _guide_accounting_when($report->{'opened_at'})
				. ': float ' . _guide_store_money($report->{'float'})
				. ', cash sales ' . _guide_store_money($report->{'cash_sales'})
				. ', expected ' . _guide_store_money($report->{'expected'});
			$speech .= ', refunds ' . _guide_store_money($report->{'refunds'}) if ($report->{'refunds'} || 0) != 0;
			my $nsales = $report->{'sales'} || 0;
			$speech .= '; ' . $nsales . ' sale' . ($nsales == 1 ? '' : 's') . ' on this shift.';
			return { ok => 1, speech => $speech };
		}
		# No current shift on this device: say who is working, from the rows.
		return guide_store_answer({ %{$args}, mode => 'shifts' });
	}

	if ($mode eq 'customers') {
		my $words = $clean->($args->{'customer'});
		$words = $clean->($args->{'search'} // $args->{'q'} // $args->{'item'}) unless length $words;
		return { ok => 0, error => 'Name the customer to search for.' } unless length $words;
		my $hits = _guide_store_customers_search($words, 20);
		return { ok => 1, speech => 'No customer matches ' . $words . '.' } unless @{$hits};
		my @spoken = map { $_->{'name'} } @{$hits}[0 .. (@{$hits} < $count ? $#{$hits} : $count - 1)];
		my $speech = scalar(@{$hits}) . ' customer' . (@{$hits} == 1 ? '' : 's') . ' matching ' . $words . ': ' . join(', ', @spoken);
		$speech .= '; and ' . (@{$hits} - $count) . ' more' if @{$hits} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'customer') {
		my $words = $clean->($args->{'customer'});
		$words = $clean->($args->{'search'} // $args->{'q'} // $args->{'item'}) unless length $words;
		my $cx = $clean->($args->{'cx'} // $args->{'uuid'});
		return { ok => 0, error => 'Name the customer to read.' } unless length $words || length $cx;
		my ($app) = _guide_store_customer_app($words, length $cx ? $cx : undef);
		return { ok => 1, speech => 'No customer matches that.' } unless defined $app && length $app;
		my $fig = _guide_store_customer_figures($app);
		my $name = _guide_store_name($app);
		my $speech = ucfirst($name) . ': ' . $fig->{'count'} . ' document' . ($fig->{'count'} == 1 ? '' : 's')
			. ' totalling ' . _guide_store_money($fig->{'total'})
			. ', paid ' . _guide_store_money($fig->{'paid'})
			. ', balance ' . _guide_store_money($fig->{'balance'}) . '.';
		if (@{$fig->{'docs'}}) {
			my @spoken = map {
				$_->{'type'} . (length($_->{'id'} // '') ? ' ' . $_->{'id'} : '')
					. ' ' . _guide_accounting_when($_->{'timestamp'})
					. ' ' . _guide_store_money($_->{'total'})
					. (($_->{'balance'} || 0) != 0 ? ' (balance ' . _guide_store_money($_->{'balance'}) . ')' : '')
			} @{$fig->{'docs'}}[0 .. (@{$fig->{'docs'}} < $count ? $#{$fig->{'docs'}} : $count - 1)];
			$speech .= ' Newest: ' . join('; ', @spoken) . '.';
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'quotes' || $mode eq 'quote') {
		if ($mode eq 'quote') {
			my $uuid = $clean->($args->{'uuid'});
			my $cx = $clean->($args->{'cx'});
			my $words = $clean->($args->{'customer'});
			my $row;
			if (length $uuid) {
				my $found = eval { &subs::db_select('appointments', undef, { uuid => $uuid, type => 'quote' })->hashes } || [];
				$row = $found->[0] if @{$found};
			}
			else {
				my ($app) = _guide_store_customer_app($words, length $cx ? $cx : undef);
				my $period = length $period_words ? $period_words : 'trailing_year';
				my $w = _guide_accounting_period($period, $anchor);
				my $quotes = _guide_store_quote_rows($w->[0], $w->[1]);
				my ($hit) = grep { !defined $app || !length $app || ($_->{'app'} // '') eq $app } @{$quotes};
				if ($hit) {
					$row = eval { &subs::db_select('appointments', undef, { uuid => $hit->{'uuid'} })->hashes->[0] };
				}
			}
			return { ok => 1, speech => 'No quote matches that.' } unless $row;
			my $d = eval { decode_json($row->{'data'} || '') } || {};
			my $n = ref $d->{'numbers'} eq 'HASH' ? $d->{'numbers'} : {};
			my $q = {
				uuid => $row->{'uuid'} // '', app => $row->{'app'} // '',
				timestamp => $row->{'timestamp'}, data => $d,
				id => $d->{'id'} // '',
				total => (defined $n->{'total'} && $n->{'total'} ne '') ? $n->{'total'} + 0 : undef,
			};
			my $speech = ucfirst(_guide_store_quote_text($q)) . '.';
			my $lines = ref $d->{'lines'} eq 'ARRAY' ? $d->{'lines'} : [];
			if (@{$lines}) {
				$speech .= ' Lines: ' . join('; ', map {
					my $ln = $_->{'name'} // $_->{'item'} // 'item';
					(($_->{'quantity'} // '') ne '' ? ($_->{'quantity'} + 0) . ' x ' : '') . $ln
						. ((($_->{'price'} // '') ne '') ? ' at ' . _guide_store_money($_->{'price'}) : '')
				} @{$lines}[0 .. (@{$lines} < $count ? $#{$lines} : $count - 1)]) . '.';
			}
			return { ok => 1, speech => $speech };
		}
		my $words = $clean->($args->{'customer'});
		my $cx = $clean->($args->{'cx'});
		my ($app) = (length $words || length $cx) ? _guide_store_customer_app($words, length $cx ? $cx : undef) : (undef);
		my $period = length $period_words ? $period_words : 'all time';
		my $w = _guide_accounting_period($period, $anchor);
		my $quotes = _guide_store_quote_rows($w->[0], $w->[1]);
		$quotes = [ grep { ($_->{'app'} // '') eq $app } @{$quotes} ]
			if defined $app && length $app;
		return { ok => 1, speech => 'No quotes on file.' } unless @{$quotes};
		my $shown = @{$quotes} < $count ? scalar @{$quotes} : $count;
		my $speech = scalar(@{$quotes}) . ' quote' . (@{$quotes} == 1 ? '' : 's') . ': '
			. join('; ', map { _guide_store_quote_text($quotes->[$_]) } 0 .. $shown - 1);
		$speech .= '; and ' . (@{$quotes} - $shown) . ' more' if @{$quotes} > $shown;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'counts') {
		my $orders = _guide_store_orders();
		my $w = _guide_accounting_period(length $period_words ? $period_words : 'today', $anchor);
		my $sales = _guide_store_sales($w->[0], $w->[1]);
		my $sale_total = 0;
		$sale_total += $_->{'total'} + 0 foreach @{$sales};
		my $shifts = _guide_store_shift_rows($w->[0], $w->[1], $anchor);
		my $open_shifts = grep { ($_->{'status'} // '') eq 'open' } @{$shifts};
		my $order_total = 0;
		foreach my $order (@{$orders}) {
			$order_total += (_guide_store_totals($order->{'items'} || [])->{'total'} || 0) + 0;
		}
		return { ok => 1, speech => scalar(@{$orders}) . ' open order' . (@{$orders} == 1 ? '' : 's') . ' totalling ' . _guide_store_money($order_total)
			. '; ' . scalar(@{$sales}) . ' sale' . (@{$sales} == 1 ? '' : 's') . ' ' . (lcfirst $w->[2]) . ' for ' . _guide_store_money($sale_total)
			. '; ' . $open_shifts . ' till' . ($open_shifts == 1 ? '' : 's') . ' open.' };
	}

	return { ok => 0, error => 'I could not read that store question.' };
}

1;

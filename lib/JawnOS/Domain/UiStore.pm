package subs;

# UiStore: the Store register's protocol screen.
#
# It reads the open orders through the same domain helpers the till's
# /manager/store/register/state route uses, lists them with their totals, and
# opens a new walk-in order through store_register_order_open().  Loaded by
# UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_STORE_VIEW = (scroll => 0, scroll_max => 0);

sub _ui_protocol_store_view {
	return \%UI_PROTOCOL_STORE_VIEW;
}

sub _ui_protocol_store_totals {
	my ($order, $tax_settings) = @_;
	return { total => 0, count => 0 } unless ref $order eq 'HASH';
	my $given = ref $order->{'totals'} eq 'HASH' ? $order->{'totals'}
		: (ref $order->{'_totals'} eq 'HASH' ? $order->{'_totals'} : undef);
	return $given if ref $given eq 'HASH';
	local $@;
	my $totals = eval { &subs::store_register_totals($order->{'items'} || [], $tax_settings || {}) };
	return ref $totals eq 'HASH' ? $totals : { total => 0, count => 0 };
}

sub _ui_protocol_store_source {
	local $@;
	my $tax_settings = eval { &subs::store_tax_settings() } || {};
	my $orders = eval { &subs::store_register_orders() } || [];
	my @out;
	foreach my $order (@{ ref $orders eq 'ARRAY' ? $orders : [] }) {
		next unless ref $order eq 'HASH';
		my %copy = %{$order};
		$copy{'totals'} = _ui_protocol_store_totals(\%copy, $tax_settings);
		push @out, \%copy;
	}
	return {
		ok => 1,
		orders => \@out,
		scroll => int($UI_PROTOCOL_STORE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_store_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;
	my $orders = ref $state->{'orders'} eq 'ARRAY' ? $state->{'orders'} : [];

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Store register'), '#ffffff', 2),
	);
	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 24;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = scalar(@{$orders}) * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$state->{'scroll'} = $scroll;
	$state->{'scroll_max'} = $scroll_max;
	$UI_PROTOCOL_STORE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_STORE_VIEW{'scroll_max'} = $scroll_max;

	my $count_text = sprintf('%d %s', scalar @{$orders},
		scalar(@{$orders}) == 1 ? _ui_protocol_ui('open order') : _ui_protocol_ui('open orders'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		$count_text, '#a0afc3', 1);

	push @items, ui_protocol_list('orders', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!@{$orders}) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No open orders'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#{$orders}) {
			my $order = $orders->[$index];
			next unless ref $order eq 'HASH';
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			my $label = length($order->{'label'} // '')
				? "$order->{'label'}"
				: ((ref $order->{'customer'} eq 'HASH' && length($order->{'customer'}{'name'} // ''))
					? "$order->{'customer'}{'name'}"
					: _ui_protocol_ui('Order'));
			my $totals = _ui_protocol_store_totals($order, $state->{'tax_settings'});
			my $total = ref $totals eq 'HASH' && defined $totals->{'total'} ? 0 + $totals->{'total'} : 0;
			my $items = ref $totals eq 'HASH' && defined $totals->{'count'} ? int($totals->{'count'}) : 0;
			my $line = sprintf('%s  $%.2f  (%d)', $label, $total, $items);
			push @items, ui_protocol_text("order_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('new_order', [ $pad, $button_y, 130, $button_h ],
		_ui_protocol_ui('New order'), '#233044', '#ffffff', 'store.open', radius => 6);
	push @items, ui_protocol_button('refresh', [ $pad + 142, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'store.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_store_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_STORE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_STORE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_STORE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_store_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind) && $value eq 'store.open') {
		local $@;
		my $order = eval { &subs::store_register_order_open({}) };
		return { handled => 1, force => 1, ok => (ref $order eq 'HASH' ? 1 : 0) };
	}
	if (($kind eq 'press' || !length $kind) && $value eq 'store.refresh') {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'orders') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_store_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'orders') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_store_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'store',
	title => 'Store register',
	source => sub { return _ui_protocol_store_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_store_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_store_action($message);
	},
);

1;

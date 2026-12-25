package subs;

# UiEmbedded: the Embedded / IoT radios app's protocol screen.
#
# Read-only list of the BLE devices the house has sighted and still holds in
# its presence window, through subs::ble_device_listing() (the same fleet
# listing the Embedded app falls back to for a headless hub). Re-reads on
# Refresh. Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_EMBEDDED_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_embedded_view {
	return \%UI_PROTOCOL_EMBEDDED_VIEW;
}

sub _ui_protocol_embedded_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_embedded_source {
	local $@;
	my $devices = eval { &subs::ble_device_listing() };
	$devices = [] unless ref $devices eq 'ARRAY';
	return {
		ok => 1,
		devices => $devices,
		scroll => int($UI_PROTOCOL_EMBEDDED_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_embedded_line {
	my ($device) = @_;
	return '' unless ref $device eq 'HASH';
	my $name = _ui_protocol_embedded_clean($device->{'name'});
	my $hostname = _ui_protocol_embedded_clean($device->{'hostname'});
	my $id = _ui_protocol_embedded_clean($device->{'id'});
	$name = length $name ? $name : (length $hostname ? $hostname : $id);
	return '' unless length $name;
	my $line = $name;
	if (length $hostname && $hostname ne $name) {
		$line .= ' (' . $hostname . ')';
	}
	my $seen = _ui_protocol_embedded_clean($device->{'seen_display'});
	my $distance = $device->{'distance_m'};
	if (length $seen) {
		$line .= ' - ' . $seen;
	}
	elsif (defined $distance && !ref $distance && $distance =~ /^\d+(?:\.\d+)?$/) {
		$line .= sprintf(' - %.0f m', $distance);
	}
	return $line;
}

sub _ui_protocol_embedded_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $devices = ref $state->{'devices'} eq 'ARRAY' ? $state->{'devices'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$devices};
	my $count = scalar @rows;
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Embedded'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No embedded devices')
		: $count == 1 ? _ui_protocol_ui('1 device')
		: sprintf('%d %s', $count, _ui_protocol_ui('devices'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 30;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = $count * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_EMBEDDED_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_EMBEDDED_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('devices', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No embedded devices'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("device_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_embedded_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'embedded.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_embedded_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_EMBEDDED_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_EMBEDDED_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_EMBEDDED_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_embedded_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'embedded.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'devices') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_embedded_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'devices') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_embedded_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'embedded',
	title => 'Embedded',
	source => sub { return _ui_protocol_embedded_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_embedded_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_embedded_action($message);
	},
);

1;

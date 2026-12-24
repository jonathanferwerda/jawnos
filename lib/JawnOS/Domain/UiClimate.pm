package subs;

# UiClimate: the house room-climate protocol screen.
#
# It reads the room_climate document (the phone-written room temperatures and
# humidities) and the configured phone room, lists each room and re-reads on
# Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_CLIMATE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_climate_view {
	return \%UI_PROTOCOL_CLIMATE_VIEW;
}

sub _ui_protocol_climate_label {
	my ($key) = @_;
	$key = '' unless defined $key;
	my $label = join(' ', split /_+/, $key);
	$label =~ s/^\s+|\s+$//g;
	return length $label ? ucfirst $label : '';
}

sub _ui_protocol_climate_source {
	local $@;
	my $doc = eval { &subs::_errand_state_read('room_climate') };
	$doc = ref $doc eq 'HASH' ? $doc : {};
	my $rooms = ref $doc->{'rooms'} eq 'HASH' ? $doc->{'rooms'} : {};
	my $configured = eval { &subs::sensor_house_room_read() };
	$configured = (defined $configured && !ref $configured) ? "$configured" : '';
	my @rows;
	foreach my $key (sort keys %{$rooms}) {
		my $row = $rooms->{$key};
		next unless ref $row eq 'HASH';
		push @rows, {
			key => "$key",
			label => _ui_protocol_climate_label($key),
			temperature => defined $row->{'temperature'} ? $row->{'temperature'} + 0 : undef,
			humidity => defined $row->{'humidity'} ? $row->{'humidity'} + 0 : undef,
			unit => defined $row->{'unit'} && length "$row->{'unit'}" ? "$row->{'unit'}" : 'C',
		};
	}
	return {
		rooms => \@rows,
		configured => $configured,
		scroll => int($UI_PROTOCOL_CLIMATE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_climate_line {
	my ($room) = @_;
	return '' unless ref $room eq 'HASH';
	my $label = defined $room->{'label'} && length "$room->{'label'}"
		? "$room->{'label'}" : (defined $room->{'key'} ? "$room->{'key'}" : '');
	my @parts;
	if (defined $room->{'temperature'}) {
		my $unit = defined $room->{'unit'} ? "$room->{'unit'}" : 'C';
		push @parts, sprintf('%.1f %s', $room->{'temperature'}, $unit);
	}
	if (defined $room->{'humidity'}) {
		push @parts, sprintf('%d%% %s', int($room->{'humidity'} + 0.5), _ui_protocol_ui('humidity'));
	}
	return length $label ? (@parts ? sprintf('%s - %s', $label, join(', ', @parts)) : $label)
		: join(', ', @parts);
}

sub _ui_protocol_climate_screen {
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

	my $rooms = ref $state->{'rooms'} eq 'ARRAY' ? $state->{'rooms'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$rooms};
	my $count = scalar @rows;

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Climate'), '#ffffff', 2),
	);
	my $configured = defined $state->{'configured'} ? "$state->{'configured'}" : '';
	my $count_text = !$count ? _ui_protocol_ui('No room readings')
		: $count == 1 ? _ui_protocol_ui('1 room')
		: sprintf('%d %s', $count, _ui_protocol_ui('rooms'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		$count_text, '#a0afc3', 1);
	if (length $configured) {
		push @items, ui_protocol_text('configured', [ $pad, $pad + 30, $text_w, 7 ],
			ui_protocol_fit_text(sprintf('%s: %s', _ui_protocol_ui('Phone room'),
				_ui_protocol_climate_label($configured)), $text_w, 1),
			'#8c96a5', 1);
	}

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + (length $configured ? 42 : 32);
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
	$UI_PROTOCOL_CLIMATE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_CLIMATE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('rooms', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No room readings'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $index = 0;
		for my $room (@rows) {
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("room_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_climate_line($room), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
			$index++;
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'climate.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_climate_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_CLIMATE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_CLIMATE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_CLIMATE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_climate_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'climate.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'rooms') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_climate_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'rooms') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_climate_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'climate',
	title => 'Climate',
	source => sub { return _ui_protocol_climate_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_climate_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_climate_action($message);
	},
);

1;

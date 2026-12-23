package subs;

# UiWeather: the Weather app's protocol screen.
#
# The state is the house's own weather reading for the home place (the same
# cached forecast the Weather window and the Guide read): current temperature,
# condition and the first daily forecasts.  A refresh asks weather_fetch for a
# fresh reading; the poll only reads the cache.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

sub _ui_protocol_weather_number {
	my ($value) = @_;
	return undef unless defined $value && $value =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

sub _ui_protocol_weather_temp {
	my ($value) = @_;
	my $number = _ui_protocol_weather_number($value);
	return '--' unless defined $number;
	return sprintf('%d', $number >= 0 ? int($number + 0.5) : -int(-$number + 0.5));
}

sub _ui_protocol_weather_place {
	my $place = eval { &subs::weather_home_place() };
	return undef unless ref $place eq 'HASH';
	my $lat = _ui_protocol_weather_number($place->{'lat'});
	my $lon = _ui_protocol_weather_number($place->{'lon'});
	return undef unless defined $lat && defined $lon;
	return {
		lat => $lat,
		lon => $lon,
		label => (defined $place->{'name'} && length $place->{'name'})
			? $place->{'name'}
			: ((defined $place->{'label'} && length $place->{'label'}) ? $place->{'label'} : _ui_protocol_ui('Home')),
		uuid => ($place->{'uuid'} // ''),
	};
}

sub _ui_protocol_weather_source {
	local $@;
	my $place = _ui_protocol_weather_place();
	unless ($place) {
		return {
			error => _ui_protocol_ui('No weather place is set'),
			location => _ui_protocol_ui('Weather'),
		};
	}
	my $kept;
	if (length $place->{'uuid'}) {
		$kept = eval { &subs::weather_last_data_get('loc:' . $place->{'uuid'}) };
	}
	unless (ref $kept eq 'HASH' && !$kept->{'error'}) {
		$kept = eval { &subs::weather_fetch($place->{'lat'}, $place->{'lon'}, { cached_only => 1 }) };
	}
	if (ref $kept eq 'HASH' && !$kept->{'error'}) {
		$kept->{'location'} = $place->{'label'} unless length($kept->{'location'} // '');
		return $kept;
	}
	return {
		error => _ui_protocol_ui('No weather reading yet'),
		location => $place->{'label'},
	};
}

sub _ui_protocol_weather_screen {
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

	my $location = length($state->{'location'} // '')
		? "$state->{'location'}"
		: _ui_protocol_ui('Weather');
	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
	);
	my $title_scale = int($w / 320);
	$title_scale = 1 if $title_scale < 1;
	$title_scale = 3 if $title_scale > 3;
	if ($title_scale > 1 && ui_protocol_text_size($location, $title_scale)->[0] > $text_w) {
		$title_scale = 1;
	}
	my $title_size = ui_protocol_text_size($location, $title_scale);
	my $y = $pad;
	push @items, ui_protocol_text('location', [ $pad, $y, $text_w, $title_size->[1] ],
		ui_protocol_fit_text($location, $text_w, $title_scale), '#ffffff', $title_scale);
	$y += $title_size->[1] + 10;

	my $current = ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {};
	my $daily = ref $state->{'daily'} eq 'ARRAY' ? $state->{'daily'} : [];
	my $error = defined $state->{'error'} ? "$state->{'error'}" : '';
	if (!length($error) && !%{$current}) {
		$error = _ui_protocol_ui('No weather reading yet');
	}
	if (length($error)) {
		push @items, ui_protocol_text('error', [ $pad, $y, $text_w, 14 ],
			ui_protocol_fit_text($error, $text_w, 2), '#dc8c50', 2);
	}
	else {
		my $temp = _ui_protocol_weather_temp($current->{'temperature'});
		my $unit = $current->{'temperature_unit'} || 'C';
		$unit = 'C' unless $unit eq 'F' || $unit eq 'C';
		my $temp_text = $temp eq '--' ? '--' : "$temp $unit";
		my $temp_scale = int($w / 160);
		$temp_scale = 2 if $temp_scale < 2;
		$temp_scale = 5 if $temp_scale > 5;
		my $temp_size = ui_protocol_text_size($temp_text, $temp_scale);
		push @items, ui_protocol_text('temperature',
			[ $pad, $y, $text_w, $temp_size->[1] ],
			ui_protocol_fit_text($temp_text, $text_w, $temp_scale), '#ffffff', $temp_scale);
		$y += $temp_size->[1] + 8;

		my $condition = $current->{'condition'} || '';
		if (length $condition) {
			my $cond_scale = int($w / 480);
			$cond_scale = 1 if $cond_scale < 1;
			$cond_scale = 2 if $cond_scale > 2;
			if ($cond_scale > 1 && ui_protocol_text_size($condition, $cond_scale)->[0] > $text_w) {
				$cond_scale = 1;
			}
			my $cond_size = ui_protocol_text_size($condition, $cond_scale);
			push @items, ui_protocol_text('condition',
				[ $pad, $y, $text_w, $cond_size->[1] ],
				ui_protocol_fit_text($condition, $text_w, $cond_scale), '#a0afc3', $cond_scale);
			$y += $cond_size->[1] + 6;
		}
		my $feels = _ui_protocol_weather_temp($current->{'feels_like'});
		if ($feels ne '--') {
			push @items, ui_protocol_text('feels_like',
				[ $pad, $y, $text_w, 7 ],
				sprintf('%s %s %s', _ui_protocol_ui('Feels like'), $feels, $unit), '#a0afc3', 1);
			$y += 12;
		}
		my $today = ref $daily->[0] eq 'HASH' ? $daily->[0] : {};
		my $high = _ui_protocol_weather_temp($current->{'high'} // $today->{'high'});
		my $low = _ui_protocol_weather_temp($current->{'low'} // $today->{'low'});
		my $precip = _ui_protocol_weather_number($today->{'precip_prob'} // $current->{'precip_prob'});
		my @parts;
		push @parts, sprintf('%s %s', _ui_protocol_ui('High'), $high) if $high ne '--';
		push @parts, sprintf('%s %s', _ui_protocol_ui('Low'), $low) if $low ne '--';
		push @parts, sprintf('%s %d%%', _ui_protocol_ui('Rain'), int($precip + 0.5)) if defined $precip;
		if (@parts) {
			push @items, ui_protocol_text('range', [ $pad, $y, $text_w, 7 ],
				ui_protocol_fit_text(join('   ', @parts), $text_w, 1), '#a0afc3', 1);
			$y += 14;
		}
		my $limit = @$daily > 3 ? 3 : scalar @$daily;
		for my $index (0 .. $limit - 1) {
			my $day = $daily->[$index];
			next unless ref $day eq 'HASH';
			last if $y + 10 > $h - $pad - 28;
			my $label = defined $day->{'label'} && length $day->{'label'}
				? $day->{'label'}
				: (defined $day->{'date'} && length $day->{'date'} ? $day->{'date'} : '');
			my $dh = _ui_protocol_weather_temp($day->{'high'});
			my $dl = _ui_protocol_weather_temp($day->{'low'});
			my $dcond = defined $day->{'condition'} ? $day->{'condition'} : '';
			my $line = join(' ', grep { length } ($label, $dcond, "H:$dh", "L:$dl"));
			my $dp = _ui_protocol_weather_number($day->{'precip_prob'});
			$line .= sprintf(' %d%%', int($dp + 0.5)) if defined $dp;
			push @items, ui_protocol_text("day_$index",
				[ $pad, $y, $text_w, 7 ],
				ui_protocol_fit_text($line, $text_w, 1), '#ffffff', 1);
			$y += 12;
		}
		if ($state->{'stale'}) {
			push @items, ui_protocol_text('stale',
				[ $pad, $y, $text_w, 7 ], _ui_protocol_ui('Cached reading'), '#8c96a5', 1);
		}
	}

	my $button_w = int($w / 8);
	$button_w = 92 if $button_w < 92;
	$button_w = 160 if $button_w > 160;
	my $button_h = int($h / 12);
	$button_h = 26 if $button_h < 26;
	$button_h = 40 if $button_h > 40;
	push @items, ui_protocol_button('refresh',
		[ $w - $pad - $button_w, $h - $pad - $button_h, $button_w, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'weather.refresh',
		radius => 6);
	return \@items;
}

sub _ui_protocol_weather_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	if ($value ne 'weather.refresh' && $target ne 'refresh') {
		return { handled => 0 };
	}
	local $@;
	my $place = _ui_protocol_weather_place();
	if ($place) {
		eval {
			&subs::weather_fetch($place->{'lat'}, $place->{'lon'}, { force => 1 });
		};
	}
	return { handled => 1, force => 1 };
}

ui_protocol_register(
	app => 'weather',
	title => 'Weather',
	source => sub { return _ui_protocol_weather_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_weather_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_weather_action($message);
	},
);

1;

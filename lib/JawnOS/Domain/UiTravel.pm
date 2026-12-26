package subs;

# UiTravel: the Travel app's protocol screen.
#
# Read-only glance over the saved places (subs::travel_place_list) and the
# recent trips with filed position fixes (subs::travel_trip_list): it lists
# each place with its coordinates and each trip with its day and fix count,
# scrolls with the wheel and keys and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;
use POSIX ();

our %UI_PROTOCOL_TRAVEL_VIEW = ( scroll => 0, scroll_max => 0, period => 30, uuid => '', trips => [] );

sub _ui_protocol_travel_view {
	return \%UI_PROTOCOL_TRAVEL_VIEW;
}

sub _ui_protocol_travel_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_travel_date {
	my ($ms, $zone) = @_;
	return '' unless defined $ms && !ref $ms;
	return "$ms" if "$ms" =~ /^\d{4}-\d{2}-\d{2}$/;
	return '' unless "$ms" =~ /^-?\d+(?:\.\d+)?$/;
	my $num = $ms + 0;
	return '' if $num <= 0;
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = $zone;
	POSIX::tzset();
	my @lt = localtime(int($num / 1000));
	if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
	POSIX::tzset();
	return sprintf('%04d-%02d-%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3]);
}

sub _ui_protocol_travel_source {
	local $@;
	my $zone = eval { &subs::clock_zone_house() };
	$zone = '' unless defined $zone && length $zone;
	my $period = int($UI_PROTOCOL_TRAVEL_VIEW{'period'} || 30);
	$period = 30 unless $period == 7 || $period == 30 || $period == 90;
	$UI_PROTOCOL_TRAVEL_VIEW{'period'} = $period;
	my $now = eval { &subs::rightNow() } || int(time() * 1000);
	my $begin = $now - $period * 86400 * 1000;
	my $raw_places = eval { &subs::travel_place_list() } || [];
	my @places;
	foreach my $p (@{ ref $raw_places eq 'ARRAY' ? $raw_places : [] }) {
		next unless ref $p eq 'HASH';
		my $name = _ui_protocol_travel_clean($p->{'name'});
		my $app = _ui_protocol_travel_clean($p->{'app'});
		$name = $app unless length $name;
		next unless length $name;
		push @places, {
			app => $app,
			name => $name,
			lat => defined $p->{'lat'} ? 0 + $p->{'lat'} : 0,
			lon => defined $p->{'lon'} ? 0 + $p->{'lon'} : 0,
		};
	}
	my $raw_trips = eval { &subs::travel_trip_list($begin, $now) } || [];
	my @trips;
	foreach my $t (@{ ref $raw_trips eq 'ARRAY' ? $raw_trips : [] }) {
		next unless ref $t eq 'HASH';
		my $name = _ui_protocol_travel_clean($t->{'name'});
		my $app = _ui_protocol_travel_clean($t->{'app'});
		$name = $app unless length $name;
		next unless length $name;
		push @trips, {
			uuid => defined $t->{'uuid'} ? "$t->{'uuid'}" : '',
			app => $app,
			name => $name,
			at => defined $t->{'at'} ? int($t->{'at'}) : 0,
			fixes => int($t->{'fixes'} || 0),
		};
	}
	my $uuid = _ui_protocol_travel_clean($UI_PROTOCOL_TRAVEL_VIEW{'uuid'});
	my $detail;
	if (length $uuid) {
		my $d = eval { &subs::travel_trip_detail($uuid, $begin, $now) };
		if (ref $d eq 'HASH' && $d->{'ok'}) {
			my @points;
			foreach my $p (@{ ref $d->{'points'} eq 'ARRAY' ? $d->{'points'} : [] }) {
				next unless ref $p eq 'HASH';
				push @points, {
					lat => defined $p->{'lat'} ? 0 + $p->{'lat'} : 0,
					lon => defined $p->{'lon'} ? 0 + $p->{'lon'} : 0,
					at => int($p->{'at'} || 0),
					place => _ui_protocol_travel_clean($p->{'place'}),
					place_metres => int($p->{'place_metres'} || 0),
				};
			}
			my @places = grep { length } map { _ui_protocol_travel_clean($_) }
				@{ ref $d->{'places'} eq 'ARRAY' ? $d->{'places'} : [] };
			$detail = {
				ok => 1,
				uuid => $uuid,
				name => _ui_protocol_travel_clean($d->{'name'}),
				at => int($d->{'at'} || 0),
				fixes => int($d->{'fixes'} || 0),
				distance_text => _ui_protocol_travel_clean($d->{'distance_text'}),
				points => \@points,
				places => \@places,
			};
		}
		else {
			$detail = { ok => 0, uuid => $uuid,
				error => _ui_protocol_travel_clean(ref $d eq 'HASH' ? $d->{'error'} : '') };
		}
	}
	return {
		ok => 1,
		places => \@places,
		trips => \@trips,
		zone => $zone,
		period => $period,
		period_label => $period . ' ' . _ui_protocol_ui('days'),
		detail => $detail,
		scroll => int($UI_PROTOCOL_TRAVEL_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_travel_place_line {
	my ($place) = @_;
	my $line = _ui_protocol_travel_clean($place->{'name'});
	my $lat = defined $place->{'lat'} ? 0 + $place->{'lat'} : 0;
	my $lon = defined $place->{'lon'} ? 0 + $place->{'lon'} : 0;
	$line .= sprintf(' - %.4f, %.4f', $lat, $lon);
	return $line;
}

sub _ui_protocol_travel_trip_line {
	my ($trip, $zone) = @_;
	my $line = _ui_protocol_travel_clean($trip->{'name'});
	my $date = _ui_protocol_travel_date($trip->{'at'}, $zone);
	$line .= ' - ' . $date if length $date;
	my $fixes = int($trip->{'fixes'} || 0);
	if ($fixes > 0) {
		$line .= ' - ' . $fixes . ' ' . ($fixes == 1 ? _ui_protocol_ui('fix') : _ui_protocol_ui('fixes'));
	}
	return $line;
}

sub _ui_protocol_travel_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $places = [ grep { ref $_ eq 'HASH' } @{ ref $state->{'places'} eq 'ARRAY' ? $state->{'places'} : [] } ];
	my $trips = [ grep { ref $_ eq 'HASH' } @{ ref $state->{'trips'} eq 'ARRAY' ? $state->{'trips'} : [] } ];
	my $zone = defined $state->{'zone'} ? "$state->{'zone'}" : '';
	my $place_count = scalar @{$places};
	my $trip_count = scalar @{$trips};
	my $count = $place_count + $trip_count;
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;
	my $detail = ref $state->{'detail'} eq 'HASH' ? $state->{'detail'} : undef;
	my $period_label = _ui_protocol_travel_clean($state->{'period_label'});

	my @out = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Travel'), '#ffffff', 2),
	);
	my $p_word = $place_count == 1 ? _ui_protocol_ui('1 place') : sprintf('%d %s', $place_count, _ui_protocol_ui('places'));
	my $t_word = $trip_count == 1 ? _ui_protocol_ui('1 trip') : sprintf('%d %s', $trip_count, _ui_protocol_ui('trips'));
	my $count_text = !$count ? _ui_protocol_ui('No travel entries') : $p_word . ' - ' . $t_word;
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	if (length $period_label) {
		push @out, ui_protocol_text('period', [ $pad, $pad + 30, $text_w, 7 ],
			ui_protocol_fit_text($period_label, $text_w, 1), '#a0afc3', 1);
	}
	my $list_y = $pad + (length $period_label ? 40 : 30);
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
	$UI_PROTOCOL_TRAVEL_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_TRAVEL_VIEW{'scroll_max'} = $scroll_max;
	$UI_PROTOCOL_TRAVEL_VIEW{'trips'} = [ map { _ui_protocol_travel_clean($_->{'uuid'}) } @{$trips} ];

	push @out, ui_protocol_list('travel', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No travel entries'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $place_index = 0;
		for my $place (@{$places}) {
			my $y = $list_y + 4 + $place_index * $row_h - $scroll;
			push @out, ui_protocol_text("place_$place_index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_travel_place_line($place), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
			$place_index++;
		}
		my $trip_index = 0;
		for my $trip (@{$trips}) {
			my $row = $place_count + $trip_index;
			my $y = $list_y + 4 + $row * $row_h - $scroll;
			push @out, ui_protocol_button("trip_$trip_index",
				[ $pad + 4, $y, $text_w - 16, $row_h - 2 ],
				ui_protocol_fit_text(_ui_protocol_travel_trip_line($trip, $zone), $text_w - 20, 1),
				'#182636', '#ffffff', "travel.select:$trip_index",
				radius => 4, clip => $clip, scale => 1);
			$trip_index++;
		}
	}

	if ($detail) {
		if ($detail->{'ok'}) {
			my $name = _ui_protocol_travel_clean($detail->{'name'});
			my $date = _ui_protocol_travel_date($detail->{'at'}, $zone);
			my $line = $name;
			$line .= ' - ' . $date if length $line && length $date;
			my $fixes = int($detail->{'fixes'} || 0);
			$line .= ' - ' . $fixes . ' ' . ($fixes == 1 ? _ui_protocol_ui('fix') : _ui_protocol_ui('fixes')) if $fixes > 0;
			my $dist = _ui_protocol_travel_clean($detail->{'distance_text'});
			$line .= ' - ' . $dist if length $dist;
			push @out, ui_protocol_text('detail', [ $pad, $button_y - 50, $text_w, 7 ],
				ui_protocol_fit_text($line, $text_w, 1), '#ffffff', 1);
			my @places = grep { length } @{ ref $detail->{'places'} eq 'ARRAY' ? $detail->{'places'} : [] };
			my $route_text = '';
			if (@places) {
				$route_text = _ui_protocol_ui('Route') . ': ' . join(' -> ', @places);
			}
			else {
				my $pts = ref $detail->{'points'} eq 'ARRAY' ? $detail->{'points'} : [];
				if (@{$pts}) {
					my $first = $pts->[0];
					my $last = $pts->[-1];
					$route_text = _ui_protocol_ui('Route') . ': '
						. sprintf('%.4f, %.4f -> %.4f, %.4f',
							$first->{'lat'} || 0, $first->{'lon'} || 0,
							$last->{'lat'} || 0, $last->{'lon'} || 0);
				}
			}
			if (length $route_text) {
				push @out, ui_protocol_text('detail_route', [ $pad, $button_y - 40, $text_w, 7 ],
					ui_protocol_fit_text($route_text, $text_w, 1), '#a0afc3', 1);
			}
		}
		else {
			my $err = _ui_protocol_travel_clean($detail->{'error'});
			push @out, ui_protocol_text('detail', [ $pad, $button_y - 50, $text_w, 7 ],
				ui_protocol_fit_text(length $err ? $err : _ui_protocol_ui('That trip is not in this window'), $text_w, 1),
				'#dc8c50', 1);
		}
		push @out, ui_protocol_button('back', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Back'), '#233044', '#ffffff', 'travel.back', radius => 6);
		push @out, ui_protocol_button('refresh', [ $pad + 122, $button_y, 110, $button_h ],
			_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'travel.refresh', radius => 6);
	}
	else {
		push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'travel.refresh', radius => 6);
		push @out, ui_protocol_button('period', [ $pad + 122, $button_y, 130, $button_h ],
			ui_protocol_fit_text(length $period_label ? $period_label : _ui_protocol_ui('Days'), 120, 1),
			'#233044', '#ffffff', 'travel.period', radius => 6);
	}
	return \@out;
}

sub _ui_protocol_travel_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_TRAVEL_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_TRAVEL_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_TRAVEL_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_travel_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'travel.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'travel.period' || $target eq 'period')) {
		my $period = int($UI_PROTOCOL_TRAVEL_VIEW{'period'} || 30);
		my @periods = (7, 30, 90);
		my $index = 0;
		for my $i (0 .. $#periods) {
			$index = $i if $periods[$i] == $period;
		}
		$UI_PROTOCOL_TRAVEL_VIEW{'period'} = $periods[($index + 1) % scalar @periods];
		$UI_PROTOCOL_TRAVEL_VIEW{'uuid'} = '';
		$UI_PROTOCOL_TRAVEL_VIEW{'scroll'} = 0;
		return { handled => 1, changed => 1 };
	}
	if (($kind eq 'press' || !length $kind) && $value =~ /^travel\.select:(\d+)$/) {
		my $index = int($1);
		my $trips = ref $UI_PROTOCOL_TRAVEL_VIEW{'trips'} eq 'ARRAY' ? $UI_PROTOCOL_TRAVEL_VIEW{'trips'} : [];
		return { handled => 1 } unless $index >= 0 && $index < scalar @{$trips};
		$UI_PROTOCOL_TRAVEL_VIEW{'uuid'} = $trips->[$index];
		$UI_PROTOCOL_TRAVEL_VIEW{'scroll'} = 0;
		return { handled => 1, changed => 1 };
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'travel.back' || $target eq 'back')) {
		$UI_PROTOCOL_TRAVEL_VIEW{'uuid'} = '';
		return { handled => 1, changed => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'travel') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_travel_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'travel') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_travel_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'travel',
	title => 'Travel',
	source => sub { return _ui_protocol_travel_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_travel_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_travel_action($message);
	},
);

1;

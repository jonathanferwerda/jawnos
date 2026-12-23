package subs;

# UiProtocol: the Manager half of the house UI state/action protocol.
#
# The engine side of this protocol lives in engine/crates/jawn-ui/src/protocol.rs
# (`UiState`/`UiItem` state lines and `UiAction` replies). A Manager screen
# registers an app name, a live state source, a screen builder that turns that
# state into protocol items, and an optional action handler. The generic
# Manager route (lib/JawnOS/Controller/manager_ui.pm) and the live line
# transport (scripts/engine_ui_bridge.pl) both call the helpers here, so one
# screen definition serves the WebSocket route and the engine pipe.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use JSON::PP ();
use POSIX ();

our %UI_PROTOCOL_APP;
our @UI_PROTOCOL_WEEKDAYS = qw(Sun Mon Tue Wed Thu Fri Sat);
our @UI_PROTOCOL_MONTHS = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);

# One colour as the protocol carries it: #rgb, #rrggbb or #rrggbbaa, lowercase.
sub ui_protocol_color {
	my ($value, $fallback) = @_;
	$value = '' unless defined $value;
	return lc $value if $value =~ /^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$/;
	return defined $fallback ? $fallback : '#ffffff';
}

# One protocol item with every field the engine's UiItem reads.
sub ui_protocol_item {
	my ($role, $id, $rect, %opt) = @_;
	my @coords = (0, 0, 0, 0);
	if (ref $rect eq 'ARRAY') {
		for my $i (0 .. 3) {
			$coords[$i] = int($rect->[$i] || 0) if defined $rect->[$i];
		}
	}
	my $scale = defined $opt{'scale'} ? int($opt{'scale'}) : 1;
	$scale = 1 if $scale < 1;
	my $radius = defined $opt{'radius'} ? int($opt{'radius'}) : 0;
	$radius = 0 if $radius < 0;
	my $action = defined $opt{'action'} && length "$opt{'action'}" ? "$opt{'action'}" : undef;
	return {
		id => defined $id ? "$id" : '',
		role => "$role",
		rect => \@coords,
		text => defined $opt{'text'} ? "$opt{'text'}" : '',
		color => ui_protocol_color($opt{'color'}, '#ffffff'),
		text_color => ui_protocol_color($opt{'text_color'}, '#000000'),
		scale => $scale,
		radius => $radius,
		action => $action,
	};
}

sub ui_protocol_panel {
	my ($id, $rect, $color, %opt) = @_;
	return ui_protocol_item('panel', $id, $rect, %opt, color => $color);
}

sub ui_protocol_text {
	my ($id, $rect, $text, $color, $scale, %opt) = @_;
	return ui_protocol_item('text', $id, $rect, %opt, text => $text, color => $color, scale => $scale);
}

sub ui_protocol_button {
	my ($id, $rect, $text, $color, $text_color, $action, %opt) = @_;
	return ui_protocol_item('button', $id, $rect, %opt,
		text => $text, color => $color, text_color => $text_color, action => $action);
}

# Translated UI sentence when the house language catalog is loaded (the app
# runtime and the live bridge); the English text outside a request so a fixture
# bridge does not need to load subroutines.pl.
sub _ui_protocol_ui {
	my ($text) = @_;
	return $text unless defined &language::ui_translate;
	local $@;
	my $translated = eval { &subs::ui($text) };
	return defined $translated && length $translated ? $translated : $text;
}

sub _ui_protocol_lang {
	my ($key, $fallback) = @_;
	return $fallback unless defined &language::translate;
	local $@;
	my $translated = eval { &subs::lang($key) };
	return defined $translated && length $translated && $translated ne $key ? $translated : $fallback;
}

# Pixel width and height of mono bitmap text at a scale, matching jawn-ui's
# 5x7 font and 6px advance in engine/crates/jawn-ui/src/text.rs.
sub ui_protocol_text_size {
	my ($text, $scale) = @_;
	$text = '' unless defined $text;
	$scale = 1 unless defined $scale && int($scale) >= 1;
	$scale = int($scale);
	return [0, 0] unless length "$text";
	my @lines = split /\n/, "$text", -1;
	my $max = 0;
	foreach my $line (@lines) {
		my $width = length($line) * 6 - 1;
		$max = $width if $width > $max;
	}
	my $height = ((scalar(@lines) - 1) * 8) + 7;
	return [$max * $scale, $height * $scale];
}

# Register a screen for one app. `source` reads the app's live Manager state,
# `screen` turns that state into items for a viewport, and `action` answers one
# protocol UiAction.
sub ui_protocol_register {
	my (%def) = @_;
	my $app = defined $def{'app'} ? $def{'app'} : '';
	$app = '' unless defined $app;
	return 0 unless length $app;
	$UI_PROTOCOL_APP{$app} = {
		title => (defined $def{'title'} && length $def{'title'}) ? $def{'title'} : $app,
		source => $def{'source'},
		screen => $def{'screen'},
		action => $def{'action'},
	};
	return 1;
}

sub ui_protocol_apps {
	return sort keys %UI_PROTOCOL_APP;
}

sub ui_protocol_known {
	my ($app) = @_;
	return defined $app && ref $UI_PROTOCOL_APP{$app} eq 'HASH' ? 1 : 0;
}

# Build one `state` line for an app. A supplied `$raw_state` replaces the app's
# live source (the bridge's --state-command uses this for fixtures).
sub ui_protocol_state {
	my ($app, $width, $height, $raw_state, $revision) = @_;
	$app = '' unless defined $app;
	my $def = $UI_PROTOCOL_APP{$app};
	return undef unless ref $def eq 'HASH';
	$width = int($width || 0) || 480;
	$height = int($height || 0) || 320;
	$width = 1 if $width < 1;
	$height = 1 if $height < 1;
	my $raw = $raw_state;
	if (!defined $raw && ref $def->{'source'} eq 'CODE') {
		local $@;
		$raw = eval { $def->{'source'}->() };
	}
	my $items = [];
	if (ref $def->{'screen'} eq 'CODE') {
		local $@;
		my $built = eval { $def->{'screen'}->($raw, $width, $height) };
		$items = $built if !$@ && ref $built eq 'ARRAY';
	}
	return {
		type => 'state',
		app => $app,
		title => $def->{'title'},
		revision => defined $revision ? int($revision) : 1,
		items => $items,
	};
}

# Dispatch one protocol action to the app's handler. Returns a hash with
# `handled` and optionally `force` (re-emit even when the rendered state is
# unchanged) or `changed`.
sub ui_protocol_action {
	my ($app, $message) = @_;
	my $def = $UI_PROTOCOL_APP{$app};
	return { handled => 0 } unless ref $def eq 'HASH';
	return { handled => 0 } unless ref $def->{'action'} eq 'CODE';
	local $@;
	my $result = eval { $def->{'action'}->($message) };
	return { handled => 0 } if $@ || ref $result ne 'HASH';
	return $result;
}

# Canonical fingerprint of the rendered screen without its revision counter,
# so a stream sends a new state line only when something visible changed.
sub ui_protocol_signature {
	my ($state) = @_;
	return '' unless ref $state eq 'HASH';
	my %copy = %{$state};
	delete $copy{'revision'};
	return JSON::PP->new->canonical->encode(\%copy);
}

# --- Clock: the first protocol screen ---------------------------------------

sub _ui_protocol_truthy {
	my ($value) = @_;
	return 0 if !defined $value;
	return $value ? 1 : 0 if ref $value eq 'ARRAY' || ref $value eq 'HASH';
	return $value ? 1 : 0 unless ref $value;
	return 0 if $value eq '' || $value eq '0' || lc($value) eq 'off' || lc($value) eq 'false';
	return 1;
}

sub _ui_protocol_clock_parts {
	my ($now_ms, $zone) = @_;
	$now_ms = 0 unless defined $now_ms && $now_ms =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = $zone;
	POSIX::tzset();
	my @lt = localtime(int($now_ms / 1000));
	if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
	POSIX::tzset();
	return {
		second => $lt[0] || 0,
		minute => $lt[1] || 0,
		hour => $lt[2] || 0,
		day => $lt[3] || 1,
		month => ($lt[4] || 0) + 1,
		year => ($lt[5] || 0) + 1900,
		weekday => ($lt[6] || 0) % 7,
	};
}

sub _ui_protocol_clock_countdown_ms {
	my ($ms) = @_;
	$ms = 0 unless defined $ms && $ms =~ /^-?\d+(?:\.\d+)?$/;
	my $seconds = int(($ms > 0 ? $ms : 0) + 999) / 1000;
	$seconds = int($seconds);
	if ($seconds >= 3600) {
		return sprintf('in %dh %02dm', int($seconds / 3600), int(($seconds % 3600) / 60));
	}
	return sprintf('in %dm', int($seconds / 60)) if $seconds >= 60;
	return sprintf('in %ds', $seconds);
}

sub _ui_protocol_clock_format_countdown {
	my ($seconds) = @_;
	$seconds = int($seconds || 0);
	$seconds = 0 if $seconds < 0;
	my $hours = int($seconds / 3600);
	my $minutes = int(($seconds % 3600) / 60);
	my $secs = $seconds % 60;
	return sprintf('%02d:%02d:%02d', $hours, $minutes, $secs) if $hours > 0;
	return sprintf('%02d:%02d', $minutes, $secs);
}

sub _ui_protocol_clock_next_line {
	my ($alarms, $now_ms) = @_;
	foreach my $alarm (@{$alarms}) {
		next unless ref $alarm eq 'HASH' && _ui_protocol_truthy($alarm->{'ringing'});
		my $label = length($alarm->{'label'} // '') ? $alarm->{'label'} : _ui_protocol_lang('alarm', 'Alarm');
		return (sprintf('%s  %02d:%02d  %s', _ui_protocol_ui('ALARM RINGING'),
			int($alarm->{'hour'} || 0), int($alarm->{'minute'} || 0), $label), 1);
	}
	my $next;
	foreach my $alarm (@{$alarms}) {
		next unless ref $alarm eq 'HASH';
		next unless _ui_protocol_truthy($alarm->{'enabled'});
		my $next_at = int($alarm->{'next_at'} || 0);
		next unless $next_at > $now_ms;
		$next = $alarm if !defined $next || $next_at < int($next->{'next_at'} || 0);
	}
	if (defined $next) {
		my $label = length($next->{'label'} // '') ? $next->{'label'} : _ui_protocol_lang('alarm', 'Alarm');
		return (sprintf('%s  %02d:%02d  %s  %s', _ui_protocol_ui('Next alarm'),
			int($next->{'hour'} || 0), int($next->{'minute'} || 0), $label,
			_ui_protocol_clock_countdown_ms(int($next->{'next_at'} || 0) - $now_ms)), 0);
	}
	return (_ui_protocol_ui('No alarm set'), 0);
}

sub _ui_protocol_clock_timer_lines {
	my ($timers, $now_ms) = @_;
	my @lines;
	foreach my $timer (@{$timers}) {
		next unless ref $timer eq 'HASH';
		next unless (($timer->{'state'} // 'running') eq 'running');
		my $ends_at = int($timer->{'ends_at'} || 0);
		next unless $ends_at > 0;
		my $remaining = int(($ends_at - $now_ms) / 1000);
		$remaining = 0 if $remaining < 0;
		my $label = length($timer->{'label'} // '') ? $timer->{'label'} : _ui_protocol_lang('timer', 'Timer');
		push @lines, _ui_protocol_clock_format_countdown($remaining) . '  ' . $label;
	}
	if (!@lines) {
		my $done = scalar grep {
			ref $_ eq 'HASH' && (($_->{'state'} // '') eq 'done')
		} @{$timers};
		push @lines, sprintf('%d %s', $done, _ui_protocol_ui('timer(s) finished')) if $done > 0;
	}
	splice(@lines, 3) if @lines > 3;
	return \@lines;
}

sub _ui_protocol_clock_screen {
	my ($state, $width, $height) = @_;
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 20);
	$pad = 10 if $pad < 10;
	$pad = 24 if $pad > 24;

	my $raw = ref $state eq 'HASH' ? $state : {};
	my $now_ms = int($raw->{'now'} || 0);
	my $offline = $now_ms > 0 ? 0 : 1;
	$now_ms = int(CORE::time() * 1000) unless $now_ms > 0;
	my $local = _ui_protocol_clock_parts($now_ms, $raw->{'zone'});
	my $time = sprintf('%02d:%02d', $local->{'hour'}, $local->{'minute'});

	my $max_by_width = int(($w - $pad * 2) / 29);
	$max_by_width = 1 if $max_by_width < 1;
	$max_by_width = 40 if $max_by_width > 40;
	my $max_by_height = int(($h / 3) / 7);
	$max_by_height = 1 if $max_by_height < 1;
	$max_by_height = 40 if $max_by_height > 40;
	my $time_scale = $max_by_width < $max_by_height ? $max_by_width : $max_by_height;
	$time_scale = 2 if $time_scale < 2;
	my $time_size = ui_protocol_text_size($time, $time_scale);
	my $card_h = $time_size->[1] + $pad * 2;

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_panel('time_card', [$pad, $pad, $w - $pad * 2, $card_h], '#161e2b', radius => 10),
		ui_protocol_text('time',
			[int(($w - $time_size->[0]) / 2), $pad + int(($card_h - $time_size->[1]) / 2),
				$time_size->[0], $time_size->[1]],
			$time, '#ffffff', $time_scale),
	);

	my $date_text = sprintf('%s, %s %d',
		$UI_PROTOCOL_WEEKDAYS[$local->{'weekday'}],
		$UI_PROTOCOL_MONTHS[$local->{'month'} - 1],
		$local->{'day'});
	my $date_scale = int($w / 360);
	$date_scale = 1 if $date_scale < 1;
	$date_scale = 6 if $date_scale > 6;
	if ($date_scale > 1 && ui_protocol_text_size($date_text, $date_scale)->[0] > $w - $pad * 2) {
		$date_scale = 1;
	}
	my $date_size = ui_protocol_text_size($date_text, $date_scale);
	my $date_y = $pad + $card_h + int($pad / 2);
	push @items, ui_protocol_text('date',
		[int(($w - $date_size->[0]) / 2), $date_y, $date_size->[0], $date_size->[1]],
		$date_text, '#a0afc3', $date_scale);

	my $alarms = ref $raw->{'alarms'} eq 'ARRAY' ? $raw->{'alarms'} : [];
	my $timers = ref $raw->{'timers'} eq 'ARRAY' ? $raw->{'timers'} : [];
	my ($next_text, $ringing) = _ui_protocol_clock_next_line($alarms, $now_ms);
	my $status_scale = int($w / 520);
	$status_scale = 1 if $status_scale < 1;
	$status_scale = 4 if $status_scale > 4;
	if ($status_scale > 1 && ui_protocol_text_size($next_text, $status_scale)->[0] > $w - $pad * 2) {
		$status_scale = 1;
	}
	my $status_size = ui_protocol_text_size($next_text, $status_scale);
	my $status_y = $date_y + $date_size->[1] + int($pad / 2);
	push @items, ui_protocol_text('next',
		[$pad, $status_y, ($w - $pad * 2) > 1 ? $w - $pad * 2 : 1, $status_size->[1] > 1 ? $status_size->[1] : 1],
		$next_text, $ringing ? '#f06060' : '#ffffff', $status_scale);

	my $y = $status_y + $status_size->[1] + int($pad / 2) + 4;
	my $timer_scale = int($w / 480);
	$timer_scale = 1 if $timer_scale < 1;
	$timer_scale = 4 if $timer_scale > 4;
	my $lines = _ui_protocol_clock_timer_lines($timers, $now_ms);
	if (!@{$lines}) {
		push @items, ui_protocol_text('timers',
			[$pad, $y, ($w - $pad * 2) > 1 ? $w - $pad * 2 : 1, 10],
			_ui_protocol_ui('No timers'), '#8c96a5', 1);
	}
	else {
		for my $index (0 .. $#{$lines}) {
			my $line = $lines->[$index];
			my $line_h = ui_protocol_text_size($line, $timer_scale)->[1];
			last if $y + $line_h > $h - $pad - 34;
			push @items, ui_protocol_text("timer_$index",
				[$pad, $y, ($w - $pad * 2) > 1 ? $w - $pad * 2 : 1, $line_h > 1 ? $line_h : 1],
				$line, '#ffffff', $timer_scale);
			$y += $line_h + 4;
		}
	}

	if ($offline) {
		push @items, ui_protocol_text('offline',
			[$pad, $h - $pad - 18, ($w - $pad * 2) > 1 ? $w - $pad * 2 : 1, 10],
			_ui_protocol_ui('Manager offline - showing local clock'), '#dc8c50', 1);
	}

	my $button_w = int($w / 8);
	$button_w = 92 if $button_w < 92;
	$button_w = 220 if $button_w > 220;
	my $button_h = int($h / 36);
	$button_h = 26 if $button_h < 26;
	$button_h = 64 if $button_h > 64;
	my $button_scale = int($w / 480);
	$button_scale = 1 if $button_scale < 1;
	$button_scale = 3 if $button_scale > 3;
	my $button_radius = int($button_h / 4);
	$button_radius = 6 if $button_radius < 6;
	$button_radius = 16 if $button_radius > 16;
	push @items, ui_protocol_button('refresh',
		[$w - $pad - $button_w, $h - $pad - $button_h, $button_w, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'clock.refresh',
		radius => $button_radius, scale => $button_scale);

	return \@items;
}

sub _ui_protocol_clock_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	if ($value eq 'clock.refresh' || $target eq 'refresh') {
		return { handled => 1, force => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'clock',
	title => 'Clock',
	source => sub {
		my $state = &subs::clock_state();
		if (ref $state eq 'HASH') {
			local $@;
			my $zone = eval { &subs::clock_zone_house() };
			$state->{'zone'} = $zone if defined $zone && length $zone;
		}
		return $state;
	},
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_clock_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_clock_action($message);
	},
);

1;

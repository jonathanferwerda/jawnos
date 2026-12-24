package subs;

# UiActivity: the Activity app's protocol screen.
#
# It reads the devices the Manager page last stamped active through
# subs::activity_recent() (one synced setting row per device, newest first),
# lists them with a relative last-seen line and refreshes on demand.  Loaded by
# UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_ACTIVITY_VIEW = (scroll => 0, scroll_max => 0);

sub _ui_protocol_activity_view {
	return \%UI_PROTOCOL_ACTIVITY_VIEW;
}

sub _ui_protocol_activity_ago {
	my ($at_ms, $now_ms) = @_;
	my $seconds = int(($now_ms - $at_ms) / 1000);
	$seconds = 0 if $seconds < 0;
	return _ui_protocol_ui('just now') if $seconds < 60;
	if ($seconds < 3600) {
		return sprintf('%d %s', int($seconds / 60), _ui_protocol_ui('min ago'));
	}
	if ($seconds < 86400) {
		return sprintf('%d %s', int($seconds / 3600), _ui_protocol_ui('hr ago'));
	}
	return sprintf('%d %s', int($seconds / 86400), _ui_protocol_ui('days ago'));
}

sub _ui_protocol_activity_source {
	local $@;
	my $rows = eval { &subs::activity_recent(20) } || [];
	my @devices;
	foreach my $row (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
		next unless ref $row eq 'HASH';
		my $device = defined $row->{'device'} ? "$row->{'device'}" : '';
		$device =~ s/^\s+|\s+$//g;
		next unless length $device;
		my $at = defined $row->{'value'} ? "$row->{'value'}" : '0';
		$at = 0 unless $at =~ /^\d+$/;
		push @devices, { device => $device, at => int($at) };
	}
	return {
		ok => 1,
		devices => \@devices,
		scroll => int($UI_PROTOCOL_ACTIVITY_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_activity_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $devices = ref $state->{'devices'} eq 'ARRAY' ? $state->{'devices'} : [];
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
			_ui_protocol_ui('Activity'), '#ffffff', 2),
	);
	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 24;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = scalar(@{$devices}) * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_ACTIVITY_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_ACTIVITY_VIEW{'scroll_max'} = $scroll_max;

	my $count = scalar @{$devices};
	my $count_text = !$count ? _ui_protocol_ui('No active devices')
		: $count == 1 ? _ui_protocol_ui('1 active device')
		: sprintf('%d %s', $count, _ui_protocol_ui('active devices'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		$count_text, '#a0afc3', 1);

	push @items, ui_protocol_list('devices', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No active devices'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $now_ms = defined $state->{'now'} && "$state->{'now'}" =~ /^\d+$/
			? int($state->{'now'}) : time() * 1000;
		for my $index (0 .. $#{$devices}) {
			my $device = $devices->[$index];
			next unless ref $device eq 'HASH';
			my $name = defined $device->{'device'} ? "$device->{'device'}" : '';
			next unless length $name;
			my $at = defined $device->{'at'} && "$device->{'at'}" =~ /^\d+$/
				? int($device->{'at'}) : 0;
			my $line = sprintf('%s - %s', $name,
				_ui_protocol_activity_ago($at, $now_ms));
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("device_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1,
				clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'activity.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_activity_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_ACTIVITY_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_ACTIVITY_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_ACTIVITY_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_activity_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'activity.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'devices') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_activity_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'devices') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_activity_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'activity',
	title => 'Activity',
	source => sub { return _ui_protocol_activity_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_activity_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_activity_action($message);
	},
);

1;

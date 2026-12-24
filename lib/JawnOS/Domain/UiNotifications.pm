package subs;

# UiNotifications: the Notifications app's protocol screen.
#
# It reads the house's recent notices through Manager::notification_grabber()
# (the same list the Notifications window draws), shows each title, message and
# app with a relative time and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_NOTIFICATIONS_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_notifications_view {
	return \%UI_PROTOCOL_NOTIFICATIONS_VIEW;
}

sub _ui_protocol_notifications_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_notifications_ago {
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

sub _ui_protocol_notifications_source {
	local $@;
	my $grabbed = eval { &Manager::notification_grabber({}) };
	$grabbed = ref $grabbed eq 'HASH' ? $grabbed : {};
	my $rows = ref $grabbed->{'list'} eq 'ARRAY' ? $grabbed->{'list'} : [];
	my @notifications;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $title = _ui_protocol_notifications_clean($row->{'title'});
		my $message = _ui_protocol_notifications_clean($row->{'message'});
		$message = _ui_protocol_notifications_clean($row->{'tag'}) unless length $message;
		my $app = _ui_protocol_notifications_clean($row->{'app'});
		next unless length $title || length $message || length $app;
		my $ts = defined $row->{'timestamp'} ? "$row->{'timestamp'}" : '0';
		$ts = 0 unless $ts =~ /^\d+$/;
		push @notifications, {
			title => $title,
			message => $message,
			app => $app,
			timestamp => int($ts),
			uuid => defined $row->{'uuid'} ? "$row->{'uuid'}" : '',
		};
	}
	return {
		ok => 1,
		notifications => \@notifications,
		now => int(time() * 1000),
		scroll => int($UI_PROTOCOL_NOTIFICATIONS_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_notifications_line {
	my ($entry, $now_ms) = @_;
	return '' unless ref $entry eq 'HASH';
	my $title = defined $entry->{'title'} ? "$entry->{'title'}" : '';
	my $message = defined $entry->{'message'} ? "$entry->{'message'}" : '';
	my $app = defined $entry->{'app'} ? "$entry->{'app'}" : '';
	my $line = length $title ? $title : (length $message ? $message : $app);
	if (length $message && $line ne $message) {
		$line .= ' - ' . $message;
	}
	elsif (!length $message && length $app && $line ne $app) {
		$line .= ' - ' . $app;
	}
	my $ts = defined $entry->{'timestamp'} ? int($entry->{'timestamp'}) : 0;
	$line .= ' - ' . _ui_protocol_notifications_ago($ts, $now_ms) if $ts > 0;
	return $line;
}

sub _ui_protocol_notifications_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $notifications = ref $state->{'notifications'} eq 'ARRAY' ? $state->{'notifications'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$notifications};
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
			_ui_protocol_ui('Notifications'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No notifications')
		: $count == 1 ? _ui_protocol_ui('1 notification')
		: sprintf('%d %s', $count, _ui_protocol_ui('notifications'));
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
	$UI_PROTOCOL_NOTIFICATIONS_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_NOTIFICATIONS_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('notifications', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No notifications'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $now_ms = defined $state->{'now'} && "$state->{'now'}" =~ /^\d+$/
			? int($state->{'now'}) : int(time() * 1000);
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("notification_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_notifications_line($rows[$index], $now_ms), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'notifications.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_notifications_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_NOTIFICATIONS_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_NOTIFICATIONS_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_NOTIFICATIONS_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_notifications_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'notifications.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'notifications') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_notifications_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'notifications') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_notifications_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'notifications',
	title => 'Notifications',
	source => sub { return _ui_protocol_notifications_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_notifications_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_notifications_action($message);
	},
);

1;

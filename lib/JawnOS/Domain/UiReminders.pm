package subs;

# UiReminders: the Reminders and alarms app's protocol screen.
#
# Read-only full list of the house alarms and running timers from the same
# clock_state() the Clock face uses (the face shows the next alarm and a few
# timers; this screen lists all of them). Re-reads on Refresh. Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_REMINDERS_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_reminders_view {
	return \%UI_PROTOCOL_REMINDERS_VIEW;
}

sub _ui_protocol_reminders_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_reminders_source {
	local $@;
	my $state = eval { &subs::clock_state() };
	$state = {} unless ref $state eq 'HASH';

	my @rows;
	my $alarms = ref $state->{'alarms'} eq 'ARRAY' ? $state->{'alarms'} : [];
	foreach my $alarm (@{$alarms}) {
		next unless ref $alarm eq 'HASH';
		my $hour = int($alarm->{'hour'} || 0);
		my $minute = int($alarm->{'minute'} || 0);
		my $label = _ui_protocol_reminders_clean($alarm->{'label'});
		$label = _ui_protocol_ui('Alarm') unless length $label;
		my $line = sprintf('%02d:%02d %s', $hour, $minute, $label);
		if ($alarm->{'ringing'}) {
			$line .= ' - ' . _ui_protocol_ui('RINGING');
		}
		elsif (!$alarm->{'enabled'}) {
			$line .= ' (' . _ui_protocol_ui('off') . ')';
		}
		push @rows, $line;
	}

	my $timers = ref $state->{'timers'} eq 'ARRAY' ? $state->{'timers'} : [];
	foreach my $timer (@{$timers}) {
		next unless ref $timer eq 'HASH';
		my $label = _ui_protocol_reminders_clean($timer->{'label'});
		$label = _ui_protocol_ui('Timer') unless length $label;
		my $status = _ui_protocol_reminders_clean($timer->{'state'});
		$status = 'running' unless length $status;
		push @rows, sprintf('%s - %s', $label, $status);
	}

	return {
		ok => 1,
		rows => \@rows,
		count => scalar(@rows),
		alarms => scalar(@{$alarms}),
		timers => scalar(@{$timers}),
		scroll => int($UI_PROTOCOL_REMINDERS_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_reminders_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $rows = ref $state->{'rows'} eq 'ARRAY' ? $state->{'rows'} : [];
	my @rows = grep { length } @{$rows};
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
			_ui_protocol_ui('Reminders'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No alarms or timers')
		: $count == 1 ? _ui_protocol_ui('1 reminder')
		: sprintf('%d %s', $count, _ui_protocol_ui('reminders'));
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
	$UI_PROTOCOL_REMINDERS_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_REMINDERS_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('reminders', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No alarms or timers'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("reminder_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text($rows[$index], $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'reminders.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_reminders_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_REMINDERS_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_REMINDERS_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_REMINDERS_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_reminders_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'reminders.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'reminders') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_reminders_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'reminders') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_reminders_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'reminders',
	title => 'Reminders',
	source => sub { return _ui_protocol_reminders_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_reminders_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_reminders_action($message);
	},
);

1;

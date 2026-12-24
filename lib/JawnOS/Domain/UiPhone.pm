package subs;

# UiPhone: the Phone app's protocol screen.
#
# It reads the latest phone appointments through Manager::_phone_recent_calls()
# (the same rows the Recent pane and the spoken "who called" answer use),
# lists each call with its type, duration and relative time and re-reads on
# Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_PHONE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_phone_view {
	return \%UI_PROTOCOL_PHONE_VIEW;
}

sub _ui_protocol_phone_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_phone_label {
	my ($value) = @_;
	my $name = _ui_protocol_phone_clean($value);
	return '' unless length $name;
	local $@;
	my $formatted = eval { &subs::format_name($name) };
	return _ui_protocol_phone_clean(defined $formatted && length $formatted ? $formatted : $name);
}

sub _ui_protocol_phone_ago {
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

sub _ui_protocol_phone_source {
	local $@;
	my $calls = eval { &Manager::_phone_recent_calls() } || [];
	my @rows;
	foreach my $call (@{ ref $calls eq 'ARRAY' ? $calls : [] }) {
		next unless ref $call eq 'HASH';
		my $app = _ui_protocol_phone_clean($call->{'app'});
		$app = 'phone' unless length $app;
		my $name = _ui_protocol_phone_label($app);
		$name = $app unless length $name;
		my $number = _ui_protocol_phone_clean($call->{'account'});
		my $type = _ui_protocol_phone_clean($call->{'type'});
		my $when = defined $call->{'timestamp'} ? "$call->{'timestamp'}" : '0';
		$when = 0 unless $when =~ /^\d+$/;
		my $duration = int($call->{'duration'} || 0);
		push @rows, {
			uuid => defined $call->{'uuid'} ? "$call->{'uuid'}" : '',
			name => $name,
			number => $number,
			when => int($when),
			type => $type,
			duration => $duration,
			missed => lc($type) eq 'cancel' ? 1 : 0,
		};
	}
	return {
		ok => 1,
		calls => \@rows,
		now => int(time() * 1000),
		scroll => int($UI_PROTOCOL_PHONE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_phone_line {
	my ($entry, $now_ms) = @_;
	return '' unless ref $entry eq 'HASH';
	my $name = defined $entry->{'name'} ? "$entry->{'name'}" : '';
	my $number = _ui_protocol_phone_clean($entry->{'number'});
	my $type = lc(_ui_protocol_phone_clean($entry->{'type'}));
	my $label = $type eq 'cancel' ? _ui_protocol_ui('missed')
		: $type eq 'call' ? _ui_protocol_ui('call')
		: $type;
	my $line = $name;
	$line .= sprintf(' (%s)', $number) if length $name && length $number;
	$line .= ' - ' . $label if length $line && length $label;
	my $duration = int($entry->{'duration'} || 0);
	$line .= sprintf(' - %ds', $duration) if length $line && $duration > 0;
	my $when = int($entry->{'when'} || 0);
	$line .= ' - ' . _ui_protocol_phone_ago($when, $now_ms) if length $line && $when > 0;
	return $line;
}

sub _ui_protocol_phone_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $calls = ref $state->{'calls'} eq 'ARRAY' ? $state->{'calls'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$calls};
	my $count = scalar @rows;
	my $missed = scalar grep { ($_->{'missed'} // 0) } @rows;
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
			_ui_protocol_ui('Phone'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No recent calls')
		: $count == 1 ? _ui_protocol_ui('1 recent call')
		: sprintf('%d %s', $count, _ui_protocol_ui('recent calls'));
	$count_text .= sprintf(', %d %s', $missed, _ui_protocol_ui('missed')) if $missed > 0;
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
	$UI_PROTOCOL_PHONE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_PHONE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('calls', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No recent calls'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $now_ms = defined $state->{'now'} && "$state->{'now'}" =~ /^\d+$/
			? int($state->{'now'}) : int(time() * 1000);
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("call_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_phone_line($rows[$index], $now_ms), $text_w - 20, 1),
				$rows[$index]->{'missed'} ? '#f0c060' : '#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'phone.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_phone_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_PHONE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_PHONE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_PHONE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_phone_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'phone.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'calls') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_phone_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'calls') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_phone_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'phone',
	title => 'Phone',
	source => sub { return _ui_protocol_phone_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_phone_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_phone_action($message);
	},
);

1;

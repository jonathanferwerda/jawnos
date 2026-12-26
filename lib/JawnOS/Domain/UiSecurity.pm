package subs;

# UiSecurity: the Security app's protocol screen.
#
# It reads subs::security_overview(), which keeps the fingerprint/private gate:
# when the gate is closed the screen shows the locked line and no rows; when
# open it lists the house lock, lockdown, paired devices, waiting requests,
# recovery, key shares and rotation.  It scrolls with the wheel and keys and
# re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_SECURITY_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_security_view {
	return \%UI_PROTOCOL_SECURITY_VIEW;
}

sub _ui_protocol_security_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_security_source {
	local $@;
	my $overview = eval { &subs::security_overview() };
	$overview = { ok => 0, locked => 1, items => [] } unless ref $overview eq 'HASH';
	my @items;
	foreach my $entry (@{ ref $overview->{'items'} eq 'ARRAY' ? $overview->{'items'} : [] }) {
		next unless ref $entry eq 'HASH';
		my $label = _ui_protocol_security_clean($entry->{'label'});
		next unless length $label;
		push @items, {
			key => _ui_protocol_security_clean($entry->{'key'}),
			label => $label,
			value => _ui_protocol_security_clean($entry->{'value'}),
		};
	}
	return {
		ok => $overview->{'ok'} ? 1 : 0,
		locked => $overview->{'locked'} ? 1 : 0,
		reason => _ui_protocol_security_clean($overview->{'reason'}),
		items => \@items,
		scroll => int($UI_PROTOCOL_SECURITY_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_security_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $label = _ui_protocol_security_clean($entry->{'label'});
	my $value = _ui_protocol_security_clean($entry->{'value'});
	return length $label && length $value ? $label . ': ' . $value : $label;
}

sub _ui_protocol_security_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $rows_in = ref $state->{'items'} eq 'ARRAY' ? $state->{'items'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$rows_in};
	my $locked = $state->{'locked'} ? 1 : 0;
	my $count = $locked ? 0 : scalar @rows;
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my @out = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Security'), '#ffffff', 2),
	);
	my $count_text = $locked ? _ui_protocol_ui('Locked')
		: !$count ? _ui_protocol_ui('No security readings')
		: $count == 1 ? _ui_protocol_ui('1 item')
		: sprintf('%d %s', $count, _ui_protocol_ui('items'));
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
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
	$UI_PROTOCOL_SECURITY_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_SECURITY_VIEW{'scroll_max'} = $scroll_max;

	push @out, ui_protocol_list('security', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if ($locked) {
		my $reason = length $state->{'reason'} ? $state->{'reason'} : _ui_protocol_ui('Security is locked');
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			ui_protocol_fit_text($reason, $text_w - 16, 1), '#8c96a5', 1, clip => $clip);
	}
	elsif (!$count) {
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No security readings'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @out, ui_protocol_text("item_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_security_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'security.refresh', radius => 6);
	return \@out;
}

sub _ui_protocol_security_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_SECURITY_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_SECURITY_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_SECURITY_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_security_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'security.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'security') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_security_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'security') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_security_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'security',
	title => 'Security',
	source => sub { return _ui_protocol_security_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_security_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_security_action($message);
	},
);

1;

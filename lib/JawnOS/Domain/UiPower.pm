package subs;

# UiPower: the house power and battery protocol screen.
#
# It reads the power supply through subs::power_battery_read() (sysfs on the
# box, the bridge sample on the phone) and shows the charge, state, AC and
# readings, re-reading on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

sub _ui_protocol_power_source {
	local $@;
	my $battery = eval { &subs::power_battery_read() };
	$battery = ref $battery eq 'HASH' ? $battery : {};
	my $present = $battery->{'present'} ? 1 : 0;
	my $status = defined $battery->{'status'} ? lc "$battery->{'status'}" : '';
	my $percentage = defined $battery->{'percentage'} ? int($battery->{'percentage'} + 0.5) : undef;
	$percentage = 0 if defined $percentage && $percentage < 0;
	$percentage = 100 if defined $percentage && $percentage > 100;
	return {
		present => $present,
		ac => $battery->{'ac'} ? 1 : 0,
		percentage => $percentage,
		status => $status,
		estimated => $battery->{'estimated'} ? 1 : 0,
		voltage => defined $battery->{'voltage'} ? $battery->{'voltage'} + 0 : undef,
		temperature => defined $battery->{'temperature'} ? $battery->{'temperature'} + 0 : undef,
		charge_eta => defined $battery->{'charge_eta'} ? int($battery->{'charge_eta'}) : undef,
		discharge_eta => defined $battery->{'discharge_eta'} ? int($battery->{'discharge_eta'}) : undef,
		source => defined $battery->{'source'} ? "$battery->{'source'}" : '',
	};
}

sub _ui_protocol_power_state_text {
	my ($state) = @_;
	return _ui_protocol_ui('No battery') unless $state->{'present'};
	my $status = defined $state->{'status'} ? lc "$state->{'status'}" : '';
	return _ui_protocol_ui('Charging') if $status eq 'charging';
	return _ui_protocol_ui('Discharging') if $status eq 'discharging';
	return _ui_protocol_ui('Full') if $status eq 'full';
	return _ui_protocol_ui('Not charging') if $status eq 'not charging';
	return $state->{'ac'} ? _ui_protocol_ui('Plugged in') : _ui_protocol_ui('On battery');
}

sub _ui_protocol_power_eta {
	my ($seconds) = @_;
	$seconds = int($seconds || 0);
	$seconds = 0 if $seconds < 0;
	my $hours = int($seconds / 3600);
	my $minutes = int(($seconds % 3600) / 60);
	return sprintf('%dh %02dm', $hours, $minutes) if $hours > 0;
	return sprintf('%dm', $minutes);
}

sub _ui_protocol_power_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 20);
	$pad = 10 if $pad < 10;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my $present = $state->{'present'} ? 1 : 0;
	my $percentage = defined $state->{'percentage'} ? int($state->{'percentage'}) : undef;
	my $pct_text = $present && defined $percentage ? sprintf('%d%%', $percentage) : '--';

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Power'), '#ffffff', 2),
	);
	my $scale = int($w / 200);
	$scale = 2 if $scale < 2;
	$scale = 6 if $scale > 6;
	my $pct_size = ui_protocol_text_size($pct_text, $scale);
	my $pct_y = $pad + 26;
	push @items, ui_protocol_text('percentage',
		[ int(($w - $pct_size->[0]) / 2), $pct_y, $pct_size->[0], $pct_size->[1] ],
		$pct_text, $present ? '#ffffff' : '#8c96a5', $scale);

	my $state_text = _ui_protocol_power_state_text($state);
	my $state_y = $pct_y + $pct_size->[1] + 8;
	push @items, ui_protocol_text('state', [ $pad, $state_y, $text_w, 10 ],
		$state_text, '#a0afc3', 1);

	my @detail;
	push @detail, sprintf('%s: %s', _ui_protocol_ui('AC online'),
		$state->{'ac'} ? _ui_protocol_ui('yes') : _ui_protocol_ui('no'));
	if ($present && defined $state->{'voltage'}) {
		push @detail, sprintf('%.2f V', $state->{'voltage'});
	}
	if ($present && defined $state->{'temperature'}) {
		push @detail, sprintf('%.1f C', $state->{'temperature'});
	}
	if ($present && defined $state->{'charge_eta'}) {
		push @detail, sprintf('%s %s', _ui_protocol_ui('Ready in'),
			_ui_protocol_power_eta($state->{'charge_eta'}));
	}
	elsif ($present && defined $state->{'discharge_eta'}) {
		push @detail, sprintf('%s %s', _ui_protocol_power_eta($state->{'discharge_eta'}),
			_ui_protocol_ui('left'));
	}
	if ($state->{'estimated'}) {
		push @detail, _ui_protocol_ui('estimated');
	}
	my $detail_y = $state_y + 16;
	my $line_h = 12;
	for my $index (0 .. $#detail) {
		my $y = $detail_y + $index * $line_h;
		last if $y > $h - $pad - 34;
		push @items, ui_protocol_text("detail_$index",
			[ $pad, $y, $text_w, 10 ],
			ui_protocol_fit_text($detail[$index], $text_w, 1), '#ffffff', 1);
	}

	my $button_h = 28;
	push @items, ui_protocol_button('refresh',
		[ $pad, $h - $pad - $button_h, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'power.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_power_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'power.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'power',
	title => 'Power',
	source => sub { return _ui_protocol_power_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_power_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_power_action($message);
	},
);

1;

package subs;

# UiProcesses: the Process Monitor app's protocol screen.
#
# Read-only host-load glance: load average, available/total memory and uptime,
# read through JawnOS::Platform::Process (the same /proc reader the web
# Process Monitor uses) but without the remote-machine relay or the raw pid
# table. Re-reads on Refresh. Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

sub _ui_protocol_processes_uptime_text {
	my ($seconds) = @_;
	return _ui_protocol_ui('unknown') unless defined $seconds && $seconds =~ /^\d+(?:\.\d+)?$/;
	$seconds = int($seconds);
	my $days = int($seconds / 86400);
	my $hours = int(($seconds % 86400) / 3600);
	my $minutes = int(($seconds % 3600) / 60);
	return sprintf('%dd %dh', $days, $hours) if $days > 0;
	return sprintf('%dh %dm', $hours, $minutes) if $hours > 0;
	return sprintf('%dm', $minutes) if $minutes > 0;
	return sprintf('%ds', $seconds);
}

sub _ui_protocol_processes_mem_text {
	my ($total_kb, $available_kb) = @_;
	$total_kb = int($total_kb || 0);
	$available_kb = int($available_kb || 0);
	return _ui_protocol_ui('unavailable') if $total_kb <= 0;
	my $format = sub {
		my ($kb) = @_;
		return sprintf('%.1f GB', $kb / 1024 / 1024) if $kb >= 1024 * 1024;
		return sprintf('%d MB', int($kb / 1024));
	};
	return sprintf('%s %s / %s',
		$format->($available_kb), _ui_protocol_ui('available of'), $format->($total_kb));
}

sub _ui_protocol_processes_source {
	local $@;
	my $gather = eval {
		require JawnOS::Platform::Process;
		my $mem = JawnOS::Platform::Process::meminfo();
		my $load = JawnOS::Platform::Process::loadavg();
		my $up = JawnOS::Platform::Process::uptime();
		{ mem => $mem, load => $load, up => $up };
	};
	$gather = {} unless ref $gather eq 'HASH';

	my $mem = ref $gather->{'mem'} eq 'HASH' ? $gather->{'mem'} : {};
	my $total_kb = int($mem->{'total'} || 0);
	my $available_kb = int($mem->{'available'} || $mem->{'mem_available'} || 0);

	my $load = $gather->{'load'};
	my @parts;
	if (ref $load eq 'ARRAY') {
		@parts = grep { defined && !ref } @{$load}[0 .. 2];
	}
	elsif (ref $load eq 'HASH') {
		my $avg = $load->{'avg'} || $load->{'loadavg'} || $load->{'load'};
		if (ref $avg eq 'ARRAY') {
			@parts = grep { defined && !ref } @{$avg}[0 .. 2];
		}
		else {
			@parts = grep { defined && !ref }
				($load->{'load1'}, $load->{'load5'}, $load->{'load15'});
		}
	}
	elsif (defined $load && !ref $load) {
		@parts = ($load);
	}
	my $load_text = @parts
		? join(' ', map { sprintf('%.2f', $_ + 0) } @parts)
		: '—';

	my $up = $gather->{'up'};
	$up = undef if defined $up && $up =~ /^-?\d+$/ && $up < 0;   # Android denies uptime
	my $uptime_text = _ui_protocol_processes_uptime_text($up);
	my $mem_text = _ui_protocol_processes_mem_text($total_kb, $available_kb);

	return {
		ok => 1,
		load_text => $load_text,
		mem_text => $mem_text,
		uptime_text => $uptime_text,
		scroll => 0,
	};
}

sub _ui_protocol_processes_screen {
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

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Process Monitor'), '#ffffff', 2),
	);

	my $y = $pad + 30;
	my $row_h = 22;
	my @rows = (
		[ 'load',    _ui_protocol_ui('Load') . ': ' . (defined $state->{'load_text'} ? $state->{'load_text'} : '—') ],
		[ 'memory',  _ui_protocol_ui('Memory') . ': ' . (defined $state->{'mem_text'} ? $state->{'mem_text'} : '—') ],
		[ 'uptime',  _ui_protocol_ui('Uptime') . ': ' . (defined $state->{'uptime_text'} ? $state->{'uptime_text'} : '—') ],
	);
	foreach my $row (@rows) {
		push @items, ui_protocol_text($row->[0], [ $pad, $y, $text_w, 14 ],
			ui_protocol_fit_text($row->[1], $text_w, 1), '#ffffff', 1);
		$y += $row_h;
	}

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'process_monitor.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_processes_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'process_monitor.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'process_monitor',
	title => 'Process Monitor',
	source => sub { return _ui_protocol_processes_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_processes_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_processes_action($message);
	},
);

1;

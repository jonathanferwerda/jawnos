package subs;

# UiStage: the Stage app's protocol screen.
#
# It reads the stored scene catalogue and device registry through
# JawnOS::Stage::Store::stage_scene_list() and
# JawnOS::Stage::Devices::stage_device_list(), lists each scene with its room
# and mode, shows the device count and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_STAGE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_stage_view {
	return \%UI_PROTOCOL_STAGE_VIEW;
}

sub _ui_protocol_stage_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_stage_label {
	my ($value) = @_;
	my $name = _ui_protocol_stage_clean($value);
	return '' unless length $name;
	local $@;
	my $formatted = eval { &subs::format_name($name) };
	return _ui_protocol_stage_clean(defined $formatted && length $formatted ? $formatted : $name);
}

sub _ui_protocol_stage_source {
	local $@;
	my $scenes = eval {
		require JawnOS::Stage::Store;
		&JawnOS::Stage::Store::stage_scene_list();
	} || [];
	my $devices = eval {
		require JawnOS::Stage::Devices;
		&JawnOS::Stage::Devices::stage_device_list();
	} || [];
	my @scene_rows;
	foreach my $scene (@{ ref $scenes eq 'ARRAY' ? $scenes : [] }) {
		next unless ref $scene eq 'HASH';
		my $name = _ui_protocol_stage_clean($scene->{'name'});
		next unless length $name;
		push @scene_rows, {
			name => $name,
			room => _ui_protocol_stage_clean($scene->{'room'}),
			mode => _ui_protocol_stage_clean($scene->{'mode'}),
			kind => _ui_protocol_stage_clean($scene->{'kind'}),
		};
	}
	my $device_count = scalar grep {
		ref $_ eq 'HASH' && length _ui_protocol_stage_clean($_->{'name'})
	} @{ ref $devices eq 'ARRAY' ? $devices : [] };
	return {
		ok => 1,
		scenes => \@scene_rows,
		devices => $device_count,
		scroll => int($UI_PROTOCOL_STAGE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_stage_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $line = _ui_protocol_stage_label($entry->{'name'});
	my $room = _ui_protocol_stage_clean($entry->{'room'});
	my $mode = _ui_protocol_stage_clean($entry->{'mode'});
	$line .= ' - ' . $room if length $line && length $room;
	$line .= ' (' . $mode . ')' if length $line && length $mode;
	return $line;
}

sub _ui_protocol_stage_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $scenes = ref $state->{'scenes'} eq 'ARRAY' ? $state->{'scenes'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$scenes};
	my $count = scalar @rows;
	my $device_count = int($state->{'devices'} || 0);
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
			_ui_protocol_ui('Stage'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No scenes')
		: $count == 1 ? _ui_protocol_ui('1 scene')
		: sprintf('%d %s', $count, _ui_protocol_ui('scenes'));
	my $y = $pad + 20;
	push @items, ui_protocol_text('count', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);
	$y += 10;
	my $device_text = !$device_count ? _ui_protocol_ui('No devices')
		: $device_count == 1 ? _ui_protocol_ui('1 device')
		: sprintf('%d %s', $device_count, _ui_protocol_ui('devices'));
	push @items, ui_protocol_text('devices', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($device_text, $text_w, 1), '#a0afc3', 1);
	$y += 10;

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $y + 2;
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
	$UI_PROTOCOL_STAGE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_STAGE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('scenes', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No scenes'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("scene_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_stage_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'stage.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_stage_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_STAGE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_STAGE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_STAGE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_stage_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'stage.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'scenes') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_stage_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'scenes') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_stage_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'stage',
	title => 'Stage',
	source => sub { return _ui_protocol_stage_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_stage_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_stage_action($message);
	},
);

1;

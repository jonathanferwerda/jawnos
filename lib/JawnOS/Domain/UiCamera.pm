package subs;

# UiCamera: the Camera app's protocol screen.
#
# It reads the unclaimed media waiting on the Camera app through the unclaimed
# Camera appointments (app=camera, source=unclaimed), lists each file with its
# type and newest first and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

use JSON::PP ();

our %UI_PROTOCOL_CAMERA_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_camera_view {
	return \%UI_PROTOCOL_CAMERA_VIEW;
}

sub _ui_protocol_camera_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_camera_source {
	local $@;
	my $holders = eval {
		&subs::db_select('appointments', undef, { app => 'camera', source => 'unclaimed' })->hashes;
	} || [];
	my @items;
	foreach my $holder (@{ ref $holders eq 'ARRAY' ? $holders : [] }) {
		next unless ref $holder eq 'HASH';
		my $files = eval { JSON::PP->new->decode($holder->{'file'} // '') } || [];
		next unless ref $files eq 'ARRAY';
		foreach my $file (@{$files}) {
			next unless ref $file eq 'HASH';
			my $uuid = defined $file->{'uuid'} ? "$file->{'uuid'}" : '';
			next unless length $uuid;
			my $path = defined $file->{'f'} ? "$file->{'f'}" : '';
			my $name = '';
			if (length $path && $path =~ m{([^/]+)$}) {
				$name = "$1";
			}
			$name = _ui_protocol_camera_clean($file->{'label'}) unless length $name;
			next unless length $name;
			my $type = _ui_protocol_camera_clean($file->{'type'});
			if (!length $type) {
				my $guessed = eval { &subs::media_file_type($path) };
				$type = _ui_protocol_camera_clean($guessed);
			}
			$type = 'file' unless length $type;
			my $server_time = defined $file->{'server_time'} && "$file->{'server_time'}" =~ /^\d+$/
				? int($file->{'server_time'})
				: (defined $holder->{'server_time'} && "$holder->{'server_time'}" =~ /^\d+$/
					? int($holder->{'server_time'}) : 0);
			push @items, {
				file_uuid => $uuid,
				appt_uuid => defined $holder->{'uuid'} ? "$holder->{'uuid'}" : '',
				name => $name,
				type => $type,
				server_time => $server_time,
			};
		}
	}
	@items = sort { ($b->{'server_time'} || 0) <=> ($a->{'server_time'} || 0) } @items;
	return {
		ok => 1,
		items => \@items,
		scroll => int($UI_PROTOCOL_CAMERA_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_camera_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $name = defined $entry->{'name'} ? "$entry->{'name'}" : '';
	my $type = _ui_protocol_camera_clean($entry->{'type'});
	return length $name && length $type ? sprintf('%s - %s', $name, $type) : $name;
}

sub _ui_protocol_camera_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $items = ref $state->{'items'} eq 'ARRAY' ? $state->{'items'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$items};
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
			_ui_protocol_ui('Camera'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No unclaimed media')
		: $count == 1 ? _ui_protocol_ui('1 unclaimed item')
		: sprintf('%d %s', $count, _ui_protocol_ui('unclaimed items'));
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
	$UI_PROTOCOL_CAMERA_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_CAMERA_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('media', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No unclaimed media'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("item_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_camera_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'camera.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_camera_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_CAMERA_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_CAMERA_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_CAMERA_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_camera_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'camera.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'media') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_camera_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'media') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_camera_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'camera',
	title => 'Camera',
	source => sub { return _ui_protocol_camera_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_camera_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_camera_action($message);
	},
);

1;

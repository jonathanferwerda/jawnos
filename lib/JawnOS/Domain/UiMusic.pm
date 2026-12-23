package subs;

# UiMusic: the Music app's protocol screen.
#
# It reads the same Manager::music_transport_state() shape the Music window and
# the Sound taskbar widget use (the browser-written player cache), shows the
# track, artist/album, state and progress, and drives the transport through
# Manager::music_transport_local().  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

sub _ui_protocol_music_time {
	my ($seconds) = @_;
	$seconds = 0 unless defined $seconds && $seconds =~ /^-?\d+(?:\.\d+)?$/;
	$seconds = int($seconds);
	$seconds = 0 if $seconds < 0;
	return sprintf('%d:%02d', int($seconds / 60), $seconds % 60);
}

sub _ui_protocol_music_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
	);
	my $playing = $state->{'playing'} ? 1 : 0;
	my $has_track = length($state->{'title'} // '') || length($state->{'file'} // '');
	my $title_text = length($state->{'title'} // '')
		? "$state->{'title'}"
		: _ui_protocol_ui('Nothing playing');
	my $title_scale = int($w / 240);
	$title_scale = 1 if $title_scale < 1;
	$title_scale = 3 if $title_scale > 3;
	if ($title_scale > 1
		&& ui_protocol_text_size($title_text, $title_scale)->[0] > $w - $pad * 2) {
		$title_scale = 1;
	}
	my $title_size = ui_protocol_text_size($title_text, $title_scale);
	my $y = $pad;
	push @items, ui_protocol_text('title',
		[ $pad, $y, $w - $pad * 2, $title_size->[1] ],
		ui_protocol_fit_text($title_text, $w - $pad * 2, $title_scale),
		length($state->{'title'} // '') ? '#ffffff' : '#8c96a5', $title_scale);
	$y += $title_size->[1] + 8;

	my @meta = grep { defined $_ && length $_ } ($state->{'artist'}, $state->{'album'});
	my $meta_text = @meta ? join(' - ', @meta) : _ui_protocol_ui('No track playing');
	push @items, ui_protocol_text('artist',
		[ $pad, $y, $w - $pad * 2, 7 ],
		ui_protocol_fit_text($meta_text, $w - $pad * 2, 1), '#a0afc3', 1);
	$y += 16;

	my $status = _ui_protocol_ui('Stopped');
	if ($has_track) {
		$status = $playing ? _ui_protocol_ui('Playing') : _ui_protocol_ui('Paused');
	}
	push @items, ui_protocol_text('status',
		[ $pad, $y, $w - $pad * 2, 7 ], $status,
		$playing ? '#60c080' : '#a0afc3', 1);
	$y += 16;

	my $current = $state->{'currentTime'} || 0;
	my $duration = $state->{'duration'} || 0;
	$current = 0 unless $current =~ /^-?\d+(?:\.\d+)?$/;
	$duration = 0 unless $duration =~ /^-?\d+(?:\.\d+)?$/;
	$current = 0 if $current < 0;
	$duration = 0 if $duration < 0;
	my $bar_w = $w - $pad * 2;
	my $bar_h = 8;
	push @items, ui_protocol_panel('progress_track', [ $pad, $y, $bar_w, $bar_h ],
		'#1c2635', radius => 4);
	if ($duration > 0) {
		my $ratio = $current / $duration;
		$ratio = 0 if $ratio < 0;
		$ratio = 1 if $ratio > 1;
		my $fill_w = int($bar_w * $ratio);
		$fill_w = 1 if $fill_w < 1 && $ratio > 0;
		push @items, ui_protocol_panel('progress_fill', [ $pad, $y, $fill_w, $bar_h ],
			'#3b7ddd', radius => 4) if $fill_w > 0;
	}
	$y += $bar_h + 6;
	push @items, ui_protocol_text('time', [ $pad, $y, $bar_w, 7 ],
		sprintf('%s / %s', _ui_protocol_music_time($current), _ui_protocol_music_time($duration)),
		'#a0afc3', 1);

	my $button_h = $h < 220 ? 26 : 30;
	my $gap = 8;
	my $button_y = $h - $pad - $button_h;
	my @buttons = (
		[ 'prev', _ui_protocol_ui('Prev'), 'music.prev' ],
		[ 'play', $playing ? _ui_protocol_ui('Pause') : _ui_protocol_ui('Play'), 'music.toggle' ],
		[ 'next', _ui_protocol_ui('Next'), 'music.next' ],
		[ 'refresh', _ui_protocol_ui('Refresh'), 'music.refresh' ],
	);
	my $avail = $w - $pad * 2 - $gap * (scalar(@buttons) - 1);
	my $button_w = int($avail / scalar @buttons);
	$button_w = 40 if $button_w < 40;
	my $bx = $pad;
	foreach my $button (@buttons) {
		push @items, ui_protocol_button($button->[0],
			[ $bx, $button_y, $button_w, $button_h ],
			$button->[1], '#233044', '#ffffff', $button->[2], radius => 6);
		$bx += $button_w + $gap;
	}
	return \@items;
}

sub _ui_protocol_music_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	if ($value eq 'music.refresh' || $target eq 'refresh') {
		return { handled => 1, force => 1 };
	}
	my %ops = (
		'music.prev' => 'prev',
		'music.next' => 'next',
		'music.toggle' => 'toggle',
		'music.play' => 'play',
		'music.pause' => 'pause',
		'music.stop' => 'stop',
	);
	return { handled => 0 } unless exists $ops{$value};
	my $op = $ops{$value};
	my $ok = 0;
	local $@;
	eval { $ok = &Manager::music_protocol_transport($op, {}) ? 1 : 0; };
	return { handled => 1, force => 1, ok => $ok };
}

ui_protocol_register(
	app => 'music',
	title => 'Music',
	source => sub {
		local $@;
		my $state = eval { &Manager::music_protocol_state() };
		return $state if ref $state eq 'HASH';
		return {
			ok => 0, playing => 0, title => '', artist => '', album => '',
			currentTime => 0, duration => 0,
		};
	},
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_music_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_music_action($message);
	},
);

1;

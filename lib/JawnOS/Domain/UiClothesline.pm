package subs;

# UiClothesline: the Clothesline app's protocol screen.
#
# It reads the app's stored clothesline document through
# subs::clothesline_app_setting(), lists each schedule with its plan and next
# date, shows whether it hangs on the clothesline and re-reads on Refresh.
# Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

use JSON::PP ();

our %UI_PROTOCOL_CLOTHESLINE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_clothesline_view {
	return \%UI_PROTOCOL_CLOTHESLINE_VIEW;
}

sub _ui_protocol_clothesline_source {
	local $@;
	my $raw = eval { &subs::clothesline_app_setting('clothesline') } // '';
	my $cl = eval { JSON::PP->new->decode($raw) } || {};
	$cl = {} unless ref $cl eq 'HASH';
	my $status = eval { &subs::clothesline_schedule_status($cl) } // '';
	my $cards = eval { &subs::clothesline_schedule_cards($cl) } || [];
	my @schedules;
	foreach my $card (@{ ref $cards eq 'ARRAY' ? $cards : [] }) {
		next unless ref $card eq 'HASH';
		my $say = defined $card->{'text'} && length "$card->{'text'}"
			? "$card->{'text'}"
			: (defined $card->{'say'} ? "$card->{'say'}" : '');
		next unless length $say;
		my $next = ref $card->{'next'} eq 'ARRAY'
			? [ map { "$_" } grep { defined $_ && length "$_" } @{$card->{'next'}} ]
			: [];
		push @schedules, {
			index => int($card->{'index'} || 0),
			say => $say,
			plans => defined $card->{'plans'} ? "$card->{'plans'}" : '',
			hours => defined $card->{'hours'} ? "$card->{'hours'}" : '',
			count => int($card->{'count'} || 0),
			first => defined $card->{'first'} ? "$card->{'first'}" : '',
			last => defined $card->{'last'} ? "$card->{'last'}" : '',
			next => $next,
		};
	}
	return {
		ok => 1,
		status => defined $status ? "$status" : '',
		schedules => \@schedules,
		hidden => $cl->{'hidden'} ? 1 : 0,
		anticipatory => defined $cl->{'anticipatory'} && length "$cl->{'anticipatory'}"
			? "$cl->{'anticipatory'}" : 'default',
		schedule => defined $cl->{'schedule'} ? "$cl->{'schedule'}" : '',
		scroll => int($UI_PROTOCOL_CLOTHESLINE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_clothesline_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $line = defined $entry->{'say'} ? "$entry->{'say'}" : '';
	my $plans = defined $entry->{'plans'} ? "$entry->{'plans'}" : '';
	$line .= ' - ' . $plans if length $line && length $plans;
	my $next = ref $entry->{'next'} eq 'ARRAY' && @{$entry->{'next'}} ? "$entry->{'next'}->[0]" : '';
	$line .= ' - ' . $next if length $line && length $next;
	return $line;
}

sub _ui_protocol_clothesline_screen {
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

	my $schedules = ref $state->{'schedules'} eq 'ARRAY' ? $state->{'schedules'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$schedules};
	my $count = scalar @rows;

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Clothesline'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No schedules')
		: $count == 1 ? _ui_protocol_ui('1 schedule')
		: sprintf('%d %s', $count, _ui_protocol_ui('schedules'));
	my $y = $pad + 20;
	push @items, ui_protocol_text('count', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);
	$y += 10;
	my $visibility = $state->{'hidden'}
		? _ui_protocol_ui('Hidden from the clothesline')
		: _ui_protocol_ui('Shown on the clothesline');
	push @items, ui_protocol_text('visibility', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($visibility, $text_w, 1),
		$state->{'hidden'} ? '#a0afc3' : '#ffffff', 1);
	$y += 10;
	my $status = defined $state->{'status'} && length "$state->{'status'}"
		? "$state->{'status'}" : _ui_protocol_ui('No schedules');
	push @items, ui_protocol_text('status', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($status, $text_w, 1), '#a0afc3', 1);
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
	$UI_PROTOCOL_CLOTHESLINE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_CLOTHESLINE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('schedules', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No schedules'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("schedule_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_clothesline_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'clothesline.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_clothesline_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_CLOTHESLINE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_CLOTHESLINE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_CLOTHESLINE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_clothesline_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'clothesline.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'schedules') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_clothesline_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'schedules') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_clothesline_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'clothesline',
	title => 'Clothesline',
	source => sub { return _ui_protocol_clothesline_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_clothesline_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_clothesline_action($message);
	},
);

1;

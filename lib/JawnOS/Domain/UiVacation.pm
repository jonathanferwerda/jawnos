package subs;

# UiVacation: the vacation mode protocol screen.
#
# It reads subs::vacation_status() for the active state and the stored
# periods, lists each period with its state (accepted/proposed/...) and
# re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;
use POSIX ();

our %UI_PROTOCOL_VACATION_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_vacation_view {
	return \%UI_PROTOCOL_VACATION_VIEW;
}

sub _ui_protocol_vacation_date {
	my ($ms, $zone) = @_;
	return '' unless defined $ms && !ref $ms;
	return "$ms" if "$ms" =~ /^\d{4}-\d{2}-\d{2}$/;
	return '' unless "$ms" =~ /^-?\d+(?:\.\d+)?$/;
	my $num = $ms + 0;
	return '' if $num <= 0;
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = $zone;
	POSIX::tzset();
	my @lt = localtime(int($num / 1000));
	if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
	POSIX::tzset();
	return sprintf('%04d-%02d-%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3]);
}

sub _ui_protocol_vacation_period {
	my ($p, $zone) = @_;
	return undef unless ref $p eq 'HASH';
	my $from = _ui_protocol_vacation_date($p->{'from'}, $zone);
	my $to = _ui_protocol_vacation_date($p->{'to'}, $zone);
	my $state = defined $p->{'state'} && length "$p->{'state'}" ? "$p->{'state'}" : 'accepted';
	return {
		uuid => defined $p->{'uuid'} ? "$p->{'uuid'}" : '',
		from => $from,
		to => $to,
		state => $state,
	};
}

sub _ui_protocol_vacation_source {
	local $@;
	my $status = eval { &subs::vacation_status() };
	$status = ref $status eq 'HASH' ? $status : {};
	my $zone = eval { &subs::clock_zone_house() };
	my @periods;
	foreach my $p (@{ ref $status->{'periods'} eq 'ARRAY' ? $status->{'periods'} : [] }) {
		my $row = _ui_protocol_vacation_period($p, $zone);
		push @periods, $row if $row;
	}
	my $current = _ui_protocol_vacation_period($status->{'current'}, $zone);
	my $next = _ui_protocol_vacation_period($status->{'next'}, $zone);
	return {
		active => $status->{'active'} ? 1 : 0,
		current => $current,
		next => $next,
		periods => \@periods,
		scroll => int($UI_PROTOCOL_VACATION_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_vacation_range {
	my ($period) = @_;
	return '' unless ref $period eq 'HASH';
	my $from = defined $period->{'from'} ? "$period->{'from'}" : '';
	my $to = defined $period->{'to'} ? "$period->{'to'}" : '';
	return $from if !length $to || $to eq $from;
	return length $from ? "$from - $to" : $to;
}

sub _ui_protocol_vacation_screen {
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

	my $active = $state->{'active'} ? 1 : 0;
	my $periods = ref $state->{'periods'} eq 'ARRAY' ? $state->{'periods'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$periods};
	my $count = scalar @rows;

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Vacation'), '#ffffff', 2),
	);
	my $status_text = $active ? _ui_protocol_ui('On vacation') : _ui_protocol_ui('Not on vacation');
	my $current_range = $active ? _ui_protocol_vacation_range($state->{'current'}) : '';
	$status_text .= "  $current_range" if length $current_range;
	push @items, ui_protocol_text('status', [ $pad, $pad + 20, $text_w, 10 ],
		ui_protocol_fit_text($status_text, $text_w, 1),
		$active ? '#f0c060' : '#a0afc3', 1);

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 36;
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
	$UI_PROTOCOL_VACATION_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_VACATION_VIEW{'scroll_max'} = $scroll_max;

	my $count_text = !$count ? _ui_protocol_ui('No vacation periods')
		: $count == 1 ? _ui_protocol_ui('1 period')
		: sprintf('%d %s', $count, _ui_protocol_ui('periods'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 32, $text_w, 7 ],
		$count_text, '#8c96a5', 1);

	push @items, ui_protocol_list('periods', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No vacation periods'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $index = 0;
		for my $period (@rows) {
			my $range = _ui_protocol_vacation_range($period);
			my $line = length $range
				? sprintf('%s (%s)', $range, $period->{'state'})
				: "$period->{'state'}";
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("period_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text($line, $text_w - 20, 1),
				($period->{'state'} // '') eq 'accepted' ? '#ffffff' : '#a0afc3',
				1, clip => $clip);
			$index++;
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'vacation.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_vacation_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_VACATION_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_VACATION_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_VACATION_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_vacation_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'vacation.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'periods') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_vacation_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'periods') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_vacation_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'vacation',
	title => 'Vacation',
	source => sub { return _ui_protocol_vacation_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_vacation_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_vacation_action($message);
	},
);

1;

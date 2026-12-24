package subs;

# UiEngines: the engine supervisors' protocol screen.
#
# It reads the two supervisor status rows (perl/Audio.pl and perl/Video.pl)
# through subs::engine_status_report(), lists each engine with its running or
# stale state and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_ENGINES_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_engines_view {
	return \%UI_PROTOCOL_ENGINES_VIEW;
}

sub _ui_protocol_engines_source {
	local $@;
	my $rows = eval { &subs::engine_status_report() } || [];
	my @engines;
	foreach my $row (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
		next unless ref $row eq 'HASH';
		my $name = defined $row->{'name'} && length "$row->{'name'}"
			? "$row->{'name'}"
			: (defined $row->{'kind'} && length "$row->{'kind'}" ? ucfirst "$row->{'kind'}" : 'Engine');
		my $present = $row->{'present'} ? 1 : 0;
		my $running = $row->{'running'} ? 1 : 0;
		my $stale = $row->{'stale'} ? 1 : 0;
		my $corrupt = $row->{'corrupt'} ? 1 : 0;
		my $state = !$present ? 'no status'
			: $corrupt ? 'corrupt'
			: $running ? ($stale ? 'stale' : 'running')
			: 'stopped';
		push @engines, {
			name => $name,
			state => $state,
			running => $running,
			stale => $stale,
			pid => defined $row->{'pid'} ? int($row->{'pid'}) : undef,
			restarts => defined $row->{'restarts'} ? int($row->{'restarts'}) : undef,
			error => defined $row->{'last_error'} ? "$row->{'last_error'}" : '',
		};
	}
	return {
		engines => \@engines,
		scroll => int($UI_PROTOCOL_ENGINES_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_engines_line {
	my ($engine) = @_;
	return '' unless ref $engine eq 'HASH';
	my $name = defined $engine->{'name'} ? "$engine->{'name'}" : 'Engine';
	my $state = defined $engine->{'state'} ? "$engine->{'state'}" : 'unknown';
	my $line = sprintf('%s - %s', $name, $state);
	$line .= sprintf(' (pid %d)', $engine->{'pid'}) if defined $engine->{'pid'};
	$line .= sprintf(', %d %s', $engine->{'restarts'}, _ui_protocol_ui('restarts'))
		if defined $engine->{'restarts'} && $engine->{'restarts'} > 0;
	return $line;
}

sub _ui_protocol_engines_screen {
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

	my $engines = ref $state->{'engines'} eq 'ARRAY' ? $state->{'engines'} : [];
	my $count = scalar grep { ref $_ eq 'HASH' } @{$engines};

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Engines'), '#ffffff', 2),
	);
	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 24;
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
	$UI_PROTOCOL_ENGINES_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_ENGINES_VIEW{'scroll_max'} = $scroll_max;

	my $count_text = !$count ? _ui_protocol_ui('No engines')
		: $count == 1 ? _ui_protocol_ui('1 engine')
		: sprintf('%d %s', $count, _ui_protocol_ui('engines'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		$count_text, '#a0afc3', 1);

	push @items, ui_protocol_list('engines', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No engines'), '#8c96a5', 1, clip => $clip);
	}
	else {
		my $index = 0;
		for my $engine (@{$engines}) {
			next unless ref $engine eq 'HASH';
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("engine_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_engines_line($engine), $text_w - 20, 1),
				$engine->{'state'} && $engine->{'state'} ne 'running' ? '#f0c060' : '#ffffff',
				1, clip => $clip);
			$index++;
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'engines.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_engines_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_ENGINES_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_ENGINES_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_ENGINES_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_engines_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'engines.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'engines') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_engines_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'engines') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_engines_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'engines',
	title => 'Engines',
	source => sub { return _ui_protocol_engines_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_engines_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_engines_action($message);
	},
);

1;

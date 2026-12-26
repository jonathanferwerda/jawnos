package subs;

# UiApptStats: the appointment statistics protocol screen. Picks the busiest
# tracked app from the whole-house rollup (appointment_rollup '__president'),
# then reads its today/week/month/year periods through
# appointment_statistics_for(). Read-only list.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_APPT_STATS_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_appt_stats_view { return \%UI_PROTOCOL_APPT_STATS_VIEW; }

sub _ui_protocol_appt_stats_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_appt_stats_source {
	local $@;
	my $roll = eval { &subs::appointment_rollup('__president') };
	my $activity = (ref $roll eq 'HASH' && ref $roll->{'activity'} eq 'HASH') ? $roll->{'activity'} : {};
	my $top = '';
	my $topc = 0;
	foreach my $app (keys %{$activity}) {
		my $c = int((ref $activity->{$app} eq 'HASH' ? $activity->{$app}{'count'} : 0) || 0);
		if ($c > $topc) { $topc = $c; $top = "$app"; }
	}
	my @periods;
	if (length $top) {
		my $stats = eval { &subs::appointment_statistics_for($top) };
		if (ref $stats eq 'HASH' && ref $stats->{'periods'} eq 'ARRAY') {
			foreach my $p (@{$stats->{'periods'}}) {
				next unless ref $p eq 'HASH';
				my $label = _ui_protocol_appt_stats_clean($p->{'label'} || $p->{'key'});
				next unless length $label;
				my $count = int($p->{'count'} || 0);
				my $mins = int(int($p->{'duration'} || 0) / 60000);
				my $durs = $mins < 60 ? "${mins}m" : sprintf('%dh %dm', int($mins / 60), $mins % 60);
				push @periods, { line => "$label: $count appointments ($durs)" };
			}
		}
	}
	return { ok => 1, app => $top, periods => \@periods,
		scroll => int($UI_PROTOCOL_APPT_STATS_VIEW{'scroll'} || 0) };
}

sub _ui_protocol_appt_stats_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480; $w = 240 if $w < 240;
	my $h = int($height || 0) || 320; $h = 180 if $h < 180;
	my $pad = int($w / 24); $pad = 12 if $pad < 12; $pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;
	my $all = ref $state->{'periods'} eq 'ARRAY' ? $state->{'periods'} : [];
	my @rows = grep { ref $_ eq 'HASH' && length _ui_protocol_appt_stats_clean($_->{'line'}) } @{$all};

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_text('title', [$pad, $pad, $text_w, 14], _ui_protocol_ui('Appointment stats'), '#ffffff', 2),
	);
	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 24;
	my $list_h = $button_y - $pad - $list_y; $list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8; $viewport = 1 if $viewport < 1;
	my $scroll_max = scalar(@rows) * $row_h - $viewport; $scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0; $scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_APPT_STATS_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_APPT_STATS_VIEW{'scroll_max'} = $scroll_max;

	my $count = scalar @rows;
	my $count_text = !$count ? _ui_protocol_ui('No statistics')
		: $count == 1 ? _ui_protocol_ui('1 period')
		: sprintf('%d %s', $count, _ui_protocol_ui('periods'));
	push @items, ui_protocol_text('count', [$pad, $pad + 20, $text_w, 7], $count_text, '#a0afc3', 1);
	push @items, ui_protocol_list('periods', [$pad, $list_y, $text_w, $list_h],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [$pad + 2, $list_y + 2, $text_w - 10, $list_h - 4];
	if (!$count) {
		push @items, ui_protocol_text('empty', [$pad + 8, $list_y + 10, $text_w - 16, 7],
			_ui_protocol_ui('No appointment statistics'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $line = _ui_protocol_appt_stats_clean($rows[$index]{'line'});
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("period_$index", [$pad + 6, $y, $text_w - 20, $row_h - 4],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}
	push @items, ui_protocol_button('refresh', [$pad, $button_y, 110, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'appt_stats.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_appt_stats_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_APPT_STATS_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_APPT_STATS_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0; $next = $max if $next > $max;
	$UI_PROTOCOL_APPT_STATS_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_appt_stats_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind) && ($value eq 'appt_stats.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'periods') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1; $notches = 1 if $notches < 1;
		return _ui_protocol_appt_stats_scroll(($delta >= 0 ? 24 : -24) * $notches);
	}
	if ($kind eq 'key' && $target eq 'periods') {
		my %steps = ( Down => 24, Up => -24, PageDown => 96, PageUp => -96, Home => -999999, End => 999999 );
		return _ui_protocol_appt_stats_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'appt_stats',
	title => 'Appointment stats',
	source => sub { return _ui_protocol_appt_stats_source(); },
	screen => sub { my ($s, $w, $h) = @_; return _ui_protocol_appt_stats_screen($s, $w, $h); },
	action => sub { my ($m) = @_; return _ui_protocol_appt_stats_action($m); },
);

1;

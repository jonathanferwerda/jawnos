package subs;

# UiEvalReports: the sealed evaluation history reports protocol screen.
# Reads decrypted report bodies through subs::evaluation_history_reports()
# (newest first, the __president house/Guide ledger by default). Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_EVAL_REPORTS_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_eval_reports_view { return \%UI_PROTOCOL_EVAL_REPORTS_VIEW; }

sub _ui_protocol_eval_reports_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_eval_reports_source {
	local $@;
	my $rows = eval { &subs::evaluation_history_reports(undef, 20) };
	$rows = [] unless ref $rows eq 'ARRAY';
	my @reports;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $headline = $row->{'headline'};
		$headline = $row->{'title'} unless defined $headline && length "$headline";
		$headline = $row->{'summary'} unless defined $headline && length "$headline";
		unless (defined $headline && length "$headline") {
			my $text = $row->{'text'};
			$text = substr("$text", 0, 80) if defined $text;
			$headline = $text;
		}
		$headline = $row->{'uuid'} unless defined $headline && length "$headline";
		$headline = _ui_protocol_eval_reports_clean($headline);
		next unless length $headline;
		push @reports, { timestamp => int($row->{'timestamp'} || 0),
			uuid => defined $row->{'uuid'} ? "$row->{'uuid'}" : '', headline => $headline };
	}
	return { ok => 1, reports => \@reports,
		scroll => int($UI_PROTOCOL_EVAL_REPORTS_VIEW{'scroll'} || 0) };
}

sub _ui_protocol_eval_reports_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480; $w = 240 if $w < 240;
	my $h = int($height || 0) || 320; $h = 180 if $h < 180;
	my $pad = int($w / 24); $pad = 12 if $pad < 12; $pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my $all = ref $state->{'reports'} eq 'ARRAY' ? $state->{'reports'} : [];
	my @rows = grep { ref $_ eq 'HASH' && length _ui_protocol_eval_reports_clean($_->{'headline'}) } @{$all};

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_text('title', [$pad, $pad, $text_w, 14], _ui_protocol_ui('Evaluation reports'), '#ffffff', 2),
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
	$UI_PROTOCOL_EVAL_REPORTS_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_EVAL_REPORTS_VIEW{'scroll_max'} = $scroll_max;

	my $count = scalar @rows;
	my $count_text = !$count ? _ui_protocol_ui('No reports')
		: $count == 1 ? _ui_protocol_ui('1 report')
		: sprintf('%d %s', $count, _ui_protocol_ui('reports'));
	push @items, ui_protocol_text('count', [$pad, $pad + 20, $text_w, 7], $count_text, '#a0afc3', 1);

	push @items, ui_protocol_list('reports', [$pad, $list_y, $text_w, $list_h],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [$pad + 2, $list_y + 2, $text_w - 10, $list_h - 4];
	if (!$count) {
		push @items, ui_protocol_text('empty', [$pad + 8, $list_y + 10, $text_w - 16, 7],
			_ui_protocol_ui('No evaluation reports'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $line = _ui_protocol_eval_reports_clean($rows[$index]{'headline'});
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("report_$index", [$pad + 6, $y, $text_w - 20, $row_h - 4],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}
	push @items, ui_protocol_button('refresh', [$pad, $button_y, 110, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'eval_reports.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_eval_reports_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_EVAL_REPORTS_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_EVAL_REPORTS_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0; $next = $max if $next > $max;
	$UI_PROTOCOL_EVAL_REPORTS_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_eval_reports_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind) && ($value eq 'eval_reports.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'reports') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1; $notches = 1 if $notches < 1;
		return _ui_protocol_eval_reports_scroll(($delta >= 0 ? 24 : -24) * $notches);
	}
	if ($kind eq 'key' && $target eq 'reports') {
		my %steps = ( Down => 24, Up => -24, PageDown => 96, PageUp => -96, Home => -999999, End => 999999 );
		return _ui_protocol_eval_reports_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'eval_reports',
	title => 'Evaluation reports',
	source => sub { return _ui_protocol_eval_reports_source(); },
	screen => sub { my ($s, $w, $h) = @_; return _ui_protocol_eval_reports_screen($s, $w, $h); },
	action => sub { my ($m) = @_; return _ui_protocol_eval_reports_action($m); },
);

1;

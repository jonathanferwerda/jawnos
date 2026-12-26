package subs;

# UiHandbookJournal: the handbook Today journal protocol screen.
# Reads the merged journal (journal-app notes + house notes) through
# Manager::handbook_journal_entries(), newest first, scrolls and re-reads.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_handbook_journal_view { return \%UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW; }

sub _ui_protocol_handbook_journal_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_handbook_journal_source {
	local $@;
	my $to = &subs::rightNow() + 3650 * 86400000;
	my $rows = eval { Manager::handbook_journal_entries(0, $to, 50) };
	$rows = [] unless ref $rows eq 'ARRAY';
	my @entries;
	foreach my $entry (@{$rows}) {
		next unless ref $entry eq 'HASH';
		my $line = _ui_protocol_handbook_journal_clean($entry->{'snippet'});
		$line = _ui_protocol_handbook_journal_clean($entry->{'text'}) unless length $line;
		next unless length $line;
		push @entries, { timestamp => int($entry->{'timestamp'} || 0),
			source => defined $entry->{'source'} ? "$entry->{'source'}" : '', text => $line };
	}
	return { ok => 1, entries => \@entries,
		scroll => int($UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW{'scroll'} || 0) };
}

sub _ui_protocol_handbook_journal_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480; $w = 240 if $w < 240;
	my $h = int($height || 0) || 320; $h = 180 if $h < 180;
	my $pad = int($w / 24); $pad = 12 if $pad < 12; $pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;
	my $all = ref $state->{'entries'} eq 'ARRAY' ? $state->{'entries'} : [];
	my @rows = grep { ref $_ eq 'HASH' && length _ui_protocol_handbook_journal_clean($_->{'text'}) } @{$all};

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_text('title', [$pad, $pad, $text_w, 14], _ui_protocol_ui('Handbook journal'), '#ffffff', 2),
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
	$UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW{'scroll_max'} = $scroll_max;

	my $count = scalar @rows;
	my $count_text = !$count ? _ui_protocol_ui('No entries')
		: $count == 1 ? _ui_protocol_ui('1 entry')
		: sprintf('%d %s', $count, _ui_protocol_ui('entries'));
	push @items, ui_protocol_text('count', [$pad, $pad + 20, $text_w, 7], $count_text, '#a0afc3', 1);
	push @items, ui_protocol_list('entries', [$pad, $list_y, $text_w, $list_h],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [$pad + 2, $list_y + 2, $text_w - 10, $list_h - 4];
	if (!$count) {
		push @items, ui_protocol_text('empty', [$pad + 8, $list_y + 10, $text_w - 16, 7],
			_ui_protocol_ui('No journal entries'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $line = _ui_protocol_handbook_journal_clean($rows[$index]{'text'});
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("entry_$index", [$pad + 6, $y, $text_w - 20, $row_h - 4],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}
	push @items, ui_protocol_button('refresh', [$pad, $button_y, 110, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'handbook_journal.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_handbook_journal_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0; $next = $max if $next > $max;
	$UI_PROTOCOL_HANDBOOK_JOURNAL_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_handbook_journal_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind) && ($value eq 'handbook_journal.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'entries') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1; $notches = 1 if $notches < 1;
		return _ui_protocol_handbook_journal_scroll(($delta >= 0 ? 24 : -24) * $notches);
	}
	if ($kind eq 'key' && $target eq 'entries') {
		my %steps = ( Down => 24, Up => -24, PageDown => 96, PageUp => -96, Home => -999999, End => 999999 );
		return _ui_protocol_handbook_journal_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'handbook_journal',
	title => 'Handbook journal',
	source => sub { return _ui_protocol_handbook_journal_source(); },
	screen => sub { my ($s, $w, $h) = @_; return _ui_protocol_handbook_journal_screen($s, $w, $h); },
	action => sub { my ($m) = @_; return _ui_protocol_handbook_journal_action($m); },
);

1;

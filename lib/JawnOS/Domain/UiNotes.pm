package subs;

# UiNotes: the Notes app's protocol screen.
#
# It reads the house's note rows through subs::notes_category_rows() and the
# category list through subs::notes_category_list(), shows one category at a
# time (All notes first; the Category button cycles), scrolls with the wheel
# and keys and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_NOTES_VIEW = (
	category => '', scroll => 0, scroll_max => 0, codes => [ '' ],
);

sub _ui_protocol_notes_view {
	return \%UI_PROTOCOL_NOTES_VIEW;
}

sub _ui_protocol_notes_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_notes_source {
	local $@;
	my $rows = eval { &subs::notes_category_rows() } || [];
	my $categories = eval { &subs::notes_category_list() } || [];
	my @categories_clean;
	foreach my $entry (@{ ref $categories eq 'ARRAY' ? $categories : [] }) {
		next unless ref $entry eq 'HASH';
		my $code = defined $entry->{'code'} ? "$entry->{'code'}" : '';
		next unless length $code;
		my $label = defined $entry->{'label'} && length "$entry->{'label'}"
			? "$entry->{'label'}" : $code;
		push @categories_clean, { code => $code, label => $label };
	}
	my @notes;
	foreach my $row (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
		next unless ref $row eq 'HASH';
		my $text = _ui_protocol_notes_clean($row->{'text'});
		next unless length $text;
		push @notes, {
			uuid => defined $row->{'uuid'} ? "$row->{'uuid'}" : '',
			text => $text,
			category => defined $row->{'category'} ? "$row->{'category'}" : '',
			status => defined $row->{'status'} ? "$row->{'status'}" : 'open',
		};
	}
	return {
		ok => 1,
		notes => \@notes,
		categories => \@categories_clean,
		category => $UI_PROTOCOL_NOTES_VIEW{'category'} // '',
		scroll => int($UI_PROTOCOL_NOTES_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_notes_screen {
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

	my $categories = ref $state->{'categories'} eq 'ARRAY' ? $state->{'categories'} : [];
	my @category_list = ( { code => '', label => _ui_protocol_ui('All notes') } );
	foreach my $entry (@{$categories}) {
		next unless ref $entry eq 'HASH';
		my $code = defined $entry->{'code'} ? "$entry->{'code'}" : '';
		next unless length $code;
		my $label = defined $entry->{'label'} && length "$entry->{'label'}"
			? "$entry->{'label'}" : $code;
		push @category_list, { code => $code, label => $label };
	}
	my $category = defined $state->{'category'} ? "$state->{'category'}" : '';
	my $current = $category_list[0];
	my $known = 0;
	foreach my $entry (@category_list) {
		if ($entry->{'code'} eq $category) {
			$current = $entry;
			$known = 1;
		}
	}
	$category = $current->{'code'} unless $known;

	my $all = ref $state->{'notes'} eq 'ARRAY' ? $state->{'notes'} : [];
	my @notes = grep {
		ref $_ eq 'HASH'
			&& (!length $category
				|| (defined $_->{'category'} && "$_->{'category'}" eq $category))
	} @{$all};

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Notes'), '#ffffff', 2),
	);
	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 24;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = scalar(@notes) * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_NOTES_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_NOTES_VIEW{'scroll_max'} = $scroll_max;
	$UI_PROTOCOL_NOTES_VIEW{'category'} = $category;
	$UI_PROTOCOL_NOTES_VIEW{'codes'} = [ map { $_->{'code'} } @category_list ];

	my $count = scalar @notes;
	my $count_text = !$count ? _ui_protocol_ui('No notes')
		: $count == 1 ? _ui_protocol_ui('1 note')
		: sprintf('%d %s', $count, _ui_protocol_ui('notes'));
	push @items, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		sprintf('%s - %s', $current->{'label'}, $count_text), '#a0afc3', 1);

	push @items, ui_protocol_list('notes', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No notes'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#notes) {
			my $note = $notes[$index];
			my $text = _ui_protocol_notes_clean($note->{'text'});
			my $status = defined $note->{'status'} ? "$note->{'status'}" : 'open';
			my $line = $status eq 'completed'
				? sprintf('%s (%s)', $text, _ui_protocol_ui('done'))
				: $text;
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("note_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1,
				clip => $clip);
		}
	}

	push @items, ui_protocol_button('category', [ $pad, $button_y, 130, $button_h ],
		ui_protocol_fit_text($current->{'label'}, 120, 1), '#233044', '#ffffff',
		'notes.category', radius => 6);
	push @items, ui_protocol_button('refresh', [ $pad + 142, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'notes.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_notes_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_NOTES_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_NOTES_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_NOTES_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_notes_cycle_category {
	my @codes = @{ $UI_PROTOCOL_NOTES_VIEW{'codes'} || [] };
	@codes = ('') unless @codes;
	my $current = $UI_PROTOCOL_NOTES_VIEW{'category'} // '';
	my $index = 0;
	for my $i (0 .. $#codes) {
		$index = $i if $codes[$i] eq $current;
	}
	$UI_PROTOCOL_NOTES_VIEW{'category'} = $codes[($index + 1) % scalar(@codes)];
	$UI_PROTOCOL_NOTES_VIEW{'scroll'} = 0;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_notes_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'notes.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'notes.category' || $target eq 'category')) {
		return _ui_protocol_notes_cycle_category();
	}
	if ($kind eq 'scroll' && $target eq 'notes') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_notes_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'notes') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_notes_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'notes',
	title => 'Notes',
	source => sub { return _ui_protocol_notes_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_notes_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_notes_action($message);
	},
);

1;

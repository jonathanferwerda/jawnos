package subs;

# UiOffice: the Office app's protocol screen.
#
# It reads the house document list through
# JawnOS::Office::Store::office_document_list(), hides private documents while
# the private grant is closed, lists each document with its kind and re-reads
# on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_OFFICE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_office_view {
	return \%UI_PROTOCOL_OFFICE_VIEW;
}

sub _ui_protocol_office_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_office_label {
	my ($value) = @_;
	my $name = _ui_protocol_office_clean($value);
	return '' unless length $name;
	local $@;
	my $formatted = eval { &subs::format_name($name) };
	return _ui_protocol_office_clean(defined $formatted && length $formatted ? $formatted : $name);
}

sub _ui_protocol_office_source {
	local $@;
	my $documents = eval {
		require JawnOS::Office::Store;
		&JawnOS::Office::Store::office_document_list({});
	} || [];
	my $revealed = 0;
	if (defined &subs::private_revealed && defined &subs::private_reachable_now) {
		$revealed = eval { &subs::private_revealed() && &subs::private_reachable_now() ? 1 : 0 } || 0;
	}
	my @rows;
	foreach my $doc (@{ ref $documents eq 'ARRAY' ? $documents : [] }) {
		next unless ref $doc eq 'HASH';
		my $visibility = _ui_protocol_office_clean($doc->{'visibility'});
		next if !$revealed && $visibility eq 'private';
		my $title = _ui_protocol_office_clean($doc->{'title'});
		next unless length $title;
		push @rows, {
			uuid => defined $doc->{'uuid'} ? "$doc->{'uuid'}" : '',
			title => $title,
			kind => _ui_protocol_office_clean($doc->{'kind'}),
			visibility => $visibility,
		};
	}
	return {
		ok => 1,
		documents => \@rows,
		scroll => int($UI_PROTOCOL_OFFICE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_office_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $title = defined $entry->{'title'} ? "$entry->{'title'}" : '';
	my $kind = _ui_protocol_office_label($entry->{'kind'});
	return length $title && length $kind ? sprintf('%s - %s', $title, $kind) : $title;
}

sub _ui_protocol_office_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $documents = ref $state->{'documents'} eq 'ARRAY' ? $state->{'documents'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$documents};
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
			_ui_protocol_ui('Office'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No documents')
		: $count == 1 ? _ui_protocol_ui('1 document')
		: sprintf('%d %s', $count, _ui_protocol_ui('documents'));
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
	$UI_PROTOCOL_OFFICE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_OFFICE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('documents', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No documents'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("document_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_office_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'office.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_office_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_OFFICE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_OFFICE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_OFFICE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_office_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'office.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'documents') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_office_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'documents') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_office_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'office_app',
	title => 'Office',
	source => sub { return _ui_protocol_office_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_office_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_office_action($message);
	},
);

1;

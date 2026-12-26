package subs;

# UiPeopleRels: the people relationship-chips protocol screen (the social
# constructs on a person detail page). Flat-maps people_chips() over every
# construct app in people_index(). Read-only list.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_PEOPLE_RELS_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_people_rels_view { return \%UI_PROTOCOL_PEOPLE_RELS_VIEW; }

sub _ui_protocol_people_rels_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_people_rels_source {
	local $@;
	my $idx = eval { &subs::people_index() };
	my @chips;
	if (ref $idx eq 'HASH' && ref $idx->{'apps'} eq 'HASH') {
		foreach my $app (sort keys %{$idx->{'apps'}}) {
			my $c = eval { &subs::people_chips($idx, $app) };
			next unless ref $c eq 'ARRAY';
			foreach my $chip (@{$c}) {
				next unless ref $chip eq 'HASH';
				my $label = _ui_protocol_people_rels_clean($chip->{'label'} || $chip->{'construct'});
				my $name = _ui_protocol_people_rels_clean($chip->{'name'});
				my $line = length $label ? "$label: $name" : $name;
				$line = _ui_protocol_people_rels_clean($line);
				push @chips, { line => $line } if length $line;
			}
		}
	}
	return { ok => 1, chips => \@chips,
		scroll => int($UI_PROTOCOL_PEOPLE_RELS_VIEW{'scroll'} || 0) };
}

sub _ui_protocol_people_rels_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480; $w = 240 if $w < 240;
	my $h = int($height || 0) || 320; $h = 180 if $h < 180;
	my $pad = int($w / 24); $pad = 12 if $pad < 12; $pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;
	my $all = ref $state->{'chips'} eq 'ARRAY' ? $state->{'chips'} : [];
	my @rows = grep { ref $_ eq 'HASH' && length _ui_protocol_people_rels_clean($_->{'line'}) } @{$all};

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_text('title', [$pad, $pad, $text_w, 14], _ui_protocol_ui('People relationships'), '#ffffff', 2),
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
	$UI_PROTOCOL_PEOPLE_RELS_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_PEOPLE_RELS_VIEW{'scroll_max'} = $scroll_max;

	my $count = scalar @rows;
	my $count_text = !$count ? _ui_protocol_ui('No relationships')
		: $count == 1 ? _ui_protocol_ui('1 relationship')
		: sprintf('%d %s', $count, _ui_protocol_ui('relationships'));
	push @items, ui_protocol_text('count', [$pad, $pad + 20, $text_w, 7], $count_text, '#a0afc3', 1);
	push @items, ui_protocol_list('chips', [$pad, $list_y, $text_w, $list_h],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [$pad + 2, $list_y + 2, $text_w - 10, $list_h - 4];
	if (!$count) {
		push @items, ui_protocol_text('empty', [$pad + 8, $list_y + 10, $text_w - 16, 7],
			_ui_protocol_ui('No relationship chips'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $line = _ui_protocol_people_rels_clean($rows[$index]{'line'});
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("chip_$index", [$pad + 6, $y, $text_w - 20, $row_h - 4],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}
	push @items, ui_protocol_button('refresh', [$pad, $button_y, 110, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'people_rels.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_people_rels_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_PEOPLE_RELS_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_PEOPLE_RELS_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0; $next = $max if $next > $max;
	$UI_PROTOCOL_PEOPLE_RELS_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_people_rels_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind) && ($value eq 'people_rels.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'chips') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1; $notches = 1 if $notches < 1;
		return _ui_protocol_people_rels_scroll(($delta >= 0 ? 24 : -24) * $notches);
	}
	if ($kind eq 'key' && $target eq 'chips') {
		my %steps = ( Down => 24, Up => -24, PageDown => 96, PageUp => -96, Home => -999999, End => 999999 );
		return _ui_protocol_people_rels_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'people_rels',
	title => 'People relationships',
	source => sub { return _ui_protocol_people_rels_source(); },
	screen => sub { my ($s, $w, $h) = @_; return _ui_protocol_people_rels_screen($s, $w, $h); },
	action => sub { my ($m) = @_; return _ui_protocol_people_rels_action($m); },
);

1;

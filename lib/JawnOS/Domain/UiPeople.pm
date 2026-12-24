package subs;

# UiPeople: the People app's protocol screen.
#
# It reads the active people rows through subs::db_select() and the person app
# index through subs::people_index() (skipping the self's alias rows), lists
# each person with their relationship and re-reads on Refresh.  Loaded by
# UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_PEOPLE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_people_view {
	return \%UI_PROTOCOL_PEOPLE_VIEW;
}

sub _ui_protocol_people_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_people_alias_key {
	my ($value) = @_;
	my $norm = lc(defined $value ? "$value" : '');
	$norm =~ s/[_\-]+/ /g;
	$norm =~ s/[^\p{L}\p{N}\s]+/ /g;
	$norm =~ s/\s+/ /g;
	$norm =~ s/^\s+|\s+$//g;
	return $norm;
}

sub _ui_protocol_people_source {
	local $@;
	my $index = eval { &subs::people_index() };
	my $indexed = ref $index eq 'HASH' && ref $index->{'person_apps'} eq 'ARRAY' ? 1 : 0;
	my %person_app = $indexed ? map { $_ => 1 } @{$index->{'person_apps'}} : ();
	my $rows = eval { &subs::db_select('people', undef, { status => 'active' })->hashes } || [];
	my $self = eval { &subs::self_identity() } || {};
	$self = ref $self eq 'HASH' ? $self : {};
	my $self_app = lc($self->{'app'} // '');
	my %self_alias = map { $_ => 1 } grep { length $_ } map {
		_ui_protocol_people_alias_key($_)
	} @{ ref $self->{'aliases'} eq 'ARRAY' ? $self->{'aliases'} : [] };

	my @people;
	my %seen;
	foreach my $row (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
		next unless ref $row eq 'HASH';
		my $app = defined $row->{'app'} ? "$row->{'app'}" : '';
		next unless length $app;
		next if $indexed && !$person_app{$app};
		my $key = lc $app;
		next if $seen{$key}++;
		if (length $self_app && $key ne $self_app) {
			my $alias = _ui_protocol_people_alias_key($app);
			next if length $alias && $self_alias{$alias};
		}
		my $name = _ui_protocol_people_clean($row->{'name'});
		if (!length $name) {
			my $formatted = eval { &subs::format_name($app) };
			$name = _ui_protocol_people_clean(defined $formatted && length $formatted ? $formatted : $app);
		}
		my $relationship = eval { &subs::person_relationship_value($app) };
		$relationship = _ui_protocol_people_clean($relationship);
		push @people, {
			uuid => defined $row->{'uuid'} ? "$row->{'uuid'}" : '',
			app => $app,
			name => $name,
			relationship => $relationship,
		};
	}
	@people = sort {
		lc($a->{'name'} // '') cmp lc($b->{'name'} // '')
			|| ($a->{'app'} // '') cmp ($b->{'app'} // '')
	} @people;
	return {
		ok => 1,
		people => \@people,
		scroll => int($UI_PROTOCOL_PEOPLE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_people_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $name = defined $entry->{'name'} ? "$entry->{'name'}" : '';
	my $relationship = defined $entry->{'relationship'} ? "$entry->{'relationship'}" : '';
	return length $relationship ? sprintf('%s - %s', $name, $relationship) : $name;
}

sub _ui_protocol_people_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $people = ref $state->{'people'} eq 'ARRAY' ? $state->{'people'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$people};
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
			_ui_protocol_ui('People'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No people')
		: $count == 1 ? _ui_protocol_ui('1 person')
		: sprintf('%d %s', $count, _ui_protocol_ui('people'));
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
	$UI_PROTOCOL_PEOPLE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_PEOPLE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('people', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No people'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("person_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_people_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'people.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_people_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_PEOPLE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_PEOPLE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_PEOPLE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_people_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'people.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'people') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_people_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'people') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_people_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'people',
	title => 'People',
	source => sub { return _ui_protocol_people_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_people_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_people_action($message);
	},
);

1;

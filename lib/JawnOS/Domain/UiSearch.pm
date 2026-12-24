package subs;

# UiSearch: the Search app's protocol screen.
#
# It keeps the typed query and the last app matches in its own view; Enter or
# the Search button calls Manager::search_app_matches(), Clear resets the
# query and the list scrolls with the wheel and keys.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_SEARCH_VIEW = (
	query => '', results => [], searched => 0, scroll => 0, scroll_max => 0,
);

sub _ui_protocol_search_view {
	return \%UI_PROTOCOL_SEARCH_VIEW;
}

sub _ui_protocol_search_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_search_source {
	my $results = ref $UI_PROTOCOL_SEARCH_VIEW{'results'} eq 'ARRAY'
		? $UI_PROTOCOL_SEARCH_VIEW{'results'} : [];
	my @clean;
	foreach my $row (@{$results}) {
		next unless ref $row eq 'HASH';
		my $app = _ui_protocol_search_clean($row->{'app'});
		my $name = _ui_protocol_search_clean($row->{'name'});
		$name = $app unless length $name;
		next unless length $app || length $name;
		push @clean, { app => $app, name => $name };
	}
	return {
		ok => 1,
		query => defined $UI_PROTOCOL_SEARCH_VIEW{'query'} ? "$UI_PROTOCOL_SEARCH_VIEW{'query'}" : '',
		results => \@clean,
		searched => $UI_PROTOCOL_SEARCH_VIEW{'searched'} ? 1 : 0,
		scroll => int($UI_PROTOCOL_SEARCH_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_search_run {
	my $query = _ui_protocol_search_clean($UI_PROTOCOL_SEARCH_VIEW{'query'});
	$query = substr($query, 0, 200);
	$UI_PROTOCOL_SEARCH_VIEW{'query'} = $query;
	$UI_PROTOCOL_SEARCH_VIEW{'scroll'} = 0;
	if (!length $query) {
		$UI_PROTOCOL_SEARCH_VIEW{'results'} = [];
		$UI_PROTOCOL_SEARCH_VIEW{'searched'} = 0;
		return { handled => 1, changed => 1 };
	}
	local $@;
	my $found = eval { &Manager::search_app_matches($query, '') } || [];
	my @results;
	foreach my $row (@{ ref $found eq 'ARRAY' ? $found : [] }) {
		next unless ref $row eq 'HASH';
		my $app = _ui_protocol_search_clean($row->{'app'});
		my $name = _ui_protocol_search_clean($row->{'name'});
		$name = $app unless length $name;
		next unless length $app || length $name;
		push @results, { app => $app, name => $name };
	}
	$UI_PROTOCOL_SEARCH_VIEW{'results'} = \@results;
	$UI_PROTOCOL_SEARCH_VIEW{'searched'} = 1;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_search_clear {
	$UI_PROTOCOL_SEARCH_VIEW{'query'} = '';
	$UI_PROTOCOL_SEARCH_VIEW{'results'} = [];
	$UI_PROTOCOL_SEARCH_VIEW{'searched'} = 0;
	$UI_PROTOCOL_SEARCH_VIEW{'scroll'} = 0;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_search_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $results = ref $state->{'results'} eq 'ARRAY' ? $state->{'results'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$results};
	my $count = scalar @rows;
	my $query = defined $state->{'query'} ? "$state->{'query'}" : '';
	my $searched = $state->{'searched'} ? 1 : 0;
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
			_ui_protocol_ui('Search'), '#ffffff', 2),
	);
	my $input_y = $pad + 20;
	my $input_h = 26;
	push @items, ui_protocol_input('query', [ $pad, $input_y, $text_w, $input_h ],
		$query, '#161e2b', '#ffffff', 1,
		placeholder => _ui_protocol_ui('Search the house'), radius => 6);

	my $status_y = $input_y + $input_h + 4;
	my $status_text;
	if ($searched) {
		$status_text = !$count ? _ui_protocol_ui('No results')
			: $count == 1 ? _ui_protocol_ui('1 result')
			: sprintf('%d %s', $count, _ui_protocol_ui('results'));
	}
	else {
		$status_text = length $query ? _ui_protocol_ui('Press Enter to search')
			: _ui_protocol_ui('Type to search');
	}
	push @items, ui_protocol_text('status', [ $pad, $status_y, $text_w, 7 ],
		ui_protocol_fit_text($status_text, $text_w, 1), '#a0afc3', 1);

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $status_y + 10;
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
	$UI_PROTOCOL_SEARCH_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_SEARCH_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('results', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if ($searched && !$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No results'), '#8c96a5', 1, clip => $clip);
	}
	elsif ($count) {
		for my $index (0 .. $#rows) {
			my $row = $rows[$index];
			my $line = defined $row->{'name'} ? "$row->{'name'}" : '';
			$line = defined $row->{'app'} ? "$row->{'app'}" : '' unless length $line;
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("result_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1,
				clip => $clip);
		}
	}

	push @items, ui_protocol_button('search', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Search'), '#233044', '#ffffff', 'search.go', radius => 6);
	push @items, ui_protocol_button('clear', [ $pad + 122, $button_y, 110, $button_h ],
		_ui_protocol_ui('Clear'), '#233044', '#ffffff', 'search.clear', radius => 6);
	return \@items;
}

sub _ui_protocol_search_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_SEARCH_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_SEARCH_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_SEARCH_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_search_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if ($kind eq 'text' && $target eq 'query') {
		my $next = ($UI_PROTOCOL_SEARCH_VIEW{'query'} // '') . "$value";
		$UI_PROTOCOL_SEARCH_VIEW{'query'} = substr($next, 0, 200);
		$UI_PROTOCOL_SEARCH_VIEW{'results'} = [];
		$UI_PROTOCOL_SEARCH_VIEW{'searched'} = 0;
		$UI_PROTOCOL_SEARCH_VIEW{'scroll'} = 0;
		return { handled => 1, changed => 1 };
	}
	if ($kind eq 'key' && $target eq 'query') {
		if ($value eq 'Backspace') {
			my $next = $UI_PROTOCOL_SEARCH_VIEW{'query'} // '';
			$next =~ s/.$//s;
			$UI_PROTOCOL_SEARCH_VIEW{'query'} = $next;
			$UI_PROTOCOL_SEARCH_VIEW{'results'} = [];
			$UI_PROTOCOL_SEARCH_VIEW{'searched'} = 0;
			$UI_PROTOCOL_SEARCH_VIEW{'scroll'} = 0;
			return { handled => 1, changed => 1 };
		}
		if ($value eq 'Escape') {
			return _ui_protocol_search_clear();
		}
		if ($value eq 'Enter') {
			return _ui_protocol_search_run();
		}
		return { handled => 1 };
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'search.go' || $target eq 'search')) {
		return _ui_protocol_search_run();
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'search.clear' || $target eq 'clear')) {
		return _ui_protocol_search_clear();
	}
	if ($kind eq 'scroll' && $target eq 'results') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_search_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'results') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_search_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'search',
	title => 'Search',
	source => sub { return _ui_protocol_search_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_search_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_search_action($message);
	},
);

1;

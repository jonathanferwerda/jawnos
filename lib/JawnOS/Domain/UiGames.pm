package subs;

# UiGames: the Games app's protocol screen.
#
# It reads the emulated shelf through subs::game_library() and caches the scan
# under the root's subs::game_revision() marker, lists each game with its
# system and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_GAMES_VIEW = ( scroll => 0, scroll_max => 0 );
our %UI_PROTOCOL_GAMES_CACHE;

sub _ui_protocol_games_view {
	return \%UI_PROTOCOL_GAMES_VIEW;
}

sub _ui_protocol_games_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_games_library {
	local $@;
	my $root = eval { &subs::game_root() };
	$root = defined $root && !ref $root ? "$root" : '';
	my $revision = eval { &subs::game_revision() };
	$revision = defined $revision && !ref $revision ? "$revision" : '';
	my $cached = $UI_PROTOCOL_GAMES_CACHE{$root};
	if (ref $cached eq 'HASH'
		&& defined $cached->{'revision'} && $cached->{'revision'} eq $revision
		&& ref $cached->{'library'} eq 'HASH') {
		return $cached->{'library'};
	}
	my $library = eval { &subs::game_library() };
	$library = ref $library eq 'HASH' ? $library : { games => [], systems => [] };
	$UI_PROTOCOL_GAMES_CACHE{$root} = { revision => $revision, library => $library };
	return $library;
}

sub _ui_protocol_games_source {
	local $@;
	my $library = _ui_protocol_games_library();
	my $games = ref $library->{'games'} eq 'ARRAY' ? $library->{'games'} : [];
	my $systems = ref $library->{'systems'} eq 'ARRAY' ? $library->{'systems'} : [];
	my @rows;
	foreach my $game (@{$games}) {
		next unless ref $game eq 'HASH';
		my $title = _ui_protocol_games_clean($game->{'title'});
		next unless length $title;
		my $system = _ui_protocol_games_clean($game->{'system_label'});
		$system = _ui_protocol_games_clean($game->{'system'}) unless length $system;
		push @rows, {
			id => defined $game->{'id'} ? "$game->{'id'}" : '',
			title => $title,
			system => $system,
		};
	}
	my $revision = eval { &subs::game_revision() };
	$revision = defined $revision && !ref $revision ? "$revision" : '';
	return {
		ok => 1,
		games => \@rows,
		systems => scalar @{$systems},
		revision => $revision,
		scroll => int($UI_PROTOCOL_GAMES_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_games_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $title = defined $entry->{'title'} ? "$entry->{'title'}" : '';
	my $system = _ui_protocol_games_clean($entry->{'system'});
	return length $title && length $system ? sprintf('%s - %s', $title, $system) : $title;
}

sub _ui_protocol_games_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $games = ref $state->{'games'} eq 'ARRAY' ? $state->{'games'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$games};
	my $count = scalar @rows;
	my $system_count = int($state->{'systems'} || 0);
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
			_ui_protocol_ui('Games'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No games')
		: $count == 1 ? _ui_protocol_ui('1 game')
		: sprintf('%d %s', $count, _ui_protocol_ui('games'));
	my $y = $pad + 20;
	push @items, ui_protocol_text('count', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);
	$y += 10;
	my $system_text = !$system_count ? _ui_protocol_ui('No systems')
		: $system_count == 1 ? _ui_protocol_ui('1 system')
		: sprintf('%d %s', $system_count, _ui_protocol_ui('systems'));
	push @items, ui_protocol_text('systems', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($system_text, $text_w, 1), '#a0afc3', 1);
	$y += 10;

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $y + 2;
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
	$UI_PROTOCOL_GAMES_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_GAMES_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('games', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No games'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("game_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_games_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'games.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_games_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_GAMES_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_GAMES_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_GAMES_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_games_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'games.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'games') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_games_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'games') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_games_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'games',
	title => 'Games',
	source => sub { return _ui_protocol_games_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_games_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_games_action($message);
	},
);

1;

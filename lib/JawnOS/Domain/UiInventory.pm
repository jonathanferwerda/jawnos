package subs;

# UiInventory: the Inventory app's protocol screen.
#
# Read-only glance over the house's tracked apps (subs::inventory_app_overview):
# it lists each app with its record count, total time and total money; tapping
# an app reads its measures (subs::inventory_app_measures) and the Measure
# button cycles them.  It scrolls with the wheel and keys and re-reads on
# Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_INVENTORY_VIEW = (
	scroll => 0, scroll_max => 0, app => '', measure => 0, apps => [], measure_count => 0,
);

sub _ui_protocol_inventory_view {
	return \%UI_PROTOCOL_INVENTORY_VIEW;
}

sub _ui_protocol_inventory_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_inventory_measure_line {
	my ($m) = @_;
	return '' unless ref $m eq 'HASH';
	my $name = _ui_protocol_inventory_clean($m->{'name'});
	my $count = int($m->{'count'} || 0);
	my $unit = _ui_protocol_inventory_clean($m->{'unit'});
	my $fmt = sub {
		my ($value) = @_;
		return '' unless defined $value;
		my $text = sprintf('%g', $value);
		$text .= ' ' . $unit if length $unit;
		return $text;
	};
	my $line = sprintf('%s - %d %s', $name, $count, $count == 1 ? _ui_protocol_ui('reading') : _ui_protocol_ui('readings'));
	my $last = $fmt->($m->{'last'});
	$line .= ' - ' . _ui_protocol_ui('last') . ' ' . $last if length $last;
	my $high = $fmt->($m->{'high'});
	my $low = $fmt->($m->{'low'});
	$line .= sprintf(' (%s %s, %s %s)', _ui_protocol_ui('high'), $high, _ui_protocol_ui('low'), $low)
		if length $high && length $low;
	return $line;
}

sub _ui_protocol_inventory_source {
	local $@;
	my $raw = eval { &subs::inventory_app_overview() } || [];
	my @apps;
	foreach my $entry (@{ ref $raw eq 'ARRAY' ? $raw : [] }) {
		next unless ref $entry eq 'HASH';
		my $app = _ui_protocol_inventory_clean($entry->{'app'});
		my $name = _ui_protocol_inventory_clean($entry->{'name'});
		$name = $app unless length $name;
		next unless length $name;
		push @apps, {
			app => $app,
			name => $name,
			records => int($entry->{'records'} || 0),
			duration => int($entry->{'duration'} || 0),
			duration_text => _ui_protocol_inventory_clean($entry->{'duration_text'}),
			total => defined $entry->{'total'} ? 0 + $entry->{'total'} : 0,
		};
	}
	my $selected_app = _ui_protocol_inventory_clean($UI_PROTOCOL_INVENTORY_VIEW{'app'});
	my $selected;
	if (length $selected_app) {
		my $measures_raw = eval { &subs::inventory_app_measures($selected_app) } || [];
		my @measures;
		foreach my $m (@{ ref $measures_raw eq 'ARRAY' ? $measures_raw : [] }) {
			next unless ref $m eq 'HASH';
			my $mname = _ui_protocol_inventory_clean($m->{'name'});
			next unless length $mname;
			push @measures, {
				name => $mname,
				count => int($m->{'count'} || 0),
				total => 0 + ($m->{'total'} || 0),
				high => defined $m->{'high'} ? 0 + $m->{'high'} : undef,
				low => defined $m->{'low'} ? 0 + $m->{'low'} : undef,
				last => defined $m->{'last'} ? 0 + $m->{'last'} : undef,
				unit => _ui_protocol_inventory_clean($m->{'unit'}),
			};
		}
		my $index = int($UI_PROTOCOL_INVENTORY_VIEW{'measure'} || 0);
		my $app_name = '';
		foreach my $a (@apps) {
			if ($a->{'app'} eq $selected_app) { $app_name = $a->{'name'}; last; }
		}
		$app_name = eval { &subs::format_name($selected_app) } || $selected_app unless length $app_name;
		$app_name = _ui_protocol_inventory_clean($app_name);
		$selected = { app => $selected_app, name => $app_name, measures => \@measures, measure => $index };
	}
	return {
		ok => 1,
		apps => \@apps,
		selected => $selected,
		scroll => int($UI_PROTOCOL_INVENTORY_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_inventory_line {
	my ($entry) = @_;
	my $line = _ui_protocol_inventory_clean($entry->{'name'});
	my $records = int($entry->{'records'} || 0);
	$line .= ' - ' . $records . ' ' . ($records == 1 ? _ui_protocol_ui('record') : _ui_protocol_ui('records'));
	my $duration_text = _ui_protocol_inventory_clean($entry->{'duration_text'});
	$line .= ' - ' . $duration_text if int($entry->{'duration'} || 0) > 0 && length $duration_text;
	my $total = defined $entry->{'total'} ? 0 + $entry->{'total'} : 0;
	$line .= sprintf(' - $%.2f', $total) if $total > 0;
	return $line;
}

sub _ui_protocol_inventory_screen {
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
	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $selected = ref $state->{'selected'} eq 'HASH' ? $state->{'selected'} : undef;

	my @out = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Inventory'), '#ffffff', 2),
	);

	if ($selected) {
		my $measures = ref $selected->{'measures'} eq 'ARRAY' ? $selected->{'measures'} : [];
		my $n = scalar @{$measures};
		my $index = int($selected->{'measure'} || 0);
		$index = 0 if $index < 0;
		$index = $n - 1 if $n > 0 && $index >= $n;
		$index = 0 if $n <= 0;
		$UI_PROTOCOL_INVENTORY_VIEW{'measure'} = $index;
		$UI_PROTOCOL_INVENTORY_VIEW{'measure_count'} = $n;
		my $app_name = _ui_protocol_inventory_clean($selected->{'name'});
		my $count_text = !$n ? sprintf('%s - %s', $app_name, _ui_protocol_ui('No measures recorded'))
			: $n == 1 ? sprintf('%s - %s', $app_name, _ui_protocol_ui('1 measure'))
			: sprintf('%s - %d %s', $app_name, $n, _ui_protocol_ui('measures'));
		push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
			ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);
		my $list_y = $pad + 30;
		my $list_h = $button_y - $pad - $list_y;
		$list_h = 40 if $list_h < 40;
		push @out, ui_protocol_list('measures', [ $pad, $list_y, $text_w, $list_h ],
			'#111927', 0, 0, text_color => '#ffffff', radius => 6);
		if (!$n) {
			push @out, ui_protocol_text('empty', [ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
				_ui_protocol_ui('No measures recorded'), '#8c96a5', 1,
				clip => [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ]);
		}
		else {
			push @out, ui_protocol_text('measure', [ $pad + 6, $list_y + 4, $text_w - 20, 20 ],
				ui_protocol_fit_text(_ui_protocol_inventory_measure_line($measures->[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ]);
		}
		push @out, ui_protocol_button('back', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Back'), '#233044', '#ffffff', 'inventory.back', radius => 6);
		push @out, ui_protocol_button('measure_btn', [ $pad + 122, $button_y, 130, $button_h ],
			_ui_protocol_ui('Measure'), '#233044', '#ffffff', 'inventory.measure', radius => 6);
		return \@out;
	}

	my $rows_in = ref $state->{'apps'} eq 'ARRAY' ? $state->{'apps'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$rows_in};
	my $count = scalar @rows;
	my $count_text = !$count ? _ui_protocol_ui('No tracked apps')
		: $count == 1 ? _ui_protocol_ui('1 app')
		: sprintf('%d %s', $count, _ui_protocol_ui('apps'));
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);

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
	$UI_PROTOCOL_INVENTORY_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_INVENTORY_VIEW{'scroll_max'} = $scroll_max;
	$UI_PROTOCOL_INVENTORY_VIEW{'apps'} = [ map { _ui_protocol_inventory_clean($_->{'app'}) } @rows ];

	push @out, ui_protocol_list('apps', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No tracked apps'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @out, ui_protocol_button("app_$index",
				[ $pad + 4, $y, $text_w - 16, $row_h - 2 ],
				ui_protocol_fit_text(_ui_protocol_inventory_line($rows[$index]), $text_w - 20, 1),
				'#182636', '#ffffff', "inventory.select:$index",
				radius => 4, clip => $clip, scale => 1);
		}
	}

	push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'inventory.refresh', radius => 6);
	return \@out;
}

sub _ui_protocol_inventory_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_INVENTORY_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_INVENTORY_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_INVENTORY_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_inventory_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'inventory.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if (($kind eq 'press' || !length $kind) && $value =~ /^inventory\.select:(\d+)$/) {
		my $index = int($1);
		my $apps = ref $UI_PROTOCOL_INVENTORY_VIEW{'apps'} eq 'ARRAY' ? $UI_PROTOCOL_INVENTORY_VIEW{'apps'} : [];
		return { handled => 1 } unless $index >= 0 && $index < scalar @{$apps};
		$UI_PROTOCOL_INVENTORY_VIEW{'app'} = $apps->[$index];
		$UI_PROTOCOL_INVENTORY_VIEW{'measure'} = 0;
		$UI_PROTOCOL_INVENTORY_VIEW{'measure_count'} = 0;
		$UI_PROTOCOL_INVENTORY_VIEW{'scroll'} = 0;
		return { handled => 1, changed => 1 };
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'inventory.measure' || $target eq 'measure')) {
		my $n = int($UI_PROTOCOL_INVENTORY_VIEW{'measure_count'} || 0);
		return { handled => 1 } unless $n > 0;
		my $index = int($UI_PROTOCOL_INVENTORY_VIEW{'measure'} || 0);
		$UI_PROTOCOL_INVENTORY_VIEW{'measure'} = ($index + 1) % $n;
		return { handled => 1, changed => 1 };
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'inventory.back' || $target eq 'back')) {
		$UI_PROTOCOL_INVENTORY_VIEW{'app'} = '';
		$UI_PROTOCOL_INVENTORY_VIEW{'measure'} = 0;
		$UI_PROTOCOL_INVENTORY_VIEW{'measure_count'} = 0;
		$UI_PROTOCOL_INVENTORY_VIEW{'scroll'} = 0;
		return { handled => 1, changed => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'apps') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_inventory_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'apps') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_inventory_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'inventory',
	title => 'Inventory',
	source => sub { return _ui_protocol_inventory_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_inventory_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_inventory_action($message);
	},
);

1;

package subs;

# UiMeasures: the Measures app's protocol screen.
#
# Read-only glance over the house measure catalogue: the stored
# settings.measures JSON (falling back to the shipped %gb::measures table)
# lists each measure with its name, app and PV, scrolls with the wheel and keys
# and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;
use JSON::PP ();

our %UI_PROTOCOL_MEASURES_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_measures_view {
	return \%UI_PROTOCOL_MEASURES_VIEW;
}

sub _ui_protocol_measures_clean {
	my ($value) = @_;
	my $text = defined $value && !ref $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_measures_source {
	local $@;
	my $settings = eval { &subs::settings_grabber({ app => 'measures' }) };
	$settings = {} unless ref $settings eq 'HASH';
	my $measures;
	if (defined $settings->{'measures'} && !ref $settings->{'measures'} && length "$settings->{'measures'}") {
		$measures = eval { JSON::PP::decode_json("$settings->{'measures'}") };
	}
	if (ref $measures ne 'HASH') {
		my $shipped = eval { ref $gb::measures eq 'HASH' ? $gb::measures : undef };
		$measures = $shipped if ref $shipped eq 'HASH';
	}
	$measures = {} unless ref $measures eq 'HASH';
	my @rows;
	foreach my $key (sort keys %{$measures}) {
		my $entry = $measures->{$key};
		next unless ref $entry eq 'HASH';
		my $clean_key = _ui_protocol_measures_clean($key);
		next unless length $clean_key;
		my $name = _ui_protocol_measures_clean($entry->{'name'});
		$name = $clean_key unless length $name;
		my $app_key = _ui_protocol_measures_clean($entry->{'app'});
		my $app = $app_key;
		if (length $app_key) {
			my $formatted = eval { &subs::format_name($app_key) };
			$app = _ui_protocol_measures_clean($formatted) if defined $formatted && length "$formatted";
		}
		my $pv = _ui_protocol_measures_clean($entry->{'pv'});
		push @rows, {
			key => $clean_key,
			name => $name,
			app => $app,
			pv => $pv,
		};
	}
	return {
		ok => 1,
		measures => \@rows,
		scroll => int($UI_PROTOCOL_MEASURES_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_measures_line {
	my ($entry) = @_;
	my $line = _ui_protocol_measures_clean($entry->{'name'});
	my $key = _ui_protocol_measures_clean($entry->{'key'});
	$line .= " ($key)" if length $key && $key ne $line;
	my $app = _ui_protocol_measures_clean($entry->{'app'});
	$line .= ' - ' . $app if length $app;
	my $pv = _ui_protocol_measures_clean($entry->{'pv'});
	$line .= ' - ' . $pv if length $pv;
	return $line;
}

sub _ui_protocol_measures_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $rows_in = ref $state->{'measures'} eq 'ARRAY' ? $state->{'measures'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$rows_in};
	my $count = scalar @rows;
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my @out = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Measures'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No measures')
		: $count == 1 ? _ui_protocol_ui('1 measure')
		: sprintf('%d %s', $count, _ui_protocol_ui('measures'));
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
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
	$UI_PROTOCOL_MEASURES_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_MEASURES_VIEW{'scroll_max'} = $scroll_max;

	push @out, ui_protocol_list('measures', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No measures'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @out, ui_protocol_text("measure_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_measures_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'measures.refresh', radius => 6);
	return \@out;
}

sub _ui_protocol_measures_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_MEASURES_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_MEASURES_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_MEASURES_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_measures_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'measures.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'measures') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_measures_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'measures') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_measures_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'measures',
	title => 'Measures',
	source => sub { return _ui_protocol_measures_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_measures_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_measures_action($message);
	},
);

1;

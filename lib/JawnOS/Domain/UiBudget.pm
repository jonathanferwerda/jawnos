package subs;

# UiBudget: the Accounting app's protocol screen.
#
# Read-only glance over the open payables (Manager::accounting_payables): it
# lists each bill still owed with its age, app and balance and shows the total,
# re-reading on Refresh.  It never writes.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_BUDGET_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_budget_view {
	return \%UI_PROTOCOL_BUDGET_VIEW;
}

sub _ui_protocol_budget_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_budget_source {
	local $@;
	my $now = eval { &subs::rightNow() } || time() * 1000;
	my $res = eval { &Manager::accounting_payables($now) };
	$res = {} unless ref $res eq 'HASH';
	my @rows;
	foreach my $entry (@{ ref $res->{'rows'} eq 'ARRAY' ? $res->{'rows'} : [] }) {
		next unless ref $entry eq 'HASH';
		my $vendor = _ui_protocol_budget_clean($entry->{'vendor'});
		my $item = _ui_protocol_budget_clean($entry->{'item'});
		my $app = _ui_protocol_budget_clean($entry->{'app'});
		my $balance = defined $entry->{'balance'} ? 0 + $entry->{'balance'}
			: defined $entry->{'total'} ? 0 + $entry->{'total'} : 0;
		next unless length $vendor || length $item || length $app || $balance;
		push @rows, {
			uuid => defined $entry->{'uuid'} ? "$entry->{'uuid'}" : '',
			vendor => $vendor,
			item => $item,
			app => $app,
			balance => $balance,
			age => defined $entry->{'age'} ? int($entry->{'age'}) : 0,
			bucket => _ui_protocol_budget_clean($entry->{'bucket'}),
		};
	}
	return {
		ok => 1,
		rows => \@rows,
		count => int($res->{'count'} || scalar @rows),
		total => defined $res->{'total'} ? 0 + $res->{'total'} : 0,
		scroll => int($UI_PROTOCOL_BUDGET_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_budget_line {
	my ($entry) = @_;
	my $what = length $entry->{'vendor'} ? $entry->{'vendor'}
		: length $entry->{'item'} ? $entry->{'item'}
		: length $entry->{'app'} ? $entry->{'app'}
		: _ui_protocol_ui('Bill');
	my $line = $what . ' - ' . sprintf('$%.2f', $entry->{'balance'});
	$line .= ' (' . $entry->{'app'} . ')' if length $entry->{'app'} && $entry->{'app'} ne $what;
	my $age = int($entry->{'age'} || 0);
	$line .= ", $age " . ($age == 1 ? _ui_protocol_ui('day') : _ui_protocol_ui('days'));
	return $line;
}

sub _ui_protocol_budget_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $rows_in = ref $state->{'rows'} eq 'ARRAY' ? $state->{'rows'} : [];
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
			_ui_protocol_ui('Accounting'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No bills due')
		: $count == 1 ? _ui_protocol_ui('1 bill due')
		: sprintf('%d %s', $count, _ui_protocol_ui('bills due'));
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);
	my $total = defined $state->{'total'} ? 0 + $state->{'total'} : 0;
	push @out, ui_protocol_text('total', [ $pad, $pad + 30, $text_w, 7 ],
		ui_protocol_fit_text(sprintf('%s $%.2f', _ui_protocol_ui('Total'), $total), $text_w, 1),
		'#a0afc3', 1);

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 42;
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
	$UI_PROTOCOL_BUDGET_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_BUDGET_VIEW{'scroll_max'} = $scroll_max;

	push @out, ui_protocol_list('bills', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No bills due'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @out, ui_protocol_text("bill_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_budget_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'budget.refresh', radius => 6);
	return \@out;
}

sub _ui_protocol_budget_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_BUDGET_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_BUDGET_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_BUDGET_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_budget_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'budget.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'bills') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_budget_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'bills') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_budget_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'budget',
	title => 'Accounting',
	source => sub { return _ui_protocol_budget_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_budget_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_budget_action($message);
	},
);

1;

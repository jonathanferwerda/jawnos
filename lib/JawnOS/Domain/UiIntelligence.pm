#!/usr/bin/perl
package subs;

# UiIntelligence: the Intelligence app's protocol screen.
#
# The read-only Overview of the AI spend ledger (subs::intelligence_summary):
# the three token windows, the house daily budget, the provider split, the
# loudest agents and evaluations, and the newest calls. A refresh re-reads the
# summary; the poll only reads it. Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_INTELLIGENCE_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_intelligence_clean {
	my ($value) = @_;
	my $text = defined $value && !ref $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_intelligence_num {
	my ($value) = @_;
	my $number = defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/
		? 0 + $value : 0;
	my $text = sprintf('%.0f', $number);
	$text =~ s/(\d)(?=(\d{3})+(?!\d))/$1,/g;
	return $text;
}

sub _ui_protocol_intelligence_pct {
	my ($value) = @_;
	my $number = defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/
		? 0 + $value : 0;
	return sprintf('%.1f', $number);
}

sub _ui_protocol_intelligence_list {
	my ($raw) = @_;
	my $list = ref $raw eq 'ARRAY' ? $raw : [];
	my @out;
	foreach my $row (@{$list}) {
		next unless ref $row eq 'HASH';
		my $label = '';
		for my $field (qw(label name scope provider)) {
			next unless defined $row->{$field} && !ref $row->{$field} && length "$row->{$field}";
			$label = _ui_protocol_intelligence_clean($row->{$field});
			last if length $label;
		}
		next unless length $label;
		push @out, {
			label => $label,
			tokens => _ui_protocol_intelligence_num(
				defined $row->{'tokens'} ? $row->{'tokens'} : $row->{'tokens_30d'}),
		};
	}
	return \@out;
}

sub _ui_protocol_intelligence_source {
	local $@;
	my $summary = eval { &subs::intelligence_summary() };
	$summary = {} unless ref $summary eq 'HASH';
	my $today = ref $summary->{'today'} eq 'HASH' ? $summary->{'today'} : {};
	my $week = ref $summary->{'week'} eq 'HASH' ? $summary->{'week'} : {};
	my $month = ref $summary->{'month'} eq 'HASH' ? $summary->{'month'} : {};
	my $budget = ref $summary->{'budget'} eq 'HASH' ? $summary->{'budget'} : {};
	my @providers;
	foreach my $row ( @{ ref $summary->{'providers'} eq 'ARRAY' ? $summary->{'providers'} : [] } ) {
		next unless ref $row eq 'HASH';
		my $label = _ui_protocol_intelligence_clean(
			defined $row->{'label'} && length "$row->{'label'}" ? $row->{'label'} : ($row->{'provider'} // ''));
		next unless length $label;
		push @providers, { label => $label, tokens => _ui_protocol_intelligence_num($row->{'tokens'}) };
	}
	my @recent;
	foreach my $row ( @{ ref $summary->{'recent'} eq 'ARRAY' ? $summary->{'recent'} : [] } ) {
		next unless ref $row eq 'HASH';
		my $minutes = _ui_protocol_intelligence_num(($row->{'tokens_in'} || 0) + ($row->{'tokens_out'} || 0));
		push @recent, {
			minute => _ui_protocol_intelligence_clean($row->{'minute'}),
			provider => _ui_protocol_intelligence_clean(
				defined $row->{'provider_label'} && length "$row->{'provider_label'}"
				? $row->{'provider_label'} : ($row->{'provider'} // '')),
			model => _ui_protocol_intelligence_clean($row->{'model'}),
			role => _ui_protocol_intelligence_clean(
				defined $row->{'role_label'} && length "$row->{'role_label'}"
				? $row->{'role_label'} : ($row->{'role'} // '')),
			tokens => $minutes,
		};
	}
	return {
		ok               => 1,
		today_tokens     => _ui_protocol_intelligence_num($today->{'tokens'}),
		today_calls      => _ui_protocol_intelligence_num($today->{'calls'}),
		week_tokens      => _ui_protocol_intelligence_num($week->{'tokens'}),
		month_tokens     => _ui_protocol_intelligence_num($month->{'tokens'}),
		budget_spent     => _ui_protocol_intelligence_num($budget->{'spent'}),
		budget_cap       => _ui_protocol_intelligence_num($budget->{'cap'}),
		budget_percent   => _ui_protocol_intelligence_pct($budget->{'percent'}),
		providers        => \@providers,
		top_agents       => _ui_protocol_intelligence_list($summary->{'top_agents'}),
		top_evaluations  => _ui_protocol_intelligence_list($summary->{'top_evaluations'}),
		recent           => \@recent,
		scroll           => int($UI_PROTOCOL_INTELLIGENCE_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_intelligence_lines {
	my ($state) = @_;
	my @lines;
	foreach my $row ( @{ ref $state->{'providers'} eq 'ARRAY' ? $state->{'providers'} : [] } ) {
		next unless ref $row eq 'HASH';
		push @lines, sprintf('%s: %s %s', _ui_protocol_ui('Provider'), $row->{'label'}, $row->{'tokens'});
	}
	foreach my $row ( @{ ref $state->{'top_agents'} eq 'ARRAY' ? $state->{'top_agents'} : [] } ) {
		next unless ref $row eq 'HASH';
		push @lines, sprintf('%s: %s %s', _ui_protocol_ui('Agent'), $row->{'label'}, $row->{'tokens'});
	}
	foreach my $row ( @{ ref $state->{'top_evaluations'} eq 'ARRAY' ? $state->{'top_evaluations'} : [] } ) {
		next unless ref $row eq 'HASH';
		push @lines, sprintf('%s: %s %s', _ui_protocol_ui('Evaluation'), $row->{'label'}, $row->{'tokens'});
	}
	foreach my $row ( @{ ref $state->{'recent'} eq 'ARRAY' ? $state->{'recent'} : [] } ) {
		next unless ref $row eq 'HASH';
		my $line = join(' ', grep { length $_ } (
			_ui_protocol_ui('Call'), $row->{'minute'}, $row->{'provider'}, $row->{'model'}, $row->{'tokens'}));
		push @lines, $line if length $line;
	}
	return \@lines;
}

sub _ui_protocol_intelligence_screen {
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

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_text('title', [$pad, $pad, $text_w, 14], _ui_protocol_ui('Intelligence'), '#ffffff', 2),
	);

	my $y = $pad + 22;
	my @summary = (
		sprintf('%s: %s (%s %s)', _ui_protocol_ui('Tokens today'), $state->{'today_tokens'} // '0',
			$state->{'today_calls'} // '0', _ui_protocol_ui('calls')),
		sprintf('%s: %s', _ui_protocol_ui('Tokens, 7 days'), $state->{'week_tokens'} // '0'),
		sprintf('%s: %s', _ui_protocol_ui('Tokens, 30 days'), $state->{'month_tokens'} // '0'),
		sprintf('%s: %s %s %s (%s%%)', _ui_protocol_ui('House daily budget'),
			$state->{'budget_spent'} // '0', _ui_protocol_ui('of'), $state->{'budget_cap'} // '0',
			$state->{'budget_percent'} // '0.0'),
	);
	for my $index (0 .. $#summary) {
		push @items, ui_protocol_text("summary_$index", [$pad, $y, $text_w, 7],
			ui_protocol_fit_text($summary[$index], $text_w, 1), '#a0afc3', 1);
		$y += 12;
	}

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $y + 6;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $rows = _ui_protocol_intelligence_lines($state);
	my $row_h = 16;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = scalar(@{$rows}) * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_INTELLIGENCE_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_INTELLIGENCE_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('intelligence', [$pad, $list_y, $text_w, $list_h],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [$pad + 2, $list_y + 2, $text_w - 10, $list_h - 4];
	if (!@{ $rows }) {
		push @items, ui_protocol_text('empty', [$pad + 8, $list_y + 10, $text_w - 16, 7],
			_ui_protocol_ui('No calls recorded yet.'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#{ $rows }) {
			my $line_y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("line_$index", [$pad + 6, $line_y, $text_w - 20, $row_h - 4],
				ui_protocol_fit_text($rows->[$index], $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}
	push @items, ui_protocol_button('refresh', [$pad, $button_y, 110, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'intelligence.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_intelligence_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_INTELLIGENCE_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_INTELLIGENCE_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_INTELLIGENCE_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_intelligence_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'intelligence.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'intelligence') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		return _ui_protocol_intelligence_scroll(($delta >= 0 ? 16 : -16) * $notches);
	}
	if ($kind eq 'key' && $target eq 'intelligence') {
		my %steps = ( Down => 16, Up => -16, PageDown => 64, PageUp => -64, Home => -999999, End => 999999 );
		return _ui_protocol_intelligence_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'intelligence',
	title => 'Intelligence',
	source => sub { return _ui_protocol_intelligence_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_intelligence_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_intelligence_action($message);
	},
);

1;

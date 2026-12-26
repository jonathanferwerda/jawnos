package subs;

# UiFolders: the Folders app's protocol screen.
#
# Read-only glance over a folder listing inside home (subs::folders_home_listing):
# it lists folders first, then files and sealed names, opens a child folder,
# shows the archive queue (subs::folders_pending_queue) and this machine's
# free space (subs::folders_home_status).  It keeps the same private lock as
# the spoken answer, scrolls with the wheel and keys and re-reads on Refresh.
# Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_FOLDERS_VIEW = (
	scroll => 0, scroll_max => 0, rel => '', names => [], dirs => [],
);

sub _ui_protocol_folders_view {
	return \%UI_PROTOCOL_FOLDERS_VIEW;
}

sub _ui_protocol_folders_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_folders_source {
	local $@;
	my $rel = _ui_protocol_folders_clean($UI_PROTOCOL_FOLDERS_VIEW{'rel'});
	my $res = eval { &subs::folders_home_listing($rel) };
	$res = { ok => 0, entries => [], name => '', error => '' } unless ref $res eq 'HASH';
	my @entries;
	foreach my $entry (@{ ref $res->{'entries'} eq 'ARRAY' ? $res->{'entries'} : [] }) {
		next unless ref $entry eq 'HASH';
		my $name = _ui_protocol_folders_clean($entry->{'name'});
		next unless length $name;
		push @entries, {
			name => $name,
			dir => $entry->{'dir'} ? 1 : 0,
			sealed => $entry->{'sealed'} ? 1 : 0,
		};
	}
	my (@pending, $free_text, $total_text);
	unless ($res->{'locked'}) {
		my $pending_raw = eval { &subs::folders_pending_queue() } || [];
		foreach my $job (@{ ref $pending_raw eq 'ARRAY' ? $pending_raw : [] }) {
			next unless ref $job eq 'HASH';
			my $line = _ui_protocol_folders_clean($job->{'line'});
			next unless length $line;
			push @pending, {
				id => _ui_protocol_folders_clean($job->{'id'}),
				task => _ui_protocol_folders_clean($job->{'task'}),
				state => _ui_protocol_folders_clean($job->{'state'}),
				line => $line,
			};
		}
		my $status = eval { &subs::folders_home_status() } || {};
		if (ref $status eq 'HASH') {
			$free_text = _ui_protocol_folders_clean($status->{'free_text'});
			$total_text = _ui_protocol_folders_clean($status->{'total_text'});
		}
	}
	return {
		ok => $res->{'ok'} ? 1 : 0,
		locked => $res->{'locked'} ? 1 : 0,
		name => _ui_protocol_folders_clean($res->{'name'}),
		rel => $rel,
		error => _ui_protocol_folders_clean($res->{'error'}),
		entries => \@entries,
		pending => \@pending,
		free_text => (defined $free_text ? $free_text : ''),
		total_text => (defined $total_text ? $total_text : ''),
		scroll => int($UI_PROTOCOL_FOLDERS_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_folders_line {
	my ($entry) = @_;
	my $line = _ui_protocol_folders_clean($entry->{'name'});
	$line .= '/' if $entry->{'dir'};
	$line .= ' (' . _ui_protocol_ui('sealed') . ')' if $entry->{'sealed'};
	return $line;
}

sub _ui_protocol_folders_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $rows_in = ref $state->{'entries'} eq 'ARRAY' ? $state->{'entries'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$rows_in};
	my $pending_in = ref $state->{'pending'} eq 'ARRAY' ? $state->{'pending'} : [];
	my @pending = grep { ref $_ eq 'HASH' } @{$pending_in};
	my $count = scalar @rows;
	my $pending_count = scalar @pending;
	my $locked = $state->{'locked'} ? 1 : 0;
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
			_ui_protocol_ui('Folders'), '#ffffff', 2),
	);
	my $count_text;
	if ($locked) {
		$count_text = _ui_protocol_ui('Locked');
	}
	elsif (length $state->{'error'}) {
		$count_text = $state->{'error'};
	}
	else {
		my $label = length $state->{'name'} ? $state->{'name'} : _ui_protocol_ui('Home');
		my $n = !$count ? _ui_protocol_ui('No entries')
			: $count == 1 ? _ui_protocol_ui('1 entry')
			: sprintf('%d %s', $count, _ui_protocol_ui('entries'));
		$count_text = $label . ' - ' . $n;
	}
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);

	my $meta_y = $pad + 30;
	unless ($locked) {
		my $free_text = _ui_protocol_folders_clean($state->{'free_text'});
		if (length $free_text) {
			my $total_text = _ui_protocol_folders_clean($state->{'total_text'});
			my $space_text = _ui_protocol_ui('Free space') . ': ' . $free_text
				. (length $total_text ? ' ' . _ui_protocol_ui('of') . ' ' . $total_text : '');
			push @out, ui_protocol_text('space', [ $pad, $meta_y, $text_w, 7 ],
				ui_protocol_fit_text($space_text, $text_w, 1), '#a0afc3', 1);
			$meta_y += 10;
		}
		my $pending_text = $pending_count
			? sprintf('%d %s', $pending_count, _ui_protocol_ui('pending'))
			: _ui_protocol_ui('No pending jobs');
		push @out, ui_protocol_text('pending_count', [ $pad, $meta_y, $text_w, 7 ],
			ui_protocol_fit_text($pending_text, $text_w, 1), '#a0afc3', 1);
		$meta_y += 10;
	}

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $meta_y + 2;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $total_rows = $count + ($locked ? 0 : $pending_count);
	my $scroll_max = $total_rows * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_FOLDERS_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_FOLDERS_VIEW{'scroll_max'} = $scroll_max;
	$UI_PROTOCOL_FOLDERS_VIEW{'names'} = [ map { $_->{'name'} } @rows ];
	$UI_PROTOCOL_FOLDERS_VIEW{'dirs'} = [ map { $_->{'dir'} ? 1 : 0 } @rows ];

	push @out, ui_protocol_list('entries', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		my $placeholder = $locked ? _ui_protocol_ui('Folder is locked')
			: length $state->{'error'} ? $state->{'error'}
			: _ui_protocol_ui('This folder is empty');
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			ui_protocol_fit_text($placeholder, $text_w - 16, 1), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			my $line = ui_protocol_fit_text(_ui_protocol_folders_line($rows[$index]), $text_w - 20, 1);
			if ($rows[$index]->{'dir'}) {
				push @out, ui_protocol_button("entry_$index",
					[ $pad + 4, $y, $text_w - 16, $row_h - 2 ],
					$line, '#182636', '#ffffff', "folders.open:$index",
					radius => 4, clip => $clip, scale => 1);
			}
			else {
				push @out, ui_protocol_text("entry_$index",
					[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
					$line, '#ffffff', 1, clip => $clip);
			}
		}
	}
	unless ($locked) {
		for my $index (0 .. $#pending) {
			my $row = $count + $index;
			my $y = $list_y + 4 + $row * $row_h - $scroll;
			push @out, ui_protocol_text("pending_$index",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_folders_clean($pending[$index]->{'line'}), $text_w - 20, 1),
				'#a0afc3', 1, clip => $clip);
		}
	}

	if (length _ui_protocol_folders_clean($state->{'rel'})) {
		push @out, ui_protocol_button('back', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Back'), '#233044', '#ffffff', 'folders.back', radius => 6);
		push @out, ui_protocol_button('refresh', [ $pad + 122, $button_y, 110, $button_h ],
			_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'folders.refresh', radius => 6);
	}
	else {
		push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'folders.refresh', radius => 6);
	}
	return \@out;
}

sub _ui_protocol_folders_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_FOLDERS_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_FOLDERS_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_FOLDERS_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_folders_open {
	my ($index) = @_;
	my $names = ref $UI_PROTOCOL_FOLDERS_VIEW{'names'} eq 'ARRAY' ? $UI_PROTOCOL_FOLDERS_VIEW{'names'} : [];
	my $dirs = ref $UI_PROTOCOL_FOLDERS_VIEW{'dirs'} eq 'ARRAY' ? $UI_PROTOCOL_FOLDERS_VIEW{'dirs'} : [];
	return { handled => 1 } unless $index >= 0 && $index < scalar @{$names} && $dirs->[$index];
	my $name = $names->[$index];
	return { handled => 1 } unless defined $name && length $name;
	my $rel = _ui_protocol_folders_clean($UI_PROTOCOL_FOLDERS_VIEW{'rel'});
	$UI_PROTOCOL_FOLDERS_VIEW{'rel'} = length $rel ? $rel . '/' . $name : $name;
	$UI_PROTOCOL_FOLDERS_VIEW{'scroll'} = 0;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_folders_back {
	my $rel = _ui_protocol_folders_clean($UI_PROTOCOL_FOLDERS_VIEW{'rel'});
	if ($rel =~ m{^(.*)/[^/]+$}) {
		$UI_PROTOCOL_FOLDERS_VIEW{'rel'} = $1;
	}
	else {
		$UI_PROTOCOL_FOLDERS_VIEW{'rel'} = '';
	}
	$UI_PROTOCOL_FOLDERS_VIEW{'scroll'} = 0;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_folders_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'folders.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if (($kind eq 'press' || !length $kind) && $value =~ /^folders\.open:(\d+)$/) {
		return _ui_protocol_folders_open(int($1));
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'folders.back' || $target eq 'back')) {
		return _ui_protocol_folders_back();
	}
	if ($kind eq 'scroll' && $target eq 'entries') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_folders_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'entries') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_folders_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'folders',
	title => 'Folders',
	source => sub { return _ui_protocol_folders_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_folders_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_folders_action($message);
	},
);

1;

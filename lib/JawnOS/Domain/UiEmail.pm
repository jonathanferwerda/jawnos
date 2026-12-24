package subs;

# UiEmail: the Email app's protocol screen.
#
# It reads the folder counts through Manager::email_folder_counts() and the
# person's extra folders through Manager::email_extra_folders(), lists each
# folder with its count and re-reads on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_EMAIL_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_email_view {
	return \%UI_PROTOCOL_EMAIL_VIEW;
}

sub _ui_protocol_email_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_email_label {
	my ($value) = @_;
	my $name = _ui_protocol_email_clean($value);
	return '' unless length $name;
	local $@;
	my $formatted = eval { &subs::format_name($name) };
	return _ui_protocol_email_clean(defined $formatted && length $formatted ? $formatted : $name);
}

sub _ui_protocol_email_source {
	local $@;
	my $counts = eval { &Manager::email_folder_counts() };
	$counts = ref $counts eq 'HASH' ? $counts : {};
	my $extra = eval { &Manager::email_extra_folders() } || [];
	my @names = (qw(inbox starred drafts trash), @{ ref $extra eq 'ARRAY' ? $extra : [] });
	my %seen;
	my @folders;
	foreach my $raw_name (@names) {
		my $name = _ui_protocol_email_clean($raw_name);
		next unless length $name;
		next if $seen{$name}++;
		my $count = defined $counts->{$name} && "$counts->{$name}" =~ /^\d+$/
			? int($counts->{$name}) : 0;
		push @folders, { name => $name, count => $count };
	}
	return {
		ok => 1,
		folders => \@folders,
		scroll => int($UI_PROTOCOL_EMAIL_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_email_folder_label {
	my ($name) = @_;
	my $clean = _ui_protocol_email_clean($name);
	return _ui_protocol_ui('Inbox') if $clean eq 'inbox';
	return _ui_protocol_ui('Starred') if $clean eq 'starred';
	return _ui_protocol_ui('Drafts') if $clean eq 'drafts';
	return _ui_protocol_ui('Trash') if $clean eq 'trash';
	return _ui_protocol_email_label($clean);
}

sub _ui_protocol_email_line {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $label = _ui_protocol_email_folder_label($entry->{'name'});
	my $count = int($entry->{'count'} || 0);
	return sprintf('%s (%d)', $label, $count);
}

sub _ui_protocol_email_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $folders = ref $state->{'folders'} eq 'ARRAY' ? $state->{'folders'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$folders};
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
			_ui_protocol_ui('Email'), '#ffffff', 2),
	);
	my $count_text = !$count ? _ui_protocol_ui('No folders')
		: $count == 1 ? _ui_protocol_ui('1 folder')
		: sprintf('%d %s', $count, _ui_protocol_ui('folders'));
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
	$UI_PROTOCOL_EMAIL_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_EMAIL_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('folders', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			_ui_protocol_ui('No folders'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("folder_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_email_line($rows[$index]), $text_w - 20, 1),
				($rows[$index]->{'count'} || 0) > 0 ? '#ffffff' : '#a0afc3', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'email.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_email_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_EMAIL_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_EMAIL_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_EMAIL_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_email_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'email.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'folders') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_email_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'folders') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_email_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'email',
	title => 'Email',
	source => sub { return _ui_protocol_email_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_email_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_email_action($message);
	},
);

1;

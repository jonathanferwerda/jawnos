package subs;

# UiMailbox: the mailbox message-list protocol screen. Reads the Inbox folder
# rows through Manager::email_folder_rows, groups them into threads with
# Manager::email_threads and decrypts the visible page via
# Manager::email_thread_annotate + the house session suds. Read-only list.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_MAILBOX_VIEW = ( scroll => 0, scroll_max => 0, folder => 'inbox' );

sub _ui_protocol_mailbox_view { return \%UI_PROTOCOL_MAILBOX_VIEW; }

sub _ui_protocol_mailbox_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_mailbox_source {
	local $@;
	my $suds = eval { &subs::session_suds(undef) };
	my $rows = eval { Manager::email_folder_rows('inbox') };
	$rows = [] unless ref $rows eq 'ARRAY';
	my $threads = eval { Manager::email_threads($rows) };
	$threads = [] unless ref $threads eq 'ARRAY';
	eval { Manager::email_thread_annotate($threads, $suds) };
	my @messages;
	foreach my $t (@{$threads}) {
		next unless ref $t eq 'HASH';
		my $last = ref $t->{'last'} eq 'HASH' ? $t->{'last'} : {};
		my $subject = _ui_protocol_mailbox_clean($t->{'subject'});
		my $party = _ui_protocol_mailbox_clean($t->{'party'} || $last->{'email'});
		my $snippet = _ui_protocol_mailbox_clean($t->{'snippet'});
		my $head = length $subject ? $subject : (length $party ? $party : _ui_protocol_ui('No subject'));
		my $line = $head;
		$line .= ' - ' . $snippet if length $snippet;
		my $unread = int($t->{'unread'} || 0);
		$line = "($unread) $line" if $unread > 0;
		push @messages, { timestamp => int($last->{'timestamp'} || 0), line => $line };
	}
	return { ok => 1, folder => 'inbox', messages => \@messages,
		scroll => int($UI_PROTOCOL_MAILBOX_VIEW{'scroll'} || 0) };
}

sub _ui_protocol_mailbox_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480; $w = 240 if $w < 240;
	my $h = int($height || 0) || 320; $h = 180 if $h < 180;
	my $pad = int($w / 24); $pad = 12 if $pad < 12; $pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;
	my $all = ref $state->{'messages'} eq 'ARRAY' ? $state->{'messages'} : [];
	my @rows = grep { ref $_ eq 'HASH' && length _ui_protocol_mailbox_clean($_->{'line'}) } @{$all};

	my @items = (
		ui_protocol_panel('bg', [0, 0, $w, $h], '#0d1117'),
		ui_protocol_text('title', [$pad, $pad, $text_w, 14], _ui_protocol_ui('Mailbox'), '#ffffff', 2),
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
	$UI_PROTOCOL_MAILBOX_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_MAILBOX_VIEW{'scroll_max'} = $scroll_max;

	my $count = scalar @rows;
	my $count_text = !$count ? _ui_protocol_ui('No messages')
		: $count == 1 ? _ui_protocol_ui('1 message')
		: sprintf('%d %s', $count, _ui_protocol_ui('messages'));
	push @items, ui_protocol_text('count', [$pad, $pad + 20, $text_w, 7], $count_text, '#a0afc3', 1);
	push @items, ui_protocol_list('messages', [$pad, $list_y, $text_w, $list_h],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [$pad + 2, $list_y + 2, $text_w - 10, $list_h - 4];
	if (!$count) {
		push @items, ui_protocol_text('empty', [$pad + 8, $list_y + 10, $text_w - 16, 7],
			_ui_protocol_ui('No messages'), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $line = _ui_protocol_mailbox_clean($rows[$index]{'line'});
			my $y = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("msg_$index", [$pad + 6, $y, $text_w - 20, $row_h - 4],
				ui_protocol_fit_text($line, $text_w - 20, 1), '#ffffff', 1, clip => $clip);
		}
	}
	push @items, ui_protocol_button('refresh', [$pad, $button_y, 110, $button_h],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'mailbox.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_mailbox_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_MAILBOX_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_MAILBOX_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0; $next = $max if $next > $max;
	$UI_PROTOCOL_MAILBOX_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_mailbox_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind) && ($value eq 'mailbox.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'messages') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1; $notches = 1 if $notches < 1;
		return _ui_protocol_mailbox_scroll(($delta >= 0 ? 24 : -24) * $notches);
	}
	if ($kind eq 'key' && $target eq 'messages') {
		my %steps = ( Down => 24, Up => -24, PageDown => 96, PageUp => -96, Home => -999999, End => 999999 );
		return _ui_protocol_mailbox_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'mailbox',
	title => 'Mailbox',
	source => sub { return _ui_protocol_mailbox_source(); },
	screen => sub { my ($s, $w, $h) = @_; return _ui_protocol_mailbox_screen($s, $w, $h); },
	action => sub { my ($m) = @_; return _ui_protocol_mailbox_action($m); },
);

1;

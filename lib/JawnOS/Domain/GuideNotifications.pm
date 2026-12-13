package subs;

# The Guide's notifications answers: the house's own notices as the
# Notifications panel shows them - the newest first, by tag or by the app
# that announced them, searched over their words, the unread ones and the
# seen ones told apart, one notice read in full, and counts by app, by tag
# and by period. Read-only and bounded.
#
# Sources are the panel's own rows and mark, read directly (a Domain sub
# may not call Manager subs): notification_grabber's table read (the
# notifications rows, newest first - the panel caps its list at 100, this
# answer reads 200 and speaks at most 20), and the house seen mark the
# status route and the taskbar bell share: the notifications/seen setting
# on the 'all' device row, a millisecond watermark. A notice is unread
# exactly when its timestamp is after that mark, the same arithmetic the
# taskbar widget paints; a house that has never opened the list has no
# mark yet, and the widget then counts from now, so this answer does the
# same rather than calling the whole history unread.
#
# The panel applies no visibility or private filter to these rows - its
# list is every row in the table (its own app filter and search settings
# aside, which narrow the window, not the table) - so this answer mirrors
# that: there is no private column on the table and no fingerprint gate
# here, and a row is never hidden for its app, role or ost. There is also
# no expiry field on a notice, so no expiring-soon answer is offered.
#
# Boundaries: reminders are the Clock's future timers (the Reminders view
# reads the clock state, not this table), and email, chat and phone
# notification sources named by name stay with their own lanes. Writing
# stays with the staged notifications app actions (clear, seen) through
# help::notifications_intent_plan: nothing here clears a notice or moves
# the seen mark.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Scalar::Util qw(blessed);

sub _guide_notifications_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_notifications_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_notifications_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $when = localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

sub _guide_notifications_clock {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $clock = localtime(int($ms / 1000))->strftime('%I:%M%p');
	$clock =~ s/^0//;
	$clock = lc $clock;
	$clock =~ s/:00(?=[ap]m\z)//;
	return $clock;
}

# Every notifications row, newest first, bounded - the same order the
# panel and the status route read. A row whose timestamp will not read as
# a moment is skipped, never guessed at.
sub _guide_notifications_rows {
	my $rows = eval {
		&subs::db_query(
			'select uuid, timestamp, message, title, tag, id, image, server_time, ost, role, app from notifications order by cast(timestamp as integer) desc limit 200',
		)->hashes;
	} || [];
	$rows = $rows->to_array if blessed($rows) && $rows->can('to_array');
	$rows = [] unless ref $rows eq 'ARRAY';
	my @kept;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next unless defined $row->{'timestamp'} && $row->{'timestamp'} =~ /^\d+$/;
		$row->{'ts'} = 0 + $row->{'timestamp'};
		push @kept, $row;
	}
	return \@kept;
}

# The house seen mark: the stored watermark on the 'all' device row, or
# the anchor moment when no mark is stored yet (the taskbar's own seed).
sub _guide_notifications_seen {
	my ($anchor) = @_;
	my $stored = eval { &subs::setting_grabber({ app => 'notifications', setting => 'seen', device => 'all' }) };
	$stored = _guide_notifications_num($stored);
	$stored = 0 unless defined $stored && $stored > 0;
	return {
		stored => $stored,
		effective => $stored > 0 ? $stored : $anchor,
	};
}

# A notice's readable words: its message with any markup gone, falling
# back to its tag exactly as the panel's row falls back.
sub _guide_notifications_message {
	my ($row) = @_;
	my $text = _guide_notifications_clean($row->{'message'} // '');
	$text = _guide_notifications_clean($row->{'tag'} // '') unless length $text;
	$text =~ s/<[^>]+>/ /g;
	$text =~ s/&nbsp;/ /g;
	$text =~ s/&amp;/&/g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _guide_notifications_title {
	my ($row) = @_;
	my $title = _guide_notifications_clean($row->{'title'} // '');
	$title =~ s/<[^>]+>/ /g;
	$title =~ s/\s+/ /g;
	$title =~ s/^\s+|\s+$//g;
	return $title;
}

# Who announced a notice, as the panels name it: the app's own formatted
# name, or the title when the row names no app.
sub _guide_notifications_app_label {
	my ($row) = @_;
	return 'a notice' unless ref $row eq 'HASH';
	my $app = _guide_notifications_clean($row->{'app'} // '');
	if (length $app) {
		my $name = eval { &subs::format_name($app) };
		$name = $app unless defined $name && length $name;
		# The stored app key is usually lowercase; a notice reads better
		# with its announcer's name capitalised, like the panels show it.
		return ucfirst $name;
	}
	my $title = _guide_notifications_title($row);
	return length $title ? $title : 'a notice';
}

sub _guide_notifications_line {
	my ($row) = @_;
	my $title = _guide_notifications_title($row);
	$title = _guide_notifications_app_label($row) unless length $title;
	my $text = _guide_notifications_clock($row->{'ts'}) . ' ' . $title;
	my $message = _guide_notifications_message($row);
	if (length $message && lc $message ne lc $title) {
		$message = substr($message, 0, 120) . '...' if length $message > 120;
		$text .= ': ' . $message;
	}
	return $text;
}

sub _guide_notifications_one_text {
	my ($row, $seen_effective) = @_;
	my $title = _guide_notifications_title($row);
	$title = _guide_notifications_app_label($row) unless length $title;
	my $speech = $title . ' at ' . _guide_notifications_when($row->{'ts'});
	my $label = _guide_notifications_app_label($row);
	$speech .= ' from ' . $label if lc $label ne lc $title;
	my $tag = _guide_notifications_clean($row->{'tag'} // '');
	$speech .= ', tagged ' . $tag if length $tag;
	$speech .= length(_guide_notifications_clean($row->{'image'} // '')) ? ', with an image' : '';
	$speech .= $row->{'ts'} > $seen_effective ? ', unread' : ', seen';
	my $message = _guide_notifications_message($row);
	$message =~ s/\.*\z//;
	$speech .= ': ' . $message if length $message && lc $message ne lc $title;
	$speech .= '.';
	return $speech;
}

sub _guide_notifications_match {
	my ($row, $want) = @_;
	if (length($want->{'tag'} // '')) {
		return 0 unless lc(_guide_notifications_clean($row->{'tag'} // '')) =~ /\Q\L$want->{'tag'}\E/;
	}
	if (length($want->{'app'} // '')) {
		my $app = lc _guide_notifications_clean($row->{'app'} // '');
		my $label = lc _guide_notifications_app_label($row);
		return 0 unless $label eq lc $want->{'app'} || $app eq lc $want->{'app'};
	}
	if (length($want->{'q'} // '')) {
		my $hay = lc join ' ', _guide_notifications_title($row),
			_guide_notifications_message($row),
			(_guide_notifications_clean($row->{'tag'} // '')),
			(_guide_notifications_clean($row->{'app'} // '')),
			_guide_notifications_app_label($row);
		foreach my $token (split /\s+/, lc $want->{'q'}) {
			next unless length $token;
			return 0 unless index($hay, $token) >= 0;
		}
	}
	return 1;
}

# Answer one notifications question. $args: mode (list, latest, unread,
# seen, search, one, counts, status), tag, app, q/search, uuid, period,
# count, timestamp. Returns {ok, speech} or {ok => 0, error}. Read-only:
# nothing here clears a notice or moves the seen mark.
sub guide_notifications_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_notifications_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'list' unless length $mode;
	$mode = 'list' if $mode eq 'recent' || $mode eq 'all';
	$mode = 'latest' if $mode eq 'newest';
	$mode = 'unread' if $mode eq 'unseen' || $mode eq 'new';
	$mode = 'seen' if $mode eq 'read';
	$mode = 'search' if $mode eq 'find';
	$mode = 'one' if $mode eq 'detail' || $mode eq 'single';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'status' if $mode eq 'summary';
	my %known = map { $_ => 1 } qw(list latest unread seen search one counts status);
	return { ok => 0, error => 'I could not read that notifications question.' } unless $known{$mode};

	my $anchor = _guide_notifications_num($args->{'timestamp'});
	if (defined $anchor && $anchor > 0 && $anchor < 100000000000) {
		$anchor *= 1000;
	}
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;
	$anchor = int($anchor);

	my $count = _guide_notifications_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $seen = _guide_notifications_seen($anchor);
	my $rows = _guide_notifications_rows();

	my $period_word = _guide_notifications_clean($args->{'period'});
	my ($begin, $end);
	if (length $period_word && $mode ne 'status') {
		my $w = eval { &subs::_guide_accounting_period($period_word, $anchor) };
		if (ref $w eq 'ARRAY' && defined $w->[0] && defined $w->[1]) {
			($begin, $end) = ($w->[0], $w->[1]);
		}
	}

	my %want;
	$want{'tag'} = _guide_notifications_clean($args->{'tag'});
	$want{'q'} = _guide_notifications_clean($args->{'q'} // $args->{'search'});
	my $app_word = _guide_notifications_clean($args->{'app'});
	if (length $app_word) {
		my $unformatted = eval { &subs::unformat_name($app_word) };
		$want{'app'} = (defined $unformatted && length $unformatted) ? $unformatted : $app_word;
	}

	my @filtered = grep { _guide_notifications_match($_, \%want) } @{$rows};
	if (defined $begin && defined $end) {
		@filtered = grep { $_->{'ts'} >= $begin && $_->{'ts'} < $end } @filtered;
	}

	if (length $app_word && @filtered) {
		# The filter phrase speaks the announcing app's formatted name when
		# the filter matched a notice, so "from clock" reads as "from Clock";
		# an unknown name with no match stays as the person typed it.
		my $formatted = eval { &subs::format_name($want{'app'}) };
		$app_word = $formatted if defined $formatted && length $formatted;
	}

	my $filter_phrase = '';
	$filter_phrase .= ' tagged ' . $want{'tag'} if length $want{'tag'};
	$filter_phrase .= ' from ' . $app_word if length $app_word;
	$filter_phrase .= ' matching ' . $want{'q'} if length $want{'q'};
	$filter_phrase .= ' ' . $period_word if length $period_word && defined $begin;

	my $list_speech = sub {
		my ($title, $pool) = @_;
		return 'No ' . lc($title) . $filter_phrase . '.' unless @{$pool};
		my @spoken = map { _guide_notifications_line($_) }
			@{$pool}[0 .. (@{$pool} < $count ? $#{$pool} : $count - 1)];
		my $speech = $title . $filter_phrase . ' (' . scalar(@{$pool}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$pool} - $count) . ' more' if @{$pool} > $count;
		return $speech . '.';
	};

	if ($mode eq 'one') {
		my $uuid = _guide_notifications_clean($args->{'uuid'} // '');
		my $row;
		if (length $uuid) {
			my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid } @{$rows};
			$row = $hit;
		}
		elsif (@filtered) {
			$row = $filtered[0];
		}
		return { ok => 1, speech => 'No notification matches that.' } unless $row;
		return { ok => 1, speech => _guide_notifications_one_text($row, $seen->{'effective'}) };
	}

	if ($mode eq 'search') {
		return { ok => 0, error => 'Name the words, a tag or an app to search the notifications for.' }
			unless length $want{'tag'} || length $want{'app'} || length $want{'q'};
		return { ok => 1, speech => $list_speech->('Notifications', \@filtered) };
	}

	if ($mode eq 'latest') {
		return { ok => 1, speech => 'No notifications' . $filter_phrase . '.' } unless @filtered;
		return { ok => 1, speech => 'Latest notification' . $filter_phrase . ': '
			. _guide_notifications_line($filtered[0]) . '.' };
	}

	if ($mode eq 'unread') {
		my @pool = grep { $_->{'ts'} > $seen->{'effective'} } @filtered;
		return { ok => 1, speech => $list_speech->('Unread notifications', \@pool) };
	}

	if ($mode eq 'seen') {
		my @pool = grep { $_->{'ts'} <= $seen->{'effective'} } @filtered;
		return { ok => 1, speech => $list_speech->('Seen notifications', \@pool) };
	}

	if ($mode eq 'counts') {
		my $unread_n = grep { $_->{'ts'} > $seen->{'effective'} } @filtered;
		my $seen_n = scalar(@filtered) - $unread_n;
		my $speech = scalar(@filtered) . ' notification' . (@filtered == 1 ? '' : 's') . $filter_phrase
			. ': ' . $unread_n . ' unread, ' . $seen_n . ' seen';
		my %by_app;
		foreach my $row (@filtered) {
			$by_app{ _guide_notifications_app_label($row) }++;
		}
		if (keys %by_app) {
			my @parts = map { $_ . ' ' . $by_app{$_} }
				sort { $by_app{$b} <=> $by_app{$a} || $a cmp $b } keys %by_app;
			$speech .= '. By app: ' . join(', ', @parts);
		}
		my %by_tag;
		foreach my $row (@filtered) {
			my $tag = _guide_notifications_clean($row->{'tag'} // '');
			$by_tag{$tag}++ if length $tag;
		}
		if (keys %by_tag) {
			my @tags = sort { $by_tag{$b} <=> $by_tag{$a} || $a cmp $b } keys %by_tag;
			@tags = @tags[0 .. 4] if @tags > 5;
			$speech .= '. By tag: ' . join(', ', map { $_ . ' ' . $by_tag{$_} } @tags);
		}
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'status') {
		my $unread_n = grep { $_->{'ts'} > $seen->{'effective'} } @{$rows};
		my $seen_n = scalar(@{$rows}) - $unread_n;
		my $speech = 'Notifications: ' . scalar(@{$rows}) . ' in all, '
			. $unread_n . ' unread and ' . $seen_n . ' seen';
		$speech .= $seen->{'stored'} > 0
			? ' (the list was last opened ' . _guide_notifications_when($seen->{'stored'}) . ')'
			: ' (the list has not been opened yet)';
		if (@{$rows}) {
			$speech .= '; latest is ' . _guide_notifications_line($rows->[0]);
		}
		return { ok => 1, speech => $speech . '.' };
	}

	# list
	return { ok => 1, speech => $list_speech->('Notifications', \@filtered) };
}

1;

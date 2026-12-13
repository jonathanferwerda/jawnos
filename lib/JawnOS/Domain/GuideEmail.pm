package subs;

# The Guide's email answers: what the mailbox holds, read the panel's own
# way - folder by status, unread as not seen, subject and body decrypted
# under the session key exactly as the mail search reads them, so a sealed
# letter is named sealed and never guessed at. Read-only: sending, moving
# and deleting stay with the email app actions, staged for confirmation.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_email_suds {
	my $suds = eval { &subs::suds_grabber() };
	return (defined $suds && length $suds) ? $suds : undef;
}

sub _guide_email_plain {
	my ($suds, $cipher) = @_;
	return '' unless defined $suds && defined $cipher && length $cipher;
	my $plain = eval { &subs::note_decrypter($suds, $cipher) };
	return defined $plain ? $plain : '';
}

sub _guide_email_subject {
	my ($suds, $row) = @_;
	my $plain = _guide_email_plain($suds, $row->{'subject'} // '');
	return $plain if length $plain;
	return (($row->{'subject'} // '') ne '') ? '(sealed)' : '(no subject)';
}

sub _guide_email_excerpt {
	my ($suds, $row, $cap) = @_;
	my $body = _guide_email_plain($suds, $row->{'body'} // '');
	if (!length $body && ($row->{'body'} // '') ne '') {
		return '(sealed)';
	}
	$body =~ s/<[^>]+>/ /g;
	$body =~ s/&nbsp;/ /g;
	$body =~ s/&amp;/&/g;
	$body =~ s/\s+/ /g;
	$body =~ s/^\s+|\s+$//g;
	$cap = 280 unless defined $cap && $cap > 0;
	if (length $body > $cap) {
		$body = substr($body, 0, $cap) . '...';
	}
	return $body;
}

sub _guide_email_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y');
}

sub _guide_email_rows {
	my ($folder, $begin, $end) = @_;
	my $where;
	if (!defined $folder || $folder eq '' || $folder eq 'inbox') {
		$where = "status = 'inbox'";
	}
	elsif ($folder eq 'drafts') {
		$where = "status = 'draft'";
	}
	elsif ($folder eq 'starred') {
		$where = "starred = 'yes' and coalesce(status,'') != 'trash'";
	}
	elsif ($folder eq 'all') {
		$where = "coalesce(status,'') != 'trash' and coalesce(status,'') != 'ignored'";
	}
	else {
		$where = 'status = ?';
	}
	my @args;
	if ($where eq 'status = ?') {
		push @args, $folder;
	}
	if (defined $begin && defined $end) {
		$where .= ' and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ?';
		push @args, $begin, $end;
	}
	my $rows = eval {
		&subs::db_query("select * from mailbox where $where order by cast(timestamp as integer) desc", @args)->hashes;
	} || [];
	return $rows;
}

sub _guide_email_line {
	my ($suds, $row) = @_;
	my $who = ($row->{'email'} // '') ne '' ? $row->{'email'} : '';
	return _guide_email_when($row->{'timestamp'}) . ' '
		. _guide_email_subject($suds, $row)
		. (($who ne '') ? ' from ' . $who : '');
}

sub _guide_email_folder_key {
	my ($words) = @_;
	$words = lc(defined $words ? $words : '');
	$words =~ s/^\s+|\s+$//g;
	$words =~ s/\s+/_/g;
	return 'inbox' unless length $words;
	return 'drafts' if $words eq 'draft';
	return 'all' if $words eq 'everything';
	return eval { &subs::unformat_name($words) } || $words;
}

# Answer one email question. $args: mode (count, latest, list, unread,
# search, from, read, folders, starred, thread, attachments), folder, q,
# from, uuid, thread, period, count, timestamp. Returns {ok, speech} or
# {ok => 0, error}.
sub guide_email_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $anchor = _guide_accounting_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'count' unless length $mode;
	$mode = 'search' if $mode eq 'find';
	my %known = map { $_ => 1 } qw(count latest list unread search from read folders starred thread attachments);
	return { ok => 0, error => 'I could not read that mail question.' } unless $known{$mode};

	my $folder = _guide_email_folder_key($clean->($args->{'folder'}));
	my $count = _guide_accounting_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	my $suds = _guide_email_suds();

	my ($begin, $end);
	my $period = $clean->($args->{'period'});
	if (length $period) {
		(undef, $begin, $end) = (undef, undef, undef);
		my $w = _guide_accounting_period($period, $anchor);
		$begin = $w->[0];
		$end = $w->[1];
	}

	if ($mode eq 'folders') {
		my $custom_raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'email_folders' }) };
		my $custom = eval { decode_json($custom_raw // '[]') } || [];
		my @names = qw(inbox starred drafts sent outbox archive trash);
		push @names, @{$custom} if ref $custom eq 'ARRAY';
		my @spoken;
		foreach my $name (@names) {
			my $rows = _guide_email_rows($name, undef, undef);
			my $unread = grep { ($_->{'seen'} // '') ne 'yes' } @{$rows};
			push @spoken, $name . ' ' . $unread . ' unread of ' . scalar(@{$rows});
		}
		return { ok => 1, speech => 'Folders: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'thread') {
		my $uuid = $clean->($args->{'uuid'});
		my $thread = $clean->($args->{'thread'});
		if (length $uuid && !length $thread) {
			my $rows = eval { &subs::db_query('select thread from mailbox where uuid = ? limit 1', $uuid)->hashes } || [];
			$thread = $rows->[0]->{'thread'} // '' if @{$rows};
		}
		return { ok => 0, error => 'Name the letter whose thread to read.' } unless length $thread;
		my $rows = eval {
			&subs::db_query('select * from mailbox where thread = ? order by cast(timestamp as integer) asc', $thread)->hashes;
		} || [];
		return { ok => 1, speech => 'No letter carries that thread.' } unless @{$rows};
		my @spoken = map { _guide_email_line($suds, $_) } @{$rows};
		return { ok => 1, speech => 'Thread (' . scalar(@{$rows}) . ' letters): ' . join('; ', @spoken) . '.' };
	}

	my $rows = _guide_email_rows($folder, $begin, $end);

	if ($mode eq 'count') {
		my $unread = grep { ($_->{'seen'} // '') ne 'yes' } @{$rows};
		my $where = $folder eq 'inbox' ? 'in your inbox' : 'in ' . $folder;
		return { ok => 1, speech => $unread . ' unread ' . $where . ' (' . scalar(@{$rows}) . (@{$rows} == 1 ? ' letter' : ' letters') . ' in all).' };
	}

	if ($mode eq 'starred') {
		$folder = 'starred';
		$rows = _guide_email_rows('starred', $begin, $end);
	}

	if ($mode eq 'attachments') {
		my @with = grep { my $a = eval { decode_json($_->{'attachments'} // '[]') }; ref $a eq 'ARRAY' && @{$a} } @{$rows};
		return { ok => 1, speech => 'No letters with attachments in ' . $folder . '.' } unless @with;
		my @spoken = map { _guide_email_line($suds, $_) } @with[0 .. (@with < $count ? $#with : $count - 1)];
		return { ok => 1, speech => scalar(@with) . ' letter' . (@with == 1 ? '' : 's') . ' with attachments in ' . $folder . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'from') {
		my $sender = lc($clean->($args->{'from'}));
		return { ok => 0, error => 'Name the sender to read mail from.' } unless length $sender;
		my @tokens = grep { length } split /[\s_]+/, $sender;
		my @matched = grep {
			my $hay = lc(join ' ', ($_->{'email'} // ''), ($_->{'from_email'} // ''));
			my $ok = 1;
			$ok = 0 if grep { index($hay, $_) < 0 } @tokens;
			$ok;
		} @{$rows};
		return { ok => 1, speech => 'No mail from ' . $sender . ' in ' . $folder . '.' } unless @matched;
		my $latest = $matched[0];
		return { ok => 1, speech => scalar(@matched) . ' letter' . (@matched == 1 ? '' : 's') . ' from ' . $sender . ' in ' . $folder
			. '; latest is ' . _guide_email_line($suds, $latest) . '.' };
	}

	if ($mode eq 'search') {
		my $q = $clean->($args->{'q'} // $args->{'search'});
		return { ok => 0, error => 'Name the words to search mail for.' } unless length $q;
		my $needle = lc $q;
		my @matched = grep {
			my $hay = lc join ' ',
				_guide_email_plain($suds, $_->{'subject'} // ''),
				_guide_email_plain($suds, $_->{'body'} // ''),
				($_->{'email'} // ''), ($_->{'cc'} // ''), ($_->{'bcc'} // ''), ($_->{'from_email'} // '');
			index($hay, $needle) >= 0;
		} @{$rows};
		return { ok => 1, speech => 'No mail matches ' . $q . ' in ' . $folder . '.' } unless @matched;
		my @spoken = map { _guide_email_line($suds, $_) } @matched[0 .. (@matched < $count ? $#matched : $count - 1)];
		my $speech = scalar(@matched) . ' match' . (@matched == 1 ? '' : 'es') . ' for ' . $q . ' in ' . $folder . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@matched - $count) . ' more' if @matched > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'read') {
		my $uuid = $clean->($args->{'uuid'});
		my $row;
		if (length $uuid) {
			my $found = eval { &subs::db_query('select * from mailbox where uuid = ? limit 1', $uuid)->hashes } || [];
			$row = $found->[0] if @{$found};
		}
		else {
			my $q = $clean->($args->{'q'} // $args->{'search'});
			if (length $q) {
				my $needle = lc $q;
				my ($hit) = grep {
					my $hay = lc join ' ',
						_guide_email_plain($suds, $_->{'subject'} // ''),
						_guide_email_plain($suds, $_->{'body'} // ''),
						($_->{'email'} // ''), ($_->{'cc'} // ''), ($_->{'bcc'} // ''), ($_->{'from_email'} // '');
					index($hay, $needle) >= 0;
				} @{$rows};
				$row = $hit;
			}
			else {
				$row = $rows->[0];
			}
		}
		return { ok => 1, speech => 'No letter matches that.' } unless $row;
		my $who = ($row->{'email'} // '') ne '' ? $row->{'email'} : 'someone';
		return { ok => 1, speech => _guide_email_subject($suds, $row) . ' from ' . $who . ' on '
			. _guide_email_when($row->{'timestamp'}) . ': ' . _guide_email_excerpt($suds, $row, 400) };
	}

	# latest, list, unread, starred share the newest-first reading.
	my @view = @{$rows};
	if ($mode eq 'unread') {
		@view = grep { ($_->{'seen'} // '') ne 'yes' } @view;
	}
	my $noun = $mode eq 'latest' ? 'Latest' : $mode eq 'unread' ? 'Unread' : $mode eq 'starred' ? 'Starred' : 'Mail';
	if ($mode eq 'latest') {
		return { ok => 1, speech => 'No mail in ' . $folder . '.' } unless @view;
		my $row = $view[0];
		return { ok => 1, speech => 'Latest in ' . $folder . ': ' . _guide_email_line($suds, $row) . '.' };
	}
	return { ok => 1, speech => 'No mail in ' . $folder . '.' } unless @view;
	my $shown = @view < $count ? scalar @view : $count;
	my @spoken = map { _guide_email_line($suds, $_) } @view[0 .. $shown - 1];
	my $speech = $noun . ' in ' . $folder . ': ' . join('; ', @spoken);
	$speech .= '; and ' . (@view - $shown) . ' more' if @view > $shown;
	return { ok => 1, speech => $speech . '.' };
}

1;

package subs;

# The Guide's chat answers: the Chat panel's own conversations, grouped the
# way mail_checker (Manager/Part25) groups them - a ticket thread per person,
# an sms thread per number, a group text per phone thread id, and the LoRa
# thread - over the mailbox rows those roads file. Bodies are decrypted
# under the session key exactly as the panel decrypts them, so a message
# sealed to another key is named sealed and never guessed at. Read-only:
# sending stays with the staged chat send_text action, and the read-aloud
# rule with its staged read_aloud_rule action (see chat_intent_plan).
#
# Boundaries, by construction: a mailbox row is a chat row only when the
# panel would show it in Chat - status not ignored/draft, contact not the
# pen, and a phone or a ticket/LoRa contact to file it under. Email rows
# (the email column, no phone or contact) stay email_query's, pen rooms
# stay pen's, and calls/voicemail stay phone's: none of those rows group
# here, so none of them can be answered from here. The dial's construct
# threads carry no phone or contact either and are likewise left out.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_chat_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_chat_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_chat_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y');
}

sub _guide_chat_suds {
	my $suds = eval { &subs::suds_grabber() };
	return (defined $suds && length $suds) ? $suds : undef;
}

# Decrypt a chat body the way the panel does: note_decrypter under the
# session key with the row's ost, its html stripped for speech. A body that
# will not open is sealed, never guessed.
sub _guide_chat_plain {
	my ($suds, $row) = @_;
	my $cipher = $row->{'body'} // '';
	return '' unless defined $suds && defined $cipher && length $cipher;
	my $plain = eval { &subs::note_decrypter($suds, $cipher, $row->{'ost'}) };
	return defined $plain ? "$plain" : '';
}

sub _guide_chat_text {
	my ($suds, $row, $cap) = @_;
	my $body = $row->{'body'} // '';
	my $plain = _guide_chat_plain($suds, $row);
	if (!length $plain && length $body) {
		return '(sealed)';
	}
	$plain =~ s/<br\s*\/?>/ /gi;
	$plain =~ s/<[^>]+>/ /g;
	$plain =~ s/&nbsp;/ /g;
	$plain =~ s/&amp;/&/g;
	$plain =~ s/&lt;/</g;
	$plain =~ s/&gt;/>/g;
	$plain =~ s/&quot;/"/g;
	$plain =~ s/&#39;/'/g;
	$plain =~ s/\s+/ /g;
	$plain =~ s/^\s+|\s+$//g;
	$cap = 90 unless defined $cap && $cap > 0;
	if (length $plain > $cap) {
		$plain = substr($plain, 0, $cap) . '...';
	}
	return $plain;
}

sub _guide_chat_ts {
	my ($row) = @_;
	my $ts = $row->{'timestamp'};
	return 0 + $ts if defined $ts && !ref $ts && "$ts" =~ /^[0-9]+$/ && $ts > 0;
	my $st = $row->{'server_time'};
	return 0 + $st if defined $st && !ref $st && "$st" =~ /^[0-9]+$/;
	return 0;
}

# The house's own manager file, for direction; '' when this machine cannot
# mint one (a fixture), where status carries the direction instead.
sub _guide_chat_me {
	my $me = eval { &Manager::manager_file_maker('') };
	return (defined $me && !ref $me) ? "$me" : '';
}

sub _guide_chat_incoming {
	my ($row, $me) = @_;
	my $status = lc($row->{'status'} // '');
	return 0 if $status eq 'sent' || $status eq 'draft';
	return 1 if $status eq 'inbox' || $status eq 'received' || $status eq 'recieved';
	if (length($me // '')) {
		my $mine = eval { &subs::mail_message_incoming($row, $me) };
		return $mine ? 1 : 0 if defined $mine;
	}
	# No me to compare against: a row whose status does not carry the
	# direction and whose writer is not the house's own file reads incoming,
	# as the panel's fallback reads it.
	return 1;
}

sub _guide_chat_unread_row {
	my ($row, $me) = @_;
	return 0 unless _guide_chat_incoming($row, $me);
	return (($row->{'seen'} // '') ne 'yes') ? 1 : 0;
}

sub _guide_chat_digits {
	my ($v) = @_;
	my $d = defined $v && !ref $v ? "$v" : '';
	$d =~ s/\D+//g;
	$d =~ s/^1//;
	return $d;
}

sub _guide_chat_norm {
	my ($v) = @_;
	my $s = lc _guide_chat_clean($v);
	$s =~ s/^the\s+//;
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _guide_chat_format_name {
	my ($app) = @_;
	my $name = eval { &subs::format_name($app) };
	return (defined $name && length $name) ? $name : ($app // '');
}

# The names a group text wears: each number on its rows (phone and cc)
# resolved to the person the house holds it for, as mail_checker's group
# name resolves them. '' when no number names anyone.
sub _guide_chat_group_name {
	my ($rows) = @_;
	my (@names, %seen);
	foreach my $row (@{$rows || []}) {
		foreach my $num (($row->{'phone'} // ''), split(/,/, $row->{'cc'} // '')) {
			my $digits = _guide_chat_digits($num);
			next unless length $digits;
			next if $seen{$digits}++;
			my $apps_ref = eval { [&subs::contact_apps('phone', $digits)] } || [];
			my @apps = @{$apps_ref};
			my ($named) = grep { $_ !~ /^\d+$/ } @apps;
			push @names, _guide_chat_format_name($named || $apps[0] || $digits);
		}
	}
	return join(', ', @names);
}

# Every chat conversation the panel would list, newest first, each with its
# rows oldest-first, its latest row, its unread incoming count and the keys
# it can be named by. Grouping is mail_checker's recent list: LoRa by its
# contact, a ticket holder by ticket (their sms filed under their number
# joins the same thread), a group text by its phone thread id, and any
# other number by the number itself.
sub _guide_chat_conversations {
	my ($me) = @_;
	my $rows = eval {
		&subs::db_fresh(
			"select * from mailbox
			 where coalesce(status,'') not in ('ignored','draft')
			   and coalesce(contact,'') != 'pen'
			   and ((phone is not null and phone != '') or (contact is not null and contact != ''))
			   and not (coalesce(email,'') != '' and coalesce(phone,'') = '' and coalesce(contact,'') = '')
			 order by cast(timestamp as integer) desc, cast(server_time as integer) desc limit 2000"
		);
	} || [];
	$rows = [] unless ref $rows eq 'ARRAY';

	my $tickets = eval { &subs::db_fresh('select uuid, name, app from tickets') } || [];
	$tickets = [] unless ref $tickets eq 'ARRAY';
	my (%ticket_by_uuid, %ticket_by_app);
	foreach my $t (@{$tickets}) {
		next unless ref $t eq 'HASH' && length($t->{'uuid'} // '');
		$ticket_by_uuid{ $t->{'uuid'} } = $t;
		my $key = lc($t->{'app'} || $t->{'name'} || '');
		$ticket_by_app{$key} ||= $t if length $key;
	}

	my %by_key;
	foreach my $r (@{$rows}) {
		next unless ref $r eq 'HASH';
		my $contact = $r->{'contact'} // '';
		my $ph = _guide_chat_digits($r->{'phone'});
		next if $contact eq 'pen';
		# An email row that also carries a phone belongs to neither panel's
		# recent list by itself; the panel groups it by phone, which is the
		# sms road, so it stays - but a row whose only address is email was
		# excluded in SQL above.
		my ($key, $kind, $section, $uuid, $name, $phone, $thread_key, $app) = ('', '', '', '', '', '', '', '');
		if ($contact eq 'lora') {
			$key = 'lora';
			$kind = 'lora';
			$section = 'lora';
			$name = eval { &subs::lang('chat.lora') } || 'LoRa';
			$name = 'LoRa' unless length($name // '');
		}
		elsif (length $contact && $ticket_by_uuid{$contact}) {
			my $t = $ticket_by_uuid{$contact};
			$key = 'c:' . $t->{'uuid'};
			$uuid = $t->{'uuid'};
			$phone = $ph;
			$kind = 'chat';
			$section = 'tickets';
			$name = _guide_chat_format_name($t->{'app'} || $t->{'name'} || '');
			$app = $t->{'app'} || $t->{'name'} || '';
		}
		elsif (length($r->{'thread'} // '') && $r->{'thread'} =~ /^mms:/) {
			$key = 'g:' . $r->{'thread'};
			$thread_key = $r->{'thread'};
			$phone = $ph;
			$kind = 'group';
			$section = 'sms';
			$name = _guide_chat_group_name([$r]);
			$name = 'a group text' unless length $name;
		}
		elsif (length $ph) {
			my $apps_ref = eval { [&subs::contact_apps('phone', $ph)] } || [];
			my @apps = @{$apps_ref};
			my ($named) = grep { $_ !~ /^\d+$/ } @apps;
			$app = $named || $apps[0] || $ph;
			my $t = $ticket_by_app{ lc($app) };
			if ($t) {
				$key = 'c:' . $t->{'uuid'};
				$uuid = $t->{'uuid'};
				$phone = $ph;
				$kind = 'chat';
				$section = 'tickets';
				$name = _guide_chat_format_name($t->{'app'} || $t->{'name'} || $app);
				$app = $t->{'app'} || $t->{'name'} || $app;
			}
			else {
				$key = 'p:' . $ph;
				$phone = $ph;
				$kind = 'sms';
				$section = 'sms';
				$name = _guide_chat_format_name($app);
			}
		}
		elsif (length $contact && !length($r->{'email'} || '')) {
			# messages imported from a messaging app carry the person's app
			# as their contact, with no phone or ticket
			$key = 'c:' . $contact;
			$uuid = $contact;
			$kind = 'chat';
			$section = 'tickets';
			$name = _guide_chat_format_name($contact);
			$app = $contact;
		}
		next unless length $key;
		my $ts = _guide_chat_ts($r);
		$r->{'ts'} = $ts;
		$r->{'_incoming'} = _guide_chat_incoming($r, $me) ? 1 : 0;
		my $convo = $by_key{$key} ||= {
			key => $key, kind => $kind, section => $section, uuid => $uuid,
			name => $name, phone => $phone, thread => $thread_key, app => $app,
			rows => [], unread => 0,
		};
		# A later row may name the conversation better (a group row names
		# every member; a ticket row names the person).
		if (length($name) && ($name ne 'a group text') && (!length($convo->{'name'}) || $convo->{'name'} eq 'a group text')) {
			$convo->{'name'} = $name;
		}
		if (length $uuid && !length($convo->{'uuid'})) { $convo->{'uuid'} = $uuid; }
		if (length $app && !length($convo->{'app'})) { $convo->{'app'} = $app; }
		push @{ $convo->{'rows'} }, $r;
		$convo->{'unread'}++ if _guide_chat_unread_row($r, $me);
	}

	my @convos = values %by_key;
	foreach my $convo (@convos) {
		my @sorted = sort { $a->{'ts'} <=> $b->{'ts'} || ($a->{'server_time'} // 0) <=> ($b->{'server_time'} // 0) } @{ $convo->{'rows'} };
		$convo->{'rows'} = \@sorted;
		$convo->{'latest'} = $sorted[-1];
		$convo->{'latest_ts'} = $sorted[-1] ? $sorted[-1]->{'ts'} : 0;
	}
	@convos = sort { ($b->{'latest_ts'} || 0) <=> ($a->{'latest_ts'} || 0) || lc($a->{'name'}) cmp lc($b->{'name'}) } @convos;
	return \@convos;
}

sub _guide_chat_kind_word {
	my ($convo) = @_;
	my $kind = $convo->{'kind'} // '';
	return 'group text' if $kind eq 'group';
	return 'lora' if $kind eq 'lora';
	return 'chat' if $kind eq 'chat';
	return 'text';
}

sub _guide_chat_message_line {
	my ($suds, $convo, $row, $cap) = @_;
	my $who = $row->{'_incoming'} ? ($convo->{'name'} || 'them') : 'You';
	my $text = _guide_chat_text($suds, $row, $cap);
	$text = '(no words)' unless length $text;
	return _guide_chat_when($row->{'ts'}) . ' ' . $who . ': ' . $text;
}

sub _guide_chat_convo_line {
	my ($suds, $convo) = @_;
	my $latest = $convo->{'latest'};
	my $text = ($convo->{'name'} || 'someone') . ' (' . _guide_chat_kind_word($convo);
	$text .= '; ' . _guide_chat_when($convo->{'latest_ts'}) if $convo->{'latest_ts'};
	if ($latest) {
		my $preview = _guide_chat_text($suds, $latest, 90);
		$preview = ($latest->{'_incoming'} ? '' : 'Me: ') . $preview if length $preview;
		$text .= '; latest: ' . $preview if length $preview;
	}
	$text .= '; ' . $convo->{'unread'} . ' unread' if ($convo->{'unread'} // 0) > 0;
	$text .= ')';
	return $text;
}

# The conversations a name settles on: exact by app, display name, ticket
# uuid, phone digits or thread first, then by name substring. Returns
# (unique_convo_or_undef, \@candidates, $ambiguous_bool).
sub _guide_chat_resolve {
	my ($want, $convos) = @_;
	$want = _guide_chat_clean($want);
	return (undef, [], 0) unless length $want;
	my $want_norm = _guide_chat_norm($want);
	my $want_digits = _guide_chat_digits($want);
	my $want_key = eval { &subs::unformat_name($want) } || '';

	my $entry;
	if ($want_norm !~ /^\d+$/) {
		$entry = eval { &subs::_guide_people_find_one($want) };
	}
	$entry = undef unless ref $entry eq 'HASH';

	my @exact;
	foreach my $convo (@{$convos}) {
		my @keys = (
			_guide_chat_norm($convo->{'name'}),
			_guide_chat_norm(_guide_chat_format_name($convo->{'app'} // '')),
			_guide_chat_norm($convo->{'app'}),
			_guide_chat_norm($convo->{'thread'}),
			lc($convo->{'uuid'} // ''),
			lc($convo->{'app'} // ''),
		);
		push @keys, _guide_chat_norm($convo->{'phone'})
			if ($convo->{'kind'} // '') ne 'group' && length($convo->{'phone'} // '');
		my $hit = 0;
		$hit = 1 if length $want_norm && grep { length $_ && $_ eq $want_norm } @keys;
		$hit = 1 if length $want_key && lc($convo->{'app'} // '') eq lc($want_key);
		if ($entry && length($entry->{'app'} // '') && lc($convo->{'app'} // '') eq lc($entry->{'app'})) { $hit = 1; }
		# A group text is named by its thread, not by a member's number, so
		# bare digits settle on the one-to-one thread, never the group.
		if (($convo->{'kind'} // '') ne 'group' && length $want_digits && length($convo->{'phone'} // '') && _guide_chat_digits($convo->{'phone'}) eq $want_digits) { $hit = 1; }
		push @exact, $convo if $hit;
	}
	if (@exact == 1) { return ($exact[0], \@exact, 0); }
	if (@exact > 1) { return (undef, \@exact, 1); }

	my @loose;
	foreach my $convo (@{$convos}) {
		my $hay = join ' ', map { _guide_chat_norm($_) } ($convo->{'name'}, $convo->{'app'}, $convo->{'phone'});
		push @loose, $convo if length $want_norm && index($hay, $want_norm) >= 0;
	}
	if (@loose == 1) { return ($loose[0], \@loose, 0); }
	if (@loose > 1) { return (undef, \@loose, 1); }
	return (undef, [], 0);
}

sub _guide_chat_kind_filter {
	my ($convos, $want) = @_;
	$want = lc _guide_chat_clean($want);
	$want =~ s/\s+/_/g;
	return $convos unless length $want;
	my %map = (
		sms => 'sms', text => 'sms', texts => 'sms', phone => 'sms',
		chat => 'chat', ticket => 'chat', tickets => 'chat',
		lora => 'lora', group => 'group', mms => 'group',
	);
	my $kind = $map{$want};
	return [] unless defined $kind;
	return [ grep { ($_->{'kind'} // '') eq $kind } @{$convos} ];
}

sub _guide_chat_read_aloud_app {
	my $app = eval { &subs::setting_grabber({ app => '__president', setting => 'sms_read_aloud', device => 'all' }) };
	return (defined $app && !ref $app) ? _guide_chat_clean("$app") : '';
}

sub _guide_chat_read_aloud_text {
	my ($person) = @_;
	my $app = _guide_chat_read_aloud_app();
	my $want = _guide_chat_clean($person // '');
	if (length $want && length $app) {
		my $entry = eval { &subs::_guide_people_find_one($want) };
		my $entry_app = (ref $entry eq 'HASH') ? ($entry->{'app'} // '') : '';
		my $spoken = length $entry_app ? _guide_chat_format_name($entry_app) : $want;
		if (length $entry_app && lc($entry_app) eq lc($app)) {
			return $spoken . "'s incoming texts are read aloud as they arrive.";
		}
		if (_guide_chat_norm($spoken) eq _guide_chat_norm(_guide_chat_format_name($app))
			|| lc($want) eq lc($app)) {
			return _guide_chat_format_name($app) . "'s incoming texts are read aloud as they arrive.";
		}
		return $want . "'s incoming texts are not read aloud; " . _guide_chat_format_name($app) . "'s are.";
	}
	if (length $want) {
		return "No incoming texts are read aloud, so not " . $want . "'s either.";
	}
	return 'No person\'s incoming texts are read aloud.' unless length $app;
	return _guide_chat_format_name($app) . "'s incoming texts are read aloud as they arrive.";
}

# Answer one chat question. $args: mode (list, latest, person, search, read,
# unread, counts, read_aloud), person/name, phone, thread, uuid (a
# conversation's ticket/thread key or one message's uuid), q/search, kind,
# count, timestamp. Returns {ok, speech} or {ok => 0, error}.
sub guide_chat_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_chat_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'list' unless length $mode;
	$mode = 'list' if $mode eq 'conversations' || $mode eq 'recent';
	$mode = 'person' if $mode eq 'from' || $mode eq 'with' || $mode eq 'messages';
	$mode = 'search' if $mode eq 'find';
	$mode = 'read' if $mode eq 'conversation' || $mode eq 'one' || $mode eq 'detail' || $mode eq 'full';
	$mode = 'counts' if $mode eq 'count' || $mode eq 'status' || $mode eq 'summary';
	$mode = 'read_aloud' if $mode eq 'rule' || $mode eq 'readaloud';
	my %known = map { $_ => 1 } qw(list latest person search read unread counts read_aloud);
	return { ok => 0, error => 'I could not read that chat question.' } unless $known{$mode};

	my $count = _guide_chat_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	if ($mode eq 'read_aloud') {
		my $person = _guide_chat_clean($args->{'person'} // $args->{'name'} // '');
		return { ok => 1, speech => _guide_chat_read_aloud_text($person) };
	}

	my $me = _guide_chat_me();
	my $convos = _guide_chat_conversations($me);
	$convos = _guide_chat_kind_filter($convos, $args->{'kind'} // $args->{'section'} // '');
	my $suds = _guide_chat_suds();

	my $person_word = _guide_chat_clean($args->{'person'} // $args->{'name'} // $args->{'phone'} // '');
	my ($target, $candidates, $ambiguous) = (undef, [], 0);
	if (length $person_word) {
		($target, $candidates, $ambiguous) = _guide_chat_resolve($person_word, $convos);
	}
	my $thread_word = _guide_chat_clean($args->{'thread'} // '');
	if (!defined $target && length $thread_word) {
		my ($hit) = grep { ($_->{'thread'} // '') eq $thread_word } @{$convos};
		$target = $hit;
		$candidates = [] unless $hit;
	}
	my $uuid_word = _guide_chat_clean($args->{'uuid'} // '');
	if (!defined $target && length $uuid_word) {
		my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid_word } @{$convos};
		$target = $hit;
		if (!$hit) {
			# A message uuid names its conversation.
			my ($owner) = grep {
				my $rows = $_->{'rows'};
				grep { ($_->{'uuid'} // '') eq $uuid_word } @{$rows};
			} @{$convos};
			$target = $owner;
		}
	}

	my $resolve_or_say = sub {
		return (1, '') if $target;
		if ($ambiguous || @{$candidates} > 1) {
			my @names = map { $_->{'name'} } @{$candidates};
			return (0, '"' . $person_word . '" could be ' . join(' or ', @names) . ' in your chats. Which one did you mean?');
		}
		if (length $person_word) {
			return (0, 'No chat with ' . $person_word . ' is recorded.');
		}
		return (0, '');
	};

	if ($mode eq 'counts') {
		my $messages = 0;
		my $unread = 0;
		my %by_kind;
		foreach my $convo (@{$convos}) {
			$messages += scalar @{ $convo->{'rows'} };
			$unread += $convo->{'unread'} || 0;
			$by_kind{ _guide_chat_kind_word($convo) }++;
		}
		my @spoken = map { $by_kind{$_} . ' ' . $_ } sort keys %by_kind;
		my $speech = scalar(@{$convos}) . ' conversation' . (@{$convos} == 1 ? '' : 's')
			. ' (' . $messages . ' message' . ($messages == 1 ? '' : 's') . '); '
			. $unread . ' unread';
		$speech .= ' (' . join(', ', @spoken) . ')' if @spoken;
		$speech .= '; ' . lcfirst(_guide_chat_read_aloud_text(''));
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'unread') {
		if (length $person_word && !$target) {
			my ($ok, $say) = $resolve_or_say->();
			return { ok => 1, speech => $say } if length $say;
		}
		if ($target) {
			return { ok => 1, speech => ($target->{'name'} || 'That chat') . ' has ' . ($target->{'unread'} || 0) . ' unread message' . (($target->{'unread'} || 0) == 1 ? '' : 's') . '.' };
		}
		my @with = grep { ($_->{'unread'} // 0) > 0 } @{$convos};
		return { ok => 1, speech => 'No unread chats.' } unless @with;
		my $total = 0;
		$total += $_->{'unread'} || 0 foreach @with;
		my @spoken = map { _guide_chat_convo_line($suds, $_) } @with[0 .. (@with <= $count ? $#with : $count - 1)];
		my $speech = $total . ' unread chat message' . ($total == 1 ? '' : 's') . ' in ' . scalar(@with)
			. ' conversation' . (@with == 1 ? '' : 's') . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@with - $count) . ' more' if @with > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'search') {
		my $q = _guide_chat_clean($args->{'q'} // $args->{'search'} // '');
		return { ok => 0, error => 'Name the words to search your chats for.' } unless length $q;
		my $needle = lc $q;
		my @hits;
		foreach my $convo (@{$convos}) {
			next if $target && $convo ne $target;
			foreach my $row (@{ $convo->{'rows'} }) {
				my $hay = lc join ' ', _guide_chat_text($suds, $row, 100000), ($convo->{'name'} // ''), ($convo->{'phone'} // '');
				push @hits, [$convo, $row] if index($hay, $needle) >= 0;
			}
		}
		@hits = reverse @hits;
		return { ok => 1, speech => 'No chat messages match ' . $q . '.' } unless @hits;
		my @spoken = map { $_->[0]->{'name'} . ' - ' . _guide_chat_message_line($suds, $_->[0], $_->[1], 90) }
			@hits[0 .. (@hits <= $count ? $#hits : $count - 1)];
		my $speech = scalar(@hits) . ' chat message' . (@hits == 1 ? '' : 's') . ' matching ' . $q . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@hits - $count) . ' more' if @hits > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'read') {
		my $q = _guide_chat_clean($args->{'q'} // $args->{'search'} // '');
		if (!$target && length $q) {
			my $needle = lc $q;
			my ($hit) = grep {
				my $c = $_;
				grep { index(lc(_guide_chat_text($suds, $_, 100000)), $needle) >= 0 } @{ $c->{'rows'} };
			} @{$convos};
			$target = $hit;
		}
		if (!$target) {
			my ($ok, $say) = $resolve_or_say->();
			return { ok => 1, speech => $say } if length $say;
			$target = $convos->[0];
			return { ok => 1, speech => 'No chat conversation is recorded.' } unless $target;
		}
		my $limit = $count;
		$limit = 10 if $count == 5 && !defined _guide_chat_num($args->{'count'});
		my @rows = @{ $target->{'rows'} };
		my $first = @rows > $limit ? $#rows - $limit + 1 : 0;
		$first = 0 if $first < 0;
		my @spoken = map { _guide_chat_message_line($suds, $target, $_, 200) } @rows[$first .. $#rows];
		my $head = ($target->{'name'} || 'Chat') . ' (' . _guide_chat_kind_word($target) . ', '
			. scalar(@rows) . ' message' . (@rows == 1 ? '' : 's') . ')';
		$head .= '; showing the last ' . scalar(@spoken) if @rows > $limit;
		return { ok => 1, speech => $head . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'latest') {
		my $convo = $target;
		if (!$convo && length $person_word) {
			my ($ok, $say) = $resolve_or_say->();
			return { ok => 1, speech => $say };
		}
		$convo ||= $convos->[0];
		return { ok => 1, speech => 'No chat messages are recorded.' } unless $convo && $convo->{'latest'};
		my $row = $convo->{'latest'};
		my $who = $row->{'_incoming'} ? '' : 'You: ';
		my $speech = 'Latest chat with ' . ($convo->{'name'} || 'someone') . ' (' . _guide_chat_kind_word($convo) . '): '
			. _guide_chat_when($row->{'ts'}) . ' ' . $who . _guide_chat_text($suds, $row, 200);
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'person') {
		return { ok => 0, error => 'Name the person whose chat to read.' } unless length $person_word || $target;
		if (!$target) {
			my ($ok, $say) = $resolve_or_say->();
			return { ok => 1, speech => $say };
		}
		my @rows = @{ $target->{'rows'} };
		my $latest = $target->{'latest'};
		my $speech = ($target->{'name'} || 'That chat') . ' (' . _guide_chat_kind_word($target) . '): '
			. scalar(@rows) . ' message' . (@rows == 1 ? '' : 's');
		$speech .= ', ' . $target->{'unread'} . ' unread' if ($target->{'unread'} // 0) > 0;
		$speech .= '; latest is ' . _guide_chat_message_line($suds, $target, $latest, 160) if $latest;
		my $shown = @rows < $count ? scalar @rows : $count;
		my @recent = reverse @rows;
		my @spoken = map { _guide_chat_message_line($suds, $target, $_, 90) } @recent[0 .. $shown - 1];
		$speech .= ': ' . join('; ', @spoken) if @spoken;
		$speech .= '; and ' . (@rows - $shown) . ' earlier' if @rows > $shown;
		return { ok => 1, speech => $speech . '.' };
	}

	# list: the conversations, newest first, as the rail's Recent reads.
	return { ok => 1, speech => 'No chats are recorded.' } unless @{$convos};
	my $shown = @{$convos} < $count ? scalar(@{$convos}) : $count;
	my @spoken = map { _guide_chat_convo_line($suds, $_) } @{$convos}[0 .. $shown - 1];
	my $speech = 'Chats (' . scalar(@{$convos}) . '): ' . join('; ', @spoken);
	$speech .= '; and ' . (@{$convos} - $shown) . ' more' if @{$convos} > $shown;
	return { ok => 1, speech => $speech . '.' };
}

# The recent conversations the Chat panel would list, shaped read-only for the
# native Chat screen: name, kind, latest preview, unread count and timestamp.
# Wraps the spoken answer's own grouping (_guide_chat_conversations).
sub chat_conversation_list {
	my $me = _guide_chat_me();
	my $convos = _guide_chat_conversations($me);
	my $suds = _guide_chat_suds();
	my @out;
	foreach my $convo (@{ ref $convos eq 'ARRAY' ? $convos : [] }) {
		next unless ref $convo eq 'HASH';
		my $latest = $convo->{'latest'};
		my $preview = '';
		if (ref $latest eq 'HASH') {
			$preview = _guide_chat_text($suds, $latest, 90);
			$preview = 'Me: ' . $preview if length $preview && !$latest->{'_incoming'};
		}
		my $name = defined $convo->{'name'} ? "$convo->{'name'}" : '';
		$name = 'someone' unless length $name;
		push @out, {
			key => defined $convo->{'key'} ? "$convo->{'key'}" : '',
			kind => _guide_chat_kind_word($convo),
			name => $name,
			latest_ts => int($convo->{'latest_ts'} || 0),
			unread => int($convo->{'unread'} || 0),
			preview => $preview,
		};
	}
	return \@out;
}

1;

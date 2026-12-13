package subs;

# The Guide's phone answers: the call log, voicemail and screening state as
# the Phone app shows them - recent calls, missed calls, the callers still
# waiting for a call back, calls by a person or a number, one call in full,
# voicemail and its filed words, the screened calls whose transcript the
# phone filed, whether call screening is on, and whether a call is up now.
# Read-only and bounded.
#
# Sources are the phone's own helpers and rows: the appointments whose
# subtype is 'phone' (the query the Recent pane and the spoken "who called"
# answer share, blacklist left out the same way), the voicemail file entries
# _latest_voicemail reads and their Chat-note words through
# Manager::phone_voicemail_transcript, the screened-call transcript notes
# phone_call_transcript_note files into the mailbox, the IVR settings row
# phone_ivr_settings reads, and the gateway's local status file
# (JawnOS::Sco::Status, a plain local read - no socket is dialled here).
#
# Boundaries: Chat keeps texting - a message/chat shape is declined here and
# stays with the chat lane; People keeps who-a-person-is - a roster/contact
# shape is declined, and a person named here is used only to find that
# person's number through the phone's own contact helper, never guessed.
# Spoken last-saw shapes stay history's. Writing stays with the staged
# phone app actions (dial, start_screening, callback_missed) through
# help::phone_intent_plan: nothing here places a call, touches the dial
# routes or writes a row.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Scalar::Util qw(blessed);
use Mojo::JSON qw(decode_json);

sub _guide_phone_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_phone_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

# The digits a number is matched on: punctuation gone, a leading country 1
# gone, so a stored "+1 (...)" and the house's ten digits meet.
sub _guide_phone_digits {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/\D+//g;
	$v =~ s/^1// if length($v) == 11;
	return $v;
}

sub _guide_phone_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $when = localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

sub _guide_phone_clock {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $clock = localtime(int($ms / 1000))->strftime('%I:%M%p');
	$clock =~ s/^0//;
	$clock = lc $clock;
	$clock =~ s/:00(?=[ap]m\z)//;
	return $clock;
}

sub _guide_phone_visible {
	my ($row, $device, $private_open) = @_;
	return 0 unless ref $row eq 'HASH';
	my $app = $row->{'app'} // '';
	return 0 unless length $app;
	my $visible = eval { &Manager::help_app_visible($app, $device) };
	$visible = 1 if $@;
	return 0 unless $visible;
	return 0 if (eval { &subs::appointment_private_now($row) } || 0) && !$private_open;
	return 1;
}

# The numbers on the desk's blacklist, in their cleaned digit form - the same
# exclusion the Recent pane and the spoken answer make.
sub _guide_phone_blocked_numbers {
	my %blocked;
	my $list = eval { &Manager::phone_blocked() } || [];
	$list = [] unless ref $list eq 'ARRAY';
	foreach my $b (@{$list}) {
		next unless ref $b eq 'HASH';
		my $digits = _guide_phone_digits($b->{'number'} // '');
		$blocked{$digits} = 1 if length $digits;
	}
	return \%blocked;
}

# Every phone-subtype appointment row, newest first, bounded. A blocked
# number's cancelled row is the house's record of a refusal, not a call to
# read, so it stays out exactly as _phone_recent_calls leaves it out.
sub _guide_phone_rows {
	my ($device) = @_;
	my $rows = eval {
		&subs::db_query(
			'select uuid, app, type, subtype, timestamp, duration, stop_timestamp, stop_seen, account, data, file from appointments where subtype = ? order by cast(timestamp as integer) desc limit 200',
			'phone',
		)->hashes;
	} || [];
	$rows = $rows->to_array if blessed($rows) && $rows->can('to_array');
	$rows = [] unless ref $rows eq 'ARRAY';
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	my $blocked = _guide_phone_blocked_numbers();
	my @kept;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next unless defined $row->{'timestamp'} && $row->{'timestamp'} =~ /^\d+$/;
		next unless _guide_phone_visible($row, $device, $private_open);
		my $digits = _guide_phone_digits($row->{'account'} // '');
		next if length $digits && $blocked->{$digits};
		$row->{'ts'} = 0 + $row->{'timestamp'};
		$row->{'digits'} = $digits;
		push @kept, $row;
	}
	return \@kept;
}

# Who a call row says called: the caller's own app named as the panels name
# it, or the number itself when the house knows no name for it.
sub _guide_phone_caller_label {
	my ($row) = @_;
	return 'an unknown caller' unless ref $row eq 'HASH';
	my $app = $row->{'app'} // '';
	if (length $app && $app ne 'phone') {
		my $name = eval { &subs::format_name($app) };
		return $name if defined $name && length $name;
		return $app;
	}
	my $number = _guide_phone_clean($row->{'account'} // '');
	return length $number ? $number : 'an unknown caller';
}

sub _guide_phone_outcome {
	my ($row) = @_;
	my $type = lc _guide_phone_clean($row->{'type'} // '');
	return 'missed' if $type eq 'cancel';
	return 'open' if $type eq 'start';
	return 'answered';
}

sub _guide_phone_duration_text {
	my ($ms) = @_;
	return '' unless defined $ms && !ref $ms && "$ms" =~ /^-?[0-9]+(?:\.[0-9]+)?$/ && $ms > 0;
	my $spoken = eval { &subs::duration_sayer($ms / 1000) };
	return defined $spoken ? $spoken : '';
}

sub _guide_phone_line {
	my ($row) = @_;
	my $label = _guide_phone_caller_label($row);
	my $number = _guide_phone_clean($row->{'account'} // '');
	my $text = _guide_phone_clock($row->{'ts'}) . ' ' . $label;
	$text .= ' (' . $number . ')' if length $number && lc $number ne lc $label;
	my $outcome = _guide_phone_outcome($row);
	$text .= ', missed, nobody answered' if $outcome eq 'missed';
	$text .= ', still open' if $outcome eq 'open';
	my $dur = _guide_phone_duration_text($row->{'duration'});
	$text .= ', for ' . $dur if $outcome eq 'answered' && length $dur;
	return $text;
}

sub _guide_phone_one_text {
	my ($row) = @_;
	my $label = _guide_phone_caller_label($row);
	my $speech = $label . ' at ' . _guide_phone_when($row->{'ts'});
	my $number = _guide_phone_clean($row->{'account'} // '');
	$speech .= ' on ' . $number if length $number && lc $number ne lc $label;
	my $outcome = _guide_phone_outcome($row);
	$speech .= $outcome eq 'missed' ? ', a missed call nobody answered'
		: $outcome eq 'open' ? ', a call still open'
		: ', answered';
	my $dur = _guide_phone_duration_text($row->{'duration'});
	$speech .= ' for ' . $dur if $outcome eq 'answered' && length $dur;
	my $data = eval { decode_json($row->{'data'} // '') };
	if (ref $data eq 'HASH' && length($data->{'direction'} // '')) {
		$speech .= ', ' . ($data->{'direction'} eq 'outgoing' ? 'an outgoing call' : 'an incoming call');
	}
	return $speech . '.';
}

# A person's number through the phone's own contact helper - '' when the
# house has none settled. Never a guess: the helper's own resolution decides.
sub _guide_phone_person_number {
	my ($person) = @_;
	$person = _guide_phone_clean($person);
	return '' unless length $person;
	my $number = eval { &subs::contact_for_name($person, 'phone') } || '';
	return _guide_phone_digits($number);
}

# The words of a filed note (a voicemail transcript, or a screened call's
# transcript note), through the phone's own sealed-note reader. A body that
# will not open under this house's key is sealed and never spoken.
sub _guide_phone_transcript {
	my ($uuid) = @_;
	$uuid = _guide_phone_clean($uuid);
	return { ok => 0, sealed => 1 } unless length $uuid;
	my $read = eval { &Manager::phone_voicemail_transcript($uuid) };
	if (ref $read eq 'HASH' && $read->{'ok'} && length($read->{'text'} // '')) {
		my $raw = $read->{'text'};
		$raw =~ s/<[^>]*>/ /g;
		$raw =~ s/^\s+|\s+$//g;
		my $text = $raw;
		$text =~ s/\s+/ /g;
		return { ok => 1, text => $text, raw => $raw } if length $text;
	}
	return { ok => 0, sealed => 1 };
}

# The filed voicemails, newest first: the rows _latest_voicemail reads (a
# kept recording in the call's file list), each with its note's words when
# the note opens under this house's key.
sub _guide_phone_voicemails {
	my ($rows) = @_;
	my @found;
	foreach my $row (@{$rows}) {
		my $files = eval { decode_json($row->{'file'} // '') };
		next unless ref $files eq 'ARRAY' || ref $files eq 'HASH';
		$files = [$files] if ref $files eq 'HASH';
		foreach my $entry (reverse @{$files}) {
			next unless ref $entry eq 'HASH';
			next unless (($entry->{'type'} // '') eq 'audio' || ($entry->{'note_uuid'} // '') ne '');
			my $note_uuid = $entry->{'note_uuid'} || '';
			my $words = length $note_uuid ? _guide_phone_transcript($note_uuid) : { ok => 0, sealed => 1 };
			push @found, { row => $row, note_uuid => $note_uuid, words => $words };
			last;
		}
	}
	return \@found;
}

# The screened calls whose words the phone filed: phone_call_transcript_note
# writes one mailbox note per screened call ("Call from: ...", the caller's
# number in its phone column). The live gateway socket is never asked here.
sub _guide_phone_screened {
	my ($limit) = @_;
	$limit = 5 unless defined $limit && $limit >= 1;
	$limit = 20 if $limit > 20;
	my $notes = eval {
		&subs::db_query(
			'select uuid, timestamp, phone, contact from mailbox where phone is not null and phone != ? order by cast(timestamp as integer) desc limit 40',
			'',
		)->hashes;
	} || [];
	$notes = $notes->to_array if blessed($notes) && $notes->can('to_array');
	$notes = [] unless ref $notes eq 'ARRAY';
	my @found;
	foreach my $note (@{$notes}) {
		next unless ref $note eq 'HASH';
		next unless defined $note->{'timestamp'} && $note->{'timestamp'} =~ /^\d+$/;
		my $read = _guide_phone_transcript($note->{'uuid'} // '');
		next unless $read->{'ok'};
		# Only a screened call's filed transcript note counts here: the
		# phone writes it headed "Call from:" - a voicemail note beside a
		# recording is voicemail's own read above.
		next unless ($read->{'raw'} // '') =~ /^Call from:/i;
		my $words = $read->{'raw'};
		$words =~ s/^Call from:[^\n]*\n+//i;
		$words =~ s/\s+/ /g;
		$words =~ s/^\s+|\s+$//g;
		$words = substr($words, 0, 200) . '...' if length $words > 200;
		my $caller = '';
		my $contact = _guide_phone_clean($note->{'contact'} // '');
		if (length $contact) {
			my $name = eval { &subs::format_name($contact) };
			$caller = (defined $name && length $name) ? $name : $contact;
		}
		$caller = _guide_phone_clean($note->{'phone'} // '') unless length $caller;
		push @found, {
			uuid => $note->{'uuid'} // '', ts => 0 + $note->{'timestamp'},
			digits => _guide_phone_digits($note->{'phone'} // ''),
			caller => $caller, words => $words,
		};
		last if @found >= $limit;
	}
	return \@found;
}

# Call screening on or off, from the IVR settings the Phone pane saves.
sub _guide_phone_screening_state {
	my $settings = eval { &subs::phone_ivr_settings() };
	return undef unless ref $settings eq 'HASH';
	my $enabled = _guide_phone_clean($settings->{'enabled'} // '');
	return undef unless length $enabled;
	return ($enabled eq 'yes' || $enabled eq '1' || $enabled eq 'true') ? 1 : 0;
}

# Whether a call is up now: an open phone appointment first (the row a live
# ring writes), else the gateway's local status file - a plain read of the
# file the gateway rewrites, never a socket. Unknown stays unknown: a
# missing or stale file is never read as "no call".
sub _guide_phone_current_state {
	my ($rows) = @_;
	my ($open) = grep { _guide_phone_outcome($_) eq 'open' } @{$rows};
	if ($open) {
		return {
			open => 1,
			stale => 0,
			speech => 'There is a call open now: ' . _guide_phone_caller_label($open)
				. ' since ' . _guide_phone_clock($open->{'ts'}) . '.',
			row => $open,
		};
	}
	my $status;
	if (eval { require JawnOS::Sco::Status; 1 }) {
		$status = eval { JawnOS::Sco::Status::sco_status_read({}) };
	}
	if (ref $status eq 'HASH' && $status->{'ok'}) {
		my $state = _guide_phone_clean($status->{'state'} // '');
		if (($status->{'active'} // 0) || $state eq 'in_call') {
			return { open => 1, stale => 0, speech => 'A screened call is in progress now.' };
		}
		return {
			open => 0, stale => 0,
			speech => 'No call is up now' . (length $state ? ' (the gateway is ' . $state . ')' : '') . '.',
		};
	}
	return { open => 0, stale => 1, speech => 'No call is open, and the gateway status could not be read.' };
}

sub _guide_phone_match {
	my ($row, $want) = @_;
	# $want: {digits, person_label, q}
	if (length($want->{'digits'} // '')) {
		return 0 unless ($row->{'digits'} // '') eq $want->{'digits'}
			|| (length $want->{'digits'} && length($row->{'digits'} // '')
				&& substr($row->{'digits'}, -10) eq substr($want->{'digits'}, -10));
	}
	if (length($want->{'person_label'} // '')) {
		my $label = lc _guide_phone_caller_label($row);
		return 0 unless $label eq lc $want->{'person_label'};
	}
	if (length($want->{'q'} // '')) {
		my $hay = lc join ' ', _guide_phone_caller_label($row),
			(_guide_phone_clean($row->{'account'} // '')), ($row->{'digits'} // ''),
			(_guide_phone_clean($row->{'app'} // ''));
		return 0 unless index($hay, lc $want->{'q'}) >= 0;
	}
	return 1;
}

# Answer one phone question. $args: mode (recent, missed, waiting,
# voicemail, screened, screening, current, search, one, counts, status),
# person, number, q/search, uuid, count, timestamp. Returns {ok, speech}
# or {ok => 0, error}. Read-only: nothing here places a call.
sub guide_phone_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_phone_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'recent' unless length $mode;
	$mode = 'recent' if $mode eq 'list' || $mode eq 'latest' || $mode eq 'calls';
	$mode = 'missed' if $mode eq 'missed_calls' || $mode eq 'unanswered';
	$mode = 'waiting' if $mode eq 'callbacks' || $mode eq 'callback' || $mode eq 'call_back';
	$mode = 'voicemail' if $mode eq 'voicemails' || $mode eq 'messages';
	$mode = 'screened' if $mode eq 'screening_calls' || $mode eq 'screened_calls';
	$mode = 'screening' if $mode eq 'screening_state' || $mode eq 'ivr';
	$mode = 'current' if $mode eq 'now' || $mode eq 'live' || $mode eq 'talking';
	$mode = 'search' if $mode eq 'find';
	$mode = 'one' if $mode eq 'call' || $mode eq 'detail' || $mode eq 'read';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'status' if $mode eq 'summary';
	my %known = map { $_ => 1 } qw(recent missed waiting voicemail screened screening current search one counts status);
	return { ok => 0, error => 'I could not read that phone question.' } unless $known{$mode};

	my $anchor = _guide_phone_num($args->{'timestamp'});
	if (defined $anchor && $anchor > 0 && $anchor < 100000000000) {
		$anchor *= 1000;
	}
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;
	$anchor = int($anchor);

	my $count = _guide_phone_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $rows = _guide_phone_rows($args->{'device'} // '');

	my %want;
	my $person_word = _guide_phone_clean($args->{'person'} // '');
	my $number_word = _guide_phone_clean($args->{'number'} // '');
	my $q_word = _guide_phone_clean($args->{'q'} // $args->{'search'} // '');
	if (length $number_word) {
		$want{'digits'} = _guide_phone_digits($number_word);
		return { ok => 0, error => 'Name a phone number to search the calls for.' }
			if $mode eq 'search' && !length $want{'digits'};
	}
	if (length $person_word) {
		my $digits = _guide_phone_person_number($person_word);
		if (length $digits) {
			$want{'digits'} = $digits unless length($want{'digits'} // '');
		}
		else {
			# No saved number settles: match the caller's own app name only,
			# and say so in the answer's filter phrase rather than guessing.
			$want{'person_label'} = $person_word;
			$want{'person_unresolved'} = $person_word;
		}
	}
	$want{'q'} = $q_word;
	if (!length $want{'digits'} && !length($want{'person_label'} // '') && length $q_word) {
		# A digits-only search word is a number search.
		my $digits = _guide_phone_digits($q_word);
		$want{'digits'} = $digits if length $digits >= 7 && $q_word =~ /^[+0-9][0-9\s().-]*$/;
	}

	my $filter_phrase = '';
	if (length $person_word) {
		$filter_phrase .= ' with ' . $person_word;
	}
	elsif (length $number_word) {
		$filter_phrase .= ' for ' . $number_word;
	}
	elsif (length $q_word) {
		$filter_phrase .= ' matching ' . $q_word;
	}

	my @filtered = grep { _guide_phone_match($_, \%want) } @{$rows};

	my $list_speech = sub {
		my ($title, $pool) = @_;
		return 'No ' . lc($title) . $filter_phrase . '.' unless @{$pool};
		my @spoken = map { _guide_phone_line($_) }
			@{$pool}[0 .. (@{$pool} < $count ? $#{$pool} : $count - 1)];
		my $speech = $title . $filter_phrase . ' (' . scalar(@{$pool}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$pool} - $count) . ' more' if @{$pool} > $count;
		return $speech . '.';
	};

	if ($mode eq 'one') {
		my $uuid = _guide_phone_clean($args->{'uuid'} // '');
		my $row;
		if (length $uuid) {
			my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid } @{$rows};
			$row = $hit;
		}
		elsif (@filtered) {
			$row = $filtered[0];
		}
		return { ok => 1, speech => 'No call matches that.' } unless $row;
		return { ok => 1, speech => _guide_phone_one_text($row) };
	}

	if ($mode eq 'search') {
		return { ok => 0, error => 'Name a person, a number or the words to search the calls for.' }
			unless length $want{'digits'} || length($want{'person_label'} // '') || length $want{'q'};
		return { ok => 1, speech => $list_speech->('Calls', \@filtered) };
	}

	if ($mode eq 'missed') {
		my @missed = grep { _guide_phone_outcome($_) eq 'missed' } @filtered;
		return { ok => 1, speech => $list_speech->('Missed calls', \@missed) };
	}

	if ($mode eq 'waiting') {
		# Still waiting: a missed call nobody has rung since - no later call
		# row for the same number after it.
		my @waiting;
		foreach my $row (@filtered) {
			next unless _guide_phone_outcome($row) eq 'missed';
			my $digits = $row->{'digits'} // '';
			next unless length $digits;
			my $rang_since = grep {
				($_->{'digits'} // '') eq $digits && $_->{'ts'} > $row->{'ts'}
			} @{$rows};
			push @waiting, $row unless $rang_since;
		}
		return { ok => 1, speech => $list_speech->('Callers still waiting for a call back', \@waiting) };
	}

	if ($mode eq 'voicemail') {
		my $found = _guide_phone_voicemails(\@filtered);
		return { ok => 1, speech => 'No voicemail is filed' . $filter_phrase . '.' } unless @{$found};
		my @spoken;
		foreach my $vm (@{$found}[0 .. (@{$found} < $count ? $#{$found} : $count - 1)]) {
			my $row = $vm->{'row'};
			my $line = _guide_phone_caller_label($row) . ' at ' . _guide_phone_when($row->{'ts'});
			if ($vm->{'words'}->{'ok'}) {
				my $words = $vm->{'words'}->{'text'};
				$words =~ s/\.*$//;
				$words = substr($words, 0, 280) . '...' if length $words > 280;
				$line .= ': ' . $words;
			}
			elsif (length $vm->{'note_uuid'}) {
				$line .= ': the message is sealed and its words cannot be read';
			}
			else {
				$line .= ': a recording with no words filed';
			}
			push @spoken, $line;
		}
		my $speech = 'Voicemail' . $filter_phrase . ' (' . scalar(@{$found}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$found} - $count) . ' more' if @{$found} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'screened') {
		my $found = _guide_phone_screened($count);
		if (length $want{'digits'}) {
			$found = [ grep { ($_->{'digits'} // '') eq $want{'digits'} } @{$found} ];
		}
		return { ok => 1, speech => 'No screened call words are filed' . $filter_phrase . '.' } unless @{$found};
		my @spoken = map {
			$_->{'caller'} . ' at ' . _guide_phone_when($_->{'ts'}) . ': ' . $_->{'words'}
		} @{$found};
		my $speech = 'Screened calls' . $filter_phrase . ' (' . scalar(@{$found}) . '): ' . join('; ', @spoken);
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'screening') {
		my $state = _guide_phone_screening_state();
		return { ok => 0, error => 'I could not read the call screening setting.' }
			unless defined $state;
		return { ok => 1, speech => $state
			? 'Call screening is on: calls are screened before they ring through.'
			: 'Call screening is off: calls are not screened.' };
	}

	if ($mode eq 'current') {
		my $current = _guide_phone_current_state($rows);
		return { ok => 1, speech => $current->{'speech'} };
	}

	if ($mode eq 'counts') {
		my @pool = @filtered;
		my $answered = grep { _guide_phone_outcome($_) eq 'answered' } @pool;
		my $missed = grep { _guide_phone_outcome($_) eq 'missed' } @pool;
		my $open = grep { _guide_phone_outcome($_) eq 'open' } @pool;
		my $speech = scalar(@pool) . ' call' . (@pool == 1 ? '' : 's') . $filter_phrase
			. ': ' . $answered . ' answered, ' . $missed . ' missed';
		$speech .= ', ' . $open . ' open' if $open;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'status') {
		my @parts;
		my $answered = grep { _guide_phone_outcome($_) eq 'answered' } @{$rows};
		my $missed = grep { _guide_phone_outcome($_) eq 'missed' } @{$rows};
		push @parts, scalar(@{$rows}) . ' calls logged (' . $answered . ' answered, ' . $missed . ' missed)';
		my $screening = _guide_phone_screening_state();
		push @parts, defined $screening
			? ('screening ' . ($screening ? 'on' : 'off'))
			: ('screening state unread');
		my $current = _guide_phone_current_state($rows);
		push @parts, $current->{'stale'} ? 'no call open found' : 'no call up now';
		push @parts, 'a call is open now' if $current->{'open'};
		my $found = _guide_phone_voicemails($rows);
		push @parts, scalar(@{$found}) . ' voicemail' . (@{$found} == 1 ? '' : 's') . ' filed';
		return { ok => 1, speech => 'Phone: ' . join('; ', @parts) . '.' };
	}

	# recent: the newest calls first, as the Recent pane shows them.
	return { ok => 1, speech => $list_speech->('Recent calls', \@filtered) };
}

1;

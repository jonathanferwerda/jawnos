package subs;

# The Guide's private unlock core: the fingerprint ask flow and the ephemeral
# unlocked history Health/Security/Folders answers build on. CONTRACT for the
# sibling answer modules (and the folders retrofit already in GuideFolders):
#
#   locked   => { ok => 1, speech => '<names the fingerprint need>',
#                 needs_fingerprint => 1 }
#   revealed => { ok => 1, speech => '<data>', ephemeral => 1 }
#
# The executor layer (manager_help act/verb + Ai voice path) owns the ask:
# on needs_fingerprint it interrupts, starts ONE padlock episode here
# (guide_private_unlock_begin, 30s), initiates the existing padlock request
# for mode 'private' through Manager::guide_private_unlock_prompt (Part31,
# padlock_request_store + padlock_key_show_relay to the requesting device),
# and enforces 30s / 5 attempts via guide_private_unlock_status. On success
# the grant is the ordinary one (media_unlock_store via
# padlock_mark_unlocked, window from me/activity_timeout - no parallel
# timeout anywhere here).
#
# Continuation: the browser act surface is honest TWO-STEP - the ask turn
# ends the run, the padlock prompt runs beside it, and the person's next
# turn after unlocking proceeds; the pending question rides in the episode
# row and then in the ephemeral context below, so the follow-up keeps its
# subject. The voice path is the same two-step spoken. No surface holds a
# request open waiting for a finger.
#
# Attempt counting source: the padlock biometric flow records countable
# failures as cache rows context='padlock_bio_fail' (manager_security2.pm
# biometric_unlock/biometric_enroll refused signatures, keyed by source IP).
# An episode counts those rows created since it began, plus explicit
# guide_private_unlock_note_failure increments for a surface that can report
# a failure directly. A local fprintd reader failure is not reported to the
# server as a row anywhere today, so it is not countable here; the 30s
# deadline still bounds that ask. Documented, not invented.
#
# EPHEMERAL RULE storage: cache rows context='guide_ephemeral', app='private',
# device=<device>, data {conversation, question, answer, action, expires}
# where expires is the grant's until. guide_private_ephemeral_list returns
# them ONLY while private_open (private_reachable_now && private_revealed);
# the moment the lock is shut it purges them, so an expired grant and an
# explicit private_relock both vanish the history. Prompt builders include
# guide_private_ephemeral_prompt only while open. Audit/completion reads
# read the guide_turn ledger; ephemeral turns simply have no row there
# (callers must not open one) - that absence is the point, not a gap.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

my $PRIVATE_UNLOCK_WINDOW_MS = 30_000;
my $PRIVATE_UNLOCK_MAX_ATTEMPTS = 5;
my $EPHEMERAL_CONTEXT = 'guide_ephemeral';
my $EPISODE_CONTEXT = 'guide_private_unlock';
my $EPHEMERAL_MAX = 50;

# The read verbs whose answers are private data. Health/Security siblings
# add their verbs here (one line) and their answer modules follow the
# contract above; the executor interrupt keys off this set.
my %PRIVATE_VERB = map { $_ => 1 } qw(
	folders_query gallery_query music_query appointments_query health_query security_query
);

sub guide_private_verb {
	my ($verb) = @_;
	return 0 unless defined $verb && !ref $verb && length $verb;
	return $PRIVATE_VERB{$verb} ? 1 : 0;
}

sub guide_private_device_ok {
	my ($device) = @_;
	return (defined $device && !ref $device && "$device" =~ /^[A-Za-z0-9]{8,64}$/) ? 1 : 0;
}

# The one gate, exactly the private apps' gate (Appointment.pm:112/123).
sub guide_private_open {
	my ($device) = @_;
	$device = &subs::device_setter() unless guide_private_device_ok($device);
	my $reachable = eval { &subs::private_reachable_now() } ? 1 : 0;
	return 0 unless $reachable;
	return eval { &subs::private_revealed($device) } ? 1 : 0;
}

# The live private grant's until for this device (media_unlock rows minted
# by padlock_mark_unlocked mode 'private'), or 0 when no grant stands.
sub guide_private_grant_until {
	my ($device) = @_;
	return 0 unless guide_private_device_ok($device);
	my $now = eval { &subs::rightNow() } || 0;
	my $until = 0;
	my $rows = eval {
		&subs::db_query("select data from cache where context = 'media_unlock' and app = 'private' and device = ? order by server_time desc", $device)->hashes;
	} || [];
	foreach my $row (@{$rows}) {
		my $d = eval { decode_json($row->{'data'}) } || {};
		my $u = $d->{'until'} || 0;
		$until = $u if $u > $until;
	}
	return ($until > $now) ? $until : 0;
}

sub _guide_private_window_ms {
	my $window = eval { &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) } || '-2h';
	$window = eval { abs &subs::time_abbrev_translator($window) } || 7_200_000;
	return $window;
}

sub _guide_private_ephemeral_purge_expired {
	my ($device, $now) = @_;
	my $rows = eval {
		&subs::db_query('select uuid, data from cache where context = ? and app = ? and device = ?', $EPHEMERAL_CONTEXT, 'private', $device)->hashes;
	} || [];
	foreach my $row (@{$rows}) {
		my $d = eval { decode_json($row->{'data'}) } || {};
		if (($d->{'expires'} || 0) <= $now) {
			eval { &subs::db_query('delete from cache where context = ? and uuid = ?', $EPHEMERAL_CONTEXT, $row->{'uuid'}) };
		}
	}
}

sub guide_private_ephemeral_purge {
	my ($device, $conversation) = @_;
	return 0 unless guide_private_device_ok($device);
	if (defined $conversation && length "$conversation") {
		my $rows = eval {
			&subs::db_query('select uuid, data from cache where context = ? and app = ? and device = ?', $EPHEMERAL_CONTEXT, 'private', $device)->hashes;
		} || [];
		my $n = 0;
		foreach my $row (@{$rows}) {
			my $d = eval { decode_json($row->{'data'}) } || {};
			next unless (($d->{'conversation'} // '') eq "$conversation");
			eval { &subs::db_query('delete from cache where context = ? and uuid = ?', $EPHEMERAL_CONTEXT, $row->{'uuid'}) } and $n++;
		}
		return $n;
	}
	my $q = eval { &subs::db_query('delete from cache where context = ? and app = ? and device = ?', $EPHEMERAL_CONTEXT, 'private', $device) };
	return $q ? ($q->rows || 0) : 0;
}

# Store one unlocked exchange. Refuses while locked, so a caller can never
# park private words past the lock by calling this early. Returns 1/0.
sub guide_private_ephemeral_store {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $device = $args->{'device'};
	$device = &subs::device_setter() unless guide_private_device_ok($device);
	return 0 unless guide_private_device_ok($device);
	return 0 unless guide_private_open($device);
	my $now = eval { &subs::rightNow() } || 0;
	my $expires = guide_private_grant_until($device);
	$expires = $now + _guide_private_window_ms() unless $expires > $now;
	my $question = defined $args->{'question'} && !ref $args->{'question'} ? "$args->{'question'}" : '';
	my $answer = defined $args->{'answer'} && !ref $args->{'answer'} ? "$args->{'answer'}" : '';
	$question = substr($question, 0, 2000);
	$answer = substr($answer, 0, 4000);
	my $ok = eval {
		&subs::db_insert('cache', {
			uuid => &subs::random_string_creator(25),
			context => $EPHEMERAL_CONTEXT,
			app => 'private',
			device => $device,
			subcontext => '',
			data => encode_json({
				conversation => (defined $args->{'conversation'} && !ref $args->{'conversation'} ? substr("$args->{'conversation'}", 0, 255) : ''),
				question => $question,
				answer => $answer,
				action => (defined $args->{'action'} && !ref $args->{'action'} ? substr("$args->{'action'}", 0, 50) : ''),
				action_app => (defined $args->{'action_app'} && !ref $args->{'action_app'} ? substr("$args->{'action_app'}", 0, 255) : ''),
				surface => (defined $args->{'surface'} && !ref $args->{'surface'} ? substr("$args->{'surface'}", 0, 25) : ''),
				expires => $expires,
			}),
			timestamp => $now,
			server_time => $now,
		});
		1;
	};
	return 0 unless $ok;
	_guide_private_ephemeral_purge_expired($device, $now);
	# Bound the device's ephemeral store: drop the oldest beyond the cap.
	my $rows = eval {
		&subs::db_query('select uuid from cache where context = ? and app = ? and device = ? order by server_time desc, rowid desc', $EPHEMERAL_CONTEXT, 'private', $device)->hashes;
	} || [];
	if (@{$rows} > $EPHEMERAL_MAX) {
		foreach my $row (@{$rows}[$EPHEMERAL_MAX .. $#{$rows}]) {
			eval { &subs::db_query('delete from cache where context = ? and uuid = ?', $EPHEMERAL_CONTEXT, $row->{'uuid'}) };
		}
	}
	return 1;
}

# The ephemeral exchanges for one conversation, oldest first. Empty (and
# purged) whenever the lock is shut: expiry and relock both land here.
sub guide_private_ephemeral_list {
	my ($device, $conversation) = @_;
	$device = &subs::device_setter() unless guide_private_device_ok($device);
	return [] unless guide_private_device_ok($device);
	my $now = eval { &subs::rightNow() } || 0;
	if (!guide_private_open($device)) {
		eval { guide_private_ephemeral_purge($device, $conversation) };
		return [];
	}
	_guide_private_ephemeral_purge_expired($device, $now);
	my $rows = eval {
		&subs::db_query('select data, server_time from cache where context = ? and app = ? and device = ? order by server_time asc, rowid asc', $EPHEMERAL_CONTEXT, 'private', $device)->hashes;
	} || [];
	my @out;
	foreach my $row (@{$rows}) {
		my $d = eval { decode_json($row->{'data'}) } || {};
		next unless ($d->{'expires'} || 0) > $now;
		next if defined $conversation && length "$conversation" && (($d->{'conversation'} // '') ne "$conversation");
		$d->{'timestamp'} = $row->{'server_time'};
		push @out, $d;
	}
	return \@out;
}

# The prompt block: included only while private_open, empty otherwise.
sub guide_private_ephemeral_prompt {
	my ($device, $conversation) = @_;
	my $rows = guide_private_ephemeral_list($device, $conversation);
	return '' unless @{$rows};
	my @lines = ('PRIVATE (unlocked now, never saved): the exchanges below happened while the private lock was open. They vanish when it locks again; use them only for this conversation now.');
	foreach my $r (@{$rows}) {
		my $q = $r->{'question'} // '';
		my $a = $r->{'answer'} // '';
		next unless length $q || length $a;
		push @lines, 'PERSON: ' . $q if length $q;
		push @lines, 'ANSWERED (private): ' . $a if length $a;
	}
	return join("\n", @lines);
}

# ---- the unlock episode ---------------------------------------------------

sub _guide_private_bio_fails_since {
	my ($since) = @_;
	my $n = eval {
		&subs::db_query('select count(*) as n from cache where context = ? and server_time > ?', 'padlock_bio_fail', $since)->hash->{'n'};
	} || 0;
	return $n =~ /^\d+$/ ? 0 + $n : 0;
}

sub guide_private_unlock_begin {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $device = $args->{'device'};
	$device = &subs::device_setter() unless guide_private_device_ok($device);
	return undef unless guide_private_device_ok($device);
	my $now = eval { &subs::rightNow() } || 0;
	eval { &subs::db_query('delete from cache where context = ? and device = ?', $EPISODE_CONTEXT, $device) };
	my $episode = &subs::random_string_creator(24);
	my $ok = eval {
		&subs::db_insert('cache', {
			uuid => $episode,
			context => $EPISODE_CONTEXT,
			app => 'private',
			device => $device,
			subcontext => '',
			data => encode_json({
				device => $device,
				conversation => (defined $args->{'conversation'} && !ref $args->{'conversation'} ? substr("$args->{'conversation'}", 0, 255) : ''),
				question => (defined $args->{'question'} && !ref $args->{'question'} ? substr("$args->{'question'}", 0, 2000) : ''),
				tab => (defined $args->{'tab'} && !ref $args->{'tab'} && "$args->{'tab'}" =~ /^[A-Za-z0-9_-]{1,64}$/ ? "$args->{'tab'}" : ''),
				started => $now,
				deadline => $now + $PRIVATE_UNLOCK_WINDOW_MS,
				attempts => 0,
			}),
			timestamp => $now,
			server_time => $now,
		});
		1;
	};
	return undef unless $ok;
	return {
		episode => $episode,
		device => $device,
		started => $now,
		deadline => $now + $PRIVATE_UNLOCK_WINDOW_MS,
		window_ms => $PRIVATE_UNLOCK_WINDOW_MS,
		max_attempts => $PRIVATE_UNLOCK_MAX_ATTEMPTS,
	};
}

sub _guide_private_episode_row {
	my ($device) = @_;
	my $rows = eval {
		&subs::db_query('select uuid, data from cache where context = ? and device = ? order by server_time desc', $EPISODE_CONTEXT, $device)->hashes;
	} || [];
	return undef unless @{$rows};
	my $d = eval { decode_json($rows->[0]->{'data'}) } || {};
	$d->{'uuid'} = $rows->[0]->{'uuid'};
	return $d;
}

sub guide_private_unlock_clear {
	my ($device) = @_;
	return 0 unless guide_private_device_ok($device);
	my $q = eval { &subs::db_query('delete from cache where context = ? and device = ?', $EPISODE_CONTEXT, $device) };
	return $q ? ($q->rows || 0) : 0;
}

# One countable failure reported directly by a surface (see header).
sub guide_private_unlock_note_failure {
	my ($device) = @_;
	$device = &subs::device_setter() unless guide_private_device_ok($device);
	return 0 unless guide_private_device_ok($device);
	my $ep = _guide_private_episode_row($device);
	return 0 unless ref $ep eq 'HASH' && length($ep->{'uuid'} // '');
	$ep->{'attempts'} = (defined $ep->{'attempts'} && "$ep->{'attempts'}" =~ /^\d+$/ ? 0 + $ep->{'attempts'} : 0) + 1;
	my $now = eval { &subs::rightNow() } || 0;
	eval {
		&subs::db_update('cache',
			{ data => encode_json($ep), server_time => $now, timestamp => $now },
			{ context => $EPISODE_CONTEXT, uuid => $ep->{'uuid'} });
	};
	return $ep->{'attempts'};
}

# Episode state: open (grant stands), pending, or locked (30s passed or 5
# counted failures - the row is cleared either way at a terminal state).
sub guide_private_unlock_status {
	my ($device) = @_;
	$device = &subs::device_setter() unless guide_private_device_ok($device);
	return { state => 'locked', attempts => $PRIVATE_UNLOCK_MAX_ATTEMPTS, open => 0 } unless guide_private_device_ok($device);
	my $now = eval { &subs::rightNow() } || 0;
	if (guide_private_open($device)) {
		# The pending question graduates into ephemeral context for the
		# two-step continuation, then the episode is spent.
		my $ep = _guide_private_episode_row($device);
		if (ref $ep eq 'HASH' && length($ep->{'question'} // '')) {
			eval {
				guide_private_ephemeral_store({
					device => $device,
					conversation => $ep->{'conversation'} // '',
					question => $ep->{'question'},
					answer => '',
					action => 'unlock_private',
					surface => 'unlock',
				});
			};
		}
		eval { guide_private_unlock_clear($device) };
		return { state => 'open', attempts => 0, open => 1, deadline => ($ep->{'deadline'} || 0) };
	}
	my $ep = _guide_private_episode_row($device);
	return { state => 'locked', attempts => 0, open => 0, reason => 'no_episode' } unless ref $ep eq 'HASH';
	my $started = $ep->{'started'} || 0;
	my $explicit = (defined $ep->{'attempts'} && "$ep->{'attempts'}" =~ /^\d+$/ ? 0 + $ep->{'attempts'} : 0);
	my $attempts = $explicit + _guide_private_bio_fails_since($started);
	my $deadline = $ep->{'deadline'} || ($started + $PRIVATE_UNLOCK_WINDOW_MS);
	if ($now > $deadline || $attempts >= $PRIVATE_UNLOCK_MAX_ATTEMPTS) {
		eval { guide_private_unlock_clear($device) };
		return {
			state => 'locked', attempts => $attempts, open => 0,
			reason => ($now > $deadline ? 'timeout' : 'attempts'),
			deadline => $deadline, speech => 'Locked.',
		};
	}
	return {
		state => 'pending', attempts => $attempts, open => 0,
		deadline => $deadline, remaining_ms => $deadline - $now,
		episode => $ep->{'uuid'},
		question => $ep->{'question'} // '',
	};
}

# The ask, in the words the person hears. Locked answers name the need;
# the terminal locked reply is exactly "Locked.".
sub guide_private_unlock_ask_speech {
	return 'That is private. Touch your fingerprint to unlock it, and I can answer.';
}

1;

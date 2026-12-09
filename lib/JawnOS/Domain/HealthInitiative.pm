package subs;

# Health initiative: the one unprompted line the Handbook's Today page carries
# when the Health derivation says rest is suggested for the day. It is a nudge
# toward logging how the person feels, not a read of the Health records: it
# writes nothing, adds no fact, and returns empty unless the caller's own door
# is open.
#
# The derivation itself lives in HealthLogic.pm. `$opts->{derived}` is the test
# seam: when it is a hash the hint is read from it and no database is touched.
use strict;
use warnings;
use Mojo::JSON qw(decode_json);
use Fcntl qw(:flock O_CREAT O_RDWR);
use File::Spec;

my $WINDOW_MS = 7 * 24 * 3600 * 1000;

# The waking day the unprompted line may speak in, in the house zone: the same
# hours a person would expect the house to talk to them, not a night alarm.
my $SPEAK_FROM_HOUR = 8;
my $SPEAK_UNTIL_HOUR = 21;

# An unlocked Today render asks for the hint on every request, and the derivation
# reads the week's records each time. Remember its answer for the day for a
# minute: a nudge that lags a rest logged a moment ago is harmless, and a burst
# of renders no longer re-derives every one. A supplied `derived` bypasses it.
my %HINT_MEMO;
my $HINT_MEMO_MS = 60_000;

# The hint for one day, or {} when rest is not suggested or the door is shut.
# `allow` is the caller's privacy gate; `derived` is the already-computed
# health_logic_derive/1 result.
sub health_initiative_hint {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return {} unless $opts->{allow};

	my $now = defined $opts->{now} ? $opts->{now} : &subs::rightNow();
	my $day = defined $opts->{day} ? $opts->{day} : &subs::day_key($now);

	# Only the un-injected, allowed path memoizes: a supplied derivation is a
	# caller's own read and is answered as-is.
	my $memo = ref $opts->{derived} eq 'HASH' ? 0 : 1;
	if ($memo && $HINT_MEMO{$day} && $HINT_MEMO{$day}{at} > $now - $HINT_MEMO_MS) {
		return { %{ $HINT_MEMO{$day}{hint} } };
	}
	my $finish = sub {
		my ($hint) = @_;
		$HINT_MEMO{$day} = { at => $now, hint => $hint } if $memo;
		return $hint;
	};

	my $derived;
	if (ref $opts->{derived} eq 'HASH') {
		$derived = $opts->{derived};
	} else {
		eval { require JawnOS::Domain::HealthLogic; 1 }
			unless defined &subs::health_logic_derive;
		return $finish->({}) unless defined &subs::health_logic_derive;
		my $day_of = ref $opts->{day_of} eq 'CODE' ? $opts->{day_of} : \&subs::day_key;
		$derived = eval {
			&subs::health_logic_derive({
				since  => $now - $WINDOW_MS,
				now    => $now,
				day_of => $day_of,
			});
		} || {};
	}
	return $finish->({}) unless ref $derived eq 'HASH';

	my $terms = $derived->{suggest_rest};
	return $finish->({}) unless ref $terms eq 'ARRAY';

	for my $term ( @$terms ) {
		next unless ref $term eq 'ARRAY';
		next unless defined $term->[0] && $term->[0] eq 'suggest_rest';
		next unless defined $term->[2] && "$term->[2]" eq "$day";
		return $finish->({
			ok   => 1,
			app  => 'health',
			day  => $day,
			text => &subs::ui("You've sounded flat today - want to log it?"),
		});
	}
	return $finish->({});
}

# Whether this machine is one that speaks the house's unprompted line. The slow
# loops run on every machine that is not a controller, so without a gate a phone
# in a pocket and a laptop on a desk would all say the hint. Unprompted speech
# belongs to a house machine with a local speaker: not the handheld, not a
# controller, and not a headless box. The machines that can speak still share one
# turn a day: health_initiative_speak_tick takes a per-machine lock and stakes a
# house-wide claim before it talks, so two speaker machines ticking close
# together no longer both speak. The per-person picker
# (health/initiative_voice_machines) narrows it further to the machine the person
# chose.
sub health_initiative_speaks_here {
	my $device = eval { &subs::device_setter() } || '';
	return 0 if $device eq 'mobile' || $device eq 'controller';
	# A card with a playback PCM is the house's own proof of a speaker; the audio
	# supervisor and the Sound panel read the same kernel list. A machine whose
	# audio is not ALSA keeps the local player Say.pm would hand the clip to.
	return 1 if eval {
		require JawnOS::Platform::Audio;
		JawnOS::Platform::Audio::first_playback_pcm();
	};
	return eval {
		require JawnOS::Platform::Audio;
		JawnOS::Platform::Audio::player_available();
	} ? 1 : 0;
}

# --- the two guards that keep the house from saying it twice ------------------
# The lock file is per machine and lives beside the run sockets, so every process
# of this install shares it and it survives a worker restart.
sub _hint_lock_path {
	my $dir = eval { &subs::runtime_dir() } || '';
	return '' unless defined $dir && length $dir;
	return File::Spec->catfile($dir, 'health_initiative_speak.lock');
}

# Non-blocking: a tick that finds another process already holding the lock has
# nothing to do this slot. The caller holds the handle for the whole turn and
# drops it on every way out.
sub _hint_lock_take {
	my $path = &_hint_lock_path();
	return undef unless length $path;
	my $fh;
	sysopen($fh, $path, O_CREAT | O_RDWR, 0600) or return undef;
	unless (flock($fh, LOCK_EX | LOCK_NB)) {
		close($fh);
		return undef;
	}
	return $fh;
}

sub _hint_lock_drop {
	my ($fh) = @_;
	return unless $fh;
	eval { flock($fh, LOCK_UN) };
	eval { close($fh) };
	return;
}

# This machine's name for the claim. The picker accepts either identity, so the
# claim carries the same one and the re-read accepts both; the fallbacks keep the
# claim non-empty even where neither is set.
sub _hint_machine_id {
	my $here = eval { &subs::machine_name() } || '';
	return $here if defined $here && length $here;
	my $id = eval { &subs::ble_manager_file() } || '';
	return $id if defined $id && length $id;
	return $ENV{'HOSTNAME'} if defined $ENV{'HOSTNAME'} && length $ENV{'HOSTNAME'};
	return 'pid-' . $$;
}

# A claim is "$day|$machine|$now"; a machine name may itself contain a bar, so
# the day is the first field, the instant the last, and the machine everything
# between.
sub _hint_claim_parts {
	my ($value) = @_;
	return () unless defined $value && !ref $value && length $value;
	return () unless $value =~ /^([^|]*)\|(.*)\|([^|]*)$/s;
	return ($1, $2, $3);
}

sub _hint_claim_is_mine {
	my ($machine) = @_;
	return 0 unless defined $machine && length $machine;
	my $here = eval { &subs::machine_name() } || '';
	return 1 if defined $here && length $here && $machine eq $here;
	my $id = eval { &subs::ble_manager_file() } || '';
	return 1 if defined $id && length $id && $machine eq $id;
	return $machine eq &_hint_machine_id() ? 1 : 0;
}

# Let a peer's replicated claim arrive and overwrite ours before the re-read. A
# test replaces this whole sub with a no-op; production pays half a second on
# the one tick a day that has a hint to speak.
sub _hint_claim_settle {
	require Time::HiRes;
	Time::HiRes::sleep(0.5);
	return;
}

# The persona's own one line for the day, or '' when there is nothing to say.
# The agenda is a JSON array of short content lines kept under
# __president/the_jawn_agenda; the day picks one deterministically. An absent,
# empty or malformed array says nothing - never a synthesized "just checking
# in" - and a non-string entry is skipped rather than spoken as a reference.
sub _initiative_agenda_line {
	my ($day) = @_;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_agenda', device => 'all' }) };
	return '' unless defined $raw && !ref $raw && length $raw;
	my $agenda = eval { decode_json($raw) };
	return '' unless ref $agenda eq 'ARRAY' && scalar @$agenda;
	my $num = defined $day && !ref $day ? "$day" : '';
	$num =~ s/\D//g;
	$num = 0 unless length $num;
	my $line = $agenda->[ $num % scalar(@$agenda) ];
	return (defined $line && !ref $line && length $line) ? "$line" : '';
}

# The house's one unprompted spoken turn: while Health derives a resting hint,
# say it once a day without being addressed; or, when that hint is silent and the
# persona's own switch is on, speak one agenda line instead. Never both. Opt-in -
# the Health card writes health/initiative_voice and Configure writes
# __president/the_jawn_initiative - and silent in a locked house or outside the
# waking day. Everything that touches the store, the derivation or the speaker is
# guarded: this runs on a background clock where a die would take the loop down.
#
# Two guards keep the house from saying it twice. A non-blocking flock on this
# machine's runtime health_initiative_speak.lock is held across the check, the
# hint, the speak and the day marker, so overlapping ticks on one machine can
# never both speak; a tick that finds the lock held returns 0. Across machines,
# the tick stakes a house-wide claim (health/initiative_speak_claim) before it
# speaks and re-reads it after a short settle: a claim naming this machine for
# today may speak, a claim naming another machine for the same day yields. The
# claim narrows - not removes - the cross-machine race, because settings reach a
# peer asynchronously; the day marker is still written only after the speaker
# accepts the words, and a failed speak clears the claim so the next turn can
# try again.
sub health_initiative_speak_tick {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $now && $now =~ /^\s*\d+(?:\.\d+)?\s*$/;

	# Either switch may open the turn. The Health card's own switch carries the
	# resting hint; the persona's switch (default off) carries its agenda line.
	my $on = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_voice', device => 'all' }) };
	$on = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_voice' }) }
		unless defined $on && length $on;
	my $health_on = (defined $on && $on eq 'on') ? 1 : 0;
	my $persona = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_initiative', device => 'all' }) };
	my $persona_on = (defined $persona && !ref $persona && $persona eq 'on') ? 1 : 0;
	return 0 unless $health_on || $persona_on;

	# The padlock is the house door; a padlock that cannot be read is treated as
	# locked rather than guessed open. The slow loop is a child of the master,
	# where the manager controller is not loaded, so the part that holds the
	# read is fetched on the first tick; it needs no other manager state.
	my $locked = eval {
		require JawnOS::Manager::Part31 unless defined &Manager::padlock_global_locked;
		Manager::padlock_global_locked();
	};
	return 0 if !defined $locked || $locked;

	# A person's own machine choice, when they made one: the hint speaks only on
	# the machine they picked. The map is house data; an absent map, or an empty
	# entry, means any speaker machine and the gate below decides.
	my $chosen = eval {
		my $raw = &subs::setting_grabber({ app => 'health', setting => 'initiative_voice_machines', device => 'all' });
		$raw = &subs::setting_grabber({ app => 'health', setting => 'initiative_voice_machines' })
			unless defined $raw && !ref $raw && length $raw;
		my $picked = '';
		if (defined $raw && !ref $raw && length $raw) {
			my $map = decode_json($raw);
			if (ref $map eq 'HASH') {
				my $person = &subs::health_subject();
				my $machine = (defined $person && length $person) ? $map->{$person} : undef;
				$picked = "$machine" if defined $machine && !ref $machine && length $machine;
			}
		}
		$picked;
	};
	$chosen = '' unless defined $chosen;
	if (length $chosen) {
		# A peer is named by its manager file in house_nodes_list; the local
		# machine by its own name. Accept either identity.
		my $here = eval { &subs::machine_name() } || '';
		my $id = eval { &subs::ble_manager_file() } || '';
		return 0 unless (defined $here && length $here && $here eq $chosen)
			|| (defined $id && length $id && $id eq $chosen);
	}

	return 0 unless &health_initiative_speaks_here();
	return 0 if eval { &subs::sound_muted_for('speech') };

	# One speaker turn per machine at a time. The slow loop can start again while
	# an earlier tick is still deriving or talking, and two overlapping ticks
	# would both pass the day check and both speak. The lock is held across the
	# whole check -> hint -> say -> mark block; a lock already held means the turn
	# is somebody else's, so this tick yields.
	my $lock = eval { &_hint_lock_take() };
	return 0 unless $lock;

	# The house's clock, not the worker's (the box keeps UTC): the waking window
	# and the day both read in the house zone.
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my $answer = eval {
		my @lt = localtime(int($now / 1000));
		return 0 unless $lt[2] >= $SPEAK_FROM_HOUR && $lt[2] < $SPEAK_UNTIL_HOUR;

		my $day = &subs::day_key($now);
		my $spoken = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_spoken_day', device => 'all' }) };
		return 0 if defined $spoken && $spoken eq $day;

		# The rest hint is the Health card's own turn; only its switch asks for it.
		# When it yields words they win. Otherwise the persona may speak one agenda
		# line for the day, and only when its own switch is on.
		my $line = '';
		if ($health_on) {
			my $hint = eval {
				&health_initiative_hint({ allow => 1, now => $now, day_of => \&subs::day_key });
			};
			if (ref $hint eq 'HASH' && $hint->{'ok'}
				&& defined $hint->{'text'} && length $hint->{'text'}) {
				$line = $hint->{'text'};
			}
		}
		$line = &_initiative_agenda_line($day) if !length $line && $persona_on;
		return 0 unless length $line;

		# The house-wide claim, staked before the words are spoken. Settings reach
		# a peer asynchronously, so the day marker alone cannot keep two speaker
		# machines from saying the same line moments apart. Each machine stakes the
		# day with its own name, waits a moment for the stake to settle across the
		# house, then re-reads it: a claim still naming this machine for today may
		# speak, while one naming another machine for the same day yields without
		# speaking. The claim narrows the cross-machine race to the settle window;
		# the per-machine flock above still closes it completely on one machine.
		my $machine = &_hint_machine_id();
		eval { &subs::setting_setter({ app => 'health', setting => 'initiative_speak_claim', device => 'all', value => join('|', $day, $machine, $now) }) };
		&_hint_claim_settle();
		my $seen = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_speak_claim', device => 'all' }) };
		my ($seen_day, $seen_machine) = &_hint_claim_parts($seen);
		return 0 unless defined $seen_day && $seen_day eq $day && &_hint_claim_is_mine($seen_machine);

		# Mark the day only after the speaker accepted the words; a failed speak
		# is retried on the next slot. Clearing the claim on a failed speak lets
		# the next tick stake the day again instead of yielding to a stale claim.
		unless (eval { &subs::say_it($line); 1 }) {
			eval { &subs::setting_setter({ app => 'health', setting => 'initiative_speak_claim', device => 'all', value => '' }) };
			return 0;
		}

		eval { &subs::setting_setter({ app => 'health', setting => 'initiative_spoken_day', device => 'all', value => $day }) };
		return 1;
	};
	eval { &_hint_lock_drop($lock) };
	eval { $restore->() } if ref $restore eq 'CODE';
	return $answer ? 1 : 0;
}

1;

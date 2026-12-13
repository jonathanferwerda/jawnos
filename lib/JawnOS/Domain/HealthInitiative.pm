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
use Mojo::JSON qw(decode_json encode_json);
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
	my ($day, $offset) = @_;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_agenda', device => 'all' }) };
	return '' unless defined $raw && !ref $raw && length $raw;
	my $agenda = eval { decode_json($raw) };
	return '' unless ref $agenda eq 'ARRAY' && scalar @$agenda;
	my $num = defined $day && !ref $day ? "$day" : '';
	$num =~ s/\D//g;
	$num = 0 unless length $num;
	# A second line in the same day steps to the next agenda entry, so a learned
	# budget adds content rather than repeating the same sentence.
	my $skip = (defined $offset && !ref $offset && "$offset" =~ /^\s*\d+\s*$/) ? int($offset) : 0;
	my $line = $agenda->[ ($num + $skip) % scalar(@$agenda) ];
	return (defined $line && !ref $line && length $line) ? "$line" : '';
}

# The learned daily budget: how many unprompted lines the house may say in a
# day. It starts at one (the old once-a-day behaviour); an acceptance raises it
# by one, a dismissal lowers it by one, both bounded 0..3, and either expires
# back to one after two weeks without feedback. A dismissal can silence the line
# entirely and an acceptance can allow one more, so the cadence is learned rather
# than scheduled. It is a house-wide setting, so a Health window on any machine
# tunes the machine that speaks.
my $BUDGET_BASE = 1;
my $BUDGET_MAX = 3;
my $BUDGET_LIFETIME_MS = 14 * 24 * 3600 * 1000;

my $initiative_number = sub {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	return undef unless "$value" =~ /^\s*\d+(?:\.\d+)?\s*$/;
	return $value + 0;
};

# Read a stored budget. An absent, malformed or expired row is the base of one
# line a day, never a permanent silence: the expiry is what keeps either a
# generous or a grudging day from sticking forever.
sub _initiative_budget_normalize {
	my ($raw, $now) = @_;
	my $moment = $initiative_number->($now);
	$moment = 0 unless defined $moment;
	my $budget = {
		daily => $BUDGET_BASE,
		until => 0,
		accepts => 0,
		dismissals => 0,
		active => 0,
	};
	return $budget unless defined $raw && !ref $raw && length $raw;
	my $data = eval { decode_json($raw) };
	return $budget unless ref $data eq 'HASH';
	my $daily = $initiative_number->($data->{'daily'});
	my $until = $initiative_number->($data->{'until'});
	my $accepts = $initiative_number->($data->{'accepts'});
	my $dismissals = $initiative_number->($data->{'dismissals'});
	$daily = $BUDGET_BASE unless defined $daily;
	$until = 0 unless defined $until;
	$accepts = 0 unless defined $accepts;
	$dismissals = 0 unless defined $dismissals;
	$daily = int($daily);
	$daily = 0 if $daily < 0;
	$daily = $BUDGET_MAX if $daily > $BUDGET_MAX;
	my $active = ($until > 0 && $moment < $until) ? 1 : 0;
	return {
		daily => $active ? $daily : $BUDGET_BASE,
		until => $until,
		accepts => $accepts,
		dismissals => $dismissals,
		active => $active,
	};
}

# The budget in force now. A read that dies is the base, so a bad row or a
# missing database can never silence an enabled line.
sub health_initiative_budget {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $initiative_number->($now);
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_budget', device => 'all' }) };
	return _initiative_budget_normalize($raw, $now);
}

# Record the person's verdict on the line: 'accept' raises the daily cap and
# 'dismiss' lowers it, both refreshing the expiry. Returns the budget now in
# force; a bad verdict or a failed write says so rather than changing anything.
sub health_initiative_ack {
	my ($verdict, $now) = @_;
	my $kind = (defined $verdict && !ref $verdict) ? lc "$verdict" : '';
	return { ok => 0, error => 'bad verdict' } unless $kind eq 'accept' || $kind eq 'dismiss';
	$now = &subs::rightNow() unless defined $initiative_number->($now);
	my $moment = $initiative_number->($now);
	$moment = 0 unless defined $moment;
	my $current = &health_initiative_budget($moment);
	my $daily = $current->{'daily'} + ($kind eq 'accept' ? 1 : -1);
	$daily = 0 if $daily < 0;
	$daily = $BUDGET_MAX if $daily > $BUDGET_MAX;
	my $next = {
		daily => $daily,
		until => $moment + $BUDGET_LIFETIME_MS,
		accepts => $current->{'accepts'} + ($kind eq 'accept' ? 1 : 0),
		dismissals => $current->{'dismissals'} + ($kind eq 'dismiss' ? 1 : 0),
	};
	my $json = eval { encode_json($next) };
	return { ok => 0, error => 'could not encode the budget' } unless defined $json;
	my $written = eval {
		&subs::setting_setter({ app => 'health', setting => 'initiative_budget', device => 'all', value => $json });
		1;
	};
	return { ok => 0, error => 'could not save the budget' } unless $written;
	return {
		ok => 1,
		daily => $daily,
		until => $next->{'until'},
		accepts => $next->{'accepts'},
		dismissals => $next->{'dismissals'},
		active => 1,
	};
}

# How many unprompted lines the day has already carried. The count row is the
# learned-budget form; the older plain day marker is read as one, so a house that
# upgrades mid-day does not repeat a line it already heard.
sub _initiative_spoken_count {
	my ($day) = @_;
	my $key = (defined $day && !ref $day) ? "$day" : '';
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_spoken_count', device => 'all' }) };
	if (defined $raw && !ref $raw && length $raw) {
		my $data = eval { decode_json($raw) };
		if (ref $data eq 'HASH' && defined $data->{'day'} && !ref $data->{'day'} && "$data->{'day'}" eq $key) {
			my $count = $initiative_number->($data->{'count'});
			return int($count) if defined $count;
		}
	}
	my $legacy = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_spoken_day', device => 'all' }) };
	return 1 if length $key && defined $legacy && !ref $legacy && $legacy eq $key;
	return 0;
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

	# Speech needs a speaker machine; the bubble needs only this device showing
	# the companion. Either opens the turn — and the bubble below is written
	# either way, so a speakerless desktop still sees the line. The companion
	# switch is per machine; a house-wide row from before the split is the
	# fallback, so a machine that has not chosen yet keeps what it showed.
	my $can_speak = eval { &health_initiative_speaks_here() } ? 1 : 0;
	my $bubble_on = eval { &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion' }) };
	$bubble_on = eval { &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion', device => 'all' }) }
		unless defined $bubble_on && !ref $bubble_on && length $bubble_on;
	$bubble_on = (defined $bubble_on && !ref $bubble_on && $bubble_on eq 'on') ? 1 : 0;
	return 0 unless $can_speak || $bubble_on;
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
		# The learned daily budget decides how many unprompted lines this day may
		# carry. A learned zero is the person's own "less often": stay silent.
		my $budget = &health_initiative_budget($now);
		my $daily = $budget->{'daily'};
		return 0 if $daily <= 0;
		my $spoken_count = &_initiative_spoken_count($day);
		return 0 if $spoken_count >= $daily;

		# The rest hint is the Health card's own turn; only its switch asks for it.
		# It stays once a day even under a learned budget, so it is not repeated;
		# the extra lines past the first are the persona's agenda.
		my $line = '';
		my $from_hint = 0;
		if ($health_on && $spoken_count < 1) {
			my $hint = eval {
				&health_initiative_hint({ allow => 1, now => $now, day_of => \&subs::day_key });
			};
			if (ref $hint eq 'HASH' && $hint->{'ok'}
				&& defined $hint->{'text'} && length $hint->{'text'}) {
				$line = $hint->{'text'};
				$from_hint = 1;
			}
		}
		$line = &_initiative_agenda_line($day, $spoken_count) if !length $line && $persona_on;
		return 0 unless length $line;
		my $kind = $from_hint ? 'rest' : 'agenda';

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

		# The speech bubble: the same line on every screen showing the
		# companion, with quick replies there. Written only after the claim
		# is won, so two machines never bubble the same line twice. It is a
		# delivery in its own right where a companion can see it. The
		# character that wrote it rides along: when Shuffle turns, a client
		# can tell the line is in the last character's voice and stop showing
		# it as the new one.
		my $bubble_row = {
			id => join(':', $day, $spoken_count), text => $line, kind => $kind, ts => $now + 0,
			character => (eval { &subs::guide_active_character() } || 'jawn')
		};
		my $bubble_written = eval {
			my $json = encode_json($bubble_row);
			return 0 unless defined $json && length $json;
			&subs::setting_setter({ app => '__president', setting => 'the_jawn_bubble', device => 'all', value => $json });
			1;
		} ? 1 : 0;

		# A live conversation owns this line's voice: the screen the person
		# is talking on speaks it in a gap (slice 13), so the house voice
		# stays silent instead of talking over them from another room. The
		# presence row is fresh for half a minute after its last heartbeat.
		my $presence_fresh = eval {
			my $raw = &subs::setting_grabber({ app => '__president', setting => 'the_jawn_conversation', device => 'all' });
			return 0 unless defined $raw && !ref $raw && length $raw;
			my $data = decode_json($raw);
			return 0 unless ref $data eq 'HASH' && ($data->{'on'} // '') eq '1';
			my $ts = $data->{'ts'};
			return (defined $ts && !ref $ts && "$ts" =~ /^\d+(?:\.\d+)?$/ && $ts > $now - 30000) ? 1 : 0;
		} ? 1 : 0;

		# Mark the day only after the line was delivered — spoken by a speaker
		# machine, bubbled where the companion is on, or taken by the live
		# conversation's screen. A failed speak with no visible bubble clears
		# the claim for a retry on the next slot. The count carries the
		# learned budget; the plain day marker stays for an older reader and
		# a mid-day upgrade.
		my $said = 0;
		if ($can_speak && !$presence_fresh) {
			$said = eval { &subs::say_it($line); 1 } ? 1 : 0;
			if ($said && $bubble_written) {
				# Stamp the bubble row voiced, so a talking screen reading
				# it a moment later does not speak the same line twice.
				$bubble_row->{'voiced'} = 1;
				eval {
					my $json = encode_json($bubble_row);
					&subs::setting_setter({ app => '__president', setting => 'the_jawn_bubble', device => 'all', value => $json })
						if defined $json && length $json;
				};
			}
		}
		unless ($said || ($bubble_written && $bubble_on) || ($presence_fresh && $bubble_written)) {
			eval { &subs::setting_setter({ app => 'health', setting => 'initiative_speak_claim', device => 'all', value => '' }) };
			return 0;
		}

		eval { &subs::setting_setter({ app => 'health', setting => 'initiative_spoken_count', device => 'all', value => encode_json({ day => $day, count => $spoken_count + 1 }) }) };
		eval { &subs::setting_setter({ app => 'health', setting => 'initiative_spoken_day', device => 'all', value => $day }) };
		return 1;
	};
	eval { &_hint_lock_drop($lock) };
	eval { $restore->() } if ref $restore eq 'CODE';
	return $answer ? 1 : 0;
}

1;

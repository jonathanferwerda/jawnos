package subs;

# TheJawnGrounding: one bounded line of house ground-truth appended after the
# persona block and the mood words, for the principal only. It is how the
# character knows the day it is speaking into without scraping anything:
# the wall clock, the clothesline's place from the continent fixes, the top
# app in the week's Guide turns (the evaluation ledger), the next appointment
# that is not private, and the watch's steps today. Every fact is read behind
# its own eval and simply absent when its source has nothing, so a missing
# table, a locked house or a stale fix degrades to a shorter line, never to a
# wrong one. The composer is pure.
#
# The slow facts (everything but the clock) are read by the utility job
# (the_jawn_utility_tick, on the slow loop every 15 minutes) into a
# house-wide cache setting; a prompt turn reads the cache while it is fresh
# and only falls back to the live readers when it is missing or stale, so
# keeping himself informed costs the house one pass a quarter hour instead
# of a continent cluster per utterance. See docs/personality-roadmap.md
# slices 7-8.
use strict;
use warnings;
use JSON::PP ();

my $THE_JAWN_GROUNDING_CAP = 260;
my $THE_JAWN_GROUNDING_CACHE_MS = 1200_000;
my $THE_JAWN_UTILITY_EVERY_MS = 900_000;

my @the_jawn_grounding_weekdays = qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday);

# The pure composer: display-ready facts in, one line or '' out. Callers
# pre-format (format_name, the clock) so this stays a string join a test can
# pin byte for byte.
sub the_jawn_grounding_words_for {
	my ($facts) = @_;
	$facts = {} unless ref $facts eq 'HASH';
	my @clause;
	my $when = '';
	my $weekday = (defined $facts->{'weekday'} && !ref $facts->{'weekday'}) ? "$facts->{'weekday'}" : '';
	my $daypart = (defined $facts->{'daypart'} && !ref $facts->{'daypart'}) ? "$facts->{'daypart'}" : '';
	$when = join(' ', grep { length $_ } ($weekday, $daypart));
	push @clause, $when if length $when;
	my $place = (defined $facts->{'place'} && !ref $facts->{'place'}) ? "$facts->{'place'}" : '';
	push @clause, ($place eq 'away' ? 'away from home' : 'at home') if $place eq 'home' || $place eq 'away';
	my $top = (defined $facts->{'top_app'} && !ref $facts->{'top_app'}) ? "$facts->{'top_app'}" : '';
	push @clause, "mostly asked about $top this week" if length $top;
	my $next_title = (defined $facts->{'next_title'} && !ref $facts->{'next_title'}) ? "$facts->{'next_title'}" : '';
	my $next_when = (defined $facts->{'next_when'} && !ref $facts->{'next_when'}) ? "$facts->{'next_when'}" : '';
	if (length $next_title) {
		push @clause, 'next up ' . $next_title . (length $next_when ? " at $next_when" : '');
	}
	my $steps = $facts->{'steps'};
	if (defined $steps && !ref $steps && "$steps" =~ /^\d+(?:\.\d+)?$/) {
		my $n = $steps + 0;
		push @clause, ($n < 1000 ? 'mostly still today' : ($n < 5000 ? 'some walking today' : 'a lot of walking today'));
	}
	return '' unless @clause;
	my $line = 'House ground: ' . join('; ', @clause) . '.';
	$line = substr($line, 0, $THE_JAWN_GROUNDING_CAP) if length($line) > $THE_JAWN_GROUNDING_CAP;
	return $line;
}

# The slow facts: place, ledger top app, next appointment, watch steps.
# Every source behind its own eval; a dead source is an absent fact.
sub the_jawn_grounding_slow_facts {
	my ($now_ms) = @_;
	return {} unless defined $now_ms && !ref $now_ms && "$now_ms" =~ /^\d+(?:\.\d+)?$/;
	my %facts;

	# The place: the clothesline's answer from the continent fixes, but only
	# while a fix is fresh — its own fallback is the newest fix ever held,
	# which would happily report last month's hotel as tonight's ground.
	my $fresh = eval {
		my ($row) = @{ &subs::db_raw(q{select cast(timestamp as integer) as ts from continent where latitude is not null and latitude != '' and longitude is not null and longitude != '' order by cast(timestamp as integer) desc limit 1}) || [] };
		(ref $row eq 'HASH' && defined $row->{'ts'} && "$row->{'ts'}" =~ /^\d+$/) ? $row->{'ts'} : undef;
	};
	if (defined $fresh && $fresh >= $now_ms - 48 * 3600 * 1000) {
		my $place = eval { &subs::clothesline_current_place($now_ms) };
		if (ref $place eq 'HASH' && defined $place->{'lat'} && defined $place->{'lon'}) {
			$facts{'place'} = $place->{'home'} ? 'home' : 'away';
		}
	}

	# The week in the ledger: the window app the Guide was opened for most.
	my $top_app = eval {
		my $turns = &subs::guide_turn_recent({ limit => 200 });
		return undef unless ref $turns eq 'ARRAY';
		my %count;
		for my $row ( @{$turns} ) {
			next unless ref $row eq 'HASH';
			my $app = $row->{'window_app'};
			next unless defined $app && !ref $app && $app =~ /^[a-z0-9_]{1,60}$/ && $app ne 'help';
			$count{$app}++;
		}
		my ($best) = sort { $count{$b} <=> $count{$a} || $a cmp $b } keys %count;
		(defined $best && $count{$best} >= 3) ? $best : undef;
	};
	if (defined $top_app) {
		my $shown = eval { &subs::format_name($top_app) };
		$facts{'top_app'} = (defined $shown && !ref $shown && length $shown) ? $shown : $top_app;
	}

	# The next appointment that is not private — the same reduction the
	# Health window trusts, minus the window: first upcoming row whose
	# private read is false, titled by its notes' first line.
	my $next = eval {
		my $rows = &subs::db_raw(
			q{select * from appointments where cast(timestamp as integer) >= ? and coalesce(type, '') <> 'measure' and coalesce(type, '') <> 'stop' order by cast(timestamp as integer) asc limit 6},
			$now_ms) || [];
		my $picked;
		for my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			next if eval { &subs::appointment_private_now($row) };
			my $status = $row->{'status'} // '';
			next if !ref $status && $status eq 'cancel';
			$picked = $row;
			last;
		}
		$picked;
	};
	if (ref $next eq 'HASH') {
		my $title = $next->{'notes'} // '';
		$title = '' if ref $title;
		$title =~ s/\s*\n.*\z//s;
		$title =~ s/^\s+|\s+$//g;
		$title = substr($title, 0, 60) if length($title) > 60;
		if (!length $title) {
			my $app = $next->{'app'} // '';
			if (!ref $app && $app =~ /^[a-z0-9_]{1,60}$/) {
				my $shown = eval { &subs::format_name($app) };
				$title = (defined $shown && !ref $shown && length $shown) ? $shown : $app;
			}
		}
		$facts{'next_title'} = $title if length $title;
		my $ts = $next->{'timestamp'};
		# The raw instant and row id ride along for the notice picker (an
		# appointment starting soon earns a bubble); the composer ignores
		# both, and the cache carries them like the display strings.
		$facts{'next_ts'} = $ts + 0 if defined $ts && !ref $ts && "$ts" =~ /^\d+$/;
		my $next_uuid = $next->{'uuid'} // '';
		$facts{'next_uuid'} = "$next_uuid" if !ref $next_uuid && $next_uuid =~ /^[A-Za-z0-9_-]{1,90}$/;
		if (defined $ts && !ref $ts && "$ts" =~ /^\d+$/ && length $title) {
			my $when = eval { localtime(int($ts / 1000))->strftime('%l:%M%P') };
			if (defined $when && !ref $when && length $when) {
				$when =~ s/^\s+//;
				$facts{'next_when'} = $when;
			}
		}
	}

	# The watch's steps today, off the person's own measure rows (the
	# {steps, speed} entries the watch and phone write). The day boundary is
	# UTC — the same day the ledger rows are stamped in; a house-zone day is
	# a refinement, not a correctness issue for a one-word clause.
	my $steps = eval {
		my $self_app = &subs::voice_funnel_self_app();
		return undef unless defined $self_app && !ref $self_app && $self_app =~ /^[a-z0-9_]{1,60}$/;
		my $day_start = int($now_ms / 86400000) * 86400000;
		my $rows = &subs::db_raw(
			q{select measures from appointments where app = ? and type = 'measure' and cast(timestamp as integer) >= ? order by cast(timestamp as integer) asc limit 1000},
			$self_app, $day_start) || [];
		return undef unless @{$rows};
		my $total = 0;
		my $saw = 0;
		for my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			my $raw = $row->{'measures'};
			next unless defined $raw && !ref $raw && length $raw;
			my $list = eval { JSON::PP::decode_json($raw) };
			next unless ref $list eq 'ARRAY';
			for my $entry ( @{$list} ) {
				next unless ref $entry eq 'HASH';
				my $n = $entry->{'steps'};
				next unless defined $n && !ref $n && "$n" =~ /^-?\d+(?:\.\d+)?$/;
				$total += ($n + 0 > 0 ? $n + 0 : 0);
				$saw++;
			}
		}
		$saw ? $total : undef;
	};
	$facts{'steps'} = $steps if defined $steps;

	return \%facts;
}

# The cached slow facts, or undef when the row is absent, malformed or older
# than the cache window. Field shapes are the composer's concern; this only
# bounds the age and the keys.
my $the_jawn_grounding_cached = sub {
	my ($now_ms) = @_;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_grounding', device => 'all' }) };
	return undef unless defined $raw && !ref $raw && length $raw;
	my $data = eval { JSON::PP::decode_json($raw) };
	return undef unless ref $data eq 'HASH' && ref $data->{'facts'} eq 'HASH';
	my $ts = $data->{'ts'};
	return undef unless defined $ts && !ref $ts && "$ts" =~ /^\d+(?:\.\d+)?$/;
	return undef if $ts < $now_ms - $THE_JAWN_GROUNDING_CACHE_MS || $ts > $now_ms + 60_000;
	my %facts;
	for my $key (qw(place top_app next_title next_when next_ts next_uuid steps)) {
		my $value = $data->{'facts'}{$key};
		next unless defined $value && !ref $value;
		$facts{$key} = $value;
	}
	return \%facts;
};

# Read the facts. Principal only: place, next appointment and movement are
# the principal's own ground, and the relation line in the persona block
# already says who may be familiar with what. The clock is always live; the
# slow facts come from the utility job's cache while it is fresh.
sub the_jawn_grounding_words {
	my ($relation) = @_;
	return '' unless defined $relation && !ref $relation && $relation eq 'principal';

	my %facts;
	my $now_ms = eval { &subs::rightNow() };
	return '' unless defined $now_ms && !ref $now_ms && "$now_ms" =~ /^\d+(?:\.\d+)?$/;
	my $now = $now_ms / 1000;

	# The clock: the same local read the mood words use.
	my $clock = eval { [localtime(int($now))] };
	if (ref $clock eq 'ARRAY') {
		my $wday = $clock->[6];
		$facts{'weekday'} = $the_jawn_grounding_weekdays[$wday]
			if defined $wday && $wday =~ /^\d$/ && $the_jawn_grounding_weekdays[$wday];
		my $hour = $clock->[2];
		if (defined $hour && "$hour" =~ /^\d+$/) {
			$facts{'daypart'} = $hour < 5 ? 'night' : $hour < 12 ? 'morning' : $hour < 18 ? 'afternoon' : 'evening';
		}
	}

	my $slow = $the_jawn_grounding_cached->($now_ms) || &the_jawn_grounding_slow_facts($now_ms);
	%facts = (%facts, %{$slow}) if ref $slow eq 'HASH';

	return the_jawn_grounding_words_for(\%facts);
}

# What he noticed, in priority order: an appointment starting within 15
# minutes, a change of place against the previous cache, or 5,000 steps
# today. Pure given (now, previous facts, facts, day): the tick owns the
# gates, the dedupe map and the bubble write. Each notice carries its id
# (the dedupe key), its words and its expiry instant.
my $the_jawn_notice_pick = sub {
	my ($now_ms, $prev, $facts, $day) = @_;
	$prev = {} unless ref $prev eq 'HASH';
	$facts = {} unless ref $facts eq 'HASH';
	if (defined $facts->{'next_ts'} && !ref $facts->{'next_ts'} && "$facts->{'next_ts'}" =~ /^\d+$/
		&& defined $facts->{'next_title'} && !ref $facts->{'next_title'} && length $facts->{'next_title'}) {
		my $delta = $facts->{'next_ts'} - $now_ms;
		if ($delta > 0 && $delta <= 900_000) {
			my $mins = int(($delta + 59_999) / 60_000);
			$mins = 1 if $mins < 1;
			my $key = (defined $facts->{'next_uuid'} && !ref $facts->{'next_uuid'} && length $facts->{'next_uuid'})
				? $facts->{'next_uuid'} : "$facts->{'next_ts'}";
			return {
				id => "notice:appt:$key:$facts->{'next_ts'}",
				text => "$facts->{'next_title'} starts in $mins minute" . ($mins == 1 ? '' : 's') . '.',
				until => $facts->{'next_ts'} + 0,
			};
		}
	}
	my $place = $facts->{'place'} // '';
	my $was = $prev->{'place'} // '';
	if (($place eq 'home' || $place eq 'away') && ($was eq 'home' || $was eq 'away') && $place ne $was) {
		return {
			id => "notice:place:$day:$place",
			text => ($place eq 'home' ? 'Welcome home.' : 'Heading out — noted.'),
			until => $now_ms + 3 * 3600 * 1000,
		};
	}
	my $steps = $facts->{'steps'};
	if (defined $steps && !ref $steps && "$steps" =~ /^\d+(?:\.\d+)?$/ && $steps + 0 >= 5000) {
		my $shown = int($steps + 0);
		$shown =~ s/(\d)(?=(\d{3})+$)/$1,/g;
		return {
			id => "notice:steps:$day:5000",
			text => "$shown steps today.",
			until => $now_ms + 3 * 3600 * 1000,
		};
	}
	return undef;
};

# The seen-notice map: notice id -> when it bubbled. Read, pruned to a week
# and written back by the tick; absent or malformed is an empty map.
my $the_jawn_notices_seen = sub {
	my ($now_ms) = @_;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_notices_seen', device => 'all' }) };
	my $data = (defined $raw && !ref $raw && length $raw) ? eval { JSON::PP::decode_json($raw) } : undef;
	return {} unless ref $data eq 'HASH';
	my %seen;
	for my $id (keys %{$data}) {
		my $ts = $data->{$id};
		next unless defined $ts && !ref $ts && "$ts" =~ /^\d+(?:\.\d+)?$/;
		next if $ts < $now_ms - 7 * 24 * 3600 * 1000;
		$seen{$id} = $ts + 0;
	}
	return \%seen;
};

# The utility job: keep the grounding cache warm. Throttled by its own
# last-run row (the slow loop asks every 15 minutes; the throttle keeps two
# loops or a manual run from doubling the reads), and a failure anywhere
# leaves the previous cache in place for the prompt to fall back from.
sub the_jawn_utility_tick {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now_ms = $opts->{'now'};
	if (!(defined $now_ms && !ref $now_ms && "$now_ms" =~ /^\d+(?:\.\d+)?$/)) {
		$now_ms = eval { &subs::rightNow() };
	}
	return { ok => 0, skipped => 'no_clock' }
		unless defined $now_ms && !ref $now_ms && "$now_ms" =~ /^\d+(?:\.\d+)?$/;
	if (!$opts->{'force'}) {
		my $last = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_utility_last', device => 'all' }) };
		if (defined $last && !ref $last && "$last" =~ /^\d+(?:\.\d+)?$/ && $last > $now_ms - $THE_JAWN_UTILITY_EVERY_MS) {
			return { ok => 1, skipped => 'throttled' };
		}
	}
	# The previous cache, read before it is overwritten: a place change is
	# only visible against what he believed last pass.
	my $prev = eval { $the_jawn_grounding_cached->($now_ms) } || {};
	my $facts = eval { &the_jawn_grounding_slow_facts($now_ms) };
	$facts = {} unless ref $facts eq 'HASH';
	my $json = eval { JSON::PP::encode_json({ ts => $now_ms + 0, facts => $facts }) };
	return { ok => 0, skipped => 'encode_failed' } unless defined $json && length $json;
	my $wrote = eval {
		&subs::setting_setter({ app => '__president', setting => 'the_jawn_grounding', device => 'all', value => $json });
		&subs::setting_setter({ app => '__president', setting => 'the_jawn_utility_last', device => 'all', value => "$now_ms" });
		1;
	};

	# Noticed things earn a bubble too — through the same bubble row the
	# initiative tick writes, behind the same house gates (a padlock that
	# cannot be read is locked; muted speech is a quiet house). Deduped by
	# the seen map, and never over a bubble the house just wrote, except an
	# appointment that is about to start: that one is the point.
	my $notice_id;
	if ($wrote) {
		my $locked = eval {
			require JawnOS::Manager::Part31 unless defined &Manager::padlock_global_locked;
			Manager::padlock_global_locked();
		};
		my $muted = eval { &subs::sound_muted_for('speech') };
		if (defined $locked && !$locked && !$muted) {
			my $day = eval { localtime(int($now_ms / 1000))->strftime('%Y-%m-%d') } || '';
			my $pick = eval { $the_jawn_notice_pick->($now_ms, $prev, $facts, $day) };
			if (ref $pick eq 'HASH' && length($pick->{'id'} // '') && length($pick->{'text'} // '')) {
				my $seen = eval { $the_jawn_notices_seen->($now_ms) } || {};
				if (!$seen->{ $pick->{'id'} }) {
					my $current_fresh = 0;
					my $current_raw = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_bubble', device => 'all' }) };
					my $current = (defined $current_raw && !ref $current_raw && length $current_raw)
						? eval { JSON::PP::decode_json($current_raw) } : undef;
					if (ref $current eq 'HASH' && defined $current->{'ts'} && !ref $current->{'ts'}
						&& "$current->{'ts'}" =~ /^\d+(?:\.\d+)?$/ && $current->{'ts'} >= $now_ms - 900_000) {
						my $until = $current->{'until'};
						$current_fresh = 1 unless defined $until && !ref $until && "$until" =~ /^\d+(?:\.\d+)?$/ && $until < $now_ms;
					}
					my $is_appt = $pick->{'id'} =~ /^notice:appt:/;
					if ($is_appt || !$current_fresh) {
						my $bubble_json = eval {
							JSON::PP::encode_json({
								id => $pick->{'id'}, text => $pick->{'text'}, kind => 'notice',
								ts => $now_ms + 0, until => ($pick->{'until'} // ($now_ms + 3600 * 1000)) + 0,
							});
						};
						my $bubbled = eval {
							return 0 unless defined $bubble_json && length $bubble_json;
							&subs::setting_setter({ app => '__president', setting => 'the_jawn_bubble', device => 'all', value => $bubble_json });
							1;
						} ? 1 : 0;
						if ($bubbled) {
							$notice_id = $pick->{'id'};
							$seen->{ $pick->{'id'} } = $now_ms + 0;
							eval {
								my $seen_json = JSON::PP::encode_json($seen);
								&subs::setting_setter({ app => '__president', setting => 'the_jawn_notices_seen', device => 'all', value => $seen_json })
									if defined $seen_json && length $seen_json;
							};
						}
					}
				}
			}
		}
	}
	return { ok => $wrote ? 1 : 0, skipped => ($wrote ? undef : 'write_failed'), facts => $facts, notice => $notice_id };
}

1;

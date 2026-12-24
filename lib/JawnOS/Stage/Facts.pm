package JawnOS::Stage::Facts;

# Stage's live facts: the small, current readings the policy gate decides on.
#
# The resolver must not build a safety decision on a reading it could not make,
# or on one too old to describe the house now (docs/stage-roadmap.md §10.7,
# §4.9). Every probe below is read at request time apart from the call fact:
# the gateway writes that one every three seconds, and only a fresh copy is
# trusted.
#
#   silence        subs::silence_active()            a settings read
#   house_level    subs::sound_house_level()         settings + appointment reads
#   padlock_locked Manager::padlock_global_locked()  two database reads
#   alarm_active   subs::clock_rings_read()          one local file read
#   call_active    JawnOS::Sco::Status::sco_status_read()  one local file read;
#                  a live Sco::Client status when that file is missing or stale
#
# The call fact comes from the gateway's own status file (~/.president/sco.json,
# rewritten every three seconds and on every state move) through
# `JawnOS::Sco::Status`. That is a plain read of a small local file: it does not
# dial the gateway and does not shell out to `pactl` (the live probe,
# `JawnOS::Sco::Mixer::call_active`, can block on a wedged audio daemon, so it is
# never called from a request path). When the file is missing, stale or malformed,
# the fact falls back to the gateway's own status over its socket or the
# configured remote gateway (`JawnOS::Sco::Status::sco_status_live`), with a
# bounded dial and a short failure memory; `live_status => 0` turns that fallback
# off for a caller that wants the file only. A caller that already knows the
# answer (a supervisor, a test) still passes `call_active`, and that wins.
#
# A file that is missing, malformed or older than ten seconds (four missed
# writes) is not proof of a quiet house: the fact is then `undef` and the name is
# listed in `unknown`, so a reader can tell "no call" from "not known". The same
# accepted-from-opts path covers `alarm_active` on a host whose ring file cannot
# be read. `status_path` (or JAWNOS_SCO_STATUS_FILE) points the call probe at
# another file, which is what a test uses.
#
# Every probe runs under eval and fails open: a missing setting, a fresh machine
# or an unavailable domain sub yields the quiet default, never an exception and
# never a started audio process. The names that could not be read are returned in
# `unknown`; `probes` names the ones that were.

use strict;
use warnings;

sub stage_facts {
	my ($c, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';

	my %facts;
	my (@unknown, @probes);

	# ---- silence: the absolute veto -----------------------------------------
	my $silence = eval { &subs::silence_active() };
	if (defined $silence && !ref $silence) {
		$facts{'silence'} = $silence ? 1 : 0;
		push @probes, 'silence';
	}
	else {
		$facts{'silence'} = 0;
		push @unknown, 'silence';
	}

	# ---- the level the house is actually at ---------------------------------
	my $level = eval { &subs::sound_house_level() };
	if (defined $level && !ref $level && length $level) {
		$facts{'house_level'} = "$level";
		push @probes, 'house_level';
	}
	else {
		$facts{'house_level'} = 'sound';
		push @unknown, 'house_level';
	}

	# ---- the padlock: a fact for door/lock steps, not a media veto ----------
	my $locked = eval { &Manager::padlock_global_locked($c) };
	if (defined $locked && !ref $locked) {
		$facts{'padlock_locked'} = $locked ? 1 : 0;
		push @probes, 'padlock_locked';
	}
	else {
		$facts{'padlock_locked'} = 0;
		push @unknown, 'padlock_locked';
	}

	# ---- alarm: the clock's local ring file is a safe read ------------------
	# The ring file is written by the clock tick and holds a row per alarm with
	# `ringing`. Reading it does not fork a player and does not touch the network.
	if (exists $opts->{'alarm_active'} && defined $opts->{'alarm_active'}
		&& !ref $opts->{'alarm_active'}) {
		$facts{'alarm_active'} = _truthy($opts->{'alarm_active'});
		push @probes, 'alarm_active';
	}
	else {
		my $ringing = _alarm_ringing();
		if (defined $ringing) {
			$facts{'alarm_active'} = $ringing;
			push @probes, 'alarm_active';
		}
		else {
			$facts{'alarm_active'} = undef;
			push @unknown, 'alarm_active';
		}
	}

	# ---- a call: the gateway's status file, a safe local read ----------------
	# The file is trustworthy only when it is fresh and well formed; a missing or
	# old one is unknown, never "no call". A caller-supplied reading still wins.
	if (exists $opts->{'call_active'} && defined $opts->{'call_active'}
		&& !ref $opts->{'call_active'}) {
		$facts{'call_active'} = _truthy($opts->{'call_active'});
		push @probes, 'call_active';
	}
	else {
		my $status = eval {
			require JawnOS::Sco::Status;
			JawnOS::Sco::Status::sco_status_read({ status_path => $opts->{'status_path'} });
		};
		my $trusted = ref $status eq 'HASH' && $status->{'ok'} && !$status->{'stale'}
			&& defined $status->{'active'};
		if (!$trusted && (!exists $opts->{'live_status'} || $opts->{'live_status'})) {
			my $live = eval {
				require JawnOS::Sco::Status;
				JawnOS::Sco::Status::sco_status_live({
					gateway_machine => $opts->{'gateway_machine'},
				});
			};
			if (ref $live eq 'HASH' && $live->{'ok'} && defined $live->{'active'}) {
				$status = $live;
				$trusted = 1;
			}
		}
		if ($trusted) {
			$facts{'call_active'} = $status->{'active'} ? 1 : 0;
			push @probes, 'call_active';
		}
		else {
			$facts{'call_active'} = undef;
			push @unknown, 'call_active';
		}
	}

	$facts{'probes'}  = \@probes;
	$facts{'unknown'} = \@unknown;
	return \%facts;
}

# Any alarm currently ringing on this machine, or undef when the ring file
# cannot be read at all (so the caller can mark the fact unknown rather than
# claim "no alarm").
sub _alarm_ringing {
	my $rings = eval { &subs::clock_rings_read() };
	return undef unless ref $rings eq 'HASH';
	for my $key ( keys %{ $rings } ) {
		my $ring = $rings->{$key};
		return 1 if ref $ring eq 'HASH' && $ring->{'ringing'};
	}
	return 0;
}

sub _truthy {
	my ($value) = @_;
	return 0 if !defined $value || ref $value;
	my $text = "$value";
	$text =~ s/^\s+|\s+$//g;
	return ($text =~ /^(?:1|yes|on|true)$/i) ? 1 : 0;
}

1;

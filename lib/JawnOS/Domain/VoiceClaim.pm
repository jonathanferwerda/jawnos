package subs;

# Voice arbitration: one listener owns the room's microphone.
#
# Every listener asks for a short lease when its wake word fires (or a phone
# starts listening). The arbiter holds a small claim window so a slower link
# still arrives, ranks the claims (explicit action, focused surface, closeness,
# capability, onset), and grants one device while the rest receive 'yield'.
#
# The state is a JSON file under the machine's state dir, guarded by flock, so
# every manager worker shares it. A house with a sync_hub forwards the claim to
# the hub over the signed peer rail; the hub is the one arbiter, which keeps two
# machines from granting separate devices at the same moment. A device that
# cannot claim proceeds locally and the ingest guard drops the second clip.

use strict;
use warnings;

use JSON::PP ();
use File::Path qw(make_path);
use File::Basename qw(dirname);
use File::Spec;
use Fcntl qw(:flock O_CREAT O_WRONLY);
use Time::HiRes ();

use JawnOS::Platform::Paths ();

my $GROUP_DEFAULT = 'house';
my $CLAIM_WINDOW_MS = 220;
my $CLAIM_LEASE_MS = 30000;
my $CLAIM_MAX_MS = 300000;
my $INGEST_WINDOW_MS = 5000;

sub _voice_claim_now_ms {
	return int(Time::HiRes::time() * 1000);
}

sub _voice_claim_dir {
	my $env = $ENV{'JAWNOS_VOICE_CLAIMS'};
	return $env if defined $env && length $env;
	return File::Spec->catdir(JawnOS::Platform::Paths::state_dir(), 'voice-claims');
}

sub _voice_claim_state_path {
	return File::Spec->catfile(_voice_claim_dir(), 'state.json');
}

sub _voice_claim_ingest_path {
	return File::Spec->catfile(_voice_claim_dir(), 'ingest.json');
}

sub _voice_claim_lock {
	my $dir = _voice_claim_dir();
	eval { make_path($dir) } unless -d $dir;
	my $path = File::Spec->catfile($dir, 'state.lock');
	my $fh;
	sysopen($fh, $path, O_CREAT | O_WRONLY, 0600) or return undef;
	flock($fh, LOCK_EX) or do { close $fh; return undef; };
	return $fh;
}

sub _voice_claim_unlock {
	my ($fh) = @_;
	return unless $fh;
	flock($fh, LOCK_UN);
	close $fh;
	return;
}

sub _voice_claim_json_read {
	my ($path) = @_;
	return {} unless defined $path && -f $path;
	my $raw = eval {
		open my $fh, '<:raw', $path or die "$!\n";
		local $/;
		my $text = <$fh>;
		close $fh;
		$text;
	};
	return {} unless defined $raw && length $raw;
	my $data = eval { JSON::PP::decode_json($raw) };
	return ref $data eq 'HASH' ? $data : {};
}

sub _voice_claim_json_write {
	my ($path, $data) = @_;
	my $dir = dirname($path);
	eval { make_path($dir) } unless -d $dir;
	my $tmp = $path . '.tmp.' . $$;
	my $json = eval { JSON::PP->new->canonical->encode($data) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		open my $fh, '>:raw', $tmp or die "$!\n";
		print {$fh} $json;
		close $fh;
		chmod 0600, $tmp;
		rename $tmp, $path or die "$!\n";
		1;
	};
	unlink $tmp unless $ok;
	return $ok ? 1 : 0;
}

sub _voice_claim_token {
	my $v = defined $_[0] ? "$_[0]" : '';
	$v =~ s/^\s+|\s+$//g;
	$v = lc $v;
	$v =~ s/[^a-z0-9_.-]+/-/g;
	$v = substr($v, 0, 80);
	return $v;
}

sub _voice_claim_device {
	my $v = defined $_[0] ? "$_[0]" : '';
	$v =~ s/^\s+|\s+$//g;
	$v = substr($v, 0, 120);
	return $v;
}

sub _voice_claim_num {
	my ($v, $default, $min, $max) = @_;
	$v = $default unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	$v = 0 + $v;
	$v = $min if defined $min && $v < $min;
	$v = $max if defined $max && $v > $max;
	return $v;
}

sub _voice_claim_bool {
	my ($v) = @_;
	return 1 if defined $v && !ref $v
		&& ("$v" eq '1' || lc("$v") eq 'true' || lc("$v") eq 'yes' || lc("$v") eq 'on');
	return 0;
}

my %CAP = (desktop => 3, phone => 2, deck => 2, watch => 1, hc => 1, hat => 1, pico => 1);
my %PREF = (prefer => 2, auto => 1, avoid => 0);

sub _voice_claim_kind {
	my $kind = _voice_claim_token($_[0]);
	$kind = 'other' unless length $kind && exists $CAP{$kind};
	return ($kind, $CAP{$kind} || 1);
}

sub _voice_claim_normalize {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $action = _voice_claim_token($args->{'action'} // 'claim');
	$action = 'claim' unless $action eq 'release' || $action eq 'status';
	my $device = _voice_claim_device($args->{'device'} // $args->{'chip_id'} // '');
	my ($kind, $cap) = _voice_claim_kind($args->{'kind'} // 'other');
	my $group = _voice_claim_token($args->{'group'} // $args->{'place'} // '');
	$group = $GROUP_DEFAULT unless length $group;
	my $confidence = _voice_claim_num($args->{'confidence'}, 0, 0, 255);
	$confidence = $confidence / 255 if $confidence > 1;
	my $snr = _voice_claim_num($args->{'snr'} // $args->{'level'}, 0, 0, 50);
	my $close = sprintf('%.3f', ($confidence * 0.65) + (($snr / 50) * 0.35));
	my $preference = _voice_claim_token($args->{'preference'} // 'auto');
	$preference = 'auto' unless exists $PREF{$preference};
	my $now = _voice_claim_now_ms();
	my $onset = _voice_claim_num($args->{'onset_ms'} // $args->{'onset'}, 0, 0, 9e15);
	# A device clock far from the house clock is not an onset; use the arrival
	# instant so the tie-break still follows the real order.
	$onset = $now if !$onset || abs($onset - $now) > 60000;
	return {
		action => $action,
		device => $device,
		kind => $kind,
		cap => $cap,
		group => $group,
		onset_ms => $onset,
		at => $now,
		confidence => 0 + sprintf('%.3f', $confidence),
		snr => 0 + sprintf('%.2f', $snr),
		close => 0 + $close,
		preference => $preference,
		pref => $PREF{$preference},
		ui_focused => _voice_claim_bool($args->{'ui_focused'}),
		explicit => _voice_claim_bool($args->{'explicit'}),
		transport => _voice_claim_token($args->{'transport'} // ''),
	};
}

sub _voice_claim_lease_from {
	my ($claim, $now, $lease_ms) = @_;
	my $token = eval { &subs::random_string_creator(24) } || sprintf('lease-%d-%d', $$, $now);
	return {
		device => $claim->{'device'},
		kind => $claim->{'kind'},
		group => $claim->{'group'},
		lease => "$token",
		at => $now,
		until => $now + $lease_ms,
		explicit => ($claim->{'explicit'} ? 1 : 0),
	};
}

# Negative when $a outranks $b. Explicit user action beats a passive wake; a
# device the person marked prefer beats automatic, which beats avoid; a focused
# page/companion beats an unfocused one; then acoustic closeness (confidence
# plus SNR above the room), capability, earliest onset and id.
sub _voice_claim_outranks {
	my ($a, $b) = @_;
	for my $key (qw(explicit pref ui_focused)) {
		my $d = ($b->{$key} || 0) <=> ($a->{$key} || 0);
		return $d if $d;
	}
	my $d = ($b->{'close'} || 0) <=> ($a->{'close'} || 0);
	return $d if $d;
	$d = ($b->{'cap'} || 0) <=> ($a->{'cap'} || 0);
	return $d if $d;
	$d = ($a->{'onset_ms'} || 9e15) <=> ($b->{'onset_ms'} || 9e15);
	return $d if $d;
	return lc($a->{'device'} || '') cmp lc($b->{'device'} || '');
}

sub _voice_claim_elect {
	my ($claims) = @_;
	my $best;
	foreach my $claim ( @{ $claims || [] } ) {
		next unless ref $claim eq 'HASH' && length($claim->{'device'} || '');
		$best = $claim if !$best || _voice_claim_outranks($claim, $best) < 0;
	}
	return $best;
}

sub _voice_claim_prune {
	my ($state, $now) = @_;
	my $groups = $state->{'groups'};
	return unless ref $groups eq 'HASH';
	foreach my $name ( keys %$groups ) {
		my $g = $groups->{$name};
		unless (ref $g eq 'HASH') { delete $groups->{$name}; next; }
		if (ref $g->{'lease'} eq 'HASH' && (0 + ($g->{'lease'}{'until'} || 0)) <= $now) {
			delete $g->{'lease'};
		}
		if (ref $g->{'pending'} eq 'HASH' && (0 + ($g->{'pending'}{'deadline'} || 0)) + 5000 <= $now) {
			delete $g->{'pending'};
		}
		delete $groups->{$name} unless $g->{'lease'} || $g->{'pending'};
	}
	return;
}

sub _voice_claim_arbiter {
	my $env = $ENV{'JAWNOS_VOICE_ARBITER'};
	return { local => 1 } if defined $env && lc($env) eq 'local';
	my $target = '';
	if (defined $env && $env =~ /^[0-9a-f]{16,64}$/i) {
		$target = lc $env;
	}
	else {
		$target = eval { &subs::setting_grabber({ app => '__president', setting => 'sync_hub' }) } || '';
	}
	$target = '' unless defined $target && $target =~ /^[0-9a-f]{16,64}$/i;
	return { local => 1 } unless length $target;
	my $me = eval { &subs::signatorial_designer() } || '';
	return { local => 1 } if length $me && lc($me) eq lc($target);
	my $rm = eval { &subs::remote_machine_lister({ signatorial => $target, limit => 1 }) };
	return { local => 1 } unless ref $rm eq 'HASH' && (($rm->{'manager'} || '') ne '');
	return { local => 0, signatorial => $target, row => $rm };
}

sub _voice_claim_forward {
	my ($arbiter, $args) = @_;
	return undef unless ref $arbiter eq 'HASH' && !$arbiter->{'local'};
	my $hop = eval {
		&subs::remote_useragent_maker({ signatorial => $arbiter->{'signatorial'}, rm => $arbiter->{'row'} })
	};
	return undef unless ref $hop eq 'HASH' && $hop->{'ua'} && $hop->{'manager'};
	my $me = eval { &subs::signatorial_designer() } || '';
	my %payload = %{ $args || {} };
	$payload{'forward'} = 1;
	my $url = $hop->{'manager'} . '/manager/sound/wake/claim';
	$url .= '?signatorial=' . $me if length $me;
	my $tx = eval {
		$hop->{'ua'}->inactivity_timeout(4)->request_timeout(6)->post(
			$url => { 'Content-Type' => 'application/json' } => JSON::PP::encode_json(\%payload)
		);
	};
	return undef unless $tx;
	my $res = eval { $tx->result };
	return undef unless $res && $res->is_success;
	my $out = eval { JSON::PP::decode_json($res->body // '') };
	return ref $out eq 'HASH' ? $out : undef;
}

sub voice_claim_local {
	my ($args) = @_;
	my $claim = _voice_claim_normalize($args);
	return { ok => 0, error => 'no device named' }
		unless $claim->{'action'} eq 'status' || length $claim->{'device'};
	my $group = $claim->{'group'};
	my $lease_ms = _voice_claim_num($args->{'lease_ms'}, $CLAIM_LEASE_MS, 1000, $CLAIM_MAX_MS);
	my $window_ms = _voice_claim_num($args->{'window_ms'}, $CLAIM_WINDOW_MS, 0, 2000);
	my $now = _voice_claim_now_ms();

	my $lock = _voice_claim_lock();
	my $locked = $lock ? 1 : 0;
	my $state = _voice_claim_json_read(_voice_claim_state_path());
	_voice_claim_prune($state, $now);
	my $g = $state->{'groups'}{$group};
	$g = {} unless ref $g eq 'HASH';
	$state->{'groups'}{$group} = $g;

	if ($claim->{'action'} eq 'status') {
		my $lease = ref $g->{'lease'} eq 'HASH' ? $g->{'lease'} : undef;
		_voice_claim_unlock($lock) if $locked;
		return { ok => 1, group => $group,
			holder => ($lease ? $lease->{'device'} : ''), lease => $lease };
	}
	if ($claim->{'action'} eq 'release') {
		my $released = 0;
		if (ref $g->{'lease'} eq 'HASH'
			&& lc($g->{'lease'}{'device'} // '') eq lc($claim->{'device'})) {
			delete $g->{'lease'};
			$released = 1;
		}
		_voice_claim_json_write(_voice_claim_state_path(), $state) if $locked;
		_voice_claim_unlock($lock) if $locked;
		return { ok => 1, action => 'release', group => $group, released => $released };
	}

	my $lease = ref $g->{'lease'} eq 'HASH' ? $g->{'lease'} : undef;
	if ($lease && (0 + ($lease->{'until'} || 0)) > $now) {
		if (lc($lease->{'device'} // '') eq lc($claim->{'device'})) {
			$lease->{'until'} = $now + $lease_ms;
			$lease->{'at'} = $now;
			$lease->{'kind'} = $claim->{'kind'};
			_voice_claim_json_write(_voice_claim_state_path(), $state) if $locked;
			_voice_claim_unlock($lock) if $locked;
			return { ok => 1, decision => 'go', group => $group,
				device => $claim->{'device'}, kind => $claim->{'kind'},
				holder => $lease->{'device'}, lease => $lease->{'lease'},
				until => $lease->{'until'}, renewed => 1 };
		}
		if ($claim->{'explicit'}) {
			# A deliberate action (the phone's tap to listen) takes the room
			# from a passive wake; the old holder's next clip is yielded.
			my $new = _voice_claim_lease_from($claim, $now, $lease_ms);
			$g->{'lease'} = $new;
			delete $g->{'pending'};
			_voice_claim_json_write(_voice_claim_state_path(), $state) if $locked;
			_voice_claim_unlock($lock) if $locked;
			return { ok => 1, decision => 'go', group => $group,
				device => $claim->{'device'}, kind => $claim->{'kind'},
				holder => $new->{'device'}, lease => $new->{'lease'},
				until => $new->{'until'}, superseded => $lease->{'device'} };
		}
		my $out = { ok => 1, decision => 'yield', group => $group,
			device => $claim->{'device'}, kind => $claim->{'kind'},
			holder => $lease->{'device'}, holder_kind => $lease->{'kind'},
			lease => $lease->{'lease'}, until => $lease->{'until'} };
		_voice_claim_unlock($lock) if $locked;
		return $out;
	}

	# No live lease: collect claims for one short window so a slower link still
	# arrives, then elect one holder. The caller's capture already runs locally
	# into the pre-roll, so this wait costs no words.
	my $pending = ref $g->{'pending'} eq 'HASH' ? $g->{'pending'} : undef;
	my $sleep_ms = 0;
	if ($pending && (0 + ($pending->{'deadline'} || 0)) > $now) {
		push @{ $pending->{'claims'} }, $claim;
		$sleep_ms = (0 + $pending->{'deadline'}) - $now;
		_voice_claim_json_write(_voice_claim_state_path(), $state) if $locked;
	}
	else {
		$g->{'pending'} = {
			deadline => $now + $window_ms,
			finalized => 0,
			claims => [ $claim ],
		};
		$sleep_ms = $window_ms;
		_voice_claim_json_write(_voice_claim_state_path(), $state) if $locked;
	}
	_voice_claim_unlock($lock) if $locked;

	Time::HiRes::sleep($sleep_ms / 1000.0) if $sleep_ms > 0;

	$now = _voice_claim_now_ms();
	$lock = _voice_claim_lock();
	$locked = $lock ? 1 : 0;
	$state = _voice_claim_json_read(_voice_claim_state_path());
	_voice_claim_prune($state, $now);
	$g = ref $state->{'groups'}{$group} eq 'HASH' ? $state->{'groups'}{$group} : {};
	$state->{'groups'}{$group} = $g;
	$lease = ref $g->{'lease'} eq 'HASH' ? $g->{'lease'} : undef;
	$pending = ref $g->{'pending'} eq 'HASH' ? $g->{'pending'} : undef;
	my $out;
	if ($lease && (0 + ($lease->{'until'} || 0)) > $now) {
		if (lc($lease->{'device'} // '') eq lc($claim->{'device'})) {
			$out = { ok => 1, decision => 'go', group => $group,
				device => $claim->{'device'}, kind => $claim->{'kind'},
				holder => $lease->{'device'}, lease => $lease->{'lease'},
				until => $lease->{'until'} };
		}
		else {
			$out = { ok => 1, decision => 'yield', group => $group,
				device => $claim->{'device'}, kind => $claim->{'kind'},
				holder => $lease->{'device'}, holder_kind => $lease->{'kind'},
				lease => $lease->{'lease'}, until => $lease->{'until'} };
		}
	}
	elsif ($pending && !$pending->{'finalized'}) {
		my $claims = ref $pending->{'claims'} eq 'ARRAY' ? $pending->{'claims'} : [];
		unless (grep { lc($_->{'device'} // '') eq lc($claim->{'device'}) } @$claims) {
			push @$claims, $claim;
		}
		my $winner = _voice_claim_elect($claims);
		if ($winner) {
			my $new = _voice_claim_lease_from($winner, $now, $lease_ms);
			$g->{'lease'} = $new;
			if (lc($winner->{'device'} // '') eq lc($claim->{'device'})) {
				$out = { ok => 1, decision => 'go', group => $group,
					device => $claim->{'device'}, kind => $claim->{'kind'},
					holder => $new->{'device'}, lease => $new->{'lease'},
					until => $new->{'until'}, elected => scalar(@$claims) };
			}
			else {
				$out = { ok => 1, decision => 'yield', group => $group,
					device => $claim->{'device'}, kind => $claim->{'kind'},
					holder => $new->{'device'}, holder_kind => $winner->{'kind'},
					lease => $new->{'lease'}, until => $new->{'until'},
					elected => scalar(@$claims) };
			}
		}
		delete $g->{'pending'};
		_voice_claim_json_write(_voice_claim_state_path(), $state) if $locked;
	}
	else {
		$out = { ok => 1, decision => 'go', group => $group,
			device => $claim->{'device'}, kind => $claim->{'kind'},
			holder => $claim->{'device'}, fallback => 1 };
	}
	_voice_claim_unlock($lock) if $locked;
	return $out;
}

sub voice_claim_request {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $forward = _voice_claim_bool($args->{'forward'});
	my $arbiter = $forward ? { local => 1 } : _voice_claim_arbiter();
	if (ref $arbiter eq 'HASH' && !$arbiter->{'local'}) {
		my $from_hub = _voice_claim_forward($arbiter, $args);
		return $from_hub if ref $from_hub eq 'HASH' && $from_hub->{'ok'};
	}
	return voice_claim_local($args);
}

# What a device asks right before its clip: the local lease holder if one is
# live, or '' when the room is free. Used by the desktop ask route as a guard
# against a turn that raced the claim.
sub voice_claim_holder {
	my ($group) = @_;
	$group = _voice_claim_token($group // '');
	$group = $GROUP_DEFAULT unless length $group;
	my $state = _voice_claim_json_read(_voice_claim_state_path());
	my $now = _voice_claim_now_ms();
	my $g = ref $state->{'groups'}{$group} eq 'HASH' ? $state->{'groups'}{$group} : undef;
	my $lease = $g && ref $g->{'lease'} eq 'HASH' ? $g->{'lease'} : undef;
	return '' unless ref $lease eq 'HASH' && (0 + ($lease->{'until'} || 0)) > $now;
	return $lease->{'device'} || '';
}

# The fallback for a device that could not claim (no radio, a hub that was
# down): two clips from different devices in the same group arriving together
# are one utterance, so the second is yielded before whisper.
sub voice_claim_ingest_guard {
	my ($device, $group, $ts_ms) = @_;
	$device = _voice_claim_device($device);
	$group = _voice_claim_token($group // '');
	$group = $GROUP_DEFAULT unless length $group;
	return { yield => 0 } unless length $device;
	my $now = _voice_claim_now_ms();
	my $lock = _voice_claim_lock();
	my $locked = $lock ? 1 : 0;
	my $state = _voice_claim_json_read(_voice_claim_ingest_path());
	my $groups = ref $state->{'groups'} eq 'HASH' ? $state->{'groups'} : {};
	$state->{'groups'} = $groups;
	foreach my $name ( keys %$groups ) {
		my $e = $groups->{$name};
		delete $groups->{$name}
			unless ref $e eq 'HASH' && ($now - (0 + ($e->{'at'} || 0))) <= 120000;
	}
	my $entry = ref $groups->{$group} eq 'HASH' ? $groups->{$group} : undef;
	if ($entry && lc($entry->{'device'} // '') ne lc($device)
		&& ($now - (0 + ($entry->{'at'} || 0))) <= $INGEST_WINDOW_MS) {
		my $holder = voice_claim_holder($group);
		if (!length($holder) || lc($holder) ne lc($device)) {
			_voice_claim_unlock($lock) if $locked;
			return { yield => 1, holder => $entry->{'device'} };
		}
	}
	$groups->{$group} = { device => $device, at => $now, ts => (defined $ts_ms ? "$ts_ms" : '') };
	_voice_claim_json_write(_voice_claim_ingest_path(), $state) if $locked;
	_voice_claim_unlock($lock) if $locked;
	return { yield => 0 };
}

1;

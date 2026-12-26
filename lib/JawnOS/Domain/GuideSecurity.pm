package subs;

# The Guide's security answers: the Security panel's own readable state -
# whether the house is locked on this device, a lockdown, the paired
# devices by name, the device requests waiting and lately decided, the
# padlock contexts and gate mode, and the key's recovery/share/rotation
# booleans - read-only and spoken as counts, booleans and panel-visible
# names only.
#
# SECURITY is the highest-sensitivity surface in the house, so the rules
# here are absolute:
# - This is a READ. Nothing here rotates or replaces the house key,
#   locks or unlocks the house, approves or revokes a device, restarts
#   anything, or writes any row. The Security window's own actions, with
#   their fresh-fingerprint rule (security_action_open, 120 seconds),
#   stay the only way to do any of that; enumeration and command shapes
#   decline to that window (see the voice funnel).
# - Secret material is never read into speech, and the columns that hold
#   it are never even selected where a presence or count query will do:
#   the recovery setting's sealed value, the padlock credential, device
#   request codes and pubkeys, wrapped share blobs and share codes, PINs
#   and padlock sealed values are never selected - recovery reads select
#   server_time only (exactly as Manager::security_initializer reads
#   them), share counts are COUNT(*) queries, and device rows select
#   name/kind plus SQL-derived enrolled/can-hold booleans, never a key
#   column. The house key itself is never loaded here at all: no
#   house_key, no suds_grabber call on the numeric-stamp path (see
#   _guide_security_time_value), so "is the key present" is deliberately
#   NOT answered - it would need the secret machinery. What is answered
#   instead is the key's public perimeter: recovery set or not, stale
#   markers, the public shamir policy (k:n is not secret, House2.pm),
#   rotation pending/phase and the last rotation's counts and time.
# - Dropped, with reasons: house-key presence/age (needs secret
#   material); any share, code, PIN or sealed value (secret material);
#   passkey/biometric detail beyond the enrolled boolean the panel
#   itself shows; person assignments (the People app owns those names);
#   neighbour links (not this panel's question here); the panel
#   initializer's pruning of stale requests and settling of
#   already-paired ones (Part30 writes rows - this read writes none, so
#   a stale pending row the panel would prune still counts here until
#   the panel next opens).
#
# The fingerprint gate comes FIRST, mirroring GuideFolders: open is
# subs::private_reachable_now() together with
# subs::private_revealed($device) (lib/JawnOS/Domain/Appointment.pm).
# Locked, every mode - known or not - returns the one locked speech
# with needs_fingerprint => 1 and ZERO security data is read. Revealed,
# answers carry ephemeral => 1. That is the private-core contract
# (lib/JawnOS/Domain/GuidePrivate.pm): security_query is one of its
# private verbs, the controller passes both markers through to JSON
# exactly as folders/health do, and the executor layer owns the rest -
# the 30s/5-attempt fingerprint ask-interrupt, the activity_timeout
# grant window, and ephemeral no-ledger history. No second token door
# lives here or in the route. The route passes no device of its own,
# so a query cannot name another device's grant; internal callers may
# pass "device" (the voice chip) and it is handed to private_revealed
# as-is, exactly as folders does. One consequence is honest and
# intended: during a lockdown private_reachable_now() is shut, so the
# lockdown mode answers its data only while no lockdown would hide it
# - locked always wins.
#
# Reads use the same sources the Security panel reads, read directly
# because a Domain sub may not call Manager subs (t/49):
# - house lock state: the padlock_locked_now replication (Manager/
#   Part31.pm) over its own sources - the security level='padlock' row
#   (uuid only, never credential), the decoded __president
#   padlock_contexts setting, a padlock_device row or
#   padlock_device_time setting for this device, and the house-wide
#   pl_time stamp; stamp values go through the same
#   padlock_time_value rule (numeric stamps compare directly, an
#   encrypted stamp is opened with the house suds exactly as the
#   Manager does, fail-closed to locked when it cannot be read);
# - lockdown: subs::lockdown_active and subs::lockdown_enemy_apps
#   (Domain/Headless.pm), the count only;
# - devices: paired_devices rows with status='active', as
#   security_initializer lists them (name and kind are panel-visible);
# - requests: device_requests rows with status='pending' (and recent
#   decided rows for the recent mode), name and status only;
# - padlock: the padlock_contexts list, the padlock_gate setting
#   (shadow/enforce, as padlock_gate_mode reads it) and the has_padlock
#   boolean above;
# - key_status: recovery/recovery_stale/shamir_stale presence (latest
#   __president setting row's server_time, as Part30 reads them), the
#   public shamir k:n policy setting, a rotation_pending marker's
#   presence with rotation_progress's phase word (allowlisted), and
#   rotation_last's counts and time;
# - shares: the policy, COUNT(*) over house_key_shares for the current
#   active set (the set id is read only to scope the count and is never
#   spoken), COUNT(*) of paired devices that can hold a share, and
#   COUNT(*) of open requests in the panel's half-hour window.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_security_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	return $v;
}

sub _guide_security_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_security_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $when = localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

# The one locked speech. It names the fingerprint unlock and nothing
# else: no counts, no names, no hint that any device or request exists.
sub _guide_security_locked_speech {
	return 'Security is locked. Unlock it with your fingerprint first, and I can read your paired devices, waiting requests, padlock, key recovery, shares and lockdown.';
}

sub _guide_security_private_open {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $device = $args->{'device'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $reachable = eval { &subs::private_reachable_now() } ? 1 : 0;
	return 0 unless $reachable;
	return eval { &subs::private_revealed($device) } ? 1 : 0;
}

# This device for the lock replication: the caller's device when it is
# shaped like one, else this machine's own (device_setter, Domain).
sub _guide_security_device {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $device = $args->{'device'};
	if (defined $device && !ref $device && "$device" =~ /^[A-Za-z0-9]{8,64}$/) {
		return "$device";
	}
	my $mine = eval { &subs::device_setter() };
	return (defined $mine && !ref $mine && "$mine" =~ /^[A-Za-z0-9]{8,64}$/) ? "$mine" : '';
}

sub _guide_security_rows {
	my ($sql, @bind) = @_;
	my $rows = eval { &subs::db_query($sql, @bind)->hashes };
	return [] unless $rows;
	# database_grabber's result hashes copy out as a blessed array on
	# some stacks, not a plain ARRAY ref; copy the rows out either way.
	my @rows = eval { @{$rows} };
	return \@rows;
}

# One house setting's newest row, selected columns only. The caller
# names the columns: presence reads ask for server_time and never load
# a sealed value into this process.
sub _guide_security_setting_row {
	my ($setting, @cols) = @_;
	@cols = ('server_time') unless @cols;
	my $rows = _guide_security_rows('select ' . join(',', @cols)
		. ' from settings where app = ? and setting = ? order by server_time desc limit 1',
		'__president', $setting);
	return $rows->[0];
}

sub _guide_security_setting_present {
	my ($setting) = @_;
	my $row = _guide_security_setting_row($setting, 'server_time');
	return (defined $row && ref $row eq 'HASH') ? 1 : 0;
}

# The decoded padlock contexts: app-name words only, in panel order.
sub _guide_security_contexts {
	my $row = _guide_security_setting_row('padlock_contexts', 'value');
	my $raw = ($row && defined $row->{'value'}) ? $row->{'value'} : '';
	my $decoded = eval { decode_json($raw) };
	return [] unless ref $decoded eq 'ARRAY';
	my (@contexts, %seen);
	foreach my $c (@{$decoded}) {
		next if ref $c || !defined $c;
		my $name = _guide_security_clean("$c");
		next unless $name =~ /^[a-z][a-z_]*$/ && length($name) <= 32;
		next if $seen{$name}++;
		push @contexts, $name;
	}
	return \@contexts;
}

# The padlock stamp rule, replicated from Manager::padlock_time_value
# (Part31.pm): a numeric stamp compares directly and touches no secret
# machinery; anything else is opened with the house suds exactly as the
# Manager opens it, and an unreadable stamp reads 0 (locked).
sub _guide_security_time_value {
	my ($raw) = @_;
	return 0 unless defined $raw && !ref $raw && length "$raw";
	return 0 + "$raw" if "$raw" =~ /^\d{10,}$/;
	my $suds = eval { &subs::suds_grabber() };
	return 0 unless defined $suds && length $suds;
	my $value = eval { &subs::decrypter($suds, "$raw") } || 0;
	return ($value =~ /^\d+$/) ? 0 + $value : 0;
}

# The house lock state on this device, replicated from
# Manager::padlock_locked_now / padlock_global_locked (Part31.pm) over
# the same rows. Returns { has_padlock, locked, contexts }.
sub _guide_security_house_lock {
	my ($device) = @_;
	my $contexts = _guide_security_contexts();
	my $padlock = _guide_security_rows(q{select uuid from security where level = 'padlock' limit 1})->[0];
	return { has_padlock => 0, locked => 0, contexts => $contexts } unless $padlock;
	return { has_padlock => 1, locked => 0, contexts => $contexts }
		unless grep { $_ eq 'general' } @{$contexts};
	my $now = eval { &subs::rightNow() } || 0;
	if (defined $device && length $device) {
		my $manual = _guide_security_rows('select uuid from security where level = ? and uuid = ? limit 1',
			'padlock_device', $device)->[0];
		return { has_padlock => 1, locked => 1, contexts => $contexts } if $manual;
		my $until_row = _guide_security_rows(
			'select value from settings where app = ? and setting = ? and device = ? order by server_time desc limit 1',
			'__president', 'padlock_device_time', $device)->[0];
		if ($until_row) {
			my $until = _guide_security_time_value($until_row->{'value'});
			return { has_padlock => 1, locked => ($until && $now > $until) ? 1 : 0, contexts => $contexts };
		}
	}
	my $stamp = _guide_security_setting_row('pl_time', 'value');
	return { has_padlock => 1, locked => 0, contexts => $contexts } unless $stamp;
	my $pl = _guide_security_time_value($stamp->{'value'}) || 0;
	return { has_padlock => 1, locked => ($now > $pl) ? 1 : 0, contexts => $contexts };
}

sub _guide_security_lock_part {
	my ($lock) = @_;
	return 'no padlock is configured' unless $lock->{'has_padlock'};
	return $lock->{'locked'} ? 'the house is locked on this device' : 'the house is open on this device';
}

# Active paired rows: name and kind spoken, the key columns reduced in
# SQL to enrolled/can-hold booleans - no key material is selected.
sub _guide_security_devices {
	my ($args) = @_;
	my $rows = _guide_security_rows(q{
		select name, kind,
			case when bio_pubkey is not null and bio_pubkey != '' then 1 else 0 end as bio,
			case when share_pubkey is not null and share_pubkey != '' then 1 else 0 end as can_share
		from paired_devices where status = 'active' order by name});
	return $rows;
}

sub _guide_security_device_label {
	my ($row) = @_;
	my $name = _guide_security_clean($row->{'name'} // '');
	$name = 'an unnamed device' unless length $name;
	my $kind = _guide_security_clean($row->{'kind'} // '');
	$kind = '' unless $kind =~ /^[a-z]+$/;
	return $kind ? "$name ($kind)" : $name;
}

# Waiting device requests, oldest first: name and status only - never
# the row's code, pubkey, agent or remote address.
sub _guide_security_pending_requests {
	my ($args) = @_;
	my $rows = _guide_security_rows(
		q{select name, status, server_time from device_requests where status = 'pending' order by server_time asc});
	my $q = _guide_security_clean($args->{'q'} // $args->{'search'} // '');
	if (length $q) {
		my $lq = lc $q;
		$rows = [ grep { index(lc(_guide_security_clean($_->{'name'} // '')), $lq) >= 0 } @{$rows} ];
	}
	return $rows;
}

sub _guide_security_recent_requests {
	my ($count) = @_;
	my $rows = _guide_security_rows(
		q{select name, status from device_requests where status in ('approved', 'denied') order by server_time desc limit ?},
		$count);
	return [ grep { defined $_->{'status'} && ($_->{'status'} eq 'approved' || $_->{'status'} eq 'denied') } @{$rows} ];
}

sub _guide_security_count {
	my ($sql, @bind) = @_;
	my $row = _guide_security_rows($sql, @bind)->[0];
	my $n = ($row && defined $row->{'n'}) ? _guide_security_num($row->{'n'}) : undef;
	return defined $n ? int($n) : 0;
}

# The public share policy (k:n), validated exactly as
# subs::shamir_policy validates it - but an absent or malformed row
# reads as not configured here, never as the default split.
sub _guide_security_shamir {
	my $row = _guide_security_setting_row('shamir', 'value');
	my $raw = ($row && defined $row->{'value'}) ? _guide_security_clean($row->{'value'}) : '';
	return undef unless $raw =~ /^(\d+):(\d+)$/;
	my ($k, $n) = (0 + $1, 0 + $2);
	return undef unless $k >= 2 && $k <= $n && $n <= 255;
	return { k => $k, n => $n };
}

# Share counts only: the current set's active row count, how many
# paired devices can hold a share, and open recovery requests inside
# the panel's half-hour window. No wrapped blob is selected.
sub _guide_security_share_counts {
	my $now = eval { &subs::rightNow() } || 0;
	my $current = _guide_security_rows(
		q{select set_id from house_key_shares where status = 'active' order by server_time desc, rowid desc limit 1})->[0];
	my $held = 0;
	if ($current && defined $current->{'set_id'} && length $current->{'set_id'}) {
		$held = _guide_security_count(
			'select count(*) as n from house_key_shares where set_id = ? and status = ?',
			$current->{'set_id'}, 'active');
	}
	my $holders = _guide_security_count(
		q{select count(*) as n from paired_devices where status = 'active' and share_pubkey is not null and share_pubkey != ''});
	my $open = _guide_security_count(
		'select count(*) as n from house_key_share_requests where status = ? and server_time >= ?',
		'open', $now - 1800000);
	return { held => $held, holders => $holders, open => $open,
		has_set => ($held > 0 ? 1 : 0) };
}

# Rotation state from its own settings rows only: the pending marker's
# presence, the progress row's allowlisted phase word, and the last
# completed rotation's counts and time. Job ids and progress text are
# never read here.
sub _guide_security_rotation {
	my $pending = _guide_security_setting_present('rotation_pending');
	my $phase = 'unknown';
	if ($pending) {
		$phase = 'queued';
		my $row = _guide_security_setting_row('rotation_progress', 'value');
		my $progress = ($row && defined $row->{'value'}) ? eval { decode_json($row->{'value'}) } : undef;
		if (ref $progress eq 'HASH' && defined $progress->{'phase'}) {
			my $named = _guide_security_clean($progress->{'phase'});
			$phase = $named if $named =~ /^(?:queued|sweeping|files|pushing|done)$/;
		}
	}
	my $last;
	my $lrow = _guide_security_setting_row('rotation_last', 'value');
	if ($lrow && defined $lrow->{'value'} && length $lrow->{'value'}) {
		my $decoded = eval { decode_json($lrow->{'value'}) };
		if (ref $decoded eq 'HASH') {
			$last = { at => _guide_security_num($decoded->{'at'}) };
			foreach my $key (qw(settings security links files)) {
				my $n = _guide_security_num($decoded->{$key});
				$last->{$key} = defined $n ? int($n) : 0;
			}
		}
	}
	return { pending => $pending, phase => $phase, last => $last };
}

# Answer one security question. $args: mode (status, devices, requests,
# padlock, key_status, shares, lockdown, recent, counts), name (one
# paired device, exact), q/search (filter devices or requests), count,
# device (internal only), and timestamp (accepted, unused). Returns
# {ok, speech, ephemeral} when revealed, {ok, speech,
# needs_fingerprint} when locked, or {ok => 0, error}.
sub guide_security_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	# The fingerprint gate comes first, before any security source is
	# read: a locked answer carries no data in any mode, known or not.
	unless (_guide_security_private_open($args)) {
		return { ok => 1, speech => _guide_security_locked_speech(), needs_fingerprint => 1 };
	}
	my $answer = sub {
		my ($speech) = @_;
		return { ok => 1, speech => $speech, ephemeral => 1 };
	};

	my $mode = lc _guide_security_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode =~ s/_+$//;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview';
	$mode = 'devices' if $mode eq 'paired' || $mode eq 'device_list' || $mode eq 'machines';
	$mode = 'requests' if $mode eq 'pending' || $mode eq 'waiting' || $mode eq 'approvals' || $mode eq 'device_requests';
	$mode = 'key_status' if $mode eq 'recovery' || $mode eq 'rotation' || $mode eq 'key';
	$mode = 'shares' if $mode eq 'share';
	$mode = 'lockdown' if $mode eq 'enemy' || $mode eq 'enemies';
	$mode = 'recent' if $mode eq 'events' || $mode eq 'history' || $mode eq 'decided';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'status' unless length $mode;
	my %known = map { $_ => 1 } qw(status devices requests padlock key_status shares lockdown recent counts);
	return { ok => 0, error => 'I could not read that security question.' } unless $known{$mode};

	my $count = _guide_security_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $device = _guide_security_device($args);

	if ($mode eq 'devices') {
		my $rows = _guide_security_devices($args);
		my $name = _guide_security_clean($args->{'name'} // '');
		if (length $name) {
			my @match = grep { lc(_guide_security_clean($_->{'name'} // '')) eq lc $name } @{$rows};
			return $answer->('I do not know a paired device called ' . $name . '.') unless @match;
			return $answer->(scalar(@match) . ' paired devices are called ' . $name . '.') if @match > 1;
			my $row = $match[0];
			my @parts;
			push @parts, 'fingerprint enrolled' if ($row->{'bio'} // 0);
			push @parts, 'can hold a house-key share' if ($row->{'can_share'} // 0);
			my $speech = _guide_security_device_label($row) . ' is paired';
			$speech .= ' (' . join(', ', @parts) . ')' if @parts;
			return $answer->($speech . '.');
		}
		my $q = _guide_security_clean($args->{'q'} // $args->{'search'} // '');
		if (length $q) {
			my $lq = lc $q;
			$rows = [ grep { index(lc(_guide_security_clean($_->{'name'} // '')), $lq) >= 0 } @{$rows} ];
			return $answer->('No paired device matches ' . $q . '.') unless @{$rows};
		}
		return $answer->('No devices are paired.') unless @{$rows};
		my $total = scalar @{$rows};
		my @shown = $total < $count ? @{$rows} : @{$rows}[0 .. $count - 1];
		my $speech = (length $q ? 'Paired devices matching ' . $q : 'Paired devices')
			. ' (' . $total . '): ' . join('; ', map { _guide_security_device_label($_) } @shown);
		$speech .= '; and ' . ($total - $count) . ' more' if $total > $count;
		return $answer->($speech . '.');
	}

	if ($mode eq 'requests') {
		my $rows = _guide_security_pending_requests($args);
		my $q = _guide_security_clean($args->{'q'} // $args->{'search'} // '');
		return $answer->('No device requests are waiting.') unless @{$rows};
		my $total = scalar @{$rows};
		my @shown = $total < $count ? @{$rows} : @{$rows}[0 .. $count - 1];
		my @names = map { _guide_security_clean($_->{'name'} // '') || 'an unnamed device' } @shown;
		my $speech = (length $q ? 'Device requests waiting matching ' . $q : 'Device requests waiting')
			. ' (' . $total . '): ' . join('; ', @names);
		$speech .= '; and ' . ($total - $count) . ' more' if $total > $count;
		return $answer->($speech . '.');
	}

	if ($mode eq 'recent') {
		my $rows = _guide_security_recent_requests($count);
		return $answer->('No device requests have been decided yet.') unless @{$rows};
		my @spoken = map {
			(_guide_security_clean($_->{'name'} // '') || 'An unnamed device') . ' was '
				. ($_->{'status'} eq 'approved' ? 'approved' : 'denied')
		} @{$rows};
		return $answer->('Recently decided device requests: ' . join('; ', @spoken) . '.');
	}

	if ($mode eq 'padlock') {
		my $lock = _guide_security_house_lock($device);
		my @parts;
		if (!$lock->{'has_padlock'}) {
			push @parts, 'no padlock is configured';
		}
		else {
			my $contexts = $lock->{'contexts'};
			push @parts, @{$contexts}
				? ('padlock contexts: ' . join(', ', @{$contexts}))
				: 'no padlock contexts are configured';
			push @parts, _guide_security_lock_part($lock);
		}
		my $gate_row = _guide_security_setting_row('padlock_gate', 'value');
		my $gate = ($gate_row && defined $gate_row->{'value'} && "$gate_row->{'value'}" eq 'shadow')
			? 'shadow' : 'enforce';
		push @parts, $gate eq 'shadow' ? 'the gate is in shadow mode' : 'the gate is enforcing';
		return $answer->('Padlock: ' . join('; ', @parts) . '.');
	}

	if ($mode eq 'key_status') {
		my @parts;
		push @parts, _guide_security_setting_present('recovery')
			? 'a recovery code is set' : 'no recovery code is set';
		push @parts, 'recovery is marked stale after a rotation'
			if _guide_security_setting_present('recovery_stale');
		push @parts, 'the share split is marked stale after a rotation'
			if _guide_security_setting_present('shamir_stale');
		my $policy = _guide_security_shamir();
		push @parts, $policy
			? ('the house key is split ' . $policy->{'k'} . ' of ' . $policy->{'n'} . ' shares')
			: 'no share split is configured';
		my $rotation = _guide_security_rotation();
		if ($rotation->{'pending'}) {
			push @parts, 'a key rotation is pending (phase ' . $rotation->{'phase'} . ')';
		}
		elsif ($rotation->{'last'}) {
			my $last = $rotation->{'last'};
			push @parts, 'the last rotation finished at ' . _guide_security_when($last->{'at'})
				. ' (' . $last->{'settings'} . ' settings, ' . $last->{'security'}
				. ' security rows, ' . $last->{'links'} . ' links, ' . $last->{'files'} . ' files resealed)';
		}
		else {
			push @parts, 'no key rotation is pending and none is recorded';
		}
		return $answer->('Key status: ' . join('; ', @parts) . '. The key material itself is never read here.');
	}

	if ($mode eq 'shares') {
		my $policy = _guide_security_shamir();
		my $counts = _guide_security_share_counts();
		return $answer->('No house-key shares are configured.')
			unless $policy || $counts->{'has_set'};
		my @parts;
		push @parts, $policy
			? ('split ' . $policy->{'k'} . ' of ' . $policy->{'n'} . ' shares')
			: 'a share split with no surviving policy row';
		push @parts, $counts->{'held'} . ' share' . ($counts->{'held'} == 1 ? '' : 's')
			. ' held by devices in the current set';
		push @parts, $counts->{'holders'} . ' paired device' . ($counts->{'holders'} == 1 ? '' : 's')
			. ' can hold a share';
		push @parts, $counts->{'open'} . ' open share request' . ($counts->{'open'} == 1 ? '' : 's')
			. ' asking for shares now' if $counts->{'open'};
		return $answer->('House-key shares: ' . join('; ', @parts)
			. '. The share values themselves are never read here.');
	}

	if ($mode eq 'lockdown') {
		my $active = eval { &subs::lockdown_active() } ? 1 : 0;
		my $enemies = eval { &subs::lockdown_enemy_apps() };
		my $n = (ref $enemies eq 'HASH') ? scalar(keys %{$enemies}) : 0;
		return $answer->('Lockdown is active, with ' . $n . ' enemy app' . ($n == 1 ? '' : 's')
			. ' present. Private things stay hidden until it lifts.')
			if $active;
		return $answer->('No lockdown is active.');
	}

	if ($mode eq 'counts') {
		my $devices = _guide_security_devices($args);
		my $pending = _guide_security_pending_requests({});
		my $contexts = _guide_security_contexts();
		my $policy = _guide_security_shamir();
		my $shares = _guide_security_share_counts();
		my @parts;
		push @parts, scalar(@{$devices}) . ' paired device' . (@{$devices} == 1 ? '' : 's');
		push @parts, scalar(@{$pending}) . ' device request' . (@{$pending} == 1 ? '' : 's') . ' waiting';
		push @parts, scalar(@{$contexts}) . ' padlock context' . (@{$contexts} == 1 ? '' : 's');
		push @parts, $shares->{'held'} . ' active share' . ($shares->{'held'} == 1 ? '' : 's') . ' held'
			if $policy || $shares->{'has_set'};
		push @parts, _guide_security_setting_present('recovery') ? 'a recovery code is set' : 'no recovery code is set';
		return $answer->('Security counts: ' . join('; ', @parts) . '.');
	}

	# status: one bounded line - lock state on this device, lockdown,
	# paired and waiting counts, recovery presence.
	my $lock = _guide_security_house_lock($device);
	my $lockdown = eval { &subs::lockdown_active() } ? 1 : 0;
	my $devices = _guide_security_devices($args);
	my $pending = _guide_security_pending_requests({});
	my @parts;
	push @parts, _guide_security_lock_part($lock);
	push @parts, $lockdown ? 'a lockdown is active' : 'no lockdown is active';
	push @parts, scalar(@{$devices}) . ' paired device' . (@{$devices} == 1 ? '' : 's');
	push @parts, scalar(@{$pending}) . ' device request' . (@{$pending} == 1 ? '' : 's') . ' waiting';
	push @parts, _guide_security_setting_present('recovery') ? 'a recovery code is set' : 'no recovery code is set';
	return $answer->('Security: ' . join('; ', @parts) . '.');
}

# Read-only security summary for the native Security screen. The fingerprint
# gate comes first, before any source is read: a locked answer carries no
# data. When open, each item is one label and value from the same helpers the
# spoken answer uses.
sub security_overview {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	unless (_guide_security_private_open($args)) {
		return { ok => 1, locked => 1, items => [], reason => _guide_security_locked_speech() };
	}
	my $device = _guide_security_device($args);
	my $lock = _guide_security_house_lock($device);
	my $devices = _guide_security_devices($args);
	my $pending = _guide_security_pending_requests({});
	my $lockdown = eval { &subs::lockdown_active() } ? 1 : 0;
	my $policy = _guide_security_shamir();
	my $shares = _guide_security_share_counts();
	my $rotation = _guide_security_rotation();
	my $last = $rotation->{'last'};
	my $rotation_text = $rotation->{'pending'}
		? ('pending (' . ($rotation->{'phase'} // 'unknown') . ')')
		: ($last && ($last->{'at'} // 0) > 0 ? 'last ' . _guide_security_when($last->{'at'}) : 'never');
	my @items = (
		{ key => 'lock', label => 'House lock', value => _guide_security_lock_part($lock) },
		{ key => 'lockdown', label => 'Lockdown', value => $lockdown ? 'active' : 'none' },
		{ key => 'devices', label => 'Paired devices', value => sprintf('%d', scalar @{ ref $devices eq 'ARRAY' ? $devices : [] }) },
		{ key => 'pending', label => 'Waiting requests', value => sprintf('%d', scalar @{ ref $pending eq 'ARRAY' ? $pending : [] }) },
		{ key => 'recovery', label => 'Recovery code', value => _guide_security_setting_present('recovery') ? 'set' : 'not set' },
		{ key => 'shares', label => 'Key shares', value => sprintf('%d held, %d holders', $shares->{'held'} || 0, $shares->{'holders'} || 0)
			. ($policy ? sprintf(' (%d of %d)', $policy->{'k'}, $policy->{'n'}) : '') },
		{ key => 'rotation', label => 'Key rotation', value => $rotation_text },
	);
	return { ok => 1, locked => 0, items => \@items };
}

1;

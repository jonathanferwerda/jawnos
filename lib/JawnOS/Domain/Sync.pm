#!/usr/bin/perl
package subs;

# Sync: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Crypt::Simple;
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Sereal::Decoder qw(decode_sereal);
use Sereal::Encoder qw(encode_sereal);
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $device;
our %m;
our $log;
our %note_cipher_specs;
our %note_key_material;
# Whether one standard can be sealed and opened again on this machine. The
# in-process families answer from the table; the openssl-only ones are probed
# once (a tiny round trip) and memoised for the life of the worker.
our %note_standard_supported;

# Streams that ride along with any planned pull but never start one. A table
# whose rows change constantly - the phone's measures, the network inventory,
# the locator ledger - would otherwise take the single mobile slot on every
# pass and the person's appointments would wait behind it. `ai_house` was the
# first of these (its own row differs from every peer's by design, 2026-11-05);
# the bookkeeping tables joined it after a phone's pass spent six slots on them
# and the laptop sat nine minutes behind the phone (2026-11-16). `window_events`
# is the desktop's focus/blur stream, written constantly by every device, and
# would otherwise take the single mobile slot or trigger a pull on every pass.
# They still travel: sync_rows_pull includes every carry table in a planned pull.
sub sync_carry_tables {
	return [ qw(
		continent ai_balance_reading ai_budget ai_jobs ai_house notifications
		numbering paired_devices routers scan_house where_calls where_feedback
		code_index_calls mcp_calls window_events clothesline_opens clothesline_hangs
		power_bucket
	) ];
}

sub sync_plan {
	my ($mine, $theirs, $above, $seen, $bands) = @_;
	return undef unless ref $mine eq 'HASH' && ref $theirs eq 'HASH';
	$seen ||= {};
	my %plan;
	my %carry_only = map { $_ => 1 } @{ &sync_carry_tables() };
	foreach my $t ( keys %{$theirs} ) {
		next if $carry_only{$t};
		my $a = $mine->{$t} || {};
		my $b = $theirs->{$t} || {};
		my ($ac, $bc) = (($a->{'count'} || 0) + 0, ($b->{'count'} || 0) + 0);
		my ($as, $bs) = (($a->{'sum'} || 0) + 0, ($b->{'sum'} || 0) + 0);
		my ($am, $bm) = (($a->{'max'} || 0) + 0, ($b->{'max'} || 0) + 0);
		next if $ac == $bc && $as == $bs && $am == $bm;
		# The picture we last reconciled with this peer. An unchanged picture is
		# skipped outright; when it has moved, the *change* is measured against
		# this baseline, not against our own table. Comparing with our table made
		# a peer that holds fewer rows (the union already landed here) look
		# divergent on every write forever: the count difference never matched
		# the rows above our newest, so every appointment asked for the whole
		# 110k-row table again.
		my $s = $seen->{$t};
		my $seen_count = (ref $s eq 'HASH') ? ($s->{'count'} || 0) : 0;
		my $seen_sum = (ref $s eq 'HASH') ? ($s->{'sum'} || 0) : 0;
		my $seen_max = (ref $s eq 'HASH') ? ($s->{'max'} || 0) : 0;
		my $seen_full = (ref $s eq 'HASH' && $s->{'full'}) ? 1 : 0;
		# Settings are judged on their own terms. The durable count is not
		# comparable with our table - the merge stores a peer's values under the
		# local device class, so the two counts differ permanently - and comparing
		# them either suppressed a real change or asked for the whole table. Judge
		# this table only against the peer's own last reconciled picture.
		if ($t eq 'settings_durable') {
			next if ref $s eq 'HASH' && $seen_full && $s->{'seen_at'}
				&& $seen_count == $bc
				&& $seen_sum == $bs
				&& $seen_max == $bm;
			my $since;
			if ($bm > $am) {
				# A forward delta names its rows exactly; no map needed.
				$since = $am;
			}
			elsif (!$seen_full) {
				# Never reconciled whole: ask for the whole picture. The pull stores the
				# peer's map and reads only the bands that differ, so this is a band walk,
				# not a whole-table copy.
				$since = 0;
			}
			elsif (ref $s eq 'HASH' && ref $s->{'buckets'} eq 'HASH' && scalar keys %{ $s->{'buckets'} }) {
				# A baseline map lets the pull read only the bands that moved.
				$since = 0;
			}
			else {
				# Reconciled before this code could store a map. A peer that can answer
				# one is asked for the whole picture so the pull can localise it; an
				# older peer gets a bounded window, which is the safe answer.
				$since = $bands ? 0 : $am - 600000;
			}
			$plan{'settings'} = $since;
			next;
		}
		# Skip an unchanged picture only when the pull that recorded it proved it
		# held every peer row (`seen_at` marks an entry written by the completion
		# check). An older entry has no such proof: it may be the stale baseline of
		# a short pull, and skipping it is how a gap in `people` stayed invisible
		# for days (2026-11-05). Re-examine it once; the completion check then
		# either repairs it or stamps the proof.
		next if ref $s eq 'HASH' && $seen_full && $s->{'seen_at'}
			&& $seen_count == $bc
			&& $seen_sum == $bs
			&& $seen_max == $bm;
		# appointment_log is an append-only change log: when the peer holds rows
		# above our newest, those are the lines we missed - read from the
		# watermark directly, not the whole log. An older row a peer wrote while
		# offline still goes through the hourly band map below.
		if ($t eq 'appointment_log' && $bm > $am) {
			$plan{$t} = $am;
			next;
		}
		my $since;
		# A small divergence is not worth copying a whole table: the watermark
		# catches new rows, and a migration (full=1) or the nightly pass can
		# reconcile the few old ones later. 500 rows is a guard, not a rule.
		my $small = 500;
		# The peer's rows above our newest are a clean forward delta only when they
		# account for the whole difference. The handshake's `above` counts them at
		# the cut this machine sent, so what is left (total minus above) is what the
		# peer holds at or below our newest. Equal to ours means the delta is the
		# whole story; otherwise an old row is hiding under the watermark and only
		# a band walk can name it. Without `above` the watermark keeps its old
		# authority.
		my $above_count = (ref $above->{$t} eq 'HASH') ? ($above->{$t}->{'count'} || 0) : undef;
		my $above_sum = (ref $above->{$t} eq 'HASH') ? ($above->{$t}->{'sum'} || 0) : undef;
		my $delta_whole = 0;
		if ($bm > $am) {
			$delta_whole = (!defined $above_count || (($bc - $above_count) == $ac && ($bs - $above_sum) == $as)) ? 1 : 0;
		}
		# Watermark first: anything newer than our newest row is a forward delta,
		# whatever the handshake's above-count says. The count is advisory and can
		# be zero while the peer plainly holds a newer row.
		if ($bm > $am) {
			# A delta that leaves an old row behind is read by band instead, so the
			# newer rows and the missed one arrive in the same pull.
			$since = ($bands && !$delta_whole) ? 0 : $am;
		}
		# A peer that can answer a band map is asked to localise whatever the
		# watermark cannot name - including the handful of old rows the small-gap
		# guard used to leave behind forever. One sealed map request names the
		# blocks that moved, so this costs a band, not the whole table.
		elsif ($bands) {
			$since = 0;
		}
		# An older peer cannot localise. The peer is behind or level and holds no
		# more rows than we do, so there is nothing the watermark can name; do not
		# rebuild the table for it.
		elsif ($bm <= $am && $bc <= $ac) {
			next;
		}
		# It holds a few more rows and the gap is small. A full copy of 110k rows
		# to find a handful is what ran the CPU hot every few minutes.
		elsif ($bm <= $am && ($bc - $ac) <= $small) {
			next;
		}
		# A real gap we have never read whole: read it once. The flag then
		# makes the cheap paths above the rule.
		elsif (!$seen_full) {
			$since = 0;
		}
		# Its newest is recent: a bounded window covers rows written a few seconds
		# below our max by a concurrent writer, without the full table.
		elsif ($bm >= $am - 600000) {
			$since = $am - 600000;
		}
		else {
			$since = 0;
		}
		my $key = ($t eq 'settings_durable') ? 'settings' : $t;
		$plan{$key} = $since;
	}
	return \%plan;
}

sub sync_plan_step {
	# One table per pass, when the caller asks for it. A phone or tablet that was
	# handed a nine-table plan merged all nine in one request and held the gauge
	# hot for most of a minute. The digests are recomputed on the next handshake,
	# so a table left out here is deferred, not lost; the pass stays short.
	#
	# Deferred is not starved: when a table is written to constantly (the phone's
	# appointment measures), alphabetical order would hand it the slot on every
	# pass and every other table would wait forever. Rotate by the oldest
	# reconciled picture instead (`seen_at`), so each divergent table gets its
	# turn. A plan with no history keeps the stable alphabetical order.
	#
	# `warehouse` is the exception: it changes rarely and the person expects the
	# stock to move as soon as it does, so when it is in the plan it takes the
	# slot ahead of the rotation. It leaves the plan as soon as it is reconciled,
	# so the appointment stream resumes on the next pass.
	#
	# `priority` is the table a peer's announcement named (a photo write names
	# `appointments`). It takes the slot ahead of the rotation only when it is
	# genuinely in the plan and is itself the oldest table waiting (or ties for
	# oldest): a constant stream of appointment hints must not starve mailbox or
	# any other table on the one-table phone cap. On a fresh plan (every stamp 0)
	# the hint still breaks the tie, so the first photo keeps its turn.
	my ($plan, $max, $seen, $priority) = @_;
	return {} unless ref $plan eq 'HASH';
	return $plan unless defined $max && $max > 0;
	my $stamp = sub {
		my ($t) = @_;
		my $k = ($t eq 'settings') ? 'settings_durable' : $t;
		return (ref $seen eq 'HASH' && ref $seen->{$k} eq 'HASH') ? ($seen->{$k}->{'seen_at'} || 0) : 0;
	};
	my $oldest;
	foreach my $t ( keys %{$plan} ) {
		my $at = $stamp->($t);
		$oldest = $at if !defined $oldest || $at < $oldest;
	}
	my %rank = ( warehouse => 0 );
	$rank{$priority} = -1
		if defined $priority && $priority =~ /^[a-z_]+$/ && exists $plan->{$priority}
			&& defined $oldest && $stamp->($priority) <= $oldest;
	my @tables = sort {
		($rank{$a} // 1) <=> ($rank{$b} // 1)
			|| $stamp->($a) <=> $stamp->($b)
			|| $a cmp $b
	} keys %{$plan};
	return $plan if @tables <= $max;
	my %step;
	$step{$_} = $plan->{$_} for @tables[0 .. $max - 1];
	return \%step;
}

# A media write announces the row's own server_time and table. If that row sits
# below the puller's watermark, the normal forward delta and the band-union test
# can both skip it. The announce turns into a small cut just below the row, so
# the next pull reads that band even when the table's newest row is older than
# the puller's. Returns the plan and whether the hint applied.
sub sync_row_hint {
	my ($plan, $hint) = @_;
	$plan = {} unless ref $plan eq 'HASH';
	return ($plan, 0) unless defined $hint && length $hint;
	my ($table, $at) = split /\t/, $hint, 2;
	return ($plan, 0) unless defined $table && $table =~ /^[a-z_]+$/
		&& defined $at && $at =~ /^\d+$/ && $at > 0;
	my $cut = $at - 1;
	$plan->{$table} = $cut if !defined $plan->{$table} || $plan->{$table} > $cut;
	return ($plan, 1);
}

sub sync_map_encode {
	my ($map) = @_;
	return '' unless ref $map eq 'HASH';
	return join ',', map { $_ . ':' . int($map->{$_} || 0) }
		sort grep { /^[A-Za-z0-9_]+$/ } keys %{$map};
}

sub sync_map_decode {
	my ($text) = @_;
	my %map;
	return \%map unless defined $text && length $text;
	foreach my $pair ( split /,/, $text ) {
		my ($t, $v) = split /:/, $pair, 2;
		next unless defined $t && $t =~ /^[A-Za-z0-9_]+$/;
		next unless defined $v && $v =~ /^[0-9]+$/;
		$map{$t} = $v + 0;
	}
	return \%map;
}

sub sync_job_start {
	my ($data) = @_;
	$data ||= {};
	my $uuid = $data->{'uuid'} || &random_string_creator(24);
	my $now = &rightNow();
	# `peer` is an identity, not a route. Labeling a job with the address it
	# dialled splits one machine into a new peer whenever DHCP moves it, and
	# sync_stalled (which groups by `peer`) then treats a retired address's
	# failure as a different peer's. A caller that knows the signatorial labels
	# the job with its eight-char prefix (the banded path's convention); the
	# address rides in the note. A caller with no signatorial (a manual pull by
	# ip) keeps the address as the label.
	my $peer = $data->{'peer'} || '';
	$peer = substr($data->{'signatorial'}, 0, 8) if length($data->{'signatorial'} || '');
	&db_query('delete from sync_jobs where cast(updated as integer) < ?', $now - 86400000);
	&db_query('insert or replace into sync_jobs (uuid,direction,peer,phase,current,total,state,note,steps,started,updated) values (?,?,?,?,?,?,?,?,?,?,?)',
		$uuid, ($data->{'direction'} || ''), $peer, ($data->{'phase'} || 'starting'),
		($data->{'current'} || 0), ($data->{'total'} || 0), ($data->{'state'} || 'running'),
		($data->{'note'} || ''), '[]', $now, $now);
	return $uuid;
}

sub sync_job_step {
	my ($uuid, $key, $data) = @_;
	return unless $uuid && defined $key && $key ne '';
	$data ||= {};
	my $result = &db_query('select steps from sync_jobs where uuid = ?', $uuid);
	my $row = $result ? ($result->hashes->[0] || {}) : {};
	my $steps = eval { decode_json($row->{'steps'} || '[]') } || [];
	my ($step) = grep { ref $_ eq 'HASH' && ($_->{'key'} || '') eq $key } @{$steps};
	unless ($step) {
		$step = { key => $key, label => $key, current => 0, total => 0, state => 'running', note => '' };
		push @{$steps}, $step;
	}
	foreach my $k ( qw/label current total state note/ ) {
		$step->{$k} = $data->{$k} if exists $data->{$k};
	}
	&db_query('update sync_jobs set steps = ?, phase = ?, updated = ? where uuid = ?',
		encode_json($steps), ($data->{'label'} || $step->{'label'} || $key), &rightNow(), $uuid);
	return $step;
}

# A tree that dies mid-pull leaves its job row 'running': only a clean
# Jawn::SyncJob exit writes the final state, and a SIGKILL or a tree restart
# skips it. At boot no worker from the old tree can still own a job, so age out
# the plainly abandoned ones. The 30-minute bound matches the remote_upgrade
# lock, so a genuinely long pull is not cut short if its owner somehow survived.
sub sync_jobs_reap {
	my ($age_ms, $direction, $note) = @_;
	$age_ms = 30 * 60 * 1000 unless defined $age_ms && $age_ms =~ /^\d+$/;
	$note = 'interrupted by restart' unless defined $note && $note ne '';
	my $now = &rightNow();
	my $cut = $now - $age_ms;
	my @where = ('state = ?', 'cast(updated as integer) < ?');
	my @args = ('running', $cut);
	if (defined $direction && $direction ne '') {
		push @where, 'direction = ?';
		push @args, $direction;
	}
	my $scope = join ' and ', @where;
	my $result = &db_query("select count(*) as c from sync_jobs where $scope", @args);
	unless ($result) {
		# A missing database or table (a half-seeded first boot) must not take the
		# tree down: this runs from President.pl before any worker exists.
		$log->error('sync_jobs_reap: sync_jobs is not readable; no jobs reaped') if $log;
		return 0;
	}
	my $row = $result->hashes->[0] || {};
	my $n = $row->{'c'} || 0;
	return 0 unless $n;
	# Leave `updated` alone: it is when the job last actually ran, and moving it to
	# now made a reaped job look like the newest activity in the panel.
	&db_query("update sync_jobs set state = ?, note = ? where $scope",
		'failed', $note, @args);
	return $n;
}

sub sync_job_finish {
	my ($uuid, $state, $note) = @_;
	return unless $uuid;
	$state ||= 'done';
	my $now = &rightNow();
	# Settle any bar still open, so a failed job does not leave a table reading
	# "running" in the panel after the dot has already shown a red cross.
	my $result = &db_query('select steps from sync_jobs where uuid = ?', $uuid);
	my $row = $result ? ($result->hashes->[0] || {}) : {};
	my $steps = eval { decode_json($row->{'steps'} || '[]') } || [];
	foreach my $step ( @{$steps} ) {
		next unless ref $step eq 'HASH';
		if (($step->{'state'} || '') eq 'running') {
			$step->{'state'} = $state;
			$step->{'current'} = $step->{'total'} if $state eq 'done';
		}
	}
	&db_query('update sync_jobs set state = ?, phase = ?, note = ?, steps = ?, current = total, updated = ? where uuid = ?',
		$state, $state, ($note || ''), encode_json($steps), $now, $uuid);
}

sub sync_job_list {
	my ($limit) = @_;
	$limit ||= 10;
	# A worker that died mid-sync leaves its row 'running'; after ten minutes
	# nobody is coming back for it, so show it as interrupted rather than a dot
	# that rings forever.
	&db_query(q{update sync_jobs set state = 'failed', phase = 'failed', note = 'interrupted' where state = 'running' and cast(updated as integer) < ?}, &rightNow() - 1800000);
	my $rows = [ @{ &db_query('select * from sync_jobs order by cast(updated as integer) desc limit ?', $limit)->hashes || [] } ];
	foreach my $r ( @{$rows} ) {
		$r->{'steps'} = eval { decode_json($r->{'steps'} || '[]') } || [];
		if (($r->{'total'} || 0) > 0) {
			$r->{'percent'} = int(($r->{'current'} || 0) / $r->{'total'} * 100);
		}
		elsif (scalar @{ $r->{'steps'} }) {
			# A serve job counts progress in its steps (one per table) rather
			# than in current/total, which belongs to the pull's table count.
			my $done = grep { ($_->{'state'} || '') eq 'done' } @{ $r->{'steps'} };
			$r->{'percent'} = int(($done / scalar(@{ $r->{'steps'} })) * 100);
		}
		else {
			$r->{'percent'} = (($r->{'state'} || '') eq 'done') ? 100 : 0;
		}
		$r->{'percent'} = 100 if $r->{'percent'} > 100;
	}
	return $rows;
}

sub sync_job_active {
	my ($limit) = @_;
	return [ grep { ($_->{'state'} || '') eq 'running' } @{ &sync_job_list($limit || 4) } ];
}

# One line for the System card: the newest sync job, how many rows it has
# moved, and how long the rest should take at that job's own pace.
#
# Rows come from the job's per-table steps. The `merge` step is the pull's
# overall marker and carries no count of its own, so it is skipped - summing it
# would count the same work twice. Time left is the only figure not stored in
# the database; it is derived from this job's own elapsed time and rows, never
# carried across jobs, so a machine that was busy a minute ago cannot make the
# next pull look slow or quick before it has moved anything.
sub sync_progress {
	my $jobs = &sync_job_list(1);
	my $job = $jobs->[0] || {};
	my $now = &rightNow();
	my ($rows, $total, $tables) = (0, 0, 0);
	foreach my $step ( @{ $job->{'steps'} || [] } ) {
		next unless ref $step eq 'HASH';
		next if ($step->{'key'} || '') eq 'merge';
		$tables++;
		$rows += ($step->{'current'} || 0) + 0;
		$total += ($step->{'total'} || 0) + 0;
	}
	my $state = $job->{'state'} || '';
	my $started = ($job->{'started'} || 0) + 0;
	my $updated = ($job->{'updated'} || 0) + 0;
	my $elapsed = ($started && $updated > $started) ? ($updated - $started) / 1000 : 0;
	# A rate measured over less than a second is noise, not a pace.
	my $rate = ($elapsed >= 1 && $rows > 0) ? $rows / $elapsed : 0;
	my $left = ($state eq 'running' && $rate > 0 && $total > $rows)
		? int(($total - $rows) / $rate + 0.5)
		: undef;
	return {
		active => ($state eq 'running') ? 1 : 0,
		known => $job->{'uuid'} ? 1 : 0,
		state => $state,
		direction => $job->{'direction'} || '',
		peer => $job->{'peer'} || '',
		note => $job->{'note'} || '',
		tables => $tables,
		rows => $rows,
		total => $total,
		rate => $rate,
		eta => $left,
		# Seconds since the job last moved: the card says "done 20s ago" rather
		# than inventing an estimate for a job that has already finished.
		age => $updated ? int(($now - $updated) / 1000) : undef,
	};
}

# The offline UI state of this machine on the sync rail, in the same vocabulary
# as the jawnql leaf (`OfflineState`: synced/offline/pending/conflict), so the
# app shows one meaning whether rows moved through jawnql or the signed peer
# rail. Conflicts win over offline/pending so a fork is never hidden behind a
# later successful sync; offline beats pending because nothing can move.
#   hub_reachable - the saved hub (when one is set) is active and not shunned;
#                   with no saved hub, any active unshunned peer can carry rows.
#   pending       - active peers holding a sync_backoff brake: changes made here
#                   are waiting for the next pull to take them.
#   conflicts     - durable conflict records the rail has written (sync_log).
sub sync_offline_state {
	my ($opts) = @_;
	$opts ||= {};
	my $self = &subs::signatorial_designer();
	my $peers = &db_select('remote_machines')->hashes || [];
	my @live;
	foreach my $rm ( @{$peers} ) {
		next unless $rm->{'signatorial'};
		next if $rm->{'signatorial'} eq $self;
		next if &subs::device_identity_shunned(signatorial => $rm->{'signatorial'}, uuid => $rm->{'uuid'}, peer_uuid => $rm->{'uuid'}, machine_uuid => $rm->{'uuid'}, mac => $rm->{'mac'});
		next unless (($rm->{'connection'} || '') eq 'active');
		push @live, $rm;
	}
	my $hub = defined $opts->{'hub'} ? $opts->{'hub'} : (&setting_grabber({ app => '__president', setting => 'sync_hub' }) || '');
	my $hub_reachable;
	if (defined $hub && length $hub) {
		$hub_reachable = (grep { ($_->{'signatorial'} || '') eq $hub } @live) ? 1 : 0;
	}
	else {
		$hub_reachable = scalar @live ? 1 : 0;
	}
	$hub_reachable = $opts->{'hub_reachable'} ? 1 : 0 if exists $opts->{'hub_reachable'};
	my $pending = 0;
	foreach my $rm ( @live ) {
		$pending++ if &sync_backoff_active($rm->{'signatorial'});
	}
	$pending = $opts->{'pending'} + 0 if defined $opts->{'pending'};
	my $conflicts;
	if (defined $opts->{'conflicts'}) {
		$conflicts = $opts->{'conflicts'} + 0;
	}
	else {
		my $row = &db_query(q{select count(*) as c from sync_log where scope = ?}, 'conflict')->hashes->[0] || {};
		$conflicts = ($row->{'c'} || 0) + 0;
	}
	my ($code, $label);
	if ($conflicts > 0) {
		$code = 'conflict';
		$label = $conflicts . ' conflict(s) to review — ' . $pending . ' change(s) waiting';
	}
	elsif (!$hub_reachable) {
		$code = 'offline';
		$label = $pending
			? 'offline — ' . $pending . ' change(s) saved on this device'
			: 'offline — no changes waiting';
	}
	elsif ($pending > 0) {
		$code = 'pending';
		$label = $pending . ' change(s) waiting to sync';
	}
	else {
		$code = 'synced';
		$label = 'all changes synced';
	}
	return {
		code => $code,
		label => $label,
		pending => $pending,
		conflicts => $conflicts,
		hub_reachable => $hub_reachable ? 1 : 0,
	};
}

# The Manager panel's one-line badge for the same state: the stable code rides
# the element so CSS/JS can key on it and the human label is shown. The label
# holds only numbers and words, and is still escaped for markup safety.
sub sync_offline_state_html {
	my ($state) = @_;
	$state ||= &sync_offline_state();
	my $label = $state->{'label'} || '';
	$label =~ s/&/&amp;/g;
	$label =~ s/</&lt;/g;
	$label =~ s/>/&gt;/g;
	$label =~ s/"/&quot;/g;
	return '<div class="sync_offline_state" data-state="' . ($state->{'code'} || 'synced') . '">' . $label . '</div>';
}

{
	package Jawn::SyncJob;
	sub new { my ($class, $uuid) = @_; return bless { uuid => $uuid, done => 0 }, $class; }
	sub done { my ($self, $state, $note) = @_; $state ||= 'done'; $self->{'state'} = $state; &subs::sync_job_finish($self->{'uuid'}, $state, $note); $self->{'done'} = 1; }
	sub DESTROY { my $self = shift; &subs::sync_job_finish($self->{'uuid'}, 'failed', 'sync ended without a result') unless $self->{'done'}; }
}

# The peer picture we have already reconciled, per table. Storing it after a
# successful pull turns "this table diverges" into "this exact picture has
# already been read", so a peer that is merely behind us is not full-read every
# tick while a peer that changed (the offline row) is read once more.
# The seen picture carries a band map per big table (the hourly appointments and
# settings maps run to thousands of buckets), so it is ~1 MB. The reconnector
# decodes one per peer on every pass just to read the digest fields: JSON's
# pure-Perl decoder cost ~0.36s per MB, which was ~1.4s CPU per pass. Sereal is
# ~20x cheaper to decode (and ~10x to encode). Base64 wraps it so the cache text
# has no NULs for an older DBD to truncate at. Rows written before the marker
# are JSON (or raw Sereal from even older builds); both still read.
my $SYNC_SEEN_PREFIX = 'S1:';
my $sync_seen_encode = sub {
	my ($map) = @_;
	my $blob = eval { encode_sereal($map) };
	return encode_json($map) unless defined $blob && length $blob;
	return $SYNC_SEEN_PREFIX . encode_base64($blob, '');
};
my $sync_seen_decode = sub {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	if (index($text, $SYNC_SEEN_PREFIX) == 0) {
		my $raw = eval { decode_base64(substr($text, length $SYNC_SEEN_PREFIX)) };
		return undef unless defined $raw && length $raw;
		my $d = eval { decode_sereal($raw) };
		return ref $d eq 'HASH' ? $d : undef;
	}
	my $d = eval { decode_json($text) };
	return $d if ref $d eq 'HASH';
	my $old = eval { decode_sereal($text) };
	return (ref $old eq 'HASH') ? $old : undef;
};

sub sync_seen_get {
	my ($peer) = @_;
	return {} unless $peer;
	my $row = &db_query('select data from cache where context = ? and subcontext = ? order by cast(server_time as integer) desc limit 1', 'sync_seen', $peer)->hashes->[0];
	return {} unless $row && $row->{'data'};
	return $sync_seen_decode->($row->{'data'}) || {};
}

sub sync_seen_set {
	my ($peer, $digest) = @_;
	return unless $peer && ref $digest eq 'HASH';
	my $dev = &device_setter();
	my $now = &rightNow();
	# Merge, do not replace. A caller hands over only the tables this pull
	# actually examined; every other table keeps the picture (and the
	# `seen_at` that drives the cap rotation) it already had. Stamping all of
	# them would make a table that was never read look freshly reconciled.
	my $prior = &sync_seen_get($peer);
	my %merged = map { $_ => $prior->{$_} } grep { ref $prior->{$_} eq 'HASH' } keys %{$prior};
	foreach my $t ( keys %{$digest} ) {
		next unless ref $digest->{$t} eq 'HASH';
		$merged{$t} = { %{ $digest->{$t} }, seen_at => $now };
	}
	# Base64-wrapped Sereal, not raw Sereal (whose header NUL an older DBD binds at,
	# truncating the map) and not JSON (which cost a third of a second to decode
	# per peer per handshake). See $sync_seen_encode/$sync_seen_decode.
	&db_query('delete from cache where app = ? and context = ? and subcontext = ? and device = ?', '__president', 'sync_seen', $peer, $dev);
	&db_insert('cache', {
		app => '__president',
		context => 'sync_seen',
		subcontext => $peer,
		data => $sync_seen_encode->(\%merged),
		timestamp => $now,
		server_time => $now,
		warranty => &ago_calc('-10d', $now),
		device => $dev,
		uuid => &random_string_creator(25)
	});
}

# Do we hold every row the peer's band map names? A peer that is merely behind
# us has no band we lack; a peer holding a row we missed names it. Equality is
# too strict here - after a pull we may hold the union (the peer is behind)
# without having missed anything, and re-reading its bands every tick is the
# CPU burn the band walk was built to avoid. So compare per band, in the
# direction that matters: the peer's rows must all be present, and its newest
# must not be above ours.
sub sync_bands_complete {
	my ($table, $map) = @_;
	return 1 unless ref $map eq 'HASH' && ref $map->{'buckets'} eq 'HASH';
	# An appointment's server_time is not comparable across machines after a
	# re-stamp: the same row can sit in a different hour on each side, so a band
	# count never matches even when every row is held. Judge this table by the
	# number of rows alone, or a completed whole-table read is never recorded as
	# reconciled and the next tick reads all ~121k rows again.
	if (($table // '') eq 'appointments') {
		my $want = 0;
		foreach my $b ( keys %{ $map->{'buckets'} } ) {
			my $p = $map->{'buckets'}->{$b};
			$want += ($p->{'count'} || 0) + 0 if ref $p eq 'HASH';
		}
		my $local = eval { &sync_table_digest('appointments') } || {};
		return (($local->{'count'} || 0) + 0) >= $want ? 1 : 0;
	}
	my $local = eval { &sync_table_buckets($table, $map->{'band'}) } || {};
	my $lb = (ref $local eq 'HASH' && ref $local->{'buckets'} eq 'HASH') ? $local->{'buckets'} : {};
	foreach my $b ( keys %{ $map->{'buckets'} } ) {
		my $p = $map->{'buckets'}->{$b};
		next unless ref $p eq 'HASH';
		my $l = $lb->{$b};
		return 0 unless ref $l eq 'HASH';
		my ($pc, $lc) = (($p->{'count'} || 0) + 0, ($l->{'count'} || 0) + 0);
		my ($ps, $ls) = (($p->{'sum'} || 0) + 0, ($l->{'sum'} || 0) + 0);
		my ($pm, $lm) = (($p->{'max'} || 0) + 0, ($l->{'max'} || 0) + 0);
		return 0 if $pc > $lc;                              # a peer row we do not hold
		return 0 if $pm > $lm;                              # ...or only an older one
		return 0 if $pc == $lc && ($ps != $ls || $pm != $lm); # different rows, same count
		return 0 if $ps > $ls;                              # the peer's rows are newer
	}
	return 1;
}

# The whole-table fallback, for a read that had no band map to compare (the map
# request failed and the table was read whole): then equality is the test.
sub sync_table_complete {
	my ($table, $peer) = @_;
	return 1 unless ref $peer eq 'HASH';
	my $local = eval { &sync_table_digest($table) } || {};
	# The same count-only test as `sync_bands_complete`: appointments carry a
	# write time that a re-stamp made machine-specific, so sum and max can never
	# agree even when both sides hold the same rows.
	if (($table // '') eq 'appointments') {
		return (($local->{'count'} || 0) + 0) >= (($peer->{'count'} || 0) + 0) ? 1 : 0;
	}
	return (($local->{'count'} || 0) + 0) == (($peer->{'count'} || 0) + 0)
		&& (($local->{'sum'} || 0) + 0) == (($peer->{'sum'} || 0) + 0)
		&& (($local->{'max'} || 0) + 0) == (($peer->{'max'} || 0) + 0) ? 1 : 0;
}

# A peer that told us it was busy gets a short rest instead of being asked again
# on every tick. The cache is machine-local (and forbidden from the export).
# How long a peer's rest still holds, in ms: 0 when it is not braked.
sub sync_backoff_remaining {
	my ($peer) = @_;
	return 0 unless $peer;
	my $row = &db_query('select server_time from cache where context = ? and uuid = ? order by cast(server_time as integer) desc limit 1', 'sync_backoff', $peer)->hashes->[0];
	return 0 unless $row;
	my $left = (0 + ($row->{'server_time'} || 0)) - &rightNow();
	return $left > 0 ? $left : 0;
}

sub sync_backoff_active {
	return &sync_backoff_remaining($_[0]) ? 1 : 0;
}

# The reconnector brakes a peer for 120 s (busy) or 300 s (failed), and the kick
# exists to drop exactly those. A brake reaching further than this is a
# deliberate hold - a peer kept away while its rows are put right - not a
# symptom, so the kick names it and leaves it for --force.
my $SYNC_BRAKE_KICK_HORIZON = 600_000;

sub sync_backoff_set {
	my ($peer, $seconds) = @_;
	return unless $peer;
	&db_query('delete from cache where context = ? and uuid = ?', 'sync_backoff', $peer);
	&db_query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)', $peer, 'sync_backoff', '__president', &rightNow() + ($seconds || 120) * 1000, &rightNow());
}

sub sync_backoff_clear {
	my ($peer) = @_;
	return unless $peer;
	&db_query('delete from cache where context = ? and uuid = ?', 'sync_backoff', $peer);
}

# A whole-table row read can outlast a restart. The batch cursor is the rowid of
# the last row the peer sent, and the row stream is ordered by rowid, so the
# cursor names exactly the rows already merged. Remember it (machine-local: the
# cache is never exported) and continue after it when the same peer is read again
# with the same cut. Without this, a board that restarted every few minutes never
# finished its first 122k-row reconciliation: each pass began at row one and was
# killed before the end (2026-11-25).
#
# A marker older than the window is not trusted: a peer restored or rebuilt under
# it may hold the same rows at different rowids. The nightly full pull repairs
# that; the cursor only has to survive the restarts of a working day.
my $SYNC_RESUME_WINDOW = 6 * 60 * 60 * 1000;

sub sync_resume_get {
	my ($peer, $table, $cut) = @_;
	return undef unless defined $peer && length $peer && defined $table && length $table;
	my $slot = &subs::cache_get({ app => '__president', context => 'sync_resume', subcontext => $peer . '|' . $table });
	return undef unless ref $slot eq 'HASH';
	return undef unless defined $slot->{'after'} && $slot->{'after'} =~ /^\d+$/ && $slot->{'after'} > 0;
	return undef unless (($slot->{'cut'} // -1) + 0) == (($cut // -1) + 0);
	return undef if (&rightNow() - ($slot->{'updated'} || 0)) > $SYNC_RESUME_WINDOW;
	return $slot;
}

sub sync_resume_put {
	my ($peer, $table, $data) = @_;
	return 0 unless defined $peer && length $peer && defined $table && length $table;
	return 0 unless ref $data eq 'HASH';
	my $after = $data->{'after'} // '';
	return 0 unless $after =~ /^\d+$/ && $after > 0;
	return 0 unless (($data->{'total'} || 0) + 0) > 0;
	&subs::cache_set({ app => '__president', context => 'sync_resume', subcontext => $peer . '|' . $table }, {
		cut => ($data->{'cut'} || 0) + 0,
		after => $after,
		total => ($data->{'total'} || 0) + 0,
		watermark => ($data->{'watermark'} || 0) + 0,
		updated => &rightNow(),
	});
	return 1;
}

sub sync_resume_clear {
	my ($peer, $table) = @_;
	return 0 unless defined $peer && length $peer && defined $table && length $table;
	&subs::cache_delete({ app => '__president', context => 'sync_resume', subcontext => $peer . '|' . $table });
	return 1;
}

# A controller's automatic sync waits for its card. The card is the archive,
# and a pull that lands appointments, attachments and files on the eMMC before
# the card is mounted is on the wrong disk and can fill it. The first boot
# adopts the card and records it in config.json, so a board with no card (or a
# card the kernel has not mounted yet) holds the pass instead of pulling. A
# non-controller has no such rule: a laptop or server syncs as it always has.
#
# The root has to be on a device of its own. A card that failed to mount leaves
# its empty mountpoint on the eMMC, and a plain -d would call that ready; the
# device number is what tells the card from the directory that stands in for it.
sub sync_auto_hold {
	my ($data) = @_;
	$data ||= {};
	return undef unless ($data->{'device'} // '') eq 'controller';
	my $root = $data->{'archive_dir'} // '';
	return 'no archive card' unless length $root;
	return 'the archive card is not mounted'
		unless &archive_card_mounted($root, {
			device => $data->{'device'},
			archive_dev => $data->{'archive_dev'},
			root_dev => $data->{'root_dev'},
		});
	return undef;
}

# A sync pass starts at most one pull: the marker holds the slot until the
# forked child claims it. Roster order therefore decides who gets to sync, and
# a busy first peer (the laptop in daily use) takes every pass while a peer that
# has been behind for days never gets a turn. Order the pass by the last
# confirmed pull instead: the peer with the oldest watermark (or none at all)
# goes first. Ties are broken by signatorial so the order is stable.
sub sync_peer_order {
	my ($machines, $synced_at) = @_;
	$synced_at ||= {};
	my @allowed = grep {
		!&subs::device_identity_shunned(
			signatorial => $_->{'signatorial'}, uuid => $_->{'uuid'},
			peer_uuid => $_->{'uuid'}, machine_uuid => $_->{'uuid'}, mac => $_->{'mac'})
	} @{ $machines || [] };
	return [
		sort {
			($synced_at->{$a->{'signatorial'} || ''} || 0)
				<=> ($synced_at->{$b->{'signatorial'} || ''} || 0)
				|| (($a->{'signatorial'} || '') cmp ($b->{'signatorial'} || ''))
		} @allowed
	];
}

# This machine's pull marker. The value is either
#   running:<pid>   a forked pull that owns the work, or
#   running:claim   a caller's claim made just before it forks, or
#   <anything else> idle ('' or the panel's 'inactive').
# Mojo::IOLoop::subprocess forks on the next tick, not when subprocessor is
# called, so a claim is written before any child exists. If that tick never
# happens - a tree restart, a torn-down loop, a failed fork - the claim used to
# keep the marker looking like a live owner (it carried the caller's pid, and a
# long-lived worker's pid never dies), which blocked every automatic pull for
# the full thirty-minute bound and made the Upgrade button answer "already
# running". A claim now gets its own short bound; only a real pid, still alive,
# holds the long one.
sub remote_upgrade_marker_state {
	my ($value, $server_time, $now, $alive) = @_;
	$value = '' unless defined $value;
	$server_time = 0 unless defined $server_time && $server_time =~ /^\d+$/;
	$now = &rightNow() unless defined $now;
	my ($flag, $pid) = split /:/, $value, 2;
	$flag ||= '';
	$pid = '' unless defined $pid;
	my $is_pid = ($pid =~ /^\d+$/ && $pid > 1) ? 1 : 0;
	my $live = ($flag eq 'running' && $is_pid && $alive) ? 1 : 0;
	# 'claim' (or a bare 'running' from an older build) cannot be checked with
	# kill 0, so it is a claim with the short bound.
	my $claim = ($flag eq 'running' && !$is_pid) ? 1 : 0;
	my $age = $now - $server_time;
	my $bound = $claim ? 120000 : ($live ? 1800000 : 600000);
	my $busy = ($flag eq 'running' && ($claim || $live) && $age < $bound) ? 1 : 0;
	return {
		flag => $flag,
		pid => $pid,
		live => $live,
		claim => $claim,
		age => $age,
		bound => $bound,
		busy => $busy,
		value => $value,
		server_time => $server_time,
	};
}

sub remote_upgrade_lock_state {
	my $row = &db_query('select value,server_time from settings where app = ? and setting = ? order by cast(server_time as integer) desc limit 1', '__president', 'remote_upgrade')->hashes->[0] || {};
	my $value = $row->{'value'} || '';
	my ($flag, $pid) = split /:/, $value, 2;
	$flag ||= '';
	my $alive = ($flag eq 'running' && defined $pid && $pid =~ /^\d+$/ && $pid > 1 && kill(0, $pid)) ? 1 : 0;
	return &remote_upgrade_marker_state($value, $row->{'server_time'}, &rightNow(), $alive);
}

# A pull killed by an app update or a tree restart leaves this marker behind,
# and every peer then hears "merging" and skips this machine's newer rows until
# the age bound expires (the phone hid six appointments this way, 2026-10-31).
# At boot nothing from a previous life can still be pulling, so a marker that no
# live process owns may be dropped at once instead of waiting out the bound.
# A live pid, a fresh claim, or an empty marker keeps its place.
sub remote_upgrade_marker_reapable {
	my ($up) = @_;
	$up ||= {};
	return 0 unless length($up->{'value'} || '');
	return $up->{'busy'} ? 0 : 1;
}

# How long a blocked rail may sit before the scheduled kick touches it. This is
# a watchdog for a rail that is trying and failing, not a pull on a timer: a
# machine with nothing to fetch is healthy and must be left alone.
our $sync_stall_ms = 15 * 60 * 1000;
# The per-peer failure window is twice the kick interval. The scheduled kick
# runs every fifteen minutes, so a window the same length could miss a failure
# entirely: the 09:00 slot saw a pull claim the marker, and by the 09:15 slot
# the 08:59 failure was old enough to read as history (2026-11-19).
our $sync_stall_fail_ms = 2 * $sync_stall_ms;

# Name the reason the rail looks blocked, or '' when it is healthy. The four
# shapes sync_kick can repair are also the four signals here: a pull marker no
# live process owns, an orphaned running pull, an inactive saved hub, and a
# failed pull with no completed one after it. The last one is what catches a
# peer that keeps refusing the row stream - the old kick only nudged, so a
# failure/backoff cycle could repeat until someone noticed.
sub sync_stalled {
	my ($now) = @_;
	$now ||= &rightNow();
	my $cut = $now - $sync_stall_ms;
	my $fail_cut = $now - $sync_stall_fail_ms;

	# A pull in flight is not a stall, but it must not hide a different peer's
	# failed pull. The pass writes its claim before it forks, so the scheduled
	# kick runs in the same utility pass with a busy marker. Only the two
	# marker-shaped signals - a dead owner and an orphaned job - are withheld;
	# the hub and per-peer checks below still run.
	my $up = &remote_upgrade_lock_state();
	my $busy = $up->{'busy'} ? 1 : 0;
	if (!$busy) {
		if (length($up->{'value'} || '') && $up->{'age'} > $sync_stall_ms) {
			return 'a pull marker has had no live owner for ' . int($up->{'age'} / 60000) . 'm';
		}
		my $orphan = &db_query(q{select count(*) as c from sync_jobs where state = 'running' and cast(updated as integer) < ?}, $cut);
		return '' unless $orphan;
		my $orow = $orphan->hashes->[0] || {};
		return 'a pull job has been left running' if ($orow->{'c'} || 0) > 0;
	}

	# A saved hub the reconnector marks inactive keeps every non-server in hub
	# mode while the live peers are never dialled.
	my $saved = &setting_grabber({ app => '__president', setting => 'sync_hub' }) || '';
	if ($saved) {
		my ($hub) = grep { ($_->{'signatorial'} || '') eq $saved } @{ &db_select('remote_machines')->hashes || [] };
		return 'the saved hub is not active' if !$hub || (($hub->{'connection'} || '') ne 'active');
	}

	# A quiet rail has no peer whose last pull failed with no completed pull
	# after it, and is not a stall. Judge each peer on its own pair: a house-wide
	# newest-done test let one healthy machine hide a peer that kept failing, so
	# the scheduled kick never fired while that peer's rows never moved
	# (2026-11-16). `peer` is the eight-char signatorial when the job knew one
	# (sync_job_start), so a DHCP move does not split a peer into two groups;
	# older rows and a caller with only an address still group by that address.
	# Keep the failure window bounded too, but at twice the kick
	# interval so the next slot cannot miss a failure the previous one stepped
	# over: a failure from an hour ago on a machine that has been quiet since is
	# still history, not a live block.
	my $jobs = &db_query(q{
		select peer,
		       max(case when state = 'done' then cast(updated as integer) else 0 end) as done,
		       max(case when state = 'failed' then cast(updated as integer) else 0 end) as fail,
		       sum(case when state = 'running' then 1 else 0 end) as running
		  from sync_jobs
		 where direction = 'pull' and coalesce(peer, '') <> ''
		 group by peer
	})->hashes || [];
	my $blocked;
	foreach my $job ( @{$jobs} ) {
		# A peer pulling again is the retry the watchdog wanted, not a stall.
		# Guarding this here also keeps a busy marker from turning the retry
		# itself into the reason the kick fires.
		next if ($job->{'running'} || 0) > 0;
		my $last_done = ($job->{'done'} || 0) + 0;
		my $last_fail = ($job->{'fail'} || 0) + 0;
		next unless $last_fail > $last_done;
		next unless $last_fail >= $fail_cut;
		next if $last_done >= $cut;
		$blocked = $job;
		last;
	}
	# A half-seeded database must not take the controller down: with no job
	# history there is nothing to judge, so the watchdog stays quiet.
	return '' unless $blocked;
	my $last_done = ($blocked->{'done'} || 0) + 0;
	my $last_fail = ($blocked->{'fail'} || 0) + 0;
	my $note = length($blocked->{'peer'} || '') ? ' (' . substr($blocked->{'peer'}, 0, 40) . ')' : '';
	# A peer whose every pull has failed has no done row, so its done time is 0
	# and $now - 0 is not a duration. Say it never finished and when the last
	# failure was, instead of a nonsense decades-long minute count.
	return 'no pull has ever finished for this peer; last failure '
		. int(($now - $last_fail) / 60000) . 'm ago' . $note
		unless $last_done;
	return 'no pull has finished for ' . int(($now - $last_done) / 60000) . 'm since a failed one' . $note;
}

# Restart a sync rail that has stalled. Three things can hold it: a pull marker
# whose process died (cleared at once when no live owner holds it), a pull job
# row left running by a killed fork, and a per-peer backoff after a failed pull.
# A fourth pins the whole house: a saved hub the reconnector now marks inactive,
# which keeps every non-server in hub mode while the live peers are never
# dialled. Clear all of those and nudge the ordinary remote_machine_sync pass -
# it still owns last_run, so the panel's dot and effect line stay truthful.
# Returns one short line for the utility controller.
sub sync_kick {
	my ($opts) = @_;
	$opts ||= {};
	my $now = &rightNow();
	my @did;
	my $stall = '';
	# The scheduled job asks first: a quiet house is not a stalled one. The
	# manual CLI calls without this option, so it still kicks unconditionally.
	if ($opts->{'only_if_stalled'}) {
		$stall = &sync_stalled($now);
		return undef unless length $stall;
		push @did, $stall;
	}

	my $up = &remote_upgrade_lock_state();
	if (length($up->{'value'} || '') && &remote_upgrade_marker_reapable($up)) {
		&setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
		push @did, 'pull marker cleared';
	}

	# A live owner is doing work: its job row is young, and reaping it here
	# would mark a pull that is still running as abandoned. The scheduled kick
	# can now look past a busy marker at another peer's failure, so this guard
	# is what keeps that wider view from cutting the live pull short.
	my $reaped = $up->{'busy'} ? 0 : &sync_jobs_reap(600000, 'pull', 'sync kick: no pull owned it');
	push @did, $reaped . ' pull job(s) reaped' if $reaped;

	my $peers = &db_select('remote_machines')->hashes || [];
	my $cleared = 0;
	my @held;
	foreach my $rm ( @{$peers} ) {
		next unless $rm->{'signatorial'};
		next if &subs::device_identity_shunned(signatorial => $rm->{'signatorial'}, uuid => $rm->{'uuid'}, peer_uuid => $rm->{'uuid'}, machine_uuid => $rm->{'uuid'}, mac => $rm->{'mac'});
		# A failing peer's backoff is a brake, not a bug: leave an inactive peer
		# to the reconnector, and only drop the brake on one that is up.
		next unless (($rm->{'connection'} || '') eq 'active');
		# A brake past the horizon is a deliberate hold. Re-opening it here is
		# how one bad peer recirculated its rows to the whole house (2026-11-21).
		if (!$opts->{'force'} && &sync_backoff_remaining($rm->{'signatorial'}) > $SYNC_BRAKE_KICK_HORIZON) {
			push @held, $rm->{'signatorial'};
			next;
		}
		&sync_backoff_clear($rm->{'signatorial'});
		$cleared++;
	}
	push @did, 'backoff cleared for ' . $cleared . ' active peer(s)' if $cleared;
	push @did, scalar(@held) . ' deliberate backoff' . (scalar(@held) == 1 ? '' : 's') . ' left in place' if @held;

	my $saved = &setting_grabber({ app => '__president', setting => 'sync_hub' }) || '';
	if ($saved) {
		my ($hub) = grep { ($_->{'signatorial'} || '') eq $saved } @{$peers};
		if ($hub && &subs::device_identity_shunned(signatorial => $hub->{'signatorial'}, uuid => $hub->{'uuid'}, peer_uuid => $hub->{'uuid'}, machine_uuid => $hub->{'uuid'}, mac => $hub->{'mac'})) {
			&setting_setter({ app => '__president', setting => 'sync_hub', value => '' });
			push @did, 'shunned hub released';
		}
		elsif (!$hub || ($hub->{'connection'} || '') ne 'active') {
			&setting_setter({ app => '__president', setting => 'sync_hub', value => '' });
			push @did, 'inactive hub released';
		}
	}

	# The next utility tick reads this as a peer's "new rows" nudge and runs the
	# ordinary pass now; resetting the reconnect timer makes that pass probe the
	# peers instead of waiting for its ten-second guard.
	&setting_setter({ app => '__president', setting => 'remote_connect_timer', value => 0 });
	&cache_set({ app => '__president', context => 'remote_nudge', subcontext => 'pending' }, $now) unless $opts->{'no_nudge'};

	return scalar(@did) ? join('; ', @did) : 'nothing was holding it';
}

# --- durable deletion tombstones -------------------------------------------
# A deletion is permanent for any machine that has not yet seen it. Each
# tombstone carries a monotonic id; a machine only drops a tombstone once every
# remote machine has *confirmed* reading past it (sync_cursors), so a desktop
# left off for weeks still receives the whole backlog when it reconnects. The
# owner advances a reader's cursor only from the cursor that reader sends on its
# next request, so a lost response can never purge a deletion early.
sub tombstone_writer {
	my $data = shift;
	&db_insert('sync_log', {
		server_time => &subs::rightNow(),
		signatorial => &subs::signatorial_designer(),
		tbl => $data->{'table'},
		app => $data->{'app'},
		uuid => $data->{'uuid'},
		scope => $data->{'scope'},
		additional => (ref $data->{'additional'} ? encode_json($data->{'additional'}) : $data->{'additional'}),
	});
	return &tombstone_max();
}

sub tombstones_since {
	my $cursor = shift;
	$cursor = 0 unless defined $cursor && $cursor =~ /^[0-9]+$/;
	return &db_query('select * from sync_log where id > ? order by id asc', $cursor)->hashes || [];
}

sub tombstone_max {
	my $row = &db_query('select coalesce(max(id),0) as m from sync_log')->hashes->[0];
	return ($row->{'m'} || 0) + 0;
}

# Drop tombstones every known machine has confirmed reading. With no remote
# machines there is nothing to sync, so the log clears wholesale; if any machine
# has never confirmed (no cursor yet) the whole backlog is kept.
#
# File-scope tombstones stay: a peer reads the log to advance its cursor, but an
# older peer has no file-scope deletion (the entry carried no file uuid before),
# so "confirmed reading" does not mean "applied". Keeping these rows is what
# stops a peer that still carries the attachment from handing it back on every
# pull; they are few, and a peer on current code applies them when it reads them.
sub tombstone_purge {
	my $rms = &db_select('remote_machines', ['signatorial'])->hashes || [];
	if (!scalar @{$rms}) { &db_query('delete from sync_log'); return; }
	my $floor;
	foreach my $rm ( @{$rms} ) {
		my $row = &db_query('select cursor from sync_cursors where signatorial = ?', $rm->{'signatorial'})->hashes->[0];
		my $c = $row && $row->{'cursor'};
		return unless defined $c && $c =~ /^[0-9]+$/;
		$floor = $c if !defined $floor || $c < $floor;
	}
	&db_query("delete from sync_log where id <= ? and coalesce(scope, '') <> 'file'", $floor) if defined $floor && $floor > 0;
}

# The phone store's read cursor: { t => provider date (ms), id => provider row
# id }. The id breaks a tie when two rows share a date (the MMS provider's date
# is whole seconds). A store with no cursor yet is seeded from the newest
# mailbox row of that store, so the first read after this lands collects what
# the old newest-ten window left behind; with no history, the first read takes
# the latest ten and starts the cursor there.
my $phone_store_cursor_read = sub {
	my ($setting) = @_;
	my $raw = eval { &subs::setting_grabber({ app => 'mail', setting => $setting }) };
	if (defined $raw && length $raw) {
		my $c = eval { decode_json($raw) };
		if (ref $c eq 'HASH' && defined $c->{'t'} && $c->{'t'} =~ /^\d+$/) {
			my $id = (defined $c->{'id'} && $c->{'id'} =~ /^\d+$/) ? int($c->{'id'}) : 0;
			return { t => int($c->{'t'}), id => $id };
		}
	}
	return undef;
};
my $phone_store_cursor_write = sub {
	my ($setting, $cursor) = @_;
	return unless ref $cursor eq 'HASH' && defined $cursor->{'t'} && $cursor->{'t'} =~ /^\d+$/;
	my $id = (defined $cursor->{'id'} && $cursor->{'id'} =~ /^\d+$/) ? int($cursor->{'id'}) : 0;
	eval { &subs::setting_setter({
		app => 'mail', setting => $setting,
		value => encode_json({ t => int($cursor->{'t'}), id => $id }),
	}) };
};
my $phone_store_seed = sub {
	my ($where) = @_;
	my $row = eval { &subs::db_query("select max(timestamp) as t from mailbox where $where")->hash };
	my $t = $row && $row->{'t'};
	return (defined $t && $t =~ /^\d+$/ && $t > 0) ? { t => int($t), id => 0 } : undef;
};
my $phone_store_cursor_of = sub {
	my ($m, $cursor) = @_;
	return undef unless ref $m eq 'HASH' && defined $m->{'received'} && $m->{'received'} =~ /^\d+$/;
	my $t = int($m->{'received'});
	my $id = (defined $m->{'id'} && $m->{'id'} =~ /^\d+$/) ? int($m->{'id'}) : 0;
	if (ref $cursor eq 'HASH'
		&& ($cursor->{'t'} > $t || ($cursor->{'t'} == $t && $cursor->{'id'} >= $id))) {
		return $cursor;
	}
	return { t => $t, id => $id };
};

my $phone_store_sms_seed_where = "coalesce(message_id, '') = '' and coalesce(email, '') = '' and phone is not null and phone != ''";
my $phone_store_mms_seed_where = "message_id like 'mms:%'";

# The app fires more than one trigger for one message (SMS_RECEIVED and the
# store observer, or the catch-up beside them), so two workers can enter a read
# together. Without one lock both see the mailbox empty and file the same row
# twice. The lock lives beside the run sockets, shared by every worker of this
# install, and is held for the whole read so the cursor and the dedupe see the
# other run's writes. The handle is local: leaving the function releases it.
my $phone_store_lock = sub {
	my $dir = eval { &subs::runtime_dir() } || '';
	return undef unless defined $dir && length $dir;
	my $path = "$dir/phone_store_read.lock";
	open(my $fh, '>>', $path) or return undef;
	eval { flock($fh, LOCK_EX) };
	return $fh;
};

# The open ticket (pass thread) a phone text belongs to, matched the way Chat's
# recent list joins a number to its ticket: the ticket's name or app is the
# person's app. A text from a person who holds a ticket files on that thread,
# so the open conversation (keyed by the ticket) receives it live instead of
# waiting for the thread to be opened again.
my $ticket_for_app = sub {
	my ($app) = @_;
	return '' unless defined $app && length $app;
	my $want = lc $app;
	my $rows = eval { &subs::db_query('select uuid, name, app from tickets')->hashes } || [];
	foreach my $t ( @{$rows || []} ) {
		next unless ref $t eq 'HASH' && $t->{'uuid'};
		my %keys;
		foreach my $raw ( $t->{'app'}, $t->{'name'} ) {
			next unless defined $raw && length $raw;
			$keys{ lc $raw } = 1;
			$keys{ lc(&subs::unformat_name($raw)) } = 1;
		}
		return $t->{'uuid'} if $keys{$want};
	}
	return '';
};

sub sms_list_check {
my $returner = '';
	if ($device eq 'mobile') {
		my $lock_fh = $phone_store_lock->();
		my $timestamp = &subs::rightNow();
		my $c = &subs::controller_builder();
		my $suds = &suds_grabber();
		my $setting = 'sms_read_cursor';
		my $cursor = $phone_store_cursor_read->($setting);
		$cursor = $phone_store_seed->($phone_store_sms_seed_where) unless $cursor;
		my $initial = !$cursor;
		my $pages = 0;
		my $bridge_ok = 0;
		while ($pages++ < 10) {
			my $args = $initial
				? { limit => 10 }
				: { limit => 200, since => $cursor->{'t'}, after_id => $cursor->{'id'} };
			my $bridge_sms = &subs::device_call('sms.list', $args);
			last unless ref $bridge_sms eq 'HASH' && ref $bridge_sms->{'messages'} eq 'ARRAY';
			$bridge_ok = 1;
			my $before = ref $cursor eq 'HASH' ? join(':', $cursor->{'t'}, $cursor->{'id'}) : '';
			my @rows = sort {
				($a->{'received'} || 0) <=> ($b->{'received'} || 0)
				|| ($a->{'id'} || 0) <=> ($b->{'id'} || 0)
			} grep { ref $_ eq 'HASH' } @{ $bridge_sms->{'messages'} };
			if (!scalar @rows) {
				if ($initial) {
					$cursor = { t => int($timestamp), id => 0 };
					$phone_store_cursor_write->($setting, $cursor);
				}
				last;
			}
			my $stop = 0;
			foreach my $l ( @rows ) {
				my $row_cursor = $phone_store_cursor_of->($l, $cursor);
				my $type = $l->{'type'} // '';
				if ($type ne 'draft' && $type ne 'sent' && $type ne 'inbox') {
					$cursor = $row_cursor if $row_cursor;
					next;
				}
				my $time = &subs::epoch_or_span($l->{'received'},$timestamp);
				my $phone = $l->{'number'} // '';
				$phone =~ s/\D+//gi;
				$phone =~ s/^1//;
				unless ($phone) { $cursor = $row_cursor if $row_cursor; next; }
				$returner .= "Phone is " . $phone . "\n";
				# the person the number belongs to; a stranger's number becomes an app
				# of its own, so their texts land somewhere and naming the app later
				# turns the stranger into a person
				my $app = &subs::phone_number_app($phone);
				unless ($app) { $cursor = $row_cursor if $row_cursor; next; }
				my $chats = &subs::db_select('mailbox', undef, { phone => $phone, timestamp => $time })->hashes;
				if ( scalar @{$chats} == 0) {
					$l->{'body'} //= '';
					$l->{'body'} =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]+//g;
					my $message = &subs::note_encrypter($suds,$l->{'body'});
					# The body is at rest, so it must be the sealed note, never the
					# phone's plain words. A message we cannot seal is not written;
					# the transcript stays for the next attempt, as Phone.pm does.
					unless (defined $message && length $message) { $stop = 1; last; }
					my $sender = &subs::format_name($app);
					# The phone's store is the direction: a row typed into it is 'sent',
					# every delivered text is 'inbox'. Writing both as 'public' let the
					# depublicizer mark an incoming text 'sent', and the thread then drew
					# both halves as the house's own words.
					my $outgoing = ($l->{'type'} eq 'sent');
					my $status = $outgoing ? 'sent' : ($l->{'type'} eq 'draft' ? 'draft' : 'inbox');
					my $author = ($outgoing || $l->{'type'} eq 'draft') ? (&subs::manager_file_maker() || '') : $sender;
					my $suuid = &subs::random_string_creator(44);
					my $ticket_uuid = &$ticket_for_app($app);
					&subs::db_insert('mailbox', {
						uuid => $suuid,
						timestamp => $time,
						server_time => &subs::rightNow(),
						body => $message,
						manager_file => $author,
						status => $status,
						phone => $phone,
						($ticket_uuid ? (contact => $ticket_uuid) : ()),
						($status eq 'inbox' ? (seen => 'no') : ()),
					});
					# a delivered text is news; the person's own sent copy was already
					# drawn when they sent it, so importing it must not announce it again
					if ($status eq 'inbox') {
						&subs::mail_arrival({
							c => $c,
							uuid => $suuid,
							phone => $phone,
							($ticket_uuid ? (contact => $ticket_uuid) : ()),
							manager_file => $author,
							body => $l->{'body'},
							status => $status
						});
						# A saved read-aloud rule names the sender; the helper
						# checks it, refuses a private or hidden app, and speaks
						# the delivered words. It never breaks the import.
						eval { &subs::voice_sms_read_aloud({ app => $app, phone => $phone, body => $l->{'body'} }) };
					}
				}

				my $q = &subs::db_query('select * from appointments where app = ? and type = ? and timestamp = ?', $app,'sms',$time);
				my $qu = $q->hashes;
				if ( scalar @{$qu} == 0 ) {
					$l->{'body'} //= '';
					$l->{'body'} =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]+//g;
					$returner .= "Phone: " . $phone . " - " . $app . "\n";
					&Manager::appointment_writer($c,{
						app => &subs::unformat_name($app),
						timestamp => $time || $timestamp,
						type => 'sms',
						notes => &subs::note_encrypter($suds,&subs::format_name($l->{'type'}) . ": " . $l->{'body'}),
						duration => 5000
					});
				}
				else {
					$returner .= "Seen " . $phone . " at " . $l->{'received'} . " from " . $app . " already\n";
				}
				$cursor = $row_cursor if $row_cursor;
			}
			if ($cursor) { $phone_store_cursor_write->($setting, $cursor); }
			last if $stop || $initial;
			my $after = $cursor ? join(':', $cursor->{'t'}, $cursor->{'id'}) : '';
			last if $after eq '' || $after eq $before || scalar @rows < 200;
		}
		if ($bridge_ok && !$cursor) {
			$cursor = { t => int($timestamp), id => 0 };
			$phone_store_cursor_write->($setting, $cursor);
		}
		if ($lock_fh) { eval { flock($lock_fh, LOCK_UN) }; close $lock_fh; }
	}
	return $returner;
}

# MMS: the phone's own store, read through the app's mms.list op. Both the
# inbox and the sent box are read - a picture message sent through another app
# while JawnOS does not hold the SMS role lands in the sent box - and the row's
# status follows the box. A message is deduped by its system id (message_id
# 'mms:<id>'), so a re-read, a push and another machine all keep one row. The
# text is sealed like any mail;
# each media part is kept on its own appointment and named in the message's
# attachments, which is the shape the Chat bubble already draws. A group
# message also carries every address the phone saw (FROM, TO, CC, BCC): it is
# filed under the sender as before, and the other people are kept on the row
# with the device's own thread id, so the group is readable later. The store
# cursor fetches every row that arrived since the last read, oldest first.
sub mms_list_check {
my $returner = '';
	if ($device eq 'mobile') {
		my $lock_fh = $phone_store_lock->();
		my $timestamp = &subs::rightNow();
		my $c = &subs::controller_builder();
		my $suds = &suds_grabber();
		# A carrier sends an mms as an envelope that somebody must pull from the
		# MMSC: the phone's push handler does it when the push reaches it, and this
		# check asks too, so a picture that arrived while another app held the sms
		# role - or whose fetch failed - still lands. The fetches run in the
		# background, so this tick may file what the last one pulled.
		&subs::device_call('mms.download', { limit => 10 });
		my $setting = 'mms_read_cursor';
		my $cursor = $phone_store_cursor_read->($setting);
		$cursor = $phone_store_seed->($phone_store_mms_seed_where) unless $cursor;
		my $initial = !$cursor;
		my $pages = 0;
		my $bridge_ok = 0;
		while ($pages++ < 10) {
			my $args = $initial
				? { limit => 10 }
				: { limit => 20, since => $cursor->{'t'}, after_id => $cursor->{'id'} };
			my $bridge = &subs::device_call('mms.list', $args);
			last unless ref $bridge eq 'HASH' && ref $bridge->{'messages'} eq 'ARRAY';
			$bridge_ok = 1;
			my $before = ref $cursor eq 'HASH' ? join(':', $cursor->{'t'}, $cursor->{'id'}) : '';
			my @rows = sort {
				($a->{'received'} || 0) <=> ($b->{'received'} || 0)
				|| ($a->{'id'} || 0) <=> ($b->{'id'} || 0)
			} grep { ref $_ eq 'HASH' && defined $_->{'id'} } @{ $bridge->{'messages'} };
			if (!scalar @rows) {
				if ($initial) {
					$cursor = { t => int($timestamp), id => 0 };
					$phone_store_cursor_write->($setting, $cursor);
				}
				last;
			}
			my $stop = 0;
			foreach my $m ( @rows ) {
				my $row_cursor = $phone_store_cursor_of->($m, $cursor);
				my $phone = $m->{'number'} || '';
				$phone =~ s/\D+//gi;
				$phone =~ s/^1//;
				unless ($phone) { $cursor = $row_cursor if $row_cursor; next; }
				my $message_id = 'mms:' . $m->{'id'};
				my $already = &subs::db_select('mailbox', undef, { message_id => $message_id })->hashes;
				if (scalar @{$already}) { $cursor = $row_cursor if $row_cursor; next; }
				my $time = &subs::epoch_or_span($m->{'received'}, $timestamp);
				my $app = &subs::phone_number_app($phone);
				unless ($app) { $cursor = $row_cursor if $row_cursor; next; }
				# The store names the box: an inbox picture arrived from this number,
				# a sent one left this number for it (the phone's own app wrote it
				# when another messaging app held the SMS role).
				my $outgoing = (($m->{'type'} // '') eq 'sent') ? 1 : 0;
				my $body = $m->{'body'} || '';
				$body =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]+//g;
				$body = &subs::ui('Picture message') unless length $body;
				my $sealed = &subs::note_encrypter($suds, $body);
				unless (defined $sealed && length $sealed) { $stop = 1; last; }
				# The sender already names the thread the row is drawn in, so the
				# rest of the address list is the group. A plain MMS names the
				# house's own line there too - that is one other address, not a
				# group - so a third party is what makes the row a group. Without
				# one, the row is written exactly as it was before recipients.
				my (@group, %group_seen);
				foreach my $addr ( ref $m->{'recipients'} eq 'ARRAY' ? @{ $m->{'recipients'} } : () ) {
					next unless ref $addr eq 'HASH';
					my $peer = $addr->{'number'} || '';
					$peer =~ s/\D+//gi;
					$peer =~ s/^1//;
					next unless length $peer;
					next if $peer eq $phone;
					# the house's own line is not a member of the group: a carrier
					# lists it as a recipient of every message it delivers
					next if &subs::own_phone_number($peer);
					next if $group_seen{$peer}++;
					push @group, $peer;
				}
				# the phone's thread id is the group's own key; 'mms:' keeps it in
				# its own namespace, clear of an email header chain. The people are
				# named on the row (cc) because that column is a plain, readable
				# list - a later UI draws the group without re-reading the phone.
				my $group_key = (scalar @group > 1) ? 'mms:' . ($m->{'thread'} || $m->{'id'}) : undef;
				my %group_row = $group_key ? (thread => $group_key, cc => join(', ', @group)) : ();
				my @atts;
				foreach my $part ( @{ $m->{'parts'} || [] } ) {
					next unless ref $part eq 'HASH' && defined $part->{'data'} && length $part->{'data'};
					my $entry = &Manager::mms_attachment_store({
						app => $app,
						timestamp => $time,
						name => $part->{'name'},
						mime => $part->{'mime'},
						data => $part->{'data'},
					});
					push @atts, $entry if $entry && $entry->{'f'};
				}
				my $attachments = scalar @atts ? encode_json(\@atts) : undef;
				my $suuid = &subs::random_string_creator(44);
				my $sender = &subs::format_name($app);
				my $author = $outgoing ? (&subs::manager_file_maker() || '') : $sender;
				my $status = $outgoing ? 'sent' : 'inbox';
				# a group stays on its thread id; a one-to-one text files on the
				# person's open ticket when they hold one
				my $ticket_uuid = $group_key ? '' : &$ticket_for_app($app);
				&subs::db_insert('mailbox', {
					uuid => $suuid,
					timestamp => $time,
					server_time => &subs::rightNow(),
					body => $sealed,
					manager_file => $author,
					status => $status,
					phone => $phone,
					message_id => $message_id,
					attachments => $attachments,
					($ticket_uuid ? (contact => $ticket_uuid) : ()),
					(!$outgoing ? (seen => 'no') : ()),
					%group_row,
				});
				if (!$outgoing) {
					&subs::mail_arrival({
						c => $c,
						uuid => $suuid,
						phone => $phone,
						($ticket_uuid ? (contact => $ticket_uuid) : ()),
						manager_file => $sender,
						body => $body,
						status => 'inbox',
						($attachments ? (attachments => $attachments) : ()),
						%group_row,
					});
				}
				my $q = &subs::db_query('select * from appointments where app = ? and type = ? and timestamp = ?', $app, 'sms', $time);
				if (scalar @{ $q->hashes } == 0) {
					&Manager::appointment_writer($c, {
						app => &subs::unformat_name($app),
						timestamp => $time || $timestamp,
						type => 'sms',
						notes => &subs::note_encrypter($suds, &subs::format_name($status) . ': ' . $body),
						duration => 5000,
					});
				}
				$returner .= ($outgoing ? 'MMS to ' : 'MMS from ') . $phone . ' - ' . $app . "\n";
				$cursor = $row_cursor if $row_cursor;
			}
			if ($cursor) { $phone_store_cursor_write->($setting, $cursor); }
			last if $stop || $initial;
			my $after = $cursor ? join(':', $cursor->{'t'}, $cursor->{'id'}) : '';
			last if $after eq '' || $after eq $before || scalar @rows < 20;
		}
		if ($bridge_ok && !$cursor) {
			$cursor = { t => int($timestamp), id => 0 };
			$phone_store_cursor_write->($setting, $cursor);
		}
		if ($lock_fh) { eval { flock($lock_fh, LOCK_UN) }; close $lock_fh; }
	}
	return $returner;
}

# A sealed blob carries its own salt and nonce:
#   JS1: base64( salt(16) . nonce(12) . tag(16) . ciphertext )
# The key is PBKDF2-HMAC-SHA256(secret, salt, 10000, 32) and the cipher is
# AES-256-GCM, so a wrong key or a changed byte is refused rather than returned
# as garbage. The prefix is the format's version; a blob without it is the
# older Crypt::Simple layering, which decrypter() still reads.
my $SEAL_PREFIX = 'JS1:';
my $SEAL_AAD = 'jawnos-seal-v1';
my $SEAL_ITERS = 10_000;
# PBKDF2 refuses an empty password. An empty secret was already a public key
# under the old layer, so a fixed placeholder keeps those callers working
# without pretending it is a secret.
my $seal_pass = sub { my ($s) = @_; return (defined $s && length $s) ? $s : 'jawnos-empty-secret-v1' };
my $seal_open = sub {
	my ($secret,$content) = @_;
	return undef unless defined $content && index($content, $SEAL_PREFIX) == 0;
	require Crypt::KeyDerivation;
	require Crypt::AuthEnc::GCM;
	my $raw = eval { decode_base64(substr($content, length $SEAL_PREFIX)) };
	return undef unless defined $raw && length($raw) >= 44;
	my ($salt,$iv,$tag,$ct) = (substr($raw,0,16), substr($raw,16,12), substr($raw,28,16), substr($raw,44));
	my $key = eval { Crypt::KeyDerivation::pbkdf2($seal_pass->($secret), $salt, $SEAL_ITERS, 'SHA256', 32) };
	return undef unless defined $key && length($key) == 32;
	return eval { Crypt::AuthEnc::GCM::gcm_decrypt_verify('AES', $key, $iv, $SEAL_AAD, $ct, $tag) };
};

sub encrypter {
	my ($secret,$content) = @_;
	return undef unless defined $content;
	require Crypt::KeyDerivation;
	require Crypt::AuthEnc::GCM;
	require Crypt::PRNG;
	my $salt = Crypt::PRNG::random_bytes(16);
	my $iv = Crypt::PRNG::random_bytes(12);
	my $key = eval { Crypt::KeyDerivation::pbkdf2($seal_pass->($secret), $salt, $SEAL_ITERS, 'SHA256', 32) };
	return undef unless defined $key && length($key) == 32;
	my ($ct,$tag) = eval { Crypt::AuthEnc::GCM::gcm_encrypt_authenticate('AES', $key, $iv, $SEAL_AAD, $content . '') };
	return undef unless defined $ct && defined $tag;
	return $SEAL_PREFIX . encode_base64($salt . $iv . $tag . $ct, '');
}

# The seal older builds write and read: Crypt::Simple. It stays for the rolling
# cutover - a sync response uses it until the puller says it reads JS1 - and for
# a token whose key is public anyway (the LAN probe).
sub encrypter_legacy {
	my ($secret,$content) = @_;
	local *encrypt;
	local *decrypt;
	Crypt::Simple->import(passphrase => $secret);
	my $notes = eval { encrypt($content) };
	return $notes;
}

# The same, without the legacy empty-passphrase fallback. A caller that is
# judging a token or a peer's bytes must accept only a blob sealed under the
# real secret: otherwise anyone can seal with the public empty key.
sub decrypter_strict {
	my ($secret,$content) = @_;
	my $plain = $seal_open->($secret,$content);
	return $plain if defined $plain;
	# A blob that names the AEAD format and did not open is refused, not passed
	# to the legacy reader.
	return undef if defined $content && index($content, $SEAL_PREFIX) == 0;
	local *encrypt;
	local *decrypt;
	Crypt::Simple->import(passphrase => $secret);
	return eval { decrypt($content) };
}

# The footer appended to a sealed backup names the cipher, never a secret: it is
# written under the public empty key (see backup_now). Read that shape first, then
# the real credential - v0.1.2691 wrote the footer as a JS1 blob under the
# empty-secret placeholder, which decrypter() refuses when handed the real key.
# Both shapes must open, or a backup made by that build cannot be restored.
sub backup_standard {
	my ($secret,$content) = @_;
	my $standard = &decrypter(undef,$content);
	$standard = &decrypter($secret,$content) unless defined $standard && length $standard;
	return undef unless defined $standard && length $standard;
	# The footer arrives with a peer's snapshot, so it is attacker-controlled.
	# `none` and `null` are openssl passthroughs - a forged footer naming one
	# would hand the merger a plaintext file as if it had been decrypted - and
	# an unknown name is no better. Accept only a standard this build offers.
	return undef if $standard eq 'none' || $standard eq 'null';
	return undef unless grep { $_ eq $standard } @{ &note_encryption_standards() };
	return $standard;
}

sub decrypter {
	my ($secret,$content) = @_;
	my $plain = $seal_open->($secret,$content);
	return $plain if defined $plain;
	# A blob that names the AEAD format and did not open is refused: never fall
	# through to the legacy reader or the empty key for it.
	return undef if defined $content && index($content, $SEAL_PREFIX) == 0;
	my ($notes,$ok);
	{
		local *encrypt;
		local *decrypt;
		Crypt::Simple->import(passphrase => $secret);
		$ok = eval { $notes = decrypt($content); 1 };
	}
	unless ($ok) {
		# Legacy data was written by an older `use Crypt::Simple passphrase => $undef`,
		# which keyed everything off an empty passphrase. Fall back so it stays readable.
		local *encrypt;
		local *decrypt;
		Crypt::Simple->import(passphrase => undef);
		$notes = eval { decrypt($content) };
	}
	return $notes;
}

# ---- note encryption ---------------------------------------------------------
#
# A note is sealed in two layers: an inner cipher - an openssl `enc` container
# ("Salted__" + an 8-byte salt + the ciphertext), keyed by PBKDF2-HMAC-SHA256 of
# the secret - and an outer Crypt::Simple layer keyed by the same secret. The
# standard travels inside the payload, so a note written under any standard still
# reads back.
#
# The inner cipher runs in-process for the AES family (through CryptX) and falls
# back to the openssl binary for the rest; both produce the identical container,
# so notes are interchangeable either way. The old pipeline forked base64 and
# openssl for every single note - tens of milliseconds each, which is why a page
# of mail took seconds - this one costs microseconds.

# The standards the Encryption Standard setting offers. Everything here is
# filtered by what this machine can actually run (see note_standard_supported),
# so the Configure list never offers a cipher that would write letters nobody can
# read back. This is also the at-rest allow-list: a note or a backup footer that
# names anything else is refused, never passed to openssl as a maybe-cipher.
sub note_encryption_standards {
	my @offered = (
		'aes-256-ctr', 'aes-192-ctr', 'aes-128-ctr',
		'aes-256-cbc', 'aes-192-cbc', 'aes-128-cbc',
		'camellia-256-ctr', 'camellia-192-ctr', 'camellia-128-ctr',
		'camellia-256-cbc', 'camellia-192-cbc', 'camellia-128-cbc',
		'des-ede3-cbc', 'sm4-cbc',
		'chacha20', 'aria-256-cbc',
	);
	return [ grep { &note_standard_supported($_) } @offered ];
}

sub note_standard_supported {
	my ($standard) = @_;
	return undef unless defined $standard && length $standard;
	return $note_standard_supported{$standard} if exists $note_standard_supported{$standard};
	my $spec = &note_cipher_spec($standard);
	my $ok = eval {
		if ($spec) {
			# the cipher is in-process: prove this build can construct it
			$spec->{'family'} eq 'ctr' ? &note_ctr_mode($spec) : &note_cbc_mode($spec);
			return 1;
		}
		my $probe = &note_seal_container('jawnos', 'jawnos', $standard);
		return 0 unless defined $probe && length $probe;
		my $plain = &note_open_container($probe, 'jawnos', $standard);
		return (defined $plain && $plain eq 'jawnos') ? 1 : 0;
	};
	$note_standard_supported{$standard} = $ok ? 1 : 0;
	return $note_standard_supported{$standard};
}

sub note_cipher_spec {
	my ($standard) = @_;
	my $f = $note_cipher_specs{$standard} or return undef;
	return { family => $f->[0], cipher => $f->[1], keylen => $f->[2], ivlen => $f->[3] };
}

sub note_encryption_standard {
	my $standard = &setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
	return $standard if grep { $_ eq $standard } @{ &note_encryption_standards() };
	return $standard if &note_cipher_spec($standard);
	return 'aes-256-ctr';
}

sub note_kdf {
	my ($secret, $salt, $len) = @_;
	require Crypt::KeyDerivation;
	return Crypt::KeyDerivation::pbkdf2($secret, $salt, 10000, 'SHA256', $len);
}

sub note_ctr_mode { my ($spec) = @_; require Crypt::Mode::CTR; return Crypt::Mode::CTR->new($spec->{'cipher'}, 1, $spec->{'ivlen'}); }

sub note_cbc_mode { my ($spec, $nopad) = @_; require Crypt::Mode::CBC; return Crypt::Mode::CBC->new($spec->{'cipher'}, $nopad ? 0 : 1); }

sub note_key_material {
	my ($secret, $salt, $spec) = @_;
	return undef unless defined $secret && defined $salt;
	my $memo_key = join "\x1f", $spec->{'cipher'}, $spec->{'keylen'}, $spec->{'ivlen'}, &md5_sum($secret), $salt;
	return $note_key_material{$memo_key} if $note_key_material{$memo_key};
	my $len = $spec->{'keylen'} + $spec->{'ivlen'};
	my $kiv = eval { &note_kdf($secret, $salt, $len) };
	return undef unless defined $kiv && length $kiv == $len;
	my $key = substr($kiv, 0, $spec->{'keylen'});
	my $iv = substr($kiv, $spec->{'keylen'}, $spec->{'ivlen'});
	%note_key_material = () if scalar(keys %note_key_material) >= 512;
	$note_key_material{$memo_key} = { key => $key, iv => $iv };
	return $note_key_material{$memo_key};
}

sub note_random_salt {
	return Crypt::PRNG::random_bytes(8) if eval { require Crypt::PRNG; 1 };
	open(my $fh, '<', '/dev/urandom') or return undef;
	my $bytes; read($fh, $bytes, 8); close $fh;
	return $bytes;
}

# Run openssl over bytes held in memory. The input goes through a temp file, not
# a pipe pair: with two pipes the parent writes the container into the child's
# stdin while the child writes the answer back, and once either buffer fills
# both sides wait forever. (This only bit the openssl fallback; AES and the other
# in-process ciphers never spawn a process.)
sub note_openssl_run {
	my ($args, $input, $secret) = @_;
	return undef unless defined $secret && length $secret;
	require File::Temp;
	require File::Spec;
	# The passphrase goes in a 0600 temp file, never in argv: a `-k` leaves the
	# house key visible in `ps` for the life of the child.
	my ($pfh, $ppath) = eval { File::Temp::tempfile('jawnos-pass-XXXXXX', DIR => File::Spec->tmpdir, UNLINK => 0) };
	return undef unless $pfh && defined $ppath;
	binmode $pfh;
	print $pfh $secret;
	close $pfh;
	my ($fh, $path) = eval { File::Temp::tempfile('jawnos-enc-XXXXXX', DIR => File::Spec->tmpdir, UNLINK => 0) };
	if (!$fh || !defined $path) { unlink $ppath; return undef }
	binmode $fh;
	print $fh $input;
	close $fh;
	my @cmd = (@{$args}, '-pass', 'file:' . $ppath, '-in', $path);
	my $result;
	if (open(my $out, '-|', @cmd)) {
		binmode $out;
		$result = do { local $/; <$out> };
		close $out;
	}
	my $ok = $? == 0;
	unlink $path, $ppath;
	return undef unless $ok;
	return $result;
}

# openssl enc over files, with the passphrase in a 0600 temp file. Returns 1 on
# success and 0 on failure. $quiet keeps a wrong-password "bad decrypt" out of
# the log when a caller is walking a credential history.
sub openssl_file_crypt {
	my ($mode, $standard, $secret, $in_path, $out_path, $nopad, $quiet) = @_;
	# Never hand an unvetted cipher to openssl: `-none`/`-null` decrypt to the
	# input unchanged, so a forged fallback would write a plaintext snapshot.
	return 0 unless defined $standard && length $standard
		&& grep { $_ eq $standard } @{ &note_encryption_standards() };
	return 0 unless defined $secret && length $secret && defined $in_path && defined $out_path;
	require File::Temp;
	require File::Spec;
	my ($pfh, $ppath) = eval { File::Temp::tempfile('jawnos-pass-XXXXXX', DIR => File::Spec->tmpdir, UNLINK => 0) };
	return 0 unless $pfh && defined $ppath;
	binmode $pfh;
	print $pfh $secret;
	close $pfh;
	my @args = ('openssl', 'enc', $mode eq 'd' ? '-d' : '-e', '-pass', 'file:' . $ppath, '-' . $standard, '-pbkdf2');
	push @args, '-nopad' if $nopad;
	push @args, '-in', $in_path, '-out', $out_path;
	my $rc = $quiet ? &system_quiet(@args) : system(@args);
	unlink $ppath;
	return $rc == 0 ? 1 : 0;
}

# The same, but returning the plaintext instead of writing it to a path.
sub openssl_file_read {
	my ($standard, $secret, $in_path, $nopad, $quiet) = @_;
	return undef unless defined $standard && length $standard
		&& grep { $_ eq $standard } @{ &note_encryption_standards() };
	return undef unless defined $secret && length $secret && defined $in_path;
	require File::Temp;
	require File::Spec;
	my ($pfh, $ppath) = eval { File::Temp::tempfile('jawnos-pass-XXXXXX', DIR => File::Spec->tmpdir, UNLINK => 0) };
	return undef unless $pfh && defined $ppath;
	binmode $pfh;
	print $pfh $secret;
	close $pfh;
	my @args = ('openssl', 'enc', '-d', '-pass', 'file:' . $ppath, '-' . $standard, '-pbkdf2');
	push @args, '-nopad' if $nopad;
	push @args, '-in', $in_path;
	my $data;
	my $saved;
	if ($quiet) {
		open($saved, '>&', \*STDERR) or do { unlink $ppath; return undef };
		open(STDERR, '>', '/dev/null') or do { close $saved; unlink $ppath; return undef };
	}
	if (open(my $out, '-|', @args)) {
		binmode $out;
		$data = do { local $/; <$out> };
		close $out;
		$data = undef if $?;
	}
	if ($saved) {
		open(STDERR, '>&', $saved);
		close $saved;
	}
	unlink $ppath;
	return $data;
}

# The local half of the slice 7 Peer=13 rail (job 00000810): proxy one raw
# JQPEER1 envelope to this machine's jawnqld over its owner-only local socket
# and return the raw reply envelope. Speaks the jawnql-service stream protocol
# (u32 le payload_len | u8 opcode | u8 flags | u16 reserved | u32 request_id |
# payload): Hello (opcode 1) yields (u64 session_id, 16-byte token), and Peer
# (opcode 13) authenticates with that prefix and carries the opaque envelope.
# jawnqld enforces the session token and its shun snapshot before handing the
# envelope to PeerSyncHandler; this side never holds a SyncKey or the DEK.
# Returns ($reply_envelope_bytes, '') or (undef, $error). Options: socket,
# client_name, timeout (seconds, default 5).
sub sync_jawnql_peer_envelope_local {
	my ($envelope, %opt) = @_;
	return (undef, 'an envelope is required')
		unless defined $envelope && !ref $envelope && length $envelope;
	my $socket = (defined $opt{'socket'} && !ref $opt{'socket'} && length "$opt{'socket'}")
		? "$opt{'socket'}" : '';
	if (!length $socket) {
		my $run = $ENV{'XDG_RUNTIME_DIR'};
		$socket = (defined $run && length $run)
			? "$run/jawnqld.sock" : (($ENV{'HOME'} // '') . '/.president/jawnqld.sock');
	}
	my $timeout = (defined $opt{'timeout'} && !ref $opt{'timeout'}
		&& "$opt{'timeout'}" =~ /^\d+(?:\.\d+)?$/ && $opt{'timeout'} > 0) ? $opt{'timeout'} : 5;
	my $client = (defined $opt{'client_name'} && !ref $opt{'client_name'} && length "$opt{'client_name'}")
		? "$opt{'client_name'}" : 'jawnos-sync';
	$client =~ s/[^A-Za-z0-9_.-]//g;
	$client = 'jawnos-sync' unless length $client;
	require IO::Socket::UNIX;
	require IO::Select;
	require Socket;
	my $fh = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Peer => $socket);
	return (undef, "cannot connect to jawnqld at $socket: $!") unless $fh;
	binmode $fh;
	my $deadline = time() + $timeout;
	my $write_all = sub {
		my ($bytes) = @_;
		my $off = 0;
		while ($off < length $bytes) {
			my $n = syswrite($fh, $bytes, length($bytes) - $off, $off);
			return 0 unless defined $n && $n > 0;
			$off += $n;
		}
		return 1;
	};
	my $read_exact = sub {
		my ($len) = @_;
		my $buf = '';
		while (length($buf) < $len) {
			my $left = $deadline - time();
			return undef if $left < 0;
			my $sel = IO::Select->new($fh);
			return undef unless $sel->can_read($left > 0 ? $left : 0.01);
			my $chunk = '';
			my $n = sysread($fh, $chunk, $len - length($buf));
			return undef unless defined $n && $n > 0;
			$buf .= $chunk;
		}
		return $buf;
	};
	my $frame = sub {
		my ($opcode, $req_id, $payload) = @_;
		return pack('V', length $payload) . pack('C', $opcode) . pack('C', 0)
			. pack('v', 0) . pack('V', $req_id) . $payload;
	};
	my $read_frame = sub {
		my $head = $read_exact->(12);
		return (undef, 'jawnqld closed the connection') unless defined $head;
		my ($plen, $opcode) = unpack('VC', $head);
		return (undef, 'jawnqld frame too large') if $plen > 16 * 1024 * 1024;
		my $payload = $plen ? $read_exact->($plen) : '';
		return (undef, 'jawnqld truncated a frame') unless defined $payload;
		return ({ opcode => $opcode, payload => $payload }, '');
	};
	my $error_text = sub {
		my ($payload) = @_;
		my ($code, $msg) = split /\0/, $payload, 2;
		$code = 'SVC_ERROR' unless defined $code && length $code;
		return length($msg // '') ? "$code: $msg" : $code;
	};
	my $bye = sub {
		return unless $fh;
		eval { $write_all->($frame->(8, 3, $_[0])) if defined $_[0]; close $fh };
		$fh = undef;
	};
	my $hello_payload = pack('v', length $client) . $client . pack('v', 1);
	unless ($write_all->($frame->(1, 1, $hello_payload))) {
		$bye->(undef);
		return (undef, 'jawnqld write failed');
	}
	my ($hello, $herr) = $read_frame->();
	unless ($hello) { $bye->(undef); return (undef, $herr || 'no hello reply') }
	if ($hello->{'opcode'} == 7) {
		my $e = $error_text->($hello->{'payload'});
		$bye->(undef);
		return (undef, $e);
	}
	if ($hello->{'opcode'} != 6 || length($hello->{'payload'}) < 24) {
		$bye->(undef);
		return (undef, 'jawnqld refused the hello');
	}
	my $auth = substr($hello->{'payload'}, 0, 24);
	unless ($write_all->($frame->(13, 2, $auth . $envelope))) {
		my $e = 'jawnqld write failed';
		$bye->($auth);
		return (undef, $e);
	}
	my ($reply, $rerr) = $read_frame->();
	if ($reply && $reply->{'opcode'} == 6 && length $reply->{'payload'}) {
		my $out = $reply->{'payload'};
		$bye->($auth);
		return ($out, '');
	}
	my $err = $reply
		? ($reply->{'opcode'} == 7 ? $error_text->($reply->{'payload'}) : 'jawnqld returned no peer reply')
		: ($rerr || 'no peer reply');
	$bye->($auth);
	return (undef, $err);
}

# The leaf-originated half of the slice 7 Peer=13 rail (job 00000810): POST
# one raw JQPEER1 envelope to a peer machine's signed-peer route
# `/manager/jawnql/peer_envelope` over the signed peer rail and return the raw
# reply envelope. `$peer` is a remote_machines row (or its signatorial). The
# request is signed with peer_sign_request (X-Peer-* headers) and addressed
# with `?signatorial=<this machine>`; the far Manager verifies the pinned peer
# key and the Trusted rung, refuses a shunned identity (SVC_SHUNNED) and
# proxies the opaque envelope to its local jawnqld Peer=13 handler. This side
# never holds a SyncKey or the DEK. Returns ($reply_envelope_bytes, '') or
# (undef, $error). Options: url (a manager base URL override, for tests),
# signatorial (the caller's own signatorial; default signatorial_designer()), or
# timeout (seconds, default 20).
sub sync_jawnql_peer_envelope_send {
	my ($peer, $envelope, %opt) = @_;
	return (undef, 'an envelope is required')
		unless defined $envelope && !ref $envelope && length $envelope;
	my $rm = ref $peer eq 'HASH' ? $peer : undef;
	if (!$rm && defined $peer && !ref $peer && length "$peer") {
		$rm = &db_select('remote_machines', undef, { signatorial => "$peer" })->hashes->[0];
	}
	my $base = (defined $opt{'url'} && !ref $opt{'url'} && length "$opt{'url'}") ? "$opt{'url'}" : '';
	my $verified = 0;
	if (!length $base) {
		return (undef, 'a peer machine is required') unless $rm;
		$base = $rm->{'manager'};
		$base = 'https://' . $rm->{'ip'} . ':' . ($rm->{'port'} || '45545')
			unless defined $base && length $base;
		if ($base =~ m{^https://}i) {
			my ($secure, $ok) = &subs::peer_secure_url($rm, $base);
			if ($ok) { $base = $secure; $verified = 1 }
		}
	}
	$base =~ s{/+$}{};
	my $me = (defined $opt{'signatorial'} && !ref $opt{'signatorial'} && length "$opt{'signatorial'}")
		? "$opt{'signatorial'}" : (&subs::signatorial_designer() // '');
	my $timeout = (defined $opt{'timeout'} && !ref $opt{'timeout'}
		&& "$opt{'timeout'}" =~ /^\d+(?:\.\d+)?$/ && $opt{'timeout'} > 0) ? $opt{'timeout'} : 20;
	require Mojo::UserAgent;
	my $ua = Mojo::UserAgent->new;
	$ua->max_response_size(0);
	if ($base =~ m{^https://}i) {
		$verified = 1 if &subs::peer_tls_verify($ua);
	}
	$ua->insecure(1) unless $verified;
	$ua->on(start => sub { my ($u, $tx) = @_; &subs::peer_sign_request($tx->req) });
	my $url = $base . '/manager/jawnql/peer_envelope?signatorial=' . url_escape($me);
	my $tx = eval {
		$ua->inactivity_timeout($timeout)
			->post($url, { 'Content-Type' => 'application/octet-stream' }, $envelope)
	};
	return (undef, 'the peer did not answer') unless $tx;
	my $res = eval { $tx->result };
	return (undef, 'the peer did not answer') unless $res;
	my $body = $res->body;
	$body = '' unless defined $body;
	if (!$res->is_success) {
		my $code = $res->code // 0;
		$body =~ s/^\s+|\s+$//g;
		return (undef, $code == 403 ? 'peer refused the signed-peer gate (403)'
			: length $body ? substr($body, 0, 400) : "peer returned HTTP $code");
	}
	# The route renders a shun refusal as a 200 text body (SVC_SHUNNED: ...); a
	# real reply envelope is the raw JQPEER1 bytes, never that text.
	if ($body =~ /^\s*SVC_[A-Z_]+(?::|\s|\z)/s) {
		$body =~ s/^\s+|\s+$//g;
		return (undef, substr($body, 0, 400));
	}
	return (undef, 'the peer returned an empty envelope') unless length $body;
	return ($body, '');
}

1;

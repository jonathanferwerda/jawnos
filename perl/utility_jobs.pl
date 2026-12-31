#!/usr/bin/perl
# Part of perl/President.pl (package President). The utility scheduler and the
# helpers it drives now live here so the scheduler can run in its own process on
# a box without fork as well as in a forked child on Unix (see
# jobs::job_utility_functions and perl/subprocessor_worker.pl).
#
# The bodies are the ones that used to sit in President.pl, unchanged. They read
# $config, $device and $log, which subroutines.pl sets in a worker and the
# President call site stamps before the fork (see manager_starter), plus the
# $gb:: state gb.pl fills in either process.
package President;

use strict;
use warnings;
no warnings qw(uninitialized once);

use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json true false);
use Mojo::Util qw(md5_sum);
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use Fcntl qw(:flock F_GETFD F_SETFD FD_CLOEXEC);
use Clone qw(clone);
use Time::HiRes ();
use IPC::Open3 qw(open3);
use File::Temp qw(tempfile);
use IO::Handle ();
use POSIX qw(WNOHANG);

# The environment the bodies read. On Unix the call site fills these before the
# fork and the child inherits them; in a worker the job fills them from
# subroutines.pl before the module is loaded.
our ($config, $device, $log);

# One schedule for every utility. The old design armed a Mojo::IOLoop->recurring
# timer per utility and gated it on an in-memory "lasted_run": on a machine whose
# servers restart every few minutes that either never fired (a long interval's
# timer was re-armed before it ever elapsed) or fired at once (lasted_run reset
# to undef on every boot). This runs each enabled utility on its own fixed slot
# grid (see below), rebuilding the slot from its persisted last_run on a restart,
# and throttles a failing one to its interval instead of retrying it every tick.
# State lives in memory, so Ctrl+C or a restart-status teardown (both kill this
# process) still stops every utility with it.
our %utility_slots;
our $announced_beat;
# When this tree's utility child came up, and how many due jobs one tick may
# start. A restart makes every slot past due at once (each is rebuilt from its
# persisted last_run), and a job may fork a subprocessor - a copy of this grown
# process as far as the kernel's accounting is concerned. Android charges every
# fork's RSS to the app's uid, so a first pass that starts a dozen jobs looks
# like a gigabyte to the low-memory killer and the app is reaped every few
# seconds. Two at a time drains the backlog without that spike.
our $utility_boot_at;
our $utility_pass_cap = 2;
# How long a watcher whose gate says this machine is not the place for it
# waits before checking again. A minute keeps an idle laptop or phone quiet
# between checks instead of re-running the gate on every five-second tick.
our $utility_gate_hold_ms = 60 * 1000;
# The open handle of the one-scheduler-per-machine lock. A lexical in
# utility_functions would close when that sub returns, releasing the lock it just
# took; this keeps it for the life of the process.
our $utility_lock;
# One message-learning pass at a time: a slow model read must not overlap the
# next tick's pass over the same sealed profile.
our $guide_learn_messages_running = 0;
# Any job started by utility_runner stamped runtime fields (last_run, last_attempt,
# last_effect, CPU, ...) on the adopted row. The controller checks this so a tick
# that ran a job still writes those stamps back on the slower refresh even when it
# shares its stored row hash with the runtime (after first adoption) and the copy
# loop sees identical values.
our $utility_runtime_changed = 0;
# The master pid the launcher exported into this tree, or '-' for a tree started
# by hand. Only the first tick names it (see utility_runner): two first ticks
# with different master pids are two masters; the same one is a replay or a
# leftover child.
sub utility_master_pid {
	my $master = $ENV{'JAWNOS_MASTER_PID'};
	return (defined $master && $master =~ /^\d+$/) ? $master : '-';
}

# This process's own CPU time, in milliseconds. A job's wall time says how long
# the tick was blocked; its CPU time says how much work it actually did, and it
# is the number a power audit needs: a sync that waits on the network for two
# seconds costs nothing, a model read of the same length costs a core. The
# high-resolution process clock is exact on Linux (the desktop and the phone);
# `times()` is the portable fallback and has a coarser tick. A job that forks a
# subprocessor is charged only the parent's share here - the child's cost is its
# own process's, and the tree total sees it.
our $utility_cpu_clock_ok;
sub utility_cpu_ms {
	if (!defined $utility_cpu_clock_ok) {
		$utility_cpu_clock_ok = eval { Time::HiRes::CLOCK_PROCESS_CPUTIME_ID() } ? 1 : 0;
	}
	if ($utility_cpu_clock_ok) {
		my $now = eval { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_PROCESS_CPUTIME_ID()) };
		return $now * 1000 if defined $now;
	}
	my @cpu = times();
	return ($cpu[0] + $cpu[1]) * 1000;
}

# Whether a watcher tick's returned line is only its gate verdict: this machine
# is not the coding box, or nobody has the pane open. Such a tick read no board
# and did no work, so it must not take one of the tick's pass slots - the
# landing and claim watchers sit on 4-5s slots, and when a laptop or phone
# adopted the default both verdicts filled the two-job cap every tick and
# starved remote_machine_sync (and with it the ten-minute ai_balance reading).
sub utility_gate_verdict {
	my ($job, $line) = @_;
	return 0 unless defined $line && !ref $line;
	return 1 if defined $job && $job eq 'land_queue_watch'
		&& $line =~ /^land queue: (?:not a computer or server|not the coding box|not in view)\z/;
	return 1 if defined $job && $job eq 'intelligence_claim_watch'
		&& $line =~ /^claim board: (?:not a computer or server|not the coding box|not in view|not a checkout)\z/;
	return 0;
}

# --- Rust utility core cutover seam (Slice F2) -------------------------------
#
# The pure-Rust core at engine/crates/jawn-utility owns the utility schedule
# model (plan, due slots, pass cap, run stamps) at parity with the Perl code
# below. It is opt-in: setting misc/utility_rust_core is truthy (with a
# database) or JAWNOS_UTILITY_RUST is 1, on or yes. With the flag off, or the
# binary missing or erroring, the Perl loop stays authoritative: nothing
# changes and no job is stopped.
our $utility_rust_noted;
# Compact per-tick cutover (Slice F14): the schedule key the persistent bridge
# last cached, the anchors it holds, the effective/due maps it last sent and
# the last adopt input signature.
our $utility_rust_sched_key;
our %utility_rust_sent_anchor;
my %utility_rust_eff;
my %utility_rust_due;
our $utility_rust_adopt_sig;
# Schedule-key cache: the row ref, its last_change and the key computed for it.
our $utility_rust_key_cache;

sub utility_rust_enabled {
	my $env = $ENV{'JAWNOS_UTILITY_RUST'};
	return 1 if defined $env && $env =~ /^(?:1|on|yes)\z/i;
	my ($db) = eval { &subs::database_grabber() };
	if ($db) {
		my $val = eval { &subs::setting_grabber({ app => 'misc', setting => 'utility_rust_core' }) };
		return 1 if defined $val && $val ne '' && $val !~ /^(?:0|off|no|false)\z/i;
	}
	return 0;
}

sub utility_rust_bin {
	my $env = $ENV{'JAWNOS_UTILITY_BIN'};
	return $env if defined $env && length $env;
	foreach my $rel ('perl/jawn-utility/jawn-utility', 'engine/target/release/jawn-utility', 'engine/target/debug/jawn-utility') {
		return $rel if -f $rel && -x $rel;
	}
	return undef;
}

# A JSON-safe copy of a stored row: the live %$gb::timeouts carries the job
# CODE refs, which the blob never stores and the Rust core never sees.
sub utility_rust_data {
	my ($value) = @_;
	if (ref $value eq 'HASH') {
		my %out;
		foreach my $k (keys %{$value}) {
			next if $k eq 'subroutine';
			my $v = $value->{$k};
			next if ref $v eq 'CODE';
			$out{$k} = &utility_rust_data($v);
		}
		return \%out;
	}
	if (ref $value eq 'ARRAY') {
		return [ map { &utility_rust_data($_) } @{$value} ];
	}
	return $value;
}

# Copy the machine row with the caller-policy overrides the Perl loop layers
# on the interval, so the Rust plan resolves the same pace: the git_sync
# cadence, the navigation pace and the phone saver's stretch. A job whose
# pace is overridden is lifted out of its batch pool (its own interval is
# set and its group cleared) because the pure model reads the pool first.
sub utility_rust_row {
	my ($row, $policy) = @_;
	$policy ||= {};
	my $copy = &utility_rust_data($row);
	my $phone_saver = $policy->{'phone_saver'} ? 1 : 0;
	my $git_sync = $policy->{'git_sync_interval'} || 0;
	my $nav_pace = $policy->{'navigation_pace'} || 0;
	foreach my $t (sort keys %{$copy}) {
		next if $t =~ /^__/;
		my $u = $copy->{$t};
		next unless ref $u eq 'HASH';
		my $pool = &subs::batch_interval($copy, $t);
		my $interval = defined $pool ? $pool : ($u->{'interval'} || 0);
		if ($t eq 'git_sync' && $git_sync > 0) {
			$interval = $git_sync;
			$u->{'interval'} = $interval;
			$u->{'group'} = '';
		}
		if ($t eq 'navigation' && $interval > 0 && $nav_pace > 0 && $nav_pace < $interval) {
			$interval = $nav_pace;
			$u->{'interval'} = $interval;
			$u->{'group'} = '';
		}
		if ($phone_saver && $t ne 'navigation' && $interval > 0) {
			$interval = $interval * 4;
			$interval = 300 if $interval < 300;
			$u->{'interval'} = $interval;
			$u->{'group'} = '';
		}
	}
	return $copy;
}

# Run one jawn-utility mode single-shot: JSON on stdin, decode JSON stdout.
# Any failure (missing file, a non-zero exit, bad output) returns undef so the
# caller falls back to Perl; it never dies into the runner.
sub utility_rust_call_single {
	my ($mode, $request) = @_;
	my $bin = &utility_rust_bin();
	return undef unless defined $bin && length $bin && -f $bin;
	my $json = eval { encode_json($request) };
	return undef unless defined $json;
	my ($out_text, $status, $pid);
	my $ran = eval {
		local $SIG{PIPE} = 'IGNORE';
		my ($err_fh) = tempfile('jawn-utility-err-XXXXXX', TMPDIR => 1, UNLINK => 1);
		$pid = open3(my $in, my $out, $err_fh, $bin, $mode);
		print {$in} $json;
		close $in;
		$out_text = do { local $/; <$out> };
		close $out;
		$status = (waitpid($pid, 0) == $pid) ? $? : -1;
		$pid = 0;
		1;
	};
	if (!$ran) {
		if ($pid) { eval { kill 'TERM', $pid }; eval { waitpid($pid, 0) }; }
		return undef;
	}
	return undef unless defined $status && $status == 0;
	my $decoded = eval { decode_json($out_text) };
	return undef if $@ || !defined $decoded;
	return $decoded;
}

# --- persistent bridge child (Slice F8) -------------------------------------
#
# A long-lived runner should not exec jawn-utility on every 5-second tick. When
# the flag is on, one child (`jawn-utility bridge`) is started once with a
# stdin/stdout pipe pair and kept for this process's life; each call writes one
# JSON request line ({mode => ..., ...request}) and reads one JSON response
# line under a bounded wait. On any error, timeout or EOF the child is closed
# and reaped, restarted once for a retry, and then the single-shot exec above
# takes over. With the flag off no child is ever spawned.
our %utility_rust_bridge;
our $utility_rust_bridge_off;
our $utility_rust_bridge_noted;
our $utility_rust_bridge_timeout = 5;

END { &utility_rust_bridge_close(); }

sub utility_rust_bridge_note {
	my ($why) = @_;
	return if $utility_rust_bridge_noted;
	$utility_rust_bridge_noted = 1;
	my $line = 'utility rust core: ' . ($why || 'bridge') . ' failed; falling back to the single-shot exec';
	if ($log) { $log->info($line) } else { print STDERR "$line\n" }
}

sub utility_rust_bridge_close {
	&utility_rust_sched_reset();
	return unless %utility_rust_bridge;
	my $owner = $utility_rust_bridge{'owner'};
	my $in = $utility_rust_bridge{'in'};
	my $out = $utility_rust_bridge{'out'};
	my $pid = $utility_rust_bridge{'pid'};
	%utility_rust_bridge = ();
	eval { close $in if $in };
	eval { close $out if $out };
	# Only the process that spawned the child may signal and reap it; a forked
	# subprocessor that inherited the handles closes its copies and leaves the
	# parent's child alone.
	return unless defined $pid && defined $owner && $owner == $$;
	my $reaped = 0;
	for my $step (1 .. 20) {
		my $r = eval { waitpid($pid, WNOHANG) };
		if (defined $r && $r == $pid) { $reaped = 1; last }
		last if defined $r && $r == -1;
		eval { kill 'TERM', $pid } if $step == 5;
		eval { kill 'KILL', $pid } if $step == 15;
		select(undef, undef, undef, 0.05);
	}
	eval { waitpid($pid, 0) } unless $reaped;
}

sub utility_rust_bridge {
	return undef if $utility_rust_bridge_off;
	return \%utility_rust_bridge if $utility_rust_bridge{'pid'} && $utility_rust_bridge{'in'} && $utility_rust_bridge{'out'};
	return undef unless &utility_rust_enabled();
	my $bin = &utility_rust_bin();
	return undef unless defined $bin && length $bin && -f $bin;
	my ($err_fh) = tempfile('jawn-utility-bridge-err-XXXXXX', TMPDIR => 1, UNLINK => 1);
	my ($in, $out, $pid);
	my $ok = eval {
		$pid = open3($in, $out, $err_fh, $bin, 'bridge');
		$in->autoflush(1);
		1;
	};
	return undef unless $ok && $pid;
	%utility_rust_bridge = (
		in => $in, out => $out, pid => $pid, buf => '', owner => $$, bin => $bin,
	);
	return \%utility_rust_bridge;
}

sub utility_rust_bridge_readline {
	my ($handle, $timeout) = @_;
	my $out = $handle->{'out'};
	return undef unless $out;
	if (defined $handle->{'buf'} && $handle->{'buf'} =~ s/^(.*?)\n//s) {
		return $1;
	}
	my $line;
	my $ok = eval {
		local $SIG{ALRM} = sub { die "bridge read timeout\n" };
		alarm($timeout || $utility_rust_bridge_timeout || 5);
		$line = readline($out);
		alarm(0);
		1;
	};
	alarm(0);
	return undef unless $ok && defined $line;
	$line =~ s/\r?\n\z//;
	return $line;
}

sub utility_rust_bridge_call {
	my ($mode, $request) = @_;
	my $handle = &utility_rust_bridge();
	return undef unless $handle;
	my $payload = ref $request eq 'HASH' ? { %{$request} } : {};
	$payload->{'mode'} = $mode;
	my $json = eval { encode_json($payload) };
	return undef unless defined $json;
	$json =~ s/[\r\n]+/ /g;
	my $in = $handle->{'in'};
	my $ok = eval {
		local $SIG{PIPE} = 'IGNORE';
		my $line = "$json\n";
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($in, $line, length($line) - $off, $off);
			last unless defined $n && $n > 0;
			$off += $n;
		}
		$off == length($line) ? 1 : 0;
	};
	return undef unless $ok;
	my $line = &utility_rust_bridge_readline($handle, $utility_rust_bridge_timeout);
	return undef unless defined $line;
	my $decoded = eval { decode_json($line) };
	return undef if $@ || !defined $decoded;
	return $decoded;
}

# Send one already-built JSON line (with its newline) over the bridge and
# decode the one-line answer. Used by the compact `due` tick, which builds
# its ~180-byte request by concatenation to skip the hash and encoder cost.
sub utility_rust_bridge_send {
	my ($line, $timeout) = @_;
	my $handle = &utility_rust_bridge();
	return undef unless $handle;
	my $in = $handle->{'in'};
	my $ok = eval {
		local $SIG{PIPE} = 'IGNORE';
		my $off = 0;
		my $len = length $line;
		while ($off < $len) {
			my $n = syswrite($in, $line, $len - $off, $off);
			last unless defined $n && $n > 0;
			$off += $n;
		}
		$off == $len ? 1 : 0;
	};
	return undef unless $ok;
	my $resp = &utility_rust_bridge_readline($handle, $timeout);
	return undef unless defined $resp;
	my $decoded = eval { decode_json($resp) };
	return undef if $@ || !defined $decoded;
	return $decoded;
}

# Route a mode call through the persistent bridge when the flag is on: start
# or reuse the child, send one line, decode one line. Any failure closes the
# child and retries once with a fresh one; if that also fails the bridge is
# marked unavailable for this process and the single-shot exec above is used.
sub utility_rust_call {
	my ($mode, $request) = @_;
	my $bin = &utility_rust_bin();
	return undef unless defined $bin && length $bin && -f $bin;
	if (&utility_rust_enabled() && !$utility_rust_bridge_off) {
		my $first = &utility_rust_bridge_call($mode, $request);
		return $first if defined $first;
		&utility_rust_bridge_close();
		my $retry = &utility_rust_bridge_call($mode, $request);
		return $retry if defined $retry;
		&utility_rust_bridge_close();
		$utility_rust_bridge_off = 1;
		&utility_rust_bridge_note('bridge');
	}
	return &utility_rust_call_single($mode, $request);
}

sub utility_rust_note_fallback {
	my ($why) = @_;
	return if $utility_rust_noted;
	$utility_rust_noted = 1;
	my $line = 'utility rust core: ' . ($why || 'call') . ' failed or is missing; using the Perl schedule';
	if ($log) { $log->info($line) } else { print STDERR "$line\n" }
}

# The compact per-tick cutover (Slice F14): the persistent bridge caches the
# machine row under a schedule key derived from the row's config (toggles,
# intervals, groups, pools, last_change) and answers each tick from it, with
# only the anchors that moved sent as a delta. The row is shipped again only
# when the key changes; a config-only idle tick is one small line each way.
sub utility_rust_schedule_key {
	my ($row) = @_;
	my $lc = (ref $row->{'__settings'} eq 'HASH') ? ($row->{'__settings'}->{'last_change'} // '') : '';
	my $cache = $utility_rust_key_cache;
	return $cache->{'key'} if $cache && $cache->{'row'} == $row && $cache->{'lc'} eq "$lc";
	my @parts;
	my $groups = $row->{'__batch_groups'};
	push @parts, 'bg=' . (ref $groups ? (eval { encode_json(&utility_rust_data($groups)) } // '') : '');
	foreach my $t (sort keys %{$row}) {
		next if $t =~ /^__/;
		my $u = $row->{$t};
		next unless ref $u eq 'HASH';
		push @parts, join(':', $t, ($u->{'toggle'} // ''), ($u->{'interval'} // ''), ($u->{'group'} // ''));
	}
	my $key = md5_sum(join("\n", @parts));
	$utility_rust_key_cache = { row => $row, lc => "$lc", key => $key };
	return $key;
}

sub utility_rust_anchor_map {
	my ($row) = @_;
	my %anchors;
	foreach my $t (sort keys %{$row}) {
		next if $t =~ /^__/;
		my $u = $row->{$t};
		next unless ref $u eq 'HASH';
		$anchors{$t} = [ ($u->{'last_run'} || 0), ($u->{'last_attempt'} || 0) ];
	}
	return \%anchors;
}

sub utility_rust_sched_reset {
	$utility_rust_sched_key = undef;
	%utility_rust_sent_anchor = ();
	%utility_rust_eff = ();
	%utility_rust_due = ();
}

# Full single-shot plan fallback (the pre-F14 request shape), used when the
# persistent bridge is not available so a one-off call still answers.
sub utility_rust_plan_single {
	my ($row, $pass_cap, $phone_saver) = @_;
	my $policy_row = &utility_rust_row($row, {
		phone_saver => $phone_saver,
		git_sync_interval => &subs::sync_update_interval_get(),
		navigation_pace => &subs::navigation_pace(),
	});
	my @callable;
	foreach my $t (sort keys %{$row}) {
		next if $t =~ /^__/;
		my $u = $row->{$t};
		next unless ref $u eq 'HASH';
		push @callable, $t if $u->{'subroutine'} && ($u->{'toggle'} // '') eq 'on';
	}
	my $response = &utility_rust_call('plan', {
		controls => { self => $policy_row },
		machine => 'self',
		now => &subs::rightNow(),
		pass_cap => $pass_cap,
		callable => \@callable,
	});
	if (ref $response ne 'HASH' || ref $response->{'jobs'} ne 'ARRAY') {
		&utility_rust_note_fallback('plan');
		return undef;
	}
	%utility_rust_eff = ();
	%utility_rust_due = ();
	foreach my $rj (@{$response->{'jobs'}}) {
		next unless ref $rj eq 'HASH' && defined $rj->{'name'};
		$utility_rust_eff{$rj->{'name'}} = int(($rj->{'effective_seconds'} || 0) * 1000 + 0.5);
		$utility_rust_due{$rj->{'name'}} = $rj->{'due_ms'} || 0 if defined $rj->{'due_ms'};
	}
	return { ok => 1 };
}

# Ask the Rust core for this tick: the cached schedule (sent only when the
# config key changes) plus the anchor deltas, answered as one compact line of
# [name, effective_ms, due_ms] triples. Falls back to the single-shot plan
# when no bridge is up, then to undef (the Perl loop) on any failure.
sub utility_rust_plan {
	my ($row, $pass_cap, $phone_saver) = @_;
	return undef unless &utility_rust_enabled();
	my $bridge = &utility_rust_bridge();
	return &utility_rust_plan_single($row, $pass_cap, $phone_saver) unless $bridge;
	my $key = &utility_rust_schedule_key($row);
	if (!defined $utility_rust_sched_key || $utility_rust_sched_key ne $key) {
		my $scheduled = &utility_rust_bridge_call('schedule', {
			key => $key,
			row => &utility_rust_data($row),
		});
		if (ref $scheduled ne 'HASH' || !$scheduled->{'ok'}) {
			&utility_rust_bridge_close();
			$utility_rust_bridge_off = 1;
			&utility_rust_bridge_note('schedule');
			&utility_rust_sched_reset();
			return &utility_rust_plan_single($row, $pass_cap, $phone_saver);
		}
		$utility_rust_sched_key = $key;
		my $anchors = &utility_rust_anchor_map($row);
		%utility_rust_sent_anchor = %{$anchors};
		%utility_rust_eff = ();
		%utility_rust_due = ();
	}
	my @deltas;
	foreach my $t (sort keys %{$row}) {
		next if $t =~ /^__/;
		my $u = $row->{$t};
		next unless ref $u eq 'HASH';
		my $lr = $u->{'last_run'} || 0;
		my $la = $u->{'last_attempt'} || 0;
		my $sent = $utility_rust_sent_anchor{$t};
		if (!$sent || $sent->[0] != $lr || $sent->[1] != $la) {
			push @deltas, [ $t, $lr, $la ];
			$utility_rust_sent_anchor{$t} = [ $lr, $la ];
		}
	}
	my $psave = $phone_saver ? 1 : 0;
	my $sync = int(&subs::sync_update_interval_get() || 0);
	my $nav = int(&subs::navigation_pace() || 0);
	my $now_ms = int(&subs::rightNow() || 0);
	my $deltas_json = @deltas ? ', "anchors":' . encode_json(\@deltas) : '';
	my $line = '{"mode":"due","key":"' . $key . '","now":' . $now_ms
		. ',"pass_cap":' . int($pass_cap || 0)
		. ',"policy":{"phone_saver":' . $psave
		. ',"sync_cadence_seconds":' . $sync
		. ',"navigation_pace_seconds":' . $nav . '}'
		. $deltas_json . "}\n";
	my $response = &utility_rust_bridge_send($line);
	if (ref $response ne 'HASH' || !$response->{'ok'}
		|| ref $response->{'eff'} ne 'ARRAY' || ref $response->{'due'} ne 'ARRAY') {
		&utility_rust_bridge_close();
		$utility_rust_bridge_off = 1;
		&utility_rust_bridge_note('due');
		&utility_rust_sched_reset();
		return &utility_rust_plan_single($row, $pass_cap, $phone_saver);
	}
	foreach my $pair (@{$response->{'eff'}}) {
		next unless ref $pair eq 'ARRAY' && defined $pair->[0];
		$utility_rust_eff{$pair->[0]} = $pair->[1] || 0;
	}
	foreach my $pair (@{$response->{'due'}}) {
		next unless ref $pair eq 'ARRAY' && defined $pair->[0];
		$utility_rust_due{$pair->[0]} = $pair->[1] || 0;
	}
	return { ok => 1 };
}

# Apply one finished run to a job row through the Rust core and copy its
# stamps back into the Perl row. Returns 1 when the core stamped the job, 0
# when it failed (the runner then keeps the Perl stamps). With a cached
# schedule the request carries only the job name and run (`key`/`name`), the
# bridge stamps the cached job in place and answers only the stamped fields
# (Slice F14); otherwise the whole job object is sent single-shot.
sub utility_rust_apply_run {
	my ($u, $run, $name) = @_;
	my $stamped;
	if (defined $name && defined $utility_rust_sched_key && !$utility_rust_bridge_off) {
		$stamped = &utility_rust_bridge_call('apply-run', {
			key => $utility_rust_sched_key,
			name => $name,
			run => $run,
		});
		if (ref $stamped ne 'HASH') {
			&utility_rust_bridge_close();
			$utility_rust_bridge_off = 1;
			&utility_rust_bridge_note('apply-run');
			&utility_rust_sched_reset();
		}
	}
	if (ref $stamped ne 'HASH') {
		$stamped = &utility_rust_call('apply-run', {
			job => &utility_rust_data($u),
			run => $run,
		});
	}
	if (ref $stamped ne 'HASH') {
		&utility_rust_note_fallback('apply-run');
		return 0;
	}
	foreach my $key (qw(last_attempt last_run last_runtime last_cpu last_runtimes last_cpus runtime_avg cpu_avg last_effect)) {
		next unless exists $stamped->{$key};
		$u->{$key} = $stamped->{$key};
	}
	if (defined $name && defined $utility_rust_sched_key) {
		$utility_rust_sent_anchor{$name} = [ ($u->{'last_run'} || 0), ($u->{'last_attempt'} || 0) ];
	}
	return 1;
}

# --- Rust adoption/migration cutover (Slice F9) ------------------------------
#
# The pure settings migrations and the per-job good/bad status live in the
# Rust core's `adopt` mode since F6. With the flag on, utility_controller asks
# the core for the same migrations (defaults merge, relay ungroup, clothesline
# retire, navigation default, pristine inherit), the device-row prune and each
# job's status; with the flag off or any core failure the Perl expressions
# below run unchanged.

# Copy one job's fields from the Rust-mutated row into the live row in place:
# the live row's subroutine CODE refs and its hash identity stay, so the
# aliased %gb::timeouts tree keeps working.
sub utility_rust_copy_job {
	my ($row, $rust_row, $t, $keys) = @_;
	return 0 unless ref $rust_row->{$t} eq 'HASH';
	my $src = $rust_row->{$t};
	my $dst = $row->{$t};
	$dst = $row->{$t} = {} unless ref $dst eq 'HASH';
	$keys ||= [ sort keys %{$src} ];
	my $changed = 0;
	foreach my $k (@{$keys}) {
		next if $k eq 'subroutine';
		next unless exists $src->{$k};
		my $v = $src->{$k};
		next if ref $v eq 'CODE';
		my $old = $dst->{$k};
		my $same;
		if (!defined $old && !defined $v) { $same = 1 }
		elsif (!defined $old || !defined $v) { $same = 0 }
		elsif (ref $old || ref $v) { $same = eval { encode_json($old) eq encode_json($v) } ? 1 : 0 }
		else { $same = ("$old" eq "$v") ? 1 : 0 }
		next if $same;
		$dst->{$k} = ref $v ? clone $v : $v;
		$changed = 1;
	}
	return $changed;
}

# The adopt input signature (Slice F14): the migration result depends only on
# the row's config (the same signature the schedule key uses) plus the
# defaults and the legacy row. Those two are cached by hash identity (holding
# the reference so the address cannot be reused), so a steady tick hashes only
# the machine row.
our %utility_rust_sig_cache;
sub utility_rust_map_sig {
	my ($map) = @_;
	return '' unless ref $map eq 'HASH';
	my $addr = 0 + $map;
	my $entry = $utility_rust_sig_cache{$addr};
	return $entry->[1] if $entry && $entry->[0] == $map;
	my @parts;
	for my $t (sort keys %{$map}) {
		next if $t =~ /^__/;
		my $u = $map->{$t};
		next unless ref $u eq 'HASH';
		push @parts, join(':', $t, ($u->{'toggle'} // ''), ($u->{'interval'} // ''), ($u->{'group'} // ''));
	}
	my $sig = md5_sum(join("\n", @parts));
	$utility_rust_sig_cache{$addr} = [ $map, $sig ];
	return $sig;
}

sub utility_rust_adopt_sig {
	my ($row, $defaults, $legacy) = @_;
	my $lc = (ref $row->{'__settings'} eq 'HASH') ? ($row->{'__settings'}->{'last_change'} // '') : '';
	return &utility_rust_schedule_key($row) . '|lc=' . $lc . '|'
		. &utility_rust_map_sig($defaults) . '|' . &utility_rust_map_sig($legacy);
}

# Run the Rust core's `adopt` row migrations on this machine row and apply its
# answer back in place. Returns ($ran, $changed): $ran is 1 when the core
# answered (or the same unchanged input was already migrated in this process)
# and 0 when the flag is off or the call failed (the caller then runs the Perl
# migrations unchanged).
sub utility_rust_adopt_row {
	my ($row, $opts) = @_;
	$opts ||= {};
	return (0, 0) unless ref $row eq 'HASH' && &utility_rust_enabled();
	my $defaults = ref $opts->{'defaults'} eq 'HASH' ? $opts->{'defaults'} : undef;
	my $legacy = ref $opts->{'legacy'} eq 'HASH' ? $opts->{'legacy'} : undef;
	my $sig = &utility_rust_adopt_sig($row, $defaults, $legacy);
	if (defined $utility_rust_adopt_sig && $utility_rust_adopt_sig eq $sig) {
		return (1, 0);
	}
	my $request = {
		row => &utility_rust_data($row),
		defaults => ($defaults ? &utility_rust_data($defaults) : {}),
		relay_ungroup => 1,
		clothesline => 1,
		navigation => 1,
		merge_defaults => ($defaults ? 1 : 0),
		inherit => ($legacy ? 1 : 0),
	};
	$request->{'legacy'} = &utility_rust_data($legacy) if $legacy;
	my $response = &utility_rust_call('adopt', $request);
	if (ref $response ne 'HASH' || ref $response->{'row'} ne 'HASH') {
		&utility_rust_note_fallback('adopt');
		$utility_rust_adopt_sig = undef;
		return (0, 0);
	}
	my $rust_row = $response->{'row'};
	my $changed = 0;
	if ($response->{'merge_defaults'}) {
		foreach my $t (sort keys %{$rust_row}) {
			next if $t =~ /^__/;
			next if exists $row->{$t};
			my $fresh = (ref $defaults->{$t} eq 'HASH') ? $defaults->{$t} : $rust_row->{$t};
			$row->{$t} = clone $fresh;
			$changed = 1;
		}
	}
	foreach my $pair ( [ 'relay_ungroup', 'remote_relay' ], [ 'relay_ungroup', 'remote_machine_sync' ], [ 'clothesline', 'clothesline' ], [ 'navigation', 'navigation' ] ) {
		my ($op, $job) = @{$pair};
		next unless $response->{$op};
		$changed = 1 if &utility_rust_copy_job($row, $rust_row, $job);
	}
	if ($response->{'inherit'} && !$response->{'relay_ungroup'} && !$response->{'clothesline'}) {
		foreach my $t (sort keys %{$rust_row}) {
			next if $t =~ /^__/;
			$changed = 1 if &utility_rust_copy_job($row, $rust_row, $t, [ 'toggle', 'interval' ]);
		}
	}
	if ($response->{'relay_ungroup'} || $response->{'clothesline'}) {
		$row->{'__settings'} ||= {};
		$row->{'__settings'}->{'last_change'} = $opts->{'now'} if defined $opts->{'now'};
		$changed = 1;
	}
	elsif ($response->{'inherit'} && !$response->{'relay_ungroup'} && !$response->{'clothesline'}) {
		$row->{'__settings'} ||= {};
		$row->{'__settings'}->{'last_change'} = $opts->{'now'} if defined $opts->{'now'};
		$changed = 1;
	}
	$utility_rust_adopt_sig = &utility_rust_adopt_sig($row, $defaults, $legacy);
	$utility_rust_key_cache = undef;
	return (1, $changed ? 1 : 0);
}

# Ask the Rust core for one job's good/bad status (`adopt` mode's status op).
# Returns the status word or undef when the core failed; the caller guards the
# flag and the fractional pace (the adopt op takes an integer effective
# seconds, so a fractional pace keeps the Perl comparison).
sub utility_rust_status {
	my ($now, $last_run, $effective) = @_;
	my $response = &utility_rust_call('adopt', {
		status => 1,
		now_ms => int($now || 0),
		last_run_ms => int($last_run || 0),
		effective_seconds => int($effective || 0),
	});
	if (ref $response ne 'HASH' || !defined $response->{'status'}
		|| ($response->{'status'} ne 'good' && $response->{'status'} ne 'bad')) {
		&utility_rust_note_fallback('adopt status');
		return undef;
	}
	return $response->{'status'};
}

# Run the Rust core's device-row prune and delete the removed rows from the
# live controls tree. Returns ($ran, $changed).
sub utility_rust_prune {
	my ($controls, $device_types, $defaults) = @_;
	return (0, 0) unless ref $controls eq 'HASH' && &utility_rust_enabled();
	my $response = &utility_rust_call('adopt', {
		prune => 1,
		controls => &utility_rust_data($controls),
		device_types => [ grep { defined $_ && !ref $_ && length $_ } @{$device_types || []} ],
		defaults => (ref $defaults eq 'HASH' ? &utility_rust_data($defaults) : {}),
	});
	if (ref $response ne 'HASH' || ref $response->{'removed'} ne 'ARRAY') {
		&utility_rust_note_fallback('adopt prune');
		return (0, 0);
	}
	my $changed = 0;
	foreach my $dt (@{$response->{'removed'}}) {
		next unless defined $dt && !ref $dt && length $dt;
		if (exists $controls->{$dt}) { delete $controls->{$dt}; $changed = 1; }
	}
	return (1, $changed ? 1 : 0);
}

sub utility_runner() {
	return if $gb::utility_functions_watcher == 0;
	# Give the servers and the WebView their few seconds first: a tree that has
	# just started should not also be starting work.
	return if $utility_boot_at && &subs::rightNow() - $utility_boot_at < 20000;
	# The definer runs from the controller, once. If that call was skipped (the
	# database busy under a land or a backup), every job is left without a
	# subroutine and the loop below then skips all of them in silence: the tree
	# looks alive, nothing syncs, and no line says why. Attach what is missing on
	# the first tick, and say how the tree looked, so the state is healed or at
	# least visible.
	unless ($gb::utility_bare_checked) {
		$gb::utility_bare_checked = 1;
		my $bare = &subs::utility_bare_jobs($gb::timeouts);
		$log->info('utility runner: first tick, ' . scalar(keys %{$gb::timeouts}) . ' slot(s), '
			. scalar(@{$bare}) . ' without a subroutine, master=' . &utility_master_pid() . ' tree=' . $$);
		if (scalar @{$bare}) {
			&utility_definer();
			$log->info('utility runner: attached ' . scalar(@{$bare}) . ' job(s) the controller never reached');
		}
		# Name the numbers that decide the three jobs the house rides on, once per
		# boot: the last silence had every slot populated and every routine attached,
		# so the reason was in these values and nowhere in the logs.
		foreach my $t ( 'remote_machine_sync', 'sync_kick', 'remote_relay' ) {
			my $u = $gb::timeouts->{$t};
			next unless ref $u eq 'HASH';
			my $pool = &subs::batch_interval($gb::timeouts, $t);
			my $span = (defined $pool ? $pool : ($u->{'interval'} || 0)) * 1000;
			my $anchor = $u->{'last_run'} || 0;
			$anchor = $u->{'last_attempt'} if ($u->{'last_attempt'} || 0) > $anchor;
			my $now_at = &subs::rightNow();
			my $due = ($anchor && $span) ? (int($anchor / $span) + 1) * $span : $now_at;
			$log->info('utility runner: ' . $t . ' toggle=' . ($u->{'toggle'} || '-')
				. ' interval=' . ($u->{'interval'} || '-')
				. ' pool=' . (defined $pool ? $pool : '-')
				. ' last_run=' . ($u->{'last_run'} || '-')
				. ' last_attempt=' . ($u->{'last_attempt'} || '-')
				. ' due=' . $due . ' now=' . $now_at . ' overdue=' . (($due <= $now_at) ? 'yes' : 'no')
				. ' subroutine=' . ($u->{'subroutine'} ? 'yes' : 'no'));
		}
	}
	# A short trace of the tick itself: whether the runner is being called at all,
	# and which slots it finds due. A job that starts is logged by its own effect;
	# a tick that starts nothing has no voice, and the house cannot tell a quiet
	# schedule from a dead one.
	$gb::utility_tick_n = ($gb::utility_tick_n || 0) + 1;
	my $trace = $gb::utility_tick_n <= 12;
	my $phone_saver = &subs::power_phone_saver_active();
	# The app's scheduled wake wants to know when the due work is done so it can
	# release the CPU before its 45s backstop. It is written only after a tick
	# that ran nothing, and removed as soon as a job starts, so a reader can tell
	# "everything due has finished" from "the tree is down or still working".
	my $idle_file = &subs::home('~/.president/utility_idle');
	my $pull_file = &subs::home('~/.president/sync_pull');
	# The app's beat marker: a new mtime is this machine's few seconds of being
	# briefly available, which is when peers get told they may pull.
	my $ready_file = &subs::home('~/.president/wake_ready');
	my $ready_at = (-e $ready_file) ? ((stat($ready_file))[9] || 0) : 0;
	my $ran = 0;
	my $next_due;
	my $started = 0;
	my $pending = 0;
	# Every job that ran on this tick, name => "wall/cpu" milliseconds, for the
	# one line below. An idle tick starts nothing and writes nothing.
	my %ran_jobs;
	# Resolve the cap once: `$started >= undef` is true in Perl, so a
	# missing or zero cap silently skipped every due job on every tick.
	my $pass_cap = &subs::utility_pass_cap_value($utility_pass_cap);
	# Optional cutover seam: let the Rust core plan this tick. When it is off
	# or fails, $rust_plan is falsy and the Perl loop plans exactly as before.
	# The core fills the per-job effective/due maps (compact deltas from the
	# cached schedule, Slice F14) instead of a per-tick job list.
	my $rust_plan = &utility_rust_plan($gb::timeouts, $pass_cap, $phone_saver);
	# A job's next slot only ever moves by its interval. The old check measured
	# the interval from the last completion, so every run started its interval
	# late by its own duration plus the tick: a five-minute job slipped about
	# three seconds a cycle (twelve minutes a day), and the ten-minute web fetch
	# beneath it carried that slip to every weather pull. Slots are aligned to
	# the epoch, so an hourly job keeps the same minute of the hour and a daily
	# one the same time of day; a restart rebuilds the same slot from last_run.
	foreach my $t ( sort keys %{$gb::timeouts} ) {
		next if $t =~ /^__/;
		my $u = $gb::timeouts->{$t};
		next unless $u->{'subroutine'} && $u->{'toggle'} eq 'on';
		my ($interval, $due_rust);
		if ($rust_plan && exists $utility_rust_eff{$t}) {
			# The Rust plan owns the pace, the caller policy and the slot grid this
			# tick: take its effective pace and due slot instead of recomputing the
			# Perl pool/policy path (Slice F14). The navigation gps_pace export and
			# the remote_machine_sync nudge stay here.
			$interval = ($utility_rust_eff{$t} || 0) / 1000;
			$due_rust = $utility_rust_due{$t} if defined $utility_rust_due{$t};
			if ($t eq 'navigation' && $interval > 0) {
				my $pace = &subs::navigation_pace();
				my $export = int($pace || $interval);
				if (!defined $gb::gps_pace_exported || $gb::gps_pace_exported != $export) {
					eval { write_file(&subs::home('~/.president/gps_pace'), $export); };
					$gb::gps_pace_exported = $export;
				}
			}
		}
		else {
		# A job in a batch pool runs on the pool's pace; one outside every pool
		# keeps its own interval.
		$interval = &subs::batch_interval($gb::timeouts, $t);
		$interval = $u->{'interval'} || 0 unless defined $interval;
		# The Dev panel's check cadence is the one control for the code sync: it
		# overrides the slow pool, so a worker can follow the trunk every 30
		# seconds while a server keeps the hour.
		if ($t eq 'git_sync') {
			my $want = &subs::sync_update_interval_get();
			$interval = $want if $want > 0;
		}
		# navigation keeps the machine's pace, but a running appointment whose app
		# asks for fixes more often than that moves the slot up to the app's own
		# rate (floored in subs::navigation_pace) instead of waiting for the slower
		# utility interval.
		if ($t eq 'navigation' && $interval > 0) {
			my $pace = &subs::navigation_pace();
			$interval = $pace if $pace && $pace < $interval;
			# The app's GPS service reads this file for its own sampling and wake
			# interval, so editing the navigation pool in Configure -> Sys moves
			# the phone's pace too. Written only when the value changes.
			my $export = int($pace || $interval);
			if (!defined $gb::gps_pace_exported || $gb::gps_pace_exported != $export) {
				eval { write_file(&subs::home('~/.president/gps_pace'), $export); };
				$gb::gps_pace_exported = $export;
			}
		}
		# The phone's idle saver stretches every utility except navigation while
		# the screen has been off, so the app can release the CPU between wakes.
		if ($phone_saver && $t ne 'navigation' && $interval > 0) {
			$interval = $interval * 4;
			$interval = 300 if $interval < 300;
		}
		}
		next if $interval <= 0;
		# read per job: another job in this same pass may have run for minutes
		my $now = &subs::rightNow();
		my $period = $interval * 1000;
		my $slot = $utility_slots{$t};
		if (!$slot || $slot->{'interval'} != $interval) {
			# last_run advances only on success, so a persisted attempt stamp also
			# holds a failing utility to its interval instead of retrying every tick
			my $due;
			if (defined $due_rust) {
				$due = $due_rust;
			}
			else {
				my $anchor = $u->{'last_run'} || 0;
				$anchor = $u->{'last_attempt'} if ($u->{'last_attempt'} || 0) > $anchor;
				$due = $anchor ? (int($anchor / $period) + 1) * $period : $now;
			}
			$slot = $utility_slots{$t} = {
				interval => $interval,
				due => $due,
			};
		}
		# a clock stepped backwards must not park a job longer than its interval
		$slot->{'due'} = $now if $slot->{'due'} > $now + $period;
		# A peer announced that it has new rows and is briefly up: run the sync
		# pass now, through the ordinary path, so it counts as this interval's run
		# (last_run is stamped below) and the panel's dot stays good.
		my $nudged = 0;
		if ($t eq 'remote_machine_sync') {
			my $nudge = &subs::cache_get({ app => '__president', context => 'remote_nudge', subcontext => 'pending' }) || 0;
			if ($nudge && $now - $nudge < 120000) {
				$slot->{'due'} = $now;
				$nudged = 1;
			}
		}
		if ($now < $slot->{'due'}) {
			$next_due = $slot->{'due'} if !defined $next_due || $slot->{'due'} < $next_due;
			next;
		}
		$log->info('utility tick ' . $gb::utility_tick_n . ': ' . $t . ' due (interval ' . $interval . ', started ' . $started . ')') if $trace;
		# This one stays due for the next tick, not this pass: the backlog is
		# drained a couple of jobs at a time (see $utility_pass_cap).
		# The pass cap and the gate-verdict refund below are caller policy kept
		# here: the Rust plan's own `selected` list is capped without knowing a
		# watcher returns its slot, so gating on it would delay a job the Perl loop
		# starts in the same tick after a refund. The plan's per-job pace and due
		# slot are what this loop takes from the core.
		if ($started >= $pass_cap) {
			$pending = 1;
			$next_due = $now if !defined $next_due || $now < $next_due;
			next;
		}
		$started++;

		if ($nudged) {
			&subs::cache_set({ app => '__president', context => 'remote_nudge', subcontext => 'pending' }, 0);
			$log->info('remote sync: a peer announced new rows; running the pass now');
		}
		# The controller checks this so a tick that ran a job still writes its runtime
		# stamps back on the slower refresh even when nothing else moved.
		$utility_runtime_changed = 1;
		$u->{'last_attempt'} = $now;
		# The app's early-release reader must not mistake a running job for an
		# idle tree: drop the marker before the work starts.
		if (!$ran) {
			eval { unlink $idle_file; };
			$ran = 1;
		}
		local $SIG{ALRM} = sub { die "TIMEOUT_EXCEEDED\n" };
		my $success = 0;
		my $effect;
		my $run_started = &subs::rightNow();
		my $cpu_started = &utility_cpu_ms();
		eval {
			alarm($u->{'timeout'} || 90);
			$effect = $u->{'subroutine'}->();
			$success = 1;
			alarm(0);
		};
		alarm(0);
		# The last attempt's length, not only the successful ones: a timeout and
		# a throw are exactly the runs whose cost the controller needs to show.
		my $run_error = $@;
		my $run_elapsed = &subs::rightNow() - $run_started;
		my $run_cpu = &utility_cpu_ms() - $cpu_started;
		$run_cpu = 0 if $run_cpu < 0;
		$run_cpu = int($run_cpu + 0.5);
		# When the Rust core planned this tick, it stamps the finished run too:
		# it reads the job object before the Perl stamps and copies the stamped
		# fields back into $u. On any error the Perl stamps below stand.
		my $rust_stamped = 0;
		if ($rust_plan) {
			$rust_stamped = &utility_rust_apply_run($u, {
				started_ms => $now,
				finished_ms => &subs::rightNow(),
				success => ($success == 1 ? true : false),
				effect => (defined $effect && !ref $effect ? $effect : undef),
				runtime_ms => ($run_elapsed >= 0 ? $run_elapsed : 0),
				cpu_ms => $run_cpu,
			}, $t);
		}
		unless ($rust_stamped) {
			$u->{'last_runtime'} = $run_elapsed >= 0 ? $run_elapsed : 0;
			$u->{'last_cpu'} = $run_cpu;
			my ($runtime_window, $runtime_average) = &subs::utility_runtime_window($u->{'last_runtimes'}, $u->{'last_runtime'}, 10);
			$u->{'last_runtimes'} = $runtime_window;
			$u->{'runtime_avg'} = $runtime_average;
			my ($cpu_window, $cpu_average) = &subs::utility_runtime_window($u->{'last_cpus'}, $run_cpu, 10);
			$u->{'last_cpus'} = $cpu_window;
			$u->{'cpu_avg'} = $cpu_average;
		}
		$ran_jobs{$t} = $u->{'last_runtime'} . '/' . $run_cpu;
		if ($run_error) {
			if ($run_error eq "TIMEOUT_EXCEEDED\n") {
				$log->error("Task '$t' took too long and was safely stopped.");
			} else {
				$log->error("Task '$t' threw an error but we caught it: $run_error");
			}
		}
		# The loop was blocked for the whole job, so the 2s heartbeat timer could
		# not fire while it ran. Prove the scheduler is alive between jobs: the
		# master's lease then measures one job, which is its own timeout, instead
		# of a whole pass of them. (After the error test above: an eval here would
		# clear the $@ it reads.)
		eval { &subs::subprocessor_heartbeat(); };
		if ($success == 1) {
			$u->{'last_run'} = &subs::rightNow() unless $rust_stamped;
			# A job may return a short line saying what it did (or that it found
			# nothing new) - the difference a running dot cannot show. Record it, so
			# the panel can show it, and log the line.
			if (defined $effect && !ref $effect && length $effect) {
				$effect =~ s/\s+/ /g;
				$effect = substr($effect, 0, 200);
				$u->{'last_effect'} = $effect unless $rust_stamped;
				$log->info("utility $t: $effect");
			}
		}
		# A watcher tick that only returned its gate verdict did no work. Give
		# its pass slot back and drop it from the tick's ran jobs, so two 4-5s
		# watchers cannot fill the two-job cap on every tick and starve sync. A
		# verdict that this machine is not the place for the watcher also holds
		# its next slot a minute out, so an idle tree writes utility_idle and
		# can sleep (a view opening reruns the tick from its route).
		my $gate_verdict = ($success == 1 && &utility_gate_verdict($t, $effect)) ? 1 : 0;
		my $gate_hold = 0;
		if ($gate_verdict) {
			$gate_hold = ($effect =~ /not in view\z/) ? 0 : 1;
			$started--;
			delete $ran_jobs{$t};
		}
		# The next slot is on the grid, not "one interval from when this one
		# finished": a slow run or a busy tick delays this run only, never every
		# run after it. A run that overruns its whole interval skips the slot it
		# missed rather than firing twice.
		my $done = &subs::rightNow();
		$slot->{'due'} = (int($done / $period) + 1) * $period;
		$slot->{'due'} = $done + $utility_gate_hold_ms
			if $gate_hold && $slot->{'due'} < $done + $utility_gate_hold_ms;
	}
	# A tick that only saw gate verdicts did no work: it must not keep the idle
	# marker away or log a busy line.
	$ran = 0 unless keys %ran_jobs;
	# A tick that ran anything names each job's wall/CPU milliseconds, even after
	# the first twelve: that line is the attribution a power audit needs. A tick
	# that started nothing stays silent after the twelfth, so an idle tree writes
	# no line at all.
	if ($trace || $ran) {
		my $costs = &subs::utility_cost_note(\%ran_jobs);
		$log->info('utility tick ' . $gb::utility_tick_n . ': ' . scalar(keys %{$gb::timeouts}) . ' slot(s), started ' . $started . ', ran ' . $ran . ($costs ? ' (' . $costs . ')' : ''));
	}
	# A new beat is also this machine's few seconds of availability. If the rows
	# have moved since the last beat, tell the peers, so they can run their delta
	# pull while we are up. The hold keeps utility_idle unwritten until they have
	# had their chance; a peer that says it needs the rows extends it.
	if ($ready_at > ($gb::announced_beat || 0)) {
		$gb::announced_beat = $ready_at;
		# Tell the house server this machine is awake, even when its tables did
		# not move: the directory is what peers ask when a stored name goes stale.
		&subs::subprocessor(sub { eval { &AddressDirectory::report('wake'); }; }, { name => 'address report' });
		my $digest = &subs::sync_digest_map();
		my $fingerprint = md5_sum(join ';', map {
			my $table = $digest->{$_};
			$_ . ':' . ($table->{'count'} || 0) . ':' . ($table->{'sum'} || 0) . ':' . ($table->{'max'} || 0)
		} sort keys %{$digest});
		my $announced = &subs::cache_get({ app => '__president', context => 'wake', subcontext => 'announced' }) || '';
		if ($fingerprint ne $announced) {
			&subs::cache_set({ app => '__president', context => 'wake', subcontext => 'announced', warranty => '-1d' }, $fingerprint);
			&subs::cache_set({ app => '__president', context => 'wake', subcontext => 'hold', warranty => '-1d' }, &subs::rightNow() + 15000);
			&subs::wake_hold_touch();
			&subs::subprocessor(sub { &subs::remote_available_announce(); }, { name => 'remote availability' });
		}
	}
	# Nothing was due on this tick: everything this wake asked for has finished.
	# The app's receiver reads the mtime and lets the phone sleep early. Write it
	# only when a new beat has arrived since the last mark, not on every idle
	# tick - a five-second write would keep the flash busy for nothing - and only
	# when no job is about to fall due, so a release never skips a beat that is
	# already at the door. A hold defers it while peers pull the announced rows.
	if (!$ran && !$pending && (!defined $next_due || $next_due > &subs::rightNow() + 12000)) {
		my $idle_at = (-e $idle_file) ? ((stat($idle_file))[9] || 0) : 0;
		my $hold = &subs::cache_get({ app => '__president', context => 'wake', subcontext => 'hold' }) || 0;
		# A peer reading rows from us is the one reason a wake may outlive its
		# hold: never let the app sleep in the middle of a pull we are serving.
		my $pull_at = (-e $pull_file) ? ((stat($pull_file))[9] || 0) * 1000 : 0;
		my $serving = ($pull_at && &subs::rightNow() - $pull_at < 15000) ? 1 : 0;
		eval { write_file($idle_file, &subs::rightNow()); } if $ready_at > $idle_at && $hold <= &subs::rightNow() && !$serving;
	}
}

sub utility_functions() {

	# One utility scheduler per machine. After a restart the old tree's scheduler
	# can overlap the new one (and a forked child can inherit a parent that is
	# still running); two first ticks then run the whole schedule twice, including
	# git_sync, and each pass can ask for its own restart - the double boot after
	# one update. The lock is held for this process's lifetime, the same way the
	# audio and video supervisors hold theirs. A duplicate logs once and returns
	# before registering any work.
	unless ($utility_lock) {
		my $lock_dir = &subs::home('~/.president');
		make_path($lock_dir) unless -d $lock_dir;
		my $lock_path = "$lock_dir/utility.lock";
		if (open(my $lock, '>>', $lock_path)) {
			# Close the lock in a child's exec rather than only in fork: an
			# inherited descriptor would keep the lock held after this process is
			# gone (see perl/Audio.pl).
			my $lock_flags = fcntl($lock, F_GETFD, 0);
			fcntl($lock, F_SETFD, ($lock_flags // 0) | FD_CLOEXEC) if defined $lock_flags;
			unless (flock($lock, LOCK_EX | LOCK_NB)) {
				my $why = "utility runner: another utility scheduler already holds $lock_path; this one will do no work";
				if ($log) { $log->info($why) } else { print STDERR "$why\n" }
				return;
			}
			$utility_lock = $lock;
		}
		else {
			# Never let a permissions problem disable the whole schedule: log it
			# and run anyway.
			my $why = "utility runner: cannot open $lock_path: $!; running without the single-instance lock";
			if ($log) { $log->info($why) } else { print STDERR "$why\n" }
		}
	}

	$gb::utility_functions_watcher = 1;
	# Pin the cap in this process too, so nothing here can read an
	# undefined one.
	$utility_pass_cap = &subs::utility_pass_cap_value($utility_pass_cap);
	$utility_boot_at = &subs::rightNow();
	print "Starting Alarm Clock\n";

	require './perl/Alarm.pl';
	# Bring up the JawnOS BLE bridge listener (the Tasker replacement).
	&subs::ble_listener_start();
	# Keep a pristine copy of the built-in utilities so newly added ones show up
	# for installs that already have their utilities configured.
	$gb::utility_defaults = clone $gb::timeouts unless $gb::utility_defaults;
	$gb::alarm_running = 0;
	$gb::budget_running = 0;
	$gb::utility_running = 0;
	$gb::housekeeping_running = 0;
	$gb::clothesline_running = 0;

	# The last utility state we persisted, so idle ticks don't keep rewriting the
	# setting and pinging every tab. A package variable, not a `my`: the nested
	# utility_controller below is a named sub, and a `my` here is not shared with it
	# (perl warns "will not stay shared"), so it was a fresh undef on every call -
	# the guard never matched and the blob was rewritten, and every tab pinged,
	# every five seconds.
	our $utility_controls_json;
	# The same blob's meaningful state (no per-run stamps) and when it was last
	# persisted, so a volatile stamp alone waits for the slower refresh below.
	our $utility_controls_stable;
	our $utility_controls_saved_at;
	# A volatile-only change is still written at this cadence, so the panel's
	# run times stay fresh without a settings write every five seconds.
	our $utility_controls_refresh_ms = 60_000;
	# The raw stored JSON and the tree it decoded to. An idle tick finds the stored
	# string byte-for-byte what the last read returned and reuses the tree instead
	# of parsing the whole multi-machine blob again: Mojo::JSON is pure Perl and
	# the ~90KB blob (11 machine rows x ~34 jobs) measured 36ms of CPU to decode,
	# every five seconds, when nothing in it had moved. Cleared when we write.
	our $utility_controls_decoded_raw;
	our $utility_controls_decoded;
	# Set when a copied runtime value or migration differs from the stored row, so
	# the periodic refresh still writes it; cleared once the stored string matches
	# what we hold again.
	our $utility_controls_pending;
	# The last navigation toggle the worker stored, so it can name the change in
	# the log (see the store below) - the other half of tracing a job that reads
	# off with nobody touching it.
	our %utility_nav_seen;

	sub utility_controller() {
		my $data = shift;
		my ($db,$database,$sql) = &subs::database_grabber();
		if ($db) {
			my $signatorial = &subs::signatorial_designer();
			my $real_device = &subs::device_setter();
			my $stored_controls = eval { return &subs::setting_grabber({ app => '__president', setting => 'utility_controller' }) };
			my $redecoded = 0;
			my $controls;
			if (defined $stored_controls && defined $utility_controls_decoded_raw
				&& $stored_controls eq $utility_controls_decoded_raw
				&& ref $utility_controls_decoded eq 'HASH') {
				# The stored blob is exactly the string we decoded last: reuse its tree
				# instead of paying the JSON parse again on an idle tick.
				$controls = $utility_controls_decoded;
			}
			else {
				$controls = eval { return decode_json $stored_controls } || {};
				$redecoded = 1;
				$utility_controls_decoded = $controls;
				$utility_controls_decoded_raw = $stored_controls;
			}
			my $dirty = 0;
			if (scalar keys %{$controls} == 0) {
				foreach my $dt ( ( $signatorial, @gb::device_types ) ) {
					$controls->{$dt} = clone $gb::timeouts;
				}
				$dirty = 1;
			}
			# This machine's own row, keyed by its signatorial. The runtime reads no
			# other key, so a missing row is created here.
			unless ($controls->{$signatorial}) {
				$controls->{$signatorial} = clone $gb::timeouts;
				$dirty = 1;
			}
			# With the Rust core enabled, one `adopt` call runs the row migrations
			# (defaults merge, relay ungroup, clothesline retire, navigation default,
			# pristine inherit) and the Perl migrations below are skipped (Slice F9).
			# With the flag off or the core failing, the Perl path below runs unchanged.
			my $rust_migrated = 0;
			{
				my ($ran, $row_changed) = &utility_rust_adopt_row($controls->{$signatorial}, {
					defaults => $gb::utility_defaults,
					legacy => $controls->{$real_device},
					now => &subs::rightNow(),
				});
				if ($ran) {
					$rust_migrated = 1;
					$dirty = 1 if $row_changed;
				}
			}
			if (!$rust_migrated) {
			# pick up any utilities added since this install was configured
			if ($gb::utility_defaults) {
				foreach my $t ( keys %{$gb::utility_defaults} ) {
					unless (exists $controls->{$signatorial}->{$t}) {
						$controls->{$signatorial}->{$t} = clone $gb::utility_defaults->{$t};
						$dirty = 1;
					}
				}
			}
			# The headless relay and the sync pass were cloned into the Fast pool, whose
			# fifteen minutes swallowed their own minute and two minutes: a relayed
			# change could sit for a quarter of an hour, and a machine synced only every
			# fifteen minutes. Return an untouched default row to the regular bin; the
			# runtime then keeps the job's own interval (see subs::utility_relay_ungroup).
			if (&subs::utility_relay_ungroup($controls->{$signatorial})) {
				# Stamp the row so this process adopts the healed copy now instead of
				# keeping the Fast-pool pace it loaded at boot.
				$controls->{$signatorial}->{'__settings'}->{'last_change'} = &subs::rightNow();
				$dirty = 1;
			}
			# The clothesline used to ride the Fast pool, whose fifteen minutes woke
			# it four times an hour to rebuild the learned day. It keeps its own
			# thirty-minute beat now; an untouched old default leaves the pool and
			# takes the new pace, so an existing machine slows down without the
			# person editing the pools. A row the person moved or paced is kept.
			if ($controls->{$signatorial}->{'clothesline'}
				&& ($controls->{$signatorial}->{'clothesline'}->{'group'} // '') eq 'fast'
				&& (($controls->{$signatorial}->{'clothesline'}->{'interval'} || 0) == 300)) {
				$controls->{$signatorial}->{'clothesline'}->{'group'} = '';
				$controls->{$signatorial}->{'clothesline'}->{'interval'} = 30 * 60;
				$controls->{$signatorial}->{'__settings'}->{'last_change'} = &subs::rightNow();
				$dirty = 1;
			}
			# The navigation default moved from ten minutes to four when the app's
			# GPS service began writing fixes on its own. A row still carrying the
			# old default with the job switched off takes the new pace; a row the
			# person actually configured keeps its value.
			if ($controls->{$signatorial}->{'navigation'}
				&& ($controls->{$signatorial}->{'navigation'}->{'toggle'} || 'off') eq 'off'
				&& ($controls->{$signatorial}->{'navigation'}->{'interval'} || 0) == 600
				&& !$controls->{$signatorial}->{'__batch_groups'}) {
				$controls->{$signatorial}->{'navigation'}->{'interval'} = 240;
				$dirty = 1;
			}
			# A row that was never edited through Configure is only the built-in
			# defaults cloned in when it was first created. Re-keying the rows from
			# device types to signatorials left the person's switches on the old
			# device-type rows, so a machine silently reverted to the defaults
			# (every job off). When our row is still pristine, take the matching
			# device-type row's switches and intervals and record the change so it
			# sticks and stops being re-derived.
			if (!$controls->{$signatorial}->{'__settings'}->{'last_change'} && $controls->{$real_device}) {
				my $pristine = 1;
				foreach my $t ( keys %{$gb::utility_defaults} ) {
					my $def = ($gb::utility_defaults->{$t}->{'toggle'} || 'off');
					my $cur = ($controls->{$signatorial}->{$t}->{'toggle'} || 'off');
					if ($cur ne $def) { $pristine = 0; last; }
				}
				if ($pristine) {
					foreach my $t ( keys %{$gb::utility_defaults} ) {
						my $legacy = $controls->{$real_device}->{$t} or next;
						foreach my $k ( qw/toggle interval/ ) {
							next unless defined $legacy->{$k};
							$controls->{$signatorial}->{$t}->{$k} = $legacy->{$k};
						}
					}
					$controls->{$signatorial}->{'__settings'}->{'last_change'} = &subs::rightNow();
					$dirty = 1;
				}
			}
			}
			# Prune the vestigial device-type rows: they exist only as the carry-over
			# source just above, so once no machine's row is still pristine they are
			# dead weight carried through every merge. Keep them while any row is
			# unset, so a machine that has not yet run this code can still inherit.
			if (grep { $controls->{$_} } @gb::device_types) {
				my ($rust_pruned, $pruned_changed) = &utility_rust_prune($controls, \@gb::device_types, $gb::utility_defaults);
				$dirty = 1 if $pruned_changed;
				if (!$rust_pruned) {
				my $is_pristine = sub {
					my $row = shift;
					foreach my $t ( keys %{$gb::utility_defaults} ) {
						my $def = ($gb::utility_defaults->{$t}->{'toggle'} || 'off');
						my $cur = ($row->{$t}->{'toggle'} || 'off');
						return 0 if $cur ne $def;
					}
					return 1;
				};
				my $any_pristine = 0;
				foreach my $k ( keys %{$controls} ) {
					next if grep { $_ eq $k } @gb::device_types;
					next unless $k =~ /^[0-9a-f]{32}$/;
					if ($is_pristine->($controls->{$k})) { $any_pristine = 1; last; }
				}
				unless ($any_pristine) {
					foreach my $dt ( @gb::device_types ) {
						if ($controls->{$dt}) { delete $controls->{$dt}; $dirty = 1; }
					}
				}
				}
			}
			# Adopt this machine's row into the runtime on first use (the process
			# starts from gb.pl's built-in defaults, which are not its config) and
			# again whenever the stored row was edited. The old check compared
			# last_change against gb.pl's (absent) value, so a row that was never
			# edited - undef > undef - was never adopted at all.
			my $row_lc = $controls->{$signatorial}->{'__settings'}->{'last_change'} || 0;
			my $cur_lc = $gb::timeouts->{'__settings'}->{'last_change'} || 0;
			if (&subs::utility_row_needs_adoption($gb::utility_adopted, $row_lc, $cur_lc)) {
				foreach my $t ( keys %{$gb::timeouts} ) {
					next if $t =~ /^__/;
					Mojo::IOLoop->remove($gb::timeouts->{$t}->{'loop'}) if $gb::timeouts->{$t}->{'loop'};
				}
				$gb::timeouts = $controls->{$signatorial};
				# `lasted_run` belongs to this process, not to the stored config: it says
				# when this runtime last actually executed a job. The controller copies
				# last_run/last_attempt/status/effect/runtime back into the blob (not
				# lasted_run), so the stored marker can sit for days. Adoption used to restore it verbatim, and the
				# tunnels watchdog read a days-old marker as "the worker has been stuck
				# for twelve intervals" on the first tick after every boot - resetting
				# every tunnel right when the mesh needed them. Start at now; the
				# watchdog then measures this process's own stall.
				&subs::utility_adopt_runtime($gb::timeouts, &subs::rightNow());
				$gb::utility_adopted = 1;
				$gb::utility_running = 0;
			}
			if ($gb::utility_running == 0) {
				$gb::utility_running = 1;
				&utility_definer();
				# The per-utility timers are gone: utility_runner (driven by the
				# controller tick) does the running, keyed off the persisted last_run.
				# Keep the manager interval floor set once here.
				foreach my $t ( keys %{$gb::timeouts} ) {
					if ($t eq 'manager' && (!$gb::timeouts->{$t}->{'interval'} || $gb::timeouts->{$t}->{'interval'} < (10 * 60)) ) {
						$gb::timeouts->{$t}->{'interval'} = 10 * 60;
					}
				}
				Mojo::IOLoop->start unless Mojo::IOLoop->is_running;

			}
			my $now = &subs::rightNow();
			my $writable = $dirty ? 1 : 0;
			my $changed = 0;
			foreach my $t ( keys %{$controls->{$signatorial}} ) {
				# private keys (__settings, __batch_groups) are not jobs
				next if $t =~ /^__/;
				# a utility added to gb.pl since this row was written is carried in the
				# row before the runtime has adopted it, so $gb::timeouts may lack it yet
				next unless $gb::timeouts->{$t};
				if ($gb::timeouts->{$t}->{'toggle'} eq 'on') {
					# A job in a pool has the pool's pace, so that is what its dot is
					# measured against.
					my $effective = &subs::batch_interval($gb::timeouts, $t);
					$effective = $gb::timeouts->{$t}->{'interval'} unless defined $effective && $effective > 0;
					$effective = &subs::sync_update_interval_get($signatorial) if $t eq 'git_sync';
					my $old_status = $controls->{$signatorial}->{$t}->{'status'};
					my $was = $controls->{$signatorial}->{$t};
					my $live = $gb::timeouts->{$t};
					foreach my $field (qw(last_run last_attempt last_effect last_runtime last_runtimes runtime_avg last_cpu last_cpus cpu_avg lasted_run)) {
						my ($left, $right) = ($was->{$field}, $live->{$field});
						$changed = 1 if (defined $left ? 1 : 0) != (defined $right ? 1 : 0) || (defined $left && "$left" ne "$right");
					}
					# The good/bad status is trivial arithmetic and stays in Perl:
					# asking the core per job cost one round trip each (Slice F14).
					my $status = ($now - $gb::timeouts->{$t}->{'last_run'} > $effective * 5 * 1000) ? 'bad' : 'good';
					$controls->{$signatorial}->{$t}->{'status'} = $status;
					$writable = 1;
					$changed = 1 if ($old_status // '') ne ($controls->{$signatorial}->{$t}->{'status'} // '');
					$controls->{$signatorial}->{$t}->{'last_run'} = $gb::timeouts->{$t}->{'last_run'};
					$controls->{$signatorial}->{$t}->{'last_attempt'} = $gb::timeouts->{$t}->{'last_attempt'};
					$controls->{$signatorial}->{$t}->{'last_effect'} = $gb::timeouts->{$t}->{'last_effect'};
					$controls->{$signatorial}->{$t}->{'last_runtime'} = $gb::timeouts->{$t}->{'last_runtime'};
					$controls->{$signatorial}->{$t}->{'last_runtimes'} = $gb::timeouts->{$t}->{'last_runtimes'};
					$controls->{$signatorial}->{$t}->{'runtime_avg'} = $gb::timeouts->{$t}->{'runtime_avg'};
					$controls->{$signatorial}->{$t}->{'last_cpu'} = $gb::timeouts->{$t}->{'last_cpu'};
					$controls->{$signatorial}->{$t}->{'last_cpus'} = $gb::timeouts->{$t}->{'last_cpus'};
					$controls->{$signatorial}->{$t}->{'cpu_avg'} = $gb::timeouts->{$t}->{'cpu_avg'};
					# `lasted_run` is the runtime's real-execution marker, and the signal
					# the tunnels watchdog measures. It used to stay only in memory and
					# adoption restored whatever the blob held, so the marker never aged
					# past the last write and a stall could not be told from a boot.
					$controls->{$signatorial}->{$t}->{'lasted_run'} = $gb::timeouts->{$t}->{'lasted_run'};
				}
				else {
					$changed = 1 if defined $controls->{$signatorial}->{$t}->{'last_run'}
						|| defined $controls->{$signatorial}->{$t}->{'status'};
					$controls->{$signatorial}->{$t}->{'last_run'} = undef;
					$controls->{$signatorial}->{$t}->{'status'} = undef;
				}
			}
			$utility_controls_pending = 1 if $changed || $dirty || $utility_runtime_changed;
			$utility_runtime_changed = 0;
			if ($writable == 1) {
				my $saved_now = &subs::rightNow();
				my $refresh = $utility_controls_refresh_ms > 0 ? $utility_controls_refresh_ms : 60_000;
				my $stale = !defined $utility_controls_saved_at || ($saved_now - $utility_controls_saved_at) >= $refresh;
				# An idle tick with every slot unchanged used to fingerprint and re-encode
				# the whole multi-machine tree every five seconds, only to find the stored
				# JSON byte-for-byte what it already held. The decode is cached by its raw
				# string above; touch the fingerprint and the encode only when something
				# moved (a migration, a decoded change, a job that ran) or the refresh is
				# due. Persist conditions and the refresh clock are unchanged.
				my $maybe_changed = $dirty || $redecoded || $changed || $utility_controls_pending
					|| !defined $utility_controls_stable;
				my $stable = $utility_controls_stable;
				my $stable_changed = 0;
				if ($maybe_changed) {
					$stable = &subs::utility_controller_fingerprint($controls);
					$stable_changed = !defined $utility_controls_stable || $stable ne $utility_controls_stable;
				}
				if ($maybe_changed && ($dirty || $stable_changed || $stale)) {
					my $jcontrols = encode_json &subs::utility_controller_json_safe($controls);
					# Only persist + broadcast when something actually changed. This used
					# to rewrite the setting and message every tab several times a minute
					# even when nothing had moved.
					if (!defined $utility_controls_json || $jcontrols ne $utility_controls_json) {
						# Stamp our own row's age before persisting so a peer merging this blob
						# keeps OUR copy of our row over its staler one (merge_database merges
						# the utility blob per key by __settings.last_change), and so the
						# last-run time a peer's card shows tracks us.
						$controls->{$signatorial}->{'__settings'}->{'last_change'} = &subs::rightNow();
						# This row is the runtime's own now: record the stamp just written, or
						# the next tick sees a newer stored value and adopts its own row back
						# over the live one - throwing away the last_run/lasted_run a worker had
						# just set, and re-attaching every job's subroutine, every few seconds.
						&subs::utility_runtime_stamped($gb::timeouts, $controls->{$signatorial}->{'__settings'}->{'last_change'});
						$jcontrols = encode_json &subs::utility_controller_json_safe($controls);
						my $navnow = $controls->{$signatorial}->{'navigation'}->{'toggle'} // '-';
						if (($utility_nav_seen{$signatorial} // '') ne $navnow) {
							&subs::log_writer('utility worker store: navigation=' . $navnow . ' for ' . substr($signatorial, 0, 8));
							$utility_nav_seen{$signatorial} = $navnow;
						}
						$utility_controls_json = $jcontrols;
						# The stored string is this row now; the next tick decodes it once and then
						# reuses the tree while the stored text stays unchanged.
						$utility_controls_decoded_raw = undef;
						&subs::setting_setter({ app => '__president', setting => 'utility_controller', value => $jcontrols });
						&Websocket::send('tab', { utility_controller => 'yes' });
					}
					$utility_controls_stable = $stable;
					$utility_controls_saved_at = $saved_now;
					$utility_controls_pending = 0;
				}
				elsif (!$maybe_changed && $stale) {
					# Nothing changed since the last persist; keep the refresh clock moving
					# so a later change still waits its cadence the way it always did.
					$utility_controls_saved_at = $saved_now;
				}
			}
		}
		else {
			
		}
		return $data;
	}


	my $timer_id;

	$timer_id = Mojo::IOLoop->recurring(5 => sub {


			my $data = &utility_controller();
			&utility_runner();

	});
	&utility_controller();
	&utility_runner();

	$gb::utility_functions_watcher = 1;
	return 1;


	sub utility_definer() {
		$gb::timeouts->{'alarm_haircut'}->{'subroutine'} = sub {
			if ($gb::alarm_haircut_running != 1) {
				$gb::alarm_haircut_running = 1;
				$gb::alarm_haircut_running = 0;
			}
			eval { &Alarm::alarm_haircut() if $config->{'environment'} eq 'production'; };
		};

		# The providers' live model lists, once a day: the Speech picker shows only
		# the TTS models each keyed provider still lists. A failed probe keeps the
		# last good list, so one outage never empties the picker.
		$gb::timeouts->{'ai_models_refresh'}->{'subroutine'} = sub {
			my $r = eval { &subs::ai_tts_models_refresh() };
			return 'ai models: refresh failed: ' . $@ if $@;
			my $parts = '';
			foreach my $p (sort keys %{ $r->{'models'} || {} }) {
				$parts .= ($parts ? ', ' : '') . $p . '=' . scalar(keys %{ $r->{'models'}->{$p} });
			}
			$parts .= ' failed=' . join(',', sort keys %{ $r->{'failed'} || {} }) if %{ $r->{'failed'} || {} };
			return 'ai models: refreshed ' . ($parts || 'no provider keys');
		};

		$gb::timeouts->{'budget'}->{'subroutine'} = sub {
			if ($gb::budget_running == 0) {
				$gb::budget_running = 1;
				$gb::budget_running = eval { return &Alarm::budget_watcher(); };
			}
		};

		# SMS and MMS have no scheduled subroutine: the app pushes the same
		# checks on receipt (see the comment in %gb::timeouts). A poll would be a
		# second, slower copy of a read that already happened.
		$gb::timeouts->{'backups'}->{'subroutine'} = sub {
			eval {
				my ($db,$database,$sql) = &subs::database_grabber();
				if ($db) {
					my $c = &subs::controller_builder();
					my $suds = &subs::suds_grabber();
					$c->param('reason' => 'backup');
					if ($suds ne '') {
						eval { &subs::backup_now($c); };
					}
				}
			};
		};

		$gb::timeouts->{'clothesline'}->{'subroutine'} = sub {
			eval {
				if ($gb::clothesline_running == 0) {
					$gb::clothesline_running = 1;
					# The heavy 90-day transition model is banked here, once every
					# six hours; a press only reads the cache. The background hang
					# reuses the stored head until the step or day moves or its
					# cadence expires, so an idle wake does not rebuild the day.
					&subs::clothesline_predictor_refresh();
					&subs::hang_to_dry(reuse_fresh => 1);
					$gb::clothesline_running = 0;
				}
			};
		};
		$gb::timeouts->{'tasks'}->{'subroutine'} = sub {
			eval {
				if ($gb::tasks_running == 0) {
					$gb::tasks_running = 1;
					$gb::tasks_running = &subs::task_checker();
				}
			}
		};


		# The auto-OTA sweep. It no-ops unless a device's own Auto OTA box is
		# ticked, and it only pushes a build the staged image can prove it is.
		$gb::timeouts->{'firmware_auto_ota'}->{'subroutine'} = sub {
			my $line = eval { &subs::firmware_auto_ota() };
			return $@ ? 'firmware: sweep failed: ' . $@ : $line;
		};

		# The landing queue view: the watcher reads the QA nightly machine's queue
		# and nudges this machine's screens when it changes. A phone or tablet
		# skips it; the card still reads on demand.
		$gb::timeouts->{'land_queue_watch'}->{'subroutine'} = sub {
			return eval { &subs::land_queue_watch_tick() } // 'land queue: no answer';
		};

		# The claim board watcher: on the designated coding box it nudges the
		# screens there and relays changes to machines whose roster has the
		# Agents pill open; elsewhere the board tick returns its gate verdict
		# and the agent-board sweeps below are skipped too, so a phone pays for
		# neither the roster scan nor their git and board scans every four seconds.
		$gb::timeouts->{'intelligence_claim_watch'}->{'subroutine'} = sub {
			my $line = eval { &subs::intelligence_claim_watch_tick() } // 'claim board: no answer';
			return $line if $line eq 'claim board: not a computer or server'
				|| $line eq 'claim board: not the coding box';
			# An idle house Coding thread addressed by a team assign is woken by a
			# new observation run; a live turn is never interrupted.
			eval { &subs::coding_team_wake_tick() };
			# Expired team assignment leases and expired idle peasants are
			# reaped at a bounded cadence; the sweep itself throttles the scan.
			eval { &subs::agent_peasant_lifecycle_tick() };
			# A team with a continuous Play window refills free slots up to its
			# concurrency until the deadline.
			eval { &subs::intelligence_team_play_tick() };
			# A house Coding thread addressed by a plain high/emergency claim or
			# team message is woken the same cooperative way.
			eval { &subs::coding_message_wake_tick() };
			# New personal messages from agents become house notifications.
			eval { &subs::intelligence_person_message_tick() };
			return $line;
		};

		$gb::timeouts->{'headless_browser'}->{'subroutine'} = sub {
			eval { &subs::headless_browser(); };
		};

		$gb::timeouts->{'weather_observe'}->{'subroutine'} = sub {
			eval { &subs::weather_observe_tick(); };
		};

		# The radar archive: one small tile window every ten minutes, kept for the
		# hours the Weather pill names. The domain helper checks the pill and that
		# this machine is the house server.
		$gb::timeouts->{'weather_radar'}->{'subroutine'} = sub {
			my $r = eval { &subs::weather_radar_record_tick() };
			return $@ ? 'weather radar: failed: ' . $@
				: 'weather radar: ' . (($r && $r->{'ok'}) ? ($r->{'added'} . ' new, ' . $r->{'frames'} . ' kept') : (($r && $r->{'skipped'}) || 'no answer'));
		};

		# The moon and the geomagnetic field, recorded locally so a new house has
		# history without a scraper or an API key.
		$gb::timeouts->{'astronomy'}->{'subroutine'} = sub {
			my $r = eval { &subs::astronomy_tick() };
			return $@ ? 'astronomy: failed: ' . $@ : 'astronomy: moon and space weather updated';
		};

		$gb::timeouts->{'health_sleep'}->{'subroutine'} = sub {
			my $line = eval { &subs::health_sleep_appointments() };
			return $@ ? 'health sleep: failed: ' . $@ : $line;
		};

		$gb::timeouts->{'phone_steps'}->{'subroutine'} = sub {
			eval { &subs::phone_steps_tick(); };
			return undef;
		};

		$gb::timeouts->{'telephone_check'}->{'subroutine'} = sub {
			return 'telephone: not a mobile' unless $device eq 'mobile';
			my ($contacts, $calls, $lines) = (0, 0, 0);
			eval {
				$contacts = &subs::telephone_contacts_check() || 0;
				$calls = &subs::telephone_call_log_check() || 0;
				# the house's own numbers, so a group message can tell its own
				# line from the other people on it
				$lines = &subs::telephone_own_number_check() || 0;
			};
			return "telephone: $contacts contact change(s), $calls call(s), $lines line change(s)";
		};

		$gb::timeouts->{'email_sender'}->{'subroutine'} = sub {
			eval { &subs::email_sender(); }
		};

		$gb::timeouts->{'email_receiver'}->{'subroutine'} = sub {
			eval { &subs::email_receiver('auto'); }
		};

		# The Guide's message learning rides the utility scheduler instead of
		# waiting for a Guide turn or the Handbook button. The per-source ticks
		# are the real gate: with none ticked this returns before loading the
		# learner, so a fresh machine pays nothing. A pass reads at most eight
		# new messages and keeps its own floor and uuid dedupe in the sealed
		# profile, so a restart or a second tick never re-reads a body.
		$gb::timeouts->{'guide_learn_messages'}->{'subroutine'} = sub {
			return undef if $guide_learn_messages_running;
			my @ticked = grep {
				(&subs::setting_grabber({ app => 'handbook', setting => 'guide_learn_' . $_ }) || '') eq 'on'
			} qw(mail chat phone);
			return undef unless @ticked;
			$guide_learn_messages_running = 1;
			my $out = eval {
				require 'JawnOS/Manager/Part26.pm' unless Manager->can('handbook_messages_learn');
				my $r = Manager::handbook_messages_learn({});
				return undef unless ref $r eq 'HASH' && $r->{'ok'} && $r->{'learned'};
				return 'learned ' . $r->{'learned'} . ' message fact' . ($r->{'learned'} == 1 ? '' : 's');
			};
			$guide_learn_messages_running = 0;
			return $out;
		};

		$gb::timeouts->{'tunnels'}->{'subroutine'} = sub {
			eval {
				my $now = &subs::rightNow();
				my $interval = &subs::batch_interval($gb::timeouts, 'tunnels') || $gb::timeouts->{'tunnels'}->{'interval'};
				# utility_runner is the schedule; this second gate only guards a call
				# from elsewhere. Allow the runner's tick of slack, or a call landing a
				# few milliseconds before the interval looked elapsed and skipped a slot.
				if ($now - ($gb::timeouts->{'tunnels'}->{'lasted_run'} || 0) >= ($interval * 1000) - 5000) {
					# An undefined marker is a fresh process, not a stall: a new install
					# has never run this worker, and adoption just set it to now.
					my $duty = &subs::tunnels_stall_duty($gb::timeouts->{'tunnels'}->{'lasted_run'}, $now, $interval);
					my $network = &subs::network_interface_reporter();
					my $addresses;
					my $old_addresses = $gb::timeouts->{'tunnels'}->{'addresses'};
					foreach my $nic ( keys %{$network} ) {
						push @{$addresses}, { ip => $network->{$nic}->{'ip'}, gw => $network->{$nic}->{'gw'} };
						if (!grep { $_->{'ip'} eq $network->{$nic}->{'ip'} && $_->{'gw'} eq $network->{$nic}->{'gw'}  } @{$old_addresses}) {
							# A network change invalidates a borrowed place, but not a fix
							# this machine's own GPS made: a phone's WiFi, cell and VPN
							# addresses can change while it stands still, and clearing
							# the row made the site type fall back to public until the
							# next fix. Only a machine with no GPS of its own loses
							# the place here.
							unless (&subs::navigation_gps_present()) {
								&subs::db_delete('continent', { type => 'temporary', signatorial => &subs::signatorial_designer() });
							}
							$duty = 'restart';
						}
					}
					$gb::timeouts->{'tunnels'}->{'network'} = $network;
					$gb::timeouts->{'tunnels'}->{'addresses'} = $addresses;
					$gb::timeouts->{'tunnels'}->{'lasted_run'} = $now;
					eval { &subs::tunnel_checker({ duty => $duty, interval => $interval }); };
				}
			};
		};
		$gb::timeouts->{'remote_machine_sync'}->{'subroutine'} = sub {
			my $now = &subs::rightNow();
			# No second interval gate here: utility_runner has already decided this slot
			# is due. A gate on `lasted_run` looked equivalent, but adoption stamps that
			# marker to "now" for a fresh process, so the first slot after every restart
			# was skipped - and on a box that restarts often, the pass could be pushed
			# back indefinitely.
			$gb::timeouts->{'remote_machine_sync'}->{'lasted_run'} = $now;
			eval {
				$gb::syncing = 1;
				my $gimme;
				my $lt = localtime( $now / 1000 );
				my $hour = $lt->strftime("%H");
				if ($hour == 4) {
					# One deep three-day reconciliation a night, but not from every
					# machine in the same minute: each machine takes its own slot in
					# the four o'clock hour from its name, so the peers stop asking
					# each other for three days of everything at once (that
					# simultaneous export is what the phone ran out of memory on).
					my $min = int($lt->strftime("%M"));
					my $slot = (unpack('%32C*', &subs::signatorial_designer()) % 5) * 12;
					if (abs($min - $slot) <= 1) {
						# The window is several minutes wide and this job ticks inside
						# it, so without a marker the deep pull started again on every
						# tick - and again after every restart of this machine. Record
						# the night before asking, so a restart during the sync cannot
						# start a second one. The signatorial in the setting name keeps
						# another machine's merged copy from standing for this one.
						my $night = $lt->strftime("%Y-%m-%d");
						my $key = 'remote_gimme_night_' . &subs::signatorial_designer();
						my $done = &subs::setting_grabber({ app => '__president', setting => $key });
						if (($done || '') ne $night) {
							&subs::setting_setter({ app => '__president', setting => $key, value => $night });
							$gimme = '3d';
						}
					}
				}
				&subs::remote_machine_negotiator({ gimme => $gimme });
				$gb::syncing = 0;
			};
		};
		# A kick for a sync that has stalled: the scheduled job looks first and
		# only clears a dead marker, an orphaned pull, an inactive hub or a
		# failed-with-no-success rail, then nudges the ordinary pass (which still
		# stamps its own last_run). A quiet house stays quiet. See
		# subs::sync_stalled and subs::sync_kick.
		$gb::timeouts->{'sync_kick'}->{'subroutine'} = sub {
			return &subs::sync_kick({ only_if_stalled => 1 });
		};
		# The app's embedded tailnet can lose its TUN while its status still says
		# connected. The watch reads that report and asks the app to start the
		# tunnel again through its own exported receiver. On a computer the status
		# file is absent, so the sub is a no-op.
		$gb::timeouts->{'tailnet_watch'}->{'subroutine'} = sub {
			my $r = eval { &subs::tailnet_watch() } || {};
			return undef unless (($r->{'action'} || '') eq 'revive');
			return 'tailnet: ' . ($r->{'sent'} ? 'asked the app to restart the tunnel' : 'the restart broadcast failed');
		};
		# The headless relay: drain the queue a job or a CLI leaves (see
		# subs::remote_relay_queue_run), so a machine with no browser can still
		# hand a change on to its peers over the same rail the browser uses.
		$gb::timeouts->{'remote_relay'}->{'subroutine'} = sub {
			my $n = 0;
			eval { $n = &subs::remote_relay_queue_run(); };
			return $n ? "relayed $n" : undef;
		};
		# Battery sampling for the start menu's System view. This task used to
		# clock the utility worker's own CPU time - after a ten-million-iteration
		# spin loop to give the chart a signal - as if it were the machine's load.
		# Those numbers were meaningless, so only the battery readout remains.
		$gb::timeouts->{'htop'}->{'subroutine'} = sub {
			eval {
				my $device = &subs::device_setter();
				# only sample when there is a battery to report
				my $cache_change = ($device eq 'mobile' || -e '/sys/class/power_supply/BAT0/capacity') ? 1 : 0;
				if ($cache_change == 1) {
					my ($db,$database) = &subs::database_grabber();
					if ($db) {
						# PPH and the battery history live in the shared sampler; this
						# view only carries the latest reading for the System card.
						my $sample = &subs::battery_sample();
						my $cpu = { timestamp => &subs::rightNow(), battery => $sample };
						&subs::cache_set({ app => '__president', context => 'htop', subcontext => 'current', warranty => '-1d' }, { current => $cpu });
						&Websocket::send('server', { console => &Websocket::console_command('htopViewer')});
					}
				}
			};
		};

		$gb::timeouts->{'housekeeping'}->{'subroutine'} = sub {
			if ($gb::housekeeping_running == 0) {
				$gb::housekeeping_running = 1;
			#	$gb::housekeeping_running = &Alarm::housekeeping();
			}
		};
		$gb::timeouts->{'warehouse_expiry'}->{'subroutine'} = sub {
			eval {
				if ($gb::warehouse_expiry_running == 0) {
					$gb::warehouse_expiry_running = 1;
					$gb::warehouse_expiry_running = &subs::warehouse_expiry_sweep() ? 0 : 1;
				}
			};
		};
		# No eval of its own: the runner below already wraps every job and logs
		# the reason it threw. A bare eval here swallowed that reason, so a
		# capture that died on every tick (v0.1.3363 mapped
		# navigation_place_archive to the wrong domain module) read exactly
		# like a machine with no GPS fix - and the phone fell back to a public
		# place with nothing in the log to say why.
		$gb::timeouts->{'navigation'}->{'subroutine'} = sub {
			my $r = &subs::headless_navigation();
			return defined $r && !ref $r && length $r ? $r : undef;
		};

		# The code sync: fetch the authority (or a peer), fast-forward when the
		# tree is clean and strictly behind, and ask for the restart. As a utility
		# it gets the person's own pace and the slow batch's shared wake.
		$gb::timeouts->{'git_sync'}->{'subroutine'} = sub {
			eval { &subs::git_watcher_check(); };
			return undef;
		};

		# Retire agent worktrees whose work is landed. The sweep is
		# conservative on purpose: an unmerged branch, a dirty tree, a stash that
		# names this branch, an open .shots checkpoint, or a process standing in
		# the worktree is reported WIP and kept, so this is safe while someone is
		# mid-task. A landed, clean one goes after an hour of no activity, so a
		# tree someone just touched is left alone; --apply is required or it would
		# only ever report.
		$gb::timeouts->{'worktree_gc'}->{'subroutine'} = sub {
			my $repo = &subs::home('~/jawnos');
			return undef unless -d "$repo/.git" && -f "$repo/scripts/worktree_gc.pl";
			my $out = qx{cd "$repo" && $^X scripts/worktree_gc.pl --apply --trunk working --older-than 1 2>&1};
			my ($summary) = $out =~ /^(# (?:removed|would remove).*)$/m;
			return $summary;
		};

		# Keep every roadmap root's dated ETA total line current (see
		# scripts/eta_refresh.pl). Daily like the worktree sweep; the
		# script itself is a no-op on a checkout whose board has no
		# estimated roadmap slices, and only writes when a total moved.
		$gb::timeouts->{'eta_refresh'}->{'subroutine'} = sub {
			my $repo = &subs::home('~/jawnos');
			return undef unless -d "$repo/.git" && -f "$repo/scripts/eta_refresh.pl";
			my $out = qx{cd "$repo" && $^X scripts/eta_refresh.pl --agent eta-refresh 2>&1};
			my ($summary) = $out =~ /^(eta_refresh: .*)$/m;
			return undef unless defined $summary;
			return undef if $summary =~ /0 refreshed,\s*\d+ unchanged,\s*0 moved,\s*0 divergences/;
			return $summary;
		};

		# Stop build/test helpers whose launcher died: an orphaned fake-cargo,
		# fake_model or runner in a deleted temp checkout. The sweep is safe
		# beside live work (it never touches the house or a process whose
		# launcher is alive); a leak is reported so it shows in the timer's
		# notes, and a clean box says nothing.
		$gb::timeouts->{'orphan_reaper'}->{'subroutine'} = sub {
			my $repo = &subs::home('~/jawnos');
			return undef unless -d "$repo/.git" && -f "$repo/scripts/orphan_reaper.pl";
			my $out = qx{cd "$repo" && $^X scripts/orphan_reaper.pl 2>&1};
			my ($summary) = $out =~ /^(orphan_reaper: .*)$/m;
			return undef unless defined $summary;
			return undef if $summary =~ /reaped 0,\s*/;
			return $summary;
		};

		# The doctor and notifications retention safety copies have a one-day
		# warranty; expire them (and abandoned doctor scratch dirs) hourly so a
		# machine that never restarts still cleans up.
		$gb::timeouts->{'database_safety'}->{'subroutine'} = sub {
			my $removed = eval { &subs::database_safety_expire() } || 0;
			return $removed ? "database: expired $removed safety leftover(s)" : undef;
		};

		$gb::timeouts->{'manager'}->{'subroutine'} = sub {

		};
	}
}

1;

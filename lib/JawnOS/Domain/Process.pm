#!/usr/bin/perl
package subs;

# Process: the warranty and heartbeat a subprocessor stamps on its record, and
# the reaper that enforces them. Loaded on demand by
# lib/JawnOS/Domain/Loader.pm, and required directly by ./jawn (the master owns
# the process-watch socket and the records).
#
# A warranty is the house's usual unit: an absolute epoch-millisecond moment, or
# subs::forever_warranty(). A finite warranty is a deadline from the moment the
# child started. A resident loop or a server is 'forever' because its own stop
# path - or the master's death - is what ends it.
#
# 'Forever' alone cannot tell a working loop from a wedged one, so a resident
# loop also carries a heartbeat lease: it calls subs::subprocessor_heartbeat()
# once per turn, and a lease older than the gap in %HEARTBEAT is a wedge.
#
# A wrapper that runs a command (ffmpeg, rec, play) has a grandchild in its
# process group. The reaper will not expire an ancestor while a descendant is
# still alive - it pushes the ancestor's deadline and heartbeat forward for the
# descendant's run - and when it does kill, it signals the group, so the
# grandchild leaves with its wrapper instead of being orphaned.
#
# 'run_p' does not fork at the call. It queues the fork on the next tick of the
# caller's loop, so the child starts when the request that asked for it finally
# returns - on a phone under load that is seconds later, and every job queued in
# the same request starts then too. The warranty was stamped at the ask, so a 5s
# header render was already half spent before its process existed, and a busy
# request spent all of it: the reaper TERM'd the child seconds into its work, no
# header came back, and the models queued behind it waited out their own lease in
# a worker the fork had closed. A job asked for that way starts its warranty when
# its process does (Deferred), so the clock it is judged by is the one it runs on.
#
# Nothing here reads the database, so the master can require it before President
# or the domain loader exists. /proc is read for the pid-reuse guard, the
# descendant scan and a deferred start.
use strict;
use warnings;
no warnings 'once';
use File::Temp qw(tempfile);
use POSIX ();
use JSON::PP qw(decode_json);
BEGIN {
	require File::Basename;
	require Cwd;
	my $dir = Cwd::abs_path(File::Basename::dirname(__FILE__));
	unshift @INC, "$dir/../.." if $dir && -d "$dir/../..";
}
use JawnOS::Transport;
use JawnOS::Platform::Process ();

# The warranty seed map, keyed by the name a caller passes to
# subs::subprocessor. Values are a compact duration ('5s', '30m', '2h') or
# 'forever'. An unmapped name is 'forever': a new call must never be killed on
# its first slow run just because nobody listed it. Names with a dynamic suffix
# (a port count, a signatorial prefix) match the longest key that is a prefix of
# the name.
our %WARRANTY = (
	# Resident supervisors: the master's death, not a deadline, ends these.
	'Dev Locker Server'              => 'forever',
	'Dev WS Server'                  => 'forever',
	'Dev Main Server'                => 'forever',
	'Pro Locker Server'              => 'forever',
	'Pro WS Server'                  => 'forever',
	'Pro Peer Server'                => 'forever',
	'Pro Main Server'                => 'forever',
	'Pro Alarm Server'               => 'forever',
	# Holds the Bluetooth SCO link for as long as a call lasts; a caller waiting
	# to say their name is not a slow job, so it has no deadline of its own.
	'SCO Gateway'                    => 'forever',
	'audio supervisor'               => 'forever',
	'video supervisor'               => 'forever',
	'embed supervisor'               => 'forever',
	# Re-arms the gateway between calls; a caller waiting to speak is not a job.
	'Phone Reception'                => 'forever',
	'Watch Server'                   => 'forever',
	'TTY Server'                     => 'forever',
	'TTY WS Server'                  => 'forever',
	'utility functions'              => 'forever',
	'Minion Worker'                  => 'forever',
	'rotation reseal'                => 'forever',
	'cloud sync sweep'               => 'forever',
	'archive watch'                  => 'forever',
	'whisper server'                 => 'forever',
	'piper server'                   => 'forever',
	'ollama serve'                   => 'forever',
	'slow loops'                     => 'forever',
	'house levels'                   => 'forever',
	'device mdns sync'               => 'forever',
	'adf receipt watch'              => 'forever',
	'house advertise'                => 'forever',
	'lan presence beacon'            => 'forever',
	'lan presence listener'          => 'forever',
	'lan mesh wake'                  => 'forever',
	# The ultrasonic mesh: the listener wakes around a house slot and the beacon
	# speaks in its own, both for the life of the tree.
	'chirp listener'                 => 'forever',
	'chirp beacon'                   => 'forever',
	'ble adopt scan'                 => 'forever',
	'wake schedule'                  => 'forever',
	'address directory'              => 'forever',
	'app release sync'               => 'forever',
	'evaluation schedules'           => 'forever',
	'evaluation dispatch'            => 'forever',
	# Starts sshd and probes for it every minute; nothing in it can outlive a turn,
	# so a wedge in the loop is the only thing that can outlive the warranty.
	'sshd watcher'                   => 'forever',

	# Holders and players that run until someone stops them.
	'tunnel holder wss'              => 'forever',
	'music play'                     => 'forever',
	'Video file converter'           => 'forever',
	'Audio file converter'           => 'forever',
	'audio player'                   => 'forever',

	# One-shot jobs: the time the work should take, with room for a busy box.
	# A header render is the fast half (the window render is the fork).
	'address report'                 => '120s',
	'remote availability'            => '120s',
	'appt_header_printer'            => '10s',
	'folders open with'              => '10s',
	'thumb shredder'                 => '10s',
	'padlock time extender'          => '10s',
	'centre view'                    => '60s',
	'db cache updater'               => '60s',
	'clothesline centreview cacher'  => '120s',
	'reset remote relay'             => '30s',
	'utility remote relay'           => '30s',
	'nfc remote relay'               => '30s',
	'delete app remote relay'        => '30s',
	'app measures remote relay'      => '30s',
	'task remote relay'              => '30s',
	'go approval relay'              => '30s',
	'go approval clear relay'        => '30s',
	'padlock biometric relay'        => '30s',
	'padlock unlock relay'           => '30s',
	'padlock open relay'             => '30s',
	'padlock key show relay'         => '30s',
	'padlock key show relay onward'  => '30s',
	'mail message processor'         => '60s',
	'embedded mail msg'              => '60s',
	'Mail Assistant'                 => '120s',
	'Assistant'                      => '120s',
	'lorawan send'                   => '60s',
	'lora embedded sender'           => '60s',
	'appointment models'             => '60s',
	'schedule repeats'               => '30s',
	'budget runner'                  => '60s',
	'continent record anyway'        => '60s',
	'embedded toggle sender'         => '30s',
	'embedded toggle push'           => '30s',
	'Watch notification sender'      => '30s',
	'ble button press'               => '30s',
	'ble switch press'               => '30s',
	'ble measure press'              => '30s',
	'ble send'                       => '30s',
	'ble yield'                      => '30s',
	'ble host connect'               => '60s',
	'ble adopt connect'              => '60s',
	'clock relay'                    => '30s',
	'clock control push'             => '30s',
	'clock appointment push'         => '30s',
	'clock alarm push'               => '30s',
	'clock alarm sound'              => '60s',
	'clock preview'                  => '30s',
	'clock device broadcast'         => '30s',
	'sms msg send'                   => '30s',
	'send telephone'                 => '30s',
	'now me push'                    => '30s',
	'embedded app deleter'           => '60s',
	'system monitor'                 => '60s',
	'tunnel peer enrol'              => '30s',
	'tls issue'                      => '5m',
	'voice sync'                     => '10m',
	'voice ingest'                   => '2m',
	'document scanner'               => '2m',
	'backup shredder'                => '2m',
	'synth ws player'                => '10m',
	'Synth player'                   => '10m',
	'Audio file player'              => '10m',
	'say it'                         => '10m',
	'say warm'                       => '60s',
	'watch reply wifi'               => '10m',
	'watch reply audio'              => '10m',
	'app release sync (on demand)'   => '30m',
	'crew advert (on demand)'        => '60s',
	'manual ble adopt scan'          => '60s',
	'reset file encrypt'             => '5m',
	'run command'                    => '5m',
	'network helper'                 => '5m',
	'teletype backup'                => '10m',
	'remote upgrade'                 => '30m',
	'merge database'                 => '30m',
	'remote snapshot'                => '30m',
	'qa install'                     => '30m',
);

# The longest a resident loop may go without proving it is alive. Each value is
# comfortably longer than the loop's own longest sleep plus its slowest turn, so
# a normal cycle never misses; a wedge does. A name with no entry has no lease
# and is only bounded by its warranty (servers and the Minion worker have their
# own liveness machinery).
our %HEARTBEAT = (
	'app release sync'      => '30m',
	# remote_machine_sync's own timeout is 1000s, longer than the old 15m lease.
	'slow loops'            => '25m',
	'house levels'          => '10m',
	'device mdns sync'      => '5m',
	'adf receipt watch'     => '5m',
	'house advertise'       => '5m',
	'lan presence beacon'   => '2m',
	'lan presence listener' => '2m',
	'lan mesh wake'         => '2m',
	'ble adopt scan'        => '20m',
	'wake schedule'         => '10m',
	'address directory'     => '10m',
	'evaluation schedules'  => '20m',
	# Its ticks include full code and record index builds, which can run for many
	# minutes (a build also calls subprocessor_keepalive per embedding batch); the
	# old 10m lease expired mid-build and the master restarted the whole tree.
	'evaluation dispatch'   => '30m',
	# The scheduler gives each job its whole turn, so its loop is quiet for as
	# long as that job runs - remote_machine_sync's own timeout is 1000s. A 5m
	# lease therefore TERMed a scheduler that was merely mid-sync (the Nov 10,
	# 18 and 25 deaths in manager.log were exactly that), and the house was left
	# with no scheduler at all: no sync, no relay, no alarms, until a person
	# restarted the tree. The runner heartbeats between jobs now, so the blind
	# gap is one job and the lease is set to cover the slowest one.
	'utility functions'     => '20m',
	'whisper server'        => '10m',
	'piper server'          => '10m',
	'sshd watcher'          => '5m',
	'archive watch'         => '15m',
);

# How a run_p job that did not report is worded. The child writes its result
# down the pipe on the way out, so a child that is killed first (the OOM killer's
# SIGKILL, the reaper's TERM) leaves the pipe empty and Mojo::IOLoop::Subprocess
# rejects the promise with the deserializer's error on an empty buffer - on the
# phone 'malformed JSON string ... Mojo/JSON.pm line 47' - which reads on the log
# as a JSON bug in the job. It is not: the job was killed. The job object keeps
# exit_code() and the child's pid(), so the signal is recoverable on the phone's
# Mojolicious; elsewhere exit_code() may be a plain code, and then the message
# still names the death without inventing one.
sub subprocessor_failure_message {
	my ($name, $why, $job) = @_;
	$name = '?' unless defined $name && length $name;
	$why = defined $why ? $why : '';
	$why =~ s/\s+/ /g;
	$why =~ s/^\s+|\s+$//g;
	my $started = $why =~ /malformed JSON|at character offset|JSON\.pm|Missing or empty input/i ? 0 : 1;
	my $status = ref $job ? $job->exit_code : undef;
	my $pid = ref $job ? $job->pid : undef;
	my $where = (defined $pid && $pid =~ /^\d+$/) ? " pid $pid" : '';
	if (!$started || (defined $status && defined $pid)) {
		my $how;
		# Mojolicious records the child's end as $? >> 8, so a child killed by
		# signal N arrives as a shell's 128+N and a plain exit is below 126; the
		# two cannot be told apart under 126, so only a signal-sized number is
		# called a signal.
		if (defined $status && $status > 125 && $status < 256) {
			$how = 'signal ' . ($status - 128);
		}
		elsif (defined $status && $status < 126) {
			$how = 'exit ' . $status;
		}
		else {
			$how = 'exit unknown';
		}
		return "subprocessor $name$where died without reporting ($how)";
	}
	return "subprocessor $name$where could not start: " . ($why eq '' ? 'no reason reported' : $why);
}

# The seed lookup both maps share: exact first, then the longest key the name
# starts with, so 'tunnel holder wss 4 ports' finds 'tunnel holder wss'.
my $seed_for = sub {
	my ($map, $name) = @_;
	return undef unless defined $name && length $name;
	return $map->{$name} if exists $map->{$name};
	my $best;
	foreach my $key (keys %{$map}) {
		next unless index($name, $key) == 0;
		$best = $key if !defined $best || length($key) > length($best);
	}
	return defined $best ? $map->{$best} : undef;
};

# Resolve a warranty spec to an absolute moment. The sign is ignored because a
# warranty is always ahead of now - the house already writes '-1d' to mean a day
# ahead for a cache row or a ticket. An unreadable spec is 'forever', never a
# deadline that kills work nobody meant to bound. $now = 0 returns the span
# itself, which is how a heartbeat lease is read.
sub subprocessor_warranty_at {
	my ($spec, $now) = @_;
	$now = time() * 1000 unless defined $now && $now =~ /^\d+$/;
	return 32503680000000 unless defined $spec;
	$spec =~ s/^\s+|\s+$//g;
	return 32503680000000 if $spec eq '' || $spec =~ /^forever$/i;
	return $spec + 0 if $spec =~ /^\d{12,}$/;
	my %unit = (
		s => 1000,
		m => 60_000,
		h => 3_600_000,
		d => 86_400_000,
		w => 604_800_000,
		y => 31_536_000_000,
	);
	if ($spec =~ /^[-+]?(\d+(?:\.\d+)?)\s*([smhdwy])$/i) {
		my ($count, $which) = ($1, lc $2);
		return $now + $count * $unit{$which};
	}
	return 32503680000000;
}

# The warranty spec the seed map holds for a subprocessor name, or undef.
sub subprocessor_warranty_for {
	return $seed_for->(\%WARRANTY, $_[0]);
}

# The heartbeat lease spec for a name, or undef when it has none.
sub subprocessor_heartbeat_for {
	return $seed_for->(\%HEARTBEAT, $_[0]);
}

# Is this a job the tree must always have running? Only a name the warranty map
# PINS to 'forever' counts - a resident supervisor, a server, a resident loop.
# An unlisted one-shot also defaults to 'forever', but it reports its own stop
# and leaving is normal, so it is not one. The master reads this to tell a
# resident that vanished from an ordinary job that finished.
#
# A resident the house can live without is not one either: the local model
# server runs only where a working ollama does, and a machine without one is a
# normal machine, so its death must not recover the tree.
our %OPTIONAL_RESIDENT = (
	'ollama serve' => 1,
	'embed supervisor' => 1,
);
sub subprocessor_resident {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	return 0 if $OPTIONAL_RESIDENT{$name};
	my $spec = $seed_for->(\%WARRANTY, $name);
	return (defined $spec && $spec eq 'forever') ? 1 : 0;
}

# The master's question about a record it has just forgotten: was this one of the
# tree's OWN residents, so that the tree is now missing a permanent part of
# itself? The name has to be a pinned resident (not a one-shot, not the optional
# model server), and the record's parent has to be this tree's President: a
# holder or a player a worker started is pinned 'forever' too, but it ends when
# the person stops it.
sub subprocessor_lost_resident {
	my ($record, $tree_pid) = @_;
	return 0 unless ref $record eq 'HASH';
	return 0 unless &subprocessor_resident($record->{'name'});
	return 0 unless defined $tree_pid && $tree_pid =~ /^\d+$/ && $tree_pid > 1;
	my $parent = $record->{'parent'};
	return 0 unless defined $parent && $parent =~ /^\d+$/ && $parent == $tree_pid;
	return 1;
}

# Prove this subprocessor is still working. A resident loop calls this once per
# turn; the master stamps heartbeat_at on the record and the reaper expires a
# lease that has gone quiet. Throttled to once every ten seconds: the shortest
# lease in %HEARTBEAT is two minutes, and a phone's resident loops otherwise
# woke the master about twenty-five times a second, costing it several percent
# of a core to decode heartbeats the leases did not need. The wrapper sets
# $gb::subprocessor_uuid/name for the child.
our $heartbeat_sent_at;
our $heartbeat_interval_ms = 10_000;
sub subprocessor_heartbeat {
	my ($name) = @_;
	my $now = &subs::rightNow();
	my $interval = (defined $heartbeat_interval_ms && $heartbeat_interval_ms =~ /^\d+$/ && $heartbeat_interval_ms > 0)
		? $heartbeat_interval_ms : 10_000;
	return 0 if defined $heartbeat_sent_at && $now - $heartbeat_sent_at < $interval;
	$heartbeat_sent_at = $now;
	my $file = &subs::home('~/.process_watch');
	return 0 unless $file && (JawnOS::Transport::tcp() || -e $file);
	$name = $gb::subprocessor_name unless defined $name && length $name;
	&subs::unix_socket_sender($file, {
		status => 'heartbeat',
		parent => JawnOS::Platform::parent_pid(),
		pid    => $$,
		uuid   => defined $gb::subprocessor_uuid ? $gb::subprocessor_uuid : '',
		name   => defined $name ? $name : '',
		at     => $now,
	});
	return 1;
}

# Renew a resident loop's lease from inside a long stretch of work, such as an
# embedding batch loop that runs for many minutes. Only a real subprocessor
# child carries the record the master matches a heartbeat to, so a CLI run or a
# plain worker with no record is left untouched.
sub subprocessor_keepalive {
	return 0 unless defined $gb::subprocessor_uuid && length $gb::subprocessor_uuid;
	return &subprocessor_heartbeat();
}

# Run a command as a tracked child with its own warranty. The wrapper that calls
# this (a subprocessor child) is waiting on the command, so the command is a
# grandchild; without its own record the reaper could only see it as an unnamed
# process-group member and would extend the wrapper for as long as it lived - a
# hung ffmpeg kept its ancestor alive forever. With this record the reaper bounds
# the command itself, extends the wrapper only to the command's deadline, and
# kills the command by pid (its pgid is 0, so the wrapper's group is untouched).
#
# $command is an arrayref (exec list, no shell) or a string (run by /bin/sh -c).
# $params:
#   name        the record name and, unless warranty is given, its seed key
#   warranty    a spec or absolute moment; default 60s
#   stdout      'capture' (default) or a path to write
#   stderr      'stdout' (default), 'inherit', or a path
#   stdin       data to write to the command; stdin_path names a file instead
#   cwd, env    optional
#   tick        optional coderef called on each wait pass (the Coding run's
#               keep-warm ping while a long command is running)
#   record      0 to skip the process-watch record and heartbeats (tests)
# Returns { ok, status, exit, signal, timed_out, output, pid, error }.
sub subprocessor_command {
	my ($command, $params) = @_;
	$params ||= {};
	my $name = (defined $params->{'name'} && length $params->{'name'}) ? $params->{'name'} : 'command';
	my $spec = defined $params->{'warranty'}
		? $params->{'warranty'}
		: &subs::subprocessor_warranty_for($name);
	$spec = '60s' unless defined $spec && length $spec;
	my $started = &subs::rightNow();
	my $warranty = &subs::subprocessor_warranty_at($spec, $started);
	my $forever = &subs::forever_warranty();
	my $record = defined $params->{'record'} ? $params->{'record'} : 1;

	my $out_setting = defined $params->{'stdout'} ? $params->{'stdout'} : 'capture';
	my $capture = ($out_setting eq 'capture') ? 1 : 0;
	my $out_path = $out_setting;
	my $out_tmp;
	if ($capture) {
		my ($out_fh, $tmp) = tempfile('jawnos-command-XXXXXX', TMPDIR => 1, UNLINK => 0);
		close $out_fh if $out_fh;
		$out_path = $out_tmp = $tmp;
	}

	my $stdin_path = $params->{'stdin_path'} || '/dev/null';
	my $in_tmp;
	if (!defined $params->{'stdin_path'} && defined $params->{'stdin'}) {
		my ($in_fh, $tmp) = tempfile('jawnos-command-in-XXXXXX', TMPDIR => 1, UNLINK => 0);
		if ($in_fh) {
			print {$in_fh} $params->{'stdin'};
			close $in_fh;
			$stdin_path = $in_tmp = $tmp;
		}
	}

	my $stderr = defined $params->{'stderr'} ? $params->{'stderr'} : 'stdout';

	my $pid = fork();
	if (!defined $pid) {
		unlink $out_tmp if defined $out_tmp;
		unlink $in_tmp if defined $in_tmp;
		return { ok => 0, error => "could not fork: $!" };
	}
	if (!$pid) {
		# A command is not a request worker: the tree's listeners are not its to
		# hold. Without this a flash, a render or anything run through sudo that
		# outlives the master keeps the web port bound and answers no one.
		JawnOS::Platform::Process::release_listeners();
		open(STDIN, '<', $stdin_path) or POSIX::_exit(127);
		open(STDOUT, '>', $out_path) or POSIX::_exit(127);
		if ($stderr eq 'stdout' || $stderr eq 'capture') {
			open(STDERR, '>&', \*STDOUT) or POSIX::_exit(127);
		}
		elsif ($stderr ne 'inherit') {
			open(STDERR, '>', $stderr) or POSIX::_exit(127);
		}
		if (defined $params->{'cwd'}) {
			chdir $params->{'cwd'} or POSIX::_exit(127);
		}
		if (ref $params->{'env'} eq 'HASH') {
			foreach my $key (keys %{$params->{'env'}}) {
				$ENV{$key} = $params->{'env'}->{$key};
			}
		}
		if (ref $command eq 'ARRAY') { exec(@{$command}); }
		else { exec('/bin/sh', '-c', $command); }
		POSIX::_exit(127);
	}

	# The command inherits the wrapper's process group (pgid 0 here), so a group
	# kill of the wrapper still takes it, while its own expiry kills only it.
	my $start_ticks = JawnOS::Platform::Process::start_time($pid) || '';
	my $child = {
		parent => $$,
		pid => $pid,
		name => $name,
		status => 'start',
		timestamp => $started,
		start_timestamp => $started,
		uuid => &subs::random_string_creator(10),
		warranty => $warranty,
		warranty_spec => $spec,
		start_ticks => $start_ticks,
		pgid => 0,
	};
	my $watch;
	if ($record) {
		$watch = &subs::home('~/.process_watch');
		&subs::unix_socket_sender($watch, $child) if $watch && (JawnOS::Transport::tcp() || -e $watch);
		# The ledger above is the master's memory; this mark is what a killer or
		# a supervisor can read while the tree is down (see job_managed).
		JawnOS::Platform::Process::job_mark_write($pid,
			start => $start_ticks,
			until => ($warranty < $forever ? $warranty : 0),
			name => $name);
	}

	my $status;
	my $timed_out = 0;
	my $deadline = ($warranty < $forever) ? $warranty : 0;
	my $tick = $params->{'tick'};
	while (1) {
		my $done = waitpid($pid, POSIX::WNOHANG);
		if ($done == $pid) { $status = $?; last; }
		if ($done == -1 && $!{ECHILD}) { $status = -1; last; }
		if ($deadline && &subs::rightNow() > $deadline) {
			$timed_out = 1;
			kill 'TERM', $pid;
			my $give_up = time + 2;
			while (1) {
				my $reaped = waitpid($pid, POSIX::WNOHANG);
				if ($reaped == $pid) { $status = $?; last; }
				if ($reaped == -1 && $!{ECHILD}) { $status = -1; last; }
				last if time > $give_up;
				select(undef, undef, undef, 0.1);
			}
			if (!defined $status) {
				kill 'KILL', $pid;
				waitpid($pid, 0);
				$status = $?;
			}
			last;
		}
		&subs::subprocessor_heartbeat() if $record;
		eval { $tick->() } if ref $tick eq 'CODE';
		select(undef, undef, undef, 0.25);
	}

	if ($record) {
		$child->{'status'} = 'stop';
		$child->{'stop_timestamp'} = &subs::rightNow();
		$child->{'exit'} = (defined $status && $status >= 0) ? ($status >> 8) : 127;
		&subs::unix_socket_sender($watch, $child) if $watch && (JawnOS::Transport::tcp() || -e $watch);
		JawnOS::Platform::Process::job_mark_forget($pid);
	}

	my $output = '';
	if ($capture && defined $out_tmp && -e $out_tmp) {
		if (open(my $fh, '<', $out_tmp)) {
			local $/;
			$output = <$fh> // '';
			close $fh;
		}
	}
	unlink $out_tmp if defined $out_tmp;
	unlink $in_tmp if defined $in_tmp;

	my $exit = (defined $status && $status >= 0) ? ($status >> 8) : 127;
	my $signal = (defined $status && $status > 0) ? ($status & 127) : 0;
	my $error;
	$error = "the command did not finish within $spec" if $timed_out;
	$error = 'the command was reaped before it returned' if !$error && defined $status && $status < 0;
	return {
		ok => (!$timed_out && defined $status && $status == 0) ? 1 : 0,
		status => defined $status ? $status : 127,
		exit => $exit,
		signal => $signal,
		timed_out => $timed_out,
		output => $output,
		pid => $pid,
		error => $error,
	};
}

# One reaper pass over %subprocesses (the shape ./jawn keeps:
# { parent_pid => { subprocesses => { pid => record } } }).
#
# - A record whose pid is gone is forgotten. A child killed with SIGKILL never
#   writes its stop record, so that entry used to live for the master's lifetime.
# - A live descendant keeps its ancestors alive: while a process in the record's
#   process group is still running, the record's deadline and heartbeat are
#   pushed forward, and a tracked child extends its parent chain. That is the
#   grandchild's run being added to its parent's and grandparent's warranty.
# - A finite warranty or a stale heartbeat lease past its moment gets one TERM,
#   then a KILL after the grace, then the record goes. 'Forever' with no lease
#   is never expired. A kill signals the record's process group when the wrapper
#   became its own group leader, so the grandchildren leave with it.
# - start_ticks (from /proc/<pid>/stat) is the pid-reuse guard: a pid the OS has
#   handed to another process is forgotten, never signalled.
#
# alive/kill/starttime/descendants are injectable so the rules are testable
# without forking. The options arrive as a plain hash: as one hashref the
# even-sized list warning (printed on this line) made every call a no-op.
sub subprocessor_reap {
	my $tracked = shift;
	my %opt = (ref $_[0] eq 'HASH') ? %{ $_[0] } : @_;
	my $report = { reaped => 0, expired => 0, killed => 0, extended => 0, capped => 0 };
	return $report unless ref $tracked eq 'HASH';
	my $now = defined $opt{'now'} ? $opt{'now'} : time() * 1000;
	my $grace = defined $opt{'grace_ms'} ? $opt{'grace_ms'} : 5000;
	my $forever = defined $opt{'forever'} ? $opt{'forever'} : 32503680000000;
	my $step = defined $opt{'descendant_step'} ? $opt{'descendant_step'} : 30_000;
	my $max_descendant = defined $opt{'max_descendant_ms'} ? $opt{'max_descendant_ms'} : 900_000;

	my $alive = $opt{'alive'} || sub {
		my ($pid) = @_;
		return JawnOS::Platform::Process::pid_exists($pid) ? 1 : 0;
	};
	my $starttime = $opt{'starttime'} || \&JawnOS::Platform::Process::start_time;
	# The group's other members, skipping the pid itself and zombies.
	my $descendants = $opt{'descendants'} || \&JawnOS::Platform::Process::descendants;
	my $kill = $opt{'kill'} || sub {
		my ($signal, $target) = @_;
		return kill($signal, $target);
	};
	my $on_expire = $opt{'on_expire'} || sub { };
	# Told about every record this pass forgets because its process is gone or
	# because the reaper had to kill it. A child that left without a stop record
	# is indistinguishable from one that crashed, and for a resident (the
	# scheduler, a server) that is the only notice the master ever gets.
	my $on_lost = $opt{'on_lost'} || sub { };

	# The signal target: the wrapper's own group when it is the leader, else the
	# pid alone. Never our own group.
	my $target_for = sub {
		my ($record) = @_;
		my $pgid = $record->{'pgid'};
		return -$pgid
			if defined $pgid && $pgid =~ /^\d+$/ && $pgid > 1
			&& $pgid == $record->{'pid'} && $pgid != getpgrp();
		return $record->{'pid'};
	};

	# 1. Keep the live, still-ours records; forget a dead pid or a reused number.
	my %live;
	foreach my $parent (grep { /^\d+$/ } keys %{$tracked}) {
		my $kids = $tracked->{$parent} && $tracked->{$parent}->{'subprocesses'};
		next unless ref $kids eq 'HASH';
		foreach my $pid (keys %{$kids}) {
			my $record = $kids->{$pid};
			next unless ref $record eq 'HASH';
			my $current_start = $starttime->($pid);
			my $recorded_start = $record->{'start_ticks'};
			if (defined $recorded_start && length $recorded_start) {
				if (length $current_start && $current_start ne $recorded_start) {
					delete $kids->{$pid};
					$report->{'reaped'}++;
					next;
				}
			}
			# A job asked for through run_p starts its warranty here, when its
			# process first appears, not when the request asked for it. Once, on the
			# pass that sees it: re-stamping every pass would move the deadline it is
			# being judged by. A child that never forks keeps its last moment and is
			# expired then, so a fork that never lands is still reaped. 'No start
			# time' is not 'not started': the pid answered, so its run has begun; the
			# /proc read failing must not hold the stamp back for the whole run, and
			# the ask's deadline is what the job would be judged by meanwhile.
			my $started = !defined $current_start || $current_start ne '0';
			if ($record->{'deferred_warranty_spec'} && !$record->{'warranty_started_at'} && $started) {
				$record->{'warranty'} = &subprocessor_warranty_at($record->{'deferred_warranty_spec'}, $now);
				$record->{'warranty_started_at'} = $now;
				# This pass is the job's start, so it also has to be the one that may
				# judge it - a spec of no length would otherwise get one pass of grace
				# it never asked for.
				delete $record->{'extended_at'};
			}
			unless ($alive->($pid)) {
				delete $kids->{$pid};
				$report->{'reaped'}++;
				$on_lost->($record);
				next;
			}
			$live{$pid} = $record;
		}
	}

	# 2. A live descendant extends its ancestor for the descendant's run. Only
	#    scan near a deadline, so a healthy pass stays a hash walk.
	foreach my $pid (keys %live) {
		my $record = $live{$pid};
		my $pgid = $record->{'pgid'};
		next unless defined $pgid && $pgid =~ /^\d+$/ && $pgid == $pid;
		my $warranty = $record->{'warranty'};
		my $lease = $record->{'heartbeat_lease'};
		my $near = 0;
		if (defined $warranty && $warranty =~ /^\d+$/ && $warranty < $forever && $now >= $warranty - $step) {
			$near = 1;
		}
		if (defined $lease && $lease =~ /^\d+$/ && $lease > 0) {
			my $last = $record->{'heartbeat_at'} || $record->{'start_timestamp'} || 0;
			$near = 1 if $now - $last >= $lease - $step;
		}
		next unless $near;
		my $found = $descendants->($pid, $pgid);
		next unless ref $found eq 'ARRAY' && @{$found};
		my $deadline = $now + $step;
		my $untracked = 0;
		foreach my $kid (@{$found}) {
			my $child = $live{$kid};
			my $child_warranty = $child ? $child->{'warranty'} : undef;
			if (defined $child_warranty && $child_warranty =~ /^\d+$/ && $child_warranty < $forever) {
				$deadline = $child_warranty + $step if $child_warranty + $step > $deadline;
			}
			else {
				$untracked = 1;
			}
		}
		# A tracked child has its own deadline, so it may extend the ancestor for
		# as long as it is allowed to run. An untracked grandchild has none, so
		# cap the extension: past the cap the ancestor expires and the group kill
		# takes the hung descendant with it instead of extending forever.
		if ($untracked) {
			$record->{'descendant_since'} = $now unless defined $record->{'descendant_since'};
			my $cap = $record->{'descendant_since'} + $max_descendant;
			if ($deadline > $cap) {
				$deadline = $cap;
				$report->{'capped'}++;
			}
		}
		next if $deadline <= $now;
		if (defined $warranty && $warranty =~ /^\d+$/ && $warranty < $forever && $deadline > $warranty) {
			$record->{'warranty'} = $deadline;
		}
		$record->{'heartbeat_at'} = $now if defined $lease && $lease =~ /^\d+$/ && $lease > 0;
		$record->{'extended_at'} = $now;
		$record->{'extended_for'} = [ @{$found} ];
		$report->{'extended'}++;
	}

	# 3. A tracked child extends its parent chain: the parents and the parents'
	#    parents keep their deadline for as long as the child is running. Only a
	#    pid that is itself a tracked record can be walked; a request worker is
	#    not reaped by this pass, so the chain correctly stops there. Largest
	#    deadline first, so a grandchild reaches the grandparent in one pass.
	foreach my $pid (sort {
		my $a_warranty = $live{$a}{'warranty'}; $a_warranty = 0 unless defined $a_warranty && $a_warranty =~ /^\d+$/;
		my $b_warranty = $live{$b}{'warranty'}; $b_warranty = 0 unless defined $b_warranty && $b_warranty =~ /^\d+$/;
		$b_warranty <=> $a_warranty || $b <=> $a
	} keys %live) {
		my $record = $live{$pid};
		my $warranty = $record->{'warranty'};
		my $deadline = (defined $warranty && $warranty =~ /^\d+$/ && $warranty < $forever) ? $warranty : 0;
		my $lease = $record->{'heartbeat_lease'};
		next unless $deadline > 0 || (defined $lease && $lease =~ /^\d+$/ && $lease > 0);
		my $cursor = $record->{'parent'};
		my %seen;
		while ($cursor && $cursor =~ /^\d+$/ && $cursor != $pid && $live{$cursor} && !$seen{$cursor}++) {
			my $ancestor = $live{$cursor};
			my $ancestor_warranty = $ancestor->{'warranty'};
			if ($deadline > 0 && defined $ancestor_warranty && $ancestor_warranty =~ /^\d+$/ && $ancestor_warranty < $forever
				&& $deadline + $step > $ancestor_warranty) {
				$ancestor->{'warranty'} = $deadline + $step;
				$report->{'extended'}++;
			}
			$ancestor->{'heartbeat_at'} = $now
				if defined $ancestor->{'heartbeat_lease'} && $ancestor->{'heartbeat_lease'} =~ /^\d+$/ && $ancestor->{'heartbeat_lease'} > 0;
			$ancestor->{'extended_at'} = $now;
			$cursor = $ancestor->{'parent'};
		}
	}

	# 4. Expire what is still past its deadline or its lease. A deferred job whose
	#    warranty has not started is judged by the moment it was asked (the backstop
	#    for a fork that never lands), and nothing else: its real deadline does not
	#    exist until its process does.
	foreach my $pid (keys %live) {
		my $record = $live{$pid};
		next if defined $record->{'extended_at'} && $record->{'extended_at'} == $now;
		my $unstamped = $record->{'deferred_warranty_spec'} && !$record->{'warranty_started_at'};
		my $why;
		my $warranty = $record->{'warranty'};
		if (!$unstamped && defined $warranty && $warranty =~ /^\d+$/ && $warranty < $forever && $now > $warranty) {
			$why = 'warranty';
		}
		my $lease = $record->{'heartbeat_lease'};
		if (!$why && defined $lease && $lease =~ /^\d+$/ && $lease > 0) {
			my $last = $record->{'heartbeat_at'} || $record->{'start_timestamp'} || 0;
			$why = 'heartbeat' if $now - $last > $lease;
		}
		next unless $why || defined $record->{'expired_at'};

		if (!defined $record->{'expired_at'}) {
			$record->{'expired_at'} = $now;
			$record->{'expired_reason'} = $why || 'warranty';
			$report->{'expired'}++;
			$on_expire->($record, ($why || 'warranty') . ' expired; sent TERM');
			$kill->('TERM', $target_for->($record));
			next;
		}

		next if $now - $record->{'expired_at'} < $grace;
		$report->{'killed'}++;
		$on_expire->($record, 'grace over; sent KILL');
		$kill->('KILL', $target_for->($record));
		# This pass forgets the record. A resident TERMed here is a tree that has
		# quietly lost a permanent part of itself, so the master must hear the same
		# lost-resident report it gets for a crash; otherwise a scheduler whose
		# lease ran out mid-job dies silently and the house loses sync, relay and
		# alarms until a person restarts it.
		$on_lost->($record);
		my $parent = $record->{'parent'};
		if (defined $parent && ref $tracked->{$parent} eq 'HASH'
			&& ref $tracked->{$parent}->{'subprocesses'} eq 'HASH') {
			delete $tracked->{$parent}->{'subprocesses'}->{$pid};
		}
	}

	# A parent key with no children left is no longer part of the map.
	foreach my $parent (grep { /^\d+$/ } keys %{$tracked}) {
		my $kids = $tracked->{$parent} && $tracked->{$parent}->{'subprocesses'};
		delete $tracked->{$parent} if ref $kids eq 'HASH' && !keys %{$kids};
	}

	return $report;
}

# ---- JPN userland mapping (parallel slice 9b) ----------------------------
# One shared band table and weight formula live in JawnOS::Platform::Process;
# this layer classifies a process, applies its touch lease/decay state and
# hands Process Monitor the band, weight and lease facts to display.
sub process_jpn_policy {
	return JawnOS::Platform::Process::jpn_policy();
}

sub process_jpn_class_for {
	my ($proc) = @_;
	my $name = ref $proc eq 'HASH'
		? ($proc->{'cmdline'} || $proc->{'comm'} || $proc->{'name'} || $proc->{'n'} || '')
		: (defined $proc ? "$proc" : '');
	$name =~ s/\s+$//;
	return 'rt' if $name =~ /(?:^|\/)(?:jawn-audio|pipewire|pulseaudio)\b/i;
	return 'deferred' if $name =~ /\b(?:maintenance|retention|compact|vacuum|audit|reindex)\b/i;
	return 'idle' if $name =~ /\b(?:idle|kworker|ksoftirqd|watchdog)\b/i;
	return 'agents' if $name =~ /(?:coding|guide|agent|model|llama|whisper|transcrib|coder|pen\.pl|evaluation)/i;
	return 'batch' if $name =~ /\b(?:sync|backup|minion|worker|import|migration|scanner)\b/i;
	return 'house' if $name =~ /(?:^|\/)(?:teletype\.pl|Manager\.pl|Websocket\.pl|Music\.pl|Alarm\.pl)\b/i;
	return 'visible' if $name =~ /(?:^|\/)(?:jawnos-desktop|jawnos-compositor|jawnos-session|sway|jawn)\b/i;
	return 'batch';
}

sub process_jpn_for {
	my ($proc, $now_ms, $lease_until_ms) = @_;
	my $class = &process_jpn_class_for($proc);
	my $base = JawnOS::Platform::Process::jpn_class_base($class);
	return undef unless defined $base;
	my $state = JawnOS::Platform::Process::jpn_touch_lease_state($base, $now_ms, $lease_until_ms);
	return undef unless ref $state eq 'HASH';
	$state->{'class'} = $class;
	return $state;
}

sub process_jpn_annotate {
	my ($procs, $opt) = @_;
	$procs = [] unless ref $procs eq 'ARRAY';
	$opt = {} unless ref $opt eq 'HASH';
	my $now = defined $opt->{'now_ms'} ? $opt->{'now_ms'} + 0 : int(time() * 1000);
	my $leases = ref $opt->{'leases'} eq 'HASH' ? $opt->{'leases'} : {};
	my $policy = &process_jpn_policy();
	my %summary;
	foreach my $band ( @{ $policy->{'bands'} || [] } ) {
		$summary{$band->{'name'}} = { %$band, procs => 0, weight_sum => 0 };
	}
	my @out;
	foreach my $proc ( @{$procs} ) {
		next unless ref $proc eq 'HASH';
		my $pid = $proc->{'p'};
		my $lease_until = defined $pid && exists $leases->{$pid} ? $leases->{$pid} : undef;
		my $state = &process_jpn_for($proc, $now, $lease_until);
		next unless $state;
		my %row = (
			%$proc,
			jpn => $state->{'jpn'}, base_jpn => $state->{'base_jpn'},
			jpn_class => $state->{'class'}, band => $state->{'band'},
			band_label => $state->{'band_label'}, weight => $state->{'weight'},
			nice => $state->{'nice'}, cgroup_weight => $state->{'cgroup_weight'},
			lease_state => $state->{'state'}, lease_remaining_ms => $state->{'remaining_ms'},
		);
		if (my $band = $summary{$state->{'band'}}) {
			$band->{'procs'}++;
			$band->{'weight_sum'} += $state->{'weight'};
		}
		push @out, \%row;
	}
	return {
		procs => \@out,
		bands => [ map { $summary{$_->{'name'}} } @{ $policy->{'bands'} || [] } ],
		touch_lease_ms => $policy->{'touch_lease_ms'},
		decay_ms => $policy->{'decay_ms'},
	};
}

sub process_jpn_lease_record {
	my ($leases, $pid, $lease_until_ms) = @_;
	return {} unless ref $leases eq 'HASH';
	return $leases unless defined $pid && $pid =~ /^\d+$/;
	if (defined $lease_until_ms && !ref $lease_until_ms && $lease_until_ms > 0) {
		$leases->{$pid} = $lease_until_ms + 0;
	}
	else {
		delete $leases->{$pid};
	}
	return $leases;
}

# ---- Kernel reload status (hot reload H4) ---------------------------------
# scripts/j_kernel_reload.pl --apply writes the result of the last kernel
# update (build id, version, outcome and the privileged services that
# reconnected or restarted) as JSON. Process Monitor reads it through this sub
# and shows the kernel build id and last reload result in the health strip.
# A missing or malformed record is reported as absent, never as a crash.
sub process_kernel_status {
	my $path = $ENV{'JAWNOS_KERNEL_RELOAD_RECORD'} || 'kernel/target/kernel-reload.json';
	my $out = {
		present => 0, build_id => '', version => '', result => 'none',
		services_reconnected => 0, services_restarted => 0, at => '',
	};
	return $out unless length $path && $path !~ /[\x00-\x1f]/ && -f $path && -r _;
	open my $fh, '<', $path or return $out;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $rec = eval { decode_json($raw || '') };
	return $out unless ref $rec eq 'HASH';
	my $build = (defined $rec->{'build_id'} && !ref $rec->{'build_id'}) ? lc("$rec->{'build_id'}") : '';
	$build = '' unless $build =~ /\A[0-9a-f]{16}\z/;
	my $version = (defined $rec->{'version'} && !ref $rec->{'version'}) ? substr("$rec->{'version'}", 0, 32) : '';
	my $result = (defined $rec->{'result'} && !ref $rec->{'result'}) ? "$rec->{'result'}" : 'failed';
	$result = 'failed' unless $result =~ /\A(?:ready|rolled-back|refused|failed)\z/;
	$out->{'present'} = 1;
	$out->{'build_id'} = $build;
	$out->{'version'} = $version;
	$out->{'result'} = $result;
	$out->{'services_reconnected'} = (defined $rec->{'services_reconnected'} && !ref $rec->{'services_reconnected'}) ? $rec->{'services_reconnected'} + 0 : 0;
	$out->{'services_restarted'} = (defined $rec->{'services_restarted'} && !ref $rec->{'services_restarted'}) ? $rec->{'services_restarted'} + 0 : 0;
	$out->{'at'} = (defined $rec->{'at'} && !ref $rec->{'at'}) ? "$rec->{'at'}" : '';
	return $out;
}

1;

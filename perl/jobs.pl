#!/usr/bin/perl
package jobs;

# The blocking subprocessor jobs President starts, as named subs.
#
# Each body used to be a closure in perl/President.pl. President still passes
# the same sub to subs::subprocessor, so a box with fork runs it in a child
# exactly as before; on a box without fork (Windows, JAWNOS_PORTABLE) the
# subprocessor starts the entry below by name in its own process
# (lib/JawnOS/Platform/Job.pm + perl/subprocessor_worker.pl).
#
# A name is a domain key: subprocessor_warranty_for and
# subprocessor_heartbeat_for are keyed by the exact string the call site uses,
# so a table entry here must match it letter for letter.
#
# UNIX_ONLY names are still registered (they run in a forked child on Unix) but
# a no-fork box logs that it skipped them instead of spawning a process that
# could not do anything: they drive sshd, a BLE radio, or a native whisper
# server.

use strict;
use warnings;
no warnings 'once';

use File::Slurp qw(read_file write_file);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json);

our %JOB;
our %UNIX_ONLY = (
	'sshd watcher' => 1,
	'ble adopt scan' => 1,
	'whisper server' => 1,
);

# `utility functions` is not in this table: it is an ordinary named job now
# (jobs::job_utility_functions), so its timers run in its own process with its
# own loop. What remains here is genuinely Unix-only.
our %NO_FORK_SKIP = (
	%UNIX_ONLY,
);

# The staged app releases (the APKs) reconcile on a slower tick: ask each
# reachable peer what it holds and pull the newest in, so every device becomes
# a holder and a source. A first pass soon after boot, then every five minutes.
# Speech is always its own process: a request may call say_it (Leave says
# goodbye) and still have to answer, and the body resets its event loop before
# it starts. On Unix say_it forks; on a box without fork this entry is what
# the subprocessor starts by name, with the words in JAWNOS_JOB_ARGS.
sub job_say_it {
	my ($args) = @_;
	&subs::say_speak($args->{'text'}, $args->{'voice'});
}

# The second look at a Guide/voice write, a few seconds after the route
# answered ok: read the app's state back, retry once if it is still missing and
# no newer command has taken over, and report what happened.
sub job_guide_verify_look {
	my ($args) = @_;
	&Manager::app_verify_followup_run($args);
}

# The watch's spoken answer and the board-command senders dial a bridge or a
# board in the request path, so each is always its own process. The bodies live
# beside the request code (Say.pm, Notify.pm) and start with a loop reset; on a
# box without fork these entries are what keeps that reset out of the caller.
sub job_watch_reply_wifi {
	my ($args) = @_;
	&subs::watch_reply_wifi($args);
}

sub job_watch_reply_audio {
	my ($args) = @_;
	&subs::watch_reply_audio($args);
}

sub job_embedded_toggle_send {
	my ($args) = @_;
	&subs::embedded_toggle_send($args);
}

sub job_embedded_toggle_refresh {
	my ($args) = @_;
	&subs::embedded_toggle_refresh($args);
}

sub job_app_release_sync {
	my ($args) = @_;
	sleep 45;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::app_release_sync(); };
		sleep 300;
	}
}

# The slow background passes used to be one forked copy of the whole tree each.
# None is time-critical at the minute level, so one process runs them in order
# on their own slots.
sub job_slow_loops {
	my ($args) = @_;
	# crew.pl is a script President loads separately; a worker starts with the
	# library only, so load it before taking coderefs to its subs.
	require './perl/crew.pl';
	# A clean stop puts back the power daemons JawnOS had taken over, and a boot
	# resets the kernel's governor and the pack's charge ceiling. Take the saved
	# plan back now, before the first slot, so a restart is managed by JawnOS
	# again from the moment the app is back instead of half a minute later. The
	# tick is idempotent: a machine that already holds its plan costs one read.
	eval { &subs::power_plan_tick(); };
	my @slow_loops = (
		{ name => 'crew advert sync', first => 45, every => 300, run => \&crew::advert_sync },
		{ name => 'crew queue tick', first => 20, every => 60, run => \&crew::tick },
		{ name => 'crest member cosign', first => 90, every => 300, run => sub { &subs::crest_member_cosig_sync(); } },
		{ name => 'ollama models sync', first => 60, every => 600, run => sub { &subs::ollama_models_sync(); } },
		{ name => 'error watch', first => 25, every => 60, run => sub { &subs::error_watch_tick(); } },
		{ name => 'guide watch', first => 40, every => 60, run => sub { &subs::guide_watch_tick(); } },
		{ name => 'records watch', first => 120, every => 7200, run => sub { &subs::records_watch_tick(); } },
		# The Health resting hint is a nudge, not a read: while the Health card's
		# voice switch is on, the house says it once a day without being addressed.
		# The tick owns every gate (opt-in, padlock, waking day, speaker, the house
		# day marker), so this row only has to ask it.
		{ name => 'health rest hint', first => 120, every => 1800, run => sub { &subs::health_initiative_speak_tick(); } },
		# The persona's utility pass: refresh the grounding cache the prompts
		# read (place, ledger top app, next appointment, watch steps) so a turn
		# never has to cluster the continent itself. Throttled inside the tick.
		{ name => 'thejawn utility', first => 90, every => 900, run => sub { &subs::the_jawn_utility_tick(); } },
		# Scheduled Pen rooms: any conversation with a schedule (12h/daily/
		# weekly in its Pen sidebar) that is due and not already running
		# speaks. The tick owns the due arithmetic; pen_room_tick does it.
		{ name => 'pen rooms', first => 150, every => 300, run => sub { &subs::pen_room_tick(); } },
		# An opt-in pass over the house's own liveness: a quiet gap longer than the
		# card's setting becomes a question, never an automatic budget change.
		{ name => 'vacation detect', first => 120, every => 600, run => sub { &subs::vacation_detect_tick(); } },
		# While an accepted away period is active, replay a learned remote at a
		# jittered on and off time so the house looks lived in. Opt-in: it does
		# nothing until a board and a remote are chosen on the Away card.
		{ name => 'presence simulate', first => 120, every => 300, run => sub { &subs::presence_tick(&subs::rightNow()); } },
		# The elected reader also counts the checkout (scripts/loc.pl) at most once
		# an hour, so Intelligence's Codebase growth has a history on every machine.
		{ name => 'ai balance', first => 30, every => 600, run => sub { &subs::ai_balance_refresh(); } },
		# The thresholds set under the chart: an hour over the limit, or a runway
		# under it, becomes one Handbook note per crossing. The ledger's prune
		# rides the same turn.
		{ name => 'ai balance watch', first => 95, every => 1800, run => sub { &subs::ai_alert_tick(); } },
		{ name => 'crypto rates', first => 35, every => 1800, run => sub { &subs::crypto_rates_refresh(); } },
		# Interac e-Transfer has no API: the notification letters are the record.
		# A few-minute pass stages one for a person, or records it when the house
		# asked for that and the match is unmistakable.
		{ name => 'interac watch', first => 75, every => 300, run => sub { &subs::pay_interac_scan(); } },
		# A website assigned to an app is a session: a native browser posts its
		# site spans every half minute, and the mapped app runs while they keep
		# arriving. The tick stops the session at the last span's end after a
		# quiet gap, so closing the tab or switching apps ends the appointment.
		{ name => 'internet sites', first => 10, every => 10, run => sub { &subs::internet_site_appointment_tick(); } },
		# A game on the Gou is a session too: launch.json says it is running and
		# the input daemon's activity stamp says when a control was last touched,
		# so a paused game is not counted as play time.
		{ name => 'game play', first => 15, every => 10, run => sub { &subs::game_play_appointment_tick(); } },
		# A session whose machine died leaves a row open - a Gou battery, a
		# killed browser, a manager that was down. Close it at its last heartbeat.
		{ name => 'session housekeeping', first => 30, every => 60, run => sub { &subs::session_housekeeping_tick(); } },
		# The cable changed: apply the plan saved for the source now in use. Ten
		# seconds is short enough that plugging in a laptop feels immediate; the
		# tick is idempotent (the applied row makes it a no-op) so a machine in a
		# steady state pays a battery read and no sysfs write. The competing-daemon
		# probe inside it rides a slower minute clock.
		{ name => 'power watch', first => 5, every => 10, run => sub { &subs::power_plan_tick(); } },
		# The thermal guard rides the same ten seconds: above the chosen target it
		# narrows the plan's speed ceiling, and restores it once the machine cools.
		{ name => 'thermal guard', first => 15, every => 10, run => sub { &subs::power_thermal_tick(); } },
		# The battery/power log (docs/power-log.md): one sample a minute, and a
		# rollup/prune pass on an hourly marker. Raw stays local; the buckets sync.
		{ name => 'power log', first => 30, every => 60, run => sub { &subs::power_log_tick(); } },
		{ name => 'power log rollup', first => 45, every => 3600, run => sub { &subs::power_log_maintenance(); } },
		# The network changed or a new boot reset it: keep the saved addressing
		# profile applied. The applied row makes the minute tick a no-op while the
		# live network already matches, and turning management off skips it.
		{ name => 'network watch', first => 40, every => 60, run => sub { &subs::network_watch_tick(); } },
	);
	my $started = time;
	my %due = map { $_->{'name'} => $started + $_->{'first'} } @slow_loops;
	while (1) {
		&subs::subprocessor_heartbeat();
		my $now = time;
		foreach my $loop ( @slow_loops ) {
			next if $now < $due{ $loop->{'name'} };
			$due{ $loop->{'name'} } = $now + $loop->{'every'};
			eval { $loop->{'run'}->(); };
			# A slow pass (remote_machine_sync can wait a thousand seconds) must not
			# let this resident's lease go stale while the next slot waits behind it.
			&subs::subprocessor_heartbeat();
		}
		# Sleep until the next slot falls due instead of polling every five
		# seconds: the shortest every() above is ten seconds, so the old beat
		# woke twice for every slot that ran. Still capped at ten seconds, so a
		# clock step is noticed on the old cadence and the lease (25m, heartbeat
		# throttled to 10s) is renewed just as often.
		my $next_due;
		foreach my $due_at ( values %due ) {
			$next_due = $due_at if !defined $next_due || $due_at < $next_due;
		}
		my $wait = defined $next_due ? $next_due - time : 10;
		$wait = 10 if $wait > 10;
		$wait = 1 if $wait < 1;
		sleep $wait;
	}
}

# The start menu's System card: every peer's battery and the embedded boards
# the house can see. Two minutes is the house pace, but a System card on screen
# asks for quick passes (levels_fast_request): sleep in slices and answer it
# within seconds, so a phone plugged in a moment ago updates.
sub job_house_levels {
	my ($args) = @_;
	sleep 20;
	while (1) {
		&subs::subprocessor_heartbeat();
		my $fast = &subs::cache_get({ app => '__president', context => 'levels', subcontext => 'fast' }) || 0;
		my $wanted = ($fast && &subs::rightNow() - $fast < 90000) ? 1 : 0;
		eval { &subs::house_levels_sync({ fast => $wanted }); };
		my $synced = &subs::rightNow();
		while (1) {
			sleep &subs::power_phone_saver_delay(5);
			my $now = &subs::rightNow();
			last if $now - $synced >= 120000;
			$fast = &subs::cache_get({ app => '__president', context => 'levels', subcontext => 'fast' }) || 0;
			last if $fast && $now - $fast < 90000 && $now - $synced >= 8000;
		}
	}
}

# mDNS is how a device names itself the moment it joins: fold what the local
# network advertises (_jawnos._tcp, plus a printer on _ipp._tcp) into this
# machine's device row on a short tick.
sub job_device_mdns_sync {
	my ($args) = @_;
	sleep 12;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::device_mdns_sync(); };
		# The mDNS tick only names devices that advertise themselves; the
		# configured cadence also runs the full Scan so a subnet appliance that
		# never advertises mDNS still appears without a manual Scan.
		eval { &subs::device_scan_cadence_tick(); };
		sleep &subs::power_phone_saver_delay(15);
	}
}

# The printer's document feeder, watched on the machine that owns the scanner.
# A receipt dropped in is a loaded edge: the house gets one notice and an open
# Market window claims the scan. The state is stored, so paper left in the tray
# warns once; removing it and loading the next is a new edge.
sub job_adf_receipt_watch {
	my ($args) = @_;
	sleep 25;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::adf_receipt_watch(); };
		sleep 15;
	}
}

# Advertise this House machine on the LAN. An embedded device browses
# _jawnos-house._tcp when the homebase it was handed stops answering, so it
# can move to another computer/mobile/server that is actually up.
sub job_house_advertise {
	my ($args) = @_;
	sleep 5;
	while (1) {
		&subs::subprocessor_heartbeat();
		# The publisher lives as long as its child; beat while supervising, or
		# the 5m lease expires and the reaper restarts a healthy tree.
		eval { &subs::house_advertise_supervise(sub { &subs::subprocessor_heartbeat() }); };
		sleep &subs::power_phone_saver_delay(30);
	}
}

# sshd: the login service the house dials on 8022. Kept up here, in President,
# once per tree; the heartbeat is what makes it survive a worker restart.
sub job_sshd_watcher {
	my ($args) = @_;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::sshd_start(); };
		sleep 60;
	}
}

# A peer joining a network says so with a small signed broadcast on that LAN.
# The listener refreshes the peer's address on every machine that hears it and
# wakes the reconnector, so the mesh resumes within seconds. The first notice
# goes out promptly after start; steady-state notices wait fifteen seconds so a
# quiet LAN (and every phone listening on it) is not woken every five seconds.
sub job_lan_presence_beacon {
	my ($args) = @_;
	sleep 6;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::lan_presence_send(); };
		sleep &subs::power_phone_saver_delay(15);
	}
}

sub job_lan_presence_listener {
	my ($args) = @_;
	sleep 3;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::lan_presence_listen(); };
		sleep &subs::power_phone_saver_delay(5);
	}
}

# The ultrasonic mesh. One job listens around each house slot for a chirped
# frame; the other speaks this machine's place in the slot its routing id owns.
# Both yield the microphone or speaker to a call or a track, and neither holds a
# device between slots. The domain loop returns after idling when the machine has
# no recorder or player, no house key, or the chirp_mesh setting is off, so the
# job waits and tries again rather than holding a resident copy of the tree.
sub job_chirp_listener {
	my ($args) = @_;
	sleep 9;
	my $last_log = 0;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::chirp_listen_loop(); };
		if ($@ && time() - $last_log >= 60) {
			$last_log = time();
			my $err = $@;
			$err =~ s/\s+/ /g;
			eval { &subs::log_writer('chirp listener stopped: ' . substr($err, 0, 240)) };
		}
		sleep 5;
	}
}

sub job_chirp_beacon {
	my ($args) = @_;
	sleep 11;
	my $last_log = 0;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::chirp_beacon_loop(); };
		if ($@ && time() - $last_log >= 60) {
			$last_log = time();
			my $err = $@;
			$err =~ s/\s+/ /g;
			eval { &subs::log_writer('chirp beacon stopped: ' . substr($err, 0, 240)) };
		}
		sleep 5;
	}
}

# The listener only leaves a cache stamp; this loop runs the mesh sync in its
# own process so the listener is never blocked behind a pull.
sub job_lan_mesh_wake {
	my ($args) = @_;
	sleep 7;
	while (1) {
		&subs::subprocessor_heartbeat();
		# A wake is the phone's start/stop reaching the mesh: poll twice a
		# second so the websockets come back without a visible pause. The
		# phone saver stretches that poll while the handset is saving power.
		select(undef, undef, undef, &subs::power_phone_saver_active() ? 2 : 0.5);
		my $wake = &subs::cache_get({ app => '__president', context => 'lan', subcontext => 'wake' });
		next unless $wake;
		&subs::cache_delete({ app => '__president', context => 'lan', subcontext => 'wake' });
		eval { &subs::remote_machine_negotiator({}); };
		# The peer that beaconed is active now; give it anything the House held
		# while it was away instead of waiting for the relay's own minute.
		eval { &subs::remote_relay_queue_run(); };
	}
}

# A device that has never been on WiFi cannot be named by mDNS, so scan the
# radio for a board whose address is unknown and connect, letting it name
# itself over the link. A scan holds the radio for eight seconds.
sub job_ble_adopt_scan {
	my ($args) = @_;
	sleep 40;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::ble_adopt_scan(); };
		sleep &subs::power_phone_saver_delay(300);
	}
}

# The Android app's scheduled wake holds the CPU for a short window each
# navigation interval. Once the app has proved it is arming them (wake_ready is
# fresh), release the permanent Termux lock; take it back if the scheduler
# stops or the person switches the schedule off.
sub job_wake_schedule {
	my ($args) = @_;
	sleep 20;
	my $ready_file = &subs::home('~/.president/wake_ready');
	my $released_file = &subs::home('~/.president/wake_lock_released');
	my $music_file = &subs::home('~/.president/music_stream_wake');
	# Music.pl may not be loaded in this worker, so the state path is
	# built here rather than through its helper.
	my $music_state_file = &subs::home('~/.president/music_stream.json');
	# A count with no stream behind it would otherwise keep the permanent
	# lock forever. Repair it once at start and let the release path below
	# do the actual unlock, so the lock is never dropped from here.
	if (-e $music_file && !-e $music_state_file) { write_file($music_file, 0); }
	while (1) {
		&subs::subprocessor_heartbeat();
		eval {
			my $setting = &subs::setting_grabber({ app => '__president', setting => 'wake_schedule' });
			$setting = 'on' unless defined $setting && $setting =~ /\S/;
			my $ready = (-e $ready_file && (time - (stat($ready_file))[9] < 3600)) ? 1 : 0;
			# only a stream the state file still describes holds the lock
			my $music = (-e $music_file && -e $music_state_file) ? (read_file($music_file) + 0) : 0;
			if ($setting eq 'on' && $ready && !$music) {
				unless (-e $released_file) {
					&subs::device_call('power.wake_unlock');
					# A track that started between the check and the unlock
					# must keep its lock; the same live-count rule applies.
					my $m2 = (-e $music_file && -e $music_state_file) ? (read_file($music_file) + 0) : 0;
					if ($m2 > 0) {
						&subs::device_call('power.wake_lock');
					}
					write_file($released_file, time());
					$subs::log->info('wake schedule: app scheduler ready; released the permanent wake lock');
				}
			}
			elsif ($setting ne 'on' || !$ready) {
				if (-e $released_file) {
					unless ($music) {
						&subs::device_call('power.wake_lock');
					}
					unlink $released_file;
					$subs::log->info('wake schedule: taking the permanent wake lock back');
				}
			}
		};
		sleep 60;
	}
}

# The house address book: this machine reports where it is when it boots and
# whenever its own interfaces change. The wake report in utility_runner covers
# a phone's scheduled beats; this covers a laptop moving between networks.
sub job_address_directory {
	my ($args) = @_;
	require './perl/AddressDirectory.pl';
	sleep 30;
	eval { &AddressDirectory::report('boot'); };
	my $last = eval { &AddressDirectory::fingerprint() } || '';
	while (1) {
		&subs::subprocessor_heartbeat();
		sleep &subs::power_phone_saver_delay(60);
		my $now = eval { &AddressDirectory::fingerprint() } || '';
		next if $now eq $last;
		$last = $now;
		eval { &AddressDirectory::report('network'); };
	}
}

# The voice models ride the same mesh as the APKs, but they change rarely, so
# this is a single pass after boot rather than a loop.
sub job_voice_sync {
	my ($args) = @_;
	sleep 50;
	eval { &subs::voice_sync(); };
}

# The warm whisper.cpp server keeps the speech model loaded, so a clip skips
# the per-call model load the one-shot CLI pays. The server is started by
# demand: any transcription request touches ~/.president/whisper-want, and
# this loop starts the server while that marker is fresh and stops the one it
# started once the house has been quiet for four hours.
sub job_whisper_server {
	my ($args) = @_;
	my $idle_limit = 14400;    # four quiet hours, then the model goes back
	my $want_at = 0;           # when a transcription last asked for the server
	my $server_pid = 0;        # the one this loop started (0: none of ours)
	# A server started by the tree this one replaced outlived it, and the
	# demand logic below would adopt it as "already up" and hold the model for
	# good (see whisper_server_stop_orphans). Clear those before the first look.
	my $orphans = &subs::whisper_server_stop_orphans();
	$subs::log->info("whisper: stopped $orphans orphaned server(s)") if $orphans && $subs::log;
	while (1) {
		&subs::subprocessor_heartbeat();
		my $want = &subs::whisper_server_wanted();
		$want_at = $want if $want > $want_at;
		my $recent = ($want_at && (time - $want_at) <= 120) ? 1 : 0;
		my $idle   = ($want_at && (time - $want_at) > $idle_limit) ? 1 : 0;
		# Reap a server that died on its own, or its pid would sit as a zombie
		# and the "is it up" answer below would be about a dead process.
		if ($server_pid) {
			my $reaped = waitpid($server_pid, POSIX::WNOHANG());
			$server_pid = 0 if $reaped == $server_pid || $reaped == -1;
		}
		require IO::Socket::INET;
		my $port = &subs::whisper_server_port();
		# The probe only decides two branches: starting for fresh demand
		# ($recent) and stopping the server this loop started ($server_pid).
		# While neither is true its answer is unused, so an idle machine does
		# not pay a TCP attempt to the loopback port every 30 seconds.
		my $up = 0;
		if ($server_pid || $recent) {
			my $probe = IO::Socket::INET->new(
				PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 1);
			$up = $probe ? 1 : 0;
			close $probe if $probe;
		}
		# base by default, or small when the marker measured it faster on the iGPU.
		my $model = &subs::whisper_warm_model();
		my $bin   = &subs::whisper_server_bin($model);
		if (!$up && !$server_pid && $recent && -x $bin && -e $model) {
			my $log = &subs::home('~/whisper-server.log');
			my $log_fh;
			open($log_fh, '>>', $log);
			my $pid = fork();
			if (defined $pid && $pid == 0) {
				# A server that inherits the manager's PTY can freeze the whole
				# process group: a helper that reads stdin (the old `--convert`
				# ffmpeg -i did) gets SIGTTIN, and this loop is in the group, so it
				# stopped reaping or restarting the server (seen on the phone/tablet).
				# Its own session and /dev/null stdin leave no terminal to read.
				POSIX::setsid();
				open(STDIN, '<', '/dev/null');
				open(STDOUT, '>&', $log_fh) if $log_fh;
				open(STDERR, '>&', $log_fh) if $log_fh;
				my @argv = &subs::whisper_launch_argv($bin);
				exec(@argv, '-m', $model, '--host', '127.0.0.1', '--port', $port)
					or POSIX::_exit(1);
			}
			close($log_fh) if $log_fh;
			$server_pid = $pid if defined $pid && $pid > 0;
		}
		# A server somebody started by hand is left alone: this loop stops only
		# the one it started itself.
		elsif ($up && $server_pid && $idle) {
			kill 'TERM', $server_pid;
			my $gone = 0;
			for (1 .. 50) {
				$gone = 1 if waitpid($server_pid, POSIX::WNOHANG()) != 0;
				last if $gone;
				select(undef, undef, undef, 0.1);
			}
			if (!$gone) {
				kill 'KILL', $server_pid;
				waitpid($server_pid, 0);
			}
			$server_pid = 0;
		}
		# A model load is a second or two: look again soon while the house is
		# talking, and coast otherwise.
		sleep($recent ? 5 : 30);
	}
}

# The archive queue's worker. Jobs are enqueued from the web process into the
# same SQLite file under ~/.president; one at a time, so a slow link is never
# asked for two files at once and the queue keeps its order.
sub job_minion_worker {
	my ($args) = @_;
	my $minion = &subs::minion_grabber();
	# the launcher clears the queue at startup and the nightly evaluation
	# wishes live in the settings: put their schedules back
	&subs::nightly_evaluation_reconcile();
	&subs::rotation_resume_check();
	# The CloudSync sweep is NOT armed here. Minion::Worker::run resets the event
	# loop as its first act, which drops a timer armed before it - so the sweep
	# never fired and a change made while nobody pressed Sync waited for ever.
	# It has its own process below.
	my $worker = $minion->worker;
	$worker->status->{jobs} = 1;
	$worker->run;
}

# A controller runs no Minion worker, so a rotation's queued re-seal jobs would
# never run there. This is the small part of Minion::Job the three job bodies
# use - note progress, read the notes (the cancel flag), finish with a result,
# fail with a reason - so the same code runs without the queue.
package jobs::RotationShim;

sub new {
	my ($class, $name) = @_;
	return bless { name => $name, notes => {}, finished => undef, failed => undef }, $class;
}

sub note {
	my ($self, %note) = @_;
	foreach my $key ( keys %note ) { $self->{'notes'}{$key} = $note{$key} }
	return 1;
}

sub info {
	my ($self) = @_;
	return { notes => $self->{'notes'} || {} };
}

sub reset {
	my ($self) = @_;
	$self->{'finished'} = undef;
	$self->{'failed'} = undef;
	$self->{'notes'} = {};
	return 1;
}

sub finish {
	my ($self, $result) = @_;
	$self->{'finished'} = $result;
	return 1;
}

sub fail {
	my ($self, $error) = @_;
	$self->{'failed'} = $error;
	return 0;
}

package jobs;

# The controller's rotation worker. A rotation leaves a rotation_pending marker
# (see subs::rotate_house_key and subs::vault_pull_from_peer); this loop is its
# driver where no Minion worker exists. It sweeps the database, walks the sealed
# files a budgeted stretch at a time, pushes the new key when the marker says
# so, and only then clears the marker. A crash at any point leaves the marker,
# so the next start finishes the same work. It sleeps between passes and while
# there is no marker: a controller may sit for days between rotations.
sub job_rotation_reseal {
	my ($args) = @_;
	my $shim = jobs::RotationShim->new('rotation reseal');
	while (1) {
		&subs::subprocessor_heartbeat();
		my $rows = &subs::db_select('settings', ['rowid','value'], { app => '__president', setting => 'rotation_pending', device => 'all' });
		my $row = $rows ? $rows->hashes->[0] : undef;
		unless ($row && defined $row->{'value'} && length $row->{'value'}) {
			sleep 15;
			next;
		}
		my $marker = eval { decode_json($row->{'value'}) };
		unless (ref $marker eq 'HASH') {
			eval { &subs::log_writer('rotation reseal: the pending marker is not readable; leaving it') };
			sleep 60;
			next;
		}
		# A leftover the sync handed back: the rotation it names has finished.
		if (&subs::rotation_marker_stale($marker, &subs::rotation_last_read())) {
			eval { &subs::log_writer('rotation reseal: the pending marker predates the last completed rotation; clearing it') };
			&subs::db_delete('settings', { app => '__president', setting => 'rotation_pending', device => 'all' });
			sleep 15;
			next;
		}
		my $before = defined $marker->{'before'} ? $marker->{'before'} : 0;
		# An older marker has only `before`; its push (if any) was queued for the
		# Minion worker, so a missing flag means this loop does not push.
		my $push = $marker->{'push'} ? 1 : 0;
		eval { &subs::log_writer('rotation reseal: finishing rotation started before ' . $before . ' (push ' . ($push ? 'yes' : 'no') . ')') };
		# What the Security and Folders screens read while this runs. One row,
		# updated in place at each stage, so a poll is a single settings read.
		&subs::rotation_progress_write({ phase => 'sweeping' });

		# 1. the database sweep. keep_marker leaves the marker for the file walk
		# and the push below; the loop finalizes after both.
		$shim->reset;
		&subs::rotation_sweep_job($shim, { before => $before, keep_marker => 1 });
		if ($shim->{'failed'}) {
			my $why = $shim->{'failed'};
			$why = 'the database sweep failed' if ref $why;
			eval { &subs::log_writer('rotation reseal: ' . $why . '; keeping the marker') };
			sleep 30;
			next;
		}
		my $counts = $shim->{'finished'} || {};

		# 2. the sealed files, one budgeted stretch at a time. nofollow keeps the
		# cursor in this loop instead of letting the job enqueue its own follow-up.
		my $after = '';
		my $pass = 0;
		my $walk_ok = 1;
		my $files_total = 0;
		my $resealed_total = 0;
		while (1) {
			$pass++;
			$shim->reset;
			&subs::folders_reseal_job($shim, { before => $before, budget => 300, nofollow => 1, after => $after, rotation => 1 });
			if ($shim->{'failed'}) {
				my $why = $shim->{'failed'};
				$why = 'the file walk failed' if ref $why;
				eval { &subs::log_writer('rotation reseal: file pass ' . $pass . ': ' . $why . '; keeping the marker') };
				$walk_ok = 0;
				last;
			}
			my $result = $shim->{'finished'} || {};
			my $cursor = defined $result->{'cursor'} ? $result->{'cursor'} : '';
			$files_total = $result->{'files'} || $files_total;
			$resealed_total += $result->{'resealed'} || 0;
			&subs::rotation_progress_write({ phase => 'files', cursor => $cursor, resealed => $resealed_total, files => $files_total, settings => $counts->{'settings'}, security => $counts->{'security'}, links => $counts->{'links'} });
			eval { &subs::log_writer('rotation reseal: file pass ' . $pass . ' re-sealed ' . ($result->{'resealed'} || 0) . ', current ' . ($result->{'current'} || 0) . ' of ' . ($result->{'files'} || 0) . ' sealed files') };
			# no cursor, or the cursor did not move: the walk has no more work
			last unless length $cursor;
			last if $cursor eq $after;
			$after = $cursor;
			sleep 1;
		}
		unless ($walk_ok) { sleep 30; next; }

		# 3. the push, once, after the local house is whole. A crash before the
		# marker is cleared repeats it; a machine still on the old key answers
		# 'already', so the repeat is harmless.
		if ($push) {
			$shim->reset;
			&subs::rotation_progress_write({ phase => 'pushing', resealed => $resealed_total, files => $files_total, settings => $counts->{'settings'}, security => $counts->{'security'}, links => $counts->{'links'} });
			&subs::key_push_job($shim, { rotation => 1 });
			if ($shim->{'failed'}) {
				my $why = $shim->{'failed'};
				$why = 'the key push failed' if ref $why;
				eval { &subs::log_writer('rotation reseal: ' . $why . '; keeping the marker') };
				sleep 30;
				next;
			}
			eval { &subs::log_writer('rotation reseal: key pushed to the linked machines') };
		}

		# Only now - database swept, every sealed file walked, any push done - is
		# the marker removed and the rotation recorded as the last completed one.
		&subs::rotation_last_write({
			at => &subs::rightNow(),
			settings => $counts->{'settings'} || 0,
			security => $counts->{'security'} || 0,
			links => $counts->{'links'} || 0,
			files => $files_total,
		});
		&subs::db_delete('settings', { app => '__president', setting => 'rotation_pending', device => 'all' });
		eval { &subs::log_writer('rotation reseal: rotation finished after ' . ($counts->{'settings'} || 0) . ' settings, ' . ($counts->{'security'} || 0) . ' security and ' . ($counts->{'links'} || 0) . ' links re-sealed') };
		sleep 5;
	}
}

# CloudSync folders are watched by a machine, not a browser tab: a change made
# while no Folders window is open still reaches the other machines. It is a
# subprocessor of its own because the Minion worker's run resets the event loop
# and would drop any timer armed before it (see job_minion_worker).
sub job_cloud_sync_sweep {
	&subs::cloud_sync_sweep_start();
	Mojo::IOLoop->start;
}

# The archive drive's own filesystem watch. It runs only on the machine holding
# the drive: a change there is turned into the same drift check the hourly poll
# uses, so the manifest is rebuilt within seconds rather than at the next hour.
# A push is writing the drive through the receive route, which notes its
# activity; the watch waits for the batch to finish before it checks. Without
# inotifywait the job idles and the hourly check is the only path.
sub job_archive_watch {
	my ($args) = @_;
	my $logged_missing = 0;
	while (1) {
		&subs::subprocessor_heartbeat();
		my $root = eval { &subs::archive_root() };
		unless (defined $root && length $root && -d $root) { sleep 60; next; }
		my $ran = time;
		my $started = &_archive_watch_run($root);
		unless ($started) {
			if (!$logged_missing) {
				eval { &subs::log_writer('archive watch: inotifywait is not installed; the hourly check is the fallback') };
				$logged_missing = 1;
			}
			for (1 .. 10) { &subs::subprocessor_heartbeat(); sleep 60; }
			next;
		}
		$logged_missing = 0;
		# a watcher that died at once (a watch limit, a vanishing mount) must not
		# respawn in a tight loop; a normal half-hour restart waits only a little
		sleep( (time - $ran) < 60 ? 300 : 30 );
	}
}

sub _archive_watch_run {
	my ($root) = @_;
	my $pid = open(my $fh, '-|', 'inotifywait', '-m', '-r', '-q', '--format', '%e|%w%f',
		'-e', 'close_write,create,delete,attrib,moved_to,moved_from', $root);
	return 0 unless $pid;
	my $stop = 0;
	local $SIG{TERM} = sub { $stop = 1; kill 'TERM', $pid; };
	local $SIG{INT}  = sub { $stop = 1; kill 'TERM', $pid; };
	my (%pending, $last, $started);
	my $buffer = '';
	$last = $started = time;
	while (!$stop) {
		&subs::subprocessor_heartbeat();
		my $rin = '';
		vec($rin, fileno($fh), 1) = 1;
		my $n = select(my $rout = $rin, undef, undef, 2);
		if ($n > 0) {
			my $got = sysread($fh, my $chunk, 65536);
			last unless defined $got && $got > 0;
			$buffer .= $chunk;
			my $saw = 0;
			while ($buffer =~ s/^([^\n]*)\n//) {
				my ($events, $path) = split /\|/, $1, 2;
				next unless (defined $path && length $path);
				my $location = &subs::archive_watch_event({ root => $root, path => $path });
				next unless $location;
				$pending{$location} = 1;
				$saw = 1;
			}
			$last = time if $saw;
		}
		# a restart re-adds recursive watches for subdirectories made since the
		# last start; an idle half hour is the right moment to pay for it
		if (time - $started >= 1800 && !%pending) { last }
		next unless (%pending && time - $last >= 10);
		my $deferred = 0;
		foreach my $location ( sort keys %pending ) {
			if (&subs::archive_watch_busy({ location => $location })) { $deferred = 1; next; }
			&subs::archive_watch_check({ location => $location, root => $root });
			delete $pending{$location};
		}
		$last = time if $deferred;
	}
	kill 'TERM', $pid;
	close $fh;
	return 1;
}

# The evaluation schedules live in this machine's queue, but the cadence that
# asks for them is a shared setting. Re-read the wishes every few minutes so a
# machine that stays up learns of a cadence changed on a peer.
sub job_evaluation_schedules {
	my ($args) = @_;
	sleep 120;
	while (1) {
		&subs::subprocessor_heartbeat();
		eval { &subs::nightly_evaluation_reconcile(); };
		sleep 300;
	}
}

# The evaluation dispatch: the server assigns each scheduled run to a ready
# worker a few minutes before it is due, and every machine turns an assignment
# addressed to it into a queued job.
sub job_evaluation_dispatch {
	my ($args) = @_;
	sleep 45;
	while (1) {
		&subs::subprocessor_heartbeat();
		# Heartbeat between every tick: a full index build can run for minutes, and
		# the old loop only renewed its lease once per minute before starting the
		# next heavy tick. The builder itself also keeps the lease alive per batch.
		eval { &subs::evaluation_dispatch_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::where_audit_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::guide_audit_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::persona_audit_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::refresh_rate_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::coding_tools_audit_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::semantic_index_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::code_index_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::memory_index_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::evaluation_index_tick(); };
		&subs::subprocessor_heartbeat();
		eval { &subs::jawncode_tick_tick(); };
		&subs::subprocessor_heartbeat();
		sleep 60;
	}
}

# The utility scheduler: alarms, navigation, sync and the rest run from the
# timers this registers, so it must own a process and a loop of its own. On
# Unix subs::subprocessor forks it as before; on a box without fork the named
# job starts perl/subprocessor_worker.pl. The bodies live in
# perl/utility_jobs.pl; the two entry points that host this job (President.pl
# and perl/subprocessor_worker.pl) load it, so jobs.pl stays a leaf in the
# require graph (Calendar.pm requires jobs.pl).
sub job_utility_functions {
	my ($args) = @_;
	# A forked child inherited these from President; a worker fills them from
	# subroutines.pl. utility_jobs.pl declares the same package variables.
	$President::config = $subs::config unless $President::config;
	$President::device = $subs::device unless defined $President::device;
	$President::log = $subs::log unless $President::log;
	my $status_file = &subs::home('~/.president/status');
	Mojo::IOLoop->timer(2 => sub {
		&President::utility_functions();
	});
	# The heartbeat throttle is ten seconds and the empty-status fallback is
	# not urgent (the master writes 'good' at boot), so a ten-second timer
	# keeps the same heartbeat cadence without thirty wakeups a minute.
	Mojo::IOLoop->recurring(10 => sub {
		&subs::subprocessor_heartbeat();
		if ($gb::utility_functions_watcher == 0) {
			$gb::utility_functions_watcher = 1;
			$President::log->info('starting utility functions');
		}
		my $f_status = read_file($status_file);
		if ($f_status eq '') {
			write_file($status_file, 'good');
			print "wrote status good\n";
		}
	});
	Mojo::IOLoop->start;
}

# The house audio engine's supervisor (perl/Audio.pl). The engine is optional:
# the supervisor owns its one child, restarts it on a backoff ladder, and a
# machine with no staged binary waits at its 30s cap rather than spinning. It
# is a resident loop, so it is started from President as a real child.
sub job_audio_supervisor {
	$ENV{PURPOSE} = 'audio';
	# Audio.pl parses @ARGV at file scope; the master's own arguments belong
	# to ./jawn, so the supervisor gets none of them and uses its defaults
	# (alsa, hw:1,0, 64/256, ~/.president/audio.sock, and the durable
	# state_dir/audio/audio-plan.json).
	local @ARGV = ();
	require './perl/Audio.pl';
}

# The video engine's supervisor (perl/Video.pl). The engine is optional too:
# the supervisor owns its one child, restarts it on a backoff ladder, and a
# machine with no staged binary waits at its 30s cap rather than spinning. It
# is a resident loop, so it is started from President as a real child.
sub job_video_supervisor {
	$ENV{PURPOSE} = 'video';
	# Video.pl parses @ARGV at file scope; the master's own arguments belong to
	# ./jawn, so the supervisor gets none of them and uses its defaults.
	local @ARGV = ();
	require './perl/Video.pl';
}

# The local embedding server's supervisor (perl/Embed.pl). The binary is
# optional; this job owns its one child on a machine that has llama-server and
# a nomic GGUF staged. The port follows the configured local URL, so a setting
# on 11436 is served there rather than the default 11435.
sub job_embed_supervisor {
	$ENV{PURPOSE} = 'embed';
	require './perl/Embed.pl';
	my $url = eval { &subs::ai_embedding_url() } || '';
	local @ARGV = ('--port', Embed::port_from_url($url));
	Embed::main();
}

%JOB = (
	'audio supervisor' => \&job_audio_supervisor,
	'video supervisor' => \&job_video_supervisor,
	'embed supervisor' => \&job_embed_supervisor,
	'app release sync' => \&job_app_release_sync,
	'slow loops' => \&job_slow_loops,
	'utility functions' => \&job_utility_functions,
	'house levels' => \&job_house_levels,
	'device mdns sync' => \&job_device_mdns_sync,
	'adf receipt watch' => \&job_adf_receipt_watch,
	'house advertise' => \&job_house_advertise,
	'sshd watcher' => \&job_sshd_watcher,
	'lan presence beacon' => \&job_lan_presence_beacon,
	'lan presence listener' => \&job_lan_presence_listener,
	'chirp listener' => \&job_chirp_listener,
	'chirp beacon' => \&job_chirp_beacon,
	'lan mesh wake' => \&job_lan_mesh_wake,
	'ble adopt scan' => \&job_ble_adopt_scan,
	'wake schedule' => \&job_wake_schedule,
	'address directory' => \&job_address_directory,
	'say it' => \&job_say_it,
	'guide verify look' => \&job_guide_verify_look,
	'watch reply wifi' => \&job_watch_reply_wifi,
	'watch reply audio' => \&job_watch_reply_audio,
	'embedded toggle sender' => \&job_embedded_toggle_send,
	'embedded toggle refresh' => \&job_embedded_toggle_refresh,
	'voice sync' => \&job_voice_sync,
	'whisper server' => \&job_whisper_server,
	'Minion Worker' => \&job_minion_worker,
	'rotation reseal' => \&job_rotation_reseal,
	'cloud sync sweep' => \&job_cloud_sync_sweep,
	'archive watch' => \&job_archive_watch,
	'evaluation schedules' => \&job_evaluation_schedules,
	'evaluation dispatch' => \&job_evaluation_dispatch,
);

1;

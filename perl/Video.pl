#!/usr/bin/perl

# Video: keep this machine's one video engine running.
#
# The engine (perl/video/jawn-video, built and staged by scripts/build_video.pl)
# is optional: a machine that cannot build it keeps the browser picture path.
# But on a machine that has one, something has to own it, or the first crash
# leaves Studio and Music with no picture until a person notices. This is that
# owner: one supervisor per machine, one child per supervisor.
#
# It is deliberately NOT started by a web request. A request that forks a daemon
# leaves a process no worker owns and no restart stops. President starts it when
# the staged binary is present, as a real child (`fork => 1`), so the master owns
# it and a restart stops it.
#
# The decisions that matter:
#
#   adopt    a supervisor killed with SIGKILL leaves its engine behind, still
#            serving the socket. Before spawning, a `video status` command is
#            sent over that socket: if it answers ok:true the engine is live and
#            is adopted instead of starting a second one. The status file then
#            names no child pid and says adopted true, and the socket is polled.
#            The supervisor spawns its own engine only once the adopted one stops
#            answering. Adoption is refused when the process on the socket is
#            running a replaced binary: a pull restages perl/video/jawn-video
#            while the old process lives on, and adopting it would keep the old
#            engine across every restart. The stale process is stopped (TERM,
#            then KILL) and the staged binary is started in its place.
#   lock     an flock on ~/.president/video.lock. A second supervisor says one
#            sentence and exits 1 instead of starting a second engine on the
#            same socket. flock is held by the kernel for the life of the open
#            file description, so a SIGKILL releases it; the lock file itself is
#            never unlinked, because unlinking it would let a third supervisor
#            create a different inode and run beside the second.
#   backoff  1, 2, 5, 10, 30 seconds, indexed by consecutive quick failures. An
#            engine that ran for LONG_RUN seconds is treated as healthy, so its
#            next crash starts the ladder again at 1s. A crash loop is slowed
#            rather than allowed to spin.
#   status   ~/.president/video.json, written atomically (temp file + rename)
#            after every start and every exit, so --status never reads half a
#            file. The child's pid is null while it is down, so --check is 1
#            during a backoff even though the supervisor is alive.
#   wedge    a started stream run that reports no frame for ten seconds is a
#            wedged engine, not a slow one: it still answers status, so adoption
#            and --check cannot see it (the laptop's ran that way for thirteen
#            hours on 2026-12-13). The supervisor stops that engine and starts a
#            fresh one; a Music viewer reconnects and rebuilds its run.
#   signals  TERM and INT set a flag; the loop stops the child (TERM, then KILL
#            after a grace), reaps it, unlinks the status file and exits 0. A
#            clean exit leaves no detached engine behind.
#
# An adopted engine is not our child: it is left running (a stopped supervisor
# never signals a process it did not start), and the next supervisor adopts it
# again. A missing binary is reported once, not once per retry: the engine stays
# optional, and the supervisor waits at its cap rather than spinning.
use strict;
use warnings;

use Cwd qw(abs_path);
use Errno qw(EPERM);
use Fcntl qw(:flock F_GETFD F_SETFD FD_CLOEXEC);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use IO::Select ();
use JSON::PP ();
use POSIX ();
use Time::HiRes qw(sleep time);

# The ladder, and the two slow paths. A quarter-second poll is fast enough to
# notice a signal while a child is running and cheap enough to be invisible.
my @RESTART_DELAYS = (1, 2, 5, 10, 30);
my $LONG_RUN       = 30;
my $MISSING_RETRY  = 30;
my $STOP_GRACE     = 5;
my $POLL           = 0.25;
my $ADOPT_POLL     = 1;
# A build that has not answered in ten minutes is wedged, not slow: the pipe
# read is bounded by this deadline instead of running to EOF forever.
# JAWNOS_VIDEO_BUILD_TIMEOUT overrides it (mirrors the audio supervisor).
my $BUILD_TIMEOUT  = 600;
$BUILD_TIMEOUT = $ENV{'JAWNOS_VIDEO_BUILD_TIMEOUT'}
	if defined $ENV{'JAWNOS_VIDEO_BUILD_TIMEOUT'}
		&& $ENV{'JAWNOS_VIDEO_BUILD_TIMEOUT'} =~ /\A[1-9][0-9]*\z/;
# A live engine answers in microseconds; one second is long enough to tell a
# healthy engine from a wedged one.
my $PROBE_TIMEOUT  = 1;

# The audio master clock (docs/video-engine.md §4.3). The supervisor poll runs
# on the same quarter second as the loop, and one second is the client
# module's smallest bounded read: a slow engine costs a poll, never the loop.
my $CLOCK_POLL    = 0.2;
my $CLOCK_TIMEOUT = 1;

# A started stream run must produce a frame. A wedged engine goes on answering
# status (the laptop's did for thirteen hours, adopted at that), so status alone
# cannot see it; a run that names a stream sink, is not paused and reports zero
# frames for this long is replaced. The window is generous: a start's first
# frame is a fraction of a second and a seek is under three. A run that names a
# `last_error` is a known source fault, not a wedge, and is left to the route.
# JAWNOS_VIDEO_STREAM_STALL shortens the window so a test need not wait ten
# seconds; the health poll is the same interval the adopt probe uses.
my $HEALTH_POLL  = 2;
my $STREAM_STALL = (defined $ENV{'JAWNOS_VIDEO_STREAM_STALL'}
	&& $ENV{'JAWNOS_VIDEO_STREAM_STALL'} =~ /\A\d+(?:\.\d+)?\z/
	&& $ENV{'JAWNOS_VIDEO_STREAM_STALL'} > 0)
	? 0 + $ENV{'JAWNOS_VIDEO_STREAM_STALL'} : 10;

my $script     = abs_path(__FILE__) // __FILE__;
my $script_dir = dirname($script);
my $root       = dirname($script_dir);

# The engine's path rules and the one client live in the tree's lib/. Loaded by
# absolute path for the same reason Audio.pl loads its module: the supervisor is
# run from this tree, whatever the cwd.
my $engine_loaded = 0;
sub load_engine {
	return $engine_loaded if $engine_loaded;
	my $path = "$root/lib/JawnOS/Video/Engine.pm";
	return 0 unless -f $path;
	unshift @INC, "$root/lib";
	require $path;
	$engine_loaded = 1;
	return 1;
}

# The clock helpers are pure and live beside the client. A machine that has the
# video engine but not this file keeps supervising; it simply has no clock.
my ($clock_loaded, $clock_tried) = (0, 0);
sub load_clock {
	return $clock_loaded if $clock_loaded;
	return 0 if $clock_tried;
	$clock_tried = 1;
	my $path = "$root/lib/JawnOS/Video/Clock.pm";
	return 0 unless -f $path;
	unshift @INC, "$root/lib" unless grep { $_ eq "$root/lib" } @INC;
	$clock_loaded = eval { require $path; 1 } ? 1 : 0;
	return $clock_loaded;
}

# The audio client is read-only here: the supervisor never starts, stops or
# owns the audio engine. A load failure is a machine with no audio clock, not a
# reason to stop supervising the video engine.
my ($audio_loaded, $audio_tried) = (0, 0);
sub load_audio_engine {
	return $audio_loaded if $audio_loaded;
	return 0 if $audio_tried;
	$audio_tried = 1;
	my $path = "$root/lib/JawnOS/Audio/Engine.pm";
	return 0 unless -f $path;
	unshift @INC, "$root/lib" unless grep { $_ eq "$root/lib" } @INC;
	$audio_loaded = eval { require $path; 1 } ? 1 : 0;
	return $audio_loaded;
}

sub home_dir {
	my $home = $ENV{'HOME'};
	return $home if defined $home && length $home;
	my $passwd = eval { (getpwuid($<))[7] };
	return $passwd if defined $passwd && length $passwd;
	return '.';
}

my $home        = home_dir();
my $state_dir   = "$home/.president";
my $status_path = "$state_dir/video.json";
my $lock_path   = "$state_dir/video.lock";

sub usage {
	return <<'USAGE';
Usage: perl perl/Video.pl [options]
   or: perl perl/Video.pl --status
   or: perl perl/Video.pl --check

Keeps this machine's one video engine (perl/video/jawn-video --serve) running.
It restarts the engine when it exits, at 1, 2, 5, 10 and then 30 second
intervals, and refuses to run beside a second supervisor.

On start it adopts a live engine answering on the socket (a `video status`
command must answer with "ok": true) instead of starting a second one, and
starts its own only after the adopted engine stops answering.

Options:
  --binary PATH    engine binary (default perl/video/jawn-video under this tree,
                   or JAWNOS_VIDEO_BINARY)
  --status         print ~/.president/video.json and exit
  --check          exit 0 while the supervisor and its engine are alive,
                   1 otherwise (an adopted engine counts while it answers)
  --help           this text

The socket is resolved exactly as the engine resolves it: JAWNOS_VIDEO_SOCKET,
then $XDG_STATE_HOME/jawnos/video/video.sock, then
$HOME/.local/state/jawnos/video/video.sock, then .president/video.sock.

The status file is written while the supervisor runs and removed on a clean
stop. Its keys are: ok, pid (the engine child, null while it is down or while an
engine is adopted), adopted, running, since, restarts, last_error,
supervisor_pid, socket, binary, started_at, engine_since, last_exit,
consecutive_restarts, backoff and updated_at.
USAGE
}

sub fatal {
	my ($message) = @_;
	print STDERR "video supervisor: $message\n";
	exit 2;
}

# --- command line -------------------------------------------------------------

my ($mode, $given_binary) = ('run', undef);
my @argv = @ARGV;
while (@argv) {
	my $arg = shift @argv;
	if ($arg eq '--help' || $arg eq '-h') {
		print usage();
		exit 0;
	}
	elsif ($arg eq '--status') { $mode = 'status' }
	elsif ($arg eq '--check')  { $mode = 'check' }
	elsif ($arg eq '--binary') {
		fatal('--binary needs a value') unless @argv;
		$given_binary = shift @argv;
	}
	elsif ($arg =~ /^--binary=(.*)$/s) { $given_binary = $1 }
	else {
		fatal("unknown argument: $arg (try --help)");
	}
}

# Flags, then the environment, then the defaults. The engine always resolves the
# socket itself from the same environment, so the supervisor never passes
# --socket: both sides read one convention, and a test can point both at one
# temporary path with JAWNOS_VIDEO_SOCKET.
load_engine();
load_clock();
my $socket = $engine_loaded
	? JawnOS::Video::Engine::video_engine_socket()
	: "$state_dir/video.sock";
my $default_binary = $engine_loaded
	? JawnOS::Video::Engine::video_engine_binary()
	: "$root/perl/video/jawn-video";
my $binary = $given_binary;
$binary = $ENV{'JAWNOS_VIDEO_BINARY'}
	if !defined $binary && defined $ENV{'JAWNOS_VIDEO_BINARY'} && length $ENV{'JAWNOS_VIDEO_BINARY'};
$binary = $default_binary unless defined $binary && length $binary;

# --- status and check ---------------------------------------------------------

sub read_status {
	return undef unless -s $status_path;
	open(my $fh, '<', $status_path) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->decode($raw) };
	return ref $data eq 'HASH' ? $data : undef;
}

sub pid_alive {
	my ($pid) = @_;
	return 0 unless defined $pid && $pid =~ /\A[0-9]+\z/ && $pid > 0;
	return 1 if kill(0, $pid);
	# A process owned by another user exists but cannot be signalled.
	return $! == EPERM ? 1 : 0;
}

# The socket is a live engine only when its status answer is ok. The probe
# keeps its own one-second bound so a wedged engine does not stall the loop.
sub video_answers {
	return 0 unless load_engine();
	no warnings 'once';    # the package variable is read here and in the module
	local $JawnOS::Video::Engine::video_engine_timeout = $PROBE_TIMEOUT;
	my $reply = JawnOS::Video::Engine::video_engine_status();
	return 0 unless ref $reply eq 'HASH' && $reply->{'ok'};
	return $reply;
}

if ($mode eq 'status') {
	my $data = read_status();
	unless ($data) {
		print STDERR "video supervisor: no status file at $status_path\n";
		exit 1;
	}
	print JSON::PP->new->canonical->pretty->encode($data);
	exit 0;
}

if ($mode eq 'check') {
	my $data = read_status() or exit 1;
	# The supervisor must be the one that wrote the file. An adopted engine has
	# no child pid, so liveness there is the socket's answer rather than a kill.
	exit 1 unless pid_alive($data->{'supervisor_pid'});
	if ($data->{'adopted'}) {
		my $path = $data->{'socket'};
		$path = $socket unless defined $path && length $path;
		# The module resolves the socket from the environment; the stored path
		# is the same one in every normal run.
		exit(video_answers() ? 0 : 1);
	}
	exit(pid_alive($data->{'pid'}) ? 0 : 1);
}

# --- one supervisor per machine ----------------------------------------------

make_path($state_dir) unless -d $state_dir;
fatal("cannot create $state_dir: $!") unless -d $state_dir;
open(my $lock, '>>', $lock_path)
	or fatal("cannot open the lock $lock_path: $!");
# Close the lock in the child's exec rather than only in fork: an inherited
# descriptor would keep the lock held after the supervisor is gone.
my $lock_flags = fcntl($lock, F_GETFD, 0);
fcntl($lock, F_SETFD, ($lock_flags // 0) | FD_CLOEXEC) if defined $lock_flags;
unless (flock($lock, LOCK_EX | LOCK_NB)) {
	print STDERR "video supervisor: another video supervisor already holds $lock_path; not starting a second one\n";
	exit 1;
}

# --- state --------------------------------------------------------------------

my $supervisor_pid   = $$;
my $supervisor_start = time;
my $child_pid;
my $child_started;
my $restarts             = 0;
my $consecutive_restarts = 0;
my $backoff              = 0;
my $last_exit;
my $last_error;
my $missing_said         = 0;
my $stop                 = 0;
my $next_start           = 0;
my $adopted;
my $adopted_since;
my $next_probe           = 0;
my $next_clock           = 0;
my $next_health          = 0;
my $health_since;
my $clock_state          = '';

sub write_status {
	my $running = $adopted
		? 1
		: (defined $child_pid && pid_alive($child_pid)) ? 1 : 0;
	my $since = $adopted && defined $adopted_since ? $adopted_since
		: defined $child_started ? $child_started : $supervisor_start;
	my $data = {
		ok                   => JSON::PP::true,
		pid                  => $child_pid,
		adopted              => $adopted ? JSON::PP::true : JSON::PP::false,
		running              => $running ? JSON::PP::true : JSON::PP::false,
		since                => int($since),
		restarts             => $restarts,
		last_error           => $last_error,
		supervisor_pid       => $supervisor_pid,
		socket               => $socket,
		binary               => $binary,
		started_at           => int($supervisor_start),
		engine_since         => $adopted && defined $adopted_since ? int($adopted_since)
			: defined $child_started ? int($child_started) : undef,
		last_exit            => $last_exit,
		consecutive_restarts => $consecutive_restarts,
		backoff              => $backoff,
		updated_at           => int(time),
	};
	my $json = JSON::PP->new->canonical->encode($data);
	my $tmp  = "$status_path.$$.tmp";
	my $fh;
	unless (open($fh, '>', $tmp)) {
		warn "video supervisor: cannot write $tmp: $!\n";
		return;
	}
	print {$fh} $json, "\n";
	close $fh;
	rename($tmp, $status_path)
		or do {
			warn "video supervisor: cannot replace $status_path: $!\n";
			unlink $tmp;
		};
	return 1;
}

sub describe_wait {
	my ($raw) = @_;
	return 'signal ' . POSIX::WTERMSIG($raw) if POSIX::WIFSIGNALED($raw);
	return 'exit ' . POSIX::WEXITSTATUS($raw) if POSIX::WIFEXITED($raw);
	return "status $raw";
}

sub report_missing {
	return if $missing_said;
	$missing_said = 1;
	print STDERR "video supervisor: the engine binary $binary is missing or not executable;"
		. " the video engine is optional, checking again every ${MISSING_RETRY}s\n";
}

# Signal an engine by its process group first, then by pid alone. Our child
# calls setsid before exec, so its group is its own pid and the group signal
# reaches the ffmpeg grandchildren a plain pid signal would leave behind. An
# adopted engine we did not spawn may not lead a group of its own; the group
# kill then simply signals nobody and the plain pid kill is the fallback.
sub signal_engine {
	my ($sig, $pid) = @_;
	return 0 unless defined $pid && $pid =~ /\A[0-9]+\z/ && $pid > 0;
	my $sent = 0;
	if ($^O ne 'MSWin32') {
		my $group_sent = kill $sig, -$pid;
		$sent = $group_sent if $group_sent;
	}
	$sent = kill $sig, $pid unless $sent;
	return $sent;
}

# The engine is spawned with --serve and nothing else: it resolves the same
# socket path this supervisor probes, so the two can never disagree.
sub spawn_engine {
	my $pid = fork();
	unless (defined $pid) {
		warn "video supervisor: cannot fork: $!\n";
		return undef;
	}
	if ($pid == 0) {
		# Belt and braces: FD_CLOEXEC should already have done this on exec.
		close $lock;
		# Own session and process group, so signal_engine can take the whole
		# tree (the engine and its ffmpeg grandchildren) with one group kill.
		if ($^O ne 'MSWin32') {
			eval { POSIX::setsid() };
		}
		my @args = ($binary, '--serve');
		exec { $binary } @args or do {
			print STDERR "video supervisor: cannot run $binary: $!\n";
			POSIX::_exit(127);
		};
	}
	return $pid;
}

sub child_exited {
	my ($raw) = @_;
	my $ran = defined $child_started ? time - $child_started : 0;
	$last_exit = describe_wait($raw);
	# A real run earns a fresh ladder; a run of a few milliseconds does not.
	$consecutive_restarts = 0 if $ran >= $LONG_RUN;
	my $delay = $RESTART_DELAYS[$consecutive_restarts];
	$delay = $RESTART_DELAYS[-1] unless defined $delay;
	$consecutive_restarts++;
	$restarts++;
	$backoff    = $delay;
	$last_error = "the video engine $last_exit after " . int($ran) . "s";
	$child_pid     = undef;
	$child_started = undef;
	write_status();
	print "video supervisor: engine $last_exit after " . int($ran)
		. "s; restarting in ${delay}s\n";
	return $delay;
}

sub stop_supervisor {
	if (defined $child_pid) {
		signal_engine('TERM', $child_pid);
		my $deadline = time + $STOP_GRACE;
		my $reaped   = 0;
		while (time < $deadline) {
			if (waitpid($child_pid, POSIX::WNOHANG()) == $child_pid) {
				$reaped = 1;
				last;
			}
			sleep 0.05;
		}
		unless ($reaped) {
			signal_engine('KILL', $child_pid);
			waitpid($child_pid, 0);
		}
		$child_pid = undef;
	}
	# An adopted engine is not our child and the protocol has no quit for the
	# serve process, so it is left running for the next supervisor to adopt.
	unlink $status_path;
	print "video supervisor: stopped\n";
	exit 0;
}

my $engine_build_at = 0;
sub ensure_video_fresh {
	# The staged binary is a build artifact. A pull can change engine/ without
	# restaging it, so the supervisor asks the one build script whether the
	# binary is fresh before it spawns one. A hand-run supervisor with a binary
	# of its own (`--binary` or the environment) never touches the tree's engine.
	my $script = ( defined $ENV{'JAWNOS_VIDEO_BUILD'} && length $ENV{'JAWNOS_VIDEO_BUILD'} )
		? $ENV{'JAWNOS_VIDEO_BUILD'} : "$root/scripts/build_video.pl";
	return unless -f $script;
	return if defined $given_binary
		|| ( defined $ENV{'JAWNOS_VIDEO_BINARY'} && length $ENV{'JAWNOS_VIDEO_BINARY'} );
	# A missing toolchain answers in a sentence; do not run it on every backoff
	# step. A real engine change is noticed within a minute.
	return if $engine_build_at && time - $engine_build_at < 60;
	$engine_build_at = time;
	# The build script leads its own session/process group, so a timeout or a
	# stop kills cargo with it instead of orphaning a rustc that keeps the
	# cargo build-dir lock and the machine's memory (seen on the 1.8 GB
	# aarch64 board). Mirror of the audio supervisor's ensure_engine_fresh.
	pipe(my $build_r, my $build_w) or return;
	my $pid = fork();
	unless ( defined $pid ) {
		close $build_r;
		close $build_w;
		return;
	}
	if ( !$pid ) {
		close $build_r;
		eval { POSIX::setsid() };
		open(STDOUT, '>&', $build_w) or POSIX::_exit(127);
		open(STDERR, '>&', $build_w) or POSIX::_exit(127);
		close $build_w;
		exec $^X, $script, '--if-stale' or POSIX::_exit(127);
	}
	close $build_w;
	my $fh = $build_r;
	# Bounded pipe read: a wedged build must not hold the supervisor (or a
	# stop) forever waiting for EOF. Poll with IO::Select in slices, honour
	# $stop between polls, and give up at $BUILD_TIMEOUT. Lines are split
	# from a sysread buffer, so a partial line can never block the deadline.
	my $summary  = '';
	my $buffer   = '';
	my $deadline = time + $BUILD_TIMEOUT;
	my $aborted;
	my $select = IO::Select->new($fh);
	while (1) {
		if ($stop) {
			$aborted = 'stopped';
			last;
		}
		my $remaining = $deadline - time;
		if ($remaining <= 0) {
			$aborted = "timed out after ${BUILD_TIMEOUT}s";
			last;
		}
		my $slice = $remaining < $POLL ? $remaining : $POLL;
		next unless $select->can_read($slice);
		my $chunk = '';
		my $read  = sysread($fh, $chunk, 4096);
		if (!defined $read) {
			# A signal interrupted the read: loop round to honour $stop or
			# the deadline rather than treating it as EOF.
			next if $!{EINTR};
			last;
		}
		last if $read == 0;
		$buffer .= $chunk;
		while ($buffer =~ s/\A([^\n]*)\n//) {
			my $line = $1;
			$summary = $line if $line =~ /^(?:fresh|built):/;
		}
	}
	if ($aborted) {
		kill 'TERM', -$pid, $pid;
		my $grace = time + 2;
		my $reaped = 0;
		while (time < $grace) {
			if (waitpid($pid, POSIX::WNOHANG()) == $pid) {
				$reaped = 1;
				last;
			}
			sleep 0.05;
		}
		unless ($reaped) {
			kill 'KILL', -$pid, $pid;
			waitpid($pid, 0);
		}
		close $fh;
		print STDERR "video supervisor: the engine build $aborted; killed build $pid and its group\n";
		return;
	}
	$summary = $buffer if $buffer =~ /^(?:fresh|built):/;
	close $fh;
	waitpid($pid, 0);
	return unless $? == 0 && length $summary;
	chomp $summary;
	print "video supervisor: engine $summary\n";
}

# --- adopt a live engine on start ---------------------------------------------

# Which process owns the socket? Only a jawn-video process is one we may judge
# stale; a test stand-in (perl running a script) is adopted as it always was.
# The cmdline filter keeps this cheap: we read one file per process, not its fd
# table, until one names the engine.
sub socket_owner_pid {
	my ($path) = @_;
	return undef unless $^O eq 'linux';
	# A Unix socket file's filesystem inode is not the socket inode; /proc/net/unix
	# is the map from the bound path to the inode /proc/<pid>/fd names.
	my $inode;
	if (open(my $unix, '<', '/proc/net/unix')) {
		while (my $line = <$unix>) {
			my @field = split ' ', $line;
			next unless @field >= 8;
			my $name = join(' ', @field[7 .. $#field]);
			if ($name eq $path) { $inode = $field[6]; last; }
		}
		close $unix;
	}
	return undef unless defined $inode && length $inode;
	my $needle = 'socket:[' . $inode . ']';
	opendir(my $proc, '/proc') or return undef;
	my @pids = grep { /\A[0-9]+\z/ } readdir($proc);
	closedir($proc);
	for my $pid (@pids) {
		my $cmdline = '';
		if (open(my $fh, '<', "/proc/$pid/cmdline")) {
			local $/;
			$cmdline = <$fh> // '';
			close $fh;
		}
		next unless $cmdline =~ /jawn-video/;
		opendir(my $fds, "/proc/$pid/fd") or next;
		my @fds = readdir($fds);
		closedir($fds);
		for my $fd (@fds) {
			next if $fd eq '.' || $fd eq '..';
			my $target = readlink("/proc/$pid/fd/$fd");
			return $pid if defined $target && $target eq $needle;
		}
	}
	return undef;
}

# True when the engine process is not running the staged file: its executable
# link reads as "<path> (deleted)" after a restage, or resolves to another
# inode. A machine with no staged binary keeps the running engine rather than
# kill the only one it has.
sub adopted_engine_is_stale {
	my ($pid, $engine_binary) = @_;
	return 0 unless defined $pid && $pid =~ /\A[0-9]+\z/;
	my $staged = abs_path($engine_binary);
	return 0 unless defined $staged && -e $staged;
	my $exe = readlink("/proc/$pid/exe");
	return 1 unless defined $exe && length $exe;
	return 1 if $exe =~ / \(deleted\)\z/;
	my @running = stat($exe);
	my @disk    = stat($staged);
	return 1 unless @running && @disk;
	return ($running[0] == $disk[0] && $running[1] == $disk[1]) ? 0 : 1;
}

# Stop an engine process this supervisor did not start. The protocol has no quit
# command, so TERM then KILL, the same order a child gets. `$why` is the one
# printed sentence; the caller knows whether the file was replaced or the run
# stopped producing frames.
sub stop_engine_pid {
	my ($pid, $why) = @_;
	return 0 unless defined $pid && $pid =~ /\A[0-9]+\z/ && pid_alive($pid);
	print "video supervisor: $why\n" if defined $why && length $why;
	signal_engine('TERM', $pid);
	my $deadline = time + $STOP_GRACE;
	while (time < $deadline) {
		return 1 unless pid_alive($pid);
		sleep 0.1;
	}
	signal_engine('KILL', $pid) if pid_alive($pid);
	$deadline = time + $STOP_GRACE;
	while (time < $deadline) {
		return 1 unless pid_alive($pid);
		sleep 0.1;
	}
	return 0;
}

# Stop an engine this supervisor did not start, because its file is gone.
sub stop_stale_engine {
	my ($pid) = @_;
	return stop_engine_pid($pid, "the engine on $socket runs a replaced binary;"
		. " stopping it and starting the staged one");
}

# Run before the signal handlers are installed: a TERM during this first probe
# must not be mistaken for a dead engine. A socket with nothing behind it is
# left alone; the engine removes a stale file itself before binding.
if (video_answers()) {
	my $owner = socket_owner_pid($socket);
	if (defined $owner && adopted_engine_is_stale($owner, $binary)) {
		if (stop_stale_engine($owner)) {
			# Fall through: the loop starts the staged binary.
		}
		else {
			# It did not stop: never start a second engine beside a live
			# one. Adopt-poll it instead; the loop takes over only once it
			# stops answering, exactly as for any other adopted engine.
			$adopted       = 1;
			$adopted_since = time;
			$next_probe    = time + $ADOPT_POLL;
			print "video supervisor: the engine on $socket did not stop;"
				. " not starting a second one beside it; adopting and polling it instead\n";
		}
	}
	else {
		$adopted       = 1;
		$adopted_since = time;
		$next_probe    = time + $ADOPT_POLL;
		print "video supervisor: adopting the engine already serving $socket"
			. " instead of starting a second one\n";
	}
}

# --- feed the audio master clock ---------------------------------------------

# Audio is the master: the worker presents, holds or drops against the sample
# we hand it. This reads the audio engine's transport status and forwards its
# position; it never starts, stops or owns the audio engine. Every command is
# bounded to one second, and any failure is simply "no clock", so a missing or
# wedged engine cannot hold or end the adopt/lock/backoff loop.
#
# One exception: a Music (muxed) program carries a `stream` sink and Music
# owns its clock deliberately, in wall mode, clearing any pinned master
# itself. Forwarding a playing transport's samples into such a program would
# fight those clears every poll, so a stream that still muxes its own audio
# means "send neither the sample nor a clear this poll". A video-only stream
# (`mux_audio: false`, the Music Audio-engine path, MSE or native) has handed
# the sound to jawn-audio and does follow the master. The sink check mirrors
# studio_video_has_stream_sink in perl/Music/04_music_websockets.pl (that
# helper lives in the web worker's Manager package, which a supervisor
# cannot load). A status that cannot be read is no stream sink: the clock
# behaves exactly as it did before this check.
sub video_program_status {
	my $reply = JawnOS::Video::Engine::video_engine_command(
		{ cmd => 'video', action => 'status' }, $CLOCK_TIMEOUT);
	return ref $reply eq 'HASH' ? $reply : undef;
}

sub feed_clock {
	$next_clock = time + $CLOCK_POLL;
	return unless $engine_loaded && $clock_loaded;

	# The video engine is not up: there is no worker to tell, and a child we
	# have not spawned yet starts in wall mode by itself. Wait for one.
	unless ($adopted || (defined $child_pid && pid_alive($child_pid))) {
		$clock_state = 'clear';
		return;
	}

	my $audio_reply;
	if (load_audio_engine()) {
		$audio_reply = JawnOS::Audio::Engine::audio_engine_command(
			{ cmd => 'transport', action => 'status' }, $CLOCK_TIMEOUT);
	}

	# Do not dial an idle worker every poll; one clear after a clock is
	# enough, and a fresh child starts in wall mode on its own. Only a poll
	# that might send a clock or its clear pays for the one status query that
	# decides whether the program owns its own clock.
	my $playing = ref $audio_reply eq 'HASH'
		&& ref $audio_reply->{'transport'} eq 'HASH'
		&& ($audio_reply->{'transport'}{'state'} // '') eq 'playing';
	return if !$playing && $clock_state eq 'clear';

	my $decision = JawnOS::Video::Clock::clock_feed(
		$audio_reply, video_program_status(), $clock_state);
	return if $decision->{'send'} eq 'skip';

	JawnOS::Video::Engine::video_engine_command($decision->{'command'}, $CLOCK_TIMEOUT);
	$clock_state = $decision->{'send'};
}

# --- a live video run that never produces a frame -----------------------------
#
# A Music stream, a Studio preview or a Studio broadcast decodes frames
# continuously; a wedged engine can keep answering `status` while no worker runs.
# Two shapes count:
#
#   * a live run that claims `running` and reports zero frames (the laptop,
#     2026-12-13: adopted for thirteen hours, `running` true, `frames` 0); and
#   * a live-sink plan whose start never took, so `running` is false, the sink
#     never bound a port, and neither `last_error` nor `end_reason` explains it
#     (the laptop, 2026-12-14: a panicking worker left `start` replying ok with
#     no frame, no port and no error).
#
# Only the sinks that feed a live viewer count: a `stream` (Music MSE), a
# `preview` (Studio) or a `broadcast` (MJPEG). A file sink (`png`) has no viewer
# and is left to its route. Adoption and --check only prove the socket answers,
# so watch the frame count and the sink's port instead. A plan loaded moments
# before its start looks like the second shape, which is why the stall window,
# not the first sample, decides: an ordinary plan/start pair starts inside it,
# and an abandoned plan is safe to replace. A named error, a clean end, a paused
# run or a bound port is never this wedge, and resets the clock.

sub stream_run_wedged {
	my $now = time;
	my $reply = load_engine()
		? JawnOS::Video::Engine::video_engine_command(
			{ cmd => 'video', action => 'status' }, $CLOCK_TIMEOUT)
		: undef;
	my ($live_sink, $port) = (0, 0);
	if (ref $reply eq 'HASH' && ref $reply->{'sinks'} eq 'ARRAY') {
		for my $sink (@{ $reply->{'sinks'} }) {
			next unless ref $sink eq 'HASH';
			my $name = $sink->{'name'} // '';
			next unless $name eq 'stream' || $name eq 'preview' || $name eq 'broadcast';
			$live_sink = 1;
			my $bound = $sink->{'port'};
			$port = 1
				if defined $bound && !ref $bound
					&& $bound =~ /\A\d+\z/ && $bound > 0 && $bound < 65536;
		}
	}
	my ($live, $unstarted) = (0, 0);
	if (ref $reply eq 'HASH' && $reply->{'ok'}) {
		my $quiet = !(defined $reply->{'last_error'} && length $reply->{'last_error'})
			&& !(defined $reply->{'end_reason'} && length $reply->{'end_reason'});
		my $zero = defined $reply->{'frames'} && $reply->{'frames'} == 0;
		my $paused = $reply->{'paused'} ? 1 : 0;
		$live = $reply->{'running'} && !$paused && $live_sink && $zero && $quiet;
		$unstarted = !$reply->{'running'} && !$paused
			&& $live_sink && !$port && $zero && $quiet;
	}
	unless ($live || $unstarted) {
		$health_since = undef;
		return 0;
	}
	$health_since = $now unless defined $health_since;
	return 0 if $now - $health_since < $STREAM_STALL;
	# One restart per wedge: forget the clock before the stop so a slow reap
	# cannot fire a second stop on the same run.
	$health_since = undef;
	return 1;
}

# Replace a wedged engine. A child is TERMed and the loop's own waitpid/reap
# starts its replacement through the ordinary backoff ladder; an adopted engine
# is found by its socket (it is not our child) and stopped by pid, then the loop
# spawns the staged binary. Either way the route's relay closes and its viewer
# reconnects to the fresh engine.
sub restart_wedged_engine {
	print "video supervisor: the video run produced no frame for "
		. int($STREAM_STALL) . "s; replacing the engine\n";
	$last_error = 'the video engine stopped producing frames';
	if (defined $child_pid && pid_alive($child_pid)) {
		signal_engine('TERM', $child_pid);
		write_status();
		return 1;
	}
	if ($adopted) {
		my $owner = socket_owner_pid($socket);
		stop_engine_pid($owner, "the engine on $socket stopped producing frames;"
			. " stopping it and starting a fresh one") if defined $owner;
		$adopted       = 0;
		$adopted_since = undef;
		$next_start    = 0;
		write_status();
		return 1;
	}
	return 0;
}

# --- supervise ----------------------------------------------------------------

$SIG{'TERM'} = sub { $stop = 1 };
$SIG{'INT'}  = sub { $stop = 1 };

write_status();
print "video supervisor: supervising $socket (binary $binary)\n";

while (!$stop) {
	feed_clock() if time >= $next_clock;
	if (time >= $next_health) {
		$next_health = time + $HEALTH_POLL;
		restart_wedged_engine() if stream_run_wedged();
	}
	if ($adopted) {
		if (time >= $next_probe) {
			if (video_answers()) {
				$next_probe = time + $ADOPT_POLL;
			}
			else {
				# A signal may have interrupted the probe; do not turn that
				# into a takeover on the way out.
				last if $stop;
				print "video supervisor: the adopted engine at $socket stopped answering;"
					. " starting our own\n";
				$adopted       = 0;
				$adopted_since = undef;
				$next_start    = 0;
				write_status();
			}
		}
		if ($adopted) {
			sleep $POLL;
			next;
		}
	}
	if (defined $child_pid) {
		my $got = waitpid($child_pid, POSIX::WNOHANG());
		if ($got == $child_pid) {
			$next_start = time + child_exited($?);
			next;
		}
	}
	elsif (time >= $next_start) {
		# A pull can move engine/ while the staged binary stays behind; restage
		# it before the missing/binary check, because the first run may be the
		# one that builds the binary at all.
		ensure_video_fresh();
		unless (-f $binary && -x $binary) {
			report_missing();
			$last_exit  = 'engine missing';
			$last_error = "the video engine binary $binary is missing or not executable";
			$child_pid     = undef;
			$child_started = undef;
			write_status();
			$next_start = time + $MISSING_RETRY;
			next;
		}
		my $pid = spawn_engine();
		if (defined $pid) {
			$child_pid     = $pid;
			$child_started = time;
			$next_start    = 0;
			$last_error    = undef;
			write_status();
			print "video supervisor: started engine as $pid\n";
		}
		else {
			$last_exit  = 'the engine could not be started';
			$last_error = 'the video engine could not be started';
			$child_pid     = undef;
			$child_started = undef;
			write_status();
			print "video supervisor: $last_error; retrying in ${MISSING_RETRY}s\n";
			$next_start = time + $MISSING_RETRY;
		}
	}
	sleep $POLL;
}

stop_supervisor();

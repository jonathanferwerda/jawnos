# tests-for: perl/Video.pl
# covers:    the video supervisor: --status and --check with no status file, the
#            lock refusing a second supervisor, a missing binary reported once
#            while the supervisor waits rather than spinning, a spawned child
#            reaped on TERM with no detached engine, a spawned engine leading
#            its own process group so its grandchildren die with it, and a live
#            engine found on the socket at start adopted instead of started
#            twice. An adopted engine running a binary that was replaced on
#            disk is stopped and the staged binary started in its place; one
#            that does not stop is adopt-polled instead of spawning a second
#            engine beside it. A live stream run that reports no frame at all
#            while the engine still answers status is a wedge: the spawned
#            engine is TERMed and replaced, and an adopted one is stopped by its
#            socket and replaced; a paused run and a run naming a last_error are
#            left alone.

use strict;
use warnings;

use FindBin;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX ();
use Socket qw(SOCK_STREAM);
use Test::More;
use Time::HiRes qw(sleep time);

use lib "$FindBin::Bin/lib", "t/lib";

my $root  = abs_path("$FindBin::Bin/..");
my $video = "$root/perl/Video.pl";
ok(-f $video, 'perl/Video.pl is in the tree');
ok(-f "$root/lib/JawnOS/Video/Engine.pm", 'the client module is in the tree');

# Every process this file starts, so a failed assertion cannot leave a
# supervisor or an engine behind.
my @children;
END {
	local $?;
	for my $pid (grep { defined && $_ > 0 } @children) {
		next unless kill(0, $pid);
		kill 'KILL', $pid;
		waitpid($pid, 0);
	}
}

sub wait_for {
	my ($cond, $timeout) = @_;
	my $deadline = time + $timeout;
	while (1) {
		my $value = $cond->();
		return $value if $value;
		return 0 if time >= $deadline;
		sleep 0.05;
	}
}

sub read_text {
	my ($path) = @_;
	return '' unless -s $path;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text // '';
}

sub read_status {
	my ($path) = @_;
	my $raw = read_text($path);
	return undef unless length $raw;
	my $data = eval { JSON::PP->new->decode($raw) };
	return ref $data eq 'HASH' ? $data : undef;
}

sub write_script {
	my ($path, $body) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} "#!$^X\nuse strict;\nuse warnings;\n$body\n";
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

sub start_supervisor {
	my (%opt) = @_;
	my $script = $opt{'script'} || $video;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open(my $log, '>>', $opt{'log'}) or POSIX::_exit(111);
		open(STDOUT, '>&', $log) or POSIX::_exit(111);
		open(STDERR, '>&', $log) or POSIX::_exit(111);
		exec $^X, $script, @{ $opt{'args'} || [] } or POSIX::_exit(127);
	}
	push @children, $pid;
	return $pid;
}

sub stop_supervisor {
	my ($pid) = @_;
	return undef unless defined $pid && kill(0, $pid);
	kill 'TERM', $pid;
	my $raw;
	my $done = wait_for(sub {
		my $got = waitpid($pid, POSIX::WNOHANG());
		return 0 unless $got == $pid;
		$raw = $?;
		return 1;
	}, 10);
	unless ($done) {
		kill 'KILL', $pid;
		waitpid($pid, 0);
		return undef;
	}
	return $raw >> 8;
}

sub run_cli {
	my (@args) = @_;
	require IPC::Open3;
	require Symbol;
	my $err = Symbol::gensym();
	my $pid = IPC::Open3::open3(my $in, my $out, $err, $^X, $video, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# A stand-in for the real engine: it binds the control socket and answers every
# command with an ok object, so the supervisor's adopt probe sees a live engine.
# It logs each request so the test can prove the probe ran more than once.
sub start_fake_engine {
	my ($path, $ready, $log) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $listener = IO::Socket::UNIX->new(
			Local  => $path,
			Type   => SOCK_STREAM,
			Listen => 5,
		) or POSIX::_exit(1);
		open(my $fh, '>', $ready) or POSIX::_exit(1);
		print {$fh} "$$\n";
		close $fh;
		while (my $client = $listener->accept) {
			$client->autoflush(1);
			my $line = <$client>;
			if (defined $line) {
				open(my $lf, '>>', $log) or POSIX::_exit(1);
				print {$lf} $line;
				close $lf;
			}
			print {$client} '{"ok":1,"running":false,"frames":0,'
				. '"source":null,"sinks":[],"inserts":[],"controls":[],"last_error":null}' . "\n";
			close $client;
		}
		close $listener;
		unlink $path;
		POSIX::_exit(0);
	}
	push @children, $pid;
	return $pid;
}

# The body of an engine stand-in that binds the socket and answers status.
# Written to its own file so a test can run it from a copied executable and
# then replace that executable out from under the running process.
sub write_engine_script {
	my ($path) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} <<'ENGINE';
use strict;
use warnings;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
my $listener = IO::Socket::UNIX->new(
    Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
open(my $ready, '>', $ENV{'VIDEO_TEST_READY'}) or POSIX::_exit(1);
print {$ready} "$$\n";
close $ready;
$SIG{'TERM'} = sub { close $listener; unlink $ENV{'VIDEO_TEST_SOCKET'}; POSIX::_exit(0); };
while (my $client = $listener->accept) {
    $client->autoflush(1);
    my $line = <$client>;
    if (defined $line) {
        open(my $log, '>>', $ENV{'VIDEO_TEST_LOG'}) or POSIX::_exit(1);
        print {$log} $line;
        close $log;
    }
    print {$client} '{"ok":1,"running":false,"frames":0,"source":null,"sinks":[],"inserts":[],"controls":[],"last_error":null}' . "\n";
    close $client;
}
close $listener;
unlink $ENV{'VIDEO_TEST_SOCKET'};
POSIX::_exit(0);
ENGINE
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

sub start_engine_from {
	my ($exe, $script) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		exec $exe, $script, '--serve' or POSIX::_exit(127);
	}
	push @children, $pid;
	return $pid;
}

# A fresh home + socket path, so nothing touches the real ~/.president.
sub sandbox {
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	return ($dir, $home, "$home/.president/video.json");
}

# --- no status file ----------------------------------------------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}               = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_BINARY} = "$dir/missing-binary";

	my ($code, $out, $err) = run_cli('--status');
	is($code, 1, '--status with no status file exits 1');
	like($err, qr/no status file at \Q$status\E/, 'and says which file it looked for');
	is($out, '', 'with nothing on stdout');

	($code, $out, $err) = run_cli('--check');
	is($code, 1, '--check with no status file exits 1');
}

# --- the lock refuses a second supervisor -----------------------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_BINARY} = "$dir/missing-binary";
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(args => [], log => $log, status => $status);
	ok(wait_for(sub { -e $status }, 10), 'the first supervisor writes its status file');

	my ($code, undef, $err) = run_cli('--status');
	# --status is not the supervisor: it exits after printing the file.
	is($code, 0, '--status now reads the first supervisor file');

	my ($second, undef, $second_err) = run_cli();
	is($second, 1, 'a second supervisor exits 1');
	like($second_err, qr/another video supervisor already holds/, 'and says the lock is held');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the first supervisor stops cleanly on TERM');
}

# --- a missing binary is one sentence, not a crash loop ---------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_BINARY} = "$dir/absent-engine";
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(args => [], log => $log, status => $status);
	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && defined $got->{'last_error'};
		return $got->{'last_error'} =~ /missing/ ? $got : 0;
	}, 10);
	ok($data, 'the supervisor writes a status file with no engine');

	like($data->{'last_error'}, qr/missing or not executable/,
		'the status file records the missing binary');
	is($data->{'pid'}, undef, 'with no child pid');
	is($data->{'restarts'}, 0, 'and no restart counted');
	ok(!$data->{'adopted'}, 'nothing is adopted');

	my $text = wait_for(sub {
		my $t = read_text($log);
		return $t =~ /missing or not executable/ ? $t : 0;
	}, 5);
	like($text, qr/the video engine is optional/, 'the log says the engine is optional');
	my $said = () = $text =~ /missing or not executable/g;
	is($said, 1, 'the missing binary is reported once, not every retry');

	# Wait past one backoff rung and confirm the supervisor is still waiting
	# rather than spinning.
	sleep 1.2;
	my $after = read_status($status);
	is($after->{'restarts'}, 0, 'the wait is not counted as a crash');

	my ($code, undef, undef) = run_cli('--check');
	is($code, 1, '--check is 1 while there is no engine');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'a TERM stops the waiting supervisor 0');
	ok(!-e $status, 'and removes the status file');
}

# --- a spawned child is reaped on TERM ---------------------------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	my $mark = "$dir/child.pid";
	local $ENV{JAWNOS_VIDEO_BINARY} = write_script("$dir/sleep-engine", <<'ENGINE');
open(my $fh, '>', $ENV{'VIDEO_TEST_CHILD'}) or exit 9;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE
	local $ENV{VIDEO_TEST_CHILD} = $mark;
	my $log = "$dir/supervisor.log";

	my $sup  = start_supervisor(args => [], log => $log, status => $status);
	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got;
	}, 10);
	ok($data, 'the supervisor spawns the engine and records its pid');
	my $child = $data->{'pid'};
	ok(wait_for(sub { -s $mark }, 5), 'the fake engine records its own pid');

	my ($check, undef, undef) = run_cli('--check');
	is($check, 0, '--check is 0 while the child is alive');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'SIGTERM exits the supervisor 0');
	ok(!kill(0, $child), 'and the engine child is stopped and reaped');
	ok(!-e $status, 'the status file is removed');
}

# --- a spawned engine leads its own process group -----------------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	my $mark       = "$dir/child.pid";
	my $kid_mark   = "$dir/grandchild.pid";
	local $ENV{JAWNOS_VIDEO_BINARY} = write_script("$dir/tree-engine", <<'ENGINE');
open(my $fh, '>', $ENV{'VIDEO_TEST_CHILD'}) or exit 9;
print {$fh} "$$\n";
close $fh;
my $kid = fork();
exit 9 unless defined $kid;
if ($kid == 0) {
	open(my $kf, '>', $ENV{'VIDEO_TEST_GRANDCHILD'}) or exit 9;
	print {$kf} "$$\n";
	close $kf;
	sleep 600;
	exit 0;
}
sleep 600;
ENGINE
	local $ENV{VIDEO_TEST_CHILD}      = $mark;
	local $ENV{VIDEO_TEST_GRANDCHILD} = $kid_mark;
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(args => [], log => $log, status => $status);
	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got;
	}, 10);
	ok($data, 'the supervisor spawns the engine that forks a grandchild');
	my $child = $data->{'pid'};
	ok(wait_for(sub { -s $kid_mark }, 5), 'the grandchild records its own pid');
	my $grandchild = read_text($kid_mark);
	$grandchild =~ s/\s+//g;
	push @children, $grandchild if $grandchild =~ /\A[0-9]+\z/;

	SKIP: {
		skip 'process-group identity needs /proc', 2 unless -d '/proc';
		my $group_of = sub {
			my ($pid) = @_;
			open(my $fh, '<', "/proc/$pid/stat") or return undef;
			my $line = <$fh>;
			close $fh;
			return undef unless defined $line;
			$line =~ s/\A.*\) //;
			my @field = split ' ', $line;
			return $field[2];
		};
		is($group_of->($child), $child,
			'the engine child leads its own process group (setsid)');
		is($group_of->($grandchild), $child,
			'and its grandchild is in that group, not the supervisor\'s');
	}

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'SIGTERM exits the supervisor 0');
	ok(!kill(0, $child), 'and the engine child is stopped');
	ok(wait_for(sub { !kill(0, $grandchild) }, 5),
		'and the grandchild dies with it: the group kill, not a pid kill');
	kill 'KILL', $grandchild if $grandchild =~ /\A[0-9]+\z/ && kill(0, $grandchild);
}

# --- a live engine on the socket is adopted, not started twice ---------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	# A missing binary makes a wrong spawn visible: if adoption fails the
	# supervisor would report the missing file instead of an adopted engine.
	local $ENV{JAWNOS_VIDEO_BINARY} = "$dir/should-not-run";
	my $ready = "$dir/engine.ready";
	my $elog  = "$dir/engine.log";

	my $engine = start_fake_engine("$dir/video.sock", $ready, $elog);
	ok(wait_for(sub { -s $ready }, 5), 'the fake engine is listening');

	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);

	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'adopted'};
		return $got;
	}, 10);
	ok($data, 'the supervisor adopts the engine already on the socket');
	ok($data->{'adopted'}, 'the status file says adopted');
	is($data->{'pid'}, undef, 'and names no child of its own');
	ok($data->{'running'}, 'the engine counts as running');

	my $probes = () = read_text($elog) =~ /"cmd"/g;
	cmp_ok($probes, '>=', 1, 'the status command was how it was identified');

	my ($check, undef, undef) = run_cli('--check');
	is($check, 0, '--check is 0 while the adopted engine answers');

	# The adopted engine is polled, not replaced, and starts nothing of its own.
	sleep 1.5;
	ok(kill(0, $engine), 'the adopted engine is still alive');
	my $after = read_status($status);
	is($after->{'pid'}, undef, 'and no second engine was spawned');
	cmp_ok(scalar(() = read_text($elog) =~ /"cmd"/g), '>=', 2, 'it is polled after adoption');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly while adopting');
	# The supervisor's log is block-buffered through the test's pipe, so its
	# adoption sentence is readable only after the process has exited.
	like(read_text($log), qr/adopting the engine already serving/,
		'and the log says it was adopted');
	ok(!-e $status, 'and removes the status file');
	ok(kill(0, $engine), 'the adopted engine is left running for the next supervisor');

	kill 'KILL', $engine;
	waitpid($engine, 0);
	$children[-1] = undef if @children && $children[-1] == $engine;
}

# --- a spawned stream run that never produces a frame is replaced ------------
# The engine answers status (so --check and adoption see a live engine) but its
# stream run reports zero frames: a wedge, not a slow start. The supervisor must
# stop it and let its own ladder start it again.
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                      = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}       = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_STREAM_STALL} = 1;
	local $ENV{VIDEO_TEST_SOCKET}         = "$dir/video.sock";
	local $ENV{VIDEO_TEST_STARTS}         = "$dir/starts";
	my $engine_bin = write_script("$dir/jawn-video", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
open(my $starts, '>>', $ENV{'VIDEO_TEST_STARTS'}) or POSIX::_exit(1);
print {$starts} "$$\n";
close $starts;
my $wedged = 0;
if (open(my $in, '<', $ENV{'VIDEO_TEST_STARTS'})) {
	my @lines = <$in>;
	close $in;
	$wedged = 1 if @lines <= 1;
}
my $listener = IO::Socket::UNIX->new(
	Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
$SIG{'TERM'} = sub { close $listener; unlink $ENV{'VIDEO_TEST_SOCKET'}; POSIX::_exit(0); };
my $wedge = '{"ok":1,"running":true,"paused":false,"frames":0,"source":"ffmpeg",'
	. '"sinks":[{"name":"stream","port":1}],"inserts":[],"controls":[],"last_error":null}';
my $idle = '{"ok":1,"running":false,"frames":0,"source":null,"sinks":[],'
	. '"inserts":[],"controls":[],"last_error":null}';
while (my $client = $listener->accept) {
	$client->autoflush(1);
	<$client>;
	print {$client} ($wedged ? $wedge : $idle) . "\n";
	close $client;
}
close $listener;
unlink $ENV{'VIDEO_TEST_SOCKET'};
POSIX::_exit(0);
ENGINE
	local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);

	my $first = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got->{'pid'};
	}, 10);
	ok($first, 'the supervisor starts the zero-frame stand-in');

	# The first start reports the wedge; the replacement reports an idle engine
	# and stays.
	my $second;
	my $replaced = wait_for(sub {
		my @pids = grep { /\A\d+\z/ } split /\n/, read_text("$dir/starts");
		return 0 unless @pids >= 2;
		$second = $pids[1];
		return 1;
	}, 20);
	ok($replaced, 'a spawned run that never produces a frame is replaced');
	ok(!kill(0, $first), 'the wedged engine is stopped');
	isnt($second, $first, 'and the replacement is a new process');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly after replacing the wedge');
	like(read_text($log), qr/produced no frame for/,
		'and the log says why the engine was replaced');
}

# --- a stream plan whose start never took is replaced -----------------------
# The worker can die before it binds the sink, so `start` replies ok while
# status says not running: no port, no frames, and neither `last_error` nor
# `end_reason` explains it. That is the frame-count wedge in its other shape.
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                      = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}       = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_STREAM_STALL} = 1;
	local $ENV{VIDEO_TEST_SOCKET}         = "$dir/video.sock";
	local $ENV{VIDEO_TEST_STARTS}         = "$dir/starts";
	my $engine_bin = write_script("$dir/jawn-video", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
open(my $starts, '>>', $ENV{'VIDEO_TEST_STARTS'}) or POSIX::_exit(1);
print {$starts} "$$\n";
close $starts;
my $unstarted = 0;
if (open(my $in, '<', $ENV{'VIDEO_TEST_STARTS'})) {
	my @lines = <$in>;
	close $in;
	$unstarted = 1 if @lines <= 1;
}
my $listener = IO::Socket::UNIX->new(
	Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
$SIG{'TERM'} = sub { close $listener; unlink $ENV{'VIDEO_TEST_SOCKET'}; POSIX::_exit(0); };
my $stalled = '{"ok":1,"running":false,"paused":false,"frames":0,"source":"ffmpeg",'
	. '"sinks":[{"name":"stream"}],"inserts":[],"controls":[],"last_error":null,"end_reason":null}';
my $idle = '{"ok":1,"running":false,"frames":0,"source":null,"sinks":[],'
	. '"inserts":[],"controls":[],"last_error":null}';
while (my $client = $listener->accept) {
	$client->autoflush(1);
	<$client>;
	print {$client} ($unstarted ? $stalled : $idle) . "\n";
	close $client;
}
close $listener;
unlink $ENV{'VIDEO_TEST_SOCKET'};
POSIX::_exit(0);
ENGINE
	local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);

	my $first = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got->{'pid'};
	}, 10);
	ok($first, 'the supervisor starts the unbound-stream stand-in');

	my $second;
	my $replaced = wait_for(sub {
		my @pids = grep { /\A\d+\z/ } split /\n/, read_text("$dir/starts");
		return 0 unless @pids >= 2;
		$second = $pids[1];
		return 1;
	}, 20);
	ok($replaced, 'a stream plan whose start never bound a port is replaced');
	ok(!kill(0, $first), 'the unstarted engine is stopped');
	isnt($second, $first, 'and the replacement is a new process');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly after replacing the unstarted run');
	like(read_text($log), qr/produced no frame for/,
		'and the log says why the engine was replaced');
}

# --- an adopted stream run that never produces a frame is stopped ------------
# The adopted engine is not our child: the supervisor must find it by its socket
# and stop it, then start its own. The stand-in's parent exits so the serving
# child is reparented, as a real adopted engine is.
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                      = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}       = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_STREAM_STALL} = 1;
	my $engine_bin    = "$dir/jawn-video";
	my $engine_script = "$dir/engine.pl";

	# The running engine executes a copy of perl under the name jawn-video, so
	# its /proc exe matches the staged binary and it is adopted, not replaced.
	copy(abs_path($^X), $engine_bin) or die "copy perl: $!";
	chmod 0755, $engine_bin or die "chmod $engine_bin: $!";
	open(my $fh, '>', $engine_script) or die "$engine_script: $!";
	print {$fh} <<'ENGINE';
use strict;
use warnings;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
my $pid = fork();
POSIX::_exit(0) if $pid;    # the serving child is reparented, like an adopted engine
my $listener = IO::Socket::UNIX->new(
    Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
open(my $ready, '>', $ENV{'VIDEO_TEST_READY'}) or POSIX::_exit(1);
print {$ready} "$$\n";
close $ready;
$SIG{'TERM'} = sub { close $listener; unlink $ENV{'VIDEO_TEST_SOCKET'}; POSIX::_exit(0); };
while (my $client = $listener->accept) {
    $client->autoflush(1);
    <$client>;
    print {$client} '{"ok":1,"running":true,"paused":false,"frames":0,"source":"ffmpeg",'
        . '"sinks":[{"name":"stream","port":1}],"inserts":[],"controls":[],"last_error":null}' . "\n";
    close $client;
}
close $listener;
unlink $ENV{'VIDEO_TEST_SOCKET'};
POSIX::_exit(0);
ENGINE
	close $fh;

	local $ENV{VIDEO_TEST_SOCKET} = "$dir/video.sock";
	local $ENV{VIDEO_TEST_READY}  = "$dir/engine.ready";
	my $parent = start_engine_from($engine_bin, $engine_script);
	ok(wait_for(sub { -s "$dir/engine.ready" }, 5), 'the adopted stand-in listens');
	my $server = 0 + read_text("$dir/engine.ready");
	ok($server > 0, 'the serving child names its pid');
	waitpid($parent, 0);
	$children[-1] = undef if @children && $children[-1] == $parent;

	local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);
	my $adopted = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'adopted'};
		return 1;
	}, 10);
	ok($adopted, 'the supervisor adopts the zero-frame engine');

	# Reap the serving child as soon as it dies: kill(0) on a zombie still
	# answers, and the supervisor's stop waits on exactly that answer.
	my $gone = wait_for(sub {
		return 1 if waitpid($server, POSIX::WNOHANG()) == $server;
		return 1 unless kill(0, $server);
		return 0;
	}, 20);
	ok($gone, 'an adopted run that never produces a frame is stopped');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly after replacing the adopted wedge');
	like(read_text($log), qr/stopped producing frames/,
		'and the log says the adopted engine was stopped');
}

# --- a paused run, a stopped run and a failing run are not a wedge -----------
# Only a run that claims to be playing and produces no frame, or a stream plan
# whose start never took, is restarted: a paused run has no frames by design, a
# stopped run keeps the port it bound (so it did start), a finished run names
# `eof`, and a run that names a source error is a file fault the route reports,
# not an engine to kill under it.
for my $case (
	[ 'paused', '{"ok":1,"running":true,"paused":true,"frames":0,"source":"ffmpeg",'
		. '"sinks":[{"name":"stream","port":1}],"inserts":[],"controls":[],"last_error":null}' ],
	[ 'failing', '{"ok":1,"running":true,"paused":false,"frames":0,"source":"ffmpeg",'
		. '"sinks":[{"name":"stream","port":1}],"inserts":[],"controls":[],'
		. '"last_error":"source error: cannot decode"}' ],
	[ 'stopped', '{"ok":1,"running":false,"paused":false,"frames":0,"source":"ffmpeg",'
		. '"sinks":[{"name":"stream","port":1}],"inserts":[],"controls":[],"last_error":null}' ],
	[ 'finished', '{"ok":1,"running":false,"paused":false,"frames":90,"source":"ffmpeg",'
		. '"sinks":[{"name":"stream","port":1}],"inserts":[],"controls":[],'
		. '"last_error":null,"end_reason":"eof"}' ],
) {
	my ($name, $reply) = @$case;
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                      = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}       = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_STREAM_STALL} = 1;
	local $ENV{VIDEO_TEST_SOCKET}         = "$dir/video.sock";
	local $ENV{VIDEO_TEST_STATUS}         = $reply;
	local $ENV{VIDEO_TEST_STARTS}         = "$dir/starts";
	my $engine_bin = write_script("$dir/jawn-video", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
open(my $starts, '>>', $ENV{'VIDEO_TEST_STARTS'}) or POSIX::_exit(1);
print {$starts} "$$\n";
close $starts;
my $listener = IO::Socket::UNIX->new(
	Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
$SIG{'TERM'} = sub { close $listener; unlink $ENV{'VIDEO_TEST_SOCKET'}; POSIX::_exit(0); };
while (my $client = $listener->accept) {
	$client->autoflush(1);
	<$client>;
	print {$client} $ENV{'VIDEO_TEST_STATUS'} . "\n";
	close $client;
}
close $listener;
unlink $ENV{'VIDEO_TEST_SOCKET'};
POSIX::_exit(0);
ENGINE
	local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);
	ok(wait_for(sub {
		my $got = read_status($status);
		return $got && $got->{'pid'};
	}, 10), "$name: the zero-frame stand-in starts");

	# Longer than the stall window and two health polls.
	sleep 4;
	my @pids = grep { /\A\d+\z/ } split /\n/, read_text("$dir/starts");
	is(scalar(@pids), 1, "$name: the run is left alone");

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, "$name: the supervisor stops cleanly");
}

# --- a Studio preview or broadcast run is watched like a Music stream -------
# The same zero-frame wedge must replace the engine for the live sinks Studio
# uses; a file sink has no viewer and is left alone.
{
	my @cases = (
		[ 'preview',   'preview',   1 ],
		[ 'broadcast', 'broadcast', 1 ],
		[ 'png',       'png',       0 ],
	);
	for my $case (@cases) {
		my ($name, $sink, $replaced) = @$case;
		my ($dir, $home, $status) = sandbox();
		local $ENV{HOME}                      = $home;
		local $ENV{JAWNOS_VIDEO_SOCKET}       = "$dir/video.sock";
		local $ENV{JAWNOS_VIDEO_STREAM_STALL} = 1;
		local $ENV{VIDEO_TEST_SOCKET}         = "$dir/video.sock";
		local $ENV{VIDEO_TEST_STARTS}         = "$dir/starts";
		local $ENV{VIDEO_TEST_STATUS} = '{"ok":1,"running":true,"paused":false,"frames":0,"source":"ffmpeg",'
			. '"sinks":[{"name":"' . $sink . '","port":1}],"inserts":[],"controls":[],"last_error":null}';
		my $engine_bin = write_script("$dir/jawn-video", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
open(my $starts, '>>', $ENV{'VIDEO_TEST_STARTS'}) or POSIX::_exit(1);
print {$starts} "$$\n";
close $starts;
my $listener = IO::Socket::UNIX->new(
	Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
$SIG{'TERM'} = sub { close $listener; unlink $ENV{'VIDEO_TEST_SOCKET'}; POSIX::_exit(0); };
while (my $client = $listener->accept) {
	$client->autoflush(1);
	<$client>;
	print {$client} $ENV{'VIDEO_TEST_STATUS'} . "\n";
	close $client;
}
close $listener;
unlink $ENV{'VIDEO_TEST_SOCKET'};
POSIX::_exit(0);
ENGINE
		local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
		my $log = "$dir/supervisor.log";
		my $sup = start_supervisor(args => [], log => $log, status => $status);
		ok(wait_for(sub {
			my $got = read_status($status);
			return $got && $got->{'pid'};
		}, 10), "$sink: the zero-frame stand-in starts");

		if ($replaced) {
			my $got = wait_for(sub {
				my @pids = grep { /\A\d+\z/ } split /\n/, read_text("$dir/starts");
				return scalar(@pids) >= 2;
			}, 20);
			ok($got, "$sink: a live zero-frame run is replaced");
		}
		else {
			sleep 4;
			my @pids = grep { /\A\d+\z/ } split /\n/, read_text("$dir/starts");
			is(scalar(@pids), 1, "$sink: a file sink has no viewer and is left alone");
		}

		my $stopped = stop_supervisor($sup);
		is($stopped, 0, "$sink: the supervisor stops cleanly");
	}
}

# --- an engine running a replaced binary is replaced, not adopted -----------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	my $engine_bin    = "$dir/jawn-video";
	my $engine_script = "$dir/engine.pl";

	# The running engine executes a copy of perl under the name jawn-video, so
	# its /proc exe is a file this test can replace out from under it.
	copy(abs_path($^X), $engine_bin) or die "copy perl: $!";
	chmod 0755, $engine_bin or die "chmod $engine_bin: $!";
	write_engine_script($engine_script);
	local $ENV{VIDEO_TEST_SOCKET} = "$dir/video.sock";
	local $ENV{VIDEO_TEST_READY}  = "$dir/engine.ready";
	local $ENV{VIDEO_TEST_LOG}    = "$dir/engine.log";
	my $stale = start_engine_from($engine_bin, $engine_script);
	ok(wait_for(sub { -s "$dir/engine.ready" }, 5), 'the stand-in engine listens');

	# Replace the file it was launched from: /proc/<pid>/exe now reads
	# "(deleted)", exactly what a restaged engine looks like.
	unlink $engine_bin or die "unlink $engine_bin: $!";
	local $ENV{VIDEO_TEST_CHILD} = "$dir/child.pid";
	write_script($engine_bin, <<'ENGINE');
open(my $fh, '>', $ENV{'VIDEO_TEST_CHILD'}) or exit 9;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);

	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'} && !$got->{'adopted'};
		return $got;
	}, 15);
	ok($data, 'the supervisor replaces the stale engine instead of adopting it');

	my $reaped = wait_for(sub {
		return waitpid($stale, POSIX::WNOHANG()) == $stale ? 1 : 0;
	}, 15);
	ok($reaped, 'the engine running the replaced binary is stopped');
	$children[-1] = undef if @children && $children[-1] == $stale;

	ok(wait_for(sub { -s "$dir/child.pid" }, 10), 'and the staged binary is started');
	like(read_text($log), qr/runs a replaced binary/, 'the log says why');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly after replacing the engine');
}

# --- a stale engine that does not stop is adopt-polled, never joined ----------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	my $engine_bin    = "$dir/jawn-video";
	my $engine_script = "$dir/engine.pl";
	my $kids_file     = "$dir/kids.pid";

	# The stand-in engine: the parent forks two serving children that inherit
	# the listener, then closes its own copy and sleeps. Every process ignores
	# TERM. The supervisor stops ONE serving child (the socket owner it finds);
	# the other keeps answering the socket, and the killed child stays a
	# zombie — no SIGCHLD handler is installed anywhere, so nobody reaps it
	# and kill(0) still sees it — so stop_stale_engine faithfully reports 0,
	# "did not stop": the case the fix is for. A supervisor that spawned
	# anyway would start the staged binary beside a socket still answered.
	copy(abs_path($^X), $engine_bin) or die "copy perl: $!";
	chmod 0755, $engine_bin or die "chmod $engine_bin: $!";
	{
		open(my $fh, '>', $engine_script) or die "$engine_script: $!";
		print {$fh} <<'ENGINE';
use strict;
use warnings;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();
$SIG{'TERM'} = sub { };
my $listener = IO::Socket::UNIX->new(
    Local => $ENV{'VIDEO_TEST_SOCKET'}, Type => SOCK_STREAM, Listen => 5,
) or POSIX::_exit(1);
sub serve_forever {
    while (my $client = $listener->accept) {
        $client->autoflush(1);
        my $line = <$client>;
        print {$client} '{"ok":1,"running":false,"frames":0,"source":null,"sinks":[],"inserts":[],"controls":[],"last_error":null}' . "\n";
        close $client;
    }
}
my $first = fork();
POSIX::_exit(1) unless defined $first;
if ($first == 0) {
    my $sibling = fork();
    POSIX::_exit(1) unless defined $sibling;
    if ($sibling == 0) {
        open(my $sf, '>>', $ENV{'VIDEO_TEST_KIDS'}) or POSIX::_exit(1);
        print {$sf} "$$\n";
        close $sf;
        serve_forever();
        POSIX::_exit(0);
    }
    open(my $ff, '>>', $ENV{'VIDEO_TEST_KIDS'}) or POSIX::_exit(1);
    print {$ff} "$$\n";
    close $ff;
    serve_forever();
    POSIX::_exit(0);
}
close $listener;
open(my $ready, '>', $ENV{'VIDEO_TEST_READY'}) or POSIX::_exit(1);
print {$ready} "$$\n";
close $ready;
sleep 600;
POSIX::_exit(0);
ENGINE
		close $fh;
		chmod 0755, $engine_script or die "chmod $engine_script: $!";
	}
	local $ENV{VIDEO_TEST_SOCKET} = "$dir/video.sock";
	local $ENV{VIDEO_TEST_READY}  = "$dir/engine.ready";
	local $ENV{VIDEO_TEST_KIDS}   = $kids_file;
	my $stale = start_engine_from($engine_bin, $engine_script);
	ok(wait_for(sub { -s "$dir/engine.ready" }, 5), 'the unkillable stand-in engine is up');
	ok(wait_for(sub {
		my @kids = grep { /\A[0-9]+\z/ } split /\s+/, read_text($kids_file);
		return @kids >= 2 ? \@kids : 0;
	}, 5), 'and both serving children hold the socket');

	# Replace the file it was launched from, so the supervisor judges it stale
	# and tries to stop it — and fails, per stop_stale_engine above.
	unlink $engine_bin or die "unlink $engine_bin: $!";
	local $ENV{VIDEO_TEST_CHILD} = "$dir/child.pid";
	write_script($engine_bin, <<'ENGINE');
open(my $fh, '>', $ENV{'VIDEO_TEST_CHILD'}) or exit 9;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	local $ENV{JAWNOS_VIDEO_BINARY} = $engine_bin;
	my $log = "$dir/supervisor.log";
	my $sup = start_supervisor(args => [], log => $log, status => $status);

	# Stopping the owner takes the two graces (TERM, then KILL, neither of
	# which takes the socket away), so adoption lands a little later than in
	# the plain adopt test. The assertion that matters: adopted, with no
	# child pid, while the socket keeps answering.
	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'adopted'} && !defined $got->{'pid'};
		return $got;
	}, 25);
	ok($data, 'a stale engine that does not stop is adopt-polled instead of joined');

	sleep 2.5;
	ok(!-e "$dir/child.pid", 'and the staged binary was never started beside it');
	my $after = read_status($status);
	ok($after && $after->{'adopted'} && !defined $after->{'pid'},
		'still adopted, still no second engine, several polls on');
	my @kids = grep { /\A[0-9]+\z/ } split /\s+/, read_text($kids_file);
	ok((grep { kill(0, $_) } @kids) >= 1, 'and the socket is still served by the stand-in');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly while adopt-polling it');
	like(read_text($log), qr/did not stop; not starting a second one/,
		'and the log says why no second engine was started');

	# Cleanup: the serving children and their parent, none of which a TERM
	# can move. Kid pids are grandchildren of this test; kill them, then the
	# parent (this test's child), and reap the parent.
	for my $kid (@kids) {
		kill 'KILL', $kid if kill(0, $kid);
	}
	kill 'KILL', $stale if kill(0, $stale);
	waitpid($stale, 0);
	$children[-1] = undef if @children && defined $children[-1] && $children[-1] == $stale;
}

# --- a fresh machine builds the engine before the first spawn ----------------
{
	my ($dir, $home, $status) = sandbox();
	# Run the supervisor from a copied tree with no staged binary, so its
	# default binary path is one this test creates and cleans up. The copy has
	# no lib/ beside it, so the state-dir socket and the tree-relative binary
	# are the ones it uses.
	my $tree = "$dir/tree";
	make_path("$tree/perl");
	copy($video, "$tree/perl/Video.pl") or die "copy $video: $!";
	my $tree_video = "$tree/perl/Video.pl";
	my $built_bin  = "$tree/perl/video/jawn-video";
	my $build_log  = "$dir/build.log";

	# A stand-in for scripts/build_video.pl: it records the call, stages the
	# binary the supervisor named, and answers with a `built:` line.
	my $build = write_script("$dir/build_video.pl", <<'BUILD');
use File::Basename qw(dirname);
use File::Path qw(make_path);
my $bin = $ENV{'VIDEO_TEST_BIN'} or exit 8;
open(my $lf, '>', $ENV{'VIDEO_TEST_BUILD_LOG'}) or exit 9;
print {$lf} join(' ', @ARGV), "\n";
close $lf;
make_path(dirname($bin));
open(my $out, '>', $bin) or exit 9;
print {$out} "#!/bin/sh\nsleep 600\n";
close $out;
chmod 0755, $bin or exit 9;
print "built: $bin\n";
BUILD

	local $ENV{HOME}                 = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}  = "$home/.president/video.sock";
	local $ENV{JAWNOS_VIDEO_BUILD}   = $build;
	local $ENV{VIDEO_TEST_BIN}       = $built_bin;
	local $ENV{VIDEO_TEST_BUILD_LOG} = $build_log;
	delete local $ENV{JAWNOS_VIDEO_BINARY};
	delete local $ENV{VIDEO_TEST_CHILD};
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(
		args   => [],
		log    => $log,
		status => $status,
		script => $tree_video,
	);

	my $called = wait_for(sub {
		my $t = read_text($build_log);
		return $t =~ /--if-stale/ ? $t : 0;
	}, 10);
	ok($called, 'the supervisor runs the build script when no binary is staged');
	is($called, "--if-stale\n", 'and asks it for --if-stale');

	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got;
	}, 10);
	ok($data, 'then starts the binary the build script staged');
	ok(-x $built_bin, 'the staged binary is executable');
	ok($data->{'pid'} && kill(0, $data->{'pid'}), 'and the engine child is alive');
	is($data->{'last_error'}, undef, 'with no error recorded');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'a TERM stops the supervisor 0');
	ok(!kill(0, $data->{'pid'}), 'and the built engine child is reaped');
	ok(!-e $status, 'the status file is removed');
}

# --- an explicit binary never runs the tree's build script -------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	delete local $ENV{JAWNOS_VIDEO_BINARY};
	my $mark = "$dir/child.pid";
	my $engine = write_script("$dir/sleep-engine", <<'ENGINE');
open(my $fh, '>', $ENV{'VIDEO_TEST_CHILD'}) or exit 9;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE
	local $ENV{VIDEO_TEST_CHILD} = $mark;
	my $build_log = "$dir/build.log";
	my $build = write_script("$dir/build_video.pl", <<'BUILD');
open(my $lf, '>', $ENV{'VIDEO_TEST_BUILD_LOG'}) or exit 9;
print {$lf} "called\n";
close $lf;
print "fresh: $ENV{'VIDEO_TEST_BIN'}\n";
BUILD
	local $ENV{JAWNOS_VIDEO_BUILD}   = $build;
	local $ENV{VIDEO_TEST_BUILD_LOG} = $build_log;
	local $ENV{VIDEO_TEST_BIN}       = "$dir/should-not-build";
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(
		args   => [ '--binary', $engine ],
		log    => $log,
		status => $status,
	);
	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got;
	}, 10);
	ok($data, 'a supervisor with --binary starts its own engine');
	ok(wait_for(sub { -s $mark }, 5), 'the given binary ran');

	# Give the build path its chance; the flag must suppress it entirely.
	sleep 0.5;
	ok(!-e $build_log, '--binary never invokes the build script');
	ok(!-e $ENV{'VIDEO_TEST_BIN'}, 'and nothing was staged');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly');
	ok(!kill(0, $data->{'pid'}), 'with its child reaped');
}

done_testing;

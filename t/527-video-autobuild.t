# tests-for: perl/President.pl perl/Video.pl docs/AGENTS-restart.md AGENTS.md
# covers:    the video engine builds on a fresh machine: the President predicate
#            starts the supervisor when the source and cargo are present even
#            with no staged binary, the supervisor runs build_video.pl
#            --if-stale before its first spawn, and an explicit binary never
#            touches the tree's build script.

use strict;
use warnings;

use FindBin;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX ();
use Test::More;
use Time::HiRes qw(sleep time);

my $root  = abs_path("$FindBin::Bin/..");
my $video = "$root/perl/Video.pl";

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

sub write_script {
	my ($path, $body) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} "#!$^X\nuse strict;\nuse warnings;\n$body\n";
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

sub sandbox {
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	return ($dir, $home, "$home/.president/video.json");
}

sub start_supervisor {
	my (%opt) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open(my $log, '>>', $opt{'log'}) or POSIX::_exit(111);
		open(STDOUT, '>&', $log) or POSIX::_exit(111);
		open(STDERR, '>&', $log) or POSIX::_exit(111);
		exec $^X, $opt{'script'}, @{ $opt{'args'} || [] } or POSIX::_exit(127);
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

# --- the President predicate -------------------------------------------------

# President.pl boots the master, so the pure predicate is extracted and run on
# its own rather than required. It is the rule that lets a fresh machine start
# the supervisor with no staged binary.
my $president = read_text("$root/perl/President.pl");
my ($helper) = $president =~ /(sub video_supervisor_ready \{.*?\n\}\n)/s;
ok($helper, 'President.pl defines video_supervisor_ready');
my $ready = $helper ? eval "$helper; \\&video_supervisor_ready" : undef;
is($@, '', 'the predicate compiles on its own');
ok($ready, 'and can be called');

SKIP: {
	skip 'no predicate to exercise', 5 unless $ready;
	ok($ready->(1, 0, 0), 'a staged binary is enough');
	ok($ready->(0, 1, '/usr/bin/cargo'), 'source plus a Rust toolchain is buildable');
	ok(!$ready->(0, 1, 0), 'source without cargo is not');
	ok(!$ready->(0, 0, '/usr/bin/cargo'), 'cargo without source is not');
	ok(!$ready->(0, 0, 0), 'neither is not');
}

# --- the supervisor builds before its first spawn ----------------------------

{
	my ($dir, $home, $status) = sandbox();
	# A copied tree with no staged binary: its default binary path is the temp
	# tree, so the build answer is the only engine this test can touch.
	my $tree = "$dir/tree";
	make_path("$tree/perl");
	copy($video, "$tree/perl/Video.pl") or die "copy $video: $!";
	my $build_log = "$dir/build.log";
	my $build = write_script("$dir/build_video.pl", <<'BUILD');
open(my $lf, '>', $ENV{'VIDEO_TEST_BUILD_LOG'}) or exit 9;
print {$lf} join(' ', @ARGV), "\n";
close $lf;
print "fresh: $ENV{'VIDEO_TEST_BIN'}\n";
BUILD

	local $ENV{HOME}                 = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}  = "$home/.president/video.sock";
	local $ENV{JAWNOS_VIDEO_BUILD}   = $build;
	local $ENV{VIDEO_TEST_BUILD_LOG} = $build_log;
	local $ENV{VIDEO_TEST_BIN}       = "$tree/perl/video/jawn-video";
	delete local $ENV{JAWNOS_VIDEO_BINARY};
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(
		script => "$tree/perl/Video.pl",
		log    => $log,
	);
	my $called = wait_for(sub {
		my $t = read_text($build_log);
		return $t =~ /--if-stale/ ? $t : 0;
	}, 10);
	ok($called, 'the supervisor runs the build script with no binary staged');
	is($called, "--if-stale\n", 'and asks it for --if-stale');

	my $missing = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && defined $got->{'last_error'};
		return $got->{'last_error'} =~ /missing/ ? $got : 0;
	}, 10);
	ok($missing, 'a fresh answer with nothing staged leaves the engine missing');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly');
	# The supervisor's stdout is block-buffered through the test's file, so its
	# build sentence is readable only after it exits.
	like(read_text($log), qr/video supervisor: engine fresh:/,
		'and the log carries the build script answer');
}

# --- a timed-out build is killed with its whole group ------------------------
# A build script that starts a compiler-like grandchild and hangs: the timeout
# must kill both, or an orphaned cargo/rustc keeps the build-dir lock and the
# machine's memory (seen on the 1.8 GB aarch64 board). The audio supervisor
# kills the build's process group; the video one used to kill only its pid.
{
	my ($dir, $home, $status) = sandbox();
	my $tree = "$dir/tree";
	make_path("$tree/perl");
	copy($video, "$tree/perl/Video.pl") or die "copy $video: $!";
	my $grand = "$dir/grandchild.pid";
	my $build = write_script("$dir/build_video.pl", <<'BUILD');
my $pid = fork();
if (!defined $pid) { exit 9 }
if (!$pid) {
	open(my $fh, '>', $ENV{'VIDEO_TEST_GRANDCHILD'}) or exit 9;
	print {$fh} "$$\n";
	close $fh;
	sleep 600;
	exit 0;
}
sleep 600;
BUILD

	local $ENV{HOME}                       = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}        = "$home/.president/video.sock";
	local $ENV{JAWNOS_VIDEO_BUILD}         = $build;
	local $ENV{VIDEO_TEST_GRANDCHILD}      = $grand;
	local $ENV{JAWNOS_VIDEO_BUILD_TIMEOUT} = 1;
	delete local $ENV{JAWNOS_VIDEO_BINARY};
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(
		script => "$tree/perl/Video.pl",
		log    => $log,
	);
	my $gpid = wait_for(sub {
		my $t = read_text($grand);
		return $t =~ /(\d+)/ ? $1 : 0;
	}, 10);
	ok($gpid, 'the build spawns its grandchild');
	ok(wait_for(sub { !kill(0, $gpid) }, 15),
		'the timed-out build kills its grandchild: the group kill, not a pid kill');
	kill 'KILL', $gpid if $gpid && kill(0, $gpid);

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly');
	like(read_text($log),
		qr/the engine build timed out after 1s; killed build \d+ and its group/,
		'and the log names the group kill');
}

# --- an environment binary never runs the tree's build script ----------------

{
	my ($dir, $home, $status) = sandbox();
	my $mark   = "$dir/child.pid";
	my $engine = write_script("$dir/sleep-engine", <<'ENGINE');
open(my $fh, '>', $ENV{'VIDEO_TEST_CHILD'}) or exit 9;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE
	my $build_log = "$dir/build.log";
	my $build = write_script("$dir/build_video.pl", <<'BUILD');
open(my $lf, '>', $ENV{'VIDEO_TEST_BUILD_LOG'}) or exit 9;
print {$lf} "called\n";
close $lf;
print "fresh: $ENV{'VIDEO_TEST_BIN'}\n";
BUILD

	local $ENV{HOME}                 = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET}  = "$dir/video.sock";
	local $ENV{JAWNOS_VIDEO_BUILD}   = $build;
	local $ENV{JAWNOS_VIDEO_BINARY}  = $engine;
	local $ENV{VIDEO_TEST_BUILD_LOG} = $build_log;
	local $ENV{VIDEO_TEST_BIN}       = "$dir/should-not-build";
	local $ENV{VIDEO_TEST_CHILD}     = $mark;
	my $log = "$dir/supervisor.log";

	my $sup = start_supervisor(script => $video, log => $log);
	my $data = wait_for(sub {
		my $got = read_status($status);
		return 0 unless $got && $got->{'pid'};
		return $got;
	}, 10);
	ok($data, 'JAWNOS_VIDEO_BINARY starts the given engine');
	ok(wait_for(sub { -s $mark }, 5), 'the given binary ran');

	sleep 0.5;
	ok(!-e $build_log, 'the environment binary never invokes the build script');
	ok(!-e $ENV{'VIDEO_TEST_BIN'}, 'and nothing was staged');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly');
	ok(!kill(0, $data->{'pid'}), 'with its child reaped');
}

done_testing;

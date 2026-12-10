# tests-for: perl/Audio.pl lib/JawnOS/Audio/SystemMix.pm
# covers:    adopting or replacing an engine already on the socket: a live
#            engine is adopted (no child, no second engine, --check 0) and a
#            mismatched one is flagged but still adopted, a stale socket file is
#            removed and an engine started, an adopted engine that stops
#            answering is taken over, and an engine this supervisor did not
#            start is asked to quit first, TERM'd when it ignores the quit, or
#            left alone when it cannot be identified.

use strict;
use warnings;

use FindBin;
use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX ();
use Socket qw(SOCK_STREAM);
use Test::More;
use Time::HiRes qw(sleep time);

# A supervisor test models an interface with a fake pactl on a machine that
# may have a real sound card: the card-mixer hold must never touch it.
local $ENV{JAWNOS_AUDIO_SKIP_CARD_MIXER} = 1;
# And no card list, so the no-choice fallback's number is the compiled one on
# every machine rather than whichever card the test box happens to have.
local $ENV{JAWNOS_ASOUND_DIR} = tempdir(CLEANUP => 1);
# A part runs in its own process: drop any inherited state-dir
# override so the fallback plan path is the one this part names.
delete $ENV{XDG_STATE_HOME};

# FindBin, not RepoSource or Probe: the pre-push guard compiles a new test in a
# scratch directory, so every path here comes from this file or a tempdir.
my $root  = abs_path("$FindBin::Bin/..");
my $audio = "$root/perl/Audio.pl";

# Every process this file starts, so a failed assertion cannot leave a
# supervisor or an engine behind.
my @children;
END {
	# Killing a leftover child sets `$?` to its signal; keep that from becoming
	# this file's exit status after Test::More has already passed.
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

sub wait_status {
	my ($path, $timeout) = @_;
	return wait_for(sub { read_status($path) }, $timeout);
}

sub write_script {
	my ($path, $body) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} "#!/usr/bin/env perl\nuse strict;\nuse warnings;\n$body\n";
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

# A script whose shebang is this Perl, so a test can run it with a PATH that
# names no `perl` at all (the no-sound-server case).
sub write_absolute_script {
	my ($path, $body) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} "#!$^X\nuse strict;\nuse warnings;\n$body\n";
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

sub start_supervisor {
	my (%opt) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open(my $log, '>>', $opt{'log'}) or POSIX::_exit(111);
		open(STDOUT, '>&', $log) or POSIX::_exit(111);
		open(STDERR, '>&', $log) or POSIX::_exit(111);
		exec $^X, $audio, @{ $opt{'args'} || [] } or POSIX::_exit(127);
	}
	push @children, $pid;
	return $pid;
}

# TERM, wait, and report the exit code; a supervisor that does not go is KILLed
# rather than left running.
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
	my $pid = IPC::Open3::open3(my $in, my $out, $err, $^X, $audio, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# A stand-in for the real engine: it binds the control socket and answers each
# command with an ok object, so the supervisor's status probe sees a live
# engine. `backend`/`device` shape the configuration it reports, which is what
# the supervisor compares with its own flags. Like the engine it exits on quit
# and unlinks its socket; a KILL from the test leaves the socket file behind,
# which is the stale case.
sub start_fake_engine {
	my ($path, $ready, %opt) = @_;
	my $backend = defined $opt{'backend'} ? $opt{'backend'} : 'null';
	my $device  = defined $opt{'device'}  ? $opt{'device'}  : 'hw:1,0';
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
			my $cmd = '';
			if (defined $line) {
				my $obj = eval { JSON::PP->new->decode($line) };
				$cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
			}
			if ($cmd eq 'quit') {
				print {$client} qq({"ok":true}\n);
				close $client;
				last;
			}
			# A partial status line, held open: the probe must time out on it
			# rather than wait forever for the rest of the line.
			if ($opt{'partial'}) {
				print {$client} qq({"ok":true,"take":0);
				sleep 30;
				close $client;
				next;
			}
			# `pid` opts into the modern status spelling, in which the engine
			# names itself; without it the reply is the old engine's.
			my $pid_part = $opt{'pid'} ? qq(,"pid":$$) : '';
			print {$client} qq({"ok":true,"take":0,"state":"idle","backend":"$backend","device":"$device"$pid_part}\n);
			close $client;
		}
		close $listener;
		unlink $path;
		POSIX::_exit(0);
	}
	push @children, $pid;
	return $pid;
}

sub reap_child {
	my ($pid) = @_;
	return 0 unless defined $pid;
	return waitpid($pid, POSIX::WNOHANG()) == $pid ? 1 : 0;
}

# The block one saved plan is spawned with, and what the status reports, from a
# child that only logs its argv. Flags pin the backend so the fallback probe
# never runs and the answer does not depend on whether this box has a sound
# server.
sub block_for_plan {
	my ($plan_json, %opt) = @_;
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	delete local $ENV{JAWNOS_AUDIO_PERIOD};
	delete local $ENV{JAWNOS_AUDIO_BUFFER};
	$ENV{JAWNOS_AUDIO_PERIOD} = $opt{'period'} if defined $opt{'period'};
	$ENV{JAWNOS_AUDIO_BUFFER} = $opt{'buffer'} if defined $opt{'buffer'};
	my $plan = "$dir/audio-plan.json";
	if (defined $plan_json) {
		open(my $pfh, '>', $plan) or die "plan: $!";
		print {$pfh} $plan_json;
		close $pfh;
	}
	# Point at the path either way: an absent file is the "no saved plan" case.
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;
	my $args_log = "$dir/args.log";
	local $ENV{AUDIO_TEST_ARGS} = $args_log;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/block-engine", <<'ENGINE');
open(my $log, '>>', $ENV{'AUDIO_TEST_ARGS'}) or exit 1;
print {$log} join(' ', @ARGV), "\n";
close $log;
sleep 600;
ENGINE
	my $sup = start_supervisor(
		args => [ '--socket', "$dir/audio.sock", '--backend', $opt{'backend'} // 'null',
			'--device', 'hw:9,9' ],
		log  => "$dir/supervisor.log",
	);
	my $args = wait_for( sub { -s $args_log ? read_text($args_log) : 0 }, 10 );
	my $status = wait_for(sub {
		my $got = read_status("$home/.president/audio.json");
		return 0 unless $got;
		return $got->{'pid'} ? $got : 0;
	}, 10);
	stop_supervisor($sup);
	return ( $args // '', $status );
}

# --- a live engine already on the socket is adopted, not duplicated ----------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $sockpath = "$dir/adopt.sock";
	my $fake = start_fake_engine($sockpath, "$dir/fake.ready");
	ok(wait_for(sub { -s "$dir/fake.ready" }, 5), 'the fake engine is listening');

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', $sockpath],
	);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && $data->{'adopted'};
		return $data;
	}, 10);
	ok($s, 'the supervisor adopts the engine already on the socket');
	ok(!defined $s->{'pid'}, 'an adopted engine puts no child pid in the status file') if $s;
	is($s->{'socket'}, $sockpath, 'the adopted status names the socket') if $s;
	ok($s->{'adopted_since'}, 'the adopted status says when adoption began') if $s;
	ok(!$s->{'adopted_mismatch'}, 'a matching backend and device are not flagged') if $s;
	ok(!defined $s->{'adopted_note'}, 'a matching engine carries no mismatch note') if $s;

	my ($check_code, undef, $check_err) = run_cli('--check');
	is($check_code, 0, '--check is 0 while an adopted engine answers') or diag($check_err);

	my ($status_code, $status_out) = run_cli('--status');
	is($status_code, 0, '--status exits 0 for an adopted engine');
	my $printed = eval { JSON::PP->new->decode($status_out) };
	ok(ref $printed eq 'HASH' && $printed->{'adopted'}, '--status prints adopted: true');

	# Longer than one poll: an adopted engine must suppress the spawn entirely.
	sleep 2;
	ok(!-e $mark, 'the supervisor did not run the engine binary while adopted');

	my $code = stop_supervisor($sup);
	is($code, 0, 'SIGTERM stops an adopting supervisor 0');
	ok(!-e $status, 'the status file is gone after the clean stop');
	ok(wait_for(sub { reap_child($fake) }, 10), 'the adopted engine was asked to quit');
}

# --- an adopted engine configured differently is flagged, not refused -------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	# If the supervisor refused the mismatch and spawned this, the mark would
	# appear; the test asserts it never does.
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $sockpath = "$dir/mismatch.sock";
	my $fake = start_fake_engine($sockpath, "$dir/fake.ready",
		backend => 'alsa', device => 'hw:7,0');
	ok(wait_for(sub { -s "$dir/fake.ready" }, 5), 'the mismatched fake engine is listening');

	my $status = "$home/.president/audio.json";
	my $log    = "$dir/supervisor.log";
	my $sup = start_supervisor(
		log  => $log,
		args => ['--backend', 'null', '--device', 'hw:1,0', '--socket', $sockpath],
	);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && $data->{'adopted'};
		return $data;
	}, 10);
	ok($s, 'a mismatched engine is still adopted: the engine holds the card');
	ok($s->{'adopted_mismatch'}, 'the status file flags the mismatch') if $s;
	like($s->{'adopted_note'}, qr/backend alsa on device hw:7,0/,
		'the note names the engine that was adopted') if $s;
	like($s->{'adopted_note'}, qr/backend null on device hw:1,0/,
		'and the configuration this supervisor expects') if $s;
	ok(!defined $s->{'pid'}, 'a mismatched adoption still puts no child pid in the status file') if $s;

	# Longer than one poll: a mismatch must not turn into a spawn.
	sleep 2;
	ok(!-e $mark, 'the supervisor did not start its own engine on a mismatch');

	my ($check_code) = run_cli('--check');
	is($check_code, 0, '--check is 0 for the mismatched engine it adopted');

	my $code = stop_supervisor($sup);
	is($code, 0, 'SIGTERM stops the mismatched-adoption supervisor 0');
	ok(!-e $status, 'the status file is gone after the clean stop');
	ok(wait_for(sub { reap_child($fake) }, 10), 'the mismatched engine was asked to quit');

	# Read the log after the exit: stdout to a file is buffered until then.
	my $text = read_text($log);
	my @said = grep { /adopting the engine already serving/ } split /\n/, $text;
	is(scalar @said, 1, 'the mismatch is one sentence at startup, not a trace');
	like($said[0], qr/hw:7,0/, 'and the sentence names the engine device') if @said;
	like($said[0], qr/hw:1,0/, 'and the configured device') if @said;
}

# --- when the adopted engine stops answering, the supervisor takes over ------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $sockpath = "$dir/takeover.sock";
	my $fake = start_fake_engine($sockpath, "$dir/fake.ready",
		backend => 'alsa', device => 'hw:7,0');
	ok(wait_for(sub { -s "$dir/fake.ready" }, 5), 'the fake engine is listening');

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', $sockpath],
	);

	my $adopted = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && $data->{'adopted'};
		return $data;
	}, 10);
	ok($adopted, 'the supervisor adopts the fake engine first');
	ok($adopted->{'adopted_mismatch'}, 'the fake engine differs from the flags') if $adopted;

	kill 'KILL', $fake;
	waitpid($fake, 0);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'} && -s $mark;
		return $data;
	}, 15);
	ok($s, 'the supervisor starts its own engine after the adopted one dies');
	ok(!$s->{'adopted'}, 'the status file no longer says adopted') if $s;
	ok(!$s->{'adopted_mismatch'}, 'taking over its own engine clears the mismatch flag') if $s;
	ok(!defined $s->{'adopted_note'}, 'and clears the mismatch note') if $s;
	my $engine_pid = read_text($mark);
	$engine_pid =~ s/\s+//g;
	push @children, 0 + $engine_pid if length $engine_pid;
	is($s->{'pid'}, 0 + $engine_pid, 'and names the child it started') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the taking-over supervisor stops cleanly');
	ok(!-e $status, 'and removes the status file');
	ok(!kill(0, 0 + $engine_pid), 'the engine it started goes with it');
}

# --- a stale socket file is removed and an engine is started -----------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $sockpath = "$dir/stale.sock";
	my $orphan = IO::Socket::UNIX->new(
		Local  => $sockpath,
		Type   => SOCK_STREAM,
		Listen => 5,
	) or die "cannot make a stale socket: $!";
	close $orphan;
	ok(-S $sockpath, 'the test left a socket file with no listener');

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', $sockpath],
	);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'} && -s $mark;
		return $data;
	}, 10);
	ok($s, 'a stale socket does not stop the supervisor from starting an engine');
	ok(!$s->{'adopted'}, 'nothing was adopted from a socket that does not answer') if $s;
	ok(wait_for(sub { !-S $sockpath }, 5), 'the stale socket file was removed');

	my $engine_pid = read_text($mark);
	$engine_pid =~ s/\s+//g;
	push @children, 0 + $engine_pid if length $engine_pid;
	is($s->{'pid'}, 0 + $engine_pid, 'the status file names the engine it started') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor over a stale socket stops cleanly');
	ok(!-e $status, 'and removes the status file');
	ok(!kill(0, 0 + $engine_pid), 'its engine child is gone with it');
}

# --- an adopted engine lets go of a sink nobody captures ---------------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	# The switch is off. The sink below is a crash remnant: a supervisor died
	# between loading it and removing it, so nothing in this process remembers
	# it. The adopted engine reports idle, so the sink must go.
	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":0,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]},'
		. '"backend":"null","device":"null"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	open(my $state, '>', "$dir/audio-system-mix.json") or die "state: $!";
	print {$state} '{"sink":"jawn_system","source":"jawn_system.monitor",'
		. '"previous_default":"alsa_output.real","module_id":"42"}';
	close $state;

	my $sinks     = "$dir/sinks";
	my $default   = "$dir/default";
	my $pactl_log = "$dir/pactl.log";
	open(my $sfh, '>', $sinks) or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	print {$sfh} "42\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', $default) or die "default: $!";
	print {$dfh} "jawn_system\n";
	close $dfh;
	open(my $lfh, '>', $pactl_log) or die "log: $!";
	close $lfh;
	write_script("$dir/bin/pactl", <<'PACTL');
my $dir = $ENV{'FAKE_PACTL_DIR'} or exit 9;
open(my $log, '>>', "$dir/pactl.log") or exit 9;
print {$log} join(' ', @ARGV), "\n";
close $log;
sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}
my $cmd = $ARGV[0] // '';
my $all = join(' ', @ARGV);
if ($cmd eq 'info') { print "Server Name: PulseAudio (on PipeWire)\n"; exit 0; }
if ($all eq 'list short sinks') { print slurp("$dir/sinks"); exit 0; }
if ($cmd eq 'get-default-sink') { print slurp("$dir/default"); exit 0; }
if ($cmd eq 'set-default-sink') {
	open(my $fh, '>', "$dir/default") or exit 9;
	print {$fh} $ARGV[1], "\n"; close $fh; exit 0;
}
if ($cmd eq 'unload-module') {
	open(my $fh, '>', "$dir/sinks") or exit 9;
	print {$fh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $fh; exit 0;
}
exit 0;
PACTL
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $ENV{FAKE_PACTL_DIR} = $dir;
	local $ENV{JAWNOS_WIREPLUMBER_DIR} = "$dir/wireplumber";

	my $fake = start_fake_engine("$dir/audio.sock", "$dir/fake.ready",
		backend => 'null', device => 'null');
	ok(wait_for(sub { -s "$dir/fake.ready" }, 5), 'the leftover-sink engine is listening');

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $healed = wait_for(sub {
		return read_text($default) eq "alsa_output.real\n"
			&& read_text($pactl_log) =~ /unload-module 42/
			&& !-e "$dir/audio-system-mix.json";
	}, 10);
	ok($healed, 'an adopted engine removes a sink left by a crashed supervisor')
		or diag('default: ' . read_text($default) . ' log: ' . read_text($pactl_log));
	is(read_text($default), "alsa_output.real\n",
		'and the machine\'s own output is the default again');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the adopted supervisor stops cleanly');
	ok(wait_for(sub { reap_child($fake) }, 10), 'and asks the adopted engine to quit');
}

# --- an engine this supervisor did not start is asked to quit first ----------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	delete $ENV{AUDIO_TEST_ORPHAN};
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/orphan-engine", <<'ENGINE');
my $mark = $ENV{'AUDIO_TEST_ENGINE_MARK'} || '';
open(my $fh, '>>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
my %arg;
for (my $i = 0; $i < @ARGV; $i++) {
	$arg{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] =~ /^--/;
}
unlink $arg{'--socket'} if defined $arg{'--socket'} && -e $arg{'--socket'};
my $listener = IO::Socket::UNIX->new(
	Local => $arg{'--socket'}, Type => SOCK_STREAM, Listen => 5,
) or exit 1;
my $orphan = $ENV{'AUDIO_TEST_ORPHAN'} ? 1 : 0;
my $ignore = $ENV{'AUDIO_TEST_IGNORE_QUIT'} ? 1 : 0;
while (my $client = $listener->accept) {
	$client->autoflush(1);
	my $line = <$client>;
	my $obj = eval { JSON::PP->new->decode($line) };
	my $cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
	if ($cmd eq 'quit') {
		print {$client} "{\"ok\":true}\n";
		close $client;
		next if $ignore;    # the request arrived; this engine just will not go
		last;
	}
	next if $orphan;    # no status answer: adoption cannot see it
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"null\",\"device\":\"hw:1,0\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE

	my $sockpath = "$dir/orphan.sock";
	my $orphan = fork();
	die "fork: $!" unless defined $orphan;
	if (!$orphan) {
		$ENV{'AUDIO_TEST_ORPHAN'} = 1;
		exec $^X, $ENV{'JAWNOS_AUDIO_BINARY'}, '--serve', '--socket', $sockpath
			or POSIX::_exit(127);
	}
	push @children, $orphan;
	ok(wait_for(sub { -S $sockpath }, 5), 'the orphan engine is serving the socket');

	my $status = "$home/.president/audio.json";
	my $log    = "$dir/supervisor.log";
	my $sup = start_supervisor(
		log  => $log,
		args => ['--backend', 'null', '--device', 'hw:1,0', '--socket', $sockpath],
	);

	ok(wait_for(sub { reap_child($orphan) }, 10),
		'the supervisor asked the orphan engine to quit before spawning')
		or diag('log: ' . read_text($log));
	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'};
		return $data;
	}, 10);
	ok($s, 'and only then started its own engine') or diag('status: ' . read_text($status));
	my $started = $s ? $s->{'pid'} : undef;
	# The status file is written as soon as fork returns; the engine records
	# its own pid a moment later. Wait for the two to name the same process
	# rather than reading that mark when it may still hold only the orphan.
	my $matched = $started && wait_for(sub {
		my @pids = grep { /\A[0-9]+\z/ } split /\n/, read_text($mark);
		return scalar( grep { $_ == $started } @pids );
	}, 5);
	ok($matched, 'the child in the status file is the engine that ran')
		or diag('status pid: ' . ($started // '(none)') . ' mark: ' . read_text($mark));
	push @children, $started if $started;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the orphan-clearing supervisor stops cleanly');
	my $text = read_text($log);
	like($text,
		qr/found engine \Q$orphan\E already serving \Q$sockpath\E but not as my child; asking it to quit/,
		'and logs the engine it found');
	like($text, qr/engine \Q$orphan\E quit/, 'and that the orphan left');
}

# --- an engine that ignores the quit gets TERM, and the spawn follows --------
# The failure this covers: ./jawn's boot wipe deleted audio.sock while an engine
# from the previous boot still held the listening end, so the quit request could
# never arrive. The supervisor used to wait, refuse, and leave the machine with
# an engine it could not reach and no supervisor of its own.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/stubborn-engine", <<'ENGINE');
my $mark = $ENV{'AUDIO_TEST_ENGINE_MARK'} || '';
open(my $fh, '>>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
my %arg;
for (my $i = 0; $i < @ARGV; $i++) {
	$arg{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] =~ /^--/;
}
unlink $arg{'--socket'} if defined $arg{'--socket'} && -e $arg{'--socket'};
my $listener = IO::Socket::UNIX->new(
	Local => $arg{'--socket'}, Type => SOCK_STREAM, Listen => 5,
) or exit 1;
my $orphan = $ENV{'AUDIO_TEST_ORPHAN'} ? 1 : 0;
while (my $client = $listener->accept) {
	$client->autoflush(1);
	my $line = <$client>;
	my $obj = eval { JSON::PP->new->decode($line) };
	my $cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
	if ($cmd eq 'quit') {
		print {$client} "{\"ok\":true}\n";
		close $client;
		next;    # the quit arrived; this engine simply does not take it
	}
	next if $orphan;    # no status answer: adoption cannot see it
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"null\",\"device\":\"hw:1,0\"}\n";
	close $client;
}
close $listener;
ENGINE

	my $sockpath = "$dir/stubborn.sock";
	my $orphan = fork();
	die "fork: $!" unless defined $orphan;
	if (!$orphan) {
		$ENV{'AUDIO_TEST_ORPHAN'} = 1;
		exec $^X, $ENV{'JAWNOS_AUDIO_BINARY'}, '--serve', '--socket', $sockpath
			or POSIX::_exit(127);
	}
	push @children, $orphan;
	ok(wait_for(sub { -S $sockpath }, 5), 'the stubborn engine holds the socket');

	# The boot wipe: the file goes, the listening end does not.
	unlink $sockpath;
	ok(!-S $sockpath, 'the socket file is wiped with the engine still running');

	my $status = "$home/.president/audio.json";
	my $log    = "$dir/supervisor.log";
	my $sup = start_supervisor(
		log  => $log,
		args => ['--backend', 'null', '--device', 'hw:1,0', '--socket', $sockpath],
	);

	ok(wait_for(sub { reap_child($orphan) }, 25),
		'an engine the socket cannot reach is sent TERM and leaves')
		or diag('log: ' . read_text($log));
	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'};
		return $data;
	}, 15);
	ok($s, 'and the supervisor then starts its own engine')
		or diag('status: ' . read_text($status) . ' log: ' . read_text($log));
	my $started = $s ? $s->{'pid'} : undef;
	ok($started && wait_for(sub {
		my @pids = grep { /\A[0-9]+\z/ } split /\n/, read_text($mark);
		return scalar( grep { $_ == $started } @pids );
	}, 5), 'the child in the status file is the engine that ran')
		or diag('status pid: ' . ($started // '(none)') . ' mark: ' . read_text($mark));
	push @children, $started if $started;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor that took the ladder stops cleanly');
	my $text = read_text($log);
	like($text, qr/engine \Q$orphan\E did not quit over the socket; sending it TERM/,
		'and the log shows the ladder, not a refusal');
	like($text, qr/engine \Q$orphan\E is gone/, 'with the engine gone');
	unlike($text, qr/not starting a second one/, 'and no refusal to spawn');
}

# --- an adopted engine running a replaced binary is quit, not adopted --------
# The fake names its own pid in status. Its /proc/<pid>/exe is this test's
# Perl, never the staged script the supervisor would spawn, so the inode
# comparison reads it as a restaged engine: the supervisor must ask it to
# quit and start the staged binary instead of adopting the replaced image.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $sockpath = "$dir/replaced.sock";
	my $fake = start_fake_engine($sockpath, "$dir/fake.ready", pid => 1);
	ok(wait_for(sub { -s "$dir/fake.ready" }, 5), 'the replaced fake engine is listening');
	is(read_text("$dir/fake.ready"), "$fake\n", 'and names the pid its status will report');

	my $status = "$home/.president/audio.json";
	my $log    = "$dir/supervisor.log";
	my $sup = start_supervisor(
		log  => $log,
		args => ['--backend', 'null', '--device', 'hw:1,0', '--socket', $sockpath],
	);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'} && -s $mark;
		return $data;
	}, 15);
	ok($s, 'a replaced-binary engine is not adopted: the supervisor starts its own')
		or diag('status: ' . read_text($status) . ' log: ' . read_text($log));
	ok($s && !$s->{'adopted'}, 'and the status file does not say adopted') if $s;
	ok(wait_for(sub { reap_child($fake) }, 10),
		'the replaced engine was asked to quit') or diag('log: ' . read_text($log));

	my $engine_pid = read_text($mark);
	$engine_pid =~ s/\s+//g;
	push @children, 0 + $engine_pid if length $engine_pid;
	is($s->{'pid'}, 0 + $engine_pid, 'the status file names the staged engine it started') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the replaced-engine supervisor stops cleanly');
	ok(!-e $status, 'and removes the status file');
	ok($engine_pid && !kill(0, 0 + $engine_pid), 'its staged child is gone with it');

	my $text = read_text($log);
	like($text, qr/runs a replaced binary/,
		'and the log says the engine ran a replaced binary');
	like($text, qr/asking it to quit and starting the staged one/,
		'and that it was quit for the staged one');
	unlike($text, qr/adopting the engine already serving/,
		'and never adopted the replaced engine');
}

# --- a partial-line status answer times out instead of hanging the probe -----
# The fake sends half a status line and holds the connection open. The old
# one-can_read-then-readline probe waited for the rest of that line for
# ever; the bounded read must fail the probe, clear the way and spawn.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $sockpath = "$dir/partial.sock";
	my $fake = start_fake_engine($sockpath, "$dir/fake.ready", partial => 1);
	ok(wait_for(sub { -s "$dir/fake.ready" }, 5), 'the partial-line fake engine is listening');

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', $sockpath],
	);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'} && -s $mark;
		return $data;
	}, 15);
	ok($s, 'a partial-line answer fails the probe and the supervisor starts its own')
		or diag('status: ' . read_text($status) . ' log: ' . read_text("$dir/supervisor.log"));
	ok($s && !$s->{'adopted'}, 'and nothing was adopted from the partial answer') if $s;

	my $engine_pid = read_text($mark);
	$engine_pid =~ s/\s+//g;
	push @children, 0 + $engine_pid if length $engine_pid;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the partial-line supervisor stops cleanly');
	ok($engine_pid && !kill(0, 0 + $engine_pid), 'its engine child is gone with it');

	kill 'KILL', $fake;
	waitpid($fake, 0);
}

# --- a process this supervisor cannot identify is left alone -----------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_PLAN};
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/engine", <<'ENGINE');
my $mark = $ENV{'AUDIO_TEST_ENGINE_MARK'} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	# Same flags, same socket, but a different binary path: not this engine.
	my $sockpath = "$dir/decoy.sock";
	my $decoy_script = write_absolute_script("$dir/decoy", "sleep 600;\n");
	my $decoy = fork();
	die "fork: $!" unless defined $decoy;
	if (!$decoy) {
		exec $^X, $decoy_script, '--serve', '--socket', $sockpath or POSIX::_exit(127);
	}
	push @children, $decoy;
	sleep 0.2;

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--device', 'hw:1,0', '--socket', $sockpath],
	);
	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && defined $data->{'pid'};
		return -s $mark ? $data : 0;
	}, 10);
	ok($s, 'a process this supervisor cannot identify does not block its spawn')
		or diag('status: ' . read_text($status) . ' log: ' . read_text("$dir/supervisor.log"));
	ok(kill(0, $decoy), 'and that process is still alive: it was never signalled');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the decoy supervisor stops cleanly');
	kill 'KILL', $decoy;
	waitpid($decoy, 0);
}


done_testing();

# tests-for: perl/Audio.pl lib/JawnOS/Audio/SystemMix.pm
# covers:    the supervisor's core run and stop: a crashing engine is restarted
#            on a growing backoff with the count and last exit in the status
#            file, a crash keeps the mix across the restart it is about to make,
#            a live engine makes --check 0 and --status name it before a clean
#            stop, a second supervisor refuses the lock without touching the
#            first, a missing binary is reported once while the supervisor keeps
#            waiting, and the saved-plan path, machine name, environment
#            defaults, host/state-dir defaults and the picker's device/backend
#            reach the status file and the engine.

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
ok(-f $audio, 'perl/Audio.pl is in the tree');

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
			print {$client} qq({"ok":true,"take":0,"state":"idle","backend":"$backend","device":"$device"}\n);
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

# --- a crashing engine is restarted on a growing backoff ----------------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{AUDIO_TEST_ENGINE_MARK} = "$dir/engine.pid";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/crashing-engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
exit 3;
ENGINE

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => [
			'--backend', 'null',
			'--device',  'hw:0,0',
			'--socket',  "$dir/audio.sock",
			'--period',  '64',
			'--buffer',  '256',
		],
	);

	my (%backoff_at, $final);
	my $seen = wait_for(sub {
		my $s = read_status($status);
		return 0 unless $s;
		my $n = defined $s->{'restarts'} ? $s->{'restarts'} : 0;
		$backoff_at{$n} = $s->{'backoff'} if $n >= 1;
		return 0 unless $n >= 2;
		$final = $s;
		return 1;
	}, 15);

	ok($seen, 'the supervisor restarted the crashing engine at least twice');
	cmp_ok($final->{'restarts'}, '>=', 2, 'the status file records the restart count')
		if $final;
	is($final->{'last_exit'}, 'exit 3', 'the status file records how the engine left')
		if $final;
	is($backoff_at{1}, 1, 'the first restart waits one second');
	is($backoff_at{2}, 2, 'the second restart waits two seconds');
	cmp_ok($backoff_at{2}, '>', $backoff_at{1}, 'the backoff grows');

	my $code = stop_supervisor($sup);
	is($code, 0, 'SIGTERM exits the crash-looping supervisor 0');
	ok(!-e $status, 'and removes the status file');
}

# --- a crash keeps the mix across the restart it is about to make -----------
#
# A crash is retried on the first rung (a second), so taking the sink away and
# putting it back only moves the person's streams onto the card and back - and
# on a card with a WirePlumber rule the rebuilt output is at the unity the
# engine held it at, which is heard. The sink is kept for that restart; a
# second crash, with a longer backoff, hands the machine back.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;

	my $sinks     = "$dir/sinks";
	my $default   = "$dir/default";
	my $pactl_log = "$dir/pactl.log";
	open(my $sfh, '>', $sinks) or die "sinks: $!";
	print {$sfh} "0\talsa_output.card1\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', $default) or die "default: $!";
	print {$dfh} "alsa_output.card1\n";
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
	if ($all eq '-f json list sinks') {
		print '[{"index":0,"name":"alsa_output.card1","properties":{';
		print '"alsa.card":"1","api.alsa.pcm.stream":"playback","node.name":"alsa_output.card1"}}]';
		exit 0;
	}
	if ($all eq '-f json list sources') {
		print '[{"index":0,"name":"alsa_input.card1","properties":{';
		print '"alsa.card":"1","api.alsa.pcm.stream":"capture","node.name":"alsa_input.card1"}}]';
		exit 0;
	}
	if ($all eq 'list short sinks') { print slurp("$dir/sinks"); exit 0; }
	if ($cmd eq 'get-default-sink') { print slurp("$dir/default"); exit 0; }
	if ($cmd eq 'get-sink-volume') { print "Volume: mono: 65536 / 100% / 0 dB\n"; exit 0; }
	if ($cmd eq 'get-sink-mute') { print "Mute: no\n"; exit 0; }
	if ($cmd eq 'set-default-sink') {
		open(my $fh, '>', "$dir/default") or exit 9;
		print {$fh} $ARGV[1], "\n"; close $fh; exit 0;
	}
	if ($cmd eq 'load-module') {
		open(my $fh, '>>', "$dir/sinks") or exit 9;
		print {$fh} "1\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
		close $fh; print "42\n"; exit 0;
	}
	if ($cmd eq 'unload-module') {
		open(my $fh, '>', "$dir/sinks") or exit 9;
		print {$fh} "0\talsa_output.card1\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
		close $fh; exit 0;
	}
	exit 0;
PACTL
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $ENV{FAKE_PACTL_DIR} = $dir;
	local $ENV{JAWNOS_WIREPLUMBER_DIR} = "$dir/wireplumber";
	local $ENV{JAWNOS_SYSTEMCTL} = write_script("$dir/bin/systemctl", "exit 0;\n");
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/crashing-engine", "exit 3;\n");

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"backend":"alsa","device":"hw:1,0","plan":'
		. '{"sources":[{"id":"gtr","kind":"input","channel":0}],"buses":[{"id":"house"}],'
		. '"sinks":[{"id":"out","kind":"interface","channel":0}],'
		. '"routes":[{"from":"gtr","to":"house"},{"from":"house","to":"out"}]}}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => [ '--socket', "$dir/audio.sock" ],
	);

	my $first = wait_for(sub {
		my $s = read_status($status);
		return $s && defined $s->{'restarts'} && $s->{'restarts'} >= 1;
	}, 10);
	ok($first, 'the crashing engine is restarted once');
	is(read_text($default), "jawn_system\n", 'and the mix is kept for the restart');
	unlike(read_text($pactl_log), qr/unload-module/,
		'so no stream moves onto the card');
	like(read_text($pactl_log), qr/load-module module-null-sink sink_name=jawn_system/,
		'the mix was made for the engine that crashed');

	my $second = wait_for(sub {
		my $s = read_status($status);
		return $s && defined $s->{'restarts'} && $s->{'restarts'} >= 2;
	}, 15);
	ok($second, 'a second crash reaches the longer backoff');
	ok(wait_for(sub { read_text($pactl_log) =~ /unload-module 42/ }, 5),
		'which hands the machine back');
	is(read_text($default), "alsa_output.card1\n", 'to the output the mix replaced');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor still stops cleanly');
}

# --- a live engine: --check, --status, and a clean stop ----------------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	# The engine answers `status` on its socket, because --check now
	# requires a status answer from our own child too (alive is not enough).
	# It writes its mark only after binding, which is what the wait below
	# synchronises on.
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/alive-engine", <<'ENGINE');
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
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
while (my $client = $listener->accept) {
	$client->autoflush(1);
	my $line = <$client>;
	my $obj = eval { JSON::PP->new->decode($line) };
	my $cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
	if ($cmd eq 'quit') {
		print {$client} "{\"ok\":true}\n";
		close $client;
		last;
	}
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"null\",\"device\":\"hw:1,0\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE

	# The environment disagrees with the flags on purpose: the flags must win.
	local $ENV{JAWNOS_AUDIO_BACKEND} = 'jack';
	local $ENV{JAWNOS_AUDIO_DEVICE}  = 'hw:9,9';
	local $ENV{JAWNOS_AUDIO_PERIOD}  = '999';

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => [
			'--backend', 'null',
			'--device',  'hw:1,0',
			'--socket',  "$dir/live.sock",
			'--period',  '128',
			'--buffer',  '512',
		],
	);

	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && $data->{'pid'};
		return -s $mark ? $data : 0;
	}, 10);
	ok($s, 'the supervisor started the live engine');
	my $engine_pid = read_text($mark);
	$engine_pid =~ s/\s+//g;
	push @children, 0 + $engine_pid if length $engine_pid;
	is($s->{'pid'}, 0 + $engine_pid, 'the status file carries the engine pid') if $s;
	is($s->{'backend'}, 'null', 'a flag beats JAWNOS_AUDIO_BACKEND') if $s;
	is($s->{'device'}, 'hw:1,0', 'a flag beats JAWNOS_AUDIO_DEVICE') if $s;
	is($s->{'period'}, 128, 'a flag beats JAWNOS_AUDIO_PERIOD') if $s;
	is($s->{'buffer'}, 512, 'a flag beats the buffer default') if $s;
	is($s->{'socket'}, "$dir/live.sock", 'the status file names the socket') if $s;
	is($s->{'binary'}, $ENV{JAWNOS_AUDIO_BINARY}, 'JAWNOS_AUDIO_BINARY names the engine') if $s;
	ok(defined $s->{'started_at'}, 'the status file records when the supervisor started') if $s;

	my ($check_code, $check_out, $check_err) = run_cli('--check');
	is($check_code, 0, '--check is 0 while the child is alive and answering status')
		or diag($check_err);

	my ($status_code, $status_out, $status_err) = run_cli('--status');
	is($status_code, 0, '--status exits 0') or diag($status_err);
	my $printed = eval { JSON::PP->new->decode($status_out) };
	is(ref $printed eq 'HASH' ? $printed->{'pid'} : undef, 0 + $engine_pid,
		'--status prints the running engine');

	my $code = stop_supervisor($sup);
	is($code, 0, 'SIGTERM stops the supervisor 0');
	ok(!-e $status, 'the status file is gone after the clean stop');
	ok(!kill(0, 0 + $engine_pid), 'the engine child is gone with it');

	my ($after_code) = run_cli('--check');
	is($after_code, 1, '--check is 1 once the supervisor has stopped');
}

# --- a wedged own child fails --check even though it is alive ----------------
# The child runs but never binds or answers its socket: pid_alive alone used
# to pass this, so --check now also demands a status answer.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/wedged-engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', "$dir/wedged.sock"],
	);
	my $s = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && $data->{'pid'};
		return -s $mark ? $data : 0;
	}, 10);
	ok($s, 'the supervisor started the wedged engine');
	my $engine_pid = read_text($mark);
	$engine_pid =~ s/\s+//g;
	push @children, 0 + $engine_pid if length $engine_pid;
	ok($engine_pid && kill(0, 0 + $engine_pid), 'and the wedged child really is alive') if $s;

	my ($check_code, undef, $check_err) = run_cli('--check');
	is($check_code, 1, '--check is 1 while our own child is alive but never answers status')
		or diag($check_err);

	my $code = stop_supervisor($sup);
	is($code, 0, 'the wedged-child supervisor still stops cleanly');
	ok(!-e $status, 'and removes the status file');
	ok($engine_pid && !kill(0, 0 + $engine_pid), 'the wedged child is gone with it');
}

# --- a second supervisor refuses the lock and leaves the first alone ---------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $mark = "$dir/engine.pid";
	local $ENV{AUDIO_TEST_ENGINE_MARK} = $mark;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/alive-engine", <<'ENGINE');
my $mark = $ENV{AUDIO_TEST_ENGINE_MARK} || '';
open(my $fh, '>', $mark) or exit 7;
print {$fh} "$$\n";
close $fh;
sleep 600;
ENGINE

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/first.log",
		args => ['--backend', 'null', '--socket', "$dir/live.sock"],
	);
	my $before = wait_for(sub {
		my $data = read_status($status);
		return 0 unless $data && $data->{'pid'};
		return -s $mark ? $data : 0;
	}, 10);
	ok($before, 'the first supervisor owns the engine');
	my $first_engine = read_text($mark);
	$first_engine =~ s/\s+//g;
	push @children, 0 + $first_engine if length $first_engine;

	my ($second_code, $second_out, $second_err) = run_cli(
		'--backend', 'null', '--socket', "$dir/live.sock",
	);
	is($second_code, 1, 'a second supervisor refuses to start');
	like($second_err, qr/another audio supervisor/, 'and says so in one sentence');
	my @why = grep { /another audio supervisor/ } split /\n/, $second_err;
	is(scalar @why, 1, 'the refusal is one line, not a stack trace');

	my $after = read_status($status);
	is($after->{'pid'}, $before->{'pid'}, 'the first supervisor still owns its child');
	is($after->{'supervisor_pid'}, $before->{'supervisor_pid'}, 'and is still the writer');
	ok(kill(0, $sup), 'the first supervisor is untouched');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the first supervisor still stops cleanly');
}

# --- a missing binary is optional, not a spin --------------------------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{JAWNOS_AUDIO_BINARY} = "$dir/no-such-engine";

	my $status = "$home/.president/audio.json";
	my $log    = "$dir/supervisor.log";
	my $sup = start_supervisor(
		log  => $log,
		args => ['--backend', 'null', '--socket', "$dir/audio.sock"],
	);

	my $s = wait_status($status, 5);
	ok($s, 'the supervisor writes status with no engine to run');
	ok(!defined $s->{'pid'}, 'the status file names no child') if $s;

	sleep 1;
	ok(kill(0, $sup), 'the supervisor keeps running with a missing binary');
	my $text  = read_text($log);
	my $count = () = $text =~ /missing or not executable/g;
	is($count, 1, 'the missing binary is reported once, not once per retry');

	my ($check_code) = run_cli('--check');
	is($check_code, 1, '--check is 1 with no engine');

	my $code = stop_supervisor($sup);
	is($code, 0, 'a supervisor with no engine still stops cleanly');
	ok(!-e $status, 'and removes the status file');
}

# --- the saved-plan path and machine name reach the status file --------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{JAWNOS_AUDIO_BINARY} = "$dir/no-such-engine";

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => [
			'--backend', 'null',
			'--socket',  "$dir/audio.sock",
			'--plan',    "$dir/plan.json",
			'--machine', 'table',
		],
	);

	my $s = wait_status($status, 5);
	ok($s, 'the supervisor writes status with a saved plan path');
	is($s->{'plan'}, "$dir/plan.json", 'the status file names the saved plan') if $s;
	is($s->{'machine'}, 'table', 'the status file names the machine') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor with a plan path stops cleanly');
	ok(!-e $status, 'and removes the status file');
}

# --- the environment supplies the plan and machine defaults ------------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{JAWNOS_AUDIO_BINARY} = "$dir/no-such-engine";
	local $ENV{JAWNOS_AUDIO_PLAN}    = "$dir/from-env.json";
	local $ENV{JAWNOS_AUDIO_MACHINE} = 'env-table';

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', "$dir/audio.sock"],
	);

	my $s = wait_status($status, 5);
	ok($s, 'the supervisor writes status from the environment');
	is($s->{'plan'}, "$dir/from-env.json", 'JAWNOS_AUDIO_PLAN supplies the plan path') if $s;
	is($s->{'machine'}, 'env-table', 'JAWNOS_AUDIO_MACHINE supplies the machine name') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the environment-driven supervisor stops cleanly');
	ok(!-e $status, 'and removes the status file');
}

# --- the machine name defaults to this host and the plan to $state_dir ---------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{JAWNOS_AUDIO_BINARY} = "$dir/no-such-engine";
	delete $ENV{JAWNOS_AUDIO_MACHINE};
	delete $ENV{XDG_STATE_HOME};

	my $status = "$home/.president/audio.json";
	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--backend', 'null', '--socket', "$dir/audio.sock"],
	);

	my $s = wait_status($status, 5);
	ok($s, 'the supervisor writes status with no machine flag');
	ok(defined $s->{'machine'} && length $s->{'machine'},
		'the machine defaults to a host name') if $s;
	is($s->{'plan'}, "$home/.local/state/jawnos/audio/audio-plan.json",
		'the plan defaults to the durable audio state dir') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the default-plan supervisor stops cleanly');
	ok(!-e $status, 'and removes the status file');
}

# --- the picker's device and backend reach the engine ------------------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{JAWNOS_AUDIO_MACHINE} = 'picker-table';
	delete $ENV{JAWNOS_AUDIO_BACKEND};
	delete $ENV{JAWNOS_AUDIO_DEVICE};

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":0,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]},"backend":"null","device":"hw:9,9"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	my $args_log = "$dir/args.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/arg-engine", <<'ENGINE');
use Socket qw(SOCK_STREAM);
use JSON::PP ();
use IO::Socket::UNIX;
open(my $log, '>>', $ENV{'AUDIO_TEST_ARGS'}) or exit 1;
print {$log} join(' ', @ARGV), "\n";
close $log;
my %arg;
for (my $i = 0; $i < @ARGV; $i++) {
	$arg{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] =~ /^--/;
}
my $listener = IO::Socket::UNIX->new(
	Local => $arg{'--socket'}, Type => SOCK_STREAM, Listen => 5,
) or exit 1;
while (my $client = $listener->accept) {
	$client->autoflush(1);
	my $line = <$client>;
	my $obj = eval { JSON::PP->new->decode($line) };
	my $cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
	if ($cmd eq 'quit') {
		print {$client} "{\"ok\":true}\n";
		close $client;
		last;
	}
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"null\",\"device\":\"hw:9,9\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock", '--handset-device', 'call.monitor'],
		log  => "$dir/supervisor.log",
	);
	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		my $raw = read_text($args_log);
		return $raw =~ /--backend null --device hw:9,9/;
	}, 10);
	ok($saw, 'the supervisor opens the picker device, not its own default')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));
	like(read_text($args_log), qr/--handset-device call\.monitor/,
		'a handset device flag reaches the engine');

	# The supervisor writes status once before it spawns (with its own defaults)
	# and again after, so wait for the device rather than the first file.
	my $s = wait_for(sub {
		my $got = read_status("$home/.president/audio.json");
		return 0 unless $got;
		return $got->{'device'} eq 'hw:9,9' ? $got : 0;
	}, 10);
	ok($s, 'the status names the picker device') or diag('status: ' . read_text("$home/.president/audio.json"));
	is($s->{'backend'}, 'null', 'and the picker backend') if $s;
	is($s->{'handset_device'}, 'call.monitor', 'and the handset device') if $s;
	like($s->{'pid'} // '', qr/\A[1-9][0-9]*\z/, 'with the engine pid') if $s;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the picker supervisor stops cleanly');
}


# A supervisor's status poll must not count as use of the engine: the engine
# renews a plan's capture lease on every command except a probe, and this is the
# flag that tells the two apart (see the lease in engine/src/socket.rs). Without
# it the house's own health check would hold the input captures open forever.
{
	my $supervisor = read_text($audio);
	my @status = ($supervisor =~ /engine_command\(\$\w+, \{ cmd => 'status'[^}]*\}\)/g);
	ok(scalar @status >= 2, 'the supervisor asks the engine for status in more than one place');
	is(scalar(grep { /probe => 1/ } @status), scalar(@status),
		'every supervisor status poll is marked a probe, so no poll renews a capture lease');
}

done_testing();

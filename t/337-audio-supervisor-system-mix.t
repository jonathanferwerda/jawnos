# tests-for: perl/Audio.pl lib/JawnOS/Audio/SystemMix.pm
# covers:    the machine's own audio and capture: a managed engine carries the
#            mix while it runs, a failed patch ends the child and a failed
#            duplex capture hands the machine back, an adopted engine lets go of
#            a sink nobody captures, the no-plan fallbacks (pipewire when a
#            sound server answers, alsa hw:0,0 when none does), the engine's
#            `system` value deciding the sink, a source pactl does not list, and
#            a peer plan passing the uplink and its key only when both are there.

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

# --- a peer plan passes the uplink and its key, and only when both are there -
{
	delete local $ENV{JAWNOS_AUDIO_SESSION_KEY};
	my $key = 'ab' x 32;
	my $run = sub {
		my ($doc) = @_;
		my $dir  = tempdir(CLEANUP => 1);
		my $home = "$dir/home";
		make_path("$home/.president");
		local $ENV{HOME} = $home;
		my $plan = "$dir/audio-plan.json";
		open(my $pfh, '>', $plan) or die "plan: $!";
		print {$pfh} JSON::PP->new->encode($doc);
		close $pfh;
		local $ENV{JAWNOS_AUDIO_PLAN} = $plan;
		my $args_log = "$dir/args.log";
		my $env_log  = "$dir/env.log";
		local $ENV{AUDIO_TEST_ARGS} = $args_log;
		local $ENV{AUDIO_TEST_ENV}  = $env_log;
		local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/uplink-engine", <<'ENGINE');
open(my $log, '>>', $ENV{'AUDIO_TEST_ARGS'}) or exit 1;
print {$log} join(' ', @ARGV), "\n";
close $log;
open(my $env, '>>', $ENV{'AUDIO_TEST_ENV'}) or exit 1;
print {$env} 'SESSION_KEY=' . ($ENV{'JAWNOS_AUDIO_SESSION_KEY'} // '<unset>') . "\n";
close $env;
sleep 600;
ENGINE
		my $sup = start_supervisor(
			args => [ '--socket', "$dir/audio.sock", '--backend', 'null', '--device', 'hw:9,9' ],
			log  => "$dir/supervisor.log",
		);
		wait_for(sub { -s $args_log }, 10);
		my $args = read_text($args_log);
		my $env  = -s $env_log ? read_text($env_log) : '';
		my $log  = read_text("$dir/supervisor.log");
		stop_supervisor($sup);
		return { args => $args, env => $env, log => $log };
	};

	my $peer_plan = {
		manage => 0, backend => 'null', device => 'hw:9,9',
		plan => {
			sources => [ { id => 'phone', kind => 'peer', channel => 0 } ],
			buses   => [], sinks => [], routes => [],
		},
	};

	my $with = $run->({
		%$peer_plan,
		uplink => '127.0.0.1:7060', session_key => $key,
	});
	like($with->{args}, qr/--uplink 127\.0\.0\.1:7060/,
		'a peer plan passes the saved uplink address');
	like($with->{env}, qr/^SESSION_KEY=\Q$key\E$/m,
		'and the session key reaches the child through the environment');
	unlike($with->{args}, qr/\Q$key\E/, 'the key is not in argv');

	my $missing = $run->($peer_plan);
	unlike($missing->{args}, qr/--uplink\b/,
		'a peer plan with no saved address passes no uplink');
	like($missing->{env}, qr/^SESSION_KEY=<unset>$/m, 'and no key reaches the child');
	like($missing->{log}, qr/not passing --uplink: .*no uplink address/,
		'and the supervisor says why');

	my $bad_address = $run->({
		%$peer_plan,
		uplink => 'not-an-address', session_key => $key,
	});
	unlike($bad_address->{args}, qr/--uplink\b/, 'an invalid address passes no uplink');
	like($bad_address->{env}, qr/^SESSION_KEY=<unset>$/m, 'and still no key');
	like($bad_address->{log}, qr/not passing --uplink: .*not a host and port/,
		'and the supervisor names the bad address');

	my $bad_key = $run->({
		%$peer_plan,
		uplink => '127.0.0.1:7060', session_key => 'short',
	});
	unlike($bad_key->{args}, qr/--uplink\b/, 'a missing key passes no uplink');
	like($bad_key->{env}, qr/^SESSION_KEY=<unset>$/m, 'and the child gets no key');
	like($bad_key->{log}, qr/not passing --uplink: .*no session key/,
		'and the supervisor says the key is missing');

	my $far = $run->({
		%$peer_plan,
		uplink => '127.0.0.1:7060', session_key => $key,
		plan => {
			sources => [ { id => 'far', kind => 'peer', machine => 'elsewhere', channel => 0 } ],
			buses   => [], sinks => [], routes => [],
		},
	});
	unlike($far->{args}, qr/--uplink\b/,
		'a peer on another machine opens no uplink here');
}

# --- the machine's own audio is carried while the engine manages ------------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	# A plan whose switch is on and whose engine owns the interface.
	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]},"backend":"alsa","device":"hw:1,0"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	# A fake PulseAudio server; the supervisor must create the sink, make it
	# the default, and put the previous default back on the way out.
	my $sinks   = "$dir/sinks";
	my $default = "$dir/default";
	my $pactl_log = "$dir/pactl.log";
	open(my $sfh, '>', $sinks) or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', $default) or die "default: $!";
	print {$dfh} "alsa_output.real\n";
	close $dfh;
	open(my $lfh, '>', $pactl_log) or die "log: $!";
	close $lfh;
	my $pactl = write_script("$dir/bin/pactl", <<'PACTL');
use JSON::PP ();
my $dir = $ENV{'FAKE_PACTL_DIR'} or exit 9;
open(my $log, '>>', "$dir/pactl.log") or exit 9;
print {$log} join(' ', @ARGV), "\n";
close $log;
open(my $order, '>>', "$dir/order.log") or exit 9;
print {$order} join(' ', @ARGV), "\n";
close $order;
sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}
my $cmd = $ARGV[0] // '';
if ($cmd eq 'info') { print "Server Name: PulseAudio (on PipeWire)\n"; exit 0; }
if (($ARGV[0] // '') eq '-f' && ($ARGV[1] // '') eq 'json' && ($ARGV[2] // '') eq 'list') {
	print '[{"index":0,"name":"alsa_output.real","properties":{';
	print '"alsa.card":"1","api.alsa.pcm.stream":"playback","node.name":"alsa_output.real"}}]';
	exit 0;
}
if ($cmd eq 'list' && ($ARGV[1] // '') eq 'short' && ($ARGV[2] // '') eq 'sinks') {
	print slurp("$dir/sinks"); exit 0;
}
if ($cmd eq 'get-default-sink') { print slurp("$dir/default"); exit 0; }
if ($cmd eq 'set-default-sink') {
	open(my $fh, '>', "$dir/default") or exit 9;
	print {$fh} $ARGV[1], "\n"; close $fh; exit 0;
}
if ($cmd eq 'load-module') {
	open(my $fh, '>>', "$dir/sinks") or exit 9;
	print {$fh} "1\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
	close $fh;
	print "42\n"; exit 0;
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
	# A fake session manager; the host's real WirePlumber is never restarted.
	local $ENV{JAWNOS_SYSTEMCTL} = write_script("$dir/bin/systemctl", "exit 0;\n");

	# A little engine that records its arguments and answers the protocol.
	my $args_log = "$dir/args.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/mix-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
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
my $backend = $arg{'--backend'} // 'alsa';
my $device  = $arg{'--device'}  // 'hw:1,0';
while (my $client = $listener->accept) {
	$client->autoflush(1);
	my $line = <$client>;
	my $obj = eval { JSON::PP->new->decode($line) };
	my $cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
	if ($cmd eq 'quit') {
		open(my $order, '>>', ($ENV{'FAKE_PACTL_DIR'} || '.') . '/order.log') or exit 9;
		print {$order} "engine quit\n";
		close $order;
		print {$client} "{\"ok\":true}\n";
		close $client;
		last;
	}
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\",\"system\":\"capturing\",\"mode\":\"playback\",\"backend\":\"$backend\",\"device\":\"$device\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--system-device jawn_system\.monitor/;
	}, 10);
	ok($saw, 'the engine is started to capture the system mix')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));

	# The rule is written before the child opens the card, and only for the
	# playback node; the microphone node stays with PipeWire.
	my $rule = "$dir/wireplumber/51-jawnos-studio-card.conf";
	ok(-s $rule, 'the sink-only WirePlumber rule is installed before the engine');
	like(read_text($rule), qr/node\.name = "alsa_output\.real"/,
		'and names the card\'s playback node');
	unlike(read_text($rule), qr/alsa_input|api\.alsa\.pcm\.stream/,
		'while leaving the microphone to PipeWire');
	unlike(read_text($args_log), qr/--handset-device/,
		'the default handset source needs no flag; the engine already knows it');

	my $s = wait_for(sub {
		my $got = read_status("$home/.president/audio.json");
		return 0 unless $got;
		return ($got->{'system_device'} // '') eq 'jawn_system.monitor' ? $got : 0;
	}, 10);
	ok($s, 'and the status names the source') or diag('status: ' . read_text("$home/.president/audio.json"));
	is($s->{'handset_device'}, 'jawn_call_in.monitor', 'the status names the handset source too') if $s;
	is(read_text($default), "jawn_system\n", 'the machine default is the virtual sink while managed');
	like(read_text($pactl_log), qr/load-module module-null-sink sink_name=jawn_system/,
		'the sink was created');
	like(read_text($pactl_log), qr/set-default-sink jawn_system/,
		'and made the default');

	# The one-second status probe must keep the sink: the engine reports it is
	# capturing, so the supervisor's `capturing` branch re-ensures and returns.
	sleep 2;
	is(read_text($default), "jawn_system\n",
		'the sink stays the default across two status probes');
	ok(-e "$dir/audio-system-mix.json", 'and its state is kept');

	# A plan change while the child runs is followed, not deferred to a restart
	# that never comes: the saved pair moves to the shared backend, so the ALSA
	# child is asked to quit and the supervisor respawns on the new one.
	open(my $changed, '>', $plan) or die "plan: $!";
	print {$changed} '{"manage":1,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]},'
		. '"backend":"pipewire","device":"default"}';
	close $changed;
	my $respawned = wait_for(sub {
		my @line = split /\n/, read_text($args_log);
		return scalar( grep { /--backend pipewire/ } @line ) ? 1 : 0;
	}, 10);
	ok($respawned, 'the supervisor respawns the engine on the plan\'s new backend')
		or diag('args: ' . read_text($args_log));
	like(read_text("$dir/supervisor.log"), qr/asking it to restart on the saved choice/,
		'after asking the old child to quit');

	# The reset leaves only the stop's own order: the quit the old child answered
	# for the plan change is not part of the handover under test.
	open(my $ofh, '>', "$dir/order.log") or die "order log: $!";
	close $ofh;

	my $code = stop_supervisor($sup);
	is($code, 0, 'the managing supervisor stops cleanly');
	is(read_text($default), "alsa_output.real\n", 'the previous default is restored');
	like(read_text($pactl_log), qr/set-default-sink alsa_output\.real/,
		'the restore is the recorded default, not a guess');
	like(read_text($pactl_log), qr/unload-module 42/, 'and the sink is unloaded');
	ok(!-e $rule, 'the card rule is removed so the desktop gets the card back');
	ok(!-e "$dir/audio-system-mix.json", 'nothing is left behind');

	# The handover order: the engine is asked to quit and lets go of the device
	# before the sink goes. Removing it first left the same audio on two paths
	# and then dropped the machine's own streams onto an output held at unity.
	my $order = read_text("$dir/order.log");
	my $quit_at = index($order, 'engine quit');
	my $back_at = index($order, 'set-default-sink alsa_output.real');
	ok($quit_at >= 0, 'the engine is asked to quit on a clean stop');
	ok($back_at >= 0, 'and the machine is handed back');
	ok($quit_at < $back_at, 'only after the engine has let go of the output');
}

# --- a failed patch ends the child so the supervisor can respawn it --------
# A failed patch answers `ok:false` and the serve stays alive, so `waitpid`
# never fires. Without this the house stays unrouted until something else
# restarts the app.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	local $ENV{AUDIO_TEST_QUIT} = "$dir/quit.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/failed-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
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
		open(my $q, '>>', $ENV{AUDIO_TEST_QUIT}) or exit 1;
		print {$q} join(' ', @ARGV), "\n";
		close $q;
		close $client;
		last;
	}
	print {$client} "{\"ok\":false,\"state\":\"failed\",\"frames\":1161984,\"xruns\":0,"
		. "\"backend\":\"pipewire\",\"device\":\"default\",\"pid\":$$,"
		. "\"error\":\"cannot patch: default: playback: ALSA function 'snd_pcm_writei'"
		. " failed with error 'I/O error (5)'\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE

	my $sup = start_supervisor(
		args => ['--backend', 'null', '--device', 'hw:9,9', '--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);
	my $asked = wait_for(sub { -s $ENV{AUDIO_TEST_QUIT} }, 10);
	ok($asked, 'a failed patch is asked to quit so the supervisor can respawn it')
		or diag('supervisor: ' . read_text("$dir/supervisor.log"));
	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor stops cleanly after the failed patch');
	like(read_text("$dir/supervisor.log"),
		qr/cannot patch:.*ending the engine so it respawns/s,
		'and the log says why the engine was ended');
}

# --- a failed duplex PipeWire capture never leaves our sink as default -----
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[{"id":"gtr","kind":"input","channel":0}],'
		. '"buses":[],"sinks":[{"id":"out","kind":"interface"}],'
		. '"routes":[{"from":"gtr","to":"out"}]},'
		. '"backend":"pipewire","device":"default"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	my $default   = "$dir/default";
	my $pactl_log = "$dir/pactl.log";
	open(my $sfh, '>', "$dir/sinks") or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', $default) or die "default: $!";
	print {$dfh} "alsa_output.real\n";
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
	if ($cmd eq 'load-module') {
		open(my $fh, '>>', "$dir/sinks") or exit 9;
		print {$fh} "1\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
		close $fh; print "42\n"; exit 0;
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

	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/pw-engine", <<'ENGINE');
	use IO::Socket::UNIX;
	use Socket qw(SOCK_STREAM);
	use JSON::PP ();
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
		print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\","
			. "\"system\":\"unavailable\",\"mode\":\"duplex\","
			. "\"backend\":\"pipewire\",\"device\":\"default\"}\n";
		close $client;
	}
	close $listener;
	unlink $arg{'--socket'};
ENGINE

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $healed = wait_for(sub {
		return read_text($default) eq "alsa_output.real\n"
			&& read_text($pactl_log) =~ /unload-module 42/
			&& !-e "$dir/audio-system-mix.json";
	}, 10);
	ok($healed, 'a failed capture puts the machine back on its own output')
		or diag('default: ' . read_text($default) . ' log: ' . read_text($pactl_log));
	ok(!-e "$dir/audio-system-mix.json", 'and keeps no state to strand');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor still stops cleanly');
}

# --- no plan file: share the machine when a sound server is present ---------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_PLAN};
	delete $ENV{JAWNOS_AUDIO_BACKEND};
	delete $ENV{JAWNOS_AUDIO_DEVICE};

	# `pactl info` names a PulseAudio-compatible server (PipeWire's shim).
	write_script("$dir/bin/pactl", <<'PACTL');
if (($ARGV[0] // '') eq 'info') { print "Server Name: PulseAudio (on PipeWire)\n"; exit 0; }
exit 0;
PACTL
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";

	my $args_log = "$dir/args.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/pipewire-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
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
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"pipewire\",\"device\":\"default\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;

	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--socket', "$dir/audio.sock"],
	);
	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--backend pipewire --device default/;
	}, 10);
	ok($saw, 'with no plan and a sound server the engine opens pipewire on default')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));

	my $code = stop_supervisor($sup);
	is($code, 0, 'the fallback supervisor stops cleanly');
	like(read_text("$dir/supervisor.log"),
		qr/no saved plan at .*audio-plan\.json; choosing backend pipewire on device default/,
		'and logs the missing plan and the pair it chose');

	# A regenerated plan may carry the switch and the plan with no chosen
	# interface (a machine that never picked one). The safe fallback still
	# decides; the boot write must not pin the compiled ALSA pair on it.
	my $durable = "$home/.local/state/jawnos/audio";
	make_path($durable);
	open(my $dfh, '>', "$durable/audio-plan.json") or die "plan: $!";
	print {$dfh} '{"manage":1,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]}}';
	close $dfh;
	unlink $args_log;
	my $second = start_supervisor(
		log  => "$dir/supervisor2.log",
		args => ['--socket', "$dir/audio.sock"],
	);
	my $again = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--backend pipewire --device default/;
	}, 10);
	ok($again, 'a plan with no chosen interface still uses the safe fallback')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));
	is(stop_supervisor($second), 0, 'the pairless-plan supervisor stops cleanly');
}

# --- no plan file and no server: the compiled ALSA default still applies -----
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_PLAN};
	delete $ENV{JAWNOS_AUDIO_BACKEND};
	delete $ENV{JAWNOS_AUDIO_DEVICE};

	# An empty PATH: no pactl, wpctl or amixer, so no server is discovered. The
	# engine's own shebang names this Perl, so it still runs.
	local $ENV{PATH} = "$dir/bin";

	my $args_log = "$dir/args.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_absolute_script("$dir/alsa-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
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
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"alsa\",\"device\":\"hw:1,0\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;

	my $sup = start_supervisor(
		log  => "$dir/supervisor.log",
		args => ['--socket', "$dir/audio.sock"],
	);
	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--backend alsa --device hw:0,0/;
	}, 10);
	ok($saw, 'with no plan and no server the engine keeps alsa on hw:0,0')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));

	my $code = stop_supervisor($sup);
	is($code, 0, 'the no-server fallback supervisor stops cleanly');
	like(read_text("$dir/supervisor.log"),
		qr/no saved plan at .*audio-plan\.json; choosing backend alsa on device hw:0,0/,
		'and logs the missing plan and the ALSA pair');
}

# --- the engine's `system` value decides the sink ----------------------------
# Each of the engine's five capture states drives one action: `pending`,
# `capturing` and `idle` keep the mix (`idle` is the engine parking its own
# capture while nothing plays into the sink), `off` removes it without ending
# the child, and `unavailable` removes it and ends the child once. The respawn
# after that carries no source, so a machine that cannot capture cannot loop.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};
	delete $ENV{JAWNOS_AUDIO_BACKEND};
	delete $ENV{JAWNOS_AUDIO_DEVICE};

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]},'
		. '"backend":"pipewire","device":"default"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	my $sinks     = "$dir/sinks";
	my $default   = "$dir/default";
	my $pactl_log = "$dir/pactl.log";
	open(my $sfh, '>', $sinks) or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', $default) or die "default: $!";
	print {$dfh} "alsa_output.real\n";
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
if ($cmd eq 'load-module') {
	open(my $fh, '>>', "$dir/sinks") or exit 9;
	print {$fh} "1\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
	close $fh; print "42\n"; exit 0;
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

	# The engine reads its capture state from a file on every status request, so
	# the test can move it through the four values without a restart, and logs
	# every command so `quit` is countable.
	my $system_file = "$dir/system";
	my $args_log    = "$dir/args.log";
	my $cmd_log     = "$dir/cmds.log";
	open(my $sysfh, '>', $system_file) or die "system: $!";
	print {$sysfh} "capturing\n";
	close $sysfh;
	open(my $afh, '>', $args_log) or die "args: $!";
	close $afh;
	open(my $cfh, '>', $cmd_log) or die "cmds: $!";
	close $cfh;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/value-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
my %arg;
for (my $i = 0; $i < @ARGV; $i++) {
	$arg{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] =~ /^--/;
}
open(my $alog, '>>', $ENV{'FAKE_ENGINE_ARGS'}) or exit 1;
print {$alog} join(' ', @ARGV), "\n";
close $alog;
my $listener = IO::Socket::UNIX->new(
	Local => $arg{'--socket'}, Type => SOCK_STREAM, Listen => 5,
) or exit 1;
while (my $client = $listener->accept) {
	$client->autoflush(1);
	my $line = <$client>;
	my $obj = eval { JSON::PP->new->decode($line) };
	my $cmd = ref $obj eq 'HASH' ? ($obj->{'cmd'} // '') : '';
	open(my $clog, '>>', $ENV{'FAKE_ENGINE_CMDS'}) or exit 1;
	print {$clog} "$cmd\n";
	close $clog;
	if ($cmd eq 'quit') {
		print {$client} "{\"ok\":true}\n";
		close $client;
		last;
	}
	my $system = 'capturing';
	if (open(my $sfh, '<', $ENV{'FAKE_ENGINE_SYSTEM'})) {
		$system = <$sfh> // 'capturing';
		chomp $system;
		close $sfh;
	}
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\","
		. "\"system\":\"$system\",\"mode\":\"playback\","
		. "\"backend\":\"pipewire\",\"device\":\"default\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE
	local $ENV{FAKE_ENGINE_ARGS}   = $args_log;
	local $ENV{FAKE_ENGINE_CMDS}   = $cmd_log;
	local $ENV{FAKE_ENGINE_SYSTEM} = $system_file;

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $captured = wait_for(sub {
		return read_text($default) eq "jawn_system\n"
			&& read_text($args_log) =~ /--system-device jawn_system\.monitor/;
	}, 10);
	ok($captured, 'a capturing engine keeps the sink and is given the monitor')
		or diag('default: ' . read_text($default) . ' args: ' . read_text($args_log));

	sleep 2.2;
	is(read_text($default), "jawn_system\n", 'capturing keeps the sink across a probe');
	ok(-e "$dir/audio-system-mix.json", 'and its state survives');

	# The engine parks its mix capture while nothing plays into the sink. That is
	# not a failure and not a reason to take the output away: the sink is still
	# the machine's default, and the state file is what a reopen lands on.
	open(my $idle, '>', $system_file) or die "system: $!";
	print {$idle} "idle\n";
	close $idle;
	sleep 2.2;
	is(read_text($default), "jawn_system\n",
		'idle keeps the mix the engine parks its capture for');
	ok(-e "$dir/audio-system-mix.json", 'and its state, so a stream reopens on a live sink');
	unlike(read_text($cmd_log), qr/^quit$/m, 'idle does not end the child');

	open(my $pend, '>', $system_file) or die "system: $!";
	print {$pend} "pending\n";
	close $pend;
	sleep 2.2;
	is(read_text($default), "jawn_system\n", 'pending keeps the mix while the capture opens');
	ok(-e "$dir/audio-system-mix.json", 'and keeps its state for that retry');
	unlike(read_text($cmd_log), qr/^quit$/m, 'neither value ends the child');

	open(my $off, '>', $system_file) or die "system: $!";
	print {$off} "off\n";
	close $off;
	my $removed = wait_for(sub {
		return read_text($default) eq "alsa_output.real\n"
			&& read_text($pactl_log) =~ /unload-module 42/
			&& !-e "$dir/audio-system-mix.json";
	}, 10);
	ok($removed, 'off removes a mix the pass no longer asks for')
		or diag('default: ' . read_text($default) . ' log: ' . read_text($pactl_log));
	ok(!-e "$dir/audio-system-mix.json", 'and its state with it');
	unlike(read_text($cmd_log), qr/^quit$/m, 'while the child that reported off keeps running');

	# Back to capturing: the same child, a fresh mix.
	open(my $on, '>', $system_file) or die "system: $!";
	print {$on} "capturing\n";
	close $on;
	my $again = wait_for(sub {
		return read_text($default) eq "jawn_system\n"
			&& -e "$dir/audio-system-mix.json";
	}, 10);
	ok($again, 'capturing again makes the mix the default once more');

	# A capture the engine can never make ends the child, once, and the respawn
	# carries no source: the sink is not recreated and no `quit` loop starts.
	open(my $bad, '>', $system_file) or die "system: $!";
	print {$bad} "unavailable\n";
	close $bad;
	my $ended = wait_for(sub {
		return read_text($default) eq "alsa_output.real\n"
			&& read_text($cmd_log) =~ /^quit$/m;
	}, 10);
	ok($ended, 'unavailable hands the machine back and asks the child to quit')
		or diag('default: ' . read_text($default) . ' cmds: ' . read_text($cmd_log));

	my $respawned = wait_for(sub {
		my @line = grep { length } split /\n/, read_text($args_log);
		return 0 unless @line >= 2;
		return $line[1] !~ /--system-device/ ? 1 : 0;
	}, 10);
	ok($respawned, 'the next spawn is given no system source')
		or diag('args: ' . read_text($args_log));

	sleep 2.5;
	my @quit = read_text($cmd_log) =~ /^quit$/mg;
	is(scalar(@quit), 1, 'the unusable child is asked to quit exactly once');
	unlike(read_text($args_log), qr/--system-device jawn_system\.monitor[\s\S]*--system-device/,
		'and no later spawn recreates the source');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the value-driven supervisor stops cleanly');
	like(read_text("$dir/supervisor.log"), qr/restarting it without that source/,
		'and said the respawn would carry no capture source');
}

# --- a source whose sink pactl does not list is never passed -----------------
# The run this guards: an engine started with `--system-device
# jawn_system.monitor` while no `jawn_system` sink existed. `ensure` had the
# name; the spawn refuses it because `parec` could only retry against it.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]},'
		. '"backend":"pipewire","device":"default"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	my $default = "$dir/default";
	open(my $sfh, '>', "$dir/sinks") or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', $default) or die "default: $!";
	print {$dfh} "alsa_output.real\n";
	close $dfh;
	write_script("$dir/bin/pactl", <<'PACTL');
my $dir = $ENV{'FAKE_PACTL_DIR'} or exit 9;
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
exit 0;
PACTL
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $ENV{FAKE_PACTL_DIR} = $dir;
	local $ENV{JAWNOS_WIREPLUMBER_DIR} = "$dir/wireplumber";

	my $args_log = "$dir/args.log";
	open(my $afh, '>', $args_log) or die "args: $!";
	close $afh;
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/no-sink-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
my %arg;
for (my $i = 0; $i < @ARGV; $i++) {
	$arg{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] =~ /^--/;
}
open(my $alog, '>>', $ENV{'FAKE_ENGINE_ARGS'}) or exit 1;
print {$alog} join(' ', @ARGV), "\n";
close $alog;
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
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\","
		. "\"system\":\"off\",\"mode\":\"playback\","
		. "\"backend\":\"pipewire\",\"device\":\"default\"}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE
	local $ENV{FAKE_ENGINE_ARGS} = $args_log;

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock", '--system-device', 'jawn_system.monitor'],
		log  => "$dir/supervisor.log",
	);

	my $ran = wait_for(sub { -s $args_log }, 10);
	ok($ran, 'the engine still starts when its requested source is absent');
	unlike(read_text($args_log), qr/--system-device/,
		'but is not given a source whose sink pactl does not list')
		or diag('args: ' . read_text($args_log));
	like(read_text("$dir/supervisor.log"),
		qr/not passing --system-device jawn_system\.monitor/,
		'and the log names the source it refused');
	is(read_text($default), "alsa_output.real\n",
		'while the machine keeps its own output');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the guarded supervisor stops cleanly');
}


done_testing();

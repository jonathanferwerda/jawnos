# tests-for: perl/Audio.pl lib/JawnOS/Audio/SystemMix.pm
# covers:    the engine's arguments and backends: a table-like plan installs the
#            duplex rule before the engine, a PipeWire engine plays out the sink
#            the mix replaced (playback and duplex), a correct playback graph is
#            left alone while a link into the captured sink is cut and a spawn
#            into `default` is refused, the block follows the plan's mode, a
#            plan that flips mode asks the engine to restart, and the staged
#            binary is a build artifact.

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

# --- a table-like plan installs the duplex rule before the engine -----------
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	# A local input routed through the house bus: the engine needs capture.
	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"backend":"alsa","device":"hw:1,0","plan":{'
		. '"sources":[{"id":"gtr","kind":"input","channel":0}],'
		. '"buses":[{"id":"house"}],'
		. '"sinks":[{"id":"out","kind":"interface","channel":0}],'
		. '"routes":[{"from":"gtr","to":"house"},'
		. '{"from":"house","to":"out"}]}}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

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

	my $args_log = "$dir/args.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/duplex-engine", <<'ENGINE');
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
		my $mode = $ENV{'FAKE_ENGINE_MODE'} // 'duplex';
		print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\","
			. "\"system\":\"capturing\",\"mode\":\"$mode\","
			. "\"backend\":\"alsa\",\"device\":\"hw:1,0\"}\n";
		close $client;
	}
	close $listener;
	unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;
	# The old engine still says playback while the new plan needs duplex. The
	# union keeps both matches, so the patch can open capture.
	local $ENV{FAKE_ENGINE_MODE} = 'playback';

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--backend alsa --device hw:1,0/;
	}, 10);
	ok($saw, 'the duplex engine opens the saved card')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));

	my $rule = "$dir/wireplumber/51-jawnos-studio-card.conf";
	ok(-s $rule, 'the plan duplex installs the rule before the engine');
	like(read_text($rule), qr/node\.name = "alsa_output\.card1"/,
		'it names the playback node');
	like(read_text($rule), qr/node\.name = "alsa_input\.card1"/,
		'and the capture node even while the engine still says playback');
	is(read_text("$dir/default"), "jawn_system\n", 'the machine is on the virtual sink');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the duplex supervisor stops cleanly');
	ok(!-e $rule, 'and the card is handed back');

	# The reverse transition: the plan is now playback but the engine is still
	# patching duplex. The rule may stay duplex until the respawn; the engine
	# must not fail.
	open(my $pfh2, '>', $plan) or die "plan2: $!";
	print {$pfh2} '{"manage":1,"backend":"alsa","device":"hw:1,0","plan":{'
		. '"sources":[],"buses":[],"sinks":[],"routes":[]}}';
	close $pfh2;
	$ENV{FAKE_ENGINE_MODE} = 'duplex';
	my $args_log2 = "$dir/args2.log";
	$ENV{AUDIO_TEST_ARGS} = $args_log2;

	my $sup2 = start_supervisor(
		args => ['--socket', "$dir/audio2.sock"],
		log  => "$dir/supervisor2.log",
	);
	my $saw2 = wait_for(sub {
		return 0 unless -s $args_log2;
		return read_text($args_log2) =~ /--backend alsa --device hw:1,0/;
	}, 10);
	ok($saw2, 'the playback plan still starts its engine')
		or diag('args: ' . (-s $args_log2 ? read_text($args_log2) : '(none)'));

	my $kept = wait_for(sub {
		return 0 unless -s $rule;
		return read_text($rule) =~ /alsa_input\.card1/;
	}, 10);
	ok($kept, 'the rule stays duplex while the engine is still patching duplex');
	like(read_text($rule), qr/alsa_output\.card1/, 'with both matches, not just playback');

	my $code2 = stop_supervisor($sup2);
	is($code2, 0, 'the reverse-transition supervisor stops cleanly');
	ok(!-e $rule, 'and the card is handed back too');
}

# --- a PipeWire engine plays the machine's audio out the real sink ----------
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

	my $args_log = "$dir/args.log";
	my $env_log  = "$dir/env.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/pw-engine", <<'ENGINE');
	use IO::Socket::UNIX;
	use Socket qw(SOCK_STREAM);
	use JSON::PP ();
	open(my $log, '>>', $ENV{'AUDIO_TEST_ARGS'}) or exit 1;
	print {$log} join(' ', @ARGV), "\n";
	close $log;
	open(my $env, '>>', $ENV{'AUDIO_TEST_ENV'}) or exit 1;
	print {$env} 'PIPEWIRE_NODE=' . ($ENV{'PIPEWIRE_NODE'} // '') . "\n";
	close $env;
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
		my $system = $ENV{'FAKE_ENGINE_SYSTEM'} // 'capturing';
		print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\","
			. "\"system\":\"$system\",\"mode\":\"playback\","
			. "\"backend\":\"pipewire\",\"device\":\"default\"}\n";
		close $client;
	}
	close $listener;
	unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;
	local $ENV{AUDIO_TEST_ENV}  = $env_log;
	local $ENV{FAKE_ENGINE_SYSTEM} = 'capturing';

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--backend pipewire --device alsa_output\.real/;
	}, 10);
	ok($saw, 'the pipewire engine plays out the output the mix replaced')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));
	like(read_text($args_log), qr/--system-device jawn_system\.monitor/,
		'and captures the system mix, as the ALSA backend does');
	like(read_text($env_log), qr/^PIPEWIRE_NODE=alsa_output\.real$/m,
		'the node reaches pipewire-alsa through the environment');
	ok(!-e "$dir/wireplumber/51-jawnos-studio-card.conf",
		'no WirePlumber card rule is installed for a PipeWire device');
	is(read_text($default), "jawn_system\n", 'the machine default is the virtual sink');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the pipewire supervisor stops cleanly');
	is(read_text($default), "alsa_output.real\n", 'the previous default is restored');
	like(read_text($pactl_log), qr/unload-module 42/, 'and the sink is unloaded');
}

# --- a duplex PipeWire plan gets the mix too -------------------------------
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

	my $args_log = "$dir/args.log";
	my $env_log  = "$dir/env.log";
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/pw-engine", <<'ENGINE');
	use IO::Socket::UNIX;
	use Socket qw(SOCK_STREAM);
	use JSON::PP ();
	open(my $log, '>>', $ENV{'AUDIO_TEST_ARGS'}) or exit 1;
	print {$log} join(' ', @ARGV), "\n";
	close $log;
	open(my $env, '>>', $ENV{'AUDIO_TEST_ENV'}) or exit 1;
	print {$env} 'PIPEWIRE_NODE=' . ($ENV{'PIPEWIRE_NODE'} // '') . "\n";
	close $env;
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
			. "\"system\":\"capturing\",\"mode\":\"duplex\","
			. "\"backend\":\"pipewire\",\"device\":\"default\"}\n";
		close $client;
	}
	close $listener;
	unlink $arg{'--socket'};
ENGINE
	local $ENV{AUDIO_TEST_ARGS} = $args_log;
	local $ENV{AUDIO_TEST_ENV}  = $env_log;

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $saw = wait_for(sub {
		return 0 unless -s $args_log;
		return read_text($args_log) =~ /--backend pipewire --device alsa_output\.real/;
	}, 10);
	ok($saw, 'a duplex pipewire engine plays the output the mix replaced')
		or diag('args: ' . (-s $args_log ? read_text($args_log) : '(none)'));
	like(read_text($args_log), qr/--system-device jawn_system\.monitor/,
		'and captures the system mix while it captures the routed input');
	like(read_text($env_log), qr/^PIPEWIRE_NODE=alsa_output\.real$/m,
		'the replaced node reaches pipewire-alsa through the environment');
	ok(!-e "$dir/wireplumber/51-jawnos-studio-card.conf",
		'no WirePlumber card rule is installed for a PipeWire device');
	is(read_text($default), "jawn_system\n", 'the machine default is the virtual sink');

	my $code = stop_supervisor($sup);
	is($code, 0, 'the duplex pipewire supervisor stops cleanly');
	is(read_text($default), "alsa_output.real\n", 'the previous default is restored');
	like(read_text($pactl_log), qr/unload-module 42/, 'and the sink is unloaded');
}

# --- a PipeWire playback that lands where it was told ------------------------
# The incident: the engine captured `jawn_system.monitor`, opened the ALSA
# `default` PCM (the PipeWire backend ignores --device), and autoconnected to
# the mix sink. These fixtures hold the graph still so the supervisor's probe
# can be asserted: the env target, a correct graph left alone, a loop cut and
# then ended, and a spawn refused when no safe output is named.
sub write_graph_pactl {
	my ($dir) = @_;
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
	if ($all eq 'list short sources') { print slurp("$dir/sources"); exit 0; }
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
}

sub write_graph_link {
	my ($dir) = @_;
	write_script("$dir/bin/pw-link", <<'PWLINK');
	my $dir = $ENV{'FAKE_PACTL_DIR'} or exit 9;
	open(my $log, '>>', "$dir/pwlink.log") or exit 9;
	print {$log} join(' ', @ARGV), "\n";
	close $log;
	my $cmd = $ARGV[0] // '';
	if ($cmd eq '-l') {
		open(my $fh, '<', "$dir/pwlink.txt") or exit 0;
		local $/;
		print <$fh>;
		close $fh;
	}
	exit 0;
PWLINK
}

sub write_graph_engine {
	my ($dir) = @_;
	return write_script("$dir/pw-engine", <<'ENGINE');
	use IO::Socket::UNIX;
	use Socket qw(SOCK_STREAM);
	use JSON::PP ();
	open(my $alog, '>>', $ENV{'FAKE_ENGINE_ARGS'}) or exit 1;
	print {$alog} join(' ', @ARGV), "\n";
	close $alog;
	open(my $elog, '>>', $ENV{'FAKE_ENGINE_ENV'}) or exit 1;
	print {$elog} 'PIPEWIRE_NODE=' . ($ENV{'PIPEWIRE_NODE'} // '') . "\n";
	close $elog;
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
			open(my $q, '>>', $ENV{'FAKE_ENGINE_QUIT'}) or exit 1;
			print {$q} "quit\n";
			close $q;
			print {$client} "{\"ok\":true}\n";
			close $client;
			last;
		}
		my $system = $ENV{'FAKE_ENGINE_SYSTEM'} // 'capturing';
		print {$client} "{\"ok\":true,\"take\":0,\"state\":\"patching\","
			. "\"system\":\"$system\",\"mode\":\"playback\","
			. "\"backend\":\"pipewire\",\"device\":\"default\"}\n";
		close $client;
	}
	close $listener;
	unlink $arg{'--socket'};
ENGINE
}

# The hand-run path from the incident, done correctly: --device names the output
# the mix replaced, so the target reaches pipewire-alsa and the good graph is
# left alone.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $ENV{FAKE_PACTL_DIR} = $dir;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	# A managed plan: the capture switch is on, so --system-device is the
	# person's explicit source and the supervisor must name the play-out too.
	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[],"buses":[],'
		. '"sinks":[{"id":"out","kind":"interface"}],"routes":[]},'
		. '"backend":"pipewire","device":"default"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	open(my $sfh, '>', "$dir/sinks") or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n"
		. "1\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', "$dir/default") or die "default: $!";
	print {$dfh} "jawn_system\n";
	close $dfh;
	open(my $lfh, '>', "$dir/pwlink.txt") or die "links: $!";
	print {$lfh} "jawn_system:monitor_FL\n  |-> parec:input_FL\n\n"
		. "alsa_playback.jawn-audio:output_FL\n"
		. "  |-> alsa_output.real:playback_FL\n";
	close $lfh;
	write_graph_pactl($dir);
	write_graph_link($dir);

	local $ENV{JAWNOS_AUDIO_BINARY} = write_graph_engine($dir);
	local $ENV{FAKE_ENGINE_ARGS} = "$dir/args.log";
	local $ENV{FAKE_ENGINE_ENV}  = "$dir/env.log";
	local $ENV{FAKE_ENGINE_QUIT} = "$dir/quit.log";
	local $ENV{FAKE_ENGINE_SYSTEM} = 'capturing';

	my $sup = start_supervisor(
		args => [
			'--socket', "$dir/audio.sock",
			'--backend', 'pipewire',
			'--device', 'alsa_output.real',
			'--system-device', 'jawn_system.monitor',
		],
		log => "$dir/supervisor.log",
	);

	my $ran = wait_for(sub { -s "$dir/env.log" }, 10);
	ok($ran, 'a hand-run pipewire engine starts with a named output')
		or diag('log: ' . read_text("$dir/supervisor.log"));
	like(read_text("$dir/env.log"), qr/^PIPEWIRE_NODE=alsa_output\.real$/m,
		'the replaced output reaches pipewire-alsa through PIPEWIRE_NODE');
	like(read_text("$dir/args.log"), qr/--system-device jawn_system\.monitor/,
		'and the engine still captures the mix');

	my $checked = wait_for(sub {
		read_text("$dir/pwlink.log") =~ /-l/;
	}, 10);
	ok($checked, 'the supervisor checks the live graph');
	sleep 0.4;
	unlike(read_text("$dir/pwlink.log"), qr/^-d\b/m,
		'a correct graph is not cut');
	ok(!-e "$dir/quit.log", 'and the engine is left running')
		or diag('quit: ' . read_text("$dir/quit.log"));

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervised engine stops cleanly');
}

# The loop itself: the engine's output is linked into the sink it captures. The
# probe cuts the link; when it re-forms the child is ended rather than left to
# oscillate.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $ENV{FAKE_PACTL_DIR} = $dir;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[],"buses":[],'
		. '"sinks":[{"id":"out","kind":"interface"}],"routes":[]},'
		. '"backend":"pipewire","device":"default"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	open(my $sfh, '>', "$dir/sinks") or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', "$dir/default") or die "default: $!";
	print {$dfh} "alsa_output.real\n";
	close $dfh;
	open(my $lfh, '>', "$dir/pwlink.txt") or die "links: $!";
	print {$lfh} "jawn_system:monitor_FL\n  |-> parec:input_FL\n\n"
		. "alsa_playback.jawn-audio:output_FL\n"
		. "  |-> jawn_system:playback_FL\n";
	close $lfh;
	write_graph_pactl($dir);
	write_graph_link($dir);

	local $ENV{JAWNOS_AUDIO_BINARY} = write_graph_engine($dir);
	local $ENV{FAKE_ENGINE_ARGS} = "$dir/args.log";
	local $ENV{FAKE_ENGINE_ENV}  = "$dir/env.log";
	local $ENV{FAKE_ENGINE_QUIT} = "$dir/quit.log";
	local $ENV{FAKE_ENGINE_SYSTEM} = 'capturing';

	my $sup = start_supervisor(
		args => ['--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);

	my $cut = wait_for(sub {
		read_text("$dir/pwlink.log") =~ /^-d alsa_playback\.jawn-audio:output_FL jawn_system:playback_FL$/m;
	}, 15);
	ok($cut, 'the engine output is cut away from the sink it captures')
		or diag('log: ' . read_text("$dir/supervisor.log"));
	like(read_text("$dir/supervisor.log"),
		qr/engine's output .* is linked into jawn_system:playback_FL/s,
		'and the log names the loop');

	my $ended = wait_for(sub { -s "$dir/quit.log" }, 15);
	ok($ended, 'a loop that re-forms ends the engine')
		or diag('log: ' . read_text("$dir/supervisor.log"));

	my $code = stop_supervisor($sup);
	is($code, 0, 'the supervisor still stops cleanly');
	# The supervisor's stdout is buffered until it exits (or shells out), so read
	# the re-form line after the clean stop rather than the moment `quit` lands.
	like(read_text("$dir/supervisor.log"), qr/loop into jawn_system re-formed/,
		'and says the loop came back');
}

# A target that cannot be resolved is refused before a child starts. `default`
# after the switch is the mix sink, so an engine given it would loop.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president", "$dir/bin");
	local $ENV{HOME} = $home;
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $ENV{FAKE_PACTL_DIR} = $dir;
	delete $ENV{JAWNOS_AUDIO_SYSTEM_DEVICE};

	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":1,"plan":{"sources":[],"buses":[],'
		. '"sinks":[{"id":"out","kind":"interface"}],"routes":[]},'
		. '"backend":"pipewire","device":"default"}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;

	open(my $sfh, '>', "$dir/sinks") or die "sinks: $!";
	print {$sfh} "0\talsa_output.real\tmodule-alsa-card\ts16le 2ch 48000Hz\n"
		. "1\tjawn_system\tmodule-null-sink\ts16le 2ch 48000Hz\n";
	close $sfh;
	open(my $dfh, '>', "$dir/default") or die "default: $!";
	print {$dfh} "jawn_system\n";
	close $dfh;
	write_graph_pactl($dir);
	write_graph_link($dir);

	local $ENV{JAWNOS_AUDIO_BINARY} = write_graph_engine($dir);
	local $ENV{FAKE_ENGINE_ARGS} = "$dir/args.log";
	local $ENV{FAKE_ENGINE_ENV}  = "$dir/env.log";
	local $ENV{FAKE_ENGINE_QUIT} = "$dir/quit.log";

	my $sup = start_supervisor(
		args => [
			'--socket', "$dir/audio.sock",
			'--backend', 'pipewire',
			'--device', 'default',
			'--system-device', 'jawn_system.monitor',
		],
		log => "$dir/supervisor.log",
	);

	my $refused = wait_for(sub {
		read_text("$dir/supervisor.log") =~ /not starting an engine that would play into its own capture/;
	}, 10);
	ok($refused, 'a default target beside the captured sink is refused')
		or diag('log: ' . read_text("$dir/supervisor.log"));
	ok(!-s "$dir/args.log", 'and no engine was started')
		or diag('args: ' . read_text("$dir/args.log"));

	my $code = stop_supervisor($sup);
	is($code, 0, 'the refusing supervisor stops cleanly');
}

# --- the engine's block follows the plan's mode -------------------------------
# A duplex plan routes a local input, which is the armed state a monitored take
# needs the live block for; a playback plan cannot hear 4 ms, so it runs the
# relaxed one and wakes about a quarter as often. The old 96/384 studio pair is
# now explicit-only. A peer, player, device or handset source is not a live
# input: it needs no card capture, so it takes the playback block too.
{
	my $playback = '{"manage":0,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]}}';
	my $duplex = '{"manage":0,"plan":{"sources":[{"id":"gtr","kind":"input","channel":0}],'
		. '"buses":[{"id":"house"}],"sinks":[],"routes":[{"from":"gtr","to":"house"}]}}';
	# A peer source is another machine's input on the uplink, not this card's
	# capture, exactly as `Patchbay::wants_input` treats it.
	my $peer = '{"manage":0,"plan":{"sources":[{"id":"far","kind":"peer","channel":0}],'
		. '"buses":[{"id":"house"}],"sinks":[],"routes":[{"from":"far","to":"house"}]}}';

	my ( $args, $status ) = block_for_plan($playback);
	like($args, qr/--period 256 --buffer 1024/,
		'a playback-only plan runs the relaxed block')
		or diag("args: $args");
	is($status->{'period'}, 256, 'and the status reports the relaxed period') if $status;
	is($status->{'buffer'}, 1024, 'with the relaxed buffer') if $status;

	my ($peer_args) = block_for_plan($peer);
	like($peer_args, qr/--period 256 --buffer 1024/,
		'a peer source is not a live input and runs the relaxed block')
		or diag("args: $peer_args");

	my ($duplex_args) = block_for_plan($duplex);
	like($duplex_args, qr/--period 192 --buffer 768/,
		'a plan with a live input runs the live block') or diag("args: $duplex_args");

	# A PipeWire engine writes through pipewire-alsa into the server's graph,
	# not the card. At a small period the graph runs a small quantum and a server
	# reconfiguration loses the stream with EIO; the relaxed block is stable.
	my ($pw_duplex_args) = block_for_plan( $duplex, backend => 'pipewire' );
	like($pw_duplex_args, qr/--period 256 --buffer 1024/,
		'a PipeWire duplex plan asks for the relaxed block the server can keep')
		or diag("args: $pw_duplex_args");

	my ($alsa_duplex_args) = block_for_plan( $duplex, backend => 'alsa' );
	like($alsa_duplex_args, qr/--period 192 --buffer 768/,
		'while an ALSA live-input plan runs the live block')
		or diag("args: $alsa_duplex_args");

	my ($pinned_args) = block_for_plan( $playback, period => 128, buffer => 512 );
	like($pinned_args, qr/--period 128 --buffer 512/,
		'JAWNOS_AUDIO_PERIOD and JAWNOS_AUDIO_BUFFER beat the plan')
		or diag("args: $pinned_args");

	my ($one_knob_args) = block_for_plan( $playback, buffer => 512 );
	like($one_knob_args, qr/--period 96 --buffer 512/,
		'one pinned knob keeps the low-latency period, so the pair stays valid')
		or diag("args: $one_knob_args");

	# 96/384 is the documented low-latency ask: naming both pins it exactly.
	my ($low_latency_args) = block_for_plan( $duplex, period => 96, buffer => 384 );
	like($low_latency_args, qr/--period 96 --buffer 384/,
		'an explicit 96/384 low-latency pair still wins')
		or diag("args: $low_latency_args");

	my ($bare_args) = block_for_plan(undef);
	like($bare_args, qr/--period 256 --buffer 1024/,
		'with no saved plan at all there is no live input: the playback block applies')
		or diag("args: $bare_args");
}

# --- a plan that flips mode asks the engine to restart on the new block ------
# The pair is chosen at spawn, so without this check a plan that turned duplex
# kept the relaxed block until something else happened to restart the engine.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	local $ENV{HOME} = $home;
	my $plan = "$dir/audio-plan.json";
	open(my $pfh, '>', $plan) or die "plan: $!";
	print {$pfh} '{"manage":0,"plan":{"sources":[{"id":"gtr","kind":"input","channel":0}],'
		. '"buses":[{"id":"house"}],"sinks":[],"routes":[{"from":"gtr","to":"house"}]}}';
	close $pfh;
	local $ENV{JAWNOS_AUDIO_PLAN} = $plan;
	local $ENV{AUDIO_TEST_QUIT}   = "$dir/quit.log";
	# An engine that reports the relaxed block the old plan would have chosen:
	# the supervisor must notice the duplex plan asks for the studio one.
	local $ENV{JAWNOS_AUDIO_BINARY} = write_script("$dir/relaxed-engine", <<'ENGINE');
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use JSON::PP ();
my %arg;
for (my $i = 0; $i < @ARGV; $i++) { $arg{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] =~ /^--/; }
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
	print {$client} "{\"ok\":true,\"take\":0,\"state\":\"idle\",\"backend\":\"null\","
		. "\"device\":\"hw:9,9\",\"period\":256,\"buffer\":1024}\n";
	close $client;
}
close $listener;
unlink $arg{'--socket'};
ENGINE

	my $sup = start_supervisor(
		args => ['--backend', 'null', '--device', 'hw:9,9', '--socket', "$dir/audio.sock"],
		log  => "$dir/supervisor.log",
	);
	my $asked = wait_for(sub { -s "$ENV{AUDIO_TEST_QUIT}" }, 15);
	ok($asked, 'the engine on the relaxed block is asked to restart when the plan turns duplex')
		or diag('supervisor: ' . (-s "$dir/supervisor.log" ? read_text("$dir/supervisor.log") : '(none)'));
	# The supervisor's stdout is block-buffered when it is redirected, so the note
	# is only guaranteed on disk once it has stopped and flushed.
	my $code = stop_supervisor($sup);
	is($code, 0, 'the flipping supervisor stops cleanly');
	like(read_text("$dir/supervisor.log"),
		qr/the engine runs 256\/1024; the saved plan asks for 192\/768/,
		'and the log names the pair the plan asks for');
}

# --- the staged binary is a build artifact ------------------------------------
my $audio_src = read_text($audio);
like($audio_src, qr/sub ensure_engine_fresh/,
	'the supervisor checks the staged engine before spawning');
like($audio_src, qr/build_engine\.pl.*--if-stale/s,
	'through the one stale check');
like($audio_src, qr/ensure_engine_fresh\(\);[\s\S]*?unless \(-f \$binary/,
	'before the missing-binary check, so the first run can build it');
like($audio_src, qr/return if defined \$given\{'binary'\}[\s\S]*?JAWNOS_AUDIO_BINARY/,
	'a hand-run supervisor never rebuilds a binary it was given');
like($audio_src, qr/my \$BUILD_TIMEOUT\s+= 600;/,
	'the engine build wait is bounded at 600 seconds');
like($audio_src, qr/sub kill_build_child[\s\S]*?kill 'TERM', -\$pid, \$pid[\s\S]*?kill 'KILL', -\$pid, \$pid/,
	'a wedged build child and its group get TERM then KILL');
like($audio_src, qr/engine build did not finish[\s\S]*?\$\{BUILD_TIMEOUT\}s; killed it/,
	'and the expiry is logged instead of freezing the supervisor');

# An orphan the socket cannot reach is taken down by the same ladder as our own
# child, and only after its identity is read again; a spawn it refuses is a
# retry with a reason, never the end of the supervisor.
like($audio_src, qr/sub terminate_orphan[\s\S]*?kill 'TERM', \$pid[\s\S]*?kill 'KILL', \$pid/,
	'an identified orphan gets TERM, then KILL');
like($audio_src, qr/sub still_orphan[\s\S]*?runs_binary[\s\S]*?serves_socket/,
	'after its identity is read again');
like($audio_src,
	qr/\$last_exit = \$spawn_refused[\s\S]*?write_status\(\);[\s\S]*?\$next_start = time \+ \$MISSING_RETRY/,
	'a refused spawn is recorded and retried, not an exit');


done_testing();

# tests-for: perl/Audio.pl lib/JawnOS/Audio/SystemMix.pm
# covers:    the supervisor's plan -> period/buffer choice: a plan with a live
#            input runs the live block (192/768), while a playback, peer,
#            player, device or handset plan - and no plan at all - runs the
#            relaxed block (256/1024). A PipeWire plan keeps 256/1024 whatever
#            it captures. An explicit --period/--buffer (or JAWNOS_AUDIO_PERIOD
#            / JAWNOS_AUDIO_BUFFER) still wins, one pinned knob keeps the
#            96/384 low-latency pairing floor, and naming both restores that
#            pair for a card and machine that hold it.

use strict;
use warnings;

use FindBin;
use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX ();
use Test::More;
use Time::HiRes qw(sleep time);

# The supervisor test models an interface with no pactl on a machine that may
# have a real sound card: the card-mixer hold must never touch it, and the
# fallback probe never runs because every case pins a backend flag.
local $ENV{JAWNOS_AUDIO_SKIP_CARD_MIXER} = 1;
local $ENV{JAWNOS_ASOUND_DIR} = tempdir(CLEANUP => 1);
delete $ENV{XDG_STATE_HOME};

# FindBin, not RepoSource or Probe: the pre-push guard compiles a new test in a
# scratch directory, so every path here comes from this file or a tempdir.
my $root  = abs_path("$FindBin::Bin/..");
my $audio = "$root/perl/Audio.pl";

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
	print {$fh} "#!/usr/bin/env perl\nuse strict;\nuse warnings;\n$body\n";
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

sub stop_supervisor {
	my ($pid) = @_;
	return undef unless defined $pid && kill(0, $pid);
	kill 'TERM', $pid;
	my $done = wait_for(sub {
		return waitpid($pid, POSIX::WNOHANG()) == $pid ? 1 : 0;
	}, 10);
	unless ($done) {
		kill 'KILL', $pid;
		waitpid($pid, 0);
		return undef;
	}
	return $? >> 8;
}

# Spawn one supervisor against a saved plan and return the engine's argv and the
# status file. The backend flag pins the fallback probe so the answer does not
# depend on whether this test box has a sound server.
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
		args => [
			'--socket',  "$dir/audio.sock",
			'--backend', $opt{'backend'} // 'null',
			'--device',  'hw:9,9',
		],
		log => "$dir/supervisor.log",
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

my $playback = '{"manage":0,"plan":{"sources":[],"buses":[],"sinks":[],"routes":[]}}';
my $live = '{"manage":0,"plan":{"sources":[{"id":"gtr","kind":"input","channel":0}],'
	. '"buses":[{"id":"house"}],"sinks":[],"routes":[{"from":"gtr","to":"house"}]}}';
# A peer is another machine's input on the uplink, not this card's capture.
my $peer = '{"manage":0,"plan":{"sources":[{"id":"far","kind":"peer","channel":0}],'
	. '"buses":[{"id":"house"}],"sinks":[],"routes":[{"from":"far","to":"house"}]}}';

# --- the plan chooses the pair ------------------------------------------------
{
	my ( $args, $status ) = block_for_plan( $playback, backend => 'alsa' );
	like($args, qr/--period 256 --buffer 1024/,
		'a playback-only plan runs the relaxed block') or diag("args: $args");
	is($status->{'period'}, 256, 'and the status records the period') if $status;
	is($status->{'buffer'}, 1024, 'with the relaxed buffer') if $status;
}
{
	my ( $args, $status ) = block_for_plan( $live, backend => 'alsa' );
	like($args, qr/--period 192 --buffer 768/,
		'a plan with a live input runs the live block') or diag("args: $args");
	is($status->{'period'}, 192, 'and the status records the live period') if $status;
	is($status->{'buffer'}, 768, 'with the live buffer') if $status;
}
{
	my ($args) = block_for_plan( $peer, backend => 'alsa' );
	like($args, qr/--period 256 --buffer 1024/,
		'a peer source is not a live input, so the relaxed block applies')
		or diag("args: $args");
}
{
	my ($args) = block_for_plan( undef, backend => 'alsa' );
	like($args, qr/--period 256 --buffer 1024/,
		'no saved plan is no live input: the relaxed block applies')
		or diag("args: $args");
}

# --- PipeWire keeps the server's quantum -------------------------------------
{
	my ($args) = block_for_plan( $live, backend => 'pipewire' );
	like($args, qr/--period 256 --buffer 1024/,
		'a PipeWire plan keeps the relaxed block even with a live input')
		or diag("args: $args");
}

# --- an explicit pair still wins ---------------------------------------------
{
	my ($args) = block_for_plan( $live, backend => 'alsa', period => 128, buffer => 512 );
	like($args, qr/--period 128 --buffer 512/,
		'JAWNOS_AUDIO_PERIOD/JAWNOS_AUDIO_BUFFER beat the plan')
		or diag("args: $args");
}
{
	my ($args) = block_for_plan( $live, backend => 'alsa', buffer => 512 );
	like($args, qr/--period 96 --buffer 512/,
		'one pinned knob keeps the 96/384 low-latency pairing floor')
		or diag("args: $args");
}
{
	# The documented low-latency ask: naming both restores the old pair exactly.
	my ($args) = block_for_plan( $live, backend => 'alsa', period => 96, buffer => 384 );
	like($args, qr/--period 96 --buffer 384/,
		'an explicit 96/384 low-latency pair still wins')
		or diag("args: $args");
}

done_testing();

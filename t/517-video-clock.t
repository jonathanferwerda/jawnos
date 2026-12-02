# tests-for: perl/Video.pl lib/JawnOS/Video/Clock.pm
# covers:    the audio master clock feed: the sample read out of an audio
#            transport status (an explicit sample, a seconds position with a
#            rate, and no position at all), the output-queue latency it
#            subtracts (buffer + period, or an explicit latency), the clock and
#            clear commands, and
#            a supervisor that forwards a playing transport's sample, clears
#            it when the audio engine goes away, and is never held by a silent
#            one.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX ();
use Socket qw(SOCK_STREAM);
use Test::More;
use Time::HiRes qw(sleep time);

use JawnOS::Video::Clock;

my $root = abs_path("$FindBin::Bin/..");

# --- the pure helpers ---------------------------------------------------------
{
	my ($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		master_sample => 96000, rate => 48000,
	});
	is($sample, 96000, 'an explicit master_sample is used as the clock');
	is($rate, 48000, 'and its rate is carried');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		position => 2.5, rate => 48000,
	});
	is($sample, 120000, 'a seconds position is converted at the status rate');
	is($rate, 48000, 'with that rate');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({ position => 1.5 });
	is($sample, 72000, 'a missing rate uses the engine default');
	is($rate, 48000, 'which is 48 kHz');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		transport => { master_sample => 4800, rate => 44100 },
	});
	is($sample, 4800, 'a nested transport object is read');
	is($rate, 44100, 'at its own rate');

	my @none = JawnOS::Video::Clock::clock_sample({ state => 'stopped' });
	is(scalar @none, 0, 'a status with no position yields no sample');
	@none = JawnOS::Video::Clock::clock_sample('not a hash');
	is(scalar @none, 0, 'and neither does a non-hash');

	# The device queue is ahead of the speaker; the picture follows the sound.
	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		master_sample => 96000, rate => 48000, buffer => 256, period => 64,
	});
	is($sample, 96000 - 320, 'the device buffer and period are removed from the clock');
	is($rate, 48000, 'with the same rate');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		position => 2.5, rate => 48000, latency_frames => 480,
	});
	is($sample, 120000 - 480, 'an explicit latency_frames is removed');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		position => 2.5, rate => 48000, latency_ms => 10,
	});
	is($sample, 120000 - 480, 'an explicit latency_ms is converted at the status rate');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		master_sample => 100, rate => 48000, latency_frames => 1000,
	});
	is($sample, 0, 'a latency longer than the position saturates at zero');

	($sample, $rate) = JawnOS::Video::Clock::clock_sample({
		transport => { master_sample => 4800, rate => 44100, buffer => 128, period => 32 },
	});
	is($sample, 4800 - 160, 'a nested transport subtracts its own queue');
	is($rate, 44100, 'at its own rate');

	my $command = JawnOS::Video::Clock::clock_command(96000, 48000);
	is_deeply(
		$command,
		{ cmd => 'video', action => 'clock', master_sample => 96000, rate => 48000 },
		'the clock command carries the sample and the rate'
	);

	my $clear = JawnOS::Video::Clock::clock_command();
	is_deeply($clear, { cmd => 'video', action => 'clock' },
		'the clear command is the action alone');
	ok(!exists $clear->{'master_sample'}, 'with no master_sample to follow');
}

# --- a fake supervisor world --------------------------------------------------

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

sub start_supervisor {
	my (%opt) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open(my $log, '>>', $opt{'log'}) or POSIX::_exit(111);
		open(STDOUT, '>&', $log) or POSIX::_exit(111);
		open(STDERR, '>&', $log) or POSIX::_exit(111);
		exec $^X, "$root/perl/Video.pl", @{ $opt{'args'} || [] } or POSIX::_exit(127);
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

# A stand-in for the video engine: every command answers ok, and every request
# is appended to the log so the test can read back the clock commands.
sub start_fake_video {
	my ($path, $ready, $log) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $listener = IO::Socket::UNIX->new(
			Local  => $path,
			Type   => SOCK_STREAM,
			Listen => 8,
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
			print {$client} '{"ok":1,"running":true}' . "\n";
			close $client;
		}
		POSIX::_exit(0);
	}
	push @children, $pid;
	return $pid;
}

# A stand-in for the audio engine. A transport status names a playing
# transport at `position` seconds and `rate` Hz; with `silent` it reads the
# request, keeps the connection open and never answers, so the supervisor's
# bounded read is the only thing that can release it.
sub start_fake_audio {
	my ($path, $ready, $log, $position, $rate, $silent) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $listener = IO::Socket::UNIX->new(
			Local  => $path,
			Type   => SOCK_STREAM,
			Listen => 8,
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
				if ($silent) {
					sleep 300;
					close $client;
					next;
				}
				print {$client} JSON::PP->new->encode({
					ok        => 1,
					transport => {
						state    => 'playing',
						position => $position,
						rate     => $rate,
					},
				}) . "\n";
			}
			close $client;
		}
		POSIX::_exit(0);
	}
	push @children, $pid;
	return $pid;
}

# The clock commands the video engine actually saw, oldest first.
sub clock_requests {
	my ($path) = @_;
	my @out;
	for my $line (split /\n/, read_text($path)) {
		next unless length $line;
		my $req = eval { JSON::PP->new->decode($line) };
		next unless ref $req eq 'HASH';
		next unless ($req->{'cmd'} // '') eq 'video';
		next unless ($req->{'action'} // '') eq 'clock';
		push @out, $req;
	}
	return \@out;
}

sub sandbox {
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");
	return ($dir, $home, "$home/.president/video.json");
}

# --- a playing transport is forwarded as the master clock ---------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	local $ENV{JAWNOS_AUDIO_SOCKET} = "$dir/audio.sock";
	# A missing binary makes a wrong spawn visible: adoption is what runs.
	local $ENV{JAWNOS_VIDEO_BINARY} = "$dir/should-not-run";
	my $vready = "$dir/video.ready";
	my $vlog   = "$dir/video.log";
	my $aready = "$dir/audio.ready";
	my $alog   = "$dir/audio.log";

	my $video = start_fake_video("$dir/video.sock", $vready, $vlog);
	my $audio = start_fake_audio("$dir/audio.sock", $aready, $alog, 2.5, 48000, 0);
	ok(wait_for(sub { -s $vready && -s $aready }, 5), 'the fake engines listen');

	my $sup = start_supervisor(args => [], log => "$dir/supervisor.log", status => $status);
	my $adopted = wait_for(sub {
		my $got = read_status($status);
		return $got && $got->{'adopted'} ? $got : 0;
	}, 10);
	ok($adopted, 'the supervisor adopts the fake video engine');

	my $clocked = wait_for(sub {
		return scalar grep {
			defined $_->{'master_sample'}
				&& $_->{'master_sample'} == 120000
				&& defined $_->{'rate'}
				&& $_->{'rate'} == 48000
		} @{ clock_requests($vlog) };
	}, 10);
	ok($clocked, 'the playing transport position is sent as master_sample 120000 at 48000');

	# The audio engine goes away. The worker must be told to fall back to wall.
	kill 'KILL', $audio;
	waitpid($audio, 0);
	unlink "$dir/audio.sock";
	my $cleared = wait_for(sub {
		return scalar grep { !exists $_->{'master_sample'} } @{ clock_requests($vlog) };
	}, 10);
	ok($cleared, 'an absent audio engine sends the clear form');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly after the clock feed');

	kill 'KILL', $video;
	waitpid($video, 0);
}

# --- a silent audio engine is bounded, not a hang -----------------------------
{
	my ($dir, $home, $status) = sandbox();
	local $ENV{HOME}                = $home;
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/video.sock";
	local $ENV{JAWNOS_AUDIO_SOCKET} = "$dir/audio.sock";
	local $ENV{JAWNOS_VIDEO_BINARY} = "$dir/should-not-run";
	my $vready = "$dir/video.ready";
	my $vlog   = "$dir/video.log";
	my $aready = "$dir/audio.ready";
	my $alog   = "$dir/audio.log";

	my $video = start_fake_video("$dir/video.sock", $vready, $vlog);
	my $audio = start_fake_audio("$dir/audio.sock", $aready, $alog, 0, 48000, 1);
	ok(wait_for(sub { -s $vready && -s $aready }, 5), 'the silent fake engines listen');

	my $sup = start_supervisor(args => [], log => "$dir/supervisor.log", status => $status);
	ok(wait_for(sub {
		my $got = read_status($status);
		return $got && $got->{'adopted'} ? $got : 0;
	}, 10), 'the supervisor adopts while the audio engine is silent');

	# Past at least one full one-second audio read, so a TERM lands inside it.
	sleep 1.6;
	my $began   = time;
	my $stopped = stop_supervisor($sup);
	my $elapsed = time - $began;
	is($stopped, 0, 'a silent audio engine does not stop the supervisor');
	cmp_ok($elapsed, '<', 5, "and the bounded read lets TERM through (${elapsed}s)");

	kill 'KILL', $video;
	waitpid($video, 0);
	kill 'KILL', $audio;
	waitpid($audio, 0);
}

done_testing;

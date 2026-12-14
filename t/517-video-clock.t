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

	# --- what the supervisor sends for a video program ----------------------
	my $playing = { ok => 1, transport => { state => 'playing', position => 2.5, rate => 48000 } };
	my $stopped = { ok => 1, transport => { state => 'stopped', position => 2.5, rate => 48000 } };
	my $video_only = { ok => 1, sinks => [ { name => 'stream', port => 40443 } ], mux_audio => 0 };
	my $browser = { ok => 1, sinks => [ { name => 'stream', port => 40443 } ], mux_audio => 1 };
	my $preview = { ok => 1, sinks => [ { name => 'preview', port => 40444 } ] };

	my $feed = JawnOS::Video::Clock::clock_feed($playing, $video_only, '');
	is($feed->{'send'}, 'clock', 'a video-only stream follows a playing master');
	is($feed->{'command'}{'master_sample'}, 120000, 'with the expected sample');
	is($feed->{'command'}{'rate'}, 48000, 'and its rate');

	$feed = JawnOS::Video::Clock::clock_feed($playing, $browser, 'clock');
	is($feed->{'send'}, 'skip', 'a browser-audio stream keeps its own clock');
	ok(!exists $feed->{'command'}, 'and sends neither a sample nor a clear');

	$feed = JawnOS::Video::Clock::clock_feed($playing, $preview, '');
	is($feed->{'send'}, 'clock', 'a non-stream program still follows the master');

	$feed = JawnOS::Video::Clock::clock_feed($stopped, $video_only, 'clock');
	is($feed->{'send'}, 'clear', 'a stopped master clears the clock');
	ok(!exists $feed->{'command'}{'master_sample'}, 'rather than freezing on its resting position');

	$feed = JawnOS::Video::Clock::clock_feed($stopped, $video_only, 'clear');
	is($feed->{'send'}, 'skip', 'a second clear is not sent');

	my $moved = { ok => 1, transport => { state => 'playing', position => 5, rate => 48000 } };
	$feed = JawnOS::Video::Clock::clock_feed($moved, $video_only, 'clear');
	is($feed->{'send'}, 'clock', 'after a clear the next valid master is fed');
	is($feed->{'command'}{'master_sample'}, 240000,
		'with the new position, not the one the clear replaced');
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
# is appended to the log so the test can read back the clock commands. With a
# `$status_file`, its contents are the status reply, so a test can move a run
# between a muxed stream and a video-only one, or stop the audio master.
sub start_fake_video {
	my ($path, $ready, $log, $status_file) = @_;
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
			my $reply = '{"ok":1,"running":true}';
			if (defined $status_file && -e $status_file) {
				my $text = read_text($status_file);
				$text =~ s/\s+\z//;
				$reply = $text if length $text;
			}
			print {$client} $reply . "\n";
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
	my ($path, $ready, $log, $position, $rate, $silent, $status_file) = @_;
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
				my $reply;
				if (defined $status_file && -e $status_file) {
					my $text = read_text($status_file);
					$text =~ s/\s+\z//;
					$reply = $text if length $text;
				}
				$reply //= JSON::PP->new->encode({
					ok        => 1,
					transport => {
						state    => 'playing',
						position => $position,
						rate     => $rate,
					},
				});
				print {$client} $reply . "\n";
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

# --- a video-only stream follows the audio master, a muxed one does not ------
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
	my $vstatus = "$dir/video.status.json";
	my $astatus = "$dir/audio.status.json";
	my $json = JSON::PP->new;
	my $write_status = sub {
		my ($path, $value) = @_;
		open my $fh, '>', $path or die "write $path: $!";
		print {$fh} $json->encode($value), "\n";
		close $fh;
	};
	my $video_run = sub {
		my ($mux) = @_;
		$write_status->($vstatus, {
			ok        => 1,
			running   => 1,
			frames    => 5,
			sinks     => [ { name => 'stream', port => 40443 } ],
			mux_audio => $mux ? 1 : 0,
		});
	};
	my $audio_run = sub {
		my ($state, $position) = @_;
		$write_status->($astatus, {
			ok        => 1,
			transport => {
				state    => $state,
				position => $position,
				rate     => 48000,
			},
		});
	};

	$video_run->(0);
	$audio_run->('playing', 2.5);
	my $video = start_fake_video("$dir/video.sock", $vready, $vlog, $vstatus);
	my $audio = start_fake_audio("$dir/audio.sock", $aready, $alog, 0, 48000, 0, $astatus);
	ok(wait_for(sub { -s $vready && -s $aready }, 5), 'the status-file engines listen');

	my $sup = start_supervisor(args => [], log => "$dir/supervisor.log", status => $status);
	ok(wait_for(sub {
		my $got = read_status($status);
		return $got && $got->{'adopted'} ? $got : 0;
	}, 10), 'the supervisor adopts the video-only run');

	ok(wait_for(sub {
		return scalar grep {
			defined $_->{'master_sample'}
				&& $_->{'master_sample'} == 120000
				&& defined $_->{'rate'}
				&& $_->{'rate'} == 48000
		} @{ clock_requests($vlog) };
	}, 10), 'a video-only stream follows the playing master');

	# Browser audio: the stream muxes its own sound and Music owns the clock in
	# wall mode. Let one poll see the new status before counting.
	$video_run->(1);
	sleep 0.5;
	my $before = scalar @{ clock_requests($vlog) };
	sleep 0.9;
	is(scalar @{ clock_requests($vlog) }, $before,
		'a browser-audio stream sends no clock command');

	# Back to video-only; the master stops. The worker must be told to fall
	# back to wall rather than follow the stopped position.
	$video_run->(0);
	$audio_run->('stopped', 2.5);
	ok(wait_for(sub {
		return scalar grep { !exists $_->{'master_sample'} } @{ clock_requests($vlog) };
	}, 10), 'a stopped master clears the clock');

	# A fresh transport at a new second is fed, not the sample the clear
	# replaced. This is the seek/restart case the route used to fight.
	$audio_run->('playing', 5);
	ok(wait_for(sub {
		return scalar grep {
			defined $_->{'master_sample'} && $_->{'master_sample'} == 240000
		} @{ clock_requests($vlog) };
	}, 10), 'the next valid master is fed at its new position');

	my $stopped = stop_supervisor($sup);
	is($stopped, 0, 'the supervisor stops cleanly after the stream feed');

	kill 'KILL', $video;
	waitpid($video, 0);
	kill 'KILL', $audio;
	waitpid($audio, 0);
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

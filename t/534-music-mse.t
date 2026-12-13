# tests-for: perl/Music/04_music_websockets.pl perl/hooks.pl perl/help/topics_apps.pl lib/JawnOS/Video/Engine.pm
# covers:    the Music MSE websocket: an unapproved session is refused, a
#            non-media file is refused with the source helper's sentence, a hello
#            answers with the ffprobe probe frame and starts nothing, a start
#            checks the engine for a stale stream or a busy program, the plan /
#            seek / start order and the stream-sink status poll, a second start
#            while the run is up is ignored, the clock clear that releases a
#            nonzero start's pinned master (and the absence of a seek for a zero
#            start), the recurring clear after an in-place seek that stops on the
#            next fragment, the stream reply and the raw binary relay, an in-place
#            seek that keeps the run and the relay (no re-dial), a close that stops
#            the engine, a clean end that sends `end`, a clean end after a recovered
#            decoder restart that keeps a stale `last_error` (only `end_reason` tells
#            it apart), a close that carried no fragment (a wedged start) that sends
#            an error and never an `end`, a lost relay that sends an error, a busy engine that is left
#            alone, a stale stream run that is replaced, a live replan that keeps
#            the run, relay and stream id (read-ahead off), a read-ahead replan that
#            flushes the lead with an
#            in-place seek and a `flush` stream frame, a replan that reports
#            rebind (full rebuild plus a fresh stream), a
#            replan an old engine rejects (the same fallback, no error dialog), a
#            rebind replan whose client reports a parked zero (the stored
#            playhead survives, so the rebuild resumes there), the singleton
#            claimed before start (a stale finish cannot stop the fresh run; a
#            refused start releases it), a replan before start that only stores
#            the rack, and a missing engine that answers with a sentence. The
#            engine is a fake Unix socket and the sink is a fake TCP listener; no
#            jawn-video binary is required.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::INET;
use IO::Socket::UNIX;
use JSON::PP ();
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(time sleep);
use POSIX qw(_exit);

my $root = abs_path("$FindBin::Bin/..");

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

# --- a media file and the two containment answers ---------------------------
my $dir = tempdir(CLEANUP => 1);
my $video = "$dir/track.mp4";
open my $vfh, '>', $video or die "create $video: $!";
print {$vfh} "\0" x 128;
close $vfh;
my $video_abs = abs_path($video);

# The real source helper is used; only the media-root test is stubbed, so the
# route's validation is not replaced by a test double.
package subs;
our $media_allowed = 1;
sub media_path_allowed { return $media_allowed }
sub random_string_creator { return 'mse' . int(rand(1_000_000)) }

package main;

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package MseFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package MseFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return MseFakeRoutes->new(shift) }
}

$APP = MseFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# --- extraction cleanup: stale temps, per-key markers, a group signal --------
{
	my $cache = tempdir(CLEANUP => 1);
	my $old = "$cache/track-L-48000.wav.111";
	my $fresh = "$cache/track-L-48000.wav.222";
	my $final = "$cache/track-L-48000.wav";
	my $other = "$cache/notes.txt";
	for my $pair ([ $old, 'old' ], [ $fresh, 'new' ], [ $final, 'done' ], [ $other, 'x' ]) {
		open my $fh, '>', $pair->[0] or die "create $pair->[0]: $!";
		print {$fh} $pair->[1];
		close $fh;
	}
	local $Manager::music_video_audio_extract_max_age = 60;
	my $now = time;
	utime($now - 120, $now - 120, $old);
	utime($now, $now, $fresh);
	is(Manager::music_video_audio_extract_sweep($cache), 1,
		'the sweep removes one stale temp WAV');
	ok(!-e $old, 'an abandoned temp is gone');
	ok(-e $fresh, 'a fresh temp is kept');
	ok(-e $final, 'a completed cache is kept');
	ok(-e $other, 'an unrelated file is kept');
}

# --- a marker names a live extraction; a dead or old one is reclaimed --------
{
	my $dir = tempdir(CLEANUP => 1);
	my $marker = "$dir/track-L-48000.wav.extracting";
	local $Manager::music_video_audio_extract_max_age = 60;
	ok(Manager::music_video_audio_extract_marker_stale($marker),
		'a missing marker is stale');
	open my $fh, '>', $marker or die "create $marker: $!";
	print {$fh} "$$ ", time, "\n";
	close $fh;
	ok(!Manager::music_video_audio_extract_marker_stale($marker),
		'a marker naming this process is live');
	my $dead = fork();
	if (defined $dead && !$dead) { POSIX::_exit(0); }
	waitpid($dead, 0) if defined $dead;
	open $fh, '>', $marker or die "rewrite $marker: $!";
	print {$fh} "$dead ", time, "\n";
	close $fh;
	ok(Manager::music_video_audio_extract_marker_stale($marker),
		'a marker naming a reaped pid is stale');
	open $fh, '>', $marker or die "rewrite $marker: $!";
	print {$fh} "$$ ", time, "\n";
	close $fh;
	my $old = time - 120;
	utime($old, $old, $marker);
	ok(Manager::music_video_audio_extract_marker_stale($marker),
		'an old marker is stale even with a live pid');
}

# --- a live marker stops a second decode of the same key --------------------
{
	my $home = tempdir(CLEANUP => 1);
	local $ENV{HOME} = $home;
	my $media = "$home/clip.avi";
	open my $fh, '>', $media or die "create $media: $!";
	print {$fh} "\0" x 64;
	close $fh;
	my ($left, $right, $why) = Manager::music_video_audio_master_paths($media);
	is($why, undef, 'the cache paths resolve');
	my $marker = Manager::music_video_audio_extract_marker($left);
	open $fh, '>', $marker or die "create $marker: $!";
	print {$fh} "$$ ", time, "\n";
	close $fh;
	my ($l, $r, $second_why, $pid) = Manager::music_video_audio_master_extract($media);
	is($second_why, 'the source audio is already being extracted',
		'a live marker makes the second caller fall back');
	ok(!defined $pid, 'and forks no second decoder');
	ok(!-e $left, 'no WAV was written');
}

# --- the group signal reaches the grandchild --------------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $seen = "$dir/grandchild";
	my $pid = fork();
	if (!defined $pid) {
		fail('fork the group-signal child');
	} elsif (!$pid) {
		POSIX::setpgid(0, 0);
		my $grand = fork();
		if (!$grand) {
			open my $g, '>', $seen;
			print {$g} "$$\n";
			close $g;
			select undef, undef, undef, 30;
			POSIX::_exit(0);
		}
		select undef, undef, undef, 30;
		POSIX::_exit(0);
	}
	my $deadline = time + 5;
	until (-e $seen || time > $deadline) {
		select undef, undef, undef, 0.02;
	}
	ok(-e $seen, 'the grandchild of the extraction group started');
	my $grand = 0;
	if (open my $g, '<', $seen) { $grand = <$g>; close $g; }
	$grand = 0 + ($grand // 0);
	ok($grand > 0, 'the grandchild named its pid');
	ok(Manager::music_video_audio_extract_signal('KILL', $pid),
		'the whole extraction group is signalled');
	waitpid($pid, 0);
	for (1 .. 100) {
		last unless $grand > 0 && kill(0, $grand);
		select undef, undef, undef, 0.02;
	}
	ok($grand > 0 && !kill(0, $grand),
		'the grandchild died with the group, not just the wrapper');
}

# The probe reads a real file through ffprobe; this route test uses a 128-byte
# placeholder, so the facts are stubbed. The wire frame and the split from
# start are what this file proves; the probe itself is t/553.
{
	no warnings 'redefine';
	*Manager::music_video_probe = sub {
		my ($path) = @_;
		return undef unless defined $path && -f $path;
		return {
			container      => 'mp4',
			format         => 'mov,mp4,m4a,3gp,3g2,mj2',
			video_codec    => 'h264',
			audio_codec    => 'aac',
			width          => 1280,
			height         => 720,
			fps            => 24,
			duration       => 5,
			container_mime => 'video/mp4',
			video_mime     => 'video/mp4; codecs="avc1.42E01E"',
			audio_mime     => 'video/mp4; codecs="mp4a.40.2"',
		};
	};
}

# --- the stream port helper --------------------------------------------------
{
	is(Manager::studio_video_stream_port({
		ok    => 1,
		sinks => [
			{ name => 'preview', port => 1111 },
			{ name => 'stream',  port => 2222, format => 'fmp4' },
		],
	}), 2222, 'the stream port is read by name');

	is(Manager::studio_video_stream_port({
		ok    => 1,
		sinks => [ { name => 'preview', port => 1111 } ],
	}), 0, 'a preview alone has no stream port');

	is(Manager::studio_video_stream_port({ ok => 0, error => 'no engine' }), 0,
		'a stopped engine has no stream port');
	is(Manager::studio_video_stream_port(undef), 0, 'no status has no stream port');
	is(Manager::studio_video_stream_port({
		ok    => 1,
		sinks => [ { name => 'stream', port => 70000 } ],
	}), 0, 'an out-of-range stream port is refused');
}

# --- the stale-run check is by name, even before the port binds -------------
{
	ok(Manager::studio_video_has_stream_sink({
		ok => 1, sinks => [ { name => 'preview', port => 1111 }, { name => 'stream', port => 0 } ],
	}), 'a stream sink with no port yet still names a stale Music run');
	ok(!Manager::studio_video_has_stream_sink({
		ok => 1, sinks => [ { name => 'preview', port => 1111 }, { name => 'broadcast', port => 2222 } ],
	}), 'a preview and broadcast have no stream sink');
	ok(!Manager::studio_video_has_stream_sink({ ok => 0, error => 'no engine' }),
		'a stopped engine has no stream sink');
	ok(!Manager::studio_video_has_stream_sink(undef), 'no status has no stream sink');
}

# --- fake browser ------------------------------------------------------------
{
	package MseFakeTx;
	sub new { return bless { sent => [], write => '' }, shift }
	sub send {
		my ($self, $message) = @_;
		push @{ $self->{'sent'} }, $message;
		return 1;
	}
}
{
	package MseFakeController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			auth     => $args{'auth'},
			rendered => 0,
			handlers => {},
			finished => 0,
			tx       => MseFakeTx->new,
		}, $class;
	}
	sub session  { return $_[0]->{'auth'} }
	sub rendered { my ($self, $code) = @_; $self->{'rendered'} = $code; return $self }
	sub on       { my ($self, $event, $cb) = @_; $self->{'handlers'}{$event} = $cb; return $self }
	sub tx       { return $_[0]->{'tx'} }
	sub finish {
		my ($self) = @_;
		return $self if $self->{'finished'};
		$self->{'finished'} = 1;
		my $cb = $self->{'handlers'}{'finish'};
		$cb->($self) if $cb;
		return $self;
	}
}

package main;

sub sent_texts {
	my ($c) = @_;
	my @texts;
	for my $message (@{ $c->tx->{'sent'} }) {
		next unless defined $message->{'text'};
		my $decoded = eval { decode_json($message->{'text'}) };
		push @texts, ref $decoded eq 'HASH' ? $decoded : { malformed => $message->{'text'} };
	}
	return @texts;
}

sub sent_binaries {
	my ($c) = @_;
	return grep { defined $_->{'binary'} } @{ $c->tx->{'sent'} };
}

# Mojo's loop is the real one; these pump it for at most a few seconds so the
# poll timer, the loopback dial and the stream read each get a turn.
sub pump_until {
	my ($cond, $timeout) = @_;
	$timeout = 3 unless defined $timeout;
	my $deadline = time + $timeout;
	while (time < $deadline) {
		return 1 if $cond->();
		Mojo::IOLoop->one_tick(0.02);
	}
	return $cond->() ? 1 : 0;
}

# --- a fake engine on a Unix socket -----------------------------------------
my @children;
END {
	local $?;
	for my $pid (grep { defined && $_ > 0 } @children) {
		next unless kill(0, $pid);
		kill 'KILL', $pid;
		waitpid($pid, 0);
	}
}

sub start_engine {
	my (%opt) = @_;
	my $engine_dir = tempdir(CLEANUP => 1);
	my $path = "$engine_dir/video.sock";
	my $log  = "$engine_dir/commands.log";
	open my $touch, '>', $log or die "touch $log: $!";
	close $touch;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $listener = IO::Socket::UNIX->new(
			Type   => SOCK_STREAM,
			Local  => $path,
			Listen => 20,
		) or _exit(1);

		my $mode = $opt{'mode'} // 'fresh';
		my $port = $opt{'port'} // 1;
		# A live replan applied in place (`live`), one that needs a restart
		# (`rebind`), or an engine too old to know the action (anything else).
		my $replan = $opt{'replan'} // 'unsupported';
		my $running = ($mode eq 'busy' || $mode eq 'stale') ? 1 : 0;
		# `ends` reports one live status (the port poll) and then a finished
		# run, so a clean end-of-file close can be told from a lost relay.
		# `ends_recovered` is the same but leaves a stale `last_error` from a
		# recovered decoder restart, so only `end_reason` can tell it apart.
		my $run_until_status =
			($mode eq 'ends' || $mode eq 'ends_recovered') ? 0 : undef;

		while (1) {
			my $client = $listener->accept or next;
			my $line = <$client>;
			unless (defined $line) { close $client; next }
			chomp $line;
			my $request = eval { decode_json($line) } || {};

			open my $logfh, '>>', $log or _exit(1);
			print {$logfh} $line, "\n";
			close $logfh;

			my $action = $request->{'action'} // '';
			my $reply;
			if ($action eq 'status') {
				my $live = $running;
				if (($mode eq 'ends' || $mode eq 'ends_recovered')
					&& defined $run_until_status) {
					if ($run_until_status > 0) { $run_until_status--; }
					else { $live = 0; }
				}
				if ($live) {
					my $sinks = ($mode eq 'busy')
						? [ { name => 'preview', port => 1111 } ]
						: [ { name => 'stream', port => $port, format => 'fmp4' } ];
					$reply = { ok => 1, running => 1, sinks => $sinks };
				}
				else {
					$reply = { ok => 1, running => 0, sinks => [] };
					# A recovered restart leaves a stale error set; without
					# `end_reason` the finished-and-errored fallback would call
					# this clean end a fault.
					if ($mode eq 'ends_recovered') {
						$reply->{'last_error'} =
							'source error: restarted the decoder at 12000 ms';
						$reply->{'end_reason'} = 'eof';
					}
				}
			}
			elsif ($action eq 'plan') { $reply = { ok => 1 } }
			elsif ($action eq 'seek')  { $reply = { ok => 1 } }
			elsif ($action eq 'clock') { $reply = { ok => 1 } }
			elsif ($action eq 'start') {
				$running = 1;
				$run_until_status = 1
					if $mode eq 'ends' || $mode eq 'ends_recovered';
				$reply = { ok => 1, running => 1 };
			}
			elsif ($action eq 'stop')  { $running = 0; $reply = { ok => 1, running => 0 } }
			elsif ($action eq 'replan') {
				if ($replan eq 'live') { $reply = { ok => 1, rebind => 0, running => 1 } }
				elsif ($replan eq 'rebind') { $reply = { ok => 1, rebind => 1 } }
				else { $reply = { ok => 0, error => 'unknown action' } }
			}
			elsif ($action eq 'pause' || $action eq 'resume') {
				$reply = { ok => 1, running => $running, paused => ($action eq 'pause' ? 1 : 0) };
			}
			else { $reply = { ok => 0, error => 'unknown action' } }

			print {$client} encode_json($reply), "\n";
			close $client;
		}
		close $listener;
		_exit(0);
	}

	push @children, $pid;
	my $deadline = time + 3;
	until (-S $path) {
		last if time > $deadline;
		sleep 0.01;
	}
	die "fake engine did not listen on $path\n" unless -S $path;
	return ($path, $log, $pid);
}

sub engine_requests {
	my ($log) = @_;
	open my $fh, '<', $log or return ();
	local $/;
	my $text = <$fh>;
	close $fh;
	return map { eval { decode_json($_) } || {} } grep { length } split /\n/, $text // '';
}

sub engine_actions {
	my ($log) = @_;
	return map { $_->{'action'} // '' } engine_requests($log);
}

sub start_stream_server {
	my $listener = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1',
		LocalPort => 0,
		Listen    => 10,
		Proto     => 'tcp',
		ReuseAddr => 1,
	) or die "fake stream server: $!";
	return $listener;
}

sub accept_stream {
	my ($listener) = @_;
	my $select = IO::Select->new($listener);
	my $ready = pump_until(sub { scalar $select->can_read(0) }, 3);
	ok($ready, 'the loopback sink connection was dialled');
	return unless $ready;
	my $conn = $listener->accept;
	ok($conn, 'the fake sink accepted the manager');
	return $conn;
}

my $route = $APP->{routes}{'/manager/music/video/mse'};
ok(ref $route eq 'CODE', 'the MSE websocket route is registered');

# --- auth refusal ------------------------------------------------------------
{
	my ($path, $log) = start_engine(mode => 'fresh');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	my $c = MseFakeController->new(auth => undef);
	$route->($c);
	is($c->{'rendered'}, 403, 'an unapproved session is refused with 403');
	is(scalar engine_actions($log), 0, 'and the engine is never asked anything');
}

# --- a non-media file is refused with the source sentence --------------------
{
	my ($path, $log) = start_engine(mode => 'fresh');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 0 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	}));

	my @texts = sent_texts($c);
	is(scalar @texts, 1, 'one refusal sentence is sent');
	is($texts[0]{'type'}, 'error', 'it is an error frame');
	is($texts[0]{'error'}, 'the video source is outside the media folders',
		'the source helper names the reason');
	ok($c->{'finished'}, 'and the socket closes for the fallback');
	is(scalar engine_actions($log), 0, 'the engine is never planned');
}

# --- plan, seek, start, then the stream relay -------------------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 12.5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	}));

	# A hello validates and answers with the ffprobe facts; it starts nothing.
	my ($probe) = grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c);
	ok($probe, 'hello answers with a probe frame');
	is($probe->{'container'}, 'mp4', 'the probe names the container');
	is($probe->{'video_codec'}, 'h264', 'and the video codec');
	is($probe->{'video_mime'}, 'video/mp4; codecs="avc1.42E01E"',
		'with the video MIME the browser checks');
	is($probe->{'audio_mime'}, 'video/mp4; codecs="mp4a.40.2"',
		'and the audio MIME');
	is(scalar engine_actions($log), 0, 'hello never touches the engine');

	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));

	ok(pump_until(sub {
		my @texts = sent_texts($c);
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } @texts);
	}), 'the stream reply is sent once the sink port is known');

	my @texts = sent_texts($c);
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } @texts;
	is($stream->{'type'}, 'stream', 'the reply is a stream frame');
	is($stream->{'format'}, 'fmp4', 'it names fragmented MP4');
	is($stream->{'codec'}, 'avc1.42C01F', 'and the H.264 codec string');
	is($stream->{'audio_codec'}, 'mp4a.40.2', 'the stream carries the source audio as AAC');
	is($stream->{'mime'}, 'video/mp4; codecs="avc1.42C01F, mp4a.40.2"',
		'and the full video+audio MIME the SourceBuffer needs');
	is($stream->{'start'}, 12.5, 'with the playhead the browser sent');
	ok(($stream->{'stream'} // '') =~ /\S/, 'and a stream id');

	ok(pump_until(sub {
		return scalar(grep { ($_->{'action'} // '') eq 'clock' } engine_requests($log));
	}, 2), 'the relay open schedules the clock clears');
	my @requests = engine_requests($log);
	is_deeply([ map { $_->{'action'} } @requests[0 .. 5] ],
		[qw(status plan seek start status clock)],
		'the engine is asked status, plan, seek, start, status for the port, then a clock clear at relay open');
	ok(scalar(grep { ($_->{'action'} // '') eq 'clock' } @requests),
		'a nonzero start clears the pinned master once the relay opens');
	my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } @requests;
	is_deeply($plan->{'plan'}{'source'}, { kind => 'ffmpeg', path => $video_abs },
		'the plan names the Music file by its resolved path');
	is_deeply($plan->{'plan'}{'sinks'},
		[ { kind => 'stream', port => 0, format => 'fmp4' } ],
		'and asks for one fMP4 stream sink');
	is_deeply($plan->{'plan'}{'inserts'}, [], 'with no inserts of its own');
	ok(!exists $plan->{'plan'}{'geometry'}, 'and no geometry when the client sent none');
	ok(!exists $plan->{'plan'}{'timeline'}, 'nor a timeline');
	is($plan->{'plan'}{'max_height'}, 720,
		'a geometry-free plan is capped at the 720p stream height');
	is($plan->{'plan'}{'max_fps'}, 24,
		"and the hello's 24 fps caps the frame rate");
	my ($seek) = grep { ($_->{'action'} // '') eq 'seek' } @requests;
	is($seek->{'master_sample'}, 600000, 'the seek is int(time * 48000)');
	is($seek->{'rate'}, 48000, 'at 48 kHz');

	# A play asks whether this route's run is still up. The answer names the
	# announced stream and the sink this route dialled, so the browser can tell
	# a live run from a dead socket or a stream another program replaced.
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 7,
	}));
	my ($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	ok($state, 'a state ask is answered');
	is($state->{'seq'}, 7, 'the ask sequence is echoed');
	is($state->{'stream'}, $stream->{'stream'}, 'the answer names the announced stream');
	is($state->{'started'}, 1, 'the route has started the run');
	is($state->{'running'}, 1, 'the engine is running');
	is($state->{'owner'}, 1, 'this route still owns it');
	is($state->{'stream_sink'}, 1, 'and its stream sink is still there');

	# A second start while this route's run is up is ignored. (Clock clears
	# keep firing on their window meanwhile; they are not the start.)
	my $nonclock = sub { scalar(grep { $_ ne 'clock' } engine_actions($log)) };
	my $actions_up = $nonclock->();
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	Mojo::IOLoop->one_tick(0.02);
	is($nonclock->(), $actions_up,
		'a second start while the run is up is ignored');

	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "fmp4-chunk-one";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'the loopback bytes are relayed');
		my @binaries = sent_binaries($c);
		is($binaries[0]{'binary'}, 'fmp4-chunk-one', 'exact engine bytes, unreformatted');
	}

	# --- a seek keeps the run and the relay, and sends a new stream reply ---
	{
		my $before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		my $actions_before = scalar(engine_actions($log));
		$c->{'handlers'}{'text'}->($c, encode_json({
			type => 'control', action => 'seek', time => 30,
		}));
		ok(pump_until(sub {
			my $now = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
			return $now > $before;
		}), 'a seek sends a second stream reply');
		my @now = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		is($now[-1]{'start'}, 30, 'with the new playhead');

		my @actions = engine_actions($log);
		my @after = @actions[$actions_before .. $#actions];
		ok(scalar(grep { $_ eq 'seek' } @after),
			'a seek seeks the running worker in place');
		ok(!scalar(grep { $_ eq 'plan' || $_ eq 'stop' || $_ eq 'status' } @after),
			'with no status poll, stop or replan');
		is($after[1] // '', 'clock', 'a clock clear follows the seek at once');
		my @seeks = grep { ($_->{'action'} // '') eq 'seek' } engine_requests($log);
		is($seeks[-1]{'master_sample'}, 1440000, 'the in-place seek goes to int(30 * 48000)');

		# The engine keeps the loopback client across the seek, so the route
		# keeps its relay: no new connection is dialled, and the same socket
		# carries the new fragment.
		my $select = IO::Select->new($listener);
		is(scalar(@{[ $select->can_read(0.2) ]}), 0, 'the live relay is kept, not re-dialled');
		# The seek's clock clears repeat until the relay reads the new fragment;
		# pump the loop so the recurring clear fires, then prove the read stops it.
		my $clocks = sub { scalar(grep { ($_->{'action'} // '') eq 'clock' } engine_requests($log)) };
		my $clocks_before = $clocks->();
		pump_until(sub { $clocks->() > $clocks_before }, 0.6);
		cmp_ok($clocks->(), '>', $clocks_before,
			'the clock clear repeats while the new fragment is pending');

		if ($conn) {
			print {$conn} "fmp4-chunk-two";
			ok(pump_until(sub { scalar(sent_binaries($c)) >= 2 }), 'the same connection relays the new stream');
			my @binaries = sent_binaries($c);
			is($binaries[1]{'binary'}, 'fmp4-chunk-two', 'the same connection carries the new bytes');
			# The clears run their full window past the first fragment: that
			# fragment may precede the worker's seek application, and stopping
			# there left the master pinned (the 2026-12-12 stall).
			my $clocks_at_read = $clocks->();
			ok(pump_until(sub { $clocks->() > $clocks_at_read }, 1),
				'the clock clears keep running past the first fragment');
		}
	}

	# --- close stops the engine this route started -------------------------
	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'leaving stops the engine this route started');
}

# --- a zero start keeps the wall clock: no seek, and plan before start -------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	}));

	ok(scalar(grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c)),
		'hello answers with the probe before any start');
	is(scalar engine_actions($log), 0, 'hello starts nothing');

	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));

	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'a zero start still announces its stream');

	ok(pump_until(sub {
		return scalar(grep { $_ eq 'clock' } engine_actions($log));
	}, 2), 'the zero-start relay open schedules the clock clears');
	my @actions = engine_actions($log);
	is_deeply([ @actions[0 .. 4] ], [qw(status plan start status clock)],
		'a zero start plans, starts and clears the clock, with no seek');
	ok(!scalar(grep { $_ eq 'seek' } @actions), 'a fresh start at zero sends no seek');
	my ($plan_at, $start_at) = (-1, -1);
	for (my $i = 0; $i < @actions; $i++) {
		$plan_at = $i if $actions[$i] eq 'plan';
		$start_at = $i if $actions[$i] eq 'start';
	}
	cmp_ok($plan_at, '<', $start_at, 'the plan precedes the start');

	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'a zero start still stops the engine on leave');
}

# --- the hello's quality and fps cap the engine's work ----------------------
# 1080p is a ceiling, never an upscale; the engine still caps at the source.
# The announced H.264 level follows that ceiling (level 4.0 at 1080p), while a
# 720p source or a 720p quality keeps level 3.1.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };
	# This block proves the 1080p ceiling, so its probe reports a 1080-line
	# source rather than the file-wide 720-line stub.
	{
		no warnings 'redefine';
		local *Manager::music_video_probe = sub {
			my ($path) = @_;
			return undef unless defined $path && -f $path;
			return {
				container      => 'mp4',
				format         => 'mov,mp4,m4a,3gp,3g2,mj2',
				video_codec    => 'h264',
				audio_codec    => 'aac',
				width          => 1920,
				height         => 1080,
				fps            => 30,
				duration       => 5,
				container_mime => 'video/mp4',
				video_mime     => 'video/mp4; codecs="avc1.42E01E"',
				audio_mime     => 'video/mp4; codecs="mp4a.40.2"',
			};
		};

		my $c = MseFakeController->new(auth => 'approved');
		$route->($c);
		$c->{'handlers'}{'text'}->($c, encode_json({
			type => 'hello', file => $video, time => 0, playing => 1,
			rate => 1, width => 1920, height => 1080, fps => 30,
			quality => '1080p', enhance => {},
		}));
		$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
		ok(pump_until(sub {
			return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		}), 'a 1080p/30 hello starts');

		my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
		is($plan->{'plan'}{'max_height'}, 1080,
			'the selected 1080p caps the plan height');
		is($plan->{'plan'}{'max_fps'}, 30,
			'and the selected 30 fps caps the frame rate');

		my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		is($stream->{'codec'}, 'avc1.42C028',
			'a 1080p output announces H.264 level 4.0');
		is($stream->{'mime'}, 'video/mp4; codecs="avc1.42C028, mp4a.40.2"',
			'and the MIME matches the announced level');

		my $conn = accept_stream($listener);
		if ($conn) { binmode $conn; $conn->autoflush(1); }
		$c->{'handlers'}{'finish'}->($c);
	}
}

# --- the 4K and 8K tiers -----------------------------------------------------
# The tier maps to the plan's max_height; the engine caps it at the source. The
# announced level follows the resulting output height, so 2160 lines is level
# 5.1 (0x33) and 4320 lines is level 6.0 (0x3C).
for my $case (
	[ '2160p', 3840, 2160, 2160, 'avc1.42C033', '4K' ],
	[ '4320p', 7680, 4320, 4320, 'avc1.42C03C', '8K' ],
) {
	my ($quality, $width, $height, $want_h, $want_codec, $label) = @$case;
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };
	{
		no warnings 'redefine';
		local *Manager::music_video_probe = sub {
			my ($path) = @_;
			return undef unless defined $path && -f $path;
			return {
				container      => 'mp4',
				format         => 'mov,mp4,m4a,3gp,3g2,mj2',
				video_codec    => 'h264',
				audio_codec    => 'aac',
				width          => $width,
				height         => $height,
				fps            => 30,
				duration       => 5,
				container_mime => 'video/mp4',
				video_mime     => 'video/mp4; codecs="avc1.42E01E"',
				audio_mime     => 'video/mp4; codecs="mp4a.40.2"',
			};
		};

		my $c = MseFakeController->new(auth => 'approved');
		$route->($c);
		$c->{'handlers'}{'text'}->($c, encode_json({
			type => 'hello', file => $video, time => 0, playing => 1,
			rate => 1, width => $width, height => $height, fps => 30,
			quality => $quality, enhance => {},
		}));
		$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
		ok(pump_until(sub {
			return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		}), "a $quality hello starts");

		my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
		is($plan->{'plan'}{'max_height'}, $want_h,
			"the $label quality sends max_height $want_h");

		my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		is($stream->{'codec'}, $want_codec,
			"a $height-line $label output announces its H.264 level");
		is($stream->{'mime'}, "video/mp4; codecs=\"$want_codec, mp4a.40.2\"",
			"and the MIME matches the announced $label level");

		my $conn = accept_stream($listener);
		if ($conn) { binmode $conn; $conn->autoflush(1); }
		$c->{'handlers'}{'finish'}->($c);
	}
}

# A source smaller than the selected tier caps the announced level: 1080 lines
# at a 2160p quality is still out_h 1080, so level 4.0 (0x28), never the tier's
# 5.1. (At exactly 720 lines the ladder's `> 720` is false, so it announces
# 3.1.)
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };
	{
		no warnings 'redefine';
		local *Manager::music_video_probe = sub {
			my ($path) = @_;
			return undef unless defined $path && -f $path;
			return {
				container      => 'mp4',
				format         => 'mov,mp4,m4a,3gp,3g2,mj2',
				video_codec    => 'h264',
				audio_codec    => 'aac',
				width          => 1920,
				height         => 1080,
				fps            => 30,
				duration       => 5,
				container_mime => 'video/mp4',
				video_mime     => 'video/mp4; codecs="avc1.42E01E"',
				audio_mime     => 'video/mp4; codecs="mp4a.40.2"',
			};
		};

		my $c = MseFakeController->new(auth => 'approved');
		$route->($c);
		$c->{'handlers'}{'text'}->($c, encode_json({
			type => 'hello', file => $video, time => 0, playing => 1,
			rate => 1, width => 1920, height => 1080, fps => 30,
			quality => '2160p', enhance => {},
		}));
		$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
		ok(pump_until(sub {
			return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		}), 'a 2160p hello over a 1080-line source starts');

		my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
		is($plan->{'plan'}{'max_height'}, 2160,
			'the 4K tier still sends max_height 2160 for the engine to cap');

		my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		is($stream->{'codec'}, 'avc1.42C028',
			'a 1080-line source at 4K announces level 4.0 (out_h is the source)');

		my $conn = accept_stream($listener);
		if ($conn) { binmode $conn; $conn->autoflush(1); }
		$c->{'handlers'}{'finish'}->($c);
	}
}

# An unknown quality falls back to 720 and an fps outside 15/24/30 is ignored.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1920, height => 1080, fps => 60,
		quality => '4k', enhance => {},
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'an unknown quality/fps hello still starts');

	my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
	is($plan->{'plan'}{'max_height'}, 720,
		'an unknown quality falls back to 720');
	ok(!exists $plan->{'plan'}{'max_fps'},
		'an fps the player does not offer is not forwarded');

	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- pause idles the engine and resume keeps the same stream ----------------
# Neither tears down the relay, the port or the MediaSource, so the paused
# frame stays visible and a resume never seeks.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the run starts before a pause');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	my $streams_before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'pause', time => 12.5,
	}));
	my @all = engine_actions($log);
	my @after = @all[$actions_before .. $#all];
	is($after[0] // '', 'pause', 'pause reaches the engine');
	ok(!scalar(grep { $_ eq 'stop' || $_ eq 'plan' || $_ eq 'seek' || $_ eq 'start' } @after),
		'pause does not stop, re-plan, seek or restart');
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)), $streams_before,
		'pause sends no new stream frame');
	ok(!$c->{'finished'}, 'pause keeps the browser socket open');

	$actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'resume' }));
	@all = engine_actions($log);
	@after = @all[$actions_before .. $#all];
	is($after[0] // '', 'resume', 'resume reaches the engine');
	ok(!scalar(grep { $_ eq 'stop' || $_ eq 'plan' || $_ eq 'seek' || $_ eq 'start' } @after),
		'resume does not stop, re-plan, seek or restart');

	if ($conn) {
		my $before = scalar(sent_binaries($c));
		print {$conn} "fmp4-after-pause";
		ok(pump_until(sub { scalar(sent_binaries($c)) > $before }),
			'the same relay still carries bytes after pause and resume');
	}
	$c->{'handlers'}{'finish'}->($c);
}

# --- the client's video-effects plan reaches the engine ---------------------
# A hello may carry inserts, geometry and timeline; when the client sends them,
# the plan the route hands the engine carries them unchanged.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	my $fx = eval { decode_json(hello_json()) };
	$fx->{'inserts'}  = [ { name => 'bloom', bypass => 0, controls => { amount => 0.4 } } ];
	$fx->{'geometry'} = { ops => [ { kind => 'fit' } ] };
	$fx->{'timeline'} = { ops => [ { kind => 'fade', at => 0 } ] };
	$c->{'handlers'}{'text'}->($c, encode_json($fx));

	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the effects plan start announces its stream');

	my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
	is_deeply($plan->{'plan'}{'inserts'},
		[ { name => 'bloom', bypass => 0, controls => { amount => 0.4 } } ],
		"the hello's inserts reach the engine plan");
	is_deeply($plan->{'plan'}{'geometry'}, { ops => [ { kind => 'fit' } ] },
		'and its geometry');
	is_deeply($plan->{'plan'}{'timeline'}, { ops => [ { kind => 'fade', at => 0 } ] },
		'and its timeline');
	ok(!exists $plan->{'plan'}{'max_height'},
		'a geometry plan carries no height cap: its coordinates are source pixels');
	ok(!exists $plan->{'plan'}{'max_fps'},
		'and no fps cap when a timeline is present');

	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- a start carries a changed rack and overrides the hello ------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	my $fx = eval { decode_json(hello_json()) };
	$fx->{'inserts'}  = [ { name => 'bloom' } ];
	$fx->{'geometry'} = { ops => [ { kind => 'fit' } ] };
	$c->{'handlers'}{'text'}->($c, encode_json($fx));

	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start',
		inserts => [ { name => 'grain', bypass => 1 } ],
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'a start with a changed rack announces its stream');

	my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
	is_deeply($plan->{'plan'}{'inserts'}, [ { name => 'grain', bypass => 1 } ],
		"the start's inserts override the hello's");
	is_deeply($plan->{'plan'}{'geometry'}, { ops => [ { kind => 'fit' } ] },
		'a geometry the start omits is kept from the hello');
	ok(!exists $plan->{'plan'}{'max_height'},
		'and the kept geometry keeps the height cap out');

	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- a live replan keeps the run, relay and stream id (no read-ahead) --------
# A replan while the run is up asks the engine to change the effect chain in
# place. When it answers rebind 0 the browser keeps its MediaSource: no stop, no
# plan, no seek, no start, and no new `stream` frame. Read-ahead is off here;
# the next block covers the flush a read-ahead run needs.
{
	local $Manager::music_video_readahead_ms = 0;
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, replan => 'live');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the run starts and announces its stream');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	my $streams_before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'replan',
		inserts  => [ { name => 'sepia' } ],
		geometry => { ops => [ { kind => 'fit' } ] },
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'replanned' } sent_texts($c));
	}), 'a live replan answers with a replanned frame');
	my ($replanned) = grep { ($_->{'type'} // '') eq 'replanned' } sent_texts($c);
	is($replanned->{'rebind'}, 0, 'it reports no rebind');

	my @all = engine_actions($log);
	my @after = @all[$actions_before .. $#all];
	is($after[0] // '', 'replan', 'the engine gets one replan command');
	ok(!scalar(grep { $_ eq 'stop' || $_ eq 'plan' || $_ eq 'seek' || $_ eq 'start' } @after),
		'with no stop, plan, seek or start');
	my ($replan_req) = grep { ($_->{'action'} // '') eq 'replan' } engine_requests($log);
	is_deeply($replan_req->{'plan'}{'inserts'}, [ { name => 'sepia' } ],
		'the replan forwards the new rack');
	is_deeply($replan_req->{'plan'}{'geometry'}, { ops => [ { kind => 'fit' } ] },
		'and the geometry');
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)), $streams_before,
		'and no new stream frame: the browser keeps its MediaSource');
	if ($conn) {
		my $before = scalar(sent_binaries($c));
		print {$conn} "fmp4-after-replan";
		ok(pump_until(sub { scalar(sent_binaries($c)) > $before }),
			'the same relay still carries bytes after a live replan');
	}

	$c->{'handlers'}{'finish'}->($c);
}

# --- a live replan flushes the read-ahead lead ------------------------------
# A read-ahead run has encoded picture past the live second, with the old
# effect baked into it. The route applies the new chain and seeks in place at
# the client's playhead; the fresh `stream` is marked `flush`, and the relay
# stays up.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, replan => 'live');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the read-ahead run starts and announces its stream');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	my $streams_before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'replan', time => 12,
		inserts  => [ { name => 'sepia' } ],
		geometry => { ops => [ { kind => 'fit' } ] },
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'replanned' } sent_texts($c));
	}), 'a read-ahead replan answers with a replanned frame');
	my @replanned = grep { ($_->{'type'} // '') eq 'replanned' } sent_texts($c);
	is($replanned[-1]{'flush'}, 1, 'the reply marks the flush');

	my @all = engine_actions($log);
	my @after = @all[$actions_before .. $#all];
	is($after[0] // '', 'replan', 'the engine gets the new rack first');
	ok(scalar(grep { $_ eq 'seek' } @after), 'then seeks in place at the live second');
	ok(!scalar(grep { $_ eq 'stop' || $_ eq 'plan' || $_ eq 'start' } @after),
		'without stopping, re-planning or restarting the run');
	my @seeks = grep { ($_->{'action'} // '') eq 'seek' } engine_requests($log);
	is($seeks[-1]{'master_sample'}, 12 * 48000, 'the flush seek names the live playhead');

	my @streams = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	is(scalar(@streams), $streams_before + 1, 'the flush announces one fresh stream');
	is($streams[-1]{'flush'}, 1, 'and marks it as a flush');
	is($streams[-1]{'start'}, 12, 'at the live second');

	if ($conn) {
		my $before = scalar(sent_binaries($c));
		print {$conn} "fmp4-after-flush";
		ok(pump_until(sub { scalar(sent_binaries($c)) > $before }),
			'the same relay still carries bytes after the flush');
	}

	$c->{'handlers'}{'finish'}->($c);
}

# --- the engine's clean end closes as `end`, not an error --------------------
# The read-ahead finishes the worker a few seconds before the browser's buffer
# ends. A finished run (not running, no error) must end the episode; a lost
# relay (still running) must reconnect.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'ends', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the run starts before it ends');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	# A clean end only follows a picture: give the relay one fragment before the
	# sink closes, or the route rightly calls the close a failed start.
	if ($conn) { print $conn 'fragment'; $conn->flush; }
	ok(pump_until(sub { scalar(sent_binaries($c)) }),
		'a fragment reaches the browser before the end');

	close($conn) if $conn;
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'end' } sent_texts($c));
	}), 'a finished worker sends an end frame');
	ok(!scalar(grep { ($_->{'type'} // '') eq 'error' } sent_texts($c)),
		'and no error');
	ok(!$c->{'finished'}, 'the browser keeps its socket to play the tail out');

	$c->{'handlers'}{'finish'}->($c);
}

# --- a run that closes without a fragment is a fault, not an end -------------
# A wedged engine answers status and start but closes its sink at once (laptop,
# 2026-12-13). That is a failed start, so the player must reconnect or stop - a
# clean `end` there made it skip to the next episode.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'ends', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the wedged run answers with a stream');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	close($conn) if $conn;
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'error' } sent_texts($c));
	}), 'a relay that carried no fragment sends an error');
	is(scalar(grep { ($_->{'type'} // '') eq 'end' } sent_texts($c)), 0,
		'and never a clean end that would skip the episode');
	ok($c->{'finished'}, 'the browser socket closes to reconnect');
}

# --- a clean end after a recovered restart still ends the episode ------------
# The decoder restarted successfully earlier, so `last_error` is stale. The
# clean-end signal is `end_reason: eof`; the finished-and-errored fallback alone
# would reconnect instead of ending the episode.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'ends_recovered', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the recovered run starts before it ends');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	# The clean end still needs a picture on the wire first.
	if ($conn) { print $conn 'fragment'; $conn->flush; }
	ok(pump_until(sub { scalar(sent_binaries($c)) }),
		'a fragment reaches the browser before the recovered end');

	close($conn) if $conn;
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'end' } sent_texts($c));
	}), 'a clean end after a recovered restart sends an end frame');
	ok(!scalar(grep { ($_->{'type'} // '') eq 'error' } sent_texts($c)),
		'and no error, despite the stale last_error');
	ok(!$c->{'finished'}, 'the browser keeps its socket to play the tail out');

	$c->{'handlers'}{'finish'}->($c);
}

# --- a relay that closes while the run still lives reconnects ---------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the live run starts');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	close($conn) if $conn;
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'error' } sent_texts($c));
	}), 'a lost relay sends an error');
	ok($c->{'finished'}, 'and closes the browser socket to reconnect');
}

# --- a replan that reports rebind rebuilds the stream -----------------------
# The output size changed, so the engine cannot keep the encoder: the route
# takes the full stop / plan / seek / start and announces a fresh `stream`.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, replan => 'rebind');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the first run announces its stream');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	my $streams_before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'replan',
		inserts  => [ { name => 'sepia' } ],
		geometry => { ops => [ { kind => 'resize', width => 640, height => 360 } ] },
		time     => 33.5,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)) > $streams_before;
	}), 'a rebind announces a fresh stream for a new MediaSource');

	my @all = engine_actions($log);
	my @after = @all[$actions_before .. $#all];
	is($after[0] // '', 'replan', 'the engine is asked to replan first');
	ok(scalar(grep { $_ eq 'stop' } @after), 'then the run is stopped');
	ok(scalar(grep { $_ eq 'plan' } @after), 're-planned');
	ok(scalar(grep { $_ eq 'seek' } @after), 'and seeked');
	ok(scalar(grep { $_ eq 'start' } @after), 'and started again');

	my ($replan_req) = grep { ($_->{'action'} // '') eq 'replan' } engine_requests($log);
	is_deeply($replan_req->{'plan'}{'inserts'}, [ { name => 'sepia' } ],
		'the replan forwarded the merged rack');
	my @plans = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
	is_deeply($plans[-1]{'plan'}{'inserts'}, [ { name => 'sepia' } ],
		'and the fallback plan carries it too');
	my @seeks = grep { ($_->{'action'} // '') eq 'seek' } engine_requests($log);
	is($seeks[-1]{'master_sample'}, 1608000,
		'the rebind resumes at the live second the client sent, not the run start');
	my @stream_frames = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	is($stream_frames[-1]{'start'}, 33.5, 'and announces that same live second');

	my $conn2 = accept_stream($listener);
	if ($conn2) { binmode $conn2; $conn2->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- a rebind replan ignores a parked overlay's zero -----------------------
# A reset parks the overlay's clock at zero; the client's replan then carries
# that zero. The route keeps the playhead it already has, so the fallback
# rebuild resumes there instead of rewinding the film to its start.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, replan => 'rebind');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the run is up before a parked replan');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	my $streams_before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'replan',
		inserts  => [ { name => 'sepia' } ],
		geometry => { ops => [ { kind => 'resize', width => 640, height => 360 } ] },
		time     => 0,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)) > $streams_before;
	}), 'the rebind announces a fresh stream');

	my @all = engine_actions($log);
	my @after = @all[$actions_before .. $#all];
	ok(scalar(grep { $_ eq 'seek' } @after),
		'a parked zero does not drop the fallback seek');
	my @seeks = grep { ($_->{'action'} // '') eq 'seek' } engine_requests($log);
	is($seeks[-1]{'master_sample'}, 240000,
		'and resumes at the hello second (5 s), not zero');
	my @stream_frames = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	is($stream_frames[-1]{'start'}, 5, 'the fresh stream starts at the stored playhead');

	my $conn2 = accept_stream($listener);
	if ($conn2) { binmode $conn2; $conn2->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- an engine without replan falls back, without an error dialog ----------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	# No replan option: the fake engine answers `unknown action`, as an older
	# binary would.
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the first run announces its stream');
	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }

	my $streams_before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'replan',
		inserts => [ { name => 'sepia' } ],
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)) > $streams_before;
	}), 'an unsupported replan rebuilds and announces a fresh stream');

	my @all = engine_actions($log);
	my @after = @all[$actions_before .. $#all];
	is($after[0] // '', 'replan', 'the engine still gets the replan attempt');
	ok(scalar(grep { $_ eq 'stop' } @after), 'then the fallback stops the run');
	ok(scalar(grep { $_ eq 'plan' } @after), 're-plans');
	ok(scalar(grep { $_ eq 'start' } @after), 'and starts it');
	ok(!scalar(grep { ($_->{'type'} // '') eq 'error' } sent_texts($c)),
		'the engine error is never shown as a dialog');
	ok(!$c->{'finished'}, 'and the browser keeps the socket');

	my $conn2 = accept_stream($listener);
	if ($conn2) { binmode $conn2; $conn2->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- a replan before start only updates the stored rack --------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, replan => 'live');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'replan',
		inserts => [ { name => 'sepia' } ],
	}));
	my ($replanned) = grep { ($_->{'type'} // '') eq 'replanned' } sent_texts($c);
	ok($replanned, 'a replan before start answers replanned');
	is($replanned->{'rebind'}, 0, 'with no rebind');
	is(scalar engine_actions($log), 0, 'and it never touches the engine');

	# The merged rack is what the next start plans.
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the next start announces its stream');
	my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } engine_requests($log);
	is_deeply($plan->{'plan'}{'inserts'}, [ { name => 'sepia' } ],
		'and plans the rack the pre-start replan stored');

	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
}

# --- a busy engine is refused, never stopped ---------------------------------
{
	my ($path, $log) = start_engine(mode => 'busy');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());

	ok(scalar(grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c)),
		'hello answers with the probe frame');
	is(scalar engine_actions($log), 0, 'hello does not ask the engine');
	ok(!$c->{'finished'}, 'and the socket stays open for start');

	# The busy check belongs to start, not hello.
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));

	my @texts = sent_texts($c);
	my ($error) = grep { ($_->{'type'} // '') eq 'error' } @texts;
	ok($error, 'start sends one refusal sentence');
	is($error->{'error'}, 'the video engine is busy with another program',
		'a Studio run is left alone');
	ok($c->{'finished'}, 'and the browser can fall back');
	is_deeply([ engine_actions($log) ], [qw(status)],
		'only the status check was made: no stop, no plan');
}

# --- a stale Music stream is stopped and replaced ----------------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'stale', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());

	ok(scalar(grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c)),
		'hello answers with the probe before start');
	is(scalar engine_actions($log), 0, 'and the stale engine is not touched yet');

	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));

	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the replacement stream replies');

	ok(pump_until(sub {
		return scalar(grep { $_ eq 'clock' } engine_actions($log));
	}, 2), 'the replacement relay open schedules the clock clears');
	is_deeply([ (engine_actions($log))[0 .. 6] ],
		[qw(status stop plan seek start status clock)],
		'a stale stream run is stopped before the replacement is planned, then the clock clears');

	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "replacement";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'the replacement relays');
	}

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'and leaving still stops it');
}

# --- a stale route cannot stop the newer run it lost ------------------------
# The engine is a singleton: route B's start replaces route A's run. When A's
# socket then finishes it must not stop the engine B now owns.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $a = MseFakeController->new(auth => 'approved');
	$route->($a);
	$a->{'handlers'}{'text'}->($a, hello_json());
	$a->{'handlers'}{'text'}->($a, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($a));
	}), 'route A starts and owns the engine');
	my $conn_a = accept_stream($listener);
	if ($conn_a) { binmode $conn_a; $conn_a->autoflush(1); }

	my $b = MseFakeController->new(auth => 'approved');
	$route->($b);
	$b->{'handlers'}{'text'}->($b, hello_json());
	$b->{'handlers'}{'text'}->($b, encode_json({ type => 'control', action => 'start' }));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($b));
	}), 'route B replaces the stale run');
	my $conn_b = accept_stream($listener);
	if ($conn_b) { binmode $conn_b; $conn_b->autoflush(1); }

	my $before = scalar(engine_actions($log));
	$a->{'handlers'}{'finish'}->($a);
	Mojo::IOLoop->one_tick(0.02);
	is(scalar(engine_actions($log)), $before,
		'route A finishing does not stop the run route B owns');

	$b->{'handlers'}{'finish'}->($b);
	is((engine_actions($log))[-1], 'stop', 'the owning route still stops the engine');
}

# --- the singleton is claimed before the start command ---------------------
# A stale finish that lands between the engine's start reply and the ownership
# write would stop the run this route just began. The fence must therefore be
# in place before start is sent, and released again if start fails.
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };
	local $Manager::music_video_engine_owner = undef;

	require JawnOS::Video::Engine;
	my $owner_at_start;
	{
		no warnings 'redefine';
		local *JawnOS::Video::Engine::video_engine_start = sub {
			$owner_at_start = $Manager::music_video_engine_owner;
			return { ok => 1, running => 1 };
		};
		my $c = MseFakeController->new(auth => 'approved');
		$route->($c);
		$c->{'handlers'}{'text'}->($c, hello_json());
		$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));
		ok(defined $owner_at_start && length $owner_at_start,
			'the singleton is claimed before start is sent');
		# The stub never makes the fake engine running, so the stream poll
		# refuses; the claim must not outlive that failure.
		ok(pump_until(sub { $c->{'finished'} }, 4),
			'the unbacked start is refused');
		ok(!defined $Manager::music_video_engine_owner,
			'and the refused start releases the claim');
	}
}

# --- a missing engine is one sentence, not a hung socket ---------------------
{
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/not-here.sock";
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());

	ok(scalar(grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c)),
		'hello answers with the probe even with no engine');
	ok(!$c->{'finished'}, 'and the socket stays open for start');

	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));

	my @texts = sent_texts($c);
	my ($error) = grep { ($_->{'type'} // '') eq 'error' } @texts;
	ok($error, 'a missing engine answers once');
	like($error->{'error'}, qr/not running on this machine/,
		'and the engine client names the missing engine');
	ok($c->{'finished'}, 'the socket closes so the ordinary player can play');
}

# --- the gate exemption and the help sentence --------------------------------
{
	my $hooks = slurp("$root/perl/hooks.pl");
	like($hooks, qr{\$path eq '/manager/music/video/mse'},
		'the MSE path is exempt from the login gate');
	like($hooks, qr{\$path eq '/manager/music/video' \|\|[\s\S]*?/manager/music/video/mse},
		'beside the existing Music video exemption');
}

{
	require "$root/perl/help.pl";
	my $topic = $help::topic{'music'};
	ok(ref $topic eq 'HASH', 'the Music help topic exists');
	my $body = join("\n", @{ $topic->{'body'} || [] });
	like($body, qr/through the engine's live picture stream/,
		'the help says the engine draws the live picture');
	like($body, qr/ordinary player remains the fallback/,
		'and that the ordinary player is the fallback');
	my $video_topic = $help::topic{'video'};
	if (ref $video_topic eq 'HASH') {
		my $video_body = join("\n", @{ $video_topic->{'body'} || [] });
		unlike($video_body, qr/MSE/, 'the separate Video player topic is untouched');
	}
}

{
	my $engine = slurp("$root/lib/JawnOS/Video/Engine.pm");
	like($engine, qr/sub video_engine_pause \{\s*return video_engine_command\(\{ cmd => 'video', action => 'pause' \}\);\s*\}/s,
		'the client sends the engine pause action');
	like($engine, qr/sub video_engine_resume \{\s*return video_engine_command\(\{ cmd => 'video', action => 'resume' \}\);\s*\}/s,
		'and its resume action');
}

# The same hello shape every scenario sends.
sub hello_json {
	return encode_json({
		type => 'hello', file => $video, time => 5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	});
}

done_testing();

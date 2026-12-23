package JawnOS::Video::Engine;

# The Perl side of the video engine's control socket: one JSON object per line,
# one reply, one client at a time (engine/crates/jawn-video/src/serve.rs). This
# module connects, speaks that line and hands back the decoded object; it owns
# no plan, starts no process and reads no setting. The WebSocket agent, the
# Studio page and the supervisor all share this one client.
#
# The engine is started by whoever owns the box's video lifecycle, not here.
# Spawning it from a web request would leave a detached daemon behind, owned by
# no worker and killed by no restart; perl/Video.pl is the supervisor that
# starts, watches and stops it. Until then, a missing engine is an answer, not a
# reason to run one.
#
# Every failure is `{ ok => 0, error => "<one sentence>" }`. A caller never has
# to test for undef or catch a die: the route can relay whatever it gets.

use strict;
use warnings;

# Windows has no IO::Socket::UNIX, so it is required only when dialling, the
# same rule lib/JawnOS/Audio/Engine.pm follows.
use Socket qw(SOCK_STREAM);
use Mojo::JSON qw(decode_json encode_json true false);
use Cwd ();
use File::Basename ();
use File::Spec ();

# Five seconds is long enough for a stop that has to join a writer, short enough
# that a hung engine does not hold a worker forever.
our $video_engine_timeout = 5;
our $video_engine_not_running = 'the video engine is not running on this machine';

# The path order the engine itself uses (jawn_video.rs): an explicit override,
# then the user's XDG state dir, then HOME, then a cwd-relative fallback. The
# engine reads the same names, so a test and a supervisor can point both at one
# temporary path without a second convention.
sub video_engine_socket {
	my $override = $ENV{JAWNOS_VIDEO_SOCKET};
	return $override if defined $override && length $override;

	my $xdg = $ENV{XDG_STATE_HOME};
	return File::Spec->catfile($xdg, 'jawnos', 'video', 'video.sock')
		if defined $xdg && length $xdg;

	my $home = $ENV{HOME};
	return File::Spec->catfile($home, '.local', 'state', 'jawnos', 'video', 'video.sock')
		if defined $home && length $home;

	return File::Spec->catfile('.president', 'video.sock');
}

# The staged engine under the tree, resolved from this file rather than from the
# process's working directory: a worker, a probe and a test all run from
# different places. The binary is optional; `available` below is about the
# socket, not this path.
sub video_engine_binary {
	my $dir = File::Basename::dirname(__FILE__);
	my $root = Cwd::abs_path("$dir/../../..");
	$root = Cwd::abs_path('.') // '.' unless defined $root && length $root;
	return File::Spec->catfile($root, 'perl', 'video', 'jawn-video');
}

# A live engine is one whose status command answers ok. A bare connect would
# prove only that something listens; a stale or wedged socket can pass that.
sub video_engine_available {
	my $reply = video_engine_command({ cmd => 'video', action => 'status' });
	return 0 unless ref $reply eq 'HASH';
	return $reply->{ok} ? 1 : 0;
}

# One request, one reply. The reply is whatever the engine wrote as one JSON
# object; a timeout, a closed connection, an unreadable line and a non-object
# are all reported as the same shape so the caller has one thing to relay.
sub video_engine_command {
	my ($request, $timeout) = @_;

	return { ok => 0, error => 'a command needs one request object' }
		unless ref $request eq 'HASH';

	$timeout = $video_engine_timeout
		unless defined $timeout && $timeout =~ /\A\d+\z/ && $timeout > 0;

	return { ok => 0, error => $video_engine_not_running }
		if $^O eq 'MSWin32';

	my $path = video_engine_socket();
	return { ok => 0, error => $video_engine_not_running }
		unless defined $path && length $path && -S $path;

	my $socket = eval {
		require IO::Socket::UNIX;
		IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $path);
	};
	return { ok => 0, error => $video_engine_not_running } unless $socket;
	$socket->autoflush(1);

	my $line = eval { encode_json($request) };
	unless (defined $line) {
		close $socket;
		return { ok => 0, error => 'the command could not be encoded' };
	}

	my $sent = eval { $socket->print($line . "\n") };
	unless ($sent) {
		close $socket;
		return { ok => 0, error => 'the video engine closed the connection before the command was sent' };
	}

	# A blocking read bounded by an alarm: the engine answers in microseconds
	# when it is healthy, and a worker must not sit on a wedged one. alarm is a
	# whole number of seconds; five is the default and one is a usable test.
	my $reply;
	my $why = '';
	my $answered = eval {
		local $SIG{ALRM} = sub { die "timeout\n" };
		alarm $timeout;
		local $/ = "\n";
		$reply = <$socket>;
		alarm 0;
		1;
	};
	alarm 0;
	$why = "$@" unless $answered;
	close $socket;

	return { ok => 0, error => 'the video engine did not answer in time' }
		if $why =~ /\Atimeout/;
	return { ok => 0, error => 'the video engine connection failed' }
		unless $answered;
	return { ok => 0, error => 'the video engine closed the connection without an answer' }
		unless defined $reply && length $reply;

	my $decoded = eval { decode_json($reply) };
	return { ok => 0, error => 'the video engine sent a reply that is not one JSON object' }
		unless ref $decoded eq 'HASH';
	return $decoded;
}

# The commands, in the engine's spelling (docs/video-engine.md §4.5). A plan is
# passed through untouched: the engine validates and repairs it on read, and
# this module owns no opinion about its contents.
sub video_engine_plan {
	my ($plan) = @_;
	return video_engine_command({ cmd => 'video', action => 'plan', plan => $plan });
}

sub video_engine_start {
	return video_engine_command({ cmd => 'video', action => 'start' });
}

# Pause the running worker without tearing anything down: the decoder, the
# encoder, the loopback relay and the browser's MediaSource all stay, so the
# last frame keeps showing while the engine idles. Resume picks up at that
# frame; neither command seeks or restarts the stream.
sub video_engine_pause {
	return video_engine_command({ cmd => 'video', action => 'pause' });
}

sub video_engine_resume {
	return video_engine_command({ cmd => 'video', action => 'resume' });
}

# Change a running plan's effect rack in place, without restarting the decoder
# or encoder. The engine answers ok with `rebind` 0 when it applied the change
# live, or `rebind` 1 when the output size changed and the caller must restart.
# An engine too old to know the action answers ok 0, and the caller falls back
# to a full plan/seek/start.
sub video_engine_replan {
	my ($plan) = @_;
	return video_engine_command({ cmd => 'video', action => 'replan', plan => $plan });
}

# Queue a program switch. `when => "end"` holds the source and cuts to it when
# the current program ends, so an episode handoff continues the same output
# timeline (the browser keeps its MSE). The engine inherits the current
# program's size caps, so the next episode lands on the same frames.
sub video_engine_switch {
	my ($request) = @_;
	$request = {} unless ref $request eq 'HASH';
	return video_engine_command({ cmd => 'video', action => 'switch', %$request });
}

# The playhead a worker should begin from, in the audio master clock's samples.
# A route sends seek before start so the first frame is the one the person
# asked for; the default rate is the house's 48 kHz clock.
sub video_engine_seek {
	my ($master_sample, $rate) = @_;
	$master_sample = 0
		unless defined $master_sample && !ref $master_sample && $master_sample =~ /\A\d+\z/;
	$rate = 48000
		unless defined $rate && !ref $rate && $rate =~ /\A\d+\z/ && $rate > 0;
	return video_engine_command({
		cmd           => 'video',
		action        => 'seek',
		master_sample => 0 + $master_sample,
		rate          => 0 + $rate,
	});
}

# Clear the worker's audio master clock so it follows wall time again. A seek
# (or any status line that published a sample) pins the master to an audio
# playhead; when no transport is publishing samples that master never advances,
# and the worker holds every frame after the first. A browser-driven Music
# stream has no such transport, so it must clear the master and let the worker
# run on the wall clock. The engine answers this as a clock command with no
# master_sample (mode 'wall').
sub video_engine_clock_clear {
	return video_engine_command({ cmd => 'video', action => 'clock' });
}

# A stop can answer ok 0, `the video worker did not stop in time`, when the
# engine's bounded join gave up before the worker exited: the stop flag is set
# and the worker is still running, so a second stop retries the join. Retry
# that one answer once, after a short pause for the worker to finish; every
# other reply (and every other command) stays single-shot, because retrying
# an arbitrary command is not safe. The second reply is returned either way.
sub video_engine_stop {
	my $reply = video_engine_command({ cmd => 'video', action => 'stop' });
	if (ref $reply eq 'HASH' && !$reply->{'ok'}
			&& defined $reply->{'error'}
			&& $reply->{'error'} =~ /did not stop in time/) {
		select undef, undef, undef, 0.25;
		$reply = video_engine_command({ cmd => 'video', action => 'stop' });
	}
	return $reply;
}

sub video_engine_status {
	return video_engine_command({ cmd => 'video', action => 'status' });
}

# The machine's V4L2 capture nodes, for the Studio camera picker. A machine
# without the engine answers the usual sentence; one with the engine but no
# camera answers an empty list.
sub video_engine_cameras {
	return video_engine_command({ cmd => 'video', action => 'cameras' });
}

# The always-on vision worker's camera and motion gate. The source is a camera
# object (`device`, `width`, `height`, `fps`) and optionally `model_dir`; the
# engine also reads JAWNOS_VISION_MODEL_DIR when model_dir is omitted.
sub video_engine_vision_start {
	my ($source, $model_dir) = @_;
	my $request = {
		cmd => 'video', action => 'vision_start',
		source => (ref $source eq 'HASH' ? $source : {}),
	};
	$request->{'model_dir'} = $model_dir
		if defined $model_dir && !ref $model_dir && length $model_dir;
	return video_engine_command($request);
}

sub video_engine_vision_stop {
	return video_engine_command({ cmd => 'video', action => 'vision_stop' });
}

sub video_engine_vision_status {
	return video_engine_command({ cmd => 'video', action => 'vision_status' });
}

# One packed RGBA frame from the running vision worker, for a browser face
# check while the engine owns the camera.
sub video_engine_vision_frame {
	return video_engine_command({ cmd => 'video', action => 'vision_frame' });
}

# Keep the vision worker's motion-gated hand pass awake for a bounded lease
# (0 releases it). Gesture training holds a pose still, so the motion tail
# alone would stop producing fresh hand samples mid-window.
sub video_engine_vision_hold {
	my ($ms) = @_;
	$ms = (defined $ms && !ref $ms && $ms =~ /\A\d+\z/) ? 0 + $ms : 0;
	return video_engine_command({ cmd => 'video', action => 'vision_hold', ms => $ms });
}

# A browser-facing camera watch on the shared camera hub. The engine opens the
# device (or joins the active capture's mode), streams JVID frames on a
# loopback port, and forks the one capture with the vision worker. The id is
# the browser's camera slot, bounded like a publish id.
sub video_engine_camera_watch_start {
	my ($id, $source) = @_;
	return { ok => 0, error => 'a camera watch needs an id' }
		unless defined $id && !ref $id && length $id;
	my $request = {
		cmd => 'video', action => 'camera_watch_start',
		id => $id,
		source => (ref $source eq 'HASH' ? $source : {}),
	};
	return video_engine_command($request);
}

sub video_engine_camera_watch_stop {
	my ($id) = @_;
	return { ok => 0, error => 'a camera watch stop needs an id' }
		unless defined $id && !ref $id && length $id;
	return video_engine_command({ cmd => 'video', action => 'camera_watch_stop', id => $id });
}

sub video_engine_camera_watch_status {
	return video_engine_command({ cmd => 'video', action => 'camera_watch_status' });
}

# Change the live MJPEG broadcast encoder's quality in place. `q` is ffmpeg's
# `-q:v` and `height` caps the output; the worker drops and respawns only the
# encoder, keeping the listener, its port and every viewer. With no broadcast
# sink the engine refuses, and the caller can ignore that: the ladder only asks
# when it has a broadcast run.
sub video_engine_broadcast_quality {
	my ($q, $height) = @_;
	my $request = { cmd => 'video', action => 'broadcast_quality' };
	$request->{'q'} = 0 + $q
		if defined $q && !ref $q && $q =~ /\A\d+\z/;
	$request->{'height'} = 0 + $height
		if defined $height && !ref $height && $height =~ /\A\d+\z/;
	return video_engine_command($request);
}

# The engine's own program writer. `on` is the only field a stop sends; a start
# also names the file the manager reserved and the quality to write at. The
# manager reserves an empty file first, so the engine overwriting it is the
# expected start, not a collision.
sub video_engine_record {
	my ($on, $path, $crf) = @_;
	my $request = {
		cmd    => 'video',
		action => 'record',
		on     => $on ? true : false,
	};
	if ($on) {
		$request->{'path'} = $path
			if defined $path && !ref $path && length $path;
		$request->{'crf'} = 0 + $crf
			if defined $crf && !ref $crf && $crf =~ /\A\d+\z/;
	}
	return video_engine_command($request);
}

# --- remote desktop, terminated in the engine ------------------------------
# The page brokers signaling over its room socket (no RTC needed for that)
# and these calls feed the strings across: begin returns the engine's SDP
# offer, answer/ice deliver the agent's side, input/camera carry JRC1
# messages up, poll drains JSON events and the newest picture (base64)
# down. One session at a time; the engine refuses a second begin.

sub video_engine_remote_begin {
	my ($ice_servers) = @_;
	return video_engine_command({
		cmd => 'video', action => 'remote_begin',
		ice_servers => (ref $ice_servers eq 'ARRAY' ? $ice_servers : []),
	});
}

sub video_engine_remote_answer {
	my ($sdp) = @_;
	return video_engine_command({
		cmd => 'video', action => 'remote_answer',
		sdp => (defined $sdp && !ref $sdp ? $sdp : ''),
	});
}

sub video_engine_remote_ice {
	my ($candidate) = @_;
	return video_engine_command({
		cmd => 'video', action => 'remote_ice',
		candidate => $candidate,
	});
}

sub video_engine_remote_input {
	my ($message) = @_;
	return video_engine_command({
		cmd => 'video', action => 'remote_input',
		message => $message,
	});
}

sub video_engine_remote_camera {
	my ($jpeg_b64) = @_;
	return video_engine_command({
		cmd => 'video', action => 'remote_camera',
		jpeg_b64 => (defined $jpeg_b64 && !ref $jpeg_b64 ? $jpeg_b64 : ''),
	});
}

sub video_engine_remote_poll {
	return video_engine_command({ cmd => 'video', action => 'remote_poll' });
}

sub video_engine_remote_close {
	return video_engine_command({ cmd => 'video', action => 'remote_close' });
}

# A live control: `name` is `effect.control` (brightness.level), and bypass is a
# parameter rather than a new plan. The value is the plan's natural unit.
sub video_engine_param {
	my ($name, $value) = @_;
	return video_engine_command({
		cmd    => 'param',
		target => 'video',
		name   => $name,
		value  => $value,
	});
}

1;

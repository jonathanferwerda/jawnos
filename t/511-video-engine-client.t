# tests-for: lib/JawnOS/Video/Engine.pm
# covers:    the video engine's control client: the socket path order (override,
#            XDG, HOME, cwd fallback), the staged binary under the tree, one
#            compact JSON line in and one decoded object out, the exact
#            cmd/action/target fields each wrapper sends, the record take's
#            on/path/crf shape (and a stop without them), a stop answered
#            `did not stop in time` retried exactly once (and no other reply
#            retried), and a missing socket or a silent engine reported as
#            {ok:0,...} rather than a die.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Cwd qw(abs_path);
use Test::More;
use File::Spec ();
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use Mojo::JSON qw(decode_json encode_json);
use POSIX qw(_exit);
use Time::HiRes qw(time);

# FindBin, not RepoSource or Probe: the pre-push guard compiles this file in a
# scratch directory, so every path here comes from this file or a tempdir.
my $root = abs_path("$FindBin::Bin/..");
require JawnOS::Video::Engine;

# --- the socket path order ----------------------------------------------------
{
	local $ENV{JAWNOS_VIDEO_SOCKET} = '/tmp/video-test.sock';
	local $ENV{XDG_STATE_HOME}      = '/tmp/video-state';
	local $ENV{HOME}                = '/tmp/video-home';
	is(JawnOS::Video::Engine::video_engine_socket(), '/tmp/video-test.sock',
		'an explicit socket wins over every other source');
}

{
	local $ENV{JAWNOS_VIDEO_SOCKET};
	delete $ENV{JAWNOS_VIDEO_SOCKET};
	local $ENV{XDG_STATE_HOME} = '/tmp/video-state';
	local $ENV{HOME}           = '/tmp/video-home';
	is(JawnOS::Video::Engine::video_engine_socket(),
		File::Spec->catfile('/tmp/video-state', 'jawnos', 'video', 'video.sock'),
		'otherwise XDG_STATE_HOME names the socket');
}

{
	local $ENV{JAWNOS_VIDEO_SOCKET};
	local $ENV{XDG_STATE_HOME};
	delete $ENV{JAWNOS_VIDEO_SOCKET};
	delete $ENV{XDG_STATE_HOME};
	local $ENV{HOME} = '/tmp/video-home';
	is(JawnOS::Video::Engine::video_engine_socket(),
		File::Spec->catfile('/tmp/video-home', '.local', 'state', 'jawnos', 'video', 'video.sock'),
		'otherwise HOME names the socket');
}

{
	local $ENV{JAWNOS_VIDEO_SOCKET};
	local $ENV{XDG_STATE_HOME};
	local $ENV{HOME};
	delete $ENV{JAWNOS_VIDEO_SOCKET};
	delete $ENV{XDG_STATE_HOME};
	delete $ENV{HOME};
	is(JawnOS::Video::Engine::video_engine_socket(),
		File::Spec->catfile('.president', 'video.sock'),
		'with none set the fallback is the cwd-relative .president path');
}

is(JawnOS::Video::Engine::video_engine_binary(),
	File::Spec->catfile($root, 'perl', 'video', 'jawn-video'),
	'the staged binary is found under the tree, not under the cwd');
like(JawnOS::Video::Engine::video_engine_binary(), qr{perl[\\/]video[\\/]jawn-video\z},
	'and it ends in perl/video/jawn-video');

# --- one line in, one line out ------------------------------------------------
my @server_pids;
END { kill 'KILL', grep { defined } @server_pids }

sub start_mock {
	my (%opt) = @_;
	my $dir  = tempdir(CLEANUP => 1);
	my $path = "$dir/video.sock";
	my $log  = "$dir/commands.log";
	open(my $touch, '>', $log) or die "touch $log: $!";
	close $touch;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		my $listener = IO::Socket::UNIX->new(
			Type   => SOCK_STREAM,
			Local  => $path,
			Listen => 5,
		) or _exit(1);

		my @stop_replies = @{ $opt{'stop_replies'} // [] };

		while (1) {
			my $client = $listener->accept or next;
			my $line   = <$client>;
			unless (defined $line) { close $client; next }
			chomp $line;
			my $request = eval { decode_json($line) } || {};

			open(my $fh, '>>', $log) or _exit(1);
			print {$fh} encode_json($request), "\n";
			close $fh;

			# The timeout fixture accepts and then says nothing at all.
			if ($opt{'silent'}) { sleep 30; _exit(0) }

			my $out = $opt{'reply'} // '{"ok":1}';
			if (@stop_replies && ($request->{'action'} // '') eq 'stop') {
				$out = shift @stop_replies;
			}
			print {$client} $out, "\n";
			close $client;
		}
		close $listener;
		_exit(0);
	}

	push @server_pids, $pid;
	my $deadline = time + 3;
	until (-S $path) {
		last if time > $deadline;
		select undef, undef, undef, 0.01;
	}
	die "mock engine did not listen on $path\n" unless -S $path;
	return ($path, $log, $pid);
}

sub logged_requests {
	my ($log) = @_;
	return () unless -s $log;
	open(my $fh, '<', $log) or return ();
	local $/;
	my $text = <$fh>;
	close $fh;
	return map { eval { decode_json($_) } } grep { length } split /\n/, $text // '';
}

SKIP: {
	skip 'no UNIX control socket on Windows', 55 if $^O eq 'MSWin32';

	my ($path, $log, $pid) = start_mock(
		reply => '{"ok":1,"running":false,"frames":12,"source":"test","sinks":[]}');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;

	ok(JawnOS::Video::Engine::video_engine_available(),
		'a listening socket that answers status is an available engine');

	my $plan = {
		source => { kind => 'test', width => 64, height => 36, fps => 24, frames => 2 },
		sinks  => [ { kind => 'png', target => '/tmp/video-frames' } ],
	};
	my $planned = JawnOS::Video::Engine::video_engine_plan($plan);
	ok($planned->{'ok'}, 'plan returns the decoded reply');

	my $replanned = JawnOS::Video::Engine::video_engine_replan($plan);
	ok($replanned->{'ok'}, 'replan returns the decoded reply');

	my $sought = JawnOS::Video::Engine::video_engine_seek(96000, 48000);
	ok($sought->{'ok'}, 'seek returns the decoded reply');

	my $started = JawnOS::Video::Engine::video_engine_start();
	ok($started->{'ok'}, 'start returns the decoded reply');

	my $stopped = JawnOS::Video::Engine::video_engine_stop();
	ok($stopped->{'ok'}, 'stop returns the decoded reply');

	my $status = JawnOS::Video::Engine::video_engine_status();
	ok($status->{'ok'}, 'status returns the decoded reply');
	is($status->{'frames'}, 12, 'and every field is relayed');

	my $param = JawnOS::Video::Engine::video_engine_param('brightness.level', 58);
	ok($param->{'ok'}, 'param returns the decoded reply');

	my $recording = JawnOS::Video::Engine::video_engine_record(1, '/tmp/video-take.webm', 30);
	ok($recording->{'ok'}, 'record on returns the decoded reply');
	my $record_stopped = JawnOS::Video::Engine::video_engine_record(0);
	ok($record_stopped->{'ok'}, 'record off returns the decoded reply');

	my $remote_began = JawnOS::Video::Engine::video_engine_remote_begin([{ urls => 'stun:stun.l.google.com:19302' }]);
	ok($remote_began->{'ok'}, 'remote begin returns the decoded reply');
	my $remote_answered = JawnOS::Video::Engine::video_engine_remote_answer('v=0 remote-answer');
	ok($remote_answered->{'ok'}, 'remote answer returns the decoded reply');
	my $remote_iced = JawnOS::Video::Engine::video_engine_remote_ice({ candidate => 'candidate:1 1 udp 1 127.0.0.1 9 typ host', sdpMid => '0', sdpMLineIndex => 0 });
	ok($remote_iced->{'ok'}, 'remote ice returns the decoded reply');
	my $remote_input = JawnOS::Video::Engine::video_engine_remote_input({ type => 'input', key => 'x' });
	ok($remote_input->{'ok'}, 'remote input returns the decoded reply');
	my $remote_camera = JawnOS::Video::Engine::video_engine_remote_camera('/wAA=');
	ok($remote_camera->{'ok'}, 'remote camera returns the decoded reply');
	my $remote_polled = JawnOS::Video::Engine::video_engine_remote_poll();
	ok($remote_polled->{'ok'}, 'remote poll returns the decoded reply');
	my $remote_closed = JawnOS::Video::Engine::video_engine_remote_close();
	ok($remote_closed->{'ok'}, 'remote close returns the decoded reply');

	my $cameras = JawnOS::Video::Engine::video_engine_cameras();
	ok($cameras->{'ok'}, 'cameras returns the decoded reply');

	my $vision_started = JawnOS::Video::Engine::video_engine_vision_start({
		device => '/dev/video0', width => 640, height => 480, fps => 10,
	}, '/tmp/vision-models');
	ok($vision_started->{'ok'}, 'vision start returns the decoded reply');
	my $vision_stopped = JawnOS::Video::Engine::video_engine_vision_stop();
	ok($vision_stopped->{'ok'}, 'vision stop returns the decoded reply');
	my $vision_status = JawnOS::Video::Engine::video_engine_vision_status();
	ok($vision_status->{'ok'}, 'vision status returns the decoded reply');
	my $vision_frame = JawnOS::Video::Engine::video_engine_vision_frame();
	ok($vision_frame->{'ok'}, 'vision frame returns the decoded reply');
	my $vision_held = JawnOS::Video::Engine::video_engine_vision_hold(8000);
	ok($vision_held->{'ok'}, 'vision hold returns the decoded reply');

	my @seen = logged_requests($log);
	is(scalar @seen, 23, 'one request per wrapper call, over separate connections');
	is_deeply([ map { $_->{'cmd'} } @seen ],
		[qw(video video video video video video video param video video video video video video video video video video video video video video video)], 'each wrapper sends its own cmd');

	is($seen[0]{'action'}, 'status', 'available probes with a status command');
	is($seen[1]{'action'}, 'plan', 'plan sends the plan action');
	is_deeply($seen[1]{'plan'}, $plan, 'and forwards the plan unchanged');
	is($seen[2]{'action'}, 'replan', 'replan sends the replan action');
	is_deeply($seen[2]{'plan'}, $plan, 'and forwards the plan unchanged');
	is($seen[3]{'action'}, 'seek', 'seek sends the seek action');
	is($seen[3]{'master_sample'}, 96000, 'with the sample the playhead names');
	is($seen[3]{'rate'}, 48000, 'at the house clock rate');
	is($seen[4]{'action'}, 'start', 'start sends the start action');
	is($seen[5]{'action'}, 'stop', 'stop sends the stop action');
	is($seen[6]{'action'}, 'status', 'status sends the status action');

	is($seen[7]{'cmd'}, 'param', 'param sends the param command');
	is($seen[7]{'target'}, 'video', 'targeted at video');
	is($seen[7]{'name'}, 'brightness.level', 'with the control name');
	is($seen[7]{'value'}, 58, 'and the value');

	is($seen[8]{'action'}, 'record', 'record on sends the record action');
	ok($seen[8]{'on'}, 'record on carries on true');
	is($seen[8]{'path'}, '/tmp/video-take.webm', 'record on names the reserved file');
	is($seen[8]{'crf'}, 30, 'record on carries the quality');
	is($seen[9]{'action'}, 'record', 'record off sends the record action');
	ok(!$seen[9]{'on'}, 'record off carries on false');
	ok(!exists $seen[9]{'path'}, 'record off sends no path');
	ok(!exists $seen[9]{'crf'}, 'record off sends no quality');

	is($seen[10]{'action'}, 'remote_begin', 'remote begin sends its action');
	is($seen[10]{'ice_servers'}[0]{'urls'}, 'stun:stun.l.google.com:19302', 'and forwards the ICE servers');
	is($seen[11]{'action'}, 'remote_answer', 'remote answer sends its action');
	is($seen[11]{'sdp'}, 'v=0 remote-answer', 'and forwards the SDP');
	is($seen[12]{'action'}, 'remote_ice', 'remote ice sends its action');
	is($seen[12]{'candidate'}{'candidate'}, 'candidate:1 1 udp 1 127.0.0.1 9 typ host', 'and forwards the candidate object');
	is($seen[13]{'action'}, 'remote_input', 'remote input sends its action');
	is($seen[13]{'message'}{'key'}, 'x', 'and forwards the logical message');
	is($seen[14]{'action'}, 'remote_camera', 'remote camera sends its action');
	is($seen[14]{'jpeg_b64'}, '/wAA=', 'and forwards the frame');
	is($seen[15]{'action'}, 'remote_poll', 'remote poll sends its action');
	is($seen[16]{'action'}, 'remote_close', 'remote close sends its action');
	is($seen[17]{'action'}, 'cameras', 'cameras sends its action');
	is($seen[18]{'action'}, 'vision_start', 'vision start sends its action');
	is($seen[18]{'source'}{'device'}, '/dev/video0', 'and the camera source');
	is($seen[18]{'model_dir'}, '/tmp/vision-models', 'and the model directory');
	is($seen[19]{'action'}, 'vision_stop', 'vision stop sends its action');
	is($seen[20]{'action'}, 'vision_status', 'vision status sends its action');
	is($seen[21]{'action'}, 'vision_frame', 'vision frame sends its action');
	is($seen[22]{'action'}, 'vision_hold', 'vision hold sends its action');
	is($seen[22]{'ms'}, 8000, 'and the bounded hand-pass lease');

	kill 'KILL', $pid;
	waitpid($pid, 0);
	$server_pids[-1] = undef;
}

# --- a missing engine is a sentence, not a die -------------------------------
SKIP: {
	skip 'no UNIX control socket on Windows', 3 if $^O eq 'MSWin32';
	my $dir = tempdir(CLEANUP => 1);
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/not-here.sock";

	ok(!JawnOS::Video::Engine::video_engine_available(), 'no socket means not available');
	my $answer = eval { JawnOS::Video::Engine::video_engine_status() };
	is($@, '', 'a missing engine does not die');
	is($answer->{'error'}, 'the video engine is not running on this machine',
		'it answers with the not-running sentence')
		or diag explain $answer;
}

# --- a timeout is reported, not hung ----------------------------------------
SKIP: {
	skip 'no UNIX control socket on Windows', 4 if $^O eq 'MSWin32';
	my ($path, undef, $pid) = start_mock(silent => 1);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;

	my $started = time;
	my $answer  = eval {
		JawnOS::Video::Engine::video_engine_command({ cmd => 'video', action => 'status' }, 1)
	};
	my $elapsed = time - $started;

	is($@, '', 'a silent engine does not die');
	is($answer->{'ok'}, 0, 'it answers ok false');
	like($answer->{'error'}, qr/did not answer in time/, 'and names the timeout');
	cmp_ok($elapsed, '<', 4, 'the read is bounded by the alarm');

	kill 'KILL', $pid;
	waitpid($pid, 0);
	$server_pids[-1] = undef;
}

# --- a stop that did not stop in time is retried once, no other reply is -----
SKIP: {
	skip 'no UNIX control socket on Windows', 6 if $^O eq 'MSWin32';

	my ($path, $log, $pid) = start_mock(stop_replies => [
		'{"ok":0,"error":"the video worker did not stop in time"}',
		'{"ok":1,"running":false}',
	]);
	{
		local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
		my $reply = JawnOS::Video::Engine::video_engine_stop();
		ok($reply->{'ok'}, 'a stop answered did-not-stop-in-time is retried and returns the second reply');
		my @seen = logged_requests($log);
		is(scalar @seen, 2, 'the retry sends exactly one further stop');
		is_deeply([ map { $_->{'action'} } @seen ], ['stop', 'stop'],
			'and both requests are the stop action');
	}
	kill 'KILL', $pid;
	waitpid($pid, 0);
	$server_pids[-1] = undef;

	my ($path2, $log2, $pid2) = start_mock(stop_replies => [
		'{"ok":0,"error":"the video worker is busy"}',
		'{"ok":1,"running":false}',
	]);
	{
		local $ENV{JAWNOS_VIDEO_SOCKET} = $path2;
		my $reply = JawnOS::Video::Engine::video_engine_stop();
		is($reply->{'ok'}, 0, 'any other stop error is returned as-is');
		like($reply->{'error'}, qr/busy/, 'and carries its own error text');
		is(scalar logged_requests($log2), 1, 'with no retry sent');
	}
	kill 'KILL', $pid2;
	waitpid($pid2, 0);
	$server_pids[-1] = undef;
}

done_testing;

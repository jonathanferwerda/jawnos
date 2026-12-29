# tests-for: perl/Music/04_music_websockets.pl lib/JawnOS/Video/Engine.pm public/js/manager/studio/05_inputs.js public/js/manager/studio/22_video_switcher.js engine/crates/jawn-video-core/src/camera_watch.rs engine/crates/jawn-video-core/src/camera.rs engine/crates/jawn-video/src/serve.rs docs/video-engine.md docs/vision-engine.md perl/help/topics_apps.pl
# covers:    Studio's channel camera engine-first path: the manager websocket
#            relay for engine camera watches, the engine client wrappers and
#            the page's JVID canvas capture with the getUserMedia fallback and
#            the explicit device-busy sentence.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Cwd qw(abs_path);
use JawnOSTest;
use JawnOS::Video::Engine ();

my $root = abs_path("$FindBin::Bin/..");
sub slurp { my ($f) = @_; return read_file("$root/$f", binmode => ':utf8') }

# --- load the websocket file without a Mojolicious app -----------------------
{
	package StudioCameraFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package StudioCameraFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return StudioCameraFakeRoutes->new(shift) }
}

package main;

our $APP = StudioCameraFakeApp->new;
*Manager::app = sub { $APP };

my $source = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $source;
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');
is(ref $APP->{routes}{'/manager/studio/camera'}, 'CODE',
	'the studio camera websocket is registered');
is(ref $APP->{routes}{'/manager/studio/video'}, 'CODE',
	'the studio video websocket is still registered');

# --- the start request is validated before the engine sees it ----------------
{
	my ($error, $id, $spec) = Manager::studio_camera_watch_request({
		action => 'start', id => 'cam1', device => '/dev/video0',
		width => 640, height => 480, fps => 15,
	});
	ok(!defined $error, 'a well-formed start is accepted') or diag($error);
	is($id, 'cam1', 'the watch id is kept');
	is_deeply($spec,
		{ kind => 'camera', device => '/dev/video0', width => 640, height => 480, fps => 15 },
		'the engine gets the camera source shape');

	($error) = Manager::studio_camera_watch_request({ id => 'bad id!', device => '/dev/video0' });
	ok(defined $error, 'an invalid watch id is refused');
	like($error, qr/id/, 'the refusal names the id');

	($error) = Manager::studio_camera_watch_request({ id => 'cam1', device => '/tmp/video0' });
	ok(defined $error, 'a device outside /dev/ is refused');
	like($error, qr{/dev/}, 'the refusal names the device rule');

	($error) = Manager::studio_camera_watch_request({ id => 'cam1', device => '/dev/video0', fps => 0 });
	ok(defined $error, 'an out-of-range rate is refused');
	like($error, qr/fps/, 'the refusal names the rate');

	($error, $id, $spec) = Manager::studio_camera_watch_request({ id => 'cam2', device => '/dev/video0' });
	ok(!defined $error, 'the defaults fill a camera source') or diag($error);
	is_deeply($spec,
		{ kind => 'camera', device => '/dev/video0', width => 640, height => 480, fps => 15 },
		'the default mode is 640x480 at 15 fps');
}

# --- the engine client forwards the watch commands ---------------------------
{
	my @seen;
	local *JawnOS::Video::Engine::video_engine_command = sub {
		my ($request) = @_;
		push @seen, $request;
		return { ok => 1, watch => { port => 1234 } };
	};
	my $answer = JawnOS::Video::Engine::video_engine_camera_watch_start(
		'cam1', { kind => 'camera', device => '/dev/video0', width => 640, height => 480, fps => 15 });
	is($answer->{ok}, 1, 'start relays the engine reply');
	JawnOS::Video::Engine::video_engine_camera_watch_stop('cam1');
	JawnOS::Video::Engine::video_engine_camera_watch_status();
	is($seen[0]{action}, 'camera_watch_start', 'the start action is sent');
	is($seen[0]{id}, 'cam1', 'with the watch id');
	is($seen[0]{source}{kind}, 'camera', 'and the camera source');
	is($seen[1]{action}, 'camera_watch_stop', 'the stop action is sent');
	is($seen[1]{id}, 'cam1', 'with the watch id');
	is($seen[2]{action}, 'camera_watch_status', 'the status action is sent');
}

# --- the relay streams JVID frames and stops the watch -----------------------
my $ws = slurp('perl/Music/04_music_websockets.pl');
like($ws, qr{websocket\('/manager/studio/camera'}, 'the camera relay route is in the websocket file');
like($ws, qr/studio_camera_watch_request\(\$d\)/, 'the relay validates the start request');
like($ws, qr/video_engine_camera_watch_start\(\$id, \$spec\)/, 'it starts an engine camera watch');
like($ws, qr/studio_video_frames\(\$st->\{'buffer'\}\)/, 'it parses the loopback JVID stream with the shared parser');
like($ws, qr/\{ binary => \$frame \}/, 'it relays each frame as one binary message');
like($ws, qr/my \$watch_error = sub/, 'it reads the stopped watch sentence');
like($ws, qr/\$reply->\(\{ ok => 0, error => length \$error \? \$error : 'the camera stream stopped' \}\)/, 'a stopped watch sends its sentence to the page');
like($ws, qr/video_engine_camera_watch_stop\(\$id\)/, 'closing the socket stops the watch');
like($ws, qr/max_websocket_size\(\$studio_video_frame_cap \+ 4096\)/,
	'the video socket raises the incoming cap for browser-published camera frames');

# --- the page is engine-first with a browser fallback ------------------------
my $inputs = slurp('public/js/manager/studio/05_inputs.js');
my $switcher = slurp('public/js/manager/studio/22_video_switcher.js');
like($inputs, qr/studioCameraEngineOpen\(ch, plug\)/, 'a channel camera tries the engine first');
like($inputs, qr/getUserMedia\(constraints\)/, 'getUserMedia remains the fallback');
like($inputs, qr/studioCameraEngineStop\(ch\)/, 'closing the channel stops the engine watch');
like($inputs, qr/studioCameraBusyText\(e\)/, 'a browser camera failure is checked for the busy sentence');
like($inputs, qr/studioCameraEngineStatus\(busy\)/, 'the busy sentence is shown as the status');
like($switcher, qr{/manager/studio/camera}, 'the page opens the manager camera socket');
like($switcher, qr/canvas\.captureStream\(mode\.fps\)/, 'the engine frames become a MediaStream track through a canvas');
like($switcher, qr/function studioCameraEngineJvid/, 'one JVID decoder reads the engine frame');
like($switcher, qr/function studioCameraEngineDeviceMatch/, 'the browser camera label maps to a native device');
like($switcher, qr/function studioCameraBusyText/, 'the busy sentence is one helper');
like($switcher, qr/The camera is busy \(another application is using it\)\./, 'the busy sentence is explicit');
like($switcher, qr/already open\|busy\|in use/, 'an engine busy refusal is recognised');
like($switcher, qr/function studioCameraEngineChannelSource\(ch\)/,
	'an engine-backed channel exposes its engine camera source');
like($switcher, qr/if \(!studioVideoDisplayed\.preview && typeof studioCameraEngineChannelSource === 'function'\)/,
	'a single displayed engine camera is the program source directly');
like($switcher, qr/kind: 'camera', device: engine\.device,/,
	'the direct program source is the native camera, not a publish sink');
like($switcher, qr/studioCameraEngineChannelSource\(ch\)\) \{\s*\n\s*return;/,
	'the direct program channel is left out of the publish camera map');
like($switcher, qr/state\.camera = \{/,
	'the engine camera watch reply records the real capture mode');

# --- docs and help name the engine camera and the busy status ----------------
my $video_doc = slurp('docs/video-engine.md');
like($video_doc, qr/camera_watch_start/, 'the video engine doc names the camera watch action');
like($video_doc, qr/is busy \(another application is using it\)/,
	'the video engine doc names the busy sentence');
my $topic = slurp('perl/help/topics_apps.pl');
like($topic, qr/channel camera is captured by the engine/,
	'the Studio help topic says a channel camera is captured by the engine');
like($topic, qr/camera is busy/, 'the Studio help topic explains the busy status');

done_testing();

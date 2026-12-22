# tests-for: perl/Music/04_music_websockets.pl lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm
# covers:    The Studio video engine's source selector: the test default, a
#            path resolved inside the same media roots /file_open uses (and
#            refused when relative, climbing, missing, non-video or outside),
#            a take's server URL resolved through the take-file or file_open
#            rule, a browser blob refused with one sentence, a native V4L2
#            camera source, the engine's camera list action and route, and the
#            Music app's current file read through its player cache when the
#            helper exists and refused when it does not.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use Cwd qw(abs_path);
use JawnOSTest;
use JawnOS::Video::Engine ();

my $root = abs_path("$FindBin::Bin/..");

# --- load the websocket file without a Mojolicious app -----------------------
# The file registers its routes at load time. The fake app only records that
# call; the source helpers below run on their own.

our $APP;
{
	package StudioSourceFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package StudioSourceFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return StudioSourceFakeRoutes->new(shift) }
}

package main;

$APP = StudioSourceFakeApp->new;
*Manager::app = sub { $APP };

my $source = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $source;
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');
is(ref $APP->{routes}{'/manager/studio/video'}, 'CODE',
	'the studio video websocket is registered');

# --- a house-shaped sandbox: home and the media shelf are the roots ---------
# Same shape as the real roots media_path_allowed consults, all under a tempdir.
my $tmp = tempdir(CLEANUP => 1);
my $home = "$tmp/home";
my $media = "$tmp/media";
my $outside = "$tmp/elsewhere";
make_path($home, $media, $outside);

my $video = "$media/movie.mp4";
my $video_home = "$home/take.mkv";
my $audio = "$media/song.wav";
my $outside_video = "$outside/secret.mp4";
write_file($_, 'fake bytes') for ($video, $video_home, $audio, $outside_video);

# Load the archive helper once before shadowing the settings that feed it, so
# the local below replaces a real sub rather than racing the lazy loader.
subs::archive_root();

# --- the test default --------------------------------------------------------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'test' });
	ok(!defined $error, 'the test source is accepted');
	is_deeply($spec,
		{ kind => 'test', width => 320, height => 240, fps => 15, frames => 300 },
		'the test source keeps the deterministic pattern');
}

# --- a path inside a media root ---------------------------------------------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'path', path => $video });
	ok(!defined $error, 'a video under the media root is accepted') or diag($error);
	is($spec->{'kind'}, 'ffmpeg', 'a file source becomes an ffmpeg source');
	is($spec->{'path'}, abs_path($video), 'the path is absolute and resolved');

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'path', path => $video_home });
	ok(!defined $error, 'a video under home is accepted too') or diag($error);

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'path', path => $outside_video });
	ok(defined $error, 'a video outside every root is refused');
	like($error, qr/outside the media folders/, 'the refusal names the media folders');

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'path', path => 'movie.mp4' });
	ok(defined $error, 'a relative path is refused');
	like($error, qr/absolute/, 'the refusal asks for an absolute path');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'path', path => "$media/../elsewhere/secret.mp4",
	});
	ok(defined $error, 'a climbing path is refused');
	like($error, qr/\.\./, 'the refusal names the .. component');

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'path', path => $audio });
	ok(defined $error, 'a WAV named as a path is refused');
	like($error, qr/not a video file/, 'the refusal says it is not video');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'path', path => "$media/missing.mp4",
	});
	ok(defined $error, 'a missing file is refused');
	like($error, qr/does not exist/, 'the refusal says the file is missing');
}

# --- a take: a browser blob is never a server file --------------------------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	my ($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'take', src => 'blob:https://127.0.0.1:3000/9a0f',
	});
	ok(defined $error, 'a blob take is refused');
	like($error, qr/save or import it as a server file first/,
		'the refusal tells the person to save or import the take');
}

# --- a take: the server's take-file rule is the authority --------------------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	my $take_wav = "$media/studio-take-1700000000-1.wav";
	write_file($take_wav, 'RIFF');
	my $asked;
	local *Manager::studio_engine_take_source_path = sub {
		my ($src) = @_;
		$asked = $src;
		return $src =~ m{studio-take-1700000000-1\.wav} ? $take_wav : undef;
	};

	my $url = '/manager/studio/take_file?file=' . $take_wav;
	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'take', src => $url });
	is($asked, $url, 'the take-file URL is handed to the recording helper');
	ok(defined $error, 'a WAV take is refused by the video extension');
	like($error, qr/audio, not a video file/, 'the refusal keeps the mapping honest');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'take', src => '/manager/studio/take_file?file=/elsewhere/studio-take-1-1.wav',
	});
	ok(defined $error, 'a take the helper does not recognise is refused');
	like($error, qr/not a recorded take/, 'the refusal says it is not a recorded take');
}

# --- a take: a file_open URL uses the route's own path validation -----------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	my ($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'take', src => '/file_open?file=' . $video,
	});
	ok(!defined $error, 'a file_open URL to a video is accepted') or diag($error);
	is($spec->{'path'}, abs_path($video), 'the file_open URL resolves to the absolute path');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'take', src => '/file_open?file=' . $audio,
	});
	ok(defined $error, 'a file_open URL to audio is refused');
	like($error, qr/not a video file/, 'the file_open refusal says it is not video');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'take', src => '/file_open?file=' . $outside_video,
	});
	ok(defined $error, 'a file_open URL outside the roots is refused');
	like($error, qr/outside the media folders/, 'the file_open refusal names the roots');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'take', src => '/file_open?file=' . $media . '/../elsewhere/secret.mp4',
	});
	ok(defined $error, 'a file_open URL that climbs is refused');
	like($error, qr/\.\./, 'the file_open refusal names the .. component');
}

# --- Music: the player cache helper, present and absent ---------------------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	ok(!defined &Manager::music_transport_state,
		'the Music player helper is absent in this harness');
	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'music' });
	ok(defined $error, 'a Music source without the helper is refused');
	like($error, qr/Music track cannot be read/, 'the refusal says the track cannot be read');
}

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	local *Manager::music_transport_state = sub {
		return { ok => 1, file => '/file_open?file=' . $video, remote_uuid => '' };
	};
	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'music' });
	ok(!defined $error, 'the current Music file is resolved') or diag($error);
	is($spec->{'path'}, abs_path($video), 'the Music file_open URL resolves to the path');
}

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	local *Manager::music_transport_state = sub {
		return { ok => 1, file => $video, remote_uuid => 'peer-uuid' };
	};
	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'music' });
	ok(defined $error, 'a track that lives on a peer is refused');
	like($error, qr/another machine/, 'the refusal says the track is on another machine');

	local *Manager::music_transport_state = sub { return { ok => 1, file => '' } };
	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'music' });
	ok(defined $error, 'no current track is refused');
	like($error, qr/not playing a track/, 'the refusal says Music is not playing');
}

# --- a publish source names an engine camera, not a file ---------------------

{
	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'publish', id => 'cam2' });
	ok(!defined $error, 'a publish source is accepted') or diag($error);
	is_deeply($spec, { kind => 'publish', id => 'cam2' },
		'a publish source keeps its id and resolves no path');

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'publish', id => 'bad id!' });
	ok(defined $error, 'an unbounded publish id is refused');
	like($error, qr/bounded camera id/, 'the refusal names the id rule');

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'publish' });
	ok(defined $error, 'a publish source without an id is refused');

	($error, $spec) = Manager::studio_video_source_resolve({ kind => 'dance' });
	like($error, qr/camera/, 'the kind refusal names camera too');
}

# --- a native camera source names a /dev node -------------------------------

{
	my ($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'camera', device => '/dev/video0',
	});
	ok(!defined $error, 'a native camera source is accepted') or diag($error);
	is_deeply($spec,
		{ kind => 'camera', device => '/dev/video0', width => 1280, height => 720, fps => 15 },
		'a native camera source keeps the device and the default mode');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'camera', device => '/dev/video2', width => 640, height => 480, fps => 10,
	});
	ok(!defined $error, 'a native camera source accepts an explicit mode') or diag($error);
	is_deeply($spec,
		{ kind => 'camera', device => '/dev/video2', width => 640, height => 480, fps => 10 },
		'the explicit mode is carried');

	for my $bad (undef, '', 'video0', '/tmp/video0', '/dev/../video0') {
		($error, $spec) = Manager::studio_video_source_resolve({
			kind => 'camera', defined $bad ? (device => $bad) : (),
		});
		ok(defined $error, 'a camera device outside /dev/ is refused');
		like($error, qr#/dev/#, 'the refusal names the /dev/ rule');
	}

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'camera', device => '/dev/video0', width => 0,
	});
	ok(defined $error, 'a zero camera width is refused');
	like($error, qr/width/, 'the refusal names the width');

	($error, $spec) = Manager::studio_video_source_resolve({
		kind => 'camera', device => '/dev/video0', fps => 120,
	});
	ok(defined $error, 'an unsupported camera rate is refused');
	like($error, qr/fps/, 'the refusal names the rate');
}

# --- the engine's camera list and route --------------------------------------

{
	my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc9.pm");
	my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
	like($routes, qr/\[\s*44047\s*,\s*'get'\s*,\s*'\/manager\/studio\/cameras'\s*,\s*'action_44047'\s*\]/,
		'GET /manager/studio/cameras is registered with its action');
	like($controller, qr/^sub action_44047\b/m, 'the controller defines action_44047');

	my $reply = { ok => 1, supported => 1, cameras => [{ path => '/dev/video0', name => 'Cam', index => 0 }] };
	local *JawnOS::Video::Engine::video_engine_cameras = sub {
		return $reply;
	};
	my $answer = Manager::studio_video_command('cameras', {});
	is_deeply($answer, $reply, 'the cameras action relays the engine list');
}

# --- the command builds the engine plan from the resolved source -------------

{
	local $subs::home_dir = $home;
	local $subs::config = {};
	local *subs::setting_grabber = sub { return undef };
	local $gb::tmp_dir = $media;

	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		my ($plan) = @_;
		return { ok => 1, plan => $plan };
	};

	my $reply = Manager::studio_video_command('plan', { source => { kind => 'path', path => $video } });
	is($reply->{'ok'}, 1, 'a resolvable source is planned');
	is_deeply($reply->{'plan'}{'source'}, { kind => 'ffmpeg', path => abs_path($video) },
		'the plan carries the resolved absolute path');

	$reply = Manager::studio_video_command('plan', {
		source => { kind => 'camera', device => '/dev/video0', width => 640, height => 480, fps => 10 },
	});
	is($reply->{'ok'}, 1, 'a native camera source is planned');
	is_deeply($reply->{'plan'}{'source'},
		{ kind => 'camera', device => '/dev/video0', width => 640, height => 480, fps => 10 },
		'the plan carries the resolved camera source');
	is_deeply($reply->{'plan'}{'inserts'}, [], 'the plan starts with no inserts');
	is_deeply($reply->{'plan'}{'sinks'}, [
		{ kind => 'preview',   port => 0 },
		{ kind => 'broadcast', port => 0, format => 'jvid' },
	], 'the plan asks for a preview and a broadcast sink, raw JVID by default');
	is($reply->{'plan'}{'max_height'}, 720, 'the source plan defaults to a 720 height cap');
	is($reply->{'plan'}{'max_fps'}, 30, 'and a 30 fps cap');

	$reply = Manager::studio_video_command('plan', {
		source => { kind => 'path', path => $video }, max_height => 360,
	});
	is($reply->{'plan'}{'max_height'}, 360, 'a client-sent height cap wins over the default');

	$reply = Manager::studio_video_command('plan',
		{ source => { kind => 'path', path => $video }, broadcast_format => 'mjpeg' });
	is_deeply($reply->{'plan'}{'sinks'}, [
		{ kind => 'preview',   port => 0 },
		{ kind => 'broadcast', port => 0, format => 'mjpeg' },
	], 'a chosen Motion JPEG format reaches the broadcast sink');

	$reply = Manager::studio_video_command('plan',
		{ source => { kind => 'path', path => $video }, broadcast_format => 'mpeg' });
	is($reply->{'ok'}, 0, 'an unknown broadcast format is refused');
	is($reply->{'error'}, 'unknown broadcast format "mpeg"; expected "jvid" or "mjpeg"',
		'with one sentence naming both formats');

	$reply = Manager::studio_video_command('plan', {
		source => { kind => 'path', path => $video },
		sources => {
			cam1 => { kind => 'publish', id => 'cam1' },
			'bad id!' => { kind => 'publish', id => 'cam1' },
			cam3 => 'not a source',
		},
		displayed => [ 'cam1', 'bad id!', { id => 'cam2' }, 'cam2' ],
	});
	is_deeply($reply->{'plan'}{'sources'}, { cam1 => { kind => 'publish', id => 'cam1' } },
		'a source hash survives, and only its valid entries do');
	is_deeply($reply->{'plan'}{'displayed'}, [ 'cam1', 'cam2' ],
		'the displayed order keeps bounded ids and drops the rest');
	is($reply->{'plan'}{'source'}{'kind'}, 'ffmpeg',
		'the program source is still resolved beside the camera map');
	is_deeply($reply->{'plan'}{'sinks'}, [
		{ kind => 'preview',   port => 0 },
		{ kind => 'broadcast', port => 0, format => 'jvid' },
	], 'the preview and broadcast sinks are unchanged');

	$reply = Manager::studio_video_command('plan', {
		plan => { fps => 15 },
		sources => { cam2 => { kind => 'publish', id => 'cam2' } },
		displayed => ['cam2'],
	});
	is_deeply($reply->{'plan'}{'sources'}, { cam2 => { kind => 'publish', id => 'cam2' } },
		'a bare plan is merged too');
	is_deeply($reply->{'plan'}{'displayed'}, ['cam2'], 'and carries the displayed order');
	is($reply->{'plan'}{'fps'}, 15, 'the browser plan is otherwise untouched');

	$reply = Manager::studio_video_command('plan', { plan => { fps => 15 } });
	is_deeply($reply->{'plan'}, { fps => 15 }, 'a bare plan still passes through');

	$reply = Manager::studio_video_command('plan', { source => { kind => 'path', path => 'relative.mp4' } });
	is($reply->{'ok'}, 0, 'a refused source is not planned');
	like($reply->{'error'}, qr/absolute/, 'the refusal is one sentence');

	$reply = Manager::studio_video_command('plan', {});
	is($reply->{'ok'}, 0, 'a plan with neither source nor plan is refused');
	like($reply->{'error'}, qr/source/, 'the refusal asks for a source');
}

done_testing();

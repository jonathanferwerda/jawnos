# tests-for: perl/Music/04_music_websockets.pl lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/AuthPolicy.pm public/js/manager/studio/22_video_switcher.js public/js/manager/studio/05_inputs.js perl/help/topics_apps.pl docs/video-engine.md engine/crates/jawn-video-core/src/camera_watch.rs engine/crates/jawn-video/src/serve.rs
# covers:    cameras shared between machines: the peer camera websocket role on
#            the provider's engine watch, the consumer proxy over the signed
#            peer rail, the relayed camera list, the channel picker rows and
#            the no-local-fallback rule for a named remote camera.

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
	package CameraShareFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package CameraShareFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return CameraShareFakeRoutes->new(shift) }
}

package main;

our $APP = CameraShareFakeApp->new;
*Manager::app = sub { $APP };

my $source = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $source;
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');
is(ref $APP->{routes}{'/manager/studio/camera'}, 'CODE',
	'the studio camera websocket is registered');

# --- the target value is a bounded peer identity -----------------------------
{
	my ($target, $error) = Manager::studio_camera_target_request(undef);
	ok(!defined $target && !defined $error, 'no target is this machine');
	($target, $error) = Manager::studio_camera_target_request('local');
	ok(!defined $target && !defined $error, 'local is this machine');
	($target, $error) = Manager::studio_camera_target_request('  laptop-uuid  ');
	is($target, 'laptop-uuid', 'a peer uuid is trimmed and kept');
	($target, $error) = Manager::studio_camera_target_request('x' x 129);
	ok(!defined $target, 'an over-long target is refused');
	like($error || '', qr/too long/, 'and names the limit');
	($target, $error) = Manager::studio_camera_target_request("bad\ntarget");
	ok(!defined $target, 'a control character is refused');
	like($error || '', qr/invalid/, 'and names the invalid character');
}

# --- a peer row is found by any identity the picker knows --------------------
{
	local *subs::remote_machine_lister = sub {
		return [
			{ uuid => 'u1', signatorial => 's1', fqdn => 'laptop', ip => '/home/jawn', hostname => 'lap', device => 'laptop' },
			{ uuid => 'u2', signatorial => 's2', hostname => 'srv', device => 'server' },
		];
	};
	is(Manager::studio_camera_peer_row('u1')->{uuid}, 'u1', 'a peer is found by uuid');
	is(Manager::studio_camera_peer_row('s1')->{uuid}, 'u1', 'and by signatorial');
	is(Manager::studio_camera_peer_row('laptop')->{uuid}, 'u1', 'and by fqdn');
	is(Manager::studio_camera_peer_row('lap')->{uuid}, 'u1', 'and by hostname');
	ok(!Manager::studio_camera_peer_row('u2'), 'a server is never a camera peer');
	ok(!Manager::studio_camera_peer_row('nobody'), 'an unknown name is not a peer');
}

# --- the peer camera URL follows the Music video rail's host and port --------
{
	local *subs::peer_live_manager = sub { return 'https://laptop:8443' };
	local *subs::peer_secure_url = sub {
		my ($rm, $uri) = @_;
		return ($uri, 1, 49152);
	};
	my ($uri, $verified, $listener) = Manager::studio_camera_peer_uri({
		ws_port => '9443', ip => '/home/jawn', manager => 'https://laptop:8443',
	});
	is($uri, 'wss://laptop:9443/manager/studio/camera', 'the signed camera websocket path is built');
	is($verified, 1, 'the verified listener is kept');
	is($listener, 49152, 'and its port is the one to dial');
}

# --- a stopped watch sentence reaches the consumer ---------------------------
{
	local *JawnOS::Video::Engine::video_engine_camera_watch_status = sub {
		return { ok => 1, watches => [
			{ id => 'peer-abc', error => 'camera /dev/video0 is busy (another application is using it)' },
		] };
	};
	is(Manager::studio_camera_watch_error('peer-abc'),
		'camera /dev/video0 is busy (another application is using it)',
		'the peer watch busy sentence is relayed');
	is(Manager::studio_camera_watch_error('missing'), '', 'an unknown watch has no sentence');
}

# --- the route serves a peer and proxies a named peer ------------------------
my $ws = slurp('perl/Music/04_music_websockets.pl');
like($ws, qr#param\('peer'\).*\\A\(\?:1\|yes\)\\z#s,
	'the camera route has a peer role');
like($ws, qr#peer_verify\(\$c, \$rm\)#, 'the peer role verifies the pinned peer key');
like($ws, qr#db_select\('remote_machines', undef, \{ signatorial => \$caller \}\)#,
	'and looks the caller up by its signatorial');
like($ws, qr#studio_camera_watch_request\(\{# , 'the peer role validates its device and mode');
like($ws, qr#\$id = 'peer-'#, 'its watch has a peer-scoped id');
like($ws, qr#studio_camera_peer_row\(\$target\)#, 'the consumer resolves the named peer');
like($ws, qr#studio_camera_peer_uri\(\$peer\)#, 'and builds its signed camera URL');
like($ws, qr#peer_sign_request\(\$tx->req\)#, 'the dial signs the peer request');
like($ws, qr#max_websocket_size\(\$studio_video_frame_cap \+ 4096\)#, 'and raises the upgraded peer socket incoming frame cap');
like($ws, qr#peer=1&signatorial=#, 'the peer is told who is asking');
like($ws, qr#'the remote camera stream stopped'#, 'a dropped peer stream sends a sentence');
like($ws, qr#'that machine is not reachable'#, 'an unknown peer is named as unreachable');
like($ws, qr#peer_started#, 'a remote start is latched like a local watch id');
like($ws, qr#close_peer->\(\)#, 'closing the page socket closes the peer socket');
like($ws, qr#&format=mjpeg#, 'the peer share asks for the compressed MJPEG framing');
like($ws, qr#format => \$c->param\('format'\)#, 'the provider passes the chosen format to its engine watch');
like($ws, qr#the camera watch format must be jvid or mjpeg#, 'the watch request refuses an unknown format');
like($ws, qr#format => \$watch->\{'format'\} // \$st->\{'spec'\}\{'format'\} // 'jvid'#,
	'the provider reports the watch format back to the consumer');

# --- the controller relays the peer camera list ------------------------------
require "./lib/JawnOS/Controller/manager_misc9.pm";
{
	package CameraShareClient;
	sub new {
		my ($class, %opt) = @_;
		return bless {
			json => undef, status => 200, params => { %{ $opt{params} || {} } },
			session => $opt{session} || {}, stash => $opt{stash} || {},
			body => $opt{body} || '',
		}, $class;
	}
	sub render { my ($self, %args) = @_; $self->{json} = $args{json}; $self->{status} = $args{status} || 200; }
	sub param {
		my ($self, $name, $value) = @_;
		if (@_ > 2) { $self->{params}{$name} = $value; return $value; }
		return $self->{params}{$name};
	}
	sub session {
		my ($self, $name) = @_;
		return $self->{session}{$name};
	}
	sub stash {
		my ($self, $name) = @_;
		return $self->{stash}{$name};
	}
	sub req {
		my ($self) = @_;
		return bless { self => $self }, 'CameraShareClientReq';
	}
	package CameraShareClientReq;
	sub json { return {}; }
	sub body { return $_[0]->{self}{body}; }
	sub query_params {
		my ($self) = @_;
		return bless { self => $self->{self} }, 'CameraShareClientQuery';
	}
	package CameraShareClientQuery;
	sub append {
		my ($self, $name, $value) = @_;
		$self->{self}{self}{params}{$name} = $value;
		return $self;
	}
	package main;
}

{
	my $reply = { ok => 1, cameras => [ { path => '/dev/video0', name => 'Cam', index => 0 } ] };
	local *JawnOS::Video::Engine::video_engine_cameras = sub { return $reply };
	local *Manager::studio_remote_peer = sub { return { uuid => 'peer-uuid', signatorial => 'peer-sig' } };
	local *Manager::studio_remote_relay = sub {
		my ($c) = @_;
		return { ok => 1, cameras => [ { path => '/dev/video2', name => 'Peer Cam', index => 0 } ] };
	};

	my $c = CameraShareClient->new(session => { authentication => 'approved' });
	Manager::action_44047($c);
	is_deeply($c->{json}, $reply, 'a local read answers this machine\'s cameras');

	$c = CameraShareClient->new(
		session => { authentication => 'approved' },
		params => { target => 'peer-uuid' },
	);
	Manager::action_44047($c);
	is($c->{json}{ok}, 1, 'a named peer is relayed');
	is($c->{json}{cameras}[0]{name}, 'Peer Cam', 'and its camera list is returned');

	$c = CameraShareClient->new(params => { remoted => 'yes' });
	Manager::action_44047($c);
	is($c->{status}, 403, 'a relayed read without a proved peer is refused');
	is($c->{json}{ok}, 0, 'and answers not ok');

	$c = CameraShareClient->new(params => { remoted => 'yes' }, stash => { peer_verified_key => 'peer-key' });
	Manager::action_44047($c);
	is($c->{json}{ok}, 1, 'a proved peer reads this machine\'s cameras');

	$c = CameraShareClient->new();
	Manager::action_44047($c);
	is($c->{status}, 403, 'a local read without a session is refused');
}

# --- the page lists peer cameras and never opens a local camera instead ------
my $switcher = slurp('public/js/manager/studio/22_video_switcher.js');
my $inputs = slurp('public/js/manager/studio/05_inputs.js');
like($switcher, qr#function studioRemoteCamerasLoad\(force\)#, 'the page loads peer cameras');
like($switcher, qr#url: '/manager/studio/remote_machines'#, 'it asks for the active machines');
like($switcher, qr#data: \{ target: uuid \}#, 'and relays each peer\'s camera list');
like($switcher, qr#function studioRemoteCamerasFill\(panel\)#, 'it appends peer cameras to the picker');
like($switcher, qr#'data-machine': cam\.machine#, 'a row names the peer machine');
like($switcher, qr#'data-device': cam\.path#, 'and the peer device path');
like($switcher, qr#plug\['machine'\]#, 'the camera open reads the plug machine');
like($switcher, qr#start\.target = target#, 'the start message carries the target');
like($switcher, qr#if \(state\.remote\) \{ return null; \}#,
	'a remote camera is not a direct local engine camera source');
like($switcher, qr#function studioCameraEngineMvid\(buffer\)#, 'the page decodes the MVID camera frame');
like($switcher, qr#bytes\[0\] !== 0x44 \|\| bytes\[1\] !== 0x49 \|\| bytes\[2\] !== 0x56 \|\| bytes\[3\] !== 0x4d#,
	'and recognises the DIVM magic');
like($switcher, qr#createImageBitmap\(new Blob\(\[ mvid\.jpeg \]#, 'and draws each JPEG through createImageBitmap');
like($switcher, qr#ctx\.drawImage\(source, 0, 0, w, h\)#, 'painting the decoded picture on the channel canvas');
like($switcher, qr#if \(reply\.camera\.machine\)#, 'the reply machine is remembered');
like($inputs, qr#studioRemoteCamerasLoad\(\)#, 'opening the input picker loads peer cameras');
like($inputs, qr#studioRemoteCamerasFill\(sis\)#, 'and appends their rows before highlighting');
like($inputs, qr#data\.machine = machine#, 'the chosen plug saves the peer machine');
like($inputs, qr#if \(remote_camera && !engine_stream\)#, 'a named remote camera has no local fallback');
like($inputs, qr#The camera on that machine is not available\.#, 'and says when it cannot be opened');
like($inputs, qr#if \(row\.attr\('data-machine'\)\) \{ return false; \}#,
	'the local usermedia highlight skips peer rows');
like($inputs, qr#information\['machine'\]#, 'reopening a jack highlights its peer camera row');
my $auth = slurp('lib/JawnOS/AuthPolicy.pm');
like($auth, qr#'/manager/studio/camera', '/manager/studio/cameras'#,
	'the camera share rail is session-exempt for peer signatures');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr#Cameras on another linked machine that has the video engine are offered in the input picker#,
	'the Studio help topic explains cameras on other machines');
like($help, qr#this machine\\'s own camera is not opened instead#,
	'and that a failed remote camera does not open a local one');
like($help, qr#compressed Motion JPEG#,
	'and that the remote picture is sent compressed');

done_testing();

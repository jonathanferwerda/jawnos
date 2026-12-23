# tests-for: lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Video/Engine.pm
# covers:    the vision worker's route surface: status, start, stop and the
#            packed frame for a browser face check, with the model directory and
#            camera chosen on the server and the browser fallback when the
#            models or a camera are missing.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();

require 'JawnOS/Routes.pm';
require JawnOS::Video::Engine;
require "./lib/JawnOS/Controller/manager_misc9.pm";

my $table = JawnOS::Routes->table;
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{$table};
is($route{'get /manager/vision/status'},  'action_99979', 'GET /manager/vision/status is registered');
is($route{'post /manager/vision/start'},  'action_99980', 'POST /manager/vision/start is registered');
is($route{'post /manager/vision/stop'},   'action_99981', 'POST /manager/vision/stop is registered');
is($route{'get /manager/vision/frame'},   'action_99982', 'GET /manager/vision/frame is registered');
is($route{'post /manager/vision/hold'},   'action_99983', 'POST /manager/vision/hold is registered');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
like($controller, qr/^sub action_99979\b/m, 'the controller defines the status action');
like($controller, qr/^sub action_99980\b/m, 'the controller defines the start action');
like($controller, qr/^sub action_99981\b/m, 'the controller defines the stop action');
like($controller, qr/^sub action_99982\b/m, 'the controller defines the frame action');
like($controller, qr/^sub action_99983\b/m, 'the controller defines the hold action');
like($controller, qr/^sub _vision_models_dir\b/m, 'and the server-side model directory helper');

{
	package FakeVisionClient;
	sub new {
		my ($class, %args) = @_;
		return bless { json => undef, status => undef, params => $args{params} || {} }, $class;
	}
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		$self->{'status'} = $args{'status'};
	}
	sub param {
		my ($self, $name) = @_;
		return $self->{'params'}{$name};
	}
}

sub model_dir {
	my @names = qw(face_detector.tflite face_landmarks_detector.tflite
		hand_detector.tflite hand_landmarks_detector.tflite
		gesture_embedder.tflite canned_gesture_classifier.tflite);
	my $dir = tempdir(CLEANUP => 1);
	for my $name (@names) {
		open(my $fh, '>', "$dir/$name") or die "$dir/$name: $!";
		close $fh;
	}
	return $dir;
}

# --- status and frame relay the engine reply ---------------------------------
{
	local *JawnOS::Video::Engine::video_engine_vision_status = sub {
		return { ok => 1, vision => { running => 1, face => 1 } };
	};
	my $c = FakeVisionClient->new;
	Manager::action_99979($c);
	is($c->{'json'}{'ok'}, 1, 'status relays the engine ok');
	is($c->{'json'}{'vision'}{'running'}, 1, 'and its vision object');

	local *JawnOS::Video::Engine::video_engine_vision_frame = sub {
		return { ok => 1, width => 2, height => 1, format => 'rgba', b64 => 'AAAA' };
	};
	$c = FakeVisionClient->new;
	Manager::action_99982($c);
	is($c->{'json'}{'ok'}, 1, 'frame relays the engine ok');
	is($c->{'json'}{'b64'}, 'AAAA', 'and the packed frame');

	my $held_ms;
	local *JawnOS::Video::Engine::video_engine_vision_hold = sub {
		my ($ms) = @_;
		$held_ms = $ms;
		return { ok => 1, vision => { running => 1, hand_hold => $ms ? 1 : 0 } };
	};
	$c = FakeVisionClient->new(params => { ms => 8000 });
	Manager::action_99983($c);
	is($c->{'json'}{'ok'}, 1, 'hold relays the engine ok');
	is($held_ms, 8000, 'and sends the bounded lease');
	is($c->{'json'}{'vision'}{'hand_hold'}, 1, 'reporting the hand pass as held');
	$c = FakeVisionClient->new(params => { ms => 30001 });
	Manager::action_99983($c);
	is($c->{'json'}{'ok'}, 0, 'an over-long hold is refused');
	like($c->{'json'}{'error'}, qr/30000/, 'and names the bound');
}

# --- start chooses the camera and the server-side model directory ------------
{
	my $dir = model_dir();
	my ($seen_source, $seen_models);
	local *Manager::_vision_models_dir = sub { return $dir; };
	local *JawnOS::Video::Engine::video_engine_vision_status = sub {
		return { ok => 1, vision => { running => 0 } };
	};
	local *JawnOS::Video::Engine::video_engine_cameras = sub {
		return { ok => 1, cameras => [ { path => '/dev/video0' } ], active => [] };
	};
	local *JawnOS::Video::Engine::video_engine_vision_start = sub {
		my ($source, $models) = @_;
		$seen_source = $source;
		$seen_models = $models;
		return { ok => 1, vision => { running => 1 } };
	};
	my $c = FakeVisionClient->new;
	Manager::action_99980($c);
	is($c->{'json'}{'ok'}, 1, 'start answers ok');
	is($c->{'json'}{'owned'}, 1, 'and says the page owns the worker');
	is($seen_source->{'device'}, '/dev/video0', 'the first camera is chosen');
	is($seen_source->{'width'}, 640, 'with the default width');
	is($seen_source->{'height'}, 480, 'and height');
	is($seen_source->{'fps'}, 10, 'and rate');
	is($seen_models, $dir, 'and the server-side model directory');
}

# --- an active capture lends its device and mode ------------------------------
{
	my $dir = model_dir();
	my $seen_source;
	local *Manager::_vision_models_dir = sub { return $dir; };
	local *JawnOS::Video::Engine::video_engine_vision_status = sub {
		return { ok => 1, vision => { running => 0 } };
	};
	local *JawnOS::Video::Engine::video_engine_cameras = sub {
		return {
			ok => 1,
			cameras => [ { path => '/dev/video0' } ],
			active => [ {
				device => '/dev/video1', width => 1280, height => 720,
				fps => { value => 15 }, subscribers => 1,
			} ],
		};
	};
	local *JawnOS::Video::Engine::video_engine_vision_start = sub {
		my ($source) = @_;
		$seen_source = $source;
		return { ok => 1, vision => { running => 1 } };
	};
	my $c = FakeVisionClient->new;
	Manager::action_99980($c);
	is($c->{'json'}{'ok'}, 1, 'start answers ok');
	is($seen_source->{'device'}, '/dev/video1', 'the active capture device is reused');
	is($seen_source->{'width'}, 1280, 'and its width');
	is($seen_source->{'height'}, 720, 'and height');
	is($seen_source->{'fps'}, 15, 'and rate');
}

# --- an already-running worker is adopted, not restarted ---------------------
{
	my $dir = model_dir();
	my $started = 0;
	local *Manager::_vision_models_dir = sub { return $dir; };
	local *JawnOS::Video::Engine::video_engine_vision_status = sub {
		return { ok => 1, vision => { running => 1 } };
	};
	local *JawnOS::Video::Engine::video_engine_vision_start = sub {
		$started++;
		return { ok => 1, vision => { running => 1 } };
	};
	my $c = FakeVisionClient->new;
	Manager::action_99980($c);
	is($c->{'json'}{'ok'}, 1, 'start answers ok for a running worker');
	is($c->{'json'}{'owned'}, 0, 'and does not claim ownership');
	is($started, 0, 'the engine is not asked to start twice');
}

# --- no models or no camera answers a sentence the page can fall back on -----
{
	my $empty = tempdir(CLEANUP => 1);
	local *Manager::_vision_models_dir = sub { return $empty; };
	my $c = FakeVisionClient->new;
	Manager::action_99980($c);
	is($c->{'json'}{'ok'}, 0, 'missing models refuse the start');
	like($c->{'json'}{'error'}, qr/vision models/, 'and say the models are missing');

	my $dir = model_dir();
	local *Manager::_vision_models_dir = sub { return $dir; };
	local *JawnOS::Video::Engine::video_engine_vision_status = sub {
		return { ok => 1, vision => { running => 0 } };
	};
	local *JawnOS::Video::Engine::video_engine_cameras = sub {
		return { ok => 1, cameras => [], active => [] };
	};
	$c = FakeVisionClient->new;
	Manager::action_99980($c);
	is($c->{'json'}{'ok'}, 0, 'no camera refuses the start');
	like($c->{'json'}{'error'}, qr/camera/, 'and says there is no camera');
}

# --- stop relays the engine reply --------------------------------------------
{
	local *JawnOS::Video::Engine::video_engine_vision_stop = sub {
		return { ok => 1, vision => { running => 0 } };
	};
	my $c = FakeVisionClient->new;
	Manager::action_99981($c);
	is($c->{'json'}{'ok'}, 1, 'stop relays the engine ok');
	is($c->{'json'}{'vision'}{'running'}, 0, 'and the stopped state');
}

done_testing();

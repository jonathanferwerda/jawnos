# tests-for: engine/crates/jawn-video-core/src/sink.rs engine/crates/jawn-video/src/serve.rs engine/crates/jawn-video/src/lib.rs engine/crates/jawn-video-core/src/plan.rs engine/crates/jawn-video-core/src/effects/color.rs engine/crates/jawn-video-core/src/effects/optics.rs engine/crates/jawn-video-core/src/effects/spatial.rs engine/crates/jawn-video-core/src/effects/style.rs engine/crates/jawn-video-core/src/effects/time.rs engine/crates/jawn-video-core/src/retime.rs docs/video-engine.md perl/Music/04_music_websockets.pl public/js/manager/studio/21_video_engine.js templates/studio/markup.html.ep perl/help/topics_apps.pl
# covers:    The program broadcast: BroadcastSink and its two viewers, the
#            two-sink plan, studio_video_broadcast_port, the
#            /manager/studio/video/program route and its auth gate, the markup
#            ids and hint, the JS viewer and its JVID parsing, and the help
#            topic. The Rust tests are the authority on the sink itself; this
#            pins the manager and the browser side without a live engine.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use JawnOS::Video::Engine ();

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package VideoBroadcastFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package VideoBroadcastFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return VideoBroadcastFakeRoutes->new(shift) }
}

package main;

$APP = VideoBroadcastFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# --- the resolved plan asks for both sinks -----------------------------------
{
	my @plans;
	local *Manager::studio_video_source_resolve = sub {
		return (undef, { kind => 'test' });
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0];
		return { ok => 1 };
	};

	my $answer = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($answer->{ok}, 1, 'a resolved plan is relayed');
	is_deeply($plans[0]{'sinks'}, [
		{ kind => 'preview',   port => 0 },
		{ kind => 'broadcast', port => 0, format => 'jvid' },
	], 'a resolved plan asks for a preview and a broadcast, raw JVID by default');
}

# --- a bare plan from an older client stays a pass-through -------------------
{
	my @plans;
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0];
		return { ok => 1 };
	};
	my $bare = {
		source  => { kind => 'test' },
		inserts => [],
		sinks   => [ { kind => 'preview', port => 0 } ],
	};
	Manager::studio_video_command('plan', { plan => $bare });
	is_deeply($plans[0], $bare, 'a bare plan is forwarded untouched');
}

# --- an older engine keeps the preview --------------------------------------
{
	my @plans;
	local *Manager::studio_video_source_resolve = sub {
		return (undef, { kind => 'test' });
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0];
		return { ok => 0, error => 'unknown sink kind "broadcast"; expected "preview" or "png"' }
			if scalar(@plans) == 1;
		return { ok => 1, fallback => 1 };
	};
	my $answer = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($answer->{ok}, 1, 'an engine without the broadcast sink still previews');
	is(scalar(@plans), 2, 'the manager retries once');
	is_deeply($plans[1]{'sinks'}, [ { kind => 'preview', port => 0 } ],
		'and the retry asks for the preview alone');
}
{
	my @plans;
	local *Manager::studio_video_source_resolve = sub {
		return (undef, { kind => 'test' });
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0];
		return { ok => 0, error => 'the source is not a video file' };
	};
	my $answer = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($answer->{ok}, 0, 'a real plan error is relayed');
	is(scalar(@plans), 1, 'and is not mistaken for a missing broadcast sink');
}

# --- the broadcast port helper ----------------------------------------------
{
	is(Manager::studio_video_broadcast_port({
		ok    => 1,
		sinks => [
			{ name => 'preview',   port => 1111 },
			{ name => 'broadcast', port => 2222 },
		],
	}), 2222, 'the broadcast port is read by name');

	is(Manager::studio_video_broadcast_port({
		ok    => 1,
		sinks => [ { name => 'preview', port => 1111 } ],
	}), 0, 'a preview alone has no broadcast port');

	is(Manager::studio_video_broadcast_port({ ok => 0, error => 'no engine' }), 0,
		'a stopped engine has no broadcast port');
	is(Manager::studio_video_broadcast_port(undef), 0, 'no status has no broadcast port');

	is(Manager::studio_video_broadcast_port({
		ok    => 1,
		sinks => [ { name => 'broadcast', port => 70000 } ],
	}), 0, 'an out-of-range broadcast port is refused');
}

# --- the broadcast format helper -------------------------------------------
{
	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [
			{ name => 'preview',   port => 1111, format => 'jvid' },
			{ name => 'broadcast', port => 2222, format => 'mjpeg' },
		],
	}), 'mjpeg', 'the broadcast format is read by name');

	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [ { name => 'broadcast', port => 2222 } ],
	}), 'jvid', 'an engine without a format field is raw JVID');

	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [ { name => 'broadcast', port => 2222, format => 'mpeg' } ],
	}), 'jvid', 'an unknown format falls back to JVID');

	is(Manager::studio_video_broadcast_format({ ok => 0, error => 'no engine' }), 'jvid',
		'a stopped engine is raw JVID');
	is(Manager::studio_video_broadcast_format(undef), 'jvid', 'no status is raw JVID');
	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [ { name => 'broadcast', port => 70000, format => 'mjpeg' } ],
	}), 'jvid', 'an invalid broadcast port is raw JVID');
}

# --- the route and its auth gate --------------------------------------------
my $route = $APP->{routes}{'/manager/studio/video/program'};
ok(ref $route eq 'CODE', 'the program websocket route is registered');

{
	package VideoBroadcastFakeController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			auth     => $args{auth},
			rendered => 0,
			handlers => {},
			finished => 0,
		}, $class;
	}
	sub session { return $_[0]{'auth'}; }
	sub rendered { my ($self, $code) = @_; $self->{rendered} = $code; return $self; }
	sub on { my ($self, $event, $cb) = @_; $self->{handlers}{$event} = $cb; return $self; }
	sub tx { return $_[0]{'tx'}; }
	sub finish { $_[0]{'finished'} = 1; return $_[0]; }
}

package main;

{
	my $dialled = 0;
	no warnings 'redefine';
	local *Mojo::IOLoop::client = sub { $dialled++; return; };

	my $c = VideoBroadcastFakeController->new(auth => undef);
	$route->($c);
	is($c->{'rendered'}, 403, 'an unapproved viewer is refused with 403');
	is($dialled, 0, 'and no loopback connection is dialled');
}

{
	my @dialled;
	no warnings 'redefine';
	local *Mojo::IOLoop::client = sub {
		my ($class, $args, $cb) = @_;
		push @dialled, $args;
		return;
	};
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return {
			ok    => 1,
			sinks => [ { name => 'broadcast', port => 2468 } ],
		};
	};

	my $c = VideoBroadcastFakeController->new(auth => 'approved');
	$route->($c);
	is(scalar(@dialled), 1, 'an approved viewer opens one loopback connection');
	is($dialled[0]{'host'}, '127.0.0.1', 'the viewer dials loopback only');
	is($dialled[0]{'port'}, 2468, 'to the broadcast port the engine reported');
}

# --- the Rust sink and its serve wiring -------------------------------------
my $sink_rs = slurp("$root/engine/crates/jawn-video-core/src/sink.rs");
like($sink_rs, qr/pub struct BroadcastSink/, 'BroadcastSink lives in sink.rs');
like($sink_rs, qr/pub const BROADCAST_MAX_CLIENTS: usize = 16;/,
	'it keeps at most sixteen viewers');
like($sink_rs, qr/fn name\(&self\) -> &'static str \{\s*\n\s*"broadcast"/,
	'its wire name is broadcast');
like($sink_rs, qr/PreviewHeader/, 'it reuses the 32-byte PreviewHeader wire shape');
like($sink_rs, qr/set_nonblocking\(true\)/, 'its listener is non-blocking');
like($sink_rs, qr/self\.clients\.clear\(\)/, 'finish closes every viewer');
like($sink_rs, qr/fn the_broadcast_sink_fans_the_same_frame_out_to_two_clients/,
	'a Rust test proves two viewers receive the same frame');
like($sink_rs, qr/fn a_dropped_broadcast_viewer_does_not_stop_the_other/,
	'and a dropped viewer does not stop the other');

my $serve_rs = slurp("$root/engine/crates/jawn-video/src/serve.rs");
like($serve_rs, qr/Broadcast \{\s*\n\s*\/\/\/ The requested port/,
	'SinkSpec carries a Broadcast variant');
like($serve_rs, qr/"broadcast" => \{/, 'parse_sinks accepts the broadcast kind');
like($serve_rs, qr/expected \\"preview\\", \\"png\\", \\"broadcast\\" or \\"stream\\"/,
	'the unknown-sink error names every kind');
like($serve_rs, qr/BroadcastSink::bind/, 'build_sinks binds the broadcast sink');
like($serve_rs, qr/"kind": "broadcast",\s*\n\s*"port": port,/,
	'sink_specs_json includes the broadcast port');
like($serve_rs, qr/name: "broadcast"\.to_string\(\)/,
	'sink_specs_to_status reports the broadcast name');
like($serve_rs, qr/fn a_plan_with_preview_and_broadcast_reports_both/,
	'a Rust test reports both sinks from one plan');
like($serve_rs, qr/fn parse_sinks_accepts_broadcast_and_rejects_an_unknown_kind/,
	'and parse_sinks accepts broadcast, refuses an unknown kind');
like($serve_rs, qr/BroadcastFormat/, 'serve.rs uses the BroadcastFormat type');
like($serve_rs, qr/BroadcastSink::bind_with_profile/, 'and binds the broadcast sink with the chosen format and quality');
like($serve_rs, qr/"format"/, 'the broadcast status carries a format field');

like($sink_rs, qr/pub enum BroadcastFormat/, 'sink.rs names the BroadcastFormat type');
like($sink_rs, qr/pub fn bind_with_format\(port: u16, format: BroadcastFormat\)/,
	'and binds with a chosen format');
like($sink_rs, qr/pub fn format\(&self\) -> BroadcastFormat/,
	'and reports the format it publishes');

my $lib_rs = slurp("$root/engine/crates/jawn-video/src/lib.rs");
like($lib_rs, qr/pub use jawn_video_core::\*;/, 'jawn-video re-exports the core crate');
my $core_lib_rs = slurp("$root/engine/crates/jawn-video-core/src/lib.rs");
like($core_lib_rs, qr/pub use sink::\{[^}]*BroadcastSink/s, 'the core crate re-exports BroadcastSink');

my $docs = slurp("$root/docs/video-engine.md");
like($docs, qr/\{"kind": "broadcast", "port": 0\}/, 'the docs list the broadcast sink');
like($docs, qr/BroadcastSink/, 'the docs explain the broadcast sink');
like($docs, qr{/manager/studio/video/program}, 'the docs name the program route');
like($docs, qr/"format": "mjpeg"/, 'the docs show the Motion JPEG broadcast plan');
like($docs, qr/MVID/, 'and name the MVID framing');
like($docs, qr/16-byte header/, 'with its 16-byte header');

# --- the markup -------------------------------------------------------------
my $markup = slurp("$root/templates/studio/markup.html.ep");
like($markup, qr/id="studio_video_broadcast_toggle"/, 'the Broadcast toggle is in the panel');
like($markup, qr/id="studio_video_broadcast_toggle"[^\n]*class="studio_video_broadcast_toggle hover"/,
	'with its class');
like($markup, qr/id="studio_video_broadcast_toggle"[^\n]*aria-pressed="false"/,
	'starting unpressed');
like($markup, qr/id="studio_video_broadcast_toggle"[^\n]*Watch the program in a broadcast window/,
	'and a translatable hint');
like($markup, qr/id="studio_video_broadcast_format"/, 'the broadcast format select is in the panel');
like($markup, qr/id="studio_video_broadcast_format"[^\n]*hint="[^"]*Choose how the broadcast picture is sent/,
	'with a translatable hint');
like($markup, qr/id="studio_video_broadcast_format"[\s\S]*?<option value="mjpeg" selected>/,
	'Motion JPEG is selected by default');
like($markup, qr/id="studio_video_broadcast_format"[\s\S]*?<option value="jvid">/,
	'and raw JVID is offered');
like($markup, qr/id="studio_video_broadcast_format"[\s\S]*id="studio_video_broadcast_toggle"/,
	'the format select sits beside the Broadcast toggle');
like($markup, qr/class="studio_video_preview_controls"[\s\S]*id="studio_video_broadcast_toggle"[\s\S]*?<\/div>/,
	'the toggle sits with the preview controls');
like($markup, qr/id="studio_video_broadcast"[^>]*style="display:none;/,
	'the viewer overlay starts hidden');
like($markup, qr/id="studio_video_broadcast_canvas"/, 'the viewer has a canvas');
like($markup, qr/id="studio_video_broadcast_status"/, 'the viewer has a status label');
like($markup, qr/id="studio_video_broadcast_close"/, 'the viewer has a close button');
like($markup, qr/id="studio_video_program"[\s\S]*id="studio_video_broadcast"[\s\S]*id="studio_video_sources"/,
	'the viewer sits over the program box, not the whole page');

# --- the broadcast viewer script -------------------------------------------
my $engine = slurp("$root/public/js/manager/studio/21_video_engine.js");
like($engine, qr/var studioVideoBroadcastFrames = 0/, 'the frame counter exists');
like($engine, qr/function studioVideoBroadcastStart\(options\)/, 'start is a function');
like($engine, qr/function studioVideoBroadcastStop\(\)/, 'stop is a function');
like($engine, qr/function studioVideoBroadcastFrame\(buffer\)/, 'the frame painter is a function');
like($engine, qr/function studioVideoBroadcastFormat\(\)/, 'the format reader is a function');
like($engine, qr/broadcast_format: studioVideoBroadcastFormat\(\)/,
	'the plan merges the chosen broadcast format');
like($engine, qr{/manager/studio/video/program}, 'the viewer opens the program route');
like($engine, qr/socket\.binaryType = 'arraybuffer'/, 'frames arrive as array buffers');
like($engine, qr/magic !== 'JVID'/, 'the viewer parses the JVID magic');
like($engine, qr/magic === 'DIVM'/, 'and the Motion JPEG MVID magic');
like($engine, qr/0x4D564944/, 'naming the little-endian MVID magic');
like($engine, qr/view\.getUint32\(12, true\)/, 'and reading the MVID sequence little-endian');
like($engine, qr/createImageBitmap\(blob\)/, 'Motion JPEG is decoded with createImageBitmap');
like($engine, qr/type: 'image\/jpeg'/, 'from an image/jpeg blob');
like($engine, qr/view\.getUint32\(8\)/, 'and the width at byte 8');
like($engine, qr/view\.getUint32\(16\)/, 'and the stride at byte 16');
like($engine, qr/studioVideoBroadcastFrames\+\+/, 'a painted frame increments the counter');
like($engine, qr/Start the preview before watching the broadcast/,
	'a stopped preview gets one sentence instead of a viewer');
like($engine, qr/\$\(document\)\.on\('click', '#studio_video_broadcast_toggle'/,
	'the toggle click is wired');
like($engine, qr/\$\(document\)\.on\('click', '#studio_video_broadcast_close'/,
	'the close button is wired');
like($engine, qr/function studioVideoBroadcastStop\(\) \{[\s\S]*?studioVideoBroadcastShow\(false\)/,
	'stopping hides the viewer');

# --- the help topic ---------------------------------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'studio'};
ok(ref $topic eq 'HASH', 'the studio help topic exists');
my $controls = join("\n", @{ $topic->{'controls'} || [] });
like($controls, qr/Watch the program in a broadcast window/,
	'the help controls name the Broadcast toggle');
my $body = join("\n", @{ $topic->{'body'} || [] });
like($body, qr/Broadcast opens a second live view of the same program/,
	'the help body explains the broadcast view');
like($body, qr/does not change the program or stop the preview/,
	'and says it leaves the program and preview alone');

done_testing();

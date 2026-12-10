# tests-for: perl/Music/04_music_websockets.pl public/js/manager/studio/24_video_overlay.js
# covers:    The engine's server-side overlay stage. The websocket `overlay`
#            action turns a PNG data URL into a fixed manager-owned PNG/RGBA
#            pair, refuses a bad, non-PNG or oversized data URL, clears with no
#            png, and forwards the exact engine command with its dimensions,
#            position and opacity. The browser builds a full-frame PNG, sends
#            it, stops client-side drawing when the engine accepts, falls back
#            when it refuses, and sends the bare clear when the overlay is
#            empty. A FIFO keeps switch and overlay replies paired.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use File::Temp qw(tempdir tempfile);
use File::Path qw(make_path);

use JawnOSTest;
use JawnOS::Video::Engine ();

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package OverlayFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package OverlayFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return OverlayFakeRoutes->new(shift) }
}

package main;

$APP = OverlayFakeApp->new;
*Manager::app = sub { $APP };

my $source = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $source;
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');
is(ref $APP->{routes}{'/manager/studio/video'}, 'CODE',
	'the studio video websocket is registered');

# A real 2x1 RGBA PNG: the smallest useful frame, so a real ImageMagick writes
# exactly 8 bytes and the fixed temp files can be checked.
my $PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8AAQv8BD/kD/YURmXYAAAAASUVORK5CYII=';
my $DATA_URL = "data:image/png;base64,$PNG";

my $tmp = tempdir(CLEANUP => 1);
my $home = "$tmp/home";
make_path($home);

# --- the happy path: decode, convert, forward the exact engine wire ---------
{
	local $subs::home_dir = $home;
	my $rgba = "$home/.president/video-overlay.rgba";
	my $png_path = "$home/.president/video-overlay.png";
	my @calls;
	my $saw_png = 0;
	local *Manager::studio_video_overlay_convert = sub {
		my ($png, $out) = @_;
		$saw_png = 1 if -f $png;
		open my $fh, '>:raw', $out or return 0;
		print {$fh} "\0" x 8;
		close $fh;
		return 1;
	};
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, overlay => { width => 2, height => 1, x => 12, y => -3, opacity => 75 }, running => 1 };
	};

	my $reply = Manager::studio_video_command('overlay', {
		png => $DATA_URL, x => 12, y => -3, opacity => 75,
	});
	is_deeply($reply,
		{ ok => 1, overlay => { width => 2, height => 1, x => 12, y => -3, opacity => 75 }, running => 1 },
		'the engine reply is relayed unchanged');
	is(scalar @calls, 1, 'one overlay command reaches the engine');
	is_deeply($calls[0][0], {
		cmd     => 'video',
		action  => 'overlay',
		path    => $rgba,
		width   => 2,
		height  => 1,
		x       => 12,
		y       => -3,
		opacity => 75,
	}, 'the overlay sends the exact engine wire with its path and dimensions');
	ok($saw_png, 'the manager wrote the PNG to its fixed path before converting');
	ok(!-e $png_path, 'the temp PNG is removed after conversion');
	ok(!-e $rgba, 'the temp RGBA is removed after the engine reply');
}

# --- a refused data URL never reaches the engine ----------------------------
{
	local $subs::home_dir = $home;
	my $answered = 0;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		$answered++;
		return { ok => 1 };
	};

	my $jpeg = Manager::studio_video_command('overlay', { png => 'data:image/jpeg;base64,AAAA' });
	is($jpeg->{ok}, 0, 'a data URL that is not PNG is refused');
	like($jpeg->{error}, qr/PNG/, 'the refusal names PNG');

	my $not_png = Manager::studio_video_command('overlay', { png => 'data:image/png;base64,AAAAAAAA' });
	is($not_png->{ok}, 0, 'a data URL whose bytes are not a PNG is refused');
	like($not_png->{error}, qr/PNG/, 'the refusal names the missing PNG signature');

	my $path = Manager::studio_video_command('overlay', { png => '/home/jawn/overlay.png' });
	is($path->{ok}, 0, 'a filesystem path is refused as an overlay source');

	is($answered, 0, 'a refused overlay never reaches the engine');
}

# --- the decoded size cap is applied before decoding ------------------------
{
	local $subs::home_dir = $home;
	local $Manager::studio_video_overlay_max_bytes = 16;
	my $answered = 0;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub { $answered++; return { ok => 1 }; };

	my $reply = Manager::studio_video_command('overlay', { png => $DATA_URL });
	is($reply->{ok}, 0, 'a PNG over the decoded cap is refused');
	like($reply->{error}, qr/too large/, 'the refusal says it is too large');
	is($answered, 0, 'an oversized overlay never reaches the engine');
}

# --- dimensions over the engine's limit are refused -------------------------
{
	local $subs::home_dir = $home;
	local $Manager::studio_video_overlay_max_dimension = 1;
	my $answered = 0;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub { $answered++; return { ok => 1 }; };

	my $reply = Manager::studio_video_command('overlay', { png => $DATA_URL });
	is($reply->{ok}, 0, 'a PNG wider than the engine limit is refused');
	like($reply->{error}, qr/larger than/, 'the refusal names the limit');
	is($answered, 0, 'an oversized picture never reaches the engine');
}

# --- no ImageMagick is a refusal, not a fake success ------------------------
{
	local $subs::home_dir = $home;
	local *Manager::studio_video_overlay_convert = sub { return 0 };
	my $answered = 0;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub { $answered++; return { ok => 1 }; };

	my $reply = Manager::studio_video_command('overlay', { png => $DATA_URL });
	is($reply->{ok}, 0, 'a missing converter is refused');
	like($reply->{error}, qr/ImageMagick/, 'the refusal names ImageMagick');
	is($answered, 0, 'a picture that cannot be converted never reaches the engine');
}

# --- no png clears -----------------------------------------------------------
{
	local $subs::home_dir = $home;
	my @calls;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, overlay => undef, running => 0 };
	};

	my $reply = Manager::studio_video_command('overlay', {});
	is(scalar @calls, 1, 'a clear reaches the engine once');
	is_deeply($calls[0][0], { cmd => 'video', action => 'overlay' },
		'a clear is the bare overlay command with no path');
	is_deeply($reply, { ok => 1, overlay => undef, running => 0 },
		'the clear reply is relayed unchanged');
}

# --- a real ImageMagick, when the box has one --------------------------------
my $tool = Manager::studio_video_overlay_tool('magick')
	|| Manager::studio_video_overlay_tool('convert');
SKIP: {
	skip 'ImageMagick is not installed; the conversion path was stubbed above', 4
		unless defined $tool;

	local $subs::home_dir = $home;
	my @calls;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		my ($request) = @_;
		push @calls, $request;
		my $size = -s $request->{path};
		return {
			ok   => (defined $size && $size == $request->{width} * $request->{height} * 4) ? 1 : 0,
			size => $size,
		};
	};

	my $reply = Manager::studio_video_command('overlay', { png => $DATA_URL });
	is($reply->{ok}, 1, 'a real ImageMagick conversion is accepted') or diag($reply->{error});
	is($calls[0]{width}, 2, 'the real conversion reports the IHDR width');
	is($calls[0]{height}, 1, 'the real conversion reports the IHDR height');
	is($reply->{size}, 8, 'the RGBA file is exactly width*height*4 bytes');
}

# --- the route relays an overlay command too --------------------------------
{
	package OverlayFakeTx;
	sub new { return bless { sent => [] }, shift }
	sub send { my ($self, $msg) = @_; push @{ $self->{sent} }, $msg; return 1 }
	sub is_websocket { return 1 }
}
{
	package OverlayFakeCtl;
	sub new { return bless { handlers => {}, tx => OverlayFakeTx->new }, shift }
	sub session { return 'approved' }
	sub on { my ($self, $event, $cb) = @_; $self->{handlers}{$event} = $cb; return $self }
	sub tx { return $_[0]->{tx} }
	sub rendered { return $_[1] }
}

package main;

{
	local $subs::home_dir = $home;
	local *Manager::studio_video_overlay_convert = sub {
		my ($png, $out) = @_;
		open my $fh, '>:raw', $out or return 0;
		print {$fh} "\0" x 8;
		close $fh;
		return 1;
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		return { ok => 1, overlay => { width => 2, height => 1, x => 0, y => 0, opacity => 100 } };
	};

	my $c = OverlayFakeCtl->new;
	$APP->{routes}{'/manager/studio/video'}->($c);
	$c->{handlers}{text}->($c, encode_json({ action => 'overlay', png => $DATA_URL }));

	my $sent = $c->tx->{sent};
	is(scalar @$sent, 1, 'the overlay reply is one text frame');
	is_deeply(decode_json($sent->[0]{text}),
		{ ok => 1, overlay => { width => 2, height => 1, x => 0, y => 0, opacity => 100 } },
		'the route relays the engine reply as text');
}

# --- the browser side, both parts together, under node ----------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

SKIP: {
	skip 'node is not installed', 24 unless $have_node;

	my $HARNESS = <<'JS';
var fs = require('fs'), vm = require('vm');
var enginePath = process.argv[2], overlayPath = process.argv[3];

var elements = {}, drawCalls = [], rasterCalls = [], timers = [], sockets = [];

function El(id) {
  this.id = id || '';
  this.value = '';
  this.textContent = '';
  this.attributes = {};
  this.disabled = false;
  this.children = [];
  this.firstChild = null;
}
El.prototype.appendChild = function (child) { this.children.push(child); if (!this.firstChild) { this.firstChild = child; } return child; };
El.prototype.removeChild = function (child) {
  var at = this.children.indexOf(child);
  if (at >= 0) { this.children.splice(at, 1); }
  this.firstChild = this.children.length ? this.children[0] : null;
  return child;
};
El.prototype.setAttribute = function () {};
El.prototype.removeAttribute = function () {};

function byId(id) { return Object.prototype.hasOwnProperty.call(elements, id) ? elements[id] : null; }
function add(id, value) { var el = new El(id); if (value !== undefined) { el.value = String(value); } elements[id] = el; return el; }
function setValue(id, value) { var el = byId(id); if (!el) { el = add(id, value); } el.value = String(value); }

function makeCtx() {
  return {
    saved: 0, restored: 0, globalAlpha: 1,
    save: function () { this.saved++; },
    restore: function () { this.restored++; },
    clearRect: function () {},
    fillText: function (text, x, y) { drawCalls.push({ kind: 'fillText', text: String(text), x: x, y: y }); },
    strokeText: function (text, x, y) { drawCalls.push({ kind: 'strokeText', text: String(text), x: x, y: y }); },
    drawImage: function () { drawCalls.push({ kind: 'drawImage' }); }
  };
}

function Canvas() { this.width = 0; this.height = 0; this._ctx = makeCtx(); }
Canvas.prototype.getContext = function () { return this._ctx; };
Canvas.prototype.toDataURL = function (type) {
  rasterCalls.push({ width: this.width, height: this.height, type: type });
  return 'data:image/png;base64,RASTER';
};

var documentStub = {
  getElementById: function (id) { return byId(id); },
  createElement: function (tag) { return tag === 'canvas' ? new Canvas() : new El(''); },
  addEventListener: function () {}
};

function FakeImage() {
  var self = this;
  self.complete = true;
  self.naturalWidth = 32;
  self.naturalHeight = 32;
  self.width = 32;
  self.height = 32;
  Object.defineProperty(self, 'src', {
    get: function () { return self._src; },
    set: function (v) { self._src = v; if (typeof self.onload === 'function') { self.onload(); } }
  });
}

function emptyObj() {
  return {
    length: 0,
    val: function () { return undefined; },
    text: function () { return this; },
    attr: function () { return this; },
    css: function () { return this; },
    toggleClass: function () { return this; },
    on: function () { return this; },
    append: function () { return this; },
    appendTo: function () { return this; },
    each: function () { return this; },
    find: function () { return emptyObj(); }
  };
}
function wrap(el) {
  if (!el) { return emptyObj(); }
  return {
    length: 1,
    val: function (v) { if (v === undefined) { return el.value; } el.value = String(v); return this; },
    text: function (v) { if (v === undefined) { return el.textContent || ''; } el.textContent = String(v); return this; },
    attr: function (k, v) { if (v === undefined) { return el.attributes[k]; } el.attributes[k] = String(v); return this; },
    css: function () { return this; },
    toggleClass: function () { return this; },
    on: function () { return this; },
    append: function () { return this; },
    appendTo: function () { return this; },
    each: function () { return this; },
    find: function () { return emptyObj(); }
  };
}
function jQuery(arg) {
  if (typeof arg === 'function') { return; }
  if (typeof arg === 'string') {
    var match = /^#([A-Za-z0-9_]+)$/.exec(arg);
    return match ? wrap(byId(match[1])) : emptyObj();
  }
  return wrap(arg);
}
jQuery.ajax = function () {};

function FakeWebSocket(url) {
  this.url = url;
  this.readyState = 1;
  this.binaryType = '';
  this.sent = [];
  this.send = function (data) { this.sent.push(String(data)); };
  sockets.push(this);
}

var sandbox = {
  document: documentStub,
  location: { protocol: 'https:', host: '127.0.0.1:3000' },
  WebSocket: FakeWebSocket,
  Image: FakeImage,
  // The refusal below deliberately logs a warning; keep it out of the JSON
  // channel the harness writes to stdout.
  console: { log: function () {}, warn: function () {}, error: function () {} },
  $: jQuery,
  jawnosT: function (text) { return text; },
  setTimeout: function (fn) { timers.push(fn); return timers.length; },
  clearTimeout: function () {},
  JSON: JSON,
  Math: Math,
  Object: Object,
  String: String,
  Date: Date,
  parseInt: parseInt,
  parseFloat: parseFloat,
  isFinite: isFinite,
  ArrayBuffer: ArrayBuffer,
  DataView: DataView,
  Uint8Array: Uint8Array,
  Blob: (typeof Blob !== 'undefined' ? Blob : undefined)
};
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(enginePath, 'utf8'), sandbox, { filename: '21_video_engine.js' });
vm.runInContext(fs.readFileSync(overlayPath, 'utf8'), sandbox, { filename: '24_video_overlay.js' });

function runTimers() { while (timers.length) { var fn = timers.shift(); fn(); } }
function reply(socket, obj) { socket.onmessage({ data: JSON.stringify(obj) }); }
function lastMessage(socket) { return JSON.parse(socket.sent[socket.sent.length - 1]); }
function fills() { return drawCalls.filter(function (c) { return c.kind === 'fillText'; }).length; }

var result = {};

add('studio_video_engine_source', 'test');
add('studio_video_status', '');

sandbox.studioVideoEngineStart();
var socket = sockets[0];
socket.onopen();
reply(socket, { ok: 1 });
reply(socket, { ok: 1 });
result.running = !!sandbox.studioVideoEngineRunning;

// A text overlay and a frame size: the draw schedules the full-frame raster.
add('studio_overlay_text', 'Hello');
var ctx1 = makeCtx();
drawCalls = [];
sandbox.studioVideoEngineDrawOverlay(ctx1, 320, 240);
// The preview paints before the debounce, so this is the client draw alone.
result.clientDrawnBeforeAccept = fills();
runTimers();
result.fullFrame = rasterCalls[0] || null;
result.overlayMessage = lastMessage(socket);

// The engine accepts it: the next frame must not paint the overlay again.
reply(socket, { ok: 1 });
var ctx2 = makeCtx();
drawCalls = [];
sandbox.studioVideoEngineDrawOverlay(ctx2, 320, 240);
result.skip = {
  serverActive: !!sandbox.studioVideoOverlayServerActive,
  saved: ctx2.saved,
  draws: drawCalls.length
};

// A refusal must not tear the preview down; the client draws again.
setValue('studio_overlay_text', 'Again');
sandbox.studioVideoOverlaySchedule();
runTimers();
var refused = lastMessage(socket);
reply(socket, { ok: 0, error: 'the overlay image could not be converted to RGBA (ImageMagick is required)' });
var ctx3 = makeCtx();
drawCalls = [];
sandbox.studioVideoEngineDrawOverlay(ctx3, 320, 240);
result.fallback = {
  sent: refused,
  serverActive: !!sandbox.studioVideoOverlayServerActive,
  socketSame: sandbox.studioVideoEngineSocket === socket,
  running: !!sandbox.studioVideoEngineRunning,
  fills: fills()
};

// An empty overlay sends the bare clear.
setValue('studio_overlay_text', '');
sandbox.studioVideoOverlaySchedule();
runTimers();
result.clear = lastMessage(socket);
reply(socket, { ok: 1 });

// With no engine send helper (or not running) the client-side overlay is kept.
var realOverlay = sandbox.studioVideoEngineOverlay;
sandbox.studioVideoEngineRunning = false;
sandbox.studioVideoEngineOverlay = undefined;
setValue('studio_overlay_text', 'Still');
var ctx4 = makeCtx();
drawCalls = [];
sandbox.studioVideoEngineDrawOverlay(ctx4, 320, 240);
result.absent = { fills: fills(), timers: timers.length };
sandbox.studioVideoEngineRunning = true;
sandbox.studioVideoEngineOverlay = realOverlay;

// A switch reply and an overlay reply are paired in send order.
var switchSeen = null, overlaySeen = null;
sandbox.studioVideoEngineSwitch({ kind: 'test' }, null, {
  ok: function () { switchSeen = 'ok'; },
  fail: function () { switchSeen = 'fail'; }
});
sandbox.studioVideoEngineOverlay('data:image/png;base64,X', {
  ok: function () { overlaySeen = 'ok'; },
  fail: function () { overlaySeen = 'fail'; }
});
var queued = sandbox.studioVideoEngineRequests.length;
reply(socket, { ok: 0, error: 'refused' });
var afterFirst = { switchSeen: switchSeen, overlaySeen: overlaySeen, queued: sandbox.studioVideoEngineRequests.length };
reply(socket, { ok: 1 });
result.fifo = {
  queued: queued,
  afterFirst: afterFirst,
  afterSecond: { switchSeen: switchSeen, overlaySeen: overlaySeen, queued: sandbox.studioVideoEngineRequests.length }
};

process.stdout.write(JSON.stringify(result));
JS

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $HARNESS;
	close $fh;

	my $engine = "$root/public/js/manager/studio/21_video_engine.js";
	my $overlay = "$root/public/js/manager/studio/24_video_overlay.js";
	my $raw = `$node "$harness" "$engine" "$overlay" 2>&1`;
	my $got = eval { decode_json($raw) };
	ok($got, 'the browser harness runs under node') or diag($raw);

	if ($got) {
		is($got->{running}, 1, 'the preview is running after the plan/start handshake');
		is($got->{fullFrame}{width}, 320, 'the raster is the frame width');
		is($got->{fullFrame}{height}, 240, 'the raster is the frame height');
		is($got->{fullFrame}{type}, 'image/png', 'the overlay is a PNG');
		is($got->{overlayMessage}{action}, 'overlay', 'the browser sends the overlay action');
		is($got->{overlayMessage}{png}, 'data:image/png;base64,RASTER', 'the full-frame PNG rides the action');
		is($got->{clientDrawnBeforeAccept}, 1, 'the client draws until the engine accepts');

		ok($got->{skip}{serverActive}, 'an accepted overlay marks the server active');
		is($got->{skip}{saved}, 0, 'the accepted overlay is not painted client-side');
		is($got->{skip}{draws}, 0, 'the accepted overlay draws nothing on the preview');

		is($got->{fallback}{sent}{action}, 'overlay', 'a changed overlay is sent again');
		ok(!$got->{fallback}{serverActive}, 'a refused overlay falls back to client drawing');
		ok($got->{fallback}{socketSame}, 'a refused overlay never tears the socket down');
		ok($got->{fallback}{running}, 'a refused overlay leaves the preview running');
		is($got->{fallback}{fills}, 1, 'the client draws the overlay after a refusal');

		is($got->{clear}{action}, 'overlay', 'an empty overlay sends the clear action');
		ok(!exists $got->{clear}{png}, 'the clear carries no png');

		is($got->{absent}{fills}, 1, 'the client overlay survives when the engine is absent');
		is($got->{absent}{timers}, 0, 'no overlay send is scheduled with no engine');

		is($got->{fifo}{queued}, 2, 'a switch and an overlay are both queued');
		is($got->{fifo}{afterFirst}{switchSeen}, 'fail', 'the first reply answers the switch');
		ok(!defined $got->{fifo}{afterFirst}{overlaySeen}, 'the first reply is not taken as the overlay');
		is($got->{fifo}{afterSecond}{overlaySeen}, 'ok', 'the second reply answers the overlay');
	}
	else {
		fail($_) for 1 .. 23;
	}
}

done_testing();

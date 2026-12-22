# tests-for: perl/Music/04_music_websockets.pl public/js/manager/studio/22_video_switcher.js templates/studio/markup.html.ep
# covers:    The server-side studio switch: the websocket branch resolves the
#            source and forwards one exact `switch` command with a sanitised
#            transition (kind, duration_ms, wipe direction/feather), refuses a
#            bare or unreadable source, and relays the engine reply. The browser
#            part prefers `switch` while running, does not run its own fade/wipe
#            when the engine accepts, and falls back to stop -> plan -> start on
#            a refusal or with no engine. It also maps the Cut/Fade/Wipe and
#            Duration controls onto the transition.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json);
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);

use JawnOS::Video::Engine ();

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package SwitchFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package SwitchFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return SwitchFakeRoutes->new(shift) }
}

package main;

$APP = SwitchFakeApp->new;
*Manager::app = sub { $APP };

my $source = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $source;
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');
is(ref $APP->{routes}{'/manager/studio/video'}, 'CODE',
	'the studio video websocket is registered');

my $test_source = { kind => 'test', width => 320, height => 240, fps => 15, frames => 300 };

# --- the switch branch: source resolution and the exact wire -----------------

{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, queued => 1, source => 'test' };
	};

	my $reply = Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'fade', duration_ms => 1500 },
	});
	is_deeply($reply, { ok => 1, queued => 1, source => 'test' },
		'the engine switch reply is relayed unchanged');
	is(scalar @calls, 1, 'one command reaches the engine');
	my $request = $calls[0][0];
	is_deeply($request, {
		cmd        => 'video',
		action     => 'switch',
		source     => $test_source,
		transition => { kind => 'fade', duration_ms => 1500 },
	}, 'the switch sends the exact engine wire with the resolved source');
}

{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, queued => 1 };
	};

	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	Manager::studio_video_command('switch', { source => { kind => 'publish', id => 'cam2' } });
	is_deeply($calls[0][0]{source}, { kind => 'publish', id => 'cam2' },
		'a camera can be the program: its id is the source and no path is resolved');
}

{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, queued => 1 };
	};

	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'wipe', duration_ms => 800, direction => 'right', feather => 6 },
	});
	is_deeply($calls[0][0]{transition},
		{ kind => 'wipe', duration_ms => 800, direction => 'right', feather => 6 },
		'a wipe carries its direction and feather');
}

# --- a bad or absent source is refused before the engine sees it -------------

{
	my $answered = 0;
	local *JawnOS::Video::Engine::video_engine_command = sub {
		$answered++; return { ok => 1, queued => 1 };
	};

	my $bare = Manager::studio_video_command('switch', {});
	is($bare->{ok}, 0, 'a bare switch is refused');
	like($bare->{error}, qr/source/, 'the refusal asks for a source');

	my $bad = Manager::studio_video_command('switch', { source => { kind => 'nope' } });
	is($bad->{ok}, 0, 'an unknown source kind is refused');
	like($bad->{error}, qr/test, path, take, music, publish or camera/, 'the refusal names the accepted kinds');

	my $scalar = Manager::studio_video_command('switch', { source => 'test' });
	is($scalar->{ok}, 0, 'a source that is not an object is refused');

	is($answered, 0, 'a refused source never reaches the engine');
}

# --- the transition sanitiser ------------------------------------------------

{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, queued => 1 };
	};

	Manager::studio_video_command('switch', { source => { kind => 'test' } });
	is_deeply($calls[0][0]{transition}, { kind => 'cut', duration_ms => 500 },
		'a missing transition is a half-second cut');

	Manager::studio_video_command('switch', { source => { kind => 'test' }, transition => { kind => 'spin' } });
	is_deeply($calls[1][0]{transition}, { kind => 'cut', duration_ms => 500 },
		'an unknown kind falls back to cut');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'fade', duration_ms => 99_999, bogus => 1 },
	});
	is_deeply($calls[2][0]{transition}, { kind => 'fade', duration_ms => 10_000 },
		'a duration is capped and unknown fields are dropped');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'fade', duration_ms => 'soon' },
	});
	is_deeply($calls[3][0]{transition}, { kind => 'fade', duration_ms => 500 },
		'a non-integer duration falls back to the default');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'wipe', duration_ms => 400, direction => 'sideways', feather => -3 },
	});
	is_deeply($calls[4][0]{transition},
		{ kind => 'wipe', duration_ms => 400, direction => 'left', feather => 0 },
		'a bad wipe direction and feather fall back to the engine defaults');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'fade', duration_ms => 400, direction => 'right', feather => 6 },
	});
	is_deeply($calls[5][0]{transition}, { kind => 'fade', duration_ms => 400 },
		'direction and feather are dropped from a non-wipe');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'blend', duration_ms => 700, mode => 'screen' },
	});
	is_deeply($calls[6][0]{transition},
		{ kind => 'blend', duration_ms => 700, mode => 'screen' },
		'a blend keeps its math mode');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'blend', duration_ms => 700, mode => 'sparkle' },
	});
	is_deeply($calls[7][0]{transition},
		{ kind => 'blend', duration_ms => 700, mode => 'multiply' },
		'a bad blend mode falls back to multiply');

	Manager::studio_video_command('switch', {
		source     => { kind => 'test' },
		transition => { kind => 'fade', duration_ms => 400, mode => 'screen' },
	});
	is_deeply($calls[8][0]{transition}, { kind => 'fade', duration_ms => 400 },
		'a mode is dropped from a non-blend transition');
}

# --- the route relays a switch too -------------------------------------------

{
	package SwitchFakeTx;
	sub new { return bless { sent => [] }, shift }
	sub send { my ($self, $msg) = @_; push @{ $self->{sent} }, $msg; return 1 }
	sub is_websocket { return 1 }
}
{
	package SwitchFakeCtl;
	sub new { return bless { handlers => {}, tx => SwitchFakeTx->new }, shift }
	sub session { return 'approved' }
	sub on { my ($self, $event, $cb) = @_; $self->{handlers}{$event} = $cb; return $self }
	sub tx { return $_[0]->{tx} }
	sub rendered { return $_[1] }
}

package main;

{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @calls, [@_];
		return { ok => 1, queued => 1 };
	};

	my $c = SwitchFakeCtl->new;
	$APP->{routes}{'/manager/studio/video'}->($c);
	$c->{handlers}{text}->($c,
		'{"action":"switch","source":{"kind":"test"},"transition":{"kind":"fade","duration_ms":750}}');

	is(scalar @calls, 1, 'the route forwards one switch command');
	is_deeply($calls[0][0]{transition}, { kind => 'fade', duration_ms => 750 },
		'the route keeps the transition');
	my $sent = $c->tx->{sent};
	is(scalar @$sent, 1, 'the switch reply is one text frame');
	is_deeply(decode_json($sent->[0]{text}), { ok => 1, queued => 1 },
		'the route relays the engine reply as text');
}

# --- the browser switcher under node -----------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

SKIP: {
	skip 'node is not installed', 2 unless $have_node;

	my $HARNESS = <<'JS';
var fs = require('fs');
var vm = require('vm');
var target = process.argv[2];

var elements = {};
function El(id) {
  this.id = id || '';
  this.value = '';
  this.textContent = '';
  this.attributes = {};
  this.width = 0;
  this.height = 0;
}
function byId(id) { return Object.prototype.hasOwnProperty.call(elements, id) ? elements[id] : null; }
function add(id, value) { var el = new El(id); el.value = String(value); elements[id] = el; return el; }

add('studio_video_switch_duration', '0.5');
add('studio_video_status', '');

function empty() {
  return {
    length: 0,
    val: function () { return undefined; },
    text: function () { return this; },
    attr: function () { return undefined; },
    addClass: function () { return this; },
    removeClass: function () { return this; },
    each: function () { return this; },
    css: function () { return this; },
    empty: function () { return this; },
    append: function () { return this; },
    appendTo: function () { return this; },
    on: function () { return this; },
    find: function () { return empty(); }
  };
}
function wrap(el) {
  if (!el) { return empty(); }
  return {
    length: 1,
    val: function (value) {
      if (value === undefined) { return el.value; }
      el.value = String(value); return this;
    },
    text: function (value) {
      if (value === undefined) { return el.textContent || ''; }
      el.textContent = String(value); return this;
    },
    attr: function (key, value) {
      if (value === undefined) { return el.attributes[key]; }
      el.attributes[key] = String(value); return this;
    },
    addClass: function () { return this; },
    removeClass: function () { return this; },
    each: function () { return this; },
    css: function () { return this; },
    empty: function () { return this; },
    append: function () { return this; },
    appendTo: function () { return this; },
    on: function () { return this; },
    find: function () { return empty(); }
  };
}
function $(arg) {
  if (typeof arg === 'function') { return empty(); }
  if (typeof arg === 'string') {
    var match = /^#([A-Za-z0-9_]+)$/.exec(arg);
    return match ? wrap(byId(match[1])) : empty();
  }
  return wrap(arg);
}
$.trim = function (text) { return String(text == null ? '' : text).replace(/^\s+|\s+$/g, ''); };
$.each = function (obj, fn) { return obj; };

var document = {
  getElementById: function (id) { return byId(id); },
  createElement: function () { return new El(''); }
};

var engineSwitchCalls = [];
var engineStartCalls = [];
var engineStopCalls = [];

var sandbox = {
  document: document,
  console: console,
  $: $,
  Math: Math,
  parseInt: parseInt,
  parseFloat: parseFloat,
  isFinite: isFinite,
  String: String,
  Object: Object,
  JSON: JSON,
  Date: Date,
  studioVideoEngineRunning: true,
  studioVideoEngineStart: function (source, handlers) {
    engineStartCalls.push({ source: source, handlers: handlers }); return true;
  },
  studioVideoEngineStop: function () { engineStopCalls.push(1); return true; },
  studioVideoEngineSwitch: function (source, transition, handlers) {
    engineSwitchCalls.push({ source: source, transition: transition, handlers: handlers });
    return true;
  }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(target, 'utf8'), sandbox, { filename: target });

var checks = [];
function check(name, fn) {
  try { checks.push({ name: name, ok: !!fn() }); }
  catch (e) { checks.push({ name: name, ok: false, detail: String(e && e.stack || e) }); }
}
function eq(a, b) { return JSON.stringify(a) === JSON.stringify(b); }
function reset() {
  engineSwitchCalls.length = 0;
  engineStartCalls.length = 0;
  engineStopCalls.length = 0;
}
function setValue(id, value) {
  var el = byId(id);
  if (!el) { el = add(id, value); }
  el.value = String(value);
}

check('a cut maps to kind and duration_ms', function () {
  sandbox.studioVideoSwitchMode = 'cut';
  setValue('studio_video_switch_duration', '1.5');
  return eq(sandbox.studioVideoSwitcherTransition(), { kind: 'cut', duration_ms: 1500 });
});
check('a fade maps to kind and duration_ms', function () {
  sandbox.studioVideoSwitchMode = 'fade';
  setValue('studio_video_switch_duration', '0.5');
  return eq(sandbox.studioVideoSwitcherTransition(), { kind: 'fade', duration_ms: 500 });
});
check('a wipe carries its direction and feather', function () {
  sandbox.studioVideoSwitchMode = 'wipe';
  setValue('studio_video_switch_duration', '0.25');
  setValue('studio_video_switch_direction', 'right');
  setValue('studio_video_switch_feather', '8');
  return eq(sandbox.studioVideoSwitcherTransition(),
    { kind: 'wipe', duration_ms: 250, direction: 'right', feather: 8 });
});
check('a wipe falls back to the FX wipe controls', function () {
  delete elements.studio_video_switch_direction;
  delete elements.studio_video_switch_feather;
  setValue('studio_video_fx_wipe_direction', 'up');
  setValue('studio_video_fx_wipe_feather', '6');
  return eq(sandbox.studioVideoSwitcherTransition(),
    { kind: 'wipe', duration_ms: 250, direction: 'up', feather: 6 });
});
check('a blend carries its math mode', function () {
  sandbox.studioVideoSwitchMode = 'blend';
  setValue('studio_video_switch_duration', '0.5');
  setValue('studio_video_blend_mode', 'screen');
  return eq(sandbox.studioVideoSwitcherTransition(),
    { kind: 'blend', duration_ms: 500, mode: 'screen' });
});
check('a blend with no mode control falls back to multiply', function () {
  sandbox.studioVideoSwitchMode = 'blend';
  setValue('studio_video_switch_duration', '0.5');
  delete elements.studio_video_blend_mode;
  return eq(sandbox.studioVideoSwitcherTransition(),
    { kind: 'blend', duration_ms: 500, mode: 'multiply' });
});
check('the duration control is bounded like the old preview', function () {
  sandbox.studioVideoSwitchMode = 'fade';
  setValue('studio_video_switch_duration', '99');
  return eq(sandbox.studioVideoSwitcherTransition(), { kind: 'fade', duration_ms: 5000 });
});

check('a running preview prefers the server switch', function () {
  reset();
  sandbox.studioVideoEngineRunning = true;
  sandbox.studioVideoSwitchMode = 'fade';
  setValue('studio_video_switch_duration', '0.5');
  sandbox.studioVideoSwitcherSwitch({ kind: 'test' }, 'Test');
  return engineSwitchCalls.length === 1
    && engineStartCalls.length === 0
    && engineStopCalls.length === 0;
});
check('the switch request carries the chosen source and transition', function () {
  return eq(engineSwitchCalls[0].source, { kind: 'test' })
    && eq(engineSwitchCalls[0].transition, { kind: 'fade', duration_ms: 500 });
});
check('an accepted switch never sets a client-side transition', function () {
  reset();
  sandbox.studioVideoTransition = { stale: true };
  sandbox.studioVideoEngineSwitch = function (source, transition, handlers) {
    engineSwitchCalls.push({ source: source, transition: transition });
    if (handlers && handlers.ok) { handlers.ok({ ok: 1 }); }
    return true;
  };
  sandbox.studioVideoSwitcherSwitch({ kind: 'test' }, 'Test');
  var clean = sandbox.studioVideoTransition === null;
  sandbox.studioVideoEngineSwitch = function (source, transition, handlers) {
    engineSwitchCalls.push({ source: source, transition: transition, handlers: handlers });
    return true;
  };
  return clean && engineStartCalls.length === 0;
});
check('a switch refusal falls back to stop and start', function () {
  reset();
  sandbox.studioVideoEngineRunning = true;
  sandbox.studioVideoEngineSwitch = function (source, transition, handlers) {
    engineSwitchCalls.push({ source: source, transition: transition });
    if (handlers && handlers.fail) { handlers.fail('refused'); }
    return true;
  };
  sandbox.studioVideoSwitcherSwitch({ kind: 'test' }, 'Test');
  var started = engineStartCalls.length === 1;
  var stopped = engineStopCalls.length === 1;
  sandbox.studioVideoEngineSwitch = function (source, transition, handlers) {
    engineSwitchCalls.push({ source: source, transition: transition, handlers: handlers });
    return true;
  };
  return started && stopped;
});
check('no engine falls back to stop and start', function () {
  reset();
  sandbox.studioVideoEngineRunning = false;
  sandbox.studioVideoSwitchMode = 'cut';
  sandbox.studioVideoSwitcherSwitch({ kind: 'test' }, 'Test');
  return engineSwitchCalls.length === 0
    && engineStartCalls.length === 1
    && engineStopCalls.length === 1;
});
check('the fallback draws the client transition when it has a frame', function () {
  reset();
  sandbox.studioVideoEngineRunning = false;
  sandbox.studioVideoSwitchMode = 'wipe';
  setValue('studio_video_switch_duration', '0.5');
  var realCapture = sandbox.studioVideoSwitcherCapture;
  sandbox.studioVideoSwitcherCapture = function () { return { old: true }; };
  sandbox.studioVideoSwitcherSwitch({ kind: 'test' }, 'Test');
  var drew = sandbox.studioVideoTransition
    && sandbox.studioVideoTransition.mode === 'wipe'
    && sandbox.studioVideoTransition.duration === 0.5;
  sandbox.studioVideoSwitcherCapture = realCapture;
  return !!drew;
});
check('the first start has no switch request to make', function () {
  reset();
  sandbox.studioVideoEngineRunning = false;
  sandbox.studioVideoSwitchMode = 'cut';
  sandbox.studioVideoSwitcherSwitch({ kind: 'test' }, 'Test');
  return engineSwitchCalls.length === 0 && engineStartCalls.length === 1;
});

var failed = checks.filter(function (item) { return !item.ok; });
process.stdout.write(JSON.stringify(failed));
JS

	my ($fh, $tmp) = tempfile(SUFFIX => '.tmp.js');
	print {$fh} $HARNESS;
	close $fh;

	my $js = "$root/public/js/manager/studio/22_video_switcher.js";
	my $out = `$node "$tmp" "$js" 2>&1`;
	my $failed = eval { decode_json($out) };
	ok(ref $failed eq 'ARRAY', 'the node harness ran to completion')
		or diag("node said: $out");
	if (ref $failed eq 'ARRAY') {
		is(scalar @$failed, 0, 'every browser check passes')
			or diag(join "\n", map { "$_->{name}: " . ($_->{detail} || '') } @$failed);
	}
	else {
		fail('every browser check passes');
	}
}
my $markup = read_file("$root/templates/studio/markup.html.ep");
my $switcher = read_file("$root/public/js/manager/studio/22_video_switcher.js");
like($markup, qr/data-video-switch="blend"/, 'the switcher offers a Blend button');
like($markup, qr/id="studio_video_blend_mode"/, 'and a mode select');
like($markup, qr/<option value="difference"/, 'with the Difference mode');
like($switcher, qr/mode === 'fade' \|\| mode === 'wipe' \|\| mode === 'blend'/, 'the switcher accepts Blend');
like($switcher, qr/transition\.mode = String\(studioDom\('#studio_video_blend_mode'\)/, 'a blend reads its mode');
like($switcher, qr/globalCompositeOperation = ops\[transition\.blend\]/, 'the browser fallback composites the old frame in that mode');

done_testing();

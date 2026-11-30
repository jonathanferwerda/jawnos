# tests-for: public/js/manager/studio/23_video_fx.js public/js/manager/studio/21_video_engine.js
# covers:    The Video panel's geometry/timeline FX rack: the controls built into
#            the empty #studio_video_fx container, the enable toggles, the exact
#            engine wire names and controls, stage omission, the Apply restart of
#            the current source and its broadcast viewer reopen, clamping of
#            invalid control values, and the browser fallback that maps colour
#            and geometry to CSS while omitting the timeline.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP qw(decode_json);

my $root = $FindBin::Bin;
$root =~ s{/t$}{};
my $path = "$root/public/js/manager/studio/23_video_fx.js";
my $fx = read_file($path);

# --- the part is the FX hook the engine merges -------------------------------
like($fx, qr/function studioVideoEnginePlanExtras\(source\)/,
	'the part defines the plan-extras hook');
like($fx, qr/getElementById\('studio_video_fx'\)/,
	'the controls are built into #studio_video_fx');
like($fx, qr/studioVideoFxText\(/, 'dynamic labels go through jawnosT');

# --- the ids the controls carry ----------------------------------------------
# The ids are assembled at build time (op name plus control key), so the source
# check follows the construction and the node harness asserts the real ids.
like($fx, qr/id = 'studio_video_fx_' \+ item\.stage/,
	'each stage gets an id');
like($fx, qr/'studio_video_fx_' \+ item\.name \+ '_enabled'/,
	'each operation gets an enable toggle id');
like($fx, qr/'studio_video_fx_' \+ item\.name \+ '_' \+ control\.key/,
	'each field gets an id from its operation and key');
like($fx, qr/apply\.id = 'studio_video_fx_apply'/, 'the Apply button has its id');
like($fx, qr/studioVideoFxSpec\(\)/, 'one spec names every operation and control');

# --- the wire names and controls ---------------------------------------------
foreach my $name (qw(crop scale rotate freeze crossfade wipe)) {
	like($fx, qr/name: '\Q$name\E'/, "the plan writes the $name op");
}
like($fx, qr/if \(geometry\.length\) \{ plan\.geometry = \{ ops: geometry \}; \}/,
	'an empty geometry stage is omitted');
like($fx, qr/if \(timeline\.length\) \{ plan\.timeline = \{ ops: timeline \}; \}/,
	'an empty timeline stage is omitted');

# --- validation and Apply ----------------------------------------------------
like($fx, qr/function studioVideoFxNumber\(/, 'numbers are clamped');
like($fx, qr/function studioVideoFxTurns\(/, 'quarter turns wrap modulo four');
like($fx, qr/function studioVideoFxChoice\(/, 'mode and direction are restricted to accepted values');
like($fx, qr/studioVideoEngineStop\(\)/, 'Apply stops the current preview');
like($fx, qr/studioVideoEngineStart\(current, null\)/, 'Apply restarts the current source');
like($fx, qr/function studioVideoFxBrowserStyle\(/, 'a pure helper maps a plan to browser CSS');
like($fx, qr/function studioVideoFxBrowserApply\(/, 'the fallback paints the camera preview');
like($fx, qr/function studioVideoFxBrowserClear\(/, 'a started engine clears the fallback');
like($fx, qr/The browser is showing the colour and geometry approximation[\s\S]*?timeline effects need the video engine/,
	'Apply says the browser is approximating and the timeline needs the engine');

# --- Apply reopens the broadcast viewer it had -------------------------------
like($fx, qr/var watching = [\s\S]*?studioVideoBroadcastRunning[\s\S]*?studioVideoBroadcastSocket/,
	'Apply captures the broadcast viewer before stopping the preview');
like($fx, qr/if \(watching && typeof studioVideoBroadcastStart === 'function'\)/,
	'and reopens only a viewer the person already had');
like($fx, qr/setTimeout\(function \(\) \{[\s\S]*?studioVideoBroadcastStart\(\);[\s\S]*?\}, 250\);/,
	'the reopen waits for the new broadcast sink');
like($fx, qr/if \(typeof studioVideoEngineRunning === 'undefined' \|\| !studioVideoEngineRunning\) \{ return; \}/,
	'and a preview stopped again leaves the viewer closed');
like($fx, qr/var broadcastSeq = [^\n]*studioVideoBroadcastSeq/,
	'Apply captures the viewer sequence after the restart');
like($fx, qr/studioVideoBroadcastSeq !== broadcastSeq\) \{ return; \}/,
	'a Close during the wait suppresses the reopen');
my $engine_source = read_file("$root/public/js/manager/studio/21_video_engine.js");
like($engine_source, qr/function studioVideoEngineStop\(\) \{[\s\S]*?typeof studioVideoBroadcastStop === 'function'[\s\S]*?studioVideoBroadcastStop\(\);/,
	'a normal preview stop still closes the viewer');

# --- exercise the built controls under node ----------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

my $HARNESS = <<'JS';
var fs = require('fs');
var vm = require('vm');
var target = process.argv[2];

function El(tag) {
  this.tagName = String(tag || '').toLowerCase();
  this.children = [];
  this.attributes = {};
  this.style = {};
  this.className = '';
  this.textContent = '';
  this.value = '';
  this.checked = false;
  this.disabled = false;
  this.selected = false;
  this.type = '';
  this.name = '';
  this._id = '';
  this.listeners = {};
}
El.prototype.appendChild = function (child) { this.children.push(child); return child; };
El.prototype.setAttribute = function (key, value) {
  this.attributes[key] = String(value);
  if (key === 'id') { this._id = String(value); }
};
El.prototype.getAttribute = function (key) {
  return Object.prototype.hasOwnProperty.call(this.attributes, key) ? this.attributes[key] : null;
};
El.prototype.removeAttribute = function (key) { delete this.attributes[key]; };
El.prototype.addEventListener = function (type, fn) { this.listeners[type] = fn; };
Object.defineProperty(El.prototype, 'id', {
  get: function () { return this._id; },
  set: function (value) { this._id = String(value); this.attributes.id = String(value); }
});

var host = new El('div');
host.id = 'studio_video_fx';

// A camera preview the fallback paints. A real monitor carries its intrinsic
// size; this stands in for a 640x360 camera so crop percentages are exact.
var monitor = new El('video');
monitor.id = 'studio_video_monitor';
monitor.videoWidth = 640;
monitor.videoHeight = 360;
host.appendChild(monitor);

function findById(node, id) {
  if (!node) { return null; }
  if (node.id === id) { return node; }
  for (var i = 0; i < node.children.length; i++) {
    var found = findById(node.children[i], id);
    if (found) { return found; }
  }
  return null;
}

var document = {
  readyState: 'loading',
  createElement: function (tag) { return new El(tag); },
  getElementById: function (id) { return findById(host, id); },
  addEventListener: function () {}
};

var sandbox = {
  document: document,
  console: console,
  isFinite: isFinite,
  parseInt: parseInt,
  String: String,
  Object: Object,
  JSON: JSON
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
function byId(id) { return document.getElementById(id); }
function enable(name, on) { byId('studio_video_fx_' + name + '_enabled').checked = (on !== false); }
function setValue(name, key, value) { byId('studio_video_fx_' + name + '_' + key).value = String(value); }
function allText(node) {
  var text = node.textContent || '';
  for (var i = 0; i < node.children.length; i++) { text += ' ' + allText(node.children[i]); }
  return text;
}
function plan() { return sandbox.studioVideoEnginePlanExtras({ kind: 'test' }); }

check('the rack builds into #studio_video_fx', function () {
  return sandbox.studioVideoFxBuild() === true && host.children.length > 0;
});
check('every control has its id', function () {
  var ids = [
    'studio_video_fx_geometry', 'studio_video_fx_timeline', 'studio_video_fx_apply',
    'studio_video_fx_crop_enabled', 'studio_video_fx_crop_x', 'studio_video_fx_crop_y',
    'studio_video_fx_crop_width', 'studio_video_fx_crop_height',
    'studio_video_fx_scale_enabled', 'studio_video_fx_scale_width',
    'studio_video_fx_scale_height', 'studio_video_fx_scale_mode',
    'studio_video_fx_rotate_enabled', 'studio_video_fx_rotate_turns',
    'studio_video_fx_freeze_enabled', 'studio_video_fx_freeze_frames',
    'studio_video_fx_crossfade_enabled', 'studio_video_fx_crossfade_duration',
    'studio_video_fx_wipe_enabled', 'studio_video_fx_wipe_direction',
    'studio_video_fx_wipe_feather', 'studio_video_fx_wipe_duration'
  ];
  for (var i = 0; i < ids.length; i++) { if (!byId(ids[i])) { return false; } }
  return true;
});
check('the controls start with sensible defaults', function () {
  return byId('studio_video_fx_crop_x').value === '0'
    && byId('studio_video_fx_crop_y').value === '0'
    && byId('studio_video_fx_crop_width').value === '640'
    && byId('studio_video_fx_crop_height').value === '360'
    && byId('studio_video_fx_scale_width').value === '1280'
    && byId('studio_video_fx_scale_height').value === '720'
    && byId('studio_video_fx_scale_mode').value === 'fit'
    && byId('studio_video_fx_rotate_turns').value === '0'
    && byId('studio_video_fx_freeze_frames').value === '3'
    && byId('studio_video_fx_crossfade_duration').value === '12'
    && byId('studio_video_fx_wipe_direction').value === 'left'
    && byId('studio_video_fx_wipe_feather').value === '4'
    && byId('studio_video_fx_wipe_duration').value === '12';
});
check('every enable toggle starts off', function () {
  var names = ['crop', 'scale', 'rotate', 'freeze', 'crossfade', 'wipe'];
  for (var i = 0; i < names.length; i++) {
    var toggle = byId('studio_video_fx_' + names[i] + '_enabled');
    if (!toggle || toggle.checked !== false) { return false; }
  }
  return true;
});
check('the rack labels every stage and operation', function () {
  var text = allText(host);
  var words = ['Geometry', 'Timeline', 'Crop', 'Scale', 'Rotate', 'Freeze', 'Crossfade', 'Wipe', 'Apply'];
  for (var i = 0; i < words.length; i++) { if (text.indexOf(words[i]) < 0) { return false; } }
  return true;
});

check('no enabled op is the identity plan', function () { return eq(plan(), {}); });

enable('crop');
check('crop maps to the exact wire object', function () {
  return eq(plan(), { geometry: { ops: [
    { name: 'crop', controls: { x: 0, y: 0, width: 640, height: 360 } }
  ] } });
});

enable('scale'); enable('rotate'); enable('freeze'); enable('crossfade'); enable('wipe');
setValue('rotate', 'turns', 1);
check('the full rack writes both stages in stage order', function () {
  return eq(plan(), {
    geometry: { ops: [
      { name: 'crop', controls: { x: 0, y: 0, width: 640, height: 360 } },
      { name: 'scale', controls: { width: 1280, height: 720, mode: 'fit' } },
      { name: 'rotate', controls: { turns: 1 } }
    ] },
    timeline: { ops: [
      { name: 'freeze', controls: { frames: 3 } },
      { name: 'crossfade', controls: { duration: 12 } },
      { name: 'wipe', controls: { direction: 'left', feather: 4, duration: 12 } }
    ] }
  });
});

enable('crop', false); enable('scale', false); enable('rotate', false);
check('an empty geometry stage is omitted', function () {
  var got = plan();
  return !Object.prototype.hasOwnProperty.call(got, 'geometry')
    && got.timeline && got.timeline.ops.length === 3;
});
enable('freeze', false); enable('crossfade', false); enable('wipe', false);
check('an empty timeline stage is omitted too', function () { return eq(plan(), {}); });

enable('crop'); enable('scale'); enable('rotate'); enable('freeze'); enable('crossfade'); enable('wipe');
setValue('crop', 'x', -5);
setValue('crop', 'y', 'abc');
setValue('crop', 'width', 0);
setValue('crop', 'height', 999999);
setValue('scale', 'width', 999999);
setValue('scale', 'height', -20);
setValue('scale', 'mode', 'bogus');
setValue('rotate', 'turns', 9);
setValue('freeze', 'frames', -3);
setValue('crossfade', 'duration', 'nonsense');
setValue('wipe', 'direction', 'sideways');
setValue('wipe', 'feather', -4);
setValue('wipe', 'duration', 0);
check('invalid values are clamped or refused', function () {
  return eq(plan(), {
    geometry: { ops: [
      { name: 'crop', controls: { x: 0, y: 0, width: 1, height: 16384 } },
      { name: 'scale', controls: { width: 16384, height: 1, mode: 'fit' } },
      { name: 'rotate', controls: { turns: 1 } }
    ] },
    timeline: { ops: [
      { name: 'freeze', controls: { frames: 0 } },
      { name: 'crossfade', controls: { duration: 12 } },
      { name: 'wipe', controls: { direction: 'left', feather: 0, duration: 0 } }
    ] }
  });
});
setValue('rotate', 'turns', -1);
check('quarter turns wrap like the engine', function () {
  return plan().geometry.ops[2].controls.turns === 3;
});

// --- the pure browser-style helper -------------------------------------------
check('an empty plan is the identity style', function () {
  return eq(sandbox.studioVideoFxBrowserStyle({}),
    { filter: '', clipPath: '', objectFit: '', transform: '' });
});
check('colour inserts map to CSS filters', function () {
  var style = sandbox.studioVideoFxBrowserStyle({ inserts: [
    { name: 'grayscale', controls: { mix: 50 } },
    { name: 'brightness', controls: { level: -255 } },
    { name: 'contrast', controls: { amount: 50 } },
    { name: 'saturation', controls: { amount: -100 } },
    { name: 'hue', controls: { degrees: 90 } },
    { name: 'blur', controls: { radius: 4 } },
    { name: 'mirror', controls: {} }
  ] });
  return style.filter === 'grayscale(50%) brightness(0%) contrast(150%) saturate(0%) hue-rotate(90deg) blur(4px)'
    && style.transform === 'scaleX(-1)';
});
check('a bypassed insert is skipped', function () {
  var style = sandbox.studioVideoFxBrowserStyle({ inserts: [
    { name: 'grayscale', controls: { mix: 100 }, bypass: true },
    { name: 'mirror', controls: {}, bypass: true },
    { name: 'brightness', controls: { level: 0 } }
  ] });
  return style.filter === 'brightness(100%)' && style.transform === '';
});
check('effects without a faithful CSS equivalent are omitted', function () {
  var style = sandbox.studioVideoFxBrowserStyle({ inserts: [
    { name: 'sharpen', controls: { amount: 100, radius: 2 } },
    { name: 'vignette', controls: { amount: 100, radius: 50 } },
    { name: 'grain', controls: { amount: 100, size: 2 } },
    { name: 'color_balance', controls: { low: 10, mid: 20, high: 30 } }
  ] });
  return style.filter === '' && style.transform === '';
});
check('geometry maps to clip-path, object-fit and rotate', function () {
  var style = sandbox.studioVideoFxBrowserStyle({ geometry: { ops: [
    { name: 'crop', controls: { x: 100, y: 50, width: 200, height: 100 } },
    { name: 'scale', controls: { width: 1280, height: 720, mode: 'fill' } },
    { name: 'rotate', controls: { turns: 1 } }
  ] } }, { width: 400, height: 200 });
  return style.clipPath === 'inset(25% 25% 25% 25%)'
    && style.objectFit === 'cover'
    && style.transform === 'rotate(90deg)'
    && style.filter === '';
});
check('an enabled rack state maps through the same helper', function () {
  var style = sandbox.studioVideoFxBrowserStyle({
    enabled: { crop: true, scale: true, rotate: true },
    values: {
      crop: { x: 0, y: 0, width: 320, height: 180 },
      scale: { width: 1280, height: 720, mode: 'stretch' },
      rotate: { turns: 3 }
    }
  }, { width: 640, height: 360 });
  return style.clipPath === 'inset(0% 50% 50% 0%)'
    && style.objectFit === 'fill'
    && style.transform === 'rotate(270deg)';
});
check('timeline ops are omitted from the browser style', function () {
  var style = sandbox.studioVideoFxBrowserStyle({ timeline: { ops: [
    { name: 'freeze', controls: { frames: 3 } },
    { name: 'crossfade', controls: { duration: 12 } },
    { name: 'wipe', controls: { direction: 'left', feather: 4, duration: 12 } }
  ] } });
  return style.filter === '' && style.clipPath === ''
    && style.objectFit === '' && style.transform === '';
});
check('mirror and rotate compose with the mirror outermost', function () {
  var style = sandbox.studioVideoFxBrowserStyle({
    geometry: { ops: [{ name: 'rotate', controls: { turns: 3 } }] },
    inserts: [{ name: 'mirror', controls: {} }]
  });
  return style.transform === 'scaleX(-1) rotate(270deg)';
});

// --- Apply's engine and fallback paths ---------------------------------------
setValue('crop', 'x', 0);
setValue('crop', 'y', 0);
setValue('crop', 'width', 320);
setValue('crop', 'height', 180);
setValue('scale', 'width', 1280);
setValue('scale', 'height', 720);
setValue('scale', 'mode', 'fit');
setValue('rotate', 'turns', 1);

var stopCalls = 0, startCalls = 0, startSource = null, startPlan = null;
sandbox.studioVideoEngineStop = function () { stopCalls++; };
sandbox.studioVideoEngineStart = function (source) {
  startCalls++;
  startSource = source;
  startPlan = sandbox.studioVideoEnginePlanExtras(source);
  return true;
};
sandbox.studioVideoEngineRunning = false;
check('Apply without an engine paints the browser approximation', function () {
  var applied = sandbox.studioVideoFxApply({ kind: 'test' });
  return applied === false && stopCalls === 0 && startCalls === 0
    && /browser/i.test(sandbox.studioVideoFxLastStatus)
    && /timeline/i.test(sandbox.studioVideoFxLastStatus)
    && monitor.style.clipPath === 'inset(0% 50% 50% 0%)'
    && monitor.style.objectFit === 'contain'
    && monitor.style.transform === 'rotate(90deg)'
    && monitor.style.filter === '';
});

sandbox.studioVideoEngineRunning = true;
check('Apply restarts the current source with the new plan', function () {
  var applied = sandbox.studioVideoFxApply({ kind: 'take', src: '/manager/studio/take_file?id=1' });
  return applied === true && stopCalls === 1 && startCalls === 1
    && eq(startSource, { kind: 'take', src: '/manager/studio/take_file?id=1' })
    && startPlan.geometry.ops[0].controls.width === 320
    && startPlan.timeline.ops.length === 3;
});
check('a started engine clears the browser approximation', function () {
  return monitor.style.clipPath === '' && monitor.style.objectFit === ''
    && monitor.style.transform === '' && monitor.style.filter === '';
});

var failed = 0;
for (var i = 0; i < checks.length; i++) { if (!checks[i].ok) { failed++; } }
process.stdout.write(JSON.stringify({ checks: checks, failed: failed }));
process.exit(failed ? 1 : 0);
JS

SKIP: {
	skip 'node is not available for the FX harness', 1 unless $have_node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh $HARNESS;
	close $fh;

	my $out = `"$node" "$harness" "$path" 2>&1`;
	my $data = eval { decode_json($out) };
	if (!$data || ref($data) ne 'HASH') {
		fail('the FX harness produced JSON');
		diag($out);
	}
	else {
		for my $check (@{ $data->{checks} || [] }) {
			ok($check->{ok}, $check->{name});
			diag($check->{detail}) if !$check->{ok} && defined $check->{detail};
		}
	}
}

done_testing();

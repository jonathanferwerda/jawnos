# tests-for: public/js/manager/studio/23_video_fx.js public/js/manager/studio/21_video_engine.js templates/studio/style.html.ep
# covers:    The Video panel's FX rack: the pedal cards built into the empty
#            #studio_video_fx container, the enable toggles, the colour pedals
#            (green screen chroma_key with a fill colour, cartoonify, brightness,
#            contrast, black-and-white grayscale, sepia, colourize), the
#            enhancement preset remaster chain
#            (color_balance/contrast/saturation/sharpen/grain/vignette), the
#            exact engine insert and geometry wire names and their order, stage
#            omission, the always-on pedals' lit LED and their control-less
#            fields row, the wipe-edge inputs the switcher still reads (no
#            timeline op emitted), the Apply replan of the running preview (and
#            its stop/start restart fallback and broadcast viewer reopen),
#            clamping of invalid control values, and
#            the browser fallback that maps colour and geometry to CSS while
#            omitting the inserts it cannot draw.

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
like($fx, qr/if \(source && source\.video_printed\) \{ return \{\}; \}/,
	'a printed video take sends an empty plan and is not graded again');
like($fx, qr/getElementById\('studio_video_fx'\)/,
	'the controls are built into #studio_video_fx');
like($fx, qr/studioVideoFxText\(/, 'dynamic labels go through jawnosT');

# --- the ids the controls carry ----------------------------------------------
like($fx, qr/chain\.id = 'studio_video_fx_chain'/, 'the reorderable pedals share one chain container');
like($fx, qr/extras\.id = 'studio_video_fx_extras'/, 'the always-on and non-insert pedals sit in extras');
like($fx, qr/var STUDIO_VIDEO_FX_ORDER/, 'the default chain order is named');
like($fx, qr/function studioVideoFxNormalizeOrder/, 'an order from elsewhere is normalised');
like($fx, qr/order: studioVideoFxNormalizeOrder\(\)/, 'the state carries the chain order');
like($fx, qr/'studio_video_fx_' \+ item\.name \+ '_enabled'/,
	'each gated operation gets an enable toggle id');
like($fx, qr/'studio_video_fx_' \+ item\.name \+ '_' \+ control\.key/,
	'each field gets an id from its operation and key');
like($fx, qr/apply\.id = 'studio_video_fx_apply'/, 'the Apply button has its id');
like($fx, qr/studioVideoFxSpec\(\)/, 'one spec names every operation and control');

# --- the colour inserts and the enhancement chain ---------------------------
like($fx, qr/if \(inserts\.length\) \{ plan\.inserts = inserts; \}/,
	'an empty insert stage is omitted');
like($fx, qr/name: 'chroma_key', bypass: 0, controls: \{/,
	'green screen is a chroma_key insert');
like($fx, qr/hue: \(values\.greenscreen\.key === 'blue'\) \? 240 : 120/,
	'the key hue follows green/blue');
like($fx, qr/fill_r: fill\[0\], fill_g: fill\[1\], fill_b: fill\[2\]/,
	'the keyed pixels take the fill colour');
like($fx, qr/function studioVideoFxHex\(hex, fallback\)/, 'a #rrggbb fill is parsed');
like($fx, qr/function studioVideoFxFill\(value, fallback\)/, 'the fill input is validated');
like($fx, qr/name: 'cartoon', bypass: 0, controls: \{ levels: values\.cartoon\.levels, edge: values\.cartoon\.edge, threshold: values\.cartoon\.threshold \}/,
	'cartoonify passes its three controls');
like($fx, qr/name: 'brightness', bypass: 0, controls: \{ level: values\.brightness\.level \}/,
	'the brightness pedal');
like($fx, qr/name: 'contrast', bypass: 0, controls: \{ amount: values\.contrast\.amount, pivot: 128 \}/,
	'the contrast pedal');
like($fx, qr/\{ stage: 'colour', name: 'blackwhite', label: '[^']*', controls: \[\] \}/,
	'black and white is a control-less colour pedal');
like($fx, qr/\{ stage: 'colour', name: 'sepia', label: '[^']*', controls: \[\n\s*\{ key: 'mix', label: '[^']*', type: 'number', min: 0, max: 100 \}/,
	'sepia carries a 0..100 mix');
like($fx, qr/\{ stage: 'colour', name: 'colourize', label: '[^']*', controls: \[\n\s*\{ key: 'strength', label: '[^']*', type: 'number', min: 0, max: 100 \}/,
	'colourize carries a 0..100 strength');
like($fx, qr/sepia: \{ mix: 100 \},[\s\S]*?colourize: \{ strength: 70 \}/,
	'the sepia and colourize defaults');
like($fx, qr/if \(enabled\.blackwhite\) \{ inserts\.push\(\{ name: 'grayscale', bypass: 0, controls: \{\} \}\); \}/,
	'black-and-white emits a control-less grayscale insert');
like($fx, qr/if \(enabled\.sepia\) \{ inserts\.push\(\{ name: 'sepia', bypass: 0, controls: \{ mix: values\.sepia\.mix \} \}\); \}/,
	'sepia emits its mix');
like($fx, qr/if \(enabled\.colourize\) \{ inserts\.push\(\{ name: 'colourize', bypass: 0, controls: \{ strength: values\.colourize\.strength \} \}\); \}/,
	'colourize emits its strength');
like($fx, qr/for \(var i = 0; i < order\.length; i\+\+\)[\s\S]*?emitters\[order\[i\]\]/,
	'the plan walks the chain order through per-name emitters');
like($fx, qr/lut: function \(\)[\s\S]*?emitEnhance\(\)/,
	'the enhancement remaster rides with the LUT (the grade boundary)');
like($fx, qr/studioVideoFxState\.order = studioVideoFxReadOrder\(\)/,
	'a drag stores the DOM order');
like($fx, qr/function studioVideoEnhanceInserts\(enhance\)/, 'the remaster chain is built');
like($fx, qr/if \(p === 'clean'\) \{ cb\(-4, 2, 6\); contrast\(6\); sat\(4\); sharp\(sharpen \|\| 18\); \}/,
	'Clean: gentle tone, contrast, colour, sharpen');
like($fx, qr/else if \(p === 'hd'\) \{ cb\(-8, 3, 10\); contrast\(10\); sat\(8\); sharp\(sharpen \|\| 32\); grain\(2\); \}/,
	'HD: stronger tone and detail, a little grain');
like($fx, qr/else if \(p === 'cinema'\) \{ cb\(-12, 4, 14\); contrast\(14\); sat\(10\); sharp\(sharpen \|\| 24\); grain\(5\); vig\(12, 60\); \}/,
	'Cinema: filmic blacks, grain and vignette');
like($fx, qr/var factor = \(p === 'cinema'\) \? 0\.4 : \(p === 'hd' \? 0\.7 : 0\.6\);/, 'each preset weighted for sharpness');
like($fx, qr/function emitEnhance\(\)[\s\S]*?studioVideoEnhanceInserts\(values\.enhance\)/, 'the enhancement rides the insert list');

# --- geometry, and no timeline ----------------------------------------------
foreach my $name (qw(crop scale rotate)) {
	like($fx, qr/name: '\Q$name\E'/, "the plan writes the $name geometry op");
}
like($fx, qr/if \(geometry\.length\) \{ plan\.geometry = \{ ops: geometry \}; \}/,
	'an empty geometry stage is omitted');
unlike($fx, qr/plan\.timeline/, 'no timeline stage is ever emitted');
unlike($fx, qr/name: '(?:freeze|crossfade)'/, 'freeze and crossfade are gone from the plan');
unlike($fx, qr/timeline\.push\(\{ name: 'wipe'/, 'wipe is not emitted as a timeline op');
like($fx, qr/studioVideoFxReadValue\('wipe', 'direction'\)/, 'the wipe direction is still read for the switcher');
like($fx, qr/studioVideoFxReadValue\('wipe', 'feather'\)/, 'the wipe feather is still read for the switcher');
unlike($fx, qr/studioVideoFxReadValue\('wipe', 'duration'\)/, 'the rack no longer carries its own wipe duration');

# --- the pedal markup contract in the built DOM -----------------------------
like($fx, qr/'studio_video_fx_op video_fx_pedal'/, 'each op is a pedal card');
like($fx, qr/'video_fx_pedal_head'/, 'a pedal has a head');
like($fx, qr/'video_fx_pedal_led'/, 'a pedal has an LED');
like($fx, qr/'video_fx_pedal_title'/, 'a pedal has a title');
like($fx, qr/'video_fx_pedal_fields'/, 'the inputs live in the fields row');
like($fx, qr/'video_fx_pedal_foot'/, 'a pedal has a drawn foot');
like($fx, qr/'video_fx_pedal_foot video_fx_pedal_stomp'/, 'a gated pedal has a real stomp button');
like($fx, qr/'video_fx_pedal_grip'/, 'a reorderable card has a drag grip');
like($fx, qr/Drag to reorder this pedal/, 'the grip carries a translatable hint');
like($fx, qr/items: '> \.video_fx_pedal'/, 'the chain is the sortable container');
like($fx, qr/handle: '\.video_fx_pedal_grip'/, 'the grip is the only drag handle');
like($fx, qr/item\.toggle !== false/, 'an ungated item (enhance, wipe edge) skips the checkbox');
like($fx, qr/video_fx_pedal_always/, 'an always-on pedal (enhance, wipe edge) carries the lit class');
like($fx, qr/if \(item\.controls && item\.controls\.length\) \{/, 'a control-less pedal skips the empty fields row');

# --- validation and Apply ----------------------------------------------------
like($fx, qr/function studioVideoFxNumber\(/, 'numbers are clamped');
like($fx, qr/function studioVideoFxTurns\(/, 'quarter turns wrap modulo four');
like($fx, qr/function studioVideoFxChoice\(/, 'mode and direction are restricted to accepted values');
like($fx, qr/studioVideoEngineStop\(\)/, 'Apply stops the current preview');
like($fx, qr/studioVideoEngineStart\(current, null\)/, 'Apply restarts the current source');
like($fx, qr/function studioVideoFxBrowserStyle\(/, 'a pure helper maps a plan to browser CSS');
like($fx, qr/function studioVideoFxBrowserApply\(/, 'the fallback paints the camera preview');
like($fx, qr/function studioVideoFxBrowserClear\(/, 'a started engine clears the fallback');
like($fx, qr/The browser is showing a colour and geometry approximation[\s\S]*?the video engine draws the full effect/,
	'Apply says the browser is approximating the full effect');
like($fx, qr/studioVideoEngineReplan\(studioVideoEnginePlanExtras\(current\), \{/,
	'Apply tries a live replan with the plan extras first');
like($fx, qr/reply\.ok && !reply\.rebind/,
	'a replan answered ok without a rebind counts as applied');
like($fx, qr/fail: function \(\) \{ studioVideoFxRestart\(current, state\); \}/,
	'a refused replan falls back to the stop/start restart');
like($fx, qr/studioVideoEngineSilentRecording/,
	'a silent bounce recording is never replanned under');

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

# --- the shared pedal stylesheet --------------------------------------------
my $style = read_file("$root/templates/studio/style.html.ep");
like($style, qr/\.video_fx_pedal\s*\{/, 'the Studio stylesheet dresses the pedal case');
like($style, qr/\.video_fx_pedal_led\s*\{/, 'it draws the LED');
like($style, qr/\.video_fx_pedal:has\(input\[type="checkbox"\]:checked\) \.video_fx_pedal_led/, 'the LED lights when the pedal is on');
like($style, qr/\.video_fx_pedal_always \.video_fx_pedal_led\s*\{/, 'the always-on pedal LED is lit by CSS');
like($style, qr/\.video_fx_pedal_fields input:not\(\[type="checkbox"\]\)[\s\S]*?box-shadow:\s*inset/, 'the fields row inputs read as inset pedal controls');
like($style, qr/\.video_fx_pedal_foot\s*\{/, 'it draws the pedal foot');
like($style, qr/\.video_fx_pedal_grip\s*\{/, 'it styles the drag grip');
like($style, qr/\.video_fx_pedal_stomp\s*\{/, 'it resets the stomp button');
like($style, qr/\.studio_video_fx_chain\s*,?[\s\S]*?flex-direction:\s*column/, 'the chain stacks its cards');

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
  Math: Math,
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
function hasClass(node, cls) { return !!node && (' ' + node.className + ' ').indexOf(' ' + cls + ' ') >= 0; }
function findPedal(name) {
  var stack = [host];
  while (stack.length) {
    var n = stack.pop();
    if (n.attributes && n.attributes['data-fx-pedal'] === name) { return n; }
    for (var i = 0; i < n.children.length; i++) { stack.push(n.children[i]); }
  }
  return null;
}
function findClass(node, cls) {
  if (!node) { return null; }
  if (hasClass(node, cls)) { return node; }
  for (var i = 0; i < node.children.length; i++) {
    var found = findClass(node.children[i], cls);
    if (found) { return found; }
  }
  return null;
}

function pedalNames(container) {
  var names = [];
  if (!container || !container.children) { return names; }
  for (var i = 0; i < container.children.length; i++) {
    var node = container.children[i];
    if (node.attributes && node.attributes['data-fx-pedal']) { names.push(node.attributes['data-fx-pedal']); }
  }
  return names;
}

check('the rack builds into #studio_video_fx', function () {
  return sandbox.studioVideoFxBuild() === true && host.children.length > 0;
});
check('every control has its id', function () {
  var ids = [
    'studio_video_fx_chain', 'studio_video_fx_extras', 'studio_video_fx_apply',
    'studio_video_fx_crop_enabled', 'studio_video_fx_crop_x', 'studio_video_fx_crop_y',
    'studio_video_fx_crop_width', 'studio_video_fx_crop_height',
    'studio_video_fx_scale_enabled', 'studio_video_fx_scale_width',
    'studio_video_fx_scale_height', 'studio_video_fx_scale_mode',
    'studio_video_fx_rotate_enabled', 'studio_video_fx_rotate_turns',
    'studio_video_fx_greenscreen_enabled', 'studio_video_fx_greenscreen_key',
    'studio_video_fx_greenscreen_tolerance', 'studio_video_fx_greenscreen_fill',
    'studio_video_fx_cartoon_enabled', 'studio_video_fx_cartoon_levels',
    'studio_video_fx_cartoon_edge', 'studio_video_fx_cartoon_threshold',
    'studio_video_fx_brightness_enabled', 'studio_video_fx_brightness_level',
    'studio_video_fx_contrast_enabled', 'studio_video_fx_contrast_amount',
    'studio_video_fx_blackwhite_enabled',
    'studio_video_fx_sepia_enabled', 'studio_video_fx_sepia_mix',
    'studio_video_fx_colourize_enabled', 'studio_video_fx_colourize_strength',
    'studio_video_fx_enhance_preset', 'studio_video_fx_enhance_sharpen',
    'studio_video_fx_wipe_direction', 'studio_video_fx_wipe_feather'
  ];
  for (var i = 0; i < ids.length; i++) { if (!byId(ids[i])) { return false; } }
  return true;
});
check('the controls start with sensible defaults', function () {
  return byId('studio_video_fx_crop_x').value === '0'
    && byId('studio_video_fx_crop_width').value === '640'
    && byId('studio_video_fx_scale_width').value === '1280'
    && byId('studio_video_fx_scale_mode').value === 'fit'
    && byId('studio_video_fx_rotate_turns').value === '0'
    && byId('studio_video_fx_greenscreen_key').value === 'green'
    && byId('studio_video_fx_greenscreen_tolerance').value === '30'
    && byId('studio_video_fx_greenscreen_fill').value === '#000000'
    && byId('studio_video_fx_cartoon_levels').value === '6'
    && byId('studio_video_fx_brightness_level').value === '0'
    && byId('studio_video_fx_contrast_amount').value === '0'
    && byId('studio_video_fx_sepia_mix').value === '100'
    && byId('studio_video_fx_colourize_strength').value === '70'
    && byId('studio_video_fx_enhance_preset').value === 'off'
    && byId('studio_video_fx_enhance_sharpen').value === '0'
    && byId('studio_video_fx_wipe_direction').value === 'left'
    && byId('studio_video_fx_wipe_feather').value === '4';
});
check('the gated toggles start off', function () {
  var names = ['crop', 'scale', 'rotate', 'greenscreen', 'cartoon', 'brightness', 'contrast',
    'blackwhite', 'sepia', 'colourize'];
  for (var i = 0; i < names.length; i++) {
    var toggle = byId('studio_video_fx_' + names[i] + '_enabled');
    if (!toggle || toggle.checked !== false) { return false; }
  }
  return true;
});
check('enhance and the wipe edge carry no toggle', function () {
  return !byId('studio_video_fx_enhance_enabled') && !byId('studio_video_fx_wipe_enabled');
});
check('freeze and crossfade are gone', function () {
  return !byId('studio_video_fx_freeze_enabled') && !byId('studio_video_fx_crossfade_enabled')
    && !byId('studio_video_fx_freeze_frames') && !byId('studio_video_fx_crossfade_duration')
    && !byId('studio_video_fx_wipe_duration');
});
check('the rack labels every pedal and its operation', function () {
  var text = allText(host);
  var words = ['Extras', 'Crop', 'Scale', 'Rotate',
    'Green screen', 'Cartoonify', 'Brightness', 'Contrast', 'Black & white', 'Sepia',
    'Colourize', 'Enhance', 'Wipe edge', 'Apply'];
  for (var i = 0; i < words.length; i++) { if (text.indexOf(words[i]) < 0) { return false; } }
  return true;
});

check('enhance and the wipe edge are lit as always-on pedals', function () {
  var enh = findPedal('enhance');
  var wipe = findPedal('wipe');
  var sepia = findPedal('sepia');
  return hasClass(enh, 'video_fx_pedal_always') && enh.attributes['data-always'] === '1'
    && hasClass(wipe, 'video_fx_pedal_always') && wipe.attributes['data-always'] === '1'
    && !hasClass(sepia, 'video_fx_pedal_always');
});
check('a toggle-only pedal leaves no empty fields row', function () {
  var bw = findPedal('blackwhite');
  return bw && !findClass(bw, 'video_fx_pedal_fields')
    && bw && findClass(bw, 'video_fx_pedal_led');
});
check('the chain holds every reorderable pedal in the default plan order', function () {
  var want = 'crop,scale,rotate,greenscreen,lift_gamma_gain,duotone,lut,bloom,lens_distortion,chromatic_aberration,gaussian_blur,kawase_blur,motion_blur,zoom_blur,unsharp,film_grain,glitch,crt,pixelate,halftone,transform,perspective,shape_mask,trails,cartoon,brightness,contrast,blackwhite,sepia,colourize';
  return pedalNames(byId('studio_video_fx_chain')).join(',') === want;
});
check('speed, enhance and the wipe edge stay off the reorderable chain', function () {
  var extras = pedalNames(byId('studio_video_fx_extras'));
  var chain = pedalNames(byId('studio_video_fx_chain'));
  return extras.indexOf('enhance') >= 0 && extras.indexOf('wipe') >= 0 && extras.indexOf('speed') >= 0
    && chain.indexOf('speed') < 0 && chain.indexOf('enhance') < 0 && chain.indexOf('wipe') < 0;
});
check('every reorderable card carries the grip hint', function () {
  var grip = findClass(findPedal('sepia'), 'video_fx_pedal_grip');
  return grip && grip.attributes['aria-hidden'] === 'true'
    && grip.attributes['hint'] === 'Drag to reorder this pedal';
});
check('a gated pedal has a stomp button, an always-on pedal keeps its plate', function () {
  var foot = findClass(findPedal('sepia'), 'video_fx_pedal_stomp');
  var enhFoot = findClass(findPedal('enhance'), 'video_fx_pedal_foot');
  return foot && foot.tagName === 'button' && foot.attributes['aria-pressed'] === 'false'
    && enhFoot && enhFoot.tagName === 'span';
});
check('the stomp toggles the enable checkbox and applies once', function () {
  var foot = findClass(findPedal('sepia'), 'video_fx_pedal_stomp');
  var toggle = byId('studio_video_fx_sepia_enabled');
  var mix = byId('studio_video_fx_sepia_mix');
  var origApply = sandbox.studioVideoFxApply;
  var calls = 0;
  sandbox.studioVideoFxApply = function () { calls++; return false; };
  foot.listeners.click({ preventDefault: function () {} });
  var on = toggle.checked === true && calls === 1 && foot.attributes['aria-pressed'] === 'true'
    && mix.disabled === false;
  foot.listeners.click({ preventDefault: function () {} });
  var off = toggle.checked === false && calls === 2 && foot.attributes['aria-pressed'] === 'false'
    && mix.disabled === true;
  sandbox.studioVideoFxApply = origApply;
  return on && off;
});
check('the plan follows a reordered chain', function () {
  var got = sandbox.studioVideoFxBuildPlan({
    order: ['brightness', 'greenscreen', 'contrast'],
    values: sandbox.studioVideoFxDefaultValues(),
    enabled: { greenscreen: true, brightness: true, contrast: true }
  });
  var names = [];
  for (var i = 0; i < (got.inserts || []).length; i++) { names.push(got.inserts[i].name); }
  return names.join(',') === 'brightness,chroma_key,contrast';
});
check('unknown and missing order names are normalised', function () {
  var order = sandbox.studioVideoFxNormalizeOrder(['sepia', 'bogus', 'sepia']);
  return order[0] === 'sepia' && order.indexOf('bogus') < 0
    && order.length === 30 && order[order.length - 1] === 'colourize';
});

enable('crop');
check('crop maps to the exact wire object', function () {
  return eq(plan(), { geometry: { ops: [
    { name: 'crop', controls: { x: 0, y: 0, width: 640, height: 360 } }
  ] } });
});

enable('scale'); enable('rotate');
enable('greenscreen'); enable('cartoon'); enable('brightness'); enable('contrast');
setValue('rotate', 'turns', 1);
check('the full rack writes inserts first, then geometry', function () {
  return eq(plan(), {
    inserts: [
      { name: 'chroma_key', bypass: 0, controls: { hue: 120, tolerance: 30, softness: 10, min_sat: 20, spill: 0, fill_r: 0, fill_g: 0, fill_b: 0 } },
      { name: 'cartoon', bypass: 0, controls: { levels: 6, edge: 40, threshold: 60 } },
      { name: 'brightness', bypass: 0, controls: { level: 0 } },
      { name: 'contrast', bypass: 0, controls: { amount: 0, pivot: 128 } }
    ],
    geometry: { ops: [
      { name: 'crop', controls: { x: 0, y: 0, width: 640, height: 360 } },
      { name: 'scale', controls: { width: 1280, height: 720, mode: 'fit' } },
      { name: 'rotate', controls: { turns: 1 } }
    ] }
  });
});
check('a blue screen keys hue 240', function () {
  setValue('greenscreen', 'key', 'blue');
  var got = plan();
  setValue('greenscreen', 'key', 'green');
  return got.inserts[0].controls.hue === 240;
});
enable('crop', false); enable('scale', false); enable('rotate', false);
check('an empty geometry stage is omitted', function () {
  var got = plan();
  return !Object.prototype.hasOwnProperty.call(got, 'geometry')
    && got.inserts && got.inserts.length === 4;
});
enable('greenscreen', false); enable('cartoon', false); enable('brightness', false); enable('contrast', false);
check('an empty insert stage is omitted too', function () { return eq(plan(), {}); });

// --- the new colour, optics, stylize, spatial and time pedals ---------------
enable('lift_gamma_gain'); setValue('lift_gamma_gain', 'gain', 10);
enable('duotone'); setValue('duotone', 'mix', 50);
enable('lut'); setValue('lut', 'preset', 2); setValue('lut', 'file', '/tmp/look.cube');
check('grading pedals write lift_gamma_gain, duotone and lut in order', function () {
  var got = plan();
  return got.inserts.length === 3
    && got.inserts[0].name === 'lift_gamma_gain' && got.inserts[0].controls.gain === 10
    && got.inserts[1].name === 'duotone' && got.inserts[1].controls.mix === 50
    && got.inserts[1].controls.shadow_r === 32 && got.inserts[1].controls.highlight_b === 112
    && got.inserts[2].name === 'lut' && got.inserts[2].controls.preset === 2
    && got.inserts[2].file === '/tmp/look.cube';
});
enable('lift_gamma_gain', false); enable('duotone', false); enable('lut', false);

var newOptics = ['bloom', 'lens_distortion', 'chromatic_aberration', 'gaussian_blur', 'kawase_blur', 'motion_blur', 'zoom_blur', 'unsharp'];
var newStyle = ['film_grain', 'glitch', 'crt', 'pixelate', 'halftone'];
var newSpatial = ['transform', 'perspective', 'shape_mask'];
var newTime = ['trails'];
var allNew = newOptics.concat(newStyle, newSpatial, newTime);
for (var n = 0; n < allNew.length; n++) { enable(allNew[n]); }
setValue('shape_mask', 'shape', 1);
setValue('transform', 'zoom', 120);
setValue('transform', 'anchor_x', 0);
setValue('perspective', 'tl_x', 10);
setValue('trails', 'count', 5);
check('the full new catalogue emits one wire insert each, in chain order', function () {
  var got = plan();
  var names = [];
  for (var i = 0; i < got.inserts.length; i++) { names.push(got.inserts[i].name); }
  var want = newOptics.concat(newStyle, newSpatial, newTime);
  if (names.join(',') !== want.join(',')) { return false; }
  var byName = {};
  for (var j = 0; j < got.inserts.length; j++) { byName[got.inserts[j].name] = got.inserts[j].controls; }
  return byName.shape_mask.shape === 1 && byName.transform.zoom === 120
    && byName.transform.anchor_x === 0
    && byName.perspective.tl_x === 10
    && byName.trails.count === 5 && byName.motion_blur.distance === 16
    && byName.bloom.threshold === 200 && byName.crt.curvature === 30;
});
for (var m = 0; m < allNew.length; m++) { enable(allNew[m], false); }
check('turning the new pedals off returns to the identity plan', function () { return eq(plan(), {}); });

// --- the speed stage is a plan-level time object, not an insert -------------
enable('speed');
setValue('speed', 'speed', 50);
setValue('speed', 'mode', 'blend');
check('the speed pedal writes the time stage and no insert', function () {
  var got = plan();
  return !got.inserts && !got.geometry && eq(got.time, { speed: 50, mode: 'blend' });
});
setValue('speed', 'speed', 100);
check('real time is the identity plan', function () { return eq(plan(), {}); });
enable('speed', false);
check('a disabled speed pedal leaves no time stage', function () { return eq(plan(), {}); });

// --- the enhancement preset chain -------------------------------------------
setValue('enhance', 'preset', 'hd');
setValue('enhance', 'sharpen', 0);
check('HD builds the full remaster chain', function () {
  var got = plan();
  return got.inserts.length === 5
    && eq(got.inserts[0], { name: 'color_balance', bypass: 0, controls: { low: -8, mid: 3, high: 10 } })
    && eq(got.inserts[1], { name: 'contrast', bypass: 0, controls: { amount: 10, pivot: 128 } })
    && eq(got.inserts[2], { name: 'saturation', bypass: 0, controls: { amount: 8 } })
    && eq(got.inserts[3], { name: 'sharpen', bypass: 0, controls: { amount: 32 } })
    && eq(got.inserts[4], { name: 'grain', bypass: 0, controls: { amount: 2 } });
});
setValue('enhance', 'preset', 'cinema');
setValue('enhance', 'sharpen', 50);
check('Cinema scales sharpen by 0.4 and finishes with a vignette', function () {
  var got = plan();
  var sharpen = null, vignette = null;
  for (var i = 0; i < got.inserts.length; i++) {
    if (got.inserts[i].name === 'sharpen') { sharpen = got.inserts[i].controls.amount; }
    if (got.inserts[i].name === 'vignette') { vignette = got.inserts[i]; }
  }
  return sharpen === 20 && eq(vignette, { name: 'vignette', bypass: 0, controls: { amount: 12, radius: 60 } })
    && got.inserts.length === 6;
});
setValue('enhance', 'preset', 'clean');
setValue('enhance', 'sharpen', 50);
check('Clean scales sharpen by 0.6', function () {
  var got = plan();
  for (var i = 0; i < got.inserts.length; i++) {
    if (got.inserts[i].name === 'sharpen') { return got.inserts[i].controls.amount === 30; }
  }
  return false;
});
setValue('enhance', 'preset', 'off');
setValue('enhance', 'sharpen', 0);
check('preset off with no sharpness adds nothing', function () { return eq(plan(), {}); });

// --- green screen first, then the enhancement chain -------------------------
enable('greenscreen');
setValue('enhance', 'preset', 'clean');
check('green screen precedes the enhancement chain', function () {
  var got = plan();
  return got.inserts[0].name === 'chroma_key' && got.inserts[1].name === 'color_balance';
});
enable('greenscreen', false);
setValue('enhance', 'preset', 'off');

// --- black-and-white, sepia and colourize after contrast --------------------
enable('brightness'); enable('contrast');
enable('blackwhite'); enable('sepia'); enable('colourize');
setValue('sepia', 'mix', 80);
setValue('colourize', 'strength', 40);
check('black-and-white, sepia and colourize follow contrast in order', function () {
  var got = plan();
  var names = [];
  for (var i = 0; i < got.inserts.length; i++) { names.push(got.inserts[i].name); }
  return names.join(',') === 'brightness,contrast,grayscale,sepia,colourize'
    && eq(got.inserts[2], { name: 'grayscale', bypass: 0, controls: {} })
    && eq(got.inserts[3], { name: 'sepia', bypass: 0, controls: { mix: 80 } })
    && eq(got.inserts[4], { name: 'colourize', bypass: 0, controls: { strength: 40 } });
});
enable('brightness', false); enable('contrast', false);
enable('blackwhite', false); enable('sepia', false); enable('colourize', false);

// --- invalid values are clamped ---------------------------------------------
setValue('crop', 'x', -5);
setValue('crop', 'y', 'abc');
setValue('crop', 'width', 0);
setValue('crop', 'height', 999999);
setValue('scale', 'mode', 'bogus');
setValue('rotate', 'turns', 9);
setValue('greenscreen', 'key', 'purple');
setValue('greenscreen', 'tolerance', -5);
setValue('greenscreen', 'fill', 'nothex');
setValue('cartoon', 'levels', 1);
setValue('cartoon', 'edge', 999);
setValue('cartoon', 'threshold', -3);
setValue('brightness', 'level', 999);
setValue('contrast', 'amount', -999);
setValue('sepia', 'mix', 999);
setValue('colourize', 'strength', -5);
setValue('enhance', 'preset', 'ultra');
setValue('enhance', 'sharpen', 999);
setValue('wipe', 'direction', 'sideways');
setValue('wipe', 'feather', -4);
check('invalid values are clamped or refused', function () {
  var v = sandbox.studioVideoFxReadState().values;
  return v.crop.x === 0 && v.crop.y === 0 && v.crop.width === 1 && v.crop.height === 16384
    && v.scale.mode === 'fit'
    && v.rotate.turns === 1
    && v.greenscreen.key === 'green' && v.greenscreen.tolerance === 0 && v.greenscreen.fill === '#000000'
    && v.cartoon.levels === 2 && v.cartoon.edge === 100 && v.cartoon.threshold === 0
    && v.brightness.level === 255 && v.contrast.amount === -100
    && v.sepia.mix === 100 && v.colourize.strength === 0
    && v.enhance.preset === 'off' && v.enhance.sharpen === 100
    && v.wipe.direction === 'left' && v.wipe.feather === 0;
});
setValue('greenscreen', 'fill', '#112233');
check('a valid fill hex is parsed into channels', function () {
  var v = sandbox.studioVideoFxReadState().values;
  return v.greenscreen.fill === '#112233'
    && eq(sandbox.studioVideoFxHex('#112233', [0, 0, 0]), [17, 34, 51]);
});

// --- the wipe edge the switcher reads ---------------------------------------
setValue('wipe', 'direction', 'down');
setValue('wipe', 'feather', 9);
check('the wipe direction and feather are read, with no timeline op', function () {
  var state = sandbox.studioVideoFxReadState();
  return state.values.wipe.direction === 'down'
    && state.values.wipe.feather === 9
    && !Object.prototype.hasOwnProperty.call(state.values.wipe, 'duration');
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
check('chroma_key, cartoon and the remaster inserts are omitted', function () {
  var style = sandbox.studioVideoFxBrowserStyle({ inserts: [
    { name: 'chroma_key', controls: { hue: 120, tolerance: 30 } },
    { name: 'cartoon', controls: { levels: 6, edge: 40, threshold: 60 } },
    { name: 'sharpen', controls: { amount: 100 } },
    { name: 'vignette', controls: { amount: 100, radius: 50 } },
    { name: 'grain', controls: { amount: 100 } },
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
check('mirror and rotate compose with the mirror outermost', function () {
  var style = sandbox.studioVideoFxBrowserStyle({
    geometry: { ops: [{ name: 'rotate', controls: { turns: 3 } }] },
    inserts: [{ name: 'mirror', controls: {} }]
  });
  return style.transform === 'scaleX(-1) rotate(270deg)';
});

// --- Apply's engine and fallback paths ---------------------------------------
enable('crop'); enable('scale'); enable('rotate');
setValue('crop', 'x', 0);
setValue('crop', 'y', 0);
setValue('crop', 'width', 320);
setValue('crop', 'height', 180);
setValue('scale', 'width', 1280);
setValue('scale', 'height', 720);
setValue('scale', 'mode', 'fit');
setValue('rotate', 'turns', 1);
setValue('enhance', 'preset', 'off');
setValue('enhance', 'sharpen', 0);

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
    && /effect/i.test(sandbox.studioVideoFxLastStatus)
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
    && !Object.prototype.hasOwnProperty.call(startPlan, 'timeline');
});
check('a started engine clears the browser approximation', function () {
  return monitor.style.clipPath === '' && monitor.style.objectFit === ''
    && monitor.style.transform === '' && monitor.style.filter === '';
});

var replanCalls = [];
var replanMode = 'ok0';
var replanSent = true;
sandbox.studioVideoEngineReplan = function (extras, handlers) {
  replanCalls.push({ extras: extras, handlers: handlers });
  if (!replanSent) { return false; }
  if (replanMode === 'ok0' && handlers && handlers.ok) { handlers.ok({ ok: 1, rebind: 0 }); }
  else if (replanMode === 'rebind' && handlers && handlers.ok) { handlers.ok({ ok: 1, rebind: 1 }); }
  else if (replanMode === 'fail' && handlers && handlers.fail) { handlers.fail('refused'); }
  return true;
};
check('Apply replans a running preview live without a restart', function () {
  var stops = stopCalls, starts = startCalls;
  replanMode = 'ok0'; replanSent = true; replanCalls.length = 0;
  var applied = sandbox.studioVideoFxApply({ kind: 'test' });
  return applied === true && replanCalls.length === 1
    && replanCalls[0].extras && typeof replanCalls[0].extras === 'object'
    && stopCalls === stops && startCalls === starts;
});
check('a rebind replans falls back to the restart', function () {
  var stops = stopCalls, starts = startCalls;
  replanMode = 'rebind'; replanCalls.length = 0;
  var applied = sandbox.studioVideoFxApply({ kind: 'test' });
  return applied === true && replanCalls.length === 1
    && stopCalls === stops + 1 && startCalls === starts + 1;
});
check('a refused replan falls back to the restart', function () {
  var stops = stopCalls, starts = startCalls;
  replanMode = 'fail'; replanCalls.length = 0;
  var applied = sandbox.studioVideoFxApply({ kind: 'test' });
  return applied === true && replanCalls.length === 1
    && stopCalls === stops + 1 && startCalls === starts + 1;
});
check('an unsent replan falls back to the restart', function () {
  var stops = stopCalls, starts = startCalls;
  replanSent = false; replanCalls.length = 0;
  var applied = sandbox.studioVideoFxApply({ kind: 'test' });
  replanSent = true;
  return applied === true && replanCalls.length === 1
    && stopCalls === stops + 1 && startCalls === starts + 1;
});
check('a silent bounce recording is not replanned under', function () {
  var stops = stopCalls, starts = startCalls;
  sandbox.studioVideoEngineSilentRecording = true;
  replanCalls.length = 0;
  var applied = sandbox.studioVideoFxApply({ kind: 'test' });
  sandbox.studioVideoEngineSilentRecording = false;
  return applied === true && replanCalls.length === 0
    && stopCalls === stops + 1 && startCalls === starts + 1;
});

sandbox.mixer = {
  '1': { videoFx: null },
  '2': { videoFx: { values: { brightness: { level: -12 } }, enabled: { brightness: true }, order: ['brightness'] } }
};
sandbox.studioVideoFxChannel = '1';
check('a track board is normalized and read by channel', function () {
  var got = sandbox.studioVideoFxStateFor('2');
  return got.enabled.brightness === true && got.values.brightness.level === -12
    && got.order[0] === 'brightness' && got.order.length === 30;
});
check('a fresh track board is the identity rack', function () {
  var got = sandbox.studioVideoFxStateFor('9');
  return got.enabled.brightness === false && got.values.brightness.level === 0;
});
check('the plan uses the source channel board', function () {
  var got = sandbox.studioVideoEnginePlanExtras({ kind: 'take', ch: 2 });
  var names = [];
  for (var i = 0; i < (got.inserts || []).length; i++) { names.push(got.inserts[i].name); }
  return names.indexOf('brightness') >= 0;
});
check('a printed video take sends no board', function () {
  var got = sandbox.studioVideoEnginePlanExtras({ kind: 'take', ch: 2, video_printed: true });
  return !got.inserts && !got.geometry && !got.time && !got.sources;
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

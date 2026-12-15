# tests-for: templates/persona/face.html.ep templates/persona/face_demo.html.ep public/js/manager/persona_face.js templates/apps/health.html.ep public/js/manager/health.js lib/JawnOS/Manager/Core1_tables_hooks.pm
# covers:    Jawn's face is a parametric SVG rig built from the logo, not an
#            image: the template compiles and renders the J body, the masked
#            mouth, the eyes and the doctor outfit in that order, plus the depth
#            shade, sheen, ground shadow and arms; the JS module is valid,
#            deterministic at a fixed t, complete for every preset, still under
#            prefers-reduced-motion, bends the mouth into a real smile or frown,
#            plays every idle act on a fixed schedule, caps the resting animation
#            at about 20 fps while returning to full rate for acts/attention, and
#            the Health app mounts the portrait from the scene mood it already computes.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::Template;
use Mojolicious;
use RepoSource qw(repo_root);

my $root = repo_root();
my $face_path = "$root/templates/persona/face.html.ep";
my $demo_path = "$root/templates/persona/face_demo.html.ep";
my $js_path   = "$root/public/js/manager/persona_face.js";
my $health_path = "$root/templates/apps/health.html.ep";
my $health_js_path = "$root/public/js/manager/health.js";
my $core_path = "$root/lib/JawnOS/Manager/Core1_tables_hooks.pm";

ok(-f $_, "the file exists: $_") for $face_path, $demo_path, $js_path;

my $face = read_file($face_path);
my $demo = read_file($demo_path);
my $js   = read_file($js_path);
my $health = read_file($health_path);
my $health_js = read_file($health_js_path);
my $core = read_file($core_path);

# --- the templates compile ---------------------------------------------------
# The same shape t/297 uses: Mojo::Template's parse/_compile/_wrap turns a tag
# split across text into invalid Perl, which is what a compile check catches.
my $mt = Mojo::Template->new;
my $ns = $mt->namespace;
{
	no warnings 'redefine';
	no strict 'refs';
	*{"${ns}::_escape"} = sub { $_[0] };
	my $app = Mojolicious->new;
	for my $name (grep { /^\w+$/ } keys %{ $app->renderer->helpers }) {
		*{"${ns}::$name"} = sub { '' };
	}
}

sub compiles {
	my ($src) = @_;
	my $error = '';
	my $ok = eval {
		my $t = Mojo::Template->new->parse($src);
		my $code = $t->_wrap($t->_compile->code, {});
		$code =~ s/use Mojo::Base -strict;/use Mojo::Base; no strict;/;
		eval $code;
		$error = $@;
		1;
	};
	$error ||= $@;
	return ($ok && !length($error), $error);
}

for my $pair ([ 'face', $face ], [ 'demo', $demo ]) {
	my ($ok, $error) = compiles($pair->[1]);
	ok($ok, "templates/persona/$pair->[0] compiles") or diag($error);
}

# The partial is static (no stash reads, no helpers), so it renders on its own.
my $rendered = Mojo::Template->new(autoescape => 1)->render($face);
ok(defined $rendered && length $rendered, 'the face partial renders');
like($rendered, qr/<svg\b/, 'the rendered rig is an SVG');
like($rendered, qr/role="img"/, 'the SVG is an image to assistive tech');
like($rendered, qr/aria-label="[^"]+"/, 'the SVG carries an aria-label');
like($rendered, qr/data-mood="[a-z]+"/, 'the mood is a data-mood attribute');
like($rendered, qr/data-outfit="doctor"/, 'the default outfit is the doctor');

# --- the layer contract ------------------------------------------------------
my @layers = (
	[ 'body',        'id="thejawn-body"' ],
	[ 'mouth rim',   'id="thejawn-mouth-rim"' ],
	[ 'eyes',        'id="thejawn-eyes"' ],
	[ 'outfit',      'id="thejawn-outfit"' ],
	[ 'accessories', 'id="thejawn-accessories"' ],
);
my %at;
for my $layer (@layers) {
	my $idx = index($rendered, $layer->[1]);
	ok($idx >= 0, "the rig has the $layer->[0] layer") or diag("missing $layer->[1]");
	$at{$layer->[0]} = $idx;
}
my $mask_start = index($rendered, '<mask');
my $mask_end   = index($rendered, '</mask>');
ok($mask_start >= 0 && $mask_end > $mask_start, 'the mouth is cut by an SVG mask');
my $mask_body = substr($rendered, $mask_start, $mask_end - $mask_start);
like($mask_body, qr/id="thejawn-mouth"/, 'the mouth counter lives in the mask');

ok($at{'body'} < $at{'mouth rim'}, 'the body paints before its mouth rim');
ok($at{'mouth rim'} < $at{'eyes'}, 'the mouth paints before the eyes');
ok($at{'eyes'} < $at{'outfit'}, 'the eyes paint before the outfit');
ok($at{'outfit'} < $at{'accessories'}, 'the outfit paints before accessories');
like($rendered, qr/id="thejawn-weather"/, 'the rig carries the weather wardrobe layer');
like($rendered, qr/id="thejawn-weather"[^>]*style="display:none"/, 'and it starts hidden');

# The cap brim stays inside the 200-wide canvas; the old ellipse ran to
# x 202.8 and was cut flat by the SVG box on the right.
like($rendered, qr/<ellipse cx="168" cy="52" rx="28" ry="9"/, 'the cap brim is drawn inside the canvas');
my ($cap_cx, $cap_rx) = $rendered =~ /<ellipse cx="([0-9.]+)" cy="52" rx="([0-9.]+)" ry="9"/;
ok(defined $cap_cx && defined $cap_rx && $cap_cx + $cap_rx + 1.25 <= 200,
	'the cap brim and its stroke stay within x 200');

# --- depth and the attentive pose -------------------------------------------
like($rendered, qr/id="thejawn-shade"/, 'the body carries a depth shade');
like($rendered, qr/id="thejawn-sheen"/, 'the body carries a highlight sheen');
like($rendered, qr/id="thejawn-ground"/, 'a soft ground shadow sits under him');
like($rendered, qr/id="thejawn-arms"[^>]*opacity="0"/, 'the arms start hidden for still surfaces');
like($rendered, qr/id="thejawn-arm-left"/, 'the rig has a left arm');
like($rendered, qr/id="thejawn-arm-right"/, 'the rig has a right arm');
like($rendered, qr/id="thejawn-sclera-left"/, 'the sclera is addressable for a narrowed look');

# --- theme tokens and no forbidden ones -------------------------------------
for my $token (qw(--thejawn-yellow --thejawn-ink --thejawn-white --accent --line)) {
	like($face, qr/\Q$token\E/, "the rig uses $token");
}
for my $pair ([ 'face', $face ], [ 'demo', $demo ], [ 'module', $js ]) {
	unlike($pair->[1], qr/var\(--text\)/, "the $pair->[0] never uses var(--text)");
}

# --- the JS module -----------------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

if ($have_node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var file = process.argv[2];
var sandbox = {};
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(file, 'utf8'), sandbox, { filename: file });
} catch (e) {
	console.log('the module did not evaluate: ' + e.message);
	process.exit(1);
}
var moods = ['calm', 'curious', 'pleased', 'tired', 'concerned', 'focused', 'playful', 'guarded', 'annoyed', 'perturbed', 'raging', 'dizzy']; 
var keys = ['mood', 'valence', 'arousal', 'openness', 'attention', 'posture', 'tilt',
	'blink', 'breath', 'bob', 'mouthAperture', 'mouthCurve', 'gaze', 'pupil',
	'colorTemperature', 'browRaise', 'lidDroop', 'arms', 'sway', 'armWave', 'mouthClose', 'wink',
	'browFurrow', 'eyeNarrow', 'act', 'actPhase', 'outfit', 'accessories'];
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function state(mood, t, opts) { return sandbox.thejawnFaceState(mood, t, opts); }

/* deterministic for a fixed t */
check(JSON.stringify(state('calm', 1.25)) === JSON.stringify(state('calm', 1.25)),
	'the calm state is not deterministic at a fixed t');
check(JSON.stringify(state('playful', 4.75)) === JSON.stringify(state('playful', 4.75)),
	'the playful state is not deterministic at a fixed t');

/* the transition rotation and the shuffle slot are pure and cyclic */
check(Array.isArray(sandbox.THEJAWN_FACE_TRANSITIONS) && sandbox.THEJAWN_FACE_TRANSITIONS.length === 7,
	'there are seven character transitions');
check(sandbox.THEJAWN_FACE_TRANSITIONS.indexOf('poof') >= 0
	&& sandbox.THEJAWN_FACE_TRANSITIONS.indexOf('door') >= 0
	&& sandbox.THEJAWN_FACE_TRANSITIONS.indexOf('shrink') >= 0
	&& sandbox.THEJAWN_FACE_TRANSITIONS.indexOf('features') >= 0
	&& sandbox.THEJAWN_FACE_TRANSITIONS.indexOf('transporter') >= 0,
	'a poof, a doorway, a shrink, staged features and a transporter are among them');
check(sandbox.thejawnFaceTransitionForSlot(0) === sandbox.THEJAWN_FACE_TRANSITIONS[0], 'slot zero picks the first transition');
check(sandbox.thejawnFaceTransitionForSlot(7) === sandbox.THEJAWN_FACE_TRANSITIONS[0], 'the transition rotation wraps after seven');
check(sandbox.thejawnFaceTransitionForSlot(-1) === sandbox.THEJAWN_FACE_TRANSITIONS[6], 'a negative slot wraps to the last transition');
check(sandbox.thejawnFaceShuffleSlot(0) === 0 && sandbox.thejawnFaceShuffleSlot(43199999) === 0
	&& sandbox.thejawnFaceShuffleSlot(43200000) === 1, 'shuffle slots are twelve hours of epoch time');
check(sandbox.thejawnFaceShuffleSlot(299999, 5) === 0 && sandbox.thejawnFaceShuffleSlot(300000, 5) === 1,
	'a five-minute cadence turns the slot every five minutes');

/* every preset is complete and in range */
moods.forEach(function (mood) {
	var p = state(mood, 2);
	keys.forEach(function (key) {
		check(Object.prototype.hasOwnProperty.call(p, key), mood + ' is missing ' + key);
	});
	check(p.gaze && typeof p.gaze.x === 'number' && typeof p.gaze.y === 'number',
		mood + ' has no numeric gaze target');
	check(Array.isArray(p.accessories), mood + ' accessories is not a list');
	check(p.mouthAperture >= 0 && p.mouthAperture <= 1, mood + ' aperture is out of range');
	check(p.mouthCurve >= -1 && p.mouthCurve <= 1, mood + ' curve is out of range');
	check(p.lidDroop >= 0 && p.lidDroop <= 1, mood + ' lid droop is out of range');
});

/* host-forced acts play even while attentive, and a looped act cycles */
var rage = state('calm', 0.25, { act: 'rage', actLoop: true, actSpeed: 1, attentive: true });
check(rage.act === 'rage', 'a forced rage act plays while attentive');
check(rage.arms >= 0.9, 'rage raises the arms');
check(rage.armWave !== 0, 'and waves them');
check(rage.mouthCurve <= -0.9, 'rage frowns');
var rageAgain = state('calm', 1.25, { act: 'rage', actLoop: true, actSpeed: 1, attentive: true });
check(Math.abs(rage.actPhase - rageAgain.actPhase) < 0.001, 'the looped act phase repeats each second');
var dizzy = state('calm', 0.25, { act: 'dizzy', actLoop: true, actSpeed: 1, attentive: true });
check(dizzy.act === 'dizzy' && dizzy.lidDroop >= 0.38, 'a dizzy act droops the lids');
var puke = state('calm', 0.25, { act: 'puke', actLoop: true, actSpeed: 1, attentive: true });
check(puke.act === 'puke' && puke.mouthAperture >= 0.9 && puke.colorTemperature < -0.3, 'a puke act opens the mouth and drains the colour');
check(state('perturbed', 2).mouthCurve < state('calm', 2).mouthCurve, 'perturbed is a mild frown');
check(state('raging', 2).arousal > state('annoyed', 2).arousal, 'raging is stronger than annoyed');

/* reduced motion: still, time-invariant, no blink or bob */
moods.forEach(function (mood) {
	var a = state(mood, 0.5, { reducedMotion: true });
	var b = state(mood, 37.25, { reducedMotion: true });
	check(JSON.stringify(a) === JSON.stringify(b), mood + ' still changes with t under reduced motion');
	check(a.blink === 0, mood + ' blinks under reduced motion');
	check(a.breath === 0, mood + ' breathes under reduced motion');
	check(a.bob === a.posture, mood + ' bobs under reduced motion');
});

/* the calm status: no breath, gaze drift or secondary motion; a short blink now
   and then; one quiet act every couple of minutes; the pointer gaze still
   reaches it; no forced performance */
var calmRest = state('calm', 0.5, { motion: 'calm' });
var calmLater = state('calm', 37.25, { motion: 'calm' });
function withoutBlink(s) { var c = JSON.parse(JSON.stringify(s)); c.blink = 0; return c; }
check(JSON.stringify(withoutBlink(calmRest)) === JSON.stringify(withoutBlink(calmLater)),
	'a calm resting face is still between its sparse blinks');
check(calmRest.breath === 0 && calmRest.bob === calmRest.posture,
	'calm has no breath or bob');
check(state('calm', 0, { motion: 'calm' }).blink === 0, 'calm does not blink the instant it is chosen');
var calmBlink = null;
for (var calmT = 0; calmT < 60; calmT += 0.05) {
	if (state('calm', calmT, { motion: 'calm' }).blink > 0.99) { calmBlink = calmT; break; }
}
check(calmBlink !== null, 'a calm face still blinks now and then');
var calmBlinkStart = calmBlink, calmBlinkEnd = calmBlink;
while (calmBlinkStart > 0 && state('calm', calmBlinkStart, { motion: 'calm' }).blink > 0) { calmBlinkStart -= 0.01; }
while (calmBlinkEnd < 60 && state('calm', calmBlinkEnd, { motion: 'calm' }).blink > 0) { calmBlinkEnd += 0.01; }
check(calmBlinkEnd - calmBlinkStart < 0.5,
	'the calm blink is a short flutter, not a long stare (' + (calmBlinkEnd - calmBlinkStart).toFixed(2) + 's)');
check(state('calm', 0.5, { motion: 'idle' }).blink === 0, 'idle does not blink');
check(sandbox.thejawnFaceRestInterval({ motion: 'calm', lastSeconds: 0.5, mood: 'calm' }) >= 900,
	'the calm poll rests a full second when no blink is due');
check(sandbox.thejawnFaceRestInterval({ motion: 'calm', lastSeconds: calmBlink, mood: 'calm' }) <= 200,
	'the calm poll wakes for a blink');
check(calmRest.reducedMotion === true && calmRest.seconds === 0,
	'calm holds the hat, tail and hair still');
check(calmRest.motion === 'calm', 'the state names the calm status');
check(state('calm', 61, { motion: 'calm' }).act !== '', 'calm plays its first quiet act a minute in');
check(state('calm', 130, { motion: 'calm' }).act === '', 'calm is quiet between its two-minute slots');
check(state('calm', 181, { motion: 'calm' }).act !== '', 'calm plays again a couple of minutes later');
check(state('calm', 61, { motion: 'calm' }).act !== 'dance', 'calm never dances');
check(state('calm', 1, { motion: 'calm', gaze: { x: 1, y: 1 } }).gaze.x > 0.9,
	'calm still follows the pointer');
check(state('calm', 1, { motion: 'idle', gaze: { x: 1, y: 1 } }).gaze.x < 0.2,
	'idle keeps the forward look');
check(state('calm', 1, { motion: 'calm', act: 'dance', actLoop: true }).act === '',
	'calm ignores a forced act');
var idleState = state('calm', 61, { motion: 'idle' });
check(idleState.act === '' && idleState.motion === 'idle', 'idle has no acts');
check(state('calm', 61, { motion: 'active' }).motion === 'active', 'active keeps the full repertoire');

/* the mouth morphs, and the curve reads as a smile or a frown */
var calm = state('calm', 0, { reducedMotion: true });
var playful = state('playful', 0, { reducedMotion: true });
check(sandbox.thejawnFaceMouthPath(96, 172, calm.mouthAperture, calm.mouthCurve)
	!== sandbox.thejawnFaceMouthPath(96, 172, playful.mouthAperture, playful.mouthCurve),
	'the mouth path does not change between presets');
function cornerY(d) {
	var m = /^M [-0-9.]+ ([-0-9.]+)/.exec(d);
	return m ? Number(m[1]) : NaN;
}
var smile = sandbox.thejawnFaceMouthPath(93, 170, 0.2, 0.8);
var frown = sandbox.thejawnFaceMouthPath(93, 170, 0.2, -0.8);
check(cornerY(smile) < 170, 'a positive curve lifts the mouth corners');
check(cornerY(frown) > 170, 'a negative curve drops the mouth corners (an actual frown)');
check(sandbox.thejawnFaceMouthPath(93, 170, 0.2, 0.3, 0)
	!== sandbox.thejawnFaceMouthPath(93, 170, 0.2, 0.3, 1),
	'the mouth can be shut between its corners');

/* the idle repertoire: every act appears, and attentiveness or reduced motion
   suspends it */
var seen = {};
var dozeClosed = false;
var mouthShut = false;
for (var ti = 0; ti < 220; ti += 0.25) {
	var ap = state('calm', ti);
	if (ap.act) { seen[ap.act] = true; }
	if (ap.act === 'doze' && ap.actPhase > 0.4 && ap.actPhase < 0.6 && ap.blink > 0.8) {
		dozeClosed = true;
	}
	if (!ap.act && ap.mouthClose > 0.8) { mouthShut = true; }
}
['look', 'stretch', 'yawn', 'wink', 'dance', 'doze'].forEach(function (name) {
	check(seen[name] === true, 'the idle schedule never plays ' + name);
});
check(seen.lay !== true, 'the lie-down act is gone');
check(dozeClosed, 'the doze act closes his eyes');
check(mouthShut, 'the resting mouth closes between acts');
check(sandbox.thejawnFaceMouthRest(8, 'calm') >= 0 && sandbox.thejawnFaceMouthRest(8, 'calm') <= 1,
	'the mouth rest stays in range');

/* the speaking mouth: a deterministic syllable flap tied to the clock */
check(typeof sandbox.thejawnFaceSpeakMouth === 'function', 'the speaking mouth helper exists');
var spell = [0, 0.07, 0.14, 0.21, 0.28, 0.35, 0.42].map(function (tt) {
	return sandbox.thejawnFaceSpeakMouth(tt);
});
var spellMin = Math.min.apply(null, spell), spellMax = Math.max.apply(null, spell);
check(spellMin >= 0 && spellMax <= 0.85, 'the speaking mouth stays in range');
check(spellMax - spellMin > 0.25, 'the speaking mouth opens and closes through a syllable');
check(sandbox.thejawnFaceSpeakMouth(0.21) === sandbox.thejawnFaceSpeakMouth(0.21),
	'the speaking mouth is deterministic at a fixed t');
var spoke = state('calm', 0.21, { speaking: true });
check(spoke.speaking === 1 && spoke.mouthClose === 0,
	'speaking opens the mouth and releases the resting close');
check(Math.abs(spoke.mouthAperture - sandbox.thejawnFaceSpeakMouth(0.21)) < 0.0001,
	'speaking aperture follows the syllable clock');
check(Math.abs(state('raging', 0.21, { speaking: true }).mouthAperture - spoke.mouthAperture) < 0.1,
	'a speaking mouth overrides the mood preset aperture');
check(state('calm', 0.21, { speaking: 0.5 }).mouthAperture !== spoke.mouthAperture,
	'a partial speaking amount blends toward the mood mouth');
check(state('calm', 0.2, { motion: 'calm', speaking: true }).mouthAperture
	!== state('calm', 0.35, { motion: 'calm', speaking: true }).mouthAperture,
	'a calm face still flaps while speaking');
check(JSON.stringify(state('calm', 0.5, { reducedMotion: true, speaking: true }))
	=== JSON.stringify(state('calm', 37.25, { reducedMotion: true, speaking: true })),
	'reduced motion holds one speaking pose instead of flapping');
check(sandbox.thejawnFaceBusy({ speaking: true, motion: 'calm' }) === true,
	'a speaking face keeps the animation loop awake');
check(sandbox.thejawnFaceRestInterval({ speaking: true, motion: 'calm' }) <= 100,
	'a speaking face wakes faster than the calm poll');
check(typeof sandbox.thejawnFaceSetSpeaking === 'function'
	&& typeof sandbox.thejawnFaceAnnounceSpeaking === 'function'
	&& typeof sandbox.thejawnFaceBroadcastSpeaking === 'function',
	'the speaking broadcast and per-face setter are exported');
check(state('calm', 9, { attentive: true }).act === '', 'a hovered face keeps still instead of acting');
check(state('calm', 9, { attentive: true }).mouthClose === 0, 'a hovered face keeps its mouth as it was');
check(state('calm', 9, { reducedMotion: true }).act === '', 'reduced motion suppresses the idle acts');

/* the floating companion passes idleBase: nothing acts until the screen has
   been quiet for 30 seconds, then the act clock starts from zero */
check(state('calm', 20, { idleBase: 0 }).act === '', 'acts wait for 30 seconds of screen idleness');
check(state('calm', 20, { idleBase: 0 }).mouthClose === 0, 'the resting mouth waits for the screen to be idle');
check(state('calm', 29, { idleBase: 0 }).act === '', 'twenty-nine quiet seconds is not enough');
check(state('calm', 40, { idleBase: 0 }).act !== '', 'an act begins once the screen has been idle past the threshold');
check(state('calm', 100, { idleBase: 90 }).act === '', 'a fresh input event re-anchors the idle clock');
check(state('calm', 100, { idleBase: 90 }).mouthClose === 0, 'a fresh input also keeps the mouth from resting');
check(state('calm', 40, { idleBase: 0, idlePaused: true }).act === '', 'a background window keeps the acts still');
check(state('calm', 40, { idleBase: 0, idlePaused: true }).mouthClose === 0, 'a background window keeps the mouth as it was');

/* the curious face opens its arms; the resting face keeps them down */
check(state('curious', 0, { reducedMotion: true }).arms > 0.5, 'curious raises the arms');
check(state('calm', 0, { reducedMotion: true }).arms === 0, 'calm keeps the arms down');
check(state('annoyed', 0, { reducedMotion: true }).browFurrow > 0.5, 'annoyed furrows the brows');
check(state('annoyed', 0, { reducedMotion: true }).mouthCurve < -0.5, 'annoyed frowns');

/* a mood change blends: halfway between calm and playful stays between them */
var blend = sandbox.thejawnFaceBlend(state('calm', 1, { reducedMotion: true }),
	state('playful', 1, { reducedMotion: true }), 0.5);
check(blend.mouthCurve > state('calm', 1, { reducedMotion: true }).mouthCurve
	&& blend.mouthCurve < state('playful', 1, { reducedMotion: true }).mouthCurve,
	'the blend lands the mouth between the two moods');
check(sandbox.thejawnFaceBlend(state('calm', 1, { reducedMotion: true }),
	state('playful', 1, { reducedMotion: true }), 1).mood === 'playful', 'the blend reaches the target mood');

/* the eyes return to the person slowly when the pointer has rested */
var follow = sandbox.thejawnFaceGazeStep(0.3, 0, false);
var back = sandbox.thejawnFaceGazeStep(0.3, 0, true);
check(back > follow && back < 0.3, 'returning the gaze is a visible glide, slower than following');
check(sandbox.thejawnFaceGazeStep(0, 1, false) === sandbox.THEJAWN_FACE_GAZE_FOLLOW,
	'following moves by the follow step');
check(sandbox.thejawnFaceGazeStep(0, 1, true) === sandbox.THEJAWN_FACE_GAZE_RETURN,
	'returning moves by the slower return step');

/* the idle loop is capped: 20 fps, every frame while busy */
check(sandbox.THEJAWN_FACE_IDLE_FPS === 20, 'the resting face has a 20 fps target');
check(sandbox.thejawnFaceFrameDue(0, -Infinity, false) === true, 'the first frame is always due');
check(sandbox.thejawnFaceFrameDue(16, 0, false) === false, 'an idle face skips the next display frame');
check(sandbox.thejawnFaceFrameDue(49, 0, false) === false, 'an idle face does not draw before its interval');
check(sandbox.thejawnFaceFrameDue(50, 0, false) === true, 'an idle face draws at its interval');
check(sandbox.thejawnFaceFrameDue(16, 0, true) === true, 'a busy face draws every display frame');

/* drive the real mount loop: idle draws come from timers, busy from rAF */
var painted = 0;
var simNow = 0;
sandbox.performance = { now: function () { return simNow; } };
var frameQueue = [];
sandbox.requestAnimationFrame = function (cb) { frameQueue.push(cb); return frameQueue.length; };
sandbox.cancelAnimationFrame = function () {};
var timerQueue = [];
var timerSeq = 1;
sandbox.setTimeout = function (fn, ms) {
	var id = timerSeq++;
	timerQueue.push({ id: id, at: simNow + (Number(ms) || 0), fn: fn });
	return id;
};
sandbox.clearTimeout = function (id) {
	timerQueue = timerQueue.filter(function (t) { return t.id !== id; });
};
sandbox.thejawnFaceApply = function () { painted++; return arguments[1]; };
var fakeSvg = {
	isConnected: true,
	setAttribute: function () {},
	getAttribute: function (key) { return key === 'data-mood' ? 'calm' : null; },
	querySelector: function () { return null; },
	querySelectorAll: function () { return []; },
	style: { setProperty: function () {} }
};
function pumpFrame(now) {
	simNow = now;
	var batch = frameQueue;
	frameQueue = [];
	for (var i = 0; i < batch.length; i++) { batch[i](now); }
}
function runTimersUntil(limit) {
	while (true) {
		var due = null;
		for (var i = 0; i < timerQueue.length; i++) {
			if (timerQueue[i].at <= limit && (!due || timerQueue[i].at < due.at)) { due = timerQueue[i]; }
		}
		if (!due) { break; }
		timerQueue = timerQueue.filter(function (t) { return t !== due; });
		simNow = due.at;
		due.fn();
	}
	simNow = limit;
}
var controller = sandbox.thejawnFaceMount(fakeSvg,
	{ mood: 'calm', reducedMotion: false, idleBase: 0 });
var step = 1000 / 60;
pumpFrame(0);
runTimersUntil(1000);
check(painted >= 19 && painted <= 22,
	'the resting loop draws about 20 times in a second (' + painted + ')');
check(timerQueue.length === 1,
	'the resting loop waits on a timer, not a 60 Hz frame');
var idlePainted = painted;
controller.opts.attentive = true;
runTimersUntil(1100);
check(frameQueue.length === 1,
	'an attentive face wakes the display frame loop');
for (var busyFrame = 1; busyFrame <= 60; busyFrame++) { pumpFrame(1200 + busyFrame * step); }
	check(painted - idlePainted >= 58,
		'an attentive face returns to the display rate (' + (painted - idlePainted) + ' frames)');

/* a reduced-motion face is painted once, but still re-picks at midnight */
controller.stop();
var stillPainted = painted;
var stillDay = 100;
sandbox.thejawnFaceDayIndex = function () { return stillDay; };
var stillSvg = {
	isConnected: true,
	setAttribute: function () {},
	getAttribute: function (key) { return key === 'data-mood' ? 'calm' : null; },
	querySelector: function () { return null; },
	querySelectorAll: function () { return []; },
	style: { setProperty: function () {} }
};
sandbox.thejawnFaceMount(stillSvg, { mood: 'calm', reducedMotion: true, daily: true, outfit: 'plain' });
check(painted === stillPainted + 1, 'a reduced-motion mount paints once');
stillDay = 101;
runTimersUntil(24 * 60 * 60 * 1000);
check(painted >= stillPainted + 2, 'a reduced-motion face re-picks at the day rollover');

/* a calm mount paints once, rests on its sparse timer, blinks now and then, and
   wakes for its quiet two-minute act */
var calmPainted = painted;
var calmBase = simNow;
frameQueue = [];
var calmSvg = {
	isConnected: true,
	setAttribute: function () {},
	getAttribute: function (key) { return key === 'data-mood' ? 'calm' : null; },
	querySelector: function () { return null; },
	querySelectorAll: function () { return []; },
	style: { setProperty: function () {} }
};
var calmController = sandbox.thejawnFaceMount(calmSvg, { mood: 'calm', motion: 'calm', daily: false });
pumpFrame(calmBase);
check(painted === calmPainted + 1, 'a calm mount paints its resting face once');
check(calmController.motion === 'calm', 'the calm mount keeps its status');
runTimersUntil(calmBase + 5000);
check(painted <= calmPainted + 7, 'calm rests on a one-second timer');
runTimersUntil(calmBase + 62000);
check(calmController.lastAct !== '', 'a calm face still plays its quiet act');
runTimersUntil(calmBase + 70000);
for (var settleFrame = 0; settleFrame < 3; settleFrame++) { pumpFrame(calmBase + 70000 + settleFrame); }
check(calmController.lastAct === '', 'the quiet act has ended');
/* a pointer aim wakes the one-second calm poll and follows at the idle rate */
var calmGazePainted = painted;
calmController.opts.gaze = { x: 1, y: 0 };
calmController.wake();
runTimersUntil(calmBase + 70600);
check(painted - calmGazePainted >= 10,
	'a calm gaze wakes the face at the idle frame rate (' + (painted - calmGazePainted) + ' frames)');
check(calmController.gaze && Math.abs(calmController.gaze.x - 1) < 0.05,
	'the calm gaze eases toward the pointer');
calmController.stop();

/* the daily wardrobe and the accessory both follow the calendar day */
var outfitDay = 0;
sandbox.thejawnFaceDayIndex = function () { return outfitDay; };
var rigSvg = { getAttribute: function (key) {
	if (key === 'data-character') { return 'froggoli'; }
	if (key === 'data-outfits') { return 'overalls,plain,raincoat'; }
	if (key === 'data-accessories') { return 'leaf_pin'; }
	if (key === 'data-default-outfit') { return 'plain'; }
	return null;
} };
var a0 = sandbox.thejawnFaceOutfitFor(rigSvg); outfitDay = 1;
var a1 = sandbox.thejawnFaceOutfitFor(rigSvg); outfitDay = 2;
var a2 = sandbox.thejawnFaceOutfitFor(rigSvg);
check(a0 !== a1 && a1 !== a2 && a0 !== a2, 'three outfits rotate across three days');
check(sandbox.thejawnFaceAccessoriesFor(rigSvg, a0).join(',') === 'leaf_pin', 'a character wears its accessory');
var jawnOnly = { getAttribute: function () { return null; } };
sandbox.thejawnFaceDayIndex = function () { return 0; };
check(sandbox.thejawnFaceAccessoriesFor(jawnOnly, 'hoodie').length === 1, 'Jawn wears a daily accessory');
check(sandbox.thejawnFaceAccessoriesFor(jawnOnly, 'suit').join(',') === 'tie', 'the suit keeps its tie');
check(sandbox.THEJAWN_OUTFITS.length >= 13, 'Jawn has at least thirteen outfits');
check(sandbox.THEJAWN_OUTFITS.indexOf('hoodie') >= 0, 'the hoodie is in the wardrobe');

if (bad.length) {
	console.log(bad.join('\n'));
	process.exit(1);
}
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;

	my $out = `$node "$checker" "$js_path" 2>&1`;
	my $rc = $? >> 8;
	is($rc, 0, 'the module is valid, deterministic, complete and still under reduced motion')
		or diag($out);

	my ($syn, $syn_out) = do {
		my $o = `$node --check "$js_path" 2>&1`;
		($? >> 8, $o);
	};
	is($syn, 0, 'node --check parses the module') or diag($syn_out);
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($js, qr/function\s+thejawnFaceState\s*\(/, 'the module declares thejawnFaceState');
	like($js, qr/function\s+thejawnFaceApply\s*\(/, 'the module declares thejawnFaceApply');
	like($js, qr/THEJAWN_FACE_PRESETS/, 'the module carries the mood presets');
	like($js, qr/prefers-reduced-motion/, 'the module honors prefers-reduced-motion');
	like($js, qr/THEJAWN_FACE_CALM_ACT_SLOT/, 'the module carries the calm two-minute cadence');
	like($js, qr/THEJAWN_FACE_CALM_BLINK_LENGTH/, 'the module keeps a short blink in calm');
	like($js, qr/function\s+thejawnFaceMotionName\s*\(/, 'the module names the three motion modes');
	like($js, qr/THEJAWN_FACE_IDLE_FPS/, 'the module caps the resting frame rate');
	like($js, qr/requestAnimationFrame/, 'the module runs an idle frame loop');
	unlike($js, qr/\bMath\.random\b/, 'the module never uses Math.random');
}

# The module is dependency-free and declares its public surface.
like($js, qr/^function thejawnFaceState/m, 'thejawnFaceState is a top-level function');
like($js, qr/^function thejawnFaceApply/m, 'thejawnFaceApply is a top-level function');
like($js, qr/^function thejawnFaceMount/m, 'thejawnFaceMount is a top-level function');
like($js, qr/setVar\('--thejawn-valence'/, 'the apply path exposes CSS custom properties');
like($js, qr/^function thejawnFaceSet/m, 'an unchanged SVG attribute is not rewritten');
like($js, qr/^function thejawnFaceShow/m, 'a group already shown or hidden is not restyled');
like($js, qr/thejawnFaceSet\(rig, 'transform'/, 'the rig moves through the guarded writer');
like($js, qr/thejawnFaceShow\(outfits\[o\]/, 'and so do the outfit groups');
like($js, qr/gazeY \* 5/, 'the pupils travel five pixels vertically');
like($js, qr/eyeLidY \+= gazeY/, 'a downward gaze lowers the lids');
like($js, qr/lookDown \* 1\.6/, 'and dips the body a little');
unlike($js, qr/^\s*(?:import|export)\b/m, 'the module has no import/export dependency');

# --- the Health portrait -----------------------------------------------------
# The portrait lives on the Guide pill only: the duplicate at the top of Now is
# gone.
unlike($health, qr/id="health_thejawn"/, 'Now no longer carries the duplicate portrait');
like($health, qr/id="health_guide_face"/, 'the Guide pill carries the portrait');
like($health, qr/include 'persona\/face'/, 'Health includes the face partial for the Guide pill');
unlike($health_js, qr/function healthPersonaInit/, 'health.js no longer mounts a Now portrait');
unlike($health_js, qr/#health_thejawn\s+svg/, 'nothing mounts the removed portrait');

# --- the bundle / lazy maps --------------------------------------------------
# The face module is core since the desktop companion (t/777): he mounts the
# rig outside Health, so it cannot wait for the Health chunk. The Health
# chunk keeps only the Health app's own scripts.
like($core, qr{/js/manager/persona_face\.js}, 'the bundle list names the face module');
my ($health_apps) = $core =~ /health\s*=>\s*\[qw\(([^)]*)\)\]/;
ok(defined $health_apps, 'the Health app chunk is in the lazy map');
unlike($health_apps // '', qr{persona_face\.js}, 'the face module is core, not in the Health chunk');
unlike($core, qr/health\s*=>\s*\[qw\([^)]*persona_face\.js/, 'no lazy map claims the face module');
like($core, qr{/js/manager/thejawn_companion\.js}, 'the bundle list names the desktop companion');

# --- the daily wardrobe actually rolls over on a long-lived face ----------
like($js, qr/state\.dailyOutfit = !!opts\.daily \|\| !outfitGiven/,
	'a mount with no outfit, or one passed daily, keeps rotating by the day');
like($js, qr/today !== state\.outfitDay/, 'the draw loop re-picks the outfit when the calendar day changes');
like($js, qr/state\.opts\.outfit = thejawnFaceOutfitFor\(svg\)/, 'and the re-pick uses the same daily rotation as mount');
like($face, qr/data-outfit="hoodie"/, 'the wardrobe has a hoodie');
like($face, qr/data-outfit="hoodie"[^>]*clip-path="url\(#thejawn-body-clip\)"/, 'the hoodie is clipped to the J like the other torso outfits');
my $hoodie_group = ($face =~ /<g data-outfit="hoodie".*?<\/g>/s) ? $& : '';
is(scalar(() = $hoodie_group =~ /<path\b/g), 5, 'the hoodie is two panels, a collar, two drawstrings and a pocket');
like($face, qr/data-accessory="medal"/, 'Jawn has a medal accessory');
like($js, qr/^function thejawnFaceAccessoriesFor/m, 'the accessory helper is top-level');
like($js, qr/THEJAWN_DAILY_ACCESSORIES/, 'Jawn rotates an accessory a day');

# --- the torso garments cover the silhouette on both sides -------------------
# The clip can only trim a panel back to the J's edge when the panel was drawn
# past it. A panel whose outer edge stops inside the silhouette leaves a strip
# of bare J between the outline and the cloth, which reads as skin: the doctor
# coat's scrubs, the hoodie, then the suit and leather jacket all shipped that
# way. The outfit groups are static markup, so the check samples each garment's
# outer edge against the J's own polygon: it must run outside (or within the
# 3-unit body stroke, which covers the boundary anyway).
my $body_d = ($face =~ /id="thejawn-body-path"\s+d="([^"]+)"/) ? $1 : '';
ok(length $body_d, 'the rig declares the body path the clip is cut from');

my @j = ($body_d =~ /(-?[\d.]+)\s+(-?[\d.]+)/g);
my @jpoly;
push @jpoly, [ $j[$_], $j[ $_ + 1 ] ] for grep { $_ % 2 == 0 } 0 .. $#j;

sub _pt_seg_dist {
	my ($px, $py, $ax, $ay, $bx, $by) = @_;
	my ($dx, $dy) = ($bx - $ax, $by - $ay);
	my $len2 = $dx * $dx + $dy * $dy;
	my $t = $len2 ? (($px - $ax) * $dx + ($py - $ay) * $dy) / $len2 : 0;
	$t = 0 if $t < 0;
	$t = 1 if $t > 1;
	my ($qx, $qy) = ($ax + $t * $dx, $ay + $t * $dy);
	return sqrt(($px - $qx) ** 2 + ($py - $qy) ** 2);
}

sub _in_j {
	my ($px, $py) = @_;
	my $in = 0;
	for my $i (0 .. $#jpoly) {
		my ($x1, $y1) = @{ $jpoly[$i] };
		my ($x2, $y2) = @{ $jpoly[ ($i + 1) % @jpoly ] };
		next unless ($y1 > $py) != ($y2 > $py);
		my $x = $x1 + ($py - $y1) * ($x2 - $x1) / ($y2 - $y1);
		$in = !$in if $px < $x;
	}
	return $in;
}

sub _edge_dist {
	my ($px, $py) = @_;
	my $best = 1e9;
	for my $i (0 .. $#jpoly) {
		my ($ax, $ay) = @{ $jpoly[$i] };
		my ($bx, $by) = @{ $jpoly[ ($i + 1) % @jpoly ] };
		my $d = _pt_seg_dist($px, $py, $ax, $ay, $bx, $by);
		$best = $d if $d < $best;
	}
	return $best;
}

# The points a path actually passes through, in order - the endpoints of each
# command, never a Bezier control point (a control can sit outside the J while
# the drawn edge stays inside it, which is how a narrow panel hides).
sub _on_curve {
	my ($d) = @_;
	my @tok;
	while ($d =~ /([MLCZQ])|(-?\d+(?:\.\d+)?)/g) { push @tok, defined $1 ? $1 : $2 }
	my (@pts, $cmd);
	while (@tok) {
		my $t = shift @tok;
		if ($t =~ /^[MLCZQ]$/) { $cmd = $t; next }
		if ($cmd eq 'Z') { next }
		if ($cmd eq 'M' || $cmd eq 'L') {
			push @pts, [ $t, shift @tok ];
			$cmd = 'L';
			next;
		}
		if ($cmd eq 'C') {
			my @g = ($t, map { shift @tok } 1 .. 5);
			push @pts, [ $g[4], $g[5] ];
			next;
		}
		my @g = ($t, map { shift @tok } 1 .. 3);   # Q: control, then the end
		push @pts, [ $g[2], $g[3] ];
	}
	return @pts;
}

# Is the outermost on-curve point of a path (min or max x) outside the J?
sub _extreme_outside {
	my ($d, $which) = @_;
	my ($bx, $by);
	for my $pt (_on_curve($d)) {
		($bx, $by) = @$pt if !defined $bx || ($which eq 'min' ? $pt->[0] < $bx : $pt->[0] > $bx);
	}
	return 0 unless defined $bx;
	return _in_j($bx, $by) ? 0 : 1;
}

# The worst distance any sample on a garment's outer curve sits INSIDE the J,
# in viewBox units. The leading run after M, up to the first L, is the outer
# edge; the Ls after it are the shoulder, the lapel and the hem.
sub _panel_worst {
	my ($side, $outfit) = @_;
	$outfit ||= 'hoodie';
	my $group = ($face =~ /<g data-outfit="$outfit".*?<\/g>/s) ? $& : '';
	my @paths = ($group =~ /\bd="([^"]+)"/g);
	my $panel = ($side eq 'left') ? $paths[0] : ($paths[1] || '');
	return undef unless defined $panel;
	my ($mx, $my, $curves) =
		($panel =~ /\A\s*M\s*(-?[\d.]+)[ ,]+(-?[\d.]+)\s*((?:C\s*[-.\d ,]+)+)/);
	return undef unless defined $curves;

	my @n = ($curves =~ /(-?[\d.]+)/g);
	my ($px, $py) = ($mx, $my);
	my $worst = 0;
	while (@n >= 6) {
		my @c = splice(@n, 0, 6);
		for my $k (1 .. 30) {
			my $t = $k / 30;
			my $u = 1 - $t;
			my $x = $u**3 * $px + 3 * $u**2 * $t * $c[0] + 3 * $u * $t**2 * $c[2] + $t**3 * $c[4];
			my $y = $u**3 * $py + 3 * $u**2 * $t * $c[1] + 3 * $u * $t**2 * $c[3] + $t**3 * $c[5];
			next unless _in_j($x, $y);
			my $d = _edge_dist($x, $y);
			$worst = $d if $d > $worst;
		}
		($px, $py) = @c[ 4, 5 ];
	}
	return $worst;
}

for my $side (qw(left right)) {
	my $w = _panel_worst($side);
	ok(defined $w, "the hoodie has a $side panel with a curved outer edge") or next;
	cmp_ok($w, '<=', 1.5,
		"the $side hoodie panel runs past the J's edge, so no bare J shows beside it");
}

# The same invariant for the other clipped jackets. The sweater is the fit that
# was always liked, so it is the reference: it measures 1.8 units at its worst,
# under a pixel on screen, which is the tolerance the body's own stroke covers.
for my $pair ([ sweater => 'sweater' ], [ suit => 'suit' ], [ leather_jacket => 'leather jacket' ]) {
	for my $side (qw(left right)) {
		my $w = _panel_worst($side, $pair->[0]);
		ok(defined $w, "the $pair->[1] has a $side panel with a curved outer edge") or next;
		cmp_ok($w, '<=', ($pair->[0] eq 'sweater' ? 2.0 : 1.5),
			"the $pair->[1]'s $side panel runs past the J's edge, so no bare J shows beside it");
	}
}

# The weather coat is one shared drawing, so Jawn's rig nudges it left
# (data-weather-coat-nudge) to sit on his J, which is drawn left of the canvas
# centre every other character uses. Sample the parka's outer left edge with and
# without that nudge: the nudged edge must run past the J, and the shared edge
# without it must not, or the bare J shows beside the coat like the first cut of
# the hoodie did.
my $coat_nudge = ($face =~ /id="thejawn-weather"[^>]*data-weather-coat-nudge="(-?[\d.]+)"/)
	? 0 + $1 : undef;
ok(defined $coat_nudge && $coat_nudge < 0, "Jawn's weather layer nudges the shared coat left");
my $parka_d = ($js =~ /var parka = '<path d="([^"]+)"/) ? $1 : '';
ok(length $parka_d, 'the weather parka declares its outer path');
my ($lc1x, $lc1y, $lc2x, $lc2y, $lex, $ley) = $parka_d =~
	/L\s*42\s+234\s+C\s*(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)/;
ok(defined $ley, "the parka's left edge is the cubic that curves out from the hem");

sub _parka_left_worst {
	my ($nudge) = @_;
	return undef unless defined $lex;
	my ($px, $py) = (42, 234);
	my $worst = 0;
	for my $k (0 .. 40) {
		my $t = $k / 40;
		my $u = 1 - $t;
		my $x = $u**3 * $px + 3 * $u**2 * $t * $lc1x + 3 * $u * $t**2 * $lc2x + $t**3 * $lex + $nudge;
		my $y = $u**3 * $py + 3 * $u**2 * $t * $lc1y + 3 * $u * $t**2 * $lc2y + $t**3 * $ley;
		next unless _in_j($x, $y);
		my $d = _edge_dist($x, $y);
		$worst = $d if $d > $worst;
	}
	return $worst;
}

if (defined $coat_nudge) {
	my $nudged = _parka_left_worst($coat_nudge);
	ok(defined $nudged, 'the parka left edge can be sampled');
	cmp_ok($nudged, '<=', 1.5,
		"the nudged weather coat runs past the J's left edge, so no bare J shows beside it");
	my $shared = _parka_left_worst(0);
	cmp_ok($shared, '>', 1.5,
		'the shared coat without the nudge leaves a strip of bare J on Jawn');
}

# The jeans are a band and two legs, so their outer edges are straight corners
# rather than curves. Each piece's outermost point must still sit outside the J,
# or the clip has nothing to trim and a hip stays bare.
my $jeans = ($face =~ /<g data-outfit="jeans".*?<\/g>/s) ? $& : '';
my @jeans_paths = ($jeans =~ /\bd="([^"]+)"/g);
ok(@jeans_paths >= 3, 'the jeans are a waistband and two legs');
ok(_extreme_outside($jeans_paths[0], 'min'), "the jeans' left leg is drawn past the J's left edge");
ok(_extreme_outside($jeans_paths[1], 'max'), "the jeans' right leg is drawn past the J's right edge");
ok(_extreme_outside($jeans_paths[2], 'min') && _extreme_outside($jeans_paths[2], 'max'),
	'the jeans waistband wraps to both edges of the J');

done_testing();

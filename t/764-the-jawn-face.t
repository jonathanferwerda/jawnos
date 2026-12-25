# tests-for: templates/persona/face.html.ep templates/persona/face_semi_realistic.html.ep templates/persona/face_demo.html.ep public/js/manager/persona_face.js templates/apps/health.html.ep public/js/manager/health.js lib/JawnOS/Manager/Core1_tables_hooks.pm public/images/characters/jawn/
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
my $semi_face_path = "$root/templates/persona/face_semi_realistic.html.ep";
my $demo_path = "$root/templates/persona/face_demo.html.ep";
my $js_path   = "$root/public/js/manager/persona_face.js";
my $health_path = "$root/templates/apps/health.html.ep";
my $health_js_path = "$root/public/js/manager/health.js";
my $core_path = "$root/lib/JawnOS/Manager/Core1_tables_hooks.pm";

ok(-f $_, "the file exists: $_") for $face_path, $semi_face_path, $demo_path, $js_path;

my $face = read_file($face_path);
my $demo = read_file($demo_path);
my $js   = read_file($js_path);
my $health = read_file($health_path);
my $health_js = read_file($health_js_path);
my $guide = read_file("$root/templates/apps/intelligence/guide.html.ep");
my $guide_js = read_file("$root/public/js/manager/guide.js");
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

for my $pair ([ 'face', $face ], [ 'semi-face', read_file($semi_face_path) ], [ 'demo', $demo ]) {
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
like($rendered, qr/id="thejawn-body-path"/, 'the cartoon face is the vector body-path rig');
unlike($rendered, qr/data-style="raster"/, 'and carries no raster style mark');
# The painted-layer contract below is the semi-realistic raster face.
$face = read_file($semi_face_path);
$rendered = Mojo::Template->new(autoescape => 1)->render($face);

# --- the layer contract ------------------------------------------------------
# Jawn is a painted raster rig, like the cast: a base painting, painted outfit
# layers, accessory sprites, per-eye iris and lid layers and a mouth-open layer
# clipped to the animated lens. The vector body, mask, rim and arms are gone.
like($rendered, qr/data-style="raster"/, 'the rig carries the raster style');
my @layers = (
	[ 'base',        'id="thejawn-base"' ],
	[ 'outfit',      'id="thejawn-outfit"' ],
	[ 'accessories', 'id="thejawn-accessories"' ],
	[ 'mouth',       'id="thejawn-mouth-layer"' ],
	[ 'eyes',        'id="thejawn-eyes"' ],
	[ 'weather',     'id="thejawn-weather"' ],
);
my %at;
for my $layer (@layers) {
	my $idx = index($rendered, $layer->[1]);
	ok($idx >= 0, "the rig has the $layer->[0] layer") or diag("missing $layer->[1]");
	$at{$layer->[0]} = $idx;
}
like($rendered, qr{<image id="thejawn-base" href="/images/characters/jawn/base\.png"},
	'the base is the painted J');
like($rendered, qr/id="thejawn-mouth-teeth-clip"[^>]*>[\s\S]*?id="thejawn-mouth-fill-clip"[^>]*data-cx="69\.5"[^>]*data-cy="175\.5"[^>]*data-mouth-sx="0\.76"[^>]*data-mouth-sy="0\.60"/,
	'the mouth lens is cut at the loop hole anchors (the mouth is part of the loop)');
like($rendered, qr/id="thejawn-mouth-layer" clip-path="url\(#thejawn-mouth-teeth-clip\)"[^>]*>\s*<image href="\/images\/characters\/jawn\/mouth-open\.png" x="44\.67" y="155" width="50" height="40"/,
	'the open mouth is cropped to the bottom loop hole');
like($rendered, qr/id="thejawn-mouth-layer" clip-path="url\(#thejawn-mouth-teeth-clip\)"[\s\S]*?mouth-open\.png/,
	'the open-mouth layer is clipped to the lens');
like($rendered, qr/id="thejawn-pupil-left" data-gaze-range="1\.35 2\.05"/, 'the left eye carries its painted gaze range');
like($rendered, qr/id="thejawn-lid-left" data-lid-travel="13\.6"[^>]*lid-left\.png/, 'and its painted blink lid');
like($rendered, qr/id="thejawn-pupil-right" data-gaze-range="1\.55 2\.25"/, 'the right eye carries its painted gaze range');
like($rendered, qr/id="thejawn-lid-right" data-lid-travel="15\.0"[^>]*lid-right\.png/, 'and its painted blink lid');
unlike($rendered, qr/id="thejawn-(?:body|body-path|mouth-rim|mouth-fill|sclera-left|sclera-right|arms|arm-left|arm-right|face-detail)"/,
	'no vector body, mouth rim, sclera or arms are drawn under the painting');

ok($at{'base'} < $at{'outfit'}, 'the base paints before its outfits');
ok($at{'outfit'} < $at{'accessories'}, 'the outfits paint before the accessories');
ok($at{'accessories'} < $at{'mouth'}, 'the accessories sit under the mouth lens so they never cover it');
ok($at{'mouth'} < $at{'eyes'}, 'the mouth paints before the eyes');
ok($at{'eyes'} < $at{'weather'}, 'the weather wardrobe paints over the rig');
like($rendered, qr/id="thejawn-weather"[^>]*style="display:none"/, 'and it starts hidden');

# --- the painted layers exist ------------------------------------------------
my @outfits = qw(plain sweater doctor cap scarf suit jeans leather_jacket top_hat cowboy_hat ballcap toque hoodie);
for my $outfit (@outfits) {
	my $file = $outfit eq 'plain' ? 'base.png' : "$outfit.png";
	like($rendered, qr{<g data-outfit="\Q$outfit\E"(?: style="display:none")?>\s*<image href="/images/characters/jawn/\Q$file\E"\s+x="0" y="0" width="200" height="240"/>},
		"the $outfit group is one full painted layer");
	my $path = "$root/public/images/characters/jawn/$file";
	ok(-f $path && -s $path, "the painted $outfit layer exists");
}
like($rendered, qr/<g data-outfit="doctor">\s*<image /, 'the doctor renders visible as the static default');
my $hidden_outfits = () = $rendered =~ /<g data-outfit="[^"]+" style="display:none">/g;
is($hidden_outfits, scalar(@outfits) - 1, 'every other outfit starts hidden');
for my $file (qw(base.png iris-left.png iris-right.png lid-left.png lid-right.png mouth-open.png bowtie.png tie.png medal.png)) {
	my $path = "$root/public/images/characters/jawn/$file";
	ok(-f $path && -s $path, "the painted layer exists: $file");
}
for my $acc (qw(bowtie tie medal)) {
	like($rendered, qr/<g data-accessory="\Q$acc\E" style="display:none">\s*<image href="\/images\/characters\/jawn\/\Q$acc\E\.png"\s+x="[0-9.]+" y="[0-9.]+" width="[0-9.]+" height="[0-9.]+"\/>/,
		"the $acc accessory is a positioned painted sprite");
}
my $coat_nudge = ($face =~ /id="thejawn-weather"[^>]*data-weather-coat-nudge="(-?[\d.]+)"/) ? 0 + $1 : undef;
ok(defined $coat_nudge && $coat_nudge < 0, "Jawn's weather layer nudges the shared coat left");
like($face, qr/id="thejawn-weather"[\s\S]*?data-weather-shades-tx="7\.42" data-weather-shades-ty="-22" data-weather-shades-sx="0\.75"/,
	"his weather layer moves the hot-weather shades onto his smaller, closer eyes");
like($js, qr/function thejawnWeatherMarkup\(kind, accent, ink, white, nudge, shades\)/,
	'the shared weather markup takes the optional shade placement');
like($js, qr/data-weather-shades-tx/, 'the weather paint step reads the shade placement');

# --- theme tokens and no forbidden ones -------------------------------------
for my $token (qw(--thejawn-yellow --thejawn-body --thejawn-skin --thejawn-ink --thejawn-white --accent)) {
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
check(sandbox.thejawnFaceTransitionForChoice('none', 2) === 'none', 'None swaps with no theatre');
check(sandbox.thejawnFaceTransitionForChoice('door', 2) === 'door', 'a named transition plays every time');
check(sandbox.thejawnFaceTransitionForChoice('shuffle', 8) === sandbox.THEJAWN_FACE_TRANSITIONS[1], 'Shuffle rotates by slot');
check(typeof sandbox.thejawnFaceRelocate === 'function', 'a relocation transition entry point exists');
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

/* pointer gaze: a mounted face looks toward the pointer and eases back on rest */
var faceRect = { left: 300, top: 200, width: 72, height: 86 };
var lookRight = sandbox.thejawnFacePointerGaze(faceRect, 900, 243, 1000, 800);
check(lookRight.x > 0.9 && Math.abs(lookRight.y) < 0.05, 'a pointer to the right turns the eyes right');
var lookLeft = sandbox.thejawnFacePointerGaze(faceRect, 100, 243, 1000, 800);
check(lookLeft.x < -0.9 && Math.abs(lookLeft.y) < 0.05, 'a pointer to the left turns the eyes left');
var lookUp = sandbox.thejawnFacePointerGaze(faceRect, 336, 80, 1000, 800);
check(lookUp.y < -0.9 && Math.abs(lookUp.x) < 0.05, 'a pointer above looks up');
var lookDown = sandbox.thejawnFacePointerGaze(faceRect, 336, 500, 1000, 800);
check(lookDown.y > 0.9, 'a pointer below looks down');
var lookCentre = sandbox.thejawnFacePointerGaze(faceRect, 336, 243, 1000, 800);
check(Math.abs(lookCentre.x) < 0.001 && Math.abs(lookCentre.y) < 0.001, 'a pointer at the face centre looks straight ahead');
var woke = 0;
var gazeSvg = { __thejawnFace: { opts: {}, motion: 'active', wake: function () { woke++; } },
	getBoundingClientRect: function () { return faceRect; } };
check(sandbox.thejawnFaceAimGaze(gazeSvg, 900, 243, 1000, 800) === true, 'a mounted face takes the pointer aim');
check(gazeSvg.__thejawnFace.opts.gaze.x > 0.9 && woke === 1, 'the first aim stores the gaze and wakes the loop');
check(sandbox.thejawnFaceAimGaze(gazeSvg, 800, 243, 1000, 800) === true && woke === 1,
	'a later aim is stored without waking a running loop');
check(sandbox.thejawnFaceRelaxGaze(gazeSvg) === true, 'a rest pointer relaxes the gaze');
check(gazeSvg.__thejawnFace.opts.gaze.x === 0 && gazeSvg.__thejawnFace.opts.gaze.y === 0 && woke === 2,
	'the eyes glide back to centre and wake the loop');
check(sandbox.thejawnFaceRelaxGaze(gazeSvg) === false && woke === 2, 'a centred gaze is left alone');
var idleSvg = { __thejawnFace: { opts: {}, motion: 'idle', wake: function () { woke++; } },
	getBoundingClientRect: function () { return faceRect; } };
check(sandbox.thejawnFaceAimGaze(idleSvg, 900, 243, 1000, 800) === false && !idleSvg.__thejawnFace.opts.gaze,
	'an idle (or reduced-motion) face keeps its rest gaze');
var hiddenSvg = { __thejawnFace: { opts: {}, motion: 'active', wake: function () {} },
	getBoundingClientRect: function () { return { left: 0, top: 0, width: 0, height: 0 }; } };
check(sandbox.thejawnFaceAimGaze(hiddenSvg, 900, 243, 1000, 800) === false, 'a hidden face is not aimed');

/* the weather fit: a fitted hat brim stays above the eyes and the coat
   centres under the mouth, for a high-eyed semi-realistic rig (eyes y58)
   and for Jawn (mouth x69.5, coat nudged -8), not at the shared x100 */
function fittedTransforms(markup) {
	var out = [], m = /<g transform="translate\((-?[\d.]+) (-?[\d.]+)\) scale\((-?[\d.]+) (-?[\d.]+)\)"/g, hit;
	while ((hit = m.exec(markup))) { out.push({ tx: +hit[1], ty: +hit[2], sx: +hit[3], sy: +hit[4] }); }
	return out;
}
var semiFit = { eyeMidX: 102.5, eyeMidY: 57.9, eyeTop: 55.5, eyeSpan: 18.9,
	mouthCx: 104, mouthCy: 83.17, figL: 45.3, figT: 5.3, figW: 120.3, figH: 234.7 };
var semiCold = sandbox.thejawnWeatherMarkup('cold', '#2a7fa0', '#141414', '#ffffff', 0, { fit: semiFit });
var semiT = fittedTransforms(semiCold);
check(semiT.length === 2, 'a fitted cold rig wraps its hat and coat');
check(Math.abs((semiT[0].tx + 100 * semiT[0].sx) - semiFit.eyeMidX) < 0.5
	&& (semiT[0].ty + 92 * semiT[0].sy) <= semiFit.eyeTop - 2,
	'the fitted beanie brim sits on the head, above the semi-realistic eyes');
check(Math.abs((semiT[1].tx + 100 * semiT[1].sx) - 104) < 1
	&& (140 * semiT[1].sx) < 110
	&& (semiT[1].ty + 152 * semiT[1].sy) > 130,
	'the fitted coat centres under the mouth at the figure width, not the shared 140 at x100');
var jawnFit = { eyeMidX: 82.42, eyeMidY: 82.5, eyeTop: 75, eyeSpan: 22.5,
	mouthCx: 69.5, mouthCy: 175.5, figL: 11, figT: 4, figW: 184.3, figH: 231 };
var jawnCold = sandbox.thejawnWeatherMarkup('cold', '#2a7fa0', '#141414', '#ffffff', -8, { fit: jawnFit });
var jawnT = fittedTransforms(jawnCold);
check(jawnT.length === 2 && Math.abs((jawnT[1].tx + 100 * jawnT[1].sx) - 68) < 1,
	"Jawn's fitted coat centres under his mouth (x69.5, nudged -8), not at x92");
check((jawnT[0].ty + 92 * jawnT[0].sy) <= jawnFit.eyeTop - 2,
	"Jawn's fitted beanie brim stays above his eyes");
var legacyCold = sandbox.thejawnWeatherMarkup('cold', '#2a7fa0', '#141414', '#ffffff', -8);
check(legacyCold.indexOf('translate(-8 0)') >= 0 && legacyCold.indexOf('data-weather-piece="cold"') >= 0,
	'a call without a fit keeps the shared coat nudge as drawn');
/* very wide-set eyes (Froggoli, span 68) cannot take one uniform shade
   transform: each lens is centred on its own eye instead */
var frogFit = { eyeMidX: 89.67, eyeMidY: 41.9, eyeTop: 27.8, eyeSpan: 68.33,
	eyeL: { x: 55.5, y: 41.33, rx: 10, ry: 13.33 }, eyeR: { x: 123.83, y: 42.5, rx: 13.83, ry: 14.67 },
	mouthCx: 91, mouthCy: 72.67, figL: 32, figT: 28, figW: 145, figH: 200 };
var frogHot = sandbox.thejawnWeatherMarkup('hot', '#2a7fa0', '#141414', '#ffffff', 0, { fit: frogFit });
var frogT = fittedTransforms(frogHot);
check(frogT.length === 3
	&& Math.abs((frogT[1].tx + 85 * frogT[1].sx) - 55.5) < 0.5
	&& Math.abs((frogT[2].tx + 115 * frogT[2].sx) - 123.83) < 0.5,
	'a wide-set rig gets a shade lens centred on each of its eyes');
check((frogT[0].ty + 84 * frogT[0].sy) <= frogFit.figT + 6 && (frogT[0].ty + 84 * frogT[0].sy) >= frogFit.eyeTop,
	'its sun-hat brim sits on its head (below the silhouette top), not floating above protruding eyes');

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
like($js, qr/gazeY \* gazeRangeY/, 'the live SVG pupils travel the raster gaze range, not the vector five units');
like($js, qr/rasterLid\s*\?\s*\(-lidTravel/, 'and raster lids slide by their own data-lid-travel');
like($js, qr/eyeLidY \+= gazeY/, 'a downward gaze lowers the lids');
like($js, qr/lookDown \* 1\.6/, 'and dips the body a little');
like($js, qr/^function thejawnFacePointerGaze/m, 'the pointer gaze helper is top-level');
like($js, qr/^function thejawnFaceAimGaze/m, 'a host can aim a face at its pointer');
like($js, qr/^function thejawnFaceRelaxGaze/m, 'and let it rest again');
unlike($js, qr/^\s*(?:import|export)\b/m, 'the module has no import/export dependency');

# --- the Health portrait -----------------------------------------------------
# The portrait lives on the Guide pill only: the duplicate at the top of Now is
# gone.
unlike($health, qr/id="health_thejawn"/, 'Now no longer carries the duplicate portrait');
like($guide, qr/id="health_guide_face"/, 'the Guide pill carries the portrait');
like($guide, qr/include 'persona\/face'/, 'the Guide pill includes the face partial');
unlike($health_js, qr/function healthPersonaInit/, 'health.js no longer mounts a Now portrait');
unlike($health_js, qr/#health_thejawn\s+svg/, 'nothing mounts the removed portrait');
like($guide_js, qr/\$\(document\)\.on\('pointermove',[\s\S]{0,400}?guideGazeApply/, 'the Guide faces follow the pointer');
like($guide_js, qr/#health_guide_face svg, #health_guide_room_face svg/, 'both Guide faces are aimed, the pill portrait and the stage face');
like($guide_js, qr/thejawnFaceAimGaze\(faces\[i\]/, 'through the engine pointer-gaze helper');
like($guide_js, qr/thejawnFaceRelaxGaze\(faces\[i\]/, 'and rest back to centre when the pointer stops');
like($guide_js, qr/guideGazeIdleMs = 2500/, 'after the companion\'s 2.5 second rest');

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
like($face, qr/data-outfit="hoodie"[^>]*>\s*<image href="\/images\/characters\/jawn\/hoodie\.png"/, 'the hoodie is a painted full-body layer');
like($face, qr/data-accessory="medal"/, 'Jawn has a medal accessory');
like($js, qr/^function thejawnFaceAccessoriesFor/m, 'the accessory helper is top-level');
like($js, qr/THEJAWN_DAILY_ACCESSORIES/, 'Jawn rotates an accessory a day');

# --- the long top lobe on every painted layer --------------------------------
# The House J is the looped J of the logo (jbuttons/logo1.png, logo2.png, the
# cartoon reference): a long rounded top lobe sweeping far out to the right, a
# short right arm lobe at eye level, and a closed bottom loop whose oval hole is
# his mouth. Every painted layer must reach past x=570 in the 600x720 canvas
# (the old compact lobe stopped near x=469, the earlier long-lobe pass at
# x=552; the looped J reaches x=582..587).
my $magick = '';
foreach my $dir (split /:/, ($ENV{'PATH'} || '')) {
	next unless length $dir;
	if (-x "$dir/magick") { $magick = "$dir/magick"; last; }
	if (-x "$dir/convert") { $magick = "$dir/convert"; last; }
}
SKIP: {
	skip 'ImageMagick is not installed', 13 unless length $magick;
	my @lobe = qw(base sweater doctor cap scarf suit jeans leather_jacket top_hat ballcap toque cowboy_hat hoodie);
	for my $name (@lobe) {
		my $file = $name eq 'base' ? 'base.png' : "$name.png";
		my $geom = `"$magick" "$root/public/images/characters/jawn/$file" -alpha extract -crop 600x300+0+0 +repage -threshold 50% -format %@ info: 2>/dev/null`;
		my ($w, $x) = ($geom =~ /^(\d+)x\d+\+(\d+)\+(\d+)/);
		my $right = (defined $w && defined $x) ? $w + $x : 0;
		cmp_ok($right, '>=', 570, "the $name painted layer keeps the long top lobe reaching right (x=$right)");
	}
}

done_testing();

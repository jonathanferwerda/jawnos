# tests-for: public/js/music.js templates/apps/music/audio.html.ep public/css/music.css
# covers:    The redesigned Music video pedalboard: crop, scale and rotate as
#            geometry (rotate is a quarter-turn 0..3 select, so 90 degrees is
#            one turn and never a degree value reduced mod 4); the single-source
#            colour pedals green screen (chroma_key with a fill colour),
#            cartoonify (cartoon), brightness, contrast and the tint pedals
#            black & white (grayscale), sepia and colourize; the Studio timeline
#            ops (freeze/crossfade/wipe) are gone because one live stream cannot
#            express them; and the enhancement presets build a real remaster
#            chain (color_balance/contrast/saturation/sharpen/grain/vignette).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root  = "$FindBin::Bin/..";
my $js    = read_file("$root/public/js/music.js");
my $audio = read_file("$root/templates/apps/music/audio.html.ep");
my $css   = read_file("$root/public/css/music.css");

# --- the rack's op set ------------------------------------------------------
like($js, qr/var music_video_fx_names = \['crop', 'scale', 'rotate', 'greenscreen', 'cartoon', 'brightness', 'contrast', 'blackwhite', 'sepia', 'colourize',[\s\S]*?'trails'\];/,
	'the rack keeps crop/scale/rotate and the colour pedals, then adds the full new catalogue ending with trails');
for my $name (qw(lift_gamma_gain duotone lut bloom lens_distortion chromatic_aberration gaussian_blur kawase_blur motion_blur zoom_blur unsharp film_grain glitch crt pixelate halftone transform perspective shape_mask trails)) {
	like($js, qr/'\Q$name\E'/, "the rack names the $name pedal");
}
unlike($js, qr/var music_video_fx_names = \[[^\]]*'(?:freeze|crossfade|wipe)'/,
	'the timeline ops are gone from the Music rack');
unlike($js, qr/\{ name: '(?:freeze|crossfade|wipe)'/, 'no timeline insert is ever emitted');

# --- rotate is quarter turns, clamped not reduced ---------------------------
like($js, qr/turns: \[0, 3\]/, 'rotate clamps to quarter turns 0..3');
unlike($js, qr/\(parseInt\(src\[k\], 10\) \|\| 0\) % 4/, 'a value is not reduced mod 4 (90 was becoming 180)');
like($audio, qr/<select id="music_video_fx_rotate_turns"[^>]*>/, 'rotate is a select');
like($audio, qr/<option value="1">/, 'with a 90-degree option (turns value 1)');
like($audio, qr/<option value="3">/, 'and a 270-degree option (turns value 3)');

# --- geometry ---------------------------------------------------------------
like($js, qr/name: 'crop', controls: \{ x: v\.crop\.x/, 'crop is geometry');
like($js, qr/name: 'scale', controls: \{ width: v\.scale\.width/, 'scale is geometry');
like($js, qr/name: 'rotate', controls: \{ turns: v\.rotate\.turns \}/, 'rotate is geometry');

# --- colour pedals ----------------------------------------------------------
like($js, qr/name: 'chroma_key', bypass: 0, controls: \{/, 'green screen is a chroma_key insert');
like($js, qr/hue: \(v\.greenscreen\.key === 'blue'\) \? 240 : 120/, 'the key hue follows green/blue');
like($js, qr/fill_r: fill\[0\], fill_g: fill\[1\], fill_b: fill\[2\]/, 'the keyed pixels take the fill colour');
like($js, qr/function musicVideoFxHex\(hex, fallback\)/, 'a #rrggbb fill is parsed');
like($js, qr/name: 'cartoon', bypass: 0, controls: \{ levels: v\.cartoon\.levels, edge: v\.cartoon\.edge, threshold: v\.cartoon\.threshold \}/,
	'cartoonify passes its three controls');
like($js, qr/name: 'brightness', bypass: 0, controls: \{ level: v\.brightness\.level \}/,
	'the brightness pedal');
like($js, qr/controls: \{ amount: v\.contrast\.amount, pivot: 128 \}/, 'the contrast pedal');

# --- the drawer markup for the new controls ---------------------------------
like($audio, qr/id="music_video_fx_greenscreen_enabled"/, 'the drawer has the green-screen toggle');
like($audio, qr/id="music_video_fx_greenscreen_key"/, 'and its key selector');
like($audio, qr/id="music_video_fx_greenscreen_fill"/, 'and a fill colour input');
like($audio, qr/type="color" id="music_video_fx_greenscreen_fill"/, 'the fill is a colour picker');
like($audio, qr/id="music_video_fx_cartoon_enabled"/, 'the drawer has the cartoonify toggle');
like($audio, qr/id="music_video_fx_cartoon_levels"/, 'and its levels/edge/threshold controls');
like($audio, qr/id="music_video_fx_brightness_level"[^>]*min="-255"[^>]*max="255"/, 'brightness spans -255..255');
like($audio, qr/id="music_video_fx_contrast_amount"[^>]*min="-100"[^>]*max="100"/, 'contrast spans -100..100');
unlike($audio, qr/id="music_video_fx_(?:freeze|crossfade|wipe)_/, 'no timeline controls remain');

# --- numeric ranges are applied ---------------------------------------------
like($js, qr/levels: \[2, 64\]/, 'cartoon levels clamp');
like($js, qr/threshold: \[0, 255\]/, 'edge threshold clamps');
like($js, qr/level: \[-255, 255\]/, 'brightness clamps to -255..255');
like($js, qr/amount: \[-100, 100\]/, 'contrast clamps to -100..100');
like($js, qr/var range = music_video_fx_ranges\[name \+ '\.' \+ k\] \|\| music_video_fx_ranges\[k\] \|\| \[0, 16384\];/, 'the numeric clamp reads the per-pedal range map before the plain key');

# --- the tint pedals: black & white, sepia, colourize -----------------------
like($js, qr/blackwhite: \{\},\n\tsepia: \{ mix: 100 \},\n\tcolourize: \{ strength: 70 \}/,
	'black & white is a bare toggle; sepia defaults to full mix; colourize to 70');
like($js, qr/mix: \[0, 100\], strength: \[0, 100\]/, 'sepia mix and colourize strength clamp to 0..100');

# Black & white emits the engine's existing grayscale (not a new effect); sepia
# and colourize carry their own controls. They sit after Brightness/Contrast and
# before geometry, so a grey picture can then be sepia'd or colourized.
like($js, qr/if \(e\.blackwhite\) \{ inserts\.push\(\{ name: 'grayscale', bypass: 0, controls: \{\} \}\); \}/,
	'black & white maps to the engine grayscale insert');
like($js, qr/if \(e\.sepia\) \{ inserts\.push\(\{ name: 'sepia', bypass: 0, controls: \{ mix: v\.sepia\.mix \} \}\); \}/,
	'sepia carries its mix');
like($js, qr/if \(e\.colourize\) \{ inserts\.push\(\{ name: 'colourize', bypass: 0, controls: \{ strength: v\.colourize\.strength \} \}\); \}/,
	'colourize carries its strength');
like($js, qr/if \(e\.contrast\) \{[^\n]*\}[\s\S]*?if \(e\.blackwhite\)[\s\S]*?if \(e\.sepia\)[\s\S]*?if \(e\.colourize\)[\s\S]*?var geometry = \[\];/,
	'grayscale, sepia, colourize come after contrast and before geometry, in that order');

# --- the drawer cards for the three tint pedals ----------------------------
like($audio, qr/id="music_video_fx_blackwhite_enabled" data-fx-op="blackwhite"/, 'the drawer has the black & white toggle');
like($audio, qr/data-fx-pedal="blackwhite">[\s\S]*?<div class="video_fx_pedal_fields"><\/div>/, 'black & white has no fields');
like($audio, qr/id="music_video_fx_sepia_enabled" data-fx-op="sepia"/, 'the drawer has the sepia toggle');
like($audio, qr/id="music_video_fx_sepia_mix"[^>]*min="0"[^>]*max="100"[^>]*value="100"/, 'sepia mix spans 0..100 at 100');
like($audio, qr/id="music_video_fx_colourize_enabled" data-fx-op="colourize"/, 'the drawer has the colourize toggle');
like($audio, qr/id="music_video_fx_colourize_strength"[^>]*min="0"[^>]*max="100"[^>]*value="70"/, 'colourize strength spans 0..100 at 70');

# --- the enhancement is a remaster chain per preset -------------------------
like($js, qr/function musicVideoEnhanceInserts\(\)/, 'the remaster chain is built');
like($js, qr/if \(p === 'clean'\) \{ cb\(-4, 2, 6\); contrast\(6\); sat\(4\); sharp\(sharpen \|\| 18\); \}/,
	'Clean: gentle tone, contrast, colour, sharpen');
like($js, qr/else if \(p === 'hd'\) \{ cb\(-8, 3, 10\); contrast\(10\); sat\(8\); sharp\(sharpen \|\| 32\); grain\(2\); \}/,
	'HD: stronger tone and detail, a little grain');
like($js, qr/else if \(p === 'cinema'\) \{ cb\(-12, 4, 14\); contrast\(14\); sat\(10\); sharp\(sharpen \|\| 24\); grain\(5\); vig\(12, 60\); \}/,
	'Cinema: filmic blacks, grain and vignette');
like($js, qr/var factor = \(p === 'cinema'\) \? 0\.4 : \(p === 'hd' \? 0\.7 : 0\.6\);/, 'each preset weighted for sharpness');

# --- a control change applies the rack --------------------------------------
like($js, qr/\$\(document\)\.on\('change', '#music_video_fx \[data-fx-op\]'[\s\S]*?musicVideoEngineReplan\(\);/,
	'a pedal change re-plans the engine');

# --- the new pedals: plan order, controls and the dynamically built cards ---
like($js, qr/function musicVideoFxNewSpec\(\)/, 'one spec names the new pedals');
like($js, qr/function musicVideoFxBuildNew\(\)/, 'the new cards are built into the existing rack');
like($js, qr/musicVideoFxBuildNew\(\);/, 'paint builds the new cards before reading their values');
like($js, qr/name: 'lift_gamma_gain', bypass: 0, controls: \{\s*lift: v\.lift_gamma_gain\.lift/, 'lift/gamma/gain is a wire insert');
like($js, qr/name: 'duotone', bypass: 0, controls: \{\s*shadow_r: ds\[0\]/, 'duotone expands its shadow colour');
like($js, qr/name: 'lut', bypass: 0, controls: \{ preset: v\.lut\.preset, amount: v\.lut\.amount \}/, 'the LUT pedal emits preset and amount');
like($js, qr/if \(v\.lut\.file\) \{ lut\.file = v\.lut\.file; \}/, 'a named .cube/.3dl file rides the insert');
like($js, qr/name: 'bloom', bypass: 0, controls: \{\s*threshold: v\.bloom\.threshold/, 'bloom emits its four controls');
for my $name (qw(lens_distortion chromatic_aberration gaussian_blur kawase_blur motion_blur zoom_blur unsharp film_grain glitch crt pixelate halftone transform perspective shape_mask trails)) {
	like($js, qr/name: '\Q$name\E', bypass: 0, controls:/, "the $name pedal emits a wire insert");
}
like($js, qr/name: 'shape_mask', bypass: 0, controls: \{\s*shape: v\.shape_mask\.shape/, 'shape_mask passes its shape and rectangle');
like($js, qr/name: 'perspective', bypass: 0, controls: \{\s*tl_x: v\.perspective\.tl_x/, 'perspective passes its eight corners');
like($js, qr/anchor_x: v\.transform\.anchor_x/, 'the transform passes its anchor');
like($js, qr/'transform\.anchor_x': \[0, 100\]/, 'the transform anchor is a percentage');
like($js, qr/name: 'trails', bypass: 0, controls: \{\s*count: v\.trails\.count/, 'trails passes count/decay/mix');
like($js, qr/'transform\.x': \[-100, 100\]/, 'transform x has its own negative range, not crop x');
like($js, qr/'shape_mask\.width': \[1, 100\]/, 'the mask width is a percentage');
like($js, qr/else if \(k == 'file'\)/, 'the clamp keeps the LUT path as a string');

# The engine contract: every insert name is one the Rust plan builds.
my $rust = read_file("$root/engine/crates/jawn-video-core/src/plan.rs");
for my $name (qw(lift_gamma_gain duotone lut bloom lens_distortion chromatic_aberration gaussian_blur kawase_blur motion_blur zoom_blur unsharp film_grain glitch crt pixelate halftone transform perspective shape_mask trails)) {
	like($rust, qr/"\Q$name\E"/, "the engine plan knows the $name wire name");
}

# --- every new pedal keeps the shared stomp-box presentation -----------------
like($js, qr/'video_fx_pedal'/, 'a new card is the shared pedal case');
like($js, qr/'video_fx_pedal_head'/, 'a new card has a head');
like($js, qr/'video_fx_pedal_led'/, 'a new card has an LED');
like($js, qr/'video_fx_pedal_fields'/, 'a new card puts its inputs in the fields row');
like($js, qr/'video_fx_pedal_foot video_fx_pedal_stomp'/, 'a new card draws the foot as a stomp button');

# --- the picture and sound stay on one clock --------------------------------
like($js, qr/function musicVideoEngineReplan\(\)[\s\S]*?musicVideoMseControl\('replan'/, 'a live pedal change replans in place, never restarts the audio or decoder');
like($js, qr/if \(!m\.active && \(typeof musicVideoPedalActive == 'function'\) && musicVideoPedalActive\(\)\)/, 'a pedal switched on while the browser owns the picture starts the engine');
like($js, qr/function musicVideoFxActive\(\)[\s\S]*?music_video\.preset[\s\S]*?fx\.enabled/, 'the active test covers the enhancement preset and every pedal');
my ($plan_body) = $js =~ /(function musicVideoFxPlan\(\).*?function musicVideoFxRead\()/s;
ok(defined $plan_body, 'the plan builder is a self-contained function');
unlike($plan_body || '', qr/currentTime|playbackRate|start_at/, 'the plan builder never moves the audio clock');

# The Rust invariant: applying the whole catalogue leaves the frame pts alone.
like($rust, qr/fn every_effect_preserves_shape_and_pts_so_audio_stays_in_sync/, 'the engine tests that every effect preserves shape and pts');
like($rust, qr/assert_eq!\(frame\.pts\(\), 123_456_789/, 'and asserts the pts is untouched');

# --- reordering the pedals --------------------------------------------------
like($js, qr/var music_video_fx_order = \['crop', 'scale', 'rotate', 'greenscreen', 'lift_gamma_gain', 'duotone', 'lut', 'bloom',[\s\S]*?'colourize'\];/,
	'the default order puts geometry first, then the plan emission order');
like($js, qr/function musicVideoFxOrder\(saved\)/, 'a saved order is normalised');
like($js, qr/out\.order = musicVideoFxOrder\(fx && fx\.order\);/, 'clamp fills or repairs fx.order');
like($js, qr/var order = fx\.order \|\| musicVideoFxOrder\(\[\]\);/, 'the plan emits in fx.order');
like($js, qr/for \(var i = 0; i < order\.length; i\+\+\) \{[\s\S]*?emitters\[name\]\(\);/, 'the plan runs a per-name emitter in order');
like($js, qr/if \(name == 'lut'\) \{[\s\S]*?musicVideoEnhanceInserts\(\)/, 'the remaster chain keeps the grade pedals\' spot after lut');
like($js, qr/if \(order\.length\) \{ fx\.order = order; \}/, 'read records the drawn order');
like($js, qr/querySelectorAll\('#music_video_fx \.video_fx_pedal\[data-fx-pedal\]'\)/, 'read walks the cards');
like($js, qr/function musicVideoFxOrderDom\(\)/, 'the DOM is reordered to fx.order');
like($js, qr/if \(apply && apply\.parentNode === rack\) \{ rack\.appendChild\(apply\); \}/, 'Apply stays last');
like($js, qr/video_fx_pedal_grip/, 'every card has a drag grip');
like($js, qr/video_fx_pedal_move/, 'every card has an up/down group');
like($js, qr/data-fx-move/, 'the arrows carry a direction');
like($js, qr/function musicVideoFxMoveState\(\)/, 'the move buttons know their ends');
like($js, qr/up\.disabled = \(i === 0\)/, 'Up is off on the first card');
like($js, qr/down\.disabled = \(i === cards\.length - 1\)/, 'Down is off on the last card');
like($js, qr/\.on\('click', '#music_video_fx \.video_fx_pedal_move button\[data-fx-move\]'/, 'a click moves the pedal');
like($js, qr/order\[i\] = order\[j\];[\s\S]*?order\[j\] = tmp;/, 'the move swaps neighbours in fx.order');
like($js, qr/function musicVideoFxSortable\(\)/, 'the rack is sortable');
like($js, qr/\.sortable\(\{/, 'jQuery UI sortable is initialised');
like($js, qr/handle: '\.video_fx_pedal_grip'/, 'the grip is the drag handle');
like($js, qr/hasClass\('ui-sortable'\)/, 'sortable init is idempotent');
like($js, qr/update: musicVideoFxSorted,[\s\S]*?stop: musicVideoFxSorted/, 'update and stop re-read the order');
like($js, qr/function musicVideoFxSorted\(\)[\s\S]*?musicVideoFxRead\(\);[\s\S]*?musicVideoSave\(\);[\s\S]*?musicVideoEngineReplan\(\);/,
	'a drag reads, saves and re-plans');
like($js, qr/music_video\.fx = musicVideoFxClamp\(fx \|\| \{\}\);/, 'a saved setting is clamped (order included)');
like($js, qr/fx: music_video\.fx \|\| musicVideoFxClamp\(\{\}\)/, 'save persists fx including order');

# --- the stomp foot is a real button ---------------------------------------
like($audio, qr/<button type="button" class="video_fx_pedal_foot video_fx_pedal_stomp"/, 'the static foot is a button');
like($audio, qr/Turn this pedal on or off/, 'the stomp has a spoken label');
unlike($audio, qr/<span class="video_fx_pedal_foot"/, 'no inert foot span remains');
like($js, qr/className = 'video_fx_pedal_foot video_fx_pedal_stomp'/, 'a built card foot is a button too');
like($js, qr/\.on\('click', '#music_video_fx \.video_fx_pedal_stomp'/, 'the stomp is wired');
like($js, qr/box\.prop\('checked', !box\.prop\('checked'\)\)/, 'the stomp flips the pedal checkbox');
like($js, qr/box\.prop\('checked',[\s\S]*?musicVideoFxRead\(\);[\s\S]*?musicVideoSave\(\);[\s\S]*?musicVideoEngineReplan\(\);/,
	'the stomp rides the read/save/replan path without a second change');

# --- the new controls keep the compact pedal look ---------------------------
like($css, qr/\.video_fx_pedal_grip\s*\{/, 'the grip has a style');
like($css, qr/\.video_fx_pedal_move\s*\{/, 'the arrow group has a style');
like($css, qr/\.video_fx_pedal_move button\s*\{/, 'the arrows are sized for the compact head');
like($css, qr/\.video_fx_pedal_stomp\s*\{/, 'the stomp button resets to the plate look');
like($css, qr/\.video_fx_pedal:has\(input\[type="checkbox"\]:checked\) \.video_fx_pedal_stomp\s*\{/,
	'and lights up while the pedal is engaged');


done_testing();

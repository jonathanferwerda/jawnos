# tests-for: public/js/music.js templates/apps/music/audio.html.ep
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

# --- the rack's op set ------------------------------------------------------
like($js, qr/var music_video_fx_names = \['crop', 'scale', 'rotate', 'greenscreen', 'cartoon', 'brightness', 'contrast', 'blackwhite', 'sepia', 'colourize'\];/,
	'the rack keeps crop/scale/rotate, the colour pedals and the tint pedals');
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
like($js, qr/var range = music_video_fx_ranges\[k\] \|\| \[0, 16384\];/, 'the numeric clamp reads the range map');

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

done_testing();

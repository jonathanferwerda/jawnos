# tests-for: public/js/music.js templates/apps/video/script.html.ep templates/apps/music/audio.html.ep perl/Music/03_remote_video.pl perl/Music/04_music_websockets.pl
# covers:    The engine-primary path's remaining transport and picture work: a
#            tap on the picture itself toggles play through the play button's
#            path (the overlay is the media element, #video is parked); the
#            Video enhancement (presets + Sharpness) is turned into engine
#            colour inserts and sent with the plan, so the engine draws it, and
#            the pedalboard sits inside the enhancement section; preset and
#            Sharpness changes re-plan the running engine. The engine broadcast
#            bakes the enhancement into its frames, so the remote receiver is
#            told `engine` and no longer filters them a second time.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root   = "$FindBin::Bin/..";
my $js     = read_file("$root/public/js/music.js");
my $script = read_file("$root/templates/apps/video/script.html.ep");
my $audio  = read_file("$root/templates/apps/music/audio.html.ep");
my $remote = read_file("$root/perl/Music/03_remote_video.pl");
my $route  = read_file("$root/perl/Music/04_music_websockets.pl");

# --- a tap on the picture toggles the engine-primary overlay ---------------
like($script, qr/typeof musicPlayToggleLocal == 'function'[\s\S]*?typeof musicVideoPrimary == 'function' && musicVideoPrimary\(\)[\s\S]*?typeof musicVideoEngineResumeNeeded == 'function' && musicVideoEngineResumeNeeded\(\)/,
	'the picture click checks the engine-primary overlay and a released run');
like($script, qr/typeof musicPlayToggleLocal == 'function'[\s\S]*?musicPlayToggleLocal\(\)/,
	'and toggles through the play button path');

# --- the enhancement is a real remaster chain, and the colour pedals -------
like($js, qr/function musicVideoEnhanceInserts\(\)/, 'the remaster chain builder is defined');
like($js, qr/name: 'color_balance', bypass: 0, controls: \{ low: low, mid: mid, high: high \}/,
	'color balance shapes shadows/mids/highlights');
like($js, qr/name: 'contrast', bypass: 0, controls: \{ amount: amount, pivot: 128 \}/,
	'contrast is a remaster stage');
like($js, qr/name: 'saturation', bypass: 0, controls: \{ amount: amount \}/,
	'saturation is a remaster stage');
like($js, qr/name: 'sharpen', bypass: 0, controls: \{ amount: amount \}/,
	'sharpen is a remaster stage');
like($js, qr/name: 'grain'/, 'grain finishes HD and Cinema');
like($js, qr/name: 'vignette'/, 'vignette finishes Cinema');
like($js, qr/name: 'chroma_key'/, 'green screen is a chroma-key insert');
like($js, qr/name: 'cartoon'/, 'cartoonify is an insert');
like($js, qr/name: 'brightness', bypass: 0, controls: \{ level: v\.brightness\.level \}/,
	'the brightness pedal maps to the engine');
like($js, qr/controls: \{ amount: v\.contrast\.amount, pivot: 128 \}/,
	'the contrast pedal maps to the engine');
like($js, qr/return \{ inserts: inserts, geometry: \{ ops: geometry \} \};/,
	'the inserts ride the plan, and an empty rack clears the old chain');
like($js, qr/function musicVideoEngineReplan\(\)/, 'the engine re-plan helper is defined');
like($js, qr/musicVideoEnhanceApply\(\);\s*\n\tmusicVideoSave\(\);[\s\S]*?musicVideoEngineReplan\(\);/,
	'a preset change re-plans the engine');
like($js, qr/\$\(document\)\.on\('change', '#music_video_sharpen', function\(\) \{ musicVideoEngineReplan\(\); \}\)/,
	'a Sharpness release re-plans the engine');

# --- the pedalboard belongs to the enhancement section ---------------------
like($audio, qr/id="music_video_fx"/, 'the pedalboard container is present');
like($audio, qr/<h4 class="music_cfg_heading"[^\n]*Video pedalboard/, 'the pedalboard is a sub-heading in the video section');
unlike($audio, qr/<div class="music_cfg_section">\s*\n\s*<h4[^>]*Video pedalboard/,
	'the pedalboard is no longer a separate section');

# --- the engine broadcast bakes it; the receiver must not filter again -----
like($remote, qr/engine => \(&music_video_engine_remote\(\) \? 1 : 0\)/,
	'the peer hello tells the receiver the engine drew the frames');
like($remote, qr/enhance => \(&music_video_engine_remote\(\) \? \{\} : \(\$st->\{'hello'\}->\{'enhance'\} \|\| \{\}\)\)/,
	'and sends no client enhancement when the engine draws them');
like($route, qr/engine => \(\$d->\{'engine'\} \? 1 : 0\)/,
	'the receiver open carries the engine flag');
like($js, qr/r\.engine = info\.engine \? 1 : 0;/, 'the receiver records the engine flag');
like($js, qr/if \(!r\.engine\) \{ musicVideoEnhanceApplyValues\(canvas, info\.enhance \|\| \{\}\); \}/,
	'an engine receiver skips the open-time filter');
like($js, qr/d\.action == 'enhance' && d\.enhance && !r\.engine/,
	'and skips the live enhance control');

done_testing();

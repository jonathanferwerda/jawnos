# tests-for: public/js/music.js templates/apps/video/script.html.ep templates/apps/music/audio.html.ep templates/apps/music/music.html.ep
# covers:    The engine-primary overlay (AVI/general MKV/MPG): the play button
#            mirrors the overlay's own play/pause so it no longer needs two
#            presses; the seek bar, its clock and its hover preview read and
#            drive the overlay clock, and the preview falls back to the server's
#            ffmpeg frame for a container the browser cannot decode; the
#            overlay's sound is routed through the shared Web Audio chain
#            (equalizer/normalization/Me level) only when that graph is needed,
#            so the default local picture keeps the element's native A/V sync;
#            its picture lag drives the Me delay; a track change runs the same
#            playing handler #video owns; the top readout uses the probe's
#            length instead of a live stream's Infinity; and the Studio-style
#            video FX
#            plan (geometry/timeline) rides the MSE hello and start from the
#            Music `video` setting's `fx` rack. Static checks; the MSE wire
#            itself is exercised in t/535 and the route merge in t/534.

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
my $music  = read_file("$root/templates/apps/music/music.html.ep");

# --- the play button tells the truth in the engine-primary path -------------
like($js, qr/function musicVideoPlayGlyph\(playing\)/, 'the overlay has a play-glyph helper');
like($js, qr/musicVideoPlayGlyph\(true\)/, 'the overlay play event shows pause');
like($js, qr/musicVideoPlayGlyph\(false\)/, 'the overlay pause event shows play');
like($js, qr/playing \? jawnosPauseIcon\(\) : jawnosPlayIcon\(\)/,
	'the glyph picks the pause/play icon from the overlay state');
like($js, qr/oh\.play = function\(\)[\s\S]*?musicVideoPlayGlyph\(true\)/,
	'oh.play mirrors a playing overlay onto the button');
like($js, qr/oh\.pause = function\(\)[\s\S]*?musicVideoPlayGlyph\(false\)/,
	'oh.pause mirrors a paused overlay onto the button');

# --- pause idles the engine; the paused frame stays --------------------------
like($js, qr/function musicVideoMseTransport\(action, forced\)/, 'the overlay has a transport helper');
like($js, qr/oh\.pause = function\(\)[\s\S]*?musicVideoMseTransport\('pause', user_pause\)/,
	'a paused primary overlay idles the engine');
like($js, qr/oh\.play = function\(\)[\s\S]*?musicVideoMseTransport\('resume'\)/,
	'and playing it resumes the engine');
like($js, qr/h\.pause = function\(\)[\s\S]*?musicVideoMseTransport\('pause', user_pause\)/,
	'the muted-picture path idles the engine on #video pause');
like($js, qr/h\.play = function\(\)[\s\S]*?musicVideoMseTransport\('resume'\)/,
	'and resumes it on #video play');
like($js, qr/if \(!m\.active \|\| !m\.started\) \{ return; \}/,
	'only a live, settled run takes a transport control');
like($js, qr/if \(action == 'pause' && !forced && \(m\.awaiting \|\| !m\.anchored\)\) \{ return; \}/,
	'a pause waits for the anchor, while a resume may wake a run that has not drawn one');

# --- the seek bar and its clock read the overlay ----------------------------
like($js, qr/tree\.sound\.preview_src = url;/,
	'mediaMaker keeps the /play URL on the parked element for the preview');
like($script, qr/var bar_clock = \(typeof musicVideoClockEl == 'function' && musicVideoClockEl\(\)\) \|\| v;/,
	'the player tick reads the clock element for the bar and time');
like($script, qr/var s = \(typeof musicVideoClockEl == 'function' && musicVideoClockEl\(\)\)/,
	'the seek clock reads the clock element duration');
like($script, qr/var v = \(typeof musicVideoClockEl == 'function' && musicVideoClockEl\(\)\) \|\| document\.getElementById/,
	'the seek commit drives the clock element');
like($js, qr/function musicVideoDuration\(\)/, 'a duration helper backs a live MSE stream');
like($js, qr/m\.probe\.duration/, 'the duration falls back to the probe for an engine-primary file');
like($script, qr/typeof musicVideoDuration == 'function' && musicVideoDuration\(\)/,
	'the seek, the bar and the hover use the duration helper');
like($script, qr/var bar_dur = \(typeof musicVideoDuration/, 'the player tick uses the duration helper');
like($js, qr/\.\(\?:avi\|mpg\|mpeg\|ts\|m2ts\|mts\|flv\|asf\|wmv\|ogv\|m2v\|vob\)\$/,
	'the new engine-only containers are blanked off #video before the probe');

# --- a track change reaches the title and the clock -------------------------
like($js, qr/oh\.play = function\(\)[\s\S]*?tree\.sound\.onplaying\(\)/,
	'an engine-primary start runs the per-track playing handler #video cannot fire');
like($js, qr/function musicPictureElement\(\)/, 'the picture watcher names the element on screen');
like($js, qr/var v = musicPictureElement\(\);/, 'the lag measurement follows the element on screen');
like($js, qr/musicVisual\.overlaySource && musicVisual\.overlayEl === el/,
	'a captured overlay is the local graph source for the Me delay');
like($js, qr/musicTextIfChanged\(mse_pick\('#total_progress'\), numeral\(total\)\.format\('00:00:00'\)\)/,
	'the top readout paints through the shared helper');
like($js, qr/if \(!\(total > 0\) && typeof musicVideoDuration == 'function'\) \{ total = musicVideoDuration\(\); \}/,
	'and takes the probe duration for a live MSE stream');
unlike($js, qr/mse_pick\('#total_progress'\)\.text\(numeral\(clock\.duration\)/,
	'and never formats a live MSE stream duration');

# --- the hover preview falls back to the server frame -----------------------
like($script, qr/main\.preview_src \|\| main\.currentSrc/,
	'the instant preview reads the stashed /play URL');
like($script, qr/v\.preview_src \|\| v\.currentSrc/,
	'the server-frame fallback reads the stashed /play URL');
like($script, qr/\(\?:play\|file_open\)/,
	'the fallback accepts both /play and /file_open for a frame');
like($script, qr/typeof musicVideoPrimary == 'function' && musicVideoPrimary\(\)/,
	'an engine-primary picture skips the browser hidden-copy preview');

# --- the overlay through the shared Web Audio chain -------------------------
like($js, qr/function musicVideoGraphAttach\(\)/, 'the overlay attach helper is defined');
like($js, qr/function musicOverlayCaptureWanted\(\)/, 'the overlay is captured only when the graph is needed');
like($js, qr/if \(!musicOverlayCaptureWanted\(\)\) \{ return; \}/,
	'an idle engine picture keeps the element\'s native A/V sync');
like($js, qr/var musicVideoAttaching = false;/, 'the attach has a re-entry guard');
like($js, qr/musicEqualizerChanged[\s\S]{0,1400}?musicVideoGraphAttach/,
	'an equalizer change asks the attach helper (the engine path applies it)');
like($js, qr/function musicNormalizeApply[\s\S]{0,1400}?musicVideoGraphAttach/,
	'normalization asks the attach helper (the engine path applies it)');
like($js, qr/function musicOverlayCaptureWanted\(\)[\s\S]*?Keep it on the element[\s\S]*?return false;/,
	'a local primary overlay stays native for sync');
like($js, qr/function musicStreamStart[\s\S]{0,1400}?musicVideoGraphAttach/,
	'a remote output joins the overlay to the graph');
like($js, qr/createMediaElementSource\(o\)/, 'the overlay is captured as its own source');
like($js, qr/function musicVideoGraphAttach\(\)[\s\S]*?musicStreamHealthPing\(\)/,
	'capturing the overlay re-pings the stream health (its pre-capture level stays on the Pulse stream)');
like($js, qr/musicVisual\.el = el;[\s\S]{0,600}?musicStreamHealthPing\(\)/,
	'capturing the element re-pings the stream health too');
like($js, qr/musicVisual\.overlaySource\)\s*\|\|/,
	'a captured overlay counts as graph-carried for the stream-health level');
like($js, qr/function musicVideoMseEnsureOverlay\(v\)[\s\S]{0,900}?o\.volume = \(typeof musicLocalVolume/,
	'a fresh overlay is pinned to the slider level, not the element default 1.0');
like($js, qr/function musicVideoMseAnchor\(\)[\s\S]{0,2600}?musicVolumeApply\(\);/,
	'the anchor re-pins the level before it plays the overlay');
like($js, qr/musicStream\.health2 = setTimeout\(function\(\) \{ musicStreamHealthPing\(true\); \}, 2500\)/,
	'the stream-health ping schedules one late follow-up for a re-asserted stream level');
like($js, qr/function musicVideoMseAppended\(\)[\s\S]{0,900}?m\.overlay\.volume = want_vol/,
	'every landed fragment re-pins the overlay level (WebKitGTK resets it on a new MediaSource)');
like($js, qr/m\.sb\.timestampOffset = m\.start \|\| 0;[\s\S]{0,500}?musicVolumeApply\(\);/,
	'a fresh source buffer re-applies the level at source-open');
like($js, qr/overlaySource\.connect\(g\.compressor\)/, 'the overlay joins the shared chain');
like($js, qr/function musicVideoGraphDetach\(\)/, 'the overlay source has a release helper');
like($js, qr/musicVisual\.overlaySource && musicVisual\.overlayEl === primaryEl/,
	'the volume apply uses the graph level once the overlay is captured');
like($js, qr/overlaySource: null,/, 'the overlay source is tracked on the graph state');
like($js, qr/typeof musicVideoGraphDetach == 'function'[\s\S]*?musicVideoGraphDetach\(\)/,
	'a stopped run releases the overlay source');

# --- the video pedalboard rides the hello and the start ---------------------
like($js, qr/function musicVideoFxPlan\(\)/, 'the FX plan builder is defined');
like($js, qr/return \{ inserts: inserts, geometry: \{ ops: geometry \} \};/,
	'both stages are always emitted, so an empty rack clears the old chain');
like($js, qr/inserts: inserts/, 'the inserts ride the plan');
like($js, qr/name: 'chroma_key'/, 'the green screen keys the picture');
like($js, qr/name: 'cartoon'/, 'cartoonify is a plan insert');
unlike($js, qr/name: 'crossfade'|name: 'wipe'|name: 'freeze'/, 'the single-source-invalid timeline ops are gone');
like($js, qr/var hello_fx = musicVideoFxPlan\(\);/,
	'the MSE hello carries the FX plan');
like($js, qr/var start = \{[^}]*level: musicVideoAudioLevel\(\)/,
	'the MSE start carries the audio level');
like($js, qr/musicVideoMseControl\('start', start\)/,
	'and the FX plan');
like($js, qr/fx: music_video\.fx \|\| musicVideoFxClamp\(\{\}\)/,
	'the video setting saves the FX rack');
like($js, qr/musicVideoFxClamp\(fx \|\| \{\}\)/, 'the saved rack is clamped on read');
like($audio, qr/id="music_video_fx"/, 'the Audio drawer renders the FX rack');
like($audio, qr/id="music_video_fx_apply"/, 'the drawer has an Apply control');
like($audio, qr/data-fx-op="/, 'the rack inputs are tagged for the delegated handler');
like($music, qr/fx="<%= encode_json\(/, 'the Music window ships the FX rack to the client');

# --- the enhancement preset keeps the browser picture ----------------------
# Only a video pedal (or an engine-only container) needs the engine; the
# enhancement preset and Sharpness have a browser CSS/SVG chain, so a playable
# file must not hand off to the engine when one of them is turned on.
like($js, qr/function musicVideoPedalActive\(\)/, 'the engine gate asks only the pedalboard');
like($js, qr/var fx_on = .*musicVideoPedalActive\(\)/, 'the enhancement preset keeps the browser picture');
like($js, qr/!m\.active && .*musicVideoPedalActive\(\)/, 'a pedal starts the engine; the preset does not');

# --- the start primes the decoder ------------------------------------------
like($js, qr/var prime = t \+ 0\.1;/, 'the start primes with a small seek');

done_testing();

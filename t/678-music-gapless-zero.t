# tests-for: public/js/music.js
# covers:    The true-gapless join at crossfade 0. The successor's whole file is
#            decoded into an AudioBuffer and its BufferSource is scheduled on the
#            AudioContext clock at the exact end of the current track - the first
#            join from ctx.currentTime + remaining, every later one from the
#            previous buffer's own start + duration. The successor element is
#            promoted as a silent transport clock (captured at gain 0) and the
#            buffer is the sound for the whole track, feeding the shared
#            compressor. A pause/seek stops and re-anchors the buffer, a Next or
#            new load stops it, and the old element's onended cannot advance the
#            queue a second time. A missing or failed buffer falls back to the
#            short element overlap.

use strict;
use warnings;
use Test::More;
use FindBin;

my $js = do {
	local $/;
	open my $fh, '<', "$FindBin::Bin/../public/js/music.js" or die $!;
	<$fh>;
};

# ---- state ----------------------------------------------------------------

like($js, qr/var musicZero = \{[\s\S]*?clockEl: null,[\s\S]*?armed: false,[\s\S]*?declick: 0\.0015/,
	'the zero mode keeps its clock, splice and 1.5 ms de-click state');

# ---- prefetch and decode are not gated on a positive crossfade -----------

unlike($js, qr/function musicBufferPrefetch\(song\) \{\s*if \(!\(music_crossfade > 0\)\)/,
	'the successor is decoded at crossfade 0 too, not only for a crossfade');

like($js, qr/function musicGaplessPrepareBuffer\(next\) \{\s*if \(typeof musicAudioGraph == 'function'\)[\s\S]*?musicBufferPrefetch\(next\);/,
	'arming the preload builds the graph and decodes the successor at any crossfade');

# ---- the exact-end schedule -----------------------------------------------

like($js, qr/at = musicZero\.start \+ musicZero\.duration;/,
	'the next splice is scheduled from the previous buffer start plus its duration');

like($js, qr/at = ctx\.currentTime \+ Math\.max\(0, \(dur - tree\.sound\.currentTime\) - latency\);/,
	'the first join from the element clock lands on the exact end');

like($js, qr/latency = \(isFinite\(ctx\.outputLatency\) && ctx\.outputLatency > 0\)\s*\? ctx\.outputLatency : \(isFinite\(ctx\.baseLatency\) \? ctx\.baseLatency : 0\);/,
	'the first join subtracts the sink output latency');

like($js, qr/zero_left = \(musicZero\.start \+ musicZero\.duration\) - musicVisual\.ctx\.currentTime;/,
	'the poll measures the time left from the buffer chain, not the element clock');

like($js, qr/if \(!buffer \|\| !isFinite\(buffer\.duration\) \|\| buffer\.duration <= 0\) \{ return false; \}/,
	'a missing or infinite buffer duration falls back rather than scheduling');

like($js, qr/if \(!\(remaining <= musicZero\.lead\)\) \{ return false; \}/,
	'the splice is scheduled with enough lead to build the source');

# ---- the whole-track buffer is the sound ----------------------------------

like($js, qr/src = ctx\.createBufferSource\(\);[\s\S]*?src\.buffer = buffer;[\s\S]*?gain\.gain\.setValueAtTime\(0, at\);\s*gain\.gain\.linearRampToValueAtTime\(1, at \+ musicZero\.declick\);[\s\S]*?gain\.connect\(musicVisual\.compressor\);/,
	'the successor buffer ramps in over 1.5 ms and feeds the shared compressor');

like($js, qr/musicZero\.duration = \(buffer && isFinite\(buffer\.duration\) && buffer\.duration > 0\) \? buffer\.duration : 0;/,
	'the buffer duration becomes authoritative once the splice has played');

# ---- the promoted element is a silent clock -------------------------------

like($js, qr/var zero_clock = !!\(typeof musicZero != 'undefined' && musicZero\.clockEl === el\);/,
	'the clock element is recognised when it joins the graph');

like($js, qr/gain\.gain\.value = \(hold_for_buffer \|\| zero_clock\) \? 0 : 1;/,
	'the zero-mode clock element is captured at gain 0, so it cannot duplicate the buffer');

like($js, qr/if \(typeof musicZero != 'undefined' && musicZero\.clockEl && musicZero\.clockEl === tree\.sound\) \{[\s\S]*?musicVisual\.localGain\.gain\.value = musicLocalVolume\(\);[\s\S]*?musicVisual\.remoteGain\.gain\.value = musicRemoteVolume\(\);/,
	'the graph local/remote gain carries the level while the element stays silent');

like($js, qr/else \{\s*try \{ tree\.sound\.muted = true; tree\.sound\.volume = 0; \} catch \(e\) \{\}\s*\}/,
	'an uncaptured clock element is muted outright, never left to sound');

# ---- promotion hands the queue over exactly once --------------------------

like($js, qr/var delay = Math\.max\(0, \(at \+ latency - ctx\.currentTime\) \* 1000 \+ 8\);/,
	'the promotion is timed to the audible splice');

like($js, qr/var next = musicGaplessNext\(\);\s*if \(!el \|\| !old \|\| !next \|\| musicGaplessKey\(next\) !== musicZero\.pendingKey/,
	'the splice checks the successor is still the row Next will promote');

like($js, qr/musicZero\.promoting = true;\s*try \{ nextTrack\(\); \}/,
	'the splice advances through the ordinary next track');

like($js, qr/if \(typeof musicZero != 'undefined' && !musicZero\.promoting\) \{ musicZeroStop\(\); \}/,
	'a person\'s Next stops the buffer, while the splice\'s own nextTrack does not');

like($js, qr/if \(typeof musicZero != 'undefined'\) \{\s*if \(musicZeroSuppressEnd\(tree\.sound\)\) \{ return; \}/,
	'the old element\'s onended cannot advance the queue a second time');

like($js, qr/function musicZeroSuppressEnd\(el\) \{[\s\S]*?if \(musicZero\.armed\) \{ return true; \}[\s\S]*?musicZero\.clockEl === el[\s\S]*?musicGaplessNext\(\)\) \{ return true; \}/,
	'the guard holds while a splice is armed or a successor exists');

like($js, qr/if \(musicZero\.clockEl === tree\.sound\) \{ musicZeroStop\(\); \}/,
	'the end of the queue still stops when no successor is left');

# ---- pause, seek and resume ----------------------------------------------

like($js, qr/function musicZeroPause\(\) \{[\s\S]*?musicZeroStopNode\(musicZero\.source, musicZero\.gain\);/,
	'a pause stops the buffer source');

like($js, qr/function musicZeroResume\(\) \{[\s\S]*?return musicZeroPlayFrom\(tree\.sound\.currentTime\);/,
	'a resume restarts the buffer at the element\'s frozen position');

like($js, qr/musicZero\.start = now - offset;/,
	'a restart anchors position 0 so the next splice stays sample-exact');

like($js, qr/function musicZeroSeek\(\) \{[\s\S]*?if \(!tree\.sound\.paused && tree\.sound\.state != 0\) \{ musicZeroPlayFrom\(tree\.sound\.currentTime\); \}/,
	'a seek while playing re-anchors a fresh buffer at the new position');

like($js, qr/if \(typeof musicZero != 'undefined'\) \{ musicZeroSeek\(\); \}/,
	'the element\'s seeked handler re-syncs the zero buffer');

like($js, qr/tree\.sound\.addEventListener\('seeked', in_window\(function\(\) \{\s*musicGaplessRetireStop\(\);\s*if \(typeof musicZero != 'undefined'\) \{ musicZeroSeek\(\); \}/,
	'the seeked listener runs the zero seek after the ordinary retire');

# ---- a Next or a new load lets the ordinary path take over ----------------

like($js, qr/if \(method != 'benign' && typeof musicZero != 'undefined'\) \{ musicZeroStop\(\); \}/,
	'a new load stops the crossfade-0 buffer, while a benign re-render leaves it');

like($js, qr/function prevTrack\(\) \{\s*musicPlaySessionStop\(\);\s*\/\/ a manual Previous[\s\S]*?musicZeroStop\(\);/,
	'Previous stops the play session, then the crossfade-0 buffer');

like($js, qr/if \(typeof musicZero != 'undefined'\) \{ musicZeroStop\(\); \}\s*if \(typeof musicBufferCross != 'undefined' && musicBufferCross\) \{\s*musicBufferCrossStop\(\);/,
	'closing the audio graph stops the crossfade-0 buffer');

# ---- fallback to the short element overlap -------------------------------

like($js, qr/musicZeroFallback\(\);\s*musicGaplessCrossStart\(musicGapless\.overlap\);/,
	'a missing buffer falls back to the short element overlap');

like($js, qr/function musicZeroFallback\(\) \{[\s\S]*?musicVisual\.sourceGain\.gain\.setValueAtTime\(1, now\);/,
	'the fallback hands the current track\'s tail back to its element');

like($js, qr/function musicZeroWanted\(\) \{\s*if \(music_crossfade > 0\) \{ return false; \}/,
	'the zero splice only runs at crossfade 0');

like($js, qr/if \(musicVisual\.el !== tree\.sound\) \{ return false; \}/,
	'a graph that does not carry the element falls back instead of splicing');

# ---- the positive-crossfade path is untouched ----------------------------

like($js, qr/var over = Math\.max\(musicGapless\.overlap, music_crossfade \|\| 0\);/,
	'a positive crossfade keeps the existing overlap tick');

like($js, qr/if \(music_crossfade > 0 && musicBufferCrossStart\(Math\.max\(musicGapless\.overlap, seconds \|\| 0\)\)\) \{ return; \}/,
	'a positive crossfade still uses the buffer crossfade, not the zero splice');

# ---- choosing a crossfade hands the sound between the paths ---------------

like($js, qr/if \(music_crossfade > 0 && typeof musicZero != 'undefined' && musicZero\.on\) \{ musicZeroStop\(\); \}\s*musicGaplessArm\(\);/,
	'leaving 0 hands the sound back to the element before arming the crossfade');

like($js, qr/var zero_mode = !\(music_crossfade > 0\);/,
	'the buffer splice is the 0 path, not the positive crossfade');

like($js, qr/var hand = zero_mode \? 0\.25 : musicBufferCross\.handoff;/,
	'0 uses a 250 ms same-track handoff');

like($js, qr/at = ctx\.currentTime \+ Math\.max\(0\.01, left - over\);/,
	'0 schedules the successor at the outgoing last 2 ms');

like($js, qr/musicBufferCross\.promoteTimer = setTimeout\(promote,/,
	'0 promotes the clock and its buffer together');

like($js, qr/musicBufferCross\.handoffNow = hand;/,
	'the same-track handoff length is used by both gains');

done_testing();

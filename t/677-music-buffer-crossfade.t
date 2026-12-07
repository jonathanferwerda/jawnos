# tests-for: public/js/music.js
# covers:    The buffer-scheduled crossfade. While an audio track plays its
#            successor is fetched and decoded into an AudioBuffer. At the seam a
#            BufferSource is scheduled on the AudioContext clock, ramped 0 -> 1
#            against the outgoing element's 1 -> 0 on the same clock, and the
#            promoted element (captured silent) takes the sound back over a
#            ~50 ms handoff. A failed fetch or decode falls back to the element
#            crossfade. At crossfade 0 the decoded buffer instead feeds the true
#            gapless splice (see t/678), while this file still covers the
#            positive-crossfade ramp.

use strict;
use warnings;
use Test::More;
use FindBin;

my $js = do {
	local $/;
	open my $fh, '<', "$FindBin::Bin/../public/js/music.js" or die $!;
	<$fh>;
};

like($js, qr/var musicBufferCross = \{[\s\S]*?handoff: 0\.05/,
	'the buffer cross carries the ~50 ms handoff');

like($js, qr/function musicBufferPrefetch\(song\)[\s\S]*?musicBufferCross\.loading = true;/,
	'the successor prefetch records that it is loading');

like($js, qr/fetch\(url, \{ credentials: 'same-origin' \}\)/,
	'the prefetch fetches the successor URL');

like($js, qr/musicBufferCross\.key === key\s*&& \(musicBufferCross\.buffer \|\| musicBufferCross\.loading \|\| musicBufferCross\.failed\)/,
	'the prefetch is keyed and cached, so an unchanged successor is not fetched again');

like($js, qr/function musicBufferDecode\(ctx, bytes\)[\s\S]*?ctx\.decodeAudioData\(bytes, ok, bad\)/,
	'the audio is decoded with decodeAudioData');

like($js, qr/\.then\(function \(buffer\) \{ if \(buffer\) \{ settle\(buffer\); \} \}\)[\s\S]*?catch\(function \(\) \{ settle\(null\); \}\)/,
	'a failed fetch or decode settles as a quiet fallback');

like($js, qr/else \{ musicBufferCross\.failed = true; \}/,
	'a failed decode is remembered for the key');

like($js, qr/function musicBufferCrossWanted\(\)[\s\S]*?ctx\.state != 'running'[\s\S]*?musicVisual\.el !== tree\.sound/,
	'the buffer path needs the running graph to carry the playing element');

like($js, qr/function musicBufferCrossStart\(seconds\)[\s\S]*?ctx\.createBufferSource\(\)/,
	'the cross starts an AudioBufferSourceNode');

like($js, qr/var at = ctx\.currentTime \+ 0\.02;/,
	'the buffer is scheduled on the AudioContext clock with a small lead');

like($js, qr/gain\.gain\.setValueAtTime\(0, at\);\s*gain\.gain\.linearRampToValueAtTime\(1, at \+ over\);/,
	'the buffer gain ramps 0 -> 1 over the crossfade');

like($js, qr/old_gain\.gain\.setValueAtTime\(base, at\);\s*old_gain\.gain\.linearRampToValueAtTime\(0, until\);/,
	'the outgoing element gain ramps 1 -> 0 on the same clock');

like($js, qr/gain\.gain\.setValueAtTime\(1, until\);\s*gain\.gain\.linearRampToValueAtTime\(0, until \+ hand\);/,
	'the buffer gain ramps 1 -> 0 across the handoff');

like($js, qr/gain\.connect\(musicVisual\.compressor\);/,
	'the buffer feeds the same compressor the elements feed');

like($js, qr/var hold_for_buffer = !!\(typeof musicBufferCross != 'undefined'[\s\S]*?var zero_clock = !!\(typeof musicZero != 'undefined' && musicZero\.clockEl === el\);[\s\S]*?gain\.gain\.value = \(hold_for_buffer \|\| zero_clock\) \? 0 : 1;/,
	'the promoted element (or a crossfade-0 silent clock) is captured silent while the buffer sounds');

like($js, qr/gain\.gain\.setValueAtTime\(0, until\);\s*gain\.gain\.linearRampToValueAtTime\(1, until \+ hand\);/,
	'the promoted element gain ramps 0 -> 1 across the handoff');

like($js, qr/if \(buffer_cross\) \{ musicBufferCrossPromote\(el\); \}\s*else if \(over\) \{ musicGaplessFade\(old, over\); \}/,
	'a buffer cross replaces the element fade with the handoff');

like($js, qr/function musicBufferCrossHandoff\(\)[\s\S]*?musicBufferCrossStop\(\);[\s\S]*?musicGaplessRetireStop\(\);/,
	'the handoff stops the buffer and then the old element');

like($js, qr/if \(!buffer_cross\) \{ musicBufferCrossAbort\(\); \}/,
	'a failed graph capture aborts back to the element path');

like($js, qr/if \(musicBufferCross\.skipRetire > 0\) \{ musicBufferCross\.skipRetire--; \}\s*else if \(musicBufferCross\.active\) \{ musicBufferCrossAbort\(\); \}/,
	'a pause, seek or new load cancels an active buffer cross');

like($js, qr/if \(music_crossfade > 0 && musicBufferCrossStart\(Math\.max\(musicGapless\.overlap, seconds \|\| 0\)\)\) \{ return; \}[\s\S]*?musicGapless\.crossWant = Math\.max\(musicGapless\.overlap, seconds \|\| 0\);\s*nextTrack\(\);/,
	'crossfade 0 and a missing buffer keep the existing element overlap');

like($js, qr/function musicGaplessPrepareBuffer\(next\)[\s\S]*?musicBufferPrefetch\(next\);/,
	'arming the preload also builds the graph and starts the decode');

done_testing();

# tests-for: public/js/music.js
# covers:    Buffer-led playback at crossfade 0 from the first track. The current
#            row is fetched at the same ahead URL the element already holds and
#            decoded; the element is started as the silent transport clock and
#            the whole file is heard from the buffer from the element's own
#            offset. The element may not sound before the buffer is ready: the
#            mediaMaker play path defers musicPlay to musicZeroStartCurrent, and
#            a failed or >1500 ms decode falls back to the ordinary element play.
#            A paused restore only prepares the buffer; the next play starts the
#            element and the buffer together. Pause/resume/seek keep re-anchoring
#            the buffer, and because the first track is buffer-led every seam is
#            scheduled from musicZero.start + musicZero.duration (buffer ->
#            buffer), never from the element clock.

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

like($js, qr/var musicZero = \{[\s\S]*?startToken: 0,[\s\S]*?startKey: '',[\s\S]*?startPending: false,/,
	'the zero state carries a monotonic start token, a per-file key and a pending flag');

# ---- the start-current function ------------------------------------------

like($js, qr/function musicZeroStartCurrent\(offset, paused\) \{\s*if \(music_crossfade > 0\) \{ return false; \}/,
	'start-current only runs at crossfade 0');

like($js, qr/function musicZeroStartCurrent\(offset, paused\) \{[\s\S]*?if \(!song \|\| song\.type != 'audio' \|\| !song\.file\) \{ return false; \}/,
	'start-current only runs for an audio current row');

like($js, qr/var token = \+\+musicZero\.startToken;/,
	'every start bumps a monotonically increasing token, so a stale decode is ignored');

like($js, qr/musicZero\.startKey = key;/,
	'the start is keyed by the current file');

like($js, qr/var url = musicGaplessUrl\(song\);[\s\S]*?fetch\(url, \{ credentials: 'same-origin' \}\)/,
	'the current track is fetched at the same ahead URL the preload uses');

like($js, qr/return musicBufferDecode\(ctx, bytes\);/,
	'the current file is decoded with the shared decode helper');

like($js, qr/musicZero\.on = true;\s*musicZero\.clockEl = el;\s*musicZero\.buffer = buffer;\s*musicZero\.duration = buffer\.duration;\s*musicZero\.start = 0;/,
	'the decoded buffer owns the sound and the element becomes its clock');

like($js, qr/if \(el\.paused\) \{ musicPlay\(\); \}\s*if \(!musicZeroPlayFrom\(offset\)\) \{ return false; \}/,
	'the element is started as the silent clock and the buffer starts at the element offset');

like($js, qr/function musicZeroStartSilence\(el\) \{[\s\S]*?musicVisual\.sourceGain\.gain\.setValueAtTime\(0, now\);/,
	'a captured clock source is forced silent even when it was captured by an earlier track');

like($js, qr/musicVisual\.sourceGain\.gain\.setValueAtTime\(0, zero_now\);/,
	'the volume path keeps the clock element silent while the buffer carries the level');

# ---- the element must not sound before the buffer is ready ----------------

like($js, qr/var zero_led = false;\s*if \(musicWindowIsActive\(win_id\)\) \{ try \{ zero_led = musicZeroStartCurrent\(time \|\| 0, false\); \} catch \(e\) \{ zero_led = false; \} \}\s*if \(!zero_led\) \{/,
	'the mediaMaker play path defers musicPlay to start-current');

like($js, qr/if \(!zero_led\) \{[\s\S]*?musicPlay\(\);/,
	'the ordinary element play still runs when start-current cannot own the sound');

like($js, qr/if \(musicZero\.promoting\) \{ return false; \}/,
	'an automatic splice promotion is already buffer-led and is not restarted');

like($js, qr/if \(\(!tree \|\| tree\.sound !== el\) && musicZero\.clockEl === el\) \{[\s\S]*?musicZeroStop\(\);/,
	'the failed-preload cleanup does not cancel a newer start-current');

like($js, qr/if \(method != 'benign' && typeof musicZero != 'undefined'\) \{ musicZeroStop\(\); \}/,
	'a search\'s benign re-render leaves the buffer-led current track alive');

like($js, qr/musicZero\.startTimer = setTimeout\(function \(\) \{\s*if \(zero_start_win\) \{ musicWindowBind\(zero_start_win\); \}\s*musicZeroStartFallback\(token, el\);\s*\}, 1500\);/,
	'a slow decode falls back to the element after ~1500 ms');

like($js, qr/\.catch\(function \(\) \{\s*if \(zero_start_win\) \{ musicWindowBind\(zero_start_win\); \}\s*if \(token === musicZero\.startToken\) \{ musicZeroStartFallback\(token, el\); \}/,
	'a failed fetch or decode falls back to the element at once');

like($js, qr/function musicZeroStartFallback\(token, el\) \{[\s\S]*?var was_paused = musicZero\.startPaused;/,
	'the fallback remembers whether the person asked for playback');

like($js, qr/if \(!was_paused\) \{ musicPlay\(\); \}/,
	'a timed-out paused restore does not start a track nobody asked to play');

# ---- a paused restore only prepares --------------------------------------

like($js, qr/else \{\s*\/\/ a paused restore prepares the buffer[\s\S]*?musicZeroStartCurrent\(time \|\| 0, true\);/,
	'a paused restore prepares the buffer without starting it');

like($js, qr/\/\/ a paused restore only prepares the buffer; the next play starts both\s*if \(only\) \{ return; \}/,
	'resolve stops short of starting when the caller only prepared');

# ---- the next play starts both ------------------------------------------

like($js, qr/function musicPlayToggleLocal[\s\S]*?zero_started = musicZeroStartCurrent\(el\.currentTime, false\);/,
	'a local resume starts the element and the buffer together');

like($js, qr/if \(!zero_started\) \{\s*musicVolumeApply\(\);\s*musicPlay\(\);\s*\}/,
	'a resume falls back to the element when the buffer cannot start');

like($js, qr/if \(musicZero\.on && musicZero\.clockEl === el && musicZero\.buffer\s*&& musicZero\.startKey === key\)/,
	'a prepared buffer for the same row starts without another decode');

like($js, qr/if \(musicZero\.startPending && musicZero\.startEl === el && musicZero\.startKey === key\) \{\s*if \(!paused\) \{ musicZero\.startPaused = false; \}/,
	'a play during the decode asks the in-flight start to begin');

# ---- stop, seek and pause keep the buffer authoritative ------------------

like($js, qr/function musicZeroStop\(\) \{[\s\S]*?musicZero\.startToken\+\+;[\s\S]*?musicZero\.startKey = '';/,
	'a stop invalidates any in-flight start');

like($js, qr/musicZero\.startKey = promotedKey;/,
	'a promotion makes the successor current, so a later resume restarts its buffer');

like($js, qr/function musicZeroPause\(\) \{[\s\S]*?musicZeroStopNode\(musicZero\.source, musicZero\.gain\);/,
	'a pause stops the buffer source');

like($js, qr/function musicZeroResume\(\) \{[\s\S]*?return musicZeroPlayFrom\(tree\.sound\.currentTime\);/,
	'a resume restarts the buffer at the element\'s frozen position');

like($js, qr/function musicZeroSeek\(\) \{[\s\S]*?musicZeroPlayFrom\(tree\.sound\.currentTime\); \}/,
	'a seek while playing re-anchors a fresh buffer');

# ---- every seam is buffer -> buffer --------------------------------------

like($js, qr/at = musicZero\.start \+ musicZero\.duration;/,
	'the splice is scheduled from the current buffer start plus its duration');

like($js, qr/zero_left = \(musicZero\.start \+ musicZero\.duration\) - musicVisual\.ctx\.currentTime;/,
	'the poll measures the time left from the buffer chain, not the element clock');

like($js, qr/if \(musicZero\.on && musicZero\.clockEl === tree\.sound\s*&& isFinite\(musicZero\.start\) && isFinite\(musicZero\.duration\) && musicZero\.duration > 0\) \{\s*at = musicZero\.start \+ musicZero\.duration;/,
	'the first join is buffer -> buffer once the current track is buffer-led');

like($js, qr/musicZero\.duration = buffer\.duration;/,
	'the current buffer duration is authoritative');

# ---- the successor prefetch stays separate -------------------------------

like($js, qr/if \(!key \|\| musicBufferCross\.key !== key \|\| !musicBufferCross\.buffer\) \{ return false; \}/,
	'the successor splice reads its own prefetched buffer');

like($js, qr/if \(!buffer \|\| !isFinite\(buffer\.duration\) \|\| buffer\.duration <= 0\) \{ return false; \}/,
	'a missing or infinite successor buffer falls back');

done_testing();

# tests-for: public/js/music.js
# covers:    The Music player's next-track preload and the seam handoff. While an
#            audio track plays its successor is fetched into a detached element
#            with preload=auto; a few frames before the end (or on a Next press)
#            that buffered element takes #video's id and place, so the change
#            does not wait for a fresh load. Video-to-video and video-to-audio
#            keep the ordinary path because a film needs #video for its picture.

use strict;
use warnings;
use Test::More;
use FindBin;

my $js = do {
	local $/;
	open my $fh, '<', "$FindBin::Bin/../public/js/music.js" or die $!;
	<$fh>;
};

like($js, qr/var musicGapless = \{[^}]*seam: 0\.06/s,
	'the preload state carries the seam length');

like($js, qr/function musicGaplessUrl\(song\) \{[\s\S]*?return url \+ '&ahead=1';/,
	'the preload asks /play for a fixed Range and leaves Srv alone');

like($js, qr/\$\(\'\.music_repeat\'\)\.attr\(\'enabled\'\) == \'on\' && tree\.all_songs/,
	'Repeat wraps the preload back to the top of the queue');

like($js, qr/current\.type != 'audio' \|\| !next \|\| next\.type != 'audio'/,
	'only an audio track preloads an audio successor');

like($js, qr/source\.cloneNode\(false\)[\s\S]*?el\.removeAttribute\(\'autoplay\'\);[\s\S]*?el\.preload = \'auto\';/,
	'the preloaded element is a detached copy that never autoplays');

like($js, qr/el\.src = musicGapless\.url; el\.load\(\);/,
	'the successor fills its buffer before it is needed');

like($js, qr/duration - tree\.sound\.currentTime > musicGapless\.seam\) \{ return; \}\s*nextTrack\(\);/,
	'the seam tick hands the queue on just before the end');

like($js, qr/old\.onended = null; old\.onpause = null; old\.onplaying = null;/,
	'the retired element drops the handlers that would advance again');

like($js, qr/el\.id = \'video\';[\s\S]*?old\.parentNode\.replaceChild\(el, old\)/,
	'the buffered element takes #video and its place in the DOM');

like($js, qr/mediaMaker\(\{ method: \'gapless\' \}\);/,
	'adopting the preload runs the ordinary load setup');

like($js, qr/else if \(method != \'gapless\'\) \{\s*tree\.sound\.src = url/,
	'a gapless adoption does not reload the buffered source');

like($js, qr/if \(method != \'gapless\'\) \{ tree\.sound\.currentTime = time \|\| 0; \}/,
	'a gapless adoption does not re-seek the buffered element');

like($js, qr/if \(!musicGaplessTake\((?:head|ended_head)?\)\) \{ musicGaplessDispose\(\); mediaMaker\(\); \}/,
	'Next and the end of a track try the preload before a fresh load');

like($js, qr/function musicGaplessTake[\s\S]*?var playing = tree && \(tree\.current_track \|\| playerCacheTrackFromSrc[\s\S]*?head\.file !== playing\) \{ return false; \}/,
	'a list that moved on under the element keeps the ordinary advance');

like($js, qr/function musicGaplessTak[\s\S]*?if \(!musicGaplessReady\(\)\) \{ return false; \}/,
	'an unbuffered preload falls back to the ordinary load');

done_testing();

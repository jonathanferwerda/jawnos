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
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

my $js = do {
	local $/;
	open my $fh, '<', "$FindBin::Bin/../public/js/music.js" or die $!;
	<$fh>;
};

my ($next_track) = $js =~ /(function nextTrack\(\) \{.*?\n\})/s;
ok($next_track, 'nextTrack is found');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 6 unless length $node;
	skip 'nextTrack was not found', 6 unless $next_track;

	# The buffer splice and a person's Next call nextTrack while the last row
	# is still at the head of the queue; Repeat must refill there, not only in
	# onended, which shifts the row off before it checks for an empty queue.
	my $code = <<'JS';
var repeat = 'on';
var paused = false;
var took = [];
var disposed = false;
var media = false;
var tree = { songs: [], past_songs: [], all_songs: [], current_track: 'last', sound: { pause: function() { paused = true; } } };
function musicPlaySessionStop() {}
function musicZeroStop() {}
function musicGaplessRetireStop() {}
function musicPick() { return { attr: function() { return repeat; }, removeClass: function() {} }; }
function musicGaplessTake(head) { took.push(head ? head.file : ''); return true; }
function musicGaplessDispose() { disposed = true; }
function mediaMaker() { media = true; }
function musicKeepalive() {}
function musicWindowAnyPlaying() { return true; }
var musicGapless = { crossWant: 0 };
JS
	$code .= $next_track . "\n" . <<'JS';
function reset(songs, past, all, on) {
  tree.songs = songs.slice();
  tree.past_songs = past.slice();
  tree.all_songs = all.slice();
  tree.current_track = songs.length ? songs[0].file : '';
  repeat = on; paused = false; took = []; disposed = false; media = false;
}
function state() {
  return { songs: tree.songs.map(function(s) { return s.file; }), past: tree.past_songs.map(function(s) { return s.file; }), took: took, paused: paused, disposed: disposed, media: media };
}
reset([{file:'last'}], [{file:'one'},{file:'two'}], [{file:'one'},{file:'two'},{file:'last'}], 'on');
nextTrack();
console.log(JSON.stringify(state()));
reset([{file:'last'}], [{file:'one'}], [{file:'one'},{file:'last'}], 'off');
nextTrack();
console.log(JSON.stringify(state()));
JS
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/repeat-wrap.js";
	open my $fh, '>', $tmp or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	my $wrapped = eval { decode_json($out[0] // '') } || {};
	my $stopped = eval { decode_json($out[1] // '') } || {};
	if (!%{$wrapped} || !%{$stopped}) { diag("node said: $_") for @out; }

	is_deeply($wrapped->{songs}, ['one', 'two', 'last'],
		'Repeat wraps the last track back to the top of the queue');
	is_deeply($wrapped->{past}, [],
		'and clears the past so Previous cannot walk into the old run');
	is_deeply($wrapped->{took}, ['last'],
		'the preloaded first track is adopted as the successor');
	ok(!$wrapped->{paused} && !$wrapped->{disposed},
		'the queue is not stopped when Repeat wraps it');
	is_deeply($stopped->{songs}, [],
		'with Repeat off the queue still empties at the last track');
	ok($stopped->{paused} && $stopped->{disposed},
		'and the player stops with Repeat off');
}

like($js, qr/var musicGapless = \{[^}]*seam: 0\.06/s,
	'the preload state carries the seam length');

like($js, qr/function musicGaplessUrl\(song\) \{[\s\S]*?return url \+ '&ahead=1';/,
	'the preload asks /play for a fixed Range and leaves Srv alone');

like($js, qr/musicPick\('\.music_repeat'\)\.attr\('enabled'\) == 'on' && tree\.all_songs/,
	'Repeat wraps the preload back to the top of the queue');

like($js, qr/current\.type != 'audio' \|\| !next \|\| next\.type != 'audio'/,
	'only an audio track preloads an audio successor');

like($js, qr/source\.cloneNode\(false\)[\s\S]*?el\.removeAttribute\('autoplay'\);[\s\S]*?el\.preload = 'auto';/,
	'the preloaded element is a hidden copy that never autoplays');

like($js, qr/el\.id = 'music_gapless_next';[\s\S]*?host\.appendChild\(el\)/,
	'the preload stays in the window so every engine buffers it');

like($js, qr/var track = old\.querySelector \? old\.querySelector\('track'\) : null;[\s\S]*?el\.appendChild\(track\)/,
	'the subtitle track moves to the promoted element');

like($js, qr/el\.src = musicGapless\.url; el\.load\(\);/,
	'the successor fills its buffer before it is needed');

like($js, qr/if \(remaining <= musicGapless\.seam\) \{ nextTrack\(\); \}/,
	'the unbuffered fallback still hands the queue on at the seam');

like($js, qr/var over = Math\.max\(musicGapless\.overlap, music_crossfade \|\| 0\);[\s\S]*?musicGaplessCrossStart\(Math\.max\(musicGapless\.overlap, Math\.min\(over, remaining\)\)\);/,
	'the tick starts the overlap just before the end');

like($js, qr/crossWant: 0, overlap: 0\.15, retiring: null/,
	'the player keeps the overlap state');

like($js, qr/function musicGaplessCrossStart\(seconds\) \{[\s\S]*?musicGapless\.crossWant = Math\.max\(musicGapless\.overlap, seconds \|\| 0\);\s*nextTrack\(\);/,
	'a cross start advances the queue through the ordinary next track');

like($js, qr/function musicGaplessFade\(old, seconds\) \{[\s\S]*?old\.volume = musicGapless\.retireVol \* \(1 - p\);/,
	'the old element fades under the new one');

like($js, qr/if \(!over && !zero_promote\) \{ try \{ old\.pause\(\); \} catch \(e\) \{\} \}/,
	'the ordinary path pauses the old element, but a gapless promotion does not');

like($js, qr/old\.parentNode\.insertBefore\(el, old\);/,
	'a crossfade keeps the old element in front of the new one');

like($js, qr/try \{ old\.style\.display = 'none'; \} catch \(e\) \{\}/,
	'the old element stays hidden while it fades');

like($js, qr/if \(old\.parentNode\) \{ old\.parentNode\.removeChild\(old\); \}/,
	'the faded element leaves the document when the fade ends');

like($js, qr/if \(over\) \{ musicGaplessFade\(old, over\); \}/,
	'the overlap starts after the new element is adopted');

like($js, qr/function musicGaplessRetireStop\(\) \{[\s\S]*?try \{ old\.pause\(\); \} catch \(e\) \{\}/,
	'a pause, seek or new load can stop the faded tail');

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

like($js, qr/var music_crossfade = 0;/,
	'the player holds the crossfade length');

like($js, qr/function musicCrossfadeRead\(\) \{[\s\S]*?music_crossfade_max/,
	'the slider reads back into the crossfade length');

like($js, qr/setting: 'crossfade', value: music_crossfade/,
	'the slider saves the crossfade setting');

like($js, qr/var cross_attr = parseFloat\(musicPick\('#music'\)\.attr\('crossfade'\)\);/,
	'a restored window takes the saved crossfade');

like($js, qr/if \(setting == 'crossfade'\) \{[\s\S]*?music_crossfade_max/,
	'a controller can set the crossfade');

like($js, qr/var cross = !!\(typeof musicGapless != 'undefined' && musicGapless\.retiring[\s\S]*?musicVisual\.retireSource = musicVisual\.source;/,
	'a crossfade keeps the old graph source beside the new one');

like($js, qr/node\.connect\(gain\);\s*gain\.connect\(musicVisual\.compressor\);/,
	'each source has its own gain in front of the compressor');

like($js, qr/if \(musicGapless\.fadeGain\) \{[\s\S]*?musicGapless\.fadeGain\.gain\.value = musicGapless\.fadeGainBase \* \(1 - p\);/,
	'the old source gain fades under the new one');

like($js, qr/musicVisual\.retireSource\) \{ try \{ musicVisual\.retireSource\.disconnect\(\); \}/,
	'the retired source leaves the graph when the fade ends');

# The crossfade used to promote the next element and then capture it into the
# shared graph on its onplaying, i.e. while it was already playing. Taking a
# playing element into Web Audio moves its audio mid-stream and left a measured
# gap at the junction. The promoted element is now captured while it is still
# paused, before mediaMaker plays it, so the new source is connected before its
# first sample and the old source (moved to retireSource/retireGain) keeps
# playing under the fade. The onplaying capture then finds the source in place.
# (The buffer crossfade supersedes this fallback when a decoded buffer is ready.)
like($js, qr/if \(!buffer_cross && over && typeof musicAudioGraph == 'function' && musicGraphWanted\(\)\s*&& typeof musicVisual != 'undefined' && musicVisual\s*&& musicVisual\.el === old && musicVisual\.source\) \{\s*try \{ musicAudioGraph\(\); \} catch \(e\) \{\}/s,
	'the promoted element is captured while it is still paused');

like($js, qr/if \(over\) \{ musicGapless\.retiring = old; \}[\s\S]*?typeof musicAudioGraph == 'function'[\s\S]*?musicAudioGraph\(\); \} catch[\s\S]*?musicVolumeApply\(\);\s*mediaMaker\(\{ method: 'gapless' \}\);[\s\S]*?musicGaplessFade\(old, over\)/,
	'the capture happens before the new element plays and the fade starts');

like($js, qr/musicVisual\.el === old && musicVisual\.sourceGain\)\s*\? musicVisual\.sourceGain\s*:\s*\(\(typeof musicVisual != 'undefined' && musicVisual && musicVisual\.retireGain\) \? musicVisual\.retireGain : null\)/,
	'the fade uses the retired source gain once the new one carries the graph');

like($js, qr/if \(!musicNativeVideoWanted\(\) && \(musicVisual\.el !== el \|\| !musicVisual\.source\)\)/,
	'an element already carrying the graph is not captured a second time');

like($js, qr/if \(musicGraphWanted\(\)\) \{ musicAudioGraph\(\); \}/,
	'onplaying still finishes a graph that was not captured early');

done_testing();

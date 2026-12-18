# tests-for: public/js/music.js templates/apps/video/style.html.ep
# covers:    The Phase 2 Music MSE overlay: the /manager/music/video/mse
#            socket, the hello/seek/stop wire shapes, the muted overlay copied
#            from #video's class and inline style (without the enhancement
#            filters), the stream-start anchor that releases the sound and the
#            picture together, the 40 ms jitter correction on the muted
#            picture, the in-place seek control, the fallback teardown, and the
#            untouched remote /manager/music/video?browser=1 path. The browser
#            half runs in node when node is present; the static checks always
#            run. A reset that is not a teardown holds the presented frame as the
#            overlay's poster, so a reconnect or seek cannot reveal the blank #video;
#            a seek whose own capture is empty holds the last good frame instead.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $js = read_file("$root/public/js/music.js");
my $style = read_file("$root/templates/apps/video/style.html.ep");

# The implementation is one marked region so the node harness can run exactly
# it; it is still one script in the browser, in music.js's own scope.
my ($mse) = $js =~ m!(// ---- the Music picture over MSE.*?)(?=function musicVideoStart\()!s;
ok(defined $mse && length $mse, 'the Music MSE block is present and marked');
$mse = '' unless defined $mse;

# --- the wire contract ------------------------------------------------------
like($mse, qr{'/manager/music/video/mse'}, 'the route is /manager/music/video/mse');
like($mse, qr/MUSIC_MSE_CODEC\s*=\s*'avc1\.42C01F'/, 'the default codec is the engine\'s avc1.42C01F');
like($mse, qr/window\.MediaSource\s*&&\s*window\.MediaSource\.isTypeSupported/,
	'the browser is asked whether it can decode the codec');
like($mse, qr{MediaSource\.isTypeSupported\(musicVideoMseMime\(codec, audio, container\)\)},
	'the support probe uses the full fMP4 MIME');
like($mse, qr{function musicVideoMseMime\(codec, audio, container\)}, 'the MIME helper is defined');
like($mse, qr{type \+ '; codecs="' \+ list \+ '"'},
	'the MIME helper builds the full type addSourceBuffer needs');
like($mse, qr/if \(audio\) \{ list \+= ', ' \+ audio; \}/,
	'the video+audio codecs share one list');
like($mse, qr/audio_codec: d\.audio_codec|m\.audio = d\.audio_codec/, 'the stream reply carries the audio codec');
like($mse, qr/type: 'hello'/, 'the client sends a hello');
for my $key (qw(file time playing rate width height fps quality enhance)) {
	like($mse, qr/\b\Q$key\E:/, "the hello carries $key");
}
like($mse, qr/musicVideoMseControl\('stop'\)/, 'stop is a control message');
like($mse, qr/var d = \{ type: 'control', action: action \};/, 'controls use the documented type/action shape');

# --- the overlay ------------------------------------------------------------
like($mse, qr/o\.id = 'music_video_mse'/, 'the overlay has the music_video_mse id');
like($mse, qr/o = document\.createElement\('video'\)/, 'the overlay is a video element');
like($mse, qr/v\.parentNode\.insertBefore\(o, v\.nextSibling\)/,
	'it is inserted immediately after the original #video');
like($mse, qr/setAttribute\('muted'/, 'it is muted');
like($mse, qr/setAttribute\('playsinline'/, 'it plays inline');
like($mse, qr/setAttribute\('webkit-playsinline'/, 'including the WebKit spelling');
like($mse, qr/c == 'music_video_enhanced' \|\| c == 'music_video_sharp'/,
	'the enhancement classes are stripped from the copy');
like($mse, qr/m\.overlay\.setAttribute\('class', musicVideoMseClass\(v\)\)/,
	'it copies the original class without the enhancement filters');
like($mse, qr/style \+= 'pointer-events:none;'/, 'it passes pointers through to the controls');
like($mse, qr/style \+= 'opacity:0;visibility:hidden;background:transparent;'/,
	'it stays hidden, with no black cover, until a frame is revealed');
like($mse, qr/style \+= 'background:#000;'/, 'the revealed overlay paints its own black behind the frame');
like($mse, qr/MUSIC_MSE_LAYOUT_ATTRS = \['theatre_mode'\]/, 'the layout mirrors theatre_mode');
like($mse, qr/attributeFilter: \['style', 'class', 'theatre_mode'\]/,
	'a MutationObserver follows every dress change on #video');
like($mse, qr/m\.observer\.disconnect\(\)/, 'teardown disconnects the observer');
like($mse, qr/function musicVideoMseWatchWind\(v\)/,
	'a second observer follows the window frame itself');
like($mse, qr/m\.wind_observer\.observe\(wind, \{ attributes: true, attributeFilter: \['style', 'class'\] \}\)/,
	'so a dragged or resized window re-lays the overlay');
like($mse, qr/m\.wind_observer\.disconnect\(\)/,
	'and the frame observer is torn down with the overlay');
like($mse, qr/document\.addEventListener\('scroll', musicVideoMseLayout, true\)/,
	'a scrolled page re-lays the overlay too');
like($mse, qr/musicVideoMseWatchWind\(v\);\s*\n\s*musicVideoMseLayout\(\);/,
	'every overlay layout starts the frame observer');
like($mse, qr/getBoundingClientRect\(\)/, 'the layout can fall back to the measured box');
like($mse, qr/var zoom_o = \(o\.offsetWidth > 0 && or\.width > 0\) \? \(or\.width \/ o\.offsetWidth\) : 1;/,
	'the pin measures the overlay own window zoom from its rect over its layout box');
like($mse, qr/\(parent\.clientLeft \|\| 0\) \* zoom_p\) \/ zoom_o/,
	'and scales the parent border back by the parent zoom before dividing');
like($mse, qr/'width:' \+ \(vr\.width \/ zoom_o\) \+ 'px;height:' \+ \(vr\.height \/ zoom_o\)/,
	'and sizes the pin in the overlay own lengths, not viewport pixels');
unlike($mse, qr/left:' \+ \(vr\.left - pr\.left - \(parent\.clientLeft/,
	'no pin path still applies the raw rect difference inside a zoomed window');
like($style, qr/#<%= \$miss %>_position_preview,\s*\n\s*#<%= \$miss %>_position_preview_info \{\s*\n\s*z-index: 1400;/,
	'the seek preview and its label sit over the corner thumbnail (1200) and the subtitle overlay (1300)');

# --- the renderer's own frame census ----------------------------------------
like($mse, qr/typeof o\.requestVideoFrameCallback !== 'function'/,
	'the per-frame census is skipped when the browser has no rVFC');
like($mse, qr/function musicVideoMsePresentWatch\(\)/, 'a watcher registers the callback once per overlay');
like($mse, qr/musicVideoMsePresentFrame\(meta, now\)/, 'each presented frame is counted');
like($mse, qr/if \(Math\.abs\(d\) < 0\.0005\) \{ m\.rvfc_dup/, 'a repeated mediaTime counts as a duplicate');
like($mse, qr/else if \(d < -0\.0005\) \{ m\.rvfc_back/, 'a backward mediaTime counts as a reorder');
like($mse, qr/else if \(d > step \* 1\.5\)/, 'a jump wider than a frame counts as a skip');
like($mse, qr/\+ ' rvfc=' \+ \(m\.rvfc_n \|\| 0\)/, 'the tick line carries the census');
like($mse, qr/m\.rvfc_last = null;/, 'a reset clears the previous mediaTime');
like($mse, qr/musicVideoMsePresentWatch\(\);/, 'the overlay registers the census');

# --- the end race -------------------------------------------------------------
like($mse, qr/m\.end_pending = true;/, 'the end is held pending rather than dropped');
like($mse, qr/function musicVideoMseMaybeEnd\(\)/, 'a maybe-end retries it from the safe edges');
like($mse, qr/if \(m\.sb && m\.sb\.updating\) \{ return; \}/, 'and waits while the SourceBuffer is updating');
like($mse, qr/function musicVideoMseEndArm\(\)/, 'a fallback is armed after a successful end');
like($mse, qr/function musicVideoMseFinished\(\)/, 'one guard advances the queue');
like($mse, qr/if \(m\.end_advanced\) \{ return; \}/, 'and refuses a second advance');
like($mse, qr/var MUSIC_MSE_END_FALLBACK_MS = 3000;/, 'the fallback waits a bounded three seconds');
like($mse, qr/prior_file && prior_file === file/, 'Start reads a live clock only from the same file');
like($mse, qr/if \(m\.file && m\.file !== song_file\)/, 'a reconnect across a track change starts the new row');
like($mse, qr/m\.end_pending \|\| m\.end_advanced \|\| m\.end_timer != null/,
	'a stalled tail does not race the armed end');
like($mse, qr/new window\.MediaSource\(\)/, 'a MediaSource is created');
like($mse, qr/addEventListener\('sourceopen'/, 'the source buffer waits for sourceopen');
like($mse, qr/ms\.addSourceBuffer\(m\.mime\)/,
	'the SourceBuffer uses the full video+audio MIME, not the bare codec');
like($mse, qr/sb\.mode = 'segments'/, 'the SourceBuffer appends segments');
like($mse, qr/sb\.timestampOffset = m\.start \|\| 0/, 'the SourceBuffer is shifted onto the song clock');
like($mse, qr/m\.sb\.appendBuffer\(chunk\)/, 'binary chunks are appended');
like($mse, qr/typeof e\.data === 'string'/, 'text frames are JSON and binary frames are media');
like($mse, qr/function musicVideoMseEndStream/, 'the stream has its own end');
like($mse, qr/m\.ms\.endOfStream\(\)/, 'endOfStream is called only on a real end');

# --- the clock and the stream-start anchor ---------------------------------
like($mse, qr/!m\.anchored/, 'the picture is held until the stream is anchored');
like($mse, qr/function musicVideoMseAnchor\(\)/, 'there is a stream-start anchor');
like($mse, qr/m\.resume = m\.primary/, 'the stream reply resumes what the person was playing');
like($mse, qr/!!\(v && !v\.paused && !v\.ended\)/, 'and #video\'s play state in the browser paths');
like($mse, qr/clock\.currentTime = t/, 'the anchor places the media at the stream start');
like($mse, qr/m\.overlay\.currentTime = t/, 'and the picture on the same start');
like($mse, qr/if \(m\.anchoring && Math\.abs\(\(v\.currentTime \|\| 0\) - \(m\.anchor_time \|\| 0\)\) <= MUSIC_MSE_SEEK_EPSILON\)/,
	'the anchor\'s own seek is not mistaken for a person\'s seek');
like($mse, qr/m\.anchor_time = t;/, 'the anchor records the frame time it used');
like($mse, qr/function musicVideoMseStartTime\(\)/, 'a helper finds the buffered start');
like($mse, qr/if \(b && b\.length > 0\) \{ return b\.start\(0\); \}/,
	'it reads the first buffered range, not the requested start');
like($mse, qr/function musicVideoMseSeekToBuffered\(\)/, 'a helper parks the picture on the data');
like($mse, qr/m\.overlay\.currentTime = at;/, 'the picture is moved onto the buffered start');
like($mse, qr/function musicVideoMseAnchorIfReady\(\)/, 'the anchor runs only when a frame is ready');
like($mse, qr/m\.sb\.addEventListener\('updateend', parkUntilLanded\);/,
	'the fresh source parks at the stream start on the first landed fragment (WebKitGTK no-ops an early park)');
like($mse, qr/var webkit_gtk =/, 'WebKitGTK claims are never trusted for the browser paths');
like($mse, qr/var full_play = !webkit_gtk/, 'full_play is off there');
like($mse, qr/rs=' \+ rs/, 'the tick names readyState, paused, rate, anchored and held');
like($mse, qr/musicVideoMseLog\._beaconAt/, 'the bounds log also beacons to the Manager (no console signal in WebKitGTK >= 2.52)');
like($mse, qr|/manager/music/mse_log|, 'to the mse_log route');
my $mse_route = read_file("$root/perl/Music/03_remote_video.pl");
like($mse_route, qr|/manager/music/mse_log|, 'the Manager appends beaconed lines to mse.log');
like($mse_route, qr/my \$printed = print \$fh/, 'the beacon print is its own statement (the ternary form wrote a bare 1)');
like($mse, qr/Math\.abs\(diff\) > 0\.04/, 'jitter beyond 40 ms is corrected');
like($mse, qr/m\.overlay\.playbackRate = base \* \(diff < 0 \? 1\.05 : 0\.95\)/,
	'the jitter correction nudges the muted picture, never the sound');
like($mse, qr/Math\.abs\(diff\) > 0\.5/, 'a real desync is rebased, not nudged');
like($mse, qr/m\.overlay\.playbackRate = base/, 'the rate is mirrored');
like($mse, qr/try \{ m\.overlay\.pause\(\); \}/, 'pause is mirrored');
like($mse, qr/m\.original\.play\(\)/, 'the held sound is released with the picture in the browser paths');
like($mse, qr/musicVideoMseSync\(true\)/, 'a reset syncs directly');

# --- the hold watchdog is a safety net -------------------------------------
like($mse, qr/MUSIC_MSE_HOLD_LIMIT_MS = 5000/, 'the hold watchdog limit is 5 s');
like($mse, qr/function musicVideoMseHoldWatch\(\)/, 'a hold watchdog is defined');
like($mse, qr/function musicVideoMseHoldCancel\(\)/, 'and it can be cancelled');
like($mse, qr/m\.hold_timer = setTimeout\(function\(\) \{/, 'the watchdog is a one-shot timer');
like($mse, qr/if \(m\.active && m\.held && !m\.anchored\) \{ musicVideoMseStop\(\); \}/,
	'it falls back to the ordinary player when the hold never clears');
like($mse, qr/musicVideoMseHoldWatch\(\);/, 'a held stream reply arms the watchdog');
like($mse, qr/musicVideoMseHoldCancel\(\);/, 'an anchor, a stop or a fresh source cancels it');

# --- seek and fallback ------------------------------------------------------
like($mse, qr/function musicVideoMseSeek\(target\)/, 'the seek has one entry point');
like($mse, qr/h\.seeking = function\(\) \{/,
	'a person\'s seek fires on `seeking`, before the element\'s own seek finishes');
like($mse, qr/h\.seeked = function\(\) \{/, '`seeked` is a confirmation, not the only trigger');
like($mse, qr/MUSIC_MSE_SEEK_EPSILON\s*=\s*0\.1/, 'a small seek epsilon is defined');
like($mse, qr/m\.seek_target !== null && Math\.abs\(target - m\.seek_target\) <= MUSIC_MSE_SEEK_EPSILON/,
	'a repeated target within the epsilon is not a second engine seek');
like($mse, qr/m\.seek_target = target;/, 'the engine seek records its target');
like($mse, qr/m\.seek_target = t;/, 'the anchor records the target it parked on');
like($mse, qr/musicVideoMseControl\('seek', \{ time: target \}\)/,
	'a seek is an in-place control message, not a reconnect');
like($mse, qr/target = \(v && v\.currentTime\) \|\| 0;/, 'without an explicit target it reads the element\'s current time');
like($mse, qr/if \(typeof target === 'number' && isFinite\(target\)\)/,
	'an explicit intended second is used as-is, never read back from a clamped clock');
like($mse, qr/if \(d\.type == 'replanned'\) \{/,
	'a replanned reply is handled without touching the source buffer');
like($mse, qr/m\.replan_sync = true;\s*\n\s*musicVideoMseSync\(true\);/, 'a replanned reply rebases the muted picture');
like($mse, qr/if \(m\.replan_sync\) \{ m\.replan_sync = false; musicVideoMseSync\(true\); \}/,
	'and the first rebuilt fragment rebases again');
like($mse, qr/if \(ws && ws\.readyState == 1\) \{/, 'the live socket is kept for the seek');
like($mse, qr/m\.awaiting = true;/, 'the replaced run\'s bytes are dropped while awaiting');
like($mse, qr/if \(!m\.active \|\| !data \|\| m\.awaiting\) \{ return; \}/,
	'stale bytes are never appended to the fresh source');
like($mse, qr/musicVideoMseResetSource\(\)/, 'the source buffer is rebuilt on the new start');
like($mse, qr/function musicVideoMseRememberFrame\(\)/, 'a reveal remembers the last good frame');
like($mse, qr/if \(!m\.freeze && m\.last_frame\) \{ m\.freeze = m\.last_frame; \}/,
	'a reset whose own capture fails falls back to that frame');
like($mse, qr/if \(ws\) \{ try \{ ws\.close\(\); \} catch \(e\) \{\} \}/,
	'a missing socket still takes the full reconnect');
like($mse, qr/musicVideoMseConnect\(\)/, 'the fallback reconnects');
like($mse, qr/if \(d\.type == 'error'\) \{[\s\S]{0,300}?musicVideoMseReconnect\(\);/, 'a server error reconnects');
like($js, qr/var plan = \(typeof musicVideoFxPlan == 'function'\) \? musicVideoFxPlan\(\) : null;/,
	'an fx change on a live run builds the plan object');
like($js, qr/plan\.time = at;/,
	'and carries the live playhead so a rebind resumes there');
like($js, qr/musicVideoMseControl\('replan', plan\)/,
	'the live replan sends that plan');
like($js, qr/if \(m\.started && ws && ws\.readyState == 1\) \{[\s\S]*?musicVideoMseControl\('replan'/,
	'the live replan path does not stop or start the engine');
like($js, qr/if \(m\.ms && d\.stream && d\.stream != m\.stream\) \{[\s\S]*?musicVideoMseResetSource\(\);\s*\}/,
	'a stream naming a new run resets the source buffer (a rebind fallback)');
like($mse, qr/ws\.onerror = function\(\) \{ if \(m\.ws === ws\) \{ m\.ws = null; musicVideoMseReconnect\(\); \}/,
	'a socket error falls back');
like($mse, qr/ws\.onclose = function\(\) \{ if \(m\.ws === ws\) \{ m\.ws = null; musicVideoMseReconnect\(\); \}/,
	'a socket close falls back');
like($mse, qr/m\.overlay\.parentNode\.removeChild\(m\.overlay\)/, 'the overlay is removed on fallback/stop');

# --- the bounds are bytes, not only fragments; the night is logged ----------
like($js, qr/var MUSIC_MSE_KEEP = 20;/, 'the played tail is 20 s');
like($js, qr/var MUSIC_MSE_QUEUE_MAX = 90;/, 'the queue is capped at 90 fragments');
like($js, qr/\(m\.sb && queued > MUSIC_MSE_QUEUE_MAX\)/,
	'the fragment cap only counts once appends are live (no pre-source-open startup drops)');
like($js, qr/var MUSIC_MSE_QUEUE_BYTES = 48 \* 1024 \* 1024;/, 'and at 48 MB');
like($js, qr/var MUSIC_MSE_BUFFER_MAX = 60;/, 'the buffered ceiling is 60 s');
like($js, qr/m\.queue_bytes = \(m\.queue_bytes \|\| 0\) \+/, 'the queue counts bytes as it fills');
like($js, qr/m\.queue_bytes = Math\.max\(0,/, 'and subtracts them as it appends');
like($js, qr/musicVideoMseLog\('reset/, 'a reset records the run it dropped');
like($js, qr/musicVideoMseLog\('(bound|drop)/, 'a bound/drop records the span and queue');
like($js, qr/musicVideoMseLogTick\(\)/, 'and a periodic tick records the live window');
like($js, qr/jawnos-mse:/, 'under the MSE log prefix');
like($js, qr/getVideoPlaybackQuality/, 'the tick reads the renderer frame quality');
like($js, qr/dv=' \+ dv \+ ' tv=' \+ tv/, 'and logs dropped and total frames');
like($js, qr/musicVideoMseSongKey/, 'the track identity is part of the run');
like($js, qr/m\.song = song_key;/, 'and a new row resets the source');

# --- start only when it makes sense ----------------------------------------
like($mse, qr/tree\.songs\[0\]\.type != 'video'/, 'only a video song starts the overlay');
like($mse, qr/if \(!musicVideoMseSupported\(\)\) \{ return; \}/,
	'no MediaSource or codec means no overlay');

# --- the existing paths -----------------------------------------------------
like($js, qr/musicVideoMseStart\(\);.*?musicVideoMseMaybeStart\(\);.*?if \(!v\.videoWidth \|\| !v\.videoHeight\)/s,
	'MSE starts before the dimensions early return, so the probe can decide');
like($js, qr/if \(!v\.videoWidth \|\| !v\.videoHeight\) \{.*?musicVideoMachinesLoad\(/s,
	'the remote program stays behind the known-dimensions check');
like($js, qr/musicVideoMseStartRun\(\)/, 'a helper sends the one start control');
like($mse, qr/if \(!ws \|\| ws\.readyState != 1\) \{ m\.start_pending = true; return; \}/,
	'a start on a closed socket arms a pending retry');
like($mse, qr/ws\.send\(JSON\.stringify\(hello\)\);[\s\S]*?musicVideoMseMaybeStart\(\);/, 'and ws.onopen releases a pending start');
like($mse, qr/var engine_only = !!\(song && typeof musicEngineOnlyFile == 'function'/, 'MaybeStart knows an engine-only row');
like($mse, qr/var blank = !!\(v && v\.getAttribute && !v\.getAttribute\('src'\)\);/, 'and treats its blank parked element as ready');
like($mse, qr/var ready = !!m\.primary \|\| \(engine_only && blank\)/, 'a primary run is ready without #video metadata, and a blank engine-only row too');
unlike($mse, qr/o\.setAttribute\('autoplay', ''\)/, 'the overlay is not created autoplaying');
unlike($mse, qr/m\.overlay\.setAttribute\('autoplay'/, 'a playing run never autoplays ahead of the anchor');
like($mse, qr/try \{ m\.overlay\.pause\(\); \} catch \(e\) \{\}/, 'the stream reply parks the overlay for the anchor');
like($mse, qr/m\.overlay\.removeAttribute\('autoplay'\)/, 'a paused restore removes it');
like($mse, qr/else \{\s*\/\/ A paused restore must hold its frame[\s\S]*?m\.overlay\.pause\(\)/, 'and the anchor keeps the paused frame parked');
like($mse, qr/else \{\s*\/\/ A paused restore must hold its frame[\s\S]*?musicVideoMseTransport\('pause'/, 'and a paused restore idles the engine too');
like($mse, qr/if \(d\.type == 'probe'\)/, 'the client handles the capability probe');
like($mse, qr/if \(!d\.video_codec\) \{ musicVideoMseStop\(\); return; \}/,
	'an audio-only probe stops the overlay');
like($mse, qr/function musicVideoMseCodecOf\(mime\)/,
	'a helper reads a codec out of a probe MIME');
ok(index($mse, 'var full_play = !webkit_gtk') >= 0,
	'full_play asks whether the browser plays the file whole');
ok(index($mse, "v.canPlayType(full_mime) !== ''") >= 0,
	'full_play is canPlayType on the combined MIME');
like($mse, qr/v\.canPlayType\(d\.audio_mime\) !== ''/,
	'the probe asks whether the browser plays the audio');
ok(index($mse, 'var demuxable = /^(?:mp4|webm|mov)$/i.test') >= 0,
	'only mp4/webm/mov are demuxable for the muted-picture path');
like($mse, qr/MUSIC_MSE_START_LIMIT_MS = 5000/, 'a deferred start gives up after 5 s');
like($mse, qr/function musicVideoMseRequestStart\(\)/, 'the probe defers its start pending metadata');
like($mse, qr/function musicVideoMseMaybeStart\(\)/, 'a helper starts only once the original has metadata');
like($mse, qr/v\.readyState \|\| 0\) >= 1 \|\| \(isFinite\(v\.duration\)/,
	'readiness is a nonzero readyState or a real duration');
like($js, qr/musicVideoMseMaybeStart\(\);/, 'a metadata re-entry releases a pending start');
like($js, qr/if \(!enabled\.length\) \{ musicVideoRemoteStop\(\)/,
	'a start with no remote output tears down only the remote program');
like($js, qr/function musicVideoStop\(\) \{\s*musicVideoRemoteStop\(\);.*?musicVideoMseStop\(\);.*?musicVideoEmbedSync\(\);\s*\}/s,
	'the full stop ends both programs and forgets the native child');
like($js, qr{/manager/music/video\?browser=1}, 'the remote program route is unchanged');
like($js, qr/function musicVideoOpen\(v, machines\)/, 'the remote open is unchanged');
like($js, qr/function musicVideoMachinesLoad\(cb\)/, 'the remote machine load is unchanged');

# --- pause idles the engine; the overlay keeps its frame --------------------
like($mse, qr/function musicVideoMseTransport\(action, forced\) \{/, 'a transport helper exists');
like($mse, qr/if \(!m\.active \|\| !m\.started\) \{ return; \}/,
	'only a live, settled run takes a transport control');
like($mse, qr/if \(action == 'pause' && !forced && \(m\.awaiting \|\| !m\.anchored\)\) \{ return; \}/,
	'a pause waits for the anchor, while a resume may wake a run that has not drawn one');
like($mse, qr/musicVideoMseTransport\('pause'\)/, 'pause idles the engine');
like($mse, qr/musicVideoMseTransport\('resume'\)/, 'play resumes it');
like($mse, qr/musicVideoMseControl\(action, \{\s*time: m\.anchored \?/,
	'and the paused second rides the control');

# --- a play asks whether the engine run is still there ---------------------
like($mse, qr/function musicVideoMseState\(cb\)/, 'a liveness ask exists');
like($mse, qr/function musicVideoMsePlayCheck\(at\)/, 'and a play path that uses it');
like($mse, qr/var MUSIC_MSE_STATE_LIMIT_MS = 900;/, 'a dead socket is reported inside a short window');
like($mse, qr/musicVideoMseControl\('state', \{ seq: seq \}\)/, 'the ask carries a sequence');
like($mse, qr/if \(d\.type == 'state'\) \{/, 'the client handles the state reply');
like($mse, qr/d\.running && d\.started && d\.owner && d\.stream_sink/,
	'only a running, owned, stream-sink run is alive');
like($mse, qr/String\(d\.stream\) === String\(m\.stream\)/, 'and only for the stream on screen');
like($mse, qr/musicVideoMseCloseSocket\(false\);/, 'a dead socket is closed before the rebuild');

# --- a sleep/wake re-checks the engine, never a paused picture --------------
like($mse, qr/var MUSIC_MSE_WAKE_GAP_MS = 4000;/, 'a wall-clock gap marks a sleep/wake');
like($mse, qr/var MUSIC_MSE_WAKE_COOLDOWN_MS = 3000;/, 'a wake re-check has a cooldown');
like($mse, qr/function musicVideoWakeCheck\(trigger\)/, 'the wake decision is one function');
like($mse, qr/if \(!m \|\| \(!music_video_want_play && !m\.auto_paused\)\) \{ return false; \}/,
	'the wake resumes for a play intent or an automatic pause');
like($mse, qr/var MUSIC_VIDEO_USER_PAUSE_MS = 2000;/, 'a user-pause mark has a short life');
like($mse, qr/function musicVideoUserPauseMark\(\)/, 'the transport can mark a real user pause');
like($mse, qr/function musicVideoUserPauseTake\(\)/, 'the pause handler consumes the mark');
like($mse, qr/function musicVideoUserPauseClear\(\)/, 'a real play can clear the mark');
like($mse, qr/oh\.play = function\(\) \{[\s\S]*?musicVideoUserPauseClear\(\);/, 'the overlay play clears the user-pause mark');
like($js, qr/musicVideoUserPauseClear\(\);/, 'the transport play clears the user-pause mark');
like($mse, qr/var user_pause = musicVideoUserPauseTake\(\);/, 'a user pause is told apart from an automatic one');
like($mse, qr/musicVideoMseTransport\('pause', user_pause\)/, 'the person\'s pause tells the transport it is not the reset\'s');
like($mse, qr/musicVideoMseTransport\('pause', true\)/, 'and a pause during a reset still idles the engine');
like($mse, qr/time: m\.anchored \? \(\(m\.overlay && m\.overlay\.currentTime\) \|\| 0\) : \(m\.playhead \|\| m\.start \|\| 0\)/, 'the paused second falls back to the remembered playhead');
like($mse, qr/m\.auto_paused = !!music_video_want_play;/, 'an automatic pause keeps the play intent');
like($js, qr/if \(typeof musicVideoUserPauseMark == 'function'\) \{ musicVideoUserPauseMark\(\); \}/,
	'the transport marks a user pause before it pauses');
like($mse, qr/if \(m\.active\) \{[\s\S]*?musicVideoMsePlayCheck\(at\)/,
	'and reuses the play liveness/rebuild path');
like($mse, qr/musicVideoEngineResumeNeeded\(\)\) \{[\s\S]*?musicVideoMseStart\(\);/,
	'a run released while asleep is started again');
like($mse, qr/last_tick && now - m\.last_tick >= MUSIC_MSE_WAKE_GAP_MS/,
	'the stall poll notices the clock jump');
like($mse, qr/addEventListener\('visibilitychange'/, 'a visible page is a secondary trigger');
like($mse, qr/addEventListener\('pageshow'/, 'pageshow is a secondary trigger');
like($mse, qr/addEventListener\('focus'/, 'focus is a secondary trigger');
like($mse, qr/addEventListener\('online'/, 'online is a secondary trigger');
like($mse, qr/if \(kind != 'visibility' && kind != 'pageshow'\)/,
	'focus and online only re-check after a clock jump');
like($mse, qr/if \(typeof document != 'undefined' && document\.hidden\) \{ return false; \}/,
	'a hidden page never resumes');

# --- the stylesheet ---------------------------------------------------------
like($style, qr/#music_video_mse \{[^}]*position:\s*absolute[^}]*object-fit:\s*contain[^}]*background:\s*#000[^}]*pointer-events:\s*none/s,
	'the stylesheet gives the overlay the picture geometry');

# --- the browser half in node ----------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if (!$node || !-x $node) {
	SKIP: { skip 'node is not available to exercise the MSE overlay', 1; }
}
elsif (!$mse) {
	fail('the MSE block can be extracted for the node harness');
}
else {
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);

	print $fh <<'JS';
// --- a tiny DOM, MediaSource and WebSocket --------------------------------
function FakeEl(tag) {
	this.tagName = String(tag || 'div').toUpperCase();
	this.id = '';
	this.className = '';
	this.children = [];
	this.parentNode = null;
	this.previousSibling = null;
	this.nextSibling = null;
	this.attrs = {};
	this.style = { cssText: '' };
	this.listeners = {};
	this._currentTime = 0;
	this.bufferedRanges = [];
	this.paused = true;
	this.ended = false;
	this.readyState = 0;
	this.duration = NaN;
	this.playbackRate = 1;
	this.videoWidth = 0;
	this.videoHeight = 0;
	this.muted = false;
	this.defaultMuted = false;
	this._src = '';
	this._inDoc = true;
	this._rect = null;
	this._observers = [];
	// Substrings the element reports as playable; an empty list refuses all.
	this.playableTypes = [];
}
// currentTime and buffered are the truth; readyState is derived from whether
// currentTime sits inside an appended range, the way a browser derives it.
// Nothing in the harness may assign readyState by hand.
Object.defineProperty(FakeEl.prototype, 'currentTime', {
	get: function() { return this._currentTime || 0; },
	set: function(value) { this._currentTime = Number(value) || 0; this._refreshReady(); }
});
Object.defineProperty(FakeEl.prototype, 'buffered', {
	get: function() {
		var ranges = this.bufferedRanges;
		return {
			length: ranges.length,
			start: function(i) { return ranges[i][0]; },
			end: function(i) { return ranges[i][1]; }
		};
	}
});
Object.defineProperty(FakeEl.prototype, 'src', {
	get: function() { return this._src; },
	set: function(value) {
		this._src = String(value || '');
		var ms = urlToMs[this._src];
		if (ms) { ms._element = this; }
	}
});
FakeEl.prototype._refreshReady = function() {
	var ranges = this.bufferedRanges || [];
	if (!ranges.length) { this.readyState = 0; return; }
	var t = this._currentTime || 0;
	for (var i = 0; i < ranges.length; i++) {
		if (t >= ranges[i][0] && t < ranges[i][1]) { this.readyState = 4; return; }
	}
	this.readyState = 1;
};
FakeEl.prototype.setAttribute = function(k, v) {
	this.attrs[k] = String(v);
	if (k === 'class') { this.className = String(v); }
	if (k === 'style') { this.style.cssText = String(v); }
	this._notify(k);
};
FakeEl.prototype.getAttribute = function(k) {
	if (k === 'style') { return this.style.cssText || null; }
	return (this.attrs[k] != null) ? this.attrs[k] : null;
};
FakeEl.prototype.removeAttribute = function(k) {
	delete this.attrs[k];
	if (k === 'class') { this.className = ''; }
	if (k === 'style') { this.style.cssText = ''; }
	if (k === 'src') { this.src = ''; }
	this._notify(k);
};
FakeEl.prototype._notify = function(attr) {
	var list = this._observers || [];
	for (var i = 0; i < list.length; i++) {
		var ob = list[i];
		if (!ob.active) { continue; }
		var filter = ob.opts && ob.opts.attributeFilter;
		if (filter && filter.indexOf(attr) < 0) { continue; }
		ob.cb([{ type: 'attributes', attributeName: attr, target: this }], ob);
	}
};
FakeEl.prototype.getBoundingClientRect = function() { return this._rect; };
// The held-frame capture draws the overlay into a canvas; the harness returns
// one fixed JPEG so the poster path can be asserted without a real decoder.
FakeEl.prototype.getContext = function() { return { drawImage: function() {} }; };
FakeEl.prototype.toDataURL = function() { return 'data:image/jpeg;base64,FRAME'; };
FakeEl.prototype.canPlayType = function(type) {
	var t = String(type || '');
	for (var i = 0; i < this.playableTypes.length; i++) {
		if (t.indexOf(this.playableTypes[i]) >= 0) { return 'probably'; }
	}
	return '';
};
FakeEl.prototype.addEventListener = function(ev, fn) {
	(this.listeners[ev] = this.listeners[ev] || []).push(fn);
};
FakeEl.prototype.removeEventListener = function(ev, fn) {
	this.listeners[ev] = (this.listeners[ev] || []).filter(function(f) { return f !== fn; });
};
FakeEl.prototype.dispatch = function(ev) {
	var list = (this.listeners[ev] || []).slice();
	for (var i = 0; i < list.length; i++) { list[i].call(this, { type: ev, target: this }); }
};
FakeEl.prototype._relink = function() {
	for (var i = 0; i < this.children.length; i++) {
		this.children[i].previousSibling = i ? this.children[i - 1] : null;
		this.children[i].nextSibling = (i + 1 < this.children.length) ? this.children[i + 1] : null;
	}
};
FakeEl.prototype.insertBefore = function(node, ref) {
	if (node.parentNode) { node.parentNode.removeChild(node); }
	var idx = (ref == null) ? this.children.length : this.children.indexOf(ref);
	if (idx < 0) { idx = this.children.length; }
	this.children.splice(idx, 0, node);
	node.parentNode = this;
	node._inDoc = true;
	this._relink();
	return node;
};
FakeEl.prototype.removeChild = function(node) {
	var idx = this.children.indexOf(node);
	if (idx < 0) { return node; }
	this.children.splice(idx, 1);
	node.parentNode = null;
	node.previousSibling = null;
	node.nextSibling = null;
	node._inDoc = false;
	this._relink();
	return node;
};
FakeEl.prototype.play = function() { this.paused = false; return Promise.resolve(); };
FakeEl.prototype.pause = function() { this.paused = true; };
FakeEl.prototype.load = function() {
	this._currentTime = 0;
	this.bufferedRanges = [];
	this.readyState = 0;
};

function FakeDocument() { this.all = []; this.listeners = {}; }
FakeDocument.prototype.createElement = function(tag) {
	var el = new FakeEl(tag);
	this.all.push(el);
	return el;
};
FakeDocument.prototype.getElementById = function(id) {
	for (var i = 0; i < this.all.length; i++) {
		if (this.all[i].id === id && this.all[i]._inDoc) { return this.all[i]; }
	}
	return null;
};
FakeDocument.prototype.addEventListener = function(ev, fn) {
	(this.listeners[ev] = this.listeners[ev] || []).push(fn);
};
FakeDocument.prototype.removeEventListener = function(ev, fn) {
	this.listeners[ev] = (this.listeners[ev] || []).filter(function(f) { return f !== fn; });
};

function FakeSourceBuffer(codec) {
	this.codec = codec;
	this.mode = '';
	this.updating = false;
	this.timestampOffset = 0;
	this.appended = [];
	this.removed = [];
	this.listeners = {};
	this._ranges = [];
	this._element = null;
}
FakeSourceBuffer.prototype.addEventListener = FakeEl.prototype.addEventListener;
FakeSourceBuffer.prototype.removeEventListener = FakeEl.prototype.removeEventListener;
FakeSourceBuffer.prototype.dispatch = FakeEl.prototype.dispatch;
FakeSourceBuffer.prototype.appendBuffer = function(chunk) {
	this.appended.push(chunk);
	this.updating = true;
	// One appended fragment extends the buffered range, shifted by the
	// SourceBuffer's timestampOffset, so the element's readyState follows.
	var start = this.timestampOffset || 0;
	var end = start + 0.25;
	var last = this._ranges[this._ranges.length - 1];
	if (last && start <= last[1] + 0.001) { last[1] = Math.max(last[1], end); }
	else { this._ranges.push([start, end]); }
	if (this._element) {
		this._element.bufferedRanges = this._ranges;
		this._element._refreshReady();
	}
};
FakeSourceBuffer.prototype.remove = function(a, b) { this.removed.push([a, b]); };

function FakeMediaSource() {
	this.readyState = 'closed';
	this.listeners = {};
	this.sb = null;
	this.ended = false;
	this._element = null;
}
FakeMediaSource.isTypeSupported = function(type) {
	return /avc1\.42C01F/.test(String(type));
};
FakeMediaSource.prototype.addEventListener = FakeEl.prototype.addEventListener;
FakeMediaSource.prototype.removeEventListener = FakeEl.prototype.removeEventListener;
FakeMediaSource.prototype.dispatch = FakeEl.prototype.dispatch;
FakeMediaSource.prototype.addSourceBuffer = function(codec) {
	if (this.readyState !== 'open') { throw new Error('source is not open'); }
	this.sb = new FakeSourceBuffer(codec);
	this.sb._element = this._element;
	return this.sb;
};
FakeMediaSource.prototype.endOfStream = function() {
	// Like the spec: a closed source or a busy SourceBuffer (an append or remove
	// still in flight) throws InvalidStateError. The client must hold the end and
	// retry from sourceopen/updateend rather than drop it.
	if (this.readyState !== 'open') {
		var not_open = new Error('source is not open');
		not_open.name = 'InvalidStateError';
		throw not_open;
	}
	if (this.sb && this.sb.updating) {
		var busy = new Error('source buffer is updating');
		busy.name = 'InvalidStateError';
		throw busy;
	}
	this.ended = true;
	this.readyState = 'ended';
};

var sockets = [];
function FakeWebSocket(url) {
	this.url = url;
	this.readyState = 0;
	this.binaryType = 'blob';
	this.sent = [];
	this.onopen = null;
	this.onmessage = null;
	this.onerror = null;
	this.onclose = null;
	sockets.push(this);
}
FakeWebSocket.prototype.send = function(msg) { this.sent.push(msg); return true; };
FakeWebSocket.prototype.close = function() { this.readyState = 3; };
FakeWebSocket.prototype.open = function() { this.readyState = 1; if (this.onopen) { this.onopen(); } };
FakeWebSocket.prototype.message = function(data) { if (this.onmessage) { this.onmessage({ data: data }); } };

var document = new FakeDocument();
var rafQueue = [];
var observers = [];
function FakeMutationObserver(cb) {
	this.cb = cb;
	this.active = false;
	this.opts = null;
	this.target = null;
	observers.push(this);
}
FakeMutationObserver.prototype.observe = function(el, opts) {
	this.target = el;
	this.opts = opts || {};
	this.active = true;
	(el._observers = el._observers || []).push(this);
};
FakeMutationObserver.prototype.disconnect = function() { this.active = false; };
FakeMutationObserver.prototype.takeRecords = function() { return []; };
function flushRAF() {
	var q = rafQueue;
	rafQueue = [];
	for (var i = 0; i < q.length; i++) { q[i](0); }
}
var window = {
	MediaSource: FakeMediaSource,
	MutationObserver: FakeMutationObserver,
	requestAnimationFrame: function(fn) { rafQueue.push(fn); return rafQueue.length; },
	getComputedStyle: function() {
		return {
			objectFit: 'contain',
			objectPosition: '50% 50%',
			getPropertyValue: function(k) { return k === 'object-fit' ? 'contain' : '50% 50%'; }
		};
	},
	addEventListener: function() {},
	removeEventListener: function() {}
};
var location = { protocol: 'https:', host: 'jawn.test:3000' };
var urlSeq = 0;
var urlToMs = {};
var revoked = [];
var URL = {
	createObjectURL: function(ms) { var u = 'blob:test-' + (++urlSeq); urlToMs[u] = ms; return u; },
	revokeObjectURL: function(u) { revoked.push(u); delete urlToMs[u]; }
};
var WebSocket = FakeWebSocket;
var music_video = { fps: 30, quality: '1080p' };
var music_video_want_play = 0;
function musicVideoClockEl() {
	return (music_video_mse.primary && music_video_mse.overlay)
		? music_video_mse.overlay : tree.sound;
}
var mse_start_calls = 0;
function musicVideoStart() {
	mse_start_calls++;
	musicVideoMseStop();
	musicVideoMseStart();
}
function musicVideoEnhanceValues() {
	return { contrast: 1.1, saturate: 1.2, brightness: 1, k: 0.1 };
}

var tree = { songs: [{ type: 'video', file: '/films/clip.mp4' }], sound: null };
var container = document.createElement('div');
var v = document.createElement('video');
v.id = 'video';
v.className = 'media_out video music_video_enhanced music_video_sharp';
v.setAttribute('style', 'max-height:100%;width:100%;top:103px;position:absolute;');
v.videoWidth = 1920;
v.videoHeight = 1080;
v.currentTime = 42;
v.paused = false;
v.ended = false;
v.playbackRate = 1;
var controls = document.createElement('div');
container.insertBefore(v, null);
container.insertBefore(controls, null);
tree.sound = v;

var fails = 0;
function ok(cond, name) {
	console.log((cond ? 'ok' : 'not ok') + ' - ' + name);
	if (!cond) { fails++; }
}
function is(a, b, name) {
	ok(a === b, name + (a === b ? '' : ' (got ' + a + ', want ' + b + ')'));
}
JS

	print $fh $mse, "\n";
	# The deferred start asks the engine-only table, which sits outside the marked
	# MSE region; carry the real function in.
	my ($engine_only_fn) = $js =~ /(function musicEngineOnlyFile\(name\) \{.*?\n\})/s;
	print $fh $engine_only_fn, "\n" if $engine_only_fn;
	# EngineResumeNeeded sits outside the marked MSE region; the wake path asks it
	# whether a released engine row must be started again.
	my ($resume_needed_fn) = $js =~ /(function musicVideoEngineResumeNeeded\(\) \{.*?\n\})/s;
	print $fh $resume_needed_fn, "\n" if $resume_needed_fn;
	# EngineReplan sits just outside the marked MSE region; carry it in so the
	# harness can drive a live FX replan and the fallback path.
	my ($replan_fn) = $js =~ /(function musicVideoEngineReplan\(\) \{.*?\n\})/s;
	print $fh $replan_fn, "\n" if $replan_fn;

	print $fh <<'JS';
// --- helpers: drive one MSE start, then one append -------------------------
function mseStartAt(startAt) {
	musicVideoMseStop();
	tree.songs[0].type = 'video';
	v.currentTime = startAt;
	v.paused = false;
	v.ended = false;
	musicVideoMseStart();
	var sock = sockets[sockets.length - 1];
	sock.open();
	sock.message(JSON.stringify({
		type: 'stream', stream: 's' + startAt, start: startAt, format: 'fmp4', codec: 'avc1.42C01F'
	}));
	var ms = music_video_mse.ms;
	ms.readyState = 'open';
	ms.dispatch('sourceopen');
	return { sock: sock, ms: ms };
}
function mseAppend(run) {
	run.sock.message(new ArrayBuffer(4));
	run.ms.sb.updating = false;
	run.ms.sb.dispatch('updateend');
	flushRAF();
}

// --- start ----------------------------------------------------------------
musicVideoMseStart();
is(sockets.length, 1, 'start opens one socket');
is(sockets[0].url, 'wss://jawn.test:3000/manager/music/video/mse', 'the MSE route is used');
is(sockets[0].binaryType, 'arraybuffer', 'binary frames arrive as ArrayBuffer');

var overlay = document.getElementById('music_video_mse');
ok(!!overlay, 'a music_video_mse overlay is created');
is(overlay && overlay.parentNode, container, 'the overlay lives in the picture container');
is(v.nextSibling, overlay, 'immediately after the original #video');
ok(overlay && overlay.muted === true, 'the overlay is muted');
ok(overlay && overlay.getAttribute('playsinline') !== null, 'the overlay plays inline');
ok(overlay && overlay.className.indexOf('music_video_enhanced') < 0, 'it does not wear the enhancement filter');
ok(overlay && overlay.className.indexOf('media_out') >= 0, 'it copies the original geometry class');
var overlayStyle = overlay ? overlay.getAttribute('style') : '';
ok(/pointer-events\s*:\s*none/.test(overlayStyle), 'pointer events pass through to the controls');
ok(/opacity\s*:\s*0/.test(overlayStyle), 'the overlay is transparent at creation');
ok(/visibility\s*:\s*hidden/.test(overlayStyle), 'and not displayed before it has a frame');
ok(!/background\s*:\s*#000/.test(overlayStyle), 'no black cover is painted over the original');
ok(/background\s*:\s*transparent/.test(overlayStyle), 'its dress is transparent until reveal');
ok(/top:103px/.test(overlayStyle), 'it copies the original inline geometry');
is(overlay.getAttribute('theatre_mode'), null, 'the overlay starts with the original\'s no-theatre state');

// --- hello ----------------------------------------------------------------
sockets[0].open();
var hello = JSON.parse(sockets[0].sent[0]);
is(hello.type, 'hello', 'the hello is typed');
is(hello.file, '/films/clip.mp4', 'the hello names the song file');
is(hello.time, 42, 'the hello carries the song time');
is(hello.playing, 1, 'the hello carries the play state');
is(hello.rate, 1, 'the hello carries the rate');
is(hello.width, 1920, 'the hello carries the picture width');
is(hello.height, 1080, 'the hello carries the picture height');
is(hello.fps, 30, 'the hello carries the fps setting');
is(hello.quality, '1080p', 'the hello carries the quality setting');
ok(hello.enhance && hello.enhance.contrast === 1.1, 'the hello carries the enhancement values');

// --- stream, source buffer, binary append ---------------------------------
sockets[0].message(JSON.stringify({
	type: 'stream', stream: 's1', start: 42, format: 'fmp4', codec: 'avc1.42C01F'
}));
var ms = music_video_mse.ms;
ok(!!ms, 'a MediaSource is created on stream');
is(overlay.src, 'blob:test-1', 'the overlay is bound to the MediaSource');
ok(v.paused, 'the sound is held while the first fragment decodes');
ms.readyState = 'open';
ms.dispatch('sourceopen');
is(ms.sb && ms.sb.codec, 'video/mp4; codecs="avc1.42C01F"',
	'the reply codec is used in the MIME that addSourceBuffer needs');
is(ms.sb && ms.sb.mode, 'segments', 'the SourceBuffer appends segments');
is(ms.sb && ms.sb.timestampOffset, 42, 'the SourceBuffer is shifted to the stream start');
var chunk = new ArrayBuffer(4);
sockets[0].message(chunk);
is(ms.sb.appended.length, 1, 'a binary chunk is appended');
ok(ms.sb.appended[0] === chunk, 'the same ArrayBuffer is handed to the SourceBuffer');
ok(!music_video_mse.anchored, 'nothing is released before data is decoded');
ms.sb.updating = false;
ms.sb.dispatch('updateend');
ok(music_video_mse.anchored, 'the first decoded fragment anchors the pair');
is(overlay.currentTime, 42, 'the picture is placed on the stream start');
is(v.currentTime, 42, 'the sound is placed on the same start');
ok(!v.paused && !overlay.paused, 'both start together from the stream start');
ok(!music_video_mse.revealed, 'the anchor alone does not paint the overlay');
// The anchor's park can drop readyState for a moment; the reveal retries on the
// next frame instead of losing its one chance and hiding the picture for good.
overlay.currentTime = 200;
flushRAF();
ok(!music_video_mse.revealed, 'a frame that is not ready yet is not revealed');
overlay.currentTime = 42;
flushRAF();
ok(music_video_mse.revealed, 'the first ready animation frame reveals it');
overlayStyle = overlay.getAttribute('style');
ok(/background\s*:\s*#000/.test(overlayStyle), 'the revealed overlay paints black behind its own frame');
ok(!/visibility\s*:\s*hidden/.test(overlayStyle), 'and its hiding style is gone');

// --- the dress is mirrored from #video -----------------------------------
v.setAttribute('theatre_mode', 'on');
is(overlay.getAttribute('theatre_mode'), 'on', 'the overlay mirrors theatre_mode=on');
v.setAttribute('style', 'max-height:calc(100% - 10px);height:calc(100% - 10px);width:100%;object-fit:contain;top:10px;position:absolute;');
overlayStyle = overlay.getAttribute('style');
ok(/width:100%/.test(overlayStyle) && /height:calc\(100% - 10px\)/.test(overlayStyle),
	'a theatre toggle re-runs the layout and takes the big dress');
v.setAttribute('theatre_mode', 'off');
v.setAttribute('style', 'border:solid;border-radius:7px;border-width:5px;width:30%;right:10px;bottom:120px;position:absolute;z-index:1200;');
is(overlay.getAttribute('theatre_mode'), 'off', 'the overlay mirrors theatre_mode=off');
ok(/width:30%/.test(overlay.getAttribute('style')) && /bottom:120px/.test(overlay.getAttribute('style')),
	'leaving the theatre re-runs the layout and takes the corner dress');
v.removeAttribute('theatre_mode');
is(overlay.getAttribute('theatre_mode'), null, 'clearing theatre_mode clears it on the overlay too');

// --- stale bytes, jitter, pause, play, rate --------------------------------
music_video_mse.awaiting = true;
var stale = new ArrayBuffer(4);
sockets[0].message(stale);
is(ms.sb.appended.length, 1, 'bytes while awaiting the new start are dropped');
music_video_mse.awaiting = false;
v.currentTime = 50;
overlay.currentTime = 49.9;
v.dispatch('timeupdate');
is(overlay.currentTime, 49.9, 'jitter is not fixed by seeking');
ok(overlay.playbackRate > 1, 'the picture is nudged toward the sound instead');
overlay.playbackRate = 1;
v.currentTime = 60;
v.dispatch('timeupdate');
is(overlay.currentTime, 60, 'a real desync is rebased');
v.paused = true;
v.dispatch('pause');
ok(overlay.paused, 'pause is mirrored');
v.paused = false;
v.currentTime = 61;
v.dispatch('play');
ok(!overlay.paused, 'play is mirrored');
is(overlay.currentTime, 61, 'play re-syncs the picture');
v.playbackRate = 1.5;
v.dispatch('ratechange');
is(overlay.playbackRate, 1.5, 'rate is mirrored');
v.playbackRate = 1;

// --- table: the anchor must run at every nonzero start --------------------
var startCases = [0, 42, 20, 3600];
for (var si = 0; si < startCases.length; si++) {
	var startAt = startCases[si];
	var run = mseStartAt(startAt);
	var ov = document.getElementById('music_video_mse');
	var startTag = 'start=' + startAt;
	is(music_video_mse.anchored, false, startTag + ': held before the first fragment');
	ok(ov.readyState < 2, startTag + ': no decoded frame before the fragment');
	mseAppend(run);
	is(music_video_mse.anchored, true, startTag + ': anchored after the first fragment');
	is(ov.currentTime, startAt, startTag + ': the picture sits on the start');
	is(v.currentTime, startAt, startTag + ': the sound sits on the same start');
	ok(!ov.paused && !v.paused, startTag + ': both play after the anchor');
}

// --- helpers: count the engine seeks on a socket --------------------------
function seekTimes(sock) {
	var out = [];
	for (var i = 0; i < sock.sent.length; i++) {
		var d = null;
		try { d = JSON.parse(sock.sent[i]); } catch (e) { continue; }
		if (d && d.type === 'control' && d.action === 'seek') { out.push(d.time); }
	}
	return out;
}

// --- table: an in-place seek fires at `seeking`, confirms at `seeked` ------
var seekCases = [30, 120, 3600];
for (var qi = 0; qi < seekCases.length; qi++) {
	var target = seekCases[qi];
	var sock = music_video_mse.ws;
	var ov2 = document.getElementById('music_video_mse');
	var seekTag = 'seek=' + target;
	var sockCount = sockets.length;
	var sentBefore = sock.sent.length;
	v.currentTime = target;
	// The person's seek starts here; the engine is asked before the element's
	// own `seeked` arrives, so the two round trips overlap.
	v.dispatch('seeking');
	is(sock.sent.length - sentBefore, 1, seekTag + ': seeking sends exactly one engine seek');
	is(sockets.length, sockCount, seekTag + ': the live socket is kept');
	is(sock.readyState, 1, seekTag + ': the socket stays open');
	ok(music_video_mse.ms === null, seekTag + ': the source is reset');
	is(ov2.src, '', seekTag + ': the overlay source is detached');
	is(music_video_mse.anchored, false, seekTag + ': held while the new source builds');
	var control = JSON.parse(sock.sent[sentBefore]);
	is(control.type, 'control', seekTag + ': the seek is a control message');
	is(control.action, 'seek', seekTag + ': the action is seek');
	is(control.time, target, seekTag + ': it carries the target');
	// The confirmation of that same seek is not a second engine seek.
	v.dispatch('seeked');
	is(sock.sent.length - sentBefore, 1, seekTag + ': the seeked confirmation sends no second seek');
	// Bytes from the replaced run that arrive before the new init segment must
	// never reach the fresh source buffer.
	var staleAfterSeek = new ArrayBuffer(4);
	sock.message(staleAfterSeek);
	is(music_video_mse.queue.length, 0, seekTag + ': bytes before the new init are dropped');
	sock.message(JSON.stringify({
		type: 'stream', stream: 'q' + target, start: target, format: 'fmp4', codec: 'avc1.42C01F'
	}));
	is(music_video_mse.stream, 'q' + target, seekTag + ': the reply names the new run');
	var ms2 = music_video_mse.ms;
	ok(!!ms2, seekTag + ': a fresh MediaSource is opened');
	ok(!v.paused, seekTag + ': a seek does not hold the sound; it keeps playing');
	ms2.readyState = 'open';
	ms2.dispatch('sourceopen');
	is(ms2.sb && ms2.sb.timestampOffset, target, seekTag + ': the fresh SourceBuffer uses the seek start');
	ok(ov2.readyState < 2, seekTag + ': no decoded frame before the new fragment');
	// The engine's first frame can land a little after the request; the pair
	// must park on the buffered start, not the requested one.
	var bufferedStart = target + 0.1;
	ms2.sb.timestampOffset = bufferedStart;
	var beforeAnchor = seekTimes(sock).length;
	mseAppend({ sock: sock, ms: ms2 });
	is(music_video_mse.anchored, true, seekTag + ': re-anchored after the new fragment');
	is(ov2.currentTime, bufferedStart, seekTag + ': the picture parks on the buffered start');
	is(v.currentTime, bufferedStart, seekTag + ': the sound parks on the same start');
	ok(!ov2.paused && !v.paused, seekTag + ': both play after the rebase');
	// The anchor's own park emits seeking/seeked at the buffered start; neither
	// is a person's seek, so the engine seek count does not move.
	v.dispatch('seeking');
	v.dispatch('seeked');
	is(seekTimes(sock).length, beforeAnchor, seekTag + ': the anchor\'s own park re-seeks nothing');
}

// --- table: one engine seek per person's seek -----------------------------
// Each row starts a fresh anchored run at 10 s, then drives a seek and a
// confirmation. `observed` is Qt's delayed `seeked`, seen once on 30 -> 30.05:
// the anchor had parked the sound at the buffered start and the late event
// looked like a fresh seek to the old guard.
var dedupCases = [
	{ tag: 'seeking/seeked pair',            seek: 30,  confirm: 30,    want: 1 },
	{ tag: 'Qt delayed seeked 30 -> 30.05',  seek: 30,  confirm: 30.05, want: 1 },
	{ tag: 'confirmation at buffered start', seek: 120, confirm: 120.1, want: 1 },
	{ tag: 'a real new target still seeks',  seek: 30,  confirm: 45,    want: 2 }
];
for (var di = 0; di < dedupCases.length; di++) {
	var row = dedupCases[di];
	var run = mseStartAt(10);
	mseAppend(run);
	var base = seekTimes(run.sock).length;
	v.currentTime = row.seek;
	v.dispatch('seeking');
	v.currentTime = row.confirm;
	v.dispatch('seeked');
	is(seekTimes(run.sock).length - base, row.want,
		row.tag + ': ' + row.want + ' engine seek(s) for one person\'s seek');
	// A deduped confirmation leaves the seek at the first target; a genuinely
	// new target replaces it.
	is(seekTimes(run.sock)[seekTimes(run.sock).length - 1], row.want === 1 ? row.seek : row.confirm,
		row.tag + ': the engine keeps the expected target');
}

// --- table: two rapid seeks coalesce to the last target -------------------
// The route and engine keep a single `seek_request` slot, so only the last
// target survives; the client must not add a third seek for the confirmation.
var rapid = mseStartAt(10);
mseAppend(rapid);
var rapidBase = seekTimes(rapid.sock).length;
v.currentTime = 30;
v.dispatch('seeking');
v.currentTime = 60;
v.dispatch('seeking');
var rapidSeeks = seekTimes(rapid.sock).slice(rapidBase);
is(rapidSeeks.length, 2, 'two rapid seeks each fire once, in order');
is(rapidSeeks[rapidSeeks.length - 1], 60, 'the last target is the one that wins');
is(rapidSeeks[0], 30, 'the first target is never re-sent');
v.currentTime = 60;
v.dispatch('seeked');
is(seekTimes(rapid.sock).length - rapidBase, 2, 'the delayed confirmation adds no third seek');

// --- geometry fallback: a dress that does not size the overlay -----------
v.setAttribute('style', 'width:30%;right:10px;bottom:120px;position:absolute;');
v._rect = { left: 100, top: 50, width: 640, height: 360 };
container._rect = { left: 20, top: 10, width: 1000, height: 600 };
var geo = document.getElementById('music_video_mse');
geo._rect = { left: 0, top: 0, width: 0, height: 0 };
v.setAttribute('theatre_mode', 'off');
var geoStyle = geo.getAttribute('style');
ok(/left:80px/.test(geoStyle) && /top:40px/.test(geoStyle),
	'a dress that misses the box is pinned to the original rect');
ok(/width:640px/.test(geoStyle) && /height:360px/.test(geoStyle),
	'with the original measured width and height');
ok(/box-sizing:border-box/.test(geoStyle), 'the measured box includes the copied border');
ok(/object-fit:contain/.test(geoStyle), 'and the original computed object-fit');
v._rect = null; container._rect = null; geo._rect = null;

// --- a server error: reconnect while playing, fall back when stopped ------
music_video_want_play = 1;
v.paused = false;
v.ended = false;
var live = music_video_mse.ws;
live.message(JSON.stringify({ type: 'error', error: 'engine unavailable' }));
ok(document.getElementById('music_video_mse'), 'a server error while playing keeps the overlay to reconnect');
ok(music_video_mse.active, 'the overlay stays active across the error');
ok(music_video_mse.reconnect_timer != null, 'and a reconnect is scheduled');
if (music_video_mse.reconnect_timer != null) { clearTimeout(music_video_mse.reconnect_timer); music_video_mse.reconnect_timer = null; }
// A stopped player falls back at once instead of retrying.
music_video_want_play = 0;
v.paused = true;
musicVideoMseStop();
is(document.getElementById('music_video_mse'), null, 'a stopped player removes the overlay');
is(document.getElementById('video'), v, 'the original #video is left as the fallback');
v.paused = false;

// --- unsupported and audio songs start nothing ----------------------------
var before = sockets.length;
tree.songs[0].type = 'audio';
musicVideoMseStart();
is(sockets.length, before, 'an audio song opens no MSE socket');
is(document.getElementById('music_video_mse'), null, 'and creates no overlay');
tree.songs[0].type = 'video';
var realMS = window.MediaSource;
window.MediaSource = null;
musicVideoMseStart();
is(sockets.length, before, 'without MediaSource nothing starts');
window.MediaSource = realMS;

// --- a source reset cannot disable the prune (the long-watch black) -------
// A prune's remove is in flight when a seek or reconnect replaces the source.
// The old SourceBuffer's updateend never arrives, so the flag must be cleared
// with the source or pruning stays dead for the rest of the session.
var resetRun = mseStartAt(5);
mseAppend(resetRun);
music_video_mse.pruning = true;
musicVideoMseResetSource();
ok(!music_video_mse.pruning, 'a source reset clears the in-flight prune');
// Re-open a source on the same live socket without Start's own Stop.
var resetSock = music_video_mse.ws;
resetSock.message(JSON.stringify({
	type: 'stream', stream: 'sr', start: 5, format: 'fmp4', codec: 'avc1.42C01F'
}));
var resetMs = music_video_mse.ms;
resetMs.readyState = 'open';
resetMs.dispatch('sourceopen');
var resetSb = music_video_mse.sb;
resetSock.message(new ArrayBuffer(4));
resetSb.updating = false;
resetSb.dispatch('updateend');
v.currentTime = 200;
music_video_mse.overlay.currentTime = 200;
resetSb.updating = false;
resetSb.dispatch('updateend');
ok(resetSb.removed.length > 0, 'the played tail is pruned again after a reset');

// --- a reset keeps the last frame instead of blacking the picture ---------
// A reconnect or a seek replaces the MSE while a frame is on screen. The frame
// is captured as the overlay's poster and the overlay stays visible until the
// fresh stream decodes, so the parked blank #video never shows through.
var freezeRun = mseStartAt(5);
mseAppend(freezeRun);
music_video_mse.overlay.videoWidth = 640;
music_video_mse.overlay.videoHeight = 360;
ok(music_video_mse.revealed, 'the frame is revealed before the reset');
musicVideoMseResetSource();
is(music_video_mse.freeze, 'data:image/jpeg;base64,FRAME', 'the reset captures the presented frame');
is(music_video_mse.overlay.getAttribute('poster'), 'data:image/jpeg;base64,FRAME',
	'and sets it as the overlay poster');
ok(!/opacity\s*:\s*0/.test(music_video_mse.overlay.getAttribute('style') || ''),
	'the overlay stays visible while the poster shows');
// The fresh stream decodes and reveals: the held frame is cleared.
var freezeSock = music_video_mse.ws;
freezeSock.message(JSON.stringify({
	type: 'stream', stream: 'freeze2', start: 5, format: 'fmp4', codec: 'avc1.42C01F'
}));
var freezeMs = music_video_mse.ms;
freezeMs.readyState = 'open';
freezeMs.dispatch('sourceopen');
freezeSock.message(new ArrayBuffer(4));
freezeMs.sb.updating = false;
freezeMs.sb.dispatch('updateend');
flushRAF();
ok(music_video_mse.revealed, 'the fresh frame is revealed');
is(music_video_mse.freeze, '', 'the held frame is cleared');
is(music_video_mse.overlay.getAttribute('poster'), null, 'and the poster is removed');

// --- a seek holds a frame through the engine's rebuild ---------------------
// A chapter jump (or an auto-skipped intro) resets the source in place. The
// frame on screen becomes the poster and the overlay stays painted until the
// fresh stream decodes, so the parked blank #video and the player chrome never
// show through the engine's seek gap.
var curtainRun = mseStartAt(20);
mseAppend(curtainRun);
var curtainOverlay = document.getElementById('music_video_mse');
curtainOverlay.videoWidth = 640;
curtainOverlay.videoHeight = 360;
ok(music_video_mse.revealed, 'seek curtain: a frame is on screen before the seek');
var curtainSeeks = controlCount(curtainRun.sock, 'seek');
musicVideoMseSeek(120);
is(controlCount(curtainRun.sock, 'seek') - curtainSeeks, 1,
	'seek curtain: one in-place engine seek is sent');
is(music_video_mse.freeze, 'data:image/jpeg;base64,FRAME',
	'seek curtain: the seek captures the presented frame');
is(curtainOverlay.getAttribute('poster'), 'data:image/jpeg;base64,FRAME',
	'seek curtain: the captured frame becomes the poster');
ok(!/opacity\s*:\s*0/.test(curtainOverlay.getAttribute('style') || ''),
	'seek curtain: the overlay stays visible through the seek');

// --- a seek whose own capture fails still holds the last good frame -------
// The canvas can refuse a draw (a transient below current data, a protected
// surface), leaving the seek-time capture empty. The run remembered its last
// presented frame, so the curtain holds that instead of hiding the overlay.
var fallbackRun = mseStartAt(40);
var fallbackOverlay = document.getElementById('music_video_mse');
fallbackOverlay.videoWidth = 640;
fallbackOverlay.videoHeight = 360;
// This reveal's frame is recognizable, so the fallback cannot be mistaken for
// a fresh capture. The capture draws into a fresh canvas, so the fixed JPEG the
// fake canvas returns is what it reads.
var realToDataURL = FakeEl.prototype.toDataURL;
FakeEl.prototype.toDataURL = function() { return 'data:image/jpeg;base64,LAST'; };
mseAppend(fallbackRun);
FakeEl.prototype.toDataURL = realToDataURL;
is(music_video_mse.last_frame, 'data:image/jpeg;base64,LAST',
	'seek curtain: a reveal remembers the last good frame');
// The seek-time capture now returns empty, as an unavailable canvas would.
fallbackOverlay.videoWidth = 0;
fallbackOverlay.videoHeight = 0;
musicVideoMseSeek(240);
is(music_video_mse.freeze, 'data:image/jpeg;base64,LAST',
	'seek curtain: an empty capture falls back to the last good frame');
is(fallbackOverlay.getAttribute('poster'), 'data:image/jpeg;base64,LAST',
	'seek curtain: the last good frame becomes the poster');
ok(!/opacity\s*:\s*0/.test(fallbackOverlay.getAttribute('style') || ''),
	'seek curtain: the overlay is not hidden when the capture fails');

// --- a fresh frame replaces the held curtain ------------------------------
var curtainSock = music_video_mse.ws;
curtainSock.message(JSON.stringify({
	type: 'stream', stream: 'curtain2', start: 240, format: 'fmp4', codec: 'avc1.42C01F'
}));
var curtainMs = music_video_mse.ms;
curtainMs.readyState = 'open';
curtainMs.dispatch('sourceopen');
// The decoded frame is a different capture from the held fallback.
fallbackOverlay.videoWidth = 640;
fallbackOverlay.videoHeight = 360;
FakeEl.prototype.toDataURL = function() { return 'data:image/jpeg;base64,FRESH'; };
curtainSock.message(new ArrayBuffer(4));
curtainMs.sb.updating = false;
curtainMs.sb.dispatch('updateend');
flushRAF();
FakeEl.prototype.toDataURL = realToDataURL;
ok(music_video_mse.revealed, 'seek curtain: the fresh frame is revealed');
is(music_video_mse.freeze, '', 'seek curtain: the held curtain is cleared');
is(fallbackOverlay.getAttribute('poster'), null, 'seek curtain: the poster is removed');
is(music_video_mse.last_frame, 'data:image/jpeg;base64,FRESH',
	'seek curtain: the last good frame is replaced by the fresh one');

// --- an over-long buffer reconnects instead of growing ---------------------
var boundRun = mseStartAt(5);
mseAppend(boundRun);
music_video_want_play = 1;
music_video_mse.overlay.bufferedRanges = [[5, 5 + MUSIC_MSE_BUFFER_MAX + 10]];
var boundSb = music_video_mse.sb;
boundSb.updating = false;
boundSb.dispatch('updateend');
ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
	'a buffer past its ceiling reconnects');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}

// --- a refused append reconnects, it does not black the picture -----------
var badRun = mseStartAt(5);
mseAppend(badRun);
var badSb = badRun.ms.sb;
var realAppendBuffer = badSb.appendBuffer;
badSb.appendBuffer = function() { throw new Error('refused'); };
badRun.sock.message(new ArrayBuffer(4));
ok(music_video_mse.active, 'a refused append keeps the overlay');
ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
	'and schedules a reconnect');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}
badSb.appendBuffer = realAppendBuffer;

// --- a frozen primary picture reconnects on its own -----------------------
// Primary has no browser sound clock to fire timeupdate; the overlay is the
// only clock, so the watchdog is polled on a wall clock and reconnects at the
// second the picture was showing.
var stallRun = mseStartAt(5);
mseAppend(stallRun);
music_video_mse.primary = true;
music_video_want_play = 1;
music_video_mse.overlay.paused = false;
music_video_mse.overlay.seeking = false;
music_video_mse.overlay.ended = false;
music_video_mse.anchored = true;
music_video_mse.last_ov = null;
music_video_mse.stall_at = 0;
musicVideoMseStallCheck(1000);
musicVideoMseStallCheck(1001);
musicVideoMseStallCheck(1002 + MUSIC_MSE_STALL_MS);
ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
	'a frozen primary picture reconnects');
is(music_video_mse.resume_at, 5, 'and resumes at the presented second');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}
music_video_mse.primary = false;

// --- hold watchdog: a stream with no fragment falls back -------------------
// No fragment ever arrives, so the engine's hold is never released. The
// watchdog is a one-shot timer; fake timers let us fire it deterministically.
var fakeTimers = [];
var realSetTimeout = setTimeout;
var realClearTimeout = clearTimeout;
setTimeout = function(fn, ms) { fakeTimers.push({ fn: fn, ms: ms, cancelled: false }); return fakeTimers.length - 1; };
clearTimeout = function(id) { if (id != null && fakeTimers[id]) { fakeTimers[id].cancelled = true; } };
MUSIC_MSE_HOLD_LIMIT_MS = 7;
var holdRun = mseStartAt(7);
ok(music_video_mse.held, 'a stream reply holds the sound before a frame');
var holdId = music_video_mse.hold_timer;
ok(holdId != null, 'a held stream arms the hold watchdog');
ok(fakeTimers[holdId] && fakeTimers[holdId].ms === MUSIC_MSE_HOLD_LIMIT_MS, 'the watchdog waits the hold limit');
ok(music_video_mse.active, 'the overlay is active while the sound is held');
ok(v.paused, 'the sound is paused while held');
fakeTimers[holdId].fn();
ok(!music_video_mse.active, 'with no fragment the watchdog falls back');
ok(!v.paused, 'the original sound resumes after the watchdog');
setTimeout = realSetTimeout;
clearTimeout = realClearTimeout;

// --- a flush replan is a seek: it does not hold the browser's sound --------
// The route's read-ahead flush sends a fresh `stream` with `flush` because it
// reset the source and re-encoded from the live second. Without the flag the
// non-primary path would pause #video and hold it for the anchor.
var flushRun = mseStartAt(5);
mseAppend(flushRun);
music_video_want_play = 1;
v.paused = false;
v.ended = false;
flushRun.sock.message(JSON.stringify({
	type: 'stream', stream: 'flush1', start: 5, format: 'fmp4', codec: 'avc1.42C01F', flush: 1
}));
ok(!music_video_mse.held, 'a flush stream does not hold the sound');
ok(!v.paused, 'and #video keeps playing');
is(music_video_mse.awaiting, false, 'the fresh run accepts its fragments');
music_video_want_play = 0;
musicVideoMseStop();

// --- the engine's end plays the buffered tail out, never reconnects --------
// The read-ahead finishes the worker a few seconds before the buffer ends. The
// route sends `end`; the browser ends the source and lets it play out, so the
// episode advances from its real end instead of reconnecting there.
var endRun = mseStartAt(5);
mseAppend(endRun);
endRun.sock.message(JSON.stringify({ type: 'end' }));
ok(music_video_mse.ms && music_video_mse.ms.ended, 'an end frame ends the MediaSource');
ok(music_video_mse.active, 'and the overlay keeps its buffered tail');
ok(music_video_mse.reconnect_timer == null, 'with no end-of-file reconnect');
musicVideoMseStop();

// --- the end race: it survives sourceopen and a busy SourceBuffer ---------
// The route sends `end` from a short timer, so after an auto-skip seek reset it
// can land (a) before `sourceopen` has made the SourceBuffer, or (b) while an
// append is still `updating` - where endOfStream() throws InvalidStateError.
// The request stays pending and is retried from those two edges; a short
// fallback advances the queue if the element's own `ended` never arrives. Fake
// timers keep the fallback deterministic and fast (never the real 3 s).
var endTimers = [];
var realEndSetTimeout = setTimeout;
var realEndClearTimeout = clearTimeout;
setTimeout = function(fn, ms) { endTimers.push({ fn: fn, ms: ms, cancelled: false }); return endTimers.length - 1; };
clearTimeout = function(id) { if (id != null && endTimers[id]) { endTimers[id].cancelled = true; } };
MUSIC_MSE_END_FALLBACK_MS = 10;
var advances = 0;
tree.sound.onended = function() { advances++; };
function mseBegin(startAt, tag) {
	musicVideoMseStop();
	tree.songs[0].type = 'video';
	v.currentTime = startAt;
	v.paused = false;
	v.ended = false;
	music_video_want_play = 1;
	musicVideoMseStart();
	var sock = sockets[sockets.length - 1];
	sock.open();
	sock.message(JSON.stringify({
		type: 'stream', stream: tag, start: startAt, format: 'fmp4', codec: 'avc1.42C01F'
	}));
	return { sock: sock, ms: music_video_mse.ms };
}
function mseOpen(run) {
	run.ms.readyState = 'open';
	run.ms.dispatch('sourceopen');
}
function fireEndTimer(m) {
	if (m.end_timer != null && endTimers[m.end_timer]) { endTimers[m.end_timer].fn(); }
}

// (1) `end` before `sourceopen`: a queued chunk appends first, and the end runs
// on the updateend that follows it.
var race1 = mseBegin(5, 'race1');
music_video_mse.primary = true;
var before1 = advances;
race1.sock.message(new ArrayBuffer(4));
race1.sock.message(JSON.stringify({ type: 'end' }));
ok(music_video_mse.end_pending, 'end before sourceopen is held pending');
ok(!race1.ms.ended, 'and does not end a closed source');
mseOpen(race1);
ok(!race1.ms.ended, 'the queued chunk must append before the source can end');
race1.ms.sb.updating = false;
race1.ms.sb.dispatch('updateend');
ok(race1.ms.ended, 'the updateend after the append ends the source');
ok(!music_video_mse.end_pending, 'the pending end is cleared once it ran');
ok(music_video_mse.end_timer != null, 'the fallback is armed after the source ends');
fireEndTimer(music_video_mse);
fireEndTimer(music_video_mse);
is(advances - before1, 1, 'the fallback advances the queue exactly once');
document.getElementById('music_video_mse').dispatch('ended');
is(advances - before1, 1, 'a later ended event cannot advance twice');

// (2) `end` while the SourceBuffer is updating: it ends only after updateend.
var race2 = mseBegin(10, 'race2');
music_video_mse.primary = true;
var before2 = advances;
mseOpen(race2);
race2.sock.message(new ArrayBuffer(4));
race2.sock.message(JSON.stringify({ type: 'end' }));
ok(music_video_mse.end_pending, 'end while updating is held pending');
ok(!race2.ms.ended, 'the source waits for the append to finish');
race2.ms.sb.updating = false;
race2.ms.sb.dispatch('updateend');
ok(race2.ms.ended, 'the updateend edge ends the source');
fireEndTimer(music_video_mse);
fireEndTimer(music_video_mse);
is(advances - before2, 1, 'the updateend end advances once');

// (3) `end` behind queued chunks: every chunk is appended before ending.
var race3 = mseBegin(15, 'race3');
music_video_mse.primary = true;
var before3 = advances;
mseOpen(race3);
race3.sock.message(new ArrayBuffer(4));
race3.sock.message(JSON.stringify({ type: 'end' }));
race3.sock.message(new ArrayBuffer(4));
race3.sock.message(new ArrayBuffer(4));
ok(!race3.ms.ended, 'an end behind queued chunks waits');
race3.ms.sb.updating = false;
race3.ms.sb.dispatch('updateend');
ok(!race3.ms.ended, 'one queued chunk is still being appended');
race3.ms.sb.updating = false;
race3.ms.sb.dispatch('updateend');
ok(!race3.ms.ended, 'the last queued chunk is still being appended');
race3.ms.sb.updating = false;
race3.ms.sb.dispatch('updateend');
ok(race3.ms.ended, 'the source ends only after the queue drains');
is(race3.ms.sb.appended.length, 3, 'every queued chunk was appended before ending');
fireEndTimer(music_video_mse);
fireEndTimer(music_video_mse);
is(advances - before3, 1, 'the drained queue advances once');

// A tail longer than the fallback grace must not be cut off at the end: while
// the overlay clock is still moving the timer re-arms; only a stalled tail (the
// case the fallback exists for) advances the queue.
var race4 = mseBegin(20, 'race4');
music_video_mse.primary = true;
var before4 = advances;
mseOpen(race4);
race4.sock.message(new ArrayBuffer(4));
race4.sock.message(JSON.stringify({ type: 'end' }));
race4.ms.sb.updating = false;
race4.ms.sb.dispatch('updateend');
ok(race4.ms.ended, 'the tail run ends its source');
var tail = document.getElementById('music_video_mse');
tail.currentTime = 21;
fireEndTimer(music_video_mse);
is(advances - before4, 0, 'a tail that is still moving is not cut short');
tail.currentTime = 21;
fireEndTimer(music_video_mse);
is(advances - before4, 1, 'a tail that has stalled advances once');

// A run that started at the file's head and never presented a frame is a failed
// start, not the end of the episode. The fallback rebuilds it instead of
// spending the next queue row on an episode that never played.
var failRun = mseBegin(0, 'failed-start');
music_video_mse.primary = true;
var beforeFail = advances;
mseOpen(failRun);
failRun.sock.message(new ArrayBuffer(4));
failRun.sock.message(JSON.stringify({ type: 'end' }));
failRun.ms.sb.updating = false;
failRun.ms.sb.dispatch('updateend');
music_video_mse.anchored = false;
fireEndTimer(music_video_mse);
fireEndTimer(music_video_mse);
is(advances - beforeFail, 0, 'a failed start at the head does not advance the queue');
ok(music_video_mse.reconnect_timer != null, 'it rebuilds the run instead');
musicVideoMseStop();

// A stop forgets the end state, so a new run cannot inherit a pending end.
musicVideoMseStop();
ok(!music_video_mse.end_pending && !music_video_mse.end_advanced && music_video_mse.end_timer == null,
	'a stop clears the pending end, the advance guard and the fallback');
setTimeout = realEndSetTimeout;
clearTimeout = realEndClearTimeout;

// --- a reconnect across a queue advance starts the new row at its head ------
// A window that was not front when an episode ended skips its own Stop/Start,
// so the queue moves to the next episode while the overlay still shows the
// old one at its last second. A reconnect must not carry that second into the
// new file: starting the new episode there gives it one 0.1 s fragment and the
// queue advances again, skipping the episode. The reconnect sees a different
// file at the head and starts it through the ordinary path, at second 0.
musicVideoMseStop();
tree.songs = [ { type: 'video', file: '/films/a.avi' }, { type: 'video', file: '/films/b.avi' } ];
tree.sound = v;
v.currentTime = 0;
v.start_at = 0;
v.paused = false;
v.ended = false;
music_video.local_engine = 'compat';
music_video.local_audio = 'browser';
music_video_want_play = 1;
musicVideoMseStart();
var staleRun = sockets[sockets.length - 1];
staleRun.open();
staleRun.message(JSON.stringify({
	type: 'stream', stream: 'stale1', start: 0, format: 'fmp4', codec: 'avc1.42C01F'
}));
var staleMs = music_video_mse.ms;
staleMs.readyState = 'open';
staleMs.dispatch('sourceopen');
music_video_mse.primary = true;
staleRun.message(new ArrayBuffer(4));
staleMs.sb.updating = false;
staleMs.sb.dispatch('updateend');
flushRAF();
music_video_mse.anchored = true;
document.getElementById('music_video_mse').currentTime = 200;
// the queue advances without the MSE's own Stop (the inactive-window advance)
tree.songs.shift();
tree.sound.start_at = 0;
v.currentTime = 0;
mse_start_calls = 0;

// The reconnect delay is a timer; run it at once so the hello is inspectable.
var reconnectQueue = [];
var realReconnectSetTimeout = setTimeout;
var realReconnectClearTimeout = clearTimeout;
setTimeout = function(fn, ms) { reconnectQueue.push(fn); return reconnectQueue.length; };
clearTimeout = function(id) { if (id) { reconnectQueue[id - 1] = null; } };
musicVideoMseReconnect();
setTimeout = realReconnectSetTimeout;
clearTimeout = realReconnectClearTimeout;
for (var rq = 0; rq < reconnectQueue.length; rq++) {
	if (reconnectQueue[rq]) { reconnectQueue[rq](); }
}
var nextRun = sockets[sockets.length - 1];
nextRun.open();
var nextHello = JSON.parse(nextRun.sent[0]);
is(nextHello.file, '/films/b.avi', 'the reconnect names the episode now at the head of the queue');
is(nextHello.time, 0, 'and starts it at its own head, not the old episode\'s last second');
is(mse_start_calls, 1, 'the old run is torn down and the new row started the ordinary way');
musicVideoMseStop();
music_video_want_play = 0;

// The same guard on a direct Start (a wake, a play, or a live replan): the
// overlay still shows a.avi at 200 while the queue holds b.avi, so Start must
// not read a.avi's clock as b.avi's playhead.
musicVideoMseStop();
tree.songs = [ { type: 'video', file: '/films/a.avi' }, { type: 'video', file: '/films/b.avi' } ];
tree.sound = v;
v.currentTime = 0;
v.start_at = 0;
v.paused = false;
v.ended = false;
music_video_want_play = 1;
musicVideoMseStart();
var directRun = sockets[sockets.length - 1];
directRun.open();
directRun.message(JSON.stringify({
	type: 'stream', stream: 'direct1', start: 0, format: 'fmp4', codec: 'avc1.42C01F'
}));
var directMs = music_video_mse.ms;
directMs.readyState = 'open';
directMs.dispatch('sourceopen');
music_video_mse.primary = true;
music_video_mse.anchored = true;
document.getElementById('music_video_mse').currentTime = 200;
tree.songs.shift();
tree.sound.start_at = 0;
v.currentTime = 0;
musicVideoMseStart();
var directNext = sockets[sockets.length - 1];
directNext.open();
var directHello = JSON.parse(directNext.sent[0]);
is(directHello.file, '/films/b.avi', 'a direct Start names the new row');
is(directHello.time, 0, 'and does not read the old row\'s clock as its playhead');
musicVideoMseStop();
music_video_want_play = 0;

// --- the engine's program handoff advances the queue, not the MSE ----------
var progRun = mseStartAt(5);
mseAppend(progRun);
tree.past_songs = [];
tree.songs = [ { file: 'a.avi', type: 'video' }, { file: 'b.avi', type: 'video' } ];
musicVideoMseProgram({ type: 'program', file: 'b.avi', start: 120, duration: 90, video_codec: 'h264', audio_codec: 'mp3' });
is(music_video_mse.program_start, 120, 'the episode offset is remembered');
is(tree.songs[0].file, 'b.avi', 'the queue advanced to the next episode');
is(tree.past_songs.length, 1, 'and the finished episode moved to the past');
is(music_video_mse.probe.duration, 90, 'the probe follows the new episode');
musicVideoMseStop();

// --- teardown removes the observer and the overlay -----------------------
var finalRun = mseStartAt(3);
mseAppend(finalRun);
var watched = music_video_mse.observer;
ok(!!watched, 'a running overlay watches #video for dress changes');
musicVideoMseStop();
ok(music_video_mse.observer === null, 'teardown forgets the observer');
ok(watched && watched.active === false, 'and disconnects it');
is(document.getElementById('music_video_mse'), null, 'and removes the overlay');
musicVideoMseStop();
ok(true, 'stop is idempotent');

// --- the capability probe decides the run --------------------------------
// The server probes the file and sends one `probe` frame; the browser answers
// with exactly one `start` once #video has metadata, and stops when it can draw
// neither. isTypeSupported knows only H.264 here; canPlayType follows the
// element's playableTypes list.
function probeOpen(probe, ready) {
	musicVideoMseStop();
	tree.songs[0].type = 'video';
	tree.songs[0].file = probe.file || '/films/probe.mkv';
	v.videoWidth = 0;
	v.videoHeight = 0;
	musicVideoMseStart();
	var sock = sockets[sockets.length - 1];
	sock.open();
	if (ready) { v.readyState = 4; v.duration = probe.duration || 0; }
	else { v.readyState = 0; v.duration = NaN; }
	sock.message(JSON.stringify(probe));
	return sock;
}
function startCount(sock) {
	var n = 0;
	for (var i = 0; i < sock.sent.length; i++) {
		var d = null;
		try { d = JSON.parse(sock.sent[i]); } catch (e) { continue; }
		if (d && d.type === 'control' && d.action === 'start') { n++; }
	}
	return n;
}
function controlCount(sock, action) {
	var n = 0;
	for (var i = 0; i < sock.sent.length; i++) {
		var d = null;
		try { d = JSON.parse(sock.sent[i]); } catch (e) { continue; }
		if (d && d.type === 'control' && d.action === action) { n++; }
	}
	return n;
}
function lastControl(sock, action) {
	var out = null;
	for (var i = 0; i < sock.sent.length; i++) {
		var d = null;
		try { d = JSON.parse(sock.sent[i]); } catch (e) { continue; }
		if (d && d.type === 'control' && d.action === action) { out = d; }
	}
	return out;
}

// HEVC MP4: the browser demuxes the container and plays the AAC, but reports no
// videoWidth. With metadata present (readyState 4) the engine starts at once and
// draws the muted overlay while #video keeps the sound.
var hevcProbe = {
	type: 'probe', file: '/films/probe.mp4', container: 'mp4', format: 'mp4',
	video_codec: 'hevc', audio_codec: 'aac', width: 0, height: 0, fps: 30, duration: 120,
	container_mime: 'video/mp4', video_mime: 'video/mp4; codecs="hvc1.1.6.L93.B0"',
	audio_mime: 'audio/mp4; codecs="mp4a.40.2"'
};
// HEVC: the browser plays the audio but not the picture, so full_play is false
// and the mp4 container can carry a muted engine picture beside #video's sound.
v.playableTypes = ['audio/mp4'];
var hevcSock = probeOpen(hevcProbe, true);
is(startCount(hevcSock), 1, 'HEVC probe: the browser keeps the audio, one start is sent');
ok(music_video_mse.active, 'HEVC probe: the engine picture run stays active');
hevcSock.message(JSON.stringify(hevcProbe));
is(startCount(hevcSock), 1, 'a repeated probe sends no second start');

// A full reconnect (a seek with no live socket) sends a fresh hello and gets a
// fresh probe, so the started guard must clear for the new probe's start.
hevcSock.readyState = 3;
music_video_mse.ws = null;
v.currentTime = 100;
musicVideoMseSeek();
var reSock = sockets[sockets.length - 1];
ok(reSock !== hevcSock, 'a missing-socket seek opens a fresh socket');
ok(!music_video_mse.started, 'the reconnect clears the started guard');
reSock.open();
v.readyState = 4;
reSock.message(JSON.stringify(hevcProbe));
is(startCount(reSock), 1, 'the fresh probe sends its own start');

// AVI: the browser cannot demux the container or play its audio, so the engine
// now carries both. Compatibility starts the engine and the overlay becomes the
// media element (primary).
v.playableTypes = ['audio/mpeg'];
var aviSock = probeOpen({
	type: 'probe', file: '/films/probe.avi', container: 'avi', format: 'avi',
	video_codec: 'mpeg4', audio_codec: 'mp3', width: 640, height: 480, fps: 25, duration: 90,
	container_mime: 'video/x-msvideo', video_mime: 'video/x-msvideo; codecs="mp4v"',
	audio_mime: 'audio/mpeg'
}, true);
is(startCount(aviSock), 1, 'AVI probe: the engine now carries its sound');
ok(music_video_mse.active, 'AVI probe: the overlay stays active');
ok(music_video_mse.primary, 'AVI probe: the overlay is the media element');

// MKV the browser rejects (HEVC): no full play, and Matroska is not a
// demuxable container for the muted-picture path, so the engine is primary.
v.playableTypes = [];
var mkvSock = probeOpen({
	type: 'probe', file: '/films/probe.mkv', container: 'matroska', format: 'matroska',
	video_codec: 'hevc', audio_codec: 'aac', width: 1280, height: 720, fps: 30, duration: 80,
	container_mime: 'video/x-matroska', video_mime: 'video/x-matroska; codecs="hvc1.1.6.L93.B0"',
	audio_mime: 'video/x-matroska; codecs="mp4a.40.2"'
}, true);
is(startCount(mkvSock), 1, 'MKV the browser rejects: the engine carries its sound');
ok(music_video_mse.active, 'MKV rejected: the overlay stays active');
ok(music_video_mse.primary, 'MKV rejected: the overlay is the media element');

// MKV the browser claims to play whole (H.264/AAC): full_play still needs a
// demuxable container, and Matroska is not one (WebKitGTK claims AVI/MKV types
// it then cannot decode), so compatibility goes engine-primary here too.
// The live Doctor Who file is this case.
var mkvPlayProbe = {
	type: 'probe', file: '/films/probe.mkv', container: 'matroska', format: 'matroska',
	video_codec: 'h264', audio_codec: 'aac', width: 1280, height: 720, fps: 30, duration: 80,
	container_mime: 'video/x-matroska', video_mime: 'video/x-matroska; codecs="avc1.42C01F"',
	audio_mime: 'video/x-matroska; codecs="mp4a.40.2"'
};
v.playableTypes = ['video/x-matroska'];
var mkvPlaySock = probeOpen(mkvPlayProbe, true);
is(startCount(mkvPlaySock), 1, 'MKV the browser claims: compatibility still starts the engine');
ok(music_video_mse.active, 'MKV claimed playable: the overlay stays active');
ok(music_video_mse.primary, 'MKV claimed playable: the overlay is the media element');

// Audio-only: #video already plays it, so there is nothing for the overlay.
v.playableTypes = [];
var audioSock = probeOpen({
	type: 'probe', file: '/films/probe.m4a', container: 'mp4', format: 'mp4',
	video_codec: '', audio_codec: 'aac', width: 0, height: 0, fps: 0, duration: 200,
	container_mime: 'audio/mp4', video_mime: '', audio_mime: 'audio/mp4'
}, true);
is(startCount(audioSock), 0, 'audio-only probe: no start is sent');
ok(!music_video_mse.active, 'audio-only probe: the overlay stops');

// H.264 baseline/High 8-bit: the browser decodes it, so the overlay stops and
// #video keeps both picture and sound. The engine is only for browser-rejected
// files, so a decodable video never starts it.
v.playableTypes = ['video/mp4', 'audio/mp4'];
var h264Probe = {
	type: 'probe', file: '/films/probe.mp4', container: 'mp4', format: 'mp4',
	video_codec: 'h264', audio_codec: 'aac', width: 1280, height: 720, fps: 30, duration: 60,
	container_mime: 'video/mp4', video_mime: 'video/mp4; codecs="avc1.42C01F"',
	audio_mime: 'audio/mp4; codecs="mp4a.40.2"'
};
v.playableTypes = ['video/mp4'];
var h264Sock = probeOpen(h264Probe, true);
is(startCount(h264Sock), 0, 'H.264 baseline: the browser decodes it, no engine start');
ok(!music_video_mse.active, 'H.264 baseline: the overlay stops');
is(document.getElementById('music_video_mse'), null, 'H.264 baseline: the overlay is removed');

// High 10 H.264: the browser refuses the profile (isTypeSupported false) but
// demuxes the container and plays the audio, so the engine draws the picture and
// #video keeps the sound. With metadata present it starts exactly once.
// High 10 H.264: the browser refuses the profile but plays the audio; the
// combined full-play MIME is refused, so the mp4 container takes the muted
// engine picture while #video keeps the sound.
v.playableTypes = ['audio/mp4'];
var high10Sock = probeOpen({
	type: 'probe', file: '/films/probe.mp4', container: 'mp4', format: 'mp4',
	video_codec: 'h264', audio_codec: 'aac', width: 1920, height: 1080, fps: 30, duration: 75,
	container_mime: 'video/mp4', video_mime: 'video/mp4; codecs="avc1.6E0028"',
	audio_mime: 'audio/mp4; codecs="mp4a.40.2"'
}, true);
is(startCount(high10Sock), 1, 'High 10 probe the browser refuses: exactly one start');
ok(music_video_mse.active, 'High 10 probe: the engine draws the picture');

// The local-engine choice (default Compatibility) gates the same probe three
// ways. Compatibility is the slice 1 gate above; Browser never opens the
// socket; Engine always draws the picture, so an H.264 file the browser could
// show itself is still routed through the engine, and a container the browser
// cannot open is picture-only as soon as the probe names a video codec.
music_video.local_engine = 'browser';
musicVideoMseStop();
var browserBefore = sockets.length;
tree.songs[0].type = 'video';
tree.songs[0].file = '/films/probe.mp4';
musicVideoMseStart();
is(sockets.length, browserBefore, 'Browser: no MSE socket is opened');
ok(!music_video_mse.active, 'Browser: the overlay stays off and #video keeps picture and sound');

music_video.local_engine = 'compat';
v.playableTypes = ['video/mp4'];
var compatH264 = probeOpen(h264Probe, true);
is(startCount(compatH264), 0, 'Compatibility: a decodable H.264 keeps the browser picture, no start');
v.playableTypes = ['audio/mp4'];
var compatHevc = probeOpen(hevcProbe, true);
is(startCount(compatHevc), 1, 'Compatibility: HEVC starts the engine picture once');
ok(!music_video_mse.primary, 'Compatibility: HEVC keeps the browser sound');

music_video.local_engine = 'engine';
v.playableTypes = ['video/mp4'];
var engineH264 = probeOpen(h264Probe, true);
is(startCount(engineH264), 1, 'Engine: an H.264 probe starts the engine picture');
ok(music_video_mse.active, 'Engine: the H.264 overlay stays active');
ok(!music_video_mse.primary, 'Engine: H.264 keeps the browser sound');
v.playableTypes = ['video/x-matroska'];
var engineMkvPlay = probeOpen(mkvPlayProbe, true);
is(startCount(engineMkvPlay), 1, 'Engine: an MKV the browser plays whole draws the engine picture');
ok(music_video_mse.primary, 'Engine: that MKV is engine-primary (Matroska is not demuxable for the browser-sound path)');
// AVI: the browser can neither demux the container nor play its audio, so there
// is no sound and no metadata to wait for. Picture-only starts at once.
v.playableTypes = ['audio/mpeg'];
var engineAvi = probeOpen({
	type: 'probe', file: '/films/probe.avi', container: 'avi', format: 'avi',
	video_codec: 'mpeg4', audio_codec: 'mp3', width: 640, height: 480, fps: 25, duration: 90,
	container_mime: 'video/x-msvideo', video_mime: 'video/x-msvideo; codecs="mp4v"',
	audio_mime: 'audio/mpeg'
}, false);
is(startCount(engineAvi), 1, 'Engine: AVI starts the engine media');
ok(music_video_mse.active, 'Engine: the AVI overlay stays active');
ok(music_video_mse.primary, 'Engine: the AVI overlay is primary');
// A muxed stream carries the sound into the primary overlay: the element is
// unmuted, #video is parked muted, and the SourceBuffer MIME names both codecs.
engineAvi.message(JSON.stringify({
	type: 'stream', stream: 'savi', start: 0, format: 'fmp4', codec: 'avc1.42C01F',
	audio_codec: 'mp4a.40.2', mime: 'video/mp4; codecs="avc1.42C01F, mp4a.40.2"'
}));
is(music_video_mse.audio, 'mp4a.40.2', 'Engine audio: the stream names the AAC audio codec');
var primaryOverlay = document.getElementById('music_video_mse');
ok(primaryOverlay && primaryOverlay.muted === false, 'Engine audio: the primary overlay is unmuted');
ok(v.muted === true, 'Engine audio: #video is parked muted');
var primaryMs = music_video_mse.ms;
if (primaryMs) {
	primaryMs.readyState = 'open';
	primaryMs.dispatch('sourceopen');
}
ok(primaryMs && primaryMs.sb && /mp4a\.40\.2/.test(primaryMs.sb.codec),
	'Engine audio: the SourceBuffer MIME carries the audio codec');

// A person's seek in primary reads the overlay's clock, not the parked #video
// (which has no metadata and sits at 0). The engine seek lands at the target,
// and the fresh source is shifted and parked there rather than re-anchoring at 0.
primaryOverlay.currentTime = 30;
musicVideoMseSeek();
is(controlCount(engineAvi, 'seek'), 1, 'primary seek: one engine seek is sent');
var seekMsg = lastControl(engineAvi, 'seek');
is(seekMsg && seekMsg.time, 30, 'primary seek: the target is the overlay clock, not #video');
ok(music_video_mse.awaiting, 'primary seek: the replaced run drops its bytes');
engineAvi.message(JSON.stringify({
	type: 'stream', stream: 'savi30', start: 30, format: 'fmp4', codec: 'avc1.42C01F',
	audio_codec: 'mp4a.40.2', mime: 'video/mp4; codecs="avc1.42C01F, mp4a.40.2"'
}));
is(music_video_mse.start, 30, 'primary seek: the new stream starts at the target');
var msSeek = music_video_mse.ms;
if (msSeek) {
	msSeek.readyState = 'open';
	msSeek.dispatch('sourceopen');
}
is(msSeek && msSeek.sb && msSeek.sb.timestampOffset, 30,
	'primary seek: the fresh SourceBuffer is shifted to the target');
engineAvi.message(new ArrayBuffer(4));
if (msSeek && msSeek.sb) { msSeek.sb.updating = false; msSeek.sb.dispatch('updateend'); }
ok(Math.abs(primaryOverlay.currentTime - 30) < 1, 'primary seek: the picture parks at the target on the first fragment, not 0');
// The parked #video has no source, so its paused state cannot release the
// overlay; the play intent set at load/play must. An appended fragment anchors
// the primary picture and the intent starts it.
music_video_want_play = 1;
engineAvi.message(new ArrayBuffer(4));
if (msSeek && msSeek.sb) {
	msSeek.sb.updating = false;
	msSeek.sb.dispatch('updateend');
}
flushRAF();
ok(music_video_mse.anchored, 'primary anchor: the first fragment anchors the picture');
ok(primaryOverlay.paused === false, 'primary anchor: the play intent starts the overlay');
music_video_want_play = 0;
music_video.local_engine = 'compat';

// A pedal must not demote an engine-only row: AVI/MPG have no browser picture
// or sound, so a pedal switches the engine on but leaves the row primary. The
// blank parked #video is itself the ready signal, so the start is not held.
musicVideoFxActive = function() { return true; };
v.playableTypes = ['audio/mpeg'];
var aviFxSock = probeOpen({
	type: 'probe', file: '/films/probe.avi', container: 'avi', format: 'avi',
	video_codec: 'mpeg4', audio_codec: 'mp3', width: 640, height: 480, fps: 25, duration: 90,
	container_mime: 'video/x-msvideo', video_mime: 'video/x-msvideo; codecs="mp4v"',
	audio_mime: 'audio/mpeg'
}, false);
is(startCount(aviFxSock), 1, 'AVI + fx: the engine-only row starts without waiting on metadata');
ok(music_video_mse.started, 'AVI + fx: the deferred start resolved from the blank element');
ok(!music_video_mse.start_pending, 'AVI + fx: no metadata wait is left pending');
ok(music_video_mse.active, 'AVI + fx: the run stays active');
ok(music_video_mse.primary, 'AVI + fx: the overlay stays primary, not a muted picture over a blank #video');
musicVideoFxActive = function() { return false; };

// StartRun on a socket that is not open yet arms a pending start; onopen
// retries it after the hello instead of dropping it.
var pendingRun = mseStartAt(4);
pendingRun.sock.readyState = 0;
musicVideoMseStartRun();
ok(music_video_mse.start_pending, 'closed socket: the start is armed, not dropped');
is(startCount(pendingRun.sock), 0, 'closed socket: nothing is sent yet');
v.readyState = 4;
v.duration = 120;
pendingRun.sock.open();
is(startCount(pendingRun.sock), 1, 'onopen retries the pending start once');

// --- a live overlay clamps an unbuffered target; the engine gets the intent ---
// Setting an unbuffered second on a live MSE overlay clamps currentTime to the
// old buffered spot, so reading it back would name the old position. The seek
// bar and the picture gesture pass the intended second explicitly; the engine
// must target it exactly once, and the clamped element's own seeking adds none.
var clampRun = mseStartAt(10);
mseAppend(clampRun);
music_video_mse.primary = true; // the overlay is the clock
var clampOverlay = document.getElementById('music_video_mse');
var clampBase = controlCount(clampRun.sock, 'seek');
// The browser refuses the far seek and the clock stays at the old buffered spot.
clampOverlay._currentTime = clampRun.ms.sb.timestampOffset || 10;
// Without an explicit target the read-back names the old second and dedups.
musicVideoMseSeek();
is(controlCount(clampRun.sock, 'seek') - clampBase, 0,
	'seek clamp: reading the clamped clock back sends no seek');
// With the intended second, one engine seek carries it exactly.
musicVideoMseSeek(3600);
is(controlCount(clampRun.sock, 'seek') - clampBase, 1,
	'seek clamp: an explicit target sends exactly one engine seek');
var clampMsg = lastControl(clampRun.sock, 'seek');
is(clampMsg && clampMsg.time, 3600,
	'seek clamp: the engine targets the intended second, not the clamped clock');
// The element's own delayed seeking/seeked (the clamped read-back) add nothing.
var clampOverlay2 = document.getElementById('music_video_mse');
if (clampOverlay2) { clampOverlay2.dispatch('seeking'); clampOverlay2.dispatch('seeked'); }
is(controlCount(clampRun.sock, 'seek') - clampBase, 1,
	'seek clamp: the clamped element\'s seeking adds no second engine seek');
music_video_mse.primary = false;

// --- a live FX replan keeps the run: no stop/start, no gap -------------------
var replanRun = mseStartAt(5);
// The probe's `start` is what marks the run started on the client.
musicVideoMseStartRun();
mseAppend(replanRun);
ok(music_video_mse.started, 'replan: the run is started');
var replanSockets = sockets.length;
// The rack builder the plan rides; declared late so the earlier hello did not
// carry it.
musicVideoFxPlan = function() { return { inserts: [ { name: 'sepia' } ] }; };
// An fx apply (musicVideoFxApply) reads the rack and re-plans the engine.
musicVideoEngineReplan();
is(controlCount(replanRun.sock, 'replan'), 1, 'replan: an fx apply sends one replan control');
is(sockets.length, replanSockets, 'replan: no new socket is opened (no stop/start)');
is(replanRun.sock.readyState, 1, 'replan: the live socket stays open');
var replanMsg = lastControl(replanRun.sock, 'replan');
ok(replanMsg && replanMsg.inserts && replanMsg.inserts[0] && replanMsg.inserts[0].name === 'sepia',
	'replan: the new rack rides the control');
is(replanMsg && replanMsg.time, 5, 'replan: the live playhead rides the control too');
// The route answers `replanned`: stream, buffer and playhead all stay, and the
// muted picture is rebased at once and again on the first rebuilt fragment.
var keptMs = music_video_mse.ms;
var keptSb = music_video_mse.sb;
var keptStream = music_video_mse.stream;
var replanOverlay = document.getElementById('music_video_mse');
v.currentTime = 50;
replanOverlay.currentTime = 40;
replanRun.sock.message(JSON.stringify({ type: 'replanned', rebind: 0 }));
ok(music_video_mse.ms === keptMs, 'replanned: the MediaSource is the same object');
ok(music_video_mse.sb === keptSb, 'replanned: the SourceBuffer is kept');
is(music_video_mse.stream, keptStream, 'replanned: the stream id is unchanged');
is(replanOverlay.currentTime, 50, 'replanned: the picture rebases onto the sound at once');
ok(music_video_mse.replan_sync, 'replanned: the first rebuilt fragment will rebase again');
v.currentTime = 60;
replanOverlay.currentTime = 50;
mseAppend(replanRun);
is(replanOverlay.currentTime, 60, 'replanned append: the rebuilt fragment rebases again');
ok(!music_video_mse.replan_sync, 'replanned append: the flag is cleared');
// A fallback full restart arrives as a fresh `stream` and resets the source.
replanRun.sock.message(JSON.stringify({
	type: 'stream', stream: 'rebound', start: 5, format: 'fmp4', codec: 'avc1.42C01F'
}));
ok(music_video_mse.ms !== keptMs, 'rebind stream: a fresh MediaSource replaces the old one');
is(music_video_mse.stream, 'rebound', 'rebind stream: the new run is named');

// --- pause idles the engine; the paused frame stays ------------------------
// The anchor's own initial #video pause must not reach the engine: only a live,
// anchored, started run takes a transport control. The overlay and its
// MediaSource stay intact, so the paused frame keeps showing.
music_video_mse.primary = true;
var idleRun = mseStartAt(8);
musicVideoMseStartRun();
mseAppend(idleRun);
// mseStartAt's Stop resets primary; set it once the run is anchored.
music_video_mse.primary = true;
var idleOverlay = document.getElementById('music_video_mse');
var idleSockets = sockets.length;
idleOverlay.paused = true;
idleOverlay.dispatch('pause');
is(controlCount(idleRun.sock, 'pause'), 1, 'primary pause: one pause control reaches the engine');
is(sockets.length, idleSockets, 'primary pause: no new socket');
is(idleRun.sock.readyState, 1, 'primary pause: the socket stays open');
ok(music_video_mse.ms && music_video_mse.sb, 'primary pause: the MediaSource is kept');
var idlePause = lastControl(idleRun.sock, 'pause');
is(idlePause && idlePause.time, idleOverlay.currentTime, 'primary pause: the paused second rides the control');
ok(idleOverlay.paused, 'primary pause: the overlay keeps its paused frame');
idleOverlay.dispatch('play');
is(controlCount(idleRun.sock, 'resume'), 1, 'primary play: one resume control');
ok(music_video_mse.ms && music_video_mse.sb, 'primary play: the same MediaSource resumes');

// The muted-picture path idles the engine too, while the browser keeps the sound.
music_video_mse.primary = false;
var soundRun = mseStartAt(9);
musicVideoMseStartRun();
mseAppend(soundRun);
v.paused = true;
v.dispatch('pause');
is(controlCount(soundRun.sock, 'pause'), 1, 'non-primary pause: the engine is idled');
ok(!music_video_mse.overlay || music_video_mse.overlay.paused, 'non-primary pause: the muted picture pauses too');
v.paused = false;
v.dispatch('play');
is(controlCount(soundRun.sock, 'resume'), 1, 'non-primary play: the engine resumes');

// --- a play asks whether the engine run is still there ----------------------
// A suspended laptop or a recycled worker leaves a socket that looks open and
// an MSE that still answers play(). The route's answer decides: a live run is
// resumed, a dead or replaced one is rebuilt at the second the person left.
var liveRun = mseStartAt(12);
musicVideoMseStartRun();
mseAppend(liveRun);
music_video_mse.primary = true;
music_video_want_play = 1;
var liveOverlay = document.getElementById('music_video_mse');
liveOverlay.paused = true;
var liveBase = controlCount(liveRun.sock, 'resume');
ok(musicVideoMsePlayCheck(12), 'play check: an anchored primary run is checked');
is(controlCount(liveRun.sock, 'state'), 1, 'play check: the route is asked for its state');
var liveAsk = lastControl(liveRun.sock, 'state');
ok(liveAsk && liveAsk.seq != null, 'play check: the ask carries a sequence');
liveRun.sock.message(JSON.stringify({
	type: 'state', seq: liveAsk.seq, stream: music_video_mse.stream,
	started: 1, running: 1, owner: 1, stream_sink: 1
}));
is(controlCount(liveRun.sock, 'resume') - liveBase, 1, 'play check: a live run is resumed');
ok(!liveOverlay.paused, 'play check: the live picture plays');

// A run the engine no longer has is rebuilt at the playhead, not resumed.
var deadRun = mseStartAt(15);
musicVideoMseStartRun();
mseAppend(deadRun);
music_video_mse.primary = true;
music_video_want_play = 1;
musicVideoMsePlayCheck(15);
var deadAsk = lastControl(deadRun.sock, 'state');
ok(deadAsk && deadAsk.seq != null, 'dead run: the state is asked');
deadRun.sock.message(JSON.stringify({
	type: 'state', seq: deadAsk.seq, stream: music_video_mse.stream,
	started: 1, running: 0, owner: 1, stream_sink: 1
}));
ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
	'dead run: the picture is rebuilt instead of resumed');
is(music_video_mse.resume_at, 15, 'dead run: the rebuild resumes where it left');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}

// A replaced stream is not the picture on screen, even if the engine is busy.
var replacedRun = mseStartAt(18);
musicVideoMseStartRun();
mseAppend(replacedRun);
music_video_mse.primary = true;
music_video_want_play = 1;
musicVideoMsePlayCheck(18);
var replacedAsk = lastControl(replacedRun.sock, 'state');
replacedRun.sock.message(JSON.stringify({
	type: 'state', seq: replacedAsk.seq, stream: 'not-our-run',
	started: 1, running: 1, owner: 1, stream_sink: 1
}));
ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
	'replaced stream: the picture is rebuilt');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}

// A socket this side still thinks is open but that has gone away is reported
// not alive at once, so the tap rebuilds rather than waiting.
var goneRun = mseStartAt(21);
musicVideoMseStartRun();
mseAppend(goneRun);
music_video_mse.primary = true;
music_video_want_play = 1;
goneRun.sock.readyState = 3;
musicVideoMsePlayCheck(21);
ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
	'gone socket: a play rebuilds the run');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}

	// --- a sleep/wake re-checks the engine, but only if it was playing --------
	// A paused picture must survive a sleep untouched; a playing one is resumed
	// or rebuilt at the second it left. The clock gap a sleep leaves is handled by
	// the stall poll, and the page's own return events are the secondary triggers.
	music_video.local_engine = 'compat';

	// Paused before sleep: the wake does nothing at all.
	music_video_want_play = 0;
	var pausedWake = mseStartAt(12);
	musicVideoMseStartRun();
	mseAppend(pausedWake);
	music_video_mse.primary = true;
	var pausedOverlay = document.getElementById('music_video_mse');
	pausedOverlay.paused = true;
	music_video_mse.wake_at = 0;
	var pausedAsk = controlCount(pausedWake.sock, 'state');
	ok(musicVideoWakeCheck('clock') === false, 'wake: a picture paused before sleep is not resumed');
	is(controlCount(pausedWake.sock, 'state'), pausedAsk, 'wake: a paused picture sends no liveness ask');
	is(controlCount(pausedWake.sock, 'resume'), 0, 'wake: no resume control for a paused picture');
	ok(pausedOverlay.paused, 'wake: the paused picture stays paused');

	// A real person's pause (marked just before the element pauses) clears the
	// play intent; the wake leaves the picture paused.
	music_video_want_play = 1;
	var userWake = mseStartAt(12);
	musicVideoMseStartRun();
	mseAppend(userWake);
	music_video_mse.primary = true;
	var userOverlay = document.getElementById('music_video_mse');
	musicVideoUserPauseMark();
	userOverlay.paused = true;
	userOverlay.dispatch('pause');
	is(music_video_want_play, 0, 'user pause: the play intent is cleared');
	ok(!music_video_mse.auto_paused, 'user pause: the run is not marked auto-paused');
	music_video_mse.wake_at = 0;
	var userAsk = controlCount(userWake.sock, 'state');
	ok(musicVideoWakeCheck('clock') === false, 'user pause then wake: no resume');
	is(controlCount(userWake.sock, 'state'), userAsk, 'user pause then wake: no liveness ask');
	ok(userOverlay.paused, 'user pause then wake: the picture stays paused');

	// An automatic pause (a machine sleep or a media suspend) has no user mark:
	// the play intent and playhead are kept so the wake resumes or rebuilds.
	music_video_want_play = 1;
	music_video_user_pause_at = 0;
	var autoWake = mseStartAt(12);
	musicVideoMseStartRun();
	mseAppend(autoWake);
	music_video_mse.primary = true;
	var autoOverlay = document.getElementById('music_video_mse');
	autoOverlay.paused = true;
	autoOverlay.dispatch('pause');
	is(music_video_want_play, 1, 'auto pause: the play intent is kept');
	ok(music_video_mse.auto_paused, 'auto pause: the run is marked auto-paused');
	is(music_video_mse.playhead, 12, 'auto pause: the playhead is kept');
	music_video_mse.wake_at = 0;
	ok(musicVideoWakeCheck('clock') === true, 'auto pause then wake: the run is re-checked');
	var autoAsk = lastControl(autoWake.sock, 'state');
	ok(autoAsk && autoAsk.seq != null, 'auto pause then wake: the route is asked');
	autoWake.sock.message(JSON.stringify({
		type: 'state', seq: autoAsk.seq, stream: music_video_mse.stream,
		started: 1, running: 1, owner: 1, stream_sink: 1
	}));
	ok(!autoOverlay.paused, 'auto pause then wake: the picture plays again');

	// A mark left by a user pause must not survive a real play: pause, play
	// again, then sleep must still auto-resume.
	music_video_want_play = 1;
	music_video_user_pause_at = 0;
	var replayWake = mseStartAt(12);
	musicVideoMseStartRun();
	mseAppend(replayWake);
	music_video_mse.primary = true;
	var replayOverlay = document.getElementById('music_video_mse');
	musicVideoUserPauseMark();
	ok(music_video_user_pause_at > 0, 'replay: a user pause is marked');
	replayOverlay.paused = false;
	replayOverlay.dispatch('play');
	is(music_video_user_pause_at, 0, 'replay: a real play clears the user-pause mark');
	replayOverlay.paused = true;
	replayOverlay.dispatch('pause');
	ok(music_video_mse.auto_paused, 'replay: the later automatic pause is marked auto-paused');
	music_video_mse.wake_at = 0;
	ok(musicVideoWakeCheck('clock') === true, 'replay: the wake still resumes after a play');
	var replayAsk = lastControl(replayWake.sock, 'state');
	ok(replayAsk && replayAsk.seq != null, 'replay: the route is asked to resume');
	replayWake.sock.message(JSON.stringify({
		type: 'state', seq: replayAsk.seq, stream: music_video_mse.stream,
		started: 1, running: 1, owner: 1, stream_sink: 1
	}));
	ok(!replayOverlay.paused, 'replay: the picture plays again');

	// Playing before sleep: the route is asked, and a live run is resumed.
	music_video_want_play = 1;
	var liveWake = mseStartAt(12);
	musicVideoMseStartRun();
	mseAppend(liveWake);
	music_video_mse.primary = true;
	var liveWakeOverlay = document.getElementById('music_video_mse');
	liveWakeOverlay.paused = true;
	music_video_mse.wake_at = 0;
	ok(musicVideoWakeCheck('clock') === true, 'wake: a picture that was playing is re-checked');
	var liveWakeAsk = lastControl(liveWake.sock, 'state');
	ok(liveWakeAsk && liveWakeAsk.seq != null, 'wake: the route is asked whether the run survived');
	liveWake.sock.message(JSON.stringify({
		type: 'state', seq: liveWakeAsk.seq, stream: music_video_mse.stream,
		started: 1, running: 1, owner: 1, stream_sink: 1
	}));
	is(controlCount(liveWake.sock, 'resume'), 1, 'wake: a live run is resumed');
	ok(!liveWakeOverlay.paused, 'wake: the live picture plays again');

	// A run the engine lost across the sleep is rebuilt at the presented second.
	var deadWake = mseStartAt(15);
	musicVideoMseStartRun();
	mseAppend(deadWake);
	music_video_mse.primary = true;
	music_video_mse.wake_at = 0;
	var deadWakeOverlay = document.getElementById('music_video_mse');
	deadWakeOverlay.paused = true;
	musicVideoWakeCheck('clock');
	var deadWakeAsk = lastControl(deadWake.sock, 'state');
	deadWake.sock.message(JSON.stringify({
		type: 'state', seq: deadWakeAsk.seq, stream: music_video_mse.stream,
		started: 1, running: 0, owner: 1, stream_sink: 1
	}));
	ok(music_video_mse.awaiting || music_video_mse.reconnect_timer != null,
		'wake: a run the engine lost is rebuilt');
	is(music_video_mse.resume_at, 15, 'wake: the rebuild resumes at the presented second');
	if (music_video_mse.reconnect_timer != null) {
		clearTimeout(music_video_mse.reconnect_timer);
		music_video_mse.reconnect_timer = null;
	}

	// A run released while asleep is started again at the recorded second.
	musicVideoMseStop();
	music_video_want_play = 1;
	tree.songs[0].type = 'video';
	tree.songs[0].file = '/films/probe.avi';
	v.currentTime = 0;
	tree.sound.start_at = 33;
	music_video_mse.playhead = 33;
	music_video_mse.wake_at = 0;
	var releasedSockets = sockets.length;
	ok(musicVideoWakeCheck('clock') === true, 'wake: a released engine run is started again');
	is(sockets.length, releasedSockets + 1, 'wake: the restart opens a fresh engine socket');
	ok(music_video_mse.active, 'wake: the engine run is active again');
	var releasedSock = sockets[sockets.length - 1];
	releasedSock.open();
	var releasedHello = JSON.parse(releasedSock.sent[0]);
	is(releasedHello.time, 33, 'wake: the restart hello carries the recorded second');

	// A hidden page is never resumed.
	var hiddenWake = mseStartAt(20);
	musicVideoMseStartRun();
	mseAppend(hiddenWake);
	music_video_mse.primary = true;
	music_video_mse.wake_at = 0;
	document.hidden = true;
	var hiddenAsk = controlCount(hiddenWake.sock, 'state');
	ok(musicVideoWakeCheck('clock') === false, 'wake: a hidden page is not resumed');
	is(controlCount(hiddenWake.sock, 'state'), hiddenAsk, 'wake: a hidden page sends no ask');
	document.hidden = false;

	// A cooldown stops a retry storm while a rebuild is already under way.
	var coolWake = mseStartAt(25);
	musicVideoMseStartRun();
	mseAppend(coolWake);
	music_video_mse.primary = true;
	music_video_mse.wake_at = 0;
	var coolOverlay = document.getElementById('music_video_mse');
	coolOverlay.paused = true;
	ok(musicVideoWakeCheck('clock') === true, 'wake: the first re-check is taken');
	is(controlCount(coolWake.sock, 'state'), 1, 'wake: it sends one liveness ask');
	var coolAsk = controlCount(coolWake.sock, 'state');
	ok(musicVideoWakeCheck('clock') === false, 'wake: a second re-check inside the cooldown is skipped');
	is(controlCount(coolWake.sock, 'state'), coolAsk, 'wake: the cooldown sends no second ask');

	// Focus alone is not a wake; a focus after a clock jump is.
	var focusWake = mseStartAt(30);
	musicVideoMseStartRun();
	mseAppend(focusWake);
	music_video_mse.primary = true;
	music_video_mse.wake_at = 0;
	music_video_mse.last_tick = Date.now();
	var focusAsk = controlCount(focusWake.sock, 'state');
	musicVideoWakeEvent('focus');
	is(controlCount(focusWake.sock, 'state'), focusAsk, 'wake: focus without a clock jump does not resume');
	music_video_mse.last_tick = Date.now() - (MUSIC_MSE_WAKE_GAP_MS + 1000);
	musicVideoWakeEvent('focus');
	is(controlCount(focusWake.sock, 'state'), focusAsk + 1, 'wake: focus after a clock jump re-checks the engine');
	musicVideoMseStop();
	music_video_want_play = 0;

// Probe before metadata: the start waits, then fires once when the sound reports
// metadata. musicVideoStart's loadedmetadata re-entry calls musicVideoMseMaybeStart
// (pinned by the static check above), so call it here as that re-entry would.
v.playableTypes = ['audio/mp4'];
var earlySock = probeOpen(hevcProbe, false);
is(startCount(earlySock), 0, 'probe before metadata: no start yet');
ok(music_video_mse.start_pending, 'probe before metadata: the start is pending');
ok(music_video_mse.start_timer != null, 'probe before metadata: a give-up timer is armed');
v.readyState = 4;
v.duration = 120;
musicVideoMseMaybeStart();
is(startCount(earlySock), 1, 'metadata readiness releases exactly one start');
musicVideoMseMaybeStart();
is(startCount(earlySock), 1, 'a second metadata re-entry sends no second start');

// Metadata timeout: a probe whose file never reports metadata gives up and
// leaves the browser path; fake timers fire the give-up deterministically.
var fakeTimers = [];
var realSetTimeout2 = setTimeout;
var realClearTimeout2 = clearTimeout;
setTimeout = function(fn, ms) { fakeTimers.push({ fn: fn, ms: ms, cancelled: false }); return fakeTimers.length - 1; };
clearTimeout = function(id) { if (id != null && fakeTimers[id]) { fakeTimers[id].cancelled = true; } };
v.playableTypes = ['audio/mp4'];
var lateSock = probeOpen(hevcProbe, false);
ok(music_video_mse.start_pending, 'metadata timeout: the start is pending first');
is(startCount(lateSock), 0, 'metadata timeout: no start before the timeout');
var giveUpId = music_video_mse.start_timer;
ok(giveUpId != null && fakeTimers[giveUpId] && fakeTimers[giveUpId].ms === MUSIC_MSE_START_LIMIT_MS,
	'metadata timeout: the give-up timer waits the start limit');
fakeTimers[giveUpId].fn();
ok(!music_video_mse.active, 'metadata timeout: the overlay gives up');
ok(!music_video_mse.start_pending, 'metadata timeout: the pending start is cleared');
is(document.getElementById('music_video_mse'), null, 'metadata timeout: the overlay is removed');
is(startCount(lateSock), 0, 'metadata timeout: the engine was never started');
setTimeout = realSetTimeout2;
clearTimeout = realClearTimeout2;

process.exit(fails ? 1 : 0);
JS

	close $fh;
	my $out = `$node $file 2>&1`;
	my $status = $?;
	unlink $file;
	is($status, 0, 'the MSE overlay harness passes in node')
		or diag($out);
	my $passed = () = $out =~ /^ok - /mg;
	cmp_ok($passed, '>=', 30, 'the node harness exercised start, stream, append, sync, seek and fallback');
}

# --- the start must not autoplay from audio-only data ----------------------
# The first fragment can leave readyState at 2 (audio) while the first video
# frame is still decoding; starting there put the picture behind the sound
# until a seek. The anchor waits for HAVE_FUTURE_DATA and canplay re-checks it.
like($js, qr/if \(m\.overlay\.readyState >= 3\)/, 'the anchor waits for the first video frame');
like($js, qr/oh\.canplay = function\(\) \{ musicVideoMseAnchorIfReady\(\); \};/,
	'canplay re-checks the anchor');
unlike($js, qr/m\.overlay\.setAttribute\('autoplay'/, 'the overlay never autoplays ahead of the anchor');

done_testing();

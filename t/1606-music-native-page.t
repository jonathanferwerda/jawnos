# tests-for: public/js/music.js public/css/music.css
# covers:    The page half of the native desktop picture: a failed native start
#            must not spend the reconnect budget with no picture, a paused
#            restore must not flash a native window, a zero-size rectangle or a
#            failed bridge post must put MSE back on screen, a changed sink or
#            stream id must rebuild the host window, and rate/subtitle changes
#            must leave the native path rather than lie about the picture.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

my $root = root();
my $js   = read_file("$root/public/js/music.js");
my $css  = read_file("$root/public/css/music.css");

# ---------------------------------------------------------------- 1. failure loop
# The Manager answers a native failure with {type:"error", native:1, ...}. That
# must deny native for this run and reconnect, so the next start asks for the
# relay instead of retrying native until the 12-attempt cap.
like($js, qr/function musicNativeVideoStartError\(d\)[\s\S]*?d\.native[\s\S]*?music_native_video\.showing/,
	'a native error frame is recognised');
like($js, qr/nv\.denied = true;[\s\S]*?nv\.last_error = String\(\(d && d\.error\) \|\| 'native start failed'\);/,
	'it sets the native-denied flag and remembers the sentence');
like($js, qr/function musicNativeVideoStartError\(d\)[\s\S]*?nv\.denied = true;[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?m\.started = false;/,
	'and puts the native window away for the reconnect');
like($js, qr/if \(d\.type == 'error'\) \{[\s\S]{0,300}?musicVideoMseReconnect\(\);[\s\S]{0,100}?musicNativeVideoStartError\(d\);/,
	'the error handler reconnects with native denied, not as another native attempt');
like($js, qr/function musicNativeVideoPathWanted\(m\) \{[\s\S]*?if \(music_native_video\.denied\) \{ return false; \}/,
	'the start path honours the denied flag');

# ---------------------------------------------------------------- 2. paused restore
# A restore/seek can answer with the element already paused. No native window
# may appear then; the resume event shows it again.
like($js, qr/m\.resume = !!\(m\.original && !m\.original\.paused && !m\.original\.ended\);/,
	'the stream reply reads the element\'s own play state');
like($js, qr/nv\.suspended = !m\.resume;[\s\S]*?if \(m\.resume\) \{[\s\S]*?musicNativeVideoShow\(\);[\s\S]*?else \{[\s\S]*?musicNativeVideoHide\(\);/,
	'a paused restore hides the native picture instead of showing it');
like($js, qr/if \(m && m\.native && !m\.resume\) \{\s*\n\s*musicNativeVideoHide\(\);\s*\n\s*return false;/,
	'show refuses a native picture for a paused run');
like($js, qr/if \(action == 'pause'\) \{[\s\S]*?m\.resume = false;[\s\S]*?musicNativeVideoHide\(\);/,
	'pause stops and hides the native window');
like($js, qr/else if \(action == 'resume'\) \{[\s\S]*?m\.resume = true;[\s\S]*?musicNativeVideoShow\(\);/,
	'resume shows it again');

# --------------------------------------------------- 3. zero rect / failed post
# A rectangle with no area, or a post the bridge did not take, must fall back
# and remove both page classes. The state keys move only after a successful post.
like($js, qr/function musicNativeVideoRectUsable\(rect\) \{[\s\S]*?rect\.width > 0 && rect\.height > 0/s,
	'a rectangle must have area to be a picture');
like($js, qr/if \(!musicNativeVideoRectUsable\(rect\)\) \{\s*\n\s*musicNativeVideoFallback\(\);\s*\n\s*return;/,
	'a zero-size rectangle falls back to MSE');
like($js, qr/if \(!musicNativeVideoPost\(\{ action: 'video_native', op: 'behind', behind: behind \}\)\) \{\s*\n\s*musicNativeVideoFallback\(\);/,
	'a dropped behind post falls back to MSE');
like($js, qr/if \(!musicNativeVideoPost\(\{\s*\n\s*action: 'video_native', op: 'rect', rect: rect,[\s\S]*?\}\)\) \{\s*\n\s*musicNativeVideoFallback\(\);/,
	'a dropped rect post falls back to MSE');
like($js, qr/nv\.behind = behind;\s*\n\s*musicNativeVideoBehind\(behind\);/,
	'the behind state is recorded only after its post succeeds');
like($js, qr/nv\.rect_key = key;\s*\n\s*nv\.last_at = Date\.now\(\);/,
	'the rect key is recorded only after its post succeeds');
like($js, qr/musicNativeVideoHide\(\);\s*\n\s*nv\.port = 0;\s*\n\s*nv\.stream = '';/,
	'fallback drops the port and stream and lets hide clear both classes');
like($js, qr/function musicNativeVideoHide\(\)[\s\S]*?musicNativeVideoBehind\(false\);[\s\S]*?musicNativeVideoLive\(false\);/,
	'hide removes both the behind and live classes');
like($js, qr/function musicNativeVideoFallback\(\)[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?nv\.port = 0;[\s\S]*?nv\.stream = '';[\s\S]*?musicNativeVideoRelayOnce\(\);/,
	'fallback hides the native window before asking for the relay');
like($js, qr/if \(ws && ws\.readyState == 1\) \{\s*\n\s*musicVideoMseStartRun\(true\);\s*\n\s*return;/,
	'fallback asks for the relay on the same socket, as v0.1.5871 allows');
like($js, qr/if \(!m\.reconnect_timer\) \{ musicVideoMseReconnect\(\); \}/,
	'and only reconnects when that socket is already gone');
like($js, qr/if \(!sent\) \{\s*\n\s*nv\.pending = false;[\s\S]*?musicNativeVideoFallback\(\);/,
	'a show the bridge could not take also falls back');
like($js, qr/musicNativeVideoSync\(true\);\s*\n\s*nv\.state_seq = \(nv\.state_seq \|\| 0\) \+ 1;/,
	'the poll heartbeat resends a dropped rect/behind frame');

# ----------------------------------------------------------- 4. stream identity
# The sink port alone is not the run: a seek/rebind keeps the port and changes
# the stream id. Both the stream frame and the state poll must rebuild the host.
like($js, qr/nv\.port = native_port;\s*\n\s*nv\.stream = native_stream;/,
	'the stream frame records the stream id beside the sink port');
like($js, qr/native_stream !== nv\.stream\)+ \{\s*\n\s*musicNativeVideoHide\(\);/,
	'a new stream id on the same port hides the old host window');
like($js, qr/function musicNativeVideoStateReply\(d\)[\s\S]*?parseInt\(d\.sink_port, 10\)[\s\S]*?d\.stream \? String\(d\.stream\)[\s\S]*?port === nv\.port && \(!stream \|\| stream === nv\.stream\)/,
	'the state reply reads the live sink port and stream id');
like($js, qr/if \(port === nv\.port && \(!stream \|\| stream === nv\.stream\)\) \{ return true; \}[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?musicNativeVideoShow\(\);/,
	'a changed port or stream rebuilds the host window');
like($js, qr/if \(!port\) \{ musicNativeVideoFallback\(\); return true; \}/,
	'a state reply with no live sink port (an engine stop) falls back');
like($js, qr/if \(d\.native && typeof musicNativeVideoStateReply == 'function'[\s\S]*?musicNativeVideoStateReply\(d\)/,
	'the MSE message handler routes native state replies');
like($js, qr/function musicNativeVideoPoll\(\)[\s\S]*?musicVideoMseControl\('state', \{ seq: nv\.state_seq, native: nv\.port \}\)/,
	'it polls the route while the native picture is live');
like($js, qr/function musicNativeVideoPollStop\(\)[\s\S]*?clearInterval\(nv\.state_timer\)/,
	'and stops the poll on hide/stop');
like($js, qr/function musicNativeVideoHide\(\)[\s\S]*?musicNativeVideoPollStop\(\)/,
	'hide is one of the stop paths');

# ------------------------------------------------------- 5. the failure callback
like($js, qr/window\.musicNativeVideoFailed = musicNativeVideoFailed;/,
	'the shell has an entry point for an unrecoverable GStreamer failure');
like($js, qr/function musicNativeVideoFailureReason\(reason\)[\s\S]*?if \(reason && typeof reason == 'object'\)[\s\S]*?reason\.error != null/,
	'a shell callback object is read through its error field');
like($js, qr/function musicNativeVideoFailureReason\(reason\)[\s\S]*?return \(reason == null\) \? '' : String\(reason\);/,
	'a bare-string reason is still tolerated');
like($js, qr/function musicNativeVideoFailed\(reason\)[\s\S]*?nv\.last_error = musicNativeVideoFailureReason\(reason\);[\s\S]*?nv\.denied = true;[\s\S]*?nv\.audio_engine = false;[\s\S]*?nv\.clock = null;[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?nv\.port = 0;[\s\S]*?nv\.stream = '';/,
	'it reads the object/string reason, clears the native clock and classes, and hides the window');
like($js, qr/function musicNativeVideoFailed\(reason\)[\s\S]*?if \(!m \|\| !m\.active \|\| m\.primary \|\| nv\.failed_mse\) \{ return true; \}[\s\S]*?musicNativeVideoRelayOnce\(\);/,
	'and asks for the MSE relay once');
# v0.1.5875's show waits for PLAYING and can answer {ok:false,error:"missing port"}.
like($js, qr/nv\.last_error = musicNativeVideoFailureReason\(reply\) \|\| 'native show failed';[\s\S]*?musicNativeVideoFallback\(\);/,
	'a failed native show records its reason and denies native once');
like($js, qr/nv\.last_error = 'native show could not be posted';[\s\S]*?musicNativeVideoFallback\(\);/,
	'a show the bridge cannot post also denies native once');

# ------------------------------------- 5b. the v0.1.5877 native audio clock
# Native audio-engine state names the jawn-audio master second (time), its
# play/pause state, and rate 1; the page stores and exposes it instead of
# reading the parked #video.
like($js, qr/function musicNativeVideoClockFromState\(d\)[\s\S]*?d\.audio_engine \|\| d\.rate != null/s,
	'a state reply is recognised as the native audio clock');
like($js, qr/var rate = \(d\.rate == null\) \? 1 : Number\(d\.rate\);/,
	'a missing rate is treated as 1');
like($js, qr/return \{ time: at, paused: !!d\.paused, rate: rate \};/,
	'time and paused are stored from the landed shape');
like($js, qr/window\.musicNativeVideoClock = musicNativeVideoClock;/,
	'the native clock is exposed to the shell/page');
like($js, qr/function musicNativeVideoClockTime\(\)[\s\S]*?if \(nv\.audio_engine && nv\.clock\) \{ return nv\.clock\.time; \}/,
	'time is the master second for the native audio-engine branch');
like($js, qr/if \(was_paused !== clock\.paused && typeof musicVideoPlayGlyph == 'function'\) \{\s*\n\s*musicVideoPlayGlyph\(!clock\.paused\);/,
	'paused from the master drives the play glyph');
like($js, qr/var at = \(typeof musicNativeVideoClockTime == 'function'\)\s*\n\s*\? musicNativeVideoClockTime\(\)/,
	'the native transport sends the master second, not #video\'s clock');
like($js, qr/var native_clock = \(typeof musicNativeVideoClock == 'function'\) \? musicNativeVideoClock\(\) : null;[\s\S]*?if \(native_clock\) \{\s*\n\s*var cursor = native_clock\.time;/,
	'and the readout follows the same clock');

# ---------------------------------------------------------- 6. bridge robustness
like($js, qr/typeof window\.__jawnQtPost == 'function'[\s\S]*?window\.__jawnQtPost\('jawnos', raw\)/,
	'the queued shell bridge is preferred');
like($js, qr/window\.__jawnQtBridge[\s\S]*?bridge\.postMessage\('jawnos', raw\)/,
	'the raw bridge remains the fallback');
like($js, qr/Object\.defineProperty\(window, '__jawnAppResult', \{[\s\S]*?get: function\(\) \{ return musicNativeVideoReply; \}/,
	'the reply slot keeps the native dispatcher even when the login gate nulls it');
like($js, qr/entry\.timer = setTimeout\(function\(\) \{[\s\S]*?cb\(\{ ok: false, error: 'timeout' \}\);/,
	'an unanswered show times out');
like($js, qr/if \(reply && reply\.ok\) \{[\s\S]*?musicNativeVideoPollStart\(\);[\s\S]*?nv\.last_error = musicNativeVideoFailureReason\(reply\)[\s\S]*?musicNativeVideoFallback\(\);/,
	'and a timeout or failed show falls back to the relay once');

# -------------------------------------------------------- 7. rate and captions
like($js, qr/function musicNativeVideoRateOk\(\)[\s\S]*?Math\.abs\(rate - 1\) < 0\.001/s,
	'native is limited to 1x playback');
like($js, qr/if \(musicNativeVideoCaptionsOn\(\) \|\| !musicNativeVideoRateOk\(\)\) \{ return false; \}/,
	'a rate or subtitle change keeps the run on MSE');
like($js, qr/if \(m\.native && typeof musicNativeVideoRateOk == 'function' && !musicNativeVideoRateOk\(\)\) \{\s*\n\s*musicNativeVideoFallback\(\); return;/,
	'a live rate change falls back to the MSE relay');
like($js, qr/if \(m\.native && typeof musicNativeVideoCaptionsOn == 'function' && musicNativeVideoCaptionsOn\(\)\) \{\s*\n\s*musicNativeVideoFallback\(\); return;/,
	'a live subtitle change falls back too');
like($js, qr/A native GStreamer picture has no playbackRate/,
	'the 1x choice is documented in the source');
like($js, qr/Browser text tracks are painted on #video,[\s\S]*?keep this run on MSE whenever[\s\S]*?subtitles are on/,
	'and the subtitle choice is documented');
like($js, qr/function musicNativeVideoCaptionsOn\(\)[\s\S]*?tracks\[i\]\.mode === 'showing'/,
	'a showing browser text track counts as captions on');

# The rect test is pure, so drive it with plain objects as well.
my ($usable) = $js =~ /(function musicNativeVideoRectUsable\(rect\)\s*\{.*?\n\})/s;
ok(defined $usable, 'musicNativeVideoRectUsable is found for the runtime check');
my $node = qx{command -v node 2>/dev/null};
chomp $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && defined $usable;
	my $script = <<"JS";
$usable
function fail(message) { console.error(message); process.exit(1); }
if (!musicNativeVideoRectUsable({ width: 320, height: 180 })) { fail('a real picture was refused'); }
if (musicNativeVideoRectUsable({ width: 0, height: 180 })) { fail('a zero width was accepted'); }
if (musicNativeVideoRectUsable({ width: 320, height: 0 })) { fail('a zero height was accepted'); }
if (musicNativeVideoRectUsable(null)) { fail('no rectangle was accepted'); }
process.exit(0);
JS
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $script;
	close $fh;
	my $rc = system($node, $file);
	is($rc, 0, 'only a rectangle with both dimensions is a picture');
}

# The reason reader and the clock parser are pure too.
my ($reason_fn) = $js =~ /(function musicNativeVideoFailureReason\(reason\)\s*\{.*?\n\})/s;
my ($clock_fn) = $js =~ /(function musicNativeVideoClockFromState\(d\)\s*\{.*?\n\})/s;
ok(defined $reason_fn && defined $clock_fn, 'the reason and clock helpers are found for the runtime check');
SKIP: {
	skip 'node is not installed', 1 unless $node && defined $reason_fn && defined $clock_fn;
	my $script = <<"JS";
$reason_fn
$clock_fn
function fail(message) { console.error(message); process.exit(1); }
if (musicNativeVideoFailureReason({ ok: false, error: 'missing port' }) !== 'missing port') { fail('object reason'); }
if (musicNativeVideoFailureReason('a bare string') !== 'a bare string') { fail('string reason'); }
if (musicNativeVideoFailureReason(null) !== '') { fail('empty reason'); }
var c = musicNativeVideoClockFromState({ type: 'state', native: true, time: 10.5, paused: 0, rate: 1 });
if (!c || c.time !== 10.5 || c.paused !== false || c.rate !== 1) { fail('landed clock shape'); }
var d = musicNativeVideoClockFromState({ type: 'state', native: true, audio_engine: true, time: '3.25', paused: 1 });
if (!d || d.time !== 3.25 || d.paused !== true || d.rate !== 1) { fail('missing rate is 1'); }
if (musicNativeVideoClockFromState({ type: 'state', native: true, time: 3 })) { fail('non-audio native state was a clock'); }
if (musicNativeVideoClockFromState({ type: 'state', time: 3 })) { fail('non-native state was a clock'); }
process.exit(0);
JS
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $script;
	close $fh;
	my $rc = system($node, $file);
	is($rc, 0, 'the shell object reason and the v0.1.5877 audio clock shape parse');
}

done_testing();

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
like($js, qr/m\.resume = m\.primary\s*\n\s*\? !!music_video_want_play\s*\n\s*: !!\(m\.original && !m\.original\.paused && !m\.original\.ended\);/,
	'the native stream reply reads the play intent in primary, else the element');
like($js, qr/nv\.suspended = !m\.resume;[\s\S]*?if \(m\.resume\) \{[\s\S]*?musicNativeVideoShow\(\);[\s\S]*?else \{[\s\S]*?musicNativeVideoHide\(\);/,
	'a paused restore hides the native picture instead of showing it');
like($js, qr/if \(m && m\.native && !m\.resume\) \{\s*\n\s*musicNativeVideoHide\(\);\s*\n\s*return false;/,
	'show refuses a native picture for a paused run');
like($js, qr/if \(action == 'pause'\) \{[\s\S]*?m\.resume = false;[\s\S]*?musicNativeVideoHold\(true\)/,
	'pause holds the native picture still in place instead of hiding it');
like($js, qr/function musicNativeVideoHold\(paused\) \{[\s\S]*?op: paused \? 'pause' : 'resume', token: nv\.token/,
	'the hold posts the shell pause/resume ops with the run token');
like($js, qr/var held = !!\(native && native\.showing && native\.suspended\);[\s\S]*?musicNativeVideoHold\(false\)/,
	'a held run resumes its paused pipeline in place');
like($js, qr/else if \(action == 'resume'\) \{[\s\S]*?m\.resume = true;[\s\S]*?musicNativeVideoShow\(\);/,
	'a run that was hidden shows again on resume');
like($js, qr/function musicVideoMsePauseStillShow\(frame_override\) \{[\s\S]*?musicVideoMseCaptureFrame\(\)[\s\S]*?music_video_still/,
	'a pause captures the presented frame as a still over #video');
like($js, qr/if \(action == 'pause' && !m\.native && typeof musicVideoMsePauseStillShow == 'function'\) \{\s*musicVideoMsePauseStillShow\(\);\s*\}[\s\S]*?if \(action == 'pause' && !forced && \(m\.awaiting \|\| !m\.anchored\)\) \{ return; \}/,
	'the MSE transport arms the still on pause before the awaiting guard, so a paused restore is covered');
like($js, qr/if \(action == 'resume' && !m\.awaiting && !m\.reconnect_timer && typeof musicVideoMsePauseStillClear == 'function'\) \{ musicVideoMsePauseStillClear\(\); \}/,
	'and clears it on a resume that is not rebuilding');
like($js, qr/function musicVideoMseReveal\(\) \{[\s\S]*?musicVideoMsePauseStillClear\(\);/,
	'a revealed frame replaces the pause still');
like($js, qr/if \(typeof music_video_want_play != 'undefined' && !music_video_want_play && !m\.resume[\s\S]*?musicVideoMsePauseStillShow\(\);/,
	'a reveal while paused shows the still instead of clearing it');
like($js, qr/function musicVideoMsePauseStillRetry\(\) \{[\s\S]*?still_tries[\s\S]*?musicVideoMsePauseStillThumb\(\);/,
	'a still with no drawable frame retries, then falls back to the server frame');
like($js, qr/if \(brightest < 24\) \{ return ''; \}/,
	'an all-black grab is refused as a still (a not-yet-presented frame)');
like($js, qr/function musicVideoMsePauseStillThumb\(\) \{[\s\S]*?'\/file_open\?file=' \+/,
	'the thumb still asks the route for the frame at the paused second');
like($js, qr/A paused restore or a seek made while paused: no native[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?musicVideoMsePauseStillThumb\(\);/,
	'a native paused restore shows the thumb still instead of a black #video');

# --------------------------------------------------- 3. zero rect / failed post
# A rectangle with no area, or a post the bridge did not take, must fall back
# and remove both page classes. The state keys move only after a successful post.
like($js, qr/function musicNativeVideoRectUsable\(rect\) \{[\s\S]*?rect\.width > 0 && rect\.height > 0/s,
	'a rectangle must have area to be a picture');
like($js, qr/if \(!musicNativeVideoRectUsable\(rect\)\) \{\s*\n\s*musicNativeVideoFallback\(\);\s*\n\s*return;/,
	'a zero-size rectangle falls back to MSE');
like($js, qr/if \(!musicNativeVideoPost\(\{\s*\n\s*action: 'video_native', op: 'behind', behind: behind, token: nv\.token\s*\n\s*\}\)\) \{\s*\n\s*musicNativeVideoFallback\(\);/,
	'a dropped behind post (carrying the run token) falls back to MSE');
like($js, qr/if \(!musicNativeVideoPost\(\{\s*\n\s*action: 'video_native', op: 'rect', rect: rect,[\s\S]*?\}\)\) \{\s*\n\s*musicNativeVideoFallback\(\);/,
	'a dropped rect post falls back to MSE');
like($js, qr/nv\.behind = behind;\s*\n\s*musicNativeVideoBehind\(behind\);/,
	'the behind state is recorded only after its post succeeds');
like($js, qr/nv\.rect_key = key;\s*\n\s*nv\.last_at = Date\.now\(\);/,
	'the rect key is recorded only after its post succeeds');
like($js, qr/musicNativeVideoHide\(\);\s*\n\s*nv\.port = 0;\s*\n\s*nv\.stream = '';/,
	'fallback drops the port and stream and lets hide clear both classes');
like($js, qr/function musicNativeVideoHide\(keep_captions\)[\s\S]*?musicNativeVideoBehind\(false\);[\s\S]*?musicNativeVideoLive\(false\);[\s\S]*?if \(!keep_captions\) \{ musicNativeVideoCaptionStop\(true\); \}/,
	'hide removes both classes and, unless paused, the native caption');
like($js, qr/function musicNativeVideoFallbackWithMux\(force_mux\)[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?nv\.port = 0;[\s\S]*?nv\.stream = '';[\s\S]*?nv\.token = '';[\s\S]*?musicNativeVideoRelayOnce\(mux\);/,
	'fallback hides the native window, drops its capability and asks for the relay');
like($js, qr/if \(ws && ws\.readyState == 1\) \{\s*\n\s*musicVideoMseStartRun\(true\);\s*\n\s*return;/,
	'fallback asks for the relay on the same socket, as v0.1.5871 allows');
like($js, qr/if \(!m\.reconnect_timer\) \{ musicVideoMseReconnect\(\); \}/,
	'and only reconnects when that socket is already gone');
like($js, qr/if \(!nv\.port\) \{\s*\n\s*nv\.last_error = 'native show has no sink port';\s*\n\s*musicNativeVideoFallback\(\);\s*\n\s*return false;/,
	'a bare show with no sink port denies native and asks for the relay once');
like($js, qr/if \(!sent\) \{\s*\n\s*nv\.pending = false;[\s\S]*?musicNativeVideoFallback\(\);/,
	'a show the bridge could not take also falls back');
like($js, qr/if \(!\(musicNativeVideoPaused\(\) && nv\.rect_key\)\) \{ musicNativeVideoSync\(true\); \}\s*\n\s*nv\.state_seq = \(nv\.state_seq \|\| 0\) \+ 1;/,
	'the poll heartbeat resends a dropped rect/behind frame, and skips the geometry walk while a paused run already sent its rect');
like($js, qr/function musicNativeVideoPaused\(\) \{[\s\S]*?if \(nv\.clock\) \{ return !!nv\.clock\.paused; \}[\s\S]*?return !musicWindowAnyPlaying\(\);/,
	'a paused native run is recognised from its own clock, else no Music window playing');
like($js, qr/if \(typeof musicWindowAnyPlaying == 'function'\) \{ return !musicWindowAnyPlaying\(\); \}\s*\n\s*return false;/,
	'a page without the window helper falls back to not skipping');

# ----------------------------------------------------------- 4. stream identity
# The sink port alone is not the run: a seek/rebind keeps the port and changes
# the stream id. Both the stream frame and the state poll must rebuild the host.
like($js, qr/nv\.port = native_port;\s*\n\s*nv\.stream = native_stream;\s*\n\s*nv\.token = native_token;/,
	'the stream frame records the token beside the sink port and stream id');
like($js, qr/native_stream !== nv\.stream[\s\S]*?native_token !== nv\.token\)+ \{\s*\n\s*musicNativeVideoHide\(\);/,
	'a new stream id or token on the same port hides the old host window');
like($js, qr/function musicNativeVideoStateReply\(d\)[\s\S]*?parseInt\(d\.sink_port, 10\)[\s\S]*?d\.stream \? String\(d\.stream\)[\s\S]*?d\.native_token \? String\(d\.native_token\)[\s\S]*?port === nv\.port && \(!stream \|\| stream === nv\.stream\)[\s\S]*?\(!token \|\| token === nv\.token\)/,
	'the state reply reads the live sink port, stream id and token');
like($js, qr/if \(port === nv\.port && \(!stream \|\| stream === nv\.stream\)[\s\S]*?\(!token \|\| token === nv\.token\)\) \{ return true; \}[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?musicNativeVideoShow\(\);/,
	'a changed port, stream or token rebuilds the host window');
like($js, qr/if \(d\.started && d\.running && m && m\.native\) \{ return true; \}/,
	'sink_port:0 while the run is started and running keeps the current host');
like($js, qr/if \(!port\) \{[\s\S]*?musicNativeVideoFallback\(\);[\s\S]*?return true;/,
	'a stopped run with no live sink port falls back');
like($js, qr/if \(d\.native && typeof musicNativeVideoStateReply == 'function'[\s\S]*?musicNativeVideoStateReply\(d\)/,
	'the MSE message handler routes native state replies');
like($js, qr/function musicNativeVideoPoll\(\)[\s\S]*?musicVideoMseControl\('state', \{ seq: nv\.state_seq, native: nv\.port \}\)/,
	'it polls the route while the native picture is live');
like($js, qr/function musicNativeVideoPollStop\(\)[\s\S]*?clearInterval\(nv\.state_timer\)/,
	'and stops the poll on hide/stop');
like($js, qr/function musicNativeVideoHide\(keep_captions\)[\s\S]*?musicNativeVideoPollStop\(\)/,
	'hide is one of the stop paths');

# ------------------------------------------------- 4b. the route-owned token
# The Manager mints a per-run token and the shell only accepts the record it
# names. The page keeps it beside the port and stream, echoes it on every
# native op, and clears it whenever the run leaves native. A tokenless legacy
# stream still posts (the shell then refuses and this page falls back).
like($js, qr/port: 0, stream: '', token: '', mode:/,
	'the native state starts with an empty run token');
like($js, qr/action: 'video_native', op: 'show', port: nv\.port, stream: nv\.stream,\s*\n\s*token: nv\.token/,
	'show echoes the run token');
like($js, qr/action: 'video_native', op: 'rect', rect: rect,\s*\n\s*token: nv\.token, dpr:/,
	'rect echoes the run token');
like($js, qr/action: 'video_native', op: 'behind', behind: behind, token: nv\.token/,
	'behind echoes the run token');
like($js, qr/musicNativeVideoPost\(\{ action: 'video_native', op: 'hide', token: nv\.token \}\)/,
	'hide echoes the run token');
like($js, qr/function musicNativeVideoReset\(\)[\s\S]*?nv\.token = '';/,
	'reset clears the token with the port and stream');
like($js, qr/function musicNativeVideoStartError\(d\)[\s\S]*?nv\.token = '';/,
	'a native start error clears the token');
like($js, qr/function musicNativeVideoFailed\(reason\)[\s\S]*?nv\.token = '';/,
	'a shell failure clears the token');
like($js, qr/function musicNativeVideoFallbackWithMux\(force_mux\)[\s\S]*?nv\.token = '';/,
	'fallback clears the token before asking for the relay');
like($js, qr/var native_token = d\.native_token \? String\(d\.native_token\) : '';/,
	'a tokenless legacy stream is represented as an empty token, not a crash');

# ------------------------------------------------------- 5. the failure callback
like($js, qr/window\.musicNativeVideoFailed = musicNativeVideoFailed;/,
	'the shell has an entry point for an unrecoverable GStreamer failure');
like($js, qr/function musicNativeVideoFailureReason\(reason\)[\s\S]*?if \(reason && typeof reason == 'object'\)[\s\S]*?reason\.error != null/,
	'a shell callback object is read through its error field');
like($js, qr/function musicNativeVideoFailureReason\(reason\)[\s\S]*?return \(reason == null\) \? '' : String\(reason\);/,
	'a bare-string reason is still tolerated');
like($js, qr/function musicNativeVideoFailed\(reason\)[\s\S]*?nv\.last_error = musicNativeVideoFailureReason\(reason\);[\s\S]*?nv\.denied = true;[\s\S]*?nv\.audio_engine = false;[\s\S]*?nv\.clock = null;[\s\S]*?musicNativeVideoHide\(\);[\s\S]*?nv\.port = 0;[\s\S]*?nv\.stream = '';/,
	'it reads the object/string reason, clears the native clock and classes, and hides the window');
like($js, qr/function musicNativeVideoFailed\(reason\)[\s\S]*?if \(!m \|\| !m\.active \|\| nv\.failed_mse\) \{ return true; \}[\s\S]*?musicNativeVideoRelayOnce\(mux\);/,
	'and asks for the MSE relay once, including an engine-primary fallback');
# v0.1.5875's show waits for PLAYING and can answer {ok:false,error:"missing port"}.
like($js, qr/nv\.last_error = musicNativeVideoFailureReason\(reply\) \|\| 'native show failed';[\s\S]*?musicNativeVideoFallback\(\);/,
	'a failed native show records its reason and denies native once');
like($js, qr/nv\.last_error = 'native show could not be posted';[\s\S]*?musicNativeVideoFallback\(\);/,
	'a show the bridge cannot post also denies native once');

# ------------------------------------- 5b. the v0.1.5877 native audio clock
# Native audio-engine state names the jawn-audio master second (time), its
# play/pause state, and rate 1; the page stores and exposes it instead of
# reading the parked #video.
like($js, qr/function musicNativeVideoClockFromState\(d, now\)[\s\S]*?d\.audio_engine \|\| d\.rate != null/s,
	'a state reply is recognised as the native audio clock');
like($js, qr/var rate = \(d\.rate == null\) \? 1 : Number\(d\.rate\);/,
	'a missing rate is treated as 1');
like($js, qr/return \{\s*\n\s*time: at, paused: !!d\.paused, rate: rate,\s*\n\s*at: \(now == null\) \? Date\.now\(\) : Number\(now\)/,
	'time, pause, rate and arrival time are stored from the landed shape');
like($js, qr/if \(d\.time === undefined \|\| d\.time === null\) \{ return null; \}/,
	'a missing master time is not used as a clock');
like($js, qr/window\.musicNativeVideoClock = musicNativeVideoClock;/,
	'the native clock is exposed to the shell/page');
like($js, qr/function musicNativeVideoClockTime\(now\)[\s\S]*?if \(nv\.audio_engine && nv\.clock\) \{\s*\n\s*var c = nv\.clock;[\s\S]*?t \+= \(\(at - then\) \/ 1000\) \* c\.rate;/,
	'time is the master second, extrapolated from the snapshot while playing');
like($js, qr/if \(was_paused !== clock\.paused && typeof musicVideoPlayGlyph == 'function'\) \{\s*\n\s*musicVideoPlayGlyph\(!clock\.paused\);/,
	'paused from the master drives the play glyph');
like($js, qr/var at = \(typeof musicNativeVideoClockTime == 'function'\)\s*\n\s*\? musicNativeVideoClockTime\(\)/,
	'the native transport sends the master second, not #video\'s clock');
like($js, qr/var native_clock = \(typeof musicNativeVideoClock == 'function'\) \? musicNativeVideoClock\(\) : null;[\s\S]*?if \(native_clock\) \{\s*\n\s*var cursor = native_clock\.time;/,
	'and the readout follows the same clock');

# ---------------------------------- 5c. the engine-primary native path
# A local engine-primary run is native only when the page asked for the audio
# engine and the probe confirmed the Manager took it. The native host is
# video-only, so a muxed stream must stay on MSE instead of playing silently.
like($js, qr/m\.audio_engine = !!d\.audio_engine;/,
	'the probe stores the Manager\'s audio-engine confirmation');
like($js, qr/if \(m\.primary\) \{[\s\S]*?return !!m\.audio_engine[\s\S]*?local_audio \|\| 'browser'\) == 'engine'/,
	'an engine-primary run needs both the requested and the confirmed audio engine');
like($js, qr/if \(!m \|\| !m\.active\) \{ return false; \}[\s\S]*?if \(!musicNativeVideoAvailable\(\) \|\| !musicNativeVideoLocal\(\)\)/,
	'the gate no longer refuses primary outright');
like($js, qr/if \(m\.primary && d\.audio_codec\) \{ can_native = false; \}/,
	'a muxed engine-primary stream stays on MSE rather than playing silently');
like($js, qr/if \(m\.primary && m\.audio_engine\) \{[\s\S]*?nv\.audio_engine = true;[\s\S]*?nv\.clock = \{[\s\S]*?time: \(d\.start \|\| 0\),[\s\S]*?paused: !m\.resume,[\s\S]*?rate: 1[\s\S]*?\};/,
	'the native stream seeds the master clock before the first state poll');
like($js, qr/if \(m && m\.native && m\.primary\) \{\s*\n\s*return \(m\.playhead > 0\) \? m\.playhead : \(m\.start \|\| 0\);/,
	'the native primary clock never reads the parked #video');
like($js, qr/function musicNativeVideoFallbackWithMux\(force_mux\)[\s\S]*?if \(!m \|\| !m\.active \|\| nv\.denied\) \{ return; \}/,
	'an engine-primary native failure may fall back to the MSE relay');
like($js, qr/function musicNativeVideoRelayOnce\(mux\)[\s\S]*?if \(!m \|\| !m\.active\) \{ return; \}[\s\S]*?musicNativeVideoMseShow\(\)/,
	'the relay fallback keeps primary and puts the MSE picture back');

# ------------------------------- 5d. the native audio master can die mid-run
# A native audio-engine picture is video-only; if the state poll says jawn-audio
# is gone, the picture hides and the fallback demands a muxed, non-audio-engine
# run. An absent audio_live or the browser-sound path must be left alone.
like($js, qr/if \(d\.audio_live !== undefined && d\.audio_live !== null[\s\S]*?nv\.showing && m && m\.native && m\.primary[\s\S]*?\(m\.audio_engine \|\| nv\.audio_engine\)[\s\S]*?Number\(d\.audio_live\) === 0\) \{/,
	'audio_live:0 is read only for a showing native primary audio-engine run');
like($js, qr/nv\.last_error = 'the native audio engine stopped';[\s\S]*?musicNativeVideoFallbackMux\(\);/,
	'a lost native audio master hides the window and falls back once');
like($js, qr/var mux = !!force_mux[\s\S]*?m\.primary && \(m\.audio_engine \|\| nv\.audio_engine\)/,
	'the fallback decides it must ask for the muxed relay');
like($js, qr/if \(mux\) \{\s*\n\s*m\.native_mux = true;\s*\n\s*m\.audio_engine = false;/,
	'and clears the dead audio-engine claim');
like($js, qr/if \(m\.native_mux\) \{ start\.audio_engine = 0; \}/,
	'the fallback start explicitly asks for a non-audio-engine run');
like($js, qr/audio_engine: \(\(music_video\.local_audio[\s\S]*?!m\.native_mux[\s\S]*?musicStreamOutputs\(\)\.length\)\) \? 1 : 0/,
	'the fallback hello does the same');
like($js, qr/if \(m\.native_mux && m\.primary && !m\.audio[\s\S]*?m\.probe && m\.probe\.audio_codec\) \{[\s\S]*?musicVideoMseLog\('error the native audio fallback has no muxed audio'\);[\s\S]*?musicVideoMseReconnect\(\);/,
	'a silent fallback on a source with audio surfaces the error/reconnect path');

# ------------------------------------------- 5e. the re-audit corrections
# A live rebind can report sink_port:0; a native state can answer a play check;
# primary shows may fall back; the clock snapshot must clear and extrapolate;
# rate/caption checks must look at the overlay; a paused subtitle toggle must
# leave native without waiting for a timeupdate.
like($js, qr/if \(d\.started && d\.running && m && m\.native\) \{ return true; \}/,
	'a started/running run keeps its host through sink_port:0');
like($js, qr/if \(d\.native && m\.native && d\.started && d\.running && d\.owner\) \{ alive = true; \}/,
	'a native reply finishes the play-check liveness as alive');
like($js, qr/function musicNativeVideoRelayOnce\(mux\)[\s\S]*?if \(mux\) \{[\s\S]*?musicVideoMseStartRun\(true\)/s,
	'the primary relay-once path starts the MSE relay');
like($js, qr/function musicNativeVideoStartError\(d\)[\s\S]*?nv\.audio_engine = false;[\s\S]*?nv\.clock = null;/,
	'a native start error clears the master clock too');
like($js, qr/function musicNativeVideoCaptionCheck\(\)[\s\S]*?if \(!m \|\| !m\.active \|\| !m\.native\) \{ return false; \}[\s\S]*?musicNativeVideoFallback\(\);/,
	'a paused subtitle toggle can leave native for MSE');
like($js, qr/musicSubtitleApplyMode\(mode, musicCurrentEntry\(\) \|\| \{\}\);[\s\S]*?musicNativeVideoCaptionCheck\(\);/,
	'the subtitle change handler calls that check');
like($js, qr/function musicNativeVideoRateOk\(\)[\s\S]*?if \(m && m\.primary && m\.overlay\) \{ els\.push\(m\.overlay\); \}/,
	'the rate check reads the primary overlay');
like($js, qr/function musicNativeVideoCaptionsOn\(\)[\s\S]*?if \(m && m\.primary && m\.overlay && m\.overlay !== v\) \{ els\.push\(m\.overlay\); \}/,
	'the caption check reads the primary overlay');
like($js, qr/if \(m\.native\) \{ return false; \}/,
	'a native picture is never stale just because its hidden MSE element is empty');

# ------------------------------------------------ 5g. native shell captions
# The shell can paint a caption over its picture. Older shells keep the MSE
# fallback; the page sends a token-pinned caption frame only when the flag is
# present, with empty text as the hide frame.
like($js, qr/function musicNativeVideoCaptionsSupported\(\)[\s\S]*?window\.JawnDesktop\.videoHost[\s\S]*?\.captions/s,
	'the shell advertises native caption support');
like($js, qr/if \(!musicNativeVideoCaptionsSupported\(\)\) \{[\s\S]*?musicNativeVideoFallback\(\);[\s\S]*?return true;/,
	'a caption run falls back when the shell lacks the op');
like($js, qr/function musicNativeVideoCaptionSync\(force\)[\s\S]*?op: 'caption', token: nv\.token,[\s\S]*?text: text, rect: \{ x: box\.x, y: box\.y, width: box\.width, height: box\.height \},[\s\S]*?font_px: box\.font_px/s,
	'the caption frame carries its pinned token, text, box and font');
like($js, qr/function musicNativeVideoCaptionText\(\)[\s\S]*?track\.mode !== 'showing'[\s\S]*?musicSubtitleCueAt\(musicSubtitle\.cues, at\)/,
	'caption text comes from a showing track or the parsed sidecar');
like($js, qr/function musicNativeVideoCaptionBox\(mode, text\)[\s\S]*?if \(mode === 'fullscreen'\)[\s\S]*?width = picture\.width;/,
	'fullscreen caption spans the picture width');
like($js, qr/if \(mode !== 'thumbnail' && typeof musicPick == 'function'\)[\s\S]*?br\.top < bottom\) \{ bottom = br\.top; \}/,
	'theatre and fullscreen sit above the player bar');
like($js, qr/nv\.caption_key = key;[\s\S]*?nv\.caption_rect = \{ x: box\.x, y: box\.y, width: box\.width, height: box\.height \};/,
	'a sent caption is remembered by text and box');
like($js, qr/function musicNativeVideoCaptionStop\(hide\)[\s\S]*?text: '', rect: box, font_px: \(box\.font_px \|\| 0\)/,
	'stopping native sends the empty caption hide frame');
like($js, qr/musicNativeVideoLive\(true\);[\s\S]*?musicNativeVideoPollStart\(\);[\s\S]*?musicNativeVideoCaptionStart\(\);/,
	'the native show starts the caption sync');
like($js, qr/if \(!keep_captions\) \{ musicNativeVideoCaptionStop\(true\); \}/,
	'stop and fallback remove the caption, while pause may keep it');
like($js, qr/if \(!musicNativeVideoPost\(\{[\s\S]*?op: 'caption'[\s\S]*?musicNativeVideoFallback\(\);/,
	'a refused caption post falls back to MSE once');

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
like($js, qr/function musicNativeVideoRateOk\(\)[\s\S]*?Math\.abs\(rate - 1\) >= 0\.001/s,
	'native is limited to 1x playback');
like($js, qr/if \(\(!musicNativeVideoCaptionsSupported\(\) && musicNativeVideoCaptionsOn\(\)\)\s*\n\s*\|\| !musicNativeVideoRateOk\(\)\) \{ return false; \}/,
	'a non-1x rate, or captions on an older shell, keeps the run on MSE');
like($js, qr/if \(m\.native && typeof musicNativeVideoRateOk == 'function' && !musicNativeVideoRateOk\(\)\) \{\s*\n\s*musicNativeVideoFallback\(\); return;/,
	'a live rate change falls back to the MSE relay');
like($js, qr/if \(m\.native && typeof musicNativeVideoCaptionCheck == 'function'\) \{\s*\n\s*musicNativeVideoCaptionCheck\(\);/,
	'a live caption change goes through the caption check');
like($js, qr/A native GStreamer picture has no playbackRate/,
	'the 1x choice is documented in the source');
like($js, qr/A caption is not, when the shell can[\s\S]*?paint the `caption` op; an older shell has no way/,
	'and the shell-caption fallback is documented');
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
my ($clock_fn) = $js =~ /(function musicNativeVideoClockFromState\(d, now\)\s*\{.*?\n\})/s;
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
var c = musicNativeVideoClockFromState({ type: 'state', native: true, time: 10.5, paused: 0, rate: 1 }, 1000);
if (!c || c.time !== 10.5 || c.paused !== false || c.rate !== 1 || c.at !== 1000) { fail('landed clock shape'); }
var d = musicNativeVideoClockFromState({ type: 'state', native: true, audio_engine: true, time: '3.25', paused: 1 }, 2000);
if (!d || d.time !== 3.25 || d.paused !== true || d.rate !== 1 || d.at !== 2000) { fail('missing rate is 1'); }
if (musicNativeVideoClockFromState({ type: 'state', native: true, audio_engine: true, rate: 1 })) { fail('a missing time was used as a clock'); }
if (musicNativeVideoClockFromState({ type: 'state', native: true, audio_engine: true, time: null, rate: 1 })) { fail('a failed clock read was used'); }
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

# The engine-primary gate is pure enough to drive with stubs: it must allow
# primary + a probe-confirmed audio engine, refuse primary without it, and keep
# the browser-sound path unchanged.
my ($gate_fn) = $js =~ /(function musicNativeVideoPathWanted\(m\)\s*\{.*?\n\})/s;
my ($time_fn) = $js =~ /(function musicNativeVideoClockTime\(now\)\s*\{.*?\n\})/s;
my ($paused_fn) = $js =~ /(function musicNativeVideoClockPaused\(\)\s*\{.*?\n\})/s;
ok(defined $gate_fn && defined $time_fn && defined $paused_fn,
	'the native gate and clock helpers are found for the runtime check');
SKIP: {
	skip 'node is not installed', 2 unless $node && defined $gate_fn && defined $time_fn && defined $paused_fn;
	my $script = <<"JS";
var music_native_video = { denied: false };
var music_video = { local_audio: 'engine' };
var music_video_want_play = 1;
var music_video_mse = null;
var HOST = true, LOCAL = true, CAPTIONS = false, CAPTION_SUPPORT = false, RATE_OK = true;
function musicNativeVideoAvailable() { return HOST; }
function musicNativeVideoLocal() { return LOCAL; }
function musicNativeVideoCaptionsOn() { return CAPTIONS; }
function musicNativeVideoCaptionsSupported() { return CAPTION_SUPPORT; }
function musicNativeVideoRateOk() { return RATE_OK; }
function fail(message) { console.error(message); process.exit(1); }
$gate_fn
$time_fn
$paused_fn
function gate(m) { return musicNativeVideoPathWanted(m); }
var m = { active: true, primary: true, audio_engine: true };
if (!gate(m)) { fail('primary + audio_engine must take native'); }
m.audio_engine = false;
if (gate(m)) { fail('primary without audio_engine must keep MSE'); }
m.audio_engine = true;
m.primary = false;
music_video.local_audio = 'browser';
if (!gate(m)) { fail('browser-sound native must keep working'); }
music_video.local_audio = 'engine';
if (gate(m)) { fail('browser-sound audio-engine run must keep MSE'); }
music_video.local_audio = 'engine';
m.primary = true;
m.audio_engine = true;
music_native_video.denied = true;
if (gate(m)) { fail('a denied run must not retry native'); }
music_native_video.denied = false;
HOST = false; if (gate(m)) { fail('no host must keep MSE'); } HOST = true;
LOCAL = false; if (gate(m)) { fail('remote must keep MSE'); } LOCAL = true;
CAPTIONS = true; if (gate(m)) { fail('captions on an older shell must keep MSE'); }
CAPTION_SUPPORT = true; if (!gate(m)) { fail('a shell caption op must allow captions to stay native'); }
CAPTION_SUPPORT = false; CAPTIONS = false;
RATE_OK = false; if (gate(m)) { fail('rate != 1 must keep MSE'); } RATE_OK = true;
m.active = false; if (gate(m)) { fail('an inactive run cannot be native'); } m.active = true;
if (!gate(m)) { fail('the restored primary run must be native again'); }

// The master clock is the answer in a native primary run, never the parked
// #video. Before the first poll, the run's own start/playhead stands in.
music_native_video = { audio_engine: true, clock: { time: 10.5, paused: false, rate: 1, at: 1000 } };
music_video_mse = { native: true, primary: true, playhead: 42, start: 7, original: { currentTime: 3, paused: true, playbackRate: 2 } };
if (musicNativeVideoClockTime(1000) !== 10.5) { fail('the polled master second wins'); }
music_native_video.clock = { time: 10.5, paused: false, rate: 2, at: 1000 };
if (musicNativeVideoClockTime(3000) !== 14.5) { fail('a playing snapshot is extrapolated at its rate'); }
music_native_video.clock.paused = true;
if (musicNativeVideoClockTime(3000) !== 10.5) { fail('a paused snapshot does not move'); }
music_native_video.clock = { time: 10.5, paused: false, rate: 1, at: 1000 };
if (musicNativeVideoClockPaused() !== false) { fail('the polled master pause state wins'); }
music_native_video = { audio_engine: false, clock: null };
if (musicNativeVideoClockTime() !== 42) { fail('the playhead seeds a native primary clock'); }
if (musicNativeVideoClockPaused() !== false) { fail('play intent is the native primary pause state'); }
music_video_mse.playhead = 0;
if (musicNativeVideoClockTime() !== 7) { fail('the stream start seeds a fresh native primary run'); }
music_video_mse = { native: false, primary: false, original: { currentTime: 3, paused: true, playbackRate: 2 } };
if (musicNativeVideoClockTime() !== 3) { fail('the browser-sound clock stays #video'); }
if (musicNativeVideoClockPaused() !== true) { fail('the browser-sound pause state stays #video'); }
process.exit(0);
JS
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $script;
	close $fh;
	my $rc = system($node, $file);
	is($rc, 0, 'primary + audio_engine takes native; primary without it, remote, captions, rate and denial keep MSE');
	my $script2 = <<"JS";
var music_native_video = { audio_engine: true, clock: { time: 10.5, paused: false, rate: 1 } };
var music_video_mse = null;
$time_fn
if (musicNativeVideoClockTime() !== 10.5) { process.exit(1); }
process.exit(0);
JS
	my ($fh2, $file2) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh2} $script2;
	close $fh2;
	my $rc2 = system($node, $file2);
	is($rc2, 0, 'a landed master-clock state is read by the native clock');
}

done_testing();

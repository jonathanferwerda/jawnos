# tests-for: public/js/music.js
# covers:    The engine MSE overlay's long-run health. A live engine stream never
#            ends, so its SourceBuffer is pruned to MUSIC_MSE_KEEP seconds of
#            played picture before the browser's media quota is reached (the
#            black stall then freeze of a long watch), and a picture that stops
#            moving while the sound plays is reconnected to the sound's second
#            rather than left frozen. Static checks; the wire is exercised in
#            t/535 and the live run in the Qt WebEngine. A reset that is not a
#            teardown holds the presented frame as a poster instead of revealing the
#            blank #video, and a seek whose own capture fails holds the last good
#            frame.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");

like($js, qr/var MUSIC_MSE_KEEP = 20;/, 'the buffer keeps a bounded tail');
like($js, qr/var MUSIC_MSE_STALL_MS = 4000;/, 'a stall limit is defined');
like($js, qr/function musicVideoMsePrune\(\)/, 'there is a prune step');
like($js, qr/m\.sb\.remove\(start, keepFrom\)/, 'it removes the played tail');
like($js, qr/if \(keepFrom <= start \+ 1\) \{ return; \}/, 'and only once a real span is old');
like($js, qr/musicVideoMsePrune\(\);/, 'the append path runs the prune');
like($js, qr/function musicVideoMseStallCheck\(now\)/, 'there is a stall watchdog');
like($js, qr/musicVideoMseStop\(\);\s*\n\s*musicVideoMseStart\(\);/, 'a frozen picture is reconnected at the sound');
like($js, qr/h\.timeupdate = function\(\) \{ musicVideoMseSync\(false\); musicVideoMseStallCheck\(\); \};/,
	'timeupdate runs the watchdog');
like($js, qr/m\.pruning = false;/, 'a prune in flight is tracked');

like($js, qr/var MUSIC_MSE_QUEUE_MAX = 90;/, 'the pending fragment queue is bounded');
like($js, qr/var MUSIC_MSE_QUEUE_BYTES = 48 \* 1024 \* 1024;/, 'and bounded by bytes, not only fragments');
like($js, qr/if \(\(m\.sb && queued > MUSIC_MSE_QUEUE_MAX\) \|\| queued_bytes > MUSIC_MSE_QUEUE_BYTES\) \{/, 'a live-append queue that deep (or any queue that large) drops the run');
like($js, qr/m\.queue = \[\];\s*\n\s*m\.queue_bytes = 0;\s*\n\s*musicVideoMseReconnect\(\);/,
	'and reconnects (keeping the held frame) instead of growing until the renderer is killed');
like($js, qr/var DELAY = 3000;/, 'the montage poll backs off');
like($js, qr/if \(document\.hidden\) \{ again\(folder\); return; \}/, 'and pauses while the page is hidden');

like($js, qr/function musicVideoMseStart\(resume_at\)/, 'a restart carries the playhead');
like($js, qr/m\.resume_at = resume_at;/, 'into the fresh run');
like($js, qr/: \(m\.resume_at != null \? m\.resume_at : at\);/, 'and the hello prefers it');
like($js, qr/musicVideoMseStart\(ovt\);/, 'a stall restart resumes at the picture');
like($js, qr/musicVideoMseReconnect\(\);/, 'a deep queue reconnects instead of cold-restarting');

like($js, qr{var MUSIC_MSE_BUFFER_MAX = 60;}, 'a hard buffered ceiling is defined');
like($js, qr{m\.queue = \[\];\s*\n\s*// A prune's remove is in flight[\s\S]*?m\.pruning = false;},
	'a source reset clears an in-flight prune');
like($js, qr{if \(!m\.queue\.length\) \{ musicVideoMsePrune\(\); return; \}}, 'the idle edge prunes');
like($js, qr{function musicVideoMseBufferedSpan\(\)}, 'the buffered span is measured');
like($js, qr{function musicVideoMseBoundCheck\(\)}, 'there is a hard ceiling check');
like($js, qr{musicVideoMsePrune\(\);\s*\n\s*musicVideoMseBoundCheck\(\);}, 'the append path checks the ceiling');
like($js, qr{catch \(e2\) \{ musicVideoMseReconnect\(\); \}}, 'a failed quota remove reconnects');
like($js, qr{// A fragment the browser refuses is a broken run[\s\S]*?musicVideoMseReconnect\(\);},
	'a refused append reconnects instead of blacking the picture');

like($js, qr{var MUSIC_MSE_STALL_POLL_MS = 1000;}, 'the primary stall is wall-clock polled');
like($js, qr{function musicVideoMseStallWatch\(\)}, 'there is a stall poll');
like($js, qr{m\.stall_timer = setTimeout}, 'the poll re-arms itself');
like($js, qr{if \(m\.primary\) \{ musicVideoMseReconnect\(\); \}}, 'a primary stall reconnects the run');
like($js, qr{musicVideoMseStallWatch\(\);}, 'a run starts the poll');
like($js, qr{if \(m\.stall_timer != null\) \{ try \{ clearTimeout}, 'a stop clears the poll');
like($js, qr{m\.resume_at = at;}, 'a reconnect captures the presented second');
like($js, qr/playhead: 0,/, 'the MSE state keeps the last presented second');
like($js, qr/oh\.timeupdate = function\(\)[\s\S]*?m\.playhead = at;/,
	'the primary overlay records it as it plays');
like($js, qr/if \(at <= 0\.5 && m\.playhead > 0\.5\) \{ at = m\.playhead; \}/,
	'a reconnect after a reset resumes at that second');
like($js, qr/var at = m\.anchored \? \(m\.overlay\.currentTime \|\| 0\) : \(m\.playhead \|\| 0\);/,
	'a pause keeps it while the clock is parked');
like($js, qr/m\.playhead = \(resume_at != null && resume_at > 0\) \? resume_at : 0;/,
	'a fresh run seeds it from the requested start');
like($js, qr/function musicVideoEngineResumeNeeded\(\)/,
	'a released engine run is known to need a restart');
like($js, qr/var engine_resume = !!\(active && musicVideoEngineResumeNeeded\(\)\);/,
	'and a play knows a released engine run must restart');
like($js, qr/if \(engine_resume\) \{[\s\S]*?musicVideoMseStart\(\);/,
	'and starts it again at the paused second');

like($js, qr/function musicVideoMseCaptureFrame\(\)/,
	'a reset captures the presented frame');
like($js, qr/if \(!m\.freeze && m\.revealed && m\.overlay && \(m\.overlay\.readyState \|\| 0\) >= 2\)/,
	'only a live frame is captured');
like($js, qr/m\.overlay\.setAttribute\('poster', m\.freeze\)/,
	'the held frame becomes the overlay poster');
like($js, qr/try \{ m\.overlay\.removeAttribute\('poster'\); \} catch \(e\) \{\}/,
	'a revealed frame clears the poster');
like($js, qr/if \(m\.revealed \|\| m\.freeze\) \{ style \+= 'background:#000;'; \}/,
	'the overlay stays visible while the held frame shows');
like($js, qr/function musicVideoMseRememberFrame\(\)/, 'a reveal remembers the last good frame');
like($js, qr/if \(!m\.freeze && m\.last_frame\) \{ m\.freeze = m\.last_frame; \}/,
	'a reset without a capture holds the last good frame, never the parked #video');

# The engine's `end` races sourceopen and an updating SourceBuffer. It is held
# pending and retried from both edges, and a fallback advances the queue if the
# element's own `ended` never arrives; a reset/stop clears all three.
like($js, qr/var MUSIC_MSE_END_FALLBACK_MS = 3000;/, 'the end fallback waits a bounded three seconds');
like($js, qr/function musicVideoMseMaybeEnd\(\)/, 'an end retries from sourceopen and updateend');
like($js, qr/if \(m\.sb && m\.sb\.updating\) \{ return; \}/, 'it waits while the SourceBuffer is updating');
like($js, qr/function musicVideoMseEndArm\(\)/, 'a fallback is armed after a successful end');
like($js, qr/function musicVideoMseFinished\(\)/, 'one guard advances the queue');
like($js, qr/if \(m\.end_advanced\) \{ return; \}/, 'and refuses a second advance');
like($js, qr/musicVideoMseMaybeEnd\(\);/, 'sourceopen and updateend retry the end');
like($js, qr/m\.end_pending = false;[\s\S]*?m\.end_advanced = false;[\s\S]*?m\.end_timer = null;/,
	'a reset or stop clears the pending end, the advance guard and the fallback');

done_testing();

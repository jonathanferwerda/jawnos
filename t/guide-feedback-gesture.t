# tests-for: public/js/manager/guide_feedback.js lib/JawnOS.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Domain/Desk.pm lib/JawnOS/Manager/Core1_tables_hooks.pm templates/apps/intelligence/guide.html.ep templates/layouts/manager.html.ep perl/help/topics_apps.pl docs/THIRD-PARTY.md docs/guide-feedback-gesture.md
# covers:    camera thumbs-up/thumbs-down feedback on Guide answers: the
#            house-wide health/guide_camera_feedback switch (off by default),
#            its op on POST /manager/intelligence/guide, the desk bootstrap and
#            layout global, the Guide panel checkbox, the help topic, and
#            guide_feedback.js: it watches for a fresh verdict bar, borrows the
#            shared camera through jawnosFaceGate.session(ms) for one bounded
#            window, confirms a stable Thumb_Up/Thumb_Down from the vendored
#            local MediaPipe recognizer, and presses the bar's own thumb span so
#            the existing /manager/help/feedback POST runs unchanged. No picture
#            is uploaded or kept; the feature stays dormant without the gate API.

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

sub slurp { my ($f) = @_; return read_file($f, binmode => ':utf8') }

my $ctrl   = slurp("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $desk   = slurp("$root/lib/JawnOS/Domain/Desk.pm");
my $layout = slurp("$root/templates/layouts/manager.html.ep");
my $guide  = slurp("$root/templates/apps/intelligence/guide.html.ep");
my $topics = slurp("$root/perl/help/topics_apps.pl");
my $js     = slurp("$root/public/js/manager/guide_feedback.js");
my $hooks  = slurp("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
my $third  = slurp("$root/docs/THIRD-PARTY.md");
my $doc    = slurp("$root/docs/guide-feedback-gesture.md");

# --- the setting: this machine's own (signatorial), default off ------------
like($ctrl, qr/if \(\$op eq 'guide_camera_feedback'\) \{/,
	'the guide route knows the guide_camera_feedback op');
like($ctrl, qr/setting_setter\(\{ app => 'health', setting => 'guide_camera_feedback', value => \$value \}\)/,
	'the op writes this machine row (signatorial via the machine pairs)');
like($ctrl, qr/sub _health_guide_camera_feedback_on \{/,
	'the pill data hash has its own reader sub');
like($ctrl, qr/guide_camera_feedback\s*=> _health_guide_camera_feedback_on\(\)/,
	'the Guide pill renders the switch');
like($desk, qr/setting_grabber\(\{ app => 'health', setting => 'guide_camera_feedback' \}\)/,
	'the desk bootstrap reads this machine row');
like($desk, qr/\$b\{'guide_camera_feedback'\} = .*eq 'on'\) \? 1 : 0;/s,
	'the bootstrap value is 1 only when the setting reads on (default off)');
like($layout, qr/var jawnos_guide_camera_feedback = <%= \$desk->\{'guide_camera_feedback'\} \? 1 : 0 %>;/,
	'the layout stamps the global next to the eye-tracking ones');

# --- the panel checkbox -------------------------------------------------------
like($guide, qr/<input type="checkbox" id="health_guide_camera_feedback"<% if \(\$g->\{guide_camera_feedback\}\) \{ %> checked<% \} %>>/,
	'the Guide panel carries the checkbox bound to the pill data');
like($guide, qr/&subs::ui\('Rate answers with a camera gesture'\)/,
	'the label is a translatable on-screen sentence');
like($guide, qr/the camera opens only for those few seconds/,
	'the panel note says the camera opens only briefly');
like($guide, qr/id="health_guide_gestures_watch"/, 'the panel carries the gesture watch switch');
like($guide, qr/id="health_guide_camera_shutter" class="camera_shutter_toggle"/, 'the panel carries the privacy shutter switch');
like($guide, qr/Privacy shutter/, 'the privacy shutter switch says what it is');
like($guide, qr/id="health_gesture_status"/, 'the panel carries the gesture status line');
like($guide, qr/id="health_gesture_note"/, 'the panel carries the gesture save note');

# --- the help topic ------------------------------------------------------------
like($topics, qr/'Camera gestures', 'Rate answers with a camera gesture', 'Watch for camera gestures'/,
	'the intelligence controls list names the camera-gesture controls in panel order');
like($topics, qr/'Eye tracking', 'Facial recognition', 'Move the pointer with your eyes', 'Click by dwelling', 'Right-click by dwelling', 'Drag by dwelling', 'Scroll at the screen edge'/,
	'and the Display topic names the gaze controls in panel order');
like($topics, qr/Rate answers with a camera gesture lets you answer the thumbs under a Guide reply/,
	'the topic describes the gesture in the on-screen words');
like($topics, qr/Privacy shutter closes the camera/, 'the help topic explains the privacy shutter');

# --- the bundle ----------------------------------------------------------------
like($hooks, qr{^\t/js/manager/guide_feedback\.js$}m,
	'guide_feedback.js rides the manager bundle beside the camera scripts');
like($hooks, qr{/js/manager/face_tracking\.js\n\t/js/manager/eye_tracking\.js\n\t/js/manager/gaze_tracking\.js\n\t/js/manager/guide_feedback\.js},
	'it loads after its camera owner');

# --- the wiring in guide_feedback.js --------------------------------------------
# Trigger: a MutationObserver sees a fresh verdict bar in either surface.
like($js, qr/new MutationObserver/, 'the script observes the DOM for a fresh verdict bar');
like($js, qr/\.help_chat_vote/, 'it knows the Help window bar');
like($js, qr/\.assistant_thumbs/, 'it knows the Associate panel bar');
# Toggle guard: no window, and no observer work, while the switch is off.
like($js, qr/function feedbackOn\(\) \{ return !!window\.jawnos_guide_camera_feedback; \}/,
	'the switch reads the layout global');
like($js, qr/function startWindow\(ms, bar, kind, persistent\)/,
	'one unified window function opens bounded and persistent sessions');
like($js, qr/if \(windowActive \|\| !feedbackOn\(\)\) \{/, 
	'pending work and rating windows respect the feedback switch');
like($js, qr/if \(!feedbackOn\(\) \|\| shutterClosed\(\) \|\| !node \|\| node\.nodeType !== 1\) \{ return; \}/,
	'a mutation is ignored while the toggle is off or the shutter is closed');
# The camera session: borrowed, bounded, always ended, never opened directly.
like($js, qr/typeof window\.jawnosFaceGate\.session !== 'function'/,
	'the script stays dormant when the gate publishes no session API');
like($js, qr/window\.jawnosFaceGate\.session\(dur\)/,
	'the window asks the gate for a bounded session');
like($js, qr/startWindow\(WATCH_SESSION_MS, null, 'watch', true\)/,
	'watch mode opens one persistent watch window');
like($js, qr/typeof window\.jawnosFaceGate\.sessionEnd === 'function'/,
	'the close goes through sessionEnd when the gate offers it');
my $endwin = () = ($js =~ /endWindow\(/g);
cmp_ok($endwin, '>=', 8,
	'every exit path (detect, timeout, model failure, toggle off) ends the window');
unlike($js, qr/getUserMedia/, 'the script never opens the camera itself');
my $media = () = ($js =~ /navigator\.mediaDevices/g);
is($media, 0, 'no mediaDevices access at all');
# Storage: nothing kept, no frames.
unlike($js, qr/window\.localStorage|window\.sessionStorage|indexedDB\.open|document\.cookie\s*=|createObjectURL/,
	'no storage call or blob URL anywhere in the script');
like($js, qr/ctx\.drawImage\(video, 0, 0, fw, fh\)/, 'the face sampler draws a small downscaled frame in memory');
unlike($js, qr/appendChild\(faceCanvas\)|toDataURL|toBlob/, 'the face canvas is never kept, appended or encoded');
# Verdict: press the bar's own span so the existing handler posts.
like($js, qr/var verdict = \(action === 'rate_good'\) \? 'good' : 'bad';/,
	'rate_good maps to the good span and rate_bad to bad');
like($js, qr/bar\.querySelector\('span\[verdict="' \+ verdict \+ '"\]'\)/,
	'the press targets the bar\'s own verdict span');
like($js, qr/span\.click\(\);/, 'it dispatches a real click so the page handler does the POST');
unlike($js, qr{\$\.post\('/manager/help/feedback'}, 'the script never posts the verdict itself');
like($js, qr/\$\.post\('\/manager\/intelligence\/guide', \{ op: 'guide_camera_feedback', value: value \}/,
	'the panel change handler posts the op like eye_tracking.js');
like($js, qr/setBarStatus\(bar, gfT\('Show 👍 or 👎 to the camera'\)\)/,
	'the open window shows its status note in on-screen words');
# Local-only model: vendored paths, VIDEO mode, no CDN.
like($js, qr{'/js/vendor/mediapipe/vision_bundle\.mjs'}, 'the recognizer loads from the vendored copy');
like($js, qr{'/js/vendor/mediapipe/gesture_recognizer\.task'}, 'the model asset is the vendored task file');
like($js, qr/GestureRecognizer\.createFromOptions\(fileset, \{/, 'the recognizer uses the tasks-vision createFromOptions API');
like($js, qr/runningMode: 'VIDEO'/, 'the recognizer runs in VIDEO mode');
like($js, qr/tryCreate\(fileset, 'GPU'\)\.catch\(function \(\) \{ return tryCreate\(fileset, 'CPU'\); \}\)/,
	'a GPU failure falls back to the CPU delegate');
unlike($js, qr{https?://}, 'no runtime CDN dependency in the script');
like($js, qr/TODO\(model\)/, 'a named TODO marks the degrade path if the model files go missing');

like($js, qr/\$\.post\('\/manager\/intelligence\/guide', \{ op: 'guide_gestures_watch', value: value \}/,
	'the watch switch posts its op to the guide route');
like($js, qr/\$\.post\('\/manager\/intelligence\/gesture', \{ gesture: gesture, action: action, text: text \}/,
	'the Save button posts the row binding to the gesture route');
like($js, qr/window\.jawnos_guide_gestures_watch = on;/,
	'the watch switch keeps the layout global in step with the reply');
like($js, qr/var WATCH_SESSION_MS = 30000;/, 'the watch requests one long session while its hold keeps it open');
like($js, qr/var TRAIN_WINDOW_MS = 8000;/, 'a training window is eight seconds');
like($js, qr/holdStart\('gesture'\)/, 'the watch takes a named hold on the shared camera');
like($js, qr/holdStop\('gesture'\)/, 'and releases it on stop or hide');
like($js, qr/function shutterClosed\(\)/, 'the script knows the privacy shutter');
like($js, qr/function cameraBlocked\(\)/, 'the watch pauses on the shutter or a hidden page');
like($js, qr/Privacy shutter is closed\./, 'the gesture status says the shutter is closed');
like($js, qr/function attachRatingBar/, 'a rating prompt rides the continuous watch window');
like($js, qr/visibilityState === 'hidden'/, 'a hidden page stops the watch cycle');
like($js, qr/function cameraStatusSuffix/, 'the gesture status adds the chosen camera mode');
like($js, qr/window\.jawnosFaceGate\.cameraText/, 'reading it from the face gate');
like($js, qr/gfT\('Camera'\)/, 'with a Camera label');
like($js, qr/function refreshStatus/, 'refreshing once the camera opens or closes');
like($js, qr/activeVideo = video;\n\t\t\trefreshStatus\(\);/, 'when the window has the video');
like($js, qr/closeSession\(\);[\s\S]{0,200}refreshStatus\(\);/, 'and removing it when the window closes');
like($topics, qr/the camera mode it is using while open/, 'the help topic says the gesture status shows the camera mode');
like($doc, qr/names the chosen mode/, 'the doc explains the camera mode in the status line');
like($js, qr/return !window\.jawnosCompanionCameraAllowed\(\);/, 'the pause rule asks the companion camera rule');
like($js, qr/window\.jawnosCompanionCameraAllowed/, 'a hidden page keeps watching when the desktop/adaptive Jawn is active');
like($js, qr/function gestureVisibilitySync/, 'one sync function re-checks the watch on visibility or surface change');
like($js, qr/document\.addEventListener\('visibilitychange', gestureVisibilitySync\)/, 'visibilitychange uses that sync');
like($js, qr/window\.jawnosGestureWatchSync = gestureVisibilitySync/, 'and a surface change can re-sync it while hidden');
like($doc, qr/while hidden when the desktop\/adaptive Jawn\s+is on the glass/, 'the doc explains the hidden-page rule');
like($topics, qr/keeps watching while the WebUI is minimized/, 'the help topic says the watch continues while minimized with the desktop Jawn');
like($js, qr/window\.close_all\(\)/, 'close_all dispatches the middle-finger action');
like($js, qr/window\.thejawnCompanionConverse\(\)/, 'wake tries the companion first');
like($js, qr/'\.help_pending_confirm'/, 'yes answers a held pending change');
like($js, qr/'\/manager\/help\/pending\/confirm'/, 'yes falls back to the pending confirm route');
like($js, qr/window\.helpDoAction\(action, function \(obs, friendly\)/,
	'a compiled Guide action runs through the existing browser executor');
like($js, qr/action\.action === 'say'/,
	'a compiled say action is shown in the status line instead of executed');
like($js, qr/function jawnosHandGesture\(label, score, landmarks, aspect\)/,
	'the hand-landmark gesture helper is exported as a pure seam');
like($js, qr/function jawnosWaveState\(prev, x, y, t\)/,
	'the wave motion helper is exported as a pure seam');
like($js, qr/function jawnosHeadGestureState\(prev, x, y, t\)/,
	'the head motion helper is exported as a pure seam');

# --- pure seam: the confirmation state machine ----------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;
SKIP: {
	skip 'node not installed', 6 unless $have_node;

	my $sandbox = <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
// Load the IIFE with the browser globals it touches at start stubbed out; the
// pure seams are published on the fake window before anything else runs.
var jq = function () { return { on: function () {}, is: function () { return false; }, prop: function () {} }; };
jq.fn = {}; jq.ajax = function () {};
var sandbox = {
	$: jq, jQuery: jq,
	window: {}, document: { readyState: 'complete', addEventListener: function(){},
		querySelectorAll: function(){ return []; }, createElement: function(){ return { style:{}, setAttribute: function(){} }; }, body: {} },
	performance: { now: function(){ return 0; } },
	import: function(){ return Promise.reject(new Error('no module in node')); },
	Promise: Promise, WeakSet: WeakSet, setTimeout: setTimeout, clearTimeout: clearTimeout,
	MutationObserver: undefined,
};
sandbox.self = sandbox.window;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
try { vm.runInContext(src, sandbox, { filename: 'guide_feedback.js' }); }
catch (e) { console.log('LOAD_FAIL ' + e.message); process.exit(1); }
var feed = sandbox.window.jawnosGestureConfirmState;
var patch = sandbox.window.jawnosFeedbackTogglePatch;
if (typeof feed !== 'function' || typeof patch !== 'function') {
	console.log('MISSING_SEAM'); process.exit(1);
}
var out = [];
function st(prev, name, score) { return feed(prev, name, score, 3, 0.7); }
// three confident samples in a row confirm exactly once
var s = st(null, 'Thumb_Up', 0.9);
out.push(JSON.stringify([s.streak, s.confirmed]));           // 1, ''
s = st(s, 'Thumb_Up', 0.8); out.push(JSON.stringify([s.streak, s.confirmed])); // 2, ''
s = st(s, 'Thumb_Up', 0.95); out.push(JSON.stringify([s.streak, s.confirmed]));// 3, Thumb_Up
s = st(s, 'Thumb_Down', 0.9); out.push(JSON.stringify([s.streak, s.confirmed]));// flip resets
// a low score never counts, even repeatedly
var l = st(null, 'Thumb_Up', 0.4); l = st(l, 'Thumb_Up', 0.4); l = st(l, 'Thumb_Up', 0.4);
out.push(JSON.stringify([l.streak, l.confirmed]));
// an unknown label breaks the streak but not the state shape
var u = st({label:'Thumb_Down', streak:2, confirmed:''}, 'Open_Palm', 0.99);
out.push(JSON.stringify([u.streak, u.confirmed]));
// the toggle patch follows the reply, not the checkbox
out.push(String(patch({ ok: 1, value: 'on' })));
out.push(String(patch({ ok: 1, value: 'off' })));
out.push(String(patch(undefined)));
console.log(out.join('\n'));
JS
	my ($sh, $spath) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $sh $sandbox;
	close $sh;
	my $out = `$node "$spath" "$root/public/js/manager/guide_feedback.js" 2>&1`;
	my @lines = split /\n/, ($out // '');
	is($lines[0], '[1,""]', 'one confident sample: streak 1, no call');
	is($lines[1], '[2,""]', 'two confident samples: still waiting');
	is($lines[2], '[3,"Thumb_Up"]', 'three confident samples confirm the thumb');
	is($lines[3], '[1,""]', 'the opposite thumb restarts the streak, never flips the call');
	is($lines[4], '[0,""]', 'a low score never counts, however often it repeats');
	is($lines[5], '[0,""]', 'an unknown label breaks the streak');
	# (patch lines follow; assert them too)
	my @patch = @lines[6 .. 8];
	is_deeply(\@patch, [1, 0, 0], 'the toggle global follows an ok reply and defaults off');
}

# Mojolicious has no .mjs type; the app registers one so import() of the
# vendored ESM bundle arrives as JavaScript and not octets.
like(slurp("$root/lib/JawnOS.pm"), qr/types->type\(mjs\s*=> 'application\/javascript/,
	'the app serves .mjs with a JavaScript MIME type');

# --- the vendored recognizer is really vendored ---------------------------------
ok(-s "$root/public/js/vendor/mediapipe/gesture_recognizer.task" > 5_000_000,
	'the gesture model is bundled (float16 v1, ~8.4 MB)');
for my $f (qw(vision_bundle.mjs wasm/vision_wasm_internal.js wasm/vision_wasm_internal.wasm
	wasm/vision_wasm_nosimd_internal.js wasm/vision_wasm_nosimd_internal.wasm LICENSE-mediapipe.txt)) {
	ok(-s "$root/public/js/vendor/mediapipe/$f", "vendored mediapipe file $f exists");
}
like(slurp("$root/public/js/vendor/mediapipe/LICENSE-mediapipe.txt"), qr/Apache License\s+Version 2\.0/,
	'the bundled licence text is Apache-2.0 as documented');

# --- THIRD-PARTY rows ------------------------------------------------------------
like($third, qr{\| 2\.27 \|.*tasks-vision.*\*\*Apache-2\.0\*\*.*vendor/mediapipe/vision_bundle\.mjs}s,
	'the JS/wasm vendor row names version, licence and path');
like($third, qr{\| 2\.28 \|.*gesture_recognizer.*\*\*Apache-2\.0\*\*.*gesture_recognizer\.task}s,
	'the model row records the download URL and licence');

# --- the doc ---------------------------------------------------------------------
like($doc, qr{health / guide_camera_feedback}, 'the doc names the setting');
like($doc, qr{jawnosFaceGate\.session\(ms\)}, 'the doc names the bounded session API');
like($doc, qr/No picture is uploaded/, 'the doc states the privacy rule');
like($doc, qr/t\/guide-feedback-gesture\.t/, 'the doc points at its test');

done_testing();

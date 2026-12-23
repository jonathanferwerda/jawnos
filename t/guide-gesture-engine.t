# tests-for: public/js/manager/guide_feedback.js public/js/manager/manager/05_start_menu.js templates/apps/intelligence/guide.html.ep perl/help/topics_apps.pl docs/guide-feedback-gesture.md t/guide-gesture-engine.t
# covers:    the camera gesture engine and its Guide panel: the nineteen row
#            bindings (gesture/action ids, text, compiled), the watch switch
#            and status line, the help topic, the gesture route posts, the
#            unified camera window, continuous watch and gesture hold, action
#            dispatch (rate, wake, close_all, yes/no, compiled Guide action),
#            the close_all/fuck_you shim, privacy guards, and functional node
#            tests of the pure helpers jawnosHandGesture, jawnosWaveState,
#            jawnosHeadGestureState, jawnosGestureConfirmState and
#            jawnosFeedbackTogglePatch.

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
sub slurp { my ($f) = @_; return read_file("$root/$f", binmode => ':utf8') }

my $guide  = slurp('templates/apps/intelligence/guide.html.ep');
my $topics = slurp('perl/help/topics_apps.pl');
my $js     = slurp('public/js/manager/guide_feedback.js');
my $start  = slurp('public/js/manager/manager/05_start_menu.js');
my $doc    = slurp('docs/guide-feedback-gesture.md');

# --- the panel: IDs, labels, options and data attributes --------------------
like($guide, qr/<div class="health_note" id="health_gesture_status" role="status" aria-live="polite"><\/div>/,
	'the requested gesture status line exists beside the eye status');
my $display_tpl = slurp('templates/apps/display.html.ep');
like($display_tpl, qr/id="health_eye_status"/, 'the eye tracking status line lives in the Display Accessibility card');
like($guide, qr/id="health_gesture_note"[^\n]*\n[^\n]*health_gesture_status/,
	'the gesture status line sits next to the gesture save note');
like($guide, qr/<input type="checkbox" id="health_guide_gestures_watch"<% if \(\$ggwatch\) \{ %> checked<% \} %>>/,
	'the watch switch is bound to the Guide pill data');
like($guide, qr/&subs::ui\('Watch for camera gestures'\)/,
	'the watch switch label is translatable');
like($guide, qr/id="health_guide_camera_shutter" class="camera_shutter_toggle"/,
	'the panel draws the privacy shutter switch');
like($guide, qr/stays open continuously/, 'the note explains the continuous camera watch');
like($guide, qr/uses battery/, 'the note explains battery use');
like($guide, qr/never opens for gestures/, 'the note says the camera is off while the switch is off');
like($guide, qr/No picture is uploaded or kept/, 'the note states nothing is uploaded or stored');
like($guide, qr/Ask the Guide compiles your typed sentence/, 'the note explains the LLM compile');
like($guide, qr/id="health_gesture_rows"/, 'the rows live in the gesture rows container');
like($guide, qr/class="health_gesture_row" data-gesture="<%= \$ggid %>" data-action="<%= \$ggact %>" data-text="<%= \$ggtext %>" data-compiled="<%= \$ggcomp %>" data-floor="<%= \$ggfloor %>" data-ext="<%= \$ggext %>"/,
	'each row carries data-gesture/action/text/compiled');
like($guide, qr/class="health_input guide_gesture_action"/, 'each row has the action picker');
like($guide, qr/class="health_input guide_gesture_text" maxlength="300"/, 'each row has the 300-char instruction box');
like($guide, qr/placeholder="<%= &subs::ui\('What should the Guide do\?'\) %>"/, 'the instruction box placeholder is translatable');
like($guide, qr/class="health_action guide_gesture_save"><%= &subs::ui\('Save'\) %>/, 'each row has its Save button');
like($guide, qr/id="health_gesture_note"/, 'the save/compile note exists');
for my $gid (qw(Thumb_Up Thumb_Down Wave Middle_Finger A_OK Nod Shake Peace Vulcan Fingers_1 Fingers_3 Fingers_4 Fingers_5 Smile Gasp Point_Head Point_Eyes Point_Mouth Face_Hold)) {
	like($guide, qr/gesture => '\Q$gid\E'/, "the fallback catalog carries $gid");
}
for my $label ('Thumbs up', 'Thumbs down', 'Wave hello', 'Middle finger', 'A-OK', 'Nod yes', 'Shake head no', 'Peace sign', 'Live long and prosper', 'Hold up 1 finger', 'Hold up 3 fingers', 'Hold up 4 fingers', 'Hold up 5 fingers', 'Smile', 'Gasp', 'Point at my head', 'Point at my eyes', 'Point at my mouth', 'Hold my face in both hands') {
	like($guide, qr/\Q$label\E/, "the gesture label '$label' is on screen");
}
like($guide, qr/class="health_gesture_icon" aria-hidden="true"/, 'each row carries a small icon graphic beside the name');
like($guide, qr/Peace => "[^"]*270C/, 'the peace icon is in the map');
like($guide, qr/Vulcan => "[^"]*1F596/, 'the Vulcan icon is in the map');
for my $act (qw(none rate_good rate_bad wake close_all yes no guide)) {
	like($guide, qr/\b\Q$act\E\b/, "the action id $act is offered");
}
for my $label ('Do nothing', 'Rate the answer good', 'Rate the answer bad', 'Wake the Guide', 'Close all windows', 'Answer yes', 'Answer no', 'Ask the Guide') {
	like($guide, qr/\Q$label\E/, "the action label '$label' is on screen");
}

# --- the help topic ----------------------------------------------------------
for my $label ('Watch for camera gestures', 'Thumbs up', 'Thumbs down', 'Wave hello', 'Middle finger',
	'A-OK', 'Nod yes', 'Shake head no', 'Peace sign', 'Live long and prosper', 'Hold up 1 finger',
	'Hold up 3 fingers', 'Hold up 4 fingers', 'Hold up 5 fingers', 'Smile', 'Gasp', 'Point at my head', 'Point at my eyes', 'Point at my mouth', 'Hold my face in both hands', 'Do nothing', 'Rate the answer good', 'Rate the answer bad',
	'Wake the Guide', 'Close all windows', 'Answer yes', 'Answer no', 'Ask the Guide', 'Save', 'Train',
	'What should the Guide do?') {
	like($topics, qr/'\Q$label\E'/, "the help controls list names '$label'");
}
like($topics, qr/public\/js\/manager\/guide_feedback\.js/,
	'the intelligence topic lists guide_feedback.js among its files');
like($topics, qr/nineteen gestures/, 'the topic describes the nineteen gestures');
like($topics, qr/Wave hello can wake the Guide/, 'the topic says the wave wakes the Guide');
like($topics, qr/Middle finger runs close_all\(\)/, 'the topic says the middle finger closes every window');
like($topics, qr/Nod yes and Shake head no answer yes or no/, 'the topic says nod/shake answer yes/no');
like($topics, qr/Thumbs up and Thumbs down rate the answer good or bad/, 'the topic says thumbs rate the answer');
like($topics, qr/Ask the Guide sends your typed sentence through the Guide/,
	'the topic says Ask the Guide compiles a typed sentence');
like($topics, qr/stays open continuously and watches/, 'the topic documents the continuous watch');
like($topics, qr/Nothing is uploaded or stored/, 'the topic states the privacy rule');

# --- the engine wiring --------------------------------------------------------
like($js, qr/var SESSION_MS = 7000;/, 'a rating window is seven seconds');
like($js, qr/var WATCH_SESSION_MS = 30000;/, 'the watch requests one long session while its hold keeps it open');
like($js, qr/var TRAIN_WINDOW_MS = 8000;/, 'a training window is eight seconds');
like($js, qr/var SAMPLE_MS = 120;/, 'hand sampling is about eight hertz');
like($js, qr/var FACE_SAMPLE_MS = 250;/, 'face sampling is about four hertz');
like($js, qr/var CONFIRM_SAMPLES = 2;/, 'a static hold confirms on two samples');
like($guide, qr/class="health_action guide_gesture_train"/, 'every row carries a Train button');
like($guide, qr/class="health_gesture_train_status" role="status"/, 'every row carries a training status beside its Train button');
unlike($guide, qr/if \(\$ggid eq 'Thumb_Up'.*guide_gesture_train/s, 'the Train button is not limited to the thumbs');
like($js, qr/jawnosTrainFloor/, 'the trained floor is a pure helper');
like($js, qr/guide_gesture_train/, 'the train button posts the training save');
like($js, qr/post\[field\] = String\(value\)/, 'training posts gesture, train flag and the learned field');
like($topics, qr/Train on any row learns your own threshold/, 'the topic describes training');
like($js, qr/var CONFIRM_SCORE = 0\.6;/, 'the confirm floor sits where laptop thumb scores actually hover');
like($js, qr/var COOLDOWN_MS = 2500;/, 'each gesture has a 2.5 s cooldown');
like($js, qr/function startWindow\(ms, bar, kind, persistent\)/,
	'one camera window function handles rating, training and persistent watch windows');
like($js, qr/if \(windowActive\) \{[\s\S]{0,220}attachRatingBar\(bar\);/,
	'an open window is reused and remembers an arriving verdict bar');
like($js, qr/function attachRatingBar\(bar\) \{[\s\S]{0,120}activeBar = bar;/,
	'and the attached bar becomes the rating prompt');
like($js, qr/window\.jawnosFaceGate\.session\(dur\)/,
	'the window borrows the shared camera through the gate');
like($js, qr/typeof window\.jawnosFaceGate\.session !== 'function'/,
	'the gate API is guarded with typeof');
like($js, qr/typeof window\.jawnosFaceGate\.sessionEnd === 'function'/,
	'the session end is guarded with typeof');
like($js, qr/window\.jawnosFaceGate\.sessionEnd\(\)/, 'every exit closes the gate session');
like($js, qr/function scheduleNextWindow\(\)/, 'the watch cycle reopens the watch window after a bounded one ends');
like($js, qr/documentHidden\(\)/, 'the watch is suppressed while the page is hidden');
like($js, qr/addEventListener\('visibilitychange'/, 'a hidden page stops the watch');
like($js, qr/pendingBars\.length < 4/, 'pending verdict bars are capped');
unlike($js, qr/getUserMedia/, 'the script never opens a camera itself');
is((() = ($js =~ /navigator\.mediaDevices/g)), 0, 'no mediaDevices access at all');
unlike($js, qr/window\.localStorage|window\.sessionStorage|indexedDB\.open|document\.cookie\s*=|createObjectURL/,
	'no browser storage or blob URL anywhere in the script');
like($js, qr/faceCanvas = document\.createElement\('canvas'\)/, 'a small face canvas is used in memory');
like($js, qr/ctx\.drawImage\(video, 0, 0, fw, fh\)/, 'the face frame is downscaled before detection');
unlike($js, qr/appendChild\(faceCanvas\)|toDataURL|toBlob/, 'the face canvas is never kept, appended or encoded');
like($js, qr/faceapi\.detectSingleFace\(faceCanvas, opts\)\.withFaceLandmarks\(\)/,
	'head landmarks come from face-api detectSingleFace with landmarks');
like($js, qr/inputSize: 160, scoreThreshold: 0\.4/, 'face detection uses the 160 px, 0.4 options');
like($js, qr/var nose = lm\[30\];/, 'head motion reads the nose tip landmark 30');
like($js, qr/detectSingleFace[\s\S]{0,400}if \(!res \|\| !res\.landmarks\) \{ headPrev = null; latestFaceFrame/,
	'no face found resets the head state quietly');
like($js, qr/window\.jawnosFaceGate\.load\(\)/, 'face landmarks load through the gate');
like($js, qr/gate\.load\(\)[\s\S]{0,400}\.catch\(/, 'face model failures are caught');
like($js, qr/needFaceGestures\(\)/, 'head recognition runs only when a nod/shake binding is active');
like($js, qr/recognizeForVideo\(video, performance\.now\(\)\)/, 'hand recognition samples the video at 5 Hz');
like($js, qr/runningMode: 'VIDEO'/, 'the recognizer runs in VIDEO mode');
like($js, qr/'\/js\/vendor\/mediapipe\/vision_bundle\.mjs'/, 'the recognizer uses the vendored bundle');
like($js, qr/'\/js\/vendor\/mediapipe\/gesture_recognizer\.task'/, 'the recognizer uses the vendored model');
like($js, qr/TODO\(model\)/, 'a named TODO documents the missing-model degrade path');
unlike($js, qr{https?://}, 'no runtime CDN dependency in the script');

# status strings
like($js, qr/gfT\('Camera gestures are off\.'\)/, 'the idle status says gestures are off');
like($js, qr/gfT\('Watching for a gesture…'\)/, 'an open window says it is watching');
unlike($js, qr/Waiting for the next watch window/, 'the watch no longer waits between windows');
like($js, qr/holdStart\('gesture'\)/, 'the watch takes a named hold on the shared camera');
like($js, qr/holdStop\('gesture'\)/, 'and releases it when the switch goes off or the page hides');
like($js, qr/startWindow\(WATCH_SESSION_MS, null, 'watch', true\)/, 'the watch opens one persistent camera window');
like($js, qr/if \(!persistent\) \{/, 'the persistent watch window has no expiry backstop');
like($js, qr/function attachRatingBar/, 'a rating prompt rides the open watch window');
like($js, qr/function closeActiveBar/, 'and clears itself without closing the watch');
like($js, qr/if \(shutterClosed\(\)\) \{ return false; \}/, 'no camera window opens while the shutter is closed');
like($js, qr/Privacy shutter is closed\./, 'the gesture status says the shutter is closed');
like($js, qr/gfT\('The camera gesture is unavailable\.'\)/, 'the camera-unavailable status exists');
like($js, qr/gfT\('The gesture model is unavailable\.'\)/, 'the model-unavailable status exists');
like($js, qr/gfT\('Show 👍 or 👎 to the camera'\)/, 'a rating window prompts for a thumb');
like($js, qr/gfT\('Thumbs up noted\.'\)/, 'the verdict bar note is translatable');

# action dispatch and routes
like($js, qr/\$\.post\('\/manager\/intelligence\/guide', \{ op: 'guide_camera_feedback', value: value \}/,
	'the rating toggle posts its op');
like($js, qr/\$\.post\('\/manager\/intelligence\/guide', \{ op: 'guide_gestures_watch', value: value \}/,
	'the watch toggle posts its op');
like($js, qr/\$\.post\('\/manager\/intelligence\/gesture', \{ gesture: gesture, action: action, text: text \}/,
	'Save posts gesture/action/text to the gesture route');
like($js, qr/window\.jawnos_guide_gestures_watch = on;/, 'the reply updates the watch global');
like($js, qr/window\.jawnos_guide_gestures_watch = 0;/, 'turning the watch off updates the global at once');
like($js, qr/'\/manager\/help\/pending'/, 'yes/no falls back to GET /manager/help/pending');
like($js, qr/'\/manager\/help\/pending\/confirm'/, 'yes posts the pending confirm route');
like($js, qr/'\/manager\/help\/pending\/cancel'/, 'no posts the pending cancel route');
like($js, qr/'\.help_pending_confirm'/, 'yes clicks a visible pending confirm button');
like($js, qr/'\.help_pending_cancel'/, 'no clicks a visible pending cancel button');
like($js, qr/'\.assistant_staged_approve'/, 'yes falls back to the staged approve button');
like($js, qr/'\.assistant_staged_delete'/, 'no falls back to the staged delete button');
like($js, qr/span\[verdict="' \+ verdict \+ '"\]/, 'rating presses the bar own verdict span');
like($js, qr/span\.click\(\);/, 'the verdict press is a real click');
unlike($js, qr{\$\.post\('/manager/help/feedback'}, 'the verdict POST stays in the page handler');
like($js, qr/window\.thejawnCompanionConverse\(\)/, 'wake tries the companion first');
like($js, qr/window\.jawnConversationWake\(\)/, 'wake falls back to the Help window conversation');
like($js, qr/window\.assistantOpen\(\)/, 'wake falls back to the associate panel');
like($js, qr/window\.close_all\(\)/, 'the close_all action calls close_all');
like($js, qr/window\.fuck_you\(\)/, 'close_all keeps the old function fallback');
like($js, qr/window\.helpDoAction\(action, function \(obs, friendly\)/,
	'a compiled action runs through helpDoAction');
like($js, qr/action\.action === 'say'/, 'compiled say shows text instead of executing it');
like($js, qr/The Guide could not run that here \(/, 'the unavailable executor status names the compiled action');
my $page_agent = slurp('public/js/manager/page_agent.js');
like($js, qr/jawnosGestureBuiltinForText\(text, pickOpts\)/, 'save chooses a built-in whose name the typed text exactly matches');
like($js, qr/Saved as /, 'a guide save reports the compiled action name');
like($js, qr/if \(saveInFlight\)/, 'overlapping saves are refused while one is in flight');
like($js, qr/rr\.gesture !== gesture/, 'a save reply only rewrites its own row in the panel');
my $help_js = slurp('public/js/manager/help.js');
like($help_js, qr/a\.action === 'mute_toggle'/, 'the executor flips the output mute for mute_toggle');
like($help_js, qr/\/manager\/sound\/mute/, 'mute_toggle posts the explicit flipped value');
like($page_agent, qr/if \(!app && panel && typeof assistantTopicFor/, 'pageAgentApp guards a missing panel instead of throwing through the gesture executor path');
like($js, qr/JSON\.parse\(compiled\)/, 'the compiled action is parsed as JSON');
unlike($js, qr/eval\(|new Function\(/, 'the script never evaluates saved text as JavaScript');
like($js, qr/function setStatus\(text\)/, 'setStatus updates the gesture status line');
like($js, qr/function webglAvailable\(\)/, 'the engine checks for a WebGL context before opening a window');
like($js, qr/gate\.engineStatus\(\)/, 'the hand loop reads the engine status when the engine owns the camera');
like($js, qr/function holdEngineHands\(ms\)/, 'gesture training can hold the engine hand pass awake');
like($js, qr/holdEngineHands\(TRAIN_WINDOW_MS \+ 3000\)/, 'the training window arms the hand-pass lease');
like($js, qr/holdEngineHands\(0\)/, 'finishing training releases the hand-pass lease');
like(slurp('public/js/manager/face_tracking.js'), qr#/manager/vision/hold#, 'the gate posts the bounded hold lease');
like(slurp('public/js/manager/face_tracking.js'), qr/engineHold: visionHold,/, 'and exposes it on the gate');
like($js, qr/engineHandResult/, 'building the recognizer result from engine hand landmarks');
like($js, qr/vision\.hand_sample/, 'the hand loop dedupes on the engine hand sample counter');
like($js, qr/sample === engineHandSample/, 'a cached hand status is not confirmed twice');
like($js, qr/vision\.face_sample/, 'the face loop dedupes on the engine face sample counter');
like($js, qr/sample === engineFaceSample/, 'a cached face status is not confirmed twice');
like($js, qr/hand_landmarks/, 'from the engine status hand landmarks');
like($js, qr/processEngineFace/, 'the face loop reads engine face features');
like($js, qr/mouth_open/, 'including the mouth metrics');
like($js, qr/jawnosFaceExpressionFromMetrics/, 'sharing the expression thresholds with the browser path');
like($js, qr/Camera gestures need WebGL/, 'it says plainly when the window has no WebGL');
like($js, qr/function syncStatusDom\(\)/, 'the status line is re-applied when the Guide panel renders later');
like($js, qr/getElementById\('health_gesture_status'\)/, 'the status line is health_gesture_status');
like($js, qr/getElementById\('health_gesture_note'\)/, 'the save note is health_gesture_note');
like($js, qr/#health_gesture_rows \.health_gesture_row/, 'bindings are read from the DOM rows');
like($js, qr/if \(!bindingFor\(name\)\.row\) \{ readRows\(\); \}/, 'dispatch refreshes bindings when the rows rendered after load');
like($js, qr/if \(sawRows\) \{ readRows\(\); \}/, 'the observer rebinds when the panel rows appear');
like($js, qr/Thumb_Up: \{ action: 'rate_good'/, 'the fallback bindings match the contract');

# --- start menu: close_all and the delegating shim ---------------------------
like($start, qr/function close_all\(\) \{/, 'the close implementation is named close_all');
like($start, qr/function fuck_you\(\) \{ return close_all\(\); \}/,
	'fuck_you still delegates to close_all for old callers');
unlike($start, qr/locationWatchers/, 'close_all no longer references an undefined locationWatchers loop');
like($start, qr/\$\(document\)\.on\('click', '\.fuck_you', function\(\) \{[\s\S]{0,80}close_all\(\);/
	, 'the .fuck_you click handler still closes all windows');
like($start, qr/\$\(document\)\.on\('click', '\.close_all', function\(\) \{[\s\S]{0,80}close_all\(\);/
	, 'the .close_all click handler is kept');

# --- the doc ------------------------------------------------------------------
like($topics, qr/Peace sign is the two-finger V/, 'the topic describes the peace sign');
like($topics, qr/Live long and prosper is the Vulcan salute/, 'the topic describes the Vulcan salute');
like($topics, qr/typing in the box and pressing Save with the picker untouched saves that row as Ask the Guide/, 'the topic says typed text saves as Ask the Guide');
like($js, qr/jawnosHandSample/, 'landmark gestures carry their own confirm score');
like($js, qr/jawnosFaceExpression/, 'smile and gasp come from the face landmarks');
like($js, qr/jawnosGestureSaveAction\(action, text, loadedAction\)/, 'save promotes typed text beside the untouched picker to the guide action');
like($js, qr/numHands: 2/, 'the recognizer runs with two hands for the face hold');
like($js, qr/jawnosFaceHoldGesture/, 'the face hold is derived from both hands');
like($js, qr/jawnosFacePointGesture/, 'pointing at a face feature is derived from the fingertip');
like($js, qr/jawnosRatingOverride/, 'the rating override is a pure helper');
like($js, qr/var override = jawnosRatingOverride\(name, feedbackOn\(\), nowMs\(\), ratingUntil\)/, 'dispatch applies the rating override to the thumbs');
like($topics, qr/Point at my head, Point at my eyes and Point at my mouth follow your pointing fingertip/, 'the topic describes pointing at face features');
like($topics, qr/For a few seconds after each answer, followups included, the thumbs rate whatever they are assigned/, 'the topic describes the rating override window');
like($doc, qr/Nineteen gestures|nineteen gestures/i, 'the doc names the nineteen gestures');
like($doc, qr/Middle_Finger/, 'the doc names Middle_Finger');
like($doc, qr/A_OK/, 'the doc names A_OK');
like($doc, qr/Wave/, 'the doc names Wave');
like($doc, qr/Nod/, 'the doc names Nod');
like($doc, qr/Shake/, 'the doc names Shake');
like($doc, qr/Gasp/, 'the doc names Gasp');
like($doc, qr/Vulcan/, 'the doc names Vulcan');
like($doc, qr/Fingers_1/, 'the doc names Fingers_1');
like($doc, qr/Face_Hold/, 'the doc names Face_Hold');
like($doc, qr/Point_Eyes/, 'the doc names Point_Eyes');
like($doc, qr/continuous watch/i, 'the doc describes the continuous watch');
like($doc, qr/holdStart\('gesture'\)/, 'the doc names the gesture hold');
like($doc, qr/close_all\(\)/, 'the doc explains middle finger -> close_all()');
like($doc, qr/compiled/, 'the doc explains the compiled Guide action');
like($doc, qr/No picture is uploaded/, 'the doc states the privacy rule');
like($doc, qr/dark room/, 'the doc notes the dark-room face-landmark limit');
like($doc, qr/jawnosHandGesture/, 'the doc names the exported pure helpers');

# --- functional node tests of the pure helpers --------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;
SKIP: {
	skip 'node not installed', 65 unless $have_node;

	my $sandbox = <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
var jq = function () { return { on: function () {}, is: function () { return false; }, prop: function () {} }; };
jq.fn = {}; jq.ajax = function () {};
var sandbox = {
	$: jq, jQuery: jq,
	window: {},
	document: { readyState: 'complete', addEventListener: function () {},
		querySelectorAll: function () { return []; },
		createElement: function () { return { style: {}, setAttribute: function () {} }; },
		body: {} },
	performance: { now: function () { return 0; } },
	import: function () { return Promise.reject(new Error('no module in node')); },
	Promise: Promise, WeakSet: WeakSet, setTimeout: setTimeout, clearTimeout: clearTimeout,
	MutationObserver: undefined,
};
sandbox.self = sandbox.window;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
try { vm.runInContext(src, sandbox, { filename: 'guide_feedback.js' }); }
catch (e) { console.log('LOAD_FAIL ' + e.message); process.exit(1); }
var W = sandbox.window;
var hand = W.jawnosHandGesture, wave = W.jawnosWaveState, head = W.jawnosHeadGestureState;
var feed = W.jawnosGestureConfirmState, patch = W.jawnosFeedbackTogglePatch;
if (typeof hand !== 'function' || typeof wave !== 'function' || typeof head !== 'function'
	|| typeof feed !== 'function' || typeof patch !== 'function') {
	console.log('MISSING_SEAM'); process.exit(1);
}
var out = [];
function pt(x, y) { return { x: x, y: y, z: 0 }; }
// A right hand pointing up: wrist (0.5,0.9), MCPs at y~0.6, extended tips at y<=0.42.
function baseHand() {
	var lm = [];
	for (var i = 0; i < 21; i++) { lm[i] = pt(0.5, 0.7); }
	lm[0] = pt(0.5, 0.9);
	lm[2] = pt(0.36, 0.78); lm[3] = pt(0.32, 0.72); lm[4] = pt(0.28, 0.66);
	lm[5] = pt(0.42, 0.62); lm[6] = pt(0.42, 0.48); lm[8] = pt(0.42, 0.34);
	lm[9] = pt(0.50, 0.60); lm[10] = pt(0.50, 0.45); lm[12] = pt(0.50, 0.30);
	lm[13] = pt(0.58, 0.62); lm[14] = pt(0.58, 0.48); lm[16] = pt(0.58, 0.34);
	lm[17] = pt(0.64, 0.66); lm[18] = pt(0.64, 0.53); lm[20] = pt(0.64, 0.42);
	lm[1] = pt(0.46, 0.82);
	lm[7] = pt(0.42, 0.41); lm[11] = pt(0.50, 0.38); lm[15] = pt(0.58, 0.41); lm[19] = pt(0.64, 0.47);
	return lm;
}
// Middle finger only: fold index, ring and pinky.
var mf = baseHand();
mf[6] = pt(0.42, 0.60); mf[8] = pt(0.44, 0.66);
mf[14] = pt(0.58, 0.60); mf[16] = pt(0.56, 0.66);
mf[18] = pt(0.64, 0.64); mf[20] = pt(0.63, 0.70);
out.push('MF=' + hand('', 0, mf, 1));
// A-OK: index tip touches thumb tip, the other three fingers extended.
var ok = baseHand();
ok[4] = pt(0.30, 0.62); ok[8] = pt(0.30, 0.62); ok[6] = pt(0.36, 0.56);
out.push('OK=' + hand('', 0, ok, 1));
out.push('THUMB=' + hand('Thumb_Up', 0.9, null, 1));
out.push('THUMB_LOW=' + hand('Thumb_Up', 0.4, null, 1));
out.push('PALM=' + hand('Open_Palm', 0.8, null, 1));
out.push('FIST=' + hand('Closed_Fist', 0.9, baseHand(), 1));
// Wave: sideways oscillation across four samples fires once.
var w = null;
w = wave(w, 0.20, 0.50, 0); w = wave(w, 0.35, 0.50, 100);
w = wave(w, 0.20, 0.50, 200);
out.push('WAVE_PRE=' + w.wave);
w = wave(w, 0.35, 0.50, 300);
out.push('WAVE=' + w.wave);
// Wave rejects vertical drift.
var wd = null;
wd = wave(wd, 0.20, 0.40, 0); wd = wave(wd, 0.35, 0.55, 100);
wd = wave(wd, 0.20, 0.42, 200); wd = wave(wd, 0.35, 0.55, 300);
out.push('WAVE_DRIFT=' + wd.wave);
// Wave rejects too small an amplitude.
var ws = null;
ws = wave(ws, 0.49, 0.50, 0); ws = wave(ws, 0.52, 0.50, 100);
ws = wave(ws, 0.49, 0.50, 200); ws = wave(ws, 0.52, 0.50, 300);
out.push('WAVE_SMALL=' + ws.wave);
// Nod: vertical oscillation, little horizontal range.
var nd = null;
nd = head(nd, 0.50, 0.50, 0); nd = head(nd, 0.50, 0.58, 100);
nd = head(nd, 0.50, 0.50, 200);
out.push('NOD_PRE=' + nd.gesture);
nd = head(nd, 0.50, 0.58, 300);
out.push('NOD=' + nd.gesture);
// Shake: horizontal mirror.
var sh = null;
sh = head(sh, 0.50, 0.50, 0); sh = head(sh, 0.58, 0.50, 100);
sh = head(sh, 0.50, 0.50, 200); sh = head(sh, 0.58, 0.50, 300);
out.push('SHAKE=' + sh.gesture);
// Confirm state: Middle_Finger and A_OK are static; others reset.
var s = feed(null, 'Middle_Finger', 0.9, 3, 0.7); s = feed(s, 'Middle_Finger', 0.9, 3, 0.7);
out.push('MF_STREAK=' + s.streak + ':' + s.confirmed);
s = feed(s, 'Middle_Finger', 0.9, 3, 0.7);
out.push('MF_CONFIRM=' + s.confirmed);
s = feed({ label: 'A_OK', streak: 2, confirmed: '' }, 'A_OK', 0.8, 3, 0.7);
out.push('OK_CONFIRM=' + s.confirmed);
s = feed({ label: 'Thumb_Up', streak: 2, confirmed: '' }, 'Wave', 0.9, 3, 0.7);
out.push('WAVE_RESETS=' + s.streak);
out.push('PATCH=' + patch({ ok: 1, value: 'on' }) + ',' + patch({ ok: 1, value: 'off' }) + ',' + patch(undefined));
// Peace: index and middle out, ring, pinky and thumb folded.
var peace = baseHand();
peace[14] = pt(0.53, 0.64); peace[16] = pt(0.53, 0.66);
peace[18] = pt(0.55, 0.66); peace[20] = pt(0.55, 0.68); peace[4] = pt(0.52, 0.84);
out.push('PEACE=' + hand('', 0, peace, 1));
var one = baseHand();
one[10] = pt(0.51, 0.64); one[12] = pt(0.51, 0.66);
one[14] = pt(0.53, 0.64); one[16] = pt(0.53, 0.66);
one[18] = pt(0.55, 0.66); one[20] = pt(0.55, 0.68); one[4] = pt(0.52, 0.84);
out.push('ONE=' + hand('', 0, one, 1));
var three = baseHand();
three[18] = pt(0.55, 0.66); three[20] = pt(0.55, 0.68); three[4] = pt(0.52, 0.84);
out.push('THREE=' + hand('', 0, three, 1));
var four = baseHand();
four[4] = pt(0.52, 0.84);
out.push('FOUR=' + hand('', 0, four, 1));
var vul = baseHand();
vul[12] = pt(0.44, 0.34); vul[16] = pt(0.62, 0.38);
out.push('VULCAN=' + hand('', 0, vul, 1));
var mfs = W.jawnosHandSample('Closed_Fist', 0.2, mf, 1);
out.push('MF_SAMPLE=' + mfs.gesture + ':' + mfs.score);
function mouth(c48, c54, c51, c57) {
	var p = []; for (var i = 0; i < 68; i++) { p[i] = pt(0.5, 0.5); }
	p[48] = pt(c48[0], c48[1]); p[54] = pt(c54[0], c54[1]); p[51] = pt(c51[0], c51[1]); p[57] = pt(c57[0], c57[1]);
	return p;
}
out.push('FACE_NEUTRAL=' + W.jawnosFaceExpression(mouth([0.40, 0.60], [0.60, 0.60], [0.50, 0.58], [0.50, 0.62])));
out.push('FACE_SMILE=' + W.jawnosFaceExpression(mouth([0.38, 0.56], [0.62, 0.56], [0.50, 0.60], [0.50, 0.64])));
out.push('FACE_GASP=' + W.jawnosFaceExpression(mouth([0.42, 0.58], [0.58, 0.58], [0.50, 0.54], [0.50, 0.66])));
out.push('SAVE_TYPED=' + W.jawnosGestureSaveAction('rate_good', 'open music app', 'rate_good'));
out.push('SAVE_BARE=' + W.jawnosGestureSaveAction('rate_good', '  ', 'rate_good'));
var ps2 = null;
ps2 = feed(ps2, 'Peace', 0.9, 3, 0.7); ps2 = feed(ps2, 'Peace', 0.9, 3, 0.7); ps2 = feed(ps2, 'Peace', 0.9, 3, 0.7);
out.push('PEACE_CONFIRM=' + ps2.confirmed);
// Landmarks present are authoritative: a Pointing_Up label on a fist
// frame must not relabel it Fingers_1 (that read a middle finger as one).
var fist = baseHand();
[6, 10, 14, 18].forEach(function (pip) { fist[pip + 2] = pt(fist[pip].x, fist[pip].y + 0.02); });
fist[4] = pt(fist[2].x - 0.01, fist[2].y + 0.02);
out.push('FIST_POINT=' + hand('Pointing_Up', 0.9, fist, 1));
// Comparative middle finger: pip moved up near the tip so the strict
// extension ratio fails, but the tip still reaches farthest by far.
var mf2 = baseHand();
mf2[6] = pt(mf[6].x, mf[6].y); mf2[8] = pt(mf[8].x, mf[8].y);
mf2[14] = pt(mf[14].x, mf[14].y); mf2[16] = pt(mf[16].x, mf[16].y);
mf2[18] = pt(mf[18].x, mf[18].y); mf2[20] = pt(mf[20].x, mf[20].y);
mf2[10] = pt(mf2[12].x, mf2[12].y + 0.03);
out.push('MF_COMPARE=' + hand('', 0, mf2, 1));
// Flicker: an empty frame holds the streak instead of breaking it.
var fl = feed(null, 'Middle_Finger', 0.9, 2, 0.7);
fl = feed(fl, '', 0, 2, 0.7);
out.push('FLICKER_HOLD=' + fl.streak + ':' + fl.label);
fl = feed(fl, 'Middle_Finger', 0.9, 2, 0.7);
out.push('FLICKER_CONFIRM=' + fl.confirmed);
// Deliberately changing the picker is respected even with text in the box.
out.push('SAVE_PICKED=' + W.jawnosGestureSaveAction('close_all', 'close all windows', 'guide'));
// Face frame + pointing targets, in normalized coordinates.
var ff = W.jawnosFaceFrame(mouth([0.42, 0.58], [0.58, 0.58], [0.50, 0.54], [0.50, 0.66]), 1, 1, { x: 0.35, y: 0.25, width: 0.3, height: 0.4 });
out.push('FRAME_HEAD=' + ff.head.x.toFixed(2) + ':' + ff.width.toFixed(2));
var faceObj = { box: { x: 0.35, y: 0.25, width: 0.3, height: 0.4 }, width: 0.3, head: { x: 0.5, y: 0.25 }, eyes: [{ x: 0.44, y: 0.4 }, { x: 0.56, y: 0.4 }], mouth: { x: 0.5, y: 0.55 } };
out.push('POINT_HEAD=' + W.jawnosFacePointGesture({ x: faceObj.head.x, y: faceObj.head.y + 0.02 }, faceObj));
out.push('POINT_EYES=' + W.jawnosFacePointGesture({ x: faceObj.eyes[0].x + 0.01, y: faceObj.eyes[0].y + 0.01 }, faceObj));
out.push('POINT_MOUTH=' + W.jawnosFacePointGesture({ x: faceObj.mouth.x, y: faceObj.mouth.y + 0.01 }, faceObj));
out.push('POINT_FAR=' + W.jawnosFacePointGesture({ x: 0.1, y: 0.1 }, faceObj));
var onePt = baseHand();
onePt[10] = pt(one[10].x, one[10].y); onePt[12] = pt(one[12].x, one[12].y);
onePt[14] = pt(one[14].x, one[14].y); onePt[16] = pt(one[16].x, one[16].y);
onePt[18] = pt(one[18].x, one[18].y); onePt[20] = pt(one[20].x, one[20].y);
onePt[4] = pt(one[4].x, one[4].y);
onePt[8] = pt(faceObj.mouth.x, faceObj.mouth.y - 0.02);
onePt[6] = pt(onePt[8].x, onePt[8].y + 0.12);
out.push('POINT_HAND=' + W.jawnosHandSample('', 0, onePt, 1, faceObj).gesture);
var faceObj2 = { box: { x: 0.35, y: 0.2, width: 0.3, height: 0.5 }, width: 0.3, head: { x: 0.5, y: 0.2 }, eyes: faceObj.eyes, mouth: faceObj.mouth };
var handL = baseHand().map(function (p) { return pt(p.x - 0.18, p.y + 0.05); });
var handR = baseHand().map(function (p) { return pt(p.x + 0.18, p.y + 0.05); });
out.push('FACE_HOLD=' + W.jawnosFaceHoldGesture([handL, handR], faceObj2));
out.push('FACE_HOLD_ONE=' + W.jawnosFaceHoldGesture([handL, handL], faceObj2));
out.push('OVERRIDE_UP=' + W.jawnosRatingOverride('Thumb_Up', true, 100, 200));
out.push('OVERRIDE_OFF=' + W.jawnosRatingOverride('Thumb_Up', false, 100, 200));
out.push('OVERRIDE_LATE=' + W.jawnosRatingOverride('Thumb_Down', true, 300, 200));
out.push('OVERRIDE_NOD=' + W.jawnosRatingOverride('Nod', true, 100, 200));
out.push('TRAIN_MID=' + W.jawnosTrainFloor([0.65, 0.7, 0.62, 0.68]));
out.push('TRAIN_HIGH=' + W.jawnosTrainFloor([0.9, 0.95, 0.92]));
out.push('TRAIN_LOW=' + W.jawnosTrainFloor([0.52, 0.55, 0.6]));
out.push('TRAIN_FEW=' + W.jawnosTrainFloor([0.62, 0.65]));
out.push('EXT_TRAIN=' + W.jawnosTrainExt([1.2, 1.15, 1.3]));
out.push('RAISE_TRAIN=' + W.jawnosTrainRaise([0.12, 0.14, 0.13]));
out.push('OPEN_TRAIN=' + W.jawnosTrainOpen([0.4, 0.45, 0.42]));
out.push('RADIUS_TRAIN=' + W.jawnosTrainRadius([0.8, 0.84, 0.8]));
out.push('FRATIO=' + (W.jawnosFingerRatio(baseHand(), 8, 6, 5, 1) > 1.08 ? 'EXT' : 'NO'));
var mmn = W.jawnosFaceMouthMetrics(mouth([0.40, 0.60], [0.60, 0.60], [0.50, 0.58], [0.50, 0.62]));
out.push('METRICS=' + mmn.open.toFixed(2) + ':' + mmn.raise.toFixed(2));
out.push('EXPR_CALIB=' + W.jawnosFaceExpression(mouth([0.38, 0.58], [0.62, 0.58], [0.50, 0.60], [0.50, 0.64]), { raise: 0.12 }));
var oneWeak = one.map(function (p) { return pt(p.x, p.y); });
oneWeak[8] = pt(oneWeak[8].x, oneWeak[6].y + 0.06);
out.push('PEACE_CALIB=' + W.jawnosHandSample('', 0, oneWeak, 1, null, { ext: 1.2 }).gesture);
out.push('POINT_FAR2=' + W.jawnosFacePointGesture({ x: faceObj.mouth.x, y: faceObj.mouth.y + 0.13 }, faceObj));
out.push('POINT_RAD=' + W.jawnosFacePointGesture({ x: faceObj.mouth.x, y: faceObj.mouth.y + 0.13 }, faceObj, { Point_Mouth: 2 }));
var pickOpts = [['none', 'Do nothing'], ['close_all', 'Close all windows'], ['guide', 'Ask the Guide']];
out.push('BUILTIN_TEXT=' + W.jawnosGestureBuiltinForText(' close  ALL windows ', pickOpts));
out.push('BUILTIN_NONE=' + W.jawnosGestureBuiltinForText('open music app', pickOpts));
out.push('COMPILED_NAME=' + W.jawnosGestureCompiledName('{"action":"close_windows","all":true}'));
out.push('SAVE_CLEAR=' + W.jawnosGestureSaveAction('guide', '  ', 'guide'));
console.log(out.join('\n'));
JS
	my ($sh, $spath) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $sh $sandbox;
	close $sh;
	my $out = `$node "$spath" "$root/public/js/manager/guide_feedback.js" 2>&1`;
	my @lines = split /\n/, ($out // '');
	is($lines[0], 'MF=Middle_Finger', 'middle finger extended alone is derived from landmarks');
	is($lines[1], 'OK=A_OK', 'touching thumb and index with three fingers out is A_OK');
	is($lines[2], 'THUMB=Thumb_Up', 'built-in Thumb_Up is recognized');
	is($lines[3], 'THUMB_LOW=', 'a low-score thumb is ignored');
	is($lines[4], 'PALM=Open_Palm', 'Open_Palm is offered as the wave candidate');
	is($lines[5], 'FIST=', 'an open palm landmark shape is not mistaken for a fist gesture');
	is($lines[6], 'WAVE_PRE=false', 'a wave needs its second reversal before firing');
	is($lines[7], 'WAVE=true', 'two horizontal reversals with amplitude fire the wave');
	is($lines[8], 'WAVE_DRIFT=false', 'vertical drift prevents a wave');
	is($lines[9], 'WAVE_SMALL=false', 'too small a horizontal sweep prevents a wave');
	is($lines[10], 'NOD_PRE=', 'a nod needs its second vertical reversal');
	is($lines[11], 'NOD=Nod', 'two vertical reversals with no horizontal range are a nod');
	is($lines[12], 'SHAKE=Shake', 'two horizontal reversals with no vertical range are a shake');
	is($lines[13], 'MF_STREAK=2:', 'two middle-finger samples are still waiting');
	is($lines[14], 'MF_CONFIRM=Middle_Finger', 'three middle-finger samples confirm');
	is($lines[15], 'OK_CONFIRM=A_OK', 'A_OK confirms on its third sample');
	is($lines[16], 'WAVE_RESETS=0', 'a motion gesture breaks the static streak');
	is($lines[17], 'PATCH=1,0,0', 'the toggle patch follows an ok reply and defaults off');
	is($lines[18], 'PEACE=Peace', 'index and middle out with the rest folded is the peace sign');
	is($lines[19], 'ONE=Fingers_1', 'index alone held up is one finger');
	is($lines[20], 'THREE=Fingers_3', 'three fingers out and pinky folded is three');
	is($lines[21], 'FOUR=Fingers_4', 'four fingers out and thumb folded is four');
	is($lines[22], 'VULCAN=Vulcan', 'the salute spread between middle and ring is Vulcan');
	is($lines[23], 'MF_SAMPLE=Middle_Finger:0.9', 'a landmark middle finger carries the landmark confirm score, not the recognizer score');
	is($lines[24], 'FACE_NEUTRAL=', 'a neutral mouth is neither smile nor gasp');
	is($lines[25], 'FACE_SMILE=Smile', 'lifted mouth corners are a smile');
	is($lines[26], 'FACE_GASP=Gasp', 'a mouth opened tall is a gasp');
	is($lines[27], 'SAVE_TYPED=guide', 'typed text saves as the guide action whatever the picker says');
	is($lines[28], 'SAVE_BARE=rate_good', 'an empty text box keeps the picked action');
	is($lines[29], 'PEACE_CONFIRM=Peace', 'three peace samples confirm');
	is($lines[30], 'FIST_POINT=', 'landmarks in hand beat a Pointing_Up label on a fist frame');
	is($lines[31], 'MF_COMPARE=Middle_Finger', 'the farthest tip alone is the middle finger even when strict extension misses');
	is($lines[32], 'FLICKER_HOLD=1:Middle_Finger', 'an empty frame holds a forming streak');
	is($lines[33], 'FLICKER_CONFIRM=Middle_Finger', 'the next real sample completes the flickered hold');
	is($lines[34], 'SAVE_PICKED=close_all', 'a deliberately changed picker is respected even with text in the box');
	is($lines[35], 'FRAME_HEAD=0.50:0.30', 'the face frame carries the head point and normalized width');
	is($lines[36], 'POINT_HEAD=Point_Head', 'a fingertip at the top of the face box is pointing at the head');
	is($lines[37], 'POINT_EYES=Point_Eyes', 'a fingertip at an eye centre is pointing at the eyes');
	is($lines[38], 'POINT_MOUTH=Point_Mouth', 'a fingertip at the mouth centre is pointing at the mouth');
	is($lines[39], 'POINT_FAR=', 'a fingertip far from the face points at nothing');
	is($lines[40], 'POINT_HAND=Point_Mouth', 'a pointing hand at the mouth beats the plain one-finger count');
	is($lines[41], 'FACE_HOLD=Face_Hold', 'both hands at the cheeks with fingers up is the face hold');
	is($lines[42], 'FACE_HOLD_ONE=', 'the same hand twice is not the face hold');
	is($lines[43], 'OVERRIDE_UP=rate_good', 'a live rating override makes thumbs up rate');
	is($lines[44], 'OVERRIDE_OFF=', 'with rating off there is no override');
	is($lines[45], 'OVERRIDE_LATE=', 'an expired rating override falls back to the assigned action');
	is($lines[46], 'OVERRIDE_NOD=', 'non-thumb gestures are never overridden');
	is($lines[47], 'TRAIN_MID=0.58', 'a trained floor sits just under the weakest held sample');
	is($lines[48], 'TRAIN_HIGH=0.6', 'a strong thumb trains up only to the default floor');
	is($lines[49], 'TRAIN_LOW=0.5', 'a weak thumb trains down only to the 0.5 bound');
	is($lines[50], 'TRAIN_FEW=null', 'too few samples trains nothing');
	is($lines[51], 'EXT_TRAIN=1.06', 'a trained extension threshold sits just under the weakest held finger');
	is($lines[52], 'RAISE_TRAIN=0.1', 'a trained smile raise sits just under the weakest held smile');
	is($lines[53], 'OPEN_TRAIN=0.34', 'a trained gasp open sits just under the weakest held gasp');
	is($lines[54], 'RADIUS_TRAIN=1.05', 'a trained pointing radius sits just over the farthest held point');
	is($lines[55], 'FRATIO=EXT', 'an extended finger reads over the extension threshold');
	is($lines[56], 'METRICS=0.20:-0.10', 'mouth metrics measure openness and corner raise');
	is($lines[57], 'EXPR_CALIB=', 'a trained raise above the held smile no longer reads as a smile');
	is($lines[58], 'PEACE_CALIB=', 'a trained extension threshold above a weak held finger no longer reads as a count');
	is($lines[59], 'POINT_FAR2=', 'a fingertip beyond the mouth radius points at nothing untrained');
	is($lines[60], 'POINT_RAD=Point_Mouth', 'a trained radius twice the default reaches the held point');
	is($lines[61], 'BUILTIN_TEXT=close_all', 'typed text matching a built-in name chooses that built-in');
	is($lines[62], 'BUILTIN_NONE=', 'typed text matching no built-in name compiles as the guide');
	is($lines[63], 'COMPILED_NAME=close_windows', 'a save can report the compiled action name');
	is($lines[64], 'SAVE_CLEAR=none', 'blanking a guide row clears it to do nothing');
}

done_testing();

# tests-for: lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Routes/manager_sound.pm templates/persona/overlay.html.ep public/js/manager/companion_overlay.js public/js/manager/companion_placement_core.js public/js/manager/thejawn_companion.js desktop/jawnos_desktop/placement.py desktop/tests/fixtures/placement_vectors.json
# covers:    the phone overlay's transparent page, its route and reading, the
#            same rig and wardrobe, the placement port, and the page hook that
#            stops the in-page companion while the native window is up

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::Template;

use lib "$FindBin::Bin/lib";
use RepoSource qw(js_source);

my $root = "$FindBin::Bin/..";

my $routes = read_file("$root/lib/JawnOS/Routes/manager_sound.pm");
like($routes, qr{/manager/sound/wake/companion}, 'the overlay page has a route');
like($routes, qr{action_53058}, 'the route reaches its own action');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_sound.pm");
like($controller, qr{sub action_53058}, 'the overlay action exists');
like($controller, qr{sub companion_overlay_reading}, 'the overlay state is one reading');
like($controller, qr{thejawn_companion_status}, 'the reading follows the status setting');
like($controller, qr{guide_character_partial}, 'the reading uses the house character partial');
like($controller, qr{guide_character_frame_inset}, 'the reading carries the visible-frame padding');
like($controller, qr{\?state=1|param\('state'\)}, 'the native window can ask for JSON');
like($controller, qr{version => scalar\(eval \{ &subs::jawn_version\(\) \} // ''\)}, 'the state carries the jawnos version so an update reloads the overlay');
like($controller, qr{cache_control\('no-store, max-age=0'\)}, 'the overlay page and its scripts are never cached by the phone WebView');

my $overlay = read_file("$root/templates/persona/overlay.html.ep");
my $mt = Mojo::Template->new;
my $error = '';
my $ok = eval {
	my $t = $mt->parse($overlay);
	my $code = $t->_wrap($t->_compile->code, {});
	$code =~ s/use Mojo::Base -strict;/use Mojo::Base; no strict;/;
	eval $code;
	die $@ if $@;
	1;
};
$error = $@ unless $ok;
ok($ok, 'the overlay template compiles') or diag($error);
like($overlay, qr{include \$reading->\{'part'\}}, 'the overlay includes the chosen character partial');
like($overlay, qr{data-frame-inset}, 'the overlay page ships the frame padding to the native window');
like($overlay, qr{data-companion-on}, 'the overlay carries the companion switch');
like($overlay, qr{data-status}, 'the overlay carries the life level');
like($overlay, qr{persona_face\.js}, 'the overlay loads the same rig');
like($overlay, qr{companion_overlay\.js}, 'the overlay loads its own mount and placement');
like($overlay, qr{background: transparent}, 'the page is transparent');
like($overlay, qr{filter: none}, 'the filtered SVG shadow is not paid for in the overlay');
like($overlay, qr{jawn_overlay_listening::before}, 'the overlay has the WebUI listening dot');
like($overlay, qr{jawn_overlay_listening::after}, 'the overlay has the WebUI listening ring');
like($overlay, qr{jawn_overlay_hearing::before}, 'hearing turns the overlay dot light blue');
like($overlay, qr!jawn_overlay_hearing::after \{[^}]*#6ecbff!, 'the overlay hearing ring is light blue');
like($overlay, qr{jawn_overlay_failed::after}, 'the overlay has a red failed ring');
like($overlay, qr!body\[data-status="active"\] #jawn_companion_overlay\.jawn_overlay_listening::after!, 'only Active mode animates the overlay ring');
like($overlay, qr!jawn_overlay_listening::after \{[^}]*animation: none!, 'Calm and Idle keep the overlay ring solid');
like($overlay, qr!jawn_overlay_understood::after \{[^}]*#35d461!, 'understanding turns the overlay ring green');
like($overlay, qr{\@keyframes jawn_overlay_dot}, 'the overlay dot carries the WebUI pulse');
unlike($overlay, qr{content: "● Listening"}, 'the overlay has no text listening badge');

my $js = read_file("$root/public/js/manager/companion_overlay.js");
like($js, qr{function thejawnOverlayMount}, 'the overlay mounts the rig');
like($js, qr{function thejawnOverlayLog\s*\(}, 'the overlay defines the movement log helper it calls');
like($js, qr{thejawnOverlayLog\('move escape}, 'an escape move is logged with its cause');
like($js, qr{thejawnOverlayLog\('move home}, 'a return-home move is logged with its cause');
like($js, qr{thejawnOverlayObstacleSummary}, 'the log carries the obstacle counts');
like($js, qr{window\.thejawnOverlayLogLines}, 'the overlay keeps a bounded move log for live debugging');
like($js, qr{surface=webui; hiding the native overlay}, 'a WebUI surface hides the native overlay so only one Jawn shows');
like($js, qr{thejawnFaceMount}, 'the overlay uses the shared face mount');
like($js, qr{thejawnOutfitForDay}, 'the overlay follows the day\'s coat');
like($js, qr{shuffleMinutes}, 'the overlay follows the character shuffle');
like($js, qr{thejawnOverlayChooseSpot}, 'the overlay ports the desktop placement rules');
like($js, qr{function thejawnOverlayAvoid}, 'the overlay steps off an in-app window');
like($js, qr{window\.thejawnOverlayAvoid}, 'the native window can hand it the live layout');
like($js, qr{thejawnOverlayNoteSkip\('steady'\)}, 'a steady desk is logged once, not on every report');
unlike($js, qr{thejawnOverlayLayoutTick|thejawnOverlayVoiceTick},
	'it no longer polls the manager for layout or voice');
unlike($js, qr{thejawnOverlayBlockedSince}, 'a blocked face moves without the old settle delay');
like($js, qr{thejawnOverlayLastMove < 300}, 'the move throttle is short enough to feel immediate');
like($js, qr{metrics\.dragging}, 'the overlay never relocates him while a native drag is in flight');
like(read_file("$root/lib/JawnOS/Routes/manager_sound.pm"), qr{53061.*wake/look}, 'the look route is registered');
like(read_file("$root/lib/JawnOS/Controller/manager_sound.pm"), qr{sub action_53061}, 'the look route has its action');
like(read_file("$root/lib/JawnOS/Controller/manager_sound.pm"), qr/visual_assistant/, 'the look route asks the vision role');
like($js, qr{/manager/sound/wake/companion\?state=1}, 'the overlay follows the Health change');
like($js, qr{state\.version \|\| ''}, 'the overlay reloads when the jawnos version changes, so a new renderer arrives');
like($js, qr{JawnCompanion}, 'the overlay talks to the native window');
like($js, qr{window\.jawnOverlayFallback}, 'the native window can ask for the local recorder');
like($js, qr{JawnRecorder\.available}, 'it only records when the phone grants the microphone');
like($js, qr{window\.jawnRecorderSegment}, 'the recorded clip comes back to the page');
like($js, qr{/manager/dictate\?lang=en&punctuate=1}, 'the clip is transcribed by the Plat transcription role');
like($js, qr{bridge\.heard}, 'the local transcript becomes the same Guide turn as a recognised phrase');
like($js, qr{bridge\.fallback}, 'the ring and Stop label follow the recorder too');
like($js, qr{bridge\.hearing}, 'the native ring follows the WebUI hearing state');
like($js, qr{jawn_overlay_understood}, 'the overlay applies the understood state');
like($js, qr{jawn_overlay_failed}, 'the overlay applies the failed state');
like($js, qr{bridge\.understood}, 'the native ring follows the understood state');
like($js, qr{bridge\.status}, 'the native ring follows the Active/Calm/Idle status');
like($js, qr{bridge\.inset}, 'the overlay page hands the padding to the native clamp');
like($js, qr{metrics\.insetLeft}, 'the native window reports the padding back for spot clamping');
like($js, qr{thejawnOverlayOverPx}, 'overlay spots clamp by the visible figure, not the box');

like(read_file("$root/templates/manager.html.ep"), qr{data-frame-inset}, 'the WebUI companion carries its frame padding');
like($controller, qr{guide_character_transition}, 'the overlay reading carries the character transition');
like($controller, qr{guide_character_relocate_transition}, 'the overlay reading carries the relocation switch');
like($overlay, qr{data-character-transition}, 'the overlay page carries the character transition');
like($overlay, qr{data-relocate-transition}, 'the overlay page carries the relocation switch');
like($js, qr{function thejawnOverlayMoveTo}, 'the overlay moves through the relocation helper');
like($js, qr{bridge\.placeAt}, 'the relocation transition jumps the native window at mid-swap');
like($js, qr{function thejawnOverlayAdoptCharacter}, 'a character change swaps in with the chosen transition');
like($js, qr{function thejawnOverlayApplyTransitionSettings}, 'transition settings reach the live overlay without a reload');
my $companion = js_source('public/js/manager/thejawn_companion.js');
like($companion, qr{function jawnosCompanionOverlay}, 'the page can hand the face to the overlay');
like($companion, qr{data-voice-overlay}, 'the page stops drawing its own face in overlay mode');
like($companion, qr{window\.jawnosCompanionOverlay}, 'the app can find the page hook');
like($companion, qr{thejawnVoiceLayoutReport}, 'the hidden page still reports where the windows are');
like($companion, qr{window\.JawnOverlay\.layout}, 'the page pushes the layout straight to the native window');
like($companion, qr{app: 'keyboard'}, 'the layout report carries the soft keyboard as an obstacle window');
like($companion, qr{visualViewport\.addEventListener\('resize', thejawnVoiceLayoutBroadcast\)}, 'a shrinking visual viewport reports at once');
like($js, qr{thejawnOverlayLayoutObstacles}, 'the overlay reads the keyboard in the same obstacle list');
like($js, qr{addBoxes\(layout\.controls, 4, 'control'\)}, 'the overlay avoids the page hard controls too');
like($js, qr{addBoxes\(layout\.soft, 1, 'text'\)}, 'and steps off soft text when there is room');
like($companion, qr{controls: thejawnVoiceLayoutBoxes\(pageObstacles\.controls\)}, 'the layout report carries the page controls');
like($companion, qr{soft: thejawnVoiceLayoutBoxes\(pageObstacles\.soft\)}, 'and the page text boxes');
like($js, qr{thejawnOverlayDisplacedFrom}, 'the overlay remembers the spot an escape pushed him from');
like($js, qr{thejawnOverlayFirstFreeSpot}, 'the overlay only comes home to a ranked spot, never a grid cell');
like($js, qr{thejawnOverlayLayoutSpots}, 'the page spots report is normalised to the ranked list');
like($js, qr{raw\.manual}, 'the manual number 1 spot outranks the earned areas');
like($companion, qr{thejawnVoiceLayoutBroadcast}, 'window-move listeners feed one broadcaster');
like($companion, qr{requestAnimationFrame}, 'the broadcast reports on the next frame, not a settle delay');
like($companion, qr{pointermove}, 'a drag in flight reports while it moves');
like($companion, qr{MutationObserver}, 'scripted panel moves report without a pointer');
like($companion, qr{window\.jawnosWindowsMoved}, 'page code can subscribe to the window-move broadcast');
unlike($companion, qr{\}, 150\);}, 'the old 150ms poke delay is gone');
like($companion, qr{THEJAWN_GREETINGS}, 'the bubble has a canned greeting pool');
like($companion, qr{function thejawnGreetingPick}, 'the opener is picked locally');
like($companion, qr{thejawnBubbleShowLocal\(thejawnGreetingPick}, 'opening the bubble shows the canned greeting at once');
like($companion, qr{Opening shows a canned greeting at once}, 'opening the bubble fetches nothing');
like($companion, qr{data-kind.{0,8}local}, 'the poll never hides a local canned greeting');
like($companion, qr{function thejawnBubbleArrivedAfterLoad}, 'a bubble waiting at page load does not pop up');
like($companion, qr{function thejawnBubblePollDisposition}, 'the poll chooses show vs hold per line');
like($companion, qr{function thejawnBubbleHoldLine}, 'the at-load waiting line is held for a turn the person starts');
like($companion, qr{delayed until the person next initiates a turn}, 'the baseline line is not spoken unasked');
like($companion, qr{function thejawnBubbleShowAgain}, 'reopening the bubble brings the last exchange back');
like($companion, qr{THEJAWN_BUBBLE_LAST_KEY}, 'the last exchange is kept across a page reload');
like($companion, qr{thejawnBubbleLastReplyText}, 'his last reply is kept beside the thread');
like($companion, qr{if \(thejawnBubbleShowAgain\(true\)\)}, 'a tap reopens the conversation before a fresh greeting');
like($companion, qr{function thejawnBubbleShowLastLine}, 'a tap shows the last thing the Guide said');
like($companion, qr{sticky: opened by tapping him}, 'a tap-opened bubble does not time out');
like($companion, qr{ShowLocal\(thejawnGreetingPick\(thejawnCompanionPersonaState\(\)\), true, true\)}, 'the tapped greeting is sticky');
like($companion, qr{Engaged chat is sticky}, 'an engaged chat never idle-times-out');
like(read_file("$root/templates/manager.html.ep"), qr/min\(320px, calc\(100vw - 16px\)\)/, 'the WebUI bubble is wider');
like(read_file("$root/templates/manager.html.ep"), qr/\.thejawn_bubble_row \{[^}]*display: flex/, 'the WebUI Ask button sits beside the entry');
like(read_file("$root/templates/manager.html.ep"), qr/class="thejawn_bubble_up"/, 'the WebUI bubble carries a thumbs up');
like(read_file("$root/templates/manager.html.ep"), qr/class="thejawn_bubble_down"/, 'and a thumbs down');
like($companion, qr/\.thejawn_bubble_up.*thejawnBubbleAck\('accept'\)/s, 'thumbs up accepts like More like this');
like($companion, qr/\.thejawn_bubble_down.*thejawnBubbleAck\('dismiss'\)/s, 'thumbs down dismisses like Less often');
like(read_file("$root/templates/manager.html.ep"), qr/thejawn_bubble_prev/, 'the WebUI bubble shows the exchange before the last');
like($companion, qr/function thejawnBubblePairs/, 'exchanges pair up for the previous-pair rows');
like($companion, qr{function thejawnBubbleTapLine}, 'the last line wins only when newer than the last exchange');
like($companion, qr{thejawnBubbleRememberLine\(r\.bubble\)}, 'every polled line is remembered for the next tap');

# --- the pure placement port, driven in node like t/777 --------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $overlay_check = <<'JS';
var fs = require('fs'), vm = require('vm');
var file = process.argv[2];
var sandbox = {
	document: { readyState: 'loading', body: null, addEventListener: function () {}, querySelector: function () { return null; } }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	if (process.argv[3]) { vm.runInContext(fs.readFileSync(process.argv[3], 'utf8'), sandbox, { filename: process.argv[3] }); }
	vm.runInContext(fs.readFileSync(file, 'utf8'), sandbox, { filename: file });
} catch (e) {
	console.log('the overlay did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
var vw = 390, vh = 844, w = 56, h = 67;
var home = { left: 320, top: 700, count: 999 };
var second = { left: 0, top: 700, count: 2 };
var cur = { left: 0, top: 700 };
var pick = sandbox.thejawnOverlayChooseSpot(cur, [home], [], vw, vh, w, h, null);
check(pick && pick.left === 320 && pick.top === 700 && pick.source === 'spot' && pick.free === true,
	'a clear #1 spot on the right is home: ' + JSON.stringify(pick));
var softText = { left: 0, top: 0, right: 390, bottom: 844, kind: 'text', weight: 1 };
pick = sandbox.thejawnOverlayChooseSpot(cur, [home], [softText], vw, vh, w, h, null);
check(pick && pick.left === 320 && pick.top === 700 && pick.source === 'spot' && pick.soft === true && pick.free === false,
	'a #1 spot over text is a soft home, not covered, when no hard-clear cell exists: ' + JSON.stringify(pick));
var partialSoft = { left: 300, top: 680, right: 390, bottom: 844, kind: 'text', weight: 1 };
var homePick = sandbox.thejawnOverlayFirstFreeSpot([home], [partialSoft], vw, vh, w, h, null);
check(homePick && homePick.left === 320 && homePick.top === 700,
	'return-home takes a soft-covered #1 over the escape cell: ' + JSON.stringify(homePick));
var control = { left: 300, top: 680, right: 390, bottom: 844, kind: 'control', weight: 4 };
pick = sandbox.thejawnOverlayChooseSpot(cur, [home, second], [control], vw, vh, w, h, null);
check(pick && pick.left === 0 && pick.top === 700 && pick.source === 'spot',
	'a control-covered #1 falls to the clear #2 spot: ' + JSON.stringify(pick));
pick = sandbox.thejawnOverlayChooseSpot(cur, [home], [control], vw, vh, w, h, null);
var pickBox = { left: pick.left, top: pick.top, right: pick.left + w, bottom: pick.top + h };
check(pick && pick.source !== 'spot'
	&& !(pickBox.left < control.right && pickBox.right > control.left && pickBox.top < control.bottom && pickBox.bottom > control.top),
	'with #1 covered and no #2, the escape cell clears the control: ' + JSON.stringify(pick));
/* the native manual spot (dragged on the phone) ranks by recency against
   the page #1: newest choice first, the other second */
var ranked = sandbox.thejawnOverlayLayoutSpots(
	{ spots: { manual: { left: 0, top: 700 }, areas: [{ left: 10, top: 10, count: 1 }], at: 1000 } },
	vw, vh, w, h, null, { left: 320, top: 700, at: 2000 });
check(ranked[0].left === 320 && ranked[1].left === 0,
	'a newer native manual spot outranks the page #1: ' + JSON.stringify(ranked));
ranked = sandbox.thejawnOverlayLayoutSpots(
	{ spots: { manual: { left: 0, top: 700 }, areas: [], at: 3000 } },
	vw, vh, w, h, null, { left: 320, top: 700, at: 2000 });
check(ranked[0].left === 0 && ranked[1].left === 320,
	'an older native manual spot ranks below a newer page #1: ' + JSON.stringify(ranked));
/* Avoid holds the native manual spot while it is clear (soft text aside)
   and escapes it only under a hard cover */
var moves = [];
sandbox.JawnCompanion = {
	metrics: function () { return JSON.stringify({ x: 320, y: 700, width: w, height: h,
		screenWidth: vw, screenHeight: vh, originX: 0, originY: 0, dragging: false,
		manualUntilMs: Date.now() + 100000, manualAtMs: 2000, manualX: 320, manualY: 700 }); },
	moveTo: function (x, y) { moves.push([x, y]); }
};
var manualLayout = { screen: { w: vw, h: vh },
	spots: { manual: { left: 0, top: 700 }, areas: [], at: 1000 },
	soft: [{ left: 300, top: 680, right: 390, bottom: 844 }], controls: [], windows: [] };
sandbox.thejawnOverlayAvoid(manualLayout);
check(moves.length === 0, 'standing on the native manual spot holds it over soft text: ' + JSON.stringify(moves));
var coveredLayout = JSON.parse(JSON.stringify(manualLayout));
coveredLayout.soft = [];
coveredLayout.controls = [{ left: 300, top: 680, right: 390, bottom: 844 }];
sandbox.thejawnOverlayAvoid(coveredLayout);
check(moves.length === 1, 'a control over the native manual spot still forces an escape: ' + JSON.stringify(moves));
	/* --- shared placement vectors: the same JSON the Python port runs --- */
	if (process.argv[4]) {
		var vectorsDoc = JSON.parse(fs.readFileSync(process.argv[4], 'utf8'));
		var vectors = vectorsDoc.vectors || vectorsDoc;
		function vmMatch(actual, expected, path, fails) {
			if (expected && typeof expected === 'object' && !Array.isArray(expected)) {
				if (!actual || typeof actual !== 'object') { fails.push(path + ': expected object'); return; }
				for (var vk in expected) { vmMatch(actual[vk], expected[vk], path + '.' + vk, fails); }
			} else if (Array.isArray(expected)) {
				if (!Array.isArray(actual) || actual.length !== expected.length) { fails.push(path + ': expected array len ' + expected.length); return; }
				for (var vai = 0; vai < expected.length; vai++) { vmMatch(actual[vai], expected[vai], path + '[' + vai + ']', fails); }
			} else {
				var vok = actual === expected;
				if (!vok && typeof expected === 'number' && typeof actual === 'number') { vok = Math.abs(actual - expected) < 1e-9; }
				if (!vok) { fails.push(path + ': expected ' + JSON.stringify(expected) + ' got ' + JSON.stringify(actual)); }
			}
		}
		var vecRan = 0;
		for (var vi = 0; vi < vectors.length; vi++) {
			var vv = vectors[vi];
			var vfn = sandbox.CompanionPlacement && sandbox.CompanionPlacement[vv.fn];
			if (typeof vfn !== 'function') { bad.push('vector ' + vv.fn + ': no such core function'); continue; }
			var vgot;
			try { vgot = vfn.apply(null, vv.args || []); }
			catch (ve) { bad.push('vector ' + (vv.name || vv.fn) + ' threw: ' + ve.message); continue; }
			var vfails = [];
			vmMatch(vgot, vv.expect, vv.fn, vfails);
			if (vfails.length) { bad.push('vector ' + (vv.name || vv.fn) + ': ' + vfails.join(' | ')); }
			vecRan++;
		}
		check(vecRan >= 15, 'the shared placement vectors ran against the JS core (' + vecRan + '/' + vectors.length + ')');
	}
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $overlay_check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/companion_overlay.js" "$root/public/js/manager/companion_placement_core.js" "$root/desktop/tests/fixtures/placement_vectors.json" 2>&1`;
	is($? >> 8, 0, 'the overlay placement port keeps a soft #1 home and escapes controls to #2')
		or diag($out);
}
else {
	diag('node is not installed; the overlay placement checks are skipped');
}

done_testing();

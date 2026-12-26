# tests-for: public/js/manager/thejawn_companion.js templates/manager.html.ep public/js/chunks/assistant/01_conversation.js public/js/manager/help/01_music_speech.js perl/help/topics_apps.pl
# covers:    Slice 10 of the personality roadmap: the speech bubble knows
#             the glass edge (nudged sideways, flipped below near the top),
#             the bubble is ready for input (focused on click-to-show,
#             Enter asks the Guide in place — the panel stays closed and only
#             the latest question and answer are kept — an open icon still
#             opens the full chat), the tired greeting opener is plain, a
#             double-click arms the wake listener, and voice retrieval
#             waits out a breath — a 1.7s recorder hangover plus a
#             continuation merge several holds deep.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

my $root = JawnOSTest::root();
my $companion = js_source('public/js/manager/thejawn_companion.js');
my $manager_ep = read_file("$root/templates/manager.html.ep");
my $converse = read_file("$root/public/js/chunks/assistant/01_conversation.js");
my $recorder = read_file("$root/public/js/manager/help/01_music_speech.js");
my $topic = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- shape
like($recorder, qr/thejawnQuietLimitMs\(provisional\)/, 'the conversation hangover waits out a breath, variably (slice 11)');
like($recorder, qr/^function thejawnSpeechIncomplete\s*\(/m, 'the continuation judge lives with the speech engine');
like($converse, qr/held_words/, 'a held segment is kept on the panel');
like($converse, qr/removeData\('held_words'\)/, 'ending a conversation drops the held words');
unlike($companion, qr/Here, quietly/, 'the quietly opener is gone');
like($companion, qr/function thejawnBubblePlacement\s*\(/, 'the placement helper exists');
like($companion, qr/function thejawnBubblePlace\s*\(/, 'the bubble is placed on show');
like($companion, qr/function thejawnCompanionSettleBubble\s*\(/, 'the bubble is re-placed after a step settles');
like($companion, qr/thejawnCompanionSettleBubble\(el\)/, 'every transitioned step re-places it');
like($companion, qr/thejawn_bubble_below/, 'the bubble knows the below flip');
like($companion, qr/function thejawnCompanionConverse\s*\(/, 'the double-click converse path exists');
like($companion, qr/assistantConversationOn\(panel\)/, 'double-click starts the conversation');
like($companion, qr/assistantConversationListen\(panel\)/, 'and opens the mic at once');
like($companion, qr/function thejawnBubbleSend\s*\(/, 'the bubble input sends in place');
like($companion, qr{url:\s*'/manager/help/act'}, 'the bubble runs the Guide action turn');
unlike($companion, qr{url:\s*'/manager/help/ask'}, 'the bubble no longer stops at the prose answer');
unlike($companion, qr/assistantAsk\(panel\)/, 'the bubble no longer sends through the associate panel');
like($companion, qr/function thejawnBubbleOpen\s*\(/, 'the open icon path exists');
like($converse, qr/function assistantOpenThread\s*\(/, 'the associate opens one conversation from an in-memory thread');
like($companion, qr/function thejawnBubbleHandoff\s*\(/, 'the bubble has a handoff into the Guide');
like($companion, qr/assistantOpenThread\('thejawn_bubble'/, 'the open icon hands the bubble thread to the same Guide conversation');
like($companion, qr/panel\.data\('staged', thejawnBubbleStore\['staged'\]\)/, 'the expansion carries a staged write across');
like($companion, qr/return assistantOpen\(\)/, 'the opener returns the panel the handoff seeds');
unlike($companion, qr/thejawn_bubble_talk/, 'Tell me more is gone');
like($manager_ep, qr/thejawn_bubble_input/, 'the bubble carries its input');
like($manager_ep, qr/thejawn_bubble_chat/, 'the bubble carries the in-place chat');
like($manager_ep, qr/thejawn_bubble_you/, 'the chat carries the person line');
like($manager_ep, qr/thejawn_bubble_reply/, 'and the reply line');
like($manager_ep, qr/thejawn_bubble_open/, 'the bubble carries the open icon');
like($manager_ep, qr/thejawn_bubble_top/, 'the open and close controls ride at the top');
like($manager_ep, qr/width:\s*min\(320px/, 'the bubble is wider');
like($manager_ep, qr/\.thejawn_bubble_input\s*\{[^}]*flex:\s*1 1 auto/, 'the input flexes beside the Ask button');
like($manager_ep, qr/\.thejawn_bubble_row\s*\{[^}]*display:\s*flex/, 'Ask sits in the input row');
like($manager_ep, qr/thejawn_bubble_below/, 'the shell styles the below flip');
like($manager_ep, qr/thejawn_bubble_right/, 'the shell styles the right side');
like($manager_ep, qr/thejawn_bubble_left/, 'the shell styles the left side');
like($manager_ep, qr/--thejawn-arrow-x/, 'the tail follows the face when the bubble is nudged');
like($companion, qr/--thejawn-arrow-y/, 'the side tail follows the face vertically');
unlike($manager_ep, qr/hint="[^"]*double-click to talk/, 'no hover hint teaches the double-click');
like($manager_ep, qr/aria-label="[^"]*"/, 'the companion is still named to assistive tech');
like($topic, qr/double-click him to start listening/, 'the topic teaches double-click listening');
like($topic, qr/Open the Guide chat/, 'the topic claims the open icon');

# ------------------------------------------------------------- pure helpers
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
function sandboxWith() {
	var s = {
		document: {},
		$: function () {
			return {
				on: function () { return this; },
				attr: function () { return ''; },
				length: 0,
				find: function () { return this; },
				trim: function (t) { return String(t == null ? '' : t).replace(/^\s+|\s+$/g, ''); }
			};
		}
	};
	s.window = s;
	vm.createContext(s);
	return s;
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }

/* bubble placement against the glass */
var comp = sandboxWith();
try { vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), comp); }
catch (e) { console.log('companion did not evaluate: ' + e.message); process.exit(1); }
function place(face, vw, vh, bw, bh, controls, windows) { return comp.thejawnBubblePlacement(face, vw, vh, bw, bh, controls, windows); }
function inGlass(p, face, vw, vh, bw, bh) {
	var l = face.left + p.left, t = face.top + p.top;
	return l >= 7 && t >= 7 && l + bw <= vw - 7 && t + bh <= vh - 7;
}
var mid = place({ left: 400, top: 300, w: 72, h: 86 }, 1000, 700, 230, 110);
check(mid.left === 84 && mid.below === false && mid.side === 'right', 'a centred bubble sits beside him: ' + JSON.stringify(mid));
check(inGlass(mid, { left: 400, top: 300 }, 1000, 700, 230, 110), 'the beside bubble is on the glass');
var leftEdge = place({ left: 0, top: 300, w: 72, h: 86 }, 1000, 700, 230, 110);
check(leftEdge.left === 84 && leftEdge.side === 'right', 'at the left edge the bubble still sits beside him: ' + JSON.stringify(leftEdge));
var narrow = place({ left: 0, top: 300, w: 72, h: 86 }, 200, 700, 230, 110);
check(narrow.left === 8 && narrow.side === 'above', 'in a narrow glass the bubble clamps to the margin: ' + JSON.stringify(narrow));
var rightEdge = place({ left: 928, top: 300, w: 72, h: 86 }, 1000, 700, 230, 110);
check(rightEdge.left === -242 && rightEdge.side === 'left', 'at the right edge the bubble sits beside him on the left: ' + JSON.stringify(rightEdge));
check(inGlass(rightEdge, { left: 928, top: 300 }, 1000, 700, 230, 110), 'the left-side bubble still ends on the glass');
var topEdge = place({ left: 100, top: 20, w: 72, h: 86 }, 300, 700, 230, 110);
check(topEdge.below === true && topEdge.side === 'below', 'with no room beside or above the bubble flips below');
var beside = place({ left: 400, top: 57, w: 72, h: 86 }, 1000, 200, 230, 110);
check(beside.side === 'right' && beside.left === 84, 'a short glass puts the bubble beside him: ' + JSON.stringify(beside));
var aboveBox = { left: 300, top: 150, right: 650, bottom: 300 };
var avoidAbove = place({ left: 400, top: 300, w: 72, h: 86 }, 1000, 700, 230, 110, [aboveBox]);
check(avoidAbove.side === 'below', 'a clickable above sends the bubble below: ' + JSON.stringify(avoidAbove));
var rightBox = { left: 480, top: 250, right: 720, bottom: 400 };
var avoidRight = place({ left: 400, top: 300, w: 72, h: 86 }, 1000, 700, 230, 110, [rightBox]);
check(avoidRight.side === 'left', 'a clickable on the right sends the bubble to the left: ' + JSON.stringify(avoidRight));
var junk = place({ left: 'x', top: null }, NaN, undefined, 'y', null);
check(isFinite(junk.left) && typeof junk.below === 'boolean' && typeof junk.side === 'string', 'junk geometry still places finitely');
check(isFinite(mid.arrowX) && isFinite(mid.arrowY), 'the tail offsets are finite');

/* the greeting opener is plain for tired and early hours */
var greet = comp.thejawnGreetingLine({ name: 'Jawn', agenda: ['Reading the week.'], hour: 3, daySeed: 0, mood: 'tired' });
check(greet.indexOf('Hey.') === 0, 'a tired 3am greeting opens conversationally: ' + greet);
check(greet.indexOf('Jawn here') < 0, 'the greeting never introduces what he is');
check(greet.indexOf('quietly') < 0, 'and never says quietly');

	/* the continuation judge (it lives with the speech engine now) */
	var conv = sandboxWith();
	try { vm.runInContext(fs.readFileSync(process.argv[3], 'utf8'), conv); }
	catch (e) { console.log('speech engine did not evaluate: ' + e.message); process.exit(1); }
var inc = conv.thejawnSpeechIncomplete;
check(typeof inc === 'function', 'the incomplete judge loaded');
check(inc('turn on the lights and') === true, 'a trailing conjunction waits');
check(inc('play some music,') === true, 'a trailing comma waits');
check(inc('i want to') === true, 'a dangling to waits');
check(inc('remind me about the thing with') === true, 'a dangling with waits');
check(inc('turn it on') === false, 'a complete imperative does not wait');
check(inc('what time is it') === false, 'a plain question does not wait');
check(inc('pause the music.') === false, 'a finished sentence does not wait');
check(inc('') === false, 'empty does not wait');
check(inc('yes') === false, 'a short answer does not wait');

if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/thejawn_companion.js" "$root/public/js/manager/help/01_music_speech.js" 2>&1`;
	is($? >> 8, 0, 'placement, plain greeting and the continuation judge are correct')
		or diag($out);
	for my $file (qw(public/js/manager/thejawn_companion.js public/js/chunks/assistant/01_conversation.js public/js/manager/help/01_music_speech.js)) {
		my $syn_out = `$node --check "$root/$file" 2>&1`;
		is($? >> 8, 0, 'node --check parses ' . $file) or diag($syn_out);
	}
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/function thejawnBubblePlacement\s*\(/, 'the module declares the placement helper');
	like($converse, qr/function thejawnSpeechIncomplete\s*\(/, 'the module declares the continuation judge');
}

done_testing();

# tests-for: public/js/manager/thejawn_companion.js public/js/chunks/assistant/01_conversation.js perl/help/topics_apps.pl
# covers:    Slice 12 of the personality roadmap: a noticed thing may
#             interrupt like a person — the companion poll tightens to five
#             seconds while a conversation is active, a notice bubble is
#             spoken once in a gap (never over the person's words, held
#             mid-utterance and flushed at the turn boundary before the
#             answer), and initiative lines are not re-spoken by screens.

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
my $converse  = read_file("$root/public/js/chunks/assistant/01_conversation.js");
my $topic     = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- shape
like($companion, qr/^function thejawnBubblePollDelay\s*\(/m, 'the poll delay is a top-level pure helper');
like($companion, qr/setTimeout\(thejawnBubblePollLoop/, 'the poll loops on a chained timeout, not a fixed interval');
unlike($companion, qr/setInterval\(thejawnBubblePoll, 60000\)/, 'the fixed minute poll is gone');
like($companion, qr/function thejawnBubbleMaybeSpeak\s*\(/, 'the notice speech gate exists');
like($companion, qr/kind === 'rest' \|\| kind === 'agenda'/, 'initiative kinds join the gap speech when the tick yields (slice 13)');
like($companion, qr/thejawnBubbleTalkingClip/, 'speech waits while a clip records');
like($companion, qr/thejawnBubbleHold\(notice\)/, 'a mid-utterance notice is held pending');
like($companion, qr/function thejawnBubbleFlushPending\s*\(/, 'the pending flush exists');
like($companion, qr/assistantSpeak\(text\)/, 'the interjection uses the associate voice path');
like($converse, qr/thejawnBubbleFlushPending\(\)/, 'the flush runs at the turn boundary');
like($converse, qr/assistantGuideStep\(panel, 0, null\)/, 'and the answer still follows');
like($topic, qr/spoken in a gap/, 'the topic explains gap-only interjection');

# ------------------------------------------------------------- pure helpers
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {
	document: {},
	$: function () { return { on: function () { return this; }, attr: function () { return ''; }, length: 0, find: function () { return this; } }; }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
} catch (e) {
	console.log('the module did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function eq(got, want, msg) { check(got === want, msg + ': got ' + JSON.stringify(got)); }
eq(typeof sandbox.thejawnBubblePollDelay, 'function', 'the poll delay helper loaded');
eq(sandbox.thejawnBubblePollDelay(false, false), 60000, 'idle polls every minute');
eq(sandbox.thejawnBubblePollDelay(true, false), 5000, 'a live conversation polls every five seconds');
eq(sandbox.thejawnBubblePollDelay(false, true), 5000, 'a visible bubble polls every five seconds');
eq(sandbox.thejawnBubblePollDelay(true, true), 5000, 'both stay at five seconds');
eq(sandbox.thejawnBubblePollDelay(undefined, undefined), 60000, 'unknown state polls lazily');
eq(typeof sandbox.thejawnBubbleArrivedAfterLoad, 'function', 'the at-load bubble baseline helper loaded');
eq(sandbox.thejawnBubbleArrivedAfterLoad({id: 'old'}), false, 'a bubble already waiting at load does not show');
eq(sandbox.thejawnBubbleArrivedAfterLoad({id: 'old'}), false, 'the same waiting bubble stays down on later polls');
eq(sandbox.thejawnBubbleArrivedAfterLoad({id: 'new'}), true, 'a bubble arriving after load shows');
eq(sandbox.thejawnBubbleArrivedAfterLoad(null), false, 'a poll with no bubble does not show');
eq(sandbox.thejawnBubbleArrivedAfterLoad({id: 'new'}), true, 'the arrived bubble still counts after an empty poll');
eq(typeof sandbox.thejawnBubblePollDisposition, 'function', 'the poll disposition helper loaded');
eq(sandbox.thejawnBubblePollDisposition({id: 'old'}, false), 'hold', 'the at-load waiting line is held, not spoken unasked');
sandbox.thejawnBubbleHoldLine({id: 'old', kind: 'notice', text: 'waiting', ts: 1});
eq(sandbox.thejawnPendingNotice && sandbox.thejawnPendingNotice.id, 'old', 'the held line waits for the next turn boundary');
eq(sandbox.thejawnBubbleSpokenId, '', 'holding a line does not speak it');
sandbox.thejawnBubbleRememberLine({id: 'old', kind: 'agenda', text: 'waiting line', ts: 100});
eq(sandbox.thejawnBubbleTapLine(), true, 'a tap shows the last Guide line when nothing is newer');
sandbox.thejawnBubbleLastExchangeAt = 200;
eq(sandbox.thejawnBubbleTapLine(), false, 'a newer bubble exchange wins over an older line');
sandbox.thejawnBubbleLastExchangeAt = 0;
sandbox.thejawnBubbleLastLineText = '';
eq(sandbox.thejawnBubbleTapLine(), false, 'nothing said yet: the tap falls back to a greeting');
eq(typeof sandbox.thejawnBubblePairs, 'function', 'the exchange-pairs helper loaded');
sandbox.thejawnBubbleThread = [
	{role: 'user', content: 'q1'}, {role: 'assistant', content: 'a1'},
	{role: 'tool', content: 'obs'},
	{role: 'user', content: 'q2'}, {role: 'assistant', content: '{"x":1}'},
	{role: 'assistant', content: 'a2'}
];
var pairs = sandbox.thejawnBubblePairs();
eq(pairs.length, 2, 'two exchanges pair up');
eq(pairs[0].you, 'q1', 'the earlier pair keeps its question');
eq(pairs[0].reply, 'a1', 'the earlier pair keeps its answer');
eq(pairs[1].you, 'q2', 'the last pair is the newest question');
eq(pairs[1].reply, 'a2', 'a JSON action line is not shown as the answer');
eq(sandbox.thejawnBubblePollDisposition({id: 'new'}, false), 'show', 'a line arriving after load is spoken and shown');
eq(sandbox.thejawnBubblePollDisposition({id: 'new'}, true), '', 'an open chat takes no polled line');
eq(sandbox.thejawnBubblePollDisposition(null, false), '', 'no line, no disposition');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	my ($cf, $compfile) = tempfile(SUFFIX => '.js', UNLINK => 1); print $cf $companion; close $cf;
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$compfile" 2>&1`;
	is($? >> 8, 0, 'the poll cadence follows the conversation') or diag($out);
	my $syn_out = `$node --check "$root/public/js/manager/thejawn_companion.js" 2>&1`;
	is($? >> 8, 0, 'node --check parses the companion') or diag($syn_out);
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/function thejawnBubblePollDelay\s*\(/, 'the module declares the poll delay helper');
}

done_testing();

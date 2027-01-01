#!/usr/bin/perl
# tests-for: public/js/manager/help.js public/js/manager/help/01_music_speech.js
# covers:    The Android assistant launch extras (jawn_assistant_listen /
#            jawn_assistant_ask) open the Guide through helpOpenAndAsk: the
#            extras object or JSON string is read safely once, the coding mode
#            is cleared, the Guide window opens, and the existing chat ingest
#            (text) or empty-box ask (the mic path) runs. The existing
#            sms/dial launch extras still pass through untouched.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
my $help_js = read_file("$root/public/js/manager/help.js");
my $part = read_file("$root/public/js/manager/help/01_music_speech.js");

like($help_js, qr/01_music_speech\.js/, 'the help index names the music/speech part');
like($part, qr/function helpOpenAndAsk\(extras\)/, 'the part grows helpOpenAndAsk');
like($part, qr/function helpLaunchExtrasParse\(extras\)/, 'and a safe extras parser');
like($part, qr/jawn_assistant_listen/, 'the listen launch extra is read');
like($part, qr/jawn_assistant_ask/, 'the ask launch extra is read');
like($part, qr/jawnos_help_coding = false;/, 'the coding mode is cleared before asking');
like($part, qr/helpOpener\(\);/, 'the Guide window is opened');
like($part, qr/helpChatIngest\(wants\.text\)/, 'text runs the existing chat ingest');
like($part, qr/helpAsk\(win\);/, 'an empty question runs the existing ask (mic) path');
like($part, qr/__jawnHelpLaunchWrapped/, 'the launch-extras door is wrapped once');

my $node = (grep { -x $_ } map { "$_/node" } split /:/, ($ENV{PATH} || ''))[0];
SKIP: {
	skip 'node is needed to exercise helpOpenAndAsk', 12 unless $node;
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	binmode($fh, ':utf8');
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/var jawnos_help_open_ask_taken = '';[\s\S]*?\/\/ ---- speech in/);
if (!m) { console.log('FAIL launch extras block missing'); process.exit(1); }
let bad = 0;
function check(ok, name) { if (!ok) { bad++; console.log('FAIL ' + name); } }

let qVal = '';
let placeholder = '';
let checked = true;
let openerCalls = 0;
let ingestCalls = [];
let askCalls = [];
let baseCalls = [];

const qNode = {
	length: 1,
	val: function (v) { if (arguments.length) { qVal = v; } return qVal; },
	attr: function (k, v) { if (arguments.length > 1) { placeholder = v; } return placeholder; },
	prop: function () { return this; }
};
const codingNode = {
	length: 1,
	prop: function (k, v) { if (arguments.length > 1) { checked = v; } return checked; },
	attr: function () { return this; },
	val: function () { return ''; }
};
const emptyNode = { length: 0, val: function () {}, attr: function () {}, prop: function () {} };
const win = {
	length: 1,
	find: function (sel) {
		if (sel === '#help_coding') { return codingNode; }
		if (sel === '.help_question') { return qNode; }
		return emptyNode;
	}
};
const initialWin = win;

global.window = {
	__jawnLaunchExtras: function (extras) { baseCalls.push(extras); return 'base'; }
};
global.setTimeout = function (fn) { fn(); return 0; };
global.setInterval = function () { return 1; };
global.clearInterval = function () {};
global.$ = function () { return { first: function () { return initialWin; } }; };
$.trim = function (s) { return String(s).replace(/^\s+|\s+$/g, ''); };
$.isArray = Array.isArray;
global.jawnos_help_coding = true;
global.helpOpener = function () { openerCalls++; };
global.helpWindowFor = function () { return win; };
global.helpShowChat = function () {};
global.helpChatIngest = function (text) { ingestCalls.push(text); };
global.helpAsk = function (w) { askCalls.push(w); };

eval(m[0]);

check(typeof helpOpenAndAsk === 'function', 'helpOpenAndAsk exists');
check(typeof helpLaunchExtrasParse === 'function', 'the parser exists');

// 1. listen: clears coding, opens the Guide, runs the empty-box ask (mic path)
let r = helpOpenAndAsk({ jawn_assistant_listen: 1 });
check(r === true, 'the listen extra is accepted');
check(jawnos_help_coding === false, 'coding mode is cleared');
check(checked === false, 'the coding checkbox is unchecked');
check(placeholder === 'Ask the guide…', 'the composer placeholder is the guide one');
check(openerCalls === 1, 'the Guide window is opened');
check(askCalls.length === 1, 'an empty-box ask runs the mic path');
check(ingestCalls.length === 0, 'no text ingest for listen');
check(qVal === '', 'the ask box is cleared');

// 2. the same extras are handled once
r = helpOpenAndAsk({ jawn_assistant_listen: 1 });
check(r === false, 'a repeated extras payload is ignored');
check(openerCalls === 1 && askCalls.length === 1, 'nothing ran twice');

// 3. a JSON string with a question runs the existing chat ingest
jawnos_help_coding = true;
r = helpOpenAndAsk('{"jawn_assistant_ask":"what time is it"}');
check(r === true, 'a JSON extras string is read');
check(jawnos_help_coding === false, 'coding mode is cleared for the ask');
check(ingestCalls.length === 1 && ingestCalls[0] === 'what time is it', 'the question is ingested');
check(qVal === 'what time is it', 'the composer shows the question');
check(askCalls.length === 1, 'the empty-box ask was not used for a question');

// 4. sms/dial extras and bad JSON are not assistant triggers
r = helpOpenAndAsk({ sms_number: '555', sms_body: 'hi' });
check(r === false, 'sms extras are left to the existing handler');
check(openerCalls === 2, 'the second Guide open was from the question, not sms');
r = helpOpenAndAsk('{not json');
check(r === false, 'malformed JSON is refused safely');
r = helpOpenAndAsk('{"jawn_assistant_ask":true,"jawn_assistant_text":"  open notes  "}');
check(r === true && ingestCalls[1] === 'open notes', 'the text extra is trimmed and ingested');

// 5. wrapped window.__jawnLaunchExtras passes every payload to the base handler
check(typeof window.__jawnLaunchExtras === 'function', 'the launch door is installed');
r = window.__jawnLaunchExtras({ jawn_assistant_listen: true, sms_number: '555' });
check(r === 'base', 'the wrapped door returns the base result');
check(baseCalls.length === 1 && baseCalls[0].sms_number === '555', 'the base handler still gets every payload');
check(askCalls.length === 2, 'the assistant extra opened the Guide once more');
window.__jawnLaunchExtras({ jawn_assistant_listen: true, sms_number: '555' });
check(baseCalls.length === 2, 'the base handler still runs on a repeat');
check(askCalls.length === 2, 'the same assistant extras are not handled twice');
check(helpLaunchExtrasInstall() === true, 'installing again is a no-op');
check(window.__jawnLaunchExtras.__jawnHelpLaunchWrapped === true, 'the door is wrapped exactly once');

console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/manager/help/01_music_speech.js 2>&1`;
	is($? >> 8, 0, 'helpOpenAndAsk opens the Guide, clears coding and runs ask/ingest');
	diag($out) if $? >> 8;
}

done_testing();

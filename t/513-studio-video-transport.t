# tests-for: public/js/manager/studio/01_transport.js
# covers:    The transport driving the Studio video preview: a play seeks the
#            picture to the transport position before resuming it, a seek
#            moves it, a stop freezes it without stopping the preview, an
#            invalid position skips the seek silently, and a silent bounce
#            recording (or no running preview) is never driven. The clock
#            start hook is the play/resume/seek entry point Studio funnels
#            through; an engine-drift re-anchor drives nothing.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempfile);
use JSON::PP qw(decode_json);

my $root = $FindBin::Bin;
$root =~ s{/t$}{};
my $path = "$root/public/js/manager/studio/01_transport.js";

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

my $HARNESS = <<'JS';
var fs = require('fs');
var vm = require('vm');
var target = process.argv[2];

var calls = [];
var engineTransportStarts = [];

var sandbox = {
  console: console,
  document: {},
  setTimeout: setTimeout,
  clearTimeout: clearTimeout,
  setInterval: setInterval,
  clearInterval: clearInterval,
  isFinite: isFinite,
  isNaN: isNaN,
  parseInt: parseInt,
  parseFloat: parseFloat,
  Number: Number,
  String: String,
  Object: Object,
  Math: Math,
  Date: Date,
  JSON: JSON,
  $: function () { return { on: function () {}, val: function () { return undefined; } }; },
  mixer: { time: { position: 12, duration: 100, loop: 'off', status: 'play', bpm: 120, sig: '4/4', metronome: 'no', punch_in: null } },
  studioAudio: { ctx: null, sources: [], playSeg: null, schedSeg: null, clickSeg: null, clickKey: null },
  studioContext: function () { return { currentTime: 50 }; },
  studioLoopRegion: function () { return null; },
  studioVideoEngineRunning: true,
  studioVideoEngineSilentRecording: false,
  studioVideoEngineSeek: function (seconds) { calls.push(['seek', seconds]); return true; },
  studioVideoEnginePause: function (on) { calls.push(['pause', on]); return true; }
};
sandbox.window = sandbox;
sandbox.$.each = function () {};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(target, 'utf8'), sandbox, { filename: target });

// The clock's own neighbours, replaced so a hook check hears only the video
// drive and the segment it anchors.
sandbox.studioEngineTransportStart = function (pos) { engineTransportStarts.push(pos); };
sandbox.studioScheduleTick = function () {};

var checks = [];
function check(name, fn) {
  try { checks.push({ name: name, ok: !!fn() }); }
  catch (e) { checks.push({ name: name, ok: false, detail: String(e && e.stack || e) }); }
}
function eq(a, b) { return JSON.stringify(a) === JSON.stringify(b); }
function reset() { calls.length = 0; engineTransportStarts.length = 0; }

check('a play seeks to the position before resuming', function () {
  reset();
  var sent = sandbox.studioVideoTransportPlay(5);
  return sent === true && eq(calls, [['seek', 5], ['pause', false]]);
});
check('a play with no position uses the transport playhead', function () {
  reset();
  sandbox.mixer['time']['position'] = 12;
  sandbox.studioVideoTransportPlay();
  return eq(calls, [['seek', 12], ['pause', false]]);
});
check('an invalid position skips the seek silently but still resumes', function () {
  reset();
  sandbox.studioVideoTransportPlay('bogus');
  return eq(calls, [['pause', false]]);
});
check('a transport seek moves the picture', function () {
  reset();
  return sandbox.studioVideoTransportSeek(3) === true && eq(calls, [['seek', 3]]);
});
check('an invalid seek drives nothing', function () {
  reset();
  var neg = sandbox.studioVideoTransportSeek(-1);
  var nan = sandbox.studioVideoTransportSeek(NaN);
  return neg === false && nan === false && calls.length === 0;
});
check('a transport pause freezes the last frame', function () {
  reset();
  return sandbox.studioVideoTransportPause() === true && eq(calls, [['pause', true]]);
});
check('a silent bounce recording is never driven', function () {
  reset();
  sandbox.studioVideoEngineSilentRecording = true;
  var play = sandbox.studioVideoTransportPlay(5);
  var seek = sandbox.studioVideoTransportSeek(5);
  var pause = sandbox.studioVideoTransportPause();
  sandbox.studioVideoEngineSilentRecording = false;
  return play === false && seek === false && pause === false && calls.length === 0;
});
check('no running preview is never driven', function () {
  reset();
  sandbox.studioVideoEngineRunning = false;
  var play = sandbox.studioVideoTransportPlay(5);
  var pause = sandbox.studioVideoTransportPause();
  sandbox.studioVideoEngineRunning = true;
  return play === false && pause === false && calls.length === 0;
});
check('a clock start seeks and resumes the preview', function () {
  reset();
  sandbox.studioClockStart(7);
  return sandbox.mixer['time']['position'] === 7
    && eq(calls, [['seek', 7], ['pause', false]])
    && eq(engineTransportStarts, [7]);
});
check('an engine-drift re-anchor drives no video command', function () {
  reset();
  sandbox.studioClockStart(9, true);
  return calls.length === 0 && engineTransportStarts.length === 0;
});
check('a transport stop pauses the preview even with no audio engine transport', function () {
  reset();
  sandbox.mixer['time']['engine_transport'] = false;
  sandbox.studioEngineTransportStop();
  return eq(calls, [['pause', true]]);
});

var failed = 0;
for (var i = 0; i < checks.length; i++) { if (!checks[i].ok) { failed++; } }
process.stdout.write(JSON.stringify({ checks: checks, failed: failed }));
process.exit(failed ? 1 : 0);
JS

SKIP: {
	skip 'node is not available for the transport harness', 1 unless $have_node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh $HARNESS;
	close $fh;

	my $out = `"$node" "$harness" "$path" 2>&1`;
	my $data = eval { decode_json($out) };
	if (!$data || ref($data) ne 'HASH') {
		fail('the transport harness produced JSON');
		diag($out);
	}
	else {
		for my $check (@{ $data->{checks} || [] }) {
			ok($check->{ok}, $check->{name});
			diag($check->{detail}) if !$check->{ok} && defined $check->{detail};
		}
	}
}

done_testing();

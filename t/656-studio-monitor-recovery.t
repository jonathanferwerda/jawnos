# tests-for: public/js/manager/studio.js public/js/manager/studio/06_controls.js
# covers:    The engine's one Listen carries the In chain of the track whose
#            Monitor was pressed last, even when several tracks share an input;
#            the track is remembered when the Listen starts and cleared when it
#            stops. A status request that fails, or an engine that is not
#            running yet, no longer strands the page on the browser audio path:
#            a slow recheck keeps asking, and the first good answer returns the
#            page to the engine.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");
my $studio    = read_file("$root/public/js/manager/studio.js");
my $controls  = read_file("$root/public/js/manager/studio/06_controls.js");

# --- the pressed track owns the Listen's rack -------------------------------
like($studio, qr/function studioApplyMonitor\(from_user, force_tap_device, pressed_ch\)/,
	'Monitor accepts the track the press came from');
like($studio, qr/var rack_channel = first_device;/,
	'the Listen normally carries the first monitored device');
like($studio, qr/if \(pressed_listen >= 0 && listen_channels\.indexOf\(pressed_listen\) >= 0\) \{\s*\n\s*rack_channel = String\(pressed_ch\);/,
	'a press on a device whose input the Listen carries takes the rack');
like($studio, qr/var track_changed = !!\(picked !== 'oboe'/,
	'Oboe is the one path with no rack to follow');
like($studio, qr/String\(studioListenTrack\) !== String\(rack_channel\)/,
	'a different pressed track is a change');
like($studio, qr/else if \(track_changed \|\| tracks_changed \|\| listen_channels\.length > 1/,
	'a track change re-arms the Listen even when the input did not move');
like($studio, qr/studioListenStart\(false, listen_channels\[0\], rack_channel, true, wanted\)/,
	'and the new Listen names the pressed track');
like($studio, qr/studioListenStop\(listen_channels\[0\], rack_channel, wanted\)/,
	'the handover keeps the input and passes the new rack track');
like($controls, qr/var studioListenTrack = null;/,
	'the page remembers the track whose rack the Listen carries');
like($controls, qr/studioListenTrack = \(ch === undefined \|\| ch === null \|\| ch === ''\) \? null : String\(ch\);/,
	'a start records its rack track');
like($controls, qr/if \(!studioListenActive\) \{\s*\n\s*studioListenChannel = null;\s*\n\s*studioListenTrack = null;/,
	'stopping clears both the input and the rack track');
like($controls, qr/studioApplyMonitor\(!!from_user, false, ch\)/,
	'the Monitor press hands its track to the monitor');

# --- a restore's burst of chain changes keeps the monitored track ----------
like($studio, qr/var studioListenRearmWanted = \{\};/,
	'the changes inside one wait are collected, not replaced');
like($studio, qr/studioListenRearmWanted\[String\(ch\)\] = true;/,
	'a changed monitored track joins the set');
like($studio, qr/if \(studioListenRearmTimer\) \{ clearTimeout\(studioListenRearmTimer\); \}/,
	'a later change still debounces the re-arm to the last edit');
like($studio, qr/if \(wanted\[now\[i\]\]\) \{ track = now\[i\]; break; \}/,
	'the re-arm picks a changed track that is still monitored');
like($studio, qr/studioListenStop\(input, track\);/,
	'and hands that track its own input');

# --- a transient status failure must not last forever -----------------------
like($studio, qr/var studioEngineRecheckTimer = 0;/,
	'there is one slow recheck timer');
like($studio, qr/function studioEngineRecheckStart\(\)/,
	'and one starter');
like($studio, qr/function studioEngineRecheckStop\(\)/,
	'and one stopper');
like($studio, qr/if \(data\.ok !== true\) \{\s*\n\s*studioEnginePollStop\(\);[\s\S]{0,400}?studioEngineRecheckStart\(\);/,
	'a status that says the engine is not running schedules the recheck');
like($studio, qr/studioEngineShowError\(\(data && data\.error\)[\s\S]{0,200}?studioEngineRecheckStart\(\);/,
	'a failed request schedules it too');
like($studio, qr/if \(studioEngineRecheckTimer\) \{ return; \}[\s\S]{0,300}?studioEngineStatus\(\);\s*\n\s*\}, 4000\);/,
	'the recheck asks again after a few seconds, not on a tight loop');
like($studio, qr/studioEngineRecheckStop\(\);[\s\S]{0,300}?if \(typeof data\.device_channels === 'number'/,
	'a good answer stops the recheck');
like($controls, qr/function studioReleaseTimers\(\) \{\s*\n\s*if \(typeof studioEngineRecheckStop === 'function'\) \{ studioEngineRecheckStop\(\); \}/,
	'a closed window releases it');

like($studio, qr/var studioEngineStatusFailed = false;/, 'a failed status is remembered');
like($studio, qr/engine_recovered && typeof studioApplyMonitor === 'function'/,
	'a recovered page hands a Monitor that stayed on back to the engine Listen');

# --- the decision and the retry run, not just read --------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is not installed; the monitor decision cannot be executed'
	unless $node && -x $node;

my $script = <<'JS';
var fs = require('fs');
var vm = require('vm');

function fake(sel) {
	var o = {
		length: (sel === '#studio_engine_panel' ? 1 : 0),
		on: function () { return o; }, each: function () { return o; },
		val: function () { return undefined; }, attr: function () { return undefined; },
		text: function () { return o; }, is: function () { return false; },
		find: function () { return o; }, closest: function () { return o; },
		append: function () { return o; }, appendTo: function () { return o; },
		hide: function () { return o; }, show: function () { return o; },
		css: function () { return o; }, addClass: function () { return o; },
		removeClass: function () { return o; }, toggleClass: function () { return o; },
		prop: function () { return o; }, empty: function () { return o; },
		trigger: function () { return o; }
	};
	return o;
}
var jq = function (sel) { return fake(sel); };
jq.each = function (obj, fn) {
	if (!obj) { return; }
	if (Object.prototype.toString.call(obj) === '[object Array]') {
		for (var i = 0; i < obj.length; i++) { fn(i, obj[i]); }
		return;
	}
	for (var k in obj) { fn(k, obj[k]); }
};
jq.extend = function (a, b) { for (var k in b) { a[k] = b[k]; } return a; };
var ajaxCalls = [];
jq.ajax = function (opts) { ajaxCalls.push(opts); return {}; };

var timers = [];
var sandbox = {
	$: jq, jQuery: jq,
	document: { getElementById: function () { return null; }, createElement: function () { return { style: {} }; }, addEventListener: function () {}, hidden: true },
	console: console,
	setTimeout: function (fn, ms) { var id = timers.length + 1; timers.push({ id: id, fn: fn, ms: ms, run: false }); return id; },
	clearTimeout: function (id) { timers.forEach(function (t) { if (t.id === id) { t.cleared = true; } }); },
	setInterval: function () { return 0; }, clearInterval: function () {},
	performance: { now: function () { return 0; } },
	numeral: function (v) { return { value: function () { var n = parseFloat(v); return isNaN(n) ? null : n; } }; },
	studioAudio: { channels: {}, ctx: null }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox, { filename: 'studio.js' });

function ok(cond, message) {
	if (!cond) { console.log('FAIL ' + message); process.exit(1); }
}

// --- the most recent Monitor press owns the rack ---------------------------
var stops = [], starts = [];
sandbox.studioMonitoredChannels = function () { return ['1', '2']; };
sandbox.studioMonitoredChannel = function () { return '1'; };
sandbox.studioChannelInput = function () { return { type: 'usermedia', av: 'a', input: 0 }; };
sandbox.studioInputIsApp = function () { return false; };
sandbox.studioInputIsDevice = function () { return true; };
sandbox.studioInputListenChannel = function () { return 0; };
sandbox.studioAudioBackend = function () { return 'engine'; };
sandbox.studioEngineAvailable = true;
sandbox.studioMonitorBackend = function () { return 'engine'; };
sandbox.studioAudio.channels = {
	1: { live: { gain: { value: 0 } }, monGain: { gain: { value: 0 } } },
	2: { live: { gain: { value: 0 } }, monGain: { gain: { value: 0 } } }
};
sandbox.mixer = { monitor: { 1: 1, 2: 1 } };
sandbox.studioListenActive = true;
sandbox.studioEngineListening = false;
sandbox.studioListenTrack = '1';
sandbox.studioListenChannel = 0;
sandbox.studioListenStart = function () { starts.push(arguments); };
sandbox.studioListenStop = function () { stops.push(arguments); };
sandbox.studioInputReleaseForMonitor = function () {};
sandbox.studioMonitorButtonRender = function () {};
sandbox.studioDrumsLiveSync = function () {};
sandbox.studioEngineClipsChanged = function () {};
sandbox.studioApplyMonitor(true, false, '2');
ok(starts.length === 0, 'the running Listen is not started a second time');
ok(stops.length === 1, 'moving the Monitor re-arms the Listen');
ok(Number(stops[0][0]) === 0 && String(stops[0][1]) === '2',
	'the handover keeps input 0 and names track 2 (got ' + stops[0][0] + ', ' + stops[0][1] + ')');

// --- a failed status schedules a recheck, and a good one clears it ---------
sandbox.studioEngineAnswer = function (data) { return data || {}; };
sandbox.studioAudioBackendReset = function () {};
sandbox.studioEngineShowError = function () {};
sandbox.studioAudioLabel = function (text) { return text; };
sandbox.studioAudioPathRender = function () {};
sandbox.studioEngineInputRows = function () {};
sandbox.studioEngineRender = function () {};
sandbox.studioApplyMonitor = function () {};
sandbox.studioEnginePollStart = function () {};
sandbox.studioEnginePollStop = function () {};
sandbox.mixer = { time: {} };

ajaxCalls.length = 0;
timers.length = 0;
sandbox.studioEngineRecheckTimer = 0;
jq.ajax = function (opts) {
	ajaxCalls.push(opts);
	opts.success({ ok: false, installed: 1, available: 0, error: 'the audio engine is not running on this machine' });
	return {};
};
sandbox.studioEngineStatus();
ok(timers.length === 1 && timers[0].ms === 4000,
	'a not-running status schedules one 4s recheck (got ' + (timers[0] && timers[0].ms) + ')');
var before = ajaxCalls.length;
timers[0].fn();
ok(ajaxCalls.length === before + 1, 'the recheck asks status again');

// --- a good answer after the outage hands Monitor back to the engine -------
var applyCalls = [];
sandbox.studioApplyMonitor = function () { applyCalls.push([].slice.call(arguments)); };
timers.length = 0;
sandbox.studioEngineRecheckTimer = 0;
jq.ajax = function (opts) {
	ajaxCalls.push(opts);
	opts.success({ ok: true, installed: 1, available: 1, state: 'done' });
	return {};
};
sandbox.studioEngineStatus();
var recovered = false;
applyCalls.forEach(function (args) { if (args[0] === true) { recovered = true; } });
ok(recovered, 'a Monitor left on through the outage is re-armed on the engine');

timers.length = 0;
sandbox.studioEngineRecheckTimer = 0;
sandbox.studioEngineRecheckStart();
ok(timers.length === 1, 'a recheck can be armed');
sandbox.studioEngineRecheckStop();
ok(timers[0].cleared === true, 'the stopper clears the armed recheck');
JS

my ($fh, $script_path) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $fh $script;
close $fh;

my $output = `$node $script_path "$root/public/js/manager/studio.js" 2>&1`;
my $status = $? >> 8;
is($status, 0, 'the node monitor/recheck harness passes');
diag($output) if $status != 0;

done_testing;

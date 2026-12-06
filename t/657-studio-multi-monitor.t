# tests-for: lib/JawnOS/Audio/Engine.pm lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/06_controls.js public/js/manager/studio/08_effects.js public/js/manager/studio.js
# covers:    A Listen can carry one strip per monitored track. Two tracks on the
#            same interface input keep their own chains; several inputs are
#            summed. Studio sends `strips` when more than one track is
#            monitored, the route validates each strip, the engine arms one
#            `ListenStrip` each, and a knob or loop is addressed to its own
#            strip. The master rack runs after one strip's pan or once after
#            the multi sum; a single track keeps the historical channel +
#            one chain shape.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");
my $engine   = read_file("$root/lib/JawnOS/Audio/Engine.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $controls = read_file("$root/public/js/manager/studio/06_controls.js");
my $effects  = read_file("$root/public/js/manager/studio/08_effects.js");
my $studio   = read_file("$root/public/js/manager/studio.js");

# --- the Perl side carries per-strip plans ----------------------------------
like($engine, qr/sub audio_engine_listen_strips \{/, 'the engine client has a per-strip listen');
like($engine, qr/\$request->\{'strips'\} = \$strips if ref \$strips eq 'ARRAY';/,
	'and sends the strips array');
like($engine, qr/my \(\$track, \$name, \$value, \$target, \$strip\) = \@_;/,
	'a listen param can name a strip');
like($engine, qr/my \(\$track, \$action, \$length, \$delay, \$target, \$strip\) = \@_;/,
	'and so can a loop command');
like($engine, qr/\$request->\{'strip'\} = \$strip \+ 0/, 'a strip travels as a number, not a JSON string');
like($controller, qr/sub studio_listen_strips_start \{/, 'the route validates per-strip plans');
like($controller, qr/return \('strips may name at most 32 strips', undef\) if \@\{\$decoded\} > 32;/,
	'with a bound on the list');
like($controller, qr/channel => \$channel \+ 0,/, 'each strip keeps its input');
like($controller, qr/inserts => \\\@names,/, 'and its own insert names');
like($controller, qr/duplicate channels are\s*\n#?\s*allowed|Duplicate channels are\s*\n#?\s*allowed/i,
	'duplicate inputs are deliberately allowed');
like($controller, qr/\$c->param\('strips_json'\) \/\/ \$c->param\('strips'\)/,
	'the listen_start route takes the strips plan');
like($controller, qr/undef, \$name, \$value, 'listen', \$strip,/,
	'a listen knob passes its strip through');
like($controller, qr/my \(\$master_error, \$master\) = &studio_master_plan\(\$master_json\);\n\t\treturn \(400, \{ ok => 0, error => \$master_error \}\) if defined \$master_error;\n\t\tmy \$master_values;/, 'the strips plan parses the same master rack as one input');
like($engine, qr/\$request->\{'master'\} = \$master if ref \$master eq 'ARRAY' && \@\$master;/, 'and sends it with the strips');
like($controller, qr/\(\$target eq 'listen' \? 'listen' : ''\), \$strip,/,
	'and so does a loop command');

# --- the page sends one strip per monitored track ---------------------------
like($controls, qr/var studioListenStrips = \[\];/, 'the page remembers the armed strips');
like($controls, qr/var studioListenTracksSig = '';/, 'and the monitored set signature');
like($controls, qr/function studioMonitorListenTracks\(\)/, 'one helper collects the monitored device tracks');
like($controls, qr/function studioMonitorListenSig\(tracks\)/, 'one signature names each track and its input');
like($controls, qr/function studioListenStripIndex\(ch\)/, 'one lookup maps a track to its strip');
like($controls, qr/request\.strips_json = JSON\.stringify\(strips\);/, 'more than one track sends strips');
like($controls, qr/delete request\.inserts;/, 'and drops the one-chain field');
like($controls, qr/if \(strips\.length > 1\)/, 'the single-track path stays the historical one');
like($controls, qr/studioListenStrips\.forEach\(function \(strip\) \{ studioEnginePushInsertValues\(strip\.track\); \}\);/,
	'each strip gets its board values pushed');
like($effects, qr/var strip = \(typeof studioListenStripIndex === 'function'\) \? studioListenStripIndex\(channel\) : null;/,
	'a listen knob names its strip');
like($effects, qr/if \(strip !== null\) \{ data\.strip = strip; \}/,
	'and carries the index');
like($effects, qr/if \(strip !== null\) \{ data\.strip = strip; \}\s*\n\s*\}\s*\n\s*else \{ data\.track = studioEngineTrackIndex\(context\.ch\); \}/,
	'a listen loop names its strip too');
like($studio, qr/var tracks_changed = !!\(picked !== 'oboe'/, 'adding or removing a Monitor is a set change');
like($studio, qr/String\(studioListenTracksSig\) !== studioMonitorListenSig\(listen_tracks_now\)/,
	'compared by track and input');

# --- the route hands the parsed strips to the engine client ----------------
{
	no warnings 'redefine';
	local @INC = ("$root/lib", @INC);
	require JawnOS::Audio::Engine;
	require "$root/lib/JawnOS/Controller/manager_misc9.pm";
	my @sent;
	local *JawnOS::Audio::Engine::audio_engine_listen_strips = sub {
		push @sent, [ @_ ];
		return { ok => 1, state => 'listening', channel => 0 };
	};
	my ($error, $answer) = Manager::studio_listen_strips_start(
		'[{"channel":0,"inserts":["tone"]},{"channel":0,"inserts":["delay"]},{"channel":1,"inserts":[]}]',
		'0',
		['master_limiter'],
		[{ name => 'master_limiter.bypass', value => 1 }],
	);
	is($error, undef, 'the route accepts two strips on one input and a third on the other');
	is(scalar @sent, 1, 'and calls the engine client once');
	is(scalar @{$sent[0][0]}, 3, 'with one strip per entry');
	is($sent[0][0][0]{'channel'}, 0, 'the first strip keeps its input');
	is_deeply($sent[0][0][0]{'inserts'}, ['tone'], 'and its chain');
	is_deeply($sent[0][0][1]{'inserts'}, ['delay'], 'the second keeps a different chain on the same input');
	is($sent[0][1], 0, 'and Monitor\'s system mix stays off');
	is_deeply($sent[0][2], ['master_limiter'], 'the master rack rides the multi plan');
	is($sent[0][3][0]{'name'}, 'master_limiter.bypass', 'with its footswitch values');
	is($answer->{'ok'}, 1, 'the engine answer is handed back');

	my ($bad, undef) = Manager::studio_listen_strips_start('{"channel":0}', undef);
	like($bad, qr/array of strip objects/, 'a non-array plan is refused');
	my ($outside, undef) = Manager::studio_listen_strips_start('[{"channel":2}]', undef);
	like($outside, qr/channel 0 .* or 1/, 'an input outside the interface is refused');
}

# --- the request shape, executed -------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is not installed; the listen request cannot be executed'
	unless $node && -x $node;

my $script = <<'JS';
var fs = require('fs');
var vm = require('vm');
var captured = [];
var values = { '#studio_listen_gain': '0.8' };
function fake(sel) {
	var o = {
		length: 0,
		val: function (v) { if (arguments.length) { values[sel] = v; return o; } return values[sel]; },
		attr: function () { return undefined; }, text: function () { return o; },
		on: function () { return o; }, each: function () { return o; }, is: function () { return false; },
		find: function () { return o; }, append: function () { return o; }, appendTo: function () { return o; },
		hide: function () { return o; }, show: function () { return o; }, css: function () { return o; },
		addClass: function () { return o; }, removeClass: function () { return o; },
		toggleClass: function () { return o; }, prop: function () { return o; },
		empty: function () { return o; }, trigger: function () { return o; }
	};
	return o;
}
var jq = function (sel) { return fake(sel); };
jq.each = function (obj, fn) { if (obj) { for (var k in obj) { fn(k, obj[k]); } } };
jq.extend = function (a, b) { for (var k in b) { a[k] = b[k]; } return a; };
jq.ajax = function (opts) { captured.push(opts.data); if (opts.success) { opts.success({ ok: true, channel: 0 }); } return {}; };

var sandbox = {
	$: jq, jQuery: jq,
	document: { getElementById: function () { return null; }, createElement: function () { return { style: {} }; }, addEventListener: function () {}, hidden: true },
	console: console,
	setTimeout: function () { return 0; }, clearTimeout: function () {},
	setInterval: function () { return 0; }, clearInterval: function () {},
	performance: { now: function () { return 0; } },
	numeral: function (v) { return { value: function () { var n = parseFloat(v); return isNaN(n) ? null : n; } }; },
	studioAudio: { channels: {}, ctx: null },
	studioAudioLabel: function (text) { return text; },
	studioSelectedChannel: 1,
	studioEffectBuilder: function () { return true; },
	studioEffectBrowserOnly: function () { return false; },
	studioEffectKind: function (name) { return String(name); },
	studioEngineMasterList: function () { return ['master_comp']; },
	studioEngineMasterValues: function () { return []; }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox, { filename: '06_controls.js' });

function ok(cond, message) {
	if (!cond) { console.log('FAIL ' + message); process.exit(1); }
}

// The page sees two monitored tracks on the same input, with two chains.
sandbox.studioMonitoredChannels = function () { return ['1', '2']; };
sandbox.studioChannelInput = function () { return { type: 'usermedia', av: 'a', input: 0 }; };
sandbox.studioInputIsDevice = function () { return true; };
sandbox.studioInputListenChannel = function () { return 0; };
sandbox.studioListenInserts = function (ch) { return String(ch) === '1' ? 'fuzz' : 'reverb'; };
sandbox.studioMonitorBackend = function () { return 'engine'; };
sandbox.studioNativeAudio = function () { return null; };
sandbox.studioEngineAnswer = function (data) { return data || {}; };
sandbox.studioEngineBusy = function () { return false; };
sandbox.studioListenShowError = function () {};
sandbox.studioListenText = function (text) { return text; };
sandbox.studioListenSetActive = function () {};
sandbox.studioListenRender = function () {};
sandbox.studioListenPollStart = function () {};
sandbox.studioEnginePushInsertValues = function () {};
sandbox.studioInputReleaseForMonitor = function () {};

captured.length = 0;
sandbox.studioListenStart(false, 0, '1', true, [0]);
ok(captured.length === 1, 'the multi listen made one request');
var request = captured[0];
ok(request.strips_json, 'the request carries strips');
ok(!request.channel, 'and not the single channel field');
ok(!request.inserts, 'and not the one-chain inserts field');
ok(request.master_json === '["master_comp"]', 'a multi listen carries the master rack after the sum');
var strips = JSON.parse(request.strips_json);
ok(strips.length === 2, 'one strip per monitored track');
ok(strips[0].channel === 0 && strips[1].channel === 0, 'both strips read the same input');
ok(strips[0].inserts[0] === 'fuzz' && strips[1].inserts[0] === 'reverb', 'each strip keeps its own chain');
ok(sandbox.studioListenStrips.length === 2, 'the page remembers both strips');
ok(sandbox.studioListenStripIndex('2') === 1, 'and maps the second track to strip 1');

// One track keeps the historical channel + chain + rack shape.
sandbox.studioMonitoredChannels = function () { return ['1']; };
captured.length = 0;
sandbox.studioListenStart(false, 0, '1', true, [0]);
ok(captured.length === 1, 'the single listen made one request');
request = captured[0];
ok(!request.strips_json, 'a single track does not send strips');
ok(String(request.channel) === '0', 'it names the input');
ok(request.inserts === 'fuzz', 'and the one chain');
ok(request.master_json === '["master_comp"]', 'and the master rack');
JS

my ($fh, $script_path) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $fh $script;
close $fh;

my $output = `$node $script_path "$root/public/js/manager/studio/06_controls.js" 2>&1`;
my $status = $? >> 8;
is($status, 0, 'the node multi-monitor harness passes');
diag($output) if $status != 0;

done_testing;

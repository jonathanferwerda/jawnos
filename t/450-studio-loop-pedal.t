# tests-for: perl/gb/05_abilities_and_studio.pl public/js/manager/studio.js public/js/manager/studio/01_transport.js public/js/manager/studio/06_controls.js public/js/manager/studio/08_effects.js public/js/manager/studio/09_pedals.js templates/studio/style.html.ep engine/crates/jawn-audio-dsp/src/effect.rs engine/crates/jawn-audio-dsp/src/effect/looper.rs engine/src/socket.rs engine/crates/jawn-audio-dsp/src/mixer.rs lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Audio/Engine.pm docs/studio-effects.md docs/pedal-audit.md perl/help/topics_apps.pl t/450-studio-loop-pedal.t
# covers:    The Studio Loop pedal: one red effect in the Add list, `bars` (a
#            typed whole-bar field) and `level` in the contract, native in the
#            engine as a three-minute mono buffer and a browser counterpart as
#            an inline AudioWorklet. The page sends the record length in seconds
#            and the next bar line's delay with a socket `loop` command; the
#            engine converts them at its rate. The browser closes on a bar count
#            (capped at 180 seconds) and runs the footswitch's record/play/stop
#            with Overdub and Clear in the tile menu. The lamp still bypasses;
#            the tile badge names the state and the length. The worklet is
#            exercised under node (free and bar-counted recordings, the cap,
#            playback, stop/play, overdub, clear); the engine's `looper.rs`
#            carries its own cargo tests for the same buffer and transport.
#            The docs, the audit and the help say the same.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root);

my $root   = repo_root();
my $studio = read_file("$root/perl/gb/05_abilities_and_studio.pl");
my $fx     = read_file("$root/public/js/manager/studio/08_effects.js");
my $rack   = read_file("$root/public/js/manager/studio/09_pedals.js");
my $main_js = read_file("$root/public/js/manager/studio.js");
my $transport_js = read_file("$root/public/js/manager/studio/01_transport.js");
my $controls_js = read_file("$root/public/js/manager/studio/06_controls.js");
my $style  = read_file("$root/templates/studio/style.html.ep");
my $engine = read_file("$root/engine/crates/jawn-audio-dsp/src/effect.rs");
my $looper = read_file("$root/engine/crates/jawn-audio-dsp/src/effect/looper.rs");
my $socket = read_file("$root/engine/src/socket.rs");
my $mixer = read_file("$root/engine/crates/jawn-audio-dsp/src/mixer.rs");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $engine_pm = read_file("$root/lib/JawnOS/Audio/Engine.pm");
my $doc    = read_file("$root/docs/studio-effects.md");
my $audit  = read_file("$root/docs/pedal-audit.md");
my $help   = read_file("$root/perl/help/topics_apps.pl");

# --- the Perl table: one effect, Bars then Level ----------------------------
like($studio, qr/\bloop\s*=>\s*\{\s*label\s*=>\s*'Loop',\s*controls\s*=>\s*\[/,
	'the contract names the Loop');
my ($loop_block) = $studio =~ /\bloop\s*=>\s*\{\s*label\s*=>\s*'Loop',\s*controls\s*=>\s*\[(.*?)\n\t\t\]\s*\}/s;
ok(defined $loop_block, 'the Loop has a control list');
my @controls = ($loop_block // '') =~ /\{\s*control\s*=>\s*'([a-z0-9_]+)'/g;
is_deeply(\@controls, [qw(bars level)], 'Bars then Level is the contract order');
like($loop_block // '', qr/control\s*=>\s*'bars',[^}]*typed\s*=>\s*1/s,
	'Bars is a typed whole-number field');
like($loop_block // '', qr/control\s*=>\s*'bars',[^}]*options\s*=>\s*\[ qw\(off 1 2 4 8 16\) \]/s,
	'Bars offers off and the common whole-bar choices');
like($loop_block // '', qr/control\s*=>\s*'level'/, 'the Loop has a Level control');

# --- the palette and its red body -------------------------------------------
my ($palette) = $studio =~ /palette\s*=>\s*\[\s*qw\(([^)]*)\)\s*\]/s;
like($palette // '', qr/(?:^|\s)loop(?:\s|$)/, 'the Add list offers the Loop');
my ($art) = $studio =~ /\bloop\s*=>\s*\[ qw\(([^)]*)\) \]/s;
is($art, 'red', 'the Loop is drawn with a red knob');
my ($colour_block) = $studio =~ /palette_colour\s*=>\s*\{(.*?)\n\t\}/s;
my ($tint) = ($colour_block // '') =~ /\bloop\s*=>\s*'(#[0-9a-fA-F]{6})'/;
ok($tint, 'the Loop has a body tint');
my ($r, $g, $b) = map { hex } ($tint // '') =~ /^#(..)(..)(..)$/;
cmp_ok($r, '>', $g, 'the Loop tint is red-dominant over green');
cmp_ok($r, '>', $b, 'and over blue');

# --- the browser: the builder, the worklet and the helpers -------------------
like($fx, qr/return kind === 'stereowidener';/,
	'only the Stereo Widener is browser only');
like($fx, qr/^function studioLoopEngineSend\(context, command, plan\)/m,
	'the browser has one engine command path');
like($fx, qr/fx\.loopEngine\('record', \{ seconds: plan\.seconds, delay:/,
	'a record sends the seconds and the next bar delay');
like($fx, qr/fx\.loopEngine\('dub'\)/, 'the menu sends the engine dub');
like($main_js, qr/ins\.loopContext = \{ ch: ch, chain: out \? 'out' : 'in' \};/,
	'an insert knows its channel and chain for the engine');
my $out_skips = () = $transport_js =~ /studioEffectKind\(ins\.name\) === 'loop'/g;
is($out_skips, 0, 'the Out-chain plans share one insert helper');
my $shared_skips = () = $main_js =~ /skip_loop && typeof studioEffectKind === 'function' && studioEffectKind\(ins\.name\) === 'loop'/g;
is($shared_skips, 1, 'the shared helper omits the loop for an Out chain');
my $usb_skips = () = $controls_js =~ /studioEffectKind\(ins\.name\) === 'loop'/g;
is($usb_skips, 1, 'the direct-USB listen plan omits the loop too');
like($fx, qr/\bloop\s*:\s*'loop'/, 'the palette name resolves to its own kind');
like($fx, qr/\bloop\s*:\s*studioEffectLoop/, 'the builder table registers studioEffectLoop');
like($fx, qr/'loop\.bars': 1/, 'the Bars field uses the typed path');
like($fx, qr/^function studioEffectLoop\(ctx, name\)/m,
	'the builder takes a context and a name');
like($fx, qr/registerProcessor\('jawnos-loop', JawnosLoopProcessor\);/,
	'the buffer is an inline AudioWorkletProcessor');
like($fx, qr/this\.maxFrames = Math\.floor\(180 \* sampleRate\);/,
	'the buffer is three minutes at the context rate');
like($fx, qr/var studioLoopMaxSeconds = 180;/, 'the cap is named once');
like($fx, qr/^function studioLoopPedalBars\(value\)/m, 'the bar count has one parser');
like($fx, qr/^function studioLoopRecordPlan\(fx, ctx\)/m,
	'the next recording has one length calculator');
like($fx, qr/if \(capped\) \{ seconds = studioLoopMaxSeconds; \}/,
	'a bar count longer than three minutes stops at the cap');
like($fx, qr/^function studioLoopStartTime\(ctx\)/m, 'the start is computed in one place');
like($fx, qr/Math\.ceil\(pos \/ bar - 1e-6\) \* bar/,
	'a bar-counted loop starts on the next bar line');
like($fx, qr/var at = plan\.bars > 0 \? studioLoopStartTime\(ctx\) :/,
	'free mode starts at once; only a bar count locks to the bar line');
like($fx, qr/ctx instanceof OfflineAudioContext/, 'an offline render keeps the pass-through');
like($fx, qr/fx\.input\.connect\(fx\.wet\)/, 'the dry signal passes while the module loads');
like($fx, qr/fx\.loopFoot = function/, 'the footswitch is the loop transport');
like($fx, qr/fx\.loopDub = function/, 'the menu can overdub');
like($fx, qr/fx\.loopClear = function/, 'the menu can clear the buffer');

# --- the pedal UI ------------------------------------------------------------
like($rack, qr/^function studioLoopFootswitch\(ch, name, chain\)/m,
	'the rack has one loop footswitch');
like($rack, qr/target\.hasClass\('studio_pedal_foot'\) && studioLoopKind\(t\.ins\)/,
	'the Loop foot is its transport, not its bypass');
like($rack, qr/studioPedalMenuRow\(menu, 'loop-dub'/, 'the tile menu offers Overdub');
like($rack, qr/studioPedalMenuRow\(menu, 'loop-clear'/, 'the tile menu offers Clear loop');
like($rack, qr/^function studioLoopPaintTile\(tile, ins\)/m,
	'the tile carries the loop badge and state');
like($rack, qr/studioLoopKind\(ins\)\) \{ studioLoopPaintTile\(tile, ins\); return; \}/,
	'one lamp pass paints a loop tile');
like($rack, qr/studio_loop_badge/, 'the tile gains a badge');
like($style, qr/\.studio_loop_badge\s*\{/, 'the badge has a face');
like($style, qr/\.studio_loop_recording \.studio_pedal_led/, 'recording paints the lamp red');
like($style, qr/\.studio_loop_armed \.studio_pedal_led/, 'armed paints the lamp amber');

# --- the engine: InsertKind, the looper, the socket and the route -----------
like($engine, qr/^\s*Loop,$/m, 'InsertKind has the Loop variant');
like($engine, qr/"loop" => Some\(InsertKind::Loop\)/, 'the parser accepts loop');
like($engine, qr/InsertKind::Loop => &\["level", "length", "delay", "command"\]/,
	'the loop carries Level and the three command fields');
like($engine, qr/InsertKind::Loop => 27,/, 'the loop parameter code is 27');
like($engine, qr/^\s{12}27 => InsertKind::Loop,/m, 'code 27 reads back as the loop');
like($engine, qr/InsertKind::Loop => Box::new\(Loop::new\(0\.8\)\)/,
	'the engine loop starts at the browser Level default');
like($mixer, qr/pub const LoopCommand: Self = Self::from_insert\(InsertKind::Loop, 3\);/,
	'the loop command has a packed parameter address');
like($mixer, qr/pub const LoopLength: Self = Self::from_insert\(InsertKind::Loop, 1\);/,
	'the loop length has a packed parameter address');
ok(-f "$root/engine/crates/jawn-audio-dsp/src/effect/looper.rs", 'the looper module exists');
like($looper, qr/^pub struct Loop \{/m, 'the module declares the Loop struct');
like($looper, qr/^impl Effect for Loop \{/m, 'the Loop implements the insert trait');
like($looper, qr/fn prepare\(&mut self, rate: u32/, 'it sizes its buffer in prepare');
like($looper, qr/fn process\(&mut self, block: &mut \[f32\]\)/, 'it processes a mono block');
like($looper, qr/pub const MAX_SECONDS: f32 = 180\.0;/, 'the native cap is three minutes');
like($looper, qr/pub const CMD_RECORD: f32 = 1\.0;/, 'record is a command code');
like($looper, qr/fn command\(&mut self, code: f32\)/, 'one place turns a code into an action');
like($socket, qr/"loop" => Action::Reply\(self\.loop_command\(&object\)\)/,
	'the socket accepts the loop command');
like($socket, qr/fn loop_command\(&mut self, object: &Object\)/, 'the socket has one loop handler');
like($socket, qr/fn queue_loop\(/, 'the length, delay and command share the knob ring');
like($socket, qr/effect::CMD_RECORD/, 'the socket uses the effect\'s own codes');
like($controller, qr/\$action eq 'loop'/, 'the take route relays a loop command');
like($controller, qr/harmonizer de_esser modulator pitch_shift gate slider overdrive wah chorus vibrato loop/,
	'the native take allowlist names loop');
like($engine_pm, qr/^sub audio_engine_loop \{/m, 'the Engine wrapper sends the command');

# --- the docs, the audit and the help ---------------------------------------
like($doc, qr/\| `loop` \| a performance looper/, 'the contract table names the loop');
like($doc, qr/`loop` is \*\*native and browser\*\*/, 'the contract says the loop is native and browser');
like($doc, qr/`bars`\s+is a page field/, 'the contract says Bars is a page field');
like($doc, qr/three-minute mono buffer/, 'the contract says three minutes');
like($doc, qr/`loop` command \(`record`, `finish`/, 'the contract names the command vocabulary');
like($audit, qr/\| `loop` \| Not a circuit/, 'the audit names the loop');
like($audit, qr/The \*\*loop is not a circuit\*\*/, 'the audit says what the loop is');
like($audit, qr/jawn-audio-dsp\/src\/effect\/looper\.rs/, 'the audit names the native module');
like($help, qr/The Loop pedal in the Add list is the red one/, 'the help names the Loop');
like($help, qr/Bars sets the length of the next loop/, 'the help explains Bars');
like($help, qr/up to three minutes/, 'the help states the cap');
like($help, qr/The Loop runs here and, when the engine records/, 'the help says the engine runs it too');

# --- the processor, under node ---------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;

SKIP: {
	skip 'node is not installed', 17 unless $node && -x $node;

	my $harness = <<'JS';
var fs = require('fs'), vm = require('vm');
var code = fs.readFileSync(process.argv[2], 'utf8');

// Load the builder file for its worklet source. Nothing at the top level needs
// the browser: the nodes and the DOM are all inside functions.
var sandbox = {
	console: console, Math: Math, Float32Array: Float32Array, isFinite: isFinite,
	setTimeout: function () { return 0; }, clearTimeout: function () {},
	jawnosT: function (s) { return s; },
	window: {}, document: {}, $: function () { return {}; }
};
vm.createContext(sandbox);
vm.runInContext(code, sandbox);
var src = sandbox.studioLoopWorkletSource;
console.log('source ' + (typeof src === 'string' && src.length > 1000 ? 'ok' : 'bad'));

// The processor in a worklet scope of its own.
var posts = [];
class WorkletBase {
	constructor() { this.port = { postMessage: function (m) { posts.push(m); }, onmessage: null }; }
}
var registered = null;
var wctx = {
	console: console, Math: Math, Float32Array: Float32Array, isFinite: isFinite,
	AudioWorkletProcessor: WorkletBase,
	sampleRate: 48000, currentTime: 0,
	registerProcessor: function (name, cls) { registered = { name: name, cls: cls }; }
};
vm.createContext(wctx);
vm.runInContext(src, wctx);
console.log('register ' + (registered && registered.name === 'jawnos-loop' ? 'ok' : 'bad'));

var p = new registered.cls();
console.log('max ' + (p.maxFrames === 180 * 48000 ? 'ok' : 'bad'));
console.log('initial ' + p.state);
function send(m) { p.port.onmessage({ data: m }); }
function block(value) {
	var inp = [new Float32Array(128).fill(value), new Float32Array(128).fill(value)];
	var out = [new Float32Array(128), new Float32Array(128)];
	p.process([inp], [out]);
	wctx.currentTime += 128 / 48000;
	return out;
}

// Free record: one second, then finish.
send({ cmd: 'level', value: 0.5 });
send({ cmd: 'record', frames: 0, at: 0 });
var out;
for (var i = 0; i < 375; i++) { out = block(0.25); }
console.log('recording ' + p.state + ' ' + p.write);
send({ cmd: 'finish' });
console.log('finished ' + p.state + ' ' + p.frames + ' ' + (p.frames === 48000 ? 'ok' : 'bad'));
out = block(0.25);
console.log('playback ' + out[0][0].toFixed(4) + ' ' + (Math.abs(out[0][0] - 0.375) < 1e-5 ? 'ok' : 'bad'));
console.log('playback-last ' + out[0][127].toFixed(4) + ' ' + (Math.abs(out[0][127] - 0.375) < 1e-5 ? 'ok' : 'bad'));

// Stop leaves the buffer; play starts it from the top.
send({ cmd: 'stop' });
console.log('stopped ' + p.state + ' ' + (p.frames === 48000 ? 'ok' : 'bad'));
out = block(0.1);
console.log('silent-loop ' + out[0][0].toFixed(4) + ' ' + (Math.abs(out[0][0] - 0.1) < 1e-6 ? 'ok' : 'bad'));
send({ cmd: 'play' });
out = block(0.1);
console.log('replay ' + out[0][0].toFixed(4) + ' ' + (Math.abs(out[0][0] - 0.225) < 1e-5 ? 'ok' : 'bad'));

// Clear frees the buffer.
send({ cmd: 'clear' });
console.log('cleared ' + p.state + ' ' + p.frames + ' ' + (p.state === 'empty' && p.frames === 0 ? 'ok' : 'bad'));

// A bar-counted recording closes itself at exactly the requested frames.
send({ cmd: 'record', frames: 48000, at: 0 });
for (var j = 0; j < 375; j++) { out = block(0.2); }
console.log('target ' + p.state + ' ' + p.frames + ' ' + (p.state === 'playing' && p.frames === 48000 ? 'ok' : 'bad'));

// Overdub adds at the playhead and is kept.
send({ cmd: 'dub' });
console.log('dub ' + p.state + ' ' + (p.state === 'overdubbing' ? 'ok' : 'bad'));
block(0.4);
send({ cmd: 'stop' });
send({ cmd: 'play' });
out = block(0.0);
console.log('dub-stored ' + out[0][0].toFixed(4) + ' ' + (Math.abs(out[0][0] - 0.25) < 1e-5 ? 'ok' : 'bad'));

// Armed: a start one block ahead reports armed before it records.
send({ cmd: 'clear' });
send({ cmd: 'record', frames: 0, at: wctx.currentTime + 256 / 48000 });
block(0.3);
console.log('armed ' + p.state + ' ' + (p.state === 'armed' ? 'ok' : 'bad'));
block(0.3);
console.log('started ' + p.state + ' ' + (p.state === 'recording' ? 'ok' : 'bad'));
JS

	my ($fh, $path) = tempfile(SUFFIX => '.js');
	print $fh $harness;
	close $fh;
	my $out = `'$node' '$path' '$root/public/js/manager/studio/08_effects.js' 2>&1`;
	unlink $path;
	my %got = map { /^(\S+)\s+(.*)$/ ? ($1, $2) : () } split /\n/, $out;

	is($got{'source'}, 'ok', 'the worklet source is a loadable string');
	is($got{'register'}, 'ok', 'the module registers jawnos-loop');
	is($got{'max'}, 'ok', 'the buffer is 180 seconds at 48 kHz');
	is($got{'initial'}, 'empty', 'a fresh processor is empty');
	is($got{'recording'}, 'recording 48000', 'free recording captures one second');
	is($got{'finished'}, 'playing 48000 ok', 'finish closes the take and starts playing');
	is($got{'playback'}, '0.3750 ok', 'playback adds the recorded signal under the dry input');
	is($got{'playback-last'}, '0.3750 ok', 'the whole block plays the loop');
	is($got{'stopped'}, 'stopped ok', 'stop keeps the buffer');
	is($got{'silent-loop'}, '0.1000 ok', 'a stopped loop passes only the dry signal');
	is($got{'replay'}, '0.2250 ok', 'play starts the loop from the top');
	is($got{'cleared'}, 'empty 0 ok', 'clear frees the buffer');
	is($got{'target'}, 'playing 48000 ok', 'a bar-counted recording closes at its frames');
	is($got{'dub'}, 'overdubbing ok', 'overdub is a playing state');
	is($got{'dub-stored'}, '0.2500 ok', 'the overdub is stored in the buffer');
	is($got{'armed'}, 'armed ok', 'a future start waits armed');
	is($got{'started'}, 'recording ok', 'the armed recording begins at the requested frame');
}

done_testing();

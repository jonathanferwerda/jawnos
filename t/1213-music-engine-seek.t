# tests-for: public/js/music.js
# covers:    Seeking an engine-primary film (AVI/MPG and the like). The live MSE
#            overlay reports duration Infinity, so the transport and the wheel
#            scrub used to refuse every seek: they read the element's own length
#            and demanded a finite value. The player cache and the controller
#            state reported 0 length for the same reason, so a peer or the Guide
#            could not seek either. These paths now take the probe's length
#            (musicVideoDuration) and hand the engine the intended film second,
#            because a live MSE overlay clamps an unbuffered currentTime.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");

# --- every seek path takes the probe's length, not the element's ------------
my ($run) = $js =~ /(function musicTransportRun\(action, opts\)\s*\{.*?\n\})/s;
my ($state) = $js =~ /(function musicTransportStateLocal\(\)\s*\{.*?\n\})/s;
my ($seek_by) = $js =~ /(function musicSeekBy\(seconds\)\s*\{.*?\n\})/s;
ok(defined $run, 'musicTransportRun is readable');
ok(defined $state, 'musicTransportStateLocal is readable');
ok(defined $seek_by, 'musicSeekBy is readable');

like($run, qr/var clock_duration = function\(\) \{[\s\S]*?musicVideoDuration\(\)/,
	'the transport resolves a live MSE length through musicVideoDuration');
like($run, qr/var engine_seek = function\(target\) \{[\s\S]*?musicVideoMseSeek\(target\)/,
	'and hands the intended second to the engine');
like($run, qr/var target = \(duration > 0\) \? Math\.max\(0, Math\.min\(duration, time\)\) : Math\.max\(0, time\);[\s\S]*?engine_seek\(target\);/,
	'an absolute seek names the film second to the engine');
like($run, qr/var target = Math\.max\(0, Math\.min\(duration, duration \* \(percent \/ 100\)\)\);[\s\S]*?engine_seek\(target\);/,
	'and so does a percent seek');
like($run, qr/var target = Math\.max\(0, Math\.min\(duration, \(clock\.currentTime \|\| 0\) - program \+ delta\)\);/,
	'a relative seek works in film time');
like($state, qr/var duration = \(typeof musicVideoDuration == 'function' && musicVideoDuration\(\)\)/,
	'the controller state reports the probe length');
like($seek_by, qr/if \(typeof musicVideoPrimary == \x27function\x27 && musicVideoPrimary\(\) && typeof musicVideoMseSeek == \x27function\x27\) \{[\s\S]*?musicVideoMseSeek\(target\);/,
	'the wheel scrub drives the engine with the intended second too');
like($js, qr/\$\(document\)\.on\('wheel', '\.music_seek'[\s\S]*?var dur = \(typeof musicVideoDuration == 'function' && musicVideoDuration\(\)\)[\s\S]*?if \(!amount \|\| !el \|\| !\(dur > 0\)\) \{ return; \}/,
	'the wheel over the seek bar accepts the probe length instead of Infinity');
like($js, qr/var duration = \(typeof musicVideoDuration == 'function' && musicVideoDuration\(\)\)\s*\n\s*\|\| \(\(clock_el && isFinite\(clock_el\.duration\)\)/,
	'the player cache reports the probe length for a controller');
like($js, qr/if \(primary && program > 0\) \{ at = Math\.max\(0, at - program\); \}/,
	'and saves the playing file time after a gapless handoff');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 15 unless length $node;
	skip 'the seek functions were not found', 15
		unless defined $run && defined $state && defined $seek_by;

	my $code = "var tree = { current_track:'k', songs:[{file:'/movies/x.avi', type:'video'}], sound:{ currentTime:0, duration:0, state:1 } };\n"
		. "var clockEl = null, DURATION = 0, PROGRAM = 0, ENGINE = true;\n"
		. "var calls = { engine:[], remote:[], saved:0 };\n"
		. "var musicSeekTarget = null, musicSeekRaf = 0;\n"
		. "function musicTransportReady() { return true; }\n"
		. "function musicVideoClockEl() { return clockEl; }\n"
		. "function musicVideoDuration() { return DURATION; }\n"
		. "function musicVideoProgramStart() { return PROGRAM; }\n"
		. "function musicVideoPrimary() { return ENGINE; }\n"
		. "function musicVideoMseSeek(t) { calls.engine.push(t); }\n"
		. "function remoteTrackToggle(d) { calls.remote.push(d.seek); }\n"
		. "function playerCacheSaver() { calls.saved++; }\n"
		. "function musicPlayToggleLocal() {}\n"
		. "function nextTrack() {} function prevTrack() {}\n"
		. "function jawnosPlayIcon() { return ''; }\n"
		. "function numeral() { return { format:function() { return ''; } }; }\n"
		. "function requestAnimationFrame(fn) { fn(); return 1; }\n"
		. "function \$() { return { attr:function() { return 'video'; }, text:function() { return this; }, val:function() { return this; } }; }\n"
		. $run . "\n" . $state . "\n" . $seek_by . "\n"
		. "function reset(at, probe, program) {\n"
		. "  clockEl = { currentTime: at, duration: Infinity, paused:false, ended:false };\n"
		. "  DURATION = probe; PROGRAM = program || 0; ENGINE = true;\n"
		. "  calls = { engine:[], remote:[], saved:0 };\n"
		. "  musicSeekTarget = null; musicSeekRaf = 0;\n"
		. "  return clockEl;\n"
		. "}\n"
		. "function seekTransport(at, probe, program, action, opts) {\n"
		. "  reset(at, probe, program);\n"
		. "  var ok = musicTransportRun(action, opts);\n"
		. "  return { ok: ok, at: clockEl.currentTime, engine: calls.engine.slice(), remote: calls.remote.slice() };\n"
		. "}\n"
		. "function scrub(at, probe, program, seconds) {\n"
		. "  reset(at, probe, program);\n"
		. "  musicSeekBy(seconds);\n"
		. "  return { at: clockEl.currentTime, engine: calls.engine.slice() };\n"
		. "}\n"
		. "function state(at, probe, program) {\n"
		. "  reset(at, probe, program);\n"
		. "  return musicTransportStateLocal();\n"
		. "}\n"
		. "console.log(JSON.stringify({\n"
		. "  time: seekTransport(600, 5400, 0, 'seek_time', { time: 3000 }),\n"
		. "  unknown: seekTransport(600, 0, 0, 'seek_time', { time: 3000 }),\n"
		. "  percent: seekTransport(600, 5400, 0, 'seek_percent', { percent: 50 }),\n"
		. "  delta: seekTransport(600, 5400, 0, 'seek_delta', { delta: 30 }),\n"
		. "  handed: seekTransport(2000, 5400, 1000, 'seek_time', { time: 2000 }),\n"
		. "  scrub: scrub(600, 5400, 0, 30),\n"
		. "  scrub_handed: scrub(1600, 5400, 1000, 30),\n"
		. "  state_plain: state(600, 5400, 0),\n"
		. "  state_handed: state(2000, 5400, 1000)\n"
		. "}));\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/engine-seek.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	my $got = eval { decode_json($out[0] // '') } || {};
	if (!%{$got}) { diag("node said: $_") for @out; }

	is($got->{'time'}{'ok'}, 1, 'an absolute seek is accepted on the engine picture');
	is($got->{'time'}{'at'}, 3000, 'and moves the overlay to the asked-for second');
	is_deeply($got->{'time'}{'engine'}, [3000], 'and tells the engine that same second');
	is($got->{'unknown'}{'ok'}, 1, 'an absolute seek works when the probe has no length');
	is_deeply($got->{'unknown'}{'engine'}, [3000], 'and still names the asked-for second');
	is_deeply($got->{'percent'}{'engine'}, [2700], 'a 50% seek uses the probe length');
	is_deeply($got->{'delta'}{'engine'}, [630], 'a +30s seek moves from the current second');
	is_deeply($got->{'handed'}{'engine'}, [2000],
		'a gapless handoff offset does not leak into the engine target');
	is($got->{'handed'}{'at'}, 3000, 'while the stream clock carries the offset');
	is_deeply($got->{'scrub'}{'engine'}, [630], 'a wheel scrub reaches the engine');
	is_deeply($got->{'scrub_handed'}{'engine'}, [630], 'a scrub after a handoff names film time');
	is($got->{'scrub_handed'}{'at'}, 1630, 'and moves the stream clock by the offset');
	is($got->{'state_plain'}{'duration'}, 5400, 'the state reports the probe length');
	is($got->{'state_plain'}{'currentTime'}, 600, 'and the film second');
	is($got->{'state_handed'}{'currentTime'}, 1000, 'a handoff is taken off the state clock');
}

done_testing();

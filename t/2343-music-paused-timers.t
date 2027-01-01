# tests-for: public/js/music.js
# covers:    a paused Music window does not pay the full 1 s display tick every
#            second (the paused cadence is 4 s and resets on resume), and a
#            paused native video run keeps the state heartbeat without forcing
#            the geometry walk on every 3 s poll once its rect was sent.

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
my $js = read_file("$root/public/js/music.js");

like($js, qr/var MUSIC_DISPLAY_PAUSED_MS = 4000;/, 'the paused display tick has a slow cadence');
like($js, qr/function musicDisplayPausedTickSkip\(state, paused, now\)/,
	'a paused track decides whether this display tick may be skipped');
like($js, qr/if \(musicDisplayPausedTickSkip\(display_tick_state, !musicWindowAnyPlaying\(\), Date\.now\(\)\)\) \{ return; \}/,
	'the 1 s display interval skips its heavy DOM walk while no Music window is playing');
like($js, qr/function musicNativeVideoPaused\(\)/,
	'a paused native video run is recognised from its clock or media element');
like($js, qr/if \(!\(musicNativeVideoPaused\(\) && nv\.rect_key\)\) \{ musicNativeVideoSync\(true\); \}/,
	'the 3 s native state poll skips the forced geometry walk while paused after its rect landed');

my $node = (grep { -x $_ } map { "$_/node" } split /:/, ($ENV{PATH} || ''))[0];
SKIP: {
	skip 'node is needed to play the paused display cadence', 8 unless $node;
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/var MUSIC_DISPLAY_PAUSED_MS = 4000;[\s\S]*?function musicDisplayPausedTickSkip\(state, paused, now\) \{[\s\S]*?\n\t\}/);
if (!m) { console.log('FAIL helper missing'); process.exit(1); }
eval(m[0]);
let bad = 0;
function check(ok, name) { if (!ok) { bad++; console.log('FAIL ' + name); } }
const state = { paused_at: 0 };
check(musicDisplayPausedTickSkip(state, false, 9000) === false, 'a playing tick always runs');
check(state.paused_at === 0, 'a playing tick keeps no pause stamp');
check(musicDisplayPausedTickSkip(state, true, 10000) === false, 'the first paused tick runs');
check(state.paused_at === 10000, 'the first paused tick sets the stamp');
check(musicDisplayPausedTickSkip(state, true, 11000) === true, 'the next paused tick is skipped');
check(musicDisplayPausedTickSkip(state, true, 13999) === true, 'paused ticks stay skipped before 4 s');
check(musicDisplayPausedTickSkip(state, true, 14000) === false, 'the paused tick at 4 s runs again');
check(musicDisplayPausedTickSkip(state, false, 15000) === false && state.paused_at === 0, 'resuming resets the paused cadence');
console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/music.js 2>&1`;
	is($? >> 8, 0, 'the paused display tick is slowed and resets on resume');
}

done_testing();

# tests-for: public/js/music.js templates/apps/video/script.html.ep
# covers:    A long pause on an engine-primary film (AVI/MPG and the like).
#            The chrome's elapsed/total readout used to be painted only by the
#            interval armed in the element's `playing` event, so a version-bump
#            reload that restored a paused film left the two spans empty while
#            the seek bar (drawn by the player bar's own always-on tick) already
#            showed the saved second. Both ticks now share
#            musicProgressReadoutPaint. A resumed run that never anchored can
#            reach the engine (resume is no longer gated on `anchored`), and a
#            run that is anchored but has no picture (a relay that died during
#            the pause) is rebuilt at the paused second instead of leaving a
#            black cover under subtitles that keep advancing.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json encode_json);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");
my $tick = read_file("$root/templates/apps/video/script.html.ep");

# --- the chrome readout is painted from the always-on bar tick ---------------
like($js, qr/function musicProgressReadoutPaint\(clock, duration\)/,
	'the readout has its own paint function');
like($js, qr/musicTextIfChanged\(mse_pick\('#elapsed_progress'\), numeral\(cursor\)\.format\('00:00:00'\)\);/,
	'it writes the elapsed second');
like($js, qr/musicTextIfChanged\(mse_pick\('#total_progress'\), numeral\(total\)\.format\('00:00:00'\)\);/,
	'it writes the total');
like($js, qr/if \(typeof musicRemoteTarget == 'function' && musicRemoteTarget\(\)\) \{ return; \}/,
	'a remote-controlled player keeps its own peer-painted clock');
like($js, qr/if \(!\(node && node\.jawnosScrubbing\)\) \{/,
	'a hand on the seek bar owns the elapsed readout');
like($js, qr/musicProgressReadoutPaint\(clock, display_duration\);/,
	'the playing interval paints through it');
like($tick, qr/musicProgressReadoutPaint\(bar_clock, bar_dur\);/,
	'the player bar tick paints through it too, so a paused restore is never blank');
like($js, qr/var cursor = \(isFinite\(clock\.currentTime\) \? clock\.currentTime : 0\)/,
	'the film second is read from the picture-owning element');
like($js, qr/\- \(\(typeof musicVideoProgramStart == 'function'\) \? musicVideoProgramStart\(\) : 0\);/,
	'and a gapless handoff is taken off the stream clock');

# --- a play wakes a run that never anchored ---------------------------------
like($js, qr/function musicVideoMsePictureStale\(\)/, 'there is a stale-picture test');
like($js, qr/if \(m\.awaiting \|\| m\.reconnect_timer \|\| !m\.anchored\) \{ return false; \}/,
	'a run still anchoring, or one already reconnecting, is not stale');
like($js, qr/if \(\(m\.overlay\.readyState \|\| 0\) < 2\) \{ return true; \}/,
	'an anchored run with no decodable frame is stale');
like($js, qr/return !buffered \|\| buffered\.length === 0;/,
	'and so is one whose buffer was dropped');
like($js, qr/if \(action == 'pause' && !forced && \(m\.awaiting \|\| !m\.anchored\)\) \{ return; \}/,
	'a pause still waits for the anchor, but a resume reaches the engine');
like($js, qr/var stale = \(typeof musicVideoMsePictureStale == 'function' && musicVideoMsePictureStale\(\)\);/,
	'the overlay play asks the stale test once');
like($js, qr/if \(stale\) \{ musicVideoMseReconnect\(\); \}/,
	'and rebuilds a run that has no picture');
like($js, qr/if \(m\.anchoring \|\| m\.overlay\.seeking\) \{ return false; \}/,
	'the anchor\'s own prime is not a stale picture');
like($js, qr/if \(m\.anchoring\) \{ return; \}/,
	'and its prime seek sends no engine seek');
like($js, qr/if \(m\.awaiting \|\| m\.reconnect_timer\) \{\s*if \(user_pause\)/,
	'a reset\'s own pause does not clear the play intent');

# --- the two pure pieces, run in node --------------------------------------
my ($transport) = $js =~ /(function musicVideoMseTransport\(action, forced\)\s*\{.*?\n\})/s;
my ($stale)     = $js =~ /(function musicVideoMsePictureStale\(\)\s*\{.*?\n\})/s;
ok(defined $transport, 'the transport function is found');
ok(defined $stale, 'the stale test is found');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 2 unless length $node;
	skip 'the pure functions were not found', 2 unless defined $transport && defined $stale;

	my $code = "var music_video_mse = null;\n"
		. "var sent = [];\n"
		. "function musicVideoMseControl(action) { sent.push(action); }\n"
		. $transport . "\n"
		. $stale . "\n"
		. "function run(state, action) { music_video_mse = state; sent = []; if (action) { musicVideoMseTransport(action); } return sent.slice(); }\n"
		. "function run_forced(state, action) { music_video_mse = state; sent = []; if (action) { musicVideoMseTransport(action, true); } return sent.slice(); }\n"
		. "function stale(state) { music_video_mse = state; return musicVideoMsePictureStale(); }\n"
		. "var base = { active:true, started:true, awaiting:false, anchored:true, reconnect_timer:null, overlay:{ currentTime:12.5, readyState:3, buffered:{ length:1 } } };\n"
		. "var unanchored = Object.assign({}, base, { anchored:false });\n"
		. "var awaiting = Object.assign({}, base, { awaiting:true });\n"
		. "var reconnecting = Object.assign({}, base, { reconnect_timer:1 });\n"
		. "var anchoring = Object.assign({}, base, { anchoring:true });\n"
		. "var seeking = Object.assign({}, base, { overlay:Object.assign({}, base.overlay, { seeking:true }) });\n"
		. "var no_frame = Object.assign({}, base, { overlay:{ currentTime:12.5, readyState:1, buffered:{ length:1 } } });\n"
		. "var no_buffer = Object.assign({}, base, { overlay:{ currentTime:12.5, readyState:3, buffered:{ length:0 } } });\n"
		. "console.log(JSON.stringify({\n"
		. "\tresume_before_anchor: run(unanchored, 'resume'),\n"
		. "\tpause_before_anchor: run(unanchored, 'pause'),\n"
		. "\tpause_anchored: run(base, 'pause'),\n"
		. "\tpause_before_anchor_forced: run_forced(unanchored, 'pause'),\n"
		. "\tpause_awaiting: run(awaiting, 'pause'),\n"
		. "\tpause_awaiting_forced: run_forced(awaiting, 'pause'),\n"
		. "\tresume_awaiting: run(awaiting, 'resume'),\n"
		. "\tresume_anchored: run(base, 'resume'),\n"
		. "\tstale_healthy: stale(base),\n"
		. "\tstale_unanchored: stale(unanchored),\n"
		. "\tstale_awaiting: stale(awaiting),\n"
		. "\tstale_reconnecting: stale(reconnecting),\n"
		. "\tstale_no_frame: stale(no_frame),\n"
		. "\tstale_no_buffer: stale(no_buffer),\n"
		. "\tstale_anchoring: stale(anchoring),\n"
		. "\tstale_seeking: stale(seeking)\n"
		. "}));\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/pause-readout.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	my $got = eval { decode_json($out[0] // '') } || {};
	is_deeply($got->{'resume_before_anchor'}, ['resume'],
		'a resume reaches a run that has not drawn a frame');
	is_deeply($got->{'pause_before_anchor'}, [],
		'while the anchor\'s own pause is still held back');
	is_deeply($got->{'pause_anchored'}, ['pause'], 'a settled run still takes a pause');
	is_deeply($got->{'pause_before_anchor_forced'}, ['pause'], 'a person\'s pause reaches a run that has not drawn a frame');
	is_deeply($got->{'pause_awaiting'}, [], 'while an automatic pause during a rebuild is still held back');
	is_deeply($got->{'pause_awaiting_forced'}, ['pause'], 'and a person\'s pause during a rebuild idles the engine');
	is_deeply($got->{'resume_awaiting'}, ['resume'], 'a resume reaches a run awaiting a fresh stream');
	is_deeply($got->{'resume_anchored'}, ['resume'], 'and a resume');
	ok(!$got->{'stale_healthy'}, 'a healthy anchored run is not stale');
	ok(!$got->{'stale_unanchored'}, 'a run still anchoring is not stale');
	ok(!$got->{'stale_awaiting'}, 'a run awaiting a fresh stream is not stale');
	ok(!$got->{'stale_reconnecting'}, 'nor one already reconnecting');
	ok($got->{'stale_no_frame'}, 'an anchored run with no frame is stale');
	ok($got->{'stale_no_buffer'}, 'and an empty buffer is stale');
	ok(!$got->{'stale_anchoring'}, 'an anchor\'s own play is not stale');
	ok(!$got->{'stale_seeking'}, 'nor a prime seek still in flight');
}

done_testing();

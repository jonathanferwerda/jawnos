# tests-for: public/js/music.js perl/Music/04_music_websockets.pl engine/crates/jawn-video/src/serve.rs
# covers:    The Music stream's wall-clock read-ahead. A browser-audio Music run
#            asks the engine for a few seconds of lead (the plan's
#            `readahead_ms`), so a busy box or a slow encode drains the buffer
#            instead of the picture. A live effect change must flush that lead:
#            the route seeks in place at the live second with the new chain,
#            announces a fresh stream marked `flush`, and the browser treats it
#            as a seek (no sound hold). An audio-engine run keeps no lead
#            because its master clock is the sound. Static checks; the client
#            harness is t/535 and the engine's unit tests are in serve.rs.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root   = "$FindBin::Bin/..";
my $js     = read_file("$root/public/js/music.js");
my $route  = read_file("$root/perl/Music/04_music_websockets.pl");
my $engine = read_file("$root/engine/crates/jawn-video/src/serve.rs");

# --- the route asks for the lead only when the browser carries the sound ---
like($route, qr/our \$music_video_readahead_ms = 5000;/, 'a Music read-ahead is defined');
like($route,
	qr/\$plan->\{'readahead_ms'\} = \$plan->\{'mux_audio'\} \? \$music_video_readahead_ms : 0;/,
	'the plan carries it only for the browser-audio stream');
like($route,
	qr/\$plan->\{'mux_audio'\} = \(\$st->\{'audio_engine'\} && \$st->\{'audio_started'\}\) \? 0 : 1;/,
	'and the muxed path is the one without an audio master');

# --- a live effect change flushes the lead ---
like($route, qr/\$seek_in_place->\(\$st->\{'time'\}, \{ flush => 1 \}\)/,
	'a live replan seeks in place at the live second');
like($route, qr/\$reply->\(\{ type => 'replanned', rebind => 0, flush => 1 \}\)/,
	'and the reply marks the flush');
like($route, qr/\$st->\{'audio_muxed'\} && \$music_video_readahead_ms > 0/,
	'only a read-ahead run flushes');
like($route, qr/\$begin->\(\$st->\{'time'\}\);\n\t\t\t\t\treturn;/,
	'a failed in-place flush rebuilds the run');
like($route, qr/\$frame\{'flush'\} = 1 if \$opts->\{'flush'\};/,
	'the announced stream carries the flush marker');

# --- the browser treats a flush like a seek, not a hold ---
like($js, qr/var was_seek = !!m\.seek_pending \|\| !!d\.flush;/,
	'a flush stream is a seek for the sound-hold rule');
like($js, qr/if \(d\.flush\) \{ return; \}/,
	'a flush replan leaves the fresh stream to rebase the run');

# --- the engine paces ahead of the wall clock ---
like($engine, qr/fn readahead_deadline\(now: Instant, readahead: Duration\) -> Instant/,
	'there is a read-ahead deadline helper');
like($engine, qr/const MAX_READAHEAD_MS: u64 = 12_000;/, 'the lead is bounded');
like($engine, qr/fn parse_readahead_ms\(plan: &Map<String, Value>\) -> Result<u64, String>/,
	'the plan reads the lead');
like($engine, qr/readahead_ms: u64,/, 'the shared state carries it');
like($engine, qr/Duration::from_millis\(inner\.readahead_ms\)/, 'the worker reads it');
like($engine, qr/deadline = readahead_deadline\(Instant::now\(\), readahead\);/,
	'and starts the wall clock in the past by the lead');
like($engine, qr/"readahead_ms": inner\.readahead_ms,/, 'status reports it');

# --- a clean end is not the lost-relay error --------------------------------
like($route, qr/\$reply->\(\{ type => 'end' \}\)/, 'a finished worker sends an end frame');
like($route, qr/!\$status->\{'running'\}\s*\n\s*&& !\(defined \$status->\{'last_error'\}/,
	'the end is told from an error by the status');
like($js, qr/if \(d\.type == 'end'\) \{/, 'the browser handles the end frame');
like($js, qr/musicVideoMseEndStream\(\);/, 'and ends the source to play the tail out');

# --- the seek clock clears outlast seek application -------------------------
like($route, qr/\$st->\{'clear_left'\} = 50;/,
	'the seek clock-clear window is ten seconds');
like($route, qr/\$schedule_clears->\(\$gen\);/,
	'scheduled clears (not one clear) unpin the master after a seek');
unlike($route, qr/A fresh fragment means the seek's clears reached the worker/,
	'a fragment arriving does not stop the clears (it may precede the seek)');

done_testing();

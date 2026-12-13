# tests-for: public/js/music.js
# covers:    The engine MSE overlay's socket closes mid-play when the manager's
#            Hypnotoad worker recycles (every few minutes) or the engine
#            restarts. Instead of stopping the overlay (the long-watch freeze),
#            musicVideoMseReconnect clears the stale target, resets the source,
#            and reconnects so the fresh hello re-anchors at the sound's present
#            second. Bounded retries; an ended or paused player still releases.
#            Static checks; the harness is t/535.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");

like($js, qr/function musicVideoMseReconnect\(\)/, 'there is a reconnect helper');
like($js, qr/ws\.onerror = function\(\) \{ if \(m\.ws === ws\) \{ m\.ws = null; musicVideoMseReconnect\(\); \}/,
	'an error reconnects instead of stopping');
like($js, qr/ws\.onclose = function\(\) \{ if \(m\.ws === ws\) \{ m\.ws = null; musicVideoMseReconnect\(\); \}/,
	'a close reconnects instead of stopping');
like($js, qr/if \(d\.type == 'error'\) \{[\s\S]{0,300}?musicVideoMseReconnect\(\);/,
	'a stream error reconnects instead of stopping');
like($js, qr/musicVideoMseLog\('error ' \+ \(d\.error \|\| ''\)\)/,
	'the relay error sentence is beaconed to mse.log before reconnecting');
like($js, qr/if \(m\.reconnect_attempts > 12\) \{ musicVideoMseStop\(\); return; \}/,
	'the retry budget is bounded');
like($js, qr/m\.anchored = true;\s*\n(?:.*\n){0,3}?\s*m\.reconnect_attempts = 0;/,
	'only an anchored (healthy) run refills the budget');
like($js, qr/var was_seek = !!m\.seek_pending \|\| !!d\.flush;[\s\S]{0,900}?m\.awaiting = false;/,
	'the stream announcement itself no longer resets the budget (no infinite reconnect loop)');
like($js, qr/if \(v\.paused && !music_video_want_play\) \{ musicVideoMseStop\(\); return; \}/,
	'a paused player still releases the overlay');
like($js, qr/m\.seek_target = null;\s*\n\s*m\.seek_pending = false;/, 'the reconnect drops a stale seek target');
like($js, qr/function musicVideoMseMaybeEnd\(\)/, 'a reconnect keeps a pending engine end until the fresh source is ready');
like($js, qr/m\.end_pending = false;\s*\n\s*m\.end_advanced = false;\s*\n\s*m\.end_last = 0;\s*\n\s*if \(m\.end_timer != null\) \{ try \{ clearTimeout\(m\.end_timer\); \} catch \(e\) \{\} m\.end_timer = null; \}/,
	'a reconnect reset clears the end state and its fallback timer');
like($js, qr/musicVideoMseEndArm\(\)/, 'and a real end still arms the fallback advance');

done_testing();

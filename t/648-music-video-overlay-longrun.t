# tests-for: public/js/music.js
# covers:    The engine MSE overlay's long-run health. A live engine stream never
#            ends, so its SourceBuffer is pruned to MUSIC_MSE_KEEP seconds of
#            played picture before the browser's media quota is reached (the
#            black stall then freeze of a long watch), and a picture that stops
#            moving while the sound plays is reconnected to the sound's second
#            rather than left frozen. Static checks; the wire is exercised in
#            t/535 and the live run in the Qt WebEngine.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");

like($js, qr/var MUSIC_MSE_KEEP = 60;/, 'the buffer keeps a bounded tail');
like($js, qr/var MUSIC_MSE_STALL_MS = 4000;/, 'a stall limit is defined');
like($js, qr/function musicVideoMsePrune\(\)/, 'there is a prune step');
like($js, qr/m\.sb\.remove\(start, keepFrom\)/, 'it removes the played tail');
like($js, qr/if \(keepFrom <= start \+ 1\) \{ return; \}/, 'and only once a real span is old');
like($js, qr/musicVideoMsePrune\(\);/, 'the append path runs the prune');
like($js, qr/function musicVideoMseStallCheck\(\)/, 'there is a stall watchdog');
like($js, qr/musicVideoMseStop\(\);\s*\n\s*musicVideoMseStart\(\);/, 'a frozen picture is reconnected at the sound');
like($js, qr/h\.timeupdate = function\(\) \{ musicVideoMseSync\(false\); musicVideoMseStallCheck\(\); \};/,
	'timeupdate runs the watchdog');
like($js, qr/m\.pruning = false;/, 'a prune in flight is tracked');

like($js, qr/var MUSIC_MSE_QUEUE_MAX = 120;/, 'the pending fragment queue is bounded');
like($js, qr/if \(m\.queue\.length > MUSIC_MSE_QUEUE_MAX\) \{/, 'a queue that deep drops the run');
like($js, qr/m\.queue = \[\];\s*\n\s*musicVideoMseStop\(\);\s*\n\s*musicVideoMseStart\(at\);/,
	'and reconnects at the sound instead of growing until the renderer is killed');
like($js, qr/var DELAY = 3000;/, 'the montage poll backs off');
like($js, qr/if \(document\.hidden\) \{ again\(folder\); return; \}/, 'and pauses while the page is hidden');

like($js, qr/function musicVideoMseStart\(resume_at\)/, 'a restart carries the playhead');
like($js, qr/m\.resume_at = resume_at;/, 'into the fresh run');
like($js, qr/: \(m\.resume_at != null \? m\.resume_at : at\);/, 'and the hello prefers it');
like($js, qr/musicVideoMseStart\(ovt\);/, 'a stall restart resumes at the picture');
like($js, qr/musicVideoMseStart\(at\);/, 'a deep-queue restart resumes too');

done_testing();

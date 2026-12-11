# tests-for: templates/apps/video/script.html.ep public/js/music.js
# covers:    The player bar's seek commits once, on release. A press marks the
#            input scrubbing so the 1 s tick (and, for a peer's player, the
#            remote state poll) leave its thumb alone; a drag no longer snaps
#            back to the element's old currentTime between pointer moves. The
#            release, or the change that trails it, moves the element or sends
#            one seek_percent; the keyboard is still a live commit and a
#            focused slider is never overwritten.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $script = read_file("$FindBin::Bin/../templates/apps/video/script.html.ep");
my $music  = read_file("$FindBin::Bin/../public/js/music.js");

# --- the tick leaves a bar in use alone ------------------------------------
like($script, qr/var bar_node = document\.getElementById\(bar_miss \+ '_position'\);/,
	'the tick resolves the seek input to a node it can inspect');
like($script, qr/var bar_scrubbing = bar_node && bar_node\.jawnosScrubbing;/,
	'and reads the scrub state off it');
like($script, qr/if \(!bar_scrubbing && !bar_holds\) \{/,
	'the tick does not write the bar while it is being scrubbed or a seek is in flight');
like($script, qr/var bar_focused = bar_node && bar_node === document\.activeElement;/,
	'and knows when the keyboard owns the slider');
like($script, qr/if \(!bar_focused\) \{ \$\('#' \+ bar_miss \+ '_position'\)\.val\(/,
	'so it does not overwrite a focused slider');

# --- a press starts a scrub, a release commits once ------------------------
like($script, qr/'onpointerdown' in window/,
	'pointer events are used when the engine has them');
like($script, qr/this\.jawnosScrubbing = true;/,
	'a press marks the input as scrubbing');
like($script, qr/el\.jawnosScrubbing = false;/,
	'a release clears it');
like($script, qr/function <%= \$miss %>SeekRelease\(el\) \{[\s\S]*?el\.jawnosScrubbing = false;[\s\S]*?<%= \$miss %>SeekCommit\(el\);/,
	'the release clears the scrub and commits once');
like($script, qr/vidOn\('change', '#<%= \$miss %>_position'[\s\S]*?<%= \$miss %>SeekCommit\(this\);/,
	'a keyboard change commits too');
like($script, qr/vidOn\('input', '#<%= \$miss %>_position'[\s\S]*?if \(!this\.jawnosScrubbing\) \{ <%= \$miss %>SeekCommit\(this\); \}/,
	'and a keyboard input step commits, but a drag does not');
like($script, qr/v\.currentTime = \(dur \* \(percent \/ 100\)\);/,
	'the commit moves the element to the dragged position');
like($script, qr/<%= \$miss %>SeekClock\(this\);/,
	'the readout follows the finger during the drag');

# --- the old multi-event handler is gone -----------------------------------
unlike($script, qr/vidOn\('change mousedown mouseup touchmove click'/,
	'the seek is not bound to every pointer event as one gesture any more');
unlike($script, qr/e\.type == 'mousemove'/,
	'the dead mousemove branch is gone');

# --- the remote poll does not fight the hand -------------------------------
my ($paint) = $music =~ /(function musicRemoteProgressPaint\(\) \{.*?\n\})/s;
ok($paint, 'musicRemoteProgressPaint is readable as a hunk');
like($paint, qr/var scrubbing = !!\(node && node\.jawnosScrubbing\);/,
	'the remote paint reads the scrub state');
like($paint, qr/var busy = scrubbing \|\| \(node && node === document\.activeElement\);/,
	'and the keyboard focus');
like($paint, qr/if \(bar\.length && duration > 0 && !busy\) \{/,
	'so it leaves the slider alone while it is in use');
like($paint, qr/if \(!scrubbing\) \{/,
	'while its clock may still follow a keyboard seek');

# --- the peer is told exactly once, on commit ------------------------------
like($script, qr/typeof musicRemoteTarget === 'function' && musicRemoteTarget\(\)[\s\S]*?seek_percent[\s\S]*?musicRemoteSeekPercent\(percent\)/,
	'a remote seek still sends one seek_percent, from the commit');

# --- the engine-primary clock takes the intended second --------------------
# On a live MSE stream writing an unbuffered target clamps currentTime, so the
# seek paths hand the engine the intended second instead of reading it back.
like($script, qr/if \(typeof musicVideoPrimary == 'function' && musicVideoPrimary\(\) && typeof musicVideoMseSeek == 'function'\)/,
	'each seek path drives the engine only when the overlay is the clock');
like($script, qr/musicVideoMseSeek\(seconds\);/, 'SeekTo hands the engine its intended second');
like($script, qr/musicVideoMseSeek\(dur \* \(percent \/ 100\)\);/, 'the commit hands the engine the intended second too');
like($script, qr/var base = \(<%= \$miss %>ScrubValue == null\) \? \(clock\.currentTime \|\| 0\)/,
	'the scrub reads its base from the clock element, not the parked #video');

done_testing();

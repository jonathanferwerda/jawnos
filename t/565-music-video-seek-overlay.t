# tests-for: public/js/music.js
# covers:    The engine picture (muted overlay) beside the browser's sound
#            survives a seek. A seek marks `seek_pending`; the seek's `stream`
#            reply does not pause #video to "hold" for the anchor (the engine is
#            restarting at the new second, and holding hangs the seek or lets the
#            hold watchdog tear the overlay down); and a non-primary anchor
#            places the picture at the sound's own second when that second is
#            already inside the freshly buffered range, instead of a frame or
#            two behind. Static checks; the wire itself is exercised in t/535.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");

# A seek marks the run, and the stream reply consumes it and skips the hold.
like($js, qr/m\.seek_pending = true;/, 'a seek marks seek_pending');
like($js, qr/var was_seek = !!m\.seek_pending \|\| !!d\.flush;/, 'the stream reply reads seek_pending and the flush marker');
like($js, qr/m\.seek_pending = false;/, 'and clears it once');
like($js, qr/m\.held = m\.resume && !m\.primary && !was_seek;/,
	'a seek reply does not hold (pause) the sound for the anchor');

# The non-primary anchor uses the sound's own buffered second.
like($js, qr/if \(!m\.primary && m\.original\) \{/,
	'the anchor inspects the browser sound when the overlay is not primary');
like($js, qr/if \(inside\) \{ t = snd; \}/,
	'and anchors the picture at the sound\'s own second');

done_testing();

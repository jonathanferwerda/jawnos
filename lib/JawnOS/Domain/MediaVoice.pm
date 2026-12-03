package subs;

# Media and documents: how many photos the house holds, what the last drawing
# was, and the next episode of a show. The fast path calls this before history,
# so a photo count is not read as a visit. A question it cannot answer from the
# house's own records returns undef and the Guide keeps the turn.
#
# The implementation lands in the wave-2 media task; this stub keeps the hook
# and the name index in place so that work is a module-local change.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub voice_media_answer($text, $meta = {}) {
	return undef;
}

1;

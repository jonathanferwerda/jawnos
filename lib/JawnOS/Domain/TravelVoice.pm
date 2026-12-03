package subs;

# Travel depth: the distance, nearest-place and named-moment questions the place
# resolver leaves for a later pass. The fast path calls this before weather and
# history, so "how far did I drive today" is not read as a visit. A question it
# cannot answer confidently returns undef and the Guide keeps the turn.
#
# The implementation lands in the wave-2 travel task; this stub keeps the hook
# and the name index in place so that work is a module-local change.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub voice_travel_answer($text, $meta = {}) {
	return undef;
}

1;

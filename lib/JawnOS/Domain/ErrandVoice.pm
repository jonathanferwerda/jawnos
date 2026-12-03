package subs;

# Wave 3, errands and the house: market needs, wish lists, reception, the
# clothesline, laundry and room state. The fast path calls this after the life
# resolver; no data or an ambiguous answer returns undef. The implementation
# lands in the wave-3 errand task; this stub keeps the hook and name index.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub voice_errand_answer($text, $meta = {}) {
	return undef;
}

1;

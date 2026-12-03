package subs;

# Wave 3, the world beyond the house: phone callbacks, travel branches,
# translation, the Guide's held work and memory, automation, the local agents,
# and an incoming-message trigger. The fast path calls this after the machine
# resolver; no data returns undef. The implementation lands in the wave-3 world
# task; this stub keeps the hook and name index.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub voice_world_answer($text, $meta = {}) {
	return undef;
}

1;

package subs;

# Wave 3, the machine: devices, folders/archive, backups, embedded boards, QA,
# security, network and dictation. The fast path calls this after the errand
# resolver; a question with no data returns undef. The implementation lands in
# the wave-3 machine task; this stub keeps the hook and name index.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub voice_machine_answer($text, $meta = {}) {
	return undef;
}

1;

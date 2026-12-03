package subs;

# Daily life: the world clock, adding a friend, paying a bill, what was bought
# at a shop, repeating the last answer, and bringing a window forward. These are
# small shapes that do not belong to one app family; the fast path calls them
# after recall and media and before weather/history. A shape it cannot answer
# confidently returns undef and the Guide keeps the turn.
#
# The implementation lands in the wave-2 daily task; this stub keeps the hook
# and the name index in place so that work is a module-local change.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub voice_daily_answer($text, $meta = {}) {
	return undef;
}

1;

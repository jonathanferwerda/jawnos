# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Part21.pm lib/JawnOS/Domain/Loader.pm
# covers:    A scroll is a sequence of viewports, not one screen. The watcher now
#            reads every snapshot the app's ring holds, oldest first, and the
#            transcript buffer splices a viewport on the run it shares with what
#            is stored: a scroll up puts older messages in front, a scroll down
#            appends, and a viewport with no overlap is appended rather than
#            reordered. Reading the sequence without the merge would have put
#            every scrolled-up line at the end, in the wrong order and twice.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "..\/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

subs::preload('accessibility_transcript_lines');
subs::preload('accessibility_transcript_merge');

# --- the shared cleaner ------------------------------------------------------

{
	my $lines = subs::accessibility_transcript_lines(
		"Back\nElise Dekker\n9:41\n42%\nhi\nhi\nAmazing\n",
		{ window_title => 'Elise Dekker', label => 'Messenger' },
	);
	is_deeply($lines, [ 'hi', 'Amazing' ],
		'chrome, the clock, the battery and repeated lines are dropped');
}

# --- splice on the shared run ------------------------------------------------

{
	my $down = subs::accessibility_transcript_merge(
		[ 'a', 'b', 'c' ], [ 'b', 'c', 'd', 'e' ]);
	is_deeply($down->{'added'}, [ 'd', 'e' ], 'scrolling down adds only the lines below');
	is($down->{'anchored'}, 1, 'the overlap is the anchor');
	is($down->{'newer'}, 1, 'the new lines are newer');
	is($down->{'transcript'}, "a\nb\nc\nd\ne", 'the stored order is kept');
}

{
	my $up = subs::accessibility_transcript_merge(
		[ 'c', 'd', 'e' ], [ 'a', 'b', 'c' ]);
	is_deeply($up->{'added'}, [ 'a', 'b' ], 'scrolling up adds only the lines above');
	is($up->{'older'}, 1, 'the new lines are older');
	is($up->{'transcript'}, "a\nb\nc\nd\ne", 'the older messages land in front, not at the end');
}

{
	my $jump = subs::accessibility_transcript_merge([ 'x' ], [ 'p', 'q' ]);
	is($jump->{'anchored'}, 0, 'a viewport with no overlap is not spliced');
	is_deeply($jump->{'added'}, [ 'p', 'q' ], 'everything unseen is added');
	is($jump->{'transcript'}, "x\np\nq", 'an unknown jump appends rather than reorders');
}

{
	my $first = subs::accessibility_transcript_merge([ 'a', 'b' ], [ 'b', 'c', 'd' ]);
	my $back = subs::accessibility_transcript_merge($first->{'transcript'}, [ 'b', 'c' ]);
	is_deeply($back->{'added'}, [], 'scrolling back over known lines adds nothing');
	is($back->{'transcript'}, "a\nb\nc\nd", 'and does not duplicate them');
	my $again = subs::accessibility_transcript_merge($back->{'transcript'}, [ 'c', 'd', 'e' ]);
	is($again->{'transcript'}, "a\nb\nc\nd\ne", 'a later scroll down continues from the tail');
}

{
	my $capped = subs::accessibility_transcript_merge(
		[ 'a', 'b', 'c' ], [ 'c', 'd', 'e' ], { max_lines => 3 });
	is($capped->{'transcript'}, "c\nd\ne", 'the buffer keeps the newest lines');
	is($capped->{'lines'}, 3, 'and reports how many it kept');
}

# --- the watcher asks for the sequence ---------------------------------------

my $root = root();
my $watcher = read_file("$root/lib/JawnOS/Manager/Part21.pm");
like($watcher, qr/'accessibility\.snapshots'/, 'the watcher asks the app for every stored snapshot');
like($watcher, qr/limit => 20/, 'up to twenty viewports per tick');
like($watcher, qr/\$mode eq 'transcript'/, 'only the transcript is read as a sequence');
like($watcher, qr/'accessibility\.snapshot', \{ package => \$package, mode => \$mode \}/,
	'the one-snapshot call stays as the fallback for an older app build');

my $ingest = read_file("$root/lib/JawnOS/Manager/Part18.pm");
like($ingest, qr/accessibility_transcript_merge/, 'ingest splices a viewport instead of appending it');

done_testing();

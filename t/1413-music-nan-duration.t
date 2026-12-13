# tests-for: public/js/music.js lib/JawnOS/Manager/Part01.pm
# covers: a player with no real length (the engine's parked element) must not
#         file a duration of "NaN" - the house read that as a one-millisecond
#         schedule and closed the appointment as it opened.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $music = read_file("$root/public/js/music.js");
my $part01 = read_file("$root/lib/JawnOS/Manager/Part01.pm");

my ($writer) = $music =~ /(function musicAppointmentWriter\(type,mute\) \{.*?\n\})/s;
ok($writer, 'the writer is found');
like($writer, qr/var duration = tree\.sound\.duration;\s*\n\s*if \(!\(typeof duration == 'number' && isFinite\(duration\)\)\) \{\s*\n\s*duration = \(typeof musicVideoDuration == 'function'\) \? musicVideoDuration\(\) : NaN;/,
	'a non-finite element duration is replaced by the engine\'s own length');
like($writer, qr/var duration_known = isFinite\(duration\);/,
	'and the writer knows whether a length is real');
like($writer, qr/unit: duration_known \? duration \+ 's' : '',/,
	'no unit is sent for an unknown length');
like($writer, qr/duration: duration_known \? '-' \+ duration \+ 's' : '',/,
	'no duration is sent for an unknown length, so no stop is scheduled');
like($writer, qr/total_time: duration_known \? duration : '',/,
	'and no total time is claimed');
unlike($writer, qr/unit: tree\.sound\.duration \+ 's'/, 'the raw NaN unit is gone');
unlike($writer, qr/duration: '-' \+ duration \+ 's'/, 'the raw NaN duration is gone');

my ($reader) = $part01 =~ /(sub duration_read \{.*?\n\})/s;
ok($reader, 'the duration reader is found');
like($reader, qr/return undef if \$spec =~ \/\(\?:nan\|inf\(\?:inity\)\?\)\/i;/,
	'the reader refuses NaN and Infinity outright, before the fallback turns them into 1');

my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");
like($part14, qr/my \$stop_timestamp = \(\$duration_readable && \$c->param\('duration'\) =~ \/\[a-zA-Z0-9\]\/\) \?/,
	'a start only schedules a stop from a length the reader understood');
like($part14, qr/if \(!\$duration_readable \|\| \(\$music_stop && !\$typed_duration\) \|\| \(\$live_stop && !\$typed_duration\)\) \{/,
	'a stop carrying an unreadable length, or any media stop, takes the live path');

done_testing();

# tests-for: lib/JawnOS.pm lib/JawnOS/Controller/ lib/JawnOS/Domain/File.pm lib/JawnOS/Domain/Format.pm lib/JawnOS/Manager.pm lib/JawnOS/Manager/ lib/JawnOS/Routes.pm lib/JawnOS/Routes/ perl/Manager.pl perl/Music.pl perl/Music/ perl/subroutines.pl
# suite: exclusive
# covers:    A music card draws a video only when its cached media info has a duration and a height, and its thumbnail is t...

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

# A music card draws a video only when its cached media info has a duration and
# a height, and its thumbnail is the poster that /file_open makes or serves.
#
# Two defects hid the posters for whole shows (Friends, Scrubs, Star Trek, That
# '70s Show):
#
#   1. file_media_information assigned the undef ffprobe format and then wrote
#      chapters into it, autovivifying { chapters => undef }. That is a truthy
#      hash, so Music.pl cached it as an answer and re-probed never again - the
#      card saw no duration and no height and fell back to the generic icon.
#   2. the sealed thumb path always seeked to 00:00:00.010, which is a fade or a
#      black frame on most encodes, so a generated poster could be blank.
#   3. Music passed terminal_name's shell-escaped path to file_media_information,
#      which now quotes the path itself. The two layers of escaping fought, so
#      every re-probe failed for any name with a space, a bracket or an
#      apostrophe - only a cache entry written before that quoting change still
#      worked, which is why some shows kept their posters and others never got
#      one at all.
#
# The rule is now: never cache a probe that answered nothing, treat an entry
# without the facts as a miss (so the old entries heal on the next render), and
# take a poster at a position that is actually past the fade.

my $video = music_source();
my $manager = manager_source();
my $subs = read_file("$FindBin::Bin/../perl/subroutines.pl");

# --- the poster position -----------------------------------------------------
is(subs::thumbnail_seek_position(5), '00:00:01.000', 'a short clip takes a frame at one second');
is(subs::thumbnail_seek_position(30), '00:00:12.000', 'a half-minute clip takes a frame at twelve seconds');
is(subs::thumbnail_seek_position(90), '00:01:01.000', 'a short episode takes a frame at a minute');
is(subs::thumbnail_seek_position(1300), '00:02:00.020', 'an episode takes a frame at two minutes');
is(subs::thumbnail_seek_position(undef), '00:00:01.000', 'an unknown duration still avoids the fade-in');
is(subs::thumbnail_seek_position('-4'), '00:00:01.000', 'a nonsense duration is treated as unknown');

# --- a failed probe is not an answer -----------------------------------------
my $missing = &subs::file_media_information({ type => 'video', f => '/nonexistent/thumb-test.mp4' });
ok(!$missing->{'info'} || !scalar keys %{$missing->{'info'}},
	'a video ffprobe cannot read yields no info hash to cache');

ok(subs::music_info_usable({ duration => '1300.9', height => 360 }), 'a duration and height is usable');
ok(subs::music_info_usable({ width => 640 }), 'a width alone is usable');
ok(subs::music_info_usable({ tags => { title => 'x' } }), 'non-empty tags are usable');
is(subs::music_info_usable({ chapters => undef, tags => {} }), 0, 'the old failed-probe shape is not usable');
is(subs::music_info_usable({ duration => '' }), 0, 'an empty duration is not usable');
is(subs::music_info_usable(undef), 0, 'no entry is not usable');
is(subs::music_info_usable('x'), 0, 'a scalar entry is not usable');

# --- Music.pl asks the rule and heals the old entries -------------------------
like($video, qr/if \(&subs::music_info_usable\(\$file_information->\{\$filename\}\)\)/,
	'the cached info is reused only when it is usable');
like($video, qr/delete \$file_information->\{\$filename\};/,
	'a failed probe is removed from the cache so the next render retries');

# --- the path is quoted once, by file_media_information -----------------------
like($video, qr/\$f = &subs::file_media_information\(\$f, \$filename\);/,
	'Music hands file_media_information the raw path');
unlike($video, qr/\$f = &subs::file_media_information\(\$f, &subs::terminal_name/,
	'Music no longer pre-escapes that path');
is(subs::shell_quote("/a b/c'd.mp4"), "'/a b/c'\\''d.mp4'",
	'one quoting pass survives spaces and an apostrophe');

# --- no thumbnail path still takes the fade-in frame -------------------------
unlike($manager, qr/-ss 00:00:00\.010/,
	'Manager.pl no longer takes every poster at ten milliseconds');
unlike($subs, qr/-ss 00:00:00\.010/,
	'subroutines.pl no longer takes a generated video poster at ten milliseconds');
like($manager, qr/&subs::thumbnail_seek_position\(/,
	'Manager.pl takes the poster at a frame past the fade');

# --- a media child cannot stop the request group -----------------------------
# The tree runs in a PTY and its prefork workers are background process groups
# there. An interactive ffmpeg that reads the inherited stdin raises SIGTTIN,
# whose default action stops the whole worker group: the web port goes silent
# until the master restarts the tree, and the same thumbnail is retried after
# every restart. The worker ignores the terminal job-control stops, and every
# request-path ffmpeg runs non-interactively so it never touches that stdin.
like($manager, qr/\$SIG\{TTIN\} = 'IGNORE';/, 'the request worker ignores SIGTTIN');
like($manager, qr/\$SIG\{TTOU\} = 'IGNORE';/, 'the request worker ignores SIGTTOU');
like($manager, qr/hook\(before_dispatch => sub \{\s*\$SIG\{TTIN\}/,
	'the ignores are installed per request, after the prefork worker reset');
my @ffmpeg = ($manager =~ /'ffmpeg ([^']*)'/g);
ok(scalar @ffmpeg, 'the manager still builds ffmpeg commands');
is(scalar(grep { $_ !~ /^-nostdin\b/ } @ffmpeg), 0, 'every request-path ffmpeg is non-interactive');
like($video, qr/\('ffmpeg', '-nostdin'/,
	'the video frame pump is non-interactive too');

# --- a media probe is bounded ------------------------------------------------
# A probe is a subprocess on a file a person chose. A wedged decoder or a
# network mount must not hold a request worker (and every request behind it)
# for ever, so file_media_information runs its ffprobe under an alarm.
my $filepm = read_file("$FindBin::Bin/../lib/JawnOS/Domain/File.pm");
like($filepm, qr/my \$probe_backtick = sub \{/, 'the media probes run through one bounded helper');
like($filepm, qr/alarm \$timeout;/, 'which arms an alarm');
like($filepm, qr/\$probe_backtick->\(\$command\)/, 'and every ffprobe uses it');

done_testing();

# tests-for: lib/JawnOS/Manager/Part03.pm lib/JawnOS/Manager/Part04.pm
# covers:    A music video's poster is extracted off the /file_open?thumb=ya
#           request path: a card with no cached poster is answered with a
#           placeholder at once and the ffmpeg | magick frame is taken in a
#           background child, so a slow or stuck decode on a 1 GB video can no
#           longer hold a worker or the browser's connections and starve /play.
#           A cached poster still serves, and image/audio/position paths keep
#           their inline extraction.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JawnOSTest;

# The Manager parts declare `package Manager` and reach `subs` at call time, so
# they load on their own once the harness has loaded subroutines.pl.
require(root() . '/lib/JawnOS/Manager/Part03.pm');
require(root() . '/lib/JawnOS/Manager/Part04.pm');

sub source { read_file(root() . '/' . $_[0]) }
my $part03 = source('lib/JawnOS/Manager/Part03.pm');
my $part04 = source('lib/JawnOS/Manager/Part04.pm');

# --- the request path --------------------------------------------------------
# A cached .thumbs poster is still read first, before anything is decoded, so a
# repeat view never reaches the background worker.
like($part04, qr/if \( -e \$tfile && !\$c->param\('position'\)\)\s*\{\s*\$data = read_file\(\$tfile\);/,
	'a cached poster is served from .thumbs before any generation');

# A video with no cached poster (and no hover position, no chapter) is answered
# with a placeholder and the extraction is scheduled, not run inline.
like($part04, qr/&\$video_poster_off_request_path\(\$tfile, \$command\);/,
	'the request schedules the video poster instead of running it');
like($part04, qr/&\$video_poster_off_request_path\(\$tfile, \$command\);[\s\S]{0,200}&thumb_placeholder\(\$c\);\s*return;/,
	'the card is answered with a placeholder at once');
like($part04, qr/\(\$ext \/\/ ''\) =~ \/\^\(\?:mp4\|m4v\|webm\|mpg\|mpeg\|mov\|mkv\|avi/,
	'only a video takes the off-request path');
like($part04, qr/\(\$file_data->\{'type'\} \/\/ ''\) eq 'video'/,
	'a file the appointment calls a video also takes it');

# The child runs the very pipeline the request used to run, and writes the cache
# a later request reads.
like($part04, qr/\$video_poster_off_request_path = sub \{/,
	'the off-request worker is defined');
like($part04, qr/my \$bytes = \$slot \? eval \{ &run_thumb_command\(\$command\) \} : undef;/,
	'the child runs the existing ffmpeg | magick command when it has the slot');
like($part04, qr/rename \$tmp, \$cache_file/,
	'the child writes the poster cache atomically');
like($part04, qr/&subs::subprocessor\(sub \{[\s\S]{0,3000}name => 'video poster'/,
	'the work is a background subprocessor');

# A marker keeps two requests from extracting the same frame twice.
like($part04, qr/sysopen\(\$fh, \$marker, O_CREAT \| O_EXCL \| O_WRONLY, 0600\)/,
	'a marker guards one extraction per cached poster');

# The old inline extraction stays for image/audio/position/chapter, unchanged.
like($part04, qr/\$data = &run_thumb_command\(\$command\) unless defined \$data && length \$data;/,
	'the image, audio and hover paths still run the command inline');

# The child cannot run forever: run_thumb_command keeps its bound, now a parameter
# so a request path can ask for a shorter one.
like($part03, qr/\$timeout = 20 unless defined \$timeout/, 'the command keeps a twenty-second default');
like($part03, qr/return undef if \$path =~ \/\\\.avi\(\?:\\\.enc\)\?\$\/i/,
	'an AVI skips the device bridge and uses ffmpeg');
like($part03, qr/alarm \$timeout;/, 'the command dies at its bound');

# --- the sealed path (the Music shelf's own file is a .webm.enc) ------------
# A sealed video thumb with no cached thumb shares the house's one-generation
# slot even without an appointment uuid, so a burst of cards cannot pin every
# worker.
like($part04, qr/my \$sealed_video_thumb = \(\$wants_thumb/,
	'a sealed video thumb is recognised by its extension');
like($part04, qr/if \(\$sealed_video_thumb/, 'and it takes the generation slot');
like($part04, qr/\$file =~ \/\\\.\(\?:mp4\|m4v\|webm\|mpg\|mpeg\|mov\|mkv\|avi/,
	'the sealed slot covers the video containers');
# The extraction is bounded and answers a placeholder when it cannot finish, so
# the request never hands back the raw decrypted bytes or waits out the full
# twenty seconds.
like($part04, qr/\$data = &run_thumb_command\(\$command2, 3\)/,
	'the sealed video frame gets a short bound');
like($part04, qr/alarm\(\$left > 1 \? int\(\$left\) : 1\);/,
	'the whole-file decrypt is bounded by the same budget');
like($part04, qr/&thumb_placeholder\(\$c\);\s*return;/,
	'no frame within the budget yields the placeholder');
# A poster child now serializes on the same one-generation slot as the request
# path, so a season of cards starts one ffmpeg, not one per card.
like($part04, qr/until \(\$slot \|\| \$waited >= 120\)/,
	'a poster child waits for the generation slot');
like($part04, qr/eval \{ utime undef, undef, \$marker \};/,
	'and keeps its claim fresh while waiting');
# A card that finds another worker storing the same appointment's thumb must
# not sleep in the request: the sleep held a prefork worker and the browser's
# connection, and a library of cards then timed out behind the first one.
like($part04, qr/Another worker is storing this appointment's thumbnail/,
	'a waiting card is answered, not slept');
unlike($part04, qr/sleep \.5;/, 'no thumbnail request sleeps in a loop');
like($part04, qr/close\(\$thumb_slot\) if \$thumb_slot;\s*\n\s*&thumb_placeholder\(\$c\);/,
	'and the generation slot is released before the placeholder');

# --- the command bound is real -----------------------------------------------
is(Manager::run_thumb_command("printf 'ok'"), 'ok', 'a fast command still returns its output');
is(Manager::run_thumb_command("printf 'ok'", 'abc'), 'ok', 'a nonsense timeout falls back to the default');

# --- the worker itself, with the command faked -------------------------------
# `subprocessor` and the command runner are faked so the test forks nothing and
# runs no ffmpeg; invoking the captured body runs what the child would.
my @scheduled;
my $ran = 0;
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::subprocessor = sub {
		my ($body, $params) = @_;
		push @scheduled, { body => $body, name => $params->{'name'} };
		return 1;
	};
	local *Manager::run_thumb_command = sub { $ran++; return "\x89PNG fake poster" };
	local *subs::random_string_creator = sub { 'abc123' };

	my $dir = tempdir(CLEANUP => 1);
	my $cache = "$dir/poster.png";
	my $command = 'ffmpeg -nostdin -ss 00:00:12.000 -i /v.mp4 -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';

	# No cached thumb: queue the child, do not run the command in the request.
	is($Manager::video_poster_off_request_path->($cache, $command), 1,
		'a video poster with no cached thumb is scheduled');
	is(scalar @scheduled, 1, 'exactly one background job is queued');
	is($ran, 0, 'the request did not run the twenty-second synchronous command');
	is($scheduled[0]->{'name'}, 'video poster', 'the job is named');

	# A second request while the marker stands does not queue a duplicate.
	is($Manager::video_poster_off_request_path->($cache, $command), 0,
		'a second request while an extraction is pending does not queue another');
	is(scalar @scheduled, 1, 'still only one job queued');
	is($ran, 0, 'and it still did not run the command inline');

	# The child runs the pipeline and writes the cache a later request serves.
	$scheduled[0]->{'body'}->();
	is($ran, 1, 'the child runs the ffmpeg | magick pipeline');
	is(read_file($cache), "\x89PNG fake poster", 'the child writes the poster cache');
	ok(!-e "$cache.lock", 'the child clears its marker');

	# A marker left by a killed child is reclaimed once it is old enough.
	my $stale = "$dir/stale.png";
	write_file("$stale.lock", '');
	my $old = time() - 120;
	utime($old, $old, "$stale.lock");
	is($Manager::video_poster_off_request_path->($stale, $command), 1,
		'an abandoned marker is reclaimed so the poster can regenerate');

	# A bad call is refused rather than forking.
	is($Manager::video_poster_off_request_path->('', $command), 0, 'no cache path, no job');
	is($Manager::video_poster_off_request_path->("$dir/x.png", ''), 0, 'no command, no job');
}

done_testing();

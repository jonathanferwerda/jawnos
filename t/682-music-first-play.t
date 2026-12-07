# tests-for: lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm scripts/intro_detect_runner.pl public/js/music.js perl/help/topics_apps.pl
# covers:    The first playback can skip: the playing file is read first and
#            against its nearest episodes, its window is filed at once, and the
#            status route carries it to the open player so Skip Intro and Skip
#            Credits can appear before the season's full scan finishes.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Intro.pm";

my $intro = read_file("$root/lib/JawnOS/Domain/Intro.pm");
like($intro, qr/sub music_intro_priority_detect\(/, 'the playing file gets a quick pass');
like($intro, qr/sub music_intro_episode_files\(/, 'the quick pass lists the folder itself');
like($intro, qr/music_intro_priority_detect\(\$folder, \$priority, \$write_progress\)/,
	'the runner reads the playing file before the full pass');
like($intro, qr/music_window_set\('intro', \{ filename => \$file \}/,
	'the quick window is filed as soon as it is found');
like($intro, qr/\$windows\{'intro'\}/, 'the status carries the file intro window');
like($intro, qr/\$windows\{'credits'\}/, 'the status carries the file credits window');

my $runner = read_file("$root/scripts/intro_detect_runner.pl");
like($runner, qr/'--priority'/, 'the runner accepts the playing file');

my $js = read_file("$root/public/js/music.js");
like($js, qr/function musicIntroApplyStatusWindows\(/, 'the player merges the polled windows');
like($js, qr/musicIntroApplyStatusWindows\(key, r\)/, 'both status paths use the merge');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_intro_priority_detect/, 'the quick pass is in the domain map');
like($loader, qr/music_intro_episode_files/, 'the folder lister is in the domain map');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/first playback can draw Skip Intro/, 'the help promises the first playback can skip');

# The capture still answers the old four-argument callers (the full intro pass
# and the credits pass). A required parameter here killed the full pass before
# the credits pass, so a scan never reached credits.
my $probe = eval { subs::music_window_detector_capture('/no/such/detector.pl', '/tmp', '', undef) };
is($@, '', 'the four-argument capture call does not die');
is(ref $probe, 'HASH', 'and returns the detector failure shape');

# --- the folder lister -------------------------------------------------------
my $dir = tempdir(CLEANUP => 1);
for my $name (qw(ep2.mp4 ep1.mkv note.txt .hidden.mp4 x.enc ep3.MP4)) {
	open(my $fh, '>', "$dir/$name") or die "cannot write $name: $!";
	close($fh);
}
mkdir "$dir/sub";
my @episodes = subs::music_intro_episode_files($dir);
is_deeply(\@episodes, [ "$dir/ep1.mkv", "$dir/ep2.mp4", "$dir/ep3.MP4" ],
	'only the video files are listed, in name order');

# --- the quick pass, with the detector stubbed -------------------------------
my (@captured, $written, $seeded);
{
	*subs::music_window_detector_capture = sub {
		my ($script, $folder, $file, $progress, $paths, $extra) = @_;
		@captured = ref $paths eq 'ARRAY' ? @{$paths} : ();
		return {
			ok => 1,
			episodes => [
				{ file => $captured[0], start => 30, end => 90, confidence => 0.9 },
			],
		};
	};
	*subs::music_window_set = sub {
		my ($kind, $f, $start, $end, $source) = @_;
		$written = { kind => $kind, file => $f->{'filename'}, start => $start, end => $end, source => $source };
		return 1;
	};
	*subs::cache_get = sub { return undef; };
	*subs::cache_set = sub {
		my ($args, $value) = @_;
		$seeded = $value;
		return 1;
	};
}

my $ok = subs::music_intro_priority_detect($dir, "$dir/ep2.mp4", undef);
is($ok, 1, 'the playing file is read on the quick pass');
is_deeply(\@captured, [ "$dir/ep2.mp4", "$dir/ep1.mkv", "$dir/ep3.MP4" ],
	'the playing file and its nearest episodes are read');
is($written->{'kind'}, 'intro', 'the quick pass files an intro');
is($written->{'start'}, 30, 'with the detected start');
is($written->{'end'}, 90, 'and end');
ok($seeded && $seeded->{ "$dir/ep2.mp4" }, 'the folder cache is seeded for the Learn button');

# A report without the playing file writes nothing.
$written = undef;
*subs::music_window_detector_capture = sub {
	return { ok => 1, episodes => [ { file => $_[4][1], start => 1, end => 9 } ] };
};
is(subs::music_intro_priority_detect($dir, "$dir/ep2.mp4", undef), 0,
	'a report without the playing file is not used');
ok(!$written, 'and nothing is filed');

done_testing();

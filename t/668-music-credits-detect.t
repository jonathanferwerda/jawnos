# tests-for: scripts/credits_detect.pl lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm perl/Music/08_music_routes.pl scripts/intro_detect_runner.pl public/js/music.js perl/help/topics_apps.pl
# covers:    The end-credits detector: a per-file OCR pass over the tail that
#            finds the sustained run of text frames, snaps its start to a scene
#            cut, and writes the window under the same portable per-file keys
#            as an intro. The Learn job runs it for a season and for a movie
#            loose in a library root; the intro cache is published to those keys
#            on a read so an existing season becomes portable too. Also covers
#            the player's credits-found status and the help.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Intro.pm";

sub has_cmd {
	my $name = shift;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		return 1 if -x "$dir/$name";
	}
	return 0;
}

# --- the source contract -----------------------------------------------------
my $script = read_file("$root/scripts/credits_detect.pl");
like($script, qr/credits_detect\.pl - find the end-credits window/,
	'the credits detector is its own script');
like($script, qr/Read backwards from the end/, 'it reads from the end and stops at the credits');
like($script, qr/workers    => 4,/, 'and scans files in a worker pool');
like($script, qr/tesseract/, 'it reads the credit text with tesseract');
like($script, qr/--psm 6/, 'with a page mode that suits a block of credits');
like($script, qr/sub credits_text_score/, 'the text score is its own helper');
like($script, qr/sub credits_find_run/, 'the sustained run is its own helper');
like($script, qr/ends_at_file/, 'it says whether the run reaches the file end');
like($script, qr/sub scene_times/, 'a scene cut refines the start');
like($script, qr/sub detect_file/, 'one file is read on its own');
like($script, qr/--file/, 'a movie in a root is passed as one file');
like($script, qr/scale=1280/, 'the frame is normalized before OCR');
like($script, qr/sub credits_percent/, 'the file share is its own helper');
like($script, qr/percent => credits_percent\(/, 'each progress line carries a percent');
like($script, qr/\$tick->\(\$sample_total/, 'the file tick reports its own read share');

my $intro = read_file("$root/lib/JawnOS/Domain/Intro.pm");
like($intro, qr/sub music_window_detector_capture/, 'one capture serves both detectors');
like($intro, qr/sub music_credits_detector_run/, 'the credits pass has its own runner');
like($intro, qr/music_window_set\(\s*'credits'/, 'a credits window is stored as a credits window');
like($intro, qr/'ocr'/, 'the detector source is named');
like($intro, qr/music_window_set\('intro', \$f, \$learned->\{'start'\}/,
	'a cache-only intro window is published to the portable keys');
like($intro, qr/\$credits_only/, 'the job knows a credits-only run');
like($intro, qr/defined \$p->\{'percent'\}/, 'the job honours a detector-supplied percent');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/my \$credits_only = \$root\{\$folder\} \? 1 : 0/,
	'a file in a library root is read as credits only');
like($routes, qr/music_intro_detect_status\(\$folder, \$file, \$force, \$credits_only, \$chapters\)/,
	'detect passes the mode');
like($routes, qr/music_intro_scan_status\(\$folder, \$file, \$credits_only\)/,
	'and the status poll passes it too');
my ($detect_block) = $routes =~ /(if \(\$action eq 'detect'\).*?\n\tif \(\$action eq 'status'\))/s;
unlike($detect_block // '', qr/not in a show folder/,
	'a movie is no longer refused');

my $runner = read_file("$root/scripts/intro_detect_runner.pl");
like($runner, qr/--credits-only/, 'the runner takes the credits-only flag');
like($runner, qr/--file/, 'and the one file');
like($runner, qr/music_intro_detector_run\(\$folder, \$\$, \$file, \$credits_only, \$priority, \$chapters_only\)/,
	'the runner hands both to the job body');
like($intro, qr/my \$scan_file = \$credits_only \? \(\$file \/\/ ''\) : '';/,
	'a season scan names no file');
like($intro, qr/music_intro_runner_start\(\$folder, \$scan_file, \$credits_only, \$priority, \$chapters_only\)/,
	'so its credits pass reads every episode');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_credits_detector_run/, 'the credits runner is in the domain map');
like($loader, qr/music_credits_tools/, 'and the tool check');
like($loader, qr/music_window_detector_capture/, 'and the shared capture');

my $js = read_file("$root/public/js/music.js");
like($js, qr/phase === 'credits'/, 'the player paints the credits phase');
like($js, qr/T\('Reading the end credits'\)/, 'with an end-credits label');
like($js, qr/musicCreditsFor\(found\)/, 'the finished scan looks for credits too');
like($js, qr/function musicIntroCreditsFound/, 'and has a credits-found state');
like($js, qr/!!musicCreditsFor\(entry\)/, 'a file with credits reads as learned');
like($js, qr/r\.credits_cached/, 'the cached credits answer is read');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/end credits with tesseract/, 'the help says the scan reads the credits');
like($help, qr/Reading the end credits/, 'and names the phase');
like($help, qr/movie loose in a library root/, 'and says a movie is read on its own');
like($help, qr/without it the intro scan still runs/, 'and that tesseract is optional');

# --- the pure helpers --------------------------------------------------------
{
	local $ENV{CREDITS_DETECT_LIB} = 1;
	require "$root/scripts/credits_detect.pl";
}

my $score = main::credits_text_score("JOHN DOE\nProducer\n");
is($score->{letters}, 15, 'the score counts the letters a viewer reads');
is($score->{lines}, 2, 'and the non-empty lines');
is(main::credits_median(1, 2, 100), 2, 'the median ignores a single loud frame');

my @samples;
for my $i (0 .. 20) {
	my $t = $i * 10;
	my $hit = ($t >= 100 && $t <= 180);
	push @samples, {
		t => $t,
		letters => $hit ? 300 : 2,
		lines => $hit ? 8 : 1,
	};
}
my $run = main::credits_find_run(\@samples, { step => 10, min => 20, max => 1800 });
ok($run, 'a sustained text run is found');
is($run->{start}, 100, 'it starts at the first text frame');
is($run->{end}, 190, 'and ends after the last one');
ok(!$run->{ends_at_file}, 'a run whose last sample is quiet does not reach the file end');
my @through_end = map {
	my $hit = ($_->{t} >= 100);
	+{ %$_, letters => $hit ? 300 : 2, lines => $hit ? 8 : 1 }
} @samples;
my $end_run = main::credits_find_run(\@through_end, { step => 10, min => 20, max => 1800 });
ok($end_run && $end_run->{ends_at_file}, 'a run whose last sampled frame is text reaches the file end');

my @false_first = @samples;
for my $sample (@false_first) {
	if ($sample->{t} >= 20 && $sample->{t} <= 40) {
		$sample->{letters} = 300;
		$sample->{lines} = 8;
	}
}
$run = main::credits_find_run(\@false_first, { step => 10, min => 20, max => 1800 });
is($run->{start}, 100, 'a shorter text run earlier does not replace the credits');

my @weak = map { { %$_, letters => 2, lines => 1 } } @samples;
is(main::credits_find_run(\@weak, { step => 10, min => 20 }), undef,
	'no text run is no window');

is(main::credits_percent(0, 1, 0.5), 50, 'half of a one-file run is half the bar');
is(main::credits_percent(1, 4, 0.5), 37.5, 'and half a file is a quarter of four');
is(main::credits_percent(4, 4, 0), 100, 'a finished last file is the whole bar');

# Within one file the tick reports the samples read, so a movie in a root and
# the playing file's priority pass move instead of standing at zero.
{
	local *main::duration = sub { return 300 };
	local *main::ocr_frame = sub { return { letters => 0, lines => 0 } };
	local *main::credits_find_run = sub { return undef };
	my @ticks;
	main::detect_file('/no/such/movie.mp4', { step => 10, tail => 600, snap => 0 },
		sub { push @ticks, $_[0] });
	cmp_ok(scalar @ticks, '>', 0, 'a long file reports progress as it reads');
	cmp_ok($ticks[0], '>', 0, 'the first tick is past zero');
	cmp_ok($ticks[-1], '>', $ticks[0], 'and the file share grows');
}

# A post-credits scene is a quiet tail after the last credit frame. The window
# must stop at that frame, not snap to the duration: a 20-30 s bonus scene (or a
# studio logo) after the credits is content the person still wants to see.
{
	local *main::duration = sub { return 300 };
	local *main::scene_times = sub { return () };
	# Text through 280 s; 282-298 is a quiet bonus scene.
	local *main::ocr_frame = sub {
		my ($file, $t) = @_;
		my $hit = ($t >= 200 && $t <= 280);
		return { letters => $hit ? 300 : 2, lines => $hit ? 8 : 1 };
	};
	my $window = main::detect_file('/no/such/movie.mp4',
		{ step => 10, tail => 600, snap => 0, min => 20, max => 1800, min_lines => 2, strong => 0.5 },
		undef);
	ok($window, 'a credits run with a quiet bonus tail is found');
	cmp_ok($window->{'end'}, '>=', 279, 'the window covers the last credit frame');
	cmp_ok($window->{'end'}, '<', 290, 'and stops before the post-credits scene');
}

# Credits that run to the final frame still take the whole file: there is no
# quiet tail to protect.
{
	local *main::duration = sub { return 300 };
	local *main::scene_times = sub { return () };
	local *main::ocr_frame = sub {
		my ($file, $t) = @_;
		my $hit = ($t >= 200);
		return { letters => $hit ? 300 : 2, lines => $hit ? 8 : 1 };
	};
	my $window = main::detect_file('/no/such/movie.mp4',
		{ step => 10, tail => 600, snap => 0, min => 20, max => 1800, min_lines => 2, strong => 0.5 },
		undef);
	ok($window, 'a credits run to the final frame is found');
	is($window->{'end'}, 300, 'and reaches the file end');
}

# --- the credits lookup and the portable publish ----------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/movie.mp4";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x' x 2048;
	close $fh;
	my %set;
	my $window = { start => 10, end => 50, source => 'audio' };
	local *subs::cache_get = sub { return { $file => $window } };
	local *subs::setting_grabber = sub { return undef };
	local *subs::setting_setter = sub {
		my ($params) = @_;
		$set{$params->{'app'}} = $params->{'value'};
		return 1;
	};
	my $found = subs::music_intro_lookup({ filename => $file }, {});
	is($found->{'start'}, 10, 'the cache window is still read');
	is($set{'music_intro'}, '10.00,50.00,audio',
		'and published under the file keys so a peer finds it');
}

{
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/movie.mp4";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x' x 2048;
	close $fh;
	my $path_key = subs::music_intro_key($file);
	local *subs::setting_grabber = sub {
		my ($params) = @_;
		return '100.00,200.00,ocr'
			if $params->{'app'} eq 'music_credits' && $params->{'setting'} eq $path_key;
		return undef;
	};
	my $found = subs::music_credits_lookup({ filename => $file }, {});
	ok($found, 'a stored credits window is found');
	is($found->{'start'}, 100, 'with its start');
	is($found->{'end'}, 200, 'and its end');
	is($found->{'source'}, 'ocr', 'and its detector source');
}

{
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/movie.mp4";
	my %set;
	local *subs::music_window_detector_capture = sub {
		return { ok => 1, episodes => [ { file => $file, start => 100, end => 200 } ] };
	};
	local *subs::music_window_set = sub {
		my ($kind, $f, $start, $end, $source) = @_;
		$set{$kind} = join(',', $start, $end, $source);
		return { start => $start, end => $end };
	};
	my $report = subs::music_credits_detector_run($dir, $file, undef);
	is($report->{'episodes'}, 1, 'the credits pass writes each window');
	is($set{'credits'}, '100,200,ocr', 'under the credits kind with the detector source');
}

# --- the status route decides credits-only ----------------------------------
{
	package T668Minion;
	our $ENQUEUES = 0;
	sub enqueue { $ENQUEUES++; return 1; }
}

{
	my %cache;
	local *subs::cache_get = sub {
		my ($params) = @_;
		return $cache{$params->{'context'}};
	};
	local *subs::cache_set = sub {
		my ($params, $value) = @_;
		$cache{$params->{'context'}} = $value;
		return 1;
	};
	local *subs::cache_delete = sub {
		my ($params) = @_;
		delete $cache{$params->{'context'}};
		return 1;
	};
	local *subs::minion_grabber = sub { return bless {}, 'T668Minion' };
	local *subs::music_intro_runner_start = sub { return 0 };
	local *subs::job_runner_pid = sub { return 0 };
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/movie.mp4";
	my %stored;
	local *subs::setting_grabber = sub {
		my ($params) = @_;
		return $stored{$params->{'app'}} if $params->{'app'} eq 'music_credits';
		return undef;
	};
	$T668Minion::ENQUEUES = 0;
	my $status = subs::music_intro_detect_status($dir, $file, 0, 1);
	is($status->{'queued'}, 1, 'a movie with no credits queues a credits-only run');
	is($status->{'credits_cached'}, 0, 'and is not cached');
	is($T668Minion::ENQUEUES, 1, 'exactly one job is queued');

	$stored{'music_credits'} = '100.00,200.00,ocr';
	$status = subs::music_intro_detect_status($dir, $file, 0, 1);
	is($status->{'credits_cached'}, 1, 'a stored credits window answers cached');
	is($status->{'cached'}, 0, 'without claiming an intro was found');
	is($status->{'queued'}, 0, 'and does not queue');
	is($status->{'season_learned'}, 1, 'the button reads learned');
}

{
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/movie.mp4";
	local *subs::music_credits_tools = sub { return 0 };
	local *subs::setting_grabber = sub { return undef };
	local *subs::cache_get = sub { return undef };
	my $status = subs::music_intro_detect_status($dir, $file, 0, 1);
	like($status->{'reason'} // '', qr/needs ffmpeg, ffprobe and tesseract/,
		'a machine without the tools names what is missing');
}

done_testing();

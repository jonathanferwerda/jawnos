# tests-for: lib/JawnOS/Domain/Chapter.pm lib/JawnOS/Domain/Intro.pm perl/Music/07_song_maker.pl perl/Music/08_music_routes.pl public/js/music.js templates/apps/music/configuration.html.ep templates/apps/music/music.html.ep scripts/intro_detect_runner.pl lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl
# covers:    chapters found from a video's subtitles and folded into the
#            intro/credits scan. A quiet long enough between two subtitle lines
#            marks a candidate scene turn; a short look at the picture moves the
#            cut to a fade to black when there is one. Boundaries aim for one
#            every five minutes, never land mid-sentence, and the first real
#            line of each chapter names it. The list is stored under the portable per-file keys as
#            [start, end, title] and read back in the probe chapter's shape.
#            Also pins: a file with its own probe chapters is left alone, the
#            `chapter_detect` setting turns the pass off, the playing file is
#            read first, the status poll carries the chapters to the open
#            player, and a season learned before chapters existed gets a
#            chapters-only run the first time one of its videos plays.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Chapter.pm";
require "$root/lib/JawnOS/Domain/Subtitle.pm";

sub cue {
	my ($start, $end, $text) = @_;
	return { start => $start, end => $end, text => $text };
}

# A twenty-minute file with three stretches of quiet long enough to be scene
# turns (around 5, 10 and 15 minutes). The detector should put a boundary near
# each and name the chapter after the first line that follows it.
my @cues;
for (my $t = 0; $t < 1200; $t += 3) {
	next if ($t > 295 && $t < 325) || ($t > 595 && $t < 625) || ($t > 895 && $t < 925);
	push @cues, cue($t, $t + 2.5, 'Line ' . int($t / 3) . ' in this scene');
}

my $chapters = subs::music_chapters_from_cues(\@cues, 1250);
ok(ref $chapters eq 'ARRAY' && scalar @{$chapters} >= 3, 'a long file gets chapters');
is($chapters->[0]->{'start_time'}, 0, 'the first chapter starts at zero');
cmp_ok($chapters->[-1]->{'end_time'}, '>=', 1200, 'the last reaches the end of the file');

my $previous = -1;
for my $chapter ( @{$chapters} ) {
	cmp_ok($chapter->{'end_time'}, '>', $chapter->{'start_time'}, 'a chapter ends after it starts');
	cmp_ok($chapter->{'start_time'}, '>', $previous, 'chapters move forward');
	$previous = $chapter->{'start_time'};
	ok(length $chapter->{'tags'}->{'title'}, 'every chapter has a title');
}

my @starts = map { $_->{'start_time'} } @{$chapters};
ok((grep { abs($_ - 310) <= 20 } @starts), 'the quiet near five minutes is a boundary');
ok((grep { abs($_ - 610) <= 20 } @starts), 'and the one near ten minutes');
ok((grep { abs($_ - 910) <= 20 } @starts), 'and the one near fifteen');

# The line after a boundary names its chapter, not the interjection before it.
my @titled = map { cue($_ * 3, $_ * 3 + 2, 'Short ' . $_) } 0 .. 130;
push @titled, cue(400, 402, 'Oh.');
push @titled, cue(405, 407, 'Where were you last night?');
my $titled = subs::music_chapters_from_cues(\@titled, 900);
ok(scalar @{$titled} >= 2, 'a file with a quiet still chapters');
isnt($titled->[1]->{'tags'}->{'title'}, 'Oh.', 'an interjection does not become the title');

# Too short, or too few lines, is not a chaptered file.
my @short = map { cue($_ * 3, $_ * 3 + 2, 'Short line ' . $_) } 0 .. 40;
is_deeply(subs::music_chapters_from_cues(\@short, 150), [], 'a short clip has no chapters');
is_deeply(subs::music_chapters_from_cues([ cue(0, 2, 'one') ], 1000), [],
	'a handful of lines is not a chaptered file');

# No long quiet: boundaries snap to the nearest line so a chapter never starts
# mid-sentence.
my @dense;
for my $i (0 .. 400) {
	push @dense, cue($i * 3, $i * 3 + 2.5, 'Dense line ' . $i);
}
my $dense = subs::music_chapters_from_cues(\@dense, 1205);
cmp_ok(scalar @{$dense}, '>=', 3, 'continuous dialogue still gets chapters');

# The scene-cut look: the detector can move a boundary to a fade to black, and
# it is the caller's callback (which owns the video) that moves it.
{
	my $base = subs::music_chapters_from_cues(\@cues, 1250);
	my $calls = 0;
	my $moved = subs::music_chapters_from_cues(\@cues, 1250, sub {
		my ($at) = @_;
		$calls++;
		return $at + 5;
	});
	cmp_ok($calls, '>=', 2, 'the detector asks the look for each boundary');
	is(scalar @{$moved}, scalar @{$base}, 'the look keeps the chapter count');
	my $shifted = 0;
	for my $i (1 .. $#{$base}) {
		$shifted++ if abs($moved->[$i]->{'start_time'} - ($base->[$i]->{'start_time'} + 5)) < 0.01;
	}
	is($shifted, scalar(@{$base}) - 1, 'each boundary the look moved is used');
}

# The blackframe log parser: runs are frames close together, and the nearest
# run to a candidate is the cut.
{
	my $log = join "\n",
		'[blackframe @ 0x1] frame:190 pblack:100 pts:196608 t:19.200000 type:I last_keyframe:190',
		'[blackframe @ 0x1] frame:191 pblack:100 pts:197632 t:19.300000 type:B last_keyframe:190',
		'[blackframe @ 0x1] frame:192 pblack:100 pts:198656 t:19.400000 type:B last_keyframe:190',
		'[blackframe @ 0x1] frame:220 pblack:100 pts:221184 t:21.100000 type:P last_keyframe:190';
	my $runs = subs::music_chapters_black_runs($log);
	is(scalar @{$runs}, 2, 'two runs are told apart');
	is($runs->[0]->{'start'}, 19.2, 'a run starts at its first dark frame');
	is($runs->[0]->{'end'}, 19.4, 'and ends at its last');
	my $near = subs::music_chapters_nearest_black($runs, 20.9, 5);
	is($near->{'start'}, 21.1, 'the nearest run wins');
	is(subs::music_chapters_nearest_black($runs, 40, 5), undef, 'a run outside the window is ignored');
}

# The real look, on a clip with two black stretches. Skips when the machine
# cannot decode; the pass keeps the quiet-line cuts there.
SKIP: {
	my %tool;
	for my $dir (split /:/, $ENV{'PATH'} // '') {
		next unless length $dir;
		$tool{'ffmpeg'} = 1 if -x "$dir/ffmpeg";
		$tool{'timeout'} = 1 if -x "$dir/timeout";
	}
	skip 'ffmpeg and timeout are needed for the dark-frame look', 2
		unless $tool{'ffmpeg'} && $tool{'timeout'};
	local $subs::music_chapters_dark_window = 3;
	my $dir = tempdir(CLEANUP => 1);
	my $clip = "$dir/dark.mp4";
	my $made = system('ffmpeg', '-nostdin', '-loglevel', 'error', '-y',
		'-f', 'lavfi', '-i',
		"color=c=gray:s=160x120:d=30,drawbox=c=black:t=fill:enable='between(t,9,11)+between(t,19,21)'",
		'-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-r', '10', $clip);
	skip 'could not build the clip', 2 if $made != 0 || !-s $clip;
	my $dark = subs::music_chapters_dark_cut($clip, 20, 30);
	ok(defined $dark && abs($dark - 19) <= 1.5, 'the fade to black near twenty seconds is the cut');
	is(subs::music_chapters_dark_cut($clip, 5, 30), undef, 'a window with no dark frame keeps the quiet-line cut');
}

# The stored form is compact and comes back in the probe's shape.
my $encoded = subs::music_chapters_encode($chapters);
my $decoded = subs::music_chapters_decode($encoded);
is(scalar @{$decoded}, scalar @{$chapters}, 'the round trip keeps the count');
is($decoded->[0]->{'start_time'}, $chapters->[0]->{'start_time'}, 'and the first start');
like($decoded->[0]->{'tags'}->{'title'}, qr/\S/, 'and a title');
like($decoded->[0]->{'id'}, qr/^subtitle_/, 'and a chapter id');
is_deeply(subs::music_chapters_decode('not json'), [], 'garbage decodes empty');
is_deeply(subs::music_chapters_decode('[[10,5,"backwards"]]'), [], 'a backwards span is dropped');

# The switch: only `off` turns the pass off.
{
	local *subs::setting_grabber = sub { return 'off' };
	is(subs::music_chapters_enabled(), 0, 'the setting off turns the pass off');
}
{
	local *subs::setting_grabber = sub { return undef };
	is(subs::music_chapters_enabled(), 1, 'a missing setting leaves the pass on');
}
{
	local *subs::setting_grabber = sub { return 'on' };
	is(subs::music_chapters_enabled(), 1, 'an explicit on keeps it on');
}

# The WebVTT parser lifts timing and words, and skips the header block.
{
	my $vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nHello there friend\n\n"
		. "00:00:05.000 --> 00:00:07.000\nSecond line\n";
	my $parsed = subs::music_chapters_vtt_cues($vtt);
	is(scalar @{$parsed}, 2, 'the parser reads both cues');
	is($parsed->[0]->{'start'}, 1, 'with seconds from a VTT stamp');
	is($parsed->[1]->{'text'}, 'Second line', 'and the words');
	is_deeply(subs::music_chapters_vtt_cues('WEBVTT'), [], 'a header alone has no cues');
}

ok(subs::music_chapters_video_file('/shows/episode.mkv'), 'a Matroska episode is a video the pass reads');
ok(subs::music_chapters_video_file('/shows/episode.mp4.enc'), 'a sealed name still counts');
ok(!subs::music_chapters_video_file('/music/track.mp3'), 'a song is not a video');

# A set writes every portable key and a get finds the first list.
{
	my %store;
	local *subs::music_media_keys = sub { return [ 'key_one', 'key_two' ] };
	local *subs::setting_grabber = sub {
		my ($params) = @_;
		return $store{ $params->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($params) = @_;
		$store{ $params->{'setting'} } = $params->{'value'};
		return 1;
	};
	my $saved = subs::music_chapters_set({ filename => 'episode.mp4' }, $chapters);
	cmp_ok(scalar @{$saved}, '>=', 3, 'the set answers the stored list');
	like($store{'key_one'}, qr/^\[\[/, 'the value is the compact JSON');
	my $found = subs::music_chapters_get({ filename => 'episode.mp4' });
	is(scalar @{$found}, scalar @{$saved}, 'a get reads it back');
}

# An empty set is the "read, no chapters" marker: the state says scanned while
# the display list stays empty.
{
	my %store;
	local *subs::music_media_keys = sub { return [ 'k' ] };
	local *subs::setting_grabber = sub { my ($p) = @_; return $store{ $p->{'setting'} } };
	local *subs::setting_setter = sub { my ($p) = @_; $store{ $p->{'setting'} } = $p->{'value'}; return 1 };
	my $saved = subs::music_chapters_set({ filename => 'x.mp4' }, []);
	is_deeply($saved, [], 'a set of nothing answers an empty list');
	is($store{'k'}, '[]', 'and writes the scanned marker');
	is(subs::music_chapters_scanned({ filename => 'x.mp4' }), 1, 'the marker reads as scanned');
	is_deeply(subs::music_chapters_get({ filename => 'x.mp4' }), [], 'with no chapters to draw');
	my $state = subs::music_chapters_state({ filename => 'x.mp4' });
	is($state->{'scanned'}, 1, 'the state carries the marker');
	is_deeply($state->{'chapters'}, [], 'and no chapters');
}

# One file: read the cues and file the list, but never shadow a file that names
# its own chapters, and never read a file twice.
{
	my %store;
	local *subs::music_media_keys = sub { return [ 'k' ] };
	local *subs::setting_grabber = sub { my ($p) = @_; return $store{ $p->{'setting'} } };
	local *subs::setting_setter = sub {
		my ($p) = @_;
		$store{ $p->{'setting'} } = $p->{'value'};
		return 1;
	};
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/episode.mp4";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x';
	close $fh;

	local *subs::music_chapters_probe = sub { return { duration => 1250, embedded => 0 } };
	local *subs::music_chapters_cues = sub { return \@cues };
	my $count = subs::music_chapters_detect_file($file);
	cmp_ok($count, '>=', 3, 'a file with text subtitles gets chapters stored');
	ok(length $store{'k'}, 'the list reached the storage');
}

{
	my %store;
	local *subs::music_media_keys = sub { return [ 'k' ] };
	local *subs::setting_grabber = sub { my ($p) = @_; return $store{ $p->{'setting'} } };
	local *subs::setting_setter = sub { my ($p) = @_; $store{ $p->{'setting'} } = $p->{'value'}; return 1 };
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/episode.mp4";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x';
	close $fh;
	local *subs::music_chapters_probe = sub { return { duration => 1250, embedded => 4 } };
	local *subs::music_chapters_cues = sub { die 'the file has its own chapters' };
	is(subs::music_chapters_detect_file($file), 0, 'a file with its own chapters is skipped');
	is($store{'k'}, '[]', 'and is marked read so it is not asked again');
}

# A file with no subtitle stream is marked read, and a later pass does not read
# its cues again.
{
	my %store;
	local *subs::music_media_keys = sub { return [ 'k' ] };
	local *subs::setting_grabber = sub { my ($p) = @_; return $store{ $p->{'setting'} } };
	local *subs::setting_setter = sub { my ($p) = @_; $store{ $p->{'setting'} } = $p->{'value'}; return 1 };
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/episode.mp4";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x';
	close $fh;
	my $calls = 0;
	local *subs::music_chapters_probe = sub { return { duration => 1250, embedded => 0 } };
	local *subs::music_chapters_cues = sub { $calls++; return [] };
	is(subs::music_chapters_detect_file($file), 0, 'a file with no subtitles has no chapters');
	is($store{'k'}, '[]', 'and is marked read');
	is(subs::music_chapters_detect_file($file), 0, 'a second ask is a no-op');
	is($calls, 1, 'the cues are read once');
}

# The folder report counts what it found and what it skipped.
{
	local *subs::music_intro_episode_files = sub { return () };
	my $report = subs::music_chapters_detect_folder('/no/such/folder', undef);
	is($report->{'files'}, 0, 'a missing folder is an empty pass');
}

# --- the self-heal: a learned season still asks for missing chapters --------
{
	require "$root/lib/JawnOS/Domain/Intro.pm";
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/episode.mkv";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x';
	close $fh;
	my %calls;
	local *subs::music_intro_key = sub { return 'folderkey' };
	local *subs::music_window_get = sub { return undef };
	local *subs::music_intro_season_learned = sub { return 1 };
	# This episode's intro is already cached: the season is learned.
	local *subs::music_intro_learned = sub { return 1 };
	local *subs::cache_get = sub { return undef };
	local *subs::music_intro_runner_alive = sub { return 0 };
	local *subs::job_runner_pid = sub { return 0 };
	local *subs::music_intro_progress_fields = sub { return () };
	local *subs::music_chapters_enabled = sub { return 1 };
	local *subs::music_chapters_video_file = sub { return 1 };
	local *subs::music_chapters_state = sub { return { chapters => [], scanned => 0 } };
	local *subs::music_intro_detect_enqueue = sub {
		my ($folder, $force, $f, $credits_only, $chapters_only) = @_;
		$calls{'chapters_only'} = $chapters_only;
		$calls{'credits_only'} = $credits_only;
		return 1;
	};
	my $status = subs::music_intro_detect_status($dir, $file, 0, 0, 1);
	is($status->{'queued'}, 1, 'a learned season with no chapters queues a run');
	is($status->{'chapters_only'}, 1, 'and names it the chapter pass');
	is($calls{'chapters_only'}, 1, 'the run is chapters-only');
	is($calls{'credits_only'}, 0, 'for a season, not a movie');

	# Once the marker is there, it does not ask again.
	local *subs::music_chapters_state = sub { return { chapters => [], scanned => 1 } };
	%calls = ();
	$status = subs::music_intro_detect_status($dir, $file, 0, 0, 1);
	is($status->{'cached'}, 1, 'a scanned file answers cached');
	is($status->{'queued'}, 0, 'and queues nothing');
	ok(!defined $calls{'chapters_only'}, 'the enqueue is not called');

	# With the switch off, a learned season is left alone.
	local *subs::music_chapters_enabled = sub { return 0 };
	local *subs::music_chapters_state = sub { return { chapters => [], scanned => 0 } };
	%calls = ();
	$status = subs::music_intro_detect_status($dir, $file, 0, 0, 1);
	is($status->{'cached'}, 1, 'the switch off leaves a learned season cached');
	ok(!defined $calls{'chapters_only'}, 'and starts nothing');

	# A movie in a library root takes the one-file credits-root path.
	local *subs::music_chapters_enabled = sub { return 1 };
	local *subs::music_chapters_state = sub { return { chapters => [], scanned => 0 } };
	local *subs::music_window_get = sub { return { start => 1, end => 2 } };
	%calls = ();
	$status = subs::music_intro_detect_status($dir, $file, 0, 1, 1);
	is($status->{'chapters_only'}, 1, 'a movie with credits cached also asks for chapters');
	is($calls{'credits_only'}, 1, 'and its run is the one-file kind');
	is($calls{'chapters_only'}, 1, 'chapters-only too');
}

# --- the enqueue's own guard and the runner flag ---------------------------
{
	require "$root/lib/JawnOS/Domain/Intro.pm" unless defined &subs::music_intro_detect_enqueue;
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/movie.mkv";
	open(my $fh, '>', $file) or die $!;
	print {$fh} 'x';
	close $fh;
	my @start;
	local *subs::music_intro_key = sub { return 'k' };
	local *subs::cache_get = sub { return undef };
	local *subs::music_intro_runner_alive = sub { return 0 };
	local *subs::job_runner_pid = sub { return 0 };
	local *subs::music_intro_runner_start = sub { @start = @_; return 1; };
	local *subs::music_chapters_scanned = sub { return 0 };
	is(subs::music_intro_detect_enqueue($dir, 0, $file, 0, 1), 1, 'a chapters-only run starts');
	is($start[4], 1, 'the runner is told it is chapters-only');

	local *subs::music_chapters_scanned = sub { return 1 };
	is(subs::music_intro_detect_enqueue($dir, 0, $file, 0, 1), 0, 'a scanned file starts nothing');
}

# --- the scan folds the pass in --------------------------------------------
my $intro = read_file("$root/lib/JawnOS/Domain/Intro.pm");
like($intro, qr/my \$chapters_on = eval \{ &music_chapters_enabled\(\) \}/,
	'the scan reads the chapter switch');
like($intro, qr/&music_chapters_detect_one\(\$priority, \$write_progress\)/,
	'the playing file is read first');
like($intro, qr/&music_chapters_detect_folder\(\$folder, \$write_progress\)/,
	'the season gets its own chapter pass');
like($intro, qr/chapters => \(\$chapters->\{'chapters'\} \/\/ 0\) \+ 0/,
	'the job reports its chapter count');
like($intro, qr/\$windows\{'chapters'\}/, 'the status poll carries the chapters');
like($intro, qr/sub music_intro_chapters_only_status/, 'a learned season can ask for chapters alone');
like($intro, qr/chapters_only/, 'and the answer says so');
like($intro, qr/push \@args, '--chapters-only' if \$chapters_only/, 'the runner is given the flag');

my ($status_block) = $intro =~ /(sub music_intro_scan_status.*?\n})/s;
like($status_block // '', qr/music_chapters_state/, 'the status reads the file\'s chapters');
like($status_block // '', qr/chapters_scanned/, 'and the read marker');

my $runner = read_file("$root/scripts/intro_detect_runner.pl");
like($runner, qr/--chapters-only/, 'the runner parses the chapters-only flag');
like($runner, qr/music_intro_detector_run\(\$folder, \$\$, \$file, \$credits_only, \$priority, \$chapters_only\)/,
	'and hands it to the job body');

# --- the row draws probe chapters first, then the detected list -------------
my $song = read_file("$root/perl/Music/07_song_maker.pl");
like($song, qr/sub music_row_chapters/, 'the row fills chapters from the detected list');
like($song, qr/return \$f if scalar \@\{\$probe\};/, 'a file with probe chapters wins');
like($song, qr/&music_row_chapters\(\$f\);/, 'the probe and archive paths both merge');
like($song, qr/chapters => \(ref \$f->\{'chapters'\} eq 'ARRAY'\)/,
	'the manifest entry carries the merged list');
like($song, qr/chapters_scanned => \$f->\{'chapters_scanned'\}/,
	'and the read marker reaches the client');

# --- the domain map, the switch, the player and the help -------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Chapter' for qw\([^)]*music_chapters_from_cues/,
	'the domain map names the chapter helpers');
like($loader, qr/music_chapters_state/, 'and the scanned state helper');

my $conf = read_file("$root/templates/apps/music/configuration.html.ep");
like($conf, qr/id="music_chapter_detect"/, 'the Detection section has the switch');
like($conf, qr/chapter_detect.*eq 'off'/, 'the switch defaults to on');

my $music = read_file("$root/templates/apps/music/music.html.ep");
like($music, qr/chapter_detect="/, 'the player carries the switch as an attribute');

my $js = read_file("$root/public/js/music.js");
like($js, qr/phase === 'chapters'/, 'the player paints the chapter phase');
like($js, qr/T\('Reading chapters'\)/, 'with a chapter label');
like($js, qr/function musicIntroApplyStatusChapters/, 'the status poll applies chapters');
like($js, qr/#music_chapter_detect/, 'the switch saves its setting');
like($js, qr/setting: 'chapter_detect'/, 'under the setting the scan reads');
like($js, qr/function musicChapterDetect/, 'the player reads the chapter switch');
like($js, qr/function musicChaptersSeen/, 'and knows a file already read');
like($js, qr/function musicIntroChaptersFound/, 'and has a chapters-found state');
like($js, qr/musicChapterDetect\(\) && !musicChaptersSeen\(entry\)/,
	'a video with no chapters still asks for the pass');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Detect chapters/, 'the help names the switch');
like($help, qr/get them from its subtitles/, 'and says chapters come from subtitles');
like($help, qr/Reading chapters/, 'and names the phase');
like($help, qr/learned before chapters existed/, 'and says a learned season fills in');

done_testing();

# tests-for: scripts/intro_detect.pl scripts/intro_detect_runner.pl lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm perl/Music/08_music_routes.pl public/js/music.js templates/apps/video/markup.html.ep templates/apps/video/style.html.ep perl/help/topics_apps.pl
# covers:    visible progress for the Music season scan. The detector emits one
#            JSON progress object per line on STDERR (fingerprint, one per file;
#            match, one per pair; save; done) while STDOUT stays the final JSON,
#            and it is silent on STDERR without --progress. The Minion job reads
#            both pipes at once and writes the intro_job progress row; the route
#            has a read-only action=status; the player draws and paints the bar
#            with a phase estimate every two seconds. A detector that knows the
#            file's own share sends a percent, and the job stores that instead of
#            recomputing from done/total.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use RepoSource;
use Symbol qw(gensym);

sub has_cmd {
	my $name = shift;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		return 1 if -x "$dir/$name";
	}
	return 0;
}

sub ffmpeg_muxer {
	my ($cmd) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $cmd, '-hide_banner', '-muxers');
	close $in;
	local $/;
	my $text = <$out> // '';
	<$err>;
	waitpid($pid, 0);
	return $text;
}

my $root = repo_root();

# --- source: the job, the route and the client ------------------------------

my $detector = read_file("$root/scripts/intro_detect.pl");
like($detector, qr/'json', 'progress'/, 'the detector accepts --progress');
like($detector, qr/phase => 'fingerprint'/, 'it reports each fingerprinted file');
like($detector, qr/phase => 'match'/, 'it reports each compared pair');
like($detector, qr/phase => 'save'/, 'it reports the save before the report');
like($detector, qr/phase => 'done'/, 'and a final done line');
like($detector, qr/my \$pairs_total = scalar \@queue;/, 'the match total is the anchor pair count');
like($detector, qr/\$pairs_total \+= scalar \@more;/, 'the fallback adds the remaining pairs to the total');

my $intro = read_file("$root/lib/JawnOS/Domain/Intro.pm");
like($intro, qr/use IO::Select/, 'the job selects on both pipes');
like($intro, qr/use IPC::Open3 qw\(open3\)/, 'the job starts the detector with open3');
like($intro, qr/'--json', '--progress'/, 'the job asks the detector for progress');
like($intro, qr/context => 'intro_job'/, 'the job writes the intro_job row');
like($intro, qr/sysread\(\$fh, \$buf, 8192\)/, 'it reads STDERR as it arrives');
like($intro, qr/sub music_intro_progress_fields/, 'the progress fields have one builder');
like($intro, qr/state   => 'scanning'/, 'a running row answers state scanning');
like($intro, qr/stalled => \(\(\$now - \$at\) > 120/, 'a quiet row is stalled after two minutes');
like($intro, qr/sub music_intro_scan_status/, 'the read-only status helper exists');
like($intro, qr/sub music_intro_detector_run/, 'the detector body is shared by the runner');
like($intro, qr/sub music_intro_runner_start/, 'a detached runner can be started');
like($intro, qr/sub music_intro_runner_alive/, 'a dead runner is recognized');
like($intro, qr/pid     => \$pid \+ 0/, 'the progress row carries the runner pid');
like($intro, qr/runner  => \(\$pid \? 1 : 0\)/, 'and says it is a runner');
like($intro, qr/\$percent = \$last_percent/, 'the bar never moves backwards within a phase');

my $runner = read_file("$root/scripts/intro_detect_runner.pl");
like($runner, qr/flock\(\$lock, LOCK_EX \| LOCK_NB\)/, 'the runner locks one folder at a time');
like($runner, qr/music_intro_detector_run\(\$folder, \$\$, \$file, \$credits_only, \$priority, \$chapters_only\)/, 'and runs the shared detector with its pid and the playing file');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_intro_scan_status/, 'the status helper is in the loader map');
like($loader, qr/music_intro_progress_fields/, 'and the field builder');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/\$action eq 'status'/, 'the intro route has an action=status');
like($routes, qr/music_intro_scan_status\(\$folder, \$file, \$credits_only\)/, 'status reads without queueing');

my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/id="<%= \$miss %>_intro_progress"/, 'the markup has a progress element');
like($markup, qr/class="music_intro_progress"/, 'with the progress class');
like($markup, qr/<span class="bar"><\/span>/, 'and its fill');

my $style = read_file("$root/templates/apps/video/style.html.ep");
like($style, qr/\.music_intro_progress \{/, 'the style draws the track');
like($style, qr/\.music_intro_progress\.shown/, 'hidden until shown');
like($style, qr/\.music_intro_progress \.bar/, 'with a fill bar');
like($style, qr/music_intro_pulse/, 'and a subtle animation for unknown progress');

my $js = read_file("$root/public/js/music.js");
like($js, qr/function musicIntroProgressPaint/, 'the client paints the progress');
like($js, qr/action: 'status'/, 'it polls the status action');
like($js, qr/musicIntroScanTick\(entry, key\); \}, 2000\)/, 'every two seconds');
like($js, qr/elapsed \* \(100 - percent\) \/ percent/, 'the estimate uses elapsed and done');
like($js, qr/Estimating/, 'with an estimating state at zero');
like($js, qr/less than a minute/, 'and a less-than-a-minute answer');
like($js, qr/T\('Reading'\)/, 'the fingerprint phase is labelled');
like($js, qr/T\('Comparing episodes'\)/, 'the match phase is labelled');
like($js, qr/T\('Saving the intro windows…'\)/, 'the save phase is labelled');
like($js, qr/20 \* 60 \* 1000/, 'a hard cap stops a dead scan polling');
like($js, qr/function musicIntroScanFinish/, 'an idle answer has one finish path');
like($js, qr/function musicIntroScanBegin\(entry\) \{[\s\S]{0,160}musicIntroEntryKey\(entry\)/,
	'the poll keys on the derived entry');
like($js, qr/musicIntroProgressEl\(\)\.hasClass\('shown'\)[\s\S]{0,160}musicIntroScanFinish\(entry, key\)/,
	'a stale bar is finished by the season check');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/thin progress bar/, 'the help mentions the progress bar');
like($help, qr/less than a minute/, 'and the estimate');
like($help, qr/does not stop it/, 'the help says a restart does not stop the scan');

# --- the progress fields -----------------------------------------------------
require "$root/lib/JawnOS/Domain/Intro.pm";

{
	my %running = subs::music_intro_progress_fields({
		at => time - 5, start => time - 60, phase => 'match', done => 1, total => 4, label => 'x',
	});
	is($running{'state'}, 'scanning', 'a fresh row is scanning');
	is($running{'percent'}, 25, 'percent is done over total');
	cmp_ok($running{'elapsed'}, '>=', 59, 'elapsed counts from the start');
	is($running{'stalled'}, 0, 'a row that moved five seconds ago is not stalled');
	is($running{'label'}, 'x', 'the label passes through');

	my %stale = subs::music_intro_progress_fields({ at => time - 200, start => time - 300 });
	is($stale{'stalled'}, 1, 'a row quiet for over two minutes is stalled');
	is($stale{'percent'}, 0, 'and an unstarted phase reports zero');
}

# --- an explicit percent moves the bar within one file ----------------------
{
	no warnings 'once';
	my %seen;
	local *subs::cache_get = sub { return undef };
	local *subs::cache_set = sub {
		my ($args, $value) = @_;
		$seen{$args->{'context'}} = $value;
		return 1;
	};
	local *subs::cache_delete = sub { return 1 };
	local *subs::music_credits_tools = sub { return 0 };
	local *subs::music_credits_detector_run = sub {
		my ($folder, $file, $progress) = @_;
		$progress->({ phase => 'credits', done => 0, total => 1, percent => 42.5, label => 'movie.mp4' });
		select(undef, undef, undef, 1.1);
		# A lower share from a later line must not pull the bar back.
		$progress->({ phase => 'credits', done => 0, total => 1, percent => 20, label => 'movie.mp4' });
		return { ok => 1, episodes => 0, skipped => '' };
	};
	local *subs::music_intro_cache_write = sub { return 0 };
	local *subs::log_writer = sub { return 1 };
	my $dir = tempdir(CLEANUP => 1);
	subs::music_intro_detector_run($dir, 12345, '', 1, '');
	is($seen{'intro_job'}{'percent'}, 42.5, 'a supplied percent is stored, and a lower later share is ignored');
	is($seen{'intro_job'}{'phase'}, 'credits', 'with the detector phase');
}

# --- scan status reads the cache and queues nothing --------------------------
{
	package T652Minion;
	our $ENQUEUES = 0;
	sub enqueue { $ENQUEUES++; return 1; }
}
our %CACHE;
{
	no warnings 'once';
	no warnings 'redefine';
	*subs::cache_get = sub {
		my $args = shift;
		my $context = ref $args eq 'HASH' ? ($args->{'context'} // '') : '';
		return $CACHE{$context};
	};
	*subs::cache_set = sub {
		my ($args, $value) = @_;
		my $context = ref $args eq 'HASH' ? ($args->{'context'} // '') : '';
		$CACHE{$context} = $value;
		return 1;
	};
	*subs::cache_delete = sub {
		my $args = shift;
		my $context = ref $args eq 'HASH' ? ($args->{'context'} // '') : '';
		delete $CACHE{$context};
		return 1;
	};
	*subs::minion_grabber = sub { return bless {}, 'T652Minion' };
	*subs::job_runner_pid = sub { return 0 };
}

my $dir = tempdir(CLEANUP => 1);
my $file = "$dir/ep1.mp4";
{
	%CACHE = ();
	my $status = subs::music_intro_scan_status($dir, $file);
	is($status->{'state'}, 'idle', 'no job row is idle');
	is($T652Minion::ENQUEUES, 0, 'and the status poll never queues');

	$CACHE{'intro_job'} = { at => time, start => time - 10, phase => 'fingerprint', done => 1, total => 3, label => 'ep1.mp4' };
	$status = subs::music_intro_scan_status($dir, $file);
	is($status->{'state'}, 'scanning', 'a fresh job row is scanning');
	is($status->{'phase'}, 'fingerprint', 'and carries the phase');
	is($status->{'done'}, 1, 'and its count');
	is($T652Minion::ENQUEUES, 0, 'still without queueing');
}

# --- the detector's progress lines ------------------------------------------
my $ffmpeg = has_cmd('ffmpeg');
my $fpcalc = has_cmd('fpcalc');
plan skip_all => 'ffmpeg is required to build the fixture clips' unless $ffmpeg;
plan skip_all => 'no chromaprint support (need fpcalc or the ffmpeg chromaprint muxer)'
	unless $fpcalc || ($ffmpeg && ffmpeg_muxer('ffmpeg') =~ /chromaprint/);

my $script = "$root/scripts/intro_detect.pl";
my $hero   = "$root/public/sounds/alarms/the-hero-always-gets-the-squirrel.mp3";
my $bros   = "$root/public/sounds/alarms/bros-and-monks.mp3";
my $gel    = "$root/public/sounds/alarms/music-to-gel-your-hair-to.mp3";
plan skip_all => 'fixture music is missing' unless -f $hero && -f $bros && -f $gel;

my $tmp = tempdir(CLEANUP => 1);
make_path("$tmp/pos/a", "$tmp/pos/b");

sub build {
	my @args = @_;
	system('ffmpeg', '-v', 'error', @args);
	my $rc = $? >> 8;
	BAIL_OUT("ffmpeg failed ($rc): @args") if $rc;
}

# A: hero 0-2, gel 0-8 (shared, starts at 2s), hero 2-22
# B: bros 0-12, gel 0-8 (shared, starts at 12s), bros 12-22
build(
	'-i', $hero, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:2,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:8,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=2:22,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/pos/a/ep1.mp4",
);
build(
	'-i', $bros, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:12,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:8,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=12:22,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/pos/b/ep2.mp4",
);

sub run_script {
	my @args = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

{
	my ($rc, $out, $err) = run_script('--json', '--progress', '--min', '5', "$tmp/pos");
	is($rc, 0, 'a run with progress exits 0');

	my $doc = eval { JSON::PP->new->decode($out) };
	ok($doc && $doc->{ok}, 'STDOUT is still the final JSON report') or diag($out);

	my @lines = grep { length } split /\n/, $err;
	my @progress = map { eval { JSON::PP->new->decode($_) } } @lines;
	ok(!(grep { !$_ } @progress), 'every STDERR line is a JSON object') or diag($err);

	is_deeply([map { $_->{phase} } @progress], [qw(fingerprint fingerprint match save done)],
		'the progress phases run in order');

	my @fp = grep { $_->{phase} eq 'fingerprint' } @progress;
	is(scalar @fp, 2, 'one fingerprint line per file');
	is_deeply([map { $_->{done} } @fp], [1, 2], 'fingerprint progress is monotonic');
	is_deeply([map { $_->{total} } @fp], [2, 2], 'its total is the file count');
	ok(length $fp[0]{label}, 'each fingerprint line names its file');

	my @match = grep { $_->{phase} eq 'match' } @progress;
	is(scalar @match, 1, 'two episodes give one compared pair');
	is($match[0]{total}, 1, 'the pair total is n*(n-1)/2');
	is($match[0]{done}, 1, 'and the pair is counted');
	cmp_ok($match[0]{done}, '<', $match[0]{total} + 1, 'done never passes total');

	my @save = grep { $_->{phase} eq 'save' } @progress;
	is($save[0]{total}, 1, 'the save phase is one step');
	like($save[0]{label} // '', qr/Saving the intro windows/, 'and says what it saves');

	my @done = grep { $_->{phase} eq 'done' } @progress;
	is($done[0]{done}, 1, 'the final line is done');
}

{
	my ($rc, $out, $err) = run_script('--json', '--min', '5', "$tmp/pos");
	is($rc, 0, 'a run without progress exits 0');
	my $doc = eval { JSON::PP->new->decode($out) };
	ok($doc && $doc->{ok}, 'and still answers JSON on STDOUT');
	is($err, '', 'STDERR stays silent without --progress');
}

done_testing();

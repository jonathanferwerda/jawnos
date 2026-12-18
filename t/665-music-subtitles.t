# tests-for: lib/JawnOS/Domain/Subtitle.pm lib/JawnOS/Domain/Loader.pm perl/Music/08_music_routes.pl scripts/subtitle_generate.pl scripts/subtitle_generate_runner.pl scripts/whisper_tool.py scripts/jawnos_deps.pl templates/apps/video/markup.html.ep templates/apps/music/music.html.ep public/js/music.js perl/help/topics_apps.pl lib/JawnOS/Manager/Part04.pm
# covers:    Subtitles are a sidecar WebVTT beside the video, made from a text
#            subtitle stream the container carries or from whisper.cpp when it
#            carries none. The player's None / Existing / Always choice, the
#            season's Generate subtitles button, the detached runner and its
#            progress row, the shared extraction the /play route uses, and the
#            help that explains them.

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
require "$root/lib/JawnOS/Domain/Intro.pm";   # music_intro_key, the shared key
require "$root/lib/JawnOS/Domain/Subtitle.pm";

# --- the source contract -----------------------------------------------------
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/id="<%= \$miss %>_subtitle_mode"/, 'the tools panel has the subtitle dropdown');
like($markup, qr/<option value="none"/, 'None is an option');
like($markup, qr/<option value="existing"/, 'Existing is an option');
like($markup, qr/<option value="always"/, 'Always is an option');
like($markup, qr/&subs::ui\('Existing'\)/, 'Existing is translated');
like($markup, qr/&subs::ui\('Always'\)/, 'Always is translated');
like($markup, qr/id="<%= \$miss %>_learn_subtitles"/, 'the season button exists');
like($markup, qr/&subs::ui\('Generate subtitles'\)/, 'and its label is translated');
like($markup, qr/id="<%= \$miss %>_subtitle_scope"/, 'the Generate for scope picker exists');
like($markup, qr/<option value="episode"/, 'with this episode as a scope');
like($markup, qr/<option value="season" selected>/, 'and whole season as the default');
like($markup, qr/&subs::ui\('This episode'\)/, 'the episode scope is translated');
like($markup, qr/&subs::ui\('Whole season'\)/, 'and the season scope');
like($markup, qr/data-episode-label="<%= &subs::ui\('Episode Subtitled'\) %>"/, 'the button carries an episode-done label');
like($markup, qr/id="<%= \$miss %>_subtitle_status"/, 'the status line exists');
like($markup, qr/id="<%= \$miss %>_subtitle_progress"/, 'and the progress bar');
my @toggles = ($markup =~ /id="<%= \$id %>_subtitle_toggle"/g);
is(scalar @toggles, 1, 'only the generic Video page keeps the old toggle');

my $music_page = read_file("$root/templates/apps/music/music.html.ep");
like($music_page, qr/subtitle_mode="<%= \$crate->\{'settings'\}->\{'subtitles'\} \|\| 'none' %>"/,
	'the player element carries the mode as a re-render fallback');

my $js = read_file("$root/public/js/music.js");
like($js, qr/function musicSubtitleModeNormalise\(mode\)/, 'the stored mode is normalised');
like($js, qr/\$\(document\)\.on\('change', '\.music_subtitle_mode'/, 'the dropdown change is handled');
like($js, qr/musicSettingSave\(\{ app: 'music', setting: 'subtitles', value: mode \}\)/,
	'the choice is saved as the music subtitles setting');
like($js, qr/musicSubtitlePost\('prepare'/, 'Always prepares the episode');
like($js, qr/musicSubtitlePost\('status'/, 'the player polls the status');
like($js, qr/musicSubtitlePost\('generate'/, 'the season button starts a run');
like($js, qr/function musicSubtitleScope\(\)/, 'the scope is read from the picker');
like($js, qr/\$\(document\)\.on\('change', '\.music_subtitle_scope'/, 'a scope change repaints the button');
like($js, qr/scope: musicSubtitleScope\(\)/, 'and sent with Generate and Replace');
like($js, qr/function musicSubtitleEpisodeState\(entry\)/, 'one episode has its own readiness');
like($js, qr/Transcribe this episode again, replacing existing subtitles/, 'and Replace names the episode it will run');
like($js, qr/var done = \(scope === 'episode'\) \? musicSubtitleEpisodeState\(entry\)\.file_ready : state\.done;/, 'the button asks the episode or the season by scope');
like($js, qr/deferred: \{\}/, 'the deferred queue has its own state');
like($js, qr/musicSubtitle\.deferred\[key\] = r\.next_label/, 'a deferred episode is remembered by its label');
like($js, qr/Queued…/, 'and the button says Queued');
like($js, qr/scope === 'episode' && episode\.file_ready/, 'and names a finished episode while the season run carries on');
like($js, qr/action: 'cancel', file: entry\.file, scope: musicSubtitleScope\(\)/, 'Cancel sends the scope with the file');
like($js, qr/localStorage\.setItem\('music_tools_tab'/, 'the tools pill is remembered');
like($js, qr/localStorage\.getItem\('music_tools_tab'\)/, 'and read back on the next open');
like($js, qr/function musicSubtitleSeasonCheck\(entry\)/, 'the season status is read once per row');
like($js, qr/musicSubtitleTrackStart\(url, tree\.songs\[0\]\);/, 'a new film starts its track through the mode');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr{Manager::app->routes->post\('/music/subtitle'}, 'the subtitle route exists');
like($routes, qr/action eq 'prepare'/, 'it prepares one episode');
like($routes, qr/action eq 'generate'/, 'it generates a season');
like($routes, qr/\$c->param\('scope'\)/, 'and reads the Generate for scope');
like($routes, qr/my \$one = \(\$scope eq 'episode'\) \? \$file : undef;/, 'which narrows the run to one file');
like($routes, qr/music_subtitle_scan_status/, 'and reports the read-only status');
like($routes, qr/music_subtitle_priority_drop\(\$folder, \$file\)/, 'a scoped Cancel can take a queued episode back');

my $manager = read_file("$root/lib/JawnOS/Manager/Part04.pm");
like($manager, qr/music_subtitle_extract\(\$file, \$sub_file\)/, 'the media route extracts through the shared helper');
like($manager, qr/music_subtitle_ready\(\$file\)/, 'and never serves a headerless file');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
for my $name (qw(music_subtitle_ready music_subtitle_extract music_subtitle_whisper music_subtitle_prepare music_subtitle_scan_status music_subtitle_generate_status music_subtitle_runner_start music_subtitle_priority_push music_subtitle_priority_drop music_subtitle_priority_clear music_subtitle_priority_take music_subtitle_queue_merge)) {
	like($loader, qr/\b\Q$name\E\b/, "$name is in the domain loader");
}

my $runner = read_file("$root/scripts/subtitle_generate_runner.pl");
like($runner, qr/flock\(\$lock, LOCK_EX \| LOCK_NB\)/, 'one runner per folder');
like($runner, qr/manager_killer/, 'the runner explains why the killer leaves it alone');
like($runner, qr/music_subtitle_run\(\$folder, \$file, \$\$, \$force\)/, 'it runs the shared body with its pid and force');
like($runner, qr/music_subtitle_priority_take\(\$folder\)/, 'the runner drains a request left after the last episode');

my $script = read_file("$root/scripts/subtitle_generate.pl");
my $whisper_tool = read_file("$root/scripts/whisper_tool.py");
like($whisper_tool, qr/def write_vtt\(/, 'the pip wrapper can write a WebVTT sidecar');
like($whisper_tool, qr/def vtt_stamp\(centiseconds\)/, 'and stamps a segment\'s centiseconds');
like($whisper_tool, qr/-ovtt/, 'and accepts the compiled binary\'s -ovtt flag');

like($script, qr/music_subtitle_episodes\(\$folder\)/, 'the generator lists the season');
like($script, qr/music_subtitle_extract\(\$file\)/, 'it extracts an existing text stream');
like($script, qr/music_subtitle_whisper\(\$file, undef, \$callback\)/, 'and transcribes the rest');
like($script, qr/'force'/, 'the generator accepts --force');
like($script, qr/\$opt\{'force'\}/, 'and ignores an existing sidecar when forced');
like($script, qr/music_subtitle_priority_take\(\$folder\)/, 'the generator reads the queued episode between episodes');
like($script, qr/\$merge_priority->\(\);/, 'and merges it into the run');
like($script, qr/music_subtitle_queue_merge\(/, 'through the shared orderer');
like(read_file("$root/lib/JawnOS/Domain/Subtitle.pm"), qr/\$extra_now\{\$file\} = 1;/, 'a file the run passed is marked extra');
like($runner, qr/--force/, 'the runner forwards --force');

like($whisper_tool, qr/--carry-initial-prompt/, 'the wrapper carries the glossary prompt');
like($whisper_tool, qr/--max-context/, 'and accepts the context limit');
like($whisper_tool, qr/--beam-size/, 'and a beam size');
like($whisper_tool, qr/--vad-model/, 'and a VAD model');
like($whisper_tool, qr/print_progress=args\.print_progress/, 'the wrapper honours -pp');
like($whisper_tool, qr/progress = %d%%/, 'and emits progress = N% for the reader');

my $deps = read_file("$root/scripts/jawnos_deps.pl");
like($deps, qr/qw\(base base\.en-q5_1 tiny\)/, 'the installer keeps base, base.en-q5_1 and tiny as the default models');
like($deps, qr/whisper-model=s\@/, 'and accepts a chosen --whisper-model');
like($deps, qr/refresh_whisper_tool/, 'while refreshing a stale installed wrapper');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Subtitles in More tools is a choice/, 'the help explains the choice');
like($help, qr/'Generate subtitles'/, 'the help names the season button');
like($help, qr/'Existing'/, 'and Existing');
like($help, qr/'Always'/, 'and Always');
like($help, qr/added to the front of its queue/, 'the help explains the queued episode');
like($help, qr/takes a queued episode back off the queue/, 'and the scoped Cancel');
like($help, qr/remembered on this machine, so opening the window again returns to it/, 'and the remembered pill');

# --- the sidecar and the folder walk ----------------------------------------
my $dir = tempdir(CLEANUP => 1);
my @files = (
	"$dir/Show S01E01.mp4",
	"$dir/Show S01E02.mkv",
	"$dir/notes.txt",
	"$dir/Show S01E01.mp4.vtt",
	"$dir/.hidden.mp4",
	"$dir/Sealed S01E03.mp4.enc",
);
for my $f (@files) {
	open(my $fh, '>', $f) or die "$f: $!";
	print {$fh} "x" x 40;
	close $fh;
}
is_deeply([ subs::music_subtitle_episodes($dir) ],
	[ "$dir/Show S01E01.mp4", "$dir/Show S01E02.mkv" ],
	'only the direct video episodes of the show folder are listed');

my $side = "$dir/Show S01E01.mp4.vtt";
open(my $vtt, '>', $side) or die $!;
print {$vtt} "\x{feff}WEBVTT\n\n00:01.000 --> 00:02.000\nHello\n";
close $vtt;
ok(subs::music_subtitle_ready("$dir/Show S01E01.mp4"), 'a WEBVTT sidecar is ready');
open(my $bad, '>', "$dir/Show S01E02.mkv.vtt") or die $!;
print {$bad} "1\n00:00:01,000 --> 00:00:02,000\nHello\n";
close $bad;
ok(!subs::music_subtitle_ready("$dir/Show S01E02.mkv"), 'an SRT renamed to .vtt is not ready');
unlink("$dir/Show S01E02.mkv.vtt");

my $counts = subs::music_subtitle_counts($dir);
is($counts->{'total'}, 2, 'the folder has two episodes');
is($counts->{'ready'}, 1, 'one has a sidecar');
is($counts->{'missing'}, 1, 'one is missing');

is(subs::music_subtitle_sidecar("$dir/Show S01E01.mp4"), $side, 'the sidecar is the file plus .vtt');
is(subs::music_subtitle_text_stream("$dir/not-here.mp4"), undef, 'a missing file has no subtitle stream');

# --- prepare decides without starting whisper on a machine that has none -----
my $pdir = tempdir(CLEANUP => 1);
my @prepare_files = map { "$pdir/$_.mp4" } qw(Ready Embedded Missing Queued Scanning);
for my $f (@prepare_files) {
	open(my $fh, '>', $f) or die $!;
	print {$fh} "x";
	close $fh;
}
our %T665_CACHE;
our $T665_QUEUE;
our $T665_WHISPER;
my $real_ready = \&subs::music_subtitle_ready;
my $real_enqueue = \&subs::music_subtitle_generate_enqueue;
*subs::music_subtitle_ready = sub { return $_[0] =~ m{/Ready\.mp4\z} ? 1 : $real_ready->($_[0]) };
*subs::music_subtitle_text_stream = sub { return $_[0] =~ m{/Embedded\.mp4\z} ? 3 : undef };
*subs::whisper_available = sub { return $T665_WHISPER ? 1 : 0 };
*subs::music_subtitle_generate_enqueue = sub { return $T665_QUEUE ? 1 : 0 };
*subs::cache_get = sub {
	my $args = shift;
	return $T665_CACHE{($args->{'context'} // '')};
};
*subs::cache_delete = sub { my $a = shift; delete $T665_CACHE{($a->{'context'} // '')}; return 1 };
*subs::cache_set = sub { return 1 };
*subs::job_runner_pid = sub { return 0 };

my $r = subs::music_subtitle_prepare("$pdir/Ready.mp4");
is($r->{'ready'}, 1, 'a sidecar is ready');
is($r->{'source'}, 'sidecar', 'and is named as the sidecar');

$r = subs::music_subtitle_prepare("$pdir/Embedded.mp4");
is($r->{'ready'}, 1, 'a text subtitle stream is ready');
is($r->{'source'}, 'embedded', 'and is named as embedded');

$T665_WHISPER = 0;
$r = subs::music_subtitle_prepare("$pdir/Missing.mp4");
is($r->{'ready'}, 0, 'a missing subtitle is not ready');
is($r->{'unavailable'}, 1, 'and says whisper is not installed');

$T665_WHISPER = 1;
$T665_QUEUE = 1;
$r = subs::music_subtitle_prepare("$pdir/Queued.mp4");
is($r->{'queued'}, 1, 'a missing subtitle is queued when whisper is available');

$T665_QUEUE = 0;
%T665_CACHE = ('subtitle_job' => { runner => 1, pid => $$, at => time, start => time, phase => 'whisper', done => 1, total => 2, percent => 50 });
$r = subs::music_subtitle_prepare("$pdir/Scanning.mp4");
is($r->{'scanning'}, 1, 'an already running folder job answers scanning');

# --- the status, progress and liveness --------------------------------------
my $st = subs::music_subtitle_scan_status($dir, "$pdir/Ready.mp4");
is($st->{'state'}, 'scanning', 'a live job row is scanning');
is($st->{'season_total'}, 2, 'the status counts the episodes');
is($st->{'season_ready'}, 1, 'and the sidecars');
is($st->{'file_ready'}, 1, 'and this file');
is($st->{'phase'}, 'whisper', 'the phase rides the row');
is($st->{'percent'}, 50, 'and so does the percent');

$T665_CACHE{'subtitle_job'} = { runner => 1, pid => 99_999_999, at => time, start => time };
$st = subs::music_subtitle_scan_status($dir, "$pdir/Ready.mp4");
is($st->{'state'}, 'idle', 'a dead runner is cleared and reads idle');

is(subs::music_subtitle_runner_alive({ runner => 1, pid => $$, at => time }), 1,
	'a runner with this pid is alive');
is(subs::music_subtitle_runner_alive({ runner => 1, pid => 99_999_999, at => time }), 0,
	'a runner whose pid is gone is not');
is(subs::music_subtitle_runner_alive({ at => time }), 1,
	'a Minion fallback row keeps the fresh/stale rule');

my @progress = subs::music_subtitle_progress_fields({
	phase => 'whisper', done => 3, total => 6, percent => 50, start => time - 30, at => time,
});
is($progress[0], 'state', 'the progress fields start with the state');
is($progress[1], 'scanning', 'and it is scanning');
my %pf = @progress;
is($pf{'done'}, 3, 'done rides along');
is($pf{'percent'}, 50, 'the supplied percent is not recomputed');

# --- the season status ------------------------------------------------------
$T665_CACHE{'subtitle_job'} = undef;
my $gen = subs::music_subtitle_generate_status($dir, undef, 0);
is($gen->{'done'}, 0, 'a folder with a missing sidecar is not done');
is($gen->{'season_missing'}, 1, 'and names the gap');

my $empty = tempdir(CLEANUP => 1);
$gen = subs::music_subtitle_generate_status($empty, undef, 0);
like($gen->{'reason'} // '', qr/no episodes/, 'an empty folder says so');

# --- one episode, or the whole season ---------------------------------------
# The route hands generate_status a file only when the scope is episode; that
# makes done mean this file's sidecar and the run cover one file.
my $ready_ep = subs::music_subtitle_generate_status($dir, "$dir/Show S01E01.mp4", 0);
is($ready_ep->{'done'}, 1, 'a ready episode is done on its own');
is($ready_ep->{'file_ready'}, 1, 'and reports its own readiness');

our $T665_ENQUEUE_FILE;
*subs::music_subtitle_generate_enqueue = sub {
	my ($folder, $file, $force) = @_;
	$T665_ENQUEUE_FILE = $file;
	return 1;
};
my $one_ep = subs::music_subtitle_generate_status($dir, "$dir/Show S01E02.mkv", 0);
is($T665_ENQUEUE_FILE, "$dir/Show S01E02.mkv", 'a one-episode run enqueues just that file');
is($one_ep->{'queued'}, 1, 'and starts it');
is($one_ep->{'total'}, 1, 'with a total of one');
is($one_ep->{'file_ready'}, 0, 'the missing episode is not ready');

# --- a one-episode request behind a live run is queued ----------------------
my $prio_dir = tempdir(CLEANUP => 1);
{
	local $subs::music_subtitle_priority_dir = $prio_dir;
	my $a = "$dir/Show S01E01.mp4";
	my $b = "$dir/Show S01E02.mkv";
	ok(subs::music_subtitle_priority_push($dir, $a, 0), 'a queued episode is written');
	ok(subs::music_subtitle_priority_push($dir, $b, 1), 'and a forced one is too');
	my $rows = subs::music_subtitle_priority_take($dir);
	is(scalar @{$rows}, 2, 'both requests are taken');
	is($rows->[0]{'file'}, $a, 'the first request is first');
	is($rows->[1]{'force'}, 1, 'the force flag rides along');
	is(scalar @{subs::music_subtitle_priority_take($dir)}, 0, 'taking drains the queue');
	ok(subs::music_subtitle_priority_push($dir, $a, 0), 'a request can be written again');
	ok(subs::music_subtitle_priority_drop($dir, $a), 'drop removes one request');
	is(scalar @{subs::music_subtitle_priority_take($dir)}, 0, 'and it is gone');
	ok(!subs::music_subtitle_priority_drop($dir, $a), 'dropping a missing request is false');
	subs::music_subtitle_priority_push($dir, $b, 0);
	subs::music_subtitle_priority_clear($dir);
	is(scalar @{subs::music_subtitle_priority_take($dir)}, 0, 'clear empties the queue');

	# The pure merge moves a waiting file to the front and adds a passed file as
	# an extra, keeping the flags already set.
	my ($merged, $force, $extra) = subs::music_subtitle_queue_merge(
		[ 'A', 'B', 'C' ], [ { file => 'C', force => 0 } ]);
	is_deeply($merged, [ 'C', 'A', 'B' ], 'a waiting episode moves to the front');
	is($force->{'C'}, 0, 'a Generate row does not force');
	($merged, $force, $extra) = subs::music_subtitle_queue_merge(
		[ 'A', 'B' ], [ { file => 'B', force => 1 }, { file => 'Z', force => 0 } ]);
	is_deeply($merged, [ 'B', 'Z', 'A' ], 'a passed episode is queued as an extra');
	is($force->{'B'}, 1, 'the forced flag is kept');
	is($extra->{'Z'}, 1, 'and the passed one is marked extra');
	($merged, $force, $extra) = subs::music_subtitle_queue_merge(
		[ 'X', 'A' ], [ { file => 'A', force => 0 } ], { X => 1 }, { X => 1 });
	is_deeply($merged, [ 'A', 'X' ], 'another request does not disturb the front');
	is($extra->{'X'}, 1, 'an existing extra flag survives another merge');
	is($force->{'X'}, 1, 'and so does an existing force flag');

	# A live run makes an episode press a queued request, not a second run.
	$T665_CACHE{'subtitle_job'} = {
		runner => 1, pid => $$, at => time, start => time,
		phase => 'whisper', done => 1, total => 5, percent => 20,
	};
	my $deferred = subs::music_subtitle_generate_status($dir, $b, 0);
	is($deferred->{'deferred'}, 1, 'an episode asked during a run is deferred');
	is($deferred->{'next_label'}, 'Show S01E02.mkv', 'and names the episode');
	my $queued = subs::music_subtitle_priority_take($dir);
	is($queued->[0]{'file'}, $b, 'the request waits in the queue');

	my $forced = subs::music_subtitle_generate_status($dir, $a, 1);
	is($forced->{'deferred'}, 1, 'a forced Replace is queued even when the sidecar exists');
	is(scalar @{subs::music_subtitle_priority_take($dir)}, 1, 'and joins the queue');
	$T665_CACHE{'subtitle_job'} = undef;
}

# --- the button is wired, and a running job is picked up ---------------------
like($js, qr/\$\(document\)\.on\('click', '\.music_learn_subtitles'/,
	'the season button has a click handler');
like($js, qr/musicSubtitleScanBegin\(entry, r\);/, 'a status scan starts the progress poll with the known season');
like($js, qr/scope === 'episode' \? 'This episode already has subtitles' : 'This season already has subtitles'/,
	'a complete season or episode says so instead of doing nothing');
like($js, qr/force \? 'Checking the season…' : 'Generating subtitles…'/,
	'a forced press says Checking the season');
like($js, qr/var count = total > 0/,
	'the status line builds a completed count');
like($js, qr/done \+ ' of ' \+ total/,
	'and reads it as done of total');
like($js, qr/T\('Generating subtitles…'\) \+ \(count \? ' ' \+ count : ''\)/,
	'the first phase shows the count before it names a file');
like($js, qr/parseInt\(st\.season_total, 10\)/,
	'the folder total fills in before the runner\'s first row');
like($js, qr/remain = elapsed \/ done \* \(total - done\);/,
	'the estimate can fall back to the finished episodes');
like($js, qr/working \+= ' \(' \+ state\.ready \+ '\/' \+ state\.total \+ '\)';/,
	'the running button shows the season ready/total');
like($js, qr/musicSubtitleProgressPaint\(r\);\s*musicSubtitlePoll\(entry, url, tries \+ 1\);/, 
	'Always mode paints the same progress row');

# --- the CLI must be able to write WebVTT -----------------------------------
my $subtitle_src = read_file("$root/lib/JawnOS/Domain/Subtitle.pm");
like($subtitle_src, qr/sub music_subtitle_cli_writes_vtt\(/, 'the VTT capability is checked');
like($subtitle_src, qr/sub music_subtitle_cli_bin\(/, 'and a capable CLI is chosen');
like($subtitle_src, qr/my \$bin = &music_subtitle_cli_bin\(\)/, 'the transcriber uses it');
like($subtitle_src, qr/subtitles_model/, 'the model comes from a music setting');
like($subtitle_src, qr/subtitles_language/, 'and the language');
like($subtitle_src, qr/subtitles_threads/, 'and the thread count');
like($subtitle_src, qr/subtitles_vad/, 'and VAD');
like($subtitle_src, qr/subtitles_beam/, 'and beam search');
like($subtitle_src, qr/subtitles_context/, 'and the context window');
like($subtitle_src, qr/-map 0:a:0/, 'ffmpeg takes the first audio track');
like($subtitle_src, qr/--carry-initial-prompt/, 'the glossary rides in as the initial prompt');
like($subtitle_src, qr/sub music_subtitle_whisper\(\$file, \$out, \$progress = undef, \$opts = undef\)/, 'the transcriber takes per-run options');
like($subtitle_src, qr/sub music_subtitle_clean_vtt\(\$text, \$folder = undef\)/, 'the cleaner takes the folder');
like($subtitle_src, qr/music_subtitle_runner_start\(\$folder, \$file, \$force\)/, 'enqueue forwards force to the runner');
like($subtitle_src, qr/force => \(\$force \? 1 : 0\)/, 'and to the Minion fallback');
like($subtitle_src, qr/phase => 'starting', done => 0, total => \$total \+ 0/, 'the starting row carries the season total');
like($subtitle_src, qr/subtitle generate:/, 'failed episodes are logged');

my $cbin = "$pdir/fake-whisper-cli";
open(my $cf, '>', $cbin) or die $!;
print {$cf} "#!/bin/sh\nexec python whisper_tool.py cli \"\$@\"\n";
close $cf;
chmod 0755, $cbin;
open(my $tf, '>', "$pdir/whisper_tool.py") or die $!;
print {$tf} "def main():\n    pass\n";
close $tf;
ok(!subs::music_subtitle_cli_writes_vtt($cbin),
	'a wrapper whose whisper_tool.py has no VTT flags is refused');
open(my $tf2, '>', "$pdir/whisper_tool.py") or die $!;
print {$tf2} "def write_vtt(path, segments):\n    pass\n";
close $tf2;
ok(subs::music_subtitle_cli_writes_vtt($cbin),
	'a wrapper whose whisper_tool.py writes VTT is accepted');
my $native = "$pdir/fake-native";
open(my $nf, '>', $native) or die $!;
binmode $nf;
print {$nf} pack('C*', 0x7f, 0x45, 0x4c, 0x46, 0, 0, 0, 0);
close $nf;
chmod 0755, $native;
ok(subs::music_subtitle_cli_writes_vtt($native), 'a native binary is VTT-capable');


like($js, qr/generateRetry/, 'a dropped generate request is retried once');
unlike($js, qr/\bmusicSubtitlePending\b/,
	'the pending flag lives on the musicSubtitle state, not an undefined name');
like($js, qr/musicSubtitle\.pending\[key\] = 1;/,
	'a generate press marks the season pending');
like($js, qr/function musicSubtitleCancelButton\(\)/,
	'the cancel button has a lookup');
{
	my %defined = map { $_ => 1 } ($js =~ /function\s+(music(?:Subtitle|Intro)[A-Za-z0-9_]+)\s*\(/g);
	my %called = map { $_ => 1 } ($js =~ /\b(music(?:Subtitle|Intro)[A-Za-z0-9_]+)\s*\(/g);
	my @missing = grep { !$defined{$_} } sort keys %called;
	is_deeply(\@missing, [], 'every music intro/subtitle helper is defined')
		or diag('missing: ' . join(', ', @missing));
}
like($js, qr/delete musicSubtitle\.pending\[key\];/,
	'and the reply and the cancel clear it');
like($js, qr/var arm = 15000;/, 'the replace arm lasts fifteen seconds');
like($js, qr/musicSubtitleStatus\(armed, arm\)/,
	'and the first press says so on the status line');
like($help, qr/within fifteen seconds starts the run/, 'the help names the window');
like($subtitle_src, qr/sub music_subtitle_root\(/, 'the script paths come from the module root');
like($runner, qr/subtitle runner: started/, 'the runner logs its start and finish');


like($subtitle_src, qr/Claim the row with this runner's pid/, 'the runner claims its row with its pid at once');


like($markup, qr/id="<%= \$miss %>_cancel_subtitles"/, 'the subtitle panel has a Cancel button');
like($routes, qr/action eq 'cancel'/, 'the subtitle route cancels');
like($js, qr/click', '\.music_cancel_subtitles'/, 'the cancel button is wired');
like($js, qr/musicSubtitle\.cancelled\[/, 'Always mode is suppressed after a cancel');
like($subtitle_src, qr/sub music_subtitle_cancel\(/, 'the domain cancels a subtitle run');
like($subtitle_src, qr/job_runner_pid\('subtitle_generate_runner\.pl'/, 'a runner outside the cache is found by its process');

# --- a runner found only by its process is visible and cancellable -----------
%T665_CACHE = ();
*subs::job_runner_pid = sub { return 4321 };
my $fallback = subs::music_subtitle_scan_status($dir, "$pdir/Ready.mp4");
is($fallback->{'state'}, 'scanning', 'a runner found by its process is scanning');
is($fallback->{'phase'}, 'running', 'and names its phase');

# --- cancel clears the job and the temp files, and stops the runner ----------
*subs::job_runner_pid = sub { return 0 };
my $stopped = 0;
*subs::job_runner_stop = sub { $stopped++; return 1 };
%T665_CACHE = ('subtitle_job' => { pid => 4321, runner => 1, at => time, phase => 'whisper' });
my $cancel_vtt = "$dir/Keep Me.mp4.vtt";
open(my $kh, '>', $cancel_vtt) or die $!;
print {$kh} "WEBVTT\n\n00:01.000 --> 00:02.000\nKeep\n";
close $kh;
my $tmp_one = "$dir/Show S01E01.mp4.subtitleAB12.vtt";
my $tmp_two = "$dir/Show S01E01.mp4.vtt.tmpCD34";
open(my $t1, '>', $tmp_one) or die $!; print {$t1} "x"; close $t1;
open(my $t2, '>', $tmp_two) or die $!; print {$t2} "x"; close $t2;
my $cancel = subs::music_subtitle_cancel($dir, "$dir/Show S01E01.mp4");
is($cancel->{'cancelled'}, 1, 'the cancel reports the runner stopped');
is($cancel->{'pid'}, 4321, 'and names the runner pid');
is($stopped, 1, 'the runner is stopped once');
ok(!exists $T665_CACHE{'subtitle_job'}, 'the job row is cleared');
ok(!-e $tmp_one, 'an in-flight whisper file is removed');
ok(!-e $tmp_two, 'an in-flight extraction file is removed');
ok(-e $cancel_vtt, 'a validated sidecar is kept');

# --- force reaches the runner and bypasses an existing sidecar ----------------
our @T665_START;
{
	no warnings 'redefine';
	*subs::music_subtitle_runner_start = sub { @T665_START = @_; return 1 };
	*subs::cache_get = sub { return undef };
	*subs::job_runner_pid = sub { return 0 };
}
my $ready_file = "$dir/Show S01E01.mp4";
is($real_enqueue->($dir, $ready_file, 0), 0,
	'an existing sidecar is not queued again');
@T665_START = ();
is($real_enqueue->($dir, $ready_file, 1), 1,
	'a forced press bypasses the existing sidecar');
is($T665_START[1], $ready_file, 'and names that episode');
is($T665_START[2], 1, 'and tells the runner to force');

# --- the recogniser settings and the glossary prompt -------------------------
our %T665_SETTINGS;
{
	no warnings 'redefine';
	*subs::setting_grabber = sub {
		my $args = shift;
		return $T665_SETTINGS{$args->{'setting'}};
	};
}
my $options_for = $subs::music_subtitle_options;
ok(ref $options_for eq 'CODE', 'the recogniser options are reachable');

# The glossary module is now on the trunk, so a folder with no file would
# generate a prompt-only glossary. The default-options case wants no prompt, so
# stub the lookup until the glossary assertions below replace it.
{
	no warnings 'redefine';
	*subs::subtitle_glossary_for = sub { return { prompt => '', replacements => {} } };
}

my $opts = $options_for->($dir, {});
is($opts->{'model'}, 'base', 'the default model is base');
is($opts->{'language'}, 'auto', 'the default language is auto-detect');
is($opts->{'threads'}, 4, 'the default is four threads');
is($opts->{'vad'}, 0, 'VAD is off by default');
is($opts->{'beam'}, 0, 'beam search is off by default');
is($opts->{'context'}, -1, 'the context default is whisper\'s own');
is($opts->{'prompt'}, '', 'and there is no prompt without a glossary');

%T665_SETTINGS = (
	subtitles_model     => 'small.en-q5_1',
	subtitles_language  => 'en',
	subtitles_threads   => 2,
	subtitles_vad       => 1,
	subtitles_beam      => 5,
	subtitles_context   => 0,
);
$opts = $options_for->($dir, {});
is($opts->{'model'}, 'small.en-q5_1', 'the model setting wins');
is($opts->{'language'}, 'en', 'and the language');
is($opts->{'threads'}, 2, 'and the threads');
is($opts->{'vad'}, 1, 'and VAD');
is($opts->{'beam'}, 5, 'and the beam size');
is($opts->{'context'}, 0, 'and a zero context (no reuse)');

{
	no warnings 'redefine';
	*subs::subtitle_glossary_for = sub { return $_[0] =~ m{/Show\z} ? 'Jawn, Zed, Alica' : '' };
}
$opts = $options_for->("$dir/Show", {});
like($opts->{'prompt'}, qr/Jawn, Zed/, 'a folder glossary becomes the prompt');
$opts = $options_for->("$dir/Show", { prompt => 'A different prompt' });
is($opts->{'prompt'}, 'A different prompt', 'an explicit prompt overrides the glossary');
%T665_SETTINGS = ();

# --- the cleaner applies a glossary to cue text only ------------------------
{
	no warnings 'redefine';
	*subs::subtitle_glossary_apply = sub {
		my ($folder, $text) = @_;
		return $text unless defined $folder && $folder eq '/show/one';
		$text =~ s/\bAlice\b/Alicia/g;
		return $text;
	};
}
my $gloss_raw = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nAlice spoke.\n";
my $glossed = subs::music_subtitle_clean_vtt($gloss_raw, '/show/one');
like($glossed, qr/Alicia spoke\./, 'the glossary rewrites cue text');
like($glossed, qr/00:00:01\.000 --> 00:00:02\.000/, 'and leaves the timestamp alone');
my $plain = subs::music_subtitle_clean_vtt($gloss_raw, '/show/two');
like($plain, qr/Alice spoke\./, 'another folder keeps the original words');


done_testing();

# tests-for: lib/JawnOS/Manager/Part38.pm lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Routes/manager_misc.pm templates/apps/music/track_rows.html.ep public/js/music.js public/css/music.css perl/Music/07_song_maker.pl
# covers:    A folder of videos is one cached montage sheet: every video gets a
#           stable tile, the missing posters are made once in one bounded
#           background job, the row draws its own tile from the sheet (never a
#           per-row /file_open?thumb=ya), and the client polls until a pending
#           folder is ready.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

# The part is package Manager and reaches subs:: only at call time, so it loads
# on its own once the harness has loaded subroutines.pl.
require(root() . '/lib/JawnOS/Manager/Part38.pm');

sub source { return read_file(root() . '/' . $_[0]) }

# --- the folder listing and the poster name ---------------------------------
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/.thumbs");
write_file("$dir/Episode 1.mkv", 'x');
write_file("$dir/Episode 2.mp4", 'x');
write_file("$dir/Episode 3.mp4.enc", 'x');
write_file("$dir/notes.txt", 'x');
write_file("$dir/.hidden.mp4", 'x');
make_path("$dir/not-a-file.mp4");

my $names = Manager::music_montage_video_names($dir, 1);
is_deeply($names,
	['Episode 1.mkv', 'Episode 2.mp4', 'Episode 3.mp4.enc'],
	'only the video files are tiles, sorted, with a sealed episode included');

is(Manager::music_montage_poster_path($dir, 'Episode 2.mp4'),
	"$dir/.thumbs/Episode 2.png", 'the poster drops the video extension');
is(Manager::music_montage_poster_path($dir, 'Episode 3.mp4.enc'),
	"$dir/.thumbs/Episode 3.mp4.png", 'a sealed episode drops only the .enc wrapper');

# --- the tile maths ----------------------------------------------------------
my @seven = map { "E$_.mp4" } 1 .. 7;
my $layout = Manager::music_montage_layout(\@seven);
is($layout->{'cols'}, 6, 'six tiles across');
is($layout->{'tile'}, 200, 'a tile is 200px');
is($layout->{'rows'}, 2, 'seven tiles make two rows');
is_deeply($layout->{'files'}->{'E1.mp4'}, { x => 0, y => 0 }, 'the first tile is at the origin');
is_deeply($layout->{'files'}->{'E6.mp4'}, { x => 1000, y => 0 }, 'the sixth ends the first row');
is_deeply($layout->{'files'}->{'E7.mp4'}, { x => 0, y => 200 }, 'the seventh wraps to the second row');

my $single = Manager::music_montage_layout(['only.mp4']);
is($single->{'rows'}, 1, 'one video is one row');
is_deeply($single->{'files'}->{'only.mp4'}, { x => 0, y => 0 }, 'and sits at the origin');

# --- the signature follows the poster cache ---------------------------------
my $sig_empty = Manager::music_montage_signature($dir, $names);
like($sig_empty, qr/^[0-9a-f]{64}$/, 'the signature is a hash');
is(Manager::music_montage_signature($dir, $names), $sig_empty,
	'the same files and posters give the same signature');

write_file("$dir/.thumbs/Episode 1.png", 'P' x 2000);
write_file("$dir/.thumbs/Episode 1.png.mean", '0.2000');
my $sig_one = Manager::music_montage_signature($dir, $names);
isnt($sig_one, $sig_empty, 'a new poster changes the signature');

write_file("$dir/.thumbs/Episode 1.png", 'Q' x 3000);
write_file("$dir/.thumbs/Episode 1.png.mean", '0.2000');
my $sig_two = Manager::music_montage_signature($dir, $names);
isnt($sig_two, $sig_one, 'a replaced poster changes it again');

# --- the poster command matches the request path ----------------------------
like(Manager::music_montage_poster_command('/shows/E1.mp4', 1300),
	qr{^ffmpeg -nostdin -ss '00:02:00\.020' -i '/shows/E1\.mp4' -vframes 1 -c:v png -f image2pipe - \| magick - -resize 200x200 -$},
	'a long episode takes its poster at the same frame the request path uses');

# --- a ready manifest --------------------------------------------------------
my $sig = Manager::music_montage_signature($dir, $names);
my $ready_layout = Manager::music_montage_layout($names);
write_file("$dir/.thumbs/.montage.png", "\x89PNG\r\n\x1a\nfake sheet");
write_file("$dir/.thumbs/.montage.json", encode_json({
	sig => $sig,
	cols => $ready_layout->{'cols'},
	tile => $ready_layout->{'tile'},
	rows => $ready_layout->{'rows'},
	files => $ready_layout->{'files'},
}));

my @jobs;
{
	no warnings 'redefine';
	local *subs::subprocessor = sub {
		push @jobs, { name => $_[1]->{'name'}, fork => $_[1]->{'fork'}, body => $_[0] };
		return 1;
	};

	my $status = Manager::music_montage_status($dir);
	is($status->{'ready'}, 1, 'a matching manifest is ready');
	like($status->{'url'}, qr{^/manager/music/montage\?folder=.*&format=png&v=[0-9a-f]{16}$},
		'the tile URL names the folder and the sheet version');
	is_deeply($status->{'files'}->{'Episode 2.mp4'}, { x => 200, y => 0 },
		'each file carries its tile position');
	is(scalar @jobs, 0, 'a ready sheet starts no background job');

	# A changed poster makes the sheet stale: start one job, and while its
	# marker stands a second poll does not start another.
	write_file("$dir/.thumbs/Episode 2.png", 'R' x 2000);
	write_file("$dir/.thumbs/Episode 2.png.mean", '0.2000');
	my $stale = Manager::music_montage_status($dir);
	is($stale->{'ready'}, 0, 'a changed poster is not ready');
	is(scalar @jobs, 1, 'the first poll starts the folder job');
	is($jobs[0]->{'name'}, 'music montage', 'the job is named');
	is($jobs[0]->{'fork'}, 1, 'the job is forced into its own process, never the request worker');
	is(ref $jobs[0]->{'body'}, 'CODE', 'the job carries the build body');

	my $again = Manager::music_montage_status($dir);
	is($again->{'ready'}, 0, 'the marker still answers pending');
	is(scalar @jobs, 1, 'a second poll while the job runs starts no second job');

	# A marker left by a killed child is abandoned after the bound.
	my $lock = "$dir/.thumbs/.montage.lock";
	ok(-e $lock, 'the job marker exists');
	my $old = time() - 2000;
	utime($old, $old, $lock);
	Manager::music_montage_status($dir);
	is(scalar @jobs, 2, 'an abandoned marker is reclaimed and the job starts again');
}

# --- a blank frame is not a poster ------------------------------------------
my $blankdir = tempdir(CLEANUP => 1);
make_path("$blankdir/.thumbs");
write_file("$blankdir/Episode 1.mp4", 'x');
write_file("$blankdir/Episode 2.mp4", 'x');
# A black leader frame is a valid PNG of a few hundred bytes; a drawn 200px
# tile is kilobytes. The black one must not count as a finished poster.
write_file("$blankdir/.thumbs/Episode 1.png", 'B' x 300);
write_file("$blankdir/.thumbs/Episode 2.png", 'P' x 2000);
write_file("$blankdir/.thumbs/Episode 2.png.mean", '0.2000');
ok(!Manager::music_montage_poster_ready($blankdir, 'Episode 1.mp4'),
	'a tiny black frame is not a poster');
ok(Manager::music_montage_poster_ready($blankdir, 'Episode 2.mp4'),
	'a drawn frame is');
my $sig_blank = Manager::music_montage_signature($blankdir, ['Episode 1.mp4', 'Episode 2.mp4']);
write_file("$blankdir/.thumbs/Episode 1.png.none", 'blank');
ok(Manager::music_montage_poster_ready($blankdir, 'Episode 1.mp4'),
	'a known-blank marker settles the poster');
isnt(Manager::music_montage_signature($blankdir, ['Episode 1.mp4', 'Episode 2.mp4']), $sig_blank,
	'and the marker changes the signature, so the sheet is rebuilt once');

# --- an old /file_open thumb is adopted without decoding the video -----------
# Populating a library left posters that predate the `.mean` sidecar. The build
# reads the poster's own brightness and keeps a bright one, so a good thumb is
# not decoded again; a dark one still falls through to the ffmpeg path.
my $adoptdir = tempdir(CLEANUP => 1);
make_path("$adoptdir/.thumbs");
write_file("$adoptdir/Episode 1.mp4", 'x');
write_file("$adoptdir/Episode 2.mp4", 'x');
write_file("$adoptdir/.thumbs/Episode 1.png", 'P' x 2000);   # bright, no sidecar
write_file("$adoptdir/.thumbs/Episode 2.png", 'B' x 2000);   # dark, no sidecar
write_file("$adoptdir/.thumbs/.blank.png", 'X' x 2000);

my @commands;
{
	no warnings 'redefine';
	no warnings 'once';
	local *Manager::thumb_generation_slot = sub {
		open(my $fh, '<', $0) or return undef;
		return $fh;
	};
	local *Manager::native_thumb_png = sub { return undef };
	local *Manager::run_thumb_command = sub {
		my ($command) = @_;
		push @commands, $command;
		if ($command =~ /magick identify/ && $command =~ /'([^']+)'\s*$/) {
			my $image = -e $1 ? read_file($1) : '';
			return $image =~ /P/ ? '0.2000' : '0.0100';
		}
		if ($command =~ /magick montage/ && $command =~ /'png:([^']+)'/) {
			write_file($1, "\x89PNG\r\n\x1a\nsheet");
			return '';
		}
		return 'F' x 1100 if $command =~ /-vframes 1/;
		return '';
	};

	ok(Manager::music_montage_build($adoptdir, undef), 'the build finishes');

	my @decode1 = grep { /Episode 1\.mp4/ && /-vframes 1/ } @commands;
	is(scalar @decode1, 0, 'a bright old thumb is adopted, not decoded again');
	is(read_file("$adoptdir/.thumbs/Episode 1.png.mean"), '0.2000',
		'and its pixel brightness is recorded as the sidecar');
	my @decode2 = grep { /Episode 2\.mp4/ && /-vframes 1/ } @commands;
	ok(scalar @decode2 > 0, 'a dark old thumb still takes a fresh decode');
	ok(-e "$adoptdir/.thumbs/.montage.png", 'the sheet is written from the tiles');
	ok(-e "$adoptdir/.thumbs/.montage.json", 'and the manifest names the layout');
}

# The season's manifest is refreshed for the row test below: the changed poster
# above left it stale on purpose.
my $fresh_sig = Manager::music_montage_signature($dir, $names);
my $fresh_layout = Manager::music_montage_layout($names);
write_file("$dir/.thumbs/.montage.json", encode_json({
	sig => $fresh_sig,
	cols => $fresh_layout->{'cols'},
	tile => $fresh_layout->{'tile'},
	rows => $fresh_layout->{'rows'},
	files => $fresh_layout->{'files'},
}));

# A row whose cached sheet predates a poster change is pending, so the client
# polls and the build repaints the tile instead of serving a black one.
my $manifest = decode_json(read_file("$dir/.thumbs/.montage.json"));
$manifest->{'sig'} = 'stale';
write_file("$dir/.thumbs/.montage.json", encode_json($manifest));
my $waiting = Manager::music_montage_row({ type => 'video', filename => "$dir/Episode 2.mp4" });
is($waiting->{'ready'}, 0, 'a stale sheet makes the row pending');
write_file("$dir/.thumbs/.montage.json", encode_json({
	sig => $fresh_sig,
	cols => $fresh_layout->{'cols'},
	tile => $fresh_layout->{'tile'},
	rows => $fresh_layout->{'rows'},
	files => $fresh_layout->{'files'},
}));

# --- one row's tile ----------------------------------------------------------
my $tile = Manager::music_montage_row({ type => 'video', filename => "$dir/Episode 2.mp4" });
is($tile->{'ready'}, 1, 'a row in a ready folder draws from the sheet');
is($tile->{'x'}, 200, 'with its own x');
is($tile->{'y'}, 0, 'and y');
like($tile->{'url'}, qr/format=png/, 'pointing at the PNG endpoint');

is(Manager::music_montage_row({ type => 'audio', filename => "$dir/Episode 2.mp4" }),
	undef, 'an audio row keeps its own cover path');
is(Manager::music_montage_row({ type => 'video', filename => "$dir/Episode 2.mp4", remote_uuid => 'peer' }),
	undef, 'a peer file keeps the relay path');
is(Manager::music_montage_row({ type => 'video', filename => "$dir/Episode 2.mp4", archive => 1 }),
	undef, 'an archived file keeps the relay path');

my $lone = tempdir(CLEANUP => 1);
write_file("$lone/only.mp4", 'x');
is(Manager::music_montage_row({ type => 'video', filename => "$lone/only.mp4" }),
	undef, 'a folder with one video is not a season');

# --- the route, the template and the client ---------------------------------
my $controller = source('lib/JawnOS/Controller/manager_misc.pm');
my $routes     = source('lib/JawnOS/Routes/manager_misc.pm');
my $template   = source('templates/apps/music/track_rows.html.ep');
my $js         = source('public/js/music.js');
my $css        = source('public/css/music.css');
my $music      = source('perl/Music/07_song_maker.pl');
my $part38     = source('lib/JawnOS/Manager/Part38.pm');

like($routes, qr/\[58318, 'get', '\/manager\/music\/montage', 'action_58318'\]/,
	'the montage route is in the route table');
like($controller, qr/sub action_58318\b/, 'and the action exists');
like($controller, qr/media_path_allowed/, 'the folder is a validated media path');
like($controller, qr/music_montage_status/, 'the JSON answer is the manifest status');
like($controller, qr/lc\(\$c->param\('format'\) \/\/ ''\) eq 'png'/,
	'format=png serves the sheet');

like($template, qr/music_montage_tile/, 'the row draws a montage tile');
like($template, qr/data-montage-folder=/, 'the tile names its folder');
like($template, qr/data-montage-file=/, 'and its own file');
like($template, qr/data-montage-pending="1"/, 'a not-ready tile is marked pending');
like($template, qr/--montage-url:url\(/, 'a ready tile carries the sheet URL');
like($template, qr/--montage-x:/, 'and its tile position');
my $montage_branch = index($template, "ref \$montage eq 'HASH'");
my $poster_branch  = index($template, 'thumb=ya');
ok($montage_branch >= 0 && $poster_branch > $montage_branch,
	'the montage branch wins over the per-row poster branch');

like($js, qr{url: '/manager/music/montage'}, 'the client asks the montage route');
like($js, qr/querySelectorAll\('\[data-montage-pending\]'\)/, 'it polls only pending tiles');
like($js, qr/setProperty\('--montage-url'/, 'and paints the tile when ready');
like($js, qr/setProperty\('--montage-x'/, 'including its position');
like($js, qr/MutationObserver/, 'a re-rendered list is scanned again');

like($css, qr/music_montage_tile/, 'the sheet tile has a style');
like($css, qr/--music_montage_scale:\s*0\.28/, 'the 56px card scales the 200px tile');
like($css, qr/--music_montage_scale:\s*0\.21/, 'the 42px phone card scales it too');

like($music, qr/exists \$JawnOS::Manager::Index::SUB\{'music_montage_row'\}/,
	'the row gate asks the Manager index, which names the lazy helper');
unlike($music, qr/defined &music_montage_row/,
	'a forward declaration does not define the sub, so defined() never opens the gate');
like($part38, qr/\$log->error\('music montage: '/, 'a build that does not finish leaves a reason in the manager log');
unlike($part38, qr/&utime\b/, 'a builtin is called as a builtin, not through Manager::AUTOLOAD');
like($part38, qr/sub music_montage_poster_ready/, 'a blank poster is recognised, not counted as done');
like($part38, qr/read_file\(\$poster\)/, 'an old poster is read from its own pixels before the video is decoded');
like($part38, qr/sub music_montage_duration/, 'the build probes a duration the cache lacks');
like($part38, qr/format=duration/, 'with a cheap ffprobe');
like($part38, qr/music_montage_signature\(\$folder, \$names\)/, 'the row checks the sheet is current');
like($part38, qr/music_montage_poster_command_at/, 'and tries an explicit seek');
like($music, qr/music_montage_row\(\$f\)/, 'a probed video row asks for its tile');
like($music, qr/\$entry->\{'montage'\} = \$f->\{'montage'\}/,
	'the manifest entry carries the layout');
like($music, qr/montage => \(ref \$entry->\{'montage'\} eq 'HASH'/,
	'and a scrolled row restores it');

like($music, qr/if \(\+\+\$since_flush >= 8\) \{ &music_flush_information\(\$ctx\); \$since_flush = 0; \}/,
	'a scrolled window persists its probes as it goes');
like($music, qr/if \(\+\+\$probed_since_flush >= 8\)/,
	'the first window persists its probes too');
like($music, qr/\@wanted = \@wanted\[0 \.\. 499\] if scalar \@wanted > 500;/,
	'a scroll probe burst is bounded to the window cap');

done_testing();

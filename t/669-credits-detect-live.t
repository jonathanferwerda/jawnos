# suite: nightly
# tests-for: scripts/credits_detect.pl
# covers:    The credits detector end to end on a generated 70-second clip:
#            black until 45 s, then two lines of credit text. The OCR pass must
#            find a run that starts at the text and ends at the file. This is a
#            nightly test because it needs ffmpeg, tesseract and a font, and the
#            OCR of a real frame is slower than the rest of the scoped suite.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();

sub has_cmd {
	my $name = shift;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		return 1 if -x "$dir/$name";
	}
	return 0;
}

plan skip_all => 'ffmpeg, ffprobe and tesseract are needed for the live credits check'
	unless has_cmd('ffmpeg') && has_cmd('ffprobe') && has_cmd('tesseract');
my $font = '/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf';
plan skip_all => 'no DejaVu font for the fixture' unless -f $font;

my $tmp = tempdir(CLEANUP => 1);
my $video = "$tmp/credits.mp4";
my $filter = "drawtext=fontfile=$font:text='JOHN DOE PRODUCER DIRECTOR':x=60:y=90:fontsize=30:fontcolor=white:enable='gte(t,45)',"
	. "drawtext=fontfile=$font:text='CAMERA EDITOR SOUND MUSIC':x=60:y=150:fontsize=30:fontcolor=white:enable='gte(t,45)'";
my $rc = system(
	'ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'color=c=black:s=640x360:d=70',
	'-vf', $filter, '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-y', $video,
);
plan skip_all => 'the fixture could not be built' if $rc != 0;

my $err = gensym;
my $pid = open3(
	my $in, my $out, $err,
	$^X, "$root/scripts/credits_detect.pl",
	'--json', '--tail', '30', '--step', '5', '--file', $video,
);
close $in;
binmode $out;
binmode $err;
local $/;
my $json = <$out> // '';
my $stderr = <$err> // '';
waitpid($pid, 0);

my $report = eval { decode_json($json) };
ok($report && $report->{'ok'}, 'the generated clip is scanned');
my $episodes = (ref $report->{'episodes'} eq 'ARRAY') ? $report->{'episodes'} : [];
is(scalar @{$episodes}, 1, 'one credits window is reported') or diag($stderr);
if (@{$episodes}) {
	my $window = $episodes->[0];
	cmp_ok($window->{'start'}, '>=', 40, 'the start is not before the credits');
	cmp_ok($window->{'start'}, '<=', 55, 'and is near the first credit frame');
	cmp_ok($window->{'end'}, '>=', 65, 'the window reaches the end of the file');
}

done_testing();

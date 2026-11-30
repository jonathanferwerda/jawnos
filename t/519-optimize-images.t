# tests-for: scripts/optimize_images.pl
# covers:    report-only leaves every byte alone, --write installs a smaller valid
#           PNG, and a non-PNG is never touched

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

# The script's whole promise is that the default is read-only and the write path
# swaps in a smaller file that is still a PNG. A temp directory with a real
# ImageMagick PNG (saved at compression level 0, so level 9 has room to win) is
# enough to pin both, without touching the tracked inventory.

my $have_magick  = system('sh', '-c', 'command -v magick >/dev/null 2>&1') == 0;
my $have_convert = system('sh', '-c', 'command -v convert >/dev/null 2>&1') == 0;
plan skip_all => 'ImageMagick (magick or convert) is not installed'
	unless $have_magick || $have_convert;

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
my $png  = "$dir/test.png";
my $txt  = "$dir/notes.txt";
my $text = "not a png\n";

# ImageMagick 7 spells the CLI `magick`; a 6 install only has `convert`.
my $generator = $have_magick ? 'magick' : 'convert';
my $status = system(
	$generator, '-size', '64x64', 'gradient:',
	'-define', 'png:compression-level=0', $png,
);
is($status, 0, 'ImageMagick generated the fixture PNG') or BAIL_OUT('no fixture to test');
ok(-s $png, 'the fixture is not empty');
chmod 0640, $png;
write_file($txt, $text);

sub run_script {
	my @args = @_;
	my $err  = gensym;
	my $pid  = open3(my $in, my $out, $err, $^X, "$root/scripts/optimize_images.pl", @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub leftovers {
	opendir(my $dh, $dir) or return ();
	my @names = grep { /^\.optimize-images-/ } readdir $dh;
	closedir $dh;
	return sort @names;
}

my $before      = read_file($png, binmode => ':raw');
my $before_size = length $before;

# --- no --write: a report, and not one changed byte --------------------------
{
	my ($rc, $out) = run_script('--paths', $dir, '--min-bytes', '1');
	is($rc, 0, 'the report run exits 0');
	is(read_file($png, binmode => ':raw'), $before, 'the PNG is byte-identical after a report run');
	is(read_file($txt), $text, 'and the non-PNG is untouched');
	is_deeply([leftovers()], [], 'and no temp file is left behind');
	like($out, qr/^files considered: 1$/m, 'the summary counts the one PNG');
	like($out, qr/percent: \d+\.\d+%/, 'and reports the saving');
	like($out, qr/report only/, 'and says nothing was written');
}

# --- --write: a smaller file that is still a PNG -----------------------------
{
	my ($rc, $out) = run_script('--paths', $dir, '--min-bytes', '1', '--write');
	is($rc, 0, 'the write run exits 0');
	my $after = read_file($png, binmode => ':raw');
	ok(length $after, 'the PNG is still non-empty');
	is(substr($after, 0, 8), "\x89PNG\r\n\x1a\n", 'it still begins with the PNG magic');
	cmp_ok(length($after), '<=', $before_size, 'and is no larger than the original');
	cmp_ok(length($after), '<', $before_size, 'the level-9 recipe actually had room to shrink it');
	like($out, qr/^files improved: 1$/m, 'the summary counts the improvement');
	is(read_file($txt), $text, 'the non-PNG is still untouched');
	is_deeply([leftovers()], [], 'and no temp file is left behind');
	is((stat($png))[2] & 07777, 0640, 'the original file mode is preserved');
}

done_testing();

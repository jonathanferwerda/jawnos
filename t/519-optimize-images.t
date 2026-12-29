# tests-for: scripts/optimize_images.pl
# covers:    report-only leaves every byte alone, --write installs a smaller valid
#           PNG, and a non-PNG is never touched

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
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
# The SVG decoder is a separate ImageMagick package on some distros (Ubuntu's
# libmagickcore-*-extra, which --no-install-recommends skips), so the SVG half
# of the cache test skips rather than failing on a box without it.
my $formats = `$generator -list format 2>/dev/null`;
my $have_svg = ($formats =~ /^\s*(?:SVG|MSVG)\b/m) ? 1 : 0;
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

# --- the content-negotiation cache -------------------------------------------
# A separate project root keeps the cache fixture off the tracked inventory.
# The sidecar is lossless: the app serves it to a browser that accepts WebP,
# and the PNG reference never changes.
{
	my $proj = tempdir(CLEANUP => 1);
	make_path("$proj/public/images");
	my $src = "$proj/public/images/tile.png";
	my $made = system(
		$generator, '-size', '64x64', 'gradient:',
		'-define', 'png:compression-level=0', $src,
	);
	is($made, 0, 'the cache fixture PNG is generated');
	my $png_before = read_file($src, binmode => ':raw');

	my $cache = "$proj/webp-cache";
	my ($rc, $out, $err) = run_script(
		'--root', $proj, '--paths', 'public/images', '--min-bytes', '1',
		'--webp-cache', $cache,
	);
	is($rc, 0, 'the WebP cache run exits 0') or diag($err);
	is(read_file($src, binmode => ':raw'), $png_before,
		'the cache run does not rewrite the PNG');

	my $sidecar = "$cache/public/images/tile.png.webp";
	ok(-s $sidecar, 'a lossless WebP sidecar is written');
	my $bytes = read_file($sidecar, binmode => ':raw');
	is(substr($bytes, 0, 4), 'RIFF', 'the sidecar is a RIFF file');
	is(substr($bytes, 8, 4), 'WEBP', 'and names WebP');
	like($out, qr/^webp cache: 1\b/m, 'the summary counts the cache file');

	my $mtime = (stat $sidecar)[9];
	($rc, $out, $err) = run_script(
		'--root', $proj, '--paths', 'public/images', '--min-bytes', '1',
		'--webp-cache', $cache,
	);
	is($rc, 0, 'the second cache run exits 0');
	is((stat $sidecar)[9], $mtime, 'a fresh sidecar is kept without --force');
	like($out, qr/1 kept/, 'and the summary says so');

	# A checkout moves the source's mtime without changing its bytes. The
	# content fingerprint keeps the sidecar and moves its clock with the source,
	# so the runtime's mtime guard keeps serving it instead of the PNG.
	my $checkout = (stat $src)[9] + 100;
	utime($checkout, $checkout, $src);
	my $sidecar_before = read_file($sidecar, binmode => ':raw');
	($rc, $out, $err) = run_script(
		'--root', $proj, '--paths', 'public/images', '--min-bytes', '1',
		'--webp-cache', $cache, '--webp-cache-only',
	);
	is($rc, 0, 'the mtime-only run exits 0');
	like($out, qr/1 kept/, 'the content fingerprint keeps the sidecar');
	is(read_file($sidecar, binmode => ':raw'), $sidecar_before,
		'and its bytes are not re-encoded');
	cmp_ok((stat $sidecar)[9], '>=', (stat $src)[9],
		'and its clock moved with the source');

	# A changed image is re-encoded.
	my $changed = system(
		$generator, '-size', '32x32', 'gradient:red-blue',
		'-define', 'png:compression-level=0', $src,
	);
	is($changed, 0, 'the changed fixture PNG is generated');
	($rc, $out, $err) = run_script(
		'--root', $proj, '--paths', 'public/images', '--min-bytes', '1',
		'--webp-cache', $cache, '--webp-cache-only',
	);
	is($rc, 0, 'the changed-image run exits 0');
	like($out, qr/^webp cache: 1\b/m, 'the changed image is re-encoded');
	unlike($out, qr/1 kept/, 'and the old sidecar is not kept');
	isnt(read_file($sidecar, binmode => ':raw'), $sidecar_before,
		'the sidecar bytes changed');

	# --webp-cache-only is the pull-hook path: refresh the mirror, skip the PNG
	# decode pass entirely (a stat per image, not an ImageMagick run).
	unlink $sidecar;
	my $png_only_before = read_file($src, binmode => ':raw');
	($rc, $out, $err) = run_script(
		'--root', $proj, '--paths', 'public/images', '--min-bytes', '1',
		'--webp-cache', $cache, '--webp-cache-only',
	);
	is($rc, 0, 'the cache-only run exits 0') or diag($err);
	ok(-s $sidecar, 'cache-only writes a missing sidecar');
	is(read_file($src, binmode => ':raw'), $png_only_before,
		'cache-only never touches the PNG');
	like($out, qr/^webp cache: 1\b/m, 'the cache summary is printed');
	unlike($out, qr/^files considered:/m, 'the PNG pass is skipped');

	# An icon-set SVG feeds the same cache as a 128-square raster even though the
	# vector source is ~1 KB and the WebP is larger: the browser must decode a
	# bitmap, not build a full SVG document per icon. The source is never rewritten.
	SKIP: {
		skip 'ImageMagick has no SVG decoder on this machine', 6 unless $have_svg;
		make_path("$proj/public/icons/sets/gnome_dark");
		my $svg_src = read_file("$root/public/icons/sets/gnome_dark/play.svg");
		write_file("$proj/public/icons/sets/gnome_dark/play.svg", $svg_src);
		my $svg_sidecar = "$cache/public/icons/sets/gnome_dark/play.svg.webp";
		($rc, $out, $err) = run_script(
			'--root', $proj, '--paths', 'public/icons', '--min-bytes', '0',
			'--webp-cache', $cache, '--webp-cache-only',
		);
		is($rc, 0, 'the SVG cache run exits 0') or diag($err);
		is(read_file("$proj/public/icons/sets/gnome_dark/play.svg"), $svg_src,
			'the SVG source is untouched');
		ok(-s $svg_sidecar, 'the SVG gets a WebP sidecar');
		my $svg_webp = read_file($svg_sidecar, binmode => ':raw');
		is(substr($svg_webp, 0, 4), 'RIFF', 'the SVG sidecar is a RIFF file');
		is(substr($svg_webp, 8, 4), 'WEBP', 'and names WebP');
		like($out, qr/^webp cache: 1\b/m, 'the summary counts the SVG raster');
		my $corner = `$generator \Q$svg_sidecar\E -crop 1x1+1+1 +repage txt:- 2>/dev/null`;
		like($corner, qr/#00000000|\bnone\b/i,
			'the SVG raster keeps a transparent corner (-background none precedes the input)');

		# A sidecar built by an older raster recipe (its stored signature lacks the
		# recipe marker) must be rebuilt rather than kept, because the vector bytes
		# did not change. This is how the white-corner mirror is retired after deploy.
		write_file("$svg_sidecar.sig", "497:old\n");
		($rc, $out, $err) = run_script(
			'--root', $proj, '--paths', 'public/icons', '--min-bytes', '0',
			'--webp-cache', $cache, '--webp-cache-only',
		);
		is($rc, 0, 'the old-recipe SVG cache run exits 0') or diag($err);
		like($out, qr/^webp cache: 1\b/m, 'a sidecar with an old raster recipe is re-encoded');
		unlike($out, qr/1 kept/, 'and not kept');

		# The rebuild an old-recipe sig triggers is the alpha-preserving raster, not
		# the flattened white-corner sidecar the live mirror was stuck serving.
		my $rebuilt = read_file($svg_sidecar, binmode => ':raw');
		is(substr($rebuilt, 0, 4), 'RIFF', 'the invalidation rebuild is a WebP RIFF file');
		is(substr($rebuilt, 8, 4), 'WEBP', 'and names WebP');
		my $rebuilt_corner = `$generator \Q$svg_sidecar\E -crop 1x1+1+1 +repage txt:- 2>/dev/null`;
		like($rebuilt_corner, qr/#00000000|\bnone\b/i,
			'the old-recipe rebuild keeps the transparent corner (alpha preserved)');
	}

	# A clipPath plate: ImageMagick's internal SVG renderer ignores clip-path, so
	# a rotated band reaches the corner and the sidecar loses its alpha. The script
	# must rasterize a clipped SVG with a clipPath-aware tool.
	SKIP: {
		my $have_clip = system('sh', '-c',
			'command -v rsvg-convert >/dev/null 2>&1 || command -v gdk-pixbuf-thumbnailer >/dev/null 2>&1') == 0;
		skip 'no clipPath-aware SVG rasterizer (rsvg-convert or gdk-pixbuf-thumbnailer)', 4
			unless $have_clip;
		make_path("$proj/public/icons/sets/psychedelic_dark");
		my $clip_src = read_file("$root/public/icons/sets/psychedelic_dark/ticket.svg");
		write_file("$proj/public/icons/sets/psychedelic_dark/ticket.svg", $clip_src);
		my $clip_sidecar = "$cache/public/icons/sets/psychedelic_dark/ticket.svg.webp";
		($rc, $out, $err) = run_script(
			'--root', $proj, '--paths', 'public/icons', '--min-bytes', '0',
			'--webp-cache', $cache, '--webp-cache-only',
		);
		is($rc, 0, 'the clipped SVG cache run exits 0') or diag($err);
		ok(-s $clip_sidecar, 'the clipped SVG gets a WebP sidecar');
		my $clip_corner = `$generator \Q$clip_sidecar\E -crop 1x1+1+1 +repage txt:- 2>/dev/null`;
		like($clip_corner, qr/#00000000|\bnone\b/i,
			'the clipPath plate keeps a transparent corner');
		like(read_file("$clip_sidecar.sig"), qr/svg-raster-2/,
			'the clipped SVG signature records the clip-aware raster recipe');
	}
}

done_testing();

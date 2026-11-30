# tests-for: lib/JawnOS/Video/Overlay.pm
# covers:    The manager-side overlay rasteriser. A text, icon or Marker spec
#            becomes a tightly packed full-frame RGBA8 file without the Studio
#            page: the browser's draw order, defaults and geometry, the public
#            asset resolution, the data-URL Marker, the refusals for a bad
#            frame or a `..` path, and the cleanup of the per-call directory.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Basename ();
use File::Spec ();
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);

use JawnOS::Video::Overlay ();

my $root = "$FindBin::Bin/..";

# The module asks PATH for the same two names; the test needs one of them to
# generate its source Marker and both to skip honestly when ImageMagick is
# absent.
sub find_tool {
	my ($name) = @_;
	for my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		my $candidate = "$dir/$name";
		return $candidate if -f $candidate && -x _;
	}
	return undef;
}

my $magick = find_tool('magick');
my $convert = find_tool('convert');
plan skip_all => 'ImageMagick (magick or convert) is required for the overlay rasteriser'
	unless defined $magick || defined $convert;

my $tool = defined $magick ? $magick : $convert;

my $tmp = tempdir(CLEANUP => 1);
my $base = "$tmp/overlay";
$ENV{'JAWNOS_VIDEO_OVERLAY_DIR'} = $base;

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

# Every fourth byte is alpha in RGBA8. A rendered text/icon/Marker must leave
# at least one non-zero alpha; a bare frame must leave none.
sub alpha_pixels {
	my ($path) = @_;
	my $data = slurp($path);
	return -1 unless defined $data;
	my $count = 0;
	for (my $i = 3; $i < length($data); $i += 4) {
		$count++ if ord(substr($data, $i, 1));
	}
	return $count;
}

# --- text -------------------------------------------------------------------
{
	my ($error, $rgba, $width, $height) = JawnOS::Video::Overlay::render({
		width       => 160,
		height      => 90,
		text        => 'Headless overlay 100%',
		text_size   => 18,
		text_colour => '#ffffff',
		text_x      => 5,
		text_y      => 50,
	});
	is($error, undef, 'a text overlay renders');
	is($width, 160, 'the rendered width is the frame width');
	is($height, 90, 'the rendered height is the frame height');
	ok(defined $rgba && -f $rgba, 'the render returns an existing RGBA path');
	is(-s $rgba, 160 * 90 * 4, 'the RGBA file is exactly width*height*4 bytes');
	cmp_ok(alpha_pixels($rgba), '>', 0, 'the text leaves visible alpha');

	is(JawnOS::Video::Overlay::cleanup($rgba), 1, 'the text render cleans up');
	ok(!-e $rgba, 'the text RGBA file is removed');
	is(JawnOS::Video::Overlay::cleanup($rgba), 1, 'a second cleanup is safe');
}

# --- icon -------------------------------------------------------------------
{
	my $icon = "$root/public/images/studio/green screen.png";
	ok(-f $icon, 'the public icon used by the test exists');

	my ($error, $rgba, $width, $height) = JawnOS::Video::Overlay::render({
		width      => 160,
		height     => 90,
		icon       => '/images/studio/green screen.png',
		icon_size  => 24,
		icon_x     => 50,
		icon_y     => 50,
		icon_opacity => 0.75,
	});
	is($error, undef, 'a public icon overlay renders');
	is($width, 160, 'the icon render keeps the frame width');
	is($height, 90, 'the icon render keeps the frame height');
	is(-s $rgba, 160 * 90 * 4, 'the icon RGBA file has the exact size');
	cmp_ok(alpha_pixels($rgba), '>', 0, 'the icon leaves visible alpha');
	JawnOS::Video::Overlay::cleanup($rgba);
}

# --- Marker from a data URL --------------------------------------------------
{
	my $source = "$tmp/marker-source.png";
	my $status = system($tool, '-size', '8x8', 'xc:red', "png32:$source");
	unless ($status == 0 && -f $source) {
		BAIL_OUT('the test Marker PNG could not be generated with ImageMagick');
	}
	my $bytes = slurp($source);
	my $url = 'data:image/png;base64,' . encode_base64($bytes, '');

	my ($error, $rgba, $width, $height) = JawnOS::Video::Overlay::render({
		width         => 160,
		height        => 90,
		marker        => $url,
		marker_size   => 25,
		marker_x      => 50,
		marker_y      => 50,
		marker_opacity => 0.5,
	});
	is($error, undef, 'a PNG data-URL Marker renders');
	is($width, 160, 'the Marker render keeps the frame width');
	is($height, 90, 'the Marker render keeps the frame height');
	is(-s $rgba, 160 * 90 * 4, 'the Marker RGBA file has the exact size');
	cmp_ok(alpha_pixels($rgba), '>', 0, 'the Marker leaves visible alpha');
	JawnOS::Video::Overlay::cleanup($rgba);
}

# --- an empty overlay is a valid transparent frame ---------------------------
{
	my ($error, $rgba, $width, $height) = JawnOS::Video::Overlay::render({
		width  => 16,
		height => 16,
	});
	is($error, undef, 'an overlay with no content still renders');
	is($width, 16, 'the empty overlay keeps its width');
	is($height, 16, 'the empty overlay keeps its height');
	is(-s $rgba, 16 * 16 * 4, 'the empty overlay is the exact RGBA size');
	is(alpha_pixels($rgba), 0, 'the empty overlay is fully transparent');
	JawnOS::Video::Overlay::cleanup($rgba);
}

# --- refusals ---------------------------------------------------------------
{
	my @cases = (
		[ { width => 0,    height => 90 }, qr/width/,   'a zero width is refused' ],
		[ { width => 9000, height => 90 }, qr/width/,   'a width over the limit is refused' ],
		[ { width => 8192, height => 8192 }, qr/larger/, 'a frame over the RGBA cap is refused' ],
		[ { width => 'wide', height => 90 }, qr/whole/, 'an unknown width is refused' ],
		[ { height => 90 }, qr/whole/, 'a missing width is refused' ],
		[ { width => 160, height => 90, icon => '/images/../studio/green screen.png' },
			qr/not allowed/, 'a .. public URL is refused' ],
		[ { width => 160, height => 90, marker => 'data:image/png;base64,AAAA' },
			qr/not a PNG/, 'a data URL that is not a PNG is refused' ],
	);
	for my $case (@cases) {
		my ($spec, $pattern, $label) = @{$case};
		my @reply = JawnOS::Video::Overlay::render($spec);
		my $error = $reply[0];
		ok(defined $error && length $error, "$label with a sentence");
		like($error // '', $pattern, "$label names the reason");
		ok(!defined $reply[1], "$label returns no path");
		unlike($error // '', qr/\n/, "$label is a single line");
	}
}

# --- cleanup safety ---------------------------------------------------------
{
	my $outside = "$tmp/not-an-overlay.txt";
	open my $fh, '>:raw', $outside or die "cannot write $outside: $!";
	print {$fh} 'keep me';
	close $fh;

	is(JawnOS::Video::Overlay::cleanup($outside), 0,
		'cleanup refuses a path outside its base directory');
	ok(-f $outside, 'the outside file is untouched');
}

# --- the per-call directory goes with the file ------------------------------
{
	my ($error, $rgba) = JawnOS::Video::Overlay::render({
		width => 32, height => 32, text => 'x',
	});
	is($error, undef, 'a small render succeeds for the directory check');
	my ($volume, $dirs, $file) = File::Spec->splitpath($rgba);
	my $work = File::Spec->catpath($volume, $dirs, '');
	ok(-d $work, 'the per-call directory exists before cleanup');
	is(JawnOS::Video::Overlay::cleanup($rgba), 1, 'cleanup removes the file');
	ok(!-e $rgba, 'the RGBA file is gone');
	ok(!-d $work, 'the per-call directory is gone too');
	is(JawnOS::Video::Overlay::cleanup($rgba), 1, 'cleanup is idempotent');
}

done_testing();

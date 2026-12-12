# tests-for: public/js/manager/timelineprinter.js public/js/manager/taskbar.js
# covers:    the timeline's occurrence mark is the printer family's mark - the
#            appointment colour in a disc with an ink edge whose width follows
#            the Misc Button Border - with the pseudonym icon's own ink fitted
#            inside that disc, its furthest point meeting the circle.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $src  = read_file("$root/public/js/manager/timelineprinter.js");

# --- the mark matches the other printers ------------------------------------
# calendar, clockface and continent all fill the occurrence with the app's
# colour and outline it in ink; the timeline was the one that inverted the two.
like($src, qr/jawnosTextureFillCircle\(ctx, x, rowY, dotRadius, colour, darkTheme\)/,
	'the occurrence is filled with the appointment colour');
like($src, qr/ctx\.strokeStyle = ink;\s*\n\s*ctx\.lineWidth = dotRing;\s*\n\s*ctx\.beginPath\(\);\s*\n\s*ctx\.arc\(x, rowY, dotRadius/,
	'and edged in ink, the family grammar');
unlike($src, qr/ctx\.fillStyle = ink;/,
	'no data mark is filled with ink any more');

# --- the ghost wears the same mark, faded -----------------------------------
like($src, qr/jawnosTextureFillCircle\(ctx, gx, rowY, dotRadius, colour, darkTheme\)/,
	'a ghost is the same colour disc');
like($src, qr/ctx\.strokeStyle = ink;\s*\n\s*ctx\.lineWidth = dotRing;\s*\n\s*ctx\.beginPath\(\);\s*\n\s*ctx\.arc\(gx, rowY, dotRadius/,
	'with the same ink edge');

# --- the icon's ink fits inside the disc ------------------------------------
# Icon sets place the glyph differently (a plated square, or the bare outline
# glyph) and all of them leave a transparent margin. The printer measures the
# opaque pixels, then fits the furthest one to the circle inside the ink edge,
# so a square glyph lands corner-to-corner inside it instead of being clipped,
# a round one fills it, and a narrow one is not left small in the middle.
my ($radius) = $src =~ /var dotRadius = (\d+);/;
my ($icon)   = $src =~ /var dotIcon = (\d+);/;
ok(defined $radius && defined $icon, 'the disc and icon box sizes were read');
cmp_ok($radius, '>=', 19, 'the disc is big enough for a legible icon');
cmp_ok($icon, '>=', 34, 'the icon is given a large box to fit in');

# the edge is the Misc Button Border width, shared with the clothesline and
# every pressed control; the clip is derived from it so the ink still meets it
like($src, qr/var dotRing = \(typeof jawnosButtonBorderWidth == 'function'\) \? jawnosButtonBorderWidth\(\) : 2;/,
	'the ink edge follows the Button Border width');
like($src, qr/var dotIconClip = dotRadius - \(dotRing \/ 2\);/,
	"the clip is the edge's inner radius at any width");

# the icon's opaque ink is measured once it loads: its bounds and its furthest
# point from their centre
like($src, qr/icon\.ink = iconInk\(icon\.img\)/, 'the icon is measured for its opaque ink');
like($src, qr/getImageData\(0, 0, probe, probe\)/, 'the measurement reads the icon\'s pixels');
like($src, qr/var maxr = 0;.*?var dx = \(rx - cx\) \* kx;.*?if \(dist > maxr\) \{ maxr = dist; \}/s,
	'it measures the furthest opaque pixel from the ink centre');
like($src, qr/ctx\.drawImage\(icon\.img, icon\.ink\.x, icon\.ink\.y, icon\.ink\.w, icon\.ink\.h,/,
	'the drawn ink is cropped to those bounds');
# the ink is fitted to the clip circle by that furthest point, not its box
like($src, qr/var fit = roundRadius - 0\.5;.*?var scale = icon\.ink\.maxr > 0 \? fit \/ icon\.ink\.maxr :/s,
	'the ink is fitted to the round circle by its furthest point');
like($src, qr/ctx\.arc\(x \+ \(size \/ 2\), y \+ \(size \/ 2\), roundRadius, 0, \(Math\.PI \* 2\)\);\s*\n\s*ctx\.clip\(\);/,
	'the ink is clipped to the round radius before it is drawn');
like($src, qr/ctx\.restore\(\);\s*\n\s*\/\/ the pseudonym's own glyph.*?pseudoGenerator\(appts,l\['type'\], x - \(dotIcon \/ 2\).*?dotIconClip\)/s,
	'the icon is drawn on top of the disc, rounded');

# the slider previews live: the repaint hook redraws the timeline too
my $taskbar = read_file("$root/public/js/manager/taskbar.js");
like($taskbar, qr/function jawnosButtonBorderRepaint\(\).*?timelinePrinter\(appts\)/s,
	'a width change repaints the timeline');

# --- the rail is a background guide -----------------------------------------
# the vertical line the rows hang from stays faint: 30% opacity, halo included,
# so a dot or a band crossing it remains the loudest mark.
like($src, qr/function jawnosTimelineRail\b.*?ctx\.save\(\);\s*\n\s*ctx\.globalAlpha = 0\.3;.*?ctx\.strokeStyle = rail;/s,
	'the timeline rail is drawn at 30% opacity');

# --- the band is untouched --------------------------------------------------
like($src, qr/jawnosTextureStroke\(ctx, colour, darkTheme, bandHeight\)/,
	'the span still wears the appointment colour as a textured band');

# --- and the file parses ----------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $out = `$node --check "$root/public/js/manager/timelineprinter.js" 2>&1`;
	my $status = $?;
	diag($out) if $status != 0;
	is($status, 0, 'node --check accepts the timeline printer');
}

done_testing();

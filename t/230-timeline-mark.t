# tests-for: public/js/manager/timelineprinter.js public/js/manager/taskbar.js
# covers:    the timeline's occurrence mark is the printer family's mark - the
#            appointment colour in a disc with an ink edge whose width follows
#            the Misc Button Border - with the icon's ink scaled to fill that
#            disc, so no ring of colour is left between the icon and the edge.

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

# --- the icon fills the disc ------------------------------------------------
# Icon sets are one of two shapes: every set but outline wraps the glyph in a
# square plate, and outline draws it bare, while all leave a transparent margin.
# The printer measures the opaque pixels once: the bounds are cropped to, and
# the longest side is scaled to the dot's own square, so the plate or the bare
# glyph covers the disc up to the edge and no ring of the appointment colour is
# left inside it. The clip rounds whatever runs past the circle.
my ($radius) = $src =~ /var dotRadius = (\d+);/;
my ($icon)   = $src =~ /var dotIcon = (\d+);/;
ok(defined $radius && defined $icon, 'the disc and icon box sizes were read');
cmp_ok($radius, '>=', 19, 'the disc is big enough for a legible icon');
cmp_ok($icon, '>=', 34, 'the icon is given a large box to fill');

# the edge is the Misc Button Border width, shared with the clothesline and
# every pressed control; the clip is derived from it so the ink still meets it
like($src, qr/var dotRing = \(typeof jawnosButtonBorderWidth == 'function'\) \? jawnosButtonBorderWidth\(\) : 2;/,
	'the ink edge follows the Button Border width');
like($src, qr/dotRing = Math\.max\(dotRing, 2\);/,
	'the crisp ring keeps at least the default width');
like($src, qr/var dotIconClip = dotRadius \+ \(dotRing \/ 2\);/,
	'the icon tucks under the edge so the ring can cap its rim');

# the dot's ring is always drawn: the theme's halo, or a light/dark one from
# the ink when the theme carries none
like($src, qr/if \(!halo && typeof jawnosInkHalo == 'function'\) \{ halo = jawnosInkHalo\(ink\); \}/,
	'a missing theme halo falls back to a light/dark ring');
like($src, qr/if \(!halo\) \{ halo = ink; \}/,
	'and the ring is never left out entirely');

# the icon's opaque ink is measured once it loads: its bounds, cropped to
like($src, qr/icon\.ink = iconInk\(icon\.img\)/, 'the icon is measured for its opaque ink');
like($src, qr/getImageData\(0, 0, probe, probe\)/, 'the measurement reads the icon\'s pixels');
like($src, qr/ctx\.drawImage\(icon\.img, icon\.ink\.x, icon\.ink\.y, icon\.ink\.w, icon\.ink\.h,/,
	'the drawn ink is cropped to those bounds');

# the ink's longest side spans the dot's square, so the icon fills it; the clip
# rounds whatever runs past the circle, and no per-set fit is left to gap
like($src, qr/var scale = \(roundRadius \* 2\) \/ Math\.max\(icon\.ink\.w, icon\.ink\.h\);/,
	'the ink is scaled so its longest side spans the dot');
like($src, qr/var w = icon\.ink\.w \* scale;/, 'and both sides take that scale');
unlike($src, qr/iconPlated/, 'no set-specific fit is left, so no set leaves a ring');
unlike($src, qr/ink\.maxr|ink\.inr/, 'the furthest-point and nearest-edge fits are gone');
like($src, qr/ctx\.arc\(x \+ \(size \/ 2\), y \+ \(size \/ 2\), roundRadius, 0, \(Math\.PI \* 2\)\);\s*\n\s*ctx\.clip\(\);/,
	'the ink is clipped to the round radius before it is drawn');
like($src, qr/if \(after\) \{ after\(\); \}/,
	'the caller may lay a mark over the icon after it draws');
like($src, qr/pseudoGenerator\(appts, l\['type'\], x - \(dotIcon \/ 2\), rowY - \(dotIcon \/ 2\), dotIcon, dotIconClip, function\(\)\{.*?ctx\.arc\(x, rowY, dotRadius, 0, \(Math\.PI \* 2\)\);\s*\n\s*ctx\.stroke\(\);.*?\}\);/s,
	'the icon is drawn, then the ink ring is stroked over its edge');

# --- the ring glows, and the words stand clear of it ------------------------
# a soft radial glow in the appointment's colour sits outside the ring; the
# row's name starts past the glow rather than inside the halo
like($src, qr/var glowReach = 12;/, 'the glow has a fixed, soft reach');
like($src, qr/var timelineGlow = function\(cx, cy, colour, alpha\) \{.*?createRadialGradient\(cx, cy, dotEdge, cx, cy, dotEdge \+ glowReach\)/s,
	'it fades from the ring outward in the appointment colour');
like($src, qr/timelineGlow\(x, rowY, colour\);/, 'the occurrence wears it');
like($src, qr/timelineGlow\(gx, rowY, colour, 0\.12\);/, 'a ghost wears a fainter one');
like($src, qr/var labelX = x \+ dotEdge \+ 14;/, 'the name starts past the glow, not inside the halo');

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

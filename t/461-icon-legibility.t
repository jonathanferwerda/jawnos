# tests-for: public/icons/sets/build.js
# covers:    Legibility guards from the icon-set audit/redraw. Gear teeth must
#            reach the hub (they floated free and read as a sun), the fixed
#            yellow transport glyphs must contrast their plates in the
#            white-glyph styles, Windows/Mac detail on a white glyph must be
#            dark enough to see at button size, and marks that float on the
#            plate must be drawn in the glyph colour {G} (the detail colour
#            {D} equals the plate in neon/mono/pastel_dark, so standalone {D}
#            marks vanished). The rainbow-loud sets (holographic,
#            kaleidoscope, psychedelic, clown) are exempt from the plate
#            contrast check: their plates span every hue by construction and
#            legibility there comes from the offset shadow silhouette.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root  = repo_root();
my $build = read_file("$root/public/icons/sets/build.js");

sub glyph_src {
	my ($name) = @_;
	my ($line) = grep { /^\t\Q$name\E:/ } split /\n/, $build;
	return $line // '';
}

# --- gear teeth overlap the hub ---------------------------------------------
# The old gear drew teeth ending at y=5.2 over a hub whose top was y=7.6:
# eight floating petals around a dot, i.e. a sun. Teeth must reach the hub.
{
	my $gear = glyph_src('gear');
	my ($r)  = $gear =~ /<circle cx="12" cy="12" r="([\d.]+)"/;
	my ($y, $h) = $gear =~ /<rect x="[\d.]+" y="([\d.]+)" width="[\d.]+" height="([\d.]+)"/;
	ok($r && $y, 'gear glyph carries a hub and teeth to measure');
	ok($y + $h >= 12 - $r,
		"gear teeth reach the hub (tooth bottom @{[$y + $h]} >= hub top @{[12 - $r]})");
}

# --- accessories must not be the business briefcase --------------------------
isnt(glyph_src('accessories'), glyph_src('business'),
	'accessories is drawn differently from business (was an identical briefcase)');
isnt(glyph_src('sun'), glyph_src('brightness'),
	'sun and brightness are drawn differently (were near-identical suns)');

# --- standalone marks use {G}, not {D} ----------------------------------------
for my $pair (
	['mute',    qr/stroke="\{G\}"/, 'mute X is stroked in {G} (was {D}: invisible on neon)'],
	['speaker', qr/stroke="\{G\}"/, 'speaker arcs are stroked in {G} (were {D})'],
	['wand',    qr/fill="\{G\}"/,   'wand sparkles are filled {G} (were {D})'],
) {
	my ($name, $re, $msg) = @$pair;
	like(glyph_src($name), $re, $msg);
}

# --- colour maths --------------------------------------------------------------
sub hsl_rgb {
	my ($h, $s, $l) = @_;
	$h %= 360; $s /= 100; $l /= 100;
	my $c = (1 - abs(2 * $l - 1)) * $s;
	my $x = $c * (1 - abs(($h / 60) % 2 - 1));
	my $m = $l - $c / 2;
	my ($r, $g, $b) =
		$h < 60  ? ($c, $x, 0)   : $h < 120 ? ($x, $c, 0)   :
		$h < 180 ? (0, $c, $x)   : $h < 240 ? (0, $x, $c)   :
		$h < 300 ? ($x, 0, $c)   : ($c, 0, $x);
	return ($r + $m, $g + $m, $b + $m);
}

sub luminance {
	my ($r, $g, $b) = @_;
	my $lin = sub { my ($v) = @_; $v <= 0.04045 ? $v / 12.92 : (($v + 0.055) / 1.055)**2.4 };
	return 0.2126 * $lin->($r) + 0.7152 * $lin->($g) + 0.0722 * $lin->($b);
}

sub contrast {
	my ($x, $y) = @_;
	my ($hi, $lo) = sort { $b <=> $a } (luminance(@$x), luminance(@$y));
	return ($hi + 0.05) / ($lo + 0.05);
}

my $white = [1, 1, 1];

# --- yellow transport glyphs against their plates ------------------------------
# 'prev' has a fixed sunflower hue (48) in every set, so it is the worst case
# for a white glyph: before the redraw it was white on hsl(48,85%,63%) cartoon
# yellow at 1.21:1. Plates are read from the generated tile: every hsl() stop
# or frame fill in the file, worst (lightest) stop against the white glyph.
for my $style (qw(cartoon windows mac sticker sunburst)) {
	my $svg = read_file("$root/public/icons/sets/$style/prev.svg");
	like($svg, qr/fill="#ffffff"/, "$style prev carries a white glyph");
	my @plates;
	while ($svg =~ /hsl\((\d+),([\d.]+)%,([\d.]+)%\)/g) {
		push @plates, [hsl_rgb($1, $2, $3)];
	}
	ok(@plates, "$style prev plate colours found");
	my $worst = 99;
	for my $p (@plates) {
		my $c = contrast($white, $p);
		$worst = $c if $c < $worst;
	}
	ok($worst >= 2.2, "$style prev white-on-yellow contrast $worst >= 2.2")
		or diag("worst plate stop vs white = $worst");
}

# --- windows/mac detail on the white glyph --------------------------------------
# Keyboard keys are {D} shapes over the {G} (white) body. In the generated
# windows tile the detail colour is an rgba black; composited over white it
# must still read at button size (was alpha 0.14, contrast 1.38).
for my $style (qw(windows mac)) {
	my $svg = read_file("$root/public/icons/sets/$style/keyboard.svg");
	# The tile carries two translucent blacks: the glyph shadow silhouette and
	# the {D} detail over the white glyph. The stronger of the two is the
	# detail colour the keys are drawn in.
	my $alpha = 0;
	while ($svg =~ /rgba\(0,0,0,([\d.]+)\)/g) {
		$alpha = $1 if $1 > $alpha;
	}
	ok($alpha, "$style keyboard detail is translucent black (alpha $alpha)")
		or continue;
	my $grey = 1 - $alpha;
	my $c = contrast($white, [$grey, $grey, $grey]);
	ok($c >= 2.5, "$style keyboard keys vs white glyph contrast $c >= 2.5");
}

done_testing();

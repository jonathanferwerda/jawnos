#!/usr/bin/env perl
# theme_texture_audit.pl - do the house themes wear a material that suits
# their colours?
#
#   perl scripts/theme_texture_audit.pl [--json] [--help]
#
# A theme is paint plus dressing, and the material is part of the dressing:
# paper and wood wear a warm cream/brown tint over whatever colour sits
# beneath them, fabric and metal a cool blue-grey cast, and soft, glass,
# plain and round are clear - they take the colour of the scheme
# underneath. Warm fibres over a saturated teal, green, blue or indigo scheme
# yellow and muddy it; a blue-grey cast over a saturated amber or rose scheme
# fights it. Two measured checks ride along: a warm or cool-cast material
# must actually show on its scheme's window colour (fabric's dark weave,
# measured, vanished on Nord Dark slate until Nord moved to metal), and no
# texture may drop the accent colour's label contrast under 4:1. This audit
# reads the preset themes and their colour schemes the way the gallery paints
# them, groups each material by the tint it lays over the paint, and flags a
# pairing whose tints fight or disappear. Exit 1 when a preset clashes, so a
# new theme cannot quietly dress itself wrong.
#
# Strictly read-only: it reads perl/subroutines.pl and the canvas material
# bases in public/js/manager/texture.js, prints, and writes nothing.
use strict;
use warnings;
no warnings 'once';
use FindBin;

my ($json, $help) = (0, 0);
foreach my $arg (@ARGV) {
	$json = 1 if $arg eq '--json';
	$help = 1 if $arg eq '--help' || $arg eq '-h';
}
if ($help) {
	print <<'USAGE';
theme_texture_audit.pl - theme textures against their colours (read-only)

  perl scripts/theme_texture_audit.pl [--json]

Prints each preset theme with its scheme, accent hue, material and family,
whether the material shows on the scheme at all, its accent label contrast
under the texture, and whether the tint sits well on that paint. Warm
materials are paper and wood, cool-cast ones fabric and metal, and soft,
glass, plain and round are clear and go with any scheme. Exits 1 if any
preset clashes or vanishes. --json prints the same report as a JSON
structure. Writes nothing.
USAGE
	exit 0;
}

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';
require Mojo::JSON;

# Each dressed material's canvas base tint, read out of texture.js so the
# audit measures the material the desk actually paints (light, then dark)
my %base;
{
	my $js = do { local $/; open(my $fh, '<', 'public/js/manager/texture.js') or die "$!: public/js/manager/texture.js"; <$fh> } // '';
	foreach my $kind (qw(soft glass paper fabric wood metal)) {
		next unless $js =~ /kind === '$kind'\) \{ return dark \? 'rgba\(([^)]+)\)' : 'rgba\(([^)]+)\)'/;
		my ($dark_rgba, $light_rgba) = ($1, $2);
		my $parse = sub {
			my ($text) = @_;
			my @parts = split /,/, $text;
			return [ map { $_ + 0 } @parts[0 .. 2] ];
		};
		$base{$kind} = { light => $parse->($light_rgba), dark => $parse->($dark_rgba) };
	}
}
# the average strength of a material's CSS stack over a surface, measured
# from its gradient alphas: the wash or gloss a label actually sits under
my %effective_alpha = (
	soft   => 0.10,
	glass  => 0.22,
	paper  => 0.26,
	fabric => 0.14,
	wood   => 0.20,
	metal  => 0.20,
);

# the tint a material lays over the scheme's own colour
my %family = (
	paper     => 'warm',
	wood      => 'warm',
	fabric    => 'coolcast',
	metal     => 'coolcast',
	soft      => 'clear',
	glass     => 'clear',
	classic   => 'clear',
	round     => 'clear',
);

sub rgb_channels {
	my ($hex) = @_;
	return undef unless defined $hex && $hex =~ /^#?([0-9a-fA-F]{2})([0-9a-fA-F]{2})([0-9a-fA-F]{2})$/;
	return ( map { hex } ($1, $2, $3) );
}

# hue and saturation (HSL) of a #rrggbb colour: hue in degrees, saturation 0..1
sub hue_saturation {
	my ($hex) = @_;
	my ($r, $g, $b) = rgb_channels($hex);
	return (0, 0) unless defined $r;
	$r /= 255; $g /= 255; $b /= 255;
	my $max = $r > $g ? ($r > $b ? $r : $b) : ($g > $b ? $g : $b);
	my $min = $r < $g ? ($r < $b ? $r : $b) : ($g < $b ? $g : $b);
	my $l = ($max + $min) / 2;
	return (0, 0) if $max == $min;
	my $d = $max - $min;
	my $s = $l > 0.5 ? $d / (2 - $max - $min) : $d / ($max + $min);
	my $h;
	if ($max == $r)      { $h = (($g - $b) / $d) + ($g < $b ? 6 : 0); }
	elsif ($max == $g)   { $h = (($b - $r) / $d) + 2; }
	else                 { $h = (($r - $g) / $d) + 4; }
	$h *= 60;
	return ($h, $s);
}

# relative luminance (WCAG) of an [r,g,b] triple, and a tint blended over it
sub luminance {
	my ($rgb) = @_;
	my $total = 0;
	my @weight = (0.2126, 0.7152, 0.0722);
	foreach my $i (0 .. 2) {
		my $v = $rgb->[$i] / 255;
		$v = ($v <= 0.03928) ? ($v / 12.92) : ((($v + 0.055) / 1.055) ** 2.4);
		$total += $weight[$i] * $v;
	}
	return $total;
}

sub blend_over {
	my ($fg, $alpha, $bg) = @_;
	return [ map { $fg->[$_] * $alpha + $bg->[$_] * (1 - $alpha) } 0 .. 2 ];
}

sub contrast_ratio {
	my ($a, $b) = @_;
	my ($hi, $lo) = luminance($a) >= luminance($b) ? (luminance($a), luminance($b)) : (luminance($b), luminance($a));
	return ($hi + 0.05) / ($lo + 0.05);
}

my @rows;
my $clashes = 0;
foreach my $slug (@subs::theme_preset_order) {
	my $preset = $subs::theme_presets{$slug};
	next unless ref $preset eq 'HASH' && !$preset->{'alias_to'};
	my $scheme  = $preset->{'scheme'} // '';
	my $texture = $preset->{'texture'} // '';
	my $palette = $subs::colour_schemes{$scheme};
	my $family  = $family{$texture};
	# a theme's own accent, when it names one, is its identity colour
	my $accent  = $preset->{'accent'} || (ref $palette eq 'ARRAY' ? $palette->[5] : '');
	my ($hue, $sat) = hue_saturation($accent);
	# measured, not guessed: how far the material moves the scheme's window
	# colour, and what contrast an accent label keeps under the texture
	my $window_delta = 0;
	my $accent_contrast = 0;
	{
		my @bg_list = rgb_channels(ref $palette eq 'ARRAY' ? $palette->[0] : '');
		my @win_list = rgb_channels(ref $palette eq 'ARRAY' ? $palette->[3] : '');
		my @acc_list = rgb_channels($accent);
		my $bg_rgb = @bg_list ? \@bg_list : undef;
		my $win_rgb = @win_list ? \@win_list : undef;
		my $acc_rgb = @acc_list ? \@acc_list : undef;
		if ($bg_rgb && $win_rgb && $acc_rgb) {
			my $max = $bg_rgb->[0] > $bg_rgb->[1] ? ($bg_rgb->[0] > $bg_rgb->[2] ? $bg_rgb->[0] : $bg_rgb->[2]) : ($bg_rgb->[1] > $bg_rgb->[2] ? $bg_rgb->[1] : $bg_rgb->[2]);
			my $min = $bg_rgb->[0] < $bg_rgb->[1] ? ($bg_rgb->[0] < $bg_rgb->[2] ? $bg_rgb->[0] : $bg_rgb->[2]) : ($bg_rgb->[1] < $bg_rgb->[2] ? $bg_rgb->[1] : $bg_rgb->[2]);
			my $dark_desk = (($max + $min) / 2 / 255) < 0.5 ? 1 : 0;
			my ($win_surface, $acc_surface) = ($win_rgb, $acc_rgb);
			if (my $bases = $base{$texture}) {
				my $tint = $dark_desk ? $bases->{'dark'} : $bases->{'light'};
				my $alpha = $effective_alpha{$texture} // 0;
				$win_surface = blend_over($tint, $alpha, $win_rgb);
				$acc_surface = blend_over($tint, $alpha, $acc_rgb);
			}
			$window_delta = luminance($win_surface) - luminance($win_rgb);
			my $cr_white = contrast_ratio($acc_surface, [255, 255, 255]);
			my $cr_black = contrast_ratio($acc_surface, [0, 0, 0]);
			$accent_contrast = $cr_white > $cr_black ? $cr_white : $cr_black;
		}
	}
	my ($verdict, $reason);
	if (!defined $family) {
		($verdict, $reason) = ('clash', 'the material is not on the Misc roster');
	}
	elsif ($family eq 'warm' && $sat >= 0.35 && $hue >= 140 && $hue <= 265) {
		($verdict, $reason) = ('clash', 'warm fibres and grain over a saturated cool scheme muddy the greens and blues beneath');
	}
	elsif ($family eq 'coolcast' && $sat >= 0.35 && ($hue < 55 || $hue > 330)) {
		($verdict, $reason) = ('clash', 'a blue-grey cast over a saturated warm scheme fights the amber and rose beneath');
	}
	elsif ($accent_contrast > 0 && $accent_contrast < 4.0) {
		($verdict, $reason) = ('clash', sprintf('the texture drops accent label contrast to %.2f:1, under the 4:1 floor', $accent_contrast));
	}
	elsif (($family eq 'warm' || $family eq 'coolcast') && abs($window_delta) < 0.004) {
		($verdict, $reason) = ('clash', sprintf('the material disappears on this window colour (luminance shift %+.4f)', $window_delta));
	}
	elsif ($family eq 'clear') {
		($verdict, $reason) = ('ok', 'a clear material takes the colour beneath it');
	}
	elsif ($sat < 0.35) {
		($verdict, $reason) = ('ok', 'a neutral scheme: the tint has nothing to fight');
	}
	else {
		($verdict, $reason) = ('ok', 'the tint belongs to the family of the scheme beneath it');
	}
	$clashes++ if $verdict eq 'clash';
	push @rows, {
		slug              => $slug,
		name              => $preset->{'name'} // $slug,
		scheme            => $scheme,
		background        => (ref $palette eq 'ARRAY' ? $palette->[0] : ''),
		accent            => $accent,
		accent_hue        => sprintf('%.0f', $hue),
		accent_saturation => sprintf('%.2f', $sat),
		texture           => $texture,
		family            => $family // 'unknown',
		window_delta_luminance => sprintf('%+.4f', $window_delta),
		accent_contrast   => sprintf('%.2f', $accent_contrast),
		verdict           => $verdict,
		reason            => $reason,
	};
}

if ($json) {
	print Mojo::JSON::encode_json({ themes => \@rows, clashes => $clashes }), "\n";
}
else {
	printf "%-12s %-14s %-10s %-9s %6s %5s %8s %6s  %s\n", 'theme', 'scheme', 'texture', 'family', 'hue', 'sat', 'windelta', 'accCR', 'verdict';
	foreach my $row (@rows) {
		printf "%-12s %-14s %-10s %-9s %6s %5s %8s %6s  %s - %s\n",
			$row->{'slug'}, $row->{'scheme'}, $row->{'texture'}, $row->{'family'},
			$row->{'accent_hue'}, $row->{'accent_saturation'},
			$row->{'window_delta_luminance'}, $row->{'accent_contrast'},
			$row->{'verdict'}, $row->{'reason'};
	}
	print $clashes ? "\n$clashes clashing pairing(s)\n" : "\nevery preset's material sits well on its colours\n";
}
exit($clashes ? 1 : 0);

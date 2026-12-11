#!/usr/bin/env perl
# theme_texture_audit.pl - do the house themes wear a material that suits
# their colours?
#
#   perl scripts/theme_texture_audit.pl [--json] [--help]
#
# A theme is paint plus dressing, and the material is part of the dressing:
# paper and wood wear a warm cream/brown tint over whatever colour sits
# beneath them, fabric and metal a cool blue-grey cast, and soft, glass,
# sandglass, plain and round are clear - they take the colour of the scheme
# underneath. Warm fibres over a saturated teal, green, blue or indigo scheme
# yellow and muddy it; a blue-grey cast over a saturated amber or rose scheme
# fights it. This audit reads the preset themes and their colour schemes the
# way the gallery paints them, groups each material by the tint it lays over
# the paint, and flags a pairing whose tints fight. Exit 1 when a preset
# clashes, so a new theme cannot quietly dress itself wrong.
#
# Strictly read-only: it reads perl/subroutines.pl, prints, and writes
# nothing.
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
and whether the material's tint sits well on that paint. Warm materials are
paper and wood, cool-cast ones fabric and metal, and soft, glass, sandglass,
plain and round are clear and go with any scheme. Exits 1 if any preset
clashes. --json prints the same report as a JSON structure. Writes nothing.
USAGE
	exit 0;
}

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';
require Mojo::JSON;

# the tint a material lays over the scheme's own colour
my %family = (
	paper     => 'warm',
	wood      => 'warm',
	fabric    => 'coolcast',
	metal     => 'coolcast',
	soft      => 'clear',
	glass     => 'clear',
	sandglass => 'clear',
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
		verdict           => $verdict,
		reason            => $reason,
	};
}

if ($json) {
	print Mojo::JSON::encode_json({ themes => \@rows, clashes => $clashes }), "\n";
}
else {
	printf "%-12s %-14s %-10s %-9s %6s %5s  %s\n", 'theme', 'scheme', 'texture', 'family', 'hue', 'sat', 'verdict';
	foreach my $row (@rows) {
		printf "%-12s %-14s %-10s %-9s %6s %5s  %s - %s\n",
			$row->{'slug'}, $row->{'scheme'}, $row->{'texture'}, $row->{'family'},
			$row->{'accent_hue'}, $row->{'accent_saturation'},
			$row->{'verdict'}, $row->{'reason'};
	}
	print $clashes ? "\n$clashes clashing pairing(s)\n" : "\nevery preset's material sits well on its colours\n";
}
exit($clashes ? 1 : 0);

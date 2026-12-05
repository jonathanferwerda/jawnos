# tests-for: jt/boot_logo.h jw/boot_logo.h scripts/make_boot_logo.pl public/images/jbuttons/logo1.png
# covers:    the boot screens' glowing mark is real image data, not an empty array

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

# The deck and the watch each include one header that only
# scripts/make_boot_logo.pl writes. If the array loses its pixels, the device
# boots to a black (or garbage) screen rather than the mark, so what matters
# here is that the data is present and exactly W*H native RGB565 words.

my $root = "$FindBin::Bin/..";

my @cases = (
	{ file => 'jt/boot_logo.h', w => 132, h => 174 },
	{ file => 'jw/boot_logo.h', w => 96,  h => 126 },
);

for my $case (@cases) {
	my ($file, $w, $h) = @{$case}{qw(file w h)};
	my $path = "$root/$file";

	ok(-f $path, "$file exists") or next;
	my $src = read_file($path);

	like($src, qr/^#pragma once$/m, "$file is a once-only header");
	like($src, qr/^#define BOOT_LOGO_W \Q$w\E$/m, "$file declares BOOT_LOGO_W $w");
	like($src, qr/^#define BOOT_LOGO_H \Q$h\E$/m, "$file declares BOOT_LOGO_H $h");
	like($src, qr/static const uint16_t boot_logo\[\]/, "$file has the boot_logo array");

	my ($body) = $src =~ /static const uint16_t boot_logo\[\]\s*=\s*\{(.*?)\};/s;
	ok(defined $body, "$file array has a body") or next;

	$body =~ s{/\*.*?\*/}{}gs;
	$body =~ s{//[^\n]*}{}g;
	my @entries = grep { /\S/ } split /,/, $body;

	is(scalar @entries, $w * $h, "$file holds exactly W*H ($w x $h) entries");

	my @bad = grep { !/\A\s*0x[0-9A-Fa-f]{4}\s*\z/ } @entries;
	is(scalar @bad, 0, "$file entries are all 16-bit hex words")
		or diag "first bad entry: $bad[0]";
}

my $gen = "$root/scripts/make_boot_logo.pl";
ok(-f $gen, 'generator exists');
if (-f $gen) {
	my $gsrc = read_file($gen);
	like($gsrc, qr/logo1\.png/, 'generator names the source logo');
	like($gsrc, qr/rgb:-/, 'generator reads native RGB bytes from convert');
}

done_testing();

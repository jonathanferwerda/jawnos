# tests-for: scripts/clean_splash_logo.py public/icons/logos/WelcomeLogo.png desktop/icons/jawnos.png desktop/mkosi/mkosi.extra/usr/share/plymouth/themes/jawnos/jawnos-logo.png public/images/jonathans/logo*
# covers:    the splash mark on every device is the cleaned flat-colour
#            drawing: no scan fringe, flecks or white dust, same canvas
#            sizes and palette, and the Windows icon rebuilt from it

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

# The four masters and the only opaque colours each may carry. The web
# mark (logo1.png) is claimed by t/624; these are its siblings: the gate
# welcome lockup, the Go Ultra / desktop yellow glyph, and the Plymouth
# boot splash. Sizes are the pre-clean canvases: Plymouth centres the
# sprite and the Gou compositor assumes the desktop mark's aspect, so a
# resize here would move the mark on screen.
my @masters = (
	{ file => 'public/icons/logos/WelcomeLogo.png',           w => 1588, h => 1456,
	  colours => ['255,255,0', '255,0,0', '0,0,0'] },
	{ file => 'desktop/icons/jawnos.png',                     w => 358,  h => 526,
	  colours => ['252,234,0'] },
	{ file => 'desktop/mkosi/mkosi.extra/usr/share/plymouth/themes/jawnos/jawnos-logo.png',
	  w => 420, h => 385, colours => ['255,255,0', '255,0,0', '0,0,0'] },
	# The notification picture: the same J with a red ring outside the
	# black one, drawn on ruled paper. Claimed by glob above because the
	# file name itself contains spaces a tests-for line cannot carry.
	{ file => 'public/images/jonathans/logo red yellow.png',
	  w => 402, h => 648, colours => ['248,233,0', '255,0,0', '0,0,0'] },
);

my $magick = '';
my @identify_cmd;
foreach my $dir ( split /:/, ($ENV{'PATH'} || '') ) {
	next unless length $dir;
	if (!length $magick && -x "$dir/magick") { $magick = "$dir/magick" }
	if (!length $magick && -x "$dir/convert") { $magick = "$dir/convert" }
	if (!@identify_cmd && -x "$dir/identify") { @identify_cmd = ("$dir/identify") }
	elsif (!@identify_cmd && -x "$dir/magick") { @identify_cmd = ("$dir/magick", 'identify') }
	last if length $magick && @identify_cmd;
}
my $identify = join ' ', @identify_cmd;

SKIP: {
	skip 'ImageMagick is not installed', 6 * scalar(@masters) + 1
		unless length $magick && length $identify;

	for my $m (@masters) {
		my ($file, $w, $h) = @{$m}{qw(file w h)};
		my $path = "$root/$file";

		ok(-f $path, "$file exists") or next;
		my $size = `"$identify" -format '%wx%h' "$path" 2>/dev/null`;
		is($size, "${w}x${h}", "$file keeps its ${w}x${h} canvas");

		# The histogram is the whole pixel story for a flat image: usually
		# four lines. Anything else is scan noise creeping back.
		my $hist = `"$magick" "$path" -format '%c' histogram:info: 2>/dev/null`;
		my %seen;
		my ($semi, $light, $dusty_clear) = (0, 0, 0);
		while ($hist =~ /^\s*(\d+): \((\d+),(\d+),(\d+),(\d+)\)/gm) {
			my ($count, $r, $g, $b, $a) = ($1, $2, $3, $4, $5);
			$seen{"$r,$g,$b,$a"} = $count;
			$semi++ if $a > 0 && $a < 255;
			$light++ if $a > 128 && $r > 200 && $g > 200 && $b > 200;
			$dusty_clear++ if $a == 0 && ($r || $g || $b);
		}
		is($semi, 0, "$file has no semi-transparent pixels (the scan fringe)")
			or diag "semi-transparent histogram rows: $semi";
		is($light, 0, "$file has no opaque near-white pixels (the white dots)")
			or diag "near-white histogram rows: $light";
		is($dusty_clear, 0, "$file clears to black RGB, no dust under transparency")
			or diag "transparent-with-colour histogram rows: $dusty_clear";

		my @opaque = sort grep { /,255$/ } keys %seen;
		my @want = sort map { "$_,255" } @{$m->{'colours'}};
		is(join('|', @opaque), join('|', @want),
			"$file wears only its flat palette (@want)")
			or diag "opaque rows: @opaque";
	}

	# The Windows icon is rebuilt from the cleaned desktop mark: seven
	# sizes, the glyph on opaque black at its old framing.
	my $ico = "$root/installer/windows/jawnos.ico";
	my $entries = `"$identify" -format '%wx%h ' "$ico" 2>/dev/null`;
	is($entries, '16x16 24x24 32x32 48x48 64x64 128x128 256x256 ',
		'jawnos.ico carries the seven sizes')
		or diag "ico entries: $entries";
}

my $gen = "$root/scripts/clean_splash_logo.py";
ok(-f $gen, 'cleaner exists');
if (-f $gen) {
	my $gsrc = read_file($gen);
	like($gsrc, qr/logo1\.png/, 'cleaner names the web mark it shares its palette with')
		or diag 'cleaner must stay in step with logo1.png';
	like($gsrc, qr/WelcomeLogo\.png/, 'cleaner names the gate welcome lockup');
	like($gsrc, qr/jawnos-logo\.png/, 'cleaner names the Plymouth splash');
	like($gsrc, qr/png32:/, 'cleaner writes PNG32 through ImageMagick')
		or diag 'cleaner must write png32: so binary alpha survives';
	like($gsrc, qr/make_boot_logo\.pl/, 'cleaner points at the firmware header regen');
	like($gsrc, qr/logo red yellow/, 'cleaner names the notification mark');
	like($gsrc, qr/ic_launcher_fg/, 'cleaner builds the Android launcher foregrounds')
		or diag 'cleaner must rebuild the Android icons from the cleaned mark';
}

done_testing();

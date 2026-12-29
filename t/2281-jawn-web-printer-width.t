# tests-for: public/js/manager/leaderboardprinter.js public/js/manager/clockfaceprinter.js public/js/manager/continentprinter.js public/js/manager/narratorprinter.js public/js/manager/timelineprinter.js public/js/manager/clothesline/01_timeline.js
# covers:    job 00000527 — printers sized their backing canvas from a hidden
#            #background (width 0 in desk mode), which coerced to a 1px
#            backing store stretched over the full-width CSS box (blank).
#            Each sizing site now falls back to $(window).width() when the
#            backdrop measures <= 1px, mirroring calendarprinter/deskPrinter.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $repo = root();

my @sizing_files = qw(
	leaderboardprinter.js
	clockfaceprinter.js
	continentprinter.js
	narratorprinter.js
	timelineprinter.js
);
for my $file (@sizing_files) {
	my $js = read_file("$repo/public/js/manager/$file");
	unlike($js, qr/canvas\.width = \$\('#background'\)\.width\(\);/,
		"$file no longer sizes from #background alone");
	unlike($js, qr/var canvasWidth = \$\('#background'\)\.width\(\);/,
		"$file no longer derives canvasWidth from #background alone");
	like($js, qr/\$\('#background'\)\.width\(\)[\s\S]{0,120}\$\(window\)\.width\(\)/,
		"$file falls back to the window width");
}

my $timeline = read_file("$repo/public/js/manager/clothesline/01_timeline.js");
unlike($timeline, qr/var ww = \$\('#background'\)\.width\(\);/,
	'clothesline scroll math no longer trusts a hidden #background width');
like($timeline, qr/var ww = \$\('#background'\)\.width\(\) \|\| \$\(window\)\.width\(\);/,
	'clothesline scroll math falls back to the window width');

done_testing();

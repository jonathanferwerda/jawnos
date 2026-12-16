# tests-for: templates/travel/travel.html.ep public/js/manager/travel.js public/js/manager/travel/09_legend.js perl/help/topics_people.pl
# covers:    The Travel map's scale legend. The bottom left of the map carries a
#            bar and the distance it covers; the bar is chosen from the view's
#            Web Mercator scale, redrawn from the map's own draw hook on every
#            pan and zoom, and the help topic names it.

use strict;
use warnings;
use utf8;
use Test::More;
use File::Slurp qw(read_file);

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use JawnOSTest;

my $root = root();

# ---- the corner ------------------------------------------------------------
my $template = read_file("$root/templates/travel/travel.html.ep");
like($template, qr/id="travel_legend"/, 'the map carries a scale legend');
like($template, qr/class="travel_legend_bar"/, 'with a bar');
like($template, qr/class="travel_legend_text"/, 'and the distance beside it');
like($template, qr/hint="<%= &subs::ui\('Scale'\) %>"/, 'the control names itself for the Labels overlay');
like($template, qr/right:10px;bottom:14px/, 'and sits in the bottom right corner');
like($template, qr/id="travel_zoom"[^>]*bottom:54px/, 'the zoom buttons sit above it');
my $wrap = index($template, 'id="travel_map_wrap"');
my $legend = index($template, 'id="travel_legend"');
my $hint = index($template, 'class="travel_map_hint"');
ok($wrap >= 0 && $legend > $wrap && $hint > $legend, 'the legend sits inside the map');

# ---- the script ------------------------------------------------------------
my $part = read_file("$root/public/js/manager/travel/09_legend.js");
like($part, qr/function travelLegendDraw\(win\)/, 'the part draws the legend');
like($part, qr/156543\.03392 \* Math\.cos\(lat \* Math\.PI \/ 180\) \/ Math\.pow\(2, z\)/,
	'the scale is Web Mercator metres per pixel');
like($part, qr/var steps = \[1, 2, 5, 10\];/, 'the bar takes a round 1/2/5 number');
like($part, qr/if \(pixels <= 110 && \(!best \|\| pixels > best\.pixels\)\)/,
	'and the longest one that fits');
like($part, qr/metres >= 1000/, 'a kilometre view reads in kilometres');
like($part, qr/data-scale/, 'only a changed bar touches the DOM');

my $travel = read_file("$root/public/js/manager/travel.js");
like($travel, qr/map\.onDraw\(function\(\) \{ travelLegendDraw\(w\); \}\);/,
	'the map redraws it on every pan and zoom');
like($travel, qr/09_legend\.js/, 'the split index names the part');

# ---- the help topic --------------------------------------------------------
my $help = read_file("$root/perl/help/topics_people.pl");
like($help, qr/controls => \[[^\]]*\bScale\b/, 'the topic names the Scale control');
like($help, qr/09_legend\.js/, 'and lists the legend part');
like($help, qr/The scale legend in the bottom right corner names the ground the bar covers/,
	'the words say where it is and what it does');

done_testing();

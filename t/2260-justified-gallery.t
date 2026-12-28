# tests-for: public/js/universal.js public/js/images.js public/js/music.js public/css/music.css templates/apps/gallery.html.ep perl/help/topics_apps.pl
# covers:    The Gallery photo grid and the Music icons (thumbnail) view lay
#            their pictures into justified rows - each row fills the width, all
#            pictures in a row share a height, and each picture keeps its own
#            width/height ratio instead of being cropped to a square block.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $universal = read_file("$root/public/js/universal.js");
my $images = read_file("$root/public/js/images.js");
my $music = read_file("$root/public/js/music.js");
my $css = read_file("$root/public/css/music.css");
my $gallery_tpl = read_file("$root/templates/apps/gallery.html.ep");
my $help = read_file("$root/perl/help/topics_apps.pl");

# --- the shared helper -------------------------------------------------------
like($universal, qr/function jawnosJustifiedRows\(ratios, width, target, gap, extra\)/,
	'the justified row helper is shared in universal.js');
like($universal, qr/function jawnosJustifyApply\(container, selector, target, extra\)/,
	'and one applicator reads each element\'s data-ar ratio');

my ($just) = $universal =~ /(function jawnosJustifiedRows\(.*?\n\}\n)/s;
ok(defined $just, 'the pure row helper is readable for the runtime check');
my $node = qx{command -v node 2>/dev/null};
chomp $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && defined $just;
	my $script = <<"JS";
$just
function fail(message) { console.error(message); process.exit(1); }
function close(a, b) { return Math.abs(a - b) <= 2; }

// empty and unmeasurable inputs
if (jawnosJustifiedRows([], 500, 150, 0, 0).length !== 0) { fail('empty ratios'); }
if (jawnosJustifiedRows([1, 1], 0, 150, 0, 0).length !== 0) { fail('zero width'); }

// four squares in 600px at a 150px target become one full row
var r = jawnosJustifiedRows([1, 1, 1, 1], 600, 150, 0, 0);
if (r.length !== 1) { fail('four squares should fill one row, got ' + r.length); }
if (r[0].height !== 150) { fail('row height ' + r[0].height); }
var sum = 0;
for (var i = 0; i < r[0].items.length; i++) { sum += r[0].items[i].width; }
if (sum !== 600) { fail('stretched row must fill the width, got ' + sum); }

// mixed ratios: every stretched row fills the width, and every picture keeps
// its ratio (width / height) within rounding
var ratios = [1.5, 0.75, 2, 1, 1.2, 0.6, 1.777, 1, 1, 1];
var m = jawnosJustifiedRows(ratios, 500, 140, 6, 0);
if (!m.length) { fail('mixed ratios produced no rows'); }
for (var ri = 0; ri < m.length; ri++) {
	var row = m[ri];
	var total = 0;
	for (var k = 0; k < row.items.length; k++) {
		var item = row.items[k];
		total += item.width;
		if (ri < m.length - 1) {
			if (!close(item.width / row.height, ratios[item.index])) {
				fail('ratio lost at ' + item.index + ': ' + (item.width / row.height) + ' vs ' + ratios[item.index]);
			}
		}
	}
	total += 6 * (row.items.length - 1);
	if (ri < m.length - 1 && !close(total, 500)) { fail('stretched row ' + ri + ' fills ' + total); }
	if (row.height > 140) { fail('row ' + ri + ' taller than target: ' + row.height); }
}

// fixed chrome (`extra`) is part of each card's width but not its picture
var e = jawnosJustifiedRows([1, 1, 1], 500, 150, 10, 18);
for (var ei = 0; ei < e.length; ei++) {
	var erow = e[ei];
	var etotal = 0;
	for (var ek = 0; ek < erow.items.length; ek++) { etotal += erow.items[ek].width; }
	etotal += 10 * (erow.items.length - 1);
	if (ei < e.length - 1 && !close(etotal, 500)) { fail('extra row fills ' + etotal); }
	for (var ej = 0; ej < erow.items.length; ej++) {
		var art = erow.items[ej].width - 18;
		if (ei < e.length - 1 && !close(art, erow.height)) { fail('art inside extra is not square: ' + art); }
	}
}

// a lone wide picture fits the width rather than overflowing it
var one = jawnosJustifiedRows([4], 400, 150, 0, 0);
if (one.length !== 1) { fail('one wide picture row'); }
if (!close(one[0].height, 100)) { fail('wide picture height ' + one[0].height); }
if (!close(one[0].items[0].width, 400)) { fail('wide picture width ' + one[0].items[0].width); }
process.exit(0);
JS
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $script;
	close $fh;
	my $rc = system($node, $file);
	is($rc, 0, 'justified rows fill the width, share a height and keep each ratio');
}

# --- the gallery photo grid --------------------------------------------------
like($gallery_tpl, qr/\.gallery_justified \{ display:flex; flex-wrap:wrap;/,
	'each day is a justified flex row container');
unlike($gallery_tpl, qr/\.gallery_tile \{[^}]*aspect-ratio:\s*1\s*\/\s*1/,
	'a gallery tile is no longer a forced square block');
like($images, qr/function galleryJustify\(target\)/,
	'gallery.js has one re-justify entry point');
like($images, qr/jawnosJustifyApply\(this, '\.gallery_tile', 160, 0\)/,
	'gallery tiles are laid out with the shared justified helper');
like($images, qr/data-ar="' \+ galleryItemRatio\(item\)/,
	'each tile carries the ratio the server knows');
like($images, qr/load\.galleryar/,
	'a thumbnail that arrives re-justifies at its real shape');
like($images, qr/st\.gridObserver = new ResizeObserver/,
	'a gallery grid re-justifies when its window changes width');

# --- the music icons (thumbnail) view ---------------------------------------
like($css, qr/#music \.music_grid \{\n\tdisplay: flex;\n\tflex-wrap: wrap;/,
	'the music icons view is a justified flex flow');
my ($grid_rule) = $css =~ /(#music \.music_grid \{.*?\n\})/s;
unlike($grid_rule // '', qr/grid-template-columns/,
	'and no longer a fixed-column grid');
like($css, qr/#music\[phone_layout="yes"\] \.music_grid \{[^}]*display: grid;/s,
	'a phone keeps its own plain grid of squares');
like($music, qr/function musicEntryRatio\(entry\)/,
	'music.js derives a picture ratio from the manifest entry');
like($music, qr/jawnosJustifiedRows\(ratios, avail, MUSIC_GRID_TARGET, gap, extra\)/,
	'and lays the icons view out with the shared justified helper');
like($music, qr/function musicGridLayout\(\)/,
	'one pass lays the whole queue into justified rows');
like($music, qr/cards\[c\]\.style\.width = p\.width \+ 'px';/,
	'each mounted card takes its row width');
like($music, qr/art\.style\.height = p\.height \+ 'px';/,
	'and its picture takes the shared row height');
my ($fetch) = $music =~ /(function musicWindowFetch\(start, end, force, done\)\s*\{.*?\n\})/s;
like($fetch // '', qr/start = musicRowStart\(s, start\);/,
	'a window slice starts on a justified row boundary');
like($fetch // '', qr/end = \(end >= s\.total\) \? s\.total : musicRowEnd\(s, end\);/,
	'and ends on one');
my ($apply) = $music =~ /(function musicWindowApply\(\)\s*\{.*?\n\})/s;
like($apply // '', qr/grow\.height \+ chrome \+ row_gap/,
	'scroll padding over unmounted rows sums the justified heights');

# --- the help topics say what the layout is now ------------------------------
like($help, qr/justified grid, or tap/, 'the Gallery help topic describes the justified grid');
like($help, qr/justified rows keep each photo\\'s shape/, 'and its steps');
like($help, qr/justified grid of pictures/, 'the Music help topic describes the justified icons view');

done_testing();

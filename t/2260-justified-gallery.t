# tests-for: public/js/universal.js public/js/images.js public/js/music.js public/css/music.css templates/apps/gallery.html.ep perl/help/topics_apps.pl
# covers:    The Gallery photo grid and the Music icons (thumbnail) view hang
#            their pictures in a salon-style/scatter wall: rows fill the width
#            at varied heights and sizes, each picture keeping its own ratio.
#            The Gallery groups them under day headings when a day has ten or
#            more photos, gathering lighter days into a week and a light week
#            into a month, and lays the wall out inline so an older window
#            shell still renders rows rather than one stacked column.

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

# --- the shared helpers ------------------------------------------------------
like($universal, qr/function jawnosSalonRows\(ratios, width, target, gap, extra\)/,
	'the salon-wall row helper is shared in universal.js');
like($universal, qr/function jawnosSalonApply\(container, selector, target, extra\)/,
	'and a salon applicator reads each element\'s data-ar ratio');
like($universal, qr/function jawnosJustifyApply\(container, selector, target, extra, rowsFn\)/,
	'the applicator takes a row builder');

my ($salon) = $universal =~ /(function jawnosSalonRows\(.*?\n\}\n)/s;
ok(defined $salon, 'the pure salon row helper is readable for the runtime check');
my $node = qx{command -v node 2>/dev/null};
chomp $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && defined $salon;
	my $script = <<"JS";
$salon
function fail(message) { console.error(message); process.exit(1); }
function close(a, b) { return Math.abs(a - b) <= 3; }

if (jawnosSalonRows([], 500, 150, 0, 0).length !== 0) { fail('empty ratios'); }
if (jawnosSalonRows([1, 1], 0, 150, 0, 0).length !== 0) { fail('zero width'); }

// mixed ratios: rows fill the width and every picture on a stretched row keeps
// its ratio, and the row heights vary like a salon wall
var ratios = [1.5, 0.75, 2, 1, 1.2, 0.6, 1.777, 1, 1, 1, 1.33, 0.8, 1.5, 1, 0.7, 1.25, 1.1, 0.9, 1.4, 1];
var m = jawnosSalonRows(ratios, 900, 140, 6, 0);
if (m.length < 4) { fail('mixed ratios produced too few rows: ' + m.length); }
var heights = {};
for (var ri = 0; ri < m.length; ri++) {
	var row = m[ri];
	heights[row.height] = 1;
	var total = 0;
	for (var k = 0; k < row.items.length; k++) {
		var item = row.items[k];
		total += item.width;
		if (ri < m.length - 1 && !close(item.width / row.height, ratios[item.index])) {
			fail('ratio lost at ' + item.index + ': ' + (item.width / row.height) + ' vs ' + ratios[item.index]);
		}
	}
	total += 6 * (row.items.length - 1);
	if (ri < m.length - 1 && !close(total, 900)) { fail('stretched row ' + ri + ' fills ' + total); }
}
if (Object.keys(heights).length < 2) { fail('salon rows must vary in height'); }

// fixed chrome (`extra`) is part of each card's width but not its picture
var e = jawnosSalonRows([1, 1, 1, 1, 1, 1, 1, 1, 1, 1], 700, 140, 10, 18);
for (var ei = 0; ei < e.length; ei++) {
	var erow = e[ei];
	var etotal = 0;
	for (var ek = 0; ek < erow.items.length; ek++) { etotal += erow.items[ek].width; }
	etotal += 10 * (erow.items.length - 1);
	if (ei < e.length - 1 && !close(etotal, 700)) { fail('extra row fills ' + etotal); }
	for (var ej = 0; ej < erow.items.length; ej++) {
		var art = erow.items[ej].width - 18;
		if (ei < e.length - 1 && !close(art, erow.height)) { fail('art inside extra is not square: ' + art); }
	}
}

// a lone wide picture fits the width rather than overflowing it
var one = jawnosSalonRows([4], 400, 150, 0, 0);
if (one.length !== 1) { fail('one wide picture row'); }
if (!close(one[0].height, 100)) { fail('wide picture height ' + one[0].height); }
if (!close(one[0].items[0].width, 400)) { fail('wide picture width ' + one[0].items[0].width); }
process.exit(0);
JS
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $script;
	close $fh;
	my $rc = system($node, $file);
	is($rc, 0, 'salon rows fill the width, vary in height and keep each ratio');
}

# --- time headings combine light periods ------------------------------------
my ($tg) = $images =~ m{// \[\[gallery-time-groups\]\](.*?)// \[\[/gallery-time-groups\]\]}s;
my ($gday) = $images =~ /(function galleryDay\(ms\)\s*\{.*?\n\}\n)/s;
ok(defined $tg, 'the time grouping is marked for the runtime check');
ok(defined $gday, 'galleryDay is readable for the fallback check');
SKIP: {
	skip 'node is not installed', 1 unless $node && defined $tg && defined $gday;
	my $script = <<"JS";
function jawnosT(s) { return s; }
$tg
$gday
function fail(message) { console.error(message); process.exit(1); }
['setHours', 'setDate', 'toLocaleDateString', 'toDateString'].forEach(function (n) { try { delete Date.prototype[n]; } catch (e) {} });
function at(y, m, d) { return new Date(y, m - 1, d, 12, 0, 0).getTime(); }
var items = [];
function add(n, y, m, d) { for (var i = 0; i < n; i++) { items.push({ sort_time: at(y, m, d) }); } }
add(2, 2026, 6, 1); add(2, 2026, 6, 2); add(2, 2026, 6, 3); add(2, 2026, 6, 4); add(2, 2026, 6, 5); add(2, 2026, 6, 6); // week of 12 -> week
add(3, 2026, 6, 9); // week of 3 -> month
add(12, 2026, 7, 15); // day of 12 -> day
add(2, 2026, 8, 3); add(3, 2026, 8, 10); // two light weeks in Aug -> month of 5
add(10, 2026, 9, 5); // day of 10 -> day
add(2, 2026, 10, 5); add(3, 2026, 10, 7); add(5, 2026, 10, 9); // light days in one week = 10 -> week
var g = galleryTimeGroups(items);
var kinds = g.map(function(x) { return x.kind; }).join(',');
if (kinds !== 'week,month,day,month,day,week') { fail('kinds ' + kinds); }
var counts = g.map(function(x) { return x.count; }).join(',');
if (counts !== '12,3,12,5,10,10') { fail('counts ' + counts); }
if (g[0].from !== 0 || g[0].to !== 12) { fail('week bounds ' + g[0].from + '-' + g[0].to); }
if (g[1].from !== 12 || g[1].to !== 15) { fail('month bounds'); }
if (g[5].from !== 42 || g[5].to !== 52) { fail('last week bounds ' + g[5].from + '-' + g[5].to); }
if (g[0].label.indexOf('Week of') !== 0) { fail('week label ' + g[0].label); }
if (g[1].label.indexOf('2026') < 0 || g[1].label === g[0].label) { fail('month label ' + g[1].label); }
if (g[2].label.indexOf('2026') < 0) { fail('day label ' + g[2].label); }
var dl = galleryDay(at(2026, 6, 1));
if (!dl || dl.indexOf('2026') < 0) { fail('day fallback ' + dl); }
process.exit(0);
JS
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} $script;
	close $fh;
	my $rc = system($node, $file);
	is($rc, 0, 'days under ten gather into weeks, light weeks into months');
}
unlike($tg // '', qr/\.setDate\(|\.setHours\(/,
	'the time grouping never calls Date setters (jawn-web lacks them)');
like($images, qr/galleryDaysLong\[date\.getDay\(\)\]/,
	'galleryDay falls back to getter-only month and day names');
unlike($images, qr/date\.toDateString\(\)/,
	'no toDateString fallback (jawn-web lacks it)');
like($images, qr/else if \(window\.MutationObserver && !st\.gridObserver\)/,
	'jawn-web gets a geometry fallback when ResizeObserver is absent');
like($images, qr/attributeFilter: \['style', 'class'\]/,
	'watching the window frame style and class');

# --- the gallery photo wall --------------------------------------------------
like($gallery_tpl, qr/\.gallery_wall \{ display:flex; flex-wrap:wrap;/,
	'the photo grid is a salon wall');
like($gallery_tpl, qr/\.gallery_time_group \{/,
	'with a heading for each day, week or month group');
unlike($gallery_tpl, qr/\.gallery_tile \{[^}]*aspect-ratio:\s*1\s*\/\s*1/,
	'a gallery tile is no longer a forced square block');
like($gallery_tpl, qr/\.gallery_tile_missing \{/,
	'a failed thumbnail has a quiet missing-picture tile');
like($images, qr/function galleryJustify\(target\)/,
	'gallery.js has one re-pack entry point');
like($images, qr/this\.style\.display = 'flex';/,
	'the wall lays itself out as flex inline, so an old window shell is still rows');
like($images, qr/this\.style\.flexWrap = 'wrap';/,
	'and wraps inline');
like($images, qr/grid\.css\(\{ display: 'block', padding: '3px' \}\)/,
	'and overrides an old grid shell');
like($images, qr/jawnosSalonApply\(this, '\.gallery_tile', 170, 0\)/,
	'gallery tiles are laid out with the shared salon helper');
like($images, qr/galleryTimeGroups\(items\)/,
	'the render groups by the adaptive time headings');
like($images, qr/gallery_time_group/,
	'and draws each time group');
like($images, qr/load\.galleryar/,
	'a thumbnail that arrives re-packs at its real shape');
like($images, qr/error\.galleryar/,
	'a thumbnail that fails is marked instead of left blank');
like($images, qr/st\.gridObserver = new ResizeObserver/,
	'a gallery wall re-packs when its window changes width');

# --- the music icons (thumbnail) view ---------------------------------------
like($css, qr/#music \.music_grid \{\n\tdisplay: flex;\n\tflex-wrap: wrap;/,
	'the music icons view is a salon flex flow');
my ($grid_rule) = $css =~ /(#music \.music_grid \{.*?\n\})/s;
unlike($grid_rule // '', qr/grid-template-columns/,
	'and no longer a fixed-column grid');
like($css, qr/#music\[phone_layout="yes"\] \.music_grid \{[^}]*display: grid;/s,
	'a phone keeps its own plain grid of squares');
like($music, qr/function musicEntryRatio\(entry\)/,
	'music.js derives a picture ratio from the manifest entry');
like($music, qr/jawnosSalonRows\(ratios, avail, MUSIC_GRID_TARGET, gap, extra\)/,
	'and lays the icons view out with the shared salon helper');
like($music, qr/function musicGridLayout\(\)/,
	'one pass lays the whole queue into salon rows');
like($music, qr/el\.style\.display = 'flex';/,
	'the music wall lays its flex dress inline too');
like($music, qr/cards\[c\]\.style\.width = p\.width \+ 'px';/,
	'each mounted card takes its row width');
like($music, qr/art\.style\.height = p\.height \+ 'px';/,
	'and its picture takes the shared row height');
my ($fetch) = $music =~ /(function musicWindowFetch\(start, end, force, done\)\s*\{.*?\n\})/s;
like($fetch // '', qr/start = musicRowStart\(s, start\);/,
	'a window slice starts on a salon row boundary');
like($fetch // '', qr/end = \(end >= s\.total\) \? s\.total : musicRowEnd\(s, end\);/,
	'and ends on one');
my ($apply) = $music =~ /(function musicWindowApply\(\)\s*\{.*?\n\})/s;
like($apply // '', qr/grow\.height \+ chrome \+ row_gap/,
	'scroll padding over unmounted rows sums the salon heights');

# --- the help topics say what the wall is now --------------------------------
like($help, qr/salon-style wall, with pictures of different sizes/,
	'the Gallery help topic describes the salon wall');
like($help, qr/lighter days gather under the week that holds them/,
	'and the day/week/month combining');
like($help, qr/groups light days under a week or month/,
	'and its steps describe the combined headings');
like($help, qr/salon-style wall of pictures/,
	'the Music help topic describes the salon icons view');

done_testing();

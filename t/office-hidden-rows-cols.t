# tests-for: public/js/manager/office/06_grid.js public/js/manager/office/04_sheet.js lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Spreadsheet hidden rows and columns: the bounded sheet.hiddenRows /
#            hiddenCols lists are sanitized and shape-checked, the grid maths
#            collapses them and skips them on render and navigation, the cell
#            menu hides and shows them, and XLSX import/export carries them.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $grid = slurp('public/js/manager/office/06_grid.js');
like($grid, qr/function officeGridHiddenRowsOf\(sheet\)/, 'the grid reads hiddenRows');
like($grid, qr/function officeGridHiddenColsOf\(sheet\)/, 'and hiddenCols');
like($grid, qr/function officeGridSanitizeHiddenRows\(sheet\)/, 'rows are sanitized');
like($grid, qr/function officeGridSanitizeHiddenCols\(sheet\)/, 'columns are sanitized');
like($grid, qr/function officeGridVisibleRowsBefore\(sheet, r\)/, 'visible rows count before a row');
like($grid, qr/function officeGridRowTop\(sheet, r\)/, 'row pixel offsets collapse hidden rows');
like($grid, qr/function officeGridRowSpan\(sheet, r1, r2\)/, 'row spans collapse hidden rows');
like($grid, qr/function officeGridVisibleRowCount\(sheet, rowCount\)/, 'the canvas counts visible rows');
like($grid, qr/function officeGridRowAtOrdinal\(sheet, ordinal, rowCount\)/, 'scroll ordinals map to sheet rows');
like($grid, qr/officeGridIndexHidden\(hiddenCols, c\)/, 'a hidden column gets zero width in the prefix');
like($grid, qr/if \(officeGridRowHidden\(sheet, rr\)\) \{ continue; \}/, 'hidden rows are skipped when rendering');
like($grid, qr/if \(officeGridColHidden\(sheet, cc\)\) \{ continue; \}/, 'hidden columns are skipped when rendering');
like($grid, qr/label: jawnosT\('Hide'\)/, 'the cell menu has a Hide submenu');
like($grid, qr/jawnosT\('Show hidden rows'\)/, 'which can show hidden rows');
like($grid, qr/jawnosT\('Show hidden columns'\)/, 'and hidden columns');
like($grid, qr/function officeGridHideSelection\(axis\)/, 'the hide action exists');
like($grid, qr/function officeGridShowHidden\(axis\)/, 'the show action exists');
like($grid, qr/sheet\.hiddenRows = sheet\.hiddenRows\.map\(function\(hr\) \{ return hr >= rowAt/, 'inserting a row shifts hidden rows');
like($grid, qr/sheet\.hiddenCols = sheet\.hiddenCols\.filter/, 'deleting a column adjusts hidden columns');
like($grid, qr/officeGridRowHidden\(dims\.sheet, rr\)/, 'arrow navigation skips hidden rows');

my $sheet = slurp('public/js/manager/office/04_sheet.js');
like($sheet, qr/if \(rowInfo && rowInfo\.hidden === true\) \{ hiddenRows\.push\(index\); \}/,
	'XLSX import reads hidden rows');
like($sheet, qr/if \(colInfo && colInfo\.hidden === true\) \{ hiddenCols\.push\(index\); \}/,
	'XLSX import reads hidden columns');
like($sheet, qr/if \(hiddenRows\.length\) \{ sheetOut\.hiddenRows = hiddenRows; \}/,
	'and stores them on the sheet model');
like($sheet, qr/xlsxRows\[rn\] = \{ hidden: true \};/, 'XLSX export writes hidden rows');
like($sheet, qr/xlsxCols\[cn\] = \{ hidden: true \};/, 'XLSX export writes hidden columns');

my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/for my \$prop \(\['hiddenRows', 49999, 5000/, 'the save route validates hidden rows');
like($controller, qr/\['hiddenCols', 499, 500/, 'and hidden columns');
like($controller, qr/sheet \$label must be a list/, 'refuses a non-list');
like($controller, qr/a hidden \$one index is out of bounds/, 'refuses an out-of-range index');
like($controller, qr/sheet \$label must not repeat an index/, 'refuses a duplicate index');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/Hide \(rows, columns, and showing hidden rows or columns\)/,
	'the help topic names the Hide submenu');
like($help, qr/'Show hidden rows', 'Show hidden columns'/, 'and its controls');
like(slurp('docs/office-roadmap.md'), qr/Spreadsheet hidden rows\/columns and cell links \(2026-12-24\)/,
	'the roadmap records the slice');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to run the grid helpers', 1 unless $node && -x $node;
	my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date, isFinite: isFinite,
	Number: Number, String: String, Array: Array, Object: Object, parseInt: parseInt,
	setTimeout: setTimeout, clearTimeout: clearTimeout,
	$: function() { return { on: function() { return this; }, off: function() { return this; } }; },
	window: {}, document: {} };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var out = {};
var prefix = ctx.officeGridColPrefix({ hiddenCols: [1] }, 3);
out.widths = prefix.widths;
out.total = prefix.total;
out.visible = ctx.officeGridVisibleRowCount({ hiddenRows: [1, 3] }, 5);
out.top2 = ctx.officeGridRowTop({ hiddenRows: [1] }, 2);
out.span = ctx.officeGridRowSpan({ hiddenRows: [1] }, 0, 3);
out.ordinal = ctx.officeGridRowAtOrdinal({ hiddenRows: [1] }, 1, 5);
out.sanitizedRows = ctx.officeGridSanitizeHiddenRows({ hiddenRows: [3, 'x', 2, 2, -1, 60000] });
out.sanitizedCols = ctx.officeGridSanitizeHiddenCols({ hiddenCols: [0, 0, 500] });
out.resolvedWidths = ctx.officeGridResolvePrefix({ hiddenCols: [1] }, 3, undefined).widths;
out.hidden = ctx.officeGridRowHidden({ hiddenRows: [2] }, 2);
out.shown = ctx.officeGridColHidden({ hiddenCols: [2] }, 1);
console.log(JSON.stringify(out));
JS
	close $hfh;
	my $json = `$node $harness "$root/public/js/manager/office/06_grid.js" 2>&1`;
	my $out = eval { JSON::PP->new->decode($json) };
	ok(ref $out eq 'HASH', 'the grid helpers run in a bare vm (' . ($json || '') . ')');
	if (ref $out eq 'HASH') {
		is_deeply($out->{'widths'}, [112, 0, 112], 'a hidden column carries zero width');
		is($out->{'total'}, 224, 'the prefix total skips the hidden column');
		is($out->{'visible'}, 3, 'only visible rows are counted');
		is($out->{'top2'}, 32, 'row top collapses the hidden row above');
		is($out->{'span'}, 64, 'a row span counts visible rows');
		is($out->{'ordinal'}, 2, 'the second visible row is sheet row 2');
		is_deeply($out->{'sanitizedRows'}, [2, 3], 'hidden rows keep bounded unique sorted indexes');
		is_deeply($out->{'sanitizedCols'}, [0], 'hidden columns drop duplicates and out-of-range indexes');
		is_deeply($out->{'resolvedWidths'}, [112, 0, 112], 'a resolved prefix keeps zero widths');
		ok($out->{'hidden'}, 'row 2 is hidden');
		ok(!$out->{'shown'}, 'column 1 is not hidden');
	}
}

done_testing();

# tests-for: public/js/manager/office/06_grid.js public/js/manager/office/04_sheet.js templates/apps/office_app.html.ep lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Spreadsheet cell hyperlinks: the cell.link field is scheme-checked
#            on save, import and export (http, https, mailto, #), the grid marks
#            a linked cell and opens it on Ctrl/Cmd+click or from the cell menu,
#            and XLSX import/export carries the link.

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
like($grid, qr/function officeGridSanitizeLink\(value\)/, 'the grid sanitizes a cell link');
like($grid, qr/function officeGridCellLinkAt\(sheet, r, c\)/, 'it reads a cell link');
like($grid, qr/function officeGridLinkSet\(r, c, value\)/, 'one setter stores or removes a link');
like($grid, qr/function officeGridLinkPrompt\(r, c\)/, 'the menu prompt asks for the link');
like($grid, qr/function officeGridOpenLink\(url\)/, 'links open through the allowed-scheme check');
like($grid, qr/label: jawnosT\('Link'\)/, 'the cell menu has a Link submenu');
like($grid, qr/jawnosT\('Add link'\)[\s\S]*jawnosT\('Open link'\)[\s\S]*jawnosT\('Remove link'\)/,
	'with add, open and remove');
like($grid, qr/office_grid_has_link/, 'a linked cell carries a marker class');
like($grid, qr/if \(e && \(e\.ctrlKey \|\| e\.metaKey\)\)/, 'Ctrl/Cmd+click opens a link');

my $sheet = slurp('public/js/manager/office/04_sheet.js');
like($sheet, qr/function officeSheetCleanLink\(value\)/, 'the sheet shares the link rule');
like($sheet, qr/if \(raw\.l && typeof raw\.l === 'object' && raw\.l\.Target/, 'XLSX import reads cell hyperlinks');
like($sheet, qr/if \(linkTarget\) \{ cell = attachLink\(cell, linkTarget\); \}/,
	'and attaches the clean target');
like($sheet, qr/if \(exportLink\) \{ entry\.l = \{ Target: exportLink \}; \}/, 'XLSX export writes hyperlinks');

my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/\$key eq 'style' \|\| \$key eq 'link'/, 'a cell object may carry a link');
like($controller, qr/a cell link must be an http, https, mailto or # link/,
	'and the save route refuses any other scheme');

my $template = slurp('templates/apps/office_app.html.ep');
like($template, qr/\.office_grid_cell\.office_grid_has_link \{ color: #1a4f9c; text-decoration: underline; \}/,
	'a linked cell renders underlined');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/Link \(add, edit, open or remove a cell hyperlink; Ctrl\+click or Cmd\+click opens one\)/,
	'the help topic explains the Link submenu');
like($help, qr/carrying its formulas, number formats, hyperlinks, hidden rows and columns, column widths, named ranges and active sheet/,
	'and that XLSX import carries hyperlinks');
like(slurp('docs/office-roadmap.md'), qr/Spreadsheet hidden rows\/columns and cell links \(2026-12-24\)/,
	'the roadmap records the slice');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to run the link rule', 1 unless $node && -x $node;
	my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var sheetSrc = fs.readFileSync(process.argv[2], 'utf8');
var gridSrc = fs.readFileSync(process.argv[3], 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date, isFinite: isFinite,
	Number: Number, String: String, Array: Array, Object: Object, parseInt: parseInt,
	setTimeout: setTimeout, clearTimeout: clearTimeout,
	$: function() { return { on: function() { return this; }, off: function() { return this; } }; },
	window: {}, document: {} };
vm.createContext(ctx);
vm.runInContext(sheetSrc, ctx);
vm.runInContext(gridSrc, ctx);
var out = {};
out.https = ctx.officeSheetCleanLink('  https://example.test/page  ');
out.mailto = ctx.officeSheetCleanLink('mailto:someone@example.test');
out.anchor = ctx.officeSheetCleanLink('#section');
out.js = ctx.officeSheetCleanLink('javascript:alert(1)');
out.data = ctx.officeSheetCleanLink('data:text/html,hi');
out.bare = ctx.officeSheetCleanLink('example.test');
out.long = ctx.officeSheetCleanLink('https://example.test/' + new Array(2100).join('a'));
out.gridOk = ctx.officeGridSanitizeLink('mailto:someone@example.test');
out.gridBad = ctx.officeGridSanitizeLink('javascript:alert(1)');
console.log(JSON.stringify(out));
JS
	close $hfh;
	my $json = `$node $harness "$root/public/js/manager/office/04_sheet.js" "$root/public/js/manager/office/06_grid.js" 2>&1`;
	my $out = eval { JSON::PP->new->decode($json) };
	ok(ref $out eq 'HASH', 'the link rule runs in a bare vm (' . ($json || '') . ')');
	if (ref $out eq 'HASH') {
		is($out->{'https'}, 'https://example.test/page', 'https is kept, trimmed');
		is($out->{'mailto'}, 'mailto:someone@example.test', 'mailto is kept');
		is($out->{'anchor'}, '#section', 'an in-document anchor is kept');
		is($out->{'js'}, '', 'javascript: is refused');
		is($out->{'data'}, '', 'data: is refused');
		is($out->{'bare'}, '', 'a bare word is refused');
		is($out->{'long'}, '', 'a link over the length cap is refused');
		is($out->{'gridOk'}, 'mailto:someone@example.test', 'the grid accepts a clean mailto link');
		is($out->{'gridBad'}, '', 'and refuses javascript:');
	}
}

done_testing();

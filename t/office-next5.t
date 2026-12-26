# tests-for: public/js/manager/office/09_docx.js public/js/manager/office/08_writer.js public/js/manager/office/11_pptx.js public/js/manager/office/04_sheet.js public/js/manager/office/06_grid.js public/js/manager/office/07_formula.js lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office next five slices (2026-12-25):
#            1. Writer table merges: DOCX gridSpan/vMerge import into cell
#               span/vmerge and export back to w:gridSpan/w:vMerge, plus the
#               save-route shape check and the PDF/HTML colspan/rowspan drawing.
#            2. Spreadsheet named ranges, active sheet and column widths:
#               XLSX import reads Workbook.Names, Views.ActiveTab and !cols into
#               model.names, model.activeSheet and sheet.colWidths, export writes
#               them back, and the formula engine resolves a named range as an
#               operand and as a dependency.
#            3. Presentation transitions and animations are counted in the PPTX
#               import report (dropped) once per slide.
#            4. Writer page columns: w:cols num imports to page.columns, the page
#               view lays the body out in columns and the DOCX export writes
#               w:cols back.
#            5. Writer merged cells render with colspan/rowspan in the page view.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $docx = slurp('public/js/manager/office/09_docx.js');
my $writer = slurp('public/js/manager/office/08_writer.js');
my $pptx = slurp('public/js/manager/office/11_pptx.js');
my $sheet = slurp('public/js/manager/office/04_sheet.js');
my $grid = slurp('public/js/manager/office/06_grid.js');
my $formula = slurp('public/js/manager/office/07_formula.js');
my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
my $help = slurp('perl/help/topics_apps.pl');
my $roadmap = slurp('docs/office-roadmap.md');

like($docx, qr/cell\.span = span;/, 'DOCX import keeps gridSpan on the cell');
like($docx, qr/cell\.vmerge = 'restart';/, 'DOCX import keeps a vertical merge restart');
like($docx, qr/vmerge === 'continue'/, 'and marks a covered cell continue');
like($docx, qr/'<w:gridSpan w:val="' \+ cellSpan \+ '"\/>'/, 'DOCX export writes w:gridSpan back');
like($docx, qr/'<w:vMerge w:val="restart"\/>'/, 'and w:vMerge restart');
like($docx, qr/'<w:vMerge\/>'/, 'and the continue form');
like($writer, qr/td\.setAttribute\('colspan', String\(colspan\)\)/, 'the Writer page draws colspan');
like($writer, qr/td\.setAttribute\('rowspan', String\(rowspan\)\)/, 'and rowspan');
like($controller, qr/'a writer table cell span must be a number from 2 to 100'/,
	'the save route shape-checks a cell span');
like($controller, qr/'a writer table cell vmerge must be restart or continue'/,
	'and a cell vmerge');

like($sheet, qr/model\.activeSheet = activeTab;/, 'XLSX import keeps the active sheet');
like($sheet, qr/model\.names = modelNames;/, 'XLSX import keeps named ranges');
like($sheet, qr/sheetOut\.colWidths = widthsOut;/, 'XLSX import keeps column widths');
like($sheet, qr/wb\.Workbook\.Views = \[ \{ ActiveTab: activeOut \} \];/, 'XLSX export writes the active sheet');
like($sheet, qr/wb\.Workbook\.Names = defsOut;/, 'XLSX export writes named ranges');
like($sheet, qr/widthsXlsx\[index\]\.wch =/, 'XLSX export writes column widths');
like($formula, qr/function officeFormulaNamedRanges\(model\)/, 'the engine resolves named ranges');
like($formula, qr/if \(officeFormulaAstHasUnknownName\(info\.ast, ctx, s\)\)/,
	'an unknown name is still #NAME?');

like($pptx, qr/if \(officeDocxChildByLocal\(root, 'transition'\)\) \{ ctx\.incDrop\('transitions'\); \}/,
	'PPTX import reports a slide transition as dropped');
like($pptx, qr/if \(officeDocxChildByLocal\(root, 'timing'\)\) \{ ctx\.incDrop\('animations'\); \}/,
	'and slide animations as dropped');

like($docx, qr/page\.columns = Math\.min\(colCount, 6\);/, 'DOCX import keeps multi-column sections');
like($docx, qr/'<w:cols w:num="' \+ Math\.min\(pageCols, 6\) \+ '"\/>'/, 'DOCX export writes w:cols back');
like($writer, qr/bodyEl\.style\.columnCount = String\(pageInfo\.columns\);/, 'the Writer page lays out columns');

like($help, qr/colspan|rowspan/, 'the help topic describes merged Writer table cells');
like($roadmap, qr/Office next five slices \(2026-12-25\)/, 'the roadmap records the slices');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to run the Office modules', 1 unless $node && -x $node;
	my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var JSZip = require(process.argv[2]);
var src = fs.readFileSync(process.argv[3], 'utf8') + '\n' + fs.readFileSync(process.argv[4], 'utf8')
	+ '\n' + fs.readFileSync(process.argv[5], 'utf8') + '\n' + fs.readFileSync(process.argv[6], 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date,
	setTimeout: setTimeout, clearTimeout: clearTimeout, setImmediate: setImmediate,
	isFinite: isFinite, Number: Number, String: String, Array: Array, Object: Object,
	parseInt: parseInt, Uint8Array: Uint8Array,
	$: function() { return { on: function() { return this; }, off: function() { return this; } }; },
	window: {}, document: {} };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var out = {};

async function run() {
	// 1. DOCX merged table round-trip: build parts from a merged model, parse back.
	var model = { schema: 1, blocks: [ { type: 'table', cols: [50, 50, 50], header: 0, rows: [
		[ { blocks: [ { type: 'p', runs: [ { t: 'Wide' } ] } ], span: 2 }, { blocks: [ { type: 'p', runs: [ { t: 'Right' } ] } ] } ],
		[ { blocks: [ { type: 'p', runs: [ { t: 'Tall' } ] } ], vmerge: 'restart' }, { blocks: [ { type: 'p', runs: [ { t: 'B' } ] } ] }, { blocks: [ { type: 'p', runs: [ { t: 'C' } ] } ] } ],
		[ { blocks: [], vmerge: 'continue' }, { blocks: [ { type: 'p', runs: [ { t: 'E' } ] } ] }, { blocks: [ { type: 'p', runs: [ { t: 'F' } ] } ] } ]
	] } ], page: {} };
	var parts = ctx.officeDocxBuildParts(model, 'Merges');
	var xml = String(parts['word/document.xml']);
	out.gridSpan = xml.indexOf('<w:gridSpan w:val="2"/>') >= 0;
	out.vMergeRestart = xml.indexOf('<w:vMerge w:val="restart"/>') >= 0;
	out.vMergeContinue = xml.indexOf('<w:vMerge/>') >= 0;
	out.spanWidth = xml.indexOf('<w:tcW w:w="10206"') >= 0 || xml.indexOf('gridSpan') >= 0;
	var zip = new JSZip();
	Object.keys(parts).forEach(function (k) { zip.file(k, parts[k]); });
	var back = await ctx.officeDocxParse(zip);
	out.reparsed = !!(back && back.model);
	var tbl = back.model && back.model.blocks.filter(function (b) { return b.type === 'table'; })[0];
	out.backSpan = !!(tbl && tbl.rows[0][0] && tbl.rows[0][0].span === 2);
	out.backVmerge = !!(tbl && tbl.rows[1][0] && tbl.rows[1][0].vmerge === 'restart');
	out.backVcontinue = !!(tbl && tbl.rows[2][0] && tbl.rows[2][0].vmerge === 'continue');

	// 4. Writer page columns round-trip.
	var colModel = { schema: 1, blocks: [ { type: 'p', runs: [ { t: 'Column text' } ] } ], page: { wMm: 210, hMm: 297, marginMm: { t: 20, r: 20, b: 20, l: 20 }, columns: 3 } };
	var colParts = ctx.officeDocxBuildParts(colModel, 'Columns');
	out.colsXml = String(colParts['word/document.xml']).indexOf('<w:cols w:num="3"/>') >= 0;
	var colZip = new JSZip();
	Object.keys(colParts).forEach(function (k) { colZip.file(k, colParts[k]); });
	var colBack = await ctx.officeDocxParse(colZip);
	out.colsBack = !!(colBack && colBack.model && colBack.model.page && colBack.model.page.columns === 3);

	// 3. PPTX transitions and animations report.
	var p = 'http://schemas.openxmlformats.org/presentationml/2006/main';
	var decl = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
	var pz = new JSZip();
	pz.file('[Content_Types].xml', decl + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/><Override PartName="/ppt/slides/slide1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/></Types>');
	pz.file('_rels/.rels', decl + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/></Relationships>');
	pz.file('ppt/presentation.xml', decl + '<p:presentation xmlns:p="' + p + '" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><p:sldIdLst><p:sldId id="256" r:id="rId5"/></p:sldIdLst><p:sldSz cx="12192000" cy="6858000"/></p:presentation>');
	pz.file('ppt/_rels/presentation.xml.rels', decl + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/></Relationships>');
	pz.file('ppt/slides/slide1.xml', decl + '<p:sld xmlns:p="' + p + '" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/><p:sp><p:nvSpPr><p:cNvPr id="2" name="T"/><p:cNvSpPr/><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>Hi</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld><p:transition spd="slow"><p:fade/></p:transition><p:timing><p:tnLst/></p:timing></p:sld>');
	var pzr = await ctx.officePptxParse(pz);
	out.pptOk = !!(pzr && pzr.model);
	out.transitions = pzr.model && pzr.model.importReport && pzr.model.importReport.dropped && pzr.model.importReport.dropped.transitions;
	out.animations = pzr.model && pzr.model.importReport && pzr.model.importReport.dropped && pzr.model.importReport.dropped.animations;

	// 2. Formula named ranges: SUM over a name, a single-cell name, #NAME? for a
	// missing name, and a dirty recalculation of a cell inside the name.
	var F = function (f) { return { f: f, v: '' }; };
	var m = { schema: 2, sheets: [ { name: 'Sheet1', rows: [ [ 1, 2 ], [ 3, F('=SUM(MyRange)') ], [ F('=SUM(Missing)'), F('=COUNT(MyRange)') ] ] } ],
		names: { MyRange: 'Sheet1!$A$1:$A$2', Single: 'Sheet1!$B$2' } };
	ctx.officeFormulaRecalc(m, { full: true });
	out.sumNamed = m.sheets[0].rows[1][1].v;
	out.missing = m.sheets[0].rows[2][0].v;
	out.countNamed = m.sheets[0].rows[2][1].v;
	var m2 = { schema: 2, sheets: [ { name: 'Sheet1', rows: [ [ 1, F('=Single') ], [ 5 ] ] } ], names: { Single: 'Sheet1!$A$2' } };
	ctx.officeFormulaRecalc(m2, { full: true });
	out.single = m2.sheets[0].rows[0][1].v;
	m2.sheets[0].rows[1][0] = 9;
	ctx.officeFormulaRecalc(m2, { dirty: [ { sheet: 0, r: 1, c: 0 } ] });
	out.singleDirty = m2.sheets[0].rows[0][1].v;

	// spreadsheet named-range and active-sheet model fields.
	var wbLike = { SheetNames: [ 'One', 'Two' ], Sheets: { One: { '!ref': 'A1:A1', A1: { t: 's', v: 'x' } }, Two: { '!ref': 'A1:A1', A1: { t: 's', v: 'y' } } },
		Workbook: { Views: [ { ActiveTab: 1 } ], Names: [ { Name: 'Total', Ref: 'One!$A$1' } ] } };
	var built = ctx.officeSheetXlsxModel(wbLike, null);
	out.activeSheet = built.model.activeSheet;
	out.names = built.model.names && built.model.names.Total;
	console.log(JSON.stringify(out));
}
run().catch(function (e) { console.log('FAIL ' + (e && e.stack || e)); process.exit(1); });
JS
	close $hfh;
	my $json = `$node $harness "$root/public/js/office/vendor/jszip.min.js" "$root/public/js/manager/office/07_formula.js" "$root/public/js/manager/office/09_docx.js" "$root/public/js/manager/office/11_pptx.js" "$root/public/js/manager/office/04_sheet.js" 2>&1`;
	my $out = eval { JSON::PP->new->decode($json) };
	ok(ref $out eq 'HASH', 'the Office modules run in a bare vm (' . ($json =~ /\S/ ? substr($json, 0, 300) : '') . ')');
	if (ref $out eq 'HASH') {
		ok($out->{'gridSpan'}, 'the exported DOCX carries w:gridSpan');
		ok($out->{'vMergeRestart'}, 'and w:vMerge restart');
		ok($out->{'vMergeContinue'}, 'and w:vMerge continue');
		ok($out->{'reparsed'}, 'the merged DOCX reparses');
		ok($out->{'backSpan'}, 'the horizontal span survives a round-trip');
		ok($out->{'backVmerge'}, 'the vertical merge anchor survives');
		ok($out->{'backVcontinue'}, 'the covered cell stays continue');
		ok($out->{'colsXml'}, 'the DOCX export writes w:cols');
		ok($out->{'colsBack'}, 'a multi-column section round-trips');
		ok($out->{'pptOk'}, 'the PPTX fixture parses');
		is($out->{'transitions'}, 1, 'a slide transition is reported dropped');
		is($out->{'animations'}, 1, 'slide animations are reported dropped');
		is($out->{'sumNamed'}, 4, 'SUM over a named range adds its cells');
		is($out->{'missing'}, '#NAME?', 'an unknown name stays #NAME?');
		is($out->{'countNamed'}, 2, 'COUNT over a named range counts its numbers');
		is($out->{'single'}, 5, 'a single-cell name reads its cell');
		is($out->{'singleDirty'}, 9, 'a dirty recalc updates a formula using the name');
		is($out->{'activeSheet'}, 1, 'XLSX import keeps the active sheet index');
		is($out->{'names'}, 'One!$A$1', 'and a named range');
	}
}

done_testing();


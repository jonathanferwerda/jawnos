# tests-for: public/js/manager/office/04_sheet.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    XLSX chart and pivot table reporting: the archive's chart and
#            pivot-table parts are counted from the ZIP member names, recorded
#            on the model's importReport.converted and named on the status line
#            (charts as placeholders, pivots as values); the export status names
#            them as staying in the Office document.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $sheet = slurp('public/js/manager/office/04_sheet.js');
like($sheet, qr/function officeSheetXlsxObjectReport\(bytes\)/, 'the archive object report exists');
like($sheet, qr/var chartRe = \/xl\\\/charts\\\/\(chart\[0-9A-Za-z_\\-\]\+\\.xml\)\/g;/, 'it scans chart parts');
like($sheet, qr/var pivotRe = \/xl\\\/pivotTables\\\/\(pivotTable\[0-9A-Za-z_\\-\]\+\\.xml\)\/g;/, 'and pivot-table parts');
like($sheet, qr/model\.importReport = \{ converted: converted \};/,
	'the model records the report');
like($sheet, qr/officeSheetXlsxModel\(xlsxWorkbook, buffer\)/, 'the import passes the raw bytes');
like($sheet, qr/jawnosT\('charts \(placeholders only\)'\)/, 'the status line names chart placeholders');
like($sheet, qr/jawnosT\('pivot tables kept as values'\)/, 'and pivot tables as values');
like($sheet, qr/Charts and pivot tables stay in the Office document, not the XLSX file\./,
	'the export status says they stay in the Office document');
like($sheet, qr/conditionalFormatting/, 'the model preserves conditional formatting as sheet metadata');
like($sheet, qr/dataValidations/, 'and data validations as sheet metadata');
like($sheet, qr/conditionalFormattingRules/, 'the import report counts conditional formatting rules');
like($sheet, qr/dataValidationRanges/, 'and data validation ranges');
like($sheet, qr/jawnosT\('conditional formatting rules kept as sheet metadata'\)/, 'the status line names kept conditional formatting');
like($sheet, qr/jawnosT\('data validation ranges kept as sheet metadata'\)/, 'and kept data validation');
like(slurp('docs/office-roadmap.md'), qr/XLSX chart and pivot report \(2026-12-24\)/,
	'the roadmap records the slice');
like(slurp('perl/help/topics_apps.pl'), qr/A workbook chart is named as a placeholder in the import report and a pivot table comes through as its values/,
	'the help topic explains the report');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to run the archive scan', 1 unless $node && -x $node;
	my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date, isFinite: isFinite,
	Number: Number, String: String, Array: Array, Object: Object, parseInt: parseInt,
	Uint8Array: Uint8Array,
	$: function() { return { on: function() { return this; }, off: function() { return this; } }; },
	XLSX: { utils: {
		decode_range: function(ref) { var p = String(ref).split(':'); var dec = function(a) { var m = /^([A-Z]+)([0-9]+)$/.exec(a); var c = 0; for (var i = 0; i < m[1].length; i++) { c = c * 26 + (m[1].charCodeAt(i) - 64); } return { r: parseInt(m[2], 10) - 1, c: c - 1 }; }; return { s: dec(p[0]), e: dec(p[1] || p[0]) }; },
		encode_cell: function(rc) { var c = rc.c + 1, s = ''; while (c > 0) { var rem = (c - 1) % 26; s = String.fromCharCode(65 + rem) + s; c = Math.floor((c - 1) / 26); } return s + (rc.r + 1); }
	} },
	window: {}, document: {} };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var text = 'PK\u0003\u0004' + 'xl/charts/chart1.xml' + 'xl/charts/chart2.xml' + 'xl/pivotTables/pivotTable1.xml' + 'xl/worksheets/sheet1.xml';
var pad = new Array(17000).join('a');
var bytes = [];
var full = pad + text;
for (var i = 0; i < full.length; i++) { bytes.push(full.charCodeAt(i) & 255); }
var arr = Uint8Array.from(bytes);
var out = {};
out.report = ctx.officeSheetXlsxObjectReport(arr);
out.empty = ctx.officeSheetXlsxObjectReport(new Uint8Array(0));
out.none = ctx.officeSheetXlsxObjectReport(Uint8Array.from([80, 75, 3, 4, 65, 66, 67]));
var model = ctx.officeSheetXlsxModel({ SheetNames: [], Sheets: {} }, arr);
out.reportModel = model.model.importReport || null;
var plain = ctx.officeSheetXlsxModel({ SheetNames: [], Sheets: {} }, Uint8Array.from([80, 75, 3, 4]));
out.plainModel = plain.model.importReport || null;
var cfWb = { SheetNames: ['S'], Sheets: { S: { '!ref': 'A1:B2',
	'!conditionalFormatting': [ { ref: 'A1:A2', rules: [ { type: 'cellIs', operator: 'greaterThan', formula: ['5'] }, { type: 'colorScale' } ] } ],
	'!dataValidations': [ { sqref: 'B1:B2', type: 'list', formula1: '"a,b"' } ] } } };
var cfBuilt = ctx.officeSheetXlsxModel(cfWb, new Uint8Array(0));
out.cfReport = cfBuilt.model.importReport || null;
out.cfSheet = cfBuilt.model.sheets[0] || null;
out.cfDropped = cfBuilt.dropped || null;
console.log(JSON.stringify(out));
JS
	close $hfh;
	my $json = `$node $harness "$root/public/js/manager/office/04_sheet.js" 2>&1`;
	my $out = eval { JSON::PP->new->decode($json) };
	ok(ref $out eq 'HASH', 'the archive scan runs in a bare vm (' . ($json || '') . ')');
	if (ref $out eq 'HASH') {
		is($out->{'report'}->{'charts'}, 2, 'two chart parts are counted');
		is($out->{'report'}->{'pivots'}, 1, 'one pivot table is counted');
		is($out->{'empty'}->{'charts'}, 0, 'an empty archive has no charts');
		is($out->{'none'}->{'pivots'}, 0, 'unrelated member names do not match');
		is($out->{'reportModel'}->{'converted'}->{'charts'}, 2, 'the model carries the report');
		is($out->{'reportModel'}->{'converted'}->{'pivots'}, 1, 'including pivots');
		ok(!defined $out->{'plainModel'}, 'a workbook without charts or pivots gets no report');
		is($out->{'cfReport'}->{'converted'}->{'conditionalFormattingRules'}, 2, 'two conditional formatting rules are counted');
		is($out->{'cfReport'}->{'converted'}->{'dataValidationRanges'}, 1, 'one data validation range is counted');
		is(scalar @{ $out->{'cfSheet'}->{'conditionalFormatting'} }, 1, 'conditional formatting is preserved on the sheet');
		is($out->{'cfSheet'}->{'conditionalFormatting'}->[0]->{'rules'}->[0]->{'type'}, 'cellIs', 'the rule type is kept');
		is($out->{'cfSheet'}->{'conditionalFormatting'}->[0]->{'rules'}->[0]->{'formula'}->[0], '5', 'the rule formula text is kept un-evaluated');
		is($out->{'cfSheet'}->{'dataValidations'}->[0]->{'sqref'}, 'B1:B2', 'the validation range is kept');
		is($out->{'cfDropped'}->{'cfRules'}, 2, 'the dropped counters carry the conditional formatting count');
	}
}

done_testing();

# tests-for: public/js/manager/office/07_formula.js public/js/manager/office/06_grid.js public/js/manager/office/04_sheet.js public/js/manager/office.js lib/JawnOS/Office/Csv.pm
# covers:    The Office formula engine: the closed grammar, Excel
#            coercion/error semantics, dependency recalculation with
#            cycles, SUMIF/SUMIFS criteria, and the grid's display-vs-editor
#            cell text. Expected values are hand-computed from Excel
#            documented semantics (no LibreOffice on this box to regenerate
#            them against); the engine runs in a bare node vm context.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Test::More;

my $root = "$FindBin::Bin/..";

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is needed to run the formula engine' unless $node && -x $node;

my $engine = read_file("$root/public/js/manager/office/07_formula.js");
like( $engine, qr/function officeFormulaRecalc\(/, 'the engine recalculates a model' );
like( $engine, qr/function officeFormulaParse\(/, 'the engine has a closed parser' );
like( $engine, qr/function officeFormulaCellFromText\(/, 'typed text becomes a formula cell in one place' );
like( $engine, qr/function officeFormulaFormatValue\(/, 'number formats render through one formatter' );
like( $engine, qr/function officeFormulaFormatPresets\(/, 'the format presets are the engine\'s list' );
like( $engine, qr/function officeFormulaSerialFromCivil\(/, 'civil dates convert to serials in one place' );
like( $engine, qr/function officeFormulaCivilFromSerial\(/, 'serials convert back to civil dates' );
unlike( $engine, qr/\beval\s*\(|new Function/, 'formulas are never evaluated as code' );

my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $fh <<'JS';
var fs = require('fs'), vm = require('vm'), paths = process.argv.slice(2);
var src = paths.map(function (p) { return fs.readFileSync(p, 'utf8'); }).join('');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date,
	setTimeout: function () {}, clearTimeout: function () {},
	setInterval: function () { return 0; }, clearInterval: function () {},
	window: {}, document: undefined };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var officeFormulaRecalc = ctx.officeFormulaRecalc;
var officeFormulaParse = ctx.officeFormulaParse;
var officeFormulaIsFormula = ctx.officeFormulaIsFormula;
var officeFormulaEditorText = ctx.officeFormulaEditorText;
var officeFormulaCellText = ctx.officeFormulaCellText;
var officeFormulaCellFromText = ctx.officeFormulaCellFromText;
var officeFormulaSerialFromCivil = ctx.officeFormulaSerialFromCivil;
var officeFormulaCivilFromSerial = ctx.officeFormulaCivilFromSerial;
var officeFormulaFormatValue = ctx.officeFormulaFormatValue;
var officeFormulaFormatPresets = ctx.officeFormulaFormatPresets;

var fail = 0;
function ok(cond, label) { console.log((cond ? 'ok   ' : 'FAIL ') + label); if (!cond) fail++; }
function eq(a, b, label) { ok(a === b, label + ' (' + JSON.stringify(a) + ' === ' + JSON.stringify(b) + ')'); }
function approx(a, b, label) { ok(typeof a === 'number' && Math.abs(a - b) < 1e-9, label + ' (' + a + ' ~= ' + b + ')'); }
function sheet(rows, name) { return { name: name || 'Sheet1', rows: rows }; }
function model(sheets) { return { schema: 2, sheets: sheets }; }
function F(f) { return { f: f, v: '' }; }
function calc(m) { return officeFormulaRecalc(m, { full: true }); }
function at(m, s, r, c) { return m.sheets[s || 0].rows[r][c]; }
function txt(m, s, r, c) { return officeFormulaCellText(at(m, s, r, c)); }
function val(m, s, r, c) { var cell = at(m, s, r, c); return cell && typeof cell === 'object' ? cell.v : cell; }

// precedence and operators
var m1 = model([sheet([[F('=1+2*3'), F('=(1+2)*3'), F('=-2^2'), F('=2^3^2'), F('=50%^2'), F('=100+10%')]])]);
calc(m1);
eq(val(m1,0,0,0), 7, 'mul before add');
eq(val(m1,0,0,1), 9, 'parens group');
eq(val(m1,0,0,2), 4, 'unary minus binds tighter than ^');
eq(val(m1,0,0,3), 64, '^ is left associative');
eq(val(m1,0,0,4), 0.25, '% binds tighter than ^');
approx(val(m1,0,0,5), 100.1, 'percent literal in addition');

// coercion: scalar coerces, ranges ignore text
var m2 = model([sheet([
	['3', F('=A1+1'), F('=SUM(A1:A1)'), F('="10%"+1'), F('="abc"+1'), F('=SUM("3",1)')]
])]);
calc(m2);
eq(val(m2,0,0,1), 4, 'numeric text coerces in scalar arithmetic');
eq(val(m2,0,0,2), 0, 'SUM over a text range ignores it');
approx(val(m2,0,0,3), 1.1, 'percent text coerces');
eq(val(m2,0,0,4), '#VALUE!', 'non-numeric text is #VALUE!');
eq(val(m2,0,0,5), 4, 'SUM direct text argument coerces');

// aggregates and empties
var m3 = model([sheet([
	[1, '3', 2, F('=SUM(A1:C1)'), F('=COUNT(A1:C1)'), F('=AVERAGE(H1:H1)'), F('=MIN(H1:I1)')]
])]);
calc(m3);
eq(val(m3,0,0,3), 3, 'SUM range skips text');
eq(val(m3,0,0,4), 2, 'COUNT range counts numbers only');
eq(val(m3,0,0,5), '#DIV/0!', 'AVERAGE of empty cells is #DIV/0!');
eq(val(m3,0,0,6), 0, 'MIN of no numbers is 0');

var m3b = model([sheet([['x'], [F('=""')], [F('=COUNTA(A1:A2)')]] )]);
calc(m3b);
eq(val(m3b,0,2,0), 2, 'COUNTA counts text and a formula empty-string result');

// IF laziness, AND/OR eagerness, comparisons
var m4 = model([sheet([[F('=IF(TRUE,1,1/0)'), F('=IF(FALSE,1)'), F('=AND(FALSE,1/0)'), F('=(1<2)+1'), F('="3"=3')]])]);
calc(m4);
eq(val(m4,0,0,0), 1, 'IF does not evaluate the untaken branch');
eq(val(m4,0,0,1), false, 'IF without else returns FALSE');
eq(val(m4,0,0,2), '#DIV/0!', 'AND is eager: the error argument propagates');
eq(val(m4,0,0,3), 2, 'a comparison coerces to 1 in arithmetic');
eq(val(m4,0,0,4), false, 'text "3" does not equal number 3');

var m4b = model([sheet([[null, F('=A1=0'), F('=A1+1')]])]);
calc(m4b);
eq(val(m4b,0,0,1), true, 'empty cell equals 0');
eq(val(m4b,0,0,2), 1, 'empty cell is 0 in arithmetic');

// errors and scalar functions
var m5 = model([sheet([[F('=1/0'), F('=SQRT(-1)'), F('=MOD(-3,2)'), F('=INT(-1.5)'), F('=ROUND(2.5,0)'), F('=ROUND(-2.5,0)'), F('=POWER(0,0)')]])]);
calc(m5);
eq(val(m5,0,0,0), '#DIV/0!', 'division by zero');
eq(val(m5,0,0,1), '#NUM!', 'sqrt of a negative');
eq(val(m5,0,0,2), 1, 'MOD sign follows the divisor');
eq(val(m5,0,0,3), -2, 'INT floors');
eq(val(m5,0,0,4), 3, 'ROUND half away from zero (up)');
eq(val(m5,0,0,5), -3, 'ROUND half away from zero (down)');
eq(val(m5,0,0,6), '#NUM!', '0^0 is #NUM!');

// unknown function and parse failure keep the formula text
var m6 = model([sheet([[F('=FOO(1)'), F('=1+')]])]);
calc(m6);
eq(val(m6,0,0,0), '#NAME?', 'an unknown function is #NAME?');
eq(at(m6,0,0,0).f, '=FOO(1)', 'and keeps its formula text');
eq(val(m6,0,0,1), '#VALUE!', 'a syntax error is #VALUE!');

// cycles
var m7 = model([sheet([[F('=B1+1'), F('=A1+1'), F('=A1+1')]])]);
var res7 = calc(m7);
eq(val(m7,0,0,0), '#CYCLE!', 'cycle member A1');
eq(val(m7,0,0,1), '#CYCLE!', 'cycle member B1');
eq(val(m7,0,0,2), '#CYCLE!', 'a dependant of a cycle only sees #CYCLE!');
ok(res7.cycles >= 2, 'the cycle count is reported');

// cross-sheet references
var m8 = model([
	sheet([[F('=Data!B1*2'), F("='My Sheet'!A1"), F('=Nope!A1')]], 'Sheet1'),
	sheet([[5, 7]], 'Data'),
	sheet([[9]], 'My Sheet')
]);
calc(m8);
eq(val(m8,0,0,0), 14, 'cross-sheet ref multiplies');
eq(val(m8,0,0,1), 9, 'quoted sheet name with a space');
eq(val(m8,0,0,2), '#REF!', 'an unknown sheet is #REF!');

// SUMIF and SUMIFS
var m9 = model([sheet([
	['apple', 10],
	['banana', 20],
	['apple', 30],
	[F('=SUMIF(A1:A3,"apple",B1:B3)'), F('=SUMIF(B1:B3,">=20")'), F('=SUMIFS(B1:B3,A1:A3,"apple",B1:B3,">=30")'), F('=SUMIF(A1:A3,"a*",B1:B3)')]
])]);
calc(m9);
eq(val(m9,0,3,0), 40, 'SUMIF text equality');
eq(val(m9,0,3,1), 50, 'SUMIF numeric comparison criteria');
eq(val(m9,0,3,2), 30, 'SUMIFS with two criteria');
eq(val(m9,0,3,3), 40, 'SUMIF wildcard text criteria');

// COUNTIF/COUNTIFS, AVERAGEIF/AVERAGEIFS and IFERROR
var m9b = model([sheet([
	['apple', 10], ['banana', 20], ['apple', 30],
	[F('=COUNTIF(A1:A3,"apple")'), F('=COUNTIF(B1:B3,">=20")'), F('=COUNTIFS(A1:A3,"apple",B1:B3,">=20")'), F('=AVERAGEIF(A1:A3,"apple",B1:B3)'), F('=AVERAGEIFS(B1:B3,A1:A3,"apple")'), F('=AVERAGEIF(A1:A3,"pear",B1:B3)'), F('=IFERROR(1/0,"safe")'), F('=IFERROR(2+2,"safe")')]
])]);
calc(m9b);
eq(val(m9b,0,3,0), 2, 'COUNTIF text criteria');
eq(val(m9b,0,3,1), 2, 'COUNTIF numeric comparison');
eq(val(m9b,0,3,2), 1, 'COUNTIFS with two criteria');
eq(val(m9b,0,3,3), 20, 'AVERAGEIF of the matching rows');
eq(val(m9b,0,3,4), 20, 'AVERAGEIFS over one criterion range');
eq(val(m9b,0,3,5), '#DIV/0!', 'AVERAGEIF with no numeric match is #DIV/0!');
eq(val(m9b,0,3,6), 'safe', 'IFERROR replaces an error');
eq(val(m9b,0,3,7), 4, 'IFERROR passes a non-error through');

// incremental recalc from a dirty cell
var m10 = model([sheet([[1, F('=A1+1'), F('=B1+1')]])]);
calc(m10);
eq(val(m10,0,0,2), 3, 'a chain calculates end to end');
m10.sheets[0].rows[0][0] = '10';
var res10 = officeFormulaRecalc(m10, { dirty: [{ sheet: 0, r: 0, c: 0 }] });
eq(val(m10,0,0,1), 11, 'the direct dependant recalculates');
eq(val(m10,0,0,2), 12, 'and so does its dependant');
ok(res10.changed >= 2, 'both changes are reported');

// cell helpers: editor text, display text, commit conversion
eq(officeFormulaIsFormula({ f: '=1+1', v: 2 }), true, 'an object with f is a formula');
eq(officeFormulaIsFormula('=1+1'), false, 'a plain string is not a formula cell');
eq(officeFormulaEditorText({ f: '=1+1', v: 2 }), '=1+1', 'the editor shows the formula');
eq(officeFormulaCellText({ f: '=1-1', v: 0 }), '0', 'display shows a cached zero');
eq(officeFormulaCellText({ v: false }), 'FALSE', 'display shows a cached FALSE');
var made = officeFormulaCellFromText('=SUM(A1:A2)', 'old');
eq(made.f, '=SUM(A1:A2)', 'typing = makes a formula cell');
eq(made.v, '', 'a new formula starts uncalculated');
eq(officeFormulaCellFromText('=1+1', { f: '=1+1', v: 2 }).v, 2, 'an unchanged formula keeps its cached value');
eq(officeFormulaCellFromText('=', 'old'), '=', 'a lone = stays literal text');
eq(officeFormulaCellFromText('', { f: '=1', v: 1 }), '', 'clearing a formula cell reverts to empty text');

// whole-column and range-in-scalar forms are errors, not crashes
var m11 = model([sheet([[F('=SUM(A:A)'), F('=ABS(A1:A2)')]])]);
calc(m11);
eq(val(m11,0,0,0), '#REF!', 'a whole-column ref is #REF! in v1');
eq(val(m11,0,0,1), '#VALUE!', 'a range in scalar context is #VALUE!');

// text functions
var m12 = model([sheet([
	['hello', F('=LEN(A1)'), F('=LEFT(A1,2)'), F('=RIGHT(A1,2)'), F('=MID(A1,2,3)'), F('=MID(A1,10,2)'), F('=UPPER("aBc")'), F('=LOWER("AbC")')]
])]);
calc(m12);
eq(val(m12,0,0,1), 5, 'LEN counts characters');
eq(val(m12,0,0,2), 'he', 'LEFT takes from the front');
eq(val(m12,0,0,3), 'lo', 'RIGHT takes from the end');
eq(val(m12,0,0,4), 'ell', 'MID slices by position');
eq(val(m12,0,0,5), '', 'MID past the end is empty');
eq(val(m12,0,0,6), 'ABC', 'UPPER converts case');
eq(val(m12,0,0,7), 'abc', 'LOWER converts case');

var m13 = model([sheet([
	[F('=CONCAT("a",1,TRUE)'), 'x', 'y', F('=CONCATENATE(B1:C1)'), F('=TRIM("  a  b  ")'), F('=LEN(123)'), F('=LEFT("abc",-0.5)'), F('=LEFT("abc",-1)')]
])]);
calc(m13);
eq(val(m13,0,0,0), 'a1TRUE', 'CONCAT joins scalars as text');
eq(val(m13,0,0,3), 'xy', 'CONCATENATE over a range matches CONCAT in this engine');
eq(val(m13,0,0,4), 'a b', 'TRIM collapses spaces and edges');
eq(val(m13,0,0,5), 3, 'LEN of a number is its digit count');
eq(val(m13,0,0,6), '', 'LEFT with -0.5 truncates to zero characters');
eq(val(m13,0,0,7), '#VALUE!', 'LEFT with a negative count is #VALUE!');

// dates and serials (civil arithmetic, injected clock)
eq(officeFormulaSerialFromCivil(2020, 1, 1, false), 43831, 'serial for 2020-01-01');
eq(officeFormulaSerialFromCivil(1900, 2, 29, false), 60, 'serial 60 is the fictitious 1900-02-29');
eq(officeFormulaSerialFromCivil(1904, 1, 1, true), 0, '1904 system starts at serial 0');
var civ60 = officeFormulaCivilFromSerial(60, false);
eq(civ60.y + '-' + civ60.m + '-' + civ60.d, '1900-2-29', 'serial 60 converts back to the fictitious day');
var civNow = officeFormulaCivilFromSerial(43831, false);
eq(civNow.y + '-' + civNow.m + '-' + civNow.d, '2020-1-1', 'serial 43831 converts back');

var m14 = model([sheet([
	[F('=DATE(2020,1,1)'), F('=DATE(1900,2,29)'), F('=DATE(2020,13,1)'), F('=DATE(2020,1,32)'), F('=DATE(2020,1,0)'), F('=TODAY()'), F('=NOW()')]
])]);
officeFormulaRecalc(m14, { full: true, today: { y: 2024, m: 2, d: 29 }, nowFrac: 0.5 });
eq(val(m14,0,0,0), 43831, 'DATE(2020,1,1)');
eq(val(m14,0,0,1), 60, 'DATE(1900,2,29) keeps the leap bug');
eq(val(m14,0,0,2), 44197, 'DATE month 13 rolls into the next year');
eq(val(m14,0,0,3), 43862, 'DATE day 32 rolls into February');
eq(val(m14,0,0,4), 43830, 'DATE day 0 is the previous month end');
eq(val(m14,0,0,5), 45351, 'TODAY uses the injected civil date');
approx(val(m14,0,0,6), 45351.5, 'NOW is today plus the injected fraction');

var m14b = { schema: 2, date1904: true, sheets: [sheet([[F('=DATE(1904,1,1)')]])] };
calc(m14b);
eq(val(m14b,0,0,0), 0, 'DATE in a 1904 workbook starts at 0');

// number formats
eq(officeFormulaFormatValue(1234.5, '#,##0.00', false), '1,234.50', 'grouping with two decimals');
eq(officeFormulaFormatValue(1234.567, '#,##0', false), '1,235', 'rounding half away at the last digit');
eq(officeFormulaFormatValue(0.1234, '0.0%', false), '12.3%', 'percent scales by a hundred');
eq(officeFormulaFormatValue(-42, '$#,##0.00', false), '-$42.00', 'a negative currency leads with the minus');
eq(officeFormulaFormatValue(43831, 'yyyy-mm-dd', false), '2020-01-01', 'a date pattern formats a serial');
eq(officeFormulaFormatValue(43831.5, 'yyyy-mm-dd hh:mm', false), '2020-01-01 12:00', 'a datetime pattern splits the fraction');
eq(officeFormulaFormatValue(0.75, 'hh:mm', false), '18:00', 'a time pattern formats the fraction');
eq(officeFormulaFormatValue(12345, '0.00E+00', false), '1.23E+04', 'scientific notation');
eq(officeFormulaFormatValue(60, 'yyyy-mm-dd', false), '1900-02-29', 'serial 60 displays the fictitious leap day');
eq(officeFormulaFormatValue('abc', '@', false), 'abc', '@ substitutes text');
eq(officeFormulaFormatValue('abc', '#,##0', false), 'abc', 'text under a numeric pattern stays raw');
eq(officeFormulaFormatValue(5, '#,##0;(#,##0)', false), '5', 'an unsupported multi-section pattern falls back to General');
eq(officeFormulaCellText({ v: 43831, fmt: 'yyyy-mm-dd' }, false), '2020-01-01', 'a formatted plain cell displays by its pattern');
eq(officeFormulaCellText({ v: 0, f: '=1-1', fmt: '#,##0.00' }, false), '0.00', 'a formatted formula zero keeps its decimals');
var fmtKept = officeFormulaCellFromText('=SUM(A1:A2)', { f: '=SUM(A1:A3)', v: 9, fmt: '#,##0' });
eq(fmtKept.fmt, '#,##0', 'committing a new formula keeps the cell format');
eq(fmtKept.v, '', 'a new formula text starts uncalculated even with a format');
var fmtPlain = officeFormulaCellFromText('typed', { v: 'old', fmt: '@' });
eq(fmtPlain.fmt, '@', 'editing a formatted plain cell keeps its format');
eq(fmtPlain.v, 'typed', 'and takes the new text as its value');

// styles ride along when a cell is edited
var styledFormula = officeFormulaCellFromText('=1+1', { f: '=1+1', v: 2, style: { i: true } });
eq(styledFormula.style && styledFormula.style.i, true, 'an unchanged formula keeps its style');
eq(styledFormula.v, 2, 'and its cached value');
var styledPlain = officeFormulaCellFromText('new text', { v: 'old', style: { b: true, fill: '#FF0000' } });
eq(styledPlain.style && styledPlain.style.b, true, 'editing a styled plain cell keeps its style');
eq(styledPlain.v, 'new text', 'and takes the new text');
var styledCleared = officeFormulaCellFromText('', { v: 'x', style: { fill: '#FF0000' } });
ok(styledCleared && typeof styledCleared === 'object' && styledCleared.v === '' && styledCleared.style.fill === '#FF0000',
	'clearing a styled cell keeps the style object (fill-only cells survive trim)');
eq(officeFormulaCellFromText('', { v: 'x', fmt: '@' }), '', 'clearing a format-only cell still returns empty text');

// lookups: VLOOKUP exact, approximate, and bounds
var m15 = model([sheet([
	['apple', 10], ['banana', 20], ['cherry', 30],
	[F('=VLOOKUP("BANANA",A1:B3,2,FALSE)'), F('=VLOOKUP("b*",A1:B3,2,FALSE)'), F('=VLOOKUP("fig",A1:B3,2,FALSE)'), F('=VLOOKUP(1,A1:B3,3,FALSE)'), F('=VLOOKUP(1,A1:B3,0,FALSE)')]
])]);
calc(m15);
eq(val(m15,0,3,0), 20, 'VLOOKUP exact text is case-insensitive');
eq(val(m15,0,3,1), 20, 'VLOOKUP exact text supports wildcards');
eq(val(m15,0,3,2), '#N/A', 'VLOOKUP exact not found is #N/A');
eq(val(m15,0,3,3), '#REF!', 'VLOOKUP column past the table is #REF!');
eq(val(m15,0,3,4), '#VALUE!', 'VLOOKUP column zero is #VALUE!');

var m16 = model([sheet([
	[10, 'a'], [20, 'b'], [30, 'c'],
	[F('=VLOOKUP(25,A1:B3,2,TRUE)'), F('=VLOOKUP(5,A1:B3,2,TRUE)'), F('=VLOOKUP("20",A1:B3,2,FALSE)')]
])]);
calc(m16);
eq(val(m16,0,3,0), 'b', 'VLOOKUP approximate takes the last value at or below');
eq(val(m16,0,3,1), '#N/A', 'VLOOKUP approximate below the first value is #N/A');
eq(val(m16,0,3,2), '#N/A', 'a text lookup does not match a numeric key exactly');

// INDEX in its vector, slice and scalar forms
var m17 = model([sheet([
	[1, 10], [2, 20], [3, 30],
	[F('=INDEX(A1:B3,2,2)'), F('=INDEX(B1:B3,3)'), F('=SUM(INDEX(A1:B3,0,2))'), F('=INDEX(A1:B3,9,1)'), F('=INDEX(A4:B4,1,2)')]
])]);
calc(m17);
eq(val(m17,0,3,0), 20, 'INDEX picks a cell by row and column');
eq(val(m17,0,3,1), 30, 'INDEX on a single column indexes rows');
eq(val(m17,0,3,2), 60, 'SUM over an INDEX column slice sums the column');
eq(val(m17,0,3,3), '#REF!', 'INDEX out of range is #REF!');

// MATCH exact and approximate
var m18 = model([sheet([
	['apple'], ['banana'], ['cherry'],
	[F('=MATCH("BANANA",A1:A3,0)'), F('=MATCH("fig",A1:A3,0)'), F('=MATCH("banana",A1:B3,0)')]
])]);
calc(m18);
eq(val(m18,0,3,0), 2, 'MATCH exact returns the 1-based position');
eq(val(m18,0,3,1), '#N/A', 'MATCH exact not found is #N/A');
eq(val(m18,0,3,2), '#VALUE!', 'MATCH on a two-dimensional range is #VALUE!');

var m18b = model([sheet([
	[10], [20], [30], [F('=MATCH(25,A1:A3,1)'), F('=MATCH(25,A1:A3,-1)')]
])]);
calc(m18b);
eq(val(m18b,0,3,0), 2, 'MATCH approximate ascending takes the last at or below');
eq(val(m18b,0,3,1), 3, 'MATCH descending takes the last at or above in scan order');

// variables as formula operands
var m19 = model([sheet([
	[1, F('=$self->total*1.05'), F('=SUM($programming->duration,A1)'), F('=$nope->missing'), F('="Hi $self->name"'), F('="Hi "&$self->name')]
])]);
officeFormulaRecalc(m19, { full: true, variables: { '$self->total': '100', '$programming->duration': '2.5', '$self->name': 'Ada' } });
eq(val(m19,0,0,1), 105, 'a variable operand coerces like numeric text');
eq(val(m19,0,0,2), 3.5, 'a variable can be a SUM direct argument');
eq(val(m19,0,0,3), '#NAME?', 'an unknown variable is #NAME?');
eq(val(m19,0,0,4), 'Hi $self->name', 'a variable inside a string literal stays literal');
eq(val(m19,0,0,5), 'Hi Ada', 'a variable concatenated resolves');

var m19b = model([sheet([
	[7, F('=$A$1'), F('=${self}->total'), F('=self->total'), F('=$x->e+1'), F('=$self->total;+1')]
])]);
officeFormulaRecalc(m19b, { full: true, variables: { '$self->total': '100', '$x->e': '' } });
eq(val(m19b,0,0,1), 7, 'an absolute ref still parses as a cell ref');
eq(val(m19b,0,0,2), '100', 'a braced variable app parses (text typed, like a text cell ref)');
eq(val(m19b,0,0,3), '100', 'a bare variable app parses');
eq(val(m19b,0,0,4), 1, 'a known empty variable is empty, so plus one is one');
eq(val(m19b,0,0,5), 101, 'a semicolon terminator is consumed inside a formula');

process.exit(fail ? 1 : 0);
JS
close $fh;

my $out = `$node $harness "$root/public/js/manager/office/07_formula.js" 2>&1`;
my $code = $? >> 8;
print $out;
is($code, 0, 'the formula engine plays out in a bare context');

done_testing();

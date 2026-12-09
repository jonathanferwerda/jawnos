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

process.exit(fail ? 1 : 0);
JS
close $fh;

my $out = `$node $harness "$root/public/js/manager/office/07_formula.js" 2>&1`;
my $code = $? >> 8;
print $out;
is($code, 0, 'the formula engine plays out in a bare context');

done_testing();

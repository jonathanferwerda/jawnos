# tests-for: public/js/manager/office/10_slides.js public/js/manager/office.js public/js/manager/office/04_sheet.js public/js/manager/office/05_events.js public/js/manager/office/08_writer.js templates/apps/office_app.html.ep perl/help/topics_apps.pl
# covers:    Office Presentation first slice and the ribbon/New start: the
#            pure deck model helpers (blank deck, add/delete/move slides,
#            shape text, Marker image insertion by reference, sanitize caps),
#            the blank-page reuse test, and the Marker feed routes the picker
#            reads. The deck editor runs in a bare node vm context (no DOM);
#            DOM rendering is pinned by string checks, as in t/office-writer.t.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Test::More;

my $root = "$FindBin::Bin/..";

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is needed to run the slides module' unless $node && -x $node;

my $slides_js = read_file("$root/public/js/manager/office/10_slides.js");
like( $slides_js, qr/function officeSlidesBlankModel\(/, 'a blank deck is built in one place' );
like( $slides_js, qr/function officeSlidesAddMarkerImage\(/, 'Marker images insert through one helper' );
like( $slides_js, qr{/manager/marker/gallery}, 'the picker feeds from saved Marker drawings' );
like( $slides_js, qr{/manager/marker/session/list}, 'and from saved Marker sessions' );
like( $slides_js, qr/function officeSlidesSave\(/, 'decks save through the document route' );
like( $slides_js, qr/function officeSlidesReorderedSlides/, 'an arbitrary pure slide reorder helper is defined' );
like( $slides_js, qr/Move up/, 'the Slide menu exposes Move up' );
like( $slides_js, qr/Move down/, 'the Slide menu exposes Move down' );
like( $slides_js, qr/office_slides_present/, 'the deck has a Present mode' );
unlike( $slides_js, qr/\beval\s*\(|new Function/, 'the slides module never evaluates code' );

my $office_js = read_file("$root/public/js/manager/office.js");
like( $office_js, qr/10_slides\.js/, 'the slides part is in the bundle split' );
like( $office_js, qr/function officeNewBlank\(/, 'New makes a blank document in one place' );
like( $office_js, qr/function officeOpenStartFor\(/, 'a plain open lands on a blank page' );
like( $office_js, qr/function officeModelIsBlank\(/, 'an untouched blank is recognised for reuse' );

my $template = read_file("$root/templates/apps/office_app.html.ep");
like( $template, qr/id="office_ribbon"|class="office_ribbon"/, 'the ribbon along the top is in the window' );
like( $template, qr/id="office_new"/, 'the ribbon carries the New button' );
like( $template, qr/data-start-surface=/, 'the window carries the surface to start on' );

like( read_file("$root/public/js/manager/office/04_sheet.js"), qr/function officeSheetBlankModel\(/,
	'a blank spreadsheet model exists' );
like( read_file("$root/public/js/manager/office/08_writer.js"), qr/function officeWriterBlankModel\(/,
	'a blank Writer page model exists' );

my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $fh <<'JS';
var fs = require('fs'), vm = require('vm'), paths = process.argv.slice(2);
var src = paths.map(function (p) { return fs.readFileSync(p, 'utf8'); }).join('\n');
var chain = { on: function () { return chain; }, attr: function () { return chain; },
	length: 0, val: function () { return ''; }, empty: function () { return chain; },
	append: function () { return chain; }, text: function () { return chain; } };
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date,
	setTimeout: function () { return 0; }, clearTimeout: function () {},
	setInterval: function () { return 0; }, clearInterval: function () {},
	$: function () { return chain; },
	window: {}, document: {}, navigator: { userAgent: 'test' },
	Blob: function () { return { size: 0 }; } };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var blank = ctx.officeSlidesBlankModel;
var addSlide = ctx.officeSlidesAddSlide;
var deleteSlide = ctx.officeSlidesDeleteSlide;
var moveSlide = ctx.officeSlidesMoveSlide;
var reorderSlides = ctx.officeSlidesReorderedSlides;
var reorderSlide = ctx.officeSlidesReorderSlide;
var setText = ctx.officeSlidesSetShapeText;
var slideTitle = ctx.officeSlidesSlideTitle;
var addMarker = ctx.officeSlidesAddMarkerImage;
var sanitize = ctx.officeSlidesSanitize;
var ensureLayout = ctx.officeSlidesEnsureLayoutShapes;
var modelIsBlank = ctx.officeModelIsBlank;
var addTable = ctx.officeSlidesAddTable;
var deleteShape = ctx.officeSlidesDeleteShape;
var chartMax = ctx.officeSlidesChartMax;
var contentBands = ctx.officeSlidesContentBands;
var clampPos = ctx.officeSlidesClampPos;
var shapeBox = ctx.officeSlidesShapeBox;
var setShapePos = ctx.officeSlidesSetShapePos;
var addChart = ctx.officeSlidesAddChart;
var chartAddCategory = ctx.officeSlidesChartAddCategory;
var chartAddSeries = ctx.officeSlidesChartAddSeries;
var chartDeleteCategory = ctx.officeSlidesChartDeleteCategory;
var chartDeleteSeries = ctx.officeSlidesChartDeleteSeries;
var chartSetValue = ctx.officeSlidesChartSetValue;
var varResolve = ctx.officeVarResolveText;
var varCanonical = ctx.officeVarCanonical;
var chartSetXValue = ctx.officeSlidesChartSetXValue;
var duplicateSlide = ctx.officeSlidesDuplicateSlide;
var moveShape = ctx.officeSlidesMoveShape;
var findShapeDeep = ctx.officeSlidesFindShapeDeep;

var fail = 0;
function ok(cond, label) { console.log((cond ? 'ok   ' : 'FAIL ') + label); if (!cond) fail++; }
function eq(a, b, label) { ok(a === b, label + ' (' + JSON.stringify(a) + ' === ' + JSON.stringify(b) + ')'); }
function allIds(model) {
	var ids = [];
	model.slides.forEach(function (slide) {
		ids.push(slide.id);
		slide.shapes.forEach(function (shape) { ids.push(shape.id); });
	});
	return ids;
}
function unique(list) { return new Set(list).size === list.length; }

// the blank deck
var m = blank();
eq(m.schema, 1, 'blank deck schema');
eq(m.slides.length, 1, 'blank deck has one slide');
eq(m.slides[0].layout, 'title-body', 'blank slide layout');
eq(m.slides[0].shapes.length, 2, 'blank slide has title and text shapes');
eq(m.slides[0].shapes[0].type, 'title', 'first shape is the title');
eq(m.slides[0].shapes[1].type, 'text', 'second shape is the text');
ok(unique(allIds(m)), 'blank deck ids are unique');
eq(modelIsBlank('slides', m), true, 'a fresh deck counts as blank for reuse');

// add, move, delete
eq(addSlide(m), 1, 'add slide returns its index');
eq(m.slides.length, 2, 'the deck grew');
ok(unique(allIds(m)), 'ids stay unique after adding a slide');
eq(modelIsBlank('slides', m), false, 'a two-slide deck is not the reusable blank');
eq(deleteSlide(m, 1), true, 'delete removes the second slide');
eq(m.slides.length, 1, 'back to one slide');
eq(deleteSlide(m, 0), false, 'the last slide cannot be deleted');
eq(deleteSlide(m, 9), false, 'an out-of-range delete is refused');
addSlide(m); addSlide(m);
setText(m, 0, m.slides[0].shapes[0].id, 'First');
setText(m, 1, m.slides[1].shapes[0].id, 'Second');
eq(slideTitle(m.slides[0]), 'First', 'the rail title reads the title shape');
eq(moveSlide(m, 0, 1), 1, 'move down swaps');
eq(slideTitle(m.slides[0]), 'Second', 'the swap landed');
eq(moveSlide(m, 0, -1), -1, 'moving past the top is refused');
eq(moveSlide(m, 2, 1), -1, 'moving past the bottom is refused');
var pureSlides = [{ id: 'a' }, { id: 'b' }, { id: 'c' }];
eq(reorderSlides(pureSlides, 0, 2).map(function(s) { return s.id; }).join(','), 'b,c,a', 'arbitrary reorder moves the first slide to the target index');
eq(pureSlides.map(function(s) { return s.id; }).join(','), 'a,b,c', 'the pure reorder helper does not mutate its input');
eq(reorderSlides(pureSlides, 9, 1).map(function(s) { return s.id; }).join(','), 'a,b,c', 'an invalid source returns an unchanged copy');
eq(reorderSlides(pureSlides, 0, 9).map(function(s) { return s.id; }).join(','), 'a,b,c', 'an invalid target returns an unchanged copy');
var rm = blank();
addSlide(rm); addSlide(rm);
setText(rm, 0, rm.slides[0].shapes[0].id, 'A');
setText(rm, 1, rm.slides[1].shapes[0].id, 'B');
setText(rm, 2, rm.slides[2].shapes[0].id, 'C');
eq(reorderSlide(rm, 0, 2), 2, 'model reorder returns the destination index');
eq(rm.slides.map(function(s) { return slideTitle(s); }).join(','), 'B,C,A', 'the model slide order changed');
eq(reorderSlide(rm, 9, 0), -1, 'model reorder refuses an invalid source');

// shape text
var titleShape = m.slides[0].shapes[0];
eq(setText(m, 0, titleShape.id, 'Hello deck'), true, 'title text sets');
eq(titleShape.text, 'Hello deck', 'and reads back');
eq(setText(m, 0, 'no-such-shape', 'x'), false, 'an unknown shape is refused');

// Marker images insert by reference
var gallery = { app: 'marker', app_uuid: 'appt1', file_uuid: 'file1', timestamp: '123',
	image: '/file_open?file=%2Ftmp%2Fsketch.png&app=marker&timestamp=123', label: 'Marker drawing 123' };
var inserted = addMarker(m, 0, gallery);
ok(inserted && inserted.type === 'image', 'a gallery drawing inserts as an image shape');
eq(inserted.marker.file_uuid, 'file1', 'the shape names the gallery file');
eq(inserted.marker.app_uuid, 'appt1', 'and the appointment that holds it');
eq(inserted.marker.image, gallery.image, 'and carries its picture URL');
eq(Object.keys(inserted.marker).sort().join(','), 'app,app_uuid,file_uuid,image,timestamp', 'no picker extras leak into the model');
eq(setText(m, 0, inserted.id, 'nope'), false, 'an image shape takes no text');
eq(modelIsBlank('slides', m), false, 'a deck with a Marker image is not blank');
var sessionShape = addMarker(m, 0, { session_uuid: 'sess1', image: 'data:image/png;base64,iVBORw0KGgo=', alt: 'My session' });
ok(sessionShape && sessionShape.marker.session_uuid === 'sess1', 'a Marker session inserts by session uuid');
eq(sessionShape.alt, 'My session', 'the session name rides as alt text');
eq(addMarker(m, 0, { file_uuid: 'f', image: 'https://example.test/x.png' }), null, 'an off-house picture URL is refused');
eq(addMarker(m, 0, { image: '/file_open?file=%2Ftmp%2Fx.png' }), null, 'a marker naming no drawing is refused');
eq(addMarker(m, 99, gallery), null, 'an out-of-range slide is refused');

// sanitize repairs and caps
var repaired = sanitize({});
eq(repaired.slides.length, 1, 'sanitize gives an empty model one slide');
eq(repaired.slides[0].layout, 'title-body', 'with the default layout');
eq(sanitize(null).slides.length, 1, 'sanitize(null) is a blank deck');
var messy = sanitize({ schema: 1, slides: [ { layout: 'banana', notes: 42,
	shapes: [ { type: 'video', text: 'hi' }, { type: 'image' }, { type: 'text', text: 'x'.repeat(10001) } ] } ] });
eq(messy.slides[0].layout, 'title-body', 'an unknown layout falls back');
eq(messy.slides[0].notes, '', 'non-text notes clear');
eq(messy.slides[0].shapes.length, 2, 'a sourceless image shape is dropped');
eq(messy.slides[0].shapes[0].type, 'text', 'an unknown shape type becomes text');
eq(messy.slides[0].shapes[1].text.length, 10000, 'over-long text is capped at the save limit');
var both = sanitize({ slides: [ { shapes: [ { type: 'image', alt: 'a', src: 'data:image/png;base64,AA==',
	marker: { file_uuid: 'f1', image: '/file_open?file=x' } } ] } ] });
var keptShape = both.slides[0].shapes[0];
ok(keptShape.marker && !keptShape.src && !keptShape.asset, 'exactly one image source survives sanitize');
var laid = { id: 's9', layout: 'title-body', notes: '', shapes: [] };
ensureLayout({ slides: [laid] }, laid);
eq(laid.shapes.map(function (s) { return s.type; }).join(','), 'title,text', 'a layout regains its title and text shapes');

// blank reuse across kinds
eq(modelIsBlank('sheet', { schema: 1, sheets: [ { name: 'Sheet 1', rows: [ [''] ] } ] }), true, 'a fresh sheet counts as blank');
eq(modelIsBlank('sheet', { schema: 1, sheets: [ { name: 'S', rows: [ ['x'] ] } ] }), false, 'a typed sheet does not');
eq(modelIsBlank('writer', { blocks: [ { type: 'p', runs: [] } ] }), true, 'a fresh page counts as blank');
eq(modelIsBlank('writer', { blocks: [ { type: 'p', runs: [ { t: 'hi' } ] } ] }), false, 'a typed page does not');
eq(modelIsBlank('slides', { slides: [] }), false, 'a slideless model is not a reusable blank');

// tables, charts, bands
var tm = blank();
var tblShape = addTable(tm, 0);
ok(tblShape && tblShape.type === 'table' && tblShape.rows.length === 2 && tblShape.rows[0].length === 2, 'Add table makes a 2x2 table shape');
eq(addTable(tm, 99), null, 'Add table on a missing slide is refused');
eq(deleteShape(tm, 0, tblShape.id), true, 'Delete shape removes it');
eq(deleteShape(tm, 0, tblShape.id), false, 'deleting twice does nothing');
eq(chartMax({ series: [ { values: [3, -7, 2] } ] }), 7, 'chart scale is the largest absolute value');
eq(chartMax({ series: [] }), 1, 'an empty chart scales to 1');
var bandModel = { slides: [ { id: 's1', shapes: [
	{ id: 'x1', type: 'title', text: 'T' },
	{ id: 'x2', type: 'image', src: 'data:image/png;base64,AA==' },
	{ id: 'x3', type: 'table', rows: [] },
	{ id: 'x4', type: 'chart', chart: 'bar', categories: [], series: [] } ] } ] };
var bands = contentBands(bandModel.slides[0]);
ok(bands.x2 && bands.x3 && bands.x4, 'every content shape gets a band');
ok(bands.x2.y < bands.x3.y && bands.x3.y < bands.x4.y, 'bands stack in shape order without overlap');
ok(Math.abs((bands.x4.y + bands.x4.h) - 0.92) < 1e-9, 'bands end at the content area foot');
var dirtyTable = sanitize({ slides: [ { shapes: [ { type: 'table', rows: [ [ { text: 'a', colour: 'red' }, { text: 'b' } ] ] },
	{ type: 'chart', chart: 'doughnut', categories: [ 'A' ], series: [ { name: 'S', values: [ 'lots', 2 ] } ] } ] } ] });
var keptShapes = dirtyTable.slides[0].shapes;
eq(keptShapes[0].rows[0][0].text, 'a', 'sanitize keeps table cell text');
ok(!('colour' in keptShapes[0].rows[0][0]), 'and drops unknown cell keys');
eq(keptShapes[1].chart, 'bar', 'an unknown chart kind falls back to bar');
eq(keptShapes[1].series[0].values[0], 0, 'a non-numeric chart value becomes 0 in the editor');

// free positioning
eq(clampPos(null), null, 'clamp refuses a missing pos');
eq(clampPos({ x: 'a', y: 0, w: 1, h: 1 }), null, 'clamp refuses non-numeric fractions');
var clamped = clampPos({ x: 0.95, y: -0.5, w: 0.5, h: 0.02 });
eq(clamped.x, 0.5, 'clamp pulls x back inside the slide');
eq(clamped.y, 0, 'clamp floors y at the top');
eq(clamped.h, 0.04, 'clamp keeps a minimum height');
var pm = blank();
var pTitle = pm.slides[0].shapes[0];
var pBox = shapeBox(pm.slides[0], pTitle);
eq(pBox.y, 0.08, 'a title shape rides its default box without pos');
var savedPos = setShapePos(pm, 0, pTitle.id, { x: 0.2, y: 0.3, w: 0.5, h: 0.2 });
eq(savedPos.x, 0.2, 'SetShapePos stores the box');
eq(shapeBox(pm.slides[0], pTitle).y, 0.3, 'ShapeBox prefers the explicit pos');
eq(setShapePos(pm, 0, 'no-such-shape', { x: 0, y: 0, w: 1, h: 1 }), null, 'SetShapePos refuses an unknown shape');
var posBands = contentBands({ shapes: [
	{ id: 'a', type: 'image', pos: { x: 0, y: 0, w: 0.5, h: 0.5 } },
	{ id: 'b', type: 'table', rows: [] } ] });
ok(!posBands.a && posBands.b && posBands.b.y === 0.28, 'positioned shapes take no band space');

// chart-data editing helpers
var cm = blank();
var cht = addChart(cm, 0);
ok(cht && cht.type === 'chart' && cht.chart === 'bar', 'Add chart makes a bar chart shape');
eq(cht.categories.join(','), 'Category 1,Category 2', 'with two starter categories');
eq(chartAddCategory(cm, 0, cht.id), true, 'add category works');
eq(cht.categories.length, 3, 'the category landed');
eq(cht.series[0].values.length, 3, 'and every series grew a zero');
eq(chartAddSeries(cm, 0, cht.id), true, 'add series works');
eq(cht.series[1].values.join(','), '0,0,0', 'the new series starts at zero per category');
eq(chartSetValue(cm, 0, cht.id, 1, 2, '25'), true, 'set value parses numeric text');
eq(cht.series[1].values[2], 25, 'and stores the number');
eq(chartSetValue(cm, 0, cht.id, 1, 2, 'lots'), true, 'set value accepts the edit');
eq(cht.series[1].values[2], 0, 'but stores 0 for non-numeric text');
eq(chartSetValue(cm, 0, cht.id, 9, 0, 1), false, 'an out-of-range series is refused');
eq(chartDeleteCategory(cm, 0, cht.id, 2), true, 'delete category works');
eq(cht.series[0].values.length, 2, 'values shrink with it');
eq(chartDeleteSeries(cm, 0, cht.id, 1), true, 'delete series works');
eq(chartDeleteSeries(cm, 0, cht.id, 0), false, 'the last series cannot be deleted');
eq(chartDeleteCategory(cm, 0, cht.id, 0), true, 'delete down to one category');
eq(chartDeleteCategory(cm, 0, cht.id, 0), false, 'the last category cannot be deleted');
var posSan = sanitize({ slides: [ { shapes: [ { type: 'text', text: 'hi', pos: { x: 2, y: 0, w: 0.5, h: 0.5 } },
	{ type: 'text', text: 'bye', pos: { x: 'a', y: 0, w: 1, h: 1 } } ] } ] });
eq(posSan.slides[0].shapes[0].pos.x, 0.5, 'sanitize clamps an out-of-range pos');
ok(!posSan.slides[0].shapes[1].pos, 'and drops a non-numeric pos');

// variables display resolution (Writer/Presentation share these helpers)
eq(varCanonical('$Cigarette', 'duration'), '$cigarette->duration', 'canonical app is unformatted like the server');
eq(varCanonical('${Self}', 'name'), '$self->name', 'braced self canonicalises');
var varTokens = { '$cigarette->duration': '5 minutes', '$self->name': 'Ada' };
eq(varResolve('Lasts $cigarette->duration; today', varTokens), 'Lasts 5 minutes today', 'a token resolves in prose');
eq(varResolve('Dear ${Self}->name;', varTokens), 'Dear Ada', 'braced mixed-case tokens resolve too');
eq(varResolve('Costs $unknown->thing;', varTokens), 'Costs $unknown->thing;', 'an unknown token stays verbatim');
eq(varResolve('plain text', varTokens), 'plain text', 'text without tokens is untouched');

// scatter x values, duplicate slide, shape reorder, group sanitize
var sm = blank();
var sc = addChart(sm, 0);
sc.chart = 'scatter';
eq(chartSetXValue(sm, 0, sc.id, 0, 1, '7.5'), true, 'set x value works');
eq(sc.series[0].xvalues[1], 7.5, 'and stores the number');
eq(sc.series[0].xvalues[0], 1, 'untouched x slots default to their index');
eq(chartAddCategory(sm, 0, sc.id), true, 'add category on scatter works');
eq(sc.series[0].xvalues.length, 3, 'and grows x values with it');
var dupIndex = duplicateSlide(sm, 0);
eq(dupIndex, 1, 'duplicate slide returns the new index');
ok(sm.slides[1].id !== sm.slides[0].id, 'the copy has a fresh slide id');
var firstIds = {};
sm.slides[0].shapes.forEach(function(s) { firstIds[s.id] = true; });
ok(sm.slides[1].shapes.every(function(s) { return !firstIds[s.id]; }), 'copied shapes get fresh ids');
eq(moveShape(sm, 0, sm.slides[0].shapes[0].id, true), true, 'move shape to front works');
eq(sm.slides[0].shapes[sm.slides[0].shapes.length - 1].type, 'title', 'the moved shape is last (on top)');
var grpSan = sanitize({ slides: [ { shapes: [ { type: 'group', children: [
	{ type: 'chart', chart: 'doughnut', categories: [ 'A' ], series: [ { name: 'S', values: [ 'lots', 3 ] } ] },
	{ type: 'text', text: 'kid' } ] } ] } ] });
var grp = grpSan.slides[0].shapes[0];
eq(grp.type, 'group', 'a group survives sanitize');
eq(grp.children[0].chart, 'bar', 'group children are cleaned like top-level shapes');
eq(grp.children[0].series[0].values[0], 0, 'including chart value repair');
eq(grp.children[1].text, 'kid', 'and plain text children');

// grouped children move and delete individually (pos is group-relative)
var gm = { schema: 1, slides: [ { id: 's1', layout: 'title-body', shapes: [
	{ id: 'g1', type: 'group', children: [
		{ id: 'k1', type: 'text', text: 'kid' },
		{ id: 'k2', type: 'chart', chart: 'bar', title: '', categories: [ 'A' ], series: [ { name: 'S', values: [ 3 ] } ] } ] } ] } ] };
var kid = findShapeDeep(gm.slides[0], 'k2');
ok(kid && kid.type === 'chart', 'deep find reaches a grouped chart');
var kidPos = setShapePos(gm, 0, 'k1', { x: 0.3, y: 0.4, w: 0.5, h: 0.3 });
eq(kidPos.x, 0.3, 'a grouped child takes its own pos');
eq(findShapeDeep(gm.slides[0], 'k1').pos.y, 0.4, 'and it sticks on the child');
eq(chartSetValue(gm, 0, 'k2', 0, 0, 9), true, 'a grouped chart value edits through the deep find');
eq(findShapeDeep(gm.slides[0], 'k2').series[0].values[0], 9, 'and lands in the model');
eq(deleteShape(gm, 0, 'k1'), true, 'a grouped child deletes individually');
eq(findShapeDeep(gm.slides[0], 'k1'), null, 'and is gone');
eq(gm.slides[0].shapes[0].children.length, 1, 'while its sibling stays');

console.log(fail ? ('FAILURES ' + fail) : 'ALL OK');
process.exit(fail ? 1 : 0);
JS
close $fh;

my $out = `$node $harness "$root/public/js/manager/office/10_slides.js" "$root/public/js/manager/office.js" 2>&1`;
my $code = $? >> 8;
my @lines = grep { length $_ } split /\n/, $out;
for my $line (@lines) {
	if ($line =~ /^ok\s+(.*)$/) {
		ok(1, $1);
	}
	elsif ($line =~ /^FAIL\s+(.*)$/) {
		ok(0, $line);
	}
	elsif ($line =~ /^ALL OK$/) {
		pass('the slides model harness passes');
	}
}
is($code, 0, 'the slides node harness exits cleanly') or diag($out);

done_testing();

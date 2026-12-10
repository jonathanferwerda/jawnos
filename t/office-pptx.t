# tests-for: public/js/manager/office/11_pptx.js public/js/manager/office/09_docx.js public/js/manager/office/10_slides.js public/js/manager/office.js lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl
# covers:    Office Presentation Phase 4 import/export: a hand-built .pptx
#            fixture (slides in sldIdLst order, title/body text, an embedded
#            PNG, a table, a chart, speaker notes) parses to the house deck
#            model with an import report; a macro package is refused; and a
#            deck builds back to .pptx bytes that reparse to the same slides.
#            Fixture bytes are built in Perl with the same python zipfile
#            writer t/office-writer.t uses; the harness loads the vendored
#            JSZip plus 09_docx.js (shared helpers) and 11_pptx.js in a bare
#            node vm context (no DOM). Opening the export in real
#            PowerPoint/LibreOffice remains a manual check (none here).

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempfile);
use Test::More;
use IO::Compress::Zip qw(zip $ZipError);
use JSON::PP ();
use MIME::Base64 ();

my $root = "$FindBin::Bin/..";

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is needed to run the pptx module' unless $node && -x $node;

my $pptx_js = read_file("$root/public/js/manager/office/11_pptx.js");
like( $pptx_js, qr/function officePptxParse\(/, 'the importer entry exists' );
like( $pptx_js, qr/function officePptxBuildBytes\(/, 'the exporter entry exists' );
unlike( $pptx_js, qr/\beval\s*\(|new Function/, 'the pptx module never evaluates code' );
like( read_file("$root/public/js/manager/office/10_slides.js"), qr/officePptxParse/,
	'the slides preview imports through the pptx parser' );
like( read_file("$root/public/js/manager/office.js"), qr/11_pptx\.js/,
	'the pptx part is in the bundle split after the docx helpers' );

my $tiny_png_b64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
my $tiny_png = MIME::Base64::decode_base64($tiny_png_b64);
my $decl = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
my $P = 'http://schemas.openxmlformats.org/presentationml/2006/main';
my $A = 'http://schemas.openxmlformats.org/drawingml/2006/main';
my $R = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
my $REL = 'http://schemas.openxmlformats.org/package/2006/relationships';
my $CT = 'application/vnd.openxmlformats-officedocument.presentationml';

sub sp_shape {
	my ($ph, $name, $text, $xfrm) = @_;
	my $phxml = $ph ? qq{<p:ph type="$ph"/>} : '';
	my $paras = join '', map { qq{<a:p><a:r><a:t>$_</a:t></a:r></a:p>} } split /\n/, $text;
	my $spPr = $xfrm ? qq{<p:spPr>$xfrm</p:spPr>} : '';
	return qq{<p:sp><p:nvSpPr><p:cNvPr id="2" name="$name"/><p:cNvSpPr/><p:nvPr>$phxml</p:nvPr></p:nvSpPr>$spPr<p:txBody><a:bodyPr/><a:lstStyle/>$paras</p:txBody></p:sp>};
}
sub tc {
	my ($text) = @_;
	return qq{<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>$text</a:t></a:r></a:p></a:txBody></a:tc>};
}

my %parts = (
	'[Content_Types].xml' => $decl . qq{<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">}
		. qq{<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>}
		. qq{<Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/>}
		. qq{<Override PartName="/ppt/presentation.xml" ContentType="$CT.presentation.main+xml"/>}
		. qq{<Override PartName="/ppt/slides/slide1.xml" ContentType="$CT.slide+xml"/>}
		. qq{<Override PartName="/ppt/slides/slide2.xml" ContentType="$CT.slide+xml"/>}
		. qq{<Override PartName="/ppt/notesSlides/notesSlide1.xml" ContentType="$CT.notesSlide+xml"/>}
		. qq{<Override PartName="/ppt/charts/chart1.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/></Types>},
	'_rels/.rels' => $decl . qq{<Relationships xmlns="$REL"><Relationship Id="rId1" Type="$R/officeDocument" Target="ppt/presentation.xml"/></Relationships>},
	'ppt/presentation.xml' => $decl . qq{<p:presentation xmlns:p="$P" xmlns:r="$R"><p:sldIdLst>}
		. qq{<p:sldId id="256" r:id="rId5"/><p:sldId id="257" r:id="rId6"/></p:sldIdLst>}
		. qq{<p:sldSz cx="12192000" cy="6858000"/></p:presentation>},
	'ppt/_rels/presentation.xml.rels' => $decl . qq{<Relationships xmlns="$REL">}
		. qq{<Relationship Id="rId5" Type="$R/slide" Target="slides/slide2.xml"/>}
		. qq{<Relationship Id="rId6" Type="$R/slide" Target="slides/slide1.xml"/></Relationships>},
	'ppt/slides/slide2.xml' => $decl . qq{<p:sld xmlns:p="$P" xmlns:a="$A" xmlns:r="$R"><p:cSld><p:spTree>}
		. qq{<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>}
		. sp_shape('title', 'Title 1', 'Quarterly launch',
			'<a:xfrm><a:off x="1219200" y="685800"/><a:ext cx="10972800" cy="1371600"/></a:xfrm>')
		. sp_shape('body', 'Text 2', "First point\nSecond point")
		. qq{<p:pic><p:nvPicPr><p:cNvPr id="5" name="Picture 1" descr="Cover sketch"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed="rId2"/></p:blipFill><p:spPr/></p:pic>}
		. qq{</p:spTree></p:cSld></p:sld>},
	'ppt/slides/_rels/slide2.xml.rels' => $decl . qq{<Relationships xmlns="$REL">}
		. qq{<Relationship Id="rId2" Type="$R/image" Target="../media/image1.png"/>}
		. qq{<Relationship Id="rId3" Type="$R/notesSlide" Target="../notesSlides/notesSlide1.xml"/></Relationships>},
	'ppt/slides/slide1.xml' => $decl . qq{<p:sld xmlns:p="$P" xmlns:a="$A" xmlns:r="$R"><p:cSld><p:spTree>}
		. qq{<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>}
		. qq{<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="3" name="Table 1"/></p:nvGraphicFramePr>}
		. qq{<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl>}
		. qq{<a:tr>} . tc('Region') . tc('Sales') . qq{</a:tr><a:tr>} . tc('North') . tc('42') . qq{</a:tr>}
		. qq{</a:tbl></a:graphicData></a:graphic></p:graphicFrame>}
		. qq{<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="4" name="Chart 1"/></p:nvGraphicFramePr>}
		. qq{<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" r:id="rId9"/></a:graphicData></a:graphic></p:graphicFrame>}
		. qq{</p:spTree></p:cSld></p:sld>},
	'ppt/slides/_rels/slide1.xml.rels' => $decl . qq{<Relationships xmlns="$REL">}
		. qq{<Relationship Id="rId9" Type="$R/chart" Target="../charts/chart1.xml"/></Relationships>},
	'ppt/charts/chart1.xml' => $decl
		. qq{<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:a="$A" xmlns:r="$R">}
		. qq{<c:chart><c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>Regional sales</a:t></a:r></a:p></c:rich></c:tx></c:title>}
		. qq{<c:plotArea><c:barChart><c:barDir val="col"/><c:grouping val="clustered"/>}
		. qq{<c:ser><c:idx val="0"/><c:order val="0"/>}
		. qq{<c:tx><c:strRef><c:f>Sheet1!\$B\$1</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>Sales</c:v></c:pt></c:strCache></c:strRef></c:tx>}
		. qq{<c:cat><c:strRef><c:f>Sheet1!\$A\$2:\$A\$3</c:f><c:strCache><c:ptCount val="2"/><c:pt idx="0"><c:v>North</c:v></c:pt><c:pt idx="1"><c:v>South</c:v></c:pt></c:strCache></c:strRef></c:cat>}
		. qq{<c:val><c:numRef><c:f>Sheet1!\$B\$2:\$B\$3</c:f><c:numCache><c:formatCode>General</c:formatCode><c:ptCount val="2"/><c:pt idx="0"><c:v>42</c:v></c:pt><c:pt idx="1"><c:v>17</c:v></c:pt></c:numCache></c:numRef></c:val>}
		. qq{</c:ser></c:barChart></c:plotArea></c:chart></c:chartSpace>},
	'ppt/notesSlides/notesSlide1.xml' => $decl . qq{<p:notes xmlns:p="$P" xmlns:a="$A" xmlns:r="$R"><p:cSld><p:spTree>}
		. sp_shape('body', 'Notes', 'Say hello to Ada')
		. qq{</p:spTree></p:cSld></p:notes>},
	'ppt/media/image1.png' => $tiny_png,
);

my ($fh, $fixture) = tempfile(SUFFIX => '.pptx', UNLINK => 0);
close $fh;
sub write_pptx {
	my ($out, $extra) = @_;
	my ($pfh, $pfile) = tempfile(SUFFIX => '.json', UNLINK => 0);
	close $pfh;
	my %all = %parts;
	$all{'ppt/vbaProject.bin'} = 'fake-vba' if $extra;
	write_file($pfile, JSON::PP::encode_json(\%all));
	my $script = 'import sys,json,zipfile; d=json.load(open(sys.argv[1])); z=zipfile.ZipFile(sys.argv[2],"w",zipfile.ZIP_DEFLATED); [z.writestr(k,v) for k,v in d.items()]; z.close()';
	system('python3', '-c', $script, $pfile, $out) == 0 or die "python zip fixture failed";
	unlink $pfile;
	return 1;
}
write_pptx($fixture);
my $macro_fixture = $fixture . '-macro.pptx';
write_pptx($macro_fixture, 1);
END { unlink $fixture, $macro_fixture; }

my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var zipPath = process.argv[2], docxPath = process.argv[3], pptxPath = process.argv[4],
	fixturePath = process.argv[5], macroPath = process.argv[6];
var JSZip = require(zipPath);
var src = fs.readFileSync(docxPath, 'utf8') + '\n' + fs.readFileSync(pptxPath, 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date,
	setTimeout: setTimeout, clearTimeout: clearTimeout, setImmediate: setImmediate,
	window: {}, document: undefined };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var fail = 0;
function ok(cond, label) { console.log((cond ? 'ok   ' : 'FAIL ') + label); if (!cond) fail++; }
function eq(a, b, label) { ok(a === b, label + ' (' + JSON.stringify(a) + ' === ' + JSON.stringify(b) + ')'); }
function shapeOf(slide, type, n) {
	var found = slide.shapes.filter(function (s) { return s.type === type; });
	return found[n || 0] || null;
}

async function run() {
	var buf = fs.readFileSync(fixturePath);
	var zip = await JSZip.loadAsync(new Uint8Array(buf));
	var res = await ctx.officePptxParse(zip);
	ok(!res.error, 'the fixture parses: ' + (res.error || ''));
	if (res.error) { throw new Error(res.error); }
	var m = res.model;
	eq(m.slides.length, 2, 'two slides import');
	eq(m.size.w, 1280, 'slide width carries over (12192000 EMU at 96dpi)');
	eq(m.size.h, 720, 'slide height carries over');
	var s1 = m.slides[0];
	eq(shapeOf(s1, 'title') && shapeOf(s1, 'title').text, 'Quarterly launch', 'sldIdLst order wins (slide2 first) and its title placeholder maps to a title shape');
	var tPos = shapeOf(s1, 'title') && shapeOf(s1, 'title').pos;
	ok(tPos && Math.abs(tPos.x - 0.1) < 0.001 && Math.abs(tPos.y - 0.1) < 0.001 && Math.abs(tPos.w - 0.9) < 0.001 && Math.abs(tPos.h - 0.2) < 0.001,
		'the title xfrm imports as a free pos: ' + JSON.stringify(tPos));
	ok(!(shapeOf(s1, 'text') && shapeOf(s1, 'text').pos), 'a shape with no xfrm of its own carries no pos');
	eq(shapeOf(s1, 'text') && shapeOf(s1, 'text').text, 'First point\nSecond point', 'body paragraphs join with newlines');
	var img = shapeOf(s1, 'image');
	ok(img && typeof img.src === 'string' && img.src.indexOf('data:image/png;base64,') === 0, 'the embedded picture becomes a data URL image shape');
	eq(img && img.alt, 'Cover sketch', 'the picture descr rides as alt text');
	eq(s1.notes, 'Say hello to Ada', 'speaker notes import');
	var s2 = m.slides[1];
	eq(shapeOf(s2, 'text', 0), null, 'the table no longer flattens to a text shape');
	var tbl = shapeOf(s2, 'table');
	ok(tbl && Array.isArray(tbl.rows) && tbl.rows.length === 2, 'a table imports as a real table shape');
	eq(tbl && tbl.rows[0][0].text, 'Region', 'its header cell carries over');
	eq(tbl && tbl.rows[1][1].text, '42', 'and its data cells');
	var cht = shapeOf(s2, 'chart');
	ok(cht && cht.chart === 'bar', 'a bar chart imports as a real chart shape');
	eq(cht && cht.title, 'Regional sales', 'the chart title carries over');
	eq(cht && cht.categories.join(','), 'North,South', 'chart categories come from the cache');
	eq(cht && cht.series[0].name, 'Sales', 'the series name carries over');
	eq(cht && cht.series[0].values.join(','), '42,17', 'and its values');
	var rep = m.importReport || {};
	ok(rep.converted && rep.converted.slides === 2, 'the report counts converted slides');
	ok(rep.converted && rep.converted.images === 1, 'and the embedded image');
	ok(rep.converted && rep.converted.notes === 1, 'and the notes');
	ok(rep.converted && rep.converted.charts === 1, 'and the imported chart');
	ok(rep.converted && rep.converted.tables === 1, 'and the imported table');
	ok(!rep.dropped || !rep.dropped.charts, 'nothing chart-shaped was dropped');
	var ids = [];
	m.slides.forEach(function (s) { ids.push(s.id); s.shapes.forEach(function (sh) { ids.push(sh.id); }); });
	eq(new Set(ids).size, ids.length, 'imported ids are unique');

	// macro packages refuse
	var mbuf = fs.readFileSync(macroPath);
	var mzip = await JSZip.loadAsync(new Uint8Array(mbuf));
	var mres = await ctx.officePptxParse(mzip);
	ok(mres.refused && /macro/i.test(mres.error || ''), 'a macro package is refused: ' + (mres.error || ''));

	// export round-trip: titles, text, image and notes survive
	var built = await new Promise(function (resolve) {
		ctx.officePptxBuildBytes(m, 'Quarterly deck', JSZip, function (bytes, report) { resolve({ bytes: bytes, report: report }); });
	});
	ok(built.bytes && built.bytes.length > 1000, 'export builds pptx bytes');
	eq(built.report.imagesEmbedded, 1, 'export embeds the picture');
	eq(built.report.notesWritten, 1, 'export writes the notes slide');
	eq(built.report.tablesWritten, 1, 'export writes a real table part');
	eq(built.report.chartsWritten, 1, 'export writes a real chart part with its workbook');
	var zip2 = await JSZip.loadAsync(built.bytes);
	var res2 = await ctx.officePptxParse(zip2);
	ok(!res2.error, 'the export reparses: ' + (res2.error || ''));
	if (!res2.error) {
		var m2 = res2.model;
		eq(m2.slides.length, 2, 'round-trip keeps both slides');
		eq(shapeOf(m2.slides[0], 'title') && shapeOf(m2.slides[0], 'title').text, 'Quarterly launch', 'round-trip keeps the title as a title');
		eq(shapeOf(m2.slides[0], 'text') && shapeOf(m2.slides[0], 'text').text, 'First point\nSecond point', 'round-trip keeps body text');
		ok(shapeOf(m2.slides[0], 'image'), 'round-trip keeps the picture');
		eq(m2.slides[0].notes, 'Say hello to Ada', 'round-trip keeps the notes');
		var tbl2 = shapeOf(m2.slides[1], 'table');
		eq(tbl2 && tbl2.rows[1][1].text, '42', 'round-trip keeps the table as a table');
		var cht2 = shapeOf(m2.slides[1], 'chart');
		eq(cht2 && cht2.series[0].values.join(','), '42,17', 'round-trip keeps the chart data');
		eq(cht2 && cht2.title, 'Regional sales', 'and its title');
	}

	// a marker shape the builder cannot resolve is counted, not crashed on
	var markerModel = { schema: 1, slides: [ { id: 's1', layout: 'title-body', notes: '', shapes: [
		{ id: 'x1', type: 'image', alt: 'Sketch', marker: { file_uuid: 'f1', image: '/file_open?file=%2Ftmp%2Fx.png' } } ] } ] };
	var built2 = await new Promise(function (resolve) {
		ctx.officePptxBuildBytes(markerModel, 'Markers', JSZip, function (bytes, report) { resolve({ bytes: bytes, report: report }); });
	});
	ok(built2.bytes, 'a marker-only deck still builds');
	eq(built2.report.imagesDropped, 1, 'the unresolved marker image is counted dropped');
	eq(built2.report.imagesEmbedded, 0, 'and nothing pretends to embed');

	// free positions survive export -> reparse on every shape kind
	var posModel = { schema: 1, size: { w: 1280, h: 720 }, slides: [ { id: 's1', layout: 'title-body', notes: '', shapes: [
		{ id: 'x1', type: 'title', text: 'Placed', pos: { x: 0.1, y: 0.05, w: 0.7, h: 0.18 } },
		{ id: 'x2', type: 'table', rows: [ [ { text: 'A' } ] ], pos: { x: 0.06, y: 0.3, w: 0.4, h: 0.25 } },
		{ id: 'x3', type: 'chart', chart: 'line', title: 'Trend', categories: [ 'Q1', 'Q2' ],
			series: [ { name: 'Sales', values: [ 5, 9 ] } ], pos: { x: 0.52, y: 0.3, w: 0.42, h: 0.5 } } ] } ] };
	var built3 = await new Promise(function (resolve) {
		ctx.officePptxBuildBytes(posModel, 'Placed deck', JSZip, function (bytes, report) { resolve({ bytes: bytes, report: report }); });
	});
	var zip3 = await JSZip.loadAsync(built3.bytes);
	var res3 = await ctx.officePptxParse(zip3);
	ok(!res3.error, 'the positioned export reparses: ' + (res3.error || ''));
	if (!res3.error) {
		var pm2 = res3.model.slides[0];
		var near = function(pos, x, y, w, h) {
			return pos && Math.abs(pos.x - x) < 0.01 && Math.abs(pos.y - y) < 0.01 &&
				Math.abs(pos.w - w) < 0.01 && Math.abs(pos.h - h) < 0.01;
		};
		ok(near(shapeOf(pm2, 'title') && shapeOf(pm2, 'title').pos, 0.1, 0.05, 0.7, 0.18), 'title pos round-trips');
		ok(near(shapeOf(pm2, 'table') && shapeOf(pm2, 'table').pos, 0.06, 0.3, 0.4, 0.25), 'table pos round-trips');
		var pmChart = shapeOf(pm2, 'chart');
		ok(pmChart && pmChart.chart === 'line', 'a line chart round-trips as a line chart');
		ok(near(pmChart && pmChart.pos, 0.52, 0.3, 0.42, 0.5), 'chart pos round-trips');
	}

	// pie, scatter and group shapes round-trip as themselves
	var kindsModel = { schema: 1, size: { w: 1280, h: 720 }, slides: [ { id: 's1', layout: 'title-body', notes: '', shapes: [
		{ id: 'x1', type: 'chart', chart: 'pie', title: 'Share', categories: [ 'A', 'B', 'C' ],
			series: [ { name: 'All', values: [ 50, 30, 20 ] } ], pos: { x: 0.05, y: 0.28, w: 0.42, h: 0.55 } },
		{ id: 'x2', type: 'chart', chart: 'scatter', title: 'Plot', categories: [ 'p1', 'p2' ],
			series: [ { name: 'Pts', values: [ 2, 4 ], xvalues: [ 1, 3 ] } ], pos: { x: 0.53, y: 0.28, w: 0.42, h: 0.55 } },
		{ id: 'x3', type: 'group', pos: { x: 0.06, y: 0.06, w: 0.5, h: 0.2 }, children: [
			{ id: 'x4', type: 'title', text: 'Grouped', pos: { x: 0, y: 0, w: 1, h: 1 } } ] } ] } ] };
	var built4 = await new Promise(function (resolve) {
		ctx.officePptxBuildBytes(kindsModel, 'Kinds deck', JSZip, function (bytes, report) { resolve({ bytes: bytes, report: report }); });
	});
	eq(built4.report.chartsWritten, 2, 'export writes pie and scatter chart parts');
	var zip4 = await JSZip.loadAsync(built4.bytes);
	var res4 = await ctx.officePptxParse(zip4);
	ok(!res4.error, 'the kinds export reparses: ' + (res4.error || ''));
	if (!res4.error) {
		var km = res4.model.slides[0];
		var kPie = shapeOf(km, 'chart', 0);
		var kScatter = shapeOf(km, 'chart', 1);
		eq(kPie && kPie.chart, 'pie', 'the pie chart round-trips as pie');
		eq(kPie && kPie.series[0].values.join(','), '50,30,20', 'with its values');
		eq(kScatter && kScatter.chart, 'scatter', 'the scatter chart round-trips as scatter');
		eq(kScatter && kScatter.series[0].xvalues.join(','), '1,3', 'with its x values');
		var kGroup = shapeOf(km, 'group', 0);
		ok(kGroup && Array.isArray(kGroup.children) && kGroup.children.length === 1, 'the group round-trips as a group with its child');
		eq(kGroup && kGroup.children[0] && kGroup.children[0].text, 'Grouped', 'the group child text survives');
		ok(kGroup && kGroup.pos && Math.abs(kGroup.pos.x - 0.06) < 0.01 && Math.abs(kGroup.pos.w - 0.5) < 0.01, 'the group pos round-trips');
		var kChildPos = kGroup && kGroup.children[0] && kGroup.children[0].pos;
		ok(kChildPos && Math.abs(kChildPos.w - 1) < 0.01 && Math.abs(kChildPos.h - 1) < 0.01,
			'the child pos round-trips group-relative, not slide-relative: ' + JSON.stringify(kChildPos));
	}

	// nested groups (depth 2) round-trip
	var nestedModel = { schema: 1, size: { w: 1280, h: 720 }, slides: [ { id: 's1', layout: 'blank', notes: '', shapes: [
		{ id: 'x1', type: 'group', pos: { x: 0.1, y: 0.1, w: 0.8, h: 0.6 }, children: [
			{ id: 'x2', type: 'group', pos: { x: 0.1, y: 0.1, w: 0.5, h: 0.5 }, children: [
				{ id: 'x3', type: 'text', text: 'Deep caption', pos: { x: 0, y: 0, w: 1, h: 1 } } ] } ] } ] } ] };
	var built5 = await new Promise(function (resolve) {
		ctx.officePptxBuildBytes(nestedModel, 'Nested deck', JSZip, function (bytes, report) { resolve({ bytes: bytes, report: report }); });
	});
	var zip5 = await JSZip.loadAsync(built5.bytes);
	var res5 = await ctx.officePptxParse(zip5);
	ok(!res5.error, 'the nested-group export reparses: ' + (res5.error || ''));
	if (!res5.error) {
		var nOuter = res5.model.slides[0].shapes.filter(function(s) { return s.type === 'group'; })[0];
		var nInner = nOuter && nOuter.children && nOuter.children.filter(function(s) { return s.type === 'group'; })[0];
		var nLeaf = nInner && nInner.children && nInner.children[0];
		eq(nLeaf && nLeaf.text, 'Deep caption', 'a depth-2 group child survives the round-trip');
		ok(nInner && nInner.pos && Math.abs(nInner.pos.w - 0.5) < 0.01, 'the inner group pos stays relative to its parent');
	}

	console.log(fail ? ('FAILURES ' + fail) : 'ALL OK');
	process.exit(fail ? 1 : 0);
}
run().catch(function (e) { console.log('FAIL harness: ' + (e && e.stack || e)); process.exit(1); });
JS
close $hfh;

my $out = `$node $harness "$root/public/js/office/vendor/jszip.min.js" "$root/public/js/manager/office/09_docx.js" "$root/public/js/manager/office/11_pptx.js" "$fixture" "$macro_fixture" 2>&1`;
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
		pass('the pptx node harness passes');
	}
}
is($code, 0, 'the pptx node harness exits cleanly') or diag($out);

done_testing();

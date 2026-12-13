# tests-for: public/js/manager/office/09_docx.js public/js/manager/office/08_writer.js public/js/manager/office/03_docx.js public/js/manager/office/02_previews.js public/js/manager/office.js lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl
# covers:    Office Writer Phase 3 first slice - the pure DOCX importer and
#            exporter (09_docx.js) against a hand-built fixture workbook,
#            macro refusal, image caps, ordered OOXML emission, and the
#            export->reparse round-trip. Fixture bytes are built in Perl
#            with core IO::Compress::Zip; the harness loads the vendored
#            JSZip plus the pure module in a bare node vm context (no DOM).
#            Word/LibreOffice opening remains a manual check (no
#            LibreOffice on this box).

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempfile);
use Test::More;
use IO::Compress::Zip qw(zip $ZipError);
use JSON::PP ();

my $root = "$FindBin::Bin/..";

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is needed to run the docx module' unless $node && -x $node;

my $docx_js = read_file("$root/public/js/manager/office/09_docx.js");
like( $docx_js, qr/function officeDocxParse\(/, 'the importer entry exists' );
like( $docx_js, qr/function officeDocxBuildParts\(/, 'the exporter builds parts in one place' );
unlike( $docx_js, qr/\beval\s*\(|new Function/, 'document xml is never evaluated as code' );
unlike( $docx_js, qr/\bnew\s+Function\b|\beval\s*\(/, 'the docx module never evaluates code' );

my $tiny_png_b64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
require MIME::Base64;
my $tiny_png = MIME::Base64::decode_base64($tiny_png_b64);

my %parts = (
	'[Content_Types].xml' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/><Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/><Override PartName="/word/header1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"/><Override PartName="/word/comments.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.comments+xml"/></Types>
XML
	'_rels/.rels' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>
XML
	'word/_rels/document.xml.rels' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" Target="https://example.test/page" TargetMode="External"/><Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image1.png"/><Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/header" Target="header1.xml"/><Relationship Id="rId6" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="comments.xml"/></Relationships>
XML
	'word/styles.xml' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style><w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:pPr><w:outlineLvl w:val="0"/></w:pPr></w:style></w:styles>
XML
	'word/numbering.xml' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/><w:lvlText w:val="bullet"/></w:lvl></w:abstractNum><w:abstractNum w:abstractNumId="1"><w:lvl w:ilvl="0"><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/></w:lvl></w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num><w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num></w:numbering>
XML
	'word/document.xml' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture" xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math"><w:body><w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Quarterly report</w:t></w:r></w:p><w:p><w:r><w:t xml:space="preserve">Hello </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>bold</w:t></w:r><w:r><w:t xml:space="preserve"> and </w:t></w:r><w:hyperlink r:id="rId3"><w:r><w:rPr><w:i/></w:rPr><w:t>link</w:t></w:r></w:hyperlink><w:r><w:t>.</w:t></w:r></w:p><w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>first point</w:t></w:r></w:p><w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="2"/></w:numPr></w:pPr><w:r><w:t>first step</w:t></w:r></w:p><w:tbl><w:tblGrid><w:gridCol w:w="2880"/><w:gridCol w:w="2880"/></w:tblGrid><w:tr><w:trPr><w:tblHeader/></w:trPr><w:tc><w:p><w:r><w:t>Name</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>Value</w:t></w:r></w:p></w:tc></w:tr><w:tr><w:tc><w:p><w:r><w:t>Alpha</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>42</w:t></w:r></w:p></w:tc></w:tr></w:tbl><w:p><w:r><w:br w:type="page"/></w:r></w:p><w:p><mc:AlternateContent><mc:Choice><w:txbxContent><w:p><w:r><w:t>boxed text</w:t></w:r></w:p></w:txbxContent></mc:Choice><mc:Fallback><w:pict><v:shape xmlns:v="urn:schemas-microsoft-com:vml"><v:textbox><w:txbxContent><w:p><w:r><w:t>fallback twin</w:t></w:r></w:p></w:txbxContent></v:textbox></v:shape></w:pict></mc:Fallback></mc:AlternateContent></w:p><w:p><w:ins><w:r><w:t>kept insert </w:t></w:r></w:ins><w:del><w:r><w:delText>gone delete</w:delText></w:r></w:del><w:r><m:oMath><m:r><m:t>x+1</m:t></m:r></m:oMath></w:r></w:p><w:p><w:r><w:drawing><wp:inline><a:graphic><a:graphicData><pic:pic><pic:blipFill><a:blip r:embed="rId4"/></pic:blipFill></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p><w:sectPr><w:headerReference w:type="default" r:id="rId5"/><w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1440" w:right="1152" w:bottom="1440" w:left="1152"/></w:sectPr></w:body></w:document>
XML
	'word/header1.xml' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:hdr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:p><w:r><w:t>Quarterly header</w:t></w:r></w:p></w:hdr>
XML
	'word/comments.xml' => <<'XML',
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:comments xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:comment w:id="0" w:author="Ada Tester"><w:p><w:r><w:t>Check the totals.</w:t></w:r></w:p></w:comment></w:comments>
XML
	'word/media/image1.png' => $tiny_png,
);

my ($fh, $fixture) = tempfile(SUFFIX => '.docx', UNLINK => 0);
close $fh;
sub write_docx {
	my ($out, $extra) = @_;
	# IO::Compress::Zip chained calls rewrite the archive tail in this
	# build, so parts ride a small python zipfile writer instead.
	my ($pfh, $pfile) = tempfile(SUFFIX => '.json', UNLINK => 0);
	close $pfh;
	my %all = %parts;
	$all{'word/vbaProject.bin'} = 'fake-vba' if $extra;
	write_file($pfile, JSON::PP::encode_json(\%all));
	my $script = 'import sys,json,zipfile; d=json.load(open(sys.argv[1])); z=zipfile.ZipFile(sys.argv[2],"w",zipfile.ZIP_DEFLATED); [z.writestr(k,v) for k,v in d.items()]; z.close()';
	system('python3', '-c', $script, $pfile, $out) == 0 or die "python zip fixture failed";
	unlink $pfile;
	return 1;
}
write_docx($fixture);
my $macro_fixture = $fixture . '-macro.docx';
write_docx($macro_fixture, 1);
END { unlink $fixture, $macro_fixture; }

my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var zipPath = process.argv[2], docxPath = process.argv[3], fixturePath = process.argv[4], macroPath = process.argv[5];
var JSZip = require(zipPath);
var src = fs.readFileSync(docxPath, 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date,
	setTimeout: setTimeout, clearTimeout: clearTimeout,
	setInterval: function () { return 0; }, clearInterval: function () {},
	setImmediate: setImmediate,
	window: {}, document: undefined };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var fail = 0;
function ok(cond, label) { console.log((cond ? 'ok   ' : 'FAIL ') + label); if (!cond) fail++; }
function eq(a, b, label) { ok(a === b, label + ' (' + JSON.stringify(a) + ' === ' + JSON.stringify(b) + ')'); }
function findType(blocks, type) { for (var i = 0; i < blocks.length; i++) { if (blocks[i].type === type) return blocks[i]; } return null; }
function textOf(block) {
	if (!block) return '';
	if (block.runs) return block.runs.map(function (r) { return r.t || ''; }).join('');
	if (block.items) return block.items.map(function (it) { return (it.runs || []).map(function (r) { return r.t || ''; }).join(''); }).join('|');
	return '';
}

async function main() {
	var bytes = fs.readFileSync(fixturePath);
	var zip = await JSZip.loadAsync(bytes);
	var out = await ctx.officeDocxParse(zip);
	ok(!out.error && !!out.model, 'the fixture imports (' + (out.error || 'ok') + ')');
	var m = out.model || { blocks: [], page: {}, notes: [] };
	ok(m && m.schema === 1, 'the model is schema 1');
	var blocks = m.blocks || [];
	eq(blocks[0] && blocks[0].type, 'h1', 'the styled heading becomes h1');
	eq(textOf(blocks[0]), 'Quarterly report', 'with its text');
	var para = blocks[1];
	var boldRun = para.runs.filter(function (r) { return r.b; })[0];
	ok(!!boldRun && boldRun.t === 'bold', 'a bold run keeps its flag');
	var linkRun = para.runs.filter(function (r) { return r.link; })[0];
	ok(!!linkRun && linkRun.link === 'https://example.test/page' && linkRun.i, 'a hyperlink run keeps target and italic');
	var bullet = findType(blocks, 'list');
	ok(!!bullet && bullet.ordered === false, 'the bullet list is unordered');
	var numbered = null;
	for (var i = 0; i < blocks.length; i++) { if (blocks[i].type === 'list' && blocks[i].ordered) numbered = blocks[i]; }
	ok(!!numbered, 'the decimal list is ordered');
	var table = findType(blocks, 'table');
	ok(!!table, 'the table imports');
	eq(table.header, 1, 'the header row is marked');
	eq(table.cols.length, 2, 'two table columns');
	ok(Math.abs(table.cols[0] - 50.8) < 0.2, 'column widths convert twips to mm (' + table.cols[0] + ')');
	eq(textOf(table.rows[1][0].blocks[0]), 'Alpha', 'a body cell carries its paragraph');
	var breakBlock = findType(blocks, 'break');
	ok(!!breakBlock, 'a page break becomes a break block');
	var hasBoxed = blocks.some(function (b) { return textOf(b).indexOf('boxed text') >= 0; });
	ok(hasBoxed, 'text box content is spliced in');
	var hasFallback = blocks.some(function (b) { return textOf(b).indexOf('fallback twin') >= 0; });
	ok(!hasFallback, 'the fallback twin is skipped');
	var mixed = null;
	for (var j = 0; j < blocks.length; j++) { if (textOf(blocks[j]).indexOf('kept insert') >= 0) mixed = blocks[j]; }
	ok(!!mixed, 'tracked insert text is kept');
	ok(!blocks.some(function (b) { return textOf(b).indexOf('gone delete') >= 0; }), 'tracked delete text is dropped');
	ok(!!mixed && mixed.runs.some(function (r) { return r.t.indexOf('[equation:') === 0; }), 'the equation becomes a bracketed run');
	var image = findType(blocks, 'image');
	ok(!!image && image.src && image.src.indexOf('data:image/png;base64,') === 0, 'the image inlines as a data URL');
	ok(m.page && m.page.header && textOf(m.page.header[0]) === 'Quarterly header', 'the header imports to the page');
	ok(Math.abs(m.page.wMm - 215.9) < 0.2, 'page width converts to mm (' + m.page.wMm + ')');
	ok(m.notes && m.notes.length === 1 && m.notes[0].author === 'Ada Tester', 'comments become notes');
	ok(m.importReport && m.importReport.converted && m.importReport.converted.trackedChanges >= 2, 'the report counts tracked changes');

	var macroZip = await JSZip.loadAsync(fs.readFileSync(macroPath));
	var macroOut = await ctx.officeDocxParse(macroZip);
	ok(!!macroOut.refused, 'a macro-enabled file is refused (' + (macroOut.error || '') + ')');

	// export: build parts, zip them, reparse
	var parts = ctx.officeDocxBuildParts(m, 'Quarterly report');
	ok(!!parts['[Content_Types].xml'] && !!parts['word/document.xml'] && !!parts['word/styles.xml'], 'export emits the core parts');
	ok(!!parts['word/numbering.xml'], 'lists bring numbering.xml');
	ok(!!parts['word/header1.xml'], 'the header part is emitted');
	var doc = String(parts['word/document.xml']);
	ok(doc.indexOf('<w:pStyle w:val="Heading1"/>') >= 0, 'the heading style is emitted');
	var pStyleAt = doc.indexOf('<w:pPr>');
	var numPrAt = doc.indexOf('<w:numPr>');
	var jcAt = doc.indexOf('<w:jc');
	ok(!(pStyleAt >= 0 && numPrAt > pStyleAt && jcAt > 0 && jcAt < pStyleAt), 'pPr children stay in schema order');
	ok(doc.indexOf('Quarterly report') >= 0, 'heading text survives export');
	ok(doc.indexOf('word/media/') < 0 && !!parts['word/media/image1.png'], 'the image becomes a media part');
	ctx.officeDocxBuildBytes(m, 'Quarterly report', JSZip, async function (buf, report) {
		ok(!!buf && buf.length > 500, 'the built bytes are a real zip (' + (buf ? buf.length : 0) + ' bytes)');
		var zip2 = await JSZip.loadAsync(buf);
		var back = await ctx.officeDocxParse(zip2);
		ok(!!back.model, 'the export reparses (' + (back.error || 'ok') + ')');
		if (back.model) {
			eq(back.model.blocks[0] && back.model.blocks[0].type, 'h1', 'the heading round-trips');
			var t2 = null;
			for (var k = 0; k < back.model.blocks.length; k++) { if (back.model.blocks[k].type === 'table') t2 = back.model.blocks[k]; }
			ok(!!t2, 'the table round-trips');
		}
		// Enter split: runs divide at the caret with formatting kept per segment
		var runs = [ { t: 'Hello ' }, { t: 'bold', b: true }, { t: ' world' } ];
		var mid = ctx.officeDocxSplitRuns(runs, 8);
		eq(mid.left.map(function (r) { return r.t; }).join(''), 'Hello bo', 'split left keeps text before the caret');
		eq(mid.right.map(function (r) { return r.t; }).join(''), 'ld world', 'split right keeps the rest');
		ok(mid.left[1] && mid.left[1].b === true && mid.left[1].t === 'bo', 'the bold run splits inside its formatting');
		ok(mid.right[0] && mid.right[0].b === true && mid.right[0].t === 'ld', 'and the continuation stays bold');
		var atStart = ctx.officeDocxSplitRuns(runs, 0);
		eq(atStart.left.length, 0, 'split at 0 leaves an empty left');
		eq(atStart.right.map(function (r) { return r.t; }).join(''), 'Hello bold world', 'and everything on the right');
		var atEnd = ctx.officeDocxSplitRuns(runs, 999);
		eq(atEnd.right.length, 0, 'split past the end leaves an empty right');
		eq(atEnd.left.map(function (r) { return r.t; }).join(''), 'Hello bold world', 'and everything on the left');
		var merged = ctx.officeDocxSplitRuns([ { t: 'ab', b: true }, { t: 'cd', b: true } ], 3);
		eq(merged.left.length, 1, 'adjacent equal runs merge back together');
		eq(merged.left[0].t, 'abc', 'with their text joined');

		// PDF layout helpers: segments and wrapping
		var segs = ctx.officeDocxPdfSegments([ { t: 'Hello ' }, { t: 'bold', b: true }, { t: ' again', b: true }, { t: ' plain', i: true } ]);
		eq(segs.length, 3, 'segments merge adjacent equal fonts');
		eq(segs[1].text, 'bold again', 'merged bold text joins');
		eq(segs[1].font, 'bold', 'bold segment font');
		eq(segs[2].font, 'italic', 'italic segment font');
		var measure = function(text) { return String(text).length * 5; };
		var wrapped = ctx.officeDocxPdfWrapLines(segs, 50, measure);
		ok(wrapped.length >= 2, 'long text wraps at the measure width');
		ok(wrapped.every(function(line) { return line.map(function(s) { return s.text; }).join('').length * 5 <= 50 + 5; }), 'wrapped lines fit the width');
		var hardBroken = ctx.officeDocxPdfWrapLines([{ text: 'abcdefghij', font: 'regular' }], 25, measure);
		eq(hardBroken.map(function(l) { return l[0].text; }).join('|'), 'abcde|fghij', 'an overlong word hard-breaks by characters');
		var withBreaks = ctx.officeDocxPdfWrapLines([{ text: 'one\ntwo three', font: 'regular' }], 500, measure);
		eq(withBreaks.length, 2, 'explicit newlines break lines');
		eq(withBreaks[1].map(function(s) { return s.text; }).join(''), 'two three', 'after the break the words continue');

		console.log(fail ? ('FAILURES ' + fail) : 'ALL OK');
		process.exit(fail ? 1 : 0);
	});
}
main().catch(function (e) { console.log('FAIL harness: ' + (e && e.stack || e)); process.exit(1); });
JS
close $hfh;

my $out = `$node $harness "$root/public/js/office/vendor/jszip.min.js" "$root/public/js/manager/office/09_docx.js" "$fixture" "$macro_fixture" 2>&1`;
my $code = $? >> 8;
# The harness speaks its own "ok" lines; they are diagnostics here, not TAP, or
# the parser counts them as this file's tests.
print map { "# $_\n" } grep { length } split /\n/, $out;
is($code, 0, 'the docx module plays out in a bare context');

done_testing();

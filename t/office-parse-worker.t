# tests-for: public/js/office/document_parse_worker.js public/js/manager/office/02_previews.js public/js/manager/office/03_docx.js public/js/manager/office/10_slides.js public/js/manager/office/04_sheet.js docs/office-roadmap.md
# covers:    Worker-side Office document parsing: the worker loads the pure
#            DOCX/PPTX/XLSX parsers, answers a format request with the house
#            model or a refusal, and the page falls back to its own parser when
#            Workers cannot run.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $worker = slurp('public/js/office/document_parse_worker.js');
like($worker, qr/self\.importScripts\(/, 'the worker imports its parser scripts');
like($worker, qr{'/js/office/vendor/jszip\.min\.js'}, 'JSZip for Word and slides');
like($worker, qr{'/js/office/vendor/xlsx\.full\.min\.js'}, 'SheetJS for workbooks');
like($worker, qr{'/js/manager/office/09_docx\.js'}, 'the DOCX parser');
like($worker, qr{'/js/manager/office/11_pptx\.js'}, 'the PPTX parser');
like($worker, qr{'/js/manager/office/04_sheet\.js'}, 'the spreadsheet model builder');
like($worker, qr/function officeParseWorkerRun\(format, bytes, opts\)/, 'the worker dispatcher exists');
like($worker, qr/if \(format === 'docx' \|\| format === 'pptx'\)/, 'it handles DOCX and PPTX');
like($worker, qr/if \(format === 'xlsx'\) \{/, 'and XLSX');
like($worker, qr/self\.onmessage = function\(e\) \{/, 'it answers worker messages');
like($worker, qr/self\.postMessage\(\{ id: id, result: result \}\)/, 'and posts the result back');

my $previews = slurp('public/js/manager/office/02_previews.js');
like($previews, qr/function officeParseWithWorker\(format, bytes, opts, onDone\)/, 'the page has a worker helper');
like($previews, qr/new Worker\('\/js\/office\/document_parse_worker\.js'\)/, 'which starts the parse worker');
like($previews, qr/\{ fallback: true \}/, 'and falls back when Workers cannot load');
like($previews, qr/function officeParseOnHeap\(format, bytes, opts\)/, 'the page has an on-heap dispatcher');
like($previews, qr/jawnos\.spawn\(officeParseOnHeap, format, bytes, opts \|\| \{\}\)/, 'a first-party jawnjs page parses on jawnos.spawn');
like($previews, qr/spawnHandle\.join\(\)\.then\(/, 'the spawn handle promise answers the caller');

my $docx = slurp('public/js/manager/office/03_docx.js');
like($docx, qr/officeParseWithWorker\('docx', buffer, \{\}/, 'DOCX import asks the worker first');
like($docx, qr/parseInPage\(buffer, result\);/, 'and uses the worker model when it answers');
like($docx, qr/if \(result && result\.fallback\) \{ parseInPage\(buffer, null\); return; \}/,
	'falling back to the page parser');

my $slides = slurp('public/js/manager/office/10_slides.js');
like($slides, qr/officeParseWithWorker\('pptx', buffer, \{\}/, 'PPTX import asks the worker first');
like($slides, qr/parseInPage\(buffer, result\);/, 'and uses the worker model');

my $sheet = slurp('public/js/manager/office/04_sheet.js');
like($sheet, qr/officeParseWithWorker\('xlsx', buffer, \{\}/, 'XLSX import asks the worker first');
like($sheet, qr/handleBuilt\(result\);/, 'and uses the worker model');

like(slurp('docs/office-roadmap.md'), qr/document parsing runs in a Web Worker/,
	'the roadmap records the slice');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to exercise the worker message', 1 unless $node && -x $node;
	my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
var posted = [];
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date, Promise: Promise,
	Uint8Array: Uint8Array, setTimeout: setTimeout, clearTimeout: clearTimeout,
	imported: [],
	JSZip: { loadAsync: function() { return Promise.resolve('zip'); } },
	XLSX: { read: function() { return { SheetNames: [], Sheets: {} }; } },
	officeDocxParse: function(zip, opts) {
		if (opts && opts.refuse) { return Promise.resolve({ error: 'macro enabled', refused: true }); }
		return Promise.resolve({ model: { schema: 1, blocks: [ { type: 'p', runs: [ { t: 'hi' } ] } ] } });
	},
	officePptxParse: function() { return Promise.resolve({ model: { schema: 1, slides: [] } }); },
	officeSheetXlsxModel: function() { return { model: { schema: 1, sheets: [] }, dropped: { charts: 1 } }; } };
ctx.self = {
	importScripts: function() { ctx.imported.push(arguments.length); },
	postMessage: function(m) { posted.push(m); }
};
vm.createContext(ctx);
vm.runInContext(src, ctx);
function wait(ms) { return new Promise(function(r) { setTimeout(r, ms); }); }
async function main() {
	var out = {};
	out.imported = ctx.imported.length;
	assert = function(c, l) { if (!c) { throw new Error(l); } };
	ctx.self.onmessage({ data: { id: 1, format: 'docx', bytes: new Uint8Array([1, 2, 3]), opts: {} } });
	await wait(20);
	out.docx = posted[0] && posted[0].result;
	assert(posted[0] && posted[0].id === 1, 'docx id');
	ctx.self.onmessage({ data: { id: 2, format: 'docx', bytes: new Uint8Array([1]), opts: { refuse: true } } });
	await wait(20);
	out.refused = posted[1] && posted[1].result;
	assert(posted[1] && posted[1].result && posted[1].result.refused === true, 'refused');
	ctx.self.onmessage({ data: { id: 3, format: 'xlsx', bytes: new Uint8Array([1]), opts: {} } });
	await wait(20);
	out.xlsx = posted[2] && posted[2].result;
	assert(posted[2] && posted[2].result && posted[2].result.dropped && posted[2].result.dropped.charts === 1, 'xlsx');
	ctx.self.onmessage({ data: { id: 4, format: 'pdf', bytes: new Uint8Array([1]), opts: {} } });
	await wait(20);
	out.bad = posted[3] && posted[3].result;
	assert(posted[3] && posted[3].result && /unsupported format/.test(posted[3].result.error), 'unsupported');
	console.log(JSON.stringify(out));
}
main().catch(function(e) { console.log(JSON.stringify({ error: String(e && e.message || e) })); });
JS
	close $hfh;
	my $json = `$node $harness "$root/public/js/office/document_parse_worker.js" 2>&1`;
	my $out = eval { JSON::PP->new->decode($json) };
	ok(ref $out eq 'HASH' && !$out->{'error'}, 'the worker answers messages in a bare vm (' . ($json || '') . ')');
	if (ref $out eq 'HASH' && !$out->{'error'}) {
		is($out->{'imported'}, 1, 'the worker imports its scripts once');
		is($out->{'docx'}->{'model'}->{'blocks'}->[0]->{'runs'}->[0]->{'t'}, 'hi', 'a DOCX model comes back');
		ok($out->{'refused'}->{'refused'}, 'a refused document stays refused');
		is($out->{'xlsx'}->{'dropped'}->{'charts'}, 1, 'the XLSX dropped counts come back');
		like($out->{'bad'}->{'error'}, qr/unsupported format/, 'an unknown format is refused');
	}
}

SKIP: {
	skip 'node is needed to exercise the on-heap Office parse', 1 unless $node && -x $node;
	my ($hfh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
var ctx = { console: console, Math: Math, JSON: JSON, Date: Date, Promise: Promise,
	Uint8Array: Uint8Array, setTimeout: setTimeout, clearTimeout: clearTimeout,
	JSZip: { loadAsync: function() { return Promise.resolve('zip'); } },
	XLSX: { read: function() { return { SheetNames: [], Sheets: {} }; } },
	officeDocxParse: function(zip, opts) {
		if (opts && opts.refuse) { return Promise.resolve({ error: 'macro enabled', refused: true }); }
		return Promise.resolve({ model: { schema: 1, blocks: [ { type: 'p', runs: [ { t: 'hi' } ] } ] } });
	},
	officePptxParse: function() { return Promise.resolve({ model: { schema: 1, slides: [] } }); },
	officeSheetXlsxModel: function() { return { model: { schema: 1, sheets: [] }, dropped: { charts: 1 } }; } };
vm.createContext(ctx);
vm.runInContext(src, ctx);
function assert(c, l) { if (!c) { throw new Error(l); } }
async function main() {
	var docx = await ctx.officeParseOnHeap('docx', new Uint8Array([1, 2]), {});
	assert(docx.model && docx.model.blocks[0].runs[0].t === 'hi', 'on-heap docx');
	var refused = await ctx.officeParseOnHeap('docx', new Uint8Array([1]), { refuse: true });
	assert(refused.refused === true, 'on-heap refused');
	var xlsx = await ctx.officeParseOnHeap('xlsx', new Uint8Array([1]), {});
	assert(xlsx.dropped && xlsx.dropped.charts === 1, 'on-heap xlsx');
	var bad = await ctx.officeParseOnHeap('pdf', new Uint8Array([1]), {});
	assert(/unsupported format/.test(bad.error), 'on-heap unsupported');
	var spawned = [];
	ctx.jawnos = { threads: true, spawn: function(fn, format, bytes, opts) {
		spawned.push(format);
		return { join: function() { return Promise.resolve(fn(format, bytes, opts)); }, terminate: function() {} };
	} };
	var got = await new Promise(function(resolve) {
		ctx.officeParseWithWorker('xlsx', new Uint8Array([1]), {}, resolve);
	});
	assert(spawned[0] === 'xlsx', 'spawn used');
	assert(got.dropped && got.dropped.charts === 1, 'spawn result');
	delete ctx.jawnos;
	var fb = await new Promise(function(resolve) {
		ctx.officeParseWithWorker('docx', new Uint8Array([1]), {}, resolve);
	});
	assert(fb.fallback === true, 'fallback');
	console.log(JSON.stringify({ ok: true, spawned: spawned }));
}
main().catch(function(e) { console.log(JSON.stringify({ error: String(e && e.message || e) })); });
JS
	close $hfh;
	my $json = `$node $harness "$root/public/js/manager/office/02_previews.js" 2>&1`;
	my $out = eval { JSON::PP->new->decode($json) };
	ok(ref $out eq 'HASH' && !$out->{'error'}, 'the page dispatcher and spawn path run in a bare vm (' . ($json || '') . ')');
	if (ref $out eq 'HASH' && !$out->{'error'}) {
		is($out->{'spawned'}->[0], 'xlsx', 'the first-party page parsed through jawnos.spawn');
	}
}

done_testing();

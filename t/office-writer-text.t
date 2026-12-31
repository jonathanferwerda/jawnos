# tests-for: public/js/manager/office/09_docx.js
# covers:    Office slice 2 (job 00000342): the pure plain-text/Markdown import
#            and export helpers (officeTextParse / officeTextExport) in
#            09_docx.js, round-tripped in a bare node vm context (no DOM).

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Test::More;

my $root = "$FindBin::Bin/..";
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is needed to run the office text helpers' unless $node && -x $node;

my $src = read_file("$root/public/js/manager/office/09_docx.js");
like($src, qr/function officeTextParse\(/, 'the plain text/Markdown parser exists');
like($src, qr/function officeTextExport\(/, 'the plain text/Markdown exporter exists');
like($src, qr/officeTextParse: officeTextParse/, 'the parser is exported for node tests');
unlike($src, qr/\beval\s*\(|new Function/, 'the text helpers never evaluate code');

my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 0);
close $fh;
open my $w, '>', $harness or die "write harness: $!";
print {$w} <<'JS';
const fs = require('fs');
const vm = require('vm');
let fail = 0;
function ok(c, m) { if (!c) { fail++; console.log('not ok - ' + m); } else console.log('ok - ' + m); }
function eq(a, b, m) { if (a !== b) { fail++; console.log('not ok - ' + m + ' (' + JSON.stringify(a) + ' != ' + JSON.stringify(b) + ')'); } else console.log('ok - ' + m); }
const src = fs.readFileSync(process.argv[2], 'utf8');
const ctx = { module: { exports: {} } };
ctx.exports = ctx.module.exports;
vm.createContext(ctx);
vm.runInContext(src, ctx);
const parse = ctx.module.exports.officeTextParse;
const exp = ctx.module.exports.officeTextExport;
ok(typeof parse === 'function', 'node exports officeTextParse');
ok(typeof exp === 'function', 'node exports officeTextExport');
const md = '# Title\n\nHello **bold** and *italic* with `code` and [link](https://example.test/x).\n\n- one\n- two\n\n1. first\n2. second\n';
const m = parse(md, 'md');
eq(m.blocks[0].type, 'h1', 'heading block type');
eq(m.blocks[1].runs.length, 9, 'inline runs split bold, italic, code and link');
ok(m.blocks[1].runs[1].b === true, 'bold run flagged');
ok(m.blocks[1].runs[3].i === true, 'italic run flagged');
ok(m.blocks[1].runs[5].code === true, 'code run flagged');
eq(m.blocks[1].runs[7].link, 'https://example.test/x', 'link run carries the url');
eq(m.blocks[2].type, 'list', 'bullet list block');
eq(m.blocks[2].ordered, false, 'bullet list is unordered');
eq(m.blocks[2].items.length, 2, 'two bullet items');
eq(m.blocks[3].ordered, true, 'numbered list is ordered');
eq(m.blocks[3].items.length, 2, 'two numbered items');
eq(exp(m, 'md'), md, 'markdown round-trips exactly');
const txt = 'First paragraph.\n\nSecond paragraph.\n';
const t = parse(txt, 'txt');
eq(t.blocks.length, 2, 'plain text paragraphs');
eq(t.blocks[0].type, 'p', 'text paragraph block');
eq(exp(t, 'txt'), txt, 'plain text round-trips exactly');
const fromMd = exp(m, 'txt');
ok(fromMd.indexOf('**') < 0 && fromMd.indexOf('# ') < 0, 'plain text export drops markers');
const list = parse('# H\n\n- a\n  - nested\n', 'md');
ok(list.blocks[1] && list.blocks[1].type === 'list', 'markdown list detected');
console.log(fail ? ('FAILURES ' + fail) : 'ALL OK');
process.exit(fail ? 1 : 0);
JS
close $w;
my $out = `$node $harness "$root/public/js/manager/office/09_docx.js" 2>&1`;
my $code = $? >> 8;
print map { "# $_\n" } grep { length } split /\n/, $out;
is($code, 0, 'the office text helpers play out in a bare node context');
unlink $harness;

done_testing();

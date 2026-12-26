# tests-for: public/js/manager/thejawn_companion.js perl/help/topics_apps.pl
# covers:    Slice 14 of the personality roadmap: an interjection deferred at
#             two consecutive turn boundaries goes bubble-only — he takes
#             the hint instead of pushing into a third gap. Re-holding the
#             same bubble on a poll keeps the deferral count; a new bubble
#             starts fresh.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

my $root = JawnOSTest::root();
my $companion = js_source('public/js/manager/thejawn_companion.js');
my $topic     = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- shape
like($companion, qr/^var THEJAWN_BUBBLE_IGNORE_LIMIT = 2;/m, 'the limit is two deferrals');
like($companion, qr/^function thejawnBubbleTakeHint\s*\(/m, 'the rule is a top-level pure helper');
like($companion, qr/function thejawnBubbleHold\s*\(/, 're-holds go through the hold helper');
like($companion, qr/deferred: prior \? thejawnCompanionNum\(prior\.deferred, 0\) : 0/, 'a re-hold preserves the count');
like($companion, qr/var deferred = thejawnCompanionNum\(pending\.deferred, 0\) \+ 1/, 'a blocked turn increments it');
like($companion, qr/thejawnBubbleTakeHint\(deferred\)/, 'the flush applies the rule');
like($companion, qr/thejawnBubbleSpokenId = pending\.id;\s*\n\s*thejawnPendingNotice = null;/s, 'taking the hint marks the id and drops the pending notice');
like($topic, qr/he takes the hint/, 'the topic explains taking the hint');

# ------------------------------------------------------------- pure helper
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {
	document: {},
	$: function () { return { on: function () { return this; }, attr: function () { return ''; }, length: 0, find: function () { return this; } }; }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
} catch (e) {
	console.log('the module did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function eq(got, want, msg) { check(got === want, msg + ': got ' + JSON.stringify(got)); }
eq(typeof sandbox.thejawnBubbleTakeHint, 'function', 'the rule loaded');
eq(sandbox.THEJAWN_BUBBLE_IGNORE_LIMIT, 2, 'the limit is two');
eq(sandbox.thejawnBubbleTakeHint(0), false, 'a fresh notice keeps trying');
eq(sandbox.thejawnBubbleTakeHint(1), false, 'one missed turn keeps trying');
eq(sandbox.thejawnBubbleTakeHint(2), true, 'two missed turns takes the hint');
eq(sandbox.thejawnBubbleTakeHint(3), true, 'three missed turns still takes the hint');
eq(sandbox.thejawnBubbleTakeHint(undefined), false, 'a missing count keeps trying');
eq(sandbox.thejawnBubbleTakeHint('x'), false, 'a junk count keeps trying');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	my ($cf, $compfile) = tempfile(SUFFIX => '.js', UNLINK => 1); print $cf $companion; close $cf;
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$compfile" 2>&1`;
	is($? >> 8, 0, 'the takes-the-hint rule pins two deferrals') or diag($out);
	my $syn_out = `$node --check "$root/public/js/manager/thejawn_companion.js" 2>&1`;
	is($? >> 8, 0, 'node --check parses the companion') or diag($syn_out);
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/function thejawnBubbleTakeHint\s*\(/, 'the module declares the rule');
}

done_testing();

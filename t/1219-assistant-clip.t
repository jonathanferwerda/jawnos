# tests-for: public/js/chunks/assistant.js
# covers:    A chunk swap during a live spoken conversation. The host disposes
#            the old tracked ctx right after the old instance's destroy(), but a
#            recorder clip and the phone's recogniser are not part of that ctx.
#            destroy() therefore ends them first, while this chunk's helpers are
#            still in scope: it stops a clip whose owner is one of the associate's
#            own .assistant_view panels (never another feature's clip), ends a
#            talking panel's conversation, and stops and clears a panel's
#            oem_owner — idempotently and without one failure stopping the rest.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

use JawnOSTest;

my $root = root();
my $index = read_file("$root/public/js/chunks/assistant.js");
my $part  = read_file("$root/public/js/chunks/assistant/01_conversation.js");

# ------------------------------------------------------------ the destroy shape
# destroy() runs before the host disposes the old ctx, so it cannot rely on ctx
# for these calls: the clip/speech helpers are globals this chunk still sees.
like($index, qr/if \(destroyed\) \{ return; \}/,
	'destroy is idempotent');
like($index, qr/jawn_clip\.owner/,
	'destroy consults the live clip owner');
like($index, qr/\$\(\x27\.assistant_view\x27\)\.each\(function \(\) \{ if \(this === owner\)/,
	'it checks that owner against an .assistant_view panel');
like($index, qr/if \(mine && typeof jawnClipStop === \x27function\x27\) \{ jawnClipStop\(true\); \}/,
	'and stops the clip only when an associate panel owns it');
like($index, qr/panel\.attr\(\x27talking\x27\) === \x27yes\x27[\s\S]{0,80}?assistantConversationEnd\(panel\)/,
	'a talking panel ends its conversation');
like($index, qr/var oem = panel\.data\(\x27oem_owner\x27\);[\s\S]{0,160}?jawnSpeechOemStop\(oem\)[\s\S]{0,80}?panel\.removeData\(\x27oem_owner\x27\)/,
	'a panel\'s spoken OEM turn is stopped and its owner cleared');

# ------------------------------------------------------------ run the real file
# The associate is a classic chunk: the index registers a factory and the
# conversation lives in the part. Load both into one context, mount the factory
# under stubs, then check what destroy() does to live panels/clip.
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed; the associate clip harness is skipped', 11
		unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
var fs = require('fs'), vm = require('vm');
var index = process.argv[2], part = process.argv[3];
var fail = 0;
function ok(cond, label) { console.log((cond ? 'ok   ' : 'FAIL ') + label); if (!cond) { fail++; } }

var panels = [];
var noop = function () {};
var ctx = {
	console: { log: console.log, warn: function () {} },
	document: {},
	setTimeout: function (fn) { fn(); return 0; },
	clearTimeout: noop,
	window: null
};
ctx.window = ctx;

// jQuery: $('.assistant_view') is the current panel list; $(element) is itself.
function jq(arg) {
	if (arg === '.assistant_view') {
		var list = {
			length: panels.length,
			each: function (fn) {
				for (var i = 0; i < panels.length; i++) { fn.call(panels[i], i, panels[i]); }
				return list;
			}
		};
		for (var k = 0; k < panels.length; k++) { list[k] = panels[k]; }
		return list;
	}
	if (arg && arg.__el) { return arg; }
	return { length: 0, each: function () { return this; }, attr: noop, data: noop,
		removeData: noop, removeAttr: noop, find: function () { return { length: 0 }; } };
}
jq.trim = function (s) { return String(s == null ? '' : s).trim(); };
ctx.$ = jq;

function makePanel(opts) {
	opts = opts || {};
	var store = {};
	return {
		__el: true, __id: opts.id || 'panel',
		__throwEnd: !!opts.throwEnd,
		attr: function (n, v) {
			if (arguments.length > 1) { store['attr:' + n] = v; return this; }
			if (n === 'talking') { return store['attr:talking']; }
			return undefined;
		},
		removeAttr: function (n) { delete store['attr:' + n]; return this; },
		data: function (n, v) { if (arguments.length > 1) { store['data:' + n] = v; return this; } return store['data:' + n]; },
		removeData: function (n) { delete store['data:' + n]; return this; },
		find: function () { return { length: 0 }; },
		length: 1
	};
}

ctx.jawn_clip = { owner: null };
ctx.jawnClipStop = function (discard) { ctx.__clipStop.push(discard); };
ctx.jawnSpeechOemStop = function (owner) { ctx.__oemStop.push(owner); };
ctx.jawnosChunkRegister = function (name, factory) { ctx.__factory = factory; };

vm.createContext(ctx);
vm.runInContext(fs.readFileSync(part, 'utf8'), ctx);
vm.runInContext(fs.readFileSync(index, 'utf8'), ctx);

// The files declare these, so replace them only after they run.
ctx.assistantConversationEnd = function (panel) {
	ctx.__end.push(panel);
	if (panel.__throwEnd) { throw new Error('panel end failed'); }
};
// mount() wires the page through these; the swap path under test is destroy().
ctx.assistantBindHandlers = noop;
ctx.assistantWatchTaskbarOrder = noop;
ctx.assistantInitializer = noop;

function fresh(panelList) {
	ctx.__clipStop = [];
	ctx.__oemStop = [];
	ctx.__end = [];
	panels.length = 0;
	for (var i = 0; i < panelList.length; i++) { panels.push(panelList[i]); }
	return ctx.__factory.mount({}, ctx, {}, {});
}

// 1. A clip owned by another feature is left running.
var foreign = makePanel({ id: 'foreign' });
ctx.jawn_clip.owner = { not: 'assistant' };
var inst = fresh([foreign]);
inst.destroy();
ok(ctx.__clipStop.length === 0, 'a clip owned by another feature is not stopped');

// 2. A clip owned by the associate's own panel is stopped (and discarded).
var own = makePanel({ id: 'own' });
ctx.jawn_clip.owner = own;
inst = fresh([own]);
inst.destroy();
ok(ctx.__clipStop.length === 1 && ctx.__clipStop[0] === true,
	'the associate panel\'s own clip is stopped and discarded');

// 3. Only a talking panel has its conversation ended.
var talking = makePanel({ id: 'talking', });
talking.attr('talking', 'yes');
var quiet = makePanel({ id: 'quiet' });
inst = fresh([talking, quiet]);
inst.destroy();
ok(ctx.__end.length === 1 && ctx.__end[0] === talking,
	'a talking panel\'s conversation is ended, a quiet one is left alone');

// 4. A panel's oem_owner stops its recogniser turn and is cleared.
var oemPanel = makePanel({ id: 'oem' });
var oemOwner = { id: 'recogniser' };
oemPanel.data('oem_owner', oemOwner);
inst = fresh([oemPanel]);
inst.destroy();
ok(ctx.__oemStop.length === 1 && ctx.__oemStop[0] === oemOwner,
	'an oem_owner on the panel stops the phone\'s recogniser');
ok(oemPanel.data('oem_owner') === undefined, 'and the owner is cleared');

// 5. One panel failing to stop does not stop the rest.
var bad = makePanel({ id: 'bad', throwEnd: true });
bad.attr('talking', 'yes');
var good = makePanel({ id: 'good' });
good.attr('talking', 'yes');
var goodOwner = { id: 'second' };
good.data('oem_owner', goodOwner);
inst = fresh([bad, good]);
ok((function () { try { inst.destroy(); return true; } catch (e) { return false; } })(),
	'a panel failure does not escape destroy');
ok(ctx.__end.length === 2 && ctx.__end.indexOf(good) >= 0,
	'the panel after a failing one is still ended');
ok(ctx.__oemStop.length === 1 && ctx.__oemStop[0] === goodOwner,
	'and its recogniser turn is still stopped');

// 6. destroy is idempotent.
var once = makePanel({ id: 'once' });
once.attr('talking', 'yes');
inst = fresh([once]);
inst.destroy();
var ends = ctx.__end.length;
inst.destroy();
ok(ctx.__end.length === ends, 'a second destroy() does nothing more');

process.exit(fail ? 1 : 0);
JS
	close $fh;

	my $out = `$node "$harness" "$root/public/js/chunks/assistant.js" "$root/public/js/chunks/assistant/01_conversation.js" 2>&1`;
	my $status = $? >> 8;
	my @lines = grep { /^(?:ok|FAIL)\s/ } split /\n/, $out;
	ok(scalar @lines >= 9, 'the associate clip harness ran') or diag($out);
	for my $line (@lines) {
		my ($verdict, $name) = $line =~ /^(ok|FAIL)\s+(.*)$/;
		ok($verdict eq 'ok', $name);
	}
	is($status, 0, 'the associate clip harness exits clean');
}

done_testing();

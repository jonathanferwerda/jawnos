# tests-for: public/js/manager/widget_host.js lib/JawnOS/Domain/Generate.pm public/js/manager/websocket/02_heartbeat_and_reload.js lib/JawnOS/Manager/Core1_tables_hooks.pm
# covers:    The widget/chunk contract and its own revision part. A widget
#            mounts through a tracked context and swaps after the new module is
#            imported, so a failed fetch leaves the running widget alone and a
#            widget edit never has to reload the page. `public/js/widgets/` is
#            the widgets part, separate from js, and the heartbeat applies it
#            in place.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
my $host     = read_file("$root/public/js/manager/widget_host.js");
my $reload   = read_file("$root/public/js/manager/websocket/02_heartbeat_and_reload.js");
my $generate = read_file("$root/lib/JawnOS/Domain/Generate.pm");
my $core     = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");

# --- the contract the host exposes -----------------------------------------
like($host, qr/function jawnosWidgetCtx\(root\)/, 'the tracked context is defined');
like($host, qr/function jawnosWidgetMount\(name, root, opts\)/, 'mount is defined');
like($host, qr/function jawnosWidgetSwap\(nameOrEntry, version\)/, 'swap is defined');
like($host, qr/function jawnosWidgetUnmount\(nameOrEntry\)/, 'unmount is defined');
like($host, qr/function jawnosWidgetsRefresh\(version\)/, 'refresh is defined');

like($host, qr/root: root,/, 'the context carries its root');
like($host, qr/\$: window\.jQuery,/, 'and jQuery');
foreach my $method (qw(on listen interval timeout raf observe abort dispose)) {
	like($host, qr/^\t+\Q$method\E: \Q$method\E,?$/m, "the context exposes $method");
}

# --- a swap imports FIRST, then tears the old instance down ----------------
# The whole safety of an in-place swap is this order: a failed fetch must cost
# nothing, so the old widget keeps running until the new module is in hand.
my $import_at = index($host, 'await import(old.url');
my $destroy_at = index($host, 'old.instance.destroy()');
ok($import_at >= 0, 'the swap awaits the new module import');
ok($destroy_at > $import_at, 'the old instance is destroyed only after that import');

my $mount_at = index($host, 'async function jawnosWidgetMount');
my $mount_import_at = index($host, 'await import(url');
my $mount_call_at = index($host, 'mod.mount(root');
ok($mount_import_at > $mount_at && $mount_call_at > $mount_import_at,
	'mount also imports before it calls mount()');

like($host, qr/state = \(old\.instance && typeof old\.instance\.getState === 'function'\) \? old\.instance\.getState\(\) : undefined;/,
	'the old state is captured for the new module');
like($host, qr/instance = mod\.mount\(old\.root, ctx, old\.props, state\);/,
	'and handed to the new mount');
like($host, qr/if \(disposed\) \{ return; \}/, 'dispose returns early when already done');
like($host, qr/disposed = true;/, 'and marks itself done before running cleanups');
like($host, qr/catch \(e\) \{\n\t+try \{ if \(typeof console/, 'a cleanup error is swallowed one at a time');
like($host, qr/jawnos_widget_registry\.push\(entry\)/, 'a successful mount is recorded');
like($host, qr/await jawnosWidgetSwapEntry\(entries\[i\], version\);/,
	'refresh swaps every widget on the same aggregate version');

# --- public/js/widgets/ is its own part -------------------------------------
like($generate, qr/my %ASSET_PART = \([^)]*\bwidgets => 1/, '%ASSET_PART includes widgets');
like($generate, qr/my %part_canon = \([^)]*\bwidgets => '',/, 'the initial part list includes widgets');
ok(index($generate, "\$part = 'widgets' if \$f =~ m{(^|/)public/js/widgets/}") >= 0,
	'a widget file is assigned to widgets');
my $widget_rule = index($generate, "\$part = 'widgets' if");
my $js_rule = index($generate, "\$part = 'js' if");
ok($widget_rule >= 0 && $js_rule > $widget_rule,
	'the widget rule is tried before the generic .js rule');

# --- the widget host rides the core bundle ---------------------------------
my ($bundle) = $core =~ /our \@manager_bundle_files = qw\((.*?)\);/s;
ok(defined $bundle, 'the core bundle list is found');
my @entries = grep { length } split /\s+/, ($bundle // '');
my %at;
$at{ $entries[$_] } = $_ for 0 .. $#entries;
ok(defined $at{'/js/manager/widget_host.js'}, 'the widget host is a bundle entry');
ok(($at{'/js/manager/widget_host.js'} // -1) > ($at{'/js/manager/lazy.js'} // 1e9)
	&& ($at{'/js/manager/widget_host.js'} // 1e9) < ($at{'/js/manager/stored.js'} // -1),
	'it sits beside lazy.js and stored.js');

# --- the heartbeat applies widgets in place --------------------------------
like($reload, qr/widgets: moved\('widgets'\)/, 'the part comparison includes widgets');
like($reload, qr/jawnosWidgetsRefresh\(parts\.widgets\)/, 'a widgets move asks the host to refresh');
like($reload, qr/page\.widgets = parts\.widgets;/, 'the page remembers the new widgets part');
my $branch = index($reload, 'if (what.widgets)');
my $reload_branch = index($reload, 'if (what.js || what.shell) { jawnosUpdateQuietReload');
ok($branch >= 0 && $reload_branch > $branch, 'widgets are applied before the js/shell reload branch');
my $block = ($branch >= 0 && $reload_branch > $branch) ? substr($reload, $branch, $reload_branch - $branch) : '';
unlike($block, qr/jawnosUpdateQuietReload|location\.reload/,
	'a widget-only move does not call the reload path');

# --- runtime: the parts a static scan cannot prove -------------------------
# dispose really clears a listener/timer/observer and is idempotent; a failed
# import leaves the old instance; the import runs before destroy; refresh uses
# the one aggregate hash and one failure does not stop the others.
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

SKIP: {
	skip 'node is not installed', 1 unless $have_node;

	my $prelude = <<'JS';
import assert from 'node:assert/strict';
import { writeFileSync, unlinkSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

globalThis.__events = [];
globalThis.__seen_versions = [];
globalThis.__state_seen = [];
globalThis.__warns = [];
var cleared = [];
var next_id = 1;
globalThis.setInterval = function () { return next_id++; };
globalThis.clearInterval = function (id) { cleared.push('interval:' + id); };
globalThis.setTimeout = function () { return next_id++; };
globalThis.clearTimeout = function (id) { cleared.push('timeout:' + id); };
globalThis.requestAnimationFrame = function () { return next_id++; };
globalThis.cancelAnimationFrame = function (id) { cleared.push('raf:' + id); };
function jq(target) {
	return {
		on: function (type) { (target.__on = target.__on || []).push(type); },
		off: function (type) { (target.__off = target.__off || []).push(type); }
	};
}
globalThis.window = { jQuery: jq };
console.warn = function () { globalThis.__warns.push(Array.prototype.join.call(arguments, ' ')); };
JS

	my $tests = <<'JS';
var target = {
	add: [], remove: [],
	addEventListener: function (t) { this.add.push(t); },
	removeEventListener: function (t) { this.remove.push(t); }
};
var observer = { n: 0, disconnect: function () { this.n++; } };
var root = { tag: 'root' };
var ctx = jawnosWidgetCtx(root);
assert.equal(ctx.root, root, 'the ctx carries its root');
assert.equal(typeof ctx.$, 'function', 'the ctx exposes jQuery');

var hit = 0;
ctx.on(target, 'click', '.x', function () { hit++; });
ctx.listen(target, 'resize', function () {});
ctx.interval(function () {}, 5);
ctx.timeout(function () {}, 5);
ctx.raf(function () {});
ctx.observe(observer);
var signal = ctx.abort();
assert.ok(signal && typeof signal.aborted === 'boolean', 'abort() returns an AbortSignal');

ctx.dispose();
assert.deepEqual(target.__off, ['click'], 'ctx.on is unbound on dispose');
assert.ok(target.remove.indexOf('resize') >= 0, 'ctx.listen is removed on dispose');
assert.equal(cleared.filter(function (x) { return x.indexOf('interval:') === 0; }).length, 1, 'ctx.interval is cleared');
assert.equal(cleared.filter(function (x) { return x.indexOf('timeout:') === 0; }).length, 1, 'ctx.timeout is cleared');
assert.equal(cleared.filter(function (x) { return x.indexOf('raf:') === 0; }).length, 1, 'ctx.raf is cancelled');
assert.equal(observer.n, 1, 'ctx.observe is disconnected');
assert.equal(signal.aborted, true, 'dispose aborts the context signal');

var before = cleared.length;
ctx.dispose();
assert.equal(cleared.length, before, 'dispose is idempotent');

var bad = jawnosWidgetCtx({});
var boom = 0;
bad.observe({ disconnect: function () { boom++; throw new Error('boom'); } });
bad.interval(function () {}, 5);
var intervals_before = cleared.filter(function (x) { return x.indexOf('interval:') === 0; }).length;
assert.doesNotThrow(function () { bad.dispose(); }, 'a cleanup error does not escape dispose');
assert.equal(boom, 1);
assert.equal(cleared.filter(function (x) { return x.indexOf('interval:') === 0; }).length, intervals_before + 1,
	'one cleanup throwing does not skip the next');

var dir = mkdtempSync(join(tmpdir(), 'jawnos-widget-'));
function url_for(name) { return pathToFileURL(join(dir, name)).href; }
function put(name, body) { writeFileSync(join(dir, name), body); }

var SWAP_A = "globalThis.__events.push('import:a');\n" +
	"export function mount(root, ctx, props, state) {\n" +
	"\treturn { getState: function () { return 'state-a'; }, destroy: function () { globalThis.__events.push('destroy:a'); } };\n" +
	"}\n";
var SWAP_B = "globalThis.__events.push('import:b');\n" +
	"export function mount(root, ctx, props, state) {\n" +
	"\tglobalThis.__state_seen.push(state);\n" +
	"\treturn {};\n" +
	"}\n";
put('swap.mjs', SWAP_A);
await jawnosWidgetMount('swap', { id: 'swap' }, { url: url_for('swap.mjs'), version: '1', props: { p: 1 } });
assert.deepEqual(__events, ['import:a'], 'mount imports the module');

put('swap.mjs', SWAP_B);
var swapped = await jawnosWidgetSwap('swap', '2');
assert.deepEqual(__events, ['import:a', 'import:b', 'destroy:a'],
	'the new module is imported before the old instance is torn down');
assert.deepEqual(__state_seen, ['state-a'], 'the new module gets the captured state');
assert.equal(swapped, jawnos_widget_registry[0].instance, 'swap returns the new instance');
assert.equal(jawnosWidgetUnmount('swap'), 1, 'unmount removes the entry');
assert.equal(jawnos_widget_registry.length, 0, 'the registry is empty again');

put('gone.mjs', SWAP_B);
await jawnosWidgetMount('gone', { id: 'gone' }, { url: url_for('gone.mjs'), version: '1' });
var held = jawnos_widget_registry[0];
var held_instance = held.instance;
unlinkSync(join(dir, 'gone.mjs'));
var failed = false;
try { await jawnosWidgetSwap(held, '2'); }
catch (e) { failed = true; }
assert.ok(failed, 'a failed import rejects the swap');
assert.equal(held.instance, held_instance, 'the old instance is still in place after a failed import');
assert.equal(jawnos_widget_registry.length, 1, 'and the registry entry was not removed');
jawnosWidgetUnmount(held);

var WATCH = "globalThis.__seen_versions.push(new URL(import.meta.url).searchParams.get('v'));\n" +
	"export function mount() { return {}; }\n";
put('w1.mjs', WATCH);
put('w2.mjs', WATCH);
put('w3.mjs', WATCH);
await jawnosWidgetMount('w1', { id: 'r1' }, { url: url_for('w1.mjs'), version: 'old' });
await jawnosWidgetMount('w2', { id: 'r2' }, { url: url_for('w2.mjs'), version: 'old' });
await jawnosWidgetMount('w3', { id: 'r3' }, { url: url_for('w3.mjs'), version: 'old' });
unlinkSync(join(dir, 'w3.mjs'));
var moved = await jawnosWidgetsRefresh('AGG-HASH');
assert.equal(moved, 2, 'the good widgets swap even when one fails');
assert.equal(__seen_versions.filter(function (v) { return v === 'AGG-HASH'; }).length, 2,
	'every widget swaps on the same aggregate widgets hash');
assert.ok(__warns.some(function (w) { return w.indexOf('widget refresh failed: w3') >= 0; }),
	'a failed swap is logged, not thrown');
assert.equal(jawnos_widget_registry.length, 3, 'the failed widget stays mounted for the next beat');

rmSync(dir, { recursive: true, force: true });
console.log('widget-host harness: all assertions passed');
JS

	my ($fh, $file) = tempfile(SUFFIX => '.mjs', UNLINK => 1);
	print {$fh} $prelude, "\n", $host, "\n", $tests;
	close $fh;
	my $out = `$node "$file" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'the runtime harness passes: dispose, swap order, failed import, aggregate refresh');
}

done_testing();

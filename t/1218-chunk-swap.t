# tests-for: public/js/manager/widget_host.js public/js/manager/lazy.js public/js/manager/websocket/02_heartbeat_and_reload.js templates/layouts/manager.html.ep templates/printer/widget.html.ep lib/JawnOS/Domain/Generate.pm
# covers:    The classic half of the hot-swap contract. A chunk under
#            public/js/chunks/ registers a factory; the host fetches and
#            syntax-checks the new build BEFORE it tears the old instance down,
#            then injects the script and re-mounts the factory under the same
#            tracked ctx. `public/js/chunks/` is its own revision part, the
#            heartbeat swaps it in place, and the lazy loader sends chunk apps
#            through the host while every existing app keeps the raw script path.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
my $host     = read_file("$root/public/js/manager/widget_host.js");
my $lazy     = read_file("$root/public/js/manager/lazy.js");
my $reload   = read_file("$root/public/js/manager/websocket/02_heartbeat_and_reload.js");
my $generate = read_file("$root/lib/JawnOS/Domain/Generate.pm");
my $layout   = read_file("$root/templates/layouts/manager.html.ep");
my $widget   = read_file("$root/templates/printer/widget.html.ep");

# --- the classic API --------------------------------------------------------
like($host, qr/function jawnosChunkRegister\(name, factory\)/, 'a chunk registers a factory');
like($host, qr/function jawnosChunkMount\(name, url, version, root, props\)/, 'a chunk mounts on a root');
like($host, qr/function jawnosChunkSwap\(name, version\)/, 'a name swaps every root it is mounted on');
like($host, qr/function jawnosChunksRefresh\(version\)/, 'refresh swaps every mounted chunk');
like($host, qr/jawnos_chunk_factories\[name\] = factory;/, 'one factory per name, replaceable');

# --- the safe order: compile FIRST, tear the old instance down second -------
# JavaScript that has run cannot be unloaded, so the only protection against a
# bad build is to prove it parses while the old instance still runs.
my $classic_at = index($host, 'function jawnosChunkApply');
ok($classic_at >= 0, 'the shared mount/swap path is defined');
my $classic = $classic_at >= 0 ? substr($host, $classic_at) : '';

my $compile_at = index($classic, 'await jawnosChunkCompile(src);');
my $getstate_at = index($classic, 'old.instance.getState()');
my $destroy_at = index($classic, 'old.instance.destroy()');
my $dispose_at = index($classic, 'old.ctx.dispose();');
my $inject_at = index($classic, 'await jawnosChunkInject(src);');
my $mount_at = index($classic, 'factory.mount(root, ctx, props, state)');
ok($compile_at >= 0, 'the new build is fetched and compiled');
ok($getstate_at > $compile_at, 'state is captured only after the new build parses');
ok($destroy_at > $getstate_at, 'the old instance is destroyed after its state is captured');
ok($dispose_at > $destroy_at, 'the old tracked ctx is disposed after destroy');
ok($inject_at > $dispose_at, 'the new script is injected after the old instance is down');
ok($mount_at > $inject_at, 'the factory is mounted after the script runs');

like($host, qr/new Function\(text\);/, 'the fetch is compiled with new Function');
like($host, qr/function jawnosChunkVersioned\(url, version\)/,
	'a helper appends the cache-buster');
like($host, qr/url\.indexOf\('\?'\) < 0 \? '\?' : '&'\) \+ 'v='/,
	'it uses &v= when the route URL already has a query');
like($classic, qr/ctx\.dispose\(\);/, 'the classic mount disposes its own ctx when mount throws');

# --- public/js/chunks/ is its own revision part -----------------------------
like($generate, qr/my %ASSET_PART = \([^)]*\bchunks => 1/,
	'%ASSET_PART includes chunks, so an asset-only landing may move it');
like($generate, qr/my %part_canon = \([^)]*\bchunks => '',/,
	'the initial part list includes chunks');
my $gen_chunk_rule = index($generate, "\$part = 'chunks' if \$f =~ m{(^|/)public/js/chunks/}");
my $gen_js_rule = index($generate, "\$part = 'js' if");
ok($gen_chunk_rule >= 0, 'a public/js/chunks/ file is assigned to chunks');
ok($gen_js_rule > $gen_chunk_rule, 'the chunk rule is tried before the generic .js rule');
like($generate, qr/\$part = 'js' if \$part ne 'widgets' && \$part ne 'chunks'/,
	'and the .js rule cannot move it back to js');

# --- the heartbeat applies chunks in place ---------------------------------
like($reload, qr/chunks: moved\('chunks'\)/, 'the part comparison includes chunks');
like($reload, qr/jawnosChunksRefresh\(parts\.chunks\)/, 'a chunks move asks the host to refresh');
like($reload, qr/page\.chunks = parts\.chunks;/, 'the page remembers the new chunks part');
my $hb_chunks_at = index($reload, 'if (what.chunks)');
my $hb_reload_at = index($reload, 'if (what.js || what.shell) { jawnosUpdateQuietReload');
ok($hb_chunks_at >= 0 && $hb_reload_at > $hb_chunks_at,
	'the chunks branch is applied before the js/shell reload branch');
my $hb_block = ($hb_chunks_at >= 0 && $hb_reload_at > $hb_chunks_at)
	? substr($reload, $hb_chunks_at, $hb_reload_at - $hb_chunks_at) : '';
unlike($hb_block, qr/jawnosUpdateQuietReload|location\.reload/,
	'a chunk-only move does not call the reload path');
like($reload, qr/if \(what\.js \|\| what\.shell\) \{ jawnosUpdateQuietReload\(parts, version\); return; \}/,
	'js and shell still reload');

# --- the lazy loader routes chunk apps through the host --------------------
like($lazy, qr/function jawnosAppIsChunk\(app\)/, 'the loader can tell a chunk app');
like($lazy, qr/files\[i\]\.indexOf\('\/js\/chunks\/'\) !== 0/,
	'an app whose scripts are all under /js/chunks/ is a chunk app');
like($lazy, qr/jawnos_chunk_apps/, 'an explicit map can force the path for a mixed app');
like($lazy, qr/if \(jawnosAppIsChunk\(job\.app\) && typeof jawnosChunkMount === 'function'\)/,
	'the loader only uses the host when it is present');
like($lazy, qr/jawnosChunkMount\(job\.app, url, version, root, \{ app: job\.app \}\)/,
	'and hands the app, the route URL and the chunks hash to the host');
like($lazy, qr/script\.src = url;/, 'the raw path still injects a plain script for every other app');
like($lazy, qr/jawnos_loaded_scripts\[need\[i\]\] = 1;/,
	'the loaded-scripts bookkeeping still marks the chunk after it mounts');

# --- the lazy-app maps resolve in the jawn-web runtime ----------------------
# jawn-web keeps a top-level `var` in the global environment instead of on the
# window object, so lazy.js reads the bare identifier first and the templates
# expose the maps on window as well (job 00001152).
like($lazy, qr/typeof jawnos_app_scripts != 'undefined' && jawnos_app_scripts/,
	'the app scripts map is read from the bare identifier jawn-web exposes');
like($lazy, qr/jawnosWindowMap\('jawnos_app_scripts'\)/,
	'with the window property as a fallback');
like($lazy, qr/typeof jawnos_toggle_apps != 'undefined' && jawnos_toggle_apps/,
	'the toggle-app map is read the same way');
like($lazy, qr/typeof jawnos_app_entry != 'undefined' && jawnos_app_entry/,
	'the app-entry map is read the same way');
like($lazy, qr/typeof jawnos_page_parts != 'undefined' && jawnos_page_parts/,
	'the page-parts map is read the same way');
like($lazy, qr/typeof jawnos_chunk_apps != 'undefined' && jawnos_chunk_apps/,
	'the chunk-app map is read the same way');
like($layout, qr/window\.jawnos_app_scripts = jawnos_app_scripts;/,
	'the manager layout exposes the lazy-app scripts map on window');
like($layout, qr/window\.jawnos_app_entry = jawnos_app_entry;/,
	'the manager layout exposes the app-entry map on window');
like($layout, qr/window\.jawnos_toggle_apps = jawnos_toggle_apps;/,
	'the manager layout exposes the toggle-app map on window');
like($layout, qr/window\.jawnos_app_places = jawnos_app_places;/,
	'the manager layout exposes the app-places map on window');
like($layout, qr/window\.jawnos_page_parts = jawnos_page_parts;/,
	'the manager layout exposes the page-parts map on window');
like($widget, qr/window\.jawnos_app_scripts = jawnos_app_scripts;/,
	'the printer widget exposes the lazy-app scripts map on window');

# --- runtime: the ordering and lifecycle a static scan cannot prove --------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = ($node && -x $node) ? 1 : 0;

SKIP: {
	skip 'node is not installed', 1 unless $have_node;

	my $prelude = <<'JS';
import assert from 'node:assert/strict';

globalThis.__events = [];
globalThis.__cleared = [];
globalThis.__warns = [];
var next_id = 1;
globalThis.setInterval = function () { return next_id++; };
globalThis.clearInterval = function (id) { globalThis.__cleared.push('interval:' + id); };
globalThis.setTimeout = function () { return next_id++; };
globalThis.clearTimeout = function (id) { globalThis.__cleared.push('timeout:' + id); };
globalThis.requestAnimationFrame = function () { return next_id++; };
globalThis.cancelAnimationFrame = function (id) { globalThis.__cleared.push('raf:' + id); };
console.warn = function () { globalThis.__warns.push(Array.prototype.join.call(arguments, ' ')); };
console.error = function () { globalThis.__warns.push(Array.prototype.join.call(arguments, ' ')); };

globalThis.__texts = {};
globalThis.__fail_fetch = {};
globalThis.fetch = async function (url) {
	var raw = String(url);
	if (globalThis.__fail_fetch[raw]) { throw new Error('network: ' + raw); }
	if (!(raw in globalThis.__texts)) { throw new Error('no text for ' + raw); }
	return { ok: true, text: async function () { return globalThis.__texts[raw]; } };
};

function jq() {
	var api = {
		on: function () { return api; }, off: function () { return api; },
		trigger: function () {}, closest: function () { return api; },
		first: function () { return api; }, each: function () { return api; },
		one: function () { return api; }, length: 0
	};
	return api;
}
globalThis.window = { jQuery: jq, jawnos_app_scripts: {}, jawnos_app_entry: {}, jawnos_page_parts: {} };
globalThis.$ = function () { return jq(); };
globalThis.localStorage = { getItem: function () { return ''; } };

function runChunkText(text) {
	var fn = new Function('jawnosChunkRegister', text);
	fn(globalThis.jawnosChunkRegister);
}
globalThis.__injected = [];
globalThis.document = {
	body: { id: 'body' },
	documentElement: { id: 'html' },
	createElement: function (tag) {
		var el = { tagName: String(tag).toUpperCase(), src: '', async: false, onload: null, onerror: null };
		globalThis.__injected.push(el);
		return el;
	},
	head: {
		appendChild: function (el) {
			if (el && el.src) {
				var text = globalThis.__texts[el.src];
				if (globalThis.__fail_fetch[el.src] || text === undefined) {
					if (el.onerror) { el.onerror(); }
				}
				else {
					try { runChunkText(text); if (el.onload) { el.onload(); } }
					catch (e) { if (el.onerror) { el.onerror(); } }
				}
			}
			return el;
		}
	}
};
JS

	my $tests = <<'JS';
globalThis.jawnosChunkRegister = jawnosChunkRegister;

async function flush(n) {
	for (var i = 0; i < (n || 40); i++) { await Promise.resolve(); }
}

// --- mount: the script registers a factory and the host runs it
var A1 = "jawnosChunkRegister('a1', { mount: function (root, ctx, props, state) {\n" +
	"globalThis.__events.push('mount:' + (state || 'none'));\n" +
	"ctx.interval(function () {}, 5);\n" +
	"return { getState: function () { return 'state-1'; }, destroy: function () { globalThis.__events.push('destroy:a1'); } };\n" +
"} });";
globalThis.__texts['/chunks/a1.js?v=1'] = A1;
var rootA = { id: 'root-a' };
await jawnosChunkMount('a1', '/chunks/a1.js', '1', rootA, { p: 1 });
assert.equal(jawnos_chunk_registry.length, 1, 'a successful mount is recorded');
assert.deepEqual(globalThis.__events, ['mount:none'], 'the factory owns the bindings');

// --- a failed syntax check leaves the running instance alone
var held = jawnos_chunk_registry[0];
var held_instance = held.instance;
globalThis.__texts['/chunks/a1.js?v=2'] = 'function broken( {';
var rejected = false;
try { await jawnosChunkMount('a1', '/chunks/a1.js', '2', rootA, {}); }
catch (e) { rejected = true; }
assert.ok(rejected, 'a syntax error rejects the mount');
assert.equal(held.instance, held_instance, 'the old instance is still in place');
assert.deepEqual(globalThis.__events, ['mount:none'], 'destroy did not run before the check passed');

// --- a good swap destroys through destroy + ctx.dispose, then remounts
var A2 = "jawnosChunkRegister('a1', { mount: function (root, ctx, props, state) {\n" +
	"globalThis.__events.push('mount:' + (state || 'none'));\n" +
	"return { getState: function () { return 'state-2'; }, destroy: function () { globalThis.__events.push('destroy:a1:2'); } };\n" +
"} });";
globalThis.__texts['/chunks/a1.js?v=2'] = A2;
await jawnosChunkSwap('a1', '2');
assert.deepEqual(globalThis.__events, ['mount:none', 'destroy:a1', 'mount:state-1'],
	'the new factory gets the captured state after the old instance is destroyed');
assert.ok(globalThis.__cleared.indexOf('interval:1') >= 0,
	'the old context was disposed (its interval was cleared)');
assert.equal(jawnos_chunk_registry.length, 1, 'the swap replaces the entry, it does not add one');

// --- refresh isolates one chunk's failure
globalThis.__events.length = 0;
var R = "jawnosChunkRegister('{{name}}', { mount: function () { return {}; } });";
globalThis.__texts['/chunks/r1.js?v=1'] = R.replace('{{name}}', 'r1');
globalThis.__texts['/chunks/r2.js?v=1'] = R.replace('{{name}}', 'r2');
await jawnosChunkMount('r1', '/chunks/r1.js', '1', { id: 'r1' }, null);
await jawnosChunkMount('r2', '/chunks/r2.js', '1', { id: 'r2' }, null);
globalThis.__texts['/chunks/r1.js?v=2'] = R.replace('{{name}}', 'r1');
globalThis.__texts['/chunks/r2.js?v=2'] = R.replace('{{name}}', 'r2');
globalThis.__fail_fetch['/chunks/r2.js?v=2'] = true;
var moved = await jawnosChunksRefresh('2');
assert.equal(moved, 2, 'both good chunks swap (a1 carries over from the earlier test)');
assert.ok(globalThis.__warns.some(function (w) { return w.indexOf('chunk refresh failed: r2') >= 0; }),
	'a failed chunk is logged, not thrown');
assert.equal(jawnos_chunk_registry.filter(function (e) { return e.name === 'r2'; }).length, 1,
	'the failed chunk stays mounted for the next beat');

// --- the lazy loader: chunk apps through the host, others by raw script
globalThis.window.jawnos_app_scripts = {
	chunkapp: ['/js/chunks/chunkapp.js'],
	normalapp: ['/js/manager/normal.js'],
	mixed: ['/js/chunks/x.js', '/js/manager/y.js']
};
globalThis.window.jawnos_page_parts = { chunks: 'CHUNKS-H' };
assert.equal(jawnosAppIsChunk('chunkapp'), true, 'an all-chunks app is a chunk app');
assert.equal(jawnosAppIsChunk('normalapp'), false, 'a manager app is not');
assert.equal(jawnosAppIsChunk('mixed'), false, 'a mixed app is not guessed into the chunk path');
globalThis.window.jawnos_chunk_apps = { mixed: 1 };
assert.equal(jawnosAppIsChunk('mixed'), true, 'the explicit map can force a mixed app');

var mount_calls = [];
var real_chunk_mount = jawnosChunkMount;
jawnosChunkMount = function (name, url, version, root, props) {
	mount_calls.push({ name: name, url: url, version: version, root: root, props: props });
	return Promise.resolve({});
};

jawnos_loaded_scripts = {};
jawnos_load_busy = false;
jawnos_load_queue = [];
var chunk_cb = false;
jawnosLoadApp('chunkapp', function () { chunk_cb = true; });
await flush();
assert.equal(mount_calls.length, 1, 'a chunk app mounts through the host');
assert.equal(mount_calls[0].name, 'chunkapp');
assert.ok(mount_calls[0].url.indexOf('/js/manager/app.js?files=') === 0,
	'it keeps the existing chunk route as the URL');
assert.equal(mount_calls[0].version, 'CHUNKS-H', 'the host receives the page chunks hash');
assert.equal(chunk_cb, true, 'the app callback still runs');
assert.equal(jawnos_loaded_scripts['/js/chunks/chunkapp.js'], 1, 'the chunk is marked loaded');

var injected_before = globalThis.__injected.length;
globalThis.__texts['/js/manager/app.js?files=' + encodeURIComponent('/js/manager/normal.js')] = ';';
var normal_cb = false;
jawnosLoadApp('normalapp', function () { normal_cb = true; });
await flush();
assert.equal(mount_calls.length, 1, 'a normal app does not go through the chunk host');
assert.ok(globalThis.__injected.length > injected_before, 'a normal app injects a raw script');
assert.equal(normal_cb, true, 'the normal app still opens');

// two concurrent requests for one chunk mount it once
jawnos_loaded_scripts = {};
jawnos_load_busy = false;
jawnos_load_queue = [];
mount_calls.length = 0;
var callbacks = 0;
jawnosLoadApp('chunkapp', function () { callbacks++; });
jawnosLoadApp('chunkapp', function () { callbacks++; });
await flush();
assert.equal(mount_calls.length, 1, 'concurrent loads mount the chunk once');
assert.equal(callbacks, 2, 'both queued callbacks still run');

jawnosChunkMount = real_chunk_mount;
console.log('chunk-swap harness: all assertions passed');
JS

	my ($fh, $file) = tempfile(SUFFIX => '.mjs', UNLINK => 1);
	print {$fh} $prelude, "\n", $host, "\n", $lazy, "\n", $tests;
	close $fh;
	my $out = `$node "$file" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'the runtime harness passes: safe order, dispose, isolated refresh, loader routing');
}

done_testing();

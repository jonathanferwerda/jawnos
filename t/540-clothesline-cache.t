#!/usr/bin/perl
# tests-for: public/js/manager/desk.js public/js/manager/windows/00_store.js public/js/manager/windows/06_emerge.js public/js/manager/windows/07_prefetch.js public/js/universal.js public/js/manager/manager/08_handbook.js lib/JawnOS/Controller/manager_misc7.pm
# covers:    The desk keeps its clothesline rail in the one sealed windows
#            store, so a reload hangs the appointments the rail held before the
#            first rail poll; an open private grant reads and writes nothing and
#            a private place keeps its rail. The press preview runs the
#            appointment chron as its animation starts, and the clock walks the
#            preview's closed shadow so the times drawn in it are current.
#            Indexed Windows is one Misc choice per device: Off keeps and reads
#            no window at all, On open keeps one once it has been opened (the old
#            behaviour), and Everything also asks the house, at idle, for each
#            appointment on the clothesline or in the view so an app that has
#            never been opened already has a prediction. A bespoke app is left to
#            its own opener, the answer is sanitised like a capture, and the
#            prefetch is marked so the server mirrors it into no tab.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root      = repo_root();
my $desk      = js_source('public/js/manager/desk.js');
my $store     = js_source('public/js/manager/windows/00_store.js');
my $emerge    = js_source('public/js/manager/windows/06_emerge.js');
my $prefetch  = js_source('public/js/manager/windows/07_prefetch.js');
my $universal = read_file("$root/public/js/universal.js");
my $handbook  = js_source('public/js/manager/manager/08_handbook.js');
my $centre    = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");

# --- the rail's own record ---------------------------------------------------
like($desk, qr/var JAWNOS_CLOTHESLINE_CACHE_IDENTITY = 'clothesline_rail';/,
	'the rail has a reserved identity in the one sealed store');
like($desk, qr/var JAWNOS_CLOTHESLINE_CACHE_SAVE_WAIT = 2000;/,
	'and a debounce, so a burst of replies is one write');
like($desk, qr/function jawnosClotheslineCachePaint\(\)/,
	'the cache can paint the rail by name');
like($desk, qr/function jawnosClotheslineCacheRemember\(response\)/,
	'and a reply can be kept');
like($desk, qr/function jawnosClotheslineCacheWrite\(response\)/,
	'the write is its own step');
like($desk, qr/if \(typeof jawnosClotheslineCachePaint == 'function'\) \{ jawnosClotheslineCachePaint\(\); \}/,
	'deskShow asks for the cached rail before the poll answers');
like($desk, qr/if \(typeof jawnosClotheslineCacheRemember == 'function'\) \{ jawnosClotheslineCacheRemember\(response\); \}/,
	'and a fresh rail reply is kept');
like($desk, qr/jawnosWindowsGet\(JAWNOS_CLOTHESLINE_CACHE_IDENTITY\)/,
	'the paint reads the sealed store');
like($desk, qr/jawnosWindowsSave\(JAWNOS_CLOTHESLINE_CACHE_IDENTITY, \{/,
	'and the write goes through the store that seals and hashes');
like($desk, qr/if \(typeof jawnosWindowsPrune === 'function'\) \{ jawnosWindowsPrune\(\); \}/,
	'the rail is pruned after it is written');
unlike($desk, qr/localStorage\.setItem\([^)]*clothesline_rail/,
	'nothing of the rail is written to localStorage');

# --- the disk stays sealed and honest ---------------------------------------
like($desk, qr/if \(!jawnosWindowsPublicNow\(null, \{ allow_private_place: true \}\)\) \{ return false; \}/,
	'an open private grant refuses the read; a private place keeps its rail');
like($desk, qr/if \(!jawnosWindowsPublicNow\(null, \{ allow_private_place: true \}\)\) \{ return; \}/,
	'and the write follows the same rule');
like($desk, qr/if \(typeof wardrobe != 'undefined' && wardrobe && wardrobe\.length\) \{ return false; \}/,
	'a layout switch keeps the rail already hanging, not the stored one');
like($desk, qr/jawnosClotheslineCacheLive = 1;/,
	'a server reply stands the cache down at once');
like($desk, qr/if \(jawnosClotheslineCacheLive\) \{ return; \}/,
	'so a late cached paint cannot paint over it');
like($desk, qr/if \(flow_day instanceof Array && Number\(flow_day\[0\]\) <= now && now <= Number\(flow_day\[1\]\)/,
	'the day flow paints only while its own day still brackets now');
like($desk, qr/if \(typeof clotheslineHanger !== 'function'\) \{ return false; \}/,
	'a page with no rail painter paints nothing');

like($store, qr/\+ \(value\.clothesline \? JSON\.stringify\(value\.clothesline\)\.length : 0\)/,
	'the rail is counted against the store byte budget');
like($store, qr/if \(\(value\.view \|\| value\.clothesline\) && typeof value\.app != 'string'\) \{ row\.kind = 'view'; \}/,
	'the rail is a view, so a theme change does not reap it');

# --- the clock in the prediction --------------------------------------------
like($emerge, qr/jawnosWindowEmergeGhost = ghost;[\s\S]{0,400}if \(typeof appointment_chron == 'function'\) \{ appointment_chron\(\); \}/,
	'the appointment chron runs as the preview animation starts');
like($universal, qr/function jawnosChronRoots\(\)/,
	'the clock has a list of roots to paint');
like($universal, qr/document\.querySelectorAll\('\.jawnos_emerge_ghost'\)/,
	'one of them is the press preview on the desk');
like($universal, qr/if \(ghosts\[g\] && ghosts\[g\]\.jawnosEmergeScope\) \{ roots\.push\(ghosts\[g\]\.jawnosEmergeScope\); \}/,
	'through the scope the preview kept on its host, which a closed shadow hides');
like($universal, qr/\$\(roots\[r\]\)\.find\('\.since, \.time'\)\.each\(function\(i, el\) \{/,
	'the same clock selectors walk every root');
like($universal, qr/\tjawnosChronNodes = nodes;\n\treturn nodes;/,
	'and the walk still builds one cached list for the tick');

# --- Indexed Windows: the three modes ---------------------------------------
like($store, qr/var JAWNOS_WINDOWS_INDEX_DEFAULT = 'open';/,
	'the window index defaults to On open, the old behaviour');
like($store, qr/function jawnosWindowsIndexMode\(\)/,
	'the mode is read from the layout seed');
like($store, qr/if \(raw == 'off'\) \{ return 'off'; \}/,
	'off is honoured');
like($store, qr/if \(raw == 'all' \|\| raw == 'everything'\) \{ return 'all'; \}/,
	'everything is the all mode');
like($store, qr/function jawnosWindowsIndexModeApply\(value\)/,
	'the Misc switch applies without a reload');
like($store, qr/if \(typeof jawnosWindowsIndexChanged == 'function'\) \{ jawnosWindowsIndexChanged\(\); \}/,
	'and tells the idle scan');
like($store, qr/function jawnosWindowsShellCapture\(win\) \{\n\tif \(!jawnosWindowsIndexOn\(\)\) \{ return false; \}/,
	'off refuses a window capture');
like($store, qr/function jawnosWindowsShellCaptureSoon\(win, delay\) \{\n\tif \(!jawnosWindowsIndexOn\(\)\) \{ return false; \}/,
	'and the delayed capture a live push asks for');
like($store, qr/function jawnosWindowsShellRestore\(app, timestamp, v\) \{\n\tif \(!jawnosWindowsIndexOn\(\)\) \{ return false; \}/,
	'and the reload paint from a stored shell');

like($emerge, qr/function jawnosEmergePreviewSave\(record, el\) \{\n\tif \(typeof jawnosWindowsIndexOn == 'function' && !jawnosWindowsIndexOn\(\)\) \{ return Promise\.resolve\(\); \}/,
	'off writes no preview');
like($emerge, qr/function jawnosEmergePreviewLoad\(\) \{\n\tif \(typeof jawnosWindowsIndexOn == 'function' && !jawnosWindowsIndexOn\(\)\) \{ return; \}/,
	'and reads none at load');
like($emerge, qr/function jawnosEmergePreviewCapture\(win\) \{\n\tif \(typeof jawnosWindowsIndexOn == 'function' && !jawnosWindowsIndexOn\(\)\) \{ return false; \}/,
	'and keeps no picture of a settled window');
like($emerge, qr/function jawnosEmergePreviewBuild\(origin, host\) \{\n\tif \(typeof jawnosWindowsIndexOn == 'function' && !jawnosWindowsIndexOn\(\)\) \{ return false; \}/,
	'so a press draws the skeleton instead');
like($emerge, qr/function jawnosEmergePreviewSweep\(\) \{\n\tif \(typeof jawnosWindowsIndexOn == 'function' && !jawnosWindowsIndexOn\(\)\) \{ return false; \}/,
	'and the idle sweep asks for nothing');

# --- Everything: a prediction for an appointment never opened ---------------
like($prefetch, qr/var JAWNOS_WINDOWS_PREFETCH_WAIT = 350;/,
	'the idle scan spaces its requests');
like($prefetch, qr/var JAWNOS_WINDOWS_PREFETCH_RETRY = 600000;/,
	'and does not ask again for a failed app straight away');
like($prefetch, qr/function jawnosWindowsPrefetchCandidates\(\)/,
	'the candidates are the frontend\'s own list');
like($prefetch, qr/typeof appts != 'undefined' && appts/,
	'the view appointments are candidates');
like($prefetch, qr/typeof wardrobe != 'undefined' && wardrobe/,
	'and the clothesline garments');
like($prefetch, qr/function jawnosWindowsPrefetchEligible\(app\)/,
	'eligibility is its own question');
unlike($prefetch, qr/jawnos_builtin_apps/,
	'a canvas press asks for the same centre view, so no app is excluded by name');
like($prefetch, qr/jawnosEmergePreviews && jawnosEmergePreviews\[app\]/,
	'an app with a picture already is not asked for');
like($prefetch, qr/jawnosWindowsHasWindow\(jawnosWindowsIdentity\(app, \{\}\)\)/,
	'and neither is one whose window is standing');
like($prefetch, qr/url: '\/manager\/centre_view'/,
	'the real centre view is asked for');
like($prefetch, qr/source: 'prefetch', cached: 'no'/,
	'marked as the browser\'s own idle warm, and forced past the server template cache');
like($centre, qr/cached => \$c->param\('cached'\)/,
	'the centre view honours the no-cache request');
like($prefetch, qr/jawnosEmergePreviewSanitize\(node\)/,
	'the answer is cleaned exactly as a capture is');
like($prefetch, qr/jawnosEmergePreviewKeep\(real_app, node, html, theme, at, header\)/,
	'the picture joins the press memory map with its header');
like($prefetch, qr/jawnosEmergePreviewSave\(\{ app: real_app, html: html, header: header, at: at, theme: theme \}, node\)/,
	'and the sealed store keeps the strip beside the picture');
like($prefetch, qr/jawnosEmergePreviewHeaderHtml\(node\)/,
	'a timer answer supplies the strip it was drawn with');
like($prefetch, qr/function jawnosWindowsIndexChanged\(\)/,
	'the switch stops or starts the scan');
like($prefetch, qr/var jawnosWindowsPrefetchStale = \{\};/,
	'a new appointment can mark an app\'s picture stale');
like($prefetch, qr/function jawnosWindowsPreviewStale\(app, stamp\)/,
	'the stale hook is callable by name');
like($prefetch, qr/if \(stamp && at && Number\(stamp\) <= at\) \{ return false; \}/,
	'a header older than the picture does not force a request');
like($prefetch, qr/if \(!stale && held && held\.header !== undefined\) \{ return false; \}/,
	'a picture whose strip is settled keeps the app out, and an unsettled one is asked for again');
like($prefetch, qr/if \(!jawnosWindowsPrefetchStale\[app\] && row && row\.preview && row\.header !== undefined/,
	'and a stored record with no settled header does not stop the fresh request');
like($prefetch, qr/delete jawnosWindowsPrefetchStale\[real_app\];/,
	'the fresh answer clears the mark');
like($emerge, qr/delete jawnosWindowsPrefetchStale\[app\];/,
	'and a live capture clears it too');
like($emerge, qr/function jawnosEmergePreviewThemeReset\(\) \{\s*var theme = jawnosEmergeThemeNow\(\);/,
	'the theme reset reads the stable base first');
like($emerge, qr/if \(held && !stale\) \{ return; \}/,
	'and keeps the pictures when only the room moved');
like($emerge, qr/jawnosEmergeThemeBase\(jawnosEmergePreviews\[app\]\.theme\)/,
	'comparing each held picture through the base projection');
like($prefetch, qr/if \(mode == 'off'\) \{[\s\S]{0,220}jawnosEmergePreviews = \{\};/,
	'off drops the parsed pictures');
like($prefetch, qr/if \(mode == 'all'\) \{ jawnosWindowsPrefetchStart\(\); \}/,
	'everything starts asking');

like($handbook, qr/if \(typeof jawnosWindowsPrefetchStart == 'function'\) \{ jawnosWindowsPrefetchStart\(\); \}/,
	'the main view starts the scan after it is drawn');
like($desk, qr/if \(typeof jawnosWindowsPrefetchStart == 'function'\) \{ jawnosWindowsPrefetchStart\(\); \}/,
	'and so does the desk rail');

like($centre, qr/my \$view_source = \$c->param\('source'\) \/\/ '';/, 
	'a missing view source is the empty string');
like($centre, qr/\$view_source ne 'prefetch'/,
	'a prefetch is mirrored into no tab');

# --- the mode and the idle scan, played in a bare context -------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the mode and the scan', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');
let failures = 0;
function check(label, ok) { if (!ok) { failures++; console.log('FAIL ' + label); } }
const body = { attrs: {}, getAttribute: function (n) { return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null; } };
function el(attrs) {
	return {
		nodeType: 1,
		attrs: attrs || {},
		outerHTML: '<div></div>',
		getAttribute: function (n) { return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null; },
		getAttributeNames: function () { return Object.keys(this.attrs); },
		removeAttribute: function (n) { delete this.attrs[n]; },
		setAttribute: function (n, v) { this.attrs[n] = v; },
		querySelectorAll: function () { return []; }
	};
}
const parsed = { firstElementChild: null };
const requests = [];
const kept = [];
const saved = [];
const sanitized = [];
let changes = 0;
function jq() { return { 0: null, length: 0, each: function () { return this; }, find: function () { return this; } }; }
jq.ajax = function (opts) { requests.push(opts); };
const sandbox = {
	$: jq,
	document: {
		body: body,
		createElement: function () {
			return { set innerHTML(v) { this.firstElementChild = parsed.firstElementChild; } };
		}
	},
	window: null,
	setTimeout: setTimeout,
	clearTimeout: clearTimeout,
	console: console
};
sandbox.window = sandbox;
const ctx = vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), ctx, { filename: '00_store.js' });

// The store, the public rule and the preview keepers are stubs here: this is
// the policy of the scan, not the disk.
ctx.jawnos_bar_settings = { indexed_windows: 'open' };
ctx.JAWNOS_EMERGE_PREVIEW_BYTES = 1500000;
ctx.jawnosWindowsGet = function () { return Promise.resolve(ctx.__store_row || null); };
ctx.jawnosWindowsPublicNow = function (node) {
	if (body.attrs['data-private-mode'] === 'yes') { return false; }
	if (node && node.attrs && (node.attrs['data-private'] === 'yes' || node.attrs['data-private-mode'] === 'yes')) { return false; }
	return true;
};
ctx.jawnosWindowsHasWindow = function (id) { return id === 'Open|||'; };
ctx.jawnosWindowsIndexChanged = function () { changes++; };
ctx.jawnosEmergeThemeNow = function () { return 'theme1'; };
ctx.jawnosEmergePreviewSanitize = function (n) { sanitized.push(n); return n; };
ctx.jawnosEmergePreviewHeaderHtml = function (n) { return (n && n.attrs && n.attrs.app === 'Coffee') ? '<div class="appointment_header_background">H</div>' : ''; };
ctx.jawnosEmergePreviewKeep = function (app, node, html, theme, at, header) { kept.push({ app: app, node: node, html: html, theme: theme, at: at, header: header }); };
ctx.jawnosEmergePreviewSave = function (record, node) { saved.push(record); return Promise.resolve(true); };
ctx.jawnosEmergePreviewPrune = function () {};
ctx.jpReport = function () { return []; };
ctx.jawnosWindowTimestamp = function () { return 777; };
ctx.appts = { Coffee: {}, Denied: {}, mail: {}, Done: {}, Open: {} };
ctx.wardrobe = [{ app: 'Water' }];
ctx.jawnosEmergePreviews = { Done: { node: el({}), html: 'x', header: '<div class="appointment_header_background"></div>', at: 1, theme: 'theme1' } };
vm.runInContext(fs.readFileSync(process.argv[3], 'utf8'), ctx, { filename: '07_prefetch.js' });
ctx.jawnosWindowsIndexChanged = function () { changes++; };

const tick = function () { return new Promise(function (r) { setTimeout(r, 0); }); };

(async function () {
	// the three modes
	check('the default is on open', ctx.jawnosWindowsIndexMode() === 'open');
	ctx.jawnosWindowsIndexModeApply('off');
	check('off reads as off', ctx.jawnosWindowsIndexMode() === 'off');
	check('and stops the index', ctx.jawnosWindowsIndexOn() === false);
	check('off tells the scan once', changes === 1);
	ctx.jawnosWindowsIndexModeApply('everything');
	check('everything reads as all', ctx.jawnosWindowsIndexMode() === 'all');
	check('and the index is on', ctx.jawnosWindowsIndexOn() === true && ctx.jawnosWindowsIndexAll() === true);
	ctx.jawnosWindowsIndexModeApply('bogus');
	check('an unknown value falls back to on open', ctx.jawnosWindowsIndexMode() === 'open');

	// the candidate list is the frontend's own
	const names = ctx.jawnosWindowsPrefetchCandidates();
	check('the view apps are candidates', names.indexOf('Coffee') >= 0);
	check('the clothesline is a candidate', names.indexOf('Water') >= 0);
	check('a __specs row is not', names.indexOf('__specs') < 0);
	check('a denial is not eligible', ctx.jawnosWindowsPrefetchEligible('Denied') === false);
	check('a built-in appointment is a candidate too', ctx.jawnosWindowsPrefetchEligible('mail') === true);
	check('an app with a picture is not eligible', ctx.jawnosWindowsPrefetchEligible('Done') === false);
	check('an open window is not eligible', ctx.jawnosWindowsPrefetchEligible('Open') === false);
	check('a plain appointment is eligible', ctx.jawnosWindowsPrefetchEligible('Coffee') === true);

	// Everything asks for the first missing window, once
	ctx.jawnos_bar_settings.indexed_windows = 'all';
	ctx.__store_row = null;
	check('the scan starts', ctx.jawnosWindowsPrefetchStart() === true);
	check('a second start waits for the first', ctx.jawnosWindowsPrefetchStart() === false);
	await tick();
	check('the centre view is asked for', requests.length === 1 && requests[0].url === '/manager/centre_view');
	check('and marked as a prefetch', /"source":"prefetch"/.test(requests[0].data.app) && requests[0].data.source === 'prefetch');
	check('the fresh render is forced', requests[0].data.cached === 'no');

	// the answer becomes the next press's picture
	parsed.firstElementChild = el({ app: 'Coffee' });
	requests[0].success('<div class="wind" app="Coffee"></div>');
	check('the picture is cleaned', sanitized.length === 1);
	check('it joins the memory map', kept.length === 1 && kept[0].app === 'Coffee' && kept[0].theme === 'theme1');
	check('and carries its header', kept[0].header === '<div class="appointment_header_background">H</div>');
	check('and the sealed store', saved.length === 1 && saved[0].app === 'Coffee');
	check('the header is kept beside the picture', saved[0].header === '<div class="appointment_header_background">H</div>');

	// a denial or a private window is never a picture
	parsed.firstElementChild = el({ app: 'Denied' });
	check('a denial is not kept', ctx.jawnosWindowsPrefetchTake('Coffee', '<div></div>') === false && kept.length === 1);
	parsed.firstElementChild = el({ app: 'Coffee', 'data-private': 'yes' });
	check('a private app is not kept', ctx.jawnosWindowsPrefetchTake('Coffee', '<div></div>') === false && kept.length === 1);

	// a stored picture for this theme is not asked for again
	if (ctx.jawnosWindowsPrefetchTimer) { clearTimeout(ctx.jawnosWindowsPrefetchTimer); ctx.jawnosWindowsPrefetchTimer = null; }
	ctx.jawnosWindowsPrefetchTried = {};
	ctx.__store_row = { preview: 'x', header: '<div></div>', theme: 'theme1' };
	requests.length = 0;
	ctx.jawnosWindowsPrefetchStart();
	await tick();
	check('a complete picture already on disk is not re-requested', requests.length === 0);

	// a new appointment asks for that app again, even with a picture held
	if (ctx.jawnosWindowsPrefetchTimer) { clearTimeout(ctx.jawnosWindowsPrefetchTimer); ctx.jawnosWindowsPrefetchTimer = null; }
	ctx.jawnosWindowsPrefetchBusy = false;
	ctx.jawnosWindowsPrefetchTried = {};
	ctx.__store_row = { preview: 'x', header: '<div></div>', theme: 'theme1' };
	ctx.jawnosEmergePreviews.Coffee = { node: el({}), html: 'x', header: '<div></div>', at: 1, theme: 'theme1' };
	check('a complete picture keeps the app out', ctx.jawnosWindowsPrefetchEligible('Coffee') === false);
	ctx.jawnosEmergePreviews.Coffee = { node: el({}), html: 'x', at: 1, theme: 'theme1' };
	check('a picture with no header is asked for again', ctx.jawnosWindowsPrefetchEligible('Coffee') === true);
	ctx.jawnosEmergePreviews.Coffee = { node: el({}), html: 'x', header: '<div></div>', at: 1, theme: 'theme1' };
	check('an open window is never marked stale', ctx.jawnosWindowsPreviewStale('Open') === false);
	requests.length = 0;
	check('a new appointment takes the app again', ctx.jawnosWindowsPreviewStale('Coffee') === true);
	delete ctx.jawnosWindowsPrefetchTried.Coffee;
	check('a stale app is eligible despite its picture', ctx.jawnosWindowsPrefetchEligible('Coffee') === true);
	await tick();
	check('a stale app is asked for despite the stored picture', requests.length === 1);
	parsed.firstElementChild = el({ app: 'Coffee' });
	requests[0].success('<div></div>');
	check('the fresh answer clears the stale mark', !ctx.jawnosWindowsPrefetchStale.Coffee);
	ctx.jawnos_bar_settings.indexed_windows = 'all';
	var pic_at = Date.now();
	ctx.jawnosEmergePreviews.Coffee = { node: el({}), html: 'x', header: '<div></div>', at: pic_at, theme: 'theme1' };
	check('a header older than the picture does not refresh it', ctx.jawnosWindowsPreviewStale('Coffee', pic_at - 1000) === false);
	ctx.jawnos_bar_settings.indexed_windows = 'open';
	ctx.jawnosEmergePreviews.Coffee = { node: el({}), html: 'x', header: '<div></div>', at: 1, theme: 'theme1' };
	check('on open keeps the last picture', ctx.jawnosWindowsPreviewStale('Coffee') === false);

	if (ctx.jawnosWindowsPrefetchTimer) { clearTimeout(ctx.jawnosWindowsPrefetchTimer); }
	process.exit(failures ? 1 : 0);
})();
JS
	close $fh;

	my $out = `$node "$harness" "$root/public/js/manager/windows/00_store.js" "$root/public/js/manager/windows/07_prefetch.js" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'the three modes and the idle scan behave in a bare context');
}

done_testing();

# tests-for: public/js/manager/manager/05_start_menu.js
# covers:    the start-menu open path's cross-file helpers are typeof-guarded:
#            startMenuRender (XHR success) and startMenuShowShipped (XHR error
#            fallback) both call taskbar.js's jawnosStartMenuPlace, and
#            startMenuRender also calls the chunk/windows helpers
#            assistantIconInitializer and taskbarDisplayer. A missing helper was
#            reported as a non-callable value at startMenuRender on the QA box
#            (job 00001034); lazy.js installs the app-entry stubs as functions
#            (lazy.js:308-319), so the guards keep a half-loaded bundle from
#            aborting the menu open.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $src = read_file("$root/public/js/manager/manager/05_start_menu.js");

# the function text, up to the next top-level closing brace line
my ($render) = $src =~ /(^function startMenuRender\(html, st\) \{.*?^\})/ms;
my ($shipped) = $src =~ /(^function startMenuShowShipped\(st, focus_on_open\) \{.*?^\})/ms;
ok(defined $render, 'startMenuRender is defined in 05_start_menu.js');
ok(defined $shipped, 'startMenuShowShipped is defined in 05_start_menu.js');

like($render, qr/typeof jawnosStartMenuPlace == 'function'\) \{ jawnosStartMenuPlace\(\); \}/,
	'startMenuRender guards the taskbar.js placer before calling it');
like($shipped, qr/typeof jawnosStartMenuPlace == 'function'\) \{ jawnosStartMenuPlace\(\); \}/,
	'startMenuShowShipped guards the taskbar.js placer before calling it');
unlike($src, qr/(?<!typeof )[^\n]*^\s*jawnosStartMenuPlace\(\);/m,
	'no unguarded jawnosStartMenuPlace() call remains');

like($render, qr/typeof assistantIconInitializer == 'function'\) \{ assistantIconInitializer\(\); \}/,
	'startMenuRender guards the lazily loaded assistant icon helper');
like($render, qr/typeof taskbarDisplayer == 'function'\) \{ taskbarDisplayer\(\); \}/,
	'startMenuRender guards the windows.js taskbar helper');

like($src, qr/url: '\/manager\/start_menu'/, 'startMenuToggle still fetches /manager/start_menu');
like($src, qr/error: function\(\) \{.*?startMenuShowShipped\(st, focus_on_open\);/s,
	'a failed start-menu fetch still falls back to the shipped panel');

# lazy.js keeps its stubs callable (a non-function stub would be the "value is not
# callable" at startMenuRender, job 00001034)
my $lazy = read_file("$root/public/js/manager/lazy.js");
like($lazy, qr/var stub = function \(\) \{/, 'lazy.js installs app-entry stubs as functions');

# job 00001110: start-menu open cost (3.66 s dispatch) -- listify uses one cached
# row template (clone per icon), labels and keys are precomputed, the sort reads
# the cached label via direct getAttribute instead of jQuery queries per compare,
# and the view builds one key map instead of scanning every row per favourite or
# recent key.
my ($listify) = $src =~ /(^function startMenuListify\(\) \{.*?^\})/ms;
my ($sort) = $src =~ /(^function startMenuSort\(main\) \{.*?^\})/ms;
like($listify, qr/template_el\.cloneNode\(true\)/, 'listify clones one cached row template per icon natively');
like($listify, qr/main_el\.querySelectorAll\('img'\)/, 'listify walks the icons natively');
like($listify, qr/open_el\.insertBefore\(img_el, open_el\.firstChild\)/, 'listify prepends the icon into the row natively');
like($listify, qr/clear_el\.setAttribute\('aria-label'/, 'listify writes the clear label natively');
unlike($listify, qr/\$\('<div class="start_menu_item"><\/div>'\)/, 'listify no longer parses a fresh row HTML string per icon');
unlike($listify, qr/\$\('<button type="button" class="start_menu_item_open/, 'listify no longer parses per-icon button HTML');
like($listify, qr/data-start-menu-label/, 'listify precomputes the row label attribute');
like($listify, qr/document\.createDocumentFragment\(\)/, 'listify appends rows through one fragment');
unlike($listify, qr/startMenuSort\(main\);/, 'listify leaves the single sort to startMenuView');
like($sort, qr/keyed\[i\] = \{ el: el, label: String\(label\)\.toLowerCase\(\) \}/, 'sort precomputes each row label once');
like($sort, qr/getAttribute\('data-start-menu-label'\)/, 'sort reads the cached label with getAttribute');
like($src, qr/var by_key = \{\};/, 'startMenuView builds one row-key map');
like($src, qr/var found = by_key\[key\];/, 'favourites and recent lookups use the row-key map');
unlike($src, qr/all_group\.find\('\.start_menu_item'\)\.filter\(function \(\) \{\s*return startMenuRowKey/, 'no per-key full row scan remains');
like($src, qr/if \(!wanted\[app\]\) \{ return; \}/, 'hide-private only queries the hidden app ids');
like($src, qr/data-start-menu-label/, 'startMenuNativeSync sets the cached row label too');

# job 00001163: startMenuFavouritePaint was ~2.4 s of a start-menu open (59 rows
# x ~5 jQuery/DOM writes plus startMenuFavourites() re-read per row). It now reads
# the favourites list once, walks the rows natively and writes only changed
# values through raw DOM calls.
my ($favpaint) = $src =~ /(^function startMenuFavouritePaint\(\) \{.*?^\})/ms;
ok(defined $favpaint, 'startMenuFavouritePaint is defined in 05_start_menu.js');
like($favpaint, qr/var favs = startMenuFavourites\(\);/, 'favouritePaint reads the favourites list once per paint');
like($favpaint, qr/var favset = \{\};/, 'and builds a set for the row loop');
unlike($favpaint, qr/startMenuFavouriteHas\(/, 'no per-row favourites attribute read remains');
like($favpaint, qr/document\.querySelectorAll\('\.start_menu_all_group \.start_menu_item'\)/, 'favouritePaint walks the rows natively');
unlike($favpaint, qr/\$\('\.start_menu_all_group \.start_menu_item'\)\.each/, 'no jQuery each over the rows remains');
like($favpaint, qr/if \(star\.textContent !== text\) \{ star\.textContent = text; \}/, 'the star text is compared and written natively');
like($favpaint, qr/star\.setAttribute\('aria-pressed', pressed\)/, 'the star attributes are written natively only when changed');

# job 00001135 remainder: the view's favourite/recent copies and display sweeps
my ($view) = $src =~ /(^function startMenuView\(\) \{.*?^\})/ms;
my ($copyrow) = $src =~ /(^function startMenuCopyRow\(found, key, group_el, with_recent_clear\) \{.*?^\})/ms;
my ($dispset) = $src =~ /(^function startMenuDisplaySet\(el, shown\) \{.*?^\})/ms;
ok(defined $view && defined $copyrow && defined $dispset, 'the view copy and display helpers are defined');
like($copyrow, qr/found\.cloneNode\(true\)/, 'favourite/recent copies clone the row natively');
like($copyrow, qr/removeChild\(drops\[j\]\)/, 'the copy drops its controls with native removeChild');
like($copyrow, qr/img\.setAttribute\('data-start-menu-target', key\)/, 'the copy sets the target key natively');
unlike($view, qr/\$\.each\(startMenuFavourites\(\),/, 'favourites copies no longer use jQuery each');
unlike($view, qr/\$\.each\(startMenuRecent\(\),/, 'recent copies no longer use jQuery each');
like($view, qr/startMenuCopyRow\(found, key, favourite_group_el, false\)/, 'favourite copies call the native helper');
like($view, qr/startMenuCopyRow\(found, key, recent_group_el, true\)/, 'recent copies call the native helper');
like($view, qr/startMenuDisplaySet\(all_clears\[aci\], false\)/, 'the 59 recent-clear buttons are hidden natively only when changed');
like($dispset, qr/if \(shown === !hidden\) \{ return; \}/, 'a display write is skipped when the state already matches');

my $node = (grep { -x $_ } map { "$_/node" } split /:/, ($ENV{PATH} || ''))[0];
SKIP: {
	skip 'node is needed to play the favourite paint budget', 7 unless $node;
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/function startMenuFavouritePaint\(\) \{[\s\S]*?\n\}/);
if (!m) { console.log('FAIL missing startMenuFavouritePaint'); process.exit(1); }
let bad = 0;
function check(ok, name) { if (!ok) { bad++; console.log('FAIL ' + name); } }
let writes = 0, jqCalls = 0, rowCalls = 0;
const stars = [];
const rows = [];
for (let i = 0; i < 60; i++) {
	const star = { _text: '☆', classes: {}, attrs: {} };
	Object.defineProperty(star, 'textContent', { get() { return star._text; }, set(v) { writes++; star._text = v; } });
	star.classList = {
		contains(c) { return !!star.classes[c]; },
		toggle(c, on) { writes++; if (on) { star.classes[c] = true; } else { delete star.classes[c]; } return !!on; }
	};
	star.getAttribute = function (n) { return Object.prototype.hasOwnProperty.call(star.attrs, n) ? star.attrs[n] : null; };
	star.setAttribute = function (n, v) { writes++; star.attrs[n] = String(v); };
	stars.push(star);
	rows.push({
		key: 'k' + i,
		getAttribute: function (n) { return n === 'data-start-menu-key' ? this.key : ''; },
		querySelector: function (sel) { return sel === '.start_menu_favourite_toggle' ? star : null; }
	});
}
global.document = { querySelectorAll: function (sel) { rowCalls++; check(sel === '.start_menu_all_group .start_menu_item', 'native row selector'); return rows; } };
function $(x) { jqCalls++; return { get: function () { return []; }, find: function () { return { first: function () { return []; } }; } }; }
function startMenuFavouriteLabels() { return { add: 'Add to favourites', remove: 'Remove from favourites' }; }
function startMenuFavourites() { return ['k0', 'k3', 'k59']; }
function startMenuRowKey() { throw new Error('row key fallback should not run when data-start-menu-key exists'); }
eval(m[0]);
startMenuFavouritePaint();
const firstWrites = writes;
check(jqCalls === 0, 'the native path makes no jQuery calls');
check(firstWrites > 0 && firstWrites < 400, 'the first paint writes changed values only');
check(stars[0].textContent === '★' && stars[0].classes.is_favourite === true && stars[0].attrs['aria-pressed'] === 'true', 'a favourite row paints its star and pressed state');
check(stars[1].textContent === '☆' && !stars[1].classes.is_favourite && stars[1].attrs['aria-pressed'] === 'false', 'a non-favourite row paints the empty star');
check(stars[0].attrs['aria-label'] === 'Remove from favourites' && stars[1].attrs['aria-label'] === 'Add to favourites', 'labels follow the favourite state');
writes = 0;
startMenuFavouritePaint();
check(writes === 0, 'a repeat paint writes nothing when nothing changed');
console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/manager/manager/05_start_menu.js 2>&1`;
	is($? >> 8, 0, 'favouritePaint over 60 rows uses native calls and writes only changes');
}

done_testing();

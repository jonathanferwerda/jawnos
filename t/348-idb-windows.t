# tests-for: public/js/manager/windows/ public/js/manager/windows.js public/js/manager/websocket/01_message_handler.js public/js/universal/03_unlock_requests_media_locks.js public/js/universal/02_settings_ajax_hidden.js public/js/manager/marker/04_stage.js lib/JawnOS/Manager/Part22.pm templates/layouts/manager.html.ep
# covers:    The window store is one encrypted IndexedDB database. A private place keeps public app windows; a private app, a live private grant and a media app with a fingerprint-unlocked album are refused. The build is not in the scope, a theme change reaps the shells, and the disk store is bounded by its fifty-megabyte ceiling.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

# A reload waits on the manager's render queue for every open window. The desk's
# own copy is kept in an encrypted store now, and painted before the server is
# asked; the server's render still replaces it. These pins are what make the
# store safe and useful: one database, sealed payloads, no private app on the
# disk, and a restore path that cannot overwrite a newer render.

my $root = repo_root();
my $store = js_source('public/js/manager/windows/00_store.js');
my $emerge = js_source('public/js/manager/windows/06_emerge.js');
my $storage = js_source('public/js/manager/windows/01_storage.js');
my $prefetch = js_source('public/js/manager/windows/07_prefetch.js');
my $windows = js_source('public/js/manager/windows.js');
my $websocket = js_source('public/js/manager/websocket/01_message_handler.js');
my $unlock = read_file("$root/public/js/universal/03_unlock_requests_media_locks.js");
my $settings = read_file("$root/public/js/universal/02_settings_ajax_hidden.js");
my $marker = read_file("$root/public/js/manager/marker/04_stage.js");
my $manager = manager_source();
my $layout = read_file("$root/templates/layouts/manager.html.ep");

# --- one store, sealed ------------------------------------------------------

like($store, qr/JAWNOS_WINDOWS_DB\s*=\s*'jawnos_windows'/, 'the one store is jawnos_windows');
like($store, qr/name:\s*'AES-GCM'/, 'payloads are sealed with AES-GCM');
like($store, qr/generateKey\(\s*\{\s*name:\s*'AES-GCM'[^}]*\}\s*,\s*false\s*,\s*\[\s*'encrypt'\s*,\s*'decrypt'\s*\]\s*\)/,
	'the key is non-extractable, so a copied database cannot be opened');
like($store, qr/crypto\.subtle\.digest\(\s*'SHA-256'/, 'the record key is a hash, so the store does not name its apps');
like($store, qr/objectStore\(JAWNOS_WINDOWS_STORE\)\.put\(row\)/, 'the store writes the sealed row');
unlike($store, qr/localStorage\.(?:setItem|getItem)\([^)]*shell/,
	'no window markup is written to localStorage');
like($store, qr/k:\s*k,\s*iv:\s*sealed\.iv,\s*ct:\s*sealed\.ct/,
	'the row carries only the hash, the IV and the ciphertext');

# --- private apps, grants and media unlocks are never written --------------

like($store, qr/data-private/, 'the capture reads the server private mark');
like($store, qr/function jawnosWindowsPublicNow/, 'the public check decides what may be written');
like($store, qr/allow_private_place/, 'a window capture opts into a private place');
like($store, qr/!allow_private_place && body\.getAttribute\('data-private-place'\) === 'yes'/, 'a caller without the opt still refuses a private place');
like($store, qr/body\.getAttribute\('data-private-mode'\) === 'yes'/, 'a live private grant still refuses');
like($store, qr/el\.getAttribute\('data-private'\) === 'yes'/, 'a private app still refuses');
like($store, qr/\[unlock\]/, 'a fingerprint-unlocked media app still refuses');
like($store, qr/jawnosWindowsPublicNow\(el, \{ allow_private_place: true \}\)/, 'the shell capture keeps a private place');
like($store, qr/jawnosWindowsDelete\(jawnosWindowsIdentityOf\(el\)\)/, 'a refused shell is removed');
like($emerge, qr/function jawnosEmergePreviewSave\(record, el\) \{.*?jawnosWindowsPublicNow\(el, \{ allow_private_place: true \}\)/s,
	'the preview keeps a private place but refuses a private app or media grant');
like($emerge, qr/jawnosWindowsDelete\(jawnosWindowsIdentity\(record\.app, \{\}\)\)/, 'a refused preview is removed');
like($emerge, qr/delete jawnosEmergePreviews\[app\]/, 'a refused picture never becomes the next press');
like($emerge, qr/!app \|\| app == 'Denied'/, 'a denial is not kept as a picture');
like($manager, qr/my \$private_mode_attr = &subs::private_revealed\(\)/,
	'only a live grant marks the window, not a private place');
like($manager, qr/\$private_attr \. \$private_mode_attr/, 'the mark is on the .wind the capture reads');
like($layout, qr/data-private-place="yes"/, 'the page carries the private place');
like($layout, qr/data-private-mode="yes"/, 'and the grant state at load');
like($unlock, qr/setAttribute\('data-private-mode', 'yes'\)/, 'a grant opening turns private mode on at once');
like($unlock, qr/removeAttribute\('data-private-mode'\)/, 'and closing it turns the store back on');
like($unlock, qr/\$\('\.wind'\)\.removeAttr\('data-private-mode'\)/, 'and clears the mark from windows rendered under it');
like($store, qr/\.lockdown_window/, 'a lockdown window is not kept');
like($store, qr/#denial_window/, 'a denial is not kept');
like($store, qr/hasClass\('lockdown'\)/, 'a capture and a restore both refuse a lockdown');
like($manager, qr/my \$private_attr = \(\$app ne 'Denied' && &subs::app_private_now\(\$app\)\)/,
	'the server marks a private app window and only a private one');
like($manager, qr/\$window_instance_attr \. \$private_attr \. \$private_mode_attr \. \$place_screen/,
	'the private marks are on the .wind the capture reads');

# --- a reload paints first --------------------------------------------------

like($storage, qr/jawnosWindowsShellRestore\(i, timestamp, v\)/,
	'a restore asks the store for its shell');
like($storage, qr/if \(\$\('#window_' \+ timestamp\)\.length\) \{ return; \}/,
	'a standing shell keeps its slot when the render fails');
like($store, qr/v\.type != 'window'/, 'only a restore paints a stored shell, not a fresh press');
like($store, qr/saved\[app\]/, 'and only for a window in this desk\'s own saved set');
like($store, qr/\$\('#window_' \+ timestamp\)\.hide\(\)/, 'a minimised restore does not flash open');
like($store, qr/jawnosWindowsHasWindow\(identity\)/, 'a shell never replaces a window that is already there');
like($store, qr/\.split\(from\)\.join\(to\)/, 'the stored stamp is moved to the new window');
like($store, qr/windowMaker\(jawnosWindowsShellMark\(jawnosWindowsRestamp/,
	'the stored shell is marked and goes through windowMaker, so piles and slots still apply');
like($store, qr/jawnosWindowsShellSanitize\(node, app\)/, 'a stored shell is stripped of live sources before it is kept');
like($store, qr/indexOf\('ui-'\) === 0/, 'a stored shell drops the jQuery UI runtime classes');
like($store, qr/jawnosWindowsSave\(identity, \{ shell: html, ts: stamp, app: app/, 'the capture writes the shell, its stamp and its app');

# --- the title bar asks for the app's picture, not the captured bytes --------
# A shell is the whole window, the title bar icon included. A snapshot main_image
# is a data URI too large for the shell, and a path's /file_open URL is stamped at
# the moment the window was drawn. The sanitizer used to blank the first and keep
# the second, so a restore could draw no picture (and then capture that blank
# again) or the one from before the person changed it. Both captures keep the
# launcher's small route instead, which answers with the current picture.
like($store, qr/function jawnosWindowsIconSrc\(app\)/, 'a stored icon names the launcher route');
like($store, qr/function jawnosIconRetryAttach\(img\)/, 'a blank thumbnail placeholder is retried');
like($store, qr/JAWNOS_ICON_RETRY_MAX = 3/, 'the icon retry is bounded');
like($store, qr/'retry=' \+ tries/, 'the retry carries a fresh query so the browser asks again');
like($store, qr/jawnosIconRetryScan\(restored\[0\]\)/, 'a restored shell watches its icon');
like($windows, qr/jawnosIconRetryScan\(\$\(destination\)\[0\]\)/, 'the taskbar watches the tiles it builds');
like($windows, qr/jawnosIconRetryScan\(document\.getElementById\(window_id\)\)/, 'a new window watches its title bar icon');
like($emerge, qr/jawnosIconRetryScan\(node\)/, 'the opening preview watches its icon too');
like($store, qr/jawnosWindowsShellSanitize\(node, app\)/, 'the shell capture tells the sanitizer whose icon it keeps');
like($store, qr{/\^window_icon_/}, 'only the title bar icon is replaced with the current picture');
like($store, qr/restored\.find\('\.window_icon_holder img'\)\.first\(\)\.attr\('src', stored_icon\)/, 'a restore repairs the blank an older shell carried');
like($emerge, qr/jawnosEmergePreviewSanitize\(node, app\)/, 'the press picture names the app whose icon it keeps');
like($emerge, qr/jawnosEmergePreviewSanitize\(child, app\)/, 'and the recursive pass keeps the title bar icon as the route');

# --- a set or a delete repaints the open title bars at once ------------------
my $repaint = qr/if \(setting === 'main_image' && typeof jawnosWindowIconUpdate == 'function'\) \{ jawnosWindowIconUpdate\(app\); \}/;
my $repaint_calls = () = $settings =~ /$repaint/g;
is($repaint_calls, 2, 'the shared setter and deleter both ask for the repaint');
like($settings, qr/url: '\/manager\/setting_setter'[\s\S]{0,500}jawnosWindowIconUpdate\(app\)/,
	'the setter repaints after the write lands');
like($marker, qr/say_it\('saved the app icon!'\);\s*if \(typeof jawnosWindowIconUpdate == 'function'\) \{ jawnosWindowIconUpdate\(app\); \}/,
	'Marker repaints the app it drew an icon for');
like($store, qr/function jawnosWindowIconUpdate\(app\)/, 'the window bundle owns the repaint');
like($store, qr/src \+= '&v=' \+ Date\.now\(\);/, 'a fresh stamp beats the icon route cache');
like($store, qr/img\.window_icon/, 'main_icon_maker pictures repaint too (title bar, menu rows, notices, clock)');
like($store, qr/\.manager_search_result img\.manager_search_icon/, 'search rows repaint');
like($store, qr/img\.window_toggle_icon/, 'taskbar tiles repaint');
like($store, qr/\.taskbar_app_pin img\.taskbar_app_pin_icon/, 'and taskbar pins');
like($store, qr/\.desk_app img/, 'desk shortcuts repaint');
like($store, qr/img\.dock_window/, 'dock window faces repaint');
like($store, qr/img\.dock_app/, 'and dock app faces');
like($store, qr/app_switcher_icon/, 'the Alt+Tab cells repaint');

# --- a live update is written back ------------------------------------------

like($websocket, qr/jawnosWindowsShellCaptureSoon\(\$/, 'a pushed header writes its window back');
like($websocket, qr/data\['type'\] == 'clothesline'/, 'a pushed clothesline redraws the rail');
like($windows, qr/jawnosWindowsShellCaptureSoon\(wind_el/, 'a re-rendered window writes itself back');
like($windows, qr/jawnosWindowsShellCaptureSoon\(\$\('#' \+ window_id\), 1500\)/, 'an appended window is kept even with the motions off');
like($emerge, qr/jawnosWindowsShellCapture\(win\)/, 'the settle/close/sweep capture also keeps the shell');
like($emerge, qr/return jawnosWindowsSave\(jawnosWindowsIdentity\(record\.app, \{\}\)/, 'the press preview shares the one store');
like($emerge, qr/var header_html = \(record\.header !== undefined\) \? String\(record\.header \|\| ''\) : jawnosEmergePreviewHeaderHtml\(el\);/,
	'the header strip is written beside the picture');
like($emerge, qr/return jawnosWindowsSave\(jawnosWindowsIdentity\(record\.app, \{\}\), \{[\s\S]{0,220}header: header_html/s,
	'and handed to the store with the picture');
like($emerge, qr/function jawnosEmergePreviewHeaderApply\(node, header_html\)/,
	'and a prediction can take the kept strip when its own picture has none');
like($store, qr/\+ \(String\(value\.header \|\| ''\)\)\.length/,
	'that strip counts against the store byte budget');
like($store, qr/strip\.css\('min-height', '40px'\)/,
	'a restored shell keeps the strip reserved inline');
like($store, qr/restored_walkman\.before\(restored_blank\)/,
	'and a shell with no strip gets a blank one before the transport row');
like($store, qr/function jawnosWindowsScopeCompatible\(old_scope, new_scope\)/,
	'an empty person label is the same machine, not another session');
like($store, qr/jawnosWindowsScopeCompatible\(meta\.scope, scope\)/,
	'and the ready check uses it instead of wiping');
like($store, qr/restamp=/, 'a compatible label is re-stamped to the current one');
like($store, qr/function jawnosWindowsDiag\(msg\)/,
	'the store reports a scope change to the browser error list');
like($store, qr/jawnosWindowsDiag\('wipe scope=' \+ scope/,
	'a wipe names the scope it kept and the one it wants');
like($store, qr/jawnosWindowsDiag\('reap wanted=' \+ wanted/,
	'and a reap names the wanted base and the dropped count');
like($emerge, qr/jawnosWindowsDiag\('preview-load rows=' \+ rows\.length/,
	'the load reports the rows it found');
like($emerge, qr/jawnosWindowsDiag\('reset base=' \+ theme/,
	'and a theme push reports what it kept');
like($store, qr/function jawnosWindowsThemeBase\(theme\)/,
	'a stored theme projects onto the stable base');
like($store, qr/data-theme-base-sig/,
	'and the shell reads the base the layout seeds');
like($store, qr/jawnosWindowsThemeBase\(row\.theme\) === wanted/,
	'the reap compares bases, so a running appointment does not delete the store');
like($layout, qr/data-theme-base-sig="<%= \$desk->\{'theme_base_sig'\} %>"/,
	'the page carries the stable base beside the live signature');
like($emerge, qr/row\.preview/, 'the reload reads the preview from the shared record');
unlike($emerge, qr/indexedDB\.open\(|jawn_emerge/, 'the old plaintext preview store is gone');
like($store, qr/deleteDatabase\('jawn_emerge'\)/, 'the old plaintext store is removed once');

# --- the scope and the split ------------------------------------------------

like($layout, qr/jawnos_session_scope/, 'the page names the person for the store scope');
like($layout, qr/encode_json\(\$c->session\('name'\) \|\| ''\)/, 'the scope is a JSON string, so a name cannot break the script');
unlike($store, qr/window\.jawnos_version/, 'the store scope no longer names the build, so an update keeps the shells');
like($store, qr/return machine \+ '\|' \+ person;/, 'the scope is the machine and the person');
like($windows, qr/00_store\.js/, 'the split manifest names the new part');

# --- a theme change reaps; the byte budget bounds the disk -------------------

like($store, qr/function jawnosWindowsReapTheme\(theme\)/, 'a theme change reaps the window records');
like($store, qr/if \(typeof value\.theme == 'string'\) \{ row\.theme = value\.theme; \}/, 'the row keeps its theme for the reap');
like($store, qr/row\.kind = 'view'/, 'and the timeline view is named so the reap leaves it alone');
like($store, qr/if \(held <= JAWNOS_WINDOWS_MAX_BYTES\) \{ continue; \}/, 'the disk store is held to the fifty megabytes');
like($emerge, qr/jawnosWindowsReapTheme\(theme\)/, 'the preview load reaps another theme before it reads');
like($emerge, qr/loaded >= JAWNOS_EMERGE_PREVIEW_APPS/, 'the memory map loads the newest desk of apps');

# --- the policy played in a bare context ------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the store policy', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');

let failures = 0;
function check(name, ok) {
	if (!ok) { failures++; console.log('not ok: ' + name); }
}

function el(attrs, children) {
	return {
		nodeType: 1,
		attrs: attrs || {},
		children: children || [],
		getAttribute: function (n) {
			return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null;
		},
		setAttribute: function (n, v) { this.attrs[n] = String(v); },
		removeAttribute: function (n) { delete this.attrs[n]; }
	};
}
function coll(nodes) {
	const list = Array.prototype.slice.call(nodes || []);
	const out = {
		length: list.length,
		find: function (sel) {
			const found = [];
			if (sel === '[unlock]') {
				const walk = function (node) {
					if (node && node.getAttribute && node.getAttribute('unlock') !== null) { found.push(node); }
					const kids = (node && node.children) || [];
					for (let i = 0; i < kids.length; i++) { walk(kids[i]); }
				};
				for (let i = 0; i < list.length; i++) { walk(list[i]); }
			}
			return coll(found);
		},
		each: function (fn) {
			for (let i = 0; i < list.length; i++) {
				if (fn.call(list[i], i, list[i]) === false) { break; }
			}
			return out;
		},
		attr: function (n) {
			return list[0] && list[0].getAttribute ? list[0].getAttribute(n) : undefined;
		}
	};
	for (let i = 0; i < list.length; i++) { out[i] = list[i]; }
	return out;
}
function jq(value) { return coll([value]); }

const body = el({});
const sandbox = {
	$: jq,
	document: { body: body },
	window: null,
	crypto: globalThis.crypto,
	TextEncoder: TextEncoder,
	TextDecoder: TextDecoder,
	setTimeout: function (fn) { fn(); },
	console: console
};
sandbox.window = sandbox;
const ctx = vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), ctx, { filename: '00_store.js' });

const pub = ctx.jawnosWindowsPublicNow;
const scope = ctx.jawnosWindowsScope;
const allow = { allow_private_place: true };

// A private place is the safest place for an app window, but the timeline
// view keeps the older strict rule and a live grant/private app/media album
// still refuses.
body.attrs = { 'data-private-place': 'yes' };
check('a private place refuses the timeline', pub() === false);
check('a private place keeps an app window', pub(el({ app: 'configure' }), allow) === true);
body.attrs = { 'data-private-place': 'yes', 'data-private-mode': 'yes' };
check('a live private grant refuses a window', pub(el({ app: 'configure' }), allow) === false);
body.attrs = { 'data-private-place': 'yes' };
check('a private app refuses', pub(el({ app: 'secret', 'data-private': 'yes' }), allow) === false);
check('a window marked private mode refuses', pub(el({ app: 'configure', 'data-private-mode': 'yes' }), allow) === false);
check('an unlocked gallery refuses', pub(el({ app: 'gallery' }, [el({ unlock: 'token' })]) , allow) === false);
check('a locked gallery is kept', pub(el({ app: 'gallery' }, [el({ unlock: '' })]), allow) === true);
check('an unlocked media root refuses in any app', pub(el({ app: 'configure' }, [el({ unlock: 'token' })]), allow) === false);

// A running appointment moves the room; the base still names the dressing.
const base_green = ctx.jawnosWindowsThemeBase('#101812|cartoon_dark|contrast|32|classic|Courier New, monospace|0px|#3ee37c');
const base_amber = ctx.jawnosWindowsThemeBase('#17110a|cartoon_dark|contrast|32|classic|Courier New, monospace|0px|#ffb000');
check('a paint and accent change projects to the same base', base_green === base_amber);
check('the base keeps face, glyphs, pointer, material, face and corner', base_green === 'base|dark|cartoon_dark|contrast|32|classic|Courier New, monospace|0px');
check('a light face is a different base', ctx.jawnosWindowsThemeBase('#ffffff|cartoon_dark|contrast|32|classic|Courier New, monospace|0px|#ffb000') !== base_green);
check('a different icon set is a different base', ctx.jawnosWindowsThemeBase('#17110a|handdrawn|contrast|32|classic|Courier New, monospace|0px|#ffb000') !== base_amber);
check('a base signature is already its own projection', ctx.jawnosWindowsThemeBase(base_green) === base_green);

// The build left the scope so an update keeps the predictions.
sandbox.signatorial = 'machine';
sandbox.jawnos_session_scope = 'person';
sandbox.jawnos_version = '0.1.9999';
check('the scope is the machine and the person', scope() === 'machine|person');
check('an empty person label is the same machine', ctx.jawnosWindowsScopeCompatible('machine|', 'machine|desktop') === true);
check('and the reverse', ctx.jawnosWindowsScopeCompatible('machine|desktop', 'machine|') === true);
check('two different people are still refused', ctx.jawnosWindowsScopeCompatible('machine|alice', 'machine|bob') === false);
check('a different machine is still refused', ctx.jawnosWindowsScopeCompatible('a|', 'b|') === false);
check('the same label is a match', ctx.jawnosWindowsScopeCompatible('machine|desktop', 'machine|desktop') === true);
check('the build is not in the scope', scope().indexOf('0.1.9999') < 0);

// The title bar icon in a kept shell is the app's main_image. A snapshot is a
// data URI too large to keep, and the shell used to store it as a blank that
// every later capture copied again. The launcher route is the stable URL.
check('an app icon URL is the launcher route', ctx.jawnosWindowsIconSrc('my app') === '/apps/icon?app=my%20app');
check('a denial has no icon URL', ctx.jawnosWindowsIconSrc('Denied') === '');

function img(id, src) {
	return {
		nodeType: 1,
		tagName: 'IMG',
		id: id,
		attrs: { id: id, src: src },
		children: [],
		getAttribute: function (n) {
			return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null;
		},
		setAttribute: function (n, v) { this.attrs[n] = String(v); },
		removeAttribute: function (n) { delete this.attrs[n]; }
	};
}
const photo = 'data:image/png;base64,' + ('A'.repeat(9000));
const title_icon = img('window_icon_1', photo);
const content_photo = img('content_picture', photo);
const wind = {
	nodeType: 1,
	tagName: 'DIV',
	attrs: { app: 'programming' },
	children: [title_icon, content_photo],
	getAttribute: function (n) {
		return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null;
	},
	removeChild: function (child) {
		const at = this.children.indexOf(child);
		if (at >= 0) { this.children.splice(at, 1); }
	}
};
ctx.jawnosWindowsShellSanitize(wind, 'programming');
check('a snapshot title bar icon becomes the launcher route', title_icon.attrs.src === '/apps/icon?app=programming');
check('a snapshot elsewhere in the window is still blanked', content_photo.attrs.src !== photo && content_photo.attrs.src.indexOf('R0lGOD') > 0);

// Setting a main image repaints every open surface at once, with a fresh stamp
// so the icon route's one-minute cache cannot keep the old picture. The same
// picture may be drawn by main_icon_maker (title bar, start menu, search) and by
// the launcher's own rows (taskbar, desk, dock); each is keyed by its app.
function fake_icon(owner, via_container) {
	return {
		src: 'old',
		owner: owner,
		attr: function (n, v) {
			if (n === 'src' && v !== undefined) { this.src = String(v); return this; }
			if (n === 'src') { return this.src; }
			if (n === 'app' && !via_container) { return this.owner; }
			return undefined;
		},
		closest: function () { return { attr: function (n) { return n === 'app' ? owner : undefined; } }; }
	};
}
const title_img = fake_icon('programming', false);
const search_icon = fake_icon('programming', true);
const other_icon = fake_icon('other', false);
sandbox.$ = function (sel) {
	if (sel && sel.attr) { return sel; }
	var list = [];
	if (sel === 'img.window_icon') { list = [title_img, other_icon]; }
	else if (sel === '.manager_search_result img.manager_search_icon') { list = [search_icon]; }
	return { each: function (fn) { for (var i = 0; i < list.length; i++) { fn.call(list[i]); } } };
};
const repainted = ctx.jawnosWindowIconUpdate('programming');
check('an image change repaints the title bar and the search row', repainted === 2
	&& /^\/apps\/icon\?app=programming&v=\d+$/.test(title_img.src)
	&& /^\/apps\/icon\?app=programming&v=\d+$/.test(search_icon.src));
check('and a different app is untouched', ctx.jawnosWindowIconUpdate('other') === 1
	&& other_icon.src !== 'old'
	&& /^\/apps\/icon\?app=programming&v=/.test(title_img.src));

// A window/taskbar icon answered with the 1x1 placeholder is asked again.
function retry_img(src, naturalWidth, cls, id) {
	var node = {
		nodeType: 1, tagName: 'IMG', id: id || 'window_icon_9', className: cls || 'window_icon tiny_thumb',
		complete: true, naturalWidth: naturalWidth, isConnected: true,
		attrs: { src: src }, listeners: {},
		getAttribute: function (n) { return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null; },
		setAttribute: function (n, v) { this.attrs[n] = String(v); },
		addEventListener: function (n, fn) { this.listeners[n] = fn; }
	};
	Object.defineProperty(node, 'src', {
		get: function () { return this.attrs.src; },
		set: function (v) { this.attrs.src = String(v); }
	});
	return node;
}
const blank_icon = retry_img('/file_open?file=%2Fp%2Fx.jpg.enc&thumb=ya', 1);
check('a placeholder icon is watched and retried', ctx.jawnosIconRetryAttach(blank_icon) === true
	&& /&retry=1_\d+$/.test(blank_icon.attrs.src));
const good_icon = retry_img('/file_open?file=%2Fp%2Fx.jpg.enc&thumb=ya', 40);
ctx.jawnosIconRetryAttach(good_icon);
check('a real icon is left alone', good_icon.attrs.src === '/file_open?file=%2Fp%2Fx.jpg.enc&thumb=ya');
check('an unrelated picture is not watched', ctx.jawnosIconRetryAttach(retry_img('/x.png', 1, 'content_photo', 'photo_1')) === false);

process.exit(failures ? 1 : 0);
JS
	close $fh;

	my $out = `$node "$harness" "$root/public/js/manager/windows/00_store.js" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'the private-place, app, grant, media and scope rules hold in a bare context');
}

# --- a written appointment refreshes the picture -----------------------------
like($websocket, qr/if \(typeof jawnosWindowsPreviewStale == 'function'\) \{ jawnosWindowsPreviewStale\(data\['app'\], header_stamp\); \}/,
	'a header push marks the app\'s prediction stale');
like($websocket, qr/jawnosWindowsPreviewStale\(app, caught_up_stamp\); \}/,
	'a resync marks every app it catches up');
like($websocket, qr/jawnosWindowsPreviewStale\(merged_app\); \}/,
	'a merged appts frame marks each app stale');
like($websocket, qr/jawnosApptsMergeTimer = setTimeout\(calculator, 250\);/,
	'and asks for the view that frame replaced');
like($websocket, qr/if \(typeof jawnosWindowsPrefetchStart == 'function'\) \{ jawnosWindowsPrefetchStart\(\); \}/,
	'a new clothesline reaches the idle scan');

# --- an appointment's header is a record's own, kept whole -------------------
# The window the desk keeps (shell, press picture) and the live strip a push
# replaces are the same appointment's header. A strip-less payload is not a
# header, and a strip-less appointment is a moment, not a record: any of the
# three would leave the transport row riding right under the title bar when
# the desk next paints the window from the disk.
like($websocket, qr/if \(!\/\(appointment_header_background\)\/\.test\(html\)\) \{ return Number\(timestamp \|\| 0\); \}/,
	'a header payload with no strip is refused, and keeps the live one');
like($websocket, qr/incoming = box\.querySelector\('\.appointment_header_background'\)/,
	'the refusal reads the payload\'s own strip wrapper');
like($store, qr/stripless_appointment = function \(node\)/,
	'the shell capture names the appointment that lost its header');
like($store, qr/if \(stripless_appointment\(node\)\) \{ return false; \}/,
	'and a strip-less shell is not written: the last good record stays');
like($emerge, qr/try \{ appointment = node\.querySelector\('\.appointment'\); \} catch \(e\)/,
	'the press picture checks its appointment the same way');
like($emerge, qr/if \(!strip_check\) \{ return false; \}/,
	'and a strip-less picture does not overwrite the one the desk holds');


# --- a header push updates the prediction's own record ----------------------
# The press-time picture is kept per app, and its strip is kept beside it. A
# relayed write or a merge updates the header without re-rendering the window,
# so the push must write that strip into the record even when the app has no
# open window; the live window's shell alone is not enough.
like($websocket, qr/if \(!header\.length\) \{[\s\S]{0,600}jawnosEmergePreviewHeaderUpdate\(app, html, incoming_stamp\)/,
	'a header push with no open window still writes the press picture');
like($websocket, qr/jawnosWindowsShellCaptureSoon\([\s\S]{0,300}jawnosEmergePreviewHeaderUpdate\(app, html, incoming_stamp\)/,
	'an open window writes both the shell and the picture');
like($emerge, qr/function jawnosEmergePreviewHeaderUpdate\(app, header_html, stamp\)/,
	'the picture update is its own step');
like($emerge, qr/header: String\(header_html\)/,
	'it patches the kept strip beside the picture');
like($emerge, qr/if \(!value \|\| \(!value\.preview && !value\.shell\)\) \{ return false; \}/,
	'and patches every record the desk keeps - a shell or a picture - never inventing one');
like($emerge, qr/if \(String\(value\.header \|\| ''\) === String\(header_html\)\) \{ return false; \}/,
	'an unchanged strip is not written again');
like($emerge, qr/if \(stored && at && at < stored\) \{ return false; \}/,
	'an older header loses to the strip already on the disk');
like($emerge, qr/value\.shell = jawnosWindowsShellHeaderInsert\(value\.shell, String\(header_html\)\);/,
	'the stored shell wears the new strip too, so a reload does not paint the old one');
like($emerge, qr/function jawnosWindowsShellHeaderInsert\(shell, header_html\)/,
	'a strip-less legacy shell gets the strip inserted');
like($emerge, qr/return shell\.replace\([^;]*function \(match\) \{ return header_html \+ match; \}\);/,
	'before the transport row, as a function replacement so a literal dollar survives');
like($emerge, qr/var jawnosWindowsStoredHeaders = Object\.create\(null\);/,
	'the desk rosters the stored windows and the header stamp each wears');
like($emerge, qr/function jawnosWindowsRosterNames\(limit, skip\)/,
	'the roster names the least recently checked first');
like($emerge, qr/jawnosWindowsMarkStored\(rec\.app, jawnosEmergeRecordHeaderStamp\(rec\)\)/,
	'a load rosters every shell or picture under the current theme');
like($emerge, qr/if \(\/data-private="yes"\|data-private-mode="yes"\/\.test\(String\(rec\.shell \|\| ''\) \+ String\(rec\.preview \|\| ''\)\)\) \{ continue; \}/,
	'and never rosters a record marked private');
like($emerge, qr/jawnosWindowsRosterForget\(app\);/,
	'a private app is dropped from the roster when its window is captured or saved');
like($store, qr/var keep_header = row\.header \? String\(row\.header\) : '';/,
	'a restore paints the stored header when the shell has none or an older one');
like($store, qr/jawnosEmergePreviewHeaderApply\(restored\[0\], keep_header\);/,
	'using the same insert/replace the prediction uses');
like($emerge, qr/!jawnosWindowsPublicNow\(null, \{ allow_private_place: true \}\)/,
	'a live private grant writes no strip');
like($windows, qr/jawnosEmergePreviewHeaderUpdate\(app, incoming_header\.outerHTML, rendered_stamp\)/,
	'an opened window writes the header it was rendered with');
like($store, qr/function jawnosWindowsSave\(identity, patch, guard\)/,
	'the store lets a patch refuse itself inside the write chain');
like($store, qr/if \(typeof guard == 'function' && !guard\(value\)\) \{ return false; \}/,
	'and the guard runs against the record as it stands');
unlike($emerge, qr/var empty = !header \|\| !has_row;/,
	'the prediction no longer keeps an older strip just because it has a row');
like($emerge, qr/header\.parentNode\.replaceChild\(incoming, header\)/,
	'it replaces the picture\'s strip with the kept one');

# --- a prefetched picture is dressed like a window --------------------------
# The idle prefetch parses a server render, and a server render has not run its
# own window script: .window_contents is not yet lifted clear of the title bar.
# A picture built from that markup put the appointment header under the bar,
# leaving the transport row as the first visible row. A captured copy already
# wears the padding, so the fit writes the same value there.
like($emerge, qr/function jawnosEmergePreviewWindowFit\(node\)/,
	'a picture parsed from server markup is dressed like a window');
like($emerge, qr/node = snapshot\.node\.cloneNode\(true\);[\s\S]{0,500}jawnosEmergePreviewWindowFit\(node\);[\s\S]{0,400}jawnosEmergePreviewHeaderApply/,
	'the prediction lifts the contents clear of the title bar before the header is applied');
like($emerge, qr/jawnosEmergePreviewParse\(row\.preview\);\s*\n\s*if \(node\) \{ jawnosEmergePreviewWindowFit\(node\); \}/,
	'a picture read back from the disk is dressed the same way');
like($prefetch, qr/if \(typeof jawnosEmergePreviewWindowFit == 'function'\) \{ jawnosEmergePreviewWindowFit\(node\); \}\s*\n\s*jawnosEmergePreviewSanitize\(node\);/,
	'and the idle prefetch dresses the answer before it keeps it');

SKIP: {
	skip 'node is needed to play the header update', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');
let failures = 0;
function check(name, ok) { if (!ok) { failures++; console.log('not ok: ' + name); } }
const saves = [];
let indexed = true;
const sandbox = {
	Promise: Promise, Math: Math, Number: Number, String: String, Date: Date,
	setTimeout: setTimeout, clearTimeout: clearTimeout, console: console,
	document: { body: null, createElement: null }
};
sandbox.window = sandbox;
const ctx = vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), ctx, { filename: '06_emerge.js' });
ctx.jawnosWindowsIndexOn = function () { return indexed; };
ctx.jawnosWindowsIdentity = function (app) { return app + '||'; };
ctx.jawnosWindowsSave = function (identity, patch, guard) {
	saves.push({ identity: identity, patch: patch, guard: guard });
	return Promise.resolve(true);
};
ctx.jawnosEmergePreviews = {
	Coffee: { html: 'x', header: '<div class="appointment_header_background" last_update="100"></div>', at: 1, theme: 't' }
};
const newer = '<div class="appointment_header_background" last_update="200">H</div>';
(async function () {
	await ctx.jawnosEmergePreviewHeaderUpdate('Coffee', newer, 200);
	check('the picture is updated in memory', ctx.jawnosEmergePreviews.Coffee.header.indexOf('>H<') >= 0);
	check('the record is written', saves.length === 1 && saves[0].patch.app === 'Coffee');
	check('with the new strip', saves[0].patch.header === newer);
	const guard = saves[0].guard;
	check('a newer push is accepted', guard({ preview: 'x', header: '<div class="appointment_header_background" last_update="100"></div>' }) === true);
	check('an older push is refused', guard({ preview: 'x', header: '<div class="appointment_header_background" last_update="300"></div>' }) === false);
	check('a record with no picture or shell is refused', guard({ header: newer }) === false);
	check('an unchanged strip is not written', guard({ preview: 'x', header: newer }) === false);
	const shell_rec = { shell: '<div class="appointment"><div class="appointment_header_background" last_update="100">old</div><span class="walkman_controls"></span></div>' };
	check('a shell-only record is patched', guard(shell_rec) === true);
	check('and its stored strip is the new one', shell_rec.shell.indexOf('last_update="200"') >= 0 && shell_rec.shell.indexOf('old') < 0);
	check('while the rest of the shell stays', shell_rec.shell.indexOf('walkman_controls') >= 0);
	const bare_rec = { shell: '<div class="appointment"><span class="walkman_controls"></span></div>', header: '<div class="appointment_header_background" last_update="100"></div>' };
	check('a strip-less legacy shell is accepted', guard(bare_rec) === true);
	check('and the strip is inserted before the transport row', /appointment_header_background[\s\S]*walkman_controls/.test(bare_rec.shell));
	check('a literal dollar in the header survives the insert', ctx.jawnosWindowsShellHeaderInsert('<div class="appointment"><span class="walkman_controls"></span></div>', '<div class="appointment_header_background">$1</div>').indexOf('$1') >= 0);
	ctx.jawnosEmergePreviews.Coffee.header = '<div class="appointment_header_background" last_update="300"></div>';
	await ctx.jawnosEmergePreviewHeaderUpdate('Coffee', newer, 200);
	check('an older push does not replace the newer memory strip', ctx.jawnosEmergePreviews.Coffee.header.indexOf('300') >= 0);
	// a server render is not dressed until its window script runs; the picture
	// must wear the same title-bar padding so the header is not hidden under it
	let padded = '';
	const wc = { style: { setProperty: function (n, v) { if (n === 'padding-top') { padded = v; } } } };
	ctx.jawnosEmergePreviewWindowFit({ querySelectorAll: function (sel) { return sel === '.window_contents' ? [wc] : []; } });
	check('the preview fit lifts the contents clear of the title bar', padded === 'calc(var(--navbar_h, 36px) - 2px)');
	check('a node with no window contents is left alone', !!ctx.jawnosEmergePreviewWindowFit({ querySelectorAll: function () { return []; } }));
	const before = saves.length;
	indexed = false;
	const off = await ctx.jawnosEmergePreviewHeaderUpdate('Coffee', newer, 300);
	check('the off mode writes nothing', off === false && saves.length === before);
	check('and leaves the picture alone', ctx.jawnosEmergePreviews.Coffee.header.indexOf('300') >= 0);
	indexed = true;
	let public_now = true;
	ctx.jawnosWindowsPublicNow = function () { return public_now; };
	public_now = false;
	const before_private = saves.length;
	const private_off = await ctx.jawnosEmergePreviewHeaderUpdate('Coffee', newer, 400);
	check('a live private grant writes nothing', private_off === false && saves.length === before_private);
	public_now = true;
	const public_back = await ctx.jawnosEmergePreviewHeaderUpdate('Coffee', newer, 400);
	check('and the same write lands once the grant is gone', public_back === true && saves.length === before_private + 1);
	process.exit(failures ? 1 : 0);
})();
JS
	close $fh;

	my $out = `$node "$harness" "$root/public/js/manager/windows/06_emerge.js" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'a header push updates the prediction strip, in order, and only when the index is on');
}

done_testing();

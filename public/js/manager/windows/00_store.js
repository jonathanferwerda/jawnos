// The desk's own copy of the windows it can paint without asking the house.
//
// A reload used to ask for every open window separately (appWindowOpenerNow), so
// the desk waited on the manager's render queue - the slowest thing on a busy box
// - before it had a taskbar row or a window to look at. The shells a window was
// last seen with are kept here instead: the window chrome, its appointment
// controls and the header it last wore. A reload installs the shell at once and
// the server's own render replaces it when it lands. The store also holds the
// press-time preview (06_emerge.js), so one record per app serves both.
//
// Everything on the disk is sealed with AES-GCM under a device key that never
// leaves IndexedDB (a non-extractable CryptoKey), and the record's key is a
// SHA-256 of the app's identity, so the store does not even name the apps it
// keeps. A private app is never written at all: window_maker marks it
// data-private and the capture refuses it, which is the same rule the server's
// cache follows (a hidden app never reads a cached render). A private place
// itself is the safest place and is kept; a live private grant, a private app,
// or a media app with a fingerprint-unlocked private album is refused.
//
// A window's identity is its app plus its session id and its named window id, so
// Terminal and Folders keep one shell per instance. A preview is per app, so it
// writes the empty-suffix identity; that is also the one-shell identity of every
// single-window app.
var JAWNOS_WINDOWS_DB = 'jawnos_windows';
var JAWNOS_WINDOWS_VERSION = 1;
var JAWNOS_WINDOWS_STORE = 'windows';
var JAWNOS_WINDOWS_KEYS = 'keys';
var JAWNOS_WINDOWS_KEY_ID = 'payload';
var JAWNOS_WINDOWS_META_ID = 'meta';
// The preview's memory map keeps the desk's apps (thirty-two) and its own
// eight-megabyte ceiling; the disk store is held to the fifty megabytes alone,
// so a restart can keep a prediction for every app it has seen. The oldest go
// first when the byte ceiling is reached.
var JAWNOS_WINDOWS_MAX_APPS = 32;
var JAWNOS_WINDOWS_MAX_BYTES = 52428800;
// One window's markup: a gallery with its photographs trimmed is ~40KB and a
// heavy app a couple of hundred, so 1.5MB is a whole window of any of them.
var JAWNOS_WINDOWS_MAX_WINDOW_BYTES = 1500000;
// A photograph embedded in a window is no part of a shell that has to be
// restored: the box stays, the picture is a blank of the same size.
var JAWNOS_WINDOWS_IMAGE = 8000;
var JAWNOS_WINDOWS_BLANK = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==';

// The title bar's picture is the app's main_image, and a window shell is kept
// for the next reload. A snapshot main image is a data URI too large to keep,
// and a path's /file_open URL is stamped when the window was drawn, so a stored
// copy would either be blanked by the sanitizer (and stay blank when that blank
// is captured again) or show the picture from before the person changed it.
// The launcher's /apps/icon resolves the app's current picture every time it is
// asked, answering with bytes or a redirect, so the shell keeps that small URL.
function jawnosWindowsIconSrc(app) {
	app = String(app || '');
	if (!app || app == 'Denied') { return ''; }
	return '/apps/icon?app=' + encodeURIComponent(app);
}

// Repaint every open surface that draws an app's main_image when the setting
// changes. A window opened before the change keeps the old bytes (or the blank
// a restored shell carried) until the server re-renders it, and that render
// replaces only the contents, not the title bar. The stamp makes the browser
// ask again even inside /apps/icon's one-minute cache.
function jawnosWindowIconUpdate(app) {
	app = String(app || '');
	if (!app || app == 'Denied' || typeof $ != 'function') { return 0; }
	var src = jawnosWindowsIconSrc(app);
	if (!src) { return 0; }
	src += '&v=' + Date.now();
	var updated = 0;
	var paint = function (img, owner) {
		if (String(owner || '') !== app) { return; }
		img.attr('src', src);
		if (img[0]) {
			img[0]._jawnosIconRetryTries = 0;
			jawnosIconRetryAttach(img[0]);
		}
		updated++;
	};
	// main_icon_maker's own picture: a title bar, a start-menu row, a
	// notification, the clock's app picker, the Configure picture.
	$('img.window_icon').each(function () {
		paint($(this), $(this).attr('app'));
	});
	// The launcher's own pictures: search rows, taskbar tiles and pins, the
	// desk's app shortcuts, the dock's window and app faces, the Alt+Tab cells.
	$('.manager_search_result img.manager_search_icon').each(function () {
		paint($(this), $(this).closest('.manager_search_result').attr('app'));
	});
	$('img.window_toggle_icon').each(function () {
		paint($(this), $(this).attr('app') || $(this).closest('.window_toggle').attr('app'));
	});
	$('.taskbar_app_pin img.taskbar_app_pin_icon').each(function () {
		paint($(this), $(this).closest('.taskbar_app_pin').attr('app'));
	});
	$('.desk_app img').each(function () {
		paint($(this), $(this).closest('.desk_app').attr('app'));
	});
	$('img.dock_window').each(function () {
		paint($(this), $(this).attr('dock_window_app'));
	});
	$('img.dock_app').each(function () {
		paint($(this), $(this).attr('dock_app'));
	});
	$('.app img.app_switcher_icon').each(function () {
		paint($(this), $(this).closest('.app').attr('app'));
	});
	if (!updated) { return 0; }
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	if (typeof jawnosTaskbarPinsRefresh == 'function') { jawnosTaskbarPinsRefresh(); }
	return updated;
}

// A generated thumbnail answers with a 1x1 transparent PNG while another
// request is generating it (Part04's thumb_placeholder), and an <img> left on
// that URL has no reason to ask again. That is how a window's title bar and
// the taskbar tile cloned from it went blank after the opening animation, and
// stayed blank across a sync until something re-rendered them. Retry the icon
// a few times with a fresh query so the cached thumbnail is picked up.
var JAWNOS_ICON_RETRY_MAX = 3;
var JAWNOS_ICON_RETRY_DELAY = 1500;
function jawnosIconIsPicture(img) {
	if (!img || img.nodeType !== 1 || String(img.tagName || '').toUpperCase() !== 'IMG') { return false; }
	var cls = ' ' + String(img.className || '') + ' ';
	if (/(?:^|\s)(?:window_icon|window_toggle_icon|taskbar_app_pin_icon|manager_search_icon|app_switcher_icon|dock_window|dock_app)(?:\s|$)/.test(cls)) { return true; }
	if (img.id && /^window_icon_/.test(img.id) && !img.className) { return true; }
	if (img.closest && img.closest('.desk_app')) { return true; }
	return false;
}
function jawnosIconRetryAttach(img) {
	if (!img || img._jawnosIconRetryWatch || !img.addEventListener) { return false; }
	if (!jawnosIconIsPicture(img)) { return false; }
	img._jawnosIconRetryWatch = 1;
	var check = function () {
		if (!img || img.isConnected === false) { return; }
		if (!img.complete) { return; }
		if ((img.naturalWidth || 0) > 1) { return; }
		var tries = img._jawnosIconRetryTries || 0;
		if (tries >= JAWNOS_ICON_RETRY_MAX) { return; }
		tries++;
		img._jawnosIconRetryTries = tries;
		setTimeout(function () {
			if (!img || img.isConnected === false) { return; }
			var now = img.getAttribute('src') || img.src || '';
			if (!now) { return; }
			img.src = now + (now.indexOf('?') >= 0 ? '&' : '?') + 'retry=' + tries + '_' + Date.now();
		}, JAWNOS_ICON_RETRY_DELAY * tries);
	};
	img.addEventListener('load', check);
	if (img.complete) { check(); }
	return true;
}
function jawnosIconRetryScan(root) {
	if (!root) { return 0; }
	var list = [];
	if (root.nodeType === 1) { list.push(root); }
	try {
		if (root.querySelectorAll) { list = list.concat(Array.prototype.slice.call(root.querySelectorAll('img'))); }
	}
	catch (e) {}
	var found = 0;
	for (var i = 0; i < list.length; i++) {
		if (jawnosIconRetryAttach(list[i])) { found++; }
	}
	return found;
}
if (typeof document != 'undefined' && document.addEventListener) {
	document.addEventListener('load', function (ev) {
		var target = ev && ev.target;
		if (target && jawnosIconIsPicture(target)) { jawnosIconRetryAttach(target); }
	}, true);
}
if (typeof document != 'undefined') {
	var jawnosIconRetryStart = function () { jawnosIconRetryScan(document); };
	if (document.readyState === 'loading') { document.addEventListener('DOMContentLoaded', jawnosIconRetryStart); }
	else if (typeof setTimeout == 'function') { setTimeout(jawnosIconRetryStart, 0); }
}

var jawnosWindowsDb = null;
var jawnosWindowsReadyPromise = null;
var jawnosWindowsKeyCache = null;
// Reads and writes run one after another: a preview save and the shell capture
// that accompanies it are two patches of the same record, and a lost update
// would drop whichever field was written first.
var jawnosWindowsWriteChain = Promise.resolve();
var jawnosWindowsCaptureTimers = {};
var jawnosWindowsEncoder = (typeof TextEncoder == 'function') ? new TextEncoder() : null;
var jawnosWindowsDecoder = (typeof TextDecoder == 'function') ? new TextDecoder() : null;
var jawnosWindowsOldStoreRetired = 0;

function jawnosWindowsSupported() {
	return !!(window.indexedDB && window.crypto && window.crypto.subtle && jawnosWindowsEncoder && jawnosWindowsDecoder);
}

// What the desk keeps of a window. The Misc "Indexed Windows" setting is one
// of off (no window is kept or read), open (a window is kept once it has been
// opened) or all (an appointment on the clothesline or in the view is kept as
// soon as the view draws it, so its first press already has a picture). The
// setting is seeded into jawnos_bar_settings by the manager layout; open is the
// behaviour every desk had before the choice existed. The view and rail caches
// are appointments, not windows, so they are not governed by this.
var JAWNOS_WINDOWS_INDEX_DEFAULT = 'open';
function jawnosWindowsIndexMode() {
	var raw = '';
	try {
		if (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) { raw = String(jawnos_bar_settings['indexed_windows'] || ''); }
		else if (typeof window != 'undefined' && window.jawnos_bar_settings) { raw = String(window.jawnos_bar_settings['indexed_windows'] || ''); }
	}
	catch (e) { raw = ''; }
	raw = raw.toLowerCase();
	if (raw == 'off') { return 'off'; }
	if (raw == 'all' || raw == 'everything') { return 'all'; }
	return JAWNOS_WINDOWS_INDEX_DEFAULT;
}
function jawnosWindowsIndexOn() { return jawnosWindowsIndexMode() != 'off'; }
function jawnosWindowsIndexAll() { return jawnosWindowsIndexMode() == 'all'; }
// The Misc select writes through /manager/configure/misc_setting and the answer
// lands here, so a switch takes effect without a reload.
function jawnosWindowsIndexModeApply(value) {
	var mode = String(value || '').toLowerCase();
	if (mode != 'off' && mode != 'all' && mode != 'everything') { mode = JAWNOS_WINDOWS_INDEX_DEFAULT; }
	if (mode == 'everything') { mode = 'all'; }
	try {
		if (typeof jawnos_bar_settings == 'undefined' || !jawnos_bar_settings) { window.jawnos_bar_settings = jawnos_bar_settings = {}; }
		jawnos_bar_settings['indexed_windows'] = mode;
	}
	catch (e) {}
	if (typeof jawnosWindowsIndexChanged == 'function') { jawnosWindowsIndexChanged(); }
	return mode;
}

// The machine's own identity and the person signed in when the page was
// rendered. A cache from another house or another session can never be read
// back: a scope change wipes the store and mints a new key. The build is not
// part of the scope: a restart, or an update, keeps the predictions; a theme
// change reaps the shells that are no longer the desk's dressing.
function jawnosWindowsScope() {
	var machine = '';
	var person = '';
	try { machine = String(window.signatorial || ''); } catch (e) { machine = ''; }
	try { person = String(window.jawnos_session_scope || ''); } catch (e) { person = ''; }
	return machine + '|' + person;
}

// A private place is the safest place and is kept. What is refused is a live
// private grant (the Security padlock, which marks the body), a private app
// (window_maker marks it data-private), and a media app whose own root carries a
// fingerprint-unlocked album token (Folders, Gallery, Music). Both the
// app-window capture and the timeline view pass allow_private_place; a caller
// without it keeps the older strict rule.
// What the desk is wearing right now: the theme signature the layout set on the
// body and a live bundle push updates. A shell or a picture captured under
// another signature is never painted as the current one - a prediction must
// not show the previous theme's buttons and icons.
// The part of a theme a kept window actually depends on: the light/dark face,
// the glyphs, the pointer, the material, the face and the corner. The exact
// background and accent are the room the desk is in - a running appointment
// changes them all day - so they never reap a shell or a picture. A full
// signature (the old shape) projects onto the same string as the server's
// base signature, so an old picture survives the appointment it was taken on.
function jawnosWindowsThemeBase(theme) {
	var sig = String(theme || '');
	if (sig.indexOf('base|') === 0) { return sig; }
	var part = sig.split('|');
	if (part.length < 8) { return sig; }
	var face = 'light';
	var bg = String(part[0] || '');
	if (bg.charAt(0) === '#') { bg = bg.slice(1); }
	if (/^[0-9a-fA-F]{6}$/.test(bg)) {
		var r = parseInt(bg.slice(0, 2), 16);
		var g = parseInt(bg.slice(2, 4), 16);
		var b = parseInt(bg.slice(4, 6), 16);
		face = ((0.2126 * r + 0.7152 * g + 0.0722 * b) / 255) < 0.5 ? 'dark' : 'light';
	}
	return ['base', face, part[1], part[2], part[3], part[4], part[5], part[6]].join('|');
}

// What the desk's kept windows wear: the stable part of the theme, never the
// running appointment's paint. The layout seeds data-theme-base-sig; a page
// from before that seed projects the live signature instead.
function jawnosWindowsThemeNow() {
	if (typeof document == 'undefined' || !document.body || !document.body.getAttribute) { return ''; }
	var base = document.body.getAttribute('data-theme-base-sig') || '';
	if (base) { return jawnosWindowsThemeBase(base); }
	return jawnosWindowsThemeBase(document.body.getAttribute('data-theme-sig') || '');
}

function jawnosWindowsPublicNow(el, opts) {
	if (typeof document == 'undefined' || !document.body) { return true; }
	if (typeof $ == 'function' && el) { el = $(el)[0]; }
	var body = document.body;
	var allow_private_place = !!(opts && opts.allow_private_place);
	if (body.getAttribute) {
		if (!allow_private_place && body.getAttribute('data-private-place') === 'yes') { return false; }
		if (body.getAttribute('data-private-mode') === 'yes') { return false; }
	}
	if (el && el.getAttribute) {
		if (el.getAttribute('data-private') === 'yes') { return false; }
		if (el.getAttribute('data-private-mode') === 'yes') { return false; }
	}
	// a media app showing a private album after a fingerprint is private mode,
	// whatever the place; its own root wears the grant as a non-empty unlock
	if (el && typeof $ == 'function') {
		var unlocked = false;
		$(el).find('[unlock]').each(function () {
			if (String($(this).attr('unlock') || '').length) { unlocked = true; return false; }
		});
		if (unlocked) { return false; }
	}
	return true;
}

function jawnosWindowsIdb() {
	if (jawnosWindowsDb) { return Promise.resolve(jawnosWindowsDb); }
	return new Promise(function (res, rej) {
		var request = indexedDB.open(JAWNOS_WINDOWS_DB, JAWNOS_WINDOWS_VERSION);
		request.onupgradeneeded = function () {
			var db = request.result;
			if (!db.objectStoreNames.contains(JAWNOS_WINDOWS_STORE)) {
				db.createObjectStore(JAWNOS_WINDOWS_STORE, { keyPath: 'k' });
			}
			if (!db.objectStoreNames.contains(JAWNOS_WINDOWS_KEYS)) {
				db.createObjectStore(JAWNOS_WINDOWS_KEYS);
			}
		};
		request.onsuccess = function () {
			jawnosWindowsDb = request.result;
			// a later version of the page (or another tab) asking for an upgrade
			// must not be held back by this connection
			jawnosWindowsDb.onversionchange = function () {
				try { jawnosWindowsDb.close(); } catch (e) {}
				jawnosWindowsDb = null;
			};
			res(jawnosWindowsDb);
		};
		request.onerror = function () { rej(request.error); };
	});
}

function jawnosWindowsMetaGet(db) {
	return new Promise(function (res, rej) {
		var query = db.transaction(JAWNOS_WINDOWS_KEYS, 'readonly').objectStore(JAWNOS_WINDOWS_KEYS).get(JAWNOS_WINDOWS_META_ID);
		query.onsuccess = function () { res(query.result || null); };
		query.onerror = function () { rej(query.error); };
	});
}

function jawnosWindowsKeyGet(db) {
	return new Promise(function (res, rej) {
		var query = db.transaction(JAWNOS_WINDOWS_KEYS, 'readonly').objectStore(JAWNOS_WINDOWS_KEYS).get(JAWNOS_WINDOWS_KEY_ID);
		query.onsuccess = function () { res(query.result || null); };
		query.onerror = function () { rej(query.error); };
	});
}

function jawnosWindowsKeyPut(db, key) {
	return new Promise(function (res, rej) {
		var tx = db.transaction(JAWNOS_WINDOWS_KEYS, 'readwrite');
		tx.objectStore(JAWNOS_WINDOWS_KEYS).put(key, JAWNOS_WINDOWS_KEY_ID);
		tx.oncomplete = function () { res(key); };
		tx.onerror = function () { rej(tx.error); };
	});
}

function jawnosWindowsMetaPut(db, meta) {
	return new Promise(function (res, rej) {
		var tx = db.transaction(JAWNOS_WINDOWS_KEYS, 'readwrite');
		tx.objectStore(JAWNOS_WINDOWS_KEYS).put(meta, JAWNOS_WINDOWS_META_ID);
		tx.oncomplete = function () { res(meta); };
		tx.onerror = function () { rej(tx.error); };
	});
}

// A small diagnostic channel the manager already reads: the browser's own
// failure list (terminal/errors). A reload that wipes or reaps the store leaves
// a line there, so the reason is answerable without a debugger on the device.
function jawnosWindowsDiag(msg) {
	try {
		if (typeof errorInfo != 'undefined' && errorInfo && errorInfo.push) {
			errorInfo.push({ code: 'windows-store', msg: String(msg).slice(0, 3800) });
		}
	}
	catch (e) {}
}

function jawnosWindowsWipe(db) {
	jawnosWindowsKeyCache = null;
	return new Promise(function (res) {
		var tx = db.transaction([JAWNOS_WINDOWS_STORE, JAWNOS_WINDOWS_KEYS], 'readwrite');
		try {
			tx.objectStore(JAWNOS_WINDOWS_STORE).clear();
			tx.objectStore(JAWNOS_WINDOWS_KEYS).clear();
		}
		catch (e) {}
		tx.oncomplete = function () { res(); };
		tx.onerror = function () { res(); };
	});
}

// An empty person label (a ticket or desktop load that names no session) is the
// same machine's own store, not another session. The desktop's label flips
// between '' and 'desktop', and every flip used to wipe the predictions. Two
// different non-empty labels are still different people, and a different
// machine is still refused.
function jawnosWindowsScopeCompatible(old_scope, new_scope) {
	var a = String(old_scope || '');
	var b = String(new_scope || '');
	if (a === b) { return true; }
	var pa = a.split('|');
	var pb = b.split('|');
	if (pa.length < 2 || pb.length < 2) { return false; }
	if (String(pa[0]) !== String(pb[0])) { return false; }
	return !String(pa[1] || '').length || !String(pb[1] || '').length;
}

// The key is made once per scope and kept in the same database. It is not
// extractable, so a copied database yields nothing without this profile's key.
function jawnosWindowsReady() {
	if (jawnosWindowsKeyCache) { return Promise.resolve(jawnosWindowsKeyCache); }
	if (jawnosWindowsReadyPromise) { return jawnosWindowsReadyPromise; }
	if (!jawnosWindowsSupported()) { return Promise.reject(new Error('no indexeddb')); }
	// The old preview store held plaintext markup, including whatever window
	// was last settled (a private app's, before this rule). It is never read
	// again: remove it once, when the sealed store first opens.
	if (!jawnosWindowsOldStoreRetired) {
		jawnosWindowsOldStoreRetired = 1;
		try { indexedDB.deleteDatabase('jawn_emerge'); } catch (e) {}
	}
	jawnosWindowsReadyPromise = jawnosWindowsIdb().then(function (db) {
		return jawnosWindowsMetaGet(db).then(function (meta) {
			return jawnosWindowsKeyGet(db).then(function (key) {
				var scope = jawnosWindowsScope();
				if (key && meta && jawnosWindowsScopeCompatible(meta.scope, scope) && meta.v === JAWNOS_WINDOWS_VERSION) {
					jawnosWindowsKeyCache = key;
					if (String(meta.scope) !== String(scope)) {
						jawnosWindowsMetaPut(db, { scope: scope, v: JAWNOS_WINDOWS_VERSION }).then(null, function () {});
					}
					jawnosWindowsDiag('ready scope=' + scope + ' key=yes restamp=' + (String(meta.scope) !== String(scope) ? 'yes' : 'no'));
					return key;
				}
				// no key, or one for another machine or person: the old ciphertext
				// can never be opened again, so it goes rather than lingering
				jawnosWindowsDiag('wipe scope=' + scope + ' old=' + ((meta && meta.scope) || '') + ' old_v=' + ((meta && meta.v) || '') + ' had_key=' + (key ? 'yes' : 'no'));
				return jawnosWindowsWipe(db).then(function () {
					return jawnosWindowsMetaPut(db, { scope: scope, v: JAWNOS_WINDOWS_VERSION });
				}).then(function () {
					return crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
				}).then(function (fresh) {
					return jawnosWindowsKeyPut(db, fresh);
				}).then(function (fresh) {
					jawnosWindowsKeyCache = fresh;
					return fresh;
				});
			});
		});
	});
	jawnosWindowsReadyPromise.then(null, function () { jawnosWindowsReadyPromise = null; });
	return jawnosWindowsReadyPromise;
}

// The store's key: a hash of the identity, so a record does not name its app on
// the disk. The payload is sealed under a fresh IV on every write.
function jawnosWindowsHash(text) {
	return crypto.subtle.digest('SHA-256', jawnosWindowsEncoder.encode(String(text))).then(function (buffer) {
		var bytes = new Uint8Array(buffer);
		var out = '';
		for (var i = 0; i < bytes.length; i++) { out += ('0' + bytes[i].toString(16)).slice(-2); }
		return out;
	});
}

function jawnosWindowsSeal(key, value) {
	var bytes = jawnosWindowsEncoder.encode(JSON.stringify(value));
	var iv = crypto.getRandomValues(new Uint8Array(12));
	return crypto.subtle.encrypt({ name: 'AES-GCM', iv: iv }, key, bytes).then(function (ciphertext) {
		return { iv: iv.buffer, ct: ciphertext };
	});
}

function jawnosWindowsUnseal(key, row) {
	if (!row || !row.iv || !row.ct) { return Promise.resolve(null); }
	return crypto.subtle.decrypt({ name: 'AES-GCM', iv: new Uint8Array(row.iv) }, key, row.ct)
		.then(function (buffer) {
			return JSON.parse(jawnosWindowsDecoder.decode(new Uint8Array(buffer)));
		})
		.then(null, function () { return null; });
}

function jawnosWindowsRowGet(k) {
	return jawnosWindowsIdb().then(function (db) {
		return new Promise(function (res, rej) {
			var query = db.transaction(JAWNOS_WINDOWS_STORE, 'readonly').objectStore(JAWNOS_WINDOWS_STORE).get(k);
			query.onsuccess = function () { res(query.result || null); };
			query.onerror = function () { rej(query.error); };
		});
	});
}

function jawnosWindowsRowPut(row) {
	return jawnosWindowsIdb().then(function (db) {
		return new Promise(function (res, rej) {
			var tx = db.transaction(JAWNOS_WINDOWS_STORE, 'readwrite');
			tx.objectStore(JAWNOS_WINDOWS_STORE).put(row);
			tx.oncomplete = function () { res(true); };
			tx.onerror = function () { rej(tx.error); };
		});
	});
}

function jawnosWindowsRowDelete(k) {
	return jawnosWindowsIdb().then(function (db) {
		return new Promise(function (res, rej) {
			var tx = db.transaction(JAWNOS_WINDOWS_STORE, 'readwrite');
			tx.objectStore(JAWNOS_WINDOWS_STORE).delete(k);
			tx.oncomplete = function () { res(true); };
			tx.onerror = function () { rej(tx.error); };
		});
	});
}

// A window's identity: the app, its terminal session, and its named window (the
// two ways this codebase tells several windows of one app apart).
function jawnosWindowsIdentity(app, v) {
	v = v || {};
	return String(app || '') + '|' + String(v.terminal_id || '') + '|' + String(v.window_id || '') + '|' + String(v.workspace || '');
}

function jawnosWindowsIdentityOf(el) {
	if (!el || !el.getAttribute) { return ''; }
	var app = el.getAttribute('app') || '';
	if (!app) { return ''; }
	return app + '|' + (el.getAttribute('data-terminal-id') || '') + '|' + (el.getAttribute('data-window-id') || '') + '|' + (el.getAttribute('workspace') || '');
}

// Read-modify-write, one at a time, so a header capture and a preview save of
// the same app cannot erase each other. A failed write is swallowed: a full
// disk or a closed connection must never take the window down with it. A caller
// whose patch must lose to a newer write (a header push against a preview save)
// passes a guard: it runs inside the same turn of the chain as the read, against
// the record as it stands, and returns false to leave the record untouched. A
// guard may also rewrite the record it is handed (a header push puts the new
// strip into the stored shell as well as the header field); that rewrite is what
// the write then seals.
function jawnosWindowsSave(identity, patch, guard) {
	var run = function () {
		if (!identity || !patch) { return Promise.resolve(false); }
		return jawnosWindowsReady().then(function (key) {
			return jawnosWindowsHash(identity).then(function (k) {
				return jawnosWindowsRowGet(k).then(function (row) {
					return jawnosWindowsUnseal(key, row);
				}).then(function (value) {
					value = (value && typeof value == 'object') ? value : {};
					if (typeof guard == 'function' && !guard(value)) { return false; }
					for (var field in patch) {
						if (patch.hasOwnProperty(field)) { value[field] = patch[field]; }
					}
					// the write itself is the use: the prune keeps what was touched last
					value.at = (patch.at !== undefined && patch.at !== null) ? patch.at : Date.now();
					value.identity = identity;
					return jawnosWindowsSeal(key, value).then(function (sealed) {
						// A window shell and preview are markup; the timeline's view
						// (07_timeshift.js) and the desk's rail (desk.js) are JSON objects
						// of their own, so they are counted by that. A shell-only patch pays
						// nothing for the branch.
						var row = {
							k: k,
							iv: sealed.iv,
							ct: sealed.ct,
							at: value.at,
							bytes: (String(value.shell || '')).length + (String(value.preview || '')).length
								+ (String(value.header || '')).length
								+ (value.view ? JSON.stringify(value.view).length : 0)
								+ (value.clothesline ? JSON.stringify(value.clothesline).length : 0)
						};
						// kept in the clear so a theme change can reap without opening
						// every row; the timeline view and the desk's rail have no theme of
						// their own and are named
						if (typeof value.theme == 'string') { row.theme = value.theme; }
						if ((value.view || value.clothesline) && typeof value.app != 'string') { row.kind = 'view'; }
						return jawnosWindowsRowPut(row);
					});
				});
			});
		}).then(null, function () { return false; });
	};
	jawnosWindowsWriteChain = jawnosWindowsWriteChain.then(run, run);
	return jawnosWindowsWriteChain;
}

function jawnosWindowsGet(identity) {
	if (!identity) { return Promise.resolve(null); }
	return jawnosWindowsReady().then(function (key) {
		return jawnosWindowsHash(identity).then(function (k) {
			return jawnosWindowsRowGet(k).then(function (row) {
				return jawnosWindowsUnseal(key, row);
			});
		});
	}).then(null, function () { return null; });
}

function jawnosWindowsAll() {
	return jawnosWindowsReady().then(function (key) {
		return jawnosWindowsIdb().then(function (db) {
			return new Promise(function (res, rej) {
				var query = db.transaction(JAWNOS_WINDOWS_STORE, 'readonly').objectStore(JAWNOS_WINDOWS_STORE).getAll();
				query.onsuccess = function () { res(query.result || []); };
				query.onerror = function () { rej(query.error); };
			});
		}).then(function (rows) {
			return Promise.all(rows.map(function (row) { return jawnosWindowsUnseal(key, row); }));
		}).then(function (values) {
			var out = [];
			for (var i = 0; i < values.length; i++) {
				if (values[i] && typeof values[i] == 'object') { out.push(values[i]); }
			}
			return out;
		});
	}).then(null, function () { return []; });
}

function jawnosWindowsDelete(identity) {
	if (!identity) { return Promise.resolve(false); }
	var run = function () {
		return jawnosWindowsHash(identity).then(function (k) {
			return jawnosWindowsRowDelete(k);
		}).then(null, function () { return false; });
	};
	jawnosWindowsWriteChain = jawnosWindowsWriteChain.then(run, run);
	return jawnosWindowsWriteChain;
}

// The oldest go first, by the time they were last written. The disk store is
// held to the fifty megabytes alone; the preview's memory map has its own count
// and byte ceilings.
function jawnosWindowsPrune() {
	var run = function () {
		return jawnosWindowsIdb().then(function (db) {
			return new Promise(function (res, rej) {
				var query = db.transaction(JAWNOS_WINDOWS_STORE, 'readonly').objectStore(JAWNOS_WINDOWS_STORE).getAll();
				query.onsuccess = function () { res(query.result || []); };
				query.onerror = function () { rej(query.error); };
			});
		}).then(function (rows) {
			rows.sort(function (a, b) { return (b.at || 0) - (a.at || 0); });
			var held = 0;
			var drop = [];
			for (var i = 0; i < rows.length; i++) {
				held += (rows[i].bytes || 0);
				if (held <= JAWNOS_WINDOWS_MAX_BYTES) { continue; }
				drop.push(rows[i].k);
			}
			if (drop.length) { jawnosWindowsDiag('reap wanted=' + wanted + ' dropped=' + drop.length); }
			return Promise.all(drop.map(function (k) { return jawnosWindowsRowDelete(k); }));
		}).then(function () { return true; })
		  .then(null, function () { return false; });
	};
	jawnosWindowsWriteChain = jawnosWindowsWriteChain.then(run, run);
	return jawnosWindowsWriteChain;
}

// A theme change makes every shell and picture another dressing's. The live
// theme reset and the next page load both ask for this, so a record from another
// theme is reaped rather than merely refused. The timeline view has no theme of
// its own and is left alone.
function jawnosWindowsReapTheme(theme) {
	var wanted = jawnosWindowsThemeBase(theme);
	var run = function () {
		return jawnosWindowsReady().then(function (key) {
			return jawnosWindowsIdb().then(function (db) {
				return new Promise(function (res, rej) {
					var query = db.transaction(JAWNOS_WINDOWS_STORE, 'readonly').objectStore(JAWNOS_WINDOWS_STORE).getAll();
					query.onsuccess = function () { res(query.result || []); };
					query.onerror = function () { rej(query.error); };
				});
			}).then(function (rows) {
				return Promise.all(rows.map(function (row) {
					if (row.kind === 'view') { return null; }
					if (typeof row.theme == 'string') {
						return (jawnosWindowsThemeBase(row.theme) === wanted) ? null : row.k;
					}
					// a row written before the theme was put in the clear: open it
					// once to see whether it is a themed window record
					return jawnosWindowsUnseal(key, row).then(function (value) {
						if (value && typeof value.theme == 'string' && jawnosWindowsThemeBase(value.theme) !== wanted) { return row.k; }
						return null;
					});
				})).then(function (keys) {
					var drop = [];
					for (var i = 0; i < keys.length; i++) { if (keys[i]) { drop.push(keys[i]); } }
					return Promise.all(drop.map(function (k) { return jawnosWindowsRowDelete(k); }));
				});
			});
		}).then(function () { return true; }).then(null, function () { return false; });
	};
	jawnosWindowsWriteChain = jawnosWindowsWriteChain.then(run, run);
	return jawnosWindowsWriteChain;
}

// Nothing live belongs in a restorable shell: no scripts, no sound, no second
// page loading behind it. The handlers stay - the shell is the real window - but
// a stored video or iframe source would start over on the next reload.
function jawnosWindowsShellSanitize(node, app) {
	if (!node || node.nodeType !== 1) { return node; }
	// The Music player's restored full screen is painted from the player cache on
	// the next open, not carried in the window's markup: a stored dress would
	// put a window back over the desk after a reload that is no longer fullscreen.
	if (node.classList) {
		node.classList.remove('window_music_full');
		node.classList.remove('music_fullscreen');
		// jQuery UI's widget lives in jQuery data, which a clone does not carry.
		// A stored shell would keep `ui-draggable` and lose the binding, and the
		// restore would take the class for a live widget and skip the drag bind.
		var ui = [];
		for (var u = 0; u < node.classList.length; u++) {
			if (String(node.classList[u] || '').indexOf('ui-') === 0) { ui.push(node.classList[u]); }
		}
		for (var r = 0; r < ui.length; r++) { node.classList.remove(ui[r]); }
	}
	var children = node.children || [];
	for (var i = children.length - 1; i >= 0; i--) {
		var child = children[i];
		if (!child) { continue; }
		// the desktop gesture target is a 16px invisible click catcher; storing
		// it would leave it over the desk with no handler on the next restore
		if (child.id == 'music_fullscreen_gesture') {
			if (node.removeChild) { node.removeChild(child); }
			continue;
		}
		var tag = String(child.tagName || '').toUpperCase();
		if (tag == 'SCRIPT' || tag == 'NOSCRIPT') {
			if (node.removeChild) { node.removeChild(child); }
			continue;
		}
		if (tag == 'VIDEO' || tag == 'AUDIO' || tag == 'IFRAME' || tag == 'OBJECT' || tag == 'EMBED') {
			if (child.removeAttribute) {
				child.removeAttribute('src');
				child.removeAttribute('data');
				child.removeAttribute('autoplay');
			}
		}
		if (tag == 'IMG' && child.getAttribute && child.setAttribute) {
			var src = child.getAttribute('src') || '';
			var id = child.getAttribute('id') || '';
			var icon_src = (app && /^window_icon_/.test(id)) ? jawnosWindowsIconSrc(app) : '';
			if (icon_src) {
				// the title bar asks for the app's picture now, not the bytes it
				// wore when this shell was captured
				child.setAttribute('src', icon_src);
			}
			else if (src.length > JAWNOS_WINDOWS_IMAGE && /^data:/i.test(src)) {
				child.setAttribute('src', JAWNOS_WINDOWS_BLANK);
			}
		}
		jawnosWindowsShellSanitize(child, app);
	}
	return node;
}

// A window's ids are minted from its timestamp, and the restore gives it a new
// one. The stored markup is re-stamped as one string: the stamp appears in ids,
// attributes, inline handlers and the window's own script, so a single pass over
// the text moves all of them together.
function jawnosWindowsRestamp(html, from, to) {
	if (!html || !from || !to) { return html || ''; }
	from = String(from);
	to = String(to);
	if (from === to) { return html; }
	return String(html).split(from).join(to);
}

// Mark a shell's root as stored before it is painted. A shell captured by this
// build already carries the marker; one kept by an older build is marked here,
// so the drag repair can decide from data instead of the leftover widget class.
function jawnosWindowsShellMark(html) {
	if (!html) { return html || ''; }
	try {
		if (typeof document == 'undefined' || !document.createElement) { return html; }
		var box = document.createElement('div');
		box.innerHTML = html;
		var root = box.firstElementChild;
		if (!root || !root.setAttribute) { return html; }
		root.setAttribute('data-stored-shell', '1');
		return root.outerHTML || html;
	}
	catch (e) { return html; }
}

function jawnosWindowsHasWindow(identity) {
	if (!identity || typeof $ != 'function') { return false; }
	var parts = identity.split('|');
	var app = parts[0] || '';
	var terminal = parts[1] || '';
	var instance = parts[2] || '';
	var desk = parts[3] || '';
	if (!app) { return false; }
	var found = false;
	$('.wind').each(function () {
		if ($(this).attr('app') !== app) { return; }
		if (terminal && ($(this).attr('data-terminal-id') || '') !== terminal) { return; }
		if (instance && ($(this).attr('data-window-id') || '') !== instance) { return; }
		if (desk && ($(this).attr('workspace') || '') !== desk) { return; }
		found = true;
		return false;
	});
	return found;
}

// One window as it was last seen: its markup, and the stamp those ids wear.
function jawnosWindowsShellCapture(win) {
	if (!jawnosWindowsIndexOn()) { return false; }
	if (typeof $ != 'function') { return false; }
	// A window whose appointment lost its header strip is a moment, not a
	// record: the strip-less capture would stand in the disk for every reload
	// and press to paint, and nothing in the desk repairs a stored one. The
	// read-modify-write keeps the last good shell; a live push or a re-render
	// puts the strip back, and the capture that follows writes it again.
	var stripless_appointment = function (node) {
		if (!node) { return false; }
		var appointment = null;
		try { appointment = node.querySelector('.appointment'); } catch (e) { appointment = null; }
		if (!appointment) { return false; }
		var strip = null;
		try { strip = appointment.querySelector('.appointment_header_background'); } catch (e) { strip = null; }
		return !strip;
	};
	var el = $(win)[0];
	if (!el || el.nodeType !== 1 || !el.parentNode) { return false; }
	var app = el.getAttribute('app') || '';
	if (!app || app == 'Denied') { return false; }
	// Private is a lock, and this one is written to the disk: never keep it.
	if (el.getAttribute('data-private') === 'yes') {
		if (typeof jawnosWindowsRosterForget == 'function') { jawnosWindowsRosterForget(app); }
		jawnosWindowsDelete(jawnosWindowsIdentityOf(el));
		return false;
	}
	// A live private grant, a private app or a fingerprint-unlocked media app:
	// the record is not kept, and one from before the lock is removed. A private
	// place itself is the safest place and is kept.
	if (!jawnosWindowsPublicNow(el, { allow_private_place: true })) {
		if (typeof jawnosWindowsRosterForget == 'function') { jawnosWindowsRosterForget(app); }
		jawnosWindowsDelete(jawnosWindowsIdentityOf(el));
		return false;
	}
	// A lockdown draws a denial instead of the app; do not keep either the
	// denial as a shell or a window captured before the lockdown as one.
	if (typeof $('#start_menu').hasClass == 'function' && $('#start_menu').hasClass('lockdown')) { return false; }
	if ($(el).find('#denial_window, .lockdown_window').length) { return false; }
	var identity = jawnosWindowsIdentityOf(el);
	var stamp = el.getAttribute('timestamp') || '';
	if (!identity || !stamp) { return false; }
	var node = null;
	try { node = el.cloneNode(true); } catch (e) { return false; }
	if (!node) { return false; }
	// Mark the stored shell as the clone it is. jQuery UI's widget lives in data
	// a clone does not carry, so the drag repair reads this marker rather than
	// trusting the `ui-draggable` class the clone still wears.
	if (node.setAttribute) { node.setAttribute('data-stored-shell', '1'); }
	jawnosWindowsShellSanitize(node, app);
	var html = '';
	try { html = node.outerHTML || ''; } catch (e) { return false; }
	if (!html || html.length > JAWNOS_WINDOWS_MAX_WINDOW_BYTES) { return false; }
	if (stripless_appointment(node)) { return false; }
	jawnosWindowsSave(identity, { shell: html, ts: stamp, app: app, theme: jawnosWindowsThemeNow(), at: Date.now() }).then(function (saved) {
		// the roster names this app's strip so the next beat does not ask for it
		if (saved && typeof jawnosWindowsMarkStored == 'function' && typeof jawnosEmergeRecordHeaderStamp == 'function') {
			jawnosWindowsMarkStored(app, jawnosEmergeRecordHeaderStamp({ shell: html }));
		}
	});
	return true;
}

// A live push that changed a window (a header, a re-render) is written back a
// moment later, so a press's burst of frames costs one capture and a reload
// still shows what the person was last looking at.
function jawnosWindowsShellCaptureSoon(win, delay) {
	if (!jawnosWindowsIndexOn()) { return false; }
	if (typeof $ != 'function') { return false; }
	var el = $(win)[0];
	if (!el) { return false; }
	var key = jawnosWindowsIdentityOf(el) || 'window';
	if (jawnosWindowsCaptureTimers[key]) { clearTimeout(jawnosWindowsCaptureTimers[key]); }
	jawnosWindowsCaptureTimers[key] = setTimeout(function () {
		delete jawnosWindowsCaptureTimers[key];
		if (el.isConnected === false) { return; }
		if (typeof jawnosWindowsShellCapture == 'function') { jawnosWindowsShellCapture(el); }
	}, delay || 1200);
	return true;
}

// Paint a reload from the stored shell. It is only for a restore - a press has
// the emerge preview for its instant picture, and the server's own window for
// everything else. The opener's timestamp is written into the copy so the fresh
// render patches this same window when it lands.
function jawnosWindowsShellRestore(app, timestamp, v) {
	if (!jawnosWindowsIndexOn()) { return false; }
	if (!app || !v || v.type != 'window') { return false; }
	if (typeof windowMaker != 'function') { return false; }
	if ($('#start_menu').hasClass('lockdown')) { return false; }
	// Only the desk's own saved set is painted from the store. A room's set (or
	// any opener that hands in a window of its own) is not in window_storage, and
	// windowMaker's match path reads that entry; a shell there would change the
	// path a window takes, not just how fast it paints.
	var saved = {};
	try { saved = JSON.parse(sessionStorage.getItem('window_storage') || '{}') || {}; } catch (e) { saved = {}; }
	// A Terminal session or Folders window is saved under its instance key, not
	// its app name; either record means the desk did save this window.
	var saved_key = (typeof jawnosWindowRestoreKey == 'function') ? jawnosWindowRestoreKey(app, v) : app;
	if (!saved || (!saved[saved_key] && !saved[app])) { return false; }
	var identity = jawnosWindowsIdentity(app, v);
	if (jawnosWindowsHasWindow(identity)) { return false; }
	jawnosWindowsGet(identity).then(function (row) {
		if (!row || !row.shell || !row.ts) { return; }
		// A shell from another dressing would paint last theme's chrome until the
		// server's render replaced it; the current-theme render is the honest
		// fallback instead. The room (background/accent) is not a dressing change:
		// a running appointment moves it all day, so only the base is compared.
		if (jawnosWindowsThemeBase(row.theme) !== jawnosWindowsThemeNow()) { return; }
		// the server may have answered while the store was being read
		if (jawnosWindowsHasWindow(identity)) { return; }
		if ($('#start_menu').hasClass('lockdown')) { return; }
		windowMaker(jawnosWindowsShellMark(jawnosWindowsRestamp(row.shell, row.ts, timestamp)));
		var restored = $('#window_' + timestamp);
		// A shell kept by an older build can still wear the blank the sanitizer
		// left on a snapshot main image. Ask the launcher's route for the app's
		// current picture, so a restore never draws an empty title bar.
		var stored_icon = jawnosWindowsIconSrc(row.app || app);
		if (stored_icon) { restored.find('.window_icon_holder img').first().attr('src', stored_icon); }
		if (typeof jawnosIconRetryScan == 'function') { jawnosIconRetryScan(restored[0]); }
		// The last run's shell is painted before the server answers. An older
		// shell may have no strip, or an empty one: reserve it inline so the
		// transport row does not jump while the render is on its way.
		var restored_appointment = restored.find('.appointment').first();
		if (restored_appointment.length) {
			var restored_strip = restored_appointment.find('.appointment_header_background').first();
			// The record keeps the newest strip this app has, and a relay or merge
			// can write it while the tab sleeps. Paint it when the shell has none, or
			// has an older one; a blank reservation is the last resort.
			var keep_header = row.header ? String(row.header) : '';
			var keep_stamp = (keep_header && typeof jawnosEmergeHeaderStamp == 'function') ? jawnosEmergeHeaderStamp(keep_header) : 0;
			var shell_stamp = (restored_strip.length && typeof jawnosEmergeHeaderStamp == 'function') ? jawnosEmergeHeaderStamp(restored_strip[0].outerHTML || '') : 0;
			if (keep_header && typeof jawnosEmergePreviewHeaderApply == 'function'
				&& (!restored_strip.length || (keep_stamp && keep_stamp > shell_stamp))) {
				jawnosEmergePreviewHeaderApply(restored[0], keep_header);
			}
			else if (restored_strip.length) { restored_strip.css('min-height', '40px'); }
			else {
				var restored_blank = $('<div class="appointment_header_background" style="min-height:40px;"></div>');
				var restored_walkman = restored_appointment.find('.walkman_controls').first();
				if (restored_walkman.length) { restored_walkman.before(restored_blank); }
				else { restored_appointment.append(restored_blank); }
			}
		}
		// a window that was minimised when it was put away must not flash open
		// for the render's round trip
		if (v.visible !== undefined && v.visible != 'yes') { $('#window_' + timestamp).hide(); }
	}).then(null, function () {});
	return true;
}

// ---- text history and the unsent draft ---------------------------------------
// One store for the IDE's editor and every field the text-editor upgrader wraps:
//
//   drafts   - the latest unsent text per document, with the base it was typed
//              over, so a restore can tell the file did not move underneath it
//   versions - snapshots over time, newest last, capped and pruned
//
// IndexedDB, not a cookie or sessionStorage: a hard reload, a crash or a desktop
// view reload does not take what was typed. The history panel only lists; a
// version is applied when the person presses Restore, and the text they had is
// snapshotted first, so looking back never loses the present.

var jawnos_text_db = null;
var jawnos_text_waiting = [];
var jawnos_text_timers = {};
var jawnos_text_last = {};

var jawnos_text_keep = 100;
var jawnos_text_days = 30;
var jawnos_text_note_delay = 1200;
var jawnos_text_snap_gap = 15000;

var jawnos_text_schema = 1;
// A store or record change is a new step here, never a new database:
//   { version: 2, up: function (db, tx) { jawnosIdbBackfill(tx, 'drafts', function (rec) { rec.base = rec.base || ''; return rec; }); } }
// The step runs inside the upgrade transaction, so old records are backfilled
// before the first read of the new build.
var jawnos_text_steps = [];

function jawnosTextOpen(cb) {
	if (jawnos_text_db) { cb(jawnos_text_db); return; }
	jawnos_text_waiting.push(cb);
	if (jawnos_text_waiting.length > 1) { return; }
	var done = function (db) {
		jawnos_text_db = db || null;
		var list = jawnos_text_waiting;
		jawnos_text_waiting = [];
		list.forEach(function (fn) { try { fn(jawnos_text_db); } catch (e) { /* one caller's loss */ } });
	};
	if (typeof jawnosIdbOpen !== 'function') { done(null); return; }
	jawnosIdbOpen('jawnos_text', jawnos_text_schema, {
		migrate: function (db) {
			if (!db || !db.objectStoreNames) { return; }
			if (!db.objectStoreNames.contains('drafts')) { db.createObjectStore('drafts'); }
			if (!db.objectStoreNames.contains('versions')) { db.createObjectStore('versions'); }
		},
		steps: jawnos_text_steps,
		onVersionChange: function () { jawnos_text_db = null; }
	}, done);
}

// ---- the conversation a composer's draft belongs to --------------------------
// A draft outlives the window, so it is filed against the conversation, not the
// field: the same person is one conversation however the window was opened.
// Chat and Mailbox walk the same ladder - the pass thread, the surface's own
// step, the phone number, the person, the room - so the walk lives here and
// each composer supplies its own facts.
//
// `surface` is the namespace ('chat', 'mail'), kept in the key so a draft never
// crosses surfaces. `parts` is { thread, phone, contact, section }, already read
// off the window. `step` is the surface's own rung, asked after the thread and
// before the phone: it returns { kind, value } to make that the conversation,
// 'section' when the room files on its own section and must not fall through to
// a person, or nothing to keep walking.
function jawnosDraftConversationKey(surface, parts, step) {
	if (!surface) { return ''; }
	parts = parts || {};
	var section = parts.section || '';
	var at = function (kind, value) { return surface + ':' + kind + ':' + value; };
	if (parts.thread) { return at('thread', parts.thread); }
	var own = (typeof step === 'function') ? step(section) : null;
	if (own === 'section') { return section ? at('section', section) : ''; }
	if (own && own.kind && own.value) { return at(own.kind, own.value); }
	if (parts.phone) { return at('phone', parts.phone); }
	if (parts.contact) { return at('contact', parts.contact); }
	return section ? at('section', section) : '';
}

// ---- the unsent draft --------------------------------------------------------
function jawnosTextDraftPut(key, text, base) {
	if (!key) { return; }
	jawnosTextOpen(function (db) {
		if (!db) { return; }
		try {
			var store = db.transaction('drafts', 'readwrite').objectStore('drafts');
			if (!text) { store.delete(key); return; }
			store.put({ text: String(text), base: (base === undefined ? '' : String(base)), at: Date.now() }, key);
		} catch (e) { /* a full or private store is not the document's loss */ }
	});
}

function jawnosTextDraftGet(key, cb) {
	if (!key) { cb(null); return; }
	jawnosTextOpen(function (db) {
		if (!db) { cb(null); return; }
		try {
			var req = db.transaction('drafts', 'readonly').objectStore('drafts').get(key);
			req.onsuccess = function () {
				var rec = req.result;
				if (!rec || !rec.text) { cb(null); return; }
				cb(rec);
			};
			req.onerror = function () { cb(null); };
		} catch (e) { cb(null); }
	});
}

function jawnosTextDraftClear(key) {
	if (!key) { return; }
	if (jawnos_text_timers[key]) { clearTimeout(jawnos_text_timers[key]); delete jawnos_text_timers[key]; }
	jawnosTextDraftPut(key, '');
}

// Called as the person types. The draft is written a beat after the last key;
// a version is taken on the first pause, then no more often than the gap, so a
// long paragraph leaves a handful of snapshots rather than one per word.
function jawnosTextNote(key, text, base) {
	if (!key) { return; }
	text = String(text == null ? '' : text);
	if (jawnos_text_timers[key]) { clearTimeout(jawnos_text_timers[key]); }
	jawnos_text_timers[key] = setTimeout(function () {
		delete jawnos_text_timers[key];
		jawnosTextDraftPut(key, text, base);
		if (!text) { return; }
		var last = jawnos_text_last[key];
		if (last !== undefined && last === text) { return; }
		jawnos_text_last[key] = text;
		var at = jawnos_text_last[key + '|at'] || 0;
		if (Date.now() - at < jawnos_text_snap_gap) { return; }
		jawnos_text_last[key + '|at'] = Date.now();
		jawnosTextSnapshot(key, text);
	}, jawnos_text_note_delay);
}

// ---- the versions ------------------------------------------------------------
function jawnosTextSnapshot(key, text, force) {
	if (!key) { return; }
	text = String(text == null ? '' : text);
	if (!text) { return; }
	jawnosTextOpen(function (db) {
		if (!db) { return; }
		try {
			var store = db.transaction('versions', 'readwrite').objectStore('versions');
			var req = store.get(key);
			req.onsuccess = function () {
				var rec = req.result || { key: key, list: [] };
				var list = Array.isArray(rec.list) ? rec.list : [];
				var last = list.length ? list[list.length - 1] : null;
				if (!force && last && last.text === text) { return; }
				var cutoff = Date.now() - (jawnos_text_days * 24 * 3600 * 1000);
				list = list.filter(function (v) { return v && v.at && v.at >= cutoff; });
				list.push({ at: Date.now(), text: text });
				while (list.length > jawnos_text_keep) { list.shift(); }
				rec = { key: key, list: list };
				try { store.put(rec, key); } catch (e) {}
			};
		} catch (e) {}
	});
}

function jawnosTextVersions(key, cb) {
	if (!key) { cb([]); return; }
	jawnosTextOpen(function (db) {
		if (!db) { cb([]); return; }
		try {
			var req = db.transaction('versions', 'readonly').objectStore('versions').get(key);
			req.onsuccess = function () {
				var rec = req.result;
				cb((rec && Array.isArray(rec.list)) ? rec.list.slice() : []);
			};
			req.onerror = function () { cb([]); };
		} catch (e) { cb([]); }
	});
}

// ---- the history panel -------------------------------------------------------
// opts.current() -> the text the field holds now
// opts.apply(text) -> put a version back into the field
// opts.base -> the draft base after a restore (the IDE passes the server text)
// opts.label -> what the document is, shown beside the heading
function jawnosTextHistoryShow(key, anchor, opts) {
	if (!key) { return; }
	opts = opts || {};
	if ($('#jawnos_text_history').length) { $('#jawnos_text_history').remove(); }

	var now = (typeof opts.current === 'function') ? String(opts.current() || '') : '';
	var panel = $('<div id="jawnos_text_history" class="jawnos_text_history" role="dialog" aria-label="History"></div>');
	var head = $('<div class="jawnos_text_history_head"></div>');
	head.append($('<span class="jawnos_text_history_title"></span>').text((typeof jawnosT === 'function') ? jawnosT('History') : 'History'));
	if (opts.label) { head.append($('<span class="jawnos_text_history_label"></span>').text(opts.label)); }
	var close = $('<button type="button" class="jawnos_text_history_close" hint="Close">✕</button>');
	head.append(close);
	panel.append(head);

	var list = $('<div class="jawnos_text_history_list"></div>');
	var current = $('<div class="jawnos_text_history_current"></div>');
	current.append($('<div class="jawnos_text_history_when"></div>').text((typeof jawnosT === 'function') ? jawnosT('Now') : 'Now'));
	current.append($('<div class="jawnos_text_history_preview"></div>').text(jawnosTextPreview(now)));
	current.append($('<div class="jawnos_text_history_meta"></div>').text(jawnosTextMeta(now)));
	list.append(current);
	panel.append(list);
	panel.append($('<div class="jawnos_text_history_foot"></div>').text(
		(typeof jawnosT === 'function') ? jawnosT('Restoring keeps the text you have now as a version.') : 'Restoring keeps the text you have now as a version.'
	));

	var closePanel = function () { $(document).off('.jawnos_text_history'); panel.remove(); };
	close.on('click', closePanel);

	var place = function () {
		$('body').append(panel);
		var w = panel.outerWidth() || 420;
		var h = panel.outerHeight() || 320;
		var r = (anchor && anchor.getBoundingClientRect) ? anchor.getBoundingClientRect() : { left: 20, top: 60, bottom: 60, right: 20 };
		var left = Math.max(8, Math.min(r.left, $(window).width() - w - 8));
		var top = r.bottom + 6;
		if (top + h > $(window).height() - 8) { top = Math.max(8, r.top - h - 6); }
		panel.css({ left: left + 'px', top: top + 'px' });
	};

	jawnosTextVersions(key, function (versions) {
		versions.slice().reverse().forEach(function (v) {
			if (!v || !v.text) { return; }
			var row = $('<div class="jawnos_text_history_row"></div>');
			row.append($('<div class="jawnos_text_history_when"></div>').text(jawnosTextWhen(v.at)));
			row.append($('<div class="jawnos_text_history_preview"></div>').text(jawnosTextPreview(v.text)));
			row.append($('<div class="jawnos_text_history_meta"></div>').text(jawnosTextMeta(v.text)));
			var restore = $('<button type="button" class="jawnos_text_history_restore"></button>').text(
				(typeof jawnosT === 'function') ? jawnosT('Restore') : 'Restore'
			);
			restore.on('click', function () {
				var had = (typeof opts.current === 'function') ? String(opts.current() || '') : '';
				if (had) { jawnosTextSnapshot(key, had, true); }
				if (typeof opts.apply === 'function') { opts.apply(v.text); }
				jawnosTextSnapshot(key, v.text, true);
				if (opts.base !== undefined) { jawnosTextDraftPut(key, v.text, opts.base); }
				closePanel();
			});
			row.append(restore);
			list.append(row);
		});
		if (versions.length === 0) {
			list.append($('<div class="jawnos_text_history_empty"></div>').text(
				(typeof jawnosT === 'function') ? jawnosT('Nothing earlier yet.') : 'Nothing earlier yet.'
			));
		}
		place();
	});

	// A press outside closes it; the opening press must not, so arm on the next tick.
	setTimeout(function () {
		$(document).on('mousedown.jawnos_text_history', function (e) {
			if ($(e.target).closest('#jawnos_text_history, .jawnos_text_history_open').length) { return; }
			closePanel();
		});
		$(document).on('keydown.jawnos_text_history', function (e) {
			if (e.key === 'Escape') { closePanel(); }
		});
	}, 0);
}

function jawnosTextPreview(text) {
	var s = String(text == null ? '' : text).replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
	if (!s) { return '—'; }
	return s.length > 140 ? (s.slice(0, 140) + '…') : s;
}

function jawnosTextMeta(text) {
	var s = String(text == null ? '' : text);
	var words = s.split(/\s+/).filter(function (w) { return w.length; }).length;
	return words + ((words === 1) ? ' word' : ' words') + ' · ' + s.length + ((s.length === 1) ? ' character' : ' characters');
}

function jawnosTextWhen(at) {
	var t = parseInt(at, 10) || 0;
	if (!t) { return ''; }
	try {
		return new Date(t).toLocaleString();
	} catch (e) { return ''; }
}

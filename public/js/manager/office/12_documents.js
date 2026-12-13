// --- the local document-model copies ----------------------------------------
// Office keeps the live model of a house spreadsheet or deck in this browser
// (IndexedDB, database jawnos_documents) while the person edits, and puts it
// back when the same document is reopened. It is not the server's record: a
// successful save clears the copy, and a copy whose base names an older saved
// version is kept beside the server's newer model rather than laid over it.
//
// Only the plain model is stored — a JSON text snapshot, the same shape the
// save POST sends. A DOM node, a function or a cyclic reference in the live
// object never reaches IndexedDB. The text fields keep their own drafts and
// versions in jawnos_text (text_history.js); this store holds no words on its
// own, so the two never compete.

var jawnos_doc_db = null;
var jawnos_doc_waiting = [];
var jawnos_doc_timers = {};
var jawnos_doc_delay = 800;
var jawnos_documents_schema = 1;
// A model-shape change is a new step here (see idb.js); it backfills the stored
// JSON before the first read of the new build. Never clear the store on an
// upgrade.
var jawnos_doc_steps = [];

function jawnosDocOpen(cb) {
	if (jawnos_doc_db) { cb(jawnos_doc_db); return; }
	jawnos_doc_waiting.push(cb);
	if (jawnos_doc_waiting.length > 1) { return; }
	var done = function (db) {
		jawnos_doc_db = db || null;
		var list = jawnos_doc_waiting;
		jawnos_doc_waiting = [];
		list.forEach(function (fn) { try { fn(jawnos_doc_db); } catch (e) { /* one caller's loss */ } });
	};
	if (typeof jawnosIdbOpen !== 'function') { done(null); return; }
	jawnosIdbOpen('jawnos_documents', jawnos_documents_schema, {
		migrate: function (db) {
			if (!db || !db.objectStoreNames) { return; }
			if (!db.objectStoreNames.contains('models')) { db.createObjectStore('models'); }
		},
		steps: jawnos_doc_steps,
		onVersionChange: function () { jawnos_doc_db = null; }
	}, done);
}

// The model as plain data. A function or a DOM node in it is dropped (or makes
// the snapshot fail), never stored: the store answers '' and nothing is written.
function jawnosDocPlain(model) {
	if (!model || typeof model !== 'object') { return ''; }
	try { return JSON.stringify(model); } catch (e) { return ''; }
}

function jawnosDocParse(text) {
	if (typeof text !== 'string' || !text) { return null; }
	try {
		var model = JSON.parse(text);
		return (model && typeof model === 'object') ? model : null;
	} catch (e) { return null; }
}

// Does the stored model say the same thing as the live one? A copy that matches
// the saved document exactly has nothing to restore.
function jawnosDocEqual(a, b) {
	var left = jawnosDocPlain(a);
	var right = jawnosDocPlain(b);
	return !!left && left === right;
}

// Write the model now. An empty model removes the copy (same rule as the text
// drafts). A pending debounced note for the key is dropped first: this write is
// the newer one.
function jawnosDocPut(key, model, base) {
	if (!key) { return; }
	if (jawnos_doc_timers[key]) { clearTimeout(jawnos_doc_timers[key]); delete jawnos_doc_timers[key]; }
	var text = jawnosDocPlain(model);
	jawnosDocOpen(function (db) {
		if (!db) { return; }
		try {
			var store = db.transaction('models', 'readwrite').objectStore('models');
			if (!text) { store.delete(key); return; }
			store.put({
				model: text,
				base: (base === undefined || base === null) ? '' : String(base),
				at: Date.now()
			}, key);
		} catch (e) { /* a full or private store is not the document's loss */ }
	});
}

// cb(record) with record { model, base, at }, or cb(null) when there is none.
function jawnosDocGet(key, cb) {
	cb = (typeof cb === 'function') ? cb : function () {};
	if (!key) { cb(null); return; }
	jawnosDocOpen(function (db) {
		if (!db) { cb(null); return; }
		try {
			var req = db.transaction('models', 'readonly').objectStore('models').get(key);
			req.onsuccess = function () {
				var rec = req.result;
				if (!rec) { cb(null); return; }
				var model = jawnosDocParse(rec.model);
				if (!model) { cb(null); return; }
				cb({ model: model, base: String(rec.base || ''), at: Number(rec.at) || 0 });
			};
			req.onerror = function () { cb(null); };
		} catch (e) { cb(null); }
	});
}

function jawnosDocClear(key) {
	if (!key) { return; }
	jawnosDocPut(key, null, '');
}

// Called as the person edits: the model is written a beat after the last edit,
// so a drag or a burst of typing costs one write, not one per change.
function jawnosDocNote(key, model, base) {
	if (!key) { return; }
	if (jawnos_doc_timers[key]) { clearTimeout(jawnos_doc_timers[key]); }
	jawnos_doc_timers[key] = setTimeout(function () {
		delete jawnos_doc_timers[key];
		jawnosDocPut(key, model, base);
	}, jawnos_doc_delay);
}

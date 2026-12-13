// ---- compatible IndexedDB, schema versions and migrations --------------------
// The stores in this tree (text history, coding drafts, Office's virtual models)
// keep their data in IndexedDB, which belongs to the browser and outlives every
// build. The JawnOS VERSION is not the schema version: a build bump changes no
// store and must never touch the data. Bump a store's schema only when a store,
// key or record shape changes, add a migration step, and backfill in the upgrade
// transaction. Never call deleteDatabase on an upgrade.
//
// An older build can meet a database a newer build created (a rollback, a second
// profile, a page served by an old worker). Opening it with the older version
// throws VersionError, so the opener retries without a version and lets the code
// read the stores and fields it knows; extra stores and fields are ignored. That
// is the compatible path, and it never downgrades or clears the database.

// The migration steps that apply to an upgrade from oldVersion to newVersion,
// in version order. A step is { version, up(db, tx) }; up creates what it must
// and backfills the records that already exist.
function jawnosIdbSteps(steps, oldVersion, newVersion) {
	var out = [];
	var from = Number(oldVersion) || 0;
	var to = Number(newVersion) || 0;
	(steps || []).forEach(function (step) {
		if (!step || typeof step.version !== 'number') { return; }
		if (step.version > from && step.version <= to) { out.push(step); }
	});
	out.sort(function (a, b) { return a.version - b.version; });
	return out;
}

// Walk an object store inside an upgrade transaction and let fn return a new
// record (or undefined to leave it). This is the backfill: old records get the
// field a new code path expects, without clearing the store.
function jawnosIdbBackfill(tx, storeName, fn) {
	if (!tx || !storeName || typeof fn !== 'function') { return; }
	var store = tx.objectStore(storeName);
	store.openCursor().onsuccess = function (event) {
		var cursor = event.target.result;
		if (!cursor) { return; }
		var value = fn(cursor.value, cursor.key);
		if (value !== undefined) { cursor.update(value); }
		cursor.continue();
	};
}

function jawnosIdbHasStore(db, name) {
	return !!(db && db.objectStoreNames && db.objectStoreNames.contains(name));
}

// Open a store at this build's schema. spec:
//   migrate(db, oldVersion, newVersion, tx) - create the stores this build needs
//   steps     - [{ version, up(db, tx) }] migrations, run after migrate
//   onVersionChange() - another tab is upgrading; the caller drops its cache
//   onBlocked() - an old tab holds the upgrade open
// cb(db, how) gets 'current' (this build's schema), 'compatible' (the stored
// database is newer; opened without a version and read as it is), 'error' or
// 'unavailable'. A null db is the callers' no-store path.
function jawnosIdbOpen(name, version, spec, cb) {
	spec = spec || {};
	cb = (typeof cb === 'function') ? cb : function () {};
	var settled = false;
	var done = function (db, how) {
		if (settled) { return; }
		settled = true;
		if (db && db.objectStoreNames) {
			db.onversionchange = function () {
				try { db.close(); } catch (e) {}
				if (typeof spec.onVersionChange === 'function') { spec.onVersionChange(); }
			};
		}
		cb(db || null, how || '');
	};
	var open = function (withVersion) {
		var req;
		try {
			req = withVersion ? indexedDB.open(name, version) : indexedDB.open(name);
		} catch (e) { done(null, 'unavailable'); return; }
		req.onupgradeneeded = function (event) {
			var db = req.result;
			var oldVersion = event.oldVersion || 0;
			var newVersion = event.newVersion || version || 0;
			try {
				if (typeof spec.migrate === 'function') { spec.migrate(db, oldVersion, newVersion, req.transaction); }
				jawnosIdbSteps(spec.steps, oldVersion, newVersion).forEach(function (step) {
					try { step.up(db, req.transaction); }
					catch (e) { /* the upgrade aborts; the open's error path answers */ }
				});
			} catch (e) { /* the upgrade aborts; the open's error path answers */ }
		};
		req.onsuccess = function () { done(req.result, withVersion ? 'current' : 'compatible'); };
		req.onerror = function () {
			var err = req.error;
			if (withVersion && err && err.name === 'VersionError') {
				// A newer database exists. Read it as it is; never try to lower it.
				settled = false;
				open(false);
				return;
			}
			done(null, 'error');
		};
		req.onblocked = function () {
			if (typeof spec.onBlocked === 'function') { spec.onBlocked(); }
		};
	};
	open(true);
}

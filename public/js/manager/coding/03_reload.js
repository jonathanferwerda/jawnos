
// ---- a reload must not cost the conversation -----------------------------------
// A script change is the one update that cannot land in place, so for it the tab
// reloads (websocket.js asks first). The chat is saved the moment the page goes -
// beforeunload covers every reload, ours or a press of F5 - and put back when the
// panel is built again.

function jawnosCodingChatSave() {
	try {
		var state = {};
		var drafts = {};
		$('.coding_chat').each(function () {
			var panel = $(this);
			var log = panel.find('.coding_chat_log');
			if (!log.length) { return; }
			// the live line is a snapshot of the run, not part of the conversation:
			// keep it out, or a restored log would show a finished run as working.
			// The review is the run's pending offer too - a restored log must not
			// show a commit that was decided before the reload.
			var saved = log.clone();
			saved.find('.coding_chat_now').remove();
			saved.find('.coding_chat_live').remove();
			saved.find('.coding_chat_review').remove();
			var draft = panel.find('.coding_chat_input').val() || '';
			state[codingChatStorageKey(panel)] = {
				log: saved.html() || '',
				scroll: log[0] ? log[0].scrollTop : 0,
				draft: draft,
				run: panel.data('coding_run') || 0,
				steps: panel.data('coding_steps_shown') || 0
			};
			drafts[codingChatDraftKey(panel)] = draft;
		});
		sessionStorage.setItem('jawnos_coding_chat_state', JSON.stringify(state));
		// The per-conversation draft map is separate from the log state: the IDE's
		// one panel changes threads, so a draft must not follow the mount.
		sessionStorage.setItem('jawnos_coding_chat_drafts', JSON.stringify(drafts));
	} catch (e) { /* losing this is a nicety missed, never an error worth showing */ }
}

function codingChatRestore(panel) {
	if (panel.attr('spawned')) { return; }
	// the IndexedDB draft survives a hard reload that never fired beforeunload
	codingChatDraftRestore(panel);
	var state = null;
	try { state = JSON.parse(sessionStorage.getItem('jawnos_coding_chat_state') || 'null'); } catch (e) { state = null; }
	var mine = state ? state[codingChatStorageKey(panel)] : null;
	if (!mine) { return; }
	// the run and its step count come back too, or a reattach would draw the
	// lines restored above a second time
	panel.data('coding_run', mine.run || 0);
	panel.data('coding_steps_shown', mine.steps || 0);
	if (panel.find('.coding_chat_log').html()) { return; }
	var log = panel.find('.coding_chat_log');
	if (log.length && mine.log) { log.html(mine.log); }
	var input = panel.find('.coding_chat_input');
	if (input.length && !input.val() && mine.draft) { input.val(mine.draft); }
}

// The draft belongs to the conversation, not only to the panel: the IDE's inline
// chat changes threads in one mount, and a draft typed in one must not appear in
// the next. The log key above stays the mount's own (one restored log per panel);
// the draft key adds the conversation.
function codingChatDraftKey(panel) {
	var base = codingChatStorageKey(panel);
	if (!base) { return ''; }
	var conversation = panel.attr('conversation') || '';
	return conversation ? (base + '|' + conversation) : base;
}

// ---- drafts in IndexedDB, saved as the person types ---------------------------
// The beforeunload save is a best effort; a desktop shell that reloads the view,
// or a crash, can take the page without it. This store keeps the text while it is
// typed - debounced, per conversation - so the next load can put it back. It is
// pruned after a week and cleared the moment the message is sent.
var jawnos_draft_db = null;
var jawnos_draft_waiting = [];
var jawnos_draft_timers = {};
var jawnos_drafts_schema = 1;
var jawnos_drafts_steps = [];

function jawnosDraftOpen(cb) {
	if (jawnos_draft_db) { cb(jawnos_draft_db); return; }
	jawnos_draft_waiting.push(cb);
	if (jawnos_draft_waiting.length > 1) { return; }
	var done = function (db) {
		jawnos_draft_db = db || null;
		var list = jawnos_draft_waiting;
		jawnos_draft_waiting = [];
		list.forEach(function (fn) { try { fn(jawnos_draft_db); } catch (e) { /* one caller's loss */ } });
	};
	if (typeof jawnosIdbOpen !== 'function') { done(null); return; }
	jawnosIdbOpen('jawnos_drafts', jawnos_drafts_schema, {
		migrate: function (db) {
			if (db && db.objectStoreNames && !db.objectStoreNames.contains('drafts')) {
				db.createObjectStore('drafts');
			}
		},
		steps: jawnos_drafts_steps,
		onVersionChange: function () { jawnos_draft_db = null; }
	}, done);
}

function jawnosDraftPut(key, text) {
	if (!key) { return; }
	jawnosDraftOpen(function (db) {
		if (!db) { return; }
		try {
			var store = db.transaction('drafts', 'readwrite').objectStore('drafts');
			if (!text) { store.delete(key); }
			else { store.put({ text: String(text), at: Date.now() }, key); }
		} catch (e) { /* a full or private store is not the conversation's loss */ }
	});
}

function jawnosDraftGet(key, cb) {
	if (!key) { cb(''); return; }
	jawnosDraftOpen(function (db) {
		if (!db) { cb(''); return; }
		try {
			var req = db.transaction('drafts', 'readonly').objectStore('drafts').get(key);
			req.onsuccess = function () {
				var rec = req.result;
				if (!rec || !rec.text) { cb(''); return; }
				// a week is enough to recover a lost draft; older text is not one
				if (rec.at && Date.now() - rec.at > 7 * 24 * 3600 * 1000) { cb(''); return; }
				cb(String(rec.text));
			};
			req.onerror = function () { cb(''); };
		} catch (e) { cb(''); }
	});
}

function jawnosDraftClear(key) {
	if (!key) { return; }
	if (jawnos_draft_timers[key]) { clearTimeout(jawnos_draft_timers[key]); delete jawnos_draft_timers[key]; }
	jawnosDraftPut(key, '');
}

// Put a draft back into an empty composer. The sessionStorage copy is written
// on the way out; the IndexedDB copy was written while the person typed, so a
// hard reload that never fired beforeunload still finds it.
function codingChatDraftRestore(panel) {
	var input = panel.find('.coding_chat_input');
	if (!input.length || input.val()) { return; }
	var key = codingChatDraftKey(panel);
	if (!key) { return; }
	var drafts = null;
	try { drafts = JSON.parse(sessionStorage.getItem('jawnos_coding_chat_drafts') || 'null'); } catch (e) { drafts = null; }
	if (drafts && drafts[key]) { input.val(drafts[key]); return; }
	jawnosDraftGet(key, function (text) {
		if (text && !input.val()) { input.val(text); }
	});
}

// A composer saves itself as it is typed; the send paths clear the entry so a
// sent message never comes back as a draft.
$(document).on('input.jawnos_draft', '.coding_chat_input', function () {
	var panel = $(this).closest('.coding_chat');
	var key = codingChatDraftKey(panel);
	if (!key) { return; }
	var text = $(this).val() || '';
	if (jawnos_draft_timers[key]) { clearTimeout(jawnos_draft_timers[key]); }
	jawnos_draft_timers[key] = setTimeout(function () {
		delete jawnos_draft_timers[key];
		jawnosDraftPut(key, text);
	}, 400);
});

window.addEventListener('beforeunload', function () { jawnosCodingChatSave(); });

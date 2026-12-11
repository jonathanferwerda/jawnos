/* [[js-split]]
   notes.js is part 1. The rest live in notes/ in name order:
     01_edit.js - the note's own screen
     02_categories.js - adding, renaming and removing categories
     03_row.js - row clicks, the inline editor, delete, drag, the multi-category
                 filter and the bulk selection
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The Notes app: what the watch heard when it was not a command, plus anything typed
// here. The list comes from the notes table (its own store, not appointments). A
// row shows a one-line heading - the Guide's condensation when a model is
// configured, the server's word cut otherwise - and clicking it opens the whole
// note on a screen of its own. A row can also be dragged onto an appointment
// window to fold into that app's notes, and removed with the two-click X.
$(document).on('click', '#notes_toggle', function() {
	notesMaker();
});

// One Notes window, one view slot. `id` is the window element's id
// (`window_<timestamp>`), the only id that is unique when two Notes windows are
// open: the inner ids (`#notes`, `#notes_list`, ...) repeat in each window, so
// every lookup runs inside the window the caller resolved. The first window
// adopts the legacy globals below, so a single window behaves exactly as before.
var notesWindows = {};
var notesWindowCurrent = '';
// Working copies for the window last resolved. `notesCategoryFilter` (null = all)
// and `notesEditUuid` are that window's view; `notesWindowStore` writes them back
// to its slot so a refresh or a second handler keeps them apart.
var notesCategoryFilter = null;
var notesEditUuid = null;
var notesHeaderObserver = null;

// The composer only writes new notes now (an existing note opens on its own
// screen, with its own Save), so this stays null; the save still names it so an
// edit accidentally routed here would never become a second note. It is not a
// view: every window writes new notes only.
var notesEditing = null;

function notesWindowNewState() {
	return { categoryFilter: null, editUuid: null, headerObserver: null };
}

// Resolve the target for a call: the `.wind` around `node` (an element, a jQuery
// object, the window id `window_<timestamp>` or its timestamp), or - with no node
// - the window last resolved, else the first Notes window. Returns null when no
// Notes window is on the page yet (the opener is about to render one).
function notesWindowResolve(node) {
	var $win = $();
	if (node === undefined) {
		if (notesWindowCurrent) { $win = $('#' + notesWindowCurrent); }
		if (!$win.length) { $win = $('.wind[app="notes"]').first(); }
	}
	else if (typeof node === 'number' || (typeof node === 'string' && /^\d+$/.test(node))) {
		var stamp = String(node);
		$win = $('.wind[app="notes"][timestamp="' + stamp + '"]').first();
		if (!$win.length) { $win = $('#window_' + stamp); }
	}
	else {
		var $node = (node && node.jquery) ? node : $(node);
		if ($node.length) { $win = $node.closest('.wind'); }
		if (!$win.length && typeof node === 'string' && /^[A-Za-z][A-Za-z0-9_\-]*$/.test(node)) { $win = $('#' + node); }
	}
	if (!$win.length || ($win.attr('app') || '') !== 'notes') { return null; }
	var id = String($win.attr('id') || '');
	if (!id) { return null; }
	var state = notesWindows[id];
	if (!state) {
		// The only Notes window on the page adopts the working view, so a single
		// window (or one reopened after the last closed) behaves as before; a
		// second window gets a fresh view of its own.
		var only = $('.wind[app="notes"]').length <= 1;
		state = only ? { categoryFilter: notesCategoryFilter, editUuid: notesEditUuid, headerObserver: notesHeaderObserver } : notesWindowNewState();
		notesWindows[id] = state;
	}
	notesWindowCurrent = id;
	notesCategoryFilter = state.categoryFilter;
	notesEditUuid = state.editUuid;
	notesHeaderObserver = state.headerObserver;
	return { id: id, win: $win, state: state, root: $win.find('.notes_app').first().length ? $win.find('.notes_app').first() : $win.find('#notes') };
}

function notesWindowStore() {
	if (!notesWindowCurrent) { return; }
	var state = notesWindows[notesWindowCurrent];
	if (!state) { return; }
	state.categoryFilter = notesCategoryFilter;
	state.editUuid = notesEditUuid;
	state.headerObserver = notesHeaderObserver;
}

// The window root for a resolved slot, or an empty set when the node is not a
// Notes window (an ajax answer landing after its window closed).
function notesWindowRoot(node) {
	var r = notesWindowResolve(node);
	return r ? r.root : $();
}

function notesMaker(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/notes',
		type: 'GET',
		data: { window_maker: 'yes', timestamp: timestamp },
		success: function(response) {
			if (!response) { return; }
			windowMaker(response);
			var r = notesWindowResolve(timestamp);
			if (!r) { return; }
			notesDraggable(r.win);
			notesCategoryApply(r.win);
			notesHeaderPaint(r.win);
		}
	});
}

// One select's options traded for the freshly rendered ones, keeping the value
// the person already had when it still exists. Used after a list reload so the
// composer and the note screen never offer a category the chips no longer have.
function notesSelectRefresh(select, fresh) {
	if (!select.length || !fresh.length) { return; }
	var keep = select.val();
	select.empty();
	fresh.find('option').each(function() {
		select.append($(this).clone());
	});
	if (keep && select.find('option[value="' + keep + '"]').length) { select.val(keep); }
	else { select.val(select.find('option').first().val() || ''); }
}

// The server pushes notesReload() the moment a note is filed or changed, so an
// open Notes window stays live instead of waiting for a reopen. A category save
// takes the same path: the body (chips and rows) is replaced, the composer and
// note-screen pickers are refreshed from the same render, and the category
// screen is rewritten unless the person is editing in it right now. With no node
// every Notes window is refreshed, each keeping its own filter and scroll; with a
// node only the window it belongs to is.
function notesReload(node) {
	if (node === undefined) {
		$('.wind[app="notes"]').each(function() { notesReload(this); });
		return;
	}
	var r = notesWindowResolve(node);
	if (!r) { return; }
	var w = r.win;
	$.ajax({
		url: '/manager/notes',
		type: 'GET',
		data: { window_maker: 'yes', timestamp: w.attr('timestamp') },
		success: function(response) {
			var doc = $('<div>').html(response);
			// The list scrolls inside the window; a reload must leave each window
			// where the person had it, not jump them back to the top.
			var scroll = w.find('#notes_list').scrollTop();
			// The filter boxes and their counts are redrawn with the rows, so the count a
			// save changes is right without reopening the window; the filter the
			// person is looking through is re-applied after the swap.
			var fresh = doc.find('#notes_body');
			if (fresh.length) { w.find('#notes_body').replaceWith(fresh); }
			else {
				var list = doc.find('#notes_list');
				if (list.length) { w.find('#notes_list').replaceWith(list); }
			}
			w.find('#notes_list').scrollTop(scroll);
			notesSelectRefresh(w.find('#notes_category'), doc.find('#notes_category'));
			notesSelectRefresh(w.find('#notes_edit_category'), doc.find('#notes_edit_category'));
			notesSelectRefresh(w.find('#notes_edit_status'), doc.find('#notes_edit_status'));
			// A category removed on another machine (or by this save) must not leave
			// the filter pointing at a box that no longer exists. The fresh body
			// carries the new boxes, so reconcile against those before applying.
			notesFilterReconcile(w);
			if (!r.root.hasClass('categories_open')) {
				var fresh_categories = doc.find('#notes_categories_view');
				if (fresh_categories.length) { w.find('#notes_categories_view').replaceWith(fresh_categories); }
			}
			// The fresh rows carry blank .time spans; paint them now, in the same
			// frame as the swap, instead of waiting for the next one-second tick.
			// Otherwise the list is briefly one line shorter and then grows.
			if (typeof appointment_chron === 'function') { appointment_chron(); }
			notesDraggable(w);
			notesCategoryApply(w);
			notesHeaderPaint(w);
		}
	});
}

// Enter saves; Shift+Enter is a newline on a desktop. On a phone Enter is a
// newline (as asked), so the Save button is how a phone saves.
$(document).on('keydown', '#notes_input', function(e) {
	if (e.key == 'Enter' && !e.shiftKey && !windowPhoneChecker()) {
		e.preventDefault();
		noteSave(this);
	}
});

$(document).on('click', '#notes_save', function() {
	noteSave(this);
});

// Ctrl+S saves whichever note is being worked on: the edit sheet's own Save
// while it is open, the composer's otherwise - the same two buttons by hand.
// With no node the press belongs to the window holding the focus, else the
// window last resolved (the one the person was working in).
function notesSaveShortcut(node) {
	if (node === undefined && document.activeElement && document.activeElement !== document.body) { node = document.activeElement; }
	var r = notesWindowResolve(node);
	if (!r) { return; }
	if (r.state.editUuid) {
		r.win.find('#notes_edit_save').trigger('click');
		return;
	}
	r.win.find('#notes_save').trigger('click');
}

function noteSave(node) {
	var r = notesWindowResolve(node);
	if (!r) { return; }
	var w = r.win;
	var input = w.find('#notes_input');
	var text = input.val();
	if (text == undefined || text.replace(/\s/g, '') == '') { return; }
	$.ajax({
		url: '/manager/note_save',
		type: 'POST',
		data: { uuid: notesEditing, text: text, category: w.find('#notes_category').val() || '', timestamp: Date.now() },
		success: function(response) {
			input.val('');
			notesEditing = null;
			notesReload();
		}
	});
}

// ---- headings ---------------------------------------------------------------
// The list is one line per note. The server already drew the word cut; the Guide
// is asked for a better heading only when a model is configured (the #notes
// data-header-agent flag), and only for the rows the person can see. The answer
// is cached against the row's signature, so a re-render, a scroll back, or a
// second window does not spend another model call. A saved note gets a new
// signature and its heading is asked for again.
//
// The heading cache and the in-flight set are page-wide: a heading is derived
// from the note's own words, so every window may share the answer without a
// second model call. The observer is per window (it roots at that window's list).
var notesHeaderCache = {};
var notesHeaderPending = {};

function notesHeaderRows(node) {
	var r = notesWindowResolve(node);
	return r ? r.win.find('#notes_list .note') : $();
}

// A fresh heading is the same server data for every window: apply it wherever
// the row with that uuid and signature is showing.
function notesHeaderApply(uuid, sig, header) {
	$('.wind[app="notes"]').each(function() {
		$(this).find('#notes_list .note').each(function() {
			var n = $(this);
			if ((n.attr('uuid') || '') != uuid) { return; }
			if ((n.attr('data-sig') || '') != sig) { return; }
			n.find('.note_text').text(header);
		});
	});
}

// A note that already fits the heading budget IS its heading, so a model call
// could only repeat it. Only the long rows ask the Guide; the rest keep the
// server's own line and cost nothing.
function notesHeaderNeeded(note) {
	var text = note.attr('data-text');
	if (text === undefined) { return true; }
	var line = String(text).replace(/\s+/g, ' ').replace(/^ | $/g, '');
	if (!line.length) { return false; }
	return !(line.length <= 60 && line.split(' ').length <= 12);
}

function notesHeaderRequest(note, node) {
	var r = notesWindowResolve(node);
	if (!r) { return; }
	if ((r.root.attr('data-header-agent') || '0') != '1') { return; }
	if (!notesHeaderNeeded(note)) { return; }
	var uuid = note.attr('uuid') || '';
	var sig = note.attr('data-sig') || '';
	if (!uuid) { return; }
	var cached = notesHeaderCache[uuid];
	if (cached && cached.sig == sig) { return; }
	var key = uuid + ':' + sig;
	if (notesHeaderPending[key]) { return; }
	notesHeaderPending[key] = 'yes';
	$.ajax({
		url: '/manager/note_header',
		type: 'POST',
		data: { uuid: uuid, timestamp: Date.now() },
		success: function(response) {
			delete notesHeaderPending[key];
			if (!response || !response.header) { return; }
			notesHeaderCache[uuid] = { sig: sig, header: response.header };
			notesHeaderApply(uuid, sig, response.header);
		},
		error: function() { delete notesHeaderPending[key]; }
	});
}

function notesHeaderPaint(node) {
	var r = notesWindowResolve(node);
	if (!r) { return; }
	var list = r.win.find('#notes_list');
	if (!list.length) { return; }
	if (notesHeaderObserver) { notesHeaderObserver.disconnect(); notesHeaderObserver = null; }
	var rows = notesHeaderRows(r.win);
	// A cached heading wins over the server's cut; a changed note (a new data-sig)
	// drops the heading it no longer matches instead of showing yesterday's words.
	rows.each(function() {
		var n = $(this);
		var uuid = n.attr('uuid') || '';
		var sig = n.attr('data-sig') || '';
		if (!uuid) { return; }
		if (notesHeaderCache[uuid] && notesHeaderCache[uuid].sig == sig) {
			n.find('.note_text').text(notesHeaderCache[uuid].header);
		}
		else { delete notesHeaderCache[uuid]; }
	});
	if ((r.root.attr('data-header-agent') || '0') != '1') { notesWindowStore(); return; }
	if (typeof IntersectionObserver !== 'function') {
		rows.each(function() { notesHeaderRequest($(this), r.win); });
		notesWindowStore();
		return;
	}
	// Only the rows on screen ask: a long notebook does not become one model call
	// per note, and opening a category is what fetches that category's rows. The
	// observer roots at this window's list and answers back into this window.
	notesHeaderObserver = new IntersectionObserver(function(entries) {
		for (var i = 0; i < entries.length; i++) {
			if (entries[i].isIntersecting) { notesHeaderRequest($(entries[i].target), r.win); }
		}
	}, { root: list[0], rootMargin: '160px 0px' });
	rows.each(function() { notesHeaderObserver.observe(this); });
	notesWindowStore();
}

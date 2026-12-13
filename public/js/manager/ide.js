// The IDE as a window, not a page. Everything a person changes here - the
// unfolded folders, the open files and the active tab, the pane in front, the
// scroll and the sidebars - belongs to one window, so it is kept under that
// window's own id. A `.wind` id is unique; every entry point resolves its
// window from the element it was called on (or `document.currentScript` while
// the window's template is still parsing) and every query is scoped to it.
//
// A few pieces are deliberately house-wide rather than per-window: the file's
// stored content, the remembered folder/scroll/view settings the server writes
// so the next open comes back as it was left, and the coding chat's server-side
// conversation. Those name the record, not the view; two windows reading the
// same file share the record but keep their own cursor, tab and tree.

var ideStates = {};

// Resolve the `.wind` a node lives in, the one currently parsing its template,
// or nothing. Never fall back to `$('#ide')`: repeated ids make that the first
// window on the page.
function ideWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

// A selector scoped to the window. Class selectors are used everywhere here,
// because jQuery resolves a bare `#id` through the document's first match even
// when the context is an element; two windows repeat those ids on purpose.
function ideSelect(win, selector) {
	var w = ideWind(win);
	return w.length ? w.find(selector) : $();
}

// The window in front among the IDE windows, for entry points that are handed
// no element at all (a keyboard shortcut, a restore pass).
function ideFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="ide"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="ide"]').last();
}

function ideWindowOr(el) {
	var w = ideWind(el);
	return w.length ? w : ideFrontWindow();
}

// The window a server response was rendered into: its `.wind` id is unique, so
// this is the one lookup that may safely use the id.
function ideResponseWindow(response) {
	var html = (response && typeof response === 'object' && response.html) ? response.html : response;
	var id = '';
	try {
		var template = document.createElement('template');
		template.innerHTML = String(html || '');
		var kids = template.content.children;
		for (var i = 0; i < kids.length; i++) {
			if (kids[i].classList && kids[i].classList.contains('wind')) {
				id = kids[i].getAttribute('id') || '';
				break;
			}
		}
	}
	catch (e) { id = ''; }
	var found = id ? document.getElementById(id) : null;
	return found ? $(found) : $();
}

function ideState(win) {
	var w = ideWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!ideStates[id]) {
		ideStates[id] = {
			id: id,
			open: {},
			searchActive: false,
			view: 'list',
			cwd: '',
			ocwd: '',
			files: {},
			listScroll: { x: 0, y: 0 },
			editorScroll: {},
			scrollTimer: null,
			searchTimer: null,
			bound: 0
		};
	}
	return ideStates[id];
}

function ideStateFor(win) {
	var w = ideWindowOr(win);
	return ideState(w) || {
		id: '', open: {}, searchActive: false, view: 'list', cwd: '', ocwd: '',
		files: {}, listScroll: { x: 0, y: 0 }, editorScroll: {}, scrollTimer: null,
		searchTimer: null, bound: 0
	};
}

// The folder this window is working in. The template sets it at boot; a folder
// change moves it for this window only.
function ideStateCwd(win, cwd) {
	var st = ideState(win);
	if (!st) { return; }
	st.cwd = cwd || '';
	st.ocwd = cwd || '';
}

function ideStateView(win, view) {
	var st = ideState(win);
	if (st) { st.view = (view === 'editor') ? 'editor' : 'list'; }
}

function ideOpenInit(list, win) {
	var st = ideState(win);
	if (!st) { return; }
	st.open = {};
	if (list && list.length) {
		for (var i = 0; i < list.length; i++) { st.open[list[i]] = true; }
	}
}

function ideRowVisible(location, win) {
	var st = ideStateFor(win);
	if (st.searchActive || !location) { return true; }
	var parent = ideSelect(win, '.ide_file[type="folder"][file="' + location + '"]');
	if (parent.length < 1) { return true; }
	if (!st.open[location]) { return false; }
	return ideRowVisible(parent.attr('location'), win);
}

function ideApplyVisibility(win) {
	var st = ideStateFor(win);
	if (st.searchActive) { return; }
	ideSelect(win, '.ide_file').each(function() {
		var row = $(this);
		if (ideRowVisible(row.attr('location'), win)) { row.show(); }
		else { row.hide(); }
	});
}

function ideFolderSet(file, status, quiet, win) {
	var st = ideStateFor(win);
	if (status == 'open') { st.open[file] = true; }
	else { delete st.open[file]; }
	ideApplyVisibility(win);
	if (!quiet) {
		$.ajax({
			url: '/manager/ide/folder_toggle',
			type: 'POST',
			data: { folder: file, status: status, timestamp: Date.now() }
		});
	}
}

function ideFolderExpand(sel, quiet, done) {
	var win = ideWind(sel);
	var st = ideState(win);
	if (!st) { return; }
	var file = sel.attr('file');
	sel.attr('status', 'open');
	st.cwd = file;
	ideFolderSet(file, 'open', quiet, win);
	if (sel.attr('loaded') == 'yes' || ideSelect(win, '.ide_file[location="' + file + '"]').length > 0) {
		sel.attr('loaded', 'yes');
		ideApplyVisibility(win);
		if (done) { done(); }
		return;
	}
	$.ajax({
		url: '/manager/ide/folder_open',
		type: 'POST',
		data: { folder: file, timestamp: Date.now() },
		success: function(response) {
			sel.attr('loaded', 'yes');
			if (response && response.html) { sel.after(response.html); }
			ideApplyVisibility(win);
			if (done) { done(); }
		},
		error: function() { if (done) { done(); } }
	});
}

function ideFolderCollapse(sel, quiet) {
	var win = ideWind(sel);
	var st = ideState(win);
	if (!st) { return; }
	var file = sel.attr('file');
	var location = sel.attr('location');
	sel.attr('status', 'closed');
	st.cwd = location || st.ocwd;
	ideFolderSet(file, 'closed', quiet, win);
}

// Unfold the remembered folders parent-first, so a child's row exists by the
// time its own unfold is asked for.
function ideRestoreFolders(win) {
	var st = ideStateFor(win);
	if (st.searchActive) { return; }
	var list = [];
	for (var k in st.open) { list.push(k); }
	list.sort(function(a, b) { return a.length - b.length; });
	(function step(i) {
		if (i >= list.length) { return; }
		var sel = ideSelect(win, '.ide_file[type="folder"][file="' + list[i] + '"]');
		if (sel.length < 1 || sel.attr('status') == 'open') { step(i + 1); return; }
		ideFolderExpand(sel, true, function() { step(i + 1); });
	})(0);
}

// ---- remembered scroll ---------------------------------------------------
// The file list's own scroll and each open file's editor scroll come back with
// the window. Scroll does not bubble, so each element is bound where it is
// built rather than delegated from the document. The copy in hand is per
// window; the copy the server keeps is house-wide and only seeds the next open.
var ideScrollStates = {};

function ideScrollBucket(win) {
	var st = ideStateFor(win);
	if (!ideScrollStates[st.id]) {
		ideScrollStates[st.id] = { list: st.listScroll, editor: st.editorScroll, timer: null };
	}
	return ideScrollStates[st.id];
}

function ideScrollInit(list, editor, win) {
	var st = ideStateFor(win);
	st.listScroll = (list && typeof list.x == 'number' && typeof list.y == 'number') ? { x: list.x, y: list.y } : { x: 0, y: 0 };
	st.editorScroll = (editor && typeof editor == 'object') ? editor : {};
	var bucket = ideScrollBucket(win);
	bucket.list = st.listScroll;
	bucket.editor = st.editorScroll;
	bucket.timer = null;
}

function ideScrollPersist(win) {
	var st = ideStateFor(win);
	settingSetter({ app: 'ide', setting: 'list_scroll', value: JSON.stringify(st.listScroll) });
	settingSetter({ app: 'ide', setting: 'editor_scroll', value: JSON.stringify(st.editorScroll) });
}

function ideScrollQueued(win) {
	var bucket = ideScrollBucket(win);
	clearTimeout(bucket.timer);
	bucket.timer = setTimeout(function() { ideScrollPersist(win); }, 700);
}

function ideListScrollApply(win) {
	var st = ideStateFor(win);
	var l = ideSelect(win, '.ide_list');
	if (l.length) { l.scrollTop(st.listScroll.y || 0).scrollLeft(st.listScroll.x || 0); }
}

function ideEditorScrollCapture(win) {
	var st = ideStateFor(win);
	var c = ideSelect(win, '.ide_content');
	var f = c.attr('file');
	if (!f) { return; }
	st.editorScroll[f] = { x: c.scrollLeft() || 0, y: c.scrollTop() || 0 };
}

// the editor is often still hidden when a file is chosen (the list is showing),
// and a hidden box has no scroll to set - so this runs again once it is shown
function ideEditorScrollApply(file, win) {
	if (!file) { return; }
	var st = ideStateFor(win);
	var s = st.editorScroll[file];
	if (!s) { return; }
	var c = ideSelect(win, '.ide_content');
	c.scrollTop(s.y || 0).scrollLeft(s.x || 0);
	if (typeof ideCodeScroll == 'function') { ideCodeScroll(win); }
}

function ideScrollBind(win) {
	var list = ideSelect(win, '.ide_list')[0];
	var content = ideSelect(win, '.ide_content')[0];
	if (list && !list.ide_scroll_bound) {
		list.ide_scroll_bound = 1;
		list.addEventListener('scroll', function() {
			var st = ideStateFor(win);
			st.listScroll = { x: list.scrollLeft || 0, y: list.scrollTop || 0 };
			ideScrollQueued(win);
		});
	}
	if (content && !content.ide_scroll_bound) {
		content.ide_scroll_bound = 1;
		content.addEventListener('scroll', function() {
			ideEditorScrollCapture(win);
			ideScrollQueued(win);
		});
	}
}

// ---- sidebar ------------------------------------------------------------
// The file tree is a sidebar on a wide window and the whole pane on a phone.
// The menu button hides it on a computer and opens it on a phone. The choice is
// remembered per browser as a starting point; each window then keeps its own.
function ideSidebarStored() {
	try {
		var v = localStorage.getItem('ide_sidebar_files');
		return (v === 'open' || v === 'closed') ? v : '';
	}
	catch (e) { return ''; }
}

function ideSidebarNarrow() {
	return (window.innerWidth || 0) <= 760;
}

function ideRoot(win) {
	return ideSelect(win, '.ide_root').first();
}

function ideSidebarOpen(win) {
	return (ideRoot(win).attr('data-ide-sidebar') || '') === 'open';
}

function ideSidebarSet(open, win) {
	open = !!open;
	ideRoot(win).attr('data-ide-sidebar', open ? 'open' : 'closed');
	try { localStorage.setItem('ide_sidebar_files', open ? 'open' : 'closed'); } catch (e) { /* remembering is a nicety */ }
	if (open) { ideListScrollApply(win); }
}

function ideSidebarToggle(win) {
	if (typeof ideAgentSidebarToggle === 'function' && ideSelect(win, '.ide_agent_root').length) { ideAgentSidebarToggle(win); return; }
	ideSidebarSet(!ideSidebarOpen(win), win);
}

function ideSidebarInit(win) {
	var stored = ideSidebarStored();
	var open = stored ? (stored === 'open') : !ideSidebarNarrow();
	ideRoot(win).attr('data-ide-sidebar', open ? 'open' : 'closed');
}

function ideViewShow(which, win) {
	// Both panes are in the DOM; the sidebar state decides which is visible.
	// A phone shows one at a time, a computer shows both unless the tree is hidden.
	if (which == 'editor') {
		if (ideSidebarNarrow()) { ideSidebarSet(false, win); }
		ideEditorScrollApply(ideSelect(win, '.ide_content').attr('file'), win);
	}
	else {
		ideSidebarSet(true, win);
		ideListScrollApply(win);
	}
}

function ideViewChoose(which, win) {
	ideViewShow(which, win);
	var st = ideStateFor(win);
	if (st.view != which) {
		st.view = which;
		// the server's settings name the pane to come back to; it is house-wide,
		// so the last window to choose owns the next open, not this click
		settingSetter({ app: 'ide', setting: 'view', value: which });
	}
}

// one move in: the words and the file they belong to, so the colours and the
// caret can never disagree about what is open
function ideContentSet(text, file, win) {
	var w = ideWindowOr(win);
	ideEditorScrollCapture(w);
	var c = ideSelect(w, '.ide_content');
	c.val(text).attr('file', file || '');
	if (typeof ideCodeRefresh == 'function') { ideCodeRefresh(w); }
	ideEditorScrollApply(file || '', w);
}

// ---- the unsent text and its history --------------------------------------
// The editor's own textarea is not upgraded (it is a code surface), so it uses
// the shared text store directly: a draft as it is typed, a version every few
// seconds of work, and a History button in the navbar. The base is the text the
// file had when it was opened, so a draft is only put back over the same file
// it was typed on; a file that moved underneath keeps the server text and the
// draft waits in History.
var ideDraftBases = {};

function ideDraftRestore(win, file, serverText) {
	if (!file) { return; }
	ideDraftBases[file] = String(serverText == null ? '' : serverText);
	if (typeof jawnosTextDraftGet !== 'function') { return; }
	var key = 'ide:' + file;
	jawnosTextDraftGet(key, function (rec) {
		if (!rec || !rec.text || rec.text === serverText) { return; }
		var w = ideWind(win);
		var content = ideSelect(w, '.ide_content');
		if ((content.attr('file') || '') !== file) { return; }
		var say = function (text) {
			if (typeof jawnosUpdateNote === 'function') {
				jawnosUpdateNote((typeof jawnosT === 'function') ? jawnosT(text) : text);
			}
		};
		if (String(rec.base || '') !== String(serverText || '')) {
			say('Unsaved text from an earlier version is kept in History');
			return;
		}
		ideContentSet(rec.text, file, w);
		say('Restored unsaved text');
	});
}

$(document).on('click', '.ide_history', function() {
	var win = ideWindowOr(this);
	var content = ideSelect(win, '.ide_content');
	var file = content.attr('file') || '';
	if (!file || typeof jawnosTextHistoryShow !== 'function') { return; }
	var key = 'ide:' + file;
	jawnosTextHistoryShow(key, this, {
		label: file,
		base: ideDraftBases[file] || '',
		current: function () { return content.val(); },
		apply: function (text) {
			ideContentSet(text, file, win);
			if (typeof jawnosTextDraftPut === 'function') {
				jawnosTextDraftPut(key, text, ideDraftBases[file] || '');
			}
		}
	});
});



// ---- Detach: stay on this build while reviewing ---------------------------
// The switch is per screen (localStorage, beside Auto-reload), so every IDE
// window on this browser shows the same state. It pins the manager's scripts:
// the editor, the tree and the chat still call the running server, so the code
// under review stays current, while a landed script change waits as the update
// note instead of taking the window away.
function ideHoldPaint(win) {
	var w = ideWind(win);
	if (!w.length) { return; }
	var on = (typeof jawnosUpdateHold === 'function') ? jawnosUpdateHold() : false;
	w.find('.ide_hold').toggleClass('active', on).attr('aria-pressed', on ? 'true' : 'false');
}

function ideHoldToggle(win) {
	if (typeof jawnosUpdateHoldSet !== 'function') { return; }
	var on = !jawnosUpdateHold();
	jawnosUpdateHoldSet(on);
	$('.wind[app="ide"]').each(function () { ideHoldPaint($(this)); });
	if (typeof jawnosUpdateNote === 'function') {
		var say = on ? 'Staying on this build' : 'Following new builds again';
		jawnosUpdateNote((typeof jawnosT === 'function') ? jawnosT(say) : say);
	}
}

$(document).on('click', '.ide_hold', function() {
	ideHoldToggle(ideWindowOr(this));
});



$(document).on('click', '#ide_toggle', function() {
	ideFolderSelector(undefined, undefined, ideWind(this));
});

$(document).on('click', '#ide_hamburger', function() {
	ideSidebarToggle(ideWindowOr(this));
});

$(document).on('click', '.ide_file', function(e) {
	if (!$(e.target).hasClass('ide_file_delete')) { 
		var sel = $(this);
		var win = ideWindowOr(sel);
		var file = sel.attr('file');
		var status = sel.attr('status');
		var location = sel.attr('location');
		var st = ideStateFor(win);
		if (sel.attr('type') == 'folder') {
			if (st.searchActive) {
				// search already drew the whole matching tree; a folder just folds
				// its branch
				if (status == 'closed') {
					ideSelect(win, '.ide_file[location="' + file + '"]').show();
					sel.attr('status','open');
				}
				else {
					ideSelect(win, '.ide_file[location="' + file + '"]').hide();
					sel.attr('status','closed');
				}
			}
			else if (status == 'closed') {
				ideFolderExpand(sel);
			}
			else {
				ideFolderCollapse(sel);
			}
		}
		else {
			ideFileOpen({
				sel: sel,
				file: file,
				location: location,
				win: win
			});
		}
	}
});

function ideFileOpen(data) {
	if (!data) { return; }
	var sel = data['sel'];
	var location = data['location'];
	var timestamp = Date.now();
	var file = data['file'];
	var win = data['win'] ? ideWind(data['win']) : (sel ? ideWind(sel) : ideFrontWindow());
	if (!win.length) { return; }
	var st = ideState(win);
	if (!st) { return; }
	ideSelect(win, '.ide_sidebar[status="active"]').attr('status', 'closed');
	console.log('ide file open');
	$.ajax({
		url: '/manager/ide/file_open',
		type: 'GET',
		data: { location: location, timestamp: timestamp, file: file },
		success: function(response) {
			console.log(response);
			if (response['open_app']) {
				if (response['files'] && response['open_app'] == 'gallery') {
					image_number = numeral(response['file_number']).value();
					console.log(image_number + ' is the image_number');
					imageViewer({ 'files': response['files'], loadImages: 1, shuffle: 'off' });
				}
				else if (response['open_app'] == 'office') {
					if (/\.enc$/i.test(response['file'] || '')) {
						if (typeof jawnosOfficeReadOnly == 'function') {
							jawnosOfficeReadOnly(response['file'], response['type'] || 'office', response['office_surface']);
						}
					}
					else if (typeof officeOpenFile == 'function') {
						officeOpenFile(response['file'], response['type'] || 'office', response['office_surface']);
					}
				}
			}
			else {
				ideSelect(win, '.ide_tab.active').removeClass('active');
				if (ideSelect(win, '.ide_tab[file="' + file + '"]').length >= 1) {
					ideSelect(win, '.ide_tab[file="' + file + '"]').addClass('active');
				}
				else {
					ideSelect(win, '.ide_navbar').append(response['tab']);
				}
				ideContentSet(response.content, response['file'], win);
				if (sel) {
					sel.attr('status', 'active');
				}
				st.files[response['file']] = response;
				ideDraftRestore(win, response['file'], response.content);
				// the server's active_tab names the file a future open should restore;
				// two windows share that one record, not this window's tab strip
				settingSetter({ 'app': 'ide', 'setting': 'active_tab', 'value': file });
				ideViewChoose('editor', win);
			}
		}
	});
}

$(document).on('change', '#ide_folder_selector', function() {
	var folder = $(this).val();
	ideFolderSelector(folder, undefined, ideWindowOr(this));
});

$(document).on('click', '.ide_project_add_toggle', function() {
	var form = $(this).closest('.ide_list').find('.ide_project_add_form');
	var open = form.css('display') === 'none';
	form.css('display', open ? 'block' : 'none');
	$(this).attr('aria-expanded', open ? 'true' : 'false');
});

function ideProjectSubmit(form, extra) {
	var win = ideWindowOr(form);
	var selector = ideSelect(win, '.ide_folder_selector');
	var field = function(cls) { return form.find('.' + cls).val() || ''; };
	var data = {
		name: field('ide_project_name'),
		label: field('ide_project_label'),
		path: field('ide_project_path'),
		base_ref: field('ide_project_base'),
		kind: field('ide_project_kind'),
		test_command: field('ide_project_test'),
		cloudsync: form.find('.ide_project_cloudsync').prop('checked') ? '1' : '0'
	};
	$.each(extra || {}, function(k, v) { data[k] = v; });
	$.post('/manager/coding/project', data, function(r) {
		if (r && r.needs_create) {
			form.find('.ide_project_create_text').text('Folder ' + r.path + ' does not exist yet. Create it?');
			form.find('.ide_project_create_prompt').css('display', 'block');
			form.find('.ide_project_add_error').text('');
			return;
		}
		if (!r || !r.ok || !r.project) {
			form.find('.ide_project_add_error').text((r && r.error) || 'Could not add that project.');
			return;
		}
		form.find('.ide_project_add_error').text('');
		form.find('.ide_project_create_prompt').css('display', 'none');
		var path = r.project.path;
		if (!selector.find('option').filter(function() { return $(this).val() === path; }).length) {
			selector.append($('<option></option>').val(path).text(r.project.label || r.project.name));
		}
		// The change rebuilds this window from the server, with the new
		// project among its roots and already chosen.
		selector.val(path).trigger('change');
	});
}

$(document).on('click', '.ide_project_add', function() {
	ideProjectSubmit($(this).closest('.ide_project_add_form'), {});
});

$(document).on('click', '.ide_project_create_yes', function() {
	var form = $(this).closest('.ide_project_add_form');
	ideProjectSubmit(form, {
		create: '1',
		cloudsync: form.find('.ide_project_create_cloudsync').prop('checked') ? '1' : '0'
	});
});

$(document).on('click', '.ide_project_create_no', function() {
	$(this).closest('.ide_project_add_form').find('.ide_project_create_prompt').css('display', 'none');
});

$(document).on('click', '.ide_project_remove', function() {
	var row = $(this).closest('.ide_project_row');
	var name = $(this).data('name') || row.data('name') || '';
	var path = row.data('path') || '';
	var selector = ideSelect(ideWindowOr(this), '.ide_folder_selector');
	var wasSelected = selector.val() === path;
	$.post('/manager/coding/project', { remove: '1', name: name }, function(r) {
		if (!r || !r.ok) { return; }
		row.remove();
		selector.find('option').filter(function() { return $(this).val() === path; }).remove();
		if (wasSelected) {
			selector.val('./').trigger('change');
		}
	});
});

function ideFolderSelector(folder, search, win) {
	var timestamp = Date.now();
	var source = ideWind(win);

	$.ajax({
		url: '/manager/ide/folder_selector',
		type: 'POST',
		data: { folder: folder, timestamp: timestamp, search: search },
		success: function(response) {
			windowMaker(response.html, null, source.length ? source : null);
			var w = ideResponseWindow(response);
			if (!w.length) { w = source; }
			if (!w.length) { w = ideFrontWindow(); }
			if (!w.length) { return; }
			var st = ideState(w);
			if (!st) { return; }
			st.searchActive = (ideSelect(w, '.ide_search').val() || '') !== '';
			ideOpenInit(response.open_folders, w);
			ideTabPopulator(response, w);
			ideScrollBind(w);
			ideRestoreFolders(w);
			// a search or a chosen root shows the list; a plain open returns to
			// whichever pane was last up
			if ((typeof folder != 'undefined' && folder !== '') || st.searchActive) { ideViewChoose('list', w); }
			else { ideViewShow(st.view, w); }
		}
	});
}

function ideTabPopulator(response, win) {
	var w = win ? ideWind(win) : ideResponseWindow(response);
	var st = ideState(w);
	if (!st) { return; }
	$.each(response.tabs, function(i,v) {
		// keep the tab's content in hand before asking the tab to settle: the file
		// row for it may not be on screen yet (a lazy tree has to unfold to it)
		st.files[v.file] = v;
		if (response.settings.active_tab == i) {
			ideSelect(w, '.ide_tab[file="' + v.file + '"]').trigger('click');
		}
	});
}

$(document).on('keyup', '#ide_search', function(e) {
	var win = ideWindowOr(this);
	var search = $(this).val();
	var folder = ideSelect(win, '.ide_folder_selector').val();
	var timestamp = Date.now();
	var st = ideStateFor(win);
	clearInterval(st.searchTimer);
	if (e.keyCode == 13) {
		ideFolderSelector(folder, search, win);
		ideSelect(win, '.ide_search').focus();

	}
});

$(document).on('click', '.ide_file_delete', function() {

	var b = $(this);
	var win = ideWindowOr(b);
	var armed = b.attr('armed');
	var file = b.attr('file');
	var type = b.attr('type');

	if (armed == 'yes') {
		$.ajax({
			url: '/manager/ide/file_delete',
			type: 'POST',
			data: { file: file, type: type },
			success: function(response) {
				if (response.file) {
					ideSelect(win, '.ide_close_tab[file="' + file + '"]').trigger('click');
					ideSelect(win, '.ide_file[file="' + file + '"]').remove();
				}
			}
		});
	}
	else {
		b.attr('armed', 'yes');
		var bgcolor = b.css('background-color');
		b.css({'background-color': 'red' });
		setTimeout(function() {
			b.css({'background-color': bgcolor });
			b.attr('armed', 'no');			
		},2000);
	}
});


// input, not keyup: a paste belongs to the file just as much as a keystroke,
// and the tab written by the keydown below never sees a keyup of its own
$(document).on('input', '#ide_content', function() {
	var win = ideWindowOr(this);
	var st = ideStateFor(win);
	var t = $(this).val();
	var file = $(this).attr('file');
	if (typeof st.files[file] != "undefined") {
		st.files[file]["content"] = t;
	}
	if (file && typeof jawnosTextNote === 'function') {
		jawnosTextNote('ide:' + file, t, ideDraftBases[file] || '');
	}
});

// A leave takes a version even if the typing pause never came.
$(document).on('blur', '#ide_content', function() {
	var file = $(this).attr('file') || '';
	if (file && typeof jawnosTextSnapshot === 'function') {
		jawnosTextSnapshot('ide:' + file, $(this).val(), true);
	}
});

$(document).on('click', '#ide_new', function() {
	var win = ideWindowOr(this);
	var st = ideStateFor(win);
	jawnosAlert('<h1>Gonna make a new file!</h1><h4>Folder: ' + st.cwd + '</h4><input id="ide_new_file_namer"><button id="ide_new_file_create" class="hover">Create</button>');
});

$(document).on('click', '#ide_new_file_create', function() {
	var win = ideFrontWindow();
	var st = ideStateFor(win);
	var file = $('#ide_new_file_namer').val();
	var filename = st.cwd + '/' + file;
	var timestamp = Date.now();
	$.ajax({ 
		url: '/manager/ide/file_create',
		type: 'POST',
		data: { filename: filename, timestamp: timestamp },
		success: function(response) {
			jawnosAlertClose();
			ideFolderSelector(st.cwd, undefined, win);
			var openerAttempts = 0;
			var opener = setInterval(function() {
				openerAttempts++;
				var f = ideSelect(win, '.ide_file[location="' + st.cwd + '"][file="' + filename + '"]');
				if (f.length > 0) {
					f.trigger('click');
					clearInterval(opener);
				}
				else if (openerAttempts >= 30) {
					// give up after 15s so a file that never renders can't leak an interval
					clearInterval(opener);
				}
			},500);
		}
	});
});

function ideSaveFlash(button) {
	if (!button || !button.length) { return; }
	var cbg = button.css('background-color');
	button.css({ 'background-color': 'green' });
	setTimeout(function() {
		button.css({ 'background-color': cbg });
	}, 500);
}

function ideSaveFile(file, content, done) {
	$.ajax({
		url: '/manager/ide/save',
		type: 'POST',
		data: { timestamp: Date.now(), file: file, content: content },
		success: function(response) {
			if (response.status == 'success' && typeof done === 'function') {
				if (typeof jawnosTextDraftClear === 'function') { jawnosTextDraftClear('ide:' + file); }
				if (typeof jawnosTextSnapshot === 'function') { jawnosTextSnapshot('ide:' + file, content, true); }
				ideDraftBases[file] = String(content == null ? '' : content);
				done();
			}
		}
	});
}

// Save the open file. With no file open there is nothing to write to, so ask
// for a name and put the editor's words there in the folder on screen.
function ideSave(button) {
	// a shortcut is handed no element of its own, and `#ide_save` names the
	// first save button on the page: save the window in front, which is the one
	// the shortcut was pressed in
	var win = ideFrontWindow();
	if (!win.length && button && button.length) { win = ideWind(button); }
	var st = ideStateFor(win);
	var idecwd = st.cwd;
	var content = ideSelect(win, '.ide_content').val();
	var file = ideSelect(win, '.ide_content').attr('file');
	if (!file) {
		jawnosPrompt(jawnosT('File name'), '', function (name) {
			if (!name) { return; }
			var path = idecwd + '/' + name;
			ideSaveFile(path, content, function() {
				ideSaveFlash(button);
				ideFileOpen({ file: path, location: idecwd });
			});
		});
		return;
	}
	ideSaveFile(file, content, function() { ideSaveFlash(button); });
}

$(document).on('click', '#ide_save', function() {
	ideSave($(this));
});

$(document).on('click', '.ide_tab', function(e) {

	var win = ideWindowOr(this);
	var st = ideStateFor(win);
	var file = $(this).attr('file');
	if ($(e.target).hasClass('ide_close_tab')) {
		return;
	}
	if (typeof st.files[file] != "undefined") {
		ideContentSet(st.files[file]["content"], st.files[file]['file'], win);
	}
	else {
		ideSelect(win, '.ide_file[file="' + file + '"]').trigger('click');
	}
	ideSelect(win, '.ide_tab.active').removeClass('active');
	$(this).addClass('active');
	// the server remembers the active tab for the next open; it is one record,
	// shared by every window, not this window's strip
	settingSetter({ 'app': 'ide', 'setting': 'active_tab', 'value': file });
});

$(document).on('click', '.ide_close_tab', function(e) {
	var timestamp = Date.now();
	var b = $(this);
	var win = ideWindowOr(b);
	var st = ideStateFor(win);
	var t = b.closest('.ide_tab');
	var closing_file = t.attr('file');
	if (t.hasClass('active')) {
		t.removeClass('active');
		var p = t.prev();
		if (!p.hasClass('ide_tab')) {
			p = t.next();
		}
		if (p.length >= 1) {
			p.addClass('active');
			ideContentSet(st.files[p.attr('file')]["content"], st.files[p.attr('file')]['file'], win);
		}
		else {
			ideContentSet('', '', win);
		}
	}
	t.remove();
	delete st.files[b.attr('file')];
	$.ajax({
		url: '/manager/ide/file_close',
		type: 'POST',
		data: { timestamp: timestamp, file: closing_file },
		success: function(response) {}
	});
});

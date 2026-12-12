// The Relational workspace. One board: every construct on the left, the chosen
// construct in the middle with one drop group per social type, and a trash for
// removing a link. The old two-pane matcher is gone; the server hands over the
// whole workspace as JSON and this file draws it.
//
// Adding is deliberately possible two ways: drag a card onto a group (a desk),
// or press the + on a card (a phone, where HTML drag is unreliable). Removing
// is the x on a member, or a drag to the trash.
//
// One board per window. A desk may hold several Relational windows; each owns
// its view (the chosen construct/type, the search, the open details panel and
// the two scroll positions) keyed by the `.wind` id. Shared truth stays shared:
// the construct graph and its links are server records, so a link write is seen
// by every window's next fetch even though each keeps its own view of it.

var relationalState = { focus: '', activeType: 'people', search: '', data: null };
var relationalWindows = {};
var relationalWindowSeeded = false;

// ---- resolving the `.wind` -------------------------------------------------
// An element, a jQuery object, a `window_<stamp>` id or a bare stamp all name
// the same window. The `.wind` id is unique for the page's life, so it is the
// key every per-window slot below uses.
function relationalWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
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

function relationalFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="relational"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="relational"]').last();
}

function relationalWindowFor(el) {
	var w = relationalWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = relationalWind(active);
		if (w.length) { return w; }
	}
	var unready = $('.wind[app="relational"]').filter(function() {
		return $(this).find('[id="relational_workspace"]').length && !$(this).data('relational_ready');
	});
	if (unready.length) { return unready.last(); }
	return relationalFrontWindow();
}

// The view slot for one window. The first window adopts the old page-wide
// globals; every later window starts fresh.
function relationalView(win) {
	var w = relationalWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!relationalWindows[id]) {
		var first = !relationalWindowSeeded;
		relationalWindows[id] = {
			id: id,
			focus: first ? (relationalState.focus || '') : '',
			activeType: first ? (relationalState.activeType || 'people') : 'people',
			search: first ? (relationalState.search || '') : '',
			data: first ? relationalState.data : null,
			detailsOpen: false,
			libraryScroll: 0,
			boardScroll: 0
		};
		relationalWindowSeeded = true;
	}
	return relationalWindows[id];
}

// A selector inside one window. A leading `#` uses the window element's own
// query, because two windows repeat the inner ids on purpose.
function relationalSelect(win, selector) {
	var w = relationalWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

function relationalOpener(focus) {
	relationalState.focus = focus || '';
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/relational',
		type: 'GET',
		data: { window_maker: 'yes', focus: focus || '', timestamp: timestamp },
		success: function(response) {
			relationalInit(response, focus || '');
		}
	});
}

function relationalInit(response, focus) {
	if (typeof response != 'object') {
		var id = (typeof windowMaker === 'function') ? windowMaker(response) : '';
		relationalAfterOpen(id, focus);
		return;
	}
	if (response && response.relationalizer && response.relationalizer.contents) {
		var made = (typeof windowMaker === 'function') ? windowMaker(response.relationalizer.contents) : '';
		relationalAfterOpen(made, focus);
		return;
	}
	if (response && response.ok && response.types) { relationalRender(relationalWindowFor(), response); }
}

// After the window is appended, open its own workspace. The server echoed the
// focus into the shell's data-focus, which is the truth for a restore.
function relationalAfterOpen(id, focus) {
	var win = id ? $('#' + id) : relationalWindowFor();
	setTimeout(function() {
		var w = win && win.length ? win : relationalWindowFor();
		if (!w.length) { return; }
		var shell = relationalSelect(w, '#relational_workspace');
		if (!shell.length) { return; }
		var want = shell.attr('data-focus');
		if (want === undefined || want === null || want === '') { want = focus || ''; }
		relationalWorkspaceOpen(w, want);
	}, 80);
}

function relationalWorkspaceOpen(win, focus) {
	var w = relationalWind(win);
	if (!w.length) { return; }
	var st = relationalView(w);
	var shell = relationalSelect(w, '#relational_workspace');
	if (!st || !shell.length) { return; }
	st.focus = focus || '';
	shell.html('<div class="relational_loading">' + relationalT('Loading…') + '</div>');
	$.ajax({
		url: '/manager/relational/workspace',
		type: 'GET',
		data: { focus: focus || '', timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) { relationalRender(w, response); }
			else { shell.html('<div class="relational_loading">' + relationalT('Could not load the workspace.') + '</div>'); }
		},
		error: function() {
			shell.html('<div class="relational_loading">' + relationalT('Could not load the workspace.') + '</div>');
		}
	});
}

function relationalT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function relationalEsc(value) {
	return $('<div>').text(value === undefined || value === null ? '' : String(value)).html()
		.replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function relationalTypeOptions(data) {
	return (data.types || []).map(function(type) {
		return '<option value="' + relationalEsc(type.sing) + '">' + relationalEsc(type.label) + '</option>';
	}).join('');
}

function relationalCardHtml(st, row, type, hidden) {
	var classes = 'relational_card' + (row.app === st.focus ? ' focus' : '');
	return '<div class="' + classes + '" draggable="true" data-app="' + relationalEsc(row.app) + '" data-type="' + relationalEsc(type.name) + '" data-sing="' + relationalEsc(type.sing) + '"' + (hidden ? ' style="display:none"' : '') + '>'
		+ '<span class="relational_dot" style="background:' + relationalEsc(row.colour || '#9e9e9e') + '"></span>'
		+ '<span class="relational_card_name" data-focus="' + relationalEsc(row.app) + '" title="' + relationalEsc(row.name) + '">' + relationalEsc(row.name) + '</span>'
		+ '<span class="relational_card_type">' + relationalEsc(type.label) + '</span>'
		+ '<button class="relational_card_add" data-app="' + relationalEsc(row.app) + '" data-type="' + relationalEsc(type.name) + '" title="' + relationalEsc(relationalT('Add to the focused construct')) + '">+</button>'
		+ '</div>';
}

function relationalLibraryHtml(st, data) {
	var tabs = (data.types || []).map(function(type) {
		var active = (type.name === st.activeType) ? ' active' : '';
		return '<button class="relational_type_tab' + active + '" data-type="' + relationalEsc(type.name) + '" data-sing="' + relationalEsc(type.sing) + '" hint="Pick a kind; the library shows its cards">'
			+ relationalEsc(type.label) + ' <span class="relational_count">' + type.count + '</span></button>';
	}).join('');
	var cards = [];
	(data.types || []).forEach(function(type) {
		(type.rows || []).forEach(function(row) {
			cards.push(relationalCardHtml(st, row, type, type.name !== st.activeType));
		});
	});
	return '<aside class="relational_library">'
		+ '<div class="relational_library_title">' + relationalEsc(data.labels.library) + '</div>'
		+ '<input id="relational_search" hint="Filter the library by name" class="relational_search_input" placeholder="' + relationalEsc(data.labels.search) + '" value="' + relationalEsc(st.search) + '">'
		+ '<div class="relational_type_tabs">' + tabs + '</div>'
		+ '<div class="relational_add_row">'
		+ '<input id="relational_add_name" hint="Name a new construct" class="relational_add_name" placeholder="' + relationalEsc(data.labels.add_placeholder) + '">'
		+ '<select id="relational_add_type" class="relational_add_type">' + relationalTypeOptions(data) + '</select>'
		+ '<button id="relational_add_button" class="relational_add_button" hint="Add the construct without leaving the board">' + relationalEsc(data.labels.add) + '</button>'
		+ '</div>'
		+ '<div class="relational_cards">' + cards.join('') + '</div>'
		+ '</aside>';
}

function relationalMemberHtml(member) {
	return '<div class="relational_member" draggable="true" data-app="' + relationalEsc(member.app) + '" data-type="' + relationalEsc(member.type) + '" data-sing="' + relationalEsc(member.sing) + '">'
		+ '<span class="relational_dot" style="background:' + relationalEsc(member.colour || '#9e9e9e') + '"></span>'
		+ '<span class="relational_member_name" data-focus="' + relationalEsc(member.app) + '" title="' + relationalEsc(member.name) + '">' + relationalEsc(member.name) + '</span>'
		+ '<button class="relational_member_remove" data-app="' + relationalEsc(member.app) + '" data-type="' + relationalEsc(member.type) + '" title="' + relationalEsc(relationalT('Remove')) + '">&times;</button>'
		+ '</div>';
}

function relationalDetailsLinksHtml(data) {
	var memberships = data.memberships || {};
	var parts = [];
	Object.keys(memberships).forEach(function(name) {
		var list = memberships[name] || [];
		if (!list.length) { return; }
		var type = (data.types || []).filter(function(t) { return t.name === name; })[0] || {};
		parts.push('<div class="relational_details_group"><strong>' + relationalEsc(type.label || name) + ':</strong> '
			+ list.map(function(m) { return relationalEsc(m.name); }).join(', ') + '</div>');
	});
	if (!parts.length) { return ''; }
	return '<div class="relational_details_links"><span>' + relationalEsc((data.labels && data.labels.linked) || 'Linked') + '</span>'
		+ parts.join('') + '</div>';
}

function relationalBoardHtml(st, data) {
	if (!data.focus) { return relationalOverviewHtml(data); }
	var focus = data.focus;
	var portrait = focus.image
		? '<img src="' + relationalEsc(focus.image) + '" alt="">'
		: '<span class="relational_initial" style="background:' + relationalEsc(focus.colour || '#9e9e9e') + '">' + relationalEsc((focus.name || '?').slice(0, 1).toUpperCase()) + '</span>';
	var details = '<div class="relational_details" style="display:none">'
		+ '<label>POS <select class="relational_pos">' + relationalPosOptions(data, focus.pos) + '</select></label>'
		+ '<label>MAB <select class="relational_mab">' + relationalMabOptions(data, focus.mab) + '</select></label>'
		+ relationalDetailsLinksHtml(data)
		+ '</div>';
	var columns = (data.types || []).filter(function(type) {
		return !data.focus || !data.focus.type || type.name !== data.focus.type;
	}).map(function(type) {
		var list = (data.memberships && data.memberships[type.name]) || [];
		var members = list.length ? list.map(relationalMemberHtml).join('') : '<div class="relational_empty">' + relationalEsc(data.labels.empty_members) + '</div>';
		return '<section class="relational_column" data-type="' + relationalEsc(type.name) + '" data-sing="' + relationalEsc(type.sing) + '">'
			+ '<div class="relational_column_head"><span>' + relationalEsc(type.label) + '</span><span class="relational_count">' + list.length + '</span></div>'
			+ '<div class="relational_dropzone" data-type="' + relationalEsc(type.name) + '" data-sing="' + relationalEsc(type.sing) + '" hint="Drop a card here to link it">' + members + '</div>'
			+ '</section>';
	}).join('');
	return '<main class="relational_board">'
		+ '<div class="relational_focus_card">'
		+ '<div class="relational_focus_portrait">' + portrait + '</div>'
		+ '<div class="relational_focus_meta">'
		+ '<div class="relational_focus_type">' + relationalEsc(focus.type_label || '') + '</div>'
		+ '<h2>' + relationalEsc(focus.name) + '</h2>'
		+ '<div class="relational_focus_app">' + relationalEsc(focus.app) + '</div>'
		+ '<div class="relational_focus_actions">'
		+ '<button class="relational_details_toggle">' + relationalEsc(data.labels.details) + '</button>'
		+ (focus.people_uuid ? '<button class="relational_focus_people" data-uuid="' + relationalEsc(focus.people_uuid) + '">' + relationalEsc(data.labels.open_people) + '</button>' : '')
		+ '</div>'
		+ details
		+ '</div>'
		+ '<div class="relational_trash" hint="Drag a member here to end the relationship">' + relationalEsc(data.labels.drop_to_remove) + '</div>'
		+ '</div>'
		+ '<p class="relational_hint">' + relationalEsc(data.labels.focus_hint) + '</p>'
		+ '<div class="relational_columns">' + columns + '</div>'
		+ '</main>';
}

function relationalPosOptions(data, current) {
	return (data.pos_options || []).map(function(option) {
		return '<option value="' + relationalEsc(option.value) + '"' + (option.value === current ? ' selected' : '') + '>' + relationalEsc(option.label) + '</option>';
	}).join('');
}

function relationalMabOptions(data, current) {
	var blank = '<option value=""' + (!current ? ' selected' : '') + '></option>';
	return blank + (data.pos_options || []).map(function(option) {
		return '<option value="' + relationalEsc(option.value) + '"' + (option.value === current ? ' selected' : '') + '>' + relationalEsc(option.label) + '</option>';
	}).join('');
}

function relationalOverviewHtml(data) {
	var cards = (data.types || []).map(function(type) {
		var names = (type.rows || []).slice(0, 6).map(function(row) {
			return '<span class="relational_overview_name" data-focus="' + relationalEsc(row.app) + '">' + relationalEsc(row.name) + '</span>';
		}).join('');
		return '<div class="relational_overview_card" data-type="' + relationalEsc(type.name) + '">'
			+ '<h3>' + relationalEsc(type.label) + '</h3>'
			+ '<div class="relational_overview_count">' + type.count + '</div>'
			+ '<div class="relational_overview_names">' + names + '</div>'
			+ '</div>';
	}).join('');
	return '<main class="relational_board relational_overview">'
		+ '<h2>' + relationalEsc(data.labels.all_constructs) + '</h2>'
		+ '<p class="relational_hint">' + relationalEsc(data.labels.overview) + '</p>'
		+ '<div class="relational_overview_grid">' + cards + '</div>'
		+ '</main>';
}

function relationalRender(win, data) {
	var w = relationalWind(win);
	if (!w.length) { return; }
	var st = relationalView(w);
	if (!st) { return; }
	st.data = data;
	w.data('relational_ready', 1);
	if (!st.activeType || !(data.types || []).some(function(type) { return type.name === st.activeType; })) {
		st.activeType = (data.types && data.types.length) ? data.types[0].name : 'people';
	}
	var shell = relationalSelect(w, '#relational_workspace');
	shell.html('<div class="relational_shell">' + relationalLibraryHtml(st, data) + relationalBoardHtml(st, data) + '</div>');
	relationalSelect(w, '#relational_add_type').val(relationalCurrentSing(st));
	relationalApplyFilter(w);
	if (st.detailsOpen) { relationalSelect(w, '.relational_details').show(); }
	// The two panels' scroll is this window's view, so put it back after a repaint.
	var cards = relationalSelect(w, '.relational_cards');
	if (cards.length) {
		cards.off('scroll.relational').on('scroll.relational', function() { st.libraryScroll = this.scrollTop; });
		cards.scrollTop(st.libraryScroll || 0);
	}
	var board = relationalSelect(w, '.relational_board');
	if (board.length) {
		board.off('scroll.relational').on('scroll.relational', function() { st.boardScroll = this.scrollTop; });
		board.scrollTop(st.boardScroll || 0);
	}
	var active = relationalSelect(w, '.relational_type_tab.active')[0];
	if (active && active.scrollIntoView) { active.scrollIntoView({ inline: 'nearest', block: 'nearest' }); }
}

function relationalCurrentSing(st) {
	var types = (st.data && st.data.types) || [];
	for (var i = 0; i < types.length; i++) {
		if (types[i].name === st.activeType) { return types[i].sing; }
	}
	return '';
}

function relationalApplyFilter(win) {
	var w = relationalWind(win);
	var st = relationalView(w);
	if (!st) { return; }
	var search = (relationalSelect(w, '#relational_search').val() || '').toLowerCase();
	relationalSelect(w, '.relational_card').each(function() {
		var card = $(this);
		var matches = card.attr('data-type') === st.activeType
			&& (!search || card.find('.relational_card_name').text().toLowerCase().indexOf(search) !== -1);
		card.toggle(matches);
	});
}

function relationalLink(win, member, type, movement) {
	var w = relationalWind(win);
	var st = relationalView(w);
	if (!st) { return; }
	if (!st.focus) {
		relationalWorkspaceToast(w, relationalT('Focus a construct first.'));
		return;
	}
	$.ajax({
		url: '/manager/relational/link',
		type: 'POST',
		data: {
			focus: st.focus,
			member: member,
			type: type,
			movement: movement || 'add',
			timestamp: Date.now()
		},
		dataType: 'json',
		success: function(response) {
			if (response && response.ok && response.types) { relationalRender(w, response); }
			else { relationalWorkspaceToast(w, relationalT('Could not save that link.')); }
		},
		error: function() { relationalWorkspaceToast(w, relationalT('Could not save that link.')); }
	});
}

function relationalWorkspaceToast(win, text) {
	var w = relationalWind(win);
	var shell = relationalSelect(w, '#relational_workspace');
	if (!shell.length) { return; }
	var toast = shell.find('#relational_toast');
	if (!toast.length) {
		toast = $('<div id="relational_toast" class="relational_toast"></div>').appendTo(shell);
	}
	toast.text(text).show();
	clearTimeout(toast.data('timer'));
	toast.data('timer', setTimeout(function() { toast.fadeOut(200); }, 2200));
}

$(document).on('click', '#relational_toggle', function() {
	relationalOpener('');
});

$(document).on('click', '.relational_type_tab', function() {
	var w = relationalWind(this);
	var st = relationalView(w);
	if (!st) { return; }
	st.activeType = $(this).attr('data-type');
	relationalSelect(w, '.relational_type_tab').removeClass('active');
	$(this).addClass('active');
	relationalSelect(w, '#relational_add_type').val($(this).attr('data-sing'));
	relationalApplyFilter(w);
});

$(document).on('input', '#relational_search', function() {
	var w = relationalWind(this);
	var st = relationalView(w);
	if (!st) { return; }
	st.search = $(this).val() || '';
	relationalApplyFilter(w);
});

$(document).on('click keypress', '.relational_card_name', function(e) {
	if (e.type === 'keypress' && e.keyCode !== 13) { return; }
	var w = relationalWind(this);
	var focus = $(this).attr('data-focus');
	if (focus) { relationalWorkspaceOpen(w, focus); }
});

$(document).on('click', '.relational_member_name', function() {
	var w = relationalWind(this);
	var focus = $(this).attr('data-focus');
	if (focus) { relationalWorkspaceOpen(w, focus); }
});

$(document).on('click', '.relational_card_add', function(e) {
	e.stopPropagation();
	var w = relationalWind(this);
	var st = relationalView(w);
	if (!st) { return; }
	var app = $(this).attr('data-app');
	var type = $(this).attr('data-type');
	if (!st.focus) {
		relationalWorkspaceOpen(w, app);
		return;
	}
	relationalLink(w, app, type, 'add');
});

$(document).on('click', '.relational_member_remove', function(e) {
	e.stopPropagation();
	var w = relationalWind(this);
	relationalLink(w, $(this).attr('data-app'), $(this).attr('data-type'), 'delete');
});

$(document).on('click', '.relational_details_toggle', function() {
	var w = relationalWind(this);
	var st = relationalView(w);
	var details = $(this).closest('.relational_focus_card').find('.relational_details');
	var open = !details.is(':visible');
	details.toggle(open);
	if (st) { st.detailsOpen = open; }
});

$(document).on('change', '.relational_pos, .relational_mab', function() {
	var w = relationalWind(this);
	var st = relationalView(w);
	if (!st || !st.focus) { return; }
	var setting = $(this).hasClass('relational_pos') ? 'pos' : 'mab';
	var value = $(this).val();
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: { app: st.focus, setting: setting, value: value, timestamp: Date.now() },
		success: function() { relationalWorkspaceOpen(w, st.focus); },
		error: function() { relationalWorkspaceToast(w, relationalT('Could not save that change.')); }
	});
});

$(document).on('click', '.relational_focus_people', function() {
	var uuid = $(this).attr('data-uuid');
	if (uuid && typeof peopleOpener === 'function') {
		peopleOpener();
		setTimeout(function() { if (typeof peoplePersonOpen === 'function') { peoplePersonOpen(uuid); } }, 400);
	}
});

$(document).on('click', '.relational_add_button', function() {
	var w = relationalWind(this);
	var st = relationalView(w);
	if (!st) { return; }
	var name = (relationalSelect(w, '#relational_add_name').val() || '').trim();
	var construct = relationalSelect(w, '#relational_add_type').val() || '';
	if (!name || !construct) { relationalWorkspaceToast(w, relationalT('Type a name first.')); return; }
	$.ajax({
		url: '/manager/relational/adder',
		type: 'POST',
		data: { construct: construct, addition: name, timestamp: Date.now() },
		success: function() {
			relationalSelect(w, '#relational_add_name').val('');
			relationalWorkspaceOpen(w, st.focus);
		},
		error: function() { relationalWorkspaceToast(w, relationalT('Could not add that construct.')); }
	});
});

$(document).on('keypress', '#relational_add_name', function(e) {
	if (e.keyCode === 13) {
		relationalSelect(relationalWind(this), '.relational_add_button').trigger('click');
	}
});

$(document).on('dragstart', '.relational_card, .relational_member', function(e) {
	var data = {
		app: $(this).attr('data-app'),
		type: $(this).attr('data-type'),
		sing: $(this).attr('data-sing'),
		member: $(this).hasClass('relational_member') ? 1 : 0
	};
	e.originalEvent.dataTransfer.setData('text/plain', JSON.stringify(data));
	e.originalEvent.dataTransfer.effectAllowed = 'copyMove';
	$(this).addClass('relational_dragging');
});

$(document).on('dragend', '.relational_card, .relational_member', function() {
	$(this).removeClass('relational_dragging');
	relationalSelect(relationalWind(this), '.relational_drop_active').removeClass('relational_drop_active');
});

$(document).on('dragover', '.relational_dropzone, .relational_trash', function(e) {
	e.preventDefault();
	e.originalEvent.dataTransfer.dropEffect = 'copy';
	$(this).addClass('relational_drop_active');
});

$(document).on('dragleave', '.relational_dropzone, .relational_trash', function() {
	$(this).removeClass('relational_drop_active');
});

$(document).on('drop', '.relational_dropzone, .relational_trash', function(e) {
	e.preventDefault();
	$(this).removeClass('relational_drop_active');
	var w = relationalWind(this);
	var raw = e.originalEvent.dataTransfer.getData('text/plain');
	var data;
	try { data = JSON.parse(raw); } catch (error) { return; }
	if (!data || !data.app) { return; }
	if ($(this).hasClass('relational_trash')) {
		if (data.member) { relationalLink(w, data.app, data.type, 'delete'); }
		return;
	}
	if (data.member) { return; }
	var type = $(this).attr('data-type');
	if (data.type !== type) {
		relationalWorkspaceToast(w, relationalT('Drop it on its own group.'));
		return;
	}
	relationalLink(w, data.app, type, 'add');
});

$(document).on('click', '.relational_overview_card h3, .relational_overview_name', function() {
	var w = relationalWind(this);
	var name = $(this).hasClass('relational_overview_name') ? $(this).attr('data-focus') : '';
	if (name) { relationalWorkspaceOpen(w, name); return; }
	var type = $(this).closest('.relational_overview_card').attr('data-type');
	if (type) {
		var st = relationalView(w);
		if (st) { st.activeType = type; }
		relationalSelect(w, '.relational_type_tab[data-type="' + type + '"]').trigger('click');
	}
});

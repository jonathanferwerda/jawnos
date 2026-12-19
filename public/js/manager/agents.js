// ---- the agents list ----------------------------------------------------------
// Every conversation the Coding agent and the Guide's associate have had, in one
// floating list. Open it by double-pressing the Assistant button - the taskbar
// pin, the start menu's copy, or a panel's own corner icon. A row whose panel is
// on screen is active: press it and the panel comes forward. The rest are
// history: press a row and its thread is re-opened with what was said replayed.
// A history row deletes the way this program deletes - the first press arms it
// red for two seconds, and a second press inside that window throws it away.

// Non-zero while a reload is putting remembered associates back. The assistant
// chunk's open path reads it to keep the saved layer; agents owns the restore
// pass, so the counter lives here and exists before that chunk loads.
var jawnos_assistant_restoring = 0;

function jawnosAgentsPanel() {
	var panel = $('#jawnos_agents');
	if (panel.length) { return panel; }
	panel = $('<div id="jawnos_agents" style="position:fixed;left:40px;top:60px;width:360px;max-height:72%;display:none;flex-direction:column;background:var(--panel);border:2px solid var(--line);border-radius:10px;box-shadow:0 10px 30px rgba(0,0,0,.4);overflow:hidden;z-index:995000;">'
		+ '<div class="jawnos_agents_header" hint="Drag here to move the list" style="display:flex;align-items:center;gap:6px;padding:7px 10px;border-bottom:1px solid var(--line);">'
		+ '<span style="flex:1;font-weight:bold;font-size:14px;opacity:.85;">Agents</span>'
		+ '<span class="jawnos_agents_new_guide hover" hint="A new Guide associate, with its own thread" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:13px;opacity:.7;padding:0 3px;">+ guide</span>'
		+ '<span class="jawnos_agents_new_coding hover" hint="A new Coding agent, with its own thread" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:13px;opacity:.7;padding:0 3px;">+ coding</span>'
		+ '<span class="jawnos_agents_close hover" hint="Close" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:15px;opacity:.7;padding:0 4px;">✕</span>'
		+ '</div>'
		+ '<div class="jawnos_agents_rows" style="flex:1;overflow-y:auto;padding:8px 10px;font-size:14px;line-height:1.35;"></div>'
		+ '</div>');
	$(document.body).append(panel);
	panel.draggable({
		revert: 'false',
		handle: '.jawnos_agents_header',
		// a few pixels of travel before a drag begins (with the touch threshold in
		// touch-threshold.js), so a tap does not move the panel
		distance: 8,
		cancel: '.jawnos_agents_close, .jawnos_agents_new_guide, .jawnos_agents_new_coding, input, button',
		drag: function (e, ui) {
			var w = $(this).outerWidth(), h = $(this).outerHeight();
			var bar = (typeof jawnosTaskbarHeight === 'function') ? jawnosTaskbarHeight() : 0;
			ui.position.left = Math.max(0, Math.min(ui.position.left, $(window).width() - w));
			ui.position.top = Math.max(0, Math.min(ui.position.top, $(window).height() - h - bar));
		},
		stop: function () {
			jawnosPanelPosSave('agents', $(this));
		}
	});
	if (typeof jawnosPanelResizable == 'function') {
		jawnosPanelResizable(panel, 'agents');
	}
	return panel;
}

// Place the list against the button it was called from: underneath it, or just
// above when the button sits near the foot of the screen. Measured after the
// rows are in, so the height is the one the list will really wear. The
// appearance zoom rides on the html element, so a rect (device pixels) and a
// CSS top (content pixels) part ways by that factor - work in content pixels.
function jawnosAgentsPosition(panel) {
	// a list that has been moved keeps that place; one never moved sits against
	// the button it was called from
	if (typeof jawnosPanelPosRestore === 'function' && jawnosPanelPosRestore('agents', panel)) { return; }
	var anchor = panel.data('anchor');
	if (!anchor || !$(anchor).length) { return; }
	var zoom = parseFloat(getComputedStyle(document.documentElement).zoom) || 1;
	if (!(zoom > 0)) { zoom = 1; }
	var rect = $(anchor)[0].getBoundingClientRect();
	var r = { top: rect.top / zoom, bottom: rect.bottom / zoom, left: rect.left / zoom };
	var w = panel.outerWidth(), h = panel.outerHeight();
	var winW = $(window).width() / zoom, winH = $(window).height() / zoom;
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	var below = winH - bar - r.bottom;
	var top = (below >= h + 10) ? (r.bottom + 6) : (r.top - h - 6);
	top = Math.max(6, Math.min(top, winH - bar - h - 6));
	var left = Math.max(6, Math.min(r.left, winW - w - 6));
	panel.css({ left: left + 'px', top: top + 'px' });
}

function jawnosAgentsOpen(anchor) {
	var panel = jawnosAgentsPanel().css('display', 'flex');
	panel.data('anchor', anchor || null).data('position_next', 1);
	jawnosAgentsLoad(panel);
}

// Which conversations have a panel on screen right now (a hidden panel counts -
// pressing its row brings it back rather than making another).
function jawnosAgentsOpenPanels() {
	var open = {};
	$('.assistant_view').each(function () {
		var c = $(this).attr('conversation');
		if (c) { open['guide:' + c] = 1; }
	});
	$('.coding_chat').each(function () {
		var c = $(this).attr('conversation') || $(this).attr('mount');
		if (c) { open['coding:' + c] = 1; }
	});
	return open;
}

// ---- panels the browser remembers ----------------------------------------------
// The server remembers every conversation and its turns, but it does not know
// which panels were on screen when the page was last left. A spawned panel (a
// second associate, a coding chat off the + button) belongs to no layout, so
// without this it stays gone until someone re-opens it from the list above. The
// keys are 'guide:<conversation>' and 'coding:<conversation>'.
function jawnosAgentOpenWrite(list) {
	try {
		if (window.localStorage) { localStorage.setItem('jawnos_agents_open', JSON.stringify(list || [])); }
	} catch (e) { /* private mode or a full quota: remembering is a convenience, not a promise */ }
}

function jawnosAgentOpenList() {
	var list = [];
	try {
		var raw = window.localStorage ? localStorage.getItem('jawnos_agents_open') : null;
		var parsed = raw ? JSON.parse(raw) : null;
		if (Array.isArray(parsed)) {
			for (var i = 0; i < parsed.length; i++) {
				if (typeof parsed[i] === 'string' && parsed[i] && list.indexOf(parsed[i]) < 0) { list.push(parsed[i]); }
			}
		}
	} catch (e) { list = []; }
	return list;
}

function jawnosAgentOpenRemember(key) {
	if (!key || typeof key !== 'string') { return; }
	var list = jawnosAgentOpenList();
	if (list.indexOf(key) >= 0) { return; }
	list.push(key);
	jawnosAgentOpenWrite(list);
}

function jawnosAgentOpenForget(key) {
	if (!key || typeof key !== 'string') { return; }
	var list = jawnosAgentOpenList();
	var at = list.indexOf(key);
	if (at < 0) { return; }
	list.splice(at, 1);
	jawnosAgentOpenWrite(list);
}

// Put back every remembered panel that is not on screen already. It runs once
// the page is ready and twice after it: the window layout comes back over the
// socket (windowRetriever) a beat or two later, and what the layout mounts must
// win - a clone opened too early would otherwise sit beside it as a duplicate.
// A guide panel the layout already ships (the taskbar's own associate) is a
// hidden shell, not an open panel: if it was remembered open, it is the window
// coming back, so it is restored with its thread rather than skipped.
function jawnosAgentOpenRestore() {
	var list = jawnosAgentOpenList();
	if (!list.length) { return; }
	// A remembered associate needs its chunk before this pass can put it back.
	// Load it first, then run the pass again with the real restore, so the flag
	// below spans the work it protects (a stub would return before it runs).
	for (var gi = 0; gi < list.length; gi++) {
		if (list[gi].indexOf('guide:') === 0) {
			if (typeof jawnosLoadApp == 'function' && typeof jawnosAppIsLoaded == 'function' && !jawnosAppIsLoaded('assistant')) {
				jawnosLoadApp('assistant', jawnosAgentOpenRestore);
				return;
			}
			break;
		}
	}
	// a reload pass, not a press: associates opened here keep the z their
	// saved place carries (manager.js), so the counter they would be raised
	// to before the windows arrive cannot bury them under those windows
	if (typeof jawnos_assistant_restoring != 'undefined') { jawnos_assistant_restoring += 1; }
	var open = jawnosAgentsOpenPanels();
	list.forEach(function (key) {
		var bits = key.split(':');
		var kind = bits.shift();
		var name = bits.join(':');
		if (!name) { return; }
		if (kind === 'guide') {
			var panel = $('.assistant_view').filter(function () { return ($(this).attr('conversation') || '') === name; });
			if (panel.length) {
				// a visible panel an earlier pass already opened is left where it is;
				// the hidden layout shell is the one this pass has to fill and show
				if (!panel.first().is(':visible') && typeof assistantRestoreConversation === 'function') { assistantRestoreConversation(name); }
				open[key] = 1;
				return;
			}
			if (open[key]) { return; }
			if (typeof assistantOpenConversation === 'function') { assistantOpenConversation(name); open[key] = 1; }
			return;
		}
		if (open[key]) { return; }
		if (kind === 'coding' && typeof codingChatOpenConversation === 'function') { codingChatOpenConversation(name); open[key] = 1; }
	});
	if (typeof jawnos_assistant_restoring != 'undefined' && jawnos_assistant_restoring > 0) { jawnos_assistant_restoring -= 1; }
}

function jawnosAgentsLoad(panel) {
	var rows = panel.find('.jawnos_agents_rows');
	rows.text('…');
	$.get('/manager/agents/list', function (r) {
		jawnosAgentsRender(panel, (r && r.agents) || []);
	}).fail(function () { rows.text('could not read the agents list.'); });
}

function jawnosAgentsRender(panel, agents) {
	var rows = panel.find('.jawnos_agents_rows').empty();
	var open = jawnosAgentsOpenPanels();
	var place = function () {
		if (panel.data('position_next')) { panel.data('position_next', 0); jawnosAgentsPosition(panel); }
	};
	if (!agents.length) {
		rows.append($('<div style="opacity:.6;"></div>').text('No conversations yet — ask the Guide\'s associate something, or hand the Coding agent a task.'));
		place();
		return;
	}
	// active first, then newest first
	agents.sort(function (a, b) {
		var ao = open['' + a.kind + ':' + a.name] ? 1 : 0;
		var bo = open['' + b.kind + ':' + b.name] ? 1 : 0;
		if (ao !== bo) { return bo - ao; }
		return (b.updated || 0) - (a.updated || 0);
	});
	agents.forEach(function (a) {
		var key = '' + a.kind + ':' + a.name;
		var is_open = !!open[key];
		var row = $('<div class="jawnos_agents_row" style="border:1px solid var(--line);border-radius:8px;padding:6px 8px;margin:0 0 8px;cursor:var(--jawnos-cursor-pointer, pointer);"></div>')
			.attr('kind', a.kind).attr('agent_name', a.name);
		row.append($('<div style="display:flex;gap:6px;align-items:baseline;"></div>')
			.append($('<b style="flex:1;overflow-wrap:break-word;"></b>').text(a.title || a.name || '(untitled)'))
			.append($('<span style="white-space:nowrap;opacity:.55;"></span>').text(is_open ? 'open' : 'history')));
		var when = '';
		if (a.updated && typeof moment === 'function') { when = moment(parseInt(a.updated, 10)).fromNow(); }
		row.append($('<div style="opacity:.55;margin:2px 0 3px;"></div>').text(
			(a.kind === 'coding' ? 'coding agent' : 'guide associate') + (a.turns ? ' · ' + a.turns + ' turns' : '') + (when ? ' · ' + when : '')));
		if (a.preview) {
			row.append($('<div style="opacity:.75;overflow-wrap:break-word;"></div>').text(String(a.preview).slice(0, 140)));
		}
		var actions = $('<div style="margin:4px 0 0;"></div>');
		row.append(actions);
		if (is_open) {
			var raise = $('<span class="hover" hint="Bring this agent forward" style="font-size:12px;opacity:.8;text-decoration:underline;margin-right:10px;">bring forward</span>');
			raise.on('click', function (e) { e.stopPropagation(); jawnosAgentsShow(key); });
			actions.append(raise);
		}
		else {
			var reopen = $('<span class="hover" hint="Re-open this conversation, with what was said" style="font-size:12px;opacity:.8;text-decoration:underline;margin-right:10px;">re-open</span>');
			reopen.on('click', function (e) { e.stopPropagation(); jawnosAgentsShow(key); });
			actions.append(reopen);
		}
		// every row deletes - an open one too: its panels go with it
		var del = $('<span class="jawnos_agents_delete hover" hint="Throw this conversation away (press twice)" style="font-size:12px;opacity:.8;color:#c33;cursor:var(--jawnos-cursor-pointer, pointer);">delete</span>');
		del.on('click', function (e) {
			e.stopPropagation();
			if (del.attr('armed') === 'yes') { jawnosAgentsDelete(panel, a); return; }
			del.attr('armed', 'yes');
			del.css({ 'background-color': 'red', 'color': '#fff', 'padding': '0 4px', 'border-radius': '4px' });
			setTimeout(function () { del.css({ 'background-color': '', 'color': '#c33', 'padding': '', 'border-radius': '' }); del.attr('armed', 'no'); }, 2000);
		});
		actions.append(del);
		row.on('click', function () { jawnosAgentsShow(key); });
		rows.append(row);
	});
	place();
}

// Press a row: a panel that is open comes forward; a history row's panel is
// found or made, and its thread fetched and replayed.
function jawnosAgentsShow(key) {
	var bits = key.split(':');
	var kind = bits.shift();
	var name = bits.join(':');
	if (kind === 'guide') { assistantOpenConversation(name); return; }
	if (kind === 'coding' && typeof codingChatOpenConversation === 'function') { codingChatOpenConversation(name); }
}

function jawnosAgentsDelete(panel, a) {
	$.post('/manager/agents/delete', { kind: a.kind, name: a.name }, function () {
		jawnosAgentsTakeAway(a.kind, a.name);
		jawnosAgentsLoad(panel);
	});
}

// The conversation is gone on the server: take its panels with it. A spawned
// panel goes away whole; the one the layout owns - the taskbar's own associate,
// or a chatbox mounted in an app's window - clears instead, because it is the
// layout's, not the conversation's.
function jawnosAgentsTakeAway(kind, name) {
	jawnosAgentOpenForget(kind + ':' + name);
	if (kind === 'guide') {
		$('.assistant_view').filter(function () { return ($(this).attr('conversation') || 'thejawn_bubble') === name; }).each(function () {
			var panel = $(this);
			if (typeof pageAgentForget == 'function') { pageAgentForget(panel); }
			if (panel.attr('spawned')) { panel.remove(); return; }
			panel.find('.assistant_chat_log').empty();
			panel.data('thread', []);
			panel.removeData('greeted');
			panel.removeData('title');
			panel.find('.assistant_title').text("Guide's associate");
			panel.hide();
		});
		return;
	}
	$('.coding_chat').filter(function () { return ($(this).attr('conversation') || $(this).attr('mount')) === name; }).each(function () {
		var panel = $(this);
		if (panel.attr('spawned')) { panel.remove(); return; }
		panel.find('.coding_chat_log').empty();
		panel.data('title', '');
		if (typeof codingChatAdd === 'function') { codingChatAdd(panel.attr('mount'), 'step', 'This conversation was deleted.'); }
	});
}

// ---- guide chat panels -------------------------------------------------------
// A list of every Guide associate panel on screen, opened from the header's
// list button. Each row names the panel and the character it is speaking with,
// and pressing it brings that panel forward.
function jawnosGuidePanelsPanel() {
	var panel = $('#jawnos_guide_panels');
	if (panel.length) { return panel; }
	panel = $('<div id="jawnos_guide_panels" style="position:fixed;width:320px;max-height:64%;display:none;flex-direction:column;background:var(--panel);border:2px solid var(--line);border-radius:10px;box-shadow:0 10px 30px rgba(0,0,0,.4);overflow:hidden;z-index:995000;">'
		+ '<div class="jawnos_guide_panels_header" style="display:flex;align-items:center;gap:6px;padding:7px 10px;border-bottom:1px solid var(--line);cursor:var(--jawnos-cursor-move, move);">'
		+ '<span style="flex:1;font-weight:bold;font-size:14px;opacity:.85;">Guide chats</span>'
		+ '<span class="jawnos_guide_panels_close hover" hint="Close" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:15px;opacity:.7;padding:0 4px;">✕</span>'
		+ '</div>'
		+ '<div class="jawnos_guide_panels_rows" style="flex:1;overflow-y:auto;padding:8px 10px;font-size:14px;line-height:1.35;"></div>'
		+ '</div>');
	$(document.body).append(panel);
	panel.draggable({
		revert: 'false',
		handle: '.jawnos_guide_panels_header',
		distance: 8,
		cancel: '.jawnos_guide_panels_close, input, button',
		drag: function (e, ui) {
			var w = $(this).outerWidth(), h = $(this).outerHeight();
			var bar = (typeof jawnosTaskbarHeight === 'function') ? jawnosTaskbarHeight() : 0;
			ui.position.left = Math.max(0, Math.min(ui.position.left, $(window).width() - w));
			ui.position.top = Math.max(0, Math.min(ui.position.top, $(window).height() - h - bar));
		}
	});
	return panel;
}

function jawnosGuidePanelsPosition(panel) {
	var anchor = panel.data('anchor');
	if (!anchor || !$(anchor).length) { return; }
	var zoom = parseFloat(getComputedStyle(document.documentElement).zoom) || 1;
	if (!(zoom > 0)) { zoom = 1; }
	var rect = $(anchor)[0].getBoundingClientRect();
	var r = { top: rect.top / zoom, bottom: rect.bottom / zoom, right: rect.right / zoom };
	var w = panel.outerWidth(), h = panel.outerHeight();
	var winW = $(window).width() / zoom, winH = $(window).height() / zoom;
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	var top = r.bottom + 6;
	if (top + h > winH - bar - 6) { top = r.top - h - 6; }
	top = Math.max(6, Math.min(top, winH - bar - h - 6));
	var left = Math.max(6, Math.min(r.right - w, winW - w - 6));
	panel.css({ left: left + 'px', top: top + 'px' });
}

function jawnosGuidePanelsLoad(panel) {
	var rows = panel.find('.jawnos_guide_panels_rows').empty();
	var panels = $('.assistant_view');
	if (!panels.length) {
		rows.append($('<div style="opacity:.6;"></div>').text('No Guide chats are open.'));
		jawnosGuidePanelsPosition(panel);
		return;
	}
	var shown = 0;
	panels.each(function () {
		var p = $(this);
		/* The layout's hidden shell exists before any chat is open; it is not
		   a panel to list. A minimized panel keeps `greeted`, and a spawned
		   panel is one the person opened, so both count even while hidden. */
		var opened = p.is(':visible') || p.attr('spawned') || p.data('greeted')
			|| (p.data('thread') && p.data('thread').length);
		if (!opened) { return; }
		var title = $.trim(p.find('.assistant_title').first().text() || '') || 'Guide chat';
		var speaker = $.trim(p.find('.assistant_speaker_name').first().text() || '')
			|| $.trim(p.find('.thejawn_persona_name').first().text() || '') || 'Jawn';
		var visible = p.is(':visible');
		var row = $('<button type="button" class="jawnos_guide_panels_row hover" style="display:block;width:100%;box-sizing:border-box;text-align:left;background:var(--panel);color:var(--ink);border:1px solid var(--line);border-radius:8px;padding:6px 8px;margin:0 0 8px;cursor:var(--jawnos-cursor-pointer, pointer);font:inherit;"></button>')
			.attr('conversation', p.attr('conversation') || '');
		row.append($('<div style="display:flex;gap:6px;align-items:baseline;"></div>')
			.append($('<b style="flex:1;overflow-wrap:break-word;"></b>').text(title))
			.append($('<span style="white-space:nowrap;opacity:.55;"></span>').text(visible ? 'open' : 'hidden')));
		row.append($('<div style="opacity:.65;margin-top:2px;"></div>').text('with ' + speaker));
		row.on('click', function (e) {
			e.stopPropagation();
			panel.hide();
			if (typeof assistantOpenPanel === 'function') { assistantOpenPanel(p); }
			else { p.show(); }
		});
		rows.append(row);
		shown++;
	});
	if (!shown) {
		rows.append($('<div style="opacity:.6;"></div>').text('No Guide chats are open.'));
	}
	jawnosGuidePanelsPosition(panel);
}

function jawnosGuidePanelsOpen(anchor) {
	var panel = jawnosGuidePanelsPanel().css('display', 'flex');
	panel.data('anchor', anchor || null);
	jawnosGuidePanelsLoad(panel);
}

function jawnosGuidePanelsRefresh() {
	var panel = $('#jawnos_guide_panels');
	if (panel.length && panel.is(':visible')) { jawnosGuidePanelsLoad(panel); }
}

$(document).on('click', '.assistant_panels', function (e) {
	e.preventDefault();
	e.stopPropagation();
	jawnosGuidePanelsOpen(this);
});
$(document).on('click', '.jawnos_guide_panels_close', function (e) {
	e.stopPropagation();
	$('#jawnos_guide_panels').hide();
});
// A press anywhere else puts the list away; a press on its own header or a row
// keeps it (a row raises a panel and hides it itself).
$(document).on('click', function (e) {
	if (!$(e.target).closest('#jawnos_guide_panels, .assistant_panels').length) {
		$('#jawnos_guide_panels').hide();
	}
});
$(document).on('click', '.assistant_close, .assistant_minimize, .assistant_new', function () {
	setTimeout(jawnosGuidePanelsRefresh, 80);
});

$(document).on('click', '.jawnos_agents_close', function () { jawnosAgentsPanel().hide(); });
$(document).on('click', '.jawnos_agents_new_guide', function () { assistantSpawn($('.assistant_view').first()); });
$(document).on('click', '.jawnos_agents_new_coding', function () {
	if (typeof codingChatSpawn === 'function') { codingChatSpawn(null, null); }
});
// double-pressing the Assistant button opens the list, not the chat: the single
// press is a beat behind (manager.js), and a second press cancels it
$(document).on('dblclick', '#assistant, .taskbar_pin[sel$="#assistant"], .assistant_anchor', function (e) {
	if (typeof jawnos_assistant_dragging !== 'undefined' && jawnos_assistant_dragging) { return; }
	e.preventDefault();
	clearTimeout(window.jawnos_assistant_click_timer);
	jawnosAgentsOpen(this);
});

// Bring back the spawned panels the page was left with. The first attempt is at
// ready; the later ones are for a layout still arriving over the socket.
$(function () {
	jawnosAgentOpenRestore();
	setTimeout(jawnosAgentOpenRestore, 900);
	setTimeout(jawnosAgentOpenRestore, 2500);
});

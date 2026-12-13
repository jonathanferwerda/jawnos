// The Pen app. It is the mailbox's assistant section as an app of its own: the
// panel it opens is the shared mailbox render scoped to the pen section (see
// /manager/pen and mail_checker), so the conversation picker, the thread and
// the socket all come from the one place, and the window carries no switcher -
// the pen is the only section it owns.
//
// One Pen window, one view: its selected conversation and its scroll belong to
// the window's slot (mailState, in public/js/mailbox.js); the messages and the
// one socket are shared. The hidden `section="pen"` marker seeds it.
// ---- Pen rooms -------------------------------------------------------------
// The roster editors in the Pen sidebar (templates/pen/sections.html.ep):
// ticking a character in, choosing its model, media kinds or system notes
// saves only the field that changed (penRoomFieldSave, below), merged
// server-side into the current chatbot_conversations — never this window's
// snapshot of it, which a second window's older render could silently undo.
function penRoomSave(el) {
	var block = $(el).closest('.chatbot_configure');
	var uuid = block.attr('uuid');
	if (!uuid) { return; }
	var $el = $(el);
	var ops = [];
	function castKinds(cid) {
		var kinds = [];
		block.find('.pen_participant_media[character="' + cid + '"]:checked').each(function () { kinds.push($(this).attr('kind')); });
		return kinds;
	}
	function castIds() {
		var ids = [];
		block.find('.pen_participant').each(function () { ids.push($(this).attr('character')); });
		return ids;
	}
	function rowKinds(row) {
		var kinds = [];
		row.find('.pen_custom_media:checked').each(function () { kinds.push($(this).attr('kind')); });
		return kinds;
	}
	// A custom row's fields travel under its current name; a named row
	// being edited ticks itself in, as naming it always meant it was in
	// the room.
	function customFieldOps(row, fieldOps) {
		var name = $.trim(row.find('.pen_custom_name').val() || '');
		if (!name) { return; }
		if (!row.find('.pen_custom_on').is(':checked')) {
			row.find('.pen_custom_on').prop('checked', true);
			ops.push({ scope: 'custom_tick', name: name, on: 1 });
		}
		$.each(fieldOps, function (_, op) { op.name = name; ops.push(op); });
	}
	function customRows() {
		var rows = [];
		block.find('.pen_custom_row').each(function () { rows.push($(this)); });
		return rows;
	}
	if ($el.hasClass('pen_cast_all_in')) {
		var on = $el.is(':checked') ? 1 : 0;
		$.each(castIds(), function (_, cid) { ops.push({ scope: 'tick', character: cid, on: on }); });
	}
	else if ($el.hasClass('pen_cast_all_media')) {
		$.each(castIds(), function (_, cid) { ops.push({ scope: 'character', character: cid, field: 'media', value: castKinds(cid) }); });
		$.each(customRows(), function (_, row) { customFieldOps(row, [{ scope: 'custom', field: 'media', value: rowKinds(row) }]); });
	}
	else if ($el.hasClass('pen_cast_all_vision')) {
		block.find('.pen_participant_vision').each(function () {
			ops.push({ scope: 'character', character: $(this).attr('character'), field: 'vision', value: $(this).is(':checked') ? 1 : 0 });
		});
		$.each(customRows(), function (_, row) {
			customFieldOps(row, [{ scope: 'custom', field: 'vision', value: row.find('.pen_custom_vision').is(':checked') ? 1 : 0 }]);
		});
	}
	else if ($el.hasClass('pen_cast_model_all')) {
		block.find('.pen_participant_model').each(function () {
			ops.push({ scope: 'character', character: $(this).attr('character'), field: 'model', value: $(this).val() || '' });
		});
		$.each(customRows(), function (_, row) {
			customFieldOps(row, [{ scope: 'custom', field: 'model', value: row.find('.pen_custom_model').val() || '' }]);
		});
	}
	else if ($el.hasClass('pen_custom_name')) {
		var row = $el.closest('.pen_custom_row');
		var oldName = $.trim($el.attr('data-pen-custom-name') || '');
		var newName = $.trim($el.val() || '');
		if (oldName && newName && oldName !== newName) {
			ops.push({ scope: 'custom', name: oldName, field: 'name', value: newName });
		}
		else if (oldName && !newName) {
			ops.push({ scope: 'custom_tick', name: oldName, on: 0 });
		}
		else if (!oldName && newName) {
			ops.push({ scope: 'custom_tick', name: newName, on: 1 });
			row.find('.pen_custom_on').prop('checked', true);
		}
		$el.attr('data-pen-custom-name', newName);
	}
	else if ($el.hasClass('pen_custom_on')) {
		var crow = $el.closest('.pen_custom_row');
		var cname = $.trim(crow.find('.pen_custom_name').val() || '');
		if (cname) { ops.push({ scope: 'custom_tick', name: cname, on: $el.is(':checked') ? 1 : 0 }); }
	}
	else if ($el.hasClass('pen_custom_model')) {
		customFieldOps($el.closest('.pen_custom_row'), [{ scope: 'custom', field: 'model', value: $el.val() || '' }]);
	}
	else if ($el.hasClass('pen_custom_media')) {
		var mrow = $el.closest('.pen_custom_row');
		customFieldOps(mrow, [{ scope: 'custom', field: 'media', value: rowKinds(mrow) }]);
	}
	else if ($el.hasClass('pen_custom_vision')) {
		customFieldOps($el.closest('.pen_custom_row'), [{ scope: 'custom', field: 'vision', value: $el.is(':checked') ? 1 : 0 }]);
	}
	else if ($el.hasClass('pen_custom_text')) {
		customFieldOps($el.closest('.pen_custom_row'), [{ scope: 'custom', field: 'system_message', value: $el.val() || '' }]);
	}
	else if ($el.hasClass('pen_participant')) {
		ops.push({ scope: 'tick', character: $el.attr('character'), on: $el.is(':checked') ? 1 : 0 });
	}
	else if ($el.hasClass('pen_participant_model')) {
		ops.push({ scope: 'character', character: $el.attr('character'), field: 'model', value: $el.val() || '' });
	}
	else if ($el.hasClass('pen_participant_media')) {
		ops.push({ scope: 'character', character: $el.attr('character'), field: 'media', value: castKinds($el.attr('character')) });
	}
	else if ($el.hasClass('pen_participant_vision')) {
		ops.push({ scope: 'character', character: $el.attr('character'), field: 'vision', value: $el.is(':checked') ? 1 : 0 });
	}
	else if ($el.hasClass('pen_participant_text')) {
		ops.push({ scope: 'character', character: $el.attr('character'), field: 'system_message', value: $el.val() || '' });
	}
	// Only the field that changed travels (merged server-side by
	// pen_room_apply_ops): this window's whole snapshot is never uploaded,
	// so a stale second window cannot revert the change, and an unticked
	// row's edit still sticks as its preset.
	if (ops.length) { penRoomFieldSave(uuid, ops, el); }
}

$(document).on('change', '.pen_participant, .pen_participant_model, .pen_participant_media, .pen_participant_vision', function () { penRoomSave(this); });
$(document).on('change', '.pen_participant_text', function () { penRoomSave(this); });
$(document).on('change', '.pen_custom_on, .pen_custom_model, .pen_custom_media, .pen_custom_vision', function () { penRoomSave(this); });
$(document).on('change', '.pen_custom_text, .pen_custom_name', function () { penRoomSave(this); });

// The cast table's header select-alls: everyone in or out, a model applied
// to every character, and a whole Image/Audio/Video/See column on or off.
$(document).on('change', '.pen_cast_all_in', function () {
	var on = $(this).is(':checked');
	$(this).closest('.chatbot_configure').find('.pen_participant').prop('checked', on);
	penRoomSave(this);
});

$(document).on('change', '.pen_cast_all_media', function () {
	var kind = $(this).attr('kind') || '';
	var on = $(this).is(':checked');
	$(this).closest('.chatbot_configure').find('.pen_participant_media[kind="' + kind + '"], .pen_custom_media[kind="' + kind + '"]').prop('checked', on);
	penRoomSave(this);
});

$(document).on('change', '.pen_cast_all_vision', function () {
	var on = $(this).is(':checked');
	$(this).closest('.chatbot_configure').find('.pen_participant_vision, .pen_custom_vision').prop('checked', on);
	penRoomSave(this);
});

$(document).on('change', '.pen_cast_model_all', function () {
	var value = $(this).val() || '';
	var label = $(this).find('option:selected').text() || value;
	// Each row's select carries only its own choice; the shared catalogue is
	// one hidden list. Adding the option here is what lets .val() (and the
	// field-op saver that reads it) see the header's model on every row.
	var setModel = (typeof jawnosModelSelectSet === 'function')
		? jawnosModelSelectSet
		: function (select, model) { $(select).val(model); };
	$(this).closest('.chatbot_configure').find('.pen_participant_model, .pen_custom_model').each(function () {
		setModel(this, value, label);
	});
	penRoomSave(this);
});

// ---- Send a sense answer to the Coding agent --------------------------------
// A sense answer can name the change; this hands it to the Coding agent's own
// run queue (POST /manager/coding/heal), which reads/writes the repo, checks
// it and lands it. Pressing the button is the person's confirmation.
// Open the queued thread in the IDE's agent surface, on the device or peer that
// owns it. The thread is in the rail, so another device can pick it up too.
function penWatchRun(conv, host) {
	host = host || 'local';
	try { sessionStorage.setItem('ide_agent_selected', JSON.stringify({ name: conv, host: host })); } catch (e) {}
	var select = function () {
		if ($('#ide_agent').length && typeof ideAgentSelect === 'function') {
			ideAgentSelect(conv, host);
			return true;
		}
		return false;
	};
	if (select()) { return; }
	if ($('#ide').length && typeof ideAgentModeSet === 'function') { ideAgentModeSet('agent'); }
	else { $.post('/manager/ide/mode', { mode: 'agent' }); }
	if (typeof appWindowOpener === 'function') { appWindowOpener('ide', Date.now(), { visible: 'yes' }); }
	var tries = 0;
	var timer = setInterval(function () {
		if (select()) { clearInterval(timer); }
		else if (++tries > 80) { clearInterval(timer); }
	}, 250);
}

$(document).on('click', '.pen_send_coding', function () {
	var btn = $(this);
	var win = btn.closest('.wind');
	var msg = btn.closest('.mailbox_message');
	var text = $.trim(msg.find('.mailbox_message_contents').first().text() || '');
	if (!text) { return; }
	var topic = $.trim(win.find('#pen_room_bar .pen_room_topic').first().text() || '');
	var sense = btn.attr('data-sense') || 'sense';
	var uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(this) : (win.find('.chatbot_configure.selected').attr('uuid') || '');
	var source = '';
	var srcSel = mailQuery(this, '.chatbot_configure.selected select[setting="pen_coding_source"]');
	if (srcSel.length) { source = srcSel.val() || ''; }
	if (!source) {
		try {
			var ide = JSON.parse(sessionStorage.getItem('ide_agent_selected') || 'null');
			if (ide && ide.name) { source = ide.name; }
		} catch (e) {}
	}
	var task = 'From a Pen room conversation' + (topic ? ' about "' + topic + '"' : '') + ': the ' + sense + ' answered:\n\n' + text + '\n\nMake the change this describes. Follow the repo rules, check it compiles, and land it the usual way.';
	task = task.slice(0, 4000);
	btn.prop('disabled', true);
	var label = btn.text();
	btn.text(typeof jawnosT === 'function' ? jawnosT('Sending…') : 'Sending…');
	$.ajax({
		url: '/manager/coding/heal',
		type: 'POST',
		dataType: 'json',
		data: { task: task, conversation: 'pen-' + (uuid || 'room'), source: source, pen_uuid: uuid || '' },
		success: function (r) {
			if (!r || r.error) {
				btn.prop('disabled', false).text(label);
				btn.after($('<span class="pen_send_coding_note"></span>').text((r && r.error) || 'The Coding agent could not start.'));
				return;
			}
			var conv = r.conversation || ('pen-' + (uuid || 'room'));
			var host = r.host || 'local';
			btn.data('coding_conversation', conv).data('coding_host', host);
			btn.text((typeof jawnosT === 'function' ? jawnosT('Queued run') : 'Queued run') + ' #' + (r.run || '?'));
			var watch = $('<button type="button" class="pen_watch_run"></button>')
				.text(typeof jawnosT === 'function' ? jawnosT('Watch this run') : 'Watch this run');
			watch.on('click', function () {
				penWatchRun(conv, host);
			});
			btn.after(watch);
			// The run finishes in the Coding worker, not in this window; its
			// answer is filed back into the room, so say so instead of leaving
			// the person to guess whether it will ever arrive.
			watch.after($('<span class="pen_send_coding_note"></span>').text(
				(typeof jawnosT === 'function' ? jawnosT('Its answer will come back here when the run finishes.')
					: 'Its answer will come back here when the run finishes.')));
		},
		error: function () {
			btn.prop('disabled', false).text(label);
			btn.after($('<span class="pen_send_coding_note"></span>').text('The Coding agent could not start.'));
		}
	});
});

// ---- room senses -----------------------------------------------------------
// The sidebar's senses are read-only tools: the checked set is stored as the
// conversation's `pen_senses` (empty means none), through the same queued
// field-op save as the rest of the room.
$(document).on('change', '.pen_sense', function () {
	var block = $(this).closest('.chatbot_configure');
	var uuid = block.attr('uuid');
	if (!uuid) { return; }
	var list = [];
	block.find('.pen_sense:checked').each(function () { list.push($(this).attr('sense')); });
	penRoomFieldSave(uuid, [{ scope: 'conversation', field: 'pen_senses', value: list.join(',') }], this);
});

// ---- @mention autocomplete ---------------------------------------------------
// Typing @ in a Pen composer lists @all and the room's roster (the hidden
// #pen_roster_data the sidebar render carries), filtered as you type.
function penMentionEntries(el) {
	var uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(el) : (mailQuery(el, '.chatbot_configure.selected').attr('uuid') || '');
	var roster = [];
	try { roster = (JSON.parse(mailQuery(el, '#pen_roster_data').text() || '{}') || {})[uuid] || []; } catch (e) { roster = []; }
	var entries = [{ name: 'all' }];
	$.each(roster, function (_, p) { if (p && p.name) { entries.push({ name: p.name }); } });
	return entries;
}

function penMentionIsPen(el) {
	var section = mailQuery(el, '.mail_subsection.active').attr('section') || '';
	if (section) { return section === 'pen'; }
	var st = (typeof mailState === 'function') ? mailState(mailWindowFor(el)) : null;
	return !!st && st.section === 'pen';
}

function penMentionMenu(el) {
	var win = mailWindowFor(el);
	if (!win || !win.length) { return $(); }
	var root = mailRoot(el);
	var menu = root.find('.pen_mention_menu').first();
	if (!menu.length) {
		menu = $('<div class="pen_mention_menu" style="display:none;border:solid;border-radius:8px;padding:4px;margin:4px 8px;background:var(--panel);max-height:180px;overflow:auto;"></div>');
		var bar = mailQuery(el, '#just_hit_send');
		if (bar.length && bar.parent().length) { bar.parent().after(menu); }
		else { root.append(menu); }
	}
	return menu;
}

function penMentionHide(el) {
	var menu = penMentionMenu(el);
	menu.hide().empty();
	menu.removeData('penMention');
}

function penMentionShow(el) {
	var ta = $(el);
	var value = ta.val() || '';
	var cursor = (ta[0] && typeof ta[0].selectionStart === 'number') ? ta[0].selectionStart : value.length;
	var before = value.slice(0, cursor);
	var m = /(^|\s)@([A-Za-z0-9 .'\-]*)$/.exec(before);
	if (!m) { penMentionHide(el); return; }
	var query = $.trim(m[2]).toLowerCase();
	var start = m.index + (m[1] ? m[1].length : 0);
	var entries = penMentionEntries(el).filter(function (e) {
		return !query || e.name.toLowerCase().indexOf(query) === 0 || e.name.toLowerCase().indexOf(query) >= 0;
	});
	var menu = penMentionMenu(el);
	if (!entries.length) { penMentionHide(el); return; }
	menu.data('penMention', { start: start, cursor: cursor, entries: entries, active: 0 });
	menu.empty();
	$.each(entries, function (i, e) {
		var item = $('<div class="pen_mention_item" style="padding:4px 8px;border-radius:6px;cursor:var(--jawnos-cursor-pointer, pointer);' + (i === 0 ? 'background:var(--line);' : '') + '"></div>').text('@' + e.name);
		item.on('mousedown', function (ev) { ev.preventDefault(); penMentionPick(el, i); });
		menu.append(item);
	});
	menu.show();
}

function penMentionMark(el) {
	var menu = penMentionMenu(el);
	var st = menu.data('penMention');
	if (!st) { return; }
	menu.find('.pen_mention_item').css('background', '').each(function (i) {
		if (i === st.active) { $(this).css('background', 'var(--line)'); }
	});
}

function penMentionPick(el, index) {
	var ta = $(el);
	var menu = penMentionMenu(el);
	var st = menu.data('penMention');
	if (!st) { return false; }
	var entry = st.entries[index == null ? st.active : index];
	if (!entry) { return false; }
	var value = ta.val() || '';
	var picked = '@' + entry.name + ' ';
	ta.val(value.slice(0, st.start) + picked + value.slice(st.cursor));
	var at = st.start + picked.length;
	if (ta[0] && ta[0].setSelectionRange) { ta[0].setSelectionRange(at, at); }
	penMentionHide(el);
	ta.focus();
	window.__penMentionPicked = Date.now();
	return true;
}

$(document).on('input', '#message', function () {
	if (!penMentionIsPen(this)) { return; }
	penMentionShow(this);
});

$(document).on('keydown', '#message', function (e) {
	if (!penMentionIsPen(this)) { return; }
	var menu = penMentionMenu(this);
	if (!menu.is(':visible')) { return; }
	var st = menu.data('penMention');
	if (!st || !st.entries.length) { return; }
	if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
		e.preventDefault();
		var delta = e.key === 'ArrowDown' ? 1 : -1;
		st.active = (st.active + delta + st.entries.length) % st.entries.length;
		penMentionMark(this);
	}
	else if (e.key === 'Enter' || e.key === 'Tab') {
		if (penMentionPick(this)) { e.preventDefault(); e.stopPropagation(); }
	}
	else if (e.key === 'Escape') {
		penMentionHide(this);
	}
});

// ---- the room bar -----------------------------------------------------------
// The bar (templates/apps/pen.html.ep) is the room's front door: Edit toggles
// the configuration panel inside the chat, in this window only. The
// hamburger toggles the conversation list instead.
$(document).on('click', '#pen_room_edit', function () {
	if (typeof penConfigToggle === 'function') { penConfigToggle(this); }
});

// The shared composer has no placeholder for the pen's non-chat render. The
// template sets it on render; this fills it again for a window whose render
// script did not run, without overwriting a placeholder already there.
function penRoomPlaceholder(root) {
	var wins = (root && root.length) ? root : $('.wind[app="pen"]');
	wins.each(function () {
		var win = $(this);
		if (!win.is('.wind[app="pen"]')) { win = win.closest('.wind[app="pen"]'); }
		if (!win.length) { return; }
		var composer = win.find('#message');
		if (!composer.length || composer.attr('placeholder')) { return; }
		var room = win.find('#pen_room_bar').length;
		var text = room ? 'Message the room…' : 'Message Pen';
		if (typeof jawnosT === 'function') { text = jawnosT(text); }
		composer.attr('placeholder', text);
		if (room) {
			var hint_text = 'Type @ to call someone';
			if (typeof jawnosT === 'function') { hint_text = jawnosT(hint_text); }
			composer.attr('hint', hint_text);
		}
	});
}

$(function () { penRoomPlaceholder(); });

// ---- the composer's unsent draft and its versions ---------------------------
// The shared text store (public/js/manager/text_history.js) keeps one draft and
// a capped set of versions per key. A Pen conversation is its own document, so
// the key carries its uuid: switching rooms never moves one room's unsent line
// into another, and a reload puts the same room's line back. Pen keeps no
// separate model of the composer - sendIt reads and clears #message - so the
// field is the state, and a restore sets it and runs its input handler exactly
// as typing would.
function penDraftKey(uuid) {
	uuid = String(uuid || '');
	return uuid ? ('pen:' + uuid) : '';
}

function penDraftComposer(el) {
	var root = mailRoot(el);
	if (!root.length) { return $(); }
	return root.find('#message').first();
}

// The conversation the composer is writing into, from the selected row or the
// shell's stamp - the same reading sendIt uses.
function penDraftKeyFor(el) {
	var uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(el) : '';
	return penDraftKey(uuid);
}

// force false is the typing path (a draft a beat later, a version no more
// often than the store's gap); true is a leave or a send, whose words deserve
// a version even if the pause never came.
function penDraftSave(el, force) {
	var key = penDraftKeyFor(el);
	if (!key) { return; }
	var text = penDraftComposer(el).val() || '';
	if (force) {
		if (typeof jawnosTextSnapshot === 'function') { jawnosTextSnapshot(key, text, true); }
	}
	else if (typeof jawnosTextNote === 'function') {
		jawnosTextNote(key, text, '');
	}
}

function penDraftSent(el) {
	var key = penDraftKeyFor(el);
	if (!key) { return; }
	if (typeof jawnosTextDraftClear === 'function') { jawnosTextDraftClear(key); }
}

// Put a room's draft back only into an empty composer over the same room: the
// person may have started typing, or switched conversations, while the store
// answered. Pen's composer has no earlier text to guard against, so there is no
// base to compare (the key already names the room).
function penDraftRestore(win) {
	var wins = (win && win.length) ? win : $('.wind[app="pen"]');
	wins.each(function () {
		var root = $(this);
		if (!root.is('.wind[app="pen"]')) { root = root.closest('.wind[app="pen"]'); }
		if (!root.length) { return; }
		var composer = root.find('#message').first();
		if (!composer.length || composer.val()) { return; }
		var key = penDraftKeyFor(root[0]);
		if (!key || typeof jawnosTextDraftGet !== 'function') { return; }
		jawnosTextDraftGet(key, function (rec) {
			if (!rec || !rec.text) { return; }
			var live = root.find('#message').first();
			if (!live.length || live.val()) { return; }
			if (penDraftKeyFor(root[0]) !== key) { return; }
			live.val(rec.text);
			live.trigger('input');
		});
	});
}

function penConversationLabel(el) {
	var name = $.trim(mailQuery(el, '.chatbot_configure.selected input[setting="chatbot_conversation_name"]').val() || '');
	if (!name) { name = $.trim(mailQuery(el, '#pen_room_bar .pen_room_topic').text() || ''); }
	return name || 'Pen';
}

$(document).on('input', '#message', function () {
	if (!penMentionIsPen(this)) { return; }
	penDraftSave(this, false);
});

$(document).on('blur', '#message', function () {
	if (!penMentionIsPen(this)) { return; }
	penDraftSave(this, true);
});

// A send is the mailbox's handler (public/js/mailbox.js, bound before this
// file) on the button or on Enter. The capture pass takes the version while
// the words are still in the field; the bubble pass, after the send has
// emptied it, clears the draft so the sent line is not offered back.
document.addEventListener('click', function (e) {
	var target = e.target;
	if (!target || !target.closest || !target.closest('#send_it')) { return; }
	var button = target.closest('#send_it');
	if (!penMentionIsPen(button)) { return; }
	penDraftSave(button, true);
}, true);

document.addEventListener('keyup', function (e) {
	if (e.keyCode != 13) { return; }
	var field = e.target;
	if (!field || field.id !== 'message' || !penMentionIsPen(field)) { return; }
	if (window.__penMentionPicked && (Date.now() - window.__penMentionPicked) < 80) { return; }
	penDraftSave(field, true);
}, true);

$(document).on('keyup', '#message', function (e) {
	if (e.keyCode != 13 || !penMentionIsPen(this)) { return; }
	if (window.__penMentionPicked && (Date.now() - window.__penMentionPicked) < 80) { return; }
	penDraftSent(this);
});

// History beside the composer: the shared panel, over this room's versions.
// Applying one goes through the composer's own input handler, so a restored
// line is what the next send reads, mentions and all.
$(document).on('click', '#pen_history', function () {
	if (!penMentionIsPen(this)) { return; }
	var key = penDraftKeyFor(this);
	var composer = penDraftComposer(this);
	if (!key || !composer.length || typeof jawnosTextHistoryShow !== 'function') { return; }
	jawnosTextHistoryShow(key, this, {
		label: penConversationLabel(this),
		base: '',
		current: function () { return composer.val(); },
		apply: function (text) {
			composer.val(text);
			composer.trigger('input');
		}
	});
});

// ---- the sidebar body, fetched when the Menu first opens --------------------
// A Pen window carries only the sidebar shell (the hidden roster the composer's
// @ autocomplete reads and the active stamps). The conversation list, the
// model catalogue and the cast tables come from /manager/pen/sidebar the first
// time the sidebar is shown, so opening Pen does not build a room editor the
// person has not asked to see.
function penSidebarShell(el) {
	var win = mailWindowFor(el);
	if (!win || !win.length) { return $(); }
	return win.find('.pen_sidebar_body[data-pen-sidebar="1"]').first();
}

function penSidebarLoad(el, shell, after) {
	if (!shell || !shell.length) { return; }
	if (shell.attr('data-loaded') === '1' || shell.attr('data-loading') === '1') { return; }
	shell.attr('data-loading', '1');
	var sidebar = shell.closest('#mail_sidebar');
	var scroll = sidebar.length ? sidebar.scrollTop() : 0;
	$.ajax({
		url: '/manager/pen/sidebar',
		type: 'GET',
		dataType: 'html',
		data: { timestamp: Date.now() },
		success: function (html) {
			shell.removeAttr('data-loading').attr('data-loaded', '1');
			shell.html(html);
			if (sidebar.length) { sidebar.scrollTop(scroll); }
			if (typeof jawnosModelPickerScan === 'function') { jawnosModelPickerScan(shell[0]); }
			if (typeof penRoomInitialise === 'function') { penRoomInitialise(true); }
			if (typeof after === 'function') { after(); }
		},
		error: function () {
			shell.removeAttr('data-loading');
			var text = 'The room editor could not load. Press Menu to try again.';
			if (typeof jawnosT === 'function') { text = jawnosT(text); }
			shell.html($('<div class="pen_sidebar_placeholder" style="font-size:12px;opacity:.7;padding:8px;"></div>').text(text));
		}
	});
}

function penSidebarReload(el, after) {
	var shell = penSidebarShell(el);
	if (!shell.length) { return; }
	shell.removeAttr('data-loaded').removeAttr('data-loading');
	penSidebarLoad(el, shell, after);
}

// The field-save queue names the window it came from, by id; a save that
// failed puts the server's state back on screen without a window render.
function penSidebarReloadById(key) {
	if (!key || key === 'pen-field-save') { return; }
	var win = document.getElementById(key);
	if (win) { penSidebarReload(win); }
}

// ---- the configuration panel, inside the chat --------------------------------
// The panel (templates/apps/pen.html.ep) carries the selected conversation's
// editor (pen/config) in the chat's own space. It and the conversation list
// never show together: Edit opens the panel, the hamburger opens the list,
// and switching conversations always lands back on the thread.
function penConfigPanel(el) {
	var win = mailWindowFor(el);
	if (!win || !win.length) { return $(); }
	return win.find('#pen_config_panel').first();
}

function penConfigLoad(el, after, force) {
	var panel = penConfigPanel(el);
	if (!panel.length) { return; }
	if (!force && panel.attr('data-loaded') === '1') { if (after) { after(); } return; }
	if (panel.attr('data-loading') === '1') { if (after) { after(); } return; }
	panel.attr('data-loading', '1');
	var body = panel.find('.pen_config_body').first();
	$.ajax({
		url: '/manager/pen/config',
		type: 'GET',
		dataType: 'html',
		data: { timestamp: Date.now() },
		success: function (html) {
			panel.removeAttr('data-loading').attr('data-loaded', '1');
			body.html(html);
			if (typeof jawnosModelPickerScan === 'function') { jawnosModelPickerScan(body[0]); }
			if (after) { after(); }
		},
		error: function () {
			panel.removeAttr('data-loading');
			if (after) { after(); }
		}
	});
}

function penConfigShow(el, show) {
	var win = mailWindowFor(el);
	if (!win || !win.length) { return; }
	var panel = penConfigPanel(el);
	if (!panel.length) { return; }
	win.find('#pen_room_edit').attr('aria-expanded', show ? 'true' : 'false');
	if (show) {
		var ml = win.find('#mail_sidebar');
		if (ml.length) { ml.hide(); }
		var st = (typeof mailState === 'function') ? mailState(win) : null;
		if (st) { st.sidebar = false; }
		win.find('#conversation').first().hide();
		panel.show();
		penConfigLoad(el);
	}
	else {
		panel.hide();
		if (!win.find('#mail_sidebar').is(':visible')) {
			win.find('#conversation').first().show();
		}
	}
}

function penConfigToggle(el) {
	var panel = penConfigPanel(el);
	if (!panel.length) { return; }
	penConfigShow(el, !panel.is(':visible'));
}

// ---- the room bar, updated in place ----------------------------------------
// A visible-field save (a tick, a custom name, the room name/topic/identity or
// the senses) changes only the bar above the thread and the roster the @
// autocomplete reads. Rebuild those two from the sidebar the person just
// edited instead of replacing the window and reloading the editor.
function penRoomBarRefresh(el) {
	var win = mailWindowFor(el);
	if (!win || !win.length) { return; }
	var block = win.find('.chatbot_configure.selected').first();
	if (!block.length) {
		if (win.attr('app') === 'pen' && !(typeof penSelectedUuid === 'function' && penSelectedUuid(win[0]))) { win.find('#pen_room_bar').remove(); }
		return;
	}
	var uuid = block.attr('uuid') || '';
	var t = function (text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; };
	var topic = $.trim(block.find('textarea[setting="chatbot_topic"]').val() || '');
	var name = $.trim(block.find('input[setting="chatbot_conversation_name"]').val() || '');
	var identity = $.trim(block.find('select[setting="pen_identity"] option:selected').text() || '');
	var identity_val = $.trim(block.find('select[setting="pen_identity"]').val() || '');
	// Whom a principal room is addressing. The live principal the page handed us
	// wins, because replies address that person; otherwise the picker's blank
	// choice is the house owner, whose label the page hands us, and an inactive
	// or unknown key resolves to that same house owner, so its option carries the
	// house label. An anonymous room shows neither.
	var owner_select = block.find('select[setting="pen_owner"]');
	var owner_key = $.trim(owner_select.val() || '');
	var owner_opt = owner_select.find('option:selected');
	var house_owner = (typeof pen_house_owner_label === 'string' && pen_house_owner_label.length) ? pen_house_owner_label : t('House owner');
	var live_owner = (typeof pen_live_owner_label === 'string' && pen_live_owner_label.length) ? pen_live_owner_label : '';
	var owner_label = live_owner ? live_owner : (owner_key ? $.trim(owner_opt.attr('data-label') || owner_opt.text() || '') : house_owner);
	var people = [];
	var roster = [];
	block.find('.pen_participant:checked').each(function () {
		var cid = $(this).attr('character') || '';
		var who = $.trim($(this).closest('tr').find('.pen_cast_name').first().text() || '');
		if (!cid && !who) { return; }
		people.push(who || cid);
		roster.push({ character: cid, key: cid, name: who || cid });
	});
	block.find('.pen_custom_row').each(function () {
		var row = $(this);
		if (!row.find('.pen_custom_on').is(':checked')) { return; }
		var who = $.trim(row.find('.pen_custom_name').val() || '');
		if (!who) { return; }
		var key = 'pen-' + who.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
		people.push(who);
		roster.push({ character: '', key: key, name: who });
	});
	var senses = [];
	block.find('.pen_sense:checked:not(:disabled)').each(function () {
		var key = $(this).attr('sense') || '';
		var label = $.trim($(this).closest('label').text() || '');
		if (!key) { return; }
		senses.push(label || key);
		roster.push({ character: '', key: key, name: label || key, sense: key });
	});
	// the roster the composer's @ autocomplete reads
	var roster_div = win.find('#pen_roster_data').first();
	if (roster_div.length && uuid) {
		var data = {};
		try { data = JSON.parse(roster_div.text() || '{}') || {}; } catch (e) { data = {}; }
		data[uuid] = roster;
		roster_div.text(JSON.stringify(data));
	}
	// a rename in the panel lands in the list row at once, not on the next
	// time the list is fetched
	if (uuid) {
		var label_row = win.find('.pen_conv_row[uuid="' + uuid + '"] .pen_conv_name').first();
		if (label_row.length) { label_row.text(name || topic || t('Untitled')); }
	}
	// the compact bar exists only in the Pen app; the Mailbox umbrella's pen
	// section has no bar to update.
	if (win.attr('app') !== 'pen') { return; }
	var bar = win.find('#pen_room_bar').first();
	if (!bar.length) {
		bar = $('<div id="pen_room_bar"></div>');
		bar.append('<span class="pen_room_topic"></span><span class="pen_room_with"></span><span class="pen_room_identity"></span><span class="pen_room_owner"></span>');
		bar.append($('<button type="button" id="pen_room_edit"></button>')
			.text(t('Edit'))
			.attr('hint', t('Edit the room'))
			.attr('aria-label', t('Edit')));
		bar.append($('<button type="button" id="pen_room_stop"></button>')
			.text('\u25a0')
			.attr('hint', t('Stop the room'))
			.attr('aria-label', t('Stop'))
			.attr('title', t('Stop the room'))
			.hide());
		bar.append($('<button type="button" id="pen_room_flow"></button>')
			.attr('data-flow', 'fluid')
			.attr('hint', t('Flow'))
			.attr('aria-label', t('Flow'))
			.attr('title', t('Switch between Fluid and Round-robin while the room talks'))
			.text(t('Fluid'))
			.hide());
		win.find('#conversation').first().before(bar);
	}
	// The bar lives beside the hamburger in the top row; a dynamically built
	// bar joins that row rather than taking a line of its own.
	var top_row = win.find('#pen_top_row').first();
	if (top_row.length && bar.parent()[0] !== top_row[0]) { top_row.append(bar); }
	bar.children('.pen_room_topic').text(topic || name || (people.length ? t('Room') : t('Pen')));
	bar.children('.pen_room_with').text(t('with') + ' ' + people.join(', ')).toggle(!!people.length);
	bar.children('.pen_room_identity').text(identity || t('Anonymous')).toggle(!!people.length);
	var owner_span = bar.children('.pen_room_owner');
	if (people.length && identity_val === 'principal' && owner_label) {
		if (!owner_span.length) {
			owner_span = $('<span class="pen_room_owner"></span>');
			bar.children('.pen_room_identity').after(owner_span);
		}
		owner_span.text(t('as') + ' ' + owner_label);
	}
	else if (owner_span.length) { owner_span.remove(); }
	var sense_span = bar.children('.pen_room_senses');
	if (people.length && senses.length) {
		if (!sense_span.length) {
			sense_span = $('<span class="pen_room_senses"></span>');
			var edit = bar.children('#pen_room_edit');
			if (edit.length) { edit.before(sense_span); } else { bar.append(sense_span); }
		}
		sense_span.text(senses.join(' \u00b7 '));
		sense_span.attr('title', t('Read-only senses: they answer, they never change anything'));
	}
	else if (sense_span.length) { sense_span.remove(); }
	// Flow: the bar is the quick switch while the room talks. Read the editor's
	// current selects so the bar and the panel never disagree.
	var flow_select = block.find('select[setting="pen_flow"]');
	var flow_val = flow_select.length ? (flow_select.val() || 'fluid') : 'fluid';
	var free_select = block.find('select[setting="pen_free"]');
	var free_on = free_select.length ? /^(?:1|on|yes|true)$/i.test(free_select.val() || '') : 0;
	var flow_btn = bar.children('#pen_room_flow');
	if (flow_btn.length) {
		flow_btn.attr('data-flow', flow_val).text(flow_val === 'fluid' ? t('Fluid') : t('Round-robin'));
		flow_btn.toggle(!!free_on && people.length > 1);
	}
	// The bar's Stop belongs with the selected room's running state, which the
	// list row's spinner carries when the list has been loaded; with no row,
	// keep the state the bar already shows.
	var stop_btn = bar.children('#pen_room_stop');
	if (stop_btn.length) {
		var running_row = win.find('.pen_conv_row[uuid="' + uuid + '"]');
		var is_running_now = running_row.length ? running_row.find('.pen_spinner').is(':visible') : stop_btn.is(':visible');
		stop_btn.toggle(!!is_running_now);
	}
}

function penRoomBarRefreshById(key) {
	if (!key || key === 'pen-field-save') { return; }
	var win = document.getElementById(key);
	if (win) { penRoomBarRefresh(win); }
}

// ---- a conversation switch, shown in place ---------------------------------
// Selecting a conversation or deleting one posts the chosen uuid and then
// swaps only the thread and the editor. The bar, the shell's selected uuid and
// the picker follow; the window itself is never replaced.
function penWindowReload(win) {
	if (!win || !win.length) { return; }
	$.ajax({
		url: '/manager/pen',
		type: 'GET',
		dataType: 'html',
		data: { timestamp: Date.now() },
		success: function (response) {
			if (typeof windowMaker === 'function') { windowMaker(response, null, win); }
		}
	});
}

function penThreadReload(win) {
	if (!win || !win.length) { return; }
	$.ajax({
		url: '/manager/pen/thread',
		type: 'GET',
		dataType: 'html',
		data: { timestamp: Date.now() },
		success: function (html) {
			// The route answers with the conversation element alone.
			var fresh = $(html).filter('#conversation').first();
			if (!fresh.length) { fresh = $('<div>').append(html).find('#conversation').first(); }
			if (!fresh.length) { return; }
			var current = win.find('#conversation').first();
			var hidden = current.length ? (current.css('display') === 'none') : win.find('#mail_sidebar').is(':visible');
			if (current.length) { current.replaceWith(fresh); }
			else { win.find('#mail').first().append(fresh); }
			if (hidden) { win.find('#conversation').hide(); }
			if (typeof penRoomPlaceholder === 'function') { penRoomPlaceholder(win); }
			// The fresh composer belongs to the room just selected; put its
			// unsent line back before anything is typed into it.
			if (typeof penDraftRestore === 'function') { penDraftRestore(win); }
			if (typeof mailScrollBottom === 'function') { mailScrollBottom('load', win); }
			if (typeof penRoomInitialise === 'function') { penRoomInitialise(true); }
		},
		error: function () {
			// The one fallback that may replace the window, so a failed thread
			// read never leaves the old conversation under the new selection.
			penWindowReload(win);
		}
	});
}

function penConversationShow(win, uuid, after) {
	if (!win || !win.length) { return; }
	// Keep what was typed in the room being left: the switch replaces the
	// composer before a blur could take a version or a draft.
	penDraftSave(win[0], true);
	win.find('#pen_selected_data').attr('uuid', uuid || '');
	// A switch lands on the thread itself: the list closes, and the
	// configuration panel closes with it.
	var ml = win.find('#mail_sidebar');
	if (ml.length) { ml.hide(); }
	var st = (typeof mailState === 'function') ? mailState(win) : null;
	if (st) { st.sidebar = false; }
	if (typeof penConfigShow === 'function') { penConfigShow(win, false); }
	win.find('#conversation').first().show();
	win.find('.pen_conv_row').removeClass('selected');
	if (uuid) { win.find('.pen_conv_row[uuid="' + uuid + '"]').addClass('selected'); }
	penThreadReload(win);
	// The list and (once opened) the editor belong to the selected
	// conversation; refetch both, then rebuild the bar from the editor.
	penSidebarReload(win, function () {
		penRoomBarRefresh(win);
		if (typeof penConfigLoad === 'function') { penConfigLoad(win, after, true); }
		else if (after) { after(); }
	});
}

$(document).on('click', '#mail_hamburger', function () {
	var shell = penSidebarShell(this);
	if (!shell.length) { return; }
	// The mailbox handler toggled the sidebar first (it is bound before this
	// file); only a sidebar that is now open needs its body fetched.
	var sidebar = shell.closest('#mail_sidebar');
	if (!sidebar.length || !sidebar.is(':visible')) { return; }
	if (typeof penConfigShow === 'function') { penConfigShow(this, false); }
	penSidebarLoad(this, shell);
});

// ---- running state: spinner in the Pen list + Stop ---------------------------
// A conversation that is still taking its turns shows a spinner on its row in
// the Pen list and a Stop button by the composer. Sending marks it running;
// each Pen reply arriving over the socket resets a quiet timer, and a few
// seconds without one hides both. The server stamps pen_active_<uuid> while
// a round runs, so a freshly opened Pen window can show the same state.
function penRoomMarkWorking(root, uuid, quietMs) {
	if (!root || !root.length || !uuid) { return; }
	root.data('penWorkingUuid', uuid);
	root.find('.pen_conv_row[uuid="' + uuid + '"] .pen_spinner, .chatbot_configure[uuid="' + uuid + '"] .pen_spinner').css('display', 'inline-block');
	root.find('.pen_conv_row[uuid="' + uuid + '"] .pen_conv_stop').show();
	// The composer and bar Stop belong to the conversation in front, not to
	// whichever room just spoke; a running room behind the list keeps its row
	// Stop instead.
	var selected = (typeof penSelectedUuid === 'function') ? penSelectedUuid(root[0]) : '';
	if (selected && selected === uuid) { root.find('#pen_stop_button, #pen_room_stop').show(); }
	var timer = root.data('penRoomTimer');
	if (timer) { clearTimeout(timer); }
	root.data('penRoomTimer', setTimeout(function () { penRoomMarkIdle(root, uuid); }, quietMs || 60000));
}

function penRoomMarkIdle(root, uuid) {
	if (!root || !root.length) { return; }
	root.removeData('penWorkingUuid');
	if (uuid) {
		root.find('.pen_conv_row[uuid="' + uuid + '"] .pen_spinner, .chatbot_configure[uuid="' + uuid + '"] .pen_spinner').hide();
		root.find('.pen_conv_row[uuid="' + uuid + '"] .pen_conv_stop').hide();
	}
	var selected = (typeof penSelectedUuid === 'function') ? penSelectedUuid(root[0]) : '';
	if (!uuid || !selected || selected === uuid) {
		root.find('#pen_stop_button').hide();
		root.find('#pen_room_stop').hide();
	}
}

// A free-run room can spend up to ten minutes in a round, with each model call
// taking a while. Its Stop/spinner survives the whole run (the server sends
// pen_room_idle at the end); an ordinary room keeps the shorter fallback.
function penRoomIsFree(root, uuid) {
	if (!root || !root.length || !uuid) { return false; }
	var div = root.find('#pen_free_data').first();
	if (!div.length) { div = $('#pen_free_data').first(); }
	var map = {};
	try { map = JSON.parse(div.text() || '{}') || {}; } catch (e) { map = {}; }
	return !!map[uuid];
}

function penRoomQuietMs(root, uuid) {
	return penRoomIsFree(root, uuid) ? 660000 : 60000;
}

function penRoomInitialise(force) {
	penRoomPlaceholder();
	$.each(document.querySelectorAll('#pen_active_data'), function (_, div) {
		var root = $(div).closest('.wind');
		if (!root.length || (!force && root.data('penRoomInit'))) { return; }
		root.data('penRoomInit', 1);
		var active = {};
		try { active = JSON.parse($(div).text() || '{}') || {}; } catch (e) { active = {}; }
		var now = Date.now();
		$.each(active, function (uuid, ts) {
			if (ts && (now - ts) >= 0 && (now - ts) < 180000) { penRoomMarkWorking(root, uuid, 180000 - (now - ts)); }
		});
	});
}

// ---- following the thread: autoscroll unless reading up ---------------------
// mailws.onmessage (mailbox.js) asks penIsPinned before it appends and
// penMailArrived after: pinned to the foot, a new message (or a streaming
// delta) follows it down; reading up the thread, it leaves the scroll alone
// and raises the New message pill instead. A scroll back to the foot, or
// pressing the pill, drops the pill again.
function penNearBottom(box) {
	if (!box || !box.length || !box[0]) { return true; }
	var el = box[0];
	return (el.scrollHeight - el.scrollTop - el.clientHeight) <= 80;
}

function penNewPillShow(win, show) {
	if (!win || !win.length) { return; }
	var pill = win.find('.pen_new_pill').first();
	if (pill.length) { pill.prop('hidden', !show); }
}

function penIsPinned(el) {
	var win = mailWindowFor(el);
	if (!win || !win.length || !win.is('.wind[app="pen"]')) { return null; }
	var box = win.find('#mailbox').first();
	if (!box.length) { return true; }
	var st = (typeof mailState === 'function') ? mailState(win) : null;
	if (st && typeof st.penPinned === 'boolean') { return st.penPinned; }
	return penNearBottom(box);
}

function penMailArrived(el, wasPinned) {
	var win = mailWindowFor(el);
	if (!win || !win.length || !win.is('.wind[app="pen"]')) { return; }
	if (wasPinned === false) {
		penNewPillShow(win, true);
	}
	else {
		penNewPillShow(win, false);
		var st = (typeof mailState === 'function') ? mailState(win) : null;
		if (st) { st.penPinned = true; }
		// Follow the new line to the foot. mailScrollBottom refuses a message
		// that landed below the fold, so a growing Pen thread must be scrolled
		// here; the second pass catches a face or picture that settled later,
		// and only if the person is still at the foot.
		penScrollBottom(win);
		setTimeout(function () {
			if (!win.length) { return; }
			var box = win.find('#mailbox').first();
			if (box.length && penNearBottom(box)) { penScrollBottom(win); }
		}, 250);
		// A face or a generated picture can settle after the text; follow it
		// once when it loads, but never pull a person who has scrolled up.
		var last_msg = win.find('#mailbox .mailbox_message').last();
		last_msg.find('img').one('load.penpin', function () {
			var box = win.find('#mailbox').first();
			if (box.length && penNearBottom(box)) { penScrollBottom(win); }
		});
	}
}

function penScrollBottom(win) {
	if (!win || !win.length) { return; }
	var box = win.find('#mailbox').first();
	if (box.length && box[0]) { box[0].scrollTop = box[0].scrollHeight; }
}

$(document).on('scroll', '.wind[app="pen"] #mailbox', function () {
	var win = mailWindowFor(this);
	var st = (typeof mailState === 'function') ? mailState(win) : null;
	if (!st) { return; }
	st.penPinned = penNearBottom($(this));
	if (st.penPinned) { penNewPillShow(win, false); }
});

$(document).on('click', '.pen_new_pill', function () {
	var win = mailWindowFor(this);
	var box = win.find('#mailbox').first();
	if (box.length && box[0]) { box.scrollTop(box[0].scrollHeight); }
	var st = (typeof mailState === 'function') ? mailState(win) : null;
	if (st) { st.penPinned = true; }
	penNewPillShow(win, false);
});

$(document).on('click', '#send_it', function () {
	if (!penMentionIsPen(this)) { return; }
	var root = mailRoot(this);
	var uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(this) : (mailQuery(this, '.chatbot_configure.selected').attr('uuid') || '');
	penRoomMarkWorking(root, uuid, penRoomQuietMs(root, uuid));
	var send_st = (typeof mailState === 'function') ? mailState(mailWindowFor(this)) : null;
	if (send_st) { send_st.penPinned = true; }
	penNewPillShow(mailWindowFor(this), false);
	// The mailbox has sent and emptied the field by now (it is bound before
	// this file), so the line it carried is no longer an unsent draft.
	penDraftSent(this);
});

$(document).on('input', '#message', function () {
	if (!penMentionIsPen(this)) { return; }
	penRoomInitialise();
});

$(document).on('penRoomMessage', function (event, detail) {
	var uuid = (detail && detail.conversation_uuid) || '';
	if (!uuid) { return; }
	// The sidebar row may not be loaded yet, so mark the window by the selected
	// conversation it carries in its shell; the room's spinner appears when the
	// Menu loads, and the composer's Stop is live either way.
	$('.wind[app="pen"], .wind[app="mailbox"]').each(function () {
		var win = $(this);
		var selected = (typeof penSelectedUuid === 'function') ? penSelectedUuid(win[0]) : '';
		if (selected === uuid) { penRoomMarkWorking(win, uuid, penRoomQuietMs(win, uuid)); }
	});
	$.each(document.querySelectorAll('.chatbot_configure.selected'), function (_, row) {
		var rowUuid = $(row).attr('uuid') || '';
		if (rowUuid !== uuid) { return; }
		var root = $(row).closest('.wind');
		if (root.length) { penRoomMarkWorking(root, rowUuid, penRoomQuietMs(root, rowUuid)); }
	});
});

// The server closes the round with pen_room_idle (mailbox.js forwards it), so
// the spinner and Stop clear at the real end instead of on the quiet timer.
$(document).on('penRoomIdle', function (event, detail) {
	var uuid = (detail && detail.conversation_uuid) || '';
	if (!uuid) { return; }
	$('.wind[app="pen"], .wind[app="mailbox"]').each(function () {
		var win = $(this);
		var selected = (typeof penSelectedUuid === 'function') ? penSelectedUuid(win[0]) : '';
		if (selected === uuid) { penRoomMarkIdle(win, uuid); }
	});
	$.each(document.querySelectorAll('.chatbot_configure.selected'), function (_, row) {
		if (($(row).attr('uuid') || '') !== uuid) { return; }
		var root = $(row).closest('.wind');
		if (root.length) { penRoomMarkIdle(root, uuid); }
	});
});

// ---- stop: composer, room bar, and list row --------------------------------
// All three send the same stamp; the client clears the local running state at
// once and the round runner reads the stamp between speakers.
function penRoomStop(el, uuid) {
	if (!uuid) { return; }
	var root = mailRoot(el);
	penRoomMarkIdle(root, uuid);
	$.ajax({
		url: '/manager/pen/stop',
		type: 'POST',
		data: { conversation_uuid: uuid },
	});
}

$(document).on('click', '#pen_stop_button', function () {
	var root = mailRoot(this);
	var uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(this) : root.data('penWorkingUuid');
	penRoomStop(this, uuid || '');
});

$(document).on('click', '#pen_room_stop', function () {
	penRoomStop(this, (typeof penSelectedUuid === 'function') ? penSelectedUuid(this) : '');
});

// Flow is a quick switch in the bar while the room is talking. The runner
// re-reads pen_flow between turns, so the save changes the next speaker, not
// just the next message.
$(document).on('click', '#pen_room_flow', function () {
	var el = this;
	var uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(el) : '';
	if (!uuid) { return; }
	var win = mailWindowFor(el);
	var t = function (text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; };
	var next = (($(el).attr('data-flow') || 'fluid') === 'fluid') ? 'round' : 'fluid';
	$(el).attr('data-flow', next).text(next === 'fluid' ? t('Fluid') : t('Round-robin'));
	var flow_select = win.find('.chatbot_configure.selected select[setting="pen_flow"]');
	if (flow_select.length) { flow_select.val(next); }
	penRoomFieldSave(uuid, [{ scope: 'conversation', field: 'pen_flow', value: next }], el);
});

$(document).on('click', '.pen_conv_stop', function (e) {
	e.stopPropagation();
	var row = $(this).closest('.pen_conv_row').first();
	penRoomStop(this, row.attr('uuid') || '');
});

$(document).on('click', '.pen_conv_edit', function (e) {
	e.stopPropagation();
	var row = $(this).closest('.pen_conv_row').first();
	var uuid = row.attr('uuid') || '';
	if (!uuid) { return; }
	var win = mailWindowFor(this);
	if (!win.length) { return; }
	if ((typeof penSelectedUuid === 'function') && penSelectedUuid(this) === uuid) {
		if (typeof penConfigShow === 'function') { penConfigShow(this, true); }
		return;
	}
	// The list is re-fetched by the switch, so the row is gone by the time the
	// editor opens; ask through the window, not the detached row.
	var el = this;
	penConversationSelect(el, uuid, function () {
		if (typeof penConfigShow === 'function') { penConfigShow(win[0], true); }
	});
});

$(document).on('click', '#pen_toggle', function () {
	$.ajax({
		url: '/manager/pen',
		type: 'GET',
		data: { timestamp: Date.now(), window_maker: 'yes' },
		success: function (response) {
			var fresh_id = mailWindowIdFromHtml(response);
			// Pen is one conversation window: pressing its start-menu icon while
			// one is open returns to that window instead of stacking a second.
			var open_pen = $('.wind[app="pen"]').first();
			var target = open_pen.length ? open_pen : null;
			windowMaker(response, null, target);
			var fresh = target ? target : (fresh_id ? $('#' + fresh_id) : mailFrontWindow());
			var st = mailState(fresh);
			if (st) { st.section = 'pen'; }
		}
	});
});

// ---- Pen room field saves -------------------------------------------------
// A Pen edit (a cast model or media tick here, a room field below) saves only
// the field that changed: pen_room_ops, merged server-side into the current
// chatbot_conversations by mail_checker (subs::pen_room_apply_ops). The
// sending window's render is never uploaded as the new whole setting, so
// another Pen or Mailbox window holding an older render cannot revert this
// window's change (and the reverse). Saves from one window queue and coalesce:
// one flight at a time, and ops made during the flight ride the next one.
//
// No sidebar save replaces the window. A model, a media kind or a character's
// notes changes only what a future reply may do, so it posts
// /manager/pen/field and the window is left alone. A field the bar shows (a
// room name/topic/identity, the cast or the senses) also rebuilds the bar and
// the @ roster in place, and selecting or deleting a conversation swaps only
// the thread and the editor. The queue is keyed by the window the edit came
// from, whose node survives in-place updates.
var penFieldSaves = {};

// The selected Pen conversation, from the sidebar row when it is loaded or
// from the window's shell when the Menu has not been opened yet. The composer
// must not depend on the lazy sidebar for the conversation it sends to.
function penSelectedUuid(el) {
	var picked = mailQuery(el, '.chatbot_configure.selected').attr('uuid') || '';
	if (picked) { return picked; }
	var shell = mailQuery(el, '#pen_selected_data');
	return shell.attr('uuid') || shell.attr('data-uuid') || '';
}

// A save that changes what the room bar (or the @ roster) shows: the server
// still applies the op, but the window can update those few nodes in place
// instead of rendering the thread again. Models, media kinds, vision, system
// notes and round caps change only what a later reply may do, so they need
// neither a render nor a bar update.
function penOpsNeedBar(ops) {
	if (!ops || !ops.length) { return false; }
	for (var i = 0; i < ops.length; i++) {
		var op = ops[i] || {};
		var scope = op.scope || '';
		if (scope === 'tick' || scope === 'custom_tick') { return true; }
		if (scope === 'custom' && (op.field || '') === 'name') { return true; }
		if (scope === 'conversation') {
			var field = op.field || '';
			if (field === 'chatbot_conversation_name' || field === 'chatbot_topic'
				|| field === 'pen_identity' || field === 'pen_senses' || field === 'pen_flow') { return true; }
		}
	}
	return false;
}

function penRoomFieldSave(uuid, ops, el, appSettings) {
	if (!uuid || !ops || !ops.length) { return; }
	var win = mailWindowFor(el);
	var wid = (win && win.length) ? (win.attr('id') || '') : '';
	var key = wid || 'pen-field-save';
	var st = penFieldSaves[key] || (penFieldSaves[key] = { inflight: false, pending: [], settings: [] });
	st.pending.push({ uuid: uuid, ops: ops, bar: penOpsNeedBar(ops) });
	if (appSettings && appSettings.length) { st.settings = st.settings.concat(appSettings); }
	penRoomFieldFlush(key);
}
function penFieldPost(incoming, done) {
	$.ajax({
		url: '/manager/pen/field',
		type: 'POST',
		dataType: 'json',
		data: { incoming_data: JSON.stringify(incoming) },
		success: function () { if (typeof done === 'function') { done(true); } },
		error: function () { if (typeof done === 'function') { done(false); } }
	});
}
function penRoomFieldFlush(key) {
	var st = penFieldSaves[key];
	if (!st || st.inflight || !st.pending.length) { return; }
	st.inflight = true;
	st.token = (st.token || 0) + 1;
	var token = st.token;
	var batches = st.pending; st.pending = [];
	var appSettings = st.settings; st.settings = [];
	var needBar = false;
	var plain = [];
	for (var i = 0; i < batches.length; i++) {
		if (batches[i].bar) { needBar = true; }
		plain.push({ uuid: batches[i].uuid, ops: batches[i].ops });
	}
	var incoming = { pen_room_ops: plain };
	if (appSettings.length) { incoming.settings = appSettings; }
	var landed = false;
	var finish = function (ok) {
		if (landed || st.token !== token) { return; }
		landed = true;
		st.inflight = false;
		if (ok === false && typeof penSidebarReloadById === 'function') {
			penSidebarReloadById(key);
		}
		if (ok !== false && needBar && typeof penRoomBarRefreshById === 'function') {
			penRoomBarRefreshById(key);
		}
		penRoomFieldFlush(key);
	};
	penFieldPost(incoming, finish);
	// The flight's done rides its success handler; if anything there throws
	// first, the queue would wedge with every later save stuck behind it.
	// A save is seconds at most: if this flight is still marked current long
	// after, release it and let the pending ops ride the next flight.
	setTimeout(function () {
		if (st.token === token && st.inflight) { finish(); }
	}, 20000);
}

// A conversation select posts the chosen conversation, then swaps the thread
// and the editor in place. The sidebar never replaces the window.
function penConversationSelect(el, uuid, after) {
	if (!uuid) { return; }
	var win = mailWindowFor(el);
	$.ajax({
		url: '/manager/pen/select',
		type: 'POST',
		dataType: 'json',
		data: { conversation_uuid: uuid },
		success: function () {
			if (typeof penConversationShow === 'function') { penConversationShow(win, uuid, after); }
			else if (after) { after(); }
		},
		error: function () {
			if (typeof penSidebarReload === 'function') { penSidebarReload(win); }
		}
	});
}

// A delete removes the message thread, drops the conversation from the setting
// and picks the next real conversation (or the previous one). If the deleted
// row was not the selected one the selection stays put.
function penConversationDelete(el, uuid) {
	var win = mailWindowFor(el);
	var row = $(el).closest('.pen_conv_row').first();
	if (!row.length) { row = $(el).closest('.chatbot_configure'); }
	var current = penSelectedUuid(el);
	var selected = current === uuid || row.hasClass('selected');
	var next = $();
	if (selected) {
		next = row.nextAll('.pen_conv_row').first();
		if (!next.length) { next = row.prevAll('.pen_conv_row').first(); }
	}
	var next_uuid = selected ? (next.length ? (next.attr('uuid') || '') : '') : current;
	$.ajax({
		url: '/manager/pen/delete',
		type: 'POST',
		dataType: 'json',
		data: { conversation_uuid: uuid, next: next_uuid },
		success: function () {
			var roster_div = win.find('#pen_roster_data').first();
			if (roster_div.length) {
				var data = {};
				try { data = JSON.parse(roster_div.text() || '{}') || {}; } catch (e) { data = {}; }
				delete data[uuid];
				roster_div.text(JSON.stringify(data));
			}
			row.remove();
			if (selected && typeof penConversationShow === 'function') {
				penConversationShow(win, next_uuid);
			}
			else if (typeof penSidebarReload === 'function') {
				penSidebarReload(win);
			}
		},
		error: function () {
			if (typeof penSidebarReload === 'function') { penSidebarReload(win); }
		}
	});
}

$(document).on('change', '.pen_settings', function() {
	var setting = $(this).attr('setting');
	var value = $(this).val();
	var uuid = $(this).closest('.chatbot_configure').attr('uuid');
	if (!uuid || !setting) { return; }
	// The Room owner picker is meaningful only for a principal room: switching
	// You are to Anonymous hides it at once, and back to the principal shows
	// it again without waiting for a sidebar reload.
	if (setting === 'pen_identity') {
		$(this).closest('.chatbot_configure').find('.pen_owner_row').toggle(value === 'principal');
	}
	// Keep the shell's free-run map in step with an edit in this window, so a
	// message sent right after ticking Free run gets the long Stop timer. The
	// cap only matters while free run is on, so its row follows the switch.
	if (setting === 'pen_free') {
		$(this).closest('.chatbot_configure').find('.pen_free_row').toggle(/^(?:1|on|yes|true)$/i.test(value));
		$(this).closest('.wind').find('#pen_room_flow').toggle(/^(?:1|on|yes|true)$/i.test(value));
		try {
			var free_div = $(this).closest('.wind').find('#pen_free_data').first();
			if (free_div.length) {
				var free_map = JSON.parse(free_div.text() || '{}') || {};
				if (/^(?:1|on|yes|true)$/i.test(value)) { free_map[uuid] = 1; } else { delete free_map[uuid]; }
				free_div.text(JSON.stringify(free_map));
			}
		} catch (e) {}
	}
	if (setting === 'pen_flow') {
		var flow_t = function (text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; };
		var bar_flow = $(this).closest('.wind').find('#pen_room_flow');
		if (bar_flow.length) {
			bar_flow.attr('data-flow', value).text(value === 'fluid' ? flow_t('Fluid') : flow_t('Round-robin'));
		}
	}
	// Only the shared assistant role's own defaults are app settings; every
	// conversation field rides the op into the Pen store.
	var app_settings = (setting === 'chatbot_model' || setting === 'chatbot_system_message')
		? [{ setting: setting, value: value }] : [];
	penRoomFieldSave(uuid, [{ scope: 'conversation', field: setting, value: value }], this, app_settings);
});

// Opening a conversation is pressing its list row (the current row wears
// Current; pressing it again just returns to the thread). New starts one
// named conversation, selects it, and opens its configuration panel so it
// can be named and set up at once.
$(document).on('click', '.pen_conv_row', function(e) {
	if ($(e.target).closest('.pen_conv_delete, .pen_conv_edit, .pen_conv_stop').length) { return; }
	var uuid = $(this).attr('uuid') || '';
	if (!uuid) { return; }
	if ($(this).hasClass('selected')) {
		penConversationShow(mailWindowFor(this), uuid);
		return;
	}
	penConversationSelect(this, uuid);
});

$(document).on('click', '#pen_new_conversation', function() {
	var el = this;
	if (typeof penFieldPost !== 'function') { return; }
	var chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
	var uuid = '';
	for (var i = 0; i < 35; i++) { uuid += chars.charAt(Math.floor(Math.random() * chars.length)); }
	var t = function (text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; };
	penFieldPost({
		pen_room_ops: [{ uuid: uuid, ops: [{ scope: 'conversation', field: 'chatbot_conversation_name', value: t('New conversation') }] }]
	}, function (ok) {
		penConversationSelect(el, uuid, function () {
			if (typeof penConfigShow === 'function') { penConfigShow(el, true); }
		});
	});
});

$(document).on('click', '.pen_conv_delete, .chatbot_conversation_delete', function() {
	var configure = $(this).closest('.pen_conv_row').first();
	if (!configure.length) { configure = $(this).closest('.chatbot_configure'); }
	var uuid = configure.attr('uuid');
	var a = $(this);
	if (a.attr('armed') == 'yes') {
		a.attr('armed','no');
		var obg = a.attr('obg');
		a.css({'background-color': obg});
		penConversationDelete(a, uuid);
	}
	else {
		var obg = a.css('background-color');
		a.attr('obg', obg);
		a.css({'background-color': 'red'});
		a.attr('armed', 'yes');

		setTimeout(function() {
			var bgcolor = a.attr('obg');
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');
		},2000);
	}
});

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
// The roster editors in the Pen sidebar (templates/mail/pen_sections.html.ep):
// ticking a character in, choosing its model, media kinds or system notes
// rewrites that conversation's participants[] in the same chatbot_conversations
// JSON the plain pen_settings inputs save to.
function penRoomSave(el) {
	var block = $(el).closest('.chatbot_configure');
	var uuid = block.attr('uuid');
	if (!uuid) { return; }
	var data = {};
	try { data = JSON.parse(mailQuery(el, '#pen_chatbot_data').text() || '{}'); } catch (e) { data = {}; }
	if (!data[uuid]) { data[uuid] = {}; }
	// Every cast row saves its settings as a preset, ticked In or not: the
	// row is the editor for that character's next entrance, and a model or
	// media change on an unticked row must stick instead of reverting on
	// the reload. The checked rows additionally become the live roster.
	var participants = [];
	var presets = [];
	block.find('.pen_participant').each(function () {
		var cid = $(this).attr('character');
		var entry = { character: cid };
		var model = block.find('.pen_participant_model[character="' + cid + '"]').val() || '';
		if (model) { entry.model = model; }
		var notes = block.find('.pen_participant_text[character="' + cid + '"]').val() || '';
		if ($.trim(notes)) { entry.system_message = notes; }
		var kinds = [];
		block.find('.pen_participant_media[character="' + cid + '"]:checked').each(function () { kinds.push($(this).attr('kind')); });
		if (kinds.length && kinds.length < 3) { entry.media = kinds; }
		if (block.find('.pen_participant_vision[character="' + cid + '"]').is(':checked')) { entry.vision = 1; }
		presets.push(entry);
		if ($(this).is(':checked')) { participants.push($.extend({}, entry)); }
	});
	if (presets.length) { data[uuid].participant_presets = presets; }
	else { delete data[uuid].participant_presets; }
	var customNotes = block.find('.pen_custom_text');
	block.find('.pen_custom_row').each(function (idx) {
		var row = $(this);
		var name = $.trim(row.find('.pen_custom_name').val() || '');
		// a named custom row is meant: ticking it in is part of naming it,
		// so its model/media edits stick instead of reverting
		if (name && !row.find('.pen_custom_on').is(':checked')) { row.find('.pen_custom_on').prop('checked', true); }
		if (!row.find('.pen_custom_on').is(':checked')) { return; }
		if (!name) { return; }
		var entry = { name: name };
		var cmodel = row.find('.pen_custom_model').val() || '';
		if (cmodel) { entry.model = cmodel; }
		var cnotes = customNotes.eq(idx).val() || '';
		if ($.trim(cnotes)) { entry.system_message = cnotes; }
		var ckinds = [];
		row.find('.pen_custom_media:checked').each(function () { ckinds.push($(this).attr('kind')); });
		if (ckinds.length && ckinds.length < 3) { entry.media = ckinds; }
		if (row.find('.pen_custom_vision').is(':checked')) { entry.vision = 1; }
		participants.push(entry);
	});
	if (participants.length) { data[uuid].participants = participants; }
	else { delete data[uuid].participants; }
	var jdata = JSON.stringify(data);
	mailQuery(el, '#pen_chatbot_data').text(jdata);
	mailMaker({ settings: [{ setting: 'chatbot_conversations', value: jdata }] }, null, $(el));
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
	$(this).closest('.chatbot_configure').find('.pen_participant_model, .pen_custom_model').val(value);
	penRoomSave(this);
});

// ---- @mention autocomplete ---------------------------------------------------
// Typing @ in a Pen composer lists @all and the room's roster (the hidden
// #pen_roster_data the sidebar render carries), filtered as you type.
function penMentionEntries(el) {
	var uuid = mailQuery(el, '.chatbot_configure.selected').attr('uuid') || '';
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

// ---- running state: spinner in the Pen list + Stop ---------------------------
// A conversation that is still taking its turns shows a spinner on its row in
// the Pen list and a Stop button by the composer. Sending marks it running;
// each Pen reply arriving over the socket resets a quiet timer, and a few
// seconds without one hides both. The server stamps pen_active_<uuid> while
// a round runs, so a freshly opened Pen window can show the same state.
function penRoomMarkWorking(root, uuid, quietMs) {
	if (!root || !root.length || !uuid) { return; }
	root.find('.chatbot_configure[uuid="' + uuid + '"] .pen_spinner').css('display', 'inline-block');
	root.find('#pen_stop_button').show();
	var timer = root.data('penRoomTimer');
	if (timer) { clearTimeout(timer); }
	root.data('penRoomTimer', setTimeout(function () { penRoomMarkIdle(root, uuid); }, quietMs || 60000));
}

function penRoomMarkIdle(root, uuid) {
	if (!root || !root.length) { return; }
	if (uuid) { root.find('.chatbot_configure[uuid="' + uuid + '"] .pen_spinner').hide(); }
	root.find('#pen_stop_button').hide();
}

function penRoomInitialise() {
	$.each(document.querySelectorAll('#pen_active_data'), function (_, div) {
		var root = $(div).closest('.wind');
		if (!root.length || root.data('penRoomInit')) { return; }
		root.data('penRoomInit', 1);
		var active = {};
		try { active = JSON.parse($(div).text() || '{}') || {}; } catch (e) { active = {}; }
		var now = Date.now();
		$.each(active, function (uuid, ts) {
			if (ts && (now - ts) >= 0 && (now - ts) < 180000) { penRoomMarkWorking(root, uuid, 180000 - (now - ts)); }
		});
	});
}

$(document).on('click', '#send_it', function () {
	if (!penMentionIsPen(this)) { return; }
	var root = mailRoot(this);
	var uuid = mailQuery(this, '.chatbot_configure.selected').attr('uuid') || '';
	penRoomMarkWorking(root, uuid, 60000);
});

$(document).on('input', '#message', function () {
	if (!penMentionIsPen(this)) { return; }
	penRoomInitialise();
});

$(document).on('penRoomMessage', function (event, detail) {
	var uuid = (detail && detail.conversation_uuid) || '';
	$.each(document.querySelectorAll('.chatbot_configure.selected'), function (_, row) {
		var rowUuid = $(row).attr('uuid') || '';
		if (uuid && rowUuid !== uuid) { return; }
		var root = $(row).closest('.wind');
		if (root.length) { penRoomMarkWorking(root, rowUuid, 4000); }
	});
});

$(document).on('click', '#pen_stop_button', function () {
	var root = mailRoot(this);
	var uuid = mailQuery(this, '.chatbot_configure.selected').attr('uuid') || '';
	penRoomMarkIdle(root, uuid);
	$.ajax({
		url: '/manager/pen/stop',
		type: 'POST',
		data: { conversation_uuid: uuid },
	});
});

$(document).on('click', '#pen_toggle', function () {
	$.ajax({
		url: '/manager/pen',
		type: 'GET',
		data: { timestamp: Date.now(), window_maker: 'yes' },
		success: function (response) {
			var fresh_id = mailWindowIdFromHtml(response);
			windowMaker(response);
			var fresh = fresh_id ? $('#' + fresh_id) : mailFrontWindow();
			var st = mailState(fresh);
			if (st) { st.section = 'pen'; }
		}
	});
});

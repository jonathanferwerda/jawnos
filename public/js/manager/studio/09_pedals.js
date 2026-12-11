// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ===========================================================================
// The per-track board
// ===========================================================================
// Every channel owns an ordered list of inserts in studioAudio.channels[ch],
// and this part is the UI over that list. The pedalboard is the one FX surface:
// its Add list puts the chosen effect into the chain, and the sheet draws the
// selected track's chain as the stompbox tiles it holds, in signal order. Drag
// a tile to reorder it, press its lamp or stomp to bypass it, and right-click or
// press and hold a tile for Move left, Move right, On/Off and Remove. A track's
// panel never lists effects, so
// choosing one can never cramp its FX/Monitor line or the Auto line under it. The
// song keeps the order and the on/off state in the channel's `fx` records (see
// studioSaver / studioRetriever).
//
// A channel has two chains: In is before the recording (the take is wet) and
// Out is after it (the take stays clean). The board shows one at a time; every
// action below works on the chain the board shows.

// The chain a tile is being dragged from, held only for the duration of a drop.
var studioRackDragChain = null;

// The board shows either the selected track's audio chain or the program's video
// FX. Every open starts on Audio; the mode changes what the board shows, never
// which track is selected.
var studioBoardMode = 'audio';

// A finger has to hold a tile before a reorder starts, so a quick swipe can
// travel along the board instead of picking up a pedal. A mouse is unaffected:
// a trusted press puts the drag back to instant. Touch Punch turns the touch
// into a mouse drag and cancels the browser's own scroll, so the swipe below
// moves the board by hand until a press becomes a reorder.
function studioBoardPressMode(touch) {
	var rack = studioDom('#studio_pedalboard_rack');
	if (!rack.length || typeof rack.sortable !== 'function' || !rack.hasClass('ui-sortable')) { return; }
	rack.sortable('option', { delay: touch ? 250 : 0, distance: touch ? 8 : 0 });
}

document.addEventListener('touchstart', function (event) {
	if (event.target && event.target.closest && event.target.closest('#studio_pedalboard_rack')) {
		studioBoardPressMode(true);
	}
}, { capture: true, passive: true });

document.addEventListener('mousedown', function (event) {
	// Touch Punch's own mousedown is untrusted; only a real mouse resets it.
	if (event.isTrusted === false) { return; }
	if (event.target && event.target.closest && event.target.closest('#studio_pedalboard_rack')) {
		studioBoardPressMode(false);
	}
}, { capture: true });

var studioBoardSwipe = null;

document.addEventListener('touchstart', function (event) {
	studioBoardSwipe = null;
	if (!event.target || !event.target.closest || event.touches.length !== 1) { return; }
	var rack = event.target.closest('#studio_pedalboard_rack');
	if (!rack) { return; }
	// A touch on a knob, a list or the footswitch belongs to that control. The
	// browser may adjust a touch's target to a nearby control, so the test uses
	// the point itself: the artwork under the finger is the board's.
	var under = document.elementFromPoint
		? document.elementFromPoint(event.touches[0].clientX, event.touches[0].clientY)
		: event.target;
	if (under && under.closest && under.closest('.knob, .knob_control, .pedal_knob, .pedal_select_row, .studio_pedal_foot, .studio_pedal_led, select, option, input, button')) { return; }
	studioBoardSwipe = {
		rack: rack,
		x: event.touches[0].clientX,
		y: event.touches[0].clientY,
		left: rack.scrollLeft,
		moved: false
	};
}, { capture: true, passive: true });

document.addEventListener('touchmove', function (event) {
	var swipe = studioBoardSwipe;
	if (!swipe || !event.touches.length) { return; }
	// A held press has become a reorder: the tile follows the finger, not the board.
	var sortable = $(swipe.rack).data('ui-sortable');
	if (sortable && sortable._mouseStarted) { studioBoardSwipe = null; return; }
	var dx = event.touches[0].clientX - swipe.x;
	var dy = event.touches[0].clientY - swipe.y;
	if (!swipe.moved) {
		if (Math.abs(dx) < 6) { return; }
		if (Math.abs(dy) > Math.abs(dx)) { return; }
		swipe.moved = true;
		// Cancel the pending press, so a long swipe cannot turn into a drag when
		// the hold's timer would otherwise fire.
		$(document).trigger($.Event('mouseup'));
	}
	swipe.rack.scrollLeft = swipe.left - dx;
	event.preventDefault();
}, { passive: false });

document.addEventListener('touchend', function () { studioBoardSwipe = null; }, { passive: true });
document.addEventListener('touchcancel', function () { studioBoardSwipe = null; }, { passive: true });

// ---- the controlled machine's board ----------------------------------------
//
// A controller draws the peer's selected track, not its own channels. The
// target publishes that chain as plain records; the adapter below gives the
// tile builder the same shape an insert has, and every edit becomes one `pedal`
// command. The target runs the same command through its own board functions,
// so a remote edit and a local one take the same path.
var studioRemoteBoard = null;
var studioRemoteBoardSig = '';
// A press is optimistic: the adapter changes its own copy at once and sends the
// command. A state poll that lands before the peer has applied the change must
// not repaint the sheet under the person's hand, so a short hold defers the
// redraw; a poll during the hold is remembered and drawn when it ends.
var studioRemoteBoardHold = 0;
var studioRemoteBoardHoldTimer = 0;
var studioRemoteBoardPending = false;

// Redraw the sheet from the adapter's records. A hidden board, or a selected
// track that is not the peer's, waits for the next open or poll instead.
function studioRemoteBoardRender() {
	if (!studioRemoteBoard) { return false; }
	if (!studioDom('#pedalboard').is(':visible') || String(studioPaletteChannel()) !== String(studioRemoteBoard.track)) {
		studioRemoteBoardPending = true;
		return false;
	}
	studioRackRender(studioRemoteBoard.track);
	studioPaletteLabel();
	studioUpdatePedalLamps();
	studioRemoteBoardPending = false;
	return true;
}

// An optimistic edit holds the redraw for a moment. `redraw` is true for a
// structural edit (a stomp, a move, an add) whose DOM must change now, and
// false for a knob, whose input already carries the value and must not be
// rebuilt under the hand.
function studioRemoteBoardTouched(redraw) {
	studioRemoteBoardHold = Date.now() + 900;
	if (redraw) { studioRemoteBoardRender(); }
	if (studioRemoteBoardHoldTimer) { clearTimeout(studioRemoteBoardHoldTimer); }
	studioRemoteBoardHoldTimer = setTimeout(function () {
		studioRemoteBoardHoldTimer = 0;
		studioRemoteBoardHold = 0;
		if (studioRemoteBoardPending) { studioRemoteBoardRender(); }
	}, 950);
}

function studioRemoteBoardCopy(list) {
	var out = [];
	(list || []).forEach(function (entry) {
		if (!entry || !entry.name) { return; }
		out.push({ name: String(entry.name), bypassed: !!entry.bypassed, values: $.extend({}, entry.values || {}) });
	});
	return out;
}

function studioRemoteBoardList(ch, chain) {
	if (!studioRemoteBoard || String(studioRemoteBoard.track) !== String(ch)) { return null; }
	return (chain === 'out') ? studioRemoteBoard.out : studioRemoteBoard.in;
}

function studioRemoteBoardFind(ch, name, chain) {
	var list = studioRemoteBoardList(ch, chain);
	if (!list) { return null; }
	for (var i = 0; i < list.length; i++) { if (String(list[i].name) === String(name)) { return list[i]; } }
	return null;
}

function studioRemoteBoardApply(pedals) {
	if (!pedals || !studioRemoteWhole(pedals.track)) {
		studioRemoteBoard = null;
		studioRemoteBoardSig = '';
		return false;
	}
	var next = {
		track: studioRemoteWhole(pedals.track),
		chain: String(pedals.chain || 'in') === 'out' ? 'out' : 'in',
		in: studioRemoteBoardCopy(pedals.in),
		out: studioRemoteBoardCopy(pedals.out)
	};
	var sig = JSON.stringify(next);
	var changed = (sig !== studioRemoteBoardSig);
	studioRemoteBoard = next;
	studioRemoteBoardSig = sig;
	if (!changed) { return true; }
	if (Date.now() < studioRemoteBoardHold) { studioRemoteBoardPending = true; return true; }
	studioRemoteBoardRender();
	return true;
}

function studioRemoteBoardChannel(ch) {
	if (!(typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget)) { return null; }
	if (!studioRemoteBoard || String(studioRemoteBoard.track) !== String(ch)) {
		return { inserts: [], outInserts: [], insertByName: {}, outInsertByName: {}, rackChain: 'in' };
	}
	var wrap = function (entry) {
		return {
			name: entry.name,
			bypassed: !!entry.bypassed,
			values: entry.values,
			remote: true,
			// A redraw must never post: only a press may. These change the
			// adapter's copy, which a tile's builder writes defaults into.
			set: function (control, value) { entry.values[control] = value; },
			setBypass: function (on) { entry.bypassed = !!on; }
		};
	};
	var ins = (studioRemoteBoard.in || []).map(wrap);
	var outs = (studioRemoteBoard.out || []).map(wrap);
	var by = function (list) { var map = {}; list.forEach(function (item) { map[item.name] = item; }); return map; };
	return { inserts: ins, outInserts: outs, insertByName: by(ins), outInsertByName: by(outs), rackChain: studioRemoteBoard.chain };
}

function studioBoardChannel(ch) { return studioRemoteBoardChannel(ch) || studioAudio.channels[ch]; }

// The chain a board action reads and writes. On a controller this is the peer's
// choice, not this machine's local rack view.
function studioRackChain(ch) {
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget) {
		return (studioRemoteBoard && String(studioRemoteBoard.track) === String(ch) && studioRemoteBoard.chain === 'out') ? 'out' : 'in';
	}
	return studioChannelChain(ch);
}

function studioRemotePedalCommand(action, data) {
	if (!(typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget)) { return false; }
	return studioRemoteCommand('pedal', $.extend({ action: action }, data || {}));
}

// A knob streams while it is dragged. One command per control after the hand
// settles is enough, and the last value wins.
function studioRemotePedalSet(ch, name, control, value, chain) {
	var ins = studioRemoteBoardFind(ch, name, chain);
	if (ins) { ins.values[control] = value; }
	if (!(typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget)) { return false; }
	studioRemoteBoardTouched(false);
	studioRemoteCommandLater('pedal:' + ch + ':' + chain + ':' + name + ':' + control, 'pedal',
		{ action: 'set', track: ch, chain: chain, insert: name, control: control, value: value }, 90);
	return true;
}

function studioRemotePedalBypass(ch, name, on, chain) {
	var ins = studioRemoteBoardFind(ch, name, chain);
	if (ins) { ins.bypassed = !!on; }
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('bypass', { track: ch, chain: chain, insert: name, on: on ? 1 : 0 });
}

function studioRemotePedalInsert(ch, name, chain) {
	var list = studioRemoteBoardList(ch, chain);
	if (list && !studioRemoteBoardFind(ch, name, chain)) {
		list.push({ name: String(name), bypassed: false, values: {} });
	}
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('insert', { track: ch, chain: chain, insert: name });
}

function studioRemotePedalRemove(ch, name, chain) {
	var list = studioRemoteBoardList(ch, chain);
	if (list) {
		for (var i = list.length - 1; i >= 0; i--) { if (String(list[i].name) === String(name)) { list.splice(i, 1); } }
	}
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('remove', { track: ch, chain: chain, insert: name });
}

function studioRemotePedalMove(ch, name, delta, chain) {
	var list = studioRemoteBoardList(ch, chain);
	var ins = studioRemoteBoardFind(ch, name, chain);
	var at = list ? list.indexOf(ins) : -1;
	if (at >= 0) {
		var to = at + delta;
		if (to >= 0 && to < list.length) { list.splice(at, 1); list.splice(to, 0, ins); }
	}
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('move', { track: ch, chain: chain, insert: name, delta: delta });
}

function studioRemotePedalOrder(ch, names, chain) {
	var list = studioRemoteBoardList(ch, chain);
	if (list) {
		var next = [];
		(names || []).forEach(function (n) {
			var found = null;
			list.forEach(function (item) { if (!found && String(item.name) === String(n)) { found = item; } });
			if (found && next.indexOf(found) < 0) { next.push(found); }
		});
		list.forEach(function (item) { if (next.indexOf(item) < 0) { next.push(item); } });
		if (chain === 'out') { studioRemoteBoard.out = next; } else { studioRemoteBoard.in = next; }
	}
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('order', { track: ch, chain: chain, order: names });
}

function studioRemotePedalChain(ch, chain) {
	chain = (chain === 'out') ? 'out' : 'in';
	if (studioRemoteBoard && String(studioRemoteBoard.track) === String(ch)) { studioRemoteBoard.chain = chain; }
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('chain', { track: ch, chain: chain });
}

function studioRemotePedalReplace(ch, chain, records) {
	var ins = [];
	var shown = [];
	(records || []).forEach(function (item) {
		if (!item || !item.name) { return; }
		ins.push({ name: String(item.name), bypass: !!item.bypass, values: $.extend({}, item.values || {}) });
		shown.push({ name: String(item.name), bypassed: !!item.bypass, values: $.extend({}, item.values || {}) });
	});
	if (studioRemoteBoard && String(studioRemoteBoard.track) === String(ch)) {
		if (chain === 'out') { studioRemoteBoard.out = shown; } else { studioRemoteBoard.in = shown; }
	}
	studioRemoteBoardTouched(true);
	return studioRemotePedalCommand('replace', { track: ch, chain: chain, inserts: ins });
}

// The target side of a pedal command. This is the only place a remote edit
// enters the target's audio: it calls the same functions a local press does,
// so the engine hears a knob live and the song is saved exactly once.
function studioRemotePedalApply(payload) {
	payload = payload || {};
	var ch = studioRemoteWhole(payload.track);
	if (!ch || !studioAudio.channels[ch]) { return false; }
	var chain = (String(payload.chain || 'in') === 'out') ? 'out' : 'in';
	var action = String(payload.action || '').toLowerCase();
	var name = String(payload.insert || '');
	// An effect name is an identifier, never a path, a space or an HTML string.
	if (name && !/^[A-Za-z][A-Za-z0-9_]{0,39}$/.test(name)) { return false; }
	if (action === 'set') {
		var control = String(payload.control || '');
		if (!name || !/^[a-z][a-z0-9_]*$/.test(control)) { return false; }
		var value = payload.value;
		if (value && (typeof value === 'object' || typeof value === 'function')) { return false; }
		if (typeof value === 'string' && value.length > 200) { return false; }
		studioInsertControl(ch, name, control, value, chain);
		return true;
	}
	if (action === 'bypass') { return studioSetInsertBypass(ch, name, studioRemoteTruthy(payload.on), chain); }
	if (action === 'insert') { if (!name) { return false; } studioSetInsert(ch, name, true, chain); return true; }
	if (action === 'remove') { if (!name) { return false; } studioSetInsert(ch, name, false, chain); return true; }
	if (action === 'move') {
		var delta = parseInt(payload.delta, 10);
		if (!name || !delta || delta < -64 || delta > 64) { return false; }
		studioRackMove(ch, name, delta, chain);
		return true;
	}
	if (action === 'order') {
		var order = payload.order;
		if (!Array.isArray(order) || order.length > 64) { return false; }
		return studioRemotePedalOrderApply(ch, order, chain);
	}
	if (action === 'chain') {
		studioSetChannelChain(ch, chain);
		studioRackRender(ch);
		studioSaver();
		return true;
	}
	if (action === 'replace') {
		var records = payload.inserts;
		if (!Array.isArray(records) || records.length > 64) { return false; }
		var clean = [];
		records.forEach(function (item) {
			if (!item || !item.name) { return; }
			var n = String(item.name);
			if (!/^[A-Za-z][A-Za-z0-9_]{0,39}$/.test(n)) { return; }
			var off = (item.bypass !== undefined) ? item.bypass : item.bypassed;
			clean.push({ name: n, bypass: !!off, values: $.extend({}, item.values || {}) });
		});
		return studioBoardApplyRecords(ch, chain, clean);
	}
	return false;
}

function studioRemotePedalOrderApply(ch, names, chain) {
	var c = studioAudio.channels[ch];
	if (!c) { return false; }
	var out = chain === 'out';
	var map = out ? c.outInsertByName : c.insertByName;
	var list = out ? c.outInserts : c.inserts;
	var next = [];
	names.forEach(function (n) { var ins = map[n]; if (ins && next.indexOf(ins) < 0) { next.push(ins); } });
	list.forEach(function (ins) { if (next.indexOf(ins) < 0) { next.push(ins); } });
	if (out) { c.outInserts = next; studioRebuildOutputs(ch); }
	else { c.inserts = next; studioRebuildInserts(ch); }
	studioRackRender(ch);
	studioUpdatePedalLamps();
	studioSaver();
	studioListenRearm(ch, chain);
	if (out && typeof studioEnginePlanTouched === 'function' && studioEnginePlanTouched()) { studioTakesChanged(); }
	return true;
}

// Put a board's records into one chain: empty it, add the records back in order,
// then restore each knob value and stomp state. A saved-board load and a remote
// `replace` both land here, so the two are the same operation and a controller
// can recall a saved board onto the machine it drives.
function studioBoardApplyRecords(ch, chain, records) {
	var c = studioAudio.channels[ch];
	if (!c) { return false; }
	var out = (chain === 'out');
	var list = out ? c.outInserts : c.inserts;
	list.slice().forEach(function (ins) {
		studioSetInsert(ch, ins.name, false, chain);
	});
	(records || []).forEach(function (item) {
		if (!item || !item.name) { return; }
		studioSetInsert(ch, item.name, true, chain);
	});
	var byName = out ? c.outInsertByName : c.insertByName;
	(records || []).forEach(function (item) {
		if (!item || !item.name) { return; }
		var ins = byName[item.name];
		if (!ins) { return; }
		var values = item.values || {};
		Object.keys(values).forEach(function (control) { ins.set(control, values[control]); });
		if (ins.setBypass) { ins.setBypass(!!item.bypass); }
		else { ins.bypassed = !!item.bypass; }
	});
	// The bypass state decides which inserts are wired in, so rebuild once after
	// every saved state is back. The rack is drawn last, after the values are in
	// place: drawing before the restore would leave the tiles on the builder's
	// defaults, and applying those back would overwrite the board just loaded.
	if (out) { studioRebuildOutputs(ch); } else { studioRebuildInserts(ch); }
	studioRackRender(ch);
	studioUpdatePedalLamps();
	studioSaver();
	studioListenRearm(ch, chain);
	if (out && typeof studioEnginePlanTouched === 'function' && studioEnginePlanTouched()) { studioTakesChanged(); }
	return true;
}

function studioRackFind(ch, name, chain) {
	var c = studioBoardChannel(ch);
	if (!c) { return null; }
	chain = (chain === 'out') ? 'out' : ((chain === 'in') ? 'in' : studioRackChain(ch));
	var map = (chain === 'out') ? c.outInsertByName : c.insertByName;
	return map[name] || null;
}

// Every action on the board resolves its insert from the tile it was pressed on:
// that tile's channel, chain and insert name. Never the selected channel, and
// never a chain that can flip while the click is in flight, so a tile can only
// ever act on the insert it draws.
function studioTileTarget(row) {
	var tile = $(row).closest('.studio_rack_tile');
	if (!tile.length) { return null; }
	var ch = tile.attr('channel');
	var name = tile.attr('insert');
	if (!ch || !name) { return null; }
	var chain = (tile.attr('chain') === 'out') ? 'out' : 'in';
	return { ch: ch, name: name, chain: chain, ins: studioRackFind(ch, name, chain) };
}

// A tile with no library entry (an old song's name, or a future effect) is
// drawn from the contract instead, so it still has knobs and a stomp.
function studioStompButton(effect, hint) {
	// The footswitch is drawn, not an image: a fixed plate with four grip lines.
	// One <button> means the whole plate is the click target, and changing the
	// on/off state cannot move it.
	var button = $('<button type="button" class="studio_pedal_foot studio_pedal_stomp" control="stomp" aria-pressed="false"></button>');
	if (effect) { button.attr('effect', effect); }
	button.attr('hint', hint || studioLayoutText('Turn this pedal on or off for this track'));
	for (var i = 0; i < 4; i++) { $('<span aria-hidden="true"></span>').appendTo(button); }
	return button;
}

function studioRackFallbackTile(ins) {
	var spec = studioEffectSpec(ins.name);
	var tile = $('<span class="pedal pedal_graphic studio_rack_tile"></span>');
	var tint = (window.jawnos_studio_palette_colour || {})[studioEffectKind(ins.name)];
	if (tint) { tile.css('--pedal-tint', tint); }
	$('<span class="studio_pedal_led" role="button" aria-pressed="false"></span>')
		.attr('hint', studioLayoutText('Turn this pedal on or off for this track')).appendTo(tile);
	$('<span class="pedal_body" aria-hidden="true"></span>').appendTo(tile);
	$('<b class="pedal_title"></b>')
		.text(studioLayoutText(spec && spec['label'] ? spec['label'] : ins.name)).appendTo(tile);
	var controls = $('<span class="pedal_controls"></span>');
	$.each((spec && spec['controls']) || [], function (i, control) {
		var label = $('<label class="pedal_select_row"></label>');
		$('<span class="pedal_knob_label"></span>')
			.text(studioLayoutText(control['label'] || control['control'])).appendTo(label);
		var input;
		if (control['typed']) {
			// A typed control is the tempo sync field: a visible text entry over a
			// datalist of the common divisions, so a division the list omits can
			// still be typed. The id is per insert; this tile is not cloned.
			var safe = String(ins.name).replace(/[^A-Za-z0-9_-]/g, '_') + '_' + String(control['control']).replace(/[^A-Za-z0-9_-]/g, '_');
			var listId = 'studio_tempo_fb_' + safe;
			input = $('<input type="text" class="studio_pedal_text pedal_text">').attr('list', listId);
			var datalist = $('<datalist></datalist>').attr('id', listId);
			$.each(control['options'] || [], function (index, option) {
				$('<option></option>').attr('value', option).appendTo(datalist);
			});
			datalist.appendTo(label);
		}
		else if (control['options']) {
			input = $('<select class="studio_pedal_model pedal_select"></select>');
			$.each(control['options'], function (index, option) {
				$('<option></option>').attr('value', index).text(studioLayoutText(option)).appendTo(input);
			});
		}
		else {
			input = $('<input type="range" min="0" max="100" class="knob_control" style="display:none;">');
		}
		input.attr('control', control['control']).attr('channel', ins.name).appendTo(label);
		label.appendTo(controls);
	});
	controls.appendTo(tile);
	studioStompButton(ins.name, studioLayoutText('Bypass this effect without removing it')).appendTo(tile);
	return tile;
}

// One insert as the stompbox the chain holds. The library above supplies the
// artwork, knobs, button and tuner display; the clone carries this insert's
// name so its controls and its X act on the effect in this chain.
function studioRackTile(ch, ins, chain) {
	var kind = studioEffectKind(ins.name);
	var source = studioDom('#studio_pedalboard_tiles .pedal').filter(function () {
		return studioEffectKind($(this).attr('data-effect')) === kind;
	}).first();
	var tile = source.length ? source.clone() : studioRackFallbackTile(ins);
	tile.removeAttr('id').find('[id]').removeAttr('id');
	// A cloned typed control lost its datalist id with the clone's other ids.
	// Give each tile its own, named after the insert, so two synced pedals on one
	// board cannot point at the same list.
	var listSeq = 0;
	tile.find('.studio_pedal_text').each(function () {
		var input = $(this);
		var list = input.closest('label').find('datalist').first();
		if (!list.length) { return; }
		var safe = String(ins.name).replace(/[^A-Za-z0-9_-]/g, '_');
		var id = 'studio_tempo_tile_' + ch + '_' + safe + '_' + (listSeq++);
		list.attr('id', id);
		input.attr('list', id);
	});
	tile.addClass('studio_rack_tile')
		.attr('channel', ch).attr('insert', ins.name).attr('chain', chain || 'in')
		.attr('data-effect', ins.name);
	// The controls belong to this insert, not to the library's macro name.
	tile.find('[channel]').attr('channel', ins.name);
	tile.find('[effect]').attr('effect', ins.name);
	// The insert's own values are the ones the knobs and dropdowns show. A fresh
	// insert takes the tile's defaults, exactly as the old shelf did on entry.
	tile.find('.knob_control, .studio_pedal_model, .studio_pedal_text').each(function () {
		var control = $(this).attr('control');
		var value = (ins.values && ins.values[control] !== undefined) ? ins.values[control] : $(this).val();
		// A Sync field (and the Loop's Bars field) shows `off` as its placeholder,
		// not as its value: a field whose value is `off` filters its datalist down to
		// the one matching row. Left empty, the field shows every choice as soon as
		// it is pressed.
		if ((String(control) === 'sync' || String(control) === 'bars')
			&& (value === undefined || value === null || String(value) === ''
				|| String(value).toLowerCase() === 'off')) {
			value = '';
			$(this).attr('placeholder', 'off');
		}
		$(this).val(value);
		if ((!ins.values || ins.values[control] === undefined) && value !== undefined) {
			ins.set(control, value);
		}
		// The picture and the value above it follow the input: a tile built from a
		// saved song must show where its knobs were left, not sit at zero.
		if ($(this).hasClass('knob_control') && typeof studioKnobPaint === 'function') {
			studioKnobPaint($(this), tile);
		}
	});
	var on = !ins.bypassed;
	if (!on) { tile.addClass('studio_rack_off'); }
	// The tile is born in step with its insert: the plate reads the same state the
	// lamp does before any later paint runs. Opening the board draws tiles without
	// a lamp pass, so a bypassed insert must not show "On".
	tile.find('.studio_pedal_foot').attr('aria-pressed', on ? 'true' : 'false');
	if (tile.attr('data-tuner') === 'yes') {
		// Jtune's lamp is the tuner's light, not an effect lamp: paint it from the
		// tuner, so opening the board never shows a stale colour.
		if (typeof studioTunerPaintLamp === 'function') { studioTunerPaintLamp(tile); }
	}
	else {
		var lampLabel = studioPedalLampLabel(on);
		tile.find('.studio_pedal_led').attr({
			'aria-pressed': on ? 'true' : 'false',
			title: lampLabel,
			hint: lampLabel
		});
	}
	// A synced time control is resolved against the song's BPM as the tile is
	// drawn, so a restored song and a new insert sound the same before a knob
	// moves. An Out insert is browser playback only and is not posted.
	if (typeof studioTempoSyncApply === 'function') { studioTempoSyncApply(ins, ch, chain !== 'out'); }
	// A loop tile is born with its badge and its transport state, not only after
	// the first lamp pass.
	if (studioLoopKind(ins)) { studioLoopPaintTile(tile, ins); }
	return tile;
}

function studioRackRender(ch) {
	// The video board follows the same selection as the audio chain. Doing it
	// here means every path that redraws the rack (panel, strip, media, remote)
	// also swaps the per-track video board, without a second set of handlers.
	if (typeof studioVideoFxFollow === 'function') { studioVideoFxFollow(); }
	var holder = studioDom('#studio_pedalboard_rack');
	var header = studioDom('#studio_pedalboard_chain');
	var c = studioBoardChannel(ch);
	if (!holder.length || !c) { return; }
	// One sheet, one chain: a render for a track that is not selected would put
	// the wrong inserts under the Add bar, so it is skipped.
	if (String(ch) !== String(studioPaletteChannel())) { return; }
	var chain = studioRackChain(ch);
	// every board action reads this attribute to find its channel
	holder.attr('channel', ch);
	header.attr('channel', ch).find('.studio_chain_toggle').remove();
	holder.empty();
	// In is before the recording, so its pedals print into the take; Out is
	// after it, so the take stays clean. One switch chooses what the board shows
	// and what the palette adds to.
	var toggle = $('<span class="studio_chain_toggle"></span>');
	$.each([['in', 'In', 'Before the recording'], ['out', 'Out', 'After the recording']], function (i, choice) {
		$('<button class="studio_chain_choice hover"></button>')
			.attr('chain', choice[0])
			.attr('aria-pressed', chain === choice[0] ? 'true' : 'false')
			.attr('hint', studioLayoutText(choice[2]))
			.text(studioLayoutText(choice[1]))
			.appendTo(toggle);
	});
	header.prepend(toggle);
	var list = (chain === 'out') ? c.outInserts : c.inserts;
	list.forEach(function (ins) { holder.append(studioRackTile(ch, ins, chain)); });
	if (!list.length) {
		holder.append($('<span class="studio_board_empty"></span>')
			.text(studioLayoutText('Add an effect to this chain')));
	}
	if (holder.children('.studio_rack_tile').length && typeof holder.sortable === 'function' && !holder.hasClass('ui-sortable')) {
		// jQuery UI sortable is the house drag helper (the taskbar uses it too).
		// Its default cancel list keeps the knobs, dropdowns and stomp usable. A
		// finished drag settles on `update`; `stop` is the fallback for a drop that
		// changed nothing. Either way the tile's place is written to the chain and
		// the board is drawn again from that model.
		var dropped = false;
		var settle = function (event, ui) {
			var holder = ui.item.closest('.studio_channel_rack');
			// the channel and chain come from the tile itself, not this render's
			// closure: the tile knows where the drop put it
			var to = String(holder.attr('channel') || ui.item.attr('channel') || '');
			var from = String(ui.item.attr('channel') || to);
			var name = ui.item.attr('insert');
			var chain = String(ui.item.attr('chain') || '');
			if (!name || !to) { return; }
			// Let sortable finish its own stop before the board is rebuilt; the drop
			// position is already known, so the work is deferred, not lost.
			setTimeout(function () {
				studioRackDragChain = chain || studioRackChain(from);
				if (from !== to) { studioRackMoveInsert(from, to, name); } else { studioRackReorder(to); }
				studioRackDragChain = null;
			}, 0);
		};
		holder.sortable({
			items: '> .studio_rack_tile',
			// No `axis`: jQuery UI writes only the axis it is not locked out of, so a
			// horizontal-only sort never sets the clone's `top` and the picture rides
			// the top of the page instead of the cursor. The row is one line, so the
			// pointer's vertical travel changes nothing about where the drop lands.
			tolerance: 'pointer',
			// Every tile lives on the one board, so a drop lands in the same chain;
			// the settle handler still tolerates a tile that says it came from elsewhere.
			connectWith: '.studio_channel_rack',
			placeholder: 'studio_rack_placeholder',
			forcePlaceholderSize: true,
			// the clone rides the body, above every panel and the pedal sheet
			helper: 'clone',
			appendTo: 'body',
			zIndex: 90000,
			// Knobs, dropdowns, the lamp and the stomp stay clickable; the artwork is
			// the handle, as it was on the shelf.
			cancel: '.knob, .knob_control, .pedal_knob, .pedal_select_row, .studio_pedal_foot, .studio_pedal_led, select, option, input, button',
			cursor: 'var(--jawnos-cursor-grabbing, grabbing)',
			update: function (event, ui) {
				dropped = true;
				settle(event, ui);
			},
			stop: function (event, ui) {
				if (!dropped) { settle(event, ui); }
				dropped = false;
			}
		});
	}
	// The mode's face (and the In/Out toggle it owns) is reasserted after every
	// render, because a render rebuilds the chain header and the rack.
	if (typeof studioBoardModeApply === 'function') { studioBoardModeApply(studioBoardMode); }
}

function studioRackRenderAll() {
	// the sheet carries one chain at a time, so only the selected track draws
	studioRackRender(studioPaletteChannel());
	studioPaletteLabel();
	studioUpdatePedalLamps();
	// A song restore sets each insert's `sync` string before this draw; resolve
	// every synced insert now, not on the next knob move.
	if (typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
}

// Move one insert from one channel's chain to another, keeping the order the
// dropped row landed in. The row's chain travels with it, so a drop between
// tracks stays in the same chain. The source's audio chain is rebuilt without
// it and the destination's with it; the song's fx order follows.
function studioRackMoveInsert(from, to, name) {
	var src = studioAudio.channels[from];
	var dst = studioAudio.channels[to];
	if (!src || !dst) { return; }
	var chain = (studioRackDragChain === 'out') ? 'out' : 'in';
	var out = chain === 'out';
	var srcMap = out ? src.outInsertByName : src.insertByName;
	var dstMap = out ? dst.outInsertByName : dst.insertByName;
	var ins = srcMap[name];
	if (!ins) { return; }
	delete srcMap[name];
	if (out) { src.outInserts = src.outInserts.filter(function (x) { return x !== ins; }); }
	else { src.inserts = src.inserts.filter(function (x) { return x !== ins; }); }
	if (out) { dst.outInserts.push(ins); }
	else { dst.inserts.push(ins); }
	dstMap[name] = ins;
	if (ins.loopContext) { ins.loopContext.ch = to; ins.loopContext.chain = chain; }
	var order = [];
	studioDom('#studio_pedalboard_rack .studio_rack_tile').each(function () {
		order.push($(this).attr('insert'));
	});
	var next = [];
	order.forEach(function (n) {
		var x = dstMap[n];
		if (x && next.indexOf(x) === -1) { next.push(x); }
	});
	var dstList = out ? dst.outInserts : dst.inserts;
	dstList.forEach(function (x) { if (next.indexOf(x) === -1) { next.push(x); } });
	if (out) { dst.outInserts = next; } else { dst.inserts = next; }
	// the moved insert's edges belong to its old channel's graph
	if (ins.output) { try { ins.output.disconnect(); } catch (e) {} }
	studioRebuildInserts(from);
	studioRebuildInserts(to);
	studioRebuildOutputs(from);
	studioRebuildOutputs(to);
	studioRackRender(from);
	studioRackRender(to);
	studioUpdateFxBadges();
	studioSaver();
	studioListenRearm(from, chain);
	studioListenRearm(to, chain);
	if (out && typeof studioEnginePlanTouched === 'function' && studioEnginePlanTouched()) { studioTakesChanged(); }
}

function studioRackReorder(ch) {
	// A drag on a controller is one `order` command; the peer's own drag path
	// rebuilds its graph and re-arms its Listen.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && typeof studioRemotePedalOrder === 'function') {
		var seq = [];
		studioDom('#studio_pedalboard_rack .studio_rack_tile').each(function () {
			var n = $(this).attr('insert');
			if (n) { seq.push(n); }
		});
		studioRemotePedalOrder(ch, seq, studioRackChain(ch));
		return;
	}
	var c = studioAudio.channels[ch];
	if (!c) { return; }
	var chain = studioRackChain(ch);
	var out = chain === 'out';
	var map = out ? c.outInsertByName : c.insertByName;
	var list = out ? c.outInserts : c.inserts;
	var order = [];
	studioDom('#studio_pedalboard_rack .studio_rack_tile').each(function () {
		order.push($(this).attr('insert'));
	});
	var next = [];
	order.forEach(function (name) {
		var ins = map[name];
		if (ins && next.indexOf(ins) === -1) { next.push(ins); }
	});
	// An insert the DOM does not know about (a race while rendering) keeps its
	// place at the end rather than falling out of the chain.
	list.forEach(function (ins) { if (next.indexOf(ins) === -1) { next.push(ins); } });
	if (out) { c.outInserts = next; studioRebuildOutputs(ch); }
	else { c.inserts = next; studioRebuildInserts(ch); }
	// The drag only moved DOM nodes; redraw the rows from the chain now, then
	// paint their lamps (and let a listening tuner follow its insert).
	studioRackRender(ch);
	studioUpdatePedalLamps();
	studioSaver();
	studioListenRearm(ch, chain);
	if (out && typeof studioEnginePlanTouched === 'function' && studioEnginePlanTouched()) { studioTakesChanged(); }
}

function studioRackMove(ch, name, delta, chain) {
	chain = (chain === 'out') ? 'out' : ((chain === 'in') ? 'in' : studioRackChain(ch));
	// A controller moves the peer's copy and sends one `move`; the target runs its
	// own studioRackMove, so the order and the Listen re-arm are the same there.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && typeof studioRemotePedalMove === 'function') {
		studioRemotePedalMove(ch, name, delta, chain);
		return;
	}
	var c = studioAudio.channels[ch];
	if (!c) { return; }
	var out = chain === 'out';
	var map = out ? c.outInsertByName : c.insertByName;
	var list = out ? c.outInserts : c.inserts;
	var ins = map[name];
	var at = list.indexOf(ins);
	if (at < 0) { return; }
	var to = at + delta;
	if (to < 0 || to >= list.length) { return; }
	list.splice(at, 1);
	list.splice(to, 0, ins);
	if (out) { studioRebuildOutputs(ch); } else { studioRebuildInserts(ch); }
	studioRackRender(ch);
	studioSaver();
	studioListenRearm(ch, chain);
	if (out && typeof studioEnginePlanTouched === 'function' && studioEnginePlanTouched()) { studioTakesChanged(); }
}

// The footswitch: bypass in place, never remove (contract rule 5). The chain is
// the tile's own, so a pedal that also exists in the other chain is never
// switched by a click aimed at this one.
function studioSetInsertBypass(ch, name, on, chain) {
	chain = (chain === 'out') ? 'out' : ((chain === 'in') ? 'in' : studioRackChain(ch));
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && typeof studioRemotePedalBypass === 'function') {
		studioRemotePedalBypass(ch, name, on, chain);
		return true;
	}
	var ins = studioRackFind(ch, name, chain);
	if (!ins) { return false; }
	if (ins.setBypass) { ins.setBypass(on); }
	else { ins.bypassed = !!on; }
	// The graph carries only enabled inserts, so the new bypass state is wired in
	// or out of the chain here. Bypassing the only pedal leaves a plain wire, which
	// is what the engine does with the same insert.
	if (chain === 'out') { studioRebuildOutputs(ch); }
	else { studioRebuildInserts(ch); }
	studioUpdateFxBadges();
	studioRackRender(ch);
	studioUpdatePedalLamps();
	studioSaver();
	// A bypass leaves the chain's shape alone: the engine flips the insert live
	// and the browser rewires in place. Every rendering session - a take, a
	// listen, or the transport's clip strips - hears it as a live parameter, so
	// re-enabling a bypassed insert never re-plans the song (a re-plan stops the
	// strips and gaps the audio).
	var session = (typeof studioEngineParamSession === 'function') ? studioEngineParamSession() : '';
	if (session !== '') { studioEngineInsertBypass(ch, name, !!on); }
	return true;
}

// ---- the lamps -------------------------------------------------------------
//
// Every rack row wears the same lamp: green when the effect is on for the
// selected track, dark red when it is bypassed. The insert is the state; the
// lamp only reads it, so the rack's own footswitch and the lamp can never
// disagree.
function studioPedalInsert(ch, name, chain) {
	// Look in the chain asked for - the tile's, or the one the board shows. A
	// miss may still be the same kind under another name (reverb vs reverb2), but
	// only within that same chain: the other chain is a different insert.
	chain = (chain === 'out') ? 'out' : ((chain === 'in') ? 'in' : studioRackChain(ch));
	var direct = studioRackFind(ch, name, chain);
	if (direct) { return direct; }
	var c = studioBoardChannel(ch);
	if (!c) { return null; }
	var kind = studioEffectKind(name);
	var found = null;
	var list = (chain === 'out') ? c.outInserts : c.inserts;
	list.forEach(function (ins) {
		if (!found && studioEffectKind(ins.name) === kind) { found = ins; }
	});
	return found;
}

// The lamp's label says the state in words, not just the colour.
function studioPedalLampLabel(on) {
	return studioLayoutText(on ? 'On for this track' : 'Off for this track');
}

// ---- the loop pedal --------------------------------------------------------
// The Loop's footswitch is its transport, not its bypass: record, play and stop
// the buffer. The lamp still bypasses the insert like every other pedal, and
// the menu carries the two actions a single foot cannot: Overdub and Clear.
function studioLoopKind(ins) {
	return !!(ins && studioEffectKind(ins.name) === 'loop');
}

function studioLoopFormatTime(seconds) {
	var whole = Math.floor((Number(seconds) || 0) + 0.0005);
	if (!(whole > 0)) { return '0:00'; }
	var minutes = Math.floor(whole / 60);
	var rest = whole % 60;
	return minutes + ':' + (rest < 10 ? '0' : '') + rest;
}

function studioLoopBarLabel(bars) {
	bars = Math.max(0, Math.round(Number(bars) || 0));
	if (!bars) { return ''; }
	return bars + ' ' + studioLayoutText(bars === 1 ? 'bar' : 'bars');
}

function studioLoopInfo(ins) {
	return (ins && typeof ins.loopInfo === 'function') ? ins.loopInfo() : null;
}

// The footswitch on a rack tile. An absent insert is added first, exactly as
// every other library tile does; a remote board has no local buffer to run, so
// its foot keeps the ordinary bypass path.
function studioLoopFootswitch(ch, name, chain) {
	var ins = studioPedalInsert(ch, name, chain);
	if (!ins) { studioSetInsert(ch, name, true, chain); return; }
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget) { return; }
	if (studioLoopKind(ins) && typeof ins.loopFoot === 'function') { ins.loopFoot(); }
	else { studioTogglePedal(ch, name, chain); return; }
	studioUpdatePedalLamps();
	studioSaver();
}

// The recorded length in bars, from the frames the worklet reports and the bar
// length the loop was recorded against. A free loop still knows its tempo, so
// the badge can name the bars it happens to fill.
function studioLoopBadge(info) {
	var state = (info && info.state) || 'empty';
	var rate = (info && info.sampleRate) ? info.sampleRate : 48000;
	var frames = (info && info.frames) || 0;
	var write = (info && info.write) || 0;
	var target = (info && info.targetFrames) || 0;
	var bars = (info && info.bars) || 0;
	var bar = (info && info.barSeconds) || 0;
	var recorded = (state === 'recording' ? write : frames) / rate;
	var targetSeconds = target / rate;
	if (state === 'recording') {
		return '\u25cf ' + studioLoopFormatTime(recorded) + (targetSeconds > 0 ? ' / ' + studioLoopFormatTime(targetSeconds) : '');
	}
	if (state === 'armed') {
		return studioLayoutText('Armed') + (bars ? ' \u00b7 ' + studioLoopBarLabel(bars) : '');
	}
	if (state === 'playing' || state === 'overdubbing') {
		var mark = (state === 'overdubbing') ? '\u25c9 ' : '\u25b6 ';
		var length = bar > 0 ? studioLoopBarLabel(frames / rate / bar) : '';
		if (!length && bars) { length = studioLoopBarLabel(bars); }
		return mark + studioLoopFormatTime(recorded) + (length ? ' \u00b7 ' + length : '');
	}
	if (state === 'stopped') {
		return '\u25a0 ' + studioLoopFormatTime(recorded);
	}
	if (info && info.failed) { return studioLayoutText('Unavailable'); }
	return bars ? studioLoopBarLabel(bars) : studioLoopFormatTime(0);
}

function studioLoopPaintTile(tile, ins) {
	if (!tile || !tile.length) { return; }
	var info = studioLoopInfo(ins);
	var state = (info && info.state) || 'empty';
	var on = !!(ins && !ins.bypassed);
	var active = (state === 'recording');
	var armed = (state === 'armed');
	var playing = (state === 'playing' || state === 'overdubbing');
	tile.toggleClass('studio_loop_recording', !!(on && active));
	tile.toggleClass('studio_loop_armed', !!(on && armed));
	tile.toggleClass('studio_loop_playing', !!(on && playing));
	tile.toggleClass('studio_rack_off', !on);
	var footHint = studioLayoutText('Record, play or stop the loop');
	if (armed) { footHint = studioLayoutText('Wait for the bar line, or press again to cancel'); }
	else if (active) { footHint = studioLayoutText('Finish recording and play the loop'); }
	else if (playing) { footHint = studioLayoutText('Stop the loop'); }
	else if (state === 'stopped') { footHint = studioLayoutText('Play the loop'); }
	if (info && info.failed) { footHint = studioLayoutText('This browser cannot record a loop'); }
	var lamp = studioPedalLampLabel(on);
	tile.find('.studio_pedal_led').attr({
		'aria-pressed': on ? 'true' : 'false',
		title: lamp,
		hint: lamp
	});
	tile.find('.studio_pedal_foot').attr({
		'aria-pressed': (active || armed || playing) ? 'true' : 'false',
		title: footHint,
		hint: footHint
	});
	var badge = tile.find('.studio_loop_badge');
	if (!badge.length) {
		badge = $('<span class="studio_loop_badge" aria-hidden="true"></span>').appendTo(tile);
	}
	badge.text(studioLoopBadge(info));
}

// The worklet posts a state or progress message a few times a second; repaint
// only the loop tiles, not the whole board.
function studioLoopRepaint() {
	studioDom('#studio_pedalboard_rack .studio_rack_tile').each(function () {
		var tile = $(this);
		var ins = studioRackFind(tile.attr('channel') || studioPaletteChannel(), tile.attr('insert'), tile.attr('chain'));
		if (studioLoopKind(ins)) { studioLoopPaintTile(tile, ins); }
	});
}

function studioUpdatePedalLamps() {
	// every tile on the board, painted from the insert it stands for
	studioDom('#studio_pedalboard_rack .studio_rack_tile').each(function () {
		var tile = $(this);
		// The tile's own channel, so a lamp always reads its insert even if the
		// selection moved while the board was still on screen.
		var ins = studioRackFind(tile.attr('channel') || studioPaletteChannel(), tile.attr('insert'), tile.attr('chain'));
		if (studioLoopKind(ins)) { studioLoopPaintTile(tile, ins); return; }
		var on = !!(ins && !ins.bypassed);
		var label = studioPedalLampLabel(on);
		tile.toggleClass('studio_rack_off', !on);
		if (tile.attr('data-tuner') === 'yes') {
			// Jtune's lamp is the tuner's light (grey off, amber listening, green in tune)
			if (typeof studioTunerPaintLamp === 'function') { studioTunerPaintLamp(tile); }
		}
		else {
			tile.find('.studio_pedal_led').attr({
				'aria-pressed': on ? 'true' : 'false',
				title: label,
				hint: label
			});
		}
		tile.find('.studio_pedal_foot').attr('aria-pressed', on ? 'true' : 'false');
	});
	// the tuner listens only while its insert is on, wherever the board puts it
	if (typeof studioTunerSync === 'function') { studioTunerSync(); }
}

// The lamp is the footswitch: absent means switch it on in this track's rack,
// present means bypass it in place exactly as the rack row does.
function studioTogglePedal(ch, name, chain) {
	chain = (chain === 'out') ? 'out' : ((chain === 'in') ? 'in' : studioRackChain(ch));
	var ins = studioPedalInsert(ch, name, chain);
	// An absent effect joins the chain the board is showing, not always In.
	if (!ins) { studioSetInsert(ch, name, true, chain); }
	else { studioSetInsertBypass(ch, ins.name, !ins.bypassed, chain); }
	studioUpdatePedalLamps();
	studioSaver();
}

function studioInsertControl(ch, name, control, value, chain) {
	chain = (chain === 'out') ? 'out' : ((chain === 'in') ? 'in' : studioRackChain(ch));
	// A controller sends the knob to the peer; the target's own studioInsertControl
	// posts the live engine param and saves the song there, so the change is heard
	// as the hand moves, exactly as it is on the machine that owns the board.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && typeof studioRemotePedalSet === 'function') {
		studioRemotePedalSet(ch, name, control, value, chain);
		return;
	}
	var ins = studioRackFind(ch, name, chain);
	if (!ins) { return; }
	ins.set(control, value);
	// The Loop's badge names its Bars setting, so a control move repaints the loop
	// tiles (a Level move is harmless).
	if (studioLoopKind(ins)) { studioLoopRepaint(); }
	// A synced time or rate is resolved from the BPM before the engine hears it,
	// and the sync string itself never travels. A manual move of the same control
	// goes through the same resolver, which falls back to the knob when sync is
	// off. An output insert is browser-only, so it never reaches the engine.
	var kind = studioEffectKind(name);
	if (control === 'sync' || studioTempoControls[kind] === control) {
		if (typeof studioTempoSyncApply === 'function') { studioTempoSyncApply(ins, ch, chain !== 'out'); }
	}
	else if (chain !== 'out') {
		// An In insert is a take's or a listen's chain. The transport renders the
		// Out chain, so an In knob is not addressable while the transport plays.
		if (typeof studioEngineIsPath === 'function' && studioEngineIsPath()) { studioEngineInsertParam(ch, name, control, value); }
	}
	// An Out insert is rendered on the transport's clip strips, so a knob there
	// moves the live strip while the song plays, with no plan update.
	else if (typeof studioEngineParamSession === 'function' && studioEngineParamSession() === 'transport') {
		studioEngineInsertParam(ch, name, control, value);
	}
	studioSaver();
}

// ---- the palette -----------------------------------------------------------

function studioPaletteChannel() {
	// A controller's board is the peer's selected track; the local selection was
	// put aside on entry, so every board action follows the peer, not a stale
	// mirror click. The window before the first state poll falls back to local.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && studioRemoteBoard && studioRemoteBoard.track) {
		return studioRemoteBoard.track;
	}
	var ch = parseInt(studioSelectedChannel, 10);
	return (ch > 0) ? ch : 1;
}

function studioPaletteLabel() {
	var el = studioDom('#studio_palette_channel');
	if (!el.length) { return; }
	var ch = studioPaletteChannel();
	var chain = studioRackChain(ch);
	// The label names the chain too, because Add follows it; in Video mode it
	// names the program instead, since the video rack is not per track.
	var place = (studioBoardMode === 'video')
		? studioLayoutText('Video')
		: studioLayoutText(chain === 'out' ? 'Out' : 'In');
	el.text(studioLayoutText('Track') + ' ' + ch + ' · ' + place);
}

// Show the board's Audio or Video face. The video rack is one node: it lives in
// #studio_video_fx_home (the Video panel) and moves into #studio_video_fx_slot
// for Video mode, never duplicated, so its ids stay unique.
function studioBoardModeApply(mode) {
	mode = (mode === 'video') ? 'video' : 'audio';
	studioBoardMode = mode;
	var video = (mode === 'video');
	var board = studioDom('#pedalboard');
	if (board.length) { board.attr('data-board-mode', mode); }

	studioDom('#studio_pedalboard_chain [data-board-mode]').each(function () {
		$(this).attr('aria-pressed', ($(this).attr('data-board-mode') === mode) ? 'true' : 'false');
	});

	// The audio face: the track rack, the In/Out switch, the saved boards and
	// the palette's Add controls. Video mode replaces them with the video rack.
	var audioOnly = studioDom('#studio_pedalboard_rack, #studio_pedalboard_chain .studio_board_presets, #studio_pedalboard_chain .studio_chain_toggle, #studio_palette_effect, #studio_palette_add');
	if (video) { audioOnly.hide(); } else { audioOnly.show(); }

	var slot = studioDom('#studio_video_fx_slot');
	if (slot.length) { slot.toggle(video).attr('aria-hidden', video ? 'false' : 'true'); }

	var fx = studioDom('#studio_video_fx');
	var target = video ? slot : studioDom('#studio_video_fx_home');
	if (fx.length && target.length && fx.parent()[0] !== target[0]) { fx.appendTo(target); }
	if (video && typeof studioVideoFxFollow === 'function') { studioVideoFxFollow(); }
	if (video && typeof studioVideoFxBuild === 'function') { studioVideoFxBuild(); }
	studioPaletteLabel();
}

function studioPaletteAdd() {
	var name = studioDom('#studio_palette_effect').val();
	if (!name) { return; }
	var ch = studioPaletteChannel();
	var chain = studioRackChain(ch);
	if (studioRackFind(ch, name, chain)) {
		// Already in the chain: open the sheet on it rather than adding a second copy.
		studioPedalboardOpen(true);
		studioRackRender(ch);
		studioPaletteLabel();
		return;
	}
	studioSetInsert(ch, name, true, chain);
	studioSaver();
	studioPaletteLabel();
}

$(document).on('click', '#studio_palette_add', function () { studioPaletteAdd(); });

$(document).on('click', '#studio_pedalboard_chain [data-board-mode]', function () {
	studioBoardModeApply($(this).attr('data-board-mode'));
});

// The pedalboard follows the selected strip or track panel. The selection handler
// itself is in 03_editing.js; this runs after it in bundle order, so the sheet
// draws the chain of the track that was just chosen. A listening tuner moves its
// tap to the newly selected chain.
$(document).on('click', '.channel, .studio_track_panel', function () {
	studioRackRender(studioPaletteChannel());
	studioPaletteLabel();
	studioUpdatePedalLamps();
	if (typeof studioTunerFollow === 'function') { studioTunerFollow(); }
});

// ---- rack actions ----------------------------------------------------------

// The In/Out switch at the top of a rack: choose the chain the rack shows, so
// every action below (and the palette's Add) works on that chain.
$(document).on('click', '.studio_chain_choice', function () {
	var holder = studioDom('#studio_pedalboard_rack');
	var ch = holder.attr('channel');
	if (!ch) { return; }
	studioSetChannelChain(ch, $(this).attr('chain'));
	studioRackRender(ch);
	studioPaletteLabel();
	studioUpdatePedalLamps();
	studioSaver();
});

$(document).on('click', '.studio_rack_bypass', function () {
	var t = studioTileTarget(this);
	if (!t || !t.ins) { return; }
	studioSetInsertBypass(t.ch, t.name, !t.ins.bypassed, t.chain);
});

// The lamp toggles the same state as the footswitch: a rack row's lamp is its
// bypass, and a shelf or palette tile's lamp is its insert on the selected
// track (adding it first when the track does not have it yet).
$(document).on('click', '.studio_rack_led, #pedalboard .studio_pedal_led, #pedalboard .studio_pedal_foot', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var target = $(this);
	if (target.closest('.studio_rack_tile').length) {
		var t = studioTileTarget(target);
		if (!t || !t.ins) { return; }
		// The Loop's foot is its transport, not its bypass. A remote board's
		// adapter has no buffer on this machine, so it keeps the bypass path.
		if (target.hasClass('studio_pedal_foot') && studioLoopKind(t.ins) && !t.ins.remote) {
			studioLoopFootswitch(t.ch, t.name, t.chain);
			return;
		}
		studioSetInsertBypass(t.ch, t.name, !t.ins.bypassed, t.chain);
		return;
	}
	var tile = target.closest('.pedal');
	if (!tile.length) { return; }
	var name = tile.attr('data-effect') || String(tile.attr('id') || '').replace(/^pedal_/, '');
	if (!name) { return; }
	studioTogglePedal(tile.attr('channel') || studioPaletteChannel(), name, tile.attr('chain'));
});

// The stomp is a real button now, so Enter and Space reach it natively; the
// lamp beside it is still a role=button span with its own key handling.


// ---- the pedal menu --------------------------------------------------------
//
// The tile's face has no buttons, and a touch pad has no hover. A right-click
// with a mouse - or a press and hold on a touch screen - opens one readable
// menu: Move left, Move right, the footswitch's On/Off and Remove. It acts on
// the tile's own chain, like every other board action, and never on the chain
// the board happens to show.
var studioPedalMenuTarget = null;

function studioPedalMenuRow(menu, command, label) {
	$('<button type="button" class="studio_menu_row"></button>')
		.attr('data-command', command)
		.text(label)
		.appendTo(menu);
}

function studioPedalMenu(t, px, py) {
	studioDom('.studio_menu').remove();
	studioPedalMenuTarget = { ch: t.ch, name: t.name, chain: t.chain };
	var spec = (typeof studioEffectSpec === 'function') ? studioEffectSpec(t.name) : null;
	var title = (spec && spec['label']) ? spec['label'] : t.name;
	var menu = $('<div class="studio_menu studio_pedal_menu"></div>');
	$('<div class="studio_menu_head"></div>').text(studioLayoutText(title)).appendTo(menu);
	studioPedalMenuRow(menu, 'earlier', studioLayoutText('Move left'));
	studioPedalMenuRow(menu, 'later', studioLayoutText('Move right'));
	studioPedalMenuRow(menu, 'bypass', studioLayoutText(t.ins.bypassed ? 'Turn on' : 'Turn off'));
	if (studioLoopKind(t.ins) && !t.ins.remote) {
		studioPedalMenuRow(menu, 'loop-dub', studioLayoutText('Overdub the loop'));
		studioPedalMenuRow(menu, 'loop-clear', studioLayoutText('Clear the loop'));
	}
	studioPedalMenuRow(menu, 'remove', studioLayoutText('Remove'));
	$('body').append(menu);
	var margin = 6;
	var left = Math.min(px, $(window).width() - menu.outerWidth() - margin);
	var top = Math.min(py, $(window).height() - menu.outerHeight() - margin);
	menu.css({ left: Math.max(margin, left), top: Math.max(margin, top) });
}

// A controller's board gets the same menu: the remote vocabulary has pedal
// move, bypass and remove, so the verbs a tile offers never depend on which
// machine the sheet drives.
$(document).on('contextmenu', '#studio_pedalboard_rack .studio_rack_tile', function (e) {
	e.preventDefault();
	var t = studioTileTarget(this);
	if (!t || !t.ins) { return; }
	studioPedalMenu(t, e.clientX, e.clientY);
});

$(document).on('click', '.studio_pedal_menu .studio_menu_row', function (e) {
	e.preventDefault();
	var row = $(this);
	var t = studioPedalMenuTarget;
	var command = row.attr('data-command');
	studioDom('.studio_menu').remove();
	studioPedalMenuTarget = null;
	if (!t) { return; }
	var ins = studioRackFind(t.ch, t.name, t.chain);
	if (!ins) { return; }
	if (command === 'remove') {
		studioSetInsert(t.ch, t.name, false, t.chain);
		studioSaver();
	}
	else if (command === 'bypass') {
		studioSetInsertBypass(t.ch, t.name, !ins.bypassed, t.chain);
	}
	else if (command === 'earlier') {
		studioRackMove(t.ch, t.name, -1, t.chain);
	}
	else if (command === 'later') {
		studioRackMove(t.ch, t.name, 1, t.chain);
	}
	else if (command === 'loop-dub' && typeof ins.loopDub === 'function') {
		ins.loopDub();
		studioUpdatePedalLamps();
		studioSaver();
	}
	else if (command === 'loop-clear' && typeof ins.loopClear === 'function') {
		ins.loopClear();
		studioUpdatePedalLamps();
		studioSaver();
	}
});

$(document).on('input change', '.studio_insert_control', function () {
	var input = $(this);
	var row = input.closest('.studio_rack_tile');
	studioInsertControl(row.attr('channel'), row.attr('insert'), input.attr('control'), input.val(), row.attr('chain'));
});

// A dropdown or a typed field on a tile edits that insert live; outside the
// rack (the hidden library tiles) it is still the global macro over every
// insert of the kind. The shelf's reverb model dropdown is one such macro.
$(document).on('change', '.studio_pedal_model, .studio_pedal_text', function () {
	var input = $(this);
	var tile = input.closest('.studio_rack_tile');
	if (tile.length) {
		studioInsertControl(tile.attr('channel'), tile.attr('insert'), input.attr('control'), input.val(), tile.attr('chain'));
		return;
	}
	studioApplyPedals();
	studioRackRenderAll();
	studioSaver();
});

// ---- saved pedalboards -----------------------------------------------------
//
// A saved board is a named copy of the chain the sheet is showing: the inserts
// in order, each with the state of its stomp and its knob values. The page
// publishes the list as an app setting, so a board saved on one track can be
// recalled on another track or in another song. The list is kept newest-used
// first, both when it is read and after every save or load, so the dropdown's
// indices are stable and its order means what it says.

function studioBoardLibrary() {
	var library = window.jawnos_studio_pedalboards;
	if (!library || typeof library.length !== 'number') {
		library = [];
		window.jawnos_studio_pedalboards = library;
	}
	return library;
}

// Keep the array most-recently-used first. The sort is part of the data, not a
// view, so a save and a load write the same order the dropdown draws.
function studioBoardSort(library) {
	library.sort(function (a, b) {
		return (Number(b && b.used) || 0) - (Number(a && a.used) || 0);
	});
	return library;
}

function studioBoardPersist() {
	studioSaveSettings([{ setting: 'pedalboards', value: JSON.stringify(studioBoardLibrary()) }]);
}

// The badge's class is the only thing that makes a board read-only. A
// controller is not read-only any more: it edits the peer's chain through
// `pedal` commands, and its own saved-board list still saves and loads.
function studioBoardReadOnly() {
	return studioDom('#pedalboard').hasClass('studio_board_readonly');
}

// The inserts of one chain, in signal order, as the plain records a preset
// keeps. The values are copied so a later knob move cannot rewrite a board that
// was already saved.
function studioBoardCapture(ch, chain) {
	// On a controller the sheet shows the peer's chain, so a save keeps what is
	// on screen, not this machine's silenced copy of the song. Before the first
	// poll there is no peer chain to read, so the capture is empty rather than
	// this machine's hidden song.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget) {
		if (!studioRemoteBoard || String(studioRemoteBoard.track) !== String(ch)) { return []; }
		var shown = (chain === 'out') ? studioRemoteBoard.out : studioRemoteBoard.in;
		return (shown || []).map(function (entry) {
			return { name: entry.name, bypass: !!entry.bypassed, values: $.extend({}, entry.values || {}) };
		});
	}
	var c = studioAudio.channels[ch];
	if (!c) { return []; }
	var list = (chain === 'out') ? c.outInserts : c.inserts;
	var out = [];
	list.forEach(function (ins) {
		var values = $.extend({}, ins.values || {});
		out.push({ name: ins.name, bypass: !!ins.bypassed, values: values });
	});
	return out;
}

// A board compares by name, stomp and values, whatever order the value keys were
// written in, so the dropdown can tell that the chain on the sheet is a saved
// board. Values are compared as strings: a knob is a number either way.
function studioBoardSignature(records) {
	return JSON.stringify((records || []).map(function (item) {
		var values = {};
		var source = (item && item.values) || {};
		Object.keys(source).sort().forEach(function (key) { values[key] = String(source[key]); });
		return { name: String((item && item.name) || ''), bypass: (item && item.bypass) ? 1 : 0, values: values };
	}));
}

// Rebuild the dropdown from the library: the blank prompt first, then the saved
// boards in recent-use order. A selection that still exists is kept. When the
// chain on the sheet matches a saved board, that board is named in the dropdown
// instead of the blank prompt, so a saved board reads as saved.
function studioBoardPresetsRefresh() {
	var select = studioDom('#studio_board_presets');
	if (!select.length) { return; }
	var chosen = select.val();
	var library = studioBoardLibrary();
	var ch = studioPaletteChannel();
	var current = studioBoardSignature(studioBoardCapture(ch, studioRackChain(ch)));
	var match = '';
	select.empty();
	select.append($('<option></option>').attr('value', '').text(studioLayoutText('Saved pedalboards')));
	library.forEach(function (item, index) {
		if (!item || !item.name || item.deleted) { return; }
		var value = String(index);
		select.append($('<option></option>').attr('value', value).text(item.name));
		if (!match && studioBoardSignature(item.chain || []) === current) { match = value; }
	});
	var keep = (chosen !== null && chosen !== undefined && select.find('option[value="' + chosen + '"]').length) ? String(chosen) : '';
	if (keep !== '' && studioBoardSignature((library[keep] && library[keep].chain) || []) !== current) { keep = ''; }
	if (keep === '' && match !== '') { keep = match; }
	if (keep !== '') { select.val(keep); }
}

// A saved board's name is only true while the sheet still matches it. After an
// edit, drop the selection back to the prompt until it matches again.
function studioBoardPresetsMark() {
	var select = studioDom('#studio_board_presets');
	if (!select.length) { return; }
	var chosen = String(select.val() || '');
	if (chosen === '') { return; }
	var preset = studioBoardLibrary()[chosen];
	var ch = studioPaletteChannel();
	var current = studioBoardSignature(studioBoardCapture(ch, studioRackChain(ch)));
	if (!preset || preset.deleted || studioBoardSignature(preset.chain || []) !== current) {
		select.val('');
	}
}

$(document).on('change', '#pedalboard .knob_control, #pedalboard .studio_pedal_model, #pedalboard .studio_pedal_text', function () {
	setTimeout(studioBoardPresetsMark, 0);
});
$(document).on('click', '#pedalboard .studio_pedal_foot, #pedalboard .studio_pedal_led, #studio_palette_add, .studio_chain_choice', function () {
	setTimeout(studioBoardPresetsMark, 0);
});

// Save the chain the sheet shows under the typed name. The same name replaces
// the old board rather than making a second one, and the save becomes the most
// recently used entry.
function studioBoardSave() {
	if (studioBoardReadOnly()) { return false; }
	var name = String(studioDom('#studio_board_save_name').val() || '').trim();
	if (!name) { return false; }
	var ch = studioPaletteChannel();
	var chain = studioRackChain(ch);
	var library = studioBoardLibrary();
	var preset = null;
	library.forEach(function (item) {
		if (!preset && item && String(item.name) === name) { preset = item; }
	});
	if (!preset) {
		preset = { name: name, chain: [], used: 0 };
		library.push(preset);
	}
	preset.chain = studioBoardCapture(ch, chain);
	preset.used = Date.now();
	delete preset.deleted;
	studioBoardSort(library);
	studioBoardPersist();
	studioBoardPresetsRefresh();
	studioDom('#studio_board_presets').val(String(library.indexOf(preset)));
	studioDom('#studio_board_save_name').val('');
	return true;
}

// Replace the shown chain with a saved board. On a controller the chain is the
// peer's, so the saved records travel as one `replace` command and the peer
// rebuilds its own chain; locally the same operation runs in this window.
function studioBoardLoad(index) {
	if (studioBoardReadOnly()) { return false; }
	var library = studioBoardLibrary();
	var preset = library[index];
	if (!preset || preset.deleted || !preset.chain) { return false; }
	var ch = studioPaletteChannel();
	var chain = studioRackChain(ch);
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget) {
		studioRemotePedalReplace(ch, chain, preset.chain);
	}
	else if (!studioBoardApplyRecords(ch, chain, preset.chain)) {
		return false;
	}
	preset.used = Date.now();
	studioBoardSort(library);
	studioBoardPersist();
	studioBoardPresetsRefresh();
	studioDom('#studio_board_presets').val(String(library.indexOf(preset)));
	return true;
}

// ---- deleting a saved board -------------------------------------------------
//
// A delete is a tombstone, not the absence of a row: the name stays in the
// house library with its own `deleted` stamp, so a machine that still holds the
// old copy cannot merge it back. Saving the same name again is a newer `used`
// stamp and revives it. The button asks twice, a press apart.
var studioBoardDeleteArmed = null;

function studioBoardDeleteReset() {
	if (studioBoardDeleteArmed) { clearTimeout(studioBoardDeleteArmed); studioBoardDeleteArmed = null; }
	studioDom('#studio_board_delete').removeClass('studio_board_delete_armed').text(studioLayoutText('Delete board'));
}

function studioBoardDelete() {
	if (studioBoardReadOnly()) { studioBoardDeleteReset(); return false; }
	var select = studioDom('#studio_board_presets');
	var name = String(select.find('option:selected').text() || '');
	if (!name || !String(select.val() || '').length) { studioBoardDeleteReset(); return false; }
	var library = studioBoardLibrary();
	var preset = null;
	library.forEach(function (item) {
		if (!preset && item && !item.deleted && String(item.name) === name) { preset = item; }
	});
	if (!preset) { studioBoardDeleteReset(); return false; }
	if (!studioBoardDeleteArmed) {
		studioBoardDeleteArmed = setTimeout(studioBoardDeleteReset, 3000);
		studioDom('#studio_board_delete').addClass('studio_board_delete_armed').text(studioLayoutText('Delete board?'));
		return true;
	}
	studioBoardDeleteReset();
	preset.deleted = Date.now();
	preset.used = Math.max(Number(preset.used) || 0, preset.deleted);
	studioBoardSort(library);
	studioBoardPersist();
	studioBoardPresetsRefresh();
	select.val('');
	return true;
}

$(document).on('click', '#studio_board_save', function (e) {
	e.preventDefault();
	studioBoardSave();
});

$(document).on('click', '#studio_board_delete', function (e) {
	e.preventDefault();
	studioBoardDelete();
});

$(document).on('change', '#studio_board_presets', function () {
	var index = parseInt($(this).val(), 10);
	studioBoardDeleteReset();
	if (!(index >= 0)) { return; }
	studioBoardLoad(index);
});

// The board's bar is drawn when the sheet opens, and the list is kept apart from
// the tiles, so refresh it after any press that may have opened the board.
$(document).on('click', '.studio_track_fx', function () {
	setTimeout(studioBoardPresetsRefresh, 0);
});

$(function () { studioBoardPresetsRefresh(); });

// ---- pedal size ------------------------------------------------------------
//
// The board's tiles are one CSS size, driven by a custom property the markup
// emits from the saved `pedal_zoom` setting. The two buttons beside Close nudge
// it a step at a time; the value is clamped to the range the stylesheet was laid
// out for and persisted so the board opens at the size it was left at.
var studioBoardZoomMin = 0.75;
var studioBoardZoomMax = 1.6;
var studioBoardZoomStep = 0.15;

function studioBoardZoomValue() {
	var board = studioDom('#pedalboard');
	if (!board.length) { return 1; }
	var z = parseFloat(board.attr('data-zoom'));
	if (!isFinite(z) && board[0] && window.getComputedStyle) {
		z = parseFloat(window.getComputedStyle(board[0]).getPropertyValue('--studio-pedal-zoom'));
	}
	if (!isFinite(z)) { z = 1; }
	return Math.max(studioBoardZoomMin, Math.min(studioBoardZoomMax, z));
}

// One place writes the size: the attribute the stylesheet can read back, the
// custom property it multiplies by, and the two buttons' enabled state. Returns
// the value it settled on, rounded so a decimal never drifts in the setting.
function studioBoardZoomApply(z) {
	var board = studioDom('#pedalboard');
	z = parseFloat(z);
	if (!isFinite(z)) { z = 1; }
	z = Math.max(studioBoardZoomMin, Math.min(studioBoardZoomMax, z));
	z = Math.round(z * 100) / 100;
	if (!board.length) { return z; }
	board.attr('data-zoom', z);
	if (board[0] && board[0].style && board[0].style.setProperty) {
		board[0].style.setProperty('--studio-pedal-zoom', String(z));
	}
	studioDom('#studio_pedalboard_zoom_out').prop('disabled', z <= studioBoardZoomMin);
	studioDom('#studio_pedalboard_zoom_in').prop('disabled', z >= studioBoardZoomMax);
	return z;
}

function studioBoardZoom(delta) {
	if (!studioDom('#pedalboard').length) { return studioBoardZoomValue(); }
	var z = studioBoardZoomApply(studioBoardZoomValue() + (Number(delta) || 0) * studioBoardZoomStep);
	studioSaveSettings([{ setting: 'pedal_zoom', value: String(z) }]);
	return z;
}

$(document).on('click', '#studio_pedalboard_zoom_out', function (e) {
	e.preventDefault();
	studioBoardZoom(-1);
});

$(document).on('click', '#studio_pedalboard_zoom_in', function (e) {
	e.preventDefault();
	studioBoardZoom(1);
});

// The markup already carries the saved value, so the first paint only settles
// the buttons and the attribute; nothing is written back on open.
$(function () {
	if (!studioDom('#pedalboard').length) { return; }
	studioBoardZoomApply(studioBoardZoomValue());
});

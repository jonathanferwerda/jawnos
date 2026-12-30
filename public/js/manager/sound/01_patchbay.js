// ---- the house patchbay -----------------------------------------------------
// The plan is one document for the whole house (docs/studio-audio-roadmap.md
// §8). The page edits it in memory and saves it whole; the engine on the
// machine that holds the interface compiles it. A node this machine cannot
// bind (a peer, a zone) stays in the plan and simply contributes nothing here.
//
// The engine's reading is one machine's truth (`soundAudio`, the same one the
// taskbar reads); the plan in the editor is a draft, so each Sound window keeps
// its own copy on its window slot and Save writes that copy to the shared
// record. Every lookup and clock is scoped to the window.

var soundAudio = null;

// The fraction each graph meter is showing, so silence lets a bar fall
// instead of snapping between polls. This one is kept on the window slot.

// The master rack is the house's fixed five-slot output chain. A person arms
// the slots here; Stage's mode map then moves their knobs on a running patch.
var soundMasterNames = ['master_comp', 'master_eq', 'master_reverb', 'master_maximizer', 'master_limiter'];
var soundMasterNeutral = {
	master_comp: { mix: 0 },
	master_eq: { b32: 0, b64: 0, b125: 0, b250: 0, b500: 0, b1k: 0, b2k: 0, b4k: 0, b8k: 0, b16k: 0 },
	master_reverb: { mix: 0 },
	master_maximizer: { ceiling: 0, loudness: 0 },
	master_limiter: { ceiling: 0, release: 100 }
};

// The draft this window is editing.
function soundPatchPlan(win) {
	var st = soundWindowFor(win);
	return st ? st.plan : soundNewPlan();
}

function soundMasterSlot(name) {
	var controls = soundMasterNeutral[name] || {};
	return { name: name, bypass: 0, controls: $.extend({}, controls) };
}

function soundPatchNodeIds(win) {
	var plan = soundPatchPlan(win);
	var ids = [];
	$.each(['sources', 'buses', 'sinks'], function(i, kind) {
		$.each(plan[kind] || [], function(j, node) {
			if (node && node.id && $.inArray(node.id, ids) < 0) { ids.push(node.id); }
		});
	});
	return ids;
}

function soundPatchNote(text, win) { soundPick(win, '#sound_patch_note').text(text || ''); }
// The picker's choices come from the manager as `devices` (each ALSA card,
// then the PipeWire profiles that card offers, then plain PipeWire and null)
// and `engine_device` (the saved choice). The running engine's backend/device
// is `engine`; a difference means the engine still has the old device and
// Apply will restart it. A PipeWire profile is part of the saved choice, so
// its id carries the card and the profile after the pair: `backend|device|card|profile`.
function soundPatchDeviceValue(choice) {
	var value = (choice && choice.backend ? choice.backend : '') + '|'
		+ (choice && choice.device ? choice.device : '');
	if (choice && choice.backend === 'pipewire' && choice.card && choice.profile) {
		value += '|' + choice.card + '|' + choice.profile;
	}
	return value;
}

function soundPatchDeviceRender(win) {
	var select = soundPick(win, '#sound_engine_device');
	if (!select.length) { return; }
	var devices = (soundAudio && soundAudio.devices) || [];
	var saved = (soundAudio && soundAudio.engine_device) || {};
	var running = (soundAudio && soundAudio.engine) || {};
	select.empty();
	var active = '';
	$.each(devices, function(i, device) {
		var value = device.id || (device.backend + '|' + device.device);
		select.append($('<option></option>').attr('value', value)
			.text(device.name || device.id || device.device));
		if (device.active) { active = value; }
	});
	var chosen = saved.backend ? soundPatchDeviceValue(saved)
		: (running.backend ? soundPatchDeviceValue(running) : '');
	if (chosen) {
		select.val(chosen);
		// A saved profile this machine no longer offers (a card that went away)
		// still reads back rather than silently becoming the first choice.
		if (select.val() !== chosen) {
			select.append($('<option></option>').attr('value', chosen)
				.text(saved.profile ? ('PipeWire \u2014 ' + saved.profile) : chosen));
			select.val(chosen);
		}
	}
	var note = '';
	if (running.backend && saved.backend
		&& (running.backend !== saved.backend || running.device !== saved.device)) {
		note = jawnosT('The engine is on') + ' ' + (running.device || running.backend)
			+ '; ' + jawnosT('apply to switch');
	}
	else if (saved.backend === 'pipewire' && saved.profile && active && active !== chosen) {
		note = jawnosT('The card is on another profile') + '; ' + jawnosT('apply to switch');
	}
	soundPick(win, '#sound_engine_device_note').text(note);
}

function soundPatchDeviceApply(win) {
	var w = soundResolveWindow(win);
	var parts = (soundPick(w, '#sound_engine_device').val() || '').split('|');
	if (parts.length < 2 || !parts[0] || !parts[1]) { return; }
	var data = { backend: parts[0], device: parts[1] };
	if (parts.length >= 4 && parts[2] && parts[3]) {
		data.card = parts[2];
		data.profile = parts[3];
	}
	$.ajax({
		url: '/manager/sound/device',
		type: 'POST',
		data: data,
		success: function(result) {
			result = result || {};
			if (!result.ok) {
				soundPatchNote(result.error || jawnosT('The engine device could not be saved'), w);
				return;
			}
			soundPatchNote(jawnosT('Device saved; the engine is restarting'), w);
			setTimeout(function() { soundPatchLoad(w); }, 1500);
		},
		error: function() { soundPatchNote(jawnosT('The engine device could not be saved'), w); }
	});
}


// The uplink is one house-wide address, empty for off. The engine's own status
// says whether an uplink is configured (`uplink.state`) and how the patch treats
// a peer (`peer`: off, pending or capturing); the saved address is what the
// field shows, so a value that has not reached the engine reads back too.
function soundPatchUplinkRender(win) {
	var field = soundPick(win, '#sound_uplink');
	if (!field.length) { return; }
	if (!field.is(':focus')) {
		field.val((soundAudio && soundAudio.uplink) || '');
	}
	var engine = (soundAudio && soundAudio.engine) || {};
	var uplink = engine.uplink || {};
	var state;
	if (!soundAudio || !soundAudio.uplink) {
		state = jawnosT('off');
	}
	else if (!soundAudio.engine_available) {
		state = jawnosT('The engine is not running on this machine');
	}
	else {
		state = uplink.state || jawnosT('waiting');
	}
	if (engine.peer) {
		state += ' \u00b7 ' + jawnosT('peer') + ' ' + engine.peer;
	}
	soundPick(win, '#sound_uplink_state').text(state);
}

function soundPatchUplinkSave(win) {
	var w = soundResolveWindow(win);
	var value = (soundPick(w, '#sound_uplink').val() || '').replace(/^\s+|\s+$/g, '');
	$.ajax({
		url: '/manager/sound/plan',
		type: 'POST',
		data: { uplink: value },
		success: function(result) {
			result = result || {};
			if (!result.ok) {
				soundPatchNote(result.error || jawnosT('The uplink could not be saved'), w);
				return;
			}
			var applied = result.applied;
			if (applied && applied.ok && !applied.skipped) {
				soundPatchNote(jawnosT('Uplink saved; the engine is restarting'), w);
				setTimeout(function() { soundPatchLoad(w); }, 1500);
			}
			else {
				soundPatchNote(jawnosT('Uplink saved'), w);
				soundPatchLoad(w);
			}
		},
		error: function() { soundPatchNote(jawnosT('The uplink could not be saved'), w); }
	});
}

$(document).on('click', '#sound_uplink_save', function() { soundPatchUplinkSave(soundWind(this)); });

function soundPatchSelect(ids, value) {
	var select = $('<select></select>');
	$.each(ids, function(i, id) { select.append($('<option></option>').attr('value', id).text(id)); });
	if (value) { select.val(value); }
	return select;
}

// A live fader trims the running patch without re-arming it. The slider's
// `input` updates the local route at once, then this debounces one POST per
// route+name (120 ms) so a drag is a handful of engine commands, not one per
// pixel. A muted route never posts, and a failure shows at most one note. The
// timers live on the window slot so two windows cannot cancel each other.
function soundPatchFader(routeIndex, name, value, win) {
	var w = soundResolveWindow(win);
	var st = soundWindowFor(w);
	if (!soundAudio || !soundAudio.manage || !soundAudio.engine_available) { return; }
	if (!st) { return; }
	var key = routeIndex + ':' + name;
	if (st.faderTimers[key]) { clearTimeout(st.faderTimers[key]); }
	st.faderTimers[key] = setTimeout(function() {
		$.ajax({
			url: '/manager/sound/param',
			type: 'POST',
			data: { route: routeIndex, name: name, value: value },
			success: function(result) {
				result = result || {};
				if (result.ok) { st.faderErrorShown = false; }
				else if (!st.faderErrorShown) {
					st.faderErrorShown = true;
					soundPatchNote(result.error || jawnosT('The fader could not be set'), w);
				}
			},
			error: function() {
				if (!st.faderErrorShown) {
					st.faderErrorShown = true;
					soundPatchNote(jawnosT('The fader could not be set'), w);
				}
			}
		});
	}, 120);
}

function soundPatchNodeRow(kind, node, index, latency, win) {
	var w = soundResolveWindow(win);
	var plan = soundPatchPlan(w);
	var row = $('<div class="sound_patch_node"></div>');
	row.append($('<span class="sound_patch_node_id"></span>').text(node.label || node.id || ''));
	var facts = (node.kind || '') + (node.channel ? ' ch' + node.channel : '');
	if (node.machine) { facts += ' @ ' + node.machine; }
	if (latency) { facts += ' \u00b7 ' + latency + ' ms'; }
	row.append($('<span class="sound_patch_node_kind"></span>').text(facts));
	// A peer's declared latency is a plan fact, not a live trim: it is held in
	// the node and the next Save plan patches the engine, which reads it then.
	if (kind == 'sources' && (node.kind || '') == 'peer') {
		var peer_latency = $('<input type="number" class="sound_peer_latency" min="0" max="2000" step="1">')
			.val(node.latency_ms == null ? 0 : node.latency_ms)
			.attr('aria-label', jawnosT('Peer latency in milliseconds'))
			.attr('hint', jawnosT('How late this peer\'s audio arrives, in milliseconds: 0 to 2000, and the engine places it that much earlier'));
		peer_latency.on('change', function() {
			var raw = $.trim(peer_latency.val());
			var value = Number(raw);
			if (!/^(?:\d+(?:\.\d*)?|\.\d+)$/.test(raw) || value < 0 || value > 2000) {
				peer_latency.val(node.latency_ms == null ? 0 : node.latency_ms);
				soundPatchNote(jawnosT('A peer\'s latency is a number of milliseconds from 0 to 2000'), w);
				return;
			}
			node.latency_ms = value;
			soundPatchNote(jawnosT('Held in the plan; it applies when the plan is saved and the engine patches the peer source'), w);
		});
		var field = $('<label class="sound_patch_node_latency"></label>');
		field.append($('<span></span>').text(jawnosT('Peer latency')));
		field.append(peer_latency);
		field.append($('<span class="sound_patch_node_unit"></span>').text('ms'));
		row.append(field);
		// The read buffer is the other half of the same fact: how much slack the
		// master's read path holds for this peer. A deck on Wi-Fi needs more than
		// a local interface; the engine never reads with less than one window.
		var peer_buffer = $('<input type="number" class="sound_peer_buffer" min="85" max="2000" step="1">')
			.val(node.buffer_ms == null ? 85 : node.buffer_ms)
			.attr('aria-label', jawnosT('Peer buffer in milliseconds'))
			.attr('hint', jawnosT('How long the master holds this peer\'s audio before reading it, 85 to 2000 milliseconds; raise it when the path delivers late'));
		peer_buffer.on('change', function() {
			var raw = $.trim(peer_buffer.val());
			var value = Number(raw);
			if (!/^(?:\d+(?:\.\d*)?|\.\d+)$/.test(raw) || value < 85 || value > 2000) {
				peer_buffer.val(node.buffer_ms == null ? 85 : node.buffer_ms);
				soundPatchNote(jawnosT('A peer\'s buffer is a number of milliseconds from 85 to 2000'), w);
				return;
			}
			node.buffer_ms = value;
			soundPatchNote(jawnosT('Held in the plan; it applies when the plan is saved and the engine patches the peer source'), w);
		});
		var buffer_field = $('<label class="sound_patch_node_buffer"></label>');
		buffer_field.append($('<span></span>').text(jawnosT('Peer buffer')));
		buffer_field.append(peer_buffer);
		buffer_field.append($('<span class="sound_patch_node_unit"></span>').text('ms'));
		row.append(buffer_field);
	}
	var remove = $('<button type="button"></button>').text(jawnosT('Remove'));
	remove.on('click', function() {
		plan[kind].splice(index, 1);
		plan.routes = $.grep(plan.routes || [], function(route) {
			return route.from != node.id && route.to != node.id;
		});
		soundPatchRender(undefined, w);
	});
	row.append(remove);
	return row;
}

function soundPatchGroup(kind, title, latency, win) {
	var plan = soundPatchPlan(win);
	var box = $('<div class="sound_patch_group"></div>');
	box.append($('<h4></h4>').text(title));
	var list = plan[kind] || [];
	if (!list.length) { box.append($('<p class="sound_empty"></p>').text(jawnosT('none yet'))); }
	$.each(list, function(index, node) {
		box.append(soundPatchNodeRow(kind, node, index,
			kind == 'sinks' && latency ? latency[node.id] : 0, win));
	});
	return box;
}

function soundPatchMasterGroup(win) {
	var plan = soundPatchPlan(win);
	var box = $('<div class="sound_patch_group"></div>');
	box.append($('<h4></h4>').text(jawnosT('Master rack')));
	box.append($('<p class="sound_level_hint"></p>').text(jawnosT('The house\'s output chain. A Stage mode moves these knobs on a running patch; a slot that is off is not built.')));
	var rack = plan.master || [];
	$.each(soundMasterNames, function(i, name) {
		var slot = null;
		$.each(rack, function(j, entry) {
			if (entry && entry.name == name) { slot = entry; return false; }
		});
		var label = $('<label class="sound_patch_master_slot"></label>');
		var check = $('<input type="checkbox">').prop('checked', !!slot);
		check.on('change', function() {
			var next = $.grep(plan.master || [], function(entry) {
				return !(entry && entry.name == name);
			});
			if (this.checked) { next.push(soundMasterSlot(name)); }
			plan.master = next;
			soundPatchRender(undefined, win);
		});
		label.append(check).append(document.createTextNode(' ' + name));
		box.append(label);
	});
	return box;
}

function soundPatchRouteRow(route, index, ids, win) {
	var plan = soundPatchPlan(win);
	var row = $('<tr></tr>');
	var from = soundPatchSelect(ids, route.from);
	from.on('change', function() { route.from = $(this).val(); });
	var to = soundPatchSelect(ids, route.to);
	to.on('change', function() { route.to = $(this).val(); });
	var gain = $('<input type="range" min="0" max="1" step="0.01">').val(route.gain == null ? 1 : route.gain);
	gain.on('input', function() {
		route.gain = parseFloat(this.value);
		if (!route.mute) { soundPatchFader(index, 'gain', route.gain, win); }
	});
	var pan = $('<input type="range" min="-1" max="1" step="0.01">').val(route.pan == null ? 0 : route.pan);
	pan.on('input', function() {
		route.pan = parseFloat(this.value);
		if (!route.mute) { soundPatchFader(index, 'pan', route.pan, win); }
	});
	var mute = $('<input type="checkbox">').prop('checked', !!route.mute);
	mute.on('change', function() { route.mute = this.checked ? 1 : 0; });
	var remove = $('<button type="button"></button>').text(jawnosT('Remove'));
	remove.on('click', function() { plan.routes.splice(index, 1); soundPatchRender(undefined, win); });
	row.append($('<td></td>').append(from));
	row.append($('<td></td>').append(to));
	row.append($('<td></td>').append(gain));
	row.append($('<td></td>').append(pan));
	row.append($('<td></td>').append(mute));
	row.append($('<td></td>').append(remove));
	return row;
}

// The graph at the head of the matrix: the plan drawn as it sounds, sources
// into buses into sinks with every route named between them, and a level bar
// on each stage. The bars are the engine's own peaks (its status `levels`),
// driven by the poll below; with no engine running they rest at silence,
// which is the truthful picture of a plan nobody is hearing yet.
function soundPatchLevelBar(kind, index) {
	var bar = $('<span class="sound_patch_level" aria-hidden="true"></span>');
	bar.append($('<span class="sound_patch_level_fill"></span>')
		.attr('data-level-kind', kind)
		.attr('data-level-index', index));
	return bar;
}

function soundPatchGraphNode(kind, index, node) {
	var cell = $('<div class="sound_patch_graph_node"></div>');
	cell.append($('<span class="sound_patch_graph_node_name"></span>')
		.text(node.label || node.id || ''));
	if (node.kind) {
		cell.append($('<span class="sound_patch_graph_node_facts"></span>').text(node.kind));
	}
	cell.append(soundPatchLevelBar(kind, index));
	return cell;
}

function soundPatchGraphColumn(title, kind, nodes) {
	var column = $('<div class="sound_patch_graph_col"></div>');
	column.append($('<h5></h5>').text(title));
	if (!nodes.length) {
		column.append($('<p class="sound_empty"></p>').text(jawnosT('none yet')));
	}
	$.each(nodes, function(index, node) {
		if (node) { column.append(soundPatchGraphNode(kind, index, node)); }
	});
	return column;
}

function soundPatchGraph(win) {
	var plan = soundPatchPlan(win);
	var graph = $('<div class="sound_patch_graph"></div>');
	var head = $('<div class="sound_patch_graph_head"></div>');
	head.append($('<span></span>').text(jawnosT('Live levels from the engine')));
	head.append($('<span></span>').text(jawnosT('Output')));
	head.append(soundPatchLevelBar('output', 0));
	graph.append(head);
	var columns = $('<div class="sound_patch_graph_cols"></div>');
	columns.append(soundPatchGraphColumn(jawnosT('Sources'), 'source', plan.sources || []));
	columns.append(soundPatchGraphColumn(jawnosT('Buses'), 'bus', plan.buses || []));
	columns.append(soundPatchGraphColumn(jawnosT('Sinks'), 'sink', plan.sinks || []));
	graph.append(columns);
	var edges = $('<div class="sound_patch_graph_edges"></div>');
	$.each(plan.routes || [], function(index, route) {
		if (!route) { return; }
		var edge = $('<span class="sound_patch_graph_edge"></span>');
		edge.append(document.createTextNode((route.from || '') + ' \u2192 ' + (route.to || '')));
		edge.append(soundPatchLevelBar('route', index));
		edges.append(edge);
	});
	if ((plan.routes || []).length) { graph.append(edges); }
	return graph;
}

// The engine's peaks, by plan order, onto the graph's bars. A stage the
// engine does not report decays to silence with the rest. Each window keeps its
// own decay state so a hidden window cannot make a visible one jump.
function soundPatchApplyLevels(levels, win) {
	var w = soundResolveWindow(win);
	var st = soundWindowFor(w);
	var box = soundPick(w, '#sound_patch_matrix');
	if (!box.length || !levels || !st) { return; }
	var byKind = {
		source: levels.sources || [],
		route: levels.routes || [],
		bus: levels.buses || [],
		sink: levels.sinks || []
	};
	box.find('.sound_patch_level_fill').each(function() {
		var fill = $(this);
		var kind = fill.attr('data-level-kind');
		var index = Number(fill.attr('data-level-index'));
		var value = 0;
		if (kind == 'output') {
			value = Number(levels.output) || 0;
		}
		else if (byKind[kind] && index >= 0 && index < byKind[kind].length) {
			value = Number(byKind[kind][index]) || 0;
		}
		var key = kind + ':' + index;
		var shown = Math.max(0, Math.min(1, value));
		shown = Math.max(shown, (st.patchShown[key] || 0) * 0.75);
		st.patchShown[key] = shown;
		fill.css('width', (shown * 100).toFixed(1) + '%');
	});
}

// The engine's state line, built from the last reading. The render and the
// poll both speak through here, so the line a poll refreshes is the line the
// render drew.
function soundPatchEngineStateText() {
	var engine = (soundAudio && soundAudio.engine) || null;
	if (!soundAudio || !soundAudio.manage) {
		return jawnosT('The engine does not own this machine');
	}
	if (!soundAudio.engine_available) {
		return jawnosT('The engine is not running on this machine');
	}
	if (!engine || !engine.state) {
		return jawnosT('The engine is running, but this plan is not patched');
	}
	var stateWord = engine.state;
	if (stateWord == 'patching') { stateWord = jawnosT('patching'); }
	else if (stateWord == 'idle') { stateWord = jawnosT('idle'); }
	else if (stateWord == 'done') { stateWord = jawnosT('done'); }
	var state = jawnosT('The engine is') + ' ' + stateWord + ' \u2014 '
		+ (parseInt(engine.frames, 10) || 0) + ' ' + jawnosT('frames');
	if (engine.xruns != null) {
		state += ' \u00b7 ' + (parseInt(engine.xruns, 10) || 0) + ' ' + jawnosT('xruns');
	}
	if (engine.rate != null && engine.period != null) {
		state += ' \u00b7 ' + engine.rate + ' Hz / ' + engine.period;
	}
	else if (engine.rate != null) {
		state += ' \u00b7 ' + engine.rate + ' Hz';
	}
	else if (engine.period != null) {
		state += ' \u00b7 ' + jawnosT('period') + ' ' + engine.period;
	}
	var silent = (engine.silent && engine.silent.length) || 0;
	if (silent) { state += ' \u00b7 ' + silent + ' ' + jawnosT('silent'); }
	if (engine.machine) { state += ' \u00b7 ' + engine.machine; }
	if (engine.backend) {
		state += ' \u00b7 ' + engine.backend + ' ' + (engine.device || '');
	}
	return state;
}

function soundPatchSectionActive(win) {
	var section = soundPick(win, '#sound_section_patchbay');
	return !!section.length && section.hasClass('is-active');
}

// One clock for the patchbay, like the Apps pill's: it runs while the
// Patchbay section is the one on screen and stops itself on the next tick
// after the person leaves it. A tick moves only the engine's live word -
// the state line, the uplink line and the graph's bars. The plan in the
// editor is unsaved work and a poll must never overwrite it, so the reading's
// plan is deliberately not taken here. Each window keeps its own clock.
function soundPatchPoll(win) {
	var w = soundResolveWindow(win);
	var st = soundWindowFor(w);
	if (st && st.patchTimer) { clearInterval(st.patchTimer); st.patchTimer = null; }
	if (!st || !soundPatchSectionActive(w)) { return; }
	st.patchTimer = setInterval(function() {
		if (!soundPatchSectionActive(w)) { soundPatchPoll(w); return; }
		$.ajax({
			url: '/manager/sound/plan',
			type: 'GET',
			cache: false,
			success: function(audio) {
				if (!audio) { return; }
				if (!soundAudio) { soundAudio = {}; }
				soundAudio.engine = audio.engine || null;
				soundAudio.engine_available = audio.engine_available;
				soundAudio.manage = audio.manage;
				soundPick(w, '#sound_manage').prop('checked', !!audio.manage);
				soundPick(w, '#sound_engine_state').text(soundPatchEngineStateText());
				soundPatchUplinkRender(w);
				if (audio.engine && audio.engine.levels) {
					soundPatchApplyLevels(audio.engine.levels, w);
				}
			}
		});
	}, 1000);
}

// The peer engines the plan delegates hardware sinks to, and each one's
// state (delegated, engine off, unreachable, unknown) as the manager resolved
// it from the house roster. Hidden when the plan names no remote machine.
function soundPatchDelegationRender(audio, win) {
	var w = soundResolveWindow(win);
	var box = soundPick(w, '#sound_patch_peers');
	if (!box.length) { return; }
	var delegation = (audio && audio.delegation) || null;
	var peers = (delegation && delegation.peers) || [];
	if (!peers.length) {
		box.attr('hidden', 'hidden');
		soundPick(w, '#sound_patch_peer_state').text('');
		return;
	}
	var labels = {
		delegated: jawnosT('delegated'),
		peer_manage_off: jawnosT('engine off'),
		peer_unreachable: jawnosT('unreachable'),
		peer_unknown: jawnosT('unknown')
	};
	var parts = [];
	$.each(peers, function(i, peer) {
		if (!peer || !peer.machine) { return; }
		var state = peer.state || 'peer_unknown';
		var text = peer.machine + ': ' + (labels[state] || state);
		if (state === 'delegated' && peer.address) { text += ' (' + peer.address + ')'; }
		parts.push(text);
	});
	if (!parts.length) { box.attr('hidden', 'hidden'); return; }
	box.removeAttr('hidden');
	soundPick(w, '#sound_patch_peer_state').text(jawnosT('Peer engines') + ': ' + parts.join(' \u00b7 '));
}

function soundPatchRender(audio, win) {
	var w = soundResolveWindow(win);
	var st = soundWindowFor(w);
	if (!st) { return; }
	if (audio) {
		// The engine reading is shared; the plan is this window's draft.
		soundAudio = audio;
		if (audio.plan) { st.plan = audio.plan; }
		st.plan.master = st.plan.master || [];
		var machine = audio.machine || '';
		soundPick(w, '#sound_source_machine').val(machine);
		soundPick(w, '#sound_sink_machine').val(machine);
	}
	var box = soundPick(w, '#sound_patch_matrix');
	if (!box.length) { return; }
	box.empty();
	var latency = (soundAudio && soundAudio.latency) || {};
	box.append(soundPatchGraph(w));
	box.append(soundPatchGroup('sources', jawnosT('Sources'), undefined, w));
	box.append(soundPatchGroup('buses', jawnosT('Buses'), undefined, w));
	box.append(soundPatchGroup('sinks', jawnosT('Sinks'), latency, w));
	box.append(soundPatchMasterGroup(w));

	var ids = soundPatchNodeIds(w);
	var table = $('<table class="sound_patch_routes"></table>');
	var head = $('<tr></tr>');
	$.each([jawnosT('From'), jawnosT('To'), jawnosT('Gain'), jawnosT('Pan'), jawnosT('Mute'), ''], function(i, label) {
		head.append($('<th></th>').text(label));
	});
	table.append(head);
	$.each(st.plan.routes || [], function(index, route) {
		table.append(soundPatchRouteRow(route, index, ids, w));
	});
	box.append(table);

	var from = soundPick(w, '#sound_route_from').empty();
	var to = soundPick(w, '#sound_route_to').empty();
	$.each(ids, function(i, id) {
		from.append($('<option></option>').attr('value', id).text(id));
		to.append($('<option></option>').attr('value', id).text(id));
	});

	soundPick(w, '#sound_manage').prop('checked', !!(soundAudio && soundAudio.manage));
	soundPick(w, '#sound_engine_state').text(soundPatchEngineStateText());
	soundPatchDeviceRender(w);
	soundPatchUplinkRender(w);
	soundPatchDelegationRender(soundAudio, w);
	var zbus = soundPick(w, '#sound_zone_bus').empty();
	$.each(st.plan.buses || [], function(i, bus) {
		zbus.append($('<option></option>').attr('value', bus.id).text(bus.label || bus.id));
	});
	soundZoneRender(undefined, w);
	var engine_now = (soundAudio && soundAudio.engine) || null;
	if (engine_now && engine_now.levels) { soundPatchApplyLevels(engine_now.levels, w); }
}

function soundPatchLoad(win) {
	var w = soundResolveWindow(win);
	if (!w.length) { return; }
	$.ajax({
		url: '/manager/sound/plan',
		type: 'GET',
		cache: false,
		success: function(audio) { soundPatchRender(audio, w); },
		error: function() { soundPatchNote(jawnosT('The plan could not be read'), w); }
	});
}

function soundPatchSave(win) {
	var w = soundResolveWindow(win);
	var plan = soundPatchPlan(w);
	$.ajax({
		url: '/manager/sound/plan',
		type: 'POST',
		data: { plan: JSON.stringify(plan) },
		success: function(result) {
			result = result || {};
			var st = soundWindowFor(w);
			if (result.plan && st) { st.plan = result.plan; }
			soundPatchRender(undefined, w);
			if (!result.ok) {
				soundPatchNote(result.error || jawnosT('The plan could not be saved'), w);
				return;
			}
			var applied = result.applied;
			if (applied && applied.ok) {
				soundPatchNote(jawnosT('Saved; the engine is running the plan'), w);
			}
			else if (applied && applied.skipped) {
				soundPatchNote(jawnosT('Saved; the engine does not own this machine'), w);
			}
			else if (applied && applied.error) {
				soundPatchNote(jawnosT('Saved, but the engine did not apply it:') + ' ' + applied.error, w);
			}
			else {
				soundPatchNote(jawnosT('Saved'), w);
			}
			soundPatchLoad(w);
		},
		error: function() { soundPatchNote(jawnosT('The plan could not be saved'), w); }
	});
}

function soundPatchManage(on, win) {
	var w = soundResolveWindow(win);
	$.ajax({
		url: '/manager/sound/manage',
		type: 'POST',
		data: { manage: on ? 1 : 0 },
		success: function(result) {
			result = result || {};
			var applied = result.applied;
			var mix = applied && applied.system_mix;
			var note = '';
			if (applied && applied.error) { note = applied.error; }
			else if (mix && mix.error) { note = mix.error; }
			else if (mix && mix.recovered) {
				// The app died mid-mix and the wipe took the record; the switch still
				// handed the machine back. Say so rather than pretend nothing happened.
				note = jawnosT('The switch is off; the mix was still in place without its record, and the machine has its output back');
			}
			soundPatchNote(note, w);
			soundPatchLoad(w);
		},
		error: function() { soundPatchNote(jawnosT('The switch could not be saved'), w); }
	});
}

function soundPatchAddNode(kind, id, node, win) {
	if (!id) { soundPatchNote(jawnosT('A node needs a name'), win); return; }
	if ($.inArray(id, soundPatchNodeIds(win)) >= 0) {
		soundPatchNote(jawnosT('That name is already in the plan'), win);
		return;
	}
	var plan = soundPatchPlan(win);
	plan[kind] = plan[kind] || [];
	plan[kind].push(node);
	soundPatchRender(undefined, win);
}

// A route joins two existing nodes. Checked here so the Add route button and
// the matrix share one rule and one note.
function soundPatchRouteAdd(from, to, win) {
	var w = soundResolveWindow(win);
	if (!from || !to || from == to) {
		soundPatchNote(jawnosT('A route needs two different nodes'), w);
		return;
	}
	var plan = soundPatchPlan(w);
	plan.routes = plan.routes || [];
	plan.routes.push({ from: from, to: to, gain: 1, pan: 0, mute: 0, delay_ms: 0 });
	soundPatchRender(undefined, w);
}

// P6 zones: the mDNS amp (F) and watch (E) nodes the house answers with. Find
// zone nodes browses once; Add zone saves the node as a declared-latency `zone`
// sink on the chosen bus through /manager/sound/zone, so the same declaration
// reaches an amp or the watch.
var soundZones = null;

function soundZoneNote(text, win) { soundPick(win, '#sound_zone_note').text(text || ''); }

function soundZoneRow(node, state, win) {
	var row = $('<div class="sound_patch_node sound_zone_row"></div>');
	row.append($('<span class="sound_patch_node_id"></span>').text(node.name || node.id || 'zone'));
	row.append($('<span class="sound_patch_node_kind"></span>')
		.text((node.class || 'zone') + (node.zone ? ' · ' + node.zone : '')));
	var facts = ((state && state.latency_ms != null ? state.latency_ms : node.latency_ms) || 0) + ' ms';
	if (state && state.buffer_frames) { facts += ' · ' + state.buffer_frames + ' frames'; }
	if (state && state.state) { facts += ' · ' + state.state; }
	row.append($('<span class="sound_patch_graph_node_facts"></span>').text(facts));
	if ((state && state.in_plan) || node.in_plan) {
		row.append($('<span class="sound_patch_node_kind"></span>').text(jawnosT('In plan')));
	}
	else {
		var add = $('<button type="button" class="sound_zone_add"></button>').text(jawnosT('Add zone'));
		add.data('zoneNode', node);
		row.append(add);
	}
	return row;
}

function soundZoneRender(zones, win) {
	var w = soundResolveWindow(win);
	if (zones) { soundZones = zones; }
	var box = soundPick(w, '#sound_patch_zones');
	if (!box.length) { return; }
	box.empty();
	if (!soundZones) { return; }
	var states = {};
	$.each(soundZones.sinks || [], function(i, row) { states[row.node || ''] = row; });
	$.each(soundZones.nodes || [], function(i, node) {
		box.append(soundZoneRow(node, states[node.id || ''] || node, w));
	});
	if (!(soundZones.nodes || []).length) {
		box.append($('<div class="sound_note"></div>')
			.text(jawnosT('No amp or watch zone nodes answered over mDNS')));
	}
}

function soundZoneScan(win) {
	var w = soundResolveWindow(win);
	soundZoneNote(jawnosT('Looking for zone nodes…'), w);
	$.ajax({
		url: '/manager/sound/zones',
		type: 'GET',
		cache: false,
		success: function(found) {
			found = found || {};
			if (!found.ok) {
				soundZoneNote(found.error || jawnosT('The zone browse failed'), w);
				return;
			}
			soundZoneNote((found.count || 0) + ' ' + jawnosT('zone node(s)'), w);
			soundZoneRender(found, w);
		},
		error: function() { soundZoneNote(jawnosT('The zone browse failed'), w); }
	});
}

function soundZoneAdd(node, win) {
	var w = soundResolveWindow(win);
	if (!node) { return; }
	var bus = soundPick(w, '#sound_zone_bus').val() || '';
	$.ajax({
		url: '/manager/sound/zone',
		type: 'POST',
		data: { node: JSON.stringify(node), bus: bus },
		success: function(result) {
			result = result || {};
			if (!result.ok) {
				soundZoneNote(result.error || jawnosT('The zone could not be saved'), w);
				return;
			}
			soundZoneNote(jawnosT('Saved; the zone is in the plan'), w);
			soundPatchLoad(w);
			soundZoneScan(w);
		},
		error: function() { soundZoneNote(jawnosT('The zone could not be saved'), w); }
	});
}

$(document).on('click', '#sound_zone_scan', function() { soundZoneScan(soundWind(this)); });
$(document).on('click', '.sound_zone_add', function() { soundZoneAdd($(this).data('zoneNode'), soundWind(this)); });

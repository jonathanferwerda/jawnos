// ---- the house patchbay -----------------------------------------------------
// The plan is one document for the whole house (docs/studio-audio-roadmap.md
// §8). The page edits it in memory and saves it whole; the engine on the
// machine that holds the interface compiles it. A node this machine cannot
// bind (a peer, a zone) stays in the plan and simply contributes nothing here.

var soundPlan = { sources: [], buses: [], sinks: [], routes: [], master: [] };
var soundAudio = null;
var soundPatchFaderTimers = {};
var soundPatchFaderErrorShown = false;
var soundPatchTimer = null;
// The fraction each graph meter is showing, so silence lets a bar fall
// instead of snapping between polls.
var soundPatchShownLevel = {};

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

function soundMasterSlot(name) {
	var controls = soundMasterNeutral[name] || {};
	return { name: name, bypass: 0, controls: $.extend({}, controls) };
}

function soundPatchNodeIds() {
	var ids = [];
	$.each(['sources', 'buses', 'sinks'], function(i, kind) {
		$.each(soundPlan[kind] || [], function(j, node) {
			if (node && node.id && $.inArray(node.id, ids) < 0) { ids.push(node.id); }
		});
	});
	return ids;
}

function soundPatchNote(text) { $('#sound_patch_note').text(text || ''); }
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

function soundPatchDeviceRender() {
	var select = $('#sound_engine_device');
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
	$('#sound_engine_device_note').text(note);
}

function soundPatchDeviceApply() {
	var parts = ($('#sound_engine_device').val() || '').split('|');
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
				soundPatchNote(result.error || jawnosT('The engine device could not be saved'));
				return;
			}
			soundPatchNote(jawnosT('Device saved; the engine is restarting'));
			setTimeout(soundPatchLoad, 1500);
		},
		error: function() { soundPatchNote(jawnosT('The engine device could not be saved')); }
	});
}


// The uplink is one house-wide address, empty for off. The engine's own status
// says whether an uplink is configured (`uplink.state`) and how the patch treats
// a peer (`peer`: off, pending or capturing); the saved address is what the
// field shows, so a value that has not reached the engine reads back too.
function soundPatchUplinkRender() {
	var field = $('#sound_uplink');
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
	$('#sound_uplink_state').text(state);
}

function soundPatchUplinkSave() {
	var value = ($('#sound_uplink').val() || '').replace(/^\s+|\s+$/g, '');
	$.ajax({
		url: '/manager/sound/plan',
		type: 'POST',
		data: { uplink: value },
		success: function(result) {
			result = result || {};
			if (!result.ok) {
				soundPatchNote(result.error || jawnosT('The uplink could not be saved'));
				return;
			}
			var applied = result.applied;
			if (applied && applied.ok && !applied.skipped) {
				soundPatchNote(jawnosT('Uplink saved; the engine is restarting'));
				setTimeout(soundPatchLoad, 1500);
			}
			else {
				soundPatchNote(jawnosT('Uplink saved'));
				soundPatchLoad();
			}
		},
		error: function() { soundPatchNote(jawnosT('The uplink could not be saved')); }
	});
}

$(document).on('click', '#sound_uplink_save', function() { soundPatchUplinkSave(); });

function soundPatchSelect(ids, value) {
	var select = $('<select></select>');
	$.each(ids, function(i, id) { select.append($('<option></option>').attr('value', id).text(id)); });
	if (value) { select.val(value); }
	return select;
}

// A live fader trims the running patch without re-arming it. The slider's
// `input` updates the local route at once, then this debounces one POST per
// route+name (120 ms) so a drag is a handful of engine commands, not one per
// pixel. A muted route never posts, and a failure shows at most one note.
function soundPatchFader(routeIndex, name, value) {
	if (!soundAudio || !soundAudio.manage || !soundAudio.engine_available) { return; }
	var key = routeIndex + ':' + name;
	if (soundPatchFaderTimers[key]) { clearTimeout(soundPatchFaderTimers[key]); }
	soundPatchFaderTimers[key] = setTimeout(function() {
		$.ajax({
			url: '/manager/sound/param',
			type: 'POST',
			data: { route: routeIndex, name: name, value: value },
			success: function(result) {
				result = result || {};
				if (result.ok) { soundPatchFaderErrorShown = false; }
				else if (!soundPatchFaderErrorShown) {
					soundPatchFaderErrorShown = true;
					soundPatchNote(result.error || jawnosT('The fader could not be set'));
				}
			},
			error: function() {
				if (!soundPatchFaderErrorShown) {
					soundPatchFaderErrorShown = true;
					soundPatchNote(jawnosT('The fader could not be set'));
				}
			}
		});
	}, 120);
}

function soundPatchNodeRow(kind, node, index, latency) {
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
				soundPatchNote(jawnosT('A peer\'s latency is a number of milliseconds from 0 to 2000'));
				return;
			}
			node.latency_ms = value;
			soundPatchNote(jawnosT('Held in the plan; it applies when the plan is saved and the engine patches the peer source'));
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
				soundPatchNote(jawnosT('A peer\'s buffer is a number of milliseconds from 85 to 2000'));
				return;
			}
			node.buffer_ms = value;
			soundPatchNote(jawnosT('Held in the plan; it applies when the plan is saved and the engine patches the peer source'));
		});
		var buffer_field = $('<label class="sound_patch_node_buffer"></label>');
		buffer_field.append($('<span></span>').text(jawnosT('Peer buffer')));
		buffer_field.append(peer_buffer);
		buffer_field.append($('<span class="sound_patch_node_unit"></span>').text('ms'));
		row.append(buffer_field);
	}
	var remove = $('<button type="button"></button>').text(jawnosT('Remove'));
	remove.on('click', function() {
		soundPlan[kind].splice(index, 1);
		soundPlan.routes = $.grep(soundPlan.routes || [], function(route) {
			return route.from != node.id && route.to != node.id;
		});
		soundPatchRender();
	});
	row.append(remove);
	return row;
}

function soundPatchGroup(kind, title, latency) {
	var box = $('<div class="sound_patch_group"></div>');
	box.append($('<h4></h4>').text(title));
	var list = soundPlan[kind] || [];
	if (!list.length) { box.append($('<p class="sound_empty"></p>').text(jawnosT('none yet'))); }
	$.each(list, function(index, node) {
		box.append(soundPatchNodeRow(kind, node, index,
			kind == 'sinks' && latency ? latency[node.id] : 0));
	});
	return box;
}

function soundPatchMasterGroup() {
	var box = $('<div class="sound_patch_group"></div>');
	box.append($('<h4></h4>').text(jawnosT('Master rack')));
	box.append($('<p class="sound_level_hint"></p>').text(jawnosT('The house\'s output chain. A Stage mode moves these knobs on a running patch; a slot that is off is not built.')));
	var rack = soundPlan.master || [];
	$.each(soundMasterNames, function(i, name) {
		var slot = null;
		$.each(rack, function(j, entry) {
			if (entry && entry.name == name) { slot = entry; return false; }
		});
		var label = $('<label class="sound_patch_master_slot"></label>');
		var check = $('<input type="checkbox">').prop('checked', !!slot);
		check.on('change', function() {
			var next = $.grep(soundPlan.master || [], function(entry) {
				return !(entry && entry.name == name);
			});
			if (this.checked) { next.push(soundMasterSlot(name)); }
			soundPlan.master = next;
			soundPatchRender();
		});
		label.append(check).append(document.createTextNode(' ' + name));
		box.append(label);
	});
	return box;
}

function soundPatchRouteRow(route, index, ids) {
	var row = $('<tr></tr>');
	var from = soundPatchSelect(ids, route.from);
	from.on('change', function() { route.from = $(this).val(); });
	var to = soundPatchSelect(ids, route.to);
	to.on('change', function() { route.to = $(this).val(); });
	var gain = $('<input type="range" min="0" max="1" step="0.01">').val(route.gain == null ? 1 : route.gain);
	gain.on('input', function() {
		route.gain = parseFloat(this.value);
		if (!route.mute) { soundPatchFader(index, 'gain', route.gain); }
	});
	var pan = $('<input type="range" min="-1" max="1" step="0.01">').val(route.pan == null ? 0 : route.pan);
	pan.on('input', function() {
		route.pan = parseFloat(this.value);
		if (!route.mute) { soundPatchFader(index, 'pan', route.pan); }
	});
	var mute = $('<input type="checkbox">').prop('checked', !!route.mute);
	mute.on('change', function() { route.mute = this.checked ? 1 : 0; });
	var remove = $('<button type="button"></button>').text(jawnosT('Remove'));
	remove.on('click', function() { soundPlan.routes.splice(index, 1); soundPatchRender(); });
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

function soundPatchGraph() {
	var graph = $('<div class="sound_patch_graph"></div>');
	var head = $('<div class="sound_patch_graph_head"></div>');
	head.append($('<span></span>').text(jawnosT('Live levels from the engine')));
	head.append($('<span></span>').text(jawnosT('Output')));
	head.append(soundPatchLevelBar('output', 0));
	graph.append(head);
	var columns = $('<div class="sound_patch_graph_cols"></div>');
	columns.append(soundPatchGraphColumn(jawnosT('Sources'), 'source', soundPlan.sources || []));
	columns.append(soundPatchGraphColumn(jawnosT('Buses'), 'bus', soundPlan.buses || []));
	columns.append(soundPatchGraphColumn(jawnosT('Sinks'), 'sink', soundPlan.sinks || []));
	graph.append(columns);
	var edges = $('<div class="sound_patch_graph_edges"></div>');
	$.each(soundPlan.routes || [], function(index, route) {
		if (!route) { return; }
		var edge = $('<span class="sound_patch_graph_edge"></span>');
		edge.append(document.createTextNode((route.from || '') + ' \u2192 ' + (route.to || '')));
		edge.append(soundPatchLevelBar('route', index));
		edges.append(edge);
	});
	if ((soundPlan.routes || []).length) { graph.append(edges); }
	return graph;
}

// The engine's peaks, by plan order, onto the graph's bars. A stage the
// engine does not report decays to silence with the rest.
function soundPatchApplyLevels(levels) {
	var box = $('#sound_patch_matrix');
	if (!box.length || !levels) { return; }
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
		shown = Math.max(shown, (soundPatchShownLevel[key] || 0) * 0.75);
		soundPatchShownLevel[key] = shown;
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

function soundPatchSectionActive() {
	var section = $('#sound_section_patchbay');
	return !!section.length && section.hasClass('is-active');
}

// One clock for the patchbay, like the Apps pill's: it runs while the
// Patchbay section is the one on screen and stops itself on the next tick
// after the person leaves it. A tick moves only the engine's live word -
// the state line, the uplink line and the graph's bars. The plan in the
// editor is unsaved work and a poll must never overwrite it, so the reading's
// plan is deliberately not taken here.
function soundPatchPoll() {
	if (soundPatchTimer) { clearInterval(soundPatchTimer); soundPatchTimer = null; }
	if (!soundPatchSectionActive()) { return; }
	soundPatchTimer = setInterval(function() {
		if (!soundPatchSectionActive()) { soundPatchPoll(); return; }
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
				$('#sound_manage').prop('checked', !!audio.manage);
				$('#sound_engine_state').text(soundPatchEngineStateText());
				soundPatchUplinkRender();
				if (audio.engine && audio.engine.levels) {
					soundPatchApplyLevels(audio.engine.levels);
				}
			}
		});
	}, 1000);
}

function soundPatchRender(audio) {
	if (audio) {
		soundAudio = audio;
		if (audio.plan) { soundPlan = audio.plan; }
		soundPlan.master = soundPlan.master || [];
		var machine = audio.machine || '';
		$('#sound_source_machine').val(machine);
		$('#sound_sink_machine').val(machine);
	}
	var box = $('#sound_patch_matrix');
	if (!box.length) { return; }
	box.empty();
	var latency = (soundAudio && soundAudio.latency) || {};
	box.append(soundPatchGraph());
	box.append(soundPatchGroup('sources', jawnosT('Sources')));
	box.append(soundPatchGroup('buses', jawnosT('Buses')));
	box.append(soundPatchGroup('sinks', jawnosT('Sinks'), latency));
	box.append(soundPatchMasterGroup());

	var ids = soundPatchNodeIds();
	var table = $('<table class="sound_patch_routes"></table>');
	var head = $('<tr></tr>');
	$.each([jawnosT('From'), jawnosT('To'), jawnosT('Gain'), jawnosT('Pan'), jawnosT('Mute'), ''], function(i, label) {
		head.append($('<th></th>').text(label));
	});
	table.append(head);
	$.each(soundPlan.routes || [], function(index, route) {
		table.append(soundPatchRouteRow(route, index, ids));
	});
	box.append(table);

	$('#sound_route_from').empty();
	$('#sound_route_to').empty();
	$.each(ids, function(i, id) {
		$('#sound_route_from').append($('<option></option>').attr('value', id).text(id));
		$('#sound_route_to').append($('<option></option>').attr('value', id).text(id));
	});

	$('#sound_manage').prop('checked', !!(soundAudio && soundAudio.manage));
	$('#sound_engine_state').text(soundPatchEngineStateText());
	soundPatchDeviceRender();
	soundPatchUplinkRender();
	var engine_now = (soundAudio && soundAudio.engine) || null;
	if (engine_now && engine_now.levels) { soundPatchApplyLevels(engine_now.levels); }
}

function soundPatchLoad() {
	if (!$('.wind[app="sound"]').length) { return; }
	$.ajax({
		url: '/manager/sound/plan',
		type: 'GET',
		cache: false,
		success: soundPatchRender,
		error: function() { soundPatchNote(jawnosT('The plan could not be read')); }
	});
}

function soundPatchSave() {
	$.ajax({
		url: '/manager/sound/plan',
		type: 'POST',
		data: { plan: JSON.stringify(soundPlan) },
		success: function(result) {
			result = result || {};
			if (result.plan) { soundPlan = result.plan; }
			soundPatchRender();
			if (!result.ok) {
				soundPatchNote(result.error || jawnosT('The plan could not be saved'));
				return;
			}
			var applied = result.applied;
			if (applied && applied.ok) {
				soundPatchNote(jawnosT('Saved; the engine is running the plan'));
			}
			else if (applied && applied.skipped) {
				soundPatchNote(jawnosT('Saved; the engine does not own this machine'));
			}
			else if (applied && applied.error) {
				soundPatchNote(jawnosT('Saved, but the engine did not apply it:') + ' ' + applied.error);
			}
			else {
				soundPatchNote(jawnosT('Saved'));
			}
			soundPatchLoad();
		},
		error: function() { soundPatchNote(jawnosT('The plan could not be saved')); }
	});
}

function soundPatchManage(on) {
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
			soundPatchNote(note);
			soundPatchLoad();
		},
		error: function() { soundPatchNote(jawnosT('The switch could not be saved')); }
	});
}

function soundPatchAddNode(kind, id, node) {
	if (!id) { soundPatchNote(jawnosT('A node needs a name')); return; }
	if ($.inArray(id, soundPatchNodeIds()) >= 0) {
		soundPatchNote(jawnosT('That name is already in the plan'));
		return;
	}
	soundPlan[kind] = soundPlan[kind] || [];
	soundPlan[kind].push(node);
	soundPatchRender();
}

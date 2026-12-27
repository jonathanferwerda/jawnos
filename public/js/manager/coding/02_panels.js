
// ---- moving the panel, and having more than one -------------------------------
// The header is the handle, exactly as the Guide associate's bar is its handle,
// and the panel is kept on screen and clear of the taskbar. The + in the header
// spawns another agent: a clone with its own mount and conversation, so several
// can be open at once, each remembering its own thread.

var jawnos_coding_agents = 0;
var jawnos_coding_top = 50000;

function codingChatDraggable(panel) {
	if (!panel.length || !$.fn.draggable) { return; }
	panel.draggable({
		revert: 'false',
		handle: '.coding_chat_header',
		cancel: '.coding_chat_new, .coding_chat_close, .coding_chat_stop, .coding_chat_forget, .coding_fixes_toggle, input, button, textarea',
		start: function () {
			// the panel starts anchored right/bottom; give the drag left/top to
			// move, from where it currently sits, so nothing jumps
			var p = $(this);
			var pos = p.position();
			p.css({ right: 'auto', bottom: 'auto', left: pos.left + 'px', top: pos.top + 'px' });
		},
		drag: function (e, ui) {
			// the panel floats over the whole screen, so the screen is what it is
			// kept on - and clear of the taskbar wherever that sits (the same rule
			// the Guide associate's window follows)
			var p = $(this);
			var w = p.outerWidth(), h = p.outerHeight();
			var bar = (typeof jawnosTaskbarHeight === 'function') ? jawnosTaskbarHeight() : 0;
			ui.position.left = Math.max(0, Math.min(ui.position.left, $(window).width() - w));
			ui.position.top = Math.max(panelTopLimit(), Math.min(ui.position.top, $(window).height() - h - bar));
		},
		stop: function () {
			var p = $(this);
			// the clothesline holds the top back on every device
			var top = parseFloat(p.css('top'));
			if (!isNaN(top) && top < panelTopLimit()) { p.css({ 'top': panelTopLimit() + 'px' }); }
			jawnosPanelPosSave('coding:' + (p.attr('conversation') || p.attr('mount')), p);
		}
	});
}

// A panel belongs to its app's window but lives over the whole screen: on the way
// in it is lifted out of the window to the body and positioned against the
// viewport, so it can be dragged anywhere and never clips at the window's edge.
// source_window remembers where it came from - the observer takes the panel away
// when that window is closed.
function codingChatFloat(panel) {
	if (panel.attr('screen_floating')) { return; }
	panel.attr('screen_floating', '1');
	var source = panel.closest('.wind');
	if (source.length && source.attr('id')) { panel.attr('source_window', source.attr('id')); }
	panel.detach().appendTo(document.body);
	panel.css({ position: 'fixed' });
}

function codingChatReap() {
	$('.coding_chat[source_window]').each(function () {
		var id = $(this).attr('source_window');
		if (id && !$('#' + id).length) { $(this).remove(); }
	});
}

// Panels arrive with their app (the window content is fetched), so arm whatever
// is present now and whatever the observer sees appear - the same pattern the
// multiselect upgrade uses. drag_armed keeps it to once per panel.
function codingChatArmAll(root) {
	$(root || document).find('.coding_chat:not([drag_armed]):not([inline])').each(function () {
		var panel = $(this);
		panel.attr('drag_armed', '1');
		codingChatFloat(panel);
		jawnosPanelPosRestore('coding:' + (panel.attr('conversation') || panel.attr('mount')), panel);
		codingChatRestore(panel);
		codingChatReattach(panel);
		codingChatDraggable(panel);
		if (typeof jawnosPanelResizable == 'function') {
			jawnosPanelResizable(panel, function (p) { return 'coding:' + (p.attr('conversation') || p.attr('mount')); });
		}
	});
}

// The coding host a coding panel forwards its calls to. The IDE machine picker
// saves its choice in localStorage ('ide_host_chosen'); when nothing was chosen
// the house default coding box (/manager/agents/list default_host, e.g. dev)
// applies, so the terminal and IDE floating coding panels follow the IDE picker
// and forward instead of running locally.
var coding_host_default = '';
var coding_host_default_fetched = false;
function codingHostChosen() {
	try { return localStorage.getItem('ide_host_chosen') || ''; } catch (e) { return ''; }
}
function codingChatHost(panel) {
	var p = panel ? $(panel) : $();
	var h = p.length ? (p.data('coding_host') || '') : '';
	return h || codingHostChosen() || coding_host_default || 'local';
}
function codingHostDefaultFetch() {
	if (coding_host_default_fetched || codingHostChosen()) { return; }
	coding_host_default_fetched = true;
	$.get('/manager/agents/list', function (r) {
		if (r && r.default_host) { coding_host_default = r.default_host; }
	});
}
$(function () { codingHostDefaultFetch(); });

function codingChatSpawn(mount, wanted, host) {
	var src = mount ? codingChatPanel(mount) : $('.coding_chat').first();
	// Re-opening a named conversation must not make a second panel when one is
	// already there (two restore passes can race the terminal's first window).
	if (wanted) {
		var already = $('.coding_chat').filter(function () {
			return ($(this).attr('conversation') || $(this).attr('mount')) === wanted;
		});
		if (already.length) {
			already.first().css({ display: 'flex' });
			return already.first();
		}
	}
	if (!src || !src.length) { return $(); }
	var base = $.trim(src.attr('mount') || 'coding');
	var name = wanted || '';
	if (!name) {
		do {
			jawnos_coding_agents += 1;
			name = base + '_agent_' + jawnos_coding_agents;
		} while ($('#coding_chat_' + name).length);
	}
	var clone = src.clone();
	clone.attr('id', 'coding_chat_' + name).attr('mount', name).attr('conversation', name).attr('spawned', '1');
	if (host) { clone.data('coding_host', host); }
	clone.removeAttr('drag_armed');
	if (src.attr('source_window')) { clone.attr('source_window', src.attr('source_window')); }
	clone.removeClass('ui-draggable ui-draggable-disabled ui-draggable-handle ui-draggable-dragging');
	clone.find('.coding_chat_title').text($.trim(src.find('.coding_chat_title').text() || 'Coding agent') + (wanted ? '' : ' ' + jawnos_coding_agents));
	clone.find('.coding_chat_log, .coding_fixes_rows').empty();
	clone.find('.coding_fixes_count').text('0');
	clone.find('.coding_fixes_panel').css('display', 'none');
	clone.find('.coding_chat_log').css('display', '');
	clone.find('.coding_chat_composer').css('display', 'flex');
	if (typeof codingChatStatsReset === 'function') { codingChatStatsReset(clone); }
	clone.css({ display: 'flex', position: 'fixed', right: 'auto', bottom: 'auto', left: (24 + jawnos_coding_agents * 26) + 'px', top: (40 + jawnos_coding_agents * 26) + 'px' });
	$(document.body).append(clone);
	codingChatArmAll(document.body);
	if (typeof jawnosAgentOpenRemember === 'function') { jawnosAgentOpenRemember('coding:' + name); }
	clone.find('.coding_chat_input').focus();
	if (wanted) { codingChatHydrate(name); }
	else { codingChatAdd(name, 'step', 'A fresh agent — this one keeps its own thread.'); }
	return clone;
}

function codingChatTitleShow(panel) {
	var t = panel.data('title');
	if (t) { panel.find('.coding_chat_title').text(t); }
}

// Replay a thread's turns into a panel. Each assistant ask's run is fetched by
// its run_id and drawn with the same step renderer the live run uses, so the
// thinking, commands and subagents between completed messages stay visible
// after a thread is re-opened or switched back to. An active run is left to
// codingChatReattach, which draws its steps from the poll and keeps the panel
// following it. `done(shown)` is called after the turns are in the log.
function codingChatThreadShow(mount, transcript, host, done) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	host = host || codingChatHost(panel) || 'local';
	var views = {};
	var fetches = [];
	(transcript || []).forEach(function (m) {
		var rid = String((m && m.run_id) || '');
		if (!rid || Object.prototype.hasOwnProperty.call(views, rid)) { return; }
		views[rid] = null;
		var request = $.ajax({
			url: '/manager/coding/run',
			type: 'GET',
			dataType: 'json',
			cache: false,
			data: { id: rid, host: host }
		});
		fetches.push(request.done(function (r) {
			views[rid] = (r && typeof r === 'object') ? r : {};
		}));
	});
	var draw = function () {
		var p = codingChatPanel(mount);
		if (!p.length) { return; }
		var drawn = {};
		var shown = 0;
		var drawRun = function (rid) {
			if (!rid || drawn[rid]) { return; }
			drawn[rid] = 1;
			var view = views[rid];
			if (!view || !Array.isArray(view.steps) || !view.steps.length) { return; }
			var state = String(view.state || '');
			if (/^(?:queued|active|thinking|subagents|awaiting_approval)$/.test(state)) { return; }
			if (typeof codingChatStepsShow === 'function') { codingChatStepsShow(mount, view.steps); }
		};
		(transcript || []).forEach(function (m) {
			var role = m.role || 'user';
			var content = String(m.content || '');
			var rid = String(m.run_id || '');
			if (role === 'user') {
				codingChatAdd(mount, 'user', content);
				shown++;
				drawRun(rid);
			}
			else if (role === 'assistant' && !/^\s*\{/.test(content) && content !== 'done') {
				drawRun(rid);
				codingChatAdd(mount, 'guide', content);
				shown++;
			}
			else if (role === 'assistant') {
				drawRun(rid);
			}
		});
		if (typeof done === 'function') { done(shown); }
	};
	if (!fetches.length) { draw(); return; }
	$.when.apply($, fetches).always(draw);
}

// Re-open a thread from the agents list: the remembered turns are replayed,
// with each run's steps drawn between its ask and its answer.
function codingChatHydrate(mount) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	$.get('/manager/agents/thread', { kind: 'coding', name: mount, host: codingChatHost(panel) }, function (r) {
		if (r && r.title) { panel.data('title', r.title); codingChatTitleShow(panel); }
		codingChatThreadShow(mount, (r && r.transcript) || [], codingChatHost(panel), function (shown) {
			if (!shown) { codingChatAdd(mount, 'step', 'Nothing has been asked here yet.'); }
		});
	});
}

// Open the conversation `name`: a panel already wearing it comes forward; else
// one is made - a clone of any open coding panel, or (with none on screen) the
// terminal is opened first, since that is where a coding panel lives.
function codingChatOpenConversation(name, host) {
	var existing = $('.coding_chat').filter(function () { return ($(this).attr('conversation') || $(this).attr('mount')) === name; });
	if (existing.length) {
		var panel = existing.first();
		if (host) { panel.data('coding_host', host); }
		jawnos_coding_top += 1;
		panel.css({ display: 'flex', 'z-index': jawnos_coding_top });
		panel.find('.coding_chat_input').focus();
		return panel;
	}
	if ($('.coding_chat').length) { return codingChatSpawn(null, name, host); }
	if (typeof appWindowOpener === 'function') {
		appWindowOpener('terminal', Date.now(), { visible: 'yes' });
		var tries = 0;
		var timer = setInterval(function () {
			tries += 1;
			if ($('.coding_chat').length) { clearInterval(timer); codingChatSpawn(null, name, host); }
			else if (tries > 40) { clearInterval(timer); }
		}, 250);
	}
	return null;
}

$(document).on('click', '.coding_chat_new', function () {
	codingChatSpawn($(this).closest('.coding_chat'));
});
$(document).on('mousedown', '.coding_chat', function () {
	// clicked or grabbed, the panel comes forward - several agents, one stack
	jawnos_coding_top += 1;
	$(this).css('z-index', jawnos_coding_top);
});

$(document).ready(function () { codingChatArmAll(document); });

// A panel can arrive with its app's window, and goes when that window does, so
// the document is watched - but not re-scanned on every DOM write. A live run
// writes the log (a step, the streaming answer, the clock) several times a
// second, and each write used to run a full-document query for panels. Only a
// node that is (or holds) a window or a coding panel can change what is armed,
// and the scan is coalesced, so ordinary chat writes cost nothing.
var coding_chat_scan_timer = null;

function codingChatNodeCouldMatter(node) {
	if (!node || node.nodeType !== 1) { return false; }
	if (node.classList && (node.classList.contains('coding_chat') || node.classList.contains('wind'))) { return true; }
	return !!(node.querySelector && node.querySelector('.coding_chat, .wind'));
}

function codingChatScanSoon() {
	if (coding_chat_scan_timer) { return; }
	coding_chat_scan_timer = setTimeout(function () {
		coding_chat_scan_timer = null;
		codingChatReap();
		codingChatArmAll(document);
	}, 120);
}

new MutationObserver(function (records) {
	for (var i = 0; i < records.length; i++) {
		var rec = records[i];
		var added = rec.addedNodes || [];
		for (var a = 0; a < added.length; a++) {
			if (codingChatNodeCouldMatter(added[a])) { codingChatScanSoon(); return; }
		}
		var removed = rec.removedNodes || [];
		for (var r = 0; r < removed.length; r++) {
			if (codingChatNodeCouldMatter(removed[r])) { codingChatScanSoon(); return; }
		}
	}
}).observe(document.documentElement, { childList: true, subtree: true });

// ---- the run while it is happening ------------------------------------------
// coding.js is the split's index and keeps its first segment, so the live part
// of a run is layered on here: this file loads after the index, and the two
// renderers are replaced by assignment (a second `function` declaration would be
// dead code, and t/63-js-parts.t rejects one). A step's reasoning folds open on
// its own toggle, and the run's current state sits at the foot of the log until
// the run settles.

// A one-line excerpt of an observation: whitespace folded, newlines turned into
// separators, and cut to a readable length. A step and a subagent's child steps
// read at the same size, so both use it.
function codingChatBrief(text, limit) {
	var out = String(text == null ? '' : text).replace(/\s+\n/g, '\n').replace(/\n+/g, ' · ');
	var max = limit || 240;
	if (out.length > max) { out = out.slice(0, max) + '…'; }
	return out;
}

// ---- how long it took -------------------------------------------------------
// A tool call is a frame with its own time at the foot, the way Zed draws one:
// sub-second keeps a decimal, a minute rolls to "1m 4s". The same formatter is
// the run's total and the live line's clock, so the panel reads in one voice.
function codingChatDuration(ms) {
	var n = Number(ms);
	if (!isFinite(n) || n < 0) { n = 0; }
	var s = n / 1000;
	if (s < 60) { return (s < 10 ? s.toFixed(1) : Math.round(s)) + 's'; }
	var m = Math.floor(s / 60);
	var r = Math.round(s % 60);
	return m + 'm ' + r + 's';
}

// Tokens read compactly: 1,240 is 1.2k, 1,240,000 is 1.2M. The exact count is
// in the element's title, so a small bar still holds the whole number.
function codingChatCount(n) {
	n = Number(n) || 0;
	if (n >= 1000000) { return (n / 1000000).toFixed(1) + 'M'; }
	if (n >= 1000) { return (n / 1000).toFixed(1) + 'k'; }
	return String(Math.round(n));
}

function codingChatRate(n) {
	n = Number(n) || 0;
	if (!isFinite(n) || n <= 0) { return '0'; }
	return n >= 100 ? String(Math.round(n)) : n.toFixed(1);
}

// ---- a frame you can size ---------------------------------------------------
// A thinking or subagent frame holds a scroll area, so it carries the two ways
// a person asks for more room: drag the lower-right grip for any height, or
// press the mark in the header to take most of the log. Both controls show only
// while the body is open. The state is the caller's object, which lets a live
// child row rebuilt as it streams come back at the size it was given.
function codingChatFrameSync(frame) {
	if (!frame || !frame.length) { return; }
	var body = frame.find('.coding_chat_frame_body').first();
	var shown = frame[0] && frame[0].style.display !== 'none'
		&& (!body.length || body[0].style.display !== 'none');
	frame.find('.coding_chat_frame_max, .coding_chat_frame_grip').css('display', shown ? '' : 'none');
}

// The size a frame is drawn at survives a trip through outerHTML (the log's
// window trim) because it is also on the frame as data attributes.
function codingChatFrameState(frame, body) {
	var state = frame.data('coding_frame_state');
	if (state) { return state; }
	state = {
		height: parseInt(frame.attr('data-coding-frame-height'), 10) || 0,
		max: frame.attr('data-coding-frame-max') === '1'
	};
	frame.data('coding_frame_state', state);
	return state;
}

function codingChatFrameApply(frame) {
	var body = frame.find('.coding_chat_frame_body').first();
	if (!body.length) { return; }
	var state = codingChatFrameState(frame, body);
	var max = frame.find('.coding_chat_frame_max').first();
	var default_max = frame.attr('data-coding-frame-default-max') || body[0].style.maxHeight || '260px';
	if (state.max) {
		var log = frame.closest('.coding_chat_log');
		var avail = log.length ? Math.max(240, log.height() - 90) : 480;
		body.css({ height: avail + 'px', maxHeight: 'none' });
		max.text('⤡').attr('title', codingT('Restore this frame')).attr('aria-pressed', 'true');
	}
	else if (parseInt(state.height, 10) > 0) {
		body.css({ height: parseInt(state.height, 10) + 'px', maxHeight: 'none' });
		max.text('⤢').attr('title', codingT('Maximize this frame')).attr('aria-pressed', 'false');
	}
	else {
		body.css({ height: '', maxHeight: default_max });
		max.text('⤢').attr('title', codingT('Maximize this frame')).attr('aria-pressed', 'false');
	}
	frame.attr('data-coding-frame-height', parseInt(state.height, 10) || 0)
		.attr('data-coding-frame-max', state.max ? '1' : '0');
	codingChatFrameSync(frame);
}

function codingChatFrameWays(frame, head, body, state) {
	if (!frame || !frame.length || !body || !body.length) { return; }
	state = state || codingChatFrameState(frame, body);
	frame.data('coding_frame_state', state);
	frame.addClass('coding_chat_frame').css('position', 'relative');
	body.addClass('coding_chat_frame_body');
	var default_max = body[0].style.maxHeight || '260px';
	frame.attr('data-coding-frame-default-max', default_max);
	var max = $('<span class="coding_chat_frame_max" role="button" tabindex="0" aria-pressed="false" style="margin-left:auto;float:right;cursor:var(--jawnos-cursor-pointer, pointer);font-size:12px;opacity:.5;padding:0 2px;"></span>')
		.text('⤢').attr('title', codingT('Maximize this frame'));
	var grip = $('<div class="coding_chat_frame_grip" style="position:absolute;right:3px;bottom:3px;width:12px;height:12px;cursor:var(--jawnos-cursor-nwse-resize, nwse-resize);opacity:.45;font-size:11px;line-height:12px;text-align:right;"></div>')
		.text('◢').attr('title', codingT('Drag to make this frame taller'));
	head.append(max);
	frame.append(grip);
	codingChatFrameApply(frame);
}

// The controls are delegated, so a frame restored by Show earlier keeps them.
$(document).on('click', '.coding_chat_frame_max', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var frame = $(this).closest('.coding_chat_frame');
	var state = codingChatFrameState(frame, frame.find('.coding_chat_frame_body').first());
	state.max = !state.max;
	codingChatFrameApply(frame);
});
$(document).on('keydown', '.coding_chat_frame_max', function (e) {
	if (e.key === 'Enter' || e.key === ' ') {
		e.preventDefault();
		e.stopPropagation();
		$(this).trigger('click');
	}
});
$(document).on('dblclick', '.coding_chat_frame_grip', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var frame = $(this).closest('.coding_chat_frame');
	var state = codingChatFrameState(frame, frame.find('.coding_chat_frame_body').first());
	state.max = false;
	state.height = 0;
	codingChatFrameApply(frame);
});
$(document).on('mousedown', '.coding_chat_frame_grip', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var frame = $(this).closest('.coding_chat_frame');
	var body = frame.find('.coding_chat_frame_body').first();
	if (!body.length) { return; }
	var state = codingChatFrameState(frame, body);
	var startY = e.pageY;
	var startH = body.outerHeight();
	var last = startH;
	var move = function (ev) {
		last = Math.max(80, startH + (ev.pageY - startY));
		body.css({ height: last + 'px', maxHeight: 'none' });
	};
	var up = function () {
		$(document).off('mousemove.codingFrameGrip', move).off('mouseup.codingFrameGrip', up);
		$('body').css('user-select', '');
		state.max = false;
		state.height = Math.round(last);
		codingChatFrameApply(frame);
	};
	$('body').css('user-select', 'none');
	$(document).on('mousemove.codingFrameGrip', move).on('mouseup.codingFrameGrip', up);
});

// Write a field only when it changed, and grow a streaming field by appending
// its new tail rather than replacing the whole block. The per-second clock used
// to repaint every stat span even when nothing moved, and every live tick
// rewrote the whole (up to 4 KB) answer; both are DOM mutations that dirty
// layout. A splice keeps the answer's own scroll position while it streams.
// An optional title is written only when it differs.
function codingChatWrite(el, text, title) {
	if (!el || !el.length) { return; }
	text = (text == null) ? '' : String(text);
	var node = el[0];
	var first = node && node.firstChild;
	if (first && first.nodeType === 3 && node.childNodes.length === 1) {
		var have = first.data;
		if (have !== text) {
			if (text.length > have.length && text.slice(0, have.length) === have) {
				first.appendData(text.slice(have.length));
			}
			else {
				el.text(text);
			}
		}
	}
	else if (first || text) {
		el.text(text);
	}
	if (title !== undefined && el.attr('title') !== title) { el.attr('title', title); }
}

// The stats line above the composer: total elapsed, tokens up (what was sent)
// and down (what the model wrote), and the generation rate. It is painted from
// the run snapshot (poll or push) and re-painted once a second so the clock
// moves between snapshots; tokens only move when an answer lands.
function codingChatStatsPaint(panel) {
	if (!panel || !panel.length) { return; }
	var bar = panel.find('.coding_chat_stats');
	if (!bar.length) { return; }
	var started = parseInt(panel.data('coding_started'), 10) || 0;
	var finished = parseInt(panel.data('coding_finished'), 10) || 0;
	var tokensIn = parseInt(panel.data('coding_tokens_in'), 10) || 0;
	var tokensOut = parseInt(panel.data('coding_tokens_out'), 10) || 0;
	var modelMs = parseInt(panel.data('coding_model_ms'), 10) || 0;
	var end = finished || Date.now();
	var elapsedMs = started ? Math.max(0, end - started) : 0;
	var secs = modelMs > 0 ? (modelMs / 1000) : (elapsedMs / 1000);
	var rate = (secs > 0 && tokensOut > 0) ? (tokensOut / secs) : 0;
	codingChatWrite(bar.find('.coding_chat_stats_elapsed'),
		started ? codingChatDuration(elapsedMs) : '—',
		started ? new Date(started).toLocaleString() : '');
	var cacheRate = parseInt(panel.data('coding_cache_rate'), 10) || 0;
	// A bump does not move a run in flight: the worker keeps its build until the
	// job ends. The snapshot says when a newer build is waiting, so the line
	// above the input names the wait instead of leaving it invisible.
	var waiting = parseInt(panel.data('coding_restart_waiting'), 10) || 0;
	codingChatWrite(bar.find('.coding_chat_stats_build'),
		waiting ? codingT('new build waiting') : '',
		waiting
			? codingT('A build landed while this run was going: the run finishes on the build it started on, then the worker moves to the new one')
			: '');
	codingChatWrite(bar.find('.coding_chat_stats_in'),
		'↑ ' + codingChatCount(tokensIn) + (cacheRate > 0 ? ' · ' + cacheRate + '%' : ''),
		cacheRate > 0
			? codingT('{0} tokens up; {1}% came from the provider cache', tokensIn, cacheRate)
			: codingT('{0} tokens up: sent to the model', tokensIn));
	codingChatWrite(bar.find('.coding_chat_stats_out'),
		'↓ ' + codingChatCount(tokensOut),
		codingT('{0} tokens down: written by the model', tokensOut));
	var convIn = parseInt(panel.data('coding_conversation_tokens_in'), 10) || 0;
	var convOut = parseInt(panel.data('coding_conversation_tokens_out'), 10) || 0;
	codingChatWrite(bar.find('.coding_chat_stats_total'),
		(convIn || convOut) ? 'Σ ↑ ' + codingChatCount(convIn) + ' ↓ ' + codingChatCount(convOut) : 'Σ —',
		(convIn || convOut)
			? codingT('{0} tokens up and {1} down across this whole conversation', convIn, convOut)
			: codingT('Tokens across this whole conversation: none yet'));
	codingChatWrite(bar.find('.coding_chat_stats_rate'),
		codingT('{0} tok/s', codingChatRate(rate)),
		modelMs > 0 ? codingT('Output tokens against model time') : codingT('Output tokens against elapsed time'));
	var cost = String(panel.data('coding_cost_text') || '');
	var totalLabel = String(bar.attr('data-total-label') || 'Total');
	codingChatWrite(bar.find('.coding_chat_stats_cost'),
		cost ? totalLabel + ' ' + cost : totalLabel + ' —',
		cost
			? codingT('Estimated cost of the whole conversation: {0}', cost)
			: codingT('Cost is estimated from the provider balance; this conversation has no priced spend yet.'));
	var runCost = String(panel.data('coding_run_cost_text') || '');
	var runLabel = String(bar.attr('data-run-label') || 'Run');
	codingChatWrite(bar.find('.coding_chat_stats_run_cost'),
		runCost ? runLabel + ' ' + runCost : runLabel + ' —',
		runCost
			? codingT('Estimated cost of this run: {0}', runCost)
			: codingT('Cost is estimated from the provider balance; this run has no priced spend yet.'));
}

// Take the run's own numbers from a snapshot. `started` is the worker's clock,
// so the total does not include the browser's trip to the queue.
function codingChatStatsShow(mount, r) {
	var panel = codingChatPanel(mount);
	if (!panel.length || !r) { return; }
	var started = parseInt(r.started, 10) || 0;
	var finished = parseInt(r.finished, 10) || 0;
	if (started) { panel.data('coding_started', started); }
	if (finished) { panel.data('coding_finished', finished); }
	if (r.state === 'finished' || r.state === 'failed') {
		if (!finished) { panel.data('coding_finished', Date.now()); }
	}
	else if (r.state === 'active' || r.state === 'thinking' || r.state === 'queued' || r.state === 'subagents' || r.state === 'awaiting_approval') {
		// a fresh run is not finished, whatever an older snapshot said
		panel.removeData('coding_finished');
	}
	if (r.tokens_in !== undefined) { panel.data('coding_tokens_in', parseInt(r.tokens_in, 10) || 0); }
	if (r.tokens_out !== undefined) { panel.data('coding_tokens_out', parseInt(r.tokens_out, 10) || 0); }
	if (r.conversation_tokens_in !== undefined) { panel.data('coding_conversation_tokens_in', parseInt(r.conversation_tokens_in, 10) || 0); }
	if (r.conversation_tokens_out !== undefined) { panel.data('coding_conversation_tokens_out', parseInt(r.conversation_tokens_out, 10) || 0); }
	if (r.tokens_cached !== undefined) { panel.data('coding_tokens_cached', parseInt(r.tokens_cached, 10) || 0); }
	if (r.cache_rate !== undefined) { panel.data('coding_cache_rate', parseInt(r.cache_rate, 10) || 0); }
	if (r.model_ms !== undefined) { panel.data('coding_model_ms', parseInt(r.model_ms, 10) || 0); }
	// A push frame does not carry the wait (it is a build fact, not a step), so
	// only a snapshot that names it may move it; a push must not clear a line
	// the poll has already drawn.
	if (r.restart_waiting !== undefined) { panel.data('coding_restart_waiting', r.restart_waiting ? 1 : 0); }
	if (r.cost_text !== undefined) { panel.data('coding_cost_text', r.cost_text ? String(r.cost_text) : ''); }
	if (r.cost !== undefined) { panel.data('coding_cost', parseFloat(r.cost) || 0); }
	if (r.cost_currency !== undefined) { panel.data('coding_cost_currency', r.cost_currency || ''); }
	if (r.run_cost_text !== undefined) { panel.data('coding_run_cost_text', r.run_cost_text ? String(r.run_cost_text) : ''); }
	if (r.run_cost !== undefined) { panel.data('coding_run_cost', parseFloat(r.run_cost) || 0); }
	if (r.run_cost_currency !== undefined) { panel.data('coding_run_cost_currency', r.run_cost_currency || ''); }
	codingChatStatsPaint(panel);
}

// A new ask starts the clock at once, before the queue answers; the worker's
// own `started` replaces it on the first snapshot.
function codingChatStatsBegin(mount) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	panel.data('coding_started', Date.now())
		.removeData('coding_finished')
		.removeData('coding_restart_waiting')
		.data('coding_tokens_in', 0)
		.data('coding_tokens_out', 0)
		.data('coding_model_ms', 0);
	codingChatStatsPaint(panel);
}

function codingChatStatsReset(mount) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	panel.removeData('coding_started')
		.removeData('coding_finished')
		.removeData('coding_restart_waiting')
		.removeData('coding_cost_text')
		.removeData('coding_cost')
		.removeData('coding_cost_currency')
		.removeData('coding_run_cost_text')
		.removeData('coding_run_cost')
		.removeData('coding_run_cost_currency')
		.removeData('coding_conversation_tokens_in')
		.removeData('coding_conversation_tokens_out')
		.data('coding_tokens_in', 0)
		.data('coding_tokens_out', 0)
		.data('coding_model_ms', 0);
	codingChatStatsPaint(panel);
}

// The snapshots arrive on their own pace; the clocks must still move between
// them. One tick for every panel (each keeps its own start): the total elapsed
// above the composer and the current step's time in the live line.
setInterval(function () {
	$('.coding_chat').each(function () {
		var panel = $(this);
		if (panel.data('coding_started') || panel.data('coding_finished')) { codingChatStatsPaint(panel); }
		var line = panel.find('.coding_chat_now').first();
		if (line.length && line.data('coding_now_acting')) {
			var since = parseInt(line.data('coding_now_since'), 10) || 0;
			codingChatWrite(line.find('.coding_chat_now_ms').first(),
				since ? codingChatDuration(Date.now() - since) : '');
		}
		panel.find('.coding_chat_subagent_elapsed[data-live="1"]').each(function () {
			var started = parseInt($(this).attr('data-start'), 10) || 0;
			if (started > 0) { codingChatWrite($(this), codingChatDuration(Math.max(0, Date.now() - started))); }
		});
	});
}, 1000);

// ---- a windowed log ---------------------------------------------------------
// A long thread must not become a long document. The log keeps a window of the
// newest nodes in the DOM; the older ones are kept as their escaped HTML and
// come back a batch at a time with "Show earlier". The window is what the eye
// sees; the full run stays on the server (and in the transcript) either way.
var coding_chat_window = 220;
var coding_chat_trim_batch = 60;
var coding_chat_min_nodes = 40;
var coding_chat_text_budget = 160000;
var coding_step_uid = 0;

// The log remembers whether the reader is at its live end. Scroll events carry
// intent - a person scrolled up, or a programmatic follow reached the foot -
// while content growth fires no scroll, so one tall streamed chunk can no
// longer read as "scrolled away" and disengage follow. A fresh log is undefined,
// which counts as following.
function codingChatFollowNode(node) {
	if (node && node.codingPinned !== false) { node.scrollTop = node.scrollHeight; }
}
document.addEventListener('scroll', function (e) {
	var t = e.target;
	if (!t || t.nodeType !== 1 || !t.classList || !t.classList.contains('coding_chat_log')) { return; }
	t.codingPinned = codingChatAtBottom($(t));
}, true);

// Near the live end, where new work is appended, so the window can follow it.
function codingChatAtBottom(log) {
	var node = log && log[0];
	if (!node) { return true; }
	return (node.scrollHeight - node.scrollTop - node.clientHeight) < 120;
}

// A fold's label survives a trip through outerHTML (the window trim) because it
// is also an attribute. jQuery data alone was lost when a node was re-inserted.
function codingChatLabel(el) {
	var label = el.data('coding_label');
	if (label === undefined || label === null || label === '') {
		label = el.attr('data-coding-label');
		if (label === undefined || label === null) { label = el.text().replace(/^[▸▾]\s*/, ''); }
		el.data('coding_label', label).attr('data-coding-label', label);
	}
	return label || '';
}

function codingChatTrim(mount) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	// The "Show earlier" control lives at the top and must not be trimmed away.
	var nodes = log.children().not('.coding_chat_earlier');
	if (nodes.length <= coding_chat_min_nodes) { return; }
	var remove = 0;
	if (nodes.length > coding_chat_window) {
		remove = nodes.length - coding_chat_window;
		if (remove < coding_chat_trim_batch) { remove = coding_chat_trim_batch; }
	}
	// A node count does not say how much the log has to lay out: each step's
	// thinking is up to 4 KB of wrapped text under its fold. While following the
	// live end, cap the rendered characters too - but not above someone reading
	// history, where taking the oldest away would move the page under them. The
	// scan runs at most a few times a second: a snapshot calls this once per
	// renderer below.
	var now = Date.now();
	var last = parseInt(panel.data('coding_trim_at'), 10) || 0;
	if (now - last >= 400) {
		panel.data('coding_trim_at', now);
		if (codingChatAtBottom(log)) {
			var chars = 0;
			var keep = 0;
			for (var i = nodes.length - 1; i >= 0; i--) {
				chars += (nodes[i].textContent || '').length;
				keep++;
				if (chars >= coding_chat_text_budget) { break; }
			}
			if (chars >= coding_chat_text_budget) {
				remove = Math.max(remove, nodes.length - keep);
			}
		}
	}
	if (remove > nodes.length - coding_chat_min_nodes) { remove = nodes.length - coding_chat_min_nodes; }
	if (remove <= 0) { return; }
	var trimmed = panel.data('coding_trimmed_html') || [];
	nodes.slice(0, remove).each(function () {
		trimmed.push(this.outerHTML);
		$(this).remove();
	});
	panel.data('coding_trimmed_html', trimmed);
	codingChatEarlierShow(panel);
}

function codingChatEarlierShow(panel) {
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	var trimmed = panel.data('coding_trimmed_html') || [];
	var button = log.find('.coding_chat_earlier').first();
	if (!trimmed.length) { button.remove(); return; }
	if (button.length) { return; }
	button = $('<div class="coding_chat_earlier" style="text-align:center;margin:4px 0;"></div>');
	button.append($('<button type="button" class="coding_chat_earlier_button button" style="padding:3px 10px;border-radius:7px;border:1px solid var(--line);background:var(--panel);color:var(--ink-muted);font-family:inherit;font-size:12px;cursor:var(--jawnos-cursor-pointer, pointer);"></button>')
		.text(codingT('Show earlier')));
	log.prepend(button);
}

function codingChatEarlier(mount) {
	var panel = codingChatPanel(mount);
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	var trimmed = panel.data('coding_trimmed_html') || [];
	if (!trimmed.length) { return; }
	var take = trimmed.splice(Math.max(0, trimmed.length - coding_chat_trim_batch), coding_chat_trim_batch);
	var holder = $('<div></div>');
	// The strings were built through .text() and jQuery's escaping; re-inserting
	// them is the same safe markup the renderers produced.
	holder.html(take.join(''));
	var button = log.find('.coding_chat_earlier').first();
	var node = log[0];
	var before = node ? node.scrollHeight : 0;
	if (button.length) { button.after(holder.children()); }
	else { log.prepend(holder.children()); }
	panel.data('coding_trimmed_html', trimmed);
	codingChatEarlierShow(panel);
	if (node) { node.scrollTop = node.scrollTop + (node.scrollHeight - before); }
}

$(document).on('click', '.coding_chat_earlier_button', function () {
	codingChatEarlier($(this).closest('.coding_chat').attr('mount'));
});

// One step's reasoning: its own frame, open with the log - the thinking is part
// of the work - and a step with no reasoning draws nothing. The frame scrolls
// the thinking rather than growing the whole log, and its header folds it away.
// The text is always set with .text(), never .html().
function codingChatThoughtShow(mount, reasoning, container) {
	var why = (typeof reasoning === 'string') ? $.trim(reasoning) : '';
	if (!why) { return; }
	var log = codingChatPanel(mount).find('.coding_chat_log');
	if (!log.length) { return; }
	var target = (container && container.length) ? container : log;
	var label = codingT('thinking');
	// Plain flowing text, not a card: the whole thought scrolls with the log.
	var frame = $('<div class="coding_chat_thought_frame" style="margin:3px 0;"></div>');
	var head = $('<div class="coding_chat_thought_head" style="display:flex;align-items:baseline;gap:6px;"></div>');
	head.append($('<span class="coding_chat_thought_toggle" role="button" tabindex="0" aria-expanded="true" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:11px;opacity:.6;"></span>')
		.text('▾ ' + label).data('coding_label', label).attr('data-coding-label', label));
	var body = $('<div class="coding_chat_thought" style="white-space:pre-wrap;overflow-wrap:break-word;font-size:12px;opacity:.8;margin:2px 0 0;"></div>').text(why);
	frame.append(head).append(body);
	target.append(frame);
	if (target === log && typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

$(document).on('click', '.coding_chat_thought_toggle', function () {
	var frame = $(this).closest('.coding_chat_thought_frame');
	var box = frame.find('.coding_chat_thought').first();
	var open = !box.is(':visible');
	box.toggle(open);
	$(this).attr('aria-expanded', open ? 'true' : 'false')
		.text((open ? '▾ ' : '▸ ') + (codingChatLabel($(this)) || codingT('thinking')));
});
$(document).on('keydown', '.coding_chat_thought_toggle', function (e) {
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $(this).trigger('click'); }
});

// A delegated step: what the agent handed to a subagent and what came back. Its
// own frame, closed until it is clicked so the chat still reads as one column;
// opening it shows the child steps, each child's own folded reasoning, and the
// final answer (or the error), scrolling inside the frame. This is the Zed
// shape: one summary frame, everything under it collapsible. Every piece of
// content is set with .text().
function codingChatSubagentShow(mount, sub, container) {
	var log = codingChatPanel(mount).find('.coding_chat_log');
	if (!log.length || !sub || typeof sub !== 'object') { return; }
	var target = (container && container.length) ? container : log;
	var task = $.trim(String(sub.task == null ? '' : sub.task));
	if (task.length > 60) { task = task.slice(0, 60) + '…'; }
	var name = $.trim(String(sub.name == null ? '' : sub.name));
	if (!name) { name = task; }
	if (name.length > 60) { name = name.slice(0, 60) + '…'; }
	var label = codingT('subagent') + ': ' + (name || task);
	var model = $.trim(String(sub.model == null ? '' : sub.model));
	var ms = parseInt(sub.ms, 10);
	if (isNaN(ms)) { ms = parseInt(sub.model_ms, 10); }
	var frame = $('<div class="coding_chat_subagent_frame" style="margin:5px 0;border:1px solid var(--line);border-radius:7px;background:rgba(0,0,0,.025);padding:4px 8px;"></div>');
	var head = $('<div class="coding_chat_subagent_frame_head" style="display:flex;align-items:baseline;gap:6px;flex-wrap:wrap;"></div>');
	head.append($('<span class="coding_chat_subagent_toggle" role="button" tabindex="0" aria-expanded="false" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:11px;opacity:.65;"></span>')
		.text('▸ ' + label).data('coding_label', label).attr('data-coding-label', label));
	if (model) { head.append($('<span class="coding_chat_subagent_model" style="font-size:11px;opacity:.55;"></span>').text(model)); }
	if (!isNaN(ms) && ms >= 0) { head.append($('<span class="coding_chat_subagent_elapsed" style="font-size:11px;opacity:.55;font-variant-numeric:tabular-nums;white-space:nowrap;"></span>').text(codingChatDuration(ms))); }
	var box = $('<div class="coding_chat_subagent" style="display:none;overflow-wrap:break-word;font-size:12px;opacity:.85;max-height:300px;overflow:auto;margin:4px 0 0;"></div>');
	var children = Array.isArray(sub.steps) ? sub.steps : [];
	children.forEach(function (child) {
		var a = (child && child.action) || {};
		var obs = codingChatBrief(child && child.observation);
		box.append($('<div class="coding_chat_subagent_step" style="margin:1px 0;"></div>').text(codingChatLine(a) + (obs ? (' → ' + obs) : '')));
		var why = (child && typeof child.reasoning === 'string') ? $.trim(child.reasoning) : '';
		if (why) {
			var whyLabel = codingT('thinking');
			box.append($('<span class="coding_chat_subagent_why_toggle" role="button" tabindex="0" aria-expanded="false" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:11px;opacity:.5;margin-left:6px;"></span>')
				.text('▸ ' + whyLabel).data('coding_label', whyLabel).attr('data-coding-label', whyLabel));
			box.append($('<div class="coding_chat_subagent_why" style="display:none;white-space:pre-wrap;overflow-wrap:break-word;font-size:12px;opacity:.7;max-height:140px;overflow:auto;border-left:2px solid var(--line);padding:2px 6px;margin:2px 0 4px;"></div>').text(why));
		}
	});
	var end = String(sub.error || sub.final || '');
	if (end) {
		box.append($('<div style="margin:3px 0 0;opacity:.75;font-style:italic;"></div>').text(end));
	}
	frame.append(head).append(box);
	codingChatFrameWays(frame, head, box);
	target.append(frame);
	if (target === log && typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

$(document).on('click', '.coding_chat_subagent_toggle', function () {
	var frame = $(this).closest('.coding_chat_subagent_frame');
	var box = frame.find('.coding_chat_subagent').first();
	var open = !box.is(':visible');
	box.toggle(open);
	codingChatFrameSync(frame);
	$(this).attr('aria-expanded', open ? 'true' : 'false')
		.text((open ? '▾ ' : '▸ ') + (codingChatLabel($(this)) || ''));
});
$(document).on('keydown', '.coding_chat_subagent_toggle', function (e) {
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $(this).trigger('click'); }
});

// The full record behind one step: the tool's whole answer and the action the
// model sent (a write's whole content included). The one-line summary stays in
// the log; this is built only when a person opens it, so a large write costs
// nothing until it is asked for. Everything is set with .text().
function codingChatStepDetailText(step) {
	var s = (step && typeof step === 'object') ? step : {};
	var parts = [];
	var obs = String(s.observation == null ? '' : s.observation);
	if (obs) { parts.push(obs); }
	var a = s.action;
	if (a && typeof a === 'object') {
		var copy = {};
		Object.keys(a).forEach(function (k) { copy[k] = a[k]; });
		try { parts.push(JSON.stringify(copy, null, 2)); }
		catch (e) { /* an action that cannot be shown still shows its observation */ }
	}
	return parts.join('\n\n');
}

// A step is one closed line with its full answer folded underneath. Opening it
// shows the observation and the action exactly as the model sent them, so the
// person can read all the data without the log becoming a wall of text.
function codingChatStepToggle(line) {
	var wrap = line.closest('.coding_chat_step');
	var detail = wrap.find('.coding_chat_step_detail').first();
	if (!detail.length) { return; }
	var open = !detail.is(':visible');
	if (open && !detail.data('coding_built')) {
		var step = wrap.data('coding_step');
		if (!step) {
			var panel = wrap.closest('.coding_chat');
			var map = panel.data('coding_steps') || {};
			step = map[wrap.attr('data-coding-step-id') || ''];
		}
		detail.text(codingChatStepDetailText(step));
		detail.data('coding_built', 1);
	}
	detail.toggle(open);
	line.attr('aria-expanded', open ? 'true' : 'false')
		.text((open ? '▾ ' : '▸ ') + (codingChatLabel(line) || ''));
	var node = wrap.closest('.coding_chat_log')[0];
	if (open && node) { node.scrollTop = node.scrollHeight; }
}

$(document).on('click', '.coding_chat_step_line', function () { codingChatStepToggle($(this)); });
$(document).on('keydown', '.coding_chat_step_line', function (e) {
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); codingChatStepToggle($(this)); }
});

// The public result URLs of a web_search or web_fetch step. The observation is
// the model's own text; this reads the same shape defensively so the log can
// offer Open result buttons without trusting the content or changing the record.
function codingChatOpenResults(step) {
	var s = (step && typeof step === 'object') ? step : {};
	var a = (s.action && typeof s.action === 'object') ? s.action : {};
	var act = a.action || '';
	var obs = String(s.observation == null ? '' : s.observation);
	var out = [], seen = {};
	function add(url, label) {
		url = String(url || '').trim();
		if (!/^https?:\/\//i.test(url) || Object.prototype.hasOwnProperty.call(seen, url)) { return; }
		seen[url] = true;
		out.push({ url: url, title: String(label || url) });
	}
	if (act === 'web_fetch') {
		var m = obs.match(/^URL:\s*(https?:\/\/\S+)/m);
		var t = obs.match(/^TITLE:\s*(.+)$/m);
		add(m ? m[1] : (a.url || ''), t ? $.trim(t[1]) : (a.url || ''));
	}
	else if (act === 'web_search') {
		var lines = obs.split(/\r?\n/);
		for (var i = 0; i < lines.length; i++) {
			var mm = lines[i].match(/^\s{2}(https?:\/\/\S+)\s*$/);
			if (!mm) { continue; }
			var title = (lines[i - 1] || '').replace(/^\s*\[[^\]]+\]\s*/, '');
			add(mm[1], $.trim(title) || mm[1]);
		}
	}
	return out;
}

function codingChatOpenResult(url) {
	if (typeof url !== 'string' || !/^https?:\/\//i.test(url)) { return; }
	if (typeof internetLaunch === 'function') { internetLaunch(url, 'browse', '', ''); return; }
	window.open(url, '_blank', 'noopener');
}

$(document).on('click', '.coding_chat_open_result', function (e) {
	e.preventDefault();
	e.stopPropagation();
	codingChatOpenResult($(this).attr('data-url') || '');
});

// The index's step renderer. Each tool call is its own frame - the Zed shape:
// a titled container that opens onto the whole answer, holding its reasoning
// and any delegated card, with how long it took at the foot. One group is one
// step, so the window trims a whole frame and its folds together, never half a
// step. The id is what the lazily built detail reads after a trim.
codingChatStepsShow = function (mount, steps) {
	var panel = codingChatPanel(mount);
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	var store = panel.data('coding_steps') || {};
	(steps || []).forEach(function (s) {
		var a = s.action || {};
		var obs = codingChatBrief(s.observation);
		var summary = codingChatLine(a) + (obs ? (' → ' + obs) : '');
		var group = $('<div class="coding_chat_step_group"></div>');
		// A plain line and its fold, not a card: only subagent cards keep a
		// container. The time a command took rides at the end of its own line.
		var wrap = $('<div class="coding_chat_step" style="margin:2px 0;"></div>').data('coding_step', s);
		var id = 's' + (++coding_step_uid);
		store[id] = s;
		wrap.attr('data-coding-step-id', id);
		var head = $('<div class="coding_chat_step_head" style="display:flex;align-items:baseline;gap:6px;"></div>');
		head.append($('<span class="chat_step coding_chat_step_line" role="button" tabindex="0" aria-expanded="false" style="flex:1;min-width:0;cursor:var(--jawnos-cursor-pointer, pointer);overflow-wrap:break-word;font-style:normal;opacity:.9;font-size:12px;"></span>')
			.text('▸ ' + summary).data('coding_label', summary).attr('data-coding-label', summary));
		var ms = parseInt(s.ms, 10);
		if (!isNaN(ms) && ms >= 0) {
			head.append($('<span class="coding_chat_step_ms" style="font-size:11px;opacity:.5;font-variant-numeric:tabular-nums;white-space:nowrap;"></span>').text(codingChatDuration(ms)));
		}
		wrap.append(head);
		var results = codingChatOpenResults(s);
		if (results.length) {
			var actions = $('<div class="coding_chat_step_actions" style="display:flex;flex-wrap:wrap;gap:4px;margin-top:4px;"></div>');
			results.forEach(function (r, i) {
				var label = codingT(results.length > 1 ? 'Open result {0}' : 'Open result', i + 1);
				actions.append($('<button type="button" class="coding_chat_open_result"></button>')
					.attr('data-url', r.url)
					.attr('title', r.title || r.url)
					.attr('aria-label', label + (r.title ? ': ' + r.title : ''))
					.attr('style', 'font-size:11px;padding:2px 7px;border:1px solid var(--line);border-radius:5px;background:transparent;color:inherit;cursor:var(--jawnos-cursor-pointer, pointer);')
					.text(label));
			});
			wrap.append(actions);
		}
		wrap.append($('<div class="coding_chat_step_detail" style="display:none;text-align:left;white-space:pre-wrap;overflow-wrap:break-word;font-family:monospace;font-size:12px;max-height:260px;overflow:auto;margin:2px 0 4px 12px;"></div>'));
		// The thinking that chose this tool comes first, then the tool, then any
		// delegated card; the group keeps them together through a window trim.
		codingChatThoughtShow(mount, s.reasoning, group);
		group.append(wrap);
		if (s.subagent && typeof s.subagent === 'object') { codingChatSubagentShow(mount, s.subagent, group); }
		log.append(group);
	});
	panel.data('coding_steps', store);
	log.scrollTop(log[0].scrollHeight);
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
};

// The live line at the foot of the log: what the run is doing now. Created once,
// updated in place, moved back to the end whenever a step is appended, and taken
// away the moment the snapshot carries no current state.
function codingChatNow(mount, current) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	var c = (current && typeof current === 'object') ? current : {};
	var state = c.state || '';
	var text = '';
	if (state === 'thinking') { text = codingT('Thinking…'); }
	else if (state === 'acting') { text = codingT('Running {0}…', codingChatLine(c.action || {})); }
	else if (state === 'subagents') {
		var total = parseInt(c.total, 10) || 0;
		var done = parseInt(c.done, 10) || 0;
		text = codingT('subagents_running') + (total ? ' ' + done + '/' + total : '');
	}
	var acting = (state === 'acting');
	var since = parseInt(c.at, 10) || 0;
	var line = log.find('.coding_chat_now').first();
	if (!text) { line.remove(); return; }
	var node = log[0];
	var scroll = false;
	if (!line.length) {
		// A tool call in flight is the same plain line it becomes when it
		// lands, with the running clock beside it. Thinking and delegating stay
		// the quiet centred line.
		line = $('<div class="coding_chat_now"></div>');
		line.append($('<div class="coding_chat_now_head" style="overflow-wrap:break-word;flex:1;min-width:0;"></div>'));
		line.append($('<div class="coding_chat_now_ms" style="text-align:right;font-size:11px;opacity:.5;margin-top:1px;font-variant-numeric:tabular-nums;white-space:nowrap;"></div>'));
		log.append(line);
		scroll = true;
	}
	else if (line.next().length) {
		// a step appended below it leaves the live line above: bring it back down
		log.append(line);
		scroll = true;
	}
	var wasActing = line.data('coding_now_acting');
	if (wasActing === undefined || wasActing !== acting) {
		line.css(acting ? {
			margin: '2px 0', border: '0', borderRadius: '0',
			background: 'transparent', padding: '0', textAlign: 'left',
			display: 'flex', alignItems: 'baseline', justifyContent: 'flex-start', gap: '6px',
			fontSize: '12px', opacity: '.9', fontStyle: 'normal'
		} : {
			margin: '4px 0', border: '0', borderRadius: '0', background: 'transparent',
			padding: '0', display: 'block', textAlign: 'center', fontSize: '12px', opacity: '.6', fontStyle: 'italic'
		});
		line.find('.coding_chat_now_ms').first().css('display', acting ? '' : 'none');
		line.data('coding_now_acting', acting);
	}
	line.data('coding_now_text', text).data('coding_now_since', since);
	codingChatWrite(line.find('.coding_chat_now_head').first(), text);
	codingChatWrite(line.find('.coding_chat_now_ms').first(),
		acting && since ? codingChatDuration(Date.now() - since) : '');
	if (node && !scroll) { scroll = node.codingPinned !== false; }
	if (scroll && node) { node.scrollTop = node.scrollHeight; }
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

// The live line's words. Reading them from `data` lets the one-second tick
// refresh the head without another snapshot; the foot's clock is its own.
function codingChatNowText(line) {
	return line.data('coding_now_text') || '';
}

// The partial model output of the turn in flight: its reasoning in a frame that
// starts open - the thinking is part of the work - above the raw partial answer
// in a monospace-ish block. Closing the toggle is per turn and remembered while
// the turn streams. Either half may be absent; with neither (or once the run has
// settled) the block comes away. It sits at the very foot of the log, below the
// Thinking/Running line.
function codingChatLive(mount, current) {
	var log = codingChatPanel(mount).find('.coding_chat_log');
	if (!log.length) { return; }
	var c = (current && typeof current === 'object') ? current : {};
	var why = (typeof c.live_reasoning === 'string') ? c.live_reasoning : '';
	var said = (typeof c.live_text === 'string') ? c.live_text : '';
	var block = log.find('.coding_chat_live').first();
	if (!why && !said) { block.remove(); return; }
	if (!block.length) {
		block = $('<div class="coding_chat_live" style="margin:4px 0 0;"></div>');
		var label = codingT('thinking');
		var whyFrame = $('<div class="coding_chat_live_reasoning_frame" style="margin:0 0 2px;"></div>');
		var whyHead = $('<div class="coding_chat_live_reasoning_head" style="display:flex;align-items:baseline;gap:6px;"></div>');
		whyHead.append($('<span class="coding_chat_live_reasoning_toggle" role="button" tabindex="0" aria-expanded="true" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:11px;opacity:.6;display:block;"></span>')
			.text('▾ ' + label).data('coding_label', label).attr('data-coding-label', label));
		var whyBody = $('<div class="coding_chat_live_reasoning" style="white-space:pre-wrap;overflow-wrap:break-word;font-size:12px;opacity:.75;margin:2px 0 0;"></div>');
		whyFrame.append(whyHead).append(whyBody);
		block.append(whyFrame);
		block.append($('<div class="coding_chat_live_text" style="white-space:pre-wrap;overflow-wrap:break-word;font-family:monospace;font-size:12px;margin:2px 0 0;"></div>'));
		log.append(block);
	}
	var whyFrameEl = block.find('.coding_chat_live_reasoning_frame').first();
	var whyToggle = block.find('.coding_chat_live_reasoning_toggle').first();
	var whyEl = block.find('.coding_chat_live_reasoning').first();
	var saidEl = block.find('.coding_chat_live_text').first();
	// splice: the answer and the thinking grow by a tail between snapshots, so
	// only the new suffix is written (and an inner scroll keeps its place)
	codingChatWrite(whyEl, why);
	codingChatWrite(saidEl, said);
	// open until a person closes it: the thinking is part of the turn
	var whyOpen = block.data('coding_live_reasoning_open');
	if (whyOpen === undefined) { whyOpen = true; }
	whyOpen = !!whyOpen;
	// touch the style only when a half appeared, went, or was folded: these
	// values do not move between snapshots, and a write here dirties layout
	var flags = block.data('coding_live_flags') || {};
	var whyShown = !!why;
	var openShown = !!(why && whyOpen);
	if (flags.why !== whyShown) {
		whyFrameEl.css('display', why ? '' : 'none');
		whyToggle.css('display', why ? 'block' : 'none');
		flags.why = whyShown;
	}
	if (flags.open !== openShown) {
		whyEl.css('display', openShown ? '' : 'none');
		flags.open = openShown;
	}
	if (flags.said !== !!said) {
		saidEl.css('display', said ? '' : 'none');
		flags.said = !!said;
	}
	block.data('coding_live_flags', flags);
	codingChatWrite(whyToggle, (whyOpen ? '▾ ' : '▸ ') + (codingChatLabel(whyToggle) || codingT('thinking')));
	if (whyToggle.attr('aria-expanded') !== (openShown ? 'true' : 'false')) {
		whyToggle.attr('aria-expanded', openShown ? 'true' : 'false');
	}
	// a step appended below it leaves the live block above: bring it back down
	if (block.next().length) { log.append(block); }
	var node = log[0];
	codingChatFollowNode(node);
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

$(document).on('click', '.coding_chat_live_reasoning_toggle', function () {
	var block = $(this).closest('.coding_chat_live');
	var was = block.data('coding_live_reasoning_open');
	if (was === undefined) { was = true; }
	var open = !was;
	block.data('coding_live_reasoning_open', open);
	block.find('.coding_chat_live_reasoning').first().toggle(open);
	$(this).attr('aria-expanded', open ? 'true' : 'false')
		.text((open ? '▾ ' : '▸ ') + (codingChatLabel($(this)) || codingT('thinking')));
});
$(document).on('keydown', '.coding_chat_live_reasoning_toggle', function (e) {
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $(this).trigger('click'); }
});

// The elapsed-time label for one subagent card: a finished child's recorded
// time, or a live child's clock that the one-second tick moves. An empty
// span when the child has neither, so an older run draws no false 0s.
function codingChatSubagentElapsedSpan(kid, active) {
	kid = kid || {};
	var ms = parseInt(kid.ms, 10);
	var started = parseInt(kid.started, 10) || 0;
	var live = false;
	var text = '';
	if (!isNaN(ms) && ms >= 0) { text = codingChatDuration(ms); }
	else if (active && started > 0) { text = codingChatDuration(Math.max(0, Date.now() - started)); live = true; }
	if (!text) { return $(); }
	var span = $('<span class="coding_chat_subagent_elapsed" style="font-size:11px;opacity:.55;font-variant-numeric:tabular-nums;white-space:nowrap;"></span>').text(text);
	if (live) { span.attr('data-start', String(started)).attr('data-live', '1'); }
	return span;
}

// The children a batch of subagents has already finished, under the live line: the
// task each was given and what it said back, so a run that spends a while
// delegating shows its work as it lands rather than only a count. A child that
// is still working also carries a compact live block: what it is doing now, its
// latest reasoning (dim and collapsible), and its one-line steps. One block per
// panel, its rows rebuilt when the list moves, and taken away the moment the batch
// is over (or no child has finished yet). The server has already trimmed and
// capped both strings, so nothing here truncates them again.
function codingChatSubagents(mount, current) {
	var log = codingChatPanel(mount).find('.coding_chat_log');
	if (!log.length) { return; }
	var c = (current && typeof current === 'object') ? current : {};
	var kids = (c.state === 'subagents' && Array.isArray(c.children)) ? c.children : [];
	var block = log.find('.coding_chat_subagents').first();
	if (!kids.length) { block.remove(); return; }
	if (!block.length) {
		block = $('<div class="coding_chat_subagents" style="margin:4px 0 0;font-size:12px;opacity:.7;"></div>');
		log.append(block);
	}
	// Which child rows the person opened, and how tall each one is. The rows are
	// rebuilt as a batch moves, so both live on the block rather than on a row
	// that is replaced.
	var open = block.data('coding_subagents_open') || {};
	var frame_states = block.data('coding_subagents_frame_states') || {};
	block.find('.coding_chat_subagent_row').each(function () {
		var slot = String($(this).attr('data-slot') || '');
		if (slot !== '') { open[slot] = $(this).find('.coding_chat_subagent_body').first().is(':visible'); }
	});
	block.data('coding_subagents_open', open);
	block.data('coding_subagents_frame_states', frame_states);
	// a cheap signature: rebuild the rows only when the list, or a child's live
	// state, reasoning or step, has moved
	var first = kids[0] || {};
	var last = kids[kids.length - 1] || {};
	var sig = kids.length + ':' + String(first.task == null ? '' : first.task) + ':'
		+ String(last.said == null ? '' : last.said) + ':' + String(last.ok == null ? '' : last.ok);
	kids.forEach(function (child, i) {
		var k = (child && typeof child === 'object') ? child : {};
		sig += ':' + i + ':' + String(k.state == null ? '' : k.state)
			+ ':' + String(k.name == null ? '' : k.name)
			+ ':' + String(k.model == null ? '' : k.model)
			+ ':' + String(k.started == null ? '' : k.started)
			+ ':' + String(k.ms == null ? '' : k.ms)
			+ ':' + String(k.reasoning == null ? '' : k.reasoning)
			+ ':' + String(k.step == null ? '' : k.step)
			+ ':' + (Array.isArray(k.steps) ? k.steps.join('|') : '');
	});
	if (block.data('coding_subagents_sig') !== sig) {
		block.data('coding_subagents_sig', sig);
		block.find('.coding_chat_subagent_row').remove();
		var stopping = block.data('coding_subagents_stopping') || {};
		block.data('coding_subagents_stopping', stopping);
		kids.forEach(function (child, i) {
			var kid = (child && typeof child === 'object') ? child : {};
			var slot = (kid.slot != null) ? String(kid.slot) : String(i);
			var isOpen = !!open[slot];
			var fstate = frame_states[slot] || (frame_states[slot] = {});
			var st = String(kid.state == null ? '' : kid.state);
			var active = (st === 'thinking' || st === 'acting');
			if (!active) { delete stopping[slot]; }
			// One collapsible frame per child, the Zed shape: a header naming the
			// thread, its model and elapsed time (with Stop while it runs), and a
			// body that opens onto the live state, folded reasoning and steps.
			var row = $('<div class="coding_chat_subagent_row" style="overflow-wrap:break-word;margin:4px 0;border:1px solid var(--line);border-radius:7px;background:rgba(0,0,0,.025);padding:4px 8px;"></div>').attr('data-slot', slot);
			var head = $('<div class="coding_chat_subagent_head" role="button" tabindex="0" style="display:flex;flex-wrap:wrap;align-items:baseline;gap:6px;cursor:var(--jawnos-cursor-pointer, pointer);"></div>')
				.attr('aria-expanded', isOpen ? 'true' : 'false');
			head.append($('<span class="coding_chat_subagent_chev" style="opacity:.5;"></span>').text(isOpen ? '▾' : '▸'));
			var kidName = String(kid.name == null ? '' : kid.name);
			var taskText = String(kid.task == null ? '' : kid.task);
			if (!kidName) { kidName = taskText || ('subagent ' + (i + 1)); }
			head.append($('<span class="coding_chat_subagent_task"></span>').text(kidName));
			if (taskText && taskText !== kidName) {
				head.append($('<span class="coding_chat_subagent_task_note" style="font-size:11px;opacity:.55;"></span>').text(taskText));
			}
			var kidModel = String(kid.model == null ? '' : kid.model);
			if (kidModel) {
				head.append($('<span class="coding_chat_subagent_model" style="font-size:11px;opacity:.55;"></span>').text(kidModel));
			}
			head.append(codingChatSubagentElapsedSpan(kid, active));
			if (active) {
				var stop = $('<button type="button" class="coding_chat_subagent_stop hover" hint="Stop this subagent" style="font:inherit;font-size:11px;padding:1px 6px;border-radius:5px;border:1px solid var(--line);background:transparent;color:inherit;opacity:.75;cursor:var(--jawnos-cursor-pointer, pointer);"></button>')
					.attr('data-slot', slot);
				if (stopping[slot]) { stop.text(codingT('stopping…')).prop('disabled', true); }
				else { stop.text(codingT('stop')); }
				head.append(stop);
			}
			head.append($('<span class="coding_chat_subagent_arrow" style="opacity:.5;"></span>').text(' → '));
			// a child that failed says so in colour; the word itself is the server's
			var saidText = String(kid.said == null ? '' : kid.said);
			if (!saidText && active) { saidText = codingT('working…'); }
			head.append($('<span class="coding_chat_subagent_said"></span>')
				.text(saidText)
				.css('color', (kid.ok === 0 || kid.ok === '0') ? '#c33' : ''));
			var body = $('<div class="coding_chat_subagent_live coding_chat_subagent_body" style="display:' + (isOpen ? 'block' : 'none') + ';margin:4px 0 0;max-height:260px;overflow:auto;"></div>');
			// what a child is doing while it works: its state, latest reasoning and
			// one-line steps. Every piece is set with .text(), never .html().
			if (st === 'thinking' || st === 'acting') {
				var line = (st === 'acting')
					? codingT('Running {0}…', String(kid.step == null ? '' : kid.step))
					: codingT('Thinking…');
				body.append($('<div class="coding_chat_subagent_state" style="font-size:11px;opacity:.7;"></div>').text(line));
				var why = String(kid.reasoning == null ? '' : kid.reasoning);
				if (why) {
					var whyLabel = codingT('thinking');
					var toggle = $('<span class="coding_chat_subagent_why_toggle" role="button" tabindex="0" aria-expanded="false" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:11px;opacity:.5;margin-left:6px;"></span>')
						.text('▸ ' + whyLabel).data('coding_label', whyLabel).attr('data-coding-label', whyLabel);
					var whyBox = $('<div class="coding_chat_subagent_why" style="display:none;white-space:pre-wrap;overflow-wrap:break-word;font-size:12px;opacity:.7;max-height:140px;overflow:auto;border-left:2px solid var(--line);padding:2px 6px;margin:2px 0 4px;"></div>')
						.text(why);
					body.append(toggle).append(whyBox);
				}
				var steps = Array.isArray(kid.steps) ? kid.steps : [];
				steps.forEach(function (s) {
					body.append($('<div class="coding_chat_subagent_step" style="margin:1px 0;opacity:.75;"></div>')
						.text(String(s == null ? '' : s)));
				});
			}
			row.append(head).append(body);
			block.append(row);
			codingChatFrameWays(row, head, body, fstate);
		});
	}
	// a step appended below it leaves the block above: bring it back down
	if (block.next().length) { log.append(block); }
	var node = log[0];
	codingChatFollowNode(node);
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

$(document).on('click', '.coding_chat_subagent_why_toggle', function () {
	var box = $(this).next('.coding_chat_subagent_why');
	var open = !box.is(':visible');
	box.toggle(open);
	$(this).attr('aria-expanded', open ? 'true' : 'false')
		.text((open ? '▾ ' : '▸ ') + (codingChatLabel($(this)) || codingT('thinking')));
});
$(document).on('keydown', '.coding_chat_subagent_why_toggle', function (e) {
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $(this).trigger('click'); }
});

// One live child card opens and closes from its header, and the open set is kept
// on the block so a rebuild as the batch moves does not close what the person
// opened.
function codingChatSubagentRowToggle(head) {
	var row = head.closest('.coding_chat_subagent_row');
	var body = row.find('.coding_chat_subagent_body').first();
	if (!body.length) { return; }
	var open = !body.is(':visible');
	body.toggle(open);
	codingChatFrameSync(row);
	head.attr('aria-expanded', open ? 'true' : 'false');
	row.find('.coding_chat_subagent_chev').first().text(open ? '▾' : '▸');
	var block = row.closest('.coding_chat_subagents');
	var map = block.data('coding_subagents_open') || {};
	map[String(row.attr('data-slot') || '')] = open;
	block.data('coding_subagents_open', map);
}

$(document).on('click', '.coding_chat_subagent_head', function (e) {
	if ($(e.target).closest('.coding_chat_subagent_why_toggle, .coding_chat_frame_max, .coding_chat_subagent_stop').length) { return; }
	codingChatSubagentRowToggle($(this));
});
$(document).on('keydown', '.coding_chat_subagent_head', function (e) {
	if ($(e.target).closest('.coding_chat_subagent_why_toggle, .coding_chat_frame_max, .coding_chat_subagent_stop').length) { return; }
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); codingChatSubagentRowToggle($(this)); }
});

// Stop one subagent without stopping the parent run or its siblings. The server
// sets that child's own cancel flag; the row says stopping until it settles.
$(document).on('click', '.coding_chat_subagent_stop', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var button = $(this);
	var row = button.closest('.coding_chat_subagent_row');
	var block = row.closest('.coding_chat_subagents');
	var panel = button.closest('.coding_chat');
	var slot = String(row.attr('data-slot') == null ? button.attr('data-slot') || '' : row.attr('data-slot'));
	var run = parseInt(panel.data('coding_run'), 10) || 0;
	if (!panel.length || !slot.length || !run) { return; }
	var stopping = block.data('coding_subagents_stopping') || {};
	stopping[slot] = 1;
	block.data('coding_subagents_stopping', stopping);
	button.prop('disabled', true).text(codingT('stopping…'));
	$.ajax({
		url: '/manager/coding/cancel',
		type: 'POST',
		dataType: 'json',
		data: {
			id: run,
			run: run,
			slot: slot,
			conversation: panel.attr('conversation') || panel.attr('mount'),
			host: codingChatHost(panel)
		},
		success: function () {},
		error: function () {}
	});
});

// The index draws a snapshot's steps; read the same snapshot's live state after
// it, and let a settled run (or a panel a newer run has taken) keep no line.
var codingChatPollApplyCore = codingChatPollApply;
codingChatPollApply = function (mount, run, r) {
	var panel = codingChatPanel(mount);
	// A snapshot for a run this panel no longer owns draws nothing at all -
	// not the steps (the core check below), and not the live lines, stats or
	// review this wrapper adds. Owner 0 counts: it is the IDE agent pane
	// between threads, and the previous thread's next change must not pull
	// the pane back to it.
	if (panel.length && run && (parseInt(panel.data('coding_run'), 10) || 0) !== (parseInt(run, 10) || 0)) { return false; }
	// A push may already have drawn a newer snapshot than this poll asked for.
	// Draw nothing backwards: the push watchdog or the next poll catches up.
	if (panel.length && r && r.seq) {
		var seq = parseInt(r.seq, 10) || 0;
		var last = parseInt(panel.data('coding_seq'), 10) || 0;
		if (seq && last && seq < last) { return false; }
		if (seq) { panel.data('coding_seq', seq); }
	}
	var again = codingChatPollApplyCore(mount, run, r);
	if (!panel.length) { return again; }
	var owner = parseInt(panel.data('coding_run'), 10) || 0;
	if (owner && run && owner !== run) {
		// a snapshot for a run the panel has left: keep a review the newer run
		// drew, drop the one that belonged to the old
		var stale = panel.find('.coding_chat_review');
		if (stale.length && (parseInt(stale.data('coding_review_run'), 10) || 0) !== owner) { stale.remove(); }
		return again;
	}
	// the stats line moves with the same snapshot, poll or push
	if (r && (r.started !== undefined || r.tokens_in !== undefined || r.tokens_out !== undefined)) {
		codingChatStatsShow(mount, r);
	}
	var state = (r && r.state) || 'none';
	var current = again ? (r && r.current) : null;
	codingChatNow(mount, current);
	codingChatLive(mount, current);
	codingChatSubagents(mount, current);
	if (state === 'awaiting_approval') {
		// the run has stopped mid-flow and is waiting for a word: the review
		// stays up, and polling keeps going so an approve or a reject is seen
		// land without the panel needing any state of its own
		codingChatLandClear(mount);
		codingChatReviewShow(mount, run || owner, r);
		panel.data('coding_running', 1);
		codingChatRunning(panel);
		return true;
	}
	// the run moved on (or settled): the offer to commit is not this run's any more
	codingChatReviewClear(mount);
	// A settled run that left commits behind gets one more question: the branch
	// is in the worktree, not the queue. Ask it beside the log, and take it away
	// once the run is queued or a newer one owns the panel.
	codingChatLandShow(mount, run || owner, r);
	return again;
};

// The poll itself, at one second instead of the index's 1.5, with the first look
// immediate: that first look is also what puts the live line up on a reloaded
// panel, because codingChatReattach starts this poll.
// A manager restart, a sleeping peer or a version bump answers with a transport
// error, not a dead run. The run lives in the worker across a restart, so retry
// a few times before saying the agent is gone; a genuine no-run state still
// stops at once because it carries no error.
function codingChatPollRetry(mount, run, gen, why) {
	var now = codingChatPanel(mount);
	if (!now.length) { return; }
	if (now.data('coding_run') && now.data('coding_run') !== run) { return; }
	if ((parseInt(now.data('coding_poll_gen'), 10) || 0) !== gen) { return; }
	var errors = (parseInt(now.data('coding_poll_errors'), 10) || 0) + 1;
	now.data('coding_poll_errors', errors);
	// A version bump restarts the manager in about a minute; the coding worker
	// is its own process and keeps the run. Six quick retries (~48 s) declared
	// the run dead mid-restart and cleared the panel, which read as a
	// disconnection. Wait it out, say why once, and keep the last look.
	if (errors === 7) {
		codingChatAdd(mount, 'guide', codingT('The manager is not answering (a version bump restarts it in about a minute). The run keeps going in its own process; this panel will reconnect.'));
	}
	if (errors <= 40) {
		now.data('coding_poll_timer', setTimeout(function () { codingChatPoll(mount, run); }, Math.min(15000, 1000 + errors * 2000)));
		return;
	}
	codingChatAdd(mount, 'guide', why || codingT('The coding agent could not be reached. Reload to reconnect; the run keeps going in its own process.'));
	now.removeData('coding_poll_timer');
}

// A panel that gave up during a restart gets another look when the window comes
// back: the tab may have been hidden through the whole version bump.
function codingChatReconnectPanels() {
	$('.coding_chat').each(function () {
		var panel = $(this);
		var run = parseInt(panel.data('coding_run'), 10) || 0;
		if (!run || !(parseInt(panel.data('coding_poll_errors'), 10) || 0)) { return; }
		panel.data('coding_poll_errors', 0);
		codingChatPoll(panel, run);
	});
}
$(document).on('visibilitychange', function () {
	if (document.visibilityState === 'visible') { codingChatReconnectPanels(); }
});
$(window).on('focus', codingChatReconnectPanels);

codingChatPoll = function (mount, run) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	codingChatRunNumber(panel, run);
	// a chain for a new run starts its failure count over
	if (panel.data('coding_poll_run') !== run) {
		panel.data('coding_poll_run', run);
		panel.data('coding_poll_errors', 0);
	}
	// one poller per panel: a second one would draw every step twice
	var old = panel.data('coding_poll_timer');
	if (old) { clearTimeout(old); }
	// every explicit start begins a new chain, and a response already in flight
	// belongs to the chain it was sent under: without the stamp the push listener
	// starting a poll would leave the old one to arm a second chain beside it
	var gen = (parseInt(panel.data('coding_poll_gen'), 10) || 0) + 1;
	panel.data('coding_poll_gen', gen);
	var tick = function () {
		var p = codingChatPanel(mount);
		if (!p.length) { return; }
		$.ajax({
			url: '/manager/coding/run',
			type: 'GET',
			dataType: 'json',
			cache: false,
			data: {
				id: run,
				from: parseInt(p.data('coding_steps_shown'), 10) || 0,
				host: codingChatHost(p)
			},
			success: function (r) {
				// a peer that is restarting answers with { error } and no state:
				// that is a transient, not a finished or stale run
				if (r && r.error && !r.state) { codingChatPollRetry(mount, run, gen, r.error); return; }
				var again = codingChatPollApply(mount, run, r || {});
				var now = codingChatPanel(mount);
				if (!now.length) { return; }
				if (now.data('coding_run') && now.data('coding_run') !== run) { return; }
				// a newer chain owns the panel now: it has the timer, this one stops
				if ((parseInt(now.data('coding_poll_gen'), 10) || 0) !== gen) { return; }
				if (again) {
					now.data('coding_poll_errors', 0);
					now.data('coding_poll_timer', setTimeout(tick, 1000));
				}
				else { now.removeData('coding_poll_timer'); }
			},
			error: function () {
				codingChatPollRetry(mount, run, gen, 'The coding agent could not be reached.');
			}
		});
	};
	panel.data('coding_poll_timer', setTimeout(tick, 0));
};

// ---- a run waiting for a word about its commit --------------------------------
// Before the agent commits it stops and shows what it is about to write: the
// files and the diff, with a button either way. The block is one per panel and
// is drawn from the snapshot the poll already carries, so a reload rebuilds it
// from the same state and a run that moves on (or a newer one that owns the
// panel) takes it away.

function codingChatReviewClear(mount) {
	codingChatPanel(mount).find('.coding_chat_review').remove();
}

// ---- a settled run whose commits are not in the queue ------------------------
// The run committed and then stopped (a spent turn budget, a stop, or a done
// that forgot the landing step). The branch is still in the worktree, so the
// panel says how many commits and offers the one press that queues it. The
// press enqueues without waiting; the coordinator lands it in its own time.
function codingChatLandClear(mount) {
	codingChatPanel(mount).find('.coding_chat_land').remove();
}

function codingChatLandShow(mount, run, r) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	var mine = parseInt(panel.data('coding_run'), 10) || 0;
	var runId = parseInt(run, 10) || mine;
	if (mine && runId && mine !== runId) { return; }
	var pending = parseInt(r && r.land_pending, 10) || 0;
	var land = (r && r.land && typeof r.land === 'object') ? r.land : {};
	var queued = !!(land.queued || land.ok);
	var block = log.find('.coding_chat_land').first();
	if (!pending || queued) { block.remove(); return; }
	if (!block.length) {
		block = $('<div class="coding_chat_land" style="margin:8px 0 0;border-top:1px solid var(--line);padding-top:6px;"></div>');
		block.append($('<div class="coding_chat_land_status" style="font-size:12px;margin:0 0 4px;overflow-wrap:break-word;"></div>'));
		block.append($('<button class="coding_chat_queue button" hint="Queue the branch" style="padding:4px 10px;border-radius:6px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);font-weight:bold;"></button>').text(codingT('Queue the branch')));
		log.append(block);
	}
	block.data('coding_land_run', runId || 0);
	var word = pending === 1
		? '1 commit is in the worktree and not in the queue.'
		: String(pending) + ' commits are in the worktree and not in the queue.';
	var status = block.find('.coding_chat_land_status').first();
	if (status.text() !== word) { status.text(word); }
	if (block.next().length) { log.append(block); }
	var node = log[0];
	codingChatFollowNode(node);
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

$(document).on('click', '.coding_chat_queue', function () {
	var button = $(this);
	var panel = button.closest('.coding_chat');
	var block = button.closest('.coding_chat_land');
	if (!panel.length || !block.length) { return; }
	var run = parseInt(block.data('coding_land_run'), 10) || parseInt(panel.data('coding_run'), 10) || 0;
	if (!run) { return; }
	var status = block.find('.coding_chat_land_status').first();
	button.prop('disabled', true).css('opacity', '.6');
	status.text(codingT('Queueing the branch...'));
	$.ajax({
		url: '/manager/coding/land',
		type: 'POST',
		dataType: 'json',
		data: { id: run, host: codingChatHost(panel) },
		success: function (r) {
			if (r && r.ok) {
				status.text((codingT('Queued as landing ticket %s. The coordinator lands it; keep the worktree until then.').replace('%s', r.ticket || '?')));
				button.remove();
				return;
			}
			status.text((r && r.error) ? String(r.error) : codingT('The branch could not be queued.'));
			button.prop('disabled', false).css('opacity', '');
		},
		error: function () {
			status.text(codingT('The branch could not be queued.'));
			button.prop('disabled', false).css('opacity', '');
		}
	});
});

function codingChatReviewShow(mount, run, r) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var log = panel.find('.coding_chat_log');
	if (!log.length) { return; }
	// a snapshot for an older run must not put its diff on a newer run's panel
	var mine = parseInt(panel.data('coding_run'), 10) || 0;
	var runId = parseInt(run, 10) || mine;
	if (mine && runId && mine !== runId) { return; }
	var pending = (r && r.pending_commit && typeof r.pending_commit === 'object') ? r.pending_commit : null;
	var term = (r && r.pending_terminal && typeof r.pending_terminal === 'object'
		&& String(r.pending_terminal.command || '').length) ? r.pending_terminal : null;
	var block = log.find('.coding_chat_review').first();
	if (!pending && !term) { block.remove(); return; }
	// A commit's diff and a staged terminal command use the same offer: one
	// question, the thing itself in the box, and a yes or a no. Which one it is
	// rides on the block so the buttons say the right words.
	var kind = term ? 'terminal' : 'commit';
	var before = term
		? codingT('A command waits for your yes')
		: codingT('review_before_commit');
	var diff = term
		? String(term.command == null ? '' : term.command)
		: String(pending.diff == null ? '' : pending.diff);
	var files = (!term && Array.isArray(pending.files)) ? pending.files : [];
	var names = term
		? [String(term.host || 'local'), String(term.why || '')].filter(function (s) { return s.length; }).join(' · ')
		: files.map(function (f) { return String(f == null ? '' : f); }).join(' · ');
	if (!block.length) {
		block = $('<div class="coding_chat_review" style="margin:8px 0 0;border-top:1px solid var(--line);padding-top:6px;"></div>');
		block.append($('<div class="coding_chat_review_status" style="font-size:12px;font-weight:bold;margin:0 0 2px;"></div>'));
		block.append($('<div class="coding_chat_review_files" style="font-size:11px;opacity:.6;overflow-wrap:break-word;margin:0 0 4px;"></div>'));
		block.append($('<pre class="coding_chat_review_diff" style="max-height:240px;overflow:auto;white-space:pre-wrap;font-size:12px;background:rgba(0,0,0,.05);border-radius:5px;padding:4px 6px;margin:0 0 6px;"></pre>'));
		var row = $('<div style="display:flex;gap:6px;"></div>');
		row.append($('<button class="coding_chat_approve button" style="padding:4px 10px;border-radius:6px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);font-weight:bold;"></button>'));
		row.append($('<button class="coding_chat_reject button" style="padding:4px 10px;border-radius:6px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);"></button>'));
		block.append(row);
		log.append(block);
	}
	var kindWas = block.data('coding_review_kind');
	if (kindWas !== kind) {
		block.data('coding_review_kind', kind);
		block.removeData('coding_review_answer');
		block.find('.coding_chat_approve').text(term ? codingT('run it') : codingT('approve'));
		block.find('.coding_chat_reject').text(term ? codingT("don't run") : codingT('reject'));
		block.find('.coding_chat_approve, .coding_chat_reject').prop('disabled', false).css('opacity', '');
	}
	block.data('coding_review_run', runId || 0);
	// a second review in the same run is a new question: the old press would leave
	// both buttons dead under its word, so the review's own stamp starts it over
	var at = (term ? term.at : pending.at) == null ? '' : String(term ? term.at : pending.at);
	var was = block.data('coding_review_at');
	if (was !== undefined && was !== at) {
		block.removeData('coding_review_answer');
		block.find('.coding_chat_approve, .coding_chat_reject').prop('disabled', false).css('opacity', '');
		block.find('.coding_chat_review_status').first().text(before);
	}
	block.data('coding_review_at', at);
	// the file line also carries the word that the diff was cut, so a shortened
	// diff is not read as the whole of it
	var bits = [];
	if (names) { bits.push(names); }
	if (!term && pending.truncated) { bits.push(codingT('diff_truncated')); }
	var filesText = bits.join(' · ');
	var filesEl = block.find('.coding_chat_review_files').first();
	if (filesEl.text() !== filesText) { filesEl.text(filesText); }
	var diffEl = block.find('.coding_chat_review_diff').first();
	if (diffEl.text() !== diff) { diffEl.text(diff); }
	// a press already answered keeps its word until the run moves on
	var status = block.find('.coding_chat_review_status').first();
	if (!block.data('coding_review_answer') && status.text() !== before) {
		status.text(before);
	}
	// a step appended below it leaves the offer above: bring it back down
	if (block.next().length) { log.append(block); }
	var node = log[0];
	codingChatFollowNode(node);
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

// Both buttons go dead the moment one is pressed: the answer is on its way, and
// a second press would be a second verdict on the same commit.
function codingChatReviewAnswer(block, approved) {
	var term = block.data('coding_review_kind') === 'terminal';
	block.data('coding_review_answer', approved ? 'approved' : 'rejected');
	block.find('.coding_chat_approve, .coding_chat_reject').prop('disabled', true).css('opacity', '.55');
	block.find('.coding_chat_review_status').first()
		.text(term
			? codingT(approved ? 'Running it now…' : 'Not run')
			: codingT(approved ? 'approved_committing' : 'rejected_stopped'));
}

function codingChatReviewUndo(block, why) {
	block.removeData('coding_review_answer');
	block.find('.coding_chat_approve, .coding_chat_reject').prop('disabled', false).css('opacity', '');
	block.find('.coding_chat_review_status').first().text(why ? String(why)
		: (block.data('coding_review_kind') === 'terminal'
			? codingT('A command waits for your yes')
			: codingT('review_before_commit')));
}

function codingChatReviewPost(button, url, approved) {
	var block = button.closest('.coding_chat_review');
	var panel = button.closest('.coding_chat');
	if (!block.length || !panel.length || block.data('coding_review_answer')) { return; }
	var run = parseInt(block.data('coding_review_run'), 10) || parseInt(panel.data('coding_run'), 10) || 0;
	if (!run) { return; }
	codingChatReviewAnswer(block, approved);
	$.ajax({
		url: url,
		type: 'POST',
		dataType: 'json',
		data: { id: run, host: codingChatHost(panel) },
		success: function (r) {
			// ok:1 says the worker has it; an error puts the buttons back
			if (r && r.error) { codingChatReviewUndo(block, r.error); }
		},
		error: function () { codingChatReviewUndo(block); }
	});
}

$(document).on('click', '.coding_chat_approve', function () {
	codingChatReviewPost($(this), '/manager/coding/approve', true);
});
$(document).on('click', '.coding_chat_reject', function () {
	codingChatReviewPost($(this), '/manager/coding/reject', false);
});

// A new ask takes the panel back: what the last run was offering to commit is
// not this run's business. An empty send changes nothing. An offer still
// unanswered has to be told so first — the worker is asleep on that review and
// holds the single queue slot, so the new ask would wait behind it for minutes.
var codingChatSendCore = codingChatSend;
codingChatSend = function (mount) {
	var panel = codingChatPanel(mount);
	if ($.trim(panel.find('.coding_chat_input').val() || '')) {
		var block = panel.find('.coding_chat_review').first();
		if (block.length && !block.data('coding_review_answer')) {
			var run = parseInt(block.data('coding_review_run'), 10) || parseInt(panel.data('coding_run'), 10) || 0;
			// fire and forget: the send is the answer, so a failure needs no report
			if (run) {
				$.ajax({
					url: '/manager/coding/reject',
					type: 'POST',
					dataType: 'json',
					data: { id: run, host: codingChatHost(panel) }
				});
			}
		}
		codingChatReviewClear(mount);
		// the clock and the counts start with this ask, not with the queue's reply
		codingChatStatsBegin(mount);
	}
	return codingChatSendCore(mount);
};

// The index's reattach picks a queued or active run back up; a run waiting for
// its commit is neither, so ask for that one state again and start the poll - the
// snapshot that comes back carries the review panel and its buttons.
var codingChatReattachCore = codingChatReattach;
codingChatReattach = function (panel) {
	if (panel && panel.length) {
		var mount = panel.attr('mount');
		var conv = panel.attr('conversation') || mount;
		if (mount && conv) {
			$.ajax({
				url: '/manager/coding/run',
				type: 'GET',
				dataType: 'json',
				cache: false,
				data: { conversation: conv, host: codingChatHost(panel) },
				success: function (r) {
					var p = codingChatPanel(panel);
					if (!p.length || !r || r.state !== 'awaiting_approval') { return; }
					// switched away mid-flight: this run is another thread's now
					if ((p.attr('conversation') || p.attr('mount')) !== conv) { return; }
					var run = parseInt(r.run, 10) || parseInt(p.data('coding_run'), 10) || 0;
					if (!run) { return; }
					p.data('coding_run', run);
					p.data('coding_running', 1);
					codingChatRunning(p);
					codingChatPoll(p, run);
				}
			});
		}
	}
	return codingChatReattachCore(panel);
};

// A live run draws itself from the worker's WebSocket frames. The frame carries
// the new steps (with the index they start at), the live line and the snapshot's
// sequence, so a panel does not need a GET per second. A gap in the step
// sequence falls back to the poll; a silence of ten seconds starts it again;
// and a remote-hosted run stays on the poll, because its worker's frames are
// broadcast on the host, not this gateway.
var ide_agent_push_refresh = null;
var coding_rail_state = {};

function scheduleIdeaAgentRailRefresh() {
	if (typeof ideAgentRefresh !== 'function' || typeof ideAgentMode !== 'function') { return; }
	if (ideAgentMode() !== 'agent') { return; }
	if (ide_agent_push_refresh) { clearTimeout(ide_agent_push_refresh); }
	ide_agent_push_refresh = setTimeout(function () {
		ide_agent_push_refresh = null;
		if (typeof ideAgentRefresh === 'function' && ideAgentMode() === 'agent') { ideAgentRefresh(); }
	}, 500);
}

function codingChatPushWatch(mount, run) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var old = panel.data('coding_push_watch');
	if (old) { clearTimeout(old); }
	var tick = function () {
		var p = codingChatPanel(mount);
		if (!p.length) { return; }
		if ((parseInt(p.data('coding_run'), 10) || 0) !== run) { return; }
		if (!p.data('coding_running')) { p.removeData('coding_push_watch'); return; }
		var last = p.data('coding_last_push_at') || 0;
		if (Date.now() - last >= 10000) {
			p.removeData('coding_push_watch');
			codingChatPoll(mount, run);
			return;
		}
		p.data('coding_push_watch', setTimeout(tick, 5000));
	};
	panel.data('coding_push_watch', setTimeout(tick, 5000));
}

function codingChatPushApply(mount, run, f) {
	var panel = codingChatPanel(mount);
	if (!panel.length || !f) { return; }
	var seq = parseInt(f.coding_seq, 10) || 0;
	var last = parseInt(panel.data('coding_seq'), 10) || 0;
	if (seq && last && seq < last) { return; }
	if (seq) { panel.data('coding_seq', seq); }
	var owner = parseInt(panel.data('coding_run'), 10) || 0;
	if (owner && owner !== run) {
		var named = panel.attr('conversation') || panel.attr('mount');
		if (!f.coding_conversation || named !== String(f.coding_conversation)) { return; }
		panel.data('coding_run', run);
	} else if (!owner) {
		panel.data('coding_run', run);
	}
	// Draw only the steps this panel has not seen. A frame's start index below
	// what is drawn is a duplicate (another manager process's first frame); a
	// start above it means a frame was missed, so ask the poll for the gap.
	var start = parseInt(f.coding_step_start, 10) || 0;
	var steps = Array.isArray(f.coding_steps) ? f.coding_steps : [];
	var shown = parseInt(panel.data('coding_steps_shown'), 10) || 0;
	var gap = start > shown;
	if (gap) {
		codingChatPoll(mount, run);
	}
	else if (steps.length) {
		var skip = Math.max(0, shown - start);
		if (skip < steps.length) {
			codingChatStepsShow(mount, steps.slice(skip));
			panel.data('coding_steps_shown', start + steps.length);
		}
		else { panel.data('coding_steps_shown', Math.max(shown, start + steps.length)); }
	}
	panel.data('coding_last_push_at', Date.now());
	var pseudo = {
		run: run,
		state: f.coding_state || 'none',
		seq: seq,
		steps: [],
		current: f.coding_current || {},
		final: f.coding_final || '',
		error: f.coding_error || '',
		version: f.coding_version || '',
		calls: parseInt(f.coding_calls, 10) || 0,
		tokens_in: parseInt(f.coding_tokens_in, 10) || 0,
		tokens_out: parseInt(f.coding_tokens_out, 10) || 0,
		tokens_cached: parseInt(f.coding_tokens_cached, 10) || 0,
		cache_rate: parseInt(f.coding_cache_rate, 10) || 0,
		conversation_tokens_in: parseInt(f.coding_conversation_tokens_in, 10) || 0,
		conversation_tokens_out: parseInt(f.coding_conversation_tokens_out, 10) || 0,
		cost: parseFloat(f.coding_cost) || 0,
		cost_currency: f.coding_cost_currency || '',
		cost_text: f.coding_cost_text || '',
		run_cost: parseFloat(f.coding_run_cost) || 0,
		run_cost_currency: f.coding_run_cost_currency || '',
		run_cost_text: f.coding_run_cost_text || '',
		started: parseInt(f.coding_started, 10) || 0,
		finished: parseInt(f.coding_finished, 10) || 0,
		model_ms: parseInt(f.coding_model_ms, 10) || 0,
		batch_steps: parseInt(f.coding_steps_len, 10) || 0,
		semantic_mode: f.coding_semantic_mode || '',
		tools: f.coding_tools || null,
		diff: f.coding_diff || null,
		title: f.coding_title || '',
		pending_commit: f.coding_pending_commit || {},
		pending_terminal: f.coding_pending_terminal || {},
		access: f.coding_access || 'sandbox',
		phase: f.coding_phase || 'write',
		stop_reason: f.coding_stop_reason || '',
		land: f.coding_land || {},
		land_pending: parseInt(f.coding_land_pending, 10) || 0,
		worktree: f.coding_worktree || '',
		worker: 1
	};
	var again = codingChatPollApply(mount, run, pseudo);
	if (!gap) {
		// The push carries the work now; the 1s poll is only the fallback.
		var poll = panel.data('coding_poll_timer');
		if (poll) { clearTimeout(poll); panel.removeData('coding_poll_timer'); }
		if (again) { codingChatPushWatch(mount, run); }
		else {
			var watch = panel.data('coding_push_watch');
			if (watch) { clearTimeout(watch); panel.removeData('coding_push_watch'); }
		}
	}
}

// The worker pushes a frame after every state change (a step, a live tick, the
// approval, the verdict). Apply it in order; an older server's frame only says
// "changed", so those panels still restart their poll.
function jawnosCodingRunPushed(id, conversation, frame) {
	var run = parseInt(id, 10) || 0;
	if (!run) { return; }
	var conv = conversation ? String(conversation) : '';
	var st = frame && frame.coding_state;
	if (st) {
		var key = conv || String(run);
		if (coding_rail_state[key] !== st) {
			coding_rail_state[key] = st;
			scheduleIdeaAgentRailRefresh();
		}
	}
	$('.coding_chat').each(function () {
		var panel = $(this);
		var mount = panel.attr('mount');
		if (!mount) { return; }
		// A remote run's live frames arrive through the host relay and carry
		// coding_relay; a local frame for a remote panel is not ours to apply.
		var relayed = !!(frame && frame.coding_relay);
		if (!relayed && (codingChatHost(panel)) !== 'local') { return; }
		var mine = parseInt(panel.data('coding_run'), 10) || 0;
		var named = panel.attr('conversation') || mount;
		var byRun = mine && mine === run;
		var byConv = conv && named === conv;
		if (!byRun && !byConv) { return; }
		if (frame && (frame.coding_seq !== undefined || frame.coding_steps_len !== undefined)) {
			codingChatPushApply(mount, run, frame);
			return;
		}
		// an older server's frame only says "changed": poll at once
		if (!mine || !panel.data('coding_poll_timer')) { return; }
		if (mine !== run) {
			if (!byConv) { return; }
			panel.data('coding_run', run);
		}
		var wait = panel.data('coding_push_timer');
		if (wait) { clearTimeout(wait); }
		panel.data('coding_push_timer', setTimeout(function () {
			var p = codingChatPanel(panel);
			if (!p.length) { return; }
			p.removeData('coding_push_timer');
			if ((parseInt(p.data('coding_run'), 10) || 0) !== run) { return; }
			if (!p.data('coding_poll_timer')) { return; }
			codingChatPoll(p, run);
		}, 120));
	});
}

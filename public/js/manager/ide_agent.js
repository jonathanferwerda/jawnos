// The IDE's agent mode: a conversation rail and an inline coding chat where the
// project tree and editor sit in files mode. The chat is the same `.coding_chat`
// the other apps mount, so the Coding agent's renderers (steps, thinking,
// subagents, the answer as it arrives) are reused rather than reimplemented.
// This file is loaded with the IDE lazy chunk, after coding.js has defined those
// renderers. The host rides every call now so a later phase can proxy a run to
// the machine that owns the repo; today it is always local.

var ide_agent_timer = null;
var ide_agent_selected = null;
var ide_agent_refreshing = 0;
var ide_agent_running_states = {
	queued: 1,
	active: 1,
	thinking: 1,
	subagents: 1,
	awaiting_approval: 1
};

function ideAgentT(text) {
	return (typeof jawnosT === 'function') ? jawnosT.apply(null, arguments) : text;
}

function ideAgentPanel() {
	return $('#coding_chat_ide_agent');
}

function ideAgentMode() {
	var root = $('#ide');
	var mode = root.attr('data-ide-mode') || '';
	if (mode) { return mode; }
	return $('#ide_agent').length ? 'agent' : 'files';
}

function ideAgentStored() {
	try { return JSON.parse(sessionStorage.getItem('ide_agent_selected') || 'null'); }
	catch (e) { return null; }
}

function ideAgentRemember(selected) {
	ide_agent_selected = selected;
	try {
		if (selected && selected.name) { sessionStorage.setItem('ide_agent_selected', JSON.stringify(selected)); }
		else { sessionStorage.removeItem('ide_agent_selected'); }
	}
	catch (e) { /* remembering the row is a nicety; losing it is not an error */ }
}

function ideAgentIsRunning(state) {
	return !!ide_agent_running_states[state || ''];
}

function ideAgentWhen(ms) {
	if (!ms) { return ''; }
	try { return ideAgentT('updated {0}', new Date(ms).toLocaleString()); }
	catch (e) { return ''; }
}

// One rail row. The row is built with jQuery and .text(), so a title or a
// preview from another machine is never markup.
function ideAgentRow(agent) {
	var name = agent.name || '';
	var host = agent.host || 'local';
	var state = agent.state || 'none';
	var row = $('<div class="ide_agent_row hover"></div>').attr('data-name', name).attr('data-host', host);
	if (ide_agent_selected && ide_agent_selected.name === name && (ide_agent_selected.host || 'local') === host) {
		row.addClass('active');
	}
	row.append($('<div class="ide_agent_row_title"></div>').text(agent.title || name || ideAgentT('Untitled conversation')));
	if (agent.preview) {
		row.append($('<div class="ide_agent_row_preview"></div>').text(agent.preview));
	}
	var meta = $('<div class="ide_agent_row_meta"></div>');
	meta.append($('<span class="ide_agent_state"></span>').attr('data-state', state).text(state));
	meta.append($('<span class="ide_agent_row_host"></span>').text(host));
	var when = ideAgentWhen(agent.updated);
	if (when) { meta.append($('<span class="ide_agent_row_updated"></span>').text(when)); }
	row.append(meta);
	return row;
}

// The machine picker: This machine plus every peer the roster can dial. The
// list comes from /manager/agents/list, because the peer-gated host route is
// not a browser route. A selected conversation keeps the host it was stored
// with; a new conversation starts on the house's default host (the box that
// runs the nightly coding), and a value already chosen by hand is kept even if
// it is not in the roster right now, so a sleeping peer does not silently move
// the work. The default row carries a small mark so the choice is visible.
function ideAgentHostsShow(hosts, defaultHost) {
	var pick = $('#ide_agent .ide_agent_host_pick');
	if (!pick.length || !hosts || !hosts.length) { return; }
	var want;
	if (ide_agent_selected && ide_agent_selected.host) {
		// a selected conversation's stored host always wins
		want = ide_agent_selected.host;
	}
	else if (pick.data('ide_agent_host_chosen') && pick.val()) {
		want = pick.val();
	}
	else {
		// a new conversation starts on the nightly coding box when there is one
		want = defaultHost || pick.val() || 'local';
	}
	pick.empty();
	hosts.forEach(function (h) {
		var local = (h.local === 1 || h.local === '1' || h.local === true);
		var value = local ? 'local' : (h.signatorial || '');
		if (!value) { return; }
		var isDefault = (h['default'] === 1 || h['default'] === '1' || h['default'] === true)
			|| (defaultHost && value === defaultHost);
		var label = local ? ideAgentT('This machine') : (h.hostname || h.signatorial || value);
		if (isDefault) { label = label + ' · ' + ideAgentT('nightly'); }
		pick.append($('<option></option>').val(value).text(label));
	});
	var has = pick.find('option').filter(function () { return $(this).val() === want; }).length;
	if (!has) { pick.append($('<option></option>').val(want).text(want)); }
	pick.val(want);
}

function ideAgentRefresh() {
	var rows = $('#ide_agent .ide_agent_rows');
	// A list that is waiting on a sleeping peer must not let the 3s timer stack
	// another request on top of it; one bounded call at a time is enough.
	if (!rows.length || ide_agent_refreshing) { return; }
	ide_agent_refreshing = 1;
	$.get('/manager/agents/list', function (r) {
		rows = $('#ide_agent .ide_agent_rows');
		if (!rows.length) { return; }
		ideAgentHostsShow(r && r.hosts, r && r.default_host);
		var agents = (r && r.agents) || [];
		agents = agents.filter(function (a) { return (a.kind || 'coding') === 'coding'; });
		agents.sort(function (a, b) {
			var ar = ideAgentIsRunning(a.state) ? 1 : 0;
			var br = ideAgentIsRunning(b.state) ? 1 : 0;
			if (ar !== br) { return br - ar; }
			return (b.updated || 0) - (a.updated || 0);
		});
		rows.empty();
		if (!agents.length) {
			rows.append($('<div class="ide_agent_none"></div>').text(ideAgentT('No conversations yet.')));
			return;
		}
		agents.forEach(function (a) { rows.append(ideAgentRow(a)); });
		var active = rows.find('.ide_agent_row.active').first();
		if (active.length) { ideAgentTitleShow(active.find('.ide_agent_row_title').text(), (ide_agent_selected || {}).name); }
	}).always(function () { ide_agent_refreshing = 0; });
}

function ideAgentEmptyShow() {
	var panel = ideAgentPanel();
	if (panel.length) {
		var polling = panel.data('coding_poll_timer');
		if (polling) { clearTimeout(polling); }
		panel.removeData('coding_poll_timer');
		panel.data('coding_running', 0);
		panel.css('display', 'none');
	}
	$('#ide_agent .ide_agent_empty').show();
	ideAgentRemember(null);
}

function ideAgentTitleShow(title, fallback) {
	var panel = ideAgentPanel();
	if (panel.length) { panel.find('.ide_agent_chat_title').text(title || fallback || 'Agent'); }
}

// Pick a conversation: the inline panel takes that name and host, its log is
// cleared, the remembered turns are replayed, and the run (if one is going) is
// picked back up through codingChatReattach. A reload returns here because the
// selection is kept in sessionStorage.
function ideAgentSelect(name, host, title) {
	name = String(name || '');
	if (!name) { return; }
	host = host || 'local';
	var panel = ideAgentPanel();
	if (!panel.length) { return; }

	// the previous conversation's poller must not draw into the new thread
	var waiting = panel.data('coding_poll_timer');
	if (waiting) { clearTimeout(waiting); }
	panel.removeData('coding_poll_timer');
	panel.data('coding_run', 0);
	panel.data('coding_steps_shown', 0);
	panel.data('coding_queued_shown', 0);
	panel.data('coding_running', 0);
	codingChatRunning(panel);

	panel.attr('conversation', name).data('coding_host', host);
	panel.find('.coding_chat_log').empty();
	panel.find('.coding_chat_input').val('');
	$('#ide_agent .ide_agent_empty').hide();
	panel.css('display', 'flex');
	var pick = $('#ide_agent .ide_agent_host_pick');
	if (pick.length) {
		var has = pick.find('option').filter(function () { return $(this).val() === host; }).length;
		if (!has) { pick.append($('<option></option>').val(host).text(host)); }
		pick.val(host);
	}
	$('#ide_agent .ide_agent_host_indicator').attr('data-host', host);

	var row = $('#ide_agent .ide_agent_row').filter(function () {
		return ($(this).attr('data-name') || '') === name;
	});
	ideAgentTitleShow(title || (row.length ? row.find('.ide_agent_row_title').text() : ''), name);
	$('#ide_agent .ide_agent_row').removeClass('active');
	row.addClass('active');
	ideAgentRemember({ name: name, host: host });

	$.get('/manager/agents/thread', { kind: 'coding', name: name, host: host }, function (r) {
		var p = ideAgentPanel();
		if (!p.length || (p.attr('conversation') || '') !== name) { return; }
		if (r && r.title) { ideAgentTitleShow(r.title, name); }
		var transcript = (r && r.transcript) || [];
		var shown = 0;
		transcript.forEach(function (m) {
			var role = m.role || 'user';
			var content = String(m.content || '');
			if (role === 'user') { codingChatAdd('ide_agent', 'user', content); shown++; }
			else if (role === 'assistant' && !/^\s*\{/.test(content) && content !== 'done') {
				codingChatAdd('ide_agent', 'guide', content);
				shown++;
			}
		});
		if (!shown) { codingChatAdd('ide_agent', 'step', ideAgentT('Nothing has been asked here yet.')); }
		p.data('coding_steps_shown', 0);
		if (typeof codingChatReattach === 'function') { codingChatReattach(p); }
		p.find('.coding_chat_input').focus();
	});
}

function ideAgentNew() {
	var host = $('#ide_agent .ide_agent_host_pick').val() || 'local';
	ideAgentSelect('ide_agent_' + Date.now(), host, ideAgentT('New conversation'));
}

// The words go to the same route the floating panel uses; `host` is carried so
// a remote conversation reaches its own machine once the proxy exists. The
// polling and every renderer below are coding.js's.
function ideAgentSend() {
	var panel = ideAgentPanel();
	if (!panel.length) { return; }
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	var input = panel.find('.coding_chat_input');
	var task = $.trim(input.val() || '');
	if (!task) { return; }
	var host = panel.data('coding_host') || 'local';
	input.val('');

	// a new ask is a new run: forget the last one's count and any poller still
	// waiting on it, so its steps never land in the new answer
	var waiting = panel.data('coding_poll_timer');
	if (waiting) { clearTimeout(waiting); }
	panel.removeData('coding_poll_timer');
	panel.data('coding_run', 0);
	panel.data('coding_steps_shown', 0);
	panel.data('coding_queued_shown', 0);
	codingChatAdd('ide_agent', 'user', task);
	codingChatAdd('ide_agent', 'step', ideAgentT('Coding — reading and changing the repo…'));
	panel.data('coding_running', 1);
	codingChatRunning(panel);

	$.ajax({
		url: '/manager/coding/heal',
		type: 'POST',
		dataType: 'json',
		data: { task: task, conversation: conversation, host: host },
		success: function (r) {
			var p = ideAgentPanel();
			if (!p.length || (p.attr('conversation') || '') !== conversation) { return; }
			if (!r || r.error) {
				codingChatAdd('ide_agent', 'guide', (r && r.error) || ideAgentT('The coding agent failed.'));
				p.data('coding_running', 0);
				codingChatRunning(p);
				return;
			}
			if (r.run) {
				p.data('coding_run', r.run);
				codingChatPoll('ide_agent', r.run);
				return;
			}
			// defensive: an older server may answer in the request instead of queueing
			codingChatStepsShow('ide_agent', r.steps || []);
			if (r.final) { codingChatAdd('ide_agent', 'guide', r.final); }
			else { codingChatAdd('ide_agent', 'guide', ideAgentT('Done — now at version {0}.', (r.version || '?'))); }
			if (r.title) { ideAgentTitleShow(r.title, conversation); }
			p.data('coding_running', 0);
			codingChatRunning(p);
			ideAgentRefresh();
		},
		error: function () {
			var p = ideAgentPanel();
			if (!p.length || (p.attr('conversation') || '') !== conversation) { return; }
			codingChatAdd('ide_agent', 'guide', ideAgentT('The coding agent could not be reached.'));
			p.data('coding_running', 0);
			codingChatRunning(p);
		}
	});
}

function ideAgentStop() {
	var panel = ideAgentPanel();
	if (!panel.length) { return; }
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	$.ajax({
		url: '/manager/coding/cancel',
		type: 'POST',
		dataType: 'json',
		data: { run: panel.data('coding_run') || 0, conversation: conversation, host: panel.data('coding_host') || 'local' },
		success: function () {},
		error: function () {}
	});
	// a stop is a request, not an instant: the run stops after the step it is on
	codingChatAdd('ide_agent', 'step', ideAgentT('Stopping — it stops after the step it is on.'));
}

function ideAgentForget() {
	var panel = ideAgentPanel();
	if (!panel.length) { return; }
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	$.post('/manager/coding/forget', { conversation: conversation, host: panel.data('coding_host') || 'local' }, function () {
		var p = ideAgentPanel();
		if (!p.length) { return; }
		p.find('.coding_chat_log').empty();
		codingChatAdd('ide_agent', 'step', ideAgentT('Conversation forgotten.'));
		ideAgentRefresh();
	});
}

// The switch saves the mode first, then lets the IDE's own refresh redraw the
// window. That refresh replaces the window contents without running the new
// template's script, so boot is nudged in once the agent pane is actually there.
function ideAgentBootWhenReady(mode) {
	var tries = 0;
	var timer = setInterval(function () {
		tries += 1;
		if (mode === 'agent' && $('#ide_agent').length) { clearInterval(timer); ideAgentBoot(); return; }
		if (mode === 'files' && !$('#ide_agent').length) { clearInterval(timer); return; }
		if (tries > 60) { clearInterval(timer); }
	}, 100);
}

function ideAgentModeSet(mode) {
	if (mode !== 'agent' && mode !== 'files') { return; }
	if (mode === ideAgentMode()) { return; }
	$.ajax({
		url: '/manager/ide/mode',
		type: 'POST',
		dataType: 'json',
		data: { mode: mode },
		success: function (r) {
			if (!r || r.ok === 0) { return; }
			if (typeof ideFolderSelector === 'function') {
				// Redraw through the IDE's own refresh with the folder it already
				// had, so the tree's unfolded folders are not reset by the switch.
				var folder = $('#ide').attr('data-ide-folder');
				ideFolderSelector(folder);
				ideAgentBootWhenReady(mode);
			}
			else { location.reload(); }
		},
		error: function () { location.reload(); }
	});
}

function ideAgentBoot() {
	var root = $('#ide_agent');
	if (!root.length) { return; }
	// The template's own script and the chunk's ready handler can both land on
	// the same freshly drawn pane; doing it twice would replay a thread twice.
	if (root.data('ide_agent_booted')) { return; }
	root.data('ide_agent_booted', 1);
	if (ide_agent_timer) { clearInterval(ide_agent_timer); ide_agent_timer = null; }

	if (!root.data('ide_agent_bound')) {
		root.data('ide_agent_bound', 1);
		// Direct handlers on the pane, so the document-level coding_chat_*
		// handlers do not also fire for this panel (that is what the extra
		// ide_agent_* classes are for).
		root.on('click.ide_agent', '.ide_agent_row', function () {
			ideAgentSelect($(this).attr('data-name'), $(this).attr('data-host'));
		});
		root.on('click.ide_agent', '.ide_agent_new', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentNew();
		});
		root.on('click.ide_agent', '.ide_agent_send', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentSend();
		});
		root.on('click.ide_agent', '.ide_agent_stop', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentStop();
		});
		root.on('click.ide_agent', '.ide_agent_forget', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentForget();
		});
		root.on('change.ide_agent', '.ide_agent_host_pick', function () {
			var host = $(this).val() || 'local';
			$(this).data('ide_agent_host_chosen', 1);
			var panel = ideAgentPanel();
			if (panel.length) { panel.data('coding_host', host); }
			if (ide_agent_selected && ide_agent_selected.name) {
				ideAgentRemember({ name: ide_agent_selected.name, host: host });
			}
			$('#ide_agent .ide_agent_host_indicator').attr('data-host', host);
		});
		root.on('keydown.ide_agent', '.ide_agent_input', function (e) {
			if (e.key === 'Enter' && !e.shiftKey) {
				e.preventDefault();
				e.stopPropagation();
				ideAgentSend();
			}
		});
	}

	ideAgentRefresh();
	var selected = ideAgentStored();
	if (selected && selected.name) { ideAgentSelect(selected.name, selected.host || 'local'); }
	else { ideAgentEmptyShow(); }

	ide_agent_timer = setInterval(function () {
		if (!$('#ide_agent').length) {
			clearInterval(ide_agent_timer);
			ide_agent_timer = null;
			return;
		}
		if (document.hidden) { return; }
		ideAgentRefresh();
	}, 3000);
}

$(document).on('click', '.ide_mode_button', function (e) {
	e.preventDefault();
	ideAgentModeSet($(this).attr('data-mode'));
});

// The chunk usually arrives before the IDE window, whose own script boots the
// pane; this covers a window already on the page when the chunk loads.
$(function () {
	if ($('#ide_agent').length) { ideAgentBoot(); }
});

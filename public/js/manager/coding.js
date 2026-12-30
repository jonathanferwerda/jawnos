/* [[js-split]] parts: 01_fixes.js 02_panels.js 03_reload.js 04_fixed.js [[/js-split]] */
// The Coding agent's chatbox, mounted by the apps that want it (the terminal and
// the IDE today). It is the same self-healing agent the Guide's Coding toggle
// drives: the words go to /manager/coding/heal, which reads and writes the repo,
// checks the change, and ships it. Each mount keeps its own conversation name, so
// the terminal and the editor remember their own threads.

function codingChatPanel(mount) {
	// A caller that already holds the panel (a click inside it, or an IDE window
	// resolving its own chat) passes the element, so two windows mounting the same
	// name cannot steal each other's panel. A bare name keeps the old behaviour
	// for the standalone coding agent's spawned panels, whose ids are unique.
	if (mount && mount.jquery) {
		return mount.hasClass('coding_chat') ? mount : mount.closest('.coding_chat');
	}
	if (mount && mount.nodeType) {
		var el = $(mount);
		return el.hasClass('coding_chat') ? el : el.closest('.coding_chat');
	}
	return $('#coding_chat_' + mount);
}

// The key a panel's restored log/scroll is kept under. One panel with a mount
// keeps the old bare key; two windows mounting the same name each get their own.
function codingChatStorageKey(subject) {
	var panel = codingChatPanel(subject);
	if (!panel.length) { return typeof subject === 'string' ? subject : ''; }
	var base = panel.attr('mount') || '';
	if (!base) { return ''; }
	if ($('.coding_chat[mount="' + base + '"]').length < 2) { return base; }
	var win = panel.closest('.wind');
	return win.length ? (base + '@' + (win.attr('id') || '')) : base;
}

// New panel text goes through the interface translator; a page without
// translate.js simply shows the English.
function codingT(text) {
	return (typeof jawnosT === 'function') ? jawnosT.apply(null, arguments) : text;
}

function codingChatLine(a) {
	// a one-line label for a step, matching the Guide's wording
	var act = (a && a.action) || '';
	if (act === 'write') { return 'Wrote ' + (a.path || '?'); }
	if (act === 'read') { return 'Read ' + (a.path || '?'); }
	if (act === 'list') { return 'Listed ' + (a.path || '.'); }
	if (act === 'run') { return 'Ran ' + (a.command || ''); }
	if (act === 'bump') { return 'Bumped the version'; }
	if (act === 'commit') { return 'Committed'; }
	if (act === 'push') { return 'Pushed to GitHub'; }
	if (act === 'restart') { return 'Restarting'; }
	return act || 'Step';
}

function codingChatAdd(mount, role, text) {
	var log = codingChatPanel(mount).find('.coding_chat_log');
	if (!log.length) { return; }
	var safe = $('<div>').text(text == null ? '' : String(text)).html().replace(/\n/g, '<br>');
	if (role === 'step') {
		log.append($('<div style="text-align:center;margin:5px 0;"><span class="chat_step">' + safe + '</span></div>'));
	}
	else {
		// The person's inputs and the agent's final statements sit in soft
		// containers that grow with their text; thinking and commands stay plain.
		var mine = (role === 'user');
		var box = '<span class="coding_chat_msg_text" style="display:inline-block;max-width:88%;height:auto;max-height:none;overflow-wrap:break-word;border:1px solid var(--line);border-radius:10px;padding:6px 10px;'
			+ (mine ? 'background:var(--chat-bubble-me);' : 'background:var(--chat-bubble-them);') + '">' + safe + '</span>';
		log.append($('<div class="coding_chat_msg ' + (mine ? 'coding_chat_msg_user' : 'coding_chat_msg_guide')
			+ '" style="display:flex;margin:4px 0;' + (mine ? 'justify-content:flex-end;' : 'justify-content:flex-start;') + '">' + box + '</div>'));
	}
	log.scrollTop(log[0].scrollHeight);
	if (typeof codingChatTrim === 'function') { codingChatTrim(mount); }
}

// Ask before something irreversible. The manager bundles the house dialog on
// every scripted page, so there is no browser-confirm fallback to drift in.
function codingAsk(message, yes) {
	if (typeof jawnosConfirm === 'function') { jawnosConfirm(message, yes); }
}

// ---- access: off, guard or sandbox -----------------------------------------
// The mode belongs to the conversation, not the panel: it is stored with the
// thread and read by the next run. Off is a shell with no guard, Guard is a
// shell where a destructive command waits for a yes, and Sandbox is the repo
// tools only. Choosing Off is deliberate, so it is asked once.
function codingChatAccessPaint(panel, mode) {
	var select = panel.find('.coding_chat_access');
	if (!select.length) { return; }
	var value = (mode === 'off' || mode === 'guard') ? mode : 'sandbox';
	var hint = value === 'off'
		? 'Off: this conversation has a shell with no guard; a destructive command runs at once.'
		: value === 'guard'
			? 'Guard: this conversation has a shell, and a command that could destroy something waits for your yes.'
			: 'Sandbox: this conversation has the repo tools only, no shell.';
	select.val(value).attr('hint', hint).attr('title', hint);
}

function codingChatAccessApply(panel, mode) {
	panel = panel && panel.length ? panel : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	var value = (mode === 'off' || mode === 'guard') ? mode : 'sandbox';
	panel.data('coding_access', value);
	codingChatAccessPaint(panel, value);
}

function codingChatAccessSync(panel) {
	panel = panel && panel.length ? panel : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	var conv = panel.attr('conversation') || panel.attr('mount');
	if (!conv) { return; }
	$.get('/manager/agents/thread', { kind: 'coding', name: conv, host: codingChatHost(panel) }, function (r) {
		var p = codingChatPanel(panel);
		if (!p.length || (p.attr('conversation') || p.attr('mount')) !== conv) { return; }
		if (r && r.config) {
			codingChatAccessApply(p, r.config.access);
			codingChatAutoApproveApply(p, r.config.auto_approve);
		}
	});
}

// The thread's choices (access, compact, forget) live in a row under the
// title bar, shut until Configure opens it: the panel keeps its height.
// Each panel owns its row, so several floating agents fold independently.
function codingChatConfigToggle(panel) {
	panel = panel && panel.length ? panel : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	var row = panel.find('.coding_chat_config_row');
	var open = row.css('display') === 'none';
	row.css('display', open ? 'flex' : 'none');
	panel.find('.coding_chat_config_toggle').attr('aria-expanded', open ? 'true' : 'false');
}

// Auto approve: this thread answers yes itself (commit review skipped,
// guarded destructive commands run confirmed). Painted from the thread's
// config like access; the button toggles and saves through the same route.
function codingChatAutoApproveApply(panel, mode) {
	panel = panel && panel.length ? panel : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	var on = mode === 'on';
	panel.data('coding_auto_approve', on ? 'on' : 'off');
	panel.find('.coding_chat_auto_approve').attr('aria-pressed', on ? 'true' : 'false');
}

function codingChatAutoApproveSave(panel, on) {
	panel = panel && panel.length ? panel : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	codingChatAutoApproveApply(panel, on ? 'on' : 'off');
	$.ajax({
		url: '/manager/coding/config',
		type: 'POST',
		dataType: 'json',
		data: {
			conversation: panel.attr('conversation') || panel.attr('mount'),
			host: codingChatHost(panel),
			auto_approve: on ? 'on' : 'off'
		},
		success: function (r) {
			if (r && r.config) { codingChatAutoApproveApply(panel, r.config.auto_approve); }
		},
		error: function () { codingChatAutoApproveApply(panel, 'off'); }
	});
}

function codingChatAccessSave(panel, mode) {
	panel = panel && panel.length ? panel : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	codingChatAccessApply(panel, mode);
	$.ajax({
		url: '/manager/coding/config',
		type: 'POST',
		dataType: 'json',
		data: {
			conversation: panel.attr('conversation') || panel.attr('mount'),
			host: codingChatHost(panel),
			access: mode
		},
		success: function (r) {
			if (r && r.ok === 0) {
				codingChatAdd(panel, 'step', (r && r.error) ? String(r.error) : codingT('That change did not reach the host.'));
				codingChatAccessApply(panel, (r.config && r.config.access) || 'sandbox');
			}
			else if (r && r.config) { codingChatAccessApply(panel, r.config.access); }
		},
		error: function () { codingChatAccessApply(panel, 'sandbox'); }
	});
}

// The run summary names the mode, so a step log says what the agent could reach.
function codingChatAccessLine(mount, run, access, phase) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var n = parseInt(run, 10) || parseInt(panel.data('coding_run'), 10) || 0;
	if (n && parseInt(panel.data('coding_access_shown'), 10) === n) { return; }
	if (n) { panel.data('coding_access_shown', n); }
	var off = (access === 'off');
	var task = (phase === 'read') ? codingT('read-only task') : codingT('write task');
	codingChatAdd(mount, 'step', (off
		? codingT('Access: Off — the agent may open a shell; a destructive command waits for your yes.')
		: codingT('Access: Sandbox — the repo tools only, no shell.')) + ' · ' + task);
}

function codingChatToggle(mount) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	panel.css('display', panel.is(':visible') ? 'none' : 'flex');
	var input = panel.find('.coding_chat_input');
	if (panel.is(':visible') && input.length) { input.focus(); }
	if (panel.is(':visible')) { codingFixesFetch(mount); codingChatRestoreScroll(mount); codingChatAccessSync(panel); }
}

// Draw the run's steps that have not been drawn yet. Callers pass only the steps
// after coding_steps_shown, so a restored log cannot be repeated.
function codingChatStepsShow(mount, steps) {
	(steps || []).forEach(function (s) {
		var a = s.action || {};
		var obs = String(s.observation == null ? '' : s.observation).replace(/\s+\n/g, '\n').replace(/\n+/g, ' · ');
		if (obs.length > 240) { obs = obs.slice(0, 240) + '…'; }
		codingChatAdd(mount, 'step', codingChatLine(a) + (obs ? (' → ' + obs) : ''));
	});
}

// The stop control follows the run: it is only there while one is going. So
// does the send button's word - while a run is live that button steers it, and
// it says Steer so the person knows what Enter will do. When the run settles
// the word goes back to Send.
function codingChatRunning(panel) {
	if (!panel || !panel.length) { return; }
	var live = !!panel.data('coding_running');
	panel.find('.coding_chat_stop').css('display', live ? '' : 'none');
	panel.find('.coding_chat_send').text(live ? 'Steer' : 'Send')
		.attr('hint', live
			? codingT('Steer the running agent') + ': it finishes this step, then reads your note'
			: 'Send to the coding agent');
}

// A steer is the words sent into the run instead of queued as a fresh ask: the
// run finishes the step it is on and reads the note before its next model call.
// The words join this run's log as your turn, and the input empties.
function codingChatSteer(mount) {
	var panel = codingChatPanel(mount);
	if (!panel || !panel.length) { return; }
	var input = panel.find('.coding_chat_input');
	var text = $.trim(input.val() || '');
	if (!text) { return; }
	var run = parseInt(panel.data('coding_run'), 10) || 0;
	var conv = panel.attr('conversation') || panel.attr('mount');
	input.val('');
	if (typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
		jawnosDraftClear(codingChatDraftKey(panel));
	}
	codingChatAdd(panel, 'user', text);
	$.ajax({
		url: '/manager/coding/steer',
		type: 'POST',
		dataType: 'json',
		data: { id: run || '', text: text, conversation: conv, host: codingChatHost(panel) },
		success: function (r) {
			var p = codingChatPanel(mount);
			if (!p.length) { return; }
			if (r && r.ok) {
				codingChatAdd(p, 'step', codingT('Steer queued: the run reads it when this step finishes.'));
				return;
			}
			codingChatAdd(p, 'step', (r && r.error) ? String(r.error) : codingT('The steer did not reach the run.'));
		},
		error: function () {
			var p = codingChatPanel(mount);
			if (p.length) { codingChatAdd(p, 'step', codingT('The steer did not reach the run.')); }
		}
	});
}

// Send is a steer while a run is live, and Enter with it. A settled run (or one
// that never started) sends as before.
function codingChatSendOrSteer(mount) {
	var panel = codingChatPanel(mount);
	if (panel.length && panel.data('coding_running')) { codingChatSteer(panel); return; }
	codingChatSend(mount);
}

// The run number in the title bar: the ledger names a run by this number, so a
// panel, a step and a line in the audit can be matched without a search.
function codingChatRunNumber(panel, run) {
	if (!panel || !panel.length) { return; }
	var n = parseInt(run, 10) || parseInt(panel.data('coding_run'), 10) || 0;
	var conv = panel.attr('conversation') || panel.attr('mount') || '';
	var label = n ? '#' + n : '#—';
	var hint = n ? ('Run ' + n + (conv ? ' · ' + conv : '')) : codingT('No run yet');
	panel.find('.coding_chat_run, .ide_agent_chat_run')
		.text(label)
		.attr('title', hint)
		.attr('hint', hint);
	if (!n && typeof codingChatDiffShow === 'function') {
		codingChatDiffShow(panel, { added: 0, removed: 0, files: 0 });
	}
}

// The running line tally beside the run number: lines added and removed in the
// thread's worktree, so a run that has only surveyed reads +0 −0 at a glance.
function codingChatDiffShow(panel, diff) {
	if (!panel || !panel.length) { return; }
	var d = diff || {};
	var added = parseInt(d.added, 10) || 0;
	var removed = parseInt(d.removed, 10) || 0;
	var files = parseInt(d.files, 10) || 0;
	var box = panel.find('.coding_chat_diff, .ide_agent_chat_diff');
	if (!box.length) { return; }
	box.empty();
	box.append($('<span class="coding_chat_diff_add"></span>')
		.text('+' + added)
		.css('color', added ? '#2e7d32' : 'inherit'));
	box.append(' ');
	box.append($('<span class="coding_chat_diff_del"></span>')
		.text('−' + removed)
		.css('color', removed ? '#c62828' : 'inherit'));
	var hint = files
		? codingT('Lines added and removed in this thread: +{0} / -{1} ({2} files)', added, removed, files)
		: codingT('Lines added and removed in this thread: +{0} / -{1}', added, removed);
	box.attr('title', hint).attr('hint', hint);
}

// The thread agent's chosen name beside the diff tally: the name the agent took
// on the shared board, so the header reads who is working, not its privcy-scope id.
function codingChatAgentNameShow(panel, name) {
	if (!panel || !panel.length) { return; }
	var box = panel.find('.coding_chat_agent, .ide_agent_chat_agent');
	if (!box.length) { return; }
	var label = String(name || '');
	box.text(label);
	var hint = label ? codingT('Agent name') + ': ' + label : codingT("The agent's name");
	box.attr('title', hint).attr('hint', hint);
}

function codingChatSend(mount) {
	var panel = codingChatPanel(mount);
	var input = panel.find('.coding_chat_input');
	var task = $.trim(input.val() || '');
	if (!task) { return; }
	// /compact is a command, not a task: it folds the thread into a handoff
	// note instead of starting a run. The compact button calls the same helper.
	if (/^\/compact$/i.test(task)) {
		input.val('');
		if (typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
			jawnosDraftClear(codingChatDraftKey(panel));
		}
		codingChatAdd(mount, 'user', task);
		codingChatCompact(panel);
		return;
	}
	input.val('');
	if (typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
		jawnosDraftClear(codingChatDraftKey(panel));
	}
	// a new ask is a new run: forget the last one's count and any poller still
	// waiting on it, so its steps never land in the new answer
	var waiting = panel.data('coding_poll_timer');
	if (waiting) { clearTimeout(waiting); }
	panel.removeData('coding_poll_timer');
	panel.data('coding_run', 0);
	panel.data('coding_steps_shown', 0);
	panel.data('coding_queued_shown', 0);
	panel.removeData('coding_seq');
	codingChatAdd(mount, 'user', task);
	// A new ask starts quietly: the person's words, then the run's real steps.
	// The old placeholder ("Coding — reading and changing the repo…") said the
	// same thing on every ask and pushed the first real step down.
	panel.data('coding_running', 1);
	codingChatRunning(panel);
	$.ajax({
		url: '/manager/coding/heal',
		type: 'POST',
		dataType: 'json',
		data: { task: task, conversation: panel.attr('conversation') || mount, host: codingChatHost(panel), access: panel.data('coding_access') || 'sandbox' },
		success: function (r) {
			if (!r || r.error) {
				codingChatAdd(mount, 'guide', (r && r.error) || 'The coding agent failed.');
				panel.data('coding_running', 0);
				codingChatRunning(panel);
				return;
			}
			if (r.run) {
				// the run is a background job now: poll it until it settles
				panel.data('coding_run', r.run);
				codingChatRunNumber(panel, r.run);
				codingChatPoll(mount, r.run);
				return;
			}
			// defensive: an older server may answer in the request instead of queueing
			codingChatStepsShow(mount, r.steps || []);
			if (r.final) { codingChatAdd(mount, 'guide', r.final); }
			else { codingChatAdd(mount, 'guide', codingT('Done — now at version {0}.', (r.version || '?'))); }
			if (r.title) { panel.data('title', r.title); if (panel.attr('spawned')) { codingChatTitleShow(panel); } }
			codingFixesFetch(mount);
			panel.data('coding_running', 0);
			codingChatRunning(panel);
		},
		error: function () {
			codingChatAdd(mount, 'guide', 'The coding agent could not be reached.');
			panel.data('coding_running', 0);
			codingChatRunning(panel);
		}
	});
}

// The run summary's batching line: metered model calls against the steps
// they produced, so a run that batched its reads reads as "6 model calls
// for 20 steps" rather than twenty quiet steps. Once per run, and only
// when the ledger banked calls for it (older runs bank none, no line).
function codingChatBatchLine(mount, run, calls, stepsCount, mode, tools) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var n = parseInt(run, 10) || parseInt(panel.data('coding_run'), 10) || 0;
	if (n && parseInt(panel.data('coding_batch_run'), 10) === n) { return; }
	var c = parseInt(calls, 10) || 0;
	var s = parseInt(stepsCount, 10) || 0;
	if (!c || !s) { return; }
	if (n) { panel.data('coding_batch_run', n); }
	var text = s > c
		? codingT('Batching: {0} model calls for {1} steps ({2} per call).', c, s, (s / c).toFixed(1))
		: codingT('{0} model calls for {1} steps.', c, s);
	// The mode and tool mix ride along so each mode's cost stays visible
	// run by run (scripts/coding_tools_audit.pl prices them over time).
	var bits = [];
	var modeLabel = { tool: codingT('semantic tool'), block: codingT('semantic block'), both: codingT('semantic tool+block'), off: codingT('no semantic') }[mode || ''];
	if (modeLabel) { bits.push(modeLabel); }
	var mix = (tools && typeof tools === 'object') ? tools : {};
	['grep', 'locate', 'semantic', 'read'].forEach(function (k) {
		var n = parseInt(mix[k], 10) || 0;
		if (n > 0) { bits.push(k + ' ' + n); }
	});
	if (bits.length) { text += ' · ' + bits.join(' · '); }
	codingChatAdd(mount, 'step', text);
}

// The run summary's window line: how many turns had to send a shortened
// history and what that saved. A run that never trimmed says nothing, and the
// run record still holds every step the window left out.
function codingChatWindowLine(mount, run, trim) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	var t = trim || {};
	var trims = parseInt(t.trims, 10) || 0;
	if (trims < 1) { return; }
	var n = parseInt(run, 10) || parseInt(panel.data('coding_run'), 10) || 0;
	if (n && parseInt(panel.data('coding_window_run'), 10) === n) { return; }
	if (n) { panel.data('coding_window_run', n); }
	var chars = parseInt(t.chars_elided, 10) || 0;
	var tok = parseInt(t.tokens_saved, 10) || 0;
	codingChatAdd(mount, 'step', codingT('Window: {0} trims, {1} chars elided (~{2} tok); the run record keeps every step.',
		trims, codingChatCount(chars), codingChatCount(tok)));
}

// Apply one snapshot of a run. Returns true while polling should continue.
function codingChatPollApply(mount, run, r) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return false; }
	// a send that started a newer run owns the panel now: an answer still in
	// flight for the old one is dropped rather than drawn over it. No owner
	// (coding_run 0) is a mismatch too, not a vacancy to adopt into: the IDE
	// agent pane resets the owner when it switches threads, and a snapshot
	// for the thread just left must not be adopted there.
	if (run && (parseInt(panel.data('coding_run'), 10) || 0) !== (parseInt(run, 10) || 0)) { return false; }
	if (r.run) { panel.data('coding_run', r.run); }
	else if (run) { panel.data('coding_run', run); }
	codingChatRunNumber(panel, r.run || run);
	if (r.diff) { codingChatDiffShow(panel, r.diff); }
	if (typeof codingChatAgentNameShow === 'function') { codingChatAgentNameShow(panel, r.agent_name || ''); }
	var steps = r.steps || [];
	// The poll asks from the step it already holds; the answer is that tail and
	// where it starts, so a long run is not re-drawn or re-sent every second.
	var start = parseInt(r.step_start, 10) || 0;
	var total = parseInt(r.steps_len, 10);
	if (!isFinite(total) || total < start + steps.length) { total = start + steps.length; }
	var shown = parseInt(panel.data('coding_steps_shown'), 10) || 0;
	if (shown > total) { shown = 0; }
	var skip = Math.max(0, shown - start);
	if (skip < steps.length) {
		codingChatStepsShow(mount, steps.slice(skip));
	}
	if (total > shown) { panel.data('coding_steps_shown', total); }
	var state = r.state || 'none';
	if (state === 'finished') {
		codingChatAdd(mount, 'guide', r.final || codingT('Done — now at version {0}.', (r.version || '?')));
		codingChatBatchLine(mount, run || r.run, r.calls, total || r.batch_steps, r.semantic_mode, r.tools);
		codingChatWindowLine(mount, run || r.run, r.window_trim);
		codingChatAccessLine(mount, run || r.run, r.access, r.phase);
		if (r.title) { panel.data('title', r.title); if (panel.attr('spawned')) { codingChatTitleShow(panel); } }
		codingFixesFetch(mount);
		panel.data('coding_running', 0);
		codingChatRunning(panel);
		return false;
	}
	if (state === 'failed') {
		codingChatAdd(mount, 'guide', r.error || codingT('The coding run failed.'));
		codingChatBatchLine(mount, run || r.run, r.calls, (r.steps || []).length || r.batch_steps, r.semantic_mode, r.tools);
		codingChatWindowLine(mount, run || r.run, r.window_trim);
		codingChatAccessLine(mount, run || r.run, r.access, r.phase);
		panel.data('coding_running', 0);
		codingChatRunning(panel);
		return false;
	}
	if (state === 'stale' || state === 'none') {
		codingChatAdd(mount, 'step', codingT('The background coding process is not running; the run was not finished.'));
		panel.data('coding_running', 0);
		codingChatRunning(panel);
		return false;
	}
	if (state === 'queued' && !r.worker && !panel.data('coding_queued_shown')) {
		panel.data('coding_queued_shown', 1);
		codingChatAdd(mount, 'step', codingT('Queued — waiting for the background coding process.'));
	}
	return true;
}

function codingChatPoll(mount, run) {
	var panel = codingChatPanel(mount);
	if (!panel.length) { return; }
	// one poller per panel: a second one would draw every step twice
	var old = panel.data('coding_poll_timer');
	if (old) { clearTimeout(old); }
	var tick = function () {
		var p = codingChatPanel(mount);
		if (!p.length) { return; }
		$.ajax({
			url: '/manager/coding/run',
			type: 'GET',
			dataType: 'json',
			cache: false,
			data: { id: run },
		success: function (r) {
				var again = codingChatPollApply(mount, run, r || {});
				var now = codingChatPanel(mount);
				if (!now.length) { return; }
				if (now.data('coding_run') && now.data('coding_run') !== run) { return; }
				if (again) { now.data('coding_poll_timer', setTimeout(tick, 1500)); }
				else { now.removeData('coding_poll_timer'); }
			},
			error: function () {
				var now = codingChatPanel(mount);
				if (!now.length) { return; }
				if (now.data('coding_run') && now.data('coding_run') !== run) { return; }
				codingChatAdd(mount, 'guide', 'The coding agent could not be reached.');
				now.data('coding_running', 0);
				codingChatRunning(now);
				now.removeData('coding_poll_timer');
			}
		});
	};
	panel.data('coding_poll_timer', setTimeout(tick, 1500));
}

// A reload rebuilds the panels: pick the conversation's run back up, replaying
// only the steps the restored log does not already hold.
function codingChatReattach(panel) {
	if (!panel || !panel.length) { return; }
	var conv = panel.attr('conversation') || panel.attr('mount');
	if (!conv) { return; }
	$.ajax({
		url: '/manager/coding/run',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { conversation: conv, host: codingChatHost(panel) },
		success: function (r) {
			var p = codingChatPanel(panel);
			if (!p.length || !r) { return; }
			// The pane may have switched threads while this answer was in
			// flight (the IDE agent pane is one panel for every thread):
			// the run asked for belongs to the thread it was asked for, and
			// must not be adopted into the thread now showing.
			if ((p.attr('conversation') || p.attr('mount')) !== conv) { return; }
			var state = r.state || 'none';
			var steps = r.steps || [];
			var start = parseInt(r.step_start, 10) || 0;
			var total = parseInt(r.steps_len, 10);
			if (!isFinite(total) || total < start + steps.length) { total = start + steps.length; }
			codingChatAccessApply(p, r.access);
			if (r.diff) { codingChatDiffShow(p, r.diff); }
			if (typeof codingChatAgentNameShow === 'function') { codingChatAgentNameShow(p, r.agent_name || ''); }
			// the run's own clock and tokens are part of what a re-opened panel
			// shows; a conversation that never ran keeps an empty line
			if (typeof codingChatStatsShow === 'function') {
				if (state === 'none' || state === 'stale') { codingChatStatsReset(p); }
				else { codingChatStatsShow(p, r); }
			}
			if (state === 'queued' || state === 'active') {
				var shown = parseInt(p.data('coding_steps_shown'), 10) || 0;
				if (shown > total) { shown = 0; }
				var skip = Math.max(0, shown - start);
				if (skip < steps.length) {
					codingChatStepsShow(p, steps.slice(skip));
				}
				if (total > shown) { p.data('coding_steps_shown', total); }
				var run = r.run || p.data('coding_run') || 0;
				if (run) {
					p.data('coding_run', run);
					p.data('coding_running', 1);
					codingChatRunning(p);
					codingChatPoll(p, run);
				}
				return;
			}
			if (state === 'finished' && !p.attr('spawned')) {
				// a fresh window shows the result; a restored log already has it
				var log = p.find('.coding_chat_log');
				if (log.length && !log.html()) {
					codingChatStepsShow(p, steps);
					p.data('coding_steps_shown', total);
					p.data('coding_run', r.run || 0);
					codingChatAdd(p, 'guide', r.final || codingT('Done — now at version {0}.', (r.version || '?')));
					codingChatBatchLine(p, r.run, r.calls, total, r.semantic_mode, r.tools);
					codingChatWindowLine(p, r.run, r.window_trim);
					codingChatAccessLine(p, r.run, r.access, r.phase);
					if (r.title) { p.data('title', r.title); }
				}
			}
		}
	});
}

$(document).on('click', '.coding_chat_toggle', function () {
	// the toolbar button sits beside the panel, so find the panel in that window
	// rather than taking the first one with this mount name
	var win = $(this).closest('.wind');
	var panel = win.length ? win.find('.coding_chat').first() : $(this).closest('.coding_chat');
	if (panel.length) { codingChatToggle(panel); }
	else { codingChatToggle($(this).attr('mount')); }
});
$(document).on('click', '.coding_chat_close', function () {
	var panel = $(this).closest('.coding_chat');
	// a spawned agent was made on a whim: closing it takes it away, while a
	// mounted one stays put for its toolbar button to bring back
	if (panel.attr('spawned')) {
		if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('coding:' + (panel.attr('conversation') || panel.attr('mount'))); }
		panel.remove();
	}
	else { panel.hide(); }
});
$(document).on('click', '.coding_chat_send', function () { codingChatSendOrSteer($(this).closest('.coding_chat')); });
$(document).on('change', '.coding_chat_access', function () {
	var select = $(this);
	var panel = select.closest('.coding_chat');
	var now = panel.data('coding_access') || 'sandbox';
	var mode = select.val();
	if (mode === 'off') {
		// A shell with no guard is the person's deliberate choice: ask once and
		// leave the select where it was until they say yes.
		select.val(now);
		codingAsk(
			codingT('Off gives this conversation a shell with no guard: a destructive command runs without asking. Choose Off?'),
			function () { codingChatAccessSave(panel, 'off'); }
		);
		return;
	}
	codingChatAccessSave(panel, mode);
});
$(document).on('click', '.coding_chat_auto_approve', function () {
	var panel = $(this).closest('.coding_chat');
	codingChatAutoApproveSave(panel, panel.data('coding_auto_approve') !== 'on');
});
$(document).on('click', '.coding_chat_stop', function () {
	var panel = $(this).closest('.coding_chat');
	// the server ends the running job tree at once; running stays true until the
	// poll sees the settled run
	var run = parseInt(panel.data('coding_run'), 10) || 0;
	$.ajax({
		url: '/manager/coding/cancel',
		type: 'POST',
		dataType: 'json',
		data: {
			// the route reads "id"; "run" is kept for an older server
			id: run,
			run: run,
			conversation: panel.attr('conversation') || panel.attr('mount'),
			host: codingChatHost(panel)
		},
		success: function () {},
		error: function () {}
	});
	codingChatAdd(panel, 'step', codingT('Stopping now.'));
});
$(document).on('click', '.coding_chat_forget', function () {
	var panel = $(this).closest('.coding_chat');
	$.post('/manager/coding/forget', { conversation: panel.attr('conversation') || panel.attr('mount'), host: codingChatHost(panel) }, function () {
		panel.find('.coding_chat_log').empty();
		if (typeof codingChatStatsReset === 'function') { codingChatStatsReset(panel); }
		codingChatRunNumber(panel, 0);
		codingChatAdd(panel, 'step', 'Conversation forgotten.');
	});
});
// Compact the thread into a handoff note. The button and the /compact command
// share this helper, so the two paths behave the same: one request, one note,
// and a refused live run leaves the log as it was.
function codingChatCompact(panel, button) {
	panel = panel && panel.length ? codingChatPanel(panel) : codingChatPanel(panel);
	if (!panel || !panel.length) { return; }
	if (panel.data('coding_compacting')) { return; }
	panel.data('coding_compacting', 1);
	button = button && button.length ? button : panel.find('.coding_chat_compact');
	button.prop('disabled', true).css('opacity', '.5');
	codingChatAdd(panel, 'step', codingT('Compacting the conversation into a handoff note…'));
	$.ajax({
		url: '/manager/coding/compact',
		type: 'POST',
		dataType: 'json',
		data: {
			conversation: panel.attr('conversation') || panel.attr('mount'),
			host: codingChatHost(panel)
		},
		success: function (r) {
			if (r && r.ok) {
				panel.find('.coding_chat_log').empty();
				codingChatAdd(panel, 'step', codingT('Compacted {0} turns into {1}.', r.before, r.after));
			}
			else {
				codingChatAdd(panel, 'step', (r && r.error) ? String(r.error) : codingT('The conversation could not be compacted.'));
			}
		},
		error: function () {
			codingChatAdd(panel, 'step', codingT('The conversation could not be compacted.'));
		},
		complete: function () {
			panel.removeData('coding_compacting');
			button.prop('disabled', false).css('opacity', '');
		}
	});
}

$(document).on('click', '.coding_chat_compact', function () {
	codingChatCompact($(this).closest('.coding_chat'), $(this));
});
$(document).on('click', '.coding_chat_config_toggle', function () {
	codingChatConfigToggle($(this).closest('.coding_chat'));
});
$(document).on('keydown', '.coding_chat_input', function (e) {
	if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); codingChatSendOrSteer($(this).closest('.coding_chat')); }
});

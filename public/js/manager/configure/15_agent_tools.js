// ---- agent tools (Configure -> Plat -> QA) ---------------------------------
// The Guide may name a capability it does not have; it only proposes. The
// Coding agent builds and tests a patch in a sandbox, and a person reviews it
// here: Build a proposal, Approve a tested row, Reject it, Merge an approved
// patch on the chosen machine, or Disable a merged binding. A person may also
// write a jawncode definition or a new macro in the Write a macro box; that only
// files a proposed row, and the server, not this page, decides the fingerprint
// unlock a new macro needs. The list is JSON; every field from a row is written
// with .text(), never as markup, because a tool's name, spec, file list and test
// log are data.
function agentToolsT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

var agentToolsCache = [];

// The five person actions and the list, named here so the panel and the route
// table cannot drift apart unseen.
var agentToolsRoutes = {
	list: '/manager/agent_tools',
	request: '/manager/agent_tools/request',
	build: '/manager/agent_tools/build',
	approve: '/manager/agent_tools/approve',
	reject: '/manager/agent_tools/reject',
	merge: '/manager/agent_tools/merge',
	disable: '/manager/agent_tools/disable'
};

function agentToolsRows(r) {
	if (!r) { return []; }
	if (Array.isArray(r)) { return r; }
	return r.tools || r.rows || r.items || [];
}

function agentToolsStatusWord(status) {
	var word = {
		proposed: 'Proposed', building: 'Building…', built: 'Built',
		tested: 'Tested', approved: 'Approved', quarantined: 'Quarantined',
		merged: 'Merged', rejected: 'Rejected'
	};
	return agentToolsT(word[status] || status || '');
}

function agentToolsKindWord(kind) {
	if (kind === 'binding') { return agentToolsT('Binding'); }
	if (kind === 'definition') { return agentToolsT('Definition'); }
	if (kind === 'gesture') { return agentToolsT('Gesture'); }
	if (kind === 'plan') { return agentToolsT('Plan'); }
	if (kind === 'patch') { return agentToolsT('Patch'); }
	return kind || '';
}

// The canonical spec is stored as text; pretty-print it when it parses, and
// fall back to the text itself when it does not. Never eval it.
function agentToolsSpecText(spec) {
	if (spec === null || spec === undefined) { return ''; }
	if (typeof spec === 'string') {
		if (!spec.length) { return ''; }
		try { return JSON.stringify(JSON.parse(spec), null, 2); } catch (e) { return spec; }
	}
	try { return JSON.stringify(spec, null, 2); } catch (e) { return String(spec); }
}

// A definition stores its jawncode source beside the compiled bundle. The
// source is the part a person reviews, printed as text and never parsed here.
function agentToolsDefinitionSource(spec) {
	if (typeof spec === 'string') {
		try { spec = JSON.parse(spec); } catch (e) { return spec; }
	}
	if (!spec || typeof spec !== 'object') { return ''; }
	return (typeof spec.source === 'string') ? spec.source : '';
}

// v1 shows the file names, not a rendered diff.
function agentToolsFilesText(files) {
	if (typeof files === 'string') {
		try { files = JSON.parse(files); } catch (e) { return files; }
	}
	if (!files || typeof files !== 'object') { return ''; }
	return Object.keys(files).sort().join('\n');
}

function agentToolsButton(label, cls) {
	return $('<button>').attr('type', 'button').addClass('button ' + cls).text(label);
}

function agentToolsRow(row) {
	var uuid = row.uuid || '';
	var box = $('<div>').addClass('agent_tools_row').attr('data-uuid', uuid)
		.css({ borderBottom: '1px solid rgba(128,128,128,.25)', padding: '8px 0' });

	var head = $('<div>').addClass('cfg-row')
		.css({ 'align-items': 'flex-start', 'justify-content': 'space-between' });
	var left = $('<div>');
	$('<strong>').text(row.name || '').appendTo(left);

	var meta = [];
	meta.push(agentToolsKindWord(row.kind));
	meta.push(agentToolsStatusWord(row.status));
	if (row.device) { meta.push(row.device); }
	if (row.words) { meta.push('"' + row.words + '"'); }
	if (row.created_at) { meta.push(row.created_at); }
	if (row.kind === 'patch' && row.test_status) {
		meta.push(agentToolsT('Test') + ': ' + row.test_status);
	}
	$('<div>').addClass('cfg-note').css('margin', '2px 0 0')
		.text(meta.filter(function(part) { return part !== ''; }).join(' · ')).appendTo(left);
	head.append(left);

	var actions = $('<div>').addClass('cfg-actions').css('margin', '0');
	actions.append(agentToolsButton(agentToolsT('Details'), 'agent_tools_toggle'));
	if (row.status === 'proposed' || row.status === 'quarantined') {
		// A binding is data: a person reviews the canonical spec and approves it.
		// A definition is compiled data too: a person reviews its source and
		// approves it. A patch is built by the Coding agent on the chosen machine.
		if (row.kind === 'binding' || row.kind === 'definition' || row.kind === 'gesture' || row.kind === 'plan') {
			if (row.status === 'proposed') {
				actions.append(agentToolsButton(agentToolsT('Approve'), 'agent_tools_approve'));
			}
		}
		else {
			actions.append(agentToolsButton(agentToolsT('Build'), 'agent_tools_build'));
		}
	}
	if (row.status === 'tested') {
		actions.append(agentToolsButton(agentToolsT('Approve'), 'agent_tools_approve'));
	}
	if (row.status === 'proposed' || row.status === 'tested' || row.status === 'approved') {
		actions.append(agentToolsButton(agentToolsT('Reject'), 'agent_tools_reject'));
	}
	if (row.status === 'approved') {
		actions.append(agentToolsButton(agentToolsT('Merge'), 'agent_tools_merge'));
	}
	if (row.status === 'merged' && (row.kind === 'binding' || row.kind === 'definition' || row.kind === 'gesture' || row.kind === 'plan')) {
		actions.append(agentToolsButton(agentToolsT('Disable'), 'agent_tools_disable'));
	}
	head.append(actions);
	box.append(head);

	var details = $('<div>').addClass('agent_tools_details')
		.css({ display: 'none', marginTop: '6px' });
	if (row.kind === 'binding' || row.kind === 'plan') {
		$('<pre>').addClass('agent_tools_spec')
			.css({ 'white-space': 'pre-wrap', margin: 0 })
			.text(agentToolsSpecText(row.spec)).appendTo(details);
	}
	else if (row.kind === 'gesture') {
		$('<div>').addClass('cfg-note').css('margin', '0 0 4px')
			.text(agentToolsT('Gesture')).appendTo(details);
		$('<pre>').addClass('agent_tools_spec')
			.css({ 'white-space': 'pre-wrap', margin: 0 })
			.text(agentToolsSpecText(row.spec)).appendTo(details);
	}
	else if (row.kind === 'definition') {
		$('<div>').addClass('cfg-note').css('margin', '0 0 4px')
			.text(agentToolsT('Definition source')).appendTo(details);
		$('<pre>').addClass('agent_tools_definition')
			.css({ 'white-space': 'pre-wrap', margin: 0 })
			.text(agentToolsDefinitionSource(row.spec)).appendTo(details);
	}
	else {
		$('<div>').addClass('cfg-note').css('margin', '0 0 4px').text(agentToolsT('Files')).appendTo(details);
		$('<pre>').addClass('agent_tools_files')
			.css({ 'white-space': 'pre-wrap', margin: '0 0 6px' })
			.text(agentToolsFilesText(row.files)).appendTo(details);
		$('<div>').addClass('cfg-note').css('margin', '0 0 4px').text(agentToolsT('Test log')).appendTo(details);
		$('<pre>').addClass('agent_tools_testlog')
			.css({ 'white-space': 'pre-wrap', margin: 0 })
			.text(row.test_log || '').appendTo(details);
	}
	box.append(details);

	if (row.status === 'building') {
		$('<div>').addClass('cfg-note').css('margin', '4px 0 0')
			.text(agentToolsT('Building…')).appendTo(box);
	}
	return box;
}

function agentToolsPaint(rows) {
	var box = $('#agent_tools_rows');
	if (!box.length) { return; }
	var filter = $('#agent_tools_filter').val() || '';
	var shown = filter ? rows.filter(function(row) { return row.status === filter; }) : rows;

	// A build is in flight whenever any row is building, even when the filter
	// hides it, so the poll keeps running until the Coding agent finishes.
	var building = rows.some(function(row) { return row.status === 'building'; });
	if (building) { agentToolsPollSoon(); }

	if (!shown.length) {
		box.text(filter
			? agentToolsT('No tools with that status.')
			: agentToolsT('No tools yet. The Guide proposes one when it needs an ability it does not have.'));
		return;
	}
	box.empty();
	shown.forEach(function(row) { box.append(agentToolsRow(row)); });
}

// A plan rule carries a review date. The panel says which rules are due or
// overdue beside the list, so a rule that no longer matches the house is seen
// and disabled rather than quietly trusted.
function agentToolsPaintReview(list) {
	var box = $('#agent_tools_review');
	if (!box.length) { return; }
	if (!Array.isArray(list) || !list.length) { box.text(''); return; }
	var parts = list.map(function(item) {
		var ms = Number(item && item.review_after);
		var day = (isFinite(ms) && ms > 0) ? new Date(ms).toLocaleDateString() : '';
		var when = item && item.expired ? agentToolsT('overdue') : agentToolsT('review by');
		return (item && item.name ? item.name : '') + (day ? ' (' + when + ' ' + day + ')' : '');
	});
	box.text(agentToolsT('Plan rules to review') + ': ' + parts.join('; '));
}

function agentToolsRender(r) {
	var box = $('#agent_tools_rows');
	if (!box.length) { return; }
	if (r && r.ok === 0) {
		agentToolsSay(r.error || agentToolsT('The tools could not be read.'));
		box.text(r.error || agentToolsT('The tools could not be read.'));
		return;
	}
	agentToolsCache = agentToolsRows(r);
	agentToolsPaintReview(r && r.plans_review);
	agentToolsPaint(agentToolsCache);
}

function agentToolsSay(text) {
	$('#agent_tools_status').text(text || '');
}

function agentToolsSourceSay(text) {
	$('#agent_tools_source_status').text(text || '');
}

// The person's own jawncode path. The server checks the fingerprint unlock and
// files a `proposed` definition row; this never approves or merges anything. A
// new macro on a locked screen is refused by name, so the box says how to unlock
// rather than showing the raw domain code.
function agentToolsProposeSource() {
	var source = $('#agent_tools_source').val() || '';
	if (!source.replace(/\s+/g, '').length) {
		agentToolsSourceSay(agentToolsT('Type a jawncode source first.'));
		return;
	}
	agentToolsSourceSay(agentToolsT('Working…'));
	$.post(agentToolsRoutes.request, {
		kind: 'definition',
		source: source,
		// Name this screen so the server keys the fingerprint unlock off it. The
		// panel never says whether it is unlocked; the server checks the reveal
		// row for this device (jawnDeviceUuid, the same value the media padlocks send).
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
	}, function(res) {
		if (res && res.ok === 0) {
			if (res.error === 'macro_authoring_requires_fingerprint') {
				agentToolsSourceSay(agentToolsT('A source that declares a new macro needs the fingerprint unlock on this screen. Unlock it, then propose the source again.'));
				return;
			}
			agentToolsSourceSay((res && (res.message || res.error)) || agentToolsT('The source was refused.'));
			return;
		}
		agentToolsSourceSay(agentToolsT('Proposed. Approve it below when you are ready; nothing runs until you also Merge it.'));
		$('#agent_tools_source').val('');
		agentToolsRefresh();
	}).fail(function() {
		agentToolsSourceSay(agentToolsT('The source could not be sent.'));
	});
}

function agentToolsRefresh() {
	var box = $('#agent_tools_rows');
	if (!box.length) { return; }
	$.getJSON(agentToolsRoutes.list)
		.done(agentToolsRender)
		.fail(function() { agentToolsRender({ ok: 0, error: agentToolsT('No answer from the house.') }); });
}

// Poll while the Coding agent builds. The list answers with the row's status,
// so the poll stops as soon as nothing is building.
var agentToolsPollTimer = null;
function agentToolsPollSoon() {
	if (agentToolsPollTimer) { return; }
	agentToolsPollTimer = setTimeout(function() {
		agentToolsPollTimer = null;
		agentToolsRefresh();
	}, 3000);
}

function agentToolsFind(uuid) {
	for (var i = 0; i < agentToolsCache.length; i++) {
		if ((agentToolsCache[i].uuid || '') === uuid) { return agentToolsCache[i]; }
	}
	return null;
}

function agentToolsAsk(action, name, device) {
	switch (action) {
		case 'build':
			return agentToolsT('Ask the Coding agent on the chosen machine to build this tool?') + ' ' + name + ' — ' + device;
		case 'approve':
			return agentToolsT('Approve this tool? A patch has passed its test; a binding or definition is the spec the Guide will run, a gesture is the action it runs on the screen, and a plan is a rule the Guide will use for data questions. It still waits for Merge.') + ' ' + name;
		case 'reject':
			return agentToolsT('Reject this tool? It will not be built or merged.') + ' ' + name;
		case 'merge':
			return agentToolsT('Merge this tool on the chosen device? A binding or plan becomes house data at once; a patch is built and merged on that machine.') + ' ' + name + ' — ' + device;
		case 'disable':
			return agentToolsT('Disable this tool? The Guide will stop using it, including a plan it answers data questions with.') + ' ' + name;
	}
	return agentToolsT('Do this?') + ' ' + name;
}

function agentToolsAct(action, uuid) {
	var row = agentToolsFind(uuid) || {};
	var name = row.name || uuid || '';
	var device = $('#agent_tools_merge_device').val() || '';
	jawnosConfirm(agentToolsAsk(action, name, device), function() {
		var data = { uuid: uuid };
		if (action === 'merge' || action === 'build') { data.device = device; }
		agentToolsSay(agentToolsT('Working…'));
		$.post(agentToolsRoutes[action], data, function(res) {
			if (res && res.ok === 0) {
				agentToolsSay((res && res.error) || agentToolsT('The action was refused.'));
				return;
			}
			if (action === 'build' && res && res.builder) {
				agentToolsSay(agentToolsT('Sent to') + ' ' + res.builder + ' ' + agentToolsT('to build; this row updates when it finishes.'));
			}
			else {
				agentToolsSay('');
			}
			agentToolsRefresh();
		}).fail(function() {
			agentToolsSay(agentToolsT('The action could not be sent.'));
		});
	});
}

$(document).on('click', '#agent_tools_refresh', function() {
	agentToolsSay('');
	agentToolsRefresh();
});

$(document).on('change', '#agent_tools_filter', function() {
	agentToolsPaint(agentToolsCache);
});

$(document).on('click', '.agent_tools_toggle', function() {
	$(this).closest('.agent_tools_row').find('.agent_tools_details').toggle();
});

$(document).on('click', '.agent_tools_build', function() {
	agentToolsAct('build', $(this).closest('.agent_tools_row').attr('data-uuid'));
});

$(document).on('click', '.agent_tools_approve', function() {
	agentToolsAct('approve', $(this).closest('.agent_tools_row').attr('data-uuid'));
});

$(document).on('click', '.agent_tools_reject', function() {
	agentToolsAct('reject', $(this).closest('.agent_tools_row').attr('data-uuid'));
});

$(document).on('click', '.agent_tools_merge', function() {
	agentToolsAct('merge', $(this).closest('.agent_tools_row').attr('data-uuid'));
});

$(document).on('click', '.agent_tools_disable', function() {
	agentToolsAct('disable', $(this).closest('.agent_tools_row').attr('data-uuid'));
});

$(document).on('click', '#agent_tools_propose_source', agentToolsProposeSource);

// Opening the QA tab asks the list fresh; returning to a Plat window left on
// it does too, rather than showing a row that moved while it was closed.
$(document).on('click', '#plat_setting_list .cfg_tab_toggle[tab="plat_qa"]', function() {
	agentToolsRefresh();
});
$(function() {
	if ($('#agent_tools_rows').length && $('#agent_tools_rows').is(':visible')) { agentToolsRefresh(); }
});

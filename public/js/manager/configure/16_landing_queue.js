// ---- landing queue (Configure -> Plat -> QA) -------------------------------
// The developer's landing queue, read on the machine chosen for the nightly QA
// run. Live and the last few finished tickets stay on the card; History is a
// drawer of 50 at a time with a From/To range and a 1,000-ticket splice. A
// ticket's branch, reason and times are data, so every value is written with
// .text(), never as markup. The server caps each history response at 1,000
// tickets and the 30-second refresh asks for the summary only.
function landQueueT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

var landQueueTimer = null;
var landQueueSummaryBusy = false;
var landQueueHistoryBusy = false;
var landQueueHistory = { offset: 0, limit: 50, start: '', end: '', total: 0, splice: 1000 };

function landQueueNumber(value, fallback) {
	var n = Number(value);
	return isFinite(n) ? n : (fallback || 0);
}

function landQueueCounts(data) {
	var counts = (data && data.counts) || {};
	var order = ['running', 'queued', 'landed', 'refused', 'blocked', 'superseded', 'unknown'];
	var words = {
		running: 'running', queued: 'queued', landed: 'landed', refused: 'refused',
		blocked: 'blocked', superseded: 'superseded', unknown: 'unknown'
	};
	var parts = [];
	order.forEach(function(key) {
		var n = landQueueNumber(counts[key], 0);
		if (n > 0 || key === 'running' || key === 'queued') {
			parts.push(n.toLocaleString() + ' ' + landQueueT(words[key]));
		}
	});
	return parts.join(' · ');
}

function landQueueTime(seconds) {
	var n = Number(seconds);
	if (!n || !isFinite(n)) { return '—'; }
	var d = new Date(n * 1000);
	if (isNaN(d.getTime())) { return '—'; }
	return d.toLocaleString();
}

function landQueueAge(seconds) {
	var n = Number(seconds);
	if (!n || !isFinite(n)) { return ''; }
	var s = Math.max(0, Math.floor(Date.now() / 1000 - n));
	if (s < 60) { return s + 's'; }
	if (s < 3600) { return Math.floor(s / 60) + 'm'; }
	if (s < 86400) { return Math.floor(s / 3600) + 'h'; }
	return Math.floor(s / 86400) + 'd';
}

// How long a running ticket has been in flight, at two units so a wave in
// its suite reads as progress that moves ("3m 12s"), refreshed each paint.
function landQueueElapsed(seconds) {
	var n = Number(seconds);
	if (!n || !isFinite(n)) { return ''; }
	var s = Math.max(0, Math.floor(Date.now() / 1000 - n));
	if (s < 60) { return s + 's'; }
	var m = Math.floor(s / 60);
	if (m < 60) { return m + 'm ' + (s % 60) + 's'; }
	return Math.floor(m / 60) + 'h ' + (m % 60) + 'm';
}

function landQueuePhaseNote(ticket) {
	var words = { integrating: 'integrating', suite: 'in its suite', pushing: 'pushing' };
	var word = words[ticket.phase];
	if (!word) { return ''; }
	var note = landQueueT(word);
	if (ticket.phase === 'suite') {
		if (ticket.scope === 'full') { note += ' (' + landQueueT('full') + ')'; }
		else if (ticket.tests) { note += ' · ' + ticket.tests + ' ' + landQueueT('tests'); }
	}
	return note;
}

function landQueueStateWord(state) {
	var words = {
		queued: 'Queued', running: 'Running', landed: 'Landed', refused: 'Refused',
		blocked: 'Blocked', superseded: 'Superseded', unknown: 'Unknown'
	};
	return landQueueT(words[state] || state || '');
}

function landQueueSay(text) {
	$('#landing_queue_status').text(text || '');
}

function landQueueRow(ticket, withTimes) {
	var row = $('<div>').addClass('landing_queue_row')
		.css({ borderBottom: '1px solid rgba(128,128,128,.25)', padding: '4px 0', 'overflow-wrap': 'anywhere' });
	var head = $('<div>').addClass('cfg-row')
		.css({ 'align-items': 'baseline', gap: '6px', 'flex-wrap': 'wrap' });
	if (ticket.position) {
		$('<span>').addClass('cfg-note').text('#' + ticket.position).appendTo(head);
	}
	// A running ticket whose coordinator pid is gone on the queue's machine
	// is not work in flight: the next drain requeues it. Say so stale, rather
	// than dressing a dead wave as a live one. pid_alive is only ever 0 or 1
	// (never guessed remotely), so absence stays a plain Running.
	var stale = ticket.state === 'running' && !!ticket.pid && ticket.pid_alive === 0;
	$('<strong>').text(stale ? landQueueT('Stale running') : landQueueStateWord(ticket.state)).appendTo(head);
	$('<span>').text(ticket.id || '').appendTo(head);
	$('<span>').text(ticket.branch || '').css({ 'font-family': 'monospace' }).appendTo(head);
	row.append(head);

	var meta = [];
	if (ticket.box || ticket.agent) {
		meta.push([ticket.box, ticket.agent].filter(function(v) { return !!v; }).join('/'));
	}
	if (ticket.state === 'running') {
		var phase = landQueuePhaseNote(ticket);
		if (phase) { meta.push(phase); }
		var elapsed = landQueueElapsed(ticket.started_at || ticket.start_time);
		if (elapsed) { meta.push(landQueueT('for') + ' ' + elapsed); }
		if (Number(ticket.attempts) > 1) {
			meta.push(landQueueT('attempt') + ' ' + ticket.attempts);
		}
	}
	if (ticket.state === 'running' && ticket.pid) {
		if (ticket.pid_alive === 0) {
			meta.push(landQueueT('coordinator pid') + ' ' + ticket.pid + ' ' + landQueueT('gone'));
		}
		else {
			meta.push('pid ' + ticket.pid);
		}
	}
	if (ticket.submitted_at) { meta.push(landQueueT('waiting') + ' ' + landQueueAge(ticket.submitted_at)); }
	if (withTimes) { meta.push(landQueueTime(ticket.start_time) + ' - ' + landQueueTime(ticket.end_time)); }
	if (ticket.reason) { meta.push(ticket.reason); }
	if (meta.length) {
		$('<div>').addClass('cfg-note').css({ margin: '1px 0 0' }).text(meta.join(' · ')).appendTo(row);
	}
	return row;
}

function landQueuePaintList(selector, tickets, emptyText, withTimes) {
	var box = $(selector);
	if (!box.length) { return; }
	box.empty();
	if (!Array.isArray(tickets) || !tickets.length) {
		box.text(emptyText);
		return;
	}
	tickets.forEach(function(ticket) { box.append(landQueueRow(ticket, withTimes)); });
}

function landQueuePaintSummary(data) {
	if (!data || data.ok === 0) {
		landQueueSay((data && data.error) || landQueueT('The landing queue could not be read.'));
		return;
	}
	var auth = data.authority || {};
	var source = '';
	if (data.empty) {
		source = landQueueT('No landing queue on this machine');
	}
	else if (auth.off) {
		source = landQueueT('QA nightly is off; showing this machine');
	}
	else if (auth.label || auth.hostname) {
		source = landQueueT('Queue on') + ' ' + (auth.label || auth.hostname);
	}
	$('#landing_queue_source').text(source);

	var line = landQueueCounts(data);
	if (data.generated_at) {
		line += (line ? ' · ' : '') + landQueueT('updated') + ' ' + landQueueAge(data.generated_at) + ' ' + landQueueT('ago');
	}
	$('#landing_queue_counts').text(line);
	$('#landing_queue_history_status').text(
		data.history_total ? landQueueNumber(data.history_total, 0).toLocaleString() + ' ' + landQueueT('tickets') : ''
	);

	landQueuePaintList('#landing_queue_live', data.live, landQueueT('Nothing is queued or running.'), false);
	landQueuePaintList('#landing_queue_recent', data.recent, landQueueT('Nothing has finished yet.'), true);
}

function landQueuePaintHistory(data) {
	var box = $('#landing_queue_history_rows');
	if (!box.length) { return; }
	if (!data || data.ok === 0) {
		box.text((data && data.error) || landQueueT('The history could not be read.'));
		return;
	}
	var rows = data.history || [];
	box.empty();
	if (!rows.length) {
		box.text(landQueueT('No tickets in that range.'));
	}
	rows.forEach(function(ticket) { box.append(landQueueRow(ticket, true)); });

	var offset = landQueueNumber(data.history_offset, 0);
	var limit = landQueueNumber(data.history_limit, landQueueHistory.limit);
	var total = landQueueNumber(data.history_total, 0);
	var splice = landQueueNumber(data.history_splice, 1000);
	landQueueHistory.offset = offset;
	landQueueHistory.limit = limit;
	landQueueHistory.total = total;
	landQueueHistory.splice = splice;

	var first = total ? offset + 1 : 0;
	var last = Math.min(offset + rows.length, total);
	var spliceStart = Math.floor(offset / splice) * splice + 1;
	var spliceEnd = Math.min(spliceStart + splice - 1, total);
	$('#landing_queue_history_page').text(
		first + '–' + last + ' ' + landQueueT('of') + ' ' + total
		+ ' (' + landQueueT('splice') + ' ' + spliceStart + '–' + spliceEnd + ')'
	);
	$('#landing_queue_history_prev').prop('disabled', offset <= 0);
	$('#landing_queue_history_next').prop('disabled', offset + rows.length >= total);
	$('#landing_queue_history_splice').prop('disabled', offset + rows.length >= total);
}

function landQueueFetchSummary() {
	if (landQueueSummaryBusy) { return; }
	landQueueSummaryBusy = true;
	$.getJSON('/manager/agent_tools/landing_queue', { summary: 1 })
		.done(landQueuePaintSummary)
		.fail(function() { landQueueSay(landQueueT('No answer from the house.')); })
		.always(function() { landQueueSummaryBusy = false; });
}

function landQueueFetchHistory() {
	if (landQueueHistoryBusy) { return; }
	landQueueHistoryBusy = true;
	var params = { history: 1, offset: landQueueHistory.offset, limit: landQueueHistory.limit };
	if (landQueueHistory.start) { params.start = landQueueHistory.start; }
	if (landQueueHistory.end) { params.end = landQueueHistory.end; }
	$.getJSON('/manager/agent_tools/landing_queue', params)
		.done(landQueuePaintHistory)
		.fail(function() { $('#landing_queue_history_rows').text(landQueueT('No answer from the house.')); })
		.always(function() { landQueueHistoryBusy = false; });
}

function landQueueRefresh() {
	landQueueFetchSummary();
}

function landQueueNudge() {
	if (!landQueueVisible()) { return; }
	landQueueFetchSummary();
	if ($('#landing_queue_history').is(':visible')) { landQueueFetchHistory(); }
}

function landQueueVisible() {
	return $('#landing_queue_card').length > 0 && $('#plat_qa').is(':visible');
}

function landQueueStart() {
	if (landQueueTimer) { return; }
	if (!landQueueVisible() || document.hidden) { return; }
	landQueueTimer = setInterval(landQueueFetchSummary, 30000);
	landQueueFetchSummary();
}

function landQueueStop() {
	if (landQueueTimer) {
		clearInterval(landQueueTimer);
		landQueueTimer = null;
	}
}

function landQueueMaybeStart() {
	if (landQueueVisible() && !document.hidden) { landQueueStart(); }
	else { landQueueStop(); }
}

function landQueueLocalEpoch(value) {
	if (!value) { return ''; }
	var ms = Date.parse(value);
	if (!isFinite(ms)) { return ''; }
	return Math.floor(ms / 1000);
}

$(document).on('click', '#landing_queue_refresh', function() {
	landQueueSay('');
	landQueueFetchSummary();
});

$(document).on('click', '#landing_queue_history_toggle', function() {
	var box = $('#landing_queue_history');
	if (box.is(':visible')) {
		box.hide();
		return;
	}
	box.show();
	landQueueHistory.offset = 0;
	landQueueFetchHistory();
});

$(document).on('click', '#landing_queue_history_apply', function() {
	landQueueHistory.start = landQueueLocalEpoch($('#landing_queue_start').val());
	landQueueHistory.end = landQueueLocalEpoch($('#landing_queue_end').val());
	landQueueHistory.offset = 0;
	landQueueFetchHistory();
});

$(document).on('click', '#landing_queue_history_clear', function() {
	$('#landing_queue_start').val('');
	$('#landing_queue_end').val('');
	landQueueHistory.start = '';
	landQueueHistory.end = '';
	landQueueHistory.offset = 0;
	landQueueFetchHistory();
});

$(document).on('click', '#landing_queue_history_prev', function() {
	landQueueHistory.offset = Math.max(0, landQueueHistory.offset - landQueueHistory.limit);
	landQueueFetchHistory();
});

$(document).on('click', '#landing_queue_history_next', function() {
	if (landQueueHistory.offset + landQueueHistory.limit < landQueueHistory.total) {
		landQueueHistory.offset += landQueueHistory.limit;
		landQueueFetchHistory();
	}
});

$(document).on('click', '#landing_queue_history_splice', function() {
	var splice = landQueueHistory.splice || 1000;
	var next = (Math.floor(landQueueHistory.offset / splice) + 1) * splice;
	if (next < landQueueHistory.total) {
		landQueueHistory.offset = next;
		landQueueFetchHistory();
	}
});

$(document).on('click', '#plat_setting_list .cfg_tab_toggle', function() {
	if ($(this).attr('tab') === 'plat_qa') { landQueueMaybeStart(); }
	else { landQueueStop(); }
});

$(document).on('visibilitychange', function() {
	landQueueMaybeStart();
});

$(function() {
	if (landQueueVisible()) { landQueueMaybeStart(); }
});

// ---- landing queue (IDE Claims -> Land subpill) -----------------------------
// The developer's landing queue, read on the machine chosen for the nightly QA
// run. Live and the last few finished tickets stay on the card; History is a
// drawer of 50 at a time with a From/To range and a 1,000-ticket splice. A
// ticket's branch, reason and times are data, so every value is written with
// .text(), never as markup. The server caps each history response at 1,000
// tickets and the 30-second refresh asks for the summary only.
//
// The pane lives in the IDE window's Claims pane, as the Land subpill, so every
// query is scoped to that window; a page can have two IDE windows open, each
// with its own pane.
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

function landQueueWin(win) {
	if (typeof ideWind === 'function') {
		var w = ideWind(win);
		if (w.length) { return w; }
		if (typeof ideFrontWindow === 'function') {
			w = ideFrontWindow();
			if (w.length) { return w; }
		}
	}
	return $('.wind[app="ide"]').last();
}

function landQueueFind(win, selector) {
	var w = landQueueWin(win);
	return w.length ? w.find(selector) : $();
}

// The first summary can wait on the QA machine, so the Land pane covers itself
// with the same loading pane the pill switch paints (templates/ide.html.ep)
// until the first answer lands. Later polls and relays refresh quietly.
function landQueueLoadingShow(win) {
	var pane = landQueueFind(win, '#ide_land');
	if (!pane.length) { return; }
	pane.find('.ide_land_loading').remove();
	var box = $('<div class="ide_mode_loading ide_land_loading" role="status" aria-live="polite"></div>');
	box.append($('<span class="ide_mode_loading_spinner" aria-hidden="true"></span>'));
	box.append($('<span class="ide_mode_loading_text"></span>').text(landQueueT('Loading the landing queue…')));
	pane.append(box);
}

function landQueueLoadingHide(win) {
	var w = landQueueWin(win);
	if (w.length) { w.find('.ide_land_loading').remove(); }
}

function landQueueLoaded(win) {
	var pane = landQueueFind(win, '#ide_land');
	return pane.length > 0 && (pane.attr('data-landed') || '') === '1';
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
		var total = landQueueNumber(ticket.tests, 0);
		var done = (ticket.tests_done === 0 || ticket.tests_done) ? landQueueNumber(ticket.tests_done, 0) : -1;
		if (done >= 0 && total > 0) {
			note = landQueueT('Tests') + ' ' + done + '/' + total;
		}
		else if (ticket.scope === 'full') { note += ' (' + landQueueT('full') + ')'; }
		else if (total) { note += ' · ' + total + ' ' + landQueueT('tests'); }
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

function landQueueSay(text, win) {
	landQueueFind(win, '#landing_queue_status').text(text || '');
}

function landQueueRow(ticket, withTimes) {
	var row = $('<div>').addClass('landing_queue_row');
	row.attr('data-landing-id', ticket.id || '');
	if (ticket.phase) { row.attr('data-phase', ticket.phase); }
	if (ticket.scope) { row.attr('data-scope', ticket.scope); }
	if (ticket.tests !== undefined && ticket.tests !== null) { row.attr('data-tests', ticket.tests); }
	if (ticket.tests_done !== undefined && ticket.tests_done !== null) { row.attr('data-tests-done', ticket.tests_done); }
	var head = $('<div>').addClass('landing_queue_row_head');
	if (ticket.position) {
		$('<span>').addClass('landing_queue_note').text('#' + ticket.position).appendTo(head);
	}
	// A running ticket whose coordinator pid is gone on the queue's machine
	// is not work in flight: the next drain requeues it. Say so stale, rather
	// than dressing a dead wave as a live one. pid_alive is only ever 0 or 1
	// (never guessed remotely), so absence stays a plain Running.
	var stale = ticket.state === 'running' && !!ticket.pid && ticket.pid_alive === 0;
	$('<strong>').text(stale ? landQueueT('Stale running') : landQueueStateWord(ticket.state)).appendTo(head);
	$('<span>').text(ticket.id || '').appendTo(head);
	if (ticket.state === 'landed' && ticket.version) {
		$('<span>').addClass('landing_queue_version').css({ 'font-family': 'monospace' }).text('v' + ticket.version).appendTo(head);
	}
	$('<span>').text(ticket.branch || '').css({ 'font-family': 'monospace' }).appendTo(head);
	row.append(head);

	var meta = [];
	if (ticket.box || ticket.agent) {
		meta.push([ticket.box, ticket.agent].filter(function(v) { return !!v; }).join('/'));
	}
	if (ticket.state === 'running') {
		var phase = landQueuePhaseNote(ticket);
		if (phase) { meta.push({ cls: 'landing_queue_phase', text: phase }); }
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
		var metaLine = $('<div>').addClass('landing_queue_note landing_queue_meta').css({ margin: '1px 0 0' });
		meta.forEach(function(part, i) {
			if (i) { metaLine.append(document.createTextNode(' · ')); }
			if (typeof part === 'string') { metaLine.append(document.createTextNode(part)); }
			else { metaLine.append($('<span>').addClass(part.cls).text(part.text)); }
		});
		metaLine.appendTo(row);
	}
	return row;
}

// Apply the small websocket progress frame in place: no summary fetch, no
// rebuilding of the other rows. Each entry names a ticket and its test counts.
function landQueueProgress(rows) {
	if (!Array.isArray(rows)) { return; }
	$('.wind[app="ide"]').each(function() {
		var w = $(this);
		if (!w.find('#ide_land').length) { return; }
		rows.forEach(function(item) {
			if (!item || !item.id) { return; }
			var id = String(item.id).replace(/"/g, '');
			var row = w.find('.landing_queue_row[data-landing-id="' + id + '"]');
			if (!row.length) { return; }
			var done = landQueueNumber(item.tests_done, -1);
			var total = landQueueNumber(item.tests, 0);
			if (done < 0) { return; }
			if (total > 0) { row.attr('data-tests', total); }
			row.attr('data-tests-done', done);
			var note = row.find('.landing_queue_phase');
			if (note.length) {
				var ticket = {
					phase: row.attr('data-phase') || item.phase || 'suite',
					scope: row.attr('data-scope') || item.scope || '',
					tests: total,
					tests_done: done
				};
				note.text(landQueuePhaseNote(ticket));
			}
		});
	});
}

function landQueuePaintList(win, selector, tickets, emptyText, withTimes) {
	var box = landQueueFind(win, selector);
	if (!box.length) { return; }
	box.empty();
	if (!Array.isArray(tickets) || !tickets.length) {
		box.text(emptyText);
		return;
	}
	tickets.forEach(function(ticket) { box.append(landQueueRow(ticket, withTimes)); });
}

function landQueuePaintSummary(data, win) {
	if (!data || data.ok === 0) {
		var err = (data && data.error) || landQueueT('The landing queue could not be read.');
		landQueueSay(err, win);
		landQueuePaintList(win, '#landing_queue_live', [], err, false);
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
	landQueueFind(win, '#landing_queue_source').text(source);

	var countsBox = landQueueFind(win, '#landing_queue_counts');
	countsBox.empty();
	var countsText = landQueueCounts(data);
	if (countsText) { countsBox.append(document.createTextNode(countsText)); }
	if (data.generated_at) {
		if (countsText) { countsBox.append(document.createTextNode(' · ')); }
		countsBox.append(document.createTextNode(landQueueT('updated') + ' '));
		// A .time span is repainted every second by the house clock, so the
		// age keeps moving between thirty-second polls instead of freezing.
		var stamp = $('<span>').addClass('time')
			.attr('timestamp', landQueueNumber(data.generated_at, 0) * 1000)
			.text(landQueueAge(data.generated_at));
		countsBox.append(stamp);
		countsBox.append(document.createTextNode(' ' + landQueueT('ago')));
	}
	landQueueFind(win, '#landing_queue_history_status').text(
		data.history_total ? landQueueNumber(data.history_total, 0).toLocaleString() + ' ' + landQueueT('tickets') : ''
	);

	landQueuePaintList(win, '#landing_queue_live', data.live, landQueueT('Nothing is queued or running.'), false);
	landQueuePaintList(win, '#landing_queue_recent', data.recent, landQueueT('Nothing has finished yet.'), true);
}

function landQueuePaintHistory(data, win) {
	var box = landQueueFind(win, '#landing_queue_history_rows');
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
	landQueueFind(win, '#landing_queue_history_page').text(
		first + '–' + last + ' ' + landQueueT('of') + ' ' + total
		+ ' (' + landQueueT('splice') + ' ' + spliceStart + '–' + spliceEnd + ')'
	);
	landQueueFind(win, '#landing_queue_history_prev').prop('disabled', offset <= 0);
	landQueueFind(win, '#landing_queue_history_next').prop('disabled', offset + rows.length >= total);
	landQueueFind(win, '#landing_queue_history_splice').prop('disabled', offset + rows.length >= total);
}

function landQueueFetchSummary(win) {
	if (landQueueSummaryBusy) { return; }
	var w = landQueueWin(win);
	if (!w.length || !w.find('#ide_land').length) { return; }
	landQueueSummaryBusy = true;
	var first = !landQueueLoaded(w);
	if (first) { landQueueLoadingShow(w); }
	$.getJSON('/manager/agent_tools/landing_queue', { summary: 1 })
		.done(function(data) { landQueuePaintSummary(data, w); })
		.fail(function() {
			landQueueSay(landQueueT('No answer from the house.'), w);
			landQueuePaintList(w, '#landing_queue_live', [], landQueueT('No answer from the house.'), false);
		})
		.always(function() {
			landQueueSummaryBusy = false;
			if (first) {
				w.find('#ide_land').attr('data-landed', '1');
				landQueueLoadingHide(w);
			}
		});
}

function landQueueFetchHistory(win) {
	if (landQueueHistoryBusy) { return; }
	var w = landQueueWin(win);
	if (!w.length || !w.find('#ide_land').length) { return; }
	landQueueHistoryBusy = true;
	var params = { history: 1, offset: landQueueHistory.offset, limit: landQueueHistory.limit };
	if (landQueueHistory.start) { params.start = landQueueHistory.start; }
	if (landQueueHistory.end) { params.end = landQueueHistory.end; }
	$.getJSON('/manager/agent_tools/landing_queue', params)
		.done(function(data) { landQueuePaintHistory(data, w); })
		.fail(function() { landQueueFind(w, '#landing_queue_history_rows').text(landQueueT('No answer from the house.')); })
		.always(function() { landQueueHistoryBusy = false; });
}

function landQueueRefresh(win) {
	landQueueFetchSummary(win);
}

function landQueueNudge() {
	$('.wind[app="ide"]').each(function() {
		var w = $(this);
		if (!landQueueVisible(w)) { return; }
		landQueueFetchSummary(w);
		if (w.find('#landing_queue_history').is(':visible')) { landQueueFetchHistory(w); }
	});
}

function landQueueVisible(win) {
	if (document.hidden) { return false; }
	if (win && win.length) {
		var pane = win.find('#ide_land');
		return pane.length > 0 && pane.closest('.claim_panel').hasClass('is_active');
	}
	return $('.wind[app="ide"] #ide_land').filter(function () {
		return $(this).closest('.claim_panel').hasClass('is_active');
	}).length > 0;
}

function landQueueStart(win) {
	if (landQueueTimer) { return; }
	if (!landQueueVisible(win)) { return; }
	landQueueTimer = setInterval(function () {
		var w = landQueueWin(win);
		if (!landQueueVisible(w)) { landQueueStop(); return; }
		landQueueFetchSummary(w);
	}, 30000);
	landQueueFetchSummary(win);
}

function landQueueStop() {
	if (landQueueTimer) {
		clearInterval(landQueueTimer);
		landQueueTimer = null;
	}
}

function landQueueMaybeStart(win) {
	if (landQueueVisible(win)) { landQueueStart(win); }
	else { landQueueStop(); }
}

// Boot for the IDE's Land subpill: the Claims pane calls this once the pane is there.
function ideLandBoot(win) {
	var w = landQueueWin(win);
	if (!w.length || !w.find('#ide_land').length) { return; }
	landQueueMaybeStart(w);
}

function landQueueLocalEpoch(value) {
	if (!value) { return ''; }
	var ms = Date.parse(value);
	if (!isFinite(ms)) { return ''; }
	return Math.floor(ms / 1000);
}

$(document).on('click', '#landing_queue_refresh', function() {
	var w = landQueueWin(this);
	landQueueSay('', w);
	landQueueFetchSummary(w);
});

$(document).on('click', '#landing_queue_history_toggle', function() {
	var w = landQueueWin(this);
	var box = w.find('#landing_queue_history');
	if (box.is(':visible')) {
		box.hide();
		return;
	}
	box.show();
	landQueueHistory.offset = 0;
	landQueueFetchHistory(w);
});

$(document).on('click', '#landing_queue_history_apply', function() {
	var w = landQueueWin(this);
	landQueueHistory.start = landQueueLocalEpoch(w.find('#landing_queue_start').val());
	landQueueHistory.end = landQueueLocalEpoch(w.find('#landing_queue_end').val());
	landQueueHistory.offset = 0;
	landQueueFetchHistory(w);
});

$(document).on('click', '#landing_queue_history_clear', function() {
	var w = landQueueWin(this);
	w.find('#landing_queue_start').val('');
	w.find('#landing_queue_end').val('');
	landQueueHistory.start = '';
	landQueueHistory.end = '';
	landQueueHistory.offset = 0;
	landQueueFetchHistory(w);
});

$(document).on('click', '#landing_queue_history_prev', function() {
	var w = landQueueWin(this);
	landQueueHistory.offset = Math.max(0, landQueueHistory.offset - landQueueHistory.limit);
	landQueueFetchHistory(w);
});

$(document).on('click', '#landing_queue_history_next', function() {
	var w = landQueueWin(this);
	if (landQueueHistory.offset + landQueueHistory.limit < landQueueHistory.total) {
		landQueueHistory.offset += landQueueHistory.limit;
		landQueueFetchHistory(w);
	}
});

$(document).on('click', '#landing_queue_history_splice', function() {
	var w = landQueueWin(this);
	var splice = landQueueHistory.splice || 1000;
	var next = (Math.floor(landQueueHistory.offset / splice) + 1) * splice;
	if (next < landQueueHistory.total) {
		landQueueHistory.offset = next;
		landQueueFetchHistory(w);
	}
});

$(document).on('visibilitychange', function() {
	if (document.hidden) { landQueueStop(); return; }
	landQueueMaybeStart();
});

$(function() {
	if (landQueueVisible()) { landQueueMaybeStart(); }
});

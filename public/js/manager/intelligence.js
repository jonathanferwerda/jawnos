// The Intelligence app: the house's AI token ledger, read-only except for the
// evaluation cadence and weekdays, as seven pills in one window - Overview,
// Agents, Evaluations, Providers, Cost, Rules and History. The window carries
// only the pill a person has open; pressing a pill fetches that pill's own HTML
// from the section route, so a closed pill is loaded and an open one is
// reloaded, without reading the other six. This script swaps what is shown,
// filters the evaluation rows, sorts the evaluation table, remembers the pill
// and range a person left, and sends a frequency or weekday change through the
// app's one cadence route. The Cost pill's balance chart is drawn and driven by
// the shared Configure scripts, so this only restores the window a person left
// when the Cost pill is opened.
var intelligenceSectionKey = 'intelligence_section';
var intelligenceSectionDefault = 'overview';
var intelligenceHistoryKey = 'intelligence_history_range';
var intelligenceHistoryDefault = '7d';

$(document).on('click', '#intelligence_toggle, .intelligence_toggle', function() {
	intelligenceOpener();
});

function intelligenceOpener(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	var section = '';
	try { section = localStorage.getItem(intelligenceSectionKey) || ''; } catch (e) { section = ''; }
	$.ajax({
		url: '/manager/intelligence',
		type: 'GET',
		data: { timestamp: timestamp, user_agent: navigator.userAgent, section: section },
		success: function(response) {
			if (!response) { return; }
			windowMaker(response.window || response);
			intelligenceRestore();
		}
	});
}

// --- the section pills -------------------------------------------------------
// One section at a time, scrolled sideways on a narrow window rather than
// wrapped, and the section left is remembered in this browser.
function intelligenceSectionNames() {
	var names = [];
	$('#intelligence .intelligence_section_pill').each(function() {
		var name = $(this).attr('data-section');
		if (name) { names.push(name); }
	});
	return names;
}

function intelligenceSectionShow(name, remember) {
	var names = intelligenceSectionNames();
	if (!names.length) { return; }
	if ($.inArray(name, names) < 0) { name = intelligenceSectionDefault; }
	if ($.inArray(name, names) < 0) { name = names[0]; }
	$('#intelligence .intelligence_section_pill').each(function() {
		var on = $(this).attr('data-section') == name;
		$(this).toggleClass('is-active', on).attr('aria-selected', on ? 'true' : 'false');
	});
	$('#intelligence .intelligence_section').each(function() {
		var on = $(this).attr('data-section') == name;
		$(this).toggleClass('is-active', on).prop('hidden', !on);
	});
	if (remember) {
		try { localStorage.setItem(intelligenceSectionKey, name); } catch (e) {}
	}
	$('#intelligence').attr('data-workspace-section', name);
	if (typeof jawnosWorkspaceRosterSync === 'function') { jawnosWorkspaceRosterSync(); }
	intelligenceClaimBoardWatch(name);
}

function intelligenceSectionRestore() {
	var name = '';
	try { name = localStorage.getItem(intelligenceSectionKey) || ''; } catch (e) { name = ''; }
	intelligenceSectionShow(name, false);
}

function intelligenceSectionActive() {
	var name = $('#intelligence .intelligence_section_pill.is-active').attr('data-section');
	return name || intelligenceSectionDefault;
}

// A pill's own HTML, fetched when the pill is pressed. A pill that is already
// open is fetched again, so pressing it reloads the contents; a pill that is
// closed is loaded for the first time. Only the pressed pill is asked for.
function intelligenceSectionLoad(name, done) {
	var holder = $('#intelligence .intelligence_section').filter(function() {
		return $(this).attr('data-section') === name;
	}).first();
	if (!holder.length) { if (done) { done(); } return; }
	if (holder.attr('loading') === 'yes') { return; }
	// The weekday menu is fixed-positioned outside the section, so a redraw of
	// the table would leave it pointing at a row that no longer exists.
	intelligenceDaysClose();
	holder.attr('loading', 'yes');
	$.ajax({
		url: '/manager/intelligence/section',
		type: 'GET',
		cache: false,
		data: { section: name },
		success: function(response) {
			holder.removeAttr('loading').attr('loaded', 'yes').html(response || '');
			intelligenceSectionReady(name);
			if (done) { done(); }
		},
		error: function() {
			holder.removeAttr('loading');
			if (done) { done(); }
		}
	});
}

// The parts of a freshly inserted pill that are kept in this browser, not in
// its markup: the History range, the evaluation sort and filter, the weekday
// labels and the Cost chart's window. Each is a no-op on the other pills.
function intelligenceSectionReady(name) {
	if (!name) { return; }
	intelligenceDayLabelsLoad();
	if (name === 'evaluations') {
		intelligenceEvalFilter('all');
		intelligenceSortRestore();
	}
	else if (name === 'history') {
		intelligenceHistoryRestore();
	}
	else if (name === 'rules') {
		intelligenceRulesNoteShow();
	}
	else if (name === 'guide') {
		if (typeof personaEditorInit === 'function') { personaEditorInit(); }
		if (typeof window.jawnosEyeTrackingGuideReady === 'function') { window.jawnosEyeTrackingGuideReady(); }
		if (typeof healthGuideStageEnvironment === 'function') {
			healthGuideStageEnvironment($('#intelligence_guide'));
		}
	}
	else if (name === 'cost') {
		if (typeof jawnosBalanceWindowRestore === 'function') {
			jawnosBalanceWindowRestore(document.getElementById('intelligence'));
		}
	}
}

// What a live redraw must put back after it replaces the Cost section: the
// currency each series was shown in and the period its chart had been stepped
// to. The window and provider survive already (localStorage and the house
// setting), so only these are lost with the markup.
function intelligenceBalanceView(holder) {
	var view = { currency: {}, period: {} };
	$(holder).find('.balance_series').each(function () {
		var series = $(this);
		var provider = series.attr('data-provider') || '';
		var picker = series.find('.currency_picker').first();
		if (picker.length) { view.currency[provider] = picker.val() || ''; }
		if (typeof jawnosBalanceNavPlot === 'function') {
			var plot = jawnosBalanceNavPlot(series);
			var offset = plot.length ? parseInt(plot.attr('data-offset'), 10) : 0;
			if (isFinite(offset) && offset !== 0) {
				view.period[provider] = { window: plot.attr('window') || '1d', offset: offset };
			}
		}
	});
	return view;
}

function intelligenceBalanceViewRestore(holder, view) {
	$(holder).find('.balance_series').each(function () {
		var series = $(this);
		var provider = series.attr('data-provider') || '';
		var code = view.currency[provider] || '';
		if (!code) { return; }
		var picker = series.find('.currency_picker').first();
		if (!picker.length || picker.val() === code) { return; }
		var known = false;
		picker.find('option').each(function () {
			if ($(this).attr('value') === code) { known = true; }
		});
		if (!known) { return; }
		picker.val(code);
		if (typeof jawnosCurrencyApply === 'function') { jawnosCurrencyApply(picker[0]); }
	});
	if (typeof jawnosBalancePeriodLoad !== 'function') { return; }
	$(holder).find('.balance_series').each(function () {
		var provider = $(this).attr('data-provider') || '';
		var period = view.period[provider];
		if (period) { jawnosBalancePeriodLoad(this, period.window, period.offset); }
	});
}

// The balance reader runs on the house's elected machine, so a fresh reading
// reaches this browser as a push rather than a press. Redraw the Cost pill when
// it is the section on screen, keeping the reader's place; another pill, or a
// window that is closed, has nothing to update.
function intelligenceBalancePushed(at) {
	var win = $('#intelligence');
	if (!win.length || !win.is(':visible')) { return; }
	if (intelligenceSectionActive() !== 'cost') { return; }
	var holder = win.find('.intelligence_section[data-section="cost"]').first();
	var top = holder.scrollTop();
	var view = intelligenceBalanceView(holder);
	intelligenceSectionLoad('cost', function () {
		holder.scrollTop(top);
		intelligenceBalanceViewRestore(holder, view);
	});
}

// --- the claim board, live while Agents is open -------------------------------
// The board lives in the checkout's own files, written by agents outside this
// server, so the open Agents pill polls its small signature route every couple
// of seconds and swaps the chart only when the signature changed. A closed
// window or another pill stops the timer; opening Agents starts it again.
var intelligenceClaimBoardTimer = null;
var intelligenceClaimBoardBusy = false;
var intelligenceClaimBoardInterval = 2000;

function intelligenceClaimBoardStop() {
	if (intelligenceClaimBoardTimer) {
		clearInterval(intelligenceClaimBoardTimer);
		intelligenceClaimBoardTimer = null;
	}
}

function intelligenceClaimBoardWatch(name) {
	if (name !== 'agents') { intelligenceClaimBoardStop(); return; }
	if (intelligenceClaimBoardTimer) { return; }
	intelligenceClaimBoardTimer = setInterval(intelligenceClaimBoardRefresh, intelligenceClaimBoardInterval);
}

function intelligenceClaimBoardPushed(signature) {
	if (intelligenceClaimBoardBusy) { setTimeout(intelligenceClaimBoardRefresh, 400); return; }
	var box = $('#intelligence_claim_board');
	if (signature && box.length && (box.attr('data-signature') || '') === signature) { return; }
	intelligenceClaimBoardRefresh();
}

function intelligenceClaimBoardRefresh() {
	if (intelligenceClaimBoardBusy || document.hidden) { return; }
	var win = $('#intelligence');
	if (!win.length) { intelligenceClaimBoardStop(); return; }
	var box = $('#intelligence_claim_board');
	if (!box.length || !win.is(':visible')) { return; }
	intelligenceClaimBoardBusy = true;
	$.ajax({
		url: '/manager/intelligence/claims',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function(response) {
			box = $('#intelligence_claim_board');
			if (!box.length || !response || !response.ok) { return; }
			var signature = response.signature || '';
			if (!signature || signature === (box.attr('data-signature') || '')) { return; }
			if (typeof response.html !== 'string') { return; }
			box.html(response.html);
			box.attr('data-signature', signature);
		},
		complete: function() {
			intelligenceClaimBoardBusy = false;
		}
	});
}

// --- the History ranges ------------------------------------------------------
function intelligenceHistoryNames() {
	var names = [];
	$('#intelligence .intelligence_filter_pill[data-history-range]').each(function() {
		var name = $(this).attr('data-history-range');
		if (name) { names.push(name); }
	});
	return names;
}

function intelligenceHistoryShow(range, remember) {
	var names = intelligenceHistoryNames();
	if (!names.length) { return; }
	if ($.inArray(range, names) < 0) { range = intelligenceHistoryDefault; }
	if ($.inArray(range, names) < 0) { range = names[0]; }
	$('#intelligence .intelligence_filter_pill[data-history-range]').each(function() {
		$(this).toggleClass('is-active', $(this).attr('data-history-range') == range);
	});
	$('#intelligence .intelligence_history_panel').each(function() {
		$(this).toggleClass('is-active', $(this).attr('data-history-range-panel') == range);
	});
	if (remember) {
		try { localStorage.setItem(intelligenceHistoryKey, range); } catch (e) {}
	}
}

function intelligenceHistoryRestore() {
	var range = '';
	try { range = localStorage.getItem(intelligenceHistoryKey) || ''; } catch (e) { range = ''; }
	intelligenceHistoryShow(range, false);
}

// --- the evaluation filter ---------------------------------------------------
// Each scope wears one state; a pill shows only the rows of that state, while
// All shows every row.
function intelligenceEvalFilter(state) {
	if (!state) { state = 'all'; }
	$('#intelligence .intelligence_filter_pill[data-eval-filter]').each(function() {
		$(this).toggleClass('is-active', $(this).attr('data-eval-filter') == state);
	});
	$('#intelligence tr[data-eval-state]').each(function() {
		$(this).toggle(state == 'all' || $(this).attr('data-eval-state') == state);
	});
}

// --- changing a scope's frequency -------------------------------------------
// The cadence setting, the weekdays and the Minion schedule are one thing: the
// route saves any weekdays in the same request and calls evaluation_cadence_apply,
// then answers with what now exists, not what was asked for.
function intelligenceNote(text) {
	var note = $('#intelligence .intelligence_note').first();
	if (!note.length) { return; }
	note.text(text || '');
}

function intelligenceCadenceSave(scope, cadence, days) {
	if (!scope) { return; }
	intelligenceNote('');
	var payload = { app: scope, cadence: cadence };
	if (typeof days !== 'undefined') { payload.days = days; }
	$.ajax({
		url: '/manager/intelligence/cadence',
		type: 'POST',
		dataType: 'json',
		data: payload,
		success: function(response) {
			var row = $('#intelligence .intelligence_cadence').filter(function() {
				return $(this).attr('data-scope') === scope;
			}).first().closest('tr');
			if (response && typeof response.days !== 'undefined') {
				var keep = String(response.days).split(',').filter(function(v) { return v !== '' && v !== 'none'; });
				intelligenceDaysPaint(row.find('.intelligence_days_button'), keep);
				row.children('td').eq(2).attr('data-sort', row.find('.intelligence_days_button').text().toLowerCase());
				if (intelligenceDaysOwner && intelligenceDaysOwner.closest('tr')[0] === row[0]) { intelligenceDaysCheck(keep); }
			}
			if (response && (response.ok === 0 || response.ok === 'no')) {
				if (response.cadence) { row.find('.intelligence_cadence').val(response.cadence); }
				intelligenceNote(response.error || jawnosT('Could not change the evaluation frequency.'));
				return;
			}
			var now = (response && response.cadence) ? response.cadence : cadence;
			row.find('.intelligence_cadence').val(now);
			var daysOn = (now === 'daily' || now === 'weekly');
			// The weekday picker is only a second control when it applies: an off,
			// hourly or monthly scope cannot have weekdays, so it shows a dash. The
			// cell stays in the table so every column keeps its own header.
			row.find('.intelligence_days_button').prop('disabled', !daysOn).prop('hidden', !daysOn);
			row.find('.intelligence_days_none').prop('hidden', daysOn);
			if (!daysOn) { intelligenceDaysClose(); }
			row.children('td').eq(1).attr('data-sort', row.find('.intelligence_cadence option:selected').text().toLowerCase());
			row.children('td').eq(2).attr('data-sort', daysOn ? row.find('.intelligence_days_button').text().toLowerCase() : '—');
			row.children('td').eq(3).attr('data-sort', (response && response.next_run) ? response.next_run : 9999999999999);
			var next = row.find('.intelligence_next_run').first();
			if (response && response.next_run) {
				next.text(new Date(response.next_run * 1000).toLocaleString());
			}
			else {
				next.text('—');
			}
			var state = (now === 'off') ? 'idle' : ((now === 'each_run') ? 'on_demand' : 'scheduled');
			row.attr('data-eval-state', state);
			var active = $('#intelligence .intelligence_filter_pill[data-eval-filter].is-active').attr('data-eval-filter') || 'all';
			intelligenceEvalFilter(active);
		},
		error: function() {
			intelligenceNote(jawnosT('Could not change the evaluation frequency.'));
		}
	});
}

$(document).on('change', '#intelligence .intelligence_cadence', function() {
	var pick = $(this);
	intelligenceCadenceSave(pick.attr('data-scope'), pick.val());
});

// --- the weekdays, as one multiselect dropdown -------------------------------
// The trigger shows the chosen days (Sun, Mon, ...); the menu holds a checkbox
// per day. It sends one cadence request per press, so the saved weekdays and
// the rebuilt schedule stay one. The menu is fixed-positioned inside the app,
// so the table's scroll box cannot clip it.
var intelligenceDayLabels = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
var intelligenceEveryDayLabel = 'Every day';
var intelligenceDaysMenu = null;
var intelligenceDaysOwner = null;

function intelligenceDayShort(index) {
	var label = intelligenceDayLabels[index] || ('Day ' + index);
	return label.substring(0, 3);
}

function intelligenceDayLabelsLoad() {
	var section = $('#intelligence_section_evaluations');
	var raw = section.attr('data-day-labels') || '';
	if (raw) {
		var labels = raw.split('|');
		if (labels.length === 7) { intelligenceDayLabels = labels; }
	}
	var every = section.attr('data-every-day') || '';
	if (every) { intelligenceEveryDayLabel = every; }
}

function intelligenceDaysText(days) {
	if (!days || !days.length) { return '—'; }
	if (days.length === 7) { return intelligenceEveryDayLabel; }
	return $.map(days.slice().sort(function(a, b) { return a - b; }), function(d) {
		return intelligenceDayShort(parseInt(d, 10));
	}).join(', ');
}

function intelligenceDaysPaint(button, days) {
	button = $(button);
	if (!button.length) { return; }
	days = $.map(days || [], function(d) { return String(d); }).filter(function(d) { return d !== ''; });
	button.attr('data-days', days.join(',')).text(intelligenceDaysText(days));
}

function intelligenceDaysCheck(days) {
	if (!intelligenceDaysMenu) { return; }
	intelligenceDaysMenu.find('input[type=checkbox]').each(function() {
		$(this).prop('checked', $.inArray(String($(this).val()), days) >= 0);
	});
}

function intelligenceDaysClose() {
	if (intelligenceDaysMenu) { intelligenceDaysMenu.remove(); intelligenceDaysMenu = null; }
	if (intelligenceDaysOwner) { intelligenceDaysOwner.attr('aria-expanded', 'false'); intelligenceDaysOwner = null; }
}

function intelligenceDaysOpen(button) {
	intelligenceDaysClose();
	var selected = String(button.attr('data-days') || '').split(',').filter(function(v) { return v !== ''; });
	var menu = $('<div class="intelligence_days_menu" role="listbox" aria-multiselectable="true"></div>');
	for (var d = 0; d < 7; d++) {
		var label = $('<label class="intelligence_days_option"></label>');
		var box = $('<input type="checkbox">').attr('value', d).prop('checked', $.inArray(String(d), selected) >= 0);
		label.append(box).append($('<span></span>').text(intelligenceDayLabels[d] || ('Day ' + d)));
		menu.append(label);
	}
	$('#intelligence').append(menu);
	var rect = button[0].getBoundingClientRect();
	var top = rect.bottom + 2;
	var left = rect.left;
	var width = menu.outerWidth();
	var height = menu.outerHeight();
	if (left + width > window.innerWidth - 8) { left = Math.max(8, window.innerWidth - width - 8); }
	if (top + height > window.innerHeight - 8) { top = Math.max(8, rect.top - height - 2); }
	menu.css({ position: 'fixed', top: top, left: left, zIndex: 100000 });
	button.attr('aria-expanded', 'true');
	intelligenceDaysMenu = menu;
	intelligenceDaysOwner = button;
}

$(document).on('click', '#intelligence .intelligence_days_button', function(event) {
	event.stopPropagation();
	var button = $(this);
	if (button.prop('disabled')) { return; }
	if (intelligenceDaysOwner && intelligenceDaysOwner[0] === button[0]) { intelligenceDaysClose(); return; }
	intelligenceDaysOpen(button);
});

$(document).on('change', '#intelligence .intelligence_days_menu input[type=checkbox]', function() {
	if (!intelligenceDaysOwner) { return; }
	var button = intelligenceDaysOwner;
	var days = [];
	intelligenceDaysMenu.find('input:checked').each(function() { days.push(String($(this).val())); });
	intelligenceDaysPaint(button, days);
	var cadence = button.closest('tr').find('.intelligence_cadence').val() || 'off';
	intelligenceCadenceSave(button.attr('data-scope'), cadence, days.length ? days.join(',') : 'none');
});

$(document).on('click', function(event) {
	if (!intelligenceDaysMenu) { return; }
	if ($(event.target).closest('.intelligence_days_menu, .intelligence_days_button').length) { return; }
	intelligenceDaysClose();
});
$(document).on('keydown', function(event) {
	if (event.key === 'Escape') { intelligenceDaysClose(); }
});
document.addEventListener('scroll', function() { intelligenceDaysClose(); }, true);
$(window).on('resize', function() { intelligenceDaysClose(); });

// --- Review now, from the Evaluations row -----------------------------------
// The same on-demand run as the clothesline settings: enqueue, poll the status,
// then reload the section so the row's last run, tokens and state are fresh.
$(document).on('click', '#intelligence .intelligence_eval_now', function(e) {
	e.preventDefault();
	var btn = $(this);
	if (btn.prop('disabled')) { return; }
	var label = btn.text();
	btn.prop('disabled', true).text(jawnosT('Reviewing...'));
	intelligenceNote('');
	var since = Date.now();
	$.ajax({
		url: '/manager/clothesline/settings',
		type: 'POST',
		data: { action: 'review', timestamp: since },
		success: function(response) {
			if (!response || !response.ok) {
				btn.prop('disabled', false).text(label);
				intelligenceNote((response && response.error) || jawnosT('The review could not start.'));
				return;
			}
			intelligenceReviewPoll(response.since || 0, btn, label);
		},
		error: function() {
			btn.prop('disabled', false).text(label);
			intelligenceNote(jawnosT('The review request failed.'));
		}
	});
});

function intelligenceReviewPoll(since, btn, label) {
	var tries = 0;
	var poll = function() {
		tries++;
		$.ajax({
			url: '/manager/clothesline/settings',
			type: 'POST',
			data: { action: 'review_status', timestamp: Date.now() },
			success: function(status) {
				var run = status && status.run;
				if (run && run.timestamp && run.timestamp > since) {
					if (run.outcome === 'failed') {
						btn.prop('disabled', false).text(label);
						intelligenceNote(run.note || jawnosT('The review failed.'));
						return;
					}
					intelligenceSectionLoad('evaluations');
					return;
				}
				if (tries >= 150) {
					btn.prop('disabled', false).text(label);
					intelligenceNote(jawnosT('The review is still running.'));
					return;
				}
				setTimeout(poll, 2000);
			},
			error: function() {
				if (tries >= 5) {
					btn.prop('disabled', false).text(label);
					intelligenceNote(jawnosT('The review request failed.'));
					return;
				}
				setTimeout(poll, 2000);
			}
		});
	};
	setTimeout(poll, 1200);
}

// --- sorting the Evaluations table -------------------------------------------
// Every header cell sorts its column; pressing it again reverses the order. The
// server puts data-sort on each cell (a lowercased label, an epoch, or a raw
// number), so a token count sorts as a number and a next-run sorts by the
// moment it will happen rather than by its printed text.
var intelligenceSortKey = 'intelligence_sort';
function intelligenceSortState() {
	try { var raw = localStorage.getItem(intelligenceSortKey); return raw ? JSON.parse(raw) : null; } catch (e) { return null; }
}
function intelligenceSortSave(key, direction) {
	if (!key) { return; }
	try { localStorage.setItem(intelligenceSortKey, JSON.stringify({ key: key, dir: direction })); } catch (e) {}
}
function intelligenceSortRestore() {
	var state = intelligenceSortState();
	if (!state || !state.key) { return; }
	var th = $('#intelligence_section_evaluations th[data-sort-key="' + state.key + '"]').first();
	if (!th.length) { return; }
	intelligenceSort(th, state.dir === 'desc' ? 'desc' : 'asc');
}
function intelligenceSort(th, direction) {
	var table = th.closest('table');
	var body = table.find('tbody');
	var column = th[0].cellIndex;
	var type = th.attr('data-sort-type') || 'text';
	var previous = th.attr('data-sort-dir');
	direction = (direction === 'asc' || direction === 'desc') ? direction : (previous === 'asc' ? 'desc' : 'asc');
	table.find('th').removeAttr('data-sort-dir');
	th.attr('data-sort-dir', direction);
	intelligenceSortSave(th.attr('data-sort-key'), direction);
	var rows = body.children('tr').get();
	rows.sort(function(a, b) {
		var aCell = $(a).children('td').eq(column);
		var bCell = $(b).children('td').eq(column);
		var aValue = aCell.attr('data-sort');
		var bValue = bCell.attr('data-sort');
		if (typeof aValue === 'undefined') { aValue = aCell.text(); }
		if (typeof bValue === 'undefined') { bValue = bCell.text(); }
		var compare;
		if (type === 'num') {
			compare = parseFloat(aValue || 0) - parseFloat(bValue || 0);
		}
		else {
			compare = String(aValue).localeCompare(String(bValue), undefined, { numeric: true, sensitivity: 'base' });
		}
		if (compare === 0) {
			var aScope = $(a).children('td').eq(0).attr('data-sort') || '';
			var bScope = $(b).children('td').eq(0).attr('data-sort') || '';
			compare = String(aScope).localeCompare(String(bScope));
		}
		return direction === 'asc' ? compare : -compare;
	});
	body.append(rows);
}

$(document).on('click', '#intelligence_section_evaluations th.intelligence_sort', function() {
	intelligenceSort($(this));
});

$(document).on('keydown', '#intelligence_section_evaluations th.intelligence_sort', function(event) {
	if (event.key === 'Enter' || event.key === ' ') {
		event.preventDefault();
		intelligenceSort($(this));
	}
});

// --- spreading the schedules ---------------------------------------------
// The button asks the server to give every timed scope its own day and time,
// weighted by the tokens it spends. The window refreshes with its own stamp, so
// the place it was put, the remembered pill and the remembered sort stay put.
var intelligenceSpreadPending = '';

function intelligenceSpreadNoteShow() {
	if (!intelligenceSpreadPending) { return; }
	intelligenceNote(intelligenceSpreadPending);
	intelligenceSpreadPending = '';
}

$(document).on('click', '#intelligence .intelligence_spread_button', function() {
	var button = $(this);
	if (button.prop('disabled')) { return; }
	button.prop('disabled', true);
	intelligenceNote(jawnosT('Spreading the evaluations...'));
	$.ajax({
		url: '/manager/intelligence/spread',
		type: 'POST',
		dataType: 'json',
		success: function(response) {
			button.prop('disabled', false);
			if (response && (response.ok === 0 || response.ok === 'no')) {
				intelligenceNote(response.error || jawnosT('Could not spread the evaluations.'));
				return;
			}
			intelligenceSpreadPending = (response && response.summary) ? response.summary : '';
			var wind = $('#intelligence').closest('.wind');
			var stamp = wind.length ? parseInt(wind.attr('timestamp'), 10) : NaN;
			intelligenceOpener(isFinite(stamp) ? stamp : Date.now());
		},
		error: function() {
			button.prop('disabled', false);
			intelligenceNote(jawnosT('Could not spread the evaluations.'));
		}
	});
});

// --- the Rules pill ---------------------------------------------------------
// The Guide's behavioural rules and runtime commands are one house setting each
// (guide_rules, guide_verbs), and the server draws them as readable rows. This
// script adds, edits and deletes one entry at a time, then writes the whole list
// back through the shared setting writer. It starts from the rendered entry, so
// a field the panel does not understand rides along untouched.
var intelligenceRulesNotePending = '';

function intelligenceRulesReload() {
	var wind = $('#intelligence').closest('.wind');
	var stamp = wind.length ? parseInt(wind.attr('timestamp'), 10) : NaN;
	intelligenceOpener(isFinite(stamp) ? stamp : Date.now());
}

function intelligenceRulesNote(text) {
	var note = $('#intelligence_rules_note');
	if (note.length && text) { note.text(text); }
}

function intelligenceRulesNoteShow() {
	if (!intelligenceRulesNotePending) { return; }
	intelligenceRulesNote(intelligenceRulesNotePending);
	intelligenceRulesNotePending = '';
}

function intelligenceListEntries(listSelector) {
	var rows = [];
	$(listSelector).find('[data-entry]').each(function() {
		var raw = $(this).attr('data-entry');
		try { rows.push(JSON.parse(raw)); }
		catch (e) { rows.push(raw); }
	});
	return rows;
}

function intelligenceRulesEntries() {
	return intelligenceListEntries('#intelligence .intelligence_rule_list');
}

function intelligenceCommandsEntries() {
	return intelligenceListEntries('#intelligence .intelligence_command_list');
}

function intelligenceRulesWrite(rows) {
	return settingSetter({ app: '__president', setting: 'guide_rules', device: 'all', value: JSON.stringify(rows, null, 2) });
}

function intelligenceCommandsWrite(rows) {
	return settingSetter({ app: '__president', setting: 'guide_verbs', device: 'all', value: JSON.stringify(rows, null, 2) });
}

function intelligenceRuleTriggers(value) {
	return String(value || '').split(',').map(function(w) { return $.trim(w); }).filter(function(w) { return w.length; });
}

function intelligenceRuleFormReset() {
	$('#intelligence_rule_match, #intelligence_rule_text, #intelligence_rule_app, #intelligence_rule_when').val('');
	$('#intelligence_rule_index').val('');
	$('#intelligence_rule_save').text($('#intelligence_rule_save').attr('data-add-label') || jawnosT('Add rule'));
	$('#intelligence_rule_cancel').prop('hidden', true);
}

function intelligenceCommandFormReset() {
	$('#intelligence_command_name, #intelligence_command_desc, #intelligence_command_params').val('');
	$('#intelligence_command_primitive').val('say');
	$('#intelligence_command_index').val('');
	$('#intelligence_command_save').text($('#intelligence_command_save').attr('data-add-label') || jawnosT('Add command'));
	$('#intelligence_command_cancel').prop('hidden', true);
}

function intelligenceCommandPrimitive(entry) {
	if (!entry || typeof entry !== 'object') { return ''; }
	var p = entry.primitive;
	if (p && typeof p === 'object') { return String(p.name || ''); }
	return (typeof p === 'string') ? p : '';
}

function intelligenceCommandParams(entry) {
	if (!entry || typeof entry !== 'object') { return {}; }
	var p = entry.primitive;
	if (p && typeof p === 'object' && p.params && typeof p.params === 'object') { return p.params; }
	if (entry.params && typeof entry.params === 'object') { return entry.params; }
	return {};
}

// --- editing a rule ---------------------------------------------------------
$(document).on('click', '#intelligence .intelligence_edit[data-kind="rule"]', function() {
	var index = parseInt($(this).attr('data-index'), 10);
	var entries = intelligenceRulesEntries();
	var entry = entries[index];
	if (!entry || typeof entry !== 'object') { return; }
	$('#intelligence_rule_match').val($.isArray(entry.match) ? entry.match.join(', ') : (typeof entry.match === 'string' ? entry.match : ''));
	$('#intelligence_rule_text').val(typeof entry.rule === 'string' ? entry.rule : '');
	$('#intelligence_rule_app').val(typeof entry.app === 'string' ? entry.app : '');
	$('#intelligence_rule_when').val(typeof entry.when === 'string' ? entry.when : '');
	$('#intelligence_rule_index').val(String(index));
	$('#intelligence_rule_save').text(jawnosT('Save changes'));
	$('#intelligence_rule_cancel').prop('hidden', false);
	$('#intelligence_rule_match').trigger('focus');
});

$(document).on('click', '#intelligence_rule_cancel', function() {
	intelligenceRuleFormReset();
});

$(document).on('submit', '#intelligence_rule_form', function(event) {
	event.preventDefault();
	var triggers = intelligenceRuleTriggers($('#intelligence_rule_match').val());
	var rule = $.trim($('#intelligence_rule_text').val() || '');
	if (!triggers.length) { intelligenceRulesNote(jawnosT('Give the rule the words that call it up.')); return; }
	if (!rule.length) { intelligenceRulesNote(jawnosT('Give the rule a short sentence.')); return; }
	var app = $.trim($('#intelligence_rule_app').val() || '');
	var when = $.trim($('#intelligence_rule_when').val() || '');
	var entries = intelligenceRulesEntries();
	var index = $('#intelligence_rule_index').val();
	var entry;
	if (index !== '') {
		entry = entries[parseInt(index, 10)];
		if (!entry || typeof entry !== 'object') { entry = {}; entries[parseInt(index, 10)] = entry; }
	}
	else {
		entry = {};
		entries.push(entry);
	}
	entry.match = triggers;
	entry.rule = rule;
	if (app.length) { entry.app = app; } else { delete entry.app; }
	if (when.length) { entry.when = when; } else { delete entry.when; }
	intelligenceRulesNote(jawnosT('Saving...'));
	intelligenceRulesWrite(entries).then(function() {
		intelligenceRulesNotePending = jawnosT('Rule saved.');
		intelligenceRuleFormReset();
		intelligenceRulesReload();
	}, function() {
		intelligenceRulesNote(jawnosT('Could not save the rules.'));
	});
});

$(document).on('click', '#intelligence .intelligence_delete[data-kind="rule"]', function() {
	var index = parseInt($(this).attr('data-index'), 10);
	jawnosConfirm(jawnosT('Delete this rule?'), function() {
		var entries = intelligenceRulesEntries();
		if (!(index >= 0 && index < entries.length)) { return; }
		entries.splice(index, 1);
		intelligenceRulesWrite(entries).then(function() {
			intelligenceRulesNotePending = jawnosT('Rule deleted.');
			intelligenceRulesReload();
		}, function() {
			intelligenceRulesNote(jawnosT('Could not save the rules.'));
		});
	});
});

// --- editing a command ------------------------------------------------------
$(document).on('click', '#intelligence .intelligence_edit[data-kind="command"]', function() {
	var index = parseInt($(this).attr('data-index'), 10);
	var entries = intelligenceCommandsEntries();
	var entry = entries[index];
	if (!entry || typeof entry !== 'object') { return; }
	var params = intelligenceCommandParams(entry);
	$('#intelligence_command_name').val(typeof entry.name === 'string' ? entry.name : '');
	$('#intelligence_command_desc').val(typeof entry.desc === 'string' ? entry.desc : '');
	$('#intelligence_command_primitive').val(intelligenceCommandPrimitive(entry) || 'say');
	$('#intelligence_command_params').val(Object.keys(params).length ? JSON.stringify(params, null, 2) : '');
	$('#intelligence_command_index').val(String(index));
	$('#intelligence_command_save').text(jawnosT('Save changes'));
	$('#intelligence_command_cancel').prop('hidden', false);
	$('#intelligence_command_name').trigger('focus');
});

$(document).on('click', '#intelligence_command_cancel', function() {
	intelligenceCommandFormReset();
});

$(document).on('submit', '#intelligence_command_form', function(event) {
	event.preventDefault();
	var name = $.trim($('#intelligence_command_name').val() || '');
	if (!/^[a-z][a-z0-9_]{1,40}$/.test(name)) { intelligenceRulesNote(jawnosT('A command name is lowercase letters, digits and underscores.')); return; }
	var desc = $.trim($('#intelligence_command_desc').val() || '');
	var primitive = $('#intelligence_command_primitive').val() || 'say';
	var paramsText = $.trim($('#intelligence_command_params').val() || '');
	var params = {};
	if (paramsText.length) {
		try { params = JSON.parse(paramsText); }
		catch (e) { intelligenceRulesNote(jawnosT('The parameters are not valid JSON.')); return; }
		if (!params || typeof params !== 'object' || $.isArray(params)) { intelligenceRulesNote(jawnosT('The parameters must be a JSON object.')); return; }
	}
	var entries = intelligenceCommandsEntries();
	var index = $('#intelligence_command_index').val();
	var entry;
	if (index !== '') {
		entry = entries[parseInt(index, 10)];
		if (!entry || typeof entry !== 'object') { entry = {}; entries[parseInt(index, 10)] = entry; }
	}
	else {
		entry = {};
		entries.push(entry);
	}
	entry.name = name;
	entry.desc = desc;
	if (entry.primitive && typeof entry.primitive === 'object') {
		entry.primitive.name = primitive;
		entry.primitive.params = params;
	}
	else {
		entry.primitive = primitive;
		entry.params = params;
	}
	intelligenceRulesNote(jawnosT('Saving...'));
	intelligenceCommandsWrite(entries).then(function() {
		intelligenceRulesNotePending = jawnosT('Command saved.');
		intelligenceCommandFormReset();
		intelligenceRulesReload();
	}, function() {
		intelligenceRulesNote(jawnosT('Could not save the commands.'));
	});
});

$(document).on('click', '#intelligence .intelligence_delete[data-kind="command"]', function() {
	var index = parseInt($(this).attr('data-index'), 10);
	jawnosConfirm(jawnosT('Delete this command?'), function() {
		var entries = intelligenceCommandsEntries();
		if (!(index >= 0 && index < entries.length)) { return; }
		entries.splice(index, 1);
		intelligenceCommandsWrite(entries).then(function() {
			intelligenceRulesNotePending = jawnosT('Command deleted.');
			intelligenceRulesReload();
		}, function() {
			intelligenceRulesNote(jawnosT('Could not save the commands.'));
		});
	});
});

function intelligenceRestore() {
	intelligenceSectionRestore();
	intelligenceDaysClose();
	intelligenceSpreadNoteShow();
	// The window carries the pill a person left open; only that pill needs its
	// browser-side state put back until another pill is pressed.
	intelligenceSectionReady(intelligenceSectionActive());
}

// --- provider balances in the chosen currency --------------------------------
// The Providers panel reuses Configure's currency_amount include, so each
// balance carries its house-currency figure and a picker of the loaded rates.
// Configure's own handler is only bound once that app has been opened, so the
// Intelligence window converts from the same data itself.
function intelligenceCurrencyValue(value) {
	if (!isFinite(value)) { return ''; }
	var abs = Math.abs(value);
	return (abs > 0 && abs < 0.1) ? value.toFixed(4) : value.toFixed(2);
}

$(document).on('change', '#intelligence .currency_picker', function() {
	var select = this;
	var option = select.options[select.selectedIndex];
	var rate = option ? parseFloat(option.getAttribute('data-rate')) : NaN;
	var amount = $(select).closest('.currency_amount');
	var base = parseFloat(amount.attr('data-base-amount'));
	if (!isFinite(rate) || !isFinite(base)) { return; }
	amount.find('.currency_value').text(intelligenceCurrencyValue(base * rate));
});

// The Cost table's Ollama row chooses where its balance is read: the local
// daemon (which keeps no balance) or the ollama.com account. The server saves
// the house setting and runs the balance loop once, so the row fills now
// instead of at its next ten-minute tick. The pill is redrawn when it answers.
$(document).on('change', '#intelligence .intelligence_ollama_source', function() {
	var select = $(this);
	var source = select.val() === 'cloud' ? 'cloud' : 'local';
	select.prop('disabled', true);
	$.ajax({
		url: '/manager/intelligence/balance_source',
		type: 'POST',
		data: { source: source },
		dataType: 'json',
		success: function() {
			select.prop('disabled', false);
			intelligenceSectionLoad('cost');
		},
		error: function() {
			select.prop('disabled', false);
		}
	});
});

// The Alibaba Token Plan has no balance API: a person enters the Credits the
// console shows, the server stamps it and captures a fresh balance reading,
// and the Cost pill reloads so the chart starts from that figure and shows the
// drop, the spending and the runway in Credits.
$(document).on('click', '#intelligence .intelligence_subscription_credits_save', function() {
	var button = $(this);
	var card = button.closest('.intelligence_subscription');
	var input = card.find('.intelligence_subscription_credits');
	var note = card.find('.intelligence_subscription_credits_note');
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/intelligence/subscription_credits',
		type: 'POST',
		data: { credits: $.trim(input.val()) },
		dataType: 'json',
		success: function(response) {
			button.prop('disabled', false);
			if (!response || !response.ok) {
				note.text(response && response.error ? response.error : (typeof jawnosT === 'function' ? jawnosT('Could not save.') : 'Could not save.'));
				return;
			}
			intelligenceSectionLoad('cost');
		},
		error: function() {
			button.prop('disabled', false);
			note.text(typeof jawnosT === 'function' ? jawnosT('Could not save.') : 'Could not save.');
		}
	});
});

$(document).on('keydown', '#intelligence .intelligence_subscription_credits', function(event) {
	if (event.key === 'Enter') {
		event.preventDefault();
		$(this).closest('.intelligence_subscription').find('.intelligence_subscription_credits_save').trigger('click');
	}
});

$(document).on('click', '#intelligence .intelligence_section_pill', function() {
	var name = $(this).attr('data-section');
	if (!name) { return; }
	// The pill comes to the front at once; its own request then fills or
	// refreshes that one section, never the other six.
	intelligenceSectionShow(name, true);
	intelligenceSectionLoad(name);
});

$(document).on('click', '#intelligence .intelligence_filter_pill[data-history-range]', function() {
	intelligenceHistoryShow($(this).attr('data-history-range'), true);
});

$(document).on('click', '#intelligence .intelligence_filter_pill[data-eval-filter]', function() {
	intelligenceEvalFilter($(this).attr('data-eval-filter'));
});

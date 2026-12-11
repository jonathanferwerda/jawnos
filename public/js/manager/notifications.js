// The Notifications app: the house's own list, with the search and app filter
// the keyboard's notifications panel already uses. Both read the same server
// helper and the same search/filter endpoints, so a search typed in one is the
// search the other shows.
function notificationsOpener(timestamp, done, el) {
	if (!timestamp) { timestamp = Date.now(); }
	var win = el ? $(el).closest('.wind') : $('.wind[app="notifications"]').last();
	$.ajax({
		url: '/manager/notifications',
		type: 'GET',
		data: { timestamp: timestamp, user_agent: navigator.userAgent },
		success: function(response) {
			if (!response) { return; }
			windowMaker(response, null, win.length ? win : null);
			// Reading the list is what clears the taskbar's count.
			if (typeof jawnosNotificationsTaskbarMarkSeen === 'function') { jawnosNotificationsTaskbarMarkSeen(); }
			if (typeof jawnosNotificationsTaskbarPaint === 'function') { jawnosNotificationsTaskbarPaint(); }
			if (typeof done === 'function') { done(); }
		}
	});
}

function notificationsAppReplace(content) {
	$('#notifications_app_list').html(content || '');
	$('#notifications_app_note').text('');
}

function notificationsAppSearch() {
	var search = $('#notifications_app_search').val() || '';
	$.ajax({
		url: '/manager/notifications/search',
		type: 'GET',
		dataType: 'json',
		data: { search: search },
		success: function(response) { notificationsAppReplace(response && response.content); },
		error: function() { $('#notifications_app_note').text(jawnosT('The search failed.')); }
	});
}

function notificationsAppFilter() {
	var app = $('#notifications_app_filter').val() || 'all';
	$.ajax({
		url: '/manager/notifications/filter',
		type: 'GET',
		dataType: 'json',
		data: { app: app },
		success: function(response) { notificationsAppReplace(response && response.content); },
		error: function() { $('#notifications_app_note').text(jawnosT('The filter failed.')); }
	});
}

$(document).on('click', '#notifications_toggle', function() {
	notificationsOpener();
});

$(document).on('keyup', '#notifications_app_search', function() {
	notificationsAppSearch();
});

$(document).on('change', '#notifications_app_filter', function() {
	notificationsAppFilter();
});

// --- Views ---------------------------------------------------------------
// Main holds the list the app has always shown; Appointments configures which
// appointments announce notifications. Switching is a class/attribute change,
// never a page load, so an open window keeps its scroll and its search.
function notificationsAppShowView(view) {
	if (view !== 'appointments' && view !== 'reminders') { view = 'main'; }
	$('[data-notifications-view-panel]').each(function() {
		var mine = $(this).attr('data-notifications-view-panel') === view;
		$(this).prop('hidden', !mine);
	});
	$('.notifications_app_tab').each(function() {
		var mine = $(this).attr('data-notifications-view') === view;
		$(this).toggleClass('is-active', mine).attr('aria-selected', mine ? 'true' : 'false');
	});
	if (view === 'reminders') { notificationsAppRemindersLoad(); }
}

$(document).on('click', '.notifications_app_tab', function() {
	notificationsAppShowView($(this).attr('data-notifications-view') || 'main');
});

// --- Appointments view ---------------------------------------------------
// The template embeds formatted name -> app for the candidates the backend
// allows; a typed name resolves through it, and anything else is refused here.
function notificationsAppApptLookup(name) {
	var map = window.jawnos_notification_appt_by_name || {};
	name = $.trim(name || '');
	if (!name) { return null; }
	if (Object.prototype.hasOwnProperty.call(map, name)) { return map[name]; }
	var lower = name.toLowerCase();
	for (var key in map) {
		if (Object.prototype.hasOwnProperty.call(map, key) && key.toLowerCase() === lower) { return map[key]; }
	}
	return null;
}

function notificationsAppApptNote(text) {
	$('#notifications_app_appt_note').text(text || '');
}

function notificationsAppApptRefresh(el) {
	if (typeof notificationsOpener !== 'function') { return; }
	// The refreshed window is drawn with Main selected; draw the person's own view
	// again once new markup is in, so adding or turning off does not move them.
	notificationsOpener(Date.now(), function() { notificationsAppShowView('appointments'); }, el);
}

function notificationsAppApptTurnOn() {
	var input = $('#notifications_app_appt_add');
	var name = $.trim(input.val() || '');
	if (!name) {
		notificationsAppApptNote('');
		return;
	}
	var app = notificationsAppApptLookup(name);
	if (!app) {
		notificationsAppApptNote(jawnosT('Choose an appointment from the list.'));
		return;
	}
	notificationsAppApptNote('');
	Promise.resolve(settingSetter({ app: app, setting: 'notification', value: 'on' }))
		.then(function() {
			input.val('');
			notificationsAppApptRefresh(input);
		}, function() {
			notificationsAppApptNote(jawnosT('That could not be saved.'));
		});
}

$(document).on('change', '#notifications_app_appt_add', function() {
	notificationsAppApptTurnOn();
});

$(document).on('keydown', '#notifications_app_appt_add', function(event) {
	if (event.key === 'Enter' || event.keyCode === 13) {
		event.preventDefault();
		notificationsAppApptTurnOn();
	}
});

$(document).on('click', '.notifications_app_appt_off', function() {
	var button = $(this);
	var app = button.attr('data-app');
	if (!app || button.prop('disabled')) { return; }
	button.prop('disabled', true);
	notificationsAppApptNote('');
	// The entry is a union of every device that announces, so turning it off
	// clears each of those rows, not only the one this browser happens to be on.
	var devices = String(button.attr('data-devices') || '').split(',').filter(function (device) {
		return device !== '';
	});
	var writes = devices.length ? devices.map(function (device) {
		return settingSetter({ app: app, setting: 'notification', device: device, value: 'off' });
	}) : [ settingSetter({ app: app, setting: 'notification', value: 'off' }) ];
	Promise.all(writes.map(function (write) { return Promise.resolve(write); }))
		.then(function() {
			notificationsAppApptRefresh(button);
		}, function() {
			button.prop('disabled', false);
			notificationsAppApptNote(jawnosT('That could not be saved.'));
		});
});

// --- Reminders view ------------------------------------------------------
// The Clock's future notifications are the shared reminders: the same rows
// its own window lists, read from the same state route. They are not notices
// that already happened, so they get their own view and can be deleted here.
function notificationsAppRemindersEsc(text) {
	return $('<div>').text(text === undefined || text === null ? '' : String(text)).html();
}

function notificationsAppRemindersNote(text) {
	$('#notifications_app_reminders_note').text(text || '');
}

function notificationsAppRemindersTime(endsAt) {
	if (!endsAt) { return ''; }
	var date = new Date(endsAt);
	if (isNaN(date.getTime())) { return ''; }
	return date.toLocaleString();
}

// A notification names the machines that should see it. 'all' is every machine,
// a signatorial resolves through the state's own list, and a row that names none
// is this machine (the same reading the Clock's own window uses).
function notificationsAppRemindersMachineLabel(state, value) {
	var machines = (state && state.machines) || [];
	for (var i = 0; i < machines.length; i++) {
		var machine = machines[i] || {};
		if ((machine.value || '') === value) { return machine.label || value; }
	}
	return value;
}

function notificationsAppRemindersTargets(state, timer) {
	var values = (timer && timer.machines) || [];
	var names = [];
	for (var i = 0; i < values.length; i++) {
		var value = values[i];
		if (value === 'all') { names.push(jawnosT('Every machine')); }
		else { names.push(notificationsAppRemindersMachineLabel(state, value)); }
	}
	if (!names.length) { names.push(jawnosT('Me')); }
	return names.join(', ');
}

// A row written before the switches existed has no chime/speak field; the
// house chimes and speaks by default, so only an explicit off turns one off.
function notificationsAppRemindersOn(value) {
	if (value === undefined || value === null) { return true; }
	return !(value === 0 || value === '0' || value === false);
}

function notificationsAppRemindersRender(state) {
	state = state || {};
	var timers = state.timers || [];
	var html = '';
	var count = 0;
	for (var i = 0; i < timers.length; i++) {
		var timer = timers[i] || {};
		if (timer.kind !== 'notification' || timer.state !== 'running') { continue; }
		count++;
		var uuid = timer.uuid || '';
		html += '<div class="notifications_app_reminder" data-uuid="' + notificationsAppRemindersEsc(uuid) + '">';
		html += '<div class="notifications_app_reminder_head">';
		html += '<b class="notifications_app_reminder_label">' + notificationsAppRemindersEsc(timer.label || '') + '</b>';
		html += '<span class="notifications_app_reminder_time">' + notificationsAppRemindersEsc(notificationsAppRemindersTime(timer.ends_at)) + '</span>';
		html += '</div>';
		html += '<div class="notifications_app_reminder_meta">';
		html += '<span class="notifications_app_reminder_rings">' + notificationsAppRemindersEsc(jawnosT('Rings') + ': ' + notificationsAppRemindersTargets(state, timer)) + '</span>';
		if (timer.app) {
			html += '<span class="notifications_app_reminder_app">' + notificationsAppRemindersEsc(jawnosT('link_appointment') + ': ' + String(timer.app).replace(/_/g, ' ')) + '</span>';
		}
		if (timer.silent) { html += '<span class="notifications_app_reminder_silent">' + notificationsAppRemindersEsc(jawnosT('Mute')) + '</span>'; }
		if (notificationsAppRemindersOn(timer.chime)) { html += '<span class="notifications_app_reminder_chime">' + notificationsAppRemindersEsc(jawnosT('Chime')) + '</span>'; }
		if (notificationsAppRemindersOn(timer.speak)) { html += '<span class="notifications_app_reminder_speaks">' + notificationsAppRemindersEsc(jawnosT('Speaks')) + '</span>'; }
		html += '</div>';
		html += '<button type="button" class="notifications_app_reminder_delete" data-uuid="' + notificationsAppRemindersEsc(uuid) + '" hint="' + notificationsAppRemindersEsc(jawnosT('Delete this reminder')) + '">' + notificationsAppRemindersEsc(jawnosT('Delete')) + '</button>';
		html += '</div>';
	}
	if (!count) {
		html = '<div class="notifications_app_reminders_empty">' + notificationsAppRemindersEsc(jawnosT('No reminders are set.')) + '</div>';
	}
	notificationsAppRemindersNote('');
	$('#notifications_app_reminders_list').html(html);
}

function notificationsAppRemindersLoad() {
	$.ajax({
		url: '/manager/clock/state',
		type: 'GET',
		dataType: 'json',
		success: function(state) { notificationsAppRemindersRender(state); },
		error: function() { notificationsAppRemindersNote(jawnosT('The reminders could not be loaded.')); }
	});
}

$(document).on('click', '#notifications_app_reminders_refresh', function() {
	notificationsAppRemindersLoad();
});

$(document).on('click', '.notifications_app_reminder_delete', function() {
	var button = $(this);
	var uuid = button.attr('data-uuid');
	if (!uuid || button.prop('disabled')) { return; }
	button.prop('disabled', true);
	notificationsAppRemindersNote('');
	$.ajax({
		url: '/manager/clock/timer',
		type: 'POST',
		dataType: 'json',
		data: { action: 'delete', uuid: uuid },
		success: function() { notificationsAppRemindersLoad(); },
		error: function() {
			button.prop('disabled', false);
			notificationsAppRemindersNote(jawnosT('That could not be saved.'));
		}
	});
});

// The Clock announces every timer/notification change on its console channel.
// The router turns that into a DOM event so this view can follow it even when
// the Clock app is not open. Only the visible Reminders panel reloads.
$(document).on('jawnos-clock-refresh', function () {
	var panel = $('[data-notifications-view-panel="reminders"]');
	if (panel.length && !panel.prop('hidden')) { notificationsAppRemindersLoad(); }
});

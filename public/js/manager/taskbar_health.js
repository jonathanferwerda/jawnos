/* The taskbar's Health widget: a quiet way to say how you feel without
   opening the Health app. A press hangs the shared taskbar panel under the
   widget (taskbar_panel.js owns the frame); the panel's one input posts to
   the same wellness route the Health window's own prompt uses, and the
   widget itself never answers, asks or carries on a conversation - a short
   status note is all it shows. Health is fingerprint-gated, so when the
   grant is not open here the line is sealed into the synced queue with
   the moment it was typed and the next unlock records it then; when the
   record needs a follow-up only the app can ask, healthBind prefills the
   words into its feeling box. The panel ends with
   Open Health, which opens the full app. The widget is core, like the
   other taskbar widgets, and is added from Add items rather than rode by
   default. */

// Words the app still has to finish (a follow-up waiting), kept in this
// browser's storage so they survive the panel closing on the way to it.
var jawnosHealthWidgetPendingKey = 'jawnos_health_widget_pending';

function jawnosHealthWidgetPendingStash(text) {
	try {
		if (typeof window !== 'undefined' && window.localStorage) {
			window.localStorage.setItem(jawnosHealthWidgetPendingKey, text);
		}
	} catch (e) { /* storage refused: the words stay in the panel input */ }
}

function jawnosHealthWidgetPendingTake() {
	try {
		if (typeof window === 'undefined' || !window.localStorage) { return ''; }
		var text = window.localStorage.getItem(jawnosHealthWidgetPendingKey) || '';
		if (text) { window.localStorage.removeItem(jawnosHealthWidgetPendingKey); }
		return text;
	} catch (e) { return ''; }
}

// Every bar carries a copy of the widget, and a copy has no id: paint them
// all, like the desktop widget does.
function jawnosHealthTaskbarSync() {
	var widgets = $('.taskbar_widget[widget="health"], .dock_widget[dock_widget="health"]');
	if (!widgets.length) { return; }
	widgets.each(function () {
		var widget = $(this);
		widget.attr('title', jawnosT('How are you feeling?'));
		widget.find('.taskbar_health_text').text(jawnosT('Health'));
		widget.removeAttr('hidden').show();
	});
}

function jawnosHealthTaskbarPanelOpen() {
	return typeof jawnosTaskbarPanelIsOpen === 'function'
		&& jawnosTaskbarPanelIsOpen('taskbar_health_panel');
}

function jawnosHealthTaskbarNote(text) {
	if (!jawnosHealthTaskbarPanelOpen()) { return; }
	$('#taskbar_health_panel').find('[data-health-note]').text(text || '');
}

// The unlocked token and the remembered person ride along when a Health
// window is open on this desk; without one the post carries neither, and
// the route answers locked when the grant is not open on this device.
function jawnosHealthTaskbarPostData(text) {
	var data = {
		op: 'feel', feeling: text, notes: text, source: 'self', person: '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	};
	var root = $('#health').first();
	if (root.length) {
		data.unlock = root.attr('unlock') || '';
		var subject = root.find('#health_subject').first();
		if (subject.length) { data.person = subject.val() || ''; }
	}
	return data;
}

// Record the line through the Health app's own route. The widget shows no
// reply and starts no conversation: a recorded line clears with a one-word
// note, and anything the app still needs (an unlock, a follow-up question)
// is left for the app, with the words kept and stashed for its prompt.
function jawnosHealthTaskbarRecord() {
	if (!jawnosHealthTaskbarPanelOpen()) { return; }
	var panel = $('#taskbar_health_panel');
	var box = panel.find('#taskbar_health_feel_text');
	var text = (box.val() || '').replace(/^\s+|\s+$/g, '');
	if (!text) { return; }
	var typedAt = Date.now();
	var keep = function (note) {
		jawnosHealthWidgetPendingStash(text);
		jawnosHealthTaskbarNote(jawnosT(note));
		box.focus();
	};
	$.ajax({
		url: '/manager/wellness/appointments',
		type: 'POST',
		dataType: 'json',
		data: jawnosHealthTaskbarPostData(text),
		success: function (r) {
			if (r && r.ok && !r.ask) {
				jawnosHealthWidgetPendingTake();
				box.val('');
				jawnosHealthTaskbarNote(jawnosT('Recorded.'));
				if (typeof healthFetch === 'function') { healthFetch(); }
				return;
			}
			if (r && r.error === 'locked') {
				jawnosHealthTaskbarEnqueue(text, box, typedAt);
				return;
			}
			keep('Open Health to finish this.');
		},
		error: function () {
			keep('Not recorded. Open Health to try there.');
		}
	});
}

// Seal the line into the synced queue with its typed-at moment. The
// server keeps the row house-wide, so an unlock on any machine records
// it as of typedAt; only if the queue itself cannot be reached do the
// words fall back to this browser's stash.
function jawnosHealthTaskbarEnqueue(text, box, typedAt) {
	$.ajax({
		url: '/manager/wellness/appointments',
		type: 'POST',
		dataType: 'json',
		data: {
			op: 'widget_enqueue', feeling: text, notes: text, ts: typedAt,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function (r) {
			if (r && r.ok) {
				box.val('');
				jawnosHealthTaskbarNote(jawnosT('Queued for Health.'));
				return;
			}
			jawnosHealthWidgetPendingStash(text);
			jawnosHealthTaskbarNote(jawnosT('Health is locked. Open Health to unlock.'));
			box.focus();
		},
		error: function () {
			jawnosHealthWidgetPendingStash(text);
			jawnosHealthTaskbarNote(jawnosT('Not queued. Open Health to try there.'));
			box.focus();
		}
	});
}

function jawnosHealthTaskbarPanelBuild(panel) {
	if (!panel || !panel.length) { return; }
	panel.empty();
	var section = $('<div class="taskbar_panel_section"></div>');
	var label = $('<label class="taskbar_health_label" for="taskbar_health_feel_text"></label>')
		.text(jawnosT('How are you feeling?'));
	var row = $('<div class="taskbar_health_row"></div>');
	row.append($('<input type="text" id="taskbar_health_feel_text" autocomplete="off" enterkeyhint="done">')
		.attr('aria-label', jawnosT('How are you feeling?'))
		.attr('placeholder', jawnosT('excited, discouraged, sore back…')));
	row.append($('<button type="button" class="taskbar_health_record"></button>')
		.text(jawnosT('Record')));
	section.append(label, row);
	section.append($('<p class="taskbar_panel_note" role="status" aria-live="polite" data-health-note></p>'));
	panel.append(section);
	var footer = $('<div class="taskbar_panel_footer"></div>');
	footer.append($('<button type="button" class="taskbar_panel_open"></button>')
		.attr('data-app', 'health')
		.text(jawnosT('Open Health')));
	panel.append(footer);
	setTimeout(function () {
		var box = panel.find('#taskbar_health_feel_text');
		if (box.length) { box.focus(); }
	}, 0);
}

$(document).on('click', '.taskbar_widget[widget="health"], .dock_widget[dock_widget="health"]', function() {
	if (typeof jawnosTaskbarEditing === 'function' && jawnosTaskbarEditing()) { return; }
	if (typeof jawnosTaskbarPanelToggle !== 'function') { return; }
	jawnosTaskbarPanelToggle('taskbar_health_panel', $(this), jawnosHealthTaskbarPanelBuild);
});

$(document).on('click', '#taskbar_health_panel .taskbar_health_record', function() {
	jawnosHealthTaskbarRecord();
});

// Enter records the line without reaching for the button, like the Health
// window's own prompt.
$(document).on('keydown', '#taskbar_health_feel_text', function(e) {
	if (e.key !== 'Enter' && e.which !== 13) { return; }
	e.preventDefault();
	e.stopPropagation();
	jawnosHealthTaskbarRecord();
});

$(function() {
	if (typeof jawnosHealthTaskbarSync == 'function') { jawnosHealthTaskbarSync(); }
});

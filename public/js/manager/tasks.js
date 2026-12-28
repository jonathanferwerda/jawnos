
// One window's task panel, one view slot: the scroll the person left the list at
// and the settings rows they had open. The task records themselves are server
// data (`settings.tasks` per app) and stay shared; this map only keeps two
// windows of the same app from reading each other's panel.
var taskWindows = {};
function taskWindowResolve(node) {
	if (!node) { return null; }
	var $node = (node && node.jquery) ? node : $(node);
	if (!$node.length) { return null; }
	var $win = $node.closest('.wind');
	if (!$win.length) { return null; }
	var id = String($win.attr('id') || '');
	if (!id) { return null; }
	if (!Object.prototype.hasOwnProperty.call(taskWindows, id)) {
		taskWindows[id] = { scrollTop: 0, open: {} };
	}
	return { id: id, win: $win, state: taskWindows[id] };
}

function taskWindowRoot(node) {
	var r = taskWindowResolve(node);
	return r ? r.win : $();
}

$(document).on('click', '.tasks', function() {
	var parent = $(this).closest('.appointment');
	var timestamp = jawnosApptPanelTimestamp(this);
	var app = parent.attr('app');
	// The panel beside this button, not every copy of the app on the page: a
	// second window of the same app owns its own .re_tasks.
	var container = parent.find('.re_tasks').first();
	if (container.is(':visible')) {
		container.hide();
		jawnosApptPanelsHidden(parent);
	}
	else {
		appActExclusive(app, 'tasks');
		appointmentTasksGrabber(app,timestamp,this);
	}
});

$(document).on('change', '.task_input', function(e) {
	var appt = $(this).closest('.appointment');
	var r = taskWindowResolve(appt);
	var container = appt.find('.re_tasks').first();
	// the busy dim is a class, not four inline styles: the re-render replaces this
	// element, and the rebuilt markup has to come back carrying only the theme's
	// own surfaces (see .task_list_busy in manager.css)
	container.find('.task_list').addClass('task_list_busy');
	var pa = projectAccountGrabber($(this));
	var account = pa['account'];
	var project = pa['project'];
	var movement = pa['movement'];
	var item = $(this).closest('.task_item');
	var uuid = item.attr('uuid');
	var name = $(this).attr('name');
	var value = $(this).val();

	var ac = $(this).closest('.appointment_contents');
	var top = ac.scrollTop();
	var papp = appt.attr('app');
	var app = $(this).closest('.task_list').attr('app');
	if ($(this).is(':checkbox')) {
		if ($(this).prop('checked')) {
			value = 'on';
		}
		else {
			value = 'off';
		}
	}


	var colour = item.find('.task_colour').val();
	$.ajax({
		url: '/manager/tasks',
		type: 'POST',
		data: { timestamp: timestamp, app: app, papp: papp, name: name, value: value, uuid: uuid, colour: colour, project: project, account: account, movement: movement, browser_tab_id: (sessionStorage.getItem('browser_tab_id') || '') },
		success: function(response) {
			var reopen = function() {
				appointmentTaskReopener(container,response.html);
				ac.scrollTop(top);
				if (r) { r.state.scrollTop = top; }
			};
			// Under the Open filter a tick takes the row out of the list. Let it
			// leave the way a window does - the desk's own close farewell, at the
			// desk's own Window Effects level - and rebuild the list when it ends.
			// Any other filter keeps the row, so it is swapped in at once.
			if (taskLeavesOpenList(item, container, name, value)
				&& typeof jawnosWindowCloseEffect === 'function') {
				// the save has answered, so the row leaves at full colour
				container.find('.task_list').removeClass('task_list_busy');
				if (jawnosWindowCloseEffect(item[0], reopen)) { return; }
			}
			reopen();
		}
	});
});

$(document).on('change', '.task_admin_input', function() {
	var timestamp = Date.now();
	var setting = $(this).attr('setting');
	var value = $(this).val();
	var appt = $(this).closest('.appointment');
	var item = $(this).closest('.task_item');
	var app = $(this).closest('.task_list').attr('app');
	settingSetter({ 'app': app, 'setting': 'tasks_' + setting, 'value': value });
	setTimeout(function() {
		appointmentTasksGrabber(app,timestamp,appt);
	}, 400);
});

$(document).on('click', '.delete_task', function() {
	var a = $(this);
	var appt = a.closest('.appointment');
	var papp = appt.attr('app');
	var app = a.closest('.task_list').attr('app');
	var uuid = a.closest('.task_item').attr('uuid');
	var container = appt.find('.re_tasks').first();
	var armed = a.attr('armed');

	if (armed == 'yes') {
		$.ajax({
			url: '/manager/tasks/delete',
			type: 'POST',
			data: { app: app, uuid: uuid, papp: papp, browser_tab_id: (sessionStorage.getItem('browser_tab_id') || '') },
			success: function(response) {
				appointmentTaskReopener(container,response.html);
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}
});

function appointmentTasksGrabber(app,timestamp,node) {
	var r = taskWindowResolve(node);
	var scope = r ? r.win : $();
	var $node = node ? ((node && node.jquery) ? node : $(node)) : $();
	// The appointment the press came from owns the panel; the window lookup is
	// the fallback for a caller that names only the app.
	var appt = $node.closest('.appointment');
	var container = appt.length ? appt.find('.re_tasks').first() : scope.find('.appointment[app="' + app + '"]').find('.re_tasks').first();
	var ac = appt.length ? appt.closest('.appointment_contents') : scope.find('.appointment_contents[app="' + app + '"]').first();
	var top = (r && r.state.scrollTop) || ac.scrollTop();



	$.ajax({
		url: '/manager/tasks',
		type: 'GET',
		data: { timestamp: timestamp, app: app, time_machine: jawnosApptPanelTimeMachine($node.length ? $node : appt) },
		success: function(response) {
			appointmentTaskReopener(container,response.html);
			container.show();
			appActSync(app);
			appointment_chron();
			ac.scrollTop(top);
			if (r) { r.state.scrollTop = top; }
		}
	});
}

function appointmentTaskReopener(container,html) {
	var r = taskWindowResolve(container);
	var open_tasks = [];
	container.find('.task_settings').each(function(i,v) {
		if ($(v).is(':visible')) {
			open_tasks.push($(v).attr('uuid'));
		}
	});
	// The focused control is re-rendered with the list, so remember it and put
	// the focus back only when it lived in this panel - never in another window.
	var focused = $(':focus').first();
	var selector = focused.length ? selectorMaker(focused[0]) : '';
	var in_container = focused.length && container.length && $.contains(container[0], focused[0]);
	container.html(html);
	$.each(open_tasks, function(i,v) {
		taskSettingsOpener(v, container);
	});
	if (r) {
		r.state.open = {};
		$.each(open_tasks, function(i, v) { r.state.open[v] = 1; });
	}
	if (in_container && selector) {
		var again = container.find(selector).first();
		if (again.length) { again.focus(); }
	}
}

// Does this change take its row out of the list? Only a tick under the Open
// filter does: the server rebuild drops the completed task. A nested list has
// no Sort/Filter row of its own (and keeps its own setting), so only the list
// the filter belongs to answers here - otherwise a checked child would crumble
// and then reappear in the rebuilt markup. The window-close farewell is reused
// as is, so the desk's Window Effects level (and reduced motion) decides it.
function taskLeavesOpenList(item, container, name, value) {
	if (name !== 'completed' || value !== 'on') { return false; }
	var top = container.children('.task_list');
	var list = item.closest('.task_list');
	if (!top.length || !list.length || top[0] !== list[0]) { return false; }
	return (container.find('.task_admin_input[setting="filter"]').val() || '') === 'open';
}

function taskSettingsOpener(uuid, node) {
	var root = taskWindowRoot(node);
	var settings = root.find('.task_settings[uuid="' + uuid + '"]');
	if (!settings.length) { return; }
	var r = taskWindowResolve(settings);
	if (settings.children().length) {
		if (settings.is(':visible') ) {
			settings.hide();
			settings.closest('.task_item').css({ 'height': '45px' });
			if (r) { delete r.state.open[uuid]; }
		}
		else {
			settings.show();
			settings.closest('.task_item').css({ 'height': '280px' });
			if (r) { r.state.open[uuid] = 1; }
		}
		return;
	}
	// The list render leaves this span empty: a 203-row list would otherwise
	// carry a hidden colour/priority/renew table for every row. Fetch the one
	// panel the person asked for, then show it like the old inline panel.
	if (settings.data('lazy_loading')) { return; }
	var app = settings.closest('.task_list').attr('app') || '';
	if (!app || !uuid) { return; }
	settings.data('lazy_loading', 1);
	$.getJSON('/manager/tasks', { app: app, settings_uuid: uuid })
		.done(function(response) {
			if (!response || !response.html) { return; }
			settings.html(response.html);
			settings.show();
			settings.closest('.task_item').css({ 'height': '280px' });
			if (typeof appointment_chron === 'function') { appointment_chron(); }
			if (r) { r.state.open[uuid] = 1; }
		})
		.always(function() { settings.removeData('lazy_loading'); });
}

$(document).on('click', '.task_settings_hider', function() {
	var uuid = $(this).attr('uuid');
	taskSettingsOpener(uuid, this);
});

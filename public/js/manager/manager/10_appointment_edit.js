// The appointment window's own timestamp: the moment the walkman last walked
// this window to. It stays undefined while the window's panels are closed, so
// the details, tasks, measures and inventory pages follow the global time
// machine instead of the last prev/next press. Closing or hiding one of those
// panels clears it again (jawnosApptPanelsHidden).
function jawnosApptPanelNames() {
	return [ 're_details', 're_tasks', 're_measures', 'inventory_details' ];
}
function jawnosApptWindowTimestamp(node) {
	var box = $(node && node.jquery ? node : $(node));
	var appt = box.closest('.appointment');
	if (!appt.length) { appt = box.find('.appointment').first(); }
	var value = parseInt(appt.attr('timestamp'), 10);
	return (isFinite(value) && value > 0) ? value : undefined;
}
function jawnosApptWindowTimestampSet(node, value) {
	var box = $(node && node.jquery ? node : $(node));
	var appt = box.closest('.appointment');
	if (!appt.length) { appt = box.find('.appointment').first(); }
	if (typeof value == 'undefined' || value === null || value === '') { appt.removeAttr('timestamp'); return; }
	appt.attr('timestamp', value);
}
function jawnosApptPanelsOpen(appointment) {
	var appt = $(appointment);
	if (!appt.length) { return false; }
	var names = jawnosApptPanelNames();
	for (var i = 0; i < names.length; i++) {
		if (appt.find('.' + names[i]).filter(':visible').length) { return true; }
	}
	return false;
}
function jawnosApptPanelsHidden(appointment) {
	$(appointment).each(function() {
		if (!jawnosApptPanelsOpen($(this))) { jawnosApptWindowTimestampSet($(this), undefined); }
	});
}
// A panel's request follows the window's timestamp when the walkman set one,
// otherwise the house's global time machine (the live centre timestamp).
function jawnosApptPanelTimestamp(node) {
	var win = jawnosApptWindowTimestamp(node);
	if (win !== undefined) { return win; }
	if (typeof timestamp != 'undefined' && timestamp) { return timestamp; }
	return Date.now();
}
function jawnosApptPanelTimeMachine(node) {
	if (jawnosApptWindowTimestamp(node) !== undefined) { return ''; }
	return localStorage.getItem('time_machine') || '';
}
$(document).on('click','.edit_app_submit', function() {
	var edit = $(this);
	var app = edit.attr('app');
	var uuid = edit.attr('uuid');
	var ea = $('.appointment_edit_area[uuid="' + uuid + '"]');
	// Only the controls this form actually rendered are written. An absent
	// control used to ride into the POST as '' (jQuery serialises undefined to
	// key=), which blanked good columns; the `sent` list lets the route tell
	// "unchanged" from "the person cleared this field".
	var payload = { app: app, uuid: uuid, sent: [] };
	var control = function (name) {
		return ea.find('input[attribute="' + name + '"], select[attribute="' + name + '"], textarea[attribute="' + name + '"]').first();
	};
	var put = function (name) {
		var f = control(name);
		if (!f.length) { return; }
		var v = (f.attr('type') == 'checkbox') ? (f.prop('checked') ? 'on' : 'off') : f.val();
		payload[name] = (v === undefined || v === null) ? '' : v;
		payload.sent.push(name);
	};
	var put_attr = function (name, attr) {
		var f = control(name);
		if (!f.length) { return; }
		var v = f.attr(attr);
		payload[name] = (v === undefined || v === null) ? '' : v;
		payload.sent.push(name);
	};
	put('duration');
	var name_input = ea.find('[attribute="app"]').first();
	if (name_input.length) { payload.app_name = name_input.val() || ''; payload.sent.push('app_name'); }
	put('account');
	put('project');
	put('start_notes');
	put('notes');
	put('end_notes');
	put('movement');
	put('amount');
	put('tax');
	put('aux');
	put('aux_description');
	put('total');
	put('vendor');
	put('unit');
	put('quantity');
	put('item');
	put('state');
	put_attr('timestamp', 'timestamp');
	put_attr('warranty', 'timestamp');
	$.each({ tax: 'has_tax', totes: 'has_totes' }, function (config, name) {
		var c = ea.find('.purchase_config[config="' + config + '"]');
		if (!c.length) { return; }
		payload[name] = c.attr('enabled') || 'off';
		payload.sent.push(name);
	});
	payload.sent = payload.sent.join(',');
	$.ajax({
		url: '/manager/edit_app',
		type: 'POST',
		data: payload,
		success: function(response) {
			edit.removeClass('medium_thumb');
			edit.addClass('large_thumb');
			setTimeout(function() {
				edit.removeClass('large_thumb');
				edit.addClass('medium_thumb');
			}, 2000);
		},
		error: function(xhr) {
			if (xhr && xhr.status == 409) { jawnosAlertText('That name is already in use.'); }
		},
	});
});

$(document).on('click', '.appointment_log_undo', function() {
	var b = $(this);
	var app = b.attr('app');
	var app_uuid = b.attr('app_uuid');
	var uuid = b.attr('uuid');
	if (b.attr('busy') === 'yes') { return; }
	b.attr('busy', 'yes');
	$.ajax({
		url: '/manager/appointment_log/undo',
		type: 'POST',
		data: { app: app, app_uuid: app_uuid, uuid: uuid },
		success: function(response) {
			b.attr('busy', 'no');
			if (response && response.removed) {
				$('.appointment_detail[uuid="' + app_uuid + '"]').remove();
				return;
			}
			if (typeof appointmentDetailGrabber === 'function') {
				appointmentDetailGrabber((response && response.app) || app, (response && response.uuid) || app_uuid);
			}
		},
		error: function() { b.attr('busy', 'no'); }
	});
});

$(document).on('click', '.edit_app_clone', function() {
	var b = $(this);
	var app = b.attr('app');
	var ea = b.closest('.appointment_edit_area');
	var status = ea.find('.edit_app_status');
	var name = $.trim(ea.find('[attribute="clone_name"]').val() || '');
	if (!name) { status.text('Type a name for the clone.'); return; }
	status.text('Cloning...');
	$.ajax({
		url: '/manager/clone_app',
		type: 'POST',
		data: { app: app, new: name, timestamp: Date.now() },
		success: function(response) {
			if (response && response.ok) { status.text('Cloned to ' + response.app + '.'); }
			else { status.text((response && response.error) || 'Could not clone.'); }
		},
		error: function(xhr) { status.text(xhr && xhr.status == 409 ? 'That name is already in use.' : 'Could not clone.'); }
	});
});

$(document).on('click', '.edit_app_delete', function() {
	var b = $(this);
	var app = b.attr('app');
	var uuid = b.attr('uuid');
	// This editor edits one record, so its trash deletes that record and only it.
	// Deleting a whole app lives in Configure -> the app's card, where the name
	// has to be typed first. It arms first: the first press turns the trash red
	// (the Ferwerda Charm armed delete, jawnosArmDelete) and the second press
	// deletes; the record is copied to every machine, so the armed label says so.
	jawnosArmDelete(b, function() {
		var ea = b.closest('.appointment_edit_area');
		var status = ea.find('.edit_app_status');
		status.text('Deleting...');
		$.ajax({
			url: '/manager/delete_app',
			type: 'POST',
			data: { app: app, uuid: uuid, timestamp: b.attr('timestamp'), type: b.attr('type'), server_time: Date.now() },
			success: function() {
				ea.html('').hide();
			},
			error: function() { status.text('Could not delete.'); }
		});
	}, { label: 'Press again to delete on every machine' });
});

$(document).on('click', '.delete_app', function() {
	var a = $(this);
	var app = a.attr('app');
	var formatted_name = a.attr('formatted_name');
	var formatted_time = a.attr('formatted_time');
	var formatted_duration = a.attr('formatted_duration');
	var uuid = a.attr('uuid');
	var app_type = a.attr('app_type');
	var server_time = a.attr('server_time');
	var timestamp = a.attr('timestamp');
	var armed = a.attr('armed');

	if (armed == 'yes') {
		$.ajax({
			url: '/manager/delete_app',
			type: 'POST',
			data: { app: app, uuid: uuid, timestamp: timestamp, type: app_type, server_time: server_time },
			success: function(response) {
				$('.appointment_detail[uuid="' + uuid + '"]').remove();
				if (response.deleter.status == 'start' || response.deleter.status == 'record') {
					continent_cancel(app);
				}
			},
			error: function(err) { 
				jawnosAlert('It didn\'t work! Try again!');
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

$(document).on('click', '.delete_file', function() {
	var a = $(this);
	var app_uuid = a.attr('app_uuid');
	var file_uuid = a.attr('file_uuid');
	var app = a.attr('app');
	if (a.attr('armed')) {
		$.ajax({
			url: '/manager/delete_file',
			type: 'POST',
			data: { app_uuid: app_uuid, file_uuid: file_uuid, app: app },
			success: function(response) {
				$.each(images, function(i,v) {
					if (v['app'] == response.app && response.file_uuid == v['uuid']) {
						images.splice(i,1);
						if (image_number == i && ($('#main_video').is(':visible') || $('#main_image').is(':visible'))) {
							galleryImageDisplayer();
						}
					}


				});
				$('[app_uuid="' + response.app_uuid + '"][file_uuid="' + response.file_uuid + '"]').remove();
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

// The image's function tags it for the reader that wants that kind: Map,
// Background, Diagram, Receipt, Signatorial or Floorplan (the Store's plan).
// The route keeps one settings list per kind, so the next reader finds the
// picture without scanning every appointment. Nothing reloads here: the row
// keeps its place, and a function with its own panel (Map, Receipt) draws it
// the next time the app is opened.
$(document).on('change', '.image_function_selection', function() {
	var select = $(this);
	var file_uuid = select.attr('uuid');
	var app_uuid = select.attr('app_uuid');
	var app = select.attr('app');
	if (!file_uuid || !app) { return; }
	$.ajax({
		url: '/manager/configure/image_function',
		type: 'POST',
		data: { app: app, app_uuid: app_uuid, file_uuid: file_uuid, func: select.val(), timestamp: Date.now() },
		dataType: 'json'
	});
});

$(document).on('change', '.file_information_updater', function() {
	var a = $(this);
	var value = a.val();
	var f = a.closest('.file_information');
	var attribute = a.attr('attribute');
	var file_uuid = f.attr('file_uuid');
	var app_uuid = f.attr('app_uuid');
	var app = f.attr('app');
	var data = { app: app, file_uuid: file_uuid, app_uuid: app_uuid, attribute: attribute, value: value };
	$.ajax({
		url: '/manager/file/information_updater',
		type: 'POST',
		data: data,
		success: function(response) {
			a.val(response['value']);
		}
	});
});


$(document).on('click', '.close_appointment', function() {
	var t = $(this);
	var p = t.closest('.appointment');
	var w = p.closest('.window_view');
	p.closest('.wind').remove();
	var height = $(window).height(); 
	if (p.find('#mouse_shadow')) { $('#mouse_shadow').css({ 'top': height }); }
	var containers = p.find('.appointment');
	if (containers.length == 1) {
		p.hide();
	}
	var app = t.attr('app');
	websocketStop(app);

	windowSaver();
	$('#' + app).remove();
	$('#' + app).closest('.wind').remove();
	if (w.find('.appointment :visible').length == 0) {
		w.hide();
	}
});

function appointmentMeasuresGrabber(a) {
	var parent = a.closest('.appointment');
	var app = a.attr('app');
	var container = parent.find('.re_measures');
	$.ajax({
		url: '/manager/appointment_measures',
		type: 'GET',
		data: { app: app, timestamp: jawnosApptPanelTimestamp(a), time_machine: jawnosApptPanelTimeMachine(a) },
		success: function(response) {
			container.html(response).show();
		}
	});
}


$(document).on('click', '.det', function() {

	var a = $(this);
	var parent = a.closest('.appointment');
	var app = a.attr('app');
	var container = parent.find('.re_details');
	// an area showing no appointments is not an open list: treat it as closed, so
	// the tap refetches the current timeframe's appointments instead of just hiding
	// an empty panel
	if (container.is(':visible') && container.find('.appointment_detail').length > 0) {
		container.html('<span class="detail_json" app="' + app + '">{}</span>').hide();
		jawnosApptPanelsHidden(parent);
	}
	else {
		appActExclusive(app, 'det');
		appointmentDetailsGrabber(a);
		container.show();
	}
	appActSync(app);
});

$(document).on('click', '.register', function() {
	var a = $(this);
	var parent = a.closest('.appointment');
	var app = a.attr('app');
	var container = parent.find('.re_register');
	if (container.is(':visible')) {
		container.html('').hide();
	}
	else {
		appActExclusive(app, 'register');
		registerGrabber(app);
		container.show();
	}
	appActSync(app);
});

function registerGrabber(app) {
	var container = $('.appointment[app="' + app + '"]').find('.re_register');
	$.ajax({
		url: '/manager/register_grabber',
		type: 'GET',
		data: { app: app, timestamp: timestamp },
		success: function(response) {
			container.html(response.html);
			openAttributeReopener(app)
		}
	});
}


var appDetailsScroll = {};

$(document).on('mousewheel touchmove', '.detail_area', function(e) {
	if ($(e.target).is('canvas')) {
		e.preventDefault();e.preventDefault();
	}
	var app = $(this).attr('app');
	var scroll = $(this).offset().top;
	var height = $(this).height();
	var cheight = $(this).closest('.appointment').height();
	if ((height - (cheight + Math.abs(scroll))) < 530) {
		if (appDetailsScroll[app]['reload'] == 0) {
			appDetailsScroll[app]['reload'] = 1;
			
		//	appointmentDetailsGrabber($(this),'scroll');
		}
	}
});

function appointmentDetailsGrabber(a,source,time_machine_override) {
	var parent = a.closest('.appointment');
	var app = a.attr('app');
	if ($('.wind[app="' + app + '"]').length > 0) {
		var container = parent.find('.re_details');
		container.html('');
		// The window's own timestamp while the walkman holds it, else the
		// global time machine; a closed window keeps no lock of its own.
		var timestamp = jawnosApptPanelTimestamp(a);
		var timeshift = localStorage.getItem('timeshift') + localStorage.getItem('timeshift_scope');
		// the walkman may read this app at a moment of its own, leaving the
		// house's time machine where it stands
		var time_machine = (typeof time_machine_override == 'undefined' || time_machine_override === null) ? jawnosApptPanelTimeMachine(a) : time_machine_override;
		var sorts = localStorage.getItem('sorts');
		var scope = localStorage.getItem('scope');
		var filter = localStorage.getItem('filter');

		if (source == 'scroll') {

		}

		var variables = { sorts: sorts, app: app, filter: filter, time_machine: time_machine, timeshift: timeshift, timestamp: timestamp, scope: scope };
		$.ajax({ 
			url: '/manager/appointment_details',
			type: 'GET',
			data: variables,
			success: function(response) {
				container.html(response);
				container.show();
				appointment_chron();
				appDetailsScroll[app]['reload'] = 0;
			}
		});
	}
}

function appointmentDetailGrabber(app,uuid) {
	// An empty uuid asks for the app's open detail(s). A renewal touches every
	// historic appointment and sends one refresh, not one per row; it must not
	// make every page post a detail request for rows that are not on screen.
	if (!uuid) {
		$('.appointment_detail[app="' + app + '"]').each(function() {
			var open = $(this).attr('uuid');
			if (open) { appointmentDetailGrabber(app, open); }
		});
		return;
	}
	// A uuid this page is not showing has nothing to redraw. The old code still
	// posted for it, so a stale or second-page push became a request for nothing.
	if ($('.appointment_detail[uuid="' + uuid + '"]').length === 0) { return; }
	if ($('.wind[app="' + app + '"]').length > 0) {
		var timestamp = jawnosApptPanelTimestamp($('.appointment_detail[uuid="' + uuid + '"]'));
		var timeshift = localStorage.getItem('timeshift') + localStorage.getItem('timeshift_scope');
		var time_machine = jawnosApptPanelTimeMachine($('.appointment_detail[uuid="' + uuid + '"]'));
		var sorts = localStorage.getItem('sorts');
		var scope = localStorage.getItem('scope');
		var filter = localStorage.getItem('filter');
		var variables = { uuid: uuid, sorts: sorts, app: app, filter: filter, time_machine: time_machine, timeshift: timeshift, timestamp: timestamp, scope: scope };
		var lists = []
		$('.appointment_detail[uuid="' + uuid + '"]').find('.appointment_list').each(function(i,v) {
			// Dist, Measures, Duties and Log come back from the app setting, so the
			// server render is newer than what was open here
			var list_name = $(v).attr('list');
			if (list_name == 'distance' || list_name == 'measures' || list_name == 'duties' || list_name == 'log') { return; }
			if ($(v).is(':visible')) {
				lists.push(list_name);
			}
		});
		$.ajax({
			url: '/manager/appointment_details',
			type: 'GET',
			data: variables,
			success: function(response) {
				var selector = '.appointment_detail[uuid="' + uuid + '"][app=\"' + app + '\"]';
				if ($(selector).length > 0) {
					$(selector).html($(response).find(selector).html());
				}
				else {
					$('.detail_area[app="' + app + '"]').append($(response).find(selector).clone());
				}
				appointment_chron();
				var q = $('.appointment_detail[app="' + app + '"]').length;
				$('.detail_quantity[app="' + app + '"]').text(q);
				$.each(lists, function(i,v) {
					$('.appointment_detail[uuid="' + uuid + '"]').find('.appointment_list[list="' + v + '"]').show();
				});
			}
		});
	}
}

function appointmentDetailsUpdater(app) {

	var updates = {};
	var selector1 = '.detail_area';
	if (app) {
		selector1 = '.detail_area[app="' + app + '"]';
	}
	$(selector1).each(function(n,ve) {
		var dapp = $(ve).attr('app');
		if ($('.wind[app="' + dapp + '"]').length > 0) {
			updates[dapp] = {};
			updates[dapp]['details'] = [];
			var data_text = $('.detail_json[app="' + dapp + '"]').text() || '{}';
			var data = {};
			try { data = JSON.parse(data_text); } catch (e) { data = {}; }
			// The saved request may have been the walkman's moment; read it again
			// at the window's own timestamp or the current global time machine.
			data.timestamp = jawnosApptPanelTimestamp(ve);
			data.time_machine = jawnosApptPanelTimeMachine(ve);
			updates[dapp]['data'] = data;
			$.ajax({
				url: '/manager/appointment_details',
				type: 'GET',
				data: updates[dapp]['data'],
				success: function(response) {
					var results = $(response).find('.appointment_detail[app="' + dapp + '"]');

					results.each(function(i,v) {
						var uuid = $(v).attr('uuid');
						var last_update = $(v).attr('last_update');
						var selector = '.appointment_detail[app="' + dapp + '"][uuid="' + uuid + '"]';
						var vn = $(selector);
						if (vn.length > 0 && vn.is(':visible')) {
							if ($(v).attr('last_update') > vn.attr('last_update')) {
								vn.replaceWith($(v).clone());
							}
						}
						else {
							$('.detail_area[app="' + dapp + '"]').append($(v).clone());
						}
						var q = results.length;
						$('.detail_quantity[app="' + dapp + '"]').text(q);
					});
				}	
			});
		}
	});
}

$(document).on('click', '.notespace', function() {
	var text = $(this).html();
	text = text.replaceAll('<br>', "\n");
	
	var notes = $(this).closest('.appointment').find('.notes');

	notes.val(text);


});

$(document).on('click', '.notes_toggle', function() {
	var toggle = $(this);
	var timestamp = Date.now();
	var app = toggle.attr('app');
	var app_timestamp = toggle.attr('timestamp');
	var server_time = toggle.attr('server_time');
	var uuid = toggle.attr('uuid');
	var appointment = toggle.closest('.appointment_detail');
	var notespace = appointment.find('.notespace');
	if (notespace.html() == '') {
		$.ajax({
			url: '/manager/note_retriever',
			type: 'GET',
			data: { app_timestamp: app_timestamp, timestamp: timestamp, app: app, server_time: server_time, uuid: uuid },
			success: function(response) {
				notespace.html(response.notes).show();
			}
		});
	}
	else {
		notespace.html('');
		notespace.hide();
	}
});


$(document).on('click', '.leave', function() {
	jawnosLeaveMenu($(this));
});

// The Leave button is the house's power menu. Exit is what Leave always did -
// seal the database and end the session. The rest ask this machine to restart,
// shut down, sleep, darken the screen or end the session. A machine that cannot
// do one (the Android app) does not carry it: the start menu renders `power`
// from subs::power_actions().
function jawnosLeaveMenu(toggle) {
	if (typeof startMenuCloser == 'function') { startMenuCloser(0); }
	var supported = String((toggle && toggle.attr('power')) || '').split(',');
	var choices = [
		{ action: 'exit', label: 'power_exit', note: 'Encrypt the database and close the session' }
	];
	var extra = {
		restart: { label: 'power_restart', note: 'Restart the computer' },
		shutdown: { label: 'power_shutdown', note: 'Turn the computer off' },
		sleep: { label: 'power_sleep', note: 'Suspend, the same as closing the lid' },
		screen_off: { label: 'power_screen_off', note: 'Darken the display' },
		logout: { label: 'power_logout', note: 'End this session' }
	};
	$.each(supported, function (i, action) {
		if (extra[action]) { choices.push($.extend({ action: action }, extra[action])); }
	});
	var html = '<div class="leave_power_menu">';
	$.each(choices, function (i, choice) {
		html += '<button type="button" class="leave_power_button" data-leave-action="' + choice.action + '">'
			+ '<span class="leave_power_label">' + jawnosT(choice.label) + '</span>'
			+ '<span class="leave_power_note">' + jawnosT(choice.note) + '</span>'
			+ '</button>';
	});
	html += '</div>';
	jawnosAlert(html, { title: jawnosT('power_leave') });
}

$(document).on('click', '.leave_power_button', function() {
	var action = $(this).attr('data-leave-action');
	if (action == 'exit') { jawnosAlertClose(); leave(); return; }
	jawnosLeavePower(action);
});

function jawnosLeavePower(action) {
	var working = action == 'sleep' ? 'Sleeping…' : (action == 'restart' ? 'Restarting…'
		: (action == 'screen_off' ? 'Darkening the screen…'
		: (action == 'logout' ? 'Logging out…' : 'Shutting down…')));
	jawnosAlert('<p class="leave_power_working">' + jawnosT(working) + '</p>', { title: jawnosT('power_leave') });
	$.ajax({
		url: '/manager/power',
		type: 'POST',
		dataType: 'json',
		data: { action: action, timestamp: Date.now() },
		success: function(response) {
			if (response && response.ok) { return; }
			jawnosAlert('<p>' + jawnosT('That did not work.') + '</p>', { title: jawnosT('power_leave') });
		},
		error: function() {
			jawnosAlert('<p>' + jawnosT('That did not work.') + '</p>', { title: jawnosT('power_leave') });
		}
	});
}

function leave() {
	var d = JSON.stringify(localStorage);
	jpStop();
	websocketStop();
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/leave',
		type: 'POST',
		data: { timestamp: timestamp, debriefer: d },
		success: function(response) {
			localStorage.clear();
			// The reply already is the gate. Reloading asked the tree for it again
			// at the exact moment the house closed; using the reply means the
			// screen the person gets is the one the server drew.
			if (response && response.indexOf('<html') >= 0) {
				document.open();
				document.write(response);
				document.close();
			}
			else {
				location.reload();
			}
		},
		error: function(xhr) {
			// A failed seal keeps the database. Say so and leave the session
			// where it is; the old handler only logged and the page looked dead.
			var msg = (xhr && xhr.responseJSON && xhr.responseJSON.error)
				? xhr.responseJSON.error
				: 'Could not seal the database; it was kept.';
			jawnosAlert('<p>' + jawnosT(msg) + '</p>', { title: jawnosT('power_leave') });
		}
	});
}

var lockSessionTap = null;
function jawnLockScreen(scope) {
	$.post('/manager/lock_session', {
		scope: scope || '',
		device_uuid: localStorage.getItem('device_uuid') || ''
	}, function(res) {
		// the reply carries the overlay: the screen that pressed the lock must
		// cover itself now, not wait for a websocket push that a handheld's
		// worker may not be listening for
		if (!res || !res.ok || !res.html) { return; }
		var pf = $('#padlock_frame');
		// the same black screen a refresh shows: without an opaque backdrop the
		// hidden desktop's texture showed through and the lock looked different
		// depending on which path had turned it
		pf.html(res.html).css({ position: 'fixed', 'z-index': 60000, 'background-color': '#101010' }).show();
		$('#everything').hide();
	}, 'json');
}

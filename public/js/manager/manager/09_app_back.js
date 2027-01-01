function openApps() {
	var apps = [];
	$('.appointment').each(function(i,v) {
		  apps.push($(v).attr('app'));
	});
	return apps;
}

// A press on a title bar brings that window forward. On the tile, forward is the
// foot of the pile, so the tile walks it there with a slide; a free or pinned
// window keeps its place. The raise does not bounce.
function pressWindow(win) {
	if (typeof windowTiledPress === 'function') { windowTiledPress(win); return; }
	topLevelNow(win);
}

$(document).on('click', '.top_navbar, .neighbour_window, .room_appt', function(e) {
	var clicker = $(this);
	var win = clicker.closest('.wind');
	var text = $(this).attr('app');
	if ($(e.target).closest('.navbar_buttons, .navbar_quiet, .window_icon_holder').length) { return false; }
	if (typeof windowStacker === 'function' && typeof windowPhoneChecker === 'function'
		&& windowPhoneChecker() && clicker.hasClass('top_navbar')) {
		// a phone walks its pile on touchend, not here: a title bar that was just
		// dragged has its click swallowed by jQuery UI's drag, so the click cannot
		// be trusted to fire at all. Nothing to do on this one.
		return false;
	}

	var app = JSON.stringify({ name: text });
	var timestamp = Date.now();
	if (text == 'music' ) {
		var music_window = $('#music').closest('.wind').attr('id');
		pressWindow($('#' + music_window));
	}
	else if (text == 'video') {
		var video_window = $('#video').closest('.wind').attr('id');
		pressWindow($('#' + video_window));
	}
	else if ( text == 'gallery' ) {
		var wind = win.attr('id');
		pressWindow($('#' + wind));
	}
	else if (text == 'marker') {
		var wind = $('#marker').closest('.wind').attr('id');
		pressWindow($('#' + wind));
	}
	else if (text == 'mailbox') {
		var wind = $('#marker').closest('.wind').attr('id');
		pressWindow($('#' + wind));
	}
	else if (text == 'terminal') {
		pressWindow(win);
	}
	else {
		pressWindow(win);
	}
	if ($('.wind[app="' + text +'"]').length == 0) {
		appointmentGrabber(text,Date.now());
	}

});

// A phone's title-bar tap walks the pile. It is taken on touchend, not click,
// because a window that was just dragged has its click swallowed by jQuery UI's
// drag state - the touch itself always fires, so the walk hangs off that. The
// walk slides without a bounce.
$(document).on('touchend', '.wind > .top_navbar', function(e) {
	if (typeof windowPhoneChecker != 'function' || !windowPhoneChecker()) { return; }
	if ($(e.target).closest('.navbar_buttons, .navbar_quiet, .window_icon_holder').length) { return; }
	if (typeof windowStacker != 'function') { return; }
	windowStacker($(this).attr('app'));
});

// ---------------------------------------------------------------- app sections
//
// Two forms a window carries but does not show - the details (transaction) panel
// and the app's measures - are fetched the first time a control reveals them
// instead of being rendered into every open. A window is ~42 KB of HTML, and the
// details form alone was 11 KB of it for a form nobody had asked to see.
//
// The placeholder is replaced in place, so every selector that already looks for
// .app_details or .app_measure keeps working once the fetch lands; a second
// press finds the form already there.
function appSectionGrabber(app, section, container, done) {
	var scope = container && container.length ? $(container) : $('.appointment[app="' + app + '"]');
	var holder = scope.find('.app_section_placeholder[section="' + section + '"]').first();
	if (!holder.length) { if (done) { done(); } return; }
	if (holder.attr('loaded') == 'yes' || holder.attr('loading') == 'yes') { if (done) { done(); } return; }
	holder.attr('loading', 'yes');
	$.ajax({
		url: '/manager/app_section',
		type: 'GET',
		data: { app: app, section: section },
		success: function(response) {
			holder.removeAttr('loading');
			// an empty answer is a question worth asking again later, not a form
			if (response) { holder.attr('loaded', 'yes').html(response); }
			if (done) { done(); }
		},
		error: function() {
			// a failed fetch leaves the placeholder: the next press asks again
			holder.removeAttr('loading');
			if (done) { done(); }
		}
	});
}

$(document).on('click', '.reset', function() {
	var appointment = $(this).closest('.appointment');
	var app = appointment.attr('app');
	var details = appointment.find('.app_details');
	if (details.is(':visible')) {
		details.hide();
		appActSync(app);
	}
	else {
		appActExclusive(app, 'reset');
		// the form arrives hidden; showing it happens once it has landed
		appSectionGrabber(app, 'details', appointment, function() {
			appointment.find('.app_details').show();
			// the panel is only open once the form has landed, so the act frame
			// is sent from here, not from the click
			appActSync(app);
		});
	}

});

function projectAccountGrabber(details) {
	var container = details.closest('.appointment');
	var form = container.find('.app_details');
	former = form;
	var account = form.find('.account').val();
	var project = form.find('.project').val();
	var movement = form.find('.movement').val();
	var current_project = localStorage.getItem('project');

	if (current_project != 'all') {
		project = current_project;
	}
	return { account: account, project: project, movement: movement };
}

var appointmentLockingMechanism;
$(document).on('click', '.appointment_locking_mechanism', function() {
	var alm = $(this);
	var status = alm.attr('status');
	clearInterval(appointmentLockingMechanism);
	if (status == 'on') {
		alm.css({'background-color':'lightgrey'});
	}
	else {
		status = 'on';
		alm.css({'background-color':'red'});
		appointmentLockingMechanism = setTimeout(function() {
			alm.attr('status','off');
			alm.css({ 'background-color': 'lightgrey'});
		},4000);
	}
	alm.attr('status', status);
});

var former;
$(document).on('click', '.save_appointment', function(e) {
	var caller = $(this);
	// The calendar button asks for its last day first. The house dialog's blank
	// answer keeps the default: one day, the midnight to the midnight after it.
	if (caller.attr('type') == 'day' && typeof jawnosPrompt == 'function') {
		jawnosAllDayDialog(caller, e);
		return;
	}
	managerReset(caller, e);
});

var jawnosAllDayPress = null;
function jawnosAllDayDialog(caller, e, base) {
	jawnosAllDayPress = {
		caller: caller,
		event: e,
		base: (base && typeof base == 'object') ? base : null,
		at: (base && base.at) ? base.at : Date.now()
	};
	jawnosPrompt(
		jawnosT('Through (leave blank for one day)'),
		'',
		function(through) {
			var press = jawnosAllDayPress;
			jawnosAllDayPress = null;
			if (!press) { return; }
			// A press the prediction held is replayed with the values it captured;
			// the dialog only adds the last day to that same press.
			var retry = press.base ? $.extend({}, press.base) : {};
			retry.day_through = String(through === undefined || through === null ? '' : through);
			retry.at = press.at;
			managerReset(press.caller, press.event, retry);
		},
		{ title: jawnosT('All day'), on_cancel: function() { jawnosAllDayPress = null; } }
	);
}

// A start and a stop are one story, and a person can press them faster than
// the manager answers. Two requests in flight can be answered out of order, and
// a stop clicked before the start's reply carries the header's old session
// uuid. Queue the presses per app: each waits for the reply before the next
// goes out, and a stop re-reads the running session when it is sent - by then
// the header is the one the press before it wrote.
var appointmentResetQueue = {};
function appointmentResetSend(app, type, data, done, fail) {
	var key = app || '';
	var q = appointmentResetQueue[key] || (appointmentResetQueue[key] = []);
	q.push({ type: type, data: data, done: done, fail: fail });
	if (q.length === 1) { appointmentResetDrain(key); }
}
function appointmentResetDrain(key) {
	var q = appointmentResetQueue[key];
	if (!q || !q.length) { return; }
	var item = q[0];
	if (item.type == 'stop') {
		var live = $('.appointment[app="' + item.data.app + '"] .appointment_header_background').attr('running_uuid');
		if (live) { item.data.uuid = live; }
	}
	$.ajax({
		url: '/manager/reset',
		type: 'POST',
		data: item.data,
		// A press the server never answers must not hold every later press
		// behind it forever; every healthy path answers in well under this.
		timeout: 20000,
		success: function(response) {
			q.shift();
			// Send the next press as soon as this reply lands. Apply the header
			// first - it is what a queued stop reads for its session uuid - but
			// do not let continent_record and the rest of the post-press UI work
			// hold the queue: that delay made a later press arrive after a newer
			// switch event and be dropped as older.
			if (response && response['header'] && typeof jawnosHeaderApply === 'function') {
				jawnosHeaderApply(item.data.app, response['header'], response['server_time']);
			}
			// The theme is pushed over the websocket too, but this press must not
			// depend on a live socket to change the room it just moved into. The
			// bundle is the same one the push carries; the apply is in place and the
			// signature drops a duplicate that the push already landed.
			if (response && response['theme'] && typeof jawnosThemeBundleApply === 'function') {
				jawnosThemeBundleApply(response['theme']);
			}
			// The reply carries the line the press just changed, so the rail is
			// redrawn at once instead of waiting for the next poll. The height is
			// held to the rail's band, or to nothing when the line has emptied.
			if (response && response['clothesline'] && typeof clotheslineHanger === 'function') {
				if (typeof clotheslineEnabled != 'undefined' && typeof clothesLineBaseHeight != 'undefined') {
					clothesLineHeight = (clotheslineEnabled && response['clothesline'].length) ? clothesLineBaseHeight : 0;
				}
				clotheslineHanger(response['clothesline']);
				if (typeof deskPosition === 'function') { deskPosition(); }
			}
			appointmentResetDrain(key);
			if (item.done) { item.done(response); }
		},
		error: function(error) {
			q.shift();
			appointmentResetDrain(key);
			if (item.fail) { item.fail(error); }
		}
	});
}


function managerReset(caller,e,press) {
	var lockingStatus = 'off';
	var replay = (press && typeof press == 'object') ? press : null;
	var captured = (replay && replay.values && typeof replay.values == 'object') ? replay.values : null;

	var details = caller;
	var pa = projectAccountGrabber(details);
	var app = details.attr('app');
	if (app && typeof jawnosLatencyRecordStart === 'function') { jawnosLatencyRecordStart(app, Date.now()); }
	var container = details.closest('.appointment');
	var form = container.find('.app_details');
	former = form;
	// A press made against the prediction is replayed against the window the
	// server just installed: put the values it showed back into that form so the
	// appointment is the one the person made, not the fresh render's state.
	if (captured) {
		if (captured.ago !== undefined) { container.find('.ago').val(captured.ago); }
		if (captured.duration !== undefined) { container.find('.duration').val(captured.duration); }
		if (captured.quantity !== undefined) { container.find('.main_input.quantity').val(captured.quantity); }
		if (captured.schedule !== undefined) { container.find('.schedule').val(captured.schedule); }
		if (captured.warranty !== undefined) { container.find('.warranty').val(captured.warranty); }
		if (captured.notes !== undefined) { container.find('.text_editor').html(captured.notes); }
	}
	if (container.find('.appointment_locking_mechanism').attr('status') == 'on' || e.ctrlKey == true) {
		lockingStatus = 'on';
	}
	var project = (captured && captured.project !== undefined) ? captured.project : pa['project'];
	var movement = pa['movement'];

	var club = form.find('.club').val();
	var camera = details.attr('camera');
	var feed = details.attr('feed');
	var type = details.attr('type');
	// the media group's video/audio/screen buttons are record presses: the button
	// names the source, the row is a type=record like any other (so it moves
	// stock, stops, and edits the same way). A plain record press reads the
	// record row's machine too, so the dropdown governs every way of recording.
	var recorder = '';
	var media_group = details.attr('media_group') || '';
	if (media_group == 'record' && (type == 'video' || type == 'audio' || type == 'screen')) {
		recorder = type;
		type = 'record';
	}
	else if (!media_group && type == 'record') {
		media_group = 'record';
	}
	var media_machine = media_group ? container.find('.media_machine[group="' + media_group + '"]').first() : $();
	var remote_uuid = media_machine.length ? (media_machine.val() || '') : '';
	// The screen's source travels with the press: a remote recorder matches the
	// name in its own list.
	var screen_source = (recorder == 'screen' && typeof jpScreenSource === 'function')
		? jpScreenSource(app) : { id: '', name: '' };
	var remote_signatorial = media_machine.length ? (media_machine.find('option:selected').attr('data-signatorial') || '') : '';
	var digits = details.attr('digits');
	// A day carries no event name: its band is named by the appointment it was
	// pressed in. Every other press keeps the editor's item first, then the
	// card's (an app with no editor item, such as a plain appointment).
	var item;
	if (type == 'day') {
		item = '';
	}
	else {
		var item_field = form.find('.item');
		if (!item_field.length) { item_field = container.find('.item'); }
		item = item_field.val();
	}
	var amount = form.find('.amount').val();
	var ago = (captured && captured.ago !== undefined) ? captured.ago : ($('#ago').val() || container.find('.ago').val());
	var duration = (captured && captured.duration !== undefined) ? captured.duration : container.find('.duration').val();
	// A duration the person typed is an account of this session; one the window
	// restored from an earlier visit is just the client's remembered field. The
	// stop may use the first and must not mistake the second for a length.
	var duration_typed = (captured && captured.duration_typed !== undefined) ? captured.duration_typed
		: ((duration && typeof jawnosAppFieldGet === 'function'
			&& jawnosAppFieldGet(app, 'duration_typed') === 'yes') ? 'yes' : 'no');
	var schedule = (captured && captured.schedule !== undefined) ? captured.schedule : container.find('.schedule').val();
	var day_through = (replay && replay.day_through !== undefined) ? String(replay.day_through) : '';
	var quantity = (captured && captured.quantity !== undefined) ? captured.quantity : container.find('.main_input.quantity').val();
	var notes = (captured && captured.notes !== undefined) ? captured.notes : container.find('.text_editor').html();
	// The click's own moment, not the replay's: a start pressed against a slow
	// prediction lands with the timestamp the person pressed it.
	var now = (replay && replay.at) ? replay.at : Date.now();
	// a stop names the session it closes: the appointment header carries the open
	// session's uuid, so the server stops that row on every machine and not
	// whichever open session each machine happens to hold (which left a stale one
	// behind to be swept up by the next stop)
	var running_uuid = '';
	if (type == 'stop') {
		running_uuid = container.find('.appointment_header_background').attr('running_uuid') || '';
	}
	var time_machine = (captured && captured.time_machine !== undefined) ? captured.time_machine : ($('#time_machine').val() || localStorage.getItem('time_machine'));
	var timeshift = (captured && captured.timeshift !== undefined) ? captured.timeshift : (localStorage.getItem('timeshift') + localStorage.getItem('timeshift_scope'));
	var warranty = (captured && captured.warranty !== undefined) ? captured.warranty : container.find('.warranty').val();
	var navigation = container.attr('navigation');
	// A usual press that came back as a question is re-sent with the kind the
	// person chose; an ordinary press carries neither.
	var usual_kind = (replay && replay.usual_kind) ? String(replay.usual_kind) : '';
	var usual_remember = (replay && replay.usual_remember) ? String(replay.usual_remember) : '';
	// The dialog's OK is the confirmation for a kind that sends something; the
	// server refuses a message until it sees this flag.
	var usual_confirm = (replay && replay.usual_confirm) ? String(replay.usual_confirm) : '';
	var measure_is_open = false;

	if (container.find('.re_measures').is(':visible')) {
		measure_is_open = true;
	}

	if (type == 'stop') {
		continent_cancel(app);
	}
	var data = { 
		app: app, 
		timestamp: now, 
		uuid: running_uuid,
		type: type, 
		ago: ago,
		duration: duration,
		duration_typed: duration_typed,
		warranty: warranty,
		project: project,
		amount: amount,
		item: item,
		notes: notes,
		time_machine: time_machine,
		timeshift: timeshift,
		camera: camera,
		feed: feed,
		remote_uuid: remote_uuid,
		remote_signatorial: remote_signatorial,
		recorder: recorder,
		screen: screen_source.id,
		screen_name: screen_source.name,
		digits: digits,
		schedule: schedule,
		day_through: day_through,
		movement: movement,
		measure_is_open: measure_is_open,
		quantity: quantity,
		lockingStatus: lockingStatus
	};
	if (usual_kind) { data.usual_kind = usual_kind; }
	if (usual_remember) { data.usual_remember = usual_remember; }
	if (usual_confirm) { data.usual_confirm = usual_confirm; }
	appointmentResetSend(app, type, data, function(response) {
				// A usual press may answer with a question, a capture or an error
				// instead of a write. These are read before the clear and the place
				// record: an ask wrote nothing, and a capture is the press's next
				// half, filed on the row the server just named.
				if (response && response['usual_ask']) {
					if (usual_kind) {
						// a kind was already chosen; asking again would loop
						jawnosAlertText(jawnosDialogT('The usual could not be chosen.'));
						return;
					}
					var ask = response['usual_ask'];
					jawnosUsualChoice(ask['candidates'] || [], ask['chosen'] || '', function(signature, remember) {
						var retry = { at: now, usual_kind: signature, usual_confirm: 'on' };
						if (remember) { retry.usual_remember = 'on'; }
						if (replay && replay.values) { retry.values = replay.values; }
						managerReset(details, e, retry);
					}, function() { /* cancel writes nothing */ });
					return;
				}
				if (response && response['usual_capture']) {
					// the header is the press's own; apply it once more here so the
					// capture opens against the row it named
					if (response['header'] && typeof jawnosHeaderApply === 'function') {
						jawnosHeaderApply(app, response['header'], response['server_time']);
					}
					usualCaptureOpen(response['usual_capture']);
					return;
				}
				if (response && response['usual_error']) {
					jawnosAlertText(response['usual_error']);
					return;
				}
				appClearer(app)
				// The start/stop frame is also pushed over the websocket, but the
				// press that caused it must not depend on a live socket to show
				// the result: the reset returns the header it just rendered.
				if (response && response['header'] && typeof jawnosHeaderApply === 'function') {
					jawnosHeaderApply(app, response['header'], response['server_time']);
				}
				if (response && response.schedule_ask && typeof assistantAskFresh === 'function') {
					assistantAskFresh(app, response.schedule_ask);
				}
//			centreViewWriter(response);
		//	if ($('.now').attr('presence') != 'not') {

				if (type != 'start' && type != 'record' && navigation != 'resume') {
					navigation = 'once';
				}
				var diff = numeral(timestamp).value - numeral(now).value;
				diff = Math.abs(diff);
			//	if (diff < (1000 * 60)) {
					continent_record({'uuid':response['uuid'], 'app':response['app'],'purpose':'app','timestamp':response['timestamp'],'navigation':navigation});
			//	}
				calculator();
			// the line under the Extra group's buttons follows the press that
			// just wrote one; the reply already carries it when the server
			// computed the profile for the press
			if (type == 'usual' || type == 'pre_usual') {
				usualSummaryRefresh(app, (response && response['usual_line'] !== undefined) ? String(response['usual_line']) : null);
			}
		//	}
		},
		function(error) { console.log(error) });
}

// A usual press may ask for a capture of the extras: a photo, a scan or a
// video. The header has already landed in appointmentResetSend; this dispatches
// on the kind the server named, the same way the wrapper's own buttons do, so
// the result is filed onto the row the server just installed.
function usualCaptureOpen(capture) {
	capture = capture || {};
	var app = capture['app'] || '';
	var uuid = capture['uuid'] || '';
	var machine = capture['machine'] || '';
	var feed = capture['feed'] || '';
	var kind = capture['kind'] || 'image';
	var camera = (capture['camera'] === undefined || capture['camera'] === null) ? '0' : String(capture['camera']);
	var timestamp = capture['timestamp'] || Date.now();
	if (kind === 'scan') {
		// a flatbed or feeder scan is not a picture: the route takes the feed
		$.ajax({
			url: '/manager/scan_document',
			type: 'POST',
			data: { app: app, uuid: uuid, feed: feed, timestamp: timestamp, usual: 1 },
			error: function() {
				jawnosAlertText(jawnosDialogT('The scanner could not take the document.'));
			}
		});
		return;
	}
	if (kind === 'video') {
		if (window.JawnCamera && typeof window.JawnCamera.video === 'function') {
			window.__jawnCameraPending = { app: app, uuid: uuid, camera: camera, timestamp: timestamp, usual: true };
			window.JawnCamera.video();
			return;
		}
		// a page without the video bridge: the route records it
		$.ajax({
			url: '/manager/take_picture',
			type: 'POST',
			data: { app: app, uuid: uuid, camera: camera, remote_uuid: machine, timestamp: timestamp, native_kind: 'video', usual: 1 },
			error: function() {
				jawnosAlertText(jawnosDialogT('The camera could not record the video.'));
			}
		});
		return;
	}
	// image (or no kind): the native photo bridge when it answers, else the route
	if (typeof jawnCameraAvailable == 'function' && jawnCameraAvailable() && (camera === '0' || camera === '1')) {
		window.__jawnCameraPending = { app: app, uuid: uuid, camera: camera, timestamp: timestamp, usual: true };
		window.JawnCamera.photo(camera);
		return;
	}
	$.ajax({
		url: '/manager/take_picture',
		type: 'POST',
		data: { app: app, uuid: uuid, camera: camera, remote_uuid: machine, timestamp: timestamp, usual: 1 },
		error: function() {
			jawnosAlertText(jawnosDialogT('The camera could not take the picture.'));
		}
	});
}

// The line under the Extra group's buttons: what the house thinks "the usual"
// fills for this app. It is asked when the group opens, and asked again after a
// press wrote one, so the words follow the press without a reload. A missing
// endpoint (or a failed read) leaves the line empty and the next open asks
// again.
function usualSummaryFill(app, force) {
	if (!app) { return; }
	var spans = $('.appointment[app="' + app + '"] .usual_summary[app="' + app + '"]');
	if (!spans.length) { return; }
	if (!force && spans.attr('filled') == 'yes' && spans.attr('stale') != 'yes') { return; }
	if (spans.attr('loading') == 'yes') { return; }
	var t = (typeof jawnosT === 'function') ? jawnosT : function (s) { return s; };
	spans.attr('loading', 'yes');
	$.ajax({
		url: '/manager/usual',
		type: 'GET',
		data: { app: app },
		dataType: 'json',
		timeout: 10000,
		success: function(response) {
			spans.removeAttr('loading');
			var line = (response && response['line'] !== undefined && response['line'] !== null) ? String(response['line']) : '';
			if (!line.length) {
				spans.removeAttr('filled').removeAttr('stale').text('');
				return;
			}
			spans.attr('filled', 'yes').removeAttr('stale').text(t('Usual: ') + t(line));
		},
		error: function() {
			spans.removeAttr('loading');
		}
	});
}

function usualSummaryRefresh(app, line) {
	var spans = $('.appointment[app="' + app + '"] .usual_summary[app="' + app + '"]');
	// The press already computed this profile, so its reply carries the line: no
	// second /manager/usual read after every press. A reply without one (an older
	// server) falls back to the fetch.
	if (typeof line === 'string') {
		spans.removeAttr('stale').removeAttr('loading');
		if (!line.length) {
			spans.removeAttr('filled').text('');
			return;
		}
		var t = (typeof jawnosT === 'function') ? jawnosT : function (s) { return s; };
		spans.attr('filled', 'yes').text(t('Usual: ') + t(line));
		return;
	}
	spans.attr('stale', 'yes');
	usualSummaryFill(app, true);
}

function appClearer(app) {
	// the note has been filed on the appointment: the draft it grew from is done
	if (typeof jawnosAppDraftSend === 'function') { jawnosAppDraftSend(app, ''); }
	$('.appointment[app="' + app + '"]').each(function(i,v) {
		var container = $(v);
		jawnosAppFieldRemove(app, 'notes');
		jawnosAppFieldRemove(app, 'ago');
		jawnosAppFieldRemove(app, 'duration');
		jawnosAppFieldRemove(app, 'duration_typed');
		container.find('.ago').val('');
		container.find('.duration').val('');
		container.find('.schedule').val('');
		container.find('.text_editor').html('').trigger('change');
	});
	// the readings under ago and warranty belong to the moment the press just
	// wrote, so they are asked again rather than left on the old words
	if (typeof jawnosTimePreviewPaintApp === 'function') { jawnosTimePreviewPaintApp(app); }
	// and the period readings, if the person has them open, follow the same press
	appointmentStatsReload(app);
}

// The bottom line is a row of headers with one panel open at a time. The
// evaluation comes with the window; the readings behind the other headers are
// fetched the first time one is pressed, so a window nobody reads them from pays
// nothing for them.
function appointmentStatsShow(stats, stat) {
	stats.find('.appointment_stats_header').each(function() {
		var chosen = ($(this).attr('stat') || '') === stat;
		$(this).toggleClass('selected', chosen).attr('aria-selected', chosen ? 'true' : 'false');
	});
	stats.find('.appointment_stats_panel').each(function() {
		$(this).toggle(($(this).attr('stat') || '') === stat);
	});
}

function appointmentStatsOpen(stats, stat) {
	var app = stats.attr('app') || '';
	var holder = stats.find('.app_section_placeholder[section="stats"]').first();
	if (holder.length && holder.attr('loading') === 'yes') {
		// a press while a read is in flight does not ask again: the answer that
		// lands reads this, so the panel the person last pressed is the one that
		// opens
		stats.attr('stats_wanted', stat);
		appointmentStatsShow(stats, stat);
		return;
	}
	if (stat !== 'evaluation' && !stats.find('.appointment_stats_panel[stat="' + stat + '"]').length) {
		// the placeholder says it is loading (its CSS reads these words) and the
		// answer replaces them with the panel
		holder.attr('data-loading-text', (typeof jawnosT === 'function') ? jawnosT('Loading…') : 'Loading…');
		stats.attr('stats_wanted', stat);
		appointmentStatsShow(stats, stat);
		appSectionGrabber(app, 'stats', stats, function() {
			var wanted = stats.attr('stats_wanted') || stat;
			stats.removeAttr('stats_wanted');
			appointmentStatsShow(stats, wanted);
		});
		return;
	}
	appointmentStatsShow(stats, stat);
}

// The chosen reading belongs to the app, not to the window: closing on the
// money column and opening the appointment again comes back to money. The
// choice is kept in this browser, beside the other preferences; the panel is
// still fetched the first time it is needed, so remembering one costs nothing
// until its window opens.
function appointmentStatsRemember(app, stat) {
	if (!app) { return; }
	try { localStorage.setItem('appointment_stats_' + app, stat || ''); } catch (e) {}
}

function appointmentStatsRemembered(app) {
	if (!app) { return ''; }
	try { return localStorage.getItem('appointment_stats_' + app) || ''; } catch (e) { return ''; }
}

function appointmentStatsRestore(scope) {
	$(scope || document).find('.appointment_stats').each(function() {
		var stats = $(this);
		var stat = appointmentStatsRemembered(stats.attr('app') || '');
		// a header that has since gone (the app was rewritten) falls back to the
		// evaluation the window already shows, rather than an empty panel
		if (!stat || stat === 'evaluation') { return; }
		if (!stats.find('.appointment_stats_header[stat="' + stat + '"]').length) { return; }
		appointmentStatsOpen(stats, stat);
	});
}

$(document).on('click', '.appointment_stats_header', function() {
	var stats = $(this).closest('.appointment_stats');
	var stat = $(this).attr('stat') || '';
	appointmentStatsRemember(stats.attr('app') || '', stat);
	appointmentStatsOpen(stats, stat);
});

// A save can move the readings a Start or Stop just changed. A panel that is
// showing is fetched again in place; one that is not showing drops its snapshot,
// so the next press reads the new moment rather than the old one.
function appointmentStatsReload(app) {
	$('.appointment_stats[app="' + app + '"]').each(function() {
		var stats = $(this);
		var holder = stats.find('.app_section_placeholder[section="stats"]').first();
		if (!holder.length || holder.attr('loaded') !== 'yes') { return; }
		var stat = stats.find('.appointment_stats_header.selected').attr('stat') || '';
		holder.removeAttr('loaded').empty();
		if (stat === 'evaluation' || !stat) { return; }
		appointmentStatsOpen(stats, stat);
	});
}

function centreViewWriter(response, refreshWin, options) {
	// windowMaker decides for itself whether the app's window is already on the
	// page (it has the .wind nodes), so all this did was run windowMaker again
	// for every .appointment carrying the app - and the first call had already
	// replaced the window, so those repeats redrew the same thing. The cost was
	// a full jQuery parse of the response plus a jQuery wrap of every
	// .appointment on the page, hundreds on a busy desk. Parse once, as inert
	// DOM, and hand that same parse to windowMaker. A caller that knows which
	// window this render belongs to (a restore's painted shell) names it, so
	// the render restamps onto that window instead of appending a second one
	// whose stamp the server minted for itself.
	windowMaker(response, windowResponseFragment(response), refreshWin || null, options || null);
	appointment_chron();
}


function appointmentGrabber(app,timestamp,source) {
	var latencyAt = Date.now();
	var waiter = 0;
	if (timestamp == '') {
		timestamp = jawnosWindowTimestamp();
	}
	// The press holds the slot its window will take, so a later press whose
	// response arrives sooner cannot jump above it in the stack.
	if (typeof windowTiledReserve === 'function') { windowTiledReserve(timestamp, app); }
	if (source == 'onchange') {
		waiter = 500;
	}
	var jpR = jpReport(app);
	var appt = JSON.stringify({ app: app, name: app, source: 'grabber', jpReport: jpR });
	setTimeout(function() {
		$.ajax({
			url: '/manager/centre_view',
			type: 'GET',
			data: { app: appt, timestamp: timestamp, source: source },
			success: function(response) {
				// One appointment window per app per desk: a press (or a
				// tab mirror of another tab's press, carrying that tab's
				// stamp) naming no window would miss the exact-id match
				// and append a second window beside the one already open.
				// Name the open one — this desk's copy if there is one —
				// looked up now, at success time, not at call time.
				var existing = $('.wind[app="' + app + '"]');
				var appt_target = null;
				if (existing.length) {
					var desk = (typeof jawnosWorkspaceActiveId === 'function') ? jawnosWorkspaceActiveId() : '';
					var on_desk = desk ? existing.filter(function () { return $(this).attr('workspace') === desk; }) : $();
					// This desk's copy is the target; with no desk known,
					// the first copy. A copy only on another desk is that
					// desk's one-per-workspace window: leave it, and let
					// this press open this desk's own below.
					appt_target = on_desk.length ? on_desk.first() : (desk ? null : existing.first());
				}
				centreViewWriter(response, appt_target);
				jpRestore(app,jpR);
				var done = Date.now();
				if (typeof jawnosLatencyReport === 'function') { jawnosLatencyReport({ kind: 'appointment_open', app: app, ms: done - latencyAt, at: latencyAt }); }
				console.log(app + ' ' + numeral(done - timestamp).value());
			},
			error: function(e) {
				if (typeof windowTiledRelease === 'function') {
					windowTiledRelease(timestamp);
					windowTiledSettleSoon();
				}
				console.log(e);
			}
		});
	},waiter);
}

var windows = [];

// ---------------------------------------------------------------- app back
// A launched single-app view (JawnAppActivity) asks this before leaving the
// app: the app's own view history answers first, so Back walks a Gallery photo
// to its album to the albums page instead of jumping straight to Home. An app
// with no handler falls through to the WebView's history and then the activity.
var jawnosBackHandlers = {};
function jawnosRegisterBack(app, handler) {
	if (app && typeof handler === 'function') { jawnosBackHandlers[app] = handler; }
}
function jawnosAppBack(app) {
	// A window given the whole glass leaves it on Back before any app walks
	// its own history: the first Back restores the window, the next one walks.
	if (typeof windowFullViewportBack == 'function') {
		try { if (windowFullViewportBack()) { return true; } } catch (e) {}
	}
	var handler = jawnosBackHandlers[app];
	if (typeof handler !== 'function') { return false; }
	try { return handler() === true; } catch (e) { return false; }
}
var top_level_now = 100;
var winLine = 0;
var fullXCount = 0;
var fullYCount = 0;


async function random_word(words) {
	var timestamp = Date.now();
	return await $.ajax({
		url: '/manager/random_word',
		type: 'GET',
		data: { 'times': words, 'timestamp': timestamp },
		success: function(response) {
			return response;

		}
	});
}

$(document).on('click', '.measures', function() {
	var a = $(this);
	var timestamp = Date.now();
	var parent = a.closest('.appointment');
	var app = parent.attr('app');
	var container = $('.appointment[app="' + app + '"]').find('.re_measures');
	if (container.is(':visible')) {
		container.hide();
		jawnosApptPanelsHidden(parent);
	}
	else {
		appActExclusive(app, 'measures');
		appSectionGrabber(app, 'measures', parent);
		appointmentMeasuresGrabber(a);
		container.show();
	}
	appActSync(app);
});

$(document).on('touchmove mouseout hover keydown keyup touchend mousedown mouseup mousewheel', '.app_measure', function() {
	var mdm = $(this);
	var appt = mdm.closest('.appointment');
	var app = appt.attr('app');
	var value = mdm.val();
	var unit = mdm.attr('unit');
	var measure = mdm.attr('measure');
	appt.find('.app_measure_display[measure="' + measure + '"]').text(value + unit);


});

$(document).on('change keyup', '.app_measure', function() {
	var mdm = $(this);
	var appt = mdm.closest('.appointment');
	var app = appt.attr('app');
	var value = mdm.val();

	if (mdm.attr('multiple')) {
		value = JSON.stringify(value);
	}
	else if (mdm.attr('type') == 'checkbox') {
		if (mdm.prop('checked') == true) {
			value = 'on';
		}
		else {
			value = 'off';
		}
	}



	var measure = mdm.attr('measure');
	appt.find('.app_measure_display[measure="' + measure + '"]').text(value);
	mdm.attr('changed', 'yes');
	$.ajax({
		url: 'manager/app_measures',
		type: 'POST',
		data: { app: app, value: value, measure: measure, just_one: true, setting_only: 'yes', timestamp: timestamp },
		success: function(response) {
		}
	});
});


var amsave;
$(document).on('click', '.app_measure_save', function() {
	var mdm = $(this);
	var appt = mdm.closest('.appointment');
	var app = appt.attr('app');
	var container = mdm.closest('.appointment');
	var ago = $('#ago').val() || container.find('.ago').val();
	var time_machine = $('#time_machine').val() || localStorage.getItem('time_machine');
	var timeshift = localStorage.getItem('timeshift') + localStorage.getItem('timeshift_scope');
	appt.find('.app_measure[changed="yes"]').each(function(i,v) {

		var val = $(v).val();
		var measure = $(v).attr('measure');

		$.ajax({
			url: 'manager/app_measures',
			type: 'POST',
			data: { app: app, value: val, measure: measure, just_one: true, timestamp: timestamp, timeshift: timeshift, time_machine: time_machine, ago: ago },
			success: function(response) {
				$(v).attr('changed',undefined);
				mdm.addClass('superactive');
				clearTimeout(amsave);
				amsave = setTimeout(function() {
					mdm.removeClass('superactive');
				},1000);
				appClearer(app);
			}
		});
	});
});

$(document).on('click','.app_measure_delete', function() {
	var b = $(this);
	var app = b.closest('.appointment_detail').attr('app');
	var uuid = b.attr('uuid');
	var app_uuid = b.closest('.appointment_detail').attr('uuid');
	var armed = b.attr('armed');


	if (armed == 'yes') {
		b.addClass('superactive');
		$.ajax({
			url: '/manager/app_measure_delete',
			type: 'POST',
			data: { app: app, app_uuid: app_uuid, uuid: uuid },
			success:function(response) {

			}
		});
	}
	else {
		b.attr('armed', 'yes');
		var bgcolor = b.css('background-color');
		b.css({'background-color': 'red' });
		setTimeout(function() {
			b.css({'background-color': bgcolor });
			b.attr('armed', 'no');			
		},2000);
	}
});

$(document).on('click','.edit_app',function() {

	var edit = $(this);
	var uuid = edit.attr('uuid');
	var app = edit.attr('app');
	var timestamp = edit.attr('timestamp');
	var appointment = edit.closest('.appointment');
	var ea = $('.appointment_edit_area[uuid="' + uuid + '"][app="' + app + '"]');
	if (ea.is(':visible')) {
		ea.hide();
	}
	else {
		$.ajax({
			url: '/manager/edit_app',
			type: 'GET',
			data: { app: app, uuid: uuid, timestamp: timestamp },
			success: function(response) {
				ea.html(response).show();
			}
		});

	}

});


/* A handheld's launcher asks the desk to deal an app: /manager?open=twirl. The
   app's own page is a window fragment - its JavaScript is an app chunk, like
   the start menu's - so a link straight at /manager/twirl renders a frame with
   nothing driving it (a canvas, and no game). Load the chunk first, then open
   the same window the start menu does, then drop the parameter so a reload does
   not deal a second one. Some apps answer with a window envelope (gallery's
   window, embedded's html) because their route carries more than the markup;
   both are unwrapped first. */
// A launcher shell is a whole-screen surface: the phone's home and the
// handheld's controller and games pages. An app it opens is the whole glass
// already, so the full-screen control has nothing to fill; the controller's
// tiles pass full=1, but a phone launcher may not, so the shell itself makes
// the open full.
function jawnosLauncherShell() {
	if (typeof windowPhoneChecker == 'function' && windowPhoneChecker()) { return true; }
	try {
		var back = new URLSearchParams(location.search).get('back') || '';
		if (/^\/manager\/(?:controller|games)(?:[\/?]|$)/.test(back)) { return true; }
	} catch (e) {}
	var path = location.pathname.replace(/\/+$/, '');
	return /^\/manager\/(?:controller|games)(?:\/|$)/.test(path);
}
$(function () {
	if (typeof jawnosLauncherShell == 'function' && jawnosLauncherShell() && document.body) {
		document.body.classList.add('jawnos_launcher_shell');
	}
});

$(function () {
	var open = '';
	var full = '';
	try { open = new URLSearchParams(location.search).get('open') || ''; } catch (e) { open = ''; }
	try { full = new URLSearchParams(location.search).get('full') || ''; } catch (e) { full = ''; }
	if (!open) { return; }
	var urls = {
		twirl: '/manager/twirl',
		pipedream: '/manager/pipedream',
		minesweeper: '/manager/minesweeper',
		music: '/manager/music',
		gallery: '/manager/gallery',
		configure: '/manager/configure',
		phone: '/manager/phone',
		embedded: '/manager/embedded',
		notifications: '/manager/notifications',
		cards: '/manager/cards',
		marker: '/manager/marker',
		chat: '/manager/chat'
	};
	var url = urls[open];
	if (!url) { return; }
	// The launcher shows one app. Every app it can deal is already named in
	// `urls`; derive the set from it so Notifications, Automation and any app
	// added later get the same rule without a second list to keep in step.
	var launcher_apps = {};
	Object.keys(urls).forEach(function (app) { launcher_apps[app] = 1; });
	function dealLauncherApp() {
		$.ajax({
			url: url,
			type: 'GET',
			data: { window_maker: 'yes', app: open, timestamp: Date.now() },
			success: function (response) {
				var html = response;
				if (response && typeof response === 'object') { html = response.html || response.window || ''; }
				var id = null;
				if (typeof windowMaker === 'function' && html) { id = windowMaker(html); }
				/* A launcher press is the whole screen: no desk, no taskbar, no
				   title bar. The Manager desk is reached from its own button. */
				if ((full || jawnosLauncherShell()) && id) {
					document.body.classList.add('full_app_mode');
					var el = document.getElementById(id);
					if (el) { el.classList.add('full_app_window'); }
					if (typeof windowSaver === 'function') { windowSaver(); }
				}
				// An app opened from a launcher remembers its own subview (the
				// Phone app's tab, for one). The chunk is loaded by now, so the
				// app's restore function is the one that knows the panel.
				if (open === 'phone' && typeof jawnPhonePaneRestore === 'function') { jawnPhonePaneRestore(); }
				// The saved windows may be restored a moment after this success
				// (a fresh page starts the retriever on its own tick). Sweep the
				// other launcher apps once more so an old Gallery cannot sit on
				// the Music just dealt.
				setTimeout(function () {
					$('.wind').filter(function () {
						var a = $(this).attr('app');
						return a && launcher_apps[a] && a !== open;
					}).each(function () {
						var ts = $(this).attr('timestamp');
						if (ts && typeof closeWindow === 'function') { closeWindow(ts); }
					});
				}, 500);
			},
			error: function () { }
		});
	}
	function openLauncherApp() {
		// A fresh page restores its saved windows after this handler may have
		// run, so drop the other launcher apps from the saved list first; the
		// DOM sweep below covers a retriever that already read it.
		try {
			var saved = JSON.parse(sessionStorage.getItem('window_storage') || '{}') || {};
			for (var a in launcher_apps) {
				if (a !== open) { delete saved[a]; }
			}
			sessionStorage.setItem('window_storage', JSON.stringify(saved));
		} catch (e) { }
		var existing = $('.wind').filter(function () {
			var a = $(this).attr('app');
			return a && launcher_apps[a] && a !== open;
		});
		if (existing.length && typeof closeWindow === 'function') {
			var pending = existing.length;
			var go = function () { if (--pending <= 0) { dealLauncherApp(); } };
			existing.each(function () {
				var ts = $(this).attr('timestamp');
				if (ts) { closeWindow(ts, go); }
				else { go(); }
			});
			return;
		}
		dealLauncherApp();
	}
	// An app's scripts are a lazy chunk now. Wait for it before the frame is
	// drawn, or the window renders with no handlers (the Phone app's tabs were
	// dead when the launcher dealt it this way).
	if (typeof jawnosLoadApp === 'function') { jawnosLoadApp(open, openLauncherApp); }
	else { openLauncherApp(); }
	try {
		var u = new URL(location.href);
		u.searchParams.delete('open');
		u.searchParams.delete('full');
		history.replaceState(null, '', u.pathname + (u.searchParams.toString() ? '?' + u.searchParams.toString() : ''));
	} catch (e) { }
});

/* A notice's own address: /manager?app=<name>&timestamp=<ms>. The phone's
   notification and Configure's appointment-list window icon both ask the desk
   for one app this way. Open the same appointment window a press on the app
   would, then drop the parameters so a reload does not deal it again. */
$(function () {
	var app = '';
	var timestamp = '';
	var conversation = '';
	try {
		var params = new URLSearchParams(location.search);
		app = params.get('app') || '';
		timestamp = params.get('timestamp') || '';
		conversation = params.get('conversation') || '';
	} catch (e) { return; }
	if (!app) { return; }
	timestamp = parseInt(timestamp, 10) || '';
	// A notice about one coding conversation names it, so the desk opens that
	// thread rather than the app's front door: keep the name for the IDE chunk
	// (which loads lazily) and drop it from the address with app and timestamp.
	conversation = String(conversation || '').replace(/[^A-Za-z0-9_.-]/g, '');
	try {
		var u = new URL(location.href);
		u.searchParams.delete('app');
		u.searchParams.delete('timestamp');
		u.searchParams.delete('conversation');
		history.replaceState(null, '', u.pathname + (u.searchParams.toString() ? '?' + u.searchParams.toString() : ''));
	} catch (e) { }
	// A notice about one conversation opens the app's own window (the IDE app,
	// not the appointment wrapper a plain notice deals), then the conversation.
	if (conversation && typeof appWindowOpener === 'function') {
		appWindowOpener(app, timestamp || jawnosWindowTimestamp(), { visible: 'yes' });
	}
	else if (typeof appointmentGrabber === 'function') { appointmentGrabber(app, timestamp, 'notification'); }
	if (conversation) {
		var convTries = 0;
		var convTimer = setInterval(function () {
			convTries += 1;
			var isMsg = /^msg-/.test(conversation);
			var fn = isMsg ? (typeof ideClaimMessageNotice === 'function' ? ideClaimMessageNotice : null)
				: (typeof ideAgentOpenConversation === 'function' ? ideAgentOpenConversation : null);
			if (fn) {
				clearInterval(convTimer);
				fn(conversation);
			}
			else if (convTries > 120) { clearInterval(convTimer); }
		}, 100);
	}
});

/* The handheld's Home button is KEY_HOME (the input daemon sends it). One press
   goes back one launcher page, never straight to the top: RetroArch returns to
   Configuration, Configuration returns to the launcher, and the Games shelf
   returns to the Controller launcher. An app opened from a launcher carries
   ?back=<page> (Cards and Twirl from Games, Wi-Fi and the rest from
   Configuration), so it too returns to the page that opened it. Anywhere else
   still comes home to the controller's launcher - the kiosk has no other way
   out of an app that failed to draw. */
function jawnosHomeBack() {
	var back = '';
	try { back = new URLSearchParams(location.search).get('back') || ''; } catch (e) { back = ''; }
	// the query is only a path inside the house, never another origin
	if (!/^\/manager\/[^?]*$/.test(back)) { back = ''; }
	var path = location.pathname.replace(/\/+$/, '') || '/';
	if (!back) {
		var launcher = {
			'/manager/controller/config': '/manager/controller',
			'/manager/controller/time': '/manager/controller/config',
			'/manager/controller/retroarch': '/manager/controller/config',
			'/manager/games/mapping': '/manager/games'
		};
		back = launcher[path] || '';
	}
	if (!back || back === path + location.search) { back = '/manager/controller'; }
	// A launcher app is a whole-screen window. Leaving it open made the next
	// launcher press restore the old app over the new one, so close the window
	// before the page goes. closeWindow() drops it from the saved window list
	// first; wait for the server so that list is what the next page reads.
	var full = $('.wind.full_app_window');
	if (full.length && typeof closeWindow === 'function') {
		var pending = full.length;
		var leave = function () { if (--pending <= 0) { location.href = back; } };
		full.each(function () {
			var timestamp = $(this).attr('timestamp');
			if (timestamp) { closeWindow(timestamp, leave); }
			else { leave(); }
		});
		return;
	}
	location.href = back;
}
$(document).on('keydown', function (e) {
	if (e.key !== 'Home') { return; }
	e.preventDefault();
	jawnosHomeBack();
});

// manager/13_remote_access.js - the appointment Connect group's Remote access
// control. It mints an 8-character code, reads it out, lists the sessions the
// customer has left waiting at the switch, and on Confirm joins the room and
// opens the existing Remote screen viewer on the returned room socket. Nothing
// is shared until Confirm: the code only names a room the customer may redeem.

function remoteAccessT(text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; }

function remoteAccessControl(el) {
	var found = $(el).closest('.remote_access_control');
	return found.length ? found.first() : $();
}

function remoteAccessStatus(control, text) {
	var el = control.find('.remote_access_status').first();
	if (el.length) { el.text(text || ''); }
}

function remoteAccessRefresh(control) {
	if (!control || !control.length) { return; }
	$.ajax({
		url: '/manager/remote_access/pending',
		type: 'GET',
		dataType: 'json',
		data: { timestamp: Date.now() },
		success: function (r) {
			var list = control.find('.remote_access_list').first();
			if (!list.length) { return; }
			list.empty();
			var rows = (r && r.requests) || [];
			if (!rows.length) {
				list.append($('<div class="remote_access_empty"></div>').text(remoteAccessT('No one is waiting yet.')));
				return;
			}
			rows.forEach(function (req) {
				var item = $('<div class="remote_access_item"></div>');
				item.append($('<span class="remote_access_item_label"></span>')
					.text(req.label || req.app || req.room || req.code || ''));
				var redeemed = !!req.redeemed;
				var b = $('<button type="button" class="remote_access_confirm"></button>')
					.attr('code', req.code || '')
					.attr('hint', remoteAccessT('Confirm'))
					.text(remoteAccessT('Confirm'))
					// A code the customer has not redeemed yet has nothing to join:
					// keep Confirm disabled until the switch lists it as redeemed.
					.prop('disabled', !redeemed);
				if (!redeemed) { b.attr('title', remoteAccessT('That code has not been redeemed yet.')); }
				item.append(b);
				list.append(item);
			});
		},
		error: function () { remoteAccessStatus(control, remoteAccessT('Could not read the waiting list.')); }
	});
}

// Poll the waiting list while the panel is open. One timer per panel; closing
// the panel clears it, so a hidden appointment costs nothing.
function remoteAccessWatch(control) {
	if (!control || !control.length) { return; }
	if (control.data('ra_timer')) { return; }
	var timer = setInterval(function () {
		var panel = control.find('.remote_access_panel').first();
		if (!panel.length || panel.prop('hidden')) {
			clearInterval(timer);
			control.removeData('ra_timer');
			return;
		}
		remoteAccessRefresh(control);
	}, 6000);
	control.data('ra_timer', timer);
}

function remoteAccessStopWatch(control) {
	var timer = control.data('ra_timer');
	if (timer) { clearInterval(timer); control.removeData('ra_timer'); }
}

// The page the operator's Confirm opens: the ordinary Remote screen, pointed at
// the room this House already joined. windowMaker draws it as a manager window.
function remoteAccessOpenViewer(control, r) {
	$.ajax({
		url: '/manager/remote',
		type: 'GET',
		data: {
			ws: r.viewer_ws,
			grant: r.grant || '',
			revoke_id: r.revoke_id || '',
			// The appointment whose Connect group opened this viewer owns the
			// running desktop session; the page records it as type=desktop.
			appt_app: r.app || control.attr('app') || '',
			window_maker: 'yes',
			app: 'remote',
			timestamp: Date.now()
		},
		success: function (response) {
			if (typeof windowMaker === 'function') { windowMaker(response); }
			else if (response && response.length) { $('#browser').append(response); }
		},
		error: function () { remoteAccessStatus(control, remoteAccessT('The House did not answer.')); }
	});
}

function remoteAccessCopy(control) {
	var input = control.find('.remote_access_code').first();
	if (!input.length || !input.val()) { remoteAccessStatus(control, remoteAccessT('There is no code to copy yet.')); return; }
	try {
		input[0].select();
		if (document.execCommand('copy')) { remoteAccessStatus(control, remoteAccessT('Copied.')); return; }
	} catch (e) {}
	if (navigator.clipboard && navigator.clipboard.writeText) {
		navigator.clipboard.writeText(input.val())
			.then(function () { remoteAccessStatus(control, remoteAccessT('Copied.')); })
			.catch(function () { remoteAccessStatus(control, remoteAccessT('Copy failed.')); });
	}
}

function remoteAccessSpeak(control) {
	var input = control.find('.remote_access_code').first();
	var code = input.length ? (input.val() || '').replace(/\s+/g, '') : '';
	if (!code) { remoteAccessStatus(control, remoteAccessT('There is no code to read yet.')); return; }
	if (typeof window.speechSynthesis === 'undefined' || typeof window.SpeechSynthesisUtterance === 'undefined') {
		remoteAccessStatus(control, remoteAccessT('This browser cannot read text aloud.'));
		return;
	}
	var spelled = code.split('').join(', ');
	try {
		window.speechSynthesis.cancel();
		window.speechSynthesis.speak(new window.SpeechSynthesisUtterance(spelled));
		remoteAccessStatus(control, remoteAccessT('Reading the code aloud.'));
	} catch (e) {
		remoteAccessStatus(control, remoteAccessT('This browser cannot read text aloud.'));
	}
}

$(document).on('click', '.remote_access_launcher', function () {
	var control = remoteAccessControl(this);
	var panel = control.find('.remote_access_panel').first();
	if (!panel.length) { return; }
	if (!panel.prop('hidden')) {
		panel.prop('hidden', true);
		remoteAccessStopWatch(control);
		return;
	}
	panel.prop('hidden', false);
	remoteAccessRefresh(control);
	remoteAccessWatch(control);
});

$(document).on('click', '.remote_access_generate', function () {
	var control = remoteAccessControl(this);
	var app = control.attr('app') || '';
	remoteAccessStatus(control, remoteAccessT('Making a code…'));
	$.post('/manager/remote_access/generate', { app: app, label: app, timestamp: Date.now() })
		.done(function (r) {
			if (!r || !r.ok || !r.code) {
				remoteAccessStatus(control, (r && r.error) || remoteAccessT('The House could not make a code.'));
				return;
			}
			control.find('.remote_access_code').first().val(r.code);
			control.attr('data-code', r.code);
			remoteAccessStatus(control, remoteAccessT('Code made. Give it to the customer at https://thejunderground.com.'));
			remoteAccessRefresh(control);
			remoteAccessWatch(control);
		})
		.fail(function () { remoteAccessStatus(control, remoteAccessT('The House did not answer.')); });
});

$(document).on('click', '.remote_access_copy', function () {
	remoteAccessCopy(remoteAccessControl(this));
});

$(document).on('click', '.remote_access_speak', function () {
	remoteAccessSpeak(remoteAccessControl(this));
});

$(document).on('click', '.remote_access_confirm', function () {
	var button = $(this);
	var control = remoteAccessControl(this);
	var code = button.attr('code') || control.attr('data-code') || '';
	if (!code) { remoteAccessStatus(control, remoteAccessT('There is no code to confirm yet.')); return; }
	button.prop('disabled', true);
	remoteAccessStatus(control, remoteAccessT('Confirming…'));
	$.post('/manager/remote_access/confirm', { code: code, timestamp: Date.now() })
		.done(function (r) {
			if (!r || !r.ok || !r.viewer_ws) {
				button.prop('disabled', false);
				remoteAccessStatus(control, (r && r.error) || remoteAccessT('The House could not join the room.'));
				return;
			}
			remoteAccessStatus(control, '');
			remoteAccessOpenViewer(control, r);
			remoteAccessRefresh(control);
		})
		.fail(function () {
			button.prop('disabled', false);
			remoteAccessStatus(control, remoteAccessT('The House did not answer.'));
		});
});

// The customer started it: they read an eight-character code from the customer
// site and the operator types it here. The House signs the redeem with its own
// crest; the switch answers the room's viewer socket and grant, and the ordinary
// Remote screen opens on it. No House address is typed or given.
$(document).on('click', '.remote_access_help_connect', function () {
	var button = $(this);
	var control = remoteAccessControl(this);
	var input = control.find('.remote_access_help_code').first();
	var code = (input.val() || '').replace(/\s+/g, '').toUpperCase();
	if (!/^[A-Z0-9]{8}$/.test(code)) {
		remoteAccessStatus(control, remoteAccessT('Type the eight-character code the customer read to you.'));
		return;
	}
	button.prop('disabled', true);
	remoteAccessStatus(control, remoteAccessT('Connecting…'));
	$.post('/manager/remote/help', {
		code: code,
		appt_app: control.attr('app') || '',
		timestamp: Date.now()
	})
		.done(function (r) {
			button.prop('disabled', false);
			if (!r || !r.ok || !r.viewer_ws) {
				remoteAccessStatus(control, (r && r.error) || remoteAccessT('The House could not connect to that code.'));
				return;
			}
			input.val('');
			remoteAccessStatus(control, r.name
				? (remoteAccessT('Connecting to') + ' ' + r.name + '…')
				: remoteAccessT('Connecting…'));
			remoteAccessOpenViewer(control, r);
		})
		.fail(function () {
			button.prop('disabled', false);
			remoteAccessStatus(control, remoteAccessT('The House did not answer.'));
		});
});

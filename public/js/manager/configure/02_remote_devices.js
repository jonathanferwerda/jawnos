$(document).on('click', '#tunnel_lister', function() {
	var b = $(this);
	var timestamp = Date.now();
	var c = $('#tunnel_list');
	b.text('* ' + jawnosConfigureLabel(b));
	c.show();
	tunnelLister('open');
	b.attr('status', 'active');
});

function tunnelLister(b) {
	//if (b == 'open' || $('#tunnel_list').is(':visible')) {
		$.ajax({
			url: '/manager/configure/tunnel/list',
			type: 'GET',
			data: { timestamp: timestamp },
			success: function(response) {
				$('#tunnel_list').html(response.html);

			}
		});
	//}
}

$(document).on('change', '.pseudonym_setting', function() {
	var b = $(this);
	var timestamp = Date.now();
	var setting = b.attr('setting');
	var value = b.val();
	var name = b.closest('[pseudonym_name]').attr('pseudonym_name');
	var p = 
	$.ajax({
		url: '/manager/configure/pseudonym_setter',
		type: 'POST',
		data: { setting: setting, value: value, name: name, timestamp: timestamp },
		success: function(response) {
			$('#pseudonym_list').html(response);
			if (setting == 'status') {
				var p = $('.pseudonym.keyboard[toggle="' + name + '"]');
				jawnosDockIconSet(name, value);
				if (value == 'on') {
					p.show();
				}
				else if (value == 'button') {

				}
				else if (value == 'off') {
					p.hide();
				}
			}
		}
	});
});

$(document).on('click', '.pseudonym_icon_set', function() {
	var set = $(this);
	var name = set.attr('name');
	if ($('#whiteboard').is(':visible')) {
		$('#alert').html('');
		// The pseudonym is a name the person typed, not markup: the sentence is
		// text and the name rides an attribute, so it cannot become script.
		var message = $('<span></span>').text('Are you sure you want to change the pseudonym: ' + name + '\'s icon?');
		var submit = $('<button id="pseudonym_icon_change_submit"></button>').attr('pseudonym_name', name).text('Submit');
		$('#alert_message').empty().append(message, $('<br><br>'), submit);
		jawnosAlert();
	}
});

$(document).on('click', '#pseudonym_icon_change_submit',function() {
	var submit = $(this);
	var timestamp = Date.now();
	if ($('#whiteboard').is(':visible')) {
		var canvas = document.getElementById('whiteboard');
		// the marker zooms now, so take the drawing itself, not the zoomed view
		var img;
		if (typeof markerFlatten == 'function' && typeof markerLayers != 'undefined' && markerLayers.length > 0) {
			img = markerFlatten().toDataURL('image/png');
		}
		else {
			img = canvas.toDataURL('image/png');
		}
		var name = submit.attr('pseudonym_name');
		var prev_img = $('.pseudonym_icon_set[name="' + name + '"]').attr('src');
		$.ajax({
			url: '/manager/configure/pseudonym_icon_changer',
			type: 'POST',
			data: { timestamp: timestamp, image: img, name: name },
			success: function(response) {
				$('#pseudonym_list').html(response.list);
				$('[name="' + name + '"][src="' + prev_img + '"]').attr('src',img);
				jawnosAlertClose();
			}
		});
	}
});

$(document).on('click', '.pseudonym_defaulter', function() {
	var name = $(this).attr('name');
	var prev_img = $('.pseudonym_icon_set[name="' + name + '"]').attr('src');
	$.ajax({
		url: '/manager/configure/pseudonym_defaulter',
		type: 'GET',
		data: { name: name },
		success: function(response) {
			$('#pseudonym_list').html(response);
			var now_img = $('.pseudonym_icon_set[name="' + name + '"]').attr('src');
			$('[name="' + name + '"][src="' + prev_img + '"]').attr('src',now_img);
		}
	});
});

$(document).on('click', '#store_setting_lister', function() {
	var timestamp = Date.now();
	var b = $(this);
	var c = $('#store_list');
	b.text('* ' + jawnosConfigureLabel(b));
	$.ajax({
		url: '/manager/configure/store_list',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			c.html(response);
			b.text(jawnosConfigureLabel(b));
			if (jawnosConfigureShow('store_setting_lister', c)) {
				b.attr('status', 'active');
			}
		}
	});
});


$(document).on('change', '.device_purpose', function() {
	var purpose = $(this);
	var new_purpose = purpose.val();
	var timestamp = Date.now();
	var device = purpose.closest('.device');
	var ip = purpose.closest('.remote_machine').attr('ip');
	var mac = purpose.closest('.remote_machine').attr('mac');
	var uuid = device.attr('uuid');
	var network_interface = purpose.closest('.network_interface');
	$.ajax({
		url: '/manager/configure/device_purpose',
		type: 'POST',
		data: {
			timestamp: timestamp,
			uuid: uuid,
			ip: ip,
			mac: mac,
			purpose: new_purpose
		},
		success: function(response) {

		}
	});

});

$(document).on('click', '.ping', function() {
	var ping = $(this);
	var ipC = ping.prev();
	var host = ipC.val();
	var timestamp = Date.now();
	ping.text('pinging');
	$.ajax({
		url: '/manager/configure/ping',
		type: 'GET',
		data: {
			host: host,
			timestamp: timestamp
		},
		success: function(response) {
			$('#ping_results').html(response);
			ping.text('ping');
		}
	}).fail(function(e) {
		ping.text('ping');
		$('#ping_results').text('ping failed (' + e.status + ')');
	});
});

$(document).on('click', '.neighbour_disconnect', function() {
	var rd = $(this);
	var ip = rd.attr('ip');
	var signatorial = rd.attr('signatorial');
	var timestamp = Date.now();

	function reset_button() {
		rd.attr('armed', 'no');
		rd.text('RD');
		rd.css('background-color', '');
	}
	function failed() {
		reset_button();
		rd.text('Failed');
		rd.css('background-color', '#c33');
		setTimeout(function() { rd.text('RD'); rd.css('background-color', ''); }, 3000);
	}

	if (!signatorial) { failed(); return; }

	if (rd.attr('armed') == 'yes') {
		rd.attr('armed', 'pending');
		$.ajax({
			url: '/manager/configure/remote_device_disconnect',
			type: 'POST',
			data: { ip: ip, timestamp: timestamp, signatorial: signatorial },
			success: function(response) {
				// The action answers the word ok. A 200 that is not ok is the
				// app gate's page, not a disconnect.
				if (typeof response !== 'string' || response.replace(/\s+/g, '') !== 'ok') {
					failed();
					return;
				}
				$('.remote_machine').filter(function() {
					return $(this).attr('signatorial') === signatorial;
				}).remove();
				rd.closest('.neighbour').remove();
			},
			error: failed
		});
	}
	else if (rd.attr('armed') != 'pending') {
		rd.attr('armed', 'yes');
		rd.text('RD?');
		rd.css({ 'background-color': 'red' });
		setTimeout(function() {
			if (rd.attr('armed') == 'yes') { reset_button(); }
		}, 10000);
	}
});

$(document).on('click', '.neighbour_tunnel', function() {
	var nt = $(this);
	var ssh_port = nt.attr('ssh_port');
	var ip = nt.attr('ip');
	var signatorial = nt.attr('signatorial');
	var uuid = nt.attr('uuid');
	var status = nt.attr('status');
	var nic = nt.attr('nic');
	$.ajax({
		url: '/manager/configure/remote_machine/tunnel/toggle',
		type: 'POST',
		data: { 
			ssh_port: ssh_port,
			ip: ip,
			signatorial: signatorial,
			uuid: uuid,
			status: status,
			nic: nic
		},
		success: function(response) {
			nt.attr('status', response.tunnel);

		}
	});


});

$(document).on('click', '.neighbour_refresh', function() {
	var bti = $(this).attr('bti');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/remote_refresh',
		type: 'GET',
		data: { 'bti': bti, 'timestamp': timestamp },
		success: function(response) {

		}
	});
});

$(document).on('click', '.teletype_backup', function() {
	var ip = $(this).attr('ip');
	var mac = $(this).attr('mac');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/embedded/teletype_backup',
		type: 'GET',
		data: { ip: ip, mac: mac, timestamp: timestamp },
		success: function(response) {

		}
	});
});

$(document).on('click', '.remote_rsync', function() {
	var r = $(this);
	var ip = r.attr('ip');
	var ssh_port = r.attr('ssh_port');
	var remote_device = r.attr('device');
	var hostname = r.attr('hostname');
	var direction = r.attr('direction');
	var uuid = r.attr('uuid');
	var signatorial = r.attr('signatorial');
	var home = r.attr('home');
	$.ajax({
		url: '/manager/configure/remote_rsync',
		type: 'POST',
		data: { 
			timestamp: timestamp, 
			ip: ip, 
			direction: direction, 
			ssh_port: ssh_port, 
			home: home,
			signatorial: signatorial,
			uuid: uuid
		 },
		success: function(response) {
			r.closest('.network_interface').prepend('<br>Me: ' + response);
		}
	});
});

// The person's own sync kick, beside the mesh switch. The scheduled kick only
// acts on a stall it can name, so this press runs the same subs::sync_kick the
// CLI does and shows the reason it found before clearing it. The ordinary pass
// runs on the next utility tick, so the panel says what was holding it rather
// than pretending a pull has already finished.
$(document).on('click', '#sync_kick_button', function() {
	var button = $(this);
	var status = $('#sync_kick_status');
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	if (button.attr('disabled') == 'disabled') { return; }
	button.attr('disabled', 'disabled');
	status.text(t('kicking…'));
	$.ajax({
		url: '/manager/configure/sync_kick',
		type: 'POST',
		dataType: 'json',
		data: { timestamp: Date.now() },
		success: function(r) {
			button.removeAttr('disabled');
			var why = (r && r.stalled) ? r.stalled : t('no stall found');
			var did = (r && r.note) ? r.note : t('nothing was holding it');
			status.text(why + ' — ' + did);
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(t('could not kick the sync'));
		}
	});
});

$(document).on('click', '.remote_upgrade_clear', function() {
	settingSetter({ 'app': '__president', 'setting': 'remote_upgrade', 'value': 'inactive' });
});

$(document).on('click', '.remote_upgrade', function() {
	var r = $(this);
	var ip = r.attr('ip');
	var ssh_port = r.attr('ssh_port');
	var remote_device = r.attr('device');
	var hostname = r.attr('hostname');
	var device = r.closest('.device');
	var database = r.attr('database');
	var signatorial = r.attr('signatorial');
	var uuid = r.attr('uuid');
	var gimme = $('.gimme_input[name="gimme"][signatorial="' + signatorial + '"][uuid="' + uuid + '"]').val();
	$.ajax({
		url: '/manager/configure/remote_upgrade',
		type: 'POST',
		data: { 
			timestamp: timestamp, 
			ip: ip, 
			ssh_port: ssh_port, 
			device: remote_device, 
			hostname: hostname,
			database: database,
			signatorial: signatorial,
			uuid: uuid,
			gimme: gimme
		},
		success: function(response) {
			$('.gimme_input[name="gimme"][signatorial="' + signatorial + '"][uuid="' + uuid + '"]').val('');
			r.closest('.network_interface').append('<br>Me: ' + response);
		}
	});
});

// Dev's migration action: ask a linked device to pull the whole house from
// this machine. The server sends the signed pull-now lever; this only starts
// it and follows the donor's own progress.
$(document).on('click', '.remote_migrate', function() {
	var b = $(this);
	var actions = b.closest('.device_actions');
	var sig = b.attr('signatorial');
	b.prop('disabled', true).text('Migrating…');
	$('.migration_status').remove();
	$.post('/manager/configure/migrate', { signatorial: sig, timestamp: Date.now() }, function(res) {
		if (!res || !res.ok) {
			b.prop('disabled', false).text('Migrate');
			actions.append($('<span class="migration_status"></span>').text(' ' + ((res && res.error) || 'failed')));
			return;
		}
		var span = $('<span class="migration_status"></span>').text(' migrating…');
		actions.append(span);
		var poll = function() {
			$.get('/manager/configure/migrate/status', { uuid: res.migration }, function(s) {
				if (!s || !s.ok) { span.text(' migration lost'); b.prop('disabled', false).text('Migrate'); return; }
				var snap = s.snapshot || {};
				var size = snap.size ? ' ' + Math.round(snap.size / 1048576) + 'MB' : '';
				span.text(' ' + (s.migration.state || '') + ' ' + (snap.state || '') + size);
				if (snap.state === 'done' || snap.state === 'failed' || s.migration.state === 'done') {
					b.prop('disabled', false).text('Migrate');
					return;
				}
				setTimeout(poll, 2000);
			}, 'json');
		};
		setTimeout(poll, 2000);
	}, 'json').fail(function() {
		b.prop('disabled', false).text('Migrate');
		actions.append($('<span class="migration_status"> failed</span>'));
	});
});

$(document).on('change', '.remote_machine_input', function() {
	var input = $(this);
	var timestamp = Date.now();
	var signatorial = input.attr('signatorial');
	var uuid = input.attr('uuid');
	var ip = input.attr('ip');
	var value = input.val();
	var name = input.attr('name');

	$.ajax({
		url: '/manager/configure/remote_machine_input',
		type: 'POST',
		data: { 
			timestamp: timestamp,
			signatorial: signatorial,
			ip: ip,
			value: value,
			uuid: uuid,
			name: name
		},
		success: function(response) {
			input.css({ 'background-color': 'lightgreen' });
			setTimeout(function() {
				input.css({ 'background-color': '' });
			},2000);
		}
	});
});

// A citizen sets what a peer house may do here. The select and the days box are
// one lease: changing either sends both, and days blanks to no expiry.
$(document).on('change', '.remote_machine_grant_scope, .remote_machine_grant_days', function() {
	var field = $(this);
	var row = field.closest('.remote_machine');
	var box = field.closest('.device_grant');
	var scope = row.find('.remote_machine_grant_scope').val();
	var days = row.find('.remote_machine_grant_days').val();
	var uuid = row.find('.remote_machine_grant_scope').attr('uuid') || field.attr('uuid');
	var signatorial = row.find('.remote_machine_grant_scope').attr('signatorial') || field.attr('signatorial');
	$.ajax({
		url: '/manager/configure/remote_machine_grant',
		type: 'POST',
		data: { uuid: uuid, signatorial: signatorial, scope: scope, days: days, timestamp: Date.now() },
		success: function(response) {
			if (response && response.ok) {
				box.attr('grant-scope', response.scope || scope);
				box.attr('grant-expires', response.expires || '');
				box.css({ 'background-color': 'lightgreen' });
				setTimeout(function() { box.css({ 'background-color': '' }); }, 2000);
			} else if (window.console && response && response.error) {
				console.warn('grant: ' + response.error);
			}
		},
		error: function() {
			if (window.console) { console.warn('grant: the house did not answer'); }
		}
	});
});

$(document).on('click', '.remote_device_locker', function() {
	var locker = $(this);
	var timestamp = Date.now();
	var uuid = locker.attr('uuid');
	var ip = locker.attr('ip');
	var status = locker.attr('status');
	var nic = locker.attr('nic');
	$.ajax({
		url: '/manager/configure/remote_device_locker',
		type: 'POST',
		data: { uuid: uuid, ip: ip, status: status, nic: nic, timestamp: timestamp },
		success: function(response) {
			locker.attr('status', response.locked);
			if (response.locked == 'yes') {
				locker.attr('src', '/images/jbuttons/padlock lock.png');
				locker.css({ 'background-color': 'red' });
			}
			else {
				locker.attr('src', '/images/jbuttons/padlock unlock.png');
				locker.css({ 'background-color': 'lightgreen' });
			}
		}
	});
});

$(document).on('click', '.neighbour_filepicker', function() {
	var chosen = $(this);
	var filename = chosen.attr('filename');
	var manager = chosen.closest('.remote_restore_list').attr('manager');
	var tunnel = chosen.closest('.remote_machine').attr('tunnel');
	var timestamp = chosen.closest('.device').attr('timestamp');
	var ip = chosen.closest('.remote_machine').attr('ip');
	var port = chosen.closest('.remote_machine').attr('port');
	var signatorial = chosen.closest('.remote_machine').attr('signatorial');
	var nic = chosen.closest('.network_interface').attr('nic');
	var uuid = chosen.closest('.device').attr('uuid');
	var websockets = [];
	$.each(ws, function(i,v) { websockets.push(i) });
	var json_websockets = JSON.stringify(websockets);
	chosen.closest('.device').find('.device_president').val(filename).trigger('change');
	$.ajax({
		url: '/manager/configure/remote_device_connect',
		type: 'GET',
		data: { 
			manager: manager,
			filename: filename,
			timestamp: timestamp,
			signatorial: signatorial,
			port: port,
			ip: ip,
			websockets: 
			json_websockets,
			nic: nic,
			uuid: uuid,
			tunnel: tunnel
		},
		success: function(update) {

			chosen.text(update['status']);
			if (update['body']['authentication'] == 'approved') {
				chosen.closest('.remote_machine').find('.remote_machine_buttons').html(update['button'])
				var sw = chosen.closest('.device').find('.machine_name');
				chosen.closest('.remote_machine').find('.device_purpose').val(update['body']['device']);
//				sw.val(update['body']['me'][update['body'][device]]['my_name']).trigger('change');
				if (update['colour']) {
					sw.css({'background-color': update['colour'] });
				}
				setTimeout(function() {
					sw.css({'background-color': '' });
				},500);
			}
		},
		error: function(e) { console.log(e); }
	});
});


// ---- printers --------------------------------------------------------------
// The Dev panel lists this machine's CUPS queues. Finding printers is explicit:
// the button runs ippfind and adds the missing queues, so a printer that is off
// never slows the rest of the panel. The Store reads the same default. A printer
// the house already sees on a network is offered too; choosing it adds its queue
// first, so the person never has to know the address or press Find printers.
$(document).on('change', '.default_printer_select', function() {
	var select = $(this);
	var printer = select.val() || '';
	var network = printer.indexOf('net:') === 0;
	var data = { timestamp: Date.now() };
	if (network) {
		data.printer_ip = printer.slice(4);
		data.printer_name = select.find('option:selected').attr('data-name') || '';
	}
	else { data.printer = printer; }
	$.ajax({
		url: '/manager/configure/printer_default',
		type: 'POST',
		data: data,
		dataType: 'json',
		success: function(response) {
			var ok = !!(response && response.ok);
			$('#printer_status').text(ok ? 'Saved.' : ((response && response.error) || 'Could not save.'));
			// Adding a queue changes the list: redraw it so the queue appears and
			// the select lands on the saved default.
			if (ok && network) { printerQueuesLoad($('#device_list')); }
		},
		error: function() { $('#printer_status').text('Could not save.'); }
	});
});

$(document).on('click', '.printer_sync', function() {
	var button = $(this);
	if (button.prop('disabled')) { return; }
	button.prop('disabled', true);
	$('#printer_status').text('Looking for printers…');
	$.ajax({
		url: '/manager/configure/printer_sync',
		type: 'POST',
		data: { timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok) {
				$('#printer_status').text((response && response.error) || 'Could not look for printers.');
				return;
			}
			var added = (response.added || []).length;
			var errors = (response.errors || []).length;
			var message = added ? ('Added ' + added + ' printer' + (added === 1 ? '' : 's') + '.') : 'No new printers found.';
			if (errors) { message += ' ' + errors + ' could not be added.'; }
			$('#printer_status').text(message);
			if (added) { setTimeout(function() { deviceLister(); }, 1200); }
		},
		error: function() { $('#printer_status').text('Could not look for printers.'); },
		complete: function() { button.prop('disabled', false); }
	});
});

// The mesh had no way to introduce a machine it had never met. The machine that
// wants in asks for a six-digit code, and the house reads that code back to
// accept it. The code lives ten minutes; the server enforces that window.
$(document).on('click', '.join_house_request', function() {
	var button = $(this);
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var address = $.trim($('#join_house_address').val() || '');
	var status = $('#join_house_request_status');
	if (!address) { status.text(t('Enter the house address first.')); return; }
	button.prop('disabled', true);
	status.text(t('Asking the house…'));
	$.ajax({
		url: '/manager/configure/join_request',
		type: 'POST',
		data: { address: address, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok) {
				status.text((response && response.error) || t('The request was refused.'));
				return;
			}
			var message = t('Code') + ': ' + response.code + ' — ' + t('it lasts ten minutes.');
			if (response.delivered === 0) {
				message += ' ' + t('The house did not answer; a code can only be accepted where it was recorded.');
			}
			status.text(message);
			$('#join_house_code').val(response.code);
		},
		error: function() { status.text(t('The house did not answer.')); },
		complete: function() { button.prop('disabled', false); }
	});
});

$(document).on('click', '.join_house_accept', function() {
	var button = $(this);
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var code = $.trim($('#join_house_code').val() || '');
	var name = $.trim($('#join_house_name').val() || '');
	var status = $('#join_house_accept_status');
	if (!/^\d{6}$/.test(code)) { status.text(t('Enter the six-digit code.')); return; }
	button.prop('disabled', true);
	status.text(t('Accepting…'));
	$.ajax({
		url: '/manager/configure/join_accept',
		type: 'POST',
		data: { code: code, name: name, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok) {
				status.text((response && response.error) || t('That code was refused.'));
				return;
			}
			status.text(t('Joined') + (response.name ? ': ' + response.name : '') + '.');
			$('#join_house_code').val('');
			$('#join_house_name').val('');
			setTimeout(function() { deviceLister(); }, 1200);
		},
		error: function() { status.text(t('The house did not accept the code.')); },
		complete: function() { button.prop('disabled', false); }
	});
});

// Lost/stolen device shun (jawnql slice 12). Report lost/stolen needs the
// fingerprint (security_action_open -> need_biometric, replayed globally);
// Clear and Revoke ask for the same proof. A successful write re-fetches the
// Dev listing so the row's state pill and buttons update.
function deviceShunStatus(message) {
	var s = $('#device_shun_status');
	if (s.length) { s.text(message || ''); }
}
$(document).on('click', '.device_shun_report', function() {
	var b = $(this);
	var row = b.closest('.paired_device_shun');
	var uuid = b.attr('uuid') || row.attr('uuid');
	var state = b.attr('state') || 'lost';
	var note = $.trim(row.find('.device_shun_note').val() || '');
	var days = row.find('.device_shun_days').val() || '';
	b.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/device_shun',
		type: 'POST',
		data: { uuid: uuid, state: state, note: note, expires_days: days, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.need_biometric) { b.prop('disabled', false); return; }
			b.prop('disabled', false);
			if (!response || !response.ok) {
				deviceShunStatus((response && response.error) || 'Could not report that device.');
				return;
			}
			deviceShunStatus(state === 'stolen' ? 'Marked stolen. Revoke permanently or rotate the house key if needed.' : 'Marked lost. Clear shun when it is back.');
			setTimeout(function() { deviceLister(); }, 600);
		},
		error: function() { b.prop('disabled', false); deviceShunStatus('Could not report that device.'); }
	});
});
$(document).on('click', '.device_shun_clear', function() {
	var b = $(this);
	var uuid = b.attr('uuid') || b.closest('.paired_device_shun').attr('uuid');
	b.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/device_shun_clear',
		type: 'POST',
		data: { uuid: uuid, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.need_biometric) { b.prop('disabled', false); return; }
			b.prop('disabled', false);
			if (!response || !response.ok) {
				deviceShunStatus((response && response.error) || 'Could not clear the shun.');
				return;
			}
			deviceShunStatus('Shun cleared; the device can sync again.');
			setTimeout(function() { deviceLister(); }, 600);
		},
		error: function() { b.prop('disabled', false); deviceShunStatus('Could not clear the shun.'); }
	});
});
$(document).on('click', '.device_shun_revoke', function() {
	var b = $(this);
	var uuid = b.attr('uuid') || b.closest('.paired_device_shun').attr('uuid');
	b.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/device_shun_revoke',
		type: 'POST',
		data: { uuid: uuid, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.need_biometric) { b.prop('disabled', false); return; }
			b.prop('disabled', false);
			if (!response || !response.ok) {
				deviceShunStatus((response && response.error) || 'Could not revoke that device.');
				return;
			}
			deviceShunStatus('Device revoked permanently. Rotate the house key if the device may have held house files.');
			setTimeout(function() { deviceLister(); }, 600);
		},
		error: function() { b.prop('disabled', false); deviceShunStatus('Could not revoke that device.'); }
	});
});
$(document).on('click', '.device_shun_rotate_key', function() {
	var b = $(this);
	b.prop('disabled', true);
	$.ajax({
		url: '/manager/security/rotate_key',
		type: 'POST',
		data: { timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.need_biometric) { b.prop('disabled', false); return; }
			b.prop('disabled', false);
			deviceShunStatus(response && response.ok ? 'House key rotated.' : ((response && response.error) || 'Could not rotate the house key.'));
		},
		error: function() { b.prop('disabled', false); deviceShunStatus('Could not rotate the house key.'); }
	});
});

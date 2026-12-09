// Stage's Remote pill: the IR endpoints the house knows, each with its own
// card. It reads /manager/stage/ir and learns, saves, sends and deletes a
// remote through the Stage IR routes. A route that is not there yet (or an
// endpoint that is not configured or not reachable) reads as a named error,
// never as a success.

var stageRemoteData = null;
var stageRemoteLearned = {};

function stageRemoteT(text) {
	if (typeof stageT === 'function') { return stageT(text); }
	if (typeof jawnosT === 'function') { return jawnosT(text); }
	return text;
}

function stageRemoteContainer() {
	var own = $('#stage_remote');
	if (own.length) { return own.first(); }
	var scope = (typeof stageScope === 'function') ? stageScope() : $('#stage').first();
	return scope.find('#stage_remote').first();
}

function stageRemoteId(endpoint) {
	if (!endpoint || endpoint.id === undefined || endpoint.id === null) { return ''; }
	return String(endpoint.id);
}

function stageRemoteLabel(endpoint, index) {
	if (endpoint && (endpoint.label || endpoint.kind)) {
		return endpoint.label || endpoint.kind;
	}
	return stageRemoteT('Endpoint') + ' ' + (index + 1);
}

function stageRemoteTrim(value) {
	if (value === undefined || value === null) { return ''; }
	return String(value).replace(/^\s+|\s+$/g, '');
}

// A whole number a person typed, or null when the field is blank or not one.
// Zero is a whole number, so the callers compare against null, never truthiness.
function stageRemoteWhole(value) {
	var text = stageRemoteTrim(value);
	if (!/^\d+$/.test(text)) { return null; }
	return parseInt(text, 10);
}

// ------------------------------------------------------------------- loading

function stageRemoteInit() {
	var container = stageRemoteContainer();
	if (!container.length) { return; }
	if (container.data('stageRemoteReady')) { return; }
	container.data('stageRemoteReady', true);
	container.addClass('stage_remote');
	container.empty();
	container.append($('<div>', {
		'class': 'stage_remote_note', text: stageRemoteT('Reading the remotes...'),
	}));
	stageRemoteLoad();
}

function stageRemoteLoad() {
	var container = stageRemoteContainer();
	if (!container.length) { return; }

	$.ajax({ url: '/manager/stage/ir', type: 'GET', dataType: 'json' })
		.done(function (response) {
			if (!response || !response.ok || !Array.isArray(response.endpoints)) {
				stageRemoteUnavailable((response && response.error) || '');
				return;
			}
			stageRemoteData = response;
			stageRemoteRender();
		})
		.fail(function (xhr) {
			if (xhr && (xhr.status === 404 || xhr.status === 405)) {
				stageRemoteUnavailable('');
				return;
			}
			stageRemoteError(stageRemoteT('I could not read the remotes.'));
		});
}

function stageRemoteUnavailable(detail) {
	var container = stageRemoteContainer();
	if (!container.length) { return; }
	container.empty();
	container.append($('<div>', {
		'class': 'stage_remote_unavailable',
		text: stageRemoteT('IR routes are not available yet.'),
	}));
	if (detail) {
		container.append($('<div>', { 'class': 'stage_remote_detail', text: detail }));
	}
}

function stageRemoteError(text) {
	var note = stageRemoteContainer().find('.stage_remote_note').first();
	if (note.length) {
		note.addClass('is_error').text(text);
		return;
	}
	var container = stageRemoteContainer();
	container.append($('<div>', { 'class': 'stage_remote_note is_error', text: text }));
}

function stageRemoteNotice(text) {
	var note = stageRemoteContainer().find('.stage_remote_note').first();
	if (note.length) {
		note.removeClass('is_error').text(text);
	}
}

// ------------------------------------------------------------------ writing

function stageRemotePost(url, data, onOk) {
	$.ajax({ url: url, type: 'POST', dataType: 'json', data: data })
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error)
					|| stageRemoteT('That did not take.'));
				return;
			}
			if (onOk) { onOk(response); }
			stageRemoteNotice((response && response.speech) || stageRemoteT('Done.'));
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageRemoteError(message || stageRemoteT('The request failed.'));
		});
}

function stageRemoteLearn(endpointId, pin, ms) {
	stageRemotePost('/manager/stage/ir/learn', {
		endpoint: endpointId, pin: pin, ms: ms,
	}, function (response) {
		var seq = (response && response.seq !== undefined && response.seq !== null)
			? response.seq
			: (response && response.learned ? response.learned.seq : undefined);
		if (seq === undefined || seq === null) {
			stageRemoteError(stageRemoteT(
				'The remote was learned, but no sequence came back to save.'));
			return;
		}
		stageRemoteLearned[endpointId] = { seq: seq, pin: pin };
		stageRemoteLoad();
	});
}

function stageRemoteSend(endpointId, name) {
	stageRemotePost('/manager/stage/ir/send', {
		endpoint: endpointId, name: name,
	}, null);
}

function stageRemoteDelete(endpointId, name) {
	stageRemotePost('/manager/stage/ir/delete', {
		endpoint: endpointId, name: name,
	}, function () {
		stageRemoteLoad();
	});
}

// ----------------------------------------------------------------- rendering

function stageRemoteRender() {
	var container = stageRemoteContainer();
	if (!container.length) { return; }
	container.empty();

	var note = $('<div>', { 'class': 'stage_remote_note' });
	container.append(note);

	var endpoints = (stageRemoteData && stageRemoteData.endpoints) || [];
	if (!endpoints.length) {
		note.text(stageRemoteT('No IR endpoints are attached.'));
		return;
	}
	note.text(stageRemoteT('Remotes are learned and sent from the endpoints below.'));

	endpoints.forEach(function (endpoint, index) {
		container.append(stageRemoteCard(endpoint, index));
	});
}

function stageRemoteCard(endpoint, index) {
	var id = stageRemoteId(endpoint);
	var label = stageRemoteLabel(endpoint, index);
	var card = $('<section>', { 'class': 'stage_remote_card' });
	card.attr('data-endpoint', id);
	card.attr('data-kind', (endpoint && endpoint.kind) || '');
	card.append($('<h4>', { 'class': 'stage_remote_label', text: label }));

	var meta = [];
	if (endpoint && endpoint.kind) { meta.push(endpoint.kind); }
	if (endpoint && endpoint.edt) { meta.push(endpoint.edt); }
	if (endpoint && endpoint.chip_id) { meta.push(endpoint.chip_id); }
	if (meta.length) {
		card.append($('<div>', { 'class': 'stage_remote_meta', text: meta.join(' \u00b7 ') }));
	}

	var error = stageRemoteEndpointError(endpoint, label);
	if (error) {
		card.addClass('stage_remote_error');
		card.append($('<div>', { 'class': 'stage_remote_error_note', text: error }));
	}

	var pins = (endpoint && Array.isArray(endpoint.pins)) ? endpoint.pins : [];
	if (endpoint && endpoint.configured && !error) {
		// A receiver learns; a blaster cannot, so it offers the raw-code form
		// instead. The watch is emitter-only, and this is how a known code or a
		// code copied from another house reaches it without a receiver.
		if (endpoint.kind === 'receiver') {
			card.append(stageRemoteLearnForm(endpoint, id, pins));
		}
		else if (endpoint.kind === 'blaster') {
			card.append(stageRemoteCodeForm(id, pins));
		}
	}

	var learned = stageRemoteLearned[id];
	if (learned && learned.seq !== undefined && learned.seq !== null) {
		card.append(stageRemoteSaveForm(id, learned));
	}

	var remotes = (endpoint && Array.isArray(endpoint.remotes)) ? endpoint.remotes : [];
	card.append(stageRemoteRemotes(id, remotes, !!error));

	return card;
}

function stageRemoteEndpointError(endpoint, label) {
	if (!endpoint) {
		return stageRemoteT('This endpoint was not described.');
	}
	if (endpoint.error) {
		return String(endpoint.error);
	}
	if (!endpoint.configured) {
		return label + ' ' + stageRemoteT('is not configured.');
	}
	if (endpoint.reachable === 0) {
		return label + ' ' + stageRemoteT('is unreachable.');
	}
	return '';
}

function stageRemoteLearnForm(endpoint, id, pins) {
	var form = $('<div>', { 'class': 'stage_remote_learn' });

	var pin = $('<select>', { 'class': 'stage_remote_pin' });
	pins.forEach(function (value) {
		pin.append($('<option>', { value: String(value), text: String(value) }));
	});
	var pinLabel = $('<label>', { 'class': 'stage_remote_field' });
	pinLabel.append($('<span>', { text: stageRemoteT('Pin') }));
	pinLabel.append(pin);
	form.append(pinLabel);

	var ms = $('<input>', {
		type: 'number', 'class': 'stage_remote_ms',
		min: 100, max: 10000, step: 100, value: 3000,
	});
	var msLabel = $('<label>', { 'class': 'stage_remote_field' });
	msLabel.append($('<span>', { text: stageRemoteT('Receive for (ms)') }));
	msLabel.append(ms);
	form.append(msLabel);

	var learn = $('<button>', {
		type: 'button', 'class': 'stage_remote_learn_button', text: stageRemoteT('Learn'),
	});
	learn.on('click', function () {
		stageRemoteLearn(id, pin.val(), ms.val());
	});
	form.append(learn);

	return form;
}

// A blaster has no receiver, so it cannot learn. A person can still name a raw
// sequence (the comma-separated microseconds an alarm clock learns or a code
// list gives) and store it here, or give a NEC address and command from a
// manufacturer's code chart and let the backend build the same frame the watch
// would. Either way a send replays the stored sequence unchanged. The watch
// keeps its one emitter pin, which the backend forces when it saves.
function stageRemoteCodeForm(id, pins) {
	var form = $('<div>', { 'class': 'stage_remote_code' });
	var name = $('<input>', {
		type: 'text', 'class': 'stage_remote_name',
		placeholder: stageRemoteT('Name this remote'), maxlength: 100,
	});
	form.append(name);

	var pin = (pins && pins.length) ? pins[0] : undefined;

	// The raw sequence path: paste the microseconds and save them unchanged.
	var raw = $('<div>', { 'class': 'stage_remote_code_raw' });
	var code = $('<input>', {
		type: 'text', 'class': 'stage_remote_code_input',
		placeholder: stageRemoteT('Comma-separated microseconds'),
	});
	raw.append(code);
	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_code_button', text: stageRemoteT('Save code'),
	});
	save.on('click', function () {
		var value = stageRemoteTrim(name.val());
		var seq = stageRemoteTrim(code.val());
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		if (!seq) {
			stageRemoteError(stageRemoteT('Paste the raw sequence to save.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: id, name: value, seq: seq, pin: pin,
		}, function () {
			stageRemoteLoad();
		});
	});
	raw.append(save);
	form.append(raw);

	// The NEC path: an address and command from a code chart, built server-side.
	var nec = $('<div>', { 'class': 'stage_remote_code_nec' });
	var address = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_address',
		min: 0, step: 1, placeholder: stageRemoteT('Address'),
	});
	var command = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_command',
		min: 0, step: 1, placeholder: stageRemoteT('Command'),
	});
	var bits = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_bits',
		min: 1, max: 32, step: 1, value: 32,
	});
	var repeats = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_repeats',
		min: 1, max: 10, step: 1, value: 1,
	});
	nec.append(stageRemoteCodeField(stageRemoteT('Address'), address));
	nec.append(stageRemoteCodeField(stageRemoteT('Command'), command));
	nec.append(stageRemoteCodeField(stageRemoteT('Bits'), bits));
	nec.append(stageRemoteCodeField(stageRemoteT('Repeats'), repeats));

	var saveNec = $('<button>', {
		type: 'button', 'class': 'stage_remote_nec_button', text: stageRemoteT('Save NEC code'),
	});
	saveNec.on('click', function () {
		var value = stageRemoteTrim(name.val());
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		var addr = stageRemoteWhole(address.val());
		var cmd = stageRemoteWhole(command.val());
		var bitsValue = stageRemoteWhole(bits.val());
		var repeatsValue = stageRemoteWhole(repeats.val());
		if (addr === null) {
			stageRemoteError(stageRemoteT('An NEC code needs a whole-number address.'));
			return;
		}
		if (cmd === null) {
			stageRemoteError(stageRemoteT('An NEC code needs a whole-number command.'));
			return;
		}
		if (bitsValue === null || bitsValue < 1 || bitsValue > 32) {
			stageRemoteError(stageRemoteT('Bits must be a whole number from 1 to 32.'));
			return;
		}
		if (repeatsValue === null || repeatsValue < 1 || repeatsValue > 10) {
			stageRemoteError(stageRemoteT('Repeats must be a whole number from 1 to 10.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: id, name: value, protocol: 'NEC',
			address: addr, command: cmd, bits: bitsValue, repeats: repeatsValue, pin: pin,
		}, function () {
			stageRemoteLoad();
		});
	});
	nec.append(saveNec);
	form.append(nec);

	return form;
}

function stageRemoteCodeField(label, input) {
	var field = $('<label>', { 'class': 'stage_remote_field' });
	field.append($('<span>', { text: label }));
	field.append(input);
	return field;
}

function stageRemoteSaveForm(id, learned) {
	var form = $('<div>', { 'class': 'stage_remote_save' });
	var name = $('<input>', {
		type: 'text', 'class': 'stage_remote_name',
		placeholder: stageRemoteT('Name this remote'), maxlength: 100,
	});
	form.append(name);

	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_save_button', text: stageRemoteT('Save'),
	});
	save.on('click', function () {
		var value = String(name.val() || '').replace(/^\s+|\s+$/g, '');
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: id, name: value, seq: learned.seq, pin: learned.pin,
		}, function () {
			delete stageRemoteLearned[id];
			stageRemoteLoad();
		});
	});
	form.append(save);

	return form;
}

function stageRemoteRemotes(id, remotes, disabled) {
	var wrap = $('<div>', { 'class': 'stage_remote_remotes_wrap' });
	if (!remotes.length) {
		wrap.append($('<div>', {
			'class': 'stage_remote_empty',
			text: stageRemoteT('No remotes are stored on this endpoint.'),
		}));
		return wrap;
	}

	var list = $('<ul>', { 'class': 'stage_remote_remotes' });
	remotes.forEach(function (remote) {
		var name = (remote && remote.name) || '';
		var item = $('<li>', { 'class': 'stage_remote_remote' });
		item.attr('data-name', name);
		item.append($('<span>', { 'class': 'stage_remote_remote_name', text: name }));

		var facts = [];
		if (remote && remote.pin !== undefined && remote.pin !== null) {
			facts.push(stageRemoteT('pin') + ' ' + remote.pin);
		}
		if (remote && remote.pending) { facts.push(stageRemoteT('pending')); }
		if (remote && remote.learned_at) { facts.push(String(remote.learned_at)); }
		if (facts.length) {
			item.append($('<span>', {
				'class': 'stage_remote_remote_facts', text: facts.join(' \u00b7 '),
			}));
		}

		var send = $('<button>', {
			type: 'button', 'class': 'stage_remote_send_button', text: stageRemoteT('Send'),
		});
		send.prop('disabled', !!disabled);
		send.on('click', function () { stageRemoteSend(id, name); });
		item.append(send);

		var remove = $('<button>', {
			type: 'button', 'class': 'stage_remote_delete_button', text: stageRemoteT('Delete'),
		});
		remove.on('click', function () { stageRemoteDelete(id, name); });
		item.append(remove);

		list.append(item);
	});
	wrap.append(list);

	return wrap;
}

// Stage's Remote pill: a real handset, the online code library and the Pico
// learning bench. The handset sends through the chosen IR blaster (the watch
// when it is configured); the library turns a public Toshiba or Polaroid code
// set into named remotes; a Pico receiver captures a button from an old remote
// and lets the person name it. Every write goes through the Stage IR routes,
// and a failure is a named error, never a pretended send.
//
// The handset is drawn for the right hand: it sits against the right edge of
// the pane with a forearm and a watch behind it, so the wrist that emits the IR
// is the one holding the screen. The keys are disabled until their remote name
// exists on the selected emitter, so an imported or learned button is the only
// one that presses.

var stageRemoteData = null;
var stageRemoteCatalog = null;
var stageRemoteFetched = {};
var stageRemoteTarget = '';
var stageRemoteLearnState = null;
var stageRemoteNotes = '';
var stageRemoteSearchQuery = '';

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

function stageRemoteEndpoints() {
	return (stageRemoteData && Array.isArray(stageRemoteData.endpoints)) ? stageRemoteData.endpoints : [];
}

function stageRemoteBlasters() {
	return stageRemoteEndpoints().filter(function (endpoint) {
		return endpoint && endpoint.kind === 'blaster';
	});
}

function stageRemoteReceivers() {
	return stageRemoteEndpoints().filter(function (endpoint) {
		return endpoint && endpoint.kind === 'receiver' && endpoint.configured;
	});
}

function stageRemoteEndpointById(id) {
	var endpoints = stageRemoteEndpoints();
	for (var i = 0; i < endpoints.length; i++) {
		if (stageRemoteId(endpoints[i]) === id) { return endpoints[i]; }
	}
	return null;
}

// The emitter the handset and the library write to. A configured watch is the
// first choice: that is the wrist that sends the signal. A Pico blaster is the
// fallback when no watch is configured yet.
function stageRemoteTargetEndpoint() {
	var chosen = stageRemoteEndpointById(stageRemoteTarget);
	if (chosen && chosen.kind === 'blaster') { return chosen; }
	var blasters = stageRemoteBlasters();
	var i;
	for (i = 0; i < blasters.length; i++) {
		if (blasters[i].configured && blasters[i].source === 'watch') { return blasters[i]; }
	}
	for (i = 0; i < blasters.length; i++) {
		if (blasters[i].configured) { return blasters[i]; }
	}
	return blasters.length ? blasters[0] : null;
}

function stageRemoteStoredNames(endpoint) {
	var names = {};
	if (!endpoint || !Array.isArray(endpoint.remotes)) { return names; }
	endpoint.remotes.forEach(function (remote) {
		if (remote && remote.name) { names[String(remote.name)] = true; }
	});
	return names;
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
			if (!stageRemoteTarget) {
				var target = stageRemoteTargetEndpoint();
				if (target) { stageRemoteTarget = stageRemoteId(target); }
			}
			stageRemoteLoadCatalog();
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

// The catalogue is code on the server, so this only lists the choices; a
// source's buttons are fetched when a person presses Look up codes.
function stageRemoteLoadCatalog() {
	if (stageRemoteCatalog) { return; }
	$.ajax({ url: '/manager/stage/ir/codes', type: 'GET', dataType: 'json', cache: false })
		.done(function (response) {
			if (response && response.ok && Array.isArray(response.sources)) {
				stageRemoteCatalog = response.sources;
				stageRemoteRender();
			}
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
			if (!response || !response.ok || (response.error && response.sent === 0)) {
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

function stageRemoteSend(endpointId, name, onSent) {
	stageRemotePost('/manager/stage/ir/send', {
		endpoint: endpointId, name: name,
	}, onSent || null);
}

function stageRemoteDelete(endpointId, name) {
	stageRemotePost('/manager/stage/ir/delete', {
		endpoint: endpointId, name: name,
	}, function () {
		stageRemoteLoad();
	});
}

function stageRemoteFlash(button, ok) {
	if (!button || !button.length) { return; }
	button.removeClass('is_sending is_sent is_missed');
	button.addClass(ok ? 'is_sent' : 'is_missed');
	setTimeout(function () {
		button.removeClass('is_sent is_missed');
	}, 520);
}

// ----------------------------------------------------------------- rendering

function stageRemoteRender() {
	var container = stageRemoteContainer();
	if (!container.length) { return; }
	container.empty();

	var note = $('<div>', { 'class': 'stage_remote_note' });
	container.append(note);

	var endpoints = stageRemoteEndpoints();
	if (!endpoints.length) {
		note.text(stageRemoteT('No IR endpoints are attached.'));
		return;
	}
	note.text(stageRemoteNotes || stageRemoteT('The handset sends through the chosen emitter; the library and the Pico learn into it.'));

	container.append(stageRemoteHandset());
	container.append(stageRemoteLibraryPanel());
	var learn = stageRemoteLearnPanel();
	if (learn) { container.append(learn); }
	container.append(stageRemoteEndpointSection(endpoints));
}

// ---------------------------------------------------------------- the skin

// The brands a Stage emitter label may name. A skin is a small descriptor the
// handset draws itself from; only the television face exists today, and a
// stereo or heat-pump face is another descriptor reusing the same canonical
// keys, so the send path never learns about it.
var stageRemoteSkinBrands = ['Toshiba', 'Polaroid', 'Samsung', 'Sony', 'LG'];

function stageRemoteSkin(target) {
	var label = stageRemoteTrim(target && target.label);
	var brand = '';
	for (var i = 0; i < stageRemoteSkinBrands.length; i++) {
		var name = stageRemoteSkinBrands[i];
		var pattern = new RegExp('(^|\\W)' + name + '(\\W|$)', 'i');
		if (pattern.test(label)) { brand = name; break; }
	}
	return {
		id: 'tv',
		face: 'tv',
		// The plate names the television when its label does; otherwise the
		// house mark the handset has always carried.
		brand: brand || (stageRemoteT('JawnOS') + ' \u00b7 ' + stageRemoteT('Remote')),
		device: brand,
		body: 'stage_remote_body_tv',
		numbers: true,
		rockers: true,
		dpad: true,
		speaker: true,
	};
}

// A right-hand handset: the forearm and watch sit behind it on the right, so
// the wrist that emits the IR is the one holding the screen. The body is a
// moulded television remote; the keys are drawn from the same canonical names
// the library and the handset use.
function stageRemoteHandset() {
	var wrap = $('<div>', { 'class': 'stage_remote_handset_wrap' });
	wrap.append(stageRemoteArmSvg());

	var target = stageRemoteTargetEndpoint();
	var skin = stageRemoteSkin(target);

	var handset = $('<div>', { 'class': 'stage_remote_handset ' + skin.body });
	handset.attr('data-skin', skin.id);

	// The crown carries the recessed IR window and the speaker/mic grille.
	var crown = $('<div>', { 'class': 'stage_remote_crown' });
	crown.append($('<span>', { 'class': 'stage_remote_emitter', 'aria-hidden': 'true' }));
	crown.append($('<span>', { 'class': 'stage_remote_mic', 'aria-hidden': 'true' }));
	handset.append(crown);

	// The engraved brand plate names the television when the label does.
	handset.append($('<div>', {
		'class': 'stage_remote_handset_brand stage_remote_brand_plate',
		text: skin.brand,
	}));

	var stored = stageRemoteStoredNames(target);
	var screen = $('<div>', { 'class': 'stage_remote_screen' });
	screen.append($('<div>', {
		'class': 'stage_remote_screen_title',
		text: target ? stageRemoteLabel(target, 0) : stageRemoteT('No emitter'),
	}));
	var subtitle = stageRemoteT('Choose an emitter in Setup.');
	if (target && target.source === 'watch') {
		subtitle = stageRemoteT('Your watch sends the signal.');
	}
	else if (target) {
		subtitle = stageRemoteT('The selected blaster sends the signal.');
	}
	if (target && !target.configured) {
		subtitle = stageRemoteT('This emitter has no address or chip id yet.');
	}
	if (target && target.relay_host) {
		subtitle += ' \u00b7 ' + stageRemoteT('via') + ' ' + target.relay_host;
	}
	screen.append($('<div>', { 'class': 'stage_remote_screen_sub', text: subtitle }));
	handset.append(screen);

	var blasters = stageRemoteBlasters();
	if (blasters.length > 1) {
		var select = $('<select>', { 'class': 'stage_remote_target' });
		blasters.forEach(function (blaster) {
			var option = $('<option>', {
				value: stageRemoteId(blaster),
				text: stageRemoteLabel(blaster, 0),
			});
			if (stageRemoteId(blaster) === stageRemoteTarget) { option.prop('selected', true); }
			select.append(option);
		});
		select.on('change', function () {
			stageRemoteTarget = String($(this).val() || '');
			stageRemoteRender();
		});
		handset.append(select);
	}

	var keys = $('<div>', { 'class': 'stage_remote_keys' });

	var top = $('<div>', { 'class': 'stage_remote_key_row' });
	top.append(stageRemoteKey(stageRemoteT('Power'), 'Power', 'is_power', stored, target));
	top.append(stageRemoteKey(stageRemoteT('Input'), 'Input', '', stored, target));
	top.append(stageRemoteKey(stageRemoteT('Mute'), 'Mute', '', stored, target));
	keys.append(top);

	var rockers = $('<div>', { 'class': 'stage_remote_key_row stage_remote_rockers' });
	var volume = $('<div>', { 'class': 'stage_remote_rocker' });
	volume.append(stageRemoteKey('\u25b2', 'Volume Up', 'is_slim', stored, target));
	volume.append($('<span>', { 'class': 'stage_remote_rocker_label', text: stageRemoteT('Vol') }));
	volume.append(stageRemoteKey('\u25bc', 'Volume Down', 'is_slim', stored, target));
	rockers.append(volume);
	rockers.append(stageRemoteKey(stageRemoteT('OK'), 'OK', 'is_ok is_wide', stored, target));
	var channel = $('<div>', { 'class': 'stage_remote_rocker' });
	channel.append(stageRemoteKey('\u25b2', 'Channel Up', 'is_slim', stored, target));
	channel.append($('<span>', { 'class': 'stage_remote_rocker_label', text: stageRemoteT('Ch') }));
	channel.append(stageRemoteKey('\u25bc', 'Channel Down', 'is_slim', stored, target));
	rockers.append(channel);
	keys.append(rockers);

	var dpad = $('<div>', { 'class': 'stage_remote_dpad' });
	dpad.append($('<span>', { 'class': 'stage_remote_spacer' }));
	dpad.append(stageRemoteKey('\u25b2', 'Up', 'is_slim', stored, target));
	dpad.append($('<span>', { 'class': 'stage_remote_spacer' }));
	dpad.append(stageRemoteKey('\u25c0', 'Left', 'is_slim', stored, target));
	dpad.append(stageRemoteKey('\u25cf', 'OK', 'is_ok', stored, target));
	dpad.append(stageRemoteKey('\u25b6', 'Right', 'is_slim', stored, target));
	dpad.append($('<span>', { 'class': 'stage_remote_spacer' }));
	dpad.append(stageRemoteKey('\u25bc', 'Down', 'is_slim', stored, target));
	dpad.append($('<span>', { 'class': 'stage_remote_spacer' }));
	keys.append(dpad);

	var menuRow = $('<div>', { 'class': 'stage_remote_key_row' });
	menuRow.append(stageRemoteKey(stageRemoteT('Menu'), 'Menu', '', stored, target));
	menuRow.append(stageRemoteKey(stageRemoteT('Back'), 'Back', '', stored, target));
	keys.append(menuRow);

	var numbers = $('<div>', { 'class': 'stage_remote_numbers' });
	['1', '2', '3', '4', '5', '6', '7', '8', '9'].forEach(function (digit) {
		numbers.append(stageRemoteKey(digit, digit, 'is_number', stored, target));
	});
	numbers.append($('<span>', { 'class': 'stage_remote_spacer' }));
	numbers.append(stageRemoteKey('0', '0', 'is_number', stored, target));
	numbers.append($('<span>', { 'class': 'stage_remote_spacer' }));
	keys.append(numbers);

	handset.append(keys);
	handset.append($('<div>', {
		'class': 'stage_remote_handset_watch',
		text: target && target.source === 'watch'
			? stageRemoteT('Emitter: the watch on this wrist')
			: stageRemoteT('Emitter: the chosen blaster'),
	}));
	wrap.append(handset);
	return wrap;
}

function stageRemoteKey(label, name, extraClass, stored, target) {
	var button = $('<button>', {
		type: 'button',
		'class': 'stage_remote_key ' + (extraClass || ''),
		text: label,
	});
	button.attr('data-remote-name', name);
	var has = !!(stored && stored[name]);
	if (!has) {
		button.prop('disabled', true);
		button.attr('title', stageRemoteT('Add or learn this button first'));
	}
	button.on('click', function () {
		if (!target) {
			stageRemoteError(stageRemoteT('Choose an emitter in Setup first.'));
			return;
		}
		stageRemoteFlash(button, false);
		stageRemoteSend(stageRemoteId(target), name, function () {
			stageRemoteFlash(button, true);
		});
	});
	return button;
}

function stageRemoteArmSvg() {
	var svg = $('<svg>', {
		'class': 'stage_remote_arm',
		viewBox: '0 0 420 640',
		'aria-hidden': 'true',
		focusable: 'false',
	});
	svg.append($('<path>', {
		d: 'M238 640 L420 640 L420 286 C388 294 354 318 328 356 C302 394 286 444 280 500 Z',
		fill: 'var(--ink)', opacity: '.12',
	}));
	svg.append($('<ellipse>', {
		cx: '326', cy: '352', rx: '62', ry: '92',
		fill: 'var(--ink)', opacity: '.14',
	}));
	svg.append($('<rect>', {
		x: '292', y: '430', width: '68', height: '56', rx: '14',
		fill: 'var(--panel-2, var(--panel))', stroke: 'var(--line)', 'stroke-width': '2',
	}));
	svg.append($('<rect>', {
		x: '304', y: '440', width: '44', height: '36', rx: '7',
		fill: 'var(--accent, #3b7ddd)', opacity: '.85',
	}));
	return svg;
}

// The library cards. The catalogue is listed without a network call; a source
// is fetched when asked, and its buttons are imported onto the selected
// emitter under the canonical names the handset presses.
function stageRemoteLibraryPanel() {
	var panel = $('<section>', { 'class': 'stage_remote_library' });
	panel.append($('<h4>', { text: stageRemoteT('Online remote codes') }));
	var target = stageRemoteTargetEndpoint();
	var ready = !!(target && target.configured);
	panel.append($('<p>', {
		'class': 'stage_remote_library_note',
		text: ready
			? stageRemoteT('Add a code set to the selected emitter. A button with the same name is replaced.')
			: stageRemoteT('Choose a configured emitter first; the watch needs its address or chip id in Setup.'),
	}));

	var search = $('<div>', { 'class': 'stage_remote_search' });
	var query = $('<input>', {
		type: 'search', 'class': 'stage_remote_search_input',
		placeholder: stageRemoteT('Brand, model or type (Daikin, heatpump, TV)'),
		value: stageRemoteSearchQuery,
	});
	var find = $('<button>', {
		type: 'button', 'class': 'stage_remote_search_button', text: stageRemoteT('Search'),
	});
	var online = $('<button>', {
		type: 'button', 'class': 'stage_remote_refresh_button', text: stageRemoteT('Find brand online'),
	});
	var all = $('<button>', {
		type: 'button', 'class': 'stage_remote_clear_button', text: stageRemoteT('Show all'),
	});
	find.on('click', function () { stageRemoteSearch(stageRemoteTrim(query.val())); });
	query.on('keydown', function (e) {
		if (e.keyCode === 13) {
			e.preventDefault();
			stageRemoteSearch(stageRemoteTrim(query.val()));
		}
	});
	online.on('click', function () {
		stageRemoteRefreshBrand(stageRemoteTrim(query.val()), online);
	});
	all.on('click', function () {
		stageRemoteSearchQuery = '';
		stageRemoteCatalog = null;
		stageRemoteLoadCatalog();
	});
	search.append(query, find, online, all);
	panel.append(search);
	panel.append(stageRemotePastePanel());

	var sources = stageRemoteCatalog || [];
	if (!sources.length) {
		panel.append($('<div>', {
			'class': 'stage_remote_empty',
			text: stageRemoteT('No code source matches. Search another brand, paste a file, or learn the buttons.'),
		}));
		return panel;
	}

	sources.forEach(function (source) {
		var key = source.uuid || source.id || '';
		var card = $('<div>', { 'class': 'stage_remote_library_card' });
		card.append($('<div>', {
			'class': 'stage_remote_library_title',
			text: (source.brand || '') + ' ' + (source.kind || ''),
		}));
		card.append($('<div>', {
			'class': 'stage_remote_library_model',
			text: (source.model || '') + ' \u00b7 ' + (source.source || ''),
		}));
		if (source.note) {
			card.append($('<div>', { 'class': 'stage_remote_library_source', text: source.note }));
		}

		var fetched = stageRemoteFetched[key];
		if (source.loaded && !fetched) {
			card.append(stageRemoteAddAllButton(key, ready));
		}
		if (!fetched) {
			var lookup = $('<button>', {
				type: 'button', 'class': 'stage_remote_library_fetch',
				text: stageRemoteT('Look up codes'),
			});
			lookup.on('click', function () { stageRemoteFetchSource(key, lookup); });
			card.append(lookup);
		}
		else if (fetched.error) {
			card.append($('<div>', { 'class': 'stage_remote_error_note', text: fetched.error }));
			var retry = $('<button>', {
				type: 'button', 'class': 'stage_remote_library_fetch',
				text: stageRemoteT('Try again'),
			});
			retry.on('click', function () {
				delete stageRemoteFetched[key];
				stageRemoteFetchSource(key, retry);
			});
			card.append(retry);
		}
		else {
			var buttons = Array.isArray(fetched.buttons) ? fetched.buttons : [];
			var names = [];
			var seen = {};
			buttons.forEach(function (button) {
				if (!button || !button.name || seen[button.name]) { return; }
				seen[button.name] = true;
				names.push(String(button.name));
			});
			card.append($('<div>', {
				'class': 'stage_remote_library_count',
				text: stageRemoteT('Codes:') + ' ' + names.length
					+ (fetched.cached ? ' \u00b7 ' + stageRemoteT('cached') : ''),
			}));
			card.append(stageRemoteAddAllButton(key, ready));

			var list = $('<div>', { 'class': 'stage_remote_library_buttons' });
			names.forEach(function (name) {
				var add = $('<button>', {
					type: 'button', 'class': 'stage_remote_library_button', text: name,
				});
				add.prop('disabled', !ready);
				add.on('click', function () { stageRemoteImport(key, [name], add); });
				list.append(add);
			});
			card.append(list);
		}
		panel.append(card);
	});
	return panel;
}

function stageRemoteAddAllButton(key, ready) {
	var add = $('<button>', {
		type: 'button', 'class': 'stage_remote_library_add',
		text: stageRemoteT('Add all') + (stageRemoteTargetEndpoint()
			? ' \u2192 ' + stageRemoteLabel(stageRemoteTargetEndpoint(), 0) : ''),
	});
	add.prop('disabled', !ready);
	add.on('click', function () { stageRemoteImport(key, [], add); });
	return add;
}

function stageRemoteSearch(query) {
	stageRemoteSearchQuery = query || '';
	$.ajax({
		url: '/manager/stage/ir/codes', type: 'GET', dataType: 'json',
		cache: false, data: { search: stageRemoteSearchQuery },
	})
		.done(function (response) {
			if (response && response.ok && Array.isArray(response.sources)) {
				stageRemoteCatalog = response.sources;
				stageRemoteRender();
			}
		})
		.fail(function () {
			stageRemoteError(stageRemoteT('The search failed.'));
		});
}

function stageRemoteRefreshBrand(brand, button) {
	if (!brand) {
		stageRemoteError(stageRemoteT('Name a brand to look up.'));
		return;
	}
	button.prop('disabled', true).text(stageRemoteT('Looking up...'));
	$.ajax({
		url: '/manager/stage/ir/codes/refresh', type: 'POST', dataType: 'json',
		data: { brand: brand },
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('The lookup failed.'));
				stageRemoteRender();
				return;
			}
			stageRemoteCatalog = Array.isArray(response.sources) ? response.sources : [];
			stageRemoteNotice(response.added
				? (stageRemoteT('Added') + ' ' + response.added + ' ' + stageRemoteT('sources.'))
				: stageRemoteT('No sources found; paste a file or learn the buttons.'));
			stageRemoteRender();
		})
		.fail(function () {
			stageRemoteError(stageRemoteT('The lookup failed.'));
			stageRemoteRender();
		});
}

function stageRemotePastePanel() {
	var details = $('<details>', { 'class': 'stage_remote_paste' });
	details.append($('<summary>', { text: stageRemoteT('Paste a code file') }));
	details.append($('<p>', {
		'class': 'stage_remote_library_note',
		text: stageRemoteT('LIRC XML or IRDB CSV, for a set the online trees do not carry.'),
	}));
	var brand = $('<input>', { type: 'text', 'class': 'stage_remote_paste_brand', placeholder: stageRemoteT('Brand') });
	var kind = $('<input>', { type: 'text', 'class': 'stage_remote_paste_kind', placeholder: stageRemoteT('Type (heatpump, TV)') });
	var model = $('<input>', { type: 'text', 'class': 'stage_remote_paste_model', placeholder: stageRemoteT('Model') });
	var source = $('<select>', { 'class': 'stage_remote_paste_source' });
	source.append($('<option>', { value: 'LIRC', text: stageRemoteT('LIRC XML') }));
	source.append($('<option>', { value: 'IRDB', text: stageRemoteT('IRDB CSV') }));
	var text = $('<textarea>', {
		'class': 'stage_remote_paste_text', rows: 5,
		placeholder: stageRemoteT('Paste the code file here'),
	});
	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_paste_button',
		text: stageRemoteT('Add pasted codes'),
	});
	save.on('click', function () {
		stageRemotePaste({
			brand: brand.val(), kind: kind.val(), model: model.val(),
			source: source.val(), text: text.val(),
		}, save);
	});
	var fields = $('<div>', { 'class': 'stage_remote_paste_fields' });
	fields.append(brand, kind, model, source);
	details.append(fields, text, save);
	return details;
}

function stageRemotePaste(data, button) {
	if (!stageRemoteTrim(data.text)) {
		stageRemoteError(stageRemoteT('Paste the code file first.'));
		return;
	}
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/stage/ir/codes/paste', type: 'POST', dataType: 'json', data: data,
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('That did not take.'));
				button.prop('disabled', false);
				return;
			}
			var count = Array.isArray(response.buttons) ? response.buttons.length : 0;
			stageRemoteNotice(stageRemoteT('Added') + ' ' + count + ' ' + stageRemoteT('codes.'));
			stageRemoteCatalog = null;
			stageRemoteLoadCatalog();
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageRemoteError(message || stageRemoteT('The request failed.'));
			button.prop('disabled', false);
		});
}

function stageRemoteFetchSource(id, button) {
	button.prop('disabled', true).text(stageRemoteT('Looking up...'));
	$.ajax({
		url: '/manager/stage/ir/codes', type: 'GET', dataType: 'json',
		cache: false, data: { source: id },
	})
		.done(function (response) {
			stageRemoteFetched[id] = (response && response.buttons)
				? response
				: { error: (response && response.error) || stageRemoteT('The lookup failed.') };
			stageRemoteRender();
		})
		.fail(function () {
			stageRemoteFetched[id] = { error: stageRemoteT('The lookup failed.') };
			stageRemoteRender();
		});
}

function stageRemoteImport(sourceId, names, button) {
	var target = stageRemoteTargetEndpoint();
	if (!target || !target.configured) {
		stageRemoteError(stageRemoteT('Choose a configured emitter first.'));
		return;
	}
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/stage/ir/codes/import', type: 'POST', dataType: 'json',
		data: {
			endpoint: stageRemoteId(target),
			source: sourceId,
			names: names.join(','),
		},
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('That did not take.'));
				button.prop('disabled', false);
				return;
			}
			var saved = Array.isArray(response.saved) ? response.saved.length : 0;
			var text = stageRemoteT('Added') + ' ' + saved + ' ' + stageRemoteT('codes.');
			if (Array.isArray(response.errors) && response.errors.length) {
				text += ' ' + stageRemoteT('Some codes did not save:') + ' ' + response.errors.join('; ');
			}
			stageRemoteNotice(text);
			stageRemoteLoad();
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageRemoteError(message || stageRemoteT('The request failed.'));
			button.prop('disabled', false);
		});
}

// The Pico learning bench. A receiver captures a burst and /watch/ir stores it
// as a pending remote; this waits for the new pending name, then asks for a
// name and saves it through /save with `from`, which keeps the sequence.
function stageRemoteLearnPanel() {
	var receivers = stageRemoteReceivers();
	if (!receivers.length) { return null; }
	var panel = $('<section>', { 'class': 'stage_remote_learn_panel' });
	panel.append($('<h4>', { text: stageRemoteT('Learn with a Pico receiver') }));
	panel.append($('<p>', {
		'class': 'stage_remote_learn_note',
		text: stageRemoteT('Point the old remote at the Pico sensor and press the button. It is captured here, then named and sent by the watch.'),
	}));

	receivers.forEach(function (endpoint, index) {
		var id = stageRemoteId(endpoint);
		var card = $('<div>', { 'class': 'stage_remote_learn_card' });
		card.append($('<div>', {
			'class': 'stage_remote_learn_title',
			text: stageRemoteLabel(endpoint, index),
		}));
		var state = stageRemoteLearnState;
		if (state && state.endpoint === id) {
			if (state.capture) {
				card.append(stageRemoteLearnCaptureForm(endpoint, state));
			}
			else {
				card.append($('<div>', {
					'class': 'stage_remote_learn_wait',
					text: stageRemoteT('Listening... press a button on the old remote.'),
				}));
			}
			panel.append(card);
			return;
		}

		var pins = Array.isArray(endpoint.pins) ? endpoint.pins : [];
		var pin = $('<select>', { 'class': 'stage_remote_pin' });
		pins.forEach(function (value) {
			pin.append($('<option>', { value: String(value), text: String(value) }));
		});
		var pinLabel = $('<label>', { 'class': 'stage_remote_field' });
		pinLabel.append($('<span>', { text: stageRemoteT('Sensor pin') }));
		pinLabel.append(pin);
		card.append(pinLabel);

		var ms = $('<input>', {
			type: 'number', 'class': 'stage_remote_ms',
			min: 500, max: 10000, step: 500, value: 3000,
		});
		var msLabel = $('<label>', { 'class': 'stage_remote_field' });
		msLabel.append($('<span>', { text: stageRemoteT('Listen for (ms)') }));
		msLabel.append(ms);
		card.append(msLabel);

		var learn = $('<button>', {
			type: 'button', 'class': 'stage_remote_learn_button',
			text: stageRemoteT('Learn a button'),
		});
		learn.on('click', function () {
			stageRemoteLearnStart(endpoint, pin.val(), ms.val(), learn);
		});
		card.append(learn);
		panel.append(card);
	});
	return panel;
}

function stageRemoteLearnCaptureForm(endpoint, state) {
	var form = $('<div>', { 'class': 'stage_remote_learn_capture' });
	form.append($('<div>', {
		'class': 'stage_remote_learn_heard',
		text: stageRemoteT('Heard a signal. Name it:'),
	}));
	var input = $('<input>', {
		type: 'text', 'class': 'stage_remote_name',
		value: state.capture.name || '', maxlength: 100,
	});
	form.append(input);

	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_save_button', text: stageRemoteT('Save'),
	});
	save.on('click', function () {
		var value = stageRemoteTrim(input.val());
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: stageRemoteId(endpoint),
			name: value,
			from: state.capture.name,
			pin: state.capture.pin,
		}, function () {
			stageRemoteLearnState = null;
			stageRemoteLoad();
		});
	});
	form.append(save);

	var discard = $('<button>', {
		type: 'button', 'class': 'stage_remote_delete_button', text: stageRemoteT('Discard'),
	});
	discard.on('click', function () {
		stageRemotePost('/manager/stage/ir/delete', {
			endpoint: stageRemoteId(endpoint),
			name: state.capture.name,
		}, function () {
			stageRemoteLearnState = null;
			stageRemoteLoad();
		});
	});
	form.append(discard);
	return form;
}

function stageRemoteLearnStart(endpoint, pin, ms, button) {
	var before = {};
	(endpoint.remotes || []).forEach(function (remote) {
		if (remote && remote.name) { before[String(remote.name)] = true; }
	});
	button.prop('disabled', true);
	stageRemotePost('/manager/stage/ir/learn', {
		endpoint: stageRemoteId(endpoint), pin: pin, ms: ms,
	}, function () {
		stageRemoteLearnState = {
			endpoint: stageRemoteId(endpoint),
			pin: pin,
			ms: ms,
			before: before,
			capture: null,
			stopAt: Date.now() + (Number(ms) || 3000) + 3500,
			timer: null,
		};
		stageRemoteRender();
		stageRemoteLearnPoll();
	});
}

function stageRemoteLearnPoll() {
	var state = stageRemoteLearnState;
	if (!state || state.capture) { return; }
	if (Date.now() > state.stopAt) {
		stageRemoteLearnState = null;
		stageRemoteError(stageRemoteT('No signal was heard. Try again.'));
		stageRemoteRender();
		return;
	}
	$.ajax({ url: '/manager/stage/ir', type: 'GET', dataType: 'json', cache: false })
		.done(function (response) {
			if (!response || !response.ok || !Array.isArray(response.endpoints)) { return; }
			stageRemoteData = response;
			var endpoint = stageRemoteEndpointById(state.endpoint);
			var remotes = (endpoint && Array.isArray(endpoint.remotes)) ? endpoint.remotes : [];
			var capture = null;
			remotes.forEach(function (remote) {
				if (capture || !remote || !remote.pending || !remote.name) { return; }
				if (!state.before[String(remote.name)]) { capture = remote; }
			});
			if (capture) {
				state.capture = { name: String(capture.name), pin: capture.pin };
				stageRemoteRender();
				return;
			}
			state.timer = setTimeout(stageRemoteLearnPoll, 700);
		})
		.fail(function () {
			state.timer = setTimeout(stageRemoteLearnPoll, 700);
		});
}

// ---------------------------------------------------------------- endpoints

function stageRemoteEndpointSection(endpoints) {
	var section = $('<section>', { 'class': 'stage_remote_endpoints' });
	section.append($('<h4>', { text: stageRemoteT('Endpoints and stored remotes') }));
	endpoints.forEach(function (endpoint, index) {
		section.append(stageRemoteCard(endpoint, index));
	});
	return section;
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
	if (endpoint && endpoint.relay_host) { meta.push(stageRemoteT('via') + ' ' + endpoint.relay_host); }
	if (meta.length) {
		card.append($('<div>', { 'class': 'stage_remote_meta', text: meta.join(' \u00b7 ') }));
	}

	var error = stageRemoteEndpointError(endpoint, label);
	if (error) {
		card.addClass('stage_remote_error');
		card.append($('<div>', { 'class': 'stage_remote_error_note', text: error }));
	}

	var pins = (endpoint && Array.isArray(endpoint.pins)) ? endpoint.pins : [];
	// A blaster keeps the manual form: a pasted raw sequence or a NEC address
	// and command from a chart. A receiver is learned in the bench above.
	if (endpoint && endpoint.kind === 'blaster' && endpoint.configured && !error) {
		card.append(stageRemoteCodeForm(id, pins));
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

/* [[js-split]]
   people.js is part 1. The rest live in people/ in name order:
     01_crest_tabs.js - crest scan capture upload verify import - peer vouch - house name - tabbed person window
     02_roles.js - staff roles: the house's role catalog and the roles a person holds
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The People app. The first pass owns the house's own crest: scan the drawing on
// the flatbed (or upload a photo from a device without a scanner), then the house
// key signs the record that pins it. Other houses' crests and the vouches between
// them grow here next.

function peopleT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

// A crest's home/store is a peer's own claim and reaches this page as a
// response field. Only an http(s) URL is handed to window.open.
function peopleSafeUrl(url) {
	var s = String(url || '').replace(/^\s+|\s+$/g, '');
	return /^https?:\/\//i.test(s) ? s : '';
}

// A construct kind is a core label under 'construct.<name>', which the core
// catalog already carries; fall back to the raw name for a kind it does not.
function peopleConstructLabel(type) {
	if (!type) { return ''; }
	var key = 'construct.' + type;
	var label = peopleT(key);
	return (label && label !== key) ? label : type;
}

// One People window, one view slot, keyed by the window element's id
// (`window_<timestamp>`). The selected tab, the person whose card is open and the
// crest detail panel are that window's view; the people, crests and constructs
// themselves are server records and stay shared. The first window adopts the
// legacy globals below, so a single window behaves exactly as before.
var peopleWindows = {};
var peopleWindowCurrent = '';
// Working copies for the window last resolved.
var peopleActiveTab = 'me';
var peopleLastPerson = '';

function peopleWindowNewState() {
	return { activeTab: 'me', lastPerson: '' };
}

// Resolve the target for a call: the `.wind` around `node` (an element, a jQuery
// object, the window id `window_<timestamp>` or its timestamp), or - with no node
// - the window last resolved, else the last People window. Returns null when no
// People window is on the page (an opener is about to render one).
function peopleWindowResolve(node) {
	var $win = $();
	if (node === undefined) {
		if (peopleWindowCurrent) { $win = $('#' + peopleWindowCurrent); }
		if (!$win.length) { $win = $('.wind[app="people"]').last(); }
	}
	else if (typeof node === 'number' || (typeof node === 'string' && /^\d+$/.test(node))) {
		var stamp = String(node);
		$win = $('.wind[app="people"][timestamp="' + stamp + '"]').first();
		if (!$win.length) { $win = $('#window_' + stamp); }
	}
	else {
		var $node = (node && node.jquery) ? node : $(node);
		if ($node.length) { $win = $node.closest('.wind'); }
		if (!$win.length && typeof node === 'string' && /^[A-Za-z][A-Za-z0-9_\-]*$/.test(node)) { $win = $('#' + node); }
	}
	if (!$win.length || ($win.attr('app') || '') !== 'people') { return null; }
	var id = String($win.attr('id') || '');
	if (!id) { return null; }
	var state = peopleWindows[id];
	if (!state) {
		// The only People window on the page adopts the working view, so a single
		// window (or one reopened after the last closed) behaves as before; a
		// second window gets a fresh view of its own.
		var only = $('.wind[app="people"]').length <= 1;
		state = only ? { activeTab: peopleActiveTab, lastPerson: peopleLastPerson } : peopleWindowNewState();
		peopleWindows[id] = state;
	}
	peopleWindowCurrent = id;
	peopleActiveTab = state.activeTab;
	peopleLastPerson = state.lastPerson;
	return { id: id, win: $win, state: state, root: $win.find('.people_app').first() };
}

function peopleWindowStore() {
	if (!peopleWindowCurrent) { return; }
	var state = peopleWindows[peopleWindowCurrent];
	if (!state) { return; }
	state.activeTab = peopleActiveTab;
	state.lastPerson = peopleLastPerson;
}

function peopleWindowRoot(node) {
	var r = peopleWindowResolve(node);
	return r ? r.root : $();
}

function peopleStatus(text, node) {
	peopleWindowRoot(node).find('#people_status').text(text || '');
}

// Open a People window, or refresh the one the caller belongs to. A press from
// the start menu passes no node and mints a new window; a refresh from inside a
// window passes its node (or its timestamp) and re-renders that same window, so
// the tab and person it was showing stay put.
function peopleOpener(timestamp, node) {
	var target = null;
	if (node !== undefined) {
		target = peopleWindowResolve(node);
		// A node captured before a re-render may be detached: refresh the current
		// People window rather than mint a duplicate.
		if (!target) { target = peopleWindowResolve(); }
	}
	if (!timestamp && target) { timestamp = target.win.attr('timestamp') || ''; }
	if (!timestamp) { timestamp = Date.now(); }
	var tab = target ? target.state.activeTab : (($('.wind[app="people"]').length === 0) ? peopleActiveTab : 'me');
	var person = target ? target.state.lastPerson : (($('.wind[app="people"]').length === 0) ? peopleLastPerson : '');
	// The app's own scroller is part of this window's view; keep it where the
	// person left it across a refresh.
	var scroll = target ? target.root.scrollTop() : 0;
	$.ajax({
		url: '/manager/people',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			windowMaker(response);
			var r = peopleWindowResolve(timestamp);
			if (!r) { return; }
			r.root.scrollTop(scroll);
			if (tab && tab !== 'me') {
				setTimeout(function() {
					var rr = peopleWindowResolve(r.win);
					if (!rr) { return; }
					peopleTabOpen(tab, r.win);
					if (tab === 'people' && person) { peoplePersonOpen(person, r.win); }
				}, 120);
			}
		}
	});
}

function peopleAfterImport(response, node) {
	var r = peopleWindowResolve(node);
	var w = r ? r.win : undefined;
	peopleStatus(peopleT('Imported.'), w);
	peopleOpener(undefined, w);
	if (response && response.construct_app) {
		setTimeout(function() { peopleConstructOpen(response.construct_app, w); }, 400);
		return;
	}
	var uuid = response && response.crest && response.crest.uuid;
	if (uuid) { setTimeout(function() { peopleCrestDetail(uuid, w); }, 400); }
}

function peopleCrestMessage(contact, node) {
	if (!contact) { return; }
	if (contact.phone && typeof jawnLaunchSms === 'function') {
		jawnLaunchSms(contact.phone, '');
		return;
	}
	if (contact.email) {
		window.open('mailto:' + contact.email, '_blank');
		return;
	}
	peopleStatus(peopleT('Link a person with a phone or email first.'), node);
}

function peopleCrestDetail(uuid, node) {
	if (!uuid) { return; }
	var r = peopleWindowResolve(node);
	if (!r) { return; }
	var w = r.win;
	$.ajax({
		url: '/manager/people/crest/detail',
		type: 'GET',
		data: { uuid: uuid, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok) {
				peopleStatus((response && response.error) || peopleT('Could not open that crest.'), w);
				return;
			}
			var box = w.find('#people_crest_detail').empty().show();
			$('<button class="people_detail_close">').html('&times;').on('click', function() { box.hide().empty(); }).appendTo(box);
			if (response.image) { $('<img class="people_detail_image">').attr('src', response.image).appendTo(box); }
			$('<h3>').text(response.name || '').appendTo(box);
			$('<div class="people_fp">').text(response.fingerprint || '').appendTo(box);
			$('<div class="people_row_sub">').text(peopleT(response.status || '')).appendTo(box);
			if (response.origin) {
				$('<div class="people_row_sub">').text(peopleT('Reachable at') + ' ' + response.origin).appendTo(box);
			}
			var actions = $('<div class="people_actions">').appendTo(box);
			if (response.origin) {
				$('<button class="people_crest_lookup">').attr('uuid', response.uuid).text(peopleT('Look up their constructs')).appendTo(actions);
			}
			if (response.home) {
				var home = peopleSafeUrl(response.home);
				if (home) { $('<button>').text(peopleT('Homepage')).on('click', function() { window.open(home, '_blank', 'noopener,noreferrer'); }).appendTo(actions); }
			}
			if (response.store) {
				var store = peopleSafeUrl(response.store);
				if (store) { $('<button>').text(peopleT('Store')).on('click', function() { window.open(store, '_blank', 'noopener,noreferrer'); }).appendTo(actions); }
			}
			if (response.contact && (response.contact.phone || response.contact.email)) {
				$('<button>').text(peopleT('Message')).on('click', function() { peopleCrestMessage(response.contact, w); }).appendTo(actions);
			}
			if (!response.met) {
				$('<button class="people_peer_vouch">').attr('uuid', response.uuid).text(peopleT('I have met this crest')).appendTo(actions);
			}
			if (response.contacts && response.contacts.length) {
				var select = $('<select class="people_contact_link">').appendTo(actions);
				$('<option>').val('').text(peopleT('Link a person')).appendTo(select);
				$.each(response.contacts, function(i, contact) {
					var label = contact.name || contact.app;
					if (contact.phone) { label += ' · ' + contact.phone; }
					else if (contact.email) { label += ' · ' + contact.email; }
					$('<option>').val(contact.app).text(label).appendTo(select);
				});
				if (response.linked_app) { select.val(response.linked_app); }
				$('<button>').text(peopleT('Link')).on('click', function() {
					$.post('/manager/people/crest/link', { uuid: response.uuid, app: select.val(), timestamp: Date.now() }, function() {
						peopleCrestDetail(response.uuid, w);
					});
				}).appendTo(actions);
			}
			if (response.profile) {
				var profile = response.profile;
				var section = $('<div class="people_section">').appendTo(box);
				$('<h3>').text(peopleT('Published constructs')).appendTo(section);
				var looked = $('<div class="people_row_sub">').text(peopleT('Looked up') + ' ').appendTo(section);
				$('<span class="time">').attr('timestamp', profile.at || '').appendTo(looked);
				var published = profile.constructs || [];
				if (published.length) {
					var list = $('<div class="people_list">').appendTo(section);
					$.each(published, function(i, construct) {
						var row = $('<div class="people_row">').appendTo(list);
						$('<span class="people_row_name">').text(construct.name || '').appendTo(row);
						var detail = peopleConstructLabel(construct.type);
						var members = construct.members || [];
						detail += ' · ' + (members.length ? members.join(', ') : peopleT('No members'));
						$('<span class="people_row_sub">').text(detail).appendTo(row);
					});
				}
				else {
					$('<div class="people_empty">').text(peopleT('This house publishes no constructs.')).appendTo(section);
				}
			}
			if (box[0] && box[0].scrollIntoView) { box[0].scrollIntoView({ behavior: 'smooth', block: 'nearest' }); }
		},
		error: function() { peopleStatus(peopleT('Could not open that crest.'), w); }
	});
}

function peopleCrestOpen(uuid, node) {
	if (!uuid) { return; }
	var r = peopleWindowResolve(node);
	if (r) {
		peopleCrestDetail(uuid, r.win);
		return;
	}
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/people',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			windowMaker(response);
			setTimeout(function() { peopleCrestDetail(uuid, timestamp); }, 400);
		}
	});
}

$(document).on('click', '.people_crest_row', function(e) {
	if ($(e.target).closest('button, select, input').length) { return; }
	peopleCrestDetail($(this).attr('uuid'), this);
});

$(document).on('click', '.people_crest_lookup', function() {
	var w = peopleWindowRoot(this);
	var uuid = $(this).attr('uuid') || '';
	if (!uuid) { return; }
	peopleStatus(peopleT('Asking the other house…'), w);
	$.ajax({
		url: '/manager/people/crest/lookup',
		type: 'POST',
		data: { uuid: uuid, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) {
				peopleStatus(peopleT('Looked up.'), w);
				peopleCrestDetail(uuid, w);
			}
			else {
				peopleStatus((response && response.error) || peopleT('Could not look that house up.'), w);
			}
		},
		error: function() { peopleStatus(peopleT('Could not look that house up.'), w); }
	});
});

$(document).on('click', '.people_publish_toggle', function(e) {
	e.stopPropagation();
	var w = peopleWindowRoot(this);
	var app = $(this).attr('app') || '';
	var value = $(this).attr('value') || '';
	if (!app) { return; }
	peopleStatus(peopleT('Saving…'), w);
	$.ajax({
		url: '/manager/people/construct/public',
		type: 'POST',
		data: { app: app, value: value, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) {
				peopleStatus(peopleT('Saved.'), w);
				peopleOpener(undefined, w);
			}
			else {
				peopleStatus((response && response.error) || peopleT('Could not save.'), w);
			}
		},
		error: function() { peopleStatus(peopleT('Could not save.'), w); }
	});
});

// A construct can answer to more than one name. The chip's x forgets one; the
// dashed field adds one. Both name the construct by its key, so the alias lands
// on the row it was typed on even when the word is ambiguous today.
function peopleAkaRefresh(app, node) {
	var r = peopleWindowResolve(node);
	if (!r) { return; }
	var win = r.win;
	peopleOpener(undefined, win);
	if (app) { setTimeout(function() { peopleConstructOpen(app, win); }, 500); }
}

$(document).on('click', '.people_aka_remove', function(e) {
	e.stopPropagation();
	var w = peopleWindowRoot(this);
	var app = $(this).attr('app') || '';
	var name = $(this).attr('name') || '';
	if (!app || !name) { return; }
	peopleStatus(peopleT('Saving…'), w);
	$.ajax({
		url: '/manager/resolve/alias/remove',
		type: 'POST',
		data: { alias: name, app: app, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) { peopleStatus(peopleT('Saved.'), w); peopleAkaRefresh(app, w); }
			else { peopleStatus((response && response.text) || peopleT('Could not save.'), w); }
		},
		error: function() { peopleStatus(peopleT('Could not save.'), w); }
	});
});

$(document).on('keydown', '.people_aka_add', function(e) {
	if (e.key !== 'Enter') { return; }
	e.preventDefault();
	e.stopPropagation();
	var w = peopleWindowRoot(this);
	var field = $(this);
	var app = field.attr('app') || '';
	var name = $.trim(field.val() || '');
	if (!app || !name) { return; }
	peopleStatus(peopleT('Saving…'), w);
	$.ajax({
		url: '/manager/resolve/alias',
		type: 'POST',
		data: { alias: name, app: app, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) { peopleStatus(peopleT('Saved.'), w); peopleAkaRefresh(app, w); }
			else { peopleStatus((response && response.text) || peopleT('Could not save.'), w); }
		},
		error: function() { peopleStatus(peopleT('Could not save.'), w); }
	});
});

function peopleConstructOpen(app, node) {
	if (!app) { return; }
	var r = peopleWindowResolve(node);
	var tries = 0;
	var show = function() {
		var rr = peopleWindowResolve(r ? r.win : node);
		if (!rr) { return; }
		var row = rr.win.find('.people_app .people_construct_row[app="' + app + '"]');
		if (!row.length) {
			// an import may have just made the row: refresh and look again
			if (tries++ < 2) { peopleOpener(undefined, rr.win); setTimeout(show, 500); }
			return;
		}
		var panel = row.closest('.people_panel').attr('data-panel') || '';
		if (panel) { peopleTabOpen(panel, rr.win); }
		row.addClass('open');
		if (row[0] && row[0].scrollIntoView) { row[0].scrollIntoView({ behavior: 'smooth', block: 'center' }); }
	};
	if (r) { show(); return; }
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/people',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			windowMaker(response);
			setTimeout(show, 400);
		}
	});
}

// --- a construct's own crest -------------------------------------------------

$(document).on('click', '.people_construct_web', function(e) {
	e.stopPropagation();
	var url = $(this).attr('web') || '';
	if (url) { window.open(url, '_blank'); }
});

$(document).on('click', '.people_construct_crest_upload', function(e) {
	e.stopPropagation();
	var app = $(this).attr('app') || '';
	if (!app) { return; }
	peopleWindowRoot(this).find('.people_construct_crest_file[app="' + app + '"]').trigger('click');
});

$(document).on('change', '.people_construct_crest_file', function() {
	var w = peopleWindowRoot(this);
	var app = $(this).attr('app') || '';
	var file = this.files && this.files[0];
	if (!app || !file) { return; }
	var form = new FormData();
	form.append('app', app);
	form.append('crest', file);
	peopleStatus(peopleT('Saving…'), w);
	$.ajax({
		url: '/manager/people/construct/crest/upload',
		type: 'POST',
		data: form,
		processData: false,
		contentType: false,
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) {
				peopleStatus(peopleT('Saved.'), w);
				peopleOpener(undefined, w);
			}
			else {
				peopleStatus((response && response.error) || peopleT('Could not save.'), w);
			}
		},
		error: function() { peopleStatus(peopleT('Could not save.'), w); }
	});
	$(this).val('');
});

$(document).on('click', '.people_construct_crest_card', function(e) {
	e.stopPropagation();
	var app = $(this).attr('app') || '';
	if (!app) { return; }
	peopleCrestCardDownload('/manager/people/crest/card?app=' + encodeURIComponent(app), 'crest-' + app + '.json', this);
});

$(document).on('click', '.people_construct_crest_qr', function(e) {
	e.stopPropagation();
	var app = $(this).attr('app') || '';
	if (!app) { return; }
	var w = peopleWindowRoot(this);
	var box = w.find('.people_construct_qr[app="' + app + '"]').empty().text(peopleT('Making the code…'));
	$.ajax({
		url: '/manager/people/crest/qr',
		type: 'GET',
		data: { app: app, format: 'json', timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			box.empty();
			if (!response || !response.ok) {
				box.text((response && response.error) || peopleT('Could not make the code.'));
				return;
			}
			if (response.qr) { $('<img>').attr('src', response.qr).appendTo(box); }
			if (response.code) { $('<textarea readonly>').val(response.code).appendTo(box); }
		},
		error: function() { box.text(peopleT('Could not make the code.')); }
	});
});

$(document).on('click', '.people_construct_crest_nfc', function(e) {
	e.stopPropagation();
	var w = peopleWindowRoot(this);
	var app = $(this).attr('app') || '';
	if (!app) { return; }
	peopleStatus(peopleT('Preparing the code…'), w);
	$.ajax({
		url: '/manager/people/crest/qr',
		type: 'GET',
		data: { app: app, format: 'json', timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok || !response.code) {
				peopleStatus((response && response.error) || peopleT('Could not make the code.'), w);
				return;
			}
			peopleCrestNfcWrite(response.code, w);
		},
		error: function() { peopleStatus(peopleT('Could not make the code.'), w); }
	});
});

$(document).on('click', '#people_toggle', function() {
	peopleOpener();
});

$(document).on('click', '#people_refresh', function() {
	peopleOpener(undefined, this);
});

// The card is fetched as a blob and handed to a temporary download link: the
// manager's window layer owns ordinary link navigation, so a plain <a href>
// inside a window is not a reliable download.
function peopleCrestCardDownload(url, filename, node) {
	if (!window.fetch || !window.URL || !URL.createObjectURL) {
		window.location = url;
		return;
	}
	var w = peopleWindowRoot(node);
	peopleStatus(peopleT('Preparing the card…'), w);
	fetch(url, { credentials: 'same-origin' })
		.then(function(response) {
			if (!response.ok) { throw new Error('HTTP ' + response.status); }
			return response.blob();
		})
		.then(function(blob) {
			var objectUrl = URL.createObjectURL(blob);
			var a = document.createElement('a');
			a.href = objectUrl;
			a.download = filename || 'crest-card.json';
			document.body.appendChild(a);
			a.click();
			a.remove();
			setTimeout(function() { URL.revokeObjectURL(objectUrl); }, 5000);
			peopleStatus(peopleT('Card downloaded.'), w);
		})
		.catch(function() {
			peopleStatus(peopleT('Could not make the card.'), w);
		});
}

$(document).on('click', '#people_crest_card', function() {
	peopleCrestCardDownload('/manager/people/crest/card', 'crest-card.json', this);
});

$(document).on('click', '#people_crest_card_save', function() {
	var w = peopleWindowRoot(this);
	peopleStatus(peopleT('Saving the card…'), w);
	$.ajax({
		url: '/manager/people/crest/card/save',
		type: 'POST',
		data: { timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) {
				peopleStatus(peopleT('Saved to') + ' ' + response.path, w);
			}
			else {
				peopleStatus((response && response.error) || peopleT('Could not save the card.'), w);
			}
		},
		error: function() { peopleStatus(peopleT('Could not save the card.'), w); }
	});
});

$(document).on('click', '#people_crest_nfc_write', function() {
	var w = peopleWindowRoot(this);
	peopleStatus(peopleT('Preparing the code…'), w);
	$.ajax({
		url: '/manager/people/crest/qr',
		type: 'GET',
		data: { format: 'json', timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok || !response.code) {
				peopleStatus((response && response.error) || peopleT('Could not make the code.'), w);
				return;
			}
			peopleCrestNfcWrite(response.code, w);
		},
		error: function() { peopleStatus(peopleT('Could not make the code.'), w); }
	});
});

async function peopleCrestNfcWrite(code, node) {
	var w = peopleWindowRoot(node);
	if (!window.JawnNFC || typeof nfc === 'undefined' || !nfc.ndef) {
		peopleStatus(peopleT('No NFC reader here.'), w);
		return;
	}
	if (nfc.writing || typeof nfc.ndef.write !== 'function') {
		peopleStatus(peopleT('Another tag is still waiting to be written.'), w);
		return;
	}
	nfc.writing = true;
	peopleStatus(peopleT('Hold the tag to the phone…'), w);
	var timer = null;
	try {
		var encoder = new TextEncoder();
		// The scan is left armed; the app gives a pending write precedence over
		// a read, so a tag already on the reader is written instead of being
		// read first and needing to be lifted and re-tapped.
		await Promise.race([
			nfc.ndef.write({
				records: [{
					recordType: 'mime',
					mediaType: 'application/json',
					data: encoder.encode(JSON.stringify({ crest_code: code }))
				}]
			}),
			new Promise(function(resolve, reject) {
				timer = setTimeout(function() { reject(new Error('timeout')); }, 25000);
			})
		]);
		nfc.lastWrite = Date.now();
		peopleStatus(peopleT('Written to the tag.'), w);
	}
	catch (error) {
		try { if (nfc.ndef.cancelWrite) { nfc.ndef.cancelWrite(); } } catch (e) {}
		if (error && error.message === 'timeout') {
			peopleStatus(peopleT('No tag found. Hold the tag to the phone and try again.'), w);
		}
		else {
			peopleStatus(peopleT('Could not write the tag. The tag may be too small; try a larger one.'), w);
		}
	}
	finally {
		clearTimeout(timer);
		nfc.writing = false;
		if (typeof nfcListener === 'function') { nfcListener(); }
	}
}

$(document).on('click', '#people_crest_qr_button', function() {
	var box = peopleWindowRoot(this).find('#people_crest_qr').empty().text(peopleT('Making the code…'));
	$.ajax({
		url: '/manager/people/crest/qr',
		type: 'GET',
		data: { format: 'json', timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			box.empty();
			if (!response || !response.ok) {
				box.text((response && response.error) || peopleT('Could not make the code.'));
				return;
			}
			if (response.qr) { $('<img>').attr('src', response.qr).appendTo(box); }
			if (response.code) { $('<textarea readonly>').val(response.code).appendTo(box); }
		},
		error: function() { box.text(peopleT('Could not make the code.')); }
	});
});

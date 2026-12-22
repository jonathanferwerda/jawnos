// The page agent: the Guide attached to a window's controls.
//
// The Internet window's title bar carries the button (it replaces the question
// mark there); pressing it opens an associate scoped to that window and switches
// page mode on. While it is on, every turn carries a snapshot of the window's
// visible fields and controls to /manager/help/act, and the guide may answer
// with a `page` action. The vocabulary is wider than a form: describe/list,
// read/get (including one element attribute), press/click, key (a shortcut),
// fill/type, select, focus, hover and scroll. After a press, key, select or
// fill, the agent verifies the result - either against the guide's explicit
// `expect` or by comparing the control's own before/after state - so an answer
// can say the theatre mode actually turned on rather than only that a click was
// dispatched. Page mode rides the window in front: a window opened after the
// panel renews the attachment to it, and the tab's window history (windows.js)
// tells the Guide what has been opened and closed. Values the guide is told to
// enter can come from the conversation itself, from the person's records (find,
// lookup, measure, where_when) or from a value it read out of the form first.
//
// The model never gets a selector, an eval or an event to run. It names a
// control by a key this file wrote onto it (f1, b1) or by a real id, name, hint,
// label or class token; resolution is a closed anchor, never a query. A name
// that fits more than one control is refused and the candidates are shown, so
// the agent cannot pick the first of two "Play" buttons. Destructive labels and
// modifier shortcuts are refused in code, not only in the prompt.

// The panel whose turn is running, so helpDoAction can find the right window.
var jawnos_page_agent_panel = null;

// Page attachment is kept in the browser with the open panels: a conversation
// that was attached to a window comes back attached after a reload, and is
// forgotten when its panel is closed (closing detaches it).
var JAWNOS_PAGE_AGENTS_KEY = 'jawnos_page_agents';

function pageAgentConversation(panel) {
	return (panel && panel.length) ? (panel.attr('conversation') || 'thejawn_bubble') : 'assistant';
}

function pageAgentAttachedList() {
	var list = [];
	try {
		var parsed = window.localStorage ? JSON.parse(localStorage.getItem(JAWNOS_PAGE_AGENTS_KEY) || '[]') : [];
		if (Array.isArray(parsed)) {
			for (var i = 0; i < parsed.length; i++) {
				if (typeof parsed[i] === 'string' && parsed[i] && list.indexOf(parsed[i]) < 0) { list.push(parsed[i]); }
			}
		}
	} catch (e) { list = []; }
	return list;
}

function pageAgentAttachedWrite(list) {
	try {
		if (window.localStorage) { localStorage.setItem(JAWNOS_PAGE_AGENTS_KEY, JSON.stringify(list || [])); }
	} catch (e) { /* private mode or a full quota: a convenience, not a promise */ }
}

function pageAgentRemember(panel) {
	if (!panel || !panel.length) { return; }
	var name = pageAgentConversation(panel);
	var list = pageAgentAttachedList();
	if (list.indexOf(name) >= 0) { return; }
	list.push(name);
	pageAgentAttachedWrite(list);
}

function pageAgentForget(panel) {
	if (!panel || !panel.length) { return; }
	panel.data('page_on', false);
	panel.find('.assistant_page_badge').hide();
	var name = pageAgentConversation(panel);
	var list = pageAgentAttachedList();
	var at = list.indexOf(name);
	if (at < 0) { return; }
	list.splice(at, 1);
	pageAgentAttachedWrite(list);
}

function pageAgentRemembered(panel) {
	if (!panel || !panel.length) { return false; }
	return pageAgentAttachedList().indexOf(pageAgentConversation(panel)) >= 0;
}

function pageAgentApp(panel) {
	var app = (panel && panel.data) ? (panel.data('page_app') || '') : '';
	// An associate opened for an app keeps that app as its topic even when the
	// window in front has moved on. Prefer it to the front window, so a controls
	// catalogue is never read from the wrong app.
	// (panel may be absent: a gesture's compiled action runs with no panel,
	// and assistantConversation(undefined) throws on panel.attr.)
	if (!app && panel && typeof assistantTopicFor === 'function' && typeof assistantConversation === 'function') {
		app = assistantTopicFor(assistantConversation(panel)) || '';
	}
	if (!app && typeof topWindow === 'function') { app = topWindow() || ''; }
	return app;
}

// The window in front, as an element. topWindow() names its app; an app may
// have several windows (Terminal, Folders), so the highest z-index among that
// app's on-screen windows is the one the person can see.
function pageAgentTopWindow() {
	var app = (typeof topWindow === 'function') ? topWindow() : null;
	if (!app) { return null; }
	var best = null, best_z = -1;
	$('.wind').each(function () {
		if ($(this).attr('app') !== app) { return; }
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		if (typeof jawnosWindowEffectLeaving === 'function' && jawnosWindowEffectLeaving(this)) { return; }
		var z = parseFloat($(this).css('z-index')) || 0;
		if (z >= best_z) { best_z = z; best = this; }
	});
	return best;
}

// Page mode rides the window in front. The attachment starts from the button
// the person pressed, but the screen changes under it: a window opens, another
// closes. Renewing before a snapshot keeps the fields and buttons the Guide
// works on the ones on screen now, and records the app and window id so a later
// turn (or a reload) starts from the same place.
function pageAgentRenew(panel) {
	if (!panel || !panel.length || !pageAgentMode(panel)) { return null; }
	var front = pageAgentTopWindow();
	if (!front) { return null; }
	panel.data('page_app', $(front).attr('app') || '');
	panel.data('page_window', front.id || '');
	return front;
}

// The visible window for one app, chosen by the highest z-index. A stored
// gesture runs on its own app's window even when another window is in front.
function pageAgentRootForApp(app) {
	if (!app) { return null; }
	// An appointment gesture - bare `appointment` or pos-scoped
	// `appointment_<pos>` - runs on whichever appointment window is in front:
	// a .wind whose app is not one of the built-in apps. The server has already
	// matched the part of speech before it gets here.
	if (app === 'appointment' || app.indexOf('appointment_') === 0) {
		var appt = null, appt_z = -Infinity;
		$('.wind').filter(':visible').each(function () {
			var name = String($(this).attr('app') || '');
			if (!name) { return; }
			if (typeof jawnos_builtin_apps !== 'undefined' && jawnos_builtin_apps && jawnos_builtin_apps[name]) { return; }
			var z = parseInt($(this).css('z-index'), 10);
			if (isNaN(z)) { z = 0; }
			if (!appt || z >= appt_z) { appt = this; appt_z = z; }
		});
		return appt;
	}
	var safe = String(app).replace(/["\\]/g, '\\$&');
	var found = null;
	var best = -Infinity;
	$('.wind[app="' + safe + '"]').filter(':visible').each(function () {
		var z = parseInt($(this).css('z-index'), 10);
		if (isNaN(z)) { z = 0; }
		if (!found || z >= best) { found = this; best = z; }
	});
	return found;
}

// The window the agent works on: the exact window chosen at the start of the
// turn while it is still open, then the app's own window, then the front window,
// then the page body. The target is renewed once at the start of a turn, not
// again inside it, so a window that raises while the Guide is working cannot
// move the form under it.
function pageAgentRoot(panel) {
	// the exact window the person pressed the button in, when it is still open
	var stamp = (panel && panel.data) ? (panel.data('page_window') || '') : '';
	if (stamp) {
		var exact = document.getElementById('window_' + String(stamp).replace(/[^0-9]/g, ''));
		if (exact && $(exact).hasClass('wind') && $(exact).is(':visible')) { return exact; }
	}
	var app = pageAgentApp(panel);
	if (app) {
		var safe = String(app).replace(/["\\]/g, '\\$&');
		var w = $('.wind[app="' + safe + '"]').filter(':visible').last();
		if (w.length) { return w[0]; }
	}
	var top = (typeof topWindow === 'function') ? topWindow() : null;
	if (top) {
		var safe_top = String(top).replace(/["\\]/g, '\\$&');
		var tw = $('.wind[app="' + safe_top + '"]').filter(':visible').last();
		if (tw.length) { return tw[0]; }
	}
	return document.body;
}

function pageAgentMode(panel) {
	return !!(panel && panel.length && panel.data('page_on'));
}

// Switch page mode on or off for a panel. The app is kept with the panel; a
// renewal before each turn moves it to the window in front, so a new window is
// read and filled rather than the one that happened to be there first. Turning
// it on remembers the conversation, and turning it off (or closing the panel)
// forgets it, so a reload brings back only an attachment still on.
function pageAgentEnable(panel, app, on) {
	if (!panel || !panel.length) { return; }
	if (app) { panel.data('page_app', app); }
	panel.data('page_on', !!on);
	panel.find('.assistant_page_badge').toggle(!!on);
	if (on) { pageAgentRemember(panel); }
	else { pageAgentForget(panel); }
}

// The Internet window's button: add the Guide to that page. The timestamp names
// the window the press came from; the next turn renews to whichever window is in
// front, so two Internet windows follow the one the person is actually using.
function pageAgentOpen(app, timestamp) {
	if (typeof assistantAppOpen !== 'function') { return; }
	var panel = assistantAppOpen(app || '');
	if (!panel || !panel.length) { return; }
	panel.data('page_window', timestamp || '');
	pageAgentEnable(panel, app || pageAgentApp(panel), true);
	assistantOpenPanel(panel);
	panel.find('.assistant_question').first().focus();
}

function pageAgentKind(el) {
	if (!el) { return 'text'; }
	if (el.tagName === 'SELECT') { return 'select'; }
	if (el.tagName === 'TEXTAREA') { return 'text'; }
	if (el.isContentEditable) { return 'text'; }
	return String(el.type || 'text').toLowerCase();
}

// A short, human label for a field: its own <label>, the label wrapped around
// it, its aria-label, its placeholder, its name or id, or the text just before
// it in the row.
function pageAgentLabel(el) {
	var $e = $(el);
	var text = '';
	if (el.labels && el.labels.length) { text = $(el.labels[0]).text(); }
	if (!text) {
		var wrap = $e.closest('label');
		if (wrap.length) { text = wrap.text(); }
	}
	if (!text) { text = $e.attr('aria-label') || ''; }
	if (!text) { text = $e.attr('placeholder') || ''; }
	if (!text) { text = $e.attr('title') || ''; }
	if (!text) { text = $e.attr('hint') || ''; }
	if (!text) {
		var hinted = $e.closest('[hint]');
		if (hinted.length) { text = hinted.attr('hint') || ''; }
	}
	if (!text) { text = $e.attr('name') || ''; }
	if (!text) { text = $e.attr('id') || ''; }
	if (!text) {
		var prev = $e.prevAll(':not(script):not(style)').first();
		if (prev.length) { text = prev.text(); }
	}
	if (!text && typeof el.className === 'string') {
		// a class is the last readable thing: clock_alarm_enabled says more than
		// an empty label ever will
		var cls = el.className.trim().split(/\s+/).filter(function (c) { return c && c !== 'hover' && c.indexOf('ui-') !== 0; });
		if (cls.length) { text = cls[0].replace(/[_-]+/g, ' '); }
	}
	text = $.trim(String(text || '')).replace(/\s+/g, ' ');
	return text.slice(0, 80);
}

// Lowercase, trim, collapse whitespace and shed surrounding quotes and
// punctuation. Every label, hint and text comparison goes through this so a
// hint of 'Theatre mode' matches ' theatre mode. ' but not two different words.
function pageAgentNorm(text) {
	var s = String(text == null ? '' : text).toLowerCase();
	s = s.replace(/\s+/g, ' ');
	var edges = /^[\s"'`\u2018\u2019\u201c\u201d.,;:!?()\[\]{}<>\/\\+\-\u2013\u2014*#@&]+|[\s"'`\u2018\u2019\u201c\u201d.,;:!?()\[\]{}<>\/\\+\-\u2013\u2014*#@&]+$/g;
	var previous;
	do {
		previous = s;
		s = s.replace(edges, '');
	} while (s !== previous);
	return s;
}

// The closed catalogue of elements this file can act on. The model never names
// a selector: these are the only shapes considered, and every match below is a
// real element already in the window.
var PAGE_AGENT_CONTROL_SELECTOR = 'button, input[type="button"], input[type="submit"], [role="button"], span.button, span.internet_tab, img[hint], span[hint], div[hint], a[hint], [data-jw-action], [data-jw-change], [data-jw-input], [data-jw-keydown]';

function pageAgentControlLabel(el) {
	var $e = $(el);
	var text = '';
	if ($e.is('input, textarea, select')) { text = String($e.val() == null ? '' : $e.val()); }
	if (!text) { text = $e.text(); }
	if (!text) { text = $e.attr('alt') || ''; }
	text = $.trim(String(text || '')).replace(/\s+/g, ' ');
	return text.slice(0, 80);
}

function pageAgentControlHint(el) {
	var $e = $(el);
	var hint = $e.attr('hint') || $e.attr('title') || $e.attr('aria-label') || '';
	return $.trim(String(hint)).replace(/\s+/g, ' ').slice(0, 80);
}

function pageAgentControlClasses(el) {
	var raw = (typeof el.className === 'string') ? el.className : '';
	var classes = [];
	$.trim(raw).split(/\s+/).forEach(function (c) {
		if (!c || c === 'hover' || c.indexOf('ui-') === 0) { return; }
		if (classes.indexOf(c) < 0) { classes.push(c); }
	});
	return classes;
}

function pageAgentControlClass(el) {
	return pageAgentControlClasses(el).slice(0, 2).join(' ');
}

// One readable fact about a control, in the order the page states it. Music's
// <img enabled="on|off"> lands on the last branch; a button that says nothing
// returns ''.
function pageAgentControlState(el) {
	var $e = $(el);
	var v = $e.attr('aria-pressed');
	if (v != null && v !== '') { return 'aria-pressed=' + v; }
	v = $e.attr('aria-expanded');
	if (v != null && v !== '') { return 'aria-expanded=' + v; }
	if (el && el.checked === true) { return 'checked'; }
	if (el && el.selected === true) { return 'selected'; }
	if (el && el.disabled) { return 'disabled'; }
	v = $e.attr('enabled');
	if (v != null && v !== '') { return 'enabled=' + v; }
	return '';
}

function pageAgentControlInfo(el) {
	var $e = $(el);
	return {
		el: el,
		key: String($e.attr('data-page-agent-button') || ''),
		label: pageAgentControlLabel(el),
		hint: pageAgentControlHint(el),
		id: String($e.attr('id') || ''),
		name: String($e.attr('name') || ''),
		'class': pageAgentControlClass(el),
		tokens: pageAgentControlClasses(el),
		state: pageAgentControlState(el)
	};
}

// Visible controls under one window, skipping the chrome and the Guide itself.
// Both the snapshot and the resolver walk this same set.
function pageAgentControlElements(root, limit) {
	var elements = [];
	if (!root) { return elements; }
	$(root).find(PAGE_AGENT_CONTROL_SELECTOR).each(function () {
		if (limit && elements.length >= limit) { return false; }
		var el = this;
		if (!$(el).is(':visible')) { return; }
		if ($(el).closest('.top_navbar').length) { return; }
		if ($(el).closest('.assistant_view').length) { return; }
		elements.push(el);
	});
	return elements;
}

// The controls under one root, with a fresh key written onto each element. This
// is the part that never needs an app guard: a snapshot and a describe of an
// attached window must see its buttons even when the panel's app and the exact
// window are not the same object.
function pageAgentCatalogue(root) {
	var controls = [];
	if (!root) { return { title: '', controls: controls }; }
	$(root).find('[data-page-agent-button]').removeAttr('data-page-agent-button');
	pageAgentControlElements(root, 60).forEach(function (el) {
		var info = pageAgentControlInfo(el);
		info.key = 'b' + (controls.length + 1);
		$(el).attr('data-page-agent-button', info.key);
		controls.push({
			key: info.key,
			tag: String(el.tagName || '').toLowerCase(),
			label: info.label,
			hint: info.hint,
			id: info.id,
			name: info.name,
			'class': info['class'],
			state: info.state
		});
	});
	return {
		title: $.trim($(root).find('.name_text').first().text()) || '',
		controls: controls
	};
}

// ---- guide roster (slice 3) -------------------------------------------------
// Remember what an app contains, server-side, so the Guide can cite its
// controls later even with the window shut. Best-effort only: a changed roster
// is sent at most once per 30 s per app, an unchanged one never, and any
// failure here must leave the page agent exactly as it was. Both enumerations
// in manager.js feed this - pageAgentSnapshot for an attached page (fields,
// selects included, plus buttons) and pageAgentControls for a scoped panel
// (buttons) - so either way of seeing a window teaches the roster.
var pageAgentRosterSent = {};

function pageAgentRosterKey(app) {
	return String(app || '').toLowerCase().replace(/[^a-z0-9_]/g, '_');
}

function pageAgentRememberRoster(app, controls) {
	try {
		var safe = pageAgentRosterKey(app);
		if (!safe || !controls || !controls.length) { return; }
		if (typeof settingSetter !== 'function') { return; }
		var roster = [];
		for (var i = 0; i < controls.length && roster.length < 60; i++) {
			var c = controls[i];
			if (!c) { continue; }
			var type = String(c.type || c.tag || 'button').toLowerCase().slice(0, 30);
			var entry = {
				key: String(c.key || c.target || c.field || '').slice(0, 40),
				label: $.trim(String(c.label || c.hint || c.id || c.name || c['class'] || '')).replace(/\s+/g, ' ').slice(0, 60),
				type: type
			};
			if (type === 'select' && $.isArray(c.options)) {
				entry.options = c.options.slice(0, 12).map(function (o) { return String(o).slice(0, 40); });
			}
			if (entry.key || entry.label) { roster.push(entry); }
		}
		if (!roster.length) { return; }
		var payload = { app: safe, timestamp: Date.now(), controls: roster };
		var value = JSON.stringify(payload);
		while (value.length > 7000 && payload.controls.length > 1) {
			payload.controls.pop();
			value = JSON.stringify(payload);
		}
		var hash = JSON.stringify(payload.controls);
		var now = Date.now();
		var last = pageAgentRosterSent[safe] || {};
		if (last.hash === hash) { return; }
		if (last.at && (now - last.at) < 30000) { return; }
		pageAgentRosterSent[safe] = { hash: hash, at: now };
		var sent = settingSetter({ app: '__president', setting: 'guide_roster_' + safe, value: value });
		if (sent && typeof sent.fail === 'function') {
			sent.fail(function () {
				var cur = pageAgentRosterSent[safe];
				if (cur && cur.hash === hash) { delete pageAgentRosterSent[safe]; }
			});
		}
		else if (sent && typeof sent.catch === 'function') {
			sent.catch(function () { /* fire-and-forget: the next change retries */ });
		}
	}
	catch (e) { /* a roster is a convenience, never a reason to break the agent */ }
}

// The catalogue the Guide reads for an app-scoped associate: the app and window
// title, then the controls it may name. It stays empty unless the root is that
// app's own visible .wind - never the page body - so an automatic payload cannot
// enumerate the whole manager. Page mode and describe use pageAgentCatalogue on
// the window they already resolved.
function pageAgentControls(panel) {
	var empty = { app: '', title: '', controls: [] };
	var app = pageAgentApp(panel);
	if (!app) { return empty; }
	var root = pageAgentRoot(panel);
	if (!root || root === document.body) { return empty; }
	if (!$(root).hasClass('wind') || !$(root).is(':visible')) { return empty; }
	if (String($(root).attr('app') || '') !== String(app)) { return empty; }
	var catalogue = pageAgentCatalogue(root);
	pageAgentRememberRoster(app, catalogue.controls);
	return {
		app: app,
		title: catalogue.title || app,
		controls: catalogue.controls
	};
}

// Take a snapshot of what the person can see and touch, and write a stable key
// on each control so the guide can name it. Values are capped, and a password
// field never carries one.
function pageAgentSnapshot(panel) {
	var root = pageAgentRoot(panel);
	$(root).find('[data-page-agent-field]').removeAttr('data-page-agent-field');
	$(root).find('[data-page-agent-button]').removeAttr('data-page-agent-button');
	var fields = [], buttons = [];
	$(root).find('input, textarea, select, [contenteditable="true"], [contenteditable=""]').each(function () {
		if (fields.length >= 60) { return false; }
		var el = this;
		if (el.disabled) { return; }
		if ($(el).closest('.top_navbar').length) { return; }
		if ($(el).closest('.assistant_view').length) { return; }
		var kind = pageAgentKind(el);
		if (kind === 'hidden' || kind === 'button' || kind === 'submit' || kind === 'reset' || kind === 'image' || kind === 'file') { return; }
		if (kind === 'radio' || kind === 'checkbox') {
			if (!$(el).is(':visible') && !$(el).closest('label').length) { return; }
		}
		else if (!$(el).is(':visible')) { return; }
		var key = 'f' + (fields.length + 1);
		$(el).attr('data-page-agent-field', key);
		var f = { field: key, label: pageAgentLabel(el), type: kind };
		if (el.id) { f.id = String(el.id).slice(0, 80); }
		if (typeof el.className === 'string' && el.className.trim()) { f.class = el.className.trim().split(/\s+/).slice(0, 2).join(' ').slice(0, 80); }
		if (kind === 'select') {
			var options = [];
			$(el).find('option').each(function () {
				var t = $.trim($(this).text());
				if (t && options.indexOf(t) < 0) { options.push(t.slice(0, 60)); }
			});
			f.options = options.slice(0, 24);
			f.value = $.trim($(el).find('option:selected').text()).slice(0, 120);
		}
		else if (kind === 'checkbox' || kind === 'radio') {
			f.value = el.checked ? 'checked' : '';
		}
		else if (kind === 'password') {
			f.value = '';
			f.secret = 1;
		}
		else {
			var v = $(el).val();
			f.value = String(v == null ? '' : v).slice(0, 160);
		}
		if (el.readOnly) { f.readonly = 1; }
		fields.push(f);
	});
	var catalogue = pageAgentCatalogue(root);
	(catalogue.controls || []).forEach(function (c) {
		if (buttons.length >= 60) { return; }
		buttons.push({
			target: c.key,
			key: c.key,
			label: String(c.label || '').slice(0, 60),
			hint: String(c.hint || '').slice(0, 80),
			id: String(c.id || ''),
			name: String(c.name || ''),
			'class': String(c['class'] || ''),
			state: String(c.state || '')
		});
	});
	var snapshot = {
		app: pageAgentApp(panel),
		title: $.trim($(root).find('.name_text').first().text()) || pageAgentApp(panel),
		fields: fields,
		buttons: buttons
	};
	pageAgentRememberRoster(snapshot.app, fields.concat(buttons));
	return snapshot;
}

// A short spoken answer to "what's on my screen?": the window, its fields with
// the values a person can see, and its buttons. A secret field is named but its
// value is never spoken, and the whole answer stays to a couple of sentences.
function pageAgentScreenSummary(panel) {
	var snap = pageAgentSnapshot(panel);
	var title = $.trim(String(snap.title || '')) || 'this window';
	var fields = snap.fields || [];
	var buttons = snap.buttons || [];
	var named = [];
	fields.forEach(function (f) {
		if (named.length >= 6) { return; }
		var label = $.trim(String(f.label || '')) || f.field || 'a field';
		// a password is named, never read
		if (f.secret) { named.push(label + ' (hidden)'); return; }
		var value = $.trim(String(f.value == null ? '' : f.value)).slice(0, 60);
		named.push(value ? (label + ' is ' + value) : label);
	});
	var lead = 'You are on ' + title + '.';
	var body;
	if (fields.length) {
		var more = fields.length > named.length ? (' and ' + (fields.length - named.length) + ' more') : '';
		body = 'It has ' + fields.length + ' field' + (fields.length === 1 ? '' : 's') + ': ' + named.join(', ') + more + '.';
	}
	else {
		body = 'It has no fields to fill in.';
	}
	if (buttons.length) {
		var names = [];
		buttons.forEach(function (b) {
			if (names.length >= 6) { return; }
			names.push(($.trim(String(b.label || b.hint || '')) || 'a button').slice(0, 40));
		});
		var bmore = buttons.length > names.length ? (' and ' + (buttons.length - names.length) + ' more') : '';
		body += ' Buttons: ' + names.join(', ') + bmore + '.';
	}
	return $.trim(lead + ' ' + body);
}

function pageAgentEsc(name) {
	return String(name || '').replace(/["\\]/g, '\\$&');
}

function pageAgentFindField(root, name) {
	name = $.trim(String(name == null ? '' : name));
	if (!name) { return $(); }
	var hit = $(root).find('[data-page-agent-field="' + pageAgentEsc(name) + '"]').first();
	if (hit.length) { return hit; }
	// a key from an earlier snapshot (or a hand-written id/name): try the DOM's
	// own names before giving up
	if (/^[A-Za-z][\w:.-]*$/.test(name)) {
		// the id is handed to getElementById, not pasted into a selector: a real
		// id is an anchor, a selector would be a query the model could shape
		var by_id = document.getElementById(name);
		if (by_id && (root === by_id || $.contains(root, by_id)) && $(by_id).is('input, textarea, select, [contenteditable]')) { return $(by_id); }
		hit = $(root).find('[name="' + pageAgentEsc(name) + '"]').first();
		if (hit.length) { return hit; }
	}
	var want = name.toLowerCase();
	var found = $();
	$(root).find('input, textarea, select, [contenteditable="true"], [contenteditable=""]').each(function () {
		if (found.length) { return false; }
		if (pageAgentLabel(this).toLowerCase() === want) { found = $(this); }
	});
	return found;
}

function pageAgentFlash(el) {
	var $e = $(el);
	if (!$e.length) { return; }
	try { el.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); } catch (e) { el.scrollIntoView(); }
	var before = $e.css('outline');
	$e.css('outline', '2px solid #3aa757');
	setTimeout(function () { $e.css('outline', before); }, 1400);
}

// Put a value into one control the way a person would: the native setter so a
// framework observing the property sees it, then input and change so the app's
// own handlers run (JawnOS forms save from those).
function pageAgentSet(el, value) {
	var $e = $(el);
	var kind = pageAgentKind(el);
	value = (value == null) ? '' : String(value);
	// a password is never written by the agent, whatever the model asks
	if (kind === 'password') { return false; }
	if (kind === 'checkbox') {
		var on = /^(1|true|yes|on|checked)$/i.test($.trim(value));
		if ($e.prop('checked') !== on) { $e.prop('checked', on).trigger('change'); }
		return true;
	}
	if (kind === 'radio') {
		var want = $.trim(value).toLowerCase();
		if (!want || want === 'yes' || want === 'true' || want === 'on' || want === 'checked') {
			$e.prop('checked', true).trigger('change');
			return true;
		}
		if ((String(el.value || '').toLowerCase() === want) || (pageAgentLabel(el).toLowerCase() === want)) {
			$e.prop('checked', true).trigger('change');
			return true;
		}
		return false;
	}
	if (kind === 'select') {
		var target = $.trim(value).toLowerCase();
		var pick = null;
		$e.find('option').each(function () {
			if (pick) { return; }
			var v = String($(this).val() == null ? '' : $(this).val()).toLowerCase();
			var t = $.trim($(this).text()).toLowerCase();
			if (v === target || t === target) { pick = $(this); }
		});
		if (!pick && target) {
			$e.find('option').each(function () {
				if (pick) { return; }
				var t = $.trim($(this).text()).toLowerCase();
				if (t && t.indexOf(target) >= 0) { pick = $(this); }
			});
		}
		if (!pick) { return false; }
		$e.val(pick.val()).trigger('change');
		return true;
	}
	if (el.readOnly) { return false; }
	if (el.isContentEditable) {
		el.textContent = value;
		$e.trigger('input').trigger('change');
		return true;
	}
	var proto = (el.tagName === 'TEXTAREA') ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
	try {
		var setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
		setter.call(el, value);
	} catch (e) { el.value = value; }
	$e.trigger('input').trigger('change');
	return true;
}

// Resolve a model-supplied name against the closed control set. Match order is
// exact key, id, name, normalized hint/aria/title, normalized label/text, exact
// class token, and finally a unique normalized substring. A tier that yields
// any matches ends the search; a substring that fits two controls is no match.
function pageAgentFindControls(root, spec) {
	var infos = [];
	pageAgentControlElements(root, 60).forEach(function (el) { infos.push(pageAgentControlInfo(el)); });
	var is_obj = !!(spec && typeof spec === 'object');
	var raw = is_obj ? '' : String(spec == null ? '' : spec);
	var want_key = is_obj ? (spec.key != null ? String(spec.key) : '') : raw;
	var want_id = is_obj ? (spec.id != null ? String(spec.id) : '') : raw;
	var want_name = is_obj ? (spec.name != null ? String(spec.name) : '') : raw;
	var want_hint = is_obj ? (spec.hint != null ? String(spec.hint) : '') : raw;
	var want_label = is_obj ? (spec.label != null ? String(spec.label) : (spec.text != null ? String(spec.text) : '')) : raw;
	var want_class = is_obj ? (spec['class'] != null ? String(spec['class']) : '') : raw;
	var want_any = is_obj ? String(spec.text || spec.label || spec.hint || spec.id || spec.name || spec.key || spec['class'] || '') : raw;

	function out(list, match) {
		return list.map(function (i) {
			return {
				el: i.el,
				key: i.key,
				label: i.label,
				hint: i.hint,
				id: i.id,
				name: i.name,
				'class': i['class'],
				match: match
			};
		});
	}

	var hits;
	if (want_key) {
		hits = infos.filter(function (i) { return i.key && i.key === want_key; });
		if (hits.length) { return out(hits, 'key'); }
	}
	if (want_id) {
		hits = infos.filter(function (i) { return i.id && i.id === want_id; });
		if (hits.length) { return out(hits, 'id'); }
	}
	if (want_name) {
		hits = infos.filter(function (i) { return i.name && i.name === want_name; });
		if (hits.length) { return out(hits, 'name'); }
	}
	if (want_hint) {
		var wanted_hint = pageAgentNorm(want_hint);
		hits = infos.filter(function (i) { return pageAgentNorm(i.hint) === wanted_hint; });
		if (hits.length) { return out(hits, 'hint'); }
	}
	if (want_label) {
		var wanted_label = pageAgentNorm(want_label);
		hits = infos.filter(function (i) { return pageAgentNorm(i.label) === wanted_label; });
		if (hits.length) { return out(hits, 'label'); }
	}
	if (want_class) {
		hits = infos.filter(function (i) { return i.tokens.indexOf(want_class) >= 0; });
		if (hits.length) { return out(hits, 'class'); }
	}
	var needle = pageAgentNorm(want_any);
	if (needle) {
		hits = infos.filter(function (i) {
			var haystack = pageAgentNorm([i.key, i.id, i.name, i.hint, i.label, i['class']].join(' '));
			return haystack.indexOf(needle) >= 0;
		});
		// a substring is only a match when it names exactly one control
		if (hits.length === 1) { return out(hits, 'text'); }
	}
	return [];
}

// Resolve one control and say whether the name was ambiguous. An exact key, id
// or name settles even a duplicate; a label/hint/class/substring that fits more
// than one does not, and el is left null so no caller can press the first one.
function pageAgentResolve(root, spec) {
	var matches = pageAgentFindControls(root, spec);
	var exact = matches.length > 0 && (matches[0].match === 'key' || matches[0].match === 'id' || matches[0].match === 'name');
	return {
		el: (matches.length && !(matches.length > 1 && !exact)) ? matches[0].el : null,
		match: matches.length ? matches[0].match : '',
		matches: matches,
		ambiguous: matches.length > 1 && !exact
	};
}

// Compatibility wrapper for old callers: a single jQuery element, or $() when
// the name is missing, unknown or ambiguous.
function pageAgentFindButton(root, name) {
	var hit = pageAgentResolve(root, name);
	return (hit && hit.el && !hit.ambiguous) ? $(hit.el) : $();
}

// What an element says about itself as one string, for equals/not_equals and
// for a read with no attribute. A form control gives its value; a control gives
// its own enabled/aria state; anything else gives its text.
function pageAgentReadable(el) {
	if (!el) { return ''; }
	var $e = $(el);
	var kind = pageAgentKind(el);
	if (kind === 'checkbox' || kind === 'radio') { return el.checked ? 'checked' : ''; }
	if ($e.is('input, textarea, select, [contenteditable="true"], [contenteditable=""]')) {
		return String($e.val() == null ? '' : $e.val());
	}
	var v = $e.attr('enabled');
	if (v != null && v !== '') { return String(v); }
	v = $e.attr('aria-pressed');
	if (v != null && v !== '') { return String(v); }
	v = $e.attr('aria-expanded');
	if (v != null && v !== '') { return String(v); }
	var state = pageAgentControlState(el);
	if (state) { return state; }
	return $.trim($e.text());
}

function pageAgentFieldValue(el) {
	if (!el) { return ''; }
	var kind = pageAgentKind(el);
	if (kind === 'checkbox' || kind === 'radio') { return el.checked ? 'checked' : ''; }
	if ($(el).is('input, textarea, select, [contenteditable="true"], [contenteditable=""]')) {
		return String($(el).val() == null ? '' : $(el).val());
	}
	return '';
}

// Check only the facts the guide named. `target` may be another element in the
// same window (Music's theatre mode lives on #video while the button is
// #music_list_view); `attr` reads that element's attribute, and every other key
// is compared against it. changed is left undefined when nothing was checked.
function pageAgentExpect(root, spec, el) {
	spec = (spec && typeof spec === 'object') ? spec : {};
	var target = el || null;
	if (spec.target != null && spec.target !== '') {
		var target_name = (typeof spec.target === 'string') ? spec.target : pageAgentSpecName(spec.target);
		var field_target = pageAgentFindField(root, target_name);
		if (field_target.length) { target = field_target[0]; }
		else {
			var by_id = pageAgentFindById(root, target_name);
			if (by_id) { target = by_id; }
			else {
				var found = pageAgentResolve(root, spec.target);
				target = (found && found.el) ? found.el : null;
			}
		}
	}
	var has_attr = (spec.attr != null && spec.attr !== '');
	var actual = '';
	if (target) {
		if (has_attr) {
			var attr = $(target).attr(String(spec.attr));
			actual = (attr == null) ? '' : String(attr);
		}
		else { actual = pageAgentReadable(target); }
	}
	var ok = true, checked = false;
	if (spec.exists !== undefined) {
		checked = true;
		if (!!spec.exists !== !!target) { ok = false; }
	}
	if (spec.equals !== undefined) {
		checked = true;
		if (actual !== String(spec.equals)) { ok = false; }
	}
	if (spec.not_equals !== undefined) {
		checked = true;
		if (actual === String(spec.not_equals)) { ok = false; }
	}
	if (spec.value !== undefined) {
		checked = true;
		if (pageAgentFieldValue(target) !== String(spec.value)) { ok = false; }
	}
	var text_value = target ? (has_attr ? actual : $.trim($(target).text())) : '';
	if (spec.text !== undefined) {
		checked = true;
		if (pageAgentNorm(text_value) !== pageAgentNorm(spec.text)) { ok = false; }
	}
	if (spec.contains !== undefined) {
		checked = true;
		if (pageAgentNorm(text_value).indexOf(pageAgentNorm(spec.contains)) < 0) { ok = false; }
	}
	if (spec['class'] !== undefined) {
		checked = true;
		if (!target || !$(target).hasClass(String(spec['class']))) { ok = false; }
	}
	return { ok: checked ? ok : true, changed: checked ? ok : undefined, actual: actual };
}

// The small before/after signature used when the guide gave no explicit
// expectation. A click that changes none of these leaves changed undefined.
function pageAgentSignature(el) {
	if (!el) { return ''; }
	var $e = $(el);
	return [
		pageAgentControlClass(el),
		(el && el.disabled) ? 'disabled' : '',
		(el && typeof el.checked === 'boolean' && el.checked) ? 'checked' : '',
		pageAgentReadable(el),
		$.trim($e.text()),
		String($e.attr('aria-pressed') || ''),
		String($e.attr('aria-expanded') || '')
	].join('|');
}

function pageAgentExpectDescribe(spec, actual) {
	spec = spec || {};
	if (spec.attr != null && spec.attr !== '') { return String(spec.attr) + '=' + actual; }
	if (spec.value !== undefined) { return 'value=' + actual; }
	if (spec['class'] !== undefined) { return 'class ' + spec['class']; }
	if (spec.exists !== undefined) { return spec.exists ? 'now present' : 'now absent'; }
	if (spec.text !== undefined) { return 'text "' + actual + '"'; }
	if (spec.contains !== undefined) { return 'contains "' + spec.contains + '"'; }
	if (spec.equals !== undefined) { return String(actual); }
	if (spec.not_equals !== undefined) { return 'not "' + spec.not_equals + '"'; }
	return String(actual);
}

function pageAgentExpectMiss(spec, actual) {
	spec = spec || {};
	if (spec.attr != null && spec.attr !== '') { return String(spec.attr) + ' is still ' + (actual === '' ? 'empty' : actual); }
	if (spec.value !== undefined) { return 'the value is still "' + actual + '"'; }
	if (spec['class'] !== undefined) { return 'it does not have class ' + spec['class']; }
	if (spec.exists !== undefined) { return spec.exists ? 'it is still missing' : 'it is still there'; }
	if (spec.text !== undefined) { return 'its text is still "' + actual + '"'; }
	if (spec.contains !== undefined) { return 'it does not contain "' + spec.contains + '"'; }
	if (spec.equals !== undefined) { return 'it is still "' + actual + '", not "' + spec.equals + '"'; }
	if (spec.not_equals !== undefined) { return 'it is still "' + actual + '"'; }
	return 'it did not change';
}

function pageAgentControlName(info) {
	return String((info && (info.label || info.hint || info.id || info.name || info.key)) || 'a control');
}

function pageAgentCandidateBrief(match) {
	return (match.key ? (match.key + ' ') : '') + '"' + pageAgentControlName(match) + '"';
}

function pageAgentCandidateList(matches) {
	return (matches || []).map(pageAgentCandidateBrief).join(', ');
}

function pageAgentSpecName(spec) {
	if (spec && typeof spec === 'object') {
		return String(spec.label || spec.text || spec.hint || spec.id || spec.name || spec.key || spec['class'] || '');
	}
	return String(spec == null ? '' : spec);
}

function pageAgentAmbiguousText(spec, matches) {
	return 'Found ' + matches.length + ' control' + (matches.length === 1 ? '' : 's')
		+ ' called "' + pageAgentSpecName(spec) + '": ' + pageAgentCandidateList(matches) + '. Which one?';
}

// The name a mutating action was given, as a spec the resolver understands.
// `target` and `field` are the old strings; a key, id, name, hint, label, text
// or class token is the wider form.
function pageAgentActionSpec(a) {
	a = a || {};
	if (a.target && typeof a.target === 'object') { return a.target; }
	if (a.target != null && a.target !== '') { return String(a.target); }
	if (a.field != null && a.field !== '') { return String(a.field); }
	if (a.label != null && a.label !== '') { return { label: String(a.label), text: a.text }; }
	if (a.text != null && a.text !== '') { return { text: String(a.text) }; }
	if (a.hint != null && a.hint !== '') { return { hint: String(a.hint) }; }
	if (a.id != null && a.id !== '') { return { id: String(a.id) }; }
	if (a.name != null && a.name !== '') { return { name: String(a.name) }; }
	if (a.key != null && a.key !== '') { return { key: String(a.key) }; }
	if (a['class'] != null && a['class'] !== '') { return { 'class': String(a['class']) }; }
	return '';
}

// A real id is an anchor, not a selector: getElementById, then a containment
// check against the window the Guide is working on. It lets read and expect
// reach an element that is not itself a control (Music's #video).
function pageAgentFindById(root, name) {
	name = $.trim(String(name == null ? '' : name));
	if (!name || !/^[A-Za-z][\w:.-]*$/.test(name)) { return null; }
	var el = document.getElementById(name);
	if (!el) { return null; }
	if (root && root !== document && el !== root && !$.contains(root, el)) { return null; }
	return el;
}

// A reading the page marked with data-reading is addressable by name even when it
// is a bare table cell with no id or class. The Guide learns this name; it is the
// app's stable handle, not the value that changes with the week.
// A learned reading may carry an ordinal (`name#2`) when the page shows the
// same data-reading more than once. The suffix is the element's 1-based place
// among the exact-name matches, in document order.
function pageAgentReadingOrdinal(name) {
	var m = /^(.*)#(\d+)$/.exec(String(name == null ? '' : name));
	return m ? { base: m[1], n: parseInt(m[2], 10) } : null;
}

// Every element on this root whose data-reading is exactly the base name.
function pageAgentFindReadings(root, name) {
	var ordinal = pageAgentReadingOrdinal(name);
	var base = ordinal ? ordinal.base : $.trim(String(name == null ? '' : name));
	if (!base) { return []; }
	var hits = [];
	$(root || document).find('[data-reading]').each(function () {
		if (this.getAttribute('data-reading') === base) { hits.push(this); }
	});
	return hits;
}

function pageAgentFindReading(root, name) {
	var hits = pageAgentFindReadings(root, name);
	if (!hits.length) { return null; }
	var ordinal = pageAgentReadingOrdinal(name);
	return ordinal ? (hits[ordinal.n - 1] || null) : hits[0];
}

// The stable name the page gives this element, for a learned read: its
// data-reading first, then a real id. '' when it offers neither, so a drop that
// cannot be re-found is refused rather than stored as a guess.
function pageAgentReadingName(el) {
	if (!el || el.nodeType !== 1) { return ''; }
	var reading = String($(el).attr('data-reading') || '');
	if (reading) {
		// A name the page reuses gets an ordinal, so the learned read points at
		// this element rather than the first one with that name.
		var root = $(el).closest('.wind')[0] || document;
		var hits = pageAgentFindReadings(root, reading);
		if (hits.length > 1) {
			for (var i = 0; i < hits.length; i++) {
				if (hits[i] === el) { return reading + '#' + (i + 1); }
			}
			return reading + '#1';
		}
		return reading;
	}
	var id = String($(el).attr('id') || '');
	if (id && /^[A-Za-z][\w:.-]*$/.test(id)) { return id; }
	return '';
}

// A field first, then a reading, then a real id, then a control: read and select
// may address either a field or a control, and read may name an element that is
// neither.
function pageAgentFindAny(root, a) {
	var spec = pageAgentActionSpec(a);
	var name = (typeof spec === 'string') ? spec : pageAgentSpecName(spec);
	var field = pageAgentFindField(root, name);
	if (field.length) { return field[0]; }
	var reading = pageAgentFindReading(root, name);
	if (reading) { return reading; }
	var by_id = pageAgentFindById(root, name);
	if (by_id) { return by_id; }
	var hit = pageAgentResolve(root, spec || '');
	return (hit && hit.el) ? hit.el : null;
}

function pageAgentModSet(mods) {
	var set = {};
	(mods || []).forEach(function (m) { set[String(m).toLowerCase()] = true; });
	return set;
}

function pageAgentKeyInfo(key) {
	var name = String(key == null ? '' : key);
	var lower = name.toLowerCase();
	if (lower === 'space' || lower === ' ') { return { key: ' ', code: 'Space', keyCode: 32 }; }
	if (lower === 'enter' || lower === 'return') { return { key: 'Enter', code: 'Enter', keyCode: 13 }; }
	if (lower === 'escape' || lower === 'esc') { return { key: 'Escape', code: 'Escape', keyCode: 27 }; }
	if (lower === 'tab') { return { key: 'Tab', code: 'Tab', keyCode: 9 }; }
	if (lower === 'backspace') { return { key: 'Backspace', code: 'Backspace', keyCode: 8 }; }
	if (lower === 'delete' || lower === 'del') { return { key: 'Delete', code: 'Delete', keyCode: 46 }; }
	if (lower === 'arrowleft' || lower === 'left') { return { key: 'ArrowLeft', code: 'ArrowLeft', keyCode: 37 }; }
	if (lower === 'arrowup' || lower === 'up') { return { key: 'ArrowUp', code: 'ArrowUp', keyCode: 38 }; }
	if (lower === 'arrowright' || lower === 'right') { return { key: 'ArrowRight', code: 'ArrowRight', keyCode: 39 }; }
	if (lower === 'arrowdown' || lower === 'down') { return { key: 'ArrowDown', code: 'ArrowDown', keyCode: 40 }; }
	if (lower === 'home') { return { key: 'Home', code: 'Home', keyCode: 36 }; }
	if (lower === 'end') { return { key: 'End', code: 'End', keyCode: 35 }; }
	if (lower === 'pageup') { return { key: 'PageUp', code: 'PageUp', keyCode: 33 }; }
	if (lower === 'pagedown') { return { key: 'PageDown', code: 'PageDown', keyCode: 34 }; }
	if (name.length === 1) {
		var code = /^[a-z]$/i.test(name) ? ('Key' + name.toUpperCase())
			: (/^[0-9]$/.test(name) ? ('Digit' + name) : '');
		return { key: name, code: code, keyCode: name.toUpperCase().charCodeAt(0) };
	}
	return { key: name, code: name, keyCode: 0 };
}

function pageAgentDispatchKey(destination, keyName, mods) {
	var info = pageAgentKeyInfo(keyName);
	var mod = pageAgentModSet(mods);
	var options = {
		key: info.key,
		code: info.code,
		keyCode: info.keyCode,
		which: info.keyCode,
		bubbles: true,
		cancelable: true,
		shiftKey: !!mod.shift,
		ctrlKey: !!(mod.ctrl || mod.control),
		altKey: !!mod.alt,
		metaKey: !!(mod.meta || mod.cmd || mod.command)
	};
	['keydown', 'keypress', 'keyup'].forEach(function (type) {
		var event;
		try { event = new KeyboardEvent(type, options); }
		catch (e) {
			event = document.createEvent('KeyboardEvent');
			event.initKeyboardEvent(type, true, true, window, info.key, 0, options.ctrlKey, options.altKey, options.shiftKey, options.metaKey);
		}
		// keyCode and which are legacy read-only fields; define them so apps that
		// still switch on them see the key Qt/Chromium would have sent
		try { Object.defineProperty(event, 'keyCode', { get: function () { return info.keyCode; } }); } catch (e2) { /* fixed by the browser */ }
		try { Object.defineProperty(event, 'which', { get: function () { return info.keyCode; } }); } catch (e3) { /* fixed by the browser */ }
		destination.dispatchEvent(event);
	});
}

function pageAgentKeyDestination(root, scope) {
	var active = document.activeElement;
	if (active && active !== document.body && root
		&& (root === active || $.contains(root, active))) { return active; }
	if (String(scope || '').toLowerCase() === 'document') { return document; }
	return root || document;
}

function pageAgentSubmitControl(el) {
	if (!el) { return false; }
	var tag = String(el.tagName || '').toUpperCase();
	if (tag === 'INPUT' || tag === 'BUTTON') { return String(el.type || '').toLowerCase() === 'submit'; }
	return false;
}

var PAGE_AGENT_DESTRUCTIVE = /\b(send|pay|buy|purchase|checkout|transfer|withdraw|donate|subscribe|delete|remove|wipe|format|shutdown|reboot|unlock|log out|logout|sign out)\b/i;

function pageAgentDestructive(el, info) {
	if (!info) { info = pageAgentControlInfo(el); }
	return PAGE_AGENT_DESTRUCTIVE.test([info.label, info.hint, info.id, info.name].join(' '));
}

function pageAgentDestructiveText(name) {
	return 'I will not press "' + name + '" - sending, paying, deleting and the rest of that list are not mine to do. I can fill the form, or press its save button instead.';
}

function pageAgentReport(cb, observation, friendly, result) {
	if (typeof cb !== 'function') { return; }
	var r = result || {};
	cb(observation, friendly || '', {
		ok: !!r.ok,
		changed: r.changed,
		ambiguous: !!r.ambiguous,
		candidates: r.candidates || []
	});
}

// Run a gesture's steps in order through pageAgentDo, one every 250 ms. A step
// with no app of its own runs on the gesture's app. The run stops at the first
// failed or ambiguous step, so a half-done gesture cannot spill into a window it
// never reached, and reports every observation it gathered.
function pageAgentRunSteps(a, cb, panel) {
	var steps = (a && $.isArray(a.steps)) ? a.steps : [];
	var observations = [];
	var ok = true;
	var changed = false;
	var at = 0;
	var app = (a && a.app) ? a.app : '';

	function report() {
		pageAgentReport(cb, observations.length ? observations.join(' ') : 'I did not have a step to run.', '', {
			ok: ok,
			changed: changed ? true : undefined
		});
	}

	function next() {
		if (at >= steps.length) { report(); return; }
		var step = steps[at++];
		if (!step || typeof step !== 'object') { next(); return; }
		var one = $.extend({}, step);
		// a step carrying its own steps is not a nested gesture: this run owns the
		// sequence, so its steps are dropped rather than replayed recursively
		delete one.steps;
		if (!one.app && app) { one.app = app; }
		pageAgentDo(one, function (observation, friendly, result) {
			if (observation) { observations.push(String(observation)); }
			var r = result || {};
			if (r.changed) { changed = true; }
			if (!r.ok || r.ambiguous) {
				ok = false;
				report();
				return;
			}
			setTimeout(next, 250);
		}, panel);
	}

	next();
}

// Execute one page action and report back through cb(observation, friendly,
// result). The result is { ok, changed, ambiguous, candidates }: friendly is set
// only for a direct read answer, and changed is left undefined when the action
// could not be observed to alter anything. The caller names the panel its turn
// belongs to; only an old caller that passes nothing falls back to the last
// panel that ran a turn.
function pageAgentDo(a, cb, panelArg) {
	a = a || {};
	// A multi-step gesture is a sequence, not one action: replay it and return
	// before any single-action branch reads it.
	if ($.isArray(a.steps)) { pageAgentRunSteps(a, cb, panelArg); return; }
	var panel = (typeof panelArg === 'undefined') ? jawnos_page_agent_panel : panelArg;
	var root = pageAgentRoot(panel);
	// A console-run gesture names its own app, so target that app's window even
	// when another window is in front.
	if (a.app) {
		var app_root = pageAgentRootForApp(a.app);
		if (app_root) { root = app_root; }
	}
	var op = String(a.do || a.operation || 'read').toLowerCase();

	// describe / list: the controls, and the fields too when page mode is on
	if (op === 'describe' || op === 'list') {
		var catalogue = pageAgentCatalogue(root);
		var controls = (catalogue.controls || []).map(function (c) {
			return c.key + ' "' + pageAgentControlName(c) + '"' + (c.state ? (' [' + c.state + ']') : '');
		});
		var desc = controls.length ? ('Controls: ' + controls.join('; ') + '.') : 'There are no controls on this window.';
		if (pageAgentMode(panel)) {
			var snap = pageAgentSnapshot(panel);
			var fields = (snap.fields || []).map(function (f) {
				return f.field + ' "' + f.label + '"' + (f.value ? (' = "' + f.value + '"') : '');
			});
			if (fields.length) { desc += ' Fields: ' + fields.join('; ') + '.'; }
		}
		pageAgentReport(cb, desc, '', { ok: true });
		return;
	}

	// press / click: resolve once, refuse ambiguity, destructive names and
	// disabled controls, then verify the page really changed
	if (op === 'press' || op === 'click') {
		var spec = pageAgentActionSpec(a);
		if (!spec) {
			pageAgentReport(cb, 'I need a control to press on this window.', '', { ok: false });
			return;
		}
		var hit = pageAgentResolve(root, spec);
		if (hit.ambiguous) {
			pageAgentReport(cb, pageAgentAmbiguousText(spec, hit.matches), '', {
				ok: false, ambiguous: true, candidates: hit.matches
			});
			return;
		}
		if (!hit.el) {
			pageAgentReport(cb, 'I could not find a control called "' + pageAgentSpecName(spec) + '" on this window.', '', { ok: false });
			return;
		}
		var el = hit.el;
		var info = pageAgentControlInfo(el);
		var name = pageAgentControlName(info);
		if (el.disabled || pageAgentControlState(el) === 'disabled') {
			pageAgentReport(cb, '"' + name + '" is disabled, so I will not press it.', '', { ok: false });
			return;
		}
		if (pageAgentDestructive(el, info)) {
			pageAgentReport(cb, pageAgentDestructiveText(name), '', { ok: false });
			return;
		}
		var before = pageAgentSignature(el);
		try { $(el).trigger('click'); }
		catch (e) {
			pageAgentReport(cb, 'I found "' + name + '" but it would not take a press.', '', { ok: false });
			return;
		}
		setTimeout(function () {
			var suffix = info.id ? (' (#' + info.id + ')') : '';
			if (a.expect && typeof a.expect === 'object') {
				var done = pageAgentExpect(root, a.expect, el);
				var line = done.ok
					? ('Pressed "' + name + '"' + suffix + '. Changed: ' + pageAgentExpectDescribe(a.expect, done.actual) + '.')
					: ('Pressed "' + name + '" but ' + pageAgentExpectMiss(a.expect, done.actual) + '.');
				pageAgentReport(cb, line, '', { ok: !!done.ok, changed: done.ok });
			}
			else {
				var changed = pageAgentSignature(el) !== before;
				pageAgentReport(cb, 'Pressed "' + name + '"' + suffix + '.' + (changed ? ' Changed.' : ''), '', { ok: true, changed: changed ? true : undefined });
			}
		}, 250);
		return;
	}

	// key: a keyboard shortcut, sent to the resolved control, the active element
	// inside the window, or the window/document itself
	if (op === 'key') {
		var key_name = String(a.key || a.name || '');
		if (!key_name) {
			pageAgentReport(cb, 'I need a key to press.', '', { ok: false });
			return;
		}
		var mods = $.isArray(a.mods) ? a.mods : [];
		var mod_set = pageAgentModSet(mods);
		if ((mod_set.ctrl || mod_set.control || mod_set.alt || mod_set.meta || mod_set.cmd || mod_set.command) && !a.confirmed) {
			pageAgentReport(cb, 'Pressing "' + key_name + '" with ctrl, alt or meta changes the machine rather than the page; I need a confirmation before I send it.', '', { ok: false });
			return;
		}
		if (/^(delete|del|backspace)$/i.test(key_name) && !a.confirmed) {
			pageAgentReport(cb, 'Deleting with "' + key_name + '" needs a confirmation before I send it.', '', { ok: false });
			return;
		}
		var key_target = null;
		if (a.target != null && a.target !== '') {
			var key_hit = pageAgentResolve(root, a.target);
			if (key_hit.ambiguous) {
				pageAgentReport(cb, pageAgentAmbiguousText(a.target, key_hit.matches), '', { ok: false, ambiguous: true, candidates: key_hit.matches });
				return;
			}
			key_target = key_hit.el || null;
			if (!key_target) {
				pageAgentReport(cb, 'I could not find a control called "' + pageAgentSpecName(a.target) + '" to send "' + key_name + '" to.', '', { ok: false });
				return;
			}
		}
		if (/^enter$/i.test(key_name) && key_target && pageAgentSubmitControl(key_target) && pageAgentDestructive(key_target)) {
			pageAgentReport(cb, pageAgentDestructiveText(pageAgentControlName(pageAgentControlInfo(key_target))), '', { ok: false });
			return;
		}
		var destination = key_target || pageAgentKeyDestination(root, a.scope);
		var acted = key_target || ((destination && destination.nodeType === 1) ? destination : root);
		var before_key = pageAgentSignature(acted);
		try { pageAgentDispatchKey(destination, key_name, mods); }
		catch (e2) {
			pageAgentReport(cb, 'I could not send "' + key_name + '" to this window.', '', { ok: false });
			return;
		}
		setTimeout(function () {
			if (a.expect && typeof a.expect === 'object') {
				var done_key = pageAgentExpect(root, a.expect, acted);
				var key_line = done_key.ok
					? ('Pressed the "' + key_name + '" key. Changed: ' + pageAgentExpectDescribe(a.expect, done_key.actual) + '.')
					: ('Pressed the "' + key_name + '" key but ' + pageAgentExpectMiss(a.expect, done_key.actual) + '.');
				pageAgentReport(cb, key_line, '', { ok: !!done_key.ok, changed: done_key.ok });
			}
			else {
				var changed_key = pageAgentSignature(acted) !== before_key;
				pageAgentReport(cb, 'Pressed the "' + key_name + '" key.' + (changed_key ? ' Changed.' : ''), '', { ok: true, changed: changed_key ? true : undefined });
			}
		}, 150);
		return;
	}

	// read / get: one element (an attribute or its state) or every field
	if (op === 'read' || op === 'get') {
		var want = a.target || a.field || a.label || '';
		if (want) {
			// A bare data-reading shared by more than one element is not a name:
			// refuse it rather than reading the first. A learned reading stores
			// `name#N` when the drop saw a repeat, so that one still resolves.
			var field_try = pageAgentFindField(root, want);
			var reading_hits = field_try.length ? [] : pageAgentFindReadings(root, want);
			if (reading_hits.length > 1 && !pageAgentReadingOrdinal(want)) {
				pageAgentReport(cb, 'That name is on more than one element on this window, so I will not guess which one.', '', { ok: false, ambiguous: true });
				return;
			}
			var el_read = field_try.length ? field_try[0] : pageAgentFindAny(root, a);
			if (!el_read) { pageAgentReport(cb, 'I could not find that on this window.', '', { ok: false }); return; }
			var read_info = pageAgentControlInfo(el_read);
			if (a.attr) {
				var attr_val = $(el_read).attr(String(a.attr));
				attr_val = (attr_val == null) ? '' : String(attr_val);
				var line_read = '"' + pageAgentControlName(read_info) + '" ' + a.attr + ' is "' + attr_val + '".';
				pageAgentReport(cb, line_read, line_read, { ok: true });
				return;
			}
			var read_kind = pageAgentKind(el_read);
			var v = read_kind === 'select' ? $.trim($(el_read).find('option:selected').text()) : pageAgentReadable(el_read);
			var label_read = pageAgentLabel(el_read) || pageAgentControlName(read_info);
			var read_line = '"' + label_read + '" is "' + v + '".';
			pageAgentReport(cb, read_line, read_line, { ok: true });
			return;
		}
		var snap2 = pageAgentSnapshot(panel);
		var field_lines = (snap2.fields || []).map(function (f) { return f.label + ' (' + f.field + ') = "' + f.value + '"'; });
		var no_fields = field_lines.length ? ('The page has: ' + field_lines.join('; ') + '.') : 'There are no fields on this page.';
		pageAgentReport(cb, no_fields, no_fields, { ok: true });
		return;
	}

	// fill / type: unchanged form behaviour, plus verification
	if (op === 'fill' || op === 'type') {
		var list = a.fields;
		if (list && typeof list === 'object' && !$.isArray(list)) {
			var map = [];
			Object.keys(list).forEach(function (k) { map.push({ field: k, value: list[k] }); });
			list = map;
		}
		if (!$.isArray(list)) {
			list = [];
			if (a.field != null || a.target != null) { list.push({ field: a.field || a.target, value: a.value }); }
		}
		var filled = [], missed = [];
		var last_el = null, last_before = '';
		list.forEach(function (row) {
			if (!row || typeof row !== 'object') { return; }
			var name = row.field || row.target || row.label || row.name || '';
			var el = pageAgentFindField(root, name);
			if (!el.length) { missed.push(name); return; }
			if (el[0].readOnly) { missed.push(name + ' (read only)'); return; }
			var before_fill = pageAgentSignature(el[0]);
			if (pageAgentSet(el[0], row.value)) {
				pageAgentFlash(el[0]);
				filled.push(pageAgentLabel(el[0]) || name);
				last_el = el[0];
				last_before = before_fill;
			}
			else { missed.push(name); }
		});
		var obs = '';
		if (filled.length) { obs += 'Filled ' + filled.length + ' field' + (filled.length === 1 ? '' : 's') + ': ' + filled.join(', ') + '.'; }
		if (missed.length) { obs += (obs ? ' ' : '') + 'I could not fill: ' + missed.join(', ') + '.'; }
		if (!obs) { obs = 'I did not have a field to fill there.'; }
		var fill_ok = filled.length > 0;
		var fill_changed;
		if (a.expect && typeof a.expect === 'object') {
			var done_fill = pageAgentExpect(root, a.expect, last_el);
			fill_changed = done_fill.ok;
			fill_ok = fill_ok && done_fill.ok;
			obs += done_fill.ok
				? (' Changed: ' + pageAgentExpectDescribe(a.expect, done_fill.actual) + '.')
				: (' But ' + pageAgentExpectMiss(a.expect, done_fill.actual) + '.');
		}
		else if (last_el) {
			fill_changed = (pageAgentSignature(last_el) !== last_before) ? true : undefined;
		}
		pageAgentReport(cb, obs, '', { ok: fill_ok, changed: fill_changed });
		return;
	}

	// select: a field or control gets a value the way a person sets it
	if (op === 'select') {
		var sel_el = pageAgentFindAny(root, a);
		if (!sel_el) {
			pageAgentReport(cb, 'I could not find that control or field on this window.', '', { ok: false });
			return;
		}
		var sel_name = pageAgentLabel(sel_el) || pageAgentControlName(pageAgentControlInfo(sel_el));
		var value = (a.value == null) ? '' : String(a.value);
		var sel_before = pageAgentSignature(sel_el);
		if (!pageAgentSet(sel_el, value)) {
			pageAgentReport(cb, 'I could not select "' + value + '" in "' + sel_name + '".', '', { ok: false });
			return;
		}
		pageAgentFlash(sel_el);
		var sel_obs = 'Selected "' + value + '" in "' + sel_name + '".';
		var sel_ok = true, sel_changed;
		if (a.expect && typeof a.expect === 'object') {
			var done_sel = pageAgentExpect(root, a.expect, sel_el);
			sel_ok = done_sel.ok;
			sel_changed = done_sel.ok;
			sel_obs = done_sel.ok
				? (sel_obs + ' Changed: ' + pageAgentExpectDescribe(a.expect, done_sel.actual) + '.')
				: ('Selected "' + value + '" in "' + sel_name + '" but ' + pageAgentExpectMiss(a.expect, done_sel.actual) + '.');
		}
		else {
			var sel_diff = pageAgentSignature(sel_el) !== sel_before;
			sel_changed = sel_diff ? true : undefined;
			if (sel_diff) { sel_obs += ' Changed.'; }
		}
		pageAgentReport(cb, sel_obs, '', { ok: sel_ok, changed: sel_changed });
		return;
	}

	// focus
	if (op === 'focus') {
		var focus_spec = pageAgentActionSpec(a);
		var focus_hit = pageAgentResolve(root, focus_spec || '');
		if (focus_hit.ambiguous) {
			pageAgentReport(cb, pageAgentAmbiguousText(focus_spec, focus_hit.matches), '', { ok: false, ambiguous: true, candidates: focus_hit.matches });
			return;
		}
		if (!focus_hit.el) {
			pageAgentReport(cb, 'I could not find a control to focus on this window.', '', { ok: false });
			return;
		}
		try { focus_hit.el.focus(); }
		catch (e3) {
			pageAgentReport(cb, 'I found it but it would not take focus.', '', { ok: false });
			return;
		}
		pageAgentReport(cb, 'Focused "' + pageAgentControlName(pageAgentControlInfo(focus_hit.el)) + '".', '', { ok: true });
		return;
	}

	// hover
	if (op === 'hover') {
		var hover_spec = pageAgentActionSpec(a);
		var hover_hit = pageAgentResolve(root, hover_spec || '');
		if (hover_hit.ambiguous) {
			pageAgentReport(cb, pageAgentAmbiguousText(hover_spec, hover_hit.matches), '', { ok: false, ambiguous: true, candidates: hover_hit.matches });
			return;
		}
		if (!hover_hit.el) {
			pageAgentReport(cb, 'I could not find a control to hover on this window.', '', { ok: false });
			return;
		}
		var hover_el = hover_hit.el;
		try { hover_el.dispatchEvent(new MouseEvent('mouseover', { bubbles: true, cancelable: true, view: window })); }
		catch (e4) { $(hover_el).trigger('mouseover'); }
		try { hover_el.dispatchEvent(new MouseEvent('mouseenter', { bubbles: false, cancelable: true, view: window })); }
		catch (e5) { $(hover_el).trigger('mouseenter'); }
		pageAgentReport(cb, 'Hovered "' + pageAgentControlName(pageAgentControlInfo(hover_el)) + '".', '', { ok: true });
		return;
	}

	// scroll: a named control, or the window itself
	if (op === 'scroll') {
		var scroll_el = root;
		var scroll_spec = pageAgentActionSpec(a);
		if (scroll_spec) {
			var scroll_hit = pageAgentResolve(root, scroll_spec);
			if (scroll_hit.ambiguous) {
				pageAgentReport(cb, pageAgentAmbiguousText(scroll_spec, scroll_hit.matches), '', { ok: false, ambiguous: true, candidates: scroll_hit.matches });
				return;
			}
			if (!scroll_hit.el) {
				pageAgentReport(cb, 'I could not find a control to scroll to on this window.', '', { ok: false });
				return;
			}
			scroll_el = scroll_hit.el;
		}
		if (scroll_el) {
			try { scroll_el.scrollIntoView({ block: 'center' }); }
			catch (e6) { try { scroll_el.scrollIntoView(); } catch (e7) { /* nothing to scroll */ } }
		}
		pageAgentReport(cb, scroll_spec ? ('Scrolled to "' + pageAgentControlName(pageAgentControlInfo(scroll_el)) + '".') : 'Scrolled this window.', '', { ok: true });
		return;
	}

	// an action word outside the vocabulary is refused, not passed to the page
	pageAgentReport(cb, 'I do not know how to "' + op + '" on this page. I can describe, read, press, key, fill, select, focus, hover or scroll.', '', { ok: false });
}

// ---- training: watch the person do a task once ----------------------------
// Press Watch me: a yellow border frames the screen, the person does the task
// once, then presses Done. The presses, keys and field changes are collected in
// order and posted to /manager/help/train as a multi-step gesture the person
// approves in QA. A password, a card field or anything named like a secret is
// never recorded.
var jawnos_page_agent_training = null;

var PAGE_AGENT_TRAIN_SECRET = /password|passwd|secret|token|credential|pin/i;

// A field's stable name for replay: its id, then its name, hint, label or first
// class token. pageAgentFindField understands all but the class, which is the
// last readable thing a bare field offers.
function pageAgentTrainAnchor(el) {
	var $e = $(el);
	var anchor = '';
	var id = String($e.attr('id') || '');
	var name = String($e.attr('name') || '');
	var hint = pageAgentControlHint(el);
	var label = pageAgentLabel(el);
	var cls = pageAgentControlClasses(el)[0] || '';
	if (id) { anchor = id; }
	else if (name) { anchor = name; }
	else if (hint) { anchor = hint; }
	else if (label) { anchor = label; }
	else { anchor = cls; }
	// The stored gesture names an anchor, never a selector. A hint or label with
	// selector punctuation is not learned rather than stored and refused later.
	if (!anchor) { return ''; }
	if (/^[#.\[>]/.test(anchor) || /[{}()*~^$|=<>]/.test(anchor)) { return ''; }
	return anchor;
}

function pageAgentTrainSensitive(el) {
	var $e = $(el);
	if (String(el.type || '').toLowerCase() === 'password') { return true; }
	if (/^cc-/i.test(String($e.attr('autocomplete') || ''))) { return true; }
	var hay = [String($e.attr('id') || ''), String($e.attr('name') || ''), pageAgentControlHint(el), pageAgentLabel(el)].join(' ');
	return PAGE_AGENT_TRAIN_SECRET.test(hay);
}

// Show a short message after the recording ends. A toast, not a chat line, so
// the same words reach the associate and the Help window alike.
function pageAgentTrainSay(text) {
	var msg = String(text == null ? '' : text);
	if (!msg) { return; }
	$('#jawnos_training_note').remove();
	$('<div id="jawnos_training_note"></div>').text(msg).css({
		position: 'fixed',
		top: '10px',
		left: '50%',
		transform: 'translateX(-50%)',
		zIndex: 2147483647,
		maxWidth: 'calc(100vw - 20px)',
		padding: '8px 12px',
		border: '2px solid #ffd400',
		borderRadius: '8px',
		background: 'var(--panel, #222)',
		color: 'var(--ink, #fff)',
		boxShadow: '0 4px 16px rgba(0,0,0,.35)',
		fontFamily: 'inherit',
		fontSize: '13px',
		boxSizing: 'border-box',
		pointerEvents: 'none'
	}).appendTo(document.body);
	setTimeout(function () { $('#jawnos_training_note').remove(); }, 6000);
}

function pageAgentTrainStart(panel) {
	// Starting twice must not stack listeners: end the first recording first.
	if (jawnos_page_agent_training) { pageAgentTrainStop(false); }
	$('#jawnos_training_test').remove();
	// The window's own app name. The server keys an appointment window by its
	// part of speech, so hand it the appointment's name rather than a generic key.
	var app = pageAgentApp(panel) || ((typeof topWindow === 'function') ? (topWindow() || '') : '');

	var words = '';
	try {
		if (panel && panel.length && typeof assistantLastUserLine === 'function') { words = assistantLastUserLine(panel) || ''; }
		if (!words && typeof helpLastWords === 'function') { words = helpLastWords() || ''; }
	} catch (e) { words = ''; }

	var border = $('<div id="jawnos_training_border"></div>').css({
		position: 'fixed',
		inset: '0',
		border: '4px solid #ffd400',
		boxShadow: 'inset 0 0 0 2px rgba(255,212,0,.35)',
		pointerEvents: 'none',
		zIndex: 2147483647,
		boxSizing: 'border-box'
	});

	var input = $('<input type="text" id="jawnos_training_words" placeholder="Name this task…">').val(words).css({
		flex: '1',
		minWidth: '140px',
		boxSizing: 'border-box',
		padding: '5px 8px',
		borderRadius: '6px',
		border: '1px solid var(--line, #666)',
		background: 'var(--panel, #222)',
		color: 'var(--ink, #fff)',
		fontFamily: 'inherit',
		fontSize: '13px'
	});
	var done = $('<button type="button" id="jawnos_training_done" class="button">Done</button>').css({
		padding: '5px 12px',
		borderRadius: '6px',
		border: '2px solid var(--line, #666)',
		cursor: 'var(--jawnos-cursor-pointer, pointer)',
		fontWeight: 'bold',
		fontFamily: 'inherit'
	});
	var cancel = $('<button type="button" id="jawnos_training_cancel" class="button">Cancel</button>').css({
		padding: '5px 10px',
		borderRadius: '6px',
		border: '2px solid var(--line, #666)',
		cursor: 'var(--jawnos-cursor-pointer, pointer)',
		fontFamily: 'inherit'
	});
	var bar = $('<div id="jawnos_training_bar"></div>').css({
		position: 'fixed',
		top: '10px',
		left: '50%',
		transform: 'translateX(-50%)',
		zIndex: 2147483647,
		display: 'flex',
		gap: '6px',
		alignItems: 'center',
		maxWidth: 'calc(100vw - 20px)',
		padding: '8px 10px',
		boxSizing: 'border-box',
		border: '2px solid #ffd400',
		borderRadius: '8px',
		background: 'var(--panel, #222)',
		color: 'var(--ink, #fff)',
		boxShadow: '0 4px 16px rgba(0,0,0,.35)',
		fontFamily: 'inherit',
		fontSize: '13px'
	});
	bar.append($('<span></span>').text('Watching — do the task, then press Done.'), input, done, cancel);

	var steps = [];
	// The window the person actually worked in, not the one in front when Watch me
	// was pressed: the associate floats over the desk, so a task may begin in
	// another app. The first interacted window names the gesture's app.
	function noteWindow(el) {
		var t = jawnos_page_agent_training;
		if (!t || t.window_app) { return; }
		var w = $(el).closest('.wind');
		var name = w.length ? String(w.attr('app') || '') : '';
		if (name) { t.window_app = name; }
	}
	function record(step) {
		var prev = steps.length ? steps[steps.length - 1] : null;
		// a run of edits on one field is the value it finished with, not every
		// change event that produced it
		if (prev && step.target && prev.target === step.target && prev.do === step.do
			&& (step.do === 'fill' || step.do === 'select')) {
			prev.value = step.value;
			return;
		}
		steps.push(step);
	}

	function onClick(e) {
		var el = e.target;
		if (!el || el.nodeType !== 1) { return; }
		if ($(el).closest('#jawnos_training_bar, #jawnos_training_border, .assistant_view, .top_navbar').length) { return; }
		noteWindow(el);
		var tag = String(el.tagName || '').toLowerCase();
		// a field's change event records its value, so its click is not a step
		if (tag === 'input' || tag === 'select' || tag === 'textarea') { return; }
		var info = pageAgentControlInfo(el);
		var anchor = info.id || info.hint || info.label || info['class'];
		if (!anchor) { return; }
		record({ do: 'press', target: anchor });
	}

	function onKeyDown(e) {
		var el = e.target;
		if (el && el.nodeType === 1 && $(el).closest('#jawnos_training_bar, #jawnos_training_border').length) { return; }
		var key = String(e.key || '');
		if (!key) { return; }
		if (/^(Shift|Control|Alt|AltGraph|Meta|CapsLock|Fn|FnLock|Hyper|Super|OS|Symbol|SymbolLock)$/.test(key)) { return; }
		if (key === 'Tab') { return; }
		var is_text = false;
		if (el && el.nodeType === 1) {
			if (el.isContentEditable) { is_text = true; }
			else if (el.tagName === 'TEXTAREA') { is_text = true; }
			else if (el.tagName === 'INPUT') {
				var type = String(el.type || 'text').toLowerCase();
				is_text = (type === 'text' || type === 'search' || type === 'email' || type === 'url'
					|| type === 'tel' || type === 'password' || type === 'number');
			}
		}
		// a printable key is text the change event captures as the field's value
		if (is_text && key.length === 1) { return; }
		var mods = [];
		if (e.ctrlKey) { mods.push('ctrl'); }
		if (e.altKey) { mods.push('alt'); }
		if (e.shiftKey) { mods.push('shift'); }
		if (e.metaKey) { mods.push('meta'); }
		record({ do: 'key', key: key, mods: mods, scope: 'window' });
	}

	function onChange(e) {
		var el = e.target;
		if (!el || el.nodeType !== 1) { return; }
		if ($(el).closest('#jawnos_training_bar, #jawnos_training_border').length) { return; }
		if (pageAgentTrainSensitive(el)) { return; }
		noteWindow(el);
		var type = String(el.type || '').toLowerCase();
		var target = pageAgentTrainAnchor(el);
		if (!target) { return; }
		if (el.tagName === 'SELECT') {
			record({ do: 'select', target: target, value: String($(el).val() == null ? '' : $(el).val()) });
			return;
		}
		if (el.isContentEditable) {
			record({ do: 'fill', target: target, value: String(el.textContent == null ? '' : el.textContent) });
			return;
		}
		if (type === 'checkbox' || type === 'radio') {
			record({ do: 'fill', target: target, value: el.checked ? 'checked' : '' });
			return;
		}
		var fillable = (el.tagName === 'TEXTAREA')
			|| (el.tagName === 'INPUT' && (type === 'text' || type === 'search' || type === 'email'
				|| type === 'url' || type === 'tel' || type === 'number' || type === 'date'
				|| type === 'time' || type === 'datetime-local' || type === 'month' || type === 'week'
				|| type === 'range' || type === 'color'));
		if (!fillable) { return; }
		record({ do: 'fill', target: target, value: String($(el).val() == null ? '' : $(el).val()) });
	}

	jawnos_page_agent_training = {
		panel: panel,
		app: app,
		window_app: '',
		steps: steps,
		border: border,
		bar: bar,
		handlers: { click: onClick, keydown: onKeyDown, change: onChange }
	};
	$('body').append(border, bar);
	document.addEventListener('click', onClick, true);
	document.addEventListener('keydown', onKeyDown, true);
	document.addEventListener('change', onChange, true);
}

function pageAgentTrainError(err) {
	if (err === 'bad_app') { return 'Open the app you want me to learn, then press Watch me and try again.'; }
	if (err === 'already_noted') { return 'I have already noted that task — approve it in Configure → Plat → QA.'; }
	if (err === 'bad_steps' || err === 'bad_do' || err === 'bad_target' || err === 'action_not_object') {
		return 'I could not read those steps — press Watch me and do the task once more.';
	}
	return err ? ('I could not save that task (' + err + ').') : 'I could not save that task.';
}

// After Done, offer a Test press: replay the just-recorded steps on the window
// they were shown in, so the person sees the Guide do what it learned. The
// server still owns the gesture; this only replays the recorded sequence.
function pageAgentTrainOfferTest(steps, app, panel, message) {
	if (!$.isArray(steps) || !steps.length) { return; }
	$('#jawnos_training_test').remove();
	var bar = $('<div id="jawnos_training_test"></div>').css({
		position: 'fixed', top: '10px', left: '50%', transform: 'translateX(-50%)',
		zIndex: 2147483647, display: 'flex', gap: '6px', alignItems: 'center',
		maxWidth: 'calc(100vw - 20px)', padding: '8px 10px', boxSizing: 'border-box',
		border: '2px solid #ffd400', borderRadius: '8px',
		background: 'var(--panel, #222)', color: 'var(--ink, #fff)',
		boxShadow: '0 4px 16px rgba(0,0,0,.35)', fontFamily: 'inherit', fontSize: '13px'
	});
	var text = $('<span></span>').text(message || 'Noted.').css({ maxWidth: '46vw', overflow: 'hidden', textOverflow: 'ellipsis' });
	var test = $('<button type="button" id="jawnos_training_test_go" class="button">Test</button>').css({
		padding: '5px 12px', borderRadius: '6px', border: '2px solid var(--line, #666)',
		cursor: 'var(--jawnos-cursor-pointer, pointer)', fontWeight: 'bold', fontFamily: 'inherit'
	});
	var close = $('<button type="button" id="jawnos_training_test_close" class="button">Close</button>').css({
		padding: '5px 10px', borderRadius: '6px', border: '2px solid var(--line, #666)',
		cursor: 'var(--jawnos-cursor-pointer, pointer)', fontFamily: 'inherit'
	});
	bar.append(text, test, close);
	$('body').append(bar);
	test.on('click', function () {
		test.prop('disabled', true).text('Testing…');
		text.text('Showing what I learned…');
		var run = { steps: steps };
		if (app) { run.app = app; }
		pageAgentDo(run, function (observation, friendly, result) {
			var r = result || {};
			text.text(observation || (r.ok ? 'Done.' : 'That did not run.'));
			test.prop('disabled', false).text('Test again');
		}, panel);
	});
	close.on('click', function () { bar.remove(); });
}

// End a recording. send=true is Done: post the collected steps as a gesture;
// send=false is Cancel (or a restart): drop everything and leave the page alone.
function pageAgentTrainStop(send) {
	var t = jawnos_page_agent_training;
	if (!t) { return; }
	var words = t.bar ? String(t.bar.find('#jawnos_training_words').val() || '') : '';
	var steps = (t.steps || []).slice();
	// The app the person actually worked in wins over the window in front when they
	// pressed Watch me; a task may be shown in an app opened afterwards.
	var app = t.window_app || t.app || '';
	if (!app && typeof topWindow === 'function') { app = topWindow() || ''; }
	jawnos_page_agent_training = null;
	if (t.handlers) {
		document.removeEventListener('click', t.handlers.click, true);
		document.removeEventListener('keydown', t.handlers.keydown, true);
		document.removeEventListener('change', t.handlers.change, true);
	}
	if (t.border) { $(t.border).remove(); }
	if (t.bar) { $(t.bar).remove(); }
	if (!send) { return; }
	if (!steps.length) {
		pageAgentTrainSay('I did not see a step to learn. Press Watch me again and do the task once.');
		return;
	}
	if (!app) {
		pageAgentTrainSay('I did not see which app you worked in. Open that app, press Watch me, then do the task.');
		return;
	}
	$.ajax({
		url: '/manager/help/train',
		type: 'POST',
		dataType: 'json',
		data: { app: app, steps: JSON.stringify(steps), words: words },
		success: function (r) {
			var ok = r && r.ok;
			var said = ok ? 'Noted — approve it in Configure → Plat → QA.' : pageAgentTrainError(r && r.error);
			pageAgentTrainOfferTest(steps, app, t.panel, said);
		},
		error: function () { pageAgentTrainOfferTest(steps, app, t.panel, 'I could not save that task.'); }
	});
}

// ---- wiring ---------------------------------------------------------------

$(document).on('click', '.page_agent_button', function (e) {
	e.stopPropagation();
	pageAgentOpen($(this).attr('app') || '', $(this).attr('timestamp') || '');
});

// The recording bar's two buttons: Done posts the task, Cancel drops it. Bound
// once, delegated by id, so a second Watch me never doubles them.
$(document).on('click', '#jawnos_training_done', function (e) {
	e.preventDefault();
	pageAgentTrainStop(true);
});
$(document).on('click', '#jawnos_training_cancel', function (e) {
	e.preventDefault();
	pageAgentTrainStop(false);
});

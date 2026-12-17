// ---- help labels: a name over every control on the page ----------------------
//
// Alt+Shift+L (or the Labels button in Help) lays a small label over each
// control on the front window and the desktop around it. The label says what
// the control is for - the same words its hint, label or visible text already
// carries - and, in smaller type, how to name it: its id, name, class or tag.
//
// It exists for someone - a person or an agent - who is looking at a page and
// cannot tell what the shapes on it do. The overlay leaves the page alone: only
// a label chip takes a press, and pressing it opens that control's Help topic.
// Everywhere else a press lands on the control underneath, and the labels
// follow the window in front as it changes. Only the front window is labelled;
// a window behind it is not what the person is looking at.

var jawnos_help_labels_on = false;
var jawnos_help_labels_timer = null;
var jawnos_help_labels_sig = '';

// The shapes worth naming: the controls a person can press, type in or choose,
// plus anything that carries a hint (an icon button is often an <img hint>).
var HELP_LABELS_SELECTOR = [
	'button',
	'input',
	'textarea',
	'select',
	'a[href]',
	'[role="button"]',
	'[role="link"]',
	'[role="tab"]',
	'[data-jw-action]',
	'[data-jw-change]',
	'[data-jw-input]',
	'[data-jw-keydown]',
	'[hint]',
	'[contenteditable=""]',
	'[contenteditable="true"]',
	'.button',
	'.internet_tab'
].join(', ');

// An element that owns the press, so a label drawn on an icon inside it is the
// same control said twice.
var HELP_LABELS_ACTIONABLE = 'button, a, input, select, textarea, [role="button"], [role="link"], [data-jw-action], [data-jw-change], [data-jw-input], [data-jw-keydown]';

function helpLabelsClean(text) {
	return $.trim(String(text == null ? '' : text)).replace(/\s+/g, ' ');
}

function helpLabelsNode() {
	var layer = document.getElementById('jawnos_help_labels');
	if (!layer) {
		layer = document.createElement('div');
		layer.id = 'jawnos_help_labels';
		layer.setAttribute('aria-hidden', 'true');
		document.body.appendChild(layer);
	}
	return layer;
}

function helpLabelsStyle() {
	if (document.getElementById('jawnos_help_labels_style')) { return; }
	var style = document.createElement('style');
	style.id = 'jawnos_help_labels_style';
	style.textContent = [
		'#jawnos_help_labels{position:fixed;left:0;top:0;right:0;bottom:0;z-index:45000;pointer-events:none;overflow:hidden;}',
		'#jawnos_help_labels .jawnos_help_label{position:absolute;max-width:240px;padding:2px 7px 2px 8px;border-radius:5px;background:rgba(17,24,39,.92);color:#fff;font:11px/1.3 ui-sans-serif,system-ui,sans-serif;border:1px solid rgba(255,255,255,.28);box-shadow:0 2px 8px rgba(0,0,0,.35);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;pointer-events:auto;cursor:var(--jawnos-cursor-pointer, pointer);}',
		'#jawnos_help_labels .jawnos_help_label:hover{background:rgba(30,64,175,.96);border-color:rgba(159,209,255,.85);}',
		'#jawnos_help_labels .jawnos_help_label .jawnos_help_label_sel{display:block;font:10px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;color:#9fd1ff;opacity:.95;overflow:hidden;text-overflow:ellipsis;}',
		'#jawnos_help_labels .jawnos_help_label_frame{position:absolute;border:1px solid rgba(59,130,246,.9);border-radius:4px;box-shadow:0 0 0 1px rgba(59,130,246,.25);}',
		'#jawnos_help_labels .jawnos_help_labels_status{position:absolute;left:10px;top:8px;max-width:calc(100vw - 20px);padding:5px 10px;border-radius:999px;background:rgba(17,24,39,.92);color:#fff;font:12px/1.2 ui-sans-serif,system-ui,sans-serif;border:1px solid rgba(255,255,255,.25);box-shadow:0 2px 10px rgba(0,0,0,.35);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}',
		'.jawnos_help_labels_on #jawnos_hint{display:none !important;}'
	].join('');
	document.head.appendChild(style);
}

// The window the person is looking at: the visible .wind with the highest
// z-index. The same test the window stack uses, kept here so the label layer
// does not depend on load order.
function helpLabelsFrontWindow() {
	var found = null;
	var best = -Infinity;
	$('.wind').each(function () {
		var $w = $(this);
		if (!$w.is(':visible')) { return; }
		if (typeof jawnosWindowEffectLeaving === 'function' && jawnosWindowEffectLeaving(this)) { return; }
		var z = parseInt($w.css('z-index'), 10);
		if (isNaN(z)) { z = 0; }
		if (z >= best) { best = z; found = this; }
	});
	return found;
}

// A control belongs to the page when it is in the front window, or in the
// desktop chrome (taskbar, dock, start menu, the Guide's associate) that has no
// window of its own. A control in a window behind the front one is left out.
function helpLabelsInScope(el, front) {
	if (!el || el.nodeType !== 1) { return false; }
	if ($(el).closest('#jawnos_help_labels').length) { return false; }
	var owner = $(el).closest('.wind');
	if (!owner.length) { return true; }
	if (!front || owner[0] !== front) { return false; }
	return $(owner).is(':visible');
}

function helpLabelsCandidates(front) {
	var elements = [];
	$(HELP_LABELS_SELECTOR).each(function () {
		if (elements.length >= 150) { return false; }
		var el = this;
		if (!helpLabelsInScope(el, front)) { return; }
		if ($(el).is('input[type="hidden"]')) { return; }
		if (!$(el).is(':visible')) { return; }
		var style = window.getComputedStyle(el);
		if (style && (style.visibility === 'hidden' || style.opacity === '0')) { return; }
		var r = el.getBoundingClientRect();
		if (r.width < 2 || r.height < 2) { return; }
		if (r.bottom < 0 || r.right < 0 || r.top > window.innerHeight || r.left > window.innerWidth) { return; }
		elements.push(el);
	});
	return elements;
}

// One label per control: an icon inside a button, or a control inside a <label>,
// is the outer control said twice.
function helpLabelsKeep(candidates) {
	return candidates.filter(function (el) {
		var node = el.parentNode;
		while (node && node.nodeType === 1) {
			if (candidates.indexOf(node) >= 0) {
				if ($(node).is(HELP_LABELS_ACTIONABLE)) { return false; }
				if ($(node).is('label') && $(el).is('input, select, textarea, button')) { break; }
			}
			node = node.parentNode;
		}
		if ($(el).is('label') && $(el).find('input, select, textarea, button, [role="button"]').filter(function () {
			return candidates.indexOf(this) >= 0;
		}).length) {
			return false;
		}
		return true;
	});
}

// What the control is for, in the order the page states it. A hint is written
// for exactly this purpose, so it wins; a field falls back to its label, its
// placeholder and then its name.
function helpLabelsText(el) {
	var $e = $(el);
	var tag = String(el.tagName || '').toLowerCase();
	var type = (tag === 'input') ? String(el.type || 'text').toLowerCase() : '';
	var hint = helpLabelsClean($e.attr('hint'));
	var aria = helpLabelsClean($e.attr('aria-label'));
	var title = helpLabelsClean($e.attr('title'));
	var label = '';
	if (el.labels && el.labels.length) { label = helpLabelsClean($(el.labels[0]).text()); }
	if (!label) { label = helpLabelsClean($e.closest('label').text()); }
	var placeholder = helpLabelsClean($e.attr('placeholder'));
	var alt = helpLabelsClean($e.attr('alt'));
	var name = helpLabelsClean($e.attr('name'));
	var id = helpLabelsClean($e.attr('id'));
	var text = '';
	if (tag === 'input' && /^(submit|button|reset)$/.test(type)) {
		text = helpLabelsClean(el.value);
	}
	else if (tag === 'select') {
		text = helpLabelsClean($e.find('option:selected').first().text());
	}
	else if (tag !== 'input' && tag !== 'textarea' && tag !== 'img') {
		text = helpLabelsClean($e.text());
	}
	var what = hint || aria || title || label || placeholder || alt || text || name || id;
	if (!what) {
		// an icon link or a button wrapping a picture: read the picture's name
		var child = $e.find('img[alt], [aria-label], [title], [hint]').first();
		if (child.length) {
			what = helpLabelsClean(child.attr('alt') || child.attr('aria-label') || child.attr('title') || child.attr('hint'));
		}
	}
	if (!what && typeof el.className === 'string') {
		var classes = helpLabelsClean(el.className).split(/\s+/).filter(function (c) {
			return c && c !== 'hover' && c.indexOf('ui-') !== 0;
		});
		if (classes.length) { what = classes[0].replace(/[_-]+/g, ' '); }
	}
	if (!what) { what = tag; }
	if (tag === 'input' && type && !/^(submit|button|image|reset)$/.test(type)) {
		what += ' \u00b7 ' + type;
	}
	else if (tag === 'textarea' || tag === 'select') {
		what += ' \u00b7 ' + tag;
	}
	return what.slice(0, 90);
}

// How to name the control once its label is gone: an id is best, then a name,
// then one class, then the tag alone.
function helpLabelsSelector(el) {
	var $e = $(el);
	var tag = String(el.tagName || '').toLowerCase();
	var id = $e.attr('id');
	if (id) { return '#' + id; }
	var name = $e.attr('name');
	if (name) { return tag + '[name="' + name + '"]'; }
	if (typeof el.className === 'string') {
		var classes = helpLabelsClean(el.className).split(/\s+/).filter(function (c) {
			return c && c !== 'hover' && c !== 'selected' && c.indexOf('ui-') !== 0;
		});
		if (classes.length) { return tag + '.' + classes[0]; }
	}
	return tag;
}

// The Help topic a label belongs to: a control that declares `help` names its
// own, a window control uses the window's app, and a chrome control uses the
// topic for the bar it sits in.
function helpLabelsTopic(el) {
	var helped = $(el).closest('[help]');
	if (helped.length) { return String(helped.attr('help') || ''); }
	var win = $(el).closest('.wind');
	if (win.length) { return String(win.attr('app') || 'windows'); }
	if ($(el).closest('#start_menu').length) { return 'start_menu'; }
	if ($(el).closest('#taskbar').length) { return 'taskbar'; }
	if ($(el).closest('#pseudonym_home').length) { return 'dock'; }
	if ($(el).closest('#assistant_view').length) { return 'assistant'; }
	return 'windows';
}

function helpLabelsApp(el) {
	var win = $(el).closest('.wind');
	return win.length ? String(win.attr('app') || '') : '';
}

function helpLabelsOverlaps(placed, left, top, width, height) {
	var right = left + width;
	var bottom = top + height;
	for (var i = 0; i < placed.length; i++) {
		var p = placed[i];
		if (left < p.right && right > p.left && top < p.bottom && bottom > p.top) { return true; }
	}
	return false;
}

// Draw (or redraw) the overlay. It is rebuilt only when the picture would
// change, so a still page does not flicker while the timer keeps it current.
function jawnosHelpLabelsRefresh() {
	if (!jawnos_help_labels_on) { return 0; }
	helpLabelsStyle();
	var layer = helpLabelsNode();
	layer.style.display = '';
	var front = helpLabelsFrontWindow();
	var kept = helpLabelsKeep(helpLabelsCandidates(front));

	var parts = [];
	var labels = [];
	kept.forEach(function (el) {
		var r = el.getBoundingClientRect();
		var text = helpLabelsText(el);
		var selector = helpLabelsSelector(el);
		parts.push([ Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height), text, selector ].join('|'));
		labels.push({ el: el, text: text, selector: selector });
	});
	var app = front ? String(front.getAttribute('app') || '') : '';
	var signature = app + '::' + parts.join('\n') + '::' + window.innerWidth + 'x' + window.innerHeight;
	if (signature === jawnos_help_labels_sig) { return kept.length; }
	jawnos_help_labels_sig = signature;

	layer.innerHTML = '';
	var placed = [];
	labels.forEach(function (item) {
		var r = item.el.getBoundingClientRect();
		var frame = document.createElement('div');
		frame.className = 'jawnos_help_label_frame';
		frame.style.left = Math.round(r.left) + 'px';
		frame.style.top = Math.round(r.top) + 'px';
		frame.style.width = Math.round(r.width) + 'px';
		frame.style.height = Math.round(r.height) + 'px';
		layer.appendChild(frame);

		var label = document.createElement('div');
		label.className = 'jawnos_help_label';
		label.textContent = item.text;
		label.setAttribute('data-help-label-topic', helpLabelsTopic(item.el));
		label.setAttribute('data-help-label-app', helpLabelsApp(item.el));
		label.title = (typeof jawnosT === 'function') ? jawnosT('Open Help for this control') : 'Open Help for this control';
		var selector = document.createElement('span');
		selector.className = 'jawnos_help_label_sel';
		selector.textContent = item.selector;
		label.appendChild(selector);
		layer.appendChild(label);

		var width = label.offsetWidth;
		var height = label.offsetHeight;
		var left = Math.max(4, Math.min(r.left, window.innerWidth - width - 4));
		var top = r.top - height - 4;
		if (top < 4) { top = Math.min(window.innerHeight - height - 4, r.bottom + 4); }
		var tries = 0;
		while (tries++ < 8 && helpLabelsOverlaps(placed, left, top, width, height)) {
			top += height + 4;
			if (top + height > window.innerHeight) {
				top = Math.max(4, r.top - height - 4);
				break;
			}
		}
		label.style.left = Math.round(left) + 'px';
		label.style.top = Math.round(top) + 'px';
		placed.push({ left: left, top: top, right: left + width, bottom: top + height });
	});

	var status = document.createElement('div');
	status.className = 'jawnos_help_labels_status';
	var pieces = [
		(typeof jawnosT === 'function') ? jawnosT('Help labels') : 'Help labels',
		String(kept.length),
		app || ((typeof jawnosT === 'function') ? jawnosT('desktop') : 'desktop'),
		(typeof jawnosT === 'function') ? jawnosT('click a label for Help') : 'click a label for Help',
		(typeof jawnosT === 'function') ? jawnosT('Alt+Shift+L hides') : 'Alt+Shift+L hides'
	];
	status.textContent = pieces.join(' \u00b7 ');
	layer.appendChild(status);

	return kept.length;
}

function jawnosHelpLabelsOn() {
	if (jawnos_help_labels_on) { return; }
	jawnos_help_labels_on = true;
	jawnos_help_labels_sig = '';
	$('html').addClass('jawnos_help_labels_on');
	jawnosHelpLabelsRefresh();
	clearInterval(jawnos_help_labels_timer);
	jawnos_help_labels_timer = setInterval(jawnosHelpLabelsRefresh, 700);
}

function jawnosHelpLabelsOff() {
	jawnos_help_labels_on = false;
	jawnos_help_labels_sig = '';
	$('html').removeClass('jawnos_help_labels_on');
	clearInterval(jawnos_help_labels_timer);
	jawnos_help_labels_timer = null;
	var layer = document.getElementById('jawnos_help_labels');
	if (layer) { layer.innerHTML = ''; layer.style.display = 'none'; }
}

function jawnosHelpLabelsToggle() {
	if (jawnos_help_labels_on) { jawnosHelpLabelsOff(); }
	else { jawnosHelpLabelsOn(); }
	$('#help_labels_toggle').attr('aria-pressed', jawnos_help_labels_on ? 'true' : 'false');
	return jawnos_help_labels_on;
}

// Alt+Shift+L from anywhere. The physical key is checked as well as the letter,
// because Alt+Shift changes what letter a layout reports.
$(document).on('keydown', function (e) {
	if (!(e.altKey && e.shiftKey && !e.ctrlKey && !e.metaKey)) { return; }
	var key = String(e.key || '');
	if (key !== 'L' && key !== 'l' && e.code !== 'KeyL' && e.keyCode !== 76) { return; }
	e.preventDefault();
	jawnosHelpLabelsToggle();
});

$(document).on('click', '#help_labels_toggle', function () {
	jawnosHelpLabelsToggle();
});

// Pressing a chip opens the Help topic for the control's window (or the dock,
// taskbar, start menu or associate for a chrome control) and puts the overlay
// away so the topic is readable.
$(document).on('click', '#jawnos_help_labels .jawnos_help_label', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var topic = String($(this).attr('data-help-label-topic') || '');
	var owner = String($(this).attr('data-help-label-app') || '');
	if (typeof jawnos_help_source !== 'undefined' && typeof helpSourceFrom === 'function') {
		jawnos_help_source = owner ? helpSourceFrom(owner) : null;
	}
	jawnosHelpLabelsOff();
	if (typeof helpOpener === 'function') { helpOpener(topic); }
});

// A press that changes the front window, or a resize, redraws at once rather
// than waiting for the timer.
$(document).on('mousedown focusin', '.wind, #taskbar, #start_menu, #assistant_view', function () {
	if (jawnos_help_labels_on) { setTimeout(jawnosHelpLabelsRefresh, 60); }
});
$(window).on('resize', function () {
	if (jawnos_help_labels_on) { jawnosHelpLabelsRefresh(); }
});

// One anchored panel, shared by the taskbar's network, sound and power widgets.
// The clock's own menu (#clock_nav) is the model: a fixed-position box that
// stands outside the bar, hung against the widget it belongs to, placed again
// whenever the bars move, and closed by an outside press or Escape. Only one
// widget panel is open at a time.
//
// The widget files build their own contents into the panel and keep their
// pollers; this file owns the frame, the placing and the closing. A footer
// button carrying data-app opens that app and closes the panel.
var jawnosTaskbarPanelOpenId = null;
var jawnosTaskbarPanelOpenedAt = 0;

function jawnosTaskbarPanelEnsure(id) {
	var panel = $('#' + id);
	if (!panel.length) {
		panel = $('<div></div>').attr('id', id).attr('role', 'dialog').addClass('taskbar_panel').appendTo('body');
	}
	return panel;
}

function jawnosTaskbarPanelWidgetId(panel_id) {
	return '#' + String(panel_id || '').replace(/_panel$/, '');
}

// Hang the panel against its widget: below a top bar, above a bottom bar, and
// kept inside the screen on either side. The max-height is the room left
// between the widget and the far screen edge, so a long list scrolls inside.
function jawnosTaskbarPanelPlace(panel, anchor_selector) {
	var anchor = $(anchor_selector || jawnosTaskbarPanelWidgetId(panel.attr('id')));
	if (!panel.length || !anchor.length || !panel.is(':visible')) { return; }
	// A widget copied into an added bar is hung from that bar's own edge.
	var bar = anchor.closest('.jawnos_bar');
	if (!bar.length) { bar = $('#taskbar'); }
	var rect = anchor[0].getBoundingClientRect();
	var width = $(window).width();
	var height = $(window).height();
	var gap = 6;
	var panel_width = Math.min(panel.outerWidth() || 320, width - 8);
	var left = rect.right - panel_width;
	left = Math.max(4, Math.min(left, width - panel_width - 4));
	var below = (bar.attr('position') || (typeof jawnosBars != 'undefined' ? jawnosBars.taskbar : 'bottom')) != 'bottom';
	var room = below ? (height - rect.bottom - gap - 8) : (rect.top - gap - 8);
	room = Math.max(120, room);
	var place = {
		'left': Math.round(left) + 'px',
		'right': 'auto',
		'width': Math.round(panel_width) + 'px',
		'max-height': Math.round(room) + 'px'
	};
	if (below) {
		place['top'] = Math.round(rect.bottom + gap) + 'px';
		place['bottom'] = 'auto';
	}
	else {
		place['bottom'] = Math.round(height - rect.top + gap) + 'px';
		place['top'] = 'auto';
	}
	panel.css(place);
	// the unfold needs the edge the panel grew from; keep the answer on the
	// panel so the open path does not have to measure the bars again
	panel.attr('data-below', below ? 1 : 0);
}

// A widget's panel unfolds from the widget it answers, on the same level's
// pace and scale as the start menu. The clock's menu (#clock_nav) is not a
// .taskbar_panel but wears the same class, so both animate together. An off or
// reduced-motion desk gets no class at all and keeps the plain show.
function jawnosWidgetPanelUnfold(panel, below) {
	panel = $(panel);
	if (!panel.length) { return; }
	var el = panel[0];
	if (typeof jawnosWindowMotionAllowed != 'function' || !jawnosWindowMotionAllowed()) {
		panel.removeClass('jawnos_widget_panel_in');
		return;
	}
	el.style.setProperty('--jw-origin-x', '100%');
	el.style.setProperty('--jw-origin-y', below ? '0%' : '100%');
	el.style.setProperty('--jw-dy', below ? '-6px' : '6px');
	if (el.jawnosWidgetPanelEnd) { panel.off('animationend', el.jawnosWidgetPanelEnd); el.jawnosWidgetPanelEnd = null; }
	if (el.jawnosWidgetPanelTimer) { clearTimeout(el.jawnosWidgetPanelTimer); el.jawnosWidgetPanelTimer = null; }
	panel.removeClass('jawnos_widget_panel_in');
	void el.offsetWidth;   // a re-open must start the keyframes again
	panel.addClass('jawnos_widget_panel_in');
	var finish = function (ev) {
		if (ev && ev.target !== el) { return; }
		if (el.jawnosWidgetPanelTimer) { clearTimeout(el.jawnosWidgetPanelTimer); el.jawnosWidgetPanelTimer = null; }
		panel.off('animationend', finish);
		el.jawnosWidgetPanelEnd = null;
		panel.removeClass('jawnos_widget_panel_in');
	};
	el.jawnosWidgetPanelEnd = finish;
	panel.on('animationend', finish);
	// a throttled tab may never send animationend; the ceiling is longer than
	// any level's open
	el.jawnosWidgetPanelTimer = setTimeout(function () { finish(); }, 600);
}

function jawnosTaskbarPanelIsOpen(id) {
	return jawnosTaskbarPanelOpenId == id;
}

function jawnosTaskbarPanelOpen(id, anchor_selector, build) {
	jawnosTaskbarPanelClose();
	var panel = jawnosTaskbarPanelEnsure(id);
	if (build) { build(panel); }
	panel.addClass('open').show();
	jawnosTaskbarPanelOpenId = id;
	jawnosTaskbarPanelOpenedAt = Date.now();
	jawnosTaskbarPanelPlace(panel, anchor_selector);
	jawnosWidgetPanelUnfold(panel, panel.attr('data-below') == '1');
}

function jawnosTaskbarPanelClose() {
	$('.taskbar_panel_close').remove();
	if (!jawnosTaskbarPanelOpenId) { return; }
	var panel = $('#' + jawnosTaskbarPanelOpenId);
	var el = panel[0];
	if (el && el.jawnosWidgetPanelEnd) { panel.off('animationend', el.jawnosWidgetPanelEnd); el.jawnosWidgetPanelEnd = null; }
	if (el && el.jawnosWidgetPanelTimer) { clearTimeout(el.jawnosWidgetPanelTimer); el.jawnosWidgetPanelTimer = null; }
	panel.removeClass('open jawnos_widget_panel_in').hide();
	jawnosTaskbarPanelOpenId = null;
}

function jawnosTaskbarPanelToggle(id, anchor_selector, build) {
	if (jawnosTaskbarPanelIsOpen(id)) { jawnosTaskbarPanelClose(); return; }
	jawnosTaskbarPanelOpen(id, anchor_selector, build);
}

// A panel button that opens the app the widget stands for.
$(document).on('click', '.taskbar_panel_open', function () {
	var app = $(this).attr('data-app') || '';
	if (!app) { return; }
	jawnosTaskbarPanelClose();
	if (typeof appWindowOpener === 'function') {
		appWindowOpener(app, Date.now(), { visible: 'yes' });
	}
});

// A press inside the panel never dismisses it, even when the row that handled
// the press rebuilt the panel and detached the node the click started on. The
// first moment after it opens is ignored too, so the tap that raises it on a
// touch screen cannot be the click that puts it away.
function jawnosTaskbarPanelHasPoint(e) {
	var panel = $('#' + jawnosTaskbarPanelOpenId);
	if (!panel.length) { return false; }
	var r = panel[0].getBoundingClientRect();
	return e.clientX >= r.left && e.clientX <= r.right && e.clientY >= r.top && e.clientY <= r.bottom;
}

$(document).on('click', function (e) {
	if (!jawnosTaskbarPanelOpenId) { return; }
	if ($(e.target).closest('.taskbar_panel').length) { return; }
	if (jawnosTaskbarPanelHasPoint(e)) { return; }
	var widget = jawnosTaskbarPanelWidgetId(jawnosTaskbarPanelOpenId);
	if ($(e.target).closest(widget).length) { return; }
	// A widget copied into an added bar has no id; its name is the same.
	var name = String(jawnosTaskbarPanelOpenId).replace(/_panel$/, '').replace(/^taskbar_/, '');
	if (name && $(e.target).closest('.taskbar_widget[widget="' + name + '"], .dock_widget[dock_widget="' + name + '"]').length) { return; }
	if (jawnosTaskbarPanelOpenedAt && Date.now() - jawnosTaskbarPanelOpenedAt < 350) { return; }
	jawnosTaskbarPanelClose();
});

$(document).on('keydown', function (e) {
	if (e.keyCode == 27) { jawnosTaskbarPanelClose(); }
});

$(window).on('resize', function () {
	if (!jawnosTaskbarPanelOpenId) { return; }
	var panel = $('#' + jawnosTaskbarPanelOpenId);
	jawnosTaskbarPanelPlace(panel, jawnosTaskbarPanelWidgetId(jawnosTaskbarPanelOpenId));
});

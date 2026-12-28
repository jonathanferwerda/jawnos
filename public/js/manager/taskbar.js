/* [[js-split]]
   taskbar.js is part 1. The rest live in taskbar/ in name order:
     01_inputs.js  - top icon side, search cancel, ready, misc range/colour inputs and change handler
     02_native_windows.js - native Sway windows join the taskbar and dock via the desktop bridge
     03_page_windows.js - report the page's .wind windows to the JawnOS compositor
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The two bars at the edges of the manager: the dock (the pseudonym row, and
// the search when it rides there) and the taskbar (the open windows - the list
// the start menu used to carry at its foot - and the clock). Which edge each
// one lives on - bottom, top or hidden - is a per-device misc setting the
// layout seeds into jawnos_bar_settings, and the search's home is its own
// setting. This file turns those settings into the attributes and the few
// custom properties the CSS and the other scripts read, and hands the other
// scripts the offsets their own maths needs.

var jawnos_bar_settings = (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) ? jawnos_bar_settings : {};
// A settings number whose 0 is meaningful (a border width): parseInt(...) || default
// would turn a stored 0 back into the default, so read it explicitly.
function jawnosBarSettingNumber(key, fallback) {
	var raw = jawnos_bar_settings[key];
	if (raw === undefined || raw === null || raw === '') { return fallback; }
	var v = parseInt(raw, 10);
	return isNaN(v) ? fallback : v;
}
var jawnosBars = {
	dock: jawnos_bar_settings['dock_position'] || 'bottom',
	taskbar: jawnos_bar_settings['taskbar_position'] || 'bottom',
	search: jawnos_bar_settings['search_placement'] || 'dock',
	start_side: jawnos_bar_settings['start_button_side'] || 'right',
	icons: jawnos_bar_settings['dock_icons'] || 'shown',
	// the dock's backing, stepped aside by the dock menu's Transparent row
	transparent: jawnos_bar_settings['dock_transparent'] || 'off',
	// the dock's own pins and widgets (not the taskbar's), and whether open
	// windows ride the row as faces
	dock_pins: jawnos_bar_settings['dock_pins'],
	dock_windows: jawnos_bar_settings['dock_windows'] || 'on',
	height: parseInt(jawnos_bar_settings['taskbar_height']) || 44,
	// the window title bar's own thickness, and the frame every window wears
	navbar: parseInt(jawnos_bar_settings['navbar_height']) || 36,
	border: jawnosBarSettingNumber('window_border', 1),
	// the edge on buttons, image buttons, icons and the canvas clothesline
	button_border: jawnosBarSettingNumber('button_border', 1),
	// that edge's colour: blank means follow the theme (and, on the canvas, the
	// material's own rim)
	button_border_colour: jawnos_bar_settings['button_border_colour'] || '',
	// the frame's colour: blank means follow the theme (the ring's own --line)
	border_colour: jawnos_bar_settings['window_border_colour'] || '',
	// the desk's roundedness: the Misc slider, and the theme's corner while a
	// theme is in charge (corner_theme); corner_follow is that theme's own
	// value, which the panel's Follow theme button restores
	corner: jawnosBarSettingNumber('corner_radius', 12),
	corner_theme: jawnos_bar_settings['corner_theme'] || '',
	corner_follow: jawnos_bar_settings['corner_follow'] || '',
	// the bar's furniture in order (drag/drop edit mode writes it), and whether
	// the bar tucks itself away when idle
	order: jawnosTaskbarOrderSetting(jawnos_bar_settings['taskbar_order']),
	// the open windows' own order: the keys the person dragged into place, in
	// the order they left them. An empty list means the order they were opened
	// in, and a window opened after a drag joins at the right-hand end.
	window_order: jawnosTaskbarWindowOrderSetting(jawnos_bar_settings['taskbar_window_order']),
	autohide: jawnos_bar_settings['taskbar_autohide'] || 'off'
};

// The order rides as JSON. The layout embeds it as a real array; an older or
// hand-set value may still be a string. Either way a bad value falls back to the
// default (null) so the bar is never left empty.
function jawnosTaskbarOrderSetting(value) {
	if (Array.isArray(value)) { return value.length ? value : null; }
	return jawnosTaskbarParseOrder(value);
}

// The window list's order is a list of window keys (see
// jawnosTaskbarWindowKey); an older value may still be JSON text. No key list
// is a valid answer - it means "the order they were opened in" - so an empty
// value lands as an empty array rather than falling back to undefined.
function jawnosTaskbarWindowOrderSetting(value) {
	if (Array.isArray(value)) { return value; }
	return jawnosTaskbarParseOrder(value) || [];
}

// A string form of the order setting, if that is what came through.
function jawnosTaskbarParseOrder(text) {
	if (!text || typeof text != 'string') { return null; }
	try {
		var parsed = JSON.parse(text);
		return (Array.isArray(parsed) && parsed.length) ? parsed : null;
	}
	catch (e) { return null; }
}

// How tall the taskbar stands while it is up; the CSS gives it one height.
function jawnosTaskbarHeight() {
	var bar = $('#taskbar');
	return (bar.length && bar.is(':visible')) ? bar.outerHeight() : 0;
}
// What the taskbar takes from the edge named, when it lives on that edge.
function jawnosTaskbarEdge(edge) {
	return (jawnosBars.taskbar == edge) ? jawnosTaskbarHeight() : 0;
}

// ---- the top line ----------------------------------------------------------
// headerHeight is the line the desk's printers start below. A taskbar standing
// on the top edge owns its own height there - the height it takes when it is
// called out, never the sliver an autohide bar leaves on screen while it rests,
// because the band must not sit where the bar lands when the pointer reaches
// for it. A dock on the top edge owns the box it reaches down over the desk: its
// search strip while it rests tucked, its whole row once the pointer calls it
// back. Whichever reaches further is the line.

// The box a top dock reaches to, in page pixels. Read from the inline `top` the
// side dock writes, not from the rendered box: a dock caught mid-move (or one
// whose box the browser has not laid out yet) would hand back a line that is
// only half the answer.
function jawnosTopDockReach() {
	if (typeof jawnosDockTop != 'function' || !jawnosDockTop()) { return 0; }
	var home = document.getElementById('pseudonym_home');
	if (!home) { return 0; }
	var height = home.offsetHeight || 0;
	if (!(height > 0)) { return 0; }
	var top = parseFloat(home.style.top);
	if (!isFinite(top)) { top = parseFloat(jawnosDockTopOffset()); }
	if (!isFinite(top)) { return 0; }
	return Math.max(0, Math.round(top + height));
}

// Pure: the deeper of the two top bars, both measured from the page's top. A
// bar that is not on an edge measures 0 and claims nothing.
function jawnosTopBarLine(bar, dock) {
	bar = Math.round(+bar || 0);
	dock = Math.round(+dock || 0);
	return Math.max(0, bar, dock);
}

// Repaint the desk when the line moves. A redraw, never a transform: the
// printers hit-test the canvas's own box against clothesLinePos, so a picture
// slid by a transform would leave the ink sitting where its clicks are not.
function jawnosTopBarRedraw() {
	if (typeof graphicalize == 'function' && typeof response != 'undefined' && response && response.appts) {
		graphicalize();
		return;
	}
	if (typeof clotheslineHanger == 'function' && typeof wardrobe != 'undefined' && wardrobe) {
		clotheslineHanger(wardrobe);
	}
}

var jawnosTopBarLineBusy = false;
// Re-measure the line and let the clothesline give way to a bar that has just
// arrived, or take the room back when it tucks away. The comparison is the
// whole cost when nothing moved, so a reveal's mousemove can call this freely.
function jawnosTopBarLineApply() {
	if (jawnosTopBarLineBusy || typeof headerHeight == 'undefined') { return 0; }
	var next = jawnosTopBarLine(jawnosTaskbarEdge('top'), jawnosTopDockReach());
	if (next === headerHeight) { return 0; }
	jawnosTopBarLineBusy = true;
	headerHeight = next;
	jawnosTopBarRedraw();
	jawnosTopBarLineBusy = false;
	return next;
}

// The dock's tuck and its reveal both write the home's inline style, so that
// attribute is the one place both pass through - watching it keeps this file
// out of the side dock's own code.
function jawnosTopBarWatch() {
	if (typeof MutationObserver != 'function') { return; }
	var home = document.getElementById('pseudonym_home');
	if (!home || home.jawnosTopBarWatcher) { return; }
	home.jawnosTopBarWatcher = new MutationObserver(function () { jawnosTopBarLineApply(); });
	home.jawnosTopBarWatcher.observe(home, { attributes: true, attributeFilter: ['style'] });
}
// The window title bar's thickness: the CSS variable the navbar scales against
// and every open window's per-window geometry reads. A slider previews it live.
function jawnosWindowNavbarApply(px) {
	var v = parseInt(px, 10);
	if (isNaN(v)) { return; }
	jawnosBars.navbar = Math.max(28, v);
	document.documentElement.style.setProperty('--navbar_h', jawnosBars.navbar + 'px');
}
// The frame every window wears - the .wind::after ring, matched by the title
// bar's own edge. A slider previews it live; 0 is a bare window.
function jawnosWindowBorderApply(px) {
	var v = parseInt(px, 10);
	if (isNaN(v)) { return; }
	jawnosBars.border = Math.max(0, v);
	document.documentElement.style.setProperty('--window_border', jawnosBars.border + 'px');
}
// The colour of that frame, independent of the theme's chrome. A blank value
// leaves the property unset, so the ring and the title bar fall back to --line
// (the theme). Anything else rides the root as --window_border_colour.
function jawnosWindowBorderColourApply(colour) {
	colour = colour || '';
	jawnosBars.border_colour = colour;
	var root = document.documentElement.style;
	if (colour) { root.setProperty('--window_border_colour', colour); }
	else { root.removeProperty('--window_border_colour'); }
}
// The edge on the things you press: text buttons, the pictures that stand in
// for them, icons and the canvas clothesline. A slider previews it live; 0 is
// a bare control. The rail is canvas, so it is repainted by hand here.
function jawnosButtonBorderApply(px) {
	var v = parseInt(px, 10);
	if (isNaN(v)) { return; }
	jawnosBars.button_border = Math.max(0, v);
	document.documentElement.style.setProperty('--button_border', jawnosBars.button_border + 'px');
	jawnosButtonBorderRepaint();
}
// The colour of that same edge. A blank value leaves the property unset, so
// every control falls back to the theme's --line (and a material keeps its own
// rim on the canvas); anything else rides the root as --button_border_colour.
function jawnosButtonBorderColourApply(colour) {
	colour = colour || '';
	jawnosBars.button_border_colour = colour;
	var root = document.documentElement.style;
	if (colour) { root.setProperty('--button_border_colour', colour); }
	else { root.removeProperty('--button_border_colour'); }
	jawnosButtonBorderRepaint();
}
// The clothesline and the timeline are canvas, so a width or colour change has
// to be painted again by hand; the CSS-only surfaces follow their custom
// properties.
function jawnosButtonBorderRepaint() {
	if (typeof clotheslineHanger == 'function' && typeof wardrobe != 'undefined' && wardrobe && wardrobe.length
		&& typeof hangingClothes != 'undefined' && hangingClothes == 0) {
		clotheslineHanger(wardrobe);
	}
	// the timeline's occurrence dots wear the same edge; only the drawn layout
	// needs repainting, and only while it is the timeline
	if (typeof timelinePrinter == 'function' && typeof appts != 'undefined' && appts
		&& appts['__specs'] && localStorage.getItem('layout') == 'timeline') {
		timelinePrinter(appts);
	}
}
// The desk's corner radius. Every window frame, input, dropdown, textarea,
// button, checkbox and generic panel rounds by --jawnos-corner, which falls back
// to the Misc slider's --corner_radius. `override` marks a change made while a
// theme is in charge: it moves --jawnos-corner alone, so the Misc value is still
// there when the theme stands down. The soft clothesline pill measures the
// corner off the root, so the rail is repainted here too.
function jawnosCornerApply(px, override) {
	var v = parseInt(px, 10);
	if (isNaN(v)) { return; }
	v = Math.max(0, Math.min(28, v));
	var root = document.documentElement.style;
	if (!override) {
		jawnosBars.corner = v;
		root.setProperty('--corner_radius', v + 'px');
	}
	if (override || !jawnosBars.corner_theme) {
		root.setProperty('--jawnos-corner', v + 'px');
	}
	jawnosButtonBorderRepaint();
}
function jawnosDockTop() {
	return jawnosBars.dock == 'top';
}
function jawnosDockHidden() {
	return jawnosBars.dock == 'hidden';
}
// A dock on a side edge stacks its icons, with the search panel hidden beside
// it until the button at the foot of the stack calls it out.
function jawnosSideDock() {
	return jawnosBars.dock == 'left' || jawnosBars.dock == 'right';
}
function jawnosDockLeft() {
	return jawnosBars.dock == 'left';
}
// The dock's icons switched permanently off: the pill keeps whatever else it
// carries - the search, or nothing at all - but the icon row never shows.
function jawnosDockIconsHidden() {
	return jawnosBars.icons == 'hidden';
}
// A see-through dock on the bottom edge with the search kept elsewhere is only
// its row of faces, and each face carries its own backing: no part of the slab
// needs the foot of the screen, so a half or maximized window may run all the
// way down and sit under the row. A dock that holds the search keeps its strip
// (the input and its panel must stay reachable), and a hidden, floating or
// raised dock is not on the bottom edge at all.
function jawnosDockUnderWindow() {
	if (jawnosBars.transparent != 'on') { return false; }
	if (jawnosBars.dock != 'bottom') { return false; }
	return !$('#search_entanglement').closest('#pseudonym_home').length;
}
// What a window in a half or maximized state leaves at the foot for the dock:
// the strip a bottom dock keeps on screen while it is tucked - the search while
// the input rides the dock, otherwise the sliver the pointer rests on to call the
// icons back. A window that reached the foot would bury that strip under its own
// backing, and its own foot controls (the music player's transport row, say)
// under the dock. Nothing for any other edge, or a hidden dock, and nothing for
// a see-through dock the window may pass beneath.
function jawnosDockWindowReserve() {
	if (jawnosBars.dock == 'hidden' || jawnosBars.dock == 'floating' || jawnosSideDock() || jawnosDockTop()) { return 0; }
	if (jawnosDockUnderWindow()) { return 0; }
	return (typeof pseudonymDockStrip == 'function') ? pseudonymDockStrip() : 0;
}
function jawnosSideSearchVisible() {
	return $('#pseudonym_home').hasClass('search_open');
}
function jawnosSideSearchShow(show) {
	var home = $('#pseudonym_home');
	// only a panel that lives in the dock has anything to open: with the search
	// riding the taskbar the input is already out, so the button just searches
	if (!home.length || !$('#search_entanglement').closest('#pseudonym_home').length) { return; }
	if (show) {
		home.addClass('search_open');
		if (home.hasClass('dock_search_capsule')) { home.addClass('search_capsule_open'); }
		// the pill may be tucked away; the search rides beside it, so it has to
		// be out for the input to have somewhere to slide from
		if (typeof pseudonymSideSettle == 'function') { pseudonymSideSettle(0); }
		if (!$('#search').is(':focus')) { $('#search').focus(); }
	}
	else {
		home.removeClass('search_open').removeClass('search_capsule_open');
		$('#search').blur();
	}
}
// A handheld's search pill: the tap opens the full row (which the soft keyboard
// lifts above the keys), and a tap away or the cancel button puts it back.
function jawnosSearchCapsuleOpen(open) {
	var home = $('#pseudonym_home');
	if (!home.hasClass('dock_search_capsule')) { return; }
	if (open) {
		home.addClass('search_capsule_open');
		var input = document.getElementById('search');
		if (input && !$(input).is(':focus')) {
			try { input.focus({ preventScroll: true }); } catch (err) { input.focus(); }
		}
		// The lifted row is a control a feature should see after the keyboard
		// settles, so its own bubble can pick a side clear of the Cancel and
		// search buttons instead of hanging over them. The shell only says the
		// capsule opened; the companion owns what that means.
		setTimeout(function () {
			$(document).trigger('jawnos:search-capsule-open');
		}, 320);
	}
	else {
		home.removeClass('search_capsule_open');
		var input = document.getElementById('search');
		if (input) { input.blur(); }
	}
}
// The dock hangs at the very top of the page - below only the top taskbar -
// and clears the taskbar when the two share the bottom one. It reads the bar's
// own edge, not headerHeight: headerHeight also carries the dock's own box (see
// jawnosTopBarLine), and anchoring the dock on that would make it chase the
// room it reserves and walk down the screen a little on every settle.
function jawnosDockTopOffset() {
	return jawnosTaskbarEdge('top');
}
function jawnosDockBottomOffset() {
	return jawnosTaskbarEdge('bottom');
}

// The clock headerPrinter draws: the taskbar owns it while the bar is up.
// Checked every second by the desk/clock ticks, so avoid jQuery's :visible
// (getComputedStyle/offsetWidth): jawn-web resolves the stylesheet per
// getComputedStyle call. These are the CSS rules that hide the bar.
function jawnosClockInTaskbar() {
	var doc = document.documentElement;
	if (doc && doc.classList && doc.classList.contains('host_native_coordinator')) { return false; }
	if (document.body && document.body.classList && document.body.classList.contains('host_native_coordinator')) { return false; }
	var bar = document.getElementById('taskbar');
	if (!bar) { return false; }
	if ((bar.getAttribute('position') || '') === 'hidden') { return false; }
	return !(bar.style && bar.style.display === 'none');
}
// The clock's text: a phone's bar is narrow, so there the day of the week goes,
// the year shortens to two figures, and the date sits over the time; a desk
// keeps the one long line headerPrinter builds. The hour answers to the clock
// format setting - 24 by default, 12 for a 2:45pm face.
// One formatter per zone. `new Intl.DateTimeFormat` is the expensive half of a
// clock tick and the taskbar redraws every second; the zone only changes when
// the setting does, so the formatter is rebuilt then and reused between.
var jawnosClockFormatCache = { zone: null, fmt: null };
function jawnosClockFormatFor(zone) {
	var key = String(zone == null ? '' : zone);
	if (jawnosClockFormatCache.fmt && jawnosClockFormatCache.zone === key) {
		return jawnosClockFormatCache.fmt;
	}
	var fmt = null;
	try {
		fmt = new Intl.DateTimeFormat('en-US', {
			timeZone: zone, hour12: false,
			weekday: 'short', year: 'numeric', month: '2-digit', day: '2-digit',
			hour: '2-digit', minute: '2-digit', second: '2-digit'
		});
	} catch (e) { fmt = null; }
	jawnosClockFormatCache = { zone: key, fmt: fmt };
	return fmt;
}
function jawnosClockText(timestamp) {
	var date = new Date(timestamp);
	var pad = function (n) { return (n < 10 ? '0' : '') + n; };
	// the zone is a setting: blank means the machine's own clock, otherwise a
	// named IANA zone Intl knows. Either way the parts come from Intl, so a
	// zone change shows at once without a page reload.
	var zone = (typeof jawnos_clock_timezone != 'undefined' && jawnos_clock_timezone && jawnos_clock_timezone != 'local') ? jawnos_clock_timezone : undefined;
	var parts = null;
	try {
		var fmt = jawnosClockFormatFor(zone);
		if (fmt) {
			parts = {};
			fmt.formatToParts(date).forEach(function (p) { parts[p.type] = p.value; });
		}
	}
	catch (e) { parts = null; }
	// an engine without the named zone (or Intl at all) falls back to local
	if (!parts || !parts.hour) {
		parts = {
			weekday: dayProcessor(date.getDay()),
			year: String(date.getFullYear()),
			month: pad(date.getMonth() + 1),
			day: pad(date.getDate()),
			hour: pad(date.getHours()),
			minute: pad(date.getMinutes()),
			second: pad(date.getSeconds())
		};
	}
	var hours = parseInt(parts.hour, 10);
	if (hours == 24) { hours = 0; }
	var time;
	if (typeof jawnos_clock_format != 'undefined' && jawnos_clock_format == '12') {
		var meridiem = hours < 12 ? 'am' : 'pm';
		var face = hours % 12;
		if (face == 0) { face = 12; }
		time = face + ':' + parts.minute + ':' + parts.second + meridiem;
	}
	else {
		time = pad(hours) + ':' + parts.minute + ':' + parts.second;
	}
	var date_text = parts.month + '/' + parts.day + '/';
	if (windowPhoneChecker()) {
		return date_text + String(parts.year).slice(-2) + '<br>' + time;
	}
	return parts.weekday + ' ' + date_text + parts.year + ' ' + time;
}
// Whether the clock's face is off the present. The face is the view's centre,
// which the time machine or a timeshift moves; while either is set, the face
// wears another time and is not now. Staleness is deliberately not counted: a
// poll that has only fallen behind leaves the face where it was, so this reads
// the travel settings and never the wall clock. (A '0s' time machine is the
// present itself, and graphicalize clears it.)
function jawnosClockAstray() {
	var time_machine = localStorage.getItem('time_machine');
	if (time_machine && time_machine != '0s' && time_machine != 'in 0s' && time_machine.toLowerCase() != 'now') { return true; }
	var timeshift = parseFloat(localStorage.getItem('timeshift'));
	return isFinite(timeshift) && timeshift != 0;
}
// Light the clock's plate while the view is carried off the present - down the
// time machine or under a timeshift - so its face cannot be read as the present.
function jawnosClockAstrayApply() {
	var clock = $('#taskbar_clock');
	if (!clock.length) { return; }
	var flag = jawnosClockAstray() ? 'yes' : 'no';
	if (clock.attr('astray') != flag) { clock.attr('astray', flag); }
}
// Paint the face only when its reading moved, and as text rather than by
// rebuilding the element's HTML every second. The phone's two-line face keeps
// its <br> and updates just the text nodes that changed, so a tick never adds
// an element node (which would dirty the shared .since/.time cache).
function jawnosClockPaint(clock, text) {
	if (!clock || !clock.length) { return; }
	var el = clock[0];
	if (!el) { return; }
	var cut = text.indexOf('<br>');
	if (cut === -1) {
		if (el.textContent != text) { el.textContent = text; }
		return;
	}
	var top = text.slice(0, cut);
	var bottom = text.slice(cut + 4);
	var nodes = el.childNodes;
	if (nodes.length === 3 && nodes[0].nodeType === 3 && nodes[1].nodeType === 1 && nodes[1].nodeName === 'BR' && nodes[2].nodeType === 3) {
		if (nodes[0].nodeValue != top) { nodes[0].nodeValue = top; }
		if (nodes[2].nodeValue != bottom) { nodes[2].nodeValue = bottom; }
		return;
	}
	el.textContent = '';
	el.appendChild(document.createTextNode(top));
	el.appendChild(document.createElement('br'));
	el.appendChild(document.createTextNode(bottom));
}
// The clock is redrawn from the last timestamp it was given, so a change to its
// format shows at once rather than at the next view refresh. The astray flag
// rides along: every travel change rides a fresh render in through here anyway.
var jawnosClockStamp = null;
function jawnosClockShow(timestamp) {
	if (timestamp !== undefined && timestamp !== null) { jawnosClockStamp = timestamp; }
	if (jawnosClockStamp === null) { return; }
	// a poll must not clobber the time machine while it is being typed into
	if (jawnosClockEditing()) { jawnosClockAstrayApply(); return; }
	var text = jawnosClockText(jawnosClockStamp);
	var primary_clock = $('#taskbar_clock');
	jawnosClockPaint(primary_clock, text);
	jawnosClockAstrayApply();
	// every added taskbar carries the same face: keep its clock with the first
	var flag = primary_clock.attr('astray');
	if (typeof document == 'undefined' || typeof document.getElementsByClassName != 'function' || document.getElementsByClassName('jawnos_taskbar').length > 1) {
		$('.jawnos_taskbar').not('#taskbar').children('[data-role="clock"]').each(function () {
			var clock = $(this);
			jawnosClockPaint(clock, text);
			if (flag) {
				if (clock.attr('astray') != flag) { clock.attr('astray', flag); }
			}
			else if (clock.attr('astray') !== undefined) { clock.removeAttr('astray'); }
		});
	}
}

// The face is anchored on the view's centre as the server last read it, and then
// ticked here every second: the appointment poll only comes around every few
// seconds, which left the seconds standing between two reads. A time machine that
// names one fixed moment (a date, an event) is stationary - its face stays where
// it was put - while a relative one and the present keep moving.
var jawnosClockAnchor = null;
function jawnosClockAnchorSet(timestamp, stationary) {
	timestamp = numeral(timestamp).value();
	jawnosClockAnchor = { timestamp: timestamp, at: Date.now(), moving: !stationary };
	jawnosClockShow(timestamp);
}
function jawnosClockFaceTick() {
	if (!jawnosClockAnchor || !jawnosClockAnchor.moving) { return; }
	// the desk's own one-second tick already owns the face while it is up
	if (typeof desk_visible != 'undefined' && desk_visible) { return; }
	var stamp = jawnosClockAnchor.timestamp + (Date.now() - jawnosClockAnchor.at);
	jawnosClockShow(stamp);
	if (!jawnosClockInTaskbar() && typeof fixedTimeString == 'function') {
		var header = $('#header');
		var header_text = fixedTimeString(stamp);
		if (header.text() != header_text) { header.text(header_text); }
	}
}
if (typeof jawnos_tick_register == 'function') { jawnos_tick_register('taskbar_clock', jawnosClockFaceTick); }

// The clock doubles as a time machine: click it and type a time - "-3h", "jul
// 16", "last dec 25", "dec 25 2025 at 7:04pm" - and Enter carries the view
// there, exactly as the keyboard's #time_machine does. Escape leaves the
// view where it was; Enter or leaving the field (blur) commits, and an
// empty entry is "now". The press now
// opens the clock menu with its own time-machine field focused (clock.js),
// so both edits share the one commit below.
function jawnosClockTimeMachineCurrent() {
	var current = '';
	try { current = localStorage.getItem('time_machine') || ''; } catch (e) { current = ''; }
	if (!current) { current = $('#time_machine').val() || ''; }
	return current;
}
function jawnosClockTimeMachineCommit(value) {
	value = String(value === undefined || value === null ? '' : value).replace(/^\s+|\s+$/g, '');
	try { localStorage.setItem('time_machine', value); } catch (e) {}
	$('#time_machine').val(value);
	jawnosClockAstrayApply();
	// one fetch, the same the poll makes: the view slides to the new centre
	if (typeof calculator == 'function') { calculator(); }
	// the readings under an open window's fields follow the same centre
	if (typeof jawnosTimePreviewRefreshAll == 'function') { jawnosTimePreviewRefreshAll(); }
}
function jawnosClockEditing() {
	return $('#taskbar_clock').hasClass('editing');
}
function jawnosClockEditStart() {
	var clock = $('#taskbar_clock');
	if (!clock.length || jawnosClockEditing()) { return; }
	if (typeof jawnosTaskbarEditing == 'function' && jawnosTaskbarEditing()) { return; }
	var current = jawnosClockTimeMachineCurrent();
	clock.data('clock_html', clock.html());
	clock.addClass('editing');
	clock.html('<input type="text" class="taskbar_clock_input" placeholder="Time machine">');
	var input = clock.find('.taskbar_clock_input');
	input.val(current).focus();
	try { input[0].select(); } catch (e) {}
}
function jawnosClockEditEnd(commit) {
	var clock = $('#taskbar_clock');
	if (!jawnosClockEditing()) { return; }
	var input = clock.find('.taskbar_clock_input');
	var value = input.length ? (input.val() || '') : '';
	var saved = clock.data('clock_html');
	clock.removeClass('editing').removeData('clock_html');
	clock.html(saved === undefined ? '' : saved);
	if (commit) {
		jawnosClockTimeMachineCommit(value);
	}
	else {
		jawnosClockAstrayApply();
	}
}
// The clock's plate opens the clock menu (the time-machine field, alarm,
// stopwatch, timer and world clock) with the field focused; clock.js owns
// that menu and commits through jawnosClockTimeMachineCommit above. The
// inline press-to-type handler below is kept for any surface still editing
// the plate itself.
$(document).on('keydown keypress keyup', '.taskbar_clock_input', function (e) {
	// keep the typed keys away from the app's own shortcut handlers
	e.stopPropagation();
	if (e.type != 'keydown') { return; }
	if (e.keyCode == 13) { e.preventDefault(); jawnosClockEditEnd(true); }
	else if (e.keyCode == 27) { e.preventDefault(); jawnosClockEditEnd(false); }
});
$(document).on('focusout', '.taskbar_clock_input', function () {
	jawnosClockEditEnd(true);
});

// The desk's own #time_machine field updates on blur through its native
// change (manager.js), but Enter only counts as a commit in some engines:
// make Enter commit there too, through that same change, so both read alike.
$(document).on('keydown', '#time_machine', function (e) {
	if (e.keyCode == 13) {
		e.preventDefault();
		$(this).trigger('change');
	}
});

// The search's own home: the taskbar's right end, the start menu's header slot,
// or the dock's row. One writer, so the menu's own re-renders can call it again
// after they have swapped the header out from under it.
function jawnosSearchPlace() {
	var search = $('#search_entanglement');
	if (!search.length) { return; }
	// the menu's own chrome answers to where the search lives: the search's row
	// is reserved at its top only while the menu is the search's home
	if ($('#start_menu').length) {
		if (jawnosBars.search == 'start_menu') { $('#start_menu').addClass('search_home'); }
		else { $('#start_menu').removeClass('search_home'); }
	}
	if (jawnosBars.search == 'taskbar') {
		if (!search.closest('#taskbar').length) { search.prependTo('#taskbar'); }
	}
	else if (jawnosBars.search == 'start_menu') {
		// the menu's header reserves a slot for it; a menu without one (an older
		// cached body) still takes it at the panel's own edge
		var slot = $('#start_menu .start_menu_search_slot').first();
		if (slot.length) {
			if (search.parent()[0] !== slot[0]) { search.appendTo(slot); }
		}
		else if (!search.closest('#start_menu').length) {
			search.appendTo('#start_menu');
		}
	}
	else if (!search.closest('#pseudonym_home').length) {
		search.prependTo('#pseudonym_home');
	}
}

function jawnosBarsApply() {
	var bar = $('#taskbar');
	var dock = $('#pseudonym_home');
	if (!bar.length) { return; }

	// a bar that moves between an edge and a floating box must lose the inline
	// geometry the other placement wrote; the shell re-places a floating one below
	if (bar.attr('position') != jawnosBars.taskbar) {
		bar.css({ left: '', right: '', top: '', bottom: '', width: '', height: '', transform: '' });
	}
	bar.attr('position', jawnosBars.taskbar);
	bar.attr('autohide', jawnosBars.autohide);
	dock.toggleClass('dock_transparent', jawnosBars.transparent == 'on');
	if (dock.attr('position') != jawnosBars.dock) {
		// a move between edges drops the tuck the old edge left behind
		dock.attr('position', jawnosBars.dock).css({ top: '', bottom: '', left: '', right: '' });
		if (typeof pseudonymSideTucked != 'undefined') {
			pseudonymSideTucked = 0;
			pseudonymSideLayout = null;
		}
	}
	jawnosTopIconsApply();

	var root = document.documentElement.style;
	// The bar's height is a misc setting: the property has to be on the root
	// before anything measures the bar, or the first pass measures the default
	// 44px bar and hands the desk a line that a taller bar then covers. A top
	// bar's own edge is measured below, after this.
	root.setProperty('--taskbar_h', Math.max(24, jawnosBars.height) + 'px');

	// a taskbar on the top edge pushes the whole page down: the line the printers
	// draw, the clothesline under it and the rows below all measure from
	// headerHeight, so shifting it once moves them together. A top dock rests
	// over the same rows, so its box is part of the same line (jawnosTopBarLine).
	if (typeof headerHeight != 'undefined') {
		headerHeight = jawnosTopBarLine(jawnosTaskbarEdge('top'), jawnosTopDockReach());
	}

	// the window title bar's height rides the same way: the navbar's own CSS and
	// the per-window geometry window_maker writes both measure against it
	root.setProperty('--navbar_h', Math.max(28, jawnosBars.navbar) + 'px');
	// the window frame's own thickness, read by every window's ring and title bar
	root.setProperty('--window_border', Math.max(0, jawnosBars.border) + 'px');
	// the edge on buttons, image buttons, icons and the clothesline
	root.setProperty('--button_border', Math.max(0, jawnosBars.button_border) + 'px');
	// the desk's roundedness (a theme's own corner stays in charge until the
	// Misc slider or its Follow theme button moves it)
	jawnosCornerApply(jawnosBars.corner, false);
	// and its colour, unless the theme's --line is asked for (a blank setting)
	jawnosWindowBorderColourApply(jawnosBars.border_colour);
	jawnosButtonBorderColourApply(jawnosBars.button_border_colour);
	root.setProperty('--taskbar_top_h', jawnosTaskbarEdge('top') + 'px');
	root.setProperty('--taskbar_bottom_h', jawnosTaskbarEdge('bottom') + 'px');
	root.setProperty('--dock_top_h', jawnosDockTopOffset() + 'px');

	// the search rides in the dock, the taskbar or the start menu, wherever the
	// setting says
	jawnosSearchPlace();

	// then the bar's furniture takes its order: the search, the window list, the
	// clock and the start button are slots the edit mode drags around, and a
	// pinned app or keyboard rides among them
	jawnosTaskbarOrderApply();
	// the dock draws its own pins and widgets, and the open windows, so a bar
	// change is a dock change: rebuild the faces before the row is measured
	if (typeof jawnosDockAppsRender == 'function') { jawnosDockAppsRender(); }
	if (typeof jawnosDockWindowsRender == 'function') { jawnosDockWindowsRender(); }
	// the slot has moved, so the padlock picks which side of the start button
	// it belongs on now
	jawnosTopIconsSideApply();

	// the top dock rests tucked away - its icons above the visible edge, its
	// search strip on screen - so a fresh layout settles it there; every other
	// edge takes the plain sizing, which the settle runs itself when it takes
	var settled = (typeof pseudonymHomeTopSettle == 'function') && pseudonymHomeTopSettle();
	if (!settled && typeof pseudonymFreeSpaceFinder == 'function') { pseudonymFreeSpaceFinder(); }
	// the settle above may have moved the dock's box; the line follows it, and
	// the dock's own moves are watched from here on
	jawnosTopBarWatch();
	jawnosTopBarLineApply();
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	// a menu that is up follows its button when the bars move it
	jawnosStartMenuPlace();
	// the taskbar clock's own menu follows the clock the same way
	if (typeof jawnosClockNavPlace == 'function') { jawnosClockNavPlace(); }
	// the shell layer owns every bar beyond the first pair: where a floating
	// bar stands, which workspace is showing, and the edit handles. It runs last
	// so the legacy edge rules above cannot pull a floating bar back to an edge.
	if (typeof jawnosShellApply == 'function') { jawnosShellApply(); }
	// a bar change can move the foot a window owns (a dock's transparency, the
	// search's home, the taskbar's height or edge), so a half or maximized window
	// takes the new clearance now rather than keeping the old one
	if (typeof jawnosWindowFootApply == 'function') { jawnosWindowFootApply(); }
	// A bar that moved to the top edge also owns the ceiling. Fit every window
	// once so a title bar left over the old line is pulled back into reach.
	if (typeof windowFit == 'function') {
		$('.wind').each(function () { windowFit($(this)); });
	}
}

// The menu hangs from the button that opens it, wherever the bars have put that
// button: above it when the taskbar is along the bottom, below it in the corner
// or on a top bar, hugging whichever screen edge the button is nearest, and
// never taller than the room between the button and the far edge.
function jawnosStartMenuPlace() {
	var menu = $('#start_menu');
	var toggle = $('#start_menu_toggle').filter(':visible').first();
	if (!toggle.length) { toggle = $('.start_menu_toggle_copy:visible').first(); }
	if (!menu.length || !toggle.length || !menu.is(':visible')) { return; }
	// The button's own bar decides which way the panel opens; an added bar may
	// sit on the other edge from the page's first one, and a hidden taskbar leaves
	// the button in the top-right corner.
	var anchor_bar = toggle.closest('.jawnos_bar');
	var edge = anchor_bar.length ? (anchor_bar.attr('position') || 'bottom') : (jawnosBars.taskbar || 'bottom');
	var below = (edge != 'bottom');
	var t = toggle[0].getBoundingClientRect();
	var w = $(window).width();
	var h = $(window).height();
	// A phone gets a sheet: the panel spans the screen with a margin and stands on
	// the button's own edge - hanging under a top bar, standing on a bottom one -
	// with its height bounded by the room between the bars. The stylesheet draws
	// the same box; writing it here keeps an open menu in step when the bars move
	// under it.
	var narrow = (typeof window.matchMedia == 'function') && window.matchMedia('(max-width:620px)').matches;
	var short = (typeof window.matchMedia == 'function') && window.matchMedia('(max-height:520px)').matches;
	if (narrow || short) {
		// a short screen is a landscape phone: the sheet takes the whole room
		// between the bars instead of a portrait's 78vh
		var sheet_gap = 8;
		var sheet_room = Math.max(160, below ? (h - t.bottom - sheet_gap - 8) : (t.top - sheet_gap - 8));
		var sheet_limit = short ? sheet_room : 'min(78vh, ' + sheet_room + 'px)';
		// The sheet keeps one height whatever the page holds: a short Running list
		// must not shrink the menu. sheet_limit is a number px on a short screen,
		// a CSS length on a portrait one.
		var sheet_height = (typeof sheet_limit === 'number') ? (sheet_limit + 'px') : sheet_limit;
		menu.addClass('start_menu_sheet').toggleClass('start_menu_sheet_top', below);
		var sheet = {
			'left': '8px',
			'right': '8px',
			'width': 'auto',
			'max-width': 'none',
			'height': sheet_height,
			'max-height': sheet_height
		};
		if (below) {
			sheet['top'] = Math.round(t.bottom + sheet_gap) + 'px';
			sheet['bottom'] = 'auto';
		}
		else {
			sheet['bottom'] = Math.round(h - t.top + sheet_gap) + 'px';
			sheet['top'] = 'auto';
		}
		menu.css(sheet);
		return;
	}
	menu.removeClass('start_menu_sheet start_menu_sheet_top');
	var gap = 4;
	var menu_w = Math.min(menu.outerWidth() || 0, w);
	var left = ((t.left + (t.width / 2)) < (w / 2)) ? t.left : (t.right - menu_w);
	// a menu as wide as the screen sits flush to it rather than hanging over
	left = Math.max(0, Math.min(left, w - menu_w));
	var room = below ? (h - t.bottom - gap - 8) : (t.top - gap - 8);
	var place = {
		'left': Math.round(left) + 'px',
		'right': 'auto',
		// a sheet's fixed height is inline; the desktop panel takes its own
		// clamp height back when a resize leaves the phone breakpoint
		'height': '',
		'max-height': Math.max(160, room) + 'px'
	};
	if (below) {
		place['top'] = Math.round(t.bottom + gap) + 'px';
		place['bottom'] = 'auto';
	}
	else {
		place['bottom'] = Math.round(h - t.top + gap) + 'px';
		place['top'] = 'auto';
	}
	menu.css(place);
}

$(window).on('resize', function () {
	jawnosStartMenuPlace();
	jawnosTopIconsSideApply();
	// a narrower screen can re-wrap the dock's row, which moves the line it
	// reaches to
	jawnosTopBarLineApply();
});

// The bars slide into their places only once the desk has settled: the first
// layout must not animate the dock out from under its own starting place, so
// the class that turns the transitions on is hung after that pass has landed.
$(document).ready(function () {
	setTimeout(function () {
		if (document.body) { document.body.classList.add('jawnos_shell_ready'); }
	}, 80);
});

// The icons the top-right corner used to wear alone: while the taskbar stands
// they ride inside it at its right end, beside the clock, and with the bar
// hidden the corner takes them back.
function jawnosTopIconsApply() {
	var icons = $('#lock_session, #start_menu_toggle');
	if (!icons.length) { return; }
	if (jawnosBars.taskbar == 'hidden') {
		icons.appendTo('#top_right_buttons');
	}
	else {
		icons.appendTo('#taskbar_icons');
	}
	jawnosTopIconsSideApply();
}


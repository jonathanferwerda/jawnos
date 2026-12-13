// ---- per-window zoom --------------------------------------------------------
// The whole-manager zoom (Display -> Zoom, `html { zoom: N% }`) scales every
// window at once. This is the other half: Ctrl+Shift+plus/minus scales the
// contents of the window in front, and the rest of the desk stays put. The
// window keeps its frame, position and size: the CSS in manager.css zooms the
// .window_contents and counters only its pixel lengths (the navbar tuck) by
// the reciprocal factor, carried on the window as --window_zoom /
// --window_zoom_inv. Percentages resolve against the unzoomed window, so the
// contents - and every container inside them - keep their painted size while
// their words and pixel-sized chrome scale. The
// choice is remembered per app in this browser's localStorage.
//
// A full-viewport window is sized against the glass; its own 100% is the window,
// so it is left to the Display zoom, which scales everything.

var jawnos_window_zoom_min = 60;
var jawnos_window_zoom_max = 200;
var jawnos_window_zoom_step = 10;

function jawnosWindowZoomKey(app) {
	return 'jawnos_window_zoom_' + String(app || '');
}

function jawnosWindowZoomGet(app) {
	var pct = 100;
	try { pct = parseInt(localStorage.getItem(jawnosWindowZoomKey(app)), 10); } catch (e) { pct = 100; }
	if (!isFinite(pct) || pct < jawnos_window_zoom_min || pct > jawnos_window_zoom_max) { pct = 100; }
	return pct;
}

function jawnosWindowZoomEligible(win) {
	if (!win || !win.length) { return false; }
	var app = String(win.attr('app') || '');
	// A dialog is a transient card, not an app with a remembered size.
	if (app === '' || app === 'dialog') { return false; }
	// A full-viewport window is measured against the glass; scaling it would put
	// its edges off screen. The Display zoom still scales it with the page.
	if (win.hasClass('window_full_viewport') || win.hasClass('window_music_full')) { return false; }
	if (document.body.classList.contains('full_app_mode') && win.hasClass('full_app_window')) { return false; }
	return true;
}

function jawnosWindowZoomApply(win) {
	var w = (win && win.jquery) ? win : $(win);
	if (!w.length) { return; }
	var app = String(w.attr('app') || '');
	if (!app) { return; }
	var pct = jawnosWindowZoomGet(app);
	if (pct === 100 || !jawnosWindowZoomEligible(w)) {
		w.removeAttr('data-window-zoom').css('zoom', '');
		if (w[0] && w[0].style && w[0].style.setProperty) {
			w[0].style.setProperty('--window_zoom', '');
			w[0].style.setProperty('--window_zoom_inv', '');
		}
		return;
	}
	// The window itself is never zoomed - that would resize it. It carries the
	// factor for its contents (see manager.css); setProperty keeps the custom
	// properties unitless numbers.
	w.attr('data-window-zoom', pct).css('zoom', '');
	if (w[0] && w[0].style && w[0].style.setProperty) {
		w[0].style.setProperty('--window_zoom', String(pct / 100));
		w[0].style.setProperty('--window_zoom_inv', String(100 / pct));
	}
}

function jawnosWindowZoomSet(app, pct) {
	if (!app) { return; }
	pct = parseInt(pct, 10);
	if (!isFinite(pct)) { pct = 100; }
	if (pct < jawnos_window_zoom_min) { pct = jawnos_window_zoom_min; }
	if (pct > jawnos_window_zoom_max) { pct = jawnos_window_zoom_max; }
	try {
		if (pct === 100) { localStorage.removeItem(jawnosWindowZoomKey(app)); }
		else { localStorage.setItem(jawnosWindowZoomKey(app), String(pct)); }
	} catch (e) { /* a denied store still zooms this page */ }
	$('.wind').filter(function () { return String($(this).attr('app') || '') === app; })
		.each(function () { jawnosWindowZoomApply($(this)); });
}

// The window in front: the one the focus is in, else the topmost window on
// screen. A dialog is skipped so the shortcut never changes a card the person
// is only passing through.
function jawnosWindowZoomTarget() {
	var active = document.activeElement;
	if (active && active.closest) {
		var owner = active.closest('.wind');
		if (owner && $(owner).attr('app') && (typeof jawnosWindowOnScreen !== 'function' || jawnosWindowOnScreen(owner))) {
			return $(owner);
		}
	}
	var pick = $();
	var best = -Infinity;
	$('.wind[app]').each(function () {
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var z = parseInt($(this).css('z-index'), 10);
		if (!isFinite(z)) { z = 0; }
		if (!pick.length || z >= best) { best = z; pick = $(this); }
	});
	return pick;
}

$(document).on('keydown.jawnos_window_zoom', function (e) {
	if (!(e.ctrlKey || e.metaKey) || !e.shiftKey || e.altKey) { return; }
	var key = e.key || '';
	var code = e.code || '';
	var dir = 0;
	if (key === '+' || key === '=' || code === 'Equal' || code === 'NumpadAdd') { dir = 1; }
	else if (key === '-' || key === '_' || code === 'Minus' || code === 'NumpadSubtract') { dir = -1; }
	else if (key === '0' || key === ')' || code === 'Digit0' || code === 'Numpad0') { dir = 0; }
	else { return; }
	var win = jawnosWindowZoomTarget();
	if (!win.length || !jawnosWindowZoomEligible(win)) { return; }
	var app = String(win.attr('app') || '');
	if (!app) { return; }
	e.preventDefault();
	e.stopPropagation();
	var now = jawnosWindowZoomGet(app);
	var next = (dir === 0) ? 100 : now + (dir * jawnos_window_zoom_step);
	if (next === now) { return; }
	jawnosWindowZoomSet(app, next);
	if (typeof jawnosUpdateNote === 'function') {
		var say = 'Contents ' + next + '%';
		jawnosUpdateNote((typeof jawnosT === 'function') ? jawnosT(say) : say);
	}
});

// Windows restored before this part ran, or drawn by a path that did not call
// the apply hook, still come up at their remembered size.
$(function () {
	$('.wind[app]').each(function () { jawnosWindowZoomApply($(this)); });
});

// Tuning lives in the stylesheet (manager.css); these two wrappers let a part
// loaded on its own (a test harness, or a bundle from before the reader landed)
// fall back to the value the code has always used.
function jawnosWindowFitTune(name, fallback) {
	return (typeof jawnosWindowTune == 'function') ? jawnosWindowTune(name, fallback) : fallback;
}
function jawnosWindowFitTuneText(name, fallback) {
	return (typeof jawnosWindowTuneText == 'function') ? jawnosWindowTuneText(name, fallback) : fallback;
}

// A window painted from a stored shell is a DOM clone: the capture marks it, and
// jQuery UI's widget lives in data a clone does not carry. The marker, not the
// leftover `ui-draggable` class, is what says the window came from the store.
function jawnosWindowStoredShell(win) {
	var el = $(win)[0];
	if (!el || !el.getAttribute) { return false; }
	return el.getAttribute('data-stored-shell') === '1';
}

function windowMinimizer(timestamp,app) {
	var win = $('#window_' + timestamp);
	if (app) {
		win = $('.wind[app="' + app + '"]');
	}
	if (win.is(':visible')) {
		// the effect owns the hide while it plays, so the size the taskbar keeps is
		// read while the window still has one (a 50% width reads as 50 on a hidden
		// element, which is not the size to come back to); with effects off the
		// hide happens here, as it always did
		var effecting = (typeof jawnosWindowMinimizeOut == 'function') && jawnosWindowMinimizeOut(win);
		if (!effecting) { win.hide(); }
		win.attr('view', 'minimized');
		if (win.length && typeof windowEventSend == 'function') { windowEventSend('minimize', win.attr('app'), win.attr('id')); }
		var tnh = win.height();
		var tnw = win.width();

		jawnosWindowSizeSet(timestamp, 'h', tnh);
		jawnosWindowSizeSet(timestamp, 'w', tnw);
		// a minimised window leaves the visible pile: release its slot so the pile
		// closes up and a new window is not stepped down by a hidden one; restoring
		// joins it to the active pile. No-op on a phone, or a pinned/free window.
		if (typeof windowTiledLeave === 'function') { windowTiledLeave(win, false); }

	} else { 
		$('#window_contents_' + timestamp).show();
		if (windowPhoneChecker()) { 
			$('#window_contents_' + timestamp).css({'overflow': 'scroll'});
		}

		var tnh = jawnosWindowSizeGet(timestamp, 'h');
		var tnw = jawnosWindowSizeGet(timestamp, 'w');
		// a phone comes back the glass, not the pixel width it was saved at: that
		// width is a layout measurement the page zoom would paint past the screen
		$('#window_' + timestamp).css({'height': tnh, 'width': (windowPhoneChecker() ? '100%' : tnw) });
		if (typeof jawnosWindowRestoreIn == 'function') { jawnosWindowRestoreIn(win); }
		if (win.length && typeof windowEventSend == 'function') { windowEventSend('restore', win.attr('app'), win.attr('id')); }
		if (typeof windowTiledJoinActive === 'function') { windowTiledJoinActive(win); }
	}
	windowDimensionSetter(win);
	// the window that steps forward or away from the front owns the keyboard cue
	if (typeof jawnosWindowFocusApply == 'function') { jawnosWindowFocusApply(); }
}

// The box the half snap takes: from the header's own line to the foot the desk
// leaves free, half the screen wide, on the named side. windowHalfski applies
// it and the drag preview draws it, so the highlight is exactly where the
// window will land.
//
// A pixel length inside the page is painted through the page's UI zoom, but
// $(window).width()/height() report the viewport in real screen pixels. Writing
// half of the viewport straight into a CSS length therefore paints past the
// visual middle when the zoom is not 100%, so every measurement here is divided
// by the zoom factor first: the half is half of what the person can see.
function windowHalfDesk() {
	var zoom = (typeof jawnosZoomFactor == 'function') ? jawnosZoomFactor() : 1;
	if (!(zoom > 0)) { zoom = 1; }
	return { width: $(window).width() / zoom, height: $(window).height() / zoom, zoom: zoom };
}

function windowHalfRect(side) {
	// the top sits flush under a taskbar on the top edge - headerHeight is the
	// bar's own height - so the titlebar is not tucked under the bar. (The old
	// reservedSpots['header'] + 2 left a 2px overlap.)
	var ok = (typeof headerHeight != 'undefined') ? headerHeight : (reservedSpots['header'] || 0);
	var desk = windowHalfDesk();
	var ww = desk.width;
	// The half window reaches the foot of the screen, stopping only for what
	// holds the bottom edge: a bottom taskbar, and the strip a bottom dock keeps
	// on screen while it is tucked (windowBottomClearance carries both). That
	// leaves the dock's reach on screen instead of burying it - and the window's
	// own foot controls, which sit at its very bottom, clear the dock instead of
	// hiding under it. While the search rides the dock its panel may be out, so
	// the foot also stops on the dock's own top edge. A see-through dock that keeps
	// the search elsewhere leaves no strip, so nothing is added for it and the
	// half runs under its faces. The dock's offset is a painted length already,
	// so it is not divided again.
	var foot = desk.height - windowBottomClearance();
	var search_in_dock = $('#search_entanglement').closest('#pseudonym_home').length > 0;
	var dock_on_bottom = (typeof jawnosDockTop == 'function' && !jawnosDockTop())
		&& (typeof jawnosSideDock == 'function' && !jawnosSideDock())
		&& (typeof jawnosDockHidden == 'function' && !jawnosDockHidden());
	if (search_in_dock && dock_on_bottom) {
		var dock = $('#pseudonym_home');
		if (dock.length) { foot = Math.min(foot, dock.offset().top); }
	}
	var right = (side == 'right');
	return {
		side: right ? 'right' : 'left',
		left: right ? (ww / 2) : 0,
		top: ok,
		width: ww / 2,
		height: foot - ok,
		// the factor the measurement was divided by, so the snap can write the
		// same half as a share of the viewport rather than half of its pixels
		zoom: desk.zoom
	};
}

// The half a window stands in. windowDimensionSetter classifies the same way,
// but a restored window is fitted before it is classified: its saved box is
// already the half, so windowFit has to read the side from there too.
function windowHalfSide(win, left, width) {
	win = $(win);
	var view = win.attr('view');
	if (view == 'left' || view == 'right') { return view; }
	var ww = windowHalfDesk().width;
	if (!ww) { return ''; }
	// windowFit already measured the box it is about to fit
	if (left === undefined) { left = parseFloat(win.css('left')); }
	if (width === undefined) { width = win.width(); }
	if (!isFinite(left) || !isFinite(width)) { return ''; }
	var right = left + width;
	if (right >= ww - 1 && left >= (ww / 2 - 5) && left <= (ww / 2 + 5)) { return 'right'; }
	if (left <= 1 && right >= (ww / 2 - 5) && right <= (ww / 2 + 5)) { return 'left'; }
	return '';
}

// The band at either edge that owns a drop as the half snap. It is a short
// reach in from the edge itself - not a share of the desk - so a window moved
// toward a side to sit nearer it is not snapped in half by accident. The
// highlight (windows.js windowTiledPreview), the drop (windowHalfski) and the
// drag stop all ask this, so what is drawn is what happens.
var JAWNOS_HALF_EDGE = 32;

function windowHalfEdgeAt(x) {
	if (typeof x != 'number' || !isFinite(x)) { return ''; }
	var ww = windowHalfDesk().width;
	if (!ww) { return ''; }
	var edge = jawnosWindowFitTune('--window_half_edge', JAWNOS_HALF_EDGE);
	if (x <= edge) { return 'left'; }
	if (x >= ww - edge) { return 'right'; }
	return '';
}

function windowHalfski(win,side) {

	var mouse = { x: null, y: null };
	if (!side) {
		mouse = mouse_position();
	}
	if (!windowPhoneChecker()) {
		var to = side || windowHalfEdgeAt(mouse.x);
		if (to) {
			var box = windowHalfRect(to);
			// The frame the hand let go of, measured before the box changes: the
			// half grows out of this rectangle rather than resizing in place.
			var before = null;
			var el = win[0];
			if (el && el.getBoundingClientRect) {
				var measured = el.getBoundingClientRect();
				if (measured && measured.width && measured.height) { before = measured; }
			}
			// A pixel width is painted through the page's UI zoom, so it is written
			// as the half the person can see, not half a viewport's screen pixels.
			var half_percent = Math.round(5000 / box.zoom) / 100;
			if (!(half_percent > 0 && half_percent < 100)) { half_percent = 50; }
			win.css({
				'position':'fixed',
				'height': box.height,
				'width': '50%',
				'left': (to == 'right') ? half_percent + '%' : '0%',
				'top': box.top
			});
			windowDimensionSetter(win);
			// The CSS box above is already the final half; the motion is a
			// transform only, so free_dimensions and the half highlight see it.
			if (typeof jawnosWindowHalfSnap == 'function') { jawnosWindowHalfSnap(win, before); }
			return;
		}
		windowDimensionSetter(win);
	}
}

// A half-snapped associate is not a `.wind`, so windowFit never sees it. Keep
// its half on the glass when the desk is resized, with the same box the drop
// used. It is the associate's own fit; the window fit above is unchanged.
function windowAssociateFit() {
	$('.assistant_view[view="left"], .assistant_view[view="right"]').each(function () {
		if (typeof windowHalfRect !== 'function') { return; }
		var side = $(this).attr('view');
		var box = windowHalfRect(side);
		$(this).css({
			'left': box.left + 'px',
			'top': box.top + 'px',
			'width': box.width + 'px',
			'height': box.height + 'px',
			'right': 'auto',
			'bottom': 'auto',
			'max-height': Math.max(180, box.height) + 'px'
		});
	});
}

// The half snap grows out of the frame the window was dropped with. The CSS box
// is already the half, so a transform maps that half back onto the release
// rectangle and settles to identity: the window travels and stretches from
// where the hand let go instead of resizing where it stood. Only transform
// animates and the layout box is never written, so free_dimensions keeps the
// exact pre-snap width/height the drag-out restores, and the final box is the
// half to the pixel.
function jawnosWindowHalfSnap(win, before) {
	if (!win || !win.length || !before || !(before.width > 0) || !(before.height > 0)) { return false; }
	// the off level and a reduced-motion desk get the half with no motion at all
	if (typeof jawnosWindowEmergeLevel == 'function') {
		if (jawnosWindowEmergeLevel() == 'off') { return false; }
	}
	else if (typeof jawnosWindowEffectsOn == 'function' && !jawnosWindowEffectsOn()) {
		return false;
	}
	if (typeof jawnosWindowEmergeReduced == 'function' && jawnosWindowEmergeReduced()) { return false; }
	var el = win[0];
	if (!el || typeof el.animate != 'function' || !el.getBoundingClientRect) {
		if (typeof jawnosWindowEffect == 'function') { jawnosWindowEffect(win, 'stretch'); }
		return false;
	}
	// a wobble transform would be inside the measured box; the snap replaces it
	if (typeof jawnosWindowEffectCancel == 'function') { jawnosWindowEffectCancel(el); }
	var after = el.getBoundingClientRect();
	if (!after || !after.width || !after.height) { return false; }
	// the rect is display-zoomed; a transform is written in the root's units
	var zoom = (typeof jawnosWindowEmergeZoom == 'function') ? jawnosWindowEmergeZoom(null, after) : 1;
	if (!(zoom > 0)) { zoom = 1; }
	var sx = before.width / after.width;
	var sy = before.height / after.height;
	var dx = (before.left - after.left) / zoom;
	var dy = (before.top - after.top) / zoom;
	if (Math.abs(dx) < 0.5 && Math.abs(dy) < 0.5
		&& Math.abs(sx - 1) < 0.005 && Math.abs(sy - 1) < 0.005) { return false; }
	var level = (typeof jawnosWindowEmergeLevel == 'function') ? jawnosWindowEmergeLevel() : 'medium';
	var shape = (typeof jawnosWindowEmergeShape != 'undefined' && jawnosWindowEmergeShape[level])
		? jawnosWindowEmergeShape[level] : { retarget: 220 };
	var duration = Math.max(120, Math.round(shape.retarget || 220));
	el.style.transformOrigin = '0 0';
	el.jawnosHalfSnapOrigin = true;
	var anim = el.animate([
		{ transform: 'translate(' + jawnosHalfRound(dx) + 'px, ' + jawnosHalfRound(dy) + 'px) scale(' + jawnosHalfRound(sx) + ', ' + jawnosHalfRound(sy) + ')' },
		{ transform: 'translate(0px, 0px) scale(1, 1)' }
	], {
		duration: duration,
		easing: 'cubic-bezier(.2,.85,.25,1)',
		fill: 'both'
	});
	// the emerge teardown owns the one-shot animation slot, so a drag or a
	// minimize cancels this the same way it cancels a window still pouring out
	el.jawnosEmergeWindowAnim = anim;
	var finish = function () {
		if (el.jawnosHalfSnapOrigin) {
			el.style.transformOrigin = '';
			el.jawnosHalfSnapOrigin = false;
		}
	};
	anim.onfinish = finish;
	anim.oncancel = finish;
	return true;
}

function jawnosHalfRound(value) {
	return Math.round(value * 1000) / 1000;
}

// A phone's touch can end a drag without the browser synthesizing the click
// the other title-bar controls already listen for, so Maximize answers the
// touchend itself. preventDefault keeps a successful touchend from also firing
// a click, exactly as Restore, Minimize and Close do.
$(document).on('click touchend', '.maximize_button', function(e) {
	e.stopPropagation();
	e.preventDefault();
	var timestamp = $(this).closest('.wind').attr('timestamp');
	var app = $(this).closest('.wind').attr('app');
	windowMaximizer(timestamp,app);
});

function windowMaximizer(timestamp, app) {
	var win = $('#window_' + timestamp );
	// A phone's maximize is a box of its own too: keep the box it leaves, so
	// Restore gives back the size the person had (and where they had dragged
	// it) instead of a fixed 500px. A re-fit through jawnosWindowFootApply
	// finds Restore already showing, so it does not overwrite the saved box
	// with the maximized one.
	if (windowPhoneChecker() && win.length && !win.find('.restore_button').is(':visible')) {
		win.attr('free_dimensions', JSON.stringify({
			width: win.css('width'),
			height: win.css('height'),
			top: win.css('top'),
			left: win.css('left')
		}));
	}
	$('#window_' + timestamp + '_restore').show();
	$('#window_' + timestamp + '_maximize').hide();
	var box = windowMaxRect();
	win.css({ 
		'position':'fixed', 
		'height': box.height, 
		'width': box.width,
		'left': box.left,
		'top': box.top
	});
	$('#window_contents_' + timestamp ).css({ 'width': '100%' });
	windowDimensionSetter($('#window_' + timestamp ));
	if (typeof jawnosWindowEffect == 'function') { jawnosWindowEffect(win, 'stretch'); }
}

// The box a maximized window takes: from the top limit to the foot clearance - a
// bottom taskbar and the strip a bottom dock keeps on screen - so no band of
// desktop shows beneath it and its own foot controls clear the dock. A
// see-through dock that keeps the search elsewhere leaves no strip, so the
// window runs to the foot of the screen under it. The old fixed percentages left
// that band (and overran the foot on a short screen). A phone takes the same
// measured box as the desk, full width: the phone's normal window is already the
// glass, so a narrower or shorter "maximize" would not be a maximize at all.
// windowMaximizer applies this box and a bar change re-fits with it, so the two
// can never disagree.
function windowMaxRect() {
	var top = windowTopLimit();
	var desk = windowHalfDesk();
	return {
		left: '0px',
		top: top,
		width: '100%',
		height: Math.max(200, desk.height - top - windowBottomClearance()) + 'px'
	};
}
// The foot a window owns can move without the window being touched: the dock's
// Transparent row, the search moving in or out of the dock, the taskbar's height
// or edge. A half or maximized window is re-fitted through the same helpers that
// placed it, so its foot follows the new clearance instead of keeping the screen
// the desk had when it was snapped. A window whose foot is already right is left
// alone, and a window filling the whole glass keeps its own box.
function jawnosWindowFootApply() {
	$('.wind').each(function () {
		var win = $(this);
		var view = win.attr('view');
		if (view != 'max' && view != 'left' && view != 'right') { return; }
		if (!win.is(':visible') || win.hasClass('window_full_viewport') || win.hasClass('window_music_full')) { return; }
		var wanted = (view == 'max') ? windowMaxRect().height : windowHalfRect(view).height;
		var current = (win[0] && win[0].style) ? win[0].style.height : '';
		var a = parseFloat(wanted);
		var b = parseFloat(current);
		if (isFinite(a) && isFinite(b) && Math.abs(a - b) < 0.5) { return; }
		if (view == 'max') { windowMaximizer(win.attr('timestamp'), win.attr('app')); }
		else { windowHalfski(win, view); }
	});
}

function windowRestore(timestamp,app) {
	var win = $('#window_' + timestamp + '');


	$('#window_' + timestamp + '_maximize').show(); 
	$('#window_' + timestamp + '_restore').hide(); 
	if (windowPhoneChecker()) {
		// A phone's maximize saves the box it left in free_dimensions; give
		// that box back, including where the window had been dragged. With no
		// saved box (a window maximized before a reload, say) come back at the
		// phone's ordinary height rather than a fixed pixel size.
		if (win.attr('free_dimensions')) {
			var pd = JSON.parse(win.attr('free_dimensions'));
			win.css({ 'position':'fixed', 'height': pd.height, 'width': pd.width, 'top': pd.top, 'left': pd.left });
			win.removeAttr('free_dimensions');
		} else {
			win.css({ 'position':'fixed', 'height': '71.28%', 'width': '100%' });
		}
	} else {
		if (win.attr('free_dimensions')) {
			var d = JSON.parse(win.attr('free_dimensions'));
			win.css({ 'position':'fixed', 'height': d.height, 'width': d.width, 'top': d.top, 'left': d.left });
		} else {
			win.css({ 'position':'fixed', 'height': '500px', 'width': '450px' });
		}
	}
	windowDimensionSetter(win);
	if (typeof jawnosWindowEffect == 'function') { jawnosWindowEffect(win, 'in'); }
}

// ---------------------------------------------------------------- the whole glass
//
// A window can be given the whole screen, over the dock and the taskbar, with
// its own title bar put away. The button lives beside the pin, in the title
// bar; because that bar is hidden while the window fills the screen, the way
// back waits in the very top right corner and shows itself when the pointer
// reaches it. The box the window leaves is kept on the element, so leaving
// puts it back exactly where it was, whether it had been tiled or maximised.
function jawnosWindowFullViewportBox(win) {
	return {
		left: win.css('left'),
		top: win.css('top'),
		width: win.css('width'),
		height: win.css('height')
	};
}

// Back leaves the whole glass. Entering pushes one history entry (the first
// window only), so every Back reaches this page as a popstate: a phone browser
// or the desk WebView walks its history, and the single-app activity asks
// jawnosAppBack, which calls windowFullViewportBack below. Leaving by the
// corner button pops that entry again (history.back), and the popstate it
// raises is counted and ignored, so the stack stays balanced either way and a
// second Back goes on to whatever it meant before.
var jawnos_window_full_viewport_armed = false;
var jawnos_window_full_viewport_quiet_pops = 0;

function jawnosWindowFullViewportRestore(win) {
	win = $(win);
	if (!win.length || !win.hasClass('window_full_viewport')) { return; }
	var box = win.data('window-full-viewport-box');
	win.removeClass('window_full_viewport').removeData('window-full-viewport-box');
	if (box) {
		win.css({ 'position': 'fixed', 'left': box.left, 'top': box.top, 'width': box.width, 'height': box.height });
		windowDimensionSetter(win);
		// A box saved before a bar moved to the top edge can put the title bar
		// under it; the fit pulls the window back onto the desk.
		windowFit(win);
	}
	if (typeof jawnosWindowEffect == 'function') { jawnosWindowEffect(win, 'stretch'); }
}

// Put every whole-glass window back. consumed is true when the Back that
// brought us here already popped our entry (a popstate), false when the
// caller intercepted the press before any history moved (jawnosAppBack), in
// which case our entry is popped here. True when the press was spent: a
// whole-glass window left, or a stale entry (its window closed while full) was
// cleared, so the caller must not spend the same Back twice.
function jawnosWindowFullViewportOut(consumed) {
	var wins = $('.wind.window_full_viewport');
	var armed = jawnos_window_full_viewport_armed;
	jawnos_window_full_viewport_armed = false;
	wins.each(function () { jawnosWindowFullViewportRestore($(this)); });
	if (armed && !consumed) {
		jawnos_window_full_viewport_quiet_pops++;
		try { history.back(); } catch (e) {}
	}
	return wins.length > 0 || armed;
}

function windowFullViewportBack() {
	return jawnosWindowFullViewportOut(false);
}

$(window).on('popstate', function () {
	if (jawnos_window_full_viewport_quiet_pops > 0) {
		jawnos_window_full_viewport_quiet_pops--;
		return;
	}
	jawnosWindowFullViewportOut(true);
});

function windowFullViewportEnter(win) {
	win = $(win);
	if (!win.length || win.hasClass('window_full_viewport')) { return; }
	// A window a launcher dealt as the whole glass (full_app_window, or a
	// standalone controller/games page) already fills the screen: the control
	// is hidden there and a script or a queued press must not put it back over
	// the app. A phone's desk is not a launcher shell, though - jawnosLauncherShell
	// reads every phone as one for the ?open= deal, and refusing here made the
	// window menu's Full screen do nothing on a phone.
	if (win.hasClass('full_app_window')) { return; }
	try {
		if (/^\/manager\/(?:controller|games)(?:\/|$)/.test(location.pathname.replace(/\/+$/, ''))) { return; }
	} catch (e) {}
	var first = !$('.wind.window_full_viewport').length;
	win.data('window-full-viewport-box', jawnosWindowFullViewportBox(win));
	win.addClass('window_full_viewport');
	// entered with the keys already up (their field is in this window): give
	// up their band at once, as windowFit would on the next reserve
	if ($('body').hasClass('soft_kb_open')) { win.addClass('soft_kb_shrunk_full'); }
	if (first && !jawnos_window_full_viewport_armed) {
		jawnos_window_full_viewport_armed = true;
		try {
			history.pushState({ jawnosWindowFullViewport: true }, '', location.href);
		} catch (e) {
			jawnos_window_full_viewport_armed = false;
		}
	}
	if (typeof jawnosWindowEffect == 'function') { jawnosWindowEffect(win, 'stretch'); }
}

function windowFullViewportLeave(win) {
	win = $(win);
	if (!win.length || !win.hasClass('window_full_viewport')) { return; }
	jawnosWindowFullViewportRestore(win);
	if (jawnos_window_full_viewport_armed && !$('.wind.window_full_viewport').length) {
		jawnos_window_full_viewport_armed = false;
		jawnos_window_full_viewport_quiet_pops++;
		try { history.back(); } catch (e) {}
	}
}

$(document).on('click', '.fullview_button', function(e) {
	e.preventDefault();
	e.stopPropagation();
	windowFullViewportEnter($(this).closest('.wind'));
});

$(document).on('click', '.fullview_exit_button', function(e) {
	e.preventDefault();
	e.stopPropagation();
	windowFullViewportLeave($(this).closest('.wind'));
});

function windowRestorer(timestamp,app) {
	var win = $('#window_' + timestamp);
	if (app) {
		win = $('.wind[app="' + app + '"]');
	}
	if (!win.is(':visible') || (typeof jawnosWindowEffectLeaving == 'function' && jawnosWindowEffectLeaving(win))) {
		if (win.length == 0) {
			if ($('.wind[app="' + app + '"]').length == 0) {
				appointmentGrabber(app);
			//	$('#window_icon_' + timestamp).remove();
			}
			else {
				win.show();
			}
		}
		else {
			win.show();
		}
		win.attr('visible', 'yes');
		if (typeof windowTiledJoinActive === 'function') { windowTiledJoinActive(win); }
		if (typeof jawnosWindowRestoreIn == 'function') { jawnosWindowRestoreIn(win); }
	}
	else {
		// the taskbar tile's own toggle hides through here too
		if (!(typeof jawnosWindowMinimizeOut == 'function' && jawnosWindowMinimizeOut(win))) { win.hide(); }
		win.attr('visible', 'no');
		if (typeof windowTiledLeave === 'function') { windowTiledLeave(win, false); }
	}
	windowDimensionSetter(win);
	if (typeof jawnosWindowFocusApply == 'function') { jawnosWindowFocusApply(); }

}

var reservedSpots = {};

// Move mode: a window put into it is dragged from anywhere on it (not just its
// navbar) for one move, or until it is turned off again from the window's menu.
// Only one window moves at a time.
var jawnos_move_app = null;
function jawnosWindowMoveMode(app) {
	if (jawnos_move_app && jawnos_move_app != app) { jawnosWindowMoveModeOff(jawnos_move_app); }
	if (jawnos_move_app == app) { jawnosWindowMoveModeOff(app); return; }
	var win = $('.wind[app="' + app + '"]');
	if (!win.length) { return; }
	jawnos_move_app = app;
	windowDraggable(win);
	if (win.hasClass('ui-draggable')) { win.draggable('option', 'handle', false); }
	win.addClass('window_move_mode');
	win.off('dragstop.jawnos_move').on('dragstop.jawnos_move', function () { jawnosWindowMoveModeOff(app); });
}
function jawnosWindowMoveModeOff(app) {
	var win = $('.wind[app="' + app + '"]');
	win.removeClass('window_move_mode');
	if (win.hasClass('ui-draggable')) { win.draggable('option', 'handle', '.top_navbar'); }
	win.off('dragstop.jawnos_move');
	if (jawnos_move_app == app) { jawnos_move_app = null; }
}

function windowDraggable(win) {
	// jQuery UI keeps the live widget in jQuery data, which a clone does not
	// carry. A window painted from a stored shell is a clone of the DOM it was
	// copied from: it wears `ui-draggable` but has no widget. The store marks the
	// clone (`data-stored-shell`), and that data, not the leftover class, decides
	// whether the title bar is rebuilt; the live widget always wins.
	var live = win.data('ui-draggable');
	if (!live) {
		if (jawnosWindowStoredShell(win)) {
			try { win.draggable('destroy'); } catch (e) {}
			win.removeClass('ui-draggable');
		}

		// where the pointer went down and the box the window left: a click on the
		// title bar also starts and stops a drag, and only a real move takes the
		// window out of the tile. The box is the stack ground while the window is
		// outside its own place, so dragging back over it can still join. The pile
		// it was picked up from is named here too; the preview and the drop both
		// need it to tell a homecoming from a window that arrived free.
		var dragFrom = null;
		var dragFromTile = null;
		var dragFromStack = null;
		// when the press went down: a title-bar tap starts and stops a drag too,
		// and only a press that did not move is read as a click.
		var dragStartedAt = 0;
		// the windows below it in the same pile: they travel with it, so a pile
		// cannot be cut in half by moving its head
		var dragGroup = [];

		win.draggable({
			// the app icon opens the window menu: a press on it must not start the
			// title-bar drag, or a phone's tap never reaches the click
			cancel: 'input,textarea,button,select,option,.window_icon_holder,.window_icon,.save_appointment,.app_act,.edit_app,.delete_app,.delete_location,.minimize_button,.restore_button,.maximize_button,.close_button',
			handle: '.top_navbar',
			start: function(p,ui) {
				dragFrom = { x: p.pageX, y: p.pageY };
				windowTiledDragging = true;
				dragFromStack = (windowTiledSlot(win) >= 0) ? windowTiledStackId(win) : null;
				dragGroup = [];
				var startSlot = windowTiledSlot(win);
				var startTop = parseFloat(win.css('top')) || 0;
				if (startSlot >= 0) {
					$('.wind').each(function() {
						if (this === win[0]) { return; }
						if (windowTiledStackId(this) !== dragFromStack) { return; }
						// the cascade below the held window is the block, read down the y
						// axis: grabbing the top-most window takes the whole pile with it
						if ((parseFloat($(this).css('top')) || 0) <= startTop) { return; }
						dragGroup.push({ el: this, left: parseFloat($(this).css('left')) || 0, top: parseFloat($(this).css('top')) || 0, width: parseFloat($(this).css('width')) || 0, height: parseFloat($(this).css('height')) || 0 });
					});
					dragGroup.sort(function(a, b) { return a.top - b.top; });
				}
				dragStartedAt = Date.now();
				// A window wearing a snapped view is a whole-screen shape; dragging it
				// gives back the size it had before it was snapped, under the pointer,
				// so it can leave the edge at the size the person knew. Dropped on an
				// edge, windowHalfski snaps it again; anywhere else it stays free.
				var snapped = win.attr('view');
				if ((snapped == 'max' || snapped == 'left' || snapped == 'right') && win.attr('free_dimensions')) {
					var d = JSON.parse(win.attr('free_dimensions'));
					var home_left = parseFloat(win.css('left')) || 0;
					var mouse = mouse_position();
					var wide = numeral(d.width).value();
					var left = mouse.x - (wide / 2);
					// keep the first frame on the desk: grabbed near an edge, the
					// centred window would otherwise hang half past it. The pointer
					// stays inside the window either way.
					var view_w = $(window).width();
					left = (wide < view_w) ? Math.max(0, Math.min(view_w - wide, left)) : 0;
					win.css({'position': 'fixed', 'height': d.height, 'width': d.width, 'left': left });
					// The grab offset was measured against the half (or full) width,
					// so a narrower window would trail the pointer by the difference.
					// Move the drag's anchor to the restored width's middle, and the
					// window comes out under the pointer and stays there.
					var inst = win.data('ui-draggable');
					if (inst && inst.offset && inst.offset.click) {
						inst.offset.click.left += home_left - left;
					}
					ui.position.left = left;
					win.find('.maximize_button').show();
					win.find('.restore_button').hide();
					windowDimensionSetter(win);
				}
				if (typeof jawnosWindowWobbleStart == 'function') { jawnosWindowWobbleStart(win, dragGroup); }
				dragFromTile = {
					left: parseFloat(win.css('left')) || 0,
					top: parseFloat(win.css('top')) || 0,
					width: parseFloat(win.css('width')) || 0,
					height: parseFloat(win.css('height')) || 0
				};
			},
			// Marker's own drawing of a window's place is in its app chunk, which may
			// not have been loaded: with no Marker window open there is no marker to
			// move. Calling it unguarded threw out of jQuery UI's drag callback, and
			// the exception stopped the window being moved at all.
			drag: function(p,ui) {
				if (typeof markerDragger === 'function') { markerDragger(p.target.id,'drag'); }
				if (typeof jawnosWindowWobbleMove == 'function') { jawnosWindowWobbleMove(win, p.pageX, p.pageY); }
				// the windows below the held one in its pile move with it, keeping the
				// cascade's own spacing, so the pile travels whole
				if (dragGroup.length && dragFromTile) {
					var dx = (parseFloat(win.css('left')) || 0) - dragFromTile.left;
					var dy = (parseFloat(win.css('top')) || 0) - dragFromTile.top;
					$.each(dragGroup, function(i, g) {
						$(g.el).css({ 'left': g.left + dx, 'top': g.top + dy });
					});
				}
				// show the slot the window would join while it is still in the hand,
				// and close the pile it is leaving at once rather than at the drop
				if (!windowPhoneChecker() && typeof windowTiledPreview === 'function') {
					windowTiledPreview(win, mouse_position(), dragFromTile, dragFromStack, dragGroup);
				}
				$(document).trigger('jawnos:windows-changed');
			},
			stop: function(p,ui) {
				var d = mouse_position();
				var now = Date.now();
				// A click on the title bar starts and stops a drag without moving
				// the pointer; only a press that really moved is a drag.
				var moved = dragFrom && (Math.abs(p.pageX - dragFrom.x) > jawnosWindowFitTune('--window_drag_move_min', 4) || Math.abs(p.pageY - dragFrom.y) > jawnosWindowFitTune('--window_drag_move_min', 4));
				if (typeof jawnosWindowWobbleStop == 'function') { jawnosWindowWobbleStop(win); }
				var halfski = windowHalfski(win);
				$('#marker_targeting').hide();
				if (halfski == 'ya') {

				}
				else if (d.y < windowTopLimit() + jawnosWindowFitTune('--window_snap_top_gap', 10)) {
					var ok = windowTopLimit();
					var was = parseFloat(win.css('top'));

					win.css({ 'top': ok });
					// only a drop that really moved up to the line snaps: a click on the
					// title bar, or a release already at the limit, has nothing to land
					if (Math.abs(was - ok) > jawnosWindowFitTune('--window_snap_min_delta', 0.5) && typeof jawnosWindowEffect == 'function') {
						// the windows below the held one were lifted with it, so they land
						// with it: the whole block the drag carried snaps, not just the
						// card in the hand. `--window_pile_snap: single` keeps the old
						// one-card landing for a desk that wants it.
						var block = (jawnosWindowFitTuneText('--window_pile_snap', 'block') === 'single')
							? [win[0]]
							: ((typeof windowTiledBlockEls == 'function') ? windowTiledBlockEls(win, dragGroup) : [win[0]]);
						$.each(block, function(i, el) { jawnosWindowEffect($(el), 'snap'); });
					}
				}
				else if (!moved && now - dragStartedAt < jawnosWindowFitTune('--window_drag_click_ms', 250)) {
					// A click, not a drag: give the held window back the size its
					// last minimize saved. It is the window in the hand, not the
					// manager's page-load timestamp the bundle carries.
					var stamp = win.attr('timestamp');
					var wc = $('#window_contents_' + stamp);
					wc.show();

					var tnh = jawnosWindowSizeGet(stamp, 'h');
					var tnw = jawnosWindowSizeGet(stamp, 'w');

					win.css({'height': tnh, 'width': (windowPhoneChecker() ? '100%' : tnw)});
				}
				if (typeof markerDragger === 'function') { markerDragger(p.target.id,'stop'); }
				windowDimensionSetter(win);
				// A window dragged by hand lands in the pile under the pointer (or
				// starts one on a window that is not in a pile), at the slot the held
				// title bar is over; off every pile it floats free. A click on the
				// title bar also starts and stops a drag without moving the pointer,
				// and that keeps the window in the tile where it is. A drag to either
				// edge is the half snap, which owns the window's place and takes it out
				// of the tile; a drag carrying the windows below it is a pile move, so
				// the edge keeps its hands off it.
				var edge = windowHalfEdgeAt(d.x) !== '';
				if (!windowPhoneChecker() && moved) {
					if (edge && !dragGroup.length) {
						if (typeof windowTiledLeave === 'function') { windowTiledLeave(win, true); }
					}
					else if (typeof windowTiledJoinOrLeave === 'function') {
						windowTiledJoinOrLeave(win, { x: d.x, y: d.y }, dragFromTile, dragFromStack, dragGroup);
					}
				}
				if (typeof windowTiledPreview === 'function') { windowTiledPreview(win, null, null, dragFromStack, dragGroup); }
				// a phone's pile is a cascade; a drag would leave the window over the
				// others' bars and swallow their taps, so restack it - to the top of
				// the pile - the moment the drag ends
				if (windowPhoneChecker()) { windowStacker(win.attr('app'), true, false); }
				dragFrom = null;
				dragFromTile = null;
				dragFromStack = null;
				dragGroup = [];
				windowTiledDragging = false;
			}
		});
		// a phone keeps its windows the width of the screen: vertical only
		if (windowPhoneChecker()) { win.draggable('option', 'axis', 'y'); }
		setTimeout(function () {
			win.removeClass('active');
		},50);
	}
	// Studio's own top bar carries a grip. The handle is a selector, read at
	// press time, so a shell rendered before the grip exists still finds it.
	if (win.attr('app') === 'studio' && win.hasClass('ui-draggable')) {
		win.draggable('option', 'handle', '.top_navbar, .studio_window_grip');
	}
}

// ---------------------------------------------------------------- a window's place
//
// The pin in the title bar is the whole choice. Pinned, a window keeps the size
// and position it was pinned at; unpinned, it has no place of its own and
// cascades in like a window that has never been opened. A window is only saved
// while it is pinned - dragging an unpinned one is just moving it about.
function windowPlaceIsLocked(win) {
	return $(win).find('.place_button').attr('status') == 'on';
}

// The saved place travels with the screen it was saved on. A window pinned to
// the right of a 1920 desk opens off the right of a 1366 one unless it is
// rescaled, so the place is scaled to this screen and the edge it sits nearest
// is the edge it keeps (a window pinned to the right stays flush right).
function windowPlaceRestore(win) {
	win = $(win);
	if (win.attr('pre_dimensioned') != 1) { return; }
	var saved_w = parseFloat(win.attr('place_vw')) || 0;
	var saved_h = parseFloat(win.attr('place_vh')) || 0;
	var now_w = $(window).width() || 0;
	var now_h = $(window).height() || 0;
	// a place saved before the screen was recorded is used as it stands: windowFit
	// below still keeps it on the screen
	if (!saved_w || !saved_h || !now_w || !now_h) { return; }
	if (Math.abs(saved_w - now_w) < 8 && Math.abs(saved_h - now_h) < 8) { return; }
	var scale = Math.min(now_w / saved_w, now_h / saved_h);
	if (!isFinite(scale) || scale <= 0) { return; }
	var left = parseFloat(win.css('left')) || 0;
	var top = parseFloat(win.css('top')) || 0;
	var width = parseFloat(win.css('width')) || 0;
	var height = parseFloat(win.css('height')) || 0;
	if (!width || !height) { return; }
	var from_right = saved_w - (left + width);
	var from_bottom = saved_h - (top + height);
	var new_w = Math.max(240, Math.round(width * scale));
	var new_h = Math.max(160, Math.round(height * scale));
	var new_left = (from_right < left) ? (now_w - from_right - new_w) : (left * scale);
	var new_top = (from_bottom < top) ? (now_h - from_bottom - new_h) : (top * scale);
	win.css({
		'width': new_w + 'px',
		'height': new_h + 'px',
		'left': Math.max(0, Math.round(new_left)) + 'px',
		'top': Math.max(0, Math.round(new_top)) + 'px'
	});
	// The window is pinned, so the fit that follows would save this screen's
	// rescaled size over the place the person actually pinned - a place opened
	// once on a small screen would shrink for good. The save is held off until
	// the window has settled; only a move or resize after that is a new place.
	win.attr('place_restoring', '1');
	setTimeout(function() { win.removeAttr('place_restoring'); }, 900);
}

// The pin's other half: a window that joins a pile is anchored no longer. The
// place it kept is dropped the same way the pin button drops it, so the window
// tiles like any other and a reload brings it back into its pile. Shared by the
// button and by a drop, which is the second way a window stops being anchored.
function windowAnchorRelease(win) {
	win = $(win);
	if (win.attr('pre_dimensioned') != 1) { return; }
	win.attr('pre_dimensioned', 0);
	win.find('.place_button').attr('status', 'off');
	var app = win.attr('app');
	if (!app) { return; }
	// The press preview must cascade the next time too, so the map drops the
	// place with the pin.
	if (typeof jawnos_app_places != 'undefined' && jawnos_app_places) { delete jawnos_app_places[app]; }
	if (typeof settingDeleter === 'function') { settingDeleter({ 'app': app, 'setting': 'dimensions' }); }
	if (typeof settingSetter === 'function') { settingSetter({ 'app': app, 'setting': 'place', 'value': 'tile' }); }
}

$(document).on('click', '.place_button', function(e) {
	e.preventDefault();
	e.stopPropagation();
	var button = $(this);
	var win = button.closest('.wind');
	var app = win.attr('app');
	if (!win.length || !app) { return; }
	if (button.attr('status') == 'on') {
		// let it tile again: no place of its own, and the next open cascades it
		windowAnchorRelease(win);
	}
	else {
		// keep it as it sits, on the screen it sits on
		button.attr('status', 'on');
		win.attr('pre_dimensioned', 1);
		windowDimensionSetter(win);
		settingSetter({ 'app': app, 'setting': 'place', 'value': 'lock' });
		// a pinned window has a place of its own, so it leaves the tile: the
		// windows below it close the slot it held
		if (typeof windowTiledLeave === 'function') { windowTiledLeave(win, false); }
	}
	if (typeof jawnosWindowEffect == 'function') { jawnosWindowEffect(win, 'lock'); }
});


// ---------------------------------------------------------------- the bar's quiet controls
//
// The app icon in the title bar opens the window's own menu: Help (or the page
// agent, on Internet), the place pin, full screen and always-on-top, followed
// by the window controls and the desktops a window can move to. Seven buttons
// crowded a narrow window and left the name a sliver; with them in a menu the
// bar shows the name and the four window controls.
//
// The icon's own press opens it - the inline handler passes the event - so a
// phone's tap is not swallowed by the title-bar drag. A right-click or long
// press on the bar opens the same menu (see taskbar_edit/01_window_events.js).
function jawnosWindowMenuOpen(el, ev) {
	var win = $(el).closest('.wind');
	// a clone in the app switcher has no window behind it: let its own press run
	if (!win.length) { return true; }
	if (ev) { ev.preventDefault(); ev.stopPropagation(); }
	// a second press on the icon puts the menu away, the way a menu toggles
	var open = $('.taskbar_context.window_menu').filter(function () {
		return $(this).attr('window_id') == win.attr('id');
	});
	if (open.length) {
		if (typeof jawnosTaskbarContextClose == 'function') { jawnosTaskbarContextClose(); }
		return false;
	}
	var anchor = $(el).closest('.window_icon_holder');
	if (!anchor.length) { anchor = $(el); }
	var rect = anchor[0].getBoundingClientRect();
	if (typeof topLevelNow == 'function') { topLevelNow(win); }
	if (typeof jawnosWindowMenuAt == 'function') {
		jawnosWindowMenuAt(win, rect.left, rect.bottom + 2);
	}
	return false;
}

// The hidden trigger the menu presses. Keeping the control as a button means
// the menu never has to keep a second copy of the toggle's state or its glue.
$(document).on('click', '.ontop_button', function(e) {
	e.preventDefault();
	e.stopPropagation();
	if (typeof jawnosWindowAlwaysOnTopToggle == 'function') {
		jawnosWindowAlwaysOnTopToggle($(this).closest('.wind'));
	}
});

$(document).on('click touchend', '.close_button', function(e) {
  // Prevent the event from bubbling up to the draggable container
  e.stopPropagation();
  e.preventDefault();
  if (e.type == 'touchend' && typeof jawnosSuppressClick == 'function') {
    // the window leaves the page under the finger; keep the browser's delayed
    // click from landing on whatever sits underneath it. Only a click at the
    // finger is held back, so the next tap elsewhere - a dot on the timeline,
    // say - keeps its click instead of paying for the closed window
    var t = (e.originalEvent && e.originalEvent.changedTouches) ? e.originalEvent.changedTouches[0] : undefined;
    jawnosSuppressClick(t ? t.clientX : undefined, t ? t.clientY : undefined);
  }
  
  // Retrieve the variables from data attributes
  var app = $(this).attr('app');
  var timestamp = $(this).attr('timestamp');
  
  // Execute your functions; a websocket that will not stop is no reason to
  // leave the window open
  try { websocketStop(app); } catch (err) { console.log('close: websocket stop failed', err); }
  closeWindow(timestamp);
});

$(document).on('click touchend', '.restore_button', function(e) {
  // Prevent the event from bubbling up to the draggable container
  e.stopPropagation();
  e.preventDefault();
  
  // Retrieve the variables from data attributes
  var app = $(this).attr('app');
  var timestamp = $(this).attr('timestamp');
  
	windowRestore(timestamp);
});

$(document).on('click touchend', '.minimize_button', function(e) {
  // Prevent the event from bubbling up to the draggable container
  e.stopPropagation();
  e.preventDefault();
  
  // Retrieve the variables from data attributes
  var app = $(this).attr('app');
  var timestamp = $(this).attr('timestamp');
  
	windowMinimizer(timestamp);
});


// Keep a window on the screen. These used to clamp against $(document) sizes,
// so any tall element that stretched the document let windows grow past the
// viewport. A phone window is always the full width of the screen, pinned
// left; anything overflowing gets its contents scrolled instead of spilled.
//
// The visual viewport is the one to trust for the on-screen keyboard: Android
// shrinks it while the keys are up and grows it back when they go. A window
// clamped for the keyboard remembers the height it wanted, and a later resize
// restores it instead of leaving the window small for the rest of the session.
function windowViewport() {
	var vv = window.visualViewport;
	var width = (vv && vv.width) ? vv.width : $(window).width();
	var height = (vv && vv.height) ? vv.height : $(window).height();
	return { width: Math.round(width), height: Math.round(height) };
}

// A phone window is the glass, pinned left. Its width is written as a share of
// the viewport, never a pixel count: the manager page carries its UI zoom on
// `html` (`zoom: N%`), which scales every pixel length it paints but leaves a
// percentage measured against the viewport. A width of windowViewport().width
// px therefore paints at the viewport times the zoom and spills past the right
// edge - the larger the zoom, the further a window runs off screen. A
// percentage lands on the glass at every zoom, so every phone fit asks for it.
function windowPhoneFit(win) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length) { return; }
	win.css({ 'left': 0, 'width': '100%' });
}

function windowFit(win) {
	if (win.length == 0) { return; }
	// the whole glass already is the viewport, and a clamp here would write a
	// fit_height the way back would inherit. The Music dress has no field to
	// type in and keeps its exemption whole. A whole-glass window (the full
	// screen button's, or a launcher-dealt full_app_window) sizes itself in
	// the stylesheet with !important, so no inline height the shrink below
	// writes could move it and the keys covered its input: while they are up
	// it wears soft_kb_shrunk_full instead, and the stylesheet takes the
	// keys' band off its height (manager.css, --soft_kb_h). Its contents are
	// height:100%, so the composer rises with the window.
	if (win.hasClass('window_music_full')) { return; }
	if (win.hasClass('window_full_viewport')
		|| (win.hasClass('full_app_window') && $('body').hasClass('full_app_mode'))) {
		if ($('body').hasClass('soft_kb_open')) { win.addClass('soft_kb_shrunk_full'); }
		else { win.removeClass('soft_kb_shrunk_full'); }
		return;
	}
	var view = windowViewport();
	// The page's UI zoom paints a pixel length larger than the screen pixel it
	// counts, while the viewport is measured in screen pixels. Dividing by the
	// zoom factor compares two lengths in the same units, so a window keeps its
	// pixel size but is not left hanging off the bottom edge at a scale above
	// 100%.
	var zoom = (typeof jawnosZoomFactor == 'function') ? jawnosZoomFactor() : 1;
	if (!(zoom > 0)) { zoom = 1; }
	var viewW = view.width / zoom;
	var viewH = view.height / zoom;
	if (windowPhoneChecker()) {
		windowPhoneFit(win);
	}
	var winLeft = Number(numeral(win.css('left')).format()) || 0;
	var winTop = Number(numeral(win.css('top')).format()) || 0;
	var winWidth = win.width();
	// A bar on the top edge is a hard edge too: no window may tuck its title bar
	// under it, or the one part that drags it is out of reach. This is the case a
	// top taskbar opened after the window was moved to the top creates.
	var top_limit = (typeof windowTopLimit == 'function') ? windowTopLimit() : 0;
	// A half window's rail moves to the other half of the desk, so the clothesline
	// is not over it: its title bar only has to clear the taskbar. The half box
	// also carries this screen's foot (and a dock search panel).
	var half = windowHalfSide(win, winLeft, winWidth);
	var half_box = (half && typeof windowHalfRect == 'function') ? windowHalfRect(half) : null;
	if (half_box) { top_limit = half_box.top; }
	if (!windowPhoneChecker() && winTop < top_limit) {
		win.css('top', top_limit + 'px');
		winTop = top_limit;
	}
	if (!windowPhoneChecker() && winLeft + winWidth > viewW) {
		win.width(Math.max(240, viewW - winLeft));
	}
	var wanted = parseFloat(win.attr('fit_height')) || 0;
	if (win.attr('fit_shrunk') == 'yes' && wanted
		&& (winTop + wanted <= viewH
			|| (win.attr('fit_top') !== undefined && !$('body').hasClass('soft_kb_open')))) {
		// the keyboard is gone (or the screen grew back): return the window to
		// the size it had before the shrink, and to its place in its pile when
		// the shrink below climbed it (fit_top)
		win.height(wanted);
		if (win.attr('fit_top') !== undefined) { win.css('top', win.attr('fit_top') + 'px'); }
		win.removeAttr('fit_shrunk').removeAttr('fit_height').removeAttr('fit_top');
	}
	// A window in a pile or a phone's deck is not squeezed to fit the desk: the
	// cascade stops short of that, and a full pile or deck starts a new one. A
	// free or pinned window still fits.
	var piled = (typeof windowTiledSlot == 'function' && windowTiledSlot(win) >= 0)
		|| (windowPhoneChecker() && win.attr('deck') !== undefined);
	// The taskbar's strip is a hard edge: no window, free or piled, may put its
	// foot under it. A height saved on a taller screen is the case that matters -
	// it ran a restored Studio's console and pedal sheet off the bottom of the
	// viewport - so the clamp applies even where the pile deliberately is not
	// squeezed. A phone keeps its own deck fit.
	var foot = viewH - ((typeof windowBottomClearance == 'function') ? windowBottomClearance() : 0);
	if (foot < 240) { foot = 240; }
	if (half_box) { foot = Math.max(240, half_box.top + half_box.height); }
	// The on-screen keyboard is a bar on the foot too: while its keys are up,
	// their top edge is the lowest a window may reach, or the chat the person
	// is typing into sits under the keys and they cannot see what they type.
	// The height a window gives up here is saved as fit_height, so the same
	// window takes it back when the keys go away.
	if (typeof softKbLift == 'function' && $('body').hasClass('soft_kb_open')) {
		var keys = softKbLift($('#jawn_soft_keyboard')) || 0;
		if (keys > 0) { foot = Math.min(foot, viewH - keys); }
		if (foot < 240) { foot = 240; }
	}
	// While the keys are up, a piled or decked card holding the field takes
	// the whole height it can: it climbs to the top of its pile, over the
	// cards under it, and stays there until the keys go. The climb stops at
	// the top bar: where a clothesline hangs its band is given up too (the
	// card covers the rail), but a taskbar or dock on the top edge is
	// permanent - covering it is what full screen is for. The place it
	// climbed from is saved as fit_top beside fit_height and handed back by
	// the restore above. Only the holder climbs (the field's own window, by
	// the keyboard's record of it); every other card keeps its place, and a
	// half window's rail has moved away, so there is no band to take.
	if (piled && !half_box && $('body').hasClass('soft_kb_open')
		&& typeof softKbLift == 'function' && (softKbLift($('#jawn_soft_keyboard')) || 0) > 0
		&& typeof jawnSoftField != 'undefined' && jawnSoftField
		&& jawnSoftField.closest && jawnSoftField.closest('.wind') === win[0]) {
		var kb_top = top_limit;
		if (typeof clothesLineHeight != 'undefined' && clothesLineHeight > 0
			&& !(typeof jawnosWindowsCoverClotheslines == 'function' && jawnosWindowsCoverClotheslines())) {
			kb_top = Math.max(0, top_limit - clothesLineHeight
				- ((typeof clothesLinePos != 'undefined' && clothesLinePos['bordersize']) || 0));
		}
		if (winTop > kb_top) {
			if (win.attr('fit_shrunk') != 'yes') {
				win.attr('fit_height', win.height()).attr('fit_shrunk', 'yes').attr('fit_top', winTop);
			}
			win.css('top', kb_top + 'px');
			winTop = kb_top;
		}
	}
	// A phone's deck is not squeezed for the desk, but while the keys are up
	// the band they cover is not desk at all: the window holding the field
	// gives it up there too, and takes it back when the keys close.
	if ((!windowPhoneChecker() || $('body').hasClass('soft_kb_open')) && winTop + win.height() > foot) {
		if (win.attr('fit_shrunk') != 'yes') {
			win.attr('fit_height', win.height()).attr('fit_shrunk', 'yes');
		}
		win.height(Math.max(240, foot - winTop));
	}
	win.find('.window_contents').each(function () {
		var el = this;
		var cs = getComputedStyle(el);
		if (cs.overflow != 'visible') { return; }
		if (el.scrollHeight > el.clientHeight + 4 || el.scrollWidth > el.clientWidth + 4) {
			$(el).css('overflow', 'auto');
		}
	});
}

var windowFitTimer;
var windowFitLast = { width: 0, height: 0 };
function windowFitAllSoon(force) {
	clearTimeout(windowFitTimer);
	windowFitTimer = setTimeout(function () {
		var view = windowViewport();
		// ignore a viewport that moved but did not really change (the browser's
		// collapsing bar nudges it on every scroll). A page zoom moves no viewport
		// pixel at all - the viewport counts screen pixels - so the zoom change
		// that asks for this fit forces it through; otherwise no window would be
		// re-fitted to the new desk and each would keep its pixel height and lose
		// its foot.
		var same = Math.abs(view.width - windowFitLast.width) < 2 && Math.abs(view.height - windowFitLast.height) < 2;
		if (same && !force) { return; }
		var keyboard = !force && windowPhoneChecker() && view.width === windowFitLast.width && view.height < windowFitLast.height;
		windowFitLast = view;
		// A height-only shrink is the on-screen keyboard. Only the window being
		// typed in needs the room; fitting every window made the whole page
		// rebuild itself under the person each time a field was focused.
		if (keyboard) {
			var active = document.activeElement;
			var holder = active && active.closest ? active.closest('.wind') : null;
			if (holder) { windowFit($(holder)); }
			return;
		}
		$('.wind').each(function () { windowFit($(this)); });
		if (typeof windowAssociateFit == 'function') { windowAssociateFit(); }
	}, 60);
}
$(window).on('resize orientationchange', windowFitAllSoon);
if (window.visualViewport) { window.visualViewport.addEventListener('resize', windowFitAllSoon); }
$(document).on('resizestop', '.wind', function () {
	// a person's own resize is the new wanted size
	$(this).removeAttr('fit_shrunk').removeAttr('fit_height');
	windowFit($(this));
});

// ---- window layout and video full screen from the Guide --------------------
// The Guide names an app's window (or the window in front) and the layout it
// wants; the same half snap, maximize, full viewport box and video/Gallery
// full screen the buttons use are applied here. A named window is raised and
// shown first, so "maximize the intelligence app" does something visible even
// when it was behind or minimized.

function jawnosGuideAppKey(text) {
	return String(text == null ? '' : text).toLowerCase().replace(/[^a-z0-9]+/g, '');
}

function jawnosGuideWindowFind(app) {
	var name = String(app == null ? '' : app).replace(/^\s+|\s+$/g, '');
	var front = !name || /^(?:that|this|it|window|current|active|front)$/i.test(name);
	var list = $('.wind').filter(function () {
		return (typeof jawnosWindowOnScreen === 'function') ? jawnosWindowOnScreen(this) : $(this).is(':visible');
	});
	if (!list.length) { list = $('.wind'); }
	var matches;
	if (front) {
		var top = (typeof topWindow === 'function') ? topWindow() : '';
		matches = top ? list.filter(function () { return String($(this).attr('app') || '') === String(top); }) : $();
		if (!matches.length) { matches = list; }
	}
	else {
		var want = jawnosGuideAppKey(name);
		matches = list.filter(function () {
			var a = String($(this).attr('app') || '');
			if (!a) { return false; }
			if (a === name || jawnosGuideAppKey(a) === want) { return true; }
			var title = $(this).find('.name_text').first().text() || '';
			return jawnosGuideAppKey(title) === want;
		});
	}
	if (!matches.length) { return $(); }
	var best = null, bestZ = -Infinity;
	matches.each(function () {
		var z = parseInt($(this).css('z-index'), 10);
		if (!isFinite(z)) { z = 0; }
		if (z >= bestZ) { bestZ = z; best = this; }
	});
	return best ? $(best) : $();
}

function jawnosGuideWindowAction(app, action) {
	var do_this = String(action == null ? '' : action).toLowerCase().replace(/[-\s]+/g, '_');
	var aliases = {
		maximise: 'maximize', max: 'maximize', maximize_window: 'maximize',
		minimise: 'minimize', minimize_window: 'minimize',
		unmaximize: 'restore', unmaximise: 'restore', demaximize: 'restore',
		unminimize: 'restore', restore_window: 'restore',
		full_screen: 'fullscreen', fullscreen_window: 'fullscreen',
		exit_full_screen: 'exit_fullscreen', leave_fullscreen: 'exit_fullscreen',
		leave_full_screen: 'exit_fullscreen', unfullscreen: 'exit_fullscreen',
		left_half: 'left', right_half: 'right', snap_left: 'left', snap_right: 'right',
		tile_left: 'left', tile_right: 'right', focus: 'activate', bring_to_front: 'activate'
	};
	if (aliases[do_this]) { do_this = aliases[do_this]; }
	if (!/^(?:left|right|maximize|restore|minimize|fullscreen|exit_fullscreen|activate)$/.test(do_this)) {
		return { ok: false, error: 'Which window move: left, right, maximize, restore, minimize, full screen or bring to the front?' };
	}
	var win = jawnosGuideWindowFind(app);
	if (!win.length) {
		var named = String(app == null ? '' : app).replace(/^\s+|\s+$/g, '');
		return { ok: false, error: named ? ('I do not see the ' + named + ' window open.') : 'I do not see a window to move.' };
	}
	// show a minimized window and raise the one this acts on
	if (!win.is(':visible')) {
		var ts = win.attr('timestamp');
		if (typeof windowRestorer === 'function') { windowRestorer(ts, ''); }
		else { win.show(); }
	}
	if (typeof topLevelNow === 'function') { topLevelNow(win); }
	if (do_this === 'left' || do_this === 'right') {
		if (typeof windowPhoneChecker === 'function' && windowPhoneChecker()) {
			return { ok: false, error: 'Half-screen tiling is for the desk.' };
		}
		if (typeof windowHalfski === 'function') { windowHalfski(win, do_this); }
	}
	else if (do_this === 'maximize') {
		if (typeof windowMaximizer === 'function') { windowMaximizer(win.attr('timestamp'), win.attr('app')); }
	}
	else if (do_this === 'restore') {
		if (typeof windowRestore === 'function') { windowRestore(win.attr('timestamp'), win.attr('app')); }
	}
	else if (do_this === 'minimize') {
		if (typeof windowMinimizer === 'function') { windowMinimizer(win.attr('timestamp'), ''); }
	}
	else if (do_this === 'fullscreen') {
		if (typeof windowFullViewportEnter === 'function') { windowFullViewportEnter(win); }
	}
	else if (do_this === 'exit_fullscreen') {
		if (typeof windowFullViewportLeave === 'function') { windowFullViewportLeave(win); }
	}
	return { ok: true, app: String(win.attr('app') || app || ''), do: do_this };
}

// A page-surface title-bar button asks the compositor to close, minimize or
// full-screen one page window; the compositor queues the action and the
// coordinator page applies it to the DOM window here.
function jawnosPageWindowAction(id, action) {
	var key = String(id == null ? '' : id);
	if (!key) { return false; }
	var escaped = (window.CSS && typeof window.CSS.escape === 'function') ? window.CSS.escape(key) : key;
	var win = $('#' + escaped);
	if (!win.length) {
		var stamp = key.replace(/^window_/, '');
		win = stamp ? $('#window_' + stamp) : $();
	}
	if (!win.length) { return false; }
	var do_this = String(action == null ? '' : action).toLowerCase();
	var ts = win.attr('timestamp') || key.replace(/^window_/, '');
	if (do_this === 'close') {
		closeWindow(ts);
		return true;
	}
	if (do_this === 'minimize') {
		if (typeof windowMinimizer === 'function') { windowMinimizer(ts, win.attr('app') || ''); }
		return true;
	}
	if (do_this === 'fullscreen') {
		if (win.hasClass('window_full_viewport')) {
			if (typeof windowFullViewportLeave === 'function') { windowFullViewportLeave(win); }
		}
		else if (typeof windowFullViewportEnter === 'function') {
			windowFullViewportEnter(win);
		}
		return true;
	}
	return false;
}

function windowPhoneChecker() {
	if (navigator.userAgent.match('Android') || navigator.userAgent.match('Mobile')) {
		// the short side of the screen decides: a phone is still a phone in
		// landscape, and a tablet does not become one just by being narrow
		if (Math.min(screen.width, screen.height) < 500) {
			return true;
		}
		return false;
	}

	else {
		return false;
	}
}

function windowAligner() {
	
	$('.wind').each(function(i,v) {
		var width = $(this).width();
		$(this).css({'width': '100%' });		
	});
}


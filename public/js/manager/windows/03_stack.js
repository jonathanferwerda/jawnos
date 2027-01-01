// Phones cascade their windows: windowReorganizer parks each one a title bar
// below the last, so the bars step down the screen and the window in front sits
// at the foot of the cascade. "Top of the pile" means by z-index, not height: the
// front window is the one wearing the highest z, and its bar is the lowest. That
// gives two jobs. Closing a window should close the gap - the bars below step up
// into its place - and a tap on a title bar should walk the pile: the top of the
// pile (the front window) drops to the bottom of the stack, and a window tapped
// lower down rises to the top of the pile. A tap on a window's body, and the end
// of a drag, restack too - they lift that window to the top of the pile - so no
// window is left lying over the others' bars, swallowing their taps. Desks place
// windows by hand wherever they like, so none of this applies there and it is a
// no-op.
// The z-index bands are tuning (manager.css), read at call time. A part loaded
// on its own (a test harness) falls back to the number the code has always used.
function jawnosWindowStackTune(name, fallback) {
	return (typeof jawnosWindowTune == 'function') ? jawnosWindowTune(name, fallback) : fallback;
}

// A phone's delayed restore (01_storage's settle) must stand down once the person
// has taken the deck: the saved z and sizes are the picture from before the
// reload, and putting them back over a walk, drag or close flashes the stack.
var windowPhoneDeskTaken = false;

function windowStacker(app, raise, motion) {
	if (!windowPhoneChecker()) { return; }
	if (app) { windowPhoneDeskTaken = true; }
	var visible = $('.wind').filter(':visible');
	if (visible.length == 0) { return; }
	// The boxes before the walk, so the windows this re-cascade moves can travel
	// from where they stood. A restore or a drag end passes motion false: the
	// restore's windows are still arriving with their own effects, and a drag's
	// window already takes the lock kick.
	var before = [];
	var travel = (motion !== false) && (typeof jawnosWindowPileTravel == 'function')
		&& (typeof windowTiledRect == 'function');
	if (travel) {
		visible.each(function() {
			before.push({ el: this, box: windowTiledRect(this) });
		});
	}

	// the pile by z-index - the back (lowest z) first, so the top of the pile
	// (the front window, highest z) is last. z is the pile's own order: a window
	// dragged about on screen keeps its place in it, where sorting by height would
	// mistake a window merely dragged low for the one in front.
	var order = visible.sort(function (a, b) {
		var za = parseInt($(a).css('z-index'), 10) || 0;
		var zb = parseInt($(b).css('z-index'), 10) || 0;
		if (za !== zb) { return za - zb; }
		return (parseFloat($(a).css('top')) || 0) - (parseFloat($(b).css('top')) || 0);
	}).toArray();

	var lead = null;
	if (app) {
		var target = $('.wind[app="' + app + '"]').get(0);
		lead = target || null;
		// A press on a covered window's tab is the person bringing it back:
		// restore its content now, so the raise paints the app, not a frame
		// that the next sweep would keep paused while the cover is leaving.
		if (target) { jawnosWindowVisualWake(target); }
		if (!target || order.length < 2) { return; }
		// the walk stays inside the deck the press was made in, and brings that
		// deck forward; the other decks keep their own order
		var deck = windowDeckOf(target);
		var inside = order.filter(function (el) { return windowDeckOf(el) === deck; });
		var front = inside[inside.length - 1];
		if (raise) {
			// a press that is not the walk - a tap on a window's body, or the end of
			// a drag - lifts that window to the top of its deck and leaves the rest
			inside = inside.filter(function (el) { return el !== target; }).concat([target]);
		} else if (target === front) {
			// a tap on the top of the deck walks it down to the bottom of that deck
			inside = [front].concat(inside.filter(function (el) { return el !== front; }));
		} else {
			// a tap lower down lifts it to the top of the deck and drops the old top
			inside = [front].concat(inside.filter(function (el) { return el !== target && el !== front; }), [target]);
		}
		order = order.filter(function (el) { return windowDeckOf(el) !== deck; }).concat(inside);
		windowDeckTouch[deck] = Date.now();
	}

	// decks from the back to the front, each in its own order, so a walk cannot
	// pull one deck's windows through another's
	var decks = [];
	$(order).each(function () { var d = windowDeckOf(this); if (decks.indexOf(d) < 0) { decks.push(d); } });
	decks.sort(function (a, b) {
		var ta = windowDeckTouch[a] || (1000 + a), tb = windowDeckTouch[b] || (1000 + b);
		if (ta !== tb) { return ta - tb; }
		return a - b;
	});
	var stacked = [];
	decks.forEach(function (d) {
		$(order).each(function () { if (windowDeckOf(this) === d) { stacked.push(this); } });
	});
	// A free layer a feature owns (its own floating element) shares the pile's
	// z order, as it does on the desk: it is a layer between the windows at the
	// z it wears (its restored z on a reload), so re-cascading renumbers it in
	// place instead of lifting every window over it. Only its z is laid out
	// here - its place is its own spot, never a step in the cascade. The layer
	// comes from a registered provider, so the shell never names the feature.
	var entry_z = [];
	$.each(stacked, function(i, el) { entry_z.push(parseInt($(el).css('z-index'), 10) || 0); });
	var layered = stacked.slice();
	var provided = jawnosWindowStackProvidedLayers();
	provided.sort(function (a, b) {
		return (a.z || 0) - (b.z || 0);
	});
	$.each(provided, function(i, layer) {
		var el = layer.el;
		var az = layer.z || 0;
		var pos = layered.length;
		for (var k = 0; k < stacked.length; k++) {
			if (entry_z[k] > az) { pos = layered.indexOf(stacked[k]); break; }
		}
		layered.splice(pos, 0, el);
	});
	var changed = false;
	$(layered).each(function (i) {
		if ($(this).attr('always_on_top') == 'yes') { return; }
		if ((parseInt($(this).css('z-index'), 10) || 0) !== (top_level_now + i + 1)) { changed = true; }
	});
	// a re-cascade that changes no order must not touch z (or the frame ring and
	// the taskbar pins churn on every restore timer). An on-top window keeps its
	// own band, so it is left out of the count and the assignment.
	if (changed) {
		$(layered).each(function (slot) {
			if ($(this).attr('always_on_top') == 'yes') { return; }
			$(this).css({ 'z-index': top_level_now + slot + 1 });
		});
		top_level_now = top_level_now + layered.length;
	}
	order = stacked;

	// always-on-top windows keep their own band above the pile
	jawnosWindowAlwaysOnTopApply();

	// re-cascade each deck from the desk's top: a closed window leaves no gap,
	// and a fresh deck starts over the first one. Step each window down by the
	// height of the bar above it - measured, not a fixed step - so the bars sit
	// flush even when their heights differ; then pull it up by the bar's own
	// border, so this bar's foot and the next window's frame read as one line.
	var y = {};
	decks.forEach(function (d) { y[d] = windowTopLimit(); });
	$(order).each(function () {
		var win = $(this);
		var d = windowDeckOf(this);
		win.css({ 'top': y[d] });
		var bar = win.find('.top_navbar');
		var border = parseFloat(bar.css('border-top-width')) || 0;
		y[d] = y[d] + (bar.outerHeight() || 40) - border;
	});

	// the walk is a transform over the old boxes; the z order above is already
	// final, so the window the press moved arrives in front
	if (travel && before.length) {
		// the card the press carried leads the wave of travel
		if (lead) {
			for (var b = 0; b < before.length; b++) { if (before[b].el === lead) { before[b].lead = true; } }
		}
		jawnosWindowPileTravel(before);
	}

	// raise the new front through topLevelNow so its frame ring and the taskbar
	// pins follow the order
	if (app) { topLevelNow($(order[order.length - 1])); }
}
// A phone's cascade is a deck. A deck holds until its next window would show
// less than a third of itself; the window after that starts a fresh cascade over
// the top of the last one, on the same x. The deck is a number on the window,
// the deck worked in most recently is the front one, and a walk stays inside the
// deck it was made in and brings that deck forward.
var windowDeckTouch = {};
// The deck each app was last placed in. A re-render that replaces the window's
// node drops its attributes, and this is what keeps that window in the deck it
// was in rather than dropping it to the first one.
var windowDeckByApp = {};

function windowDeckOf(win) {
	win = $(win);
	var deck = parseInt(win.attr('deck'), 10);
	if (!isNaN(deck)) { return deck; }
	var app = win.attr('app') || '';
	if (app && windowDeckByApp[app] !== undefined) { return windowDeckByApp[app]; }
	return 0;
}

function windowDeckFront() {
	var best = null, best_rank = -Infinity;
	$('.wind').filter(':visible').each(function () {
		var deck = windowDeckOf(this);
		var rank = windowDeckTouch[deck] || (1000 + deck);
		if (best === null || rank > best_rank || (rank === best_rank && deck > best)) { best = deck; best_rank = rank; }
	});
	return best === null ? 0 : best;
}

// The deck and the step a window opening now would take. `geom` lets the press
// preview ask before the window exists, and `self` is the window being placed so
// it is not counted in its own deck. A window that has lost its deck attribute
// (a re-render that replaced the node) reads as the first deck, so it still
// takes a step of its own rather than being left out of the count.
function windowPhoneCascadePlace(geom, self, keep) {
	var self_el = self ? $(self)[0] : null;
	var view = windowViewport();
	var step = geom && geom.step ? geom.step : 0;
	if (!(step > 0)) {
		var bar = $('.wind').first().find('.top_navbar');
		step = (bar.outerHeight() || 40) - (parseFloat(bar.css('border-top-width')) || 0);
	}
	if (!(step > 0)) { step = 40; }
	// A phone's deck is a row of bars down the screen: the deck is full when the
	// bars it would add take more than a third of the glass. On an S24 FE that is
	// six windows, which is what a stack there holds.
	var limit = windowStackVisible * view.height;
	var decks = {};
	$('.wind').filter(':visible').each(function () {
		if (self_el && this === self_el) { return; }
		var deck = windowDeckOf(this);
		decks[deck] = (decks[deck] || 0) + 1;
	});
	// a window coming back into a deck it already belonged to stays in it
	var front = (keep !== undefined && keep !== null) ? keep : windowDeckFront();
	var count = decks[front] || 0;
	if (count * step <= limit) { return { deck: front, slot: count, top: windowTopLimit() }; }
	return { deck: front + 1, slot: 0, top: windowTopLimit() };
}

function windowRefresher(app) {
	var json_storage = sessionStorage.getItem('window_storage');
	var storage = JSON.parse(json_storage) ? JSON.parse(json_storage) : {};
	var view = $.grep(storage, function(i,v) {
		return app == i;
	});
	if (view[0]) {
		$('.wind[app="' + app + '"]').css({ 'top': view[0].top, 'left': view[0].left, 'height': view[0].height, 'width': view[0].width });
	}
}

// Lazy apps own runtimes the shell cannot name (timers, observers, object
// URLs); each chunk registers its own cleanup here. The if-chain below stays
// for the apps that still tear themselves down inline, so a registry entry is
// additive, never a replacement.
var jawnosAppTeardown = {};

// Free layers a feature owns (a floating element that shares the windows' z
// order) register a provider here. Each provider returns [{ el, z }] for the
// layers it owns, so the shell lays them in among the windows and counts them
// when it raises or front-tests a window without ever naming the feature.
// A feature registers once; a duplicate registration is ignored.
var jawnosWindowStackLayers = [];

function jawnosWindowStackAddLayer(fn) {
	if (typeof fn !== 'function' || jawnosWindowStackLayers.indexOf(fn) >= 0) { return; }
	jawnosWindowStackLayers.push(fn);
}

function jawnosWindowStackRemoveLayer(fn) {
	var i = jawnosWindowStackLayers.indexOf(fn);
	if (i >= 0) { jawnosWindowStackLayers.splice(i, 1); }
}

// Every provided layer, flattened across the providers.
function jawnosWindowStackProvidedLayers() {
	var layers = [];
	$.each(jawnosWindowStackLayers, function(i, fn) {
		var got = fn();
		if (got && got.length) { layers = layers.concat(got); }
	});
	return layers;
}

// The provider elements alone, for the code that walks the whole z order.
function jawnosWindowStackLayerEls() {
	var els = [];
	$.each(jawnosWindowStackProvidedLayers(), function(i, layer) {
		els.push(layer.el || layer);
	});
	return els;
}

// The teardown is everything the close did before there was a motion: the app's
// own shutdown, the window's removal, and the bookkeeping the server and the
// desk keep. closeWindow() plays the level's farewell first and hands it this,
// or runs it at once when the desk wants no motion.
function windowCloseTearDown(timestamp, win, done) {

	win.find('.window_script').remove();
	var app = win.attr('app');
	// the teardown runs once per window (closeWindow guards a second request), so
	// this is the close transition itself, not a re-render
	if (win.length && typeof windowEventSend == 'function') { windowEventSend('close', app, win.attr('id')); }
	if (app == 'twirl') {
		if (typeof twirlTeardown == 'function') { twirlTeardown(); }
		twirlRunning = false;
		if (typeof jawnosGameSessionGame === 'function' && jawnosGameSessionGame() === 'Twirl'
			&& typeof jawnosGameSessionStop === 'function') { jawnosGameSessionStop(); }
	}
	// Pipedream and Minesweeper each own one play session; closing the window is
	// the end of it, not a pause.
	if (app == 'pipedream' || app == 'minesweeper') {
		var own_game = (typeof jawnosGameSessionGame === 'function') ? jawnosGameSessionGame() : '';
		if ((app == 'pipedream' && own_game === 'Pipedream')
			|| (app == 'minesweeper' && own_game === 'Minesweeper')) {
			if (typeof jawnosGameSessionStop === 'function') { jawnosGameSessionStop(); }
		}
	}
	// Closing the card room is the end of its game: the pane being hidden is only
	// a pause. Only the card games are stopped, so closing a background Cards
	// window cannot end a Twirl session.
	if (app == 'cards' && typeof jawnosGameSessionGame === 'function' && typeof jawnosGameSessionStop === 'function') {
		var card_game = jawnosGameSessionGame();
		if (card_game === 'Solitaire' || card_game === 'Spider Solitaire' || card_game === 'Mahjong' || card_game === 'Blackjack') {
			jawnosGameSessionStop();
		}
	}
	if (app == 'mailbox' && typeof mailSocketClose == 'function') { mailSocketClose(); }
	// A Travel map's vector basemap is its own GL renderer and worker; closing
	// the window has to let go of it, or the map outlives the stage it drew on.
	if (app == 'travel' && typeof travelMap !== 'undefined' && travelMap && typeof travelMap.destroy === 'function') {
		try { travelMap.destroy(); } catch (e) {}
		travelMap = null;
	}
	// closing the app closes its padlock in this tab as well as on the server
	if ((app == 'gallery' || app == 'music' || app == 'folders' || app == 'health') && typeof jawnosMediaLockdown === 'function') {
		jawnosMediaLockdown(app, true);
	}
	// the tiled windows below close the step this one leaves, the way a phone's
	// pile does; a pinned window has no step to close
	var was_full = win.hasClass('full_app_window');
	if (typeof windowTiledGapClose === 'function') { windowTiledGapClose(win); }
	// the tab's history keeps what left the screen, with the title the window wore
	if (typeof jawnosWindowHistoryRecord == 'function') { jawnosWindowHistoryRecord('close', app, win.attr('id'), win.find('.name_text').first().text()); }
	$('#window_' + timestamp ).remove();
	// The app's own cleanup runs after its DOM is gone: a Terminal view prunes
	// by checking that its root left the page, and the Studio and Marker
	// releases are DOM-independent. The legacy branches above predate the
	// registry, so this runs for an app in either group.
	if (jawnosAppTeardown[app]) { jawnosAppTeardown[app](); }
	// closing the last launcher app hands the desk back; without this the body
	// stayed in full-app mode with no window and the taskbar stayed hidden
	if (was_full && !$('.wind.full_app_window').length) { document.body.classList.remove('full_app_mode'); }
	// the pile's front follows its slots, and the closed window no longer has one
	if (typeof windowTiledFront === 'function') { windowTiledFront(); }
	$('#window_icon_' + timestamp).remove();
	// Closing the window that owns the dock puts the keys away with it, rather
	// than leaving them aimed at a field that is no longer on the page.
	if (typeof jawnSoftField !== 'undefined' && jawnSoftField && win.length && $.contains(win[0], jawnSoftField)) {
		if (typeof softKbHide == 'function') { softKbHide(); }
	}
	//pseudonymFreeSpaceFinder();
	$('#little_window_' + timestamp).remove();
	var window_saver = sessionStorage.getItem('window_storage');
	var open_windows = JSON.parse(window_saver) || {};
	// A parked window is closed to park its desk, not because it went away:
	// its record stays until the desk is entered and restored from it.
	var plain_parked = open_windows[app] && open_windows[app].parked;
	if (!plain_parked) { delete open_windows[app]; }
	// one of several of its app (a Terminal session, a Folders window) was saved
	// under its instance; drop that record too
	var instance = win.attr('data-terminal-id') || win.attr('data-window-id') || '';
	var close_desk = win.attr('workspace') || ((typeof jawnosWorkspaceActiveId == 'function') ? jawnosWorkspaceActiveId() : '');
	var desk_key = app + '|' + instance + '|' + close_desk;
	var desk_parked = open_windows[desk_key] && open_windows[desk_key].parked;
	if (!desk_parked) { delete open_windows[desk_key]; }
	var new_windows = JSON.stringify(open_windows);
	sessionStorage.setItem('window_storage', new_windows);
	$('#window_script_' + timestamp).remove();
	$('.window_script_' + timestamp).remove();
	$.ajax({
		url: '/manager/window_closer',
		type: 'POST',
		data: { timestamp: timestamp, app: app, browser_tab_id: sessionStorage.getItem('browser_tab_id') || (typeof bti !== 'undefined' ? bti : ''), device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '' },
		success: function(response) {
			websocketStop(app);
			if (typeof done === 'function') { done(); }
		},
		error: function() {
			// The window is already gone from this page. The saved list is the
			// part that matters for the next open, and windowSaver() wrote it
			// above; leave the page even if the server call failed.
			if (typeof done === 'function') { done(); }
		}
	});
	windowSaver();
	startMenuDisplayer();
	windowBackgroundAdjuster();
	// a phone layers its windows on one another, so the layers left behind
	// want re-parking against the smaller count
	if (windowPhoneChecker()) { windowStacker(); }
}

// Close one window of an app in this tab: the same press the person makes with
// the X, so the window's own close path (socket stop, save, the window_closer
// POST) runs and private relock and encryption still happen. With no timestamp
// it is the last in the DOM, which is the one on top, so a many-window app
// (Terminal, Folders) loses one at a time; a timestamp names one exactly, which
// is what close-all needs while a farewell still holds each window on the page.
function jawnAppWindowCloser(app, timestamp) {
	if (!app) { return 0; }
	var wanted = (timestamp === undefined || timestamp === null) ? '' : String(timestamp);
	var button = $('.close_button').filter(function () {
		if ($(this).attr('app') !== app) { return false; }
		if (wanted && String($(this).attr('timestamp')) !== wanted) { return false; }
		return true;
	}).last();
	if (!button.length) { return 0; }
	button.trigger('click');
	return 1;
}

// Close every window in this tab, or every window of one app. The set is fixed
// before the first press: a close effect keeps a window on the page for a
// moment (and its close token refuses a second teardown), so walking `.wind`
// while it shrinks would meet the same front window again. Naming each window by
// its timestamp lands one press on each. Returns how many presses were made.
function jawnAppWindowsCloseAll(app) {
	var selector = '.wind';
	if (app) { selector = '.wind[app="' + app + '"]'; }
	var windows = $(selector).toArray();
	var closed = 0;
	// front to back: the top window goes first, the way a person would clear them
	for (var i = windows.length - 1; i >= 0; i--) {
		closed += jawnAppWindowCloser($(windows[i]).attr('app'), $(windows[i]).attr('timestamp'));
	}
	return closed;
}

// A close is a farewell and then the teardown. The motion belongs to the
// effects level; with it off (or reduced motion) nothing is delayed and the
// window goes at once, exactly as before.
function closeWindow(timestamp, done) {
	if (windowPhoneChecker()) { windowPhoneDeskTaken = true; }
	var win = $('#window_' + timestamp);
	// a close already playing owns this window: a second request must not tear
	// it down twice, so it waits for the first one to finish
	if (win.length && win[0].jawnosCloseToken) {
		if (typeof done == 'function') { (win[0].jawnosCloseWaits = win[0].jawnosCloseWaits || []).push(done); }
		return;
	}
	var tearDown = function() { windowCloseTearDown(timestamp, win, done); };
	// The view it is being closed on is the next press's picture - the jopen, the
	// budget light, the arrangement it was left in. Taken before the farewell, or
	// the copy would wear the closing state.
	if (typeof jawnosEmergePreviewCapture == 'function') { jawnosEmergePreviewCapture(win); }
	// the pile reorients now, not when the farewell ends: the next window is in
	// this one's place while the motion still plays, so a run of closes from the
	// same spot lands on the next window each time
	if (typeof windowTiledCloseSlot == 'function') { windowTiledCloseSlot(win); }
	if (!(typeof jawnosWindowCloseEffect == 'function' && jawnosWindowCloseEffect(win, tearDown))) {
		tearDown();
	}
}

$(document).on('click', '.wind', function(e) {
	var app = $(this).attr('app');
	if (windowPhoneChecker()) {
		if ($(e.target).closest('.top_navbar').length) {
			// a phone's title-bar tap is a stack walk, handled by windowStacker
			// from the .top_navbar handler; do not also touch the pile here
			return;
		}
		// a press on a window's body lifts it to the top of the pile and restacks,
		// so a window dragged over the others' bars cannot pin them and swallow
		// their taps; the raise slides without a bounce
		windowStacker(app, true);
		return;
	}
	var clicked = $(this);
	// forward is the foot of the pile, so a press anywhere in a tiled window is
	// the same walk a press on its title bar makes; the window already at the foot
	// of the pile does not move. The raise slides without a bounce.
	if (typeof windowTiledPress === 'function') { windowTiledPress(clicked); return; }
	topLevelNow(clicked);
});

// A scroll is a touch on that window. Scrolling a window that is not at the
// front lifts it there, the same way a press does, so the window you are
// reading and scrolling takes the focus - and its taskbar tile - without a
// separate press. The front check keeps a burst of wheel events from restacking
// every tick; the phone's pile walk is left to a tap, which is what it has.
$(document).on('wheel', '.wind', function() {
	if (windowPhoneChecker()) { return; }
	var win = $(this);
	if (windowIsFront(win)) { return; }
	// the tile's depth is its slot order; a wheel does not restack a tiled window
	if (typeof windowTiledSlot === 'function' && windowTiledSlot(win) >= 0) { return; }
	topLevelNow(win);
});

function windowIsFront(win) {
	var z = parseInt(win.css('z-index'), 10) || 0;
	var front = true;
	// a free layer shares the order, so one over the window means the
	// window is not at the front either
	$($('.wind').toArray().concat(jawnosWindowStackLayerEls())).each(function() {
		if (this !== win[0] && jawnosWindowOnScreen(this) && (parseInt($(this).css('z-index'), 10) || 0) > z) {
			front = false;
			return false;
		}
	});
	return front;
}

// ---------------------------------------------------------------- always on top
//
// A window can be told to stay above every ordinary one. Its state is the
// window_always_on_top class and the always_on_top attribute, and its z lives
// in a band above top_level_now. The band is a plain number kept well clear of
// the ordinary raise counter; a very long session that ever reaches it steps the
// band up again. Within the band the window raised last (last_top) is in front,
// so pressing an on-top window still brings it over the other on-top windows.
var jawnos_always_on_top_base = jawnosWindowStackTune('--window_always_on_top_base', 200000);
function jawnosWindowAlwaysOnTopApply() {
	var list = [];
	$('.wind').each(function(i, el) {
		if ($(el).attr('always_on_top') == 'yes') { list.push(el); }
	});
	if (!list.length) { return; }
	var floor = Number(top_level_now) || 100;
	if (floor + 100 >= jawnos_always_on_top_base) { jawnos_always_on_top_base = floor + 1000; }
	list.sort(function(a, b) {
		var ta = Number($(a).attr('last_top')) || 0;
		var tb = Number($(b).attr('last_top')) || 0;
		if (ta !== tb) { return ta - tb; }
		var za = parseInt($(a).css('z-index'), 10) || 0;
		var zb = parseInt($(b).css('z-index'), 10) || 0;
		if (za !== zb) { return za - zb; }
		return $(a).index() - $(b).index();
	});
	var z = jawnos_always_on_top_base;
	$.each(list, function(i, el) {
		z++;
		$(el).css({ 'z-index': z, '--frame_z': Math.max(jawnosWindowStackTune('--window_frame_z_floor', 2147483000), z + 3) });
		$(el).find('.window_contents').css({ 'z-index': z });
		$(el).find('.top_navbar').css({ 'z-index': z + 1 });
	});
}

function jawnosWindowAlwaysOnTopSet(win, on) {
	win = $(win).first();
	if (!win.length) { return; }
	win.attr('always_on_top', on ? 'yes' : 'no');
	win.toggleClass('window_always_on_top', !!on);
	win.find('.ontop_button').attr('status', on ? 'on' : 'off');
	if (on) {
		win.attr('last_top', Date.now());
		jawnosWindowAlwaysOnTopApply();
	}
}

function jawnosWindowAlwaysOnTopToggle(win) {
	win = $(win).first();
	if (!win.length) { return; }
	var on = win.attr('always_on_top') == 'yes';
	jawnosWindowAlwaysOnTopSet(win, !on);
	if (on) {
		// down from the band: an ordinary raise finds its place in the pile again
		topLevelNow(win);
	}
	if (typeof jawnosWindowFocusApply == 'function') { jawnosWindowFocusApply(); }
	if (typeof jawnosTaskbarPinsRefresh == 'function') { jawnosTaskbarPinsRefresh(); }
}

function topLevelNow(win) {

	if (win.length > 0) {
		if (win.find('.window_contents')) {
			// the counter keeps step with the whole band, provided layers
			// included, so a press brings the window over the topmost of them
			$($('.wind').toArray().concat(jawnosWindowStackLayerEls())).each(function(i,v) {
				if ($(v).attr('always_on_top') == 'yes') { return; }
				var z = numeral($(v).css('z-index')).value();
				if (z > top_level_now) {
					top_level_now = z;
				}
			});

			var now = Date.now();
			win.find('.window_contents').css({ 'z-index': top_level_now + 1 });
			win.find('.top_navbar').css({ 'z-index': top_level_now + 2 });
			// The frame ring must out-paint both of those whatever they climb to: a
			// restored window can carry a z-index past the ring's own huge default,
			// which would lift the bar over its own frame. Tracking the same base
			// keeps the ring on top; the floor keeps it above every template's
			// in-window z-index in the ordinary case, where it stays the huge value.
			win.css('--frame_z', Math.max(jawnosWindowStackTune('--window_frame_z_floor', 2147483000), top_level_now + 3));
			win.css({ 'z-index': top_level_now + 1 });
			top_level_now = (Number(top_level_now) + 1);
			win.attr('last_top', now);
		}
		else {
			top_level_now = (Number(top_level_now) + 1);
		}
		win.resizable({
			start: function(p) {
			},
			stop: function(p) { 
			}
		});
	}
	// the on-top band is re-laid over the window just raised
	jawnosWindowAlwaysOnTopApply();
	// the taskbar's window tiles wear the state: the raised one sinks
	if (typeof jawnosTaskbarPinsRefresh == 'function') { jawnosTaskbarPinsRefresh(); }
	return top_level_now;
}

var everythingMoves = {};
var forbidden = [ 'save_appointment', 'delete_app', 'edit_app_submit', 'task_admin_input', 'task_input', 'delete_task' ];

/* The move recorder below runs on every wheel, touch, click, key and change
   inside a window. It used to read $(v).css('overflow') for every div and
   span in the window on every event; on the Claims board (thousands of
   elements) that pegged a core while the person scrolled or typed. Cache the
   scrollable elements on the window instead: a MutationObserver marks the
   cache stale when its content changes, and a short floor keeps a churning
   window from rescanning more than twice a second. */
var jawnosWindowScrollableNodes = function(wind) {
	var el = wind && wind[0];
	if (!el) { return []; }
	var entry = el.__jawnosScrollables;
	if (!entry) {
		entry = { at: 0, list: [], dirty: true, observer: null };
		if (typeof MutationObserver === 'function') {
			try {
				entry.observer = new MutationObserver(function() { entry.dirty = true; });
				entry.observer.observe(el, { childList: true, subtree: true });
			} catch (err) { entry.observer = null; }
		}
		el.__jawnosScrollables = entry;
	}
	var now = Date.now();
	if (!entry.dirty && now - entry.at < 5000) { return entry.list; }
	if (entry.dirty && entry.at && now - entry.at < 500) { return entry.list; }
	var list = [];
	var nodes = el.querySelectorAll ? el.querySelectorAll('div,span') : [];
	for (var i = 0; i < nodes.length; i++) {
		var v = nodes[i];
		var style = (typeof window !== 'undefined' && window.getComputedStyle)
			? window.getComputedStyle(v) : null;
		if (style && style.overflow === 'scroll') { list.push(v); }
	}
	entry.list = list;
	entry.at = now;
	entry.dirty = false;
	return list;
};

$(document).on('mousewheel touchmove click keyup change','.wind',function(e) {
	var wind = $(this);
	var app = wind.attr('app');
	var allowed = 1;
	if (!everythingMoves[app]) {
		everythingMoves[app] = { moves: [], lastTimestamp: Date.now(), timeouts: {} };
	}

	//var scroll = wind.scrollTop();
	var offset = wind.offset();
	var movement = e.type;
	var contents = wind.find('.appointment_contents');
	var appointment = contents.length > 0 ? 1 : 0;
	var appt_contents_scroll = contents.length ? contents.scrollTop() : 0;
	var scrolls = [];
	var scrollNodes = jawnosWindowScrollableNodes(wind);
	for (var sn = 0; sn < scrollNodes.length; sn++) {
		var v = $(scrollNodes[sn]);
		var sclassList = [];
		$.each(v[0].classList, function(i,c) {
			sclassList.push(c);
		});
		var rsclassList = '';
		$.each(sclassList, function(i,c) {
			rsclassList += '.' + c;
		});
		var height = v.height();
		var width = v.width();
		var scrollTop = v.scrollTop();
		var scrollPercent = scrollTop / height;
		scrolls.push({ classList: rsclassList, scrollTop: scrollTop, scrollPercent: scrollPercent });
	}
	var classList = [];
	$.each(e.target.classList, function(i,v) {
		classList.push(v);
	});
	var attributes = [];
	$.each(e.target.attributes, function(i,v) {
		if (v.name != 'style') {
			attributes.push({ attr: v.name, value: v.value } );
		}
	});
	var value = e.target.value;
	var rattributes = '';
	var rclassList = '';
	$.each(attributes, function(i,v) {
		rattributes += '[' + v['attr'] + '="' + v['value'] + '"]';
	});
	$.each(classList, function(i,v) {
		$.each(forbidden, function(ie,ve) {
			if (v == ve ) {
				allowed = 0;
			}
		});
		rclassList += '.' + v;
	});

	var data = { 
		app: app, 
		attributes: attributes, 
		classList: classList, 
		movement: movement, 
		scrolls: scrolls,
		offset: offset,
		appointment: appointment,
		value: value,
		type: 'move',
		allowed: allowed
	};
	everythingMoves[app].moves.push(data);
	if (ws[app].readyState == 1 && e.isTrigger != 3 && allowed == 1) {
		everythingMoves[app].timeouts[e.type] = setTimeout(function() {
			clearTimeout(everythingMoves[app].timeouts[e.type]);
			data = everythingMoves[app].moves[everythingMoves[app].moves.length - 1];
			everythingMoves[app].moves = [];
			var jdata = JSON.stringify(data);
			//$.each(ws, function(i,v) {
			//	if (i.match(app + '@')) {
			//		ws[i].send(jdata);
			//	}
			//});
			ws[app].send(jdata);
		},10);
	}
});

function selectorMaker(target,censored) {
	var classList = [];
	var allowed = 1;

	if (target != undefined) {
		$.each(target.classList, function(i,v) {
			classList.push(v);
		});
		var attributes = [];
		$.each(target.attributes, function(i,v) {
			if (v.name != 'style') {
				attributes.push({ attr: v.name, value: v.value } );
			}
		});
		var rattributes = '';
		var rclassList = '';
		$.each(attributes, function(i,v) {
			if (v['attr'] != 'class') {
				if (v['value'] != '') {
					rattributes += '[' + v['attr'] + '="' + v['value'] + '"]';
				}
				else {
					rattributes += '[' + v['attr'] + ']';
				}
			}
		});
		$.each(classList, function(i,v) {
			if (censored == 'yes') {
				$.each(forbidden, function(ie,ve) {
					if (v == ve && movement == 'click') {
						allowed = 0;
					}
				});
			}
			rclassList += '.' + v;
		});
	}
	else { return ''; }
	if (allowed == 1) {
		return rclassList + rattributes;
	}
	else {
		return '';
	}
}

function topWindow(apper, screen) {
	var windows = [];
	var zindex = 0;
	$('.wind').each(function(i,v) {
		var app = $(v).attr('app');
		// a window playing its out motion is no longer the front: the next press
		// should raise what remains, not this one on its way out
		if (app != apper && $(v).css('z-index') > zindex
			&& (screen ? screen.onScreen.has(v) : jawnosWindowOnScreen(v))
			&& !(typeof jawnosWindowEffectLeaving == 'function' && jawnosWindowEffectLeaving(v))) {
			zindex = $(v).css('z-index');
			windows.push(app);
		}
	});
	return windows[windows.length - 1];
}

function topDialog() {
	var dialogs = [];
	var zindex = 0;
	$('.dialog_box').each(function(i,v) {

	});

}


$(document).on('resize', '.wind', function() { 
	var w = $(this);
	windowDimensionSetter(w);
});

function windowDimensionSetter(w) {
	var view = w.attr('view');
	if (!windowPhoneChecker() && w.length > 0) {
		var app = w.attr('app');
		var height = w.height();
		var width = w.width();
		// A window's box is its own style position, not offset(): an effect
		// animates a transform, and offset() is the transformed rect - the first
		// frame of the snap's stretch read a half as a narrow, shifted free window,
		// so the half box was saved over free_dimensions. A hidden window has no
		// offset (jQuery returns undefined) and keeps the view it wears.
		var off = w.offset();
		if (!off) { return; }
		var top = parseFloat(w.css('top'));
		var left = parseFloat(w.css('left'));
		if (isNaN(top)) { top = off.top; }
		if (isNaN(left)) { left = off.left; }
		var right = (left + width);
		// The screen the place was saved on travels with it, so the same place can
		// be rescaled onto a smaller or larger one.
		var dimensions = JSON.stringify({ 'width': width, 'height': height, 'top': top, 'left': left,
			'vw': $(window).width(), 'vh': $(window).height() });
		// The press preview reads the pinned place from jawnos_app_places. The
		// layout seeds it from the settings rows, but a place whose row is split
		// across the machine and its device class (Music), or whose row was never
		// written (a restored shell), is not in that seed. The settled window is
		// the same place the real open lands on, so keep the map current here -
		// including a restore, which windowPlaceRestore keeps out of the save.
		var pinned = (typeof windowPlaceIsLocked === 'function' && windowPlaceIsLocked(w));
		if (app && typeof jawnos_app_places != 'undefined' && jawnos_app_places) {
			if (pinned) {
				jawnos_app_places[app] = { width: width, height: height, top: top, left: left,
					vw: $(window).width(), vh: $(window).height() };
			}
			else { delete jawnos_app_places[app]; }
		}
		// Only a pinned window remembers where it is. An unpinned one is a window
		// with no place of its own: moving it must not quietly pin it. A pinned
		// window that is being rescaled onto this screen (windowPlaceRestore) is
		// not being moved by the person either.
		if (w.attr('place_restoring') == '1') { return; }
		if (pinned) {
			settingSetter({ 'app': app, 'setting': 'dimensions', 'value': dimensions });
		}
		// The page's UI zoom paints a CSS pixel larger than a screen pixel: a
		// window's left and width are CSS pixels while the viewport is screen
		// pixels. Comparing them through one desk width keeps a half a half at
		// every zoom instead of reading a zoomed half as a free window.
		var desk_width = (typeof windowHalfDesk == 'function') ? windowHalfDesk().width : $(window).width();
		if (!(desk_width > 0)) { desk_width = $(window).width(); }
		if ((width / desk_width) > .95) {
			w.attr('view', 'max');
		} else if (left <= 1 && (right <= (desk_width / 2 + 5) && right >= (desk_width / 2 - 5))) {
			w.attr('view', 'left');
		} else if (right > desk_width - 1 && (left >= (desk_width / 2 - 5) && left <= (desk_width / 2 + 5))) {
			w.attr('view', 'right');
		} else { 
			w.attr('view', '');
			w.attr('free_dimensions', dimensions);
		}
	}
	if (w.attr('view') != view) {
		windowBackgroundAdjuster();
	}
}

// jQuery's own :visible predicate, read directly: an element paints when it has
// an offset box or a client rect. Calling it here avoids re-running Sizzle, and
// the windows are position: fixed, so offsetParent cannot stand in for it.
function jawnosWindowOnScreen(el) {
	return !!(el.offsetWidth || el.offsetHeight || el.getClientRects().length);
}

// One pass over the desk for the passes that all need the same answer: which
// windows and dialogs are on screen, which window is in front, and which window
// or dialog is in front. byKey/byApp are the dock face's lookups, built once
// instead of scanned per face; each keeps the first match in document order.
function jawnosWindowsOnScreen() {
	var onScreen = new Set();
	var byKey = new Map();
	var byApp = new Map();
	var top = null, topz = -1;
	var topWindow = null, topWindowZ = -1;
	$('.wind, .dialog_box').each(function() {
		var el = this;
		var dialog = el.classList.contains('dialog_box');
		if (jawnosWindowOnScreen(el)) {
			onScreen.add(el);
			var z = parseInt($(el).css('z-index'), 10) || 0;
			if (z >= topz) { topz = z; top = el; }
			if (!dialog && z >= topWindowZ) { topWindowZ = z; topWindow = el; }
		}
		var id;
		if (dialog) {
			id = el.getAttribute('data-dialog-id');
			if (id !== null && !byKey.has('dialog:' + id)) { byKey.set('dialog:' + id, el); }
		}
		else {
			id = el.getAttribute('data-terminal-id');
			if (id !== null && !byKey.has('terminal:' + id)) { byKey.set('terminal:' + id, el); }
			id = el.getAttribute('data-window-id');
			if (id !== null && !byKey.has('window:' + id)) { byKey.set('window:' + id, el); }
			id = el.getAttribute('app');
			if (id !== null && !byApp.has(id)) { byApp.set(id, el); }
		}
	});
	return { onScreen: onScreen, top: top, topWindow: topWindow, byKey: byKey, byApp: byApp };
}

/* --- the visual a person can actually see --------------------------------
 *
 * A window can still be the front of the stack and yet have nothing of it on
 * the glass: a panel, another window, the desk's own background or a covered
 * workspace sits over it. The app inside keeps its timer, video or canvas
 * running, and on a phone that paint is the largest steady cost. The frame
 * stays where it is (and stays hit-testable); only .window_contents pauses.
 * The next sweep samples the part of the window's own box that is on the
 * glass, title bar and frame included: a window in a cascade is still seen
 * through the strip that shows. While the window or one of its children is
 * the top thing under a sample
 * point, the content is visible and runs. A window a panel or another window
 * only partly covers is still on the glass, so it keeps drawing; only a window
 * with no point of its visible box on top (a full cover, or nothing left on
 * the screen) has its content hidden and the app told, so a canvas or an
 * animation loop can stop too. Bringing the window forward calls the wake,
 * which restores the content before the next paint.
 */
var jawnosVisualSweepTimer = null;

function jawnosWindowContentBox(win) {
	var content = win.querySelector ? win.querySelector('.window_contents') : null;
	var rect = (content && content.getBoundingClientRect) ? content.getBoundingClientRect() : null;
	if (!rect || rect.width < 2 || rect.height < 2) {
		rect = win.getBoundingClientRect ? win.getBoundingClientRect() : null;
	}
	return rect;
}

// The part of a window that is on the screen: the window's own box, frame and
// navbar included, clipped to the viewport. A window dragged half off an edge
// keeps the half that still shows. The whole window is what the check samples,
// not just its content box: in a cascade the strip a back window still shows is
// its title bar, and a window whose content is fully covered but whose bar is
// on the glass is partly seen and keeps drawing. The frame also stays
// hit-testable while the content is paused, so a paused window can never hide so
// well that the sweep stops seeing it and leaves it blank for good.
function jawnosWindowVisibleBox(win) {
	var rect = (win && win.getBoundingClientRect) ? win.getBoundingClientRect() : null;
	if (!rect || rect.width < 2 || rect.height < 2) { rect = jawnosWindowContentBox(win); }
	if (!rect) { return null; }
	var vw = window.innerWidth || document.documentElement.clientWidth || 0;
	var vh = window.innerHeight || document.documentElement.clientHeight || 0;
	if (!vw || !vh) { return null; }
	var left = Math.max(rect.left, 0);
	var top = Math.max(rect.top, 0);
	var right = Math.min(rect.right, vw);
	var bottom = Math.min(rect.bottom, vh);
	if (right - left < 2 || bottom - top < 2) { return null; }
	return { left: left, top: top, right: right, bottom: bottom, width: right - left, height: bottom - top };
}

function jawnosWindowActuallyVisible(win) {
	if (!win || !document || document.hidden) { return false; }
	var $win = $(win);
	if (!$win.length || !$win.is(':visible') || $win.hasClass('jawnos_ws_away')) { return false; }
	if (($win.attr('ws_visible') || '') === 'no') { return false; }
	var rect = jawnosWindowVisibleBox(win);
	if (!rect) { return false; }
	// The common case is an uncovered window whose middle is on top: answer from
	// one sample instead of building and probing the whole edge walk every tick.
	var centerHit = document.elementFromPoint((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2);
	if (centerHit && (centerHit === win || win.contains(centerHit) || (centerHit.closest && centerHit.closest('.wind') === win))) { return true; }
	// Walk the whole visible box, edges included. One sampled point of the
	// window itself on top is enough: a window a panel or another window only
	// partly covers is still seen, and keeps drawing; only a window with no
	// sampled point of its box on the glass pauses. The walk hugs the edges -
	// the title bar and the frame - because in a cascade a back window shows
	// only a thin strip of its bar under the window in front, and a grid of
	// interior rows (or a row read on the boundary, which falls to the element
	// behind) steps straight over it and blanks a window that is plainly on the
	// glass. Each edge is walked (inset a pixel, so a boundary point cannot
	// land outside the window), and a coarse grid covers a window exposed only
	// in the middle.
	var stepX = Math.max(1, Math.ceil(rect.width / 16));
	var stepY = Math.max(1, Math.ceil(rect.height / 16));
	var xs = [];
	var ys = [];
	var x, y;
	for (x = rect.left; x <= rect.right; x += stepX) { xs.push(x); }
	for (y = rect.top; y <= rect.bottom; y += stepY) { ys.push(y); }
	var pts = [];
	for (var a = 0; a < xs.length; a++) {
		pts.push([xs[a], rect.top + 1]);
		pts.push([xs[a], rect.bottom - 1]);
	}
	for (var bb = 0; bb < ys.length; bb++) {
		pts.push([rect.left + 1, ys[bb]]);
		pts.push([rect.right - 1, ys[bb]]);
	}
	for (var i = 1; i < 4; i++) {
		for (var j = 1; j < 4; j++) {
			pts.push([xs[Math.floor((xs.length - 1) * i / 4)], ys[Math.floor((ys.length - 1) * j / 4)]]);
		}
	}
	for (var p = 0; p < pts.length; p++) {
		var hit = document.elementFromPoint(pts[p][0], pts[p][1]);
		if (hit && (hit === win || win.contains(hit) || (hit.closest && hit.closest('.wind') === win))) { return true; }
	}
	return false;
}

function jawnosWindowVisualSet(win, paused) {
	if (!win) { return; }
	var $win = $(win);
	if ($win[0].__jawnosVisualPaused === !!paused) { return; }
	$win[0].__jawnosVisualPaused = !!paused;
	$win.toggleClass('jawnos_visual_paused', !!paused);
	$win.attr('data-jawnos-visible', paused ? 'no' : 'yes');
	if (paused) {
		$win.find('video,audio').each(function () {
			if (!this.paused) {
				this.__jawnosVisualWasPlaying = true;
				try { this.pause(); } catch (e) { /* the clip is already gone */ }
			}
		});
	}
	else {
		$win.find('video,audio').each(function () {
			if (this.__jawnosVisualWasPlaying) {
				this.__jawnosVisualWasPlaying = false;
				try {
					var played = this.play();
					if (played && played.catch) { played.catch(function () { }); }
				} catch (e) { /* a resumed clip may still be refused */ }
			}
		});
	}
	try {
		win.dispatchEvent(new CustomEvent('jawnos:window-visibility', {
			bubbles: true,
			detail: { window: win, app: $win.attr('app') || '', visible: !paused }
		}));
	} catch (e) { /* an app that has no listener simply paints when shown */ }
}

function jawnosWindowVisualWake(win) {
	if (!win) { return; }
	jawnosWindowVisualSet(win, false);
	// Let the raise motion land before judging which windows are covered: the
	// travel runs for 320-384ms, and a sweep in the middle of it pauses and
	// repaints the very windows the person is watching.
	setTimeout(jawnosWindowVisibilitySweep, 700);
}

function jawnosWindowVisibilitySweep() {
	// A window in a travel is drawn at its old box. Judging it now can pause a
	// window that is on its way to a visible slot, and the next sweep wakes it as
	// a flash across the stack. Let the motion land before the sweep judges.
	if (typeof document != 'undefined' && !document.hidden) {
		if (typeof document.querySelector == 'function') {
			// Native checks first: an empty desk has no .wind rows, and the 1 Hz
			// sweep must not pay for jQuery selection when there is nothing to judge.
			if (document.querySelector('.wind.jawnos_effect_travel')) { return; }
			if (!document.querySelector('.wind')) { return; }
		} else if ($('.wind.jawnos_effect_travel').length) { return; }
	}
	$('.wind').each(function () {
		jawnosWindowVisualSet(this, !jawnosWindowActuallyVisible(this));
	});
}
if (typeof window !== 'undefined') {
	window.jawnosWindowVisibilitySweep = jawnosWindowVisibilitySweep;
	window.jawnosWindowVisualWake = jawnosWindowVisualWake;
}

if (typeof window !== 'undefined' && typeof document !== 'undefined' && typeof $ === 'function') {
	$(function () {
		jawnosWindowVisibilitySweep();
		if (jawnosVisualSweepTimer) { clearInterval(jawnosVisualSweepTimer); }
		jawnosVisualSweepTimer = setInterval(jawnosWindowVisibilitySweep, 1000);
	});
	$(document).on('jawnos:windows-changed jawnos:workspace-changed', function () {
		setTimeout(jawnosWindowVisibilitySweep, 100);
	});
	$(window).on('resize', function () { setTimeout(jawnosWindowVisibilitySweep, 120); });
	$(document).on('pointerup', function () { setTimeout(jawnosWindowVisibilitySweep, 260); });
	if (document.addEventListener) {
		document.addEventListener('visibilitychange', function () {
			setTimeout(jawnosWindowVisibilitySweep, 60);
		});
	}
}

// Place one background layer, writing only what actually changed. The view
// poll calls the adjuster every few seconds; re-assigning the same width and
// left still marks style dirty, and the next visibility read turns that into a
// full layout of a desk that has not moved.
function windowBackgroundPlace(el, width, left, fixed) {
	if (!el) { return; }
	if (el.style.width !== width) { el.style.width = width; }
	if (el.style.left !== left) { el.style.left = left; }
	if (fixed && el.style.position !== 'fixed') { el.style.position = 'fixed'; }
}

function windowBackgroundAdjuster(data) {
	if (!data) { data = {}; }
	// Ask the edge windows first, and read each one's visibility without Sizzle:
	// the poll runs every few seconds, and the old :visible filter re-asked the
	// engine for layout once per matching window even when nothing sat at an edge.
	var leftFree = 1, rightFree = 1;
	var edge_windows = (typeof document.querySelectorAll === 'function')
		? document.querySelectorAll('.wind[view="left"], .wind[view="right"]') : null;
	if (edge_windows) {
		for (var ew = 0; ew < edge_windows.length; ew++) {
			var edge = edge_windows[ew];
			if (!jawnosWindowOnScreen(edge)) { continue; }
			if (edge.getAttribute('view') === 'left') { leftFree = 0; }
			else { rightFree = 0; }
			if (!leftFree && !rightFree) { break; }
		}
	}
	else {
		$('.wind[view="left"], .wind[view="right"]').each(function() {
			if (!jawnosWindowOnScreen(this)) { return; }
			if (this.getAttribute('view') === 'left') { leftFree = 0; }
			else { rightFree = 0; }
			if (!leftFree && !rightFree) { return false; }
		});
	}
	var layout = localStorage.getItem('layout') || '';
	var layout_el = layout ? document.getElementById(layout) : null;
	var full = (leftFree == rightFree) ? 1 : 0;
	// The layer behind a snapped window gives way to the visible half. A pixel
	// half of the viewport paints through the page's UI zoom and lands past the
	// window's own edge, so both shares are written as percentages: they are
	// measured against the viewport and land on the glass at every zoom.
	var zoom = (typeof jawnosZoomFactor == 'function') ? jawnosZoomFactor() : 1;
	if (!(zoom > 0)) { zoom = 1; }
	var half_share = Math.round(5000 / zoom) / 100;
	if (!(half_share > 0 && half_share < 100)) { half_share = 50; }
	var width = full ? '100%' : (half_share + '%');
	var left = full ? '0px' : ((leftFree == 1) ? '0%' : (half_share + '%'));
	// Every other printer canvas fills the desk. The layers that give way to a
	// snapped window are placed below - the timeline is the current layout canvas,
	// and it draws at #background's width - so they are left out of this reset;
	// writing them here and putting them back would dirty the desk on every poll.
	var background_el = document.getElementById('background');
	var desk_el = document.getElementById('desk_layer');
	var backgrounds = document.querySelectorAll('.background');
	for (var i = 0; i < backgrounds.length; i++) {
		if (backgrounds[i] === background_el || backgrounds[i] === desk_el || backgrounds[i] === layout_el) { continue; }
		windowBackgroundPlace(backgrounds[i], '100%', '0px', 0);
	}
	windowBackgroundPlace(background_el, width, left, !full);
	windowBackgroundPlace(desk_el, width, left, !full);
	windowBackgroundPlace(layout_el, width, left, !full);
	if (data['caller'] != 'calculator') {
		calculator();
	}
	taskbarDisplayer();
}

function windowDrawerOpener(app,content) {
	var wind = $('.wind[app="' + app + '"]');
	wind.find('.window_drawer_contents').html(content).show();
	wind.find('.window_drawer').show();
	wind.find('.window_contents').hide();
	textareaUpgrader();
}

$(document).on('click', '.window_drawer_closer', function() {
	var wind = $(this).closest('.wind');
	var app = wind.attr('app');
	windowDrawerCloser(app);
});

function windowDrawerCloser(app) {
	var wind = $('.wind[app="' + app + '"]');
	wind.find('.window_drawer').hide();
	wind.find('.window_contents').show();
}

function windowDrawerToggle(app) {

}


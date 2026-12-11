
// The play appointment is recorded by game_session.js. The first control inside
// the game starts it; later controls only touch it.
//
// One window per copy. Each Pipedream window owns a board, a level, a hand and
// its own frame loop, keyed by the `.wind` id; the two windows never share a
// board. The play session stays shared (a game is a game, whichever window the
// person is touching) and so does the page-wide key listener below.
var pipedreamWindows = {};
var pipedreamWindowCurrent = '';
var pipedreamBound = false;

// The `.wind` a node, id or the running template script names.
function pipedreamWind(el) {
	var node = null;
	if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' && el && typeof document !== 'undefined' && document.getElementById) {
		node = document.getElementById(el) || document.getElementById('window_' + el);
	}
	if (!node && typeof document !== 'undefined' && document.currentScript) {
		var script = document.currentScript;
		if (script.closest) { node = script.closest('.wind'); }
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return node; }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return owner; }
	}
	return null;
}

function pipedreamFrontWindow() {
	if (typeof document === 'undefined' || !document.querySelectorAll) { return null; }
	var wins = document.querySelectorAll('.wind[app="pipedream"]');
	var pick = null;
	var z = -Infinity;
	for (var i = 0; i < wins.length; i++) {
		var v = wins[i];
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(v)) { continue; }
		var n = parseInt((typeof window !== 'undefined' && window.getComputedStyle) ? window.getComputedStyle(v).zIndex : 0, 10);
		if (isNaN(n)) { n = 0; }
		if (!pick || n >= z) { z = n; pick = v; }
	}
	if (!pick && wins.length) { pick = wins[wins.length - 1]; }
	return pick;
}

// Resolve the pane for one window. A newly appended window is the one an entry
// point means; a restore's follow-up call lands after the template already
// bound it, so the window last started is the next best answer.
function pipedreamResolveRoot(el) {
	var win = pipedreamWind(el);
	if (!win && typeof document !== 'undefined' && document.currentScript) {
		var script = document.currentScript;
		if (script.closest) { win = script.closest('.wind'); }
	}
	var root = win ? win.querySelector('#pipedream') : null;
	if (root) { return root; }
	if (typeof document === 'undefined') { return null; }
	var wins = document.querySelectorAll ? document.querySelectorAll('.wind[app="pipedream"]') : [];
	for (var i = wins.length - 1; i >= 0; i--) {
		var pane = wins[i].querySelector('#pipedream');
		if (pane && pane.getAttribute('data-pd-init') !== '1') { return pane; }
	}
	if (el === undefined && pipedreamWindowCurrent && document.getElementById) {
		var current = document.getElementById(pipedreamWindowCurrent);
		if (current && current.querySelector) {
			var current_root = current.querySelector('#pipedream');
			if (current_root) { return current_root; }
		}
	}
	return document.getElementById ? document.getElementById('pipedream') : null;
}

// The slot for one window: its root, its game control and the frame handle that
// steps this window's liquid.
function pipedreamWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(pipedreamWindows, id)) {
		pipedreamWindows[id] = { id: id, root: null, game: null, anim: null };
	}
	return pipedreamWindows[id];
}

function pipedreamRootVisible(root) {
	if (!root) { return false; }
	if (typeof root.getClientRects === 'function' && root.getClientRects().length === 0) { return false; }
	return (root.offsetWidth || 0) > 0 && (root.offsetHeight || 0) > 0;
}

// With no argument the play session asks whether any Pipedream window is on
// screen; pass a node to ask about one window only.
function pipedreamScreen() {
	if (typeof document === 'undefined' || !document.getElementById) { return false; }
	if (arguments.length && arguments[0]) { return pipedreamRootVisible(pipedreamResolveRoot(arguments[0])); }
	var wins = document.querySelectorAll ? document.querySelectorAll('.wind[app="pipedream"]') : [];
	for (var i = 0; i < wins.length; i++) {
		if (pipedreamRootVisible(wins[i].querySelector('#pipedream'))) { return true; }
	}
	if (!wins.length && document.getElementById) { return pipedreamRootVisible(document.getElementById('pipedream')); }
	return false;
}

// Stop the frame loop that steps the liquid and redraws the board.
function pipedreamStopTicker(id) {
	var slot = (id !== undefined && id !== null && pipedreamWindows[id]) ? pipedreamWindows[id] : null;
	if (!slot || !slot.anim) { return; }
	if (typeof cancelAnimationFrame === 'function') { cancelAnimationFrame(slot.anim); }
	else if (typeof clearTimeout === 'function') { clearTimeout(slot.anim); }
	slot.anim = null;
}

// Pause every window; pagehide and a hidden tab are house-wide, not one pane's.
function pipedreamPauseAll() {
	Object.keys(pipedreamWindows).forEach(function (id) {
		var slot = pipedreamWindows[id];
		if (slot.root && slot.root.isConnected === false) { return; }
		if (slot.game && slot.game.pause) { slot.game.pause(); }
	});
}

// The window in front owns the arrow keys while it is the top window. The other
// windows keep their boards and clocks, but a shared key listener has to choose.
function pipedreamFrontGame() {
	var win = pipedreamFrontWindow();
	if (win) {
		var id = win.id || '';
		if (pipedreamWindows[id] && pipedreamWindows[id].game) { return pipedreamWindows[id].game; }
	}
	var ids = Object.keys(pipedreamWindows);
	for (var i = ids.length - 1; i >= 0; i--) {
		var slot = pipedreamWindows[ids[i]];
		if (slot.root && slot.root.isConnected === false) { continue; }
		if (slot.game) { return slot.game; }
	}
	return null;
}

function pipedreamBindGlobal() {
	if (pipedreamBound) { return; }
	pipedreamBound = true;
	if (typeof window !== 'undefined' && window.addEventListener) {
		window.addEventListener('pagehide', function () {
			pipedreamPauseAll();
		});
	}
	if (typeof document !== 'undefined' && document.addEventListener) {
		document.addEventListener('visibilitychange', function () {
			if (document.visibilityState === 'hidden') { pipedreamPauseAll(); }
		});
		document.addEventListener('keydown', function (e) {
			var game = pipedreamFrontGame();
			if (game && game.key) { game.key(e); }
		});
	}
}

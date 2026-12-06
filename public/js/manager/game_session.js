// A browser game records play the way the Gou's emulated games do: one Games
// appointment per session, paused after a minute without a touch and resumed on
// the next touch within five minutes. The page is the source of the touches
// here, so the clock lives in the page rather than in a /run file.
//
// A game calls jawnosGameSessionStart(name, screen) when play begins and on its
// controls; the screen callback answers whether the game is still on screen.
// Controls after that are heartbeat. The idle timer is the only pause: moving
// focus to another window or app keeps the game in play for the same minute,
// and only closing the game's window (its teardown) or the page posts a stop.
var jawnosGameSession = {
	game: '',
	screen: null,
	last: 0,
	sent: 0,
	started: false,
	paused: false,
	timer: null,
	bound: false
};
var JAWNOS_GAME_QUIET = 60000;
var JAWNOS_GAME_TICK = 5000;
var JAWNOS_GAME_SEND_EVERY = 4000;

function jawnosGameSessionPost(game, state, at, keepalive) {
	if (!game) { return; }
	var body = JSON.stringify({ game: game, state: state, at: Math.round(at) });
	try {
		if (keepalive && navigator.sendBeacon && typeof Blob === 'function') {
			navigator.sendBeacon('/manager/game_play', new Blob([ body ], { type: 'application/json' }));
			return;
		}
		if (typeof fetch !== 'function') { return; }
		fetch('/manager/game_play', {
			method: 'POST',
			headers: { 'Content-Type': 'application/json' },
			body: body,
			keepalive: !!keepalive,
			credentials: 'same-origin'
		});
	}
	catch (e) {
		// a lost beat is a shorter appointment, not a broken game
	}
}

function jawnosGameSessionGame() {
	return jawnosGameSession.game;
}

// True while a game is in play. The websocket beat names the game so the server
// keeps the appointment alive even while its window is behind another one; the
// idle tick is what pauses it, and a closed window stops it outright.
function jawnosGameSessionActive() {
	var s = jawnosGameSession;
	if (!s.game || !s.started || s.paused) { return false; }
	return true;
}

function jawnosGameSessionTick() {
	var s = jawnosGameSession;
	if (!s.started) { return; }
	// One minute with no touch is the whole of the quiet rule. A window that is
	// hidden or behind another app is not a pause: a glance away keeps the play
	// session, and the same idle clock closes it once the minute has passed.
	if (!s.paused && Date.now() - s.last >= JAWNOS_GAME_QUIET) {
		jawnosGameSessionPause();
	}
}

function jawnosGameSessionStart(game, screen) {
	if (!game) { return; }
	// A game that is not on screen (a hidden window, a background tab) does not
	// start a session just because its init ran; the first control starts it.
	if (typeof screen === 'function' && !screen()) { return; }
	if (typeof document !== 'undefined' && document.visibilityState === 'hidden') { return; }
	var s = jawnosGameSession;
	if (s.started && s.game === game) {
		// Any control - a card move or a fresh deal - is a touch. A touch after
		// the quiet window resumes the same appointment through the server's
		// five-minute marker; it never needs a pause request of its own, so a
		// pause and play cannot arrive out of order.
		if (typeof screen === 'function') { s.screen = screen; }
		jawnosGameSessionTouch();
		return;
	}
	if (s.started) { jawnosGameSessionStop(); }
	s.game = game;
	s.screen = screen || null;
	s.last = Date.now();
	s.sent = s.last;
	s.started = true;
	s.paused = false;
	if (!s.timer) { s.timer = setInterval(jawnosGameSessionTick, JAWNOS_GAME_TICK); }
	jawnosGameSessionPost(game, 'play', s.last);
}

function jawnosGameSessionTouch() {
	var s = jawnosGameSession;
	if (!s.started) { return; }
	var now = Date.now();
	s.last = now;
	if (s.paused || now - s.sent >= JAWNOS_GAME_SEND_EVERY) {
		s.paused = false;
		s.sent = now;
		jawnosGameSessionPost(s.game, 'play', now);
	}
}

function jawnosGameSessionPause() {
	var s = jawnosGameSession;
	if (!s.started || s.paused) { return; }
	s.paused = true;
	jawnosGameSessionPost(s.game, 'pause', s.last);
}

function jawnosGameSessionStop() {
	var s = jawnosGameSession;
	if (!s.started) { return; }
	var game = s.game;
	var at = s.last;
	s.started = false;
	s.paused = false;
	s.game = '';
	s.screen = null;
	if (s.timer) { clearInterval(s.timer); s.timer = null; }
	jawnosGameSessionPost(game, 'stop', at, true);
}

function jawnosGameSessionBind() {
	var s = jawnosGameSession;
	if (s.bound) { return; }
	s.bound = true;
	if (typeof window !== 'undefined' && window.addEventListener) {
		window.addEventListener('pagehide', function () {
			if (jawnosGameSession.started) { jawnosGameSessionStop(); }
		});
	}
	if (typeof document !== 'undefined' && document.addEventListener) {
		document.addEventListener('visibilitychange', function () {
			// Coming back asks the idle clock to catch up (a hidden page's timers
			// may have been throttled); hiding is not a pause by itself.
			if (document.visibilityState === 'visible') { jawnosGameSessionTick(); }
		});
	}
}

jawnosGameSessionBind();

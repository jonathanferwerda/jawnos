(function () {
	'use strict';

	var R = window.jawnosRemoteInput = {
		on: false,
		enabled: false,
		controlling: false,
		uuid: '',
		edge: 'right',
		pos: { x: 0.5, y: 0.5 },
		returnArmed: false,
		locked: false,
		wantedLock: false,
		edgeArmed: false,
		edgeSince: 0,
		edgeTimer: null,
		reenter: true,
		lockRetry: false,
		lastClient: { x: null, y: null },
		lastScreen: { x: null, y: null },
		lastMouseAt: 0,
		mouseHasMovement: false,
		queue: [],
		flushTimer: null,
		flushDelay: null,
		inFlight: false,
		sending: false,
		useSocket: false,
		cooldownUntil: 0,
		backend: '',
		screen: null,
		caps: null,
		mods: {},
		hasPointerEvents: false,
		inFlightAt: 0,
		lastError: '',
		bound: false,
		probe: false,
		probeSeq: 0,
		probeE2E: [],
		probeApply: [],
		probeCount: 0,
		probeLast: null
	};

	function panel() { return $('#remote_input_controls'); }

	function selectedName() {
		var opt = $('#remote_control_machine_select').find('option:selected');
		return opt.length ? $.trim(opt.text()) : '';
	}

	function selectedUuid() {
		var select = $('#remote_control_machine_select');
		if (select.length) { return select.val() || ''; }
		var p = panel();
		return p.length ? (p.attr('remote_uuid') || '') : '';
	}

	function currentEdge() {
		var e = $('#remote_input_edge').val();
		if (e !== 'left' && e !== 'right' && e !== 'top' && e !== 'bottom') {
			var p = panel();
			e = (p.length && p.attr('data-edge')) || R.edge || 'right';
		}
		return e;
	}

	function edgeLabel(edge) {
		var opt = $('#remote_input_edge option[value="' + edge + '"]');
		return opt.length ? $.trim(opt.text()) : edge;
	}

	function paints() {
		var state = $('#remote_input_state');
		if (!state.length) { return; }
		var name = selectedName();
		if (!R.on) {
			state.text('');
		}
		else if (!R.uuid) {
			state.text(jawnosT('Pick a machine other than Me first.'));
		}
		else if (R.controlling) {
			var hint = R.locked
				? jawnosT('Move back to the {0} edge or press Escape.', edgeLabel(R.edge))
				: jawnosT('Click or press a key to capture the pointer.');
			var line = jawnosT('Controlling {0}. {1}', name, hint);
			state.text(R.lastError ? (line + ' ' + R.lastError) : line);
		}
		else if (R.lastError) {
			state.text(R.lastError);
		}
		else {
			state.text(jawnosT('Ready. Move into the {0} edge to control {1}.', edgeLabel(R.edge), name));
		}
		$('#remote_input_take').toggle(!R.controlling).prop('disabled', !R.on || !R.uuid);
		$('#remote_input_return').toggle(R.controlling);
		$('#remote_input_type_wrap').toggle(R.controlling);
		$('#remote_input_edge_row').css('opacity', R.on ? 1 : 0.55);
		var probeState = $('#remote_input_probe_state');
		if (probeState.length) { probeState.text(R.probe ? probeSummary() : ''); }
	}

	// A backend that cannot move the pointer, scroll or name a key still answers
	// ok, so the event quietly did nothing. Say which parts are absent instead of
	// leaving the person to guess.
	function capsWarning() {
		if (!R.caps) { return; }
		var missing = [];
		var pointer = (R.caps.pointer !== undefined) ? R.caps.pointer : (R.caps.move || R.caps.move_rel);
		if (!pointer) { missing.push(jawnosT('pointer movement')); }
		if (!R.caps.button) { missing.push(jawnosT('clicks')); }
		if (!R.caps.wheel) { missing.push(jawnosT('the scroll wheel')); }
		if (!R.caps.key) { missing.push(jawnosT('keys')); }
		if (!missing.length) { return; }
		var line = jawnosT('That machine cannot receive {0}.', missing.join(', '));
		if (R.lastError === line) { return; }
		R.lastError = line;
		paints();
	}

	function clampDelta(value) {
		value = Math.round(value || 0);
		return value > 2000 ? 2000 : (value < -2000 ? -2000 : value);
	}

	// The target screen is not always the size of this one. A relative step is
	// scaled so a full swipe across this screen crosses the other screen too,
	// instead of stopping at the size ratio (a 1280 table into a 1920 laptop
	// used to reach 2/3 of the way). A headless target has no screen to ask for,
	// and keeps the raw step.
	function screenScale(target, source) {
		var sw = Number(source && source.width) || 0;
		var sh = Number(source && source.height) || 0;
		var tw = (target && target.length) ? (Number(target[0]) || 0) : 0;
		var th = (target && target.length) ? (Number(target[1]) || 0) : 0;
		if (!sw || !sh || !tw || !th) { return { x: 1, y: 1 }; }
		return { x: tw / sw, y: th / sh };
	}

	function sourceWidth() {
		return R.locked
			? ((window.screen && window.screen.width) || window.innerWidth || 1)
			: (window.innerWidth || 1);
	}

	function sourceHeight() {
		return R.locked
			? ((window.screen && window.screen.height) || window.innerHeight || 1)
			: (window.innerHeight || 1);
	}

	// A trace is a normal event in the batch that no backend injects: it carries
	// the send stamp and the movement that batch represents, the target stamps
	// receive and apply, and the ack brings both halves back to this page.
	function traceBatch(batch) {
		var sum = { dx: 0, dy: 0, rdx: 0, rdy: 0, keys: 0, types: 0 };
		for (var i = 0; i < batch.length; i++) {
			var e = batch[i];
			if (!e) { continue; }
			if (e.t === 'key') { sum.keys++; continue; }
			if (e.t === 'type') { sum.types++; continue; }
			if (e.t !== 'move_rel') { continue; }
			sum.dx += e.dx || 0; sum.dy += e.dy || 0;
			sum.rdx += e.rdx || 0; sum.rdy += e.rdy || 0;
		}
		var id = (sessionStorage.getItem('browser_tab_id') || 'tab') + ':' + (++R.probeSeq);
		batch.unshift({
			t: 'trace', id: id, t0: Date.now(), n: batch.length,
			dx: sum.dx, dy: sum.dy, rdx: sum.rdx, rdy: sum.rdy,
			keys: sum.keys, types: sum.types,
			sw: sourceWidth(), sh: sourceHeight(),
			tw: (R.screen && R.screen.length) ? (Number(R.screen[0]) || 0) : 0,
			th: (R.screen && R.screen.length) ? (Number(R.screen[1]) || 0) : 0
		});
		return batch;
	}

	function probeStats(list) {
		if (!list.length) { return { p50: 0, p95: 0, max: 0 }; }
		var sorted = list.slice().sort(function (a, b) { return a - b; });
		return {
			p50: sorted[Math.floor((sorted.length - 1) * 0.5)],
			p95: sorted[Math.floor((sorted.length - 1) * 0.95)],
			max: sorted[sorted.length - 1]
		};
	}

	function probeSummary() {
		if (!R.probe) { return ''; }
		if (!R.probeCount) { return jawnosT('Trace on. Move or type to measure.'); }
		var e = probeStats(R.probeE2E);
		var a = probeStats(R.probeApply);
		return jawnosT('Trace {0} · round trip {1}/{2}/{3} ms · other machine {4}/{5}/{6} ms',
			R.probeCount, e.p50, e.p95, e.max, a.p50, a.p95, a.max);
	}

	function probeNote(probe) {
		if (!R.probe || !probe) { return; }
		var trace = (probe.traces && probe.traces.length) ? probe.traces[probe.traces.length - 1] : probe;
		var e2e = (typeof probe.e2e === 'number') ? probe.e2e
			: (trace && trace.t0 ? Date.now() - trace.t0 : null);
		var apply = (typeof probe.apply === 'number') ? probe.apply
			: ((typeof probe.recv === 'number' && typeof probe.done === 'number') ? probe.done - probe.recv : null);
		if (e2e !== null && isFinite(e2e) && e2e >= 0) {
			R.probeE2E.push(Math.round(e2e));
			if (R.probeE2E.length > 120) { R.probeE2E.shift(); }
		}
		if (apply !== null && isFinite(apply) && apply >= 0) {
			R.probeApply.push(Math.round(apply));
			if (R.probeApply.length > 120) { R.probeApply.shift(); }
		}
		R.probeCount++;
		R.probeLast = {
			dx: trace && trace.dx, dy: trace && trace.dy,
			rdx: trace && trace.rdx, rdy: trace && trace.rdy,
			sw: trace && trace.sw, sh: trace && trace.sh,
			tw: trace && trace.tw, th: trace && trace.th
		};
		var state = $('#remote_input_probe_state');
		if (state.length) { state.text(probeSummary()); }
	}

	function clearQueue() {
		R.queue = [];
		if (R.flushTimer) { clearTimeout(R.flushTimer); R.flushTimer = null; }
		R.flushDelay = null;
	}

	function pushEvent(ev) {
		if (!R.on || !R.uuid) { return; }
		var q = R.queue;
		var last = q.length ? q[q.length - 1] : null;
		if (ev.t === 'move' && last && last.t === 'move') {
			q[q.length - 1] = ev;
		}
		else if (ev.t === 'move_rel' && last && last.t === 'move_rel') {
			// relative steps add; the browser's own coalescing would otherwise
			// drop motion instead of carrying it to the target
			last.dx = clampDelta((last.dx || 0) + (ev.dx || 0));
			last.dy = clampDelta((last.dy || 0) + (ev.dy || 0));
			if (typeof ev.rdx === 'number') { last.rdx = clampDelta((last.rdx || 0) + ev.rdx); }
			if (typeof ev.rdy === 'number') { last.rdy = clampDelta((last.rdy || 0) + ev.rdy); }
		}
		else if (ev.t === 'type' && last && last.t === 'type') {
			// one string is one type action on the other machine: typing a word
			// must not become a process per character
			last.s = (last.s + ev.s).slice(-2000);
		}
		else {
			q.push(ev);
			if (q.length > 300) { q.splice(0, q.length - 300); }
		}
		scheduleFlush((ev.t === 'move' || ev.t === 'move_rel') ? 12 : 6);
	}

	function scheduleFlush(delay) {
		delay = (typeof delay === 'number') ? delay : 12;
		if (R.flushTimer) {
			// a key waits for a shorter turn than a move already scheduled
			if (delay >= R.flushDelay) { return; }
			clearTimeout(R.flushTimer);
		}
		R.flushDelay = delay;
		R.flushTimer = setTimeout(function () {
			R.flushTimer = null;
			R.flushDelay = null;
			flush();
		}, delay);
	}

	// The input socket: send over the already-open manager websocket from the
	// first batch. The manager's websocket worker is the process that keeps the
	// per-peer control socket alive; a batch posted to the HTTP route starts the
	// dial in a request worker that is gone before the peer's hello, so the socket
	// never became ready and every batch paid signed HTTP (the choppy pointer).
	function socketSend(events) {
		if (typeof ws === 'undefined' || !ws || !ws['server'] || ws['server'].readyState !== 1) { return false; }
		try {
			ws['server'].send(JSON.stringify({
				app: 'server',
				type: 'remote_input',
				browser_tab_id: sessionStorage.getItem('browser_tab_id') || '',
				remote_uuid: R.uuid,
				events: events
			}));
			return true;
		}
		catch (e) { return false; }
	}

	function flush() {
		R.flushTimer = null;
		R.flushDelay = null;
		if (!R.uuid) { return; }
		// A request that never called complete (a dropped link, a paused tab)
		// must not wedge every batch behind it for the rest of the hold.
		if (R.inFlight && R.inFlightAt && Date.now() - R.inFlightAt > 5000) { R.inFlight = false; }
		if (!R.on) {
			// A release may still be waiting behind a batch that was in flight when
			// the panel was switched off; it is the one event that must go through.
			var ending = false;
			for (var n = 0; n < R.queue.length; n++) { if (R.queue[n].t === 'release') { ending = true; } }
			if (!ending) { R.queue = []; return; }
		}
		if (!R.queue.length) { return; }
		if (R.inFlight) { scheduleFlush(); return; }
		var batch = R.queue;
		R.queue = [];
		if (R.probe && R.on) { batch = traceBatch(batch); }
		if (socketSend(batch)) { return; }
		R.inFlight = true;
		R.inFlightAt = Date.now();
		$.ajax({
			url: '/manager/remote_input/send',
			type: 'POST',
			dataType: 'json',
			timeout: 3000,
			data: {
				remote_uuid: R.uuid,
				events: JSON.stringify(batch),
				browser_tab_id: sessionStorage.getItem('browser_tab_id') || ''
			},
			success: function (r) {
				if (r && r.clipboard !== undefined && r.clipboard !== null) { clipboardArrived(r.clipboard); }
				if (r && r.probe) { probeNote(r.probe); }
				if (!r || r.ok === 0 || r.ok === false) {
					R.lastError = (r && r.error) || jawnosT('That machine refused the input.');
					paints();
					return;
				}
				R.backend = r.backend || R.backend;
				R.screen = r.screen || R.screen;
				R.caps = r.caps || R.caps;
				if (R.lastError) { R.lastError = ''; paints(); }
				if (R.backend === 'none') {
					R.lastError = jawnosT('That machine has no input backend installed.');
					paints();
				}
				else { capsWarning(); }
			},
			error: function () {
				R.lastError = jawnosT('That machine did not answer.');
				paints();
			},
			complete: function () {
				R.inFlight = false;
				R.inFlightAt = 0;
				if (R.queue.length) { scheduleFlush(); }
			}
		});
	}

	function sendNow(ev) {
		if (!R.uuid) { return; }
		clearQueue();
		if (R.inFlight) {
			// let the batch in flight finish, then release the keys/buttons on its
			// tail; keeps the release behind the events it is ending
			R.queue = [ev];
			scheduleFlush();
			return;
		}
		if (socketSend([ev])) { return; }
		R.inFlight = true;
		R.inFlightAt = Date.now();
		$.ajax({
			url: '/manager/remote_input/send',
			type: 'POST',
			dataType: 'json',
			timeout: 3000,
			data: { remote_uuid: R.uuid, events: JSON.stringify([ev]), browser_tab_id: sessionStorage.getItem('browser_tab_id') || '' },
			complete: function () {
				R.inFlight = false;
				R.inFlightAt = 0;
				if (R.queue.length) { scheduleFlush(); }
			}
		});
	}

	function isControlTarget(e) {
		return !!(e.target && $(e.target).closest('#remote_input_controls').length);
	}

	// The switch is remembered across a reload, so being on is not enough: the
	// panel must also be open for a machine. Otherwise a restored switch would
	// arm an edge the person cannot see, aimed at the first machine in the list.
	function armed() {
		if (!R.on || !R.uuid) { return false; }
		var box = $('#remote_control');
		return !box.length || box.is(':visible');
	}

	function numberOr(value, fallback) {
		return (typeof value === 'number' && isFinite(value)) ? value : fallback;
	}

	// One move path for both a locked pointer and a free one. A locked pointer
	// has frozen client coordinates on some WebViews and no movementX on
	// others; an unlocked pointer is most honestly tracked by the cursor's own
	// change. Reading the wrong one is what pinned the other screen to an edge.
	function onMove(e) {
		if (!R.on) { return; }
		var mx = numberOr(e.movementX, numberOr(e.webkitMovementX, 0));
		var my = numberOr(e.movementY, numberOr(e.webkitMovementY, 0));
		if (!R.controlling) {
			var now = Date.now();
			var onEdge = !!(armed() && R.reenter && atEdge(e.clientX, e.clientY) && !isControlTarget(e));
			if (!onEdge) {
				R.edgeSince = 0;
				if (R.edgeArmed) { R.edgeArmed = false; paints(); }
				if (R.edgeTimer) { clearTimeout(R.edgeTimer); R.edgeTimer = null; }
				// A return leaves the pointer on the edge; only leaving it arms the
				// edge again, so the release does not immediately re-take.
				if (!atEdge(e.clientX, e.clientY)) { R.reenter = true; }
			}
			else {
				if (!R.edgeSince) { R.edgeSince = now; }
				if (!R.edgeArmed) { R.edgeArmed = true; paints(); }
				// The dwell is a timer, not a check on the next move: a pointer held
				// at the screen edge stops producing mousemove events, and waiting
				// for one is why the way back never reopened.
				if (!R.edgeTimer) {
					R.edgeTimer = setTimeout(edgeDwell, 120);
				}
			}
			R.lastClient = { x: e.clientX, y: e.clientY };
			R.lastScreen = { x: e.screenX, y: e.screenY };
			return;
		}
		var dx = 0, dy = 0;
		if (!R.locked && R.lastClient.x !== null && typeof e.clientX === 'number') {
			dx = e.clientX - R.lastClient.x;
			dy = e.clientY - R.lastClient.y;
		}
		else {
			dx = numberOr(e.movementX, numberOr(e.webkitMovementX, numberOr(e.mozMovementX, 0)));
			dy = numberOr(e.movementY, numberOr(e.webkitMovementY, numberOr(e.mozMovementY, 0)));
			// A browser can lose one axis under lock (movementX stays 0 while
			// movementY works); the screen position still carries that axis.
			if (!dx && R.lastScreen.x !== null && typeof e.screenX === 'number') {
				dx = e.screenX - R.lastScreen.x;
			}
			if (!dy && R.lastScreen.y !== null && typeof e.screenY === 'number') {
				dy = e.screenY - R.lastScreen.y;
			}
		}
		R.lastClient = { x: e.clientX, y: e.clientY };
		R.lastScreen = { x: e.screenX, y: e.screenY };
		if (!dx && !dy) { return; }
		var srcW = sourceWidth();
		var srcH = sourceHeight();
		R.pos.x = Math.max(0, Math.min(1, R.pos.x + dx / Math.max(1, srcW)));
		R.pos.y = Math.max(0, Math.min(1, R.pos.y + dy / Math.max(1, srcH)));
		if (!R.returnArmed && awayFromStart()) { R.returnArmed = true; }
		// Relative deltas, not an absolute position: the target may be headless
		// (no display to ask for its screen size), and a relative step still
		// moves its pointer. The step is scaled by the two screens' ratio so a
		// swipe across this screen crosses the other one, not 2/3 of it.
		var scale = screenScale(R.screen, { width: srcW, height: srcH });
		var move = { t: 'move_rel', dx: clampDelta(dx * scale.x), dy: clampDelta(dy * scale.y) };
		if (R.probe) {
			move.rdx = clampDelta(dx);
			move.rdy = clampDelta(dy);
			move.sw = srcW;
			move.sh = srcH;
		}
		pushEvent(move);
		if (R.returnArmed && backToStart()) { release('edge'); }
	}

	function atEdge(x, y) {
		var pad = 3;
		if (R.edge === 'left') { return x <= pad; }
		if (R.edge === 'right') { return x >= window.innerWidth - pad - 1; }
		if (R.edge === 'top') { return y <= pad; }
		return y >= window.innerHeight - pad - 1;
	}

	// The dwell fires without another mousemove. If the return cooldown is
	// still running it waits rather than dropping the attempt, because the
	// pointer may never move again now that it is pinned to the edge.
	function edgeDwell() {
		R.edgeTimer = null;
		if (!armed() || R.controlling || !R.reenter) { return; }
		if (!atEdge(R.lastClient.x, R.lastClient.y)) { return; }
		if (Date.now() < R.cooldownUntil) { R.edgeTimer = setTimeout(edgeDwell, 120); return; }
		take();
	}

	function startPosition(edge) {
		if (edge === 'left') { return { x: 1, y: 0.5 }; }
		if (edge === 'right') { return { x: 0, y: 0.5 }; }
		if (edge === 'top') { return { x: 0.5, y: 1 }; }
		return { x: 0.5, y: 0 };
	}

	// The edge the pointer must come back to: the touching edge of the other
	// screen, which is the same side of this view that was named.
	function backToStart() {
		if (R.edge === 'left') { return R.pos.x >= 0.99; }
		if (R.edge === 'right') { return R.pos.x <= 0.01; }
		if (R.edge === 'top') { return R.pos.y >= 0.99; }
		return R.pos.y <= 0.01;
	}

	function awayFromStart() {
		if (R.edge === 'left') { return R.pos.x < 0.97; }
		if (R.edge === 'right') { return R.pos.x > 0.03; }
		if (R.edge === 'top') { return R.pos.y < 0.97; }
		return R.pos.y > 0.03;
	}

	function tryLock() {
		if (!R.controlling || R.locked) { return; }
		R.wantedLock = true;
		try {
			var target = document.documentElement;
			if (!target.requestPointerLock) { R.wantedLock = false; R.lockRetry = true; return; }
			var p = target.requestPointerLock();
			if (p && p.catch) {
				p.catch(function () { R.wantedLock = false; R.lockRetry = true; paints(); });
			}
		}
		catch (e) { R.wantedLock = false; R.lockRetry = true; }
	}

	function take() {
		if (!R.on || !R.uuid || R.controlling) { return; }
		R.controlling = true;
		R.lastError = '';
		R.edgeArmed = false;
		R.edgeSince = 0;
		if (R.edgeTimer) { clearTimeout(R.edgeTimer); R.edgeTimer = null; }
		R.lockRetry = false;
		R.pos = startPosition(R.edge);
		R.returnArmed = false;
		R.lastClient = { x: null, y: null };
		R.lastScreen = { x: null, y: null };
		R.wantedLock = true;
		R.cursorWas = document.documentElement.style.cursor;
		document.documentElement.style.cursor = 'none';
		tryLock();
		var type = $('#remote_input_type');
		if (type.length) { type.val(''); }
		try {
			if (document.activeElement && document.activeElement.blur) { document.activeElement.blur(); }
		}
		catch (e) {}
		paints();
	}

	function release(reason) {
		if (!R.controlling) { return; }
		R.controlling = false;
		R.returnArmed = false;
		R.edgeArmed = false;
		R.edgeSince = 0;
		if (R.edgeTimer) { clearTimeout(R.edgeTimer); R.edgeTimer = null; }
		// The pointer is on the edge it just returned through; require it to
		// leave before the edge can take the screen again.
		R.reenter = false;
		R.mods = {};
		R.cooldownUntil = Date.now() + 250;
		sendNow({ t: 'release' });
		try {
			if (document.pointerLockElement) { document.exitPointerLock(); }
		}
		catch (e) {}
		R.locked = false;
		R.wantedLock = false;
		R.lockRetry = false;
		document.documentElement.style.cursor = R.cursorWas || '';
		paints();
	}

	function stop() {
		clearQueue();
		R.mods = {};
		R.on = false;
		if (R.controlling) { release('stopped'); }
		R.uuid = '';
		R.locked = false;
		R.wantedLock = false;
		paints();
	}

	// The hard way back. Escape already ends a hold the page can see, but a hold
	// whose state has gone wrong (or a lock the shell kept) must be releasable
	// even when the toggle says off. Ctrl+Super+F11 is checked before every other
	// key guard, lets go of the peer, the pointer lock and the switch, and leaves
	// the page with a normal cursor.
	function forceReleaseKey(e) {
		return !!(e && e.code === 'F11' && e.ctrlKey && e.metaKey);
	}

	function hardStop() {
		R.mods = {};
		if (R.uuid) { sendNow({ t: 'release' }); }
		R.controlling = false;
		R.returnArmed = false;
		R.edgeArmed = false;
		R.locked = false;
		R.wantedLock = false;
		R.lockRetry = false;
		R.on = false;
		try { if (document.pointerLockElement) { document.exitPointerLock(); } } catch (e) {}
		document.documentElement.style.cursor = '';
		$('#remote_input_enabled').prop('checked', false);
		if (typeof settingSetter === 'function') {
			settingSetter({ app: 'me', setting: 'remote_control_input', value: 'off' });
		}
		paints();
	}

	// Lost focus means lost keyups: let go of every held key and button on the
	// peer so a modifier cannot stay stuck on the other screen.
	function releaseHeld() {
		if (!R.controlling) { return; }
		R.mods = {};
		sendNow({ t: 'release' });
	}

	// ------------------------------------------------------------------ keys

	var KEY_NAMES = {
		Escape: 'Escape', Enter: 'Return', NumpadEnter: 'KP_Enter', Tab: 'Tab',
		Backspace: 'BackSpace', Delete: 'Delete', Insert: 'Insert',
		Home: 'Home', End: 'End', PageUp: 'Prior', PageDown: 'Next',
		ArrowUp: 'Up', ArrowDown: 'Down', ArrowLeft: 'Left', ArrowRight: 'Right',
		Space: 'space', CapsLock: 'Caps_Lock', ContextMenu: 'Menu',
		PrintScreen: 'Print', ScrollLock: 'Scroll_Lock', Pause: 'Pause',
		NumLock: 'Num_Lock',
		Minus: 'minus', Equal: 'equal', BracketLeft: 'bracketleft',
		BracketRight: 'bracketright', Backslash: 'backslash',
		Semicolon: 'semicolon', Quote: 'apostrophe', Backquote: 'grave',
		Comma: 'comma', Period: 'period', Slash: 'slash',
		IntlBackslash: 'backslash', IntlRo: 'Romaji', IntlYen: 'yen',
		NumpadAdd: 'KP_Add', NumpadSubtract: 'KP_Subtract',
		NumpadMultiply: 'KP_Multiply', NumpadDivide: 'KP_Divide',
		NumpadDecimal: 'KP_Decimal'
	};

	function keyName(e) {
		if (KEY_NAMES[e.code]) { return KEY_NAMES[e.code]; }
		if (/^Key[A-Z]$/.test(e.code)) { return e.code.slice(3).toLowerCase(); }
		if (/^Digit[0-9]$/.test(e.code)) { return e.code.slice(5); }
		if (/^Numpad[0-9]$/.test(e.code)) { return 'KP_' + e.code.slice(6); }
		if (/^F(?:[1-9]|1[0-2])$/.test(e.code)) { return e.code; }
		if (e.key && e.key.length === 1 && /[A-Za-z0-9]/.test(e.key)) {
			return e.key.toLowerCase();
		}
		return '';
	}

	function keySpec(e) {
		var name = keyName(e);
		if (!name) { return ''; }
		var mods = [];
		// A modifier already held on the peer must not be pressed and released
		// again around this key: that would let go of it (and break a drag or a
		// remote toggle that expects it to stay down).
		if (e.ctrlKey && !modHeld('ctrl')) { mods.push('ctrl'); }
		if (e.altKey && !modHeld('alt')) { mods.push('alt'); }
		if (e.shiftKey && !modHeld('shift')) { mods.push('shift'); }
		if (e.metaKey && !modHeld('meta')) { mods.push('super'); }
		return mods.concat([name]).join('+');
	}

	// The physical modifier a key event names, as the keysym the peer's backend
	// understands. The browser reports Shift/Control/Alt/Meta themselves with no
	// printable character, so the old code dropped them and every Shift+click or
	// Ctrl+click arrived as an unmodified click.
	var MODIFIER_KEYS = {
		ShiftLeft: 'Shift_L', ShiftRight: 'Shift_R',
		ControlLeft: 'Control_L', ControlRight: 'Control_R',
		AltLeft: 'Alt_L', AltRight: 'Alt_R',
		MetaLeft: 'Super_L', MetaRight: 'Super_R'
	};

	function modifierKey(code) {
		return MODIFIER_KEYS[code] || '';
	}

	function modHeld(kind) {
		if (kind === 'shift') { return !!(R.mods.Shift_L || R.mods.Shift_R); }
		if (kind === 'ctrl') { return !!(R.mods.Control_L || R.mods.Control_R); }
		if (kind === 'alt') { return !!(R.mods.Alt_L || R.mods.Alt_R); }
		if (kind === 'meta') { return !!(R.mods.Super_L || R.mods.Super_R); }
		return false;
	}

	function typeFromKey(e) {
		if (!e.key || e.key.length !== 1) { return ''; }
		if (e.ctrlKey || e.altKey || e.metaKey) { return ''; }
		return e.key;
	}

	function typed(text) {
		if (!text) { return; }
		pushEvent({ t: 'type', s: text });
	}

	var MAX_CLIPBOARD_IMAGE = 4 * 1024 * 1024;

	function bytesFromBase64(b64) {
		var bin = atob(b64 || '');
		var out = new Uint8Array(bin.length);
		for (var i = 0; i < bin.length; i++) { out[i] = bin.charCodeAt(i); }
		return out;
	}

	function base64FromBytes(bytes) {
		var text = '';
		for (var i = 0; i < bytes.length; i += 0x8000) {
			text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
		}
		return btoa(text);
	}

	function clipboardArrived(payload) {
		if (payload === undefined || payload === null) { return; }
		// An older peer still answers with the bare text string.
		if (typeof payload === 'string') { payload = { kind: 'text', text: payload }; }
		if (payload.kind === 'image' && payload.data) { clipboardImageArrived(payload); return; }
		if (payload.kind === 'error') {
			R.lastError = payload.error || jawnosT('That machine could not send its clipboard.');
			paints();
			return;
		}
		clipboardTextArrived(payload.text === undefined ? '' : payload.text);
	}

	function clipboardTextArrived(text) {
		text = (text === undefined || text === null) ? '' : String(text);
		var box = $('#remote_input_clipboard');
		if (box.length) { box.hide().val(''); }
		if (navigator.clipboard && navigator.clipboard.writeText) {
			navigator.clipboard.writeText(text).catch(function () { clipboardFallback(text); });
			return;
		}
		clipboardFallback(text);
	}

	function clipboardImageArrived(payload) {
		var mime = payload.mime || 'image/png';
		var box = $('#remote_input_clipboard');
		if (box.length) { box.hide().val(''); }
		try {
			var blob = new Blob([bytesFromBase64(payload.data)], { type: mime });
			if (navigator.clipboard && navigator.clipboard.write && typeof ClipboardItem === 'function') {
				var item = {};
				item[mime] = blob;
				navigator.clipboard.write([new ClipboardItem(item)]).then(function () {
					if (R.lastError) { R.lastError = ''; paints(); }
				}).catch(function () {
					R.lastError = jawnosT('The image came over, but this browser would not put it on the clipboard.');
					paints();
				});
				return;
			}
		}
		catch (e) {}
		R.lastError = jawnosT('The image came over, but this browser cannot put images on the clipboard.');
		paints();
	}

	function clipboardFallback(text) {
		var box = $('#remote_input_clipboard');
		if (!box.length) { return; }
		box.val(text).show().focus().select();
	}

	function clipboardGet() {
		if (!R.controlling || !R.uuid) { return; }
		pushEvent({ t: 'clipboard_get' });
	}

	function pasteEvent(held, text) {
		// With Ctrl already held on the peer, a bare v is the paste. A ctrl+v combo
		// would press and release Ctrl again and let go of the held modifier.
		if (!text) { pushEvent({ t: 'key', k: held ? 'v' : 'ctrl+v' }); return; }
		if (!held) { pushEvent({ t: 'paste', s: text }); return; }
		pushEvent({ t: 'clipboard_set', s: text });
		pushEvent({ t: 'key', k: 'v' });
	}

	function firstClipboardImage(items) {
		for (var i = 0; i < items.length; i++) {
			var types = items[i].types || [];
			for (var j = 0; j < types.length; j++) {
				if (types[j].indexOf('image/') === 0) { return items[i].getType(types[j]); }
			}
		}
		return null;
	}

	function clipboardPaste() {
		if (!R.controlling || !R.uuid) { return; }
		var held = modHeld('ctrl');
		function allText(items) {
			var reads = [];
			for (var i = 0; i < items.length; i++) {
				reads.push(items[i].getType('text/plain').then(function (b) { return b.text(); }).catch(function () { return ''; }));
			}
			return Promise.all(reads).then(function (texts) { return texts.join(''); });
		}
		if (navigator.clipboard && navigator.clipboard.read) {
			navigator.clipboard.read().then(function (items) {
				var image = firstClipboardImage(items);
				if (image) {
					return image.then(function (blob) {
						if (blob.size > MAX_CLIPBOARD_IMAGE) {
							R.lastError = jawnosT('That image is too large to send.');
							paints();
							return;
						}
						return blob.arrayBuffer().then(function (buf) {
							pushEvent({ t: 'clipboard_set', kind: 'image', mime: (blob.type || 'image/png'), data: base64FromBytes(new Uint8Array(buf)) });
							pushEvent({ t: 'key', k: held ? 'v' : 'ctrl+v' });
						});
					});
				}
				return allText(items).then(function (text) { pasteEvent(held, text); });
			}).catch(function () { pasteEvent(held, ''); });
			return;
		}
		if (navigator.clipboard && navigator.clipboard.readText) {
			navigator.clipboard.readText().then(function (text) { pasteEvent(held, text); }).catch(function () { pasteEvent(held, ''); });
			return;
		}
		pasteEvent(held, '');
	}

	// --------------------------------------------------------------- listeners

	function bind() {
		if (R.bound) { return; }
		R.bound = true;
		try {
			if (localStorage.getItem('remote_input_probe') === 'on') { $('#remote_input_probe').prop('checked', true); }
		} catch (error) { /* private mode */ }

		document.addEventListener('mousemove', function (e) {
			R.lastMouseAt = Date.now();
			R.mouseHasMovement = (typeof e.movementX === 'number' || typeof e.movementY === 'number');
			onMove(e);
		}, true);

		document.addEventListener('pointermove', function (e) {
			// the mouse is handled by mousemove when that event carries deltas;
			// pointermove does not always carry movementX/movementY, so it is the
			// fallback rather than a second copy of the same move
			if (e.pointerType === 'mouse' && R.mouseHasMovement && Date.now() - R.lastMouseAt < 50) { return; }
			onMove(e);
		}, true);

		function pointerButton(e, down) {
			if (!R.on || !R.controlling) { return; }
			if (isControlTarget(e)) { return; }
			// A click is a gesture, so it is the moment a free pointer can be
			// captured and the other screen becomes the active one.
			if (down && !R.locked) { tryLock(); }
			var b = e.button === 2 ? 'right' : (e.button === 1 ? 'middle' : 'left');
			e.preventDefault();
			e.stopPropagation();
			pushEvent({ t: 'button', b: b, d: down ? 1 : 0 });
		}

		document.addEventListener('pointerdown', function (e) {
			R.hasPointerEvents = true;
			pointerButton(e, true);
		}, true);

		document.addEventListener('pointerup', function (e) {
			R.hasPointerEvents = true;
			pointerButton(e, false);
		}, true);

		document.addEventListener('pointercancel', function (e) {
			pointerButton(e, false);
		}, true);

		// A WebView without Pointer Events delivers only the mouse pair; when the
		// pointer events arrived, those are the same click and must not be sent
		// twice (a right-click became a double press and its menu never opened).
		document.addEventListener('mousedown', function (e) {
			if (R.hasPointerEvents) { return; }
			pointerButton(e, true);
		}, true);

		document.addEventListener('mouseup', function (e) {
			if (R.hasPointerEvents) { return; }
			pointerButton(e, false);
		}, true);

		document.addEventListener('contextmenu', function (e) {
			if (!R.on || !R.controlling) { return; }
			e.preventDefault();
			e.stopPropagation();
		}, true);

		document.addEventListener('wheel', function (e) {
			if (!R.on || !R.controlling) { return; }
			if (isControlTarget(e)) { return; }
			e.preventDefault();
			e.stopPropagation();
			var dy = e.deltaY ? (e.deltaY > 0 ? 1 : -1) : 0;
			var dx = e.deltaX ? (e.deltaX > 0 ? 1 : -1) : 0;
			if (dy || dx) { pushEvent({ t: 'wheel', dy: dy, dx: dx }); }
		}, { capture: true, passive: false });

		document.addEventListener('keydown', function (e) {
			// The way back is checked before every other guard: a hold whose state
			// has gone wrong must still let go.
			if (forceReleaseKey(e)) {
				e.preventDefault();
				e.stopPropagation();
				hardStop();
				return;
			}
			if (!R.on || !R.controlling) { return; }
			if (e.target && (e.target.id === 'remote_input_type' || e.target.id === 'remote_input_clipboard')) { return; }
			if (!R.locked) { tryLock(); }
			if (e.key === 'Escape') {
				e.preventDefault();
				e.stopPropagation();
				release('Escape');
				return;
			}
			var modKey = modifierKey(e.code);
			if (modKey) {
				// Hold it on the peer for as long as it is held here, so Shift+click,
				// Ctrl+click and a keyboard drag arrive modified.
				e.preventDefault();
				e.stopPropagation();
				if (!R.mods[modKey] && !e.repeat) {
					R.mods[modKey] = true;
					pushEvent({ t: 'key', k: modKey, d: 1 });
				}
				return;
			}
			var clip = e.ctrlKey || e.metaKey;
			var pasteKey = clip && (e.code === 'KeyV' || e.key === 'v' || e.key === 'V');
			if (pasteKey) {
				e.preventDefault();
				e.stopPropagation();
				clipboardPaste();
				return;
			}
			e.preventDefault();
			e.stopPropagation();
			var typedChar = typeFromKey(e);
			if (typedChar) { typed(typedChar); return; }
			var spec = keySpec(e);
			if (spec) {
				pushEvent({ t: 'key', k: spec });
				if (clip && (e.code === 'KeyC' || e.key === 'c' || e.key === 'C')) {
					// let the far app copy, then bring its selection home
					setTimeout(clipboardGet, 250);
				}
			}
		}, true);

		document.addEventListener('keyup', function (e) {
			if (!R.on || !R.controlling) { return; }
			if (e.target && (e.target.id === 'remote_input_type' || e.target.id === 'remote_input_clipboard')) { return; }
			var modKey = modifierKey(e.code);
			if (!modKey || !R.mods[modKey]) { return; }
			e.preventDefault();
			e.stopPropagation();
			delete R.mods[modKey];
			pushEvent({ t: 'key', k: modKey, d: 0 });
		}, true);

		// A lost keyup (focus went elsewhere) would leave a modifier down on the
		// other machine; let go of everything held when this page loses focus.
		window.addEventListener('blur', releaseHeld);
		document.addEventListener('visibilitychange', function () {
			if (document.hidden) { releaseHeld(); }
		});

		document.addEventListener('pointerlockchange', function () {
			R.locked = !!document.pointerLockElement;
			if (!R.locked && R.controlling && R.wantedLock) {
				// A lock the browser drops (a tab switch, a shell window change)
				// ends the lock, not the hold: the pointer is visible again and the
				// next click or key captures it. Escape still ends the hold itself.
				R.wantedLock = false;
				R.lockRetry = true;
				document.documentElement.style.cursor = R.cursorWas || '';
				paints();
				return;
			}
			if (R.locked) {
				R.lockRetry = false;
				R.wantedLock = true;
				document.documentElement.style.cursor = 'none';
			}
			paints();
		});

		document.addEventListener('pointerlockerror', function () {
			R.wantedLock = false;
			R.lockRetry = true;
			// leave the pointer visible so the next click can be aimed
			document.documentElement.style.cursor = R.cursorWas || '';
			paints();
		});

		$(document).on('change', '#remote_input_enabled', function () {
			R.on = $(this).is(':checked');
			R.lastError = '';
			clearQueue();
			R.uuid = selectedUuid();
			settingSetter({ app: 'me', setting: 'remote_control_input', value: R.on ? 'on' : 'off' });
			if (!R.on) { release('off'); }
			paints();
		});

		$(document).on('change', '#remote_input_probe', function () {
			R.probe = $(this).is(':checked');
			R.probeSeq = 0;
			R.probeE2E = [];
			R.probeApply = [];
			R.probeCount = 0;
			R.probeLast = null;
			try { localStorage.setItem('remote_input_probe', R.probe ? 'on' : 'off'); } catch (error) { /* private mode */ }
			paints();
		});

		$(document).on('change', '#remote_input_edge', function () {
			R.edge = currentEdge();
			panel().attr('data-edge', R.edge);
			settingSetter({
				app: 'me', setting: 'remote_control_edge',
				subsetting: R.uuid, value: R.edge
			});
			R.returnArmed = false;
			paints();
		});

		$(document).on('click', '#remote_input_take', function (e) {
			e.preventDefault();
			R.edge = currentEdge();
			take();
		});

		$(document).on('click', '#remote_input_return', function (e) {
			e.preventDefault();
			release('button');
		});

		$(document).on('change', '#remote_control_machine_select', function () {
			// the panel re-renders for the new peer; never leave the old peer held
			if (R.controlling) { release('machine changed'); }
			R.useSocket = false;
			R.caps = null;
			R.screen = null;
			R.mods = {};
			R.uuid = $(this).val() || '';
			R.lastError = '';
			paints();
		});

		$(document).on('keydown', '#remote_input_type', function (e) {
			if (!R.controlling) { return; }
			if (e.key === 'Enter') {
				e.preventDefault();
				pushEvent({ t: 'key', k: 'Return' });
				$(this).val('');
			}
			else if (e.key === 'Escape') {
				e.preventDefault();
				release('Escape');
			}
			else if (e.key === 'Tab') {
				e.preventDefault();
				pushEvent({ t: 'key', k: 'Tab' });
			}
			else if (e.key === 'Backspace' && !$(this).val()) {
				e.preventDefault();
				pushEvent({ t: 'key', k: 'BackSpace' });
			}
			else if (e.key === 'ArrowUp' || e.key === 'ArrowDown' || e.key === 'ArrowLeft' || e.key === 'ArrowRight') {
				e.preventDefault();
				var name = { ArrowUp: 'Up', ArrowDown: 'Down', ArrowLeft: 'Left', ArrowRight: 'Right' }[e.key];
				pushEvent({ t: 'key', k: name });
			}
		});

		$(document).on('input', '#remote_input_type', function (e) {
			if (!R.controlling || e.originalEvent && e.originalEvent.isComposing) { return; }
			var text = $(this).val();
			$(this).val('');
			if (text) { typed(text); }
		});
	}

	// ---------------------------------------------------------------- entry

	window.jawnosRemoteInputResult = function (data) {
		if (!data) { return; }
		if (data.remote_uuid && R.uuid && data.remote_uuid !== R.uuid) { return; }
		if (data.socket === 1) { R.useSocket = true; }
		else if (data.socket === 0) { R.useSocket = false; }
		if (data.clipboard !== undefined && data.clipboard !== null) { clipboardArrived(data.clipboard); }
		if (data.probe) { probeNote(data.probe); }
		if (data.ok === 0 || data.ok === false) {
			R.lastError = data.error || jawnosT('That machine refused the input.');
			paints();
			return;
		}
		R.backend = data.backend || R.backend;
		R.screen = data.screen || R.screen;
		R.caps = data.caps || R.caps;
		R.lastError = '';
		if (R.backend === 'none') {
			R.lastError = jawnosT('That machine has no input backend installed.');
		}
		else { capsWarning(); }
		paints();
	};

	window.jawnosRemoteInputInit = function () {
		bind();
		var p = panel();
		if (!p.length) { stop(); return; }
		var uuid = selectedUuid();
		if (R.controlling && uuid && R.uuid && uuid !== R.uuid) { release('machine changed'); }
		if (uuid !== R.uuid) { R.useSocket = false; }
		R.uuid = uuid;
		R.edge = currentEdge();
		R.on = $('#remote_input_enabled').is(':checked');
		R.probe = $('#remote_input_probe').is(':checked');
		R.lastError = '';
		$('#remote_input_edge').val(R.edge);
		$('#remote_input_take').prop('disabled', !R.on || !R.uuid);
		paints();
	};

	window.jawnosRemoteInputStop = function () { stop(); };
	window.jawnosRemoteInputRelease = function () { release('external'); };
	window.jawnosRemoteInputForceRelease = function () { hardStop(); };

	$(document).ready(function () {
		bind();
		if (panel().length) { window.jawnosRemoteInputInit(); }
	});
})();

/* The compass in the map's top right corner.
   A map is north-up, so the useful reading is the direction the phone points,
   not the map's own bearing. The red arrow turns to that heading and the line
   under it names it. The browser's absolute deviceorientation is the fast path;
   when the WebView reports no absolute heading, the same rotation vector the
   sensor bridge serves is read through /manager/travel/heading. A relative
   browser heading (alpha with no true north) wears a tilde, and a tap asks the
   bridge for a true reading.

   The heading rule mirrors jawnCameraHeading (camera.js) and
   subs::sensor_rotation_heading (Domain/Sensors.pm): a webkitCompassHeading is
   true north and wins; otherwise alpha runs counter-clockwise, so the clockwise
   heading is 360 - alpha. */
var travelCompass = {
	started: false,
	tick: null,
	reading: null,
	lastAt: 0,
	absoluteAt: 0,
	pending: false,
	failedAt: 0,
	permission: '',
	drawnAt: 0,
	drawTimer: null,
	drawReason: ''
};

function travelCompassT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function travelCompassHeading(alpha, compass, absolute) {
	var heading = null;
	var source = null;
	if (typeof compass == 'number' && isFinite(compass)) {
		heading = compass;
		source = 'absolute';
	}
	else if (typeof alpha == 'number' && isFinite(alpha)) {
		heading = 360 - alpha;
		source = absolute ? 'absolute' : 'relative';
	}
	if (heading === null) { return { heading: null, source: null }; }
	heading = heading % 360;
	if (heading < 0) { heading += 360; }
	return { heading: Math.round(heading * 10) / 10, source: source };
}

// True north is the one reading a relative event cannot give. Chrome fires
// both events on a phone, so a trailing relative one must not overwrite the
// provenance an absolute reading just established, nor the bridge's own.
function travelCompassNote(e) {
	if (!e) { return; }
	var absolute_event = (e.type === 'deviceorientationabsolute') || (e.absolute === true);
	var compass = (typeof e.webkitCompassHeading == 'number') ? e.webkitCompassHeading : null;
	var rule = travelCompassHeading(e.alpha, compass, absolute_event);
	if (rule.heading === null) { return; }
	var now = Date.now();
	if (rule.source !== 'absolute' && travelCompass.reading
		&& (travelCompass.reading.heading_source === 'absolute'
			|| travelCompass.reading.heading_source === 'bridge')
		&& now - travelCompass.absoluteAt < 3000) { return; }
	travelCompass.reading = { heading: rule.heading, heading_source: rule.source, at: now };
	travelCompass.lastAt = now;
	if (rule.source === 'absolute') { travelCompass.absoluteAt = now; travelCompass.failedAt = 0; }
	travelCompassRender();
}

function travelCompassListen() {
	if (travelCompass.started || !window.DeviceOrientationEvent) { return; }
	window.addEventListener('deviceorientationabsolute', travelCompassNote, true);
	window.addEventListener('deviceorientation', travelCompassNote, true);
	travelCompass.started = true;
}

function travelCompassUnlisten() {
	window.removeEventListener('deviceorientationabsolute', travelCompassNote, true);
	window.removeEventListener('deviceorientation', travelCompassNote, true);
	travelCompass.started = false;
}

// One reading from the phone's rotation vector. The bridge answers a true
// heading even when the WebView sends no orientation at all, and a tap forces
// this path so a relative reading can be replaced by one that knows north.
function travelCompassBridgeRead(force) {
	if (travelCompass.pending) { return; }
	var now = Date.now();
	if (!force && travelCompass.failedAt && now - travelCompass.failedAt < 5000) { return; }
	travelCompass.pending = true;
	$.ajax({
		url: '/manager/travel/heading',
		type: 'GET',
		dataType: 'json',
		timeout: 5000,
		success: function(r) {
			travelCompass.pending = false;
			var heading = (r && r.ok && typeof r.heading == 'number' && isFinite(r.heading))
				? r.heading : null;
			if (heading === null) {
				travelCompass.failedAt = Date.now();
				if (!travelCompass.reading) { travelCompassRender('missing'); }
				return;
			}
			heading = ((heading % 360) + 360) % 360;
			travelCompass.reading = { heading: heading, heading_source: 'bridge', at: Date.now() };
			travelCompass.lastAt = travelCompass.reading.at;
			travelCompass.absoluteAt = travelCompass.lastAt;
			travelCompass.failedAt = 0;
			travelCompassRender();
		},
		error: function() {
			travelCompass.pending = false;
			travelCompass.failedAt = Date.now();
			if (!travelCompass.reading) { travelCompassRender('missing'); }
		}
	});
}

function travelCompassTick() {
	if (!travelCompassCards().length) { travelCompassStop(); return; }
	// A page in the background has nobody looking at the rose; keep the
	// bookkeeping so a closed window still stops, but do not poll the phone.
	if (document.hidden) { return; }
	var now = Date.now();
	var reading = travelCompass.reading;
	var stale = !reading || (now - travelCompass.lastAt) > 1200;
	// A bridge reading is true north but needs refreshing; the browser's own
	// absolute events replace it the moment one arrives.
	var bridge = reading && reading.heading_source === 'bridge' && (now - travelCompass.lastAt) > 120;
	if (stale || bridge) { travelCompassBridgeRead(); }
	travelCompassRender();
}

function travelCompassStart() {
	if (!travelCompass.tick) {
		// A compass needs a fresh reading faster than the eye notices. The
		// bridge answers in tens of milliseconds, so the tick asks it about six
		// times a second while Travel is open and stops with the window.
		travelCompass.tick = setInterval(travelCompassTick, 150);
	}
	if (!travelCompass.started) {
		// iOS gates the sensor behind a press; the rose says so and the tap asks.
		if (window.DeviceOrientationEvent && typeof DeviceOrientationEvent.requestPermission == 'function'
			&& travelCompass.permission !== 'granted') {
			travelCompassRender('permission');
		}
		else {
			travelCompassListen();
		}
	}
	travelCompassRender();
}

function travelCompassStop() {
	travelCompassUnlisten();
	if (travelCompass.tick) { clearInterval(travelCompass.tick); travelCompass.tick = null; }
	if (travelCompass.drawTimer) { clearTimeout(travelCompass.drawTimer); travelCompass.drawTimer = null; }
	travelCompass.reading = null;
	travelCompass.lastAt = 0;
	travelCompass.absoluteAt = 0;
	travelCompass.pending = false;
	travelCompass.failedAt = 0;
	travelCompass.drawReason = '';
}

// A tap is the one moment iOS lets the page ask for the sensor, and on a phone
// that never sends one it is the quickest way to a true reading from the bridge.
function travelCompassAsk() {
	if (window.DeviceOrientationEvent && typeof DeviceOrientationEvent.requestPermission == 'function'
		&& travelCompass.permission !== 'granted') {
		try {
			DeviceOrientationEvent.requestPermission().then(function(state) {
				travelCompass.permission = state || '';
				if (state === 'granted') {
					travelCompassListen();
					travelCompassBridgeRead(true);
				}
				else { travelCompassRender('missing'); }
			}).catch(function() { travelCompassRender('missing'); });
			return;
		} catch (e) {}
	}
	travelCompassListen();
	travelCompassBridgeRead(true);
}

function travelCompassCards() {
	var cards = $();
	$('.wind[app="travel"]').each(function() {
		var card = travelPick($(this), '#travel_compass');
		if (card.length) { cards = cards.add(card); }
	});
	return cards;
}

function travelCompassCardinal(deg) {
	var points = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
	return points[Math.round(deg / 45) % 8];
}

// Orientation events arrive faster than a screen can show; draw at ten a second
// and keep the last value for the trailing frame.
function travelCompassRender(reason) {
	if (reason) { travelCompass.drawReason = reason; }
	var now = Date.now();
	if (now - travelCompass.drawnAt < 100) {
		if (travelCompass.drawTimer) { return; }
		travelCompass.drawTimer = setTimeout(function() {
			travelCompass.drawTimer = null;
			travelCompassDraw();
		}, 100 - (now - travelCompass.drawnAt));
		return;
	}
	travelCompassDraw();
}

function travelCompassDraw() {
	travelCompass.drawnAt = Date.now();
	var reason = travelCompass.drawReason;
	travelCompass.drawReason = '';
	var reading = travelCompass.reading;
	var ready = reading && typeof reading.heading == 'number' && isFinite(reading.heading);
	var state = ready
		? (reading.heading_source === 'relative' ? 'relative' : 'ok')
		: (reason || 'waiting');
	var heading = 0;
	var text;
	if (!ready) {
		text = (state === 'permission') ? travelCompassT('Tap for compass')
			: (state === 'missing' ? travelCompassT('No compass') : '—');
	}
	else {
		heading = ((reading.heading % 360) + 360) % 360;
		text = (reading.heading_source === 'relative' ? '~' : '')
			+ Math.round(heading) + '° ' + travelCompassCardinal(heading);
	}
	travelCompassCards().each(function() {
		var card = $(this);
		card.attr('data-state', state);
		card.attr('aria-label', travelCompassT('Compass') + ': ' + text);
		card.attr('title', text);
		card.find('.travel_compass_needle').css('transform', 'rotate(' + heading + 'deg)');
		card.find('.travel_compass_text').text(text);
	});
}

$(document).on('click', '#travel_compass', function(e) {
	e.preventDefault();
	travelCompassAsk();
});

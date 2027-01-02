// Every ancestor the keys' scrollIntoView could move to reach this field:
// anything that overflows vertically, plus the page itself. A node that
// cannot actually scroll (overflow visible) simply never changes position,
// so remembering it costs nothing.
function softKbScrollNodes(el) {
	var out = [];
	var node = el && el.parentElement;
	while (node && node != document.body) {
		if ((node.scrollHeight || 0) > (node.clientHeight || 0) + 4 && out.indexOf(node) < 0) { out.push(node); }
		node = node.parentElement;
	}
	var se = document.scrollingElement;
	if (se && out.indexOf(se) < 0 && (se.scrollHeight || 0) > (se.clientHeight || 0) + 4) { out.push(se); }
	return out;
}

// Remember where the field's scrollers are before the keys move them. The
// first field of a keyboard session sets `before`; a later field in the same
// session (the keys stayed up) joins its scrollers with the position they
// already have, so the session still returns to where the person was when
// they first tapped in, not to wherever the previous field left them.
function softKbScrollCapture(el) {
	if (!jawnSoftScrollSave) { jawnSoftScrollSave = []; }
	softKbScrollNodes(el).forEach(function (node) {
		for (var i = 0; i < jawnSoftScrollSave.length; i++) {
			if (jawnSoftScrollSave[i].node === node) { return; }
		}
		jawnSoftScrollSave.push({ node: node, before: node.scrollTop || 0, after: null });
	});
}

// Put each remembered scroller back where it was when the keys went up -
// unless the person scrolled it themselves meanwhile, which shows as its
// position no longer being the `after` the keys' own scroll left. A node's
// `after` is recorded right after that scroll; a node the keys never moved
// has after == before and restores to the same place.
function softKbScrollRestore() {
	var saved = jawnSoftScrollSave;
	jawnSoftScrollSave = null;
	if (!saved) { return; }
	saved.forEach(function (row) {
		var node = row.node;
		if (!node || (document.contains && !document.contains(node))) { return; }
		var now = node.scrollTop || 0;
		var after = (row.after === null || row.after === undefined) ? row.before : row.after;
		if (Math.abs(now - after) <= 2) { node.scrollTop = row.before; }
	});
}

function softKbScrollField(el) {
	if (!el) { return; }
	if (el.id == 'message' && $(el).closest('.chat_shell').length) { return; }
	softKbScrollCapture(el);
	setTimeout(function () {
		var dock = $('#jawn_soft_keyboard');
		if (!dock.is(':visible')) { return; }
		var h = dock.outerHeight() || 0;
		el.style.scrollMarginBottom = (h + 18) + 'px';
		el.style.scrollMarginTop = '18px';
		try { el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'auto' }); }
		catch (err) { el.scrollIntoView(); }
		// where the keys left each scroller: the mark the person's own
		// scrolling is measured against when they go away
		if (jawnSoftScrollSave) {
			jawnSoftScrollSave.forEach(function (row) {
				if (row.node && (!document.contains || document.contains(row.node))) { row.after = row.node.scrollTop || 0; }
			});
		}
	}, 30);
}

function softKbTitleUpdate() {
	var dock = $('#jawn_soft_keyboard');
	var mode = jawnSoftMode;
	// The layout's own name is not printed: the bar is for actions (the page
	// chips, the layout chooser, dictation, the vault), and the chosen layout
	// is already highlighted in the chooser. Only a page or a dictation state
	// needs a word here.
	var title = mode == 'calc' ? softKbLabel('Calculator')
		: (mode == 'symbols' ? softKbLabel('Special characters') : '');
	dock.find('.soft_kb_title').text(title);
}

// The special characters panel is two pages, laid out the way the phone
// keyboards this dock follows do it (Samsung, Gboard, iOS): digits across the
// top, then punctuation, then the 1/2 row with the backspace at its right. The
// four rows are the stock set; the house's maths, arrows, marks and fractions
// are the marks each key offers on a hold (06_variants.js), the way a phone
// keeps them. The panel's 1/2 key flips the pages, and #+= always lands on page
// one, the page a thumb knows by heart, rather than wherever the last visit
// left off.
var jawnSoftSymPage = 1;

function softKbSymPageShow(page) {
	jawnSoftSymPage = (String(page) == '2') ? 2 : 1;
	var dock = $('#jawn_soft_keyboard');
	dock.find('.soft_kb_symbols').each(function () {
		$(this).prop('hidden', String($(this).attr('data-kb_sym_page')) != String(jawnSoftSymPage));
	});
	// the key prints the page it is on, the way Samsung's does, and its label
	// names where the next press goes
	dock.find('.soft_kb_sym_page_key')
		.text(jawnSoftSymPage == 2 ? '2/2' : '1/2')
		.attr('aria-label', softKbLabel(jawnSoftSymPage == 2 ? 'First special characters' : 'More special characters'));
}

function softKbSymPageToggle() {
	softKbMagnifyHide();
	softKbSymPageShow(jawnSoftSymPage == 2 ? 1 : 2);
	softKbReserve();
}

function softKbModeSet(mode) {
	softKbMagnifyHide();
	softKbHoldCancel();
	if (jawnSoftNumeric && mode == 'letters') { mode = 'calc'; }
	if (mode == 'symbols' && jawnSoftMode != 'symbols') { jawnSoftSymPage = 1; }
	jawnSoftMode = mode;
	var dock = $('#jawn_soft_keyboard');
	dock.toggleClass('soft_kb_calc', mode == 'calc');
	dock.find('.soft_kb_mode').removeClass('active').filter('[data-kb_mode="' + mode + '"]').addClass('active');
	dock.find('.soft_kb_panel').prop('hidden', true).filter('[data-kb_panel="' + mode + '"]').prop('hidden', false);
	dock.find('.soft_kb_mode[data-kb_mode="letters"]').prop('hidden', jawnSoftNumeric);
	if (mode == 'symbols') { softKbSymPageShow(jawnSoftSymPage); }
	if (mode == 'letters') { softKbLayoutRender(); }
	if (!jawnSoftListening) { softKbTitleUpdate(); }
	if (mode == 'calc') { softKbCalcRender(); softKbHistoryRender(); }
	softKbConvertUpdate();
	softKbReserve();
	if (jawnSoftField) { softKbScrollField(jawnSoftField); }
}

function softKbShiftSet(on) {
	jawnSoftShift = !!on;
	softKbLayoutRender();
}

// ---- dictation -------------------------------------------------------------
// The microphone beside the hide key records a phrase and hands the audio to
// the house's own transcription: whisper.cpp on this machine, or the cloud
// model chosen for the transcription role. A phrase ends by itself when the
// room falls quiet, and the next recording starts at once so talking continues
// while the last phrase is transcribed. The Guide's model then restores
// punctuation without changing a word. Nothing goes to a browser or phone
// speech service.
var JAWN_DICTATE_SILENCE = 850;
var JAWN_DICTATE_MAX = 20000;
// ---- reading the room -------------------------------------------------------
// A laptop fan or a steady hiss sits above any fixed number that reads as
// silence, so a fixed threshold never hears the pause and a phrase runs to its
// cap. Instead the room is read from the microphone itself: a fan or a hiss is
// steady, a voice is not, so a short window that wobbles is speech and the
// room already known is kept. The floor that window yields is what a phrase is
// measured against - the pause sits a margin above it, and speech has to clear
// a wider margin to start, so the room's own jitter does not read as a word.
// The keyboard's dictation and the Guide's spoken conversation share this one
// reader, so both hear the same room the same way.
var JAWN_ROOM_FALLBACK = 0.02; // until a room has been read
var JAWN_ROOM_MARGIN = 0.015;  // the pause sits at least this far above the room
var JAWN_ROOM_SCALE = 0.5;     // ... and half the room's own level, so a loud room scales
var JAWN_ROOM_ONSET_SCALE = 1.5; // speech clears a wider margin than the pause
var JAWN_ROOM_ONSET_FRAMES = 3;  // loud ticks before a phrase is taken to have begun
var JAWN_ROOM_READ_FRAMES = 5;   // the room is read over half a second at a phrase's start
var JAWN_ROOM_CV = 0.4;          // a window spread above this is speech, not the room
var JAWN_ROOM_PEAK_RATIO = 3.5;  // a pause is this far under the phrase's own peak
var JAWN_ROOM_LEARN_RATIO = 2.5; // a window this much louder than the room is speech
var jawnRoom = { floor: 0 };

var jawnDictate = {
	stream: null,
	audio: null,
	analyser: null,
	data: null,
	recorder: null,
	meter: null,
	maxTimer: null,
	target: null,
	lang: 'auto',
	segments: [],
	sending: false,
	session: 0,
	oem_tried: false,
	recorder_tried: false,
	native_tried: false
};

var jawnDictateFieldButton = null;

// ---- the phone's own recogniser -------------------------------------------
// When the keyboard's transcription role resolves to android:oem, the app's
// WebView is given window.JawnSpeech: start(language), stop(), available(),
// and it posts back window.jawnSpeechState(state, detail) and
// window.jawnSpeechResult(text, isFinal). android:tinyasr is the app's bundled
// tinyasr engine beside it: window.JawnTinyAsr speaks the same protocol and
// recognises the speech on the phone itself (offline, no network). Both return
// text only - there is no audio clip for Plat, no punctuation pass and no clip kept
// - so they are the last resort: the manager's record-and-POST recorder is
// preferred, and the APK's AudioRecord bridge (window.JawnRecorder, installed
// below) is the fallback that still carries audio. The recogniser answers only
// when neither can start. One dispatcher serves the dock and the Guide because
// they share a page: installing the two window callbacks once means a later
// surface cannot overwrite the one already listening.
var jawnSpeechOem = { owner: null, lang: 'en-US', restart: false, bridge: 'oem', t0: 0, readyMs: 0, firstMs: 0 };

function jawnSpeechOemNow() {
	return (window.performance && typeof performance.now === 'function') ? performance.now() : Date.now();
}

// The average wait this device's recogniser takes, kept with this WebView so a
// device learns its own: ready() is the call-to-engine-ready time, first() is
// call-to-first-words (which includes the person's own speech onset, so it is
// the diagnostic, not the schedule). A conversation opens the mic `ready` early,
// so the engine is warm by the time the house voice stops.
function jawnSpeechOemAverage(key, ms) {
	var prior = 0;
	try { prior = parseFloat(localStorage.getItem(key)) || 0; } catch (err) {}
	if (ms == null) { return (prior > 0 && prior < 5000) ? prior : 0; }
	if (!(ms > 0) || ms > 5000) { return prior; }
	var avg = prior > 0 ? (prior * 0.7 + ms * 0.3) : ms;
	try { localStorage.setItem(key, String(Math.round(avg))); } catch (err) {}
	return avg;
}

function jawnSpeechOemWarmup() {
	var v = jawnSpeechOemAverage('jawn_oem_ready_ms', null);
	return v > 0 ? v : 250;
}

function jawnSpeechOemBridge(service) {
	// android:oem is the phone's own SpeechRecognizer; android:tinyasr is the
	// app's bundled tinyasr engine, offline in the app.
	if (service == 'android:tinyasr') { return 'tinyasr'; }
	if (service == 'android:oem') { return 'oem'; }
	return '';
}

function jawnSpeechOemApi(bridge) {
	if (bridge == 'tinyasr') { return window.JawnTinyAsr; }
	return window.JawnSpeech;
}

function jawnSpeechOemReady(service) {
	// Only a role that names one of the app's recognisers, and only when the
	// app says the phone has it. Anything else keeps the ordinary recorder.
	var bridge = jawnSpeechOemBridge(service);
	if (!bridge) { return false; }
	try {
		var api = jawnSpeechOemApi(bridge);
		var ready = !!(api
			&& typeof api.available === 'function'
			&& api.available());
		if (ready) { jawnSpeechOem.bridge = bridge; }
		return ready;
	}
	catch (err) { return false; }
}

function jawnSpeechOemInstall() {
	if (window.jawnSpeechState && window.jawnSpeechResult) { return; }
	window.jawnSpeechState = function (state, detail) {
		var o = jawnSpeechOem.owner;
		if (!o) { return; }
		if (state == 'listening') {
			// the app posts one 'listening' as the call leaves and the engine's
			// own ready callback after it; only the later one is the warm-up
			if (jawnSpeechOem.t0 && !jawnSpeechOem.readyMs) {
				var warm = jawnSpeechOemNow() - jawnSpeechOem.t0;
				if (warm > 30) {
					jawnSpeechOem.readyMs = warm;
					var warm_avg = jawnSpeechOemAverage('jawn_oem_ready_ms', warm);
					if (window.console && console.log) {
						console.log('[oem] ready in ' + Math.round(warm) + 'ms (avg ' + Math.round(warm_avg) + 'ms)');
					}
				}
			}
			if (o.onListening) { o.onListening(); }
			return;
		}
		if (state == 'stopped') {
			// the app stops after each phrase; a microphone that is still on
			// asks it for the next one, so a person can keep talking
			if (jawnSpeechOem.owner && jawnSpeechOem.restart) {
				jawnSpeechOem.t0 = jawnSpeechOemNow();
				jawnSpeechOem.readyMs = 0;
				jawnSpeechOem.firstMs = 0;
				try { window.JawnSpeech.start(jawnSpeechOem.lang); return; } catch (err) {}
			}
			if (o.onStopped) { o.onStopped(); }
			return;
		}
		if (state == 'error') {
			// the phone could not hear (permission, network, no speech, busy...):
			// hand this press to the recorder instead of leaving it dead
			jawnSpeechOem.owner = null;
			jawnSpeechOem.restart = false;
			if (o.onError) { o.onError(detail || 'unavailable'); }
		}
	};
	window.jawnSpeechResult = function (text, isFinal) {
		var o = jawnSpeechOem.owner;
		if (!o) { return; }
		var words = String(text == null ? '' : text);
		if (jawnSpeechOem.t0 && !jawnSpeechOem.firstMs) {
			jawnSpeechOem.firstMs = jawnSpeechOemNow() - jawnSpeechOem.t0;
			var first_avg = jawnSpeechOemAverage('jawn_oem_first_ms', jawnSpeechOem.firstMs);
			if (window.console && console.log) {
				console.log('[oem] first words in ' + Math.round(jawnSpeechOem.firstMs)
					+ 'ms (avg ' + Math.round(first_avg) + 'ms)');
			}
		}
		// An interim guess fills the surface while the person is still talking;
		// the final one replaces it and is the only text that is committed.
		if (isFinal) {
			if (o.onFinal) { o.onFinal(words); }
		}
		else if (o.onPartial) {
			o.onPartial(words);
		}
	};
}

function jawnSpeechOemListening() { return !!jawnSpeechOem.owner; }

function jawnSpeechOemStart(owner) {
	owner = owner || {};
	// one microphone at a time: a second surface replaces the first
	if (jawnSpeechOem.owner && jawnSpeechOem.owner !== owner) { jawnSpeechOemStop(); }
	jawnSpeechOemInstall();
	jawnSpeechOem.owner = owner;
	jawnSpeechOem.lang = owner.lang || 'en-US';
	jawnSpeechOem.restart = !!owner.restart;
	jawnSpeechOem.t0 = jawnSpeechOemNow();
	jawnSpeechOem.readyMs = 0;
	jawnSpeechOem.firstMs = 0;
	var api = jawnSpeechOemApi(jawnSpeechOem.bridge) || window.JawnSpeech;
	try { api.start(jawnSpeechOem.lang); }
	catch (err) {
		// a bridge that throws leaves the caller to use the recorder
		jawnSpeechOem.owner = null;
		jawnSpeechOem.restart = false;
		return false;
	}
	return true;
}

function jawnSpeechOemStop(owner) {
	if (owner && jawnSpeechOem.owner !== owner) { return; }
	var o = jawnSpeechOem.owner;
	var api = jawnSpeechOemApi(jawnSpeechOem.bridge);
	jawnSpeechOem.owner = null;
	jawnSpeechOem.restart = false;
	try { if (api && typeof api.stop === 'function') { api.stop(); } } catch (err) {}
	if (o && o.onStopped) { o.onStopped(); }
}

// The service the dock's role resolved to on the server. The input method
// renders the same attribute and carries the same bridge, so the recogniser can
// answer there too; a build without it leaves jawnSpeechOemReady false and the
// recorder below still answers the press.
function softKbTranscriptionService() {
	var el = document.getElementById('jawn_soft_keyboard');
	return (el && el.getAttribute('data-transcribe-service')) || '';
}

function softKbDictateHint(text, quiet) {
	$('#jawn_soft_keyboard .soft_kb_title').text(text || '');
	// a rich editor's microphone is not in the dock, so the state it shows has to
	// travel to the button that started it
	$('.text_editor_container .text_editor_dictate').each(function () {
		var box = $(this).closest('.text_editor_container').find('.text_editor')[0];
		if (box && jawnDictate.target === box) { $(this).attr('title', text || ''); }
	});
	if (!jawnDictate.target && jawnDictateFieldButton && jawnDictateFieldButton.length) {
		jawnDictateFieldButton.attr('title', text || '');
	}
	// with the dock closed there is no title to read, so a failure has to be said
	// out loud; the progress words are not failures
	var progress = (text == softKbLabel('Listening…') || text == softKbLabel('Transcribing…') || !text);
	if (!quiet && !progress && !softKbVisible() && typeof jawnosAlert === 'function') { jawnosAlert(text); }
}

function softKbDictateErrorText(code) {
	if (code == 'no-audio') { return softKbLabel('I did not catch any audio'); }
	if (code == 'unreadable') { return softKbLabel('I could not make out any words'); }
	if (code == 'no-model') { return softKbLabel('No transcription is set up on this machine'); }
	if (code == 'words') { return softKbLabel('I could not punctuate that'); }
	return softKbLabel('I could not transcribe that');
}

function softKbMicState() {
	var on = !!jawnSoftListening;
	$('#soft_kb_mic_button')
		.toggleClass('active soft_kb_mic_listening', on)
		.attr('aria-pressed', on ? 'true' : 'false')
		.attr('aria-label', softKbLabel(on ? 'Stop dictation' : 'Start dictation'))
		.attr('hint', softKbLabel(on ? 'Stop dictation' : 'Start dictation'));
	// the same dictation can be started from a rich text editor's toolbox
	$('.text_editor_container .text_editor_dictate').each(function () {
		var btn = $(this);
		var box = btn.closest('.text_editor_container').find('.text_editor')[0];
		var live = on && jawnDictate.target && box === jawnDictate.target;
		btn.toggleClass('active', !!live).attr('aria-pressed', live ? 'true' : 'false');
		btn.attr('aria-label', softKbLabel(live ? 'Stop dictation' : 'Start dictation'));
	});
}

// The level a phrase must cross to start (onset) or fall back under to end
// (quiet): the room's own level plus a margin.
function jawnRoomThreshold(onset) {
	var floor = jawnRoom.floor || JAWN_ROOM_FALLBACK;
	var margin = floor * JAWN_ROOM_SCALE;
	if (margin < JAWN_ROOM_MARGIN) { margin = JAWN_ROOM_MARGIN; }
	if (onset) { margin *= JAWN_ROOM_ONSET_SCALE; }
	return floor + margin;
}

// The room's own level from a short window of ticks: its mean when the window is
// steady, or null when it wobbles like a voice. The spread is taken from the
// same window, so a quiet room's floor is not thrown by a little jitter.
function jawnRoomRead(win) {
	var n = win.length, sum = 0, i;
	for (i = 0; i < n; i++) { sum += win[i]; }
	var mean = sum / n;
	if (!mean) { return 0; }
	var spread = 0;
	for (i = 0; i < n; i++) { var d = win[i] - mean; spread += d * d; }
	if (Math.sqrt(spread / n) / mean > JAWN_ROOM_CV) { return null; }
	return mean;
}

// Learn the room from a read window. With no room yet, a steady window is the
// room; a wobbling window is taken at its median for a conversation (whose
// first window, just after Converse is pressed, is clean) and at its quietest
// tick for dictation (whose first phrase may already contain speech). Once a
// room is known, a window only replaces it when it is not much louder: a voice,
// or the guide's own reply, must not drag the floor up.
function jawnRoomLearn(win, trust_wobble) {
	var n = win.length, i, sum = 0;
	for (i = 0; i < n; i++) { sum += win[i]; }
	var mean = sum / n;
	if (!jawnRoom.floor) {
		var steady = jawnRoomRead(win);
		if (steady != null && steady > 0) { jawnRoom.floor = steady; return; }
		var pick;
		if (trust_wobble) {
			var sorted = win.slice().sort(function (a, b) { return a - b; });
			pick = sorted[Math.floor(sorted.length / 2)];
		}
		else {
			pick = win[0];
			for (i = 1; i < n; i++) { if (win[i] < pick) { pick = win[i]; } }
		}
		jawnRoom.floor = pick || 0;
		return;
	}
	if (mean > 0 && mean <= jawnRoom.floor * JAWN_ROOM_LEARN_RATIO) { jawnRoom.floor = mean; }
}

// A new session reads its own room: the machine may have been carried
// somewhere louder since the last one.
function jawnRoomReset() { jawnRoom.floor = 0; }

function softKbDictateCut() {
	if (jawnDictate.meter) { clearInterval(jawnDictate.meter); jawnDictate.meter = null; }
	if (jawnDictate.maxTimer) { clearTimeout(jawnDictate.maxTimer); jawnDictate.maxTimer = null; }
	var rec = jawnDictate.recorder;
	jawnDictate.recorder = null;
	if (rec && rec.state != 'inactive') { try { rec.stop(); } catch (err) {} }
}

function softKbDictateRelease() {
	if (jawnDictate.stream) {
		jawnDictate.stream.getTracks().forEach(function (t) { try { t.stop(); } catch (err) {} });
		jawnDictate.stream = null;
	}
	if (jawnDictate.audio) {
		try { jawnDictate.audio.close(); } catch (err) {}
		jawnDictate.audio = null;
	}
	jawnDictate.analyser = null;
	jawnDictate.data = null;
}

function softKbDictateStop() {
	jawnSoftListening = false;
	jawnDictate.session++;
	if (jawnSpeechOemListening()) { jawnSpeechOemStop(); }
	// the bridge records one whole clip: stop it and let the app post the
	// segment, which is the audio this press was for
	softKbDictateNativeStop();
	softKbDictateCut();
	softKbDictateRelease();
	jawnDictate.target = null;
	softKbMicState();
	if (!jawnDictate.sending && !jawnDictate.segments.length) { softKbTitleUpdate(); }
}

// The recorder the soft keyboard prefers. The IME's WebView is the manager's own
// HTTPS page and grants audio capture, so its clip carries the acoustic half.
function softKbDictateRecorderReady() {
	return !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia && window.MediaRecorder);
}

// The microphone the person chose: auto (the order the keyboard has always
// used), webview (the browser recorder only), or native (the APK's AudioRecord
// bridge first). The template renders it as data-dictate-mic; an absent value
// is auto, so an older page keeps its order.
function softKbDictateMicMode() {
	var el = document.getElementById('jawn_soft_keyboard');
	var mode = String((el && el.getAttribute('data-dictate-mic')) || 'auto').toLowerCase();
	return (mode === 'webview' || mode === 'native') ? mode : 'auto';
}

// ---- the APK's AudioRecord bridge -----------------------------------------
// A newer APK gives this WebView window.JawnRecorder: available(), start(language),
// stop() and cancel(). Unlike the text-only recogniser it records the real clip,
// so it is tried when the browser recorder cannot start and before the
// recogniser. It records one whole clip per start/stop (no silence endpointing);
// after stop the app posts window.jawnRecorderSegment(base64, mime) and then
// window.jawnRecorderState('stopped', ''). The page installs both callbacks once,
// as it does for the recogniser, so the dock and the Guide cannot overwrite the
// one already listening.
var jawnRecorderNative = { owner: null };

function jawnRecorderNativeBytes(base64) {
	var raw = '';
	try { raw = window.atob(String(base64 == null ? '' : base64)); }
	catch (err) { return null; }
	var bytes = new Uint8Array(raw.length);
	for (var i = 0; i < raw.length; i++) { bytes[i] = raw.charCodeAt(i); }
	return bytes;
}

function jawnRecorderNativeInstall() {
	if (window.jawnRecorderState && window.jawnRecorderSegment) { return; }
	window.jawnRecorderState = function (state, detail) {
		var o = jawnRecorderNative.owner;
		if (!o) { return; }
		if (state == 'listening') {
			if (o.onListening) { o.onListening(); }
			return;
		}
		if (state == 'stopped') {
			// the clip has already arrived; the owner only goes now
			if (jawnRecorderNative.owner === o) { jawnRecorderNative.owner = null; }
			if (o.onStopped) { o.onStopped(); }
			return;
		}
		if (state == 'error') {
			jawnRecorderNative.owner = null;
			if (o.onError) { o.onError(detail || 'unavailable'); }
		}
	};
	window.jawnRecorderSegment = function (base64, mime) {
		var o = jawnRecorderNative.owner;
		if (!o) { return; }
		var type = mime || 'audio/wav';
		var bytes = jawnRecorderNativeBytes(base64);
		if (!bytes || !bytes.length) { return; }
		// the same blob the browser recorder pushes, so it goes through the same
		// POST to /manager/dictate (language, punctuation, keyboard prosody)
		var blob = new Blob([bytes], { type: type });
		jawnDictate.segments.push({ blob: blob, target: o.target, mime: type });
		softKbDictateQueue();
	};
}

function softKbDictateNativeReady() {
	try {
		return !!(window.JawnRecorder
			&& typeof window.JawnRecorder.available === 'function'
			&& window.JawnRecorder.available());
	}
	catch (err) { return false; }
}

// The AudioRecord bridge, when the browser recorder cannot start. It records one
// whole clip per press: the person presses the microphone again to stop, and the
// app posts the segment after JawnRecorder.stop(). A bridge that throws (or an
// app that refuses the microphone) falls through to the recogniser.
function softKbDictateNativeStart() {
	jawnDictate.native_tried = true;
	softKbLayoutsToggle(false);
	jawnDictate.partial_base = null;
	jawnSoftListening = true;
	var session = ++jawnDictate.session;
	var target = jawnSoftIme ? null : jawnSoftField;
	jawnDictate.target = target;
	jawnDictate.lang = String(softKbLayout().lang || 'auto').split('-')[0];
	softKbMicState();
	softKbDictateHint(softKbLabel('Listening…'));
	var owner = {
		target: target,
		onListening: function () {
			if (session != jawnDictate.session || !jawnSoftListening) { return; }
			softKbDictateHint(softKbLabel('Listening…'));
		},
		onStopped: function () {
			if (session != jawnDictate.session) { return; }
			if (jawnSoftListening) { softKbDictateHint(softKbLabel('Listening…')); }
			else { softKbMicState(); softKbTitleUpdate(); }
		},
		onError: function () {
			jawnRecorderNative.owner = null;
			jawnSoftListening = false;
			softKbMicState();
			if (session != jawnDictate.session) { return; }
			// the phone declined the microphone: the recogniser is the last resort
			if (softKbDictateFallbackOem()) { return; }
			softKbDictateHint(softKbLabel('Dictation is not available in this browser'));
		}
	};
	jawnRecorderNativeInstall();
	jawnRecorderNative.owner = owner;
	try { window.JawnRecorder.start(jawnDictate.lang); }
	catch (err) {
		jawnRecorderNative.owner = null;
		jawnSoftListening = false;
		softKbMicState();
		if (softKbDictateFallbackOem()) { return false; }
		softKbDictateHint(softKbLabel('Dictation is not available in this browser'));
		return false;
	}
	return true;
}

function softKbDictateNativeStop() {
	if (!jawnRecorderNative.owner) { return; }
	// the owner is kept until the app posts the segment: clearing it here would
	// discard the clip the person just recorded
	try { window.JawnRecorder.stop(); }
	catch (err) { jawnRecorderNative.owner = null; }
}

// The recorder could not start (no getUserMedia/MediaRecorder, a refused
// microphone, or a recorder that throws). Hand the press once to the APK's
// AudioRecord bridge when the microphone choice allows it, and only then to the
// phone's recogniser, which returns words and no clip. The *_tried guards stop
// the paths from handing a press back and forth. The keyboard window choice
// skips the bridge entirely.
function softKbDictateFallbackOem() {
	if (softKbDictateMicMode() !== 'webview' && !jawnDictate.native_tried && softKbDictateNativeReady()) {
		softKbDictateNativeStart();
		return true;
	}
	if (jawnDictate.oem_tried) { return false; }
	if (!jawnSpeechOemReady(softKbTranscriptionService())) { return false; }
	softKbDictateOemStart();
	return true;
}

function softKbDictateUnavailable() {
	jawnSoftListening = false;
	jawnDictate.session++;
	softKbDictateCut();
	softKbDictateRelease();
	softKbMicState();
	if (softKbDictateFallbackOem()) { return; }
	softKbDictateHint(softKbLabel('Dictation is not available in this browser'));
}

function softKbDictateMime() {
	if (!window.MediaRecorder || !MediaRecorder.isTypeSupported) { return ''; }
	var types = ['audio/webm;codecs=opus', 'audio/webm', 'audio/ogg;codecs=opus', 'audio/mp4'];
	try {
		for (var i = 0; i < types.length; i++) {
			if (MediaRecorder.isTypeSupported(types[i])) { return types[i]; }
		}
	}
	catch (err) { return ''; }
	return '';
}

// One phrase. The recorder is replaced only after the last one has really
// stopped, so a phrase can never be captured twice by two live recorders.
function softKbDictateSegment() {
	if (!jawnSoftListening || !jawnDictate.stream || jawnDictate.recorder) { return; }
	var mime = softKbDictateMime();
	var rec;
	try {
		rec = mime ? new MediaRecorder(jawnDictate.stream, { mimeType: mime }) : new MediaRecorder(jawnDictate.stream);
	}
	catch (err) {
		try { rec = new MediaRecorder(jawnDictate.stream); }
		catch (err2) { softKbDictateUnavailable(); return; }
	}
	var seg = { chunks: [], heard: false, run: 0, quiet: 0, peak: 0, read: JAWN_ROOM_READ_FRAMES, win: [], target: jawnDictate.target, mime: mime || rec.mimeType || 'audio/webm' };
	jawnDictate.recorder = rec;
	rec.ondataavailable = function (e) { if (e.data && e.data.size) { seg.chunks.push(e.data); } };
	rec.onstop = function () {
		if (jawnDictate.recorder === rec) { jawnDictate.recorder = null; }
		if (seg.heard && seg.chunks.length) {
			var blob = new Blob(seg.chunks, { type: seg.mime });
			if (blob.size > 1200) {
				jawnDictate.segments.push({ blob: blob, target: seg.target });
				softKbDictateQueue();
			}
		}
		if (jawnSoftListening) { setTimeout(function () { softKbDictateSegment(); }, 0); }
	};
	try { rec.start(250); }
	catch (err) { jawnDictate.recorder = null; softKbDictateUnavailable(); return; }
	if (jawnDictate.analyser) {
		jawnDictate.meter = setInterval(function () {
			if (!jawnDictate.analyser) { return; }
			jawnDictate.analyser.getByteTimeDomainData(jawnDictate.data);
			var rms = 0;
			for (var i = 0; i < jawnDictate.data.length; i++) {
				var d = (jawnDictate.data[i] - 128) / 128;
				rms += d * d;
			}
			rms = Math.sqrt(rms / jawnDictate.data.length);
			// a phrase opens by reading the room, before any of it is judged. The
			// audio is already being recorded, so nothing said in this moment is lost.
			if (seg.read > 0) {
				seg.win.push(rms);
				if (--seg.read === 0) { jawnRoomLearn(seg.win); }
				return;
			}
			var loud = (rms > jawnRoomThreshold(true));
			var quiet = (rms <= jawnRoomThreshold(false));
			if (!seg.heard) {
				// one loud tick is the room or a tap, so speech has to hold before the
				// phrase is taken to have started
				if (!loud) { seg.run = 0; return; }
				if (++seg.run < JAWN_ROOM_ONSET_FRAMES) { return; }
				seg.heard = true;
				seg.run = 0;
				seg.quiet = 0;
				seg.peak = rms;
				return;
			}
			// the pause is measured against the room read before the phrase, and
			// against the phrase's own peak when that room reads high or low
			if (rms > seg.peak) { seg.peak = rms; }
			var hushed = (seg.peak > JAWN_ROOM_FALLBACK && rms * JAWN_ROOM_PEAK_RATIO < seg.peak);
			if (!quiet && !hushed) { seg.quiet = 0; return; }
			if (!seg.quiet) { seg.quiet = Date.now(); return; }
			if (Date.now() - seg.quiet > JAWN_DICTATE_SILENCE) { softKbDictateFinishSegment(rec); }
		}, 100);
	}
	jawnDictate.maxTimer = setTimeout(function () { softKbDictateFinishSegment(rec); }, JAWN_DICTATE_MAX);
}

function softKbDictateFinishSegment(rec) {
	if (!rec || rec.state == 'inactive') { return; }
	if (jawnDictate.meter) { clearInterval(jawnDictate.meter); jawnDictate.meter = null; }
	if (jawnDictate.maxTimer) { clearTimeout(jawnDictate.maxTimer); jawnDictate.maxTimer = null; }
	try { rec.stop(); } catch (err) {}
}

// Transcribe the finished phrases in the order they were spoken, while the next
// one is already being recorded.
function softKbDictateQueue() {
	if (jawnDictate.sending) { return; }
	var item = jawnDictate.segments.shift();
	if (!item) {
		if (jawnSoftListening) { softKbDictateHint(softKbLabel('Listening…')); }
		else { softKbTitleUpdate(); }
		return;
	}
	jawnDictate.sending = true;
	if (!jawnSoftListening) { softKbDictateHint(softKbLabel('Transcribing…')); }
	$.ajax({
		// /manager/dictate is the dictation path (language + punctuation) and now
		// carries the acoustic half too, tagged as the keyboard source there.
		url: '/manager/dictate?lang=' + encodeURIComponent(jawnDictate.lang || 'auto'),
		type: 'POST',
		data: item.blob,
		processData: false,
		contentType: 'application/octet-stream',
		dataType: 'json',
		timeout: 120000,
		success: function (r) {
			jawnDictate.sending = false;
			if (r && r.text) {
				softKbDictationAppend(item.target, r.text);
				// A dictation into the Guide's composer carries who the voice
				// sounded like to the next turn; the field keeps the hint until asked.
				if (r.speaker && item.target) {
					try { $(item.target).data('jawn_dictate_speaker', r.speaker); } catch (err) {}
				}
				if (jawnSoftListening) { softKbDictateHint(softKbLabel('Listening…')); }
			}
			else if (r && r.error) { softKbDictateHint(softKbDictateErrorText(r.error)); }
			softKbDictateQueue();
		},
		error: function () {
			jawnDictate.sending = false;
			softKbDictateHint(softKbLabel('I could not transcribe that'));
			softKbDictateQueue();
		}
	});
}

// A dictation phrase joins the field where the microphone was opened, even if
// the person has moved on to another window while it was being transcribed.
function softKbDictationAppend(target, text) {
	text = String(text || '').replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
	if (!text) { return; }
	// the input method has no field: the phrase joins the editor at the caret
	if (jawnSoftIme) {
		var ime_last = (jawnImeText || '').slice(-1);
		var ime_sep = (ime_last && !/\s/.test(ime_last) && !/^[,.;:!?)]/.test(text)) ? ' ' : '';
		softKbImeSend(ime_sep + text);
		return;
	}
	if (!target || !document.contains(target) || !softKbEditable(target)) { return; }
	var sep = '';
	if (!target.isContentEditable) {
		var caret = (target.selectionStart == null) ? (target.value || '').length : target.selectionStart;
		var before = (target.value || '').charAt(caret - 1);
		if (caret > 0 && before && !/\s/.test(before) && !/^[,.;:!?)]/.test(text)) { sep = ' '; }
	}
	else {
		var last = (target.textContent || '').slice(-1);
		if (last && !/\s/.test(last) && !/^[,.;:!?)]/.test(text)) { sep = ' '; }
	}
	softKbInsert(sep + text, target, true);
}

// The caret's place in a rich editor, counted in characters over its text
// nodes, so an interim phrase can be appended where the person was typing
// rather than at the end of the note.
function softKbEditableOffset(el) {
	var sel = window.getSelection ? window.getSelection() : null;
	if (!sel || !sel.rangeCount) { return null; }
	var range = sel.getRangeAt(0);
	if (!el.contains(range.startContainer)) { return null; }
	var walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT, null, false);
	var offset = 0;
	var node;
	while ((node = walker.nextNode())) {
		if (node === range.startContainer) { return offset + range.startOffset; }
		offset += (node.nodeValue || '').length;
	}
	return null;
}

function softKbEditableCaret(el, offset) {
	var walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT, null, false);
	var seen = 0;
	var node;
	var last = null;
	while ((node = walker.nextNode())) {
		var len = (node.nodeValue || '').length;
		if (offset <= seen + len) {
			var range = document.createRange();
			range.setStart(node, Math.max(0, offset - seen));
			range.collapse(true);
			var sel = window.getSelection();
			sel.removeAllRanges();
			sel.addRange(range);
			return true;
		}
		seen += len;
		last = node;
	}
	if (!last) { return false; }
	var at = document.createRange();
	at.setStart(last, (last.nodeValue || '').length);
	at.collapse(true);
	var end = window.getSelection();
	end.removeAllRanges();
	end.addRange(at);
	return true;
}

// A rich editor keeps its words as nodes, not a value, so its snapshot is the
// markup plus the caret's offset; restoring both puts the person back where
// they were typing before the guess is appended.
function softKbDictationPartialEditable(target, text) {
	if (!jawnDictate.partial_base || !jawnDictate.partial_base.editable) {
		jawnDictate.partial_base = {
			editable: true,
			html: target.innerHTML,
			offset: softKbEditableOffset(target)
		};
	}
	target.innerHTML = jawnDictate.partial_base.html;
	try { target.focus({ preventScroll: true }); } catch (err) { try { target.focus(); } catch (err2) {} }
	if (jawnDictate.partial_base.offset != null) { softKbEditableCaret(target, jawnDictate.partial_base.offset); }
	else { softKbEditableCaret(target, (target.textContent || '').length); }
	softKbDictationAppend(target, text);
}

// Interim words from the phone's recogniser, shown while the person is still
// talking. A field is restored to the text it had before the phrase, then the
// current guess is appended, so each partial replaces the last instead of
// piling up; the final resets that base and goes through the ordinary append.
// The input method's field is not in this page, so its words go through the
// service's composing text (or a commit the next guess replaces), never a
// dialog.
function softKbDictationPartial(target, text) {
	text = String(text || '').replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
	if (!text) { return; }
	if (jawnSoftIme) { softKbImePartial(text); return; }
	if (!target || !document.contains(target) || !softKbEditable(target)) {
		softKbDictateHint(text, true);
		return;
	}
	if (target.isContentEditable) {
		softKbDictationPartialEditable(target, text);
		return;
	}
	if (typeof target.selectionStart != 'number') {
		softKbDictateHint(text, true);
		return;
	}
	if (!jawnDictate.partial_base || jawnDictate.partial_base.editable) {
		jawnDictate.partial_base = {
			value: target.value || '',
			start: target.selectionStart,
			end: target.selectionEnd == null ? target.selectionStart : target.selectionEnd
		};
	}
	target.value = jawnDictate.partial_base.value;
	target.selectionStart = jawnDictate.partial_base.start;
	target.selectionEnd = jawnDictate.partial_base.end;
	softKbDictationAppend(target, text);
}

function softKbDictationPartialReset(target) {
	var base = jawnDictate.partial_base;
	jawnDictate.partial_base = null;
	if (jawnSoftIme) { softKbImePartialReset(); return; }
	if (!base || !target || !document.contains(target)) { return; }
	if (base.editable || target.isContentEditable) {
		if (base.html != null) {
			target.innerHTML = base.html;
			if (base.offset != null) {
				try { target.focus({ preventScroll: true }); } catch (err) {}
				softKbEditableCaret(target, base.offset);
			}
			// the house's editor keeps a source textarea; put back what it held
			// before the phrase, or a save would keep interim words nobody said
			softKbNotify(target);
		}
		return;
	}
	target.value = base.value;
	try {
		target.selectionStart = base.start;
		target.selectionEnd = base.end;
	} catch (err) {}
}

// The ordinary recorder, and the one the soft keyboard prefers: a short clip per
// phrase, posted to /manager/dictate and transcribed by the house's role. It is
// preferred because the clip carries the audio (and so prosody); the APK's
// AudioRecord bridge is the next fallback and carries audio too, while the
// phone's text-only recogniser is the last resort.
function softKbDictateBrowserStart() {
	if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia || !window.MediaRecorder) {
		softKbDictateUnavailable();
		return;
	}
	softKbLayoutsToggle(false);
	jawnDictate.partial_base = null;
	jawnSoftListening = true;
	var session = ++jawnDictate.session;
	jawnDictate.target = jawnSoftIme ? null : jawnSoftField;
	jawnDictate.lang = String(softKbLayout().lang || 'auto').split('-')[0];
	softKbMicState();
	softKbDictateHint(softKbLabel('Listening…'));
	// the conversation's capture settings, so the one room floor both readers
	// share is measured on signals processed the same way
	var dictate_mic = navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: false, autoGainControl: false } }).catch(function () {
		return navigator.mediaDevices.getUserMedia({ audio: true });
	});
	dictate_mic.then(function (stream) {
		if (!jawnSoftListening || session != jawnDictate.session) {
			stream.getTracks().forEach(function (t) { try { t.stop(); } catch (err) {} });
			return;
		}
		jawnDictate.stream = stream;
		// a session reads its own room: the machine may have been carried somewhere
		// louder since the last one
		jawnRoomReset();
		try {
			jawnDictate.audio = new (window.AudioContext || window.webkitAudioContext)();
			var src = jawnDictate.audio.createMediaStreamSource(stream);
			// the same high pass the Guide's conversation uses: a fan's low rumble
			// must not be the room either side of the shared floor
			var hp = jawnDictate.audio.createBiquadFilter();
			hp.type = 'highpass';
			hp.frequency.value = 180;
			src.connect(hp);
			jawnDictate.analyser = jawnDictate.audio.createAnalyser();
			jawnDictate.analyser.fftSize = 1024;
			jawnDictate.data = new Uint8Array(jawnDictate.analyser.fftSize);
			hp.connect(jawnDictate.analyser);
		}
		catch (err) { jawnDictate.analyser = null; jawnDictate.data = null; }
		softKbDictateSegment();
	}).catch(function () {
		if (session != jawnDictate.session) { return; }
		jawnSoftListening = false;
		jawnDictate.session++;
		softKbMicState();
		if (softKbDictateFallbackOem()) { return; }
		softKbDictateHint(softKbLabel('I could not reach the microphone'));
	});
}

// The phone's recogniser, when the keyboard's role names it and the app gave
// this WebView the bridge. It is the last resort, after the browser recorder and
// the APK's AudioRecord bridge: it returns text only - no clip is recorded, so
// no audio reaches Plat and no punctuation pass runs - and each final phrase
// joins the field through softKbDictationAppend, the same path the recorder's
// own transcript uses. The app stops after every phrase; restart keeps the
// microphone open until the person presses Stop.
function softKbDictateOemStart() {
	jawnDictate.oem_tried = true;
	softKbLayoutsToggle(false);
	jawnDictate.partial_base = null;
	jawnSoftListening = true;
	var session = ++jawnDictate.session;
	var target = jawnSoftIme ? null : jawnSoftField;
	jawnDictate.target = target;
	jawnDictate.lang = String(softKbLayout().lang || 'en-US');
	softKbMicState();
	softKbDictateHint(softKbLabel('Listening…'));
	var owner = {
		lang: jawnDictate.lang,
		restart: true,
		onListening: function () {
			if (session != jawnDictate.session || !jawnSoftListening) { return; }
			softKbDictateHint(softKbLabel('Listening…'));
		},
		onPartial: function (text) {
			if (session != jawnDictate.session) { return; }
			softKbDictationPartial(target, text);
		},
		onFinal: function (text) {
			if (session != jawnDictate.session) { return; }
			if (jawnSoftIme) {
				// the target app's field is reached only through the service,
				// and its composing text replaces the interim guess in place
				softKbDictationImeFinal(text);
				if (jawnSoftListening) { softKbDictateHint(softKbLabel('Listening…')); }
				return;
			}
			softKbDictationPartialReset(target);
			softKbDictationAppend(target, text);
			if (jawnSoftListening) { softKbDictateHint(softKbLabel('Listening…')); }
		},
		onStopped: function () {
			if (session != jawnDictate.session) { return; }
			softKbDictationPartialReset(target);
			if (jawnSoftListening) { softKbDictateHint(softKbLabel('Listening…')); }
			else { softKbMicState(); softKbTitleUpdate(); }
		},
		onError: function () {
			if (session != jawnDictate.session) { return; }
			// the phone declined the microphone or could not hear. The recorder is
			// preferred and was tried first, so a failed bridge must not hand the
			// press back to it; only a direct (recorder-unavailable) start retries.
			softKbDictationPartialReset(target);
			jawnSoftListening = false;
			softKbMicState();
			if (jawnDictate.recorder_tried) {
				softKbDictateHint(softKbLabel('Dictation is not available in this browser'));
				return;
			}
			softKbDictateBrowserStart();
		}
	};
	if (!jawnSpeechOemStart(owner)) {
		jawnSoftListening = false;
		softKbMicState();
		softKbDictateBrowserStart();
	}
}

function softKbDictateToggle() {
	if (jawnSoftListening) { softKbDictateStop(); return; }
	if (!jawnSoftField && !jawnSoftIme) { softKbDictateHint(softKbLabel('Tap a field first')); return; }
	jawnDictate.oem_tried = false;
	jawnDictate.recorder_tried = false;
	jawnDictate.native_tried = false;
	// The microphone choice orders the three paths. Auto prefers the browser
	// recorder, then the APK's AudioRecord bridge, then the recogniser; The
	// keyboard window uses only the browser recorder; This device's own recorder
	// asks the bridge first and keeps the browser recorder as its fallback. Both
	// recorders carry the audio (and so prosody); the recogniser is text only.
	var mode = softKbDictateMicMode();
	if (mode === 'native') {
		if (softKbDictateNativeReady()) { softKbDictateNativeStart(); return; }
		if (softKbDictateRecorderReady()) { jawnDictate.recorder_tried = true; softKbDictateBrowserStart(); return; }
	}
	else {
		if (softKbDictateRecorderReady()) { jawnDictate.recorder_tried = true; softKbDictateBrowserStart(); return; }
		if (mode !== 'webview' && softKbDictateNativeReady()) { softKbDictateNativeStart(); return; }
	}
	if (jawnSpeechOemReady(softKbTranscriptionService())) { softKbDictateOemStart(); return; }
	jawnDictate.recorder_tried = true;
	softKbDictateBrowserStart();
}

// Dictation aimed at a rich text editor's contenteditable, from the microphone
// in its toolbox. It is the dock's own dictation: the editor becomes the field
// being typed in, and each phrase joins the words where the caret is.
function softKbDictateField(el) {
	if (!el) { return; }
	if (jawnSoftListening) { softKbDictateStop(); return; }
	jawnSoftField = el;
	jawnSoftNumeric = false;
	jawnSoftContext = softKbContext(el);
	jawnDictateFieldButton = $(el).closest('.text_editor_container').find('.text_editor_dictate');
	softKbDictateToggle();
}

$(document).on('pointerdown', '.text_editor_dictate', function (e) {
	if (e.button != null && e.button != 0) { return; }
	// keep the caret in the words: a focused button would make the phrase append
	e.preventDefault();
});

$(document).on('click', '.text_editor_dictate', function (e) {
	e.preventDefault();
	var box = $(this).closest('.text_editor_container').find('.text_editor')[0];
	if (box) { softKbDictateField(box); }
});

function softKbNotify(el) {
	if (!el) { return; }
	var fire = function () {
		$(el).trigger('input');
		// older fields listen on keyup rather than input (the search box, the
		// text editor); a harmless space code keeps their handlers in step
		$(el).trigger($.Event('keyup', { key: ' ', keyCode: 32 }));
		if (!el.isContentEditable) { return; }
		// The house's rich text editor keeps a source textarea beside its
		// contenteditable; copy the words across so the app's own save sees them.
		var source = el.getAttribute('source_id');
		if (source && $('#' + source).length) {
			$('#' + source).val($(el).text());
			$('#' + source).trigger('change');
		}
	};
	if (window.requestAnimationFrame) { requestAnimationFrame(fire); }
	else { setTimeout(fire, 0); }
	// A dictation phrase can arrive for a field that is no longer the one being
	// typed in; only the current field's conversion and suggestion rows follow it.
	if (el === jawnSoftField) {
		softKbConvertUpdate();
		softKbSuggestSync();
	}
}

// ---- the Android input method ---------------------------------------------
// window.JawnIme is the service's bridge. Every write asks it to report the
// editor's text back (imeText below) so the rows follow what the app holds, the
// same way a DOM field's input event does in the manager.

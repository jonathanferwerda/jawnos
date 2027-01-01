// Play music or an episode by its name: ask the server (which runs the music
// app's own search) for every match, then open the music app on the list - a
// show plays through as a queue of episodes. The music app does the playing;
// the guide only has to name the thing.
function helpPlayMusic(query, cb, shuffle, add) {
	var q = $.trim(query || '');
	if (!q) { cb('What should I play? Name a track, an album, or a show.'); return; }
	// A bare "play music" is not a search for the word "music". When the player
	// already holds a track, the person means resume it; when it holds nothing,
	// ask what to play rather than searching the library for the word.
	var generic = /^(?:the music|some music|a thing|music|something|anything|stuff|it|that|this|more)$/i;
	if (generic.test(q)) { helpMusicResume(q, cb); return; }
	$.get('/manager/help/music', { q: q, shuffle: shuffle ? 1 : 0, add: add ? 1 : 0 }, function (r) {
		if (!r || !r.found) { cb('I found nothing to play for “' + q + '”. Try another name.'); return; }
		// every match rides along, so a show plays as a list of its episodes
		var list = (r.files && r.files.length) ? r.files : [r.file];
		var start = r.start || r.file;
		if (r.kind === 'track' && typeof musicPlayTrack === 'function') {
			// a track already in the queue is jumped to; otherwise this list (its
			// album, or the playlist plus the track) opens at it and carries on
			musicPlayTrack(start, list, r.same_order ? 1 : 0);
			var line = (r.add ? 'Added ' + r.title + ' to the playlist.' : 'Playing ' + r.title + '.');
			cb(line, line);
			return;
		}
		if (typeof musicToggle !== 'function') { cb('The music app is not open here. Open Music and try again.'); return; }
		musicToggle(list, r.same_order ? 1 : 0);
		if (list.length > 1) {
			cb('Playing ' + list.length + ' matches.', 'Now playing ' + list.length + ' matches.');
		}
		else {
			cb('Playing ' + r.title + '.', 'Now playing ' + r.title + '.');
		}
	}).fail(function () { cb('I could not reach the music library. Try again.'); });
}

// The bare "play" path: read the player's own state, resume the loaded track
// through the app's transport, then read the state back until it proves playing.
// The player lives in a browser, so the transport POST is only a command; the
// state read is the truth the answer is built on. It never searches the library.
function helpMusicResume(q, cb) {
	$.get('/manager/music/transport_state', function (st) {
		if (!st || st.ok === 0 || st.error) {
			cb('I could not read the player. Try again, or open Music and check it.', 'I could not read the player. Try again, or open Music and check it.', { ok: false });
			return;
		}
		if (!st.file) {
			cb('Nothing is loaded to resume. What should I play?', 'Nothing is loaded to resume. What should I play?', { ok: false });
			return;
		}
		var label = st.title || st.file;
		if (st.playing) {
			var already = 'Already playing ' + label + '.';
			cb(already, already, { ok: true, verified: true });
			return;
		}
		$.post('/manager/music/transport', { action: 'play' }, function (r) {
			if (!r || r.ok === 0 || r.error) {
				cb('I could not resume the music. Try again, or open Music and check it.', 'I could not resume the music. Try again, or open Music and check it.', { ok: false });
				return;
			}
			var tries = 0;
			var miss = 'I asked the player to play, but it stayed paused. Try again.';
			var poll = function () {
				$.get('/manager/music/transport_state', function (s2) {
					if (s2 && s2.playing) {
						var done = 'Resumed ' + (s2.title || s2.file || label) + '.';
						cb(done, done, { ok: true, verified: true });
						return;
					}
					if (++tries >= 6) { cb(miss, miss, { ok: false }); return; }
					setTimeout(poll, 250);
				}).fail(function () {
					if (++tries >= 6) { cb(miss, miss, { ok: false }); return; }
					setTimeout(poll, 250);
				});
			};
			setTimeout(poll, 250);
		}).fail(function () { cb('I could not resume the music. Try again, or open Music and check it.', 'I could not resume the music. Try again, or open Music and check it.', { ok: false }); });
	}).fail(function () { cb('I could not read the player. Try again, or open Music and check it.', 'I could not read the player. Try again, or open Music and check it.', { ok: false }); });
}

// A message set to the Guide from outside this window: a clip the house heard
// and transcribed - from the watch, the t-deck, a board - or anything else
// addressed to the guide. It is put in the composer and asked exactly as if it
// had been typed here, so the Guide answers it in this conversation. The spoken
// half of the answer still goes back to the device (the server sends it), this
// is the Guide's own copy of the exchange.
function helpChatIngest(text) {
	var q = $.trim(text == null ? '' : String(text));
	if (!q) { return; }
	var win = helpWindowFor();
	if (!win.length || !win.find('.help_question').length) { return; }	// no Guide window open
	win.find('.help_question').val(q);
	helpAsk(win);
}

function helpAsk(el) {
	var win = helpWindowFor(el);
	if (win.length) { helpActiveWindow = win; }
	var model = win.find('#help_model').val();
	var q = $.trim(win.find('.help_question').val() || '');
	if (!model) {
		helpShowChat(true, win);
		helpChatAdd('step', 'Choose a model in the row above first — the guide needs one to think with.');
		return;
	}
	if (!q) {
		// an empty Send means "listen": record a clip, transcribe it, then ask.
		// A bounded camera session covers the dictation and the answer, so the
		// gaze samples exist for this turn; the toggles alone never open it.
		if (typeof window.jawnosFaceTurnSession === 'function') { window.jawnosFaceTurnSession(); }
		helpListenToggle(function (text) { win.find('.help_question').val(text); helpAsk(win); }, win);
		return;
	}
	// the farewell is read first: "bye jawn" (or the End button) closes a
	// conversation. No wake phrase is needed to speak - opening the mic is the
	// whole of it.
	if (helpConversationBye(q)) { win.find('.help_question').val(''); if (jawnos_help_talking) { helpConversationEnd(); } return; }
	// "new topic" (or "start over") is a fresh conversation, not a turn: the
	// visible thread clears and the next question reads with no old subject.
	if (helpConversationNewTopic(q)) {
		win.find('.help_question').val('');
		helpConversationStartFresh(win);
		return;
	}
	var speaker = win.find('.help_question').data('jawn_dictate_speaker') || null;
	win.find('.help_question').val('').removeData('jawn_dictate_speaker');
	jawnos_help_turn_speaker = speaker;
	helpShowChat(true, win);
	jawnos_help_chat.push({ role: 'user', content: q });
	helpChatAdd('user', q);
	if (jawnos_help_coding) { helpCodingRun(q); return; }
	helpAgentStep(0, null);
}

// ---- the Android assistant launch extras -----------------------------------
// JawnWebViewActivity injects the intent extras once, through
// window.__jawnLaunchExtras, on the manager page. The sms/dial extras are still
// handled where they always were (manager/02_web_nfc.js); the assistant trigger
// is jawn_assistant_listen (open the mic) or jawn_assistant_ask (a question in
// jawn_assistant_text, or the string value of jawn_assistant_ask itself). The
// Guide opens with the coding box cleared, then the existing chat ingest or
// empty-box ask path (which records the mic) runs.
var jawnos_help_open_ask_taken = '';

function helpLaunchExtrasParse(extras) {
	if (extras && typeof extras === 'object' && !($.isArray && $.isArray(extras))) { return extras; }
	if (typeof extras === 'string') {
		var text = $.trim ? $.trim(extras) : String(extras).replace(/^\s+|\s+$/g, '');
		if (text) {
			try {
				var parsed = JSON.parse(text);
				if (parsed && typeof parsed === 'object' && !($.isArray && $.isArray(parsed))) { return parsed; }
			} catch (e) {}
		}
	}
	return null;
}

function helpOpenAndAskExtras(extras) {
	var e = helpLaunchExtrasParse(extras);
	if (!e) { return null; }
	var listen = e.jawn_assistant_listen;
	var ask = e.jawn_assistant_ask;
	var text = e.jawn_assistant_text;
	if (text == null && typeof ask === 'string' && ask.length) { text = ask; }
	if (!listen && !ask && (text == null || String(text).length === 0)) { return null; }
	var q = text == null ? '' : String(text).replace(/^\s+|\s+$/g, '');
	return { listen: !!listen, ask: !!ask, text: q };
}

function helpOpenAndAsk(extras) {
	var parsed = helpLaunchExtrasParse(extras);
	var wants = helpOpenAndAskExtras(parsed);
	if (!wants) { return false; }
	var sig = '';
	try { sig = JSON.stringify(parsed); } catch (e) {}
	if (sig && sig === jawnos_help_open_ask_taken) { return false; }
	jawnos_help_open_ask_taken = sig;
	// the assistant is the Guide, not the coding agent: clear the coding box
	// and its state before the question is asked.
	jawnos_help_coding = false;
	var clearCoding = function (win) {
		if (!win || !win.length) { return; }
		win.find('#help_coding').prop('checked', false);
		win.find('.help_question').attr('placeholder', 'Ask the guide…');
	};
	clearCoding($('.wind[app="help"]').first());
	helpOpener();
	var tries = 0;
	var run = function () {
		var win = helpWindowFor();
		if (!win.length || !win.find('.help_question').length) {
			if (++tries >= 120) { return; }
			setTimeout(run, 100);
			return;
		}
		clearCoding(win);
		helpShowChat(true, win);
		win.find('.help_question').val(wants.text || '');
		if (wants.text) { helpChatIngest(wants.text); }
		else { helpAsk(win); }
	};
	setTimeout(run, 0);
	return true;
}

// Wrap the page's launch-extras door once, so an assistant extras payload
// reaches the Guide while sms/dial still reach the existing handler.
function helpLaunchExtrasInstall() {
	if (typeof window === 'undefined' || typeof window.__jawnLaunchExtras !== 'function') { return false; }
	if (window.__jawnLaunchExtras.__jawnHelpLaunchWrapped) { return true; }
	var base = window.__jawnLaunchExtras;
	var wrapped = function (extras) {
		try { helpOpenAndAsk(extras); } catch (e) {}
		return base.apply(this, arguments);
	};
	wrapped.__jawnHelpLaunchWrapped = true;
	window.__jawnLaunchExtras = wrapped;
	return true;
}

var help_launch_extras_installed = (typeof window !== 'undefined') ? helpLaunchExtrasInstall() : false;
if (!help_launch_extras_installed && typeof document !== 'undefined' && typeof setInterval === 'function') {
	var help_launch_extras_tries = 0;
	var help_launch_extras_poll = setInterval(function () {
		help_launch_extras_tries++;
		if (helpLaunchExtrasInstall() || help_launch_extras_tries >= 120) { clearInterval(help_launch_extras_poll); }
	}, 100);
}

// ---- speech in -----------------------------------------------------------
// One recorder, shared by the help window's guide and the associates: record a
// short clip from the browser, post the raw bytes and let the server's whisper
// pipeline turn it into words. In a conversation the clip ends itself once
// speech has been heard and the room falls quiet, so nobody has to press Stop
// between turns.
/* A breath mid-sentence is not a turn boundary. The recorder already waits
   out a long quiet (1.7s) before ending a clip, but a thinking pause can
   still outlast it: a segment that ends on a conjunction, a trailing comma
   or a dangling preposition is held, the mic opens again at once, and the
   next words join it before anything is submitted. Pure and conservative —
   a complete imperative ("turn it on") never waits. The associate's chunk
   uses the same rule, so it lives with the speech engine, not one caller. */
function thejawnSpeechIncomplete(text) {
	var said = String(text || '').replace(/^\s+|\s+$/g, '');
	if (!said) { return false; }
	if (/[…,-]\s*$/.test(said)) { return true; }
	var words = said.toLowerCase().replace(/[.!?]+$/, '').split(/\s+/);
	var last = words[words.length - 1] || '';
	var dangling = {
		and: 1, or: 1, but: 1, so: 1, because: 1, when: 1, if: 1, then: 1,
		that: 1, to: 1, of: 1, the: 1, a: 1, an: 1, with: 1, for: 1, about: 1
	};
	return !!dangling[last];
}

/* The variable hangover: with no provisional words yet, a breath is waited
   out at the standing 1.7s; once the rolling transcription shows the
   sentence is still going, the wait stretches to 2.6s, and a finished
   sentence lets go promptly at 0.9s instead of dead time. */
function thejawnQuietLimitMs(provisional) {
	var said = String(provisional || '').replace(/^\s+|\s+$/g, '');
	if (!said) { return 1700; }
	return thejawnSpeechIncomplete(said) ? 2600 : 900;
}

var jawn_clip = { recorder: null, chunks: [], pcm: [], pcm_rate: 0, listening: false, cb: null, discard: false, meter: null, maxtimer: null, audioctx: null, owner: null, provisional: '' };

function jawnClipListening() { return jawn_clip.listening; }

function jawnClipCleanup() {
	if (jawn_clip.meter) { clearInterval(jawn_clip.meter); jawn_clip.meter = null; }
	if (jawn_clip.maxtimer) { clearTimeout(jawn_clip.maxtimer); jawn_clip.maxtimer = null; }
	if (jawn_clip.audioctx) { try { jawn_clip.audioctx.close(); } catch (e) {} jawn_clip.audioctx = null; }
}

// The page's microphone claims the room on a deliberate tap (Explicit) so a
// wake listener elsewhere yields; the id is per browser, kept in localStorage.
function jawnClipClaimDevice() {
	try {
		var id = localStorage.getItem('jawn_voice_device');
		if (!id) {
			id = 'web-' + Math.random().toString(36).slice(2, 10) + Date.now().toString(36);
			localStorage.setItem('jawn_voice_device', id);
		}
		return id;
	}
	catch (e) {
		return 'web-' + Math.random().toString(36).slice(2, 10);
	}
}

function jawnClipClaim(claim) {
	try {
		var body = new URLSearchParams();
		body.set('action', claim ? 'claim' : 'release');
		body.set('device', jawnClipClaimDevice());
		body.set('kind', 'web');
		body.set('explicit', claim ? '1' : '0');
		body.set('ui_focused', '1');
		if (claim) {
			body.set('onset_ms', String(Date.now()));
			body.set('confidence', '1');
			body.set('snr', '0');
			body.set('transport', 'http');
		}
		if (typeof fetch === 'function') {
			fetch('/manager/sound/wake/claim', {
				method: 'POST', credentials: 'same-origin',
				headers: { 'Content-Type': 'application/x-www-form-urlencoded',
					'X-Requested-With': 'XMLHttpRequest' },
				body: body.toString()
			}).catch(function () {});
		}
	}
	catch (e) {}
}

// WebKit's MP4/AAC recorder reports support and then produces no data at all, so
// a type that actually writes (webm/ogg first) is preferred over the default.
function jawnClipMime() {
	if (!window.MediaRecorder || !MediaRecorder.isTypeSupported) { return ''; }
	var types = ['audio/webm;codecs=opus', 'audio/webm', 'audio/ogg;codecs=opus', 'audio/ogg', 'audio/mp4'];
	try {
		for (var i = 0; i < types.length; i++) {
			if (MediaRecorder.isTypeSupported(types[i])) { return types[i]; }
		}
	}
	catch (e) { return ''; }
	return '';
}

// The fallback clip: the samples the room reader already saw, written as a plain
// 16-bit mono WAV that ffmpeg (and so whisper) reads anywhere.
function jawnClipWavBlob(pcm, rate) {
	var n = 0, i, j;
	for (i = 0; i < pcm.length; i++) { n += pcm[i].length; }
	if (!n) { return new Blob([], { type: 'audio/wav' }); }
	rate = rate || 48000;
	var buf = new ArrayBuffer(44 + n * 2);
	var view = new DataView(buf);
	var put = function (off, s) { for (var k = 0; k < s.length; k++) { view.setUint8(off + k, s.charCodeAt(k)); } };
	put(0, 'RIFF');
	view.setUint32(4, 36 + n * 2, true);
	put(8, 'WAVE');
	put(12, 'fmt ');
	view.setUint32(16, 16, true);
	view.setUint16(20, 1, true);   // PCM
	view.setUint16(22, 1, true);   // mono
	view.setUint32(24, rate, true);
	view.setUint32(28, rate * 2, true);
	view.setUint16(32, 2, true);
	view.setUint16(34, 16, true);
	put(36, 'data');
	view.setUint32(40, n * 2, true);
	var off = 44;
	for (i = 0; i < pcm.length; i++) {
		var ch = pcm[i];
		for (j = 0; j < ch.length; j++) {
			var s = Math.max(-1, Math.min(1, ch[j]));
			view.setInt16(off, s < 0 ? s * 0x8000 : s * 0x7FFF, true);
			off += 2;
		}
	}
	return new Blob([buf], { type: 'audio/wav' });
}

// A final read that is only a letter, a breath or one of whisper's stock
// silence lines is not the turn: the rolling words already in the composer
// are. The desktop listener carries the same guard (voice.py,
// better_transcript); keep the two in step.
function jawnTranscriptFragment(text) {
	var said = String(text == null ? '' : text).toLowerCase()
		.replace(/[\u2018\u2019]/g, "'")
		.replace(/[^a-z' ]+/g, ' ')
		.replace(/\s+/g, ' ')
		.replace(/^\s+|\s+$/g, '');
	if (!said) { return true; }
	if (said.replace(/ /g, '').length <= 1) { return true; }
	var stock = {
		'huh': 1, 'hugh': 1, 'uh': 1, 'um': 1, 'er': 1, 'ah': 1,
		'queue': 1, 'cue': 1, 'q': 1, 'you': 1, 'bye': 1, 'goodbye': 1,
		'thank you': 1, 'thanks': 1, 'thanks for watching': 1
	};
	return !!stock[said];
}

function jawnBetterTranscript(final, provisional) {
	final = String(final == null ? '' : final).replace(/^\s+|\s+$/g, '');
	provisional = String(provisional == null ? '' : provisional).replace(/^\s+|\s+$/g, '');
	if (provisional && (!final || jawnTranscriptFragment(final))) { return provisional; }
	return final;
}

// end the clip now, or throw it away (the silence watch and the cap call this)
function jawnClipStop(discard) {
	if (discard) { jawn_clip.discard = true; }
	// Silence the meter and the cap at once, but leave the audio context for
	// onstop: closing it before the recorder stops starves the clip of its last
	// chunk in WebKit, which sends an empty body.
	if (jawn_clip.meter) { clearInterval(jawn_clip.meter); jawn_clip.meter = null; }
	if (jawn_clip.maxtimer) { clearTimeout(jawn_clip.maxtimer); jawn_clip.maxtimer = null; }
	if (jawn_clip.recorder && jawn_clip.recorder.state !== 'inactive') {
		// ask for what is buffered before the stop: an engine that only hands
		// data over on its own schedule still gives the clip a last chunk
		try { if (jawn_clip.recorder.requestData) { jawn_clip.recorder.requestData(); } } catch (e) {}
		jawn_clip.recorder.stop();
	}
	else { jawnClipCleanup(); }
}

// opts: { talking, owner, onText(text), onFail(reason), status(msg), onstart, onend }
function jawnClipListen(opts) {
	opts = opts || {};
	if (jawn_clip.listening) { return false; }
	if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
		if (opts.status) { opts.status('This device has no microphone I can reach. Type it instead.'); }
		if (opts.onFail) { opts.onFail('no microphone'); }
		return false;
	}
	// A level-based end-of-turn reader needs the room as it really is. Auto gain
	// lifts a laptop fan or a steady hiss up to speech level (a floor read at
	// 0.29 with the room at 0.4 is a room compressed nearly to full scale), and
	// noise suppression pumps as it gates. Echo cancellation is kept so the
	// guide's own spoken answer does not loop back as the person's turn.
	var mic = navigator.mediaDevices.getUserMedia({ audio: {
		echoCancellation: true,
		noiseSuppression: false,
		autoGainControl: false
	} }).catch(function () {
		// an engine that refuses the processing hints still gets a plain stream
		return navigator.mediaDevices.getUserMedia({ audio: true });
	});
	mic.then(function (stream) {
		// what the engine actually granted, in the same debug switch the room uses
		try {
			if (localStorage.getItem('jawn_room_debug') == 'on') {
				var mic_track = stream.getAudioTracks ? stream.getAudioTracks()[0] : null;
				var mic_settings = (mic_track && mic_track.getSettings) ? mic_track.getSettings() : {};
				console.log('[mic] ' + JSON.stringify(mic_settings));
			}
		} catch (e) {}
		jawn_clip.chunks = [];
		jawn_clip.pcm = [];
		jawn_clip.pcm_rate = 0;
		jawn_clip.provisional = '';

		// One audio graph serves both readers: an analyser for the room (with a
		// fan's low rumble taken off) and a PCM tap that can stand in for the
		// recorder when the engine writes nothing. The tap is muted, never played.
		var an = null;
		try {
			var ctx = new (window.AudioContext || window.webkitAudioContext)();
			var src = ctx.createMediaStreamSource(stream);
			var hp = ctx.createBiquadFilter();
			hp.type = 'highpass';
			hp.frequency.value = 180;
			src.connect(hp);
			an = ctx.createAnalyser();
			an.fftSize = 1024;
			hp.connect(an);
			var mk = ctx.createScriptProcessor || ctx.createJavaScriptNode;
			if (mk) {
				var pcm_node = mk.call(ctx, 4096, 1, 1);
				jawn_clip.pcm_rate = ctx.sampleRate || 48000;
				pcm_node.onaudioprocess = function (e) {
					if (!jawn_clip.listening || !jawn_clip.pcm) { return; }
					var ch = e.inputBuffer.getChannelData(0);
					try { jawn_clip.pcm.push(ch.slice()); }
					catch (err) {
						var copy = new Float32Array(ch.length);
						copy.set(ch);
						jawn_clip.pcm.push(copy);
					}
				};
				var mute = ctx.createGain();
				mute.gain.value = 0;
				hp.connect(pcm_node);
				pcm_node.connect(mute);
				mute.connect(ctx.destination);
			}
			jawn_clip.audioctx = ctx;
			try { if (ctx.state === 'suspended' && ctx.resume) { ctx.resume(); } } catch (err) {}
		}
		catch (e) { an = null; }

		var mime = jawnClipMime();
		var rec = null;
		try { rec = mime ? new MediaRecorder(stream, { mimeType: mime }) : new MediaRecorder(stream); }
		catch (err) { try { rec = new MediaRecorder(stream); } catch (err2) { rec = null; } }
		if (!rec) {
			jawnClipCleanup();
			stream.getTracks().forEach(function (t) { t.stop(); });
			if (opts.status) { opts.status('I could not start the recorder.'); }
			if (opts.onFail) { opts.onFail('recorder'); }
			return;
		}
		jawn_clip.recorder = rec;
		jawn_clip.listening = true;
		jawn_clip.cb = opts.onText || null;
		jawn_clip.discard = false;
		jawn_clip.owner = opts.owner || null;
		if (opts.onstart) { opts.onstart(); }
		rec.ondataavailable = function (e) { if (e.data && e.data.size) { jawn_clip.chunks.push(e.data); } };
		rec.onstop = function () {
			jawn_clip.listening = false;
			jawn_clip.owner = null;
			jawnClipClaim(false);
			var blob = new Blob(jawn_clip.chunks, { type: rec.mimeType || 'audio/webm' });
			var from = 'media';
			var pcm_n = 0, pi;
			if (jawn_clip.pcm) { for (pi = 0; pi < jawn_clip.pcm.length; pi++) { pcm_n += jawn_clip.pcm[pi].length; } }
			// a recorder that wrote nothing (WebKit's MP4/AAC) or only a sliver is
			// replaced by the samples the room reader already had
			if (pcm_n > (jawn_clip.pcm_rate || 48000) * 0.2 && blob.size < 4000) {
				blob = jawnClipWavBlob(jawn_clip.pcm, jawn_clip.pcm_rate);
				from = 'wav';
			}
			jawn_clip.last_from = from;
			jawn_clip.pcm = [];
			jawn_clip.pcm_rate = 0;
			jawnClipCleanup();
			stream.getTracks().forEach(function (t) { t.stop(); });
			if (opts.onend) { opts.onend(); }
			if (jawn_clip.discard) { jawn_clip.discard = false; return; }
			opts.liveTranscript = jawn_clip.provisional || '';
			jawnClipSend(blob, opts);
		};
		if (opts.talking) {
			// hands-free: the clip ends by itself once speech has been heard and
			// the room falls quiet. The quiet is the room's own floor, learned by the
			// same reader the keyboard's dictation uses, rather than a fixed number
			// a fan or a steady hiss would sit above forever.
			if (opts.status) { opts.status('Listening…'); }
			if (an) {
				var data = new Uint8Array(an.fftSize);
				// the room reader lives with the keyboard's dictation; a page that
				// has no soft keyboard still ends a turn on the old fixed floor
				var has_room = (typeof jawnRoomThreshold === 'function');
				var threshold = has_room ? jawnRoomThreshold : function (onset) { return onset ? 0.06 : 0.04; };
				var learn = has_room ? jawnRoomLearn : function () {};
				var room_read = has_room ? jawnRoomRead : function () { return 0; };
				var read = has_room ? JAWN_ROOM_READ_FRAMES : 0;
				// the middle of three ticks already waits out a single tap, so one
				// median-loud tick is a voice that held
				var onset_frames = 1;
				var fallback = has_room ? JAWN_ROOM_FALLBACK : 0.02;
				// a conversation waits 1.7s before it lets go (a breath or a
				// thinking pause mid-sentence is not the end of a turn), so it can afford to
				// read a drop further under the turn's peak than dictation does; this
				// is the safety net when a fan sits above the floor it was given
				var peak_ratio = 2.5;
				var heard = false, run = 0, quiet_since = 0, peak = 0, win = [], recent = [], tick = 0;
				// Rolling provisional transcription: while the clip keeps
				// recording, snapshots go for a provisional read every few
				// seconds, so the hangover can vary with whether the
				// sentence is actually finished (thejawnQuietLimitMs).
				var provisional = '', prov_at = Date.now(), prov_count = 0, prov_chunks = 0;
				// diagnosing a room that will not go quiet: set jawn_room_debug=on
				// in the console and the level, floor and thresholds print once a second
				var debug_room = false;
				try { debug_room = (localStorage.getItem('jawn_room_debug') == 'on'); } catch (e) {}
				jawn_clip.meter = setInterval(function () {
					an.getByteTimeDomainData(data);
					var rms = 0;
					for (var i = 0; i < data.length; i++) { var d = (data[i] - 128) / 128; rms += d * d; }
					rms = Math.sqrt(rms / data.length);
					recent.push(rms);
					if (recent.length > 3) { recent.shift(); }
					// the middle of three ticks: a fan's own peaks and a single tap do
					// not read as speech, while a voice holds across the window
					var sorted_recent = recent.slice().sort(function (a, b) { return a - b; });
					var level = (sorted_recent.length >= 3) ? sorted_recent[1] : rms;
					// a turn opens by reading the room; the audio is already being
					// recorded, so speech in this moment is not lost
					if (read > 0) {
						win.push(rms);
						if (--read === 0) {
							// a window that wobbled might be a voice, but a conversation's
							// first window (just after Converse is pressed) is the room, so it
							// may trust its middle reading. A short answer that arrived before
							// the window closed still counts, if it is voice-loud.
							var steady = (room_read(win) != null);
							learn(win, true);
							if (!heard && !steady && Math.max.apply(null, win) > threshold(true)) {
								heard = true;
								run = 0;
								quiet_since = 0;
								peak = Math.max.apply(null, win);
							}
						}
						return;
					}
					var loud = (level > threshold(false));
					var quiet = (level <= threshold(false));
					if (debug_room && ((tick++ % 8) === 0)) {
						console.log('[conversation room] floor=' + (has_room ? (jawnRoom.floor || 0) : 0).toFixed(4)
							+ ' level=' + level.toFixed(4) + ' quiet<' + threshold(false).toFixed(4)
							+ ' onset>' + threshold(true).toFixed(4) + ' heard=' + heard);
					}
					if (!heard) {
						// the median already waits out a single tap or fan peak
						if (!loud) { run = 0; return; }
						if (++run < onset_frames) { return; }
						heard = true;
						run = 0;
						quiet_since = 0;
						peak = rms;
						return;
					}
					if (rms > peak) { peak = rms; }
					if (heard && prov_count < 8 && Date.now() - prov_at >= 3000
						&& jawn_clip.chunks.length > prov_chunks && typeof jawnClipSend == 'function') {
						prov_at = Date.now();
						prov_count++;
						prov_chunks = jawn_clip.chunks.length;
						var snap = new Blob(jawn_clip.chunks.slice(), { type: rec.mimeType || 'audio/webm' });
						if (snap.size > 4000) {
							jawnClipSend(snap, {
								provisional: true,
								status: function () {},
								onFail: function () {},
								onText: function (text) {
									provisional = String(text || '');
									jawn_clip.provisional = provisional;
									if (opts.onProvisional) { try { opts.onProvisional(provisional); } catch (e) {} }
								}
							});
						}
					}
					// the pause is read against the room and against the turn's own
					// peak, so a room that reads high or low still lets go
					var hushed = (peak > fallback && level * peak_ratio < peak);
					if (!quiet && !hushed) { quiet_since = 0; return; }
					if (!quiet_since) { quiet_since = Date.now(); return; }
					var quiet_limit = (typeof thejawnQuietLimitMs == 'function') ? thejawnQuietLimitMs(provisional) : 1700;
					if (Date.now() - quiet_since > quiet_limit) { jawnClipStop(); }
				}, 120);
			}
			// a clip with no analyser still needs its cap
			jawn_clip.maxtimer = setTimeout(function () { jawnClipStop(); }, 30000);
		}
		else if (opts.status) { opts.status('Listening — press Stop when you are done.'); }
		try { rec.start(250); }
		catch (err) {
			// a timeslice makes the chunks arrive while the clip runs; if the
			// engine will not take one, a plain start is still worth trying
			try { rec.start(); }
			catch (err2) {
				jawn_clip.listening = false;
				jawn_clip.recorder = null;
				jawnClipCleanup();
				stream.getTracks().forEach(function (t) { t.stop(); });
				if (opts.status) { opts.status('The recorder would not start. Try again.'); }
				if (opts.onFail) { opts.onFail('recorder'); }
				return;
			}
		}
		jawnClipClaim(true);
	}).catch(function () {
		jawn_clip.listening = false;
		if (opts.onend) { opts.onend(); }
		if (opts.status) { opts.status('I could not reach the microphone. Check permission, then try again.'); }
		if (opts.onFail) { opts.onFail('microphone'); }
	});
	return true;
}


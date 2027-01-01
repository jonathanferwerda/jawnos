// Frames arrive in bursts: one server action often sends several (a header, a
// console instruction, a neighbour update), and every one of them used to run
// the whole dispatcher at once - jQuery lookups, innerHTML, layout - with the
// browser free to reflow between frames. Collect the frames of a turn and run
// them in one pass instead: the same work, without the churn between it.
// setTimeout, not requestAnimationFrame: a hidden tab still takes its messages
// (a notification, a padlock, terminal output), and rAF stops while hidden.
var wsMessageQueue = [];
var wsMessageFlushTimer = null;
// A merged view is one repaint, not one per app in the frame.
var jawnosApptsMergeTimer = null;

// --- the browser as the machine's speaker -----------------------------------
// Windows has no audio engine and no SoX, so the server hands a notification's
// chime and piper's voice here over the socket the page already holds. The
// desktop shell turns off the autoplay gesture requirement
// (QWebEngineSettings::PlaybackRequiresUserGesture, and the WebView2 shell's
// equivalent), so an alarm can still ring with no one at the screen. A plain
// browser tab keeps the usual rule and stays silent until someone touches it.
var jawnosSpeechChannel = null;

function jawnosSoundPlay(src, revoke) {
	var audio = new Audio(src);
	if (revoke) {
		audio.addEventListener('ended', function () { try { URL.revokeObjectURL(src); } catch (e) { } });
		audio.addEventListener('error', function () { try { URL.revokeObjectURL(src); } catch (e) { } });
	}
	try {
		var played = audio.play();
		if (played && played.catch) { played.catch(function () { }); }
	}
	catch (e) { }
	return audio;
}

function jawnosSpeechPlay(encoded, mime) {
	if (!encoded || typeof encoded !== 'string') { return null; }
	var raw;
	try { raw = atob(encoded); } catch (e) { return null; }
	var bytes = new Uint8Array(raw.length);
	for (var i = 0; i < raw.length; i++) { bytes[i] = raw.charCodeAt(i); }
	var blob = new Blob([bytes], { type: mime || 'audio/wav' });
	jawnosSpeechStop();
	jawnosSpeechChannel = jawnosSoundPlay(URL.createObjectURL(blob), true);
	return jawnosSpeechChannel;
}

// --- streamed speech -------------------------------------------------------
// The server sends the voice as it is synthesized: a start frame names the
// sample rate, each chunk is raw little-endian s16 PCM, and an end frame
// closes it. Web Audio schedules each buffer back to back, so the first words
// are heard while the rest of the reply is still being made. The whole-file
// `speech` frame above stays for anything that cannot stream.
var jawnosSpeechStream = null;
var jawnosSpeechAudioCtx = null;
var jawnosSpeechSources = [];

// Mute one utterance: stop the whole-file clip, every scheduled stream buffer
// and the open stream. The next speech_start starts fresh.
function jawnosSpeechStop() {
	if (jawnosSpeechChannel) {
		try { jawnosSpeechChannel.pause(); } catch (e) { }
		try { jawnosSpeechChannel.currentTime = 0; } catch (e) { }
		jawnosSpeechChannel = null;
	}
	var list = jawnosSpeechSources;
	jawnosSpeechSources = [];
	for (var i = 0; i < list.length; i++) {
		try { list[i].stop(0); } catch (e) { }
		try { list[i].disconnect(); } catch (e) { }
	}
	jawnosSpeechStream = null;
	return true;
}

function jawnosSpeechCtx() {
	var Ctx = window.AudioContext || window.webkitAudioContext;
	if (!Ctx) { return null; }
	if (!jawnosSpeechAudioCtx) { jawnosSpeechAudioCtx = new Ctx(); }
	if (jawnosSpeechAudioCtx.state === 'suspended') {
		try { jawnosSpeechAudioCtx.resume(); } catch (e) { }
	}
	return jawnosSpeechAudioCtx;
}

function jawnosSpeechStreamStart(rate) {
	var ctx = jawnosSpeechCtx();
	if (!ctx) { return false; }
	jawnosSpeechStop();
	var r = Number(rate);
	jawnosSpeechStream = { rate: (r > 4000 && r < 96000) ? r : 8000, at: 0 };
	return true;
}

function jawnosSpeechPcm(encoded) {
	var raw;
	try { raw = atob(encoded); } catch (e) { return null; }
	var n = Math.floor(raw.length / 2);
	if (n < 1) { return null; }
	var samples = new Float32Array(n);
	for (var i = 0; i < n; i++) {
		var lo = raw.charCodeAt(i * 2) & 0xff;
		var hi = raw.charCodeAt(i * 2 + 1) & 0xff;
		var s = (hi << 8) | lo;
		if (s >= 0x8000) { s -= 0x10000; }
		samples[i] = s / 32768;
	}
	return samples;
}

function jawnosSpeechStreamChunk(encoded) {
	var stream = jawnosSpeechStream;
	if (!stream) { return false; }
	var ctx = jawnosSpeechCtx();
	if (!ctx) { return false; }
	var samples = jawnosSpeechPcm(encoded);
	if (!samples) { return false; }
	var buffer = ctx.createBuffer(1, samples.length, stream.rate);
	buffer.getChannelData(0).set(samples);
	var src = ctx.createBufferSource();
	src.buffer = buffer;
	src.connect(ctx.destination);
	jawnosSpeechSources.push(src);
	src.onended = function () {
		var at = jawnosSpeechSources.indexOf(src);
		if (at >= 0) { jawnosSpeechSources.splice(at, 1); }
	};
	var now = ctx.currentTime;
	if (!stream.at || stream.at < now + 0.02) { stream.at = now + 0.02; }
	src.start(stream.at);
	stream.at += buffer.duration;
	return true;
}

function jawnosSpeechStreamEnd() {
	// The scheduled buffers keep playing; dropping the stream only means the
	// next start frame begins a fresh one.
	jawnosSpeechStream = null;
}

// One place that puts a freshly rendered appointment header on the screen. A
// live push, a reset response and a reconnect's catch-up all carry one, so all
// three land the same way: the wrapper, its timestamp, and the clock that reads
// it. A window that is not open has no header to replace, so nothing happens.
// The stamp a header wears: the template's last_update, or the live push's
// last_updated. The frame's own timestamp is not the header's age - a resync
// carries one timestamp for a batch of cached headers, some older than the one
// on screen.
function jawnosHeaderStamp(header) {
	if (!header || !header.getAttribute) { return 0; }
	var updated = Number(header.getAttribute('last_updated') || 0);
	var at = Number(header.getAttribute('last_update') || 0);
	if (!isFinite(updated)) { updated = 0; }
	if (!isFinite(at)) { at = 0; }
	return Math.max(updated, at);
}

function jawnosHeaderApply(app, html, timestamp) {
	if (!app || !html) { return 0; }
	var incoming = null;
	try {
		var box = document.createElement('div');
		box.innerHTML = html;
		incoming = box.querySelector('.appointment_header_background');
	} catch (e) { incoming = null; }
	// A header always wears the strip. A payload without one is not a header:
	// replacing the live strip with it would leave the window's transport row
	// riding right under the title bar, and the capture a beat later would
	// write that header-less window to the disk for every reload to paint.
	if (!/(appointment_header_background)/.test(html)) { return Number(timestamp || 0); }
	var incoming_stamp = jawnosHeaderStamp(incoming) || Number(timestamp || 0) || 0;
	var wind = $('.wind[app="' + app + '"]');
	var header = wind.find('.appointment_header_background');
	if (!wind.length) {
		// The window is closed, so there is nothing live to replace. A relayed
		// write or a merge still updates this header, and the app's stored shell
		// and prediction are the only copies a reload or a press can paint, so the
		// strip is written into the record here.
		if (typeof jawnosEmergePreviewHeaderUpdate == 'function') {
			jawnosEmergePreviewHeaderUpdate(app, html, incoming_stamp);
		}
		return incoming_stamp;
	}
	if (!header.length && typeof jawnosEmergePreviewHeaderApply == 'function') {
		// The window is open but lost its strip (a header-less capture once
		// painted it that way); put the incoming strip back in place rather than
		// leaving the transport row riding under the title bar.
		wind.each(function () {
			var appointment = $(this).find('.appointment').first();
			if (appointment.length) {
				jawnosEmergePreviewHeaderApply(this, html);
			}
		});
		header = wind.find('.appointment_header_background');
		if (!header.length) {
			// Still nothing to replace, so write the record the way a closed window does.
			if (typeof jawnosEmergePreviewHeaderUpdate == 'function') {
				jawnosEmergePreviewHeaderUpdate(app, html, incoming_stamp);
			}
			return incoming_stamp;
		}
	}
	var existing_stamp = jawnosHeaderStamp(header[0]);
	// An older header must not replace a newer one. A resync or a beat reply
	// stamps the whole batch with the frame's time, so the header's own stamp is
	// the only honest order.
	if (incoming_stamp && existing_stamp && incoming_stamp < existing_stamp) { return incoming_stamp; }
	header.replaceWith('' + html + '');
	header = $('.wind[app="' + app + '"]').find('.appointment_header_background');
	var applied_stamp = incoming_stamp || Date.now();
	header.attr('last_updated', applied_stamp);
	if (typeof jawnosLatencyHeaderApplied === 'function') { jawnosLatencyHeaderApplied(app, header[0], applied_stamp); }
	if (typeof appointment_chron === 'function') { appointment_chron(); }
	if (typeof jawnosTimePreviewPaintApp === 'function') { jawnosTimePreviewPaintApp(app); }
	// The header is the half of a window that moves all day; keep the shell's
	// copy current, so a reload paints the status it was last showing.
	if (typeof jawnosWindowsShellCaptureSoon == 'function') {
		jawnosWindowsShellCaptureSoon($('.wind[app="' + app + '"]'), 1500);
	}
	// The press picture keeps the same strip beside it (see above).
	if (typeof jawnosEmergePreviewHeaderUpdate == 'function') {
		jawnosEmergePreviewHeaderUpdate(app, html, incoming_stamp);
	}
	return incoming_stamp;
}

// The console router lives in its own swappable chunk (public/js/chunks/
// console_router.js): the console is a developer tool, so it must not sit in
// this core bundle. The first command mounts the chunk; commands that arrive
// while it loads wait in order. A failed load logs and drops its commands, so a
// console instruction can never break the socket handler.
var wsConsoleQueue = [];
var wsConsoleLoading = false;

function wsConsoleRun(payload) {
	if (typeof jawnosConsoleRun === 'function') { return jawnosConsoleRun(payload); }
	wsConsoleQueue.push(payload);
	if (wsConsoleLoading) { return false; }
	if (typeof jawnosChunkMount !== 'function') {
		wsConsoleQueue = [];
		try { console.error('console: chunk host is not loaded; dropped command', payload); } catch (e) { }
		return false;
	}
	wsConsoleLoading = true;
	var version = (window.jawnos_page_parts && window.jawnos_page_parts.chunks) || '';
	var loaded;
	try {
		loaded = jawnosChunkMount('console', '/js/chunks/console_router.js', version, document.body, {});
	}
	catch (err) {
		loaded = Promise.reject(err);
	}
	Promise.resolve(loaded).then(function () {
		wsConsoleLoading = false;
		var queued = wsConsoleQueue;
		wsConsoleQueue = [];
		if (typeof jawnosConsoleRun !== 'function') {
			try { console.error('console: router loaded without jawnosConsoleRun'); } catch (e) { }
			return;
		}
		for (var i = 0; i < queued.length; i++) {
			try { jawnosConsoleRun(queued[i]); }
			catch (err) {
				try { console.error('console: command failed after load', err); } catch (e) { }
			}
		}
	}, function (err) {
		wsConsoleLoading = false;
		wsConsoleQueue = [];
		try { console.error('console: router chunk failed to load; dropped command', err); } catch (e) { }
	});
	return false;
}

function wsMessageHandler(event) {
	wsMessageQueue.push(event.data);
	if (wsMessageFlushTimer) { return; }
	wsMessageFlushTimer = setTimeout(function () {
		wsMessageFlushTimer = null;
		var batch = wsMessageQueue;
		wsMessageQueue = [];
		for (var i = 0; i < batch.length; i++) {
			try {
				wsMessageDispatch(batch[i]);
			}
			catch (err) {
				// one bad frame must not swallow the ones behind it, and a real
				// error still reaches the page's own reporter by leaving the timer
				setTimeout(function () { throw err; }, 0);
			}
		}
	}, 0);
}

function wsMessageDispatch(raw) {
	if (isJson(raw)) {
		var data = JSON.parse(raw);
		// The per-window live view: a watcher page receives frames and watch
		// state, and the host page receives the watcher's input and join/leave.
		// Each page defines its own handler, so an ordinary desk pays nothing.
		if (data['type'] && String(data['type']).indexOf('window_share_') === 0) {
			if (typeof jawnosWindowShareViewPushed === 'function') { jawnosWindowShareViewPushed(data); }
			if (typeof jawnosWindowShareHostPushed === 'function') { jawnosWindowShareHostPushed(data); }
		}
		// the machine's code revision arrives on every connect. Storing it first is
		// the reload loop-guard: the reloaded page compares against what is in
		// sessionStorage, so a value that is not stored first reloads forever.
		// When it changed since this tab loaded, the tab follows the change the
		// quiet way - jawnosRevisionArrived decides between updating in place and
		// asking for one reload (a concatenated classic script cannot run twice
		// under a live document without doubling every handler it binds).
		if (data['revision']) {
			var rv = sessionStorage.getItem('jawnos_revision');
			sessionStorage.setItem('jawnos_revision', data['revision']);
			jawnosRevisionArrived(data['revision_parts'], data['version'], rv);
		}
		// The coding worker pushes this after every state change of a run (a step,
		// a live tick, the wait for approval, the verdict), so the panel that owns
		// the run can poll at once instead of waiting out its timer.
		if (data['coding_run'] && typeof jawnosCodingRunPushed === 'function') {
			jawnosCodingRunPushed(data['coding_run'], data['coding_conversation'], data);
		}
		// A fresh provider balance reading: the elected machine captured it into
		// the shared row. The Intelligence app's Cost pill is the window that shows
		// it, so it re-reads that one section in place when it is on screen.
		if (data['ai_balance_at'] && typeof intelligenceBalancePushed === 'function') {
			intelligenceBalancePushed(data['ai_balance_at']);
		}
		// A claim board relayed from the machine that holds the checkout: an open
		// IDE Claims pane refreshes in place at once instead of waiting for
		// its next poll.
		if (data['agent_claims'] && typeof ideClaimsPushed === 'function') {
			ideClaimsPushed(data['signature']);
		}
		// A new agent message (claim or team note, reply, ack/affirm/dismiss) was
		// broadcast for realtime delivery: refresh an open Claims pane at once
		// and let any page listener offer a notice.
		if (data['agent_message']) {
			if (typeof jawnosAgentMessagePushed === 'function') { jawnosAgentMessagePushed(data['agent_message']); }
			else if (typeof ideClaimsPushed === 'function') { ideClaimsPushed(''); }
		}
		// A live charm/Oracle review request opens the same evidence dialog in
		// every open Manager tab; the dialog itself posts feedback back.
		if (data['charm_review']) {
			$(document).trigger('charm:review', [data['charm_review']]);
		}
		// The reception's live transcript: the sentence being recognised, then the
		// finished line. Pushed on the phone's channel, so only the Phone pane
		// draws it; a pane that missed the push catches up from the status poll.
		if (data['type'] === 'sco_transcript' && typeof jawnPhoneTranscriptPushed === 'function') {
			jawnPhoneTranscriptPushed(data);
		}
		// The "Connect me" bridge's answer and candidates, on the same channel.
		if (data['type'] === 'sco_rtc' && typeof jawnScreenRtcPushed === 'function') {
			jawnScreenRtcPushed(data);
		}
		// A screening began or the line is free: every open window gets the
		// floating panel, so a call answered by the receptionist is visible on
		// the tablet and the laptop too, not only on the phone.
		if (data['type'] === 'sco_screen' && typeof jawnScreenPushed === 'function') {
			jawnScreenPushed(data);
		}
		// A machine wrote or dropped its roster for a desk: the switcher's
		// Remote windows pool takes it live instead of waiting for a house read.
		if (data['type'] === 'workspace_roster' && typeof window.jawnosWorkspaceRosterPushReceived === 'function') {
			window.jawnosWorkspaceRosterPushReceived(data);
		}
		// Every connect carries the tree's boot stamp. A new boot is the one
		// event that drops a media grant, so that - not the length of a socket
		// outage - is what re-fetches the open media windows. The first stamp of
		// a page load only records; a reconnect in the same boot re-lists nothing.
		if (data['boot']) {
			// A window that slept through the screening's start push asks again
			// on every connect: the boot stamp is what a reconnect carries.
			if (typeof jawnScreenPoll === 'function') { jawnScreenPoll(); }
			// The boot THIS page load first saw, kept for the whole load: the
			// update reload compares the tree's answer against it, so a restart
			// that happens while the tab waits is what it is watching for. Not
			// sessionStorage - a reloaded page must start a fresh record.
			if (!window.jawnosPageBoot) { window.jawnosPageBoot = data['boot']; }
			var boot = window.jawnosMediaBoot;
			window.jawnosMediaBoot = data['boot'];
			if (boot && boot !== data['boot'] && typeof jawnosMediaRefresh === 'function') {
				jawnosMediaRefresh(['gallery', 'music', 'folders', 'health']);
			}
		}
		// The Terminal toolbar names the machine its shell is running on, and a
		// connect or a dropped ssh link changes that without re-rendering anything.
		if (data['terminal_shell'] && typeof terminalShellStatus === 'function') {
			terminalShellStatus(data['terminal_shell']);
		}
		if (data['terminal_opened'] !== undefined && typeof terminalOpened === 'function') {
			terminalOpened(data);
		}
		// A frame with a uuid is delivered once: the ring remembers the last
		// few so a re-pushed message cannot fire twice. The key carries the
		// type and the whole frame, because an update or a seen mark reuses its
		// notification's uuid. The connection's own replies (connect,
		// stayingAlive) wear the connection uuid on every frame, so they are
		// never deduplicated.
		if (data.uuid && data['type'] != 'connect' && data['type'] != 'stayingAlive') {
			var seen_key = (data['type'] || '') + '|' + data.uuid + '|' + raw;
			var seenWs = $.grep(seenWsMessages, function(t) { return t.uuid == data.uuid && t.key == seen_key; });
			if (seenWs.length > 0) {
				return;
			}
			seenWsMessages.push({ uuid: data.uuid, key: seen_key });
			if (seenWsMessages.length > 10) {
				seenWsMessages.splice(0, seenWsMessages.length - 10);
			}
		}
		if (data['type'] == 'voice') {
			/* The companion is a feature, not shell: a generic event keeps
			   this file from naming its symbols. */
			try {
				document.dispatchEvent(new CustomEvent('jawnos:voice', { detail: data }));
			} catch (e) {}
		}
		else if (data['type'] == 'chat') {
			/* The native overlay asks for the Guide chat; the companion
			   feature owns the panel and opens it on this generic event. */
			try {
				document.dispatchEvent(new CustomEvent('jawnos:chat', { detail: data }));
			} catch (e) {}
		}
		else if (data['type'] == 'notification') {
			// Our own card, not the browser's Notification: the desktop showed
			// the browser's only sometimes, and it cannot be themed, searched or
			// reached from the taskbar.
			if (typeof jawnosNotice === 'function') {
				jawnosNotice({ key: data['uuid'], title: data['title'], message: data['message'], app: data['app'], icon: data['icon'], conversation: data['conversation'] });
			}
			if (typeof jawnosNotificationsTaskbarLoad === 'function') { jawnosNotificationsTaskbarLoad(); }
			if ($('#notifications').is(':visible')) {
				$('#notifications').prepend(data['html']);
				appointment_chron();
			}
		}
		else if (data['type'] == 'notification_update') {
			// The same notice with a new reading: replace the row in place by its
			// uuid rather than prepending a second one. Match by the attribute and
			// filter, not an escaped selector, because a uuid may carry any
			// printable character.
			var updateUuid = data['uuid'] ? String(data['uuid']) : '';
			var updateRow = updateUuid ? $('.notification').filter(function () {
				return $(this).attr('uuid') === updateUuid;
			}) : $();
			if (updateRow.length) {
				if (data['html']) {
					updateRow.first().replaceWith(data['html']);
				}
				else {
					updateRow.first().find('b').first().text(data['title'] || '');
				}
			}
			if (typeof jawnosNoticeUpdate === 'function') {
				jawnosNoticeUpdate(updateUuid, { title: data['title'], message: data['message'], app: data['app'], icon: data['icon'], conversation: data['conversation'] });
			}
			if (typeof jawnosNotificationsTaskbarLoad === 'function') { jawnosNotificationsTaskbarLoad(); }
		}
		else if (data['type'] == 'notification_seen') {
			// Another machine opened the list: the mark is the House's, so this
			// bell clears now instead of at the next status poll.
			if (typeof jawnosNotificationsTaskbarSeenPushed === 'function' && data['seen'] !== undefined) {
				jawnosNotificationsTaskbarSeenPushed(data['seen']);
			}
			// A coding question answered on another screen (or the phone): drop
			// the row here too, so this panel cannot offer a second answer.
			if (data['uuid'] && typeof jawnosNotificationsTaskbarDrop === 'function') {
				jawnosNotificationsTaskbarDrop(String(data['uuid']));
			}
		}
		else if (data['type'] == 'sound') {
			// The machine's chime, when it has no local player to fork it to.
			if (data['sound']) { jawnosSoundPlay(String(data['sound'])); }
		}
		else if (data['type'] == 'speech') {
			// piper's clip, rendered on the server and carried in the frame.
			jawnosSpeechPlay(data['audio'], data['mime']);
		}
		else if (data['type'] == 'speech_start') {
			jawnosSpeechStreamStart(data['rate']);
		}
		else if (data['type'] == 'speech_chunk') {
			jawnosSpeechStreamChunk(data['audio']);
		}
		else if (data['type'] == 'speech_end') {
			jawnosSpeechStreamEnd();
		}
		else if (data['type'] == 'speech_stop') {
			jawnosSpeechStop();
			try { document.dispatchEvent(new CustomEvent('jawnos:speech_stop')); } catch (e) { /* ignore */ }
		}
		else if (data['type'] == 'stayingAlive') {
			// The Controller is the Network app's tab now; keep whatever the
			// person was scrolled to while the beat redraws its rows.
			var controller = $('#controller').length ? $('#controller') : $('#network_app');
			var scrollT = controller.scrollTop();
			var scrollL = controller.scrollLeft();
			stayingAlive(data);
			controller.scrollTop(scrollT);
			controller.scrollLeft(scrollL);
		}
		if (typeof data['padlock_gate'] !== 'undefined') {
			// the gate was turned on/off somewhere: the padlock in the taskbar is
			// server-rendered, so every screen gets the change here instead of
			// waiting for a refresh to show or hide the lock button
			$('#lock_session').toggle(!!data['padlock_gate']);
		}
		if (data['crypto_payment_prompt']) {
			// A payment started on a device with no fingerprint asks this one; the
			// server sends the target device ids so an unenrolled tablet ignores it.
			if (typeof jawnosCryptoPaymentPrompt === 'function') {
				jawnosCryptoPaymentPrompt(data);
			}
		}
		if (data['padlock_key_clear']) {
			// the request was answered (or withdrawn) on another screen: close it
			// here too, but never a newer request than the one named
			if (typeof jawnPadlockPromptClear === 'function') {
				jawnPadlockPromptClear(data['request_id']);
			}
		}
		if (data['padlock_key_show']) {
			// An explicit request gets a fingerprint prompt in place; it never
			// moves this page. Anything else is a legacy announcement and is
			// ignored, so a lock cannot black out a phone that is in use.
			if (data['prompt'] && typeof jawnPadlockPrompt === 'function') {
				jawnPadlockPrompt(data['mode'], data['target'], data['request_id'], data['device_name'], data['source_device'], data['source_hostname'], data['house']);
			}
			else if (typeof jawnPadlockKeyShow === 'function') {
				jawnPadlockKeyShow(data['mode'], data['target'], data['show']);
			}
		}
		if (data['padlock_open']) {
			// another device may have answered an in-place prompt; dismiss it
			// before the target check below, which is about this device's own lock
			if (typeof jawnPadlockPromptDismiss === 'function') {
				jawnPadlockPromptDismiss(data['target']);
			}
			// the phone (or the paper code) turned it: drop the overlay without
			// waiting for the page to be reloaded, on the device it was meant for
			if (typeof jawnPadlockTargetMatches === 'function' && !jawnPadlockTargetMatches(data['target'])) {
				return;
			}
			if (window.jawnLockedPoller) { clearInterval(window.jawnLockedPoller); window.jawnLockedPoller = null; }
			$('body > .padlock_screensaver').remove();
			$('#padlock_frame').html('').hide();
			$('#everything').show();
			if (!document.getElementById('everything')) { window.location.reload(); }
		}
		if ( data['padlock'] ) {
			if (typeof jawnPadlockTargetMatches === 'function' && !jawnPadlockTargetMatches(data['target'])) {
				return;
			}
			var myDevice = localStorage.getItem('device_uuid') || '';
			if (data['unlocked'] && myDevice && data['unlocked'].indexOf(myDevice) >= 0) {
				return;
			}
			var height = numeral($(window).height()).format('0.00');
			var width = numeral($(window).width()).format('0.00');
			if ($('#everything').is(':visible')) {
				var pf = $('#padlock_frame');
				pf.html(data['padlock']);


				// the black backdrop the locked page uses, not a per-lock colour:
				// a lock turned from the taskbar and one met on a refresh must look
				// the same
				pf.css({'position': 'fixed','z-index': 60000, 'background-color': '#101010' }).show();
			}
			else {
				$('#padlock_frame').css({'background-color': '#101010' }).show();
				$('#padlock_taunts').text(data['taunts']).css({ 'position':'fixed','max-width': width + 'px', 'width':'100%', 'height': '40%', 'left': '0px', 'top': '1%', 'text-align': 'centre', 'width': '120%'});
			}
			$('#everything').hide();
			// The overlay HTML is rendered by whichever screen locked. Its
			// fingerprint button (and whether this device has an enrolled one) is
			// this device's own fact, so correct it from padlock_state now.
			if (typeof jawnPadlockKeyCheck === 'function') { jawnPadlockKeyCheck(true); }

		//	websocketStop();
		}
		else if ( data['console'] ) {
			if (data['view'] == 'errors') {
				if (typeof terminalAppendError === 'function') { terminalAppendError(data); }
				else {
					var tv = $('#terminal_error_view');
					tv.append('<span class="terminal_error" style="color:blue;"><b>' + syncEscape(data['whoami']) + '@' + syncEscape(data['hostname']) + ':</b></span> ' + syncEscape(data['console']['code']) + ' ' + syncEscape(data['console']['msg']) + '<br>');
					tv.scrollTop(tv.height() * 4000);
				}
			}
			else if (data['view'] == 'log') {
				if (typeof terminalAppendLog === 'function') { terminalAppendLog(data); }
				else {
					var tv = $('#terminal_log_view');
					tv.append('<span class="terminal_log" style="color:blue;"><b>' + syncEscape(data['whoami']) + '@' + syncEscape(data['hostname']) + ':</b></span> ' + syncEscape(data['console']['msg']) + '<br>');
					tv.scrollTop(tv.height() * 4000);
				}
			}
			else {
				// The console channel carries a command object, not source. The
				// router runs a named command and refuses anything else; see
				// public/js/chunks/console_router.js. The router is a swappable chunk,
				// mounted on the first command. The echoed entry is escaped so a
				// command name cannot inject markup, and a bad instruction must not
				// kill the socket.
				wsConsoleRun(data['console']);
				var shown = (typeof data['console'] === 'object' && data['console'])
					? (data['console']['cmd'] || '') : data['console'];
				var tv = $('#terminal_view .terminal_entries');
				tv.append('<div class="terminal_entry terminal_entry_command"><div class="terminal_entry_head"><span style="color:blue;"><b>' + syncEscape(data['whoami']) + '@' + syncEscape(data['hostname']) + ':</b></span></div><div class="terminal_entry_msg">' + syncEscape(shown) + '</div></div>');
				tv.scrollTop(tv.height() * 4000);
				appointment_chron()
			}
		}
		else if (data['terminal']) {
			console.log(data);
			if (typeof terminalDataReceiver === 'function') { terminalDataReceiver(data); }
		}
		else if ( data['land_queue_progress'] || data['land_queue'] ) {
			if ( data['land_queue_progress'] && typeof landQueueProgress === 'function' ) {
				landQueueProgress(data['land_queue_progress']);
			}
			if ( data['land_queue'] && typeof landQueueNudge === 'function' ) { landQueueNudge(); }
		}
		else if ( data['utility_controller'] ) {
			
			if (!$(document.activeElement).is('.utility_controller') && $('#utility_controls').is(':visible')) {
				utilityControllerReloader();
			}
		}
		else if ( data['type'] == 'command' ) {
			if (data['return']) {
				// A command's output is the shell's bytes, not markup. Escape every
				// field first, then turn the escaped newlines into breaks.
				var returned = syncEscape(data['return']).replace(/(?:\r\n|\r|\n)/g, '<br>');
				var tv = $('#terminal_view');
				tv.append('<span style="color:red;"><b>' + syncEscape(data['whoami']) + '@' + syncEscape(data['hostname']) + ':</b></span> ' + syncEscape(data['command']) + '<br>' + returned + '<br>');
				tv.scrollTop(tv.height() * 4000);
			}
		}
		else if ( data['type'] == 'append' ) {
			var s = $(data['selector']);
			var current_height = s.height();
			s.append(data['content']);
			var new_height = s.height();
		//	s.scrollTop(s.height() + current_height);
		}
		else if ( data['type'] == 'replaceWith' ) {
			var s = $(data['selector']);
			s.replaceWith($(data['content']).clone());
			appointment_chron()
		}
		else if ( data['type'] == 'mailbox_message' ) {
			var s = $(data['selector']);
			s.replaceWith($(data['content']).clone());
			// the decrypted envelope is rendered for the shared Mailbox markup; a
			// Chat window needs it re-dressed as bubbles, exactly like a live one
			if (typeof chatDressMessages === 'function') { chatDressMessages(); }
			appointment_chron()
			mailScrollBottom();
			// a thread that is still filling in (the first open after a worker
			// start decrypts in a batch) stays pinned to its newest message
			if (typeof chatAutoScrollUntil !== 'undefined' && Date.now() < chatAutoScrollUntil && typeof chatScrollBottom === 'function') { chatScrollBottom(); }
		}
		else if ( data['type'] == 'mail_arrival' ) {
			// a letter the server accepted: the start menu's envelope rings until
			// the mailbox is opened
			if (typeof mailArrival == 'function') { mailArrival(data); }
		}
		else if ( data['type'] == 'ticket_request_arrival' ) {
			// a ticket request the server queued: the start menu's Tickets icon
			// rings until the box office is opened
			if (typeof ticketArrival == 'function') { ticketArrival(data); }
		}
		else if ( data['type'] == 'html' ) {
			var s = $(data['selector']);
			s.html(data['content']);
			appointment_chron();
		}
		else if ( data['alert'] ) {

			if ((!$('#alert').attr('uuid') || $('#alert').attr('uuid') == data['uuid']) && !$('#alert').is('[hidden]')) {
				jawnosAlert(data['alert'], { uuid: data['uuid'] });
			}
			$('#alert').attr('uuid', data['uuid']);
			if (data['close'] == 'yes') { 
				jawnosAlertClose();

				$('#alert').attr('uuid', undefined);
				$('#alert').attr('hidden', undefined);
			}
		}
		else if ( data['red'] ) {
			clearTimeout(dotTimeout['red']);
			$('#red_dot').show();
			var rinfo = $('#red_dot').find('.dot_info');
			rinfo.html(data['red']);
			if (data['close'] == 'yes') {
				$('#red_dot').hide();
				rinfo.hide();
			}
			dotTimeout['red'] = setTimeout(function() { $('#red_dot').hide(); rinfo.hide(); }, 10000);
		}
		else if ( data['yellow'] ) {
			clearTimeout(dotTimeout['yellow']);
			var info = $('#yellow_dot').find('.dot_info');
			// The panel is painted with the syncing peer's colour, so its text
			// cannot trust the theme ink (a dark theme's near-white ink vanished
			// on a yellow or white panel). Below the contrast threshold it takes
			// the theme's light ink; on a light surface it is black.
			var panel_bg = data['colour'] || 'white';
			var panel_ink = (typeof jawnosSurfaceInk == 'function') ? jawnosSurfaceInk(panel_bg) : '#000000';
			info.css({ 'background-color': panel_bg, 'color': panel_ink });
			// 'close' ends a sync; keep the last real message instead of
			// painting the word "close" into the panel.
			if (data['yellow'] !== 'close') {
				yellowCurrent = data['yellow'];
				// Keep the dot's current OfflineState (synced/offline/pending/conflict)
				// in step with the badge the server painted into the message.
				var offline_state = syncOfflineStateCode(yellowCurrent);
				if (offline_state) { $('#yellow_dot').attr('data-offline-state', offline_state); }
			}
			yellowDone = (data['close'] == 'yes');
			var incoming = data['state'] || (yellowDone ? 'done' : 'running');
			if (incoming === 'running' && (!yellowJob || data['progress'] === 0 || data['progress'] === -1)) {
				yellowSteps = [];
				yellowHistoryHtml = '';
			}
			setYellowProgress((data['progress'] === undefined ? -1 : data['progress']), incoming);
			ensureYellowRing();
			$('#yellow_dot').show();
			if (yellowPinned) {
				// The person opened the panel: it stays until they click the dot.
				renderYellowPanel(yellowDone);
				if (incoming === 'running') { startYellowPoll(); }
				else { stopYellowPoll(); }
			}
			else {
				info.removeClass('sync_expanded');
				info.html(yellowCurrent);
				// The normal yellow lifetime: 20 s, even for the final 'close', so
				// there is time to open it and read the last result.
				dotTimeout['yellow'] = setTimeout(function() { $('#yellow_dot').hide(); info.hide(); }, 20000);
			}
		}
		else if ( data['green'] ) {
			clearTimeout(dotTimeout['green']);
			$('#green_dot').show();
			var ginfo = $('#green_dot').find('.dot_info');
			ginfo.html(data['green']);
			if (data['close'] == 'yes') {
				$('#green_dot').hide();
				ginfo.hide();
			}
			dotTimeout['green'] = setTimeout(function() { $('#green_dot').hide(); ginfo.hide(); }, 10000);
		}
		else if (data['id']) {
			$('#' + data['id']).html(data['html']);
		}
		else if (data['textAreaMagic']) {
			var d = data['textAreaMagic'];
			var ta = $('#' + d.id);
			if (d.plain) {
				// a plain field (the compose subject) takes the words back as
				// text: there are no spans for it to wear
				ta.val(d.text);
				ta.trigger('change');
			}
			else {
				ta.html(d.text);
				// whatever reads the hidden textarea behind the editor keeps up with
				// what was eaten
				var source = $('#' + ta.attr('source_id'));
				if (source.length) { source.val(ta.text()); }
				// and whatever saves on change hears about the eaten words too
				ta.trigger('change');
				// the server names the spans it wrote, so the caret can be put after
				// the last of them instead of guessing where the word used to be
				if (d.token) {
					var eaten = ta.find('span[te_token="' + d.token + '"]').last()[0];
					if (eaten) {
						var range = document.createRange();
						range.setStartAfter(eaten);
						range.collapse(true);
						var sel = window.getSelection();
						ta.focus();
						sel.removeAllRanges();
						sel.addRange(range);
					}
				}
			}
		}
		if (data['appts']) {

			var remote_appts = JSON.parse(data['appts']);

			var dappts = remote_appts['appts'];
			appts = { ...appts, ...dappts };
			// A relay or merge replaced the rows this view was drawn from. The
			// cached window picture for each of them is out of date, and the view
			// itself has to be redrawn from the house rather than trusted as it is.
			for (var merged_app in dappts) {
				if (!dappts.hasOwnProperty(merged_app)) { continue; }
				if (typeof jawnosWindowsPreviewStale == 'function') { jawnosWindowsPreviewStale(merged_app); }
			}
			if (typeof calculator == 'function') {
				clearTimeout(jawnosApptsMergeTimer);
				jawnosApptsMergeTimer = setTimeout(calculator, 250);
			}
		}


		if (data['type'] == 'remote_input_result' && typeof jawnosRemoteInputResult == 'function') {
			jawnosRemoteInputResult(data);
		}

		if (data['type'] == 'remote_control') {
			if (data['value'] && data['value'] != '') {
				if (data['control'] == 'progress_bar') {
					var seek_to = data['value'] * tree.sound.duration;
					tree.sound.currentTime = seek_to;
				}
				else if (data['control'] == 'volume_control') {
					// the bar now follows the machine's mixer when one is exposed, so
					// the remote control moves the same channel a person would
					var set_volume = (typeof musicVolumeSetLocal == 'function') ? musicVolumeSetLocal : musicVolumeSet;
					if (typeof set_volume == 'function') {
						set_volume(parseFloat(data['value']) || 0);
					}
					else {
						master_volume = parseFloat(data['value']) || 0;
						$('#music_volume').val(master_volume);
						musicVolumeApply();
						updateMusicMuteIcon();
					}
				}
				else {
					$('#' + data['control']).val(data['value']);
				}							
			}
			else {
				$('#' + data['control']).trigger('click');
			}
		}

		if ( data['type'] == 'connect' ) {
			if (data['app'] == 'server' && typeof jawnPadlockKeyCheck === 'function') { jawnPadlockKeyCheck(); }
		//	appointmentDetailsUpdater(app);
		}
		else if (data['window']) {
			windowMaker(data['window']);
			appointment_chron();
		}
		else if ( data['type'] == 'header' ) {
			var header_stamp = jawnosHeaderApply(data['app'], data['header'], data['timestamp']);
			var blci = $('.budget_current_information[app="' + data['app'] + '"]');
			var circumstance = blci.attr('circumstance');
			if (circumstance && blci.is(':visible')) {
				if (typeof budgetLight === 'function') { budgetLight(data['app'],circumstance,'open'); }
			}
			// The header is a written appointment: the app's next press should show
			// the new state, not the picture taken before it.
			if (typeof jawnosWindowsPreviewStale == 'function') { jawnosWindowsPreviewStale(data['app'], header_stamp); }
		}
		else if ( data['type'] == 'resync' ) {
			// The catch-up for a socket that was away: every open window's current
			// appointment header, in one frame. A start or stop that happened while
			// the link slept is painted here, without a reload.
			$.each(data['headers'] || {}, function (app, html) {
				var caught_up_stamp = jawnosHeaderApply(app, html, data['timestamp']);
				if (typeof jawnosWindowsPreviewStale == 'function') { jawnosWindowsPreviewStale(app, caught_up_stamp); }
			});
		}
		else if ( data['type'] == 'budget' ) {
			var blci = $('.budget_current_information[app="' + data['app'] + '"]');
			var circumstance = blci.attr('circumstance');
			$('.budget_light[app="' + data['app'] + '"][circumstance="' + data['budget']['circumstance'] + '"]').css({ 'background-color': data['budget']['colour'] });
			if (circumstance && blci.is(':visible')) {
				if (typeof budgetLight === 'function') { budgetLight(data['app'],circumstance,'open'); }
			}
			appointment_chron()
		}
		else if ( data['type'] == 'budget_changed' ) {
			// Budget data moved underneath an open Accounting window (a recorded,
			// edited, deleted or reconciled transaction, a payable, or a sync from
			// another machine). The app redraws its own open windows in place.
			if (typeof budgetLiveRefresh === 'function') { budgetLiveRefresh(); }
		}
		else if ( data['type'] == 'clothesline' ) {
			// The press's reply no longer waits for the re-hang; the new line is
			// pushed when the fork finishes. Take it through the settle: a press
			// and the machines that synced it can each push, and the rail must
			// not move twice under the finger.
			if (typeof clotheslineHeadApply === 'function') {
				clotheslineHeadApply(data['clothesline'] || []);
			}
			else if (typeof clotheslineHanger === 'function') {
				if (typeof clotheslineEnabled != 'undefined' && typeof clothesLineBaseHeight != 'undefined') {
					clothesLineHeight = (clotheslineEnabled && (data['clothesline'] || []).length) ? clothesLineBaseHeight : 0;
				}
				clotheslineHanger(data['clothesline'] || []);
				if (typeof deskPosition === 'function') { deskPosition(); }
			}
			// a new line may name an app this desk never had a picture of
			if (typeof jawnosWindowsPrefetchStart == 'function') { jawnosWindowsPrefetchStart(); }
		}
		else if (data['type'] == 'transmitter') {
			var timestamp = Date.now();
			//tree.sound.currentTime = numeral(data['seek']).value() + ((timestamp - data['timestamp']) / 1000);
			if (mao['me'] == 'on') {
				tree.sound.volume = master_volume;
			}
		}
		else if (data['command'] == 'mouse') {
			var i = $('#mouse_pointer');
			if (!i.is(':visible')) {
				i.show();
				var w = $(window).width() / 2;
				var h = $(window).height() / 2;
				i.offset({ 'left': w, 'top': h });
			}
			var inc = 14;
			var offset = i.offset();
			if (data['movement'] == 'left') {
				var mov = offset['left'] - inc;
				i.offset({ 'left': mov });
			}
			else if (data['movement'] == 'right') {
				var mov = offset['left'] + inc;
				i.offset({ 'left': mov });
			}
			else if (data['movement'] == 'up') {
				var mov = offset['top'] - inc;
				i.offset({ 'top': mov });
			}
			else if (data['movement'] == 'down') {
				var mov = offset['top'] + inc;
				i.offset({ 'top': mov });
			}
			else if (data['movement'] == 'button') {
				var elements = document.elementsFromPoint(offset['left'], offset['top']);
				var top_now = 0;
				var trigger_element;
				$.each(elements, function(n,val) {
					var z = $(val).css('z-index');
					if (Number(z) > top_now && $(val).attr('id') != 'mouse_pointer') {
						trigger_element = val;
						top_now = $(val).css('z-index');
					}
				});
				$(trigger_element).trigger('click');
			}
		}
		else if (data['command'] == 'touch') {
			var i = $('#mouse_pointer');
			if (!i.is(':visible')) {
				i.show();
				var w = $(window).width() / 2;
				var h = $(window).height() / 2;
				i.offset({ 'left': w, 'top': h });
			}
			var resolution_x = data['resolution_x'];
			var resolution_y = data['resolution_y'];
			var x = data['y'];
			var y = resolution_y - data['x'];
			var screen_x = $(window).width();
			var screen_y = $(window).height();
			x = (screen_x / resolution_x) * x;
			y = (screen_y / resolution_y) * y;
			$('#mouse_pointer').offset({ 'top': y, 'left': x });
		}
		else if (data['type'] == 'move') {
			var allowed = 1;
			var attributes = '';
			var classList = '';
			$.each(data['attributes'], function(i,v) {
				attributes += '[' + v['attr'] + '="' + v['value'] + '"]';
			});
			$.each(data['classList'], function(i,v) {
				classList += '.' + v;
				$.each(forbidden, function(ie,ve) {
					if (v == ve ) {
						allowed = 0;
					}
				});
			});
			$.each(data['scrolls'], function(i,v) {
				var dom = $('.wind[app="' + data['app'] + '"]').find( v.classList );
				 	
				dom.scrollTop(v.scrollTop);
			});
			if (allowed == 1) {
				$(classList + attributes).trigger(data['movement']);
				$(classList + attributes).val(data['value']);
			}
		}
	}
}

// The pulse a heartbeat paints: one timeout per app settles the scale back. A
// 200ms interval used to do this (and prune) for every app, forever - five DOM
// passes a second just to animate a dot.

// ---- the manager's padlock poll and in-place prompts -----------------------
// This is the manager half of the padlock: the page with a taskbar polls the
// house for a pending unlock request and shows the in-place confirmation. It is
// a swappable classic chunk (public/js/chunks/), not part of universal.js,
// because every other page does not need it - and the standalone locked page
// owns its own single 5 s poll in templates/locked_screen/script.html.ep, so it
// must never load this poll. A change here lands as a `chunks` swap on a live
// manager, never a js reload.
//
// The functions stay at top level so the websocket handler can reach them by
// name (through a %manager_app_entry stub until the chunk mounts); only the
// bindings belong to mount. Every timer and listener binds through the host's
// tracked ctx, so a swap tears the old ones down before the new script runs.
//
// The confirm/sign primitives (jawnPadlockConfirm, jawnPadlockSignOpen, the
// prompt text and the unlock label) stay in universal/06_biometric_unlock.js:
// the locked page and the in-app padlocks use them too. This file calls them as
// globals.

// A message with no target is the house-wide timeout lock; a target names the
// one device that was locked from its own taskbar.
function jawnPadlockTargetMatches(target) {
	if (!target) { return true; }
	return jawnDeviceUuid() === target;
}

function jawnPadlockKeyShow(mode, target, show) {
	if ((location.pathname || '') == '/manager/security/padlock_key') { return; }
	// A legacy announcement (an older peer saying "this screen locked") is
	// ignored. Only an explicit request carries prompt=1 and is handled in
	// place by websocket.js; a lock must never raise an unsolicited prompt or
	// move the page.
}

// A device that was asleep, or that joined after the button was pressed, gets
// the pending request on its next socket connect (or when it wakes). It is
// shown in place, never by opening the unlock page.
var jawnPadlockCheckedAt = 0;
function jawnPadlockKeyCheck(force) {
	if ((location.pathname || '') == '/manager/security/padlock_key') { return; }
	// One poller per page. The standalone locked page has no websocket and no
	// taskbar, and owns its own 5 s poll in templates/locked_screen/script.html.ep;
	// the taskbar guard keeps this helper off it. A manager page wearing the
	// injected lock overlay still has its taskbar, so it keeps polling and
	// reloads to the standalone locked page, whose script carries this page's
	// own CSP nonce (the websocket-injected HTML was rendered with another
	// session's nonce and its inline script is blocked by the browser).
	if (!document.getElementById('taskbar')) { return; }
	var now = Date.now();
	if (!force && now - jawnPadlockCheckedAt < 5000) { return; }
	jawnPadlockCheckedAt = now;
	$.getJSON('/manager/security/padlock_state', { device_uuid: jawnDeviceUuid() }, function(s) {
		if (!s || !s.ok) { return; }
		// The server can identify this page even when its localStorage lost the
		// uuid (a webview wake, or a ticket that signed in without one). Keep the
		// two in step so every later sign/open request names the same device.
		if (s.device && /^[A-Za-z0-9]{8,64}$/.test(s.device)) {
			jawnDeviceUuidSave(s.device);
			window.jawnLockedDevice = s.device;
		}
		// the lock overlay may be shared HTML; this device's own enrollment is
		// what decides whether its fingerprint button belongs on it
		var bio = document.getElementById('locked_biometric');
		if (bio && typeof s.biometric_enrolled !== 'undefined') {
			if (s.biometric_enrolled) {
				bio.setAttribute('data-enrolled', '1');
				bio.style.display = '';
			}
			else {
				bio.style.display = 'none';
			}
		}
		// A manager page that the server says is locked must not keep its live
		// DOM under an overlay: a browser Back could restore it without asking.
		// Reload once, so the gate answers with the standalone locked page (no
		// unlocked windows behind it, and no history entry to step back into).
		if (s.locked && document.getElementById('taskbar')) {
			var last = 0;
			try { last = parseInt(sessionStorage.getItem('jawn_padlock_reload') || '0', 10) || 0; } catch (e) { last = 0; }
			if (!last || Date.now() - last > 8000) {
				try { sessionStorage.setItem('jawn_padlock_reload', String(Date.now())); } catch (e) {}
				location.reload();
				return;
			}
		}
		var r = s.request;
		if (r && r.id && typeof jawnPadlockPrompt === 'function') {
			jawnPadlockPrompt(r.mode || 'locker', r.target || '', r.id, r.device_name || '', r.source_device || '', r.source_hostname || '', r.house);
		}
		else if (!r && jawnPadlockPromptOpen && !jawnPadlockPromptBusy && typeof jawnPadlockPromptDismiss === 'function') {
			// answered or withdrawn elsewhere: this screen must not keep asking
			jawnPadlockPromptDismiss();
		}
	});
}

// The in-place confirmation. It is deliberately a small overlay: the device
// keeps its page, its scroll position and its history entry. A success opens
// the screen named in the request; this device is unchanged.
var jawnPadlockPromptOpen = false;
var jawnPadlockPromptTarget = '';
var jawnPadlockPromptId = '';
var jawnPadlockPromptBusy = false;
var jawnPadlockPromptSeen = {};

function jawnPadlockPromptDismiss(target) {
	if (typeof target !== 'undefined' && target !== '' && target !== jawnPadlockPromptTarget) { return; }
	var box = document.getElementById('jawn_padlock_prompt');
	if (box && box.parentNode) { box.parentNode.removeChild(box); }
	jawnPadlockPromptOpen = false;
	jawnPadlockPromptTarget = '';
	jawnPadlockPromptId = '';
	jawnPadlockPromptBusy = false;
}

// The request that was answered or withdrawn is gone everywhere: close the
// prompt only if it is that request, never a newer one.
function jawnPadlockPromptClear(requestId) {
	if (requestId && requestId !== jawnPadlockPromptId) { return; }
	jawnPadlockPromptDismiss();
}

// This device asked for the unlock (it is the request's source) and it has
// its own fingerprint reader: answer here through the OS prompt instead of
// waiting for another device to pick the request up. Once per request; a
// device with no reader here leaves the request for the other devices, whose
// in-place prompt below is unchanged.
var jawnPadlockLocalBusy = false;

function jawnPadlockPromptLocal(mode, target, requestId, deviceName, sourceHost, house) {
	if (jawnPadlockLocalBusy) { return; }
	if (typeof jawnosLocalBiometricHere !== 'function' || !jawnosLocalBiometricHere()) { return; }
	var key = requestId || ('request:' + (mode || 'locker') + ':' + (target || 'house'));
	if (jawnPadlockPromptSeen[key]) { return; }
	jawnPadlockPromptSeen[key] = 1;
	// A visible padlock frame for this mode already owns the local prompt:
	// its auto-click (06_biometric_unlock.js) sends the same request to the
	// OS. Answering here too showed two Authenticate prompts for one unlock.
	var frame = $('.padlock_frame').filter(function () {
		return $(this).attr('mode') === (mode || 'locker') && $(this).is(':visible')
			&& $(this).find('.padlock_biometric').length;
	}).first();
	if (frame.length) { return; }
	jawnPadlockLocalBusy = true;
	mode = mode || 'locker';
	house = (typeof house === 'undefined') ? !target : !!house;
	var unlockLabel = jawnPadlockUnlockLabel(mode, house, deviceName, sourceHost);
	var opened;
	if (mode === 'go') {
		if (window.JawnBiometricKey && typeof jawnosBiometricGo === 'function') {
			opened = jawnosBiometricGo(requestId, deviceName, function () {});
		}
		else {
			opened = jawnPadlockConfirm(jawnPadlockPromptText('Approve Go to {0}', deviceName || jawnPadlockPromptText('another machine'))).then(function (ok) {
				if (!ok) { throw { error: 'cancelled' }; }
				return jawnGoSignApproval(requestId, function () {});
			});
		}
	}
	else if (window.JawnBiometricKey && typeof jawnosBiometricUnlock === 'function') {
		opened = jawnosBiometricUnlock(mode, target, function () {}, null, house, sourceHost, deviceName).catch(function (err) {
			var e = (err && err.error) || '';
			if (e !== 'unavailable' && e !== 'no key' && e !== 'invalidated') { throw err; }
			return jawnPadlockConfirm(unlockLabel).then(function (ok) {
				if (!ok) { throw { error: 'cancelled' }; }
				return jawnPadlockSignOpen(mode, target, function () {}, house);
			});
		});
	}
	else {
		opened = jawnPadlockConfirm(unlockLabel).then(function (ok) {
			if (!ok) { throw { error: 'cancelled' }; }
			return jawnPadlockSignOpen(mode, target, function () {}, house);
		});
	}
	opened.then(function (res) {
		if (res && res.unlock && typeof jawnosMediaApplyToken === 'function') {
			jawnosMediaApplyToken(mode, res.unlock, res.target);
		}
	}, function () {}).then(function () { jawnPadlockLocalBusy = false; });
}

function jawnPadlockPrompt(mode, target, requestId, deviceName, sourceDevice, sourceHost, house) {
	if ((location.pathname || '') == '/manager/security/padlock_key') { return; }
	if (!document.getElementById('taskbar') && !document.getElementById('locked_screen')) { return; }
	// A screen that is locked is not an approval terminal. It may show its own
	// fingerprint button and its own unlock request, but it must not be asked to
	// confirm for another screen; an unlocked device will pick the request up.
	var lockLayer = document.getElementById('locked_screen');
	if (lockLayer && (lockLayer.offsetWidth || lockLayer.offsetHeight || lockLayer.getClientRects().length)) { return; }
	// The screen that pressed Go already shows its own approval dialog; it is
	// never asked again through the padlock prompt while that dialog is up.
	if (mode === 'go' && document.getElementById('jawnos_go_prompt')) { return; }
	var mine = jawnDeviceUuid();
	if (!mine) { return; }
	// the locked screen is not asked to sign itself open. The screen that
	// pressed Unlock is not asked to confirm its own request on another
	// device either: when it has a reader of its own, it answers here
	// through the OS prompt at once instead of waiting for a peer.
	if (sourceDevice && sourceDevice === mine) {
		jawnPadlockPromptLocal(mode, target, requestId, deviceName, sourceHost, house);
		return;
	}
	if (target && target === mine) { return; }
	if (jawnPadlockPromptOpen) { return; }
	var key = requestId || ('request:' + (mode || 'locker') + ':' + (target || 'house'));
	if (jawnPadlockPromptSeen[key]) { return; }
	jawnPadlockPromptSeen[key] = 1;
	jawnPadlockPromptOpen = true;
	jawnPadlockPromptTarget = target || '';
	jawnPadlockPromptId = requestId || '';
	jawnPadlockPromptBusy = false;
	mode = mode || 'locker';
	house = (typeof house === 'undefined') ? !target : !!house;
	var is_go = (mode === 'go');
	var contextLabel = is_go ? jawnPadlockPromptText('Go') : jawnPadlockContext(mode);
	var unlockLabel = is_go
		? jawnPadlockPromptText('Approve Go to {0}', deviceName || jawnPadlockPromptText('another machine'))
		: jawnPadlockUnlockLabel(mode, house, deviceName, sourceHost);

	var box = document.createElement('div');
	box.id = 'jawn_padlock_prompt';
	box.setAttribute('role', 'dialog');
	box.setAttribute('aria-modal', 'true');
	box.style.cssText = 'position:fixed;z-index:71000;left:50%;top:50%;transform:translate(-50%,-50%);width:min(92vw,360px);background:#161616;color:#f4f4f4;border:1px solid #444;border-radius:14px;padding:18px;box-shadow:0 12px 40px rgba(0,0,0,.55);font-family:sans-serif;text-align:center;';
	var title = document.createElement('div');
	title.style.cssText = 'font-size:19px;line-height:1.35;margin-bottom:6px;';
	title.textContent = is_go
		? jawnPadlockPromptText('Approve Go to {0}?', deviceName || jawnPadlockPromptText('another machine'))
		: (house ? jawnPadlockPromptText('Unlock the house?')
			: (deviceName ? jawnPadlockPromptText('Unlock {0}?', deviceName) : jawnPadlockPromptText('Unlock the locked screen?')));
	var note = document.createElement('div');
	note.style.cssText = 'font-size:14px;color:#bbb;margin-bottom:14px;min-height:18px;';
	note.textContent = is_go
		? ((sourceHost ? jawnPadlockPromptText('Requested by {0}', sourceHost) : jawnPadlockPromptText('Requested by another machine'))
			+ '. ' + jawnPadlockPromptText('Confirm with your fingerprint to open that machine.'))
		: ((sourceHost ? jawnPadlockPromptText('Requested by {0}', sourceHost) : jawnPadlockPromptText('Requested by another machine'))
			+ ' · ' + contextLabel + '. ' + jawnPadlockPromptText('Confirm with your fingerprint to open it.'));
	var go = document.createElement('button');
	go.type = 'button';
	var have_print = !!(window.JawnBiometricKey
		|| typeof window.jawnos_local_fingerprint === 'undefined'
		|| window.jawnos_local_fingerprint !== 0);
	go.textContent = is_go
		? jawnPadlockPromptText('Approve with fingerprint')
		: (have_print ? jawnPadlockPromptText('Unlock with fingerprint') : jawnPadlockPromptText('Approve on this device'));
	go.style.cssText = 'font-size:15px;padding:10px 16px;border-radius:9px;border:1px solid #2b6;background:#2b6;color:#08110a;font-weight:bold;cursor:var(--jawnos-cursor-pointer, pointer);margin:0 4px 8px 4px;';
	var no = document.createElement('button');
	no.type = 'button';
	no.textContent = jawnPadlockPromptText('Not now');
	no.style.cssText = 'font-size:15px;padding:10px 16px;border-radius:9px;border:1px solid #555;background:#222;color:#f4f4f4;cursor:var(--jawnos-cursor-pointer, pointer);margin:0 4px 8px 4px;';
	box.appendChild(title);
	box.appendChild(note);
	box.appendChild(go);
	box.appendChild(no);
	document.body.appendChild(box);

	no.onclick = function () {
		// withdraw it: the other screens must stop asking too
		$.post('/manager/security/padlock_request_cancel', { request_id: jawnPadlockPromptId }, function() {}, 'json');
		jawnPadlockPromptDismiss();
	};
	go.onclick = function () {
		jawnPadlockPromptBusy = true;
		go.disabled = true;
		no.disabled = true;
		note.textContent = jawnPadlockPromptText('Authenticate to continue...');
		// On the Android app the Keystore key is a real factor: the OS prompt is
		// what releases it, and its signature opens the target screen. A browser
		// (or an app with no enrolled key) falls back to the local confirm and
		// the device's pairing signature.
		var opened;
		if (is_go) {
			// A Go approval is its own signature: it names the request, not a
			// screen, and the server hands it to the machine that pressed Go.
			if (window.JawnBiometricKey && typeof jawnosBiometricGo === 'function') {
				opened = jawnosBiometricGo(requestId, deviceName, function (t) { note.textContent = t; });
			}
			else {
				opened = jawnPadlockConfirm(unlockLabel).then(function (ok) {
					if (!ok) { throw { error: 'cancelled' }; }
					note.textContent = jawnPadlockPromptText('Approving...');
					return jawnGoSignApproval(requestId, note);
				});
			}
		}
		else if (window.JawnBiometricKey && typeof jawnosBiometricUnlock === 'function') {
			opened = jawnosBiometricUnlock(mode, target, function (t) { note.textContent = t; }, box, house, sourceHost, deviceName).catch(function (err) {
				var e = (err && err.error) || '';
				if (e !== 'unavailable' && e !== 'no key' && e !== 'invalidated') { throw err; }
				return jawnPadlockConfirm(unlockLabel).then(function (ok) {
					if (!ok) { throw { error: 'cancelled' }; }
					note.textContent = jawnPadlockPromptText('Unlocking...');
					return jawnPadlockSignOpen(mode, target, note, house);
				});
			});
		}
		else {
			opened = jawnPadlockConfirm(unlockLabel).then(function (ok) {
				if (!ok) { throw { error: 'cancelled' }; }
				note.textContent = jawnPadlockPromptText('Unlocking...');
				return jawnPadlockSignOpen(mode, target, note, house);
			});
		}
		opened.then(function (res) {
			// an "already" answer with relayed=1 means this machine did not hold
			// the row; the peer that does was just told to open it
			note.textContent = is_go
				? jawnPadlockPromptText('Approved.')
				: ((res && res.already && !res.relayed) ? jawnPadlockPromptText('That screen was already open.') : jawnPadlockPromptText('Unlocked.'));
			setTimeout(function () { jawnPadlockPromptDismiss(); }, 1200);
		}).catch(function (err) {
			if (err && err.error === 'cancelled') { jawnPadlockPromptDismiss(); return; }
			jawnPadlockPromptBusy = false;
			note.textContent = (typeof jawnosBiometricError === 'function') ? jawnosBiometricError(err) : jawnPadlockPromptText('That did not work. Try again.');
			go.disabled = false;
			no.disabled = false;
		});
	};
}

// A payment started on a device with no fingerprint (a laptop, or a tablet with
// only a PIN) is approved here, on a device whose Keystore key is behind a
// fingerprint prompt. The signed statement names the request, and the house
// binds that approval to the payment's digest.
function jawnosCryptoPaymentPrompt(data) {
	if (!data || !data.request_id) { return; }
	if (!window.JawnBiometricKey || typeof jawnosBiometricKeyCall !== 'function') { return; }
	var mine = jawnDeviceUuid();
	if (!mine) { return; }
	if (data.source_device && data.source_device === mine) { return; }
	if (data.targets && data.targets.length && data.targets.indexOf(mine) < 0) { return; }
	var lockLayer = document.getElementById('locked_screen');
	if (lockLayer && (lockLayer.offsetWidth || lockLayer.offsetHeight || lockLayer.getClientRects().length)) { return; }
	if (document.getElementById('jawn_crypto_pay_prompt')) { return; }

	var box = document.createElement('div');
	box.id = 'jawn_crypto_pay_prompt';
	box.setAttribute('role', 'dialog');
	box.setAttribute('aria-modal', 'true');
	box.style.cssText = 'position:fixed;z-index:72000;left:50%;top:50%;transform:translate(-50%,-50%);width:min(92vw,380px);background:#161616;color:#f4f4f4;border:1px solid #444;border-radius:14px;padding:18px;box-shadow:0 12px 40px rgba(0,0,0,.55);font-family:sans-serif;text-align:center;';
	var title = document.createElement('div');
	title.style.cssText = 'font-size:19px;line-height:1.35;margin-bottom:6px;font-weight:bold;';
	title.textContent = jawnPadlockPromptText('Approve a crypto payment?');
	var note = document.createElement('div');
	note.style.cssText = 'font-size:14px;color:#bbb;margin-bottom:14px;min-height:18px;white-space:pre-wrap;';
	note.textContent = (data.summary || '') + '\n' + jawnPadlockPromptText('Confirm with your fingerprint to approve it.');
	var go = document.createElement('button');
	go.type = 'button';
	go.textContent = jawnPadlockPromptText('Approve with fingerprint');
	go.style.cssText = 'font-size:15px;padding:10px 16px;border-radius:9px;border:1px solid #2b6;background:#2b6;color:#08110a;font-weight:bold;cursor:var(--jawnos-cursor-pointer, pointer);margin:0 4px 8px 4px;';
	var no = document.createElement('button');
	no.type = 'button';
	no.textContent = jawnPadlockPromptText('Not now');
	no.style.cssText = 'font-size:15px;padding:10px 16px;border-radius:9px;border:1px solid #555;background:#222;color:#f4f4f4;cursor:var(--jawnos-cursor-pointer, pointer);margin:0 4px 8px 4px;';
	box.appendChild(title);
	box.appendChild(note);
	box.appendChild(go);
	box.appendChild(no);
	document.body.appendChild(box);

	no.onclick = function() { box.remove(); };
	go.onclick = function() {
		go.disabled = true;
		no.disabled = true;
		note.textContent = jawnPadlockPromptText('Confirm your fingerprint...');
		$.post('/manager/security/biometric_challenge', { device_uuid: mine, purpose: 'pay' }).then(function(ch) {
			if (!ch || !ch.ok || !ch.nonce) { throw { error: (ch && ch.error) || 'challenge' }; }
			var msg = 'crypto-payment\n' + mine + '\n' + data.request_id + '\n' + ch.nonce;
			return jawnosBiometricKeyCall('sign', [jawnosB64(new TextEncoder().encode(msg)), jawnPadlockPromptText('Approve the crypto payment')]).then(function(res) {
				if (!res || !res.ok || !res.signature) { throw { error: (res && res.error) || 'not accepted' }; }
				return $.post('/manager/crypto/payment_approve', {
					device_uuid: mine, request_id: data.request_id, nonce: ch.nonce, signature: res.signature
				});
			});
		}).then(function(res) {
			if (!res || !res.ok) { throw { error: (res && res.error) || 'not accepted' }; }
			note.textContent = jawnPadlockPromptText('Approved.');
			setTimeout(function() { box.remove(); }, 1200);
		}).catch(function(err) {
			note.textContent = (typeof jawnosBiometricError === 'function') ? jawnosBiometricError(err) : jawnPadlockPromptText('That did not work. Try again.');
			go.disabled = false;
			no.disabled = false;
		});
	};
}

// A Go approval names the request, not a screen. The phone's Keystore key is
// the real factor: the OS fingerprint prompt releases it, and the house verifies
// the signature against the device's bio_pubkey.
function jawnosBiometricGo(requestId, deviceName, status) {
	status = status || function () {};
	var uuid = jawnDeviceUuid();
	if (!uuid) { return Promise.reject({ error: 'not paired' }); }
	if (!window.JawnBiometricKey) { return Promise.reject({ error: 'unavailable' }); }
	status(jawnPadlockPromptText('Confirm your fingerprint...'));
	return jawnosBiometricKeyReady(status).then(function () {
		status(jawnPadlockPromptText('Confirm your fingerprint...'));
		return $.post('/manager/security/biometric_challenge', { device_uuid: uuid, purpose: 'go' });
	}).then(function (ch) {
		if (!ch || !ch.ok || !ch.nonce) { throw { error: (ch && ch.error) || 'no challenge' }; }
		var msg = 'go-approve\n' + uuid + '\n' + requestId + '\n' + ch.nonce;
		var label = jawnPadlockPromptText('Approve Go to {0}', deviceName || jawnPadlockPromptText('another machine'));
		return jawnosBiometricKeyCall('sign', [jawnosB64(new TextEncoder().encode(msg)), label]).then(function (res) {
			if (!res || !res.ok || !res.signature) { throw { error: (res && res.error) || 'not accepted' }; }
			return $.post('/manager/security/go_approve', { kind: 'bio', device_uuid: uuid, request_id: requestId, nonce: ch.nonce, signature: res.signature });
		});
	}).then(function (res) {
		if (!res || !res.ok) { throw { error: (res && res.error) || 'not accepted' }; }
		return res;
	});
}

// A device that has the pairing key but no app bridge (a desktop window, or a
// browser) confirms with the platform prompt and signs the same approval. The
// server still verifies the paired key, so the finger is the gate, not a promise.
function jawnGoSignApproval(requestId, status) {
	var uuid = jawnDeviceUuid();
	if (!uuid) { return Promise.reject({ error: 'not paired' }); }
	if (!(window.crypto && crypto.subtle && crypto.subtle.sign)) { return Promise.reject({ error: 'unavailable' }); }
	var signKey = null;
	return jawnosDeviceKeyGet().then(function (key) {
		if (!key) { throw { error: 'not paired' }; }
		signKey = key;
		return $.post('/manager/security/padlock_challenge', { device_uuid: uuid });
	}).then(function (ch) {
		if (!ch || !ch.ok || !ch.nonce) { throw { error: (ch && ch.error) || 'no challenge' }; }
		var msg = 'go-approve\n' + uuid + '\n' + requestId + '\n' + ch.nonce;
		return crypto.subtle.sign('Ed25519', signKey, new TextEncoder().encode(msg)).then(function (sig) {
			return $.post('/manager/security/go_approve', { kind: 'pair', device_uuid: uuid, request_id: requestId, nonce: ch.nonce, signature: jawnosB64(sig) });
		});
	}).then(function (res) {
		if (!res || !res.ok) { throw { error: (res && res.error) || 'not accepted' }; }
		return res;
	});
}

// A phone that wakes should find a request that arrived while it slept, but it
// must never be sent to another page on the way.
function jawnPadlockTick() {
	if (typeof jawnPadlockKeyCheck === 'function') { jawnPadlockKeyCheck(true); }
}

// ---- the swappable factory -------------------------------------------------
// The manager is the only page that polls, and the locked page owns its own
// single poll, so every listener and timer lives here rather than at file
// scope. mount binds them through the host's tracked ctx; destroy closes an
// open prompt and lets the ctx clear the timers and listeners, so a `chunks`
// refresh cannot leave a second poller behind.
if (typeof jawnosChunkRegister === 'function') {
	jawnosChunkRegister('padlock', {
		mount: function (root, ctx, props, state) {
			ctx.listen(document, 'visibilitychange', function () {
				if (document.hidden) { return; }
				jawnPadlockTick();
				ctx.timeout(jawnPadlockTick, 1200);
			});
			// A socket that reconnects after a sleep or a network change has missed
			// whatever the house sent while it was gone. Ask for the pending request
			// on every way a page can come back, not only visibilitychange.
			ctx.listen(window, 'pageshow', jawnPadlockTick);
			ctx.listen(window, 'focus', jawnPadlockTick);

			// A manager page has no lock poll of its own. One slow tick catches a
			// request that arrived while the socket was down (the phone wake), and
			// lets a page whose session lost its device identity find out that this
			// screen is locked.
			ctx.timeout(jawnPadlockTick, 800);
			ctx.interval(jawnPadlockTick, 15000);

			// Back must not restore a manager page from before the lock. The
			// browser's bfcache keeps that DOM (and its clickable windows) without
			// asking the server; a persisted pageshow reloads it, so the gate answers
			// with the lock again.
			ctx.listen(window, 'pageshow', function (e) {
				if (e.persisted && (document.getElementById('taskbar') || document.getElementById('locked_screen'))) {
					location.reload();
				}
			});
			// A history move that did not come from the bfcache still gets checked:
			// if this device is locked, the stale page is replaced with the server's
			// lock page.
			ctx.listen(window, 'popstate', function () {
				if (!document.getElementById('taskbar')) { return; }
				$.getJSON('/manager/security/padlock_state', { device_uuid: jawnDeviceUuid() }, function (s) {
					if (s && s.ok && s.locked) { location.reload(); }
				});
			});

			return {
				destroy: function () {
					jawnPadlockPromptDismiss();
					ctx.dispose();
				}
			};
		}
	});
}

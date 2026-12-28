// ---- local biometric unlock ---------------------------------------------------
// The Android app holds an EC P-256 key in Android Keystore that the OS releases
// only after a fingerprint prompt (window.JawnBiometricKey). The house verifies
// the signature, so this is a real factor and the one local signature the
// padlock accepts: it opens only the screen the key belongs to.
function jawnosB64(buf) {
	var bytes = new Uint8Array(buf);
	var s = '';
	for (var i = 0; i < bytes.length; i++) { s += String.fromCharCode(bytes[i]); }
	return btoa(s);
}
function jawnosSha256Hex(text) {
	return crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)).then(function (buf) {
		return Array.prototype.map.call(new Uint8Array(buf), function (b) {
			return ('0' + b.toString(16)).slice(-2);
		}).join('');
	});
}
function jawnosDeviceKeyGet() {
	return new Promise(function (res, rej) {
		var r = indexedDB.open('jawn_device', 1);
		r.onupgradeneeded = function () { r.result.createObjectStore('keys'); };
		r.onsuccess = function () {
			var db = r.result;
			var tx = db.transaction('keys', 'readonly');
			var q = tx.objectStore('keys').get('device_key');
			q.onsuccess = function () { res(q.result); };
			q.onerror = function () { rej(q.error); };
		};
		r.onerror = function () { rej(r.error); };
	});
}
// ---- the padlock's shared confirm/sign helpers ------------------------------
// These stay in universal.js (this part) because more than the manager uses
// them: the locked page's phone button, and the in-app padlocks (gallery, music,
// folders, health, search), call jawnosBiometricUnlock and fall back to the
// platform confirm and the device's pairing signature. Only the manager's poll
// and in-place prompt moved to public/js/chunks/padlock.js.
function jawnosRandom(n) {
	var a = new Uint8Array(n);
	crypto.getRandomValues(a);
	return a;
}
function jawnosB64Bytes(b64) {
	var s = atob(b64);
	var a = new Uint8Array(s.length);
	for (var i = 0; i < s.length; i++) { a[i] = s.charCodeAt(i); }
	return a;
}

function jawnPadlockPromptText(text, value) {
	if (typeof jawnosT === 'function') {
		return (typeof value === 'undefined') ? jawnosT(text) : jawnosT(text, value);
	}
	return (typeof value === 'undefined') ? text : text.replace('{0}', value);
}

// The padlock's own vocabulary: the Manager screen, or the app whose lock it is.
function jawnPadlockContext(mode) {
	if (mode === 'gallery') { return jawnPadlockPromptText('Gallery'); }
	if (mode === 'music') { return jawnPadlockPromptText('Music'); }
	if (mode === 'folders') { return jawnPadlockPromptText('Folders'); }
	if (mode === 'private') { return jawnPadlockPromptText('Private apps'); }
	return jawnPadlockPromptText('Manager');
}

// What the person sees in the native fingerprint prompt: what is being opened,
// where the request came from, and which context asked for it.
function jawnPadlockUnlockLabel(mode, house, deviceName, sourceHost) {
	var what = house ? jawnPadlockPromptText('the house') : (deviceName || jawnPadlockPromptText('the locked screen'));
	var from = sourceHost ? (' — ' + sourceHost) : '';
	return jawnPadlockPromptText('Unlock') + ' ' + what + from + ' · ' + jawnPadlockContext(mode);
}

// A local confirmation before the paired key signs. The Android app has a
// native prompt (window.JawnBiometric); a browser on a hostname uses WebAuthn;
// over a bare LAN address there is no RP ID, so the button press is the
// go-ahead - the same rule the unlock page uses.
function jawnPadlockConfirm(text) {
	if (window.JawnBiometric && typeof window.JawnBiometric.confirm === 'function') {
		return new Promise(function (resolve) {
			window.jawnBiometricResult = function (ok) {
				window.jawnBiometricResult = null;
				resolve(ok === 'unavailable' ? true : !!ok);
			};
			try { window.JawnBiometric.confirm(text || 'Unlock the house'); }
			catch (e) { window.jawnBiometricResult = null; resolve(true); }
		});
	}
	var h = location.hostname || '';
	if (window.PublicKeyCredential && navigator.credentials && window.isSecureContext && !/^\d{1,3}(\.\d{1,3}){3}$/.test(h)) {
		var id = localStorage.getItem('jawn_padlock_cred') || '';
		if (!id) {
			return navigator.credentials.create({ publicKey: {
				challenge: jawnosRandom(32),
				rp: { name: 'JawnOS', id: h },
				user: { id: jawnosRandom(16), name: 'jawnos-unlock', displayName: 'JawnOS unlock' },
				pubKeyCredParams: [{ type: 'public-key', alg: -7 }, { type: 'public-key', alg: -257 }],
				authenticatorSelection: { authenticatorAttachment: 'platform', userVerification: 'required', residentKey: 'discouraged' },
				timeout: 60000,
				attestation: 'none'
			} }).then(function (cred) {
				if (cred && cred.rawId) { localStorage.setItem('jawn_padlock_cred', jawnosB64(cred.rawId)); }
				return true;
			}).catch(function (e) {
				if (e && (e.name === 'NotAllowedError' || e.name === 'AbortError')) { return false; }
				return true;
			});
		}
		return navigator.credentials.get({ publicKey: {
			challenge: jawnosRandom(32),
			allowCredentials: [{ type: 'public-key', id: jawnosB64Bytes(id) }],
			userVerification: 'required',
			timeout: 60000
		} }).then(function (a) { return !!a; }).catch(function (e) {
			if (e && (e.name === 'NotAllowedError' || e.name === 'AbortError')) { return false; }
			return true;
		});
	}
	return Promise.resolve(true);
}

// Sign the one-time challenge with this device's pairing key and ask the house
// to open the target screen (or the whole house when target is empty).
function jawnPadlockSignOpen(mode, target, status, house) {
	mode = mode || 'locker';
	house = !!house;
	var signedTarget = house ? 'house' : (target || '');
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
		var msg = 'padlock-unlock\n' + uuid + '\n' + (signedTarget ? signedTarget + '\n' : '') + ch.nonce;
		return crypto.subtle.sign('Ed25519', signKey, new TextEncoder().encode(msg)).then(function (sig) {
			var body = { device_uuid: uuid, nonce: ch.nonce, signature: jawnosB64(sig), mode: mode };
			if (house) { body.house = 1; }
			else if (target) { body.target = target; }
			return $.post('/manager/security/padlock_unlock', body);
		});
	}).then(function (res) {
		if (!res || !res.ok) { throw { error: (res && res.error) || 'not accepted' }; }
		return res;
	});
}

function jawnosBiometricKeyCall(method, args) {
	return new Promise(function (resolve, reject) {
		if (!window.JawnBiometricKey) { reject({ error: 'unavailable' }); return; }
		var done = false;
		window.jawnosBiometricKeyResult = function (res) {
			if (done) { return; }
			done = true;
			window.jawnosBiometricKeyResult = null;
			resolve(res || { ok: false, error: 'failed' });
		};
		try {
			if (method === 'enroll') { window.JawnBiometricKey.enroll(args[0] || 'Set up this device\'s unlock'); }
			else if (method === 'sign') { window.JawnBiometricKey.sign(args[0], args[1] || 'Unlock the house'); }
			else if (method === 'hasKey') { window.JawnBiometricKey.hasKey(); }
			else { done = true; reject({ error: 'unavailable' }); }
		}
		catch (e) { done = true; window.jawnosBiometricKeyResult = null; reject({ error: 'unavailable' }); }
	});
}
// Make (or rotate) the phone's biometric key and register its public half with
// the house. The enrollment message is signed by the device's existing pairing
// key, so a page that merely knows a UUID cannot register a key. When a key is
// already enrolled, the caller must pass the proof returned by
// jawnosBiometricVerify so the old fingerprint authorizes its replacement.
function jawnosBiometricEnroll(status, proof) {
	status = status || function () {};
	proof = proof || {};
	var uuid = jawnDeviceUuid();
	if (!uuid) { return Promise.reject({ error: 'not paired' }); }
	if (!window.JawnBiometricKey) { return Promise.reject({ error: 'unavailable' }); }
	status('Waiting for authentication...');
	return jawnosDeviceKeyGet().then(function (key) {
		if (!key) { throw { error: 'not paired' }; }
		return jawnosBiometricKeyCall('enroll', ['Set up this device\'s unlock']);
	}).then(function (res) {
		if (!res || !res.ok || !res.pubkey) { throw { error: (res && res.error) || 'unavailable' }; }
		var pubkey = res.pubkey;
		return $.post('/manager/security/biometric_challenge', { device_uuid: uuid, purpose: 'enroll' }).then(function (ch) {
			if (!ch || !ch.ok || !ch.nonce) { throw { error: 'challenge' }; }
			return jawnosSha256Hex(pubkey).then(function (hash) {
				var msg = 'padlock-bio-enroll\n' + uuid + '\n' + ch.nonce + '\n' + hash;
				return jawnosDeviceKeyGet().then(function (key) {
					return crypto.subtle.sign('Ed25519', key, new TextEncoder().encode(msg));
				}).then(function (sig) {
					return $.post('/manager/security/biometric_enroll', {
						device_uuid: uuid, nonce: ch.nonce, device_signature: jawnosB64(sig), pubkey: pubkey,
						bio_nonce: proof.nonce || '', bio_signature: proof.signature || ''
					});
				});
			});
		});
	}).then(function (res) {
		if (!res || !res.ok) { throw { error: (res && res.error) || 'not accepted' }; }
		return res;
	});
}
// Prove the fingerprint already enrolled on this phone. Used before replacing
// it, so a new fingerprint cannot be set without passing the old one.
function jawnosBiometricVerify(status) {
	status = status || function () {};
	var uuid = jawnDeviceUuid();
	if (!uuid) { return Promise.reject({ error: 'not paired' }); }
	if (!window.JawnBiometricKey) { return Promise.reject({ error: 'unavailable' }); }
	status('Confirm it is you...');
	return $.post('/manager/security/biometric_challenge', { device_uuid: uuid, purpose: 'verify' }).then(function (ch) {
		if (!ch || !ch.ok || !ch.nonce) { throw { error: (ch && ch.error) || 'no challenge' }; }
		var msg = 'padlock-bio-verify\n' + uuid + '\n' + ch.nonce;
		return jawnosBiometricKeyCall('sign', [jawnosB64(new TextEncoder().encode(msg)), 'Confirm your fingerprint']).then(function (res) {
			if (!res || !res.ok || !res.signature) { throw { error: (res && res.error) || 'not accepted' }; }
			return { nonce: ch.nonce, signature: res.signature };
		});
	});
}
// The app keeps its EC key in Android Keystore, and the OS deletes every key
// when the app is uninstalled - which is how a signature-change reinstall
// arrives - while enrolling a new fingerprint invalidates the old key. The
// house can only verify a signature from a public key it was given, so an
// unlock with no usable key must make and register one first; otherwise the
// padlock reports "no key" and stays shut however well the fingerprint reads.
// `hasKey` answers without a prompt, so an ordinary unlock asks nothing extra.
// An enrollment that is refused (a locked screen, no session) is not fatal:
// the unlock runs on and reports its own reason, and the caller's paired-key
// fallback still works exactly as it did before.
function jawnosBiometricKeyReady(status) {
	status = status || function () {};
	return jawnosBiometricKeyCall('hasKey', []).catch(function () { return { ok: false, error: 'unavailable' }; }).then(function (res) {
		if (res && res.ok) { return false; }
		var e = (res && res.error) || '';
		if (e !== 'no key' && e !== 'invalidated') { return false; }
		status(jawnPadlockPromptText('Set up this phone\'s fingerprint...'));
		return jawnosBiometricEnroll(status).then(function () { return true; }).catch(function () { return false; });
	});
}
// One OS prompt at a time. Two prompters exist for the same unlock — the
// padlock frame's auto-click and the websocket prompt's local answer — and
// both call this. Without single-flight they raced: the second sign call
// overwrote the native callback the first was waiting on, and the person
// saw two "Authenticate" prompts for one unlock. A caller arriving while
// an unlock is already prompting joins that attempt instead of stacking
// a second prompt behind it.
var jawnosBiometricUnlockPending = null;
// The last successful unlock, kept briefly: Health redraws by replacing its
// whole root, so a fetch begun before the unlock can repaint the locked
// frame afterwards as a fresh element. That new frame must re-apply the
// token the prompt just minted, not send the person to the OS again.
var jawnosBiometricUnlockDone = null;

function jawnosBiometricUnlock(mode, target, status, context, house, sourceHost, deviceName) {
	if (jawnosBiometricUnlockPending) { return jawnosBiometricUnlockPending; }
	var key = [mode || 'locker', target || '', house ? 1 : 0, jawnDeviceUuid()].join('|');
	if (jawnosBiometricUnlockDone && jawnosBiometricUnlockDone.key === key && Date.now() - jawnosBiometricUnlockDone.at < 15000) {
		return jawnosBiometricUnlockDone.p;
	}
	var p = jawnosBiometricUnlockOnce(mode, target, status, context, house, sourceHost, deviceName);
	jawnosBiometricUnlockPending = p;
	var clear = function () { if (jawnosBiometricUnlockPending === p) { jawnosBiometricUnlockPending = null; } };
	p.then(clear, clear);
	p.then(function (res) {
		if (res && res.ok) { jawnosBiometricUnlockDone = { key: key, at: Date.now(), p: p }; }
	}, function () {});
	return p;
}
function jawnosBiometricUnlockOnce(mode, target, status, context, house, sourceHost, deviceName) {
	status = status || function () {};
	mode = mode || 'locker';
	house = !!house;
	var uuid = jawnDeviceUuid();
	if (!uuid) { return Promise.reject({ error: 'not paired' }); }
	if (!window.JawnBiometricKey) { return Promise.reject({ error: 'unavailable' }); }
	// The target (or the house) is bound into the signed message: a fingerprint
	// confirmation made for one screen cannot be replayed to open another.
	var signedTarget = house ? 'house' : (target || '');
	var promptText = jawnPadlockUnlockLabel(mode, house, deviceName, sourceHost);
	function once() {
		return $.post('/manager/security/biometric_challenge', { device_uuid: uuid, purpose: 'unlock' }).then(function (ch) {
			if (!ch || !ch.ok || !ch.nonce) { throw { error: (ch && ch.error) || 'challenge' }; }
			var msg = 'padlock-bio-unlock\n' + uuid + '\n' + (signedTarget ? signedTarget + '\n' : '') + ch.nonce;
			return jawnosBiometricKeyCall('sign', [jawnosB64(new TextEncoder().encode(msg)), promptText]).then(function (res) {
				if (!res || !res.ok || !res.signature) { throw { error: (res && res.error) || 'not accepted' }; }
				// the thumb passed; the shackle opens while the house verifies the signature
				if (typeof jawnPadlockArtUnlocking === 'function') { jawnPadlockArtUnlocking(context); }
				var body = { device_uuid: uuid, nonce: ch.nonce, signature: res.signature, mode: mode, browser_tab_id: jawnosMediaTab() };
				if (house) { body.house = 1; }
				else if (target) { body.target = target; }
				return $.post('/manager/security/biometric_unlock', body);
			});
		});
	}
	function attempt() {
		return jawnosBiometricKeyReady(status).then(function () {
			status('Authenticate to unlock...');
			return once();
		});
	}
	return attempt().then(function (res) {
		if (!res || res.ok) { return res; }
		// The key signed, but the house knows no key for this device: an earlier
		// enrollment made the Keystore key without its public half reaching the
		// manager (the reinstall case, or a request lost on the way). Register the
		// key now and sign once more; this is never reached for a key the house
		// holds, so it cannot turn a genuine refusal into an open.
		if (res.error !== 'no biometric key') { throw { error: res.error || 'not accepted' }; }
		status(jawnPadlockPromptText('Registering this phone\'s fingerprint...'));
		return jawnosBiometricEnroll(status).then(attempt);
	}).then(function (res) {
		if (!res || !res.ok) { throw { error: (res && res.error) || 'not accepted' }; }
		return res;
	});
}
function jawnosBiometricError(err) {
	var e = (err && err.error) || '';
	if (e === 'unavailable') { return 'Fingerprint unlock is not available in this app.'; }
	if (e === 'not paired') { return 'This phone is not paired to the house.'; }
	if (e === 'no biometric key') { return 'No fingerprint is enrolled. Set it up under Security before locking.'; }
	if (e === 'no key') { return 'No fingerprint is enrolled. Set it up under Security before locking.'; }
	if (e === 'invalidated') { return 'The fingerprint key was reset. Use the recovery code, then enroll it again.'; }
	if (e === 'too many' || e === 'locked') { return 'Too many attempts. Try again later.'; }
	if (e === 'no challenge') { return 'The unlock challenge expired. Try again.'; }
	if (e === 'bad key') { return "The phone's key could not be registered. Try again."; }
	if (e === 'confirm fingerprint') { return 'Confirm the enrolled fingerprint before setting a new one.'; }
	if (e === 'not signed in') { return 'Sign in, then enroll the fingerprint.'; }
	// a failed request (a 500, or a dropped connection) has a status rather than
	// an error word; saying "fingerprint not accepted" blamed the thumb for a
	// server fault, which is exactly how a missing helper stayed hidden
	if (!e && err && err.status) { return 'The house did not register the key (HTTP ' + err.status + ').'; }
	return 'Fingerprint not accepted.';
}
// The lock screens show the denial picture at rest. While a fingerprint is being
// read the hand-drawn padlock replaces it: the shackle lifts into the open
// drawing, and a failed read snaps it shut again. The button names the frame it
// belongs to, so an app lock's hidden padlock is never the one animated.
function jawnPadlockArtScope(el) {
	var s = el ? $(el).closest('#locked_screen, .padlock_frame') : null;
	if (s && s.length) { return s; }
	var visible = $('#locked_screen').filter(':visible').first();
	if (visible.length) { return visible; }
	return $(document);
}
function jawnPadlockArtLocked(snap, el) {
	var scope = jawnPadlockArtScope(el);
	var box = scope.find('.padlock_lock_art').first();
	if (!box.length) { return; }
	scope.find('.padlock_emblem .denial_image').first().css('visibility', 'hidden');
	box.show();
	if (snap) {
		box.addClass('snap').removeClass('unlocking');
		void box[0].offsetWidth;
		setTimeout(function () { box.removeClass('snap'); }, 40);
	}
	else {
		box.removeClass('unlocking');
	}
}
function jawnPadlockArtUnlocking(el) {
	var scope = jawnPadlockArtScope(el);
	var box = scope.find('.padlock_lock_art').first();
	if (!box.length) { return; }
	scope.find('.padlock_emblem .denial_image').first().css('visibility', 'hidden');
	box.show().removeClass('snap').removeClass('unlocking');
	void box[0].offsetWidth;
	box.addClass('unlocking');
}
// A fingerprint reader on this device, as opposed to the machine serving the
// page: the Android app's bridges are the only ones that can put the OS
// prompt (BiometricPrompt / a Keystore key behind it) in front of the person
// here. A plain browser has neither and stays on the server reader (fprintd)
// or the broadcast to other devices.
function jawnosLocalBiometricHere() {
	return !!(window.JawnBiometricKey || window.JawnBiometric);
}

// The padlock template renders this device's fingerprint button hidden,
// because the server cannot know which device is showing the page. Reveal it
// only when the bridge is actually here.
function jawnosRevealLocalBiometric() {
	if (!jawnosLocalBiometricHere()) { return; }
	$('.padlock_biometric').each(function () { this.style.display = ''; });
}

// When a padlock is put in front of the person on a device with a reader,
// send the request to the OS straight away: the biometric button's own
// handler calls JawnBiometricKey.sign (or falls back to JawnBiometric.confirm),
// which is the system prompt, so the finger can authorize immediately instead
// of waiting for a prompt to be sent to another device or a remote machine.
// Once per showing of a frame: a cancellation leaves the button armed for a
// manual press (and for the ask-phone button, which retries locally), and the
// mark clears when the frame hides so the next lock prompts again.
// Last auto-prompt per mode. A frame replaced by a redraw (Health swaps
// its whole root on a fetch) is a new element with no per-element mark, so
// the cooldown is by mode, not by element: a second auto-prompt for the
// same lock within half a minute is the same prompt the person just saw
// (or just cancelled). The button itself stays available throughout.
var jawnosBiometricAutoAt = {};

function jawnosLocalBiometricAuto() {
	// An unlocked page with no padlock frame has nothing to auto-unlock; the
	// 600 ms tick must not pay for jQuery selection on every desk second.
	if (typeof document != 'undefined' && typeof document.querySelector == 'function'
		&& !document.querySelector('.padlock_frame') && !document.querySelector('#locked_screen')) { return; }
	jawnosRevealLocalBiometric();
	// The websocket prompt chunk is already answering this unlock locally;
	// one OS prompt is enough.
	if (window.jawnPadlockLocalBusy) { return; }
	$('.padlock_frame').each(function () {
		var frame = $(this);
		if (!frame.is(':visible')) { frame.removeData('jawnosBiometricAuto'); frame.removeData('jawnosComputerFingerprintAuto'); return; }
		var akey = frame.attr('mode') || 'locker';
		// This device's own reader, whichever kind it is: the Android app's
		// biometric bridge, or this computer's fprintd reader behind the
		// server (the .padlock_fingerprint button, shown only when the house
		// says a reader is attached here - .no_local_fingerprint hides it and
		// :visible then fails). The phone auto-start never applied to fprintd,
		// so a laptop padlock still waited for a click before fprintd-verify
		// started reading; click that button the same way, once per showing
		// and under its own cooldown key, so the two readers never stack.
		var bio = frame.find('.padlock_biometric').first();
		if (jawnosLocalBiometricHere() && bio.length && bio.is(':visible')) {
			if (bio.prop('disabled') || frame.data('jawnosBiometricAuto')) { return; }
			if (jawnosBiometricAutoAt[akey] && Date.now() - jawnosBiometricAutoAt[akey] < 30000) { return; }
			jawnosBiometricAutoAt[akey] = Date.now();
			frame.data('jawnosBiometricAuto', 1);
			bio[0].click();
			return;
		}
		if (window.jawnos_local_fingerprint === 0) { return; }
		var fp = frame.find('.padlock_fingerprint').first();
		if (!fp.length || fp.prop('disabled') || !fp.is(':visible') || frame.data('jawnosComputerFingerprintAuto')) { return; }
		var ckey = akey + ':computer';
		if (jawnosBiometricAutoAt[ckey] && Date.now() - jawnosBiometricAutoAt[ckey] < 30000) { return; }
		jawnosBiometricAutoAt[ckey] = Date.now();
		frame.data('jawnosComputerFingerprintAuto', 1);
		fp[0].click();
	});
}
if (!window.__jawnosBiometricAutoTimer) {
	window.__jawnosBiometricAutoTimer = setInterval(jawnosLocalBiometricAuto, 600);
	$(function () { jawnosLocalBiometricAuto(); });
}
$(document).on('click', '.padlock_biometric, #locked_biometric', function () {
	var button = $(this);
	var frame = button.closest('.padlock_frame');
	var mode = frame.length ? (frame.attr('mode') || 'locker') : 'locker';
	// Only this button's own status line: the frame carries one per button,
	// and writing to both printed every status twice under the button.
	var note = frame.length ? frame.find('.padlock_biometric_status').first() : $('#locked_phone_status');
	button.prop('disabled', true);
	jawnPadlockArtLocked(false, button);
	if (note.length) { note.text('Touch the fingerprint reader...'); }
	var mine = jawnDeviceUuid();
	jawnosBiometricUnlock(mode, mine, function (t) {
		if (note.length) { note.text(t); }
	}, button).catch(function (err) {
		var e = (err && err.error) || '';
		// A browser without the Android bridge can still ask the platform
		// authenticator (WebAuthn) and then sign with the pairing key.
		if (e === 'unavailable' || e === 'no key' || e === 'invalidated') {
			return jawnPadlockConfirm('Unlock the locked screen').then(function (ok) {
				if (!ok) { throw { error: 'cancelled' }; }
				if (note.length) { note.text('Unlocking...'); }
				return jawnPadlockSignOpen(mode, mine, note);
			});
		}
		throw err;
	}).then(function (res) {
		if (note.length) { note.text('Unlocked. Loading...'); }
		if (res && res.unlock && typeof jawnosMediaApplyToken === 'function') {
			jawnosMediaApplyToken(mode, res.unlock, res.target);
		}
		// the gate repaints from the server; an app padlock is refreshed by the
		// console message the unlock already sent
		if (mode === 'locker') { setTimeout(function () { window.location.reload(); }, 700); }
	}).catch(function (err) {
		jawnPadlockArtLocked(true, button);
		button.prop('disabled', false);
		if (note.length) {
			var err_code = (err && err.error) || '';
			// Any padlock: a prompt nobody answered in time (the OS reports a
			// timeout as 'cancelled') leaves no message behind - hide the
			// "being read" line instead of blaming the finger.
			if (err_code === 'timeout' || err_code === 'cancelled') { note.text(''); }
			else { note.text(jawnosBiometricError(err)); }
		}
	});
});

// The computer's own reader, for an in-app padlock as well as the lock screen.
// The Gate's locked page has its own copy; this one lives with the partial so
// the music, folders and gallery padlocks get the same way in.
function jawnLocalFingerprintRetryText(n, total) {
	var text = 'Fingerprint not accepted. Try again ({0} of {1})...';
	if (typeof jawnosT === 'function') { return jawnosT(text, n, total); }
	return text.replace('{0}', n).replace('{1}', total);
}
$(document).on('click', '.padlock_fingerprint', function () {
	var button = $(this);
	if (window.jawnos_local_fingerprint === 0) { return; }
	var frame = button.closest('.padlock_frame');
	if (!frame.length) { return; }
	var mode = frame.attr('mode') || 'locker';
	var note = frame.find('.padlock_computer_status').first();
	var t = function (text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; };
	var say = function (text) { if (note.length) { note.text(text); } };
	var finish = function (res) {
		if (res && res.ok) {
			// the accepted print mints the app's token and refreshes the window
			say(t('Unlocked. Loading...'));
			if (res.unlock && typeof jawnosMediaApplyToken === 'function') {
				jawnosMediaApplyToken(mode, res.unlock, res.target);
			}
			return;
		}
		button.prop('disabled', false);
		if (typeof jawnPadlockArtLocked === 'function') { jawnPadlockArtLocked(true, button); }
		var e = (res && res.error) || '';
		// Nobody put a finger down before the read timed out, so hide the
		// "being read" line rather than leave "try again" up.
		say((e === 'timeout') ? ''
			: (e === 'busy') ? t('A fingerprint is already being read.')
			: (e === 'local only') ? t('This reader only works on the computer it is attached to.')
			: (e === 'no fingerprint') ? t('No fingerprint is enrolled on this computer.')
			: (e === 'not signed in') ? t('Sign in again, then use the fingerprint.')
			: (e === 'not at home') ? t('That padlock only opens at home.')
			: (e === 'no device') ? t('That screen is not known to the house.')
			: t('Fingerprint not accepted.'));
	};
	// The reader is ready for another finger straight away. Five more reads in a
	// row save a press between them; after the sixth refusal the button comes
	// back, so a later press starts another five. Nothing here locks the house.
	var max_retries = 5;
	var poll = function (token, tries, attempt) {
		tries = tries || 0;
		$.ajax({ url: '/manager/security/fingerprint_unlock_status', type: 'GET', data: { token: token, browser_tab_id: jawnosMediaTab(), device_uuid: jawnDeviceUuid() }, cache: false })
			.then(function (res) {
				if (res && res.pending) {
					// 180 tries at 120ms is the same ~21s window 30 at 700ms was,
					// without adding up to 700ms after the finger has been read.
					if (tries > 180) { retryOrFinish({ ok: 0, error: 'timeout' }, attempt); return; }
					setTimeout(function () { poll(token, tries + 1, attempt); }, 120);
					return;
				}
				retryOrFinish(res, attempt);
			})
			.catch(function () { retryOrFinish({ ok: 0, error: 'unavailable' }, attempt); });
	};
	var retryOrFinish = function (res, attempt) {
		if (res && res.ok) { finish(res); return; }
		var e = (res && res.error) || '';
		// A timeout ends the read at once (finish hides the line); retrying
		// it would repaint a "not accepted" line for a finger that never
		// arrived. A genuine refusal still retries below.
		if (e === 'not accepted' && attempt <= max_retries) {
			setTimeout(function () { start(attempt + 1); }, 250);
			return;
		}
		finish(res);
	};
	var start = function (attempt) {
		if (attempt > 1) { say(jawnLocalFingerprintRetryText(attempt - 1, max_retries)); }
		else { say(t('Touch the fingerprint reader now...')); }
		$.ajax({ url: '/manager/security/fingerprint_unlock', type: 'POST', data: { mode: mode, browser_tab_id: jawnosMediaTab(), device_uuid: jawnDeviceUuid() }, cache: false })
			.then(function (res) {
				if (res && res.pending && res.token) { poll(res.token, 0, attempt); return; }
				retryOrFinish(res, attempt);
			})
			.catch(function () { retryOrFinish({ ok: 0, error: 'unavailable' }, attempt); });
	};
	button.prop('disabled', true);
	if (typeof jawnPadlockArtLocked === 'function') { jawnPadlockArtLocked(false, button); }
	start(1);
});


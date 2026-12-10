/* The Guide pill's voice profile. A few seconds recorded in this window become
   one sealed embedding for the chosen person; the clip itself is measured and
   dropped on the server. The recorder is the Help window's (jawnClipListen in
   the core bundle), so the microphone permission, the codec choice and the
   WebKit empty-clip fallback are the ones the dictation path already proves;
   this file only carries the clip to /manager/wellness/voice and redraws the
   list. Enrolling is the opt-in a biometric template needs, and Forget is the
   way back out. */

var personaVoiceRecording = false;
var personaVoiceTimer = null;

function personaVoiceNote(text) {
	$('#health_voice_note').text(text || '');
}

function personaVoicePost(data, done) {
	$.extend(data, {
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	});
	$.post('/manager/wellness/voice', data, function(r) {
		if (typeof done === 'function') { done(r || {}); }
	}, 'json');
}

function personaVoiceWhen(ms) {
	var n = parseInt(ms, 10);
	if (!isFinite(n) || n <= 0) { return ''; }
	try { return new Date(n).toLocaleString(); } catch (err) { return ''; }
}

// The list is server-rendered on load and rebuilt from the route's reply after
// a change, so an enrol or a forget shows at once without a page redraw.
function personaVoiceProfiles(list) {
	var box = $('#health_voice_profiles');
	if (!box.length) { return; }
	list = $.isArray(list) ? list : [];
	if (!list.length) {
		box.html('<div class="health_note">' + healthEsc(healthT('No voice profiles yet.')) + '</div>');
		return;
	}
	var html = '';
	for (var i = 0; i < list.length; i++) {
		var p = (list[i] && typeof list[i] === 'object') ? list[i] : {};
		html += '<div class="health_voice_profile">'
			+ '<span class="health_voice_who">' + healthEsc(p.name || healthT('Unnamed')) + '</span>'
			+ '<span class="health_voice_mic">' + healthEsc(p.mic || healthT('unnamed microphone')) + '</span>'
			+ '<span class="health_voice_when">' + healthEsc(p.when || personaVoiceWhen(p.created)) + '</span>'
			+ '<button type="button" class="health_remove health_voice_forget"'
			+ ' data-uuid="' + healthEsc(p.uuid || '') + '"'
			+ ' data-name="' + healthEsc(p.name || '') + '">'
			+ healthEsc(healthT('Forget')) + '</button>'
			+ '</div>';
	}
	box.html(html);
}

function personaVoiceStop() {
	if (personaVoiceTimer) { clearTimeout(personaVoiceTimer); personaVoiceTimer = null; }
	if (typeof jawnClipStop === 'function') { jawnClipStop(); }
	personaVoiceRecording = false;
	$('#health_voice_stop').attr('hidden', 'hidden');
	$('#health_voice_record').removeAttr('hidden');
}

// The clip goes up as the body with the op and the person in the query, the way
// /manager/dictate carries its language: the recorder hands back a Blob, not a
// form.
function personaVoiceEnrol(blob) {
	if (!blob || !blob.size) {
		personaVoiceNote(healthT('I did not catch any audio.'));
		return;
	}
	personaVoiceNote(healthT('Measuring the voice…'));
	var query = $.param({
		op: 'enroll',
		person: $('#health_voice_person').val() || '',
		mic: $.trim($('#health_voice_mic').val() || ''),
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	});
	$.ajax({
		url: '/manager/wellness/voice?' + query,
		type: 'POST',
		data: blob,
		processData: false,
		contentType: 'application/octet-stream',
		dataType: 'json',
		timeout: 120000,
		success: function(r) {
			if (!r || !r.ok) {
				personaVoiceNote((r && r.error) || healthT('The voice could not be enrolled.'));
				return;
			}
			var who = r.name || healthT('the chosen person');
			personaVoiceNote(healthT('Enrolled') + ': ' + who + '.');
			personaVoiceProfiles(r.profiles || []);
		},
		error: function() {
			personaVoiceNote(healthT('The voice could not be enrolled.'));
		}
	});
}

$(document).on('click', '#health_voice_record', function () {
	if (personaVoiceRecording) { personaVoiceStop(); return; }
	if (typeof jawnClipListen !== 'function') {
		personaVoiceNote(healthT('This window cannot reach a microphone.'));
		return;
	}
	var started = jawnClipListen({
		owner: '#health',
		status: function (msg) { personaVoiceNote(msg); },
		onstart: function () {
			personaVoiceRecording = true;
			$('#health_voice_record').attr('hidden', 'hidden');
			$('#health_voice_stop').removeAttr('hidden');
			// A profile wants a few seconds, not a whole thought: it stops itself
			// when the person forgets to.
			personaVoiceTimer = setTimeout(function () { personaVoiceStop(); }, 10000);
		},
		onend: function () {
			if (personaVoiceTimer) { clearTimeout(personaVoiceTimer); personaVoiceTimer = null; }
			personaVoiceRecording = false;
			$('#health_voice_stop').attr('hidden', 'hidden');
			$('#health_voice_record').removeAttr('hidden');
		},
		onBlob: function (blob) { personaVoiceEnrol(blob); }
	});
	if (!started) { personaVoiceNote(healthT('This window cannot reach a microphone.')); }
});

$(document).on('click', '#health_voice_stop', function () {
	personaVoiceStop();
});

$(document).on('click', '.health_voice_forget', function () {
	var uuid = $(this).attr('data-uuid') || '';
	if (!uuid) { return; }
	var name = $(this).attr('data-name') || '';
	var forget = function () {
		personaVoicePost({ op: 'forget', uuid: uuid }, function (r) {
			if (!r.ok) {
				personaVoiceNote(r.error || healthT('The profile could not be forgotten.'));
				return;
			}
			personaVoiceNote(healthT('Forgotten.'));
			personaVoiceProfiles(r.profiles || []);
		});
	};
	var ask = healthT('Forget this voice profile') + (name ? (' - ' + name) : '') + '?';
	if (typeof jawnosConfirm === 'function') { jawnosConfirm(ask, forget); }
	else if (typeof window.confirm === 'function' && window.confirm(ask)) { forget(); }
	else { forget(); }
});

// The switch stops the Guide naming anybody, on this machine's settings row,
// without throwing the profile away. The server normalises the value.
$(document).on('change', '#health_voice_look', function () {
	var box = this;
	var on = $(box).is(':checked');
	personaVoicePost({ op: 'look', value: on ? 'on' : 'off' }, function (r) {
		if (!r.ok) {
			// The server kept the old value, so the switch shows it rather than
			// the press that did not land.
			box.checked = !on;
			personaVoiceNote(r.error || healthT('The switch could not be saved.'));
			return;
		}
		personaVoiceNote(on ? healthT('The Guide may name the speaker again.') : healthT('The Guide will not name the speaker.'));
	});
});

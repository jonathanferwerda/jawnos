// The voice card, and the activity stamp that chooses the screen it lands on.
//
// Every page records that the person is at this machine when it sees a mouse
// move, a key, a tap, the wheel or the page becoming visible. (A continuous
// deviceorientation listener used to cover "picked the phone up", but a
// WebView keeps the sensor sampling for as long as the listener exists; on a
// phone that was a permanent CPU cost for a stamp a touch already sends.) The
// server keeps one stamp per device (synced, so any machine can read it) and
// sends a voiceCard command when a voice turn gets an answer; only the page
// whose device uuid matches draws it. It is a transient toast, not the
// screening panel: it leaves after the configured number of seconds (twenty
// by default), or as soon as its Hide button is pressed.

var jawnActivity = { at: 0 };

function jawnActivityPing(force) {
	var now = Date.now();
	var gap = force ? 5000 : 30000;
	if (now - jawnActivity.at < gap) { return; }
	if (document.visibilityState === 'hidden') { return; }
	var uuid = '';
	try { uuid = (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''; } catch (e) { uuid = ''; }
	if (!uuid) { return; }
	jawnActivity.at = now;
	$.post('/manager/activity', { device_uuid: uuid, timestamp: now });
}

$(document).on('mousedown keydown touchstart pointerdown', function () { jawnActivityPing(true); });
$(document).on('mousemove wheel', function () { jawnActivityPing(false); });
$(document).on('visibilitychange', function () {
	if (document.visibilityState === 'visible') { jawnActivityPing(true); }
});
$(function () { jawnActivityPing(true); });

var jawnVoiceCardTimer = null;

// How long the card stays up: the Guide associate's configuration panel writes
// voice_card_timeout (whole seconds, 3..300); an absent or invalid value is
// twenty seconds.
function jawnVoiceCardTimeoutMs() {
	var input = $('.assistant_card_timeout').first();
	var seconds = parseInt(input.length ? input.val() : '', 10);
	if (!seconds || isNaN(seconds)) { seconds = 20; }
	if (seconds < 3) { seconds = 3; }
	if (seconds > 300) { seconds = 300; }
	return seconds * 1000;
}

function jawnVoiceCardShow(data) {
	data = data || {};
	var target = String(data.device_uuid || '');
	var own = '';
	try { own = (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''; } catch (e) { own = ''; }
	if (document.visibilityState === 'hidden') { return; }
	if (target && target !== own) { return; }
	if (!target && !document.hasFocus()) { return; }
	var question = String(data.question || '');
	var reply = String(data.reply || '');
	if (!question && !reply) { return; }
	var card = $('#jawn_voice_card');
	if (!card.length) {
		card = $('<div id="jawn_voice_card" class="jawn_voice_card"></div>');
		card.append($('<div class="jawn_voice_card_head"></div>')
			.append($('<button class="jawn_voice_card_mute" hint="Mute the reply that is speaking" aria-label="Mute"></button>').attr('aria-label', jawnosT('Mute')).text(jawnosT('Mute')))
			.append($('<button class="jawn_voice_card_close" hint="Hide" aria-label="Close"></button>').attr('aria-label', jawnosT('Close')).text(jawnosT('Hide'))));
		card.append($('<div class="jawn_voice_card_question"></div>'));
		card.append($('<div class="jawn_voice_card_reply"></div>'));
		$('body').append(card);
		card.on('click', '.jawn_voice_card_close', function () { jawnVoiceCardHide(); });
		card.on('click', '.jawn_voice_card_mute', function () { jawnVoiceMute(); });
	}
	card.find('.jawn_voice_card_question').text(question);
	card.find('.jawn_voice_card_reply').text(reply);
	card.addClass('on');
	if (jawnVoiceCardTimer) { clearTimeout(jawnVoiceCardTimer); }
	jawnVoiceCardTimer = setTimeout(jawnVoiceCardHide, jawnVoiceCardTimeoutMs());
}

function jawnVoiceCardHide() {
	if (jawnVoiceCardTimer) { clearTimeout(jawnVoiceCardTimer); jawnVoiceCardTimer = null; }
	$('#jawn_voice_card').removeClass('on');
}

// Mute the reply that is speaking now, from the voice card or the speech
// bubble. The server route stops a say_it child, tells every page to stop
// browser speech, and signals the desktop wake listener's own playback; the
// local stop makes this page quiet at once. It does not change the Speak the
// replies setting, so the next answer still speaks.
function jawnVoiceMute() {
	if (typeof jawnosSpeechStop === 'function') { jawnosSpeechStop(); }
	if (typeof thejawnFaceAnnounceSpeaking === 'function') { thejawnFaceAnnounceSpeaking(false, 0, ''); }
	try { $('.assistant_view').removeData('speaking_until'); } catch (e) { }
	return $.post('/manager/say/mute', {});
}

// ---- the socket ask: an AI edit started from the Guide or the voice ------
// The server cannot read the canvas, so it asks the open Marker window to run
// its own edit: fill the prompt (and strength) the person would type, then
// press the same Edit with AI button. The window may still be opening when the
// ask arrives, so wait a few seconds for it instead of dropping the ask.

function jawnMarkerCommand(what, prompt, strength) {
	what = String(what || '');
	prompt = String(prompt == null ? '' : prompt).replace(/^\s+|\s+$/g, '');
	if (what !== 'ai_edit' || !prompt) { return 0; }
	if (document.hidden) { return 0; }
	var fire = function () {
		var promptEl = $('#marker_ai_prompt');
		var button = $('.marker_ai_edit');
		if (!promptEl.length || !button.length) { return 0; }
		promptEl.val(prompt).trigger('input').trigger('change');
		if (strength !== undefined && strength !== null && String(strength) !== '') {
			$('#marker_ai_strength').val(String(strength)).trigger('input').trigger('change');
		}
		button.trigger('click');
		return 1;
	};
	if (fire()) { return 1; }
	var tries = 0;
	var timer = setInterval(function () {
		if (fire() || ++tries > 20) { clearInterval(timer); }
	}, 150);
	return -1;
}

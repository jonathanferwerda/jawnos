// The Screensaver card. The look and wait are the same misc settings the
// padlock reads (screensaver_style, screensaver_timeout), now chosen here
// instead of in Configure -> Misc. Preview borrows the padlock's renderers
// through public/js/screensaver.js without changing any of the looks.

function displayScreensaverInit() {
	$(document).off('change', '#display_screensaver_style').on('change', '#display_screensaver_style', function() {
		displaySave(displayCurrentDevice, { screensaver_style: $(this).val() });
	});
	$(document).off('change', '#display_screensaver_timeout').on('change', '#display_screensaver_timeout', function() {
		displaySave(displayCurrentDevice, { screensaver_timeout: $(this).val() });
	});
	$(document).off('click', '#display_screensaver_preview').on('click', '#display_screensaver_preview', function() {
		var style = $('#display_screensaver_style').val() || 'cartoon';
		if (typeof JawnoScreensaverPreview === 'function') {
			JawnoScreensaverPreview(style, 8);
		}
	});
}

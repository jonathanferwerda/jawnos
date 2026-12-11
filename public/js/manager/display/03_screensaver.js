// The Screensaver card. The look and wait are the same misc settings the
// padlock reads (screensaver_style, screensaver_timeout), now chosen here
// instead of in Configure -> Misc. Preview borrows the padlock's renderers
// through public/js/screensaver.js without changing any of the looks.
//
// The controls are this window's; the saved settings are the device's row.

function displayScreensaverInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	$(document).off('change.display_screensaver_style').on('change.display_screensaver_style', '#display_screensaver_style', function() {
		var self = displayWind(this);
		var s = displayView(self);
		if (s) { displaySave(self, s.device, { screensaver_style: $(this).val() }); }
	});
	$(document).off('change.display_screensaver_timeout').on('change.display_screensaver_timeout', '#display_screensaver_timeout', function() {
		var self = displayWind(this);
		var s = displayView(self);
		if (s) { displaySave(self, s.device, { screensaver_timeout: $(this).val() }); }
	});
	$(document).off('click.display_screensaver_preview').on('click.display_screensaver_preview', '#display_screensaver_preview', function() {
		var self = displayWind(this);
		var style = displaySelect(self, '#display_screensaver_style').val() || 'cartoon';
		if (typeof JawnoScreensaverPreview === 'function') {
			JawnoScreensaverPreview(style, 8);
		}
	});
}

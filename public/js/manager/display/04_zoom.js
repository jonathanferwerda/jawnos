// The Display zoom card. The slider is the same `ui_zoom` misc setting the
// layout's <html style="zoom:..."> reads at render; dragging previews through
// jawnosZoomApply, and letting go saves it for the selected device.
//
// The slider is this window's; the preview resizes the desk and the saved value
// is the device's shared row.

function displayZoomInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	$(document).off('input.display_zoom').on('input.display_zoom', '#display_zoom', function() {
		var self = displayWind(this);
		var s = displayView(self);
		var value = $(this).val();
		displaySelect(self, '#display_zoom_value').text(value);
		// A remote machine's zoom is not this window's to preview.
		if (s && !s.remote && typeof jawnosZoomApply === 'function') { jawnosZoomApply(value); }
	});
	$(document).off('change.display_zoom').on('change.display_zoom', '#display_zoom', function() {
		var self = displayWind(this);
		var s = displayView(self);
		if (s) { displaySave(self, s.device, { ui_zoom: parseInt($(this).val(), 10) || 100 }); }
	});
}

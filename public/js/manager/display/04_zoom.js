// The Display zoom card. The slider is the same `ui_zoom` misc setting the
// layout's <html style="zoom:..."> reads at render; dragging previews through
// jawnosZoomApply, and letting go saves it for the selected device.

function displayZoomInit() {
	$(document).off('input', '#display_zoom').on('input', '#display_zoom', function() {
		var value = $(this).val();
		$('#display_zoom_value').text(value);
		// A remote machine's zoom is not this window's to preview.
		if (!displayRemote && typeof jawnosZoomApply === 'function') { jawnosZoomApply(value); }
	});
	$(document).off('change', '#display_zoom').on('change', '#display_zoom', function() {
		displaySave(displayCurrentDevice, { ui_zoom: parseInt($(this).val(), 10) || 100 });
	});
}

// The Display zoom card. The slider is the same `ui_zoom` misc setting the
// layout's <html style="zoom:..."> reads at render, and it is saved for the
// selected device.
//
// The scale lands when the hand lets go, never while it is dragging. The slider
// lives inside the very page the zoom scales, so previewing on every `input`
// resizes the slider under the pointer: the thumb slides away from the hand,
// the release lands on a value nobody chose, and often no `change` arrives at
// all - which is why a dragged zoom was never saved. `input` now only updates
// the reading; `change` saves the number, and this machine then wears it at
// once.
//
// The slider is this window's; the saved value is the device's shared row.

// What the page is wearing right now, read from the root the layout zooms.
// The saved row and the page can disagree - an older build's release never
// landed on the value it saved - so an opened card follows the screen.
function displayZoomLive() {
	var pct = 100;
	if (typeof jawnosZoomFactor == 'function') {
		var factor = jawnosZoomFactor();
		if (isFinite(factor) && factor > 0) { pct = Math.round(factor * 100); }
	}
	if (!isFinite(pct) || pct < 20 || pct > 200) { pct = 100; }
	return pct;
}

// Paint the live scale into the slider and its reading. Only this machine's own
// Me row does that: a class row or a remote machine is not what this page wears.
function displayZoomSync(win, device) {
	var w = displayWind(win);
	if (!w.length) { return 0; }
	var me = (typeof displaySignatorial !== 'undefined') ? displaySignatorial : '';
	if (!device || !me || device !== me) { return 0; }
	var live = displayZoomLive();
	displaySelect(w, '#display_zoom').val(live);
	displaySelect(w, '#display_zoom_value').text(live);
	return live;
}

function displayZoomInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	$(document).off('input.display_zoom').on('input.display_zoom', '#display_zoom', function() {
		var self = displayWind(this);
		displaySelect(self, '#display_zoom_value').text($(this).val());
	});
	$(document).off('change.display_zoom').on('change.display_zoom', '#display_zoom', function() {
		var self = displayWind(this);
		var s = displayView(self);
		var value = parseInt($(this).val(), 10);
		if (!isFinite(value) || value < 20 || value > 200) { value = 100; }
		displaySelect(self, '#display_zoom_value').text(value);
		if (!s) { return; }
		// A remote machine's zoom is not this window's to draw.
		var local = !s.remote && displayDeviceIsThisMachine(self, s.device);
		displaySave(self, s.device, { ui_zoom: value }, function(response) {
			if (!response || !response.ok) {
				// nothing was written: put the reading back on the saved value so
				// the slider never claims a scale this device is not wearing
				if (local) { displayDeviceApply(self, s.device); }
				return;
			}
			if (!local || typeof jawnosZoomApply !== 'function') { return; }
			jawnosZoomApply(value);
			// the window fit measures the desk it is drawn on, so it re-reads
			// the new scale instead of the one the page loaded with
			// forced: a page zoom moves no viewport pixel, so the "unchanged
			// viewport" short-circuit would otherwise skip every window
			if (typeof windowFitAllSoon === 'function') { windowFitAllSoon(1); }
		});
	});
	// Opening Accessibility shows the scale in force, not a stale saved row.
	var opening = displayView(w);
	if (opening && !opening.remote) { displayZoomSync(w, opening.device); }
}

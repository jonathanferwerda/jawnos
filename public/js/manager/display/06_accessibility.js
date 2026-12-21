// The Accessibility pill's gaze, face and voice controls. The scripts that own
// them (eye_tracking.js, face_tracking.js, gaze_tracking.js and persona_voice.js)
// bind their handlers to the document, so a Display window only needs to bring
// the rendered switches and status lines in step with the page after the window
// markup arrives. The eye-tracking hold runs page-wide from eye_tracking.js;
// nothing here opens the camera by itself.

function displayAccessibilityInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	if (typeof window.jawnosEyeTrackingApply === 'function') {
		window.jawnosEyeTrackingApply();
	}
	if (typeof window.jawnosGazeSync === 'function') {
		window.jawnosGazeSync();
	}
}

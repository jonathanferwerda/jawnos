/* [[js-split]]
   01_device_picker.js
   02_wallpaper.js
   03_screensaver.js
   04_zoom.js
   05_restore.js
[[/js-split]] */

// The Display app. Three cards gather the per-device display choices that used
// to be spread through Configure -> Misc: the desk wallpaper, the screensaver's
// look and wait, and the global zoom. The page's device tabs are the existing
// Me + device-class selector; the dropdown beside them adds a remote machine,
// whose changes are sent through the remote transport instead of this row.
//
// The server hands the page its per-device settings and both wallpaper
// catalogs as JSON on #display, so a tab change repaints without a request.

$(document).on('click', '#display_toggle, .display_toggle', function() {
	displayOpener();
});

var displayState = {};
var displayCatalog = { landscapes: [], house: [] };
var displayCurrentDevice = '';
// Set when the remote-machine dropdown names one; every save then goes there.
var displayRemote = null;
var displaySignatorial = '';
var displayMachineClass = '';

function displayOpener(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/display',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			user_agent: navigator.userAgent
		},
		success: function(response) {
			if (!response) { return; }
			windowMaker(response.window || response);
			// windowMaker may attach the window a tick later; the restore part
			// binds it too, so this is only the fast path.
			setTimeout(displayBind, 0);
		}
	});
}

function displayBind() {
	var root = $('#display');
	if (!root.length) { return; }
	displayState = {};
	displayCatalog = { landscapes: [], house: [] };
	try { displayState = JSON.parse(root.attr('data-state') || '{}') || {}; } catch (e) { displayState = {}; }
	try { displayCatalog = JSON.parse(root.attr('data-catalog') || '{}') || {}; } catch (e) { displayCatalog = { landscapes: [], house: [] }; }
	displaySignatorial = root.attr('data-signatorial')
		|| (typeof signatorial !== 'undefined' ? signatorial : '');
	displayMachineClass = root.attr('data-machine-class') || '';
	displayDeviceInit();
	displayMachinesInit();
	displayWallpaperInit();
	displayScreensaverInit();
	displayZoomInit();
}

// The JSON object for one device, or an empty one while the page has not filled it.
function displaySettingsFor(device) {
	return displayState[device] || {};
}

// Remember a saved value in the page's own copy, so a tab change shows it
// without asking the server again.
function displayRemember(device, key, value) {
	if (!device) { return; }
	if (!displayState[device]) { displayState[device] = {}; }
	displayState[device][key] = value;
}

// Does this device's row govern the machine this window is open on? Me always
// does; a class row does only while Me has written nothing of its own.
function displayDeviceIsThisMachine(device) {
	if (displayRemote) { return false; }
	if (!device) { return false; }
	if (device === displaySignatorial) { return true; }
	if (device !== displayMachineClass) { return false; }
	var me = displaySettingsFor(displaySignatorial);
	return !(me.wallpaper && me.wallpaper.length);
}

function displaySave(device, settings, done) {
	// A remote machine has its own route; the local row is untouched. The
	// caller still owns the local painting, and it skips it while a remote is
	// named (displayDeviceIsThisMachine answers false), so nothing changes here.
	if (displayRemote) { displayRemoteSave(settings, done); return; }
	if (!device || !settings) { return; }
	$.ajax({
		url: '/manager/display/save',
		type: 'POST',
		dataType: 'json',
		data: { device: device, settings: JSON.stringify(settings) },
		success: function(response) {
			if (!response || !response.ok) {
				if (typeof done === 'function') { done(null); }
				return;
			}
			for (var key in settings) {
				if (Object.prototype.hasOwnProperty.call(settings, key)) {
					displayRemember(device, key, settings[key]);
				}
			}
			if (typeof done === 'function') { done(response); }
		},
		error: function() {
			if (typeof done === 'function') { done(null); }
		}
	});
}

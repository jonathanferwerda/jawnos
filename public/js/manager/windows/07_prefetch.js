// A prediction is only as good as the window it copies. Until now the desk kept
// a picture only of an app it had already opened, so an appointment that was on
// the clothesline or in the view but had never been opened fell back to the drawn
// skeleton. Under the Misc "Indexed Windows" setting Everything, the desk asks
// the house for each such appointment's own centre view once, at idle, and keeps
// exactly the picture a press would have captured. Off and On open never ask.
//
// The list is the frontend's own: the garments on the rail (wardrobe) and the
// appointment rows the view was drawn from (appts). A press from the canvas
// asks for the same centre view, so every one of them is a candidate; only a
// denial, a window already standing and a picture already held are left out.
var JAWNOS_WINDOWS_PREFETCH_WAIT = 350;
// A failed or refused app is not asked again for this long; the view poll keeps
// calling in, so a new appointment is still reached.
var JAWNOS_WINDOWS_PREFETCH_RETRY = 600000;

// The live values are tuning (manager.css), read at call time; the constants
// above are the fallbacks a page or harness without the variables keeps.
function jawnosWindowsPrefetchWait() {
	return (typeof jawnosWindowTune == 'function')
		? jawnosWindowTune('--window_prefetch_wait_ms', JAWNOS_WINDOWS_PREFETCH_WAIT)
		: JAWNOS_WINDOWS_PREFETCH_WAIT;
}
function jawnosWindowsPrefetchRetry() {
	return (typeof jawnosWindowTune == 'function')
		? jawnosWindowTune('--window_prefetch_retry_ms', JAWNOS_WINDOWS_PREFETCH_RETRY)
		: JAWNOS_WINDOWS_PREFETCH_RETRY;
}
var jawnosWindowsPrefetchTimer = null;
var jawnosWindowsPrefetchBusy = false;
var jawnosWindowsPrefetchTried = {};
// Apps whose picture a new appointment has made out of date. The store check is
// skipped for them until the fresh answer lands, so a merge does not leave the
// old window standing just because it is already on the disk.
var jawnosWindowsPrefetchStale = {};

function jawnosWindowsPrefetchCandidates() {
	var names = [];
	var seen = {};
	var add = function (app) {
		app = String(app || '');
		if (!app || seen[app]) { return; }
		seen[app] = 1;
		names.push(app);
	};
	try {
		if (typeof appts != 'undefined' && appts) {
			for (var app in appts) {
				if (!appts.hasOwnProperty(app) || app.indexOf('__') === 0) { continue; }
				add(app);
			}
		}
	}
	catch (e) {}
	try {
		if (typeof wardrobe != 'undefined' && wardrobe && wardrobe.length) {
			for (var w = 0; w < wardrobe.length; w++) {
				if (wardrobe[w]) { add(wardrobe[w]['app']); }
			}
		}
	}
	catch (e) {}
	return names;
}

function jawnosWindowsPrefetchEligible(app) {
	if (!app || app == 'Denied') { return false; }
	// a stale app is asked for even though a picture is held: that is the point
	var stale = !!jawnosWindowsPrefetchStale[app];
	var held = (typeof jawnosEmergePreviews != 'undefined' && jawnosEmergePreviews) ? jawnosEmergePreviews[app] : null;
	// a picture whose header was never settled is not the whole window: ask again
	// so the timer's answer supplies the strip. An empty strip already answered is
	// a known answer - an appointment with no row has no dots, and that is honest.
	if (!stale && held && held.header !== undefined) { return false; }
	if (typeof jawnosWindowsHasWindow == 'function' && jawnosWindowsHasWindow(jawnosWindowsIdentity(app, {}))) { return false; }
	var tried = jawnosWindowsPrefetchTried[app] || 0;
	if (tried && Date.now() - tried < jawnosWindowsPrefetchRetry()) { return false; }
	return true;
}

// A new appointment - a press relayed from another machine, or a merge - makes
// the picture the app's next press would show out of date. Everything asks for
// that app again; On open keeps the last window it saw, as its name says. An
// open window is live, and its own capture on the way out keeps the record, so
// it is not asked for here.
function jawnosWindowsPreviewStale(app, stamp) {
	app = String(app || '');
	if (!app || app == 'Denied') { return false; }
	if (typeof jawnosWindowsIndexAll != 'function' || !jawnosWindowsIndexAll()) { return false; }
	if (typeof jawnosWindowsHasWindow == 'function' && jawnosWindowsHasWindow(jawnosWindowsIdentity(app, {}))) { return false; }
	// A picture taken after the header was written already shows that header; a
	// resync of an unchanged one costs no request. With no parsed picture in hand
	// there is nothing to compare, and asking once is the safe side.
	var at = 0;
	if (typeof jawnosEmergePreviews != 'undefined' && jawnosEmergePreviews && jawnosEmergePreviews[app]) { at = jawnosEmergePreviews[app].at || 0; }
	if (stamp && at && Number(stamp) <= at) { return false; }
	jawnosWindowsPrefetchStale[app] = 1;
	delete jawnosWindowsPrefetchTried[app];
	jawnosWindowsPrefetchStart();
	return true;
}

function jawnosWindowsPrefetchStart() {
	if (typeof jawnosWindowsIndexAll != 'function' || !jawnosWindowsIndexAll()) { return false; }
	// the disk rule is the store's own: an open grant asks the house for nothing
	if (typeof jawnosWindowsPublicNow == 'function' && !jawnosWindowsPublicNow(null, { allow_private_place: true })) { return false; }
	if (jawnosWindowsPrefetchBusy || jawnosWindowsPrefetchTimer) { return false; }
	if (typeof jawnosEmergePreviews == 'undefined') { return false; }
	var names = jawnosWindowsPrefetchCandidates();
	var next = null;
	for (var i = 0; i < names.length; i++) {
		if (jawnosWindowsPrefetchEligible(names[i])) { next = names[i]; break; }
	}
	if (!next) { return false; }
	jawnosWindowsPrefetchBusy = true;
	jawnosWindowsPrefetchTried[next] = Date.now();
	jawnosWindowsPrefetchCheck(next);
	return true;
}

function jawnosWindowsPrefetchCheck(app) {
	// a preview this browser already holds is not asked for again, unless a new
	// appointment has marked it stale
	jawnosWindowsGet(jawnosWindowsIdentity(app, {})).then(function (row) {
		var theme = (typeof jawnosEmergeThemeNow == 'function') ? jawnosEmergeThemeNow() : '';
		// a record whose header was never settled is not complete either: the next
		// timer answer writes the strip beside the picture, empty or not
		if (!jawnosWindowsPrefetchStale[app] && row && row.preview && row.header !== undefined && String(row.theme || '') === String(theme)) { jawnosWindowsPrefetchNext(); return; }
		jawnosWindowsPrefetchFetch(app);
	}).then(null, function () {
		jawnosWindowsPrefetchFetch(app);
	});
}

function jawnosWindowsPrefetchFetch(app) {
	if (typeof jawnosWindowsIndexAll != 'function' || !jawnosWindowsIndexAll()) { jawnosWindowsPrefetchNext(); return; }
	if (typeof jawnosWindowsPublicNow == 'function' && !jawnosWindowsPublicNow(null, { allow_private_place: true })) { jawnosWindowsPrefetchNext(); return; }
	var stamp = (typeof jawnosWindowTimestamp == 'function') ? jawnosWindowTimestamp() : Date.now();
	var appt = { app: app, name: app, source: 'prefetch', jpReport: [] };
	try { if (typeof jpReport == 'function') { appt.jpReport = jpReport(app); } } catch (e) {}
	$.ajax({
		url: '/manager/centre_view',
		type: 'GET',
		data: { app: JSON.stringify(appt), timestamp: stamp, source: 'prefetch', cached: 'no' },
		success: function (response) {
			jawnosWindowsPrefetchTake(app, response);
			jawnosWindowsPrefetchNext();
		},
		error: function () { jawnosWindowsPrefetchNext(); }
	});
}

// The answer is the app's real window markup. It is cleaned exactly as a capture
// would be - no scripts, no handlers, no photographs - and only a public app's
// own window is kept.
function jawnosWindowsPrefetchTake(app, response) {
	if (typeof jawnosWindowsIndexAll != 'function' || !jawnosWindowsIndexAll()) { return false; }
	if (typeof response != 'string' || !response) { return false; }
	if (typeof jawnosEmergePreviewSanitize != 'function') { return false; }
	var node = null;
	try {
		var box = document.createElement('div');
		box.innerHTML = response;
		node = box.firstElementChild;
	}
	catch (e) { return false; }
	if (!node || node.nodeType !== 1 || !node.getAttribute) { return false; }
	var real_app = node.getAttribute('app') || '';
	if (!real_app || real_app == 'Denied') { return false; }
	if (typeof jawnosWindowsPublicNow == 'function' && !jawnosWindowsPublicNow(node, { allow_private_place: true })) { return false; }
	// the answer is the server's markup, which never ran the window script that
	// clears the contents of the title bar; dress it as a window before it is kept
	if (typeof jawnosEmergePreviewWindowFit == 'function') { jawnosEmergePreviewWindowFit(node); }
	jawnosEmergePreviewSanitize(node);
	var html = '';
	try { html = node.outerHTML || ''; } catch (e) { return false; }
	if (!html || html.length > JAWNOS_EMERGE_PREVIEW_BYTES) { return false; }
	var at = Date.now();
	var theme = (typeof jawnosEmergeThemeNow == 'function') ? jawnosEmergeThemeNow() : '';
	// The strip above the transport row is kept beside the picture as well as in
	// it. A prediction the timer draws may be a window whose header had no row
	// yet; the strip is what lets the press still show one.
	var header = (typeof jawnosEmergePreviewHeaderHtml == 'function') ? jawnosEmergePreviewHeaderHtml(node) : '';
	jawnosEmergePreviewKeep(real_app, node, html, theme, at, header);
	delete jawnosWindowsPrefetchStale[real_app];
	delete jawnosWindowsPrefetchStale[app];
	if (typeof jawnosEmergePreviewSave == 'function') {
		jawnosEmergePreviewSave({ app: real_app, html: html, header: header, at: at, theme: theme }, node).then(function () {
			if (typeof jawnosEmergePreviewPrune == 'function') { jawnosEmergePreviewPrune(); }
		}, function () {});
	}
	return true;
}

function jawnosWindowsPrefetchNext() {
	jawnosWindowsPrefetchBusy = false;
	if (jawnosWindowsPrefetchTimer) { clearTimeout(jawnosWindowsPrefetchTimer); }
	if (typeof jawnosWindowsIndexAll != 'function' || !jawnosWindowsIndexAll()) { jawnosWindowsPrefetchTimer = null; return; }
	jawnosWindowsPrefetchTimer = setTimeout(function () {
		jawnosWindowsPrefetchTimer = null;
		jawnosWindowsPrefetchStart();
	}, jawnosWindowsPrefetchWait());
}

// The Misc switch lands here through 00_store.js. Off drops the parsed pictures
// and stops the queue; On open keeps what is already kept and stops the queue;
// Everything puts what the store still holds back in memory and starts asking
// for the rest.
function jawnosWindowsIndexChanged() {
	var mode = (typeof jawnosWindowsIndexMode == 'function') ? jawnosWindowsIndexMode() : 'open';
	if (jawnosWindowsPrefetchTimer) { clearTimeout(jawnosWindowsPrefetchTimer); jawnosWindowsPrefetchTimer = null; }
	jawnosWindowsPrefetchBusy = false;
	if (mode == 'off') {
		jawnosWindowsPrefetchStale = {};
		if (typeof jawnosEmergePreviews != 'undefined') { jawnosEmergePreviews = {}; }
		if (typeof jawnosWindowEmergeGhostCancel == 'function') { jawnosWindowEmergeGhostCancel(); }
		return;
	}
	if (typeof jawnosEmergePreviewLoad == 'function') { jawnosEmergePreviewLoad(); }
	if (mode == 'all') { jawnosWindowsPrefetchStart(); }
}

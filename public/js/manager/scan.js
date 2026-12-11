// The Scan app: paper that came off the scanner and has not been filed yet.
// A page waits here for a week, the way a capture waits in the Camera app; the
// pool is the same shape, so filing reuses /manager/unclaimed/claim with
// holder=scan. Two buttons take a page, and the kind on each card is read off
// the page's own text - a label, never a destination.
//
// One Scan window, one view slot: what it has ticked, the appointment it is
// filing onto, its status and its poll clock. The pages and the scanner rules
// are the house's records and stay shared, so every window sees the same pool
// while each keeps its own view of it. A scan job is one shared job: the claim
// route answers a second window with queued=0, so two windows cannot take the
// same paper twice.
var jawnScan = { items: [], scanners: [] };
var scanWindows = {};
var scanWindowCurrent = '';

function scanNewState() {
	return { selected: {}, target: null, status: '', poll: null, claimed: '', timer: null, scroll: 0 };
}

function scanWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function scanFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="scan"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="scan"]').last();
}

function scanWindowNow() {
	if (scanWindowCurrent) {
		var current = document.getElementById(scanWindowCurrent);
		if (current) { return $(current); }
	}
	var front = scanFrontWindow();
	if (front.length) { scanWindowCurrent = String(front.attr('id') || ''); }
	return front;
}

function scanWindowResolve(el) {
	var w = scanWind(el);
	if (w.length) { return w; }
	return scanWindowNow();
}

function scanWindowBind(el) {
	var w = scanWindowResolve(el);
	scanWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	return w;
}

function scanState(el) {
	var w = scanWind(el);
	if (!w.length) { w = scanWindowNow(); }
	var id = w.length ? String(w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!Object.prototype.hasOwnProperty.call(scanWindows, id)) { scanWindows[id] = scanNewState(); }
	return scanWindows[id];
}

function scanSelect(el, selector) {
	var w = scanWind(el);
	if (!w.length) { w = scanWindowResolve(el); }
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

function scanEachWindow(fn) {
	$('.wind[app="scan"]').each(function() { fn($(this)); });
}

function scanWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

function scanOpener(timestamp) {
	timestamp = timestamp || Date.now();
	$.ajax({
		url: '/manager/scan',
		type: 'GET',
		data: { timestamp: timestamp, user_agent: navigator.userAgent },
		success: function (response) {
			var id = scanWindowIdFromHtml(response);
			windowMaker(response);
			var win = id ? $('#' + id) : $('.wind[app="scan"]').last();
			var st = scanState(win);
			if (st) { st.selected = {}; st.target = null; st.status = ''; }
			scanWindowBind(win);
			jawnScanPool(win);
		}
	});
}

$(document).on('click', '#scan_toggle', function () { scanOpener(); });

function jawnScanStatus(text, win) {
	var w = scanWindowResolve(win);
	var st = scanState(w);
	if (st) { st.status = text || ''; }
	scanSelect(w, '#scan_app .scan_app_status').text(text || '');
}

// Which windows a pool refresh answers: the one named, or every Scan window
// when the notice arrives without one (an automatic edge on another machine).
function scanPoolTargets(win) {
	var one = scanWind(win);
	if (one.length) { return [one]; }
	var list = [];
	scanEachWindow(function(w) { list.push(w); });
	return list;
}

function jawnScanPool(win) {
	var targets = scanPoolTargets(win);
	targets = $.grep(targets, function(w) { return w.parent().length && scanSelect(w, '#scan_app .scan_pool').length > 0; });
	if (!targets.length) { return; }
	$.ajax({
		url: '/manager/scan/pool',
		type: 'GET',
		data: { timestamp: Date.now() },
		success: function (res) {
			jawnScan.items = (res && res.items) || [];
			jawnScan.scanners = (res && res.scanners) || [];
			$.each(targets, function (i, w) {
				var st = scanState(w);
				if (st) { st.selected = {}; st.target = null; }
				var where = scanSelect(w, '#scan_app .scan_where');
				if (res && res.scanner) {
					where.text(res.here ? jawnosT('This machine scans.') : jawnosT('Scans run on') + ' ' + res.scanner + '.');
				}
				else { where.text(''); }
				jawnScanRender(w);
				jawnScanRenderScanners(w);
				jawnScanPending(res, w);
				if (res && res.error) { jawnScanStatus(res.error, w); }
			});
		},
		error: function () {
			$.each(targets, function (i, w) { jawnScanStatus(jawnosT('Could not load the scans.'), w); });
		}
	});
}

function jawnScanLeft(ms) {
	var left = Number(ms || 0) - Date.now();
	if (left <= 0) { return jawnosT('expired'); }
	var m = Math.floor(left / 60000);
	var h = Math.floor(m / 60);
	var d = Math.floor(h / 24);
	if (d > 0) { return d + 'd ' + (h % 24) + 'h'; }
	if (h > 0) { return h + 'h ' + (m % 60) + 'm'; }
	return m + 'm';
}

function jawnScanSrc(item, thumb) {
	return '/file_open?appt_uuid=' + encodeURIComponent(item.appt_uuid) +
		'&file_uuid=' + encodeURIComponent(item.file_uuid) +
		'&app=scan&timestamp=' + encodeURIComponent(item.server_time || '') +
		(thumb ? '&thumb=ya' : '');
}

function jawnScanMedia(item) {
	if (item.file_type === 'img') {
		return $('<img class="scan_thumb" loading="lazy">').attr('src', jawnScanSrc(item, true));
	}
	if (item.file_type === 'pdf') {
		return $('<img class="scan_thumb scan_icon">').attr('src', '/images/decipherable/file.png');
	}
	return $('<img class="scan_thumb scan_icon">').attr('src', '/images/decipherable/file.png');
}

function jawnScanRender(win) {
	var w = scanWindowBind(win);
	var st = scanState(w);
	if (!st) { return; }
	var poolEl = scanSelect(w, '#scan_app .scan_pool');
	// Keep where the reader was before the cards are redrawn (a poll does this
	// every couple of seconds).
	if (poolEl.length) { st.scroll = poolEl.scrollTop() || st.scroll; }
	var pool = poolEl.empty();
	scanSelect(w, '#scan_app .scan_pool_count').text(jawnScan.items.length ? '(' + jawnScan.items.length + ')' : '');
	scanSelect(w, '#scan_app .scan_select_all_wrap').toggle(jawnScan.items.length > 0);
	scanSelect(w, '#scan_app .scan_select_all').prop('checked', false);
	if (!jawnScan.items.length) {
		scanSelect(w, '#scan_app .scan_claim').hide();
		jawnScanStatus(jawnosT('Nothing is waiting here yet.'), w);
		return;
	}
	jawnScanStatus('', w);

	$.each(jawnScan.items, function (i, item) {
		var card = $('<div class="scan_item"></div>')
			.attr('file_uuid', item.file_uuid)
			.attr('appt_uuid', item.appt_uuid)
			.attr('title', item.text || item.name || '');
		var check = $('<input type="checkbox" class="scan_check">').prop('checked', !!st.selected[item.file_uuid]);
		var meta = $('<div class="scan_meta">' +
			'<span class="scan_kind">' + (item.kind || 'document') + '</span>' +
			'<span class="scan_time">' + jawnScanLeft(item.warranty) + '</span>' +
			'</div>');
		var drop = $('<button class="scan_drop" title="' + jawnosT('Discard') + '">&times;</button>');
		drop.on('click', function (e) {
			e.stopPropagation();
			jawnScanDiscard(item, w);
		});
		card.toggleClass('selected', !!st.selected[item.file_uuid]);
		card.append(check).append(jawnScanMedia(item)).append(meta).append(drop);
		card.on('click', function () {
			check.prop('checked', !check.prop('checked')).trigger('change');
		});
		check.on('change', function () {
			if (check.prop('checked')) { st.selected[item.file_uuid] = 1; }
			else { delete st.selected[item.file_uuid]; }
			card.toggleClass('selected', check.prop('checked'));
			jawnScanClaimState(w);
		});
		pool.append(card);
	});
	if (poolEl.length) { poolEl.scrollTop(st.scroll || 0); }
	jawnScanClaimState(w);
}

// One row per scanner: whether the automatic service watches it, and where a
// loaded edge goes. Both are house-wide (the rules live in the scan app's own
// settings), so every device shows and edits the same choice.
function jawnScanRenderScanners(win) {
	var w = scanWindowBind(win);
	var list = scanSelect(w, '#scan_app .scan_scanner_list').empty();
	if (!list.length) { return; }
	if (!jawnScan.scanners.length) {
		list.append($('<div class="scan_scanner" style="opacity:.6;"></div>').text(jawnosT('No scanner is listed for this machine.')));
		return;
	}
	$.each(jawnScan.scanners, function (i, s) {
		var row = $('<div class="scan_scanner"></div>').attr('scanner_key', s.key || '');
		row.append($('<span class="scan_scanner_name"></span>').text(s.name || s.key || ''));
		var auto = $('<label></label>')
			.append($('<input type="checkbox" class="scan_scanner_auto" hint="Watch this scanner for paper">').prop('checked', !!s.auto))
			.append(document.createTextNode(' ' + jawnosT('Auto-scan')));
		var target = $('<label></label>')
			.append(document.createTextNode(jawnosT('Paper goes to') + ' '))
			.append($('<select class="scan_scanner_target" hint="Where a loaded page is sent">'
				+ '<option value="market">' + jawnosT('Market (receipt)') + '</option>'
				+ '<option value="scan">' + jawnosT('Scan') + '</option></select>').val(s.target || 'market'));
		auto.find('input').on('change', function () { jawnScanSaveScanner(s, row, w); });
		target.find('select').on('change', function () { jawnScanSaveScanner(s, row, w); });
		row.append(auto).append(target);
		list.append(row);
	});
}

function jawnScanSaveScanner(s, row, win) {
	var w = scanWindowBind(win);
	var auto = row.find('.scan_scanner_auto').prop('checked') ? 1 : 0;
	var target = row.find('.scan_scanner_target').val() || 'market';
	$.ajax({
		url: '/manager/scan/scanner',
		type: 'POST',
		data: { key: s.key, auto: auto, target: target, timestamp: Date.now() },
		success: function (res) {
			if (res && res.ok) {
				jawnScan.scanners = res.scanners || jawnScan.scanners;
				// The rule is the house's, so every open window shows the new choice.
				scanEachWindow(function(x) { jawnScanRenderScanners(x); });
			}
			else { jawnScanStatus((res && res.error) || jawnosT('Could not save the scanner.'), w); }
		},
		error: function () { jawnScanStatus(jawnosT('Could not save the scanner.'), w); }
	});
}

// A loaded edge the watcher recorded for this machine: take it now, once. The
// claim file answers the second window with queued=0, so two open Scan windows
// cannot pull the same paper twice.
function jawnScanPending(res, win) {
	var w = scanWindowBind(win);
	var st = scanState(w);
	if (!st || !res || !res.here || !res.pending) { return; }
	var id = String(res.pending.scan_id || '');
	if (!id || st.claimed === id) { return; }
	st.claimed = id;
	jawnScanStatus(jawnosT('Scanning…'), w);
	$.ajax({
		url: '/manager/scan/capture',
		type: 'POST',
		data: { feed: 'adf', scan_id: id, timestamp: Date.now() },
		success: function (r) { if (r && r.ok) { jawnScanWatch(w); } else { st.claimed = ''; } },
		error: function () { st.claimed = ''; }
	});
}

// The watcher's console notice for a loaded edge (see adf_receipt_watch). It
// names the owner so another machine's window does not take this paper.
window.scanAutomatic = function (opts) {
	opts = opts || {};
	if (opts.owner && typeof signatorial !== 'undefined' && String(opts.owner) !== String(signatorial)) { return; }
	scanEachWindow(function(w) { jawnScanPool(w); });
};

window.scanScannersReload = function () {
	scanEachWindow(function(w) { jawnScanPool(w); });
};

function jawnScanSelectedIds(win) {
	var st = scanState(win);
	return st ? $.map(st.selected, function (v, k) { return k; }) : [];
}

function jawnScanClaimState(win) {
	var w = scanWindowBind(win);
	var st = scanState(w);
	var ids = jawnScanSelectedIds(w);
	scanSelect(w, '#scan_app .scan_claim').toggle(ids.length > 0);
	scanSelect(w, '#scan_app .scan_claim_target').text(
		(st && st.target) ? (ids.length + ' ' + jawnosT('page(s)') + ' \u2192 ' + st.target.name) : '');
	scanSelect(w, '#scan_app .scan_claim_file').toggle(!!(st && st.target) && ids.length > 0);
}

function jawnScanSearch(win) {
	var w = scanWindowBind(win);
	var input = scanSelect(w, '#scan_app .scan_claim_search');
	var results = scanSelect(w, '#scan_app .scan_claim_results');
	var q = $.trim(input.val());
	if (!q) { results.empty().hide(); return; }
	$.ajax({
		url: '/manager/unclaimed/appointments',
		type: 'GET',
		data: { search: q, timestamp: Date.now() },
		success: function (res) {
			if (!w.length || !w.parent().length) { return; }
			var list = (res && res.appointments) || [];
			results.empty();
			if (!list.length) {
				results.append($('<div class="scan_claim_result" style="opacity:.6;"></div>').text(jawnosT('No appointments match.')));
			}
			$.each(list, function (i, a) {
				var row = $('<div class="scan_claim_result"></div>').text(a.name);
				row.on('click', function () {
					var st = scanState(w);
					if (st) { st.target = { app: a.app, uuid: a.uuid || '', name: a.name }; }
					results.hide();
					input.val(a.name);
					jawnScanClaimState(w);
				});
				results.append(row);
			});
			results.show();
		}
	});
}

function jawnScanFile(win) {
	var w = scanWindowBind(win);
	var st = scanState(w);
	var ids = jawnScanSelectedIds(w);
	var target = st && st.target;
	if (!ids.length || !target) { return; }
	jawnScanStatus(jawnosT('Filing…'), w);
	$.ajax({
		url: '/manager/unclaimed/claim',
		type: 'POST',
		data: { app: target.app, uuid: target.uuid || '', file_uuids: ids.join(','), holder: 'scan', timestamp: Date.now() },
		success: function (res) {
			if (res && res.ok) {
				jawnScanStatus(jawnosT('Filed') + ' ' + res.claimed + ' ' + jawnosT('page(s)') + ' \u2192 ' + target.name, w);
				jawnScanPool(w);
			}
			else { jawnScanStatus((res && res.error) || jawnosT('Could not file those pages.'), w); }
		},
		error: function () { jawnScanStatus(jawnosT('Could not file those pages.'), w); }
	});
}

function jawnScanDiscard(item, win) {
	var w = scanWindowResolve(win);
	jawnosConfirm(jawnosT('Throw this scan away?'), function () { jawnScanDiscardNow(item, w); });
}

function jawnScanDiscardNow(item, win) {
	var w = scanWindowBind(win);
	$.ajax({
		url: '/manager/scan/discard',
		type: 'POST',
		data: { appt_uuid: item.appt_uuid, file_uuid: item.file_uuid, timestamp: Date.now() },
		success: function (res) {
			if (res && res.ok) { jawnScanPool(w); }
			else { jawnScanStatus((res && res.error) || jawnosT('Could not discard that scan.'), w); }
		},
		error: function () { jawnScanStatus(jawnosT('Could not discard that scan.'), w); }
	});
}

function jawnScanWatch(win) {
	var w = scanWindowBind(win);
	var st = scanState(w);
	if (!st) { return; }
	clearInterval(st.poll);
	var tries = 0;
	st.poll = setInterval(function () {
		tries++;
		if (!w.length || !w.parent().length) { clearInterval(st.poll); st.poll = null; return; }
		jawnScanPool(w);
		if (tries > 60) { clearInterval(st.poll); st.poll = null; }
	}, 2000);
}

$(document).on('click', '#scan_app .scan_feed', function () {
	var w = scanWindowBind(this);
	var feed = $(this).attr('feed');
	jawnScanStatus(jawnosT('Scanning…'), w);
	$.ajax({
		url: '/manager/scan/capture',
		type: 'POST',
		data: { feed: feed, timestamp: Date.now() },
		success: function (res) {
			if (res && res.ok) {
				jawnScanStatus(jawnosT('Scanning - the page will appear here.'), w);
				jawnScanWatch(w);
			}
			else { jawnScanStatus((res && res.error) || jawnosT('The scan could not be started.'), w); }
		},
		error: function () { jawnScanStatus(jawnosT('The scan could not be started.'), w); }
	});
});

$(document).on('input', '#scan_app .scan_claim_search', function () {
	var w = scanWindowBind(this);
	var st = scanState(w);
	if (!st) { return; }
	clearTimeout(st.timer);
	st.timer = setTimeout(function () { jawnScanSearch(w); }, 180);
});

$(document).on('click', '#scan_app .scan_claim_file', function () { jawnScanFile(this); });

$(document).on('change', '#scan_app .scan_select_all', function () {
	var w = scanWindowBind(this);
	var on = $(this).prop('checked');
	scanSelect(w, '#scan_app .scan_item .scan_check').each(function () {
		if ($(this).prop('checked') !== on) { $(this).prop('checked', on).trigger('change'); }
	});
});

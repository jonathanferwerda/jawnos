// The Monitor app: CPU/memory graphs and a sortable process list. The server
// reads cumulative CPU jiffies per pid and per core straight from /proc; every
// percentage is the difference between two polls, taken here.
//
// Cross-platform note (Termux/Android): /proc/stat and /proc/uptime are denied to
// apps, and other apps' /proc/<pid> entries are hidden. So on the phone the core
// graphs fall back to one aggregate "JawnOS" graph summed from the visible
// processes, ages show as "—", and the list holds JawnOS's own processes. Memory
// (/proc/meminfo) works everywhere.
var monitorInterval = null;
var monitorPrev = null;         // { at, map:{pid:ticks}, cpus:[{t,i}] }
var monitorRows = [];
var monitorSort = { key: 'cpu', dir: -1 };
var monitorCores = [];          // [{ canvas, ctx, label, hist:[] }]
var monitorCpuMode = null;      // 'cores' | 'aggregate'
var monitorMemHist = [];
var monitorTarget = '';         // chosen remote machine uuid, '' for this machine
var monitorPolling = false;
var monitorHistoryMode = false;
var monitorHistoryDevice = '';
var monitorHistorySeq = 0;
var monitorHistoryData = null;

$(document).on('click', '.process_monitor_toggle', function() {
	monitorOpener();
});

function monitorOpener(opts) {
	opts = opts || {};
	var timestamp = Date.now();
	var data = { timestamp: timestamp, user_agent: navigator.userAgent };
	if (opts.target) { data.target = opts.target; }
	if (opts.device) { data.device = opts.device; }
	if (opts.view) { data.view = opts.view; }
	$.ajax({
		url: '/manager/process_monitor',
		type: 'GET',
		data: data,
		success: function(response) {
			windowMaker(response.window);
			monitorStart();
		}
	});
}

function monitorStart() {
	monitorTarget = String($('#monitor_remote_machine').val() || '');
	monitorHistoryDevice = String($('#monitor').attr('data-history-device') || '');
	monitorSort = { key: 'cpu', dir: -1 };
	monitorResetData();
	monitorMarkHeaders();
	monitorShowHistory(String($('#monitor').attr('data-view') || '') === 'history');
	if (!monitorHistoryMode) { monitorPoll(); }
	if (monitorInterval) { clearInterval(monitorInterval); }
	monitorInterval = setInterval(function() {
		if (!$('#monitor').length || !$('#monitor').is(':visible')) {
			clearInterval(monitorInterval);
			monitorInterval = null;
			return;
		}
		if (monitorHistoryMode) { return; }
		monitorPoll();
	}, 2000);
}

function monitorResetData() {
	monitorPrev = null;
	monitorRows = [];
	monitorCores = [];
	monitorCpuMode = null;
	monitorMemHist = [];
	$('#monitor_cores').empty();
}

function monitorRemoteText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function monitorRemoteStatus(text) {
	$('#monitor_remote_status').text(text || '');
}

function monitorRemoteError(message) {
	var text = monitorRemoteText(message || 'that machine did not answer');
	monitorPrev = null;
	monitorRemoteStatus(text);
	$('#monitor_body').html('<tr><td colspan="6">' + $('<div>').text(text).html() + '</td></tr>');
}

// Per-band weighted load from the band table the server sends (job 00001162):
// the weights come from the shared JPN policy, never a copy of the numbers here.
function monitorRenderJpn(jpnInfo, rows) {
	var bands = (jpnInfo && jpnInfo.bands) || [];
	var sums = {};
	bands.forEach(function(b) { sums[b.name] = { label: b.label || b.name, weighted: 0 }; });
	var total = 0;
	(rows || []).forEach(function(r) {
		var weighted = Math.max(0, r.cpu) * Math.max(1, Number(r.weight || 1));
		total += weighted;
		if (sums[r.band]) { sums[r.band].weighted += weighted; }
	});
	var parts = bands.map(function(b) {
		var s = sums[b.name] || { weighted: 0 };
		var pct = total > 0 ? (s.weighted / total * 100) : 0;
		return (b.label || b.name) + ' ' + pct.toFixed(0) + '%';
	});
	var leased = 0, decaying = 0;
	(rows || []).forEach(function(r) {
		if (r.lease_state === 'leased') { leased++; }
		else if (r.lease_state === 'decaying') { decaying++; }
	});
	var text = 'JPN weighted load: ' + (parts.length ? parts.join(' \u00b7 ') : '\u2014')
		+ ' | touch leases: ' + leased + ' leased, ' + decaying + ' decaying';
	$('#monitor_jpn').text(text).attr('title',
		'Weighted CPU share per J priority band (shared JPN policy; touch lease ' +
		((jpnInfo && jpnInfo.touch_lease_ms) || 0) + ' ms, decay ' + ((jpnInfo && jpnInfo.decay_ms) || 0) + ' ms)');
}

function monitorPoll() {
	if (monitorPolling) { return; }
	monitorPolling = true;
	var asked = monitorTarget;
	$.ajax({
		url: '/manager/process_monitor/data',
		type: 'GET',
		cache: false,
		data: monitorTarget ? { target: monitorTarget } : {},
		success: function(d) {
			if (asked !== monitorTarget) { return; }
			if (!d || d.error) {
				monitorRemoteError((d && d.error) || 'that machine did not answer');
				return;
			}
			monitorRemoteStatus('');
			// ---- processes (also gives the aggregate-CPU fallback) ----
			var cur = {};
			var rows = [];
			(d.procs || []).forEach(function(p) {
				cur[p.p] = p.t;
				var cpu = 0;
				if (monitorPrev && monitorPrev.at && monitorPrev.map[p.p] !== undefined) {
					var dt = (d.at - monitorPrev.at) / 1000;
					if (dt > 0) { cpu = ((p.t - monitorPrev.map[p.p]) / d.clk) / dt * 100; }
				}
				var mem = d.mem_total ? (p.r * 4) / d.mem_total * 100 : 0;
				rows.push({
					cpu: cpu, mem: mem, age: (p.a === undefined ? -1 : p.a), pid: parseInt(p.p, 10), name: p.n || '',
					jpn: (p.jpn === undefined ? 99 : parseInt(p.jpn, 10)),
					base_jpn: (p.base_jpn === undefined ? 99 : parseInt(p.base_jpn, 10)),
					band: p.band || '', band_label: p.band_label || '',
					weight: (p.weight === undefined ? 1 : Number(p.weight)),
					nice: (p.nice === undefined ? null : Number(p.nice)),
					cgroup_weight: (p.cgroup_weight === undefined ? null : Number(p.cgroup_weight)),
					lease_state: p.lease_state || 'base', lease_remaining_ms: Number(p.lease_remaining_ms || 0)
				});
			});
			var processCpuSum = rows.reduce(function(a, r) { return a + r.cpu; }, 0);
			monitorRows = rows;
			monitorRenderJpn(d.jpn || {}, rows);

			// ---- CPU series: per core when /proc/stat is readable (desktop),
			//      otherwise one aggregate line from the visible processes ----
			var haveCores = d.cpus && d.cpus.length > 0;
			// A desktop sees every process, so JawnOS's share of the CPU is a fair
			// attribution for the battery rate. Android hides other apps, so the
			// strip falls back to the device rate and says so in its title.
			var jawnRe = /(?:^|\/)(?:jawn|President\.pl|Manager\.pl|Websocket\.pl|teletype\.pl|watch\.pl|Music\.pl|Alarm\.pl|pen\.pl)\b/;
			var jawnCpu = 0;
			rows.forEach(function(r) { if (jawnRe.test(r.name)) { jawnCpu += Math.max(0, r.cpu); } });
			var jawnShare = (haveCores && processCpuSum > 0) ? Math.min(1, jawnCpu / processCpuSum) : null;
			var mode = haveCores ? 'cores' : 'aggregate';
			var series;
			if (haveCores) {
				series = d.cpus.map(function(c, idx) {
					var pct = 0;
					if (monitorPrev && monitorPrev.cpus && monitorPrev.cpus[idx]) {
						var dt = c.t - monitorPrev.cpus[idx].t;
						var di = c.i - monitorPrev.cpus[idx].i;
						if (dt > 0) { pct = (1 - di / dt) * 100; }
					}
					return Math.max(0, Math.min(100, pct));
				});
			}
			else {
				series = [ Math.max(0, Math.min(100, processCpuSum)) ];
			}
			if (monitorCpuMode !== mode || monitorCores.length !== series.length) {
				monitorBuildCores(mode, series.length);
			}
			series.forEach(function(p, i) {
				monitorCores[i].hist.push(p);
				if (monitorCores[i].hist.length > 60) { monitorCores[i].hist.shift(); }
				monitorCores[i].label.textContent = (mode === 'cores') ? (i + ' ' + Math.round(p) + '%') : 'JawnOS';
				if (monitorCores[i].wide) {
					var w = monitorCores[i].canvas.clientWidth || 600;
					if (monitorCores[i].canvas.width !== w) { monitorCores[i].canvas.width = w; }
				}
				monitorDrawBars(monitorCores[i].ctx, monitorCores[i].canvas, monitorCores[i].hist);
			});
			var avg = series.length ? series.reduce(function(a, b) { return a + b; }, 0) / series.length : 0;
			$('#monitor_cpu_total').text((haveCores ? avg.toFixed(0) + '% of ' + series.length + ' cores' : processCpuSum.toFixed(0) + '% (JawnOS)'));

			// ---- memory (instantaneous, works everywhere) ----
			var memPct = d.mem_total ? (d.mem_total - d.mem_avail) / d.mem_total * 100 : 0;
			monitorMemHist.push(memPct);
			if (monitorMemHist.length > 60) { monitorMemHist.shift(); }
			monitorDrawMem();
			var gb = 1048576;
			$('#monitor_mem_pct').text(memPct.toFixed(0) + '% (' + ((d.mem_total - d.mem_avail) / gb).toFixed(1) + '/' + (d.mem_total / gb).toFixed(1) + ' GB)');

			monitorPrev = { at: d.at, map: cur, cpus: d.cpus };
			monitorRenderHealth(d.health || {}, jawnShare);
			monitorRender();
		},
		complete: function() { monitorPolling = false; }
	});
}

function monitorHealthLabel(value) {
	if (!value) { return '—'; }
	return String(value).replace(/_/g, ' ').replace(/\b\w/g, function(c) { return c.toUpperCase(); });
}

function monitorRenderHealth(h, jawnShare) {
	h = h || {};
	var b = h.battery || {};
	function put(key, value) {
		$('#monitor_health [data-h="' + key + '"]').text(value);
	}
	function number(value, digits, suffix) {
		if (value === undefined || value === null || value === '' || isNaN(value)) { return '—'; }
		return Number(value).toFixed(digits) + suffix;
	}
	put('processes', (h.processes === undefined || h.processes === null) ? '—' : h.processes + ' procs');
	put('battery', number(b.percentage, 0, '%'));
	// device_call may miss one reply while the app is busy; the sampler then
	// serves the last good reading as stale. Keep the value on screen and say
	// how old it is rather than showing a battery of nothing.
	if (b.stale) {
		var held = (b.stale_age === undefined || b.stale_age === null) ? '' : ' (' + Math.round(b.stale_age) + 's)';
		var held_label = (typeof jawnosT === 'function') ? jawnosT('Last good reading') : 'Last good reading';
		$('#monitor_health [data-h="battery"]').attr('title', held_label + held);
	}
	put('state', monitorHealthLabel(b.status));
	put('temp', number(b.temperature, 1, b.temperature_source === 'cpu' ? ' °C (cpu)' : ' °C'));
	put('voltage', number(b.voltage, 3, ' V'));
	put('current', number(b.current, 0, ' mA'));
	put('health', monitorHealthLabel(b.health));
	var pph = (b.pph === undefined || b.pph === null || isNaN(b.pph)) ? null : Number(b.pph);
	var rateWindow = (b.pph_window ? ' over ' + Math.round(b.pph_window * 60) + ' min' : '');
	if (pph === null) {
		put('pph', '—');
		$('#monitor_health [data-h="pph"]').attr('title', 'needs a discharging window of at least 20 minutes and 2% of movement');
	}
	else if (typeof jawnShare === 'number' && isFinite(jawnShare)) {
		put('pph', (pph * jawnShare).toFixed(2) + ' %/h');
		$('#monitor_health [data-h="pph"]').attr('title', 'device ' + pph.toFixed(2) + ' %/h × jawn ' + Math.round(jawnShare * 100) + '% of CPU' + rateWindow);
	}
	else {
		put('pph', pph.toFixed(2) + ' %/h');
		$('#monitor_health [data-h="pph"]').attr('title', 'device battery' + rateWindow + ' (other apps hidden)');
	}
	put('load', h.load || '—');
	put('uptime', (h.uptime === undefined || h.uptime === null) ? '—' : monitorFormatAge(h.uptime));
	put('sync', (h.running_jobs === undefined) ? '—' : h.running_jobs + ' running');
	put('peers', (h.peers_active === undefined) ? '—' : h.peers_active + ' active');
	var lat = h.latency || {};
	var latMs = monitorHistNum(lat.latency_ms);
	if (latMs === null) {
		put('latency', '—');
		$('#monitor_health [data-h="latency"]').attr('title', 'no WebUI interaction measured in the last hour');
	}
	else {
		put('latency', Math.round(latMs) + ' ms');
		var latBits = [];
		var latKinds = lat.latency_kinds || {};
		Object.keys(latKinds).forEach(function(k) {
			var v = latKinds[k] || {};
			if (v.ms === undefined || v.ms === null) { return; }
			latBits.push(k.replace(/_/g, ' ') + ' ' + Math.round(Number(v.ms)) + ' ms (' + (v.n || 0) + ')');
		});
		$('#monitor_health [data-h="latency"]').attr('title', 'general WebUI latency over ' + (lat.latency_n || 0) + ' measured interactions' + (latBits.length ? ' — ' + latBits.join(' · ') : ''));
	}
	if (h.database) {
		put('db', number(h.database.bytes / 1048576, 1, ' MB'));
		put('wal', number(h.database.wal_bytes / 1048576, 1, ' MB'));
	}
	else {
		put('db', '—');
		put('wal', '—');
	}
	put('version', h.version || '—');
	var k = h.kernel || {};
	if (k.present) {
		put('kernel', (k.build_id || '—') + ' ' + (k.result || '—'));
		$('#monitor_health [data-h="kernel"]').attr('title', 'J kernel build ' + (k.build_id || 'none') + (k.version ? ' (' + k.version + ')' : '') + ' · last reload ' + (k.result || 'none') + ' · services reconnected ' + (k.services_reconnected || 0) + ', restarted ' + (k.services_restarted || 0));
	}
	else {
		put('kernel', '—');
		$('#monitor_health [data-h="kernel"]').attr('title', 'no kernel reload recorded');
	}
	var last = h.last_job || {};
	$('#monitor_health').attr('title', last.note ? ('last sync: ' + last.note) : '');
}

function monitorBuildCores(mode, count) {
	var row = $('#monitor_cores');
	row.empty();
	monitorCores = [];
	monitorCpuMode = mode;
	var wide = (mode === 'aggregate');
	for (var i = 0; i < count; i++) {
		var cv = document.createElement('canvas');
		if (wide) { cv.width = 900; cv.height = 60; } else { cv.width = 72; cv.height = 39; }
		var lbl = document.createElement('span');
		lbl.className = 'monitor_core_label';
		lbl.textContent = wide ? 'JawnOS' : i;
		var box = document.createElement('div');
		box.className = 'monitor_core' + (wide ? ' monitor_core_wide' : '');
		box.appendChild(cv);
		box.appendChild(lbl);
		row.append(box);
		monitorCores.push({ canvas: cv, ctx: cv.getContext('2d'), label: lbl, hist: [], wide: wide });
	}
}

function monitorBarColour(v) {
	var hue = (1 - Math.max(0, Math.min(100, v)) / 100) * 120;
	return 'hsl(' + hue.toFixed(0) + ',70%,45%)';
}

function monitorDrawBars(ctx, canvas, hist) {
	var w = canvas.width, h = canvas.height;
	ctx.clearRect(0, 0, w, h);
	var slot = w / 60;
	for (var i = 0; i < hist.length; i++) {
		var v = Math.max(0, Math.min(100, hist[i]));
		var bh = v / 100 * h;
		ctx.fillStyle = monitorBarColour(v);
		ctx.fillRect(i * slot, h - bh, Math.max(1, slot - 0.5), bh);
	}
}

function monitorDrawMem() {
	var cv = document.getElementById('monitor_mem_canvas');
	if (!cv) { return; }
	var w = cv.clientWidth || (cv.parentNode && cv.parentNode.clientWidth) || 300;
	if (cv.width !== w) { cv.width = w; }
	monitorDrawBars(cv.getContext('2d'), cv, monitorMemHist);
}

function monitorFormatAge(s) {
	if (s === undefined || s === null || s < 0) { return '—'; }
	s = Math.max(0, Math.floor(s));
	var d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
	if (d) { return d + 'd ' + h + 'h'; }
	if (h) { return h + 'h ' + m + 'm'; }
	if (m) { return m + 'm ' + sec + 's'; }
	return sec + 's';
}

function monitorRender() {
	var s = monitorSort;
	var rows = monitorRows.slice().sort(function(a, b) {
		if (s.key === 'name') { return s.dir * String(a.name).localeCompare(String(b.name)); }
		if (s.key === 'age') {
			var ax = a.age < 0 ? Infinity : a.age, bx = b.age < 0 ? Infinity : b.age;
			return s.dir * (ax - bx);
		}
		return s.dir * ((a[s.key] || 0) - (b[s.key] || 0));
	});
	var html = '';
	var shown = rows.slice(0, 150);
	for (var i = 0; i < shown.length; i++) {
		var r = shown[i];
		var colour = r.cpu >= 25 ? ' style="color:#c0392b;font-weight:bold;"' : (r.cpu >= 5 ? ' style="color:#b9770e;"' : '');
		var bandText = (r.band_label || r.band || '\u2014') + ' ' + r.jpn;
		if (r.lease_state === 'leased') { bandText += ' \u00b7 lease ' + (Math.max(0, r.lease_remaining_ms) / 1000).toFixed(1) + 's'; }
		else if (r.lease_state === 'decaying') { bandText += ' \u00b7 decay'; }
		var bandTitle = 'nice ' + r.nice + ' \u00b7 cgroup cpu.weight ' + r.cgroup_weight + ' \u00b7 base JPN ' + r.base_jpn + ' \u00b7 ' + r.lease_state;
		html += '<tr>'
			+ '<td class="monitor_band" title="' + $('<div>').text(bandTitle).html() + '">' + $('<div>').text(bandText).html() + '</td>'
			+ '<td style="text-align:right;"' + colour + '>' + r.cpu.toFixed(1) + '</td>'
			+ '<td style="text-align:right;">' + r.mem.toFixed(1) + '</td>'
			+ '<td style="text-align:right;">' + monitorFormatAge(r.age) + '</td>'
			+ '<td style="text-align:right;">' + r.pid + '</td>'
			+ '<td class="monitor_name">' + $('<div>').text(r.name).html() + '</td>'
			+ '</tr>';
	}
	$('#monitor_body').html(html || '<tr><td colspan="6">no processes</td></tr>');
}

function monitorMarkHeaders() {
	$('#monitor thead th.monitor_sort').each(function() {
		var th = $(this);
		var base = th.attr('data-label') || th.text().replace(/\s*[▲▼]+$/, '');
		th.attr('data-label', base);
		th.text(base + (monitorSort.key === th.attr('data-key') ? (monitorSort.dir > 0 ? ' ▲' : ' ▼') : ''));
	});
}

$(document).on('change', '#monitor_remote_machine', function() {
	var select = $(this);
	var previous = monitorTarget;
	var target = String(select.val() || '');
	$.ajax({
		url: '/manager/process_monitor/remote_target',
		type: 'POST',
		dataType: 'json',
		cache: false,
		data: { target: target },
		success: function(reply) {
			if (!reply || !reply.ok) {
				select.val(previous);
				monitorRemoteStatus((reply && reply.error) || monitorRemoteText('that machine is not reachable'));
				return;
			}
			monitorTarget = String(reply.target || '');
			monitorHistoryDevice = '';
			monitorResetData();
			monitorRemoteStatus('');
			if (monitorHistoryMode) { monitorHistoryLoad(); }
			else { monitorPoll(); }
		},
		error: function() {
			select.val(previous);
			monitorRemoteStatus(monitorRemoteText('that machine is not reachable'));
		}
	});
});

$(document).on('click', '#monitor thead th.monitor_sort', function() {
	var key = $(this).attr('data-key');
	if (monitorSort.key === key) { monitorSort.dir = -monitorSort.dir; }
	else { monitorSort.key = key; monitorSort.dir = (key === 'name' || key === 'pid' || key === 'age' || key === 'jpn') ? 1 : -1; }
	monitorMarkHeaders();
	monitorRender();
});

// ---- the History view (docs/power-log.md) ----------------------------------
function monitorHistNum(value) {
	if (value === undefined || value === null || value === '' || isNaN(Number(value))) { return null; }
	return Number(value);
}

function monitorHistEsc(value) {
	return $('<div>').text(value === undefined || value === null ? '' : String(value)).html();
}

function monitorHistText(text) {
	return monitorHistEsc((typeof jawnosT === 'function') ? jawnosT(String(text)) : String(text));
}

function monitorHistRate(value) {
	var n = monitorHistNum(value);
	return n === null ? '—' : n.toFixed(2) + '%/h';
}

function monitorHistDuration(hours) {
	var h = monitorHistNum(hours);
	if (h === null || h < 0) { return '—'; }
	var mins = Math.round(h * 60);
	if (mins < 60) { return mins + 'm'; }
	var hh = Math.floor(mins / 60);
	var mm = mins % 60;
	return hh + 'h' + (mm ? ' ' + mm + 'm' : '');
}

function monitorHistMs(value) {
	var n = monitorHistNum(value);
	if (n === null || n < 0) { return '—'; }
	return (n >= 100 ? Math.round(n) : (Math.round(n * 10) / 10)) + ' ms';
}

function monitorHistDate(ms) {
	var t = monitorHistNum(ms);
	if (t === null) { return ''; }
	var d = new Date(t);
	try { return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric' }) + ' ' + d.toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit' }); }
	catch (e) { return d.toISOString().slice(5, 16).replace('T', ' '); }
}

function monitorHistDay(ms) {
	var t = monitorHistNum(ms);
	if (t === null) { return ''; }
	var d = new Date(t);
	try { return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric' }); }
	catch (e) { return d.toISOString().slice(5, 10); }
}

function monitorHistNote(text) {
	return '<div class="monitor_hist_note">' + monitorHistEsc(monitorRemoteText(text)) + '</div>';
}

function monitorHistoryKey() {
	return monitorHistoryDevice || monitorTarget || '';
}

function monitorShowHistory(on, skipLoad) {
	monitorHistoryMode = !!on;
	$('#monitor_history_bar').toggle(monitorHistoryMode);
	$('#monitor_history').toggle(monitorHistoryMode);
	$('#monitor .monitor_health, #monitor .monitor_gauges, #monitor .monitor_list').toggle(!monitorHistoryMode);
	$('#monitor_view_toggle').text(monitorRemoteText(monitorHistoryMode ? 'Live' : 'History'));
	if (monitorHistoryMode && !skipLoad) { monitorHistoryLoad(); }
}

function monitorHistoryLoad() {
	var seq = ++monitorHistorySeq;
	var range = String($('#monitor_history_range').val() || '7');
	$('#monitor_history_note').text(monitorRemoteText('Loading\u2026'));
	$.ajax({
		url: '/manager/power/history',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { device: monitorHistoryKey(), range: range },
		success: function(reply) {
			if (seq !== monitorHistorySeq) { return; }
			if (!reply || !reply.ok) {
				$('#monitor_history_note').text(monitorRemoteText((reply && reply.error) || 'the power history could not be read'));
				monitorHistoryClear();
				return;
			}
			$('#monitor_history_note').text('');
			monitorHistoryData = reply;
			monitorHistoryRender();
		},
		error: function() {
			if (seq !== monitorHistorySeq) { return; }
			$('#monitor_history_note').text(monitorRemoteText('the power history could not be read'));
			monitorHistoryClear();
		}
	});
}

function monitorHistoryClear() {
	$('#monitor_history_summary').empty();
	$('#monitor_history_battery, #monitor_history_pph_chart, #monitor_history_activity, #monitor_history_latency, #monitor_history_plan').empty();
}

function monitorHistoryRender() {
	var d = monitorHistoryData || {};
	var s = d.summary || {};
	var buckets = d.buckets || [];
	var tiles = [];
	function tile(label, value) {
		tiles.push('<span class="monitor_hist_tile"><b>' + monitorHistText(label) + '</b>' + monitorHistEsc(value) + '</span>');
	}
	tile('Last 24h', monitorHistRate(s.pph_24h));
	tile('Range', monitorHistRate(s.pph));
	tile('Screen on', monitorHistRate(s.pph_screen_on));
	tile('Screen off', monitorHistRate(s.pph_screen_off));
	tile('WebUI on', monitorHistRate(s.pph_webui_on));
	tile('WebUI off', monitorHistRate(s.pph_webui_off));
	tile('Screen on time', monitorHistDuration(s.screen_on_hours));
	tile('WebUI time', monitorHistDuration(s.webui_on_hours));
	tile('WebUI latency', s.latency_n ? monitorHistMs(s.latency_ms) + ' (' + s.latency_n + ')' : '—');
	var kindLabels = { appointment_open: 'Appointment open', appointment_record: 'Appointment record', window_open: 'Window open', page_load: 'Page load' };
	if (s.latency_kinds && typeof s.latency_kinds === 'object') {
		Object.keys(kindLabels).forEach(function(key) {
			var kind = s.latency_kinds[key];
			if (kind && monitorHistNum(kind.ms) !== null) { tile(kindLabels[key], monitorHistMs(kind.ms) + ' (' + (kind.n || 0) + ')'); }
		});
	}
	if (s.battery_min !== undefined && s.battery_min !== null && s.battery_max !== undefined && s.battery_max !== null) {
		tile('Battery', Math.round(Number(s.battery_min)) + '%–' + Math.round(Number(s.battery_max)) + '%');
	}
	var planBits = [];
	var planSeconds = s.plan_seconds || {};
	Object.keys(planSeconds).sort(function(a, b) { return Number(planSeconds[b]) - Number(planSeconds[a]); }).forEach(function(key) {
		planBits.push(key + ' ' + monitorHistDuration(Number(planSeconds[key]) / 3600));
	});
	if (planBits.length) { tile('Plan', planBits.join(' · ')); }
	var sourceBits = [];
	var sourceSeconds = s.source_seconds || {};
	Object.keys(sourceSeconds).sort(function(a, b) { return Number(sourceSeconds[b]) - Number(sourceSeconds[a]); }).forEach(function(key) {
		sourceBits.push(key + ' ' + monitorHistDuration(Number(sourceSeconds[key]) / 3600));
	});
	if (sourceBits.length) { tile('Source', sourceBits.join(' · ')); }
	tile('Version', d.version || s.version || '—');
	if (s.takeoff && s.takeoff.at !== undefined) {
		tile('Takeoff', monitorHistDate(s.takeoff.at) + ' — ' + monitorHistRate(s.takeoff.pph) + ' vs ' + monitorHistRate(s.takeoff.baseline));
	}
	else {
		tile('Takeoff', monitorRemoteText('none in range'));
	}
	$('#monitor_history_summary').html(tiles.join(''));
	monitorHistoryBatteryChart(buckets, d);
	monitorHistoryPphChart(buckets, d);
	monitorHistoryActivityChart(buckets, d);
	monitorHistoryLatencyChart(buckets, d);
	monitorHistoryPlanChart(buckets, d);
}

function monitorHistPlot(buckets, fromArg, toArg) {
	var from = monitorHistNum(fromArg);
	var to = monitorHistNum(toArg);
	var dataFrom = null, dataTo = null;
	buckets.forEach(function(b) {
		var st = monitorHistNum(b.start), en = monitorHistNum(b.end);
		if (st !== null && (dataFrom === null || st < dataFrom)) { dataFrom = st; }
		if (en === null) { en = st; }
		if (en !== null && (dataTo === null || en > dataTo)) { dataTo = en; }
	});
	if (from === null || to === null || to <= from) {
		from = dataFrom; to = dataTo;
	}
	else if (dataFrom !== null) {
		// Do not claim time before the log began or after its last bucket: a
		// 7-day window on yesterday's first recording starts at that recording.
		if (from < dataFrom) { from = dataFrom; }
		if (dataTo !== null && to > dataTo) { to = dataTo; }
	}
	if (from === null || to === null || to <= from) { return null; }
	return { from: from, to: to };
}

function monitorHistoryBatteryChart(buckets, d) {
	var $el = $('#monitor_history_battery');
	var plot = monitorHistPlot(buckets, d.from, d.to);
	var pts = [];
	buckets.forEach(function(b) {
		var v = monitorHistNum(b.battery_avg);
		if (v === null) { v = monitorHistNum(b.battery_end); }
		if (v === null) { v = monitorHistNum(b.battery_start); }
		var st = monitorHistNum(b.start), en = monitorHistNum(b.end);
		if (v === null || st === null) { return; }
		pts.push({ t: en === null ? st : (st + en) / 2, v: v });
	});
	var title = '<div class="monitor_hist_title">' + monitorHistText('Battery') + ' (%)</div>';
	if (!pts.length || !plot) { $el.html(title + monitorHistNote('No battery history in this range yet.')); return; }
	var W = 600, H = 170, L = 36, R = 12, T = 12, B = 22;
	var plotW = W - L - R, plotH = H - T - B;
	function x(t) { return L + (t - plot.from) / (plot.to - plot.from) * plotW; }
	function y(v) { return T + (100 - Math.max(0, Math.min(100, v))) / 100 * plotH; }
	var line = pts.map(function(p) { return x(p.t).toFixed(1) + ',' + y(p.v).toFixed(1); }).join(' ');
	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + monitorHistText('Battery percent') + '">';
	svg += '<line x1="' + L + '" y1="' + T + '" x2="' + L + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".22"/>';
	svg += '<line x1="' + L + '" y1="' + T + '" x2="' + (W - R) + '" y2="' + T + '" stroke="currentColor" opacity=".12"/>';
	svg += '<line x1="' + L + '" y1="' + (T + plotH) + '" x2="' + (W - R) + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".12"/>';
	svg += '<text x="' + (L - 4) + '" y="' + (T + 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">100%</text>';
	svg += '<text x="' + (L - 4) + '" y="' + (T + plotH + 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">0%</text>';
	svg += '<polyline fill="none" stroke="#3b7ddd" stroke-width="2" points="' + line + '"/>';
	var s = d.summary || {};
	if (s.takeoff && s.takeoff.at !== undefined) {
		var tx = Math.max(L, Math.min(W - R, x(Number(s.takeoff.at))));
		svg += '<line x1="' + tx.toFixed(1) + '" y1="' + T + '" x2="' + tx.toFixed(1) + '" y2="' + (T + plotH) + '" stroke="#c0392b" stroke-width="1.5" stroke-dasharray="4 3"/>';
		svg += '<text x="' + Math.min(W - R - 4, tx + 4).toFixed(1) + '" y="' + (T + 11) + '" font-size="10" fill="#c0392b">' + monitorHistText('takeoff') + '</text>';
	}
	svg += '<text x="' + L + '" y="' + (H - 5) + '" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.from)) + '</text>';
	svg += '<text x="' + (W - R) + '" y="' + (H - 5) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.to)) + '</text>';
	svg += '</svg>';
	$el.html(title + svg);
}

function monitorHistoryPphChart(buckets, d) {
	var $el = $('#monitor_history_pph_chart');
	var metric = String($('#monitor_history_metric').val() || 'pph');
	var labels = { pph: 'All', pph_screen_on: 'Screen on', pph_screen_off: 'Screen off', pph_webui_on: 'WebUI on', pph_webui_off: 'WebUI off' };
	var title = '<div class="monitor_hist_title">' + monitorHistText('Drain') + ' (%/h) — ' + monitorHistText(labels[metric] || metric) + '</div>';
	var plot = monitorHistPlot(buckets, d.from, d.to);
	var vals = [];
	buckets.forEach(function(b) { var v = monitorHistNum(b[metric]); vals.push(v); });
	if (!vals.some(function(v) { return v !== null && v > 0; }) || !plot) {
		$el.html(title + monitorHistNote('No measurable drain in this range yet.'));
		return;
	}
	var max = 0;
	vals.forEach(function(v) { if (v !== null && v > max) { max = v; } });
	if (max <= 0) { max = 1; }
	var pos = vals.filter(function(v) { return v !== null && v > 0; }).sort(function(a, b) { return a - b; });
	var baseline = pos.length ? pos[Math.floor(pos.length / 2)] : 0;
	var W = 600, H = 160, L = 36, R = 12, T = 12, B = 22;
	var plotW = W - L - R, plotH = H - T - B;
	var step = plotW / Math.max(1, buckets.length);
	var barW = Math.max(1, step * 0.72);
	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + monitorHistText('Drain rate') + '">';
	svg += '<line x1="' + L + '" y1="' + T + '" x2="' + L + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".22"/>';
	svg += '<line x1="' + L + '" y1="' + (T + plotH) + '" x2="' + (W - R) + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".16"/>';
	buckets.forEach(function(b, i) {
		var v = vals[i];
		if (v === null || v <= 0) { return; }
		var bh = Math.max(1, v / max * plotH);
		var bx = L + i * step + (step - barW) / 2;
		svg += '<rect x="' + bx.toFixed(1) + '" y="' + (T + plotH - bh).toFixed(1) + '" width="' + barW.toFixed(1) + '" height="' + bh.toFixed(1) + '" fill="#e0704a" opacity=".85"/>';
	});
	if (baseline > 0) {
		var by = T + plotH - (baseline / max * plotH);
		svg += '<line x1="' + L + '" y1="' + by.toFixed(1) + '" x2="' + (W - R) + '" y2="' + by.toFixed(1) + '" stroke="#3b7ddd" stroke-width="1.5" stroke-dasharray="4 3"/>';
		svg += '<text x="' + (W - R) + '" y="' + Math.max(T + 10, by - 3).toFixed(1) + '" text-anchor="end" font-size="10" fill="#3b7ddd">' + monitorHistEsc(baseline.toFixed(2) + ' %/h') + '</text>';
	}
	svg += '<text x="' + (L - 4) + '" y="' + (T + 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(max.toFixed(1)) + '</text>';
	svg += '<text x="' + L + '" y="' + (H - 5) + '" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.from)) + '</text>';
	svg += '<text x="' + (W - R) + '" y="' + (H - 5) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.to)) + '</text>';
	svg += '</svg>';
	$el.html(title + svg);
}

function monitorHistoryActivityChart(buckets, d) {
	var $el = $('#monitor_history_activity');
	var title = '<div class="monitor_hist_title">' + monitorHistText('Activity') + ' — ' + monitorHistText('Screen on') + ' / ' + monitorHistText('WebUI on') + ' / CPU</div>';
	var plot = monitorHistPlot(buckets, d.from, d.to);
	var maxHours = 0;
	buckets.forEach(function(b) {
		var a = monitorHistNum(b.screen_on_hours);
		var c = monitorHistNum(b.webui_on_hours);
		if (a !== null && a > maxHours) { maxHours = a; }
		if (c !== null && c > maxHours) { maxHours = c; }
	});
	var hasCpu = buckets.some(function(b) { var c = monitorHistNum(b.cpu_avg); return c !== null && c > 0; });
	if ((maxHours <= 0 && !hasCpu) || !plot) { $el.html(title + monitorHistNote('No screen or WebUI activity recorded in this range yet.')); return; }
	if (maxHours <= 0) { maxHours = 1; }
	var W = 600, H = 160, L = 36, R = 12, T = 12, B = 22;
	var plotW = W - L - R, plotH = H - T - B;
	var step = plotW / Math.max(1, buckets.length);
	var barW = Math.max(1, step * 0.32);
	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + monitorHistText('Activity') + '">';
	svg += '<line x1="' + L + '" y1="' + T + '" x2="' + L + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".22"/>';
	svg += '<line x1="' + L + '" y1="' + (T + plotH) + '" x2="' + (W - R) + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".16"/>';
	buckets.forEach(function(b, i) {
		var a = monitorHistNum(b.screen_on_hours);
		var c = monitorHistNum(b.webui_on_hours);
		var bx = L + i * step;
		if (a !== null && a > 0) {
			var ah = a / maxHours * plotH;
			svg += '<rect x="' + (bx + step * 0.08).toFixed(1) + '" y="' + (T + plotH - ah).toFixed(1) + '" width="' + barW.toFixed(1) + '" height="' + ah.toFixed(1) + '" fill="#3fa34d" opacity=".8"/>';
		}
		if (c !== null && c > 0) {
			var ch = c / maxHours * plotH;
			svg += '<rect x="' + (bx + step * 0.08 + barW).toFixed(1) + '" y="' + (T + plotH - ch).toFixed(1) + '" width="' + barW.toFixed(1) + '" height="' + ch.toFixed(1) + '" fill="#3b7ddd" opacity=".8"/>';
		}
	});
	var cpuLine = [];
	buckets.forEach(function(b, i) {
		var cpu = monitorHistNum(b.cpu_avg);
		if (cpu === null) { return; }
		var px = L + i * step + step / 2;
		var py = T + plotH - (Math.max(0, Math.min(100, cpu)) / 100) * plotH;
		cpuLine.push(px.toFixed(1) + ',' + py.toFixed(1));
	});
	if (cpuLine.length > 1) {
		svg += '<polyline fill="none" stroke="#e0a030" stroke-width="1.5" points="' + cpuLine.join(' ') + '"/>';
	}
	svg += '<text x="' + L + '" y="' + (H - 5) + '" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.from)) + '</text>';
	svg += '<text x="' + (W - R) + '" y="' + (H - 5) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.to)) + '</text>';
	svg += '</svg>';
	$el.html(title + svg);
}

function monitorHistoryLatencyChart(buckets, d) {
	var $el = $('#monitor_history_latency');
	var plot = monitorHistPlot(buckets, d.from, d.to);
	var title = '<div class="monitor_hist_title">' + monitorHistText('WebUI latency') + ' (ms)</div>';
	var pts = [];
	var max = 0;
	buckets.forEach(function(b) {
		var v = monitorHistNum(b.latency_ms);
		var st = monitorHistNum(b.start), en = monitorHistNum(b.end);
		if (v === null || st === null) { return; }
		if (v > max) { max = v; }
		pts.push({ t: (en === null ? st : (st + en) / 2), v: v });
	});
	if (!pts.length || !plot) { $el.html(title + monitorHistNote('No WebUI interaction latency recorded in this range yet.')); return; }
	if (max <= 0) { max = 1; }
	var W = 600, H = 150, L = 36, R = 12, T = 12, B = 22;
	var plotW = W - L - R, plotH = H - T - B;
	function x(t) { return L + (t - plot.from) / (plot.to - plot.from) * plotW; }
	function y(v) { return T + plotH - (Math.max(0, Math.min(max, v)) / max) * plotH; }
	var line = pts.map(function(p) { return x(p.t).toFixed(1) + ',' + y(p.v).toFixed(1); }).join(' ');
	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + monitorHistText('WebUI latency') + '">';
	svg += '<line x1="' + L + '" y1="' + T + '" x2="' + L + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".22"/>';
	svg += '<line x1="' + L + '" y1="' + (T + plotH) + '" x2="' + (W - R) + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".16"/>';
	svg += '<text x="' + (L - 4) + '" y="' + (T + 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(Math.round(max) + ' ms') + '</text>';
	if (pts.length > 1) {
		svg += '<polyline fill="none" stroke="#8e44ad" stroke-width="2" points="' + line + '"/>';
	}
	pts.forEach(function(p) {
		svg += '<circle cx="' + x(p.t).toFixed(1) + '" cy="' + y(p.v).toFixed(1) + '" r="2" fill="#8e44ad" opacity=".85"><title>' + monitorHistEsc(monitorHistMs(p.v)) + '</title></circle>';
	});
	svg += '<text x="' + L + '" y="' + (H - 5) + '" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.from)) + '</text>';
	svg += '<text x="' + (W - R) + '" y="' + (H - 5) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.to)) + '</text>';
	svg += '</svg>';
	$el.html(title + svg);
}

function monitorHistoryPlanChart(buckets, d) {
	var $el = $('#monitor_history_plan');
	var plot = monitorHistPlot(buckets, d.from, d.to);
	var planColors = { auto: '#8a8a8a', saver: '#3fa34d', balanced: '#3b7ddd', performance: '#c0392b' };
	var sourceColors = { ac: '#d4a017', battery: '#555555' };
	var plans = buckets.map(function(b) {
		var ps = b.plan_seconds || {};
		var best = '', bestV = 0;
		Object.keys(ps).forEach(function(k) { var v = monitorHistNum(ps[k]); if (v !== null && v > bestV) { bestV = v; best = k; } });
		return best;
	});
	var sources = buckets.map(function(b) {
		var ss = b.source_seconds || {};
		var best = '', bestV = 0;
		Object.keys(ss).forEach(function(k) { var v = monitorHistNum(ss[k]); if (v !== null && v > bestV) { bestV = v; best = k; } });
		return best;
	});
	var title = '<div class="monitor_hist_title">' + monitorHistText('Power plan') + ' / ' + monitorHistText('Source') + '</div>';
	if ((!plans.some(function(p) { return p; }) && !sources.some(function(p) { return p; })) || !plot) {
		$el.html(title + monitorHistNote('No power plan recorded for this device in this range.'));
		return;
	}
	var W = 600, H = 90, L = 36, R = 12, T = 24;
	var plotW = W - L - R;
	function x(t) { return L + (t - plot.from) / (plot.to - plot.from) * plotW; }
	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + monitorHistText('Power plan') + '">';
	svg += '<text x="' + L + '" y="12" font-size="10" fill="currentColor" opacity=".7">' + monitorHistText('Plan') + '</text>';
	svg += '<text x="' + L + '" y="52" font-size="10" fill="currentColor" opacity=".7">' + monitorHistText('Source') + '</text>';
	buckets.forEach(function(b, i) {
		var st = monitorHistNum(b.start), en = monitorHistNum(b.end);
		if (st === null) { return; }
		if (en === null) { en = st + (buckets.length > 1 ? (monitorHistNum(buckets[1].start) || st) - st : 60_000); }
		var x1 = Math.max(L, x(st)), x2 = Math.min(W - R, x(en));
		var w = Math.max(1, x2 - x1);
		var plan = plans[i];
		if (plan) {
			svg += '<rect x="' + x1.toFixed(1) + '" y="16" width="' + w.toFixed(1) + '" height="18" fill="' + (planColors[plan] || '#8a8a8a') + '"><title>' + monitorHistEsc(plan) + '</title></rect>';
		}
		var source = sources[i];
		if (source) {
			svg += '<rect x="' + x1.toFixed(1) + '" y="56" width="' + w.toFixed(1) + '" height="10" fill="' + (sourceColors[source] || '#8a8a8a') + '"><title>' + monitorHistEsc(source) + '</title></rect>';
		}
	});
	svg += '<text x="' + L + '" y="' + (H - 5) + '" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.from)) + '</text>';
	svg += '<text x="' + (W - R) + '" y="' + (H - 5) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + monitorHistEsc(monitorHistDay(plot.to)) + '</text>';
	svg += '</svg>';
	$el.html(title + svg);
}

$(document).on('click', '#monitor_view_toggle', function() {
	monitorShowHistory(!monitorHistoryMode);
});

$(document).on('change', '#monitor_history_range', function() {
	if (monitorHistoryMode) { monitorHistoryLoad(); }
});

$(document).on('change', '#monitor_history_metric', function() {
	if (monitorHistoryData) { monitorHistoryRender(); }
});

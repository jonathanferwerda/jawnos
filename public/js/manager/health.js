/* The Health app. The server hands the page and the padlock; this draws the
   parametric body, glows each experience on its zone, and runs the three pills.

   The figure is the map, so Now, History and Designate share it exactly: the
   same height/weight/age/sex compute the same anchors, and an experience on a
   zone lands on the same pixel in every pill. Mood is the scene behind the
   figure, not a second drawing. */

$(document).on('click', '#health_toggle', function() {
	healthMaker();
});

var healthExperiences = [];
var healthDraftKind = 'headache';
var healthSpan = 'day';

// The clinical set the app starts with. A label goes through jawnosT when it is
// drawn, so adding a language costs no edit here.
var healthKind = {
	headache:    { label: 'Headache',    color: '#e23b3b' },
	sore_throat: { label: 'Sore throat', color: '#e08a1e' },
	cold:        { label: 'Cold',        color: '#3b8fe2' },
	flu:         { label: 'Flu',         color: '#2f9e8f' },
	fever:       { label: 'Fever',       color: '#d62828' },
	anxiety:     { label: 'Anxiety',     color: '#8a5bd6' },
	low_mood:    { label: 'Low mood',    color: '#4a5f9e' },
	joy:         { label: 'Joy',         color: '#e0b81e' }
};
var healthKindOrder = [ 'headache', 'sore_throat', 'cold', 'flu', 'fever', 'anxiety', 'low_mood', 'joy' ];

var healthZoneLabel = {
	head: 'Head', throat: 'Throat', chest: 'Chest', stomach: 'Stomach', abdomen: 'Abdomen',
	left_arm: 'Left arm', right_arm: 'Right arm', left_leg: 'Left leg', right_leg: 'Right leg',
	mind: 'Mind'
};

var healthSpanMs = {
	day: 24 * 60 * 60 * 1000,
	week: 7 * 24 * 60 * 60 * 1000,
	month: 30 * 24 * 60 * 60 * 1000,
	year: 365 * 24 * 60 * 60 * 1000
};

function healthT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function healthClamp(n, lo, hi) {
	return Math.max(lo, Math.min(hi, n));
}

function healthMaker(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/wellness',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function(response) {
			if (!response) { return; }
			windowMaker(response);
			healthBind();
		}
	});
}

// Re-draw in place after an unlock, a lock or another tab's change. It is the
// only path the media padlock needs: the token is on #health, so the same
// request carries it and the server answers with the tab's own view.
function healthFetch() {
	var w = $('.wind[app="health"]');
	if (!w.length) { healthMaker(); return; }
	var unlock = $('#health').attr('unlock') || '';
	$.ajax({
		url: '/manager/wellness',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: w.attr('timestamp'),
			unlock: unlock,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function(response) {
			if (!response) { return; }
			var doc = $('<div>').html(response);
			var fresh = doc.find('#health');
			if (fresh.length && $('#health').length) { $('#health').replaceWith(fresh); }
			else { windowMaker(response); }
			healthBind();
		}
	});
}

function healthBind() {
	var root = $('#health');
	if (!root.length) { return; }
	healthLoadExperiences();
	healthDrawFigure();
	healthRenderNow();
	healthRenderHistory();
	healthRenderDesignate();
	var on = $('#health .health_pill_on').attr('data-pill') || 'now';
	healthShowPill(on);
}

function healthLoadExperiences() {
	var el = $('#health_experiences');
	var raw = el.length ? el.text() : '[]';
	healthExperiences = [];
	if (!raw) { return; }
	try { healthExperiences = JSON.parse(raw) || []; } catch (e) { healthExperiences = []; }
	if (!$.isArray(healthExperiences)) { healthExperiences = []; }
}

function healthProfile() {
	var raw = $('#health').attr('data-profile') || '{}';
	try { return JSON.parse(raw) || {}; } catch (e) { return {}; }
}

// The geometry is computed once and used twice: to draw the body and to place
// the hit zones and glows. That is what keeps a zone and its glow together when
// the profile changes.
function healthGeom(p) {
	p = p || {};
	var h = +p.height_cm || 175;
	var w = +p.weight_kg || 75;
	var age = +p.age || 40;
	var sex = p.sex || 'neutral';
	var bmi = w / Math.pow(h / 100, 2);
	var build = healthClamp(bmi / 22, 0.8, 1.5);
	var shoulder = 25 + (build - 1) * 12 + (sex === 'male' ? 4 : 0);
	var hip = 21 + (build - 1) * 12 + (sex === 'female' ? 4 : 0);
	var waist = 17 + (build - 1) * 10;
	var limb = 6.5 + (build - 1) * 4;
	var headR = 17 + (age > 60 ? 1.5 : 0);
	var lean = age > 60 ? 2 : 0;
	var cx = 100 + lean;
	var headCy = 46;
	var neckTop = headCy + headR - 2;
	var shoulderY = neckTop + 18;
	return {
		build: build, bmi: bmi, shoulder: shoulder, hip: hip, waist: waist, limb: limb,
		headR: headR, cx: cx, headCy: headCy, neckTop: neckTop, shoulderY: shoulderY,
		chestY: 122, waistY: 176, abdomenY: 210, hipY: 236, armY: 176, legY: 322,
		footY: 398, throatY: neckTop + 8, mindY: headCy - headR - 12
	};
}

function healthZoneAnchors(g) {
	return {
		head:      { cx: g.cx, cy: g.headCy, rx: g.headR + 6, ry: g.headR + 8 },
		throat:    { cx: g.cx, cy: g.throatY, rx: 13, ry: 10 },
		chest:     { cx: g.cx, cy: g.chestY, rx: g.shoulder * 0.82, ry: 24 },
		stomach:   { cx: g.cx, cy: g.waistY - 16, rx: g.waist * 0.95, ry: 20 },
		abdomen:   { cx: g.cx, cy: g.abdomenY, rx: g.hip * 0.9, ry: 22 },
		left_arm:  { cx: g.cx - g.shoulder - g.limb, cy: g.armY, rx: 14, ry: 48 },
		right_arm: { cx: g.cx + g.shoulder + g.limb, cy: g.armY, rx: 14, ry: 48 },
		left_leg:  { cx: g.cx - g.hip * 0.5, cy: g.legY, rx: 16, ry: 54 },
		right_leg: { cx: g.cx + g.hip * 0.5, cy: g.legY, rx: 16, ry: 54 },
		mind:      { cx: g.cx, cy: g.mindY, rx: g.headR + 12, ry: 10 }
	};
}

function healthFigure(p) {
	var g = healthGeom(p);
	var cx = g.cx, sh = g.shoulder, wa = g.waist, hp = g.hip;
	var sy = g.shoulderY, wy = g.waistY, hy = g.hipY;
	var s = '';
	s += '<defs><filter id="health_blur" x="-60%" y="-60%" width="220%" height="220%">'
		+ '<feGaussianBlur stdDeviation="7"></feGaussianBlur></filter></defs>';
	// torso
	s += '<path class="health_figure" data-part="torso" d="'
		+ 'M ' + (cx - sh) + ' ' + sy
		+ ' C ' + (cx - sh - 2) + ' ' + (sy + 40) + ' ' + (cx - wa - 2) + ' ' + (wy - 20) + ' ' + (cx - wa) + ' ' + wy
		+ ' L ' + (cx - hp) + ' ' + hy
		+ ' L ' + (cx + hp) + ' ' + hy
		+ ' L ' + (cx + wa) + ' ' + wy
		+ ' C ' + (cx + wa + 2) + ' ' + (wy - 20) + ' ' + (cx + sh + 2) + ' ' + (sy + 40) + ' ' + (cx + sh) + ' ' + sy
		+ ' Z"></path>';
	// neck
	s += '<rect class="health_figure" data-part="neck" x="' + (cx - 6) + '" y="' + (g.neckTop - 4) + '" width="12" height="18" rx="3"></rect>';
	// head
	s += '<ellipse class="health_figure" data-part="head" cx="' + cx + '" cy="' + g.headCy + '" rx="' + g.headR + '" ry="' + (g.headR + 3) + '"></ellipse>';
	// arms
	var ax = sh - 4, ahx = sh + g.limb * 1.2;
	s += '<line class="health_figure" data-part="arm_left" x1="' + (cx - ax) + '" y1="' + (sy + 6) + '" x2="' + (cx - ahx) + '" y2="' + (g.armY + 68) + '" stroke-width="' + (g.limb * 2) + '"></line>';
	s += '<line class="health_figure" data-part="arm_right" x1="' + (cx + ax) + '" y1="' + (sy + 6) + '" x2="' + (cx + ahx) + '" y2="' + (g.armY + 68) + '" stroke-width="' + (g.limb * 2) + '"></line>';
	// legs
	var lx1 = hp - 8, lx2 = hp - 3;
	s += '<line class="health_figure" data-part="leg_left" x1="' + (cx - lx1) + '" y1="' + (hy + 4) + '" x2="' + (cx - lx2) + '" y2="' + g.footY + '" stroke-width="' + (g.limb * 2.4) + '"></line>';
	s += '<line class="health_figure" data-part="leg_right" x1="' + (cx + lx1) + '" y1="' + (hy + 4) + '" x2="' + (cx + lx2) + '" y2="' + g.footY + '" stroke-width="' + (g.limb * 2.4) + '"></line>';
	// hit zones, drawn last so they take the press
	var zones = healthZoneAnchors(g);
	$.each(zones, function(z, a) {
		s += '<ellipse class="health_hit" data-zone="' + z + '" cx="' + a.cx + '" cy="' + a.cy + '" rx="' + a.rx + '" ry="' + a.ry + '"></ellipse>';
	});
	return s;
}

function healthMood(list) {
	var has = {};
	$.each(list, function(i, e) { if (e && e.kind) { has[e.kind] = (has[e.kind] || 0) + 1; } });
	if (has.joy) { return 'joy'; }
	if (has.low_mood) { return 'low'; }
	if (has.anxiety) { return 'anxious'; }
	if (has.headache || has.sore_throat || has.cold || has.flu || has.fever) { return 'unwell'; }
	return 'calm';
}

function healthDrawFigure() {
	var root = $('#health');
	var svg = $('#health_body');
	if (!root.length || !svg.length) { return; }
	var profile = healthProfile();
	var g = healthGeom(profile);
	var anchors = healthZoneAnchors(g);
	svg.html(healthFigure(profile));
	$.each(healthExperiences, function(i, e) {
		var a = anchors[e.zone];
		var k = healthKind[e.kind];
		if (!a || !k) { return; }
		var r = 10 + (parseFloat(e.severity) || 0.6) * 18;
		svg.append('<circle class="health_glow" data-kind="' + e.kind + '" data-zone="' + e.zone
			+ '" cx="' + a.cx + '" cy="' + a.cy + '" r="' + r + '" fill="' + k.color
			+ '" filter="url(#health_blur)"></circle>');
	});
	root.find('.health_scene').attr('data-mood', healthMood(healthExperiences));
}

function healthRow(e) {
	var k = healthKind[e.kind] || { label: e.kind, color: '#888' };
	var zone = healthZoneLabel[e.zone] || e.zone;
	return '<div class="health_row"><span class="health_dot" style="background-color:' + k.color + '"></span>'
		+ '<span>' + healthT(k.label) + '</span>'
		+ '<span class="health_time">' + healthT(zone) + '</span></div>';
}

function healthRenderNow() {
	var list = $('#health_now_list');
	if (!list.length) { return; }
	if (!healthExperiences.length) {
		list.html('<div class="health_note">' + healthT('Nothing recorded. Use Designate to add what you feel.') + '</div>');
		return;
	}
	var html = '';
	$.each(healthExperiences, function(i, e) { html += healthRow(e); });
	list.html(html);
}

function healthRenderHistory() {
	var list = $('#health_history_list');
	if (!list.length) { return; }
	var now = parseInt($('#health').attr('data-now') || '0', 10) || Date.now();
	var since = now - (healthSpanMs[healthSpan] || healthSpanMs.day);
	var rows = $.grep(healthExperiences, function(e) {
		return (parseFloat(e.ts) || 0) >= since;
	});
	rows.sort(function(a, b) { return (parseFloat(b.ts) || 0) - (parseFloat(a.ts) || 0); });
	if (!rows.length) {
		list.html('<div class="health_note">' + healthT('Nothing in this span.') + '</div>');
		return;
	}
	var html = '';
	$.each(rows, function(i, e) {
		var k = healthKind[e.kind] || { label: e.kind, color: '#888' };
		var when = '';
		try { when = new Date(parseInt(e.ts, 10)).toLocaleString(); } catch (err) {}
		html += '<div class="health_row"><span class="health_dot" style="background-color:' + k.color + '"></span>'
			+ '<span>' + healthT(k.label) + '</span>'
			+ '<span class="health_time">' + (healthZoneLabel[e.zone] ? healthT(healthZoneLabel[e.zone]) : e.zone) + '</span>'
			+ '<span class="health_time">' + when + '</span></div>';
	});
	list.html(html);
}

function healthRenderDesignate() {
	var box = $('#health_kinds');
	if (!box.length) { return; }
	if (box.data('health_built')) {
		box.find('.health_chip').removeClass('health_chip_on')
			.filter('[data-kind="' + healthDraftKind + '"]').addClass('health_chip_on');
		return;
	}
	var html = '';
	$.each(healthKindOrder, function(i, key) {
		html += '<button type="button" class="health_chip' + (key === healthDraftKind ? ' health_chip_on' : '')
			+ '" data-kind="' + key + '">' + healthT(healthKind[key].label) + '</button>';
	});
	box.html(html).data('health_built', 1);
}

function healthShowPill(pill) {
	if (pill !== 'now' && pill !== 'history' && pill !== 'designate') { pill = 'now'; }
	$('#health .health_pill').removeClass('health_pill_on')
		.filter('[data-pill="' + pill + '"]').addClass('health_pill_on');
	$('#health_now, #health_history, #health_designate').attr('hidden', 'hidden');
	var target = pill === 'history' ? '#health_history' : (pill === 'designate' ? '#health_designate' : '#health_now');
	$(target).removeAttr('hidden');
	if (pill === 'history') { healthRenderHistory(); }
	if (pill === 'designate') { healthRenderDesignate(); }
}

function healthSave() {
	$.post('/manager/wellness/experiences', {
		experiences: JSON.stringify(healthExperiences),
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function(r) {
		if (r && r.ok) {
			healthExperiences = r.experiences || [];
			healthDrawFigure();
			healthRenderNow();
			healthRenderHistory();
		}
	}, 'json');
}

// A pill press, a kind press, a span press and a zone press are all delegated
// from the document, so a re-render never leaves a stale handler behind.
$(document).on('click', '#health .health_pill', function() {
	healthShowPill($(this).attr('data-pill'));
});

$(document).on('click', '#health_history [data-span]', function() {
	healthSpan = $(this).attr('data-span') || 'day';
	$('#health_history [data-span]').removeClass('health_chip_on')
		.filter('[data-span="' + healthSpan + '"]').addClass('health_chip_on');
	healthRenderHistory();
});

$(document).on('click', '#health [data-kind]', function() {
	var kind = $(this).attr('data-kind');
	if (!healthKind[kind]) { return; }
	healthDraftKind = kind;
	$('#health [data-kind]').removeClass('health_chip_on')
		.filter('[data-kind="' + kind + '"]').addClass('health_chip_on');
});

$(document).on('click', '#health .health_hit', function() {
	if ($('#health_designate').is(':hidden')) { return; }
	var zone = $(this).attr('data-zone');
	if (!zone || !healthKind[healthDraftKind]) { return; }
	healthExperiences.push({ zone: zone, kind: healthDraftKind, severity: 0.6, ts: Date.now() });
	healthDrawFigure();
	healthRenderNow();
});

$(document).on('click', '#health_record', function() {
	healthSave();
});

$(document).on('click', '#health_clear', function() {
	healthExperiences = [];
	healthDrawFigure();
	healthRenderNow();
	healthRenderHistory();
	healthSave();
});

// Design sketch ingestion panel (slice 3): the underlay picture, two-point
// calibration, the deterministic trace assist and the optional vision read.
// The photo/drawing is the raster layer of the shared project record; two
// points picked on the picture plus the real distance between them produce the
// px -> mm calibration block, which is mandatory before any dimension is
// trusted. Every assisted result lands as CANDIDATE geometry (the panel lists
// it and the sketch layer is untouched until the person accepts, corrects or
// discards it). The deterministic trace runs locally; the vision read sends the
// picture and the prompt only to the configured model role.

var designIngestState = {
	ready: false,
	picking: false,
	pickPx: [],
	image: null,
	imageSrc: '',
	busy: false
};

function designIngestT(text) {
	return (typeof designT === 'function') ? designT(text) : String(text || '');
}

function designIngestEscape(value) {
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designIngestPost(request, done) {
	var req = $.extend({}, request || {});
	try {
		if (!req.session && typeof designState !== 'undefined') { req.session = designState.session || ''; }
		if (!req.session && typeof designDoc === 'function') { req.document = designDoc(); }
	}
	catch (e) { /* keep the request as built */ }
	$.ajax({
		url: '/manager/design/ingest',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(req) },
		success: function (response) {
			if (response && typeof response === 'object') { done(response); }
			else { done({ ok: 0, error: 'bad_response', message: designIngestT('The ingest route answered nothing usable.') }); }
		},
		error: function () {
			done({ ok: 0, error: 'ingest_unavailable', message: designIngestT('The ingest route is not available.') });
		}
	});
}

function designIngestSay(text) {
	var el = document.getElementById('design_ingest_status');
	if (el) { el.textContent = String(text || ''); }
}

function designIngestDoc() {
	try { return (typeof designDoc === 'function') ? designDoc() : {}; }
	catch (e) { return {}; }
}

function designIngestCalib() {
	var doc = designIngestDoc();
	var ing = (doc && doc.ingest && typeof doc.ingest === 'object') ? doc.ingest : {};
	return (ing.calibration && typeof ing.calibration === 'object') ? ing.calibration : null;
}

function designIngestUnderlay() {
	var doc = designIngestDoc();
	var ing = (doc && doc.ingest && typeof doc.ingest === 'object') ? doc.ingest : {};
	return (ing.underlay && typeof ing.underlay === 'object') ? ing.underlay : null;
}

function designIngestEnsure() {
	if (designIngestState.ready) { return; }
	var rail = document.getElementById('design_rail');
	if (!rail) { return; }
	if (!document.getElementById('design_ingest')) {
		var html = ''
			+ '<section id="design_ingest" class="design_group design_ingest" data-open="yes">'
			+ '<button class="design_group_head" group="ingest" hint="' + designIngestEscape(designIngestT('Show or hide the underlay and trace tools')) + '"><span class="design_group_caret">&#9662;</span> ' + designIngestEscape(designIngestT('Underlay and trace')) + '</button>'
			+ '<div class="design_group_body">'
			+ '<input type="file" id="design_ingest_file" class="design_ingest_file" accept="image/*" hint="' + designIngestEscape(designIngestT('Add a photo or drawing as the underlay')) + '">'
			+ '<label class="design_hint_line">' + designIngestEscape(designIngestT('Rotation (degrees)')) + '</label>'
			+ '<input type="text" id="design_ingest_rotate" class="design_ingest_rotate" value="0" hint="' + designIngestEscape(designIngestT('Underlay rotation in degrees')) + '">'
			+ '<button class="button design_ingest_rotate_apply hover" hint="' + designIngestEscape(designIngestT('Apply the underlay rotation')) + '">' + designIngestEscape(designIngestT('Rotate')) + '</button>'
			+ '<div class="design_hint_line">' + designIngestEscape(designIngestT('Calibration: pick two points on the picture and type the real distance between them.')) + '</div>'
			+ '<button class="button design_ingest_pick hover" hint="' + designIngestEscape(designIngestT('Click two points on the picture')) + '">' + designIngestEscape(designIngestT('Pick two points')) + '</button>'
			+ '<input type="text" id="design_ingest_p1" class="design_ingest_p1" placeholder="p1 x,y (px)" hint="' + designIngestEscape(designIngestT('First calibration point in picture pixels')) + '">'
			+ '<input type="text" id="design_ingest_p2" class="design_ingest_p2" placeholder="p2 x,y (px)" hint="' + designIngestEscape(designIngestT('Second calibration point in picture pixels')) + '">'
			+ '<input type="text" id="design_ingest_distance" class="design_ingest_distance" placeholder="real distance" hint="' + designIngestEscape(designIngestT('The real distance between the two points')) + '">'
			+ '<select id="design_ingest_unit" class="design_ingest_unit" hint="' + designIngestEscape(designIngestT('Unit of the distance')) + '">'
			+ '<option value="mm">mm</option><option value="cm" selected>cm</option><option value="in">in</option><option value="m">m</option></select>'
			+ '<button class="button design_ingest_calibrate hover" hint="' + designIngestEscape(designIngestT('Store the px to mm calibration')) + '">' + designIngestEscape(designIngestT('Calibrate')) + '</button>'
			+ '<div class="design_hint_line" id="design_ingest_status" hint="' + designIngestEscape(designIngestT('Ingest status')) + '"></div>'
			+ '<input type="text" id="design_ingest_threshold" class="design_ingest_threshold" value="128" hint="' + designIngestEscape(designIngestT('Ink threshold (0-255, dark ink is at or below it)')) + '">'
			+ '<button class="button design_ingest_trace hover" hint="' + designIngestEscape(designIngestT('Trace the underlay into candidate geometry')) + '">' + designIngestEscape(designIngestT('Trace')) + '</button>'
			+ '<button class="button design_ingest_vision hover" hint="' + designIngestEscape(designIngestT('Ask the vision model to read the picture')) + '">' + designIngestEscape(designIngestT('Vision read')) + '</button>'
			+ '<div class="design_hint_line">' + designIngestEscape(designIngestT('The picture and the prompt leave this machine only to the configured model role; the trace runs locally. Assisted geometry is a candidate until you accept it.')) + '</div>'
			+ '<div id="design_ingest_candidates" class="design_ingest_candidates"></div>'
			+ '</div></section>';
		rail.insertAdjacentHTML('beforeend', html);
	}
	designIngestState.ready = true;
	designIngestRefresh();
}

function designIngestRefresh() {
	var doc = designIngestDoc();
	var cal = designIngestCalib();
	var under = designIngestUnderlay();
	designIngestDrawUnderlay();
	designIngestRenderCandidates((doc && doc.ingest && doc.ingest.candidates) || []);
	if (!cal) {
		designIngestSay(designIngestT('Not calibrated: pick two points and type the real distance before trusting any dimension.'));
	}
	else {
		designIngestSay(designIngestT('Calibrated:') + ' ' + Number(cal.mm_per_px || 0).toFixed(4) + ' mm/px, ' + Number(cal.rotation_deg || 0).toFixed(2) + ' deg'
			+ (under && under.name ? ' \u2014 ' + under.name : ''));
	}
}

function designIngestRotateMatrix(cal) {
	var s = Number(cal.mm_per_px || 0);
	var cos = Number(cal.cos);
	var sin = Number(cal.sin);
	if (isNaN(cos) || isNaN(sin)) {
		var ang = Number(cal.angle_rad || 0);
		cos = Math.cos(ang); sin = Math.sin(ang);
	}
	var ox = (cal.origin_mm && Number(cal.origin_mm.x)) || 0;
	var oy = (cal.origin_mm && Number(cal.origin_mm.y)) || 0;
	var p1x = Number(cal.p1 && cal.p1.x || 0);
	var p1y = Number(cal.p1 && cal.p1.y || 0);
	return {
		a: s * cos, c: s * sin, e: ox - s * (p1x * cos + p1y * sin),
		b: -s * sin, d: s * cos, f: oy + s * (p1x * sin - p1y * cos)
	};
}

function designIngestLoadImage(src, done) {
	var img = new Image();
	img.onload = function () { done(img); };
	img.onerror = function () { done(null); };
	img.src = src;
}

function designIngestDrawUnderlay() {
	var canvas = document.getElementById('design_underlay');
	if (!canvas) { return; }
	var ctx = canvas.getContext('2d');
	if (!ctx) { return; }
	ctx.setTransform(1, 0, 0, 1, 0, 0);
	ctx.clearRect(0, 0, canvas.width, canvas.height);
	var under = designIngestUnderlay();
	var cal = designIngestCalib();
	if (!under || !under.src || under.visible === 0) { return; }
	var finish = function (img) {
		if (!img) { return; }
		ctx.clearRect(0, 0, canvas.width, canvas.height);
		if (cal) {
			var m = designIngestRotateMatrix(cal);
			ctx.setTransform(m.a, m.b, m.c, m.d, m.e, m.f);
		}
		else {
			// uncalibrated: one picture pixel is one canvas unit
			ctx.setTransform(1, 0, 0, 1, 0, 0);
		}
		ctx.globalAlpha = (under.opacity != null) ? Number(under.opacity) : 0.6;
		ctx.drawImage(img, 0, 0);
		ctx.globalAlpha = 1;
		ctx.setTransform(1, 0, 0, 1, 0, 0);
	};
	if (designIngestState.image && designIngestState.imageSrc === under.src) { finish(designIngestState.image); return; }
	designIngestLoadImage(under.src, function (img) {
		designIngestState.image = img;
		designIngestState.imageSrc = under.src;
		finish(img);
	});
}

function designIngestTakeDocument(response) {
	if (!response || !response.ok) { return; }
	if (response.document && typeof designState !== 'undefined') {
		designState.doc = response.document;
		if (typeof designSave === 'function') { try { designSave(); } catch (e) { /* saved on the next Save */ } }
	}
	if (typeof designDrawSketch === 'function') { try { designDrawSketch(); } catch (e) { /* ignore */ } }
}

function designIngestSetUnderlay(src, name, img) {
	designIngestState.image = img || null;
	designIngestState.imageSrc = src;
	designIngestPost({
		op: 'underlay', src: src, name: name || '',
		width_px: img ? img.width : undefined, height_px: img ? img.height : undefined
	}, function (response) {
		if (!response || !response.ok) {
			designIngestSay((response && (response.message || response.error)) || designIngestT('The underlay could not be added.'));
			return;
		}
		designIngestTakeDocument(response);
		designIngestRefresh();
		designIngestSay(designIngestT('Underlay added. Now calibrate: pick two points and type the real distance.'));
	});
}

function designIngestCalibrate() {
	var p1 = String($('#design_ingest_p1').val() || '').split(',');
	var p2 = String($('#design_ingest_p2').val() || '').split(',');
	if (p1.length < 2 || p2.length < 2) {
		designIngestSay(designIngestT('Pick two points on the picture (or type p1 and p2) and the real distance between them.'));
		return;
	}
	designIngestPost({
		op: 'calibrate',
		p1: { x: parseFloat(p1[0]), y: parseFloat(p1[1]) },
		p2: { x: parseFloat(p2[0]), y: parseFloat(p2[1]) },
		distance: parseFloat($('#design_ingest_distance').val()),
		unit: String($('#design_ingest_unit').val() || 'cm')
	}, function (response) {
		if (!response || !response.ok) {
			designIngestSay((response && (response.message || response.error)) || designIngestT('The calibration was refused.'));
			return;
		}
		designIngestTakeDocument(response);
		designIngestRefresh();
	});
}

function designIngestPickClick(ev) {
	if (!designIngestState.picking) { return; }
	var canvas = document.getElementById('design_sketch_canvas');
	if (!canvas) { return; }
	var rect = canvas.getBoundingClientRect();
	var sx = rect.width ? canvas.width / rect.width : 1;
	var sy = rect.height ? canvas.height / rect.height : 1;
	var pt = { x: (ev.clientX - rect.left) * sx, y: (ev.clientY - rect.top) * sy };
	var cal = designIngestCalib();
	if (cal) {
		// the click is in the calibrated millimetre frame; convert back to
		// picture pixels so a recalibration starts from picture coordinates
		var s = Number(cal.mm_per_px || 0);
		if (s > 0) {
			var m = designIngestRotateMatrix(cal);
			// inverse of the affine map: solve [a c; b d] * px + [e; f] = mm
			var det = m.a * m.d - m.b * m.c;
			if (Math.abs(det) > 1e-12) {
				var dx = pt.x - m.e, dy = pt.y - m.f;
				pt = { x: (m.d * dx - m.c * dy) / det, y: (-m.b * dx + m.a * dy) / det };
			}
		}
	}
	designIngestState.pickPx.push(pt);
	var text = Math.round(pt.x * 10) / 10 + ',' + Math.round(pt.y * 10) / 10;
	if (designIngestState.pickPx.length === 1) {
		$('#design_ingest_p1').val(text);
		designIngestSay(designIngestT('First point set. Click the second point.'));
	}
	else {
		$('#design_ingest_p2').val(text);
		designIngestState.picking = false;
		designIngestState.pickPx = [];
		$('.design_ingest_pick').removeClass('active');
		designIngestSay(designIngestT('Two points set. Type the real distance between them and press Calibrate.'));
	}
}

function designIngestTrace() {
	var under = designIngestUnderlay();
	var cal = designIngestCalib();
	if (!cal) {
		designIngestSay(designIngestT('Calibrate the underlay first: pick two points and type the real distance.'));
		return;
	}
	if (!under || !under.src) {
		designIngestSay(designIngestT('Add a photo or drawing as the underlay first.'));
		return;
	}
	if (designIngestState.busy) { return; }
	designIngestState.busy = true;
	designIngestSay(designIngestT('Tracing the underlay locally...'));
	var img = designIngestState.image;
	var run = function (picture) {
		if (!picture) {
			designIngestState.busy = false;
			designIngestSay(designIngestT('The underlay picture did not load; try adding it again.'));
			return;
		}
		var w = picture.width, h = picture.height;
		if (w * h > 160000) {
			var f = Math.sqrt(160000 / (w * h));
			w = Math.max(1, Math.round(w * f)); h = Math.max(1, Math.round(h * f));
		}
		var scratch = document.createElement('canvas');
		scratch.width = w; scratch.height = h;
		var sctx = scratch.getContext('2d');
		var data = null;
		try {
			sctx.drawImage(picture, 0, 0, w, h);
			var px = sctx.getImageData(0, 0, w, h).data;
			data = new Array(w * h);
			for (var i = 0; i < w * h; i++) {
				data[i] = Math.round(0.299 * px[i * 4] + 0.587 * px[i * 4 + 1] + 0.114 * px[i * 4 + 2]);
			}
		}
		catch (e) { data = null; }
		if (!data) {
			designIngestState.busy = false;
			designIngestSay(designIngestT('The browser refused to read the picture pixels; export the picture as a file and add it again.'));
			return;
		}
		// The grid was scaled to fit the scratch canvas: send it with the same
		// scaled calibration so the traced millimetres stay true to the picture,
		// then put the picture's own calibration back before the document is kept.
		var scale = picture.width / w;
		var scaled = $.extend({}, cal);
		scaled.p1 = { x: Number(cal.p1.x) / scale, y: Number(cal.p1.y) / scale };
		scaled.p2 = { x: Number(cal.p2.x) / scale, y: Number(cal.p2.y) / scale };
		scaled.mm_per_px = Number(cal.mm_per_px) * scale;
		var workDoc = designIngestDoc();
		try { workDoc = JSON.parse(JSON.stringify(workDoc)); } catch (e) { /* use as is */ }
		workDoc.ingest = workDoc.ingest || {};
		workDoc.ingest.calibration = scaled;
		$.ajax({
			url: '/manager/design/ingest',
			type: 'POST',
			dataType: 'json',
			data: { request: JSON.stringify({
				op: 'trace', grid: { w: w, h: h, data: data },
				threshold: parseInt($('#design_ingest_threshold').val(), 10) || 128,
				session: (typeof designState !== 'undefined' ? designState.session || '' : ''),
				document: workDoc
			}) },
			success: function (response) {
				designIngestState.busy = false;
				_ingest_trace_done(response, cal);
			},
			error: function () {
				designIngestState.busy = false;
				designIngestSay(designIngestT('The ingest route is not available.'));
			}
		});
	};
	if (img) { run(img); }
	else { designIngestLoadImage(under.src, function (loaded) { designIngestState.image = loaded; designIngestState.imageSrc = under.src; run(loaded); }); }
}

// The trace answered a document traced with the downscaled grid's calibration;
// the candidate millimetres are already true to the picture, so only the
// picture's own calibration is put back on the document before it is kept.
function _ingest_trace_done(response, cal) {
	if (!response || !response.ok) {
		designIngestSay((response && (response.message || response.error)) || designIngestT('The trace found nothing to trace.'));
		return;
	}
	var doc = response.document;
	if (doc && doc.ingest && typeof doc.ingest === 'object' && cal) {
		doc.ingest.calibration = cal;
	}
	if (doc && typeof designState !== 'undefined') {
		designState.doc = doc;
		if (typeof designSave === 'function') { try { designSave(); } catch (e) { /* ignore */ } }
	}
	designIngestRefresh();
	designIngestSay(designIngestT('Traced into candidate geometry. Accept, correct or discard it below.'));
}

function designIngestVision() {
	var cal = designIngestCalib();
	if (!cal) {
		designIngestSay(designIngestT('Calibrate the underlay first: pick two points and type the real distance.'));
		return;
	}
	if (designIngestState.busy) { return; }
	designIngestState.busy = true;
	designIngestSay(designIngestT('Asking the vision model to read the picture...'));
	designIngestPost({ op: 'vision' }, function (response) {
		designIngestState.busy = false;
		if (!response || !response.ok) {
			designIngestSay((response && (response.message || response.error)) || designIngestT('The vision read did not answer.'));
			return;
		}
		designIngestTakeDocument(response);
		designIngestRefresh();
		designIngestSay(designIngestT('Vision read landed as candidate geometry. Accept, correct or discard it below.'));
	});
}

function designIngestRenderCandidates(list) {
	var host = document.getElementById('design_ingest_candidates');
	if (!host) { return; }
	host.innerHTML = '';
	var pending = (list || []).filter(function (c) { return c && c.status === 'pending'; });
	if (!pending.length) { return; }
	var head = document.createElement('div');
	head.className = 'design_hint_line';
	head.textContent = designIngestT('Candidate geometry') + ' (' + pending.length + ')';
	host.appendChild(head);
	pending.forEach(function (c) {
		var row = document.createElement('div');
		row.className = 'design_ingest_candidate';
		row.setAttribute('data-id', c.id);
		var label = document.createElement('div');
		label.className = 'design_ingest_candidate_text';
		label.textContent = c.id + ' \u00b7 ' + (c.source || '') + ' \u00b7 ' + ((c.primitives || []).length) + ' ' + designIngestT('primitives');
		row.appendChild(label);
		var accept = document.createElement('button');
		accept.className = 'button design_ingest_accept hover';
		accept.setAttribute('data-id', c.id);
		accept.textContent = designIngestT('Accept');
		row.appendChild(accept);
		var correct = document.createElement('button');
		correct.className = 'button design_ingest_correct hover';
		correct.setAttribute('data-id', c.id);
		correct.textContent = designIngestT('Correct');
		row.appendChild(correct);
		var discard = document.createElement('button');
		discard.className = 'button design_ingest_discard hover';
		discard.setAttribute('data-id', c.id);
		discard.textContent = designIngestT('Discard');
		row.appendChild(discard);
		host.appendChild(row);
	});
}

function designIngestAccept(id, primitives) {
	var req = { op: 'accept', id: id };
	if (primitives) { req.primitives = primitives; }
	designIngestPost(req, function (response) {
		if (!response || !response.ok) {
			designIngestSay((response && (response.message || response.error)) || designIngestT('The candidate could not be accepted.'));
			return;
		}
		designIngestTakeDocument(response);
		designIngestRefresh();
		designIngestSay(designIngestT('Accepted into the sketch layer.'));
	});
}

function designIngestCorrect(id) {
	var doc = designIngestDoc();
	var list = (doc && doc.ingest && doc.ingest.candidates) || [];
	var found = null;
	list.forEach(function (c) { if (c && c.id === id) { found = c; } });
	if (!found) { return; }
	if (typeof jawnosPrompt !== 'function') { return; }
	jawnosPrompt(designIngestT('Edit the primitives (JSON, millimetres) then OK to accept the correction'), JSON.stringify(found.primitives || []), function (typed) {
		if (typed == null) { return; }
		var prims = null;
		try { prims = JSON.parse(typed); } catch (e) { prims = null; }
		if (!prims || !prims.length) {
			designIngestSay(designIngestT('That is not a JSON list of primitives; nothing was changed.'));
			return;
		}
		designIngestAccept(id, prims);
	});
}

function designIngestDiscard(id) {
	designIngestPost({ op: 'discard', id: id }, function (response) {
		if (!response || !response.ok) {
			designIngestSay((response && (response.message || response.error)) || designIngestT('The candidate could not be discarded.'));
			return;
		}
		designIngestTakeDocument(response);
		designIngestRefresh();
		designIngestSay(designIngestT('Candidate discarded; the sketch layer was not touched.'));
	});
}

function designIngestInit() {
	if (typeof $ === 'undefined' || !$('#design').length) { return; }
	designIngestEnsure();
}

$(document).on('change', '#design_ingest_file', function () {
	var file = this.files && this.files[0];
	if (!file) { return; }
	var reader = new FileReader();
	reader.onload = function () {
		var src = String(reader.result || '');
		designIngestLoadImage(src, function (img) {
			designIngestSetUnderlay(src, file.name || '', img);
		});
	};
	reader.readAsDataURL(file);
});
$(document).on('click', '.design_ingest_rotate_apply', function () {
	designIngestPost({ op: 'underlay', rotation_deg: parseFloat($('#design_ingest_rotate').val()) || 0 }, function (response) {
		if (!response || !response.ok) {
			designIngestSay((response && (response.message || response.error)) || designIngestT('The underlay could not be rotated.'));
			return;
		}
		designIngestTakeDocument(response);
		designIngestRefresh();
	});
});
$(document).on('click', '.design_ingest_pick', function () {
	designIngestState.picking = !designIngestState.picking;
	designIngestState.pickPx = [];
	$(this).toggleClass('active', designIngestState.picking);
	designIngestSay(designIngestState.picking
		? designIngestT('Click the first calibration point on the picture.')
		: designIngestT('Picking cancelled.'));
});
$(document).on('click', '#design_sketch_canvas', function (ev) { designIngestPickClick(ev); });
$(document).on('click', '.design_ingest_calibrate', function () { designIngestCalibrate(); });
$(document).on('click', '.design_ingest_trace', function () { designIngestTrace(); });
$(document).on('click', '.design_ingest_vision', function () { designIngestVision(); });
$(document).on('click', '.design_ingest_accept', function () { designIngestAccept($(this).attr('data-id')); });
$(document).on('click', '.design_ingest_correct', function () { designIngestCorrect($(this).attr('data-id')); });
$(document).on('click', '.design_ingest_discard', function () { designIngestDiscard($(this).attr('data-id')); });

if (typeof designInit === 'function' && !designInit.designIngestWrapped) {
	var _designIngestBaseInit = designInit;
	designInit = function () {
		var out = _designIngestBaseInit.apply(this, arguments);
		designIngestInit();
		return out;
	};
	designInit.designIngestWrapped = true;
}
if (typeof $ === 'function') {
	$(function () { designIngestInit(); });
}

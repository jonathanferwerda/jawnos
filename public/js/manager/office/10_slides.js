// --- the Presentation surface: edit a house deck of slides ------------------
// The model is the server's {schema:1, size:{w,h}, theme:{background,ink,
// accent}, slides:[{id, layout, background, notes, shapes:[...]}]}. A shape
// is a title or text box ({type:'title'|'text', text}) or an image
// ({type:'image', alt, marker|src|asset}) — a Marker drawing inserts as a
// marker image naming the drawing it came from (gallery file ids or a Marker
// session), so a deck feeds from the Marker app without copying pixels into
// the model. The server shape-checks decks on save (manager_office.pm) and
// never renders them; this file renders with createElement/textContent only,
// edits title/text/notes as textareas that write the model on input, and
// saves version-checked like the grid and Writer (a 409 latches a conflict
// until Reload). Present mode shows the active slide full-stage with
// Previous/Next (and arrow keys / Escape). A loose .pptx imports into a house
// deck (Import PPTX, 11_pptx.js) and a deck exports back to .pptx here;
// macro and legacy files stay preview-only.

// officeSlidesEdit, officeSlidesVariables and
// officeSlidesPendingSaveCallbacks are per window accessors from office.js:
// each Office window owns its Slides editor and its dirty state.

// --- pure model helpers (pinned by t/office-slides.t) -------------------------

function officeSlidesCollectIds(model, used) {
	var slides = (model && Array.isArray(model.slides)) ? model.slides : [];
	slides.forEach(function(slide) {
		if (!slide || typeof slide !== 'object') { return; }
		if (slide.id) { used[String(slide.id)] = true; }
		var shapes = Array.isArray(slide.shapes) ? slide.shapes : [];
		shapes.forEach(function(shape) {
			if (shape && shape.id) { used[String(shape.id)] = true; }
		});
	});
	return used;
}

function officeSlidesNextId(model, prefix, extraIds) {
	var used = officeSlidesCollectIds(model, {});
	if (Array.isArray(extraIds)) {
		extraIds.forEach(function(id) { used[String(id)] = true; });
	}
	var n = 1;
	while (used[prefix + n]) { n++; }
	return prefix + n;
}

function officeSlidesBlankSlide(model) {
	var shapeIds = [];
	var titleId = officeSlidesNextId(model, 'x', shapeIds);
	shapeIds.push(titleId);
	var textId = officeSlidesNextId(model, 'x', shapeIds);
	shapeIds.push(textId);
	return {
		id: officeSlidesNextId(model, 's', shapeIds),
		layout: 'title-body',
		background: '',
		notes: '',
		shapes: [
			{ id: titleId, type: 'title', text: '' },
			{ id: textId, type: 'text', text: '' }
		]
	};
}

function officeSlidesBlankModel() {
	var model = { schema: 1, size: { w: 1280, h: 720 }, theme: { background: '#ffffff', ink: '#111827', accent: '#3b7ddd' }, slides: [] };
	model.slides.push(officeSlidesBlankSlide(model));
	return model;
}

function officeSlidesIsColour(value) {
	return typeof value === 'string' && /^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.test(value);
}

function officeSlidesSanitize(model) {
	if (!model || typeof model !== 'object' || Array.isArray(model)) {
		return officeSlidesBlankModel();
	}
	if (typeof model.schema !== 'number') { model.schema = 1; }
	if (!model.size || typeof model.size !== 'object' || Array.isArray(model.size)) {
		model.size = { w: 1280, h: 720 };
	}
	if (!model.theme || typeof model.theme !== 'object' || Array.isArray(model.theme)) {
		model.theme = { background: '#ffffff', ink: '#111827', accent: '#3b7ddd' };
	}
	if (!Array.isArray(model.slides) || !model.slides.length) {
		model.slides = [officeSlidesBlankSlide(model)];
	}
	model.slides = model.slides.slice(0, 200);
	var layouts = { title: true, 'title-body': true, blank: true };
	model.slides.forEach(function(slide, slideIndex) {
		if (!slide || typeof slide !== 'object' || Array.isArray(slide)) {
			model.slides[slideIndex] = { id: officeSlidesNextId(model, 's'), layout: 'blank', background: '', notes: '', shapes: [] };
			return;
		}
		if (typeof slide.id !== 'string' || !slide.id) { slide.id = officeSlidesNextId(model, 's'); }
		if (!layouts[slide.layout]) { slide.layout = 'title-body'; }
		if (slide.background !== '' && !officeSlidesIsColour(slide.background)) { slide.background = ''; }
		if (typeof slide.background !== 'string') { slide.background = ''; }
		if (typeof slide.notes !== 'string') { slide.notes = ''; }
		if (slide.notes.length > 10000) { slide.notes = slide.notes.slice(0, 10000); }
		if (!Array.isArray(slide.shapes)) { slide.shapes = []; }
		slide.shapes = slide.shapes.slice(0, 50);
		var kept = [];
		slide.shapes.forEach(function(shape) {
			if (!shape || typeof shape !== 'object' || Array.isArray(shape)) { return; }
			if (typeof shape.id !== 'string' || !shape.id) { shape.id = officeSlidesNextId(model, 'x'); }
			if (shape.type !== 'title' && shape.type !== 'text' && shape.type !== 'image' &&
					shape.type !== 'table' && shape.type !== 'chart' && shape.type !== 'group') {
				shape.type = 'text';
			}
			if (shape.type === 'group') {
				if (shape.pos) {
					var groupPos = officeSlidesClampPos(shape.pos);
					if (groupPos) { shape.pos = groupPos; }
					else { delete shape.pos; }
				}
				if (!Array.isArray(shape.children)) { return; }
				// Clean children through the same sanitizer on a scratch model,
				// then re-home any ids that collide with the outer model.
				var fakeModel = officeSlidesSanitize({ slides: [ { shapes: shape.children } ] });
				var cleanKids = fakeModel.slides[0].shapes.slice(0, 50);
				var outerIds = officeSlidesCollectIds(model, {});
				cleanKids.forEach(function(kid) {
					if (kid.id && outerIds[String(kid.id)]) {
						kid.id = officeSlidesNextId(model, 'x');
					}
					if (kid.id) { outerIds[String(kid.id)] = true; }
				});
				if (!cleanKids.length) { return; }
				shape.children = cleanKids;
				delete shape.text;
				delete shape.rows;
				delete shape.marker;
				delete shape.src;
				delete shape.asset;
				kept.push(shape);
				return;
			}
			if (shape.pos) {
				var clampedPos = officeSlidesClampPos(shape.pos);
				if (clampedPos) { shape.pos = clampedPos; }
				else { delete shape.pos; }
			}
			if (shape.type === 'table') {
				var cleanRows = [];
				(Array.isArray(shape.rows) ? shape.rows : []).slice(0, 100).forEach(function(rowIn) {
					if (!Array.isArray(rowIn)) { return; }
					var cells = rowIn.slice(0, 20).map(function(cellIn) {
						var text = (cellIn && typeof cellIn.text === 'string') ? cellIn.text : '';
						return { text: text.slice(0, 2000) };
					});
					if (cells.length) { cleanRows.push(cells); }
				});
				if (!cleanRows.length) { return; }
				shape.rows = cleanRows;
				delete shape.text;
				delete shape.marker;
				delete shape.src;
				delete shape.asset;
				kept.push(shape);
				return;
			}
			if (shape.type === 'chart') {
				if (shape.chart !== 'bar' && shape.chart !== 'line' && shape.chart !== 'pie' && shape.chart !== 'scatter') { shape.chart = 'bar'; }
				if (typeof shape.title !== 'string') { shape.title = ''; }
				shape.title = shape.title.slice(0, 200);
				if (!Array.isArray(shape.categories)) { shape.categories = []; }
				shape.categories = shape.categories.slice(0, 50).map(function(cat) {
					return String(cat === null || cat === undefined ? '' : cat).slice(0, 100);
				});
				if (!Array.isArray(shape.series)) { shape.series = []; }
				var cleanSeries = [];
				shape.series.slice(0, 10).forEach(function(ser) {
					if (!ser || typeof ser !== 'object') { return; }
					var values = (Array.isArray(ser.values) ? ser.values : []).slice(0, 50).map(function(v) {
						var n = Number(v);
						return isFinite(n) ? n : 0;
					});
					var xvalues = null;
					if (Array.isArray(ser.xvalues)) {
						xvalues = ser.xvalues.slice(0, 50).map(function(v) {
							var n = Number(v);
							return isFinite(n) ? n : 0;
						});
					}
					if (values.length) {
						var cleanSer = { name: String(ser.name || '').slice(0, 100), values: values };
						if (xvalues && xvalues.length) { cleanSer.xvalues = xvalues; }
						cleanSeries.push(cleanSer);
					}
				});
				shape.series = cleanSeries;
				if (!shape.categories.length || !shape.series.length) { return; }
				delete shape.text;
				delete shape.marker;
				delete shape.src;
				delete shape.asset;
				kept.push(shape);
				return;
			}
			if (shape.type === 'image') {
				if (typeof shape.alt !== 'string') { shape.alt = ''; }
				if (shape.alt.length > 512) { shape.alt = shape.alt.slice(0, 512); }
				var hasSource = (shape.marker && typeof shape.marker === 'object' && typeof shape.marker.image === 'string' && shape.marker.image)
					|| (typeof shape.src === 'string' && shape.src)
					|| (typeof shape.asset === 'string' && shape.asset);
				if (!hasSource) { return; }
				// Exactly one source survives, in marker, src, asset order.
				if (shape.marker && typeof shape.marker === 'object' && typeof shape.marker.image === 'string' && shape.marker.image) {
					delete shape.src;
					delete shape.asset;
				}
				else if (typeof shape.src === 'string' && shape.src) {
					delete shape.marker;
					delete shape.asset;
				}
				else {
					delete shape.marker;
					delete shape.src;
				}
				delete shape.text;
			}
			else {
				if (typeof shape.text !== 'string') { shape.text = ''; }
				if (shape.text.length > 10000) { shape.text = shape.text.slice(0, 10000); }
				delete shape.marker;
				delete shape.src;
				delete shape.asset;
			}
			kept.push(shape);
		});
		slide.shapes = kept;
	});
	return model;
}

function officeSlidesAddSlide(model) {
	if (!model || typeof model !== 'object') { return -1; }
	if (!Array.isArray(model.slides)) { model.slides = []; }
	if (model.slides.length >= 200) { return -1; }
	model.slides.push(officeSlidesBlankSlide(model));
	return model.slides.length - 1;
}

function officeSlidesDeleteSlide(model, index) {
	if (!model || !Array.isArray(model.slides)) { return false; }
	var i = Math.floor(Number(index));
	if (!isFinite(i) || i < 0 || i >= model.slides.length || model.slides.length <= 1) { return false; }
	model.slides.splice(i, 1);
	return true;
}

function officeSlidesMoveSlide(model, index, direction) {
	if (!model || !Array.isArray(model.slides)) { return -1; }
	var i = Math.floor(Number(index));
	var step = (Number(direction) < 0) ? -1 : 1;
	var target = i + step;
	if (!isFinite(i) || i < 0 || i >= model.slides.length || target < 0 || target >= model.slides.length) { return -1; }
	var held = model.slides[i];
	model.slides[i] = model.slides[target];
	model.slides[target] = held;
	return target;
}

function officeSlidesFindShape(slide, shapeId) {
	if (!slide || !Array.isArray(slide.shapes)) { return null; }
	for (var i = 0; i < slide.shapes.length; i++) {
		if (slide.shapes[i] && String(slide.shapes[i].id) === String(shapeId)) { return slide.shapes[i]; }
	}
	return null;
}

// Group children live one level down: find a shape anywhere in the slide
// (its pos fractions are relative to its container — the group for a child).
function officeSlidesFindShapeDeep(slide, shapeId) {
	if (!slide) { return null; }
	var direct = officeSlidesFindShape(slide, shapeId);
	if (direct) { return direct; }
	var search = function(list) {
		var shapes = Array.isArray(list) ? list : [];
		for (var i = 0; i < shapes.length; i++) {
			var shape = shapes[i];
			if (!shape || typeof shape !== 'object') { continue; }
			if (String(shape.id) === String(shapeId)) { return shape; }
			if (shape.type === 'group') {
				var hit = search(shape.children);
				if (hit) { return hit; }
			}
		}
		return null;
	};
	return search(slide.shapes);
}

function officeSlidesCollectCharts(slide) {
	var out = [];
	var walk = function(list) {
		(list || []).forEach(function(shape) {
			if (!shape || typeof shape !== 'object') { return; }
			if (shape.type === 'chart') { out.push(shape); }
			if (shape.type === 'group') { walk(shape.children); }
		});
	};
	if (slide) { walk(slide.shapes); }
	return out;
}

function officeSlidesSetShapeText(model, slideIndex, shapeId, text) {
	if (!model || !Array.isArray(model.slides)) { return false; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	// Deep: a grouped shape's words are its own, edited through the group.
	var shape = officeSlidesFindShapeDeep(slide, shapeId);
	if (!shape || shape.type === 'image') { return false; }
	shape.text = String(text === null || text === undefined ? '' : text);
	return true;
}

function officeSlidesSlideTitle(slide) {
	if (!slide || !Array.isArray(slide.shapes)) { return ''; }
	for (var i = 0; i < slide.shapes.length; i++) {
		var shape = slide.shapes[i];
		if (shape && shape.type === 'title') { return String(shape.text || ''); }
	}
	for (var j = 0; j < slide.shapes.length; j++) {
		var other = slide.shapes[j];
		if (other && other.type === 'text') { return String(other.text || ''); }
	}
	return '';
}

// Insert a Marker drawing as an image shape. The marker names the drawing
// (file_uuid for a saved gallery drawing, session_uuid for a Marker session)
// and carries its picture URL (/file_open?... for gallery files, a data URL
// thumbnail for sessions) — the same source rules the server checks on save.
function officeSlidesAddMarkerImage(model, slideIndex, marker) {
	if (!model || !Array.isArray(model.slides) || !marker || typeof marker !== 'object') { return null; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	if (!slide) { return null; }
	if (!Array.isArray(slide.shapes)) { slide.shapes = []; }
	if (slide.shapes.length >= 50) { return null; }
	var image = (typeof marker.image === 'string') ? marker.image : '';
	var imageOk = /^\/file_open\?[\x20-\x7e]{1,2048}$/.test(image)
		|| /^data:image\/(?:png|jpe?g|gif|webp);base64,[A-Za-z0-9+\/=]+$/.test(image);
	if (!imageOk) { return null; }
	if (!marker.file_uuid && !marker.session_uuid) { return null; }
	var keptMarker = { image: image };
	if (marker.app) { keptMarker.app = String(marker.app).slice(0, 64); }
	if (marker.app_uuid) { keptMarker.app_uuid = String(marker.app_uuid).slice(0, 64); }
	if (marker.file_uuid) { keptMarker.file_uuid = String(marker.file_uuid).slice(0, 64); }
	if (marker.session_uuid) { keptMarker.session_uuid = String(marker.session_uuid).slice(0, 64); }
	if (marker.timestamp !== undefined && /^\d{1,16}$/.test(String(marker.timestamp))) {
		keptMarker.timestamp = String(marker.timestamp);
	}
	var shape = {
		id: officeSlidesNextId(model, 'x'),
		type: 'image',
		alt: String(marker.alt || '').slice(0, 512),
		marker: keptMarker
	};
	slide.shapes.push(shape);
	return shape;
}

// Insert an uploaded house asset as an image shape: the model keeps the
// office_asset id and the view/export resolve its bytes through 99977.
function officeSlidesAddAssetImage(model, slideIndex, assetId, alt) {
	if (!model || !Array.isArray(model.slides)) { return null; }
	if (typeof assetId !== 'string' || !/^[A-Za-z0-9_-]{1,64}$/.test(assetId)) { return null; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	if (!slide) { return null; }
	if (!Array.isArray(slide.shapes)) { slide.shapes = []; }
	if (slide.shapes.length >= 50) { return null; }
	var shape = {
		id: officeSlidesNextId(model, 'x'),
		type: 'image',
		alt: String(alt || '').slice(0, 512),
		asset: assetId
	};
	slide.shapes.push(shape);
	return shape;
}

// A fresh 2x2 table shape on a slide (the Add table button).
function officeSlidesAddTable(model, slideIndex) {
	if (!model || !Array.isArray(model.slides)) { return null; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	if (!slide) { return null; }
	if (!Array.isArray(slide.shapes)) { slide.shapes = []; }
	if (slide.shapes.length >= 50) { return null; }
	var shape = {
		id: officeSlidesNextId(model, 'x'),
		type: 'table',
		rows: [
			[ { text: 'Region' }, { text: 'Sales' } ],
			[ { text: '' }, { text: '' } ]
		]
	};
	slide.shapes.push(shape);
	return shape;
}

function officeSlidesDeleteShape(model, slideIndex, shapeId) {
	if (!model || !Array.isArray(model.slides)) { return false; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	if (!slide || !Array.isArray(slide.shapes)) { return false; }
	var removeFrom = function(list) {
		if (!Array.isArray(list)) { return false; }
		for (var i = 0; i < list.length; i++) {
			if (list[i] && String(list[i].id) === String(shapeId)) {
				list.splice(i, 1);
				return true;
			}
		}
		for (var j = 0; j < list.length; j++) {
			if (list[j] && list[j].type === 'group' && removeFrom(list[j].children)) { return true; }
		}
		return false;
	};
	return removeFrom(slide.shapes);
}

function officeSlidesChartMax(shape) {
	var max = 0;
	var series = (shape && Array.isArray(shape.series)) ? shape.series : [];
	series.forEach(function(ser) {
		(Array.isArray(ser.values) ? ser.values : []).forEach(function(v) {
			var n = Math.abs(Number(v) || 0);
			if (n > max) { max = n; }
		});
	});
	return max > 0 ? max : 1;
}

var officeSlidesChartColours = ['#3b7ddd', '#ed7d31', '#a5a5a5', '#ffc000', '#5b9bd5', '#70ad47'];

// Content shapes (image/table/chart) share the content band in order — the
// same bands the PPTX exporter and PDF export use, so WYSIWYG holds.
// Shapes with an explicit pos keep it and take no band space.
function officeSlidesContentBands(slide) {
	var bands = {};
	var shapes = (slide && Array.isArray(slide.shapes)) ? slide.shapes : [];
	var content = shapes.filter(function(s) {
		return s && !s.pos && (s.type === 'image' || s.type === 'table' || s.type === 'chart');
	});
	var n = Math.max(1, content.length);
	content.forEach(function(shape, i) {
		bands[String(shape.id)] = { y: 0.28 + (0.64 / n) * i, h: 0.64 / n };
	});
	return bands;
}

// --- free positioning --------------------------------------------------------
// shape.pos is {x,y,w,h} as fractions of the slide (inside it). Without it a
// shape sits in its surface default box: title/text bands, and content
// shapes share the content bands above. ClampPos is the one repair point
// (editor, sanitizer and drag all go through it); it returns null for a
// missing or non-numeric box so callers can drop the pos instead.

function officeSlidesClampPos(pos) {
	if (!pos || typeof pos !== 'object') { return null; }
	var out = {};
	var keys = ['x', 'y', 'w', 'h'];
	for (var i = 0; i < keys.length; i++) {
		var n = Number(pos[keys[i]]);
		if (!isFinite(n)) { return null; }
		out[keys[i]] = n;
	}
	out.w = Math.max(0.05, Math.min(1, out.w));
	out.h = Math.max(0.04, Math.min(1, out.h));
	out.x = Math.max(0, Math.min(1 - out.w, out.x));
	out.y = Math.max(0, Math.min(1 - out.h, out.y));
	out.x = Math.round(out.x * 10000) / 10000;
	out.y = Math.round(out.y * 10000) / 10000;
	out.w = Math.round(out.w * 10000) / 10000;
	out.h = Math.round(out.h * 10000) / 10000;
	return out;
}

function officeSlidesShapeBox(slide, shape) {
	if (!slide || !shape) { return { x: 0.06, y: 0.28, w: 0.88, h: 0.62 }; }
	if (shape.pos) {
		var clamped = officeSlidesClampPos(shape.pos);
		if (clamped) { return clamped; }
	}
	if (shape.type === 'title') {
		return { x: 0.06, y: slide.layout === 'title' ? 0.38 : 0.08, w: 0.88, h: 0.22 };
	}
	if (shape.type === 'text') {
		return { x: 0.06, y: 0.34, w: 0.88, h: 0.58 };
	}
	var band = officeSlidesContentBands(slide)[String(shape.id)];
	if (band) { return { x: 0.06, y: band.y, w: 0.88, h: band.h }; }
	return { x: 0.06, y: 0.28, w: 0.88, h: 0.62 };
}

function officeSlidesSetShapePos(model, slideIndex, shapeId, pos) {
	if (!model || !Array.isArray(model.slides)) { return null; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	var shape = slide ? officeSlidesFindShapeDeep(slide, shapeId) : null;
	var clamped = shape ? officeSlidesClampPos(pos) : null;
	if (!shape || !clamped) { return null; }
	shape.pos = clamped;
	return clamped;
}

function officeSlidesApplyBox(holder, box) {
	if (!holder || !box) { return; }
	holder.style.left = (box.x * 100) + '%';
	holder.style.top = (box.y * 100) + '%';
	holder.style.width = (box.w * 100) + '%';
	holder.style.height = (box.h * 100) + '%';
	holder.style.right = 'auto';
	holder.style.bottom = 'auto';
}

// --- chart data ----------------------------------------------------------------
// The data editor mutates through these helpers only (the panel and the
// tests share them). Caps match the server's chart caps.

function officeSlidesFindChart(model, slideIndex, shapeId) {
	if (!model || !Array.isArray(model.slides)) { return null; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	var shape = slide ? officeSlidesFindShapeDeep(slide, shapeId) : null;
	return (shape && shape.type === 'chart') ? shape : null;
}

function officeSlidesAddChart(model, slideIndex) {
	if (!model || !Array.isArray(model.slides)) { return null; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	if (!slide) { return null; }
	if (!Array.isArray(slide.shapes)) { slide.shapes = []; }
	if (slide.shapes.length >= 50) { return null; }
	var shape = {
		id: officeSlidesNextId(model, 'x'),
		type: 'chart',
		chart: 'bar',
		title: '',
		categories: ['Category 1', 'Category 2'],
		series: [ { name: 'Series 1', values: [10, 20] } ]
	};
	slide.shapes.push(shape);
	return shape;
}

function officeSlidesChartAddCategory(model, slideIndex, shapeId) {
	var shape = officeSlidesFindChart(model, slideIndex, shapeId);
	if (!shape || !Array.isArray(shape.categories) || shape.categories.length >= 50) { return false; }
	shape.categories.push('Category ' + (shape.categories.length + 1));
	shape.series.forEach(function(ser) {
		ser.values.push(0);
		if (Array.isArray(ser.xvalues)) { ser.xvalues.push(0); }
	});
	return true;
}

function officeSlidesChartSetXValue(model, slideIndex, shapeId, seriesIndex, pointIndex, value) {
	var shape = officeSlidesFindChart(model, slideIndex, shapeId);
	var si = Math.floor(Number(seriesIndex));
	var pi = Math.floor(Number(pointIndex));
	if (!shape || !isFinite(si) || !isFinite(pi) || !shape.series[si] || pi < 0 || pi >= shape.series[si].values.length) { return false; }
	if (!Array.isArray(shape.series[si].xvalues)) {
		shape.series[si].xvalues = shape.series[si].values.map(function(_, idx) { return idx + 1; });
	}
	var n = Number(value);
	shape.series[si].xvalues[pi] = isFinite(n) ? n : 0;
	return true;
}

function officeSlidesChartAddSeries(model, slideIndex, shapeId) {
	var shape = officeSlidesFindChart(model, slideIndex, shapeId);
	if (!shape || !Array.isArray(shape.series) || shape.series.length >= 10) { return false; }
	var values = [];
	for (var i = 0; i < shape.categories.length; i++) { values.push(0); }
	var newSeries = { name: 'Series ' + (shape.series.length + 1), values: values };
	if (shape.chart === 'scatter') { newSeries.xvalues = values.slice(); }
	shape.series.push(newSeries);
	return true;
}

function officeSlidesChartDeleteCategory(model, slideIndex, shapeId, categoryIndex) {
	var shape = officeSlidesFindChart(model, slideIndex, shapeId);
	var index = Math.floor(Number(categoryIndex));
	if (!shape || !isFinite(index) || index < 0 || index >= shape.categories.length || shape.categories.length <= 1) { return false; }
	shape.categories.splice(index, 1);
	shape.series.forEach(function(ser) {
		ser.values.splice(index, 1);
		if (Array.isArray(ser.xvalues)) { ser.xvalues.splice(index, 1); }
	});
	return true;
}

function officeSlidesChartDeleteSeries(model, slideIndex, shapeId, seriesIndex) {
	var shape = officeSlidesFindChart(model, slideIndex, shapeId);
	var index = Math.floor(Number(seriesIndex));
	if (!shape || !isFinite(index) || index < 0 || index >= shape.series.length || shape.series.length <= 1) { return false; }
	shape.series.splice(index, 1);
	return true;
}

function officeSlidesChartSetValue(model, slideIndex, shapeId, seriesIndex, pointIndex, value) {
	var shape = officeSlidesFindChart(model, slideIndex, shapeId);
	var si = Math.floor(Number(seriesIndex));
	var pi = Math.floor(Number(pointIndex));
	if (!shape || !isFinite(si) || !isFinite(pi) || !shape.series[si] || pi < 0 || pi >= shape.series[si].values.length) { return false; }
	var n = Number(value);
	shape.series[si].values[pi] = isFinite(n) ? n : 0;
	return true;
}

function officeSlidesDuplicateSlide(model, slideIndex) {
	if (!model || !Array.isArray(model.slides) || model.slides.length >= 200) { return -1; }
	var index = Math.floor(Number(slideIndex));
	if (!isFinite(index) || index < 0 || index >= model.slides.length) { return -1; }
	var clone = null;
	try { clone = JSON.parse(JSON.stringify(model.slides[index])); }
	catch (e) { clone = null; }
	if (!clone) { return -1; }
	var used = officeSlidesCollectIds(model, {});
	var fresh = function(prefix) {
		var n = 1;
		while (used[prefix + n]) { n++; }
		var id = prefix + n;
		used[id] = true;
		return id;
	};
	clone.id = fresh('s');
	var renumber = function(list) {
		(list || []).forEach(function(shape) {
			if (!shape || typeof shape !== 'object') { return; }
			shape.id = fresh('x');
			if (shape.type === 'group') { renumber(shape.children); }
		});
	};
	renumber(clone.shapes);
	model.slides.splice(index + 1, 0, clone);
	return index + 1;
}

function officeSlidesMoveShape(model, slideIndex, shapeId, toEnd) {
	if (!model || !Array.isArray(model.slides)) { return false; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	if (!slide || !Array.isArray(slide.shapes)) { return false; }
	for (var i = 0; i < slide.shapes.length; i++) {
		if (slide.shapes[i] && String(slide.shapes[i].id) === String(shapeId)) {
			var held = slide.shapes.splice(i, 1)[0];
			if (toEnd) { slide.shapes.push(held); }
			else { slide.shapes.unshift(held); }
			return true;
		}
	}
	return false;
}

function officeSlidesEnsureLayoutShapes(model, slide) {
	if (!slide || !Array.isArray(slide.shapes)) { return; }
	var has = function(type) {
		return slide.shapes.some(function(shape) { return shape && shape.type === type; });
	};
	if ((slide.layout === 'title' || slide.layout === 'title-body') && !has('title')) {
		slide.shapes.unshift({ id: officeSlidesNextId(model, 'x'), type: 'title', text: '' });
	}
	if (slide.layout === 'title-body' && !has('text')) {
		slide.shapes.push({ id: officeSlidesNextId(model, 'x'), type: 'text', text: '' });
	}
}

// --- state ---------------------------------------------------------------------

function officeSlidesClose() {
	if (officeSlidesEdit && officeSlidesEdit.saveTimer) {
		clearTimeout(officeSlidesEdit.saveTimer);
	}
	if (officeSlidesEdit) {
		if (typeof officeSlidesHistorySnapshot == 'function') { officeSlidesHistorySnapshot(officeSlidesEdit); }
		// The window is going away with edits unsaved: leave them in this
		// browser so reopening the deck puts them back (12_documents.js).
		if (officeSlidesEdit.dirty && typeof jawnosDocPut == 'function') {
			jawnosDocPut(officeSlidesDocKey(officeSlidesEdit), officeSlidesEdit.model, officeSlidesDocBase(officeSlidesEdit));
		}
		if (typeof officeLocalCopyNotice == 'function') { officeLocalCopyNotice('', '', null); }
	}
	officeSlidesPendingSaveCallbacks = [];
	officeSlidesEdit = null;
}

// --- the local copy and the text history of a deck ---------------------------
// The deck writes its live model into the browser's document store as it is
// edited (12_documents.js) and puts it back over the same saved version on open.
// The base is the document's uuid and saved version, so a deck saved again
// elsewhere answers a different base: its newer model stays and the local copy
// is kept rather than laid over it.
//
// The slide text boxes and Speaker notes also share the text store
// (text_history.js): each box has a stable history key, its words are noted as
// they are typed, and a version is taken on leaving the box and before a save.
// History restores words only — a table, a chart, a picture or a shape's place
// is structure and stays exactly where it is.

function officeSlidesDocKey(state) {
	state = state || (typeof officeSlidesEdit !== 'undefined' ? officeSlidesEdit : null);
	return (state && state.uuid) ? ('office-slides:' + state.uuid) : '';
}

function officeSlidesDocBase(state) {
	state = state || (typeof officeSlidesEdit !== 'undefined' ? officeSlidesEdit : null);
	if (!state || !state.uuid) { return ''; }
	var version = (state.version === undefined || state.version === null) ? '' : String(state.version);
	return state.uuid + ':v' + version;
}

// A local copy is put back only over the saved version it was typed on.
function officeSlidesDocRestore(state, win, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function () {};
	if (!state || typeof jawnosDocGet !== 'function') { done(false); return; }
	var key = officeSlidesDocKey(state);
	if (!key) { done(false); return; }
	var base = officeSlidesDocBase(state);
	jawnosDocGet(key, function (rec) {
		if (officeSlidesEdit !== state) { done(false); return; }
		officeWindowBind(win);
		if (!rec || !rec.model || !Array.isArray(rec.model.slides)) { done(false); return; }
		if (String(rec.base || '') !== base) {
			// The saved deck moved on: its model stands and the copy waits.
			// Discard on the notice drops the copy for good (office.js).
			officeLocalCopyNotice(jawnosT('A local copy of this presentation from an earlier version is kept.'), key, win);
			done(false);
			return;
		}
		if (jawnosDocEqual(rec.model, state.model)) {
			jawnosDocClear(key);
			done(false);
			return;
		}
		officeSlidesSanitize(rec.model);
		state.model = rec.model;
		state.activeSlide = 0;
		officeSlidesMarkDirty();
		officeStatus(jawnosT('Restored the local copy of this presentation.'), false, win);
		done(true);
	});
}

// A save that wrote the whole live deck clears the local copy; a save with
// newer edits behind it keeps a copy of them over the saved version. Either way
// the kept-copy notice no longer describes what is stored.
function officeSlidesDocAfterSave(state, keep) {
	var key = officeSlidesDocKey(state);
	if (!key) { return; }
	if (typeof officeLocalCopyNotice == 'function') { officeLocalCopyNotice('', '', null); }
	if (keep) {
		if (typeof jawnosDocNote == 'function') { jawnosDocNote(key, state.model, officeSlidesDocBase(state)); }
		return;
	}
	if (typeof jawnosDocClear == 'function') { jawnosDocClear(key); }
}

// One key per text box, so a version list belongs to the words it came from:
// the slide's title or text shape, or the slide's Speaker notes.
function officeSlidesHistoryKey(state, slideIndex, shapeId, notes) {
	state = state || (typeof officeSlidesEdit !== 'undefined' ? officeSlidesEdit : null);
	if (!state || !state.uuid) { return ''; }
	var index = Math.max(0, Math.floor(Number(slideIndex) || 0));
	var head = 'office-slides:' + state.uuid + ':s' + index;
	return notes ? (head + ':notes') : (head + ':shape:' + String(shapeId || ''));
}

// Every text box of a slide, in one walk: its own title and text shapes and,
// nested as deep as the deck groups them, the text boxes inside a group. The
// person types in a grouped text box exactly as in any other, so the words, the
// drafts and the versions are all read through here.
function officeSlidesWalkTextShapes(slide, visit) {
	if (!slide || typeof visit !== 'function') { return; }
	var walk = function(list) {
		(Array.isArray(list) ? list : []).forEach(function(shape) {
			if (!shape || typeof shape !== 'object') { return; }
			if (shape.type === 'title' || shape.type === 'text') { visit(shape); }
			if (shape.type === 'group') { walk(shape.children); }
		});
	};
	walk(slide.shapes);
}

function officeSlidesHistoryText(state, slideIndex, shapeId, notes) {
	state = state || (typeof officeSlidesEdit !== 'undefined' ? officeSlidesEdit : null);
	var slide = (state && state.model && Array.isArray(state.model.slides))
		? state.model.slides[Math.floor(Number(slideIndex))]
		: null;
	if (!slide) { return ''; }
	if (notes) { return String(slide.notes || ''); }
	var shape = officeSlidesFindShapeDeep(slide, shapeId);
	return shape ? String(shape.text || '') : '';
}

// The words the box held when the deck was opened (or last saved): a draft is
// only put back over the same words.
function officeSlidesHistoryBase(state, key) {
	state = state || officeSlidesEdit;
	if (!state || !state.historyBases || !Object.prototype.hasOwnProperty.call(state.historyBases, key)) { return ''; }
	return String(state.historyBases[key] === null || state.historyBases[key] === undefined ? '' : state.historyBases[key]);
}

function officeSlidesHistoryBases(state) {
	state = state || officeSlidesEdit;
	if (!state) { return {}; }
	var out = {};
	var slides = (state.model && Array.isArray(state.model.slides)) ? state.model.slides : [];
	slides.forEach(function(slide, index) {
		if (!slide) { return; }
		out[officeSlidesHistoryKey(state, index, '', true)] = String(slide.notes || '');
		officeSlidesWalkTextShapes(slide, function(shape) {
			out[officeSlidesHistoryKey(state, index, shape.id, false)] = String(shape.text || '');
		});
	});
	state.historyBases = out;
	return out;
}

function officeSlidesHistorySnapshotField(state, slideIndex, shapeId, notes) {
	if (!state || typeof jawnosTextSnapshot !== 'function') { return; }
	var key = officeSlidesHistoryKey(state, slideIndex, shapeId, notes);
	var text = officeSlidesHistoryText(state, slideIndex, shapeId, notes);
	if (key && text) { jawnosTextSnapshot(key, text, true); }
}

function officeSlidesHistorySnapshot(state) {
	state = state || officeSlidesEdit;
	if (!state || !state.model) { return; }
	var slides = Array.isArray(state.model.slides) ? state.model.slides : [];
	slides.forEach(function(slide, index) {
		if (!slide) { return; }
		officeSlidesHistorySnapshotField(state, index, '', true);
		officeSlidesWalkTextShapes(slide, function(shape) {
			officeSlidesHistorySnapshotField(state, index, shape.id, false);
		});
	});
}

function officeSlidesHistoryClearDrafts(state) {
	state = state || officeSlidesEdit;
	if (!state || typeof jawnosTextDraftClear !== 'function') { return; }
	var slides = (state.model && Array.isArray(state.model.slides)) ? state.model.slides : [];
	slides.forEach(function(slide, index) {
		if (!slide) { return; }
		jawnosTextDraftClear(officeSlidesHistoryKey(state, index, '', true));
		officeSlidesWalkTextShapes(slide, function(shape) {
			jawnosTextDraftClear(officeSlidesHistoryKey(state, index, shape.id, false));
		});
	});
}

// Put one box's words back through the model, then re-render: the slide (and
// the next save) hold the restored text.
function officeSlidesHistoryApply(state, slideIndex, shapeId, notes, text) {
	if (!state || !state.model || !Array.isArray(state.model.slides)) { return false; }
	var slide = state.model.slides[Math.floor(Number(slideIndex))];
	if (!slide) { return false; }
	if (notes) { slide.notes = String(text === null || text === undefined ? '' : text); }
	else if (!officeSlidesSetShapeText(state.model, slideIndex, shapeId, text)) { return false; }
	officeSlidesMarkDirty();
	officeSlidesRender();
	return true;
}

function officeSlidesHistoryButton(field, shapeId) {
	var button = document.createElement('button');
	button.type = 'button';
	button.className = 'hover office_slides_history'
		+ (field === 'notes' ? ' office_slides_notes_history' : ' office_slides_shape_history');
	button.textContent = jawnosT('History');
	button.setAttribute('hint', jawnosT('History'));
	button.setAttribute('data-field', field);
	if (shapeId) { button.setAttribute('data-shape-id', String(shapeId)); }
	return button;
}

function officeSlidesLoadDocument(uuid, onDone) {
	var win = officeWindowBind();
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!uuid) {
		officeStatus(jawnosT('The saved presentation could not be loaded.'), true, win);
		done(false);
		return;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'GET',
		dataType: 'json',
		data: { uuid: uuid },
		success: function(response) {
			officeWindowBind(win);
			var doc = (response && response.document) || {};
			var model = response && response.model;
			if (!response || (response.status && response.status !== 'ok') || !model || !Array.isArray(model.slides)) {
				officeStatus((response && response.error) || jawnosT('The saved presentation could not be loaded.'), true, win);
				done(false);
				return;
			}
			officeSlidesSanitize(model);
			officeSlidesClose();
			officeSlidesEdit = {
				uuid: doc.uuid || uuid,
				version: doc.version !== undefined ? doc.version : (response.version !== undefined ? response.version : ''),
				title: doc.title || '',
				model: model,
				activeSlide: 0,
				dirty: false,
				saving: false,
				queued: false,
				queuedDirty: false,
				conflict: false,
				dirtySince: null,
				saveTimer: null,
				presenting: false,
				exporting: false,
				zoom: 1,
				variablesOpen: false,
				markerOpen: false,
				markerCache: null,
				markerLoaded: false
			};
			if (typeof officeRemember == 'function') { officeRemember('slides', officeSlidesEdit.uuid); }
			var state = officeSlidesEdit;
			var finishLoad = function () {
				officeWindowBind(win);
				if (officeSlidesEdit !== state) { return; }
				// The words each box was opened with, for the drafts' bases.
				officeSlidesHistoryBases(state);
				officeSlidesVariables = { list: [], tokens: {} };
				if (typeof officeFetchVariables == 'function') {
					var loadedUuid = state.uuid;
					officeFetchVariables(loadedUuid, function(vars) {
						officeWindowBind(win);
						if (officeSlidesEdit && officeSlidesEdit.uuid === loadedUuid) {
							officeSlidesVariables = vars;
							officeSlidesRender();
						}
					});
				}
				done(true);
			};
			// The server's deck is in place; a local copy from the same saved
			// version may replace it before it is first drawn.
			officeSlidesDocRestore(state, win, finishLoad);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The saved presentation could not be loaded.');
			officeStatus(message, true, win);
			done(false);
		}
	});
}

// Open a house deck with no loose file behind it (New, the Saved picker, a
// plain open that left off on Presentation).
function officeSlidesOpen(uuid, onDone) {
	var w = officeWindowBind();
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	if (typeof officeWriterClose == 'function') { officeWriterClose(); }
	var body = officePreviewBody(w);
	body.empty().append($('<div id="office_slides_mount"></div>'));
	officeSlidesLoadDocument(uuid, function(ok) {
		officeWindowBind(w);
		if (!ok) { done(false); return; }
		if (typeof officeSetHouseSelection == 'function') {
			officeSetHouseSelection('slides', officeSlidesEdit ? officeSlidesEdit.title : '');
		}
		officeSlidesRender();
		done(true);
	});
}

// A loose .pptx file previews read-only; Import PPTX makes an editable house
// deck from it (11_pptx.js parses; macro and legacy files stay preview-only),
// and the Saved presentations picker reopens one. Editing happens in
// #office_slides_mount, as with Writer.
function officeSlidesPreview(file, win) {
	var w = officeWindowBind(win);
	officeSlidesClose();
	var body = officePreviewBody(w);
	body.empty();
	var bar = document.createElement('div');
	bar.className = 'office_slides_toolbar';
	var ext = ((String(file || '').match(/\.([A-Za-z0-9]+)$/) || [])[1] || '').toLowerCase();
	var importButton = officeSlidesButton('office_slides_import', jawnosT('Import PPTX'));
	if (!/^pptx$/.test(ext)) {
		importButton.disabled = true;
		importButton.setAttribute('title', /pptm/i.test(ext)
			? jawnosT('Macro PowerPoint files cannot be imported.')
			: jawnosT('Only .pptx files can be imported.'));
	}
	bar.appendChild(importButton);
	var picker = document.createElement('select');
	picker.className = 'office_slides_docs';
	picker.setAttribute('aria-label', jawnosT('Saved presentations'));
	picker.setAttribute('hint', jawnosT('Saved presentations'));
	var placeholder = document.createElement('option');
	placeholder.value = '';
	placeholder.textContent = jawnosT('Saved presentations…');
	picker.appendChild(placeholder);
	bar.appendChild(picker);
	body.append(bar);
	var note = document.createElement('p');
	note.className = 'office_unavailable';
	note.textContent = jawnosT('This presentation file is read-only here. Press Import PPTX to make an editable house deck from it — slides, text, pictures and speaker notes carry over, and anything dropped is reported when the import finishes (macro and legacy files stay preview-only). Press New for a blank deck instead, or open a saved presentation from the picker.');
	body.append(note);
	$.ajax({
		url: '/manager/office_app/documents',
		type: 'GET',
		dataType: 'json',
		data: { kind: 'slides' },
		success: function(response) {
			if (!response || response.status !== 'ok' || !Array.isArray(response.documents)) { return; }
			response.documents.forEach(function(doc) {
				if (!doc || !doc.uuid) { return; }
				var label = doc.title || doc.uuid;
				if (doc.version !== undefined) { label += ' (v' + doc.version + ')'; }
				var option = document.createElement('option');
				option.value = doc.uuid;
				option.textContent = label;
				picker.appendChild(option);
			});
		},
		error: function() {}
	});
	$(picker).on('change', function() {
		var uuid = picker.value;
		if (!uuid) { return; }
		officeWindowBind(w);
		officeSlidesOpen(uuid);
	});

	function importPptx() {
		if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) { return; }
		var parseInPage = function(buffer, parsedOverride) {
			var runParse = function() {
				if (!window.JSZip && !parsedOverride) {
					officeStatus(jawnosT('The ZIP library did not load.'), true);
					return;
				}
				var loadPromise = null;
				if (parsedOverride) {
					loadPromise = { then: function(cb) { if (cb) { cb(null); } return { catch: function() {} }; } };
				}
				else {
					try { loadPromise = window.JSZip.loadAsync(buffer); }
					catch (e) { loadPromise = null; }
				}
				if (!loadPromise || typeof loadPromise.then != 'function') {
					officeStatus(jawnosT('The presentation could not be imported.'), true);
					return;
				}
				loadPromise.then(function(zip) {
					var parsedPromise = null;
					if (parsedOverride) {
						parsedPromise = { then: function(cb) { if (cb) { cb(parsedOverride); } return { catch: function() {} }; } };
					}
					else {
						try { parsedPromise = officePptxParse(zip); }
						catch (e) { parsedPromise = null; }
					}
					if (!parsedPromise || typeof parsedPromise.then != 'function') {
						officeStatus(jawnosT('The presentation could not be imported.'), true);
						return;
					}
					parsedPromise.then(function(parsed) {
						if (!parsed || parsed.error || parsed.refused || !parsed.model) {
							var message = (parsed && typeof parsed.error == 'string' && parsed.error)
								? parsed.error
								: jawnosT('The presentation could not be imported.');
							officeStatus(message, true);
							return;
						}
						var model = parsed.model;
						var countText = function(value, fallbackLabel) {
							if (typeof value == 'number' && value > 0) { return value + ' ' + fallbackLabel; }
							if (Array.isArray(value) && value.length) { return value.join(', '); }
							if (value && typeof value == 'object') {
								var parts = [];
								Object.keys(value).forEach(function(key) {
									var n = Number(value[key]);
									if (isFinite(n) && n > 0) { parts.push(n + ' ' + key); }
								});
								return parts.join(', ');
							}
							return '';
						};
						var importReport = model.importReport || {};
						var convertedText = countText(importReport.converted, jawnosT('features converted'));
						var droppedText = countText(importReport.dropped, jawnosT('features dropped'));
						var importText = jawnosT('Imported into Office as a house document.');
						if (convertedText) { importText += ' ' + jawnosT('Converted:') + ' ' + convertedText + '.'; }
						if (droppedText) { importText += ' ' + jawnosT('Some features were dropped:') + ' ' + droppedText + '.'; }
						var modelJson = '';
						try { modelJson = JSON.stringify(model); }
						catch (e) {
							officeStatus(jawnosT('The presentation could not be imported.'), true);
							return;
						}
						if (new Blob([modelJson]).size > 8 * 1024 * 1024) {
							officeStatus(jawnosT('That presentation is over the import size limits.'), true);
							return;
						}
						var base = String(file || '').split(/[\\/]/).pop() || '';
						base = base.replace(/\.[^.]*$/, '');
						if (!base) { base = 'presentation'; }
						var appointmentUuid = officeRoot().attr('data-appointment_uuid')
							|| ((typeof officeAppointmentUuid !== 'undefined') ? officeAppointmentUuid : '') || '';
						var data = {
							uuid: '',
							kind: 'slides',
							title: base,
							model: modelJson,
							source: appointmentUuid ? 'attachment' : 'import'
						};
						if (appointmentUuid) { data.appointment_uuid = appointmentUuid; }
						$.ajax({
							url: '/manager/office_app/document',
							type: 'POST',
							dataType: 'json',
							data: data,
							success: function(response) {
								officeWindowBind(w);
								if (!response || response.status !== 'ok') {
									officeStatus((response && response.error) || jawnosT('The presentation could not be imported.'), true);
									return;
								}
								var newUuid = response.uuid || '';
								if (!newUuid || typeof officeSlidesOpen != 'function') {
									officeStatus(jawnosT('The saved presentation could not be loaded.'), true);
									return;
								}
								officeSlidesOpen(newUuid, function(ok) {
									if (!ok) { return; }
									var existing = $(picker).find('option').filter(function() {
										return $(this).val() === newUuid;
									});
									if (!existing.length) {
										var label = base;
										if (response.version !== undefined) { label += ' (v' + response.version + ')'; }
										var option = document.createElement('option');
										option.value = newUuid;
										option.textContent = label;
										picker.appendChild(option);
									}
									officeStatus(importText);
								});
							},
							error: function(xhr) {
								officeWindowBind(w);
								var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The presentation could not be imported.');
								officeStatus(message, true);
							}
						});
					}).catch(function() {
						officeStatus(jawnosT('The presentation could not be imported.'), true);
					});
				}).catch(function() {
					officeStatus(jawnosT('The presentation could not be imported.'), true);
				});
			};
			if (parsedOverride) { runParse(); }
			else if (typeof officeEnsureZip != 'function') {
				officeStatus(jawnosT('The ZIP library did not load.'), true);
			}
			else {
				officeEnsureZip(runParse, function() {
					officeStatus(jawnosT('The ZIP library did not load.'), true);
				});
			}
		};
		officeFetch(file, function(buffer) {
			if (typeof officeParseWithWorker == 'function') {
				officeParseWithWorker('pptx', buffer, {}, function(result) {
					if (result && result.fallback) { parseInPage(buffer, null); return; }
					if (result && result.error) {
						officeStatus(result.error, true);
						return;
					}
					parseInPage(buffer, result);
				});
				return;
			}
			parseInPage(buffer, null);
		}, function() {
			officeStatus(jawnosT('The file could not be read.'), true);
		});
	}
	importButton.addEventListener('click', importPptx);
	officeStatus('');
}

// --- rendering -------------------------------------------------------------------

// label and hint arrive already translated (jawnosT at the call site), so
// every Slides control is a fixed label the Guide inventory can read.
function officeSlidesButton(cls, label, hint) {
	var btn = document.createElement('button');
	btn.type = 'button';
	btn.className = 'hover ' + cls;
	btn.textContent = label;
	btn.setAttribute('hint', hint || label);
	return btn;
}

// Present/chart rendering shows $variables resolved; editable textareas
// keep the stored tokens (see officeWriterRenderRuns for the same rule).
function officeSlidesResolve(text) {
	return (typeof officeVarResolveText == 'function')
		? officeVarResolveText(text, officeSlidesVariables.tokens)
		: String(text === null || text === undefined ? '' : text);
}

function officeSlidesShapeImageSrc(shape) {
	if (!shape) { return ''; }
	if (shape.marker && typeof shape.marker.image === 'string') { return shape.marker.image; }
	if (typeof shape.src === 'string' && shape.src) { return shape.src; }
	if (typeof shape.asset === 'string' && shape.asset) { return officeAssetUrl(shape.asset); }
	return '';
}

function officeSlidesDeleteShapeButton(shape) {
	var btn = document.createElement('button');
	btn.type = 'button';
	btn.className = 'hover office_slides_delete_shape';
	btn.textContent = jawnosT('Delete shape');
	btn.setAttribute('hint', jawnosT('Delete shape'));
	btn.setAttribute('data-shape-id', String(shape.id));
	return btn;
}

function officeSlidesSvgEl(tag, attrs) {
	var el = document.createElementNS('http://www.w3.org/2000/svg', tag);
	Object.keys(attrs || {}).forEach(function(key) { el.setAttribute(key, String(attrs[key])); });
	return el;
}

// Draw a house chart shape as inline SVG (bars, or lines for a line chart).
// Drag/resize grips on every editable shape: pointer-down on Move or Resize
// drags the shape's box (fractions of the canvas), clamped inside the slide.
// Dropping a shape that had no explicit pos re-renders, because its siblings
// regain the band space it leaves; dropping an already-positioned shape
// just marks dirty (the live styles already show the new box).
function officeSlidesAttachShapeHandles(holder, shape, slideForBox) {
	var makeButton = function(cls, label) {
		var btn = document.createElement('button');
		btn.type = 'button';
		btn.className = 'hover ' + cls;
		btn.textContent = label;
		btn.setAttribute('hint', label);
		btn.setAttribute('aria-label', label);
		btn.setAttribute('data-shape-id', String(shape.id));
		return btn;
	};
	var moveBtn = makeButton('office_slides_move_handle', jawnosT('Move'));
	var resizeBtn = makeButton('office_slides_resize_handle', jawnosT('Resize'));
	holder.appendChild(moveBtn);
	holder.appendChild(resizeBtn);
	var startDrag = function(ev, mode) {
		ev.preventDefault();
		ev.stopPropagation();
		var state = officeSlidesEdit;
		if (!state) { return; }
		var slide = slideForBox || state.model.slides[state.activeSlide];
		if (!slide) { return; }
		var canvasEl = holder.closest ? holder.closest('.office_slide_canvas') : null;
		if (!canvasEl) { return; }
		// Deltas are fractions of the drag plane: the canvas for a top-level
		// shape, the group holder for a grouped child (its offsetParent).
		var planeEl = (holder.offsetParent && canvasEl.contains(holder.offsetParent)) ? holder.offsetParent : canvasEl;
		var rect = planeEl.getBoundingClientRect();
		if (!rect.width || !rect.height) { return; }
		var startBox = officeSlidesShapeBox(slide, shape);
		var hadPos = !!shape.pos;
		var pending = startBox;
		var startX = ev.clientX;
		var startY = ev.clientY;
		var onMove = function(e2) {
			var dx = (e2.clientX - startX) / rect.width;
			var dy = (e2.clientY - startY) / rect.height;
			if (mode === 'move') {
				pending = officeSlidesClampPos({ x: startBox.x + dx, y: startBox.y + dy, w: startBox.w, h: startBox.h });
			}
			else {
				pending = officeSlidesClampPos({ x: startBox.x, y: startBox.y, w: startBox.w + dx, h: startBox.h + dy });
			}
			if (pending) { officeSlidesApplyBox(holder, pending); }
		};
		var onUp = function() {
			window.removeEventListener('pointermove', onMove);
			window.removeEventListener('pointerup', onUp);
			if (!pending || JSON.stringify(pending) === JSON.stringify(startBox)) {
				officeSlidesApplyBox(holder, startBox);
				return;
			}
			var saved = officeSlidesSetShapePos(state.model, state.activeSlide, shape.id, pending);
			if (!saved) {
				officeSlidesApplyBox(holder, startBox);
				return;
			}
			officeSlidesMarkDirty();
			if (!hadPos) { officeSlidesRender(); }
		};
		window.addEventListener('pointermove', onMove);
		window.addEventListener('pointerup', onUp);
	};
	moveBtn.addEventListener('pointerdown', function(e) { startDrag(e, 'move'); });
	resizeBtn.addEventListener('pointerdown', function(e) { startDrag(e, 'resize'); });
}

function officeSlidesRenderChart(shape, editable, box, slide) {
	var holder = document.createElement('div');
	holder.className = 'office_slide_shape office_slide_chart_shape';
	holder.setAttribute('data-shape-id', String(shape.id));
	if (box) { officeSlidesApplyBox(holder, box); }
	var svg = officeSlidesSvgEl('svg', { viewBox: '0 0 640 360', role: 'img', 'aria-label': jawnosT('Chart') });
	if (shape.title) {
		var titleText = officeSlidesSvgEl('text', { x: 320, y: 22, 'text-anchor': 'middle', 'font-size': 18, 'font-weight': 700, fill: 'currentColor' });
		titleText.textContent = officeSlidesResolve(shape.title);
		svg.appendChild(titleText);
	}
	else if (editable) {
		var titleArea = document.createElement('textarea');
		titleArea.className = 'office_slides_chart_title';
		titleArea.setAttribute('data-shape-id', String(shape.id));
		titleArea.setAttribute('hint', jawnosT('Chart title'));
		titleArea.setAttribute('aria-label', jawnosT('Chart title'));
		titleArea.placeholder = jawnosT('Chart title');
		holder.appendChild(titleArea);
	}
	var cats = Array.isArray(shape.categories) ? shape.categories : [];
	var series = Array.isArray(shape.series) ? shape.series : [];
	var max = officeSlidesChartMax(shape);
	var plotX = 36;
	var plotY = 34;
	var plotW = 588;
	var plotH = 272;
	var baseY = plotY + plotH;
	var axis = officeSlidesSvgEl('line', { x1: plotX, y1: baseY, x2: plotX + plotW, y2: baseY, stroke: 'currentColor', 'stroke-width': 1 });
	svg.appendChild(axis);
	var count = Math.max(cats.length, 1);
	var slotW = plotW / count;
	if (shape.chart === 'pie' && series.length) {
		var pieValues = series[0].values.map(function(v) { return Math.abs(Number(v) || 0); });
		var pieTotal = pieValues.reduce(function(a, b) { return a + b; }, 0);
		if (pieTotal > 0) {
			var pcx = 320;
			var pcy = 190;
			var pr = 128;
			if (pieValues.filter(function(v) { return v > 0; }).length === 1) {
				svg.appendChild(officeSlidesSvgEl('circle', { cx: pcx, cy: pcy, r: pr, fill: officeSlidesChartColours[0] }));
			}
			else {
				var ang = -Math.PI / 2;
				pieValues.forEach(function(v, vi) {
					if (!(v > 0)) { return; }
					var sweep = (v / pieTotal) * Math.PI * 2;
					var end = ang + sweep;
					var x1 = pcx + pr * Math.cos(ang);
					var y1 = pcy + pr * Math.sin(ang);
					var x2 = pcx + pr * Math.cos(end);
					var y2 = pcy + pr * Math.sin(end);
					var largeArc = sweep > Math.PI ? 1 : 0;
					var path = 'M ' + pcx + ' ' + pcy + ' L ' + x1.toFixed(1) + ' ' + y1.toFixed(1) +
						' A ' + pr + ' ' + pr + ' 0 ' + largeArc + ' 1 ' + x2.toFixed(1) + ' ' + y2.toFixed(1) + ' Z';
					svg.appendChild(officeSlidesSvgEl('path', { d: path, fill: officeSlidesChartColours[vi % officeSlidesChartColours.length] }));
					ang = end;
				});
			}
		}
	}
	else if (shape.chart === 'scatter') {
		var xMax = 0;
		series.forEach(function(ser) {
			(ser.xvalues || []).forEach(function(xv) { xMax = Math.max(xMax, Math.abs(Number(xv) || 0)); });
		});
		if (!xMax) { xMax = Math.max(1, count); }
		series.forEach(function(ser, si) {
			var colour = officeSlidesChartColours[si % officeSlidesChartColours.length];
			ser.values.forEach(function(v, vi) {
				var xv = (ser.xvalues && vi < ser.xvalues.length) ? Number(ser.xvalues[vi]) : vi + 1;
				var px = plotX + (Math.abs(xv) / xMax) * plotW;
				var py = Number(v) < 0
					? baseY + (Math.abs(Number(v)) / max) * plotH
					: baseY - (Math.abs(Number(v)) / max) * plotH;
				svg.appendChild(officeSlidesSvgEl('circle', { cx: px, cy: py, r: 4, fill: colour }));
			});
		});
		var xLabel = officeSlidesSvgEl('text', { x: plotX + plotW, y: baseY + 18, 'text-anchor': 'end', 'font-size': 11, fill: 'currentColor' });
		xLabel.textContent = String(xMax);
		svg.appendChild(xLabel);
	}
	else if (shape.chart === 'line') {
		series.forEach(function(ser, si) {
			var pts = ser.values.map(function(v, vi) {
				var x = plotX + slotW * (vi + 0.5);
				var y = baseY - (Math.abs(Number(v) || 0) / max) * plotH * (Number(v) < 0 ? -1 : 1);
				if (Number(v) < 0) { y = baseY + (Math.abs(Number(v)) / max) * plotH; }
				return x.toFixed(1) + ',' + y.toFixed(1);
			}).join(' ');
			var colour = officeSlidesChartColours[si % officeSlidesChartColours.length];
			svg.appendChild(officeSlidesSvgEl('polyline', { points: pts, fill: 'none', stroke: colour, 'stroke-width': 3 }));
			ser.values.forEach(function(v, vi) {
				var x = plotX + slotW * (vi + 0.5);
				var cy = baseY - (Math.abs(Number(v) || 0) / max) * plotH * (Number(v) < 0 ? -1 : 1);
				if (Number(v) < 0) { cy = baseY + (Math.abs(Number(v)) / max) * plotH; }
				svg.appendChild(officeSlidesSvgEl('circle', { cx: x, cy: cy, r: 3.5, fill: colour }));
			});
		});
	}
	else {
		var barW = Math.max(4, slotW / Math.max(1, series.length) * 0.72);
		series.forEach(function(ser, si) {
			var colour = officeSlidesChartColours[si % officeSlidesChartColours.length];
			ser.values.forEach(function(v, vi) {
				var hgt = (Math.abs(Number(v) || 0) / max) * plotH;
				var x = plotX + slotW * vi + (slotW - barW * series.length) / 2 + si * barW;
				var y = Number(v) < 0 ? baseY : baseY - hgt;
				svg.appendChild(officeSlidesSvgEl('rect', { x: x, y: y, width: barW, height: Math.max(1, hgt), fill: colour }));
			});
		});
	}
	cats.forEach(function(cat, ci) {
		var label = officeSlidesSvgEl('text', { x: plotX + slotW * (ci + 0.5), y: baseY + 18, 'text-anchor': 'middle', 'font-size': 11, fill: 'currentColor' });
		var text = officeSlidesResolve(cat === null || cat === undefined ? '' : cat);
		label.textContent = text.length > 12 ? text.slice(0, 11) + '…' : text;
		svg.appendChild(label);
	});
	holder.appendChild(svg);
	if (editable) {
		var legend = document.createElement('div');
		legend.className = 'office_slides_chart_legend';
		series.forEach(function(ser, si) {
			var chip = document.createElement('span');
			var dot = document.createElement('span');
			dot.className = 'office_slides_chart_dot';
			dot.style.background = officeSlidesChartColours[si % officeSlidesChartColours.length];
			chip.appendChild(dot);
			chip.appendChild(document.createTextNode(officeSlidesResolve(ser.name || '')));
			legend.appendChild(chip);
		});
		holder.appendChild(legend);
		holder.appendChild(officeSlidesDeleteShapeButton(shape));
		officeSlidesAttachShapeHandles(holder, shape, slide);
	}
	return holder;
}

// The chart-data panel under the canvas (one per chart shape on the slide):
// category and series-name inputs, value inputs, add/delete row and series
// buttons, and the bar/line switch. Values commit on change (blur/Enter) and
// redraw the chart; names and categories write the model as they are typed.
function officeSlidesRenderChartEditors(stageWrap, slide) {
	var shapes = (slide && Array.isArray(slide.shapes)) ? slide.shapes : [];
	officeSlidesCollectCharts(slide).forEach(function(shape) {
		var panel = document.createElement('div');
		panel.className = 'office_slides_chart_editor';
		panel.setAttribute('data-shape-id', String(shape.id));
		var heading = document.createElement('h3');
		heading.textContent = jawnosT('Chart data');
		panel.appendChild(heading);
		var typeRow = document.createElement('div');
		var typeSelect = document.createElement('select');
		typeSelect.className = 'office_slides_chart_type';
		typeSelect.setAttribute('data-shape-id', String(shape.id));
		typeSelect.setAttribute('aria-label', jawnosT('Chart type'));
		typeSelect.setAttribute('hint', jawnosT('Chart type'));
		[['bar', jawnosT('Bar')], ['line', jawnosT('Line')], ['pie', jawnosT('Pie')], ['scatter', jawnosT('Scatter')]].forEach(function(pair) {
			var option = document.createElement('option');
			option.value = pair[0];
			option.textContent = pair[1];
			typeSelect.appendChild(option);
		});
		typeSelect.value = (shape.chart === 'line' || shape.chart === 'pie' || shape.chart === 'scatter') ? shape.chart : 'bar';
		typeRow.appendChild(typeSelect);
		var titleInput = document.createElement('input');
		titleInput.type = 'text';
		titleInput.className = 'office_slides_chart_title_input';
		titleInput.setAttribute('data-shape-id', String(shape.id));
		titleInput.setAttribute('hint', jawnosT('Chart title'));
		titleInput.setAttribute('aria-label', jawnosT('Chart title'));
		titleInput.placeholder = jawnosT('Chart title');
		titleInput.value = String(shape.title || '');
		typeRow.appendChild(titleInput);
		panel.appendChild(typeRow);

		var grid = document.createElement('table');
		grid.className = 'office_slides_chart_grid';
		var head = document.createElement('tr');
		var corner = document.createElement('th');
		corner.textContent = jawnosT('Category');
		head.appendChild(corner);
		shape.series.forEach(function(ser, si) {
			var th = document.createElement('th');
			var nameInput = document.createElement('input');
			nameInput.type = 'text';
			nameInput.className = 'office_slides_chart_series';
			nameInput.setAttribute('data-shape-id', String(shape.id));
			nameInput.setAttribute('data-series', String(si));
			nameInput.setAttribute('hint', jawnosT('Series name'));
			nameInput.setAttribute('aria-label', jawnosT('Series name'));
			nameInput.value = String(ser.name || '');
			th.appendChild(nameInput);
			var delSeries = document.createElement('button');
			delSeries.type = 'button';
			delSeries.className = 'hover office_slides_chart_delete_series';
			delSeries.setAttribute('data-shape-id', String(shape.id));
			delSeries.setAttribute('data-series', String(si));
			delSeries.setAttribute('hint', jawnosT('Delete series'));
			delSeries.setAttribute('aria-label', jawnosT('Delete series'));
			delSeries.textContent = '×';
			th.appendChild(delSeries);
			head.appendChild(th);
		});
		var headEnd = document.createElement('th');
		head.appendChild(headEnd);
		grid.appendChild(head);
		shape.categories.forEach(function(cat, ci) {
			var tr = document.createElement('tr');
			var catTd = document.createElement('td');
			var catInput = document.createElement('input');
			catInput.type = 'text';
			catInput.className = 'office_slides_chart_cat';
			catInput.setAttribute('data-shape-id', String(shape.id));
			catInput.setAttribute('data-index', String(ci));
			catInput.setAttribute('hint', jawnosT('Chart category'));
			catInput.setAttribute('aria-label', jawnosT('Chart category'));
			catInput.value = String(cat === null || cat === undefined ? '' : cat);
			catTd.appendChild(catInput);
			tr.appendChild(catTd);
			shape.series.forEach(function(ser, si) {
				var td = document.createElement('td');
				if (shape.chart === 'scatter') {
					var xInput = document.createElement('input');
					xInput.type = 'text';
					xInput.inputMode = 'decimal';
					xInput.className = 'office_slides_chart_xval';
					xInput.setAttribute('data-shape-id', String(shape.id));
					xInput.setAttribute('data-series', String(si));
					xInput.setAttribute('data-index', String(ci));
					xInput.setAttribute('hint', jawnosT('Chart x value'));
					xInput.setAttribute('aria-label', jawnosT('Chart x value'));
					xInput.value = String((ser.xvalues && ci < ser.xvalues.length) ? ser.xvalues[ci] : ci + 1);
					td.appendChild(xInput);
				}
				var valInput = document.createElement('input');
				valInput.type = 'text';
				valInput.inputMode = 'decimal';
				valInput.className = 'office_slides_chart_val';
				valInput.setAttribute('data-shape-id', String(shape.id));
				valInput.setAttribute('data-series', String(si));
				valInput.setAttribute('data-index', String(ci));
				valInput.setAttribute('hint', jawnosT('Chart value'));
				valInput.setAttribute('aria-label', jawnosT('Chart value'));
				valInput.value = String(ci < ser.values.length ? ser.values[ci] : 0);
				td.appendChild(valInput);
				tr.appendChild(td);
			});
			var delTd = document.createElement('td');
			var delRow = document.createElement('button');
			delRow.type = 'button';
			delRow.className = 'hover office_slides_chart_delete_cat';
			delRow.setAttribute('data-shape-id', String(shape.id));
			delRow.setAttribute('data-index', String(ci));
			delRow.setAttribute('hint', jawnosT('Delete row'));
			delRow.setAttribute('aria-label', jawnosT('Delete row'));
			delRow.textContent = '×';
			delTd.appendChild(delRow);
			tr.appendChild(delTd);
			grid.appendChild(tr);
		});
		panel.appendChild(grid);
		var actions = document.createElement('div');
		actions.className = 'office_slides_chart_actions';
		var addCat = officeSlidesButton('office_slides_chart_add_cat', jawnosT('Add category'));
		addCat.setAttribute('data-shape-id', String(shape.id));
		actions.appendChild(addCat);
		var addSer = officeSlidesButton('office_slides_chart_add_series', jawnosT('Add series'));
		addSer.setAttribute('data-shape-id', String(shape.id));
		actions.appendChild(addSer);
		panel.appendChild(actions);
		stageWrap.appendChild(panel);
	});
}

function officeSlidesAppendShape(parentEl, slide, shape, editable) {
		if (!shape || typeof shape !== 'object') { return; }
		if (shape.type === 'title' || shape.type === 'text') {
			var holder = document.createElement('div');
			holder.className = 'office_slide_shape ' + (shape.type === 'title' ? 'office_slide_title_shape' : 'office_slide_text_shape');
			holder.setAttribute('data-shape-id', String(shape.id));
			officeSlidesApplyBox(holder, officeSlidesShapeBox(slide, shape));
			if (editable) {
				var area = document.createElement('textarea');
				area.className = shape.type === 'title' ? 'office_slides_title' : 'office_slides_text';
				area.value = String(shape.text || '');
				area.setAttribute('data-shape-id', String(shape.id));
				if (shape.type === 'title') {
					area.setAttribute('hint', jawnosT('Slide title'));
					area.setAttribute('aria-label', jawnosT('Slide title'));
				}
				else {
					area.setAttribute('hint', jawnosT('Slide text'));
					area.setAttribute('aria-label', jawnosT('Slide text'));
				}
				holder.appendChild(area);
				// A grouped shape's text box carries its own History too: its
				// key names the child, so the group's place and the other
				// children's words are untouched.
				holder.appendChild(officeSlidesHistoryButton('text', shape.id));
			}
			else {
				var para = document.createElement('p');
				para.className = shape.type === 'title' ? 'office_slides_title_text' : 'office_slides_body_text';
				para.textContent = officeSlidesResolve(shape.text || '');
				holder.appendChild(para);
			}
			if (editable) { officeSlidesAttachShapeHandles(holder, shape, slide); }
			parentEl.appendChild(holder);
		}
		else if (shape.type === 'image') {
			var figure = document.createElement('figure');
			figure.className = 'office_slide_shape office_slide_image_shape';
			figure.setAttribute('data-shape-id', String(shape.id));
			officeSlidesApplyBox(figure, officeSlidesShapeBox(slide, shape));
			var img = document.createElement('img');
			img.setAttribute('src', officeSlidesShapeImageSrc(shape));
			img.setAttribute('alt', String(shape.alt || ''));
			figure.appendChild(img);
			if (shape.alt) {
				var caption = document.createElement('figcaption');
				caption.textContent = String(shape.alt);
				figure.appendChild(caption);
			}
			if (editable) {
				figure.appendChild(officeSlidesDeleteShapeButton(shape));
				officeSlidesAttachShapeHandles(figure, shape, slide);
			}
			parentEl.appendChild(figure);
		}
		else if (shape.type === 'table') {
			var tableHolder = document.createElement('div');
			tableHolder.className = 'office_slide_shape office_slide_table_shape';
			tableHolder.setAttribute('data-shape-id', String(shape.id));
			officeSlidesApplyBox(tableHolder, officeSlidesShapeBox(slide, shape));
			var table = document.createElement('table');
			table.className = 'office_slides_table';
			(Array.isArray(shape.rows) ? shape.rows : []).forEach(function(row, ri) {
				var tr = document.createElement('tr');
				(row || []).forEach(function(cell, ci) {
					var td = document.createElement(ri === 0 ? 'th' : 'td');
					if (editable) {
						var cellArea = document.createElement('textarea');
						cellArea.className = 'office_slides_cell';
						cellArea.value = String((cell && cell.text) || '');
						cellArea.setAttribute('data-shape-id', String(shape.id));
						cellArea.setAttribute('data-row', String(ri));
						cellArea.setAttribute('data-col', String(ci));
						cellArea.setAttribute('hint', jawnosT('Table cell'));
						cellArea.setAttribute('aria-label', jawnosT('Table cell'));
						td.appendChild(cellArea);
					}
					else {
						td.textContent = officeSlidesResolve((cell && cell.text) || '');
					}
					tr.appendChild(td);
				});
				table.appendChild(tr);
			});
			tableHolder.appendChild(table);
			if (editable) {
				tableHolder.appendChild(officeSlidesDeleteShapeButton(shape));
				officeSlidesAttachShapeHandles(tableHolder, shape, slide);
			}
			parentEl.appendChild(tableHolder);
		}
		else if (shape.type === 'group') {
		var groupHolder = document.createElement('div');
		groupHolder.className = 'office_slide_shape office_slide_group_shape';
		groupHolder.setAttribute('data-shape-id', String(shape.id));
		officeSlidesApplyBox(groupHolder, officeSlidesShapeBox(slide, shape));
		var fakeSlide = { layout: slide.layout, shapes: Array.isArray(shape.children) ? shape.children : [] };
		fakeSlide.shapes.forEach(function(child) {
			if (child && typeof child === 'object') {
				officeSlidesAppendShape(groupHolder, fakeSlide, child, editable);
			}
		});
		if (editable) {
			groupHolder.appendChild(officeSlidesDeleteShapeButton(shape));
			officeSlidesAttachShapeHandles(groupHolder, shape, slide);
		}
		parentEl.appendChild(groupHolder);
	}
	else if (shape.type === 'chart') {
			parentEl.appendChild(officeSlidesRenderChart(shape, editable, officeSlidesShapeBox(slide, shape), slide));
		}
}

function officeSlidesRenderStage(stageWrap, editable) {
	var state = officeSlidesEdit;
	var slide = state.model.slides[state.activeSlide] || {};
	var canvas = document.createElement('div');
	canvas.className = 'office_slide_canvas' + (slide.layout === 'title' ? ' office_slides_canvas_title_slide' : '');
	var background = slide.background || (state.model.theme && state.model.theme.background) || '#ffffff';
	canvas.style.background = officeSlidesIsColour(background) ? background : '#ffffff';
	canvas.style.color = (state.model.theme && officeSlidesIsColour(state.model.theme.ink)) ? state.model.theme.ink : '#111827';
	if (state.zoom && state.zoom !== 1) {
		canvas.style.width = (960 * state.zoom) + 'px';
		canvas.style.maxWidth = 'none';
	}
	if (slide.layout !== 'blank') {
		var shapes = Array.isArray(slide.shapes) ? slide.shapes : [];
		shapes.forEach(function(shape) {
			if (shape && typeof shape === 'object') {
				officeSlidesAppendShape(canvas, slide, shape, editable);
			}
		});
	}
	stageWrap.appendChild(canvas);
	if (typeof officeAttachPinchZoom == 'function') {
		officeAttachPinchZoom(stageWrap, function(factor) {
			officeWindowBind(stageWrap);
			var live = officeSlidesEdit;
			if (!live) { return; }
			var z = Math.max(0.4, Math.min(3, (live.zoom || 1) * factor));
			live.zoom = Math.round(z * 1000) / 1000;
			if (live.zoom === 1) {
				canvas.style.width = '';
				canvas.style.maxWidth = '';
			}
			else {
				canvas.style.width = (960 * live.zoom) + 'px';
				canvas.style.maxWidth = 'none';
			}
		});
	}
	if (editable) {
		officeSlidesRenderChartEditors(stageWrap, slide);
	}
	if (editable) {
		var notes = document.createElement('div');
		notes.className = 'office_slides_notes';
		var notesHead = document.createElement('div');
		notesHead.className = 'office_slides_notes_head';
		var label = document.createElement('label');
		label.textContent = jawnosT('Speaker notes');
		notesHead.appendChild(label);
		notesHead.appendChild(officeSlidesHistoryButton('notes'));
		var area = document.createElement('textarea');
		area.className = 'office_slides_notes_text';
		area.value = String(slide.notes || '');
		area.setAttribute('hint', jawnosT('Speaker notes'));
		area.setAttribute('aria-label', jawnosT('Speaker notes'));
		notes.appendChild(notesHead);
		notes.appendChild(area);
		stageWrap.appendChild(notes);
	}
	return canvas;
}

function officeSlidesMarkerPaint() {
	var grid = officePick('#office_slides_mount .office_slides_marker_grid').first();
	if (!grid.length) { return; }
	var state = officeSlidesEdit;
	grid.empty();
	var cache = (state && Array.isArray(state.markerCache)) ? state.markerCache : null;
	if (!cache || !cache.length) {
		var empty = document.createElement('p');
		empty.className = 'office_note';
		empty.textContent = jawnosT('No Marker drawings yet. Draw in Marker, save the drawing, then insert it here.');
		grid.append(empty);
		return;
	}
	cache.forEach(function(marker, index) {
		var item = document.createElement('button');
		item.type = 'button';
		item.className = 'hover office_slides_marker_item';
		item.setAttribute('data-marker-index', String(index));
		item.setAttribute('hint', jawnosT('Insert this Marker image'));
		var img = document.createElement('img');
		img.setAttribute('src', marker.image);
		img.setAttribute('alt', String(marker.alt || ''));
		item.appendChild(img);
		var label = document.createElement('span');
		label.textContent = String(marker.label || marker.alt || '');
		item.appendChild(label);
		grid.append(item);
	});
}

// The Marker feed: saved gallery drawings (file ids + /file_open picture) and
// saved sessions (session uuid + thumbnail). Either inserts by reference.
function officeSlidesMarkerLoad() {
	var state = officeSlidesEdit;
	var win = officeWindowResolve();
	if (!state) { return; }
	if (state.markerLoaded) { officeSlidesMarkerPaint(); return; }
	var list = [];
	var pending = 2;
	var finish = function() {
		pending--;
		if (pending > 0) { return; }
		officeWindowBind(win);
		var live = officeSlidesEdit;
		if (!live) { return; }
		live.markerCache = list;
		live.markerLoaded = true;
		officeSlidesMarkerPaint();
	};
	$.ajax({
		url: '/manager/marker/gallery',
		type: 'GET',
		dataType: 'json',
		data: { app: 'marker' },
		success: function(response) {
			var drawings = (response && Array.isArray(response.drawings)) ? response.drawings : [];
			drawings.forEach(function(drawing) {
				if (!drawing || typeof drawing.image !== 'string' || !drawing.image) { return; }
				var marker = { image: drawing.image, app: drawing.app || 'marker' };
				if (drawing.file_uuid || drawing.uuid) { marker.file_uuid = drawing.file_uuid || drawing.uuid; }
				if (drawing.app_uuid) { marker.app_uuid = drawing.app_uuid; }
				if (drawing.timestamp) { marker.timestamp = String(drawing.timestamp); }
				marker.label = jawnosT('Marker drawing') + (drawing.timestamp ? ' ' + drawing.timestamp : '');
				marker.alt = marker.label;
				if (marker.file_uuid) { list.push(marker); }
			});
			finish();
		},
		error: function() { finish(); }
	});
	$.ajax({
		url: '/manager/marker/session/list',
		type: 'GET',
		dataType: 'json',
		data: { app: 'marker' },
		success: function(response) {
			var sessions = (response && Array.isArray(response.sessions)) ? response.sessions : [];
			sessions.forEach(function(session) {
				if (!session || !session.thumbnail || !session.uuid) { return; }
				list.push({
					image: session.thumbnail,
					session_uuid: session.uuid,
					app: session.app || 'marker',
					alt: String(session.name || ''),
					label: String(session.name || jawnosT('Marker session'))
				});
			});
			finish();
		},
		error: function() { finish(); }
	});
}

function officeSlidesRender() {
	var state = officeSlidesEdit;
	var mount = officePick('#office_slides_mount');
	if (!mount.length || !state || !state.model) { return; }
	mount.empty();
	var presenting = !!state.presenting;
	var toolbar = document.createElement('div');
	toolbar.className = 'office_slides_toolbar';
	var save = officeSlidesButton('office_slides_save', jawnosT('Save'));
	save.disabled = !!state.saving;
	toolbar.appendChild(save);
	var reload = officeSlidesButton('office_slides_reload', jawnosT('Reload'));
	if (!state.conflict) { reload.style.display = 'none'; }
	toolbar.appendChild(reload);
	if (!presenting) {
		toolbar.appendChild(officeSlidesButton('office_slides_add', jawnosT('Add slide')));
		var del = officeSlidesButton('office_slides_delete', jawnosT('Delete slide'));
		del.disabled = state.model.slides.length <= 1;
		toolbar.appendChild(del);
		toolbar.appendChild(officeSlidesButton('office_slides_add_table', jawnosT('Add table')));
		toolbar.appendChild(officeSlidesButton('office_slides_add_chart', jawnosT('Add chart')));
		var layout = document.createElement('select');
		layout.className = 'office_slides_layout';
		layout.setAttribute('aria-label', jawnosT('Slide layout'));
		layout.setAttribute('hint', jawnosT('Slide layout'));
		[['title', jawnosT('Title')], ['title-body', jawnosT('Title and text')], ['blank', jawnosT('Blank')]].forEach(function(pair) {
			var option = document.createElement('option');
			option.value = pair[0];
			option.textContent = pair[1];
			layout.appendChild(option);
		});
		var slide = state.model.slides[state.activeSlide] || {};
		layout.value = layoutsValue(slide.layout);
		toolbar.appendChild(layout);
		toolbar.appendChild(officeSlidesButton('office_slides_marker_toggle', jawnosT('Insert Marker image')));
		toolbar.appendChild(officeSlidesButton('office_slides_variables_toggle', jawnosT('Variables')));
		toolbar.appendChild(officeSlidesButton('office_slides_present', jawnosT('Present')));
		var exportBtn = officeSlidesButton('office_slides_export', jawnosT('Export PPTX'));
		exportBtn.disabled = !!state.exporting;
		toolbar.appendChild(exportBtn);
		var pdfBtn = officeSlidesButton('office_slides_export_pdf', jawnosT('Export PDF'));
		pdfBtn.disabled = !!state.exporting;
		toolbar.appendChild(pdfBtn);
		var printBtn = officeSlidesButton('office_slides_print', jawnosT('Print'));
		printBtn.disabled = !!state.exporting;
		toolbar.appendChild(printBtn);
		var attachBtn = officeSlidesButton('office_slides_attach', jawnosT('Attach to email'));
		attachBtn.disabled = !!state.exporting;
		toolbar.appendChild(attachBtn);
	}
	else {
		toolbar.appendChild(officeSlidesButton('office_slides_exit_present', jawnosT('Exit presentation')));
	}
	var prev = officeSlidesButton('office_slides_prev', jawnosT('Previous slide'));
	prev.disabled = state.activeSlide <= 0;
	toolbar.appendChild(prev);
	var next = officeSlidesButton('office_slides_next', jawnosT('Next slide'));
	next.disabled = state.activeSlide >= state.model.slides.length - 1;
	toolbar.appendChild(next);
	mount.append(toolbar);

	var body = document.createElement('div');
	body.className = 'office_slides_body' + (presenting ? ' office_slides_present' : '');
	if (!presenting) {
		var rail = document.createElement('div');
		rail.className = 'office_slides_rail';
		state.model.slides.forEach(function(slideItem, index) {
			var thumb = document.createElement('button');
			thumb.type = 'button';
			thumb.className = 'hover office_slides_thumb' + (index === state.activeSlide ? ' active' : '');
			thumb.setAttribute('data-slide', String(index));
			thumb.setAttribute('hint', jawnosT('Slide') + ' ' + (index + 1));
			var title = document.createElement('span');
			title.textContent = officeSlidesSlideTitle(slideItem) || (jawnosT('Slide') + ' ' + (index + 1));
			thumb.appendChild(title);
			rail.appendChild(thumb);
		});
		body.appendChild(rail);
	}
	var stageWrap = document.createElement('div');
	stageWrap.className = 'office_slides_stage_wrap';
	officeSlidesRenderStage(stageWrap, !presenting);
	body.appendChild(stageWrap);
	mount.append(body);

	if (!presenting && state.markerOpen) {
		var panel = document.createElement('div');
		panel.className = 'office_slides_marker_panel';
		var heading = document.createElement('h3');
		heading.textContent = jawnosT('Insert a Marker image');
		panel.appendChild(heading);
		panel.appendChild(officeSlidesButton('office_slides_image_upload', jawnosT('Upload image')));
		var grid = document.createElement('div');
		grid.className = 'office_slides_marker_grid';
		panel.appendChild(grid);
		mount.append(panel);
		officeSlidesMarkerPaint();
	}

	if (!presenting && state.variablesOpen) {
		var varPanel = document.createElement('div');
		varPanel.className = 'office_slides_marker_panel office_slides_variables_panel';
		var varHeading = document.createElement('h3');
		varHeading.textContent = jawnosT('Variables');
		varPanel.appendChild(varHeading);
		var varGrid = document.createElement('div');
		varGrid.className = 'office_slides_marker_grid';
		var varList = (officeSlidesVariables && Array.isArray(officeSlidesVariables.list)) ? officeSlidesVariables.list : [];
		if (!varList.length) {
			var varEmpty = document.createElement('p');
			varEmpty.className = 'office_note';
			varEmpty.textContent = jawnosT('No variables are available for this document.');
			varGrid.appendChild(varEmpty);
		}
		varList.forEach(function(item) {
			if (!item || typeof item.name !== 'string' || !item.name) { return; }
			var chip = document.createElement('button');
			chip.type = 'button';
			chip.className = 'hover office_sheet_variable_chip office_slides_variable_chip';
			chip.setAttribute('data-name', item.name);
			chip.textContent = item.name;
			if (item.value) {
				chip.setAttribute('title', String(item.value));
				var chipVal = document.createElement('span');
				chipVal.className = 'office_sheet_variable_value';
				chipVal.textContent = String(item.value);
				chip.appendChild(chipVal);
			}
			varGrid.appendChild(chip);
		});
		varPanel.appendChild(varGrid);
		mount.append(varPanel);
	}
}

function layoutsValue(layout) {
	return (layout === 'title' || layout === 'title-body' || layout === 'blank') ? layout : 'title-body';
}

function officeSlidesSyncRailLabel(index) {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[index];
	var span = officePick('#office_slides_mount .office_slides_thumb[data-slide="' + index + '"] span').first();
	if (span.length) {
		span.text(officeSlidesSlideTitle(slide) || (jawnosT('Slide') + ' ' + (index + 1)));
	}
}

// --- events -----------------------------------------------------------------------

$(document).on('click', '#office_slides_mount .office_slides_save', function() {
	officeSlidesSave(true);
});

$(document).on('click', '#office_slides_mount .office_slides_reload', function() {
	officeSlidesReload();
});

$(document).on('click', '#office_slides_mount .office_slides_add', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var index = officeSlidesAddSlide(state.model);
	if (index < 0) {
		officeStatus(jawnosT('This deck is over the slide limit.'), true);
		return;
	}
	state.activeSlide = index;
	officeSlidesMarkDirty();
	officeSlidesRender();
});

$(document).on('click', '#office_slides_mount .office_slides_delete', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (!officeSlidesDeleteSlide(state.model, state.activeSlide)) {
		officeStatus(jawnosT('A deck keeps at least one slide.'), true);
		return;
	}
	if (state.activeSlide >= state.model.slides.length) { state.activeSlide = state.model.slides.length - 1; }
	officeSlidesMarkDirty();
	officeSlidesRender();
});

$(document).on('click', '#office_slides_mount .office_slides_add_table', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shape = officeSlidesAddTable(state.model, state.activeSlide);
	if (!shape) {
		officeStatus(jawnosT('This slide is full.'), true);
		return;
	}
	officeSlidesMarkDirty();
	officeSlidesRender();
});

$(document).on('click', '#office_slides_mount .office_slides_delete_shape', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesDeleteShape(state.model, state.activeSlide, $(this).attr('data-shape-id'))) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
});

$(document).on('input', '#office_slides_mount textarea.office_slides_cell', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[state.activeSlide];
	var shape = slide ? officeSlidesFindShape(slide, $(this).attr('data-shape-id')) : null;
	var r = Math.floor(Number($(this).attr('data-row')));
	var c = Math.floor(Number($(this).attr('data-col')));
	if (shape && shape.type === 'table' && Array.isArray(shape.rows) && shape.rows[r] && shape.rows[r][c]) {
		shape.rows[r][c].text = String($(this).val() || '');
		officeSlidesMarkDirty();
	}
});

$(document).on('click', '#office_slides_mount .office_slides_add_chart', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shape = officeSlidesAddChart(state.model, state.activeSlide);
	if (!shape) {
		officeStatus(jawnosT('This slide is full.'), true);
		return;
	}
	officeSlidesMarkDirty();
	officeSlidesRender();
});

$(document).on('input', '#office_slides_mount .office_slides_chart_title_input', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shape = officeSlidesFindChart(state.model, state.activeSlide, $(this).attr('data-shape-id'));
	if (shape) {
		shape.title = String($(this).val() || '');
		officeSlidesMarkDirty();
	}
});

$(document).on('input', '#office_slides_mount .office_slides_chart_cat', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shape = officeSlidesFindChart(state.model, state.activeSlide, $(this).attr('data-shape-id'));
	var index = Math.floor(Number($(this).attr('data-index')));
	if (shape && isFinite(index) && shape.categories[index] !== undefined) {
		shape.categories[index] = String($(this).val() || '');
		officeSlidesMarkDirty();
	}
});

$(document).on('input', '#office_slides_mount .office_slides_chart_series', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shape = officeSlidesFindChart(state.model, state.activeSlide, $(this).attr('data-shape-id'));
	var index = Math.floor(Number($(this).attr('data-series')));
	if (shape && isFinite(index) && shape.series[index]) {
		shape.series[index].name = String($(this).val() || '');
		officeSlidesMarkDirty();
	}
});

$(document).on('change', '#office_slides_mount .office_slides_chart_xval', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesChartSetXValue(state.model, state.activeSlide, $(this).attr('data-shape-id'),
			$(this).attr('data-series'), $(this).attr('data-index'), $(this).val())) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
});

$(document).on('change', '#office_slides_mount .office_slides_chart_val', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesChartSetValue(state.model, state.activeSlide, $(this).attr('data-shape-id'),
			$(this).attr('data-series'), $(this).attr('data-index'), $(this).val())) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
});

$(document).on('change', '#office_slides_mount .office_slides_chart_type', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shape = officeSlidesFindChart(state.model, state.activeSlide, $(this).attr('data-shape-id'));
	var val = String($(this).val() || '');
	if (shape && (val === 'bar' || val === 'line' || val === 'pie' || val === 'scatter')) {
		shape.chart = val;
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
});

$(document).on('click', '#office_slides_mount .office_slides_chart_add_cat', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesChartAddCategory(state.model, state.activeSlide, $(this).attr('data-shape-id'))) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
	else {
		officeStatus(jawnosT('A chart keeps at most 50 categories.'), true);
	}
});

$(document).on('click', '#office_slides_mount .office_slides_chart_add_series', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesChartAddSeries(state.model, state.activeSlide, $(this).attr('data-shape-id'))) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
	else {
		officeStatus(jawnosT('A chart keeps at most 10 series.'), true);
	}
});

$(document).on('click', '#office_slides_mount .office_slides_chart_delete_cat', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesChartDeleteCategory(state.model, state.activeSlide, $(this).attr('data-shape-id'), $(this).attr('data-index'))) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
	else {
		officeStatus(jawnosT('A chart keeps at least one category.'), true);
	}
});

$(document).on('click', '#office_slides_mount .office_slides_chart_delete_series', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesChartDeleteSeries(state.model, state.activeSlide, $(this).attr('data-shape-id'), $(this).attr('data-series'))) {
		officeSlidesMarkDirty();
		officeSlidesRender();
	}
	else {
		officeStatus(jawnosT('A chart keeps at least one series.'), true);
	}
});

$(document).on('input', '#office_slides_mount textarea.office_slides_chart_title', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[state.activeSlide];
	var shape = slide ? officeSlidesFindShape(slide, $(this).attr('data-shape-id')) : null;
	if (shape && shape.type === 'chart') {
		shape.title = String($(this).val() || '');
		officeSlidesMarkDirty();
	}
});

$(document).on('click', '#office_slides_mount .office_slides_thumb', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var index = Math.floor(Number($(this).attr('data-slide')));
	if (isFinite(index) && index >= 0 && index < state.model.slides.length) {
		state.activeSlide = index;
		officeSlidesRender();
	}
});

$(document).on('click', '#office_slides_mount .office_slides_prev', function() {
	var state = officeSlidesEdit;
	if (!state || state.activeSlide <= 0) { return; }
	state.activeSlide--;
	officeSlidesRender();
});

$(document).on('click', '#office_slides_mount .office_slides_next', function() {
	var state = officeSlidesEdit;
	if (!state || state.activeSlide >= state.model.slides.length - 1) { return; }
	state.activeSlide++;
	officeSlidesRender();
});

$(document).on('click', '#office_slides_mount .office_slides_present', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	state.presenting = true;
	state.markerOpen = false;
	officeSlidesRender();
	// Full-screen without the browser chrome where the engine allows it;
	// exiting fullscreen (Esc) returns to editing via fullscreenchange.
	var mount = officeQuery('#office_slides_mount');
	if (mount && mount.requestFullscreen) {
		try {
			var pending = mount.requestFullscreen();
			if (pending && typeof pending.catch == 'function') { pending.catch(function() {}); }
		}
		catch (e) {}
	}
});

$(document).on('click', '#office_slides_mount .office_slides_exit_present', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	state.presenting = false;
	officeSlidesRender();
	if (document.exitFullscreen) {
		try {
			var exiting = document.exitFullscreen();
			if (exiting && typeof exiting.catch == 'function') { exiting.catch(function() {}); }
		}
		catch (e) {}
	}
});

if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('fullscreenchange', function() {
		var state = officeSlidesEdit;
		if (!document.fullscreenElement && state && state.presenting) {
			state.presenting = false;
			officeSlidesRender();
		}
	});
}

$(document).on('change', '#office_slides_mount .office_slides_layout', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[state.activeSlide];
	if (!slide) { return; }
	slide.layout = layoutsValue($(this).val());
	officeSlidesEnsureLayoutShapes(state.model, slide);
	officeSlidesMarkDirty();
	officeSlidesRender();
});

$(document).on('click', '#office_slides_mount .office_slides_variables_toggle', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	state.variablesOpen = !state.variablesOpen;
	officeSlidesRender();
});

// Insert the token at the caret of the focused slide text box (title, text,
// table cell, chart title or notes). The input event writes it to the model
// through the existing delegated handlers, tokens and all.
function officeSlidesInsertVariableToken(name) {
	var el = document.activeElement;
	var inMount = el && officeQuery('#office_slides_mount') &&
		officeQuery('#office_slides_mount').contains(el) &&
		(el.tagName === 'TEXTAREA' || el.tagName === 'INPUT');
	if (!inMount) {
		officeStatus(jawnosT('Click a text box first, then insert the variable.'), true);
		return;
	}
	try {
		el.setRangeText(name, el.selectionStart || 0, el.selectionEnd || 0, 'end');
	}
	catch (e) {
		el.value = String(el.value || '') + name;
	}
	el.dispatchEvent(new Event('input', { bubbles: true }));
	el.focus();
}

$(document).on('click', '#office_slides_mount .office_slides_variable_chip', function() {
	officeSlidesInsertVariableToken(String($(this).attr('data-name') || ''));
});

// Right-click a slide or shape: Slide / Insert / Shape submenus.
$(document).on('contextmenu', '#office_slides_mount .office_slide_canvas', function(e) {
	var state = officeSlidesEdit;
	if (!state || state.presenting || typeof officeOpenContextMenu != 'function') { return; }
	if (e.preventDefault) { e.preventDefault(); }
	var shape = null;
	var shapeId = '';
	var shapeEl = e.target && e.target.closest ? e.target.closest('[data-shape-id]') : null;
	if (shapeEl) {
		shapeId = shapeEl.getAttribute('data-shape-id') || '';
		var slideNow = state.model.slides[state.activeSlide];
		shape = slideNow ? officeSlidesFindShape(slideNow, shapeId) : null;
	}
	var doAddSlide = function() {
		var index = officeSlidesAddSlide(state.model);
		if (index < 0) {
			officeStatus(jawnosT('This deck is over the slide limit.'), true);
			return;
		}
		state.activeSlide = index;
		officeSlidesMarkDirty();
		officeSlidesRender();
	};
	var layoutItem = function(label, layout) {
		return {
			label: label,
			pick: function() {
				var slide = state.model.slides[state.activeSlide];
				if (!slide) { return; }
				slide.layout = layout;
				officeSlidesEnsureLayoutShapes(state.model, slide);
				officeSlidesMarkDirty();
				officeSlidesRender();
			}
		};
	};
	var varItems = (officeSlidesVariables && Array.isArray(officeSlidesVariables.list)) ? officeSlidesVariables.list : [];
	var shapeChildren = shape ? [
		{
			label: jawnosT('Delete shape'),
			pick: function() {
				if (officeSlidesDeleteShape(state.model, state.activeSlide, shapeId)) {
					officeSlidesMarkDirty();
					officeSlidesRender();
				}
			}
		},
		{
			label: jawnosT('Bring to front'),
			pick: function() {
				if (officeSlidesMoveShape(state.model, state.activeSlide, shapeId, true)) {
					officeSlidesMarkDirty();
					officeSlidesRender();
				}
			}
		},
		{
			label: jawnosT('Send to back'),
			pick: function() {
				if (officeSlidesMoveShape(state.model, state.activeSlide, shapeId, false)) {
					officeSlidesMarkDirty();
					officeSlidesRender();
				}
			}
		}
	] : [];
	var spec = [
		{
			label: jawnosT('Slide'),
			children: [
				{ label: jawnosT('Add slide'), pick: doAddSlide },
					{ label: jawnosT('Move up'), disabled: state.activeSlide <= 0, pick: function() {
						var moved = officeSlidesMoveSlide(state.model, state.activeSlide, -1);
						if (moved >= 0) { state.activeSlide = moved; officeSlidesMarkDirty(); officeSlidesRender(); }
					} },
					{ label: jawnosT('Move down'), disabled: state.activeSlide >= state.model.slides.length - 1, pick: function() {
						var moved = officeSlidesMoveSlide(state.model, state.activeSlide, 1);
						if (moved >= 0) { state.activeSlide = moved; officeSlidesMarkDirty(); officeSlidesRender(); }
					} },
				{
					label: jawnosT('Duplicate slide'),
					pick: function() {
						var index = officeSlidesDuplicateSlide(state.model, state.activeSlide);
						if (index >= 0) {
							state.activeSlide = index;
							officeSlidesMarkDirty();
							officeSlidesRender();
						}
					}
				},
				{
					label: jawnosT('Delete slide'),
					disabled: state.model.slides.length <= 1,
					pick: function() {
						if (officeSlidesDeleteSlide(state.model, state.activeSlide)) {
							if (state.activeSlide >= state.model.slides.length) { state.activeSlide = state.model.slides.length - 1; }
							officeSlidesMarkDirty();
							officeSlidesRender();
						}
					}
				},
				{
					label: jawnosT('Layout'),
					children: [
						layoutItem(jawnosT('Title'), 'title'),
						layoutItem(jawnosT('Title and text'), 'title-body'),
						layoutItem(jawnosT('Blank'), 'blank')
					]
				}
			]
		},
		{
			label: jawnosT('Insert'),
			children: [
				{
					label: jawnosT('Marker image'),
					pick: function() {
						state.markerOpen = true;
						officeSlidesRender();
						officeSlidesMarkerLoad();
					}
				},
				{
					label: jawnosT('Table'),
					pick: function() {
						if (!officeSlidesAddTable(state.model, state.activeSlide)) {
							officeStatus(jawnosT('This slide is full.'), true);
							return;
						}
						officeSlidesMarkDirty();
						officeSlidesRender();
					}
				},
				{
					label: jawnosT('Chart'),
					pick: function() {
						if (!officeSlidesAddChart(state.model, state.activeSlide)) {
							officeStatus(jawnosT('This slide is full.'), true);
							return;
						}
						officeSlidesMarkDirty();
						officeSlidesRender();
					}
				},
				{
					label: jawnosT('Variable'),
					children: varItems.map(function(item) {
						var tokenName = String(item.name || '');
						return {
							label: tokenName,
							pick: function() {
								var area = shapeEl ? shapeEl.querySelector('textarea, input') : null;
								if (area) {
									area.focus();
									try { area.setSelectionRange(area.value.length, area.value.length); } catch (err) {}
								}
								officeSlidesInsertVariableToken(tokenName);
							}
						};
					})
				}
			]
		}
	];
	if (shapeChildren.length) {
		spec.push({ label: jawnosT('Shape'), children: shapeChildren });
	}
	officeOpenContextMenu(e.clientX || 0, e.clientY || 0, spec);
});

$(document).on('click', '#office_slides_mount .office_slides_marker_toggle', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	state.markerOpen = !state.markerOpen;
	officeSlidesRender();
	if (state.markerOpen) { officeSlidesMarkerLoad(); }
});

$(document).on('click', '#office_slides_mount .office_slides_marker_item', function() {
	var state = officeSlidesEdit;
	if (!state || !Array.isArray(state.markerCache)) { return; }
	var marker = state.markerCache[Math.floor(Number($(this).attr('data-marker-index')))];
	var shape = marker ? officeSlidesAddMarkerImage(state.model, state.activeSlide, marker) : null;
	if (!shape) {
		officeStatus(jawnosT('That Marker image could not be inserted.'), true);
		return;
	}
	state.markerOpen = false;
	officeSlidesMarkDirty();
	officeSlidesRender();
	officeStatus(jawnosT('Inserted the Marker image.'));
});

$(document).on('click', '#office_slides_mount .office_slides_image_upload', function() {
	var state = officeSlidesEdit;
	if (!state || !state.uuid) { return; }
	var input = document.createElement('input');
	input.type = 'file';
	input.accept = 'image/png,image/jpeg,image/gif,image/webp';
	input.style.display = 'none';
	document.body.appendChild(input);
	input.addEventListener('change', function() {
		var file = input.files && input.files[0];
		input.remove();
		if (!file) { return; }
		officeAssetUpload(file, state.uuid, function(assetId) {
			if (!assetId) { return; }
			var shape = officeSlidesAddAssetImage(state.model, state.activeSlide, assetId, file.name);
			if (!shape) {
				officeStatus(jawnosT('That image could not be inserted.'), true);
				return;
			}
			state.markerOpen = false;
			officeSlidesMarkDirty();
			officeSlidesRender();
			officeStatus(jawnosT('Inserted the image.'));
		});
	});
	input.click();
});

$(document).on('input', '#office_slides_mount textarea.office_slides_notes_text', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[state.activeSlide];
	if (!slide) { return; }
	slide.notes = String($(this).val() || '');
	officeSlidesMarkDirty();
	// The notes keep an unsent draft in the shared text store, over the words
	// the slide was opened with.
	if (typeof jawnosTextNote == 'function') {
		var notesKey = officeSlidesHistoryKey(state, state.activeSlide, '', true);
		if (notesKey) { jawnosTextNote(notesKey, slide.notes, officeSlidesHistoryBase(state, notesKey)); }
	}
});

$(document).on('input', '#office_slides_mount textarea.office_slides_title, #office_slides_mount textarea.office_slides_text', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var shapeId = $(this).attr('data-shape-id');
	if (officeSlidesSetShapeText(state.model, state.activeSlide, shapeId, $(this).val())) {
		officeSlidesMarkDirty();
		officeSlidesSyncRailLabel(state.activeSlide);
		if (typeof jawnosTextNote == 'function') {
			var textKey = officeSlidesHistoryKey(state, state.activeSlide, shapeId, false);
			if (textKey) { jawnosTextNote(textKey, $(this).val(), officeSlidesHistoryBase(state, textKey)); }
		}
	}
});

// Leaving a text box takes a version of it; a save takes one of the deck's
// words as well (officeSlidesHistorySnapshot).
$(document).on('focusout', '#office_slides_mount textarea.office_slides_title, #office_slides_mount textarea.office_slides_text, #office_slides_mount textarea.office_slides_notes_text', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var notes = $(this).hasClass('office_slides_notes_text');
	officeSlidesHistorySnapshotField(state, state.activeSlide, notes ? '' : $(this).attr('data-shape-id'), notes);
});

// History for one text box: it lists that box's versions, and Restore puts one
// back through the deck's model (words only — shapes keep their place).
$(document).on('click', '#office_slides_mount .office_slides_history', function(e) {
	if (e && e.preventDefault) { e.preventDefault(); }
	if (e && e.stopPropagation) { e.stopPropagation(); }
	var state = officeSlidesEdit;
	if (!state || typeof jawnosTextHistoryShow !== 'function') { return; }
	var notes = String($(this).attr('data-field') || '') === 'notes';
	var shapeId = notes ? '' : String($(this).attr('data-shape-id') || '');
	var slideIndex = state.activeSlide;
	var key = officeSlidesHistoryKey(state, slideIndex, shapeId, notes);
	if (!key) { return; }
	var label = (notes ? jawnosT('Speaker notes') : jawnosT('Slide text')) + ' · ' + (jawnosT('Slide') + ' ' + (slideIndex + 1));
	jawnosTextHistoryShow(key, this, {
		label: label,
		base: officeSlidesHistoryBase(state, key),
		current: function () { return officeSlidesHistoryText(state, slideIndex, shapeId, notes); },
		apply: function (text) { officeSlidesHistoryApply(state, slideIndex, shapeId, notes, text); }
	});
});

// Document-level while presenting: re-rendering the mount drops focus to
// the body, so mount-scoped keys would go dead after the first slide change.
$(document).on('keydown', function(e) {
	var state = officeSlidesEdit;
	if (!state || !state.presenting) { return; }
	if (e.key === 'Escape' || e.keyCode === 27) {
		state.presenting = false;
		officeSlidesRender();
	}
	else if (e.key === 'ArrowRight' && state.activeSlide < state.model.slides.length - 1) {
		state.activeSlide++;
		officeSlidesRender();
	}
	else if (e.key === 'ArrowLeft' && state.activeSlide > 0) {
		state.activeSlide--;
		officeSlidesRender();
	}
});

// --- saving (mirrors the grid and Writer) -------------------------------------------

function officeSlidesClearSaveTimer(state) {
	if (state && state.saveTimer) {
		clearTimeout(state.saveTimer);
		state.saveTimer = null;
	}
}

function officeSlidesScheduleSave() {
	var state = officeSlidesEdit;
	var win = officeWindowResolve();
	if (!state || state.conflict || state.saving || !state.dirty) { return; }
	officeSlidesClearSaveTimer(state);
	if (state.dirtySince && Date.now() - state.dirtySince >= 10000) {
		officeSlidesSave(false);
		return;
	}
	state.saveTimer = setTimeout(function() {
		officeWindowBind(win);
		if (officeSlidesEdit === state) {
			state.saveTimer = null;
			officeSlidesSave(false);
		}
	}, 2000);
}

function officeSlidesMarkDirty() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	state.dirty = true;
	// Every edit reaches the browser's own copy a beat later, so a reload or a
	// window closed without a save still finds the work.
	if (typeof jawnosDocNote == 'function') {
		jawnosDocNote(officeSlidesDocKey(state), state.model, officeSlidesDocBase(state));
	}
	if (state.saving) {
		state.queued = true;
		state.queuedDirty = true;
		return;
	}
	if (!state.dirtySince) { state.dirtySince = Date.now(); }
	if (state.conflict) { return; }
	officeSlidesScheduleSave();
}

function officeSlidesSaveButton(enabled) {
	officePick('#office_slides_mount .office_slides_save').prop('disabled', !enabled);
}

function officeSlidesCallSaveCallbacks(callbacks, value) {
	(callbacks || []).forEach(function(cb) {
		try { cb(value); } catch (e) {}
	});
}

function officeSlidesSaveFailed(state, callbacks, message, isConflict) {
	state.saving = false;
	state.queued = false;
	state.queuedDirty = false;
	if (isConflict) {
		state.conflict = true;
		officeSlidesClearSaveTimer(state);
		officePick('#office_slides_mount .office_slides_reload').show();
	}
	officeSlidesSaveButton(true);
	officeStatus(message, true);
	officeSlidesCallSaveCallbacks(callbacks, false);
}

// Save the live deck as the next version. manual is true for the Save button;
// an autosave on a clean deck is a no-op that still answers its callback. A
// caller arriving while a save is in flight is queued behind it (and behind
// the follow-up save its edits ask for) rather than answered early.
function officeSlidesSave(manual, onDone) {
	if (typeof manual == 'function') { onDone = manual; manual = true; }
	if (manual === undefined) { manual = true; }
	if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) {
		if (typeof onDone == 'function') { onDone(false); }
		return;
	}
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var state = officeSlidesEdit;
	var win = officeWindowResolve();
	if (!state) { done(false); return; }
	if (state.conflict) { done(false); return; }
	if (state.saving) {
		officeSlidesPendingSaveCallbacks.push(done);
		if (state.dirty) { state.queued = true; state.queuedDirty = true; }
		return;
	}
	if (!manual && !state.dirty) { done(true); return; }
	officeAdoptSavedHead(state);
	var callbacks = officeSlidesPendingSaveCallbacks;
	officeSlidesPendingSaveCallbacks = [];
	callbacks.push(done);
	var modelJson = '';
	try {
		modelJson = JSON.stringify(state.model);
	}
	catch (e) {
		officeStatus(jawnosT('The presentation could not be saved.'), true);
		officeSlidesCallSaveCallbacks(callbacks, false);
		return;
	}
	if (new Blob([modelJson]).size > 7.5 * 1024 * 1024) {
		officeStatus(jawnosT('The presentation is too large to save.'), true);
		officeSlidesCallSaveCallbacks(callbacks, false);
		return;
	}
	state.saving = true;
	state.queued = false;
	officeSlidesSaveButton(false);
	// The deck is going to the server: keep its words as a version first, and
	// clear the drafts once the save is accepted.
	officeSlidesHistorySnapshot(state);
	$.ajax({
		url: '/manager/office_app/document',
		type: 'POST',
		dataType: 'json',
		data: {
			uuid: state.uuid,
			version: state.version,
			kind: 'slides',
			title: state.title || '',
			model: modelJson,
			summary: 'slides save'
		},
		success: function(response) {
			officeWindowBind(win);
			if (officeSlidesEdit !== state) {
				officeSlidesCallSaveCallbacks(callbacks.concat(officeSlidesPendingSaveCallbacks), false);
				officeSlidesPendingSaveCallbacks = [];
				return;
			}
			if (response && response.status === 'conflict') {
				var all = callbacks.concat(officeSlidesPendingSaveCallbacks);
				officeSlidesPendingSaveCallbacks = [];
				officeSlidesSaveFailed(state, all, response.error || jawnosT('This presentation changed elsewhere; reload to fetch the saved version.'), true);
				return;
			}
			if (!response || (response.status && response.status !== 'ok')) {
				var failed = callbacks.concat(officeSlidesPendingSaveCallbacks);
				officeSlidesPendingSaveCallbacks = [];
				officeSlidesSaveFailed(state, failed, (response && response.error) || jawnosT('The presentation could not be saved.'), false);
				return;
			}
			state.version = response.version !== undefined ? response.version : state.version;
			officeNoteSavedHead(state, state.version);
			state.saving = false;
			var queuedDirty = !!state.queuedDirty;
			state.queued = false;
			state.queuedDirty = false;
			var waiting = callbacks.concat(officeSlidesPendingSaveCallbacks);
			officeSlidesPendingSaveCallbacks = [];
			officeSlidesSaveButton(true);
			officeStatus(jawnosT('Saved.'));
			if (queuedDirty) {
				state.dirty = true;
				officeSlidesPendingSaveCallbacks = waiting;
				officeSlidesDocAfterSave(state, true);
				officeSlidesScheduleSave();
			}
			else {
				state.dirty = false;
				state.dirtySince = null;
				officeSlidesDocAfterSave(state, false);
				officeSlidesHistoryBases(state);
				officeSlidesHistoryClearDrafts(state);
				officeSlidesCallSaveCallbacks(waiting, true);
			}
		},
		error: function(xhr) {
			officeWindowBind(win);
			if (officeSlidesEdit !== state) {
				officeSlidesCallSaveCallbacks(callbacks.concat(officeSlidesPendingSaveCallbacks), false);
				officeSlidesPendingSaveCallbacks = [];
				return;
			}
			var data = xhr && xhr.responseJSON;
			var all = callbacks.concat(officeSlidesPendingSaveCallbacks);
			officeSlidesPendingSaveCallbacks = [];
			if ((xhr && xhr.status === 409) || (data && data.status === 'conflict')) {
				officeSlidesSaveFailed(state, all, (data && data.error) || jawnosT('This presentation changed elsewhere; reload to fetch the saved version.'), true);
			}
			else {
				officeSlidesSaveFailed(state, all, (data && data.error) || jawnosT('The presentation could not be saved.'), false);
			}
		}
	});
}

// --- export / attach ----------------------------------------------------------
// PPTX export builds a fresh package from the house model (11_pptx.js).
// Marker images are resolved to data URLs first (the builder embeds src
// pictures only): a session thumbnail already is one; a gallery drawing is
// fetched through its /file_open picture URL. Anything that cannot be
// fetched is left as a marker shape and counted dropped by the builder.

function officeSlidesPptxFilename(title) {
	var out = String(title || '').replace(/[\x00-\x1f\/\\]/g, '').trim();
	if (!out) { out = 'presentation'; }
	return out + '.pptx';
}

function officeSlidesExportNote(report) {
	var parts = [];
	if (report && report.imagesDropped > 0) { parts.push(report.imagesDropped + ' ' + jawnosT('images dropped')); }
	if (report && report.chartsDropped > 0) { parts.push(report.chartsDropped + ' ' + jawnosT('charts dropped')); }
	if (!parts.length) { return ''; }
	return ' ' + jawnosT('Some features were dropped:') + ' ' + parts.join(', ') + '.';
}

function officeSlidesFetchDataUrl(url, onDone) {
	var request = new XMLHttpRequest();
	request.open('GET', url, true);
	request.responseType = 'blob';
	request.onload = function() {
		if (request.status !== 200 || !request.response) { onDone(null); return; }
		var reader = new FileReader();
		reader.onload = function() { onDone(typeof reader.result === 'string' ? reader.result : null); };
		reader.onerror = function() { onDone(null); };
		try { reader.readAsDataURL(request.response); }
		catch (e) { onDone(null); }
	};
	request.onerror = function() { onDone(null); };
	request.send();
}

function officeSlidesResolveMarkerImages(model, onDone) {
	var targets = [];
	(model.slides || []).forEach(function(slide) {
		(slide.shapes || []).forEach(function(shape) {
			if (!shape || shape.type !== 'image') { return; }
			if (shape.marker && typeof shape.marker.image === 'string' && shape.marker.image) {
				targets.push({ shape: shape, field: 'marker', image: shape.marker.image });
			}
			else if (typeof shape.asset === 'string' && shape.asset && typeof shape.src !== 'string') {
				targets.push({ shape: shape, field: 'asset', image: officeAssetUrl(shape.asset) });
			}
		});
	});
	var step = function(index) {
		if (index >= targets.length) { onDone(); return; }
		var target = targets[index];
		var shape = target.shape;
		var image = target.image;
		var settle = function(src) {
			if (!src) { return; }
			shape.src = src;
			if (target.field === 'marker') { delete shape.marker; }
			else { delete shape.asset; }
		};
		if (/^data:/i.test(image)) {
			settle(image);
			step(index + 1);
			return;
		}
		officeSlidesFetchDataUrl(image, function(dataUrl) {
			if (dataUrl && /^data:image\//i.test(dataUrl) && dataUrl.length <= 2 * 1024 * 1024) {
				settle(dataUrl);
			}
			step(index + 1);
		});
	};
	step(0);
}

// Commit, flush a dirty save (unless conflicted, where the local model is
// exported as-is), resolve Marker images on a copy, then build PPTX bytes
// via 11_pptx.js. onDone(bytes, report).
function officeSlidesBuildPptxBytes(onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var state = officeSlidesEdit;
	if (!state || !state.model) {
		officeStatus(jawnosT('The presentation could not be exported.'), true);
		done(null, null);
		return;
	}
	var proceed = function() {
		var live = officeSlidesEdit;
		if (!live || !live.model) {
			officeStatus(jawnosT('The presentation could not be exported.'), true);
			done(null, null);
			return;
		}
		if (typeof officePptxBuildBytes != 'function') {
			officeStatus(jawnosT('The presentation could not be exported.'), true);
			done(null, null);
			return;
		}
		var modelCopy = null;
		try { modelCopy = JSON.parse(JSON.stringify(live.model)); }
		catch (e) { modelCopy = null; }
		if (!modelCopy) {
			officeStatus(jawnosT('The presentation could not be exported.'), true);
			done(null, null);
			return;
		}
		officeSlidesResolveMarkerImages(modelCopy, function() {
			officeEnsureZip(function() {
				try {
					officePptxBuildBytes(modelCopy, live.title || '', window.JSZip, function(bytes, report) {
						if (!bytes) {
							officeStatus(jawnosT('The presentation could not be exported.'), true);
						}
						done(bytes || null, report || null);
					});
				}
				catch (e) {
					officeStatus(jawnosT('The presentation could not be exported.'), true);
					done(null, null);
				}
			}, function() {
				officeStatus(jawnosT('The ZIP library did not load.'), true);
				done(null, null);
			});
		});
	};
	var current = officeSlidesEdit;
	if (current && current.dirty && !current.conflict) {
		officeSlidesSave(true, function() { proceed(); });
	}
	else {
		proceed();
	}
}

function officeSlidesSetExporting(on) {
	var state = officeSlidesEdit;
	if (state) { state.exporting = !!on; }
	officeSlidesRender();
}

function officeSlidesExportPptx() {
	var state = officeSlidesEdit;
	var win = officeWindowResolve();
	if (!state || state.exporting) { return; }
	officeSlidesSetExporting(true);
	officeSlidesBuildPptxBytes(function(bytes, report) {
		officeWindowBind(win);
		officeSlidesSetExporting(false);
		if (!bytes) { return; }
		var blob = new Blob([bytes], { type: 'application/vnd.openxmlformats-officedocument.presentationml.presentation' });
		var link = document.createElement('a');
		link.href = URL.createObjectURL(blob);
		link.download = officeSlidesPptxFilename(state.title || '');
		document.body.appendChild(link);
		link.click();
		link.remove();
		setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
		officeStatus(jawnosT('Exported PPTX.') + officeSlidesExportNote(report));
	});
}

function officeSlidesAttachEmail() {
	var state = officeSlidesEdit;
	var win = officeWindowResolve();
	if (!state || state.exporting) { return; }
	officeSlidesSetExporting(true);
	officeSlidesBuildPptxBytes(function(bytes, report) {
		officeWindowBind(win);
		if (!bytes) {
			officeSlidesSetExporting(false);
			return;
		}
		var mime = 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
		var filename = officeSlidesPptxFilename(state.title || '');
		var blobFile = null;
		try {
			blobFile = new File([bytes], filename, { type: mime });
		}
		catch (e) {
			officeStatus(jawnosT('The presentation could not be attached to an email.'), true);
			officeSlidesSetExporting(false);
			return;
		}
		var form = new FormData();
		form.append('blob', blobFile);
		form.append('app', 'office_app');
		form.append('timestamp', String(Date.now()));
		form.append('type', 'slides');
		$.ajax({
			url: '/manager/upload_file',
			type: 'POST',
			data: form,
			dataType: 'json',
			processData: false,
			contentType: false,
			success: function(response) {
				officeWindowBind(win);
				var fileUuid = '';
				try {
					var entries = (response && response.file) ? JSON.parse(response.file) : [];
					if (Array.isArray(entries) && entries.length && entries[0]) { fileUuid = entries[0].uuid || ''; }
					else if (entries && entries.uuid) { fileUuid = entries.uuid; }
				}
				catch (e) { fileUuid = ''; }
				if (!fileUuid) {
					officeStatus((response && response.error) || jawnosT('The presentation could not be attached to an email.'), true);
					officeSlidesSetExporting(false);
					return;
				}
				var email = '';
				try { email = localStorage.getItem('mail_email') || localStorage.mail_email || ''; }
				catch (e) { email = ''; }
				$.ajax({
					url: '/manager/office_app/email_compose',
					type: 'GET',
					dataType: 'json',
					data: {
						appt_uuid: response.uuid,
						file_uuid: fileUuid,
						doc_uuid: state.uuid,
						email: email
					},
					success: function(composeResponse) {
						officeSlidesSetExporting(false);
						var note = officeSlidesExportNote(report);
						if (note) { officeStatus(jawnosT('Exported PPTX.') + note); }
						if (typeof windowDrawerOpener == 'function' && composeResponse && composeResponse.html) {
							windowDrawerOpener('office_app', composeResponse.html);
						}
						else {
							officeStatus((composeResponse && composeResponse.error) || jawnosT('The email could not be composed.'), true);
						}
					},
					error: function(xhr) {
						officeSlidesSetExporting(false);
						officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The email could not be composed.'), true);
					}
				});
			},
			error: function(xhr) {
				officeWindowBind(win);
				officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The presentation could not be attached to an email.'), true);
				officeSlidesSetExporting(false);
			}
		});
	});
}

$(document).on('click', '#office_slides_mount .office_slides_export', function() {
	officeSlidesExportPptx();
});

// --- PDF export ------------------------------------------------------------------
// Each slide is drawn to a canvas (text wrapped, tables ruled, charts drawn,
// pictures fitted) and embedded full-page with pdf-lib — the same library the
// PDF surface writes with. Marker images resolve to data URLs first, exactly
// as for PPTX export.

function officeSlidesPdfWrap(ctx2d, text, maxW) {
	var lines = [];
	String(text || '').split('\n').forEach(function(paragraph) {
		var words = String(paragraph).split(/\s+/).filter(function(w) { return w.length; });
		if (!words.length) { lines.push(''); return; }
		var line = '';
		words.forEach(function(word) {
			var trial = line ? line + ' ' + word : word;
			if (ctx2d.measureText(trial).width <= maxW || !line) { line = trial; }
			else { lines.push(line); line = word; }
		});
		if (line) { lines.push(line); }
	});
	return lines.length ? lines : [''];
}

function officeSlidesPdfLoadImage(src) {
	return new Promise(function(resolve) {
		var img = new Image();
		img.onload = function() { resolve(img); };
		img.onerror = function() { resolve(null); };
		img.src = src;
	});
}

async function officeSlidesDrawPdfShape(ctx2d, model, slide, shape, W, H, scale, ink, absBox) {
	if (!shape) { return; }
	if (shape.type === 'title' || shape.type === 'text') {
		var isTitle = shape.type === 'title';
		var textBox = (absBox || officeSlidesShapeBox(slide, shape));
		var fontPx = Math.min(H * (isTitle ? 0.068 : 0.032), textBox.h * H * (isTitle ? 0.36 : 0.2));
		ctx2d.font = (isTitle ? '700 ' : '') + Math.round(fontPx) + 'px system-ui, sans-serif';
		ctx2d.fillStyle = ink;
		var centred = isTitle && slide.layout === 'title';
		ctx2d.textAlign = centred ? 'center' : 'left';
		var tx = centred ? W / 2 : textBox.x * W;
		var ty = textBox.y * H;
		var lineH = Math.min(H * (isTitle ? 0.085 : 0.045), textBox.h * H * (isTitle ? 0.42 : 0.24));
		officeSlidesPdfWrap(ctx2d, shape.text || '', textBox.w * W).forEach(function(line) {
			ctx2d.fillText(line, tx, ty);
			ty += lineH;
		});
		ctx2d.textAlign = 'left';
	}
	else if (shape.type === 'image') {
		var src = officeSlidesShapeImageSrc(shape);
		if (!src) { return; }
		var img = await officeSlidesPdfLoadImage(src);
		if (!img || !img.naturalWidth) { return; }
		var imgBox = (absBox || officeSlidesShapeBox(slide, shape));
		var boxW = W * imgBox.w;
		var boxH = H * imgBox.h;
		var fit = Math.min(boxW / img.naturalWidth, boxH / img.naturalHeight);
		var dw = img.naturalWidth * fit;
		var dh = img.naturalHeight * fit;
		ctx2d.drawImage(img, imgBox.x * W + (boxW - dw) / 2, imgBox.y * H + (boxH - dh) / 2, dw, dh);
	}
	else if (shape.type === 'table') {
		var rows = Array.isArray(shape.rows) ? shape.rows : [];
		var cols = 0;
		rows.forEach(function(r) { if (Array.isArray(r)) { cols = Math.max(cols, r.length); } });
		if (!rows.length || !cols) { return; }
		var tableBox = (absBox || officeSlidesShapeBox(slide, shape));
		var tX = tableBox.x * W;
		var tY = tableBox.y * H;
		var tW = tableBox.w * W;
		var rowH = Math.min((H * tableBox.h) / rows.length, 44 * scale);
		var colW = tW / cols;
		ctx2d.font = Math.round(17 * scale) + 'px system-ui, sans-serif';
		ctx2d.textAlign = 'left';
		rows.forEach(function(row, ri) {
			var ry = tY + ri * rowH;
			if (ri === 0) {
				ctx2d.fillStyle = '#d9e2f3';
				ctx2d.fillRect(tX, ry, tW, rowH);
				ctx2d.fillStyle = ink;
			}
			for (var ci = 0; ci < cols; ci++) {
				var cx = tX + ci * colW;
				ctx2d.strokeStyle = '#8a8a8a';
				ctx2d.strokeRect(cx, ry, colW, rowH);
				var cellText = String((row && row[ci] && row[ci].text) || '');
				var cellLines = officeSlidesPdfWrap(ctx2d, cellText, colW - 10 * scale);
				var maxLines = Math.max(1, Math.floor(rowH / (19 * scale)));
				ctx2d.fillStyle = ink;
				cellLines.slice(0, maxLines).forEach(function(line, li) {
					ctx2d.fillText(line, cx + 5 * scale, ry + 4 * scale + li * 19 * scale);
				});
			}
		});
	}
	else if (shape.type === 'group') {
		var gBox = absBox || officeSlidesShapeBox(slide, shape);
		var fakeSlide = { layout: slide.layout, shapes: Array.isArray(shape.children) ? shape.children : [] };
		for (var gi = 0; gi < fakeSlide.shapes.length; gi++) {
			var child = fakeSlide.shapes[gi];
			if (!child || typeof child !== 'object') { continue; }
			var childBox = officeSlidesShapeBox(fakeSlide, child);
			var childAbs = {
				x: gBox.x + childBox.x * gBox.w,
				y: gBox.y + childBox.y * gBox.h,
				w: childBox.w * gBox.w,
				h: childBox.h * gBox.h
			};
			await officeSlidesDrawPdfShape(ctx2d, model, fakeSlide, child, W, H, scale, ink, childAbs);
		}
	}
	else if (shape.type === 'pie') {
		var pieBox = absBox || officeSlidesShapeBox(slide, shape);
		var pieSeries = (Array.isArray(shape.series) && shape.series.length) ? shape.series[0] : null;
		if (pieSeries) {
			var pcx = (pieBox.x + pieBox.w / 2) * W;
			var pcy = (pieBox.y + pieBox.h / 2) * H;
			var prad = Math.min(pieBox.w * W, pieBox.h * H) / 2 * 0.92;
			var ptotal = 0;
			pieSeries.values.forEach(function(v) { ptotal += Math.abs(Number(v) || 0); });
			if (shape.title) {
				ctx2d.font = '700 ' + Math.round(22 * scale) + 'px system-ui, sans-serif';
				ctx2d.textAlign = 'center';
				ctx2d.fillStyle = ink;
				ctx2d.fillText(officeSlidesResolve(shape.title), pcx, pieBox.y * H);
				ctx2d.textAlign = 'left';
			}
			if (ptotal > 0) {
				var pang = -Math.PI / 2;
				pieSeries.values.forEach(function(v, vi) {
					var av = Math.abs(Number(v) || 0);
					if (!(av > 0)) { return; }
					var sweep = (av / ptotal) * Math.PI * 2;
					ctx2d.beginPath();
					ctx2d.moveTo(pcx, pcy);
					ctx2d.arc(pcx, pcy, prad, pang, pang + sweep);
					ctx2d.closePath();
					ctx2d.fillStyle = officeSlidesChartColours[vi % officeSlidesChartColours.length];
					ctx2d.fill();
					pang += sweep;
				});
			}
		}
	}
	else if (shape.type === 'scatter') {
		var scBox = absBox || officeSlidesShapeBox(slide, shape);
		var scSeries = Array.isArray(shape.series) ? shape.series : [];
		var scMax = officeSlidesChartMax(shape);
		var scXMax = 0;
		scSeries.forEach(function(ser) {
			(ser.xvalues || []).forEach(function(xv) { scXMax = Math.max(scXMax, Math.abs(Number(xv) || 0)); });
		});
		if (!scXMax) { scXMax = Math.max(1, Array.isArray(shape.categories) ? shape.categories.length : 0); }
		if (shape.title) {
			ctx2d.font = '700 ' + Math.round(22 * scale) + 'px system-ui, sans-serif';
			ctx2d.textAlign = 'center';
			ctx2d.fillStyle = ink;
			ctx2d.fillText(officeSlidesResolve(shape.title), scBox.x * W + scBox.w * W / 2, scBox.y * H);
			ctx2d.textAlign = 'left';
		}
		var scPX = scBox.x * W + scBox.w * W * 0.08;
		var scPY = scBox.y * H + scBox.h * H * 0.14;
		var scPW = scBox.w * W * 0.88;
		var scPH = scBox.h * H * 0.68;
		var scBase = scPY + scPH;
		ctx2d.strokeStyle = ink;
		ctx2d.beginPath();
		ctx2d.moveTo(scPX, scBase);
		ctx2d.lineTo(scPX + scPW, scBase);
		ctx2d.stroke();
		scSeries.forEach(function(ser, sIdx) {
			ctx2d.fillStyle = officeSlidesChartColours[sIdx % officeSlidesChartColours.length];
			ser.values.forEach(function(v, vi) {
				var xv = (ser.xvalues && vi < ser.xvalues.length) ? Number(ser.xvalues[vi]) : vi + 1;
				var px = scPX + (Math.abs(xv) / scXMax) * scPW;
				var py = Number(v) < 0 ? scBase + (Math.abs(Number(v)) / scMax) * scPH : scBase - (Math.abs(Number(v)) / scMax) * scPH;
				ctx2d.beginPath();
				ctx2d.arc(px, py, Math.max(1.5, 4 * scale), 0, Math.PI * 2);
				ctx2d.fill();
			});
		});
		ctx2d.fillStyle = ink;
		ctx2d.font = Math.round(13 * scale) + 'px system-ui, sans-serif';
		ctx2d.textAlign = 'right';
		ctx2d.fillText(String(scXMax), scPX + scPW, scBase + 20 * scale);
		ctx2d.textAlign = 'left';
	}
	else if (shape.type === 'chart') {
		var cats = Array.isArray(shape.categories) ? shape.categories : [];
		var series = Array.isArray(shape.series) ? shape.series : [];
		var max = officeSlidesChartMax(shape);
		var chartBox = (absBox || officeSlidesShapeBox(slide, shape));
		if (shape.title) {
			ctx2d.font = '700 ' + Math.round(22 * scale) + 'px system-ui, sans-serif';
			ctx2d.textAlign = 'center';
			ctx2d.fillStyle = ink;
			ctx2d.fillText(String(shape.title), chartBox.x * W + chartBox.w * W / 2, chartBox.y * H);
			ctx2d.textAlign = 'left';
		}
		var pX = chartBox.x * W + chartBox.w * W * 0.05;
		var pY = chartBox.y * H + chartBox.h * H * 0.12;
		var pW = chartBox.w * W * 0.9;
		var pH = chartBox.h * H * 0.72;
		var baseY = pY + pH;
		ctx2d.strokeStyle = ink;
		ctx2d.beginPath();
		ctx2d.moveTo(pX, baseY);
		ctx2d.lineTo(pX + pW, baseY);
		ctx2d.stroke();
		var count = Math.max(1, cats.length);
		var slotW = pW / count;
		ctx2d.font = Math.round(13 * scale) + 'px system-ui, sans-serif';
		if (shape.chart === 'line') {
			series.forEach(function(ser, sIdx) {
				var colour = officeSlidesChartColours[sIdx % officeSlidesChartColours.length];
				ctx2d.strokeStyle = colour;
				ctx2d.fillStyle = colour;
				ctx2d.lineWidth = Math.max(1, 3 * scale);
				ctx2d.beginPath();
				ser.values.forEach(function(v, vi) {
					var px = pX + slotW * (vi + 0.5);
					var py = Number(v) < 0 ? baseY + (Math.abs(Number(v)) / max) * pH : baseY - (Math.abs(Number(v)) / max) * pH;
					if (vi === 0) { ctx2d.moveTo(px, py); } else { ctx2d.lineTo(px, py); }
				});
				ctx2d.stroke();
				ser.values.forEach(function(v, vi) {
					var px = pX + slotW * (vi + 0.5);
					var py = Number(v) < 0 ? baseY + (Math.abs(Number(v)) / max) * pH : baseY - (Math.abs(Number(v)) / max) * pH;
					ctx2d.beginPath();
					ctx2d.arc(px, py, Math.max(1.5, 4 * scale), 0, Math.PI * 2);
					ctx2d.fill();
				});
			});
		}
		else {
			var barW = Math.max(3, slotW / Math.max(1, series.length) * 0.72);
			series.forEach(function(ser, sIdx) {
				ctx2d.fillStyle = officeSlidesChartColours[sIdx % officeSlidesChartColours.length];
				ser.values.forEach(function(v, vi) {
					var bh = (Math.abs(Number(v) || 0) / max) * pH;
					var bx = pX + slotW * vi + (slotW - barW * series.length) / 2 + sIdx * barW;
					var by = Number(v) < 0 ? baseY : baseY - bh;
					ctx2d.fillRect(bx, by, barW, Math.max(1, bh));
				});
			});
		}
		ctx2d.fillStyle = ink;
		ctx2d.textAlign = 'center';
		cats.forEach(function(cat, ci) {
			var text = String(cat === null || cat === undefined ? '' : cat);
			if (text.length > 14) { text = text.slice(0, 13) + '…'; }
			ctx2d.fillText(text, pX + slotW * (ci + 0.5), baseY + 8 * scale);
		});
		ctx2d.textAlign = 'left';
	}
}

async function officeSlidesDrawPdfSlide(canvas, model, slide) {
	var ctx2d = canvas.getContext('2d');
	var W = canvas.width;
	var H = canvas.height;
	var scale = H / 720;
	var background = (slide && slide.background) || (model.theme && model.theme.background) || '#ffffff';
	ctx2d.fillStyle = officeSlidesIsColour(background) ? background : '#ffffff';
	ctx2d.fillRect(0, 0, W, H);
	var ink = (model.theme && officeSlidesIsColour(model.theme.ink)) ? model.theme.ink : '#111827';
	ctx2d.fillStyle = ink;
	ctx2d.textBaseline = 'top';
	if (!slide || slide.layout === 'blank') { return; }
	var shapes = Array.isArray(slide.shapes) ? slide.shapes : [];
	for (var si = 0; si < shapes.length; si++) {
		var shape = shapes[si];
		if (shape && typeof shape === 'object') {
			await officeSlidesDrawPdfShape(ctx2d, model, slide, shape, W, H, scale, ink, null);
		}
	}
}

function officeSlidesExportPdf() {
	var state = officeSlidesEdit;
	if (!state || state.exporting) { return; }
	officeSlidesSetExporting(true);
	var finish = function() { officeSlidesSetExporting(false); };
	var proceed = function() {
		var live = officeSlidesEdit;
		if (!live || !live.model || typeof officeEnsurePdfLib != 'function' || typeof PDFLib === 'undefined') {
			officeStatus(jawnosT('The PDF export library did not load.'), true);
			finish();
			return;
		}
		var modelCopy = null;
		try { modelCopy = JSON.parse(JSON.stringify(live.model)); }
		catch (e) { modelCopy = null; }
		if (!modelCopy) {
			officeStatus(jawnosT('The presentation could not be exported as PDF.'), true);
			finish();
			return;
		}
		officeSlidesResolveMarkerImages(modelCopy, function() {
			officeEnsurePdfLib(async function() {
				try {
					var docSize = (modelCopy.size && typeof modelCopy.size === 'object') ? modelCopy.size : {};
					var cw = Math.max(320, Math.min(3840, Math.round(Number(docSize.w) || 1280)));
					var ch = Math.max(180, Math.min(2160, Math.round(Number(docSize.h) || 720)));
					var pdf = await PDFLib.PDFDocument.create();
					var slides = Array.isArray(modelCopy.slides) ? modelCopy.slides : [];
					for (var i = 0; i < slides.length; i++) {
						var canvas = document.createElement('canvas');
						canvas.width = cw;
						canvas.height = ch;
						await officeSlidesDrawPdfSlide(canvas, modelCopy, slides[i]);
						var dataUrl = canvas.toDataURL('image/png');
						var b64 = String(dataUrl).split(',')[1] || '';
						var bin = atob(b64);
						var bytes = new Uint8Array(bin.length);
						for (var bi = 0; bi < bin.length; bi++) { bytes[bi] = bin.charCodeAt(bi); }
						var embedded = await pdf.embedPng(bytes);
						var page = pdf.addPage([cw * 0.75, ch * 0.75]);
						page.drawImage(embedded, { x: 0, y: 0, width: cw * 0.75, height: ch * 0.75 });
					}
					var pdfBytes = await pdf.save();
					var blob = new Blob([pdfBytes], { type: 'application/pdf' });
					var link = document.createElement('a');
					link.href = URL.createObjectURL(blob);
					link.download = officeSlidesPptxFilename(live.title || '').replace(/\.pptx$/i, '.pdf');
					document.body.appendChild(link);
					link.click();
					link.remove();
					setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
					officeStatus(jawnosT('Exported PDF.'));
				}
				catch (e) {
					officeStatus(jawnosT('The presentation could not be exported as PDF.'), true);
				}
				finish();
			}, function() {
				officeStatus(jawnosT('The PDF export library did not load.'), true);
				finish();
			});
		});
	};
	var current = officeSlidesEdit;
	if (current && current.dirty && !current.conflict) {
		officeSlidesSave(true, function() { proceed(); });
	}
	else {
		proceed();
	}
}

$(document).on('click', '#office_slides_mount .office_slides_export_pdf', function() {
	officeSlidesExportPdf();
});

// Print every slide full-page: the same canvas drawing as Export PDF, one
// image per page in the print iframe.
function officeSlidesPrint() {
	var state = officeSlidesEdit;
	if (!state || state.exporting) { return; }
	officeSlidesSetExporting(true);
	var finish = function() { officeSlidesSetExporting(false); };
	var proceed = function() {
		var live = officeSlidesEdit;
		if (!live || !live.model) {
			officeStatus(jawnosT('There is no presentation to print yet.'), true);
			finish();
			return;
		}
		var modelCopy = null;
		try { modelCopy = JSON.parse(JSON.stringify(live.model)); }
		catch (e) { modelCopy = null; }
		if (!modelCopy) {
			officeStatus(jawnosT('The presentation could not be printed.'), true);
			finish();
			return;
		}
		officeSlidesResolveMarkerImages(modelCopy, async function() {
			try {
				var docSize = (modelCopy.size && typeof modelCopy.size === 'object') ? modelCopy.size : {};
				var cw = Math.max(320, Math.min(3840, Math.round(Number(docSize.w) || 1280)));
				var ch = Math.max(180, Math.min(2160, Math.round(Number(docSize.h) || 720)));
				var pages = '';
				var slides = Array.isArray(modelCopy.slides) ? modelCopy.slides : [];
				for (var i = 0; i < slides.length; i++) {
					var canvas = document.createElement('canvas');
					canvas.width = cw;
					canvas.height = ch;
					await officeSlidesDrawPdfSlide(canvas, modelCopy, slides[i]);
					pages += '<div class="office_print_page"><img src="' + canvas.toDataURL('image/png') + '" alt=""></div>';
				}
				var landscape = cw > ch;
				var html = '<!DOCTYPE html><html><head><meta charset="utf-8"><style>' +
					'@page { margin: 8mm; size: A4 ' + (landscape ? 'landscape' : 'portrait') + '; }' +
					'body { margin: 0; } .office_print_page { page-break-after: always; }' +
					'.office_print_page:last-child { page-break-after: auto; }' +
					'img { width: 100%; display: block; }' +
					'</style></head><body>' + pages + '</body></html>';
				if (typeof officePrintHtml == 'function') { officePrintHtml(html); }
			}
			catch (e) {
				officeStatus(jawnosT('The presentation could not be printed.'), true);
			}
			finish();
		});
	};
	var current = officeSlidesEdit;
	if (current && current.dirty && !current.conflict) {
		officeSlidesSave(true, function() { proceed(); });
	}
	else {
		proceed();
	}
}

$(document).on('click', '#office_slides_mount .office_slides_print', function() {
	officeSlidesPrint();
});

$(document).on('click', '#office_slides_mount .office_slides_attach', function() {
	officeSlidesAttachEmail();
});

function officeSlidesReload() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	officeSlidesLoadDocument(state.uuid, function(ok) {
		if (!ok) { return; }
		officeSlidesRender();
		officeStatus(jawnosT('Reloaded the saved version.'));
	});
}

// Pure slide-order helper for Slice 5: returns a reordered copy and never
// mutates the caller's array. Invalid indices return an unchanged copy.
function officeSlidesReorderedSlides(slides, from, to) {
	if (!Array.isArray(slides)) { return []; }
	var i = Math.floor(Number(from));
	var j = Math.floor(Number(to));
	if (!isFinite(i) || !isFinite(j) || i < 0 || i >= slides.length || j < 0 || j >= slides.length) {
		return slides.slice();
	}
	var out = slides.slice();
	var held = out.splice(i, 1)[0];
	out.splice(j, 0, held);
	return out;
}

// Model wrapper used by UI actions. Returns the destination index or -1.
function officeSlidesReorderSlide(model, from, to) {
	if (!model || !Array.isArray(model.slides)) { return -1; }
	var i = Math.floor(Number(from));
	var j = Math.floor(Number(to));
	if (!isFinite(i) || !isFinite(j) || i < 0 || i >= model.slides.length || j < 0 || j >= model.slides.length) {
		return -1;
	}
	model.slides = officeSlidesReorderedSlides(model.slides, i, j);
	return j;
}

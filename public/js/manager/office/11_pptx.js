// Office Presentation: host-free pure PPTX importer + exporter.
//
// No DOM, no jQuery, no manager globals of its own: like 09_docx.js it is a
// plain function over strings, arrays and Uint8Array, so it loads in the
// browser bundle and in a bare vm alike. It rides on 09_docx.js's hardened
// helpers (the XML parser, zip caps, rels/content-types readers, base64 and
// data-URL codecs), which the bundle loads first; in tests both files load.
//
// Exports (globals, manager-office style):
//   officePptxParse(zip [, opts]) -> Promise<{model}|{error,refused:true}>
//     zip is a JSZip instance the caller has already loaded. Never throws,
//     never rejects. opts.macro === true refuses immediately.
//   officePptxBuildParts(model [, title]) -> {parts, report}
//     Pure synchronous part map, for testability. Images embed only from
//     src data URLs; marker/asset shapes are counted dropped here (the
//     caller resolves Marker images to data URLs first, 10_slides.js).
//   officePptxBuildBytes(model, title, JSZipLib, onDone)
//     Callback style (matches officeEnsureZip): onDone(bytesOrNull, report)
//     with report {imagesEmbedded, imagesDropped, notesWritten, slidesWritten}.
//
// Model: the house slides model (10_slides.js) plus importReport
// {converted:{...}, dropped:{...}} on import. Slide text becomes title/text
// shapes (table cells join with ' | ' into a text shape), pictures become
// image shapes carrying data URLs under the DOCX import caps (oversize or
// unsupported pictures become bracketed text placeholders, counted), chart
// and other graphic frames are dropped and counted, layouts are simplified
// to the house three, and speaker notes ride along. Macro-enabled packages
// are refused, as with DOCX.

// ---------------------------------------------------------------- constants

var officePptxXmlDecl = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
var officePptxEmuPerPx = 9525; // 914400 EMU/inch at 96 dpi
var officePptxMaxSlides = 200;
var officePptxMaxShapesPerSlide = 50;
var officePptxMaxImageBytes = 768 * 1024;
var officePptxMaxCumulativeImages = 4 * 1024 * 1024;
var officePptxMaxShapeText = 10000;
var officePptxPNs = 'http://schemas.openxmlformats.org/presentationml/2006/main';
var officePptxANs = 'http://schemas.openxmlformats.org/drawingml/2006/main';
var officePptxRNs = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';

// --------------------------------------------------------------- small utils

function officePptxTextOfTxBody(txBody) {
	if (!txBody) { return ''; }
	var paras = [];
	officeDocxChildrenByLocal(txBody, 'p').forEach(function(pNode) {
		var text = '';
		var walk = function(node) {
			if (!node || !node.children) { return; }
			node.children.forEach(function(child) {
				if (!officeDocxIsElement(child)) { return; }
				if (child.name === 't') { text += officeDocxTextContent(child); return; }
				if (child.name === 'br') { text += '\n'; return; }
				walk(child);
			});
		};
		walk(pNode);
		paras.push(text);
	});
	return paras.join('\n');
}

function officePptxPlaceholderType(spNode) {
	var nvPr = officeDocxFindFirst(spNode, 'nvPr');
	var ph = nvPr ? officeDocxChildByLocal(nvPr, 'ph') : null;
	if (!ph) { return ''; }
	return String(officeDocxAttr(ph, 'type') || '');
}

function officePptxShapeName(spNode) {
	var cNvPr = officeDocxFindFirst(spNode, 'cNvPr');
	if (!cNvPr) { return ''; }
	return String(officeDocxAttr(cNvPr, 'name') || '');
}

function officePptxMimeSniff(bytes, extMime, ext) {
	if (bytes && bytes.length >= 12 && bytes[0] === 0x52 && bytes[1] === 0x49 &&
			bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) {
		return 'image/webp';
	}
	var dims = officeDocxImageDims(bytes);
	if (dims) {
		if (bytes[0] === 137) { return 'image/png'; }
		if (bytes[0] === 71) { return 'image/gif'; }
		if (bytes[0] === 0xFF) { return 'image/jpeg'; }
	}
	return (extMime && extMime[ext]) || officeDocxMimeByExt[ext] || '';
}

async function officePptxLoadImage(relId, picNode, ctx, slideRels, baseDir) {
	var cNvPr = officeDocxFindFirst(picNode, 'cNvPr');
	var alt = '';
	if (cNvPr) {
		alt = String(officeDocxAttr(cNvPr, 'descr') || officeDocxAttr(cNvPr, 'title') || officeDocxAttr(cNvPr, 'name') || '');
	}
	var dropped = function() {
		ctx.incDrop('images');
		return { type: 'text', text: '[Image dropped on import' + (alt ? ': ' + alt : '') + ']' };
	};
	var blip = officeDocxFindFirst(picNode, 'blip');
	var embed = blip ? (officeDocxAttr(blip, 'r:embed') || officeDocxAttr(blip, 'embed') || '') : '';
	var link = blip ? (officeDocxAttr(blip, 'r:link') || officeDocxAttr(blip, 'link') || '') : '';
	var target0 = link || embed;
	var rel = slideRels[String(target0)];
	if (!rel || !embed) { return dropped(); }
	var target = rel.target || '';
	if (rel.targetMode === 'External' || /^[a-z][a-z0-9+.-]*:/i.test(target) || target.charAt(0) === '#') {
		return dropped();
	}
	var path = officeDocxResolveTarget(baseDir, target);
	var cached = ctx.imageCache[path];
	if (cached) {
		if (cached.dataUrl) { return { type: 'image', src: cached.dataUrl, alt: alt }; }
		return dropped();
	}
	var ext = officeDocxExtOf(path);
	var supported = { png: true, jpg: true, jpeg: true, gif: true, webp: true };
	if (!supported[ext]) {
		ctx.imageCache[path] = { tooLarge: true };
		return dropped();
	}
	if (ctx.largeMedia[path] || ctx.largeMediaLower[String(path).toLowerCase()]) {
		ctx.imageCache[path] = { tooLarge: true };
		return dropped();
	}
	var bytes = null;
	try { bytes = await officeDocxReadBytesPart(ctx, path); }
	catch (e) { bytes = null; }
	if (!bytes || !bytes.length || bytes.length > officePptxMaxImageBytes ||
			ctx.cumImageBytes + bytes.length > officePptxMaxCumulativeImages) {
		ctx.imageCache[path] = { tooLarge: true };
		return dropped();
	}
	var mime = officePptxMimeSniff(bytes, ctx.extMime, ext);
	if (!supported[officeDocxExtOf('x.' + (mime === 'image/jpeg' ? 'jpg' : mime === 'image/png' ? 'png' : mime === 'image/gif' ? 'gif' : mime === 'image/webp' ? 'webp' : ''))]) {
		ctx.imageCache[path] = { tooLarge: true };
		return dropped();
	}
	ctx.cumImageBytes += bytes.length;
	var dataUrl = 'data:' + mime + ';base64,' + officeDocxB64Encode(bytes);
	ctx.imageCache[path] = { dataUrl: dataUrl };
	return { type: 'image', src: dataUrl, alt: alt };
}

function officePptxTableText(tblNode) {
	var rows = [];
	officeDocxChildrenByLocal(tblNode, 'tr').forEach(function(tr) {
		var cells = [];
		officeDocxChildrenByLocal(tr, 'tc').forEach(function(tc) {
			var txBody = officeDocxChildByLocal(tc, 'txBody');
			cells.push(txBody ? officePptxTextOfTxBody(txBody) : officeDocxTextContent(tc));
		});
		rows.push(cells.join(' | '));
	});
	return rows.join('\n');
}

// A real house table shape from an a:tbl node: capped rows/columns of plain
// cell text (newlines inside a cell flatten to spaces).
function officePptxTableShape(tblNode, ctx) {
	var rows = [];
	var rowNodes = officeDocxChildrenByLocal(tblNode, 'tr');
	for (var r = 0; r < rowNodes.length && r < 100; r++) {
		var cells = [];
		var cellNodes = officeDocxChildrenByLocal(rowNodes[r], 'tc');
		for (var c = 0; c < cellNodes.length && c < 20; c++) {
			var txBody = officeDocxChildByLocal(cellNodes[c], 'txBody');
			var text = txBody ? officePptxTextOfTxBody(txBody) : officeDocxTextContent(cellNodes[c]);
			text = String(text || '').replace(/\s*\n\s*/g, ' ').replace(/^\s+|\s+$/g, '');
			if (text.length > 2000) { text = text.slice(0, 2000); ctx.incDrop('truncated'); }
			cells.push({ text: text });
		}
		if (cells.length) { rows.push(cells); }
	}
	if (!rows.length) { return null; }
	return { type: 'table', rows: rows };
}

function officePptxCacheValues(node) {
	var out = [];
	if (!node) { return out; }
	officeDocxFindAll(node, 'v').forEach(function(vNode) {
		out.push(officeDocxTextContent(vNode));
	});
	return out;
}

// A native chart shape from a graphicFrame's chart part, read from the
// cached series data PowerPoint embeds (bar and line charts only). Returns
// null when the chart is another kind or carries no cached data.
async function officePptxParseChart(frameNode, ctx, slideRels, baseDir) {
	var chartNode = officeDocxFindFirst(frameNode, 'chart');
	if (!chartNode) { return null; }
	var rid = String(officeDocxAttr(chartNode, 'r:id') || officeDocxAttr(chartNode, 'id') || '');
	var rel = rid ? slideRels[rid] : null;
	if (!rel || rel.targetMode === 'External' || /^[a-z][a-z0-9+.-]*:/i.test(rel.target || '')) { return null; }
	var path = officeDocxResolveTarget(baseDir, rel.target || '');
	var chartText = null;
	try { chartText = await officeDocxReadTextPart(ctx, path, officeDocxMaxOtherXml); }
	catch (e) { return null; }
	var root = officeDocxTryParseXml(chartText);
	if (!root) { return null; }
	var chartEl = officeDocxFindFirst(root, 'chart');
	var plotArea = chartEl ? officeDocxFindFirst(chartEl, 'plotArea') : null;
	if (!plotArea) { return null; }
	var kind = '';
	if (officeDocxFindFirst(plotArea, 'barChart')) { kind = 'bar'; }
	else if (officeDocxFindFirst(plotArea, 'lineChart')) { kind = 'line'; }
	else if (officeDocxFindFirst(plotArea, 'pieChart')) { kind = 'pie'; }
	else if (officeDocxFindFirst(plotArea, 'scatterChart')) { kind = 'scatter'; }
	else { return null; }
	var title = '';
	var titleEl = chartEl ? officeDocxChildByLocal(chartEl, 'title') : null;
	if (titleEl) {
		var parts = [];
		officeDocxFindAll(titleEl, 't').forEach(function(tNode) { parts.push(officeDocxTextContent(tNode)); });
		title = parts.join('').replace(/^\s+|\s+$/g, '').slice(0, 200);
	}
	var series = [];
	var categories = [];
	var serNodes = officeDocxChildrenByLocal(plotArea, 'barChart')
		.concat(officeDocxChildrenByLocal(plotArea, 'lineChart'))
		.concat(officeDocxChildrenByLocal(plotArea, 'pieChart'))
		.concat(officeDocxChildrenByLocal(plotArea, 'scatterChart'));
	// ser elements live inside the chart-type element; collect them there.
	var serList = [];
	serNodes.forEach(function(group) {
		officeDocxChildrenByLocal(group, 'ser').forEach(function(ser) { serList.push(ser); });
	});
	for (var i = 0; i < serList.length && series.length < 10; i++) {
		var ser = serList[i];
		var name = '';
		var tx = officeDocxChildByLocal(ser, 'tx');
		if (tx) {
			var txVals = officePptxCacheValues(tx);
			if (txVals.length) { name = String(txVals[0]).slice(0, 100); }
		}
		var values = [];
		var valNode = officeDocxChildByLocal(ser, 'val');
		var rawVals = officePptxCacheValues(valNode);
		for (var vi = 0; vi < rawVals.length && values.length < 50; vi++) {
			var n = Number(rawVals[vi]);
			if (isFinite(n) && /^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/.test(String(rawVals[vi]).trim())) { values.push(n); }
		}
		if (!values.length) { continue; }
		var xvalues = null;
		if (kind === 'scatter') {
			var xNode = officeDocxChildByLocal(ser, 'xVal');
			var rawX = officePptxCacheValues(xNode);
			xvalues = [];
			for (var xi = 0; xi < rawX.length && xvalues.length < 50; xi++) {
				var xn = Number(rawX[xi]);
				if (isFinite(xn) && /^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/.test(String(rawX[xi]).trim())) { xvalues.push(xn); }
			}
			if (!xvalues.length) { xvalues = null; }
		}
		if (!categories.length) {
			var catNode = officeDocxChildByLocal(ser, 'cat');
			var rawCats = officePptxCacheValues(catNode);
			categories = rawCats.slice(0, 50).map(function(c) { return String(c).slice(0, 100); });
			if (!categories.length && xvalues) {
				categories = xvalues.map(function(xv) { return String(xv); });
			}
		}
		var cleanSer = { name: name, values: values };
		if (xvalues) { cleanSer.xvalues = xvalues; }
		series.push(cleanSer);
		if (kind === 'pie') { break; }
	}
	if (!series.length) { return null; }
	while (categories.length < series[0].values.length) { categories.push(String(categories.length + 1)); }
	return { type: 'chart', chart: kind, title: title, categories: categories.slice(0, 50), series: series };
}

// A shape's concrete position as slide fractions, from its xfrm (spPr for
// shapes/pictures, direct xfrm for graphic frames). Null when the shape
// inherits its layout placeholder position (no xfrm of its own).
function officePptxShapePos(node, emuW, emuH) {
	if (!node || !emuW || !emuH) { return null; }
	var xfrm = officeDocxFindFirst(node, 'xfrm');
	if (!xfrm) { return null; }
	var off = officeDocxChildByLocal(xfrm, 'off');
	var ext = officeDocxChildByLocal(xfrm, 'ext');
	if (!off || !ext) { return null; }
	var x = Number(officeDocxAttr(off, 'x')) / emuW;
	var y = Number(officeDocxAttr(off, 'y')) / emuH;
	var w = Number(officeDocxAttr(ext, 'cx')) / emuW;
	var h = Number(officeDocxAttr(ext, 'cy')) / emuH;
	if (!isFinite(x) || !isFinite(y) || !isFinite(w) || !isFinite(h)) { return null; }
	if (w <= 0 || h <= 0 || x < -0.01 || y < -0.01 || x + w > 1.01 || y + h > 1.01) { return null; }
	var round4 = function(n) { return Math.round(n * 10000) / 10000; };
	return {
		x: Math.max(0, round4(x)),
		y: Math.max(0, round4(y)),
		w: Math.min(1, round4(w)),
		h: Math.min(1, round4(h))
	};
}

function officePptxSlideBackground(cSld) {
	if (!cSld) { return ''; }
	var bg = officeDocxChildByLocal(cSld, 'bg');
	var clr = bg ? officeDocxFindFirst(bg, 'srgbClr') : null;
	var val = clr ? String(officeDocxAttr(clr, 'val') || '') : '';
	return /^[0-9a-fA-F]{6}$/.test(val) ? '#' + val.toLowerCase() : '';
}

async function officePptxParseSlide(ctx, slidePath, slidesBaseDir) {
	var slideText = await officeDocxReadTextPart(ctx, slidePath, officeDocxMaxOtherXml);
	if (slideText === null) { return null; }
	var root = officeDocxTryParseXml(slideText);
	if (!root) { return null; }
	var rels = {};
	var relsPath = slidesBaseDir + '_rels/' + officeDocxBaseName(slidePath) + '.rels';
	var relsRoot = officeDocxTryParseXml(await officeDocxReadTextPart(ctx, relsPath, officeDocxMaxOtherXml));
	rels = officeDocxParseRels(relsRoot);
	var cSld = officeDocxFindFirst(root, 'cSld');
	var spTree = cSld ? officeDocxChildByLocal(cSld, 'spTree') : null;
	// Transitions and animations are dropped and reported (docs/office-roadmap.md
	// §6.3, Presentation dropped): a p:transition or p:timing on the slide XML
	// is counted once per slide, the same way other dropped parts are.
	if (officeDocxChildByLocal(root, 'transition')) { ctx.incDrop('transitions'); }
	if (officeDocxChildByLocal(root, 'timing')) { ctx.incDrop('animations'); }
	var shapes = [];
	var nextShapeId = 1;

	var shapeTotal = 0;
	var pushShape = function(shape, targetList) {
		var target = Array.isArray(targetList) ? targetList : shapes;
		if (target === shapes && shapes.length >= officePptxMaxShapesPerSlide) {
			ctx.incDrop('shapes');
			return;
		}
		if (++shapeTotal > 200) {
			ctx.incDrop('shapes');
			return;
		}
		if (shape.type === 'title' || shape.type === 'text') {
			var text = String(shape.text || '');
			if (text.length > officePptxMaxShapeText) {
				text = text.slice(0, officePptxMaxShapeText);
				ctx.incDrop('truncated');
			}
			shape.text = text;
		}
		shape.id = 'x' + (nextShapeId++);
		// Keep a stable key order for the stored model.
		var ordered = { id: shape.id, type: shape.type };
		if (shape.type === 'image') {
			ordered.src = shape.src;
			ordered.alt = shape.alt || '';
			ctx.incConv('images');
		}
		else if (shape.type === 'table') {
			ordered.rows = shape.rows;
			ctx.incConv('tables');
		}
		else if (shape.type === 'chart') {
			ordered.chart = shape.chart;
			ordered.title = shape.title || '';
			ordered.categories = shape.categories;
			ordered.series = shape.series;
			ctx.incConv('charts');
		}
		else if (shape.type === 'group') {
			ordered.children = shape.children;
			ctx.incConv('groups');
		}
		else {
			ordered.text = shape.text;
			ctx.incConv('textShapes');
		}
		if (shape.pos) { ordered.pos = shape.pos; }
		target.push(ordered);
	};

	var walkShapes = async function(tree, targetList, unitW, unitH) {
		var emuW = unitW || ctx.slideEmuW;
		var emuH = unitH || ctx.slideEmuH;
		var children = (tree && tree.children) || [];
		for (var i = 0; i < children.length; i++) {
			var node = children[i];
			if (!officeDocxIsElement(node) || node.name === 'nvGrpSpPr' || node.name === 'grpSpPr') { continue; }
			if (node.name === 'sp') {
				var txBody = officeDocxChildByLocal(node, 'txBody');
				var text = txBody ? officePptxTextOfTxBody(txBody) : '';
				var phType = officePptxPlaceholderType(node);
				var isTitle = (phType === 'title' || phType === 'ctrTitle');
				var trimmed = text.replace(/^\s+|\s+$/g, '');
				if (!trimmed && !isTitle) { continue; }
				pushShape({ type: isTitle ? 'title' : 'text', text: trimmed,
					pos: officePptxShapePos(node, emuW, emuH) || undefined }, targetList);
			}
			else if (node.name === 'pic') {
				var image = await officePptxLoadImage('', node, ctx, rels, slidesBaseDir);
				image.pos = officePptxShapePos(node, emuW, emuH) || undefined;
				pushShape(image, targetList);
			}
			else if (node.name === 'graphicFrame') {
				var tbl = officeDocxFindFirst(node, 'tbl');
				if (tbl) {
					var tableShape = officePptxTableShape(tbl, ctx);
					if (tableShape) {
						tableShape.pos = officePptxShapePos(node, emuW, emuH) || undefined;
						pushShape(tableShape, targetList);
					}
				}
				else if (officeDocxFindFirst(node, 'chart')) {
					var chartShape = await officePptxParseChart(node, ctx, rels, slidesBaseDir);
					if (chartShape) {
						chartShape.pos = officePptxShapePos(node, emuW, emuH) || undefined;
						pushShape(chartShape, targetList);
					}
					else {
						ctx.incDrop('charts');
						pushShape({ type: 'text', text: '[Chart dropped on import]',
							pos: officePptxShapePos(node, emuW, emuH) || undefined }, targetList);
					}
				}
				else {
					ctx.incDrop('graphics');
					pushShape({ type: 'text', text: '[Diagram dropped on import]' }, targetList);
				}
			}
			else if (node.name === 'grpSp') {
				var groupKids = [];
				// Children live in the group's child coordinate space
				// (chOff/chExt), so their positions divide by those dims.
				var childUnitW = emuW;
				var childUnitH = emuH;
				var grpXfrm = officeDocxFindFirst(node, 'xfrm');
				var chExt = grpXfrm ? officeDocxChildByLocal(grpXfrm, 'chExt') : null;
				var grpExt = grpXfrm ? officeDocxChildByLocal(grpXfrm, 'ext') : null;
				var chW = Number(chExt ? officeDocxAttr(chExt, 'cx') : NaN);
				var chH = Number(chExt ? officeDocxAttr(chExt, 'cy') : NaN);
				if (isFinite(chW) && chW > 0) { childUnitW = chW; }
				else if (grpExt) {
					var ew = Number(officeDocxAttr(grpExt, 'cx'));
					if (isFinite(ew) && ew > 0) { childUnitW = ew; }
				}
				if (isFinite(chH) && chH > 0) { childUnitH = chH; }
				else if (grpExt) {
					var eh = Number(officeDocxAttr(grpExt, 'cy'));
					if (isFinite(eh) && eh > 0) { childUnitH = eh; }
				}
				await walkShapes(node, groupKids, childUnitW, childUnitH);
				if (groupKids.length) {
					pushShape({ type: 'group', children: groupKids,
						pos: officePptxShapePos(node, emuW, emuH) || undefined }, targetList);
				}
			}
			else {
				ctx.incDrop('otherShapes');
			}
		}
	};
	await walkShapes(spTree, shapes);

	// Speaker notes ride on a notesSlide rel from this slide.
	var notes = '';
	var notesRelId = '';
	Object.keys(rels).forEach(function(id) {
		if (String(rels[id].type || '').indexOf('/notesSlide') >= 0) { notesRelId = id; }
	});
	if (notesRelId) {
		var notesPath = officeDocxResolveTarget(slidesBaseDir, rels[notesRelId].target || '');
		var notesRoot = officeDocxTryParseXml(await officeDocxReadTextPart(ctx, notesPath, officeDocxMaxOtherXml));
		if (notesRoot) {
			var best = '';
			var bodyText = '';
			officeDocxFindAll(notesRoot, 'sp').forEach(function(sp) {
				var txBody = officeDocxChildByLocal(sp, 'txBody');
				if (!txBody) { return; }
				var t = officePptxTextOfTxBody(txBody).replace(/^\s+|\s+$/g, '');
				var phType = officePptxPlaceholderType(sp);
				if (phType === 'body' || phType === 'other') { bodyText = t; }
				else if (t.length > best.length) { best = t; }
			});
			notes = bodyText || best;
			if (notes) { ctx.incConv('notes'); }
			if (notes.length > 10000) { notes = notes.slice(0, 10000); }
		}
	}

	var hasTitle = shapes.some(function(s) { return s.type === 'title'; });
	var hasText = shapes.some(function(s) { return s.type === 'text'; });
	var layout = !shapes.length ? 'blank' : (hasTitle && !hasText ? 'title' : 'title-body');
	return {
		id: 's' + ctx.slideCounter,
		layout: layout,
		background: officePptxSlideBackground(cSld),
		notes: notes,
		shapes: shapes
	};
}

async function officePptxParseInner(zip, opts) {
	if (opts && opts.macro === true) {
		return { error: 'macro-enabled presentations cannot be imported', refused: true };
	}
	if (!zip || (typeof zip.file !== 'function' && !zip.files)) {
		return { error: 'not a zip package', refused: true };
	}
	if (typeof officeDocxXmlParse !== 'function') {
		return { error: 'the presentation parser is unavailable', refused: true };
	}
	var caps = officeDocxZipCaps(zip);
	if (caps.error) { return { error: caps.error, refused: true }; }
	var largeMedia = caps.largeMedia || {};
	var largeMediaLower = {};
	Object.keys(largeMedia).forEach(function(path) {
		largeMediaLower[path.toLowerCase()] = true;
	});
	var ctx = {
		zip: zip,
		extMime: {},
		converted: {},
		dropped: {},
		cumImageBytes: 0,
		imageCache: {},
		largeMedia: largeMedia,
		largeMediaLower: largeMediaLower,
		readCounted: {},
		fallbackTotal: 0,
		slideCounter: 0
	};
	ctx.incConv = function(key) { officeDocxImpInc(ctx.converted, key); };
	ctx.incDrop = function(key) { officeDocxImpInc(ctx.dropped, key); };

	var contentTypesText = await officeDocxReadTextPart(ctx, '[Content_Types].xml', officeDocxMaxOtherXml);
	if (contentTypesText && /macroEnabled/.test(contentTypesText)) {
		return { error: 'macro-enabled presentations cannot be imported', refused: true };
	}
	var contentTypes = officeDocxParseContentTypes(officeDocxTryParseXml(contentTypesText));
	for (var oi = 0; oi < contentTypes.overrides.length; oi++) {
		if (String(contentTypes.overrides[oi].contentType || '').indexOf('macroEnabled') >= 0) {
			return { error: 'macro-enabled presentations cannot be imported', refused: true };
		}
	}
	ctx.extMime = contentTypes.extMime;

	if (!officeDocxZipFile(zip, 'ppt/presentation.xml')) {
		return { error: 'missing ppt/presentation.xml', refused: true };
	}
	var presText = await officeDocxReadTextPart(ctx, 'ppt/presentation.xml', officeDocxMaxOtherXml);
	var presRoot = null;
	try { presRoot = officeDocxXmlParse(presText); }
	catch (parseErr) {
		return { error: 'malformed presentation.xml: ' + (parseErr && parseErr.message), refused: true };
	}
	var presRelsRoot = officeDocxTryParseXml(await officeDocxReadTextPart(ctx, 'ppt/_rels/presentation.xml.rels', officeDocxMaxOtherXml));
	var presRels = officeDocxParseRels(presRelsRoot);

	var size = { w: 1280, h: 720 };
	var sldSz = officeDocxFindFirst(presRoot, 'sldSz');
	if (sldSz) {
		var cx = Number(officeDocxAttr(sldSz, 'cx'));
		var cy = Number(officeDocxAttr(sldSz, 'cy'));
		if (isFinite(cx) && cx > 0) { ctx.slideEmuW = cx; }
		if (isFinite(cy) && cy > 0) { ctx.slideEmuH = cy; }
		if (isFinite(cx) && cx > 0) { size.w = Math.max(320, Math.min(3840, Math.round(cx / officePptxEmuPerPx))); }
		if (isFinite(cy) && cy > 0) { size.h = Math.max(180, Math.min(2160, Math.round(cy / officePptxEmuPerPx))); }
	}

	var slideIds = [];
	var idLst = officeDocxFindFirst(presRoot, 'sldIdLst');
	if (idLst) {
		officeDocxChildrenByLocal(idLst, 'sldId').forEach(function(node) {
			var rid = officeDocxAttr(node, 'r:id') || officeDocxAttr(node, 'id') || '';
			if (rid) { slideIds.push(String(rid)); }
		});
	}
	if (!slideIds.length) {
		return { error: 'the presentation has no slides', refused: true };
	}
	if (slideIds.length > officePptxMaxSlides) {
		return { error: 'the presentation has too many slides', refused: true };
	}

	var slides = [];
	for (var si = 0; si < slideIds.length; si++) {
		var rel = presRels[slideIds[si]];
		if (!rel) { ctx.incDrop('slides'); continue; }
		var slidePath = officeDocxResolveTarget('ppt/', rel.target || '');
		ctx.slideCounter = si + 1;
		var slide = await officePptxParseSlide(ctx, slidePath, 'ppt/slides/');
		if (slide) { slides.push(slide); }
		else { ctx.incDrop('slides'); }
	}
	if (!slides.length) {
		return { error: 'no slides could be read from the presentation', refused: true };
	}
	ctx.converted.slides = slides.length;
	// Renumber ids densely in final order (dropped slides leave no gaps).
	var usedShapeIds = {};
	slides.forEach(function(slide, index) {
		slide.id = 's' + (index + 1);
		var renumber = function(list) {
			(list || []).forEach(function(shape) {
				var n = 1;
				while (usedShapeIds['x' + n]) { n++; }
				shape.id = 'x' + n;
				usedShapeIds[shape.id] = true;
				if (shape.type === 'group') { renumber(shape.children); }
			});
		};
		renumber(slide.shapes);
	});

	var model = {
		schema: 1,
		size: size,
		theme: { background: '#ffffff', ink: '#111827', accent: '#3b7ddd' },
		slides: slides,
		importReport: {
			converted: officeDocxImpPrune(ctx.converted),
			dropped: officeDocxImpPrune(ctx.dropped)
		}
	};
	return { model: model };
}

async function officePptxParse(zip, opts) {
	try {
		return await officePptxParseInner(zip, opts || {});
	}
	catch (e) {
		if (e && e.refused) { return { error: e.message || 'the presentation was refused', refused: true }; }
		return {
			error: 'the presentation could not be read: ' + ((e && e.message) || e),
			refused: true
		};
	}
}

// ------------------------------------------------------------------ export

// Content shapes (image/table/chart) share the slide's content band in
// order, so two of them never sit on the same spot. Fractions of slide
// height: the band runs 28%..92%, split evenly between content shapes.
function officePptxContentBands(shapes) {
	var bands = {};
	var content = (Array.isArray(shapes) ? shapes : []).filter(function(s) {
		return s && !s.pos && (s.type === 'image' || s.type === 'table' || s.type === 'chart');
	});
	var n = Math.max(1, content.length);
	content.forEach(function(shape, i) {
		bands[String(shape.id)] = { y: 0.28 + (0.64 / n) * i, h: 0.64 / n };
	});
	return bands;
}

function officePptxEmu(px) {
	return Math.round(Math.max(0, Number(px) || 0) * officePptxEmuPerPx);
}

function officePptxGroupProps() {
	return '<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>' +
		'<p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/>' +
		'<a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>';
}

function officePptxThemePart() {
	var colours = [
		['dk1', '000000'], ['lt1', 'FFFFFF'], ['dk2', '44546A'], ['lt2', 'E7E6E6'],
		['accent1', '3B7DDD'], ['accent2', 'ED7D31'], ['accent3', 'A5A5A5'],
		['accent4', 'FFC000'], ['accent5', '5B9BD5'], ['accent6', '70AD47'],
		['hlink', '0563C1'], ['folHlink', '954F72']
	];
	var scheme = colours.map(function(pair) {
		return '<a:' + pair[0] + '><a:srgbClr val="' + pair[1] + '"/></a:' + pair[0] + '>';
	}).join('');
	var fillOne = '<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>';
	var lnOne = '<a:ln><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>';
	var effectOne = '<a:effectStyle><a:effectLst/></a:effectStyle>';
	var fmt = '<a:fmtScheme name="Office">' +
		'<a:fillStyleLst>' + fillOne + fillOne + fillOne + '</a:fillStyleLst>' +
		'<a:lnStyleLst>' + lnOne + lnOne + lnOne + '</a:lnStyleLst>' +
		'<a:effectStyleLst>' + effectOne + effectOne + effectOne + '</a:effectStyleLst>' +
		'<a:bgFillStyleLst>' + fillOne + fillOne + fillOne + '</a:bgFillStyleLst>' +
		'</a:fmtScheme>';
	return officePptxXmlDecl +
		'<a:theme xmlns:a="' + officePptxANs + '" name="Office">' +
		'<a:themeElements>' +
		'<a:clrScheme name="Office">' + scheme + '</a:clrScheme>' +
		'<a:fontScheme name="Office">' +
		'<a:majorFont><a:latin typeface="Calibri"/></a:majorFont>' +
		'<a:minorFont><a:latin typeface="Calibri"/></a:minorFont>' +
		'</a:fontScheme>' + fmt +
		'</a:themeElements></a:theme>';
}

function officePptxTxStyleLevels(sz) {
	var out = '';
	for (var lvl = 1; lvl <= 3; lvl++) {
		out += '<a:lvl' + lvl + 'pPr><a:defRPr sz="' + sz + '"/></a:lvl' + lvl + 'pPr>';
	}
	return out;
}

function officePptxPlaceholderShape(numId, name, phType, idx, x, y, w, h) {
	return '<p:sp><p:nvSpPr><p:cNvPr id="' + numId + '" name="' + name + '"/>' +
		'<p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr>' +
		'<p:nvPr><p:ph type="' + phType + '" idx="' + idx + '"/></p:nvPr></p:nvSpPr>' +
		'<p:spPr><a:xfrm><a:off x="' + x + '" y="' + y + '"/><a:ext cx="' + w + '" cy="' + h + '"/></a:xfrm>' +
		'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>' +
		'<p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:endParaRPr lang="en-US"/></a:p></p:txBody></p:sp>';
}

function officePptxMasterPart(emuW, emuH) {
	var titlePlace = officePptxPlaceholderShape(2, 'Title Placeholder', 'title', 0,
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.06)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.05)),
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.88)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.2)));
	var bodyPlace = officePptxPlaceholderShape(3, 'Text Placeholder', 'body', 1,
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.06)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.3)),
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.88)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.62)));
	return officePptxXmlDecl +
		'<p:sldMaster xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '">' +
		'<p:cSld><p:spTree>' + officePptxGroupProps() + titlePlace + bodyPlace + '</p:spTree></p:cSld>' +
		'<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>' +
		'<p:sldLayoutIdLst><p:sldLayoutId id="2147483648" r:id="rId1"/></p:sldLayoutIdLst>' +
		'<p:txStyles>' +
		'<p:titleStyle>' + officePptxTxStyleLevels(4400) + '</p:titleStyle>' +
		'<p:bodyStyle>' + officePptxTxStyleLevels(2800) + '</p:bodyStyle>' +
		'<p:otherStyle>' + officePptxTxStyleLevels(1800) + '</p:otherStyle>' +
		'</p:txStyles></p:sldMaster>';
}

function officePptxLayoutPart(emuW, emuH) {
	var titlePlace = officePptxPlaceholderShape(2, 'Title 1', 'title', 0,
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.06)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.08)),
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.88)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.22)));
	var bodyPlace = officePptxPlaceholderShape(3, 'Content Placeholder 2', 'body', 1,
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.06)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.34)),
		officePptxEmu(Math.round(emuW / officePptxEmuPerPx * 0.88)), officePptxEmu(Math.round(emuH / officePptxEmuPerPx * 0.58)));
	return officePptxXmlDecl +
		'<p:sldLayout xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '" type="obj" preserve="1">' +
		'<p:cSld name="Title and Content"><p:spTree>' + officePptxGroupProps() + titlePlace + bodyPlace + '</p:spTree></p:cSld>' +
		'<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>';
}

function officePptxNotesMasterPart() {
	return officePptxXmlDecl +
		'<p:notesMaster xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '">' +
		'<p:cSld><p:spTree>' + officePptxGroupProps() + '</p:spTree></p:cSld>' +
		'<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>' +
		'</p:notesMaster>';
}

function officePptxTextShapeXml(shape, numId, name, x, y, w, h, fontSz, centred, phType) {
	var paras = String(shape.text || '').split('\n');
	var body = paras.map(function(line) {
		if (!line) { return '<a:p/>'; }
		return '<a:p><a:pPr><a:buNone/></a:pPr>' +
			'<a:r><a:rPr lang="en-US" sz="' + fontSz + '"/><a:t>' + officeDocxEscapeXmlText(line) + '</a:t></a:r></a:p>';
	}).join('');
	var nvPr = phType ? '<p:nvPr><p:ph type="' + phType + '" idx="' + (phType === 'title' ? 0 : 1) + '"/></p:nvPr>' : '<p:nvPr/>';
	return '<p:sp><p:nvSpPr><p:cNvPr id="' + numId + '" name="' + officeDocxEscapeXmlAttr(name) + '"/>' +
		'<p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr>' + nvPr + '</p:nvSpPr>' +
		'<p:spPr><a:xfrm><a:off x="' + x + '" y="' + y + '"/><a:ext cx="' + w + '" cy="' + h + '"/></a:xfrm>' +
		'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>' +
		'<p:txBody><a:bodyPr' + (centred ? ' anchor="ctr"' : '') + '/><a:lstStyle/>' + body + '</p:txBody></p:sp>';
}

function officePptxPicShapeXml(numId, name, alt, relId, x, y, w, h) {
	return '<p:pic><p:nvPicPr><p:cNvPr id="' + numId + '" name="' + officeDocxEscapeXmlAttr(name) +
		'" descr="' + officeDocxEscapeXmlAttr(alt || '') + '"/>' +
		'<p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr>' +
		'<p:blipFill><a:blip r:embed="' + relId + '"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>' +
		'<p:spPr><a:xfrm><a:off x="' + x + '" y="' + y + '"/><a:ext cx="' + w + '" cy="' + h + '"/></a:xfrm>' +
		'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>';
}

// --- a tiny stored-zip writer (for chart workbooks) ----------------------------

function officePptxUtf8Bytes(str) {
	var out = [];
	var text = String(str || '');
	for (var i = 0; i < text.length; i++) {
		var code = text.charCodeAt(i);
		if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
			var lo = text.charCodeAt(i + 1);
			if (lo >= 0xDC00 && lo <= 0xDFFF) {
				code = 0x10000 + ((code - 0xD800) << 10) + (lo - 0xDC00);
				i++;
			}
		}
		if (code < 0x80) { out.push(code); }
		else if (code < 0x800) {
			out.push(0xC0 | (code >> 6), 0x80 | (code & 0x3F));
		}
		else if (code < 0x10000) {
			out.push(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
		}
		else {
			out.push(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 0x3F), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
		}
	}
	return new Uint8Array(out);
}

var officePptxCrcTable = null;
function officePptxCrc32(bytes) {
	if (!officePptxCrcTable) {
		officePptxCrcTable = [];
		for (var n = 0; n < 256; n++) {
			var c = n;
			for (var k = 0; k < 8; k++) { c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1); }
			officePptxCrcTable[n] = c >>> 0;
		}
	}
	var crc = 0xFFFFFFFF;
	for (var i = 0; i < bytes.length; i++) {
		crc = (crc >>> 8) ^ officePptxCrcTable[(crc ^ bytes[i]) & 0xFF];
	}
	return (crc ^ 0xFFFFFFFF) >>> 0;
}

// entries: [{name, text}] -> stored (uncompressed) zip bytes. Enough for the
// small chart workbooks, and deterministic for tests.
function officePptxStoredZip(entries) {
	var out = [];
	var central = [];
	var push16 = function(v) { out.push(v & 0xFF, (v >> 8) & 0xFF); };
	var push32 = function(v) { out.push(v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF); };
	var cPush16 = [];
	var cPush32 = [];
	entries.forEach(function(entry) {
		var nameBytes = officePptxUtf8Bytes(entry.name);
		var data = officePptxUtf8Bytes(entry.text || '');
		var crc = officePptxCrc32(data);
		var offset = out.length;
		push32(0x04034b50); push16(20); push16(0x0800); push16(0); push16(0); push16(33);
		push32(crc); push32(data.length); push32(data.length); push16(nameBytes.length); push16(0);
		for (var i = 0; i < nameBytes.length; i++) { out.push(nameBytes[i]); }
		for (var j = 0; j < data.length; j++) { out.push(data[j]); }
		var c16 = function(v) { cPush16.push(v & 0xFF, (v >> 8) & 0xFF); };
		var c32 = function(v) { cPush16.push(v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF); };
		c32(0x02014b50); c16(20); c16(20); c16(0x0800); c16(0); c16(0); c16(33);
		c32(crc); c32(data.length); c32(data.length); c16(nameBytes.length);
		c16(0); c16(0); c16(0); c16(0); c32(0); c32(offset);
		for (var m = 0; m < nameBytes.length; m++) { cPush16.push(nameBytes[m]); }
	});
	var centralStart = out.length;
	cPush16.forEach(function(b) { out.push(b); });
	push32(0x06054b50); push16(0); push16(0); push16(entries.length); push16(entries.length);
	push32(cPush16.length);
	push32(centralStart); push16(0);
	return new Uint8Array(out);
}

function officePptxColLetter(oneBased) {
	var n = Math.max(1, Math.round(Number(oneBased) || 1));
	var out = '';
	while (n > 0) {
		var rem = (n - 1) % 26;
		out = String.fromCharCode(65 + rem) + out;
		n = Math.floor((n - 1) / 26);
	}
	return out;
}

function officePptxChartData(shape) {
	var cats = (Array.isArray(shape.categories) ? shape.categories : []).slice(0, 50).map(function(c) { return String(c === null || c === undefined ? '' : c).slice(0, 100); });
	var series = [];
	(Array.isArray(shape.series) ? shape.series : []).slice(0, 10).forEach(function(ser) {
		if (!ser || typeof ser !== 'object') { return; }
		var values = [];
		(Array.isArray(ser.values) ? ser.values : []).slice(0, 50).forEach(function(v) {
			var n = Number(v);
			values.push(isFinite(n) ? n : 0);
		});
		var xvalues = null;
		if (Array.isArray(ser.xvalues)) {
			xvalues = ser.xvalues.slice(0, 50).map(function(v) {
				var n = Number(v);
				return isFinite(n) ? n : 0;
			});
		}
		if (values.length) {
			var cleaned = { name: String(ser.name || '').slice(0, 100), values: values };
			if (xvalues && xvalues.length) { cleaned.xvalues = xvalues; }
			series.push(cleaned);
		}
	});
	while (cats.length && cats.length < 50 && series.length && cats.length < Math.max.apply(null, series.map(function(s) { return s.values.length; }))) {
		cats.push(String(cats.length + 1));
	}
	if (!cats.length && series.length) {
		for (var i = 1; i <= series[0].values.length; i++) { cats.push(String(i)); }
	}
	return { categories: cats, series: series };
}

function officePptxWorkbookBytes(shape) {
	var data = officePptxChartData(shape);
	var strings = [];
	var stringIndex = {};
	var stringRefs = 0;
	var intern = function(text) {
		stringRefs++;
		var key = String(text);
		if (!(key in stringIndex)) {
			stringIndex[key] = strings.length;
			strings.push(key);
		}
		return stringIndex[key];
	};
	var cell = function(ref, value, isString) {
		if (isString) {
			return '<c r="' + ref + '" t="s"><v>' + intern(value) + '</v></c>';
		}
		return '<c r="' + ref + '"><v>' + value + '</v></c>';
	};
	var isScatter = (shape.chart === 'scatter');
	var colOf = function(si, isX) {
		return isScatter ? (2 + si * 2 + (isX ? 0 : 1)) : (si + 2);
	};
	var rows = [];
	var head = '';
	data.series.forEach(function(ser, si) {
		head += cell(officePptxColLetter(colOf(si, false)) + '1', ser.name, true);
	});
	rows.push('<row r="1">' + head + '</row>');
	data.categories.forEach(function(cat, ci) {
		var rowXml = cell('A' + (ci + 2), cat, true);
		data.series.forEach(function(ser, si) {
			if (isScatter) {
				var xv = (ser.xvalues && ci < ser.xvalues.length) ? ser.xvalues[ci] : ci + 1;
				rowXml += cell(officePptxColLetter(colOf(si, true)) + (ci + 2), xv, false);
			}
			if (ci < ser.values.length) {
				rowXml += cell(officePptxColLetter(colOf(si, false)) + (ci + 2), ser.values[ci], false);
			}
		});
		rows.push('<row r="' + (ci + 2) + '">' + rowXml + '</row>');
	});
	var lastCol = officePptxColLetter(isScatter ? (1 + data.series.length * 2) : (data.series.length + 1));
	var lastRow = data.categories.length + 1;
	var sheet = officePptxXmlDecl +
		'<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">' +
		'<dimension ref="A1:' + lastCol + lastRow + '"/>' +
		'<sheetViews><sheetView workbookViewId="0"/></sheetViews>' +
		'<sheetFormatPr defaultRowHeight="15"/>' +
		'<sheetData>' + rows.join('') + '</sheetData></worksheet>';
	var sstBody = strings.map(function(s) {
		var preserve = (/^\s|\s$/.test(s)) ? ' xml:space="preserve"' : '';
		return '<si><t' + preserve + '>' + officeDocxEscapeXmlText(s) + '</t></si>';
	}).join('');
	var sharedStrings = officePptxXmlDecl +
		'<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="' + stringRefs + '" uniqueCount="' + strings.length + '">' + sstBody + '</sst>';
	var workbook = officePptxXmlDecl +
		'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ' +
		'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">' +
		'<sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>';
	var workbookRels = officePptxXmlDecl +
		'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
		'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>' +
		'<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/></Relationships>';
	var contentTypes = officePptxXmlDecl +
		'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
		'<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
		'<Default Extension="xml" ContentType="application/xml"/>' +
		'<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>' +
		'<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>' +
		'<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/></Types>';
	var rootRels = officePptxXmlDecl +
		'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
		'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>';
	return officePptxStoredZip([
		{ name: '[Content_Types].xml', text: contentTypes },
		{ name: '_rels/.rels', text: rootRels },
		{ name: 'xl/workbook.xml', text: workbook },
		{ name: 'xl/_rels/workbook.xml.rels', text: workbookRels },
		{ name: 'xl/worksheets/sheet1.xml', text: sheet },
		{ name: 'xl/sharedStrings.xml', text: sharedStrings }
	]);
}

var officePptxChartColours = ['3B7DDD', 'ED7D31', 'A5A5A5', 'FFC000', '5B9BD5', '70AD47'];

function officePptxChartNumXml(v) {
	return String(Math.round(Number(v) * 1000000) / 1000000);
}

function officePptxChartPart(shape) {
	var C = 'http://schemas.openxmlformats.org/drawingml/2006/chart';
	var data = officePptxChartData(shape);
	var kind = (shape.chart === 'line' || shape.chart === 'pie' || shape.chart === 'scatter') ? shape.chart : 'bar';
	var catRef = 'Sheet1!$A$2:$A$' + (data.categories.length + 1);
	var catCache = '<c:strCache><c:ptCount val="' + data.categories.length + '"/>' +
		data.categories.map(function(cat, i) { return '<c:pt idx="' + i + '"><c:v>' + officeDocxEscapeXmlText(cat) + '</c:v></c:pt>'; }).join('') + '</c:strCache>';
	var serList = (kind === 'pie') ? data.series.slice(0, 1) : data.series;
	var sers = serList.map(function(ser, si) {
		var col = officePptxColLetter(kind === 'scatter' ? (si * 2 + 3) : (si + 2));
		var colour = officePptxChartColours[si % officePptxChartColours.length];
		var tx = '<c:tx><c:strRef><c:f>Sheet1!$' + col + '$1</c:f>' +
			'<c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>' + officeDocxEscapeXmlText(ser.name) + '</c:v></c:pt></c:strCache></c:strRef></c:tx>';
		var cat = '<c:cat><c:strRef><c:f>' + catRef + '</c:f>' + catCache + '</c:strRef></c:cat>';
		var valPts = ser.values.map(function(v, vi) {
			return '<c:pt idx="' + vi + '"><c:v>' + officePptxChartNumXml(v) + '</c:v></c:pt>';
		}).join('');
		var val = '<c:val><c:numRef><c:f>Sheet1!$' + col + '$2:$' + col + '$' + (ser.values.length + 1) + '</c:f>' +
			'<c:numCache><c:formatCode>General</c:formatCode><c:ptCount val="' + ser.values.length + '"/>' + valPts + '</c:numCache></c:numRef></c:val>';
		var styled;
		if (kind === 'scatter') {
			var xCol = officePptxColLetter(si * 2 + 2);
			var xvalues = (Array.isArray(ser.xvalues) && ser.xvalues.length) ? ser.xvalues : ser.values.map(function(_, idx) { return idx + 1; });
			var xPts = xvalues.map(function(v, vi) {
				return '<c:pt idx="' + vi + '"><c:v>' + officePptxChartNumXml(v) + '</c:v></c:pt>';
			}).join('');
			var xVal = '<c:xVal><c:numRef><c:f>Sheet1!$' + xCol + '$2:$' + xCol + '$' + (xvalues.length + 1) + '</c:f>' +
				'<c:numCache><c:formatCode>General</c:formatCode><c:ptCount val="' + xvalues.length + '"/>' + xPts + '</c:numCache></c:numRef></c:xVal>';
			styled = '<c:spPr><a:ln><a:solidFill><a:srgbClr val="' + colour + '"/></a:solidFill></a:ln></c:spPr>' +
				'<c:marker><c:symbol val="circle"/><c:spPr><a:solidFill><a:srgbClr val="' + colour + '"/></a:solidFill>' +
				'<a:ln><a:solidFill><a:srgbClr val="' + colour + '"/></a:solidFill></a:ln></c:spPr></c:marker>';
			return '<c:ser><c:idx val="' + si + '"/><c:order val="' + si + '"/>' + tx + styled + xVal + val + '</c:ser>';
		}
		if (kind === 'pie') {
			var dPts = ser.values.map(function(v, vi) {
				var pointColour = officePptxChartColours[vi % officePptxChartColours.length];
				return '<c:dPt><c:idx val="' + vi + '"/><c:invertIfNegative val="0"/>' +
					'<c:spPr><a:solidFill><a:srgbClr val="' + pointColour + '"/></a:solidFill></c:spPr></c:dPt>';
			}).join('');
			return '<c:ser><c:idx val="' + si + '"/><c:order val="' + si + '"/>' + tx + dPts + cat + val + '</c:ser>';
		}
		if (kind === 'line') {
			styled = '<c:marker><c:symbol val="circle"/></c:marker>' +
				'<c:spPr><a:ln w="28000"><a:solidFill><a:srgbClr val="' + colour + '"/></a:solidFill></a:ln></c:spPr>';
		}
		else {
			styled = '<c:spPr><a:solidFill><a:srgbClr val="' + colour + '"/></a:solidFill>' +
				'<a:ln><a:solidFill><a:srgbClr val="' + colour + '"/></a:solidFill></a:ln></c:spPr>';
		}
		return '<c:ser><c:idx val="' + si + '"/><c:order val="' + si + '"/>' + tx + styled + cat + val +
			(kind === 'line' ? '<c:smooth val="0"/>' : '') + '</c:ser>';
	}).join('');
	var chartKind;
	if (kind === 'pie') {
		chartKind = '<c:pieChart><c:varyColors val="1"/>' + sers + '<c:firstSliceAng val="0"/></c:pieChart>';
	}
	else if (kind === 'scatter') {
		chartKind = '<c:scatterChart><c:scatterStyle val="markerOnly"/><c:varyColors val="0"/>' + sers +
			'<c:axId val="100000001"/><c:axId val="100000002"/></c:scatterChart>';
	}
	else if (kind === 'line') {
		chartKind = '<c:lineChart><c:grouping val="standard"/><c:varyColors val="0"/>' + sers +
			'<c:marker val="1"/><c:axId val="100000001"/><c:axId val="100000002"/></c:lineChart>';
	}
	else {
		chartKind = '<c:barChart><c:barDir val="col"/><c:grouping val="clustered"/><c:varyColors val="0"/>' + sers +
			'<c:gapWidth val="150"/><c:overlap val="-27"/><c:axId val="100000001"/><c:axId val="100000002"/></c:barChart>';
	}
	var axes;
	if (kind === 'pie') {
		axes = '';
	}
	else if (kind === 'scatter') {
		axes =
			'<c:valAx><c:axId val="100000001"/><c:scaling><c:orientation val="minMax"/></c:scaling>' +
			'<c:delete val="0"/><c:axPos val="b"/><c:tickLblPos val="nextTo"/>' +
			'<c:crossAx val="100000002"/><c:crosses val="autoZero"/><c:crossBetween val="between"/></c:valAx>' +
			'<c:valAx><c:axId val="100000002"/><c:scaling><c:orientation val="minMax"/></c:scaling>' +
			'<c:delete val="0"/><c:axPos val="l"/><c:majorGridlines/><c:tickLblPos val="nextTo"/>' +
			'<c:crossAx val="100000001"/><c:crosses val="autoZero"/><c:crossBetween val="between"/></c:valAx>';
	}
	else {
		axes =
			'<c:catAx><c:axId val="100000001"/><c:scaling><c:orientation val="minMax"/></c:scaling>' +
			'<c:delete val="0"/><c:axPos val="b"/><c:tickLblPos val="nextTo"/>' +
			'<c:crossAx val="100000002"/><c:crosses val="autoZero"/><c:auto val="1"/><c:lblAlgn val="ctr"/><c:lblOffset val="100"/></c:catAx>' +
			'<c:valAx><c:axId val="100000002"/><c:scaling><c:orientation val="minMax"/></c:scaling>' +
			'<c:delete val="0"/><c:axPos val="l"/><c:majorGridlines/><c:tickLblPos val="nextTo"/>' +
			'<c:crossAx val="100000001"/><c:crosses val="autoZero"/><c:crossBetween val="between"/></c:valAx>';
	}
	var titleText = String(shape.title || '');
	var titleXml = titleText ?
		'<c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:pPr><a:defRPr/></a:pPr>' +
		'<a:r><a:rPr lang="en-US"/><a:t>' + officeDocxEscapeXmlText(titleText) + '</a:t></a:r></a:p></c:rich></c:tx><c:overlay val="0"/></c:title>' : '';
	var legend = (data.series.length > 1 || (kind === 'pie' && data.categories.length > 1)) ?
		'<c:legend><c:legendPos val="b"/><c:layout/><c:overlay val="0"/></c:legend>' : '';
	return officePptxXmlDecl +
		'<c:chartSpace xmlns:c="' + C + '" xmlns:a="' + officePptxANs + '" xmlns:r="' + officePptxRNs + '">' +
		'<c:date1904 val="0"/><c:lang val="en-US"/><c:roundedCorners val="0"/>' +
		'<c:chart>' + titleXml +
		'<c:autoTitleDeleted val="' + (titleText ? 0 : 1) + '"/>' +
		'<c:plotArea><c:layout/>' + chartKind + axes + '</c:plotArea>' + legend +
		'<c:plotVisOnly val="1"/><c:dispBlanksAs val="gap"/></c:chart></c:chartSpace>';
}

function officePptxTableXml(shape, numId, name, x, y, w, h) {
	var rowsIn = Array.isArray(shape.rows) ? shape.rows.slice(0, 100) : [];
	var cols = 0;
	rowsIn.forEach(function(r) { if (Array.isArray(r)) { cols = Math.max(cols, Math.min(20, r.length)); } });
	if (!cols) { cols = 1; }
	var colW = Math.floor(w / cols);
	var rowH = Math.floor(h / Math.max(1, rowsIn.length));
	var grid = '';
	for (var gi = 0; gi < cols; gi++) { grid += '<a:gridCol w="' + colW + '"/>'; }
	var trs = rowsIn.map(function(rowIn, ri) {
		var cells = Array.isArray(rowIn) ? rowIn.slice(0, 20) : [];
		while (cells.length < cols) { cells.push({ text: '' }); }
		var tcs = cells.map(function(cell) {
			var text = (cell && typeof cell.text === 'string') ? cell.text : '';
			var paras = text.split('\n').map(function(line) {
				if (!line) { return '<a:p/>'; }
				return '<a:p><a:pPr><a:buNone/></a:pPr><a:r><a:rPr lang="en-US" sz="1400"' +
					(ri === 0 ? ' b="1"' : '') + '/><a:t>' + officeDocxEscapeXmlText(line) + '</a:t></a:r></a:p>';
			}).join('');
			var fill = ri === 0 ? '<a:solidFill><a:srgbClr val="D9E2F3"/></a:solidFill>' : '';
			return '<a:tc><a:txBody><a:bodyPr/><a:lstStyle/>' + paras + '</a:txBody><a:tcPr>' + fill + '</a:tcPr></a:tc>';
		}).join('');
		return '<a:tr h="' + rowH + '">' + tcs + '</a:tr>';
	}).join('');
	return '<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="' + numId + '" name="' + officeDocxEscapeXmlAttr(name) + '"/>' +
		'<p:cNvGraphicFramePr><a:graphicFrameLocks noGrp="1"/></p:cNvGraphicFramePr></p:nvGraphicFramePr>' +
		'<p:xfrm><a:off x="' + x + '" y="' + y + '"/><a:ext cx="' + w + '" cy="' + h + '"/></p:xfrm>' +
		'<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table">' +
		'<a:tbl><a:tblPr firstRow="1" bandRow="1"><a:tableStyleId>{5C22544A-7EE6-4342-B048-85BDC9FD1C3A}</a:tableStyleId></a:tblPr>' +
		'<a:tblGrid>' + grid + '</a:tblGrid>' + trs + '</a:tbl></a:graphicData></a:graphic></p:graphicFrame>';
}

function officePptxChartFrameXml(numId, name, relId, x, y, w, h) {
	return '<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="' + numId + '" name="' + officeDocxEscapeXmlAttr(name) + '"/>' +
		'<p:cNvGraphicFramePr><a:graphicFrameLocks noGrp="1"/></p:cNvGraphicFramePr></p:nvGraphicFramePr>' +
		'<p:xfrm><a:off x="' + x + '" y="' + y + '"/><a:ext cx="' + w + '" cy="' + h + '"/></p:xfrm>' +
		'<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">' +
		'<c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:r="' + officePptxRNs + '" r:id="' + relId + '"/>' +
		'</a:graphicData></a:graphic></p:graphicFrame>';
}

function officePptxRelsXml(rels) {
	var body = rels.map(function(rel) {
		return '<Relationship Id="' + rel.id + '" Type="' + rel.type + '" Target="' + officeDocxEscapeXmlAttr(rel.target) + '"/>';
	}).join('');
	return officePptxXmlDecl +
		'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' + body + '</Relationships>';
}

// A shape's explicit position as clamped slide fractions (the same clamps
// the editor uses), or null when the shape rides its default band.
function officePptxPosFrac(shape) {
	var pos = (shape && shape.pos && typeof shape.pos === 'object') ? shape.pos : null;
	if (!pos) { return null; }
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
	return out;
}

function officePptxBuildPartsFull(modelIn, titleIn) {
	var model = (modelIn && typeof modelIn === 'object') ? modelIn : {};
	var slides = Array.isArray(model.slides) ? model.slides.slice(0, officePptxMaxSlides) : [];
	var sizeIn = (model.size && typeof model.size === 'object') ? model.size : {};
	var slideW = Math.max(320, Math.min(3840, Math.round(Number(sizeIn.w) || 1280)));
	var slideH = Math.max(180, Math.min(2160, Math.round(Number(sizeIn.h) || 720)));
	var emuW = officePptxEmu(slideW);
	var emuH = officePptxEmu(slideH);
	var themeBg = (model.theme && typeof model.theme.background === 'string' && /^#[0-9a-fA-F]{6}$/.test(model.theme.background))
		? model.theme.background.slice(1) : 'FFFFFF';
	var report = { imagesEmbedded: 0, imagesDropped: 0, notesWritten: 0, slidesWritten: 0, tablesWritten: 0, chartsWritten: 0, chartsDropped: 0 };
	var chartCounter = 0;
	var parts = {};
	var mediaBySrc = {};
	var mediaList = [];
	var extsUsed = {};

	var resolveImage = function(shape) {
		var src = (typeof shape.src === 'string') ? shape.src : '';
		if (!src) { report.imagesDropped++; return null; }
		if (mediaBySrc[src]) { return mediaBySrc[src]; }
		var decoded = officeDocxDecodeDataUrl(src);
		if (!decoded || !decoded.bytes || !decoded.bytes.length) { report.imagesDropped++; return null; }
		var mime = decoded.mime;
		var ext = mime === 'image/png' ? 'png' : mime === 'image/jpeg' ? 'jpg' :
			mime === 'image/gif' ? 'gif' : mime === 'image/webp' ? 'webp' : '';
		if (!ext) { report.imagesDropped++; return null; }
		var entry = { path: 'ppt/media/image' + (mediaList.length + 1) + '.' + ext, bytes: decoded.bytes, ext: ext,
			dims: officeDocxImageDims(decoded.bytes) };
		mediaBySrc[src] = entry;
		mediaList.push(entry);
		extsUsed[ext] = true;
		report.imagesEmbedded++;
		return entry;
	};

	var slideIdList = [];
	var presRels = [
		{ id: 'rId1', type: officePptxRNs + '/slideMaster', target: 'slideMasters/slideMaster1.xml' },
		{ id: 'rId2', type: officePptxRNs + '/theme', target: 'theme/theme1.xml' }
	];
	var nextPresRel = 3;
	var contentOverrides = [
		'<Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>',
		'<Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/>',
		'<Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>',
		'<Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>'
	];
	var notesMasterRelId = '';

	slides.forEach(function(slideIn, slideIndex) {
		var slide = (slideIn && typeof slideIn === 'object') ? slideIn : {};
		var slideNum = slideIndex + 1;
		var shapes = Array.isArray(slide.shapes) ? slide.shapes.slice(0, officePptxMaxShapesPerSlide) : [];
		var rels = [ { id: 'rId1', type: officePptxRNs + '/slideLayout', target: '../slideLayouts/slideLayout1.xml' } ];
		var nextRel = 2;
		var shapeXml = [];
		var numId = 2;
		var layout = String(slide.layout || 'title-body');
		var bands = officePptxContentBands(shapes);
		var shapeXmlFor = function(shape, boxFrac, out, unitW, unitH) {
			var unitWPx = unitW || slideW;
			var unitHPx = unitH || slideH;
			if (!shape || typeof shape !== 'object') { return; }
			if (shape.type === 'title' || shape.type === 'text') {
				var isTitle = shape.type === 'title';
				var centred = isTitle && layout === 'title';
				var x = officePptxEmu(Math.round(unitWPx * 0.06));
				var w = officePptxEmu(Math.round(unitWPx * 0.88));
				var y = officePptxEmu(Math.round(unitHPx * (isTitle ? (centred ? 0.38 : 0.08) : 0.34)));
				var h = officePptxEmu(Math.round(unitHPx * (isTitle ? 0.22 : 0.58)));
				var textPos = officePptxPosFrac(shape);
				if (textPos) {
					x = officePptxEmu(Math.round(unitWPx * textPos.x));
					y = officePptxEmu(Math.round(unitHPx * textPos.y));
					w = officePptxEmu(Math.round(unitWPx * textPos.w));
					h = officePptxEmu(Math.round(unitHPx * textPos.h));
				}
				if (boxFrac) {
					x = officePptxEmu(Math.round(unitWPx * boxFrac.x));
					y = officePptxEmu(Math.round(unitHPx * boxFrac.y));
					w = officePptxEmu(Math.round(unitWPx * boxFrac.w));
					h = officePptxEmu(Math.round(unitHPx * boxFrac.h));
				}
				out.push(officePptxTextShapeXml(shape, numId++, isTitle ? 'Title ' + numId : 'Text ' + numId,
					x, y, w, h, isTitle ? 4000 : 2000, centred, isTitle ? 'title' : 'body'));
			}
			else if (shape.type === 'image') {
				var entry = (typeof shape.src === 'string' && shape.src) ? resolveImage(shape) : null;
				// resolveImage already counted a present-but-unusable src;
				// a marker/asset shape with no src is counted here.
				if (!entry) {
					if (!(typeof shape.src === 'string' && shape.src)) { report.imagesDropped++; }
					return;
				}
				var relId = 'rId' + (nextRel++);
				rels.push({ id: relId, type: officePptxRNs + '/image', target: '../media/' + officeDocxBaseName(entry.path) });
				// Fit inside the picture's content band preserving aspect
				// (centred), so a portrait photo or a tiny marker drawing is
				// never stretched and never sits on a table or chart.
				var band = bands[String(shape.id)] || { y: 0.28, h: 0.62 };
				var imagePos = officePptxPosFrac(shape);
				var boxXPx = unitWPx * 0.06;
				var boxYPx = unitHPx * band.y;
				var boxWPx = unitWPx * 0.88;
				var boxHPx = unitHPx * band.h;
				if (imagePos) {
					boxXPx = unitWPx * imagePos.x;
					boxYPx = unitHPx * imagePos.y;
					boxWPx = unitWPx * imagePos.w;
					boxHPx = unitHPx * imagePos.h;
				}
				if (boxFrac) {
					boxXPx = unitWPx * boxFrac.x;
					boxYPx = unitHPx * boxFrac.y;
					boxWPx = unitWPx * boxFrac.w;
					boxHPx = unitHPx * boxFrac.h;
				}
				var iwPx = boxWPx;
				var ihPx = boxHPx;
				if (entry.dims && entry.dims.w > 0 && entry.dims.h > 0) {
					var fitScale = Math.min(boxWPx / entry.dims.w, boxHPx / entry.dims.h);
					iwPx = entry.dims.w * fitScale;
					ihPx = entry.dims.h * fitScale;
				}
				var ix = officePptxEmu(Math.round(boxXPx + (boxWPx - iwPx) / 2));
				var iy = officePptxEmu(Math.round(boxYPx + (boxHPx - ihPx) / 2));
				var iw = officePptxEmu(Math.round(iwPx));
				var ih = officePptxEmu(Math.round(ihPx));
				out.push(officePptxPicShapeXml(numId++, 'Picture ' + numId, shape.alt || '', relId, ix, iy, iw, ih));
			}
			else if (shape.type === 'table') {
				var tableRows = Array.isArray(shape.rows) ? shape.rows : [];
				if (!tableRows.length) { return; }
				var tableBand = bands[String(shape.id)] || { y: 0.3, h: 0.62 };
				var tablePos = officePptxPosFrac(shape);
				var wantHPx = Math.min(unitHPx * (tablePos ? tablePos.h : tableBand.h), tableRows.length * 36);
				var tableH = tablePos
					? officePptxEmu(Math.round(unitHPx * tablePos.h))
					: officePptxEmu(Math.max(Math.round(wantHPx), tableRows.length * 20));
				var tableX = tablePos ? tablePos.x : 0.06;
				var tableY = tablePos ? tablePos.y : tableBand.y;
				var tableW = tablePos ? tablePos.w : 0.88;
				if (boxFrac) {
					tableX = boxFrac.x;
					tableY = boxFrac.y;
					tableW = boxFrac.w;
					tableH = officePptxEmu(Math.round(unitHPx * boxFrac.h));
				}
				out.push(officePptxTableXml(shape, numId++,
					'Table ' + numId,
					officePptxEmu(Math.round(unitWPx * tableX)),
					officePptxEmu(Math.round(unitHPx * tableY)),
					officePptxEmu(Math.round(unitWPx * tableW)),
					tableH));
				report.tablesWritten++;
			}
			else if (shape.type === 'group') {
				var gPos = boxFrac || officePptxPosFrac(shape);
				var gBand = bands[String(shape.id)] || { y: 0.28, h: 0.62 };
				var gBox = gPos || { x: 0.06, y: gBand.y, w: 0.88, h: gBand.h };
				var gEmuX = officePptxEmu(Math.round(unitWPx * gBox.x));
				var gEmuY = officePptxEmu(Math.round(unitHPx * gBox.y));
				var gEmuW = officePptxEmu(Math.round(unitWPx * gBox.w));
				var gEmuH = officePptxEmu(Math.round(unitHPx * gBox.h));
				var groupChildren = Array.isArray(shape.children) ? shape.children : [];
				var childBands = officePptxContentBands(groupChildren);
				var childBoxOf = function(child) {
					var cp = officePptxPosFrac(child);
					if (cp) { return cp; }
					if (child.type === 'title') {
						return { x: 0.06, y: layout === 'title' ? 0.38 : 0.08, w: 0.88, h: 0.22 };
					}
					if (child.type === 'text') {
						return { x: 0.06, y: 0.34, w: 0.88, h: 0.58 };
					}
					var cb = childBands[String(child.id)];
					return cb ? { x: 0.06, y: cb.y, w: 0.88, h: cb.h } : { x: 0.06, y: 0.28, w: 0.88, h: 0.62 };
				};
				var childXml = [];
				groupChildren.forEach(function(child) {
					if (!child || typeof child !== 'object') { return; }
					shapeXmlFor(child, childBoxOf(child), childXml, gBox.w * unitWPx, gBox.h * unitHPx);
				});
				out.push('<p:grpSp><p:nvGrpSpPr><p:cNvPr id="' + (numId++) + '" name="Group ' + numId + '"/>' +
					'<p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>' +
					'<p:grpSpPr><a:xfrm><a:off x="' + gEmuX + '" y="' + gEmuY + '"/>' +
					'<a:ext cx="' + gEmuW + '" cy="' + gEmuH + '"/>' +
					'<a:chOff x="0" y="0"/><a:chExt cx="' + gEmuW + '" cy="' + gEmuH + '"/></a:xfrm></p:grpSpPr>' +
					childXml.join('') + '</p:grpSp>');
			}
			else if (shape.type === 'chart') {
				var chartShapeData = officePptxChartData(shape);
				if (!chartShapeData.series.length || !chartShapeData.categories.length) {
					report.chartsDropped++;
					return;
				}
				chartCounter++;
				var chartRelId = 'rId' + (nextRel++);
				rels.push({ id: chartRelId, type: officePptxRNs + '/chart', target: '../charts/chart' + chartCounter + '.xml' });
				parts['ppt/charts/chart' + chartCounter + '.xml'] = officePptxChartPart(shape);
				parts['ppt/charts/_rels/chart' + chartCounter + '.xml.rels'] = officePptxRelsXml([
					{ id: 'rId1', type: officePptxRNs + '/package', target: '../embeddings/Microsoft_Excel_Workbook' + chartCounter + '.xlsx' }
				]);
				parts['ppt/embeddings/Microsoft_Excel_Workbook' + chartCounter + '.xlsx'] = officePptxWorkbookBytes(shape);
				contentOverrides.push(
					'<Override PartName="/ppt/charts/chart' + chartCounter + '.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/>' +
					'<Override PartName="/ppt/embeddings/Microsoft_Excel_Workbook' + chartCounter + '.xlsx" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"/>');
				var chartBand = bands[String(shape.id)] || { y: 0.3, h: 0.62 };
				var chartPos = officePptxPosFrac(shape);
				var chartX = chartPos ? chartPos.x : 0.06;
				var chartY = chartPos ? chartPos.y : chartBand.y;
				var chartW = chartPos ? chartPos.w : 0.88;
				var chartH = chartPos ? chartPos.h : chartBand.h;
				if (boxFrac) {
					chartX = boxFrac.x;
					chartY = boxFrac.y;
					chartW = boxFrac.w;
					chartH = boxFrac.h;
				}
				out.push(officePptxChartFrameXml(numId++,
					'Chart ' + numId, chartRelId,
					officePptxEmu(Math.round(unitWPx * chartX)),
					officePptxEmu(Math.round(unitHPx * chartY)),
					officePptxEmu(Math.round(unitWPx * chartW)),
					officePptxEmu(Math.round(unitHPx * chartH))));
				report.chartsWritten++;
			}
			else {
				report.imagesDropped++;
			}
		};

		shapes.forEach(function(shape) {
			if (shape && typeof shape === 'object') {
				shapeXmlFor(shape, null, shapeXml);
			}
		});
		var bgHex = (typeof slide.background === 'string' && /^#[0-9a-fA-F]{6}$/.test(slide.background))
			? slide.background.slice(1) : themeBg;
		var bg = '<p:bg><p:bgPr><a:solidFill><a:srgbClr val="' + bgHex.toUpperCase() + '"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>';
		parts['ppt/slides/slide' + slideNum + '.xml'] = officePptxXmlDecl +
			'<p:sld xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '">' +
			'<p:cSld>' + bg + '<p:spTree>' + officePptxGroupProps() + shapeXml.join('') + '</p:spTree></p:cSld></p:sld>';
		contentOverrides.push('<Override PartName="/ppt/slides/slide' + slideNum + '.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/>');

		// Speaker notes.
		var notesText = (typeof slide.notes === 'string') ? slide.notes : '';
		if (notesText) {
			var notesRelId = 'rId' + (nextRel++);
			rels.push({ id: notesRelId, type: officePptxRNs + '/notesSlide', target: '../notesSlides/notesSlide' + slideNum + '.xml' });
			var paras = notesText.split('\n').map(function(line) {
				return line ? '<a:p><a:r><a:t>' + officeDocxEscapeXmlText(line) + '</a:t></a:r></a:p>' : '<a:p/>';
			}).join('');
			parts['ppt/notesSlides/notesSlide' + slideNum + '.xml'] = officePptxXmlDecl +
				'<p:notes xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '">' +
				'<p:cSld><p:spTree>' + officePptxGroupProps() +
				'<p:sp><p:nvSpPr><p:cNvPr id="2" name="Notes"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="body" sz="quarter" idx="1"/></p:nvPr></p:nvSpPr>' +
				'<p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/>' + paras + '</p:txBody></p:sp>' +
				'</p:spTree></p:cSld></p:notes>';
			parts['ppt/notesSlides/_rels/notesSlide' + slideNum + '.xml.rels'] = officePptxRelsXml([
				{ id: 'rId1', type: officePptxRNs + '/slide', target: '../slides/slide' + slideNum + '.xml' }
			]);
			contentOverrides.push('<Override PartName="/ppt/notesSlides/notesSlide' + slideNum + '.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml"/>');
			report.notesWritten++;
		}

		parts['ppt/slides/_rels/slide' + slideNum + '.xml.rels'] = officePptxRelsXml(rels);
		var presRelId = 'rId' + (nextPresRel++);
		presRels.push({ id: presRelId, type: officePptxRNs + '/slide', target: 'slides/slide' + slideNum + '.xml' });
		slideIdList.push('<p:sldId id="' + (255 + slideNum) + '" r:id="' + presRelId + '"/>');
		report.slidesWritten++;
	});

	if (report.notesWritten > 0) {
		notesMasterRelId = 'rId' + (nextPresRel++);
		presRels.push({ id: notesMasterRelId, type: officePptxRNs + '/notesMaster', target: 'notesMasters/notesMaster1.xml' });
		parts['ppt/notesMasters/notesMaster1.xml'] = officePptxNotesMasterPart();
		parts['ppt/notesMasters/_rels/notesMaster1.xml.rels'] = officePptxRelsXml([
			{ id: 'rId1', type: officePptxRNs + '/theme', target: '../theme/theme1.xml' }
		]);
		contentOverrides.push('<Override PartName="/ppt/notesMasters/notesMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.notesMaster+xml"/>');
	}

	parts['ppt/presentation.xml'] = officePptxXmlDecl +
		'<p:presentation xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '">' +
		'<p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>' +
		(notesMasterRelId ? '<p:notesMasterIdLst><p:notesMasterId r:id="' + notesMasterRelId + '"/></p:notesMasterIdLst>' : '') +
		'<p:sldIdLst>' + slideIdList.join('') + '</p:sldIdLst>' +
		'<p:sldSz cx="' + emuW + '" cy="' + emuH + '"/>' +
		'<p:notesSz cx="' + officePptxEmu(720) + '" cy="' + officePptxEmu(960) + '"/>' +
		'</p:presentation>';
	parts['ppt/_rels/presentation.xml.rels'] = officePptxRelsXml(presRels);
	parts['ppt/slideMasters/slideMaster1.xml'] = officePptxMasterPart(emuW, emuH);
	parts['ppt/slideMasters/_rels/slideMaster1.xml.rels'] = officePptxRelsXml([
		{ id: 'rId1', type: officePptxRNs + '/slideLayout', target: '../slideLayouts/slideLayout1.xml' },
		{ id: 'rId2', type: officePptxRNs + '/theme', target: '../theme/theme1.xml' }
	]);
	parts['ppt/slideLayouts/slideLayout1.xml'] = officePptxLayoutPart(emuW, emuH);
	parts['ppt/slideLayouts/_rels/slideLayout1.xml.rels'] = officePptxRelsXml([
		{ id: 'rId1', type: officePptxRNs + '/slideMaster', target: '../slideMasters/slideMaster1.xml' }
	]);
	parts['ppt/theme/theme1.xml'] = officePptxThemePart();
	mediaList.forEach(function(entry) { parts[entry.path] = entry.bytes; });

	var title = String(titleIn || '').replace(/[\x00-\x1f]/g, '').slice(0, 200);
	parts['docProps/core.xml'] = officePptxXmlDecl +
		'<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" ' +
		'xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>' + officeDocxEscapeXmlText(title) + '</dc:title></cp:coreProperties>';
	contentOverrides.push('<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>');
	parts['_rels/.rels'] = officePptxRelsXml([
		{ id: 'rId1', type: officePptxRNs + '/officeDocument', target: 'ppt/presentation.xml' },
		{ id: 'rId2', type: 'http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties', target: 'docProps/core.xml' }
	]);

	var defaults = '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
		'<Default Extension="xml" ContentType="application/xml"/>';
	[['png', 'image/png'], ['jpg', 'image/jpeg'], ['jpeg', 'image/jpeg'], ['gif', 'image/gif'], ['webp', 'image/webp']].forEach(function(pair) {
		if (extsUsed[pair[0]]) {
			defaults += '<Default Extension="' + pair[0] + '" ContentType="' + pair[1] + '"/>';
		}
	});
	parts['[Content_Types].xml'] = officePptxXmlDecl +
		'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' + defaults + contentOverrides.join('') + '</Types>';

	return { parts: parts, report: report };
}

function officePptxBuildParts(model, title) {
	return officePptxBuildPartsFull(model, title).parts;
}

function officePptxBuildBytes(model, title, JSZipLib, onDone) {
	var done = typeof onDone === 'function' ? onDone : function() {};
	var report = { imagesEmbedded: 0, imagesDropped: 0, notesWritten: 0, slidesWritten: 0, tablesWritten: 0, chartsWritten: 0, chartsDropped: 0 };
	try {
		var Lib = JSZipLib || (typeof JSZip !== 'undefined' ? JSZip : null);
		if (!Lib || typeof Lib !== 'function') { done(null, report); return; }
		var full = officePptxBuildPartsFull(model, title);
		report = full.report;
		var zip = new Lib();
		Object.keys(full.parts).forEach(function(path) {
			var data = full.parts[path];
			if (data && typeof data === 'object' && typeof data.length === 'number' && typeof data.byteLength === 'number') {
				var bin = '';
				for (var off = 0; off < data.length; off += 8192) {
					bin += String.fromCharCode.apply(null, data.subarray(off, Math.min(off + 8192, data.length)));
				}
				zip.file(path, bin, { binary: true });
				return;
			}
			zip.file(path, data);
		});
		var pending = zip.generateAsync({ type: 'uint8array', compression: 'DEFLATE' });
		Promise.resolve(pending).then(function(bytes) {
			done(bytes || null, report);
		}, function() {
			done(null, report);
		});
	}
	catch (e) {
		done(null, report);
	}
}

if (typeof module !== 'undefined' && module && module.exports) {
	module.exports = {
		officePptxParse: officePptxParse,
		officePptxBuildParts: officePptxBuildParts,
		officePptxBuildBytes: officePptxBuildBytes
	};
}

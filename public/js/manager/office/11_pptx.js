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
	var shapes = [];
	var nextShapeId = 1;

	var pushShape = function(shape) {
		if (shapes.length >= officePptxMaxShapesPerSlide) {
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
		}
		else {
			ordered.text = shape.text;
		}
		shapes.push(ordered);
		ctx.incConv(shape.type === 'image' ? 'images' : 'textShapes');
	};

	var walkShapes = async function(tree) {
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
				pushShape({ type: isTitle ? 'title' : 'text', text: trimmed });
			}
			else if (node.name === 'pic') {
				var image = await officePptxLoadImage('', node, ctx, rels, slidesBaseDir);
				pushShape(image);
			}
			else if (node.name === 'graphicFrame') {
				var tbl = officeDocxFindFirst(node, 'tbl');
				if (tbl) {
					ctx.incConv('tables');
					pushShape({ type: 'text', text: officePptxTableText(tbl) });
				}
				else if (officeDocxFindFirst(node, 'chart')) {
					ctx.incDrop('charts');
					pushShape({ type: 'text', text: '[Chart dropped on import]' });
				}
				else {
					ctx.incDrop('graphics');
					pushShape({ type: 'text', text: '[Diagram dropped on import]' });
				}
			}
			else if (node.name === 'grpSp') {
				ctx.incConv('groups');
				await walkShapes(node);
			}
			else {
				ctx.incDrop('otherShapes');
			}
		}
	};
	await walkShapes(spTree);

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
		slide.shapes.forEach(function(shape) {
			var n = 1;
			while (usedShapeIds['x' + n]) { n++; }
			shape.id = 'x' + n;
			usedShapeIds[shape.id] = true;
		});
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

function officePptxMasterPart() {
	return officePptxXmlDecl +
		'<p:sldMaster xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '">' +
		'<p:cSld><p:spTree>' + officePptxGroupProps() + '</p:spTree></p:cSld>' +
		'<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>' +
		'<p:sldLayoutIdLst><p:sldLayoutId id="2147483648" r:id="rId1"/></p:sldLayoutIdLst>' +
		'<p:txStyles>' +
		'<p:titleStyle><a:lvl1pPr><a:defRPr sz="4400"/></a:lvl1pPr></p:titleStyle>' +
		'<p:bodyStyle><a:lvl1pPr><a:defRPr sz="2800"/></a:lvl1pPr></p:bodyStyle>' +
		'<p:otherStyle><a:lvl1pPr><a:defRPr sz="1800"/></a:lvl1pPr></p:otherStyle>' +
		'</p:txStyles></p:sldMaster>';
}

function officePptxLayoutPart() {
	return officePptxXmlDecl +
		'<p:sldLayout xmlns:a="' + officePptxANs + '" xmlns:p="' + officePptxPNs + '" xmlns:r="' + officePptxRNs + '" type="blank" preserve="1">' +
		'<p:cSld name="Blank"><p:spTree>' + officePptxGroupProps() + '</p:spTree></p:cSld>' +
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
	var nvPr = phType ? '<p:nvPr><p:ph type="' + phType + '"/></p:nvPr>' : '<p:nvPr/>';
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

function officePptxRelsXml(rels) {
	var body = rels.map(function(rel) {
		return '<Relationship Id="' + rel.id + '" Type="' + rel.type + '" Target="' + officeDocxEscapeXmlAttr(rel.target) + '"/>';
	}).join('');
	return officePptxXmlDecl +
		'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' + body + '</Relationships>';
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
	var report = { imagesEmbedded: 0, imagesDropped: 0, notesWritten: 0, slidesWritten: 0 };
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
		var entry = { path: 'ppt/media/image' + (mediaList.length + 1) + '.' + ext, bytes: decoded.bytes, ext: ext };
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
		shapes.forEach(function(shape) {
			if (!shape || typeof shape !== 'object') { return; }
			if (shape.type === 'title' || shape.type === 'text') {
				var isTitle = shape.type === 'title';
				var centred = isTitle && layout === 'title';
				var x = officePptxEmu(Math.round(slideW * 0.06));
				var w = officePptxEmu(Math.round(slideW * 0.88));
				var y = officePptxEmu(Math.round(slideH * (isTitle ? (centred ? 0.38 : 0.08) : 0.34)));
				var h = officePptxEmu(Math.round(slideH * (isTitle ? 0.22 : 0.58)));
				shapeXml.push(officePptxTextShapeXml(shape, numId++, isTitle ? 'Title ' + numId : 'Text ' + numId,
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
				var ix = officePptxEmu(Math.round(slideW * 0.06));
				var iy = officePptxEmu(Math.round(slideH * 0.28));
				var iw = officePptxEmu(Math.round(slideW * 0.88));
				var ih = officePptxEmu(Math.round(slideH * 0.62));
				shapeXml.push(officePptxPicShapeXml(numId++, 'Picture ' + numId, shape.alt || '', relId, ix, iy, iw, ih));
			}
			else {
				report.imagesDropped++;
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
	parts['ppt/slideMasters/slideMaster1.xml'] = officePptxMasterPart();
	parts['ppt/slideMasters/_rels/slideMaster1.xml.rels'] = officePptxRelsXml([
		{ id: 'rId1', type: officePptxRNs + '/slideLayout', target: '../slideLayouts/slideLayout1.xml' },
		{ id: 'rId2', type: officePptxRNs + '/theme', target: '../theme/theme1.xml' }
	]);
	parts['ppt/slideLayouts/slideLayout1.xml'] = officePptxLayoutPart();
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
	var report = { imagesEmbedded: 0, imagesDropped: 0, notesWritten: 0, slidesWritten: 0 };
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

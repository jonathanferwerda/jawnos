// Office Writer: host-free pure DOCX importer + exporter.
//
// No DOM, no jQuery, no manager globals, no host encode/decode builtins:
// every helper below is a plain function over strings, arrays and
// Uint8Array, so the file loads in the browser bundle and in a bare vm alike.
//
// Exports (globals, manager-office style):
//   officeDocxParse(zip [, opts]) -> Promise<{model}|{error,refused:true}>
//     zip is a JSZip instance the caller has already loaded. JSZip reads are
//     async, so Parse returns a Promise; it never throws and never rejects.
//     opts.macro === true refuses immediately (defensive; the client gates
//     by extension, this is the parser-side belt).
//   officeDocxBuildParts(model [, title]) -> {path: xmlString|Uint8Array, ...}
//     Pure synchronous part map, for testability.
//   officeDocxBuildBytes(model, title, JSZipLib, onDone)
//     Callback style (matches officeEnsureSheet): onDone(bytesOrNull, report)
//     with report {linksFlattened, imagesDropped, tablesNormalized}. Never
//     throws synchronously; wrap-and-null on any failure. JSZipLib is the
//     caller-loaded JSZip constructor (browser global or required vendored
//     lib in tests); a global JSZip is used only when none is passed.
//
// Model: {schema:1, page:{wMm,hMm,marginMm:{t,r,b,l},header:[],footer:[]},
//   notes:[{id,kind,author,text}],
//   importReport:{converted:{...},dropped:{...}}, blocks:[...]}
// Blocks: p/h1..h6/quote/code (runs, optional style/align), list, table,
//   image, break, placeholder. Runs {t,b?,i?,u?,s?,sup?,sub?,link?} with
//   false flags omitted. Every imported block gets id b1,b2,... depth-first.

// ---------------------------------------------------------------- constants

var officeDocxXmlDecl = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
var officeDocxTwipsPerMm = 1440 / 25.4;
var officeDocxMiB = 1024 * 1024;
var officeDocxMaxEntries = 512;
var officeDocxMaxTotalUncompressed = 64 * officeDocxMiB;
var officeDocxMaxDocumentXml = 10 * officeDocxMiB;
var officeDocxMaxOtherXml = 2 * officeDocxMiB;
var officeDocxMaxMediaPart = 8 * officeDocxMiB;
var officeDocxMaxImageBytes = 768 * 1024;
var officeDocxMaxCumulativeImages = 4 * officeDocxMiB;
var officeDocxWNs = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main';
var officeDocxRNs = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
var officeDocxWpNs = 'http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing';
var officeDocxANs = 'http://schemas.openxmlformats.org/drawingml/2006/main';
var officeDocxPicNs = 'http://schemas.openxmlformats.org/drawingml/2006/picture';
var officeDocxRelNs = 'http://schemas.openxmlformats.org/package/2006/relationships';
var officeDocxCtNs = 'http://schemas.openxmlformats.org/package/2006/content-types';
var officeDocxMimeByExt = {
	png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif',
	webp: 'image/webp', bmp: 'image/bmp', emf: 'image/x-emf', wmf: 'image/x-wmf',
	xml: 'application/xml', rels: 'application/vnd.openxmlformats-package.relationships+xml'
};
var officeDocxExtByMime = {
	'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif', 'image/bmp': 'bmp'
};
var officeDocxDecimalFmts = {
	decimal: true, lowerletter: true, upperletter: true,
	lowerroman: true, upperroman: true
};

// ---------------------------------------------------------------- small utils

function officeDocxRound1(n) {
	return Math.round(Number(n) * 10) / 10;
}

function officeDocxTwipsToMm(twips) {
	return officeDocxRound1(Number(twips) * 25.4 / 1440);
}

function officeDocxMmToDxa(mm) {
	return Math.round(Number(mm) * officeDocxTwipsPerMm);
}

function officeDocxStripInvalidXml(text) {
	return String(text === null || text === undefined ? '' : text)
		.replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, '');
}

function officeDocxEscapeXmlText(text) {
	return officeDocxStripInvalidXml(text)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function officeDocxEscapeXmlAttr(text) {
	var clean = officeDocxStripInvalidXml(text).replace(/[\t\r\n]+/g, ' ');
	return clean.replace(/&/g, '&amp;').replace(/</g, '&lt;')
		.replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function officeDocxDecodeEntities(text) {
	return String(text).replace(/&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|lt|gt|amp|quot|apos);/g,
		function(match, ent) {
			if (ent.charAt(0) === '#') {
				var code = (ent.charAt(1) === 'x' || ent.charAt(1) === 'X')
					? parseInt(ent.slice(2), 16) : parseInt(ent.slice(1), 10);
				if (!isFinite(code) || code <= 0 || code > 0x10FFFF) { return ''; }
				if (code >= 0xD800 && code <= 0xDFFF) { return ''; }
				if (typeof String.fromCodePoint === 'function') {
					try { return String.fromCodePoint(code); } catch (e) { return ''; }
				}
				return code <= 0xFFFF ? String.fromCharCode(code) : '';
			}
			if (ent === 'lt') { return '<'; }
			if (ent === 'gt') { return '>'; }
			if (ent === 'amp') { return '&'; }
			if (ent === 'quot') { return '"'; }
			if (ent === 'apos') { return "'"; }
			return match;
		});
}

var officeDocxB64Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function officeDocxB64Encode(bytes) {
	var out = '';
	var i = 0;
	var len = bytes ? bytes.length : 0;
	for (i = 0; i < len; i += 3) {
		var a = bytes[i];
		var hasB = i + 1 < len;
		var hasC = i + 2 < len;
		var b = hasB ? bytes[i + 1] : 0;
		var c = hasC ? bytes[i + 2] : 0;
		out += officeDocxB64Alphabet.charAt(a >> 2);
		out += officeDocxB64Alphabet.charAt(((a & 3) << 4) | (b >> 4));
		out += hasB ? officeDocxB64Alphabet.charAt(((b & 15) << 2) | (c >> 6)) : '=';
		out += hasC ? officeDocxB64Alphabet.charAt(c & 63) : '=';
	}
	return out;
}

function officeDocxB64Decode(text) {
	var clean = String(text === null || text === undefined ? '' : text)
		.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
	if (!clean) { return null; }
	if (!/^[A-Za-z0-9+/]*={0,2}$/.test(clean)) { return null; }
	var pad = 0;
	while (pad < clean.length && clean.charAt(clean.length - 1 - pad) === '=') { pad++; }
	var bodyLen = clean.length - pad;
	if (bodyLen % 4 === 1) { return null; }
	var outLen = Math.floor(bodyLen * 3 / 4) - (pad && bodyLen % 4 === 0 ? 0 : 0);
	// Exact output size: full quartets give 3 bytes, a tail of 2 gives 1, of 3 gives 2.
	outLen = Math.floor(bodyLen / 4) * 3;
	var rem = bodyLen % 4;
	if (rem === 2) { outLen += 1; }
	else if (rem === 3) { outLen += 2; }
	else if (pad === 1) { outLen -= 1; }
	else if (pad === 2) { outLen -= 2; }
	if (outLen < 0) { return null; }
	var out = new Uint8Array(outLen);
	var pos = 0;
	var i = 0;
	function valAt(idx) {
		if (idx >= bodyLen) { return 0; }
		return officeDocxB64Alphabet.indexOf(clean.charAt(idx));
	}
	for (i = 0; i < bodyLen; i += 4) {
		var v0 = valAt(i);
		var v1 = valAt(i + 1);
		var v2 = valAt(i + 2);
		var v3 = valAt(i + 3);
		if (v0 < 0 || v1 < 0 || v2 < 0 || v3 < 0) { return null; }
		if (pos < outLen) { out[pos++] = (v0 << 2) | (v1 >> 4); }
		if (pos < outLen) { out[pos++] = ((v1 & 15) << 4) | (v2 >> 2); }
		if (pos < outLen) { out[pos++] = ((v2 & 3) << 6) | v3; }
	}
	return out;
}

function officeDocxDecodeDataUrl(src) {
	if (typeof src !== 'string') { return null; }
	var match = src.match(/^data:([^;,]*)(;[^,]*)?,([\s\S]*)$/);
	if (!match) { return null; }
	var params = match[2] || '';
	if (!/(^|;)base64(;|$)/i.test(params)) { return null; }
	var bytes = officeDocxB64Decode(match[3]);
	if (!bytes || !bytes.length) { return null; }
	return { mime: (match[1] || '').toLowerCase(), bytes: bytes };
}

function officeDocxImageDims(bytes) {
	if (!bytes || bytes.length < 10) { return null; }
	var i;
	if (bytes.length >= 24 && bytes[0] === 137 && bytes[1] === 80 && bytes[2] === 78 && bytes[3] === 71) {
		var pw = ((bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19]) >>> 0;
		var ph = ((bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23]) >>> 0;
		if (pw > 0 && ph > 0) { return { w: pw, h: ph }; }
	}
	if (bytes[0] === 71 && bytes[1] === 73 && bytes[2] === 70) {
		var gw = bytes[6] | (bytes[7] << 8);
		var gh = bytes[8] | (bytes[9] << 8);
		if (gw > 0 && gh > 0) { return { w: gw, h: gh }; }
	}
	if (bytes[0] === 66 && bytes[1] === 77 && bytes.length >= 26) {
		var bw = (bytes[18] | (bytes[19] << 8) | (bytes[20] << 16) | (bytes[21] << 24)) >>> 0;
		var bhRaw = (bytes[22] | (bytes[23] << 8) | (bytes[24] << 16) | (bytes[25] << 24)) >>> 0;
		var bh = bhRaw > 0x7FFFFFFF ? 0x100000000 - bhRaw : bhRaw;
		if (bw > 0 && bh > 0) { return { w: bw, h: bh }; }
	}
	if (bytes[0] === 0xFF && bytes[1] === 0xD8) {
		i = 2;
		while (i + 9 < bytes.length) {
			if (bytes[i] !== 0xFF) { i++; continue; }
			var marker = bytes[i + 1];
			if (marker === 0xD9 || marker === 0xDA) { break; }
			if ((marker >= 0xD0 && marker <= 0xD7) || marker === 0x01 || marker === 0xFF) {
				i += 2;
				continue;
			}
			var segLen = (bytes[i + 2] << 8) | bytes[i + 3];
			if (segLen < 2) { break; }
			var isSof = marker === 0xC0 || marker === 0xC1 || marker === 0xC2 || marker === 0xC3
				|| marker === 0xC5 || marker === 0xC6 || marker === 0xC7
				|| marker === 0xC9 || marker === 0xCA || marker === 0xCB
				|| marker === 0xCD || marker === 0xCE || marker === 0xCF;
			if (isSof) {
				var jh = (bytes[i + 5] << 8) | bytes[i + 6];
				var jw = (bytes[i + 7] << 8) | bytes[i + 8];
				if (jw > 0 && jh > 0) { return { w: jw, h: jh }; }
				break;
			}
			i += 2 + segLen;
		}
	}
	return null;
}

function officeDocxBaseName(path) {
	var clean = String(path || '').replace(/\\/g, '/');
	var idx = clean.lastIndexOf('/');
	return idx >= 0 ? clean.slice(idx + 1) : clean;
}

function officeDocxExtOf(path) {
	var base = officeDocxBaseName(path);
	var dot = base.lastIndexOf('.');
	return dot >= 0 ? base.slice(dot + 1).toLowerCase() : '';
}

function officeDocxResolveTarget(baseDir, target) {
	var raw = String(target || '');
	if (/^[a-z][a-z0-9+.-]*:/i.test(raw) || raw.charAt(0) === '#') { return raw; }
	var combined = raw.charAt(0) === '/' ? raw.slice(1) : String(baseDir || '') + raw;
	var parts = [];
	combined.split('/').forEach(function(part) {
		if (part === '' || part === '.') { return; }
		if (part === '..') { parts.pop(); return; }
		parts.push(part);
	});
	return parts.join('/');
}

// ---------------------------------------------------------------- XML parser
// Recursive descent. Node: {name(local), rawName, attrs:{raw and local keys},
// children:[node|{text}]}. Rejects DOCTYPE/ENTITY, mismatched closes and
// depth > 48 by throwing; callers turn that into a refusal.

function officeDocxXmlParse(str) {
	var text = String(str === null || str === undefined ? '' : str);
	var pos = 0;
	var len = text.length;
	function fail(message) { throw new Error(message); }
	function isWs(ch) { return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r'; }
	function skipWs() { while (pos < len && isWs(text.charAt(pos))) { pos++; } }
	function parseName() {
		var start = pos;
		while (pos < len) {
			var ch = text.charAt(pos);
			if (isWs(ch) || ch === '>' || ch === '/' || ch === '=' || ch === '?' || ch === '!') { break; }
			pos++;
		}
		if (pos === start) { fail('expected a name at offset ' + pos); }
		return text.slice(start, pos);
	}
	function skipPast(needle, from) {
		var idx = text.indexOf(needle, from);
		if (idx < 0) { fail('unterminated markup'); }
		return idx + needle.length;
	}
	function parseElement(depth) {
		if (depth > 48) { fail('xml nesting too deep'); }
		pos++; // '<'
		var rawName = parseName();
		var colon = rawName.indexOf(':');
		var node = {
			name: colon >= 0 ? rawName.slice(colon + 1) : rawName,
			rawName: rawName,
			attrs: {},
			children: []
		};
		while (true) {
			skipWs();
			if (pos >= len) { fail('unterminated element ' + rawName); }
			if (text.substr(pos, 2) === '/>') { pos += 2; return node; }
			if (text.charAt(pos) === '>') { pos++; break; }
			var attrRaw = parseName();
			skipWs();
			if (text.charAt(pos) !== '=') { fail('expected = after attribute ' + attrRaw); }
			pos++;
			skipWs();
			var quote = text.charAt(pos);
			if (quote !== '"' && quote !== "'") { fail('attribute ' + attrRaw + ' is not quoted'); }
			pos++;
			var valueStart = pos;
			while (pos < len && text.charAt(pos) !== quote) { pos++; }
			if (pos >= len) { fail('unterminated attribute ' + attrRaw); }
			var value = officeDocxDecodeEntities(text.slice(valueStart, pos));
			pos++;
			node.attrs[attrRaw] = value;
			var attrColon = attrRaw.indexOf(':');
			var attrLocal = attrColon >= 0 ? attrRaw.slice(attrColon + 1) : attrRaw;
			if (!(attrLocal in node.attrs)) { node.attrs[attrLocal] = value; }
		}
		while (pos < len) {
			if (text.substr(pos, 2) === '</') {
				pos += 2;
				var closeName = parseName();
				skipWs();
				if (text.charAt(pos) !== '>') { fail('malformed closing tag ' + closeName); }
				pos++;
				if (closeName !== rawName) {
					fail('mismatched closing tag ' + closeName + ' for ' + rawName);
				}
				return node;
			}
			if (text.substr(pos, 4) === '<!--') { pos = skipPast('-->', pos + 4); continue; }
			if (text.substr(pos, 9) === '<![CDATA[') {
				var cdEnd = text.indexOf(']]>', pos + 9);
				if (cdEnd < 0) { fail('unterminated CDATA'); }
				node.children.push({ text: text.slice(pos + 9, cdEnd) });
				pos = cdEnd + 3;
				continue;
			}
			if (text.substr(pos, 2) === '<?') { pos = skipPast('?>', pos + 2); continue; }
			if (text.substr(pos, 2) === '<!') { fail('forbidden declaration'); }
			if (text.charAt(pos) === '<') { node.children.push(parseElement(depth + 1)); continue; }
			var textStart = pos;
			while (pos < len && text.charAt(pos) !== '<') { pos++; }
			var chunk = officeDocxDecodeEntities(text.slice(textStart, pos));
			if (chunk) { node.children.push({ text: chunk }); }
		}
		fail('unterminated element ' + rawName);
		return node;
	}
	if (text.charCodeAt(0) === 0xFEFF) { pos = 1; }
	var root = null;
	while (pos < len) {
		if (text.substr(pos, 4) === '<!--') { pos = skipPast('-->', pos + 4); continue; }
		if (text.substr(pos, 2) === '<?') { pos = skipPast('?>', pos + 2); continue; }
		if (text.substr(pos, 2) === '<!') { fail('forbidden declaration'); }
		if (text.charAt(pos) === '<') {
			if (root) { fail('multiple root elements'); }
			root = parseElement(1);
			continue;
		}
		if (isWs(text.charAt(pos))) { pos++; continue; }
		fail('text outside the root element');
	}
	if (!root) { fail('no root element'); }
	return root;
}

function officeDocxIsElement(node) {
	return !!(node && typeof node.name === 'string');
}

function officeDocxAttr(node, name) {
	if (!node || !node.attrs) { return undefined; }
	if (node.attrs[name] !== undefined) { return node.attrs[name]; }
	var colon = String(name).indexOf(':');
	var local = colon >= 0 ? String(name).slice(colon + 1) : name;
	return node.attrs[local];
}

function officeDocxChildrenByLocal(node, local) {
	var out = [];
	if (!node || !node.children) { return out; }
	node.children.forEach(function(child) {
		if (officeDocxIsElement(child) && child.name === local) { out.push(child); }
	});
	return out;
}

function officeDocxChildByLocal(node, local) {
	var found = officeDocxChildrenByLocal(node, local);
	return found.length ? found[0] : null;
}

function officeDocxFindAll(node, local, out) {
	out = out || [];
	if (!node || !node.children) { return out; }
	node.children.forEach(function(child) {
		if (!officeDocxIsElement(child)) { return; }
		if (child.name === local) { out.push(child); }
		officeDocxFindAll(child, local, out);
	});
	return out;
}

function officeDocxFindFirst(node, local) {
	if (!node || !node.children) { return null; }
	var found = null;
	var walk = function(current) {
		if (found || !current.children) { return; }
		for (var i = 0; i < current.children.length; i++) {
			var child = current.children[i];
			if (!officeDocxIsElement(child)) { continue; }
			if (child.name === local) { found = child; return; }
			walk(child);
			if (found) { return; }
		}
	};
	walk(node);
	return found;
}

function officeDocxTextContent(node) {
	if (!node) { return ''; }
	if (typeof node.text === 'string') { return node.text; }
	var out = '';
	(node.children || []).forEach(function(child) {
		out += officeDocxTextContent(child);
	});
	return out;
}

function officeDocxRefused(message) {
	var err = new Error(message);
	err.refused = true;
	return err;
}

// ------------------------------------------------------------------ import

function officeDocxImpPrune(report) {
	var out = {};
	Object.keys(report || {}).forEach(function(key) {
		if (report[key]) { out[key] = report[key]; }
	});
	return out;
}

function officeDocxImpInc(bucket, key) {
	bucket[key] = (bucket[key] || 0) + 1;
}

function officeDocxZipEntries(zip) {
	var entries = [];
	if (zip && typeof zip.forEach === 'function') {
		try {
			zip.forEach(function(path, file) {
				var data = (file && file._data) || {};
				entries.push({
					name: String((file && file.name) || path || ''),
					dir: !!(file && file.dir),
					compressedSize: (data && typeof data.compressedSize === 'number') ? data.compressedSize : undefined,
					uncompressedSize: (data && typeof data.uncompressedSize === 'number') ? data.uncompressedSize : undefined
				});
			});
		}
		catch (e) { entries = []; }
	}
	if (!entries.length && zip && zip.files && typeof zip.files === 'object') {
		Object.keys(zip.files).forEach(function(path) {
			var file = zip.files[path];
			var data = (file && file._data) || {};
			entries.push({
				name: String((file && file.name) || path),
				dir: !!(file && file.dir),
				compressedSize: (data && typeof data.compressedSize === 'number') ? data.compressedSize : undefined,
				uncompressedSize: (data && typeof data.uncompressedSize === 'number') ? data.uncompressedSize : undefined
			});
		});
	}
	return entries;
}

// Pre-decompression caps from JSZip _data where present. Returns
// {error} to refuse the whole document, or {largeMedia:{path:true}} for
// media parts over the individual cap (those become placeholders, they do
// not refuse the document). Sizes absent -> deferred to post-read checks.
function officeDocxZipCaps(zip) {
	var entries = officeDocxZipEntries(zip);
	var largeMedia = {};
	var fileCount = 0;
	var total = 0;
	var hasSizes = false;
	var i;
	for (i = 0; i < entries.length; i++) {
		var entry = entries[i];
		var name = entry.name;
		if (name.indexOf('..') >= 0 || name.charAt(0) === '/' || name.indexOf('\\') >= 0) {
			return { error: 'unsafe entry name in the package: ' + name };
		}
		if (entry.dir) { continue; }
		fileCount++;
		if (fileCount > officeDocxMaxEntries) {
			return { error: 'the package has too many entries' };
		}
		var lower = name.toLowerCase();
		if (lower === 'word/vbaproject.bin' || officeDocxBaseName(lower) === 'vbaproject.bin') {
			return { error: 'macro-enabled documents cannot be imported' };
		}
		var cSize = entry.compressedSize;
		var uSize = entry.uncompressedSize;
		if (typeof uSize === 'number') {
			hasSizes = true;
			total += uSize;
			if (total > officeDocxMaxTotalUncompressed) {
				return { error: 'the package is too large when unpacked' };
			}
			if (typeof cSize === 'number' && cSize > 0 && uSize / cSize > 100) {
				return { error: 'suspicious compression ratio in the package' };
			}
			if (lower === 'word/document.xml' && uSize > officeDocxMaxDocumentXml) {
				return { error: 'word/document.xml is too large' };
			}
			var isMedia = lower.indexOf('word/media/') === 0 ||
				(lower.indexOf('/media/') >= 0 && lower.slice(-4) !== '.xml');
			if (isMedia && uSize > officeDocxMaxMediaPart) {
				largeMedia[name] = true;
			}
			else if (lower.slice(-4) === '.xml' && lower !== 'word/document.xml' &&
					uSize > officeDocxMaxOtherXml) {
				return { error: 'an xml part is too large: ' + name };
			}
		}
	}
	return { largeMedia: largeMedia, hasSizes: hasSizes, entries: entries };
}

function officeDocxZipFile(zip, path) {
	if (!zip || typeof zip.file !== 'function') { return null; }
	try {
		var file = zip.file(path);
		return file || null;
	}
	catch (e) { return null; }
}

async function officeDocxReadTextPart(ctx, path, byteLimit) {
	var file = officeDocxZipFile(ctx.zip, path);
	if (!file || typeof file.async !== 'function') { return null; }
	var text = await file.async('string');
	if (typeof text !== 'string') { text = String(text === null || text === undefined ? '' : text); }
	if (!ctx.readCounted[path]) {
		ctx.readCounted[path] = true;
		ctx.fallbackTotal += text.length;
		if (ctx.fallbackTotal > officeDocxMaxTotalUncompressed) {
			throw officeDocxRefused('the package is too large when unpacked');
		}
	}
	if (typeof byteLimit === 'number' && text.length > byteLimit) {
		throw officeDocxRefused('an xml part is too large: ' + path);
	}
	return text;
}

async function officeDocxReadBytesPart(ctx, path) {
	var file = officeDocxZipFile(ctx.zip, path);
	if (!file || typeof file.async !== 'function') { return null; }
	var bytes = await file.async('uint8array');
	if (!bytes) { return null; }
	if (!ctx.readCounted[path]) {
		ctx.readCounted[path] = true;
		ctx.fallbackTotal += bytes.length;
	}
	return bytes;
}

function officeDocxTryParseXml(text) {
	if (text === null || text === undefined) { return null; }
	try { return officeDocxXmlParse(text); }
	catch (e) { return null; }
}

function officeDocxParseContentTypes(root) {
	var extMime = {};
	var overrides = [];
	if (!root) { return { extMime: extMime, overrides: overrides }; }
	officeDocxFindAll(root, 'Default').forEach(function(node) {
		var ext = officeDocxAttr(node, 'Extension');
		var mime = officeDocxAttr(node, 'ContentType');
		if (ext && mime) { extMime[String(ext).toLowerCase()] = String(mime).toLowerCase(); }
	});
	officeDocxFindAll(root, 'Override').forEach(function(node) {
		overrides.push({
			partName: officeDocxAttr(node, 'PartName') || '',
			contentType: officeDocxAttr(node, 'ContentType') || ''
		});
	});
	return { extMime: extMime, overrides: overrides };
}

function officeDocxParseStyles(root) {
	var styles = {};
	if (!root) { return styles; }
	officeDocxChildrenByLocal(root, 'style').forEach(function(node) {
		var styleId = officeDocxAttr(node, 'styleId');
		if (!styleId) { return; }
		var nameNode = officeDocxChildByLocal(node, 'name');
		var lvlNode = officeDocxChildByLocal(node, 'outlineLvl');
		var lvl = lvlNode ? parseInt(officeDocxAttr(lvlNode, 'val'), 10) : NaN;
		styles[styleId] = {
			name: nameNode ? (officeDocxAttr(nameNode, 'val') || '') : '',
			outlineLvl: isFinite(lvl) ? lvl : undefined
		};
	});
	return styles;
}

function officeDocxParseNumbering(root) {
	var abstracts = {};
	var nums = {};
	if (!root) { return { abstracts: abstracts, nums: nums }; }
	officeDocxFindAll(root, 'abstractNum').forEach(function(node) {
		var id = officeDocxAttr(node, 'abstractNumId');
		if (id === undefined) { return; }
		var levels = {};
		officeDocxChildrenByLocal(node, 'lvl').forEach(function(lvlNode) {
			var ilvl = officeDocxAttr(lvlNode, 'ilvl');
			var fmtNode = officeDocxChildByLocal(lvlNode, 'numFmt');
			levels[String(ilvl)] = {
				fmt: fmtNode ? String(officeDocxAttr(fmtNode, 'val') || '') : ''
			};
		});
		abstracts[String(id)] = levels;
	});
	officeDocxFindAll(root, 'num').forEach(function(node) {
		var numId = officeDocxAttr(node, 'numId');
		if (numId === undefined) { return; }
		var absNode = officeDocxChildByLocal(node, 'abstractNumId');
		var abstractId = absNode ? String(officeDocxAttr(absNode, 'val') || '') : '';
		var levels = {};
		var base = abstracts[abstractId] || {};
		Object.keys(base).forEach(function(key) { levels[key] = base[key]; });
		officeDocxFindAll(node, 'lvl').forEach(function(lvlNode) {
			// lvl elements nested under lvlOverride carry their own fmt.
			var ilvl = officeDocxAttr(lvlNode, 'ilvl');
			if (ilvl === undefined) { return; }
			var fmtNode = officeDocxChildByLocal(lvlNode, 'numFmt');
			if (fmtNode) {
				levels[String(ilvl)] = { fmt: String(officeDocxAttr(fmtNode, 'val') || '') };
			}
		});
		nums[String(numId)] = { abstractId: abstractId, levels: levels };
	});
	return { abstracts: abstracts, nums: nums };
}

function officeDocxParseRels(root) {
	var rels = {};
	if (!root) { return rels; }
	officeDocxFindAll(root, 'Relationship').forEach(function(node) {
		var id = officeDocxAttr(node, 'Id');
		if (!id) { return; }
		rels[id] = {
			target: officeDocxAttr(node, 'Target') || '',
			type: officeDocxAttr(node, 'Type') || '',
			targetMode: officeDocxAttr(node, 'TargetMode') || ''
		};
	});
	return rels;
}

function officeDocxOnOff(node) {
	if (!node) { return false; }
	var val = officeDocxAttr(node, 'val');
	if (val === undefined) { return true; }
	var lower = String(val).toLowerCase();
	return !(lower === 'false' || lower === '0' || lower === 'off' || lower === 'none');
}

function officeDocxRunFormat(runNode) {
	var fmt = {};
	var rPr = officeDocxChildByLocal(runNode, 'rPr');
	if (!rPr) { return fmt; }
	if (officeDocxOnOff(officeDocxChildByLocal(rPr, 'b'))) { fmt.b = true; }
	if (officeDocxOnOff(officeDocxChildByLocal(rPr, 'i'))) { fmt.i = true; }
	if (officeDocxOnOff(officeDocxChildByLocal(rPr, 'strike'))) { fmt.s = true; }
	var uNode = officeDocxChildByLocal(rPr, 'u');
	if (uNode) {
		var uVal = String(officeDocxAttr(uNode, 'val') || 'single').toLowerCase();
		if (uVal !== 'none') { fmt.u = true; }
	}
	var vert = officeDocxChildByLocal(rPr, 'vertAlign');
	if (vert) {
		var vertVal = String(officeDocxAttr(vert, 'val') || '').toLowerCase();
		if (vertVal === 'superscript') { fmt.sup = true; }
		else if (vertVal === 'subscript') { fmt.sub = true; }
	}
	return fmt;
}

// Split a run list at a character offset (Writer Enter): left keeps the
// text before the caret, right the rest, formatting preserved per segment
// and adjacent equal-flag segments merged. Pure, host-free.
function officeDocxSplitRuns(runs, offset) {
	var list = Array.isArray(runs) ? runs : [];
	var total = 0;
	list.forEach(function(run) { total += String((run && run.t) || '').length; });
	var cut = Math.max(0, Math.min(Math.floor(Number(offset) || 0), total));
	var pushSeg = function(out, run, text) {
		if (!text) { return; }
		var seg = { t: text };
		['b', 'i', 'u', 's', 'sup', 'sub', 'link'].forEach(function(key) {
			if (run && run[key]) { seg[key] = run[key]; }
		});
		var last = out.length ? out[out.length - 1] : null;
		if (last &&
				!!last.b == !!seg.b && !!last.i == !!seg.i && !!last.u == !!seg.u &&
				!!last.s == !!seg.s && !!last.sup == !!seg.sup && !!last.sub == !!seg.sub &&
				(last.link || '') == (seg.link || '')) {
			last.t += seg.t;
			return;
		}
		out.push(seg);
	};
	var left = [];
	var right = [];
	var seen = 0;
	list.forEach(function(run) {
		var text = String((run && run.t) || '');
		var start = seen;
		var end = seen + text.length;
		seen = end;
		if (end <= cut) { pushSeg(left, run, text); }
		else if (start >= cut) { pushSeg(right, run, text); }
		else {
			var at = cut - start;
			pushSeg(left, run, text.slice(0, at));
			pushSeg(right, run, text.slice(at));
		}
	});
	return { left: left, right: right };
}

// Flatten runs to styled segments for the PDF writer (08_writer.js):
// adjacent equal-font runs merge; font is regular/bold/italic/boldItalic.
function officeDocxPdfSegments(runs) {
	var out = [];
	(Array.isArray(runs) ? runs : []).forEach(function(run) {
		if (!run || typeof run !== 'object') { return; }
		var text = (run.t !== undefined && run.t !== null) ? String(run.t) : '';
		if (!text) { return; }
		var font = run.b && run.i ? 'boldItalic' : run.b ? 'bold' : run.i ? 'italic' : 'regular';
		var last = out.length ? out[out.length - 1] : null;
		if (last && last.font === font) { last.text += text; }
		else { out.push({ text: text, font: font }); }
	});
	return out;
}

// Greedy word wrap over styled segments. measure(text, fontKey) returns the
// width at the caller's chosen size. Returns lines of {text,font} segments
// (trailing spaces trimmed); explicit newlines in the text break lines, and
// a word wider than the line is hard-broken by characters.
function officeDocxPdfWrapLines(segments, maxW, measure) {
	var lines = [];
	var cur = [];
	var curW = 0;
	var flush = function() {
		if (!cur.length) { return; }
		var lastSeg = cur[cur.length - 1];
		lastSeg.text = lastSeg.text.replace(/ +$/, '');
		if (lastSeg.text) { lines.push(cur); }
		cur = [];
		curW = 0;
	};
	var pushText = function(word, font) {
		var sep = cur.length ? measure(' ', font) : 0;
		var w = measure(word, font);
		if (cur.length && curW + sep + w > maxW) {
			flush();
			sep = 0;
		}
		if (!cur.length && w > maxW) {
			var rest = word;
			while (rest.length > 1 && measure(rest, font) > maxW) {
				var cut = 1;
				while (cut < rest.length && measure(rest.slice(0, cut + 1), font) <= maxW) { cut++; }
				lines.push([{ text: rest.slice(0, cut), font: font }]);
				rest = rest.slice(cut);
			}
			if (rest) {
				cur = [{ text: rest, font: font }];
				curW = measure(rest, font);
			}
			return;
		}
		var piece = (cur.length && sep) ? ' ' + word : word;
		var lastSeg2 = cur.length ? cur[cur.length - 1] : null;
		if (lastSeg2 && lastSeg2.font === font) {
			lastSeg2.text += piece;
		}
		else {
			cur.push({ text: piece, font: font });
		}
		curW += (cur.length === 1 && !sep ? 0 : sep) + w;
		if (cur.length === 1 && cur[0].text === piece) { curW = w; }
	};
	(segments || []).forEach(function(seg) {
		var parts = String(seg.text || '').split('\n');
		parts.forEach(function(part, pi) {
			if (pi > 0) { flush(); }
			String(part).split(' ').forEach(function(word) {
				if (word) { pushText(word, seg.font); }
			});
		});
	});
	flush();
	return lines;
}

function officeDocxEmptyParaBlock() {
	return { type: 'p', runs: [] };
}

async function officeDocxImpLoadImage(relId, drawingNode, ctx) {
	function tooLarge(alt) {
		officeDocxImpInc(ctx.dropped, 'images');
		return { type: 'image', src: '', dropped: 'too-large', alt: alt };
	}
	function unsupported(alt) {
		officeDocxImpInc(ctx.dropped, 'images');
		return { type: 'image', src: '', dropped: 'unsupported-format', alt: alt };
	}
	var docPr = officeDocxFindFirst(drawingNode, 'docPr');
	var alt = '';
	if (docPr) {
		alt = officeDocxAttr(docPr, 'descr') || officeDocxAttr(docPr, 'title') ||
			officeDocxAttr(docPr, 'name') || '';
	}
	var rel = ctx.rels[relId];
	if (!rel) { return tooLarge(alt); }
	var target = rel.target || '';
	var isExternal = rel.targetMode === 'External' ||
		/^[a-z][a-z0-9+.-]*:/i.test(target) || target.charAt(0) === '#';
	if (isExternal) { return unsupported(alt || officeDocxBaseName(target)); }
	var path = officeDocxResolveTarget('word/', target);
	var filename = officeDocxBaseName(path);
	if (!alt) { alt = filename; }
	var ext = officeDocxExtOf(path);
	var supported = { png: true, jpg: true, jpeg: true, gif: true, webp: true, bmp: true };
	if (ext === 'emf' || ext === 'wmf' || !supported[ext]) {
		return unsupported(alt);
	}
	if (ctx.largeMedia[path] || ctx.largeMediaLower[String(path).toLowerCase()]) {
		return tooLarge(alt);
	}
	var cached = ctx.imageCache[path];
	if (cached) {
		if (cached.dataUrl) { return { type: 'image', src: cached.dataUrl, alt: alt }; }
		return tooLarge(alt);
	}
	var bytes = null;
	try { bytes = await officeDocxReadBytesPart(ctx, path); }
	catch (e) { bytes = null; }
	if (!bytes || !bytes.length) {
		ctx.imageCache[path] = { tooLarge: true };
		return tooLarge(alt);
	}
	if (bytes.length > officeDocxMaxMediaPart || bytes.length > officeDocxMaxImageBytes ||
			ctx.cumImageBytes + bytes.length > officeDocxMaxCumulativeImages) {
		ctx.imageCache[path] = { tooLarge: true };
		return tooLarge(alt);
	}
	ctx.cumImageBytes += bytes.length;
	var mime = ctx.extMime[ext] || officeDocxMimeByExt[ext] || 'application/octet-stream';
	var dataUrl = 'data:' + mime + ';base64,' + officeDocxB64Encode(bytes);
	ctx.imageCache[path] = { dataUrl: dataUrl };
	return { type: 'image', src: dataUrl, alt: alt };
}

// Word stores a floating picture's side in wp:anchor's positionH align or the
// wrap element's wrapText; the house model keeps that as left/right/center on
// the image block instead of silently centring every picture.
function officeDocxImpImageAlign(node, floating) {
	var anchor = officeDocxFindFirst(node, 'anchor');
	if (!anchor && !floating) { return ''; }
	var scope = anchor || node;
	var alignNode = officeDocxFindFirst(scope, 'align');
	var value = alignNode ? String(officeDocxTextContent(alignNode) || '').trim().toLowerCase() : '';
	if (value === 'left' || value === 'right' || value === 'center') { return value; }
	var wrapNode = officeDocxFindFirst(scope, 'wrapSquare')
		|| officeDocxFindFirst(scope, 'wrapTight')
		|| officeDocxFindFirst(scope, 'wrapThrough');
	var wrapText = wrapNode ? String(officeDocxAttr(wrapNode, 'wrapText') || '').trim().toLowerCase() : '';
	if (wrapText === 'left') { return 'right'; }
	if (wrapText === 'right') { return 'left'; }
	if (wrapText === 'largest' || wrapText === 'bothsides') { return 'center'; }
	var posH = officeDocxFindFirst(scope, 'positionH');
	if (posH) {
		var off = officeDocxFindFirst(posH, 'posOffset');
		var text = off ? String(officeDocxTextContent(off) || '').trim() : '';
		if (/^-?\d+$/.test(text)) { return Number(text) < 0 ? 'left' : 'right'; }
	}
	return 'left';
}

async function officeDocxImpParagraph(pNode, ctx, inHeader, depth) {
	var pPr = officeDocxChildByLocal(pNode, 'pPr');
	var styleId = '';
	var styleInfo = null;
	if (pPr) {
		var styleNode = officeDocxChildByLocal(pPr, 'pStyle');
		if (styleNode) { styleId = String(officeDocxAttr(styleNode, 'val') || ''); }
		if (officeDocxChildByLocal(pPr, 'sectPr')) {
			officeDocxImpInc(ctx.converted, 'sectionBreaks');
		}
	}
	if (styleId && ctx.styles[styleId]) { styleInfo = ctx.styles[styleId]; }
	var styleName = styleInfo && styleInfo.name ? styleInfo.name : styleId;
	var type = 'p';
	var headingMatch = null;
	if (styleInfo && typeof styleInfo.outlineLvl === 'number' &&
			styleInfo.outlineLvl >= 0 && styleInfo.outlineLvl <= 5) {
		type = 'h' + (styleInfo.outlineLvl + 1);
	}
	else if ((headingMatch = String(styleName || '').match(/heading\s*([1-6])/i)) ||
			(headingMatch = String(styleId || '').match(/heading\s*([1-6])/i))) {
		type = 'h' + headingMatch[1];
	}
	else if (/^quote$/i.test(styleName) || /^quote$/i.test(styleId)) {
		type = 'quote';
	}
	else if (/^code$/i.test(styleName) || /^code$/i.test(styleId)) {
		type = 'code';
	}
	var styleField = null;
	if (type === 'p' && styleId && !/^normal$/i.test(styleId) &&
			!/^normal$/i.test(styleName || '') && !/^none$/i.test(styleName || '')) {
		styleField = styleInfo && styleInfo.name ? styleInfo.name : styleId;
	}
	var align = null;
	var numId = null;
	var ilvl = 0;
	var ordered = false;
	if (pPr) {
		var jcNode = officeDocxChildByLocal(pPr, 'jc');
		if (jcNode) {
			var jcVal = String(officeDocxAttr(jcNode, 'val') || '').toLowerCase();
			if (jcVal === 'left' || jcVal === 'center' || jcVal === 'right' || jcVal === 'both') {
				align = jcVal;
			}
		}
		var numPr = officeDocxChildByLocal(pPr, 'numPr');
		if (numPr) {
			var numIdNode = officeDocxChildByLocal(numPr, 'numId');
			if (numIdNode) {
				var parsedNum = parseInt(officeDocxAttr(numIdNode, 'val'), 10);
				if (isFinite(parsedNum) && parsedNum > 0) { numId = parsedNum; }
			}
			var ilvlNode = officeDocxChildByLocal(numPr, 'ilvl');
			if (ilvlNode) {
				var parsedLvl = parseInt(officeDocxAttr(ilvlNode, 'val'), 10);
				if (isFinite(parsedLvl) && parsedLvl > 0) { ilvl = parsedLvl; }
			}
			if (numId !== null) {
				var numInfo = ctx.numbering[String(numId)];
				var lvlInfo = numInfo && numInfo.levels ? numInfo.levels[String(ilvl)] : null;
				var fmt = lvlInfo ? String(lvlInfo.fmt || '').toLowerCase() : '';
				ordered = !!officeDocxDecimalFmts[fmt];
			}
		}
	}

	var events = [];
	var runs = [];
	var pendingText = '';
	var pendingFmt = null;
	var pendingLink = null;
	var pendingActive = false;

	function sameRunProps(a, b) {
		return !!a.b === !!b.b && !!a.i === !!b.i && !!a.u === !!b.u &&
			!!a.s === !!b.s && !!a.sup === !!b.sup && !!a.sub === !!b.sub &&
			(a.link || null) === (b.link || null);
	}
	function makeRun(text, fmt, link) {
		var run = { t: text };
		if (fmt && fmt.b) { run.b = true; }
		if (fmt && fmt.i) { run.i = true; }
		if (fmt && fmt.u) { run.u = true; }
		if (fmt && fmt.s) { run.s = true; }
		if (fmt && fmt.sup) { run.sup = true; }
		if (fmt && fmt.sub) { run.sub = true; }
		if (link) { run.link = link; }
		return run;
	}
	function pushRun(run, forceSeparate) {
		if (!run || !run.t) { return; }
		if (!forceSeparate && runs.length && sameRunProps(runs[runs.length - 1], run)) {
			runs[runs.length - 1].t += run.t;
			return;
		}
		runs.push(run);
	}
	function flushPending() {
		if (pendingActive && pendingText) {
			pushRun(makeRun(pendingText, pendingFmt, pendingLink), false);
		}
		pendingText = '';
		pendingFmt = null;
		pendingLink = null;
		pendingActive = false;
	}
	function appendText(text, fmt, link) {
		if (!text) { return; }
		if (pendingActive) {
			var candidate = makeRun('', fmt, link);
			var current = makeRun('', pendingFmt, pendingLink);
			if (!sameRunProps(candidate, current)) { flushPending(); }
		}
		if (!pendingActive) {
			pendingActive = true;
			pendingFmt = fmt || {};
			pendingLink = link || null;
			pendingText = '';
		}
		pendingText += text;
	}
	function emitSegment(force) {
		flushPending();
		if (runs.length || force) {
			if (numId !== null) {
				events.push({
					listItem: true, numId: numId, ordered: ordered,
					level: ilvl, runs: runs
				});
			}
			else {
				var block = { type: type, runs: runs };
				if (styleField) { block.style = styleField; }
				if (align) { block.align = align; }
				events.push({ block: block });
			}
			runs = [];
			return true;
		}
		return false;
	}
	function linkFromHyperlink(hyperlinkNode) {
		var anchor = officeDocxAttr(hyperlinkNode, 'anchor');
		if (anchor) { return '#' + anchor; }
		var relId = officeDocxAttr(hyperlinkNode, 'id');
		if (relId && ctx.rels[relId]) {
			var target = ctx.rels[relId].target || '';
			return target || null;
		}
		return null;
	}
	async function spliceTextbox(textboxNode) {
		flushPending();
		emitSegment(false);
		var inner = await officeDocxImpBlocksFromNodes(
			officeDocxElementChildren(textboxNode), ctx, inHeader, depth + 1);
		if (inner.length) { events.push({ blocks: inner }); }
	}
	async function handleDrawing(node, floating) {
		var txbx = officeDocxFindFirst(node, 'txbxContent');
		if (txbx) { await spliceTextbox(txbx); return; }
		var relId = null;
		var blip = officeDocxFindFirst(node, 'blip');
		if (blip) {
			relId = officeDocxAttr(blip, 'embed') || officeDocxAttr(blip, 'id') || null;
		}
		if (!relId) {
			var imagedata = officeDocxFindFirst(node, 'imagedata');
			if (imagedata) { relId = officeDocxAttr(imagedata, 'id') || null; }
		}
		if (relId) {
			flushPending();
			emitSegment(false);
			if (inHeader) {
				officeDocxImpInc(ctx.dropped, 'images');
				events.push({ block: {
					type: 'placeholder', kind: 'image',
					text: '[Image dropped in header or footer]'
				} });
				return;
			}
			var imageAlign = '';
			if (floating || officeDocxFindFirst(node, 'anchor')) {
				officeDocxImpInc(ctx.converted, 'floatingImages');
				imageAlign = officeDocxImpImageAlign(node, floating);
			}
			var imageBlock = await officeDocxImpLoadImage(relId, node, ctx);
			if (imageAlign) { imageBlock.align = imageAlign; }
			events.push({ block: imageBlock });
			return;
		}
		var frame = officeDocxFindFirst(node, 'graphicFrame');
		if (!frame) {
			// Word charts/diagrams usually arrive as a:graphicData holding a
			// c:chart (or dgm) element rather than an a:graphicFrame wrapper.
			var chartEl = officeDocxFindFirst(node, 'chart');
			var gdNode = officeDocxFindFirst(node, 'graphicData');
			var gdUri = gdNode ? String(officeDocxAttr(gdNode, 'uri') || '') : '';
			if (chartEl || /chart/i.test(gdUri)) {
				frame = node;
			}
			else if (/diagram|dgm/i.test(gdUri)) {
				frame = node;
			}
		}
		if (frame) {
			var kind = 'chart';
			var graphicData = officeDocxFindFirst(frame, 'graphicData');
			var uri = graphicData ? String(officeDocxAttr(graphicData, 'uri') || '') : '';
			if (/chart/i.test(uri)) { kind = 'chart'; }
			else if (/diagram|dgm/i.test(uri)) { kind = 'diagram'; }
			else {
				var foundKind = null;
				var scan = function(current) {
					if (foundKind || !current || !current.attrs) { return; }
					['id', 'embed', 'link'].forEach(function(attrName) {
						var rid = officeDocxAttr(current, attrName);
						var rel = rid ? ctx.rels[rid] : null;
						if (rel && /\/chart/i.test(rel.type || '')) { foundKind = 'chart'; }
						else if (rel && /\/diagram/i.test(rel.type || '')) { foundKind = 'diagram'; }
					});
					(current.children || []).forEach(function(child) {
						if (officeDocxIsElement(child)) { scan(child); }
					});
				};
				scan(frame);
				if (foundKind) { kind = foundKind; }
			}
			flushPending();
			emitSegment(false);
			officeDocxImpInc(ctx.dropped, kind === 'chart' ? 'charts' : 'diagrams');
			events.push({ block: {
				type: 'placeholder', kind: kind,
				text: kind === 'chart' ? '[Chart dropped on import]' : '[Diagram dropped on import]'
			} });
			return;
		}
		flushPending();
		emitSegment(false);
		officeDocxImpInc(ctx.dropped, 'drawings');
		events.push({ block: {
			type: 'placeholder', kind: 'drawing', text: '[Drawing dropped on import]'
		} });
	}
	async function processRun(runNode, link, floating) {
		var fmt = officeDocxRunFormat(runNode);
		var children = runNode.children || [];
		for (var i = 0; i < children.length; i++) {
			var child = children[i];
			if (!officeDocxIsElement(child)) { continue; }
			var name = child.name;
			if (name === 'rPr') { continue; }
			if (name === 't') { appendText(officeDocxTextContent(child), fmt, link); continue; }
			if (name === 'tab') { appendText('\t', fmt, link); continue; }
			if (name === 'cr') { appendText('\n', fmt, link); continue; }
			if (name === 'br') {
				var brType = String(officeDocxAttr(child, 'type') || '').toLowerCase();
				if (brType === 'page') {
					flushPending();
					emitSegment(true);
					events.push({ block: { type: 'break' } });
				}
				else { appendText('\n', fmt, link); }
				continue;
			}
			if (name === 'instrText' || name === 'delText') { continue; }
			if (name === 'fldChar') {
				var fldType = String(officeDocxAttr(child, 'fldCharType') || '').toLowerCase();
				if (fldType === 'begin') { officeDocxImpInc(ctx.dropped, 'fields'); }
				continue;
			}
			if (name === 'sym') {
				var symCode = parseInt(String(officeDocxAttr(child, 'char') || ''), 16);
				if (isFinite(symCode) && symCode > 0) {
					appendText(String.fromCharCode(symCode), fmt, link);
				}
				continue;
			}
			flushPending();
			await walkNode(child, link, floating);
		}
		flushPending();
	}
	async function walkChildren(node, link, floating) {
		var children = node.children || [];
		for (var i = 0; i < children.length; i++) {
			if (officeDocxIsElement(children[i])) {
				await walkNode(children[i], link, floating);
			}
		}
	}
	async function walkNode(node, link, floating) {
		var name = node.name;
		if (name === 'pPr' || name === 'rPr') { return; }
		if (name === 'ins') {
			officeDocxImpInc(ctx.converted, 'trackedChanges');
			await walkChildren(node, link, floating);
			return;
		}
		if (name === 'del') {
			officeDocxImpInc(ctx.converted, 'trackedChanges');
			return;
		}
		if (name === 'hyperlink') {
			await walkChildren(node, linkFromHyperlink(node), floating);
			return;
		}
		if (name === 'fldSimple') {
			officeDocxImpInc(ctx.dropped, 'fields');
			await walkChildren(node, link, floating);
			return;
		}
		if (name === 'sdt') {
			var content = officeDocxChildByLocal(node, 'sdtContent');
			if (content) { await walkChildren(content, link, floating); return; }
			var sdtChildren = node.children || [];
			for (var s = 0; s < sdtChildren.length; s++) {
				var sdtChild = sdtChildren[s];
				if (officeDocxIsElement(sdtChild) && sdtChild.name !== 'sdtPr') {
					await walkNode(sdtChild, link, floating);
				}
			}
			return;
		}
		if (name === 'AlternateContent') {
			var choice = officeDocxChildByLocal(node, 'Choice');
			if (choice) { await walkChildren(choice, link, floating); }
			return;
		}
		if (name === 'Fallback') { return; }
		if (name === 'Choice') { await walkChildren(node, link, floating); return; }
		if (name === 'txbxContent') { await spliceTextbox(node); return; }
		if (name === 'oMath') {
			officeDocxImpInc(ctx.dropped, 'equations');
			flushPending();
			var mathText = officeDocxFindAll(node, 't').map(function(tNode) {
				return officeDocxTextContent(tNode);
			}).join('');
			pushRun({ t: '[equation: ' + mathText + ']' }, true);
			return;
		}
		if (name === 'oMathPara') { await walkChildren(node, link, floating); return; }
		if (name === 'object' || name === 'OLEObject') {
			flushPending();
			emitSegment(false);
			officeDocxImpInc(ctx.dropped, 'objects');
			events.push({ block: {
				type: 'placeholder', kind: 'object',
				text: '[Embedded object dropped on import]'
			} });
			return;
		}
		if (name === 'drawing' || name === 'pict') { await handleDrawing(node, floating); return; }
		if (name === 'anchor') { await walkChildren(node, link, true); return; }
		if (name === 'r') { await processRun(node, link, floating); return; }
		if (name === 'instrText') { return; }
		await walkChildren(node, link, floating);
	}

	await walkChildren(pNode, null, false);
	flushPending();
	if (runs.length || !events.length) { emitSegment(true); }
	return events;
}

function officeDocxElementChildren(node) {
	var out = [];
	(node && node.children || []).forEach(function(child) {
		if (officeDocxIsElement(child)) { out.push(child); }
	});
	return out;
}

async function officeDocxImpTable(tblNode, ctx, depth) {
	var block = { type: 'table', cols: [], header: 0, rows: [] };
	var grid = officeDocxChildByLocal(tblNode, 'tblGrid');
	if (grid) {
		officeDocxChildrenByLocal(grid, 'gridCol').forEach(function(colNode) {
			var twips = Number(officeDocxAttr(colNode, 'w'));
			block.cols.push(isFinite(twips) && twips > 0 ? officeDocxTwipsToMm(twips) : 0);
		});
	}
	var trNodes = officeDocxChildrenByLocal(tblNode, 'tr');
	if (trNodes.length) {
		var firstPr = officeDocxChildByLocal(trNodes[0], 'trPr');
		if (firstPr && officeDocxChildByLocal(firstPr, 'tblHeader')) {
			block.header = 1;
		}
	}
	for (var r = 0; r < trNodes.length; r++) {
		var row = [];
		var tcNodes = officeDocxChildrenByLocal(trNodes[r], 'tc');
		for (var c = 0; c < tcNodes.length; c++) {
			var tcNode = tcNodes[c];
			var tcPr = officeDocxChildByLocal(tcNode, 'tcPr');
			var span = 1;
			var vmerge = '';
			if (tcPr) {
				var spanNode = officeDocxChildByLocal(tcPr, 'gridSpan');
				if (spanNode) {
					var parsedSpan = parseInt(officeDocxAttr(spanNode, 'val'), 10);
					if (isFinite(parsedSpan) && parsedSpan > 1) { span = Math.min(parsedSpan, 100); }
				}
				var mergeNode = officeDocxChildByLocal(tcPr, 'vMerge');
				if (mergeNode) {
					vmerge = String(officeDocxAttr(mergeNode, 'val') || '').toLowerCase() === 'restart' ? 'restart' : 'continue';
				}
			}
			// Merges stay on the cell (docs/office-roadmap.md §6.3): span is the
			// horizontal gridSpan and vmerge 'restart'/'continue' the vertical
			// merge, so export writes the merged cells back instead of losing
			// them as empty cells. The spanned slaves are still pushed so the
			// row keeps its column positions.
			var cell = vmerge === 'continue'
				? { blocks: [officeDocxEmptyParaBlock()], vmerge: 'continue' }
				: { blocks: [] };
			if (vmerge === 'restart') { cell.vmerge = 'restart'; }
			if (vmerge !== 'continue') {
				var cellBlocks = await officeDocxImpBlocksFromNodes(
					officeDocxElementChildren(tcNode), ctx, false, depth + 1);
				if (!cellBlocks.length) { cellBlocks = [officeDocxEmptyParaBlock()]; }
				cell.blocks = cellBlocks;
			}
			if (span > 1) {
				cell.span = span;
				officeDocxImpInc(ctx.converted, 'tableMerges');
			}
			if (vmerge) { officeDocxImpInc(ctx.converted, 'tableMerges'); }
			row.push(cell);
			if (span > 1) {
				for (var spanned = 1; spanned < span; spanned++) {
					row.push({ blocks: [officeDocxEmptyParaBlock()], spanSlave: true });
				}
			}
		}
		block.rows.push(row);
	}
	return block;
}

async function officeDocxImpBlocksFromNodes(nodes, ctx, inHeader, depth) {
	var blocks = [];
	if (depth > 24) { return blocks; }
	var listBlock = null;
	function resetList() { listBlock = null; }
	function pushBlocks(incoming) {
		incoming.forEach(function(block) {
			if (block && block.type === 'list' && listBlock &&
					String(block._numId) === String(listBlock._numId)) {
				listBlock.items.push.apply(listBlock.items, block.items || []);
				return;
			}
			listBlock = null;
			blocks.push(block);
		});
	}
	for (var i = 0; i < nodes.length; i++) {
		var child = nodes[i];
		var name = child.name;
		if (name === 'p') {
			var events = await officeDocxImpParagraph(child, ctx, inHeader, depth);
			for (var e = 0; e < events.length; e++) {
				var event = events[e];
				if (event.listItem) {
					if (!listBlock || String(listBlock._numId) !== String(event.numId)) {
						listBlock = {
							type: 'list', ordered: !!event.ordered,
							items: [], _numId: event.numId
						};
						blocks.push(listBlock);
					}
					listBlock.items.push({ level: event.level, runs: event.runs });
				}
				else if (event.blocks) {
					pushBlocks(event.blocks);
				}
				else if (event.block) {
					resetList();
					blocks.push(event.block);
				}
			}
			continue;
		}
		if (name === 'tbl') {
			resetList();
			if (inHeader) {
				officeDocxImpInc(ctx.dropped, 'tables');
				blocks.push({
					type: 'placeholder', kind: 'table',
					text: '[Table dropped in header or footer]'
				});
			}
			else {
				blocks.push(await officeDocxImpTable(child, ctx, depth));
			}
			continue;
		}
		if (name === 'sectPr') {
			resetList();
			if (child !== ctx.finalSectPr) {
				officeDocxImpInc(ctx.converted, 'sectionBreaks');
			}
			continue;
		}
		if (name === 'sdt') {
			resetList();
			var content = officeDocxChildByLocal(child, 'sdtContent');
			var innerNodes = content ? officeDocxElementChildren(content)
				: officeDocxElementChildren(child).filter(function(n) { return n.name !== 'sdtPr'; });
			pushBlocks(await officeDocxImpBlocksFromNodes(innerNodes, ctx, inHeader, depth + 1));
			continue;
		}
		if (name === 'txbxContent') {
			resetList();
			pushBlocks(await officeDocxImpBlocksFromNodes(
				officeDocxElementChildren(child), ctx, inHeader, depth + 1));
			continue;
		}
		if (name === 'AlternateContent') {
			resetList();
			var choice = officeDocxChildByLocal(child, 'Choice');
			if (choice) {
				pushBlocks(await officeDocxImpBlocksFromNodes(
					officeDocxElementChildren(choice), ctx, inHeader, depth + 1));
			}
			continue;
		}
		if (name === 'ins') {
			officeDocxImpInc(ctx.converted, 'trackedChanges');
			pushBlocks(await officeDocxImpBlocksFromNodes(
				officeDocxElementChildren(child), ctx, inHeader, depth + 1));
			continue;
		}
		if (name === 'del') {
			officeDocxImpInc(ctx.converted, 'trackedChanges');
			resetList();
			continue;
		}
		// Transparent wrappers (SmartTag, customXml, hyperlink wrappers,
		// drawing fallbacks carrying a textbox, ...): splice block content,
		// ignore anything without paragraph/table descendants.
		var hasBlocks = officeDocxFindFirst(child, 'p') || officeDocxFindFirst(child, 'tbl') ||
			officeDocxFindFirst(child, 'txbxContent') ||
			officeDocxFindFirst(child, 'sdtContent');
		if (hasBlocks) {
			pushBlocks(await officeDocxImpBlocksFromNodes(
				officeDocxElementChildren(child), ctx, inHeader, depth + 1));
		}
	}
	return blocks;
}

function officeDocxImpScanCounts(roots, ctx) {
	var fonts = {};
	var themeColors = 0;
	roots.forEach(function(root) {
		if (!root) { return; }
		officeDocxFindAll(root, 'rFonts').forEach(function(node) {
			['ascii', 'hAnsi'].forEach(function(attrName) {
				var fontName = officeDocxAttr(node, attrName);
				if (fontName) { fonts[String(fontName)] = true; }
			});
		});
		officeDocxFindAll(root, 'color').forEach(function(node) {
			if (officeDocxAttr(node, 'themeColor') !== undefined) { themeColors++; }
		});
	});
	var fontCount = Object.keys(fonts).length;
	if (fontCount) { ctx.converted.fonts = fontCount; }
	if (themeColors) { ctx.converted.themeColors = themeColors; }
}

function officeDocxImpStripTempIds(blocks) {
	(blocks || []).forEach(function(block) {
		if (!block) { return; }
		if (block._numId !== undefined) { delete block._numId; }
		if (block.type === 'table' && Array.isArray(block.rows)) {
			block.rows.forEach(function(row) {
				(row || []).forEach(function(cell) {
					if (cell) { officeDocxImpStripTempIds(cell.blocks || []); }
				});
			});
		}
	});
}

function officeDocxImpAssignIds(blocks, counter) {
	(blocks || []).forEach(function(block) {
		if (!block) { return; }
		counter.n++;
		block.id = 'b' + counter.n;
		if (block.type === 'table' && Array.isArray(block.rows)) {
			block.rows.forEach(function(row) {
				(row || []).forEach(function(cell) {
					if (cell) { officeDocxImpAssignIds(cell.blocks || [], counter); }
				});
			});
		}
	});
}

async function officeDocxParseInner(zip, opts) {
	if (opts && opts.macro === true) {
		return { error: 'macro-enabled documents cannot be imported', refused: true };
	}
	if (!zip || (typeof zip.file !== 'function' && !zip.files)) {
		return { error: 'not a zip package', refused: true };
	}
	var caps = officeDocxZipCaps(zip);
	if (caps.error) { return { error: caps.error, refused: true }; }
	var largeMedia = caps.largeMedia || {};
	var largeMediaLower = {};
	Object.keys(largeMedia).forEach(function(path) {
		largeMediaLower[path.toLowerCase()] = true;
	});
	var entryNames = {};
	(caps.entries || []).forEach(function(entry) { entryNames[entry.name] = true; });

	var ctx = {
		zip: zip,
		styles: {},
		numbering: {},
		rels: {},
		extMime: {},
		converted: {},
		dropped: {},
		cumImageBytes: 0,
		imageCache: {},
		largeMedia: largeMedia,
		largeMediaLower: largeMediaLower,
		finalSectPr: null,
		readCounted: {},
		fallbackTotal: 0
	};
	ctx.incConv = function(key) { officeDocxImpInc(ctx.converted, key); };
	ctx.incDrop = function(key) { officeDocxImpInc(ctx.dropped, key); };

	// [Content_Types].xml: macro gate + extension mime map.
	var contentTypesText = await officeDocxReadTextPart(
		ctx, '[Content_Types].xml', officeDocxMaxOtherXml);
	if (contentTypesText && /macroEnabled/.test(contentTypesText)) {
		return { error: 'macro-enabled documents cannot be imported', refused: true };
	}
	var contentTypes = officeDocxParseContentTypes(officeDocxTryParseXml(contentTypesText));
	for (var oi = 0; oi < contentTypes.overrides.length; oi++) {
		if (String(contentTypes.overrides[oi].contentType || '').indexOf('macroEnabled') >= 0) {
			return { error: 'macro-enabled documents cannot be imported', refused: true };
		}
	}
	ctx.extMime = contentTypes.extMime;

	// word/document.xml is required; a parse error refuses the document.
	if (!officeDocxZipFile(zip, 'word/document.xml')) {
		return { error: 'missing word/document.xml', refused: true };
	}
	var documentText = await officeDocxReadTextPart(
		ctx, 'word/document.xml', officeDocxMaxDocumentXml);
	if (documentText === null) {
		return { error: 'missing word/document.xml', refused: true };
	}
	var docRoot = null;
	try { docRoot = officeDocxXmlParse(documentText); }
	catch (parseErr) {
		return { error: 'malformed document.xml: ' + (parseErr && parseErr.message), refused: true };
	}
	var body = officeDocxChildByLocal(docRoot, 'body');
	if (!body) {
		return { error: 'missing document body', refused: true };
	}

	var stylesRoot = officeDocxTryParseXml(await officeDocxReadTextPart(
		ctx, 'word/styles.xml', officeDocxMaxOtherXml));
	ctx.styles = officeDocxParseStyles(stylesRoot);
	var numberingRoot = officeDocxTryParseXml(await officeDocxReadTextPart(
		ctx, 'word/numbering.xml', officeDocxMaxOtherXml));
	ctx.numbering = officeDocxParseNumbering(numberingRoot).nums;
	var relsRoot = officeDocxTryParseXml(await officeDocxReadTextPart(
		ctx, 'word/_rels/document.xml.rels', officeDocxMaxOtherXml));
	ctx.rels = officeDocxParseRels(relsRoot);

	// Page from the final body sectPr.
	var page = {
		wMm: 216, hMm: 279,
		marginMm: { t: 25, r: 20, b: 25, l: 20 },
		header: [], footer: []
	};
	var sectPrs = officeDocxChildrenByLocal(body, 'sectPr');
	var finalSectPr = sectPrs.length ? sectPrs[sectPrs.length - 1] : null;
	ctx.finalSectPr = finalSectPr;
	var headerRelId = null;
	var footerRelId = null;
	var sawHeaderRef = false;
	var sawFooterRef = false;
	if (finalSectPr) {
		var pgSz = officeDocxChildByLocal(finalSectPr, 'pgSz');
		if (pgSz) {
			var pgW = Number(officeDocxAttr(pgSz, 'w'));
			var pgH = Number(officeDocxAttr(pgSz, 'h'));
			if (isFinite(pgW) && pgW > 0) { page.wMm = officeDocxTwipsToMm(pgW); }
			if (isFinite(pgH) && pgH > 0) { page.hMm = officeDocxTwipsToMm(pgH); }
			if (String(officeDocxAttr(pgSz, 'orient') || '').toLowerCase() === 'landscape') {
				page.orient = 'landscape';
			}
		}
		var pgMar = officeDocxChildByLocal(finalSectPr, 'pgMar');
		if (pgMar) {
			var marginMap = { t: 'top', r: 'right', b: 'bottom', l: 'left' };
			Object.keys(marginMap).forEach(function(shortKey) {
				var value = Number(officeDocxAttr(pgMar, marginMap[shortKey]));
				if (isFinite(value) && value >= 0) {
					page.marginMm[shortKey] = officeDocxTwipsToMm(value);
				}
			});
		}
		var colsNode = officeDocxChildByLocal(finalSectPr, 'cols');
		if (colsNode) {
			var colCount = parseInt(officeDocxAttr(colsNode, 'num'), 10);
			if (isFinite(colCount) && colCount > 1) {
				// A multi-column section keeps its count (docs/office-roadmap.md
				// §4.2, §6.3): the page renders in columns and exports w:cols back.
				page.columns = Math.min(colCount, 6);
				officeDocxImpInc(ctx.converted, 'columns');
			}
		}
		officeDocxChildrenByLocal(finalSectPr, 'headerReference').forEach(function(refNode) {
			sawHeaderRef = true;
			var refType = String(officeDocxAttr(refNode, 'type') || 'default').toLowerCase();
			if (refType === 'default') {
				if (!headerRelId) { headerRelId = officeDocxAttr(refNode, 'id') || null; }
			}
			else { officeDocxImpInc(ctx.converted, 'headerFooterRefs'); }
		});
		officeDocxChildrenByLocal(finalSectPr, 'footerReference').forEach(function(refNode) {
			sawFooterRef = true;
			var refType = String(officeDocxAttr(refNode, 'type') || 'default').toLowerCase();
			if (refType === 'default') {
				if (!footerRelId) { footerRelId = officeDocxAttr(refNode, 'id') || null; }
			}
			else { officeDocxImpInc(ctx.converted, 'headerFooterRefs'); }
		});
	}
	function fallbackRelId(kind) {
		var ids = Object.keys(ctx.rels).filter(function(id) {
			return String(ctx.rels[id].type || '').toLowerCase().slice(-(kind.length + 1)) ===
				'/' + kind;
		});
		ids.sort();
		return ids.length ? ids[0] : null;
	}
	if (!headerRelId && !sawHeaderRef) { headerRelId = fallbackRelId('header'); }
	if (!footerRelId && !sawFooterRef) { footerRelId = fallbackRelId('footer'); }
	function relPartPath(relId) {
		var rel = relId ? ctx.rels[relId] : null;
		if (!rel || !rel.target) { return null; }
		if (rel.targetMode === 'External' || /^[a-z][a-z0-9+.-]*:/i.test(rel.target)) {
			return null;
		}
		return officeDocxResolveTarget('word/', rel.target);
	}
	var headerRoot = null;
	var headerPath = relPartPath(headerRelId);
	if (headerPath) {
		headerRoot = officeDocxTryParseXml(await officeDocxReadTextPart(
			ctx, headerPath, officeDocxMaxOtherXml));
	}
	var footerRoot = null;
	var footerPath = relPartPath(footerRelId);
	if (footerPath) {
		footerRoot = officeDocxTryParseXml(await officeDocxReadTextPart(
			ctx, footerPath, officeDocxMaxOtherXml));
	}

	officeDocxImpScanCounts([docRoot, headerRoot, footerRoot], ctx);

	var blocks = await officeDocxImpBlocksFromNodes(
		officeDocxElementChildren(body), ctx, false, 0);
	var headerBlocks = headerRoot ? await officeDocxImpBlocksFromNodes(
		officeDocxElementChildren(headerRoot), ctx, true, 0) : [];
	var footerBlocks = footerRoot ? await officeDocxImpBlocksFromNodes(
		officeDocxElementChildren(footerRoot), ctx, true, 0) : [];
	page.header = headerBlocks;
	page.footer = footerBlocks;

	// Comments and footnotes (markers in the body are ignored).
	var notes = [];
	var commentsRoot = entryNames['word/comments.xml'] || officeDocxZipFile(zip, 'word/comments.xml')
		? officeDocxTryParseXml(await officeDocxReadTextPart(
			ctx, 'word/comments.xml', officeDocxMaxOtherXml)) : null;
	if (commentsRoot) {
		officeDocxFindAll(commentsRoot, 'comment').forEach(function(node, index) {
			var commentId = officeDocxAttr(node, 'id');
			var text = officeDocxFindAll(node, 't').map(function(tNode) {
				return officeDocxTextContent(tNode);
			}).join('');
			notes.push({
				id: 'c' + (commentId !== undefined ? commentId : index),
				kind: 'comment',
				author: officeDocxAttr(node, 'author') || '',
				text: text
			});
		});
	}
	var footnotesRoot = entryNames['word/footnotes.xml'] || officeDocxZipFile(zip, 'word/footnotes.xml')
		? officeDocxTryParseXml(await officeDocxReadTextPart(
			ctx, 'word/footnotes.xml', officeDocxMaxOtherXml)) : null;
	if (footnotesRoot) {
		officeDocxFindAll(footnotesRoot, 'footnote').forEach(function(node, index) {
			var fnType = String(officeDocxAttr(node, 'type') || '').toLowerCase();
			if (fnType === 'separator' || fnType === 'continuationseparator' ||
					fnType === 'continuationnotice') {
				return;
			}
			var fnId = officeDocxAttr(node, 'id');
			var text = officeDocxFindAll(node, 't').map(function(tNode) {
				return officeDocxTextContent(tNode);
			}).join('');
			notes.push({
				id: 'f' + (fnId !== undefined ? fnId : index),
				kind: 'footnote',
				author: officeDocxAttr(node, 'author') || '',
				text: text
			});
		});
	}

	officeDocxImpStripTempIds(blocks);
	officeDocxImpStripTempIds(page.header);
	officeDocxImpStripTempIds(page.footer);
	var idCounter = { n: 0 };
	officeDocxImpAssignIds(blocks, idCounter);
	officeDocxImpAssignIds(page.header, idCounter);
	officeDocxImpAssignIds(page.footer, idCounter);

	var model = {
		schema: 1,
		page: page,
		notes: notes,
		importReport: {
			converted: officeDocxImpPrune(ctx.converted),
			dropped: officeDocxImpPrune(ctx.dropped)
		},
		blocks: blocks
	};
	return { model: model };
}

async function officeDocxParse(zip, opts) {
	try {
		return await officeDocxParseInner(zip, opts || {});
	}
	catch (e) {
		if (e && e.refused) { return { error: e.message || 'the document was refused', refused: true }; }
		return {
			error: 'the document could not be read: ' + ((e && e.message) || e),
			refused: true
		};
	}
}

// ------------------------------------------------------------------ export

function officeDocxNormPage(pageIn) {
	var page = pageIn && typeof pageIn === 'object' ? pageIn : {};
	var marginsIn = page.marginMm && typeof page.marginMm === 'object' ? page.marginMm : {};
	function positiveMm(value, fallback) {
		var n = Number(value);
		return isFinite(n) && n > 0 ? n : fallback;
	}
	function marginMm(value, fallback) {
		var n = Number(value);
		return isFinite(n) && n >= 0 ? n : fallback;
	}
	var normalized = {
		wMm: positiveMm(page.wMm, 216),
		hMm: positiveMm(page.hMm, 279),
		marginMm: {
			t: marginMm(marginsIn.t, 25),
			r: marginMm(marginsIn.r, 20),
			b: marginMm(marginsIn.b, 25),
			l: marginMm(marginsIn.l, 20)
		}
	};
	if (String(page.orient || '').toLowerCase() === 'landscape') {
		normalized.orient = 'landscape';
	}
	var columns = parseInt(page.columns, 10);
	if (isFinite(columns) && columns > 1) {
		normalized.columns = Math.min(columns, 6);
	}
	if (normalized.marginMm.l + normalized.marginMm.r >= normalized.wMm) {
		normalized.marginMm.l = 20;
		normalized.marginMm.r = 20;
	}
	return normalized;
}

function officeDocxScanBlocks(blocks, visit) {
	if (!Array.isArray(blocks)) { return; }
	blocks.forEach(function(block) {
		if (!block || typeof block !== 'object') { return; }
		visit(block);
		if (block.type === 'table' && Array.isArray(block.rows)) {
			block.rows.forEach(function(row) {
				(row || []).forEach(function(cell) {
					if (cell) { officeDocxScanBlocks(cell.blocks || [], visit); }
				});
			});
		}
	});
}

function officeDocxExpRunXml(run, ctx) {
	if (!run || typeof run !== 'object') { return ''; }
	var rawText = run.t === undefined || run.t === null ? '' : String(run.t);
	var rPrInner = '';
	if (run.b) { rPrInner += '<w:b/><w:bCs/>'; }
	if (run.i) { rPrInner += '<w:i/><w:iCs/>'; }
	if (run.s) { rPrInner += '<w:strike/>'; }
	if (run.sup) { rPrInner += '<w:vertAlign w:val="superscript"/>'; }
	else if (run.sub) { rPrInner += '<w:vertAlign w:val="subscript"/>'; }
	if (run.u) { rPrInner += '<w:u w:val="single"/>'; }
	var rPr = rPrInner ? '<w:rPr>' + rPrInner + '</w:rPr>' : '';
	var tokens = rawText.split(/(\r\n|\r|\n|\t)/);
	var inner = '';
	tokens.forEach(function(token) {
		if (token === '\t') { inner += '<w:tab/>'; return; }
		if (token === '\n' || token === '\r' || token === '\r\n') { inner += '<w:br/>'; return; }
		if (!token) { return; }
		var segment = officeDocxStripInvalidXml(token);
		if (!segment) { return; }
		var preserve = /^\s|\s$|  /.test(segment);
		inner += '<w:t' + (preserve ? ' xml:space="preserve"' : '') + '>' +
			officeDocxEscapeXmlText(segment) + '</w:t>';
	});
	if (!inner) { return ''; }
	var runXml = '<w:r>' + rPr + inner + '</w:r>';
	var link = typeof run.link === 'string' ? run.link : '';
	if (!link) { return runXml; }
	if (link.charAt(0) === '#') {
		var anchor = officeDocxStripInvalidXml(link.slice(1));
		if (anchor) {
			return '<w:hyperlink w:anchor="' + officeDocxEscapeXmlAttr(anchor) + '">' +
				runXml + '</w:hyperlink>';
		}
		ctx.report.linksFlattened++;
		return runXml;
	}
	if (/^(https?:|mailto:)/i.test(link)) {
		var relId = ctx.addRel(officeDocxRNs + '/hyperlink', link, 'External');
		return '<w:hyperlink r:id="' + relId + '">' + runXml + '</w:hyperlink>';
	}
	ctx.report.linksFlattened++;
	return runXml;
}

function officeDocxExpParaXml(block, ctx, numPr) {
	var type = block && block.type ? String(block.type) : 'p';
	var styleId = '';
	if (/^h[1-6]$/.test(type)) { styleId = 'Heading' + type.charAt(1); }
	else if (type === 'quote') { styleId = 'Quote'; }
	else if (type === 'code') { styleId = 'Code'; }
	else if (type === 'p') {
		var wanted = typeof block.style === 'string' ? block.style : '';
		if (/^[A-Za-z0-9_-]+$/.test(wanted)) { styleId = wanted; }
	}
	var pPrInner = '';
	if (styleId) { pPrInner += '<w:pStyle w:val="' + officeDocxEscapeXmlAttr(styleId) + '"/>'; }
	if (numPr) {
		pPrInner += '<w:numPr><w:ilvl w:val="' + numPr.ilvl + '"/>' +
			'<w:numId w:val="' + numPr.numId + '"/></w:numPr>';
	}
	var align = block && typeof block.align === 'string' ? block.align.toLowerCase() : '';
	if (align === 'left' || align === 'center' || align === 'right' || align === 'both') {
		pPrInner += '<w:jc w:val="' + align + '"/>';
	}
	var runsXml = '';
	var runs = block && Array.isArray(block.runs) ? block.runs : [];
	runs.forEach(function(run) {
		if (typeof run === 'string') { run = { t: run }; }
		runsXml += officeDocxExpRunXml(run, ctx);
	});
	return '<w:p>' + (pPrInner ? '<w:pPr>' + pPrInner + '</w:pPr>' : '') + runsXml + '</w:p>';
}

function officeDocxExpImageParaXml(block, ctx) {
	function droppedParagraph() {
		ctx.report.imagesDropped++;
		return officeDocxExpParaXml(
			{ type: 'p', runs: [{ t: '[Image dropped on export]' }] }, ctx, null);
	}
	var src = block && typeof block.src === 'string' ? block.src : '';
	if (!src) { return droppedParagraph(); }
	var decoded = officeDocxDecodeDataUrl(src);
	if (!decoded) { return droppedParagraph(); }
	var mime = decoded.mime || '';
	// The vendored core cannot carry WebP (nor EMF/WMF/SVG/TIFF): drop loudly.
	var ext = officeDocxExtByMime[mime];
	if (!ext) { return droppedParagraph(); }
	var entry = ctx.imageBySrc[src];
	if (!entry) {
		ctx.mediaCounter++;
		var mediaPath = 'word/media/image' + ctx.mediaCounter + '.' + ext;
		var relId = ctx.addRel(officeDocxRNs + '/image', 'media/image' + ctx.mediaCounter + '.' + ext, null);
		entry = {
			path: mediaPath, ext: ext, relId: relId, bytes: decoded.bytes
		};
		ctx.imageBySrc[src] = entry;
		ctx.mediaList.push(entry);
		ctx.mediaExts[ext] = true;
	}
	ctx.hasImages = true;
	var dims = officeDocxImageDims(decoded.bytes);
	var pxW = dims && dims.w > 0 ? dims.w : 576;
	var pxH = dims && dims.h > 0 ? dims.h : 384;
	var cx = Math.round(pxW * 9525);
	var cy = Math.round(pxH * 9525);
	// 1 mm = 36000 EMU (914400 EMU/inch / 25.4); the brief's mm*3600 is a
	// factor-of-ten slip, so the cap uses the real conversion.
	var maxCx = Math.round(ctx.textWidthMm * 36000);
	if (cx > maxCx && cx > 0) {
		cy = Math.max(1, Math.round(cy * maxCx / cx));
		cx = maxCx;
	}
	ctx.picCounter++;
	var alt = block && typeof block.alt === 'string' ? officeDocxStripInvalidXml(block.alt) : '';
	var filename = 'image' + ctx.mediaCounter + '.' + ext;
	// Prefer this emission's own index in the name when deduped.
	var mediaName = officeDocxBaseName(entry.path);
	var nameAttr = alt || mediaName || filename;
	var descrAttr = alt || nameAttr;
	var align = block && typeof block.align === 'string' ? block.align.toLowerCase() : '';
	var alignPr = (align === 'left' || align === 'center' || align === 'right')
		? '<w:pPr><w:jc w:val="' + align + '"/></w:pPr>' : '';
	var drawing = '<w:p>' + alignPr + '<w:r><w:drawing><wp:inline>' +
		'<wp:extent cx="' + cx + '" cy="' + cy + '"/>' +
		'<wp:docPr id="' + ctx.picCounter + '" name="' + officeDocxEscapeXmlAttr(nameAttr) +
			'" descr="' + officeDocxEscapeXmlAttr(descrAttr) + '"/>' +
		'<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">' +
		'<pic:pic><pic:nvPicPr>' +
		'<pic:cNvPr id="' + ctx.picCounter + '" name="' + officeDocxEscapeXmlAttr(nameAttr) +
			'" descr="' + officeDocxEscapeXmlAttr(descrAttr) + '"/>' +
		'<pic:cPicLocks noChangeAspect="1"/></pic:nvPicPr>' +
		'<pic:blipFill><a:blip r:embed="' + entry.relId + '"/>' +
		'<a:stretch><a:fillRect/></a:stretch></pic:blipFill>' +
		'<pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="' + cx + '" cy="' + cy + '"/></a:xfrm>' +
		'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>' +
		'</pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>';
	return drawing;
}

function officeDocxExpTableXml(block, ctx) {
	var rowsIn = Array.isArray(block.rows) ? block.rows : [];
	var nCols = 0;
	rowsIn.forEach(function(row) {
		if (Array.isArray(row) && row.length > nCols) { nCols = row.length; }
	});
	if (!nCols) { nCols = 1; }
	var normalised = false;
	var colsIn = Array.isArray(block.cols) ? block.cols : null;
	var colsMm = [];
	var colsUsable = !!(colsIn && colsIn.length === nCols);
	if (colsUsable) {
		for (var ci = 0; ci < nCols; ci++) {
			var colValue = Number(colsIn[ci]);
			if (!isFinite(colValue) || colValue <= 0) { colsUsable = false; break; }
			colsMm.push(colValue);
		}
	}
	if (!colsUsable) {
		normalised = true;
		colsMm = [];
		for (var ei = 0; ei < nCols; ei++) { colsMm.push(ctx.textWidthMm / nCols); }
	}
	else {
		var sumMm = 0;
		colsMm.forEach(function(value) { sumMm += value; });
		if (Math.abs(officeDocxRound1(sumMm) - officeDocxRound1(ctx.textWidthMm)) > 0.05) {
			normalised = true;
		}
	}
	rowsIn.forEach(function(row) {
		if (Array.isArray(row) && row.length < nCols) { normalised = true; }
	});
	if (normalised) { ctx.report.tablesNormalized++; }

	var textWidthDxa = officeDocxMmToDxa(ctx.textWidthMm);
	var colsDxa = colsMm.map(function(colMm) { return officeDocxMmToDxa(colMm); });
	var sumDxa = 0;
	colsDxa.forEach(function(value) { sumDxa += value; });
	var lastIndex = colsDxa.length - 1;
	if (lastIndex >= 0) {
		var adjustedLast = colsDxa[lastIndex] + (textWidthDxa - sumDxa);
		if (adjustedLast > 0) {
			colsDxa[lastIndex] = adjustedLast;
		}
		else {
			var base = Math.floor(textWidthDxa / colsDxa.length);
			colsDxa = colsDxa.map(function() { return base; });
			colsDxa[lastIndex] = textWidthDxa - base * (colsDxa.length - 1);
		}
	}

	var borders = '<w:tblBorders>' +
		'<w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/>' +
		'<w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/>' +
		'<w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/>' +
		'<w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/>' +
		'<w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/>' +
		'<w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/>' +
		'</w:tblBorders>';
	var out = '<w:tbl><w:tblPr><w:tblW w:w="' + textWidthDxa + '" w:type="dxa"/>' +
		borders + '</w:tblPr><w:tblGrid>';
	colsDxa.forEach(function(dxa) {
		out += '<w:gridCol w:w="' + dxa + '"/>';
	});
	out += '</w:tblGrid>';
	var hasHeader = block.header === 1 || block.header === true;
	rowsIn.forEach(function(rowIn, rowIndex) {
		var row = Array.isArray(rowIn) ? rowIn : [];
		out += '<w:tr>';
		if (hasHeader && rowIndex === 0) {
			out += '<w:trPr><w:tblHeader w:val="true"/></w:trPr>';
		}
		for (var c = 0; c < nCols; c++) {
			var cell = c < row.length ? row[c] : null;
			var cellBlocks = [];
			var cellSpan = 1;
			var cellVmerge = '';
			var cellSlave = false;
			if (cell && typeof cell === 'object' && !Array.isArray(cell)) {
				var spanValue = parseInt(cell.span, 10);
				if (isFinite(spanValue) && spanValue > 1) {
					cellSpan = Math.min(spanValue, nCols - c);
				}
				if (cell.vmerge === 'restart' || cell.vmerge === 'continue') { cellVmerge = cell.vmerge; }
				if (cell.spanSlave === true) { cellSlave = true; }
			}
			if (cellSlave) { continue; }
			if (Array.isArray(cell)) { cellBlocks = cell; }
			else if (cell && Array.isArray(cell.blocks)) { cellBlocks = cell.blocks; }
			else if (cell && Array.isArray(cell.runs)) { cellBlocks = [{ type: 'p', runs: cell.runs }]; }
			else if (cell && typeof cell === 'object' && cell.type) { cellBlocks = [cell]; }
			var cellWidthDxa = 0;
			for (var wc = c; wc < c + cellSpan && wc < nCols; wc++) { cellWidthDxa += colsDxa[wc]; }
			out += '<w:tc><w:tcPr><w:tcW w:w="' + cellWidthDxa + '" w:type="dxa"/>';
			if (cellSpan > 1) { out += '<w:gridSpan w:val="' + cellSpan + '"/>'; }
			if (cellVmerge === 'restart') { out += '<w:vMerge w:val="restart"/>'; }
			else if (cellVmerge === 'continue') { out += '<w:vMerge/>'; }
			out += '</w:tcPr>';
			if (cellVmerge === 'continue' || !cellBlocks.length) {
				out += '<w:p><w:r><w:t xml:space="preserve"> </w:t></w:r></w:p>';
			}
			else {
				cellBlocks.forEach(function(cellBlock) {
					out += officeDocxExpBlockXml(cellBlock, ctx);
				});
			}
			out += '</w:tc>';
			c += cellSpan - 1;
		}
		out += '</w:tr>';
	});
	out += '</w:tbl>';
	return out;
}

function officeDocxExpBlockXml(block, ctx) {
	if (!block || typeof block !== 'object') { return '<w:p/>'; }
	var type = typeof block.type === 'string' ? block.type : 'p';
	if (type === 'p' || type === 'quote' || type === 'code' || /^h[1-6]$/.test(type)) {
		return officeDocxExpParaXml(block, ctx, null);
	}
	if (type === 'list') {
		ctx.numCounter++;
		var thisNumId = ctx.numCounter;
		ctx.numMap[thisNumId] = block.ordered ? 1 : 0;
		var out = '';
		var items = Array.isArray(block.items) ? block.items : [];
		items.forEach(function(item) {
			var level = 0;
			var itemRuns = [];
			if (typeof item === 'string') { itemRuns = [{ t: item }]; }
			else if (item && typeof item === 'object') {
				var lvlValue = parseInt(item.level, 10);
				if (isFinite(lvlValue)) { level = lvlValue; }
				if (level < 0) { level = 0; }
				if (level > 8) { level = 8; }
				itemRuns = Array.isArray(item.runs) ? item.runs : [];
			}
			out += officeDocxExpParaXml(
				{ type: 'p', runs: itemRuns }, ctx, { ilvl: level, numId: thisNumId });
		});
		return out;
	}
	if (type === 'break') {
		return '<w:p><w:r><w:br w:type="page"/></w:r></w:p>';
	}
	if (type === 'placeholder') {
		var text = typeof block.text === 'string' ? block.text : '';
		return officeDocxExpParaXml({ type: 'p', runs: text ? [{ t: text }] : [] }, ctx, null);
	}
	if (type === 'image') {
		return officeDocxExpImageParaXml(block, ctx);
	}
	if (type === 'table') {
		return officeDocxExpTableXml(block, ctx);
	}
	if (Array.isArray(block.runs)) {
		return officeDocxExpParaXml({ type: 'p', runs: block.runs, style: block.style, align: block.align }, ctx, null);
	}
	if (typeof block.text === 'string' && block.text) {
		return officeDocxExpParaXml({ type: 'p', runs: [{ t: block.text }] }, ctx, null);
	}
	return '<w:p/>';
}

function officeDocxExpBlocksXml(blocks, ctx) {
	var out = '';
	if (!Array.isArray(blocks)) { return out; }
	blocks.forEach(function(block) {
		out += officeDocxExpBlockXml(block, ctx);
	});
	return out;
}

function officeDocxExpSectPrXml(ctx) {
	var page = ctx.page;
	var out = '<w:sectPr>';
	if (ctx.headerRelId) {
		out += '<w:headerReference w:type="default" r:id="' + ctx.headerRelId + '"/>';
	}
	if (ctx.footerRelId) {
		out += '<w:footerReference w:type="default" r:id="' + ctx.footerRelId + '"/>';
	}
	out += '<w:pgSz w:w="' + officeDocxMmToDxa(page.wMm) + '" w:h="' +
		officeDocxMmToDxa(page.hMm) + '"' +
		(page.orient === 'landscape' ? ' w:orient="landscape"' : '') + '/>';
	out += '<w:pgMar w:top="' + officeDocxMmToDxa(page.marginMm.t) +
		'" w:right="' + officeDocxMmToDxa(page.marginMm.r) +
		'" w:bottom="' + officeDocxMmToDxa(page.marginMm.b) +
		'" w:left="' + officeDocxMmToDxa(page.marginMm.l) +
		'" w:header="720" w:footer="720" w:gutter="0"/>';
	var pageCols = parseInt(page.columns, 10);
	if (isFinite(pageCols) && pageCols > 1) {
		out += '<w:cols w:num="' + Math.min(pageCols, 6) + '"/>';
	}
	out += '</w:sectPr>';
	return out;
}

function officeDocxStylesXml() {
	var headings = '';
	var sizes = [32, 28, 26, 24, 22, 22];
	for (var i = 0; i < 6; i++) {
		var lvl = i + 1;
		headings += '<w:style w:type="paragraph" w:styleId="Heading' + lvl + '">' +
			'<w:name w:val="heading ' + lvl + '"/>' +
			'<w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:keepNext/>' +
			'<w:uiPriority w:val="' + (9 + i) + '"/><w:qFormat/>' +
			'<w:pPr><w:outlineLvl w:val="' + i + '"/></w:pPr>' +
			'<w:rPr>' + (lvl <= 3 ? '<w:b/><w:bCs/>' : '') +
			'<w:sz w:val="' + sizes[i] + '"/><w:szCs w:val="' + sizes[i] + '"/></w:rPr>' +
			'</w:style>';
	}
	return officeDocxXmlDecl +
		'<w:styles xmlns:w="' + officeDocxWNs + '">' +
		'<w:docDefaults><w:rPrDefault><w:rPr>' +
		'<w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr></w:rPrDefault></w:docDefaults>' +
		'<w:style w:type="paragraph" w:default="1" w:styleId="Normal">' +
		'<w:name w:val="Normal"/><w:qFormat/>' +
		'<w:rPr><w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr></w:style>' +
		'<w:style w:type="paragraph" w:styleId="Title">' +
		'<w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>' +
		'<w:uiPriority w:val="10"/><w:qFormat/>' +
		'<w:rPr><w:b/><w:bCs/><w:sz w:val="56"/><w:szCs w:val="56"/></w:rPr></w:style>' +
		headings +
		'<w:style w:type="paragraph" w:styleId="Quote">' +
		'<w:name w:val="Quote"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>' +
		'<w:uiPriority w:val="29"/><w:qFormat/>' +
		'<w:pPr><w:ind w:left="720" w:right="720"/></w:pPr></w:style>' +
		'<w:style w:type="paragraph" w:styleId="Code">' +
		'<w:name w:val="Code"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>' +
		'<w:rPr><w:rFonts w:ascii="Consolas" w:hAnsi="Consolas" w:cs="Consolas"/>' +
		'<w:sz w:val="20"/><w:szCs w:val="20"/></w:rPr></w:style>' +
		'</w:styles>';
}

function officeDocxNumberingXml(ctx) {
	function levelsXml(fmt, textForLevel) {
		var out = '';
		for (var i = 0; i < 9; i++) {
			out += '<w:lvl w:ilvl="' + i + '">' +
				'<w:start w:val="1"/>' +
				'<w:numFmt w:val="' + fmt + '"/>' +
				'<w:lvlText w:val="' + officeDocxEscapeXmlAttr(textForLevel(i)) + '"/>' +
				'<w:lvlJc w:val="left"/>' +
				'<w:pPr><w:ind w:left="' + (360 * (i + 1)) + '" w:hanging="360"/></w:pPr>' +
				'</w:lvl>';
		}
		return out;
	}
	var out = officeDocxXmlDecl +
		'<w:numbering xmlns:w="' + officeDocxWNs + '">' +
		'<w:abstractNum w:abstractNumId="0">' +
		levelsXml('bullet', function() { return '•'; }) +
		'</w:abstractNum>' +
		'<w:abstractNum w:abstractNumId="1">' +
		levelsXml('decimal', function(level) { return '%' + (level + 1) + '.'; }) +
		'</w:abstractNum>';
	for (var numId = 1; numId <= ctx.numCounter; numId++) {
		out += '<w:num w:numId="' + numId + '">' +
			'<w:abstractNumId w:val="' + (ctx.numMap[numId] === 1 ? 1 : 0) + '"/>' +
			'</w:num>';
	}
	out += '</w:numbering>';
	return out;
}

function officeDocxContentTypesXml(ctx, hasNumbering, hasHeader, hasFooter, hasCore) {
	var out = officeDocxXmlDecl +
		'<Types xmlns="' + officeDocxCtNs + '">' +
		'<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
		'<Default Extension="xml" ContentType="application/xml"/>';
	Object.keys(ctx.mediaExts).sort().forEach(function(ext) {
		out += '<Default Extension="' + officeDocxEscapeXmlAttr(ext) +
			'" ContentType="' + officeDocxEscapeXmlAttr(officeDocxMimeByExt[ext] || 'application/octet-stream') + '"/>';
	});
	out += '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>' +
		'<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>';
	if (hasNumbering) {
		out += '<Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>';
	}
	if (hasHeader) {
		out += '<Override PartName="/word/header1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"/>';
	}
	if (hasFooter) {
		out += '<Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>';
	}
	if (hasCore) {
		out += '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>';
	}
	out += '</Types>';
	return out;
}

function officeDocxBuildPartsFull(modelIn, titleIn) {
	var model = modelIn && typeof modelIn === 'object' && !Array.isArray(modelIn) ? modelIn : {};
	var ctx = {
		report: { linksFlattened: 0, imagesDropped: 0, tablesNormalized: 0 },
		rels: [],
		relByKey: {},
		mediaList: [],
		mediaExts: {},
		imageBySrc: {},
		mediaCounter: 0,
		picCounter: 0,
		numCounter: 0,
		numMap: {},
		hasImages: false,
		headerRelId: null,
		footerRelId: null,
		page: officeDocxNormPage(model.page)
	};
	ctx.addRel = function(type, target, mode) {
		var key = type + '|' + target + '|' + (mode || '');
		if (ctx.relByKey[key]) { return ctx.relByKey[key]; }
		var id = 'rId' + (ctx.rels.length + 1);
		ctx.rels.push({ id: id, type: type, target: target, targetMode: mode || '' });
		ctx.relByKey[key] = id;
		return id;
	};
	ctx.textWidthMm = ctx.page.wMm - ctx.page.marginMm.l - ctx.page.marginMm.r;
	if (!(ctx.textWidthMm > 0)) { ctx.textWidthMm = 176; }

	var bodyBlocks = Array.isArray(model.blocks) ? model.blocks : [];
	var headerBlocks = model.page && Array.isArray(model.page.header) ? model.page.header : [];
	var footerBlocks = model.page && Array.isArray(model.page.footer) ? model.page.footer : [];

	ctx.addRel(officeDocxRNs + '/styles', 'styles.xml', null);
	var anyList = false;
	[bodyBlocks, headerBlocks, footerBlocks].forEach(function(set) {
		officeDocxScanBlocks(set, function(block) {
			if (block.type === 'list') { anyList = true; }
		});
	});
	if (anyList) { ctx.addRel(officeDocxRNs + '/numbering', 'numbering.xml', null); }
	if (headerBlocks.length) {
		ctx.headerRelId = ctx.addRel(officeDocxRNs + '/header', 'header1.xml', null);
	}
	if (footerBlocks.length) {
		ctx.footerRelId = ctx.addRel(officeDocxRNs + '/footer', 'footer1.xml', null);
	}

	var bodyXml = officeDocxExpBlocksXml(bodyBlocks, ctx);
	var bodyHasImages = ctx.hasImages;
	if (!bodyXml) { bodyXml = '<w:p/>'; }
	var headerXml = '';
	if (headerBlocks.length) {
		headerXml = officeDocxExpBlocksXml(headerBlocks, ctx) || '<w:p/>';
	}
	var footerXml = '';
	if (footerBlocks.length) {
		footerXml = officeDocxExpBlocksXml(footerBlocks, ctx) || '<w:p/>';
	}

	var docNamespaces = '<w:document xmlns:w="' + officeDocxWNs + '" xmlns:r="' + officeDocxRNs + '"' +
		(bodyHasImages
			? ' xmlns:wp="' + officeDocxWpNs + '" xmlns:a="' + officeDocxANs +
				'" xmlns:pic="' + officeDocxPicNs + '"'
			: '') + '>';
	var documentXml = officeDocxXmlDecl + docNamespaces +
		'<w:body>' + bodyXml + officeDocxExpSectPrXml(ctx) + '</w:body></w:document>';

	var hasNumbering = ctx.numCounter > 0;
	var hasHeader = headerBlocks.length > 0;
	var hasFooter = footerBlocks.length > 0;
	var titleText = officeDocxStripInvalidXml(
		titleIn === null || titleIn === undefined ? '' : String(titleIn));
	var hasCore = !!titleText.trim();

	var relsXml = officeDocxXmlDecl + '<Relationships xmlns="' + officeDocxRelNs + '">';
	ctx.rels.forEach(function(rel) {
		relsXml += '<Relationship Id="' + rel.id + '" Type="' +
			officeDocxEscapeXmlAttr(rel.type) + '" Target="' +
			officeDocxEscapeXmlAttr(rel.target) + '"' +
			(rel.targetMode ? ' TargetMode="' + officeDocxEscapeXmlAttr(rel.targetMode) + '"' : '') +
			'/>';
	});
	relsXml += '</Relationships>';

	var packageRelsXml = officeDocxXmlDecl + '<Relationships xmlns="' + officeDocxRelNs + '">' +
		'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>' +
		(hasCore
			? '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>'
			: '') +
		'</Relationships>';

	var parts = {};
	parts['[Content_Types].xml'] = officeDocxContentTypesXml(
		ctx, hasNumbering, hasHeader, hasFooter, hasCore);
	parts['_rels/.rels'] = packageRelsXml;
	parts['word/document.xml'] = documentXml;
	parts['word/styles.xml'] = officeDocxStylesXml();
	if (hasNumbering) { parts['word/numbering.xml'] = officeDocxNumberingXml(ctx); }
	parts['word/_rels/document.xml.rels'] = relsXml;
	if (hasHeader) {
		parts['word/header1.xml'] = officeDocxXmlDecl +
			'<w:hdr xmlns:w="' + officeDocxWNs + '" xmlns:r="' + officeDocxRNs +
			'" xmlns:wp="' + officeDocxWpNs + '" xmlns:a="' + officeDocxANs +
			'" xmlns:pic="' + officeDocxPicNs + '">' + headerXml + '</w:hdr>';
	}
	if (hasFooter) {
		parts['word/footer1.xml'] = officeDocxXmlDecl +
			'<w:ftr xmlns:w="' + officeDocxWNs + '" xmlns:r="' + officeDocxRNs +
			'" xmlns:wp="' + officeDocxWpNs + '" xmlns:a="' + officeDocxANs +
			'" xmlns:pic="' + officeDocxPicNs + '">' + footerXml + '</w:ftr>';
	}
	ctx.mediaList.forEach(function(entry) {
		parts[entry.path] = entry.bytes;
	});
	if (hasCore) {
		parts['docProps/core.xml'] = officeDocxXmlDecl +
			'<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" ' +
			'xmlns:dc="http://purl.org/dc/elements/1.1/">' +
			'<dc:title>' + officeDocxEscapeXmlText(titleText) + '</dc:title>' +
			'</cp:coreProperties>';
	}
	return { parts: parts, report: ctx.report };
}

function officeDocxBuildParts(model, title) {
	return officeDocxBuildPartsFull(model, title).parts;
}

function officeDocxBuildBytes(model, title, JSZipLib, onDone) {
	var done = typeof onDone === 'function' ? onDone : function() {};
	var report = { linksFlattened: 0, imagesDropped: 0, tablesNormalized: 0 };
	try {
		var Lib = JSZipLib || (typeof JSZip !== 'undefined' ? JSZip : null);
		if (!Lib || typeof Lib !== 'function') { done(null, report); return; }
		var full = officeDocxBuildPartsFull(model, title);
		report = full.report;
		var zip = new Lib();
		Object.keys(full.parts).forEach(function(path) {
			var data = full.parts[path];
			// JSZip checks values against its own realm's typed arrays, so
			// a Uint8Array built in another realm (bare-vm tests) is
			// refused. Hand binary parts over as a latin1 string instead;
			// in the browser this is a no-op conversion either way.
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

// --- plain text / Markdown import and export (slice 2, job 00000342) -----
// Pure helpers: a .txt or .md string becomes a house writer model, and a
// writer model exports back as Markdown or plain text. No DOM, no network.
var officeTextMaxChars = 200000;

function officeTextInlineRuns(text, markdown) {
	var s = String(text == null ? '' : text);
	if (!markdown) { return s.length ? [{ t: s }] : []; }
	var runs = [];
	var buf = '';
	function flush(extra) {
		if (buf.length) {
			var r = { t: buf };
			if (extra) { Object.keys(extra).forEach(function(k) { r[k] = extra[k]; }); }
			runs.push(r);
			buf = '';
		}
	}
	if (!markdown) { return runs; }
	var i = 0;
	while (i < s.length) {
		var rest = s.slice(i);
		var m;
		if (rest.slice(0, 2) === '**' && (m = rest.slice(2).match(/^([\s\S]+?)\*\*/))) {
			flush(); runs.push({ t: m[1], b: true }); i += 2 + m[1].length + 2; continue;
		}
		if (rest.charAt(0) === '*' && rest.charAt(1) !== ' ' && (m = rest.slice(1).match(/^([^\n]+?)\*/))) {
			flush(); runs.push({ t: m[1], i: true }); i += 1 + m[1].length + 1; continue;
		}
		if (rest.charAt(0) === '`' && (m = rest.slice(1).match(/^([^\n`]+)`/))) {
			flush(); runs.push({ t: m[1], code: true }); i += 1 + m[1].length + 1; continue;
		}
		if (rest.charAt(0) === '[' && (m = rest.match(/^\[([^\]]+)\]\(([^)]+)\)/))) {
			flush(); runs.push({ t: m[1], link: m[2] }); i += m[0].length; continue;
		}
		buf += s.charAt(i); i += 1;
	}
	flush();
	return runs;
}

function officeTextParse(text, format) {
	var src = String(text == null ? '' : text).slice(0, officeTextMaxChars).replace(/\r\n?/g, '\n');
	var fmt = String(format || '').toLowerCase();
	var markdown = fmt === 'md' || fmt === 'markdown';
	if (fmt !== 'txt' && fmt !== 'text' && !markdown) {
		markdown = /^(#{1,6}\s|[-*+]\s|\d+[.)]\s|\*\*|\[[^\]]+\]\([^)]+\))/m.test(src);
	}
	var blocks = [];
	var list = null;
	var para = [];
	function endPara() {
		if (para.length) {
			blocks.push({ type: 'p', runs: officeTextInlineRuns(para.join(' '), markdown) });
			para = [];
		}
		list = null;
	}
	var lines = src.split('\n');
	for (var i = 0; i < lines.length; i++) {
		var line = lines[i];
		if (!line.trim()) { endPara(); continue; }
		if (markdown) {
			var h = line.match(/^(#{1,6})\s+(.*)$/);
			if (h) { endPara(); blocks.push({ type: 'h' + h[1].length, runs: officeTextInlineRuns(h[2].trim(), true) }); continue; }
			var ul = line.match(/^\s*[-*+]\s+(.*)$/);
			var ol = line.match(/^\s*\d+[.)]\s+(.*)$/);
			if (ul || ol) {
				var ordered = !!ol;
				var itemText = (ol || ul)[1];
				if (!list || list.ordered !== ordered) {
					if (para.length) { endPara(); }
					list = { type: 'list', ordered: ordered, items: [] };
					blocks.push(list);
				}
				list.items.push({ level: 0, runs: officeTextInlineRuns(itemText, true) });
				continue;
			}
		}
		if (list) { endPara(); }
		para.push(line.trim());
	}
	endPara();
	return { blocks: blocks };
}

function officeTextRunMarkdown(run) {
	var t = String(run && run.t != null ? run.t : '');
	if (!t) { return ''; }
	if (run.link) { return '[' + t + '](' + run.link + ')'; }
	if (run.code) { return '`' + t + '`'; }
	if (run.b && run.i) { return '***' + t + '***'; }
	if (run.b) { return '**' + t + '**'; }
	if (run.i) { return '*' + t + '*' ; }
	return t;
}

function officeTextExport(model, format) {
	var markdown = String(format || 'md').toLowerCase() !== 'txt';
	var blocks = (model && Array.isArray(model.blocks)) ? model.blocks : [];
	var out = [];
	blocks.forEach(function(block) {
		if (!block) { return; }
		var runs = Array.isArray(block.runs) ? block.runs : [];
		var textOf = function(list) {
			return list.map(function(r) {
				return markdown ? officeTextRunMarkdown(r) : String(r && r.t != null ? r.t : '');
			}).join('');
		};
		var t = String(block.type || 'p');
		if (/^h[1-6]$/.test(t)) {
			out.push((markdown ? Array(Number(t.charAt(1)) + 1).join('#') + ' ' : '') + textOf(runs));
		}
		else if (t === 'list' && Array.isArray(block.items)) {
			var lines = [];
			block.items.forEach(function(item, idx) {
				var itemText = textOf(Array.isArray(item.runs) ? item.runs : []);
				var pad = Array((item.level || 0) + 1).join('  ');
				lines.push(pad + (markdown ? (block.ordered ? (idx + 1) + '. ' : '- ') : '') + itemText);
			});
			out.push(lines.join('\n'));
		}
		else {
			out.push(textOf(runs));
		}
	});
	return out.join('\n\n') + (out.length ? '\n' : '');
}

if (typeof module !== 'undefined' && module && module.exports) {
	module.exports = {
		officeDocxParse: officeDocxParse,
		officeDocxBuildParts: officeDocxBuildParts,
		officeDocxBuildBytes: officeDocxBuildBytes,
		officeTextParse: officeTextParse,
		officeTextExport: officeTextExport
	};
}

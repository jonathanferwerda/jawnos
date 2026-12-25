function officeUnavailable(message) {
	officeStatus('');
	officePreviewBody().append($('<p class="office_unavailable"></p>').text(jawnosT(message)));
}

function officeLoadScript(src, ok, fail) {
	var script = document.createElement('script');
	script.src = src;
	script.async = true;
	script.onload = function() { ok(); };
	script.onerror = function() { fail(); };
	document.head.appendChild(script);
}

function officeEnsureWriter(ok, fail) {
	if (window.docx && window.JSZip) { ok(); return; }
	officeVendorWait.writer.push({ ok: ok, fail: fail });
	if (officeVendor.writer === 'loading') { return; }
	officeVendor.writer = 'loading';
	officeLoadScript('/js/office/vendor/jszip.min.js', function() {
		officeLoadScript('/js/office/vendor/docx-preview.min.js', function() {
			officeVendor.writer = 'ready';
			var wait = officeVendorWait.writer;
			officeVendorWait.writer = [];
			wait.forEach(function(entry) { entry.ok(); });
		}, function() {
			officeVendor.writer = '';
			var wait = officeVendorWait.writer;
			officeVendorWait.writer = [];
			wait.forEach(function(entry) { entry.fail(); });
		});
	}, function() {
		officeVendor.writer = '';
		var wait = officeVendorWait.writer;
		officeVendorWait.writer = [];
		wait.forEach(function(entry) { entry.fail(); });
	});
}

function officeEnsureZip(ok, fail) {
	if (window.JSZip) { ok(); return; }
	officeVendorWait.zip.push({ ok: ok, fail: fail });
	if (officeVendor.zip === 'loading') { return; }
	officeVendor.zip = 'loading';
	officeLoadScript('/js/office/vendor/jszip.min.js', function() {
		officeVendor.zip = 'ready';
		var wait = officeVendorWait.zip;
		officeVendorWait.zip = [];
		if (window.JSZip) { wait.forEach(function(entry) { entry.ok(); }); }
		else { wait.forEach(function(entry) { entry.fail(); }); }
	}, function() {
		officeVendor.zip = '';
		var wait = officeVendorWait.zip;
		officeVendorWait.zip = [];
		wait.forEach(function(entry) { entry.fail(); });
	});
}

function officeEnsureSheet(ok, fail) {
	if (window.XLSX) { ok(); return; }
	officeVendorWait.sheet.push({ ok: ok, fail: fail });
	if (officeVendor.sheet === 'loading') { return; }
	officeVendor.sheet = 'loading';
	officeLoadScript('/js/office/vendor/xlsx.full.min.js', function() {
		officeVendor.sheet = 'ready';
		var wait = officeVendorWait.sheet;
		officeVendorWait.sheet = [];
		wait.forEach(function(entry) { entry.ok(); });
	}, function() {
		officeVendor.sheet = '';
		var wait = officeVendorWait.sheet;
		officeVendorWait.sheet = [];
		wait.forEach(function(entry) { entry.fail(); });
	});
}

function officeEnsurePdf(ok, fail) {
	if (window.pdfjsLib) {
		window.pdfjsLib.GlobalWorkerOptions.workerSrc = '/js/office/vendor/pdf.worker.min.js';
		ok();
		return;
	}
	officeVendorWait.pdf.push({ ok: ok, fail: fail });
	if (officeVendor.pdf === 'loading') { return; }
	officeVendor.pdf = 'loading';
	officeLoadScript('/js/office/vendor/pdf.min.js', function() {
		officeVendor.pdf = 'ready';
		if (window.pdfjsLib) {
			window.pdfjsLib.GlobalWorkerOptions.workerSrc = '/js/office/vendor/pdf.worker.min.js';
		}
		var wait = officeVendorWait.pdf;
		officeVendorWait.pdf = [];
		wait.forEach(function(entry) { entry.ok(); });
	}, function() {
		officeVendor.pdf = '';
		var wait = officeVendorWait.pdf;
		officeVendorWait.pdf = [];
		wait.forEach(function(entry) { entry.fail(); });
	});
}

function officeEnsurePdfLib(ok, fail) {
	if (window.PDFLib) { ok(); return; }
	officeVendorWait.pdflib.push({ ok: ok, fail: fail });
	if (officeVendor.pdflib === 'loading') { return; }
	officeVendor.pdflib = 'loading';
	officeLoadScript('/js/office/vendor/pdf-lib.min.js', function() {
		officeVendor.pdflib = 'ready';
		var wait = officeVendorWait.pdflib;
		officeVendorWait.pdflib = [];
		if (window.PDFLib) { wait.forEach(function(entry) { entry.ok(); }); }
		else { wait.forEach(function(entry) { entry.fail(); }); }
	}, function() {
		officeVendor.pdflib = '';
		var wait = officeVendorWait.pdflib;
		officeVendorWait.pdflib = [];
		wait.forEach(function(entry) { entry.fail(); });
	});
}

function officeFetch(file, ok, fail) {
	var request = new XMLHttpRequest();
	var url = '/manager/office_app/file?file=' + encodeURIComponent(file) + '&timestamp=' + Date.now();
	var remote = (typeof officeRemoteUuid !== 'undefined' && officeRemoteUuid) ? String(officeRemoteUuid) : '';
	if (remote) { url += '&remote_uuid=' + encodeURIComponent(remote); }
	request.open('GET', url, true);
	request.responseType = 'arraybuffer';
	request.onload = function() {
		if (request.status === 200 && request.response) { ok(request.response); }
		else { fail(request.status); }
	};
	request.onerror = function() { fail(0); };
	request.send();
}

// Run the Office parse on the page's own shared heap (A4.9.5): the parsers and
// vendor libraries are already loaded here, so a first-party jawnjs page can
// parse off the page loop with jawnos.spawn instead of building a Web Worker.
// Keep the format branches in step with document_parse_worker.js.
function officeParseOnHeap(format, bytes, opts) {
	opts = opts || {};
	return new Promise(function(resolve) {
		var fail = function(error, refused) {
			var out = { error: String(error || 'parse failed') };
			if (refused) { out.refused = true; }
			resolve(out);
		};
		try {
			if (format === 'docx' || format === 'pptx') {
				if (typeof JSZip === 'undefined') { fail('the ZIP library is unavailable'); return; }
				if (format === 'docx' && typeof officeDocxParse !== 'function') { fail('the Word parser is unavailable'); return; }
				if (format === 'pptx' && typeof officePptxParse !== 'function') { fail('the presentation parser is unavailable'); return; }
				JSZip.loadAsync(bytes).then(function(zip) {
					return (format === 'docx') ? officeDocxParse(zip, opts) : officePptxParse(zip, opts);
				}).then(function(parsed) {
					if (!parsed || parsed.error || parsed.refused || !parsed.model) {
						fail((parsed && parsed.error) || 'parse failed', !!(parsed && parsed.refused));
						return;
					}
					resolve({ model: parsed.model });
				}, function(err) {
					fail((err && err.message) || 'parse failed');
				});
				return;
			}
			if (format === 'xlsx') {
				if (typeof XLSX === 'undefined' || typeof officeSheetXlsxModel !== 'function') {
					fail('the spreadsheet parser is unavailable');
					return;
				}
				var workbook = XLSX.read(new Uint8Array(bytes), { type: 'array', cellDates: false, cellNF: true, cellStyles: true });
				var built = officeSheetXlsxModel(workbook, bytes);
				if (!built || !built.model) { fail('parse failed'); return; }
				resolve({ model: built.model, dropped: built.dropped || null });
				return;
			}
			fail('unsupported format: ' + format);
		}
		catch (err) {
			fail((err && err.message) || 'parse failed');
		}
	});
}

// Parse an imported Office document off the UI thread (docs/office-roadmap.md
// §7, §8). On a first-party jawnjs page the parse runs on jawnos.spawn over
// the shared heap; other engines get a Web Worker. A missing thread surface or a
// worker load error answers {fallback:true} so the page parser runs as before,
// while a parser refusal ({error, refused}) is returned as-is and never retried
// on the UI thread.
var officeParseWorkerSerial = 0;
function officeParseWithWorker(format, bytes, opts, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var worker = null;
	var spawnHandle = null;
	var settled = false;
	var timer = 0;
	var finish = function(result) {
		if (settled) { return; }
		settled = true;
		if (timer) { clearTimeout(timer); timer = 0; }
		try { if (worker) { worker.terminate(); } } catch (e) {}
		try { if (spawnHandle) { spawnHandle.terminate(); } } catch (e) {}
		done(result || { fallback: true });
	};
	if (typeof jawnos === 'object' && jawnos && typeof jawnos.spawn === 'function' && jawnos.threads === true) {
		try {
			spawnHandle = jawnos.spawn(officeParseOnHeap, format, bytes, opts || {});
			timer = setTimeout(function() { finish({ fallback: true }); }, 30000);
			spawnHandle.join().then(function(value) {
				if (value && typeof value.then === 'function') {
					value.then(function(result) { finish(result); }, function(err) {
						finish({ error: String((err && err.message) || err || 'parse failed') });
					});
					return;
				}
				finish(value);
			}, function() { finish({ fallback: true }); });
			return;
		}
		catch (e) {
			spawnHandle = null;
			finish({ fallback: true });
			return;
		}
	}
	if (typeof Worker !== 'function') { done({ fallback: true }); return; }
	try { worker = new Worker('/js/office/document_parse_worker.js'); }
	catch (e) { finish({ fallback: true }); return; }
	timer = setTimeout(function() { finish({ fallback: true }); }, 30000);
	officeParseWorkerSerial++;
	var id = officeParseWorkerSerial;
	worker.onmessage = function(e) {
		var msg = e && e.data;
		if (!msg || msg.id !== id || !msg.result) { finish({ fallback: true }); return; }
		finish(msg.result);
	};
	worker.onerror = function() { finish({ fallback: true }); };
	try { worker.postMessage({ id: id, format: format, bytes: bytes, opts: opts || {} }); }
	catch (e) { finish({ fallback: true }); }
}


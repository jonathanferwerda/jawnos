// Office document parsing worker.
//
// Loaded as a Web Worker by officeParseWithWorker (02_previews.js). The heavy
// parsers are the same host-free modules the page uses: 09_docx.js and
// 11_pptx.js (the ZIP/XML parsers) and 04_sheet.js's XLSX model builder. Nothing
// here touches the DOM, the network or the manager page; the caller's bytes are
// parsed off the UI thread and only the house model comes back
// (docs/office-roadmap.md §7, §8).
if (typeof self !== 'undefined' && typeof self.importScripts === 'function') {
	self.importScripts(
		'/js/office/vendor/jszip.min.js',
		'/js/office/vendor/xlsx.full.min.js',
		'/js/manager/office/09_docx.js',
		'/js/manager/office/11_pptx.js',
		'/js/manager/office/04_sheet.js'
	);
}
if (typeof self !== 'undefined') {
	if (typeof self.officeStatus !== 'function') { self.officeStatus = function() {}; }
	if (typeof self.jawnosT !== 'function') {
		self.jawnosT = function(text) { return String(text === undefined || text === null ? '' : text); };
	}
}

function officeParseWorkerRun(format, bytes, opts) {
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

if (typeof self !== 'undefined') {
	self.officeParseWorkerRun = officeParseWorkerRun;
	self.onmessage = function(e) {
		var msg = (e && e.data) || {};
		var id = msg.id;
		officeParseWorkerRun(msg.format, msg.bytes, msg.opts).then(function(result) {
			self.postMessage({ id: id, result: result });
		}, function(err) {
			self.postMessage({ id: id, result: { error: (err && err.message) || 'parse failed' } });
		});
	};
}

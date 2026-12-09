// The Office app. Phase 1 is read-only: the window lists the office files in
// the IDE's current folder, opens one, and draws it locally. Nothing here
// writes a file. Word previews render through docx-preview inside a sandboxed
// frame; spreadsheets render through SheetJS into a table of text; PDF uses the
// browser's PDF surface; a presentation shows a read-only placeholder until the
// Presentation surface lands.

var officeVendor = { writer: '', sheet: '', pdf: '' };
var officeVendorWait = { writer: [], sheet: [], pdf: [] };
var officeSelected = null;
var officeSurfaceFilter = '';

$(document).on('click', '#office_toggle, .office_toggle', function() {
	officeOpener();
});

function officeOpener(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/office_app',
		type: 'GET',
		dataType: 'json',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			user_agent: navigator.userAgent
		},
		success: function(response) {
			if (!response) { return; }
			if (response.error) {
				if (typeof jawnosAlertText == 'function') { jawnosAlertText(jawnosT(response.error)); }
				return;
			}
			windowMaker(response.window || response);
			setTimeout(officeBind, 0);
		}
	});
}

// The lazy entry the IDE and Folders call. An open Office window previews the
// file in place; otherwise the route draws a fresh window with the file picked.
function officeOpenFile(file, type, surface) {
	if (!file) { return; }
	if ($('#office').length) {
		var row = $('.office_file_row').filter(function() {
			return $(this).attr('data-file') === file;
		}).first();
		var name = row.length ? row.attr('data-name') : String(file).split('/').pop();
		var size = row.length ? row.attr('data-size') : '';
		officePreviewLoad(file, type || (row.attr('data-type') || 'office'), surface || (row.attr('data-surface') || ''), name, size);
		return;
	}
	$.ajax({
		url: '/manager/office_app',
		type: 'GET',
		dataType: 'json',
		data: {
			file: file,
			window_maker: 'yes',
			timestamp: Date.now(),
			user_agent: navigator.userAgent
		},
		success: function(response) {
			if (!response) { return; }
			if (response.error) {
				if (typeof jawnosAlertText == 'function') { jawnosAlertText(jawnosT(response.error)); }
				return;
			}
			windowMaker(response.window || response);
			setTimeout(officeBind, 0);
		}
	});
}

function officeBind() {
	var root = $('#office');
	if (!root.length) { return; }
	officeSelected = {
		file: root.attr('data-file') || '',
		type: root.attr('data-type') || '',
		surface: root.attr('data-surface') || '',
		name: root.attr('data-name') || '',
		size: root.attr('data-size') || ''
	};
	officeSurfaceFilter = officeSelected.surface || '';
	officeTabsPaint();
	officeFileFilter();
	officeHeaderPaint();
	if (officeSelected.file) {
		officePreviewLoad(officeSelected.file, officeSelected.type, officeSelected.surface, officeSelected.name, officeSelected.size);
	}
	else {
		officeStatus(jawnosT('Choose a document below, or open one from Folders.'));
	}
}

function officeSize(bytes) {
	var n = Number(bytes) || 0;
	if (n >= 1048576) { return (n / 1048576).toFixed(1) + ' MB'; }
	if (n >= 1024) { return Math.round(n / 1024) + ' KB'; }
	return n + ' B';
}

function officeHeaderPaint() {
	var root = $('#office');
	var file = root.attr('data-file') || '';
	var labels = { writer: jawnosT('Word document'), sheet: jawnosT('Spreadsheet'), slides: jawnosT('Presentation'), pdf: jawnosT('PDF') };
	var surface = root.attr('data-surface') || '';
	var name = root.attr('data-name') || jawnosT('No document chosen');
	$('#office_file_name').text(name);
	$('#office_file_meta').text(file
		? (labels[surface] || jawnosT('Office document')) + (root.attr('data-size') ? ' \u00b7 ' + officeSize(root.attr('data-size')) : '')
		: '');
	$('#office_download, #office_open_with').prop('disabled', !file);
}

function officeTabsPaint() {
	$('.office_tab').removeClass('active');
	$('.office_tab').filter(function() {
		return $(this).attr('data-surface') === officeSurfaceFilter;
	}).addClass('active');
}

function officeFileFilter() {
	var visible = 0;
	$('.office_file_row').each(function() {
		var surface = $(this).attr('data-surface') || '';
		var show = !officeSurfaceFilter || surface === officeSurfaceFilter;
		$(this).toggle(show);
		if (show) { visible++; }
	});
	$('#office_filter_empty').remove();
	if (!visible && $('.office_file_row').length) {
		$('<p id="office_filter_empty" class="office_empty"></p>')
			.text(jawnosT('No files of this kind here.'))
			.appendTo('#office_files');
	}
}

function officeStatus(text, is_error) {
	var status = $('#office_preview_status');
	status.text(text || '').toggleClass('office_error', !!is_error);
	status.toggle(!!text);
}

function officePreviewBody() {
	return $('#office_preview_body');
}

function officePreviewLoad(file, type, surface, name, size) {
	officeSelected = {
		file: file || '',
		type: type || 'office',
		surface: surface || '',
		name: name || String(file || '').split('/').pop(),
		size: size || ''
	};
	officeSurfaceFilter = officeSelected.surface || officeSurfaceFilter;
	$('#office').attr({
		'data-file': officeSelected.file,
		'data-name': officeSelected.name,
		'data-type': officeSelected.type,
		'data-surface': officeSelected.surface,
		'data-size': officeSelected.size
	});
	officeTabsPaint();
	officeFileFilter();
	officeHeaderPaint();
	officePreviewBody().empty();
	officeStatus(jawnosT('Loading preview...'));
	if (/\.enc$/i.test(officeSelected.file)) {
		officeStatus(jawnosT('This file is sealed; unseal it in Folders first.'), true);
		return;
	}
	var ext = (String(officeSelected.file).match(/\.([A-Za-z0-9]+)$/) || [])[1] || '';
	if (officeSelected.type === 'pdf' || officeSelected.surface === 'pdf' || ext.toLowerCase() === 'pdf') {
		officePdfPreview(officeSelected.file);
		return;
	}
	if (officeSelected.surface === 'sheet') {
		officeSheetPreview(officeSelected.file);
		return;
	}
	if (officeSelected.surface === 'writer') {
		officeDocxPreview(officeSelected.file, ext);
		return;
	}
	if (officeSelected.surface === 'slides') {
		officeUnavailable('Presentation previews arrive with the Presentation surface. Download the file or open it with another app.');
		return;
	}
	officeUnavailable('This format has no preview yet. Download it or open it with another app.');
}

function officePdfPreview(file) {
	officeStatus(jawnosT('Loading preview...'));
	officeEnsurePdf(function() {
		officeFetch(file, function(buffer) {
			var task;
			try {
				task = pdfjsLib.getDocument({ data: new Uint8Array(buffer), isEvalSupported: false });
			}
			catch (e) {
				officeStatus(jawnosT('The PDF preview could not be drawn; download it instead.'), true);
				return;
			}
			task.promise.then(function(pdf) {
				var body = officePreviewBody().empty();
				var pages = Math.min(pdf.numPages, 30);
				var chain = Promise.resolve();
				for (var n = 1; n <= pages; n++) {
					(function(pageNo) {
						chain = chain.then(function() {
							return pdf.getPage(pageNo).then(function(page) {
								var base = page.getViewport({ scale: 1 });
								var width = body.width() || 800;
								width = Math.max(320, Math.min(900, width - 24));
								var viewport = page.getViewport({ scale: width / base.width });
								var canvas = document.createElement('canvas');
								canvas.className = 'office_pdf_page';
								canvas.width = Math.floor(viewport.width);
								canvas.height = Math.floor(viewport.height);
								body.append(canvas);
								return page.render({ canvasContext: canvas.getContext('2d'), viewport: viewport }).promise;
							});
						});
					})(n);
				}
				return chain.then(function() {
					if (pdf.numPages > 30) {
						body.append($('<div class="office_note"></div>').text(jawnosT('Showing the first') + ' 30 ' + jawnosT('pages.')));
					}
					officeStatus('');
				});
			}).catch(function() {
				officeStatus(jawnosT('The PDF preview could not be drawn; download it instead.'), true);
			});
		}, function() {
			officeStatus(jawnosT('The file could not be read.'), true);
		});
	}, function() {
		officeStatus(jawnosT('The PDF preview library did not load.'), true);
	});
}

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

function officeFetch(file, ok, fail) {
	var request = new XMLHttpRequest();
	request.open('GET', '/manager/office_app/file?file=' + encodeURIComponent(file) + '&timestamp=' + Date.now(), true);
	request.responseType = 'arraybuffer';
	request.onload = function() {
		if (request.status === 200 && request.response) { ok(request.response); }
		else { fail(request.status); }
	};
	request.onerror = function() { fail(0); };
	request.send();
}

// docx-preview draws a DOM. Keep that DOM away from the manager: drop the nodes
// that could act, take the hyperlinks out, and move the rest into a frame with
// no scripts, no same-origin and a CSP that admits only data: pictures/styles.
function officeDocxFrame(html) {
	var frame = document.createElement('iframe');
	frame.className = 'office_docx_frame';
	frame.setAttribute('sandbox', '');
	frame.setAttribute('referrerpolicy', 'no-referrer');
	frame.setAttribute('title', officeSelected.name || 'Word document');
	frame.srcdoc = '<!doctype html><html><head><meta charset="utf-8">'
		+ '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; img-src data:; style-src \'unsafe-inline\' data:; font-src data:; connect-src \'none\'; frame-src \'none\'; object-src \'none\'; script-src \'none\';">'
		+ '<style>html,body{margin:0;padding:0;background:#fff;color:#111;font-family:system-ui,-apple-system,Segoe UI,sans-serif;}body{padding:12px;}</style>'
		+ '</head><body>' + html + '</body></html>';
	return frame;
}

function officeDocxPreview(file, ext) {
	if (!/^(docx|docm|dotx)$/i.test(ext)) {
		officeUnavailable('This Word format has no local preview yet. Download it or open it with another app.');
		return;
	}
	officeEnsureWriter(function() {
		officeFetch(file, function(buffer) {
			try {
				var holder = document.createElement('div');
				docx.renderAsync(buffer, holder, null, {
					className: 'office_docx',
					inWrapper: true,
					ignoreWidth: false,
					ignoreHeight: false,
					useBase64URL: true
				}).then(function() {
					$(holder).find('script, iframe, object, embed, link, meta, base, form').remove();
					$(holder).find('a').removeAttr('href');
					$(holder).find('*').removeAttr('onclick onload onerror onmouseover onfocus');
					officePreviewBody().empty().append(officeDocxFrame(holder.innerHTML));
					officeStatus('');
				}).catch(function() {
					officeStatus(jawnosT('The Word preview could not be drawn; download it instead.'), true);
				});
			}
			catch (e) {
				officeStatus(jawnosT('The Word preview could not be drawn; download it instead.'), true);
			}
		}, function() {
			officeStatus(jawnosT('The file could not be read.'), true);
		});
	}, function() {
		officeStatus(jawnosT('The Word preview library did not load.'), true);
	});
}

function officeSheetTable(sheet) {
	var rows = XLSX.utils.sheet_to_json(sheet, { header: 1, raw: false, defval: '', blankrows: false });
	var capRows = 200;
	var capCols = 50;
	var shown = Math.min(rows.length, capRows);
	var width = 0;
	for (var i = 0; i < shown; i++) {
		width = Math.max(width, (rows[i] || []).length);
	}
	var columns = Math.min(width, capCols);
	var table = $('<table class="office_sheet"></table>');
	for (var r = 0; r < shown; r++) {
		var row = rows[r] || [];
		var tr = $('<tr></tr>');
		for (var c = 0; c < columns; c++) {
			var value = row[c] === undefined || row[c] === null ? '' : String(row[c]);
			$('<td></td>').text(value).appendTo(tr);
		}
		table.append(tr);
	}
	var wrap = $('<div></div>').append(table);
	if (rows.length > capRows) {
		wrap.append($('<div class="office_note"></div>').text(jawnosT('Showing the first') + ' ' + capRows + ' ' + jawnosT('rows.')));
	}
	if (width > capCols) {
		wrap.append($('<div class="office_note"></div>').text(jawnosT('Showing the first') + ' ' + capCols + ' ' + jawnosT('columns.')));
	}
	if (!shown) {
		wrap.append($('<p class="office_unavailable"></p>').text(jawnosT('This sheet is empty.')));
	}
	return wrap;
}

function officeSheetPreview(file) {
	officeEnsureSheet(function() {
		officeFetch(file, function(buffer) {
			try {
				var workbook = XLSX.read(new Uint8Array(buffer), { type: 'array', cellDates: false });
				var names = workbook.SheetNames || [];
				if (!names.length) {
					officeStatus(jawnosT('This workbook has no sheets.'), true);
					return;
				}
				var tabs = $('<div class="office_sheet_tabs"></div>');
				var scroll = $('<div class="office_sheet_scroll"></div>');
				var holder = $('<div></div>');
				var show = function(name) {
					tabs.find('button').removeClass('active');
					tabs.find('button').filter(function() {
						return $(this).attr('data-sheet') === name;
					}).addClass('active');
					holder.empty().append(officeSheetTable(workbook.Sheets[name]));
				};
				names.forEach(function(name) {
					$('<button class="hover"></button>')
						.text(name)
						.attr('data-sheet', name)
						.on('click', function() { show(name); })
						.appendTo(tabs);
				});
				scroll.append(holder);
				officePreviewBody().empty().append(tabs).append(scroll);
				show(names[0]);
				officeStatus('');
			}
			catch (e) {
				officeStatus(jawnosT('The workbook preview could not be drawn; download it instead.'), true);
			}
		}, function() {
			officeStatus(jawnosT('The file could not be read.'), true);
		});
	}, function() {
		officeStatus(jawnosT('The spreadsheet preview library did not load.'), true);
	});
}

$(document).on('click', '.office_tab', function() {
	officeSurfaceFilter = $(this).attr('data-surface') || '';
	officeTabsPaint();
	officeFileFilter();
});

$(document).on('click', '.office_file_row', function() {
	var row = $(this);
	officePreviewLoad(
		row.attr('data-file'),
		row.attr('data-type') || 'office',
		row.attr('data-surface') || '',
		row.attr('data-name') || '',
		row.attr('data-size') || ''
	);
});

$(document).on('click', '#office_download', function() {
	var file = $('#office').attr('data-file') || '';
	if (!file) { return; }
	window.location = '/manager/download_file?app=office&file=' + encodeURIComponent(file);
});

$(document).on('click', '#office_open_with', function() {
	var file = $('#office').attr('data-file') || '';
	if (!file) { return; }
	var type = $('#office').attr('data-type') || 'office';
	$.ajax({
		url: '/manager/folders/open_with',
		type: 'POST',
		data: {
			timestamp: Date.now(),
			folders: JSON.stringify({ selected: [{ path: file, type: type }], path: file, type: type })
		}
	});
});

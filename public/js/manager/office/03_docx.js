// docx-preview draws a DOM. Keep that DOM away from the manager: drop the nodes
// that could act, take the hyperlinks out, and move the rest into a frame with
// no scripts, no same-origin and a CSP that admits only data: pictures/styles.
// Above the frame sit the Writer controls: Import into Office makes an
// editable house document from the file (09_docx.js parses it; macro files
// stay preview-only), and the Saved documents picker reopens one. Editing
// happens in #office_writer_mount (08_writer.js) and swaps with the frame.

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

// Swap the sandboxed preview frame for the editable Writer mount (and the
// reverse is the Preview button in the mount toolbar, 08_writer.js).
function enterWriterEdit() {
	var body = officePreviewBody();
	var mount = body.find('#office_writer_mount');
	if (!mount.length) {
		mount = $('<div id="office_writer_mount"></div>').hide().appendTo(body);
	}
	body.find('.office_writer_preview_holder').hide();
	body.find('.office_writer_toolbar_preview').hide();
	mount.show();
	if (typeof officeWriterRender == 'function') { officeWriterRender(); }
	else { officeStatus(jawnosT('The document could not be loaded.'), true); }
}

function officeDocxPreview(file, ext, win) {
	var w = officeWindowBind(win);
	var body = officePreviewBody(w);
	var toolbar = document.createElement('div');
	toolbar.className = 'office_writer_toolbar_preview';
	var importButton = document.createElement('button');
	importButton.type = 'button';
	importButton.className = 'hover office_writer_import';
	importButton.textContent = jawnosT('Import into Office');
	if (!/^(docx|dotx)$/i.test(ext)) {
		importButton.disabled = true;
		importButton.setAttribute('title', jawnosT('Macro Word files cannot be imported.'));
	}
	toolbar.appendChild(importButton);
	var picker = document.createElement('select');
	picker.className = 'office_writer_docs';
	picker.setAttribute('aria-label', jawnosT('Saved documents'));
	var pickerPlaceholder = document.createElement('option');
	pickerPlaceholder.value = '';
	pickerPlaceholder.textContent = jawnosT('Saved documents…');
	picker.appendChild(pickerPlaceholder);
	toolbar.appendChild(picker);
	var holder = document.createElement('div');
	holder.className = 'office_writer_preview_holder';
	var mount = document.createElement('div');
	mount.id = 'office_writer_mount';
	mount.style.display = 'none';
	body.empty().append(toolbar).append(holder).append(mount);

	$.ajax({
		url: '/manager/office_app/documents',
		type: 'GET',
		dataType: 'json',
		data: { kind: 'writer' },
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
		if (typeof officeWriterLoadDocument != 'function') {
			officeStatus(jawnosT('The saved document could not be loaded.'), true);
			return;
		}
		officeWriterLoadDocument(uuid, function(ok) {
			if (ok) { enterWriterEdit(); }
		});
	});

	function importDocx() {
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
					catch (e) {
						officeStatus(jawnosT('The Word document could not be imported.'), true);
						return;
					}
				}
				loadPromise.then(function(zip) {
					if (typeof officeDocxParse != 'function') {
						officeStatus(jawnosT('The Word document could not be imported.'), true);
						return;
					}
					// officeDocxParse is async (JSZip extraction): it resolves
					// to {model} or {error, refused} and never rejects.
					var parsedPromise = null;
					if (parsedOverride) {
						parsedPromise = { then: function(cb) { if (cb) { cb(parsedOverride); } return { catch: function() {} }; } };
					}
					else {
						try { parsedPromise = officeDocxParse(zip); }
						catch (e) { parsedPromise = null; }
					}
					if (!parsedPromise || typeof parsedPromise.then != 'function') {
						officeStatus(jawnosT('The Word document could not be imported.'), true);
						return;
					}
					parsedPromise.then(function(parsed) {
					if (!parsed || parsed.error || parsed.refused || !parsed.model) {
						var message = (parsed && typeof parsed.error == 'string' && parsed.error)
							? parsed.error
							: jawnosT('The Word document could not be imported.');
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
					var importReport = model.importReport || parsed.importReport || {};
					var convertedText = countText(importReport.converted, jawnosT('features converted'));
					var droppedText = countText(importReport.dropped, jawnosT('features dropped'));
					var importText = jawnosT('Imported into Office as a house document.');
					if (convertedText) { importText += ' ' + jawnosT('Converted:') + ' ' + convertedText + '.'; }
					if (droppedText) { importText += ' ' + jawnosT('Some features were dropped:') + ' ' + droppedText + '.'; }
					var modelJson = '';
					try { modelJson = JSON.stringify(model); }
					catch (e) {
						officeStatus(jawnosT('The Word document could not be imported.'), true);
						return;
					}
					if (new Blob([modelJson]).size > 8 * 1024 * 1024) {
						officeStatus(jawnosT('That Word document is over the import size limits.'), true);
						return;
					}
					var base = String(file || '').split(/[\\/]/).pop() || '';
					base = base.replace(/\.[^.]*$/, '');
					if (!base) { base = 'document'; }
					var appointmentUuid = officeRoot().attr('data-appointment_uuid')
						|| ((typeof officeAppointmentUuid !== 'undefined') ? officeAppointmentUuid : '') || '';
					var data = {
						uuid: '',
						kind: 'writer',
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
								officeStatus((response && response.error) || jawnosT('The Word document could not be imported.'), true, w);
								return;
							}
							var newUuid = response.uuid || '';
							if (!newUuid || typeof officeWriterLoadDocument != 'function') {
								officeStatus(jawnosT('The saved document could not be loaded.'), true, w);
								return;
							}
							officeWriterLoadDocument(newUuid, function(ok) {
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
								enterWriterEdit();
								officeStatus(importText, false, w);
							});
						},
						error: function(xhr) {
							var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The Word document could not be imported.');
							officeStatus(message, true);
						}
					});
					}).catch(function() {
						officeStatus(jawnosT('The Word document could not be imported.'), true);
					});
				}).catch(function() {
					officeStatus(jawnosT('The Word document could not be imported.'), true);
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
				officeParseWithWorker('docx', buffer, {}, function(result) {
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
	importButton.addEventListener('click', importDocx);

	if (!/^(docx|docm|dotx)$/i.test(ext)) {
		officeUnavailable('This Word format has no local preview yet. Download it or open it with another app.');
		return;
	}
	officeEnsureWriter(function() {
		officeFetch(file, function(buffer) {
			try {
				var renderHolder = document.createElement('div');
				docx.renderAsync(buffer, renderHolder, null, {
					className: 'office_docx',
					inWrapper: true,
					ignoreWidth: false,
					ignoreHeight: false,
					useBase64URL: true
				}).then(function() {
					officeWindowBind(w);
					$(renderHolder).find('script, iframe, object, embed, link, meta, base, form').remove();
					$(renderHolder).find('a').removeAttr('href');
					// A rendered document is untrusted markup. The manager's delegated
					// handlers act on data-jw-*, so it must not smuggle one in; the on*
					// sweep still catches an older browser's inline handler.
					$(renderHolder).find('*').each(function() {
						var attrs = this.attributes;
						for (var i = attrs.length - 1; i >= 0; i--) {
							if (/^on/i.test(attrs[i].name) || /^data-jw-/.test(attrs[i].name)) { this.removeAttribute(attrs[i].name); }
						}
					});
					$(holder).empty().append(officeDocxFrame(renderHolder.innerHTML));
					officeStatus('', false, w);
				}).catch(function() {
					officeStatus(jawnosT('The Word preview could not be drawn; download it instead.'), true, w);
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

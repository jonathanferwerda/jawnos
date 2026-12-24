// --- the PDF surface: draw, mark up, fill, reorder, save a copy -------------

// officePdf is per window (office.js accessor); a PDF drawn in one Office
// window belongs to that window's session.

function officePdfRelease() {
	if (officePdf && officePdf.pdf) {
		try { officePdf.pdf.destroy(); } catch (e) {}
	}
	officePdf = null;
}

function officePdfPreview(file, win) {
	var w = officeWindowBind(win);
	officeStatus(jawnosT('Loading preview...'), false, w);
	officePdf = null;
	officeEnsurePdf(function() {
		officeEnsurePdfLib(function() {
			officeFetch(file, function(buffer) {
				officeWindowBind(w);
				var task;
				// PDF.js transfers the parse buffer to its worker, which detaches
				// it. Hand it a copy so the original bytes stay readable for the
				// save-a-copy pass.
				var source = new Uint8Array(buffer);
				try {
					task = window.pdfjsLib.getDocument({ data: source.slice(), isEvalSupported: false });
				}
				catch (e) {
					officeStatus(jawnosT('The PDF preview could not be drawn; download it instead.'), true);
					return;
				}
				task.promise.then(function(pdf) {
					officeWindowBind(w);
					officePdf = {
						file: file,
						win: w,
						bytes: source,
						pdf: pdf,
						page: 1,
						scale: 1.1,
						order: [],
						rotations: {},
						annotations: {},
						forms: {},
						deleted: [],
						tool: 'select'
					};
					for (var i = 0; i < pdf.numPages; i++) { officePdf.order.push(i); }
					officePdfBuild();
					officePdfRender();
				}).catch(function(err) {
					officeWindowBind(w);
					if (err && err.name === 'PasswordException') {
						officeStatus(jawnosT('This PDF is password-protected; it cannot be edited here.'), true, w);
					}
					else {
						officeStatus(jawnosT('The PDF preview could not be drawn; download it instead.'), true, w);
					}
				});
			}, function() {
				officeStatus(jawnosT('The file could not be read.'), true, w);
			});
		}, function() {
			officeStatus(jawnosT('The PDF editing library did not load.'), true, w);
		});
	}, function() {
		officeStatus(jawnosT('The PDF preview library did not load.'), true, w);
	});
}

function officePdfBuild() {
if (officePdf && officePdf.win) { officeWindowBind(officePdf.win); }
var body = officePreviewBody().empty();
	var bar = $('<div class="office_pdf_toolbar"></div>');
	var button = function(attr, value, label, hint) {
		var b = $('<button class="hover"></button>').text(label);
		b.attr(attr, value);
		if (hint) { b.attr('hint', hint); }
		return b;
	};
	bar.append(button('data-pdf', 'prev', '\u2039', jawnosT('Previous page')));
	bar.append($('<span class="office_pdf_pageinfo"></span>'));
	bar.append(button('data-pdf', 'next', '\u203a', jawnosT('Next page')));
	bar.append(button('data-pdf', 'zoomout', '\u2212', jawnosT('Zoom out')));
	bar.append(button('data-pdf', 'zoomin', '+', jawnosT('Zoom in')));
	bar.append($('<span class="office_pdf_sep"></span>'));
	bar.append(button('data-pdf-tool', 'select', jawnosT('Select'), jawnosT('Use the form fields')));
	bar.append(button('data-pdf-tool', 'text', jawnosT('Text'), jawnosT('Place text on the page')));
	bar.append(button('data-pdf-tool', 'highlight', jawnosT('Highlight'), jawnosT('Draw a highlight rectangle')));
	bar.append(button('data-pdf-tool', 'ink', jawnosT('Ink'), jawnosT('Draw on the page')));
	bar.append(button('data-pdf', 'undo', jawnosT('Undo'), jawnosT('Remove the last mark on this page')));
	bar.append($('<span class="office_pdf_sep"></span>'));
	bar.append(button('data-pdf-op', 'rotate', jawnosT('Rotate'), jawnosT('Turn this page')));
	bar.append(button('data-pdf-op', 'left', jawnosT('Move left'), jawnosT('Move this page earlier')));
	bar.append(button('data-pdf-op', 'right', jawnosT('Move right'), jawnosT('Move this page later')));
	bar.append(button('data-pdf-op', 'delete', jawnosT('Delete page'), jawnosT('Leave this page out of the copy')));
	bar.append(button('data-pdf-op', 'restore', jawnosT('Restore'), jawnosT('Put the last deleted page back')));
	bar.append($('<span class="office_pdf_sep"></span>'));
	bar.append(button('data-pdf', 'save', jawnosT('Save a copy'), jawnosT('Write a new PDF; this file is unchanged')));
	var wrap = $('<div class="office_pdf_pagewrap"></div>');
	wrap.append('<canvas class="office_pdf_page"></canvas>');
	wrap.append('<div class="office_pdf_forms"></div>');
	wrap.append('<div class="office_pdf_overlay"></div>');
	body.append(bar).append($('<div class="office_pdf_stage"></div>').append(wrap));
	bar.on('click', '[data-pdf]', function() {
		var what = $(this).attr('data-pdf');
		if (what === 'prev') { officePdfGo(-1); }
		else if (what === 'next') { officePdfGo(1); }
		else if (what === 'zoomin') { officePdfZoom(0.15); }
		else if (what === 'zoomout') { officePdfZoom(-0.15); }
		else if (what === 'undo') { officePdfUndo(); }
		else if (what === 'save') { officePdfSave(); }
	});
	bar.on('click', '[data-pdf-tool]', function() {
		officePdf.tool = $(this).attr('data-pdf-tool') || 'select';
		officePdfPaintBar();
		officePdfRender();
	});
	bar.on('click', '[data-pdf-op]', function() {
		officePdfPageOp($(this).attr('data-pdf-op'));
	});
}

function officePdfCurrentIndex() {
	if (!officePdf || !officePdf.order.length) { return -1; }
	return officePdf.order[officePdf.page - 1];
}

function officePdfPaintBar() {
	if (!officePdf) { return; }
	var bar = officePick('.office_pdf_toolbar');
	if (!bar.length) { return; }
	var total = officePdf.order.length;
	var deleted = officePdf.deleted.length;
	bar.find('.office_pdf_pageinfo').text(officePdf.page + ' / ' + total + (deleted ? '  (' + deleted + ' ' + jawnosT('deleted') + ')' : ''));
	bar.find('[data-pdf-tool]').removeClass('active').filter(function() {
		return $(this).attr('data-pdf-tool') === officePdf.tool;
	}).addClass('active');
	bar.find('[data-pdf="prev"]').prop('disabled', officePdf.page <= 1);
	bar.find('[data-pdf="next"]').prop('disabled', officePdf.page >= total);
	bar.find('[data-pdf-op="delete"]').prop('disabled', total <= 1);
	bar.find('[data-pdf-op="restore"]').prop('disabled', !deleted);
	bar.find('[data-pdf-op="left"]').prop('disabled', officePdf.page <= 1);
	bar.find('[data-pdf-op="right"]').prop('disabled', officePdf.page >= total);
}

function officePdfGo(delta) {
	if (!officePdf) { return; }
	var next = officePdf.page + delta;
	if (next < 1 || next > officePdf.order.length) { return; }
	officePdf.page = next;
	officePdfRender();
}

function officePdfZoom(delta) {
	if (!officePdf) { return; }
	officePdf.scale = Math.max(0.4, Math.min(3, officePdf.scale + delta));
	officePdfRender();
}

function officePdfRender() {
	var state = officePdf;
	if (!state || !state.order.length) { return; }
	var idx = officePdfCurrentIndex();
	if (idx < 0) { return; }
	if (state.renderTask) {
		try { state.renderTask.cancel(); } catch (e) {}
		state.renderTask = null;
	}
	state.pdf.getPage(idx + 1).then(function(page) {
		if (officePdf !== state) { return; }
		var rotation = ((page.rotate || 0) + (state.rotations[idx] || 0)) % 360;
		var viewport = page.getViewport({ scale: state.scale, rotation: rotation });
		var canvas = officePick('.office_pdf_page')[0];
		if (!canvas) { return; }
		canvas.width = Math.floor(viewport.width);
		canvas.height = Math.floor(viewport.height);
		officePick('.office_pdf_pagewrap').css({ width: canvas.width + 'px', height: canvas.height + 'px' });
		var ctx = canvas.getContext('2d');
		ctx.clearRect(0, 0, canvas.width, canvas.height);
		state.renderTask = page.render({ canvasContext: ctx, viewport: viewport });
		return state.renderTask.promise.then(function() {
			state.renderTask = null;
			officePdfPaintOverlay(idx, viewport);
			officePdfPaintForms(page, viewport, idx);
			officePdfPaintBar();
			officeStatus('');
		}, function(err) {
			state.renderTask = null;
			if (!err || err.name !== 'RenderingCancelledException') {
				officeStatus(jawnosT('The PDF preview could not be drawn; download it instead.'), true);
			}
		});
	}).catch(function() {
		officeStatus(jawnosT('The PDF preview could not be drawn; download it instead.'), true);
	});
}

function officePdfPaintOverlay(idx, viewport) {
	var state = officePdf;
	var overlay = officePick('.office_pdf_overlay').empty();
	overlay.css({ width: viewport.width, height: viewport.height });
	overlay.toggleClass('active', state.tool !== 'select');
	(state.annotations[idx] || []).forEach(function(a) {
		if (a.type === 'text') {
			var p = viewport.convertToViewportPoint(a.x, a.y);
			$('<div class="office_pdf_text"></div>')
				.text(a.text)
				.css({ left: p[0] + 'px', top: (p[1] - a.size * state.scale) + 'px', fontSize: (a.size * state.scale) + 'px' })
				.appendTo(overlay);
		}
		else if (a.type === 'highlight') {
			var box = officePdfRectCss({ x: a.x, y: a.y }, { x: a.x + a.w, y: a.y + a.h }, viewport);
			$('<div class="office_pdf_highlight"></div>').css(box).appendTo(overlay);
		}
		else if (a.type === 'ink' && a.points.length > 1) {
			overlay.append(officePdfInkSvg(a.points, a.width || 2, officePdfHex(a.color), viewport));
		}
	});
	if (state.tool !== 'select') {
		officePdfBindTools(overlay, viewport, idx);
	}
}

function officePdfInkSvg(points, width, colour, viewport) {
	var svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
	svg.setAttribute('class', 'office_pdf_ink');
	svg.setAttribute('width', viewport.width);
	svg.setAttribute('height', viewport.height);
	var poly = document.createElementNS('http://www.w3.org/2000/svg', 'polyline');
	poly.setAttribute('fill', 'none');
	poly.setAttribute('stroke', '#' + colour);
	poly.setAttribute('stroke-width', width * officePdf.scale);
	poly.setAttribute('stroke-linecap', 'round');
	poly.setAttribute('stroke-linejoin', 'round');
	poly.setAttribute('points', points.map(function(pt) {
		var q = viewport.convertToViewportPoint(pt[0], pt[1]);
		return q[0] + ',' + q[1];
	}).join(' '));
	svg.appendChild(poly);
	return svg;
}

function officePdfBindTools(overlay, viewport, idx) {
	var state = officePdf;
	var point = function(e) {
		var el = overlay[0];
		var rect = el.getBoundingClientRect();
		var x = (e.clientX - rect.left) * (viewport.width / (rect.width || viewport.width));
		var y = (e.clientY - rect.top) * (viewport.height / (rect.height || viewport.height));
		return viewport.convertToPdfPoint(x, y);
	};
	overlay.off('.officepdf');
	if (state.tool === 'text') {
		overlay.on('click.officepdf', function(e) {
			var p = point(e);
			var vp = viewport.convertToViewportPoint(p[0], p[1]);
			var edit = $('<textarea class="office_pdf_textedit"></textarea>');
			edit.css({ left: vp[0] + 'px', top: (vp[1] - 12 * state.scale) + 'px', fontSize: (12 * state.scale) + 'px' });
			edit.attr('placeholder', jawnosT('Type, then click away'));
			overlay.append(edit);
			edit.trigger('focus');
			edit.on('blur', function() {
				var text = edit.val();
				if (text && text.replace(/\s+/g, '').length) {
					officePdfAddAnnotation(idx, { type: 'text', x: p[0], y: p[1], text: text, size: 12 });
				}
				edit.remove();
			});
		});
		return;
	}
	if (state.tool === 'highlight') {
		var start = null;
		var preview = null;
		overlay.on('pointerdown.officepdf', function(e) {
			if (overlay[0].setPointerCapture) { overlay[0].setPointerCapture(e.pointerId); }
			start = point(e);
			preview = $('<div class="office_pdf_highlight"></div>').appendTo(overlay);
		});
		overlay.on('pointermove.officepdf', function(e) {
			if (!start || !preview) { return; }
			preview.css(officePdfRectCss(start, point(e), viewport));
		});
		overlay.on('pointerup.officepdf pointercancel.officepdf', function(e) {
			if (!start) { return; }
			var r = officePdfRect(start, point(e));
			start = null;
			if (preview) { preview.remove(); preview = null; }
			if (r.w * state.scale > 4 && r.h * state.scale > 4) {
				officePdfAddAnnotation(idx, { type: 'highlight', x: r.x, y: r.y, w: r.w, h: r.h });
			}
		});
		return;
	}
	if (state.tool === 'ink') {
		var points = null;
		var stroke = null;
		overlay.on('pointerdown.officepdf', function(e) {
			if (overlay[0].setPointerCapture) { overlay[0].setPointerCapture(e.pointerId); }
			points = [point(e)];
			stroke = officePdfInkSvg(points, 2, '0d0d0d', viewport);
			overlay.append(stroke);
		});
		overlay.on('pointermove.officepdf', function(e) {
			if (!points) { return; }
			points.push(point(e));
			if (stroke) { stroke.remove(); }
			stroke = officePdfInkSvg(points, 2, '0d0d0d', viewport);
			overlay.append(stroke);
		});
		overlay.on('pointerup.officepdf pointercancel.officepdf', function(e) {
			if (!points) { return; }
			points.push(point(e));
			var done = points;
			points = null;
			if (stroke) { stroke.remove(); stroke = null; }
			if (done.length > 1) {
				officePdfAddAnnotation(idx, { type: 'ink', points: done, width: 2, color: [0.05, 0.05, 0.05] });
			}
		});
	}
}

function officePdfRect(a, b) {
	var ax = Array.isArray(a) ? a[0] : a.x;
	var ay = Array.isArray(a) ? a[1] : a.y;
	var bx = Array.isArray(b) ? b[0] : b.x;
	var by = Array.isArray(b) ? b[1] : b.y;
	return {
		x: Math.min(ax, bx),
		y: Math.min(ay, by),
		w: Math.abs(bx - ax),
		h: Math.abs(by - ay)
	};
}

function officePdfRectCss(a, b, viewport) {
	var r = officePdfRect(a, b);
	var top = viewport.convertToViewportPoint(r.x, r.y + r.h);
	var bottom = viewport.convertToViewportPoint(r.x + r.w, r.y);
	return {
		left: Math.min(top[0], bottom[0]) + 'px',
		top: Math.min(top[1], bottom[1]) + 'px',
		width: Math.abs(bottom[0] - top[0]) + 'px',
		height: Math.abs(bottom[1] - top[1]) + 'px'
	};
}

function officePdfAddAnnotation(idx, a) {
	if (!officePdf.annotations[idx]) { officePdf.annotations[idx] = []; }
	officePdf.annotations[idx].push(a);
	officePdfRender();
}

function officePdfUndo() {
	var idx = officePdfCurrentIndex();
	if (idx < 0) { return; }
	var list = officePdf.annotations[idx] || [];
	list.pop();
	officePdfRender();
}

function officePdfPageOp(op) {
	var state = officePdf;
	if (!state) { return; }
	var idx = officePdfCurrentIndex();
	if (op === 'rotate') {
		state.rotations[idx] = ((state.rotations[idx] || 0) + 90) % 360;
		officePdfRender();
		return;
	}
	if (op === 'delete') {
		if (state.order.length <= 1) { return; }
		state.deleted.push({ idx: idx, pos: state.page - 1 });
		state.order.splice(state.page - 1, 1);
		if (state.page > state.order.length) { state.page = state.order.length; }
		officePdfRender();
		return;
	}
	if (op === 'restore') {
		var last = state.deleted.pop();
		if (!last) { return; }
		var at = Math.max(0, Math.min(last.pos, state.order.length));
		state.order.splice(at, 0, last.idx);
		state.page = at + 1;
		officePdfRender();
		return;
	}
	if (op === 'left' && state.page > 1) {
		var p = state.page - 1;
		var a = state.order[p];
		state.order[p] = state.order[p - 1];
		state.order[p - 1] = a;
		state.page = p;
		officePdfRender();
		return;
	}
	if (op === 'right' && state.page < state.order.length) {
		var q = state.page - 1;
		var b = state.order[q];
		state.order[q] = state.order[q + 1];
		state.order[q + 1] = b;
		state.page = q + 2;
		officePdfRender();
	}
}

function officePdfPaintForms(page, viewport, idx) {
	var state = officePdf;
	var layer = officePick('.office_pdf_forms').empty();
	page.getAnnotations({ intent: 'display' }).then(function(annots) {
		if (officePdf !== state) { return; }
		annots.forEach(function(a) {
			if (a.annotationType !== window.pdfjsLib.AnnotationType.WIDGET || a.pushButton) { return; }
			var name = a.fieldName || '';
			if (!name) { return; }
			var rect = viewport.convertToViewportRectangle(a.rect);
			var x = Math.min(rect[0], rect[2]);
			var y = Math.min(rect[1], rect[3]);
			var w = Math.abs(rect[2] - rect[0]);
			var h = Math.abs(rect[3] - rect[1]);
			if (w < 2 || h < 2) { return; }
			var key = name;
			var current = officePdf.forms.hasOwnProperty(key) ? officePdf.forms[key] : undefined;
			var el = null;
			if (a.fieldType === 'Tx') {
				el = $(a.multiLine ? '<textarea></textarea>' : '<input type="text">');
				el.val(current !== undefined ? current : (Array.isArray(a.fieldValue) ? a.fieldValue.join('\n') : (a.fieldValue || '')));
				if (a.maxLen) { el.attr('maxlength', a.maxLen); }
				el.on('input', function() { officePdf.forms[key] = el.val(); });
			}
			else if (a.fieldType === 'Btn' && a.checkBox) {
				el = $('<input type="checkbox">');
				el.prop('checked', current !== undefined ? !!current : (a.fieldValue === a.exportValue));
				el.on('change', function() { officePdf.forms[key] = el.prop('checked'); });
			}
			else if (a.fieldType === 'Btn' && a.radioButton) {
				el = $('<input type="radio">').attr('name', 'officepdf_' + key).val(a.buttonValue || '');
				el.prop('checked', current !== undefined ? current === a.buttonValue : a.fieldValue === a.buttonValue);
				el.on('change', function() { if (el.prop('checked')) { officePdf.forms[key] = a.buttonValue; } });
			}
			else if (a.fieldType === 'Ch') {
				el = $('<select></select>');
				if (a.multiSelect) { el.attr('multiple', 'multiple'); }
				(a.options || []).forEach(function(o) {
					el.append($('<option></option>').val(o.exportValue).text(o.displayValue || o.exportValue));
				});
				var chosen = current !== undefined ? current : a.fieldValue;
				if (Array.isArray(chosen)) {
					chosen.forEach(function(v) {
						el.find('option').filter(function() { return $(this).val() === v; }).prop('selected', true);
					});
				}
				else if (chosen !== undefined && chosen !== null) {
					el.val(chosen);
				}
				el.on('change', function() { officePdf.forms[key] = a.multiSelect ? (el.val() || []) : el.val(); });
			}
			if (!el) { return; }
			el.addClass('office_pdf_form');
			el.css({ left: x + 'px', top: y + 'px', width: Math.max(w, 12) + 'px', height: Math.max(h, 16) + 'px' });
			if (a.readOnly) { el.prop('disabled', true); }
			layer.append(el);
		});
	}).catch(function() {});
}

function officePdfSave() {
	if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) { return; }
	var state = officePdf;
	if (!state || !window.PDFLib) { return; }
	var win = state.win;
	officeStatus(jawnosT('Saving a copy...'), false, win);
	window.PDFLib.PDFDocument.load(state.bytes, { ignoreEncryption: false }).then(function(src) {
		var form = null;
		try { form = src.getForm(); } catch (e) { form = null; }
		if (form) {
			Object.keys(state.forms).forEach(function(name) {
				officePdfApplyForm(form, name, state.forms[name]);
			});
		}
		var identity = true;
		for (var i = 0; i < state.order.length; i++) {
			if (state.order[i] !== i) { identity = false; break; }
		}
		if (identity) {
			return officePdfAnnotate(src, state).then(function() { return src; });
		}
		if (form) { try { form.flatten(); } catch (e) {} }
		return window.PDFLib.PDFDocument.create().then(function(created) {
			return created.copyPages(src, state.order).then(function(pages) {
				pages.forEach(function(p) { created.addPage(p); });
				return officePdfAnnotate(created, state).then(function() { return created; });
			});
		});
	}).then(function(doc) {
		return doc.save();
	}).then(function(bytes) {
		$.ajax({
			url: '/manager/office_app/pdf_save',
			type: 'POST',
			dataType: 'json',
			data: { file: state.file, data: officePdfBase64(bytes), timestamp: Date.now() },
			success: function(res) {
				officeWindowBind(win);
				if (!res || res.status !== 'ok') {
					officeStatus(jawnosT('The copy could not be saved.') + (res && res.error ? ' ' + jawnosT(res.error) : ''), true, win);
					return;
				}
				officeStatus(jawnosT('Saved a copy:') + ' ' + res.name, false, win);
				var row = $('<button class="office_file_row hover"></button>')
					.attr({ 'data-file': res.file, 'data-name': res.name, 'data-type': 'pdf', 'data-surface': 'pdf', 'data-size': res.size })
					.append($('<span class="office_file_name"></span>').text(res.name))
					.append($('<span class="office_file_meta"></span>').text(jawnosT('PDF') + ' \u00b7 ' + officeSize(res.size)));
				officePick('#office_files').append(row);
			},
			error: function() {
				officeStatus(jawnosT('The copy could not be saved.'), true, win);
			}
		});
	}).catch(function(err) {
		officeWindowBind(win);
		if (err && err.name === 'EncryptedPDFError') {
			officeStatus(jawnosT('This PDF is encrypted; it cannot be edited here.'), true, win);
		}
		else {
			officeStatus(jawnosT('The copy could not be saved.'), true, win);
		}
	});
}

function officePdfApplyForm(form, name, value) {
	try {
		var field = form.getField(name);
		if (field instanceof window.PDFLib.PDFTextField) { field.setText(String(value)); }
		else if (field instanceof window.PDFLib.PDFCheckBox) { value ? field.check() : field.uncheck(); }
		else if (field instanceof window.PDFLib.PDFRadioGroup) { field.select(String(value)); }
		else if (field instanceof window.PDFLib.PDFDropdown) { field.select(String(value)); }
		else if (field instanceof window.PDFLib.PDFOptionList) { field.select(Array.isArray(value) ? value : [String(value)]); }
	}
	catch (e) { /* a field this copy cannot carry is left as it was */ }
}

function officePdfAnnotate(doc, state) {
	var pages = doc.getPages();
	return doc.embedFont(window.PDFLib.StandardFonts.Helvetica).then(function(font) {
		pages.forEach(function(page, pos) {
			var idx = state.order[pos];
			var delta = state.rotations[idx] || 0;
			if (delta) {
				var base = (page.getRotation() || {}).angle || 0;
				page.setRotation(window.PDFLib.degrees(((base + delta) % 360 + 360) % 360));
			}
			(state.annotations[idx] || []).forEach(function(a) {
				if (a.type === 'text') {
					var lineHeight = a.size * 1.2;
					String(a.text).split(/\r?\n/).forEach(function(line, n) {
						var clean = officePdfWinAnsi(line);
						if (!clean) { return; }
						page.drawText(clean, {
							x: a.x,
							y: a.y - n * lineHeight,
							size: a.size,
							font: font,
							color: window.PDFLib.rgb(0.05, 0.05, 0.05)
						});
					});
				}
				else if (a.type === 'highlight') {
					page.drawRectangle({
						x: a.x, y: a.y, width: a.w, height: a.h,
						color: window.PDFLib.rgb(1, 0.92, 0),
						opacity: 0.35,
						borderWidth: 0
					});
				}
				else if (a.type === 'ink' && a.points.length > 1) {
					for (var i = 1; i < a.points.length; i++) {
						page.drawLine({
							start: { x: a.points[i - 1][0], y: a.points[i - 1][1] },
							end: { x: a.points[i][0], y: a.points[i][1] },
							thickness: a.width || 2,
							color: window.PDFLib.rgb(a.color[0], a.color[1], a.color[2]),
							opacity: 1
						});
					}
				}
			});
		});
	});
}

function officePdfWinAnsi(text) {
	return String(text).replace(/[^\x09\x0A\x0D\x20-\x7E\xA0-\xFF]/g, '?');
}

function officePdfBase64(bytes) {
	var chunk = 0x8000;
	var parts = [];
	for (var i = 0; i < bytes.length; i += chunk) {
		parts.push(String.fromCharCode.apply(null, bytes.subarray(i, i + chunk)));
	}
	return btoa(parts.join(''));
}

function officePdfHex(rgb) {
	var out = '';
	for (var i = 0; i < 3; i++) {
		var v = Math.max(0, Math.min(255, Math.round((rgb[i] || 0) * 255)));
		out += ('0' + v.toString(16)).slice(-2);
	}
	return out;
}


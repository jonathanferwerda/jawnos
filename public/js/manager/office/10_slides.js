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

var officeSlidesEdit = null; // {uuid, version, title, model, activeSlide, dirty, saving, queued, queuedDirty, conflict, dirtySince, saveTimer, presenting, markerOpen, markerCache, markerLoaded}
var officeSlidesPendingSaveCallbacks = [];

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
			if (shape.type !== 'title' && shape.type !== 'text' && shape.type !== 'image') {
				shape.type = 'text';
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

function officeSlidesSetShapeText(model, slideIndex, shapeId, text) {
	if (!model || !Array.isArray(model.slides)) { return false; }
	var slide = model.slides[Math.floor(Number(slideIndex))];
	var shape = officeSlidesFindShape(slide, shapeId);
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
	officeSlidesPendingSaveCallbacks = [];
	officeSlidesEdit = null;
}

function officeSlidesLoadDocument(uuid, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!uuid) {
		officeStatus(jawnosT('The saved presentation could not be loaded.'), true);
		done(false);
		return;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'GET',
		dataType: 'json',
		data: { uuid: uuid },
		success: function(response) {
			var doc = (response && response.document) || {};
			var model = response && response.model;
			if (!response || (response.status && response.status !== 'ok') || !model || !Array.isArray(model.slides)) {
				officeStatus((response && response.error) || jawnosT('The saved presentation could not be loaded.'), true);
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
				markerOpen: false,
				markerCache: null,
				markerLoaded: false
			};
			if (typeof officeRemember == 'function') { officeRemember('slides', officeSlidesEdit.uuid); }
			done(true);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The saved presentation could not be loaded.');
			officeStatus(message, true);
			done(false);
		}
	});
}

// Open a house deck with no loose file behind it (New, the Saved picker, a
// plain open that left off on Presentation).
function officeSlidesOpen(uuid, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	if (typeof officeWriterClose == 'function') { officeWriterClose(); }
	var body = officePreviewBody();
	body.empty().append($('<div id="office_slides_mount"></div>'));
	officeSlidesLoadDocument(uuid, function(ok) {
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
function officeSlidesPreview(file) {
	officeSlidesClose();
	var body = officePreviewBody();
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
		officeSlidesOpen(uuid);
	});

	function importPptx() {
		if (typeof officePptxParse != 'function') {
			officeStatus(jawnosT('The presentation could not be imported.'), true);
			return;
		}
		officeFetch(file, function(buffer) {
			if (typeof officeEnsureZip != 'function') {
				officeStatus(jawnosT('The ZIP library did not load.'), true);
				return;
			}
			officeEnsureZip(function() {
				if (!window.JSZip) {
					officeStatus(jawnosT('The ZIP library did not load.'), true);
					return;
				}
				var loadPromise = null;
				try { loadPromise = window.JSZip.loadAsync(buffer); }
				catch (e) { loadPromise = null; }
				if (!loadPromise || typeof loadPromise.then != 'function') {
					officeStatus(jawnosT('The presentation could not be imported.'), true);
					return;
				}
				loadPromise.then(function(zip) {
					var parsedPromise = null;
					try { parsedPromise = officePptxParse(zip); }
					catch (e) { parsedPromise = null; }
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
						var appointmentUuid = $('#office').attr('data-appointment_uuid')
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
			}, function() {
				officeStatus(jawnosT('The ZIP library did not load.'), true);
			});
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

function officeSlidesShapeImageSrc(shape) {
	if (!shape) { return ''; }
	if (shape.marker && typeof shape.marker.image === 'string') { return shape.marker.image; }
	if (typeof shape.src === 'string') { return shape.src; }
	return '';
}

function officeSlidesRenderStage(stageWrap, editable) {
	var state = officeSlidesEdit;
	var slide = state.model.slides[state.activeSlide] || {};
	var canvas = document.createElement('div');
	canvas.className = 'office_slide_canvas' + (slide.layout === 'title' ? ' office_slides_canvas_title_slide' : '');
	var background = slide.background || (state.model.theme && state.model.theme.background) || '#ffffff';
	canvas.style.background = officeSlidesIsColour(background) ? background : '#ffffff';
	canvas.style.color = (state.model.theme && officeSlidesIsColour(state.model.theme.ink)) ? state.model.theme.ink : '#111827';
	if (slide.layout !== 'blank') {
		var shapes = Array.isArray(slide.shapes) ? slide.shapes : [];
		shapes.forEach(function(shape) {
			if (!shape || typeof shape !== 'object') { return; }
			if (shape.type === 'title' || shape.type === 'text') {
				var holder = document.createElement('div');
				holder.className = 'office_slide_shape ' + (shape.type === 'title' ? 'office_slide_title_shape' : 'office_slide_text_shape');
				holder.setAttribute('data-shape-id', String(shape.id));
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
				}
				else {
					var para = document.createElement('p');
					para.className = shape.type === 'title' ? 'office_slides_title_text' : 'office_slides_body_text';
					para.textContent = String(shape.text || '');
					holder.appendChild(para);
				}
				canvas.appendChild(holder);
			}
			else if (shape.type === 'image') {
				var figure = document.createElement('figure');
				figure.className = 'office_slide_shape office_slide_image_shape';
				figure.setAttribute('data-shape-id', String(shape.id));
				var img = document.createElement('img');
				img.setAttribute('src', officeSlidesShapeImageSrc(shape));
				img.setAttribute('alt', String(shape.alt || ''));
				figure.appendChild(img);
				if (shape.alt) {
					var caption = document.createElement('figcaption');
					caption.textContent = String(shape.alt);
					figure.appendChild(caption);
				}
				canvas.appendChild(figure);
			}
		});
	}
	stageWrap.appendChild(canvas);
	if (editable) {
		var notes = document.createElement('div');
		notes.className = 'office_slides_notes';
		var label = document.createElement('label');
		label.textContent = jawnosT('Speaker notes');
		var area = document.createElement('textarea');
		area.className = 'office_slides_notes_text';
		area.value = String(slide.notes || '');
		area.setAttribute('hint', jawnosT('Speaker notes'));
		area.setAttribute('aria-label', jawnosT('Speaker notes'));
		notes.appendChild(label);
		notes.appendChild(area);
		stageWrap.appendChild(notes);
	}
	return canvas;
}

function officeSlidesMarkerPaint() {
	var grid = $('#office_slides_mount .office_slides_marker_grid').first();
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
	if (!state) { return; }
	if (state.markerLoaded) { officeSlidesMarkerPaint(); return; }
	var list = [];
	var pending = 2;
	var finish = function() {
		pending--;
		if (pending > 0) { return; }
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
	var mount = $('#office_slides_mount');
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
		toolbar.appendChild(officeSlidesButton('office_slides_present', jawnosT('Present')));
		var exportBtn = officeSlidesButton('office_slides_export', jawnosT('Export PPTX'));
		exportBtn.disabled = !!state.exporting;
		toolbar.appendChild(exportBtn);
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
		var grid = document.createElement('div');
		grid.className = 'office_slides_marker_grid';
		panel.appendChild(grid);
		mount.append(panel);
		officeSlidesMarkerPaint();
	}
}

function layoutsValue(layout) {
	return (layout === 'title' || layout === 'title-body' || layout === 'blank') ? layout : 'title-body';
}

function officeSlidesSyncRailLabel(index) {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[index];
	var span = $('#office_slides_mount .office_slides_thumb[data-slide="' + index + '"] span').first();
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
});

$(document).on('click', '#office_slides_mount .office_slides_exit_present', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	state.presenting = false;
	officeSlidesRender();
});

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

$(document).on('input', '#office_slides_mount textarea.office_slides_notes_text', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	var slide = state.model.slides[state.activeSlide];
	if (!slide) { return; }
	slide.notes = String($(this).val() || '');
	officeSlidesMarkDirty();
});

$(document).on('input', '#office_slides_mount textarea.office_slides_title, #office_slides_mount textarea.office_slides_text', function() {
	var state = officeSlidesEdit;
	if (!state) { return; }
	if (officeSlidesSetShapeText(state.model, state.activeSlide, $(this).attr('data-shape-id'), $(this).val())) {
		officeSlidesMarkDirty();
		officeSlidesSyncRailLabel(state.activeSlide);
	}
});

$(document).on('keydown', '#office_slides_mount', function(e) {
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
	if (!state || state.conflict || state.saving || !state.dirty) { return; }
	officeSlidesClearSaveTimer(state);
	if (state.dirtySince && Date.now() - state.dirtySince >= 10000) {
		officeSlidesSave(false);
		return;
	}
	state.saveTimer = setTimeout(function() {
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
	$('#office_slides_mount .office_slides_save').prop('disabled', !enabled);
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
		$('#office_slides_mount .office_slides_reload').show();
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
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var state = officeSlidesEdit;
	if (!state) { done(false); return; }
	if (state.conflict) { done(false); return; }
	if (state.saving) {
		officeSlidesPendingSaveCallbacks.push(done);
		if (state.dirty) { state.queued = true; state.queuedDirty = true; }
		return;
	}
	if (!manual && !state.dirty) { done(true); return; }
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
				officeSlidesScheduleSave();
			}
			else {
				state.dirty = false;
				state.dirtySince = null;
				officeSlidesCallSaveCallbacks(waiting, true);
			}
		},
		error: function(xhr) {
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
			if (shape && shape.type === 'image' && shape.marker && typeof shape.marker.image === 'string' && shape.marker.image) {
				targets.push(shape);
			}
		});
	});
	var step = function(index) {
		if (index >= targets.length) { onDone(); return; }
		var shape = targets[index];
		var image = shape.marker.image;
		if (/^data:/i.test(image)) {
			shape.src = image;
			delete shape.marker;
			step(index + 1);
			return;
		}
		officeSlidesFetchDataUrl(image, function(dataUrl) {
			if (dataUrl && /^data:image\//i.test(dataUrl) && dataUrl.length <= 2 * 1024 * 1024) {
				shape.src = dataUrl;
				delete shape.marker;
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
	if (!state || state.exporting) { return; }
	officeSlidesSetExporting(true);
	officeSlidesBuildPptxBytes(function(bytes, report) {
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
	if (!state || state.exporting) { return; }
	officeSlidesSetExporting(true);
	officeSlidesBuildPptxBytes(function(bytes, report) {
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
				officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The presentation could not be attached to an email.'), true);
				officeSlidesSetExporting(false);
			}
		});
	});
}

$(document).on('click', '#office_slides_mount .office_slides_export', function() {
	officeSlidesExportPptx();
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

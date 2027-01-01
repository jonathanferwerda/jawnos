function markerMouseMove(e) {
	if (e.pointerType == 'pen') { markerPenSeen = Date.now(); }
	window.mouse = e;
	if (e.pointerType == 'touch' && markerTouches[e.pointerId]) {
		markerTouches[e.pointerId] = { x: e.clientX, y: e.clientY };
		if (markerPinch) { markerPinchMove(); return; }
	}
	if (markerPanning) {
		markerView.x = markerPanning.view_x + (e.clientX - markerPanning.x);
		markerView.y = markerPanning.view_y + (e.clientY - markerPanning.y);
		markerViewClamp();
		markerComposeSoon();
		// the point is taken after the pan, so the readout follows the new view
		markerStatusMoved(markerPointerEvent(e));
		return;
	}
	// the status bar, the brush ring and the ruler ticks follow every move;
	// 04_stage.js gates the readout by frame
	var point = markerPointerEvent(e);
	markerStatusMoved(point);
	// only the pointer that started the stroke may add to it - a palm or a
	// second finger dragging past must not paint
	if (markerStroke.drawing && (markerStroke.pointer_id == undefined || e.pointerId == markerStroke.pointer_id)) {
		// a stylus reports several points between two frames: drawing all of them
		// keeps the line smooth, and markerPointerMove already batches the repaint
		var moves = e.getCoalescedEvents ? e.getCoalescedEvents() : [e];
		if (!moves || moves.length == 0) { moves = [e]; }
		for (var i = 0; i < moves.length; i++) {
			markerPointerMove(markerPointerEvent(moves[i]));
		}
	}
	else if (!markerStroke.drawing && localStorage.getItem('marker_tool') == 'kb') { markerKeyboardPointer(point); }
}

function markerPointerUp(e) {
	if (e.pointerType == 'pen') { markerPenDown = false; markerPenSeen = Date.now(); }
	if (e.pointerType == 'touch') {
		delete markerTouches[e.pointerId];
		if (Object.keys(markerTouches).length < 2) { markerPinch = undefined; }
	}
	if (markerPanning) { markerPanning = undefined; markerPointerCaptured = false; return; }
	// a second finger lifting must not end the stroke that is being drawn
	if (markerStroke.pointer_id != undefined && e.pointerId != markerStroke.pointer_id) { return; }
	markerStroke.pointer_id = undefined;
	markerPointerCaptured = false;
	markerEndStroke();
}

function markerPointerLeave(e) {
	// a captured stroke keeps drawing outside the canvas; otherwise let go
	if (markerPointerCaptured) { return; }
	if (markerStroke.pointer_id != undefined && e.pointerId != markerStroke.pointer_id) { return; }
	markerEndStroke();
	// nothing is being drawn, so neither the ring nor the readout follows the
	// pointer off the canvas
	if (markerStroke.drawing) { return; }
	if (typeof markerSelection !== 'undefined' && markerSelection.drag) { return; }
	markerBrushCursorHide();
	markerStatusPointer(undefined);
}

// the input dropped the pointer (a pen out of range, the window going away):
// finish the stroke as an up would, then let the ring go with it
function markerPointerCancel(e) {
	markerPointerUp(e);
	if (markerStroke.drawing) { return; }
	if (typeof markerSelection !== 'undefined' && markerSelection.drag) { return; }
	markerBrushCursorHide();
	markerStatusPointer(undefined);
}

// pointer events cover mouse, finger and stylus in one place (and let the pen
// report pressure). touch-action none stops the page scrolling or zooming
// when a stroke starts on the canvas.
function markerBindCanvas(canvas) {
	if (markerBoundCanvas === canvas) { return; }
	markerBoundCanvas = canvas;
	canvas.style.touchAction = 'none';
	canvas.addEventListener('pointerdown', markerMouseDown);
	canvas.addEventListener('pointermove', markerMouseMove);
	canvas.addEventListener('pointerup', markerPointerUp);
	canvas.addEventListener('pointercancel', markerPointerCancel);
	canvas.addEventListener('pointerleave', markerPointerLeave);
	canvas.addEventListener('wheel', markerWheel, { passive: false });
	canvas.addEventListener('gesturestart', markerGestureStart, { passive: false });
	canvas.addEventListener('gesturechange', markerGestureChange, { passive: false });
	canvas.addEventListener('gestureend', markerGestureEnd, { passive: false });
	canvas.addEventListener('contextmenu', function(e) { e.preventDefault(); });
}

function markerInit(whiteboard) {

	if (whiteboard == undefined) {
		whiteboard = 'whiteboard';
	}
	var canvas = document.getElementById(whiteboard);
	if (!canvas) { return; }
	whiteboard_ctx = canvas.getContext('2d');

	// a different canvas element means a brand new window, so start fresh
	if (markerCanvas !== canvas) {
		markerCanvas = canvas;
		markerLayers = [];
		markerLayerActive = 0;
		markerSprites = {};
		markerHistoryClear();
		markerSessionUuid = undefined;
		markerSessionName = undefined;
		markerSessionRestored = false;
		markerView = { scale: 1, x: 0, y: 0 };
		markerAutosaveDirty = false;
		// the selection, the cached canvas box and the ring belong to the canvas
		// that went away with the old window
		if (typeof markerSelectionReset === 'function') { markerSelectionReset(); }
		markerCanvasBoxForget();
	}
	// the visible canvas follows the window (and the rails); the layers are the
	// document and keep their own size, so resizing or zooming never resamples
	// the art
	markerToolboxApply();
	markerWheelModeApply();
	markerZoomDisplay();
	// the stage sizes the rulers and the overlay, applies the rails and installs
	// the resize observer and the slider readouts
	markerStageInit();
	markerCanvasResize();
	if (markerLayers.length == 0) {
		markerLayers.push(markerFirstLayer());
		markerLayerActive = 0;
	}
	markerLastPoint = undefined;
	markerPreview = undefined;
	// the brush sliders are read once here, so a pointer move never reads them
	markerSettingsLoad();
	var doc = markerDocSize();
	if (canvas.width > 0 && (doc.w != canvas.width || doc.h != canvas.height)) { markerViewFit(); }
	markerToolSetup();
	markerBindCanvas(canvas);
	markerLayerList();
	markerCompose();
	markerStageRefresh();
	// last: a restored session's layer sizes become the document, and its
	// callback in marker.js refreshes the stage again once they have
	markerSessionRestoreLast();
	// fill the AI fold's model picker with what the house can reach; an empty list
	// is not fatal, the edit still goes with the role's configured model
	markerAiModeApply();
	markerAiModelsLoad();
}

$(document).on('click', '.marker_stylus_toggle', function() {
	var toggle = $(this).attr('toggle');
	if (toggle == 'on') {
		toggle = 'off';
	} else {
		toggle = 'on';
	}
	$(this).attr('toggle', toggle);
	markerStylusDisplay();
	settingSetter({ 'app': 'marker', 'setting': 'stylus_toggle', 'value': toggle });
});

$(document).on('click', '#marker_colour_add', function() {
	var uuid = crypto.randomUUID();
	var new_colour = marker.selected_marker_colour;
	$('#marker_kit').append('<input uuid="' + uuid + '" type="color" style="width:45%;" class="marker_colour" value="' + new_colour + '" />' +
		'<button class="marker_colour_remove" uuid="' + uuid + '">-</button>');
	marker.selected_marker_colour_uuid = uuid;
	marker.selected_marker_colour = $('.marker_colour[uuid="' + uuid + '"]').val();
	$('.marker_colour').each(function(i,v) { $(v).attr('status', 'inactive') });
	$('.marker_colour[uuid="' + uuid + '"]').attr('status', 'active');
	markerColourSaver()
});

$(document).on('click', '.marker_colour_remove', function() {
	var uuid = $(this).attr('uuid');
	if ($('.marker_colour').length > 0) {
		// the swatch and its button share a cell, so remove the cell rather than
		// whichever element happens to follow the button
		var cell = $(this).closest('.marker_colour_cell');
		if (cell.length > 0) { cell.remove(); }
		$('.marker_colour[uuid="' + uuid + '"]').remove();
		$('.marker_colour_remove[uuid="' + uuid + '"]').remove();
		$('.marker_colour').each(function(i,v) { $(v).attr('status', 'inactive') });
		var last = $('.marker_colour').last();
		if (last.length > 0) {
			last.attr('status', 'active');
			marker.selected_marker_colour = last.val();
			marker.selected_marker_colour_uuid = last.attr('uuid');
		}
	}
	markerColourSaver();
});

function markerColourSaver() {
	var colours = [];
	$('.marker_colour').each(function(i,v) {
		var uuid = $(v).attr('uuid');
		var colour = $(v).val();
		colours.push({ uuid: uuid, colour: colour });
	});
	var jColours = JSON.stringify(colours);
	settingSetter({ 'app': 'marker', 'setting': 'colours', 'value': jColours });
	return colours;
}

function markerToolSetup() {
	var tool = localStorage.getItem('marker_tool') || 'pencil';
	var erase = localStorage.getItem('marker_erase') == 'on';
	// the old Marker tool is the pencil, and the old Eraser is the pencil with erase on
	if (tool == 'marker') { tool = 'pencil'; }
	if (tool == 'eraser') { tool = 'pencil'; erase = true; }
	if (['pencil','brush','spray','blur','fill','kb','sample','select','lasso','move'].indexOf(tool) == -1) { tool = 'pencil'; }
	localStorage.setItem('marker_tool', tool);
	localStorage.setItem('marker_erase', erase ? 'on' : 'off');
	$('.marker_tool[tool]').removeClass('selected');
	$('.marker_tool[tool="' + tool + '"]').addClass('selected');
	// a selection tool has no brush to ring; a brush's ring comes back on the
	// next move over the canvas
	if (tool == 'select' || tool == 'lasso' || tool == 'move') { markerBrushCursorHide(); }
	markerToolEraseDisplay(erase);
	markerStylusDisplay();
}

function markerToolEraseDisplay(erase) {
	var toggle = $('.marker_erase_toggle');
	toggle.attr('erase', erase ? 'on' : 'off');
	if (erase) {
		toggle.addClass('selected');
		toggle.css('background-color', 'rgba(255,255,255,0.4)');
	}
	else {
		toggle.removeClass('selected');
		toggle.css('background-color', '');
	}
}

$(document).on('click', '.marker_tool', function() {
	var tool = $(this).attr('tool');
	if (!tool) { return; }
	localStorage.setItem('marker_tool', tool);
	// the highlights and the brush ring follow the click at once
	markerToolSetup();
});

$(document).on('click', '.marker_erase_toggle', function() {
	var erase = !(localStorage.getItem('marker_erase') == 'on');
	localStorage.setItem('marker_erase', erase ? 'on' : 'off');
	markerToolEraseDisplay(erase);
});

// ---- layer panel -------------------------------------------------------

$(document).on('click', '.marker_layer_row', function() {
	var index = numeral($(this).attr('index')).value();
	markerLayerActive = index;
	markerLayerList();
	if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
});

$(document).on('click', '.marker_layer_eye', function(e) {
	e.stopPropagation();
	var row = $(this).closest('.marker_layer_row');
	var layer = markerLayerByUuid(row.attr('uuid'));
	if (!layer) { return; }
	markerHistoryPush(markerStructureRecord());
	layer.visible = !layer.visible;
	markerLayerList();
	markerCompose();
	markerAutosaveSoon();
});

$(document).on('dblclick', '.marker_layer_name', function(e) {
	e.stopPropagation();
	var row = $(this).closest('.marker_layer_row');
	var layer = markerLayerByUuid(row.attr('uuid'));
	if (!layer) { return; }
	jawnosPrompt('Layer name', layer.name, function (name) {
		if (name) {
			layer.name = name;
			markerLayerList();
			if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
		}
	});
});

$(document).on('click', '.marker_layer_add', function() {
	markerHistoryPush(markerStructureRecord());
	markerLayers.push(markerNewLayer());
	markerLayerActive = markerLayers.length - 1;
	markerLayerList();
	if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
	markerCompose();
	markerAutosaveSoon();
});

$(document).on('click', '.marker_layer_delete', function() {
	var b = $(this);
	var layer = markerActiveLayer();
	if (markerLayers.length <= 1 || !layer) { return; }
	// Armed delete (Ferwerda Charm): the first press turns the button red and
	// labels it, the second press deletes the layer.
	jawnosArmDelete(b, function() {
		markerHistoryPush(markerStructureRecord());
		markerLayers.splice(markerLayerActive, 1);
		markerLayerActive = Math.min(markerLayerActive, markerLayers.length - 1);
		markerLayerList();
		if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
		markerCompose();
		markerAutosaveSoon();
	}, { label: 'Press again to delete the layer' });
});

$(document).on('click', '.marker_layer_up', function() {
	if (markerLayerActive >= markerLayers.length - 1) { return; }
	markerHistoryPush(markerStructureRecord());
	markerSwapLayers(markerLayerActive, markerLayerActive + 1);
});

$(document).on('click', '.marker_layer_down', function() {
	if (markerLayerActive <= 0) { return; }
	markerHistoryPush(markerStructureRecord());
	markerSwapLayers(markerLayerActive, markerLayerActive - 1);
});

$(document).on('click', '.marker_layer_front', function() {
	if (markerLayerActive >= markerLayers.length - 1) { return; }
	markerHistoryPush(markerStructureRecord());
	var layer = markerLayers.splice(markerLayerActive, 1)[0];
	markerLayers.push(layer);
	markerLayerActive = markerLayers.length - 1;
	markerLayerList();
	if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
	markerCompose();
	markerAutosaveSoon();
});

// the palette's transforms act on the layer selected in the list above, not on
// the whole drawing - the number box is shared, exactly like the palette's
$(document).on('click', '.marker_transform', function() {
	markerLayerTransform($(this).attr('duty'), $('.marker_transform_input').val());
});

// ---- undo / redo / sessions -------------------------------------------

$(document).on('click', '.marker_undo', function() { markerUndo(); });
$(document).on('click', '.marker_redo', function() { markerRedoStep(); });

$(document).on('click', '.marker_new_board', function() {
	jawnosConfirm('Start a new drawing?', function() {
		markerLayers = [markerNewLayer('Layer 1')];
		markerLayerActive = 0;
		markerSessionUuid = undefined;
		markerSessionName = undefined;
		markerHistoryClear();
		markerLayerList();
		if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
		markerCompose();
		// a new board should not come back from the working copy either
		markerAutosaveDirty = true;
		markerAutosaveNow();
	});
});

$(document).on('click', '.marker_zoom_in', function() { markerZoomCentre(1.25); });
$(document).on('click', '.marker_zoom_out', function() { markerZoomCentre(1 / 1.25); });
$(document).on('click', '.marker_zoom_fit', function() { markerViewFit(); });
$(document).on('click', '#marker_toolbox_hide', function() { markerToolboxToggle(true, 'left'); });
$(document).on('click', '#marker_toolbox_show', function() { markerToolboxToggle(false, 'left'); });
$(document).on('click', '#marker_toolbox_right_hide', function() { markerToolboxToggle(true, 'right'); });
$(document).on('click', '#marker_toolbox_right_show', function() { markerToolboxToggle(false, 'right'); });
$(document).on('click', '#marker_wheel_mode', function() {
	localStorage.setItem('marker_wheel_zoom', markerWheelZoomMode() ? 'off' : 'on');
	markerWheelModeApply();
});

$(document).on('click', '.marker_session_save', function() { markerSessionSave(); });
$(document).on('click', '.marker_session', function() { markerSessionOpen($(this).attr('uuid')); });

$(document).on('click', '.marker_session_delete', function(e) {
	e.stopPropagation();
	var row = $(this).closest('.marker_session');
	$.ajax({
		url: '/manager/marker/session/delete',
		type: 'POST',
		data: { session_uuid: row.attr('uuid'), app: '' },
		success: function(response) { markerSessionPanel((response && response.sessions) || []); }
	});
});

// the right rail holds #marker_sessions, so the panel is filled directly on
// open (markerStageInit) rather than waiting for a keyboard command to create
// its container, as it used to
var record_marker;
$(document).on('click', '.record_marker', function() {
	jpCanvas();
	
});


var play_marker;
$(document).on('click', '.play_marker', function() {
	var p = $(this);
	var c = p.closest('#marker_toolbox').find('.flipbook_interval').val();
	clearInterval(play_marker);
	var movement = p.attr('movement');
	if (play_marker) {
		clearInterval(play_marker);
		play_marker = undefined;
	}
	else {
		play_marker = setInterval(function() {
			$('.flipbook[movement="' + movement + '"]').trigger('click');
		},c);
	}
});

function markerInfoGrabber() {
	// the saved blob keeps the keys it always had; the two slider numbers come
	// from the cached settings, not from the DOM
	var info = {
		tool: localStorage.getItem('marker_tool'),
		transparency: (marker.selected_marker_transparency == undefined ? 1 : marker.selected_marker_transparency),
		colour: $('.marker_colour').first().val() || 'navy',
		size: marker.selected_marker_size,
		flipbook_interval: $('#flipbook_interval').val()
	};
	return info;
}

// Save the drawing into the portfolio under `app`. The Save button and Ctrl+S
// both come through here.
function markerPortfolioSave(app) {
	var timestamp = Date.now();
	// save the document, at document resolution - not the zoomed in view
	var img = markerFlatten().toDataURL('image/png');
	var paper = 'paper_' + timestamp;
	var marker = markerInfoGrabber();
	$.ajax({
		url: '/manager/marker/save',
		type: 'POST',
		data: {
			timestamp: timestamp,
			paper: paper,
			img: img,
			marker: JSON.stringify(marker),
			browser_tab_id: bti,
			app: app
		},
		success: function(portfolio) {
			portfolioMaker(JSON.parse(portfolio || []));
		}
	});

	say_it('saved!');
}

$(document).on('click', '.save_marker', function() {
	markerPortfolioSave(topWindow('marker'));
});

// Ctrl+S files the drawing the way Save does. A Marker opened over no app has
// nothing to file under, so ask for the app's name first.
function markerSaveShortcut() {
	var app = topWindow('marker');
	if (app) { markerPortfolioSave(app); return; }
	jawnosPrompt(jawnosT('App name'), '', function (name) {
		if (!name) { return; }
		markerPortfolioSave(name);
	});
}

$(document).on('click', '.paper', function() {
	var canvas = document.getElementById("whiteboard");
	var ctx = markerActiveContext();
	var image = new Image();
	image.onload=function(){
		markerHistoryWholeLayer();
		var size = markerDocSize();
		ctx.save();
		ctx.globalAlpha = numeral($('#marker_transparency').val() || 1).value();
		ctx.drawImage(image, 0, 0, size.w || canvas.width, size.h || canvas.height);
		ctx.restore();
		markerCompose();
		markerAutosaveSoon();
	};
	image.src = $(this).attr('src');
});

function portfolioMaker(portfolio) {
	page_number = (Number(page_number) + 1);
	var list = $('#portfolio');
	list.html('');
	if (!portfolio) { portfolio = []; }
	// newest first, so the drawing just saved is the first one in the rail
	portfolio = portfolio.sort(function(a, b) {
		return b['timestamp'] - a['timestamp'];
	});
	$.each(portfolio, function(i, v) {
		var files = [];
		try { files = JSON.parse(v.file) || []; } catch (err) { files = []; }
		$.each(files, function(ir, vr) {
			if (vr['type'] != 'image') { return; }
			// the delete handler and the click-to-load handler both read these
			// attributes, so the button and the picture carry the same ones
			var remove = $('<button class="marker_delete">D</button>');
			remove.attr('app_uuid', v['uuid']).attr('file_uuid', vr['uuid']).attr('app', v['app']).attr('timestamp', v['timestamp']);
			var image = $('<img class="paper">');
			image.attr('app_uuid', v['uuid']).attr('file_uuid', vr['uuid']).attr('app', v['app']).attr('timestamp', v['timestamp']);
			image.attr('src', '/file_open?file=' + encodeURIComponent(vr['f']) + '&timestamp=' + encodeURIComponent(vr['server_time']));
			list.append(remove);
			list.append(image);
		});
	});
	if (list.children().length == 0) { list.html('<i>nothing saved yet</i>'); }
}

var selected_image = 0;
$(document).on('click', '.flipbook', function() {
	var movement = $(this).attr('movement');
	var canvas = document.getElementById('whiteboard');
	var image = new Image();
	var ctx = markerActiveContext();
	var p = $('.paper');
	var total = p.length;
	if (movement == 'back') {
		if (selected_image <= 0) {
			selected_image = total;
		}
		else {
			selected_image = Number(selected_image) - 1;
		}

	}
	else if (movement == 'forward') {
		if (selected_image >= total) {
			selected_image = 0;
		}
		else {
			selected_image = Number(selected_image) + 1;
		}

	}
	image.onload=function(){
		markerHistoryWholeLayer();
		var size = markerDocSize();
		ctx.save();
		ctx.globalAlpha = numeral($('#marker_transparency').val() || 1).value();
		ctx.drawImage(image, 0, 0, size.w || canvas.width, size.h || canvas.height);
		ctx.restore();
		markerCompose();
		markerAutosaveSoon();
	};
	if (p[selected_image]) {
		image.src = p[selected_image].src;
	}
});

$(document).on('click', '.marker_delete', function() {
	var a = $(this);
	var timestamp = $(this).attr('timestamp');
	var file_uuid = $(this).attr('file_uuid');
	var app_uuid = $(this).attr('app_uuid');
	var app = $(this).attr('app');
	var server_time = a.attr('server_time');
	var armed = a.attr('armed');
	if (armed == 'yes') {
		$.ajax({
			url: '/manager/marker/delete',
			type: 'POST',
			data: { app_uuid: app_uuid, file_uuid: file_uuid, app: app },
			success: function(response) {
				$('.paper[file_uuid="' + file_uuid + '"][app_uuid="' + app_uuid + '"]').remove();
				$('.marker_delete[file_uuid="' + file_uuid + '"][app_uuid="' + app_uuid + '"]').remove();
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}
});

$(document).on('click','#marker_pause', function() {
	var b = $(this);
	var app = b.attr('app');
	if (we['rec'][app].state == 'recording') {
		we['rec'][app].pause();
		b.attr('src', '/images/make believe/delay_button.png');
	}
	else {
		we['rec'][app].resume();
		b.attr('src', '/images/make believe/pause.png');
	}
});

var markerVideoInterval = null;
function markerDragger(id,status) {
	var wind = $('#' + id);

	if (wind.find('#whiteboard').length >= 1) {
		var canvas = document.getElementById('whiteboard');
		var wb = $('#whiteboard');
		var white = wb.offset();
		white['width'] = wb.width();
		white['height'] = wb.height();
		white['centre'] = [ white['width'] / 2 + white['left'], white['height'] / 2 + white['top'] ];
		if (status == 'drag') {
			$('#marker_targeting').css({ 'left': white['centre'][0], 'top': white['centre'][1], 'position': 'fixed' }).show();
		}
		else if (status == 'stop') {
			var elements = document.elementsFromPoint(white['centre'][0], white['centre'][1]);
			$.each(elements, function(i,v) {
				if (($(v).is('video') && $(v).is(':visible'))  ) {
					var fps = $('#flipbook_interval').val();
					clearInterval(markerVideoInterval);
					v.onpause = function() {
						clearInterval(markerVideoInterval);
					};
					v.onended = function() {
						clearInterval(markerVideoInterval);
					}
					markerVideoInterval = setInterval(function() {
						// stop mirroring if the video went away, and don't draw
						// offscreen while the tab is hidden
						if (!document.body.contains(v)) { clearInterval(markerVideoInterval); return; }
						if (document.hidden) { return; }
						var doc = markerDocSize();
						markerActiveContext().drawImage(v, 0, 0, doc.w, doc.h);
						markerComposeSoon();
					}, 1000 / fps);
				}
				else if (($(v).is('img') && $(v).is(':visible')) && ($(v).attr('id') == 'video' || $(v).hasClass('detail_image') || $(v).attr('id') == 'main_image') ) {
					var image = new Image();
					image.onload=function(){
						markerHistoryWholeLayer();
						var doc = markerDocSize();
						markerActiveContext().drawImage(image, 0, 0, doc.w, doc.h);
						markerCompose();
						markerAutosaveSoon();
					};
					image.src = $(v).attr('src');
				}
				else if (($(v).is('canvas')) && !$(v).hasClass('background')) {
					var cid = $(v).attr('id');
					var cv = document.getElementById(cid);
					var img = cv.toDataURL('image/png');
					var image = new Image();
					image.onload=function(){
						markerHistoryWholeLayer();
						var doc = markerDocSize();
						markerActiveContext().drawImage(image, 0, 0, doc.w, doc.h);
						markerCompose();
						markerAutosaveSoon();
					};
					image.src = img;
				}
				else {
					return true;
				}
			});
			$('#marker_targeting').hide();
		}
	}
}

$(document).on('click', '#marker_gallery', function() {
	var app = topWindow('marker');
	$.ajax({
		url: '/manager/marker/gallery',
		type: 'GET',
		data: { timestamp: timestamp, app: app },
		success: function(response) {
			jawnosAlert(response.html);
		}
	});
});

// ---- AI editing ---------------------------------------------------------
// The AI fold sends the active layer, or the crop around the selection, to the
// image-editing model and paints the answer onto a new layer, so the original
// stays and undo can take the new layer away again. A request can run for
// minutes, so the fold keeps its handle: Cancel stops it, and the status line
// names the model that answered when it lands.

var markerAiRequest = null;

// Fill the AI fold's model picker: one optgroup per provider the house lists, an
// option per image-editing model. A provider without a key is shown disabled and
// says so, and a paid model says so, so the person can see what Configure would
// unlock before choosing. The configured model is selected when it is offered,
// else the first reachable one; with nothing reachable the picker stays empty and
// the edit falls back to the role's configured model on the server.
function markerAiMode() {
	var v = $('#marker_ai_mode').val();
	return v === 'text' ? 'text' : 'image';
}

// The mode picker chooses which catalogue fills the model list: an image model
// for Image generation, the chat models for Text API (defaulting to the Guide's
// model, which the house setting names).
function markerAiModelPick(data) {
	if (markerAiMode() === 'text') {
		return {
			groups: (data && data.text_groups) || [],
			configured: (data && data.text_configured) || (data && data.guide_model) || ''
		};
	}
	return { groups: (data && data.groups) || [], configured: (data && data.configured) || '' };
}

function markerAiNsfwOn() {
	return $('#marker_ai_nsfw').is(':checked');
}

function markerAiModelsFill(data, groups, configured, preferred) {
	var select = $('#marker_ai_model');
	if (!select.length) { return; }
	select.empty();
	if (!groups) { groups = (data && data.groups) || []; }
	var nsfw = markerAiNsfwOn();
	var firstReady = '';
	for (var i = 0; i < groups.length; i++) {
		var group = groups[i] || {};
		var models = group.models || [];
		if (!models.length) { continue; }
		var optgroup = $('<optgroup>').attr('label', group.label || group.id || '');
		for (var j = 0; j < models.length; j++) {
			var m = models[j] || {};
			if (!m.value) { continue; }
			if (nsfw && (m.caps || []).indexOf('nsfw') < 0) { continue; }
			var label = m.label || '';
			if (!label) {
				label = m.name || m.value;
				if (m.paid) { label += ' ' + jawnosT('(paid)'); }
			}
			if (!m.ready) { label += ' ' + jawnosT('(key needed)'); }
			var option = $('<option>').val(m.value).text(label).attr('data-caps', (m.caps || []).join(' '));
			if (!m.ready) { option.prop('disabled', true); }
			else if (!firstReady) { firstReady = m.value; }
			optgroup.append(option);
		}
		if (optgroup.children().length) { select.append(optgroup); }
	}
	if (nsfw && !select.find('option').length) {
		select.append($('<option>').val('').text(jawnosT('No NSFW model is available')).prop('disabled', true));
	}
	if (configured === undefined) { configured = (data && data.configured) || ''; }
	if (configured && select.find('option').filter(function() { return this.value === configured && !this.disabled; }).length) {
		select.val(configured);
	}
	else if (preferred && select.find('option').filter(function() { return this.value === preferred && !this.disabled; }).length) {
		select.val(preferred);
	}
	else if (firstReady) {
		select.val(firstReady);
	}
	else {
		select.val('');
	}
	if (typeof window.jawnosModelPickerScan === 'function') { window.jawnosModelPickerScan(select[0]); }
	if (typeof window.jawnosModelPickerSync === 'function') { window.jawnosModelPickerSync(select[0]); }
}

var markerAiModelData = null;

function markerAiModelsLoad() {
	var select = $('#marker_ai_model');
	if (!select.length) { return; }
	$.ajax({
		url: '/manager/marker/ai/models',
		type: 'GET',
		dataType: 'json',
		success: function(data) {
			if (data && data.ok) {
				markerAiModelData = data;
				markerAiRefillModels();
			}
		}
	});
}

function markerAiNsfwStatus() {
	if (!markerAiNsfwOn() || ($('#marker_ai_model').val() || '')) { return; }
	markerAiStatus(jawnosT('No NSFW model is available. Turn NSFW off, or add one under Configure, Plat, AI, NSFW models.'), true);
}

function markerAiRefillModels(keepCurrent) {
	var data = markerAiModelData || {};
	var pick = markerAiModelPick(data);
	var preferred = keepCurrent ? ($('#marker_ai_model').val() || '') : '';
	markerAiModelsFill(data, pick.groups, pick.configured, preferred);
	if (markerAiMode() === 'image') { markerAiImageCapApply(); }
	markerAiNsfwStatus();
}

// The chosen image model decides what the fold offers: an image-editing model
// changes the open drawing (with the change slider), while a text-to-image
// model (Cloudflare's free Flux and Phoenix models, for instance) generates a
// new picture and needs no change slider. A model with no caps on record keeps
// the editing wording, so a custom configured model still reads as before.
function markerAiImageChosenEdit() {
	var caps = ($('#marker_ai_model option:selected').attr('data-caps') || '').split(/\s+/);
	if (caps.indexOf('image') >= 0 && caps.indexOf('image-edit') < 0) { return false; }
	return true;
}

function markerAiImageCapApply() {
	if (markerAiMode() === 'text') { return; }
	var edit = markerAiImageChosenEdit();
	$('#marker_ai_strength_row').toggle(edit);
	$('#marker_ai_prompt_label').text(edit ? jawnosT('Describe the change') : jawnosT('Describe the picture'));
	$('#marker_ai_prompt')
		.attr('placeholder', edit ? jawnosT('Make it sunny, or add a beard') : jawnosT('Draw a red circle, or a cat'))
		.attr('hint', edit ? jawnosT('Describe how the AI should change the drawing') : jawnosT('Describe the picture the AI should generate'));
	$('.marker_ai_edit')
		.text(edit ? jawnosT('Edit with AI') : jawnosT('Generate with AI'))
		.attr('hint', edit ? jawnosT('Edit the selected area, or the whole layer, with AI') : jawnosT('Generate a picture on a new layer with the AI'));
	$('#marker_ai_cancel')
		.text(jawnosT('Cancel'))
		.attr('hint', jawnosT('Stop the AI edit'));
	$('#marker_ai_status')
		.text(edit ? jawnosT('Edits land on a new layer, so the original stays.') : jawnosT('A generated picture lands on a new layer, so the original stays.'))
		.css('color', '');
}

// What the fold says and shows depends on the mode: Text API draws a whole
// picture step by step with a chat model, so the change slider is not offered
// and Cancel reads Stop. The button keeps its marker_ai_edit class, which the
// Guide and the voice click.
function markerAiModeApply() {
	var text = markerAiMode() === 'text';
	if (markerAiModelData) { markerAiRefillModels(false); }
	if (!text) { markerAiImageCapApply(); markerAiNsfwStatus(); return; }
	$('#marker_ai_strength_row').toggle(false);
	$('#marker_ai_prompt_label').text(jawnosT('Describe the picture'));
	$('#marker_ai_prompt')
		.attr('placeholder', jawnosT('Draw a stick figure of a cat'))
		.attr('hint', jawnosT('Describe the picture the AI should draw'));
	$('.marker_ai_edit')
		.text(jawnosT('Draw with AI'))
		.attr('hint', jawnosT('Draw the picture on a new layer, step by step, with the AI'));
	$('#marker_ai_cancel')
		.text(jawnosT('Stop'))
		.attr('hint', jawnosT('Stop the drawing'));
	$('#marker_ai_status')
		.text(jawnosT('Drawings land on a new layer, step by step; Ctrl+Z steps back through the AI\'s operations.'))
		.css('color', '');
	markerAiNsfwStatus();
}

$(document).on('change', '#marker_ai_mode', function() {
	markerAiModeApply();
});

$(document).on('change', '#marker_ai_model', function() {
	markerAiImageCapApply();
});

$(document).on('change', '#marker_ai_nsfw', function() {
	markerAiRefillModels(true);
	if (markerAiMode() === 'image') { markerAiImageCapApply(); }
	else { $('#marker_ai_status').text(jawnosT('Drawings land on a new layer, step by step; Ctrl+Z steps back through the AI\'s operations.')).css('color', ''); }
	markerAiNsfwStatus();
});

function markerAiStatus(text, failed) {
	$('#marker_ai_status').text(text).css('color', failed ? '#e5484d' : '');
}

// the fold's in-flight state: Edit is unavailable until the answer lands (or
// the person cancels), and Cancel is only there while a request is open
function markerAiBusy(busy) {
	$('.marker_ai_edit').prop('disabled', !!busy);
	$('#marker_ai_cancel').toggle(!!busy);
}

$(document).on('click', '.marker_ai_cancel', function() {
	// a plan being played back stops where it stands; a request still on the
	// wire is aborted
	if (typeof markerAgentStop === 'function' && markerAgentStop()) { return; }
	var request = markerAiRequest;
	if (!request) { return; }
	markerAiRequest = null;
	request.abort();
	markerAiBusy(false);
	markerAiStatus(jawnosT('The AI edit was cancelled.'), false);
});

$(document).on('click', '.marker_ai_edit', function() {
	var mode = markerAiMode();
	var prompt = $('#marker_ai_prompt').val() || '';
	prompt = prompt.replace(/^\s+|\s+$/g, '');
	if (!prompt) {
		var msg;
		if (mode === 'text') { msg = jawnosT('Describe the picture the AI should draw.'); }
		else if (!markerAiImageChosenEdit()) { msg = jawnosT('Describe the picture the AI should generate.'); }
		else { msg = jawnosT('Describe how the AI should change the drawing.'); }
		markerAiStatus(msg, true);
		return;
	}
	if (markerAiNsfwOn() && !($('#marker_ai_model').val() || '')) {
		markerAiStatus(jawnosT('No NSFW model is available. Turn NSFW off, or add one under Configure, Plat, AI, NSFW models.'), true);
		return;
	}
	var layer = markerActiveLayer();
	if (!layer) { return; }
	var rect;
	// snapshot the mask while the selection is still live: a selection cleared
	// or redrawn during the request must not change the shape the answer is
	// cut to. A no-selection edit leaves the snapshot undefined, so a stale
	// mask can never clip a whole-layer answer.
	var maskSnapshot;
	if (typeof markerSelection !== 'undefined' && markerSelection.active && markerSelection.mask) {
		if (typeof markerSelectionAnchor === 'function' && markerSelection.floating) { markerSelectionAnchor(); }
		rect = markerSelectionClipRect(layer);
		if (rect && markerSelection.mask) {
			maskSnapshot = document.createElement('canvas');
			maskSnapshot.width = rect.w;
			maskSnapshot.height = rect.h;
			maskSnapshot.getContext('2d').drawImage(markerSelection.mask, rect.x, rect.y, rect.w, rect.h, 0, 0, rect.w, rect.h);
		}
	}
	else {
		rect = { x: 0, y: 0, w: layer.canvas.width, h: layer.canvas.height };
	}
	if (!rect) { return; }
	var crop = document.createElement('canvas');
	crop.width = rect.w;
	crop.height = rect.h;
	crop.getContext('2d').drawImage(layer.canvas, rect.x, rect.y, rect.w, rect.h, 0, 0, rect.w, rect.h);
	var data = crop.toDataURL('image/png');
	var value = parseInt($('#marker_ai_strength').val(), 10);
	var model = $('#marker_ai_model').val() || '';
	// a text model revises the plan already on its own layer, when there is one
	var previousOps = null;
	if (mode === 'text' && layer.ai && layer.ai.ops && layer.ai.ops.length) { previousOps = layer.ai.ops; }
	var payload = {
		prompt: prompt,
		image: data,
		strength: (value || 65) / 100,
		width: rect.w,
		height: rect.h,
		app: markerApp(),
		model: model,
		mode: mode,
		nsfw: markerAiNsfwOn() ? 1 : 0
	};
	if (previousOps) { payload.previous_ops = JSON.stringify(previousOps); }
	markerAiBusy(true);
	markerAiStatus(jawnosT('The AI is working…'), false);
	var request = $.ajax({
		url: '/manager/marker/ai/edit',
		type: 'POST',
		dataType: 'json',
		data: payload,
		success: function(r) {
			markerAiRequest = null;
			if (r && r.ok && r.mode === 'text' && r.ops) {
				markerAiStatus(jawnosT('The AI is drawing…'), false);
				if (!markerAgentStart(r.ops, { prompt: prompt, model: r.model || '', rect: rect, replacing: !!previousOps })) {
					markerAiBusy(false);
					markerAiStatus('\u2717 ' + jawnosT('The AI did not draw anything.'), true);
				}
				return;
			}
			markerAiBusy(false);
			if (!r || !r.ok || !r.image) {
				markerAiStatus('\u2717 ' + ((r && r.error) || jawnosT('The AI did not answer.')), true);
				return;
			}
			var img = new Image();
			img.onload = function() {
				var target = rect;
				var doc = markerDocSize();
				// A generated picture (a text-to-image model) is fitted inside the
				// target without stretching, centred; an edited picture fills it,
				// cut to the mask snapshotted when the request went out, not the
				// selection as it stands now: a lasso changes only inside the
				// lasso, while a rectangle is unchanged because its mask is opaque
				// across the whole crop.
				var contain = (r.fit === 'contain');
				var dx = target.x, dy = target.y, dw = target.w, dh = target.h;
				if (contain && img.width > 0 && img.height > 0) {
					var scale = Math.min(target.w / img.width, target.h / img.height);
					dw = img.width * scale;
					dh = img.height * scale;
					dx = target.x + (target.w - dw) / 2;
					dy = target.y + (target.h - dh) / 2;
				}
				var masked = img;
				if (maskSnapshot && !contain) {
					masked = document.createElement('canvas');
					masked.width = target.w;
					masked.height = target.h;
					var mctx = masked.getContext('2d');
					mctx.drawImage(img, 0, 0, target.w, target.h);
					mctx.globalCompositeOperation = 'destination-in';
					mctx.drawImage(maskSnapshot, 0, 0);
					mctx.globalCompositeOperation = 'source-over';
				}
				if (typeof markerSelection !== 'undefined' && markerSelection && markerSelection.active && typeof markerSelectionNone === 'function') { markerSelectionNone(); }
				markerHistoryPush(markerStructureRecord());
				var nl = markerNewLayer('AI: ' + prompt.substring(0, 40));
				nl.canvas.width = doc.w;
				nl.canvas.height = doc.h;
				nl.ctx = nl.canvas.getContext('2d');
				nl.ctx.drawImage(masked, dx, dy, dw, dh);
				nl.sessionDirty = true;
				markerLayers.push(nl);
				markerLayerActive = markerLayers.length - 1;
				markerLayerList();
				if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
				markerCompose();
				markerAutosaveSoon();
				if (r.model) {
					markerAiStatus(contain
						? jawnosT('The AI generated the picture on a new layer. {0} answered.', r.model)
						: jawnosT('The AI changed the drawing on a new layer. {0} answered.', r.model), false);
				}
				else {
					markerAiStatus(contain
						? jawnosT('The AI generated the picture on a new layer.')
						: jawnosT('The AI changed the drawing on a new layer.'), false);
				}
			};
			img.onerror = function() {
				markerAiStatus('\u2717 ' + jawnosT('The AI did not answer.'), true);
			};
			img.src = r.image;
		},
		error: function(xhr, textStatus) {
			// a cancel aborts the request, and its own handler has already put
			// the fold back and said so; the abort must not overwrite that
			if (textStatus == 'abort') { return; }
			markerAiRequest = null;
			markerAiBusy(false);
			markerAiStatus('\u2717 ' + jawnosT('The AI did not answer.'), true);
		}
	});
	markerAiRequest = request;
});

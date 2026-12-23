function debrief_setter() {
	$('#timeshift_viewer').html($('#timeshift').val() + $('#timeshift_scope').val());
}


// A pointer over the dock calls the row back out. The global document mousemove
// that used to sit beside this one only copied the event to an unused global.
$(document).on('mousemove', '#pseudonym_home', function(m) {
	var x = m.originalEvent.clientX;
	var y = m.originalEvent.clientY;
	pseudonymHomeShower(x,y);
});

// The history key of an upgraded field: the author's own key when the app can
// name the document (an email, a note), else the field's id, which the upgrader
// gives it when it has none. Read at the press, not cached: the Notes editor
// reuses one textarea for every note and changes the key as the note changes.
function textEditorHistoryKey(ta) {
	var key = ta.attr('history_key') || '';
	if (key) { return key; }
	var id = ta.attr('id') || '';
	return id ? ('field:' + id) : '';
}

function textareaUpgrader() {
	$('textarea[upgradeable="yes"]').each(function(i,v) {
		if ($(v).attr('upgraded') != 'yes') {
			var ta = $(v);
			var id = ta.attr('id');

			if (ta.attr('id') == undefined || ta.attr('id') == '') {
				id = Math.random().toString(36).substring(2);
				ta.attr('id', id);
			}
			var classList = [];
			$.each(ta[0].classList, function(ic,vc) {
				classList.push(vc);
			});
			var attributes = {};
			$.each(ta[0].attributes, function(ic, vc) {
				attributes[vc.name] = vc.value;
			});

			var placeholder = ta.attr('placeholder');
			var contents = ta.val();
			// A textarea's rows make its height; a contenteditable div has no rows,
			// so keep the height the person was already looking at. Without this the
			// note field collapsed when the editor replaced it.
			// A drawer upgraded before it is shown measures zero, so rows and the
			// textarea's own line box are the fallback.
			var ta_height = ta.outerHeight();
			if (!(ta_height > 0)) {
				var rows = parseInt(ta.attr('rows'), 10);
				if (rows > 0) {
					var line = parseFloat(ta.css('line-height'));
					if (!(line > 0)) { line = (parseFloat(ta.css('font-size')) || 15) * 1.4; }
					ta_height = rows * line
						+ (parseFloat(ta.css('padding-top')) || 0)
						+ (parseFloat(ta.css('padding-bottom')) || 0)
						+ (parseFloat(ta.css('border-top-width')) || 0)
						+ (parseFloat(ta.css('border-bottom-width')) || 0);
				}
			}
			// Claim the field before the request leaves. The answer is async, and a
			// second pass (a restore that draws the window twice) would otherwise
			// start a second editor for the same textarea, so the note appeared
			// more than once. A request that fails gives the claim back.
			ta.attr('upgraded', 'yes');
			$.ajax({
				url: '/manager/text_editor/create',
				type: 'GET',
				data: { id: id, contents: contents, placeholder: placeholder, magic_vars: ta.attr('magic_vars') || '' },
				error: function() { ta.removeAttr('upgraded'); },
				success: function(response) {
					var p_id = response.p_id;
					id = response.id;
					ta.attr('upgraded', 'yes');
					var $prepender = $(response.html);
					ta.before($prepender);
					$.each(classList, function(io, vo) {
						ta.removeClass(vo);
						$('#' + p_id).addClass(vo);
					});
					$.each(attributes, function(io, vo) {
						if (io != 'id' && io != 'class') {

							$('#' + p_id).attr(io, vo);
						}
					});
					if (ta_height > 0) {
						$('#' + p_id).css('min-height', ta_height + 'px');
					}
					// The container is not a scroll box: its heights are all auto, so the
					// overflow only ever clipped. The variable legend lives in the toolbox
					// now and opens upward from there, and nothing may cut it at the edge.
					$prepender.css({ 'overflow':'visible' });
					$(document).on('change', '#' + id, function() {

						var te = textEditorProcessor($('#' + id));
						$('#' + p_id).html(te);
					});
					$(document).on('keyup', '#' + p_id, function(e) {
						var box = $('#' + p_id);
						$('#' + id).val(box.text());
						var hk = textEditorHistoryKey(ta);
						if (hk && typeof jawnosTextNote === 'function') { jawnosTextNote(hk, box.text()); }
						if (e.keyCode != 186) { return; }
						// ${vape}->duration; names the variable outright, so it is eaten
						// without the wand; anything else waits to be asked for
						var word = (box.text().match(/(\S+);$/) || [])[1] || '';
						var named = /\$\{[^}\s]+\}->[A-Za-z0-9_]+$/.test(word) || /\$[A-Za-z_][A-Za-z0-9_]*->[A-Za-z0-9_]+$/.test(word);
						textEditorMagic(box, named);
					});

					ta.hide();
					// the editor exists now; a draft from another device can fill it
					if (typeof jawnosAppDraftHydrate === 'function') { jawnosAppDraftHydrate(ta.attr('app')); }
				}
			});
		}
	});
}

// The toolbox's History button: the same panel the IDE uses, over the rich
// editor. A version is put back through the hidden textarea and the editor's own
// processor, so the words and their formatting stay in step.
$(document).on('click', '.teb_history', function(e) {
	e.preventDefault();
	var tb = $(this).closest('.text_editor_toolbox');
	var source = tb.attr('source_id') || '';
	var ta = $('#' + source);
	if (!ta.length || typeof jawnosTextHistoryShow !== 'function') { return; }
	var key = textEditorHistoryKey(ta);
	if (!key) { return; }
	var box = $('#' + tb.attr('t_id'));
	jawnosTextHistoryShow(key, this, {
		label: ta.attr('placeholder') || '',
		base: '',
		current: function () { return ta.val(); },
		apply: function (text) {
			ta.val(text);
			if (box.length) {
				box.html((typeof textEditorProcessor === 'function')
					? textEditorProcessor(ta)
					: $('<div>').text(text).html().replace(/\n/g, '<br>'));
			}
		}
	});
});

// A leave from the rich editor takes a version even if the typing pause never
// came; the toolbox hides on the same blur.
$(document).on('blur', '.text_editor', function() {
	var source = $(this).attr('source_id') || '';
	var ta = $('#' + source);
	if (!ta.length || typeof jawnosTextSnapshot !== 'function') { return; }
	var key = textEditorHistoryKey(ta);
	if (key) { jawnosTextSnapshot(key, ta.val(), true); }
});

// The toolbox is shown once the editor is being used, not on hover: a toolbar
// that appears under a moving pointer is a button pressed by accident.
$(document).on('focus click', '.text_editor_container', function(e) {
	var source_id = $(this).attr('source_id');
	$('.text_editor_toolbox[source_id="' + source_id + '"]').show();
});

// A click on the padding or the toolbox row is a click meant for the text.
$(document).on('click', '.text_editor_container', function(e) {
	if ($(e.target).closest('.text_editor_toolbox').length == 0 && !$(e.target).closest('.text_editor').length) {
		$(this).find('.text_editor').focus();
	}
});

$(document).on('blur', '.text_editor_container', function(e) {
	if (!$(e.target).closest('.text_editor_container')) {
		var source_id = $(this).attr('source_id');
		$('.text_editor_toolbox[source_id="' + source_id + '"]').hide();
	}
});

$(document).on('click', '.teb_style', function() {
	var ts = $(this);
	var tb = ts.closest('.text_editor_toolbox');
	var id = tb.attr('t_id');
	var ta = $('#' + id);
	var tag = ts.attr('tag');
	var status = ts.attr('status');
	if (status == 'on') {
		status = 'off';
		if (tag) {
			ta.html(ta.html() + '</' + tag + '>');
		}
	} else {
		status = 'on';
		$(this).attr('status', status);
		if (tag) {
			ta.html(ta.html() + '<' + tag + '>');
		}
		if (ts.attr('utility') == 'magic_wand') {
			textEditorMagic(ta);
		}
	}
	ta.focus();
	$(this).attr('status', status);
});

function textEditorMagic(dom, force) {
	var text = dom.html();
	var id = dom.attr('id');
	var container = dom.closest('.text_editor_container');
	var toolbox = container.find('.text_editor_toolbox');
	var wand = toolbox.find('.teb_style[utility="magic_wand"]');
	var source_id = dom.attr('source_id');
	if (wand.attr('status') == 'on' || force) {

		// magic_vars says what ${self} is about here - the appointment the editor
		// sits in, or the quote/invoice and customer the compose was opened for
		var data = { method: 'textAreaMagic', text: text, id: id, source_id: source_id, magic_vars: dom.attr('magic_vars') || '' };

		var jdata = JSON.stringify(data);

		ws['tab'].send(jdata);
	}

}

$(document).on('click', '.text_editor_illusion', function() {
	var tei = $(this);
	var original = tei.attr('original');
	var trick = tei.attr('trick');
	var displaying = tei.attr('displaying');
	if (displaying == 'original') {
		tei.text(trick);
		tei.attr('displaying', 'trick');
	} else {
		tei.text(original);
		tei.attr('displaying', 'original');
	}
});

function textEditorProcessor(text) {

	text = text.replace(/\r\n|\r|\n/g, '<br>');
	if (text == '<br>') {
		text = '';
	}
	return text;
}


// Marker (paint board) shortcuts, kept here with the rest of the key
// handling. Returns true when the key was used, so the keyboard app leaves it
// alone.
function markerShortcut(e) {
	if (typeof markerUndo != 'function') { return false; }
	if ($('#whiteboard').length == 0 || !$('#whiteboard').is(':visible')) { return false; }
	if ($(e.target).is('input, textarea, select, [contenteditable], .text-editor')) { return false; }
	var key = (e.key || '').toLowerCase();
	if (e.ctrlKey || e.metaKey) {
		if (e.altKey) { return false; }
		if (key == 'z') {
			if (e.shiftKey) { markerRedoStep(); } else { markerUndo(); }
			e.preventDefault();
			return true;
		}
		if (key == 'y') { markerRedoStep(); e.preventDefault(); return true; }
		return false;
	}
	// the plain keys only act while the board is the window in front
	var marker_app = $('#whiteboard').closest('.wind').attr('app') || 'marker';
	if (topWindow() != marker_app) { return false; }
	if (key == '+' || key == '=') { markerZoomCentre(1.25); e.preventDefault(); return true; }
	if (key == '-' || key == '_') { markerZoomCentre(1 / 1.25); e.preventDefault(); return true; }
	if (key == '0') { markerViewFit(); e.preventDefault(); return true; }
	return false;
}

// Ctrl+S saves the front app's work. Studio, Marker, the IDE, the magazine
// Editor, Notes and Phone each own a save; one whose work has no name yet asks
// for it first, so the shortcut never writes a record under no app. A dialog
// already on screen keeps the press, so answering a name question cannot open
// a second one.
function workspaceSaveShortcut(e) {
	if (!(e.ctrlKey || e.metaKey) || e.altKey || e.shiftKey) { return false; }
	if ((e.key || '').toLowerCase() != 's') { return false; }
	if ($('.dialog_box:visible').length) { return false; }
	var app = topWindow();
	if (app == 'studio' && typeof studioSave == 'function') {
		e.preventDefault();
		studioSave();
		return true;
	}
	if (app == 'marker' && typeof markerSaveShortcut == 'function') {
		e.preventDefault();
		markerSaveShortcut();
		return true;
	}
	if (app == 'ide' && typeof ideSave == 'function') {
		e.preventDefault();
		ideSave($('#ide_save'));
		return true;
	}
	if (app == 'editor' && typeof editorSaveShortcut == 'function') {
		e.preventDefault();
		editorSaveShortcut();
		return true;
	}
	if (app == 'notes' && typeof notesSaveShortcut == 'function') {
		e.preventDefault();
		notesSaveShortcut();
		return true;
	}
	if (app == 'phone' && typeof phoneSaveShortcut == 'function') {
		e.preventDefault();
		phoneSaveShortcut();
		return true;
	}
	return false;
}

$(document).on('keydown', function(e) {
	var timestamp = Date.now();
	keysPressed[jawnosKeyCode(e)] = { key: e.key, timestamp: timestamp };
	var app = topWindow();
	var dialog = topDialog();
	var win = $('.wind[app="' + app + '"]');

	var movInc = 5;
	if (workspaceSaveShortcut(e)) { return; }
	if (markerShortcut(e)) { return; }
	// Ctrl+Super+K opens the on-screen keyboard; Ctrl+Super+C the calculator.
	if (e.ctrlKey && jawnosSuperKey(e) && !e.altKey && typeof softKbDockOpen == 'function') {
		var dock_key = (e.key || '').toLowerCase();
		if (dock_key == 'k') { softKbDockOpen('letters'); e.preventDefault(); return; }
		if (dock_key == 'c') { softKbDockOpen('calc'); e.preventDefault(); return; }
	}
	if (e.keyCode == 13) {
		// Only a dialog the person can see takes Enter. The alert shell lives in
		// the page all the time and now carries the OK of a house question, so
		// the hidden one must never be the one Enter presses.
		var open_boxes = $('.dialog_box:visible');
		if (open_boxes.length > 0) {
			e.preventDefault();
			open_boxes.last().find('.ok').trigger('click');
			console.log('dialog box showing');
		}
		if (app == 'folders') {
			e.preventDefault();
			if ($(e.target).not('input')) {
				foldersFileOpener()
			}
		}
	}
	else if (e.keyCode == 27) {
		// Only a dialog the person can see takes the Escape. The #alert_dialog
		// shell is a .dialog_box that lives in the manager page all the time
		// (templates/manager.html.ep), hidden until an alert opens; testing the
		// class alone always matched it, so Escape was spent on a hidden dialog
		// and never reached a fullscreen picture.
		var open_dialogs = $('.dialog_box:visible');
		if (open_dialogs.length > 0) {
			e.preventDefault();
			open_dialogs.last().find('.cancel').trigger('click');
		}
		else {
			// Escape puts the app switcher away without choosing: the person
			// changed their mind, and the window they were on stays on top.
			if ($('#app_switcher').is(':visible')) {
				e.preventDefault();
				appSwitcherDismiss();
			}
			// Escape leaves a fullscreen picture. The browser's own handling
			// never runs here: the Music window's shortcut block calls
			// preventDefault for every key, so the page has to leave fullscreen
			// itself.
			var fs = document.fullscreenElement || document.webkitFullscreenElement;
			if (fs) {
				e.preventDefault();
				var out = document.exitFullscreen ? document.exitFullscreen()
					: (document.webkitExitFullscreen ? document.webkitExitFullscreen() : null);
				if (out && out.catch) { out.catch(function () {}); }
			}
			else if (typeof jawnosVideoFullscreenLeave == 'function' && jawnosVideoFullscreenLeave()) {
				e.preventDefault();
			}
			else if (typeof musicFullscreenLeave == 'function' && musicFullscreenLeave()) {
				// A reload restores the player's full-screen view without the
				// browser's top layer; Escape leaves that dress the same way.
				e.preventDefault();
			}
		}
	}
	else if (e.keyCode == 70 && !e.ctrlKey && !e.altKey && !e.metaKey
		&& !$(e.target).is('textarea, select')
		&& !($(e.target).is('input') && $(e.target).attr('type') != 'range')
		&& (document.fullscreenElement || document.webkitFullscreenElement
			|| (typeof musicPseudoFullscreen == 'function' && musicPseudoFullscreen()))) {
		// F leaves a fullscreen picture from here, before any app block: the
		// Music shortcut block below is skipped while a slider has focus or
		// another window is on top, which is exactly when the picture fills the
		// screen. Typing in a field is left alone; a seek or volume slider still
		// counts as a shortcut, not typing. A reload's restored full screen is
		// the dress, not the top layer, so F asks the browser for the real one
		// from here as well (musicPlayerFullscreen).
		e.preventDefault();
		var fs_real = document.fullscreenElement || document.webkitFullscreenElement;
		if (fs_real) {
			var fs_out = document.exitFullscreen ? document.exitFullscreen()
				: (document.webkitExitFullscreen ? document.webkitExitFullscreen() : null);
			if (fs_out && fs_out.catch) { fs_out.catch(function () {}); }
		}
		else if (typeof musicPlayerFullscreen == 'function') { musicPlayerFullscreen(); }
	}
	else if (e.keyCode == 65 && e.ctrlKey == true) {
		if (topWindow() == 'folders') {
			
			e.preventDefault();
			foldersCommand({ command: 'select_all' });
		}
	}
	else if (e.keyCode == 18 && e.ctrlKey == true) {
		startMenuToggle();
	} else if (e.keyCode == 37 && keysPressed[91]) { //left

		if (e.ctrlKey == true) {
			if (win.attr('view') == '') {
				// the window may hang up to half off the side, but the titlebar
				// buttons (top right) have to stay reachable
				var minLeft = -Math.min(win.width() / 2, win.width() - 95);
				var l = numeral(win.css('left')).value() - movInc;
				if (l > minLeft) {
					win.css({ 'left': l });
				}
			}
		}
		else {
			if ($('#app_switcher').is(':visible')) {
				appSwitcher('subtract');
			} else {
				var app = topWindow();
				var win = $('.wind[app="' + app + '"]');
				windowHalfski(win,'left');
			}
		}
	} else if (e.keyCode == 39 && keysPressed[91]) { //right
		if (e.ctrlKey == true) {
			if (win.attr('view') == '') {
				// pushed right the buttons leave the screen first, so a right push
				// stops with the window's right edge still on screen: all three
				// stay visible and clickable
				var maxLeft = $(window).width() - win.width();
				var l = numeral(win.css('left')).value() + movInc;
				if (l < maxLeft) {
					win.css({ 'left': l });
				}
			}
		}
		else {
			if ($('#app_switcher').is(':visible')) {
				appSwitcher();
			} else {
				var app = topWindow();
				var win = $('.wind[app="' + app + '"]');
				windowHalfski(win,'right');
			}
		}
	} else if (e.keyCode == 38 && keysPressed[91]) { //up
		if (e.ctrlKey == true) {
			if (win.attr('view') == '') {
				// a strip of the titlebar (and its buttons) stays on screen
				var l = numeral(win.css('top')).value() - movInc;
				if (l > -18) {
					win.css({ 'top': l });
				}
			}
		}
		else {
			var app = topWindow();
			var win = $('.wind[app="' + app + '"]');
			var timestamp = win.attr('timestamp');
			if (win.attr('view') == 'max') {
				windowRestore(timestamp,app);
			} else {
				windowMaximizer(timestamp, app);
			}
		}
	} else if (e.keyCode == 40 && keysPressed[91]) { //down
		if (e.ctrlKey == true) {
			if (win.attr('view') == '') {
				var topNavbarHeight = numeral(win.find('.top_navbar').css('height')).value();
				var l = numeral(win.css('top')).value() + movInc;
				if (l < $(window).height() - topNavbarHeight) {
					win.css({ 'top': l });
				}
			}
		}
		else {
			var app = topWindow();
			var win = $('.wind[app="' + app + '"]');
			var timestamp = win.attr('timestamp');
			windowMinimizer(timestamp, app);
			topLevelNow($('.wind[app="' + topWindow() + '"]'));
		}
	} else if (e.keyCode == 81 && keysPressed[91]) { //Q
		var app = topWindow();
		var win = $('.wind[app="' + app + '"]');
		var timestamp = win.attr('timestamp');
		closeWindow(timestamp);
	} else if (e.keyCode == 16 && keysPressed[91]) {
		appSwitcher();
	} else if (!$(e.target).is('input') && !$(e.target).is('textarea') && !$(e.target).is('select') && !$(e.target).hasClass('.text_editor') && e.ctrlKey == false && topWindow() == 'music') {
			e.preventDefault();
			if (e.keyCode == 32 && !keysPressed[91]) {
				console.log('space bar');
				$('#play').trigger('click');
			}
			if (e.keyCode == 37 && !keysPressed[91]) {
				$('#prev').trigger('click');
			}
			if (e.keyCode == 38 && !keysPressed[91]) {
				// Prompt Skip sends Up to the end of the intro; every other mode
				// falls through to the chapter button, whose own handler calls the
				// same helper. Only one of the two runs.
				if (!(typeof musicIntroNextChapter === 'function' && musicIntroNextChapter())) {
					$('.next_chapter').trigger('click');
				}
			}
			if (e.keyCode == 39 && !keysPressed[91]) {
				$('#next').trigger('click');
			}
			if (e.keyCode == 40 && !keysPressed[91]) {
				$('.last_chapter').trigger('click');
			}
			if (e.keyCode == 70 && !keysPressed[91]) {
				// music.js owns the target: an audio track has no picture, so the
				// whole player goes fullscreen (the visualisation rides along)
				if (typeof musicPlayerFullscreen == 'function') { musicPlayerFullscreen(); }
				else { tree.sound.requestFullscreen(); }
			}
		}


/*
	if (e.keyCode == 83 && e.ctrlKey == true && e.altKey == true) { // ctrl+alt+s
		configureToggle();
	}
	if (e.keyCode == 77 && e.ctrlKey == true && e.altKey == true) { // ctrl+alt+m
		musicToggle();
	}
*/
});

$(document).on('keyup', function(e) {
	var jawnos_code = jawnosKeyCode(e);
	delete keysPressed[jawnos_code];
	if (jawnos_code == 91) {
		appSwitcher('chose');
	}
});

// One cell per open window, in z-order, each a picture of the window's own
// contents over its icon and name. The panel and the cells take the window
// frame's border and corner (--window_border / --window_radius), so the
// switcher reads as part of the Manager rather than a separate widget.
var APP_SWITCHER_SHOT_W = 260;
var APP_SWITCHER_SHOT_H = 170;

// A clone copies a canvas element but not the pixels painted in it. Copy every
// canvas's bitmap across so a map, a timeline or a drawing still reads in the
// picture; a WebGL canvas that does not preserve its buffer may stay blank, and
// that is left to the source to answer.
function appSwitcherCopyCanvases(win, node) {
	if (!win || !node || !win.querySelectorAll || !node.querySelectorAll) { return; }
	var from = win.querySelectorAll('canvas');
	var to = node.querySelectorAll('canvas');
	var count = Math.min(from.length, to.length);
	for (var i = 0; i < count; i++) {
		try {
			var src = from[i];
			var dst = to[i];
			if (!src || !dst) { continue; }
			if (src.width && src.height) { dst.width = src.width; dst.height = src.height; }
			var ctx = dst.getContext('2d');
			if (ctx) { ctx.drawImage(src, 0, 0); }
		} catch (e) {}
	}
}

// A small picture of a window's contents. The window is cloned and dressed by
// the same scoped stylesheet the press preview uses (jawnosEmergePreviewMount),
// rendered at the window's own size and then scaled down as a whole. Scaling
// the finished layout rather than the clone's box keeps a narrow thumbnail from
// reflowing a sidebar into a strip. Answers null when the window has no box or
// no shadow support; the caller then draws the app's icon instead.
function appSwitcherShot(win) {
	if (!win || win.nodeType !== 1 || typeof win.cloneNode !== 'function') { return null; }
	// what the press preview refuses to copy, the switcher does not show either
	if (typeof jawnosWindowsPublicNow == 'function' && !jawnosWindowsPublicNow(win, { allow_private_place: true })) { return null; }
	var w = win.offsetWidth || parseFloat(win.style && win.style.width) || 0;
	var h = win.offsetHeight || parseFloat(win.style && win.style.height) || 0;
	if (!(w > 0) || !(h > 0)) { return null; }
	var scale = Math.min(APP_SWITCHER_SHOT_W / w, APP_SWITCHER_SHOT_H / h, 1);
	if (!(scale > 0)) { return null; }
	var node = null;
	try { node = win.cloneNode(true); } catch (e) { return null; }
	if (!node || !node.style) { return null; }
	// A minimised window keeps display:none inline; the copy is drawn in its own
	// stage, so it has to stand up again.
	node.style.display = 'block';
	node.style.visibility = 'visible';
	node.style.opacity = '1';
	node.removeAttribute('hidden');
	try { if (typeof jawnosEmergePreviewSanitize == 'function') { jawnosEmergePreviewSanitize(node); } } catch (e) {}
	appSwitcherCopyCanvases(win, node);
	var host = document.createElement('div');
	host.className = 'app_switcher_shot_host';
	host.style.position = 'relative';
	host.style.width = w + 'px';
	host.style.height = h + 'px';
	host.style.overflow = 'hidden';
	var mounted = false;
	try {
		mounted = (typeof jawnosEmergePreviewMount == 'function') ? !!jawnosEmergePreviewMount(node, host) : false;
	} catch (e) { mounted = false; }
	if (!mounted) { return null; }
	var stage = document.createElement('div');
	stage.className = 'app_switcher_shot_stage';
	stage.style.width = w + 'px';
	stage.style.height = h + 'px';
	stage.style.transform = 'scale(' + scale + ')';
	stage.appendChild(host);
	var shot = document.createElement('div');
	shot.className = 'app_switcher_shot';
	shot.style.width = Math.max(1, Math.round(w * scale)) + 'px';
	shot.style.height = Math.max(1, Math.round(h * scale)) + 'px';
	shot.appendChild(stage);
	return shot;
}

function appSwitcherBuild() {
	var as = $('#app_switcher');
	as.empty();
	var cells = $('<div class="app_switcher_cells"></div>');
	var windows = $('.wind').filter(function () {
		if (typeof jawnosWorkspaceWindowHere == 'function' && !jawnosWorkspaceWindowHere(this)) { return false; }
		return true;
	}).sort(function (a, b) {
		return (parseFloat($(a).css('z-index')) || 0) - (parseFloat($(b).css('z-index')) || 0);
	});
	windows.each(function () {
		var win = this;
		var app = $(win).attr('app') || '';
		var name = $.trim($(win).find('.name_text').first().text()) || app;
		var icon = $(win).find('.window_icon').first().clone();
		if (!icon.length) { icon = $('<span class="app_switcher_icon"></span>').text((name || '?').charAt(0)); }
		icon.removeClass('window_icon').addClass('app_switcher_icon');
		icon.removeAttr('id onclick style data-jw-action data-jw-app data-jw-window');
		var cell = $('<div class="app" role="option"></div>').attr('app', app).attr('formatted_name', name);
		var shot = appSwitcherShot(win);
		if (shot) { cell.append(shot); }
		else {
			cell.addClass('app_switcher_no_shot');
			cell.append($('<div class="app_switcher_shot app_switcher_shot_icon"></div>').append(icon.clone()));
		}
		var caption = $('<div class="app_switcher_caption"></div>');
		caption.append($('<span class="app_switcher_caption_icon"></span>').append(icon));
		caption.append($('<span class="window_toggle_name"></span>').attr('app', app).text(name));
		cell.append(caption);
		cells.append(cell);
	});
	if (!windows.length) {
		as.append($('<div class="app_switcher_empty"></div>').text('No open windows'));
	}
	as.append(cells);
}

function appSwitcherPaint() {
	var cells = $('#app_switcher .app').removeClass('selected').attr('aria-selected', 'false');
	if (!cells.length) { return; }
	if (appSwitcherSelected < 0) { appSwitcherSelected = 0; }
	if (appSwitcherSelected >= cells.length) { appSwitcherSelected = cells.length - 1; }
	cells.eq(appSwitcherSelected).addClass('selected').attr('aria-selected', 'true');
}

function appSwitcherDismiss() {
	var as = $('#app_switcher');
	if (as.length) { as.hide().empty(); }
	appSwitcherSelected = 0;
}

function appSwitcher(duty) {
	var as = $('#app_switcher');
	var open = as.is(':visible');
	if (duty == 'chose') {
		if (open) {
			var chosen = as.find('.app').eq(appSwitcherSelected);
			var app = chosen.attr('app') || chosen.find('.window_toggle_name').attr('app') || '';
			as.hide().empty();
			if (app) {
				topLevelNow($('.wind[app="' + app + '"]'));
				$('.wind[app="' + app + '"]').show();
			}
		}
		appSwitcherSelected = 0;
		return;
	}
	if (!open) {
		// the first press opens on the window nearest the back, the way the
		// list is drawn; the arrows then walk it
		appSwitcherBuild();
		as.css('display', 'flex');
		appSwitcherSelected = 0;
	}
	else {
		var count = as.find('.app').length;
		if (count > 0) {
			if (duty == 'subtract') {
				appSwitcherSelected--;
				if (appSwitcherSelected < 0) { appSwitcherSelected = count - 1; }
			} else {
				appSwitcherSelected++;
				if (appSwitcherSelected >= count) { appSwitcherSelected = 0; }
			}
		}
	}
	appSwitcherPaint();
}

// A press on a cell chooses it, the way the taskbar's tiles answer for their
// windows. The switcher is closed by the same path the Super release uses.
$(document).on('click', '#app_switcher .app', function() {
	if (!$('#app_switcher').is(':visible')) { return; }
	appSwitcherSelected = $(this).index();
	appSwitcher('chose');
});

// The remote_control panel's command box: tell the selected machine what to do.
// The command is sent as plain words and read by that machine's own guide, so it
// stays on that machine; the reply is what it reports back.
function jawnosRemoteCommand() {
	var uuid = $('#remote_control_machine_select').val();
	var text = $.trim($('#remote_command_text').val() || '');
	var reply = $('#remote_command_reply');
	if (!uuid) { reply.text('Pick a machine other than Me first.'); return; }
	if (!text) { return; }
	reply.text('Sending...');
	$.post('/manager/remote_command/send', { remote_uuid: uuid, text: text }, function (r) {
		reply.text((r && (r.observation || r.error)) || 'no reply');
	}).fail(function () { reply.text('no reply'); });
}

// The remote_control panel's VPN button: set this device's tailnet exit node,
// so its web traffic leaves at that machine's address. The node is not
// necessarily a machine this house has enrolled - the house's own server
// usually is not a roster row, and a roster row carries no tailnet address
// unless the peer reported one - so the list comes from the tailnet itself
// (/manager/tailnet/status) rather than from the machine picker above.
// Android answers through the JawnVPN bridge (the embedded client owns the
// VPN); a Linux peer asks its own manager, which drives the local tailscale.
function jawnosVpnSelected() {
	var opt = $('#remote_control_machine_select').find('option:selected');
	return { uuid: opt.val() || '', ip: opt.attr('data-tailnet') || '' };
}

// The peers that can carry this device's traffic: online, and offering an exit
// node. An offline node is left out because picking it would only show a
// button that cannot connect.
function jawnosVpnNodes(status) {
	var nodes = [];
	var peers = (status && status.peers) || [];
	for (var i = 0; i < peers.length; i++) {
		var p = peers[i] || {};
		if (!p.ip || !p.exit || !p.online) { continue; }
		nodes.push({ ip: p.ip, name: p.name || p.ip });
	}
	return nodes;
}

function jawnosVpnStatus(cb) {
	if (window.JawnVPN && typeof window.JawnVPN.status === 'function') {
		try { cb(JSON.parse(window.JawnVPN.status())); return; } catch (e) {}
	}
	$.getJSON('/manager/tailnet/status', function (s) { cb(s || {}); })
		.fail(function () { cb({ available: 0, exit: '', peers: [] }); });
}

// Keep the exit-node list in step with the tailnet, and keep the choice: the
// machine picked above if it is itself an exit node, then the node already
// carrying the traffic, then what was chosen before, then the first one.
function jawnosVpnChooser(nodes, preferred) {
	var sel = $('#remote_control_vpn_node');
	if (!sel.length) { return ''; }
	var before = sel.val() || '';
	var have = {};
	sel.empty();
	for (var i = 0; i < nodes.length; i++) {
		have[nodes[i].ip] = 1;
		sel.append($('<option>').val(nodes[i].ip).text(nodes[i].name));
	}
	var want = '';
	var wanted = (preferred || []).concat([before]);
	for (var j = 0; j < wanted.length; j++) {
		var ip = wanted[j] || '';
		if (ip && have[ip]) { want = ip; break; }
	}
	if (!want && nodes.length) { want = nodes[0].ip; }
	sel.val(want);
	return want;
}

function jawnosVpnTarget() {
	return $('#remote_control_vpn_node').val() || '';
}

function jawnosVpnPaint(on) {
	var b = $('#remote_control_vpn');
	if (!b.length) { return; }
	var target = jawnosVpnTarget();
	b.attr('status', on ? 'on' : 'off');
	b.prop('disabled', !on && !target);
	b.css({
		'opacity': (on || target) ? 1 : 0.45,
		'background-color': on ? 'var(--jawnos-ok, #4caf50)' : ''
	});
	b.attr('hint', on ? jawnosT('Turn the VPN off') : jawnosT("Route this device's web traffic through this machine"));
}

function jawnosVpnRefresh() {
	var b = $('#remote_control_vpn');
	if (!b.length) { return; }
	if (!$('#remote_control_vpn_node').length) { b.hide(); return; }
	jawnosVpnStatus(function (s) {
		var nodes = jawnosVpnNodes(s);
		var picked = jawnosVpnSelected();
		// The button rides in the machine's accordion, so it is offered only when
		// that machine itself is an online exit node: picking it cannot silently
		// route the traffic through somebody else.
		var mine = [];
		for (var i = 0; i < nodes.length; i++) {
			if (picked.ip && nodes[i].ip === picked.ip) { mine.push(nodes[i]); }
		}
		if (!picked.ip || !mine.length) {
			b.hide();
			$('#remote_control_vpn_node').empty();
			return;
		}
		var on = !!(s && s.exit);
		jawnosVpnChooser(mine, [picked.ip, (s && s.exit) || '']);
		b.show();
		jawnosVpnPaint(on);
	});
}

// The Me view's public address. With a VPN exit node in force it is that
// machine's address; without one it is this device's ISP address, so the line is
// the quickest check that the VPN is really carrying the traffic.
function jawnosPublicIpPaint(ip) {
	var el = $('#local_public_ip');
	if (!el.length) { return; }
	if (ip) {
		el.text(ip).css('opacity', 1);
	}
	else {
		el.text(jawnosT('not known')).css('opacity', .65);
	}
}

function jawnosPublicIpRefresh(refresh) {
	if (!$('#local_public_ip').length) { return; }
	$('#local_public_ip_row').show();
	$('#local_public_ip').text(jawnosT('checking…')).css('opacity', .65);
	$.getJSON('/manager/public_ip' + (refresh ? '?refresh=1' : ''), function (r) {
		if (r && r.disabled) { $('#local_public_ip_row').hide(); return; }
		jawnosPublicIpPaint((r && r.ip) || '');
	}).fail(function () { jawnosPublicIpPaint(''); });
}

function jawnosVpnToggle() {
	var b = $('#remote_control_vpn');
	if (!b.length) { return; }
	var on = b.attr('status') === 'on';
	var target = on ? '' : jawnosVpnTarget();
	if (!on && !target) { return; }
	b.prop('disabled', true);
	var finish = function (r) {
		b.prop('disabled', false);
		if (!r || r.ok === false || r.ok === 0) {
			b.attr('hint', (r && r.error) || jawnosT('The VPN could not be changed'));
			return;
		}
		// The taskbar widget's own switch remembers the machine, so its button
		// names the same exit node when it is turned back on there.
		if (target) { try { localStorage.setItem('vpn_exit', target); } catch (e) {} }
		jawnosVpnRefresh();
		// The route can take a moment to appear in the tailnet status, so ask
		// again rather than leaving the button reading "off" after a success.
		setTimeout(jawnosVpnRefresh, 1200);
		// The public address is the proof the route actually moved, so look it up
		// again after the change settles instead of leaving the old ISP answer.
		if (typeof jawnosPublicIpRefresh == 'function') {
			$('#local_public_ip').text(jawnosT('checking…'));
			setTimeout(function () { jawnosPublicIpRefresh(true); }, 1500);
		}
	};
	if (window.JawnVPN && typeof window.JawnVPN.setExitNode === 'function') {
		try { finish(JSON.parse(window.JawnVPN.setExitNode(target))); return; } catch (e) { finish({ ok: false, error: '' + e }); return; }
	}
	$.post('/manager/tailnet/exit', { ip: target }, finish, 'json').fail(function () { finish({ ok: false }); });
}
$(document).on('click', '#remote_command_send', function () { jawnosRemoteCommand(); });
$(document).on('click', '#remote_control_vpn', function () { jawnosVpnToggle(); });
// While the Me view is open, keep the public address fresh: the VPN can also be
// switched from the desktop or another window, not only by this panel's button.
setInterval(function () {
	if ($('#local_public_ip').length && $('#local_public_ip').is(':visible')) { jawnosPublicIpRefresh(); }
}, 60000);

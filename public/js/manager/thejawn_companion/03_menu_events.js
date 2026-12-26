/* The one menu both Jawns show. The server owns the rows (labels, order,
   which are radio choices); this surface only fills in the local check marks
   and maps each id to a page action. The native GTK widget reads the same
   endpoint, so a row added here appears there too. */
var thejawnCompanionMenuFallbackSpec = {
	listening: 0,
	groups: [
		{ head: 'Activity', submenu: 1, items: [
			{ id: 'status:active', label: 'Active', kind: 'radio' },
			{ id: 'status:calm', label: 'Calm', kind: 'radio' },
			{ id: 'status:idle', label: 'Idle', kind: 'radio' }
		] },
		{ head: 'Size', submenu: 1, items: [
			{ id: 'size:small', label: 'Small', kind: 'radio' },
			{ id: 'size:medium', label: 'Medium', kind: 'radio' },
			{ id: 'size:large', label: 'Large', kind: 'radio' },
			{ id: 'size:xl', label: 'Extra large', kind: 'radio' },
			{ id: 'size:gigantic', label: 'Gigantic', kind: 'radio' },
			{ id: 'size:humungous', label: 'Humungous', kind: 'radio' }
		] },
		{ head: 'Jawn', items: [
			{ id: 'surface:webui', label: 'WebUI Jawn', kind: 'radio' },
			{ id: 'surface:desktop', label: 'Desktop overlay', kind: 'radio' },
			{ id: 'surface:adaptive', label: 'Adaptive', kind: 'radio' }
		] },
		{ head: 'Position', items: [
			{ id: 'position:pin', label: 'Set as number 1 position', kind: 'radio' }
		] },
		{ head: null, items: [
			{ id: 'chat:open', label: 'Chat', kind: 'item' },
			{ id: 'outfit:next', label: 'Change outfit', kind: 'item' },
			{ id: 'listen:toggle', label: 'Start listening', kind: 'item' },
			{ id: 'open:webui', label: 'Open WebUI', kind: 'item' },
			{ id: 'open:desktop', label: 'Open Desktop', kind: 'item' },
			{ id: 'quit:jawn', label: 'Quit the floating Jawn', kind: 'item' }
		] }
	]
};

function thejawnCompanionMenuChecked(id, el) {
	if (id.indexOf('status:') === 0) { return id.slice(7) === thejawnCompanionStatus(); }
	if (id.indexOf('size:') === 0) { return thejawnCompanionSizeName(id.slice(5)) === thejawnCompanionSizeNow(el); }
	if (id.indexOf('character:') === 0) {
		return id.slice(10) === String(el.attr('data-character-choice') || 'jawn');
	}
	if (id === 'position:pin') { return thejawnCompanionPinActive(el); }
	if (id === 'surface:webui') { return String(el.attr('data-voice-surface') || '') === 'webui'; }
	if (id === 'surface:desktop') { return String(el.attr('data-voice-surface') || '') === 'desktop'; }
	if (id === 'surface:adaptive') { return String(el.attr('data-voice-surface') || '') === 'adaptive'; }
	return false;
}

function thejawnVoiceListening() {
	var el = thejawnCompanionEl();
	return !!(thejawnVoiceActive
		|| (el.length && el.attr('data-voice-on') === '1')
		|| (el.length && el.hasClass('thejawn_companion_listening')));
}

function thejawnVoiceStart() {
	var el = thejawnCompanionEl();
	$.ajax({
		url: '/manager/sound/wake', type: 'POST',
		data: { action: 'enable' }, dataType: 'json',
		success: function (r) {
			if (r && r.ok) {
				el.attr('data-voice-on', '1');
				thejawnVoiceShow();
			}
			else {
				thejawnBubbleShowLocal((r && r.error) || 'I could not start listening.', false);
			}
		},
		error: function () {
			thejawnBubbleShowLocal('I could not start listening.', false);
		}
	});
}

/* The same rotation the native menu offers: step to the next coat, in the
   house's wardrobe order, and hold it on the mounted face. */
function thejawnCompanionNextOutfit() {
	var el = thejawnCompanionEl();
	var svg = el.length ? el.find('svg')[0] : null;
	if (!svg || typeof thejawnFaceMount != 'function') { return; }
	var list = (typeof THEJAWN_OUTFITS !== 'undefined' && THEJAWN_OUTFITS.length) ? THEJAWN_OUTFITS : [];
	if (!list.length) { return; }
	var current = String(el.attr('data-outfit-lock') || '');
	if (!current) {
		var character = svg.getAttribute('data-character') || 'jawn';
		current = (character === 'jawn' && typeof thejawnOutfitToday == 'function')
			? thejawnOutfitToday()
			: (svg.getAttribute('data-default-outfit') || 'plain');
	}
	var index = list.indexOf(current);
	index = (index < 0) ? 0 : ((index + 1) % list.length);
	el.attr('data-outfit-lock', list[index]);
	thejawnCompanionMountFace(el, true);
	thejawnCompanionNoteActivity();
}

/* The Character rows write the same house-wide choice the Intelligence Guide
   pill writes, then mount the returned rig and persona at once so the face
   changes without a reload. Shuffle is a choice, not a character: the server
   resolves this slot's character and the face keeps rotating from there. */
function thejawnCompanionSetCharacter(value) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	$.ajax({
		url: '/manager/intelligence/guide', type: 'POST', dataType: 'json',
		data: {
			op: 'guide_character',
			value: value,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
		},
		success: function (r) {
			if (!r || r.ok === false) { return; }
			var choice = String(r.value == null ? value : r.value);
			el.attr('data-character-choice', choice);
			thejawnCompanionAdoptCharacter(r);
		}
	});
}

function thejawnCompanionMenuAct(id) {
	if (!id) { return; }
	if (id === 'chat:open') { thejawnCompanionOpen(); return; }
	if (id.indexOf('status:') === 0) { thejawnCompanionSetStatus(id.slice(7)); return; }
	if (id.indexOf('size:') === 0) { thejawnCompanionSetSize(id.slice(5)); return; }
	if (id.indexOf('character:') === 0) { thejawnCompanionSetCharacter(id.slice(10)); return; }
	if (id === 'position:pin') { thejawnCompanionPinFirst(); return; }
	if (id === 'outfit:next') { thejawnCompanionNextOutfit(); return; }
	if (id === 'listen:toggle') {
		if (thejawnVoiceListening()) { thejawnVoiceStop(); }
		else { thejawnVoiceStart(); }
		return;
	}
	if (id === 'open:webui') { thejawnCompanionOpenWebUI(); return; }
	if (id === 'open:desktop') { thejawnCompanionOpenDesktop(); return; }
	if (id === 'surface:webui') { thejawnCompanionUseWebUI(); return; }
	if (id === 'surface:desktop') { thejawnCompanionUseDesktop(); return; }
	if (id === 'surface:adaptive') { thejawnCompanionUseAdaptive(); return; }
	if (id === 'quit:jawn') { thejawnCompanionSet(false); return; }
}

function thejawnCompanionSurfacePost(surface, done) {
	$.post('/manager/sound/wake/surface', { surface: surface }, function (r) {
		if (r && r.ok) { done(r); return; }
		thejawnBubbleShowLocal((r && r.error) || 'I could not switch Jawn just now.', false);
	}, 'json').fail(function () {
		thejawnBubbleShowLocal('I could not switch Jawn just now.', false);
	});
}

/* Tell the phone's native overlay which surface this machine chose, when
   that bridge exists. The desktop widget learns the same setting by polling
   the wake reading, so this is a no-op in a plain browser. */
function thejawnCompanionNoteSurface(surface) {
	if (typeof window !== 'undefined' && window.JawnOverlay
			&& typeof window.JawnOverlay.surface === 'function') {
		try { window.JawnOverlay.surface(String(surface || '')); } catch (e) { }
	}
}

/* Take the overlay off the glass and show the in-page companion. */
function thejawnCompanionUseWebUI() {
	thejawnCompanionSurfacePost('webui', function () {
		var el = thejawnCompanionEl();
		thejawnCompanionLog('surface webui; page face on, native overlay off');
		thejawnCompanionNoteSurface('webui');
		el.attr('data-voice-surface', 'webui');
		el.removeAttr('data-voice-native');
		el.attr('data-on', 'on');
		el.css('display', '');
		thejawnCompanionSet(true);
		thejawnCompanionGazeNotice();
		thejawnBubbleShowLocal('Jawn is in the WebUI now.', false);
	});
}

/* Hand him to the native overlay, if this machine has one. */
function thejawnCompanionUseDesktop() {
	thejawnCompanionSurfacePost('desktop', function (r) {
		var el = thejawnCompanionEl();
		/* The phone's overlay is native, so the server's GTK widget reading is
		   not the authority there: the bridge is. */
		var nativeOverlay = (typeof window !== 'undefined' && window.JawnOverlay
			&& typeof window.JawnOverlay.surface === 'function');
		if (!r || (!r.widget_running && !nativeOverlay)) {
			/* The manager could not put the overlay on the glass: it needs the
			   desktop app running, or the widget binary under the tree. Leave
			   the page companion where he is and keep the menu honest, so a
			   switch that did not happen never reads as if it did. */
			el.attr('data-voice-surface', 'webui');
			el.removeAttr('data-voice-native');
			thejawnBubbleShowLocal('The desktop overlay is not available on this machine.', false);
			return;
		}
		thejawnCompanionLog('surface desktop; handing the face to the native overlay');
		thejawnCompanionNoteSurface('desktop');
		el.attr('data-voice-surface', 'desktop');
		el.attr('data-voice-native', '1');
		el.attr('data-on', 'off');
		thejawnCompanionSet(false);
		thejawnVoiceLayoutLast = '';
		thejawnVoiceLayoutReport();
		thejawnCompanionGazeNotice();
		/* The native window watches its own pid on the desktop; the phone's
		   overlay is kept alive by its activity. */
		if (!nativeOverlay) { thejawnVoiceNativeWatch(); }
	});
}

/* Keep the page face while this window is in front and hand the glass to the
   native companion the moment it is not. The desktop widget and the Android
   overlay read the same choice; the page reports focus on the layout beat so
   the widget can step aside and come back without a reload. */
function thejawnCompanionUseAdaptive() {
	thejawnCompanionSurfacePost('adaptive', function (r) {
		var el = thejawnCompanionEl();
		thejawnCompanionLog('surface adaptive; page in front, native overlay when not');
		thejawnCompanionNoteSurface('adaptive');
		el.attr('data-voice-surface', 'adaptive');
		el.removeAttr('data-voice-native');
		el.attr('data-on', 'on');
		el.css('display', '');
		thejawnVoiceAdaptiveStart(r && r.widget_running);
		thejawnCompanionGazeNotice();
		thejawnBubbleShowLocal('Jawn stays on the page while it is in front and steps to the desktop when it is not.', false);
	});
}

function thejawnCompanionOpenWebUI() {
	try { window.open(location.href, '_blank', 'noopener'); } catch (e) {}
}

/* Desktop means the app's own dashboard/control panel. The Qt/WebKit shell
   answers `admin_console`; a plain browser has no desktop to bring forward. */
function thejawnCompanionOpenDesktop() {
	var bridge = (window.webkit && window.webkit.messageHandlers
		&& window.webkit.messageHandlers.jawnos) || window.JawnAdmin;
	if (bridge && typeof jawnosAdminConsole === 'function') {
		jawnosAdminConsole();
		return;
	}
	thejawnBubbleShowLocal('The JawnOS desktop app is on the computer.', false);
}

function thejawnCompanionMenuRow(item, el) {
	var id = String(item.id || '');
	if (!id) { return null; }
	var radio = item.kind === 'radio';
	var checked = radio && thejawnCompanionMenuChecked(id, el);
	var row = $('<button type="button" class="thejawn_companion_menu_row"></button>')
		.attr('role', radio ? 'menuitemradio' : 'menuitem')
		.attr('data-menu-id', id)
		.attr('aria-checked', radio ? (checked ? 'true' : 'false') : null);
	if (radio) {
		row.append($('<span class="thejawn_companion_menu_check" aria-hidden="true"></span>')
			.text(checked ? '\u2713' : ''));
	}
	row.append($('<span class="thejawn_companion_menu_name"></span>')
		.text(thejawnCompanionMenuLabel(item.label || id)));
	return row;
}

function thejawnCompanionSubmenuCloseSoon() {
	clearTimeout(thejawnCompanionSubmenuTimer);
	thejawnCompanionSubmenuTimer = setTimeout(function () {
		thejawnCompanionSubmenuTimer = null;
		thejawnCompanionMenuSubmenuClose();
	}, 180);
}

/* A submenu opens toward the side that has room: right of the parent row,
   or left when the right edge is too near; it is clamped vertically too. */
function thejawnCompanionMenuSubmenuShow(parent, group, el) {
	thejawnCompanionMenuSubmenuClose();
	var items = (group && group.items) || [];
	if (!items.length) { return; }
	var menu = $('<div class="thejawn_companion_menu thejawn_companion_submenu" role="menu"></div>');
	for (var i = 0; i < items.length; i++) {
		var row = thejawnCompanionMenuRow(items[i] || {}, el);
		if (row) { menu.append(row); }
	}
	menu.on('click', '.thejawn_companion_menu_row', function (e) {
		e.preventDefault();
		e.stopPropagation();
		var id = $(this).attr('data-menu-id');
		thejawnCompanionMenuClose();
		thejawnCompanionMenuAct(id);
	});
	menu.on('mouseenter', function () {
		clearTimeout(thejawnCompanionSubmenuTimer);
		thejawnCompanionSubmenuTimer = null;
	});
	menu.on('mouseleave', thejawnCompanionSubmenuCloseSoon);
	$('body').append(menu);
	var parentBox = parent[0].getBoundingClientRect();
	var w = menu.outerWidth() || 150;
	var h = menu.outerHeight() || 120;
	var vw = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : $(window).width();
	var vh = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : $(window).height();
	var left = parentBox.right + 4;
	if (left + w > vw - 8) { left = parentBox.left - w - 4; }
	left = Math.max(8, Math.min(left, vw - w - 8));
	var top = parentBox.top;
	if (top + h > vh - 8) { top = Math.max(8, vh - h - 8); }
	menu.css({ left: left + 'px', top: top + 'px' });
	thejawnCompanionSubmenu = menu;
}

function thejawnCompanionMenuRender(spec, x, y) {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0]) { return; }
	thejawnCompanionMenuClose();
	thejawnCompanionMenuOpenedAt = Date.now();
	/* The spec is fetched fresh for this open, so its house choice is the
	   truth even when an earlier change came from the Intelligence pill. */
	if (spec && typeof spec.character === 'string' && spec.character) {
		el.attr('data-character-choice', spec.character);
	}
	var groups = (spec && spec.groups && spec.groups.length)
		? spec.groups : thejawnCompanionMenuFallbackSpec.groups;
	var menu = $('<div class="thejawn_companion_menu" role="menu"></div>');
	for (var g = 0; g < groups.length; g++) {
		var group = groups[g] || {};
		if (group.submenu) {
			var label = String(group.head || 'Activity');
			if (group.head === 'Status' || group.head === 'Activity') {
				var status = thejawnCompanionStatus();
				label = 'Activity: ' + status.charAt(0).toUpperCase() + status.slice(1);
			}
			else if (group.head === 'Size') {
				label += ': ' + thejawnCompanionSizeLabel(thejawnCompanionSizeNow(el));
			}
			else if (group.head === 'Character') {
				var characterChoice = String(el.attr('data-character-choice') || 'jawn');
				var characterItems = group.items || [];
				for (var ci = 0; ci < characterItems.length; ci++) {
					if (String(characterItems[ci].id || '') === 'character:' + characterChoice) {
						label += ': ' + String(characterItems[ci].label || characterChoice);
						break;
					}
				}
			}
			var parent = $('<button type="button" class="thejawn_companion_menu_row thejawn_companion_menu_parent"></button>')
				.attr('role', 'menuitem')
				.attr('aria-haspopup', 'true')
				.data('submenu-group', group);
			parent.append($('<span class="thejawn_companion_menu_name"></span>')
				.text(thejawnCompanionMenuLabel(label)));
			parent.append($('<span class="thejawn_companion_menu_arrow" aria-hidden="true">\u203a</span>'));
			parent.on('mouseenter', function () {
				clearTimeout(thejawnCompanionSubmenuTimer);
				thejawnCompanionMenuSubmenuShow($(this), $(this).data('submenu-group'), el);
			});
			parent.on('mouseleave', thejawnCompanionSubmenuCloseSoon);
			parent.on('click', function (e) {
				e.preventDefault();
				e.stopPropagation();
				thejawnCompanionMenuSubmenuShow($(this), $(this).data('submenu-group'), el);
			});
			menu.append(parent);
		}
		else {
			if (group.head) {
				menu.append($('<div class="thejawn_companion_menu_head"></div>')
					.text(thejawnCompanionMenuLabel(group.head)));
			}
			var items = group.items || [];
			for (var i = 0; i < items.length; i++) {
				var row = thejawnCompanionMenuRow(items[i] || {}, el);
				if (row) { menu.append(row); }
			}
		}
		if (g < groups.length - 1) {
			menu.append($('<div class="thejawn_companion_menu_sep" role="separator"></div>'));
		}
	}
	menu.on('click', '.thejawn_companion_menu_row', function (e) {
		if ($(this).hasClass('thejawn_companion_menu_parent')) { return; }
		e.preventDefault();
		e.stopPropagation();
		var id = $(this).attr('data-menu-id');
		if (!id) { return; }
		thejawnCompanionMenuClose();
		thejawnCompanionMenuAct(id);
	});
	menu.on('mouseleave', thejawnCompanionSubmenuCloseSoon);
	menu.on('mouseenter', function () {
		clearTimeout(thejawnCompanionSubmenuTimer);
		thejawnCompanionSubmenuTimer = null;
	});
	$('body').append(menu);
	var w = menu.outerWidth() || 160;
	var h = menu.outerHeight() || 160;
	var vw = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : $(window).width();
	var vh = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : $(window).height();
	/* Beside him, never over him: at the pointer the menu covered his face, so
	   the person choosing a row could not see the spot being pinned. It goes
	   to his right, flips to his left when the edge is near, and only the
	   clamped result can touch him on a very narrow screen. */
	var box = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	var left = NaN, top = NaN;
	if (box && box.width > 0) {
		left = box.right + 8;
		if (left + w > vw - 8) { left = box.left - w - 8; }
		top = box.top;
	}
	if (!isFinite(left)) { left = x; }
	if (!isFinite(top)) { top = y; }
	left = Math.max(8, Math.min(left, vw - w - 8));
	top = Math.max(8, Math.min(top, vh - h - 8));
	menu.css({ left: left + 'px', top: top + 'px' });
	thejawnCompanionMenu = menu;
	/* Put the keyboard on the current row, so the menu is usable without a
	   pointer once it is open. */
	var checked = menu.find('.thejawn_companion_menu_row[aria-checked="true"]').first();
	if (!checked.length) { checked = menu.find('.thejawn_companion_menu_row').first(); }
	if (checked.length && checked[0].focus) { try { checked[0].focus(); } catch (e) {} }
}

function thejawnCompanionMenuShow(x, y) {
	thejawnCompanionMenuClose();
	var el = thejawnCompanionEl();
	if (!el.length || !el[0]) { return; }
	if (!isFinite(x) || !isFinite(y)) {
		var box = el[0].getBoundingClientRect();
		x = box.right;
		y = box.bottom;
	}
	if (typeof $ !== 'undefined' && $.get) {
		$.get('/manager/sound/wake/menu', function (spec) {
			thejawnCompanionMenuRender(spec, x, y);
		}, 'json').fail(function () {
			thejawnCompanionMenuRender(thejawnCompanionMenuFallbackSpec, x, y);
		});
	}
	else {
		thejawnCompanionMenuRender(thejawnCompanionMenuFallbackSpec, x, y);
	}
}

$(function () {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (el.attr('data-on') === 'on') { thejawnCompanionSet(true); }
});

/* One tap is his bubble; a second tap inside the beat arms the wake
   listener. We time the taps ourselves rather than relying on the browser's
   dblclick: on a phone a slow double tap can fire dblclick after the
   single-tap timer has already opened the bubble. */
var thejawnCompanionClickTimer = null;
var thejawnCompanionClickAt = 0;
var thejawnCompanionDoubleMs = 320;

/* A tap still waiting out its double-tap beat is cancelled outright when
   the menu opens: it was a tap, but the person's next act was the menu. */
function thejawnCompanionTapCancel() {
	clearTimeout(thejawnCompanionClickTimer);
	thejawnCompanionClickTimer = null;
	thejawnCompanionClickAt = 0;
}

$(document).on('click', '#thejawn_companion', function (e) {
	/* Only the primary button taps him: the right press that opened his
	   menu must not also count as the tap that opens his bubble. */
	if (e.button !== undefined && e.button !== 0) { return; }
	/* A click on the context menu (or a submenu) is a menu choice, never
	   a tap on him, wherever the menu happens to hang. */
	if ($(e.target).closest('.thejawn_companion_menu').length) {
		thejawnCompanionMenuPressSeen = false;
		return;
	}
	/* This press began while his menu stood open: it put the menu away,
	   and that is all it was. */
	if (thejawnCompanionMenuPressSeen) {
		thejawnCompanionMenuPressSeen = false;
		return;
	}
	/* The press that opened the menu can still deliver a delayed click
	   (a long-press release, a right-click in some engines): it belongs
	   to the menu, not to him. */
	if (thejawnCompanionMenuOpenedAt && Date.now() - thejawnCompanionMenuOpenedAt < 1000) { return; }
	/* A bubble button already handled its own press. */
	if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
	/* A hiding or peeking corner is not a button. */
	if (thejawnCompanionHideState) { return; }
	/* A drag never opens the bubble, even when a phone synthesises a click at
	   the end of it. The distance guard is the second half of the same rule. */
	if (Date.now() < thejawnCompanionSuppressClickUntil) { return; }
	if (thejawnCompanionMovedPx > thejawnCompanionDragPixels) { return; }
	var now = Date.now();
	if (thejawnCompanionClickTimer && now - thejawnCompanionClickAt <= thejawnCompanionDoubleMs) {
		clearTimeout(thejawnCompanionClickTimer);
		thejawnCompanionClickTimer = null;
		thejawnCompanionClickAt = 0;
		thejawnBubbleHide(true);
		thejawnCompanionListen();
		return;
	}
	clearTimeout(thejawnCompanionClickTimer);
	thejawnCompanionClickAt = now;
	thejawnCompanionClickTimer = setTimeout(function () {
		thejawnCompanionClickTimer = null;
		thejawnCompanionClickAt = 0;
		thejawnBubbleToggle();
	}, thejawnCompanionDoubleMs);
});

$(document).on('keydown', '#thejawn_companion', function (e) {
	/* Enter/Space on a bubble button is that button's press, not his. */
	if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
	if (thejawnCompanionHideState) { return; }
	/* The keyboard's context-menu key (or Shift+F10) opens the status menu at
	   his foot, so the status is reachable without a right-click. */
	if (e.key === 'ContextMenu' || (e.shiftKey && e.key === 'F10')) {
		e.preventDefault();
		var box = this.getBoundingClientRect ? this.getBoundingClientRect() : null;
		thejawnCompanionMenuShow(box ? box.right : 0, box ? box.bottom : 0);
		return;
	}
	if (e.key === 'Enter' || e.key === ' ' || e.which === 13 || e.which === 32) {
		e.preventDefault();
		thejawnBubbleToggle();
	}
});

/* A right-click on a desk, or the long-press the shell's helper turns into the
   same event on a phone, opens the status menu. */
$(document).on('contextmenu', '#thejawn_companion', function (e) {
	if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
	if (thejawnCompanionHideState) { return; }
	e.preventDefault();
	e.stopPropagation();
	thejawnCompanionTapCancel();
	thejawnCompanionMenuShow(e.clientX, e.clientY);
});
if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('#thejawn_companion'); }

/* Any press elsewhere, or Escape, puts the menu away. */
$(document).on('pointerdown.jawnosCompanionMenu click.jawnosCompanionMenu', function (e) {
	/* A press on him while the menu stands open dismisses the menu; mark
	   it so the click that ends the press is not read as a tap on him. */
	if (e.type === 'pointerdown' && thejawnCompanionMenu
			&& $(e.target).closest('#thejawn_companion').length) {
		thejawnCompanionMenuPressSeen = true;
	}
	if (!$(e.target).closest('.thejawn_companion_menu').length) { thejawnCompanionMenuClose(); }
});
$(document).on('keydown.jawnosCompanionMenu', function (e) {
	if (e.key === 'Escape' || e.which === 27) { thejawnCompanionMenuClose(); }
});

/* A hover only holds his attention: it suspends the idle repertoire while the
   person is with him, and leaves the mood alone. Tickling (rapid pointer
   movement over him) is what fills the chase meter and walks him up the mood
   ladder; a still hover never winds him up. */
$(document).on('mouseenter', '#thejawn_companion', function () {
	/* A peek is a test: the pointer finding him again sends him straight back
	   into hiding, and the next peek picks another corner. */
	if (thejawnCompanionHideState === 'peek') {
		thejawnCompanionHideNow();
		return;
	}
	thejawnCompanionHovering = thejawnCompanionCanHover();
	thejawnCompanionRefreshAttentive();
});
$(document).on('mouseleave', '#thejawn_companion', function () {
	thejawnCompanionHovering = false;
	thejawnCompanionRefreshAttentive();
});

/* A focused bubble input is the person using him on a phone: keep the bubble
   and the face above the soft keyboard as it opens and if the pane moves. */
$(document).on('focusin', '#thejawn_companion .thejawn_bubble_input', function () {
	thejawnCompanionRefreshAttentive();
	thejawnBubbleSettle();
});

/* Any other text field taking focus is in use and moves him clear before the
   keyboard finishes opening (a phone) or the person starts typing (a desktop).
   The field becomes a hard obstacle at once: the cache is cleared both now and
   after the focus settles, because focusout fires before activeElement moves.
   The bubble's own input is excluded from the obstacle read, so its own settle
   above the keyboard is not undone. */
$(document).on('focusin focusout', function (e) {
	thejawnCompanionNoteActivity();
	thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };
	thejawnCompanionAvoid();
	setTimeout(function () {
		thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };
		thejawnCompanionAvoid();
	}, 0);
	thejawnCompanionScheduleDodge();
});

/* One reflow for every viewport change: the browser window, the keyboard and a
   pinch-zoom all shrink or move the visual viewport. */
function thejawnCompanionReflow() {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	/* The hide/peek trip owns his position until it is over; re-clamping a
	   hidden spot would drag him back onto the glass. */
	if (thejawnCompanionHideState) { return; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (isFinite(left) && isFinite(top)) { thejawnCompanionPlace(el, { left: left, top: top }); }
	thejawnBubblePlace(el);
	thejawnCompanionKeepVisible(el);
	thejawnCompanionAvoid();
	thejawnCompanionScheduleDodge();
}

/* The eyes follow the pointer anywhere on the desktop. Any pointer, key, wheel
   or touch input also re-anchors the idle clock, so the repertoire waits for 30
   quiet seconds. One arming with the module. */
$(document).on('pointermove', function (e) {
	thejawnCompanionNoteActivity();
	thejawnCompanionTrackPointer(e);
	thejawnCompanionChaseSample(e);
});
$(document).on('keydown pointerdown wheel touchstart input', function () {
	thejawnCompanionNoteActivity();
});
/* Idle acts belong to a window the person could actually be watching. A blur
   pauses them at once; a focus re-anchors the clock, so there is another 30
   quiet seconds before the first act. */
$(window).on('blur', function () { thejawnCompanionSetWindowActive(false); });
$(window).on('focus', function () { thejawnCompanionSetWindowActive(true); });
$(document).on('visibilitychange', function () {
	thejawnCompanionSetWindowActive(
		typeof document.visibilityState === 'string' ? document.visibilityState !== 'hidden' : true);
});
$(window).on('resize', thejawnCompanionReflow);
$(window).on('orientationchange', thejawnCompanionReflow);
if (typeof window !== 'undefined' && window.visualViewport && window.visualViewport.addEventListener) {
	window.visualViewport.addEventListener('resize', thejawnCompanionReflow);
	window.visualViewport.addEventListener('scroll', thejawnCompanionReflow);
}

/* The shell says the search capsule opened, once the keyboard has settled. The
   lifted row is then a hard control, so his bubble picks a side clear of its
   Cancel and search buttons instead of hanging over them. The shell never
   names the companion; it only announces the open. */
$(document).on('jawnos:search-capsule-open.jawnosCompanion', function () {
	if (typeof thejawnCompanionObstacles == 'function') { thejawnCompanionObstacles(true); }
	if (typeof thejawnCompanionAvoid == 'function') { thejawnCompanionAvoid(); }
	if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace($('#thejawn_companion')); }
});

/* A free Guide associate shares the windows' z order on a phone's re-cascade.
   The shell lays in the layers its features provide; this returns the visible
   associate panels and the z each wears, so the shell never reads them itself. */
function thejawnCompanionStackLayers() {
	var layers = [];
	$('.assistant_view').filter(':visible').each(function () {
		layers.push({ el: this, z: parseInt($(this).css('z-index'), 10) || 0 });
	});
	return layers;
}
if (typeof jawnosWindowStackAddLayer == 'function' && !window.thejawnCompanionStackLayerProvider) {
	window.thejawnCompanionStackLayerProvider = thejawnCompanionStackLayers;
	jawnosWindowStackAddLayer(window.thejawnCompanionStackLayerProvider);
}

/* ---- the voice listener on the desk ---------------------------------------
   The desktop wake listener publishes its state over the manager socket
   (`type: voice`, from POST /manager/sound/wake/notice). While it is on, Jawn
   is shown even if the companion setting is off and his face wears the
   listening ring and dot. Listening itself opens no speech bubble: the bubble
   is for what he heard, answers and notices, and its × only puts the bubble
   away, leaving the listener running. */
var thejawnVoiceActive = false;
var thejawnVoiceWasOn = false;
var thejawnVoiceReplyAt = 0;
var thejawnVoiceCloseTimer = null;
var thejawnVoiceFailedTimer = null;

/* The voice listener's own speech estimate (the same words/2.5 + 0.8 ceiling
   the server gives the associate's TTS route), so the companion's mouth flaps
   while the listener reads the reply aloud. */
function thejawnVoiceSpeakSeconds(text) {
	var words = String(text || '').replace(/^\s+|\s+$/g, '').split(/\s+/);
	var n = 0;
	for (var i = 0; i < words.length; i++) { if (words[i]) { n++; } }
	return n ? (0.8 + n / 2.5) : 0;
}

function thejawnVoiceShow() {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	/* The native XFCE widget owns the floating Jawn on this machine. */
	if (el.attr('data-voice-native') === '1') { return; }
	/* Adaptive has handed the face to the native companion while this window
	   is away; the listening state will re-show him when it comes back. */
	if (String(el.attr('data-voice-surface') || '') === 'adaptive'
			&& !thejawnVoiceAdaptivePageFront()) { return; }
	if (!thejawnVoiceActive) {
		thejawnVoiceActive = true;
		thejawnVoiceWasOn = el.attr('data-on') === 'on';
	}
	if (el.css('display') === 'none' || el.attr('data-voice-armed') !== '1') {
		thejawnCompanionSet(true);
		el.attr('data-voice-armed', '1');
	}
	/* The initiative poll speaks for the character too; while the voice has
	   the floor, it must not replace the bubble the person already opened. */
	thejawnBubbleStop(true);
	el.addClass('thejawn_companion_listening');
	thejawnCompanionRefreshAttentive();
}

function thejawnVoiceClearFailed(el) {
	if (thejawnVoiceFailedTimer) {
		clearTimeout(thejawnVoiceFailedTimer);
		thejawnVoiceFailedTimer = null;
	}
	if (el) { el.removeClass('thejawn_companion_failed'); }
}

function thejawnVoiceState(data) {
	data = data || {};
	var state = String(data.state || '');
	var text = String(data.text || '');
	if (state === 'off' || state === 'idle' || state === 'test') {
		if (state !== 'test') { thejawnVoiceCleanup(); }
		return;
	}
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (el.attr('data-voice-native') === '1') { return; }
	if (String(el.attr('data-voice-surface') || '') === 'adaptive'
			&& !thejawnVoiceAdaptivePageFront()) { return; }
	thejawnVoiceShow();
	if (state !== 'listening' && state !== 'error') { thejawnVoiceClearFailed(el); }
	var bubble = el.find('.thejawn_bubble');
	if (state === 'reply') {
		thejawnVoiceReplyAt = Date.now();
		el.removeClass('thejawn_companion_hearing thejawn_companion_understood');
		bubble.attr('data-voice', 'reply');
		thejawnBubbleShowLocal(text || '', false);
		if (text && typeof thejawnFaceAnnounceSpeaking === 'function') {
			thejawnFaceAnnounceSpeaking(true, thejawnVoiceSpeakSeconds(text), text);
		}
		return;
	}
	if (state === 'error') {
		el.removeClass('thejawn_companion_hearing thejawn_companion_understood');
		el.addClass('thejawn_companion_failed');
		if (thejawnVoiceFailedTimer) { clearTimeout(thejawnVoiceFailedTimer); }
		thejawnVoiceFailedTimer = setTimeout(function () {
			thejawnVoiceFailedTimer = null;
			el.removeClass('thejawn_companion_failed');
		}, 4000);
		bubble.attr('data-voice', 'error');
		thejawnBubbleShowLocal(text || 'I could not listen.', false);
		return;
	}
	if (state === 'wake') {
		el.removeClass('thejawn_companion_understood');
		el.addClass('thejawn_companion_hearing');
		return;
	}
	if (state === 'partial') {
		el.removeClass('thejawn_companion_understood');
		el.addClass('thejawn_companion_hearing');
		if (thejawnVoiceReplyAt && Date.now() - thejawnVoiceReplyAt < 8000
				&& bubble.attr('data-voice') === 'reply') {
			return;
		}
		bubble.attr('data-voice', state);
		if (text) { thejawnBubbleShowLocal(text, false); }
		return;
	}
	if (state === 'heard') {
		el.removeClass('thejawn_companion_hearing');
		el.addClass('thejawn_companion_understood');
		bubble.attr('data-voice', state);
		thejawnBubbleShowLocal(text || 'I heard you.', false);
		thejawnBubblePlace(el);
		clearTimeout(thejawnVoiceCloseTimer);
		thejawnVoiceCloseTimer = setTimeout(function () {
			el.removeClass('thejawn_companion_understood');
		}, 8000);
		return;
	}
	/* listening: the ring and dot carry it; no status bubble opens. A fresh
	   answer stays readable for a few seconds before its own idle clock
	   settles it back to the face. */
	el.removeClass('thejawn_companion_hearing thejawn_companion_understood');
	if (thejawnVoiceReplyAt && Date.now() - thejawnVoiceReplyAt < 8000
			&& bubble.attr('data-voice') === 'reply') {
		return;
	}
	if (state === 'listening') { return; }
	if (text) {
		bubble.attr('data-voice', state || 'partial');
		thejawnBubbleShowLocal(text, false);
	}
}

/* The shell speaks a generic `jawnos:voice` event; this feature owns what to
   do with it. That keeps the websocket dispatcher from naming the companion. */
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('jawnos:voice', function (e) {
		thejawnVoiceState(e && e.detail ? e.detail : {});
	});
	/* The native overlay asks for the Guide chat through the manager; the
	   page owns the panel, so this is the one place it opens. A frame that
	   names a device opens only on that device: a fling on one machine must
	   not raise the Guide on another machine's page. */
	document.addEventListener('jawnos:chat', function (e) {
		var target = (e && e.detail) ? String(e.detail.target || '') : '';
		if (target) {
			var mine = (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '';
			if (!mine || mine !== target) { return; }
		}
		var action = (e && e.detail) ? String(e.detail.action || 'open') : 'open';
		if (action === 'toggle') { thejawnCompanionToggle(); return; }
		thejawnCompanionOpen();
	});
}

function thejawnVoiceCleanup() {
	thejawnVoiceActive = false;
	thejawnVoiceReplyAt = 0;
	if (typeof thejawnFaceAnnounceSpeaking === 'function') { thejawnFaceAnnounceSpeaking(false, 0, ''); }
	clearTimeout(thejawnVoiceCloseTimer);
	clearTimeout(thejawnVoiceFailedTimer);
	thejawnVoiceFailedTimer = null;
	var el = thejawnCompanionEl();
	el.attr('data-voice-on', '0');
	el.removeClass('thejawn_companion_listening thejawn_companion_hearing thejawn_companion_understood thejawn_companion_failed');
	el.removeAttr('data-voice-armed');
	el.find('.thejawn_bubble').removeAttr('data-voice');
	thejawnBubbleHide(true);
	if (thejawnVoiceWasOn) {
		thejawnBubbleStart();
	}
	else {
		thejawnCompanionSet(false);
	}
	thejawnVoiceWasOn = false;
}

function thejawnVoiceStop() {
	thejawnVoiceActive = false;
	if (typeof thejawnFaceAnnounceSpeaking === 'function') { thejawnFaceAnnounceSpeaking(false, 0, ''); }
	clearTimeout(thejawnVoiceFailedTimer);
	thejawnVoiceFailedTimer = null;
	var el = thejawnCompanionEl();
	el.removeClass('thejawn_companion_listening thejawn_companion_hearing thejawn_companion_understood thejawn_companion_failed');
	el.removeAttr('data-voice-armed');
	el.find('.thejawn_bubble').removeAttr('data-voice');
	thejawnBubbleHide(true);
	$.ajax({
		url: '/manager/sound/wake',
		type: 'POST',
		data: { action: 'disable' },
		dataType: 'json',
		error: function () {
			thejawnBubbleShowLocal('I could not stop listening.', false);
		}
	});
	setTimeout(function () {
		if (!thejawnVoiceActive) { thejawnVoiceCleanup(); }
	}, 5000);
}

/* A fresh page while the listener is already armed still shows him: the
   socket's voice frames are events, and this page was not there for the last
   one. One read on load is enough; the frames carry every change after it. */
var thejawnVoiceNativeTimer = null;
var thejawnVoiceLayoutTimer = null;

/* The page owns the in-app windows the native widget floats over. Once a
   second or two, tell the manager where the music player (and any other open
   window) is, plus the companion's ranked spots, so the widget can step to its
   number 2 instead of covering the player. */
function thejawnVoiceLayoutWindows() {
	var out = [];
	if (typeof document === 'undefined' || !document.querySelectorAll) { return out; }
	var nodes = document.querySelectorAll('.wind');
	for (var i = 0; i < nodes.length; i++) {
		var n = nodes[i];
		if (!n || !n.getBoundingClientRect) { continue; }
		var style = window.getComputedStyle ? window.getComputedStyle(n) : null;
		if (style && (style.display === 'none' || style.visibility === 'hidden'
				|| Number(style.opacity) === 0)) { continue; }
		var r = n.getBoundingClientRect();
		if (!r || r.width < 2 || r.height < 2) { continue; }
		if (r.right < 0 || r.bottom < 0 || r.left > window.innerWidth || r.top > window.innerHeight) { continue; }
		out.push({
			left: r.left, top: r.top, right: r.right, bottom: r.bottom,
			app: String(n.getAttribute('app') || '')
		});
	}
	/* The soft keyboard is a window too: the in-app dock and a native
	   keyboard that shrank the visual viewport both take the bottom of the
	   glass. Sending it in this same report is what lets the native overlay
	   and the desktop widget step clear on the frame the keys appear, instead
	   of waiting for a poll that never knew about them. */
	var innerW = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : 0;
	var innerH = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : 0;
	var keyboardTop = null;
	try { keyboardTop = thejawnCompanionDockTop(); } catch (e) { keyboardTop = null; }
	if (keyboardTop === null) {
		var view = thejawnCompanionVisualViewport();
		var bandBottom = thejawnCompanionNum(view.top, 0) + thejawnCompanionNum(view.h, 0);
		if (innerH > 0 && bandBottom > 0 && innerH - bandBottom > 120) {
			keyboardTop = bandBottom;
		}
	}
	if (keyboardTop !== null && isFinite(keyboardTop) && keyboardTop > 0
			&& innerW > 0 && innerH > keyboardTop) {
		out.push({
			left: 0, top: Math.round(keyboardTop),
			right: innerW, bottom: innerH, app: 'keyboard'
		});
	}
	return out;
}

function thejawnVoiceLayoutBoxes(list) {
	var out = [];
	if (!Array.isArray(list)) { return out; }
	for (var i = 0; i < list.length && out.length < 160; i++) {
		var box = list[i] || {};
		var left = Number(box.left), top = Number(box.top);
		var right = Number(box.right), bottom = Number(box.bottom);
		if (!isFinite(left) || !isFinite(top) || !isFinite(right) || !isFinite(bottom)) { continue; }
		if (right - left < 4 || bottom - top < 4) { continue; }
		out.push({ left: left, top: top, right: right, bottom: bottom });
	}
	return out;
}

function thejawnVoiceLayoutPayload() {
	var el = thejawnCompanionEl();
	var raw = (typeof jawnosPanelSpotGet == 'function')
		? jawnosPanelSpotGet('thejawn_companion') : null;
	var spots = null;
	if (raw) {
		try {
			var full = JSON.parse(raw);
			if (full && typeof full === 'object') {
				var areas = [];
				var list = full.areas || [];
				for (var i = 0; i < list.length; i++) {
					var a = list[i] || {};
					areas.push({ left: a.left, top: a.top, count: a.count, last: a.last });
				}
				spots = {
					left: full.left, top: full.top,
					manual: (full.manual && typeof full.manual === 'object')
						? { left: full.manual.left, top: full.manual.top } : null,
					areas: areas,
					/* When the page last saved this spot. The widget orders it against
					   its own last move, so the newest position wins across adaptive. */
					at: Number(full.at) || 0
				};
			}
		} catch (e) { spots = null; }
	}
	var pageObstacles = (typeof thejawnCompanionObstacles == 'function')
		? thejawnCompanionObstacles(false) : { controls: [], soft: [] };
	return {
		at: Date.now(),
		screen: (function () {
		var origin = thejawnCompanionViewportOrigin();
		return {
			x: window.screenX || 0,
			y: window.screenY || 0,
			chrome_x: Math.max(0, (window.outerWidth || 0) - (window.innerWidth || 0)),
			chrome_y: Math.max(0, (window.outerHeight || 0) - (window.innerHeight || 0)),
			/* The exact viewport origin measured from a live pointer event,
			   or the best browser fallback. The widget converts through this
			   same origin, so embedded shells do not add their own offset. */
			viewport_x: origin.x,
			viewport_y: origin.y,
			w: window.innerWidth || 0,
			h: window.innerHeight || 0
		};
	})(),
		windows: thejawnVoiceLayoutWindows(),
		/* The page's hard controls and soft text/pictures are obstacles too:
		   the native overlay avoids them in the desktop surface just as the
		   in-page companion does. */
		controls: thejawnVoiceLayoutBoxes(pageObstacles.controls),
		soft: thejawnVoiceLayoutBoxes(pageObstacles.soft),
		spots: spots,
		character: (function () {
			var svg = el.length ? el.find('svg')[0] : null;
			var mounted = svg ? String(svg.getAttribute('data-character') || '') : '';
			var chosen = el.length
				? String(el.attr('data-face-choice') || el.attr('data-character-choice') || '')
				: '';
			/* The page knows which character an app host put in front: it is
			   recorded when that host's face is adopted. While an app host is up
			   that name is the effective one - the rig may still be mid-swap and
			   the house row may say shuffle. Otherwise the mounted rig names
			   itself, and the mounted or house choice is the fallback. */
			var seen = (typeof thejawnCompanionCharacterSeen !== 'undefined')
				? String(thejawnCompanionCharacterSeen || '') : '';
			if (typeof thejawnCompanionAppHostActive !== 'undefined'
					&& thejawnCompanionAppHostActive && seen) { return seen; }
			return mounted || seen || chosen;
		})(),
		status: el.length ? String(el.attr('data-status') || 'active') : 'active',
		size: el.length ? thejawnCompanionSizeName(el.attr('data-size')) : 'medium',
		character_transition: el.length
			? String(el.attr('data-character-transition') || 'shuffle') : 'shuffle',
		relocate_transition: el.length
			? String(el.attr('data-relocate-transition') || '') === '1' : false,
		fullscreen: !!(document.fullscreenElement || document.webkitFullscreenElement),
		front: (typeof topWindow == 'function') ? String(topWindow() || '') : '',
		/* Whether this page window is actually on the glass. Adaptive uses it
		   to hand the face to the native companion on blur and take it back on
		   focus; the desktop widget hides while it is true. */
		focused: (typeof document.hasFocus === 'function') ? !!document.hasFocus() : true,
		visible: (typeof document.visibilityState !== 'undefined')
			? document.visibilityState !== 'hidden' : true
	};
}

var THEJAWN_VOICE_LAYOUT_BEAT_MS = 30000;
var thejawnVoiceLayoutLast = "";
var thejawnVoiceLayoutLastPayload = null;
var thejawnVoiceLayoutPostedAt = 0;

/* Which payload fields changed since the last report, for the move log. */
function thejawnVoiceLayoutChangedFields(prev, next) {
	if (!prev) { return ['initial']; }
	var keys = {}, k;
	for (k in prev) { if (Object.prototype.hasOwnProperty.call(prev, k)) { keys[k] = true; } }
	for (k in next) { if (Object.prototype.hasOwnProperty.call(next, k)) { keys[k] = true; } }
	var names = Object.keys(keys).sort();
	var out = [];
	for (var i = 0; i < names.length; i++) {
		if (JSON.stringify(prev[names[i]]) !== JSON.stringify(next[names[i]])) {
			out.push(names[i]);
		}
	}
	return out;
}

/* The native window (desktop widget or phone overlay) needs the page's desk
   report. Adaptive keeps the page face, but the widget still needs the same
   report so it can hide while the page is in front and place itself when it
   takes over. */
function thejawnVoiceLayoutOwner(el) {
	if (!el || !el.length) { return false; }
	return el.attr('data-voice-native') === '1'
		|| el.attr('data-voice-overlay') === '1'
		|| String(el.attr('data-voice-surface') || '') === 'adaptive';
}

function thejawnVoiceLayoutReport() {
	clearTimeout(thejawnVoiceLayoutTimer);
	thejawnVoiceLayoutTimer = null;
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	var payload = thejawnVoiceLayoutPayload();
	thejawnVoiceLayoutFrontSeen = String(payload.front || '');
	// `at` is the report's own clock, not a fact about the desk. In the key it
	// made every pass read as a change, so a still desk POSTed on every 3-6 s
	// pass instead of the five-second heartbeat (measured on `table`,
	// 2026-12-16). The key compares only what the widget actually draws.
	var compare = {};
	for (var field in payload) {
		if (Object.prototype.hasOwnProperty.call(payload, field) && field !== 'at') {
			compare[field] = payload[field];
		}
	}
	var signature = JSON.stringify(compare);
	/* The consumers still want the whole report: `at` tells the widget and the
	   bridge how old the layout is. Only the change key drops it. */
	var key = JSON.stringify(payload);
	var now = Date.now();
	var changed = signature !== thejawnVoiceLayoutLast;
	if (changed) {
		var changedFields = thejawnVoiceLayoutChangedFields(thejawnVoiceLayoutLastPayload, compare);
		thejawnCompanionLog('layout changed [' + changedFields.join(',') + ']'
			+ ' front=' + String(payload.front || '-')
			+ ' focused=' + !!payload.focused
			+ ' visible=' + !!payload.visible
			+ ' windows=' + ((payload.windows || []).length)
			+ ' controls=' + ((payload.controls || []).length)
			+ ' soft=' + ((payload.soft || []).length)
			+ ' spots=' + ((payload.spots && payload.spots.areas)
				? payload.spots.areas.length : 0));
		thejawnVoiceLayoutLastPayload = compare;
	}
	/* The manager and the floating window share one process on Android. Hand
	   a changed report straight to the native bridge so the face moves on
	   this frame, not on the overlay's next poll. An unchanged desk does not
	   re-push: the heartbeat below reaches the bridge only through a real
	   change, and the POST stays for the desktop widget and any other
	   reader of the saved layout. */
	if (changed && window.JawnOverlay && typeof window.JawnOverlay.layout === 'function') {
		try { window.JawnOverlay.layout(key); } catch (e) { }
	}
	/* The windows only move sometimes; a still desk needs a heartbeat, not a
	   write every second. A change posts at once; the unchanged heartbeat is
	   slow (30s) so a still page neither scans its DOM nor rewrites the file
	   the widget watches. Status, size and character changes arrive through
	   the observer below. */
	if (changed || now - thejawnVoiceLayoutPostedAt >= THEJAWN_VOICE_LAYOUT_BEAT_MS) {
		thejawnVoiceLayoutLast = signature;
		thejawnVoiceLayoutPostedAt = now;
		$.post('/manager/sound/wake/layout', { layout: key }, null, 'json');
	}
	thejawnVoiceLayoutTimer = setTimeout(thejawnVoiceLayoutReport, THEJAWN_VOICE_LAYOUT_BEAT_MS);
}

/* The page closing or reloading is a focus loss the native overlay must not
   wait a whole heartbeat to learn: beacon the same layout with focused:false.
   The manager's beat file is the fallback for a crash or a killed WebView,
   where no page handler runs at all. */
function thejawnVoiceLayoutLeave() {
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	var payload;
	try {
		payload = thejawnVoiceLayoutPayload();
		payload.focused = false;
		payload.visible = false;
	} catch (e) { return; }
	var body = 'layout=' + encodeURIComponent(JSON.stringify(payload));
	try {
		if (typeof navigator !== 'undefined' && typeof navigator.sendBeacon === 'function'
				&& typeof Blob !== 'undefined') {
			if (navigator.sendBeacon('/manager/sound/wake/layout',
					new Blob([body], { type: 'application/x-www-form-urlencoded' }))) {
				return;
			}
		}
	} catch (e) { /* fall through to a synchronous request */ }
	try {
		var xhr = new XMLHttpRequest();
		xhr.open('POST', '/manager/sound/wake/layout', false);
		xhr.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded');
		xhr.send(body);
	} catch (e) { /* the beat-file fallback still covers it */ }
}
if (typeof window !== 'undefined' && window.addEventListener) {
	window.addEventListener('pagehide', thejawnVoiceLayoutLeave);
	/* A page restored from the back/forward cache is live again: report its
	   focused layout so the overlay hands the glass back. */
	window.addEventListener('pageshow', function (event) {
		if (event && event.persisted
				&& thejawnVoiceLayoutOwner(thejawnCompanionEl())) {
			thejawnVoiceLayoutReport();
		}
	});
}

/* The window-move broadcaster. Every listener that knows a window moved
   (the panel system's jawnos:windows-changed, a drag in flight, a resize,
   a fullscreen change, a DOM move of a panel) calls this, and the report
   goes out on the next frame - requestAnimationFrame coalesces a burst of
   moves into one report without the old 150ms settle delay. The native
   overlays act on that same frame: Android through its bridge, the desktop
   widget through the layout file it already watches. The 30s heartbeat in
   thejawnVoiceLayoutReport stays only as a stale-desk fallback. */
var thejawnVoiceLayoutFrame = null;
var thejawnVoiceLayoutListeners = [];

function thejawnVoiceLayoutSubscribe(fn) {
	if (typeof fn === 'function') { thejawnVoiceLayoutListeners.push(fn); }
}

function thejawnVoiceLayoutBroadcast() {
	var listeners = thejawnVoiceLayoutListeners.slice();
	for (var i = 0; i < listeners.length; i++) {
		try { listeners[i](); } catch (e) { }
	}
	thejawnVoiceLayoutPoke();
}

function thejawnVoiceLayoutPoke() {
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	if (thejawnVoiceLayoutFrame !== null) { return; }
	var run = function () {
		thejawnVoiceLayoutFrame = null;
		thejawnVoiceLayoutReport();
	};
	if (typeof window !== 'undefined' && window.requestAnimationFrame) {
		thejawnVoiceLayoutFrame = window.requestAnimationFrame(run);
	}
	else {
		thejawnVoiceLayoutFrame = setTimeout(run, 0);
	}
}

/* A panel dragged with the pointer moves continuously, and panels moved by
   script (fit, stack, a class/style change) move without any pointer at
   all. Poke on both: pointermove only while a button is held, so an idle
   pointer costs nothing, and a MutationObserver over the desk for scripted
   moves. The frame coalescing above keeps either source to one report per
   frame, and an unchanged desk posts only the slow heartbeat.

   The clock, the sync dot and the second-by-second duration readouts rewrite
   their text or class while the desk is still; they are not window moves, so
   their records are dropped before the broadcast. Without that, the 1 Hz
   clock woke the full report every second (measured on the laptop,
   2026-12-19). The Music window's transport readouts (elapsed/total clocks,
   seek thumb and progress bar) change every second during playback too, so
   they are quiet as well; real `.wind` moves and companion status changes
   still broadcast. */
var thejawnVoiceLayoutQuietSelector = '#taskbar_clock, #yellow_dot, .dot_info, .sync_ring, .sync_mark, .since, .time, #video_time_display, #elapsed_progress, #total_progress, #cursor, #progress_bar, #video_position, .music_seek';
function thejawnVoiceLayoutQuiet(node) {
	try {
		var el = (node && node.nodeType === 1) ? node : (node && node.parentElement);
		if (!el || !el.closest) { return false; }
		return !!el.closest(thejawnVoiceLayoutQuietSelector);
	} catch (e) { return false; }
}
function thejawnVoiceLayoutRelevant(records) {
	var list = records || [];
	for (var i = 0; i < list.length; i++) {
		if (list[i] && !thejawnVoiceLayoutQuiet(list[i].target)) { return true; }
	}
	return false;
}
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('pointerdown', thejawnCompanionNoteOrigin, true);
	document.addEventListener('pointermove', thejawnCompanionNoteOrigin, true);
	document.addEventListener('mousemove', thejawnCompanionNoteOrigin, true);
	document.addEventListener('pointermove', function (e) {
		if (e && e.buttons) { thejawnVoiceLayoutBroadcast(); }
	});
}
if (typeof MutationObserver !== 'undefined' && typeof document !== 'undefined'
		&& document.documentElement) {
	new MutationObserver(function (records) {
		if (thejawnVoiceLayoutRelevant(records)) { thejawnVoiceLayoutBroadcast(); }
	})
		.observe(document.documentElement, {
			childList: true, subtree: true,
			attributes: true,
			attributeFilter: ['style', 'class', 'hidden', 'data-status', 'data-size',
				'data-character-choice', 'data-face-choice', 'data-frame-inset',
				'data-character-transition', 'data-relocate-transition',
				'data-companion-on', 'data-voice-surface', 'data-voice-native', 'data-voice-overlay']
		});
}

/* The app in front can change without a drag: a dock click, a hash route, the
   Guide opening over the page. The report already names the front window, so
   watch the moments the page knows it moved and report the new front at once -
   the character follows the app, not the 30s heartbeat. */
var thejawnVoiceLayoutFrontSeen = '';
function thejawnVoiceLayoutFrontWatch() {
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	var front = (typeof topWindow == 'function') ? String(topWindow() || '') : '';
	if (front === thejawnVoiceLayoutFrontSeen) { return; }
	thejawnVoiceLayoutFrontSeen = front;
	thejawnVoiceLayoutReport();
}

$(document).on('jawnos:windows-changed', thejawnVoiceLayoutFrontWatch);
$(document).on('pointerup', thejawnVoiceLayoutFrontWatch);
$(window).on('hashchange', thejawnVoiceLayoutFrontWatch);

/* Every one of these is a window-move listener feeding the one broadcaster:
   the report leaves on the next frame, not on the heartbeat. */
$(document).on('jawnos:windows-changed', thejawnVoiceLayoutBroadcast);
$(document).on('pointerup pointercancel', thejawnVoiceLayoutBroadcast);
$(window).on('resize', thejawnVoiceLayoutBroadcast);
/* A soft keyboard can shrink the visual viewport without a window resize
   (mobile browsers and some WebViews). Report that band immediately too. */
if (typeof window !== 'undefined' && window.visualViewport
		&& window.visualViewport.addEventListener) {
	window.visualViewport.addEventListener('resize', thejawnVoiceLayoutBroadcast);
	window.visualViewport.addEventListener('scroll', thejawnVoiceLayoutBroadcast);
}
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('fullscreenchange', thejawnVoiceLayoutBroadcast);
	document.addEventListener('webkitfullscreenchange', thejawnVoiceLayoutBroadcast);
}
/* The Qt shell's own window move/resize (Super+Left/Right) is not a DOM event;
   it calls this from moveEvent/resizeEvent so the layout reports at once. */
window.jawnosShellGeometryChanged = thejawnVoiceLayoutBroadcast;
/* Other page code can subscribe to the same broadcast instead of keeping
   its own timer. */
window.jawnosWindowsMoved = thejawnVoiceLayoutSubscribe;

var thejawnVoiceWidgetStartTimer = null;
var thejawnVoiceWatchSeen = '';

/* The native widget can come back while this page is already open. Take the
   page companion off the glass again and resume the layout report, without a
   reload and without moving the caret. */
var thejawnVoiceAdaptiveBound = false;
var thejawnVoiceAdaptiveWidgetTry = 0;
/* Whether this machine actually has an OS companion to hand the face to.
   On a plain browser with no desktop widget the page keeps drawing instead
   of vanishing on blur. */
var thejawnVoiceAdaptiveNativeUp = false;

/* Adaptive: the page draws while this window is visible and focused; when it
   is hidden or loses focus the native companion takes the glass. The widget
   reads the same fact from the layout report and hides itself while true. */
function thejawnVoiceAdaptivePageFront() {
	if (typeof document.visibilityState !== 'undefined'
			&& document.visibilityState === 'hidden') { return false; }
	if (typeof document.hasFocus === 'function') { return !!document.hasFocus(); }
	return true;
}

/* Whether the native desktop/Android Jawn is on the glass right now: the
   desktop surface with its widget running (data-voice-native), the Android
   overlay (data-voice-overlay), or adaptive with its native companion up. */
function thejawnCompanionNativeActive() {
	var el = thejawnCompanionEl();
	if (!el.length) { return false; }
	if (el.attr('data-voice-native') === '1' || el.attr('data-voice-overlay') === '1') {
		return true;
	}
	return String(el.attr('data-voice-surface') || '') === 'adaptive'
		&& !!thejawnVoiceAdaptiveNativeUp;
}

/* The camera may keep running while the WebUI is hidden only when the page is
   still showing Jawn somewhere the person can see him: the desktop/adaptive
   native Jawn. A plain browser or WebUI-only surface still stops on hidden. */
function thejawnCompanionCameraAllowed() {
	return (typeof document === 'undefined' || !document.hidden
		|| thejawnCompanionNativeActive());
}

/* Surface or native-availability changes can happen while the page is hidden;
   tell eye tracking so it re-checks its camera hold and gaze loop. */
function thejawnCompanionGazeNotice() {
	try {
		if (typeof window.jawnosEyeTrackingApply === 'function') { window.jawnosEyeTrackingApply(); }
	} catch (e) {}
	try {
		if (typeof window.jawnosGazeSync === 'function') { window.jawnosGazeSync(); }
	} catch (e) {}
	try {
		if (typeof window.jawnosGestureWatchSync === 'function') { window.jawnosGestureWatchSync(); }
	} catch (e) {}
}
if (typeof window !== 'undefined') {
	window.jawnosCompanionNativeActive = thejawnCompanionNativeActive;
	window.jawnosCompanionCameraAllowed = thejawnCompanionCameraAllowed;
}

/* The native overlay is the adaptive surface's other half, and the page keeps
   its own spot in the browser. The manager holds the spot the overlay last
   reported; adopting it keeps one position for the one Jawn, whichever half
   is on the glass. The overlay reports screen pixels, the page stores viewport
   pixels, so convert with the same screen/chrome offset the layout uses. */
function thejawnVoiceAdoptWidgetSpot(spot) {
	if (!spot || spot.ok === 0
			|| String(spot.surface || 'adaptive') !== 'adaptive') { return false; }
	var left = Number(spot.left), top = Number(spot.top), at = Number(spot.at) || 0;
	if (!isFinite(left) || !isFinite(top) || !(at > 0)) { return false; }
	var el = thejawnCompanionEl();
	if (!el.length || typeof jawnosPanelSpotGet != 'function'
			|| typeof jawnosPanelSpotSet != 'function') { return false; }
	var data = {};
	try {
		var raw = jawnosPanelSpotGet('thejawn_companion');
		data = raw ? (JSON.parse(raw) || {}) : {};
	} catch (e) { data = {}; }
	/* A page drop made after the overlay's report is the newer position. */
	if (at <= (Number(data.at) || 0)) { return false; }
	var origin = thejawnCompanionViewportOrigin();
	var g = thejawnCompanionGlass(el);
	var gw = g.w, gh = g.h, over = g.over;
	if (el.css('display') === 'none') {
		/* A hidden element measures nothing; clamp with the size he will be
		   drawn at, not the 72px fallback, or the store can sit past the edge. */
		var px = thejawnCompanionSizePx(thejawnCompanionSizeNow(el),
			el.attr('data-compact') === '1');
		gw = px.w;
		gh = px.h;
		over = thejawnCompanionFrameOver(el.attr('data-frame-inset'), gw, gh);
	}
	var placed = thejawnCompanionClampPos(
		thejawnCompanionViewportSpot({ left: left, top: top }, origin),
		gw, gh, g.vw, g.vh, g.limit, g.bar, over);
	/* A widget avoidance step is not the person's pin: only a real manual drop
	   carries that flag, so the page's ranking can bring him home once clear. */
	var manual = !(spot.manual === 0 || spot.manual === false
		|| spot.manual === '0' || spot.manual === 'false');
	var payload = {
		left: placed.left, top: placed.top,
		vw: Math.round(g.vw), vh: Math.round(g.vh),
		areas: Array.isArray(data.areas) ? data.areas : [],
		manual: manual ? { left: placed.left, top: placed.top } : null,
		at: at
	};
	jawnosPanelSpotSet('thejawn_companion', JSON.stringify(payload));
	thejawnCompanionManualSpot = payload.manual;
	/* A hand-back restores from the store before showing him; if he is already
	   on the glass, move him now unless the person is holding him. */
	if (el.css('display') !== 'none' && !thejawnCompanionHeld(el)) {
		thejawnCompanionPlace(el, { left: payload.left, top: payload.top });
	}
	return true;
}

/* Ask the manager for the overlay's spot, then let the caller show the face.
   One small request on a focus; the timeout keeps a slow manager from leaving
   the desk without a Jawn. */
function thejawnVoiceSpotAdopt(done) {
	var finished = false;
	var timer = null;
	var finish = function () {
		if (finished) { return; }
		finished = true;
		if (timer) { clearTimeout(timer); timer = null; }
		if (typeof done === 'function') { done(); }
	};
	$.get('/manager/sound/wake', function (w) {
		thejawnCompanionAdoptSpec(w);
		/* A timed-out read must not pull a face that is already on the glass
		   later, once the person is back at the page. */
		if (!finished && w && w.widget_spot) { thejawnVoiceAdoptWidgetSpot(w.widget_spot); }
		finish();
	}, 'json').fail(finish);
	timer = setTimeout(finish, 800);
}

function thejawnVoiceAdaptiveApply() {
	var el = thejawnCompanionEl();
	if (!el.length || String(el.attr('data-voice-surface') || '') !== 'adaptive') { return; }
	if (el.attr('data-voice-native') === '1' || el.attr('data-voice-overlay') === '1') {
		thejawnVoiceLayoutReport();
		return;
	}
	var front = thejawnVoiceAdaptivePageFront();
	if (!front && thejawnVoiceAdaptiveNativeUp) {
		/* Leaving the window is not turning him off: keep data-on and the
		   setting, and let the native companion take over until focus returns. */
		thejawnCompanionLog('adaptive hide page face front=0 native=1');
		thejawnCompanionSet(false);
	}
	else if (front && el.attr('data-companion-on') === 'on'
			&& el.css('display') === 'none') {
		thejawnCompanionLog('adaptive show page face front=1 native='
			+ (thejawnVoiceAdaptiveNativeUp ? 1 : 0));
		if (thejawnVoiceAdaptiveNativeUp) {
			thejawnVoiceSpotAdopt(function () { thejawnCompanionSet(true); });
		}
		else { thejawnCompanionSet(true); }
	}
	thejawnVoiceLayoutReport();
}

function thejawnVoiceAdaptiveBind() {
	if (thejawnVoiceAdaptiveBound) { return; }
	thejawnVoiceAdaptiveBound = true;
	$(window).on('focus', thejawnVoiceAdaptiveApply);
	$(window).on('blur', thejawnVoiceAdaptiveApply);
	$(document).on('visibilitychange', thejawnVoiceAdaptiveApply);
}

/* The desktop widget is the adaptive surface's other half. If it is not up
   (the desktop app restarted, or adaptive was chosen elsewhere), ask the
   manager to start it; on Android the native overlay already exists. */
function thejawnVoiceAdaptiveEnsureWidget(widgetRunning) {
	if (typeof window !== 'undefined' && window.JawnOverlay) { return; }
	if (widgetRunning) { return; }
	var now = Date.now();
	if (now - thejawnVoiceAdaptiveWidgetTry < 30000) { return; }
	thejawnVoiceAdaptiveWidgetTry = now;
	$.post('/manager/sound/wake/surface', { surface: 'adaptive' }, null, 'json');
}

function thejawnVoiceAdaptiveStart(widgetRunning) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var bridge = (typeof window !== 'undefined' && window.JawnOverlay
		&& typeof window.JawnOverlay.surface === 'function');
	thejawnVoiceAdaptiveNativeUp = !!(bridge || widgetRunning);
	el.removeAttr('data-voice-native');
	thejawnVoiceAdaptiveBind();
	thejawnVoiceAdaptiveEnsureWidget(widgetRunning);
	thejawnVoiceAdaptiveApply();
	thejawnCompanionGazeNotice();
}

function thejawnVoiceAdoptNative() {
	clearTimeout(thejawnVoiceWidgetStartTimer);
	thejawnVoiceWidgetStartTimer = null;
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (String(el.attr('data-voice-surface') || '') === 'adaptive') {
		thejawnVoiceAdaptiveStart();
		return;
	}
	thejawnCompanionLog('adopt native surface=' + (el.attr('data-voice-surface') || '-')
		+ '; page face hidden');
	el.attr('data-voice-native', '1');
	el.attr('data-on', 'off');
	el.removeClass('thejawn_companion_listening thejawn_companion_hearing thejawn_companion_understood');
	el.removeAttr('data-voice-armed');
	el.find('.thejawn_bubble').removeAttr('data-voice');
	thejawnBubbleHide(true);
	if (typeof thejawnCompanionSet === 'function') { thejawnCompanionSet(false); }
	thejawnVoiceLayoutReport();
	thejawnVoiceNativeWatch();
	thejawnCompanionGazeNotice();
}

/* The Android app's floating Jawn is the same face in its own window. While
   it is up, the page keeps reporting its windows and usual spots but stops
   drawing the face here: one Jawn on the glass, and the page's whole renderer
   gets to stay still. The app injects this after the manager has loaded. */
function jawnosCompanionOverlay(on) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	clearTimeout(thejawnVoiceWidgetStartTimer);
	thejawnVoiceWidgetStartTimer = null;
	if (on) {
		thejawnCompanionLog('native overlay on; page face hidden');
		el.attr('data-voice-overlay', '1');
		thejawnCompanionSet(false);
		thejawnVoiceLayoutReport();
		thejawnCompanionGazeNotice();
		return;
	}
	el.removeAttr('data-voice-overlay');
	clearTimeout(thejawnVoiceLayoutTimer);
	thejawnVoiceLayoutTimer = null;
	var wasOn = el.attr('data-companion-on') === 'on';
	thejawnCompanionLog('native overlay off; page companion ' + (wasOn ? 'on' : 'off'));
	el.attr('data-on', wasOn ? 'on' : 'off');
	if (wasOn) {
		if (String(el.attr('data-voice-surface') || '') === 'adaptive') {
			thejawnVoiceAdaptiveApply();
		}
		else { thejawnCompanionSet(true); }
	}
	thejawnCompanionGazeNotice();
}
if (typeof window !== 'undefined') { window.jawnosCompanionOverlay = jawnosCompanionOverlay; }

/* Self-heal a stuck native overlay: the app drives jawnosCompanionOverlay
   on focus changes, and one injection can be missed (it lands while the
   page is still loading, or the app stops calling it once the surface is
   webui), leaving data-voice-overlay=1 and the page face hidden for good:
   the start watch stands down while the overlay is up, and adaptive apply
   returns early on it. On a focus return, ask the manager: only a webui
   surface heals here, so a real desktop/adaptive overlay is untouched. */
var thejawnVoiceResyncBusy = false;
function thejawnVoiceSurfaceResync() {
	var el = thejawnCompanionEl();
	if (!el.length || el.attr('data-voice-overlay') !== '1' || thejawnVoiceResyncBusy) { return; }
	thejawnVoiceResyncBusy = true;
	$.get('/manager/sound/wake', function (w) {
		thejawnVoiceResyncBusy = false;
		var now = thejawnCompanionEl();
		if (!now.length || now.attr('data-voice-overlay') !== '1') { return; }
		if (!w || String(w.surface || '') !== 'webui') { return; }
		thejawnCompanionLog('surface resync webui; clearing stuck native overlay');
		now.attr('data-voice-surface', 'webui');
		jawnosCompanionOverlay(false);
		var after = thejawnCompanionEl();
		if (after.length && after.attr('data-companion-on') === 'on') {
			thejawnCompanionSet(true);
		}
	}, 'json').fail(function () { thejawnVoiceResyncBusy = false; });
}
if (typeof window !== 'undefined' && window.addEventListener) {
	window.addEventListener('focus', thejawnVoiceSurfaceResync);
	window.addEventListener('pageshow', function (event) {
		if (event && event.persisted) { thejawnVoiceSurfaceResync(); }
	});
}
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('visibilitychange', function () {
		if (document.visibilityState === 'visible') { thejawnVoiceSurfaceResync(); }
	});
}

function thejawnVoiceWidgetStartWatch() {
	var el = thejawnCompanionEl();
	if (!el.length || el.attr('data-voice-native') === '1'
			|| el.attr('data-voice-overlay') === '1'
			|| el.attr('data-voice-surface') === 'webui') {
		thejawnVoiceWidgetStartTimer = null;
		return;
	}
	clearTimeout(thejawnVoiceWidgetStartTimer);
	// A hand-over is a rare event; the page must not spend a request every two
	// seconds learning that nothing changed. The same goes for the native
	// window's own watch below.
	thejawnVoiceWidgetStartTimer = setTimeout(function () {
		$.get('/manager/sound/wake', function (w) {
			thejawnCompanionAdoptSpec(w);
			var watch = w ? [String(w.surface || ''), w.widget_running ? 1 : 0,
				w.listening ? 1 : 0].join('|') : '';
			if (watch && watch !== thejawnVoiceWatchSeen) {
				thejawnVoiceWatchSeen = watch;
				thejawnCompanionLog('watch surface=' + String((w && w.surface) || '-')
					+ ' widget_running=' + (w && w.widget_running ? 1 : 0)
					+ ' listening=' + (w && w.listening ? 1 : 0)
					+ ' page_native=' + (thejawnCompanionEl().attr('data-voice-native') || '0')
					+ ' page_overlay=' + (thejawnCompanionEl().attr('data-voice-overlay') || '0'));
			}
			/* The overlay may have moved while the page was behind it; the
			   same reading carries the spot it last reported. */
			if (w && String(w.surface) === 'adaptive' && w.widget_spot) {
				thejawnVoiceAdoptWidgetSpot(w.widget_spot);
			}
			var now = thejawnCompanionEl();
			if (!now.length || now.attr('data-voice-native') === '1') {
				thejawnVoiceWidgetStartTimer = null;
				return;
			}
			if (w && w.surface) {
				now.attr('data-voice-surface', String(w.surface));
			}
			if (w && String(w.surface) === 'webui') {
				/* Adaptive may have hidden the page face on blur; a switch back
				   to WebUI on this machine means the page owns him again. */
				var pageOn = now.attr('data-companion-on') === 'on';
				now.attr('data-on', pageOn ? 'on' : 'off');
				if (pageOn && now.css('display') === 'none') { thejawnCompanionSet(true); }
				thejawnVoiceLayoutLast = '';
			}
			if (w && String(w.surface) === 'adaptive') {
				thejawnVoiceAdaptiveStart(w.widget_running);
				thejawnVoiceWidgetStartWatch();
				return;
			}
			if (w && w.widget_running) { thejawnVoiceAdoptNative(); return; }
			thejawnVoiceWidgetStartWatch();
		}, 'json').fail(function () {
			thejawnVoiceWidgetStartWatch();
		});
	}, 10000);
}

/* The native widget owns the floating Jawn, but it can be quit while this page
   is still open. Watch its pid through the same wake reading; when it goes
   away, take the page companion back over so the desk still has a Jawn (and
   the listening indicator) without a reload. */
function thejawnVoiceNativeWatch() {
	var el = thejawnCompanionEl();
	if (!el.length || el.attr('data-voice-native') !== '1') { return; }
	clearTimeout(thejawnVoiceNativeTimer);
	thejawnVoiceNativeTimer = setTimeout(function () {
		var current = thejawnCompanionEl();
		if (!current.length || current.attr('data-voice-native') !== '1') { return; }
		$.get('/manager/sound/wake', function (w) {
			thejawnCompanionAdoptSpec(w);
			if (w && String(w.surface) === 'adaptive' && w.widget_spot) {
				thejawnVoiceAdoptWidgetSpot(w.widget_spot);
			}
			var now = thejawnCompanionEl();
			if (!now.length || now.attr('data-voice-native') !== '1') { return; }
			if (w && w.surface) {
				now.attr('data-voice-surface', String(w.surface));
			}
			if (w && String(w.surface) === 'adaptive') {
				now.removeAttr('data-voice-native');
				thejawnVoiceAdaptiveStart(w.widget_running);
				thejawnVoiceWidgetStartWatch();
				return;
			}
			if (w && w.widget_running) {
				thejawnVoiceNativeWatch();
				return;
			}
			now.removeAttr('data-voice-native');
			clearTimeout(thejawnVoiceLayoutTimer);
			thejawnVoiceLayoutTimer = null;
			var wasOn = now.attr('data-companion-on') === 'on';
			now.attr('data-on', wasOn ? 'on' : 'off');
			if (w && w.listening) {
				thejawnVoiceState({
					state: 'listening',
					text: 'Listening for "' + (w.mode_label || 'Hey Jawn') + '".'
				});
			}
			else if (wasOn) {
				thejawnCompanionSet(true);
			}
			thejawnCompanionGazeNotice();
			thejawnVoiceWidgetStartWatch();
		}, 'json').fail(function () {
			/* The manager is restarting; try again. */
			thejawnVoiceNativeWatch();
		});
	}, 10000);
}

$(function () {
	var el = thejawnCompanionEl();
	if (el.length) {
		thejawnCompanionLog('boot surface=' + (el.attr('data-voice-surface') || '-')
			+ ' native=' + (el.attr('data-voice-native') || '0')
			+ ' overlay=' + (el.attr('data-voice-overlay') || '0')
			+ ' companion_on=' + (el.attr('data-companion-on') || '-'));
	}
	if (el.attr('data-voice-native') === '1') {
		thejawnVoiceNativeWatch();
		thejawnVoiceLayoutReport();
		return;
	}
	if (String(el.attr('data-voice-surface') || '') === 'adaptive') {
		thejawnVoiceAdaptiveStart();
	}
	thejawnVoiceWidgetStartWatch();
	if (el.attr('data-voice-on') === '1') {
		thejawnVoiceState({
			state: 'listening',
			text: 'Listening for "' + (el.attr('data-voice-label') || 'Hey Jawn') + '".'
		});
		return;
	}
	$.get('/manager/sound/wake', function (w) {
		thejawnCompanionAdoptSpec(w);
		if (w && String(w.surface) === 'adaptive') {
			el.attr('data-voice-surface', 'adaptive');
			/* A reload in adaptive opens at the overlay's last spot, not at
			   the page's older drop. */
			if (w.widget_spot) { thejawnVoiceAdoptWidgetSpot(w.widget_spot); }
			thejawnVoiceAdaptiveStart(w.widget_running);
		}
		else if (w && w.widget_running) {
			thejawnVoiceAdoptNative();
			return;
		}
		if (w && w.listening) {
			thejawnVoiceState({
				state: 'listening',
				text: 'Listening for "' + (w.mode_label || 'Hey Jawn') + '".'
			});
		}
	}, 'json');
});

/* A reload can restore focus to the companion because it carries tabindex=0.
   He is a desk ornament, not the page's first field: if the browser put the
   caret on him (or in his bubble) during load, give it back to the page. */
$(function () {
	setTimeout(function () {
		var el = document.getElementById('thejawn_companion');
		var active = document.activeElement;
		if (!el || !active) { return; }
		if (active === el || (el.contains && el.contains(active))) {
			try { active.blur(); } catch (e) {}
		}
	}, 0);
});

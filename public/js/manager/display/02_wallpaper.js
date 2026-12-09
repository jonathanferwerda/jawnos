// The Wallpaper card: one tile per source, a Shuffle tile, an opacity slider,
// and Remove on a house picture. A pick is stored as the device's `wallpaper`
// misc setting; the browser's localStorage stays a fast-paint cache, so an
// older client that only knows background_images keeps working.

function displayWallpaperInit() {
	$(document).off('click', '.display_wallpaper_pick').on('click', '.display_wallpaper_pick', function() {
		displayWallpaperApply(displayCurrentDevice, $(this).attr('data-value') || '');
	});
	$(document).off('click', '.display_house_remove').on('click', '.display_house_remove', function(event) {
		event.stopPropagation();
		displayHouseRemove($(this).attr('data-uuid') || '', $(this).closest('.display_wallpaper_cell'));
	});
	$(document).off('input', '#display_wallpaper_opacity').on('input', '#display_wallpaper_opacity', function() {
		displayOpacityLabel();
		if (displayDeviceIsThisMachine(displayCurrentDevice)) {
			$('#background').css({ 'opacity': $(this).val() });
		}
	});
	$(document).off('change', '#display_wallpaper_opacity').on('change', '#display_wallpaper_opacity', function() {
		var device = displayCurrentDevice;
		var value = $(this).val();
		var mine = displayDeviceIsThisMachine(device);
		if (mine) { localStorage.setItem('background_images_opacity', value); }
		displaySave(device, { wallpaper_opacity: value }, function() {
			displayOpacityLabel();
		});
	});
	// How long one shuffled picture stays before it changes. It is a plain row, so
	// no repaint is needed; the next poll reads the same timeout and the stable
	// shuffle window moves to it.
	$(document).off('change', '#display_wallpaper_timeout').on('change', '#display_wallpaper_timeout', function() {
		displaySave(displayCurrentDevice, { wallpaper_timeout: $(this).val() });
	});
	displayWallpaperOpenSelected();
}

function displayOpacityLabel() {
	var value = $('#display_wallpaper_opacity').val();
	if (value === '' || value == null) { value = 1; }
	$('#display_wallpaper_opacity_value').text(Math.round(Number(value) * 100) + '%');
}

function displayWallpaperSelect(value) {
	$('.display_wallpaper_cell').each(function() {
		$(this).toggleClass('selected', ($(this).attr('data-value') || '') === value);
	});
	displayWallpaperOpenSelected();
}

// A group collapses by default so the card stays short, but the picture this
// device is wearing must never be hidden behind a closed heading: open the
// group that holds the selected tile.
function displayWallpaperOpenSelected() {
	$('.display_wallpaper_cell.selected').each(function() {
		$(this).closest('details.display_wallpaper_group').prop('open', true);
	});
}

// One press on a tile. The pick and its opacity are written together, so the
// first apply from an older browser also migrates the localStorage opacity.
function displayWallpaperApply(device, value) {
	if (!device) { return; }
	var opacity = $('#display_wallpaper_opacity').val();
	var settings = { wallpaper: value };
	if (opacity !== '' && opacity != null) { settings.wallpaper_opacity = opacity; }
	displaySave(device, settings, function(response) {
		displayWallpaperSelect(value);
		if (!response || !response.this_machine) { return; }
		var pick = response.wallpaper || displayWallpaperPickFromCatalog(value);
		// The save answers with the pick this machine will actually show; keep the
		// legacy gate in step with it so the next viewer/rail poll agrees.
		var on = !!(pick && pick.kind && pick.kind !== 'plain');
		localStorage.setItem('background_images', on ? 'on' : 'off');
		if (settings.wallpaper_opacity != null) {
			localStorage.setItem('background_images_opacity', settings.wallpaper_opacity);
		}
		if (on) { $('#background').show(); }
		displayWallpaperPaint(pick);
		// Keep the view's own payload in step with the optimistic pick. Every pan
		// over the timeline repaints the backdrop from response.appts.__specs,
		// and the pan's merge keeps the drag's own specs, so a stale payload here
		// was what put the previous picture back once the short hold expired.
		if (typeof response !== 'undefined' && response && response.appts && response.appts['__specs']) {
			response.appts['__specs']['wallpaper'] = pick;
		}
		if (typeof appts !== 'undefined' && appts && appts['__specs']) {
			appts['__specs']['wallpaper'] = pick;
		}
		// Hold the pressed pick for a few seconds: an appointment poll already in
		// flight may carry the previous picture and would otherwise repaint it.
		if (typeof window !== 'undefined' && pick) {
			window.displayWallpaperHold = {
				value: pick.value || value,
				pick: pick,
				until: Date.now() + 8000
			};
		}
	});
}

// Paint the pick in the real backdrop at once, so a press shows its effect
// without waiting for the next appointment poll.
function displayWallpaperPaint(pick) {
	if (typeof backgroundPrinter !== 'function') { return; }
	if (!pick) { pick = { kind: 'plain' }; }
	backgroundPrinter({ __specs: { wallpaper: pick } }, { clothesline: [] });
	if (pick.kind === 'plain' && typeof desk_visible !== 'undefined' && desk_visible && typeof deskPrinter === 'function') {
		// the desk canvas was left clear while a picture was on; repaint its paint
		desk_paint_key = '';
		deskPrinter();
	}
}

// A local fallback pick for shuffle (the server normally answers with one).
function displayWallpaperPickFromCatalog(value) {
	if (!value) { return null; }
	var opacity = $('#display_wallpaper_opacity').val();
	if (value === 'plain') { return { kind: 'plain', opacity: opacity }; }
	if (value.indexOf('landscape:') === 0) {
		var file = value.slice('landscape:'.length);
		var landscapes = displayCatalog.landscapes || [];
		for (var i = 0; i < landscapes.length; i++) {
			if (landscapes[i].file === file) {
				return { kind: 'landscape', file: file, url: landscapes[i].url, title: landscapes[i].title, opacity: opacity };
			}
		}
		return null;
	}
	if (value.indexOf('house:') === 0) {
		var uuid = value.slice('house:'.length);
		var house = displayCatalog.house || [];
		for (var j = 0; j < house.length; j++) {
			if (house[j].uuid === uuid) {
				return { kind: 'house', house: house[j], opacity: opacity };
			}
		}
		return null;
	}
	if (value === 'shuffle') {
		var pool = (displayCatalog.house || []).slice();
		pool = pool.concat(displayCatalog.landscapes || []);
		if (!pool.length) { return { kind: 'plain', opacity: opacity }; }
		var picked = pool[Math.floor(Math.random() * pool.length)];
		if (picked.uuid) { return { kind: 'house', house: picked, opacity: opacity }; }
		return { kind: 'landscape', file: picked.file, url: picked.url, title: picked.title, opacity: opacity };
	}
	return null;
}

// Unlist a house picture from the shared catalog. A device that still names it
// falls back to a random picture on the server, so nothing has to be rewritten
// on every other device's row.
function displayHouseRemove(uuid, cell) {
	if (!uuid) { return; }
	$.ajax({
		url: '/manager/display/house_remove',
		type: 'POST',
		dataType: 'json',
		data: { uuid: uuid },
		success: function(response) {
			if (!response || !response.ok) { return; }
			cell.remove();
			var house = displayCatalog.house || [];
			var kept = [];
			for (var i = 0; i < house.length; i++) {
				if (house[i].uuid !== uuid) { kept.push(house[i]); }
			}
			displayCatalog.house = kept;
			$('.display_wallpaper_cell').each(function() {
				if (($(this).attr('data-value') || '') === ('house:' + uuid)) {
					$(this).removeClass('selected');
				}
			});
		}
	});
}

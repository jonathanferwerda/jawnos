// The Wallpaper card: one tile per source, a Shuffle tile, an opacity slider,
// and Remove on a house picture. A pick is stored as the device's `wallpaper`
// misc setting; the browser's localStorage stays a fast-paint cache, so an
// older client that only knows background_images keeps working.
//
// The selected tile and the open groups belong to one window; the catalog and
// the saved settings are the page's shared server answer.

function displayWallpaperInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var st = displayView(w);
	$(document).off('click.display_wallpaper_pick').on('click.display_wallpaper_pick', '.display_wallpaper_pick', function() {
		var self = displayWind(this);
		var s = displayView(self);
		displayWallpaperApply(self, s ? s.device : '', $(this).attr('data-value') || '');
	});
	$(document).off('click.display_house_remove').on('click.display_house_remove', '.display_house_remove', function(event) {
		event.stopPropagation();
		displayHouseRemove(displayWind(this), $(this).attr('data-uuid') || '', $(this).closest('.display_wallpaper_cell'));
	});
	$(document).off('input.display_opacity').on('input.display_opacity', '#display_wallpaper_opacity', function() {
		var self = displayWind(this);
		var s = displayView(self);
		displayOpacityLabel(self);
		if (s && displayDeviceIsThisMachine(self, s.device)) {
			$('#background').css({ 'opacity': $(this).val() });
		}
	});
	$(document).off('change.display_opacity').on('change.display_opacity', '#display_wallpaper_opacity', function() {
		var self = displayWind(this);
		var s = displayView(self);
		if (!s) { return; }
		var device = s.device;
		var value = $(this).val();
		var mine = displayDeviceIsThisMachine(self, device);
		if (mine) { localStorage.setItem('background_images_opacity', value); }
		displaySave(self, device, { wallpaper_opacity: value }, function() {
			displayOpacityLabel(self);
		});
	});
	// How long one shuffled picture stays before it changes. It is a plain row, so
	// no repaint is needed; the next poll reads the same timeout and the stable
	// shuffle window moves to it.
	$(document).off('change.display_timeout').on('change.display_timeout', '#display_wallpaper_timeout', function() {
		var self = displayWind(this);
		var s = displayView(self);
		if (s) { displaySave(self, s.device, { wallpaper_timeout: $(this).val() }); }
	});
	// The open groups are this window's panels; remember them and put them back
	// after a server repaint resets the markup.
	w.find('details.display_wallpaper_group').off('toggle.display_groups').on('toggle.display_groups', function() {
		var s = displayView(w);
		if (!s) { return; }
		if (!s.openGroups) { s.openGroups = {}; }
		s.openGroups[$(this).attr('data-category') || ''] = this.open;
	});
	if (st && st.openGroups) {
		w.find('details.display_wallpaper_group').each(function() {
			var key = $(this).attr('data-category') || '';
			if (Object.prototype.hasOwnProperty.call(st.openGroups, key)) { this.open = st.openGroups[key]; }
		});
	}
	displayWallpaperOpenSelected(w);
}

function displayOpacityLabel(win) {
	var value = displaySelect(win, '#display_wallpaper_opacity').val();
	if (value === '' || value == null) { value = 1; }
	displaySelect(win, '#display_wallpaper_opacity_value').text(Math.round(Number(value) * 100) + '%');
}

function displayWallpaperSelect(win, value) {
	displaySelect(win, '.display_wallpaper_cell').each(function() {
		$(this).toggleClass('selected', ($(this).attr('data-value') || '') === value);
	});
	displayWallpaperOpenSelected(win);
}

// A group collapses by default so the card stays short, but the picture this
// device is wearing must never be hidden behind a closed heading: open the
// group that holds the selected tile.
function displayWallpaperOpenSelected(win) {
	displaySelect(win, '.display_wallpaper_cell.selected').each(function() {
		$(this).closest('details.display_wallpaper_group').prop('open', true);
	});
}

// One press on a tile. The pick and its opacity are written together, so the
// first apply from an older browser also migrates the localStorage opacity.
function displayWallpaperApply(win, device, value) {
	var w = displayWind(win);
	if (!w.length || !device) { return; }
	var opacity = displaySelect(w, '#display_wallpaper_opacity').val();
	var settings = { wallpaper: value };
	if (opacity !== '' && opacity != null) { settings.wallpaper_opacity = opacity; }
	displaySave(w, device, settings, function(response) {
		displayWallpaperSelect(w, value);
		if (!response || !response.this_machine) { return; }
		var pick = response.wallpaper || displayWallpaperPickFromCatalog(w, value);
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
function displayWallpaperPickFromCatalog(win, value) {
	if (!value) { return null; }
	var opacity = displaySelect(win, '#display_wallpaper_opacity').val();
	if (value === 'plain') { return { kind: 'plain', opacity: opacity }; }
	if (value.indexOf('landscape:') === 0) {
		var file = value.slice('landscape:'.length);
		var landscapes = displayCatalog.landscapes || [];
		for (var i = 0; i < landscapes.length; i++) {
			if (landscapes[i].file === file) {
				return { kind: 'landscape', file: file, url: landscapes[i].url, title: landscapes[i].title, tone: landscapes[i].tone, opacity: opacity };
			}
		}
		return null;
	}
	if (value.indexOf('house:') === 0) {
		var uuid = value.slice('house:'.length);
		var house = displayCatalog.house || [];
		for (var j = 0; j < house.length; j++) {
			if (house[j].uuid === uuid) {
				return { kind: 'house', house: house[j], tone: house[j].tone, opacity: opacity };
			}
		}
		return null;
	}
	if (value === 'shuffle') {
		// The server's pick already keeps to the theme's tone; this local
		// fallback does the same so a desk never flashes a daylight still under
		// dark chrome. An entry with no tone stays eligible: nothing measured it.
		var tone = $('body').hasClass('dark_theme') ? 'dark' : 'light';
		var all = (displayCatalog.house || []).concat(displayCatalog.landscapes || []);
		var pool = [];
		for (var k = 0; k < all.length; k++) {
			var entryTone = all[k].tone || '';
			if (!entryTone || entryTone === tone) { pool.push(all[k]); }
		}
		if (!pool.length) { return { kind: 'plain', opacity: opacity }; }
		var picked = pool[Math.floor(Math.random() * pool.length)];
		if (picked.uuid) { return { kind: 'house', house: picked, tone: picked.tone, opacity: opacity }; }
		return { kind: 'landscape', file: picked.file, url: picked.url, title: picked.title, tone: picked.tone, opacity: opacity };
	}
	return null;
}

// Unlist a house picture from the shared catalog. A device that still names it
// falls back to a random picture on the server, so nothing has to be rewritten
// on every other device's row.
function displayHouseRemove(win, uuid, cell) {
	var w = displayWind(win);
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
			displaySelect(w, '.display_wallpaper_cell').each(function() {
				if (($(this).attr('data-value') || '') === ('house:' + uuid)) {
					$(this).removeClass('selected');
				}
			});
		}
	});
}

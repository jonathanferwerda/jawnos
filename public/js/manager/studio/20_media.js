// The Media sheet: every take in the song in one list, with its track, kind and
// place on the timeline. It is a floating .studio_dialog card rather than a
// seventh interior panel, so it can sit over the desk while the take it names
// is located and the playhead moved to it.

var studioMediaThumbTimer = null;
var studioMediaThumbAttempts = 0;
var studioMediaThumbLimit = 6;

function studioMediaText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

// m:ss when the take sits on a whole second, m:ss.d when it does not; both the
// start and the end of a take are easier to compare when the seconds stay put.
function studioMediaTime(seconds) {
	var value = Number(seconds);
	if (!isFinite(value) || value < 0) { value = 0; }
	var minutes = Math.floor(value / 60);
	var rest = value - (minutes * 60);
	if (Math.abs(rest - Math.round(rest)) < 0.05) {
		rest = Math.round(rest);
		if (rest >= 60) { rest = 0; minutes += 1; }
		return minutes + ':' + (rest < 10 ? '0' : '') + rest;
	}
	if (rest >= 59.95) { rest = 0; minutes += 1; }
	var text = rest.toFixed(1);
	if (Number(text) < 10) { text = '0' + text; }
	return minutes + ':' + text;
}

// A video take reads as Video from its encoding, a render of the note editor
// reads as Notes, and everything else is Audio.
function studioMediaKind(take) {
	if (!take) { return 'Audio'; }
	if (String(take.encoding || '').toLowerCase().indexOf('video') !== -1) { return 'Video'; }
	if (take.note_clip) { return 'Notes'; }
	return 'Audio';
}

// A take's own name wins, then the imported File's name, then a basename from
// the take's URL (decoded, with the query read for the file it carries). A take
// with none of those still reads as its place in the song.
function studioMediaTakeName(ch, take, ir) {
	var fallback = 'Track ' + ch + ' take ' + ((Number(ir) || 0) + 1);
	if (!take) { return fallback; }
	if (take.name) { return String(take.name); }
	if (take.data && take.data.name) { return String(take.data.name); }
	var src = String(take.src || '');
	if (src) {
		var decoded = src;
		try { decoded = decodeURIComponent(src); } catch (e) {}
		var hashless = decoded.split('#')[0];
		var halves = hashless.split('?');
		var file = '';
		if (halves[1]) {
			var pair = /(?:^|&)(?:file|path|src)=([^&]+)/.exec(halves[1]);
			if (pair && pair[1]) { file = pair[1]; }
		}
		var parts = (file || halves[0]).split(/[\\/]/);
		var name = parts[parts.length - 1] || '';
		if (name) { return name; }
	}
	return fallback;
}

// Every take that carries media, in track order and then in timeline order.
// The track's own name is read from the row the person renamed.
function studioMediaCollect() {
	var rows = [];
	var channels = [];
	$.each(mixer, function(ch) {
		if (/^[0-9]+$/.test(ch)) { channels.push(ch); }
	});
	channels.sort(function(a, b) { return Number(a) - Number(b); });
	$.each(channels, function(_, ch) {
		var m = mixer[ch];
		if (!m || !m.media || !m.media.out) { return; }
		var track = 'Track ' + ch;
		var input = $('.studio_track_name[channel="' + ch + '"]');
		if (input.length) {
			var named = $.trim(String(input.val() || ''));
			if (named) { track = named; }
		}
		$.each(m.media.out, function(ir, take) {
			if (!take) { return; }
			if (!(take.src || take.data || take.buffer || take.note_clip)) { return; }
			rows.push({
				ch: Number(ch), take: take, index: Number(ir),
				name: studioMediaTakeName(ch, take, ir),
				kind: studioMediaKind(take),
				track: track,
				start: Number(take.startTime) || 0,
				duration: Number(take.duration) || 0
			});
		});
	});
	rows.sort(function(a, b) {
		return (a.ch - b.ch) || (a.start - b.start) || (a.index - b.index);
	});
	return rows;
}

// A video preview can be a ready URL, a canvas already drawn, or a helper that
// makes one on demand. The video task owns studioVideoThumb; a missing one just
// leaves the slot empty.
function studioMediaThumbSource(take, ch) {
	if (!take) { return ''; }
	if (take.videoThumbUrl) { return String(take.videoThumbUrl); }
	if (take.videoThumb && typeof take.videoThumb.toDataURL === 'function') {
		try { return take.videoThumb.toDataURL('image/jpeg', 0.72); } catch (e) {}
	}
	if (typeof studioVideoThumb === 'function') {
		var made = null;
		try { made = studioVideoThumb(take, ch); } catch (e) { made = null; }
		if (typeof made === 'string' && made) { return made; }
		if (made && typeof made.toDataURL === 'function') {
			try { return made.toDataURL('image/jpeg', 0.72); } catch (e) {}
		}
		if (take.videoThumbUrl) { return String(take.videoThumbUrl); }
		if (take.videoThumb && typeof take.videoThumb.toDataURL === 'function') {
			try { return take.videoThumb.toDataURL('image/jpeg', 0.72); } catch (e) {}
		}
	}
	return '';
}

function studioMediaThumbClear() {
	if (studioMediaThumbTimer) {
		clearTimeout(studioMediaThumbTimer);
		studioMediaThumbTimer = null;
	}
}

function studioMediaRows() {
	var list = $('#studio_media_list');
	if (!list.length) { return 0; }
	studioMediaThumbClear();
	list.empty();
	var rows = studioMediaCollect();
	if (!rows.length) {
		$('<p></p>').addClass('studio_dialog_empty')
			.text(studioMediaText('There is no media in this song yet.')).appendTo(list);
		return 0;
	}
	var pending = 0;
	$.each(rows, function(_, entry) {
		var row = $('<button type="button"></button>')
			.addClass('studio_media_row hover')
			.attr('data-channel', entry.ch)
			.attr('data-index', entry.index)
			.attr('hint', studioMediaText('Select this take and move the playhead to it'));
		if (entry.kind === 'Video') {
			var source = studioMediaThumbSource(entry.take, entry.ch);
			if (source) {
				$('<img alt="">').addClass('studio_media_thumb')
					.attr('loading', 'lazy').attr('src', source).appendTo(row);
			}
			else {
				$('<span aria-hidden="true"></span>')
					.addClass('studio_media_thumb studio_media_thumb_empty').appendTo(row);
				// A video decodes after it is loaded; a thumbnail can appear later.
				// Ask again on a bounded timer instead of rebuilding forever.
				if (typeof studioVideoThumb === 'function') { pending++; }
			}
		}
		var meta = $('<span></span>').addClass('studio_media_meta').appendTo(row);
		$('<span></span>').addClass('studio_media_name').text(entry.name).appendTo(meta);
		$('<span></span>').addClass('studio_media_track').text(entry.track).appendTo(row);
		$('<span></span>').addClass('studio_media_kind').text(studioMediaText(entry.kind)).appendTo(row);
		var end = entry.start + (entry.duration || 0);
		$('<span></span>').addClass('studio_media_time')
			.text(studioMediaTime(entry.start) + ' \u2013 ' + studioMediaTime(end)).appendTo(row);
		$('<span></span>').addClass('studio_media_time studio_media_duration')
			.text(studioMediaTime(entry.duration)).appendTo(row);
		row.appendTo(list);
	});
	if (pending && $('#studio_media_panel').is(':visible') && studioMediaThumbAttempts < studioMediaThumbLimit) {
		studioMediaThumbAttempts += 1;
		studioMediaThumbTimer = setTimeout(function() {
			studioMediaThumbTimer = null;
			studioMediaRows();
		}, 500);
	}
	return rows.length;
}

function studioMediaShow() {
	var panel = $('#studio_media_panel');
	if (!panel.length) { return; }
	studioMediaThumbAttempts = 0;
	panel.show();
	$('#studio_media').attr('aria-expanded', 'true');
	studioMediaRows();
	var first = panel.find('.studio_media_row').first();
	if (first.length) { first.focus(); }
	else { $('#studio_media_close').focus(); }
}

function studioMediaHide() {
	var panel = $('#studio_media_panel');
	if (!panel.length || !panel.is(':visible')) { return; }
	studioMediaThumbClear();
	panel.hide();
	$('#studio_media').attr('aria-expanded', 'false');
}

$(document).on('click', '#studio_media', function(e) {
	e.preventDefault();
	var panel = $('#studio_media_panel');
	if (panel.length && panel.is(':visible')) { studioMediaHide(); }
	else { studioMediaShow(); }
});

$(document).on('click', '#studio_media_close', function() {
	studioMediaHide();
});

$(document).on('click', '#studio_media_refresh', function() {
	studioMediaThumbAttempts = 0;
	studioMediaRows();
});

$(document).on('keydown', function(e) {
	if (e.key == 'Escape' || e.keyCode == 27) { studioMediaHide(); }
});

// A press anywhere but the sheet itself (or the Media button that opened it)
// dismisses it; pointerdown fires before the row's own click can arrive.
$(document).on('pointerdown', function(e) {
	var panel = $('#studio_media_panel');
	if (!panel.length || !panel.is(':visible')) { return; }
	if ($(e.target).closest('#studio_media_panel, #studio_media').length) { return; }
	studioMediaHide();
});

// A row selects its take and moves the playhead to the take's start. The tracks
// panel comes forward so the selection is visible; the Media sheet stays open
// so the next take is still one press away.
$(document).on('click', '#studio_media_list .studio_media_row', function() {
	var ch = Number($(this).attr('data-channel'));
	var index = Number($(this).attr('data-index'));
	var take = (mixer[ch] && mixer[ch].media && mixer[ch].media.out)
		? mixer[ch].media.out[index] : null;
	if (!take) { return; }
	if (typeof studioSelectedChannel !== 'undefined') { studioSelectedChannel = ch; }
	if (typeof studioSelectedTake !== 'undefined') { studioSelectedTake = { ch: ch, take: take }; }
	if (typeof studioCanSeek === 'function' && studioCanSeek()) {
		var start = Number(take.startTime) || 0;
		if (typeof studioSeek === 'function') { studioSeek(start); }
		else if (mixer['time']) {
			mixer['time'].position = start;
			if (typeof studioTimeDisplay === 'function') { studioTimeDisplay(); }
			if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
		}
	}
	if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
	if (typeof studioPanelSetMinimized === 'function') { studioPanelSetMinimized('tracks', false, true); }
	if (typeof studioPanelRaise === 'function') { studioPanelRaise('tracks'); }
	if (typeof studioPanelTaskbarRefresh === 'function') { studioPanelTaskbarRefresh(); }
});

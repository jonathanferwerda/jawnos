// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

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
		var input = studioDom('.studio_track_name[channel="' + ch + '"]');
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

function studioMediaRows(win) {
	var w = studioWindowBind(win);
	var list = studioPick(w, '#studio_media_list');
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
	if (pending && studioPick(w, '#studio_media_panel').is(':visible') && studioMediaThumbAttempts < studioMediaThumbLimit) {
		studioMediaThumbAttempts += 1;
		studioMediaThumbTimer = setTimeout(function() {
			studioMediaThumbTimer = null;
			studioMediaRows(w);
		}, 500);
	}
	return rows.length;
}

function studioMediaShow(win) {
	var w = studioWindowBind(win);
	var panel = studioPick(w, '#studio_media_panel');
	if (!panel.length) { return; }
	studioMediaThumbAttempts = 0;
	panel.show();
	studioPick(w, '#studio_media').attr('aria-expanded', 'true');
	var view = studioView(w);
	view.mediaOpen = true;
	studioMediaRows(w);
	var first = panel.find('.studio_media_row').first();
	if (first.length) { first.focus(); }
	else { studioPick(w, '#studio_media_close').focus(); }
}

function studioMediaHide(win) {
	var w = studioWindowBind(win);
	var panel = studioPick(w, '#studio_media_panel');
	if (!panel.length || !panel.is(':visible')) { return; }
	studioMediaPickDisarm(w);
	studioMediaPickStatus('', '', w);
	studioMediaThumbClear();
	panel.hide();
	studioPick(w, '#studio_media').attr('aria-expanded', 'false');
	var view = studioView(w);
	view.mediaOpen = false;
}

// --- importing media from another window -----------------------------------
// The Media sheet can take an audio or video file that already lives in a
// Music row, an appointment's details or Folders. Import arms the sheet, and
// the next such file clicked anywhere on the desk is copied into the selected
// track; the source itself never becomes a channel input.

var studioMediaPick = { armed: false, channel: 1, win: '' };

function studioMediaPickStatus(text, kind, win) {
	var w = studioWindowBind(win);
	var line = studioPick(w, '#studio_media_pick_status');
	if (!line.length) { return; }
	if (!text) { line.text('').hide().removeAttr('data-kind'); return; }
	line.text(studioMediaText(text)).attr('data-kind', kind || '').show();
}

function studioMediaPickArm(win) {
	var w = studioWindowBind(win);
	var panel = studioPick(w, '#studio_media_panel');
	if (!panel.length) { return; }
	studioMediaPick.armed = true;
	studioMediaPick.win = String(w.attr('id') || '');
	studioMediaPick.channel = 1;
	var view = studioView(w);
	if (/^[0-9]+$/.test(String(view.selectedChannel))) {
		studioMediaPick.channel = Number(view.selectedChannel) || 1;
	}
	studioPick(w, '#studio_media_import').attr('aria-pressed', 'true');
	panel.addClass('studio_media_picking');
	$('body').addClass('studio_media_picking');
	studioMediaPickStatus('Click an audio or video file to import it into Studio', 'pick', w);
	studioMediaShow(w);
}

function studioMediaPickDisarm(win) {
	if (!studioMediaPick.armed) { return; }
	var w = studioWindowBind(win || studioMediaPick.win);
	studioMediaPick.armed = false;
	studioMediaPick.win = '';
	studioPick(w, '#studio_media_import').attr('aria-pressed', 'false');
	studioPick(w, '#studio_media_panel').removeClass('studio_media_picking');
	$('body').removeClass('studio_media_picking');
}

function studioMediaPickExt(path) {
	var name = String(path || '').split(/[?#]/)[0].replace(/\.enc$/i, '');
	var match = /\.([A-Za-z0-9]+)$/.exec(name);
	return match ? match[1].toLowerCase() : '';
}

function studioMediaPickType(type, path) {
	var said = String(type || '').toLowerCase();
	if (said === 'audio' || said === 'video') { return said; }
	var ext = studioMediaPickExt(path);
	if (/^(mp3|m4a|aac|wav|flac|oga|ogg|opus)$/.test(ext)) { return 'audio'; }
	if (/^(mp4|m4v|mkv|webm|mov|wmv|avi|mpg|mpeg)$/.test(ext)) { return 'video'; }
	return '';
}

function studioMediaPickBasename(path) {
	return String(path || '').replace(/[?#].*$/, '').replace(/^.*[\\/]/, '');
}

// The nearest of the three cards that can carry media, read in the words it
// already publishes: a Folders row names its path, a Music row its file and
// hidden .file, and an appointment's details card its file, app and uuids.
function studioMediaPickSource(target) {
	var node = $(target).closest('.folders_file, .track_item, .file_information');
	if (!node.length) { return null; }
	if (node.hasClass('folders_file')) {
		var folderPath = node.attr('path') || '';
		return {
			path: folderPath,
			name: node.attr('data-name') || studioMediaPickBasename(folderPath),
			type: studioMediaPickType(node.attr('type'), folderPath)
		};
	}
	if (node.hasClass('track_item')) {
		var hidden = node.find('.file').first();
		var trackFile = node.attr('file') || (hidden.length ? $.trim(hidden.text()) : '');
		var trackUuid = node.attr('file_uuid') || (hidden.length ? hidden.attr('file_uuid') : '');
		var trackType = hidden.length ? hidden.attr('type') : '';
		var trackName = hidden.length ? $.trim(hidden.text()) : '';
		if (!trackName) { trackName = $.trim(node.find('.full_title').first().text()); }
		if (!trackName) { trackName = studioMediaPickBasename(trackFile); }
		return {
			file_uuid: trackUuid,
			path: trackFile,
			app: hidden.length ? hidden.attr('app') : '',
			app_uuid: hidden.length ? hidden.attr('app_uuid') : '',
			name: trackName,
			type: studioMediaPickType(trackType, trackFile)
		};
	}
	var filePath = node.attr('file') || '';
	return {
		file_uuid: node.attr('file_uuid') || '',
		app: node.attr('app') || '',
		app_uuid: node.attr('app_uuid') || '',
		name: studioMediaPickBasename(filePath),
		type: studioMediaPickType('', filePath)
	};
}

// Add an imported file as a take on `ch`. The server has already copied it
// into the recording folder; the take carries `import` until the next Save
// records its file, and then a portable /file_open URL replaces it.
function studioMediaAddTake(res, ch, win) {
	if (!res || !res.uuid) { return null; }
	var w = studioWindowBind(win);
	ch = Number(ch) || 1;
	if (!mixer[ch]) { mixer[ch] = {}; }
	if (!mixer[ch].media) { mixer[ch].media = {}; }
	if (!mixer[ch].media.out) { mixer[ch].media.out = []; }
	var ir = mixer[ch].media.out.length;
	var id = 'studio_channel_' + ch + '_' + ir;
	studioPick(w, '#' + id).remove();
	var el = document.createElement('video');
	el.id = id;
	el.className = 'studio_video';
	el.style.display = 'none';
	el.preload = 'auto';
	if (res.src) { el.src = res.src; }
	studioPick(w, '#studio_track_container').append(el);
	var take = {
		uuid: res.uuid,
		startTime: (mixer['time'] && mixer['time'].position) || 0,
		offset: 0,
		duration: Number(res.duration) || 0,
		status: 'stop',
		track: el,
		encoding: res.encoding,
		name: res.name,
		import: { f: res.f, type: res.type }
	};
	el.addEventListener('loadedmetadata', function() {
		take.duration = el.duration || 0;
		if (mixer['time']) {
			mixer['time'].duration = Math.max(mixer['time'].duration || 0, take.startTime + take.duration);
		}
		if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
		studioMediaRows(w);
	});
	mixer[ch].media.out[ir] = take;
	if (typeof studioTakeRequestBuffer === 'function') { studioTakeRequestBuffer(take); }
	if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
	if (typeof studioTakesChanged === 'function') { studioTakesChanged(); }
	studioMediaRows(w);
	return take;
}

function studioMediaPickImport(source) {
	var w = studioWindowBind(studioMediaPick.win);
	var payload = {};
	if (source.file_uuid) { payload.file_uuid = source.file_uuid; }
	if (source.path) { payload.path = source.path; }
	if (source.app) { payload.app = source.app; }
	if (source.app_uuid) { payload.app_uuid = source.app_uuid; }
	studioMediaPickStatus('Importing ' + (source.name || 'the file') + '\u2026', 'pick', w);
	$.ajax({
		url: '/manager/studio/import',
		type: 'POST',
		data: payload,
		dataType: 'json',
		success: function(response) {
			studioWindowBind(w);
			if (!response || !response.ok || !response.uuid) {
				studioMediaPickStatus((response && response.error) || 'That file could not be imported', 'error', w);
				studioMediaPickDisarm(w);
				return;
			}
			var ch = studioMediaPick.channel || 1;
			var take = studioMediaAddTake(response, ch, w);
			var view = studioView(w);
			view.selectedChannel = ch;
			if (typeof studioSelectedChannel !== 'undefined') { studioSelectedChannel = ch; }
			if (take) {
				view.selectedTake = { ch: ch, take: take };
				if (typeof studioSelectedTake !== 'undefined') { studioSelectedTake = view.selectedTake; }
			}
			studioMediaRows(w);
			studioMediaPickStatus('Imported ' + (response.name || 'the file') + ' into Track ' + ch, 'ok', w);
			// A pick is one file: the Imported line stays, but the armed outline and
			// button release so the next click on Music, an appointment or Folders
			// is their own again. Import re-arms, and Escape still cancels first.
			studioMediaPickDisarm(w);
		},
		error: function(xhr) {
			studioWindowBind(w);
			var message = 'That file could not be imported';
			var body = null;
			try { body = JSON.parse(xhr.responseText); } catch (e) { body = null; }
			if (body && body.error) { message = body.error; }
			studioMediaPickStatus(message, 'error', w);
			studioMediaPickDisarm(w);
		}
	});
}

// Capture phase, so the source's own click never arrives: a Music row does not
// start playing, a Folders row does not select, and an appointment card does
// not open. A click inside the sheet (Import, Refresh, Close, a take row) is
// left alone.
document.addEventListener('click', function(e) {
	if (!studioMediaPick.armed) { return; }
	var target = e.target;
	if (!target || !target.closest) { return; }
	if (target.closest('#studio_media_panel')) { return; }
	var source = studioMediaPickSource(target);
	if (!source) { return; }
	if (source.type !== 'audio' && source.type !== 'video') { return; }
	e.preventDefault();
	e.stopPropagation();
	if (e.stopImmediatePropagation) { e.stopImmediatePropagation(); }
	studioMediaPickImport(source);
}, true);

$(document).on('click', '#studio_media', function(e) {
	e.preventDefault();
	studioWindowActivate(this);
	var panel = studioPick(this, '#studio_media_panel');
	if (panel.length && panel.is(':visible')) { studioMediaHide(this); }
	else { studioMediaShow(this); }
});

$(document).on('click', '#studio_media_close', function() {
	studioWindowActivate(this);
	studioMediaHide(this);
});

$(document).on('click', '#studio_media_refresh', function() {
	studioWindowActivate(this);
	studioMediaThumbAttempts = 0;
	studioMediaRows(this);
});

$(document).on('click', '#studio_media_import', function(e) {
	e.preventDefault();
	studioWindowActivate(this);
	if (studioMediaPick.armed) {
		studioMediaPickDisarm(this);
		studioMediaPickStatus('', '', this);
	}
	else { studioMediaPickArm(this); }
});

$(document).on('keydown', function(e) {
	if (e.key == 'Escape' || e.keyCode == 27) {
		if (studioMediaPick.armed) {
			studioMediaPickDisarm(studioMediaPick.win);
			studioMediaPickStatus('', '', studioMediaPick.win);
			return;
		}
		studioMediaHide();
	}
});

// A press anywhere but the sheet itself (or the Media button that opened it)
// dismisses it; pointerdown fires before the row's own click can arrive. An
// armed import keeps the sheet open, because the very next press is the file
// being chosen.
$(document).on('pointerdown', function(e) {
	if (studioMediaPick.armed) { return; }
	var w = studioWindowBind(e.target);
	if (!w.length) { return; }
	var panel = studioPick(w, '#studio_media_panel');
	if (!panel.length || !panel.is(':visible')) { return; }
	if ($(e.target).closest('#studio_media_panel, #studio_media').length) { return; }
	studioMediaHide(w);
});

// A row selects its take and moves the playhead to the take's start. The tracks
// panel comes forward so the selection is visible; the Media sheet stays open
// so the next take is still one press away.
$(document).on('click', '#studio_media_list .studio_media_row', function() {
	var w = studioWindowActivate(this);
	var ch = Number($(this).attr('data-channel'));
	var index = Number($(this).attr('data-index'));
	var take = (mixer[ch] && mixer[ch].media && mixer[ch].media.out)
		? mixer[ch].media.out[index] : null;
	if (!take) { return; }
	var view = studioView(w);
	view.selectedChannel = ch;
	view.selectedTake = { ch: ch, take: take };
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

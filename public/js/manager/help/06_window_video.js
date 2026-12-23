// ---- the video full screen, a class like Gallery's own ----------------------
// The desktop app and the Android WebView do not give an element the screen
// from an agent turn (no press), so a fixed video over the desk does the same
// job everywhere. Gallery uses its own fullscreen class, Music its player
// fullscreen, and any other window (an appointment's details) gets this one.
var jawnos_video_full_el = null;

function jawnosVideoFullscreenSync() {
	var any = $('video.jawnos_video_fullscreen').length > 0;
	var browser = $('#browser');
	if (browser && browser.toggleClass) { browser.toggleClass('jawnos_video_fullscreen_host', any); }
}

function jawnosVideoFullscreenClear() {
	var el = jawnos_video_full_el;
	jawnos_video_full_el = null;
	if (el) {
		$(el).removeClass('jawnos_video_fullscreen');
		$(el).closest('.wind').removeClass('window_video_full');
	}
	$('video.jawnos_video_fullscreen').removeClass('jawnos_video_fullscreen');
	$('.wind.window_video_full').removeClass('window_video_full');
	jawnosVideoFullscreenSync();
}

function jawnosVideoFullscreenLeave() {
	var had = !!(jawnos_video_full_el || $('video.jawnos_video_fullscreen').length);
	jawnosVideoFullscreenClear();
	return had;
}

function jawnosVideoFullscreenEnter(video) {
	jawnosVideoFullscreenClear();
	var el = (video && video.jquery) ? video[0] : video;
	if (!el) { return false; }
	$(el).addClass('jawnos_video_fullscreen');
	jawnos_video_full_el = el;
	var win = $(el).closest('.wind');
	if (win.length) {
		win.addClass('window_video_full');
		if (typeof topLevelNow === 'function') { topLevelNow(win); }
	}
	jawnosVideoFullscreenSync();
	return true;
}

function jawnosGuideGazePoint() {
	var g = (typeof window !== 'undefined' && window.jawnosGaze) ? window.jawnosGaze : null;
	var last = g && g.last;
	if (last && typeof last.x === 'number' && typeof last.y === 'number'
		&& (!last.t || (Date.now() - last.t) < 4000)) {
		return { x: last.x, y: last.y };
	}
	if (typeof mouse_position === 'function') {
		var m = mouse_position();
		if (m && typeof m.x === 'number' && typeof m.y === 'number') { return { x: m.x, y: m.y }; }
	}
	return null;
}

function jawnosGuideVideoPick(vids) {
	var best = null, bestScore = -Infinity;
	var vw = window.innerWidth || 0, vh = window.innerHeight || 0;
	var cx = vw / 2, cy = vh / 2;
	$(vids).each(function () {
		var el = this;
		if (!el || !(el.offsetWidth || el.offsetHeight || (el.getClientRects && el.getClientRects().length))) { return; }
		var r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
		if (!r || r.width <= 0 || r.height <= 0) { return; }
		if (r.bottom <= 0 || r.right <= 0 || r.top >= vh || r.left >= vw) { return; }
		var visW = Math.max(0, Math.min(r.right, vw) - Math.max(r.left, 0));
		var visH = Math.max(0, Math.min(r.bottom, vh) - Math.max(r.top, 0));
		var area = visW * visH;
		if (!(area > 0)) { return; }
		var mx = (r.left + r.right) / 2, my = (r.top + r.bottom) / 2;
		var dist = Math.abs(mx - cx) + Math.abs(my - cy);
		var score = area - dist * 2;
		if (!el.paused && !el.ended) { score += 5000; }
		if (score > bestScore) { bestScore = score; best = el; }
	});
	return best ? $(best) : $();
}

function jawnosGuideVideoGallery() {
	var found = null;
	$('.wind[app="gallery"]').each(function () {
		var win = $(this);
		if (!win.is(':visible')) { return; }
		var root = win.find('#gallery');
		var viewer = win.find('#gallery_viewer');
		if (!root.length || !viewer.length || !viewer.is(':visible')) { return; }
		var v = win.find('#gallery_viewer_stage video').first();
		if (v.length) { found = { kind: 'gallery', win: win, video: v[0], app: 'gallery' }; return false; }
	});
	return found;
}

function jawnosGuideVideoKind(video) {
	var el = (video && video.jquery) ? video[0] : video;
	if (!el) { return null; }
	var win = $(el).closest('.wind');
	var app = win.length ? String(win.attr('app') || '') : '';
	if (app === 'gallery') {
		var viewer = win.find('#gallery_viewer');
		if (viewer.length && viewer.is(':visible')) {
			return { kind: 'gallery', win: win, video: el, app: app };
		}
	}
	if (app === 'music') { return { kind: 'music', win: win, app: app }; }
	return { kind: 'video', win: win, video: el, app: app };
}

function jawnosGuideVideoTarget() {
	// 1. the video under the pointer or the tracked gaze
	var pt = jawnosGuideGazePoint();
	if (pt && document.elementFromPoint) {
		var hit = document.elementFromPoint(pt.x, pt.y);
		var hv = $(hit).closest('video');
		if (!hv.length && hit && hit.querySelector) { hv = $(hit).find('video').first(); }
		if (hv.length && hv.is(':visible')) {
			var hk = jawnosGuideVideoKind(hv);
			if (hk) { return hk; }
		}
	}
	// 2. the Gallery viewer's own video, when it is open
	var gallery = jawnosGuideVideoGallery();
	if (gallery) { return gallery; }
	// 3. the window in front: its visible video, or Music's player picture
	var top = (typeof topWindow === 'function') ? topWindow() : '';
	if (top === 'music') { return { kind: 'music', app: 'music' }; }
	var front = (typeof topWindow === 'function') ? jawnosGuideWindowFind(top) : $();
	if (front.length) {
		var fv = jawnosGuideVideoPick(front.find('video'));
		if (fv.length) {
			var fk = jawnosGuideVideoKind(fv);
			if (fk) { return fk; }
		}
	}
	// 4. any visible video in a visible window
	var all = $('video').filter(function () {
		var w = $(this).closest('.wind');
		return !w.length || w.is(':visible');
	});
	var pick = jawnosGuideVideoPick(all);
	if (pick.length) {
		var pk = jawnosGuideVideoKind(pick);
		if (pk) { return pk; }
	}
	// 5. Music's player, when its window is on screen
	var music = jawnosGuideWindowFind('music');
	if (music.length && music.is(':visible')) { return { kind: 'music', win: music, app: 'music' }; }
	return null;
}

function jawnosGuideFullscreenExit() {
	var left = '';
	if (jawnosVideoFullscreenLeave()) { left = 'video'; }
	$('.wind[app="gallery"]').each(function () {
		if (typeof galleryIsFullscreen === 'function' && galleryIsFullscreen(this)
			&& typeof galleryFullscreenToggle === 'function') {
			galleryFullscreenToggle(this);
			left = left || 'gallery';
		}
	});
	if (typeof musicPseudoFullscreen === 'function' && musicPseudoFullscreen()) {
		if (typeof musicFullscreenSet === 'function') { musicFullscreenSet(0); }
		else if (typeof musicFullscreenLeave === 'function') { musicFullscreenLeave(); }
		left = left || 'music';
	}
	$('.wind.window_full_viewport').each(function () {
		if (typeof windowFullViewportLeave === 'function') {
			windowFullViewportLeave($(this));
			left = left || 'window';
		}
	});
	var fs = document.fullscreenElement || document.webkitFullscreenElement;
	if (fs && (document.exitFullscreen || document.webkitExitFullscreen)) {
		try {
			var out = document.exitFullscreen ? document.exitFullscreen()
				: document.webkitExitFullscreen();
			if (out && out.catch) { out.catch(function () {}); }
		} catch (e) {}
		left = left || 'fullscreen';
	}
	if (!left) { return { ok: false, error: 'Nothing is full screen.' }; }
	return { ok: true, do: 'exit_fullscreen' };
}

function jawnosGuideVideoFullscreen(on) {
	on = (on === true || on == 1 || on === '1' || on === 'on' || on === 'true');
	if (!on) { return jawnosGuideFullscreenExit(); }
	var target = jawnosGuideVideoTarget();
	if (!target) {
		var fs_now = document.fullscreenElement || document.webkitFullscreenElement;
		if (fs_now) { return { ok: true, do: 'fullscreen', already: 1 }; }
		return { ok: false, error: 'I do not see a video to make full screen.' };
	}
	if (target.kind === 'music') {
		if (typeof musicFullscreenSet === 'function') { musicFullscreenSet(1); }
		else {
			if (typeof musicFullscreenOn === 'function') { musicFullscreenOn(1); }
			if (typeof musicPlayerFullscreen === 'function') { musicPlayerFullscreen(1); }
		}
		return { ok: true, app: 'music', do: 'fullscreen' };
	}
	if (target.kind === 'gallery') {
		if (typeof galleryIsFullscreen === 'function' && typeof galleryFullscreenToggle === 'function'
			&& target.win && target.win.length && !galleryIsFullscreen(target.win)) {
			galleryFullscreenToggle(target.win);
		}
		return { ok: true, app: 'gallery', do: 'fullscreen' };
	}
	var v = (target.video && target.video.jquery) ? target.video[0] : target.video;
	if (!v) { return { ok: false, error: 'I do not see a video to make full screen.' }; }
	jawnosVideoFullscreenEnter(v);
	return { ok: true, app: target.app || '', do: 'fullscreen' };
}


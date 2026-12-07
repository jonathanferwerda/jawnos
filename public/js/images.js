// The Gallery: an albums grid, a lazy photo grid, and a full-screen viewer.
//
// Tiles come in pages from /manager/gallery/data; the window itself is a thin
// shell. Nothing here asks the server to build a thumbnail inside the request:
// a stored thumb is served directly, and a missing one answers with a
// placeholder while one generation runs in the background.
var images = [];
var image_number = 0;
var galleryTargetUuid = '';
// The file the window was opened for (Folders hands one over): the first fetch
// opens its viewer, and closing it leaves the folder's own photos behind.
var galleryTargetFile = '';
var galleryPlaceholder = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';

function galleryEl(id) { return document.getElementById(id); }

var gallery = {
	view: 'albums',
	app: '',
	search: '',
	sort: 'desc',
	unlock: '',
	files: null,
	near: null,
	items: [],
	albums: [],
	total: 0,
	offset: 0,
	loading: false,
	locked: 0,
	padlock: 0,
	hidden: 0,
	archive: 'on',
	viewerIndex: -1
};

var gallerySearchTimer = null;
var galleryUnlockKey = 'jawnos_gallery_unlock';

// The token the padlock mints for this window. It is cleared on Lock, on the
// app window closing and on the screen going away; it is deliberately not
// recalled by a later window, so a reopened gallery asks again.
function galleryUnlockRemember(token) {
	try {
		if (token) { sessionStorage.setItem(galleryUnlockKey, token); }
		else { sessionStorage.removeItem(galleryUnlockKey); }
	} catch (e) {}
}

function galleryEscape(value) {
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function galleryDay(ms) {
	var date = new Date(Number(ms) || Date.now());
	try {
		return date.toLocaleDateString(undefined, { weekday: 'long', month: 'short', day: 'numeric', year: 'numeric' });
	} catch (e) {
		return date.toDateString();
	}
}

// ---- lazy tiles -------------------------------------------------------------
// loading="lazy" still fetched a whole gallery when the grid lived inside a
// scroll box; observe the real viewport so only what is close to the screen
// asks /file_open for its thumbnail.
var galleryLazyObserver = null;
var galleryLazyPending = false;

function galleryLazyLoad(image) {
	if (!image || !image.getAttribute) { return; }
	var src = image.getAttribute('data-src');
	if (!src) { return; }
	image.removeAttribute('data-src');
	// The manager's artwork scheduler gathers a screenful of these into one
	// /manager/thumbs request rather than one /file_open per tile. The store
	// layout loads this file without that bundle, so it keeps the direct path.
	if (window.jawnosArtwork && jawnosArtwork.load) {
		jawnosArtwork.load(image, src);
		return;
	}
	image.setAttribute('src', src);
	// A thumb that is still being generated answers with a 1x1 placeholder. Ask
	// again in a moment: the generation slot fills one per pass, so without this
	// a cover stayed blank until the gallery was reopened.
	var tries = 0;
	image.onload = function() {
		if (this.naturalWidth > 1 || tries >= 4) { return; }
		var self = this;
		tries++;
		setTimeout(function() { self.src = src + '&retry=' + tries; }, 2500);
	};
}

function galleryLazyStart() {
	var held = document.querySelectorAll('img.gallery_lazy[data-src]');
	if (!held.length) { return; }
	if (!('IntersectionObserver' in window)) {
		Array.prototype.forEach.call(held, galleryLazyLoad);
		return;
	}
	if (!galleryLazyObserver) {
		galleryLazyObserver = new IntersectionObserver(function(entries) {
			entries.forEach(function(entry) {
				if (!entry.isIntersecting) { return; }
				galleryLazyLoad(entry.target);
				galleryLazyObserver.unobserve(entry.target);
			});
		}, { root: null, rootMargin: '300px' });
	}
	Array.prototype.forEach.call(held, function(image) { galleryLazyObserver.observe(image); });
}

function galleryLazyQueue() {
	if (galleryLazyPending) { return; }
	galleryLazyPending = true;
	setTimeout(function() { galleryLazyPending = false; galleryLazyStart(); }, 120);
}

$(document).ready(function() {
	galleryLazyStart();
	if (window.MutationObserver) {
		new MutationObserver(galleryLazyQueue).observe(document.body, { childList: true, subtree: true });
	}
});

// ---- a video card's clip preview -------------------------------------------
// A video card is a poster <img> and a hidden <video> that share a `brother`
// token: the poster is what the grid lays out, and the video's `potential_src`
// is the whole file. Hovering the poster swaps the video in and plays a tour of
// the card: up to ten two-second clips spread evenly across the card's span,
// so a long chapter or film shows its shape instead of one opening slice. A
// span shorter than ten seconds has no room to tour, so it loops whole. The
// video's own `loop` attribute is switched off: the tour is looped by seeking
// from one clip to the next, so a preview never runs on into the next chapter.

// a tour's clip length, how many clips it samples, and the span below which a
// card is simply looped whole instead
var galleryPreviewClipSeconds = 2;
var galleryPreviewTourLength = 10;
var galleryPreviewTourFloor = 10;

function galleryPreviewPartner(node, kind, brother) {
	if (!brother) { return $(); }
	var found = node.siblings(kind).filter('[brother="' + brother + '"]');
	if (!found.length) { found = node.parent().find(kind + '[brother="' + brother + '"]'); }
	return found.first();
}

// The tour a card is about. A chapter spans its own start_time..end_time and a
// whole film spans the file, sampled at ten points; either one shorter than ten
// seconds loops whole. A chapter with no end_time keeps its short slice, and a
// card with no known length gets a short opening instead.
function galleryPreviewClips(img, vid) {
	var start = parseFloat(img.attr('start_time'));
	var end = parseFloat(img.attr('end_time'));
	var duration = parseFloat(vid.attr('duration'));
	if (!isFinite(start) || start < 0) { start = 0; }
	if (!isFinite(end) || end <= start) {
		// a chapter names its own start; without an end it keeps the short
		// slice it had before, while a whole film tours to the end of the file
		if (img.is('[start_time]')) { end = start + 5; }
		else if (isFinite(duration) && duration > start) { end = duration; }
		else { end = start + 8; }
	}
	if (isFinite(duration) && duration > start && end > duration) { end = duration; }
	if (end - start < galleryPreviewTourFloor) { return [{ start: start, end: end }]; }
	var clips = [];
	for (var i = 0; i < galleryPreviewTourLength; i++) {
		var at = start + (end - start) * (i / galleryPreviewTourLength);
		clips.push({ start: at, end: Math.min(at + galleryPreviewClipSeconds, end) });
	}
	return clips;
}

function galleryPreviewSeek(v) {
	var clips = v._jawnosClips;
	if (!clips || !clips.length) { return; }
	var at = v._jawnosClipAt || 0;
	if (at >= clips.length) { at = 0; }
	var clip = clips[at];
	// the end is compared a hair early so the jump happens before `ended`; a
	// time beyond the clip's own end is a seek still in flight, not playback
	if (v.currentTime > clip.end + 0.5) {
		try { v.currentTime = clip.start; } catch (e) {}
	}
	else if (v.currentTime >= clip.end - 0.05) {
		v._jawnosClipAt = (at + 1) % clips.length;
		try { v.currentTime = clips[v._jawnosClipAt].start; } catch (e) {}
	}
	else if (v.currentTime < clip.start - 0.4) {
		try { v.currentTime = clip.start; } catch (e) {}
	}
}

function galleryPreviewShow(v) {
	var vid = $(v);
	galleryPreviewPartner(vid, 'img.video_preview_thumb', vid.attr('brother')).hide();
	vid.css('display', 'block');
}

function galleryPreviewHide(v) {
	var vid = $(v);
	var clips = v._jawnosClips;
	v._jawnosPreviewHover = false;
	try { v.pause(); } catch (e) {}
	if (clips && clips.length) { try { v.currentTime = clips[0].start; } catch (e) {} }
	v._jawnosClips = null;
	v._jawnosClipAt = 0;
	vid.hide();
	galleryPreviewPartner(vid, 'img.video_preview_thumb', vid.attr('brother')).show();
}

function galleryPreviewEnter(img) {
	img = $(img);
	// a card that names a non-video type (an audio row the album grid still
	// draws as a tile) has no picture to preview
	var type = img.attr('type');
	if (type && type !== 'video') { return; }
	var brother = img.attr('brother');
	if (!brother) { return; }
	var vid = galleryPreviewPartner(img, 'video.video_preview_thumb', brother);
	var src = vid.attr('potential_src');
	if (!vid.length || !src) { return; }
	var v = vid[0];
	// a fresh token marks this hover, so a metadata event that arrives after
	// the pointer has left cannot start the clip
	var token = (v._jawnosPreviewToken || 0) + 1;
	v._jawnosPreviewToken = token;
	v._jawnosPreviewHover = true;
	v._jawnosClips = galleryPreviewClips(img, vid);
	v._jawnosClipAt = 0;
	v.muted = true;
	v.loop = false;
	v.autoplay = false;
	v.preload = 'auto';
	v.setAttribute('playsinline', '');
	if (!v._jawnosPreviewBound) {
		v._jawnosPreviewBound = true;
		$(v).on('timeupdate.jawnos_preview', function() { galleryPreviewSeek(v); });
		$(v).on('ended.jawnos_preview', function() {
			if (!v._jawnosClips || !v._jawnosClips.length) { return; }
			v._jawnosClipAt = ((v._jawnosClipAt || 0) + 1) % v._jawnosClips.length;
			try { v.currentTime = v._jawnosClips[v._jawnosClipAt].start; v.play(); } catch (e) {}
		});
		$(v).on('error.jawnos_preview', function() { galleryPreviewHide(v); });
	}
	// The pointer is on the card even while the video is still hidden, so the
	// card's own leave - not the hidden video's - is what ends the preview.
	var card = img.parent();
	card.off('mouseleave.jawnos_preview').on('mouseleave.jawnos_preview', function() {
		if (v._jawnosPreviewToken !== token) { return; }
		galleryPreviewHide(v);
	});
	function start() {
		if (v._jawnosPreviewToken !== token || !v._jawnosPreviewHover) { return; }
		galleryPreviewSeek(v);
		galleryPreviewShow(v);
		var played = v.play();
		if (played && played.catch) { played.catch(function() { galleryPreviewHide(v); }); }
	}
	if (v.getAttribute('src') !== src) { v.src = src; }
	$(v).off('loadedmetadata.jawnos_preview');
	// wait for the file's facts so the first painted frame is the clip's own,
	// not frame zero of the film
	if (v.readyState >= 1) { start(); }
	else { $(v).one('loadedmetadata.jawnos_preview', start); }
}

$(document).on('mouseenter', '.video_preview_thumb[isa="img"]', function() {
	galleryPreviewEnter(this);
});

// ---- window and data --------------------------------------------------------

function galleryApplyChrome() {
	$('#gallery_home_tab').toggleClass('active', gallery.view == 'albums');
	$('#gallery_all_tab').toggleClass('active', gallery.view == 'grid' && !gallery.app);
	$('#gallery_sort_select').val(gallery.sort == 'asc' ? 'asc' : 'desc');
	// Archives says whether a photo whose local copy is gone is looked for on the
	// archive drive; the server draws the first state and the toggle keeps it.
	$('#gallery_archive').attr('status', gallery.archive == 'off' ? 'off' : 'on');
	var shut = !(gallery.unlock || '');
	// an album hidden by the visibility rule needs a way in even when this
	// device's padlock context list does not name the gallery
	$('#gallery_lock_button').toggle(gallery.padlock == 1 || gallery.hidden > 0);
	$('#gallery_lock_button').text(shut ? jawnosT('Unlock') : jawnosT('Lock')).attr('hint', shut ? 'Unlock' : 'Lock');
	if ($('#gallery_search').val() != gallery.search) { $('#gallery_search').val(gallery.search); }
}

function galleryInitWindow(response) {
	var attr = $('#gallery').attr('unlock') || '';
	// A window with no token drawn into it is closed, even when an earlier
	// window in this tab had been open: the grant belongs to that window.
	gallery.unlock = (response && typeof response.unlock == 'string' && response.unlock)
		? response.unlock
		: attr;
	gallery.padlock = $('#gallery').attr('padlock') == '1' ? 1 : 0;
	gallery.archive = $('#gallery').attr('archive') == 'off' ? 'off' : 'on';
	gallery.sort = $('#gallery').attr('sort') == 'asc' ? 'asc' : 'desc';
	if (attr) { galleryUnlockRemember(attr); }
	// A visible album is theirs to browse without a print; the gate opens when
	// they ask for the hidden ones (the Lock button), not on every open.
	if (gallery.unlock) { $('#gallery_lock').hide(); }
	galleryApplyChrome();
	// a scroll on an element does not bubble, so the listener belongs here and
	// not on document; off/on keeps one copy across window refreshes
	$('#gallery_body').off('scroll.gallery').on('scroll.gallery', galleryScrollCheck);
}

function imageViewer(data) {
	data = data || {};
	if (data.files) {
		gallery.files = data.files;
		gallery.view = 'grid';
		gallery.app = '';
	}
	// a Gallery opened on the ground Travel is showing (its nearby strip): the
	// data route filters to what was taken there, so a large set pages normally
	if (data.near) { gallery.view = 'grid'; gallery.app = ''; }
	gallery.near = data.near || null;
	if (typeof data.unlock == 'string' && data.unlock) { gallery.unlock = data.unlock; }
	if (data.file_uuid) { galleryTargetUuid = data.file_uuid; }
	if (data.target) { galleryTargetFile = data.target; }
	if (data.view === 'padlock') {
		$('#gallery_lock').show();
	}
	if (galleryEl('gallery') && !galleryEl('gallery_grid')) {
		// a window rendered by the old gallery; replace it with this shell
		var stale = $('#gallery').closest('.wind');
		if (stale.length) {
			var stale_id = stale.attr('id') || '';
			if (/^window_/.test(stale_id)) { closeWindow(stale_id.replace('window_', '')); }
			else { stale.remove(); }
		}
	}
	if (galleryEl('gallery')) {
		gallery.unlock = $('#gallery').attr('unlock') || gallery.unlock || '';
		galleryInitWindow(null);
		galleryFetch(true);
		return;
	}
	$.ajax({
		url: '/manager/gallery',
		type: 'GET',
		data: { timestamp: timestamp, unlock: gallery.unlock || '', device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '', browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '', user_agent: navigator.userAgent },
		success: function(response) {
			if (!response || !response.window) { return; }
			windowMaker(response.window);
			galleryInitWindow(response);
			galleryFetch(true);
		}
	});
}

function galleryFetch(reset) {
	if (gallery.loading) {
		// a request is in flight: remember that another is wanted instead of
		// dropping it (a Lock press right after opening would otherwise be lost)
		gallery.queued = reset ? 1 : (gallery.queued || 0);
		return;
	}
	if (reset) {
		gallery.offset = 0;
		gallery.items = [];
	}
	gallery.loading = true;
	$('#gallery_body').css('cursor', 'var(--jawnos-cursor-progress, progress)');
	var gdata = {
		offset: gallery.offset,
		limit: 160,
		sort: gallery.sort,
		search: gallery.search,
		unlock: gallery.unlock || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '',
		apps: gallery.app ? JSON.stringify([gallery.app]) : '',
		files: gallery.files ? JSON.stringify(gallery.files) : ''
	};
	if (gallery.near) {
		gdata.near_lat = gallery.near.lat;
		gdata.near_lon = gallery.near.lon;
		gdata.near_nw_lat = gallery.near.nw_lat;
		gdata.near_nw_lon = gallery.near.nw_lon;
		gdata.near_se_lat = gallery.near.se_lat;
		gdata.near_se_lon = gallery.near.se_lon;
	}
	$.ajax({
		url: '/manager/gallery/data',
		type: 'GET',
		data: gdata,
		success: function(response) {
			gallery.loading = false;
			$('#gallery_body').css('cursor', '');
			if (!response) { return; }
			gallery.locked = response.locked ? 1 : 0;
			gallery.hidden = response.hidden || 0;
			if (typeof response.unlock == 'string' && response.unlock) {
				gallery.unlock = response.unlock;
				$('#gallery').attr('unlock', response.unlock);
				galleryUnlockRemember(response.unlock);
			}
			else if (gallery.locked) {
				// the padlock closed: a remembered token is no longer proof
				gallery.unlock = '';
				galleryUnlockRemember('');
				$('#gallery').attr('unlock', '');
			}
			gallery.albums = response.albums || [];
			gallery.total = response.total || 0;
			if (reset) { gallery.items = response.items || []; }
			else {
				var more = response.items || [];
				gallery.items = gallery.items.concat(more);
				// an empty page means the total was stale: stop asking
				if (!more.length) { gallery.total = gallery.items.length; }
			}
			gallery.offset = gallery.items.length;
			images = gallery.items;
			galleryRender();
			if (galleryTargetUuid || galleryTargetFile) {
				var chosen = -1;
				for (var i = 0; i < gallery.items.length; i++) {
					var item = gallery.items[i];
					if (!item) { continue; }
					if (galleryTargetUuid && item.uuid == galleryTargetUuid) { chosen = i; break; }
					if (galleryTargetFile && item.f == galleryTargetFile) { chosen = i; break; }
				}
				galleryTargetUuid = '';
				galleryTargetFile = '';
				if (chosen > -1) { galleryOpenViewer(chosen); }
			}
			if (gallery.queued) {
				var queued = gallery.queued;
				gallery.queued = 0;
				galleryFetch(queued === 1);
			}
		},
		error: function() {
			gallery.loading = false;
			$('#gallery_body').css('cursor', '');
			if (gallery.queued) {
				var queued = gallery.queued;
				gallery.queued = 0;
				galleryFetch(queued === 1);
			}
		}
	});
}

// ---- rendering --------------------------------------------------------------

function galleryRender() {
	galleryApplyChrome();
	$('#gallery_albums').toggle(gallery.view == 'albums');
	$('#gallery_grid').toggle(gallery.view == 'grid');
	if (gallery.view == 'albums') { galleryRenderAlbums(); }
	else { galleryRenderGrid(); }
	var empty = (gallery.view == 'albums') ? gallery.albums.length == 0 : gallery.items.length == 0;
	$('#gallery_empty').toggle(empty);
	if (!empty && gallery.view == 'grid' && gallery.items.length < gallery.total) {
		$('#gallery_grid').append('<div id="gallery_more" style="grid-column:1/-1;text-align:center;padding:14px;color:#888;font-size:12px;">' + jawnosT('Loading…') + '</div>');
	}
	galleryLazyStart();
	// a page shorter than the window would never fire a scroll: ask again so the
	// grid fills the view before the person has to drag it
	setTimeout(galleryScrollCheck, 0);
}

function galleryRenderAlbums() {
	var html = '';
	gallery.albums.forEach(function(album) {
		html += '<div class="gallery_album_card" data-app="' + galleryEscape(album.app) + '">'
			+ '<img class="gallery_lazy" src="' + galleryPlaceholder + '" data-src="' + galleryEscape(album.cover || '') + '" alt="">'
			+ '<div class="gallery_album_meta"><div class="gallery_album_name">' + galleryEscape(album.label || album.app) + '</div>'
			+ '<div class="gallery_album_count">' + album.count + ' ' + (album.count == 1 ? jawnosT('photo') : jawnosT('photos')) + '</div></div>'
			+ '</div>';
	});
	$('#gallery_albums').html(html);
}

function galleryRenderGrid() {
	var html = '';
	var last_day = '';
	gallery.items.forEach(function(item, index) {
		var day = galleryDay(item.sort_time || item.server_time);
		if (day != last_day) {
			html += '<div class="gallery_day">' + galleryEscape(day) + '</div>';
			last_day = day;
		}
		html += '<div class="gallery_tile" data-index="' + index + '">'
			+ '<img class="gallery_lazy" src="' + galleryPlaceholder + '" data-src="' + galleryEscape(item.thumb) + '" alt="' + galleryEscape(item.name) + '">'
			+ (item.type == 'video' ? '<span class="gallery_tile_badge">' + jawnosT('Video') + '</span>' : '')
			+ '</div>';
	});
	$('#gallery_grid').html(html);
}

// ---- viewer -----------------------------------------------------------------

function galleryOpenViewer(index) {
	if (!gallery.items.length) { return; }
	if (index < 0) { index = gallery.items.length - 1; }
	if (index >= gallery.items.length) { index = 0; }
	gallery.viewerIndex = index;
	image_number = index;
	var item = gallery.items[index];
	var stage = $('#gallery_viewer_stage');
	if (item.type == 'video') {
		stage.html('<video src="' + galleryEscape(item.file) + '" controls autoplay loop playsinline></video>');
	}
	else {
		stage.html('<img src="' + galleryEscape(item.file) + '" alt="">');
	}
	$('#gallery_viewer_label').text((item.label || item.app) + ' · ' + galleryDay(item.sort_time || item.server_time) + ' · ' + item.name);
	$('.gallery_delete').removeClass('armed').text(jawnosT('Delete'));
	$('.gallery_main').removeClass('armed').text(jawnosT('Set as main image'));
	// Fetch home is the archive's way back: it only means anything for a photo
	// that lives on another machine. A local photo hid nothing to fetch.
	$('.gallery_fetch').toggle(!!item.remote_uuid);
	$('#gallery_viewer').show();
	// measured after it is shown: a hidden element reports a zero rect, which
	// would pad the buttons by the whole taskbar every time
	galleryViewerPad();
	$('#gallery_body').css('overflow', 'hidden');
	galleryFullscreenLabel();
}

// The manager's taskbar is fixed over the page, so a window that reaches the top
// of the screen puts the viewer's buttons underneath it. Push them down by
// whatever overlap there actually is - none, for a window already below it.
// The full-screen class goes on the gallery; the browser layer it lives in is
// raised with it, because the taskbar is a sibling layer above #browser.
function galleryFullscreenHost() {
	return $('#gallery');
}

function galleryIsFullscreen() {
	return $('#gallery').hasClass('gallery_fullscreen');
}

function galleryFullscreenToggle() {
	var on = !galleryIsFullscreen();
	$('#gallery').toggleClass('gallery_fullscreen', on);
	$('#gallery').closest('.wind').toggleClass('gallery_fullscreen_window', on);
	$('#browser').toggleClass('gallery_fullscreen_host', on);
	galleryViewerPad();
	galleryFullscreenLabel();
}

function galleryFullscreenLabel() {
	var on = galleryIsFullscreen();
	$('#gallery_viewer_full').text(on ? '⤡' : '⤢').attr('hint', on ? 'Leave full screen' : 'Full screen');
}

function galleryViewerPad() {
	var viewer = document.getElementById('gallery_viewer');
	if (!viewer) { return; }
	if (galleryIsFullscreen()) {
		// it covers the desk, taskbar and all: nothing is over it
		viewer.style.setProperty('--gallery_viewer_pad', '6px');
		return;
	}
	var top = viewer.getBoundingClientRect().top;
	// The window's own title bar floats over its content, so it is part of the
	// ceiling too; the taskbar is the usual top bar, and the clothesline header
	// is what a window with a bottom taskbar sits under.
	var bottom = 0;
	['taskbar', 'header'].forEach(function(id) {
		var el = document.getElementById(id);
		if (!el) { return; }
		var r = el.getBoundingClientRect();
		if (r.height > 0 && r.width > window.innerWidth / 2) { bottom = Math.max(bottom, r.bottom); }
	});
	var navbar = $('#gallery').closest('.wind').find('.top_navbar').first();
	if (navbar.length && navbar.is(':visible')) { bottom = Math.max(bottom, navbar[0].getBoundingClientRect().bottom); }
	var pad = Math.max(6, Math.ceil(bottom - top) + 6);
	viewer.style.setProperty('--gallery_viewer_pad', pad + 'px');
}

function galleryCloseViewer() {
	gallery.viewerIndex = -1;
	$('#gallery_viewer_stage').empty();
	$('#gallery').removeClass('gallery_fullscreen');
	$('#gallery').closest('.wind').removeClass('gallery_fullscreen_window');
	$('#browser').removeClass('gallery_fullscreen_host');
	$('#gallery_viewer').hide();
	$('#gallery_body').css('overflow-y', 'auto');
}

function galleryViewerStep(direction) {
	if (gallery.viewerIndex < 0) { return; }
	galleryOpenViewer(gallery.viewerIndex + direction);
}

function galleryImageDisplayer() {
	if (gallery.viewerIndex >= 0) { galleryOpenViewer(image_number); }
}

function imageDiscover() {
	galleryOpenViewer(image_number);
}

// ---- actions ----------------------------------------------------------------

function galleryCurrent() {
	return gallery.items[gallery.viewerIndex] || null;
}

$(document).on('click', '.gallery_info', function() {
	var item = galleryCurrent();
	if (!item) { return; }
	var anchor = $('#gallery_info_anchor');
	anchor.attr({ file: item.f, app: item.app, app_uuid: item.app_uuid, file_uuid: item.uuid });
	anchor.trigger('click');
});

$(document).on('click', '.gallery_main', function() {
	var item = galleryCurrent();
	if (!item) { return; }
	var button = $(this);
	settingSetter({ app: item.app, setting: 'main_image', value: item.f });
	button.text(jawnosT('Main image set'));
	setTimeout(function() { button.text(jawnosT('Set as main image')); }, 1600);
});

$(document).on('click', '.gallery_fetch', function() {
	var item = galleryCurrent();
	if (!item || !item.remote_uuid || !item.f) { return; }
	$.post('/manager/folders/archive/fetch', { path: item.f, remote_uuid: item.remote_uuid });
	var button = $(this);
	button.text(jawnosT('Fetching…'));
	setTimeout(function() { button.text(jawnosT('Fetch home')); }, 1600);
});

$(document).on('click', '.gallery_delete', function() {
	var item = galleryCurrent();
	if (!item) { return; }
	var button = $(this);
	if (!button.hasClass('armed')) {
		button.addClass('armed').text(jawnosT('Tap again to delete'));
		setTimeout(function() { button.removeClass('armed').text(jawnosT('Delete')); }, 2400);
		return;
	}
	button.removeClass('armed').text(jawnosT('Deleting…')).prop('disabled', true);
	$.ajax({
		url: '/manager/delete_file',
		type: 'POST',
		data: { app_uuid: item.app_uuid, file_uuid: item.uuid, app: item.app },
		success: function() {
			var index = gallery.viewerIndex;
			gallery.items.splice(index, 1);
			images = gallery.items;
			gallery.total = Math.max(0, gallery.total - 1);
			gallery.offset = gallery.items.length;
			galleryCloseViewer();
			galleryRender();
			button.prop('disabled', false).text(jawnosT('Delete'));
		},
		error: function() {
			button.prop('disabled', false).text(jawnosT('Delete'));
		}
	});
});

$(document).on('click', '#gallery_viewer_close', galleryCloseViewer);
$(document).on('click', '#gallery_viewer_full', galleryFullscreenToggle);
$(window).on('resize', function() { if ($('#gallery_viewer').is(':visible')) { galleryViewerPad(); } });
$(document).on('click', '#gallery_viewer_prev', function() { galleryViewerStep(-1); });
$(document).on('click', '#gallery_viewer_next', function() { galleryViewerStep(1); });

$(document).on('keydown', function(e) {
	if ($('#gallery_viewer').is(':visible')) {
		if (e.keyCode == 27) { galleryCloseViewer(); }
		if (e.keyCode == 37) { galleryViewerStep(-1); }
		if (e.keyCode == 39) { galleryViewerStep(1); }
	}
});

var galleryTouchStart = null;
var galleryWheelAt = 0;
var galleryWheelAcc = 0;
// A trackpad swipe arrives as a horizontal wheel. Step once per gesture rather
// than once per event, and only when the motion is mostly sideways.
$(document).on('wheel', '#gallery_viewer_stage', function(e) {
	var ev = e.originalEvent || e;
	var dx = ev.deltaX || 0;
	var dy = ev.deltaY || 0;
	if (Math.abs(dx) <= Math.abs(dy)) { return; }
	e.preventDefault();
	var now = Date.now();
	if (now - galleryWheelAt < 400) { return; }
	galleryWheelAcc += dx;
	if (Math.abs(galleryWheelAcc) < 60) { return; }
	galleryViewerStep(galleryWheelAcc > 0 ? 1 : -1);
	galleryWheelAcc = 0;
	galleryWheelAt = now;
});
$(document).on('touchstart', '#gallery_viewer_stage', function(e) {
	var touch = e.originalEvent && e.originalEvent.touches ? e.originalEvent.touches[0] : null;
	galleryTouchStart = touch ? touch.clientX : null;
});
$(document).on('touchend', '#gallery_viewer_stage', function(e) {
	if (galleryTouchStart === null) { return; }
	var touch = e.originalEvent && e.originalEvent.changedTouches ? e.originalEvent.changedTouches[0] : null;
	var end = touch ? touch.clientX : galleryTouchStart;
	var dx = end - galleryTouchStart;
	galleryTouchStart = null;
	if (Math.abs(dx) > 50) { galleryViewerStep(dx > 0 ? -1 : 1); }
});

// ---- navigation -------------------------------------------------------------

$(document).on('click', '#gallery_home_tab', function() {
	gallery.view = 'albums';
	gallery.app = '';
	gallery.files = null;
	galleryTargetUuid = '';
	galleryTargetFile = '';
	// refetch: the album list in the last response was narrowed to the album
	// that was open, so rendering it again would show only that one
	galleryFetch(true);
	$('#gallery_body').scrollTop(0);
});

$(document).on('click', '#gallery_all_tab', function() {
	gallery.view = 'grid';
	gallery.app = '';
	gallery.files = null;
	galleryTargetUuid = '';
	galleryTargetFile = '';
	galleryFetch(true);
	$('#gallery_body').scrollTop(0);
});

// The gear opens the gallery's own configuration: Archives and Order. Both are
// stored on this machine, so a reopened gallery keeps them.
$(document).on('click', '#gallery_configuration_toggle', function() {
	$('#gallery_configuration').toggle();
});
$(document).on('click', '#gallery_configuration_close', function() {
	$('#gallery_configuration').hide();
});

$(document).on('change', '#gallery_sort_select', function() {
	gallery.sort = $(this).val() == 'asc' ? 'asc' : 'desc';
	$.ajax({
		url: '/manager/gallery/sort',
		type: 'POST',
		data: { sort: gallery.sort, timestamp: Date.now() }
	});
	gallery.files = null;
	galleryFetch(true);
});

// Archives includes what the drive holds for photos whose local copy is gone.
// The choice is stored on this machine (like Music's Archives), so a reopened
// gallery keeps it; the next fetch redraws with or without the archived rows.
$(document).on('click', '#gallery_archive', function() {
	var status = gallery.archive == 'off' ? 'on' : 'off';
	$.ajax({
		url: '/manager/gallery/archive_toggle',
		type: 'POST',
		data: { status: status, timestamp: Date.now() },
		success: function(response) {
			gallery.archive = ('' + response).replace(/\s+/g, '') == 'off' ? 'off' : 'on';
			$('#gallery').attr('archive', gallery.archive);
			galleryApplyChrome();
			gallery.files = null;
			galleryFetch(true);
		}
	});
});

$(document).on('input', '#gallery_search', function() {
	var value = $(this).val();
	gallery.search = value;
	gallery.app = '';
	gallery.view = 'grid';
	gallery.files = null;
	galleryTargetUuid = '';
	galleryTargetFile = '';
	clearTimeout(gallerySearchTimer);
	gallerySearchTimer = setTimeout(function() { galleryFetch(true); }, 300);
});

$(document).on('keyup', '#gallery_search', function(e) {
	if (e.keyCode == 13) {
		clearTimeout(gallerySearchTimer);
		galleryFetch(true);
	}
});

$(document).on('click', '.gallery_album_card', function() {
	gallery.app = $(this).attr('data-app') || '';
	gallery.view = 'grid';
	gallery.files = null;
	galleryTargetUuid = '';
	galleryTargetFile = '';
	galleryFetch(true);
	$('#gallery_body').scrollTop(0);
});

$(document).on('click', '.gallery_tile', function() {
	var index = parseInt($(this).attr('data-index'), 10);
	if (!isNaN(index)) { galleryOpenViewer(index); }
});

$(document).on('click', '.gallery_lock', function() {
	// One button, two directions: shut, it asks for the print; open, it closes
	// the album that was unlocked and refetches without the token.
	if ($('#gallery').attr('unlock')) {
		galleryUnlockRemember('');
		$('#gallery').attr('unlock', '');
		gallery.unlock = '';
		$('#gallery_lock').hide();
		// the grant is dropped server-side for this screen before the refetch,
		// so a reopened gallery cannot pick the old token up again
		if (typeof jawnosMediaLockApp === 'function') {
			jawnosMediaLockApp('gallery', function () { galleryFetch(true); });
		}
		else { galleryFetch(true); }
		return;
	}
	$('#gallery_lock').show();
	if (typeof padlockAskPhone === 'function') { padlockAskPhone('gallery'); }
});

$(document).on('click', '#gallery_lock_close', function() {
	$('#gallery_lock').hide();
});

// more tiles as the grid nears the bottom of its own scroll box
function galleryScrollCheck() {
	if (gallery.view != 'grid' || gallery.loading) { return; }
	var body = document.getElementById('gallery_body');
	if (!body) { return; }
	if (body.scrollTop + body.clientHeight >= body.scrollHeight - 400) {
		if (gallery.items.length < gallery.total) { galleryFetch(false); }
	}
}

// The start-menu button opens the Gallery in the albums view.
$(document).on('click', '#image_toggle', function() {
	imageViewer({ view: 'load' });
});

// ---- file information (shared with the rest of the manager) -----------------

$(document).on('click', '.file_information_grabber', function() {
	fileInformationGrabber($(this));
});

function fileInformationGrabber(ig) {
	var file = ig.attr('file');
	var app = ig.attr('app');
	var mouse = JSON.stringify(mouse_position());
	var app_uuid = ig.attr('app_uuid');
	var file_uuid = ig.attr('file_uuid');
	var scope = localStorage.getItem('scope');
	$.ajax({
		url: '/manager/file/information',
		type: 'GET',
		data: { file: file, app: app, mouse: mouse, app_uuid: app_uuid, file_uuid: file_uuid, scope: scope, timestamp: timestamp },
		success: function(response) {
			ig.closest('.wind').append(response.html);
			var info = $('#file_information_' + response.uuid);
			if ((numeral(info.css('left')).value() + info.width()) > $(window).width()) {
				info.css({ 'left': ($(window).width() - info.width() - 5) + 'px' });
			}
			else if (numeral(info.css('left')).value() < 0) {
				info.css({ 'left': '5px' });
			}
			if ((numeral(info.css('top')).value() + info.height()) > $(window).height()) {
				info.css({ 'top': ($(window).height() - info.height() - 5) + 'px' });
			}
			appointment_chron();
		}
	});
}

// Kept for the folders/ide handover: a raw list of files opens the grid.
$(document).on('click', '.image_fetch_home', function() {
	var item = images[image_number] || {};
	if (!item['remote_uuid'] || !item['f']) { return; }
	$.ajax({
		url: '/manager/folders/archive/fetch',
		type: 'POST',
		data: { path: item['f'], remote_uuid: item['remote_uuid'] }
	});
});

// Back inside the Gallery's single-app view: a photo closes to its album, and
// an album closes to the albums page. Once there, the app activity's own Back
// leaves the app.
function galleryBack() {
	if ($('#gallery_viewer').is(':visible')) { galleryCloseViewer(); return true; }
	if (gallery.view == 'grid') {
		$('#gallery_home_tab').trigger('click');
		return true;
	}
	return false;
}
if (typeof jawnosRegisterBack === 'function') { jawnosRegisterBack('gallery', galleryBack); }

// ---- the palette on a file thumbnail ----------------------------------------
// The gallery rewrite (v0.1.1114) took the handlers below out of this file but
// left the markup in `templates/apps/app_file.html.ep` and the route in
// Manager.pl, so the toolbox never opened and the palette icons were inert.
// They are back here: the toolbox opens from the detail picture, and each duty
// posts the running list of steps to `/manager/palette`, which the device
// bridge now applies natively on a phone (no magick).

$(document).on('click', '.palette_toggle', function() {
	var file = $(this).attr('file');
	var palette = $(this).closest('.appointment').find('.palette[file="' + file + '"]');
	if (palette.is(':visible')) {
		palette.hide();
	}
	else {
		palette.show();
	}
});

$(document).on('click', '.detail_image', function() {
	var uuid = $(this).attr('file_uuid');
	var tools = $('.app_file_toolbox[uuid="' + uuid + '"]');
	if (tools.is(':visible')) {
		tools.hide();
	}
	else {
		tools.show();
	}
});

var palette_duties = {};

// One edit request carries the whole list of steps collected for the file and
// asks the server to run them against a fresh copy of the original - which is
// why the list is resent rather than the last step alone. `duty` says which
// button was pressed (save, copy and clear act on the file itself).
function palettePost(file, duty) {
	var image = $('.detail_image[file="' + file + '"]');
	if (image.length == 0) { return; }
	var detail = image.closest('.appointment_detail');
	var duties = JSON.stringify(palette_duties[file] || []);
	$.ajax({
		url: '/manager/palette',
		type: 'post',
		data: {
			uuid: detail.attr('uuid'),
			type: image.attr('type'),
			duties: duties,
			duty: duty,
			value: '',
			file: file,
			app: image.closest('.appointment').attr('app'),
			timestamp: image.attr('timestamp')
		},
		success: function(response) {
			if (response && response['image']) { image.attr('src', response['image']); }
			if (duty != 'save' && duty != 'clear') {
				$('.palette_duty[duty="clear"][file="' + file + '"]').show();
				$('.palette_duty[duty="save"][file="' + file + '"]').show();
			}
			else {
				palette_duties[file] = [];
			}
		}
	});
}

$(document).on('click', '.palette_duty', function() {
	var uuid = $(this).closest('.appointment_detail').attr('uuid');
	var file_uuid = $(this).closest('.palette').attr('uuid');
	var id = uuid + '_' + file_uuid;
	var style = $('#'+ id).attr('style');
	var dimage = $('.detail_image[app_uuid="' + uuid + '"][file_uuid="' + file_uuid + '"]');
	var duty = $(this).attr('duty');
	var file = $(this).attr('file');
	var value = $('.palette_input[file="' + file + '"]').val();
	var image = $('.detail_image[file="' + file + '"]');
	var timestamp = image.attr('timestamp');
	var duty_watch = { duty: duty, value: value };
	if (palette_duties[file] == undefined) {
		palette_duties[file] = [];
	}
	palette_duties[file].push(duty_watch);
	if (duty == 'clear') {
		image.attr('src', '/file_open?file=' + file + '&timestamp=' + timestamp);
		palette_duties[file] = [];
		$('.palette_duty[duty="clear"][file="' + file + '"]').hide();
		$('.palette_duty[duty="save"][file="' + file + '"]').hide();
	}
	else if (duty == 'crop') {
		if (cropTool[0]) { cropTool = []; }
		else {
			var canvas = document.getElementById(id + '_canvas');
			canvas.width = dimage.width();
			canvas.height = dimage.height();
			var iv = document.getElementById(id);

			var image = new Image();
			image.onload = function() {
				canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
			};
			image.src = iv.src;
			dimage.hide();
			$(canvas).attr('style', style).attr('tool', 'crop').show();
		}
	}
	else {
		palettePost(file, duty);
	}
});

var cropTool = [];

$(document).on('dblclick', 'canvas[tool="crop"]', function() {
	cropTool = [];
});

// Letting go completes the crop: it is sent like every other duty instead of
// waiting for the next one, and the canvas steps aside for the picture the
// server hands back.
$(document).on('mouseout touchend mouseup', 'canvas[tool="crop"]', function() {
	var canvas = $(this);
	if (cropTool[0] && cropTool[1]) {
		var image = $('.detail_image[app_uuid="' + canvas.attr('app_uuid') + '"][file_uuid="' + canvas.attr('file_uuid') + '"]');
		canvas.hide();
		image.show();
		palettePost(image.attr('file'), 'crop');
	}
	cropTool = [];
});

$(document).on('mousemove touchmove click', 'canvas[tool="crop"]', function(m) {
	var ct = $(this);
	// the click that follows the release would otherwise start a new selection
	// on the canvas we just put away
	if (!ct.is(':visible')) { return; }
	var x = m.originalEvent.clientX;
	var y = m.originalEvent.clientY;
	if (m.originalEvent.targetTouches) {
		x = m.originalEvent.targetTouches[0].clientX;
		y = m.originalEvent.targetTouches[0].clientY;
	}
	x = numeral(x - ct.offset().left).value();
	y = numeral(y - ct.offset().top).value();
	if (m.which === 1 || m.originalEvent.type == 'touchmove') {
		var id = $(this).attr('id');
		var canvas = document.getElementById(id);
		var uuid = ct.attr('app_uuid');
		var file_uuid = ct.attr('file_uuid');
		var dimage = $('.detail_image[app_uuid="' + uuid + '"][file_uuid="' + file_uuid + '"]');
		var file = dimage.attr('file');
		var did = dimage.attr('id');
		var ctx = canvas.getContext('2d');
		var iv = document.getElementById(did);

		ctx.beginPath();
		if (!cropTool[0]) {
			ctx.arc(x, y, 7, 0, (Math.PI * 2), true);
			cropTool[0] = [x, y];
		}
		else {
			cropTool[1] = [x, y];
			$('.palette_duty[duty="clear"][file="' + file + '"]').show();
			$('.palette_duty[duty="save"][file="' + file + '"]').show();

			var owidth = dimage.width();
			var oheight = dimage.height();
			dimage.height(''); dimage.width('');
			var dwidth = dimage.width() || canvas.width;
			var dheight = dimage.height() || canvas.height;
			dimage.width(owidth); dimage.height(oheight);

			// a drag in any direction is a crop, and one that ran past the edge
			// keeps only the part that was over the picture
			var scale_x = canvas.width / dwidth;
			var scale_y = canvas.height / dheight;
			var left = Math.max(0, Math.min(canvas.width, Math.min(cropTool[0][0], cropTool[1][0])));
			var top = Math.max(0, Math.min(canvas.height, Math.min(cropTool[0][1], cropTool[1][1])));
			var right = Math.max(0, Math.min(canvas.width, Math.max(cropTool[0][0], cropTool[1][0])));
			var bottom = Math.max(0, Math.min(canvas.height, Math.max(cropTool[0][1], cropTool[1][1])));

			var geo = Math.max(1, Math.round((right - left) / scale_x)) + 'x'
				+ Math.max(1, Math.round((bottom - top) / scale_y)) + '+'
				+ Math.round(left / scale_x) + '+'
				+ Math.round(top / scale_y);

			var duty_watch = { duty: 'crop', value: geo };
			if (palette_duties[file] == undefined) {
				palette_duties[file] = [];
			}
			palette_duties[file] = $.grep(palette_duties[file], function(t, i) { return t['duty'] != 'crop'; });
			palette_duties[file].push(duty_watch);
		}
		var image = new Image();
		image.onload = function() {
			ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
			if (cropTool[1]) {
				ctx.strokeRect(cropTool[0][0], cropTool[0][1], cropTool[1][0], cropTool[1][1]);
			}
			ctx.stroke();
			ctx.fill();
		};
		ctx.stroke();
		ctx.fill();
		if (iv) { image.src = iv.src; }
	}
});

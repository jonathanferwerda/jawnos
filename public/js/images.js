// The Gallery: an albums grid, a lazy photo grid, and a full-screen viewer.
//
// Tiles come in pages from /manager/gallery/data; the window itself is a thin
// shell. Nothing here asks the server to build a thumbnail inside the request:
// a stored thumb is served directly, and a missing one answers with a
// placeholder while one generation runs in the background.
var images = [];
// The appointment editor's own viewer still reads these two globals
// (`10_appointment_edit.js` splices `images` and reopens with
// `galleryImageDisplayer`). They are a bridge to the window last touched, not
// per-window state: the Gallery itself reads `st.items` / `st.viewerIndex`.
var image_number = 0;
var galleryPlaceholder = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';

// One Gallery window, one state slot. `id` is the window element's id
// (`window_<timestamp>`), the only id that is unique when two Gallery windows
// are open. `gallery` below points at the slot of the window last resolved, so
// the external media-unlock shims keep a working `gallery.unlock`; every
// function that does real work resolves its own slot with `galleryResolve()`.
var galleryWindows = {};
var galleryCurrent = '';
var galleryWindowsSeeded = false;

function galleryNewState() {
	return {
		id: '',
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
		viewerIndex: -1,
		queued: 0,
		targetUuid: '',
		targetFile: '',
		lazyObserver: null,
		gridObserver: null,
		arTimer: null,
		lazyPending: false,
		searchTimer: null,
		wheelAt: 0,
		wheelAcc: 0,
		touchStart: null
	};
}
// The state of the window in focus. The first slot adopts this object, so a
// single Gallery behaves exactly as the old singleton did (including a token
// written to `gallery.unlock` by the media-unlock code).
var gallery = galleryNewState();

// Resolve the target for a call: the `.wind` around `node` (an element, a
// jQuery object or a bare window id), or - with no node - the window last
// touched, else the first Gallery window. The first slot adopts the legacy
// object; a later window gets fresh state so the two never share a view.
function galleryResolve(node) {
	var $win = $();
	if (node === undefined) {
		if (galleryCurrent) { $win = $('#' + galleryCurrent); }
		if (!$win.length) { $win = $('.wind[app="gallery"]').first(); }
	}
	else {
		var $node = (node && node.jquery) ? node : $(node);
		if ($node.length) { $win = $node.closest('.wind'); }
		if (!$win.length && typeof node === 'string' && /^[A-Za-z0-9_\-]+$/.test(node)) { $win = $('#' + node); }
	}
	if (!$win.length) { return null; }
	var id = String($win.attr('id') || '');
	if (!id) { return null; }
	var st = galleryWindows[id];
	if (!st) {
		st = galleryWindowsSeeded ? galleryNewState() : gallery;
		galleryWindowsSeeded = true;
		st.id = id;
		galleryWindows[id] = st;
	}
	galleryCurrent = id;
	gallery = st;
	return { id: id, win: $win, state: st, root: $win.find('#gallery').first() };
}

// The first Gallery window shown on the desk in front. A Gallery call for a new
// set of photos uses this desk's window, never another desk's.
function galleryWindowOnActiveDesk() {
	var found = $();
	var desk = (typeof jawnosWorkspaceActiveId === 'function') ? jawnosWorkspaceActiveId() : '';
	$('.wind[app="gallery"]').each(function() {
		if (found.length) { return; }
		var win = $(this);
		var here = (typeof jawnosWorkspaceWindowOn === 'function') ? jawnosWorkspaceWindowOn(win, desk) : true;
		if (here) { found = win; }
	});
	return found;
}

// The window id inside a rendered shell string (window_maker's id is numeric).
function galleryWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

var galleryUnlockKey = 'jawnos_gallery_unlock';

// The token the padlock mints for this screen. It is cleared on Lock, on the
// app window closing and on the screen going away; it is deliberately not
// recalled by a later window, so a reopened gallery asks again. The token value
// is kept per window on each state slot, but this sessionStorage grant is
// page-wide by design: a lock in one Gallery window is a lock in every window
// of this browser, so the remembered grant stays shared.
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
	} catch (e) {}
	if (typeof date.getFullYear === 'function') {
		return galleryDaysLong[date.getDay()] + ', ' + galleryMonthsShort[date.getMonth()] + ' ' + date.getDate() + ', ' + date.getFullYear();
	}
	return '';
}

// ---- lazy tiles -------------------------------------------------------------
// loading="lazy" still fetched a whole gallery when the grid lived inside a
// scroll box; each Gallery window observes its own tiles against the real
// viewport. The observer and the debounce live on the window's state slot: a
// shared observer would unsubscribe the other window's tiles.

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

function galleryLazyStart(node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	var st = target.state;
	var held = target.root.find('img.gallery_lazy[data-src]');
	if (!held.length) { return; }
	if (!('IntersectionObserver' in window)) {
		held.each(function() { galleryLazyLoad(this); });
		return;
	}
	if (!st.lazyObserver) {
		st.lazyObserver = new IntersectionObserver(function(entries) {
			entries.forEach(function(entry) {
				if (!entry.isIntersecting) { return; }
				galleryLazyLoad(entry.target);
				st.lazyObserver.unobserve(entry.target);
			});
		}, { root: null, rootMargin: '300px' });
	}
	held.each(function() { st.lazyObserver.observe(this); });
}

function galleryLazyQueue(node) {
	var target = galleryResolve(node);
	if (!target || target.state.lazyPending) { return; }
	var st = target.state;
	var win = target.win;
	st.lazyPending = true;
	setTimeout(function() { st.lazyPending = false; galleryLazyStart(win); }, 120);
}

$(document).ready(function() {
	$('.wind[app="gallery"]').each(function() { galleryLazyStart(this); });
	// A tile is appended after a fetch, so every Gallery window queues its own
	// observer rather than one observer watching the whole document.
	if (window.MutationObserver) {
		new MutationObserver(function() {
			$('.wind[app="gallery"]').each(function() { galleryLazyQueue(this); });
		}).observe(document.body, { childList: true, subtree: true });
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

function galleryApplyChrome(target) {
	var st = target.state, root = target.root;
	root.find('#gallery_home_tab').toggleClass('active', st.view == 'albums');
	root.find('#gallery_all_tab').toggleClass('active', st.view == 'grid' && !st.app);
	root.find('#gallery_sort_select').val(st.sort == 'asc' ? 'asc' : 'desc');
	// Archives says whether a photo whose local copy is gone is looked for on the
	// archive drive; the server draws the first state and the toggle keeps it.
	root.find('#gallery_archive').attr('status', st.archive == 'off' ? 'off' : 'on');
	var shut = !(st.unlock || '');
	// an album hidden by the visibility rule needs a way in even when this
	// device's padlock context list does not name the gallery
	root.find('#gallery_lock_button').toggle(st.padlock == 1 || st.hidden > 0);
	root.find('#gallery_lock_button').text(shut ? jawnosT('Unlock') : jawnosT('Lock')).attr('hint', shut ? 'Unlock' : 'Lock');
	var $search = root.find('#gallery_search');
	if ($search.val() != st.search) { $search.val(st.search); }
}

function galleryInitWindow(response, node) {
	var target = galleryResolve(node);
	if (!target) { return null; }
	var st = target.state, root = target.root;
	var attr = root.attr('unlock') || '';
	// A window with no token drawn into it is closed, even when an earlier
	// window in this tab had been open: the grant belongs to that window.
	st.unlock = (response && typeof response.unlock == 'string' && response.unlock)
		? response.unlock
		: attr;
	st.padlock = root.attr('padlock') == '1' ? 1 : 0;
	st.archive = root.attr('archive') == 'off' ? 'off' : 'on';
	st.sort = root.attr('sort') == 'asc' ? 'asc' : 'desc';
	if (attr) { galleryUnlockRemember(attr); }
	// A visible album is theirs to browse without a print; the gate opens when
	// they ask for the hidden ones (the Lock button), not on every open.
	if (st.unlock) { root.find('#gallery_lock').hide(); }
	galleryApplyChrome(target);
	// a scroll on an element does not bubble, so the listener belongs here and
	// not on document; off/on keeps one copy across window refreshes
	root.find('#gallery_body').off('scroll.gallery').on('scroll.gallery', function() {
		galleryScrollCheck(this);
	});
	// Re-justify a window's photos when its grid changes width (a dragged
	// window, a rotated phone), not only when the document does.
	if (typeof ResizeObserver === 'function' && !st.gridObserver) {
		var observed = target.win;
		st.gridObserver = new ResizeObserver(function() {
			var t = galleryResolve(observed);
			if (t) { galleryJustify(t); }
		});
		var grid_el = root.find('#gallery_grid')[0];
		if (grid_el) { st.gridObserver.observe(grid_el); }
	}
	else if (window.MutationObserver && !st.gridObserver) {
		// jawn-web has no ResizeObserver yet: watch the window's own geometry.
		var observed_win = target.win;
		st.gridObserver = new MutationObserver(function() {
			var t = galleryResolve(observed_win);
			if (t) { galleryJustify(t); }
		});
		var win_el = target.win[0];
		if (win_el) { st.gridObserver.observe(win_el, { attributes: true, attributeFilter: ['style', 'class'] }); }
	}
	return target;
}

// Copy a caller's opening data onto one window. This is the Folders/Travel/Ide
// handover: a list of files, a ground to show, a photo to open first, or the
// padlock view.
function galleryApplyData(target, data) {
	var st = target.state;
	if (data.files) {
		st.files = data.files;
		st.view = 'grid';
		st.app = '';
	}
	// a Gallery opened on the ground Travel is showing (its nearby strip): the
	// data route filters to what was taken there, so a large set pages normally
	if (data.near) { st.view = 'grid'; st.app = ''; }
	st.near = data.near || null;
	if (typeof data.unlock == 'string' && data.unlock) { st.unlock = data.unlock; }
	if (data.file_uuid) { st.targetUuid = data.file_uuid; }
	if (data.target) { st.targetFile = data.target; }
	if (data.view === 'padlock') { target.root.find('#gallery_lock').show(); }
}

// Which window does this open belong to? An explicit element or window id
// wins; otherwise this desk's Gallery window, else (for the Gallery's own
// reopen) any open one. Null means "open a new window".
function galleryImageTarget(hint, data) {
	if (hint) { var by_hint = galleryResolve(hint); if (by_hint) { return by_hint; } }
	if (data && data.window) { var by_node = galleryResolve(data.window); if (by_node) { return by_node; } }
	if (data && data.window_id) { var by_id = galleryResolve('window_' + data.window_id); if (by_id) { return by_id; } }
	// A restore names the stamp it came for; it must not reuse a Gallery on
	// another desk. No such window yet means "append a new one".
	if (data && data.window_timestamp) {
		return galleryResolve('window_' + data.window_timestamp) || null;
	}
	var here = galleryWindowOnActiveDesk();
	if (here.length) {
		var on_desk = galleryResolve(here);
		if (on_desk && on_desk.root.length) { return on_desk; }
	}
	// The start menu and the console's media unlock reopen the Gallery; they
	// reuse whatever is open instead of stacking a duplicate.
	var own = !data.files && !data.near && !data.target && !data.file_uuid;
	if (own) {
		var any = galleryResolve();
		if (any && any.root.length) { return any; }
	}
	return null;
}

function imageViewer(data, hint) {
	data = data || {};
	var target = galleryImageTarget(hint, data);
	if (target && target.root.length && !target.root.find('#gallery_grid').length) {
		// a window rendered by the old gallery; replace it with this shell
		var stale_id = target.win.attr('id') || '';
		if (/^window_/.test(stale_id)) { closeWindow(stale_id.replace('window_', '')); }
		else { target.win.remove(); }
		target = null;
	}
	if (target) {
		galleryApplyData(target, data);
		target.state.unlock = target.root.attr('unlock') || target.state.unlock || '';
		galleryInitWindow(null, target.win);
		galleryFetch(true, target.win);
		return;
	}
	// A second Gallery is a second window: mint a stamp of its own (or use the
	// one an opener handed over) so window_maker appends instead of re-rendering.
	var open_timestamp = data.window_timestamp
		? data.window_timestamp
		: ((typeof jawnosWindowTimestamp === 'function') ? jawnosWindowTimestamp() : Date.now());
	$.ajax({
		url: '/manager/gallery',
		type: 'GET',
		data: { timestamp: open_timestamp, unlock: data.unlock || gallery.unlock || '', device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '', browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '', user_agent: navigator.userAgent },
		success: function(response) {
			if (!response || !response.window) { return; }
			var window_id = galleryWindowIdFromHtml(response.window);
			windowMaker(response.window);
			var $win = window_id ? $('#' + window_id) : $('.wind[app="gallery"]').last();
			if (!$win.length) { return; }
			var opened = galleryResolve($win);
			if (!opened) { return; }
			galleryApplyData(opened, data);
			galleryInitWindow(response, $win);
			galleryFetch(true, $win);
		}
	});
}

function galleryFetch(reset, node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	galleryFetchWindow(target, reset);
}

function galleryFetchWindow(target, reset) {
	var st = target.state, root = target.root;
	if (st.loading) {
		// a request is in flight: remember that another is wanted instead of
		// dropping it (a Lock press right after opening would otherwise be lost)
		st.queued = reset ? 1 : (st.queued || 0);
		return;
	}
	if (reset) {
		st.offset = 0;
		st.items = [];
	}
	st.loading = true;
	var $body = root.find('#gallery_body');
	$body.css('cursor', 'var(--jawnos-cursor-progress, progress)');
	var gdata = {
		offset: st.offset,
		limit: 160,
		sort: st.sort,
		search: st.search,
		unlock: st.unlock || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '',
		apps: st.app ? JSON.stringify([st.app]) : '',
		files: st.files ? JSON.stringify(st.files) : ''
	};
	if (st.near) {
		gdata.near_lat = st.near.lat;
		gdata.near_lon = st.near.lon;
		gdata.near_nw_lat = st.near.nw_lat;
		gdata.near_nw_lon = st.near.nw_lon;
		gdata.near_se_lat = st.near.se_lat;
		gdata.near_se_lon = st.near.se_lon;
	}
	$.ajax({
		url: '/manager/gallery/data',
		type: 'GET',
		data: gdata,
		success: function(response) {
			st.loading = false;
			$body.css('cursor', '');
			if (!response) { return; }
			st.locked = response.locked ? 1 : 0;
			st.hidden = response.hidden || 0;
			if (typeof response.unlock == 'string' && response.unlock) {
				st.unlock = response.unlock;
				root.attr('unlock', response.unlock);
				galleryUnlockRemember(response.unlock);
			}
			else if (st.locked) {
				// the padlock closed: a remembered token is no longer proof
				st.unlock = '';
				galleryUnlockRemember('');
				root.attr('unlock', '');
			}
			st.albums = response.albums || [];
			st.total = response.total || 0;
			if (reset) { st.items = response.items || []; }
			else {
				var more = response.items || [];
				st.items = st.items.concat(more);
				// an empty page means the total was stale: stop asking
				if (!more.length) { st.total = st.items.length; }
			}
			st.offset = st.items.length;
			// legacy bridge for the appointment editor's own viewer (see the
			// globals at the top); the Gallery itself reads `st.items`.
			images = st.items;
			galleryRender(target);
			if (st.targetUuid || st.targetFile) {
				var chosen = -1;
				for (var i = 0; i < st.items.length; i++) {
					var item = st.items[i];
					if (!item) { continue; }
					if (st.targetUuid && item.uuid == st.targetUuid) { chosen = i; break; }
					if (st.targetFile && item.f == st.targetFile) { chosen = i; break; }
				}
				st.targetUuid = '';
				st.targetFile = '';
				if (chosen > -1) { galleryOpenViewer(chosen, target.win); }
			}
			if (st.queued) {
				var queued = st.queued;
				st.queued = 0;
				galleryFetchWindow(target, queued === 1);
			}
		},
		error: function() {
			st.loading = false;
			$body.css('cursor', '');
			if (st.queued) {
				var queued = st.queued;
				st.queued = 0;
				galleryFetchWindow(target, queued === 1);
			}
		}
	});
}

// ---- rendering --------------------------------------------------------------

function galleryRender(target) {
	galleryApplyChrome(target);
	var st = target.state, root = target.root;
	root.find('#gallery_albums').toggle(st.view == 'albums');
	root.find('#gallery_grid').toggle(st.view == 'grid');
	if (st.view == 'albums') { galleryRenderAlbums(target); }
	else { galleryRenderGrid(target); }
	var empty = (st.view == 'albums') ? st.albums.length == 0 : st.items.length == 0;
	root.find('#gallery_empty').toggle(empty);
	if (!empty && st.view == 'grid' && st.items.length < st.total) {
		root.find('#gallery_grid').append('<div class="gallery_more" style="width:100%;text-align:center;padding:14px;color:#888;font-size:12px;">' + jawnosT('Loading…') + '</div>');
	}
	galleryLazyStart(target.win);
	// a page shorter than the window would never fire a scroll: ask again so the
	// grid fills the view before the person has to drag it
	var win = target.win;
	setTimeout(function() { galleryScrollCheck(win); }, 0);
}

function galleryRenderAlbums(target) {
	var html = '';
	target.state.albums.forEach(function(album) {
		html += '<div class="gallery_album_card" data-app="' + galleryEscape(album.app) + '">'
			+ '<img class="gallery_lazy" src="' + galleryPlaceholder + '" data-src="' + galleryEscape(album.cover || '') + '" alt="">'
			+ '<div class="gallery_album_meta"><div class="gallery_album_name">' + galleryEscape(album.label || album.app) + '</div>'
			+ '<div class="gallery_album_count">' + album.count + ' ' + (album.count == 1 ? jawnosT('photo') : jawnosT('photos')) + '</div></div>'
			+ '</div>';
	});
	target.root.find('#gallery_albums').html(html);
}

function galleryItemRatio(item) {
	var info = (item && item.info) || {};
	var w = parseFloat(info.width);
	var h = parseFloat(info.height);
	if (w > 0 && h > 0) { return Math.round((w / h) * 1000) / 1000; }
	return 1;
}

// [[gallery-time-groups]]
var galleryMonthsShort = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
var galleryMonthsLong = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
var galleryDaysLong = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
// Time headings for the wall. A day with ten or more photos keeps its own
// heading; lighter days are gathered into the week that holds them, and a
// week still lighter than ten photos is gathered into its month.
function galleryDayKey(ms) {
	var d = new Date(Number(ms) || 0);
	return d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate();
}
function galleryWeekKey(ms) {
	var d = new Date(Number(ms) || 0);
	var back = (d.getDay() + 6) % 7;
	var monday = new Date(Number(d.getTime()) - back * 86400000);
	return monday.getFullYear() + '-' + (monday.getMonth() + 1) + '-' + monday.getDate();
}
function galleryMonthKey(ms) {
	var d = new Date(Number(ms) || 0);
	return d.getFullYear() + '-' + (d.getMonth() + 1);
}
function galleryWeekLabel(ms) {
	var d = new Date(Number(ms) || 0);
	var back = (d.getDay() + 6) % 7;
	var monday = new Date(Number(d.getTime()) - back * 86400000);
	try {
		return jawnosT('Week of') + ' ' + monday.toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' });
	} catch (e) {}
	return jawnosT('Week of') + ' ' + galleryMonthsShort[monday.getMonth()] + ' ' + monday.getDate() + ', ' + monday.getFullYear();
}
function galleryMonthLabel(ms) {
	var d = new Date(Number(ms) || 0);
	try {
		return d.toLocaleDateString(undefined, { month: 'long', year: 'numeric' });
	} catch (e) {}
	return galleryMonthsLong[d.getMonth()] + ' ' + d.getFullYear();
}
function galleryTimeGroups(items) {
	var days = [];
	var i = 0;
	while (i < items.length) {
		var ms = items[i].sort_time || items[i].server_time || 0;
		var dk = galleryDayKey(ms);
		var j = i + 1;
		while (j < items.length) {
			var m2 = items[j].sort_time || items[j].server_time || 0;
			if (galleryDayKey(m2) !== dk) { break; }
			j++;
		}
		days.push({ from: i, to: j, count: j - i, key: dk, week: galleryWeekKey(ms), month: galleryMonthKey(ms), ms: ms });
		i = j;
	}
	var weeks = [];
	i = 0;
	while (i < days.length) {
		var d = days[i];
		if (d.count >= 10) {
			weeks.push({ kind: 'day', from: d.from, to: d.to, count: d.count, label: galleryDay(d.ms), month: d.month, ms: d.ms });
			i++;
			continue;
		}
		var wk = d.week;
		var from = d.from, to = d.to, count = d.count, j2 = i;
		while (j2 + 1 < days.length && days[j2 + 1].count < 10 && days[j2 + 1].week === wk) {
			j2++;
			to = days[j2].to;
			count += days[j2].count;
		}
		weeks.push({ kind: 'week', from: from, to: to, count: count, label: galleryWeekLabel(d.ms), month: d.month, ms: d.ms });
		i = j2 + 1;
	}
	var out = [];
	i = 0;
	while (i < weeks.length) {
		var w = weeks[i];
		if (w.kind === 'day' || w.count >= 10) {
			out.push(w);
			i++;
			continue;
		}
		var mk = w.month;
		var from2 = w.from, to2 = w.to, count2 = w.count, j3 = i;
		while (j3 + 1 < weeks.length && weeks[j3 + 1].kind === 'week' && weeks[j3 + 1].count < 10 && weeks[j3 + 1].month === mk) {
			j3++;
			to2 = weeks[j3].to;
			count2 += weeks[j3].count;
		}
		out.push({ kind: 'month', from: from2, to: to2, count: count2, label: galleryMonthLabel(w.ms), month: mk, ms: w.ms });
		i = j3 + 1;
	}
	return out;
}
// [[/gallery-time-groups]]

// Lay each time group's wall with jawnosSalonRows: rows fill the width and
// every photo keeps its own shape, at varied sizes like a salon wall instead
// of uniform blocks. The flex rules are also applied inline so a window shell
// opened before this stylesheet is still rows across the window, not one
// stacked column.
function galleryJustify(target) {
	var root = target ? target.root : $();
	var grid = root.find('#gallery_grid');
	if (grid.length) { grid.css({ display: 'block', padding: '3px' }); }
	root.find('.gallery_wall').each(function() {
		this.style.display = 'flex';
		this.style.flexWrap = 'wrap';
		this.style.alignItems = 'flex-start';
		this.style.alignContent = 'flex-start';
		var gap = 0;
		try {
			var computed = window.getComputedStyle ? getComputedStyle(this) : null;
			if (computed) { gap = parseFloat(computed.columnGap) || parseFloat(computed.gap) || 0; }
		} catch (e) {}
		if (!(gap > 0)) { gap = 3; }
		this.style.gap = gap + 'px';
		jawnosSalonApply(this, '.gallery_tile', 170, 0);
	});
}

function galleryRenderGrid(target) {
	var items = target.state.items || [];
	var groups = galleryTimeGroups(items);
	var html = '';
	groups.forEach(function(group) {
		html += '<div class="gallery_time_group"><div class="gallery_day">' + galleryEscape(group.label) + '</div><div class="gallery_wall">';
		for (var i = group.from; i < group.to; i++) {
			var item = items[i];
			var day = galleryDay(item.sort_time || item.server_time);
			html += '<div class="gallery_tile" data-index="' + i + '" data-ar="' + galleryItemRatio(item) + '" title="' + galleryEscape(day + ' · ' + item.name) + '">'
				+ '<img class="gallery_lazy" src="' + galleryPlaceholder + '" data-src="' + galleryEscape(item.thumb) + '" alt="' + galleryEscape(item.name) + '">'
				+ (item.type == 'video' ? '<span class="gallery_tile_badge">' + jawnosT('Video') + '</span>' : '')
				+ '</div>';
		}
		html += '</div></div>';
	});
	var grid = target.root.find('#gallery_grid');
	grid.html(html);
	// a thumbnail that arrives at its real shape re-packs the wall; the
	// server's own facts (info.width/height) already sized the rest
	grid.find('img.gallery_lazy').off('load.galleryar error.galleryar').on('load.galleryar', function() {
		var w = this.naturalWidth, h = this.naturalHeight;
		if (!(w > 1 && h > 1)) {
			if (this.complete && w < 1 && h < 1) { $(this).closest('.gallery_tile').addClass('gallery_tile_missing'); }
			return;
		}
		var tile = $(this).closest('.gallery_tile');
		tile.removeClass('gallery_tile_missing');
		var ar = String(Math.round((w / h) * 1000) / 1000);
		if (tile.attr('data-ar') === ar) { return; }
		tile.attr('data-ar', ar);
		var st = target.state;
		if (!st.arTimer) {
			st.arTimer = setTimeout(function() {
				st.arTimer = null;
				var t = galleryResolve(target.win);
				if (t) { galleryJustify(t); }
			}, 60);
		}
	}).on('error.galleryar', function() {
		$(this).closest('.gallery_tile').addClass('gallery_tile_missing');
	});
	galleryJustify(target);
}

// ---- viewer -----------------------------------------------------------------

function galleryOpenViewer(index, node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	var st = target.state, root = target.root;
	if (!st.items.length) { return; }
	if (index < 0) { index = st.items.length - 1; }
	if (index >= st.items.length) { index = 0; }
	st.viewerIndex = index;
	image_number = index; // legacy bridge for the appointment editor's viewer
	var item = st.items[index];
	var stage = root.find('#gallery_viewer_stage');
	if (item.type == 'video') {
		stage.html('<video src="' + galleryEscape(item.file) + '" controls autoplay loop playsinline></video>');
	}
	else {
		stage.html('<img src="' + galleryEscape(item.file) + '" alt="">');
	}
	root.find('#gallery_viewer_label').text((item.label || item.app) + ' · ' + galleryDay(item.sort_time || item.server_time) + ' · ' + item.name);
	root.find('.gallery_delete').removeClass('armed').text(jawnosT('Delete'));
	root.find('.gallery_main').removeClass('armed').text(jawnosT('Set as main image'));
	// Fetch home is the archive's way back: it only means anything for a photo
	// that lives on another machine. A local photo hid nothing to fetch.
	root.find('.gallery_fetch').toggle(!!item.remote_uuid);
	root.find('#gallery_viewer').show();
	// measured after it is shown: a hidden element reports a zero rect, which
	// would pad the buttons by the whole taskbar every time
	galleryViewerPad(target.win);
	root.find('#gallery_body').css('overflow', 'hidden');
	galleryFullscreenLabel(target.win);
}

// The manager's taskbar is fixed over the page, so a window that reaches the top
// of the screen puts the viewer's buttons underneath it. Push them down by
// whatever overlap there actually is - none, for a window already below it.
// The full-screen class goes on the gallery; the browser layer it lives in is
// raised with it, because the taskbar is a sibling layer above #browser.
function galleryFullscreenHost(node) {
	var target = galleryResolve(node);
	return target ? target.root : $();
}

function galleryIsFullscreen(node) {
	var target = galleryResolve(node);
	return target ? target.root.hasClass('gallery_fullscreen') : false;
}

// The browser layer rises while any Gallery window is full screen; leaving one
// must not drop it while another still needs it.
function galleryFullscreenHostSync() {
	var any = false;
	$('.wind[app="gallery"]').each(function() {
		if ($(this).find('#gallery').hasClass('gallery_fullscreen')) { any = true; }
	});
	$('#browser').toggleClass('gallery_fullscreen_host', any);
}

function galleryFullscreenToggle(node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	var on = !target.root.hasClass('gallery_fullscreen');
	target.root.toggleClass('gallery_fullscreen', on);
	target.win.toggleClass('gallery_fullscreen_window', on);
	galleryFullscreenHostSync();
	galleryViewerPad(target.win);
	galleryFullscreenLabel(target.win);
}

function galleryFullscreenLabel(node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	var on = target.root.hasClass('gallery_fullscreen');
	target.root.find('#gallery_viewer_full').text(on ? '⤡' : '⤢').attr('hint', on ? 'Leave full screen' : 'Full screen');
}

function galleryViewerPad(node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	var viewer = target.root.find('#gallery_viewer')[0];
	if (!viewer) { return; }
	if (target.root.hasClass('gallery_fullscreen')) {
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
	var navbar = target.win.find('.top_navbar').first();
	if (navbar.length && navbar.is(':visible')) { bottom = Math.max(bottom, navbar[0].getBoundingClientRect().bottom); }
	var pad = Math.max(6, Math.ceil(bottom - top) + 6);
	viewer.style.setProperty('--gallery_viewer_pad', pad + 'px');
}

function galleryCloseViewer(node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	target.state.viewerIndex = -1;
	target.root.find('#gallery_viewer_stage').empty();
	target.root.removeClass('gallery_fullscreen');
	target.win.removeClass('gallery_fullscreen_window');
	galleryFullscreenHostSync();
	target.root.find('#gallery_viewer').hide();
	target.root.find('#gallery_body').css('overflow-y', 'auto');
}

function galleryViewerStep(direction, node) {
	var target = galleryResolve(node);
	if (!target || target.state.viewerIndex < 0) { return; }
	galleryOpenViewer(target.state.viewerIndex + direction, target.win);
}

function galleryImageDisplayer() {
	var target = galleryResolve();
	if (target && target.state.viewerIndex >= 0) { galleryOpenViewer(image_number, target.win); }
}

function imageDiscover() {
	var target = galleryResolve();
	if (target) { galleryOpenViewer(image_number, target.win); }
}

// ---- actions ----------------------------------------------------------------

function galleryCurrent(node) {
	var target = galleryResolve(node);
	if (!target) { return null; }
	return target.state.items[target.state.viewerIndex] || null;
}

$(document).on('click', '.gallery_info', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var item = galleryCurrent(this);
	if (!item) { return; }
	var anchor = target.root.find('#gallery_info_anchor');
	anchor.attr({ file: item.f, app: item.app, app_uuid: item.app_uuid, file_uuid: item.uuid });
	anchor.trigger('click');
});

$(document).on('click', '.gallery_main', function() {
	var item = galleryCurrent(this);
	if (!item) { return; }
	var button = $(this);
	settingSetter({ app: item.app, setting: 'main_image', value: item.f });
	button.text(jawnosT('Main image set'));
	setTimeout(function() { button.text(jawnosT('Set as main image')); }, 1600);
});

$(document).on('click', '.gallery_fetch', function() {
	var item = galleryCurrent(this);
	if (!item || !item.remote_uuid || !item.f) { return; }
	$.post('/manager/folders/archive/fetch', { path: item.f, remote_uuid: item.remote_uuid });
	var button = $(this);
	button.text(jawnosT('Fetching…'));
	setTimeout(function() { button.text(jawnosT('Fetch home')); }, 1600);
});

$(document).on('click', '.gallery_delete', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var item = galleryCurrent(this);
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
			var st = target.state;
			var index = st.viewerIndex;
			st.items.splice(index, 1);
			images = st.items;
			st.total = Math.max(0, st.total - 1);
			st.offset = st.items.length;
			galleryCloseViewer(target.win);
			galleryRender(target);
			button.prop('disabled', false).text(jawnosT('Delete'));
		},
		error: function() {
			button.prop('disabled', false).text(jawnosT('Delete'));
		}
	});
});

$(document).on('click', '#gallery_viewer_close', function() { galleryCloseViewer(this); });
$(document).on('click', '#gallery_viewer_full', function() { galleryFullscreenToggle(this); });
$(window).on('resize', function() {
	$('.wind[app="gallery"]').each(function() {
		var target = galleryResolve(this);
		if (!target) { return; }
		galleryJustify(target);
		if (target.root.find('#gallery_viewer').is(':visible')) { galleryViewerPad(this); }
	});
});
$(document).on('click', '#gallery_viewer_prev', function() { galleryViewerStep(-1, this); });
$(document).on('click', '#gallery_viewer_next', function() { galleryViewerStep(1, this); });

// The viewer that a document-wide key belongs to: the one under the focused
// element, else the last Gallery window in the page with an open viewer.
function galleryActiveViewer() {
	var active = $(document.activeElement || []);
	if (active.length) {
		var focused = galleryResolve(active);
		if (focused && focused.root.find('#gallery_viewer').is(':visible')) { return focused; }
	}
	var best = null;
	$('.wind[app="gallery"]').each(function() {
		var target = galleryResolve(this);
		if (target && target.root.find('#gallery_viewer').is(':visible')) { best = target; }
	});
	return best;
}

$(document).on('keydown', function(e) {
	var target = galleryActiveViewer();
	if (!target) { return; }
	if (e.keyCode == 27) { galleryCloseViewer(target.win); }
	if (e.keyCode == 37) { galleryViewerStep(-1, target.win); }
	if (e.keyCode == 39) { galleryViewerStep(1, target.win); }
});

// A trackpad swipe arrives as a horizontal wheel. Step once per gesture rather
// than once per event, and only when the motion is mostly sideways. The gesture
// accumulators live on the state slot so a swipe in one window cannot step the
// other window's viewer.
$(document).on('wheel', '#gallery_viewer_stage', function(e) {
	var target = galleryResolve(this);
	if (!target) { return; }
	var ev = e.originalEvent || e;
	var dx = ev.deltaX || 0;
	var dy = ev.deltaY || 0;
	if (Math.abs(dx) <= Math.abs(dy)) { return; }
	e.preventDefault();
	var st = target.state;
	var now = Date.now();
	if (now - st.wheelAt < 400) { return; }
	st.wheelAcc += dx;
	if (Math.abs(st.wheelAcc) < 60) { return; }
	galleryViewerStep(st.wheelAcc > 0 ? 1 : -1, target.win);
	st.wheelAcc = 0;
	st.wheelAt = now;
});
$(document).on('touchstart', '#gallery_viewer_stage', function(e) {
	var target = galleryResolve(this);
	if (!target) { return; }
	var touch = e.originalEvent && e.originalEvent.touches ? e.originalEvent.touches[0] : null;
	target.state.touchStart = touch ? touch.clientX : null;
});
$(document).on('touchend', '#gallery_viewer_stage', function(e) {
	var target = galleryResolve(this);
	if (!target || target.state.touchStart === null) { return; }
	var st = target.state;
	var touch = e.originalEvent && e.originalEvent.changedTouches ? e.originalEvent.changedTouches[0] : null;
	var end = touch ? touch.clientX : st.touchStart;
	var dx = end - st.touchStart;
	st.touchStart = null;
	if (Math.abs(dx) > 50) { galleryViewerStep(dx > 0 ? -1 : 1, target.win); }
});

// ---- navigation -------------------------------------------------------------

$(document).on('click', '#gallery_home_tab', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var st = target.state;
	st.view = 'albums';
	st.app = '';
	st.files = null;
	st.targetUuid = '';
	st.targetFile = '';
	// refetch: the album list in the last response was narrowed to the album
	// that was open, so rendering it again would show only that one
	galleryFetch(true, target.win);
	target.root.find('#gallery_body').scrollTop(0);
});

$(document).on('click', '#gallery_all_tab', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var st = target.state;
	st.view = 'grid';
	st.app = '';
	st.files = null;
	st.targetUuid = '';
	st.targetFile = '';
	galleryFetch(true, target.win);
	target.root.find('#gallery_body').scrollTop(0);
});

// The gear opens the gallery's own configuration: Archives and Order. Both are
// stored on this machine, so a reopened gallery keeps them.
$(document).on('click', '#gallery_configuration_toggle', function() {
	var target = galleryResolve(this);
	if (target) { target.root.find('#gallery_configuration').toggle(); }
});
$(document).on('click', '#gallery_configuration_close', function() {
	var target = galleryResolve(this);
	if (target) { target.root.find('#gallery_configuration').hide(); }
});

$(document).on('change', '#gallery_sort_select', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	target.state.sort = $(this).val() == 'asc' ? 'asc' : 'desc';
	$.ajax({
		url: '/manager/gallery/sort',
		type: 'POST',
		data: { sort: target.state.sort, timestamp: Date.now() }
	});
	target.state.files = null;
	galleryFetch(true, target.win);
});

// Archives includes what the drive holds for photos whose local copy is gone.
// The choice is stored on this machine (like Music's Archives), so a reopened
// gallery keeps it; the next fetch redraws with or without the archived rows.
$(document).on('click', '#gallery_archive', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var st = target.state;
	var status = st.archive == 'off' ? 'on' : 'off';
	$.ajax({
		url: '/manager/gallery/archive_toggle',
		type: 'POST',
		data: { status: status, timestamp: Date.now() },
		success: function(response) {
			st.archive = ('' + response).replace(/\s+/g, '') == 'off' ? 'off' : 'on';
			target.root.attr('archive', st.archive);
			galleryApplyChrome(target);
			st.files = null;
			galleryFetch(true, target.win);
		}
	});
});

$(document).on('input', '#gallery_search', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var st = target.state;
	st.search = $(this).val();
	st.app = '';
	st.view = 'grid';
	st.files = null;
	st.targetUuid = '';
	st.targetFile = '';
	clearTimeout(st.searchTimer);
	st.searchTimer = setTimeout(function() { galleryFetch(true, target.win); }, 300);
});

$(document).on('keyup', '#gallery_search', function(e) {
	if (e.keyCode != 13) { return; }
	var target = galleryResolve(this);
	if (!target) { return; }
	clearTimeout(target.state.searchTimer);
	galleryFetch(true, target.win);
});

$(document).on('click', '.gallery_album_card', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var st = target.state;
	st.app = $(this).attr('data-app') || '';
	st.view = 'grid';
	st.files = null;
	st.targetUuid = '';
	st.targetFile = '';
	galleryFetch(true, target.win);
	target.root.find('#gallery_body').scrollTop(0);
});

$(document).on('click', '.gallery_tile', function() {
	var index = parseInt($(this).attr('data-index'), 10);
	if (!isNaN(index)) { galleryOpenViewer(index, this); }
});

$(document).on('click', '.gallery_lock', function() {
	var target = galleryResolve(this);
	if (!target) { return; }
	var root = target.root;
	// One button, two directions: shut, it asks for the print; open, it closes
	// the album that was unlocked and refetches without the token.
	if (root.attr('unlock')) {
		galleryUnlockRemember('');
		root.attr('unlock', '');
		target.state.unlock = '';
		root.find('#gallery_lock').hide();
		// the grant is dropped server-side for this screen before the refetch,
		// so a reopened gallery cannot pick the old token up again
		if (typeof jawnosMediaLockApp === 'function') {
			jawnosMediaLockApp('gallery', function () { galleryFetch(true, target.win); });
		}
		else { galleryFetch(true, target.win); }
		return;
	}
	root.find('#gallery_lock').show();
	if (typeof padlockAskPhone === 'function') { padlockAskPhone('gallery'); }
});

$(document).on('click', '#gallery_lock_close', function() {
	var target = galleryResolve(this);
	if (target) { target.root.find('#gallery_lock').hide(); }
});

// more tiles as the grid nears the bottom of its own scroll box
function galleryScrollCheck(node) {
	var target = galleryResolve(node);
	if (!target) { return; }
	var st = target.state;
	if (st.view != 'grid' || st.loading) { return; }
	var body = target.root.find('#gallery_body')[0];
	if (!body) { return; }
	if (body.scrollTop + body.clientHeight >= body.scrollHeight - 400) {
		if (st.items.length < st.total) { galleryFetch(false, target.win); }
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
// leaves the app. The handler gets no element, so it uses the window in focus.
function galleryBack() {
	var target = galleryResolve();
	if (!target) { return false; }
	if (target.root.find('#gallery_viewer').is(':visible')) { galleryCloseViewer(target.win); return true; }
	if (target.state.view == 'grid') {
		target.root.find('#gallery_home_tab').trigger('click');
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

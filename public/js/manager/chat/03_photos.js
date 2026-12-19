// ---- conversation photos ----------------------------------------------------
// A picture in a Chat bubble opens over the whole app window, like the Gallery
// viewer. It pages through the photos in this conversation only, in the order
// they appear. Touch and a trackpad's horizontal wheel swipe between them, the
// side buttons do the same for a mouse, and L/R (or the arrow keys) page from
// the keyboard while Escape closes.

function chatPhotoViewer(win) {
	return mailQuery(win, '.chat_photo_viewer');
}

function chatPhotoShow(win, index) {
	var viewer = chatPhotoViewer(win);
	if (!viewer.length) { return; }
	var photos = viewer.data('photos') || [];
	if (!photos.length) { return; }
	if (index < 0) { index = photos.length - 1; }
	if (index >= photos.length) { index = 0; }
	viewer.data('index', index);
	var photo = photos[index];
	viewer.find('.chat_photo_image').attr('src', photo.src || '').attr('alt', photo.name || '');
	var label = (index + 1) + ' / ' + photos.length;
	if (photo.name) { label += ' \u00b7 ' + photo.name; }
	viewer.find('.chat_photo_label').text(label);
	viewer.find('.chat_photo_prev, .chat_photo_next').prop('disabled', photos.length < 2);
}

function chatPhotoOpen(img) {
	var win = mailWindowFor(img);
	if (!win.length) { return; }
	var viewer = chatPhotoViewer(win);
	if (!viewer.length) { return; }
	var imgs = mailQuery(win, '.chat_messages .chat_photo').get();
	var photos = [], index = -1;
	for (var i = 0; i < imgs.length; i++) {
		var full = $(imgs[i]).attr('data-photo-full') || $(imgs[i]).attr('src') || '';
		if (!full) { continue; }
		if (imgs[i] === img) { index = photos.length; }
		photos.push({
			src: full,
			name: $(imgs[i]).attr('data-photo-name') || $(imgs[i]).attr('hint') || ''
		});
	}
	if (index < 0 || !photos.length) { return; }
	viewer.data('photos', photos).data('opener', img);
	chatPhotoShow(win, index);
	viewer.css('display', 'flex');
	viewer.find('.chat_photo_close').trigger('focus');
}

function chatPhotoClose(node) {
	var win = mailWindowFor(node);
	var viewer = chatPhotoViewer(win);
	if (!viewer.length || !viewer.is(':visible')) { return; }
	var opener = viewer.data('opener');
	viewer.css('display', 'none');
	viewer.find('.chat_photo_image').attr('src', '').attr('alt', '');
	viewer.removeData('photos').removeData('index').removeData('opener')
		.removeData('wheelAt').removeData('wheelAcc')
		.removeData('touchStartX').removeData('touchStartY');
	if (opener && opener.focus) {
		try { opener.focus(); } catch (e) { }
	}
}

function chatPhotoStep(direction, node) {
	var win = mailWindowFor(node);
	var viewer = chatPhotoViewer(win);
	if (!viewer.length || !viewer.is(':visible')) { return; }
	var index = parseInt(viewer.data('index'), 10);
	if (isNaN(index)) { index = 0; }
	chatPhotoShow(win, index + direction);
}

function chatPhotoActiveWindow() {
	var active = $(document.activeElement || []);
	var win = active.length ? mailWindowFor(active) : $();
	if (win.length && win.attr('app') === 'chat') {
		var here = chatPhotoViewer(win);
		if (here.length && here.is(':visible')) { return win; }
	}
	var best = $();
	$('.wind[app="chat"]').each(function () {
		var viewer = chatPhotoViewer(this);
		if (viewer.length && viewer.is(':visible')) { best = $(this); }
	});
	return best;
}

$(document).on('click', '.chat_messages .chat_photo', function (e) {
	e.preventDefault();
	e.stopPropagation();
	chatPhotoOpen(this);
});
$(document).on('click', '.chat_photo_close', function (e) {
	e.preventDefault();
	e.stopPropagation();
	chatPhotoClose(this);
});
$(document).on('click', '.chat_photo_prev', function (e) {
	e.preventDefault();
	e.stopPropagation();
	chatPhotoStep(-1, this);
});
$(document).on('click', '.chat_photo_next', function (e) {
	e.preventDefault();
	e.stopPropagation();
	chatPhotoStep(1, this);
});
$(document).on('click', '.chat_photo_stage', function (e) {
	if (e.target === this) {
		e.preventDefault();
		chatPhotoClose(this);
	}
});

$(document).on('keydown', function (e) {
	var win = chatPhotoActiveWindow();
	if (!win.length) { return; }
	var target = $(e.target || []);
	if (target.is('input, textarea, select') || target.is('[contenteditable="true"]')) { return; }
	var key = (e.key || '').toLowerCase();
	if (key === 'escape' || key === 'esc' || e.keyCode === 27) {
		e.preventDefault();
		chatPhotoClose(win);
		return;
	}
	if (key === 'arrowleft' || key === 'l' || e.keyCode === 37 || e.keyCode === 76) {
		e.preventDefault();
		chatPhotoStep(-1, win);
		return;
	}
	if (key === 'arrowright' || key === 'r' || e.keyCode === 39 || e.keyCode === 82) {
		e.preventDefault();
		chatPhotoStep(1, win);
		return;
	}
});

// A trackpad swipe is a horizontal wheel; accept one step per gesture instead
// of one per event, and only when the motion is mostly sideways.
$(document).on('wheel', '.chat_photo_stage', function (e) {
	var win = mailWindowFor(this);
	var viewer = chatPhotoViewer(win);
	if (!viewer.length) { return; }
	var ev = e.originalEvent || e;
	var dx = ev.deltaX || 0;
	var dy = ev.deltaY || 0;
	if (Math.abs(dx) <= Math.abs(dy)) { return; }
	e.preventDefault();
	var now = Date.now();
	if (now - (viewer.data('wheelAt') || 0) < 400) { return; }
	var acc = (viewer.data('wheelAcc') || 0) + dx;
	if (Math.abs(acc) < 60) {
		viewer.data('wheelAcc', acc);
		return;
	}
	chatPhotoStep(acc > 0 ? 1 : -1, this);
	viewer.data('wheelAcc', 0).data('wheelAt', now);
});

$(document).on('touchstart', '.chat_photo_stage', function (e) {
	var win = mailWindowFor(this);
	var viewer = chatPhotoViewer(win);
	if (!viewer.length) { return; }
	var touch = e.originalEvent && e.originalEvent.touches ? e.originalEvent.touches[0] : null;
	if (!touch) { return; }
	viewer.data('touchStartX', touch.clientX).data('touchStartY', touch.clientY);
});
$(document).on('touchend', '.chat_photo_stage', function (e) {
	var win = mailWindowFor(this);
	var viewer = chatPhotoViewer(win);
	if (!viewer.length) { return; }
	var sx = viewer.data('touchStartX');
	var sy = viewer.data('touchStartY');
	viewer.removeData('touchStartX').removeData('touchStartY');
	if (sx === undefined || sx === null) { return; }
	var touch = e.originalEvent && e.originalEvent.changedTouches ? e.originalEvent.changedTouches[0] : null;
	var ex = touch ? touch.clientX : sx;
	var ey = touch ? touch.clientY : sy;
	var dx = ex - sx;
	var dy = ey - (sy || ey);
	if (Math.abs(dx) > 50 && Math.abs(dx) > Math.abs(dy)) {
		chatPhotoStep(dx > 0 ? -1 : 1, this);
	}
});

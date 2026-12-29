/* The magazine surface.
 *
 * An article is a writing surface, not a rack of placeholders: the body is one
 * contenteditable column whose direct children are its blocks, and anything a
 * person drops on it is read for what it is (a picture, a track, a video, a
 * link, text) instead of being declared beforehand.
 *
 * The surface belongs to one window. Its selected block, the block the grip is
 * dragging, the dirty flag and the article it is editing are kept under that
 * window's id; every query is scoped to the window. The article itself is a
 * server record: two windows may show the same article and share its stored
 * content, but each keeps its own block, caret and selection. */

$(document).on('click', '#editor_toggle', function() {
	editorMaker(undefined, $(this).closest('.wind'));
});

// per-window state, keyed by the `.wind` id
var editorStates = {};
// the global document listeners and delegated handlers are bound once
var editor_document_bound = 0;
// a media element a drag started from (a canvas has no pixels in the payload)
var editor_dragged_node = null;

function editorWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function editorSelect(win, selector) {
	var w = editorWind(win);
	return w.length ? w.find(selector) : $();
}

function editorFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="editor"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="editor"]').last();
}

function editorWindowOr(el) {
	var w = editorWind(el);
	return w.length ? w : editorFrontWindow();
}

// A restore pass calls editorInit() with no element, right after it appended the
// window; prefer an editor window that has not been initialised yet, then the
// one in front.
function editorResolveWindow(el) {
	var w = editorWind(el);
	if (w.length) { return w; }
	var unready = $('.wind[app="editor"]').filter(function() {
		return $(this).find('.editor_surface').length > 0 && !$(this).data('editor_init');
	});
	if (unready.length) { return unready.last(); }
	return editorFrontWindow();
}

function editorState(win) {
	var w = editorWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!editorStates[id]) {
		var stored = null;
		try { stored = localStorage.getItem('article_uuid_' + id); } catch (e) { stored = null; }
		if (stored === null && $('.wind[app="editor"]').length < 2) {
			try { stored = localStorage.getItem('article_uuid'); } catch (e) { stored = null; }
		}
		editorStates[id] = {
			id: id,
			selected: null,
			gripBlock: null,
			dragBlock: null,
			dirty: 0,
			closeArmed: 0,
			article: stored
		};
	}
	return editorStates[id];
}

function editorStateFor(win) {
	var w = editorWindowOr(win);
	return editorState(w) || {
		id: '', selected: null, gripBlock: null, dragBlock: null,
		dirty: 0, closeArmed: 0, article: null
	};
}

function editorArticleSet(win, uuid) {
	var st = editorStateFor(win);
	st.article = uuid;
	try {
		if (st.id) { localStorage.setItem('article_uuid_' + st.id, uuid); }
		// one window keeps the old shared key, so a single-window open still
		// starts on the article it left
		if ($('.wind[app="editor"]').length < 2) { localStorage.setItem('article_uuid', uuid); }
	}
	catch (e) { /* remembering the article is a nicety */ }
}

// The window a server response was rendered into. Its `.wind` id is unique.
function editorResponseWindow(response) {
	var html = (response && typeof response === 'object' && response.html) ? response.html : response;
	var id = '';
	try {
		var template = document.createElement('template');
		template.innerHTML = String(html || '');
		var kids = template.content.children;
		for (var i = 0; i < kids.length; i++) {
			if (kids[i].classList && kids[i].classList.contains('wind')) {
				id = kids[i].getAttribute('id') || '';
				break;
			}
		}
	}
	catch (e) { id = ''; }
	var found = id ? document.getElementById(id) : null;
	return found ? $(found) : $();
}

// Ctrl+S is one shared shortcut and its source is pinned to `#editor_save`, so
// exactly one editor window owns that id at a time: the window most recently
// opened or pressed. `$('#editor_save')` then names the window in front.
function editorClaimSave(win) {
	var w = editorWind(win);
	var save = w.find('.editor_save_button');
	if (!save.length) { return; }
	$('.editor_save_button').not(save).each(function() {
		if (this.id === 'editor_save') { this.removeAttribute('id'); }
	});
	if (!save.attr('id')) { save.attr('id', 'editor_save'); }
}

function editorT(key, fallback) {
	return (typeof jawnosT === 'function') ? jawnosT(key) : fallback;
}

// Ctrl+S takes the same path as the Save button: the article is written and the
// list kept in step.
function editorSaveShortcut() {
	$('#editor_save').trigger('click');
}

function editorMaker(source, win) {
	var url = '/manager/editor';
	var w = editorWind(win);
	var st = w.length ? editorState(w) : null;
	// a fresh profile has no scope yet; the route defaults it too, but send a
	// value so the first open does not depend on the server's fallback
	var scope = localStorage.getItem('scope') || 'day';
	var timestamp = Date.now();
	var article = st ? st.article : null;
	if (article === null || typeof article === 'undefined') {
		try { article = localStorage.getItem('article_uuid'); } catch (e) { article = null; }
	}
	$.ajax({
		url: url,
		type: 'GET',
		data: { window_maker: 'yes', timestamp: timestamp, scope: scope, article_uuid: article },
		success: function(response) {
			windowMaker(response, null, w.length ? w : null);
			var target = editorResponseWindow(response);
			if (!target.length) { target = w; }
			if (!target.length) { target = editorFrontWindow(); }
			editorInit(source, target);
		},
		error: function (response) {}
	});
}

function editorInit(source, win) {
	var w = editorResolveWindow(win);
	if (!w.length) { return; }
	w.data('editor_init', 1);
	editorClaimSave(w);
	var st = editorState(w);
	var area = editorSelect(w, '.editor_content_area')[0];
	var stored = editorSelect(w, '.editor_stored_content')[0];
	if (area) {
		// stored markup is carried as text in a hidden node, never as live DOM:
		// a synced row cannot run anything before it has been through the
		// server's allowlist
		area.innerHTML = (source == 'new' || !stored) ? '' : (stored.textContent || '');
		editorTidy(area);
		editorAiRefresh(area);
	}
	editor_bound_once(w);
	editorFitWindow(w);
	if (st) { st.dirty = 0; }
	// the article looks like itself while it is being written
	var text_colour = editorSelect(w, '.editor_text_colour')[0];
	var background_colour = editorSelect(w, '.editor_background_colour')[0];
	if (area && text_colour && text_colour.value) { area.style.color = text_colour.value; }
	if (area && background_colour && background_colour.value) { area.style.backgroundColor = background_colour.value; }
	// a save reloads the window; carry the confirmation across that reload
	if (editorSavedFlagTake(st)) {
		editorSaved(w);
	}
	else {
		editorSelect(w, '.editor_save_state').text('').removeClass('editor_save_dirty editor_save_saved');
	}
	editorEmptyState(w);
	if (source == 'new') {
		editorAddText(null, w);
	}
}

function editorSavedFlagTake(st) {
	if (!st) { return false; }
	try {
		var key = st.id ? ('editor_saved_' + st.id) : '';
		if (key && localStorage.getItem(key) === '1') {
			localStorage.removeItem(key);
			return true;
		}
		if ($('.wind[app="editor"]').length < 2 && localStorage.getItem('editor_saved') === '1') {
			localStorage.removeItem('editor_saved');
			return true;
		}
	}
	catch (e) { /* a browser that cannot remember simply shows no flash */ }
	return false;
}

// A 780x399 window was saved for this app on some machines, which leaves a
// column of writing three lines tall. The first open after this change gives the
// editor the room to be a page, sized to the screen it is on, and then leaves the
// window alone: a person's own resize is kept from the next open onward.
function editorFitWindow(win) {
	if (localStorage.getItem('editor_window_fitted') === '1') { return; }
	var w = editorWind(win);
	var wind = w[0];
	if (!wind) { return; }
	localStorage.setItem('editor_window_fitted', '1');
	var view_w = window.innerWidth || document.documentElement.clientWidth || 0;
	var view_h = window.innerHeight || document.documentElement.clientHeight || 0;
	if (!view_w || !view_h) { return; }
	var box = wind.getBoundingClientRect();
	var want_w = Math.min(1180, Math.round(view_w * 0.92));
	var want_h = Math.min(840, Math.round(view_h * 0.84));
	if (box.width >= want_w && box.height >= want_h) { return; }
	var width = Math.max(Math.round(box.width), want_w);
	var height = Math.max(Math.round(box.height), want_h);
	var left = Math.max(0, Math.min(Math.round(box.left), view_w - width));
	var top = Math.max(0, Math.min(Math.round(box.top), view_h - height));
	w.css({ width: width + 'px', height: height + 'px', left: left + 'px', top: top + 'px' });
}

// ---------------------------------------------------------------- block model

function editorArea(win) {
	var w = editorWind(win);
	return w.length ? (w.find('.editor_content_area')[0] || null) : null;
}

// The block a node belongs to: the direct child of the writing surface. A bare
// text node (what the caret makes when someone types on an empty page) is
// wrapped in a paragraph first, so a block is always an element.
function editorBlockOf(node, win) {
	var w = editorWind(win);
	if (!w.length) { w = editorWind(node); }
	var area = w.length ? (w.find('.editor_content_area')[0] || null) : null;
	if (!area) { return null; }
	while (node && node !== area && node.parentNode !== area) {
		node = node.parentNode;
	}
	if (!node || node === area || node.parentNode !== area) { return null; }
	if (node.nodeType === 3) {
		var p = document.createElement('p');
		node.parentNode.insertBefore(p, node);
		p.appendChild(node);
		return p;
	}
	return node;
}

function editorBlocks(win) {
	var area = editorArea(win);
	if (!area) { return []; }
	var out = [];
	for (var i = 0; i < area.children.length; i++) { out.push(area.children[i]); }
	return out;
}

// Old articles carry the grapple's classes and a type attribute that the old
// adders wrote. They mean nothing now and would leave stale state in the HTML.
function editorTidy(area) {
	if (!area) { return; }
	var nodes = area.querySelectorAll('*');
	for (var i = 0; i < nodes.length; i++) {
		nodes[i].classList.remove('grapple_active');
		nodes[i].classList.remove('grapple_inactive');
		nodes[i].removeAttribute('type');
	}
	// a bare text node between blocks becomes a paragraph of its own
	var walker = document.createTreeWalker(area, NodeFilter.SHOW_TEXT, null, false);
	var strays = [];
	while (walker.nextNode()) {
		var text = walker.currentNode;
		if (text.parentNode === area && text.nodeValue.trim().length) { strays.push(text); }
	}
	strays.forEach(function(text) {
		var p = document.createElement('p');
		p.textContent = text.nodeValue;
		area.replaceChild(p, text);
	});
	editorEmptyState(area);
}

function editorEmptyState(win) {
	var w = editorWind(win);
	var area = w.length ? (w.find('.editor_content_area')[0] || null) : null;
	if (!area) { return; }
	var has = false;
	for (var i = 0; i < area.children.length; i++) {
		var child = area.children[i];
		if (child.tagName === 'BR') { continue; }
		if (child.tagName === 'HR' || child.textContent.trim().length || child.querySelector('img,video,audio')) { has = true; break; }
	}
	area.classList.toggle('editor_is_empty', !has);
}

// ---------------------------------------------------------------- insertion

// A collapsed range where the pointer is, for a drop or a click inside the page.
function editorRangeAt(x, y, win) {
	var w = editorWindowOr(win);
	var area = w.length ? (w.find('.editor_content_area')[0] || null) : null;
	var range = null;
	if (typeof x !== 'number' || typeof y !== 'number') {
		// a paste has no pointer: it lands where the caret is
		var sel = window.getSelection();
		if (sel && sel.rangeCount) { range = sel.getRangeAt(0); }
	}
	else if (document.caretRangeFromPoint) {
		range = document.caretRangeFromPoint(x, y);
	}
	else if (document.caretPositionFromPoint) {
		var pos = document.caretPositionFromPoint(x, y);
		if (pos) {
			range = document.createRange();
			range.setStart(pos.offsetNode, pos.offset);
			range.collapse(true);
		}
	}
	if (range && area && area.contains(range.startContainer)) { return range; }
	return null;
}

// Where a new block goes: before or after the block under the pointer, or at
// the end when the pointer is past the last block.
function editorInsertPoint(x, y, win) {
	var range = editorRangeAt(x, y, win);
	var block = range ? editorBlockOf(range.startContainer, win) : null;
	if (!block) { return { block: null, after: true }; }
	var box = block.getBoundingClientRect();
	return { block: block, after: (y > box.top + box.height / 2) };
}

function editorInsert(node, at, win) {
	var w = editorWind(win);
	if (!w.length && at && at.block) { w = editorWind(at.block); }
	var area = w.length ? (w.find('.editor_content_area')[0] || null) : null;
	if (!area) { return node; }
	if (at && at.block && at.block.parentNode === area) {
		area.insertBefore(node, at.after ? at.block.nextSibling : at.block);
	}
	else {
		area.appendChild(node);
	}
	editorEmptyState(w);
	return node;
}

// Put the caret in a block so typing continues where the new block was made.
function editorFocusBlock(block) {
	if (!block) { return; }
	block.focus();
	var range = document.createRange();
	range.selectNodeContents(block);
	range.collapse(false);
	var sel = window.getSelection();
	sel.removeAllRanges();
	sel.addRange(range);
}

function editorAddText(at, win) {
	var w = editorWindowOr(win);
	var st = editorState(w);
	var area = w.length ? (w.find('.editor_content_area')[0] || null) : null;
	if (!area) { return null; }
	var p = document.createElement('p');
	p.appendChild(document.createElement('br'));
	if (!at) { at = { block: st ? st.selected : null, after: true }; }
	editorInsert(p, at, w);
	editorDirty(w);
	editorFocusBlock(p);
	if (st) { st.selected = p; }
	return p;
}

function editorAddRule(at, win) {
	var w = editorWindowOr(win);
	var st = editorStateFor(w);
	var hr = document.createElement('hr');
	editorInsert(hr, at || { block: st.selected, after: true }, w);
	editorDirty(w);
	return hr;
}

// ---------------------------------------------------------------- block style

function editorSelectBlock(block, win) {
	var w = win ? editorWind(win) : editorWind(block);
	if (!w.length) { w = editorWindowOr(win); }
	var st = editorState(w);
	if (st) { st.selected = block; }
	editorSelect(w, '.editor_style_button').removeClass('editor_style_active');
	if (!block || !block.tagName) { return; }
	editorSelect(w, '.editor_style_button[data-block="' + block.tagName.toLowerCase() + '"]').addClass('editor_style_active');
}

function editorSetBlockStyle(tag, win) {
	var w = editorWindowOr(win);
	var st = editorStateFor(w);
	var area = w.length ? (w.find('.editor_content_area')[0] || null) : null;
	var block = st.selected;
	// nothing selected: style the block the caret is in
	if (!block || !area || block.parentNode !== area) {
		var sel = window.getSelection();
		if (sel.rangeCount) { block = editorBlockOf(sel.getRangeAt(0).startContainer, w); }
	}
	if (!block || !block.tagName || block.parentNode !== area) {
		// an empty article has nothing to restyle: make the block being asked for
		if (!editorBlocks(w).length) {
			block = editorAddText(null, w);
			if (block && tag !== 'p') { editorSetBlockStyle(tag, w); }
			return;
		}
		return;
	}
	if (block.tagName.toLowerCase() === tag) {
		editorSelectBlock(block, w);
		return;
	}
	var replacement = document.createElement(tag);
	replacement.innerHTML = block.innerHTML;
	block.parentNode.replaceChild(replacement, block);
	editorSelectBlock(replacement, w);
	editorDirty(w);
	editorEmptyState(w);
}

// ---------------------------------------------------------------- media

// Turn a dragged element into something an article can keep. A picture is
// embedded as data so the public homepage can show it without the vault; a
// track or a video keeps its source.
function editorNodeFromElement(el) {
	if (!el || !el.tagName) { return null; }
	var tag = el.tagName.toLowerCase();
	if (tag === 'img') {
		var src = el.getAttribute('src') || '';
		var embedded = editorEmbeddedImage(el);
		var img = document.createElement('img');
		img.className = 'editor_content_component';
		img.setAttribute('src', embedded || src);
		img.setAttribute('alt', el.getAttribute('alt') || '');
		return img;
	}
	if (tag === 'canvas') {
		var canvas = document.createElement('img');
		canvas.className = 'editor_content_component';
		try { canvas.setAttribute('src', el.toDataURL('image/png')); }
		catch (e) { return null; }
		return canvas;
	}
	if (tag === 'video' || tag === 'audio') {
		var media = document.createElement(tag);
		media.className = 'editor_content_component';
		media.setAttribute('src', el.getAttribute('src') || '');
		media.setAttribute('controls', 'controls');
		return media;
	}
	return null;
}

// A picture on another window may be a blob: URL that dies with that window, or
// a thumb that is not the picture. Drawing it through a canvas gives the article
// bytes of its own. A cross-origin picture taints the canvas; then the source is
// kept as it is.
function editorEmbeddedImage(img) {
	try {
		if (!img.complete || !img.naturalWidth) { return null; }
		var canvas = document.createElement('canvas');
		canvas.width = img.naturalWidth;
		canvas.height = img.naturalHeight;
		canvas.getContext('2d').drawImage(img, 0, 0);
		return canvas.toDataURL('image/png');
	}
	catch (e) { return null; }
}

var EDITOR_MEDIA_EXT = /\.(png|jpe?g|gif|webp|avif|bmp|heic|heif|svg|mp4|webm|mov|mkv|avi|mp3|wav|ogg|oga|m4a|flac|aac)(?:[?#]|$)/i;
var EDITOR_VIDEO_EXT = /\.(mp4|webm|mov|mkv|avi|m4v)(?:[?#]|$)/i;
var EDITOR_AUDIO_EXT = /\.(mp3|wav|ogg|oga|m4a|flac|aac|opus)(?:[?#]|$)/i;

// What a dropped URL is, read from the URL itself: no picker, no declared type.
function editorNodeFromUrl(url) {
	if (!url) { return null; }
	var clean = url.replace(/^["']|["']$/g, '');
	if (!EDITOR_MEDIA_EXT.test(clean)) {
		var link = document.createElement('a');
		link.className = 'editor_content_component';
		link.setAttribute('href', clean);
		link.textContent = clean;
		return link;
	}
	if (EDITOR_VIDEO_EXT.test(clean)) {
		var video = document.createElement('video');
		video.className = 'editor_content_component';
		video.setAttribute('src', clean);
		video.setAttribute('controls', 'controls');
		return video;
	}
	if (EDITOR_AUDIO_EXT.test(clean)) {
		var audio = document.createElement('audio');
		audio.className = 'editor_content_component';
		audio.setAttribute('src', clean);
		audio.setAttribute('controls', 'controls');
		return audio;
	}
	var img = document.createElement('img');
	img.className = 'editor_content_component';
	img.setAttribute('src', clean);
	img.setAttribute('alt', '');
	return img;
}

// A picture file from the desktop is shrunk and embedded, so an article stays
// one row the house can sync and the public homepage can draw. Everything else
// is uploaded and linked.
function editorImageFromFile(file, done) {
	var url = URL.createObjectURL(file);
	var image = new Image();
	image.onload = function() {
		var width = image.naturalWidth || 0;
		var height = image.naturalHeight || 0;
		var scale = (width > 1600) ? (1600 / width) : 1;
		var canvas = document.createElement('canvas');
		canvas.width = Math.max(1, Math.round(width * scale));
		canvas.height = Math.max(1, Math.round(height * scale));
		var context = canvas.getContext('2d');
		context.drawImage(image, 0, 0, canvas.width, canvas.height);
		var type = 'image/jpeg';
		// a picture with transparency stays PNG; a photograph does not need it
		try {
			var data = context.getImageData(0, 0, canvas.width, canvas.height).data;
			for (var i = 3; i < data.length; i += 4 * 17) {
				if (data[i] < 250) { type = 'image/png'; break; }
			}
		}
		catch (e) {}
		var data_url = '';
		try { data_url = canvas.toDataURL(type, 0.85); }
		catch (e) { data_url = ''; }
		URL.revokeObjectURL(url);
		if (!data_url) {
			var reader = new FileReader();
			reader.onload = function() { done(reader.result); };
			reader.readAsDataURL(file);
			return;
		}
		done(data_url);
	};
	image.onerror = function() {
		URL.revokeObjectURL(url);
		var reader = new FileReader();
		reader.onload = function() { done(reader.result); };
		reader.readAsDataURL(file);
	};
	image.src = url;
}

function editorUpload(file, done) {
	var form = new FormData();
	form.append('file', file, file.name || ('drop_' + Date.now()));
	form.append('app', 'editor');
	form.append('timestamp', Date.now());
	form.append('duration', '1000');
	$.ajax({
		url: '/manager/upload_file',
		type: 'POST',
		data: form,
		processData: false,
		contentType: false,
		success: function(response) {
			var out = response || {};
			try { out = (typeof out == 'string') ? JSON.parse(out) : out; } catch (e) {}
			done(out);
		},
		error: function() { done({}); }
	});
}

// A file that is not a picture: store it, then link the stored copy.
function editorNodeFromFile(file, at, win) {
	var w = editorWindowOr(win);
	var kind = (file.type || '').toLowerCase();
	if (kind.indexOf('image/') === 0) {
		editorImageFromFile(file, function(data_url) {
			if (!data_url) { return; }
			var img = document.createElement('img');
			img.className = 'editor_content_component';
			img.setAttribute('src', data_url);
			img.setAttribute('alt', file.name || '');
			editorInsert(img, at, w);
			editorDirty(w);
			editorAddText({ block: img, after: true }, w);
		});
		return;
	}
	editorUpload(file, function(response) {
		var stored = [];
		try { stored = JSON.parse(response.file || '[]') || []; } catch (e) {}
		var entry = stored[0] || {};
		var src = (response.urls && response.urls[0]) || entry.url || '';
		if (!src && entry.f && response.uuid) {
			src = '/manager/download_file?app=' + encodeURIComponent(response.app || 'editor')
				+ '&uuid=' + encodeURIComponent(response.uuid)
				+ '&timestamp=' + encodeURIComponent(response.timestamp || '')
				+ '&file=' + encodeURIComponent(entry.f);
		}
		if (!src) { return; }
		var node;
		if (kind.indexOf('video/') === 0) {
			node = document.createElement('video');
			node.setAttribute('controls', 'controls');
			node.setAttribute('src', src);
		}
		else if (kind.indexOf('audio/') === 0) {
			node = document.createElement('audio');
			node.setAttribute('controls', 'controls');
			node.setAttribute('src', src);
		}
		else {
			node = document.createElement('a');
			node.setAttribute('href', src);
			node.textContent = file.name || src;
		}
		node.className = 'editor_content_component';
		editorInsert(node, at, w);
		editorDirty(w);
		editorAddText({ block: node, after: true }, w);
	});
}

// The one way anything lands on the page.
function editorInsertTransfer(data, at, win) {
	var w = editorWindowOr(win);
	var st = editorStateFor(w);
	var handled = 0;
	// 1. the element the drag started from, if it was media
	if (editor_dragged_node) {
		var node = editorNodeFromElement(editor_dragged_node);
		if (node) {
			editorInsert(node, at, w);
			handled = 1;
		}
		editor_dragged_node = null;
	}
	// 2. real files, which is what a desktop drop carries
	if (!handled && data.files && data.files.length) {
		for (var i = 0; i < data.files.length; i++) {
			editorNodeFromFile(data.files[i], at, w);
		}
		handled = 1;
	}
	// 3. a piece of another page: its pictures, or its words
	if (!handled) {
		var html = data.getData ? data.getData('text/html') : '';
		if (html) {
			var template = document.createElement('template');
			template.innerHTML = html;
			var media = template.content.querySelectorAll('img,video,audio,canvas');
			for (var m = 0; m < media.length; m++) {
				var built = editorNodeFromElement(media[m]);
				if (built) {
					editorInsert(built, at, w);
					handled = 1;
				}
			}
		}
	}
	// 4. a URL, read for what it points at
	if (!handled) {
		var url = (data.getData ? (data.getData('text/uri-list') || '') : '');
		if (!url) { url = (data.getData ? data.getData('text/plain') : '') || ''; }
		if (url && /^(?:https?:|data:|)\/?\S+$/i.test(url.trim()) && url.trim().indexOf('\n') < 0) {
			var from_url = editorNodeFromUrl(url.trim());
			if (from_url) {
				editorInsert(from_url, at, w);
				handled = 1;
			}
		}
	}
	// 5. words, placed where they were let go
	if (!handled) {
		var text = (data.getData ? data.getData('text/plain') : '') || '';
		if (text) {
			var range = editorRangeAt(at.x, at.y, w);
			if (range) {
				range.deleteContents();
				range.insertNode(document.createTextNode(text));
			}
			else {
				var p = document.createElement('p');
				p.textContent = text;
				editorInsert(p, at, w);
			}
			handled = 1;
		}
	}
	if (handled) {
		editorDirty(w);
		editorEmptyState(w);
	}
	return handled;
}

// ---------------------------------------------------------------- AI block

// Does the house have a writing model for the AI block? The render stamps it on
// the surface (data-ai-model="ready"|"none"), so the block says so at once
// instead of failing on the first Run.
function editorAiModelReady(win) {
	var w = editorWind(win);
	var surface = w.length ? w.find('.editor_surface')[0] : (document.querySelector('.wind[app="editor"] .editor_surface') || null);
	if (!surface) { return true; }
	return surface.getAttribute('data-ai-model') !== 'none';
}

function editorAiModelNotice(win) {
	var w = editorWind(win);
	var surface = w.length ? w.find('.editor_surface')[0] : null;
	var notice = surface ? surface.getAttribute('data-ai-model-none') : '';
	return notice || editorT('AI Model not selected', 'AI Model not selected');
}

// An AI block is a prompt tag whose answer fills its own space. The saved
// markup holds only the tag, the prompt as plain text and the answer's
// paragraphs; the textarea and the Run button exist while a person is editing
// the prompt, never in the stored article (the allowlist would drop them).
function editorAiBlock(prompt) {
	var block = document.createElement('div');
	block.className = 'editor_ai_block';
	block.setAttribute('contenteditable', 'false');
	var head = document.createElement('div');
	head.className = 'editor_ai_head';
	var tag = document.createElement('span');
	tag.className = 'editor_ai_tag';
	tag.textContent = 'AI';
	head.appendChild(tag);
	var text = document.createElement('span');
	text.className = 'editor_ai_prompt_text';
	text.textContent = prompt || '';
	head.appendChild(text);
	var output = document.createElement('div');
	output.className = 'editor_ai_output';
	block.appendChild(head);
	block.appendChild(output);
	return block;
}

// A house with no writing model has nothing to answer with: the block says the
// one line the person can act on, and does not pretend a run is possible.
function editorAiNotice(block, win) {
	if (!block) { return; }
	var output = block.querySelector('.editor_ai_output');
	if (!output) { return; }
	output.textContent = '';
	var p = document.createElement('p');
	p.className = 'editor_ai_notice';
	p.textContent = editorAiModelNotice(win);
	output.appendChild(p);
	block.classList.add('editor_ai_no_model');
}

// The prompt is a plain-text span in the stored article; clicking it (or the
// tag) swaps in the field and the Run button so the prompt can be typed.
function editorAiEdit(block) {
	if (!block || block.querySelector('.editor_ai_prompt')) { return; }
	var head = block.querySelector('.editor_ai_head');
	if (!head) { return; }
	var text = head.querySelector('.editor_ai_prompt_text');
	var prompt = text ? (text.textContent || '') : '';
	if (text) { head.removeChild(text); }
	var field = document.createElement('textarea');
	field.className = 'editor_ai_prompt';
	field.setAttribute('rows', '2');
	field.setAttribute('placeholder', editorT('Type a prompt \u2014 the answer fills the space below', 'Type a prompt \u2014 the answer fills the space below'));
	field.value = prompt;
	head.appendChild(field);
	var run = document.createElement('button');
	run.type = 'button';
	run.className = 'editor_button editor_ai_run';
	run.textContent = editorT('Run', 'Run');
	head.appendChild(run);
	try { field.focus(); } catch (e) {}
}

// Put the field back to the stored shape: the prompt becomes plain text again
// so the saved article carries no form control and reopening is clean.
function editorAiNeutralise(block) {
	if (!block) { return; }
	var head = block.querySelector('.editor_ai_head');
	if (!head) { return; }
	var field = head.querySelector('.editor_ai_prompt');
	if (field) {
		var prompt = field.value || '';
		var text = head.querySelector('.editor_ai_prompt_text');
		if (!text) {
			text = document.createElement('span');
			text.className = 'editor_ai_prompt_text';
			head.appendChild(text);
		}
		text.textContent = prompt;
		head.removeChild(field);
	}
	var run = head.querySelector('.editor_ai_run');
	if (run) { head.removeChild(run); }
	block.classList.remove('editor_ai_busy');
}

function editorAiNeutraliseAll(area) {
	if (!area) { return; }
	var blocks = area.querySelectorAll('.editor_ai_block');
	for (var i = 0; i < blocks.length; i++) { editorAiNeutralise(blocks[i]); }
}

// Plain text in, paragraphs out. The model's answer is never parsed as HTML:
// every line becomes its own text node, so nothing it writes can become markup.
function editorAiFill(block, answer) {
	if (!block) { return; }
	var output = block.querySelector('.editor_ai_output');
	if (!output) { return; }
	output.textContent = '';
	var parts = String(answer || '').replace(/\r\n/g, '\n').split(/\n{2,}/);
	for (var i = 0; i < parts.length; i++) {
		var chunk = parts[i].replace(/^\s+|\s+$/g, '');
		if (!chunk.length) { continue; }
		var p = document.createElement('p');
		p.textContent = chunk;
		output.appendChild(p);
	}
	if (!output.children.length && String(answer || '').length) {
		var one = document.createElement('p');
		one.textContent = String(answer);
		output.appendChild(one);
	}
}

function editorAiGenerate(block, win) {
	if (!block) { return; }
	var field = block.querySelector('.editor_ai_prompt');
	if (!field) { editorAiEdit(block); field = block.querySelector('.editor_ai_prompt'); }
	var prompt = field ? (field.value || '').replace(/^\s+|\s+$/g, '') : '';
	if (!prompt.length) {
		if (field) { try { field.focus(); } catch (e) {} }
		return;
	}
	if (block.classList.contains('editor_ai_busy')) { return; }
	var w = editorWind(win || block);
	var output = block.querySelector('.editor_ai_output');
	if (!editorAiModelReady(w)) {
		editorAiNotice(block, w);
		return;
	}
	block.classList.add('editor_ai_busy');
	if (output) { output.textContent = editorT('Thinking\u2026', 'Thinking\u2026'); }
	$.ajax({
		url: '/manager/editor/ai_generate',
		type: 'POST',
		data: { prompt: prompt, article_uuid: (editorStateFor(w).article || 'none') },
		success: function(response) {
			var out = response || {};
			try { out = (typeof out === 'string') ? JSON.parse(out) : out; } catch (e) { out = {}; }
			block.classList.remove('editor_ai_busy');
			if (out.ok) {
				editorAiFill(block, out.text || '');
				editorAiNeutralise(block);
				editorDirty(w);
			}
			else if (output) {
				output.textContent = out.error || editorT('The AI did not answer.', 'The AI did not answer.');
			}
		},
		error: function() {
			block.classList.remove('editor_ai_busy');
			if (output) { output.textContent = editorT('The AI did not answer.', 'The AI did not answer.'); }
		}
	});
}

function editorAddAi(at, win) {
	var w = editorWindowOr(win);
	var st = editorStateFor(w);
	var block = editorAiBlock('');
	if (!at) { at = { block: st.selected, after: true }; }
	editorInsert(block, at, w);
	editorDirty(w);
	editorAiEdit(block);
	if (!editorAiModelReady(w)) { editorAiNotice(block, w); }
	if (st) { st.selected = block; }
	return block;
}

// Stored blocks come back from the allowlist without the editing furniture; a
// block that a person had left with its field open is put back to reading shape.
function editorAiRefresh(area) {
	if (!area) { return; }
	var blocks = area.querySelectorAll('.editor_ai_block');
	for (var i = 0; i < blocks.length; i++) {
		var b = blocks[i];
		b.setAttribute('contenteditable', 'false');
		var head = b.querySelector('.editor_ai_head');
		if (!head) {
			head = document.createElement('div');
			head.className = 'editor_ai_head';
			var tag = document.createElement('span');
			tag.className = 'editor_ai_tag';
			tag.textContent = 'AI';
			var text = document.createElement('span');
			text.className = 'editor_ai_prompt_text';
			head.appendChild(tag);
			head.appendChild(text);
			b.insertBefore(head, b.firstChild);
		}
		if (!b.querySelector('.editor_ai_output')) {
			var out = document.createElement('div');
			out.className = 'editor_ai_output';
			b.appendChild(out);
		}
		editorAiNeutralise(b);
		if (!editorAiModelReady(editorWind(area))) {
			var out_el = b.querySelector('.editor_ai_output');
			// an article with an answer keeps its answer; only a block with nothing
			// yet says why it has nothing
			if (out_el && !out_el.children.length && !out_el.textContent.trim()) { editorAiNotice(b, editorWind(area)); }
		}
	}
}

// ---------------------------------------------------------------- binding

function editor_bound_once(win) {
	if (editor_document_bound) { return; }
	editor_document_bound = 1;

	// The grip is one floating handle: it never enters the article, so the
	// saved markup carries no editor furniture. Each window has its own grip;
	// the pointer shows the one belonging to the article it is over.
	document.addEventListener('mousemove', function(e) {
		var area = (e.target && e.target.closest) ? e.target.closest('.editor_content_area') : null;
		$('.wind[app="editor"]').each(function() {
			var w = $(this);
			var st = editorState(w);
			var grip = w.find('.editor_block_grip');
			if (!grip.length) { return; }
			if (!area || !w[0].contains(area)) {
				if (!st || !st.dragBlock) { grip.hide(); }
				return;
			}
			if (e.target === grip[0]) { return; }
			var block = editorBlockOf(e.target, w);
			if (!block || block.tagName === 'BR') { return; }
			if (st) { st.gripBlock = block; }
			var area_box = area.getBoundingClientRect();
			var box = block.getBoundingClientRect();
			grip.css('top', (box.top - area_box.top + area.scrollTop + 2) + 'px');
			grip.show();
		});
	});

	document.addEventListener('dragstart', function(e) {
		var grip = e.target.closest ? e.target.closest('.editor_block_grip') : null;
		if (grip) {
			var w = editorWind(grip);
			var st = editorState(w);
			if (st) { st.dragBlock = st.gripBlock; }
			if (e.dataTransfer) { e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', 'editor-block'); }
			return;
		}
		// a picture or a player dragged from another window: remember the live
		// node, because a canvas has no pixels in the payload
		var el = e.target;
		if (el && el.tagName && /^(IMG|CANVAS|VIDEO|AUDIO)$/.test(el.tagName)) {
			editor_dragged_node = el;
		}
	}, true);

	document.addEventListener('dragend', function() {
		$('.wind[app="editor"]').each(function() {
			var st = editorState($(this));
			if (st) { st.dragBlock = null; }
		});
		editor_dragged_node = null;
	});

	$(document).on('dragover', '#editor_content_parent', function(e) {
		e.preventDefault();
		var w = editorWind(this);
		var st = editorStateFor(w);
		$(this).addClass('editor_is_dropping');
		if (e.originalEvent && e.originalEvent.dataTransfer) {
			e.originalEvent.dataTransfer.dropEffect = st.dragBlock ? 'move' : 'copy';
		}
	});

	$(document).on('dragleave', '#editor_content_parent', function(e) {
		if (e.target === this) { $(this).removeClass('editor_is_dropping'); }
	});

	$(document).on('drop', '#editor_content_parent', function(e) {
		e.preventDefault();
		$(this).removeClass('editor_is_dropping');
		var w = editorWind(this);
		var st = editorStateFor(w);
		var event = e.originalEvent || e;
		var at = editorInsertPoint(event.clientX, event.clientY, w);
		at.x = event.clientX;
		at.y = event.clientY;
		if (st.dragBlock) {
			var moving = st.dragBlock;
			st.dragBlock = null;
			if (!at.block || at.block !== moving) {
				editorInsert(moving, at, w);
				editorDirty(w);
			}
			return;
		}
		editorInsertTransfer(event.dataTransfer, at, w);
	});

	$(document).on('input', '#editor_content_area', function() {
		var w = editorWind(this);
		editorDirty(w);
		editorEmptyState(w);
		editorSelectBlock(editorBlockOf(window.getSelection().anchorNode, w), w);
	});

	$(document).on('mouseup keyup', '#editor_content_area', function() {
		var w = editorWind(this);
		var sel = window.getSelection();
		if (sel && sel.rangeCount) {
			editorSelectBlock(editorBlockOf(sel.getRangeAt(0).startContainer, w), w);
		}
	});

	$(document).on('keydown', '#editor_content_area', function(e) {
		if (!e.altKey) { return; }
		if (e.key !== 'ArrowUp' && e.key !== 'ArrowDown') { return; }
		var w = editorWind(this);
		var block = editorBlockOf(window.getSelection().anchorNode, w);
		if (!block) { return; }
		e.preventDefault();
		if (e.key === 'ArrowUp' && block.previousElementSibling) {
			block.parentNode.insertBefore(block, block.previousElementSibling);
		}
		else if (e.key === 'ArrowDown' && block.nextElementSibling) {
			block.parentNode.insertBefore(block.nextElementSibling, block);
		}
		editorDirty(w);
		editorFocusBlock(block);
	});

	$(document).on('click', '.editor_style_button', function() {
		editorSetBlockStyle($(this).attr('data-block'), editorWind(this));
	});

	$(document).on('click', '#editor_add_text', function() {
		editorAddText(null, editorWind(this));
	});

	$(document).on('click', '#editor_add_ai', function() {
		editorAddAi(null, editorWind(this));
	});

	$(document).on('click', '.editor_ai_tag, .editor_ai_prompt_text', function() {
		var block = $(this).closest('.editor_ai_block')[0];
		editorAiEdit(block);
	});

	$(document).on('click', '.editor_ai_run', function() {
		var block = $(this).closest('.editor_ai_block')[0];
		editorAiGenerate(block, editorWind(this));
	});

	$(document).on('keydown', '.editor_ai_prompt', function(e) {
		if (e.key !== 'Enter' || (!e.ctrlKey && !e.metaKey)) { return; }
		e.preventDefault();
		var block = $(this).closest('.editor_ai_block')[0];
		editorAiGenerate(block, editorWind(this));
	});

	$(document).on('click', '#editor_add_divider', function() {
		var w = editorWind(this);
		editorAddRule(null, w);
		editorAddText(null, w);
	});

	$(document).on('click', '#editor_add_media', function(e) {
		e.preventDefault();
		// a person asked for media but has nothing to drag: hand them the picker
		var w = editorWind(this);
		editorSelect(w, '.editor_file_picker').trigger('click');
	});

	$(document).on('change', '#editor_file_picker', function() {
		var w = editorWind(this);
		var st = editorStateFor(w);
		var files = this.files || [];
		var at = { block: st.selected, after: true };
		for (var i = 0; i < files.length; i++) {
			editorNodeFromFile(files[i], at, w);
		}
		this.value = '';
	});

	// A pasted picture (a screenshot is the common one) is media; pasted markup
	// is kept as words unless it really is a picture.
	$(document).on('paste', '#editor_content_area', function(e) {
		var w = editorWind(this);
		var event = e.originalEvent || e;
		var data = event.clipboardData;
		if (!data) { return; }
		var files = data.files || [];
		var has_image = 0;
		for (var i = 0; i < files.length; i++) {
			if ((files[i].type || '').indexOf('image/') === 0) { has_image = 1; }
		}
		if (has_image || (data.getData && data.getData('text/html') && /<img/i.test(data.getData('text/html')))) {
			e.preventDefault();
			var sel = window.getSelection();
			var at = { block: null, after: true };
			if (sel && sel.rangeCount) { at.block = editorBlockOf(sel.getRangeAt(0).startContainer, w); }
			editorInsertTransfer(data, at, w);
			return;
		}
		if (data.getData && data.getData('text/html')) {
			// words from a web page arrive with colours and fonts; keep the words
			e.preventDefault();
			var text = data.getData('text/plain') || '';
			if (text && document.execCommand) { document.execCommand('insertText', false, text); }
		}
	});

	$(document).on('change input', '#editor_category_picker, #editor_status_picker, #editor_timestamp, #editor_warranty', function () {
		editorDirty(this);
	});

	$(document).on('change', '#editor_background_colour', function(e) {
		var w = editorWind(this);
		var st = editorStateFor(w);
		var target = st.selected || editorArea(w);
		if (target) { $(target).css({ 'background-color': $(this).val() }); }
		editorDirty(w);
	});

	$(document).on('change', '#editor_text_colour', function(e) {
		var w = editorWind(this);
		var st = editorStateFor(w);
		var target = st.selected || editorArea(w);
		if (target) { $(target).css({ 'color': $(this).val() }); }
		editorDirty(w);
	});

	$(document).on('change', '.editor_article_picker', function() {
		var w = editorWind(this);
		editorArticleSet(w, $(this).val());
		editorMaker(undefined, w);
	});

	$(document).on('click', '#editor_new', function() {
		var w = editorWind(this);
		editorArticleSet(w, 'none');
		editorMaker('new', w);
	});

	// The window is closed with its own button, so the unsaved guard has to stand
	// there. A capture listener runs before the window's own handler and can stop
	// it; the second press is the confirmation, which reads the same in every
	// engine as the first.
	document.addEventListener('click', function(e) {
		var button = e.target.closest ? e.target.closest('.close_button[app="editor"]') : null;
		if (!button) { return; }
		var w = editorWind(button);
		var st = editorState(w);
		if (!st || !st.dirty) { return; }
		if (st.closeArmed) { return; }
		e.preventDefault();
		e.stopPropagation();
		st.closeArmed = 1;
		editorSelect(w, '.editor_save_state')
			.text(editorT('Press close again to discard your changes', 'Press close again to discard your changes'))
			.addClass('editor_save_dirty');
		setTimeout(function() {
			st.closeArmed = 0;
			if (st.dirty) { editorDirty(w); }
		}, 3000);
	}, true);

	// the shortcut's own selector names one button; pressing a window makes its
	// button that one, so Ctrl+S saves the window the person is looking at
	$(document).on('mousedown', '.wind[app="editor"]', function() {
		editorClaimSave($(this));
	});

	$(document).on('click', '.editor_save_button', function() {
		var w = editorWind(this);
		var st = editorStateFor(w);
		var area = editorArea(w);
		editorAiNeutraliseAll(area);
		var content = area ? area.innerHTML : '';
		var headline = area ? area.querySelector('h1, h2, h3') : null;
		var paragraph = area ? area.querySelector('p') : null;
		var picture = area ? area.querySelector('img') : null;
		var title = headline ? headline.textContent.trim() : '';
		if (!title && paragraph) { title = paragraph.textContent.trim().slice(0, 80); }
		if (!title) { title = editorT('Untitled', 'Untitled'); }
		$.ajax({
			url: '/manager/editor/save',
			type: 'POST',
			data: {
				content: content,
				title: title,
				timestamp: editorSelect(w, '.editor_timestamp').val(),
				category: editorSelect(w, '.editor_category_picker').val(),
				text_colour: editorSelect(w, '.editor_text_colour').val(),
				background_colour: editorSelect(w, '.editor_background_colour').val(),
				article_uuid: (st.article || 'none'),
				status: editorSelect(w, '.editor_status_picker').val(),
				scope: localStorage.getItem('scope'),
				warranty: editorSelect(w, '.editor_warranty').val(),
				image: picture ? picture.getAttribute('src') : '',
				teaser: paragraph ? paragraph.textContent : ''
			},
			success: function(response) {
				st.dirty = 0;
				editorArticleSet(w, response.uuid);
				localStorage.setItem('editor_saved', '1');
				if (st.id) { localStorage.setItem('editor_saved_' + st.id, '1'); }
				// a shared key would make another window flash "Saved" on its next
				// open; when there is more than one, only the per-window key stands
				if ($('.wind[app="editor"]').length >= 2) { localStorage.removeItem('editor_saved'); }
				editorMaker(undefined, w);
			}
		});
	});

	// Delete arms itself and says so in its own label: a red flash was the only
	// clue the old one gave, and it looked the same as a hover.
	$(document).on('click', '#editor_delete', function() {
		var button = $(this);
		var w = editorWind(button);
		var st = editorStateFor(w);
		var uuid = st.article;
		if (!button.attr('armed')) {
			button.attr('armed', 'yes');
			button.attr('data-label', button.text());
			button.text(editorT('Press again to delete', 'Press again to delete'));
			button.addClass('editor_button_danger');
			setTimeout(function() {
				button.removeAttr('armed');
				button.removeClass('editor_button_danger');
				button.text(button.attr('data-label') || editorT('Delete', 'Delete'));
			}, 3000);
			return;
		}
		button.removeAttr('armed');
		$.ajax({
			url: '/manager/editor/delete',
			type: 'POST',
			data: { article_uuid: uuid },
			success: function() {
				st.dirty = 0;
				editorArticleSet(w, 'none');
				editorMaker(undefined, w);
			}
		});
	});
}

function editorDirty() {
	var w = editorWindowOr(arguments[0]);
	var st = editorState(w);
	if (st) { st.dirty = 1; }
	editorSelect(w, '.editor_save_state')
		.text(editorT('Unsaved changes', 'Unsaved changes'))
		.addClass('editor_save_dirty')
		.removeClass('editor_save_saved');
}

function editorSaved() {
	var w = editorWindowOr(arguments[0]);
	var st = editorState(w);
	if (st) { st.dirty = 0; }
	editorSelect(w, '.editor_save_state')
		.text(editorT('Saved', 'Saved'))
		.addClass('editor_save_saved')
		.removeClass('editor_save_dirty');
}

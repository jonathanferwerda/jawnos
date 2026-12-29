/* Reading app: shelf, reflowed EPUB/PDF reader, chapters, swipe, bookmarks,
   notes, copy excerpts, cross-device progress and Reading activity sessions.
   Thin client over /manager/reading/*; all extraction/storage is server-side
   (JawnOS::Domain::Reading). Boots only when the reading window is present. */
(function () {
	'use strict';
	function T(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function $(id) { return document.getElementById(id); }
	function el(tag, cls, text) {
		var e = document.createElement(tag);
		if (cls) { e.className = cls; }
		if (text != null) { e.textContent = text; }
		return e;
	}

	var state = {
		items: [], byPath: {}, book: null, path: null,
		apptUuid: null, sessionUuid: null, entryUuid: null,
		chapters: [], chapter: 0, fraction: 0,
		bookmarks: [], notes: [], saveTimer: null, closed: false
	};

	function flash(msg) {
		var f = $('reading_flash');
		if (!f) { return; }
		f.textContent = msg;
		f.classList.add('show');
		clearTimeout(f._t);
		f._t = setTimeout(function () { f.classList.remove('show'); }, 1800);
	}

	function api(path, opts) {
		opts = opts || {};
		var init = { method: opts.method || 'GET', credentials: 'same-origin', headers: {} };
		if (opts.data !== undefined) {
			init.method = 'POST';
			init.headers['Content-Type'] = 'application/json';
			init.body = JSON.stringify(opts.data);
		}
		return fetch(path, init).then(function (r) { return r.json(); });
	}

	function showReader(on) {
		['reading_back', 'reading_chapters', 'reading_prev', 'reading_next',
		 'reading_bookmark', 'reading_marks_btn', 'reading_copy', 'reading_close']
			.forEach(function (id) { var n = $(id); if (n) { n.style.display = on ? '' : 'none'; } });
		$('reading_shelf').style.display = on ? 'none' : '';
		$('reading_empty').style.display = (!on && state.items.length === 0) ? '' : 'none';
		$('reading_reader').style.display = on ? 'block' : 'none';
	}

	function renderShelf() {
		var shelf = $('reading_shelf');
		shelf.innerHTML = '';
		$('reading_empty').style.display = state.items.length ? 'none' : '';
		state.items.forEach(function (it) {
			var card = el('div', 'reading_book');
			card.appendChild(el('div', 'reading_book_title', it.title || it.name || it.path));
			if (it.author) { card.appendChild(el('div', 'reading_book_author', it.author)); }
			var pct = Math.round((it.fraction || 0) * 100);
			var prog = (it.updated_at || it.chapter) ? T('Continue') + ' · ' + pct + '%' : T('Not started');
			card.appendChild(el('div', 'reading_book_progress', prog));
			card.addEventListener('click', function () { openBook(it.path); });
			shelf.appendChild(card);
		});
	}

	function loadShelf() {
		return api('/manager/reading/shelf').then(function (res) {
			state.items = (res && res.items) || [];
			state.byPath = {};
			state.items.forEach(function (it) { state.byPath[it.path] = it; });
			renderShelf();
		}).catch(function () { flash(T('Could not load the shelf.')); });
	}

	function fillChapters() {
		var sel = $('reading_chapters');
		sel.innerHTML = '';
		state.chapters.forEach(function (ch, i) {
			var o = el('option', null, ch.title || (T('Chapter') + ' ' + (i + 1)));
			o.value = String(i);
			sel.appendChild(o);
		});
		sel.value = String(state.chapter);
	}

	function renderChapter(idx, restoreFraction) {
		if (!state.chapters.length) { return; }
		state.chapter = Math.max(0, Math.min(idx, state.chapters.length - 1));
		var ch = state.chapters[state.chapter];
		$('reading_content').innerHTML = ch.html || '';
		$('reading_chapters').value = String(state.chapter);
		$('reading_prev').disabled = state.chapter <= 0;
		$('reading_next').disabled = state.chapter >= state.chapters.length - 1;
		var body = $('reading_body');
		body.scrollTop = 0;
		if (restoreFraction > 0) {
			requestAnimationFrame(function () {
				var max = body.scrollHeight - body.clientHeight;
				body.scrollTop = restoreFraction * max;
			});
		}
		scheduleSave();
	}

	function currentFraction() {
		var body = $('reading_body');
		var max = body.scrollHeight - body.clientHeight;
		return max > 0 ? Math.min(1, Math.max(0, body.scrollTop / max)) : 0;
	}

	function scheduleSave() {
		clearTimeout(state.saveTimer);
		state.saveTimer = setTimeout(saveProgress, 1500);
	}

	function saveProgress(extra) {
		if (!state.path || !state.apptUuid) { return; }
		var data = {
			appt_uuid: state.apptUuid, uuid: state.entryUuid, path: state.path,
			chapter: state.chapter, fraction: currentFraction(),
			bookmarks: state.bookmarks, notes: state.notes,
			title: state.book && state.book.title, author: state.book && state.book.author,
			format: state.book && state.book.format
		};
		if (extra) { Object.keys(extra).forEach(function (k) { data[k] = extra[k]; }); }
		return api('/manager/reading/progress', { data: data }).catch(function () {});
	}

	function renderMarks() {
		var box = $('reading_marks');
		box.innerHTML = '';
		box.appendChild(el('h4', null, T('Bookmarks')));
		if (!state.bookmarks.length) { box.appendChild(el('div', 'reading_mark', T('No bookmarks yet. Tap 🔖 while reading.'))); }
		state.bookmarks.forEach(function (b, i) {
			var d = el('div', 'reading_mark');
			d.appendChild(el('div', null, b.title || (T('Chapter') + ' ' + ((b.chapter || 0) + 1))));
			d.appendChild(el('small', null, Math.round((b.fraction || 0) * 100) + '%'));
			d.addEventListener('click', function () { renderChapter(b.chapter || 0, b.fraction || 0); box.style.display = 'none'; });
			box.appendChild(d);
		});
		box.appendChild(el('h4', null, T('Notes')));
		state.notes.forEach(function (n) {
			var d = el('div', 'reading_mark');
			d.appendChild(el('div', null, n.text || ''));
			if (n.excerpt) { d.appendChild(el('small', null, '“' + n.excerpt + '”')); }
			d.addEventListener('click', function () { renderChapter(n.chapter || 0, n.fraction || 0); box.style.display = 'none'; });
			box.appendChild(d);
		});
		var ta = el('textarea');
		ta.placeholder = T('Write a note…');
		box.appendChild(ta);
		var save = el('button', 'reading_btn reading_save_note', T('Save note'));
		save.addEventListener('click', function () {
			var text = (ta.value || '').trim();
			if (!text) { return; }
			var sel = window.getSelection ? String(window.getSelection() || '').trim() : '';
			state.notes.push({ chapter: state.chapter, fraction: currentFraction(), text: text, excerpt: sel, at: Date.now() });
			ta.value = '';
			renderMarks();
			saveProgress();
			flash(T('Note saved.'));
		});
		box.appendChild(save);
	}

	function openBook(path) {
		api('/manager/reading/open', { data: { path: path } }).then(function (res) {
			if (!res || !res.ok) { flash((res && res.error) || T('Could not open book.')); return; }
			state.book = res; state.path = path;
			state.apptUuid = res.appt_uuid; state.sessionUuid = res.session;
			var saved = state.byPath[path] || {};
			state.entryUuid = saved.uuid || '';
			state.bookmarks = (saved.bookmarks || []).slice();
			state.notes = (saved.notes || []).slice();
			state.chapters = res.chapters || [];
			state.closed = false;
			showReader(true);
			$('reading_marks').style.display = 'none';
			if (res.format === 'pdf' && !state.chapters.length) {
				$('reading_chapters').style.display = 'none';
				$('reading_prev').style.display = 'none';
				$('reading_next').style.display = 'none';
				$('reading_content').innerHTML = '<p>' + T('PDF reflow extraction is finishing in the next update. Your place and Reading time are still recorded.') + '</p>';
				return;
			}
			fillChapters();
			var ch = Math.min(saved.chapter || 0, Math.max(0, state.chapters.length - 1));
			renderChapter(ch, saved.fraction || 0);
		}).catch(function () { flash(T('Could not open book.')); });
	}

	function backToShelf() {
		showReader(false);
		state.book = null; state.chapters = [];
		loadShelf();
	}

	function closeSession(beacon) {
		if (state.closed || !state.sessionUuid) { return; }
		state.closed = true;
		var payload = JSON.stringify({ uuid: state.sessionUuid, appt_uuid: state.apptUuid, path: state.path });
		try {
			if (beacon && navigator.sendBeacon) {
				navigator.sendBeacon('/manager/reading/close', new Blob([payload], { type: 'application/json' }));
			} else {
				api('/manager/reading/close', { data: { uuid: state.sessionUuid, appt_uuid: state.apptUuid, path: state.path } });
			}
		} catch (e) {}
	}

	function copySelection() {
		var text = '';
		if (window.getSelection) { text = String(window.getSelection() || '').trim(); }
		if (!text) { flash(T('Select text first.')); return; }
		function done() { flash(T('Copied.')); }
		if (navigator.clipboard && navigator.clipboard.writeText) {
			navigator.clipboard.writeText(text).then(done).catch(function () { fallback(); });
		} else { fallback(); }
		function fallback() {
			var ta = document.createElement('textarea');
			ta.value = text; document.body.appendChild(ta); ta.select();
			try { document.execCommand('copy'); done(); } catch (e) {}
			document.body.removeChild(ta);
		}
	}

	function init() {
		var root = $('reading');
		if (!root) { return; }
		if (root._readingBound) { showReader(false); loadShelf(); return; }
		root._readingBound = true;
		showReader(false);
		loadShelf();

		$('reading_chapters').addEventListener('change', function () { renderChapter(parseInt(this.value, 10) || 0, 0); });
		$('reading_prev').addEventListener('click', function () { renderChapter(state.chapter - 1, 0); });
		$('reading_next').addEventListener('click', function () { renderChapter(state.chapter + 1, 0); });
		$('reading_back').addEventListener('click', function () { closeSession(false); backToShelf(); });
		$('reading_close').addEventListener('click', function () { closeSession(false); backToShelf(); });
		$('reading_bookmark').addEventListener('click', function () {
			state.bookmarks.push({ chapter: state.chapter, fraction: currentFraction(), title: (state.chapters[state.chapter] || {}).title, at: Date.now() });
			saveProgress(); flash(T('Bookmark added.'));
		});
		$('reading_marks_btn').addEventListener('click', function () {
			var box = $('reading_marks');
			if (box.style.display === 'block') { box.style.display = 'none'; }
			else { renderMarks(); box.style.display = 'block'; }
		});
		$('reading_copy').addEventListener('click', copySelection);

		var body = $('reading_body');
		var sx = 0, sy = 0;
		body.addEventListener('touchstart', function (e) {
			var t = e.changedTouches[0]; sx = t.clientX; sy = t.clientY;
		}, { passive: true });
		body.addEventListener('touchend', function (e) {
			if (!state.chapters.length) { return; }
			var t = e.changedTouches[0];
			var dx = t.clientX - sx, dy = t.clientY - sy;
			if (Math.abs(dx) > 60 && Math.abs(dx) > Math.abs(dy) * 1.4) {
				if (dx < 0) { renderChapter(state.chapter + 1, 0); } else { renderChapter(state.chapter - 1, 0); }
			}
		}, { passive: true });
		body.addEventListener('scroll', scheduleSave, { passive: true });

		document.addEventListener('visibilitychange', function () {
			if (document.visibilityState === 'hidden') { closeSession(true); }
		});
		window.addEventListener('pagehide', function () { closeSession(true); });
	}

	function openReaderWindow() {
		if (typeof appWindowOpener === 'function') { appWindowOpener('reading', Date.now(), { visible: 'yes' }); }
	}
	if (typeof jQuery !== 'undefined') {
		jQuery(document).on('click', '#reading_toggle', openReaderWindow);
	}
	window.readingInit = init;

	if (document.readyState === 'loading') { document.addEventListener('DOMContentLoaded', init); }
	else { init(); }
})();

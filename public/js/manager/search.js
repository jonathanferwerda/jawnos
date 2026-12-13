// Search is one window with five contexts: All (the house's apps and records,
// with the web loaded on request), Apps (the house's appointments and apps),
// Media (what you have watched and played, with its plays and last time), Web
// (the engines that are switched on), and AI (a conversation with the model
// chosen in its own row). Only the active tab is asked, and the tab is
// remembered, so a search never mixes them. A web result opens the JawnOS
// Browser - the Search window itself stays where it is. The gear on the tabs row
// opens the engine settings (searchable, enabled engines first) and a Browser
// button can add a site. Typing offers recommendations (history, the Guide's
// find and Wikipedia's titles); on Web the engines wait for Enter or Search. An
// empty field offers the searches last run.
( function () {
	if (window.jawnosSearchAppOpen) { return; }

	function T(text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; }

	// The screen the private grant belongs to. The server falls back to the
	// session, but naming it makes the same grant answer on every manager page.
	function deviceUuid() {
		return (typeof jawnDeviceUuid === 'function') ? (jawnDeviceUuid() || '') : '';
	}

	var TAB_KEY = 'jawnos_search_tab';
	var WEB_TYPE_KEY = 'jawnos_search_web_type';
	var WEB_DATE_KEY = 'jawnos_search_web_date';
	var AI_MODEL_KEY = 'jawnos_search_ai_model';
	var RECENT_KEY = 'jawnos_search_recent';
	var state = { tab: 'all', webtype: 'web', webdate: '', seq: 0, timer: null, suggestTimer: null, suggestSeq: 0, suggestIndex: -1, privateUnlocked: false, engines: null, enginesFilter: '', messages: [], readerBack: null };

	function storedTab() {
		var tab = '';
		try { tab = localStorage.getItem(TAB_KEY) || ''; } catch (e) { tab = ''; }
		return (tab === 'all' || tab === 'apps' || tab === 'media' || tab === 'web' || tab === 'ai') ? tab : 'all';
	}

	function saveTab(tab) {
		state.tab = tab;
		try { localStorage.setItem(TAB_KEY, tab); } catch (e) {}
	}

	// The Web tab's own choices: which vertical (web, images, videos) and the date
	// window. They belong to this browser, so a person comes back to the search
	// they were using.
	function storedWebType() {
		var t = '';
		try { t = localStorage.getItem(WEB_TYPE_KEY) || ''; } catch (e) { t = ''; }
		return (t === 'web' || t === 'images' || t === 'videos') ? t : 'web';
	}

	function saveWebType(t) {
		state.webtype = (t === 'images' || t === 'videos') ? t : 'web';
		try { localStorage.setItem(WEB_TYPE_KEY, state.webtype); } catch (e) {}
	}

	function storedWebDate() {
		var d = '';
		try { d = localStorage.getItem(WEB_DATE_KEY) || ''; } catch (e) { d = ''; }
		return (d === 'h' || d === 'd' || d === 'w' || d === 'm' || d === 'y') ? d : '';
	}

	function saveWebDate(d) {
		state.webdate = (d === 'h' || d === 'd' || d === 'w' || d === 'm' || d === 'y') ? d : '';
		try { localStorage.setItem(WEB_DATE_KEY, state.webdate); } catch (e) {}
	}

	// Paint the Web tab's filter row. SafeSearch is not a switch of its own: it
	// follows the window's private grant, so an unlocked window searches with the
	// filter off and says so here.
	function webPaint() {
		$('#search_app .search_app_subpill').removeClass('selected')
			.filter('[data-webtype="' + state.webtype + '"]').addClass('selected');
		$('#search_app_web_date').val(state.webdate);
		var safe = $('#search_app_safe');
		if (safe.length) {
			safe.toggleClass('off', !!state.privateUnlocked)
				.text(state.privateUnlocked ? T('search.safesearch_off') : T('search.safesearch_on'));
		}
	}

	function recentLoad() {
		var list = null;
		try { list = JSON.parse(localStorage.getItem(RECENT_KEY) || '[]'); } catch (e) { list = []; }
		if (!$.isArray(list)) { list = []; }
		return list;
	}

	function recentStore(list) {
		try { localStorage.setItem(RECENT_KEY, JSON.stringify(list)); } catch (e) {}
	}

	// A search run while the window's private grant was live is kept apart: its
	// words may name a private app, so the locked window must not offer them.
	// Public searches show in both modes; private ones only when the grant is
	// live again. An entry with no flag predates the split and is public.
	function recentVisible(entry) {
		return !!entry && !!entry.q && (!entry.private || state.privateUnlocked);
	}

	// The last searches, newest first, deduped by the words, the tab and the mode
	// they were run under. Only an explicit search (Enter, a tab, a chip) is kept,
	// never a half-typed one, so the list is worth clicking. Each mode keeps ten,
	// in the overall newest-first order.
	function recentSave(q, tab) {
		if (tab !== 'all' && tab !== 'apps' && tab !== 'media' && tab !== 'web') { return; }
		var mark = state.privateUnlocked ? 1 : 0;
		var out = [{ q: q, tab: tab, private: mark }];
		$.each(recentLoad(), function (i, entry) {
			if (!entry || !entry.q) { return; }
			if (entry.q === q && entry.tab === tab && (entry.private ? 1 : 0) === mark) { return; }
			out.push({ q: entry.q, tab: entry.tab || '', private: entry.private ? 1 : 0 });
		});
		var kept = [], pub = 0, priv = 0;
		$.each(out, function (i, entry) {
			if (entry.private) {
				if (priv >= 10) { return; }
				priv++;
			}
			else {
				if (pub >= 10) { return; }
				pub++;
			}
			kept.push(entry);
		});
		recentStore(kept);
	}

	function recentRender() {
		var seen = {};
		var list = $.grep(recentLoad(), function (entry) {
			if (!recentVisible(entry)) { return false; }
			var key = (entry.tab || '') + '\u0000' + entry.q;
			if (seen[key]) { return false; }
			seen[key] = 1;
			return true;
		});
		if (!list.length) { return false; }
		var box = $('<div>');
		box.append($('<div class="search_app_section"></div>').text(T('Recent searches')));
		$.each(list, function (i, entry) {
			box.append($('<div class="search_app_recent"></div>')
				.attr('data-q', entry.q).attr('data-tab', entry.tab || '').text(entry.q));
		});
		box.append($('<div class="search_app_recent_clear" id="search_app_recent_clear"></div>')
			.text(T('Clear recent searches')));
		results().empty().append(box);
		return true;
	}

	function results() { return $('#search_app_results'); }

	function note(text) {
		results().empty().append($('<div class="search_app_note"></div>').text(text));
	}

	function busy(text) {
		results().empty().append($('<div class="search_app_note"></div>').text(text));
	}

	function markTabs() {
		$('#search_app .search_app_tab').removeClass('selected')
			.filter('[data-tab="' + state.tab + '"]').addClass('selected');
		$('#search_app').toggleClass('ai_mode', state.tab === 'ai').toggleClass('web_mode', state.tab === 'web').toggleClass('media_mode', state.tab === 'media');
		webPaint();
		layout();
	}

	// An AI thread takes the window over: the question field moves from the top
	// to the bottom composer while there are turns, and back when the thread is
	// empty or another tab is chosen. One field, moved, so every saver and the
	// Enter handler keep working.
	function conversing() {
		return state.tab === 'ai' && state.messages.length > 0;
	}

	function layout() {
		var root = $('#search_app');
		if (!root.length) { return; }
		var chat = conversing();
		root.toggleClass('ai_conversation', chat);
		var input = $('#search_app_input');
		var home = chat ? $('#search_app_ai_composer') : $('#search_app_bar');
		if (input.length && home.length && input[0].parentNode !== home[0]) {
			var hadFocus = document.activeElement === input[0];
			if (chat) { home.prepend(input); } else { home.append(input); }
			if (hadFocus) { input.focus(); }
		}
		if (input.length) {
			input.attr('placeholder', state.tab === 'ai'
				? (input.attr('data-ai-placeholder') || input.attr('data-search-placeholder') || '')
				: (input.attr('data-search-placeholder') || ''));
		}
		$('#search_app_ai_clear, #search_app_ai_pen').prop('disabled', !state.messages.length);
	}

	function query() {
		return $.trim($('#search_app_input').val() || '');
	}

	// The model the AI tab talks to is remembered in this browser. A stored value
	// the catalogue no longer offers is ignored, so a removed provider falls back
	// to the server's default rather than sending a dead id.
	function aiModelRestore() {
		var sel = $('#search_app_ai_model');
		if (!sel.length) { return; }
		var stored = null;
		try { stored = localStorage.getItem(AI_MODEL_KEY); } catch (e) { stored = null; }
		if (stored === null) { return; }
		var exists = sel.find('option').filter(function () { return this.value === stored; });
		if (exists.length) { sel.val(stored); }
	}

	// The AI tab is a conversation: the whole thread is redrawn from state after
	// every turn, so a re-render cannot lose it.
	function renderThread() {
		var box = results().empty();
		if (!state.messages.length) { note(T('Ask a question and press Enter.')); layout(); return; }
		var thread = $('<div class="search_app_thread"></div>');
		$.each(state.messages, function (i, m) {
			thread.append($('<div class="search_app_msg"></div>')
				.addClass(m.role === 'user' ? 'search_app_msg_user' : 'search_app_msg_ai')
				.append($('<div class="search_app_msg_text"></div>').text(m.content)));
		});
		box.append(thread);
		layout();
	}

	function aiSay(role, text) {
		state.messages.push({ role: role, content: text });
		renderThread();
		var box = results();
		if (box.length) { box.scrollTop(box[0].scrollHeight); }
	}

	function appRow(entry) {
		var row = $('<div class="search_app_row search_app_app"></div>').attr('app', entry.app);
		if (entry.icon) {
			row.append($('<img class="search_app_icon" alt="">').attr('src', entry.icon));
		}
		row.append($('<div class="search_app_text"></div>')
			.append($('<div class="search_app_title"></div>').text(entry.name || entry.app)));
		return row;
	}

	// A media result is a file you played or watched, not an app to open: its
	// own row and click (below) play it through Music instead of
	// jawnosSearchOpen, which would open a pseudo-app window for the file.
	var MEDIA_MONTHS = ['January', 'February', 'March', 'April', 'May', 'June',
		'July', 'August', 'September', 'October', 'November', 'December'];

	function mediaTodBucket(todMin) {
		if (todMin == null) { return ''; }
		var m = Number(todMin);
		if (!isFinite(m)) { return ''; }
		if (m < 300) { return T('at night'); }
		if (m < 720) { return T('in the morning'); }
		if (m < 1020) { return T('in the afternoon'); }
		if (m < 1320) { return T('in the evening'); }
		return T('at night');
	}

	function mediaSnippet(entry) {
		var parts = [];
		var plays = (entry.plays == null) ? 0 : entry.plays;
		parts.push(plays + ' ' + T('plays'));
		if (entry.frac != null) {
			parts.push(Math.round(Number(entry.frac) * 100) + '% ' + T('watched'));
		}
		if (entry.last != null) {
			var when = new Date(Number(entry.last));
			if (!isNaN(when.getTime())) {
				parts.push(T('last') + ' ' + when.toLocaleDateString(undefined, { year: 'numeric', month: 'short', day: 'numeric' }));
			}
		}
		if (entry.month != null) {
			var month = Number(entry.month);
			if (month >= 1 && month <= 12) {
				parts.push(T('mostly') + ' ' + T(MEDIA_MONTHS[month - 1]));
			}
		}
		var tod = mediaTodBucket(entry.tod_min);
		if (tod) { parts.push(tod); }
		return parts.join(' · ');
	}

	function mediaRow(entry) {
		entry = entry || {};
		var file = (entry.file == null) ? '' : String(entry.file);
		var row = $('<div class="search_app_row search_app_media"></div>')
			.attr('file', file).attr('app', entry.app || '');
		var src = entry.icon || '';
		// A video's picture is its own thumb, as Gallery draws it
		// (manager_gallery.pm: file_open with thumb=ya and the file's stamp).
		if (file && /\.(mp4|mkv|webm|mov|avi|m4v|ogv|mpg|mpeg|3gp)$/i.test(file)) {
			src = '/file_open?file=' + encodeURIComponent(file) + '&app=music&thumb=ya&timestamp=' + encodeURIComponent(entry.last == null ? '' : entry.last);
		}
		if (src) {
			row.append($('<img class="search_app_icon" alt="">').attr('src', src));
		}
		row.append($('<div class="search_app_text"></div>')
			.append($('<div class="search_app_title"></div>').text(entry.name || file))
			.append($('<div class="search_app_snippet"></div>').text(mediaSnippet(entry))));
		return row;
	}

	function mediaSection(list) {
		var box = $('<div>');
		$.each(list || [], function (i, entry) { box.append(mediaRow(entry)); });
		if (!(list || []).length) {
			box.append($('<div class="search_app_note"></div>').text(T('Nothing watched or played matches')));
		}
		return box;
	}

	// The apps that match, then the house's own records drawn underneath them.
	// The records are the guide's find (help_search): the names and files the
	// query touched in the appointments, and the first, newest and next moments.
	// They carry no icon - a record is a name, not an app to open - and they show
	// even when no app matches, so a search for a file still answers.
	// A record can match without an appointment: a note, a mail subject or a
	// filed item lives in its own table, so the appointment count alone is not the
	// gate. Any of them opens the records section.
	function recordsPresent(records) {
		if (!records) { return false; }
		if (records.count) { return true; }
		if (records.named && records.named.length) { return true; }
		if (records.files && records.files.length) { return true; }
		if (records.measures && records.measures.length) { return true; }
		if (records.private_locked) { return true; }
		return !!(records.first || records.last || records.next);
	}

	function recordsSection(records) {
		if (!recordsPresent(records)) { return null; }
		var section = $('<div>').append(
			$('<div class="search_app_section"></div>').text(T('In your records')));
		$.each(records.named || [], function (i, name) {
			section.append($('<div class="search_app_record"></div>').text(name));
		});
		$.each(records.files || [], function (i, file) {
			section.append($('<div class="search_app_record search_app_record_file"></div>').text(file));
		});
		$.each(records.measures || [], function (i, m) {
			if (!m) { return; }
			var label = (m.label == null) ? '' : String(m.label);
			var value = (m.value == null) ? '' : String(m.value);
			var unit = (m.unit == null) ? '' : String(m.unit);
			var row = $('<div class="search_app_record search_app_measure"></div>');
			row.append($('<span class="search_app_measure_value"></span>')
				.text(label + ' ' + value + (unit ? ' ' + unit : '')));
			var meta = [];
			if (m.when != null && String(m.when).length) { meta.push(String(m.when)); }
			if (m.app != null && String(m.app).length) { meta.push(String(m.app)); }
			if (meta.length) {
				row.append($('<span class="search_app_measure_meta"></span>').text(' · ' + meta.join(' · ')));
			}
			section.append(row);
		});
		$.each(['first', 'last', 'next'], function (i, key) {
			var hit = records[key];
			if (hit && hit.when) {
				section.append($('<div class="search_app_record_dates"></div>')
					.text(hit.when + ' (' + (hit.app || '') + ')'));
			}
		});
		// Private records are the same lock the media apps use: a print on the
		// paired phone opens them for a few minutes. Outside a private place a
		// print cannot help, so the window says where they can be read instead.
		if (records.private_locked) {
			if (records.private_reachable) {
				section.append($('<button type="button" class="search_app_unlock"></button>')
					.text(T('Unlock private records')));
			}
			else {
				section.append($('<div class="search_app_private_note"></div>')
					.text(T('Private records are only shown in a private place.')));
			}
		}
		return section;
	}

	// The apps that match, then the house's own records drawn underneath them.
	// The records show even when no app matches, so a search for a file still
	// answers. A record can match without an appointment (a note, a mail subject,
	// a filed item), so the appointment count alone is not the gate.
	function appsSection(list, records) {
		var box = $('<div>');
		var apps = list || [];
		$.each(apps, function (i, entry) { box.append(appRow(entry)); });
		var section = recordsSection(records);
		if (section) { box.append(section); }
		if (!apps.length && !section) {
			box.append($('<div class="search_app_note"></div>').text(T('No apps match.')));
		}
		else if (!apps.length) {
			box.prepend($('<div class="search_app_note"></div>')
				.text(T('No apps match, but your records do.')));
		}
		return box;
	}

	// Recommendations ride under the field while the person types. They are
	// suggestions, not a search: History is the searches this browser last ran,
	// the house group is the Guide's own find (apps and records), and Web is
	// Wikipedia's titles. The engines are not asked until Enter or Search.
	function suggestClear() {
		var box = $('#search_app_suggest');
		if (box.length) { box.empty().removeClass('has_items'); }
		state.suggestIndex = -1;
		// Bump the sequence so a reply already on its way cannot repaint a list
		// the person has just closed (Enter, Escape, a click, a tab change).
		state.suggestSeq++;
	}

	function historyMatches(q) {
		var needle = q.toLowerCase();
		var out = [];
		$.each(recentLoad(), function (i, entry) {
			if (out.length >= 4) { return false; }
			if (!recentVisible(entry)) { return; }
			if (entry.q.toLowerCase().indexOf(needle) < 0) { return; }
			if (out.indexOf(entry.q) >= 0) { return; }
			out.push(entry.q);
		});
		return out;
	}

	// A record is a name, not an app to open: the Guide's find gives the names in
	// notes, mail and filed items plus the files the words touched. Six is enough
	// for a hint list; the Apps tab still draws the full set.
	function recordSuggestionNames(records) {
		var out = [];
		var add = function (name) {
			if (name == null || !String(name).length) { return; }
			name = String(name);
			if (out.indexOf(name) >= 0) { return; }
			out.push(name);
		};
		$.each((records && records.named) || [], function (i, name) { add(name); });
		$.each((records && records.files) || [], function (i, name) { add(name); });
		return out.slice(0, 6);
	}

	function suggestionRow(text, meta, kind) {
		var row = $('<div class="search_app_suggest_row"></div>')
			.attr('data-q', text).attr('data-kind', kind)
			.append($('<span class="search_app_suggest_text"></span>').text(text));
		if (meta) {
			row.append($('<span class="search_app_suggest_meta"></span>').text(meta));
		}
		return row;
	}

	function suggestionRows(list, make) {
		var out = [];
		$.each(list || [], function (i, item) {
			var row = make(item);
			if (row) { out.push(row); }
		});
		return out;
	}

	function appSuggestion(entry) {
		entry = entry || {};
		var row = $('<div class="search_app_suggest_row"></div>')
			.attr('data-app', entry.app || '').attr('data-kind', 'app');
		if (entry.icon) {
			row.append($('<img class="search_app_suggest_icon" alt="">').attr('src', entry.icon));
		}
		row.append($('<span class="search_app_suggest_text"></span>').text(entry.name || entry.app || ''));
		row.append($('<span class="search_app_suggest_meta"></span>').text(T('Open app')));
		return row;
	}

	function renderSuggestions(q, data) {
		var box = $('#search_app_suggest');
		if (!box.length) { return; }
		if (!q.length || (state.tab !== 'web' && state.tab !== 'all')) { suggestClear(); return; }
		box.empty();
		var add = function (label, rows) {
			if (!rows || !rows.length) { return; }
			var group = $('<div class="search_app_suggest_group"></div>')
				.append($('<div class="search_app_suggest_head"></div>').text(label));
			$.each(rows, function (i, row) { group.append(row); });
			box.append(group);
		};
		add(T('Recent searches'), suggestionRows(data.history, function (text) {
			return suggestionRow(text, T('History'), 'history');
		}));
		add(T('Apps'), suggestionRows(data.apps, appSuggestion));
		add(T('Your records'), suggestionRows(data.records, function (text) {
			return suggestionRow(text, T('Record'), 'record');
		}));
		add(T('Wikipedia'), suggestionRows(data.web, function (title) {
			return suggestionRow(title, T('Web'), 'web');
		}));
		// A locked private match is named nowhere, but the list says some are there
		// and offers the same fingerprint Unlock as the records section. A print
		// cannot help outside a private place, so it says where they can be read.
		if (data.private_locked) {
			var lock = $('<div class="search_app_suggest_group search_app_suggest_lock"></div>');
			if (data.private_reachable) {
				lock.append($('<button type="button" class="search_app_unlock search_app_suggest_unlock"></button>')
					.text(T('Unlock private records')));
			}
			else {
				lock.append($('<div class="search_app_private_note"></div>')
					.text(T('Private records are only shown in a private place.')));
			}
			box.append(lock);
		}
		// The last row is the search itself, as Google ends its list. With one
		// letter there is nothing to run yet, so it waits for the second.
		if (q.length >= 2) {
			box.append($('<div class="search_app_suggest_group"></div>')
				.append(suggestionRow(T('Search for') + ' \u201c' + q + '\u201d', '', 'run')
					.addClass('search_app_suggest_go')));
		}
		if (box.children().length) {
			box.addClass('has_items');
			state.suggestIndex = -1;
		}
		else { box.removeClass('has_items'); }
	}

	// Ask the cheap sources for the words. History is local and immediate; the
	// apps and records are the Guide's find, and Web is Wikipedia's title lookup
	// (the same `suggest=1` request the field has always used). Every reply is
	// dropped unless it still belongs to the words in the field, so a slow answer
	// cannot replace a newer one. Only the Web tab asks for apps and records: the
	// All tab already draws them as results beneath the recommendations.
	function recommend(q) {
		var seq = ++state.suggestSeq;
		var tab = state.tab;
		var data = { history: historyMatches(q), apps: [], records: [], web: [], private_locked: 0, private_reachable: false };
		renderSuggestions(q, data);
		if (q.length < 2) { return; }
		var device = deviceUuid();
		if (tab === 'web') {
			$.getJSON('/manager/search/apps', { search: q, device_uuid: device }, function (res) {
				if (seq !== state.suggestSeq || state.tab !== tab || query() !== q) { return; }
				data.apps = (res && res.apps) || [];
				renderSuggestions(q, data);
			});
			$.getJSON('/manager/help/find', { q: q, device_uuid: device }, function (res) {
				if (seq !== state.suggestSeq || state.tab !== tab || query() !== q) { return; }
				data.records = recordSuggestionNames(res);
				// The Guide counts the private rows it could not name. The list keeps
				// that count so it can offer the same fingerprint Unlock the records
				// section does; the names themselves stay server-side until it opens.
				data.private_locked = (res && res.private_locked) || 0;
				data.private_reachable = !!(res && res.private_reachable);
				renderSuggestions(q, data);
			});
		}
		if (tab === 'web' || tab === 'all') {
			$.getJSON('/manager/search/web', { q: q, suggest: 1 }, function (res) {
				if (seq !== state.suggestSeq || state.tab !== tab || query() !== q) { return; }
				data.web = (res && res.suggestions) || [];
				renderSuggestions(q, data);
			});
		}
	}

	function suggestionMove(delta) {
		var rows = $('#search_app_suggest .search_app_suggest_row');
		if (!rows.length) { return; }
		var next = state.suggestIndex + delta;
		if (next < 0) { next = rows.length - 1; }
		if (next >= rows.length) { next = 0; }
		state.suggestIndex = next;
		rows.removeClass('is-active').eq(next).addClass('is-active');
	}

	function suggestionActivate(row) {
		if (!row || !row.length) { return; }
		var kind = row.attr('data-kind') || 'search';
		var app = row.attr('data-app') || '';
		var text = row.attr('data-q') || '';
		suggestClear();
		if (kind === 'app' && app) {
			$('#search_app_input').val('');
			if (typeof jawnosSearchOpen === 'function') { jawnosSearchOpen(app); }
			return;
		}
		if (!text.length) { return; }
		$('#search_app_input').val(text);
		run(true);
	}

	// The Wikipedia summary for the query, drawn above the engine results. The
	// thumbnail is shown only when it is a real web address, and the link row
	// carries .search_app_web so the existing click handler opens the Browser.
	function wikiCard(wiki) {
		if (!wiki || typeof wiki !== 'object') { return null; }
		var title = (wiki.title == null) ? '' : String(wiki.title);
		var extract = (wiki.extract == null) ? '' : String(wiki.extract);
		if (!title.length && !extract.length) { return null; }
		var card = $('<div class="search_app_wiki_card"></div>');
		var thumb = wiki.thumbnail;
		if (typeof thumb === 'string' && /^https?:\/\//i.test(thumb)) {
			card.append($('<img class="search_app_wiki_thumb" alt="">').attr('src', thumb));
		}
		if (title.length) { card.append($('<div class="search_app_wiki_title"></div>').text(title)); }
		if (extract.length) { card.append($('<div class="search_app_wiki_extract"></div>').text(extract)); }
		var url = (wiki.url == null) ? '' : String(wiki.url);
		if (/^https?:\/\//i.test(url)) {
			card.append($('<div class="search_app_row search_app_web search_app_wiki_link"></div>')
				.attr('href', url)
				.append($('<div class="search_app_text"></div>')
					.append($('<div class="search_app_title"></div>').text(T('Open on Wikipedia')))
					.append($('<div class="search_app_url"></div>').text(url))));
			card.append($('<button type="button" class="search_app_read"></button>')
				.attr('data-url', url).text(T('Read here')));
		}
		return card;
	}

	function imageTile(item) {
		var href = (typeof item.url === 'string' && /^https?:\/\//i.test(item.url)) ? item.url : item.image;
		var tile = $('<a class="search_app_image search_app_web"></a>')
			.attr('href', href).attr('title', item.title || '');
		tile.append($('<img alt="">').attr('src', item.image)
			.attr('loading', 'lazy').attr('referrerpolicy', 'no-referrer'));
		if (item.title) { tile.append($('<span class="search_app_image_title"></span>').text(item.title)); }
		return tile;
	}

	function webRow(item) {
		var row = $('<div class="search_app_row search_app_web"></div>').attr('href', item.url);
		var text = $('<div class="search_app_text"></div>')
			.append($('<div class="search_app_title"></div>').text(item.title || item.url))
			.append($('<div class="search_app_url"></div>').text(item.url));
		if (item.snippet) {
			text.append($('<div class="search_app_snippet"></div>').text(item.snippet));
		}
		row.append(text);
		if (typeof item.url === 'string' && /^https?:\/\//i.test(item.url)) {
			row.append($('<button type="button" class="search_app_read"></button>')
				.attr('data-url', item.url).text(T('Read here')));
		}
		return row;
	}

	// type is the Web tab's vertical. Images draw a thumbnail grid when the engine
	// exposed one; anything else, and every video, keeps the link rows. The
	// Wikipedia card belongs to a plain web search only.
	function webSection(engines, wiki, type) {
		type = (type === 'images' || type === 'videos') ? type : 'web';
		var box = $('<div>');
		var card = (type === 'web') ? wikiCard(wiki) : null;
		if (card) { box.append(card); }
		var any = !!card;
		$.each(engines || [], function (i, engine) {
			box.append($('<div class="search_app_engine"></div>')
				.text(engine.name + (engine.error ? ' - ' + engine.error : '')));
			var images = [];
			$.each(engine.results || [], function (j, item) {
				any = true;
				if (type === 'images' && item && typeof item.image === 'string' && /^https?:\/\//i.test(item.image)) {
					images.push(item);
				}
				else {
					box.append(webRow(item));
				}
			});
			if (images.length) {
				var grid = $('<div class="search_app_image_grid"></div>');
				$.each(images, function (j, item) { grid.append(imageTile(item)); });
				box.append(grid);
			}
		});
		if (!any) { return null; }
		return box;
	}

	// The All tab is the house's own answer with the web underneath. The engines
	// are asked only when the person loads the web, so the first answer is cheap;
	// web is { engines, wiki } or null while it is still on its way.
	// Fetch one result into the window. The page is cleaned on the server before
	// it comes back, so the reader draws safe HTML; Back restores the list it
	// came from. A reply that is no longer the newest click is dropped.
	function readerError(text, url) {
		var box = $('<div>');
		box.append($('<div class="search_app_note"></div>').text(text));
		if (typeof url === 'string' && /^https?:\/\//i.test(url)) {
			box.append($('<div class="search_app_row search_app_web"></div>')
				.attr('href', url)
				.append($('<div class="search_app_text"></div>')
					.append($('<div class="search_app_title"></div>').text(T('Open in Browser')))
					.append($('<div class="search_app_url"></div>').text(url))));
		}
		results().empty().append(box);
	}

	function openReader(url) {
		if (typeof url !== 'string' || !/^https?:\/\//i.test(url)) { return; }
		var seq = ++state.seq;
		state.readerBack = results().html();
		busy(T('Fetching the page...'));
		$.getJSON('/manager/search/read', { url: url }, function (data) {
			if (seq !== state.seq) { return; }
			if (!data || !data.ok) {
				readerError((data && data.error) || T('The page did not answer.'), url);
				return;
			}
			var box = $('<div class="search_app_reader"></div>');
			var bar = $('<div class="search_app_reader_bar"></div>');
			bar.append($('<button type="button" id="search_app_reader_back"></button>').text(T('Back')));
			bar.append($('<a class="search_app_reader_open search_app_web"></a>')
				.attr('href', data.url || url).text(T('Open in Browser')));
			box.append(bar);
			if (data.title) { box.append($('<div class="search_app_reader_title"></div>').text(data.title)); }
			box.append($('<div class="search_app_reader_body"></div>').html(data.html || ''));
			results().empty().append(box);
		}).fail(function () {
			if (seq === state.seq) { readerError(T('The page did not answer.'), url); }
		});
	}

	function renderAll(apps, records, web) {
		var box = $('<div>');
		box.append(appsSection(apps, records));
		if (web) {
			var section = webSection(web.engines, web.wiki);
			if (section) { box.append(section); }
		}
		return box;
	}

	function noEnginesNote(type) {
		var text = (type === 'images') ? T('No switched-on engine offers image search.')
			: (type === 'videos' ? T('No switched-on engine offers video search.')
			: T('No search engines are on.'));
		return $('<div class="search_app_note"></div>')
			.append($('<span></span>').text(text))
			.append($('<button type="button" class="search_app_open_settings"></button>')
				.text(T('Choose search engines')));
	}

	function noEngines(type) {
		results().empty().append(noEnginesNote(type));
	}

	// Whether any switched-on engine can answer this vertical. The engine list
	// carries the vertical URLs, so an Images tab with only Wikipedia on says so
	// instead of asking a search it cannot run.
	function engineEnabled(type) {
		if (!state.engines) { return true; }
		type = type || 'web';
		return state.engines.some(function (e) {
			if (!e.enabled) { return false; }
			if (type === 'images') { return !!e.image_url; }
			if (type === 'videos') { return !!e.video_url; }
			return true;
		});
	}

	function loadEngines(draw) {
		$.getJSON('/manager/search/engines', function (data) {
			state.engines = (data && data.engines) || [];
			if (draw !== false) { renderEngines(); }
		}).fail(function () {
			if (draw !== false) { $('#search_app_engine_list').empty().append($('<div class="search_app_note"></div>').text(T('The engines did not load.'))); }
		});
	}

	function renderEngines() {
		var list = (state.engines || []).slice();
		var filter = $.trim(state.enginesFilter || '').toLowerCase();
		list.sort(function (a, b) {
			if (!!a.enabled !== !!b.enabled) { return a.enabled ? -1 : 1; }
			return String(a.name || a.id).localeCompare(String(b.name || b.id));
		});
		var box = $('#search_app_engine_list').empty();
		var shown = 0;
		$.each(list, function (i, engine) {
			var hay = (engine.name + ' ' + engine.id + ' ' + (engine.group || '') + ' ' + (engine.group_label || '')).toLowerCase();
			if (filter && hay.indexOf(filter) < 0) { return; }
			shown++;
			var row = $('<div class="search_app_engine_row"></div>').toggleClass('on', !!engine.enabled);
			row.append($('<input type="checkbox" class="search_app_engine_toggle">')
				.attr('data-id', engine.id).prop('checked', !!engine.enabled));
			row.append($('<span class="search_app_engine_name"></span>').text(engine.name || engine.id));
			if (engine.custom) {
				row.append($('<span class="search_app_engine_remove" title="' + T('Remove') + '"></span>')
					.attr('data-id', engine.id).text('\u00d7'));
			}
			else {
				row.append($('<span class="search_app_engine_group"></span>').text(engine.group_label || engine.group || ''));
			}
			box.append(row);
		});
		if (!shown) {
			box.append($('<div class="search_app_note"></div>').text(T('No engine matches that.')));
		}
	}

	function settingsOpen(open) {
		var root = $('#search_app');
		var next = (open === undefined) ? !root.hasClass('settings_open') : !!open;
		root.toggleClass('settings_open', next);
		if (next) { loadEngines(true); }
	}

	function run(full) {
		full = !!full;
		state.readerBack = null;
		var q = query();
		var tab = state.tab;
		var seq = ++state.seq;
		clearTimeout(state.timer);
		markTabs();
		// An explicit search closes the recommendation list; a quiet run from
		// typing leaves it up while the results underneath it update.
		if (full) { suggestClear(); }

		if (full && q.length >= 2) { recentSave(q, tab); }

		if (!q.length) {
			if (tab === 'ai') { renderThread(); return; }
			if (recentRender()) { return; }
			if (tab === 'apps') { note(T('Type a name to find an app.')); }
			else if (tab === 'media') { note(T('Type to search what you have watched and played')); }
			else if (tab === 'web') { note(T('Type a search and press Enter.')); }
			else { note(T('Type a name to search.')); }
			return;
		}

		if (tab === 'apps') {
			busy(T('Searching...'));
			// Two reads, one drawing: the apps that match and the house's own
			// records from the guide's find. Both carry the sequence guard and the
			// box is drawn only once both have answered, so neither can overwrite
			// the other or a newer search.
			var appsDone = false, recordsDone = false, appsFailed = false, appsList = [], records = null;
			var draw = function () {
				if (!appsDone || !recordsDone) { return; }
				if (seq !== state.seq) { return; }
				if (appsFailed && !appsList.length && !recordsPresent(records)) {
					note(T('The house did not answer.'));
					return;
				}
				results().empty().append(appsSection(appsList, records));
			};
			$.getJSON('/manager/search/apps', { search: q, device_uuid: deviceUuid() }, function (data) {
				appsDone = true;
				appsList = (data && data.apps) || [];
				draw();
			}).fail(function () {
				appsDone = true;
				appsFailed = true;
				appsList = [];
				draw();
			});
			$.getJSON('/manager/help/find', { q: q, device_uuid: deviceUuid() }, function (data) {
				recordsDone = true;
				records = data || null;
				draw();
			}).fail(function () {
				recordsDone = true;
				records = null;
				draw();
			});
			return;
		}

		if (tab === 'media') {
			busy(T('Searching...'));
			$.getJSON('/manager/search/media', { search: q, device_uuid: deviceUuid() }, function (data) {
				if (seq !== state.seq) { return; }
				results().empty().append(mediaSection((data && data.media) || []));
			}).fail(function () {
				if (seq === state.seq) { note(T('The house did not answer.')); }
			});
			return;
		}

		if (tab === 'all') {
			busy(T('Searching...'));
			// The All tab answers with the house's apps and records at once and
			// asks the engines only when the person loads the web (a full run).
			// Recommendations are drawn by the field's own timer, not here.
			var wantWeb = full && q.length >= 2 && engineEnabled();
			var allAppsDone = false, allRecordsDone = false, allAppsFailed = false;
			var allApps = [], allRecords = null, web = null;
			var drawAll = function () {
				if (!allAppsDone || !allRecordsDone) { return; }
				if (seq !== state.seq) { return; }
				if (allAppsFailed && !allApps.length && !recordsPresent(allRecords) && !web) {
					note(T('The house did not answer.'));
					return;
				}
				var box = renderAll(allApps, allRecords, web);
				if (!web) {
					if (wantWeb) {
						box.append($('<div class="search_app_note"></div>').text(T('Searching the web...')));
					}
					else if (q.length >= 2 && !engineEnabled()) {
						box.append(noEnginesNote());
					}
					else if (q.length >= 2) {
						box.append($('<button type="button" class="search_app_all_web"></button>')
							.text(T('Search the web for') + ' “' + q + '”'));
					}
				}
				results().empty().append(box);
			};
			$.getJSON('/manager/search/apps', { search: q, device_uuid: deviceUuid() }, function (data) {
				allAppsDone = true;
				allApps = (data && data.apps) || [];
				drawAll();
			}).fail(function () {
				allAppsDone = true;
				allAppsFailed = true;
				allApps = [];
				drawAll();
			});
			$.getJSON('/manager/help/find', { q: q, device_uuid: deviceUuid() }, function (data) {
				allRecordsDone = true;
				allRecords = data || null;
				drawAll();
			}).fail(function () {
				allRecordsDone = true;
				allRecords = null;
				drawAll();
			});
			if (wantWeb) {
				$.getJSON('/manager/search/web', { q: q, device_uuid: deviceUuid() }, function (data) {
					if (seq !== state.seq) { return; }
					web = { engines: (data && data.engines) || [], wiki: data && data.wiki };
					drawAll();
				}).fail(function () {
					if (seq !== state.seq) { return; }
					web = { engines: [], wiki: null };
					drawAll();
				});
			}
			return;
		}

		if (tab === 'web') {
			if (q.length < 2) { note(T('Type at least two letters.')); return; }
			if (!engineEnabled(state.webtype)) { noEngines(state.webtype); return; }
			var type = state.webtype;
			busy(type === 'images' ? T('Searching for images...')
				: (type === 'videos' ? T('Searching for videos...') : T('Searching the web...')));
			$.getJSON('/manager/search/web', { q: q, type: type, date: state.webdate, device_uuid: deviceUuid() }, function (data) {
				if (seq !== state.seq) { return; }
				var section = webSection((data && data.engines) || [], data && data.wiki, type);
				if (section) { results().empty().append(section); }
				else { noEngines(); }
			}).fail(function () {
				if (seq === state.seq) { note(T('The house did not answer.')); }
			});
			return;
		}

		// AI: one question per Enter, with the earlier turns as context. The
		// chosen model rides with the call; the window keeps the thread.
		var model = $('#search_app_ai_model').val() || '';
		var prior = state.messages.slice(-20);
		aiSay('user', q);
		$('#search_app_input').val('');
		var pending = $('<div class="search_app_msg search_app_msg_ai search_app_thinking"></div>').text(T('Thinking...'));
		results().find('.search_app_thread').append(pending);
		var box = results();
		if (box.length) { box.scrollTop(box[0].scrollHeight); }
		$.post('/manager/search/ai', { q: q, model: model, messages: JSON.stringify(prior), device_uuid: deviceUuid() }, function (data) {
			if (seq !== state.seq) { return; }
			pending.remove();
			if (!data || !data.ok || !data.answer) {
				aiSay('assistant', (data && data.error) || T('The AI did not answer.'));
				return;
			}
			aiSay('assistant', data.answer);
		}).fail(function () {
			if (seq === state.seq) { pending.remove(); aiSay('assistant', T('The AI did not answer.')); }
		});
	}

	// The Search window's own private padlock. The grant is the same device-wide
	// one Gallery, Music and Folders ask for: private apps and their records stay
	// out of every search until it is live, and the button then reads Lock.
	function privatePaint(unlocked) {
		state.privateUnlocked = !!unlocked;
		var button = $('#search_app_lock');
		if (button.length) {
			button.toggleClass('active', state.privateUnlocked)
				.attr('hint', state.privateUnlocked ? T('Lock') : T('Unlock'))
				.text(state.privateUnlocked ? T('Lock') : T('Unlock'));
		}
		webPaint();
		// A grant change answers the prompt, so the frame is no longer needed.
		$('#search_app_padlock').removeClass('open');
	}

	function privateShow(open) {
		$('#search_app_padlock').toggleClass('open', !!open);
	}

	function initialise() {
		var root = $('#search_app');
		if (!root.length) { return; }
		var tab = storedTab();
		state.webtype = storedWebType();
		state.webdate = storedWebDate();
		if (root.attr('data-ready') !== 'yes') {
			root.attr('data-ready', 'yes');
			saveTab(tab);
		}
		markTabs();
		privatePaint(root.attr('data-private-unlocked') === '1');
		// An empty query draws the tab's own hint; a query handed over by the
		// dock's magnifier is searched at once. The magnifier also sets the Apps
		// tab, so the query lands on the house's own records.
		aiModelRestore();
		loadEngines(false);
		run();
	}

	// `tab` lets the caller pick the context. The dock's magnifier passes 'apps'
	// because typing in #search is a house search; no tab keeps the context the
	// window last remembered (the start menu's Search icon).
	window.jawnosSearchAppOpen = function (search, tab) {
		var q = (search == null) ? '' : String(search);
		if (tab === 'all' || tab === 'apps' || tab === 'media' || tab === 'web' || tab === 'ai') { saveTab(tab); }
		$('#search_results').hide();
		$('#start_menu').hide();
		if (typeof pseudonymHomeHider === 'function') { pseudonymHomeHider(pseudonymHIntervals); }
		$.ajax({
			url: '/manager/search',
			type: 'GET',
			data: { q: q, timestamp: Date.now() },
			success: function (response) {
				if (typeof windowMaker === 'function') { windowMaker(response); }
				setTimeout(initialise, 40);
			}
		});
	};

	// The private grant opens and closes on the server; the universal padlock
	// code calls this so an open Search redraws with (or without) the private
	// rows. The name is its own: the dock's index refresh already owns
	// jawnosSearchRefresh.
	window.jawnosSearchWindowRefresh = function (opened) {
		if (!$('#search_app').length) { return; }
		// The grant's own message says whether it just opened or closed; a generic
		// redraw (a media lock elsewhere) leaves the button where it is.
		if (opened === 1) { privatePaint(true); }
		else if (opened === 0) { privatePaint(false); }
		var q = query();
		var listOpen = $('#search_app_suggest').hasClass('has_items');
		// The Web tab keeps the house's names in the recommendation list, not in
		// the results, so a private grant re-asks the Guide instead of spending an
		// engine call. An explicit unlock re-opens the list so the newly visible
		// private apps are named even though pressing the button closed it.
		if (state.tab === 'web') {
			if (q.length && (listOpen || opened === 1)) { recommend(q); }
			else { run(false); }
			return;
		}
		run(false);
		if (q.length && state.tab === 'all' && (listOpen || opened === 1)) { recommend(q); }
	};

	$(document).on('click', '#search_app_tabs .search_app_tab', function () {
		var tab = $(this).attr('data-tab') || 'all';
		saveTab(tab);
		run(true);
	});

	// The Web tab's pills pick the vertical. A change is a new search, so the
	// results (and the recommendations above them) are replaced at once.
	$(document).on('click', '#search_app_web_filter .search_app_subpill', function (e) {
		e.preventDefault();
		var type = $(this).attr('data-webtype') || 'web';
		if (type === state.webtype) { return; }
		saveWebType(type);
		webPaint();
		run(true);
	});

	$(document).on('change', '#search_app_web_date', function () {
		saveWebDate($(this).val() || '');
		webPaint();
		run(true);
	});

	$(document).on('click', '#search_app_gear', function (e) {
		e.preventDefault();
		settingsOpen();
	});

	$(document).on('click', '#search_app_engines_refresh', function (e) {
		e.preventDefault();
		loadEngines(true);
	});

	$(document).on('input', '#search_app_engine_filter', function () {
		state.enginesFilter = $(this).val() || '';
		renderEngines();
	});

	$(document).on('change', '.search_app_engine_toggle', function () {
		var id = $(this).attr('data-id');
		var on = $(this).is(':checked') ? 1 : 0;
		$.each(state.engines || [], function (i, engine) {
			if (engine.id === id) { engine.enabled = on; }
		});
		renderEngines();
		$.post('/manager/search/engines/toggle', { id: id, enabled: on }, function () {
			if (state.tab === 'web') { run(); }
		}).fail(function () { loadEngines(true); });
	});

	$(document).on('click', '.search_app_engine_remove', function (e) {
		e.preventDefault();
		e.stopPropagation();
		var id = $(this).attr('data-id');
		$.post('/manager/search/engines/remove', { id: id }, function () { loadEngines(true); });
	});

	$(document).on('click', '.search_app_open_settings', function (e) {
		e.preventDefault();
		settingsOpen(true);
	});

	$(document).on('input', '#search_app_input', function () {
		clearTimeout(state.timer);
		clearTimeout(state.suggestTimer);
		var q = query();
		if (state.tab === 'ai') {
			// the AI is asked on Enter, not on every letter, and typing must not
			// wipe the conversation under it
			suggestClear();
			return;
		}
		if (state.tab === 'web') {
			// The engines are only asked on Enter or Search. Typing offers
			// recommendations and nothing else; an empty field returns the recent
			// searches it has always shown.
			if (!q.length) { suggestClear(); run(false); return; }
			state.suggestTimer = setTimeout(function () { recommend(q); }, 220);
			return;
		}
		// All and Apps still search the house as you type, so their results stay
		// live; recommendations ride above them.
		state.timer = setTimeout(function () { run(false); }, 350);
		if (q.length >= 2) {
			state.suggestTimer = setTimeout(function () { recommend(q); }, 220);
		}
		else {
			suggestClear();
		}
	});

	$(document).on('click', '.search_app_suggest_row', function (e) {
		e.preventDefault();
		suggestionActivate($(this));
	});

	// A click anywhere outside the field and its recommendations closes them.
	$(document).on('click', function (e) {
		if (!$(e.target).closest('#search_app_bar, #search_app_suggest').length) { suggestClear(); }
	});

	// The Search button is the explicit search Enter already runs.
	$(document).on('click', '#search_app_go', function (e) {
		e.preventDefault();
		clearTimeout(state.timer);
		clearTimeout(state.suggestTimer);
		run(true);
	});

	// The All tab loads the engines only when the person asks; this row is the ask.
	$(document).on('click', '.search_app_all_web', function (e) {
		e.preventDefault();
		run(true);
	});

	// A recent search is one click away: it puts the words back in the field,
	// restores the tab it was run under, and searches again.
	$(document).on('click', '.search_app_recent', function (e) {
		e.preventDefault();
		var q = $(this).attr('data-q') || '';
		var tab = $(this).attr('data-tab') || '';
		if (tab === 'all' || tab === 'apps' || tab === 'media' || tab === 'web' || tab === 'ai') { saveTab(tab); }
		$('#search_app_input').val(q);
		run(true);
	});

	$(document).on('click', '#search_app_recent_clear', function (e) {
		e.preventDefault();
		recentStore([]);
		run(false);
	});

	$(document).on('keydown', '#search_app_input', function (e) {
		var rows = $('#search_app_suggest .search_app_suggest_row');
		if (e.keyCode == 40 && rows.length) { e.preventDefault(); suggestionMove(1); return; }
		if (e.keyCode == 38 && rows.length) { e.preventDefault(); suggestionMove(-1); return; }
		if (e.keyCode == 27 && rows.length) { e.preventDefault(); suggestClear(); return; }
		if (e.keyCode == 13) {
			e.preventDefault();
			clearTimeout(state.timer);
			clearTimeout(state.suggestTimer);
			var active = rows.filter('.is-active');
			if (active.length) { suggestionActivate(active.first()); return; }
			run(true);
		}
	});

	$(document).on('click', '.search_app_app', function () {
		var app = $(this).attr('app');
		if (app && typeof jawnosSearchOpen === 'function') { jawnosSearchOpen(app); }
	});

	// A media row plays its file in Music; it must not go through
	// jawnosSearchOpen like an app row, which would open a pseudo-app window.
	$(document).on('click', '.search_app_media', function () {
		var file = $(this).attr('file');
		if (file && typeof musicPlayFiles === 'function') { musicPlayFiles([file]); }
		else if (typeof jawnosSearchOpen === 'function') { jawnosSearchOpen('music'); }
	});

	$(document).on('click', '.search_app_web', function (e) {
		e.preventDefault();
		if ($(e.target).closest('.search_app_read').length) { return; }
		var url = $(this).attr('href');
		if (!url) { return; }
		if (typeof internetLaunch === 'function') { internetLaunch(url, 'browse', '', ''); }
		else { window.open(url, '_blank'); }
	});

	// Read here fetches the page into the window; the row itself still opens the
	// Browser, so the two routes stay distinct.
	$(document).on('click', '.search_app_read', function (e) {
		e.preventDefault();
		e.stopPropagation();
		openReader($(this).attr('data-url') || '');
	});

	// The window's own padlock, beside the gear. Unlock opens the private frame
	// and asks for the same print the media apps use; Lock drops the grant and
	// redraws every surface, exactly as the Security panel's Hide does.
	$(document).on('click', '#search_app_lock', function (e) {
		e.preventDefault();
		if (state.privateUnlocked) {
			var done = function () {
				if (typeof jawnosPrivateRefresh === 'function') { jawnosPrivateRefresh(0); }
				else { privatePaint(false); window.jawnosSearchWindowRefresh(0); }
			};
			if (typeof jawnosMediaLockApp === 'function') { jawnosMediaLockApp('private', done); }
			else {
				var tab = (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '';
				$.post('/manager/security/media_lock', { app: 'private', device_uuid: deviceUuid(), browser_tab_id: tab }, done);
			}
			return;
		}
		privateShow(true);
		if (typeof padlockAskPhone === 'function') { padlockAskPhone('private', deviceUuid()); }
	});

	$(document).on('click', '#search_app_padlock_close', function (e) {
		e.preventDefault();
		privateShow(false);
	});

	// Unlock private asks the paired phone for a print, the same door Gallery,
	// Music and Folders use; the grant is device-wide, so the window re-runs
	// when jawnosPrivateRefresh fires.
	$(document).on('click', '.search_app_unlock', function (e) {
		e.preventDefault();
		if (typeof padlockAskPhone === 'function') {
			var button = $(this);
			padlockAskPhone('private', (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '');
			button.text(T('Waiting for the phone...')).prop('disabled', true);
		}
	});

	$(document).on('click', '#search_app_reader_back', function (e) {
		e.preventDefault();
		if (state.readerBack != null) {
			results().html(state.readerBack);
			state.readerBack = null;
		}
		else { run(false); }
	});

	// A link inside a fetched page goes to the Browser, never navigating the
	// manager's own window.
	$(document).on('click', '.search_app_reader_body a[href]', function (e) {
		e.preventDefault();
		var href = $(this).attr('href');
		if (href && typeof internetLaunch === 'function') { internetLaunch(href, 'browse', '', ''); }
		else if (href) { window.open(href, '_blank'); }
	});

	$(document).on('change', '#search_app_ai_model', function () {
		try { localStorage.setItem(AI_MODEL_KEY, $(this).val() || ''); } catch (e) {}
	});

	function clearThread() {
		state.messages = [];
		renderThread();
		$('#search_app_input').val('').focus();
	}

	$(document).on('click', '#search_app_ai_new, #search_app_ai_clear', function (e) {
		e.preventDefault();
		clearThread();
	});

	// Copy the thread into the Pen as a conversation of its own, then open the
	// Pen on it. The Search copy is cleared because the words now live there.
	$(document).on('click', '#search_app_ai_pen', function (e) {
		e.preventDefault();
		if (!state.messages.length) { return; }
		var button = $(this);
		button.prop('disabled', true);
		var model = $('#search_app_ai_model').val() || '';
		$.post('/manager/search/ai/pen', { messages: JSON.stringify(state.messages), model: model }, function (data) {
			if (!data || !data.ok) {
				button.prop('disabled', false);
				note((data && data.error) || T('The Pen could not take the conversation.'));
				return;
			}
			state.messages = [];
			renderThread();
			$('#search_app_input').val('');
			if (typeof mailMaker === 'function') { mailMaker(null, 'pen', $('.wind[app="pen"]').first()[0] || null); }
			else if (typeof jawnosSearchOpen === 'function') { jawnosSearchOpen('pen'); }
		}).fail(function () {
			button.prop('disabled', false);
			note(T('The Pen could not take the conversation.'));
		});
	});

	$(document).on('click', '#search_app_toggle', function (e) {
		e.preventDefault();
		window.jawnosSearchAppOpen($('#search').val() || '');
	});

	// A window restored by the window manager draws the saved tab and query.
	$(document).on('focusin click', '#search_app', function () {
		if ($('#search_app').attr('data-ready') !== 'yes') { initialise(); }
	});
} )();

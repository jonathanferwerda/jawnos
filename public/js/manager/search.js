// Search is one window with four contexts: All (the house's apps and records,
// with the web loaded on request), Apps (the house's appointments and apps), Web
// (the engines that are switched on), and AI (a conversation with the model
// chosen in its own row). Only the active tab is asked, and the tab is
// remembered, so a search never mixes the four. A web result opens the JawnOS
// Browser - the Search window itself stays where it is. The gear on the tabs row
// opens the engine settings (searchable, enabled engines first) and a Browser
// button can add a site. An empty field offers the searches last run.
( function () {
	if (window.jawnosSearchAppOpen) { return; }

	function T(text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; }

	// The screen the private grant belongs to. The server falls back to the
	// session, but naming it makes the same grant answer on every manager page.
	function deviceUuid() {
		return (typeof jawnDeviceUuid === 'function') ? (jawnDeviceUuid() || '') : '';
	}

	var TAB_KEY = 'jawnos_search_tab';
	var AI_MODEL_KEY = 'jawnos_search_ai_model';
	var RECENT_KEY = 'jawnos_search_recent';
	var state = { tab: 'all', seq: 0, timer: null, suggestTimer: null, engines: null, enginesFilter: '', messages: [], readerBack: null };

	function storedTab() {
		var tab = '';
		try { tab = localStorage.getItem(TAB_KEY) || ''; } catch (e) { tab = ''; }
		return (tab === 'all' || tab === 'apps' || tab === 'web' || tab === 'ai') ? tab : 'all';
	}

	function saveTab(tab) {
		state.tab = tab;
		try { localStorage.setItem(TAB_KEY, tab); } catch (e) {}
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

	// The last searches, newest first, deduped by the words and the tab they were
	// run under. Only an explicit search (Enter, a tab, a chip) is kept, never a
	// half-typed one, so the list is worth clicking.
	function recentSave(q, tab) {
		if (tab !== 'all' && tab !== 'apps' && tab !== 'web') { return; }
		var out = [{ q: q, tab: tab }];
		$.each(recentLoad(), function (i, entry) {
			if (entry && entry.q && (entry.q !== q || entry.tab !== tab)) {
				out.push({ q: entry.q, tab: entry.tab || '' });
			}
		});
		if (out.length > 10) { out = out.slice(0, 10); }
		recentStore(out);
	}

	function recentRender() {
		var list = $.grep(recentLoad(), function (entry) { return entry && entry.q; });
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
		$('#search_app').toggleClass('ai_mode', state.tab === 'ai');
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

	// Wikipedia title suggestions ride under the field while the person types.
	function chipClear() {
		var box = $('#search_app_suggest');
		if (box.length) { box.empty(); }
	}

	function renderChips(list) {
		var box = $('#search_app_suggest');
		if (!box.length) { return; }
		box.empty();
		$.each(list || [], function (i, title) {
			var text = (title == null) ? '' : String(title);
			if (!text.length) { return; }
			box.append($('<button type="button" class="search_app_chip"></button>')
				.attr('data-title', text).text(text));
		});
	}

	// A cheap title lookup while typing: the same route asked with suggest=1, so it
	// answers titles (and a wiki card) without running the engines. The reply is
	// drawn only if the field still holds the text that was sent, so a slow answer
	// cannot replace a newer one or a query the person has already changed.
	function suggest(q) {
		$.getJSON('/manager/search/web', { q: q, suggest: 1 }, function (data) {
			if ((state.tab !== 'web' && state.tab !== 'all') || query() !== q) { return; }
			renderChips((data && data.suggestions) || []);
		});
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

	function webSection(engines, wiki) {
		var box = $('<div>');
		var card = wikiCard(wiki);
		if (card) { box.append(card); }
		var any = !!card;
		$.each(engines || [], function (i, engine) {
			box.append($('<div class="search_app_engine"></div>')
				.text(engine.name + (engine.error ? ' - ' + engine.error : '')));
			$.each(engine.results || [], function (j, item) {
				any = true;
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
				box.append(row);
			});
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

	function noEnginesNote() {
		return $('<div class="search_app_note"></div>')
			.append($('<span></span>').text(T('No search engines are on.')))
			.append($('<button type="button" class="search_app_open_settings"></button>')
				.text(T('Choose search engines')));
	}

	function noEngines() {
		results().empty().append(noEnginesNote());
	}

	function engineEnabled() {
		if (!state.engines) { return true; }
		return state.engines.some(function (e) { return !!e.enabled; });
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
		if (tab !== 'web') { chipClear(); }

		if (full && q.length >= 2) { recentSave(q, tab); }

		if (!q.length) {
			if (tab === 'ai') { renderThread(); return; }
			if (recentRender()) { return; }
			if (tab === 'apps') { note(T('Type a name to find an app.')); }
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

		if (tab === 'all') {
			busy(T('Searching...'));
			// The All tab answers with the house's apps and records at once and
			// asks the engines only when the person loads the web (a full run). It
			// still asks for title chips cheaply so a Wikipedia title can be picked.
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
			if (q.length >= 2) { suggest(q); }
			if (wantWeb) {
				$.getJSON('/manager/search/web', { q: q }, function (data) {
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
			if (!engineEnabled()) { noEngines(); return; }
			busy(T('Searching the web...'));
			$.getJSON('/manager/search/web', { q: q }, function (data) {
				if (seq !== state.seq) { return; }
				var section = webSection((data && data.engines) || [], data && data.wiki);
				if (section) { results().empty().append(section); }
				else { noEngines(); }
				renderChips((data && data.suggestions) || []);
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

	function initialise() {
		var root = $('#search_app');
		if (!root.length) { return; }
		var tab = storedTab();
		if (root.attr('data-ready') !== 'yes') {
			root.attr('data-ready', 'yes');
			saveTab(tab);
		}
		markTabs();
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
		if (tab === 'all' || tab === 'apps' || tab === 'web' || tab === 'ai') { saveTab(tab); }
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
	window.jawnosSearchWindowRefresh = function () {
		if ($('#search_app').length) { run(false); }
	};

	$(document).on('click', '#search_app_tabs .search_app_tab', function () {
		var tab = $(this).attr('data-tab') || 'all';
		saveTab(tab);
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
			chipClear();
			return;
		}
		state.timer = setTimeout(function () { run(false); }, 350);
		if (state.tab !== 'web') { chipClear(); return; }
		// Suggestions debounce on their own short timer so a title can appear
		// before the engines are asked.
		if (q.length >= 2) {
			state.suggestTimer = setTimeout(function () { suggest(q); }, 250);
		}
		else {
			chipClear();
		}
	});

	$(document).on('click', '.search_app_chip', function (e) {
		e.preventDefault();
		var title = $(this).attr('data-title') || $(this).text();
		$('#search_app_input').val(title);
		chipClear();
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
		if (tab === 'all' || tab === 'apps' || tab === 'web' || tab === 'ai') { saveTab(tab); }
		$('#search_app_input').val(q);
		run(true);
	});

	$(document).on('click', '#search_app_recent_clear', function (e) {
		e.preventDefault();
		recentStore([]);
		run(false);
	});

	$(document).on('keydown', '#search_app_input', function (e) {
		if (e.keyCode == 13) {
			e.preventDefault();
			clearTimeout(state.timer);
			run(true);
		}
	});

	$(document).on('click', '.search_app_app', function () {
		var app = $(this).attr('app');
		if (app && typeof jawnosSearchOpen === 'function') { jawnosSearchOpen(app); }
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
			if (typeof mailMaker === 'function') { mailMaker(null, 'pen'); }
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

// Internet gathers the two ways the house reaches the web: Web, the pages the
// server fetched and can measure, and Browse, a real browser that runs as a
// native window (desktop) or activity (Android) because a live page cannot be
// nested inside the manager's own WebView. Browse reports what it saw here, so
// site-time and a page measure both start in this window.
//
// One Internet window, one view slot: the tab it is on, the address typed in
// Browse, and each pane's scroll. The saved pages, the site usage rows and the
// site-to-app mapping are the server's records and stay shared, so every window
// reads the same list while each keeps its own place in it.
( function () {
	if (window.internetTab) { return; }

	var internetWindows = {};
	var internetWindowCurrent = '';

	function internetNewState() {
		return { tab: 'web', url: '', scrollWeb: 0, scrollBrowse: 0 };
	}

	// Resolve the `.wind` a node lives in, or the window an id / timestamp names.
	function internetWind(el) {
		var node = null;
		if (el && el.jquery) { node = el[0] || null; }
		else if (el && el.nodeType) { node = el; }
		else if (typeof el === 'string' || typeof el === 'number') {
			var key = String(el);
			node = document.getElementById(key) || document.getElementById('window_' + key);
		}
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

	function internetFrontWindow() {
		var pick = $();
		var z = -Infinity;
		$('.wind[app="internet"]').each(function() {
			var v = $(this);
			if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
			var n = parseInt(v.css('z-index'), 10);
			if (isNaN(n)) { n = 0; }
			if (!pick.length || n >= z) { z = n; pick = v; }
		});
		return pick.length ? pick : $('.wind[app="internet"]').last();
	}

	function internetWindowNow() {
		if (internetWindowCurrent) {
			var current = document.getElementById(internetWindowCurrent);
			if (current) { return $(current); }
		}
		var front = internetFrontWindow();
		if (front.length) { internetWindowCurrent = String(front.attr('id') || ''); }
		return front;
	}

	function internetWindowResolve(el) {
		var w = internetWind(el);
		if (w.length) { return w; }
		return internetWindowNow();
	}

	// Every entry point (a tab press, an address, a restore) binds the window it
	// answers for; the `.wind` id keeps two windows' tabs and scroll apart.
	function internetWindowBind(el) {
		var w = internetWindowResolve(el);
		internetWindowCurrent = w.length ? String(w.attr('id') || '') : '';
		return w;
	}

	function internetState(el) {
		var w = internetWind(el);
		if (!w.length) { w = internetWindowNow(); }
		var id = w.length ? String(w.attr('id') || '') : '';
		if (!id) { return null; }
		if (!Object.prototype.hasOwnProperty.call(internetWindows, id)) { internetWindows[id] = internetNewState(); }
		return internetWindows[id];
	}

	function internetSelect(el, selector) {
		var w = internetWind(el);
		if (!w.length) { w = internetWindowResolve(el); }
		if (!w.length) { return $(); }
		if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
		return w.find(selector);
	}

	function internetEachWindow(fn) {
		$('.wind[app="internet"]').each(function() { fn($(this)); });
	}

	function internetWindowIdFromHtml(html) {
		var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
		return match ? match[1] : '';
	}

	// A remembered tab is one page-wide key while a single Internet is open, and
	// one key per window once a second is open, so two views do not overwrite
	// each other's place.
	function internetTabKey(win) {
		var w = internetWind(win) || internetWindowNow();
		return ($('.wind[app="internet"]').length > 1 && w.length) ? 'internet_tab_' + w.attr('id') : 'internet_tab';
	}

	window.internetTab = function (name, el) {
		var win = internetWindowBind(el);
		var st = internetState(win);
		if (!st) { return; }
		name = (name === 'browse') ? 'browse' : 'web';
		st.tab = name;
		try { localStorage.setItem(internetTabKey(win), name); } catch (e) {}
		internetSelect(win, '.internet_tab').removeClass('selected');
		internetSelect(win, '.internet_tab[data-internet-tab="' + name + '"]').addClass('selected');
		internetSelect(win, '.internet_pane').hide();
		var pane = internetSelect(win, '#internet_' + name).show();
		if (pane.length) {
			var top = (name === 'browse') ? st.scrollBrowse : st.scrollWeb;
			pane[0].scrollTop = top || 0;
		}
		if (name === 'browse') { window.internetLoadSites(win); }
	};

	window.internetDuration = function (ms) {
		ms = parseInt(ms, 10) || 0;
		var s = Math.round(ms / 1000);
		if (s < 60) { return s + 's'; }
		var m = Math.floor(s / 60);
		if (m < 60) { return m + 'm'; }
		var h = Math.floor(m / 60);
		return h + 'h ' + ('0' + (m % 60)).slice(-2) + 'm';
	};

	window.internetAppTitle = function (apps, app) {
		for (var i = 0; i < (apps || []).length; i++) {
			if (apps[i].app === app) { return apps[i].title || app; }
		}
		return app;
	};

	// The native browser is the only surface that can count a site and pick an
	// element. A plain browser still opens the page, but nothing is timed there.
	window.internetLaunch = function (url, mode, app, uuid) {
		url = url || '';
		mode = mode || 'browse';
		app = app || '';
		uuid = uuid || '';
		if (window.JawnBrowse && typeof window.JawnBrowse.open === 'function') {
			window.JawnBrowse.open(url, mode, app, uuid);
			return true;
		}
		if (mode === 'measure') {
			jawnosAlertText('Measuring a live page needs the installed JawnOS app.');
			return false;
		}
		if (url) { window.open(url, '_blank'); }
		return false;
	};

	window.internetGo = function (el) {
		var win = internetWindowBind(el);
		var input = internetSelect(win, '#internet_url');
		var url = (input.val() || '').trim();
		// Open browser with nothing typed goes to the house site, so the button
		// always has somewhere to go; a bare word gets https:// below.
		if (!url) { url = 'https://jawnos.ca'; }
		var st = internetState(win);
		if (st) { st.url = url; }
		if (!/^[a-z]+:\/\//i.test(url)) { url = 'https://' + url; }
		window.internetLaunch(url, 'browse', '', '');
	};

	window.internetOpenSaved = function (el, mode) {
		var row = $(el).closest('.internet_saved');
		window.internetLaunch(row.attr('data-url'), mode, row.attr('data-app'), row.attr('data-uuid'));
	};

	window.internetOpenWeb = function () {
		$.ajax({
			url: '/manager/web',
			type: 'GET',
			data: { timestamp: Date.now() },
			success: function (response) { if (typeof windowMaker === 'function') { windowMaker(response); } }
		});
	};

	// Domains the browser counted (and the saved pages as bookmarks), each with
	// the app it belongs to. The domain opens the browser; the app opens its
	// appointment. A select beside each row assigns or clears the mapping.
	// The rows are server truth; each window draws its own copy of them.
	window.internetLoadSites = function (win) {
		var targets = [];
		var one = internetWind(win);
		if (one.length) { targets.push(one); }
		else { internetEachWindow(function(w) { targets.push(w); }); }
		targets = $.grep(targets, function(w) { return internetSelect(w, '#internet_sites').length > 0; });
		if (!targets.length) { return; }
		$.getJSON('/manager/internet/sites', function (data) {
			var apps = (data && data.apps) || [];
			var sites = (data && data.sites) || [];
			window.internetApps = apps;
			$.each(targets, function (n, w) {
				var body = internetSelect(w, '#internet_sites tbody').empty();
				internetSelect(w, '#internet_usage_none').toggle(sites.length === 0);
				$.each(sites, function (i, site) {
					var row = $('<tr>');
					row.append($('<td>').append(
						$('<a href="#">').addClass('internet_site_open').attr('data-url', site.url || ('https://' + site.domain + '/')).text(site.domain)
					));
					var appCell = $('<td>');
					if (site.app) {
						appCell.append($('<a href="#">').addClass('internet_site_app').attr('data-app', site.app)
							.text(window.internetAppTitle(apps, site.app)));
						appCell.append(' ');
					}
					// Type to find the app this site belongs to. The old select listed
					// every app the house knew in one long menu; the box filters the
					// same catalogue as you type, and a dash clears the mapping.
					var picker = $('<span class="internet_site_picker"></span>');
					picker.append($('<input type="text" autocomplete="off">')
						.addClass('internet_site_app_input themed_input')
						.attr('data-domain', site.domain)
						.attr('placeholder', window.internetAppTitle(apps, site.app) || 'App'));
					picker.append($('<div class="internet_app_results"></div>'));
					appCell.append(picker);
					row.append(appCell);
					row.append($('<td>').text(window.internetDuration(site.total_ms)));
					row.append($('<td>'));
					row.appendTo(body);
				});
			});
		});
	};

	$(document).on('click', '.internet_site_open, .internet_open_url', function (e) {
		e.preventDefault();
		window.internetLaunch($(this).attr('data-url'), 'browse', '', '');
	});

	$(document).on('click', '.internet_site_app, .internet_open_app', function (e) {
		e.preventDefault();
		var app = $(this).attr('data-app');
		if (app && typeof appointmentGrabber === 'function') { appointmentGrabber(app); }
	});

	$(document).on('input', '.internet_site_app_input', function () {
		var input = $(this);
		var box = input.siblings('.internet_app_results');
		var q = $.trim(input.val() || '').toLowerCase().replace(/_/g, ' ');
		var apps = window.internetApps || [];
		var shown = 0;
		box.empty();
		// a dash is the way to clear the mapping; picking an app replaces it
		box.append($('<div class="internet_app_result internet_app_clear">')
			.attr('data-app', '').text('-'));
		$.each(apps, function (i, entry) {
			if (shown >= 12) { return false; }
			var hay = (entry.app + ' ' + (entry.title || '')).toLowerCase().replace(/_/g, ' ');
			if (q && hay.indexOf(q) < 0) { return; }
			box.append($('<div class="internet_app_result">').attr('data-app', entry.app)
				.text(entry.title || entry.app));
			shown++;
		});
		box.show();
	});

	// mousedown, not click: the input's blur happens first on a phone and would
	// take the list away before the press landed
	$(document).on('mousedown', '.internet_app_result', function (e) {
		e.preventDefault();
		var row = $(this).closest('tr');
		var input = row.find('.internet_site_app_input');
		var domain = input.attr('data-domain') || '';
		var app = $(this).attr('data-app') || '';
		var win = internetWind(input);
		row.find('.internet_app_results').hide();
		$.post('/manager/internet/site/app', { domain: domain, app: app }, function () {
			window.internetLoadSites(win);
		});
	});

	$(document).on('keydown', '.internet_site_app_input', function (e) {
		var box = $(this).siblings('.internet_app_results');
		if (e.keyCode == 27) { box.hide(); return; }
		if (e.keyCode != 13) { return; }
		e.preventDefault();
		box.find('.internet_app_result').first().trigger('mousedown');
	});

	$(document).on('focusout', '.internet_site_app_input', function () {
		var box = $(this).siblings('.internet_app_results');
		setTimeout(function () { box.hide(); }, 150);
	});

	$(document).on('input', '#internet_url', function () {
		var st = internetState(this);
		if (st) { st.url = $(this).val() || ''; }
	});

	$(document).on('scroll', '.internet_pane', function () {
		var st = internetState(this);
		if (!st) { return; }
		if (this.id === 'internet_browse') { st.scrollBrowse = this.scrollTop || 0; }
		else { st.scrollWeb = this.scrollTop || 0; }
	});

	$(document).on('click', '#internet_toggle', function () {
		var timestamp = Date.now();
		$.ajax({
			url: '/manager/internet',
			type: 'GET',
			data: { timestamp: timestamp, user_agent: navigator.userAgent },
			success: function (response) {
				var id = internetWindowIdFromHtml(response);
				if (typeof windowMaker === 'function') { windowMaker(response); }
				var win = id ? $('#' + id) : $('.wind[app="internet"]').last();
				var st = internetState(win);
				if (st) {
					var tab = 'web';
					try { tab = localStorage.getItem(internetTabKey(win)) || 'web'; } catch (e) { tab = 'web'; }
					st.tab = (tab === 'browse') ? 'browse' : 'web';
					st.url = '';
					st.scrollWeb = 0;
					st.scrollBrowse = 0;
					internetWindowBind(win);
					window.internetTab(st.tab, win);
				}
			}
		});
	});
} )();

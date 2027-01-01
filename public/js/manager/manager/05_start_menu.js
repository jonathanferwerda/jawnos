$(document).on('click', '.manager_search_result', function() {
	jawnosSearchOpen($(this).attr('app'));
});


$(document).on('click', '.search_toggle', function(i,e) {
	// on a side dock the input rides hidden: the first press calls it out, and
	// only a press with the input showing runs the search itself. A button that
	// rides the taskbar has its input in sight already, so it just searches.
	if (typeof jawnosSideDock == 'function' && jawnosSideDock() && $(this).closest('#pseudonym_home').length > 0 && !jawnosSideSearchVisible()) {
		jawnosSideSearchShow(1);
		return;
	}
	// The magnifier opens the Search app: one window with the Apps, Web and AI
	// contexts. Typing in #search is a house search, so this press lands on the
	// Apps tab; the dock's own dropdown stays while typing.
	var search = $('#search').val() || '';
	localStorage.setItem('lastSearchTime', Date.now());
	localStorage.setItem('search', search);
	$('#search_results').html('').hide();
	if (typeof window.jawnosSearchAppOpen === 'function') {
		window.jawnosSearchAppOpen(search, 'apps');
	}
});

$(document).on('click', '.search_engine_grabber', function() {

	var name = $(this).attr('name');
	var timestamp = Date.now();
	var search = $(this).attr('search') || $('#search').val();
	var website = $(this).attr('url') + search;
	var view = $(this).attr('view');
	$.ajax({
		url: '/manager/search_engine_grabber',
		type: 'GET',
		data: { app: name, search: search, view: view, website: website, timestamp: timestamp },
		success: function(response) {
			centreViewWriter(response);
			
		}
	});
});

$(document).on('click', '.torch_toggle', function() {
	var torch = localStorage.getItem('torch_status') || 'off';
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/torch',
		type: 'GET',
		data: { torch: torch, timestamp: timestamp },
		success: function(response) {

			localStorage.setItem('torch_status', response);
		}
	});
});




$(document).on('click','.file_toggle',function() {
	var detail = $(this).closest('.appointment_detail');
	var appointment = $(this).closest('.appointment');
	var app = appointment.attr('app');
	var file = $(this).attr('file');
	var timestamp = $(this).attr('timestamp');

	$.ajax({
		url:'/manager/file_open',
		type:'GET',
		data: { file: file, timestamp: timestamp, app: app },
		success: function(response) {

			detail.find('.detail_image').attr('src', response.filepath);

		}
	});
});

$(document).on('click', '.share', function() {
	var image = $(this);
	var src = image.attr('file');
	var type = image.attr('type');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/share',
		type: 'GET',
		data: { src: src, type: type, timestamp: timestamp },
		success: function(response) {
		}
	});
});



$(document).on('click', '.close_all', function() {
	close_all();
});

// Old callers and templates still say fuck_you; it is close_all now.
$(document).on('click', '.fuck_you', function() {
	close_all();
});

function fuck_you() { return close_all(); }

var lastClose = Date.now();
function close_all() {
	var timestamp = Date.now();
	if (timestamp < (lastClose + 1000)) {
		return;
	}
	lastClose = Date.now();
	var bt = $('#browser_toggle');
	$('#search').val('');
	// Close each window through its own close path so its app lets go (Music's
	// player and Android keepalive, Terminal's views, the server's window_closer
	// and media lock), then finish a farewell at once. A bare `.wind` remove left
	// those running with no window on the page: the house roster still reported
	// the window and the phone stayed hot. A window with no close button falls
	// through to the shared teardown.
	var winds = $('.wind').toArray();
	$.each(winds, function(i, el) {
		var win = $(el);
		var button = win.find('.close_button').last();
		if (button.length) { button.trigger('click'); }
		if (el.jawnosCloseEnd) { el.jawnosCloseEnd(); }
		if (document.documentElement.contains(el)) {
			var ts = win.attr('timestamp');
			if (ts && typeof windowCloseTearDown == 'function') { windowCloseTearDown(ts, win); }
			else { win.remove(); }
		}
	});
	// A player can outlive a window removed without its teardown (an older
	// clear, a torn-out node); once no window is left let every app registry
	// hook clean its ghosts too, so a detached Music player stops and releases
	// its keepalive.
	if (typeof jawnosAppTeardown == 'object' && jawnosAppTeardown) {
		$.each(jawnosAppTeardown, function(app, fn) {
			try { if (typeof fn == 'function') { fn(); } } catch (e) { }
		});
	}
	$.each(['#left_view', '.cord', '.manager_search_result'],function(i,v) {
		$(v).remove();
	});
	$.each(['#configure_balloon','#mail_sidebar_container', '#soundroom_sidebar_container', '#grapple', '#search_results', '#start_menu_search_results'],function(i,v) {
		$(v).hide();
	});
	$('.typewriter').remove();
	$.each(heartbeat, function(i,v) {
		clearInterval(heartbeat[i]);
	});
	websocketStop();
	mailWebSocketStop();
	inputClose();
	jpStop();
	twirlRunning = false;
	startMenuCloser(0);
	$('#taskbar_windows').html('');
	$('#time_machine').val('');
	$('#timeshift').val('');
	jawnosAlertClose();
	$('.dot').hide();
	$('.window_icon').remove();
	localStorage.setItem('timeshift', '0');
	localStorage.setItem('time_machine','');
	sessionStorage.setItem('window_storage', '{}');
	// Drop this machine's house rosters too: the switcher and the Guide read
	// them, so they must not keep naming the windows just cleared.
	if (typeof jawnosWorkspaceRosterClear == 'function') { jawnosWorkspaceRosterClear(); }
	else if (typeof jawnosWorkspaceRosterPush == 'function') { jawnosWorkspaceRosterPush(); }
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/close_all',
		type: 'POST',
		data: { timestamp: timestamp, browser_tab_id: sessionStorage.getItem('browser_tab_id') || '' }
	});
}

$(document).on('click', '#start_menu_toggle', function(e) {
	// a click with no pointer travel is the keyboard's own (detail 0), and opens
	// the menu with the filter - or the selected page tab - already focused
	startMenuToggle({ detail: e.detail });
});

// A start button copied into an added bar has no id; it answers the same menu.
$(document).on('click', '.start_menu_toggle_copy', function(e) {
	e.preventDefault();
	startMenuToggle({ detail: e.detail });
});

$(document).on('click', '.start_menu_menu', function() {
	var menu = $(this).attr('menu');
	localStorage.setItem('start_menu_menu', menu);
	$('#start_menu').attr('toggled', 'closed');
	startMenuToggle({ source: 'menu' });
});

$(document).on('click', '.jonathan, .start_menu_list', function() {
	// the toggle answers for itself in its own handler; closing here too would
	// undo what that handler has just opened
	if ($(this).closest('#start_menu_toggle, .start_menu_toggle_copy').length) { return; }
	// a start-menu row opening an appointment beats while the window comes up
	if ($(this).hasClass('start_menu_list') && typeof jawnosLoadingPulse == 'function') { jawnosLoadingPulse($(this)); }
	if (jawnosStartMenuOpen()) {
		startMenuToggle();
	}
});

// Stage answers its window as JSON (`{ window: ... }`), like Sound, so the
// generic app path (which expects the page's HTML) cannot open it. The page
// markup arrives here; stage.js fills the editor and the run results.
function stageOpener(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/stage',
		type: 'GET',
		data: { timestamp: timestamp, user_agent: navigator.userAgent },
		success: function(response) {
			if (!response) { return; }
			windowMaker(response.window || response);
			if (typeof stageInit === 'function') { stageInit(); }
		}
	});
}

$(document).on('click', '#stage_toggle, .stage_toggle', function() {
	stageOpener();
});

// A device card on the System page opens Process Monitor's History on that
// machine or board for the last week (docs/power-log.md). The card names a
// peer by its signatorial; a board carries its chip id in device. The Go
// button on a peer card owns its own press and still opens that Manager.
$(document).on('click', '.power_history_open', function(e) {
	if (e && e.target && $(e.target).closest('.level_go').length) { return; }
	var machine = $(this).attr('machine') || '';
	var device = $(this).attr('device') || '';
	if (jawnosStartMenuOpen()) { startMenuToggle(); }
	if (typeof monitorOpener === 'function') {
		monitorOpener({ target: device ? '' : machine, device: device, view: 'history' });
	}
	else if (typeof appWindowOpener === 'function') {
		appWindowOpener('process_monitor', Date.now(), { visible: 'yes' });
	}
});

// Running, Upcoming and Expiring are read from live appointment rows, so the
// markup kept from the last open is already history by the next one.
function startMenuLivePage(menu) {
	return menu === 'run' || menu === 'up' || menu === 'exp';
}

function startMenuToggle(data) {
	if (typeof data == 'undefined') { data = {}; }
	var source = data['source'];
	// a click the keyboard made carries no pointer detail; it opens onto the
	// filter so the person can type straight away
	var keyboard = (data['detail'] === 0);
	// A computer opens the menu with the search under the caret too, so the first
	// keystroke after a mouse press is the query. A phone keeps the menu as it
	// was: focusing the field there would raise its soft keyboard on a mere open.
	// A tab press or a refresh (a named source) only swaps the open menu's page,
	// so it must not take the caret away from where the person already is.
	var focus_on_open = !source && (keyboard || startMenuSearchOnOpen());
	var st = $('#start_menu_toggle');
	var start_menu = $('#start_menu');
	var menu = localStorage.getItem('start_menu_menu') || '';
	clearTimeout(startMenuTimeout);
	if (jawnosStartMenuOpen(start_menu) && !source) {
		startMenuCloser(0);
		st.attr('toggled', 'closed');
		if (focused_input.is(':visible')) {
		//	focused_input.focus();
		}
	}
	else {
		// The menu's html is kept per tab: reopening a tab puts the same markup back
		// instead of fetching again. Every fetch re-stamps every icon with the moment
		// it ran, so a fresh fetch pulled every picture over again on every open - the
		// flash. A press on a tab (source 'menu') is the refresh, and always fetches.
		if (!source && !startMenuLivePage(menu) && startMenuHtml[menu]) {
			startMenuRender(startMenuHtml[menu], st);
			if (focus_on_open) { startMenuFocusInitial(); }
			return;
		}
			$.ajax({
				url: '/manager/start_menu',
				type: 'GET',
				data: { menu: menu },
				// The route answers JSON; say so instead of letting the shim (or a
				// missing Content-Type) hand back a string whose .html is undefined
				// (job 00000661).
				dataType: 'json',
				success: function(response) {
					if (response && response.html) {
						// The server resolves an empty menu to this install's default
						// (the app list, on a new install and afterwards), so the cache
						// and the saved choice follow what was actually drawn.
						var shown = response.menu || menu || '';
						if (shown && !localStorage.getItem('start_menu_menu')) {
							localStorage.setItem('start_menu_menu', shown);
						}
						startMenuHtml[shown] = response.html;
						startMenuRender(response.html, st);
						if (focus_on_open) { startMenuFocusInitial(); }
					}
					else {
						startMenuShowShipped(st, focus_on_open);
					}
				},
				error: function() {
					// No markup came back: show the panel shipped in the page
					// instead of silently never opening (job 00000661).
					startMenuShowShipped(st, focus_on_open);
				}
			});
	}
}

// Show the menu panel shipped in the page markup when the fetch for fresh
// markup fails or carries no html: a complete panel is already in the DOM
// (listified at load), so opening it beats a silent no-op (job 00000661).
// A tab press (source set, menu already standing) keeps the standing panel.
function startMenuShowShipped(st, focus_on_open) {
	var start_menu = $('#start_menu');
	if (!start_menu.length || jawnosStartMenuOpen(start_menu)) { return false; }
	start_menu.show();
	// the panel stands even when taskbar.js has not defined the placer: a missing
	// helper must not abort the open (job 00001034)
	if (typeof jawnosStartMenuPlace == 'function') { jawnosStartMenuPlace(); }
	st.attr('toggled', 'open');
	jawnosStartMenuUnfold(start_menu, st);
	if (focus_on_open) { startMenuFocusInitial(); }
	return true;
}

// Swap a menu's markup in - fresh from the server or out of the per-tab cache -
// and put the corner back together. The search may be riding the menu's header
// slot, so it is held aside over the swap: replaceWith would take it down with
// the old markup, and with it whatever was typed. There is no timer on the
// menu: it stands until something else is pressed.
function startMenuRender(html, st) {
	// Only the first open unfolds. A tab press (a fresh fetch for the same
	// panel) swaps the markup while the menu stands, and replaying the open
	// motion there reads as the whole menu opening again; an open, revealed
	// panel simply takes the new view. A panel caught mid-fold is still on its
	// way out, so that press is a fresh open and does animate.
	var was_open = jawnosStartMenuOpen($('#start_menu'));
	// The swap takes the focused node and the shelf the person had chosen with
	// it; both are read before the old markup goes and put back after the new
	// rows are built. A fresh open starts on All again; a swap while the menu
	// stands keeps the shelf and where the keyboard was.
	var focused = startMenuFocusCapture();
	var kept_category = was_open ? ($('.start_menu_category.selected').attr('category') || $('.start_menu_category[aria-selected="true"]').attr('category') || '') : '';
	var search = $('#search_entanglement').closest('#start_menu').length ? $('#search_entanglement').detach() : null;
	$('#start_menu').replaceWith(html);
	$('#start_menu').show();
	// The house search's dropdown lives on the body; a fresh menu body puts the
	// list away with the page it was drawn over.
	startMenuSearchHide();
	// a fresh body means a fresh field: the box no longer carries a query for the
	// catalogue it was typed against
	$('#start_menu_filter').val('');
	if (search) {
		// the search rides the menu's own header slot, not the panel's foot
		var slot = $('#start_menu .start_menu_search_slot').first();
		if (slot.length) { slot.append(search); } else { $('#start_menu').append(search); }
	}
	if (typeof jawnosSearchPlace == 'function') { jawnosSearchPlace(); }
	// the menu hangs from the button that opened it; the placer is taskbar.js's,
	// guarded like the other cross-file helpers here (job 00001034)
	if (typeof jawnosStartMenuPlace == 'function') { jawnosStartMenuPlace(); }
	startMenuListify();
	if (kept_category) {
		startMenuSelectCategory(kept_category);
		startMenuView();
	}
	startMenuFocusRestore(focused);
	if (typeof assistantIconInitializer == 'function') { assistantIconInitializer(); }
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	if (typeof mailDotPaint == 'function') { mailDotPaint(); }
	if (typeof ticketDotPaint == 'function') { ticketDotPaint(); }
	st.attr('toggled', 'open');
	if (!was_open) { jawnosStartMenuUnfold($('#start_menu'), st); }
}

// The recent list has changed under the menu; the kept markup carries the old
// one, so it is dropped and fetched again when it is next wanted.
function startMenuHtmlFlush() {
	startMenuHtml = {};
}

// A write landed. If the menu is open on a page read from live appointment
// rows (Running, Upcoming, Expiring), fetch that page again and swap it in
// place; otherwise just drop the kept markup so the next open is fresh.
function startMenuLiveRefresh() {
	var menu = localStorage.getItem('start_menu_menu') || '';
	if (!jawnosStartMenuOpen($('#start_menu')) || !startMenuLivePage(menu)) {
		startMenuHtmlFlush();
		return;
	}
	startMenuHtmlFlush();
	// A named source keeps the menu open and refetches the current page instead
	// of toggling it shut.
	startMenuToggle({ source: 'refresh' });
}

// A press anywhere but the menu - the button that opens it, the house search's
// own dropdown, or the soft keyboard that types into the search - puts the menu
// away.
$(document).on('click', function (e) {
	var menu = $('#start_menu');
	if (!jawnosStartMenuOpen(menu)) { return; }
	if ($(e.target).closest('#start_menu, #start_menu_toggle, .start_menu_toggle_copy, #start_menu_search_results, #jawn_soft_keyboard').length > 0) { return; }
	$('#start_menu_toggle').attr('toggled', 'closed');
	startMenuCloser(0);
});

// The app menu ships as a wall of icons separated by <br>. Turn it into a list:
// each icon keeps its id and classes (the click handlers hang off those) and gains
// a text label from its hint, and the breaks in between go away. The rows are kept
// in alphabetical order and read icon first, so the icons line up in a column
// against the left edge. Safe to call again on the same markup.
// The built-in icons the start menu draws, keyed by the app they open. A
// private app is not drawn at all; the server sends its key in hidden_apps, and
// the icon is removed before the rows are assembled (so the recents list cannot
// put it back). A custom app is not in this grid, and its running rows are
// filtered server-side.
var startMenuIconApps = {
	internet_toggle: 'internet', search_app_toggle: 'search', folders_toggle: 'folders',
	budget: 'budget', travel_toggle: 'travel', relational_toggle: 'relational', people_toggle: 'people',
	mailbox_toggle: 'mailbox', email_toggle: 'email', chat_toggle: 'chat', music_toggle: 'music',
	reading_toggle: 'reading',
	pen_toggle: 'pen',
	embedded_toggle: 'embedded', controllers_toggle: 'controllers', ticketmaker: 'box_office', cards_toggle: 'cards',
	backup_now: 'backup', security_toggle: 'security', terminal_toggle: 'terminal', network_toggle: 'network',
	ide_toggle: 'ide', image_toggle: 'gallery', camera_toggle: 'camera', phone_toggle: 'phone',
	synth_toggle: 'synth', editor_toggle: 'editor', marker_toggle: 'marker', notes_toggle: 'notes',
	clock_toggle: 'clock', home_toggle: 'home', store_toggle: 'store', process_monitor_toggle: 'process_monitor',
	// The launchers below open a window (or a window-shaped panel), so a press
	// needs an app to match its origin to; without an entry the press has no
	// app key and the press-time preview cannot claim the window. stop_all and
	// upload are actions, not apps, and are deliberately absent.
	handbook_toggle: 'handbook', help_toggle: 'help', notifications_toggle: 'notifications', intelligence_toggle: 'intelligence',
	power_toggle: 'power', sound_toggle: 'sound', stage_toggle: 'stage', packages_toggle: 'packages',
	keyboard_toggle: 'keyboard', calculator_toggle: 'calculator', weather_toggle: 'weather',
	twirl_toggle: 'twirl', pipedream_toggle: 'pipedream', minesweeper_toggle: 'minesweeper',
	scan_toggle: 'scan', studio_toggle: 'studio'
};

function startMenuHidePrivate(main) {
	var hidden = (main.attr('hidden_apps') || '').split('|');
	if (!hidden.length || (hidden.length == 1 && !hidden[0])) { return; }
	var wanted = {};
	for (var h = 0; h < hidden.length; h++) { if (hidden[h]) { wanted[hidden[h]] = true; } }
	$.each(startMenuIconApps, function (id, app) {
		if (!wanted[app]) { return; }
		main.find('#' + id).each(function () {
			var img = $(this);
			var row = img.closest('.start_menu_item');
			if (row.length) { row.remove(); return; }
			var parent = img.parent();
			img.remove();
			if (parent.length && !parent.children().length && !parent.text().replace(/\s+/g, '').length) { parent.remove(); }
		});
	});
}

var startMenuRowTemplate = null;

function startMenuListify() {
	var main = $('.start_menu_main_display');
	if (main.length == 0) { return; }
	startMenuHidePrivate(main);
	var main_el = main[0] || null;
	if (main_el && main_el.querySelectorAll) {
		var brs = main_el.querySelectorAll('br');
		for (var bi = 0; bi < brs.length; bi++) { if (brs[bi].parentNode) { brs[bi].parentNode.removeChild(brs[bi]); } }
	}
	else { main.find('br').remove(); }
	var forget_label = ($('#start_menu').attr('data-forget-label') || '').trim() || 'Forget';
	var group = main.find('.start_menu_all_group');
	if (!group.length) { group = main; }
	if (!startMenuRowTemplate) {
		startMenuRowTemplate = $('<div class="start_menu_item"><button type="button" class="start_menu_item_open start_menu_list"><span class="start_menu_item_text"></span></button><button type="button" class="start_menu_recent_clear"></button><button type="button" class="start_menu_favourite_toggle"></button></div>');
		startMenuRowTemplate.find('.start_menu_recent_clear').text('✕');
		startMenuRowTemplate.find('.start_menu_favourite_toggle').text('☆');
	}
	var template_el = startMenuRowTemplate[0] || null;
	var imgs = (main_el && main_el.querySelectorAll) ? main_el.querySelectorAll('img') : main.find('img').get();
	var fragment = document.createDocumentFragment();
	for (var i = 0; i < imgs.length; i++) {
		var img_el = imgs[i];
		if (!img_el) { continue; }
		if (typeof img_el.closest == 'function') {
			if (img_el.closest('.start_menu_item')) { continue; }
		}
		else if ($(img_el).closest('.start_menu_item').length > 0) { continue; }
		var style = (typeof img_el.getAttribute == 'function') ? (img_el.getAttribute('style') || '') : '';
		// the leave and site-type buttons are absolutely placed in the top corner;
		// wrapping them in a row would move them
		if (/position\s*:\s*absolute/i.test(style)) { continue; }
		var hint = (typeof img_el.getAttribute == 'function') ? (img_el.getAttribute('hint') || '') : '';
		var label = hint.trim();
		// the row template is parsed once; each icon clones it natively instead of
		// jQuery clone/find/attr/prepend/prepend on every row (job 00001135)
		var item_el = (template_el && typeof template_el.cloneNode == 'function')
			? template_el.cloneNode(true) : startMenuRowTemplate.clone()[0];
		if (!item_el) { continue; }
		var open_el = item_el.querySelector ? item_el.querySelector('.start_menu_item_open') : null;
		if (!open_el) { open_el = $(item_el).children('.start_menu_item_open')[0] || null; }
		if (open_el && label && typeof open_el.setAttribute == 'function') { open_el.setAttribute('aria-label', label); }
		if (typeof img_el.setAttribute == 'function') { img_el.setAttribute('aria-hidden', 'true'); }
		if (open_el) {
			if (open_el.firstChild && typeof open_el.insertBefore == 'function') { open_el.insertBefore(img_el, open_el.firstChild); }
			else if (typeof open_el.appendChild == 'function') { open_el.appendChild(img_el); }
			else { $(open_el).prepend($(img_el)); }
			var span_el = open_el.querySelector ? open_el.querySelector('.start_menu_item_text') : null;
			if (span_el) {
				if (label) { if (span_el.textContent !== label) { span_el.textContent = label; } }
				else if (span_el.parentNode) { span_el.parentNode.removeChild(span_el); }
			}
		}
		else { $(item_el).children('.start_menu_item_open').prepend($(img_el)); }
		var target = (typeof img_el.getAttribute == 'function') ? (img_el.getAttribute('data-start-menu-target') || '') : '';
		var img_id = (typeof img_el.getAttribute == 'function') ? (img_el.getAttribute('id') || '') : '';
		var key = target || img_id || hint || label || '';
		if (typeof item_el.setAttribute == 'function') {
			if (key) { item_el.setAttribute('data-start-menu-key', key); }
			item_el.setAttribute('data-start-menu-label', label || '');
		}
		var clear_el = item_el.querySelector ? item_el.querySelector('.start_menu_recent_clear') : null;
		if (clear_el && typeof clear_el.setAttribute == 'function') {
			clear_el.setAttribute('aria-label', (forget_label + (label ? ' ' + label : '')).trim());
		}
		fragment.appendChild(item_el);
	}
	if (group[0] && typeof group[0].appendChild == 'function') { group[0].appendChild(fragment); }
	else { group.append(fragment); }
	// lockdown keeps only the Security row and its note standing
	main.find('.start_menu_item').has('#security_toggle').addClass('start_menu_lockdown_keep');
	startMenuView();
	startMenuNativeLoad();
	startMenuNativeSync();
}

// The label a row reads: its own text when the template drew one, else the
// hint the icon carries. Used by the sort and by the filter.
function startMenuRowLabel(item) {
	var cached = item.attr('data-start-menu-label');
	if (cached !== undefined && cached !== null) { return String(cached).trim(); }
	var text = item.find('.start_menu_item_text').first().text();
	if (text && text.trim()) { return text.trim(); }
	return (item.find('img').first().attr('hint') || '').trim();
}

function startMenuSort(main) {
	main = (main && main.length) ? main : $('.start_menu_main_display');
	var group = main.find('.start_menu_all_group');
	if (!group.length) { group = main; }
	var items = group.find('.start_menu_item').get();
	if (items.length < 2) { return; }
	var keyed = new Array(items.length);
	for (var i = 0; i < items.length; i++) {
		var el = items[i];
		var label = '';
		if (el && typeof el.getAttribute == 'function') {
			label = el.getAttribute('data-start-menu-label') || '';
		}
		if (!label) { label = startMenuRowLabel($(el)); }
		keyed[i] = { el: el, label: String(label).toLowerCase() };
	}
	keyed.sort(function (a, b) {
		if (a.label == b.label) { return 0; }
		return a.label < b.label ? -1 : 1;
	});
	// move the rows into sorted order with one raw appendChild each instead of
	// wrapping the array and going through jQuery's domManip on every open
	// (job 00001135)
	var group_el = group[0];
	if (group_el && typeof group_el.appendChild == 'function') {
		for (var j = 0; j < keyed.length; j++) { group_el.appendChild(keyed[j].el); }
	}
	else {
		var sorted = new Array(keyed.length);
		for (var s = 0; s < keyed.length; s++) { sorted[s] = keyed[s].el; }
		$(sorted).appendTo(group);
	}
}
// the name is part of the button: pressing it presses the icon next to it
$(document).on('click', '.start_menu_item_text', function () {
	$(this).siblings('img').trigger('click');
});

// A copy in the Recent group carries the catalogue row's key instead of its
// id, so the id stays unique in the page; a press on the copy presses the
// catalogue row's own icon, and every handler the app hangs off it runs.
$(document).on('click', '.start_menu_item img[data-start-menu-target]', function () {
	var key = $(this).attr('data-start-menu-target');
	if (!key) { return; }
	var row = $('.start_menu_main_display .start_menu_item').filter(function () {
		return $(this).attr('data-start-menu-key') === key;
	}).first();
	if (row.length) { row.find('img').first().trigger('click'); }
});

// and so is the padding around them: a tap anywhere on the row opens the app,
// rather than landing on the gap and only closing the menu
$(document).on('click', '.start_menu_item', function (e) {
	if ($(e.target).closest('.start_menu_recent_clear, .start_menu_favourite_toggle').length > 0) { return; }
	// the row beats while the app it opens loads
	if (typeof jawnosLoadingPulse == 'function') { jawnosLoadingPulse($(this)); }
	startMenuUseRecord($(this));
	if ((e.target.tagName || '').toUpperCase() == 'IMG') { return; }
	if ($(e.target).hasClass('start_menu_item_text')) { return; }
	$(this).find('img').first().trigger('click');
});

// What the app menu remembers: the apps opened from it, freshest first, kept
// in the president's cache and riding on the list as its recent attribute -
// startMenuView() copies those into the Recent group. A press writes the app
// back, through the server and into the attribute so the view agrees without
// waiting. The shelf showing lives on the chip itself, and a fresh menu starts
// on All.
function startMenuRowKey(item) {
	var key = item.attr('data-start-menu-key');
	if (key) { return key; }
	var img = item.find('img').first();
	return img.attr('data-start-menu-target') || img.attr('id') || img.attr('hint') || ($.trim(item.text()) || '');
}

// Native applications: the desktop shell's XDG catalogue (Zed, a terminal, a
// browser, …) joins the same catalogue with the same rows. The list is fetched
// once from the desktop bridge (a plain browser has no bridge and keeps the
// house's own apps alone).
var startMenuNativeApps = null;
var startMenuNativeLoading = false;

function startMenuNativeKey(id) {
	return 'native-' + String(id || '').replace(/[^A-Za-z0-9_-]/g, '-');
}

function startMenuNativeLoad() {
	if (startMenuNativeApps !== null || startMenuNativeLoading) { return; }
	if (typeof jawnosDesktopCall !== 'function') { return; }
	startMenuNativeLoading = true;
	jawnosDesktopCall('native_apps', {}, 10000).then(function (res) {
		startMenuNativeLoading = false;
		startMenuNativeApps = (res && res.apps && res.apps.length) ? res.apps : [];
		startMenuNativeSync();
	}, function () {
		startMenuNativeLoading = false;
		startMenuNativeApps = [];
	});
}

function startMenuNativeSync() {
	if (!startMenuNativeApps) { return; }
	var main = $('.start_menu_main_display');
	if (!main.length) { return; }
	main.find('.start_menu_item[data-native-id]').remove();
	var group = main.find('.start_menu_all_group');
	if (!group.length) { group = main; }
	var forget_label = ($('#start_menu').attr('data-forget-label') || '').trim() || 'Forget';
	$.each(startMenuNativeApps, function (i, app) {
		if (!app || !app.id) { return; }
		var id = String(app.id);
		var name = String(app.name || id);
		var item = $('<div class="start_menu_item"></div>')
			.attr('data-native-id', id)
			.attr('data-start-menu-key', startMenuNativeKey(id))
			.attr('data-start-menu-label', name);
		var open = $('<button type="button" class="start_menu_item_open start_menu_list"></button>')
			.attr('aria-label', name);
		if (app.comment) { open.attr('title', String(app.comment)); }
		var img = $('<img class="start_menu_native_icon little_thumb" alt="" aria-hidden="true">')
			.attr('data-native-id', id)
			.attr('src', app.icon || '/images/decipherable/file.png')
			.attr('category', app.category || 'accessories');
		if (app.comment) { img.attr('title', String(app.comment)); }
		open.append(img).append($('<span class="start_menu_item_text"></span>').text(name));
		item.append(open);
		var clear = $('<button type="button" class="start_menu_recent_clear"></button>')
			.attr('aria-label', (forget_label + ' ' + name).trim()).text('✕');
		item.append(clear);
		item.append($('<button type="button" class="start_menu_favourite_toggle"></button>').text('☆'));
		group.append(item);
	});
	startMenuSort(main);
	startMenuView();
}

$(document).on('click', '.start_menu_item img[data-native-id]', function (e) {
	var img = $(this);
	// A Recent or Favourites copy carries data-start-menu-target and presses the
	// catalogue row's own icon, so the launch happens once, there.
	if (img.attr('data-start-menu-target')) { return; }
	var id = String(img.attr('data-native-id') || '');
	if (!id) { return; }
	e.preventDefault();
	e.stopPropagation();
	$('#start_menu_toggle').attr('toggled', 'closed');
	if (typeof startMenuCloser === 'function') { startMenuCloser(0); }
	if (typeof jawnosDesktopCall === 'function') {
		jawnosDesktopCall('native_launch', { id: id }, 10000).catch(function () {});
	}
});

function startMenuRowCategory(item) {
	return item.find('img').first().attr('category') || '';
}

function startMenuRecent() {
	var said = $('.start_menu_main_display').attr('recent') || '';
	return said.length ? said.split(',') : [];
}

function startMenuFavourites() {
	var said = $('.start_menu_main_display').attr('favourites') || '';
	return said.length ? said.split(',') : [];
}

function startMenuFavouriteHas(key) {
	return $.inArray(key, startMenuFavourites()) >= 0;
}

function startMenuFavouriteLabels() {
	var menu = $('#start_menu');
	return {
		add: (menu.attr('data-add-favourite-label') || '').trim() || 'Add to favourites',
		remove: (menu.attr('data-remove-favourite-label') || '').trim() || 'Remove from favourites'
	};
}

function startMenuFavouritePaint() {
	var labels = startMenuFavouriteLabels();
	// Read the favourites list once for the whole paint; calling
	// startMenuFavouriteHas per row re-read the display attribute 59 times and
	// each jQuery attr/text/class call is a host round trip in jawnjs.
	var favs = startMenuFavourites();
	var favset = {};
	for (var fi = 0; fi < favs.length; fi++) { favset[favs[fi]] = 1; }
	var rows = (typeof document != 'undefined' && typeof document.querySelectorAll == 'function')
		? document.querySelectorAll('.start_menu_all_group .start_menu_item')
		: $('.start_menu_all_group .start_menu_item').get();
	for (var i = 0; i < rows.length; i++) {
		var el = rows[i];
		// read the row's own attributes first; only wrap it when a key or star is
		// missing, and write only what actually changed (job 00001135)
		var key = (el && typeof el.getAttribute == 'function') ? (el.getAttribute('data-start-menu-key') || '') : '';
		if (!key) { key = startMenuRowKey($(el)); }
		var on = !!favset[key];
		var star = (el && typeof el.querySelector == 'function') ? el.querySelector('.start_menu_favourite_toggle') : null;
		if (!star) { star = el ? $(el).find('.start_menu_favourite_toggle').first()[0] : null; }
		if (!star) { continue; }
		var text = on ? '★' : '☆';
		if (star.textContent !== text) { star.textContent = text; }
		if (star.classList) {
			if (star.classList.contains('is_favourite') !== on) { star.classList.toggle('is_favourite', on); }
		}
		else {
			var $star_cls = $(star);
			if ($star_cls.hasClass('is_favourite') !== on) { $star_cls.toggleClass('is_favourite', on); }
		}
		var pressed = on ? 'true' : 'false';
		var label = on ? labels.remove : labels.add;
		if (typeof star.getAttribute == 'function' && typeof star.setAttribute == 'function') {
			if (star.getAttribute('aria-pressed') !== pressed) { star.setAttribute('aria-pressed', pressed); }
			if (star.getAttribute('aria-label') !== label) { star.setAttribute('aria-label', label); }
			if (star.getAttribute('title') !== label) { star.setAttribute('title', label); }
		}
		else {
			var $star = $(star);
			if ($star.attr('aria-pressed') !== pressed) { $star.attr('aria-pressed', pressed); }
			if ($star.attr('aria-label') !== label) { $star.attr('aria-label', label); }
			if ($star.attr('title') !== label) { $star.attr('title', label); }
		}
	}
}

function startMenuFavouriteSet(key, on) {
	if (!key) { return; }
	var favourites = $.grep(startMenuFavourites(), function (k) { return k !== key; });
	if (on) {
		if (favourites.length >= 5) { return; }
		favourites.push(key);
		// a favourite is kept out of Recent, including one that was already there
		var recent = $.grep(startMenuRecent(), function (k) { return k !== key; });
		$('.start_menu_main_display').attr('recent', recent.join(','));
	}
	$('.start_menu_main_display').attr('favourites', favourites.join(','));
	startMenuHtmlFlush();
	$.ajax({
		url: '/manager/start_menu/favourite',
		type: 'POST',
		data: { favourite: key, on: on ? '1' : '0' }
	});
	startMenuView();
}

$(document).on('click', '.start_menu_favourite_toggle', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var key = startMenuRowKey($(this).closest('.start_menu_item'));
	if (!key) { return; }
	var on = !startMenuFavouriteHas(key);
	if (on && startMenuFavourites().length >= 5) { return; }
	startMenuFavouriteSet(key, on);
});

function startMenuUseRecord(item) {
	var key = startMenuRowKey(item);
	if (!key) { return; }
	// Opening a favourite must not push it into Recent.
	if (startMenuFavouriteHas(key)) { return; }
	var recent = $.grep(startMenuRecent(), function (k) { return k !== key; });
	recent.unshift(key);
	$('.start_menu_main_display').attr('recent', recent.join(','));
	startMenuHtmlFlush();
	$.ajax({ url: '/manager/start_menu/used', type: 'POST', data: { used: key } });
}

// The X on a recent item forgets the app: it must not open it, so the press
// is stopped here, the list is rewritten without the key and the view shows
// the row gone.
$(document).on('click', '.start_menu_recent_clear', function (e) {
	e.stopPropagation();
	startMenuForget(startMenuRowKey($(this).closest('.start_menu_item')));
});

function startMenuForget(key) {
	if (!key) { return; }
	var recent = $.grep(startMenuRecent(), function (k) { return k !== key; });
	$('.start_menu_main_display').attr('recent', recent.join(','));
	startMenuHtmlFlush();
	$.ajax({ url: '/manager/start_menu/forget', type: 'POST', data: { forget: key } });
	startMenuView();
}

// The app page opens on the whole catalogue: a copy of the recent apps first,
// freshest first, then every app alphabetically, the recent ones among them.
// A shelf narrows the catalogue to its own and drops both group labels and the
// recent X. The open page is the choice, so All is the default.

// What the view means by visible: the rows it hides itself carry display:none,
// and that is what decides both the empty note and the keyboard's walk.
function startMenuShown(node) {
	return node.length > 0 && node.css('display') !== 'none';
}

// Write a display change only when the element is not already in that state:
// the 59 recent-clear buttons and the group labels used to be written through
// jQuery on every open even when nothing changed (job 00001135).
function startMenuDisplaySet(el, shown) {
	if (!el || !el.style) { return; }
	var hidden = el.style.display === 'none';
	if (shown === !hidden) { return; }
	el.style.display = shown ? '' : 'none';
}

// Favourites and Recent hold copies of a catalogue row. The jQuery clone/remove
// path did a selector query and an attr write per copy; do it with raw DOM calls
// (the jQuery path stays for a node without cloneNode) (job 00001135).
function startMenuCopyRow(found, key, group_el, with_recent_clear) {
	if (!found || !group_el) { return null; }
	if (typeof found.cloneNode != 'function' || typeof group_el.appendChild != 'function') {
		var row = $(found);
		var jcopy = row.clone();
		jcopy.removeAttr('data-start-menu-key');
		jcopy.find('[id]').removeAttr('id');
		if (with_recent_clear) { jcopy.find('.start_menu_favourite_toggle').remove(); }
		else { jcopy.find('.start_menu_favourite_toggle, .start_menu_recent_clear').remove(); }
		jcopy.find('img').first().attr('data-start-menu-target', key);
		jcopy.appendTo(group_el);
		return jcopy[0] || null;
	}
	var copy = found.cloneNode(true);
	if (typeof copy.removeAttribute == 'function') { copy.removeAttribute('data-start-menu-key'); }
	var ids = copy.querySelectorAll ? copy.querySelectorAll('[id]') : [];
	for (var i = 0; i < ids.length; i++) {
		if (typeof ids[i].removeAttribute == 'function') { ids[i].removeAttribute('id'); }
	}
	var drops = copy.querySelectorAll ? copy.querySelectorAll(with_recent_clear
		? '.start_menu_favourite_toggle'
		: '.start_menu_favourite_toggle, .start_menu_recent_clear') : [];
	for (var j = 0; j < drops.length; j++) {
		if (drops[j].parentNode) { drops[j].parentNode.removeChild(drops[j]); }
	}
	var img = copy.querySelector ? copy.querySelector('img') : null;
	if (img && typeof img.setAttribute == 'function') { img.setAttribute('data-start-menu-target', key); }
	group_el.appendChild(copy);
	return copy;
}

function startMenuGroupLabelSet(group_el, shown) {
	if (!group_el || !group_el.children) { return; }
	var kids = group_el.children;
	for (var i = 0; i < kids.length; i++) {
		var el = kids[i];
		if (el && typeof el.classList == 'object' && el.classList.contains('start_menu_group_label')) { startMenuDisplaySet(el, shown); }
	}
}

function startMenuView() {
	var main = $('.start_menu_main_display');
	if (main.length == 0) { return; }
	var favourites_group = main.find('.start_menu_favourites_group');
	var recent_group = main.find('.start_menu_recent_group');
	var all_group = main.find('.start_menu_all_group');
	if (!all_group.length) { all_group = main; }
	// Favourites and Recent hold copies; a redraw takes them away first so they
	// never count as catalogue rows
	favourites_group.find('.start_menu_item').remove();
	recent_group.find('.start_menu_item').remove();
	var rows = main.find('.start_menu_item');
	if (rows.length == 0) {
		main.find('.start_menu_group_label').hide();
		main.find('.start_menu_empty').toggle(true);
		return;
	}
	// every row stays parked in the catalogue, sorted alphabetically; the
	// Favourites and Recent groups get copies, so All keeps listing them all
	// catalogue rows already live in the all-apps group (listify appends them
	// there), so a normal open moves each row once (in the sort), not twice
	// (job 00001135)
	var all_group_el = all_group[0];
	if (all_group_el) {
		for (var mi = 0; mi < rows.length; mi++) {
			var mrow = rows[mi];
			if (mrow && mrow.parentNode !== all_group_el) { all_group_el.appendChild(mrow); }
		}
	}
	startMenuSort(main);
	startMenuFavouritePaint();
	var category = $('.start_menu_category.selected').attr('category') || 'all';
	// one row-key map for the Favourites and Recent lookups; scanning every
	// catalogue row per favourite/recent key was the quadratic part (job 00001110)
	var row_els = rows.get();
	var by_key = {};
	for (var ri = 0; ri < row_els.length; ri++) {
		var rel = row_els[ri];
		var rkey = (rel && typeof rel.getAttribute == 'function') ? (rel.getAttribute('data-start-menu-key') || '') : '';
		if (!rkey) { rkey = startMenuRowKey($(rel)); }
		if (rkey && !by_key[rkey]) { by_key[rkey] = rel; }
	}
	// only the whole catalogue has Favourites and Recent sections
	var show_recent = (category === 'all');
	if (show_recent && favourites_group.length) {
		var seen_fav = {};
		var copied_fav = 0;
		var favourite_keys = startMenuFavourites();
		var favourite_group_el = favourites_group[0] || null;
		for (var fki = 0; fki < favourite_keys.length; fki++) {
			var key = favourite_keys[fki];
			if (copied_fav >= 5 || seen_fav[key]) { continue; }
			var found = by_key[key];
			if (!found) { continue; }
			seen_fav[key] = true;
			// the copy carries the catalogue row's key and presses that row's
			// icon; it drops the catalogue-only controls and wears its icon
			// above the name
			startMenuCopyRow(found, key, favourite_group_el, false);
			copied_fav++;
		}
	}
	if (show_recent && recent_group.length) {
		var seen = {};
		var copied = 0;
		var recent_keys = startMenuRecent();
		var recent_group_el = recent_group[0] || null;
		var favourite_set = {};
		for (var fsi = 0; fsi < favourite_keys.length; fsi++) { favourite_set[favourite_keys[fsi]] = 1; }
		for (var rki = 0; rki < recent_keys.length; rki++) {
			var key = recent_keys[rki];
			if (copied >= 5 || seen[key]) { continue; }
			// a favourite stays in Favourites alone
			if (favourite_set[key]) { continue; }
			var found = by_key[key];
			if (!found) { continue; }
			seen[key] = true;
			// the copy has no id of its own: it carries the catalogue row's key
			// and, on a press, presses that row's icon (the app's handlers hang
			// off that id, and it must stay unique in the page)
			startMenuCopyRow(found, key, recent_group_el, true);
			copied++;
		}
	}
	// a row stays when it is in the chosen shelf; read the category off the raw
	// row/img and only touch the style when the row's visibility changes
	// (job 00001135)
	var all_visible = 0;
	for (var ri = 0; ri < rows.length; ri++) {
		var el = rows[ri];
		var visible = true;
		if (category !== 'all') {
			var cat = (el && typeof el.getAttribute == 'function') ? (el.getAttribute('data-start-menu-category') || '') : '';
			if (!cat && el && typeof el.querySelector == 'function') {
				var img = el.querySelector('img');
				cat = (img && typeof img.getAttribute == 'function') ? (img.getAttribute('category') || '') : '';
			}
			if (!cat) { cat = startMenuRowCategory($(el)); }
			visible = (cat === category);
		}
		var hidden_now = !!(el && el.style && el.style.display === 'none');
		if (visible === hidden_now) { $(el).toggle(visible); }
		if (visible) { all_visible++; }
	}
	// the X is the recents' own: a catalogue row or a shelf's rows do not wear it
	var recent_group_el = recent_group[0] || null;
	var all_group_el = all_group[0] || null;
	var rec_clears = recent_group_el && recent_group_el.querySelectorAll ? recent_group_el.querySelectorAll('.start_menu_recent_clear') : [];
	for (var rci = 0; rci < rec_clears.length; rci++) { startMenuDisplaySet(rec_clears[rci], true); }
	var all_clears = all_group_el && all_group_el.querySelectorAll ? all_group_el.querySelectorAll('.start_menu_recent_clear') : [];
	for (var aci = 0; aci < all_clears.length; aci++) { startMenuDisplaySet(all_clears[aci], false); }
	var favourites_visible = favourites_group.length ? favourites_group.find('.start_menu_item').length : 0;
	var recent_visible = recent_group.length ? recent_group.find('.start_menu_item').length : 0;
	startMenuGroupLabelSet(favourites_group[0] || null, show_recent && favourites_visible > 0);
	startMenuGroupLabelSet(recent_group[0] || null, show_recent && recent_visible > 0);
	startMenuGroupLabelSet(all_group_el, show_recent && all_visible > 0);
	var empty_nodes = main[0] && main[0].querySelectorAll ? main[0].querySelectorAll('.start_menu_empty') : [];
	for (var eni = 0; eni < empty_nodes.length; eni++) { startMenuDisplaySet(empty_nodes[eni], (favourites_visible + recent_visible + all_visible) === 0); }
}

// The shelf the menu wears: exactly one chip is selected and says so. All is
// always a valid resting place, which is also where a second press on a chosen
// shelf lands.
function startMenuSelectCategory(category) {
	category = category || 'all';
	$('.start_menu_category').each(function () {
		var chip = $(this);
		var on = ((chip.attr('category') || 'all') === category);
		chip.toggleClass('selected', on).attr('aria-selected', on ? 'true' : 'false');
	});
}

// A press on a shelf shows it, a press on the shelf showing brings All back.
$(document).on('click', '.start_menu_category', function () {
	var chip = $(this);
	var category = chip.attr('category') || 'all';
	if (category === 'all') {
		startMenuSelectCategory('all');
	}
	else if (chip.hasClass('selected')) {
		startMenuSelectCategory('all');
	}
	else {
		startMenuSelectCategory(category);
	}
	startMenuView();
});

// The search bar searches the house on every page, the same as the global #search
// box: the same index, ranking and openers, with the results in a dropdown beside
// the bar. The category chips below narrow the catalogue.
$(document).on('input', '#start_menu_filter', function () {
	startMenuSearchShow($(this).val() || '');
});

// The dropdown the house search draws under the bar. It is made once and kept on
// the body, like #search_results, so a menu re-render cannot take it down
// mid-search and a transformed bar cannot trap it.
function startMenuSearchBox() {
	var box = $('#start_menu_search_results');
	if (box.length) { return box; }
	box = $('<div id="start_menu_search_results" class="start_menu_search_dropdown"></div>');
	box.appendTo(document.body);
	return box;
}

function startMenuSearchHide() {
	$('#start_menu_search_results').hide();
}

// The index warms on load; paint at once when it is here, otherwise wait for it
// and drop a result a later keystroke has replaced.
function startMenuSearchShow(query) {
	var box = startMenuSearchBox();
	query = query || '';
	if (!$.trim(query) || typeof jawnosSearchMatches != 'function') { box.html('').hide(); return; }
	var paint = function () {
		if ($('#start_menu_filter').val() !== query) { return; }
		startMenuSearchPaint(query, box);
	};
	if (typeof jawnosSearchApps != 'undefined' && jawnosSearchApps) { paint(); return; }
	if (typeof jawnosSearchIndex == 'function') { jawnosSearchIndex().then(paint); }
}

function startMenuSearchPaint(query, box) {
	var matches = jawnosSearchMatches(query);
	if (!matches.length) { box.html('').hide(); return; }
	var list = $('<div class="manager_search_results_list"></div>');
	matches.forEach(function (match, i) {
		var row = $('<div class="hover manager_search_result"></div>').attr('app', match.app.app).attr('index', i);
		row.append($('<img class="manager_search_icon" alt="">').attr('src', match.app.icon || ''));
		row.append($('<span class="manager_search_label"></span>').text(jawnosSearchLabel(match)));
		list.append(row);
	});
	box.html(list).show();
	jawnosSearchResultsPlace($('#start_menu_filter'), box);
}

function startMenuSearchMove(direction) {
	var box = $('#start_menu_search_results');
	var rows = box.find('.manager_search_result');
	if (!rows.length) { return; }
	var current = parseInt(box.find('.manager_search_result.search_selected').first().attr('index'), 10);
	if (isNaN(current)) { current = direction > 0 ? -1 : rows.length; }
	var next = (current + direction + rows.length) % rows.length;
	rows.removeClass('search_selected');
	var chosen = rows.eq(next).addClass('search_selected');
	var top = chosen.position().top + box.scrollTop();
	var bottom = top + chosen.outerHeight();
	if (top < box.scrollTop()) { box.scrollTop(top); }
	else if (bottom > box.scrollTop() + box.height()) { box.scrollTop(bottom - box.height()); }
}

// The arrows walk the house search's rows, Enter opens the chosen one, and
// Escape puts the list away before the menu itself; the menu's own keydown
// handler must not see these while the list is up.
$(document).on('keydown', '#start_menu_filter', function (e) {
	var code = e.keyCode || e.which;
	var box = $('#start_menu_search_results');
	var shown = box.is(':visible');
	if (code == 40 || code == 38) {
		var step = (code == 40 ? 1 : -1);
		if (!shown) { startMenuSearchShow($(this).val()); shown = box.is(':visible'); }
		if (!shown) {
			// The first list is still being fetched: the press is held and the walk
			// runs on the list that lands, so the first arrow already picks a row
			// instead of doing nothing.
			var query = $(this).val();
			if (!$.trim(query) || typeof jawnosSearchIndex != 'function') { return; }
			if (typeof jawnosSearchApps != 'undefined' && jawnosSearchApps) { return; }
			var field = $(this);
			e.preventDefault();
			e.stopImmediatePropagation();
			jawnosSearchIndex().then(function () {
				if (field.val() !== query) { return; }
				startMenuSearchShow(query);
				startMenuSearchMove(step);
			});
			return;
		}
		e.preventDefault();
		e.stopImmediatePropagation();
		startMenuSearchMove(step);
	}
	else if (code == 13) {
		// Enter opens the row the arrows walked to; with none chosen, an exact
		// app name still opens that app, the same rule the dock's box follows.
		var row = box.find('.manager_search_result.search_selected').first();
		var app = row.length
			? row.attr('app')
			: (typeof jawnosSearchExactApp === 'function' ? jawnosSearchExactApp($(this).val()) : '');
		if (!app) { return; }
		e.preventDefault();
		e.stopImmediatePropagation();
		startMenuSearchHide();
		jawnosSearchOpen(app);
	}
	else if (code == 27) {
		if (!shown) { return; }
		e.preventDefault();
		e.stopImmediatePropagation();
		startMenuSearchHide();
	}
});

// A press on a result opens it through the global search's own handler; the
// dropdown goes with the choice.
$(document).on('click', '#start_menu_search_results .manager_search_result', function () {
	startMenuSearchHide();
});

// What to put the keyboard back on after a swap. A menu body is replaced whole,
// so the node the person was standing on leaves with the old markup; the
// identifying bits of it are read before and matched again after.
function startMenuFocusCapture() {
	var menu = $('#start_menu');
	var active = document.activeElement;
	if (!menu.length || !active || !menu[0].contains(active)) { return null; }
	var el = $(active);
	var info = { id: active.id || '', tab: '', category: '', row: '', more: false, foot: '', item: '' };
	if (el.hasClass('start_menu_menu')) { info.tab = el.attr('menu') || ''; }
	else if (el.hasClass('start_menu_category')) { info.category = el.attr('category') || ''; }
	else if (el.hasClass('start_menu_item_open')) { info.row = startMenuRowKey(el.closest('.start_menu_item')); }
	else if (el.hasClass('start_menu_more')) { info.more = true; }
	else if (el.hasClass('start_menu_more_item')) { info.item = (el.find('img[id]').first().attr('id') || ''); }
	else if (el.hasClass('start_menu_leave_button')) { info.foot = 'start_menu_leave_button'; }
	else if (el.hasClass('start_menu_site_button')) { info.foot = 'start_menu_site_button'; }
	return info;
}

function startMenuFocusRestore(info) {
	if (!info) { return; }
	var target = $();
	if (info.category) {
		target = $('.start_menu_category').filter(function () {
			return ($(this).attr('category') || 'all') === info.category;
		}).first();
	}
	else if (info.tab) {
		target = $('.start_menu_menu').filter(function () {
			return ($(this).attr('menu') || '') === info.tab;
		}).first();
	}
	else if (info.row) {
		target = $('.start_menu_item').filter(function () {
			return startMenuRowKey($(this)) === info.row;
		}).first().find('.start_menu_item_open').first();
	}
	else if (info.more) { target = $('.start_menu_more').first(); }
	else if (info.item) {
		target = $('.start_menu_more_item').filter(function () {
			return ($(this).find('img[id]').first().attr('id') || '') === info.item;
		}).first();
	}
	else if (info.foot) { target = $('.' + info.foot).first(); }
	else if (info.id) {
		target = $(document.getElementById(info.id));
	}
	if (target && target.length) { target.first().focus(); }
}

// Does opening the menu put the caret in its search? A desk does, so typing
// straight after a mouse press is the query; a phone does not, because the focus
// would raise the soft keyboard without the person asking for it. softKbDesk()
// reads the server's device name and the pointer, so a touch laptop still counts
// as a desk.
function startMenuSearchOnOpen() {
	return (typeof softKbDesk == 'function') && softKbDesk();
}

// Opened from the keyboard or a desk's pointer: the filter is the first thing to
// type in. When the house search rides the menu's header the filter has stepped
// aside, and that search box is the field instead; a menu without either lands
// on its page tab.
function startMenuFocusInitial() {
	var filter = $('#start_menu_filter');
	if (startMenuShown(filter)) { filter.first().focus(); return; }
	var search = $('#start_menu #search');
	if (startMenuShown(search)) { search.first().focus(); return; }
	var tab = $('.start_menu_menu[aria-selected="true"]').first();
	if (!tab.length) { tab = $('.start_menu_menu.selected').first(); }
	if (tab.length) { tab.focus(); }
}

function startMenuFocusToggle() {
	var toggle = jawnosStartMenuToggleFor($('#start_menu'));
	if (toggle.length) { toggle.first().focus(); }
}

// ---- the footer -------------------------------------------------------------
// Leave and Site are wrapper buttons around the icon that does the work: a press
// anywhere on the wrapper presses the icon, but a press on the icon itself is
// left alone so it runs once.
$(document).on('click', '.start_menu_foot', function (e) {
	if ($(this).hasClass('start_menu_more')) { return; }
	var img = $(this).find('img').first();
	if (!img.length || e.target === img[0]) { return; }
	img.trigger('click');
});

function startMenuMoreToggle(open) {
	var more = $('#start_menu_more_menu');
	if (!more.length) { return; }
	var want = (typeof open == 'boolean') ? open : !!more.prop('hidden');
	more.prop('hidden', !want);
	$('.start_menu_more').attr('aria-expanded', want ? 'true' : 'false');
}

function startMenuMoreClose() {
	startMenuMoreToggle(false);
}

// More opens over the footer and stays open until something else is pressed.
$(document).on('click', '.start_menu_more', function (e) {
	e.stopPropagation();
	startMenuMoreToggle();
});

// A More item presses its icon and puts the menu away again.
$(document).on('click', '.start_menu_more_item', function (e) {
	var img = $(this).find('img').first();
	if (img.length && e.target !== img[0]) { img.trigger('click'); }
	startMenuMoreClose();
});

// A press anywhere outside More closes it while leaving the menu standing.
$(document).on('click', function (e) {
	var more = $('#start_menu_more_menu');
	if (!more.length || more.prop('hidden')) { return; }
	if ($(e.target).closest('.start_menu_more, #start_menu_more_menu').length) { return; }
	startMenuMoreClose();
});

// ---- the keyboard -----------------------------------------------------------
// Escape shuts More first, then the menu; the arrows walk the page row, the
// category row and the app rows, and Home/End jump to the ends of the app rows.
function startMenuFocusStep(list, current, dir) {
	var items = list.get();
	if (!items.length) { return; }
	var i = $.inArray(current[0], items);
	if (i < 0) { i = 0; }
	i = (i + dir + items.length) % items.length;
	$(items[i]).focus();
}

$(document).on('keydown', function (e) {
	var menu = $('#start_menu');
	if (!jawnosStartMenuOpen(menu)) { return; }
	var target = $(e.target);
	var inside = target.closest('#start_menu').length > 0;
	var on_toggle = target.closest('#start_menu_toggle, .start_menu_toggle_copy').length > 0;
	if (!inside && !on_toggle) { return; }
	var key = e.key || '';
	var code = e.keyCode || 0;
	var escape = (key === 'Escape' || key === 'Esc' || code === 27);
	if (escape) {
		e.preventDefault();
		var more = $('#start_menu_more_menu');
		if (more.length && !more.prop('hidden')) { startMenuMoreClose(); return; }
		$('#start_menu_toggle').attr('toggled', 'closed');
		startMenuCloser(0);
		if (inside) { startMenuFocusToggle(); }
		return;
	}
	if (!inside) { return; }
	// the two horizontal rows step their own tablist
	var chip = target.closest('.start_menu_menu, .start_menu_category');
	if (chip.length) {
		var left = (key === 'ArrowLeft' || code === 37);
		var right = (key === 'ArrowRight' || code === 39);
		if (left || right) {
			e.preventDefault();
			startMenuFocusStep(chip.closest('[role="tablist"]').find('.start_menu_menu, .start_menu_category'), chip, right ? 1 : -1);
			return;
		}
	}
	// the app rows walk the visible list, top to bottom
	var row = target.closest('.start_menu_item_open');
	if (row.length) {
		var rows = $('#start_menu .start_menu_item_open').filter(function () {
			return startMenuShown($(this).closest('.start_menu_item'));
		});
		var step = null;
		if (key === 'ArrowDown' || code === 40) { step = 1; }
		else if (key === 'ArrowUp' || code === 38) { step = -1; }
		else if (key === 'Home') { e.preventDefault(); rows.first().focus(); return; }
		else if (key === 'End') { e.preventDefault(); rows.last().focus(); return; }
		if (step !== null) {
			e.preventDefault();
			var i = rows.index(row);
			var next = Math.max(0, Math.min(rows.length - 1, i + step));
			if (next >= 0 && rows.length) { rows.eq(next).focus(); }
		}
	}
});

// the menu ships inside the page as well as over the socket, so do it once at load
$(function () { startMenuListify(); });

// ---- the panel's own motion -------------------------------------------------
// The menu is placed by taskbar.js and its markup is the server's; the only
// thing added here is the unfold. A desk with the effects off, or one that asked
// for reduced motion, never gets the class - it shows and hides as it always
// did. Every motion is a transform and an opacity on the panel, so nothing in
// the layout or the placement maths sees it.

// Longer than any level's open or fold; a ceiling, not the duration. The class
// must not outlive its animation (a throttled tab may never fire animationend).
var jawnosMenuMotionCeiling = 500;

function jawnosStartMenuMotionOn() {
	return (typeof jawnosWindowMotionAllowed == 'function') && jawnosWindowMotionAllowed();
}

// Open means visible and not already folding: a panel caught mid-fold is on its
// way out, so a press on the toggle is a fresh open, not another close.
function jawnosStartMenuOpen(menu) {
	menu = (menu && menu.length) ? menu : $('#start_menu');
	return menu.is(':visible') && !menu.hasClass('jawnos_menu_fold');
}

// Pure: which way the panel unfolds and from where, in its own box. `below` is
// true when it hangs under its button - a top bar, or the corner above a bottom
// one - so a top bar unfolds downward from the panel's top edge and a bottom bar
// upward from its foot. `x` is the button's centre as a fraction of the panel's
// width; the origin is clamped inside the panel so a button past its edge still
// reads as the corner it came from.
function jawnosStartMenuOrigin(below, x) {
	x = (x === null || x === undefined || !isFinite(x)) ? 0 : x;
	x = Math.max(0, Math.min(1, x));
	return {
		x: Math.round(x * 100),
		y: below ? 0 : 100,
		dy: below ? -6 : 6
	};
}

// The button the panel answered: the primary one when it is on screen, the copy
// an added bar carries otherwise (taskbar.js places the menu from the same pair).
function jawnosStartMenuToggleFor(menu) {
	var toggle = $('#start_menu_toggle').filter(':visible').first();
	if (!toggle.length) { toggle = $('.start_menu_toggle_copy:visible').first(); }
	return toggle;
}

function jawnosStartMenuMotionCancel(menu) {
	var el = menu && menu[0];
	if (!el) { return; }
	if (el.jawnosMenuTimer) { clearTimeout(el.jawnosMenuTimer); el.jawnosMenuTimer = null; }
	menu.removeClass('jawnos_menu_unfold jawnos_menu_fold');
	if (el.inert) { el.inert = false; }
}

// Hang the unfold's origin on the panel itself: which edge faces the button and
// how far across it the button sits. Read from the boxes the placer has just
// written, so it follows a menu that hangs over a bottom bar versus under a top
// one without asking the placer anything.
function jawnosStartMenuOriginApply(menu, toggle) {
	if (!menu.length || !toggle.length) { return; }
	var m = menu[0].getBoundingClientRect();
	var t = toggle[0].getBoundingClientRect();
	if (!(m.width > 0) || !(m.height > 0)) { return; }
	var below = m.top >= (t.top + (t.height / 2));
	var origin = jawnosStartMenuOrigin(below, ((t.left + (t.width / 2)) - m.left) / m.width);
	var style = menu[0].style;
	style.setProperty('--jm-origin-x', origin.x + '%');
	style.setProperty('--jm-origin-y', origin.y + '%');
	style.setProperty('--jm-menu-dy', origin.dy + 'px');
}

// The panel unfolding out of its button. Called after the render has shown and
// placed it, so the first frame is the open size at the open place: the click
// target is there from the first frame, the motion only paints it in.
function jawnosStartMenuUnfold(menu, st) {
	menu = (menu && menu.length) ? menu : $('#start_menu');
	if (!menu.length) { return; }
	jawnosStartMenuMotionCancel(menu);
	if (!jawnosStartMenuMotionOn()) { return; }
	var toggle = (st && st.length) ? st.filter(':visible').first() : $();
	if (!toggle.length) { toggle = jawnosStartMenuToggleFor(menu); }
	jawnosStartMenuOriginApply(menu, toggle);
	var el = menu[0];
	void el.offsetWidth;   // a re-open must start the keyframes again
	menu.addClass('jawnos_menu_unfold');
	el.jawnosMenuTimer = setTimeout(function () {
		el.jawnosMenuTimer = null;
		menu.removeClass('jawnos_menu_unfold');
	}, jawnosMenuMotionCeiling);
}

// The fast reverse. The panel takes no pointer while it leaves, so a press can
// never land on a menu that is already going, and it is hidden at the end - a
// closed menu is as unfocusable as it was before there was any motion.
function jawnosStartMenuFold(menu, st) {
	menu = (menu && menu.length) ? menu : $('#start_menu');
	if (!menu.length) { return; }
	if (!menu.is(':visible')) { jawnosStartMenuMotionCancel(menu); menu.hide(); return; }
	jawnosStartMenuMotionCancel(menu);
	if (!jawnosStartMenuMotionOn()) { menu.hide(); return; }
	var toggle = (st && st.length) ? st.filter(':visible').first() : $();
	if (!toggle.length) { toggle = jawnosStartMenuToggleFor(menu); }
	jawnosStartMenuOriginApply(menu, toggle);
	var el = menu[0];
	var done = false;
	var finish = function () {
		if (done) { return; }
		done = true;
		if (el.jawnosMenuTimer) { clearTimeout(el.jawnosMenuTimer); el.jawnosMenuTimer = null; }
		menu.off('animationend', onend);
		menu.removeClass('jawnos_menu_fold');
		menu.hide();
		el.inert = false;
	};
	var onend = function (ev) {
		// a child's own animation bubbles; only the panel's fold ends the close
		if (ev.target !== el) { return; }
		finish();
	};
	if (el.inert !== undefined) { el.inert = true; }
	menu.addClass('jawnos_menu_fold');
	menu.on('animationend', onend);
	el.jawnosMenuTimer = setTimeout(finish, jawnosMenuMotionCeiling);
}

function startMenuCloser(wait) {
	clearTimeout(startMenuTimeout);
	startMenuTimeout = setTimeout(function() {
		var start_menu = $('#start_menu');
		if ($('#start_menu').is(':visible')) {
			var m = mouse_position();
			var left = start_menu.offset().left;
			var top = start_menu.offset().top;
			var height = start_menu.height();
			var width = start_menu.width();
			if (wait == 0 || !((m.x > left && m.x < (left + width)) && (m.y > top && m.y < (top + height)))) {
				var st = $('#start_menu_toggle');
				st.attr('toggled', 'closed');
				startMenuSearchHide();
				jawnosStartMenuFold(start_menu, st);
			}
			else {
				startMenuCloser(7000);
			}
		}
	},wait);
}

// The System card is live while it is on screen: a phone plugged in a moment
// ago must show its new state without waiting for the next utility push. Poll
// it on a ten-second timer - long enough that the card is not itself work the
// machine has to do, short enough that a sync's rows and time left read as
// live - and skip the swap when the markup has not changed, so the card does
// not flicker every refresh. The route also tells the server's levels loop the
// card is on screen, so the house pass runs on its quick cadence.
var htopViewerTimer = null;
var htopViewerBusy = false;
function htopViewer() {
	var card = $('#htop_viewer');
	if (document.hidden || !card.length || !card.is(':visible') || !$('#start_menu').is(':visible')) {
		htopViewerSchedule();
		return;
	}
	if (htopViewerBusy) { return; }
	htopViewerBusy = true;
	$.ajax({
		url: '/manager/start_menu/htop_viewer',
		type: 'GET',
		success: function(response) {
			var live = $('#htop_viewer');
			if (live.length && response && response.html && live[0].outerHTML !== response.html) {
				live.replaceWith(response.html);
				appointment_chron();
			}
		},
		complete: function() {
			htopViewerBusy = false;
			htopViewerSchedule();
		}
	});
}

function htopViewerSchedule() {
	clearTimeout(htopViewerTimer);
	htopViewerTimer = setTimeout(function() { htopViewer(); }, 10000);
}

$(function() { htopViewerSchedule(); });

// WebUI on-page presence for the power log (docs/power-log.md): the tab socket
// tells the server when this page is visible, so the 60-second power sample
// records webui_visible and the rollup splits drain by WebUI on/off. Idempotent
// on the server; a periodic re-send covers a reconnect.
var jawnosPresenceVisible = null;
function jawnosPresenceSend(visible) {
	if (visible === jawnosPresenceVisible) { return; }
	jawnosPresenceVisible = visible;
	var socket = (typeof ws === 'object' && ws) ? ws['tab'] : null;
	if (!socket || socket.readyState != 1) { return; }
	try {
		socket.send(JSON.stringify({
			type: 'webui_visibility',
			visible: visible ? 1 : 0,
			device_id: (typeof windowEventDeviceId === 'function') ? windowEventDeviceId() : ''
		}));
	} catch (e) {}
}
function jawnosPresenceSync() {
	var visible = !document.hidden;
	jawnosPresenceSend(visible ? 1 : 0);
}
document.addEventListener('visibilitychange', jawnosPresenceSync);
window.addEventListener('focus', jawnosPresenceSync);
window.addEventListener('blur', jawnosPresenceSync);
window.addEventListener('pageshow', jawnosPresenceSync);
window.addEventListener('pagehide', function() { jawnosPresenceSend(0); });
setInterval(function() {
	jawnosPresenceVisible = null;
	jawnosPresenceSync();
}, 60000);
$(function() { jawnosPresenceSync(); });

$(document).on('click', '#browser_toggle', function() {
	var bt = $(this);
	if ($('#browser').is(':visible')) {
		$('#browser').hide();
		bt.css({'border-color': 'black' });
	} else {
		$('#browser').show();
		bt.css({'border-color': 'yellow' });
	}
});

// A DOS card in the games shelf opens the browser player: a desk and a phone
// have no DOSBox of their own, so the same game runs in js-dos. The row press
// is recorded by the list itself; windowMaker replaces an earlier player
// window rather than stacking a second one.
$(document).on('click', '.dos_game_toggle', function () {
	var id = $(this).attr('data-game');
	if (!id) { return; }
	$.ajax({
		url: '/manager/games/play',
		type: 'GET',
		data: { id: id, timestamp: Date.now() },
		success: function (response) {
			if (typeof windowMaker === 'function') { windowMaker(response); }
		},
		error: function () {
			var said = (typeof jawnosT === 'function') ? jawnosT('The game could not be opened.') : 'The game could not be opened.';
			if (typeof jawnosAlertText === 'function') { jawnosAlertText(said); }
		}
	});
});

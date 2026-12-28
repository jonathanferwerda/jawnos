/* [[js-split]]
   manager.js is part 1. The rest live in manager/ in name order:
     02_web_nfc.js                - Web NFC, the app camera, launch extras and phone facts
     03_box_office.js             - the clipboard, card picker and box-office ticket list
     04_search.js                 - ticket renewal and the search index/builders
     05_start_menu.js             - search results and toggle, the start menu and htop viewer
     06_appointment_distance.js   - the main image selector, appointment distance and detail controls
     07_timeshift.js              - the timeshift viewer, now resetter, notes/time inputs, delorean and calculator
     08_handbook.js               - web delete, graphicalize and the Handbook Today page
     09_app_back.js               - openApps, project accounts, manager reset and the app-back stack
     10_appointment_edit.js       - the appointment edit form and details/measures grabbers
     11_lock_session.js          - lock session, leave, the remote manager windows and the cache
     12_cards.js                 - the Cards app: deck chooser, solitaire, mahjong, tarot picker
     13_remote_access.js         - the appointment Connect group's Remote access code, waiting list and Confirm
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
var nfc = {
	scanning: false,
	writing: false,
	abort: new AbortController(),
	initialized: false,
	lastWrite: 0,
	lastReadKey: '',
	lastReadAt: 0
};
if (typeof jawnNfcAvailable === 'function' && jawnNfcAvailable()) {
	nfc['ndef'] = jawnNfcMake();
	nfcInitializer();
}
else { nfc['ndef'] = undefined; }

// The app's own camera (window.JawnCamera): mark the document so the native
// camera/video buttons render (appointment_wrapper keys its CSS off this class).
// Done at load, not on ready: a browser never sets it, and later-inserted
// appointment markup still inherits the rule.
if (typeof jawnCameraAvailable === 'function' && jawnCameraAvailable()) {
	document.documentElement.classList.add('jawn-app');
}

$(document).on('click', '.president_restart_trigger', function() {
	$.ajax({
		url:'/manager/president/restart',
		type: 'POST',
		success: function(response) {
			if (response == 'restarting') {
				if ($(this).attr('restart') == 'yes') {
					setTimeout(function() {

						window.location.reload();
					},3000);
				}
			}
		}
	});
});


if ('serviceWorker' in navigator) {
  window.addEventListener('load', () => {
    navigator.serviceWorker.register('/service_worker.js')
      .catch(err => console.log('Registration failed:', err));
  });
}


$(document).on('change', '#time_machine',function() {
	var ts = $(this).val();
	localStorage.setItem('time_machine',ts);
	// the words under the record controls are anchored on the view, so the open
	// windows must be asked again now that the centre has moved
	if (typeof jawnosTimePreviewRefreshAll == 'function') { jawnosTimePreviewRefreshAll(); }
});


var focused_input;
var startMenuTimeout;
// the menu's html per tab, so reopening a tab does not fetch (and re-stamp) it
// again - see startMenuToggle()
var startMenuHtml = {};
// The appointment window's reverse/forward walkman: by default it moves only
// the app whose record it sits under - the app's details are read at that
// moment while the house's time machine stays where it is. The walkman's
// Configure tick (Appt walkman controls global time) brings back the older
// behaviour of carrying the whole view there.
function jawnosApptWalkmanGlobal() {
	return (typeof jawnos_bar_settings != 'undefined') && jawnos_bar_settings['appt_walkman_global'] === 'checked';
}
$(document).on('click', '.time_jump', function() {
	var j = $(this);
	var appointment = j.closest('.appointment');
	var type = j.attr('type');
	var timestamp = j.attr('timestamp') || timestamp;
	var app = j.attr('app');
	var filter = localStorage.getItem('filter');
	$.ajax({
		url: '/manager/time_jump',
		type: 'GET',
		data: { timestamp: timestamp, filter: filter, type: type, app: app },
		success: function(response) {
			if (response.new_timestamp) {
				j.attr('timestamp',response.new_timestamp);
				j.closest('.walkman_controls').find('.time_jump').attr('timestamp',response.new_timestamp);
				jawnosApptWindowTimestampSet(j, response.new_timestamp);
				if (jawnosApptWalkmanGlobal()) {
					$('#time_machine').val(response.date);
					localStorage.setItem('time_machine',response.date);
					appointmentDetailsGrabber(j);
				}
				else {
					// the app alone reads its details at that moment; no clock moves
					appointmentDetailsGrabber(j, undefined, response.date);
				}
			}
			else {
				$('.time_jump').attr('timestamp',response.old_timestamp);
			}
		}
	});

});

$(document).ready(function() {
	pseudonymFreeSpaceFinder();
	if (!window.jawnos_solo_view) { windowRetriever(); }
	nfcListener();
	if ($('#search_engines')) {

	}
	focused_input = $('#search');
	initializer();
	calculator();
	boxOfficeMaker();
	// A restored associate has to be live, and the manager layout ships the
	// associate's hidden shell, so this is the page that can show one: ask for
	// the chunk now instead of calling assistantInitializer() from the shell.
	// The chunk's own mount starts the initializer; a page without the shell
	// never loads it.
	if ($('.assistant_view').length && typeof jawnosLoadApp == 'function') {
		jawnosLoadApp('assistant');
	}
	// The padlock poll and in-place prompt are manager-only now: the locked page
	// owns its own single poll, so this chunk must load only on the page with a
	// taskbar. Asking for it here (through the host) keeps a change to it a
	// `chunks` swap, not a universal.js reload. The widget page has the hidden
	// #taskbar and ran this poll from universal.js before.
	if (document.getElementById('taskbar') && typeof jawnosLoadApp == 'function') {
		jawnosLoadApp('padlock');
	}
});


// ---- floating panels remember where they were -------------------------------
// The Guide's associate, the Coding agents and the Agents list float over the
// whole screen and drag by their header. A panel's place is kept in the app's
// window_places store - the one the windows use, so it rides the debrief and
// comes back after a restart, not only a refresh. A panel saves it when dragged
// or resized; the associate also saves the place it opens at, so a remembered
// conversation returns to the same spot even if it was never moved.
function jawnosPanelPosSave(key, panel) {
	if (!key || !panel || !panel.length) { return; }
	var left = parseFloat(panel.css('left')), top = parseFloat(panel.css('top'));
	if (isNaN(left) || isNaN(top)) { return; }
	var spot = { left: Math.round(left), top: Math.round(top) };
	// The size is kept with the place: a panel resized by hand opens at that
	// size next time, on this device. Only an inline size counts - a panel that
	// has merely been dragged keeps its own default, which lets a content-sized
	// list grow and the keyboard keep each page's own height.
	var inline = panel[0].style;
	var width = parseFloat(panel.css('width')), height = parseFloat(panel.css('height'));
	if (inline.width && isFinite(width) && width > 0) { spot.width = Math.round(width); }
	if (inline.height && isFinite(height) && height > 0) { spot.height = Math.round(height); }
	// A half-snapped associate is a place of its own too: the side rides with
	// the spot so a reload puts the half back, and the free box it will grow
	// from on the next drag-out rides with it.
	var view = panel.attr('view');
	if (view === 'left' || view === 'right') { spot.view = view; }
	var free = panel.attr('free_dimensions');
	if (free) { spot.free = free; }
	// The layer rides with the place: a free Guide associate shares the
	// windows' z order, so its z is what puts it over or under the window it
	// overlaps. Without it a reload brought the panel back at its spot but at
	// whatever z the restore happened to hand it, under windows it had been
	// left on top of. Only an inline z counts, the same rule as the size.
	var z = parseInt(panel.css('z-index'), 10);
	if (inline.zIndex && !isNaN(z)) { spot.z = z; }
	jawnosPanelSpotSet(key, JSON.stringify(spot));
}
function jawnosPanelPosRestore(key, panel) {
	if (!key || !panel || !panel.length) { return false; }
	var raw = (typeof jawnosPanelSpotGet === 'function') ? jawnosPanelSpotGet(key) : null;
	if (!raw) { return false; }
	var s = null;
	try { s = JSON.parse(raw); } catch (e) { return false; }
	if (!s || typeof s.left !== 'number' || typeof s.top !== 'number') { return false; }
	// A Guide associate comes back at the z it was left at, over or under the
	// same windows. The counter is pulled up to it so the next raise (a
	// window's or an associate's) lands above it instead of under it. Other
	// panels keep their own bands and do not move the window counter.
	if (typeof key == 'string' && key.indexOf('guide:') === 0 && typeof s.z == 'number' && isFinite(s.z)) {
		panel.css('z-index', s.z);
		panel.data('restored_z', s.z);
		if (typeof top_level_now != 'undefined' && s.z > (Number(top_level_now) || 0)) { top_level_now = s.z; }
	}
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	// a panel is held under the same ceiling its drag obeys, so a place saved on a
	// larger screen cannot put its header behind a top taskbar or the clothesline
	var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
	// A half-snapped associate keeps its side: the half box is measured afresh on
	// this screen, so a place saved on a wider desk still lands on the glass.
	if (s.view === 'left' || s.view === 'right') {
		if (typeof s.free === 'string') { panel.attr('free_dimensions', s.free); }
		panel.attr('view', s.view);
		if (typeof windowHalfRect === 'function') {
			var half = windowHalfRect(s.view);
			panel.css({ 'left': half.left + 'px', 'top': half.top + 'px', 'width': half.width + 'px', 'height': half.height + 'px', 'right': 'auto', 'bottom': 'auto', 'max-height': Math.max(180, half.height) + 'px' });
			return true;
		}
	}
	// apply a remembered size before measuring, so the place is clamped against
	// the box the panel will really wear
	var saved_w = 0, saved_h = 0;
	if (typeof s.width === 'number' && s.width > 0) {
		saved_w = Math.min(s.width, Math.max(160, $(window).width() - 8));
		panel.css('width', saved_w + 'px');
	}
	if (typeof s.height === 'number' && s.height > 0) {
		saved_h = Math.min(s.height, Math.max(120, $(window).height() - limit - bar - 8));
		panel.css('height', saved_h + 'px');
	}
	// keep it on screen if the window has since shrunk; a hidden panel has no box
	// to measure, and a zero width simply leaves the stored spot alone
	var w = saved_w || panel.outerWidth() || 0, h = saved_h || panel.outerHeight() || 0;
	var left = Math.max(0, Math.min(s.left, $(window).width() - w));
	var top = Math.max(limit, Math.min(s.top, $(window).height() - h - bar));
	panel.css({ left: left + 'px', top: top + 'px', right: 'auto', bottom: 'auto' });
	return true;
}

// A right/bottom anchored panel gets a left/top before it is resized, so the
// widget can grow it without the two anchors stretching the box.
function jawnosPanelAnchor(panel) {
	if (!panel || !panel.length) { return; }
	if (panel.css('right') == 'auto' && panel.css('bottom') == 'auto') { return; }
	var rect = panel[0].getBoundingClientRect();
	panel.css({ left: rect.left + 'px', top: rect.top + 'px', right: 'auto', bottom: 'auto' });
}

// A chat panel is sized by its edge or corner. The stop clamps it on screen
// (a corner can reach past the desk) and keeps the size beside its place.
function jawnosPanelResizable(panel, keyOf) {
	if (!panel || !panel.length || !$.fn.resizable || panel.hasClass('ui-resizable')) { return; }
	panel.resizable({
		handles: 'e, s, se',
		minWidth: 240,
		minHeight: 180,
		start: function () { jawnosPanelAnchor($(this)); },
		stop: function () {
			var p = $(this);
			var w = p.outerWidth(), h = p.outerHeight();
			var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
			var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
			var left = parseFloat(p.css('left')) || 0;
			var top = parseFloat(p.css('top')) || 0;
			left = Math.max(0, Math.min(left, Math.max(0, $(window).width() - w)));
			var highest = Math.max(limit, $(window).height() - h - bar);
			top = Math.max(limit, Math.min(top, highest));
			p.css({ left: left + 'px', top: top + 'px', right: 'auto', bottom: 'auto' });
			// A half associate resized by hand is no longer the half: the new box is
			// the person's own size, and the next drag-out works from it.
			if (p.attr('view') === 'left' || p.attr('view') === 'right') { p.removeAttr('view'); }
			if (typeof assistantGrowInput === 'function') { p.find('.assistant_question').each(function () { assistantGrowInput(this); }); }
			// a tiled panel is placed by its pile, not by a free spot; leave the
			// stored place alone until it is dragged out
			if (typeof windowTiledSlot != 'function' || windowTiledSlot(p) < 0) {
				jawnosPanelPosSave((typeof keyOf == 'function') ? keyOf(p) : keyOf, p);
			}
		}
	});
}

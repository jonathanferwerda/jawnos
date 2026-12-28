var heartbeatSettle = {};

// A beat carries fields the sending tab chose (its pathname, user agent, the
// names of its windows), and the controller paints them for every viewer. They
// are text here, never markup: escape each one before it joins a string that
// becomes HTML. syncEscape in websocket.js does the same through the DOM.
function hbEscape(value) {
	return $('<div>').text(value == null ? '' : String(value)).html()
		.replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function stayingAlive(data) {
	if (!data) { return; }
	var now = Date.now();
	var apps = data.apps || (data.app ? [data.app] : []);
	apps.forEach(function (app) {
		if (ws[app]) { ws[app]['stayingAlive'] = now; }
	});
	if (data.beats) {
		Object.keys(data.beats).forEach(function (app) {
			var beat = data.beats[app];
			if (!beat) { return; }
			if (!beat.app) { beat.app = app; }
			stayingAliveOne(beat);
		});
		return;
	}
	stayingAliveOne(data);
}

function stayingAliveOne(data) {
	var now = Date.now();

	if (!data || !data.app) { return; }
	if (ws[data.app]) { ws[data.app]['stayingAlive'] = now; }
	// A header a start or stop pushed can miss a tab that was reconnecting. The
	// beat names what this page is wearing; the server answers any newer one.
	if (data.headers && typeof jawnosHeaderApply === 'function') {
		var header_at = data.header_at || {};
		$.each(data.headers, function (app, html) {
			jawnosHeaderApply(app, html, header_at[app] || 0);
		});
	}
	// The pulse is the liveness signal the Controller exists for, so it is painted
	// on every beat - a slim beat too. Two style writes cost nothing; the heavy
	// neighbour work below still waits for a full beat.
	clearTimeout(heartbeatSettle[data.app]);
	$('.heartbeating[app="' + data.app + '"]').css({'transform': 'transform 0.25s ease scale(1.1)', '-webkit-transform':'scale(1.1)' });
	// this was a 200ms interval that kept running until the next heartbeat (or
	// forever if heartbeats stopped) - a single timeout is all the pulse needs
	heartbeatSettle[data.app] = setTimeout(function() {
		$('.heartbeating[app="' + data.app + '"]').css({'transform': 'transform 0.25s ease scale(1.0)', '-webkit-transform':'scale(1.0)' });
	},250);
	// A slim beat is the server saying "still here; nothing on screen changed".
	// There is no neighbour list to rebuild.
	if (data.slim) { return; }
	var closer = $('.close_appointment[app="' + data.app + '"]');
	var neighbours = $('.neighbours[app="' + data.app + '"]');
	neighbours.find('.neighbour').each((i,n) => { n.remove() });
	data.neighbours = (data.neighbours || []).sort((a, b) => a.browser_tab_id.localeCompare(b.browser_tab_id));
	if (typeof jawnosControllerVisible == 'function' ? jawnosControllerVisible() : $('#controller').is(':visible')) {
		$.each(data.neighbours, function(i,n) {

			var neighbour = neighbours.find('.neighbour[browser_tab_id="' + n['browser_tab_id'] + '"]');
			if (neighbour.length > 0) {
				var neighbour_check = $.grep(data.neighbours, function(t,it) { return n.browser_tab_id == t.browser_tab_id });

				if (neighbour_check.length != 0 ) { 
					// remove
					$.each(neighbour, function(u,m) { $('.neighbour[browser_tab_id="' + n.browser_tab_id + '"]').remove() }); 
				}
				else {
					var neighbour = neighbours.find('.neighbour[browser_tab_id="' + n['browser_tab_id'] + '"]');
					$.each(neighbour,function(i,v) { 
						$(v).css({'background-color': 'green'}); 
					});
				}

			}
			else {
				var windows = n.windows ? (JSON.parse(n.windows) || {}) : {};
				var neighbour_windows = '';
				$('#musicData').html('');
				if (data['app'] == 'tab') {
					neighbour_windows += '<img class="little_thumb neighbour_link" bti="' + hbEscape(n.browser_tab_id) + '" src="/images/make believe/clover.png">';
					neighbour_windows += '<img class="little_thumb neighbour_refresh" bti="' + hbEscape(n.browser_tab_id) + '" src="/icons/lymeboard/star.png">';

					$.each(windows, function(item,value) {
						if (value.type == 'window') {
							neighbour_windows += ' <button data-app="' + hbEscape(value['app']) + '" data-now="' + hbEscape(now) + '" class="neighbour_window" style="border: solid; border-radius:12px; font-size:21px; padding-top:2px;" app="' + 
								hbEscape(item) + '" shorthand="' + hbEscape(value['shorthand_name']) + '" formatted_name="' + hbEscape(value['formatted_name']) + '">' + hbEscape(value['shorthand_name']) + 
								'</button>';
						}
						$('#musicData').append(hbEscape(value['shorthand_name']));
					});
					neighbours.append('<span style="word-break:break-word;" browser_tab_id="' + hbEscape(n.browser_tab_id) + '" local_address="' + hbEscape(n.local_address) + '"' +
						'remote_address="' + hbEscape(n.remote_address) + '" class="neighbour"  style="height: 30px; overflow:scroll;" >' +
						'<div><b>' + hbEscape(n.room) +'<b></div><br>' + hbEscape(n.pathname) + '<br><i>' + hbEscape(n.remote_address) + '</i> on ' + hbEscape(n.local_address) + '<br><b>' + hbEscape(n.user_agent) + '</b><br>' +
						'<span class="neighbour_windows">' + neighbour_windows + '</span></span>'
					);
				}

				else if (data['app'] == 'music') {

					// The beat sends '' when this tab has no track to report (its player
					// window is closed or locked), which is not JSON - treat it as absent,
					// the same as a peer that never played anything.
					if ( n.music_data ) {
						var md = n.music_data ? (JSON.parse(n.music_data) || {}) : {};
						var height = 200;
						var width = height * md.title.ratio;
						var vidya = '';
						if (md.title.image) {
							vidya = '<img class="video_preview" width="' + width + '" height="' + height + '" style="border:2px;border-radius:12px;" file="' + hbEscape(md.file) + '" current_time="' + hbEscape(md.current_time) + '" src="' + hbEscape(md.title.image) + '">';
						}
						var volume = 1;
						if (md.interface) {
							volume = $(md.interface).find('#music_volume').val();
						}
						// the transport glyphs follow the desk's icon set; the helper lives
						// in taskbar_sound.js, earlier in this same bundle, but a page that
						// somehow lacks it keeps the hand-drawn jpg
						var setPath = function (name, fallback) {
							return typeof jawnosIconSetPath === 'function' ? jawnosIconSetPath(name, fallback) : fallback;
						};
						neighbours.append('<span style="" class="neighbour" browser_tab_id="' + hbEscape(n.browser_tab_id) + '">' +
						'<br><span class="media_controls">' + 
						'<img class="little_thumb remote_media_control" control="prev" browser_tab_id="' + hbEscape(n.browser_tab_id) + '" src="' + hbEscape(setPath('prev', '/icons/prev.jpg')) + '">' +
						'<img class="little_thumb remote_media_control" control="play" browser_tab_id="' + hbEscape(n.browser_tab_id) + '" src="' + hbEscape(setPath('play', '/icons/play.jpg')) + '">' +
						'<img class="little_thumb remote_media_control" control="next" browser_tab_id="' + hbEscape(n.browser_tab_id) + '" src="' + hbEscape(setPath('next', '/icons/next.jpg')) + '"><br>' + vidya + '<br>' +
							'<progress style="width:100%;height:30px;" value="' + hbEscape(md.currentTime) + '" control="progress_bar" class="remote_media_control" data-label="Progress" max="' + hbEscape(md.total_time) + '"></progress><br>' +
							'<progress style="width:100%;height:30px;" class="remote_media_control" control="volume_control" value="' + hbEscape(volume) + '" data-label="Volume"></progress>' +
							'</span><br>' +
							hbEscape(md.title.artist) + '<br>' + hbEscape(md.title.album) + '<br>' + hbEscape(md.title.song) + '<br>' + 
							numeral(md.currentTime).format('00:00:00') + '/' + numeral(Math.abs(md.total_time)).format('00:00:00') + 
							'<br><div class="track_item_preview" style="display:none;">' + hbEscape(md.title.playing) + '</div></span>'
						);
					}
				}
				else if (data['app'] == 'server') {
					var jd = n.jp_data ? (JSON.parse(n.jp_data) || {}) : {};
					$.each(jd, function(ji,jv) {
						var height = 200;
						var width = height * jd.ratio;
						neighbours.append('<span class="neighbour" browser_tab_id="' + hbEscape(n.browser_tab_id) + '"><br>' +
							'<img class="jp_preview video_preview" style="border:2px;border-radius:12px;" height="' + height + '" width="' + width + '" src="' + hbEscape(jv.image) + '">' +
							'</span>'
						);
					});
					if (data['template']) { 
						if (data['template'] != $('.server_neighbour[browser_tab_id="' + n.browser_tab_id + '"]').html() ) {
							neighbours.append(data['template']); 
						}
					}

				}
				else if (data['app'] == 'mail') {
					neighbours.append('mail');
				}
				else {
					var everything = [];
					var seen = 0;
					$('#everything_socket').find('button').each(function(i,v) {
						if ($(v).attr('app') == data.app) {
							seen = 1;
						}
					});
					if (data['template']) {
						if (seen == 0) {
							$('#everything_socket').append('<span style="" status="active" app="' + hbEscape(data.app) + '" class="everything_neighbour neighbour">' + 
								data['template'] + 
								'</span><br><button data-app="' + hbEscape(data.app) + '" data-now="' + hbEscape(now) + '" class="heartbeating everything" timestamp="' + hbEscape(now) + '" app="' + hbEscape(data.app) + '">' + hbEscape(format_name(data.app)) + '</button>'
							);
						}
						else if (seen == 1) {
							$('#everything_socket').find('.heartbeating.everything[app="' + data.app + '"]').attr('timestamp', now);
							$('#everything_socket').find('.everything_neighbour[app="' + data.app + '"]').html(data['template']);
						}
					}
					else {
						if (seen == 0) {
							$('#everything_socket').append('<button data-app="' + hbEscape(data.app) + '" data-now="' + hbEscape(now) + '" class="heartbeating everything" timestamp="' + hbEscape(now) + '" app="' + hbEscape(data.app) + '">' + hbEscape(format_name(data.app)) + '</button>');
						}
						else if (seen == 1) {
							$('#everything_socket').find('.heartbeating.everything[app="' + data.app + '"]').attr('timestamp', now);
						}
					}
				}
			}
		});

		// No per-app interval here: the pulse is one 250ms settle, and stale
		// buttons are pruned on each full (non-slim) beat below.
		$('.heartbeating').each(function(i,v) {
			if ($(v).attr('timestamp') < ( now - stayingAliveInterval * 7) ) {
				$(v).remove();
			}
		});
	}
}


// A neighbour's window button (and the everything bar's beat) carries the app
// and the beat's timestamp as data attributes now: the values are names and
// numbers, not a call written into an attribute, so a window name can never
// become script.
$(document).on('click', '.neighbour_window, .heartbeating.everything', function() {
	var button = $(this);
	if (typeof appointmentGrabber === 'function') {
		appointmentGrabber(button.attr('data-app'), button.attr('data-now'));
	}
});

$(document).on('click', '.remote_media_control', function(e) {
	var control = $(this).attr('control');
	var destination = $(this).attr('browser_tab_id');
	var value = $(this).val();
	if ($(this).is('progress')) {
		 var total_width = $(this).width();
	  var current_location = e.offsetX;
	  value = (current_location / total_width);
	}
	var data = {
		app: 'music',
		control: control,
		destination: destination,
		value: value,
		type: 'remote_control'
	};
	$.ajax({
		url: 'manager/ws/remote_control',
		type: 'POST',
		data: data,
		success: function(response) {
			$(this).css({'transform': 'transform 0.25s ease scale(1.1)', '-webkit-transform':'scale(1.1)' });
			setTimeout(function() {
				$(this).css({'transform': 'transform 0.25s ease scale(1.0)', '-webkit-transform':'scale(1.0)' });
			},300);
		}
	});
});

$(document).on('click', '.neighbour_link', function() {
	var l = $(this);
	var browser_tab_id = l.attr('bti');
	var status = 'off';
	if (l.hasClass('active')) {
		l.removeClass('active');
	}
	else {
		l.addClass('active');
	}
});


$(document).on('click', '.neighbour_publish', function() {
	var ip = $(this).attr('ip');
	var uuid = $(this).attr('uuid');
	var browser_tab_id = $(this).attr('browser_tab_id');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/magazine/neighbour_publish',
		data: { ip: ip, timestamp: timestamp, browser_tab_id: browser_tab_id, uuid: uuid },
		success: function(response) {
			if (response == 'success') {
				$('#websocket_list').css({ 'background-color': 'green' });
				setTimeout(function() {
					$('#websocket_list').css({ 'background-color': 'yellow' });
				},2000);
			}
		}
	});
});

$(document).on('click', '.neighbour_status', function() {
	var s = $(this);
	var status = s.attr('status');
	var timestamp = Date.now();
	var ip = s.attr('ip');
	$.ajax({
		url: '/manager/neighbour_status',
		type: 'POST',
		data: { timestamp: timestamp, status: status, ip: ip },
		success: function(response) {
			s.attr('status', response['status']);			
		}
	});
});

$(document).on('click', '.video_preview', function() {
	var preview = $(this);
	if (tree.sound.playing != undefined) {
		tree.sound.currentTime = preview.attr('current_time');
	}
	else {
		mediaMaker({ file: preview.attr('file'), currentTime: preview.attr('current_time') });
		var track_preview = preview.closest('.neighbour').find('.track_item_preview').html();
		$('#files').prepend(track_preview);
	}

});

function websocketStop(app) {
	var timestamp = Date.now();
	var closer = $('.close_appointment[app="' + app + '"]');
	var browser_tab_id = sessionStorage.getItem('browser_tab_id');

	// The music socket is the house's playback line, not the music window's
	// private one: closing that window (or a pane inside it) calls this with
	// app = music, and the socket must outlive the window. Only a healthy socket
	// is spared - a socket that is no longer open still falls through and is
	// dropped, which is what the heartbeat and the status check call this for,
	// and websocketStart then builds it again. Closing every socket at once
	// (the desktop clear) does not pass an app name, so it still takes music.
	if (app == 'music' && ws[app] && ws[app].readyState == 1) { return; }

	if (app && ws[app]) {
		if ( ws[app] ) { ws[app].close(); ws[app] = null;	delete ws[app]; };
		clearInterval(heartbeat[app]);

		$.each(ws, function(i,v) {
			if (i.match(app + '@')) {
				ws[i].close(); ws[i] = null;	delete ws[i];
			}
		});
		//closer.trigger('click');
		closer.css({'background-color':'red'});
	}
	else if (!ws[app] && app) {
		$.ajax({
			url: '/manager/ws_close',
			type: 'GET',
			data: { 
				browser_tab_id: browser_tab_id,
				app: app,
				timestamp: timestamp
			},
			success: function(response) {
				
			},
			error: function(err) {console.log('Error:', err) }
		});
	}
	else if (!app) {
		if (wsBus) { wsBus['deliberate'] = 1; try { wsBus.close(); } catch (e) {} wsBus = null; }
		if (heartbeatAll) { clearInterval(heartbeatAll); heartbeatAll = 0; }
		$.each(ws, function(i,v) {
			if (i != 'tab' || i != 'music' || i != 'server') {
				closer = $('.close_appointment[app="' + i + '"]');
				if (ws[i] != null) { ws[i].close(); }
				ws[i] = null;
				delete ws[i];
				clearInterval(heartbeat[i]);
				delete heartbeat[i];
				//closer.trigger('click');
			}
		});

	}
	delete heartbeat[app]; 
	if (windowVisible == 1) {
		websocketStart();
	}
}

function lockScreen() {
	// The screen going away closes the app padlocks with it. The grant is
	// dropped on the server for this screen alone and the visible content is
	// cleared at once; coming back redraws the locked view.
	if (typeof jawnosMediaLockdown === 'function') { jawnosMediaLockdown('', true); }
	if (typeof jawnosMediaLockBeacon === 'function') { jawnosMediaLockBeacon(''); }
}
function unlockScreen() {
	// The screen is back: draw what the server now says (locked, unless a fresh
	// print was given while it was away). The lock itself was sent when the
	// screen went away; sending it again would reach the other windows too.
	if (window.jawnosMediaLockPending && typeof jawnosMediaRefresh === 'function') {
		var apps = window.jawnosMediaLockPending;
		window.jawnosMediaLockPending = null;
		jawnosMediaRefresh(apps);
	}
	// A screen coming back is also a coming-to-front signal: rebuild the sockets
	// now instead of leaving a socket that slept to the next scheduled beat.
	if (typeof websocketFront === 'function') { websocketFront(); }
}


document.addEventListener("visibilitychange", function(e) {
	if (document.hidden) {
		lockScreen();
		$('#search').val('');
	}
	else {
		unlockScreen();
	}
});

// ---- following a code change without throwing the page away -------------------
// The server stamps the running code with a fingerprint, grouped part by part
// (subs::code_revision), and sends it on every socket connect. A page carries
// the parts it was rendered with (window.jawnos_page_parts), so the comparison
// is honest even across a reload: a page served by an old worker still sees the
// difference instead of trusting a note the previous page wrote.
//
//   css    - point every stylesheet link at the new build; the browser re-fetches
//            a changed href, so a restyle lands live
//   views  - re-render the open windows from the server, in place
//   server - the same re-render, and the version label moves
//   widgets - the widget host imports the new module and swaps each mounted
//            widget in place, carrying its state across; no reload
//   chunks - the chunk host fetches and syntax-checks the new classic chunk,
//            tears the old instance down through its tracked ctx, injects the
//            script and re-mounts the factory; no reload
//   js     - cannot be swapped under a running page: the bundle is one classic
//   shell    concatenated script, and running it again would double every handler
//            it binds. These ask for one reload: at once when the tab is hidden
//            and Auto-reload is on, otherwise with a small press-to-update pill.
//
// The live parts (css, views, widgets, chunks) are applied even when a script
// change is also waiting, so the windows, widgets, chunks and styles are current
// while the person decides to take the scripts.

function jawnosPageParts() {
	var p = window.jawnos_page_parts;
	return (p && typeof p === 'object') ? p : null;
}

function jawnosRevisionArrived(parts, version, was) {
	if (!parts) { return; }
	var page = jawnosPageParts();
	if (!page) {
		// A page served before the page carried its own parts (a deploy in
		// progress): keep the one-reload guard the old code used.
		var stored = null;
		try { stored = JSON.parse(sessionStorage.getItem('jawnos_revision_parts') || 'null'); } catch (e) { stored = null; }
		if (!stored || !stored.js) {
			var page_version = (typeof jawnos_version !== 'undefined') ? String(jawnos_version) : '';
			try { sessionStorage.setItem('jawnos_revision_parts', JSON.stringify(parts)); } catch (e) {}
			if (version && page_version && String(version) !== page_version) { jawnosUpdateQuietReload(parts, version); return; }
			return;
		}
		page = stored;
	}
	var moved = function (k) { return (parts[k] || '') !== (page[k] || ''); };
	var what = { js: moved('js'), shell: moved('shell'), css: moved('css'), views: moved('views'), widgets: moved('widgets'), chunks: moved('chunks'), server: moved('server') };
	// A widget or a classic chunk is a script part that swaps without a reload:
	// the host re-mounts it under the tracked ctx and hands it the old state.
	// Do it before the css/views re-render so a landing that moves both leaves the
	// app current too; a landing that also moves js reloads afterwards, and the
	// swap simply did not hurt.
	var page_moved = false;
	if (what.widgets) {
		if (typeof jawnosWidgetsRefresh === 'function') { jawnosWidgetsRefresh(parts.widgets); }
		page.widgets = parts.widgets;
		page_moved = true;
	}
	if (what.chunks) {
		if (typeof jawnosChunksRefresh === 'function') { jawnosChunksRefresh(parts.chunks); }
		page.chunks = parts.chunks;
		page_moved = true;
	}
	if (what.css || what.views || what.server) {
		jawnosUpdateInPlace(version, what, parts);
		// These took effect on this page; the next connect must not apply them
		// again. js and shell stay old until the reload actually lands.
		if (what.css) { page.css = parts.css; }
		if (what.views) { page.views = parts.views; }
		if (what.server) { page.server = parts.server; }
		page_moved = true;
	}
	if (page_moved && page !== jawnosPageParts()) {
		try { sessionStorage.setItem('jawnos_revision_parts', JSON.stringify(page)); } catch (e) {}
	}
	if (what.js || what.shell) { jawnosUpdateQuietReload(parts, version); return; }
	// The page is on the build the server is running: an earlier reload attempt
	// has succeeded, so the next move starts clean.
	try { sessionStorage.removeItem('jawnos_reload_attempts'); } catch (e) {}
	window.jawnos_update_requested = '';
}

// The native shells poke this on a timer (GTK GLib timeout, Android Handler):
// the page's own sockets/timers are what a hidden GTK page or a paused
// Android WebView (pauseTimers in onPause) may never run, so the revision
// that raises the pill could otherwise wait for a reopen. The fetch runs in
// page context, so it uses this origin's session/TLS and works for a peer
// manager too; jawnosRevisionArrived does the per-part comparison and keeps
// the pill-only/auto-reload policy exactly as the socket path does.
function jawnosNativeHealthCheck() {
	if (window.jawnos_health_check_busy || !jawnosPageParts() || typeof jawnosRevisionArrived !== 'function' || !window.$) { return; }
	window.jawnos_health_check_busy = 1;
	$.ajax({ url: '/manager/health', type: 'GET', dataType: 'json', cache: false, timeout: 4000 })
		.done(function (h) {
			window.jawnos_health_check_busy = 0;
			if (h && h.parts) { jawnosRevisionArrived(h.parts, h.version || '', h.boot || ''); }
		})
		.fail(function () { window.jawnos_health_check_busy = 0; });
}

// The stylesheet links move to the new build, losslessly; the windows re-render
// themselves. Nothing here reloads the page.
function jawnosUpdateInPlace(version, what, parts) {
	// the Configure bar carries the number, so it moves with the code it names
	if (version && typeof jawnosConfigureVersion === 'function') { jawnosConfigureVersion(version); }
	// Only a stylesheet move re-points the sheets. A views/server move used to
	// rewrite every href too, so every deploy re-downloaded all eight sheets on
	// the next reconnect - and a changed href discards the parsed sheet, so one
	// failed fetch (a worker restarting, a dropped connection) left the page
	// with no CSS at all: intrinsic-size icons the size of the window and a
	// dead layout until the app was reopened.
	if (version && what.css) {
		// An asset-only landing does not restart the tree, so the version in the
		// href can be unchanged. The css part is the content's identity: put it
		// on the URL so the link is really fetched again.
		var css_rev = (parts && parts.css) ? String(parts.css) : '';
		$('link[rel="stylesheet"]').each(function () {
			var old = this;
			var url = String($(old).attr('href') || '');
			if (url.indexOf('string=') < 0) { return; }
			var next = url.replace(/([?&]string=)[^&]*/, '$1' + encodeURIComponent(version));
			if (css_rev) {
				if (/[?&]rev=/.test(next)) { next = next.replace(/([?&])rev=[^&]*/, '$1rev=' + encodeURIComponent(css_rev)); }
				else { next += (next.indexOf('?') < 0 ? '?' : '&') + 'rev=' + encodeURIComponent(css_rev); }
			}
			if (next === url) { return; }
			var swap = function (href, tries) {
				var fresh = document.createElement('link');
				fresh.rel = 'stylesheet';
				fresh.href = href;
				// the old sheet stays parsed until the new one is in: an error
				// costs the new styles, never the page's layout
				$(fresh).one('load', function () { $(old).remove(); });
				$(fresh).one('error', function () {
					$(fresh).remove();
					if (tries > 0) {
						swap(href + (href.indexOf('?') < 0 ? '?' : '&') + 'retry=' + tries, tries - 1);
					}
				});
				document.head.appendChild(fresh);
			};
			swap(next, 1);
		});
	}
	if (what.views || what.server || what.css) { jawnosUpdateWindows(); }
	jawnosUpdateNote('updated live');
}

// Apps whose openers do more than re-render (they bring a socket, a second
// session or a viewer with them). They keep their running window and pick the
// new build up the next time they open; everything else re-draws in place.
var jawnos_update_bespoke = { gallery: 1, help: 1, handbook: 1, embedded: 1, mailbox: 1, email: 1, chat: 1, pen: 1, box_office: 1, store: 1, warehouse: 1, market: 1, measures: 1, budget: 1, studio: 1, terminal: 1, folders: 1, process_monitor: 1, music: 1, twirl: 1, cards: 1, marker: 1, editor: 1, synth: 1, ide: 1, relational: 1, travel: 1 };

function jawnosUpdateWindows() {
	var active = document.activeElement;
	var busy = active ? $(active).closest('.wind')[0] : null;
	$('.wind[app]').each(function () {
		var app = $(this).attr('app');
		// never yank the window someone is typing in, and leave the bespoke ones be
		if (!app || this === busy || jawnos_update_bespoke[app]) { return; }
		if (typeof jawnos_builtin_apps !== 'undefined' && !jawnos_builtin_apps[app]) { return; }
		// The opener mints its own stamp, so name the window in flight: the
		// render finds it in windowMaker and replaces it instead of appending
		// a second copy of the app on every live update.
		if (typeof jawnosWindowRefreshTargetSet == 'function') { jawnosWindowRefreshTargetSet(this); }
		if (typeof appWindowOpener === 'function') { appWindowOpener(app, Date.now(), { visible: 'yes' }); }
	});
}

// A transient line, the same corner the reload pill uses.
function jawnosUpdateNote(text) {
	if (!$('#jawnos_update_note').length) {
		$('body').append('<div id="jawnos_update_note" style="position:fixed;left:12px;bottom:12px;z-index:2147483000;background:var(--panel);border:1px solid var(--line);border-radius:9px;padding:5px 10px;font-size:12px;opacity:0;transition:opacity .25s ease;box-shadow:0 4px 14px rgba(0,0,0,.25);pointer-events:none;"></div>');
	}
	var note = $('#jawnos_update_note');
	note.text(text).css('opacity', .92);
	clearTimeout(window.jawnos_update_note_timer);
	window.jawnos_update_note_timer = setTimeout(function () { note.css('opacity', 0); }, 2600);
}

// Auto-reload on update is a per-device choice (Dev), default off. Off is pill
// only: the page waits for the person's press whether or not its window has
// focus. On takes a hidden tab at once, and also takes a note already shown if
// its tab then becomes hidden.
function jawnosUpdateAutoReload() {
	// The desktop app is always pill-only: reloading a hidden page there can
	// take the glass from another window. The webUI keeps the per-device choice.
	if (typeof window !== 'undefined' && window.jawnos_desktop_app) { return false; }
	try { return localStorage.getItem('jawnos_update_autoreload') === 'on'; } catch (e) { return false; }
}

// A page can be pinned to the build it loaded, from the IDE's Detach. It is a
// per-screen choice like Auto-reload: a script or shell move then waits for the
// press in every case, while stylesheets, templates, widgets and chunks still
// land live. The update note stays as the deliberate way to take the scripts,
// so a pinned page is never stuck without one.
function jawnosUpdateHold() {
	try { return localStorage.getItem('jawnos_update_hold') === 'on'; } catch (e) { return false; }
}

function jawnosUpdateHoldSet(on) {
	try { localStorage.setItem('jawnos_update_hold', on ? 'on' : 'off'); } catch (e) {}
}

// A script (or the shell) changed: one reload is the only safe answer. Off
// waits for the press even when the window is covered or otherwise unfocused;
// On takes a hidden tab at once. Either way a waiting page is still holding the
// previous build's keep-alive sockets, and the browser keeps them half-closed
// in its per-origin pool until it gives up on them (the laptop's "clicks held,
// then burst" after an update). Rebuild the sockets before raising the pill, so
// the waiting page is not paying for the update it has not taken.
function jawnosUpdateQuietReload(parts, version) {
	// Every beat carries the same parts until the page takes the update, so the
	// decision must be made once per move, not once per beat.
	var sig = parts ? [parts.js || '', parts.shell || ''].join('|') : '';
	if (sig && window.jawnos_update_requested === sig) { return; }
	window.jawnos_update_requested = sig;
	var save = function () { if (typeof jawnosCodingChatSave === 'function') { jawnosCodingChatSave(); } };
	save();
	// Pinned to this build: the press is the only way, even on a hidden tab.
	var auto = jawnosUpdateAutoReload();
	if (auto && !jawnosUpdateHold() && document.hidden) { jawnosReloadWhenReady(); return; }
	if ($('#jawnos_update_pill').length) { return; }
	// The page is going to wait: drop the old build's sockets now, so its
	// connection pool is free for the app while the press is pending.
	if (typeof websocketRebuild === 'function') { websocketRebuild(); }
	// a real button, not a text block: on a phone Chrome reads plain text as
	// something to touch-and-search, and a tap on "update" offered a web search.
	// A button with no selectable text is only ever a thing to press.
	var pill = $('<button type="button" id="jawnos_update_pill" hint="A new build has shipped" style="position:fixed;left:12px;bottom:12px;z-index:2147483000;background:var(--panel);border:2px solid var(--line);border-radius:10px;padding:7px 12px;font-family:inherit;font-size:13px;color:inherit;line-height:1.2;-webkit-appearance:none;appearance:none;cursor:var(--jawnos-cursor-pointer, pointer);-webkit-user-select:none;user-select:none;-webkit-touch-callout:none;touch-action:manipulation;box-shadow:0 6px 18px rgba(0,0,0,.35);">A fix has shipped — <b>press to update</b></button>');
	pill.on('click', function () { save(); jawnosReloadWhenReady(); });
	$('body').append(pill);
	// A note shown in view waits for the press, but a tab that becomes hidden
	// takes it at once - if Auto-reload is on now and the page is not pinned.
	// The switches are read when the event fires, not when the pill was raised,
	// so turning either off after the pill appeared really does stop the
	// hidden-tab reload, and turning it on after the pill appeared arms it.
	$(document).off('visibilitychange.jawnos_update_pill').on('visibilitychange.jawnos_update_pill', function () {
		if (document.hidden && $('#jawnos_update_pill').length && jawnosUpdateAutoReload() && !jawnosUpdateHold()) { save(); jawnosReloadWhenReady(); }
	});
}

// Reload, but only once the tree is actually answering WITH THE NEW BUILD. An
// update is a push followed by a restart: the tab's socket reconnects and hands
// out the revision while the tree is still coming back, and a bare reload in
// that window lands on a closed port - the browser's own error page - leaving
// the app stranded until it is re-entered from the dashboard. So ask the health
// route (which trusts a local caller, so it needs no session) until its answer
// proves the new build is what is serving: a restart since this page loaded
// (the boot stamp moved) or a different version. A 200 from the tree being
// replaced proves only that it is still up - reloading into it comes back to
// this same page and the update never lands. If it never proves, reload anyway,
// so a tab is never frozen waiting on a dead tree.
function jawnosReloadWhenReady(attempt) {
	attempt = attempt || 0;
	var page_parts = jawnosPageParts() || {};
	var go = function () {
		var n = 0;
		try { n = parseInt(sessionStorage.getItem('jawnos_reload_attempts') || '0', 10) || 0; } catch (e) { n = 0; }
		try { sessionStorage.setItem('jawnos_reload_attempts', String(n + 1)); } catch (e) {}
		location.reload();
	};
	var page_boot = window.jawnosPageBoot || '';
	var page_version = (typeof jawnos_version !== 'undefined') ? String(jawnos_version) : '';
	// A tree caught between two builds can serve an old page from a worker that
	// is still draining. A few honest retries are fine; a loop is not. When the
	// bound is reached the next beat starts the attempt again.
	var tries = 0;
	try { tries = parseInt(sessionStorage.getItem('jawnos_reload_attempts') || '0', 10) || 0; } catch (e) { tries = 0; }
	if (attempt === 0 && tries >= 4) {
		jawnosUpdateNote('the server is still starting; this page will update when it answers');
		window.jawnos_update_requested = '';
		return;
	}
	var again = function () {
		if (attempt < 40) { setTimeout(function () { jawnosReloadWhenReady(attempt + 1); }, 1000); }
		else { go(); }
	};
	$.ajax({ url: '/manager/health', type: 'GET', dataType: 'json', cache: false, timeout: 4000 })
		.done(function (h) {
			h = h || {};
			var boot = h.boot ? String(h.boot) : '';
			var version = h.version ? String(h.version) : '';
			var hp = h.parts || null;
			var parts_moved = false;
			if (hp) {
				parts_moved = ['js', 'shell'].some(function (k) { return (hp[k] || '') !== (page_parts[k] || ''); });
			}
			var comparable = (boot && page_boot) || (version && page_version) || !!hp;
			var moved = (boot && page_boot && boot !== page_boot)
				|| (version && page_version && version !== page_version)
				|| parts_moved;
			// an answer carrying neither stamp cannot be compared: take it as
			// ready, as before, rather than waiting out the bound
			if (moved || !comparable) { go(); return; }
			again();
		})
		.fail(again);
}

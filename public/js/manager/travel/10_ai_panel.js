/* The Travel AI panel: one question about the ground the window is showing.
   It has the same layer shape as the street, 3D, globe, basemap and world
   layers inside a Travel window: a title bar, a close button and a stage. The
   log is a list of questions and answers; the input asks the Travel route
   with the view's own bounds, zoom and provider, so the server can gather the
   house's facts about that ground (measured maps, places, the saved look) and
   answer. The panel never sends raw coordinates to the model: the client
   sends the view's bounds to the house, and the house sends names and counts
   in the prompt. */
function travelAiNote(text, win) {
	var w = travelWindowBind(win);
	var note = travelPick(w, '#travel_ai_note');
	if (text) { note.text(text).css('display', 'block'); }
	else { note.text('').css('display', 'none'); }
}

function travelAiRow(kind, text, win) {
	var w = travelWindowBind(win);
	var log = travelPick(w, '#travel_ai_log');
	if (!log.length) { return $(); }
	var row = $('<div class="travel_ai_row"></div>')
		.attr('data-kind', kind)
		.css({
			padding: '6px 8px',
			'border-radius': '8px',
			'font-size': '13px',
			'line-height': '1.35',
			'white-space': 'pre-wrap',
			'overflow-wrap': 'anywhere',
			'align-self': kind === 'ask' ? 'flex-end' : 'flex-start',
			'max-width': '92%',
			background: kind === 'ask' ? '#2b4a6f' : (kind === 'error' ? '#4a2424' : '#222'),
			color: '#fff'
		})
		.text(text);
	row.appendTo(log);
	log.scrollTop(log.prop('scrollHeight'));
	return row;
}

function travelAiOpen(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st) { return; }
	// one layer at a time: opening this closes the other views
	if (typeof travelNear3dClose === 'function') { travelNear3dClose(w); }
	if (typeof travelGlobeClose === 'function') { travelGlobeClose(w); }
	if (typeof travelBasemapClose === 'function') { travelBasemapClose(w); }
	if (typeof travelWorldClose === 'function') { travelWorldClose(w); }
	travelPick(w, '#travel_ai').css('display', 'flex');
	travelAiNote('', w);
	if (!travelPick(w, '#travel_ai_log').children().length) {
		travelAiRow('answer', jawnosT('Ask about the ground on screen: the roads, the water, your usual paths, or whether you have been here once.'), w);
	}
	setTimeout(function() { travelPick(w, '#travel_ai_ask').focus(); }, 50);
}

function travelAiClose(win) {
	var w = (win === undefined) ? travelResolveWindow() : travelWindowBind(win);
	var panel = travelPick(w, '#travel_ai');
	if (panel && panel.length) { panel.css('display', 'none'); }
}

// The view the panel asks about, as the route reads it: the bounds the
// engine hands viewBounds, the zoom and the provider. No bounds, no question.
function travelAiSend(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !w.length) { return; }
	var input = travelPick(w, '#travel_ai_ask');
	var q = String(input.val() || '').replace(/^\s+|\s+$/g, '');
	if (!q) { input.focus(); return; }
	var b = (st.map && st.map.viewBounds) ? st.map.viewBounds() : null;
	if (!b || !b.nw || !b.se) {
		travelAiNote(jawnosT('Move the map first: the question is about the ground on screen.'), w);
		return;
	}
	var v = st.map.view();
	input.val('');
	travelAiRow('ask', q, w);
	var thinking = travelAiRow('answer', jawnosT('Thinking…'), w);
	travelAiNote('', w);
	var send = travelPick(w, '#travel_ai_send');
	send.prop('disabled', true);
	$.ajax({
		url: '/manager/travel/ask',
		type: 'POST',
		dataType: 'json',
		data: {
			question: q,
			nw_lat: b.nw.lat, nw_lon: b.nw.lon,
			se_lat: b.se.lat, se_lon: b.se.lon,
			z: v.z,
			provider: travelPick(w, '.travel_provider').val() || '',
			timestamp: Date.now()
		},
		success: function(r) {
			r = r || {};
			if (r.error && !r.answer) {
				thinking.attr('data-kind', 'error').css('background', '#4a2424').text(String(r.error));
			}
			else if (r.answer) {
				thinking.text(String(r.answer));
				if (r.error) { travelAiNote(String(r.error), w); }
			}
			else {
				thinking.attr('data-kind', 'error').css('background', '#4a2424')
					.text(jawnosT('The Travel assistant returned no answer.'));
			}
			travelPick(w, '#travel_ai_log').scrollTop(travelPick(w, '#travel_ai_log').prop('scrollHeight'));
		},
		error: function(xhr) {
			var msg = jawnosT('The Travel assistant could not be reached.');
			try {
				var r = JSON.parse(xhr && xhr.responseText || '{}');
				if (r && r.error) { msg = String(r.error); }
			} catch (e) {}
			thinking.attr('data-kind', 'error').css('background', '#4a2424').text(msg);
		},
		complete: function() { send.prop('disabled', false); }
	});
}

$(document).on('click', '#travel_ai_toggle', function(e) {
	e.preventDefault();
	travelAiOpen(this);
});
$(document).on('click', '#travel_ai_close', function() { travelAiClose(this); });
$(document).on('click', '#travel_ai_send', function() { travelAiSend(this); });
$(document).on('keydown', '#travel_ai_ask', function(e) {
	if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); travelAiSend(this); }
	else if (e.key === 'Escape') { travelAiClose(this); }
});


// One window per copy. A Measures desk may hold several Measures windows; each
// keeps its own scroll place, keyed by the `.wind` id, and its selection and
// editor state live on its own DOM. Shared truth stays shared: the measures are
// the server's records, and an edit or a delete writes them for every window.
var measuresWindows = {};
var measuresWindowCurrent = '';

// ---- resolving the `.wind` -------------------------------------------------
function measuresWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' && el) {
		var by_id = document.getElementById(el) || document.getElementById('window_' + el);
		if (by_id) { node = by_id; }
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	return $();
}

function measuresFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="measures"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="measures"]').last();
}

function measuresResolveWindow(el) {
	var w = measuresWind(el);
	if (w.length) { return w; }
	if (el === undefined && measuresWindowCurrent) {
		var current = document.getElementById(measuresWindowCurrent);
		if (current) { return $(current); }
	}
	return measuresFrontWindow();
}

function measuresWindowId(el) {
	var w = measuresResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}

function measuresWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(measuresWindows, id)) {
		measuresWindows[id] = { id: id, scroll: 0 };
	}
	return measuresWindows[id];
}

// A scoped lookup for one window. An id is rewritten to an attribute selector
// so a second window carrying the same inner id is not confused with the first.
function measuresPick(win, selector) {
	var w = (win && win.jquery) ? win : measuresWind(win);
	if (!w.length && typeof win === 'string' && win) { w = $('#' + win); }
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

$(document).on('click', '.measures_toggle', function() {
	measuresOpener(undefined, this);
});

function measuresOpener(timestamp, el, new_window) {
	if (!timestamp) { timestamp = Date.now(); }
	// The window the person was reading: its scroll place carries into the
	// window this request draws (an edit or assign refresh, or a reopen).
	var from = measuresWind(el);
	var refresh_win = (from.length && !new_window) ? from : null;
	if (!from.length && !new_window) { from = measuresFrontWindow(); }
	var scroll = from.length ? measuresPick(from, '#measures').scrollTop() : 0;
	$.ajax({
		url: '/manager/measures',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			var id = (typeof windowMaker === 'function') ? windowMaker(response.window, null, refresh_win) : '';
			var w = id ? $('#' + id) : measuresResolveWindow();
			if (!w.length) { w = measuresResolveWindow(); }
			var st = measuresWindowSlot(measuresWindowId(w));
			st.scroll = scroll || st.scroll || 0;
			measuresPick(w, '#measures').scrollTop(st.scroll);
		}
	});
}

$(document).on('click', '.measures_pv', function() {
	var mpv = $(this);
	var w = measuresWind(mpv);
	var m = mpv.closest('.measure');
	var measure = m.attr('measure');
	var name = m.attr('name');
	var uuid = m.attr('uuid');
	measuresPick(w, '.measures_pv').removeClass('active_background');
	measuresPick(w, '.app_measure').removeClass('active_background').removeClass('measurement_candidate');
	if (mpv.attr('measurement_searching') == 'on') {
		mpv.attr('measurement_searching', 'off');
		mpv.removeClass('active_background');
	}
	else {
		mpv.attr('measurement_searching', 'on');
		mpv.addClass('active_background');
		measuresPick(w, '.app_measure').each(function(i,v) {
			$(v).addClass('active_background');
			$(v).addClass('measurement_candidate');
		});
	}
});

$(document).on('click', '.measurement_candidate', function() {
	var mc = $(this);
	var w = measuresWind(mc);
	var mc_measure = mc.attr('measure');
	var mc_app = mc.closest('.appointment').attr('app');

	var ms = measuresPick(w, '.measures_pv[measurement_searching="on"]');
	var m = ms.closest('.measure');
	var ms_measure = m.attr('measure');
	var ms_name = m.attr('name');
	var ms_uuid = m.attr('uuid');
	var data = {
		mc_measure: mc_measure,
		mc_app: mc_app,
		ms_measure: ms_measure,
		ms_name: ms_name,
		ms_uuid: ms_uuid
	};
	measuresPick(w, '.measures_pv[measurement_searching="on"]').attr('measurement_searching', 'off');
	measuresPick(w, '.measures_pv').removeClass('active_background');
	measuresPick(w, '.app_measure').removeClass('active_background').removeClass('measurement_candidate');
	console.log(data);

	$.ajax({
		url: '/manager/measures/assign',
		type: 'POST',
		data: data,
		success: function(response) {
			console.log(response);
			measuresOpener(undefined, w)
		}
	});
});

$(document).on('click', '.measure_edit_toggle', function() {
	var a = $(this);
	var w = measuresWind(a);
	var uuid = a.attr('uuid');
	var mec = measuresPick(w, '.measure_editor_container[uuid="' + uuid + '"]');
	if (mec.is(':visible')) {
		mec.hide();
	} else {
		mec.show();
	}
});

$(document).on('click', '.global_measures_save', function() {
	var a = $(this);
	var w = measuresWind(a);
	var uuid = a.attr('uuid');
	var data = { uuid: uuid };
	var container = measuresPick(w, '.measure_editor_container[uuid="' + uuid + '"]');
	console.log(container);
	container.find('.measures_input').each( function(i,v) {
		console.log('hello');
		var name = $(v).attr('name');
		var value = $(v).val();

		data[name] = value;
		console.log(name + ' ' + value);
	});
	var jmeasure = JSON.stringify(data);
	$.ajax({
		url: '/manager/measures/edit',
		type: 'POST',
		data: {
			measure: jmeasure,
			timestamp: timestamp
		},
		success: function(response) {
			measuresOpener(undefined, w);
		}
	});
});

$(document).on('click', '.global_measures_delete', function() {
	var a = $(this);
	var w = measuresWind(a);
	var uuid = a.attr('uuid');
	var armed = a.attr('armed');

	if (armed == 'yes') {
		$.ajax({
			url: '/manager/measures/delete',
			type: 'POST',
			data: { uuid: uuid },
			success:function(response) {
				measuresPick(w, '.measure[uuid="' + uuid + '"]').remove();
				measuresPick(w, '.measure_editor_container[uuid="' + uuid + '"]').remove();
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}

});

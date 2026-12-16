/* The scale legend in the map's bottom left corner.
   It answers the same question a paper map's bar does: how much ground is this
   much screen? The engine draws in Web Mercator at TILE pixels a tile, so at
   zoom z and latitude lat a pixel covers
     156543.03392 * cos(lat) / 2^z   metres.
   The bar takes the longest round number that fits in about 80 px (1, 2 or 5
   times a power of ten), so the reading changes with the zoom rather than
   staying at a fixed pixel length that would lie about the ground. */
function travelLegendMetresPerPixel(lat, z) {
	if (!isFinite(lat) || !isFinite(z)) { return null; }
	var mpp = 156543.03392 * Math.cos(lat * Math.PI / 180) / Math.pow(2, z);
	return (isFinite(mpp) && mpp > 0) ? mpp : null;
}

// A bar near 80 px long, never past 110, made of a number a person reads at a
// glance: 1, 2, 5, 10, 20, 50 metres, then the same in kilometres.
function travelLegendNice(mpp) {
	var target = 80 * mpp;
	var decade = Math.pow(10, Math.floor(Math.log(target) / Math.LN10));
	var steps = [1, 2, 5, 10];
	var best = null;
	for (var i = 0; i < steps.length; i++) {
		var metres = steps[i] * decade;
		var pixels = metres / mpp;
		if (pixels <= 110 && (!best || pixels > best.pixels)) {
			best = { metres: metres, pixels: pixels };
		}
	}
	if (!best) { best = { metres: decade, pixels: decade / mpp }; }
	return best;
}

function travelLegendText(metres) {
	if (metres >= 1000) {
		var km = metres / 1000;
		return ((km >= 10) ? Math.round(km) : Math.round(km * 10) / 10) + ' km';
	}
	return Math.round(metres) + ' m';
}

// Called from the map's own draw hook after every pan and zoom, so the bar is
// part of the frame rather than a timer guessing when the view moved. Only a
// changed width or word touches the DOM.
function travelLegendDraw(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	var legend = travelPick(w, '#travel_legend')[0] || null;
	if (!legend) { return; }
	var view = (st && st.map && typeof st.map.view === 'function') ? st.map.view() : null;
	var mpp = view ? travelLegendMetresPerPixel(view.lat, view.z) : null;
	if (!mpp) { legend.style.display = 'none'; return; }
	var best = travelLegendNice(mpp);
	var text = travelLegendText(best.metres);
	var width = Math.max(24, Math.round(best.pixels));
	var key = width + '|' + text;
	if (legend.getAttribute('data-scale') !== key) {
		legend.setAttribute('data-scale', key);
		var bar = legend.getElementsByClassName('travel_legend_bar')[0] || null;
		var label = legend.getElementsByClassName('travel_legend_text')[0] || null;
		if (bar) { bar.style.width = width + 'px'; }
		if (label) { label.textContent = text; }
	}
	legend.style.display = '';
}

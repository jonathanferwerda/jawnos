// ---- the globe: the same ground on the whole world ----
// CesiumJS is a few megabytes that most opens of Travel never need, so it is not
// vendored in git: scripts/fetch_cesium.sh installs it under public/js/cesium/
// (gitignored), and the globe loads it from there. There is deliberately no CDN
// fallback: a manager page runs with the house's own session, and allowing a
// third-party origin in script-src to draw a bonus globe is not a trade this
// house makes. Without the local build the layer says how to install it.
//
// The viewer asks for no Cesium ion asset. OpenStreetMap imagery and the default
// ellipsoid terrain keep it keyless, the same rule the 2D map's free providers
// follow, so no token is stored anywhere.

function travelGlobeOpen(lat, lon, win) {
	var w = travelWindowBind(win);
	var slot = travelState(w);
	if (!slot) { return; }
	// one layer at a time: opening this closes the 3D model if it is up
	if (typeof travelNear3dClose === 'function') { travelNear3dClose(w); }
	if (typeof travelWorldClose === 'function') { travelWorldClose(w); }
	if (slot.globe) { travelGlobeClose(w); }
	travelPick(w, '#travel_globe').css('display', 'flex');
	travelGlobeStatus('', undefined, w);
	var a = parseFloat(lat), b = parseFloat(lon);
	travelPick(w, '#travel_globe_title').text(jawnosT('Globe')
		+ ((isFinite(a) && isFinite(b)) ? ' · ' + a.toFixed(5) + ', ' + b.toFixed(5) : ''));
	if (window.Cesium) { travelGlobeStart(lat, lon, 'ready', w); return; }
	if (slot.globeLoading) { return; }
	slot.globeLoading = true;
	travelGlobeLoad(function(source) {
		slot.globeLoading = false;
		// the person may have closed the layer while Cesium was in flight
		if (!travelPick(w, '#travel_globe').is(':visible')) { return; }
		if (source == 'failed') {
			travelGlobeStatus(jawnosT('CesiumJS is not installed on this machine — run scripts/fetch_cesium.sh, then open the globe again.'), 'cesium', w);
			return;
		}
		travelGlobeStart(lat, lon, source, w);
	}, w);
}

function travelGlobeStatus(text, lib, win) {
	var w = travelWindowBind(win);
	var line = travelPick(w, '#travel_globe_status');
	if (text) {
		line.empty().css('display', 'block').append($('<span>').text(text));
		if (lib) { travelLibInstallButton(line, lib); }
	}
	else { line.empty().hide(); }
}

// The local build only. CESIUM_BASE_URL is what tells the build where its
// workers and imagery live; it has to be set before Cesium.js runs.
function travelGlobeLoad(done, win) {
	var w = travelWindowBind(win);
	var slot = travelState(w);
	window.CESIUM_BASE_URL = '/js/cesium/';
	var script = document.createElement('script');
	script.src = '/js/cesium/Cesium.js';
	script.onload = function() {
		// a 200 that is not Cesium (an HTML page, say) is still a miss
		if (!window.Cesium) { done('failed'); return; }
		if (slot && !slot.globeCss) {
			slot.globeCss = true;
			var link = document.createElement('link');
			link.rel = 'stylesheet';
			link.href = '/js/cesium/Widgets/widgets.css';
			document.head.appendChild(link);
		}
		done('local');
	};
	script.onerror = function() {
		if (script.parentNode) { script.parentNode.removeChild(script); }
		done('failed');
	};
	document.head.appendChild(script);
}

function travelGlobeStart(lat, lon, source, win) {
	var w = travelWindowBind(win);
	var slot = travelState(w);
	if (!slot) { return; }
	var stage = travelPick(w, '#travel_globe_stage')[0] || null;
	if (!stage) { return; }
	$(stage).empty();
	travelGlobeStatus('', undefined, w);
	if (!window.Cesium) { travelGlobeStatus(jawnosT('CesiumJS is not installed on this machine.'), undefined, w); return; }

	var centre = (typeof travelNear3dCentre === 'function')
		? travelNear3dCentre(lat, lon, w)
		: { lat: parseFloat(lat) || 0, lon: parseFloat(lon) || 0 };
	var viewer;
	try {
		viewer = new Cesium.Viewer(stage, {
			// OSM needs no key and no ion account; the default terrain is the
			// ellipsoid, so nothing else is fetched
			baseLayer: new Cesium.ImageryLayer(new Cesium.OpenStreetMapImageryProvider({ url: 'https://tile.openstreetmap.org/' })),
			baseLayerPicker: false,
			geocoder: false,
			homeButton: true,
			sceneModePicker: false,
			navigationHelpButton: false,
			animation: false,
			timeline: false,
			fullscreenButton: true,
			infoBox: false,
			selectionIndicator: false
		});
	} catch (e) {
		travelGlobeStatus(jawnosT('This browser cannot draw the globe here.'), undefined, w);
		return;
	}

	var maps = (slot.allMaps && slot.allMaps.length) ? slot.allMaps : ((slot.data && slot.data.all_maps) || []);
	$.each(maps, function(i, m) {
		if (!m || !m.file) { return; }
		if (!window.jawnosMap || typeof window.jawnosMap.mapBounds !== 'function') { return; }
		var b = window.jawnosMap.mapBounds(m);
		if (!b) { return; }
		// a Cesium rectangle is north-up; the 2D engine's tilt is not carried here
		// because a rectangle has no rotation. The picture still lands on the
		// right ground; only a screenshot taken askew sits a little off.
		viewer.entities.add({
			name: m.name || '',
			rectangle: {
				coordinates: Cesium.Rectangle.fromDegrees(b.nw.lon, b.se.lat, b.se.lon, b.nw.lat),
				height: 0,
				material: new Cesium.ImageMaterialProperty({
					image: m.file,
					transparent: true,
					color: m.guessed ? Cesium.Color.WHITE.withAlpha(0.45) : Cesium.Color.WHITE
				})
			}
		});
	});

	var near = (slot.data && slot.data.near) || [];
	$.each(near, function(i, p) {
		var plat = parseFloat(p && p.latitude), plon = parseFloat(p && p.longitude);
		if (!isFinite(plat) || !isFinite(plon)) { return; }
		var colour = (p.settings && p.settings.colour) || p.colour || '#2f6f9f';
		viewer.entities.add({
			position: Cesium.Cartesian3.fromDegrees(plon, plat, 0),
			point: {
				pixelSize: 8,
				color: Cesium.Color.fromCssColorString(colour),
				outlineColor: Cesium.Color.BLACK,
				outlineWidth: 1
			},
			label: {
				text: p.name || p.app || '',
				font: '12px sans-serif',
				fillColor: Cesium.Color.WHITE,
				outlineColor: Cesium.Color.BLACK,
				outlineWidth: 2,
				style: Cesium.LabelStyle.FILL_AND_OUTLINE,
				pixelOffset: new Cesium.Cartesian2(0, -16),
				// labels only where they can be read: a globe-wide view is a
				// world of dots, not a pile of names
				distanceDisplayCondition: new Cesium.DistanceDisplayCondition(0, 200000)
			}
		});
	});

	// the same red pin for the machine's own position
	var here = slot.data ? slot.data.position : null;
	if (here) {
		var hlat = parseFloat(here.latitude), hlon = parseFloat(here.longitude);
		if (isFinite(hlat) && isFinite(hlon)) {
			viewer.entities.add({
				position: Cesium.Cartesian3.fromDegrees(hlon, hlat, 0),
				point: { pixelSize: 12, color: Cesium.Color.RED, outlineColor: Cesium.Color.WHITE, outlineWidth: 2 },
				label: {
					text: here.label || jawnosT('You are here'),
					font: '13px sans-serif',
					fillColor: Cesium.Color.WHITE,
					outlineColor: Cesium.Color.BLACK,
					outlineWidth: 2,
					style: Cesium.LabelStyle.FILL_AND_OUTLINE,
					pixelOffset: new Cesium.Cartesian2(0, -20)
				}
			});
		}
	}

	// A neighbourhood is the useful first look, but a sphere seen from straight
	// above is a map. The house's globe is the ellipsoid (World Terrain needs a
	// Cesium ion token), so the ground itself is smooth; the tilt is what makes
	// the view read as a sphere - the horizon and the atmosphere come into it.
	viewer.camera.flyTo({
		destination: Cesium.Cartesian3.fromDegrees(centre.lon, centre.lat, 2500),
		orientation: { heading: 0, pitch: Cesium.Math.toRadians(-30), roll: 0 },
		duration: 1.5
	});

	slot.globe = { viewer: viewer, stage: stage };
}

function travelGlobeClose(win) {
	var w = travelWindowBind(win);
	var slot = travelState(w);
	var st = slot ? slot.globe : null;
	if (slot) { slot.globe = null; }
	if (st && st.viewer) {
		// destroy() removes the viewer's own canvas and widgets, and stops its
		// render loop; the stage belongs to the template, so it stays
		try { st.viewer.destroy(); } catch (e) {}
	}
	travelPick(w, '#travel_globe_stage').empty();
	travelPick(w, '#travel_globe').hide();
	travelGlobeStatus('', undefined, w);
}

$(document).on('click', '#travel_globe_close', function() { travelGlobeClose(this); });
$(document).on('keyup', function(e) {
	if (e.key != 'Escape') { return; }
	travelForEachWindow(function(w) {
		if (travelPick(w, '#travel_globe').is(':visible')) { travelGlobeClose(w); }
	});
});

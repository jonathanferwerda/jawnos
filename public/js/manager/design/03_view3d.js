// Design 3D viewport (slice 4): the 2.5D solids from the sketch features.
// three.js is loaded lazily by the shell (designView3dOpen) only when this
// view is first opened; this part renders the mesh the server builds
// (POST /manager/design/geometry) and never computes geometry itself.
// Orbit (left drag), pan (shift/right drag), zoom (wheel); section and
// dollhouse clipping; STL / OBJ / GLB export downloads.

var designV3 = {
	built: false,
	mesh: null,
	loops: [],
	renderer: null,
	scene: null,
	camera: null,
	solid: null,
	clipping: false,
	dollhouse: false,
	theta: 0.9,
	phi: 1.1,
	radius: 300,
	target: [0, 0, 0],
	dragging: false,
	mode: 'orbit',
	last: [0, 0],
	raf: 0,
	size: null,
	resizeObs: null,
	mouseBound: false,
	windowBound: false,
	observer: null
};

function designV3Panel() {
	return document.getElementById('design_view3d');
}

function designV3Status(text) {
	var el = document.getElementById('design_v3_status');
	if (el) { el.textContent = String(text || ''); }
}

function designV3Payload(extra) {
	var payload = { session: designState.session || '' };
	if (!payload.session) { payload.document = designDoc(); }
	if (extra) {
		Object.keys(extra).forEach(function (k) { payload[k] = extra[k]; });
	}
	return payload;
}

function designV3Post(extra, done) {
	$.ajax({
		url: '/manager/design/geometry',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(designV3Payload(extra)) },
		success: function (response) {
			if (!response || !response.ok) {
				designV3Status((response && (response.message || response.error)) || designT('The 3D view could not build the mesh.'));
				return;
			}
			if (typeof done === 'function') { done(response); }
		},
		error: function () {
			designV3Status(designT('The 3D view could not reach the geometry kernel.'));
		}
	});
}

function designV3BuildPanel() {
	var panel = designV3Panel();
	if (!panel || panel.getAttribute('data-v3-built')) { return; }
	panel.setAttribute('data-v3-built', '1');
	var html = ''
		+ '<div class="design_v3_bar">'
		+ '<label class="design_v3_label" for="design_v3_loop">' + designT('Loop') + '</label>'
		+ '<select id="design_v3_loop" class="design_v3_loop" aria-label="' + designEscape(designT('Loop')) + '" hint="' + designEscape(designT('The closed loop to extrude')) + '"></select>'
		+ '<label class="design_v3_label" for="design_v3_height">' + designT('Height') + ' (' + designEscape(designUnit()) + ')</label>'
		+ '<input id="design_v3_height" class="design_v3_height" type="number" step="1" value="20" hint="' + designEscape(designT('Extrude height')) + '">'
		+ '<select id="design_v3_op" class="design_v3_op" aria-label="' + designEscape(designT('Add or cut')) + '" hint="' + designEscape(designT('Add or cut the extruded solid')) + '"><option value="add">' + designT('Add') + '</option><option value="cut">' + designT('Cut') + '</option></select>'
		+ '<button class="button design_v3_add hover" hint="' + designEscape(designT('Extrude the chosen loop')) + '">' + designT('Extrude') + '</button>'
		+ '<button class="button design_v3_rebuild hover" hint="' + designEscape(designT('Rebuild the mesh from the design')) + '">' + designT('Rebuild') + '</button>'
		+ '<button class="button design_v3_section hover" hint="' + designEscape(designT('Toggle the section clipping plane')) + '">' + designT('Section') + '</button>'
		+ '<button class="button design_v3_dollhouse hover" hint="' + designEscape(designT('Toggle the dollhouse clipping plane')) + '">' + designT('Dollhouse') + '</button>'
		+ '<button class="button design_v3_export hover" data-format="stl" hint="' + designEscape(designT('Download the solid as STL')) + '">STL</button>'
		+ '<button class="button design_v3_export hover" data-format="obj" hint="' + designEscape(designT('Download the solid as OBJ')) + '">OBJ</button>'
		+ '<button class="button design_v3_export hover" data-format="glb" hint="' + designEscape(designT('Download the solid as GLB')) + '">GLB</button>'
		+ '</div>'
		+ '<div id="design_v3_canvas" class="design_v3_canvas"></div>'
		+ '<div class="design_hint_line" id="design_v3_status" hint="3D view status"></div>';
	panel.innerHTML = html;
}

function designV3Loops() {
	return (designDoc().features || []);
}

function designV3FillLoops(loops) {
	var sel = document.getElementById('design_v3_loop');
	if (!sel) { return; }
	sel.innerHTML = '';
	(loops || []).forEach(function (loop, i) {
		var opt = document.createElement('option');
		opt.value = loop.id || ('loop' + (i + 1));
		var area = loop.area_mm2 != null ? (' · ' + designV3Number(loop.area_mm2) + ' mm2') : '';
		opt.textContent = (loop.id || ('loop' + (i + 1))) + area;
		sel.appendChild(opt);
	});
	designV3.loops = loops || [];
}

function designV3Number(v) {
	if (v == null || isNaN(v)) { return '0'; }
	return String(Math.round(v * 1000) / 1000);
}

function designV3Refresh() {
	designV3BuildPanel();
	designV3Post({ op: 'view' }, function (response) {
		var mesh = response.mesh || { vertices: [], triangles: [], bounds: { min: [0, 0, 0], max: [0, 0, 0] } };
		designV3.mesh = mesh;
		designV3FillLoops(mesh.loops || []);
		designV3DrawMesh(mesh);
		designV3Status(designT('Triangles') + ': ' + (mesh.triangle_count || 0)
			+ ' · ' + designT('Volume') + ': ' + designV3Number(mesh.volume_mm3) + ' mm3');
	});
}

function designV3BoundsCenter(mesh) {
	var b = mesh.bounds || { min: [0, 0, 0], max: [0, 0, 0] };
	var min = b.min || [0, 0, 0];
	var max = b.max || [0, 0, 0];
	var centre = [ (min[0] + max[0]) / 2, (min[1] + max[1]) / 2, (min[2] + max[2]) / 2 ];
	var size = Math.max(max[0] - min[0], max[1] - min[1], max[2] - min[2], 1);
	return { centre: centre, size: size };
}

function designV3DisposeObject(object) {
	if (!object || typeof object.traverse !== 'function') { return; }
	object.traverse(function (node) {
		if (node.geometry && typeof node.geometry.dispose === 'function') { node.geometry.dispose(); }
		if (node.material) {
			var mats = Array.isArray(node.material) ? node.material : [ node.material ];
			mats.forEach(function (m) { if (m && typeof m.dispose === 'function') { m.dispose(); } });
		}
	});
}

// Coalesce orbit/pan/wheel input to one render per animation frame.
function designV3RequestRender() {
	if (designV3.raf) { return; }
	var raf = typeof window.requestAnimationFrame === 'function'
		? window.requestAnimationFrame.bind(window)
		: function (cb) { return setTimeout(cb, 16); };
	designV3.raf = raf(function () {
		designV3.raf = 0;
		designV3Render();
	}) || 1;
}

function designV3ResizeNow() {
	var host = document.getElementById('design_v3_canvas');
	if (!host || !designV3.renderer || !designV3.camera) { return; }
	var width = host.clientWidth || 640;
	var height = host.clientHeight || 420;
	if (designV3.size && designV3.size[0] === width && designV3.size[1] === height) { return; }
	designV3.size = [ width, height ];
	designV3.renderer.setSize(width, height);
	designV3.camera.aspect = width / height;
	designV3.camera.updateProjectionMatrix();
	designV3RequestRender();
}

function designV3BindResize(host) {
	if (typeof ResizeObserver === 'function' && !designV3.resizeObs) {
		designV3.resizeObs = new ResizeObserver(function () { designV3ResizeNow(); });
		designV3.resizeObs.observe(host);
	}
	if (!designV3.windowBound) {
		designV3.windowBound = true;
		window.addEventListener('resize', function () { designV3ResizeNow(); });
	}
	if (typeof MutationObserver === 'function' && !designV3.observer) {
		var panel = designV3Panel() || host;
		designV3.observer = new MutationObserver(function () {
			if (panel.style.display === 'none') { designView3dDispose(); }
		});
		designV3.observer.observe(panel, { attributes: true, attributeFilter: [ 'style', 'class' ] });
	}
}

// Release the GPU buffers and renderer when the 3D view is hidden/closed.
function designView3dDispose() {
	if (designV3.solid) {
		if (designV3.scene) { designV3.scene.remove(designV3.solid); }
		designV3DisposeObject(designV3.solid);
		designV3.solid = null;
	}
	if (designV3.raf && typeof window.cancelAnimationFrame === 'function') {
		window.cancelAnimationFrame(designV3.raf);
		designV3.raf = 0;
	}
	if (designV3.renderer) {
		if (typeof designV3.renderer.dispose === 'function') { designV3.renderer.dispose(); }
		var canvas = designV3.renderer.domElement;
		if (canvas && canvas.parentNode) { canvas.parentNode.removeChild(canvas); }
		designV3.renderer = null;
	}
	if (designV3.resizeObs) { designV3.resizeObs.disconnect(); designV3.resizeObs = null; }
	if (designV3.observer) { designV3.observer.disconnect(); designV3.observer = null; }
	designV3.scene = null;
	designV3.camera = null;
	designV3.size = null;
	designV3.built = false;
}

// Section/dollhouse toggles only update the material clipping planes instead
// of rebuilding the whole mesh.
function designV3ApplyClipping() {
	if (!designV3.solid) { return; }
	var plane = designV3.clipping ? [ designV3ClipPlane() ] : [];
	designV3.solid.traverse(function (node) {
		if (!node.material) { return; }
		var mats = Array.isArray(node.material) ? node.material : [ node.material ];
		mats.forEach(function (m) {
			if (!m || !m.isMeshStandardMaterial) { return; }
			m.clippingPlanes = plane;
			m.transparent = !!designV3.clipping;
			m.opacity = designV3.clipping ? 0.86 : 1;
			m.needsUpdate = true;
		});
	});
	designV3RequestRender();
}

function designV3DrawMesh(mesh) {
	var host = document.getElementById('design_v3_canvas');
	if (!host) { return; }
	if (typeof window.THREE === 'undefined') {
		host.innerHTML = '<div class="design_hint_line">' + designT('The 3D viewport needs three.js.') + '</div>';
		return;
	}
	var THREE = window.THREE;
	var box = designV3BoundsCenter(mesh);
	if (!designV3.renderer) {
		var initWidth = host.clientWidth || 640;
		var initHeight = host.clientHeight || 420;
		designV3.renderer = new THREE.WebGLRenderer({ antialias: true, alpha: true });
		// Material clippingPlanes (section/dollhouse) only take effect when
		// local clipping is enabled on the renderer.
		designV3.renderer.localClippingEnabled = true;
		if (typeof designV3.renderer.setPixelRatio === 'function' && window.devicePixelRatio) {
			designV3.renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
		}
		designV3.renderer.setSize(initWidth, initHeight);
		designV3.size = [ initWidth, initHeight ];
		host.innerHTML = '';
		host.appendChild(designV3.renderer.domElement);
		designV3.scene = new THREE.Scene();
		designV3.camera = new THREE.PerspectiveCamera(45, initWidth / initHeight, 0.1, 100000);
		var light = new THREE.DirectionalLight(0xffffff, 0.9);
		light.position.set(1, 1.4, 1);
		designV3.scene.add(light);
		designV3.scene.add(new THREE.AmbientLight(0xffffff, 0.55));
		designV3BindMouse(host);
		designV3BindResize(host);
	}
	if (designV3.solid) {
		designV3.scene.remove(designV3.solid);
		designV3DisposeObject(designV3.solid);
		designV3.solid = null;
	}
	var group = new THREE.Group();
	if ((mesh.vertices || []).length && (mesh.triangles || []).length) {
		var scale = 1;
		var verts = new Float32Array(mesh.vertices.length * 3);
		for (var i = 0; i < mesh.vertices.length; i++) {
			var v = mesh.vertices[i];
			verts[i * 3] = (v[0] - box.centre[0]) * scale;
			verts[i * 3 + 1] = (v[1] - box.centre[1]) * scale;
			verts[i * 3 + 2] = (v[2] - box.centre[2]) * scale;
		}
		var indices = [];
		for (var t = 0; t < mesh.triangles.length; t++) {
			indices.push(mesh.triangles[t][0], mesh.triangles[t][1], mesh.triangles[t][2]);
		}
		var geo = new THREE.BufferGeometry();
		geo.setAttribute('position', new THREE.BufferAttribute(verts, 3));
		geo.setIndex(indices);
		geo.computeVertexNormals();
		var mat = new THREE.MeshStandardMaterial({
			color: 0x9bb7d4,
			roughness: 0.55,
			metalness: 0.05,
			side: THREE.DoubleSide,
			transparent: designV3.clipping,
			opacity: designV3.clipping ? 0.86 : 1,
			clippingPlanes: designV3.clipping ? [ designV3ClipPlane() ] : []
		});
		var solid = new THREE.Mesh(geo, mat);
		group.add(solid);
		var edges = new THREE.LineSegments(new THREE.EdgesGeometry(geo, 25), new THREE.LineBasicMaterial({ color: 0x33445c }));
		group.add(edges);
	}
	designV3.solid = group;
	designV3.scene.add(group);
	designV3.target = [0, 0, 0];
	designV3.radius = box.size * 1.6;
	designV3.render();
}

function designV3ClipPlane() {
	var THREE = window.THREE;
	var point = new THREE.Vector3(0, 0, designV3.dollhouse ? designV3.radius * 0.15 : 0);
	return new THREE.Plane(new THREE.Vector3(0, 0, -1), designV3.dollhouse ? 0 : 0.001);
}

function designV3Render() {
	if (!designV3.renderer || !designV3.scene || !designV3.camera) { return; }
	var c = Math.cos(designV3.theta), s = Math.sin(designV3.theta);
	var cp = Math.cos(designV3.phi), sp = Math.sin(designV3.phi);
	designV3.camera.position.set(
		designV3.target[0] + designV3.radius * cp * s,
		designV3.target[1] + designV3.radius * sp,
		designV3.target[2] + designV3.radius * cp * c
	);
	designV3.camera.lookAt(designV3.target[0], designV3.target[1], designV3.target[2]);
	designV3.renderer.render(designV3.scene, designV3.camera);
}

function designV3BindMouse(host) {
	var canvas = designV3.renderer.domElement;
	canvas.addEventListener('contextmenu', function (e) { e.preventDefault(); });
	canvas.addEventListener('mousedown', function (e) {
		designV3.dragging = true;
		designV3.mode = (e.button === 2 || e.shiftKey) ? 'pan' : 'orbit';
		designV3.last = [ e.clientX, e.clientY ];
	});
	if (!designV3.mouseBound) {
		designV3.mouseBound = true;
		window.addEventListener('mouseup', function () { designV3.dragging = false; });
		window.addEventListener('mousemove', function (e) {
			if (!designV3.dragging) { return; }
			var dx = e.clientX - designV3.last[0];
			var dy = e.clientY - designV3.last[1];
			designV3.last = [ e.clientX, e.clientY ];
			if (designV3.mode === 'orbit') {
				designV3.theta -= dx * 0.008;
				designV3.phi = Math.max(-1.45, Math.min(1.45, designV3.phi + dy * 0.008));
			}
			else {
				designV3.target[0] -= dx * designV3.radius * 0.0015;
				designV3.target[1] += dy * designV3.radius * 0.0015;
			}
			designV3RequestRender();
		});
	}
	canvas.addEventListener('wheel', function (e) {
		e.preventDefault();
		designV3.radius = Math.max(2, designV3.radius * (e.deltaY > 0 ? 1.1 : 0.9));
		designV3RequestRender();
	});
}

function designV3AddFeature() {
	var loopSel = document.getElementById('design_v3_loop');
	var heightEl = document.getElementById('design_v3_height');
	var opEl = document.getElementById('design_v3_op');
	if (!loopSel || !heightEl) { return; }
	var loop = loopSel.value;
	var height = parseFloat(heightEl.value);
	if (!(height > 0)) { designV3Status(designT('Enter a height in millimetres.')); return; }
	var doc = designDoc();
	doc.features = doc.features || [];
	var id = 'f' + (doc.features.length + 1);
	doc.features.push({ id: id, kind: 'extrude', loop: loop, height: height, op: opEl ? opEl.value : 'add' });
	if (typeof designSave === 'function') { designSave(); }
	designV3Refresh();
}

function designV3Export(format) {
	designV3Post({ op: 'export', format: format }, function (response) {
		if (!response.data) { designV3Status(designT('No export data came back.')); return; }
		var bin = atob(response.data);
		var bytes = new Uint8Array(bin.length);
		for (var i = 0; i < bin.length; i++) { bytes[i] = bin.charCodeAt(i); }
		var blob = new Blob([ bytes ], { type: format === 'stl' ? 'model/stl' : format === 'obj' ? 'text/plain' : 'model/gltf-binary' });
		var url = URL.createObjectURL(blob);
		var a = document.createElement('a');
		a.href = url;
		a.download = response.filename || ('design.' + format);
		document.body.appendChild(a);
		a.click();
		a.remove();
		setTimeout(function () { URL.revokeObjectURL(url); }, 4000);
		designV3Status(designT('Exported') + ' ' + (response.filename || ('design.' + format)) + ' · ' + designV3Number(response.triangle_count) + ' ' + designT('triangles'));
	});
}

// The shell (00_shell.js designView3dRender) calls this when three.js is ready.
function designView3dShow() {
	var panel = designV3Panel();
	if (!panel) { return; }
	designV3BuildPanel();
	designV3Refresh();
}

$(document).on('click', '.design_v3_rebuild', function () { designV3Refresh(); });
$(document).on('click', '.design_v3_add', function () { designV3AddFeature(); });
$(document).on('click', '.design_v3_export', function () { designV3Export($(this).attr('data-format') || 'stl'); });
$(document).on('click', '.design_v3_section', function () {
	designV3.clipping = !designV3.clipping;
	$(this).toggleClass('selected', designV3.clipping);
	designV3ApplyClipping();
});
$(document).on('click', '.design_v3_dollhouse', function () {
	designV3.dollhouse = !designV3.dollhouse;
	designV3.clipping = designV3.dollhouse || designV3.clipping;
	$(this).toggleClass('selected', designV3.dollhouse);
	designV3ApplyClipping();
});

// The Graph view (slice 12): the kernel's entity graph drawn as nodes and
// edges with a deterministic layered layout and manual drag; the selected
// node shows its entity detail (the document the design view shares); the
// diagram exports as SVG and PDF through POST /manager/design/graph. The
// layout maths mirrors subs::design_graph_layout (lib/JawnOS/Domain/Design/Graph.pm)
// so the canvas and the exported diagram agree.
var designGraphState = {
	selected: null,
	drag: null,
	nodes: [],
	edges: [],
	bounds: null,
	nodeWidth: 120,
	nodeHeight: 40,
	pad: 24,
	dx: 170,
	dy: 96
};

function designGraphT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designGraphEscape(value) {
	if (typeof designEscape === 'function') { return designEscape(value); }
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designGraphStatus(message) {
	if (typeof designStatus === 'function') { designStatus(message); }
}

function designGraphPost(req, done) {
	var payload = $.extend({ op: req.op || 'data', document: (typeof designDoc === 'function') ? designDoc() : { entities: [] } }, req);
	$.ajax({
		url: '/manager/design/graph',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designGraphStatus(designGraphT('The graph did not answer.'));
			if (typeof done === 'function') { done({ ok: false }); }
		}
	});
}

// The graph built from the document's entities: every non-connector entity is
// a node, and a connector entity (link, seam) becomes one node-to-node edge
// beside every entity relation. Mirrors subs::design_graph_data.
function designGraphData(doc) {
	var entities = (doc && $.isArray(doc.entities)) ? doc.entities : [];
	var connector = { link: 1, seam: 1 };
	var nodes = [];
	var edges = [];
	var byId = {};
	var have = {};
	var seen = {};
	$.each(entities, function (i, e) {
		if (!e || !e.id || connector[e.type]) { return; }
		byId[e.id] = e;
		var p = (e.props && typeof e.props === 'object') ? e.props : {};
		var label = p.name || p.label || e.id;
		var detail = '';
		if (e.type === 'device') {
			detail = $.grep([ p.kind, p.vendor ], function (v) { return v; }).join(' ');
		}
		else if (e.type === 'vlan') { detail = 'vlan ' + (p.vlan_id != null ? p.vlan_id : ''); }
		else if (e.type === 'subnet') { detail = p.cidr || ''; }
		else if (e.type === 'address') { detail = p.ip || ''; }
		nodes.push({
			id: e.id,
			kind: e.type || 'node',
			label: String(label),
			detail: String(detail),
			x: (typeof p.x === 'number') ? p.x : null,
			y: (typeof p.y === 'number') ? p.y : null
		});
		have[e.id] = 1;
	});
	var addEdge = function (from, to, type, id) {
		from = from == null ? '' : String(from);
		to = to == null ? '' : String(to);
		if (!from || !to) { return; }
		var key = from + '\u0000' + to + '\u0000' + (type || 'edge');
		if (seen[key]) { return; }
		seen[key] = 1;
		edges.push({
			id: (id && String(id)) ? String(id) : (from + '-' + to),
			from: from,
			to: to,
			type: type || 'edge',
			label: '',
			missing: (!have[from] || !have[to])
		});
	};
	$.each(entities, function (i, e) {
		if (!e) { return; }
		var p = (e.props && typeof e.props === 'object') ? e.props : {};
		if (connector[e.type]) {
			if (e.type === 'link') { addEdge(p.from, p.to, 'link', e.id); }
			if (e.type === 'seam') { addEdge(p.piece_a, p.piece_b, 'seam', e.id); }
			return;
		}
		$.each($.isArray(e.relations) ? e.relations : [], function (j, rel) {
			if (!rel || !rel.to) { return; }
			if (byId[rel.to] && connector[byId[rel.to].type]) { return; }
			addEdge(e.id, rel.to, rel.type || 'rel', '');
		});
	});
	return { nodes: nodes, edges: edges };
}

// Deterministic breadth-first layering: the root of each component is its
// highest-degree node (ties by id), levels become columns, and a node that
// carries a saved x/y keeps it. Mirrors subs::design_graph_layout.
function designGraphLayout(data) {
	var nodes = (data && data.nodes) ? data.nodes : [];
	var edges = (data && data.edges) ? data.edges : [];
	var adj = {};
	var degree = {};
	var i;
	for (i = 0; i < nodes.length; i++) { adj[nodes[i].id] = []; }
	for (i = 0; i < edges.length; i++) {
		var e = edges[i];
		if (adj[e.from] && adj[e.to]) { adj[e.from].push(e.to); adj[e.to].push(e.from); }
	}
	for (i = 0; i < nodes.length; i++) {
		adj[nodes[i].id].sort();
		degree[nodes[i].id] = adj[nodes[i].id].length;
	}
	var placed = {};
	var ids = $.map(nodes, function (n) { return n.id; }).sort();
	var components = [];
	for (i = 0; i < ids.length; i++) {
		var id = ids[i];
		if (placed[id]) { continue; }
		placed[id] = 1;
		var comp = [ id ];
		var q = [ id ];
		while (q.length) {
			var cur = q.shift();
			$.each(adj[cur] || [], function (j, nb) {
				if (placed[nb]) { return; }
				placed[nb] = 1;
				comp.push(nb);
				q.push(nb);
			});
		}
		components.push(comp);
	}
	var pos = {};
	var col = 0;
	$.each(components, function (ci, comp) {
		var sorted = comp.slice().sort(function (a, b) {
			if (degree[b] !== degree[a]) { return degree[b] - degree[a]; }
			return a < b ? -1 : (a > b ? 1 : 0);
		});
		var root = sorted[0];
		var level = {};
		level[root] = 0;
		var queue = [ root ];
		while (queue.length) {
			var at = queue.shift();
			$.each(adj[at] || [], function (j, nb) {
				if (level[nb] === undefined) { level[nb] = level[at] + 1; queue.push(nb); }
			});
		}
		var buckets = {};
		var maxLevel = 0;
		$.each(comp.slice().sort(), function (j, nid) {
			var l = level[nid] === undefined ? 0 : level[nid];
			if (l > maxLevel) { maxLevel = l; }
			if (!buckets[l]) { buckets[l] = []; }
			buckets[l].push(nid);
		});
		for (var lv = 0; lv <= maxLevel; lv++) {
			var inLevel = buckets[lv] || [];
			for (var k = 0; k < inLevel.length; k++) {
				pos[inLevel[k]] = { x: 40 + (col + lv) * designGraphState.dx, y: 40 + k * designGraphState.dy };
			}
		}
		col += maxLevel + 1;
	});
	$.each(nodes, function (j, n) {
		var p = pos[n.id] || { x: 40, y: 40 };
		if (typeof n.x !== 'number' || isNaN(n.x)) { n.x = p.x; }
		if (typeof n.y !== 'number' || isNaN(n.y)) { n.y = p.y; }
	});
	return { nodes: nodes, edges: edges };
}

function designGraphBounds(nodes) {
	var minx = null, miny = null, maxx = null, maxy = null;
	$.each(nodes || [], function (i, n) {
		if (minx === null || n.x < minx) { minx = n.x; }
		if (miny === null || n.y < miny) { miny = n.y; }
		if (maxx === null || n.x > maxx) { maxx = n.x; }
		if (maxy === null || n.y > maxy) { maxy = n.y; }
	});
	return {
		minx: (minx === null ? 0 : minx), miny: (miny === null ? 0 : miny),
		maxx: (maxx === null ? 0 : maxx), maxy: (maxy === null ? 0 : maxy)
	};
}

function designGraphNodeAt(nodes, px, py) {
	for (var i = nodes.length - 1; i >= 0; i--) {
		var n = nodes[i];
		var x = n.x - designGraphState.bounds.minx + designGraphState.pad;
		var y = n.y - designGraphState.bounds.miny + designGraphState.pad;
		if (px >= x && px <= x + designGraphState.nodeWidth && py >= y && py <= y + designGraphState.nodeHeight) { return n; }
	}
	return null;
}

function designGraphDraw() {
	var canvas = document.getElementById('design_graph_canvas');
	if (!canvas) { return; }
	var nodes = designGraphState.nodes || [];
	var edges = designGraphState.edges || [];
	var st = designGraphState;
	var w = st.nodeWidth;
	var h = st.nodeHeight;
	var pad = st.pad;
	var b = st.bounds || { minx: 0, miny: 0, maxx: 0, maxy: 0 };
	var width = Math.max(320, Math.round(b.maxx - b.minx + w + pad * 2));
	var height = Math.max(200, Math.round(b.maxy - b.miny + h + pad * 2));
	canvas.width = width;
	canvas.height = height;
	var ctx = canvas.getContext('2d');
	ctx.clearRect(0, 0, width, height);
	var at = {};
	$.each(nodes, function (i, n) {
		at[n.id] = { cx: n.x - b.minx + pad + w / 2, cy: n.y - b.miny + pad + h / 2 };
	});
	ctx.strokeStyle = 'rgba(90, 90, 90, 0.75)';
	ctx.lineWidth = 1.5;
	$.each(edges, function (i, e) {
		var a = at[e.from] || { cx: pad, cy: pad };
		var c = at[e.to] || { cx: w + pad, cy: height - pad };
		ctx.beginPath();
		ctx.moveTo(a.cx, a.cy);
		ctx.lineTo(c.cx, c.cy);
		ctx.stroke();
	});
	$.each(nodes, function (i, n) {
		var x = n.x - b.minx + pad;
		var y = n.y - b.miny + pad;
		ctx.fillStyle = (n.id === st.selected) ? '#dbe7ff' : '#f3f5fb';
		ctx.strokeStyle = (n.id === st.selected) ? '#1b4f9c' : '#6b7a99';
		ctx.lineWidth = (n.id === st.selected) ? 2.5 : 1;
		ctx.beginPath();
		ctx.rect(x, y, w, h);
		ctx.fill();
		ctx.stroke();
		ctx.fillStyle = '#10243f';
		ctx.font = 'bold 12px sans-serif';
		ctx.textAlign = 'center';
		ctx.fillText(String(n.label || n.id), x + w / 2, y + h / 2 - 2);
		ctx.font = '10px sans-serif';
		ctx.fillStyle = '#44506a';
		ctx.fillText(String(n.detail || n.kind || ''), x + w / 2, y + h / 2 + 13);
	});
	designGraphDetail();
}

function designGraphEntity(id) {
	var doc = (typeof designDoc === 'function') ? designDoc() : null;
	var found = null;
	$.each((doc && $.isArray(doc.entities)) ? doc.entities : [], function (i, e) {
		if (e && e.id === id) { found = e; return false; }
	});
	return found;
}

function designGraphDetail() {
	var host = document.getElementById('design_graph_detail');
	if (!host) { return; }
	var id = designGraphState.selected;
	if (!id) {
		host.innerHTML = '<div class="design_hint_line">' + designGraphEscape(designGraphT('Select a node to see its detail.')) + '</div>';
		return;
	}
	var entity = designGraphEntity(id);
	if (!entity) {
		host.innerHTML = '<div class="design_hint_line">' + designGraphEscape(designGraphT('Node')) + ': ' + designGraphEscape(id) + '</div>';
		return;
	}
	var esc = designGraphEscape;
	var html = '<div class="design_graph_detail_head">' + esc(designGraphT('Node')) + ': ' + esc(id) + '</div>';
	html += '<div class="design_graph_detail_row">' + esc(designGraphT('Type')) + ': ' + esc(entity.type || '') + '</div>';
	var props = (entity.props && typeof entity.props === 'object') ? entity.props : {};
	$.each(Object.keys(props).sort(), function (i, k) {
		var v = props[k];
		if (v && typeof v === 'object') { v = JSON.stringify(v); }
		html += '<div class="design_graph_detail_row">' + esc(k) + ': ' + esc(v) + '</div>';
	});
	var rels = $.grep((designGraphState.edges || []), function (e) { return e.from === id || e.to === id; });
	if (rels.length) {
		html += '<div class="design_graph_detail_head">' + esc(designGraphT('Edges')) + ': ' + rels.length + '</div>';
		$.each(rels, function (i, e) {
			html += '<div class="design_graph_detail_row">' + esc(e.type) + ': ' + esc(e.from) + ' — ' + esc(e.to) + '</div>';
		});
	}
	host.innerHTML = html;
}

function designGraphShow() {
	var panel = document.getElementById('design_graph');
	if (!panel) { return; }
	if (!panel.getAttribute('data-ready')) {
		panel.setAttribute('data-ready', '1');
		panel.innerHTML = '<div class="design_graph_bar">'
			+ '<span class="design_graph_title">' + designGraphEscape(designGraphT('Graph')) + '</span>'
			+ '<button class="button hover design_graph_layout" hint="' + designGraphEscape(designGraphT('Arrange the nodes automatically')) + '">' + designGraphEscape(designGraphT('Auto layout')) + '</button>'
			+ '<button class="button hover design_graph_export_svg" hint="' + designGraphEscape(designGraphT('Download the graph as SVG')) + '">' + designGraphEscape(designGraphT('Export SVG')) + '</button>'
			+ '<button class="button hover design_graph_export_pdf" hint="' + designGraphEscape(designGraphT('Download the graph as PDF')) + '">' + designGraphEscape(designGraphT('Export PDF')) + '</button>'
			+ '</div>'
			+ '<div class="design_graph_body">'
			+ '<canvas id="design_graph_canvas" class="design_graph_canvas" width="900" height="600"></canvas>'
			+ '<div id="design_graph_detail" class="design_graph_detail"></div>'
			+ '</div>';
	}
	designGraphRefresh();
}

function designGraphRefresh(keepPositions) {
	var doc = (typeof designDoc === 'function') ? designDoc() : { entities: [] };
	var data = designGraphData(doc);
	if (!keepPositions) {
		$.each(data.nodes, function (i, n) { n.x = null; n.y = null; });
	}
	var laid = designGraphLayout(data);
	designGraphState.nodes = laid.nodes;
	designGraphState.edges = laid.edges;
	designGraphState.bounds = designGraphBounds(laid.nodes);
	designGraphDraw();
}

function designGraphMove(id, x, y) {
	designGraphPost({ op: 'move', id: id, x: x, y: y }, function (res) {
		if (res && res.ok) {
			if ($.isArray(res.entities) && typeof designDoc === 'function') { designDoc().entities = res.entities; }
			if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		}
	});
}

function designGraphExport(kind) {
	if (kind === 'svg') {
		designGraphPost({ op: 'svg' }, function (res) {
			if (!res || !res.ok || !res.svg) { designGraphStatus(designGraphT('The graph export was refused.')); return; }
			var blob = new Blob([ res.svg ], { type: 'image/svg+xml' });
			var url = URL.createObjectURL(blob);
			var a = document.createElement('a');
			a.href = url;
			a.download = res.filename || 'graph.svg';
			document.body.appendChild(a);
			a.click();
			a.remove();
			designGraphStatus(designGraphT('Exported') + ' ' + (res.filename || 'graph.svg'));
		});
		return;
	}
	designGraphPost({ op: 'pdf' }, function (res) {
		if (!res || !res.ok || !res.data) { designGraphStatus(designGraphT('The graph export was refused.')); return; }
		var bin = atob(res.data);
		var bytes = new Uint8Array(bin.length);
		for (var i = 0; i < bin.length; i++) { bytes[i] = bin.charCodeAt(i); }
		var blob = new Blob([ bytes ], { type: 'application/pdf' });
		var url = URL.createObjectURL(blob);
		var a = document.createElement('a');
		a.href = url;
		a.download = res.filename || 'graph.pdf';
		document.body.appendChild(a);
		a.click();
		a.remove();
		designGraphStatus(designGraphT('Exported') + ' ' + (res.filename || 'graph.pdf'));
	});
}

function designGraphCanvasPoint(ev) {
	var canvas = document.getElementById('design_graph_canvas');
	if (!canvas) { return { x: 0, y: 0 }; }
	var rect = canvas.getBoundingClientRect();
	return {
		x: (ev.clientX - rect.left) * (canvas.width / Math.max(1, rect.width)),
		y: (ev.clientY - rect.top) * (canvas.height / Math.max(1, rect.height))
	};
}

$(document).on('click', '.design_graph_layout', function () {
	designGraphState.selected = null;
	designGraphRefresh(false);
	designGraphStatus(designGraphT('Graph laid out.'));
});
$(document).on('click', '.design_graph_export_svg', function () { designGraphExport('svg'); });
$(document).on('click', '.design_graph_export_pdf', function () { designGraphExport('pdf'); });
$(document).on('mousedown', '#design_graph_canvas', function (ev) {
	var pt = designGraphCanvasPoint(ev);
	var node = designGraphNodeAt(designGraphState.nodes, pt.x, pt.y);
	if (!node) {
		designGraphState.selected = null;
		designGraphDraw();
		return;
	}
	designGraphState.selected = node.id;
	designGraphState.drag = { id: node.id, startX: pt.x, startY: pt.y, nodeX: node.x, nodeY: node.y, moved: false };
	designGraphDraw();
	ev.preventDefault();
});
$(document).on('mousemove', function (ev) {
	var drag = designGraphState.drag;
	if (!drag) { return; }
	var pt = designGraphCanvasPoint(ev);
	var dx = pt.x - drag.startX;
	var dy = pt.y - drag.startY;
	if (!drag.moved && Math.abs(dx) + Math.abs(dy) < 3) { return; }
	drag.moved = true;
	var node = null;
	$.each(designGraphState.nodes, function (i, n) { if (n.id === drag.id) { node = n; } });
	if (!node) { return; }
	node.x = drag.nodeX + dx;
	node.y = drag.nodeY + dy;
	designGraphState.bounds = designGraphBounds(designGraphState.nodes);
	designGraphDraw();
});
$(document).on('mouseup', function () {
	var drag = designGraphState.drag;
	if (!drag) { return; }
	designGraphState.drag = null;
	if (!drag.moved) { return; }
	var node = null;
	$.each(designGraphState.nodes, function (i, n) { if (n.id === drag.id) { node = n; } });
	if (!node) { return; }
	designGraphMove(node.id, node.x, node.y);
});

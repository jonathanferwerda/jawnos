/* The wardrobe for Self. Each article is one real garment (a named sweater, a
   pair of jeans) with a kind the outline can draw, and the server keeps its wear
   count and first/last days. This file reads the JSON the page ships, lists the
   articles, and posts one change at a time. The server answers with the whole
   wardrobe, so nothing here has to guess what a wear did to the numbers. */

// Called by healthBind before the first draw. The page holds the wardrobe as
// JSON in its own script tag, separate from the panel's id.
function healthWardrobeInit() {
	var root = $('#health');
	if (!root.length) { return; }
	healthWardrobe = healthWardrobeJson();
	if (!healthWardrobe || typeof healthWardrobe !== 'object' || $.isArray(healthWardrobe)) {
		healthWardrobe = { articles: [], worn: [] };
	}
	if (!$.isArray(healthWardrobe.articles)) { healthWardrobe.articles = []; }
	if (!$.isArray(healthWardrobe.worn)) { healthWardrobe.worn = []; }
	healthClothing = healthWardrobeWornKinds();
	healthWardrobeRender();
}

function healthWardrobeShow() {
	healthWardrobeRender();
}

function healthWardrobeUnwear(id) {
	if (!id) { return; }
	healthWardrobePost({ op: 'unwear', id: id });
}

// The unique kinds the body draws. Two active articles of one kind still draw
// one garment, so the figure never stacks a second outline.
function healthWardrobeWornKinds() {
	var out = [];
	var seen = {};
	var arts = (healthWardrobe && healthWardrobe.articles) || [];
	for (var i = 0; i < arts.length; i++) {
		var a = arts[i] || {};
		if (!a.active || !a.kind || seen[a.kind]) { continue; }
		seen[a.kind] = 1;
		out.push(a.kind);
	}
	return out;
}

function healthWardrobeJson() {
	var el = $('#health script#health_wardrobe_json');
	if (!el.length) { el = $('#health_wardrobe_json').filter('script'); }
	if (!el.length) { return null; }
	var raw = el.text();
	if (!raw) { return null; }
	try { return JSON.parse(raw); } catch (e) { return null; }
}

function healthWardrobeKindLabel(kind) {
	if (typeof healthWearLabel === 'function') { return healthWearLabel(kind); }
	var labels = (typeof healthWearLabels === 'object' && healthWearLabels) ? healthWearLabels : {};
	return healthT(labels[kind] || kind || '');
}

function healthWardrobeDate(ms) {
	var n = parseInt(ms, 10);
	if (!isFinite(n) || n <= 0) { return ''; }
	try { return new Date(n).toLocaleDateString(); } catch (e) { return ''; }
}

function healthWardrobeRender() {
	var list = $('#health_wardrobe_list');
	if (!list.length) { return; }
	list.empty();
	var arts = (healthWardrobe && healthWardrobe.articles) || [];
	if (!arts.length) {
		list.append($('<div class="health_note"></div>').text(healthT(
			'No garments yet. Add one above.')));
		return;
	}
	for (var i = 0; i < arts.length; i++) {
		var a = arts[i] || {};
		var row = $('<div class="health_wardrobe_row"></div>');
		var line = $('<div class="health_wardrobe_line"></div>');
		line.append($('<span class="health_label"></span>').text(a.name || a.kind || ''));
		line.append($('<span class="health_zone_tag"></span>').text(healthWardrobeKindLabel(a.kind)));
		if (a.active) {
			line.append($('<span class="health_zone_tag"></span>').text(healthT('Wearing')));
		}
		var actions = $('<span class="health_wardrobe_actions"></span>');
		actions.append($('<button type="button" class="health_action"></button>')
			.attr(a.active ? 'data-wardrobe-unwear' : 'data-wardrobe-wear', a.id)
			.text(healthT(a.active ? 'Take off' : 'Wear')));
		actions.append($('<button type="button" class="health_action"></button>')
			.attr('data-wardrobe-remove', a.id).text(healthT('Remove')));
		line.append(actions);
		row.append(line);
		row.append($('<div class="health_wardrobe_stats"></div>').text(healthWardrobeStats(a)));
		list.append(row);
	}
}

function healthWardrobeStats(a) {
	var wears = parseInt(a.wears, 10) || 0;
	var parts = [ healthT('Worn') + ' ' + wears + ' ' + healthT('times') ];
	var first = healthWardrobeDate(a.first);
	if (first) { parts.push(healthT('First') + ' ' + first); }
	var last = healthWardrobeDate(a.last);
	if (last) { parts.push(healthT('Last') + ' ' + last); }
	var cost = parseFloat(a.cost);
	if (isFinite(cost) && cost > 0 && wears > 0) {
		parts.push(healthT('Cost per wear') + ' ' + (cost / wears).toFixed(2));
	}
	return parts.join(' \u00b7 ');
}

function healthWardrobePost(data, done) {
	var payload = $.extend({
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, data);
	$.post('/manager/wellness/wardrobe', payload, function(r) {
		if (!r || !r.ok) { return; }
		healthWardrobe = r.wardrobe || { articles: [], worn: [] };
		if (!$.isArray(healthWardrobe.articles)) { healthWardrobe.articles = []; }
		if (!$.isArray(healthWardrobe.worn)) { healthWardrobe.worn = []; }
		healthClothing = healthWardrobeWornKinds();
		healthWardrobeRender();
		if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
		if (typeof healthRenderNow === 'function') { healthRenderNow(); }
		if (typeof done === 'function') { done(r); }
	}, 'json');
}

// Buttons are delegated from the document, so a re-render never leaves a stale
// handler on a row the last response replaced.
$(document).on('click', '#health_wardrobe_list [data-wardrobe-wear]', function() {
	var id = $(this).attr('data-wardrobe-wear') || '';
	if (id) { healthWardrobePost({ op: 'wear', id: id }); }
});

$(document).on('click', '#health_wardrobe_list [data-wardrobe-unwear]', function() {
	var id = $(this).attr('data-wardrobe-unwear') || '';
	if (id) { healthWardrobePost({ op: 'unwear', id: id }); }
});

$(document).on('click', '#health_wardrobe_list [data-wardrobe-remove]', function() {
	var id = $(this).attr('data-wardrobe-remove') || '';
	if (!id) { return; }
	if (typeof jawnosConfirm === 'function') {
		jawnosConfirm(healthT('Remove this garment?'), function() {
			healthWardrobePost({ op: 'remove', id: id });
		});
		return;
	}
	healthWardrobePost({ op: 'remove', id: id });
});

$(document).on('click', '#health_wardrobe_add', function() {
	var name = $.trim($('#health_wardrobe_name').val() || '');
	if (!name) { $('#health_wardrobe_name').focus(); return; }
	healthWardrobePost({
		op: 'add',
		name: name,
		kind: $('#health_wardrobe_kind').val() || 'shirt',
		acquired: $('#health_wardrobe_acquired').val() || '',
		cost: $('#health_wardrobe_cost').val() || ''
	}, function() {
		$('#health_wardrobe_name').val('');
		$('#health_wardrobe_cost').val('');
	});
});

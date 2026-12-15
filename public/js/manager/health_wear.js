/* The garment catalogue for Self. The wardrobe keeps articles (a named sweater,
   a pair of jeans); the body draws one garment per kind, so these ids are the
   drawing vocabulary. healthWardrobe.js owns the list and the wear counts; this
   file also keeps the first slice's plain clothing chips working if a saved page
   still carries them. */

var healthWearIds = [
	'hat', 'glasses', 'scarf', 'shirt', 'sweater', 'jacket', 'gloves',
	'underwear', 'bra', 'trousers', 'jeans', 'shorts', 'socks', 'boots', 'shoes'
];
var healthWearLabels = {
	hat: 'Hat', glasses: 'Glasses', scarf: 'Scarf', shirt: 'Shirt',
	sweater: 'Sweater', jacket: 'Jacket', gloves: 'Gloves',
	underwear: 'Underwear', bra: 'Bra', trousers: 'Trousers', jeans: 'Jeans',
	shorts: 'Shorts', socks: 'Socks', boots: 'Boots', shoes: 'Shoes'
};

function healthWearLabel(kind) {
	return healthT(healthWearLabels[kind] || kind || '');
}

// Called by healthBind before the first draw. A wardrobe page has no legacy chip
// box; the wardrobe module then owns healthClothing, so this only reads the old
// list and paints the old chips when they are present.
function healthWearInit() {
	var root = $('#health');
	if (!root.length) { return; }
	healthClothing = [];
	var el = $('#health_clothing');
	var raw = el.length ? el.text() : '[]';
	if (raw) {
		try { healthClothing = JSON.parse(raw) || []; } catch (e) { healthClothing = []; }
	}
	if (!$.isArray(healthClothing)) { healthClothing = []; }
	var box = $('#health_clothing_chips');
	if (!box.length) { return; }
	if (!box.data('wear_built')) {
		var html = '';
		for (var i = 0; i < healthWearIds.length; i++) {
			var id = healthWearIds[i];
			html += '<button type="button" class="health_chip" data-wear="' + id + '">'
				+ healthWearLabel(id) + '</button>';
		}
		box.html(html).data('wear_built', 1);
	}
	healthWearPaint();
}

function healthWearPaint() {
	$('#health [data-wear]').removeClass('health_chip_on');
	for (var i = 0; i < healthClothing.length; i++) {
		$('#health [data-wear="' + healthClothing[i] + '"]').addClass('health_chip_on');
	}
}

function healthPostClothing() {
	$.post('/manager/wellness/appearance', {
		kind: 'clothing',
		clothing: JSON.stringify(healthClothing),
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function(r) {
		if (r && r.ok && $.isArray(r.clothing)) {
			healthClothing = r.clothing;
			healthWearPaint();
			if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
		}
	}, 'json');
}

$(document).on('click', '#health [data-wear]', function() {
	var id = $(this).attr('data-wear');
	if (!id) { return; }
	var at = $.inArray(id, healthClothing);
	if (at >= 0) { healthClothing.splice(at, 1); }
	else { healthClothing.push(id); }
	healthWearPaint();
	if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
	healthPostClothing();
});

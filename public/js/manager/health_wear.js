/* The clothing layer for Health. The outline can wear a hat, a shirt, a jacket,
   trousers and shoes; the list is saved in settings under the health app and is
   drawn on the body in every pill. The chips live in the Designate panel, which
   is where the body is edited. */

var healthWearIds = [ 'hat', 'shirt', 'jacket', 'trousers', 'shoes' ];
var healthWearLabels = {
	hat: 'Hat', shirt: 'Shirt', jacket: 'Jacket', trousers: 'Trousers', shoes: 'Shoes'
};

// Called by healthBind before the first draw. It loads the saved list and builds
// the chips; it does not draw, so the one draw that follows paints the body once.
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
				+ healthT(healthWearLabels[id]) + '</button>';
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

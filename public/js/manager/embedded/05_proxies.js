// --- proxies ----------------------------------------------------------------
// A proxy is a control layout bound to a place. The list is read from the
// server; the ground is drawn with the same home-plate editor Configure uses,
// so a proxy area and a home plate are the same plate JSON.
var embeddedProxyCurrent = '';

function embeddedProxyCtx() {
	var edt = ((jQuery('#embedded_device_picker').val() || '') + '').trim() || localStorage.getItem('embedded_device_type') || 'watch';
	var chip_id = (typeof embeddedChipId === 'function') ? embeddedChipId() : (localStorage.getItem('embedded_chip_id') || '');
	return { edt: edt, chip_id: chip_id };
}

function embeddedProxyScope() {
	var n = parseInt($('#embedded_proxy_scope').val(), 10);
	return (isFinite(n) && n > 0) ? n : 200;
}

function embeddedProxyNote(text, bad) {
	var $n = $('#embedded_proxy_note');
	$n.text(text || '');
	$n.css('color', bad ? 'var(--bad, #b3261e)' : '');
}

function embeddedProxyMeters(km) {
	if (km === null || typeof km === 'undefined') { return ''; }
	if (km < 1) { return Math.round(km * 1000) + ' m'; }
	return (Math.round(km * 10) / 10) + ' km';
}

function embeddedProxyCard(proxy) {
	var $card = $('<div class="embedded_settings_card"></div>').attr('data-uuid', proxy.uuid || '');
	var $head = $('<div class="embedded_proxy_head"></div>').appendTo($card);
	$('<b></b>').text(proxy.name || 'Proxy').appendTo($head);
	if (proxy.fallback) {
		$('<span class="embedded_proxy_badge"></span>').text(jawnosT('Elsewhere')).appendTo($head);
	}
	else if (proxy.inside) {
		$('<span class="embedded_proxy_badge is-inside"></span>').text(jawnosT('Inside')).appendTo($head);
	}
	else if (proxy.distance_km !== null && typeof proxy.distance_km !== 'undefined') {
		$('<span class="embedded_proxy_badge"></span>').text(embeddedProxyMeters(proxy.distance_km)).appendTo($head);
	}
	$('<span class="embedded_proxy_badge"></span>').text((proxy.slot_count || 0) + ' ' + jawnosT('buttons')).appendTo($head);
	if (proxy.area_count) {
		$('<span class="embedded_proxy_badge"></span>').text(proxy.area_count + ' ' + (proxy.area_count == 1 ? jawnosT('area') : jawnosT('areas'))).appendTo($head);
	}
	var $actions = $('<div class="embedded_proxy_actions"></div>').appendTo($card);
	$('<button type="button" class="embedded_proxy_load"></button>').text(jawnosT('Load')).appendTo($actions);
	$('<button type="button" class="embedded_proxy_here"></button>').text(jawnosT('Here')).appendTo($actions);
	$('<button type="button" class="embedded_proxy_update"></button>').text(jawnosT('Update controls')).appendTo($actions);
	$('<button type="button" class="embedded_proxy_edit"></button>').text(jawnosT('Edit on map')).appendTo($actions);
	$('<button type="button" class="embedded_proxy_delete"></button>').text(jawnosT('Delete')).appendTo($actions);
	if (proxy.uuid && proxy.uuid === embeddedProxyCurrent) {
		$card.css('box-shadow', 'inset 0 0 0 2px var(--accent, #3b7ddd)');
	}
	return $card;
}

function embeddedProxyRender(r) {
	r = r || {};
	embeddedProxyCurrent = r.current || '';
	$('#embedded_proxy_follow').prop('checked', r.follow === 'on');
	var here = r.here;
	if (here && here.latitude && here.source === 'home') {
		$('#embedded_proxy_here').text(jawnosT('No current fix; using the house plate as the anchor.'));
	}
	else if (here && here.latitude) {
		$('#embedded_proxy_here').text(jawnosT('You are here:') + ' ' + here.latitude + ', ' + here.longitude + (here.label ? ' (' + here.label + ')' : ''));
	}
	else {
		$('#embedded_proxy_here').text(jawnosT('No current place yet; Save current controls here will use the house plate.'));
	}
	var $list = $('#embedded_proxy_list').empty();
	var addGroup = function(title, rows) {
		if (!rows || !rows.length) { return; }
		var $g = $('<div class="embedded_proxy_group"></div>').appendTo($list);
		$('<h4></h4>').text(title).appendTo($g);
		$.each(rows, function(i, proxy) { embeddedProxyCard(proxy).appendTo($g); });
	};
	addGroup('Near here', r.near);
	addGroup('Other places', r.far);
	if (r.fallback) {
		var $g = $('<div class="embedded_proxy_group"></div>').appendTo($list);
		$('<h4></h4>').text(jawnosT('Elsewhere')).appendTo($g);
		embeddedProxyCard(r.fallback).appendTo($g);
	}
	if (!r.count) {
		$('<div class="embedded_note"></div>').text(jawnosT('No proxies yet. Set the controls the way you want them here, then press Save current controls here.')).appendTo($list);
	}
}

function embeddedProxyRefresh() {
	var ctx = embeddedProxyCtx();
	if (!ctx.chip_id) { $('#embedded_proxy_list').empty(); return; }
	$.ajax({
		url: '/manager/embedded/proxies',
		type: 'GET',
		cache: false,
		dataType: 'json',
		data: { edt: ctx.edt, chip_id: ctx.chip_id, scope: embeddedProxyScope() },
		success: function(r) { embeddedProxyRender(r); },
		error: function() { embeddedProxyNote('Could not read the proxy list.', true); }
	});
}

function embeddedProxySave(fallback, uuid) {
	var ctx = embeddedProxyCtx();
	if (!ctx.chip_id) { return; }
	$.ajax({
		url: '/manager/embedded/proxy/save',
		type: 'POST',
		dataType: 'json',
		data: {
			edt: ctx.edt, chip_id: ctx.chip_id,
			name: $('#embedded_proxy_name').val() || '',
			scope: embeddedProxyScope(),
			fallback: fallback ? 1 : 0,
			uuid: uuid || '',
			timestamp: Date.now()
		},
		success: function(r) {
			if (!r || r.error) { embeddedProxyNote((r && r.error) || 'The proxy was not saved.', true); return; }
			embeddedProxyNote(jawnosT('Saved') + ' ' + (r.proxy && r.proxy.name ? r.proxy.name : jawnosT('the proxy')) + '.');
			embeddedProxyRefresh();
		},
		error: function() { embeddedProxyNote('The proxy was not saved.', true); }
	});
}

function embeddedProxyLoad(uuid) {
	var ctx = embeddedProxyCtx();
	$.ajax({
		url: '/manager/embedded/proxy/load',
		type: 'POST',
		dataType: 'json',
		data: { edt: ctx.edt, chip_id: ctx.chip_id, uuid: uuid, timestamp: Date.now() },
		success: function(r) {
			if (!r || r.error) { embeddedProxyNote((r && r.error) || jawnosT('Could not load that proxy.'), true); return; }
			embeddedProxyNote(jawnosT('Loaded') + ' ' + (r.name || jawnosT('the proxy')) + '.');
			if (typeof embeddedDevicesOpener === 'function') {
				embeddedDevicesOpener(function() { embeddedProxyRefresh(); });
			}
			else {
				embeddedProxyRefresh();
			}
		},
		error: function() { embeddedProxyNote(jawnosT('Could not load that proxy.'), true); }
	});
}

function embeddedProxyMoveHere(uuid) {
	var ctx = embeddedProxyCtx();
	$.ajax({
		url: '/manager/embedded/proxy/here',
		type: 'POST',
		dataType: 'json',
		data: { edt: ctx.edt, chip_id: ctx.chip_id, uuid: uuid, timestamp: Date.now() },
		success: function(r) {
			if (!r || r.error) { embeddedProxyNote((r && r.error) || jawnosT('Could not move that proxy here.'), true); return; }
			embeddedProxyNote(jawnosT('Moved') + ' ' + (r.proxy && r.proxy.name ? r.proxy.name : jawnosT('the proxy')) + ' here.');
			embeddedProxyRefresh();
			if ($('#embedded_proxy_editor').data('uuid') === uuid) { embeddedProxyEdit(uuid); }
		},
		error: function() { embeddedProxyNote(jawnosT('Could not move that proxy here.'), true); }
	});
}

function embeddedProxyDelete(uuid, name) {
	jawnosConfirm(jawnosT('Delete') + ' ' + (name || jawnosT('this proxy')) + '?', function() {
		var ctx = embeddedProxyCtx();
		$.ajax({
			url: '/manager/embedded/proxy/delete',
			type: 'POST',
			dataType: 'json',
			data: { edt: ctx.edt, chip_id: ctx.chip_id, uuid: uuid, timestamp: Date.now() },
			success: function(r) {
				if (!r || r.error) { embeddedProxyNote((r && r.error) || jawnosT('Could not delete that proxy.'), true); return; }
				embeddedProxyNote(jawnosT('Deleted the proxy.'));
				if ($('#embedded_proxy_editor').data('uuid') === uuid) { $('#embedded_proxy_editor').empty().removeData('uuid'); }
				embeddedProxyRefresh();
			},
			error: function() { embeddedProxyNote(jawnosT('Could not delete that proxy.'), true); }
		});
	});
}

function embeddedProxyEdit(uuid) {
	var ctx = embeddedProxyCtx();
	$.ajax({
		url: '/manager/embedded/proxy/editor',
		type: 'GET',
		cache: false,
		dataType: 'json',
		data: { chip_id: ctx.chip_id, uuid: uuid },
		success: function(r) {
			if (!r || r.error) { embeddedProxyNote((r && r.error) || jawnosT('Could not open that proxy.'), true); return; }
			var $box = $('#embedded_proxy_editor');
			$box.empty().html(r.html || '').data('uuid', uuid);
			var $editor = $box.find('.home_plate_editor').first();
			if ($editor.length) {
				if (typeof homePlateReload === 'function') { homePlateReload($editor); }
				else { setTimeout(function() { if (typeof homePlateInitAll === 'function') { homePlateInitAll($box[0]); } }, 0); }
			}
			embeddedProxyNote('Editing the place on the map. Press Save plate when the area is right.');
			if ($box.offset()) { $('html, body').animate({ scrollTop: Math.max(0, $box.offset().top - 20) }, 150); }
		},
		error: function() { embeddedProxyNote(jawnosT('Could not open that proxy.'), true); }
	});
}

$(document).on('change', '#embedded_proxy_follow', function() {
	var on = $(this).is(':checked');
	var ctx = embeddedProxyCtx();
	$.ajax({
		url: '/manager/embedded/proxy/follow',
		type: 'POST',
		dataType: 'json',
		data: { edt: ctx.edt, chip_id: ctx.chip_id, value: on ? 'on' : 'off', timestamp: Date.now() },
		success: function() { embeddedProxyNote(on ? jawnosT('Following places.') : jawnosT('No longer following places.')); },
		error: function() { embeddedProxyNote(jawnosT('Could not save that choice.'), true); }
	});
});

$(document).on('click', '#embedded_proxy_save_here', function() { embeddedProxySave(0); });
$(document).on('click', '#embedded_proxy_save_fallback', function() { embeddedProxySave(1); });
$(document).on('click', '#embedded_proxy_refresh', function() { embeddedProxyRefresh(); });

$(document).on('click', '.embedded_proxy_load', function() {
	var $card = $(this).closest('.embedded_settings_card');
	embeddedProxyLoad($card.attr('data-uuid'));
});
$(document).on('click', '.embedded_proxy_here', function() {
	var $card = $(this).closest('.embedded_settings_card');
	embeddedProxyMoveHere($card.attr('data-uuid'));
});
$(document).on('click', '.embedded_proxy_update', function() {
	var $card = $(this).closest('.embedded_settings_card');
	var $head = $card.find('.embedded_proxy_head');
	$('#embedded_proxy_name').val($head.find('b').first().text());
	var fallback = $head.find('.embedded_proxy_badge').first().text() === jawnosT('Elsewhere') ? 1 : 0;
	embeddedProxySave(fallback, $card.attr('data-uuid'));
});
$(document).on('click', '.embedded_proxy_edit', function() {
	var $card = $(this).closest('.embedded_settings_card');
	embeddedProxyEdit($card.attr('data-uuid'));
});
$(document).on('click', '.embedded_proxy_delete', function() {
	var $card = $(this).closest('.embedded_settings_card');
	embeddedProxyDelete($card.attr('data-uuid'), $card.find('.embedded_proxy_head b').first().text());
});

$(document).on('click', '#embedded .embedded_pill[data-pill="proxies"]', function() { embeddedProxyRefresh(); });

$(document).ready(function() {
	if (typeof embeddedPillActive === 'function' && embeddedPillActive() === 'proxies') { embeddedProxyRefresh(); }
});

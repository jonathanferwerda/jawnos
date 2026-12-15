/* The body profile editor. The form is drawn by the server with the saved body;
   Save body writes it through the appearance route. The measurement fields are
   free text, so the server parses them into cm/kg and answers canonical numbers
   plus the display strings the inputs should show. The note says which fields
   came from a measurement, and the outline is redrawn from the saved body. */

function healthProfileT(text) {
	return (typeof healthT === 'function') ? healthT(text) : text;
}

function healthProfileNote(profile) {
	var sources = profile.sources || {};
	var fields = [
		['age', 'Age'], ['height_cm', 'Height'], ['weight_kg', 'Weight'],
		['sex', 'Sex'], ['shoulders_cm', 'Shoulders'], ['hips_cm', 'Hips'],
		['pant_length_cm', 'Pant length']
	];
	var from = [];
	for (var i = 0; i < fields.length; i++) {
		if ((sources[fields[i][0]] || '') === 'measurement') {
			from.push(healthProfileT(fields[i][1]));
		}
	}
	if (!from.length) {
		return healthProfileT('Set these by hand, or record them in your own measurements.');
	}
	return healthProfileT('From') + ' ' + (profile.measurement_name || healthProfileT('Me'))
		+ ': ' + from.join(', ');
}

$(document).on('click', '#health_profile_save', function() {
	var win = healthWindowFor(this);
	var root = healthSelect(win, '#health');
	var current = {};
	try { current = JSON.parse(root.attr('data-profile') || '{}') || {}; } catch (e) { current = {}; }
	var units = current.units || {};
	var profile = {
		kind: 'profile',
		person: healthSelect(win, '#health_subject').val() || current.person || current.subject || '',
		sex: healthSelect(win, '#health_profile_sex').val() || 'neutral',
		age: healthSelect(win, '#health_profile_age').val() || '',
		height: healthSelect(win, '#health_profile_height').val() || '',
		weight: healthSelect(win, '#health_profile_weight').val() || '',
		shoulders: healthSelect(win, '#health_profile_shoulders').val() || '',
		hips: healthSelect(win, '#health_profile_hips').val() || '',
		pant_length: healthSelect(win, '#health_profile_pant_length').val() || '',
		height_unit: units.height || '',
		weight_unit: units.weight || '',
		length_unit: units.length || '',
		unlock: root.attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	};
	$.post('/manager/wellness/appearance', profile, function(r) {
		if (!r || !r.ok || !r.profile) { return; }
		var p = r.profile;
		var d = p.display || {};
		root.attr('data-profile', JSON.stringify(p));
		healthSelect(win, '#health_profile_sex').val(p.sex);
		healthSelect(win, '#health_profile_age').val(p.age);
		healthSelect(win, '#health_profile_height').val(d.height || '');
		healthSelect(win, '#health_profile_weight').val(d.weight || '');
		healthSelect(win, '#health_profile_shoulders').val(d.shoulders || '');
		healthSelect(win, '#health_profile_hips').val(d.hips || '');
		healthSelect(win, '#health_profile_pant_length').val(d.pant_length || '');
		healthSelect(win, '#health_profile_source').text(healthProfileNote(p));
		if (typeof healthDrawFigure === 'function') { healthDrawFigure(win); }
	}, 'json');
});

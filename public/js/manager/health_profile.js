/* The body profile editor. The form is drawn by the server with the saved body;
   Save body writes it through the appearance route and redraws the parametric
   outline from the numbers the server kept, so a clamped value is what the
   figure and the form both show. */

$(document).on('click', '#health_profile_save', function() {
	var profile = {
		kind: 'profile',
		sex: $('#health_profile_sex').val() || 'neutral',
		age: $('#health_profile_age').val() || '',
		height_cm: $('#health_profile_height').val() || '',
		weight_kg: $('#health_profile_weight').val() || '',
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	};
	$.post('/manager/wellness/appearance', profile, function(r) {
		if (!r || !r.ok || !r.profile) { return; }
		$('#health').attr('data-profile', JSON.stringify(r.profile));
		$('#health_profile_sex').val(r.profile.sex);
		$('#health_profile_age').val(r.profile.age);
		$('#health_profile_height').val(r.profile.height_cm);
		$('#health_profile_weight').val(r.profile.weight_kg);
		if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
	}, 'json');
});

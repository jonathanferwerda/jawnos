// Configure -> Misc -> Privacy filter. The whole house setting is JSON, and the
// card keeps the stored object in data-config so saving edits the controls shown
// here without dropping category, provider, media or vault options that have no
// field of their own.
$(document).on('click', '#privacy_filter_save', function() {
	var button = $(this);
	var card = button.closest('.privacy_filter_card');
	var status = card.find('#privacy_filter_status');
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var cfg = {};
	try { cfg = JSON.parse(card.attr('data-config') || '{}') || {}; } catch (e) { cfg = {}; }
	var lines = function(id) {
		var out = [];
		String(card.find(id).val() || '').split(/\r?\n/).forEach(function(line) {
			line = line.replace(/^\s+|\s+$/g, '').replace(/\s+/g, ' ');
			if (line && out.indexOf(line) < 0) { out.push(line.slice(0, 120)); }
		});
		return out;
	};
	cfg.enabled = card.find('#privacy_filter_enabled').prop('checked') ? 1 : 0;
	var mode = card.find('#privacy_filter_mode').val();
	cfg.mode = (mode === 'all' || mode === 'off') ? mode : 'remote';
	cfg.known_names = card.find('#privacy_filter_known_names').prop('checked') ? 1 : 0;
	if (!cfg.media || typeof cfg.media !== 'object') { cfg.media = {}; }
	cfg.media.audio = card.find('#privacy_filter_media_audio').prop('checked') ? 1 : 0;
	cfg.extra_terms = lines('#privacy_filter_extra_terms');
	cfg.known_places = lines('#privacy_filter_known_places');
	cfg.sensitive_terms = lines('#privacy_filter_sensitive_terms');
	var encoded = JSON.stringify(cfg);
	button.prop('disabled', true);
	status.text(t('Saving...')).css('color', '');
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		dataType: 'json',
		data: {
			app: '__president',
			setting: 'privacy_filter',
			device: 'all',
			value: encoded,
			timestamp: Date.now()
		},
		success: function(response) {
			button.prop('disabled', false);
			if (response && response.error) {
				status.text(response.error).css('color', '#e5484d');
				return;
			}
			card.attr('data-config', encoded);
			status.text(t('Saved.')).css('color', '');
		},
		error: function() {
			button.prop('disabled', false);
			status.text(t('Could not save.')).css('color', '#e5484d');
		}
	});
});

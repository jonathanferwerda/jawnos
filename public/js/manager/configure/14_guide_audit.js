// The Guide audit: run it now, and persist the cadence like any other house
// setting. A run reloads the Sys panel, so the report on screen is the server's
// own render of the synced report rather than a second copy built here.
$(document).on('click', '.guide_audit_run', function() {
	var b = $(this);
	var text = b.text();
	b.prop('disabled', true).text('... ' + text);
	$.post('/manager/configure/guide_audit/run', function() {
		b.prop('disabled', false).text(text);
		// the Sys tab's own handler reloads the panel when the tab is already open
		$('#system_setting_lister').trigger('click');
	}).fail(function() {
		b.prop('disabled', false).text(text);
	});
});

$(document).on('change', '.guide_audit_cadence', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'guide_audit_cadence', value: pick.val() });
});

// The butler's master switch. Off pauses the scheduled audit without losing
// the cadence; the Run-now button and the turn ledger are untouched.
$(document).on('change', '.guide_audit_enabled', function() {
	var box = $(this);
	settingSetter({ app: '__president', setting: 'guide_audit_enabled', value: box.is(':checked') ? 'on' : 'off' });
	$('#system_setting_lister').trigger('click');
});

// The persona audit: the same run-now and cadence pattern as the Guide audit.
$(document).on('click', '.persona_audit_run', function() {
	var b = $(this);
	var text = b.text();
	b.prop('disabled', true).text('... ' + text);
	$.post('/manager/configure/persona_audit/run', function() {
		b.prop('disabled', false).text(text);
		$('#system_setting_lister').trigger('click');
	}).fail(function() {
		b.prop('disabled', false).text(text);
	});
});

$(document).on('change', '.persona_audit_cadence', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'persona_audit_cadence', value: pick.val() });
});

$(document).on('change', '.persona_audit_enabled', function() {
	var box = $(this);
	settingSetter({ app: '__president', setting: 'persona_audit_enabled', value: box.is(':checked') ? 'on' : 'off' });
	$('#system_setting_lister').trigger('click');
});

// The refresh-rate report: the same run-now and cadence pattern as the audits.
$(document).on('click', '.refresh_rate_run', function() {
	var b = $(this);
	var text = b.text();
	b.prop('disabled', true).text('... ' + text);
	$.post('/manager/configure/refresh_rate/run', function() {
		b.prop('disabled', false).text(text);
		$('#system_setting_lister').trigger('click');
	}).fail(function() {
		b.prop('disabled', false).text(text);
	});
});

$(document).on('change', '.refresh_rate_cadence', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'refresh_rate_cadence', value: pick.val() });
});

$(document).on('change', '.refresh_rate_enabled', function() {
	var box = $(this);
	settingSetter({ app: '__president', setting: 'refresh_rate_enabled', value: box.is(':checked') ? 'on' : 'off' });
	$('#system_setting_lister').trigger('click');
});

// The semantic index: the same run-now and cadence pattern, plus the two build
// knobs a slow machine needs. Each machine rebuilds its own index.
$(document).on('click', '.semantic_index_run', function() {
	var b = $(this);
	var text = b.text();
	b.prop('disabled', true).text('... ' + text);
	$.post('/manager/configure/semantic_index/run', function() {
		b.prop('disabled', false).text(text);
		$('#system_setting_lister').trigger('click');
	}).fail(function() {
		b.prop('disabled', false).text(text);
	});
});

$(document).on('change', '.semantic_index_cadence', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'semantic_index_cadence', value: pick.val() });
});

$(document).on('change', '.semantic_index_enabled', function() {
	var box = $(this);
	settingSetter({ app: '__president', setting: 'semantic_index_enabled', value: box.is(':checked') ? 'on' : 'off' });
	$('#system_setting_lister').trigger('click');
});

$(document).on('change', '.semantic_index_batch', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'semantic_index_batch', value: pick.val() });
});

$(document).on('change', '.semantic_index_timeout', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'semantic_index_timeout', value: pick.val() });
});

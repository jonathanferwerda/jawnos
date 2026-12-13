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

// The Pen answer-cache count is per machine. Reset clears this machine's share
// only; the Guide's turn ledger is a different store and the other machines keep
// their figures. The card reloads from the server so it shows the new count.
$(document).on('click', '.pen_cache_reset', function() {
	var b = $(this);
	var text = b.text();
	b.prop('disabled', true).text('... ' + text);
	$.post('/manager/configure/pen_cache/reset', function() {
		b.prop('disabled', false).text(text);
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

// The coding tools audit: the same run-now and cadence pattern as the audits.
$(document).on('click', '.coding_tools_audit_run', function() {
	var b = $(this);
	var text = b.text();
	b.prop('disabled', true).text('... ' + text);
	$.post('/manager/configure/coding_tools_audit/run', function() {
		b.prop('disabled', false).text(text);
		$('#system_setting_lister').trigger('click');
	}).fail(function() {
		b.prop('disabled', false).text(text);
	});
});

$(document).on('change', '.coding_tools_audit_cadence', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'coding_tools_audit_cadence', value: pick.val() });
});

$(document).on('change', '.coding_tools_audit_enabled', function() {
	var box = $(this);
	settingSetter({ app: '__president', setting: 'coding_tools_audit_enabled', value: box.is(':checked') ? 'on' : 'off' });
	$('#system_setting_lister').trigger('click');
});

// The semantic index: the same run-now and cadence pattern, plus the two build
// knobs a slow machine needs. Each machine rebuilds its own index.
var semanticIndexPoll = null;
var semanticIndexClock = null;

function semanticIndexElapsed(ms) {
	var sec = Math.max(0, Math.floor(ms / 1000));
	var min = Math.floor(sec / 60);
	sec = sec % 60;
	return min + ':' + (sec < 10 ? '0' : '') + sec;
}

function semanticIndexBusy(button, startedAt, queued) {
	var status = $('.semantic_index_status');
	if (!status.length) { return; }
	status.addClass('is-on').css('display', '');
	status.find('.semantic_index_label').text(queued ? jawnosT('Queued') : jawnosT('Running'));
	if (semanticIndexClock) { clearInterval(semanticIndexClock); }
	var since = status.find('.semantic_index_since');
	since.text(semanticIndexElapsed(Date.now() - startedAt));
	semanticIndexClock = setInterval(function() {
		since.text(semanticIndexElapsed(Date.now() - startedAt));
	}, 1000);
}

function semanticIndexDone(button, data) {
	if (semanticIndexClock) { clearInterval(semanticIndexClock); semanticIndexClock = null; }
	var b = $(button);
	b.prop('disabled', false).text(b.data('semanticText') || b.text());
	$('.semantic_index_status').removeClass('is-on').css('display', 'none');
	var ok = !!(data && data.ok);
	var text = ok
		? ('\u2713 ' + jawnosT('Rebuilt') + ' ' + (data.count || 0) + ' ' + jawnosT('topics') + ' (' + (data.seconds || 0) + 's)')
		: ('\u2717 ' + ((data && data.error) ? data.error : jawnosT('failed')));
	$('.semantic_index_result').removeClass('ok bad').addClass(ok ? 'ok' : 'bad').text(text);
	$('#system_setting_lister').trigger('click');
	setTimeout(function() {
		var again = $('.semantic_index_result');
		if (again.length) { again.removeClass('ok bad').addClass(ok ? 'ok' : 'bad').text(text); }
	}, 1500);
}

function semanticIndexPollStatus(button, startedAt, previousAttempt, queued) {
	if (semanticIndexPoll) { clearTimeout(semanticIndexPoll); }
	if (Date.now() - startedAt > 45 * 60 * 1000) {
		semanticIndexDone(button, { ok: 0, error: jawnosT('The rebuild did not start.') });
		return;
	}
	$.getJSON('/manager/configure/semantic_index/status', function(data) {
		if (data && data.running) {
			semanticIndexBusy(button, data.started || startedAt, false);
			semanticIndexPoll = setTimeout(function() { semanticIndexPollStatus(button, startedAt, previousAttempt, false); }, 5000);
			return;
		}
		if (data && data.queued) {
			semanticIndexBusy(button, data.queued_at || startedAt, true);
			semanticIndexPoll = setTimeout(function() { semanticIndexPollStatus(button, startedAt, previousAttempt, true); }, 5000);
			return;
		}
		if (data && data.attempt && data.attempt > previousAttempt) {
			semanticIndexDone(button, data);
			return;
		}
		if (Date.now() - startedAt > 3 * 60 * 1000) {
			semanticIndexDone(button, { ok: 0, error: jawnosT('The rebuild did not start.') });
			return;
		}
		semanticIndexPoll = setTimeout(function() { semanticIndexPollStatus(button, startedAt, previousAttempt, queued); }, 5000);
	}).fail(function() {
		semanticIndexPoll = setTimeout(function() { semanticIndexPollStatus(button, startedAt, previousAttempt, queued); }, 10000);
	});
}

$(document).on('click', '.semantic_index_run', function() {
	var b = $(this);
	if (b.prop('disabled')) { return; }
	var text = b.text();
	b.data('semanticText', text).prop('disabled', true);
	var startedAt = Date.now();
	var previousAttempt = parseInt(b.attr('data-semantic-attempt'), 10) || 0;
	$('.semantic_index_result').removeClass('ok bad').text('');
	semanticIndexBusy(b, startedAt, true);
	$.ajax({
		url: '/manager/configure/semantic_index/run',
		type: 'POST',
		timeout: 0,
		success: function(data) {
			if (data && data.running) {
				semanticIndexBusy(b, startedAt, false);
				semanticIndexPollStatus(b, startedAt, previousAttempt, false);
				return;
			}
			if (data && data.ok) {
				semanticIndexPollStatus(b, startedAt, previousAttempt, true);
				return;
			}
			semanticIndexDone(b, data || { ok: 0, error: jawnosT('The rebuild could not be started.') });
		},
		error: function() {
			semanticIndexDone(b, { ok: 0, error: jawnosT('The rebuild request could not be sent.') });
		}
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

$(document).on('change', '.guide_semantic_recall', function() {
	var box = $(this);
	settingSetter({ app: '__president', setting: 'guide_semantic_recall', value: box.is(':checked') ? 'on' : 'off' });
});

$(document).on('change', '.semantic_index_batch', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'semantic_index_batch', value: pick.val() });
});

$(document).on('change', '.semantic_index_timeout', function() {
	var pick = $(this);
	settingSetter({ app: '__president', setting: 'semantic_index_timeout', value: pick.val() });
});

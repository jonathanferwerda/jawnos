$(document).on('click', '#budget_display_save', function() {
	var name = $('#budget_display_name').val();
	var type = $('#budget_display_name').attr('display_type');
	if (!name) {
		
//		return;
	}

	var data = [ 'start_time', 'end_time' ];
	$('.budget_config').each(function(i,v) {
		data.push($(v).attr('config'));
	});
	data = JSON.stringify(data);
	$.ajax({
		url: '/manager/budget/display/save',
		type: 'POST',
		data: { name: name, timestamp: timestamp, data: data, type: type },
		success: function(response) {
		}
	});
});

$(document).on('click', '#budget_display_delete', function() {
	var name = $('#budget_display_name').val();
	var display = $('#budget_display_name').attr('display_type');
	$.ajax({
		url: '/manager/budget/display/delete',
		type: 'POST',
		data: { name: name, display: display },
		success: function(response) {
		}
	
	});

});

// --- Shared statements from the phone --------------------------------------
// Android's share target stages a shared statement or recording in the
// manager's inbox; the list waits here until the person imports it, and the
// inbox file is removed only after Reconcile or Mark reviewed succeeds.
function budgetShareSize(bytes) {
	var n = Number(bytes) || 0;
	if (n >= 1048576) { return (n / 1048576).toFixed(1).replace(/\.0$/, '') + ' MB'; }
	if (n >= 1024) { return Math.round(n / 1024) + ' KB'; }
	return n + ' B';
}

function budgetShareLoad() {
	var area = $('#budget_share_area');
	if (!area.length) { return; }
	$.ajax({
		url: '/manager/budget/share_pending',
		type: 'GET',
		success: function(response) {
			if (!response || !response.ok) { return; }
			area.empty();
			var files = response.files || [];
			if (!files.length) {
				area.append($('<div class="budget_share_empty"></div>').text(jawnosT('No shared files are waiting.')));
				return;
			}
			$.each(files, function(i, file) {
				if (!file) { return; }
				var row = $('<div class="budget_share_file"></div>');
				row.attr('data-id', file.id || '');
				row.attr('data-kind', file.kind || '');
				row.append($('<span class="budget_share_name"></span>').text(file.name || file.id || ''));
				row.append(document.createTextNode(' '));
				row.append($('<span class="budget_share_size"></span>').text(budgetShareSize(file.size)));
				row.append(document.createTextNode(' '));
				var button = $('<button class="budget_share_import"></button>').text(jawnosT('Import'));
				button.attr('data-id', file.id || '');
				row.append(button);
				area.append(row);
			});
		}
	});
}

$(document).on('click', '.budget_share_import', function() {
	var button = $(this);
	var message = $('#budget_share_message');
	var account = $('#budget_reconcile_account').val();
	var id = button.attr('data-id') || '';
	message.text('');
	if (!account) { message.text(jawnosT('Choose an account first.')); return; }
	if (!id) { return; }
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/share_import',
		type: 'POST',
		data: { id: id, account: account, date_order: $('#budget_reconcile_date_order').val() },
		success: function(response) {
			button.removeAttr('disabled');
			if (response && response.error) { message.text(response.error); return; }
			message.text('');
			$('#budget_reconcile_area').html(response.html);
			appointment_chron();
			budgetShareLoad();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The shared file could not be imported.'));
		}
	});
});

$(document).ready(function() {
	if ($('#budget_share_area').length) { budgetShareLoad(); }
});

// --- Bank statement import and reconciliation ------------------------------
// A screen recording is read by the server's Vision model; the review screen is
// the same one a CSV import uses.
$(document).on('click', '#budget_reconcile_import', function() {
	var button = $(this);
	var account = $('#budget_reconcile_account').val();
	var file = $('#budget_reconcile_file')[0].files[0];
	var message = $('#budget_reconcile_message');
	message.text('');
	if (!account) { message.text(jawnosT('Choose an account first.')); return; }
	if (!file) { message.text(jawnosT('Choose a file to import.')); return; }
	var is_video = /\.(?:mp4|m4v|mov|webm|mkv|avi|3gp|3g2|ts)$/i.test(file.name || '');
	if (is_video) { message.text(jawnosT('Reading the recording. This can take a minute.')); }
	var fd = new FormData();
	fd.append('account', account);
	fd.append('date_order', $('#budget_reconcile_date_order').val());
	fd.append('file', file);
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/import',
		type: 'POST',
		data: fd,
		processData: false,
		contentType: false,
		success: function(response) {
			button.removeAttr('disabled');
			if (response.error) { message.text(response.error); return; }
			message.text('');
			$('#budget_reconcile_area').html(response.html);
			appointment_chron();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The file could not be imported.'));
		}
	});
});

// --- Watch folders ---------------------------------------------------------
// The scan waits for the press; a found recording is imported with its own
// press, so a page open never spends a model call.
$(document).on('change', '.budget_watch_toggle', function() {
	var box = $(this);
	$.ajax({
		url: '/manager/budget/watch/toggle',
		type: 'POST',
		data: { id: box.attr('data-id'), enabled: box.is(':checked') ? 1 : 0 },
		success: function(response) {
			if (response && response.error) { $('#budget_watch_message').text(response.error); }
		}
	});
});

$(document).on('click', '#budget_watch_scan', function() {
	var button = $(this);
	var message = $('#budget_watch_message');
	message.text(jawnosT('Scanning the watch folders...'));
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/watch/scan',
		type: 'POST',
		success: function(response) {
			button.removeAttr('disabled');
			if (response.error) { message.text(response.error); return; }
			message.text('');
			$('#budget_watch_results').html(response.html);
			appointment_chron();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The watch folders could not be scanned.'));
		}
	});
});

$(document).on('click', '#budget_watch_forget', function() {
	var button = $(this);
	var message = $('#budget_watch_message');
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/watch/forget',
		type: 'POST',
		success: function(response) {
			button.removeAttr('disabled');
			if (response && response.error) { message.text(response.error); return; }
			$('#budget_watch_scan').trigger('click');
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The imported list could not be cleared.'));
		}
	});
});

$(document).on('click', '.budget_watch_import', function() {
	var button = $(this);
	var row = button.closest('.budget_watch_file');
	var message = $('#budget_watch_message');
	var account = $('#budget_reconcile_account').val();
	if (!account) { message.text(jawnosT('Choose an account first.')); return; }
	message.text(jawnosT('Reading the recording. This can take a minute.'));
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/watch/import',
		type: 'POST',
		data: {
			account: account,
			machine: row.attr('machine'),
			machine_uuid: row.attr('machine_uuid'),
			root_id: row.attr('root_id'),
			file: row.attr('name'),
			size: row.attr('size'),
			mtime: row.attr('mtime')
		},
		success: function(response) {
			button.removeAttr('disabled');
			if (response.error) { message.text(response.error); return; }
			message.text('');
			$('#budget_reconcile_area').html(response.html);
			row.remove();
			appointment_chron();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The recording could not be imported.'));
		}
	});
});

// The delta follows the figure the person types, so the number they read off
// the bank is what the screen measures against. An available figure belongs to
// a credit-style account: the balance is the account's minimum plus it, so a
// -$500 minimum with $20.70 available is a -$479.30 balance.
function budgetReconcileEndingValue() {
	var available = $('#budget_reconcile_available').val();
	if (typeof available !== 'undefined' && available !== '') {
		var minimum = parseFloat($('#budget_reconcile_delta').attr('data-minimum')) || 0;
		var amount = parseFloat(String(available).replace(/[^0-9.\-]/g, ''));
		if (!isNaN(amount)) { return String(Math.round((minimum + amount) * 100) / 100); }
	}
	return $('#budget_reconcile_ending').val();
}
function budgetReconcileDeltaPaint() {
	var delta = $('#budget_reconcile_delta');
	var value = budgetReconcileEndingValue().replace(/[^0-9.\-]/g, '');
	var ledger = parseFloat(delta.attr('data-ledger')) || 0;
	if (value === '' || isNaN(parseFloat(value))) { delta.text(''); return; }
	delta.text(numeral(parseFloat(value) - ledger).format('$0.00'));
}
$(document).on('input change', '#budget_reconcile_ending, #budget_reconcile_available', budgetReconcileDeltaPaint);

// A clean review with nothing to write can still say it was read.
$(document).on('click', '#budget_reconcile_mark', function() {
	var button = $(this);
	var watch_key = button.attr('watch_key') || '';
	var share_id = button.attr('share_id') || '';
	var message = share_id ? $('#budget_share_message') : $('#budget_watch_message');
	if (!watch_key && !share_id) { return; }
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/watch/mark',
		type: 'POST',
		data: { watch_key: watch_key, share_id: share_id },
		success: function(response) {
			button.removeAttr('disabled');
			if (response && response.error) { message.text(response.error); return; }
			$('#budget_reconcile_area').empty();
			message.text(jawnosT('Marked reviewed.'));
			budgetShareLoad();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The recording could not be marked reviewed.'));
		}
	});
});

// A transfer needs its other end: the destination picker appears with the type
// and hides again for an expense or income line.
$(document).on('change', '.budget_reconcile_movement', function() {
	var row = $(this).closest('.budget_reconcile_line');
	row.find('.budget_reconcile_to_wrap').toggle($(this).val() === 'transfer');
});

$(document).on('click', '#budget_reconcile_apply', function() {
	var button = $(this);
	var account = button.attr('account');
	var statement_end = button.attr('statement_end');
	var watch_key = button.attr('watch_key') || '';
	var share_id = button.attr('share_id') || '';
	var ending = budgetReconcileEndingValue();
	var lines = [];
	$('.budget_reconcile_line').each(function() {
		var row = $(this);
		var take = row.find('.budget_reconcile_take').length ? row.find('.budget_reconcile_take').is(':checked') : true;
		var action = row.attr('matched') === 'yes' ? 'match' : (row.find('.budget_reconcile_action').val() || 'record');
		if (row.attr('covered') === 'yes') { action = 'ignore'; }
		if (!take) { action = 'ignore'; }
		var record_amount = row.attr('record_amount');
		if (typeof record_amount === 'undefined' || record_amount === '') { record_amount = row.attr('amount'); }
		lines.push({
			timestamp: row.attr('timestamp'),
			amount: row.attr('amount'),
			record_amount: record_amount,
			principal_amount: row.attr('principal_amount') || '',
			fee_amount: row.attr('fee_amount') || '',
			description: row.attr('description'),
			action: action,
			app: row.find('.budget_reconcile_app').val() || '',
			movement: row.find('.budget_reconcile_movement').val() || '',
			to_account: row.find('.budget_reconcile_to').val() || row.attr('counterpart_account') || '',
			vendor: row.attr('vendor') || '',
			item: row.attr('item') || '',
			match_uuid: row.attr('match_uuid') || '',
			near_match_uuid: row.attr('near_match_uuid') || ''
		});
	});
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/reconcile',
		type: 'POST',
		data: { account: account, statement_end: statement_end, ending_balance: ending, watch_key: watch_key, share_id: share_id, lines: JSON.stringify(lines) },
		success: function(response) {
			button.removeAttr('disabled');
			var message = jawnosT('Reconciled.') + ' ' + jawnosT('Balance') + ': ' + numeral(response.balance).format('$0.00');
			if ($('#alert').length) { jawnosAlert(message); }
			else { $('#budget_reconcile_message').text(message); }
			budgetInit();
			budgetShareLoad();
		},
		error: function() {
			button.removeAttr('disabled');
			$('#budget_reconcile_message').text(jawnosT('The reconciliation could not be saved.'));
		}
	});
});

// --- Payables ---------------------------------------------------------------
$(document).on('click', '#budget_payable_add', function() {
	var button = $(this);
	var message = $('#budget_payable_message');
	message.text('');
	var data = {
		vendor: $('#budget_payable_vendor').val() || '',
		app: $('#budget_payable_app').val() || '',
		item: $('#budget_payable_item').val() || '',
		total: $('#budget_payable_total').val() || '',
		tax: $('#budget_payable_tax').val() || '',
		date: $('#budget_payable_date').val() || '',
		repeat: ($('#budget_payable_schedule').val() || '').trim() || $('#budget_payable_repeat').val() || 'once'
	};
	if (!data.total) { message.text(jawnosT('A bill needs an amount.')); return; }
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/payable/add',
		type: 'POST',
		data: data,
		success: function(response) {
			button.removeAttr('disabled');
			if (response.error) { message.text(response.error); return; }
			$('#budget_payable_schedule').val('');
			if (response.ask) {
				message.text(jawnosT('The bill is saved; the Guide needs one thing about the repeat.'));
				if (typeof assistantAskFresh === 'function') { assistantAskFresh('budget', response.ask); }
			}
			budgetInit();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The bill could not be saved.'));
		}
	});
});

$(document).on('click', '.budget_payable_pay', function() {
	var button = $(this);
	var row = button.closest('.budget_payable_row');
	var message = $('#budget_payable_message');
	message.text('');
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/payable/pay',
		type: 'POST',
		data: {
			uuid: button.attr('uuid'),
			account: row.find('.budget_payable_account').val() || '',
			amount: row.find('.budget_payable_amount').val() || ''
		},
		success: function(response) {
			button.removeAttr('disabled');
			if (response.error) { message.text(response.error); return; }
			budgetInit();
		},
		error: function() {
			button.removeAttr('disabled');
			message.text(jawnosT('The payment could not be saved.'));
		}
	});
});

$(document).on('click', '.budget_payable_delete', function() {
	var button = $(this);
	var message = $('#budget_payable_message');
	message.text('');
	jawnosConfirm(jawnosT('Delete this bill and any payments against it?'), function() {
		button.attr('disabled', 'disabled');
		$.ajax({
			url: '/manager/budget/payable/delete',
			type: 'POST',
			data: { uuid: button.attr('uuid') },
			success: function(response) {
				button.removeAttr('disabled');
				if (response.error) { message.text(response.error); return; }
				budgetInit();
			},
			error: function() {
				button.removeAttr('disabled');
				message.text(jawnosT('The bill could not be deleted.'));
			}
		});
	});
});


$(document).on('click', '.budget_schedule_toggle, .budget_schedule_delete', function() {
var button = $(this);
var url = button.hasClass('budget_schedule_toggle')
	? '/manager/budget/payable/schedule/toggle'
	: '/manager/budget/payable/schedule/delete';
var save = function() {
	button.attr('disabled', 'disabled');
	$.ajax({
		url: url,
		type: 'POST',
		data: { uuid: button.attr('uuid') },
		success: function(response) {
			button.removeAttr('disabled');
			if (response.error) { jawnosAlertText(response.error); return; }
			budgetInit();
		},
		error: function() {
			button.removeAttr('disabled');
			jawnosAlertText(jawnosT('The schedule could not be saved.'));
		}
	});
};
if (button.hasClass('budget_schedule_delete')) {
	jawnosConfirm(jawnosT('Delete this scheduled bill? Bills it already made are kept.'), save);
	return;
}
save();
});

$(document).on('click', '#budget_journal_rebuild', function() {
	var button = $(this);
	button.attr('disabled', 'disabled');
	$.ajax({
		url: '/manager/budget/journal/rebuild',
		type: 'POST',
		success: function(response) {
			button.removeAttr('disabled');
			var message = jawnosT('Journal rebuilt:') + ' ' + (response.entries || 0) + ' ' + jawnosT('entries') + ', ' + (response.lines || 0) + ' ' + jawnosT('lines') + '.';
			if ($('#alert').length) { jawnosAlert(message); }
			else { $('#budget_journal_message').text(message); }
			budgetInit();
		},
		error: function() {
			button.removeAttr('disabled');
			$('#budget_journal_message').text(jawnosT('The journal could not be rebuilt.'));
		}
	});
});










// ---- currency amounts -------------------------------------------------------
// Every amount rendered through configure/currency_amount carries its value in
// the house currency and a picker of the currencies the rate snapshot carries.
// A change converts that one amount in place; inside a balance series it also
// redoes the pace line, the top-ups and the pressed bar's line, using the
// translated templates stored on those elements. No round trip, and the
// chart's SVG never redraws because a line's shape does not depend on the unit
// it is counted in.
function jawnosCurrencyValue(value) {
	if (!isFinite(value)) { return ''; }
	var abs = Math.abs(value);
	return (abs > 0 && abs < 0.1) ? value.toFixed(4) : value.toFixed(2);
}

// The line under the bars: what the pressed bar cost, what share of the window
// that is, and the traffic behind it. The words come from the catalog templates
// rendered onto the drawing, so a translated panel is not rebuilt in English
// here; only the numbers and the currency are filled in.
function jawnosBalanceBucketText(rect, rate, code) {
	var bars = rect.closest('.balance_bars');
	var series = rect.closest('.balance_series');
	var amount = parseFloat(rect.attr('data-amt'));
	var currency = code || series.attr('data-currency') || '';
	var money = isFinite(amount) ? (jawnosCurrencyValue(Math.abs(amount * rate)) + ' ' + currency) : '';
	var tracked = rect.attr('data-tracked') === '1';
	var template = bars.attr(tracked ? 'data-detail-template' : 'data-untracked-template') || '';
	if (template.indexOf('{0}') < 0) { return ''; }
	var text = template
		.replace('{0}', rect.attr('data-label') || '')
		.replace('{1}', money)
		.replace('{2}', rect.attr('data-share') || '')
		.replace('{3}', rect.attr('data-tokens') || '0')
		.replace('{4}', rect.attr('data-calls') || '0');
	if (!tracked) { return text; }
	var model = rect.attr('data-model') || '';
	if (model) {
		text += ' · ' + (bars.attr('data-model-template') || '{0}').replace('{0}', model);
	}
	var models = rect.attr('data-models') || '';
	if (models) {
		text += ' · ' + (bars.attr('data-models-template') || '{0}').replace('{0}', models);
	}
	return text;
}

// The rate the series is shown in: the currency picker's choice, or the
// series' own currency when the picker is not reachable (no rate loaded).
function jawnosBalanceBucketRate(series) {
	var picker = series.find('.currency_picker').first();
	if (picker.length) {
		var option = picker[0].options[picker[0].selectedIndex];
		var rate = option ? parseFloat(option.getAttribute('data-rate')) : NaN;
		if (isFinite(rate)) { return { rate: rate, code: option.getAttribute('value') || '' }; }
	}
	return { rate: 1, code: series.attr('data-currency') || '' };
}

// Redraw the open bar's line for the visible window of this series. Silence is
// the right answer when no bar is open.
function jawnosBalanceBucketRefresh(series, rate, code) {
	series = (series && series.jquery) ? series : $(series);
	var plot = series.find('.balance_plot').filter(function () { return $(this).css('display') !== 'none'; });
	var picked = plot.find('.balance_bars rect.picked').not('.hit').first();
	if (!picked.length) { return; }
	if (!isFinite(rate) || !code) {
		var at = jawnosBalanceBucketRate(series);
		rate = at.rate;
		code = at.code;
	}
	plot.find('.balance_bucket_detail').first().text(jawnosBalanceBucketText(picked, rate, code)).show();
}

function jawnosCurrencyApply(select) {
	var picker = $(select);
	var option = select.options[select.selectedIndex];
	var rate = option ? parseFloat(option.getAttribute('data-rate')) : NaN;
	var amount = picker.closest('.currency_amount');
	var base = parseFloat(amount.attr('data-base-amount'));
	if (!isFinite(rate) || !isFinite(base)) { return; }
	var code = option.getAttribute('value') || select.value || '';
	amount.find('.currency_value').text(jawnosCurrencyValue(base * rate));
	var series = picker.closest('.balance_series');
	if (!series.length) { return; }
	series.find('.balance_rate').each(function () {
		var line = $(this);
		var perDay = parseFloat(line.attr('data-base-per-day'));
		var template = line.attr('data-template') || '';
		if (!isFinite(perDay) || template.indexOf('{0}') < 0) { return; }
		var money = jawnosCurrencyValue(Math.abs(perDay * rate)) + ' ' + code;
		var span = line.attr('data-span') || '';
		line.text(template.replace('{0}', money) + (span ? ' · ' + span : ''));
	});
	// The projected spend carries the same base-currency burn, so it follows the
	// picker too. The runway is a duration, not an amount, and stays put.
	series.find('.balance_expense').each(function () {
		var line = $(this);
		var perDay = parseFloat(line.attr('data-base-per-day'));
		var template = line.attr('data-template') || '';
		if (!isFinite(perDay) || template.indexOf('{0}') < 0) { return; }
		var money = function (span) { return jawnosCurrencyValue(Math.abs(perDay * span * rate)) + ' ' + code; };
		line.text(template.replace('{0}', money(1)).replace('{1}', money(7)).replace('{2}', money(30)));
	});
	series.find('.balance_bucket_peak').each(function () {
		var line = $(this);
		var amount = parseFloat(line.attr('data-base-amount'));
		var template = line.attr('data-template') || '';
		if (!isFinite(amount) || template.indexOf('{1}') < 0) { return; }
		// the label is a clock reading or a date and does not change with the currency
		line.text(template.replace('{0}', line.attr('data-label') || '').replace('{1}', jawnosCurrencyValue(Math.abs(amount * rate)) + ' ' + code));
	});
	// The view of the same burn in tokens: money per thousand tokens moves with
	// the picker exactly as the balance does.
	series.find('.balance_per_k').each(function () {
		var line = $(this);
		var perK = parseFloat(line.attr('data-base-amount'));
		var template = line.attr('data-template') || '';
		if (!isFinite(perK) || template.indexOf('{0}') < 0) { return; }
		line.text(template.replace('{0}', jawnosCurrencyValue(Math.abs(perK * rate)) + ' ' + code));
	});
	// A top-up is an amount too; its clock time stays as printed.
	series.find('.balance_topup').each(function () {
		var line = $(this);
		var amount = parseFloat(line.attr('data-base-amount'));
		var template = line.attr('data-template') || '';
		if (!isFinite(amount) || template.indexOf('{0}') < 0) { return; }
		line.text(template.replace('{0}', jawnosCurrencyValue(Math.abs(amount * rate)) + ' ' + code).replace('{1}', line.attr('data-time') || ''));
	});
	// What an hour actually in use costs follows the picker too. The time in
	// use is a duration, not money, and stays put.
	series.find('.balance_active_rate').each(function () {
		var line = $(this);
		var perHour = parseFloat(line.attr('data-base-per-hour'));
		var template = line.attr('data-template') || '';
		if (!isFinite(perHour) || template.indexOf('{0}') < 0) { return; }
		line.text(' · ' + template.replace('{0}', jawnosCurrencyValue(Math.abs(perHour * rate)) + ' ' + code));
	});
	// Each role's share of the money, and its own hourly rate, convert in place.
	// The label, share and time in its template are wording and a duration.
	series.find('.balance_role_money').each(function () {
		var line = $(this);
		var cost = parseFloat(line.attr('data-base-cost'));
		var perHour = parseFloat(line.attr('data-base-per-hour'));
		var template = line.attr('data-template') || '';
		if (!isFinite(cost) || template.indexOf('{0}') < 0) { return; }
		var text = template.replace('{0}', jawnosCurrencyValue(Math.abs(cost * rate)) + ' ' + code);
		if (isFinite(perHour) && template.indexOf('{1}') >= 0) {
			text = text.replace('{1}', jawnosCurrencyValue(Math.abs(perHour * rate)) + ' ' + code);
		}
		line.text(text);
	});
	// The open bar's line is built from the bar's own attributes, so it follows
	// the picker too.
	jawnosBalanceBucketRefresh(series[0], rate, code);
	series.find('.balance_currency_note').each(function () {
		var note = $(this);
		var template = note.attr('data-template') || '';
		if (template.indexOf('{0}') < 0) { return; }
		// The provider's own figure needs no conversion note; the picker already
		// says which currency it is.
		if (code === (amount.attr('data-source') || '')) { note.hide().text(''); return; }
		note.show().text(template.replace('{0}', code));
	});
}
$(document).on('change', '.currency_picker', function () {
	jawnosCurrencyApply(this);
});
$(document).on('change', '.balance_provider', function () {
	var chart = $(this).closest('.balance_chart');
	var provider = $(this).val() || '';
	chart.find('.balance_series').each(function () {
		$(this).css('display', ($(this).attr('data-provider') || '') === provider ? '' : 'none');
	});
	// The choice is one house setting, so another device opens the same view.
	if (typeof settingSetter === 'function') {
		settingSetter({ app: '__president', setting: 'ai_balance_provider', device: 'all', value: provider, force: true });
	}
});

$(document).on('click', '.localstorage_delete', function() {
	var key = $(this).attr('key');
	localStorage.removeItem(key);
	$('.system_localstorage[key="' + key + '"]').remove();
});

$(document).on('click', '#appointment_list_grabber', function() {

	var b = $(this);
	var text = jawnosConfigureLabel(b);
	b.text('* ' + text);
	var c = $('#configure_appointment_list');
	$.ajax({
		url: '/manager/configure/appointment_list',
		type:'GET',
		success:function(response) {
			$('#configure_appointment_list').html(response);
			if (typeof homePlateInitAll === 'function') { homePlateInitAll($('#configure_appointment_list')); }
			if (jawnosConfigureShow('appointment_list_grabber', $('#configure_appointment_list'))) {
				b.text(text);
				b.attr('status', 'active');
			}
		},
	});
});

$(document).on('click', '.appointment_configuration_grabber', function() {
	var t = $(this);
	var app = t.attr('app');
	var parent = t.closest('.wind');
	var display = $('.appointment_display[app="' + app + '"]');
	if (display.is(':visible')) {
		display.hide();
		t.attr('status', 'active');
		appActSync($(display).closest('.wind'));
	}
	else {
		appActExclusive(app, 'appointment_configuration_grabber');
		configurationGrabber({ app: app, display: display });
		t.attr('status', 'active');
	}
});

function configurationGrabber(data) {
	var app = data['app'];
	var display = data['display'];
	if (!display) {
		display = $('.appointment_display[app="' + app + '"]');
	}
	var setting = data['setting'] || [];
	var jSetting = JSON.stringify(setting);
	var focused = selectorMaker($(document).find(':focus')[0]);
	var elementCount = $(display).length;
	var config = 0;
	if (display.closest('.wind').attr('app') == 'configure') {
		config = 1;
	}
	var visible = [];
	$('.app_configure_input[app="' + app + '"]').each(function(i,v) {
	  if ($(v).is(':visible')) {
			visible.push($(v).attr('setting'));
		 }
	});

	$.ajax({
		url: '/manager/configure/appointment_display',
		type: 'GET',
		data: { app: app, config: config, setting: jSetting },
		success: function(response) {

			if (setting.length > 0) {
				$.each(setting, function(i,v) {
					var container = $(response).find('.configuration_ability_container[setting="' + v + '"]').html();
					$('.configuration_ability_container[setting="' + v + '"]').html(container);
				});
			} else {
				display.html(response).show();
			}
			// the panel is drawn: tell the server it is open, now, so the beat
			// has no panel news to carry
			appActSync($(display).closest('.wind'));
			$.each(visible, function(i,v) {
				$('.app_configure_input[app="' + app + '"][setting="' + v + '"]').show().closest('.configuration_ability_container').addClass('open');
			});
			if ($(display).length == elementCount) {
				$(focused).focus();
			}
			else {
				if (elementCount > $(display).length) {
					if (!$(focused).is('select') && $(focused).attr('type') != 'checkbox') {
						$(focused).focus();
						$(document).find(':focus').next();
					}
				}
				else {
					if (!$(focused).is('select') && $(focused).attr('type') != 'checkbox') {
						$(focused).focus();
						$(document).find(':focus').prev();
					}
				}
			}
			// a save the caller asked to confirm: the redraw replaced the input,
			// so put the light-green edge on the one the panel just drew
			if (data['flash']) {
				var flash_ok = data['flash'] === 'saved';
				$.each(setting.length ? setting : [''], function(i, v) {
					$('.configure_input[app="' + app + '"][setting="' + v + '"]').each(function() {
						jawnosConfigureFlash($(this), flash_ok);
					});
				});
			}
		}
	});
}

function configurationReloader(app,timeout) {
	if (timeout == undefined) {
		timeout = 50;
	}
	setTimeout(function() {
		var window = $('.wind[app="' + app + '"]');
		var display = window.find('.appointment_display');
		configurationGrabber({ app: app, display: display });
	}, timeout);
}

$(document).on('click', '#backup_now', function() {
	var credential = $('#credential').val();
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/backup_now',
		type: 'GET',
		data: { task: 'backup', timestamp: timestamp, credential: credential },
		success: function(response) {

		}
	});
});

$(document).on('keyup', '.ticket_input', function() {
	var input = $(this);
	var timestamp = Date.now();
	var input_number = input.attr('data-input_number');
	var form = input.closest('.ticket_form');
	if (input_number < 8 && input.val().length > 0) {
		if (input.val().length > 1) {

		}
		else {
			input_number++;
			$('#ticket_number_' + input_number).focus();
		}
	}
	if ( input_number == 8) {
		var numerics = numericals();
		var formData = new FormData(document.getElementById('signatorial_upload'));
		formData.delete('timestamp');
		formData.append('timestamp', timestamp);
		formData.append('numerics', numerics);

		var m =	$('#signatorial_upload_input');
		if (m[0]['files'].length == 0) {
			formData.delete('fileupload');
		}
		$.ajax({
			url: '/manager/configure/password_update',
			type: 'POST',
			data: formData,
			success: function(response) {
				m = undefined;
				formData.delete('fileupload');
				$('#signatorial_upload').remove();
				$('#signatorial_upload_container').html(sig_h);
			},
			cache: false,
			contentType: false,
			processData: false
		});
	}
});
var sig_h;
$(document).on('click', '#signatorial_upload_button', function() {
	var m =	$('#signatorial_upload_input');
	sig_h = $('#signatorial_upload_container').html();
	m.trigger('click');
});


$(document).on('change', '#signatorial_upload_input', function() {
	var m =	$('#signatorial_upload_input');
	$.each(m[0]['files'], function(i,v) {

	});
	if (m[0]['files'].length > 0) {
		$('#ticket_number_0').focus();
	}
});

var mug_h;
$(document).on('click', '.mugshot_upload_button', function() {
	var device = $(this).attr('device');
	var m = $('.mugshot_upload_input[device="' + device + '"]');
	mug_h = $('.mugshot_upload_container[device="' + device + '"]').html();
	m.trigger('click');
});

$(document).on('change', '.mugshot_upload_input', function() {
	var device = $(this).attr('device');
	var m =	$('.mugshot_upload_input[device="' + device + '"]');

	$.each(m[0]['files'], function(i,v) {

	});
	if (m[0]['files'].length > 0) {
		$('.mugshot_upload[device="' + device + '"]').trigger('submit');
	}
});



$(document).on('submit', ".mugshot_upload", function(e) {
	var device = $(this).attr('device');
  e.preventDefault();
	var mui =	$('.mugshot_upload_input[device="' + device + '"]');
  var formData = new FormData(this);
	formData.delete('timestamp');
	formData.append('timestamp', Date.now());
	formData.append('device', device);
  $.ajax({
      url: '/manager/configure/mugshot_upload',
      type: 'POST',
      data: formData,
      success: function (response) {
				$('.mugshot_upload_button[device="' + device + '"]').attr('src', response);
				mug_h = undefined;
				formData.delete('fileupload');
				$('.mugshot_upload[device="' + device + '"]').remove();
				$('.main_upload_container[device="' + device + '"]').html(mug_h);
      },
      cache: false,
      contentType: false,
      processData: false
  });
});

var logo_h;
$(document).on('click', '.logo_upload_button', function() {
	var device = $(this).attr('device');
	var m = $('.logo_upload_input[device="' + device + '"]');
	mug_h = $('.logo_upload_container[device="' + device + '"]').html();
	m.trigger('click');
});

$(document).on('change', '.logo_upload_input', function() {
	var device = $(this).attr('device');
	var m =	$('.logo_upload_input[device="' + device + '"]');

	$.each(m[0]['files'], function(i,v) {

	});
	if (m[0]['files'].length > 0) {
		$('.logo_upload[device="' + device + '"]').trigger('submit');
	}
});



$(document).on('submit', ".logo_upload", function(e) {
	var device = $(this).attr('device');
  e.preventDefault();
	var mui =	$('.logo_upload_input[device="' + device + '"]');
  var formData = new FormData(this);
	formData.delete('timestamp');
	formData.append('timestamp', Date.now());
	formData.append('device', device);
  $.ajax({
      url: '/manager/configure/logo_upload',
      type: 'POST',
      data: formData,
      success: function (response) {
				$('.logo_upload_button[device="' + device + '"]').attr('src', response);
				logo_h = undefined;
				formData.delete('fileupload');
				$('.logo_upload[device="' + device + '"]').remove();
				$('.logo_upload_container[device="' + device + '"]').html(logo_h);
      },
      cache: false,
      contentType: false,
      processData: false
  });
});

$(document).on('click','#sms_list_check',function() {
	var phone = $(this).attr('phone');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/sms_list_check',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
		}
	});
});


$(document).on('click', '.restore_database', function() {
	var b = $(this);
	var text = b.text();
	b.text('* ' + text);
	var filename = b.attr('filename');
	$.ajax({ 
		url: '/manager/configure/restore_now',
		type: 'POST',
		data: { filename: filename },
		success: function(response) {
			response = JSON.parse(response);
			$('#manager_file').text(response.disposition);
			var disposition = 'F';
			if (response.status == 'fail') {
				b.text('N ' + text);
			}
			else {
				b.text('Y ' + text);
			}

			localStorage.removeItem('manager_search_cache');
			setTimeout(function() {
				b.text(text);
			},1500);
		},
		error: function(response) { console.log(response); }
	});
});

$(document).on('click','.merge_database', function() { 
	var b = $(this);
	var text = b.text();
	b.text('* ' + text);
	var filename = b.attr('filename');
	var action = b.attr('action');
	$.ajax({ 
		url: '/manager/configure/merge_database',
		type: 'POST',
		data: { action: action, filename: filename },
		success: function(response) {
			response = JSON.parse(response);
			$('#manager_file').text(response.disposition);
			localStorage.removeItem('manager_search_cache');
			if (response.status == 'fail') {
				b.text('N ' + text);
			}
			else {
				b.text('Y ' + text);
			}
			localStorage.removeItem('manager_search_cache');
			setTimeout(function() {
				b.text(text);
			},1500);
		},
		error: function(response) { console.log(response); }
	});
});


$(document).on('click','#new_database', function() {
	var timestamp = Date.now();
	var president = $('#president').val();
	var credential = $('#credential').val();
	$.ajax({
		url: '/manager/configure/new_database',
		type: 'POST',
		data: { timestamp: timestamp, president: president, credential: credential },
		success: function(response) {
			$('#manager_file').text(response);
		}
	});
});

$(document).on('click', '.vacuum_app', function() {
	var app = $(this).attr('app');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/vacuum_app',
		type: 'GET',
		data: { app: app, timestamp: timestamp },
		success: function(response) {
			jawnosAlert(response);
		}
	});
});

// Deleting a whole app takes every record, setting and piece of stock with it and
// rides to every machine. It lives here, not in the appointment editor, and the
// person has to type "delete" before it runs.
$(document).on('click', '.delete_whole_app', function() {
	var app = $(this).attr('app');
	jawnosPrompt('Delete the app "' + app + '"?\n\nThis removes every record, setting and piece of stock in it, and the deletion is copied to every machine.\n\nType delete to confirm:', '', function (typed) {
		if ((typed || '').trim().toLowerCase() !== 'delete') {
			jawnosAlertText('Type delete to confirm. Nothing was deleted.');
			return;
		}
		$.ajax({
			url: '/manager/delete_whole_app',
			type: 'POST',
			data: { app: app, confirm_name: 'delete', timestamp: Date.now(), server_time: Date.now() },
			success: function() {
				$('.app_block[app="' + app + '"]').remove();
				$('.appointment_configuration_cell[app="' + app + '"]').remove();
				$('.wind[app="' + app + '"]').remove();
			},
			error: function(xhr) {
				// The house app and Permanent refusals arrive as translated sentences
				// from app_removal_refusal_text, so the panel does not keep its own copy.
				var body = xhr && xhr.responseJSON;
				if (body && body.message) {
					jawnosAlertText(body.message);
					return;
				}
				jawnosAlertText('Could not delete the app.');
			}
		});
	});
});

$(document).on('click', '.app_configure_toggle', function() {
	var app = $(this).attr('app');
	var setting = $(this).attr('setting');
	// App names may contain any printable character (including quotes), so a
	// CSS attribute selector cannot carry them safely.
	var input = $('.app_configure_input[setting="' + setting + '"]').filter(function() {
		return $(this).attr('app') === app;
	});
	var container = $(this).closest('.configuration_ability_container');
	if (input.is(':visible')) {
		input.hide();
		container.removeClass('open');
	}
	else {
		input.show();
		container.addClass('open');
		// A hidden map cannot measure its canvas; opening the ability is the
		// moment to initialise it.
		if (setting === 'home_plate' && typeof homePlateInitAll === 'function') {
			setTimeout(function() { homePlateInitAll(input); }, 0);
		}
	}
});

$(document).on('click', '#vacuum_app_confirm', function() {
	var app = $(this).attr('app');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/vacuum_app_confirm',
		type: 'POST',
		data: { app: app, timestamp: timestamp },
		success: function(response) {
			jawnosAlert(response);
			// Vacuum keeps the app, so its card is reloaded rather than removed.
			configurationReloader(app);
		}
	});
});

$(document).on('click', '.adopt_app', function() {
	var app = $(this).attr('app');
	var scope = localStorage.getItem('scope');
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/adopt_app',
		data: { app: app, timestamp: timestamp, scope: scope },
		success: function(response) {
			jawnosAlert(response);
		}
	});
});

$(document).on('click', '.adopt_file', function() {
	var file = $(this);
	var adopted = file.attr('adopted');
	if (adopted == 'yes') {
		adopted = 'no';
	}
	else {
		adopted = 'yes';
	}
	file.attr('adopted', adopted);
});

$(document).on('click', '#adopt_app_confirm', function() {
	var files = [];
	var app = $(this).attr('app');
	var timestamp = Date.now();
	$('.adopt_file[adopted="yes"]').each(function(i,v) {
		var timestamp = $(v).attr('timestamp');
		var file = $(v).attr('file');
		var app = $(v).attr('app');
		var type = $(v).attr('type');
		files.push({ app: app, type: type, file: file, timestamp: timestamp });
	});
	$.ajax({
		url: '/manager/configure/adopt_app_confirm',
		type: 'POST',
		data: { app: app, timestamp: timestamp, files: JSON.stringify(files) },
		success: function(response) {
			var result = response;
			if (typeof result === 'string') {
				try { result = JSON.parse(result); } catch (e) { result = null; }
			}
			if (result && result.ok === 0) {
				jawnosAlert(result.error || 'Nothing was selected to adopt.');
				return;
			}
			jawnosAlertClose();
		},
		error: function() {
			jawnosAlert('The adoption could not be saved.');
		}
	});
});

$(document).on('click', '#database_doctor', function() {
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/database_doctor',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			// The uuid ties the repair's progress to this alert. Without it the
			// websocket updates name a window that does not exist.
			jawnosAlert(response.html, { uuid: response.auuid });
		}
	});
});

$(document).on('click', '#database_doctor_confirm', function() {
	var timestamp = Date.now();
	var auuid = $('#alert').attr('uuid');
	$.ajax({
		url: '/manager/configure/database_doctor_confirm',
		type: 'POST',
		data: { timestamp: timestamp, auuid: auuid },
		success: function(response) {
			// The repair's report replaces the confirmation, so the person sees
			// what was rebuilt or salvaged without opening anything else.
			if (response && response.html) { jawnosAlert(response.html, { uuid: auuid }); }
		}
	});
});


// The Enc panel's monthly proof, run now. The route decrypts the newest and
// oldest local snapshots plus the newest card copy, runs the Doctor, and
// returns a short note that is also stored for the next visit.
$(document).on('click', '#backup_verify_now', function() {
	var button = $(this).prop('disabled', true);
	var note = $('#backup_verify_note').text('Verifying...');
	$.ajax({
		url: '/manager/configure/backup_verify',
		type: 'POST',
		data: { timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			button.prop('disabled', false);
			var said = (response && response.note) ? String(response.note) : 'The verification did not answer.';
			note.text(said).css('color', (response && response.ok) ? '' : 'red');
		},
		error: function() {
			button.prop('disabled', false);
			note.text('The verification did not answer.').css('color', 'red');
		}
	});
});

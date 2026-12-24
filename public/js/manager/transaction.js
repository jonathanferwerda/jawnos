/* [[js-split]]
   transaction.js is part 1. The rest live in transaction/ in name order:
     01_record_crypto.js - cancel add remove items - history - packaging - record purchase - crypto wallet rates
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */

var originalTransactionAutofills = {};

// Signs follow the movement: an expense writes goods in with a positive
// quantity and money out negative; an income writes goods out negative and
// money positive. A refund keeps money positive and its quantity takes the
// inverse of the refunded direction; a legacy Refund button marks an expense
// line (`refund="on"`) and is read as a refund of that expense. A positive
// money figure typed into an expense line is an outlay and turned negative
// before the form does its arithmetic on it.
function transactionSignNormalize(input) {
	var line = input.closest('.purchase_details');
	var ad = line.closest('.app_details');
	var movement = ad.find('.movement').val();
	if ($.trim(input.val() || '') === '') { return; }
	var value = numeral(input.val()).value();
	if (input.hasClass('quantity')) {
		var magnitude = Math.abs(value);
		var sign = '';
		if (movement == 'expense') {
			if (line.attr('refund') == 'on') { sign = '-'; }
		}
		else if (movement == 'income') {
			sign = '-';
		}
		else if (movement == 'refund') {
			var direction = line.find('.refund_direction').val()
				|| line.closest('.tx_refund_body').find('.refund_direction').val()
				|| ad.find('.refund_direction').val()
				|| '';
			if (direction == 'in') { sign = '-'; }
			else if (direction != 'out') { return; }
		}
		else { return; }
		var formatted = numeral(magnitude).format('0.##');
		input.val((sign && magnitude) ? '-' + formatted : formatted);
		return;
	}
	if (movement == 'expense') {
		if (line.attr('refund') == 'on') { return; }
		if (value > 0) { input.val(numeral(-value).format('0.00')); }
		return;
	}
	if (movement == 'income') {
		if (value < 0) { input.val(numeral(Math.abs(value)).format('0.00')); }
	}
}

$(document).on('change', '.purchase_details .amount, .purchase_details .tax, .purchase_details .aux, .purchase_details .total, .purchase_details .quantity', function() {
	transactionSignNormalize($(this));
});

$(document).on('change', '.purchase_input', function() {
	var input = $(this);
	var pd = input.closest('.purchase_details');

	var ad = pd.closest('.app_details');
	var movement = ad.find('.movement').val();
	var timestamp = Date.now();
	var container = input.closest('.appointment');
	var app = container.attr('app');
	if (!originalTransactionAutofills[app]) { originalTransactionAutofills[app] = { 'model': {}, 'option': {} }; }
	var name = input.attr('name');
	var value = input.val();
	var length = value.length;
	var attribute = input.attr('attribute');
	// The tax selection and the exemption ID are the line's own snapshot, not an
	// app setting: this handler writes settings and autofills names, neither of
	// which applies here. The arithmetic handler below still sees the change.
	if (attribute == 'taxes' || attribute == 'tax_exemption') { return; }
	if (!$(this).is('select') && $(this).attr('type') != 'checkbox') {
		if (1) {
			$.ajax({
				url: '/manager/transaction/autofill',
				type: 'GET',
				data: { attribute: attribute, name: name, timestamp: timestamp, app: app, value: value, movement: movement },
				success: function(response) {
					var scope = pd.length ? pd : ad;
					if (!originalTransactionAutofills[app]) { originalTransactionAutofills[app] = { 'model': {}, 'option': {} }; }
					if (response.unformatted) {
						if (response.formatted) {
							input.val(response.formatted);
							transactionStorageSaver(app);
						}
						if (name == 'item') {
							var pu = pd.find('.purchase_input[name="unit"]');
							var pa = pu.find('.purhcase_autofilled');
							pa.remove();
							pu.prepend('<option class="purhcase_autofilled" value="' + response.unformatted + '">' + response.formatted + '</option>');
						}
						if (name == 'quantity' && response.unit) {
							pd.find('.purchase_input[attribute="unit"]').val(response.unit);
						}
						var ti = scope.find('.transaction_information[app="' + app + '"]');
						if (name == 'vendor' && response.informations.length > 0) {
							var informations = response.informations || [];
							var htmls = [];
							var seen_htmls = [];
							scope.find('.purchase_input[attribute="information"]').each(function(i,v) {
								var okay = $.grep(seen_htmls, function(t,i) { return i == $(v).attr('uuid') });

								if (okay.length == 0) {
									seen_htmls.push($(v).attr('uuid'));
									htmls.push('<option value="' + $(v).attr('uuid') + '">' + $(v).html() + '</option>');
								}
							});
							$.each(informations,function(i,v) {
								var vj = JSON.parse(v.data);
								var okay = $.grep(seen_htmls, function(t,i) { return i == v.uuid });
								if (okay.length == 0) {
									htmls.push('<option value="' + v.uuid + '">' + vj.id + ' - ' + numeral(vj.numbers.total).format('$0.00') + '</option>');
									seen_htmls.push(v.uuid);
								}
							});
							ti.html(htmls.join(''));
							ti.show();
							ad.find('.tx_invoice_row').show();
						}
						else if (name == 'vendor' && response.informations == 0) {
							ti.html('').hide();
							ti.val('');
							ad.find('.tx_invoice_row').hide();
						}
					}
					else {
					//	container.find('.transaction_information').val(undefined).html('').hide();
					}

					var amsc = scope.find('.appointment_model_selector_container[attribute="' + name + '"]');
					var line_key = (pd.attr('uuid') || ad.attr('uuid')) + '|' + name;
					if (response.models && response.unformatted != '') {

						if (amsc.html().match('[a-zA-Z]') && !originalTransactionAutofills[app]['model'][line_key]) {
							originalTransactionAutofills[app]['model'][line_key] = amsc.html();
						}
						amsc.html(response.models);
					}
					else {
						amsc.html(originalTransactionAutofills[app]['model'][line_key]);
					}
					var asoc = scope.find('.appointment_option_selector_container[attribute="' + name + '"]');
					if (response.options && response.unformatted != '') {

						if (amsc.html().match('[a-zA-Z]') && !originalTransactionAutofills[app]['option'][line_key]) {
							originalTransactionAutofills[app]['option'][line_key] = amsc.html();
						}
						asoc.html(response.options);
					}
					else {
						asoc.html(originalTransactionAutofills[app]['option'][line_key]);
					}
				}
			});
		}
	}
	else {
		if (input.attr('type') == 'checkbox') {
			if (input.prop('checked') == true) {
				value = 'on';
			}
			else {
				value = 'off';
			}
		}
		settingSetter({ 'app': app, 'setting': name, 'value': value });
	}
});

$(document).on('change', '.transaction_information', function() {
	var app = $(this).attr('app');
	var appt = $(this).closest('.appointment');
	var window_app = appt.attr('app');
	var pd = $(this).closest('.purchase_details');
	var uuid = $(this).val();
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/transaction/information',
		type: 'GET',
		data: { app: app, timestamp: timestamp, uuid: uuid },
		success: function(response) {

			pd.find('.transaction_information_viewer[app="' + app + '"]').html(response.html).show().val(uuid);
			if (response.transaction) {

				$.each(response.autofillers, function(i,v) {
					pd.find('.purchase_input[attribute="' + v + '"]').val(response.transaction.data['formatted_' + v]).trigger('change');
				});
					pd.find('.purchase_config[attribute="has_totes"]').attr('enabled', 'on');
				pd.find('.purchase_input[attribute="amount"]').val(response.transaction.data.numbers.price);
				if (response.transaction.data.numbers.tax) {
					pd.find('.purchase_config[attribute="has_tax"]').attr('enabled', 'on');
					pd.find('.purchase_input[attribute="tax"]').val(response.transaction.data.numbers.tax);
				}
				else {
					pd.find('.purchase_config[attribute="has_tax"]').attr('enabled', 'off');
				}

				pd.find('.purchase_input[attribute="aux"]').val(response.transaction.data.numbers.aux);
				pd.find('.purchase_input[attribute="total"]').val(response.transaction.data.numbers.balance).trigger('change');
				setTimeout(function() {
					pd.find('.transaction_information').val(uuid);
					pd.find('.purchase_input[attribute="model"]').val(response.transaction.data.model.uuid);
					pd.find('.appointment_model_quantity').val(response.transaction.data.model.quantity);
					pd.find('.appointment_model_unit').val(response.transaction.data.model.unit);
					$.each(response.transaction.data.options, function(i,v) {
						$.each(v, function(ir,vr) {
							var ao = pd.find('.appointment_option[uuid="' + vr.uuid + '"]');
							ao.attr('select','on');
							ao.find('.appointment_option_quantity').val(vr.quantity);
							ao.find('.appointment_option_unit').val(vr.unit);
						});
					});
				},200);
				transactionStorageSaver(window_app);
			}


		}
	});

});

// The rate a line charges: the selected catalog entries added together, or the
// old single multiplier when the line has selected none (an old draft, or a
// house that never wrote a catalog). jawnos_tax_catalog is the layout's list.
function transactionTaxRate(line) {
	var catalog = (typeof jawnos_tax_catalog !== 'undefined' && jawnos_tax_catalog) ? jawnos_tax_catalog : [];
	var selected = line.find('.purchase_input[attribute="taxes"]').val();
	if (!$.isArray(selected)) { selected = (selected === null || selected === undefined || selected === '') ? [] : [selected]; }
	var percent = 0;
	var found = 0;
	$.each(selected, function(i, code) {
		$.each(catalog, function(ci, entry) {
			if (entry && String(entry.code) === String(code)) {
				percent += numeral(entry.rate).value();
				found++;
			}
		});
	});
	if (!found) { return (typeof me_tax !== 'undefined' && me_tax) ? numeral(me_tax).value() : 1; }
	return 1 + (percent / 100);
}

// The rate the line's own selected codes carry, with no legacy multiplier
// fallback: attribution is what the receipt delta checks, so an unselected line
// contributes nothing.
function transactionTaxCodedRate(line) {
	var catalog = (typeof jawnos_tax_catalog !== 'undefined' && jawnos_tax_catalog) ? jawnos_tax_catalog : [];
	var selected = line.find('.purchase_input[attribute="taxes"]').val();
	if (!$.isArray(selected)) { selected = (selected === null || selected === undefined || selected === '') ? [] : [selected]; }
	var percent = 0;
	$.each(selected, function(i, code) {
		$.each(catalog, function(ci, entry) {
			if (entry && String(entry.code) === String(code)) { percent += numeral(entry.rate).value(); }
		});
	});
	return 1 + (percent / 100);
}

function transactionTaxCodedTotal(ad) {
	var total = 0;
	ad.find('.purchase_details').each(function() {
		var line = $(this);
		var amount = Math.abs(numeral(line.find('[attribute="amount"]').val()).value());
		var inclusive = (line.find('.purchase_config[config="tax"]').attr('enabled') == 'on');
		var rate = transactionTaxCodedRate(line);
		if (!(rate > 1) || !(amount > 0)) { return; }
		total += inclusive ? (amount - amount / rate) : (amount * (rate - 1));
	});
	return Math.round(total * 100) / 100;
}

// The paper's tax against what the selected codes account for. The details' own
// receipt_tax attribute is set by Checkout; a manually opened form has none and
// the bar stays hidden.
function txTaxDeltaPaint(ad) {
	if (!ad || !ad.length) { return; }
	var box = ad.find('.tx_tax_delta');
	if (!box.length) { return; }
	var receiptTax = numeral(ad.attr('receipt_tax')).value() || 0;
	if (!(receiptTax > 0)) { box.hide().empty(); return; }
	var coded = transactionTaxCodedTotal(ad);
	var diff = Math.round((receiptTax - coded) * 100) / 100;
	var ok = Math.abs(diff) < 0.02;
	var t = function(text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; };
	box.text(t('Receipt tax') + ' ' + numeral(receiptTax).format('0.00')
		+ ' · ' + t('Lines') + ' ' + numeral(coded).format('0.00')
		+ ' · ' + (ok ? t('Matches') : t('Difference') + ' ' + numeral(diff).format('0.00')))
		.attr('data-ok', ok ? '1' : '0').show();
}

// A typed Amount is gross when "Price includes tax" is on and net when it is
// off, so the button's label decides that arithmetic. On a gross amount the tax
// is the portion inside it; on a net amount it is added. A typed Total is
// always gross and is handled separately below.
function transactionTaxApply(amount, rate, inclusive, aux) {
	if (!(rate > 0)) { rate = 1; }
	if (inclusive) {
		var gross_tax = amount - (amount / rate);
		return { tax: gross_tax, total: amount + aux };
	}
	var net_tax = amount * (rate - 1);
	return { tax: net_tax, total: amount + net_tax + aux };
}

// The Total is the figure paid, so its tax is the portion already inside it:
// take the pre-tax amount and the tax itself out of the total, leaving the total
// as typed. This is the arithmetic a typed Total has always done; it is its own
// function so a tax-selection change can reuse it without moving the total.
function transactionTaxFromTotal(total, rate, aux) {
	if (!(rate > 0)) { rate = 1; }
	var taxable = total - (aux || 0);
	var amount = taxable / rate;
	return { amount: amount, tax: taxable - amount };
}

// Which figure the person anchored the line on decides how a tax selection is
// read. A line whose Total they typed keeps that total and picks the tax out of
// it; otherwise the Amount is the net figure and the tax is added (or read out
// of a gross amount). `tax_anchor` is set on the line when the Total or the
// Amount is edited, so "type the total, then pick the tax" is no longer the
// order that loses the tax.
function transactionTaxOnSelection(anchor, amount, tax, total, rate, inclusive, aux) {
	if (anchor == 'total' && total) {
		var from_total = transactionTaxFromTotal(total, rate, aux);
		return { amount: from_total.amount, tax: from_total.tax, total: total };
	}
	var applied = transactionTaxApply(amount, rate, inclusive, aux);
	return { amount: amount, tax: applied.tax, total: applied.total };
}

// A hand-typed tax is corrected against whichever figure the person set last.
// A line anchored on a typed Total keeps that total - it is the figure paid -
// and the amount becomes the subtotal left after the tax. Otherwise the Amount
// is the base and the Total is rebuilt around the typed tax.
function transactionTaxFromTax(anchor, amount, tax, total, inclusive, aux) {
	if (anchor == 'total') {
		return { amount: total - aux - (inclusive ? 0 : tax), tax: tax, total: total };
	}
	return { amount: amount, tax: tax, total: amount + aux + (inclusive ? 0 : tax) };
}

// A receipt is the paper's own record: its printed total is the figure paid, so
// a correction keeps that total and never switches the line's base to the
// amount. A form without a receipt still lets the last figure set win.
function transactionTaxReceipt(line) {
	var ad = line.closest('.app_details');
	return !!(ad.attr('receipt_uuid') || ad.attr('receipt_total') || ad.attr('receipt_tax'));
}

// On a receipt line the total is fixed, so a corrected exclusive amount leaves
// it alone and the tax is whatever is left. A gross amount is the total itself
// and takes the normal amount path instead.
function transactionTaxReceiptAmount(total, amount, aux) {
	return { amount: amount, tax: total - (aux || 0) - amount, total: total };
}

// The total is the figure paid, so the amount beside it is the pre-tax
// subtotal and the line no longer reads its amount as gross. Turning the
// button off by hand keeps this one line's reading without writing a new
// default for the app.
function transactionTaxExclusive(line) {
	var button = line.find('.purchase_config[config="tax"]');
	if (button.attr('enabled') != 'on') { return; }
	purchaseConfigPaint(button, false);
}

// A config button keeps its state in `enabled` and its colour, not in `value`.
// The click handler and the history retriever both paint it through here.
function purchaseConfigPaint(button, on) {
	if (!button || !button.length) { return; }
	button.attr('enabled', on ? 'on' : 'off');
	button.css({ 'background-color': on ? 'lightgreen' : 'lightgrey' });
}

// Which way a saved line's amount reads: true when the figures say the amount
// already contains its tax (amount ~ total), false when the tax was added on
// top (amount + tax ~ total), null when the figures cannot say (no tax).
function transactionTaxInclusiveFromFields(line) {
	var amount = Math.abs(numeral(line.find('[attribute="amount"]').val()).value());
	var tax = Math.abs(numeral(line.find('[attribute="tax"]').val()).value());
	var total = Math.abs(numeral(line.find('[attribute="total"]').val()).value());
	if (!(tax > 0.004)) { return null; }
	if (Math.abs(total - amount) < 0.005) { return true; }
	if (Math.abs(total - (amount + tax)) < 0.005) { return false; }
	return null;
}

// Recompute a line from its Amount field and its own rate, used when the rate
// changes without an amount edit. The Amount is left as the person typed it.
function transactionTaxRecalculate(line, rate) {
	if (rate === undefined) { rate = transactionTaxRate(line); }
	var inclusive = (line.find('.purchase_config[config="tax"]').attr('enabled') == 'on');
	var amount = numeral(line.find('.purchase_input[attribute="amount"]').val()).value();
	var aux = numeral(line.find('.purchase_input[attribute="aux"]').val()).value();
	var figures = transactionTaxApply(amount, rate, inclusive, aux);
	line.find('.purchase_input[attribute="tax"]').val(numeral(figures.tax).format('0.00'));
	line.find('.purchase_input[attribute="total"]').val(numeral(figures.total).format('0.00'));
}

// The exemption belongs to the vendor, so the ID field is shown only while that
// vendor is exempt.
function taxExemptionPaint(line, exempt, id) {
	var field = line.find('.tx_tax_exempt');
	if (!field.length) { return; }
	field.attr('tax_exempt', exempt ? 'on' : 'off');
	var input = line.find('.purchase_input[attribute="tax_exemption"]');
	if (exempt) { input.val(id || ''); field.show(); }
	else { input.val(''); field.hide(); }
}

// A vendor keeps its exemption on its own app. The four settings arrive one at
// a time from setting_grabber; the last one paints the line, and an exempt
// vendor takes the tax off it so the record matches the paper.
function taxExemptionFetch(line, vendor) {
	if (!line || !line.length) { return; }
	if (!vendor) { taxExemptionPaint(line, false, ''); return; }
	var app = line.closest('.appointment').attr('app');
	var found = { tax_exempt: '', tax_exemption_id: '', tax_codes: '', tax_country: '' };
	var waiting = 4;
	var finish = function() {
		waiting--;
		if (waiting > 0) { return; }
		var exempt = (found.tax_exempt == 'on' || found.tax_exempt == '1' || found.tax_exempt === true);
		taxExemptionPaint(line, exempt, found.tax_exemption_id || '');
		if (exempt) {
			line.find('.purchase_input[attribute="taxes"]').val([]);
			// an exempt vendor charges nothing, even though an empty selection
			// would otherwise fall back to the old single multiplier
			transactionTaxRecalculate(line, 1);
		}
		if (app) { transactionStorageSaver(app); }
	};
	$.each(['tax_exempt', 'tax_exemption_id', 'tax_codes', 'tax_country'], function(i, setting) {
		$.ajax({
			url: '/manager/setting_grabber',
			type: 'GET',
			data: { app: vendor, setting: setting },
			success: function(response) { found[setting] = response; },
			error: function() { found[setting] = ''; },
			complete: finish
		});
	});
}

$(document).on('change', '.purchase_details .vendor', function() {
	taxExemptionFetch($(this).closest('.purchase_details'), $(this).val());
});

// Settle a line after one of its figures moves. `e` is the field the person
// changed; the figures it does not own are recomputed so Amount, Tax and Total
// always agree. The on-screen keypad writes a field's value directly and fires
// only `input`, never `change`, so this also runs when the field loses focus and
// once more before Save: a total typed on the keypad can no longer be recorded
// beside a stale amount and tax.
function transactionTaxSettle(e) {
	var iq = e.closest('.app_details');
	var app = iq.attr('app');
	iq = e.closest('.purchase_details');
	var quantity_in = iq.find('.quantity');
	var quantity = Math.abs(numeral(quantity_in.val() || 1).value());
	var multiplier = 1;
	var totes = iq.find('.purchase_config[config="totes"]').attr('enabled');
	var inclusive = (iq.find('.purchase_config[config="tax"]').attr('enabled') == 'on');
	if (totes != 'on') {
		if (quantity_in.attr('previously')) {
			var previously = Math.abs(numeral(quantity_in.attr('previously')).value());
			if (quantity < previously) {
				multiplier = quantity / previously;
			}
			else {
				multiplier = quantity;
			}
		}
		else {
			multiplier = quantity;
		}
	}
	var rate = transactionTaxRate(iq);
	if (!(rate > 0)) { rate = 1; }
	var vendor = iq.find('.vendor').val();
	var ago = iq.find('.ago').val();

	var account = iq.find('.account').val();
	var amount_in = iq.find('.amount');
	var amount = numeral(amount_in.val()).value();

	var tax_in = iq.find('.tax');
	var tax = numeral(tax_in.val()).value();

	var aux_in = iq.find('.aux');
	var aux = numeral(aux_in.val()).value();

	var total_in = iq.find('.total');
	var total = numeral(total_in.val()).value();
	$.each([total_in, amount_in, quantity_in, tax_in, aux_in], function(i,v) {
		var previously = $(v).val();
		$(v).attr('previously', previously);
	});
	var timestamp = Date.now();
	var figures;
	if (e.hasClass('total')) {
		total = total * multiplier;
		total_in.val(numeral(total).format('0.00'));
		iq.attr('tax_anchor', 'total');
		// the total already holds the tax, so the amount is the subtotal before
		// it; that is the amount the line then adds its tax to
		if (inclusive && rate > 1) { transactionTaxExclusive(iq); }
		figures = transactionTaxFromTotal(total, rate, aux);
		amount_in.val(numeral(figures.amount).format('0.00'));
		tax_in.val(numeral(figures.tax).format('0.00'));
	}
	else if (e.hasClass('aux')) {
		if (!transactionTaxReceipt(iq)) { iq.attr('tax_anchor', 'amount'); }
		total_in.val(numeral(amount + aux + (inclusive ? 0 : tax)).format('0.00'));
	}
	else if (e.hasClass('tax')) {
		// The hand-typed tax is the figure being corrected; the base is whichever
		// of Amount or Total the person set last (the line's tax_anchor).
		figures = transactionTaxFromTax(iq.attr('tax_anchor'), amount, tax, total, inclusive, aux);
		amount_in.val(numeral(figures.amount).format('0.00'));
		total_in.val(numeral(figures.total).format('0.00'));
	}
	else if (e.hasClass('taxes')) {
		iq.find('[attribute="tax_known"]').val('1');
		iq.attr('last_figure', 'taxes');
		// A typed Total stays the figure paid: picking the tax takes it out of
		// that total instead of adding it on top and moving the total. The line
		// is then read as tax-exclusive, its Amount being the pre-tax subtotal.
		if (iq.attr('tax_anchor') == 'total') {
			transactionTaxExclusive(iq);
			inclusive = false;
		}
		figures = transactionTaxOnSelection(iq.attr('tax_anchor'), amount, tax, total, rate, inclusive, aux);
		amount_in.val(numeral(figures.amount).format('0.00'));
		tax_in.val(numeral(figures.tax).format('0.00'));
		total_in.val(numeral(figures.total).format('0.00'));
	}
	else if (e.hasClass('tax_exemption')) {
		// the exemption ID is recorded beside the line; it changes no amount
	}
	else if (e.hasClass('amount') || e.hasClass('quantity')) {
		amount = amount * multiplier;
		amount_in.val(numeral(amount).format('0.00'));
		if (transactionTaxReceipt(iq) && !inclusive) {
			// a receipt keeps its printed total: correcting the amount leaves it
			// alone and the tax is whatever is left
			figures = transactionTaxReceiptAmount(total, amount, aux);
			tax_in.val(numeral(figures.tax).format('0.00'));
		}
		else {
			iq.attr('tax_anchor', 'amount');
			figures = transactionTaxApply(amount, rate, inclusive, aux);
			tax_in.val(numeral(figures.tax).format('0.00'));
			total_in.val(numeral(figures.total).format('0.00'));
		}
	}
	txTenderChange(iq.closest('.app_details'));
	transactionStorageSaver(app);
	txTaxDeltaPaint(iq.closest('.app_details'));
	// the settle read every figure on the line, so no field is still waiting
	iq.find('.purchase_input').attr('settle_dirty', '0');
}

$(document).on('change', '.purchase_input', function() {
	var e = $(this);
	// Only a field that moves a figure recalculates the line. A vendor change is
	// the history retriever's cue to repopulate the invoice picker; letting it
	// fall into the catch-all recomputed the line from the amount and an empty
	// tax selection, wiping the tax and total Repeat last had just restored.
	if (!e.hasClass('amount') && !e.hasClass('tax') && !e.hasClass('aux')
		&& !e.hasClass('total') && !e.hasClass('quantity')
		&& !e.hasClass('taxes') && !e.hasClass('tax_exemption')) {
		return;
	}
	transactionTaxSettle(e);
});

// Remember which figure the person is typing before the value is committed, so
// a blurred field knows it still owes a settle and a tax picked next reads the
// right anchor. The keypad never fires `change`, but it does fire `input`.
$(document).on('focus', '.purchase_details .purchase_input', function() {
	$(this).attr('settle_dirty', '0');
});

$(document).on('input', '.purchase_details .purchase_input', function() {
	var e = $(this);
	var line = e.closest('.purchase_details');
	var receipt = transactionTaxReceipt(line);
	var figure = '';
	if (e.hasClass('total')) { figure = 'total'; line.attr('tax_anchor', 'total'); }
	else if (e.hasClass('amount')) { figure = 'amount'; if (!receipt) { line.attr('tax_anchor', 'amount'); } }
	else if (e.hasClass('tax')) { figure = 'tax'; }
	else if (e.hasClass('aux')) { figure = 'aux'; if (!receipt) { line.attr('tax_anchor', 'amount'); } }
	else if (e.hasClass('quantity')) { figure = 'quantity'; if (!receipt) { line.attr('tax_anchor', 'amount'); } }
	if (!figure) { return; }
	e.attr('settle_dirty', '1');
	line.attr('last_figure', figure);
});

// A figure the keypad wrote is committed when the field loses focus, even
// though the browser never saw a native edit and so fires no `change`. The
// sign and the settle run directly, without the change event's name autofill.
$(document).on('blur', '.purchase_details .purchase_input', function() {
	var e = $(this);
	if (e.attr('settle_dirty') != '1') { return; }
	transactionSignNormalize(e);
	transactionTaxSettle(e);
});

// The suggestion list is fixed to the viewport so a window's own scroll cannot
// clip it, but a fixed box does not move with its field by itself: the page, a
// window, and the phone's keyboard can each move one without the other. The
// list is therefore re-seated on its field after every scroll or resize, and a
// field taken off the screen takes its list with it.
function transactionAutocompleteSeat(input, ac) {
	if (!input || !input.length || !ac || !ac.length) { return; }
	var rect = input[0].getBoundingClientRect();
	var list_top = rect.top - ac.outerHeight() - 3;
	if (list_top < 8) { list_top = rect.bottom + 3; }
	ac.css({ 'top': list_top, 'left': rect.left, 'width': input.outerWidth() });
}

function transactionAutocompleteFollow() {
	$('.transaction_autocomplete').each(function() {
		var ac = $(this);
		if (!ac.is(':visible')) { return; }
		var uuid = ac.attr('follow_uuid');
		if (!uuid) { return; }
		var input = ac.closest('.app_details').find('.purchase_input[temp_uuid="' + uuid + '"]');
		if (!input.length) { ac.html('').hide(); return; }
		var rect = input[0].getBoundingClientRect();
		var vv = window.visualViewport;
		var visible_top = vv ? vv.offsetTop : 0;
		var visible_bottom = visible_top + (vv ? vv.height : window.innerHeight);
		if (rect.bottom < visible_top || rect.top > visible_bottom) {
			ac.html('').hide();
			return;
		}
		transactionAutocompleteSeat(input, ac);
	});
}

// capture, because a window's inner scroll does not bubble to the document
document.addEventListener('scroll', transactionAutocompleteFollow, true);
window.addEventListener('resize', transactionAutocompleteFollow);
if (window.visualViewport) {
	window.visualViewport.addEventListener('scroll', transactionAutocompleteFollow);
	window.visualViewport.addEventListener('resize', transactionAutocompleteFollow);
}

$(document).on('keyup click', '.purchase_input', function(event) {
	var me = $(this);
	var attribute = me.attr('attribute');
	// the tax selection and its exemption ID are not names to autocomplete
	if (attribute == 'taxes' || attribute == 'tax_exemption') { return; }
	var previous = me.data('transaction_autocomplete_timer');
	if (previous) { clearTimeout(previous); }
	// A typed surname should query once, not once per key.
	me.data('transaction_autocomplete_timer', setTimeout(function() {
		me.removeData('transaction_autocomplete_timer');
		var ad = me.closest('.app_details');
		if (!ad.length) { return; }
		var value = me.val();
		var pd = me.closest('.purchase_details');
		var app = ad.attr('app');
		if (!me.is('select') && me.attr('type') != 'checkbox') { 
			$.ajax({
				url: '/manager/transaction/autocomplete',
				type: 'GET',
				data: { attribute: attribute, value: value, app: app },
				success: function(response) {
					var ac = ad.find('.transaction_autocomplete');
					var random = Math.random();
					var now = Date.now();
					var html = '';
					var shown = 0;
					$.each(response, function(i,v) {
						if (shown >= 10) { return false; }
						if (v.unformatted != '') {
							shown++;
							html += '<div class="autocomplete_item hover" uuid="' + random + '" formatted="' + v.formatted + '" value="' + v.unformatted + '">' + v.formatted + '</div>';
						}
					});
					if (!shown) { ac.html('').hide(); return; }
					ac.html(html).css('display', 'block');
					ac.attr('attribute', attribute);
					ac.attr('timestamp', now);
					ac.attr('follow_uuid', random);
					me.attr('temp_uuid', random);
					transactionAutocompleteSeat(me, ac);
				}
			});
		}
	}, event.type === 'keyup' ? 180 : 0));
});

$(document).on('blur', '.purchase_input', function() {
	setTimeout(function() {
		var now = Date.now();
		var ac = $('.transaction_autocomplete');
		$.each(ac, function(i,v) {
			if ($(v).attr('timestamp') < now - 300) {
				$(v).html('').hide();
			}
		});
	},500);
});

$(document).on('click', '.autocomplete_item', function() {

	var item = $(this);
	var uuid = item.attr('uuid');
	var ad = item.closest('.app_details');
	var ac = ad.find('.transaction_autocomplete');
	var attribute = ac.attr('attribute');
	var input = ad.find('.purchase_input[temp_uuid="' + uuid + '"]');
	input.val(item.attr('formatted')).trigger('change');
	$('.transaction_autocomplete').html('').hide();
});

// Drafts of a transaction in progress. They live in the app's settings now, so
// the house syncs them, with an in-memory copy for the current page and a
// debounced write (the saver runs on every keystroke while a line is typed).
var transactionDraftCache = {};
var transactionDraftTimers = {};

// Put a draft into the store without typing it (a receipt run, a retrieved
// history, a migration): the cache answers this page at once and the setting
// carries it to the house.
function transactionDraftSeed(app, raw) {
	transactionDraftCache[app] = raw || '';
	if (typeof settingSetter === 'function') { settingSetter({ app: app, setting: 'transaction_draft', value: raw || '' }); }
}

function transactionStorageSaver(app) {
	var appt = $('.appointment[app="' + app + '"]');
	var movement = appt.find('.movement.app_setting[attribute="movement"]').val();
	var uuid = appt.find('.app_details').attr('uuid');
	var vendor = appt.find('.vendor.purchase_input').val();
	var information = appt.find('.transaction_information.purchase_input').val();
	var worth_it = 0;
	var storage = {};
	if (!storage[movement]) {
		storage[movement] = {};
		storage[movement]['totals'] = { uuid: uuid, vendor: vendor, information: information };
		// cash handed over and the change given back: not part of the ledger, but
		// kept with the transaction so a cash drawer can be checked against it
		var tendered = appt.find('.tx_tendered').val() || '';
		var change = appt.find('.tx_change').text() || '';
		storage[movement]['totals']['tendered'] = tendered;
		storage[movement]['totals']['change'] = (change == '\u2014' ? '' : change);
		// the receipt's own moment travels with the draft, so switching movement or
		// reopening the window keeps the day it was bought on
		storage[movement]['totals']['receipt_timestamp'] = appt.find('.app_details').attr('receipt_timestamp') || '';
		storage[movement]['totals']['receipt_uuid'] = appt.find('.app_details').attr('receipt_uuid') || '';
		storage[movement]['totals']['receipt_tax'] = appt.find('.app_details').attr('receipt_tax') || '';
		storage[movement]['totals']['receipt_total'] = appt.find('.app_details').attr('receipt_total') || '';
		storage[movement]['totals']['tax_policy'] = appt.find('.app_details').attr('tax_policy') || '';
		storage[movement]['totals']['receipt_when'] = appt.find('.app_details').attr('receipt_when') || '';
		// the refund's original and category override travel with the draft, so a
		// reopened refund still points at the transaction it reverses
		storage[movement]['totals']['refund_of'] = appt.find('.refund_of').val() || '';
		storage[movement]['totals']['refund_category'] = appt.find('.refund_category').val() || '';
	}
	$('.purchase_details[app="' + app + '"]').each(function(i,v) {
		var uuid = $(v).attr('uuid');
		if (!storage[movement][uuid]) {
			storage[movement][uuid] = {};
		}
		$(v).find('.purchase_input,.purchase_config').each(function(ir,vr) {
			var attribute = $(vr).attr('attribute');
			if (!storage[movement][uuid][attribute]) {
				
			}
			if ($(vr).attr('type') == 'checkbox') {
				if ($(vr).prop('checked')) {
					storage[movement][uuid][attribute] = 'on';	
				}
				else {
					storage[movement][uuid][attribute] = 'off';
				}
			}
			else {
				storage[movement][uuid][attribute] = $(vr).val() || $(vr).attr('enabled');
			}
			if (attribute == 'amount' || attribute == 'aux' || attribute == 'tax' || attribute == 'total') {
				storage[movement]['totals'][attribute] = numeral(storage[movement]['totals'][attribute]).value() + numeral(storage[movement][uuid][attribute]).value();
			}
		});




	});
	// the save route records one exemption for the transaction: the ID beside an
	// exempt vendor, taken from the line that shows it
	var exemption = '';
	$('.purchase_details[app="' + app + '"]').each(function(i, v) {
		var pd = $(v);
		if (pd.find('.tx_tax_exempt').attr('tax_exempt') != 'on') { return; }
		var value = pd.find('.purchase_input[attribute="tax_exemption"]').val() || '';
		if (value.length) { exemption = value; }
	});
	storage[movement]['totals']['tax_exemption'] = exemption;
	var cash_rounding = numeral(appt.find('.tx_rounding').attr('data-rounding')).value() || 0;
	var cash_total = numeral(appt.find('.tx_rounding').attr('data-cash-total')).value() || 0;
	storage[movement]['totals']['rounding'] = cash_rounding;
	if (cash_total) { storage[movement]['totals']['cash_total'] = cash_total; }
	$('.transaction_total').each( function(i,v) {
		var att = $(v).attr('attribute');
		if (numeral(storage[movement]['totals'][att]).value() != 0) {
			worth_it = 1;
		}
		$(v).text(numeral(storage[movement]['totals'][att]).format('0.00'));
	});
	var jStorage = JSON.stringify(storage);
	// The draft is an app setting now, so it syncs to the house instead of living
	// in one browser. Keep the newest copy in memory for this page (a retrieve or
	// a second line reads it without waiting) and debounce the write.
	transactionDraftCache[app] = worth_it ? jStorage : '';
	if (transactionDraftTimers[app]) { clearTimeout(transactionDraftTimers[app]); }
	transactionDraftTimers[app] = setTimeout(function() {
		delete transactionDraftTimers[app];
		if (worth_it) {
			if (typeof settingSetter === 'function') { settingSetter({ app: app, setting: 'transaction_draft', value: jStorage }); }
		}
		else {
			if (typeof settingDeleter === 'function') { settingDeleter({ app: app, setting: 'transaction_draft' }); }
		}
	}, 600);
	return storage;
}

// Cash handled over the counter is not a ledger figure - the transaction is the
// total that left the account - but it is worth keeping beside the record so a
// drawer can be counted. The fields appear only for a cash account.
function txTenderPaint(ad) {
	if (!ad || !ad.length) { return; }
	var movement = ad.find('.movement').val();
	var opt = ad.find('.account option:selected');
	var label = ((opt.attr('data-payment') || '') + ' ' + (opt.text() || '')).toLowerCase();
	var cash = (movement == 'expense' || movement == 'income') && label.indexOf('cash') !== -1;
	ad.find('.tx_tender').toggleClass('tx_tender_on', cash);
	txTenderChange(ad);
}

// A cash sale in the home currency is rounded to the house's cash step (5¢ in
// Canada). The ledger keeps the exact line totals; the rounded total is what
// the person hands over and gets change from, and it is kept with the draft so
// the paper can show it. Another currency is never rounded.
function txCashRounding(ad, total) {
	var cr = (typeof jawnos_cash_rounding !== 'undefined' && jawnos_cash_rounding) ? jawnos_cash_rounding : null;
	if (!cr || !cr.step) { return { step: 0, rounded: total, rounding: 0 }; }
	var currency = (ad.find('.currency').val() || '').toUpperCase();
	if (!currency || currency !== String(cr.home_currency || '').toUpperCase()) {
		return { step: 0, rounded: total, rounding: 0 };
	}
	var rounded = Math.round(total / cr.step) * cr.step;
	rounded = Math.round(rounded * 100) / 100;
	return { step: cr.step, rounded: rounded, rounding: Math.round((rounded - total) * 100) / 100 };
}

function txTenderChange(ad) {
	if (!ad || !ad.length) { return; }
	var paid = numeral(ad.find('.tx_tendered').val()).value();
	var total = 0;
	ad.find('.purchase_details .total').each(function() { total += numeral($(this).val()).value(); });
	var cash = ad.find('.tx_tender_on').length > 0;
	var round = cash ? txCashRounding(ad, total) : { step: 0, rounded: total, rounding: 0 };
	var change = paid - round.rounded;
	var out = ad.find('.tx_change');
	var note = ad.find('.tx_rounding');
	if (note.length) {
		note.text(round.step ? ('Cash total ' + numeral(round.rounded).format('0.00') + ' · rounding ' + numeral(round.rounding).format('0.00')) : '')
			.attr('data-rounding', round.rounding)
			.attr('data-cash-total', round.rounded);
	}
	if (!paid || !total) { out.text('').removeClass('tx_short'); return; }
	out.text(numeral(change).format('0.00')).toggleClass('tx_short', change < 0);
}

// A receipt carries the day and time it was printed. Checkout stamps them on the
// form, and the draft keeps them across a movement switch, so the saved record
// is backdated instead of landing on the moment it was entered.
function txReceiptPaint(ad) {
	if (!ad || !ad.length) { return; }
	var when = ad.attr('receipt_when') || '';
	var label = (typeof jawnosT === 'function') ? jawnosT('Receipt') : 'Receipt';
	ad.find('.tx_receipt_when').text(when ? label + ': ' + when : '').toggle(!!when);
}

$(document).on('input change', '.tx_tendered', function() {
	var ad = $(this).closest('.app_details');
	txTenderChange(ad);
	transactionStorageSaver(ad.attr('app'));
});

$(document).on('change', '.app_details .account', function() {
	var ad = $(this).closest('.app_details');
	txTenderPaint(ad);
	txTransferPaint(ad);
});

$(document).on('change', '.app_details .currency', function() {
	var ad = $(this).closest('.app_details');
	txTenderPaint(ad);
	txTenderChange(ad);
});

// The same account picker is the source of an expense and of a transfer, so its
// label follows the movement: "Paid from" for a payment, "From" for a move.
function txAccountLabel(ad, movement) {
	var text = (movement == 'transfer') ? 'From' : 'Paid from';
	ad.find('.tx_account_label').text((typeof jawnosT === 'function') ? jawnosT(text) : text);
}

// A transfer reads From -> To: the name beside From follows the paid-from
// picker, and the destination starts on a different account so the default is a
// real move rather than an account paying itself.
function txTransferPaint(ad) {
	if (!ad || !ad.length) { return; }
	var to = ad.find('.to_account');
	if (!to.length) { return; }
	var picked = ad.find('.account option:selected');
	var name = picked.attr('label') || picked.text() || '';
	ad.find('.tx_transfer_from_name').text(name);
	var from = ad.find('.account').val();
	if (to.val() === from) {
		var other = to.find('option').filter(function() { return $(this).val() !== from; }).first();
		if (other.length) { to.val(other.val()); }
	}
}

$(document).on('change', '.app_details .movement', function() {
	txTenderPaint($(this).closest('.app_details'));
});

$(function() {
	$('.app_details').each(function() {
		var ad = $(this);
		txTenderPaint(ad);
		txTransferPaint(ad);
		var movement = ad.find('.movement').val();
		txAccountLabel(ad, movement);
		if (movement == 'transfer' || movement == 'inventory') {
			ad.closest('.appointment').find('.tx_add_row, .tx_summary').hide();
		}
	});
});

function transactionStorageRetriever(app) {
	var appt = $('.appointment[app="' + app + '"]');
	var movement = appt.find('.movement.app_setting[attribute="movement"]').val();
	var storage;
	var raw = transactionDraftCache[app];
	if (raw === undefined) {
		// The page carries the draft the house synced; the in-memory copy is newer
		// once this session has typed. A leftover localStorage draft is moved into
		// settings once, so an in-progress transaction survives the upgrade.
		raw = appt.find('.transaction_draft').val() || '';
		if (!raw) {
			try { raw = localStorage.getItem('transactionSaver_' + app) || ''; } catch (e) { raw = ''; }
			if (raw) {
				transactionDraftSeed(app, raw);
				try { localStorage.removeItem('transactionSaver_' + app); } catch (e) {}
			}
		}
		transactionDraftCache[app] = raw;
	}
	try { storage = raw ? JSON.parse(raw) : {}; }
	catch (e) { storage = {}; }
	if (storage[movement]) {
		// the stored items, in the order they were written
		var items = [];
		$.each(storage[movement], function(i,v) {
			if (i != 'totals') { items.push({ uuid: i, fields: v }); }
		});
		// one block per stored item, in place: a block already carrying the
		// item's uuid is filled where it stands, a spare block is re-purposed,
		// and only a genuinely missing block is added. A second tap on the
		// history button replaces what it brought instead of stacking another
		// copy of it.
		var container = appt.find('.transaction_movement_container[app="' + app + '"]');
		var available = [];
		container.find('.purchase_details').each(function(n,v) { available.push($(v)); });
		$.each(items, function(i,item) {
			var block;
			for (var n = 0; n < available.length; n++) {
				if (available[n].attr('uuid') == item.uuid) { block = available.splice(n,1)[0]; break; }
			}
			if (!block && available.length > 0) {
				block = available.shift();
			}
			if (!block) {
				appt.find('.add_transaction_item').trigger('click');
				block = container.find('.purchase_details').last();
			}
			block.attr('uuid', item.uuid);
			block.find('.remove_transaction_item').attr('uuid', item.uuid);
			block.find('.purchase_input').each(function(n,v) {
				if (!$(v).is('select') && $(v).attr('type') != 'checkbox') {
					$(v).val($(v).attr('attribute') == 'quantity' ? 1 : '');
				}
			});
			$.each(item.fields, function(ir,vr) {
				if (vr == 'undefined' || vr == 'null') { return true; }
				var input = block.find('[attribute="' + ir + '"]');
				if (input.attr('type') == 'checkbox') {
					input.val(vr).prop('checked', vr == 'on');
				}
				else if (input.is('button.purchase_config')) {
					// the button carries its state in `enabled`, not `value`
					purchaseConfigPaint(input, vr == 'on');
				}
				else {
					input.val(vr);
				}
			});
			// the stored sign says what the line is: a positive expense total is a
			// refund, so mark it before anything can turn it negative again
			block.attr('refund', numeral(block.find('.total').val()).value() > 0 ? 'on' : 'off');
			// an older row can carry an inclusive flag its own figures contradict
			// (amount + tax = total means the amount was net); the figures are what
			// the person saw, so let them settle the toggle on the way back
			var inclusive = transactionTaxInclusiveFromFields(block);
			if (inclusive !== null) {
				purchaseConfigPaint(block.find('.purchase_config[config="tax"]'), inclusive);
			}
			// A restored line's total is the figure paid - a receipt's printed total,
			// or the total a draft was left on - so a hand-typed tax corrects the
			// amount against it. Editing the amount moves the anchor to the amount.
			if ($.trim(block.find('.total').val() || '') !== '') { block.attr('tax_anchor', 'total'); }
		});
		// whatever block is left unclaimed belongs to no stored item
		$.each(available, function(i,v) { v.remove(); });
		if (items.length > 0) {
			// the form answers to its first block's name, and the add button
			// clones that block
			appt.find('.app_details').attr('uuid', items[0].uuid);
		}
		var totals = storage[movement]['totals'] || {};
		if (totals['uuid']) {
			appt.find('.vendor.purchase_input').val(totals['vendor']);
		}
		if (totals['tendered']) { appt.find('.tx_tendered').val(totals['tendered']); }
		// the receipt's moment rides on the appointment, not on a line
		var details = appt.find('.app_details');
		if (totals['receipt_timestamp']) { details.attr('receipt_timestamp', totals['receipt_timestamp']); }
		else { details.removeAttr('receipt_timestamp'); }
		if (totals['receipt_when']) { details.attr('receipt_when', totals['receipt_when']); }
		else { details.removeAttr('receipt_when'); }
		if (totals['receipt_uuid']) { details.attr('receipt_uuid', totals['receipt_uuid']); }
		else { details.removeAttr('receipt_uuid'); }
		if (totals['receipt_tax'] !== undefined && totals['receipt_tax'] !== null && totals['receipt_tax'] !== '') { details.attr('receipt_tax', totals['receipt_tax']); }
		else { details.removeAttr('receipt_tax'); }
		if (totals['receipt_total'] !== undefined && totals['receipt_total'] !== null && totals['receipt_total'] !== '') { details.attr('receipt_total', totals['receipt_total']); }
		else { details.removeAttr('receipt_total'); }
		if (totals['tax_policy']) { details.attr('tax_policy', totals['tax_policy']); }
		else { details.removeAttr('tax_policy'); }
		// a refund keeps the original it reverses and the category the person chose
		if (totals['refund_category']) { appt.find('.refund_category').val(totals['refund_category']); }
		if (totals['refund_of']) { appt.find('.purchase_details').attr('refund_saved', totals['refund_of']); }
		txReceiptPaint(details);
		txTaxDeltaPaint(details);
		txTenderPaint(appt.find('.app_details'));
	}
	// the vendor's change brings the open invoices for that vendor back into
	// the picker; when the stored transaction had one chosen, choose it again
	// (the picker's own change would overwrite the retrieved amounts with the
	// invoice's current numbers, so only the pick is restored)
	var information = storage[movement] ? (storage[movement]['totals'] || {})['information'] : undefined;
	appt.find('.purchase_input[attribute="vendor"]').trigger('change');
	if (information && information != 'undefined' && information != 'none' && information != 'null') {
		setTimeout(function() {
			var select = appt.find('.transaction_information');
			if (select.find('option[value="' + information + '"]').length > 0) {
				select.val(information).show();
			}
		}, 400);
	}

	transactionStorageSaver(app);
}


function transactionStorageDeleter(app) {
	var appt = $('.appointment[app="' + app + '"]');
	appt.find('.purchase_input').each(function(i,v) {
		if (!$(v).is('select')) {
			if ($(v).attr('attribute') == 'quantity') {
				$(v).val(1);
			}
			else {
				$(v).val('');
			}
		}
	});
	appt.find('.transaction_information').html('').val('').hide();
	appt.find('.transaction_information_viewer').html('').hide();
	appt.find('.tx_tendered').val('');
	appt.find('.tx_change').text('').removeClass('tx_short');
	// a cleared form is not a receipt any more
	appt.find('.app_details').removeAttr('receipt_timestamp').removeAttr('receipt_when').removeAttr('receipt_uuid');
	appt.find('.tx_receipt_when').text('').hide();
	// Only the transaction form's own pickers are reset here. The appointment
	// details list carries model/option selectors of its own; clearing those made
	// the model dropdown vanish until the next refresh (the GPS fix), which is the
	// "wait for the GPS to get the dropdown back" the user saw.
	appt.find('.purchase_details').find('.appointment_model_selector_container').each(function(i,v) { $(v).html('').hide(); });
	appt.find('.purchase_details').find('.appointment_option_selector_container').each(function(i,v) { $(v).html('').hide(); });
	var pd = appt.find('.purchase_details');
	var length = pd.length;
	for (var n = 1; n <= length; n++) {
		$(pd[n]).remove();
	}
	transactionDraftCache[app] = '';
	if (transactionDraftTimers[app]) { clearTimeout(transactionDraftTimers[app]); delete transactionDraftTimers[app]; }
	if (typeof settingDeleter === 'function') { settingDeleter({ app: app, setting: 'transaction_draft' }); }
}

// A refund is filled from the transaction it refunds. The search route answers
// the matching receipts, and the picker on the line is rebuilt from them. A
// choice copies the receipt's own figures (see the change handler below); they
// are never recomputed from the tax rate.
function transactionRefundFind(line, term) {
	if (!line || !line.length) { return; }
	var select = line.find('.refund_of');
	if (!select.length) { return; }
	$.ajax({
		url: '/manager/transaction/refund_find',
		type: 'GET',
		data: { term: term || '' },
		success: function(response) {
			if (!response || !response.ok) { return; }
			select.html('');
			select.append($('<option>').attr('value', ''));
			$.each(response.rows || [], function(i, row) {
				var name = row.vendor || row.item || '';
				var label = [row.when, row.app_name, name, numeral(row.total).format('0.00')]
					.filter(function(s) { return s !== undefined && s !== null && s !== ''; })
					.join(' \u00b7 ');
				var option = $('<option>').attr('value', row.uuid || '').text(label);
				option.attr('data-app', row.app || '');
				option.attr('data-account', row.account || '');
				option.attr('data-vendor', row.vendor || '');
				option.attr('data-item', row.item || '');
				option.attr('data-amount', (row.amount === undefined || row.amount === null) ? '' : row.amount);
				option.attr('data-tax', (row.tax === undefined || row.tax === null) ? '' : row.tax);
				option.attr('data-total', (row.total === undefined || row.total === null) ? '' : row.total);
				option.attr('data-direction', row.direction || '');
				option.attr('data-taxes', JSON.stringify(row.tax_codes || []));
				option.attr('data-has-tax', row.has_tax || '');
				option.attr('data-has-totes', row.has_totes || '');
				select.append(option);
			});
			// the draft's own original may be older than the recent list; keep it
			// selectable so a reopened refund can still save
			var saved = line.attr('refund_saved');
			if (saved) {
				if (!select.find('option[value="' + saved + '"]').length) {
					select.append($('<option>').attr('value', saved).text((typeof jawnosT === 'function') ? jawnosT('Saved original') : 'Saved original'));
				}
				select.val(saved);
			}
		}
	});
}

$(document).on('input', '.refund_find', function() {
	var input = $(this);
	var line = input.closest('.purchase_details');
	if (input.data('refund_find_timer')) { clearTimeout(input.data('refund_find_timer')); }
	input.data('refund_find_timer', setTimeout(function() {
		input.removeData('refund_find_timer');
		transactionRefundFind(line, input.val() || '');
	}, 250));
});

$(document).on('change', '.refund_of', function() {
	var select = $(this);
	if (!select.val()) { return; }
	var line = select.closest('.purchase_details');
	var ad = select.closest('.app_details');
	var app = ad.attr('app');
	var option = select.find('option:selected');
	// refunds are positive; the stored figures may carry a sign
	var positive = function(v) {
		if (v === undefined || v === null || $.trim(String(v)) === '') { return ''; }
		return numeral(Math.abs(numeral(v).value())).format('0.00');
	};
	line.find('[attribute="vendor"]').val(option.attr('data-vendor') || '');
	line.find('[attribute="item"]').val(option.attr('data-item') || '');
	line.find('[attribute="amount"]').val(positive(option.attr('data-amount')));
	line.find('[attribute="tax"]').val(positive(option.attr('data-tax')));
	line.find('[attribute="total"]').val(positive(option.attr('data-total')));
	var account = option.attr('data-account') || '';
	if (account) { ad.find('select.account').val(account); }
	// the app the receipt came from is the recommended category; the person can
	// change it afterward
	line.find('.refund_category').val(option.attr('data-app') || '');
	var codes = [];
	try { codes = JSON.parse(option.attr('data-taxes') || '[]'); } catch (e) { codes = []; }
	if (!$.isArray(codes)) { codes = []; }
	line.find('select.taxes[attribute="taxes"]').val(codes);
	line.find('[attribute="tax_known"]').val(codes.length ? '1' : '0');
	line.find('.refund_direction').val(option.attr('data-direction') || '');
	var tax_button = line.find('.purchase_config[config="tax"]');
	if (tax_button.length) { purchaseConfigPaint(tax_button, option.attr('data-has-tax') == 'on'); }
	var totes_button = line.find('.purchase_config[config="totes"]');
	if (totes_button.length) { purchaseConfigPaint(totes_button, option.attr('data-has-totes') == 'on'); }
	transactionStorageSaver(app);
	if (typeof txTaxDeltaPaint === 'function') { txTaxDeltaPaint(ad); }
	if (typeof txTenderChange === 'function') { txTenderChange(ad); }
});


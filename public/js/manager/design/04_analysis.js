// The Design analysis panel (slice 5b): a thin client for the analysis kernel
// behind POST /manager/design/kernel (subs::design_kernel_handle, slice 5a).
// Every quantity the kernel answers carries its own server `display` string
// ("12 cm"), and every record, rule result, variant row and summary sheet is
// rendered as received: no unit conversion or formula lives in this file.
// Ops: registry | params | param_set | run | recompute | stale | derived_write |
// rules | variant (clone|set_param|compare|keep|discard) | summary.

function designAnalysisText(value) {
	return (value == null) ? '' : String(value);
}

function designAnalysisEscape(value) {
	if (typeof designEscape === 'function') { return designEscape(value); }
	return designAnalysisText(value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designAnalysisSay(message) {
	if (typeof designStatus === 'function') { designStatus(message); return; }
	var $msg = $('#design_status_message');
	if ($msg.length) { $msg.text(message || ''); }
}

// A quantity is always shown by its server display string; the raw value and
// unit are only a last-resort fallback when a server answer omitted `display`.
function designQuantityText(quantity) {
	if (!quantity) { return ''; }
	if (typeof quantity === 'string') { return quantity; }
	if (quantity.display != null && quantity.display !== '') { return String(quantity.display); }
	var value = (quantity.value != null) ? String(quantity.value) : '';
	var unit = (quantity.unit != null) ? String(quantity.unit) : '';
	return (value + (unit ? ' ' + unit : '')).trim();
}

function designPercentText(percent) {
	if (percent == null || percent === '' || isNaN(percent)) { return '—'; }
	return (Math.round(Number(percent) * 100) / 100) + '%';
}

// ---- the kernel call --------------------------------------------------------
function designKernelPost(request, done) {
	var req = $.extend({}, request || {});
	if (!req.session) {
		req.session = (typeof designSession === 'function')
			? designSession()
			: ($('#design_session').val() || '');
	}
	// the kernel reads the saved project when it has a session; a design not
	// yet saved is sent as its in-memory document so the panel still works
	if (!req.session && typeof designDoc === 'function') {
		req.document = designDoc();
	}
	$.ajax({
		url: '/manager/design/kernel',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(req) },
		success: function (response) {
			if (response && typeof response === 'object') { done(response); }
			else { done({ ok: 0, error: 'bad_response', message: designT('The kernel answered nothing usable.') }); }
		},
		error: function () {
			done({ ok: 0, error: 'kernel_unavailable', message: designT('The analysis kernel is not available.') });
		}
	});
}

function designKernelCall(op, extra, done) {
	var req = { op: op };
	if (extra && typeof extra === 'object') { $.extend(req, extra); }
	designKernelPost(req, function (response) {
		if (response && response.document && typeof response.document === 'object' && typeof designState !== 'undefined') {
			designState.doc = response.document;
		}
		if (typeof done === 'function') { done(response); }
	});
}

function designKernelError(response) {
	if (!response) { return designT('The kernel did not answer.'); }
	return designT(response.message || response.error || 'The kernel refused the request.');
}

// ---- the panel --------------------------------------------------------------
function designAnalysisPanelEnsure() {
	if ($('#design_analysis').length) { return; }
	var $rail = $('#design_rail_right');
	if (!$rail.length) { return; }
	var html = ''
		+ '<section id="design_analysis" class="design_group design_analysis" data-open="yes">'
		+ '<button class="design_group_head" group="analysis" hint="' + designAnalysisEscape(designT('Show or hide the analysis tools')) + '"><span class="design_group_caret">&#9662;</span> ' + designT('Analysis') + '</button>'
		+ '<div class="design_group_body">'
		+ '<button class="button design_analysis_refresh hover" hint="Refresh the parameters, analyses and rules">' + designT('Refresh') + '</button>'
		+ '<div id="design_analysis_message" class="design_hint_line"></div>'
		+ '<div id="design_analyses"></div>'
		+ '<div id="design_rules"></div>'
		+ '<div id="design_variants"></div>'
		+ '<div id="design_summary"></div>'
		+ '</div></section>';
	$rail.append(html);
}

function designAnalysisMessage(message) {
	var $msg = $('#design_analysis_message');
	if ($msg.length) { $msg.text(message || ''); }
}

// ---- parameters (the #design_params block the shell template carries) --------
function designAnalysisRenderParams(response) {
	var host = document.getElementById('design_params');
	if (!host) { return; }
	var params = (response && response.params && typeof response.params === 'object') ? response.params : {};
	var errors = (response && response.errors && response.errors.length) ? response.errors : [];
	var html = '<div class="design_param_form">';
	html += '<input type="text" id="design_param_name" class="design_param_name" aria-label="' + designAnalysisEscape(designT('name')) + '" hint="' + designAnalysisEscape(designT('The parameter name')) + '" placeholder="' + designAnalysisEscape(designT('name')) + '">';
	html += '<input type="text" id="design_param_value" class="design_param_value" aria-label="' + designAnalysisEscape(designT('value or expression')) + '" hint="' + designAnalysisEscape(designT('The parameter value or expression')) + '" placeholder="' + designAnalysisEscape(designT('value or expression')) + '">';
	html += '<select id="design_param_unit" class="design_param_unit" aria-label="' + designAnalysisEscape(designT('Unit')) + '" hint="' + designAnalysisEscape(designT('The parameter unit')) + '">';
	$.each((typeof designState !== 'undefined' && designState.units) ? designState.units : ['mm', 'cm', 'in'], function (i, u) {
		html += '<option value="' + designAnalysisEscape(u) + '">' + designAnalysisEscape(u) + '</option>';
	});
	html += '</select>';
	html += '<button class="button design_param_set hover" hint="' + designAnalysisEscape(designT('Set the parameter value')) + '">' + designT('Set') + '</button>';
	html += '</div>';
	var names = Object.keys(params).sort();
	if (!names.length) {
		html += '<div class="design_hint_line">' + designAnalysisEscape(designT('No parameters yet.')) + '</div>';
	}
	else {
		html += '<table class="design_param_table"><thead><tr>';
		html += '<th>' + designAnalysisEscape(designT('Name')) + '</th>';
		html += '<th>' + designAnalysisEscape(designT('Value')) + '</th>';
		html += '<th></th>';
		html += '</tr></thead><tbody>';
		$.each(names, function (i, name) {
			var q = params[name] || {};
			html += '<tr class="design_param_row" data-name="' + designAnalysisEscape(name) + '">';
			html += '<td class="design_param_label">' + designAnalysisEscape(name) + '</td>';
			html += '<td class="design_param_display">' + designAnalysisEscape(designQuantityText(q));
			if (q.expr != null && q.expr !== '') { html += ' <span class="design_param_expr">= ' + designAnalysisEscape(q.expr) + '</span>'; }
			html += '</td>';
			html += '<td><button class="button design_param_edit hover" data-name="' + designAnalysisEscape(name) + '" hint="' + designAnalysisEscape(designT('Edit this parameter')) + '">' + designT('Edit') + '</button></td>';
			html += '</tr>';
		});
		html += '</tbody></table>';
	}
	if (errors.length) {
		html += '<div class="design_param_errors">';
		$.each(errors, function (i, err) {
			html += '<div class="design_hint_line">' + designAnalysisEscape(err.message || err.error || designAnalysisText(err)) + '</div>';
		});
		html += '</div>';
	}
	host.innerHTML = html;
}

function designParamSetFromPanel(name, value, unit, expr) {
	var extra = { name: name };
	if (expr != null && expr !== '') { extra.expr = expr; }
	else { extra.value = value; }
	if (unit) { extra.unit = unit; }
	designKernelCall('param_set', extra, function (response) {
		if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
		if (response.params) { designAnalysisRenderParams({ params: response.params }); }
		designAnalysisMessage(designT('Parameter set.'));
		designAnalysisRefresh();
	});
}

// ---- derived analyses (read-only records) ------------------------------------
function designAnalysisRenderAnalyses() {
	var host = document.getElementById('design_analyses');
	if (!host) { return; }
	var doc = (typeof designDoc === 'function') ? designDoc() : {};
	var derived = (doc && doc.derived && typeof doc.derived === 'object') ? doc.derived : {};
	var ids = Object.keys(derived).sort();
	var html = '<div class="design_analysis_head">' + designAnalysisEscape(designT('Analyses')) + '</div>';
	if (!ids.length) {
		html += '<div class="design_hint_line">' + designAnalysisEscape(designT('No analyses yet.')) + '</div>';
	}
	$.each(ids, function (i, id) {
		var rec = derived[id] || {};
		var title = rec.title || rec.primitive || id;
		var stale = !!rec.stale;
		html += '<div class="design_analysis_record" data-id="' + designAnalysisEscape(id) + '">';
		html += '<div class="design_analysis_title">' + designAnalysisEscape(title);
		html += ' <span class="design_analysis_badge ' + (stale ? 'stale' : 'fresh') + '">'
			+ designAnalysisEscape(stale ? designT('Stale') : designT('Current')) + '</span>';
		html += '</div>';
		html += '<div class="design_analysis_meta">' + designAnalysisEscape(id)
			+ ' · ' + designAnalysisEscape(rec.primitive || '')
			+ ' · v' + designAnalysisEscape(rec.version != null ? rec.version : '') + '</div>';
		if (stale && rec.stale_reason) {
			html += '<div class="design_hint_line">' + designAnalysisEscape(rec.stale_reason) + '</div>';
		}
		var outputs = (rec.outputs && typeof rec.outputs === 'object') ? rec.outputs : {};
		var output_names = Object.keys(outputs).sort();
		html += '<table class="design_analysis_outputs"><tbody>';
		$.each(output_names, function (j, name) {
			html += '<tr><td class="design_analysis_output_name">' + designAnalysisEscape(name) + '</td>';
			html += '<td><input type="text" class="design_derived_value" aria-label="' + designAnalysisEscape(designT('Derived value')) + '" hint="' + designAnalysisEscape(designT('A derived value is read-only')) + '" readonly data-id="' + designAnalysisEscape(id)
				+ '" data-output="' + designAnalysisEscape(name) + '" value="'
				+ designAnalysisEscape(designQuantityText(outputs[name])) + '"></td>';
			html += '<td class="design_analysis_readonly">' + designAnalysisEscape(designT('read-only')) + '</td></tr>';
		});
		html += '</tbody></table>';
		var inputs = (rec.inputs && typeof rec.inputs === 'object') ? rec.inputs : {};
		var input_names = Object.keys(inputs).sort();
		if (input_names.length) {
			html += '<div class="design_analysis_inputs">';
			$.each(input_names, function (j, name) {
				var q = inputs[name] || {};
				var text = (typeof q === 'object') ? designQuantityText(q) : designAnalysisText(q);
				html += '<div class="design_hint_line">' + designAnalysisEscape(name) + ' = ' + designAnalysisEscape(text) + '</div>';
			});
			html += '</div>';
		}
		var assumptions = (rec.assumptions && rec.assumptions.length) ? rec.assumptions : [];
		if (assumptions.length) {
			html += '<ul class="design_analysis_assumptions">';
			$.each(assumptions, function (j, line) {
				html += '<li>' + designAnalysisEscape(line) + '</li>';
			});
			html += '</ul>';
		}
		html += '<button class="button design_analysis_recompute hover" data-id="' + designAnalysisEscape(id) + '" hint="' + designAnalysisEscape(designT('Recompute this analysis')) + '">' + designAnalysisEscape(designT('Recompute')) + '</button>';
		html += ' <button class="button design_derived_try hover" data-id="' + designAnalysisEscape(id) + '" hint="' + designAnalysisEscape(designT('A derived value is read-only; try to edit it')) + '">' + designAnalysisEscape(designT('Try to edit')) + '</button>';
		html += '</div>';
	});
	html += '<button class="button design_analysis_summary hover" hint="' + designAnalysisEscape(designT('Show the engineering summary sheet')) + '">' + designAnalysisEscape(designT('Engineering summary')) + '</button>';
	host.innerHTML = html;
}

function designAnalysisRecompute(id) {
	designKernelCall('recompute', { id: id }, function (response) {
		if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
		designAnalysisMessage(designT('Recomputed.'));
		designAnalysisRenderAnalyses();
		designAnalysisRenderRules();
		designAnalysisRenderVariants();
	});
}

// The derived value is read-only: the kernel always refuses derived_write, and
// the panel shows that refusal instead of pretending to edit the number.
function designDerivedWriteAttempt(id) {
	designKernelCall('derived_write', { id: id, value: '0' }, function (response) {
		if (response && response.ok) { designAnalysisMessage(designT('Unexpected: a derived value changed.')); return; }
		designAnalysisMessage((response && response.error === 'derived_read_only')
			? designT('Derived values are read-only; run or recompute the analysis that computes them.')
			: designKernelError(response));
	});
}

// ---- rules -------------------------------------------------------------------
function designAnalysisRenderRules(response) {
	var host = document.getElementById('design_rules');
	if (!host) { return; }
	var doc = (typeof designDoc === 'function') ? designDoc() : {};
	var run = response || (doc && doc.rules_run) || {};
	var results = (run.results && run.results.length) ? run.results : [];
	var summary = run.summary || {};
	var html = '<div class="design_analysis_head">' + designAnalysisEscape(designT('Rules')) + '</div>';
	html += '<button class="button design_rules_run hover" hint="' + designAnalysisEscape(designT('Run the advisory rules')) + '">' + designAnalysisEscape(designT('Run rules')) + '</button>';
	if (summary.total != null) {
		html += '<div class="design_rules_summary">'
			+ designAnalysisEscape(designT('Passed')) + ': ' + designAnalysisEscape(summary.passed != null ? summary.passed : 0)
			+ ' · ' + designAnalysisEscape(designT('Failed')) + ': ' + designAnalysisEscape(summary.failed != null ? summary.failed : 0)
			+ ' · ' + designAnalysisEscape(designT('Warnings')) + ': ' + designAnalysisEscape(summary.warnings != null ? summary.warnings : 0)
			+ '</div>';
	}
	if (!results.length) {
		html += '<div class="design_hint_line">' + designAnalysisEscape(designT('No rule results yet.')) + '</div>';
	}
	$.each(results, function (i, rule) {
		var state = rule.skipped ? 'skipped' : (rule.passed ? 'passed' : 'failed');
		html += '<div class="design_rule_result ' + designAnalysisEscape(state) + '" data-id="' + designAnalysisEscape(rule.id || '') + '">';
		html += '<div class="design_rule_title">' + designAnalysisEscape(rule.title || rule.id || '')
			+ ' <span class="design_rule_severity ' + designAnalysisEscape(rule.severity || 'info') + '">'
			+ designAnalysisEscape(rule.severity || '') + '</span>'
			+ ' <span class="design_rule_state">' + designAnalysisEscape(designT(state)) + '</span></div>';
		$.each(rule.messages || [], function (j, line) {
			html += '<div class="design_hint_line">' + designAnalysisEscape(line) + '</div>';
		});
		html += '</div>';
	});
	host.innerHTML = html;
}

// ---- variants and the compare delta ------------------------------------------
function designAnalysisRenderVariants() {
	var host = document.getElementById('design_variants');
	if (!host) { return; }
	var doc = (typeof designDoc === 'function') ? designDoc() : {};
	var variants = (doc && doc.variants && doc.variants.length) ? doc.variants : [];
	var html = '<div class="design_analysis_head">' + designAnalysisEscape(designT('Variants')) + '</div>';
	html += '<button class="button design_variant_clone hover" hint="' + designAnalysisEscape(designT('Clone the design as a variant')) + '">' + designAnalysisEscape(designT('Clone')) + '</button>';
	html += ' <button class="button design_variant_set hover" hint="' + designAnalysisEscape(designT('Set a variant input value')) + '">' + designAnalysisEscape(designT('Set variant input')) + '</button>';
	if (!variants.length) {
		html += '<div class="design_hint_line">' + designAnalysisEscape(designT('No variants yet.')) + '</div>';
	}
	$.each(variants, function (i, v) {
		var name = v && v.name != null ? String(v.name) : '';
		html += '<div class="design_variant_row" data-name="' + designAnalysisEscape(name) + '">';
		html += '<span class="design_variant_name">' + designAnalysisEscape(name) + '</span>';
		if (v && v.note) { html += ' <span class="design_hint_line">' + designAnalysisEscape(v.note) + '</span>'; }
		html += ' <button class="button design_variant_keep hover" data-name="' + designAnalysisEscape(name) + '" hint="' + designAnalysisEscape(designT('Keep this variant')) + '">' + designAnalysisEscape(designT('Keep')) + '</button>';
		html += ' <button class="button design_variant_discard hover" data-name="' + designAnalysisEscape(name) + '" hint="' + designAnalysisEscape(designT('Discard this variant')) + '">' + designAnalysisEscape(designT('Discard')) + '</button>';
		html += '</div>';
	});
	html += '<div class="design_variant_compare_controls">';
	html += '<input type="text" id="design_variant_a" class="design_variant_a" value="base" aria-label="' + designAnalysisEscape(designT('base')) + '" hint="' + designAnalysisEscape(designT('The base variant to compare')) + '" placeholder="' + designAnalysisEscape(designT('base')) + '">';
	html += '<input type="text" id="design_variant_b" class="design_variant_b" aria-label="' + designAnalysisEscape(designT('variant')) + '" hint="' + designAnalysisEscape(designT('The variant to compare with the base')) + '" placeholder="' + designAnalysisEscape(designT('variant')) + '">';
	html += '<button class="button design_variant_compare hover" hint="' + designAnalysisEscape(designT('Compare the two variants')) + '">' + designAnalysisEscape(designT('Compare')) + '</button>';
	html += '</div>';
	html += '<div id="design_variant_delta"></div>';
	host.innerHTML = html;
}

function designAnalysisRenderCompare(response) {
	var host = document.getElementById('design_variant_delta');
	if (!host) { return; }
	var rows = (response && response.rows && response.rows.length) ? response.rows : [];
	var errors = (response && response.errors && response.errors.length) ? response.errors : [];
	var html = '<div class="design_variant_compare_head">'
		+ designAnalysisEscape(designAnalysisText(response && response.a) + ' → ' + designAnalysisText(response && response.b))
		+ '</div>';
	if (!rows.length) {
		html += '<div class="design_hint_line">' + designAnalysisEscape(designT('No computed values to compare.')) + '</div>';
	}
	else {
		html += '<table class="design_variant_compare_table"><thead><tr>';
		html += '<th>' + designAnalysisEscape(designT('Analysis')) + '</th>';
		html += '<th>' + designAnalysisEscape(designT('Output')) + '</th>';
		html += '<th>' + designAnalysisEscape(designT('A')) + '</th>';
		html += '<th>' + designAnalysisEscape(designT('B')) + '</th>';
		html += '<th>' + designAnalysisEscape(designT('Delta')) + '</th>';
		html += '<th>%</th>';
		html += '</tr></thead><tbody>';
		$.each(rows, function (i, row) {
			var deltaText = designQuantityText(row.delta);
			html += '<tr class="design_variant_delta_row">';
			html += '<td>' + designAnalysisEscape(row.primitive_title || row.id || '') + '</td>';
			html += '<td>' + designAnalysisEscape(row.output || '') + '</td>';
			html += '<td>' + designAnalysisEscape(designQuantityText(row.a)) + '</td>';
			html += '<td>' + designAnalysisEscape(designQuantityText(row.b)) + '</td>';
			html += '<td>' + designAnalysisEscape(deltaText) + '</td>';
			html += '<td>' + designAnalysisEscape(designPercentText(row.percent)) + '</td>';
			html += '</tr>';
		});
		html += '</tbody></table>';
	}
	$.each(errors, function (i, err) {
		html += '<div class="design_hint_line">' + designAnalysisEscape(err.message || err.error || designAnalysisText(err)) + '</div>';
	});
	host.innerHTML = html;
}

// ---- the engineering summary sheet -------------------------------------------
function designAnalysisRenderSummary(response) {
	var host = document.getElementById('design_summary');
	if (!host) { return; }
	var sheet = (response && response.sheet) ? response.sheet : null;
	if (!sheet) { host.innerHTML = ''; return; }
	var html = '<div class="design_summary_sheet">';
	html += '<div class="design_analysis_head">' + designAnalysisEscape(sheet.title || designT('Engineering summary')) + '</div>';
	html += '<div class="design_hint_line">' + designAnalysisEscape(designT('Units')) + ': ' + designAnalysisEscape(sheet.units || '') + '</div>';
	var params = sheet.parameters || [];
	if (params.length) {
		html += '<div class="design_summary_section">' + designAnalysisEscape(designT('Parameters')) + '</div>';
		$.each(params, function (i, p) {
			html += '<div class="design_summary_row">' + designAnalysisEscape(p.name || '') + ' = '
				+ designAnalysisEscape(designQuantityText(p)) + '</div>';
		});
	}
	var analyses = sheet.analyses || [];
	if (analyses.length) {
		html += '<div class="design_summary_section">' + designAnalysisEscape(designT('Analyses')) + '</div>';
		$.each(analyses, function (i, a) {
			html += '<div class="design_summary_row">' + designAnalysisEscape(a.title || a.id || '')
				+ (a.stale ? ' (' + designAnalysisEscape(designT('Stale')) + ')' : '') + '</div>';
			$.each(a.outputs || {}, function (name, text) {
				html += '<div class="design_summary_output">' + designAnalysisEscape(name) + ': ' + designAnalysisEscape(text) + '</div>';
			});
			$.each(a.assumptions || [], function (j, line) {
				html += '<div class="design_hint_line">' + designAnalysisEscape(line) + '</div>';
			});
		});
	}
	var rules = sheet.rules || [];
	if (rules.length) {
		html += '<div class="design_summary_section">' + designAnalysisEscape(designT('Rules')) + '</div>';
		$.each(rules, function (i, r) {
			var state = r.skipped ? 'skipped' : (r.passed ? 'passed' : 'failed');
			html += '<div class="design_summary_row">' + designAnalysisEscape(r.title || r.id || '') + ' — ' + designAnalysisEscape(designT(state)) + '</div>';
		});
	}
	var variants = sheet.variants || [];
	if (variants.length) {
		html += '<div class="design_summary_section">' + designAnalysisEscape(designT('Variants')) + '</div>';
		$.each(variants, function (i, v) {
			html += '<div class="design_summary_row">' + designAnalysisEscape(v.name || '') + (v.note ? ' — ' + designAnalysisEscape(v.note) : '') + '</div>';
		});
	}
	$.each(sheet.disclaimers || [], function (i, line) {
		html += '<div class="design_summary_disclaimer design_hint_line">' + designAnalysisEscape(line) + '</div>';
	});
	html += '</div>';
	host.innerHTML = html;
}

// ---- refresh and boot --------------------------------------------------------
function designAnalysisRefresh() {
	designAnalysisPanelEnsure();
	designKernelCall('params', {}, function (response) {
		if (response && response.params) { designAnalysisRenderParams(response); }
		else if (response && !response.ok) { designAnalysisMessage(designKernelError(response)); }
	});
	designAnalysisRenderAnalyses();
	designKernelCall('rules', {}, function (response) {
		if (response && response.ok) { designAnalysisRenderRules(response); }
	});
	designAnalysisRenderVariants();
}

function designAnalysisInit() {
	if (!$('#design').length) { return; }
	designAnalysisPanelEnsure();
	designAnalysisRefresh();
}

$(document).on('click', '.design_analysis_refresh', function () { designAnalysisRefresh(); });
$(document).on('click', '.design_param_set', function () {
	var name = ($('#design_param_name').val() || '').trim();
	var raw = ($('#design_param_value').val() || '').trim();
	var unit = $('#design_param_unit').val() || '';
	if (!name || !raw) { designAnalysisMessage(designT('Name and value are required.')); return; }
	// an expression starts with '=' (or is not a plain number); the kernel
	// decides - the panel only passes the text along
	if (/^=/.test(raw)) { designParamSetFromPanel(name, null, unit, raw.replace(/^=\s*/, '')); }
	else if (/^[-+0-9.]+$/.test(raw)) { designParamSetFromPanel(name, raw, unit, null); }
	else { designParamSetFromPanel(name, null, unit, raw); }
});
$(document).on('click', '.design_param_edit', function () {
	var name = $(this).attr('data-name') || '';
	$('#design_param_name').val(name);
	$('#design_param_value').val('').focus();
});
$(document).on('click', '.design_analysis_recompute', function () {
	designAnalysisRecompute($(this).attr('data-id') || '');
});
$(document).on('click', '.design_derived_try', function () {
	designDerivedWriteAttempt($(this).attr('data-id') || '');
});
$(document).on('click', '.design_rules_run', function () {
	designKernelCall('rules', {}, function (response) {
		if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
		designAnalysisRenderRules(response);
		designAnalysisMessage(designT('Rules ran.'));
	});
});
$(document).on('click', '.design_variant_clone', function () {
	var fallback = 'variant ' + ((typeof designDoc === 'function' && designDoc().variants) ? designDoc().variants.length + 1 : 1);
	jawnosPrompt(designT('Variant name'), fallback, function (name) {
		if (!name) { return; }
		designKernelCall('variant', { sub: 'clone', name: name }, function (response) {
			if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
			designAnalysisRenderVariants();
			designAnalysisMessage(designT('Variant cloned.'));
		});
	});
});
$(document).on('click', '.design_variant_set', function () {
	jawnosPrompt(designT('Variant name'), '', function (variant) {
		if (!variant) { return; }
		jawnosPrompt(designT('Parameter name'), '', function (param) {
			if (!param) { return; }
			jawnosPrompt(designT('New value or expression'), '', function (raw) {
				if (raw == null || raw === '') { return; }
				var extra = { sub: 'set_param', variant: variant, param: param };
				if (/^=/.test(raw)) { extra.expr = raw.replace(/^=\s*/, ''); }
				else { extra.value = raw; }
				designKernelCall('variant', extra, function (response) {
					if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
					designAnalysisRenderVariants();
					designAnalysisMessage(designT('Variant input set.'));
				});
			});
		});
	});
});
$(document).on('click', '.design_variant_compare', function () {
	var a = ($('#design_variant_a').val() || 'base').trim();
	var b = ($('#design_variant_b').val() || '').trim();
	if (!b) { designAnalysisMessage(designT('Name a variant to compare.')); return; }
	designKernelCall('variant', { sub: 'compare', a: a, b: b }, function (response) {
		if (!response) { designAnalysisMessage(designT('The kernel did not answer.')); return; }
		designAnalysisRenderCompare(response);
		if (!response.ok) { designAnalysisMessage(designKernelError(response)); }
	});
});
$(document).on('click', '.design_variant_keep', function () {
	var name = $(this).attr('data-name') || '';
	designKernelCall('variant', { sub: 'keep', name: name }, function (response) {
		if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
		designAnalysisRefresh();
		designAnalysisMessage(designT('Variant kept.'));
	});
});
$(document).on('click', '.design_variant_discard', function () {
	var name = $(this).attr('data-name') || '';
	designKernelCall('variant', { sub: 'discard', name: name }, function (response) {
		if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
		designAnalysisRenderVariants();
		designAnalysisMessage(designT('Variant discarded.'));
	});
});
$(document).on('click', '.design_analysis_summary', function () {
	designKernelCall('summary', {}, function (response) {
		if (!response || !response.ok) { designAnalysisMessage(designKernelError(response)); return; }
		designAnalysisRenderSummary(response);
		designAnalysisMessage(designT('Summary sheet built.'));
	});
});

if (typeof $ === 'function') {
	$(function () { designAnalysisInit(); });
}

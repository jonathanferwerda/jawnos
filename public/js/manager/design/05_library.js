// The Design part library and spec capture panel (slice 6). Thin client for
// POST /manager/design/library (subs::design_parts_handle): lists the library
// and starter packs, captures a URL/text/label photo into a candidate part,
// shows every field with its provenance and quote for review, accepts it into
// the saved library, and builds a BOM from the design's entities. Every value
// is shown as the server sent it; provenance is never invented here.

function designLibraryEscape(value) {
	if (typeof designAnalysisEscape === 'function') { return designAnalysisEscape(value); }
	if (typeof designEscape === 'function') { return designEscape(value); }
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designLibrarySay(message) {
	if (typeof designStatus === 'function') { designStatus(message); return; }
	var $msg = $('#design_status_message');
	if ($msg.length) { $msg.text(message || ''); }
}

function designLibraryPost(op, extra, done) {
	var req = { op: op };
	if (extra && typeof extra === 'object') { $.extend(req, extra); }
	if (!req.session) {
		req.session = (typeof designSession === 'function')
			? designSession()
			: ($('#design_session').val() || '');
	}
	$.ajax({
		url: '/manager/design/library',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(req) },
		success: function (response) {
			if (typeof done === 'function') {
				done(response && typeof response === 'object' ? response : { ok: 0, error: 'bad_response' });
			}
		},
		error: function () {
			if (typeof done === 'function') { done({ ok: 0, error: 'library_unavailable' }); }
		}
	});
}

function designLibraryError(response) {
	if (!response) { return designT('The library did not answer.'); }
	if (response.error === 'url_not_public') { return designT('That URL is not a public web address.'); }
	if (response.error === 'vision_unavailable') { return designT('No vision reader is configured for a photo.'); }
	return designT(response.message || response.error || 'The library refused the request.');
}

// The candidate as a review row: field name, value (or Unknown), and its
// provenance with the quote, page and source the capture read.
function designLibraryCandidateRows(candidate) {
	var rows = [];
	if (!candidate || typeof candidate !== 'object') { return rows; }
	var prov = candidate.provenance || {};
	var fields = candidate.fields || {};
	var params = candidate.parameters || {};
	var names = {};
	$.each(Object.keys(fields), function (i, name) { names[name] = 1; });
	$.each(Object.keys(params), function (i, name) { names[name] = 1; });
	$.each(Object.keys(prov), function (i, name) { names[name] = 1; });
	$.each(Object.keys(names).sort(), function (i, name) {
		var value = null;
		if (fields[name] != null) { value = fields[name]; }
		else if (params[name] != null) { value = params[name].value; }
		var unit = params[name] && params[name].unit ? String(params[name].unit) : '';
		if (value != null && typeof value === 'object') { value = JSON.stringify(value); }
		rows.push({
			name: name,
			value: value,
			unknown: value == null,
			unit: unit,
			provenance: prov[name] || { kind: 'unknown' }
		});
	});
	return rows;
}

function designLibraryProvenanceText(prov) {
	if (!prov || typeof prov !== 'object') { return designT('unknown'); }
	var parts = [prov.kind || designT('unknown')];
	if (prov.quote) { parts.push('“' + designT(prov.quote) + '”'); }
	if (prov.page != null && prov.page !== '') { parts.push(designT('p.') + ' ' + prov.page); }
	if (prov.source) { parts.push(String(prov.source)); }
	if (prov.revision) { parts.push(designT('rev') + ' ' + prov.revision); }
	return parts.join(' · ');
}

function designLibraryRenderCandidate(candidate) {
	var host = document.getElementById('design_library_candidate');
	if (!host) { return; }
	if (!candidate) { host.innerHTML = ''; return; }
	var rows = designLibraryCandidateRows(candidate);
	var html = '<div class="design_library_head">' + designLibraryEscape(designT('Candidate part')) + '</div>';
	var source = candidate.source || {};
	if (source.url) { html += '<div class="design_hint_line">' + designLibraryEscape(designT('Source')) + ': ' + designLibraryEscape(source.url) + '</div>'; }
	if (candidate.revision) { html += '<div class="design_hint_line">' + designLibraryEscape(designT('Revision')) + ': ' + designLibraryEscape(candidate.revision) + '</div>'; }
	html += '<table class="design_library_candidate_table"><thead><tr>';
	html += '<th>' + designLibraryEscape(designT('Field')) + '</th>';
	html += '<th>' + designLibraryEscape(designT('Value')) + '</th>';
	html += '<th>' + designLibraryEscape(designT('Where it came from')) + '</th>';
	html += '</tr></thead><tbody>';
	$.each(rows, function (i, row) {
		html += '<tr class="design_library_candidate_row" data-name="' + designLibraryEscape(row.name) + '">';
		html += '<td>' + designLibraryEscape(row.name) + '</td>';
		html += '<td class="design_library_value">'
			+ designLibraryEscape(row.unknown ? designT('Unknown') : String(row.value) + (row.unit ? ' ' + row.unit : ''))
			+ '</td>';
		html += '<td class="design_library_provenance">' + designLibraryEscape(designLibraryProvenanceText(row.provenance)) + '</td>';
		html += '</tr>';
	});
	html += '</tbody></table>';
	html += '<button class="button design_library_accept hover" hint="' + designLibraryEscape(designT('Accept this part into the library')) + '">' + designLibraryEscape(designT('Accept part')) + '</button>';
	html += ' <button class="button design_library_discard hover" hint="' + designLibraryEscape(designT('Discard this candidate')) + '">' + designLibraryEscape(designT('Discard candidate')) + '</button>';
	host.innerHTML = html;
	designState.libraryCandidate = candidate;
}

function designLibraryRenderList(parts) {
	var host = document.getElementById('design_library_list');
	if (!host) { return; }
	var list = (parts && parts.length) ? parts : [];
	var html = '<div class="design_library_head">' + designLibraryEscape(designT('Part library')) + '</div>';
	if (!list.length) {
		html += '<div class="design_hint_line">' + designLibraryEscape(designT('No parts saved yet.')) + '</div>';
	}
	$.each(list, function (i, part) {
		html += '<div class="design_library_part" data-uuid="' + designLibraryEscape(part.uuid || '') + '">';
		html += '<span class="design_library_mpn">' + designLibraryEscape(part.mpn || part.description || part.uuid || '') + '</span>';
		if (part.manufacturer) { html += ' <span class="design_hint_line">' + designLibraryEscape(part.manufacturer) + '</span>'; }
		if (part.category) { html += ' <span class="design_library_category">' + designLibraryEscape(part.category) + '</span>'; }
		html += ' <button class="button design_library_get hover" data-uuid="' + designLibraryEscape(part.uuid || '') + '" hint="' + designLibraryEscape(designT('Show this part')) + '">' + designLibraryEscape(designT('Show')) + '</button>';
		html += '</div>';
	});
	host.innerHTML = html;
}

function designLibraryRenderPart(part) {
	var host = document.getElementById('design_library_part');
	if (!host) { return; }
	if (!part) { host.innerHTML = ''; return; }
	var prov = part.provenance || {};
	var html = '<div class="design_library_head">' + designLibraryEscape(part.mpn || part.description || designLibraryEscape(part.uuid || '')) + '</div>';
	html += '<div class="design_hint_line">' + designLibraryEscape(part.description || '') + '</div>';
	var names = Object.keys(prov).sort();
	html += '<table class="design_library_part_table"><tbody>';
	$.each(names, function (i, name) {
		var value = part[name];
		if (value == null && part.parameters && part.parameters[name]) { value = part.parameters[name].value; }
		if (value == null && part.parameters && part.parameters[name]) { value = part.parameters[name].value; }
		html += '<tr><td>' + designLibraryEscape(name) + '</td><td>'
			+ designLibraryEscape(value == null ? designT('Unknown') : String(value)) + '</td><td>'
			+ designLibraryEscape(designLibraryProvenanceText(prov[name])) + '</td></tr>';
	});
	html += '</tbody></table>';
	if (part.source && part.source.url) {
		html += '<div class="design_hint_line">' + designLibraryEscape(designT('Source')) + ': ' + designLibraryEscape(part.source.url) + '</div>';
	}
	if (part.revision || part.source_date) {
		html += '<div class="design_hint_line">' + designLibraryEscape(designT('Revision')) + ': '
			+ designLibraryEscape(part.revision || '') + ' ' + designLibraryEscape(part.source_date || '') + '</div>';
	}
	html += '<button class="button design_library_provenance_check hover" data-uuid="' + designLibraryEscape(part.uuid || '') + '" hint="' + designLibraryEscape(designT('Check the provenance of this part')) + '">'
		+ designLibraryEscape(designT('Check provenance')) + '</button>';
	host.innerHTML = html;
}

function designLibraryRenderStarters(packs) {
	var host = document.getElementById('design_library_starters');
	if (!host) { return; }
	var list = (packs && packs.length) ? packs : [];
	var html = '';
	$.each(list, function (i, pack) {
		html += '<div class="design_library_starter_pack" data-id="' + designLibraryEscape(pack.id || '') + '">';
		html += '<div class="design_library_starter_title">' + designLibraryEscape(pack.title || pack.id || '') + '</div>';
		$.each(pack.parts || [], function (j, part) {
			html += '<div class="design_library_starter_part">' + designLibraryEscape(part.description || part.mpn || '') + '</div>';
		});
		html += '</div>';
	});
	host.innerHTML = html;
}

function designLibraryRenderBom(response) {
	var host = document.getElementById('design_library_bom');
	if (!host) { return; }
	var rows = (response && response.rows) ? response.rows : [];
	var html = '<div class="design_library_head">' + designLibraryEscape(designT('Bill of materials')) + '</div>';
	if (!rows.length) {
		html += '<div class="design_hint_line">' + designLibraryEscape(designT('No parts referenced by the design.')) + '</div>';
	}
	else {
		html += '<table class="design_library_bom_table"><thead><tr>';
		html += '<th>' + designLibraryEscape(designT('Part')) + '</th>';
		html += '<th>' + designLibraryEscape(designT('Manufacturer')) + '</th>';
		html += '<th>' + designLibraryEscape(designT('Quantity')) + '</th>';
		html += '</tr></thead><tbody>';
		$.each(rows, function (i, row) {
			html += '<tr class="design_library_bom_row"><td>' + designLibraryEscape(row.mpn || row.description || row.part_uuid || '') + '</td>';
			html += '<td>' + designLibraryEscape(row.manufacturer || '') + '</td>';
			html += '<td>' + designLibraryEscape(String(row.quantity)) + '</td></tr>';
		});
		html += '</tbody></table>';
	}
	host.innerHTML = html;
}

function designLibraryCaptureUrl() {
	var url = ($('#design_library_url').val() || '').trim();
	if (!url) { designLibrarySay(designT('Type a URL to read.')); return; }
	designLibrarySay(designT('Reading the page…'));
	designLibraryPost('candidate_url', { url: url }, function (response) {
		if (!response || !response.ok) { designLibrarySay(designLibraryError(response)); return; }
		designLibraryRenderCandidate(response.candidate);
		designLibrarySay(designT('Candidate ready for review.'));
	});
}

function designLibraryCaptureText() {
	var text = $('#design_library_text').val() || '';
	if (!text.trim()) { designLibrarySay(designT('Paste the datasheet text first.')); return; }
	designLibraryPost('candidate_text', { text: text, source: ($('#design_library_source').val() || '').trim() }, function (response) {
		if (!response || !response.ok) { designLibrarySay(designLibraryError(response)); return; }
		designLibraryRenderCandidate(response.candidate);
		designLibrarySay(designT('Candidate ready for review.'));
	});
}

function designLibraryCapturePhoto() {
	var photo = ($('#design_library_photo').val() || '').trim();
	if (!photo) { designLibrarySay(designT('Choose a label photo first.')); return; }
	designLibraryPost('candidate_photo', { photo: photo }, function (response) {
		if (!response || !response.ok) { designLibrarySay(designLibraryError(response)); return; }
		designLibraryRenderCandidate(response.candidate);
		designLibrarySay(designT('Candidate ready for review.'));
	});
}

function designLibraryAccept() {
	var candidate = designState.libraryCandidate;
	if (!candidate) { designLibrarySay(designT('Nothing to accept.')); return; }
	designLibraryPost('candidate_accept', { candidate: candidate }, function (response) {
		if (!response || !response.ok) {
			var errors = (response && response.errors) ? response.errors : [];
			designLibrarySay(errors.length ? errors.join('; ') : designLibraryError(response));
			return;
		}
		designLibraryRenderCandidate(null);
		designLibraryRenderPart(response.part);
		designLibrarySay(designT('Part saved.'));
		designLibraryRefresh();
	});
}

function designLibraryRefresh() {
	designLibraryPost('list', {}, function (response) {
		if (response && response.ok) { designLibraryRenderList(response.parts); }
	});
	designLibraryPost('starters', {}, function (response) {
		if (response && response.ok) { designLibraryRenderStarters(response.packs); }
	});
}

function designLibraryPanelEnsure() {
	if ($('#design_library').length) { return; }
	var $rail = $('#design_rail_right');
	if (!$rail.length) { return; }
	var html = ''
		+ '<section id="design_library" class="design_group design_library" data-open="yes">'
		+ '<button class="design_group_head" group="library" hint="' + designLibraryEscape(designT('Show or hide the part library tools')) + '"><span class="design_group_caret">&#9662;</span> ' + designT('Part library') + '</button>'
		+ '<div class="design_group_body">'
		+ '<button class="button design_library_refresh hover" hint="Refresh the part library">' + designT('Refresh') + '</button>'
		+ '<div id="design_library_message" class="design_hint_line"></div>'
		+ '<div id="design_library_capture">'
		+ '<input type="text" id="design_library_url" class="design_library_url" aria-label="' + designLibraryEscape(designT('URL')) + '" hint="' + designLibraryEscape(designT('The page URL to read a part spec from')) + '" placeholder="' + designLibraryEscape(designT('URL')) + '">'
		+ '<button class="button design_library_capture_url hover" hint="' + designLibraryEscape(designT('Read the datasheet page at the URL')) + '">' + designLibraryEscape(designT('Read URL')) + '</button>'
		+ '<textarea id="design_library_text" class="design_library_text" aria-label="' + designLibraryEscape(designT('Datasheet text')) + '" hint="' + designLibraryEscape(designT('Paste the datasheet text to read a part spec')) + '" placeholder="' + designLibraryEscape(designT('Datasheet text')) + '"></textarea>'
		+ '<input type="text" id="design_library_source" class="design_library_source" aria-label="' + designLibraryEscape(designT('Source or page')) + '" hint="' + designLibraryEscape(designT('Where the datasheet text came from')) + '" placeholder="' + designLibraryEscape(designT('Source or page')) + '">'
		+ '<button class="button design_library_capture_text hover" hint="' + designLibraryEscape(designT('Read the pasted datasheet text')) + '">' + designLibraryEscape(designT('Read text')) + '</button>'
		+ '<input type="text" id="design_library_photo" class="design_library_photo" aria-label="' + designLibraryEscape(designT('Label photo')) + '" hint="' + designLibraryEscape(designT('The label photo to read a part spec from')) + '" placeholder="' + designLibraryEscape(designT('Label photo')) + '">'
		+ '<button class="button design_library_capture_photo hover" hint="' + designLibraryEscape(designT('Read the label photo')) + '">' + designLibraryEscape(designT('Read photo')) + '</button>'
		+ '</div>'
		+ '<div id="design_library_candidate"></div>'
		+ '<div id="design_library_part"></div>'
		+ '<div id="design_library_list"></div>'
		+ '<div id="design_library_starters"></div>'
		+ '<button class="button design_library_bom hover" hint="' + designLibraryEscape(designT('Read the bill of materials for this design')) + '">' + designLibraryEscape(designT('Bill of materials')) + '</button>'
		+ '<div id="design_library_bom"></div>'
		+ '</div></section>';
	$rail.append(html);
}

function designLibraryInit() {
	if (!$('#design').length) { return; }
	designLibraryPanelEnsure();
	if (typeof designState !== 'undefined') { designState.libraryCandidate = null; }
	designLibraryRefresh();
}

$(document).on('click', '.design_library_refresh', function () { designLibraryRefresh(); });
$(document).on('click', '.design_library_capture_url', function () { designLibraryCaptureUrl(); });
$(document).on('click', '.design_library_capture_text', function () { designLibraryCaptureText(); });
$(document).on('click', '.design_library_capture_photo', function () { designLibraryCapturePhoto(); });
$(document).on('click', '.design_library_accept', function () { designLibraryAccept(); });
$(document).on('click', '.design_library_discard', function () { designLibraryRenderCandidate(null); designLibrarySay(designT('Candidate discarded.')); });
$(document).on('click', '.design_library_get', function () {
	var uuid = $(this).attr('data-uuid') || '';
	designLibraryPost('get', { uuid: uuid }, function (response) {
		if (!response || !response.ok) { designLibrarySay(designLibraryError(response)); return; }
		designLibraryRenderPart(response.part);
	});
});
$(document).on('click', '.design_library_provenance_check', function () {
	var uuid = $(this).attr('data-uuid') || '';
	designLibraryPost('get', { uuid: uuid }, function (response) {
		if (!response || !response.ok) { designLibrarySay(designLibraryError(response)); return; }
		designLibraryPost('provenance_validate', { part: response.part }, function (check) {
			if (check && check.ok) { designLibrarySay(designT('Provenance is complete.')); return; }
			var errors = (check && check.errors) ? check.errors : [];
			designLibrarySay(errors.length ? errors.join('; ') : designLibraryError(check));
		});
	});
});
$(document).on('click', '.design_library_bom', function () {
	var doc = (typeof designDoc === 'function') ? designDoc() : {};
	designLibraryPost('bom', { document: doc }, function (response) {
		if (!response || !response.ok) { designLibrarySay(designLibraryError(response)); return; }
		designLibraryRenderBom(response);
		designLibrarySay(designT('Bill of materials built.'));
	});
});

if (typeof $ === 'function') {
	$(function () { designLibraryInit(); });
}

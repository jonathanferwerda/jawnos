// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ===========================================================================
// The Sheet dialog: staff notation + guitar chord charts from the note chart
// ===========================================================================
// The invisible chart kept beside the song is rendered server-side (staff
// notation, guitar chord diagrams, MusicXML) by Domain::StudioSheet, and this
// dialog shows the SVG and offers downloads. The button is inserted beside
// Media on the layout bar so the template and its styles belong to this part
// instead of the Studio markup.

var studioSheetPayload = null;
var studioSheetInstalling = false;

function studioSheetText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioSheetCurrentChart() {
	if (typeof mixer === 'undefined' || !mixer) { return null; }
	if (mixer['admin'] && mixer['admin']['note_chart'] && typeof mixer['admin']['note_chart'] === 'object') {
		return mixer['admin']['note_chart'];
	}
	return null;
}

function studioSheetCurrentSong() {
	var song = { bpm: 120, sig: '4/4', key: '', title: 'Studio take', uuid: '' };
	if (typeof mixer !== 'undefined' && mixer && mixer['time']) {
		var bpm = Number(mixer['time']['bpm']);
		if (isFinite(bpm) && bpm >= 20 && bpm <= 400) { song.bpm = bpm; }
		if (mixer['time']['sig']) { song.sig = String(mixer['time']['sig']); }
		if (mixer['time']['key']) { song.key = String(mixer['time']['key']); }
	}
	if (typeof studioDom === 'function') {
		var title = String(studioDom('#studio').attr('name') || '').trim();
		if (title) { song.title = title; }
		var uuid = String(studioDom('#studio').attr('uuid') || '');
		if (uuid && uuid !== 'undefined') { song.uuid = uuid; }
	}
	return song;
}

function studioSheetInstall() {
	if (studioSheetInstalling || typeof $ === 'undefined' || !$) { return; }
	studioSheetInstalling = true;
	try {
		var bar = $('#studio_layout_bar');
		if (!bar.length) { return; }
		if (!$('#studio_sheet').length) {
			var button = $('<button id="studio_sheet" class="hover" aria-expanded="false"></button>')
				.attr('hint', studioSheetText('Show the sheet music and guitar chords'))
				.text(studioSheetText('Sheet'));
			var anchor = $('#studio_media');
			if (anchor.length) { anchor.after(button); }
			else { bar.append(button); }
		}
		if (!$('#studio_sheet_dialog').length) {
			var dialog = $('<div id="studio_sheet_dialog" class="studio_dialog studio_sheet_dialog" style="display:none;" role="dialog" aria-modal="true" aria-label="Sheet music"></div>');
			dialog.css({ width: 'min(96vw, 1080px)', maxHeight: '92vh', padding: '0' });
			var head = $('<div class="studio_dialog_bar"></div>');
			head.append($('<b></b>').text(studioSheetText('Sheet music')));
			var actions = $('<span class="studio_sheet_actions" style="margin-left:auto;display:inline-flex;gap:4px;"></span>');
			actions.append($('<button id="studio_sheet_download_svg" class="hover"></button>')
				.attr('hint', studioSheetText('Download staff notation and guitar chord charts as SVG'))
				.text(studioSheetText('SVG')));
			actions.append($('<button id="studio_sheet_download_xml" class="hover"></button>')
				.attr('hint', studioSheetText('Download the MusicXML score'))
				.text(studioSheetText('MusicXML')));
			actions.append($('<button id="studio_sheet_close" class="hover"></button>')
				.attr('hint', studioSheetText('Close the sheet music'))
				.text(studioSheetText('Close')));
			head.append(actions);
			dialog.append(head);
			dialog.append($('<div id="studio_sheet_status" class="studio_sheet_status" role="status" aria-live="polite"></div>')
				.css({ padding: '4px 10px', fontStyle: 'italic', opacity: '.8' }));
			dialog.append($('<div id="studio_sheet_body" class="studio_dialog_list studio_sheet_body"></div>')
				.css({ overflow: 'auto', padding: '8px', background: '#fff' }));
			var host = $('.wind[app="studio"]').first();
			if (host.length) { host.append(dialog); } else { $('body').append(dialog); }
		}
	}
	finally { studioSheetInstalling = false; }
}

function studioSheetShow(el) {
	studioSheetInstall();
	if (typeof studioWindowActivate === 'function') { studioWindowActivate(el); }
	var dialog = $('#studio_sheet_dialog');
	if (!dialog.length) { return; }
	dialog.show();
	$('#studio_sheet').attr('aria-expanded', 'true');
	var body = $('#studio_sheet_body');
	var status = $('#studio_sheet_status');
	body.empty();
	status.text(studioSheetText('Reading the note chart...'));
	var song = studioSheetCurrentSong();
	var chart = studioSheetCurrentChart();
	var data = { format: 'json', bpm: song.bpm, sig: song.sig, title: song.title };
	if (song.key) { data.key = song.key; }
	if (song.uuid) { data.uuid = song.uuid; }
	if (chart) { data.chart_json = JSON.stringify(chart); }
	studioSheetPayload = null;
	$.ajax({
		url: '/manager/studio/sheet',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (answer) {
			answer = answer || {};
			if (answer.ok !== true || !answer.svg) {
				status.text(answer.error || studioSheetText('There is no note chart to draw yet. Record a take first.'));
				return;
			}
			studioSheetPayload = answer;
			body.html(answer.svg);
			$('#studio_sheet_download_xml').prop('disabled', !answer.musicxml);
			var prog = (answer.progression && answer.progression.length)
				? ' \u00b7 ' + answer.progression.join(' | ') : '';
			status.text((answer.description || studioSheetText('Sheet music')) + prog);
		},
		error: function (xhr) {
			var answer = xhr && xhr.responseJSON;
			status.text((answer && answer.error) || studioSheetText('The sheet music could not be read.'));
		}
	});
}

function studioSheetHide() {
	var dialog = $('#studio_sheet_dialog');
	if (!dialog.length || !dialog.is(':visible')) { return; }
	dialog.hide();
	$('#studio_sheet').attr('aria-expanded', 'false');
}

function studioSheetDownload(kind) {
	if (!studioSheetPayload) { return; }
	var text = kind === 'musicxml' ? studioSheetPayload.musicxml : studioSheetPayload.svg;
	if (!text) { return; }
	var type = kind === 'musicxml' ? 'application/vnd.recordare.musicxml+xml' : 'image/svg+xml';
	var ext = kind === 'musicxml' ? '.musicxml' : '.svg';
	var title = (studioSheetPayload.sheet && studioSheetPayload.sheet.title) || 'studio-sheet';
	var safe = String(title).replace(/[^A-Za-z0-9._-]+/g, '-').replace(/^-+|-+$/g, '') || 'studio-sheet';
	var blob = null;
	try { blob = new Blob([ text ], { type: type + ';charset=utf-8' }); } catch (e) { blob = null; }
	if (!blob || typeof URL === 'undefined' || !URL.createObjectURL) { return; }
	var url = URL.createObjectURL(blob);
	var anchor = document.createElement('a');
	anchor.href = url;
	anchor.download = safe + ext;
	anchor.style.display = 'none';
	document.body.appendChild(anchor);
	anchor.click();
	setTimeout(function () {
		if (anchor.parentNode) { anchor.parentNode.removeChild(anchor); }
		try { URL.revokeObjectURL(url); } catch (e) {}
	}, 500);
}

if (typeof $ !== 'undefined' && $) {
	studioSheetInstall();
	$(studioSheetInstall);
	setTimeout(studioSheetInstall, 250);
	$(document).on('click', '#studio_sheet', function (e) {
		e.preventDefault();
		var dialog = $('#studio_sheet_dialog');
		if (dialog.length && dialog.is(':visible')) { studioSheetHide(); }
		else { studioSheetShow(this); }
	});
	$(document).on('click', '#studio_sheet_close', function (e) {
		e.preventDefault();
		studioSheetHide();
	});
	$(document).on('click', '#studio_sheet_download_svg', function (e) {
		e.preventDefault();
		studioSheetDownload('svg');
	});
	$(document).on('click', '#studio_sheet_download_xml', function (e) {
		e.preventDefault();
		studioSheetDownload('musicxml');
	});
	$(document).on('keydown', function (e) {
		if (e && (e.key === 'Escape' || e.keyCode === 27)) { studioSheetHide(); }
	});
}

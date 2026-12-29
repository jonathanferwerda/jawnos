// The Studio AI panel (job 00000580, bridge job 00000645): a chat dock in
// Studio. Asking posts to /manager/studio/ai/ask, which answers as the Guide
// role with this song's state as context and, when the model proposes control
// changes, stores the validated batch as a proposal token. The dock shows the
// proposal as a tool card; Apply confirms it through /manager/studio/ai/command
// and Undo posts the server undo token back. Configure holds the auto-apply
// toggle (DEFAULT ON, owner decision: proposed changes apply unless the
// musician turns it off) and the shared model picker, which defaults to the
// Guide model. The dock markup is templates/studio/ai_panel.html.ep; this part
// only wires it and adds the AI button beside Media on the layout bar.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

var studioAiInstalling = false;
var studioAiUndoToken = '';
var studioAiGenConfirmedFor = '';

function studioAiText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioAiAutoApply() {
	var box = $('#stai-auto');
	if (box.length) { return box.prop('checked'); }
	try { return localStorage.getItem('studio_ai_autoapply') !== '0'; } catch (e) { return true; }
}

function studioAiRow(kind, text) {
	var log = $('#stai-log');
	var row = $('<div class="stai_row"></div>').attr('data-kind', kind).text(text);
	row.appendTo(log);
	log.scrollTop(log.prop('scrollHeight'));
	return row;
}

function studioAiInstall() {
	if (studioAiInstalling || typeof $ === 'undefined' || !$) { return; }
	studioAiInstalling = true;
	try {
		var bar = $('#studio_layout_bar');
		if (!bar.length || !$('#stai-dock').length) { return; }
		if (!$('#studio_ai').length) {
			var button = $('<button id="studio_ai" class="hover" aria-expanded="false"></button>')
				.attr('hint', studioAiText('Ask the Studio assistant about this song'))
				.text(studioAiText('AI'));
			var anchor = $('#studio_sheet').length ? $('#studio_sheet') : $('#studio_media');
			if (anchor.length) { anchor.after(button); }
			else { bar.append(button); }
		}
		try {
			var saved = localStorage.getItem('studio_ai_autoapply');
			if (saved !== null) { $('#stai-auto').prop('checked', saved !== '0'); }
		} catch (e) {}
		if (typeof window.jawnosModelPickerScan === 'function') {
			window.jawnosModelPickerScan($('#stai-model')[0]);
		}
	}
	finally { studioAiInstalling = false; }
}

function studioAiOpen() {
	studioAiInstall();
	var dock = $('#stai-dock');
	dock.addClass('open');
	$('#studio_ai').attr('aria-expanded', 'true');
	if (!$('#stai-log').children().length) {
		studioAiRow('answer', studioAiText('Ask about this song: its key, a bass line, the tempo, or a change to the arrangement. Proposed changes show as a card you can Apply or Reject.'));
	}
	setTimeout(function() { $('#stai-ask').focus(); }, 50);
}

function studioAiClose() {
	$('#stai-dock').removeClass('open');
	$('#studio_ai').attr('aria-expanded', 'false');
}

function studioAiCommand(payload, done) {
	$.ajax({
		url: '/manager/studio/ai/command',
		type: 'POST',
		dataType: 'json',
		contentType: 'application/json',
		data: JSON.stringify(payload),
		success: function(r) { done(r || {}); },
		error: function(xhr) {
			var r = {};
			try { r = JSON.parse(xhr && xhr.responseText || '{}'); } catch (e) {}
			done(r);
		}
	});
}

function studioAiShowUndo(token) {
	studioAiUndoToken = token || '';
	$('#stai-undo').css('display', studioAiUndoToken ? '' : 'none');
}

function studioAiApplyProposal(card, proposed, auto) {
	if (!proposed || !proposed.token) {
		card.append($('<div></div>').text(studioAiText('This proposal has no token to apply.')));
		return;
	}
	studioAiCommand({ mode: 'confirm', token: proposed.token }, function(r) {
		if (r && r.ok) {
			card.append($('<div></div>').text(auto ? studioAiText('Applied (auto-apply is on).') : studioAiText('Applied.')));
			if (r.undo_token) { studioAiShowUndo(r.undo_token); }
		}
		else {
			card.append($('<div></div>').text((r && r.error) || studioAiText('The change could not be applied.')));
		}
		$('#stai-log').scrollTop($('#stai-log').prop('scrollHeight'));
	});
	card.find('.stai_apply,.stai_reject').prop('disabled', true);
}

function studioAiCard(proposed) {
	var cmds = (proposed && proposed.commands) || [];
	var summary = cmds.map(function(c) {
		var s = c.op || '?';
		if (c.action) { s += ' ' + c.action; }
		if (c.op === 'param.set') { s += ' ' + c.name; }
		if (c.bpm !== undefined) { s += ' bpm=' + c.bpm; }
		return s;
	}).join('\n');
	var card = studioAiRow('tool', studioAiText('Proposed change') + (proposed && proposed.needs_confirm ? studioAiText(' (replaces the running plan)') : '') + ':\n' + summary);
	var apply = $('<button class="hover stai_apply" type="button"></button>').text(studioAiText('Apply'));
	var reject = $('<button class="hover stai_reject" type="button"></button>').text(studioAiText('Reject'));
	apply.on('click', function() { studioAiApplyProposal(card, proposed, false); });
	reject.on('click', function() {
		apply.prop('disabled', true); reject.prop('disabled', true);
		studioAiCommand({ mode: 'reject', token: proposed.token }, function() {
			card.append($('<div></div>').text(studioAiText('Rejected.')));
		});
	});
	card.append($('<div></div>').append(apply).append(' ').append(reject));
	if (studioAiAutoApply()) { studioAiApplyProposal(card, proposed, true); }
	return card;
}

function studioAiSend() {
	var input = $('#stai-ask');
	var q = String(input.val() || '').replace(/^\s+|\s+$/g, '');
	if (!q) { input.focus(); return; }
	input.val('');
	studioAiRow('ask', q);
	var thinking = studioAiRow('answer', studioAiText('Thinking…'));
	$('#stai-send').prop('disabled', true);
	$.ajax({
		url: '/manager/studio/ai/ask',
		type: 'POST',
		dataType: 'json',
		data: { question: q, model: $('#stai-model').val() || '', timestamp: Date.now() },
		success: function(r) {
			r = r || {};
			if (r.answer) { thinking.text(String(r.answer)); }
			else { thinking.attr('data-kind', 'error').text(String(r.error || studioAiText('The Studio assistant returned no answer.'))); }
			if (r.proposed) { studioAiCard(r.proposed); }
			else if (r.commands_error) { studioAiRow('error', String(r.commands_error)); }
		},
		error: function(xhr) {
			var msg = studioAiText('The Studio assistant could not be reached.');
			try { var r = JSON.parse(xhr && xhr.responseText || '{}'); if (r && r.error) { msg = String(r.error); } } catch (e) {}
			thinking.attr('data-kind', 'error').text(msg);
		},
		complete: function() { $('#stai-send').prop('disabled', false); }
	});
}

// Media generation (job 00000578): the prompt is the ask box text. A paid
// model answers needs_confirm first and the card asks before anything is
// spent; then the job is polled and the finished file adopted onto a track
// through the same take shape the Media import returns.
function studioAiGenerateAdopt(job, row) {
	$.ajax({
		url: '/manager/studio/ai/generate/adopt', type: 'POST', dataType: 'json',
		data: { job: job },
		success: function(r) {
			r = r || {};
			if (r.ok && r.src && typeof studioMediaAddTake === 'function') {
				studioMediaAddTake(r, undefined);
				row.text(studioAiText('Generated track added to the song.'));
			}
			else if (r.ok && r.src) {
				row.text(studioAiText('Generated: ') + r.src);
			}
			else { row.attr('data-kind', 'error').text(String(r.error || studioAiText('The generated file could not be added.'))); }
		},
		error: function() { row.attr('data-kind', 'error').text(studioAiText('The generated file could not be added.')); }
	});
}

function studioAiGeneratePoll(job, row, tries) {
	$.ajax({
		url: '/manager/studio/ai/generate/status', type: 'GET', dataType: 'json',
		data: { job: job },
		success: function(r) {
			r = r || {};
			if (r.state === 'done') { studioAiGenerateAdopt(job, row); }
			else if (r.state === 'failed') {
				row.attr('data-kind', 'error').text(String(r.error || studioAiText('Generation failed.')));
			}
			else if (tries > 120) {
				row.attr('data-kind', 'error').text(studioAiText('Generation is taking unusually long; check back in a moment.'));
			}
			else {
				row.text(studioAiText('Generating…') + ' (' + (r.state || 'queued') + ')');
				setTimeout(function() { studioAiGeneratePoll(job, row, tries + 1); }, 4000);
			}
		},
		error: function() {
			if (tries <= 120) { setTimeout(function() { studioAiGeneratePoll(job, row, tries + 1); }, 4000); }
		}
	});
}

function studioAiGenerateStart(payload, row) {
	$.ajax({
		url: '/manager/studio/ai/generate', type: 'POST', dataType: 'json',
		contentType: 'application/json', data: JSON.stringify(payload),
		success: function(r) {
			r = r || {};
			if (r.needs_confirm) {
				row.text(studioAiText('This generation model is paid') + ' (' + (r.model || '') + '). ' + studioAiText('Press Generate again to spend on it.'));
				row.attr('data-kind', 'tool');
				studioAiGenConfirmedFor = payload.kind + ':' + payload.prompt;
			}
			else if (r.ok && r.job) {
				row.text(studioAiText('Generating…') + ' (' + (r.model || '') + ')');
				studioAiGeneratePoll(r.job, row, 0);
			}
			else { row.attr('data-kind', 'error').text(String(r.error || studioAiText('Generation could not start.'))); }
		},
		error: function(xhr) {
			var msg = studioAiText('Generation could not start.');
			try { var r = JSON.parse(xhr && xhr.responseText || '{}'); if (r && r.error) { msg = String(r.error); } } catch (e) {}
			row.attr('data-kind', 'error').text(msg);
		}
	});
}

function studioAiGenerate() {
	var input = $('#stai-ask');
	var prompt = String(input.val() || '').replace(/^\s+|\s+$/g, '');
	if (!prompt) {
		studioAiRow('error', studioAiText('Type what to generate in the ask box first, then press Generate into a track.'));
		input.focus();
		return;
	}
	var kind = $('#stai-gen-kind').val() || 'audio';
	var row = studioAiRow('answer', studioAiText('Generating…'));
	var payload = { kind: kind, prompt: prompt, model: $('#stai-model').val() || '', confirm: 0 };
	if (studioAiGenConfirmedFor === kind + ':' + prompt) { payload.confirm = 1; studioAiGenConfirmedFor = ''; }
	studioAiGenerateStart(payload, row);
}

if (typeof $ !== 'undefined' && $) {
	studioAiInstall();
	$(studioAiInstall);
	setTimeout(studioAiInstall, 250);
	$(document).on('click', '#studio_ai', function(e) {
		e.preventDefault();
		if ($('#stai-dock').hasClass('open')) { studioAiClose(); }
		else { studioAiOpen(); }
	});
	$(document).on('click', '#stai_close', function() { studioAiClose(); });
	$(document).on('click', '#stai_configure', function() { $('#stai-config').toggleClass('open'); });
	$(document).on('change', '#stai-auto', function() {
		try { localStorage.setItem('studio_ai_autoapply', $(this).prop('checked') ? '1' : '0'); } catch (e) {}
	});
	$(document).on('click', '#stai-send', function() { studioAiSend(); });
	$(document).on('click', '#stai-generate', function() { studioAiGenerate(); });
	$(document).on('keydown', '#stai-ask', function(e) {
		if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); studioAiSend(); }
		else if (e.key === 'Escape') { studioAiClose(); }
	});
	$(document).on('click', '#stai-undo', function() {
		if (!studioAiUndoToken) { return; }
		var token = studioAiUndoToken;
		studioAiShowUndo('');
		studioAiCommand({ mode: 'undo', token: token }, function(r) {
			studioAiRow(r && r.ok ? 'answer' : 'error',
				(r && r.ok) ? studioAiText('Undone.') : ((r && r.error) || studioAiText('Nothing was undone.')));
		});
	});
}

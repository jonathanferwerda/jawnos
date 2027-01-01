// Design consultant chat dock (slice 9, moved to the bottom of the Design
// stage by the layout rework): the AI chat panel sits under the 2D/3D stage
// with a visible chat log. The consultant reads the structured design document
// (never a screenshot) and answers with a JSON plan of design operations. The
// panel validates the plan on the server, lists each operation with its summary
// and any verify-with-a-professional badge, and plays the operations back ONE
// AT A TIME on an undo stack: each applied operation snapshots the document
// first, saves it through designSave and calls the consultant's apply op. A
// derived value is never written here: the consultant's plan validation refuses
// it and the plan carries no derived output edits.

var designConsultantState = {
	ready: false,
	plan: null,
	pending: [],
	undo: [],
	model: '',
	role: '',
	busy: false
};

function designConsultantT(text) {
	return (typeof designT === 'function') ? designT(text) : String(text || '');
}

function designConsultantEscape(value) {
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designConsultantPost(request, done) {
	var req = $.extend({}, request || {});
	try {
		if (!req.session && typeof designState !== 'undefined') { req.session = designState.session || ''; }
		if (!req.session && typeof designDoc === 'function') { req.document = designDoc(); }
	}
	catch (e) { /* keep the request as built */ }
	$.ajax({
		url: '/manager/design/consultant',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(req) },
		success: function (response) {
			if (response && typeof response === 'object') { done(response); }
			else { done({ ok: 0, error: 'bad_response', message: designConsultantT('The consultant answered nothing usable.') }); }
		},
		error: function () {
			done({ ok: 0, error: 'consultant_unavailable', message: designConsultantT('The consultant route is not available.') });
		}
	});
}

function designConsultantSay(text) {
	var el = document.getElementById('design_consultant_status');
	if (el) { el.textContent = String(text || ''); }
}

// Append one row to the chat log at the bottom of the Design stage and scroll
// it into view. Kinds: ask (the person's prompt), answer (a reply or status),
// plan (a proposed operation applied/undone) and error.
function designConsultantLog(kind, text) {
	var log = document.getElementById('design_consultant_log');
	if (!log) { designConsultantSay(text); return null; }
	var row = document.createElement('div');
	row.className = 'design_chat_row ' + String(kind || 'answer');
	row.setAttribute('data-kind', String(kind || 'answer'));
	row.textContent = String(text == null ? '' : text);
	log.appendChild(row);
	log.scrollTop = log.scrollHeight;
	return row;
}

function designConsultantEnsure() {
	if (designConsultantState.ready) { return; }
	var log = document.getElementById('design_consultant_log');
	if (!log) {
		var chat = document.getElementById('design_chat');
		if (chat) {
			log = document.createElement('div');
			log.id = 'design_consultant_log';
			log.className = 'design_chat_log';
			log.setAttribute('aria-live', 'polite');
			chat.appendChild(log);
		}
	}
	if (!log) { return; }
	designConsultantState.ready = true;
	if (!log.children.length) {
		designConsultantLog('answer', designConsultantT('Ask about the design or propose a change. Proposed operations appear here to review, apply one at a time, or undo.'));
	}
	designConsultantLoadNotes();
}

function designConsultantLoadNotes() {
	designConsultantPost({ op: 'tools' }, function (response) {
		if (!response || !response.ok) { return; }
		designConsultantState.role = response.role || '';
		designConsultantState.model = response.model || '';
		var notes = document.getElementById('design_consultant_notes');
		if (notes) { notes.textContent = (response.safety || '') + ' ' + (response.privacy || ''); }
		designConsultantSay(designConsultantT('Role') + ': ' + (response.role || '') + (response.model ? ' (' + response.model + ')' : ''));
	});
}

function designConsultantAsk() {
	var box = document.getElementById('design_consultant_prompt');
	var question = box ? String(box.value || '').trim() : '';
	if (!question) { designConsultantSay(designConsultantT('Type a question first.')); return; }
	if (designConsultantState.busy) { return; }
	designConsultantEnsure();
	designConsultantState.busy = true;
	designConsultantLog('ask', question);
	if (box) { box.value = ''; }
	var thinking = designConsultantLog('answer', designConsultantT('Asking') + ' ' + (designConsultantState.model || designConsultantState.role || '...'));
	designConsultantSay(designConsultantT('Asking') + ' ' + (designConsultantState.model || designConsultantState.role || '...'));
	designConsultantPost({ op: 'ask', question: question }, function (response) {
		designConsultantState.busy = false;
		if (!response) {
			if (thinking) { thinking.className = 'design_chat_row error'; thinking.textContent = designConsultantT('No answer.'); }
			designConsultantSay(designConsultantT('No answer.'));
			return;
		}
		if (response.model) { designConsultantState.model = response.model; }
		if (response.role) { designConsultantState.role = response.role; }
		if (!response.ok) {
			var why = response.message || response.error || designConsultantT('The consultant refused the plan.');
			if (thinking) { thinking.className = 'design_chat_row error'; thinking.textContent = String(why); }
			designConsultantSay(why);
			designConsultantRenderPlan(response.plan || null);
			return;
		}
		designConsultantState.plan = response.plan || null;
		designConsultantState.pending = (response.plan && response.plan.ops) ? response.plan.ops.slice() : [];
		var text = (response.explanation || response.reply || '');
		var line = (response.model ? response.model + ': ' : '') + String(text);
		if (thinking) { thinking.textContent = line; }
		designConsultantSay(line.slice(0, 220));
		designConsultantRenderPlan(response.plan);
		if (response.plan && response.plan.safety) {
			var notes = document.getElementById('design_consultant_notes');
			if (notes) { notes.textContent = response.plan.safety + ' ' + (response.privacy || ''); }
		}
	});
}

function designConsultantRenderPlan(plan) {
	var host = document.getElementById('design_consultant_plan');
	if (!host) { return; }
	host.innerHTML = '';
	if (!plan || !plan.ops || !plan.ops.length) {
		if (plan && plan.errors && plan.errors.length) {
			var errs = plan.errors.map(function (e) { return (e.index || '') + ': ' + (e.message || e.error || ''); }).join('\n');
			host.innerHTML = '<div class="design_hint_line">' + designConsultantEscape(errs) + '</div>';
		}
		return;
	}
	var head = document.createElement('div');
	head.className = 'design_consultant_head';
	head.textContent = designConsultantT('Proposed operations') + ' (' + plan.ops.length + ')';
	host.appendChild(head);
	plan.ops.forEach(function (op, i) {
		var row = document.createElement('div');
		row.className = 'design_consultant_op';
		var label = document.createElement('div');
		label.className = 'design_consultant_op_text';
		label.textContent = (i + 1) + '. ' + (op.summary || op.op || '') + (op.verify ? ' \u26a0 ' + designConsultantT('verify with a professional') : '');
		row.appendChild(label);
		var btn = document.createElement('button');
		btn.className = 'button design_consultant_apply hover';
		btn.setAttribute('data-index', String(i));
		btn.textContent = designConsultantT('Apply');
		row.appendChild(btn);
		host.appendChild(row);
	});
	var all = document.createElement('button');
	all.className = 'button design_consultant_apply_all hover';
	all.textContent = designConsultantT('Apply all one by one');
	host.appendChild(all);
	var reject = document.createElement('button');
	reject.className = 'button design_consultant_reject hover';
	reject.textContent = designConsultantT('Discard plan');
	host.appendChild(reject);
}

function designConsultantSnapshot() {
	try {
		return JSON.parse(JSON.stringify((typeof designDoc === 'function') ? designDoc() : {}));
	}
	catch (e) { return null; }
}

function designConsultantApplyAt(index) {
	if (designConsultantState.busy) { return; }
	var plan = designConsultantState.plan;
	if (!plan || !plan.ops || !plan.ops[index]) { return; }
	var op = plan.ops[index];
	designConsultantState.busy = true;
	designConsultantEnsure();
	designConsultantPost({ op: 'apply', operation: op }, function (response) {
		designConsultantState.busy = false;
		if (!response || !response.ok) {
			var why = (response && (response.message || response.error)) || designConsultantT('The operation was refused.');
			designConsultantSay(why);
			designConsultantLog('error', why);
			return;
		}
		designConsultantState.undo.push(designConsultantSnapshot());
		if (response.document && typeof designState !== 'undefined') { designState.doc = response.document; }
		if (typeof designSave === 'function') { try { designSave(); } catch (e) { /* saved on the next Save */ } }
		plan.ops.splice(index, 1);
		designConsultantState.plan = plan;
		designConsultantRenderPlan(plan);
		var summary = (response.summary || op.summary || '') + (response.verify ? ' \u2014 ' + designConsultantT('verify with a professional') : '');
		designConsultantSay(summary);
		designConsultantLog('plan', designConsultantT('Applied') + ': ' + summary);
		if (typeof designAnalysisRefresh === 'function') { try { designAnalysisRefresh(); } catch (e) { /* ignore */ } }
		if (typeof designDrawSketch === 'function') { try { designDrawSketch(); } catch (e) { /* ignore */ } }
	});
}

function designConsultantApplyAll(index) {
	var plan = designConsultantState.plan;
	if (!plan || !plan.ops || !plan.ops.length) { return; }
	var i = (typeof index === 'number') ? index : 0;
	designConsultantApplyAt(i);
	setTimeout(function () {
		if (designConsultantState.plan && designConsultantState.plan.ops && designConsultantState.plan.ops.length) {
			designConsultantApplyAll(0);
		}
	}, 700);
}

function designConsultantUndo() {
	if (!designConsultantState.undo.length) {
		designConsultantSay(designConsultantT('Nothing to undo.'));
		return;
	}
	var prev = designConsultantState.undo.pop();
	if (prev && typeof designState !== 'undefined') {
		designState.doc = prev;
		if (typeof designSave === 'function') { try { designSave(); } catch (e) { /* ignore */ } }
		if (typeof designDrawSketch === 'function') { try { designDrawSketch(); } catch (e) { /* ignore */ } }
		if (typeof designAnalysisRefresh === 'function') { try { designAnalysisRefresh(); } catch (e) { /* ignore */ } }
		designConsultantSay(designConsultantT('Undone.'));
		designConsultantLog('plan', designConsultantT('Undone.'));
	}
}

function designConsultantInit() {
	if (typeof $ === 'undefined' || !$('#design').length) { return; }
	designConsultantEnsure();
}

$(document).on('click', '.design_consultant_ask', function () { designConsultantAsk(); });
$(document).on('click', '.design_consultant_apply', function () {
	designConsultantApplyAt(parseInt($(this).attr('data-index'), 10) || 0);
});
$(document).on('click', '.design_consultant_apply_all', function () { designConsultantApplyAll(0); });
$(document).on('click', '.design_consultant_reject', function () {
	designConsultantState.plan = null;
	designConsultantRenderPlan(null);
	designConsultantSay(designConsultantT('Plan discarded.'));
	designConsultantLog('answer', designConsultantT('Plan discarded.'));
});
$(document).on('click', '.design_consultant_undo', function () { designConsultantUndo(); });

if (typeof designInit === 'function' && !designInit.designConsultantWrapped) {
	var _designConsultantBaseInit = designInit;
	designInit = function () {
		var out = _designConsultantBaseInit.apply(this, arguments);
		designConsultantInit();
		return out;
	};
	designInit.designConsultantWrapped = true;
}
if (typeof $ === 'function') {
	$(function () { designConsultantInit(); });
}

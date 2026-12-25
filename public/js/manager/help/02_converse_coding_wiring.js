// Words that are mostly the reply the machine just spoke are the speaker's,
// not the person's: a conversation's mic reopens while Piper may still be
// talking, so without this the guide transcribes itself. A genuine trailing
// run (three or more words that are not in the reply) is kept - that is the
// person speaking over the tail.
function jawnEchoCheck(text, mine) {
	var out = { echo: false, text: text };
	if (!mine || !text) { return out; }
	var clean = function (s) { return String(s).toLowerCase().replace(/[^a-z0-9' ]+/g, ' ').split(/\s+/).filter(Boolean); };
	var words = clean(text);
	if (words.length < 3) { return out; }
	var mine_set = {};
	clean(mine).forEach(function (w) { mine_set[w] = 1; });
	var hits = 0;
	words.forEach(function (w) { if (mine_set[w]) { hits++; } });
	if ((hits / words.length) < 0.75) { return out; }
	var trailing = 0;
	for (var i = words.length - 1; i >= 0; i--) { if (!mine_set[words[i]]) { trailing++; } else { break; } }
	if (trailing >= 3) { out.text = words.slice(words.length - trailing).join(' '); return out; }
	out.echo = true;
	return out;
}

// The canonical no-usable-speech line, mirrored from manager_help.pm's
// help_voice_no_speech_line: aimed at the clip, never the person's speech.
function helpVoiceNoSpeechLine() {
	return "You're just mumbling — no usable words in that clip. Try again, or type it.";
}

function jawnClipSend(blob, opts) {
	opts = opts || {};
	// diagnosing a clip that arrives empty: the same switch the room reader uses
	try {
		if (localStorage.getItem('jawn_room_debug') == 'on') {
			console.log('[clip] from=' + (jawn_clip.last_from || 'media') + ' type=' + (blob ? blob.type : 'none')
				+ ' size=' + (blob ? blob.size : 0) + ' chunks=' + ((jawn_clip.chunks || []).length));
		}
	} catch (e) {}
	if (!blob || !blob.size) { if (opts.status) { opts.status('That clip was empty. Press the mic and try again, or type it.'); } if (opts.onFail) { opts.onFail('empty'); } return; }
	// A caller that wants the clip itself (the Health window's voice enrolment)
	// takes it here instead of sending it for a transcript.
	if (typeof opts.onBlob === 'function') { opts.onBlob(blob); return; }
	if (!opts.provisional && opts.status) { opts.status('Transcribing…'); }
	$.ajax({
		url: '/manager/help/listen' + (opts.provisional ? '?provisional=1' : ''),
		type: 'POST',
		data: blob,
		processData: false,
		contentType: 'application/octet-stream',
		success: function (r) {
			if (!r || r.error || !r.text) {
				if (r && (r.refused === 'only_me' || r.gate === 0)) {
					if (opts.status) { opts.status(r.error || 'That voice did not pass the only-me check.'); }
					if (opts.onFail) { opts.onFail('only_me'); }
					return;
				}
				// A final request that failed after real rolling words were already
				// read: keep those words rather than lose the turn. A provisional
				// send has no fallback of its own.
				var live = String(opts.liveTranscript || '').replace(/^\s+|\s+$/g, '');
				if (!opts.provisional && live) {
					if (opts.onText) { opts.onText(live); }
					return;
				}
				if (opts.status) { opts.status((r && r.error) || helpVoiceNoSpeechLine()); }
				if (opts.onFail) { opts.onFail('unreadable'); }
				return;
			}
			var said = r.text;
			if (opts.selfWords) {
				var verdict = jawnEchoCheck(said, opts.selfWords);
				if (verdict.echo) { if (opts.onEcho) { opts.onEcho(); } return; }
				said = verdict.text;
			}
			// The final read can be a fragment ("Q") where the rolling words were
			// the person's sentence; the composer already showed them, so keep them.
			if (typeof jawnBetterTranscript == 'function') { said = jawnBetterTranscript(said, opts.liveTranscript); }
			if (opts.onText) { opts.onText(said); }
		},
		error: function () { if (opts.status) { opts.status('I could not reach the transcription service. Try again, or type it.'); } if (opts.onFail) { opts.onFail('network'); } }
	});
}

function helpListenToggle(onText, el) {
	var win = helpWindowFor(el);
	if (win.length) { helpActiveWindow = win; }
	if (jawnClipListening()) { jawnClipStop(); return; }
	// Dictation starts here: open (or extend) the bounded camera session so the
	// eyes are sampled for the turn that follows.
	if (typeof window.jawnosFaceTurnSession === 'function') { window.jawnosFaceTurnSession(); }
	if (typeof jawnSpeechOemListening === 'function' && jawnSpeechOemListening()) { jawnSpeechOemStop(); return; }
	helpShowChat(true, win);
	var fill = onText || function (text) { win.find('.help_question').val(text); };
	var self_words = jawnos_help_talking ? helpLastWords() : '';
	// The recorder path, unchanged: used when the Guide's role is not the
	// phone's recogniser, and whenever that recogniser cannot start.
	var listen_browser = function () {
		jawnClipListen({
			talking: jawnos_help_talking,
			owner: '#help',
			selfWords: self_words,
			onEcho: function () { if (jawnos_help_talking) { helpConversationListen(); } },
			onText: fill,
			onProvisional: function (text) {
				if (!text) { return; }
				var box = win.find('.help_question');
				if (box.length && !$.trim(box.val() || '')) { box.val(text); }
			},
			status: function (msg) { helpChatAdd('step', msg); },
			onFail: function (reason) { if (jawnos_help_talking && reason !== 'microphone' && reason !== 'no microphone') { helpConversationListen(); } },
			onstart: function () { win.find('.help_ask').text('Stop'); },
			onend: function () { win.find('.help_ask').text('Send'); }
		});
	};
	var service = win.find('.help_question').attr('data-transcribe-service') || '';
	if (typeof jawnSpeechOemReady === 'function' && jawnSpeechOemReady(service)) {
		// The phone's recogniser returns text, not audio: no audio clip for Plat, no
		// punctuation pass and no clip kept. The final phrase reaches the same
		// callback the recorder's transcript uses.
		var owner = {
			lang: String(window.jawnos_lang_code || 'en-US'),
			restart: false,
			onListening: function () { win.find('.help_ask').text('Stop'); },
			onStopped: function () { win.find('.help_ask').text('Send'); },
			onPartial: function (text) {
				// while the Guide is answering, the mic would only show its own
				// voice; the final has the echo check, the interim words do not
				if (self_words || !text) { return; }
				win.find('.help_question').val(text);
			},
			onFinal: function (text) {
				jawnSpeechOemStop(owner);
				var verdict = self_words ? jawnEchoCheck(text, self_words) : { echo: false, text: text };
				if (verdict.echo) { if (jawnos_help_talking) { helpConversationListen(); } return; }
				fill(verdict.text);
			},
			onError: function () {
				// the phone could not hear: finish this press with the recorder
				win.find('.help_ask').text('Send');
				listen_browser();
			}
		};
		if (jawnSpeechOemStart(owner)) { win.find('.help_ask').text('Stop'); return; }
		win.find('.help_ask').text('Send');
	}
	listen_browser();
}

// ---- conversation mode ----------------------------------------------------
// The guide as a conversationalist: once the mic is open, it comes back after
// each answer and each utterance is the next turn of the same thread, until
// "bye jawn" (or the End button) closes it. No wake phrase gates it - pressing
// Converse (or an empty Send) simply starts listening.
var jawnos_help_talking = false;
var jawnos_help_converse_timer = null;
// A breath mid-sentence held for the next clip, as in the associate
// (thejawnSpeechIncomplete, slice 10): joined before it becomes a turn.
var jawnos_help_held_words = '';
var jawnos_help_held_segments = 0;

function helpConversationBye(q) {
	return /^(?:bye|goodbye|good ?night|that'?s all|that is all|we'?re done)[,!. ]+jawn\b/i.test(q || '');
}

// "New topic" ends the thread but keeps the conversation open: the next thing
// said is read without the previous subject. The spoken brain already rotates
// its conversation key on these words; the screen uses the same whole line so
// that "forget that rule" (a request about a rule) never rotates one.
function helpConversationNewTopic(q) {
	var said = String(q == null ? '' : q).toLowerCase()
		.replace(/[\u2018\u2019]/g, "'")
		.replace(/[^a-z0-9' ]+/g, ' ')
		.replace(/\s+/g, ' ')
		.replace(/^\s+|\s+$/g, '');
	if (!said) { return false; }
	return /^(?:(?:ok|okay|alright|hey jawn|jawn) )?(?:(?:let'?s|lets) )?(?:new (?:topic|conversation|thread)|start (?:over|fresh|again)|fresh (?:start|conversation)|forget (?:that|this|it))(?: (?:please|now))?$/.test(said);
}

// the on-device listener's entry point
function jawnConversationWake() { helpConversationOn(); helpConversationListen(); }
function jawnConversationEnd() { helpConversationEnd(); }

function helpConversationOn() {
	if (jawnos_help_talking) { return; }
	jawnos_help_talking = true;
	jawnos_help_held_words = '';
	jawnos_help_held_segments = 0;
	// a new conversation reads the room afresh
	if (typeof jawnRoomReset === 'function') { jawnRoomReset(); }
	$('#help_converse').text('End').css({ 'border-color': '#e23b3b', 'color': '#e23b3b' }).attr('hint', 'End the conversation');
	helpChatAdd('step', 'Conversation on — I will keep listening after each answer. Press End or say “bye jawn” to stop.');
}

function helpConversationEnd() {
	if (!jawnos_help_talking) { return; }
	jawnos_help_talking = false;
	jawnos_help_held_words = '';
	jawnos_help_held_segments = 0;
	if (jawnos_help_converse_timer) { clearTimeout(jawnos_help_converse_timer); jawnos_help_converse_timer = null; }
	if (jawnClipListening()) { jawnClipStop(true); }
	$('#help_converse').text('Converse').css({ 'border-color': 'var(--line)', 'color': '' })
		.attr('hint', 'Start a spoken conversation: the mic opens again after each answer, so you can just keep talking — press End when you are done, or say “bye jawn”');
	helpChatAdd('guide', 'Alright — I will be here.');
}

// the help guide's own last words, so a conversation's mic can tell the speaker
// from the person
function helpLastWords() {
	for (var i = jawnos_help_chat.length - 1; i >= 0; i--) {
		var m = jawnos_help_chat[i] || {};
		if ((m.role || '') === 'assistant' && m.content && !/^\s*\{/.test(m.content)) { return m.content; }
	}
	return '';
}

function helpConversationListen() {
	if (!jawnos_help_talking) { return; }
	if (jawnos_help_converse_timer) { clearTimeout(jawnos_help_converse_timer); }
	jawnos_help_converse_timer = setTimeout(function () {
		jawnos_help_converse_timer = null;
		if (!jawnos_help_talking) { return; }
		helpListenToggle(function (text) {
			if (!jawnos_help_talking) { return; }
			var q = $.trim(text || '');
			if (!q) { helpConversationListen(); return; }
			if (helpConversationBye(q)) { helpConversationEnd(); return; }
			if (helpConversationNewTopic(q)) { helpConversationStartFresh(); return; }
			/* Join a held segment, as the associate does: a mid-thought
			   pause held open, the next words complete the same turn. */
			var joined = jawnos_help_held_words ? (jawnos_help_held_words + ' ' + q) : q;
			if (jawnos_help_held_segments < 3 && typeof thejawnSpeechIncomplete == 'function' && thejawnSpeechIncomplete(joined)) {
				jawnos_help_held_words = joined;
				jawnos_help_held_segments++;
				helpConversationListen();
				return;
			}
			jawnos_help_held_words = '';
			jawnos_help_held_segments = 0;
			q = joined;
			helpShowChat(true);
			jawnos_help_chat.push({ role: 'user', content: q });
			helpChatAdd('user', q);
			if (jawnos_help_coding) { helpCodingRun(q); return; }
			helpAgentStep(0, null);
		});
		// Zero, not 350 ms: the person starts talking as the answer lands, and
		// the phone's recogniser needs its own warm-up before the first words.
		// Waiting here put that warm-up on top of a dead second.
	}, 0);
}

$(document).on('click', '#help_converse', function () {
	if (jawnos_help_talking) { helpConversationEnd(); }
	else { helpConversationOn(); helpConversationListen(); }
});

// ---- the Help window's own conversation ----------------------------------
// Each Help window keeps its own memory and thread, so two Guide surfaces can
// never read each other's turns. The first Help window keeps the name 'help'
// (the memory and thread an install already has carries on); every additional
// window is named 'help_<instance>' from the window identity it already wears.
// The name is written onto the window root, so a re-render of the window's
// contents (windowMaker replaces only .window_contents) cannot renumber the
// conversation mid-sitting.
function helpConversationId(el) {
	var win = el ? $(el) : $();
	if (win.length) { win = win.closest('.wind[app="help"]'); }
	if (!win.length) {
		// No element was handed in: the Help window in use, else the one with
		// focus, else the first on the desk.
		var active = (helpActiveWindow && helpActiveWindow.length)
			? helpActiveWindow
			: $(document.activeElement).closest('.wind[app="help"]');
		win = active.length ? active : $('.wind[app="help"]').first();
	}
	if (!win.length) { return 'help'; }
	win = win.first();
	var existing = win.attr('data-guide-conversation');
	if (existing) { return existing; }
	// A window already carrying the name is this conversation's first: keep it
	// on the original thread rather than inventing a second name.
	var taken = $('.wind[app="help"]').filter(function () {
		return !!$(this).attr('data-guide-conversation');
	}).length;
	var id = 'help';
	if (taken) {
		var instance = win.attr('data-window-id') || win.attr('timestamp') || win.attr('id') || '';
		if (!instance) {
			instance = 'w' + Date.now().toString(36) + Math.random().toString(36).slice(2, 6);
		}
		id = 'help_' + instance;
	}
	win.attr('data-guide-conversation', id);
	return id;
}

// A fresh thread for this Help window: drop the visible turns and move the
// conversation name on, so the server's memory for the old thread is never
// read into the new subject. The old thread stays in the house's records under
// its own name; this only opens a new one.
var jawnos_help_conversation_epoch = 0;

function helpConversationStartFresh(el) {
	var win = helpWindowFor(el);
	if (win.length) { win = win.closest('.wind[app="help"]'); }
	jawnos_help_chat = [];
	jawnos_help_held_words = '';
	jawnos_help_held_segments = 0;
	jawnos_help_last_staged = null;
	jawnos_help_last_alarm = null;
	if (win.length) {
		helpActiveWindow = win;
		var seed = win.attr('data-window-id') || win.attr('timestamp') || win.attr('id') || 'help';
		jawnos_help_conversation_epoch++;
		win.attr('data-guide-conversation', 'help_' + seed + '_r' + jawnos_help_conversation_epoch);
		win.find('.help_chat_log').empty();
		helpShowChat(true, win);
	}
	helpChatAdd('guide', (typeof jawnosT === 'function') ? jawnosT('Okay, a fresh conversation.') : 'Okay, a fresh conversation.');
	if (jawnos_help_talking) { helpConversationListen(); }
}

// ---- the coding agent ----------------------------------------------------
// When the Coding box is ticked the composer drives the self-healing agent
// behind /manager/coding/heal instead of the screen guide: one bounded run that
// edits the repo, checks it, and ships it, reported step by step.
var jawnos_help_coding = false;

function helpCodingRun(task) {
	helpChatAdd('step', 'Coding — reading and changing the repo…');
	$.ajax({
		url: '/manager/coding/heal',
		type: 'POST',
		dataType: 'json',
		data: { task: task, conversation: helpConversationId() },
		success: function (r) {
			if (!r || r.error) { helpChatAdd('guide', (r && r.error) || 'The coding agent failed.'); return; }
			(r.steps || []).forEach(function (s) {
				var a = s.action || {};
				var obs = String(s.observation == null ? '' : s.observation).replace(/\s+\n/g, '\n').replace(/\n+/g, ' · ');
				if (obs.length > 240) { obs = obs.slice(0, 240) + '…'; }
				helpChatAdd('step', helpCodingLine(a) + (obs ? (' → ' + obs) : ''));
			});
			if (r.final) { helpChatAdd('guide', r.final); }
			else { helpChatAdd('guide', 'Done — now at version ' + (r.version || '?') + '.'); }
		},
		error: function () { helpChatAdd('guide', 'The coding agent could not be reached.'); }
	});
}

function helpCodingLine(a) {
	if (a.action === 'write') { return 'Wrote ' + (a.path || '?'); }
	if (a.action === 'read') { return 'Read ' + (a.path || '?'); }
	if (a.action === 'list') { return 'Listed ' + (a.path || '.'); }
	if (a.action === 'run') { return 'Ran ' + (a.command || ''); }
	if (a.action === 'bump') { return 'Bumped the version'; }
	if (a.action === 'commit') { return 'Committed'; }
	if (a.action === 'push') { return 'Pushed to GitHub'; }
	if (a.action === 'restart') { return 'Restarting'; }
	return (a.action || 'Step');
}

// A model's working, folded away above the answer it produced. It is model
// scratch, not conversation content, so it is never pushed into
// jawnos_help_chat - a later turn must not read its own reasoning back.
function helpChatThinking(text) {
	var log = helpChatLog();
	if (!log.length) { return; }
	var label = (typeof jawnosT === 'function') ? jawnosT('thinking') : 'thinking';
	var block = $('<div style="margin:4px 0 2px;"></div>');
	var body = $('<div class="help_chat_thought" style="display:none;white-space:pre-wrap;overflow:auto;max-height:200px;font-size:12px;opacity:.65;border-left:2px solid var(--border-color, #888);padding-left:8px;margin-top:4px;"></div>')
		.text(text == null ? '' : String(text));
	var toggle = $('<span class="help_chat_thought_toggle" style="font-size:12px;opacity:.6;cursor:var(--jawnos-cursor-pointer, pointer);user-select:none;"></span>')
		.text(label);
	block.append(toggle).append(body);
	log.append(block);
	log.scrollTop(log[0].scrollHeight);
}

$(document).on('click', '.help_chat_thought_toggle', function () {
	$(this).siblings('.help_chat_thought').first().toggle();
});

// A stable signature of what a proposed action does. The model's advice beside
// the action is not part of it: an "expect" is a read-back to try, and the same
// write with and without one is still the same attempt. Without this, a model
// that alternated the two spellings slipped past the repeat guard six times.
function helpActionSig(a) {
	var effect = {};
	Object.keys(a || {}).forEach(function (k) {
		if (k === 'expect' || k === 'thinking' || k === 'model' || k === 'final' || k === 'raw') { return; }
		effect[k] = a[k];
	});
	try {
		return JSON.stringify(effect, function (k, v) {
			if (v && typeof v === 'object' && !$.isArray(v)) {
				var sorted = {};
				Object.keys(v).sort().forEach(function (key) { sorted[key] = v[key]; });
				return sorted;
			}
			return v;
		});
	} catch (e) { return String((a && a.action) || ''); }
}

// Show an observation as the answer and stop this user run. The outcome the
// step actually had rides along: a read-back or a terminal read is 'verified',
// a held write is 'staged'. The server refuses to downgrade a stronger outcome
// it already recorded, so an older path that sends 'ran' cannot erase it.
function helpAgentAnswer(obs, turn, outcome, ephemeral) {
	jawnos_help_chat.push({ role: 'assistant', content: obs, ephemeral: ephemeral ? 1 : 0 });
	helpGuideAnswer(obs, turn, ephemeral);
	if (ephemeral) {
		// Ephemeral context only: no ledger turn, no answer-cache entry.
		var q0 = '';
		for (var i = jawnos_help_chat.length - 1; i >= 0; i--) {
			if ((jawnos_help_chat[i].role || '') === 'user') { q0 = jawnos_help_chat[i].content; break; }
		}
		$.post('/manager/help/outcome', { turn: '', ephemeral: 1, question: q0, answer: obs, conversation: helpConversationId() });
		return;
	}
	// A terminal read's observation is the answer the person asked for; report
	// it back so the turn ledger (and the lessons built from it) keeps what was
	// said instead of an empty answer.
	if (turn && obs) {
		$.post('/manager/help/outcome', { turn: turn, ok: 1, answer: obs, outcome: outcome || 'ran' });
	}
}

// The server gets a bounded working window, not the whole conversation: the
// last twelve USER lines and everything after them. Older turns stay in the
// server's guide_turn archive and are recalled only when the newest line asks
// for them. The UI keeps the full thread.
function helpTranscriptWindow(n) {
	n = n || 12;
	var chat = jawnos_help_chat || [];
	var out = [];
	var users = 0;
	for (var i = chat.length - 1; i >= 0; i--) {
		var m = chat[i] || {};
		if ((m.role || '') === 'user') {
			users++;
			if (users > n) { break; }
		}
		out.unshift(m);
	}
	return out;
}

function helpLastUserLine() {
	var chat = jawnos_help_chat || [];
	for (var i = chat.length - 1; i >= 0; i--) {
		var m = chat[i] || {};
		if ((m.role || '') === 'user') { return String(m.content || ''); }
	}
	return '';
}

// A request can outlive the browser's patience: the house may still be running
// the action when this window stops waiting. Ask the turn ledger what happened
// before calling it a failure, so a command that ran is not reported lost.
function helpAgentFollowup(data, tries) {
	tries = tries || 0;
	if (tries >= 4) {
		helpChatAdd('step', 'I lost the guide’s answer. If that was a command, it may still have run — ask me to check.');
		return;
	}
	setTimeout(function () {
		$.ajax({
			url: '/manager/help/act',
			type: 'POST',
			dataType: 'json',
			data: {
				followup: 1,
				since: data.since,
				question: data.question || '',
				conversation: data.conversation || '',
				topic: data.topic || '',
				context: data.context || '{}'
			},
			success: function (r) {
				var a = (r && r.action) || {};
				if (a.action === 'say' && a.text) {
					jawnos_help_chat.push({ role: 'assistant', content: a.text });
					helpGuideAnswer(a.text, r && r.turn);
					return;
				}
				helpAgentFollowup(data, tries + 1);
			},
			error: function () { helpAgentFollowup(data, tries + 1); }
		});
	}, tries === 0 ? 1500 : 2500);
}

function helpAgentStep(n, run) {
	// The speaker measured by the dictation that fed this turn, carried for the
	// whole run and dropped once the first step has read it.
	var speaker = (run && run.speaker) || jawnos_help_turn_speaker || null;
	if (n === 0) { jawnos_help_turn_speaker = null; }
	if (n >= 6) {
		// A failed retry must not erase an earlier success: answer with the last
		// successful observation when there is one.
		var won = (run && run.result && run.result.ok && run.result.outcome !== 'unverified' && run.obs)
			? { obs: run.obs, turn: run.turn }
			: (run && run.lastOk);
		if (won && won.obs) {
			helpAgentAnswer(won.obs, won.turn);
			return;
		}
		helpChatAdd('step', 'Stopping after several steps.');
		helpChatAdd('guide', 'I did not finish that in a few steps — here is where I got to. Try naming the app, or ask me a question about it.');
		return;
	}
	var data = {
		transcript: JSON.stringify(helpTranscriptWindow(12)),
		context: JSON.stringify(helpContextNow()),
		topic: jawnos_help_topic_current || '',
		conversation: helpConversationId(),
		model: helpWindowFor().find('#help_model').val(),
		question: helpLastUserLine(),
		since: String(Date.now()),
		// The Guide's request timer reads this: a conversation turn is a spoken
		// turn, everything else in this window is typed.
		source: jawnos_help_talking ? 'converse' : 'text',
		// The front window's own media unlock, so the server can apply the
		// same padlock to a health turn. Empty when the page is locked.
		unlock: (helpContextNow() || {}).unlock || ''
	};
	// A dictation just measured the voice; the same hint rides the whole run.
	if (speaker) { data.speaker = JSON.stringify(speaker); }
	// A few recent gaze samples, when eye tracking is on, so the Guide knows
	// which window the person was looking at. No sample is stored. Submitting
	// the turn refreshes the bounded camera session to cover the answer too.
	if (typeof window.jawnosFaceTurnSession === 'function') { window.jawnosFaceTurnSession(); }
	if (typeof window.jawnosGazeTurn === 'function') {
		var gaze_turn = window.jawnosGazeTurn();
		if (gaze_turn) { data.gaze = JSON.stringify(gaze_turn); }
	}
	$.ajax({
		url: '/manager/help/act',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (r && r.error) { helpChatAdd('step', r.error); return; }
			if (r && r.thinking) { helpChatThinking(r.thinking); }
			var a = (r && r.action) || {};
			// The server marks a reply final when the intent it recognised is the
			// whole turn (open+play, a transport step): after it runs, stop instead
			// of asking for another action.
			var final = !!(r && r.final);
			if (a.action === 'say' || a.action === 'ask' || a.action === 'done') {
				var text = a.text || '';
				jawnos_help_chat.push({ role: 'assistant', content: text });
				helpGuideAnswer(text, r && r.turn);
				return;
			}
			// Repeat guard: an action this run has already tried is not a new
			// attempt, whether it worked or failed. Every signature seen so far
			// counts, not only the one before it: a model that alternates two
			// spellings of the same write would otherwise look new each step and
			// reach the six-step cap without changing anything. Answer with the
			// last success, or the previous observation when nothing has worked.
			var sig = helpActionSig(a);
			var seen = (run && run.seen) || {};
			if (seen[sig]) {
				var wonRepeat = run.lastOk
					|| ((run.result && run.result.ok && run.result.outcome !== 'unverified') ? { obs: run.obs, turn: run.turn } : null);
				helpAgentAnswer(wonRepeat ? wonRepeat.obs : (run.obs || 'I already tried that.'), wonRepeat ? wonRepeat.turn : run.turn);
				return;
			}
			seen[sig] = 1;
			helpChatAdd('step', helpActionLabel(a));
			jawnos_help_chat.push({ role: 'assistant', content: JSON.stringify(a) });
			// the Help window is not attached to a page, so its page actions act on
			// the window in front; null says that explicitly rather than leaving a
			// global to name whichever associate ran last
			helpDoAction(a, function (obs, friendly, result) {
				result = result || { ok: false };
				jawnos_help_chat.push({ role: 'tool', content: obs, ephemeral: result.ephemeral ? 1 : 0 });
				// The private-unlock interrupt: locked, so the fingerprint ask
				// (started server-side, 30s) is the turn's answer and the run
				// stops - the next turn after unlocking proceeds (two-step).
				if (result.needs_fingerprint) {
					var ask = friendly || obs || 'That is private. Touch your fingerprint to unlock it, and I can answer.';
					jawnos_help_chat.push({ role: 'assistant', content: ask });
					helpGuideAnswer(ask, null);
					return;
				}
				if (friendly) {
					jawnos_help_chat.push({ role: 'assistant', content: friendly, ephemeral: result.ephemeral ? 1 : 0 });
					helpGuideAnswer(friendly, r && r.turn, result.ephemeral);
					if (result.ephemeral) {
						var q1 = '';
						for (var i2 = jawnos_help_chat.length - 1; i2 >= 0; i2--) {
							if ((jawnos_help_chat[i2].role || '') === 'user') { q1 = jawnos_help_chat[i2].content; break; }
						}
						$.post('/manager/help/outcome', { turn: '', ephemeral: 1, question: q1, answer: friendly, conversation: helpConversationId() });
						return;
					}
					// A read that speaks its observation as its own friendly
					// line (recall, records, ...) ends here; report it so the
					// ledger turn carries the answer that was shown instead
					// of an empty answer and no outcome.
					if ((r && r.turn) && obs === friendly && !(result && result.staged)) {
						$.post('/manager/help/outcome', { turn: r.turn, ok: 1, answer: friendly, outcome: (result && result.outcome) || 'verified' });
					}
					return;
				}
				// Stop on a held write, a read-back that matched, or a page action
				// whose stated expectation came true: the work is done, so show it.
				if (result.staged || result.verified
					|| (a.action === 'page' && a.expect && result.ok && result.changed !== false)) {
					helpAgentAnswer(obs, r && r.turn, result.outcome || (result.staged ? 'staged' : 'verified'));
					return;
				}
				// A terminal read's observation *is* the answer the person asked
				// for (money, records, recall, ...), so answer with it rather than
				// asking the model for another action until the six-step cap.
				if (result.terminal && result.ok) {
					helpAgentAnswer(obs, r && r.turn, result.outcome || 'verified', result.ephemeral);
					return;
				}
				// A finalized intent is the whole turn: show what it observed and stop
				// rather than asking the model for another step.
				if (final && result.ok) {
					helpAgentAnswer(obs, r && r.turn, result.outcome || 'ran');
					return;
				}
				var nextOk = (result.ok && result.outcome !== 'unverified' && obs)
					? { obs: obs, turn: r && r.turn } : (run && run.lastOk);
				helpAgentStep(n + 1, { sig: sig, seen: seen, obs: obs, result: result, turn: r && r.turn, lastOk: nextOk, speaker: speaker });
			}, r && r.turn, null);
		},
		error: function () { helpAgentFollowup(data, 0); }
	});
}

// ---- F1 and context --------------------------------------------------------

function helpOpenContext() {
	var topic = window.jawnos_help_topic;
	var source_app = null;
	if (!topic) {
		var top = (typeof topWindow === 'function') ? topWindow() : null;
		if (top && top !== 'help') { topic = top; source_app = top; }
	}
	jawnos_help_source = source_app ? helpSourceFrom(source_app) : null;
	helpOpener(topic);
}

// ---- wiring ---------------------------------------------------------------

$(document).on('click', '#help_toggle', function () {
	jawnos_help_source = null;
	helpOpener();
});

$(document).on('click', '#help_tour', function () {
	helpTourStart();
});

$(document).on('click', '.help_button', function (e) {
	e.stopPropagation();
	var app = $(this).attr('app');
	jawnos_help_source = helpSourceFrom(app);
	assistantAppOpen(app);
});

$(document).on('click', '.help_topic_link', function () {
	helpShowChat(false, this);
	helpBody($(this).attr('topic'), null, this);
});

$(document).on('click', '.help_open_app', function () {
	var app = $(this).attr('app');
	if (app && typeof appWindowOpener === 'function') { appWindowOpener(app, Date.now(), { visible: 'yes' }); }
});

// A live doc's runnable example: open Configure and press the tab the example
// names. Opening the window is appWindowOpener's job and the tab is the same
// .configure_toggle button a person would press, so this adds no second way to
// open an app or a panel.
$(document).on('click', '.help_example_configure', function () {
	var tab = $(this).attr('configure');
	if (!tab || !/^[a-z][a-z0-9_]*$/.test(tab)) { return; }
	var press = function () {
		var target = $('#' + tab + '.configure_toggle');
		if (!target.length) { return false; }
		target.trigger('click');
		return true;
	};
	if (typeof appWindowOpener !== 'function') { press(); return; }
	// Opening (or re-raising) the window and then pressing the real tab keeps
	// this on the same path a person uses; the tab is not there until the
	// window's own load lands, so wait for it.
	appWindowOpener('configure', Date.now(), { visible: 'yes' });
	var tries = 0;
	var wait = setInterval(function () {
		tries++;
		if (press() || tries >= 60) { clearInterval(wait); }
	}, 125);
});

$(document).on('click', '#help_ask', function () { helpAsk(this); });
$(document).on('click', '#help_topics_back', function () { helpTopicsBack(this); });

$(document).on('keydown', '#help_question', function (e) {
	if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); helpAsk(this); }
});

$(document).on('change', '#help_model', function () {
	var v = $(this).val();
	if (v) { settingSetter({ app: 'mail', setting: 'help_assistant', value: v }); $('.assistant_model').text(v); }
});

$(document).on('change', '#help_coding', function () {
	jawnos_help_coding = $(this).is(':checked');
	helpWindowFor(this).find('.help_question').attr('placeholder', jawnos_help_coding
		? 'Tell the coding agent what to change…'
		: 'Ask the guide…');
});

var help_search_timer = null;
$(document).on('input', '#help_search', function () {
	var q = $(this).val();
	var source = this;
	clearTimeout(help_search_timer);
	help_search_timer = setTimeout(function () { helpBody(null, q, source); }, 250);
});

$(document).on('mouseenter', '[help]', function () {
	window.jawnos_help_topic = $(this).attr('help');
});
$(document).on('mouseleave', '[help]', function () {
	if (window.jawnos_help_topic === $(this).attr('help')) { window.jawnos_help_topic = null; }
});

$(document).on('keydown', function (e) {
	if (e.key === 'F1') { e.preventDefault(); helpOpenContext(); }
});

// The manager has loaded and put its windows back; ask once whether this install
// has seen the welcome tour. The delay lets a restored conversation settle so
// the tour does not race the startup windows.
$(document).ready(function () {
	setTimeout(helpFirstRunCheck, 1200);
});

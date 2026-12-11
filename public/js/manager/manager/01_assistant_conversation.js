// ---- the associate as a conversationalist ---------------------------------
// The same switch the help window's guide has: with a conversation on, the mic
// opens again after each answer, the clip ends itself once the person stops
// talking, and each utterance is the next turn of this panel's own thread -
// until "bye jawn" or the End button. The button says which it is: with the
// box empty it reads Converse, with words typed it reads Ask, and while a
// conversation runs it reads End.
function assistantTalking(panel) { return panel.attr('talking') === 'yes'; }

function assistantButtonLabel(panel) {
	var b = panel.find('.assistant_send');
	if (!b.length) { return; }
	var q = $.trim(panel.find('.assistant_question').val() || '');
	if (q) { b.text('Ask').css({ 'border-color': 'var(--line)', 'color': '' }).attr('hint', 'Ask, or ask it to do it'); }
	else if (assistantTalking(panel)) { b.text('End').css({ 'border-color': '#e23b3b', 'color': '#e23b3b' }).attr('hint', 'End the conversation'); }
	else { b.text('Converse').css({ 'border-color': 'var(--line)', 'color': '' }).attr('hint', 'Start a spoken conversation: the mic opens again after each answer, so you can just keep talking — say “bye jawn” or press End to stop'); }
}

function assistantConversationOn(panel) {
	if (assistantTalking(panel)) { return; }
	panel.attr('talking', 'yes');
	// a new conversation reads the room afresh
	if (typeof jawnRoomReset === 'function') { jawnRoomReset(); }
	assistantButtonLabel(panel);
	assistantChatAdd(panel, 'step', 'Conversation on — I will keep listening after each answer. Press End or say “bye jawn” to stop.');
}

function assistantConversationEnd(panel) {
	if (!assistantTalking(panel)) { return; }
	panel.removeData('held_words');
	panel.removeData('held_segments');
	panel.removeData('speaking_until');
	panel.removeData('barged_at');
	panel.removeData('barge_noted');
	panel.removeAttr('talking');
	if (typeof jawn_clip !== 'undefined' && jawn_clip.owner && jawn_clip.owner === panel[0]) { jawnClipStop(true); }
	// the phone's own recogniser, if this panel's turn was on it, stops too
	if (typeof jawnSpeechOemStop === 'function') {
		var oem = panel.data('oem_owner');
		if (oem) { jawnSpeechOemStop(oem); panel.removeData('oem_owner'); }
	}
	assistantButtonLabel(panel);
	assistantChatAdd(panel, 'guide', 'Alright — I will be here.');
}

// A fresh thread for this associate: "new topic" (or "start over") clears the
// panel and moves it to a conversation name the server has never seen, so the
// old memory is not read into the new subject. The old thread stays in the
// Agents list under its own name.
var jawnos_assistant_conversation_epoch = 0;

function assistantConversationStartFresh(panel) {
	panel = (panel && panel.length) ? panel : assistantPanel();
	if (!panel || !panel.length) { return; }
	clearTimeout(panel.data('save_timer'));
	panel.data('thread', []);
	panel.removeData('title');
	panel.find('.assistant_title').text('');
	var seed = panel.attr('data-window-id') || panel.attr('timestamp') || panel.attr('id') || 'assistant';
	jawnos_assistant_conversation_epoch++;
	panel.attr('conversation', 'assistant_' + seed + '_r' + jawnos_assistant_conversation_epoch);
	var log = assistantLog(panel);
	if (log.length) { log.empty(); }
	assistantChatAdd(panel, 'guide', (typeof jawnosT === 'function') ? jawnosT('Okay, a fresh conversation.') : 'Okay, a fresh conversation.');
	if (assistantTalking(panel)) { assistantConversationListen(panel); }
}

// The service the associate's composer resolved to on the server
// (transcription_guide, or the shared role). android:oem means the phone's own
// recogniser may answer the microphone instead of the recorder.
function assistantTranscriptionService(panel) {
	var box = panel.find('.assistant_question');
	return (box && box.attr) ? (box.attr('data-transcribe-service') || '') : '';
}

function assistantConversationListen(panel, spoken) {
	if (!assistantTalking(panel)) { return; }
	var begin = function () {
		setTimeout(function () {
			if (!assistantTalking(panel)) { return; }
			// The recorder path, unchanged: used when the Guide's role is not the
			// phone's recogniser, and whenever that recogniser cannot start.
			var listen_browser = function () {
				if (typeof jawnClipListen !== 'function') { return; }
				jawnClipListen({
					talking: true,
					owner: panel[0],
					selfWords: assistantLastWords(panel),
					status: function (msg) { assistantChatAdd(panel, 'step', msg); },
					onText: function (text) { assistantConversationHeard(panel, text); },
					onProvisional: function (text) {
						/* Rolling words while still listening: they fill an
						   empty composer like the phone recogniser's
						   partials do, never overwriting typed words. */
						if (!text) { return; }
						var box = panel.find('.assistant_question');
						if (box && box.length && !$.trim(box.val() || '')) {
							box.val(text);
							if (typeof assistantGrowInput === 'function') { assistantGrowInput(box); }
						}
					},
					onEcho: function () { assistantConversationListen(panel); },
					onFail: function (reason) {
						if (!assistantTalking(panel)) { return; }
						// a deaf microphone ends it; anything else just listens again
						if (reason === 'microphone' || reason === 'no microphone') { assistantConversationEnd(panel); return; }
						assistantConversationListen(panel);
					}
				});
			};
			var service = assistantTranscriptionService(panel);
			if (typeof jawnSpeechOemReady === 'function' && jawnSpeechOemReady(service)) {
				// The phone's recogniser returns text, not audio: no audio clip for Plat,
				// no punctuation pass and no clip kept. The final phrase reaches the
				// same callback the recorder's transcript uses.
				var owner = {
					lang: String(window.jawnos_lang_code || 'en-US'),
					restart: false,
					onPartial: function (text) {
						if (!text) { return; }
						// The mic opens at the estimated end of the voice, so
						// interim words here are the person's; the final still
						// echo-checks the tail.
						var box = panel.find('.assistant_question');
						if (box && box.length) { box.val(text); }
						if (typeof assistantGrowInput === 'function') { assistantGrowInput(box); }
					},
					onFinal: function (text) {
						jawnSpeechOemStop(owner);
						panel.removeData('oem_owner');
						var self_words = assistantLastWords(panel);
						var verdict = (self_words && typeof jawnEchoCheck === 'function')
							? jawnEchoCheck(text, self_words)
							: { echo: false, text: text };
						if (verdict.echo) { if (assistantTalking(panel)) { assistantConversationListen(panel); } return; }
						assistantConversationHeard(panel, verdict.text);
					},
					onError: function () {
						// the phone could not hear: finish this turn with the recorder
						if (!assistantTalking(panel)) { return; }
						panel.removeData('oem_owner');
						listen_browser();
					}
				};
				panel.data('oem_owner', owner);
				if (jawnSpeechOemStart(owner)) { return; }
				panel.removeData('oem_owner');
			}
			listen_browser();
		}, 0);
	};
	if (spoken && spoken.done) {
		// The house speaks in a fork of its own, so the page cannot hear it
		// finish; the estimate is a ceiling. The mic opens before that end —
		// at most 1.8s early — so a person talking over the tail is heard
		// (barge-in); the echo check on the way through separates their
		// words from the guide's own, and a trailing run of new words is
		// kept. If they already barged in, this scheduled opening is moot:
		// their words are in flight as a turn of their own.
		var barged_recently = function () {
			var at = panel.data('barged_at');
			return !!(at && Date.now() - at < 3000);
		};
		spoken.done(function (r) {
			var secs = parseFloat((r && r.seconds) || 0) || 0;
			var warm = (typeof jawnSpeechOemWarmup === 'function') ? jawnSpeechOemWarmup() : 250;
			warm = Math.max(warm, Math.min(1800, 1000 * secs * 0.3));
			panel.data('speaking_until', Date.now() + 1000 * secs);
			panel.removeData('barged_at');
			panel.removeData('barge_noted');
			var lead = Math.max(0, 1000 * secs - warm);
			if (lead > 0) {
				setTimeout(function () { if (assistantTalking(panel) && !barged_recently()) { begin(); } }, lead);
			}
			else if (!barged_recently()) { begin(); }
		});
		spoken.fail(function () { if (!barged_recently()) { begin(); } });
	}
	else { begin(); }
}

// the panel's own last words, so a conversation's mic can tell the speaker from
// the person
function assistantLastWords(panel) {
	var t = (typeof assistantThread === 'function') ? assistantThread(panel) : [];
	for (var i = t.length - 1; i >= 0; i--) {
		var m = t[i] || {};
		if ((m.role || '') === 'assistant' && m.content && !/^\s*\{/.test(m.content)) { return m.content; }
	}
	return '';
}

/* A breath mid-sentence is not a turn boundary. The recorder already waits
   out a long quiet (1.7s) before ending a clip, but a thinking pause can
   still outlast it: a segment that ends on a conjunction, a trailing comma
   or a dangling preposition is held, the mic opens again at once, and the
   next words join it before anything is submitted. Pure and conservative —
   a complete imperative ("turn it on") never waits. */
function thejawnSpeechIncomplete(text) {
	var said = String(text || '').replace(/^\s+|\s+$/g, '');
	if (!said) { return false; }
	if (/[,…-]\s*$/.test(said)) { return true; }
	var words = said.toLowerCase().replace(/[.!?]+$/, '').split(/\s+/);
	var last = words[words.length - 1] || '';
	var dangling = {
		and: 1, or: 1, but: 1, so: 1, because: 1, when: 1, if: 1, then: 1,
		that: 1, to: 1, of: 1, the: 1, a: 1, an: 1, with: 1, for: 1, about: 1
	};
	return !!dangling[last];
}

/* The variable hangover: with no provisional words yet, a breath is waited
   out at the standing 1.7s; once the rolling transcription shows the
   sentence is still going, the wait stretches to 2.6s, and a finished
   sentence lets go promptly at 0.9s instead of dead time. */
function thejawnQuietLimitMs(provisional) {
	var said = String(provisional || '').replace(/^\s+|\s+$/g, '');
	if (!said) { return 1700; }
	return thejawnSpeechIncomplete(said) ? 2600 : 900;
}

function assistantConversationHeard(panel, text) {
	if (!assistantTalking(panel)) { return; }
	var q = $.trim(text || '');
	if (!q) { assistantConversationListen(panel); return; }
	if (helpConversationBye(q)) { assistantConversationEnd(panel); return; }
	if (typeof helpConversationNewTopic === 'function' && helpConversationNewTopic(q)) {
		panel.find('.assistant_question').val('');
		assistantButtonLabel(panel);
		if (typeof assistantGrowInput === 'function') { assistantGrowInput(panel.find('.assistant_question')); }
		assistantOpenPanel(panel);
		assistantConversationStartFresh(panel);
		return;
	}
	/* Barge-in recognition: real words while the guide is still speaking
	   (the mic opened early on purpose) are the person talking over the
	   tail — noted once per answer; the scheduled re-listen stands down
	   because their turn is already in flight (see the spoken branch). */
	var speaking_until = panel.data('speaking_until') || 0;
	if (speaking_until && Date.now() < speaking_until) {
		panel.data('barged_at', Date.now());
		if (!panel.data('barge_noted')) {
			panel.data('barge_noted', 1);
			assistantChatAdd(panel, 'step', 'I heard you — go on.');
		}
	}
	/* Join a held segment: the person paused mid-thought and kept talking
	   into the very next clip. Up to three holds, then the joined words go
	   as one turn whatever they still lack. */
	var held = panel.data('held_words') || '';
	var segments = panel.data('held_segments') || 0;
	var joined = held ? (held + ' ' + q) : q;
	if (segments < 3 && thejawnSpeechIncomplete(joined)) {
		panel.data('held_words', joined);
		panel.data('held_segments', segments + 1);
		assistantConversationListen(panel);
		return;
	}
	panel.removeData('held_words');
	panel.removeData('held_segments');
	q = joined;
	panel.find('.assistant_question').val('');
	assistantButtonLabel(panel);
	if (typeof assistantGrowInput === 'function') { assistantGrowInput(panel.find('.assistant_question')); }
	assistantOpenPanel(panel);
	assistantChatAdd(panel, 'user', q);
	assistantRemember(panel, 'user', q);
	/* A noticed thing that arrived mid-conversation interrupts here, in
	   the gap before the answer — spoken first, like a person cutting in
	   between turns. Held segments never reach this line. */
	if (typeof thejawnBubbleFlushPending == 'function') { thejawnBubbleFlushPending(); }
	assistantGuideStep(panel, 0, null);
}

// A dropped picture (or voice clip) goes to the assistant; its answer streams
// into the chat bubble the same way the mailbox one does.
function assistantDrop(panel, media) {
	media = media || {};
	assistantOpenPanel(panel);
	if (media.image) {
		var log = assistantLog(panel);
		log.append($('<div style="display:flex;margin:4px 0;justify-content:flex-end;">'
			+ '<span style="display:inline-block;max-width:84%;border-radius:10px;padding:5px;background:var(--chat-bubble-me);">'
			+ '<img style="display:block;max-width:180px;max-height:180px;border-radius:6px;" src="' + media.image + '"></span></div>'));
		log.scrollTop(log[0].scrollHeight);
		assistantRemember(panel, 'user', '(I showed you a picture)');
	}
	else if (media.audio) {
		assistantChatAdd(panel, 'user', '(voice clip)');
		assistantRemember(panel, 'user', '(I played you a voice clip)');
	}
	var content = assistantAnswerBubble(panel);
	$.ajax({
		url: '/manager/assistant',
		type: 'POST',
		data: { image: media.base64, audio: media.audio },
		success: function (response) {
			if (response && response.uuid) { content.attr('uuid', response.uuid); }
			content.text('…');
		},
		error: function () { content.text('I could not reach the assistant.'); }
	});
}

// What the assistant was dragged onto, spelled out for the guide: the element,
// any hint or id it carries, and the app or window it lives in.
function assistantDescribeElement(el) {
	var $e = $(el);
	if (!$e.length || el === document.body || el === document.documentElement) { return ''; }
	var bits = [];
	bits.push((el.tagName || '').toLowerCase());
	if ($e.attr('id')) { bits.push('#' + $e.attr('id')); }
	if (typeof el.className == 'string' && el.className.trim()) { bits.push('.' + el.className.trim().split(/\s+/).slice(0, 3).join('.')); }
	var hint = $e.attr('hint') || $e.attr('title') || $e.attr('aria-label') || $e.attr('placeholder');
	if (hint) { bits.push('(hint: ' + hint + ')'); }
	var label = $.trim($e.closest('label').text());
	if (label) { bits.push('label: "' + label.slice(0, 60) + '"'); }
	var app = assistantAppFor(el);
	if (app) { bits.push('app: "' + app + '"'); }
	var win = $.trim($e.closest('.wind').find('.name_text').first().text());
	if (win) { bits.push('window: "' + win + '"'); }
	var text = $.trim($e.text()).slice(0, 80);
	if (text) { bits.push('text: "' + text + '"'); }
	return bits.join(' ');
}

// The app a control belongs to: the window or shortcut it sits in, or the app a
// start-menu icon opens (the menu's own map, so a reworded hint or a translated
// label cannot lose it). '' when the element names none.
function assistantAppFor(el) {
	var $e = $(el);
	var app = $e.closest('[app]').attr('app') || '';
	if (!app && typeof startMenuIconApps !== 'undefined') {
		// the menu wraps each icon in a row, so the row itself names no app
		var icons = $e.closest('.start_menu_item').find('img[id]');
		icons.each(function () {
			if (!app && startMenuIconApps[this.id]) { app = startMenuIconApps[this.id]; }
		});
		var id = $e.closest('[id]').attr('id') || '';
		if (!app && id && startMenuIconApps[id]) { app = startMenuIconApps[id]; }
	}
	return app || '';
}

// An app icon is an <img> too, so the tag cannot tell a picture the person wants
// looked at from a piece of the program they want explained. The program's own
// drawings give themselves away: a hint (what the control does), a title, an
// ARIA label, the `help` topic the Help app reads, a button around them, or the
// menu, taskbar, desk-shortcut, window-button and icon classes they wear. A
// plain image - a photo, a chart, a drawing - carries none of those and is
// looked at. The `_thumb` classes are sizing only (a shop's photograph and an
// attachment preview wear them too), so they say nothing either way.
function assistantImageIsControl(el) {
	var $e = $(el);
	if (!$e.length || (el.tagName || '').toLowerCase() !== 'img') { return false; }
	// the picture may be the control itself (an icon with a hint or a label) ...
	if ($e.is('[hint], [title], [aria-label], [help]')) { return true; }
	// ... or sit inside one, or in the menu, taskbar, desk or window button. An
	// ancestor's title or aria-label alone is not enough: a folder listing's
	// contents carry one, and a photograph inside it is still a photograph.
	if ($e.closest('[hint], [help], button, [role="button"], #start_menu, .start_menu_item, .taskbar_pin, .desk_app, .desk_place, .window_toggle').length) { return true; }
	var cls = (typeof el.className === 'string') ? el.className : '';
	return /(^|\s)(jonathan|draggable|start_menu_corner|[\w-]+_icon|[\w-]+_toggle)(\s|$)/.test(cls);
}

// Words the guide uses when it has no grounded answer. A drag after one of these
// is a demonstration, not a request to explain a control it cannot see.
function assistantAdmitsUnknown(text) {
	var s = String(text == null ? '' : text).toLowerCase();
	if (!s) { return false; }
	return /(?:i (?:do not|don't) know|i'?m not sure|i am not sure|i could not|i couldn't|i can'?t (?:tell|find|read)|not sure (?:where|what)|where (?:that|this|the) (?:figure|number) comes from|i have no way)/.test(s);
}

// The person naming the demonstration itself, before the drag.
function assistantOffersToShow(text) {
	var s = String(text == null ? '' : text).toLowerCase();
	return /(?:i'?ll|i will|let me|i'?m going to|i am going to)\s+(?:show|drag|point)|(?:show|teach|tell)\s+you\s+(?:where|how)|watch where i/.test(s);
}

// The question the demonstration answers: the newest user line that is not the
// offer to show it, so the reading is named for what the person wanted to know.
function assistantTeachWords(panel) {
	var thread = assistantThread(panel) || [];
	for (var i = thread.length - 1; i >= 0; i--) {
		var m = thread[i] || {};
		if ((m.role || '') !== 'user') { continue; }
		var t = $.trim(String(m.content || ''));
		if (!t) { continue; }
		if (assistantOffersToShow(t) || /^(?:yes|ok|okay|sure|go ahead)\b/i.test(t)) { continue; }
		return t;
	}
	return '';
}

// A drag while the guide is admitting it does not know (or after the person
// offered to show it) is a demonstration. Read the element live, say back what
// it holds, and write the reading down as a jawncode capability so the next
// question can read it again.
function assistantTeachElement(panel, el, desc) {
	var target = (typeof pageAgentReadingName === 'function') ? pageAgentReadingName(el) : '';
	var value = '';
	try {
		value = (typeof pageAgentReadable === 'function')
			? $.trim(String(pageAgentReadable(el) || ''))
			: $.trim($(el).text());
	} catch (e) { value = $.trim($(el).text()); }
	if (!target) {
		assistantChatAdd(panel, 'step', 'I cannot re-find that element: it has no stable name. Ask the app to mark it, or show me the task instead.');
		panel.removeData('teachable');
		return;
	}
	var app = assistantAppFor(el) || '';
	var builtin = (typeof jawnos_builtin_apps !== 'undefined' && jawnos_builtin_apps) ? jawnos_builtin_apps : {};
	// an appointment window is addressed as whichever one is in front, so the
	// reading works for any appointment, not only the one shown.
	var scope = (app && builtin[app]) ? app : 'appointment';
	var words = assistantTeachWords(panel);
	var win = $.trim($(el).closest('.wind').find('.name_text').first().text());
	var slug = (scope + '_' + target).toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '').slice(0, 40);
	var reading_desc = 'read ' + (win ? ('the ' + win + ' window\'s ') : '') + 'reading "' + target + '" live';
	panel.removeData('teachable');
	panel.removeData('show_pending');
	assistantChatAdd(panel, 'user', '(I showed you where ' + (words || 'that') + ' is read)');
	assistantRemember(panel, 'user', 'The person showed me where this is read: ' + desc);
	$.ajax({
		url: '/manager/help/learn',
		type: 'POST',
		dataType: 'json',
		data: { target: target, app: scope, name: slug, words: words, desc: reading_desc, value: value },
		success: function (r) {
			if (!r || !r.ok) {
				assistantChatAdd(panel, 'step', (r && r.error) || 'I could not write that reading down.');
				return;
			}
			var name = String(r.name || '').replace(/_/g, ' ');
			var line = (value ? ('The ' + (win || 'window') + ' reading is ' + value + ' — got it. ') : 'Got it. ')
				+ 'I will read ' + (name ? ('“' + name + '”') : 'that') + ' the same way next time.';
			var said = assistantChatAdd(panel, 'guide', line);
			assistantRemember(panel, 'assistant', line);
			assistantRemember(panel, 'tool', 'Learned a live reading: ' + (r.name || '') + ' -> ' + target);
			// A read is merged without a second press, so the line itself carries
			// the way back out. The uuid names the row the disable route takes.
			if (said.length && r.uuid) {
				var forget = (typeof jawnosT === 'function') ? jawnosT('Forget this reading') : 'Forget this reading';
				said.append(' ');
				said.append($('<span class="associate_forget_reading hover"></span>')
					.attr('data-uuid', r.uuid)
					.attr('hint', forget)
					.attr('role', 'button')
					.attr('tabindex', '0')
					.attr('aria-label', forget)
					.attr('style', 'cursor:var(--jawnos-cursor-pointer, pointer);opacity:.6;font-size:12px;text-decoration:underline;align-self:flex-end;margin-bottom:4px;')
					.text(forget));
			}
		},
		error: function () { assistantChatAdd(panel, 'step', 'I could not write that reading down.'); }
	});
}

// The reading the Guide just learned can be forgotten from the same line. A
// read moves nothing, so it was merged without a second press; this is the way
// back out. A success rewrites the line and drops the control; a failure says
// so and leaves the line alone.
$(document).on('click', '.associate_forget_reading', function () {
	var control = $(this);
	var uuid = control.attr('data-uuid') || '';
	if (!uuid) { return; }
	var panel = control.closest('.assistant_view');
	control.css('opacity', '.35');
	$.post('/manager/agent_tools/disable', { uuid: uuid }, function (r) {
		if (!r || !r.ok) {
			control.css('opacity', '.6');
			assistantChatAdd(panel, 'step', (r && r.error) || 'I could not forget that reading.');
			return;
		}
		var forgotten = (typeof jawnosT === 'function') ? jawnosT('Forgotten — I will not read that again.') : 'Forgotten — I will not read that again.';
		control.siblings('.chat_bubble').text(forgotten);
		control.remove();
	}).fail(function () {
		control.css('opacity', '.6');
		assistantChatAdd(panel, 'step', 'I could not forget that reading.');
	});
});

// A span is not focusable on its own, so role and tabindex on the control make
// it reachable with the keyboard; Enter or Space presses it like a button.
$(document).on('keydown', '.associate_forget_reading', function (e) {
	if (e.key === 'Enter' || e.key === ' ' || e.which === 13 || e.which === 32) {
		e.preventDefault();
		$(this).trigger('click');
	}
});

// Dropped onto a control or a window (not a picture): ask the guide about it,
// carrying the thread on so it remembers what came before.
function assistantHelpFor(panel, el) {
	var desc = assistantDescribeElement(el);
	assistantOpenPanel(panel);
	if (!desc) {
		assistantChatAdd(panel, 'step', 'Drop me onto a control or a window and I will explain it.');
		return;
	}
	// A drag after the guide admitted it did not know, or after the person said
	// they would show it, is a demonstration: learn the element instead.
	if (panel.data('teachable') || panel.data('show_pending')) {
		assistantTeachElement(panel, el, desc);
		return;
	}
	// the element may name a help topic; hand it over so the guide has the briefing
	panel.data('topic', $(el).closest('[help]').attr('help') || assistantAppFor(el));
	assistantChatAdd(panel, 'user', 'Help me with: ' + desc);
	assistantRemember(panel, 'user', 'The person dragged me onto this element and wants help using it: ' + desc);
	assistantGuideStep(panel, 0, null);
}

$(document).on('click', '.assistant_send', function () { assistantAsk($(this).closest('.assistant_view')); });
$(document).on('input', '.assistant_question', function () {
	var panel = $(this).closest('.assistant_view');
	if (typeof assistantButtonLabel === 'function') { assistantButtonLabel(panel); }
	if (typeof assistantGrowInput === 'function') { assistantGrowInput(this); }
});
$(function () { $('.assistant_view').each(function () { assistantButtonLabel($(this)); }); });
$(document).on('keydown', '.assistant_question', function (e) {
	if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); assistantAsk($(this).closest('.assistant_view')); }
});
$(document).on('click', '.assistant_new', function () { assistantSpawn($(this).closest('.assistant_view')); });
// A spawned associate is nobody's layout: closing it removes it (manager.js),
// and this delegated press also drops it from the browser's remembered panels
// (agents.js). A close is not a delete - the thread stays on the server - so it
// simply stops coming back on the next reload. manager.js may already have
// detached the panel by the time this runs; the detached subtree keeps its
// attributes, so closest() still names the conversation.
$(document).on('click', '.assistant_close', function () {
	var panel = $(this).closest('.assistant_view');
	if (!panel.attr('spawned')) { return; }
	var name = panel.attr('conversation');
	if (!name) { return; }
	if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('guide:' + name); }
});
$(document).on('mousedown', '.assistant_view', function () {
	var panel = $(this);
	jawnos_assistant_last = panel;
	if (typeof assistantRaise === 'function') { assistantRaise(panel); }
});
// A press on the bar of a tiled associate walks it to the foot of its pile,
// exactly as a window's bar does. The chat itself and the bar's own controls
// keep their own jobs.
$(document).on('click', '.assistant_view', function (e) {
	var panel = $(this);
	if (typeof windowTiledSlot != 'function' || windowTiledSlot(panel) < 0) { return; }
	if (!$(e.target).closest('.assistant_header').length) { return; }
	if ($(e.target).closest('.assistant_anchor, .assistant_new, .assistant_close, .assistant_minimize, .assistant_config').length) { return; }
	if (typeof windowTiledBump == 'function') { windowTiledBump(panel); }
	if (typeof assistantRaise == 'function') { assistantRaise(panel); }
});
$(document).on('click', '#assistant', function () {
	if (jawnos_assistant_dragging) { return; }
	// wait out a second press: a double-press asks for the agents list (agents.js),
	// and only a lone press should open the chat panel itself
	clearTimeout(jawnos_assistant_click_timer);
	jawnos_assistant_click_timer = setTimeout(function () { assistantOpen(); }, 260);
});

// Another associate: a clone of an open one, with its own conversation name and
// thread. Spawned panels are taken away by their close; the taskbar's own stays.
// A reopened spawn is assistantOpenConversation materialising a named thread: the
// name is passed in so its place is remembered under the conversation a reload
// should open, not under a throwaway name this function invents.
function assistantSpawn(source, reopened, conversation) {
	source = (source && source.length) ? source : $('.assistant_view').first();
	if (!source.length) { return $(); }
	var generated = !conversation;
	if (generated) {
		do {
			jawnos_assistant_extra += 1;
			conversation = 'assistant_' + jawnos_assistant_extra;
		} while ($('.assistant_view').filter(function () { return ($(this).attr('conversation') || '') === conversation; }).length);
	}
	var clone = source.clone();
	clone.attr('id', '').attr('conversation', conversation).attr('spawned', '1');
	clone.data('thread', []).data('greeted', 0).data('title', '');
	clone.removeData('topic');
	clone.removeData('page_app');
	clone.removeData('page_window');
	clone.removeData('page_on');
	clone.find('.assistant_page_badge').hide();
	clone.find('.assistant_chat_log').empty();
	clone.find('.assistant_staged_panel').hide();
	clone.find('.assistant_chat_log, .assistant_input_row').show();
	clone.find('.assistant_config_menu').hide();
	var label = 'Guide\'s associate';
	if (generated) { label += ' ' + jawnos_assistant_extra; }
	else {
		// a restored assistant_N keeps its number; a named app thread just says
		// Guide's associate until its own title arrives
		var numbered = /^assistant_(\d+)$/.exec(conversation);
		if (numbered) { label += ' ' + numbered[1]; }
	}
	clone.find('.assistant_title').text(label);
	clone.removeAttr('drag_armed');
	clone.removeAttr('thread_loading');
	clone.find('.assistant_anchor').removeAttr('icon_armed').removeClass('ui-draggable ui-draggable-disabled ui-draggable-handle ui-draggable-dragging');
	var off = (jawnos_assistant_extra % 6) * 26;
	clone.css({ display: 'none', right: '', bottom: '', left: Math.max(6, (source.offset().left || 40) + 30 + off) + 'px', top: Math.max(6, (source.offset().top || 40) + 30 + off) + 'px' });
	var host = $('#browser');
	(host.length ? host : $(document.body)).append(clone);
	// the browser remembers a spawned panel, so a reload can put it back (agents.js)
	if (!reopened && typeof jawnosAgentOpenRemember === 'function') { jawnosAgentOpenRemember('guide:' + conversation); }
	assistantInitializer();
	assistantButtonLabel(clone);
	assistantChatAdd(clone, 'step', 'A fresh associate — this one keeps its own thread.');
	assistantOpenPanel(clone);
	// focus once the panel is shown: a hidden node takes no caret
	clone.find('.assistant_question').first().focus();
	return clone;
}

// Fetch a named conversation's remembered turns and replay them into a panel.
// A freshly spawned associate and the layout's own hidden shell (which exists
// before the page has any thread) both come back through here.
function assistantThreadReplay(panel, name, question) {
	if (!panel || !panel.length || !name) { return; }
	if (panel.attr('thread_loading') === String(name)) { return; }
	panel.attr('thread_loading', String(name));
	panel.data('thread', []);
	assistantLog(panel).empty();
	$.get('/manager/agents/thread', { kind: 'guide', name: name }, function (r) {
		panel.removeAttr('thread_loading');
		panel.data('thread_loaded', 1);
		var transcript = (r && r.transcript) || [];
		panel.data('thread', transcript);
		if (r && r.title) { panel.data('title', r.title); assistantTitleShow(panel); }
		var log = assistantLog(panel);
		if (!transcript.length) { assistantChatAdd(panel, 'step', 'Nothing was said here yet.'); }
		else {
			var shown = 0;
			transcript.forEach(function (m) {
				var role = m.role || 'user';
				var content = String(m.content || '');
				if (role === 'user') { assistantChatAdd(panel, 'user', content); shown++; }
				else if (role === 'assistant' && !/^\s*\{/.test(content)) { assistantChatAdd(panel, 'guide', content); shown++; }
			});
			if (!shown) { assistantChatAdd(panel, 'step', 'Nothing was said here yet.'); }
		}
		log.scrollTop(log[0] ? log[0].scrollHeight : 0);
		if (question) {
			panel.find('.assistant_question').val(question);
			if (typeof assistantGrowInput === 'function') { assistantGrowInput(panel.find('.assistant_question')); }
			if (typeof assistantAsk === 'function') { assistantAsk(panel); }
		}
	}).fail(function () { panel.removeAttr('thread_loading'); });
}

// Re-open a conversation from the agents list (or start its panel if none is
// open): the remembered turns are fetched and replayed into the log.
function assistantOpenConversation(name, title, question) {
	var topic = (typeof assistantTopicFor === 'function') ? assistantTopicFor(name) : '';
	// a named conversation is one a reload should open; the generated assistant_N
	// a bare spawn invents is not, so only this entry remembers it
	if (name && typeof jawnosAgentOpenRemember === 'function') { jawnosAgentOpenRemember('guide:' + name); }
	var existing = $('.assistant_view').filter(function () { return ($(this).attr('conversation') || '') === name; });
	if (existing.length) {
		var open = assistantOpenPanel(existing.first());
		open.find('.assistant_question').first().focus();
		if (topic) { open.data('topic', topic); }
		if (question) {
			open.find('.assistant_question').val(question);
			if (typeof assistantGrowInput === 'function') { assistantGrowInput(open.find('.assistant_question')); }
			if (typeof assistantAsk === 'function') { assistantAsk(open); }
		}
		return open;
	}
	var panel = assistantSpawn($('.assistant_view').first(), 1, name);
	if (!panel.length) { return panel; }
	panel.data('title', title || '').data('greeted', 1);
	panel.data('topic', topic);
	panel.find('.assistant_chat_log').empty();
	panel.data('thread', []);
	assistantTitleShow(panel);
	assistantThreadReplay(panel, name, question);
	return panel;
}

// Open (or reuse) one named conversation and seed it from an in-memory thread.
// The speech bubble keeps its own thread in the companion; expanding it must
// become that same Guide conversation, not a fresh panel or the Help app. The
// panel keeps the thread for its next turns, so a staged write and its yes carry
// across the expansion.
function assistantOpenThread(name, title, thread, question) {
	name = name || 'thejawn_bubble';
	thread = (thread || []).slice();
	var existing = $('.assistant_view').filter(function () { return ($(this).attr('conversation') || '') === name; });
	var panel = existing.length ? assistantOpenPanel(existing.first()) : assistantSpawn($('.assistant_view').first(), 1, name);
	if (!panel.length) { return panel; }
	var held = panel.data('thread') || [];
	// The panel may already be the continuation of this conversation after an
	// earlier expansion. Never overwrite more turns with an older bubble.
	if (held.length && held.length >= thread.length) {
		if (question) {
			panel.find('.assistant_question').val(question);
			if (typeof assistantGrowInput === 'function') { assistantGrowInput(panel.find('.assistant_question')); }
			if (typeof assistantAsk === 'function') { assistantAsk(panel); }
		}
		return panel;
	}
	panel.data('greeted', 1).data('thread_loaded', 1);
	panel.data('thread', thread);
	if (title) { panel.data('title', title); assistantTitleShow(panel); }
	panel.find('.assistant_chat_log').empty();
	var log = assistantLog(panel);
	var shown = 0;
	thread.forEach(function (m) {
		var role = m.role || 'user';
		var content = String(m.content || '');
		if (role === 'user') { assistantChatAdd(panel, 'user', content); shown++; }
		else if (role === 'assistant' && content && !/^\s*\{/.test(content)) { assistantChatAdd(panel, 'guide', content); shown++; }
	});
	if (!shown) { assistantChatAdd(panel, 'step', 'Nothing was said here yet.'); }
	log.scrollTop(log[0] ? log[0].scrollHeight : 0);
	if (question) {
		panel.find('.assistant_question').val(question);
		if (typeof assistantGrowInput === 'function') { assistantGrowInput(panel.find('.assistant_question')); }
		if (typeof assistantAsk === 'function') { assistantAsk(panel); }
	}
	return panel;
}

// A reload that remembers an associate open may find the layout's own shell
// rather than a spawned panel. Fill that shell with the conversation's turns
// before it is shown, so the window comes back as it was left.
function assistantRestoreConversation(name) {
	var existing = $('.assistant_view').filter(function () { return ($(this).attr('conversation') || '') === name; });
	if (!existing.length) { return (typeof assistantOpenConversation === 'function') ? assistantOpenConversation(name) : $(); }
	var panel = existing.first();
	if (!panel.data('thread_loaded') && !assistantThread(panel).length) {
		panel.data('greeted', 1);
		assistantThreadReplay(panel, name);
	}
	return assistantOpenPanel(panel);
}

// The Guide bar wears the Help app's own window colour. It comes from the same
// jawnos_app_colours map the window press preview uses, so it is the title bar
// the Help window itself would paint, with that map's dark counterpart riding
// alongside for a dark desk. The template keeps the theme's window surface as
// the fallback for a page without the map.
function assistantBarPaint(panel) {
	var bar = $(panel).find('.assistant_header').first();
	if (!bar.length) { return; }
	var colours = (typeof jawnos_app_colours != 'undefined' && jawnos_app_colours) ? jawnos_app_colours['help'] : null;
	if (!colours || !colours.colour) { return; }
	var el = bar[0];
	el.style.backgroundColor = colours.colour;
	el.style.color = colours.ink || '';
	el.style.setProperty('--appt-dark', colours.dark || colours.colour);
	el.style.setProperty('--appt-dark-ink', colours.dark_ink || colours.ink || '');
}

// The window is armed once per panel: it drags by its header, and every panel
// wears the same classes, so one arm covers the ones spawned later too.
function assistantInitializer() {
	// The associate lives with the windows inside #browser, so its z-index orders
	// with theirs instead of sitting in a band above every window. The page-level
	// shell the layout ships is moved here once, before any panel is opened.
	var host = $('#browser');
	if (host.length) {
		$('.assistant_view').each(function () {
			if ($(this).parent()[0] !== host[0]) { host.append(this); }
		});
	}
	$('.assistant_view:not([drag_armed])').each(function () {
		var panel = $(this);
		assistantBarPaint(panel);
		panel.attr('drag_armed', '1');
		var dragFrom = null;
		var dragFromTile = null;
		var dragFromStack = null;
		panel.draggable({
			revert: 'false',
			handle: '.assistant_header',
			// a few pixels of travel before a drag begins (with the touch threshold in
			// touch-threshold.js), so a tap never moves the panel
			distance: 8,
			cancel: '.assistant_anchor, .assistant_new, .assistant_close, .assistant_minimize, .assistant_config, .assistant_confirm, .assistant_confirm_delete, .assistant_staged_open, input, button, label, textarea',
			start: function (e, ui) {
				var p = $(this);
				dragFrom = { x: e.pageX, y: e.pageY };
				dragFromStack = (typeof windowTiledSlot == 'function' && windowTiledSlot(p) >= 0) ? windowTiledStackId(p) : null;
				// A half-snapped associate gives the hand its free box back, just as a
				// half window does: the drag leaves the edge at the size it had before.
				var snapped = p.attr('view');
				if (snapped == 'left' || snapped == 'right') {
					var free = null;
					try { free = JSON.parse(p.attr('free_dimensions') || 'null'); } catch (err) { free = null; }
					if (!free || !(free.width > 0) || !(free.height > 0)) { free = { width: 480, height: 640 }; }
					var mouse = (typeof mouse_position == 'function') ? mouse_position() : { x: 0, y: 0 };
					var wide = (typeof numeral == 'function') ? numeral(free.width).value() : parseFloat(free.width);
					var view_w = $(window).width();
					var home_left = parseFloat(p.css('left')) || 0;
					var left = (wide < view_w) ? Math.max(0, Math.min(view_w - wide, mouse.x - (wide / 2))) : 0;
					var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
					var taskbar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
					p.css({
						'position': 'fixed',
						'width': wide + 'px',
						'height': free.height + 'px',
						'left': left + 'px',
						'top': Math.max(limit, parseFloat(p.css('top')) || 0) + 'px',
						'max-height': Math.max(180, $(window).height() - limit - taskbar - 16) + 'px'
					});
					// the grab offset was measured against the half width, so move the
					// drag's anchor to the restored width's middle
					var inst = p.data('ui-draggable');
					if (inst && inst.offset && inst.offset.click) { inst.offset.click.left += home_left - left; }
					ui.position.left = left;
					p.removeAttr('view');
					p.attr('free_dimensions', JSON.stringify({
						'width': free.width, 'height': free.height,
						'left': left, 'top': parseFloat(p.css('top')) || 0,
						'vw': view_w, 'vh': $(window).height()
					}));
				}
				dragFromTile = {
					left: parseFloat(p.css('left')) || 0,
					top: parseFloat(p.css('top')) || 0,
					width: parseFloat(p.css('width')) || 0,
					height: parseFloat(p.css('height')) || 0
				};
				// the free box a later half-snap can grow back from: a panel the person
				// sized for themselves keeps that size when it leaves an edge
				if (!snapped) {
					p.attr('free_dimensions', JSON.stringify({
						'width': dragFromTile.width, 'height': dragFromTile.height,
						'left': dragFromTile.left, 'top': dragFromTile.top,
						'vw': $(window).width(), 'vh': $(window).height()
					}));
				}
				if (typeof windowTiledDragging != 'undefined') { windowTiledDragging = true; }
			},
			drag: function (e, ui) {
				var p = $(this);
				// A window may be dragged across an edge with part of it off the desk;
				// the associate keeps the same range of motion instead of being pinned
				// wholly inside the glass.
				if (!windowPhoneChecker() && typeof windowTiledPreview == 'function') {
					windowTiledPreview(p, mouse_position(), dragFromTile, dragFromStack, []);
				}
			},
			stop: function () {
				var p = $(this);
				var d = (typeof mouse_position == 'function') ? mouse_position() : null;
				var moved = dragFrom && d && (Math.abs(d.x - dragFrom.x) > 4 || Math.abs(d.y - dragFrom.y) > 4);
				var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
				var taskbar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
				// A drop near the top snaps under the same line a window snaps to; the
				// drag itself is free to cross the edges, as a window's is.
				if (d && d.y < limit + 10) { p.css({ 'top': limit + 'px' }); }
				if (!windowPhoneChecker() && moved) {
					var edge = (typeof windowHalfEdgeAt == 'function') ? windowHalfEdgeAt(d.x) : '';
					if (edge) {
						// the edge owns the drop: leave the pile and take the half
						if (typeof windowTiledLeave == 'function') { windowTiledLeave(p, true); }
						// the box the half grows back from is the free box this drag
						// started with, kept even if an older place did not carry one
						if (!p.attr('free_dimensions') && dragFromTile) {
							p.attr('free_dimensions', JSON.stringify({
								'width': dragFromTile.width, 'height': dragFromTile.height,
								'left': dragFromTile.left, 'top': dragFromTile.top,
								'vw': $(window).width(), 'vh': $(window).height()
							}));
						}
						if (typeof windowHalfski == 'function') { windowHalfski(p, edge); }
						if (typeof windowHalfRect == 'function') { p.css('max-height', Math.max(180, windowHalfRect(edge).height) + 'px'); }
					}
					else if (typeof windowTiledJoinOrLeave == 'function') {
						windowTiledJoinOrLeave(p, { x: d.x, y: d.y }, dragFromTile, dragFromStack, []);
						p.css('max-height', Math.max(180, $(window).height() - limit - taskbar - 16) + 'px');
					}
				}
				if (typeof windowTiledPreview == 'function') { windowTiledPreview(p, null, null, dragFromStack, []); }
				// a tiled panel's place is the pile's; a free one keeps its own spot
				if (typeof windowTiledSlot != 'function' || windowTiledSlot(p) < 0) {
					jawnosPanelPosSave('guide:' + (p.attr('conversation') || 'assistant'), p);
					if (typeof assistantRaise == 'function') { assistantRaise(p); }
				}
				p.find('.assistant_question').each(function () { if (typeof assistantGrowInput == 'function') { assistantGrowInput(this); } });
				if (typeof windowTiledDragging != 'undefined') { windowTiledDragging = false; }
				dragFrom = null;
				dragFromTile = null;
				dragFromStack = null;
			}
		});
		if (typeof jawnosPanelResizable == 'function') {
			jawnosPanelResizable(panel, function (p) { return 'guide:' + (p.attr('conversation') || 'assistant'); });
		}
	});

	assistantIconInitializer();
}

// The element under the pointer that a drop would land on, skipping the drag
// helper, the assistant panels and the page itself. Both the live highlight and
// the drop use this one answer, so what is outlined is exactly what is taught.
function assistantElementAt(clientX, clientY) {
	var stack = document.elementsFromPoint(clientX, clientY) || [];
	for (var si = 0; si < stack.length; si++) {
		var cand = stack[si];
		if (cand === document.body || cand === document.documentElement) { continue; }
		if ($(cand).closest('.assistant_view, .ui-draggable-dragging, .assistant_drop_bullseye').length) { continue; }
		return cand;
	}
	return null;
}

// The bullseye that replaces the assistant's logo while it is dragged: a ring
// with a dot, so the person sees a pointer rather than a copy of the window.
function assistantDropBullseye() {
	return $('<div class="assistant_drop_bullseye" aria-hidden="true">'
		+ '<span class="assistant_drop_ring"></span><span class="assistant_drop_dot"></span></div>');
}

var jawnos_assistant_drop_el = null;

// Outline the candidate under the pointer, and only it.
function assistantDropHighlight(el) {
	if (jawnos_assistant_drop_el && jawnos_assistant_drop_el !== el) {
		$(jawnos_assistant_drop_el).removeClass('assistant_drop_target');
	}
	jawnos_assistant_drop_el = el || null;
	if (jawnos_assistant_drop_el) { $(jawnos_assistant_drop_el).addClass('assistant_drop_target'); }
}

// Flash the border of the element the drop landed on, so the person can see the
// guide looked at that one. Removed after the animation, leaving no class behind.
function assistantDropFlash(el) {
	if (!el) { return; }
	var $e = $(el);
	$e.addClass('assistant_drop_flash');
	setTimeout(function () { $e.removeClass('assistant_drop_flash'); }, 1900);
}

// The assistant's own button rides in the start menu, which the socket fetches
// anew on every open, so the drag is armed once at load for the copy the page
// ships with and again over there after each fetch.
function assistantIconInitializer() {
	// the start-menu button, its taskbar pin, and each panel's own corner icon:
	// drag any of them onto something and the guide looks at whatever is under
	// the pointer (the panels' copies are excluded from the panel-move handle
	// above). Armed once per element - the taskbar re-lays its pins and the
	// start menu refetches, so a fresh copy arrives unarmed.
	$('#assistant:not([icon_armed]), .assistant_anchor:not([icon_armed]), .taskbar_pin[sel$="#assistant"]:not([icon_armed])').each(function () {
		$(this).attr('icon_armed', '1');
		$(this).draggable({
			appendTo: "body",
			helper: assistantDropBullseye,
			revert: "invalid",
			zIndex: 999999,
			cursorAt: { top: 12, left: 12 },
			// the button is both a tap (open the associate) and a drag (drop it on a
			// picture): a little travel before a drag begins keeps a tap a tap (with the
			// touch threshold in touch-threshold.js)
			distance: 10,
			cancel: '',
			start: function(p,ui) {
				jawnos_assistant_dragging = true;
				assistantDropHighlight(null);
			},
			drag: function(p,ui) {
			  ui.position.left = p.pageX - 12;
			  ui.position.top = p.pageY - 12;
			  // outline whatever the bullseye is over, so a drop is never a guess
			  assistantDropHighlight(assistantElementAt(p.clientX, p.clientY));
			},
			stop: function(p,ui) {
			setTimeout(function () { jawnos_assistant_dragging = false; }, 0);
			$(this).css('opacity', '1');
			
			// 2. The same element the live highlight named, so the drop lands where
			// the outline was. Fall back to the page when nothing else is under it.
			var elementLandedOn = assistantElementAt(p.clientX, p.clientY) || document.body;
			assistantDropHighlight(null);
			if (elementLandedOn !== document.body) { assistantDropFlash(elementLandedOn); }
			var $target = $(elementLandedOn);
			// a picture is something to look at; an icon is a piece of the program,
			// and both are <img> elements, so ask the markers rather than the tag
			var picture = !assistantImageIsControl(elementLandedOn);
			var base64Data;
			// Set a maximum bound for width or height (Qwen handles 400px - 600px beautifully)
			var maxDimension = 600; 
			var image;
			var audio;
			if ($target.is('img') && picture) {
				var imgElement = $target[0]; // Get raw DOM element
				
				var origWidth = imgElement.naturalWidth || imgElement.width;
				var origHeight = imgElement.naturalHeight || imgElement.height;
				
				// Calculate new scaled dimensions
				var scale = Math.min(maxDimension / origWidth, maxDimension / origHeight, 1);
				var newWidth = origWidth * scale;
				var newHeight = origHeight * scale;

				var canvas = document.createElement('canvas');
				canvas.width = newWidth;
				canvas.height = newHeight;
				
				var ctx = canvas.getContext('2d');
				ctx.drawImage(imgElement, 0, 0, newWidth, newHeight);
				image = canvas.toDataURL('image/png');
				base64Data = image.split(',')[1];

			} else if ($target.is('canvas')) {
				var canvasElement = $target[0];
				
				var origWidth = canvasElement.width;
				var origHeight = canvasElement.height;
				
				var scale = Math.min(maxDimension / origWidth, maxDimension / origHeight, 1);
				var newWidth = origWidth * scale;
				var newHeight = origHeight * scale;

				// Create a temporary downsized canvas
				var tempCanvas = document.createElement('canvas');
				tempCanvas.width = newWidth;
				tempCanvas.height = newHeight;
				
				var ctx = tempCanvas.getContext('2d');
				ctx.drawImage(canvasElement, 0, 0, newWidth, newHeight);
				image = tempCanvas.toDataURL('image/png');
				base64Data = image.split(',')[1];

			} else if ($target.is('video')) {
				var videoElement = $target[0];
				
				var origWidth = videoElement.videoWidth || videoElement.width || 600;
				var origHeight = videoElement.videoHeight || videoElement.height || 400;
				
				var scale = Math.min(maxDimension / origWidth, maxDimension / origHeight, 1);
				var newWidth = origWidth * scale;
				var newHeight = origHeight * scale;
				
				var canvas = document.createElement('canvas');
				canvas.width = newWidth;
				canvas.height = newHeight;
				
				var ctx = canvas.getContext('2d');
				ctx.drawImage(videoElement, 0, 0, newWidth, newHeight);
				image = canvas.toDataURL('image/png');
				base64Data = image.split(',')[1];
			} else if ($target.is('audio')) {
				audio = $target.attr('src');
			}
			
			if (image || audio) {
				assistantDrop(assistantPanel(this), { image: image, base64: base64Data, audio: audio });
			}
			else {
				// a control, a window, or an icon drawn as a picture: the person
				// wants help with the program, not a description of its artwork
				assistantHelpFor(assistantPanel(this), elementLandedOn);
			}

		}
	});
	});
}

// The taskbar rebuilds its pins whenever the order changes, so re-arm the
// assistant's drag each time it lays them out (a pinned assistant is a
// .taskbar_pin with sel="#start_menu #assistant").
$(function () {
	if (typeof jawnosTaskbarOrderApply == 'function') {
		var base = jawnosTaskbarOrderApply;
		jawnosTaskbarOrderApply = function () {
			var r = base.apply(this, arguments);
			assistantIconInitializer();
			return r;
		};
	}
});

$(document).on('click dblclick mouseenter mouseleave keydown keyup change submit focus blur input', function(e) {
	nfcListener();
});


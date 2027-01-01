// ---- LoRaWAN ---------------------------------------------------------------
// The settings are the deck's own record and stay shared; the panel and the
// "already loaded" flag are this window's view.
function chatLoraSetStatus(label, state, el) {
	mailQuery(el, '#chat_lora_state').text(label || 'checking').attr('data-state', state || 'unknown');
}

function chatLoraFill(s, el) {
	if (!s || typeof s !== 'object') { return; }
	mailQuery(el, '#lorawan_enabled').prop('checked', s.enabled == 'on');
	mailQuery(el, '#lorawan_band').val(s.band || 'EU433');
	mailQuery(el, '#lorawan_subband').val(s.subband || 1);
	mailQuery(el, '#lorawan_join_eui').val(s.join_eui || '');
	mailQuery(el, '#lorawan_dev_eui').val(s.dev_eui || '');
	mailQuery(el, '#lorawan_fport').val(s.fport || 1);
	mailQuery(el, '#lorawan_confirmed').prop('checked', s.confirmed == 'on');
	if (s.webhook_url) { mailQuery(el, '#lorawan_webhook').val(s.webhook_url); }
	mailQuery(el, '#lorawan_app_key').attr('placeholder', s.has_app_key ? 'saved - leave blank to keep' : '32 hex');
	var st = mailState(mailWindowFor(el));
	if (st) { st.loraLoaded = true; }
}

function chatLoraRefresh(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	if (!mailQuery(win, '#chat_lora_panel').length) { return; }
	if (!st || !st.loraLoaded) {
		$.get('/manager/lorawan/settings', function (r) {
			if (r && r.ok) { chatLoraFill(r, win); }
		});
	}
	$.get('/manager/lorawan/status', function (r) {
		if (!r) { chatLoraSetStatus('no deck', 'off', win); return; }
		var res = r.result || (r.devices && r.devices[0] && r.devices[0].result) || null;
		if (!res) {
			chatLoraSetStatus('no deck', 'off', win);
			mailQuery(win, '#lorawan_status').text(r.error || 'No LoRa-capable T-Deck is online.');
			return;
		}
		var joined = res.joined == 'yes';
		var enabled = res.enabled == 'on';
		chatLoraSetStatus(joined ? 'joined' : (enabled ? 'not joined' : 'off'), joined ? 'on' : (enabled ? 'unknown' : 'off'), win);
		var bits = [];
		if (res.band) { bits.push(res.band); }
		if (res.max_payload) { bits.push('max ' + res.max_payload + ' bytes'); }
		if (res.error) { bits.push(res.error); }
		if (res.rssi) { bits.push('RSSI ' + res.rssi + ' dBm'); }
		mailQuery(win, '#lorawan_status').text(bits.join(' · '));
	});
}

$(document).on('click', '#lorawan_save', function () {
	var el = this;
	chatLoraSetStatus('saving', 'unknown', el);
	var data = {
		enabled: mailQuery(el, '#lorawan_enabled').is(':checked') ? 'on' : '',
		band: mailQuery(el, '#lorawan_band').val() || 'EU433',
		subband: mailQuery(el, '#lorawan_subband').val() || 1,
		join_eui: mailQuery(el, '#lorawan_join_eui').val() || '',
		dev_eui: mailQuery(el, '#lorawan_dev_eui').val() || '',
		app_key: mailQuery(el, '#lorawan_app_key').val() || '',
		fport: mailQuery(el, '#lorawan_fport').val() || 1,
		confirmed: mailQuery(el, '#lorawan_confirmed').is(':checked') ? 'on' : ''
	};
	$.post('/manager/lorawan/settings', data, function (r) {
		if (!r || !r.ok) {
			mailQuery(el, '#lorawan_status').text((r && r.error) || 'Could not save the LoRaWAN settings.');
			chatLoraSetStatus('error', 'off', el);
			return;
		}
		chatLoraFill(r.settings || {}, el);
		mailQuery(el, '#lorawan_app_key').val('');
		if (r.push && !r.push.ok) {
			mailQuery(el, '#lorawan_status').text((r.push.error || 'No T-Deck answered.') + ' The settings are saved here.');
		}
		else {
			mailQuery(el, '#lorawan_status').text('Saved and sent to the deck.');
		}
		chatLoraRefresh(el);
	}).fail(function () {
		mailQuery(el, '#lorawan_status').text('Could not reach the manager.');
		chatLoraSetStatus('error', 'off', el);
	});
});

$(document).on('click', '#lorawan_join', function () {
	var el = this;
	chatLoraSetStatus('joining', 'unknown', el);
	mailQuery(el, '#lorawan_status').text('Joining the network…');
	$.post('/manager/lorawan/join', {}, function (r) {
		if (!r || !r.ok) {
			mailQuery(el, '#lorawan_status').text((r && r.error) || 'The deck could not join.');
			chatLoraSetStatus('not joined', 'off', el);
			return;
		}
		mailQuery(el, '#lorawan_status').text('Joined.');
		chatLoraRefresh(el);
	});
});

$(document).on('click', '#lorawan_test', function () {
	var el = this;
	mailQuery(el, '#lorawan_status').text('Sending a test uplink…');
	$.post('/manager/lorawan/send', { message: 'JawnOS LoRa test' }, function (r) {
		if (!r || !r.ok) {
			mailQuery(el, '#lorawan_status').text((r && r.error) || 'The deck could not send.');
			return;
		}
		mailQuery(el, '#lorawan_status').text('Test sent.');
	});
});

$(document).on('click', '#lorawan_copy_webhook', function () {
	var text = mailQuery(this, '#lorawan_webhook').val() || '';
	if (!text) { return; }
	if (navigator.clipboard && navigator.clipboard.writeText) {
		navigator.clipboard.writeText(text);
	}
	else {
		mailQuery(this, '#lorawan_webhook').trigger('select');
		document.execCommand('copy');
	}
});

// Live envelopes are rendered by the shared server template, which does not
// know a window is Chat. Dress any old-style message that lands in the chat
// shell: strip the mailbox floats and give it the same bubble classes the
// initial render already wears. With no root, dress the window in front.
function chatDressMessages(root) {
	var win = (root === undefined || root === null) ? mailFrontWindow() : mailWind(root);
	// Chat only: dressing strips the shared template's inline bubble styles,
	// which the Pen window's pills still wear (their fill and border live
	// there), so a dressed Pen message arrives with no bubble at all.
	if (win.length && !mailRoot(win).hasClass('chat_shell')) { return; }
	var scope = win.length ? win : $('#mail');
	scope.find('.mailbox_message').each(function () {
		var b = $(this);
		if (b.hasClass('chat_bubble')) { return; }
		var inner = b.children('span').first();
		if (!inner.length) { return; }
		var outgoing = ((inner.attr('style') || '').indexOf('float:right') >= 0);
		b.addClass('chat_bubble ' + (outgoing ? 'chat_out' : 'chat_in')).removeAttr('style');
		inner.removeAttr('style').addClass('chat_bubble_inner');
		inner.find('.time').removeAttr('style').addClass('chat_time');
		inner.find('b').removeAttr('style').addClass('chat_sender');
		inner.find('.mailbox_message_contents').removeAttr('style').addClass('chat_text');
	});
}

// ---- landing on the newest message ---------------------------------------
// The window is inserted before the browser has laid out its messages, so one
// scrollTop at insert time can land short; a few passes settle it on the last
// bubble. The socket also replaces messages as they arrive, so the thread stays
// pinned briefly while those replacements grow the list.
function chatPinBottomGo(el) {
	var box = mailQuery(el, '#mailbox')[0];
	if (!box) { return; }
	box.scrollTop = box.scrollHeight;
	var st = mailState(mailWindowFor(el));
	if (st) { st.pinned = true; }
}

function chatPinnedNow(el) {
	var box = mailQuery(el, '#mailbox')[0];
	if (!box) { return false; }
	return (box.scrollHeight - box.scrollTop - box.clientHeight) < 60;
}

function chatScrollBottom(el) {
	var win = mailWindowFor(el);
	if (!mailRoot(win).hasClass('chat_shell')) { return; }
	var st = mailState(win);
	if (st) { st.autoScrollUntil = Date.now() + 3000; }
	var go = function () {
		if (!mailRoot(win).hasClass('chat_shell')) { return; }
		chatPinBottomGo(win);
	};
	go();
	if (window.requestAnimationFrame) {
		requestAnimationFrame(function () { requestAnimationFrame(go); });
	}
	setTimeout(go, 80);
	setTimeout(go, 240);
	setTimeout(go, 600);
}

// A live message keeps a pinned thread at its foot.
function chatKeepPinned(el) {
	var win = mailWindowFor(el);
	if (!mailRoot(win).hasClass('chat_shell')) { return; }
	var st = mailState(win);
	if (!st || st.pinned) { chatPinBottomGo(win); }
}

// A real scroll gesture means the person is reading, so stop pinning.
// Evaluating after the gesture (rather than on every scroll event) keeps the
// browser's own scroll clamping during a keyboard resize out of the decision.
$(document).on('wheel touchmove', '.chat_shell #mailbox', function () {
	var win = mailWindowFor(this);
	var st = mailState(win);
	if (st) {
		st.autoScrollUntil = 0;
		clearTimeout(st.pinGestureTimer);
		st.pinGestureTimer = setTimeout(function () { if (st) { st.pinned = chatPinnedNow(win); } }, 220);
	}
});
$(document).on('touchend mouseup', '.chat_shell #mailbox', function () {
	var win = mailWindowFor(this);
	var st = mailState(win);
	if (st) {
		clearTimeout(st.pinGestureTimer);
		st.pinned = chatPinnedNow(win);
	}
});

// Both the composer (the textarea growing) and the message box (the keyboard
// shrinking the window) change size without a render. Follow either, and keep a
// pinned thread at the foot.
function chatObservePin(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	if (!st) { return; }
	if (st.pinObserver) { st.pinObserver.disconnect(); st.pinObserver = null; }
	if (!window.ResizeObserver || !mailRoot(win).hasClass('chat_shell')) { return; }
	var box = mailQuery(win, '#mailbox')[0];
	var composer = mailQuery(win, '#just_hit_send')[0];
	if (!box) { return; }
	st.pinObserver = new ResizeObserver(function () {
		if (st.pinned) { chatPinBottomGo(win); }
	});
	st.pinObserver.observe(box);
	if (composer) { st.pinObserver.observe(composer); }
}

function chatViewportChanged() {
	$('.wind[app="chat"]').each(function () {
		var win = $(this);
		var st = mailState(win);
		if (!st) { return; }
		if (typeof chatMenuModeApply === 'function') { chatMenuModeApply(win); }
		clearTimeout(st.viewportTimer);
		// after the window has taken its new size (windowFit is debounced)
		st.viewportTimer = setTimeout(function () {
			if (st.pinned) { chatScrollBottom(win); }
		}, 120);
	});
}
window.addEventListener('resize', chatViewportChanged);
if (window.visualViewport) { window.visualViewport.addEventListener('resize', chatViewportChanged); }

// ---- rail: menu, subheadings and remembered scroll ------------------------
// On a phone the rail is a drawer over the conversation. Its default follows
// the container query the stylesheet uses (closed when the shell is narrow,
// open on a desk); the menu's own choice is remembered and wins after that.
function chatRailNarrow(el) {
	var shell = mailQuery(el, '.chat_shell')[0];
	if (shell) {
		var width = shell.getBoundingClientRect().width;
		if (width) { return width <= 720; }
	}
	return window.matchMedia('(max-width: 760px)').matches;
}

function chatRailApply(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	if (!st) { return; }
	var rail = mailQuery(win, '#mail_sidebar');
	if (!rail.length || !mailRoot(win).hasClass('chat_shell')) { return; }
	var pref = st.sidebar == null ? localStorage.getItem(mailChoiceKey('mail_sidebar', win)) : (st.sidebar ? 'on' : 'off');
	var open = (pref == 'on') ? true : (pref == 'off') ? false : !chatRailNarrow(win);
	rail.toggle(open);
	mailQuery(win, '#conversation').show();
	mailQuery(win, '#mail_hamburger').attr('aria-expanded', open ? 'true' : 'false');
	chatGroupsApply(win);
	chatMenuModeApply(win);
	if (open) { chatScrollRestore(win); }
}

// While the menu is open the header names the menu's subsections instead of the
// room or contact behind it, and the selected subsection fills the rail:
// Recent, Messages, People or the open section's panel. The name returns as soon
// as the thread is shown. On a wide two-pane window the menu button switches the
// side rail into the same menu mode; closing it returns the conversation's name.
function chatMenuModeApply(el) {
	var win = mailWindowFor(el);
	var shell = mailQuery(win, '.chat_shell');
	if (!shell.length) { return; }
	var st = mailState(win);
	var rail = mailQuery(win, '#mail_sidebar');
	var narrow = chatRailNarrow(win);
	var menu = rail.length && rail.is(':visible') && (narrow || (st && st.chatMenuMode));
	if (menu && narrow && st) { st.chatMenuMode = true; }
	shell.toggleClass('chat_menu_mode', !!menu);
	if (!menu) {
		mailQuery(win, '.chat_shell .chat_rail > .chat_rail_group').prop('hidden', false);
		chatGroupsApply(win);
		return;
	}
	var view = (st && st.chatMenuView) || '';
	var recent = mailQuery(win, '.chat_shell [data-chat_group_body="recent"]');
	var messages = mailQuery(win, '.chat_shell [data-chat_group_body="messages"]');
	var people = mailQuery(win, '.chat_shell [data-chat_group_body="people"]');
	var panel = mailQuery(win, '.chat_shell [data-chat_group_body="panel"]');
	if (view == 'recent' && !recent.length) { view = ''; }
	if (view == 'messages' && !messages.length) { view = ''; }
	if (view == 'people' && !people.length) { view = ''; }
	if (view == 'section' && !panel.length) { view = ''; }
	if (!view) {
		view = recent.length ? 'recent' : (messages.length ? 'messages' : (people.length ? 'people' : 'section'));
		if (st) { st.chatMenuView = view; }
	}
	var show_key = view == 'section' ? 'panel' : view;
	mailQuery(win, '.chat_shell .chat_rail > .chat_rail_group').each(function () {
		var group = $(this);
		var body = group.find('[data-chat_group_body]').first();
		var key = body.attr('data-chat_group_body') || '';
		var show = key == show_key;
		group.prop('hidden', !show);
		if (show) {
			body.prop('hidden', false);
			group.find('.chat_rail_subhead').first().attr('aria-expanded', 'true');
		}
	});
	var section = chatRailSection(win);
	mailQuery(win, '.chat_shell .chat_menu_pill').each(function () {
		var pill = $(this);
		var kind = pill.attr('data-chat-pill') || '';
		var active = (view == 'section')
			? (kind == 'section' && pill.attr('data-section') == section)
			: (kind == view && kind != 'section');
		pill.toggleClass('active', active);
	});
}

// Picking a conversation closes the phone drawer; on a wide window the side
// rail stays, but the header leaves menu mode so the contact or room name is
// shown. Picking a section keeps the menu open, because that section's list
// lives in the rail.
function chatRailAutoClose(el) {
	var win = mailWindowFor(el);
	if (!mailRoot(win).hasClass('chat_shell')) { return; }
	var st = mailState(win);
	if (chatRailNarrow(win)) {
		if (st) { st.sidebar = false; st.chatMenuMode = false; }
		localStorage.setItem(mailChoiceKey('mail_sidebar', win), 'off');
		mailQuery(win, '#mail_sidebar').hide();
		chatMenuModeApply(win);
	}
	else {
		if (st) { st.chatMenuMode = false; }
		chatMenuModeApply(win);
	}
}

// The rail's position belongs to the section it was showing, so sms -> dial ->
// sms returns to the row the person was looking at. Each list keeps its own
// position too, for the subheadings that hold one. The key is per window once a
// second Chat is open, so two rails do not overwrite each other.
function chatRailSection(el) {
	return mailQuery(el, '.mail_subsection.active').attr('section') || 'sms';
}

function chatScrollSave(el) {
	var win = mailWindowFor(el);
	var rail = mailQuery(win, '.chat_shell .chat_rail')[0];
	if (rail) { localStorage.setItem(mailChoiceKey('chat_scroll_rail_' + chatRailSection(win), win), rail.scrollTop); }
	mailQuery(win, '.chat_shell .chat_rail [data-chat-scroll]').each(function () {
		localStorage.setItem(mailChoiceKey('chat_scroll_' + $(this).attr('data-chat-scroll'), win), this.scrollTop);
	});
}

function chatScrollRestore(el) {
	var win = mailWindowFor(el);
	var rail = mailQuery(win, '.chat_shell .chat_rail')[0];
	if (rail) {
		var top = parseInt(localStorage.getItem(mailChoiceKey('chat_scroll_rail_' + chatRailSection(win), win)) || '', 10);
		if (!isNaN(top)) { rail.scrollTop = top; }
	}
	mailQuery(win, '.chat_shell .chat_rail [data-chat-scroll]').each(function () {
		var top = parseInt(localStorage.getItem(mailChoiceKey('chat_scroll_' + $(this).attr('data-chat-scroll'), win)) || '', 10);
		if (!isNaN(top)) { this.scrollTop = top; }
	});
}

// A subheading carries data-chat_group and hides the list beside it
// (data-chat_group_body). "off" is remembered so Known can stay folded away.
function chatGroupsApply(el) {
	var win = mailWindowFor(el);
	mailQuery(win, '.chat_shell .chat_rail_subhead').each(function () {
		var key = $(this).attr('data-chat_group') || '';
		var hidden = localStorage.getItem(mailChoiceKey('chat_group_' + key, win)) == 'off';
		$(this).attr('aria-expanded', hidden ? 'false' : 'true');
		mailQuery(win, '.chat_shell [data-chat_group_body="' + key + '"]').prop('hidden', hidden);
	});
}

$(document).on('click', '.chat_shell .chat_rail_subhead', function () {
	var win = mailWindowFor(this);
	var key = $(this).attr('data-chat_group') || '';
	var body = mailQuery(win, '.chat_shell [data-chat_group_body="' + key + '"]');
	var open = body.prop('hidden');
	body.prop('hidden', !open);
	$(this).attr('aria-expanded', open ? 'true' : 'false');
	localStorage.setItem(mailChoiceKey('chat_group_' + key, win), open ? 'on' : 'off');
	if (open) { chatScrollRestore(win); }
});

// ---- menu pills: the rail's subsections in the header ----------------------
// A pill selects one menu subsection and it fills the rail: Recent, Messages and
// People each show only their list, and a section pill switches the open section
// and shows its panel, keeping the menu in hand.
$(document).on('click', '.chat_shell .chat_menu_pill[data-chat-pill="recent"], .chat_shell .chat_menu_pill[data-chat-pill="messages"], .chat_shell .chat_menu_pill[data-chat-pill="people"]', function () {
	var win = mailWindowFor(this);
	var st = mailState(win);
	if (st) { st.chatMenuView = $(this).attr('data-chat-pill') || ''; }
	chatMenuModeApply(win);
	chatScrollRestore(win);
});

$(document).on('click', '.chat_shell .chat_menu_pill[data-chat-pill="section"]', function () {
	var section = $(this).attr('data-section') || '';
	if (!section) { return; }
	var win = mailWindowFor(this);
	var st = mailState(win);
	if (st) { st.chatMenuView = 'section'; }
	if (typeof chatScrollSave === 'function') { chatScrollSave(this); }
	mailMaker({ sidebar: 1, settings: [{ setting: 'subsection', value: section }] }, $(this).closest('.wind').attr('app'), this);
});

// scroll events do not bubble, so listen in the capture phase to catch the rail
// (and each list that can scroll inside it) however it was rendered.
document.addEventListener('scroll', function (e) {
	var el = e.target;
	if (!el || !el.closest || !$(el).closest('.chat_shell .chat_rail').length) { return; }
	var win = mailWind(el);
	var st = mailState(win);
	if (st) {
		clearTimeout(st.scrollTimer);
		st.scrollTimer = setTimeout(function () { chatScrollSave(win); }, 140);
	}
}, true);

$(function () {
	$('.wind[app="chat"]').each(function () {
		if (!$(this).find('.chat_shell').length) { return; }
		chatDressMessages(this);
		chatRailApply(this);
		chatTransportOptions(this);
		chatScrollBottom(this);
		chatObservePin(this);
	});
});

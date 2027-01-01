// The IDE's agent mode: a conversation rail and an inline coding chat where the
// project tree and editor sit in files mode. The chat is the same `.coding_chat`
// the other apps mount, so the Coding agent's renderers (steps, thinking,
// subagents, the answer as it arrives) are reused rather than reimplemented.
// This file is loaded with the IDE lazy chunk, after coding.js has defined those
// renderers. The host rides every call now so a later phase can proxy a run to
// the machine that owns the repo; today it is always local.

var ide_agent_timer = null;
var ide_agent_selected = null;
var ide_agent_refreshing = 0;
var ide_agent_running_states = {
	queued: 1,
	active: 1,
	thinking: 1,
	subagents: 1,
	awaiting_approval: 1
};

function ideAgentT(text) {
	return (typeof jawnosT === 'function') ? jawnosT.apply(null, arguments) : text;
}

var ide_agent_models = [];
var ide_agent_model_defaults = {};
var ide_agent_trash = 0;
// The ticked threads for a bulk archive/restore/delete, keyed by name+host so
// the 5s rail refresh (which rebuilds rows when the list moves) cannot untick
// a selection the person is still holding. Pruned on each refresh to threads
// the current view still lists, and cleared when the trash view flips.
var ide_agent_checked = {};
var ide_agent_bulk_busy = 0;
var ide_agent_menu = null;
var ide_agent_config = null;
// The house defaults for new conversations (model/thinking/level/auto-approve,
// '' = unset). They ride thread replies as `defaults`; a thread's own choices
// always win over them, so they are only ever painted into the defaults row.
var ide_agent_defaults = null;
// The rail is a window too: a house with thousands of threads must not build a
// row for every one. The newest (and any running) rows are shown, the selected
// row is kept in view, and "Show more" grows the window.
var ide_agent_rail_limit = 80;
var ide_agent_rail_step = 80;

// ---- the rail as a sidebar ------------------------------------------------
// A wide window shows the conversation rail beside the chat; a phone hides it,
// and the menu button (or the Conversations button on the empty pane) brings it
// back. Selecting a conversation on a phone puts the chat in front again. The
// wide-window choice is remembered per browser.
function ideAgentSidebarNarrow() {
	return (window.innerWidth || 0) <= 760;
}

function ideAgentSidebarOpen() {
	return ($('#ide').attr('data-ide-sidebar') || '') === 'open';
}

function ideAgentSidebarSet(open) {
	open = !!open;
	$('#ide').attr('data-ide-sidebar', open ? 'open' : 'closed');
	try { localStorage.setItem('ide_sidebar_agent', open ? 'open' : 'closed'); } catch (e) { /* a nicety */ }
	if (!open) { ideAgentDefaultsClose(); }
	if (open) { ideAgentRefresh(); }
}

function ideAgentSidebarToggle() {
	ideAgentSidebarSet(!ideAgentSidebarOpen());
}

function ideAgentSidebarInit() {
	var stored = '';
	try { stored = localStorage.getItem('ide_sidebar_agent') || ''; } catch (e) { stored = ''; }
	var open = (stored === 'open' || stored === 'closed') ? (stored === 'open') : !ideAgentSidebarNarrow();
	$('#ide').attr('data-ide-sidebar', open ? 'open' : 'closed');
}

// The model and thinking choices belong to the conversation, not the pane: a new
// thread starts on the house's choices and keeps whatever it is given. The
// pickers write only the field that changed, so one cannot reset another.
function ideAgentConfigApply(config) {
	if (!config || typeof config !== 'object') { return; }
	ide_agent_config = config;
	var panel = ideAgentPanel();
	if (panel.length) {
		panel.data('coding_model', config.model || '');
		panel.data('coding_thinking', config.thinking || 'off');
		panel.data('coding_thinking_level', config.thinking_level || '');
		panel.data('coding_thinks', config.thinks ? 1 : 0);
		panel.data('coding_folder', config.folder || '');
		panel.data('coding_access', (config.access === 'off' || config.access === 'guard') ? config.access : 'sandbox');
		panel.data('coding_auto_approve', config.auto_approve === 'on' ? 'on' : 'off');
	}
	ideAgentAccessPaint(config.access);
	ideAgentAutoApprovePaint(config.auto_approve);
	var model = $('#ide_agent .ide_agent_model');
	if (model.length && config.model) {
		if (!model.find('option').filter(function () { return $(this).val() === config.model; }).length) {
			model.append($('<option></option>').val(config.model).text(config.model));
		}
		model.val(config.model);
		if (typeof window.jawnosModelPickerScan === 'function') { window.jawnosModelPickerScan(model[0]); }
		if (typeof window.jawnosModelPickerSync === 'function') { window.jawnosModelPickerSync(model[0]); }
	}
	$('#ide_agent .ide_agent_think').val(config.thinking === 'on' ? 'on' : 'off');
	$('#ide_agent .ide_agent_think_level').val(config.thinking_level || '');
	var folder = $('#ide_agent .ide_agent_folder');
	if (folder.length && config.folder) { folder.val(config.folder); }
	// Defaults for new conversations ride the thread config when the host
	// nests them there; storing and painting them here leaves this thread's
	// own controls above untouched (its choices always win).
	if (config.defaults && typeof config.defaults === 'object') {
		ide_agent_defaults = config.defaults;
		ideAgentDefaultsPaint();
	}
	ideAgentConfigControls();
}

// A model that cannot reason has nothing to switch on, so both thinking controls
// are disabled rather than offering an effort a call would have to drop.
function ideAgentConfigControls() {
	var thinks = false;
	var model = $('#ide_agent .ide_agent_model');
	if (model.length) {
		var opt = model.find('option:selected');
		thinks = (opt.attr('data-thinks') || '0') === '1';
	}
	else if (ide_agent_config) { thinks = !!ide_agent_config.thinks; }
	var think = $('#ide_agent .ide_agent_think');
	var level = $('#ide_agent .ide_agent_think_level');
	think.prop('disabled', !thinks);
	level.prop('disabled', !thinks || think.val() !== 'on');
	$('#ide_agent .ide_agent_level_wrap').css('opacity', (!thinks || think.val() !== 'on') ? '.5' : '1');
}

// Access is the thread's reach: Off is a shell with no guard, Guard is a shell
// where a destructive command waits for a yes (the OpenCode/Zed kind), and
// Sandbox is the repo tools only. Choosing Off is deliberate, so it is asked
// once and the select snaps back until the person says yes.
function ideAgentAccessPaint(mode) {
	var select = $('#ide_agent .ide_agent_access');
	if (!select.length) { return; }
	var value = (mode === 'off' || mode === 'guard') ? mode : 'sandbox';
	var hint = value === 'off'
		? 'Off: this conversation has a shell with no guard; a destructive command runs at once.'
		: value === 'guard'
			? 'Guard: this conversation has a shell, and a command that could destroy something waits for your yes.'
			: 'Sandbox: this conversation has the repo tools only, no shell.';
	select.val(value).attr('hint', hint).attr('title', hint);
}

// Auto approve is the thread answering yes itself: its commits skip the
// review pause and a guarded destructive command runs without waiting. The
// button is a press toggle; the config reply paints it back from the host.
// The config row shuts itself (display:none) while closed, so the paint runs
// once on every page load with nothing to light. It is also run when the row
// opens, which paints from the stored choice on the panel rather than guessing
// the button is off.
function ideAgentAutoApprovePaint(mode) {
	var btn = $('#ide_agent .ide_agent_auto_approve');
	if (!btn.length) { return; }
	if (mode !== 'on' && mode !== 'off') {
		mode = ideAgentPanel().data('coding_auto_approve') === 'on' ? 'on' : 'off';
	}
	btn.attr('aria-pressed', mode === 'on' ? 'true' : 'false');
}

// The button's look is its aria-pressed; the host's config paint is what
// settles it. Turning it on is kept on the panel at once so a fast second
// click toggles off again. The pane may also hold the choice on the button
// itself (data-auto-approve) so the paint never has to guess.
$(document).on('click', '#ide_agent .ide_agent_auto_approve', function () {
	var panel = ideAgentPanel();
	var btn = $(this);
	var held = btn.attr('data-auto-approve') || panel.data('coding_auto_approve');
	var next = held === 'on' ? 'off' : 'on';
	panel.data('coding_auto_approve', next);
	btn.attr('data-auto-approve', next);
	ideAgentAutoApprovePaint(next);
	ideAgentConfigSave({ auto_approve: next });
});

$(document).on('click', '#ide_agent .ide_agent_config_toggle', function () {
	// Opening the row paints what the panel already holds, so the button is
	// lit correctly the first time it is seen.
	setTimeout(function () { ideAgentAutoApprovePaint(); }, 0);
});

$(document).on('change', '#ide_agent .ide_agent_access', function () {
	var panel = ideAgentPanel();
	var select = $(this);
	var mode = select.val();
	var now = panel.data('coding_access') || 'sandbox';
	var save = function () {
		panel.data('coding_access', mode);
		ideAgentAccessPaint(mode);
		ideAgentConfigSave({ access: mode });
	};
	if (mode === 'off') {
		select.val(now);
		var ask = ideAgentT('Off gives this conversation a shell with no guard: a destructive command runs without asking. Choose Off?');
		if (typeof jawnosConfirm === 'function') { jawnosConfirm(ask, save); return; }
	}
	save();
});

function ideAgentConfigSave(fields) {
	var panel = ideAgentPanel();
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	var data = {
		conversation: conversation,
		// The host owns the run and its config, so name it here. The thread route
		// already reads the panel's host; a config save that did not would store
		// the choice on this gateway while the host kept its old value, and the
		// next reload (which reads the host) would show the old one.
		host: panel.data('coding_host') || 'local'
	};
	$.each(fields || {}, function (k, v) { data[k] = v; });
	$.ajax({
		url: '/manager/coding/config',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			var p = ideAgentPanel();
			if (!p.length || (p.attr('conversation') || '') !== conversation) { return; }
			if (r && r.ok === 0) {
				if (typeof jawnosUpdateNote === 'function') {
					var why = (r && r.error) ? String(r.error) : 'That change did not reach the host';
					jawnosUpdateNote((typeof jawnosT === 'function') ? jawnosT(why) : why);
				}
				return;
			}
			if (r && r.config) {
				var cfg = r.config;
				if (r.defaults && typeof r.defaults === 'object'
					&& !(cfg.defaults && typeof cfg.defaults === 'object')) {
					cfg = $.extend({}, cfg, { defaults: r.defaults });
				}
				ideAgentConfigApply(cfg);
			}
			else if (r && r.defaults && typeof r.defaults === 'object') {
				ide_agent_defaults = r.defaults;
				ideAgentDefaultsPaint();
			}
		},
		error: function () {}
	});
}

// ---- defaults for new conversations ------------------------------------------
// The rail head's Defaults row holds the house defaults a brand-new
// conversation starts from (model, thinking, level, auto-approve; '' clears a
// field back to the house setting). Unlike the per-thread pickers in the
// Configure row, which save on every change, these are explicit-save: picking
// here only repaints the thinking controls, and nothing reaches the host until
// Save defaults is pressed, because a half-edited default should never silently
// become what every new conversation starts with.

// Mirror of ideAgentConfigControls, scoped to the defaults selects: a model
// that cannot reason leaves both thinking controls disabled.
function ideAgentDefaultsControls() {
	var thinks = false;
	var model = $('.ide_agent_defaults_model');
	if (model.length) {
		var opt = model.find('option:selected');
		thinks = (opt.attr('data-thinks') || '0') === '1';
	}
	var think = $('.ide_agent_defaults_think');
	var level = $('.ide_agent_defaults_think_level');
	think.prop('disabled', !thinks);
	level.prop('disabled', !thinks || think.val() !== 'on');
	$('.ide_agent_defaults_level_wrap').css('opacity', (!thinks || think.val() !== 'on') ? '.5' : '1');
}

// The defaults auto-approve button, painted like the thread's: its look is
// aria-pressed, and the held value rides on the button itself
// (data-auto-approve) so a click toggles from what is shown, not from a guess.
function ideAgentDefaultsAutoPaint(mode) {
	var btn = $('.ide_agent_defaults_auto');
	if (!btn.length) { return; }
	if (mode !== 'on' && mode !== 'off') {
		var held = btn.attr('data-auto-approve');
		if (held === 'on' || held === 'off') { mode = held; }
		else { mode = (ide_agent_defaults && ide_agent_defaults.auto_approve === 'on') ? 'on' : 'off'; }
	}
	btn.attr('data-auto-approve', mode);
	btn.attr('aria-pressed', mode === 'on' ? 'true' : 'false');
}

// Exactly one defaults row. The row is portaled to <body> (see
// ideAgentDefaultsPaint), so a re-render of the IDE app template recreates an
// in-app copy while the portaled row survives on <body>; two copies then stack
// as two panels. Keep the portaled body row (the canonical overlay) and drop a
// fresh in-app duplicate; before the first portal there is no body row, so keep
// the in-app row and let paint portal it. Bindings are delegated on document,
// so removing a duplicate loses none of them.
function ideAgentDefaultsUniqueRow() {
	var rows = $('.ide_agent_defaults');
	if (rows.length <= 1) { return rows; }
	var bodyRows = rows.filter(function () { return this.parentElement === document.body; });
	var keep = bodyRows.length ? bodyRows.first() : rows.first();
	rows.not(keep).remove();
	return keep;
}

function ideAgentDefaultsPaint() {
	// Portal the row to <body> once: inside the rail it sits under
	// overflow:hidden ancestors (and a stacking context the conversation
	// panel wins), so a fixed overlay there is clipped to a sliver. At body
	// level the fixed positioning and z-index mean what they say, exactly
	// as the row menus already rely on. Selectors for the row's controls
	// are therefore document-scoped, not '#ide_agent ...'.
	var row = ideAgentDefaultsUniqueRow();
	if (row.length && row.parent()[0] !== document.body) { $('body').append(row); }
	var dmodel = $('.ide_agent_defaults_model');
	if (!dmodel.length) { return; }
	var defaults = (ide_agent_defaults && typeof ide_agent_defaults === 'object') ? ide_agent_defaults : {};
	var want = defaults.model || '';
	var has_cloned = !!dmodel.find('option').filter(function () { return !!$(this).val(); }).length;
	var has_want = !want || !!dmodel.find('option').filter(function () { return ($(this).val() || '') === want; }).length;
	if (!has_cloned || !has_want) {
		// Clone the thread picker's options (value, text and data-thinks) so
		// the defaults picker offers the same models, behind a leading
		// Default ('') that clears the choice back to the house setting. A
		// remembered model the catalogue does not offer right now is kept as
		// its own option, as the thread picker keeps it.
		dmodel.empty();
		dmodel.append($('<option></option>').val('').attr('data-thinks', '0').text(ideAgentT('Default')));
		// Clone the thread picker's optgroups wholesale, so the defaults
		// picker is grouped by provider exactly as the thread picker and
		// the Plat -> AI catalogue are, instead of one flat list.
		$('#ide_agent .ide_agent_model').children().each(function () {
			var node = $(this);
			var add_option = function (holder, opt) {
				var value = opt.val() || '';
				if (!value) { return; }
				if (dmodel.find('option').filter(function () { return $(this).val() === value; }).length) { return; }
				holder.append($('<option></option>').val(value).attr('data-thinks', opt.attr('data-thinks') || '0').text(opt.text()));
			};
			if (node.is('optgroup')) {
				var grp = $('<optgroup></optgroup>').attr('label', node.attr('label') || '');
				node.find('option').each(function () { add_option(grp, $(this)); });
				if (grp.find('option').length) { dmodel.append(grp); }
			}
			else { add_option(dmodel, node); }
		});
		if (want && !dmodel.find('option').filter(function () { return $(this).val() === want; }).length) {
			dmodel.append($('<option></option>').val(want).attr('data-thinks', '0').text(want));
		}
	}
	dmodel.val(want);
	if (typeof window.jawnosModelPickerScan === 'function') { window.jawnosModelPickerScan(dmodel[0]); }
	if (typeof window.jawnosModelPickerSync === 'function') { window.jawnosModelPickerSync(dmodel[0]); }
	// '' is the unset default (fall through to the house choice), distinct
	// from an explicit Off: saving an untouched row must not pin thinking off.
	$('.ide_agent_defaults_think').val(
		defaults.thinking === 'on' ? 'on' : (defaults.thinking === 'off' ? 'off' : ''));
	$('.ide_agent_defaults_think_level').val(defaults.thinking_level || '');
	var access = defaults.access || '';
	if (access !== 'off' && access !== 'guard' && access !== 'sandbox') { access = ''; }
	$('.ide_agent_defaults_access').val(access);
	ideAgentDefaultsAutoPaint(defaults.auto_approve === 'on' ? 'on' : 'off');
	ideAgentDefaultsControls();
}

function ideAgentDefaultsToggle() {
	var row = ideAgentDefaultsUniqueRow();
	if (!row.length) { return; }
	var open = row.hasClass('closed');
	row.toggleClass('closed', !open);
	// The toggle lives in the navbar beside Detach, outside #ide_agent.
	$('.ide_agent_defaults_toggle').attr('aria-expanded', open ? 'true' : 'false');
	// Painting on open, as the Configure row paints auto-approve on open, so
	// the row shows the stored defaults rather than whatever a page load left.
	if (open) {
		ideAgentDefaultsPaint();
		ideAgentDefaultsPlace();
	}
}

// The defaults row is a fixed overlay: put it just under the navbar toggle
// on open, kept inside the viewport. Re-placed on each open; a resize while
// open leaves it where it was (the next open re-places it).
function ideAgentDefaultsPlace() {
	var row = ideAgentDefaultsUniqueRow();
	var btn = $('.ide_agent_defaults_toggle')[0];
	if (!row.length || !btn || !btn.getBoundingClientRect) { return; }
	var rect = btn.getBoundingClientRect();
	var width = row[0].offsetWidth || 340;
	var left = Math.max(8, Math.min(rect.left, window.innerWidth - width - 8));
	row.css({ left: left + 'px', top: (rect.bottom + 6) + 'px' });
}

function ideAgentDefaultsClose() {
	var row = ideAgentDefaultsUniqueRow();
	if (!row.length || row.hasClass('closed')) { return; }
	row.addClass('closed');
	$('.ide_agent_defaults_toggle').attr('aria-expanded', 'false');
}

function ideAgentDefaultsAutoToggle() {
	var btn = $('.ide_agent_defaults_auto');
	if (!btn.length) { return; }
	var held = btn.attr('data-auto-approve');
	if (held !== 'on' && held !== 'off') {
		held = (ide_agent_defaults && ide_agent_defaults.auto_approve === 'on') ? 'on' : 'off';
	}
	var next = held === 'on' ? 'off' : 'on';
	btn.attr('data-auto-approve', next);
	ideAgentDefaultsAutoPaint(next);
}

// Save defaults against the '__defaults__' conversation, never the open one:
// the per-thread save helper targets the panel's current conversation, and a
// thread's own choices must win over these, so this posts its own payload and
// takes the returned defaults back without touching the thread's controls.
function ideAgentDefaultsSave() {
	var panel = ideAgentPanel();
	var auto_btn = $('.ide_agent_defaults_auto');
	var auto = auto_btn.attr('data-auto-approve');
	if (auto !== 'on' && auto !== 'off') {
		auto = (auto_btn.attr('aria-pressed') === 'true'
			|| (ide_agent_defaults && ide_agent_defaults.auto_approve === 'on')) ? 'on' : 'off';
	}
	var data = {
		conversation: '__defaults__',
		host: panel.data('coding_host') || 'local',
		model: $('.ide_agent_defaults_model').val() || '',
		thinking: $('.ide_agent_defaults_think').val() || '',
		thinking_level: $('.ide_agent_defaults_think_level').val() || '',
		access: $('.ide_agent_defaults_access').val() || '',
		auto_approve: auto
	};
	$.ajax({
		url: '/manager/coding/config',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (r && r.ok === 0) {
				if (typeof jawnosUpdateNote === 'function') {
					var why = (r && r.error) ? String(r.error) : 'That change did not reach the host';
					jawnosUpdateNote((typeof jawnosT === 'function') ? jawnosT(why) : why);
				}
				return;
			}
			if (r && r.defaults && typeof r.defaults === 'object') {
				ide_agent_defaults = r.defaults;
				ideAgentDefaultsPaint();
			}
			else if (r && r.config && r.config.defaults && typeof r.config.defaults === 'object') {
				ide_agent_defaults = r.config.defaults;
				ideAgentDefaultsPaint();
			}
			if (typeof jawnosUpdateNote === 'function') {
				jawnosUpdateNote(ideAgentT('Defaults saved — new conversations start with these.'));
			}
		},
		error: function () {}
	});
}

$(document).on('click', '.ide_agent_defaults_toggle', function () {
	ideAgentDefaultsToggle();
});

// An overlay closes on the next click elsewhere (or Escape), like a menu:
// clicks inside the panel or on its toggle are the toggle's business. The
// model picker portals its option list to <body>, outside the row, so choosing
// a model clicks inside a .model_picker_panel that closest('.ide_agent_defaults')
// cannot reach; allow it too or the overlay shuts before Save defaults is hit.
$(document).on('click.ide_agent_defaults', function (e) {
	if ($(e.target).closest('.ide_agent_defaults, .ide_agent_defaults_toggle, .model_picker_panel').length) { return; }
	ideAgentDefaultsClose();
});
$(document).on('keydown.ide_agent_defaults', function (e) {
	if (e.key === 'Escape') { ideAgentDefaultsClose(); }
});

$(document).on('click', '.ide_agent_defaults_auto', function () {
	ideAgentDefaultsAutoToggle();
});

$(document).on('click', '.ide_agent_defaults_save', function () {
	ideAgentDefaultsSave();
});

// The defaults model only repaints the thinking controls here: defaults are
// explicit-save (see above), so changing the model writes nothing until Save
// defaults is pressed, unlike the per-thread model picker.
$(document).on('change', '.ide_agent_defaults_model', function () {
	ideAgentDefaultsControls();
});

$(document).on('change', '.ide_agent_defaults_think', function () {
	ideAgentDefaultsControls();
});

// The provider a model belongs to when the catalogue did not stamp a group. The
// catalogue is grouped by provider, but a model remembered from an older cache,
// a peer's row or a hand-typed id may arrive without one; the value still says
// which provider it is. Keeping every model under a provider header is the point
// of the picker, so the label is filled in here rather than leaving a flat tail.
function ideAgentModelGroup(m) {
	var value = (m && m.value) ? String(m.value) : '';
	if (!value) { return ''; }
	var id = '';
	if (value.charAt(0) === '@') { return ideAgentT('Peer models'); }
	if (value.indexOf(':') > 0) { id = value.slice(0, value.indexOf(':')); }
	else if (value.indexOf('/') >= 0) { id = 'cloudflare'; }
	else { id = 'ollama'; }
	var labels = {
		ollama: 'Ollama (local)',
		ollama_cloud: 'Ollama Cloud',
		cloudflare: 'Cloudflare Workers AI',
		openai: 'OpenAI',
		anthropic: 'Anthropic (Claude)',
		google: 'Google (Gemini)',
		xai: 'xAI (Grok)',
		deepseek: 'DeepSeek',
		alibaba: 'Alibaba (Qwen)',
		alibaba_subscription: 'Alibaba (subscription)',
		mistral: 'Mistral',
		cohere: 'Cohere',
		groq: 'Groq',
		openrouter: 'OpenRouter',
		opencode: 'OpenCode (Go / Console)'
	};
	if (labels[id]) { return labels[id]; }
	return id ? (id.charAt(0).toUpperCase() + id.slice(1)) : '';
}

// Build the model picker once per boot. Options keep the catalogue's provider
// grouping, and data-thinks is what decides whether the thinking controls are
// live for the chosen model. Under an <optgroup> the provider is already the
// header, so the option carries the model alone (`short`); a model with no group
// keeps its full name. The currently chosen model is kept as an option even when
// it is not offered right now, so a sleeping provider does not silently move the
// conversation to another model.
function ideAgentModelsShow(models, defaults) {
	ide_agent_models = (models && models.length) ? models : [];
	ide_agent_model_defaults = defaults || {};
	var list = $('#ide_agent_folder_list');
	if (list.length) {
		list.empty();
		$.each((defaults && defaults.folders) || [], function (i, f) {
			if (!f || !f.path) { return; }
			list.append($('<option></option>').val(f.path).text(f.label || f.path));
		});
	}
	var folder = $('#ide_agent .ide_agent_folder');
	if (folder.length && !folder.val() && defaults && defaults.default_folder) { folder.val(defaults.default_folder); }
	var pick = $('#ide_agent .ide_agent_model');
	if (!pick.length) { return; }
	pick.empty();
	var groups = {}, order = [];
	ide_agent_models.forEach(function (m) {
		var group = m.group || ideAgentModelGroup(m);
		if (!groups[group]) { groups[group] = []; order.push(group); }
		groups[group].push(m);
	});
	order.forEach(function (group) {
		var holder = pick;
		if (group) { holder = $('<optgroup></optgroup>').attr('label', group); pick.append(holder); }
		groups[group].forEach(function (m) {
			var label = m.label || '';
			if (!label) {
				label = group ? (m.short || m.name || m.value || '') : (m.name || m.short || m.value || '');
				if (m.caps && m.caps.length) { label += ' · ' + m.caps.join('+'); }
				if (m.trial) { label += ' · ' + ideAgentT('free trial'); }
				else { label += ' · ' + (m.paid ? ideAgentT('paid') : ideAgentT('free')); }
			}
			holder.append($('<option></option>').val(m.value || '').attr('data-thinks', m.thinks ? '1' : '0').text(label));
		});
	});
	var want = (ide_agent_config && ide_agent_config.model)
		|| (ideAgentPanel().data('coding_model') || '')
		|| (defaults && defaults.default_model) || '';
	if (want) {
		if (!pick.find('option').filter(function () { return $(this).val() === want; }).length) {
			pick.append($('<option></option>').val(want).attr('data-thinks', '0').text(want));
		}
		pick.val(want);
	}
	if (typeof window.jawnosModelPickerScan === 'function') { window.jawnosModelPickerScan(pick[0]); }
	if (typeof window.jawnosModelPickerSync === 'function') { window.jawnosModelPickerSync(pick[0]); }
	ideAgentConfigControls();
	// The catalogue was just rebuilt, so any earlier clone in the defaults
	// picker is stale: clear it to its Default placeholder and let the paint
	// clone the fresh options (and re-settle the stored defaults) again.
	var dmodel = $('.ide_agent_defaults_model');
	if (dmodel.length) {
		dmodel.empty().append($('<option></option>').val('').attr('data-thinks', '0').text(ideAgentT('Default')));
		ideAgentDefaultsPaint();
	}
}

function ideAgentModelChanged() {
	var model = $('#ide_agent .ide_agent_model');
	var value = model.val() || '';
	var thinks = (model.find('option:selected').attr('data-thinks') || '0') === '1';
	var panel = ideAgentPanel();
	if (panel.length) { panel.data('coding_model', value).data('coding_thinks', thinks ? 1 : 0); }
	if (!thinks) {
		$('#ide_agent .ide_agent_think').val('off');
		ideAgentConfigSave({ model: value, thinking: 'off' });
	}
	else {
		ideAgentConfigSave({ model: value });
	}
	ideAgentConfigControls();
}

function ideAgentThinkChanged() {
	var on = $('#ide_agent .ide_agent_think').val() === 'on';
	ideAgentPanel().data('coding_thinking', on ? 'on' : 'off');
	ideAgentConfigSave({ thinking: on ? 'on' : 'off' });
	ideAgentConfigControls();
}

function ideAgentLevelChanged() {
	var level = $('#ide_agent .ide_agent_think_level').val() || '';
	ideAgentPanel().data('coding_thinking_level', level);
	ideAgentConfigSave({ thinking_level: level });
}

// The settings row (model, thinking, access, compact, forget) starts shut
// to save the thread's height; Configure on the name row opens it. The row
// is the panel's own, so the choice stands while threads switch.
function ideAgentConfigToggle() {
	var row = $('#ide_agent .ide_agent_config');
	var open = row.hasClass('closed');
	row.toggleClass('closed', !open);
	$('#ide_agent .ide_agent_config_toggle').attr('aria-expanded', open ? 'true' : 'false');
}

// The folder is typed or picked from the configured locations. A path that does
// not exist leaves the previous choice in place; the config reply carries the
// folder the next run will really use, so the box settles on the truth.
function ideAgentFolderChanged() {
	var folder = $.trim($('#ide_agent .ide_agent_folder').val() || '');
	ideAgentPanel().data('coding_folder', folder);
	ideAgentConfigSave({ folder: folder });
}

// Register a new project folder from beside the Folder box (the files side
// has the same form): the registry route answers with the saved record, the
// folder box takes its path (saving it to this thread as usual) and the
// datalist gains it for the next picker. A refused folder says why inline.
function ideAgentProjectAdd(extra) {
	var form = ideAgentPanel().find('.ide_agent_project_add_form');
	var field = function (cls) { return form.find('.' + cls).val() || ''; };
	var data = {
		name: field('ide_agent_project_name'),
		label: field('ide_agent_project_label'),
		path: field('ide_agent_project_path'),
		base_ref: field('ide_agent_project_base'),
		kind: field('ide_agent_project_kind'),
		test_command: field('ide_agent_project_test'),
		cloudsync: form.find('.ide_agent_project_cloudsync').prop('checked') ? '1' : '0'
	};
	$.each(extra || {}, function (k, v) { data[k] = v; });
	$.post('/manager/coding/project', data, function (r) {
		if (r && r.needs_create) {
			form.find('.ide_agent_project_create_text').text(ideAgentT('Folder {0} does not exist yet. Create it?', r.path));
			form.find('.ide_agent_project_create_prompt').css('display', 'block');
			form.find('.ide_agent_project_add_error').text('');
			return;
		}
		if (!r || !r.ok || !r.project) {
			form.find('.ide_agent_project_add_error').text((r && r.error) || ideAgentT('Could not add that project.'));
			return;
		}
		form.find('.ide_agent_project_add_error').text('');
		form.find('.ide_agent_project_create_prompt').css('display', 'none');
		var path = r.project.path;
		var list = $('#ide_agent_folder_list');
		if (!list.find('option').filter(function () { return $(this).val() === path; }).length) {
			list.append($('<option></option>').val(path).text(r.project.label || r.project.name));
		}
		$('#ide_agent .ide_agent_folder').val(path);
		ideAgentFolderChanged();
		form.css('display', 'none');
		ideAgentPanel().find('.ide_agent_project_add_toggle').attr('aria-expanded', 'false');
		if (typeof jawnosUpdateNote === 'function') {
			jawnosUpdateNote(ideAgentT('Project {0} added.', r.project.label || r.project.name));
		}
	});
}

function ideAgentPanel() {
	return $('#coding_chat_ide_agent');
}

function ideAgentMode() {
	var root = $('#ide');
	var mode = root.attr('data-ide-mode') || '';
	if (mode) { return mode; }
	return $('#ide_agent').length ? 'agent' : 'files';
}

function ideAgentStored() {
	try { return JSON.parse(sessionStorage.getItem('ide_agent_selected') || 'null'); }
	catch (e) { return null; }
}

function ideAgentRemember(selected) {
	ide_agent_selected = selected;
	try {
		if (selected && selected.name) { sessionStorage.setItem('ide_agent_selected', JSON.stringify(selected)); }
		else { sessionStorage.removeItem('ide_agent_selected'); }
	}
	catch (e) { /* remembering the row is a nicety; losing it is not an error */ }
}

function ideAgentIsRunning(state) {
	return !!ide_agent_running_states[state || ''];
}

function ideAgentWhen(ms) {
	if (!ms) { return ''; }
	try { return ideAgentT('updated {0}', new Date(ms).toLocaleString()); }
	catch (e) { return ''; }
}

// ---- the ticked selection and its bulk bar ---------------------------------
function ideAgentCheckKey(name, host) {
	return String(name || '') + '\u0001' + String(host || 'local');
}

function ideAgentCheckedList() {
	return Object.keys(ide_agent_checked).map(function (k) { return ide_agent_checked[k]; });
}

// Keep the bulk bar in step with the ticks: the count, the buttons (Archive in
// the working list, Restore in the trash, Delete in both) and Select all's
// ticked / unticked / some-ticked state over the rows actually shown.
function ideAgentSelectionSync() {
	var list = ideAgentCheckedList();
	var n = list.length;
	$('#ide_agent .ide_agent_selected_count').text(ideAgentT('{0} selected', n));
	var idle = !n || ide_agent_bulk_busy;
	// Archive and Restore follow the list being shown; all four stay hidden
	// until a thread is ticked, so the bar is quiet on an untouched rail.
	$('#ide_agent .ide_agent_bulk_archive').toggle(!ide_agent_trash && n > 0);
	$('#ide_agent .ide_agent_bulk_restore').toggle(!!ide_agent_trash && n > 0);
	$('#ide_agent .ide_agent_bulk_delete, #ide_agent .ide_agent_bulk_clear').toggle(n > 0);
	$('#ide_agent .ide_agent_bulk_archive, #ide_agent .ide_agent_bulk_restore, #ide_agent .ide_agent_bulk_delete, #ide_agent .ide_agent_bulk_clear')
		.prop('disabled', !!idle);
	var shown = $('#ide_agent .ide_agent_row_check');
	var ticked = shown.filter(':checked').length;
	var all = $('#ide_agent .ide_agent_check_all');
	all.prop('checked', shown.length > 0 && ticked === shown.length);
	all.prop('indeterminate', ticked > 0 && ticked < shown.length);
	all.prop('disabled', !!ide_agent_bulk_busy || !shown.length);
}

function ideAgentSelectionClear() {
	ide_agent_checked = {};
	$('#ide_agent .ide_agent_row_check').prop('checked', false);
	$('#ide_agent .ide_agent_row').removeClass('checked');
	ideAgentSelectionSync();
}

// One bulk action over the ticked set, through the same per-thread routes the
// row menu uses (each item carries its own host, so a mixed rail archives on
// each machine that owns a thread). Sent one at a time rather than all at
// once, so a peer host is not hit with the whole windowful together; the rail
// refreshes once, when the last answer lands. Delete arms its button red (the
// Ferwerda Charm armed delete): the first press arms, the second removes the
// ticked set.
function ideAgentBulkRun(action, button) {
	var list = ideAgentCheckedList();
	if (!list.length || ide_agent_bulk_busy) { return; }
	var run = function () {
		ide_agent_bulk_busy = 1;
		ideAgentSelectionSync();
		var bulk_errors = [];
		var idx = 0;
		var step = function () {
			if (idx >= list.length) {
				ide_agent_bulk_busy = 0;
				// Drop only the threads this run acted on, so a tick made while
				// it ran is not wiped with them.
				$.each(list, function (i, it) { delete ide_agent_checked[ideAgentCheckKey(it.name, it.host)]; });
				ideAgentSelectionSync();
				if (bulk_errors.length && typeof jawnosUpdateNote === 'function') {
					jawnosUpdateNote(bulk_errors[0]);
				}
				if (action === 'delete') {
					var panel = ideAgentPanel();
					var open = panel.length ? (panel.attr('conversation') || '') : '';
					var hit = false;
					$.each(list, function (i, it) { if (it.name === open) { hit = true; } });
					if (hit) { ideAgentEmptyShow(); }
				}
				ideAgentRefresh();
				return;
			}
			var item = list[idx++];
			var url = (action === 'delete') ? '/manager/agents/delete' : '/manager/agents/archive';
			var data = { kind: 'coding', name: item.name, host: item.host };
			if (action !== 'delete') { data.archived = (action === 'restore') ? 0 : 1; }
			$.ajax({
				url: url, type: 'POST', dataType: 'json', data: data,
				success: function (r) {
					if (r && (r.ok === 0 || r.error)) {
						bulk_errors.push(String(r.error || 'failed'));
					}
					else {
						ideAgentRowRemove(item.name, item.host);
					}
				},
				error: function () { bulk_errors.push('request failed'); },
				complete: function () { step(); }
			});
		};
		step();
	};
	if (action === 'delete') {
		if (typeof jawnosArmDelete !== 'function') { run(); return; }
		jawnosArmDelete(button, run);
		return;
	}
	run();
}

// One rail row. The row is built with jQuery and .text(), so a title or a
// preview from another machine is never markup.
function ideAgentRow(agent) {
	var name = agent.name || '';
	var host = agent.host || 'local';
	var state = agent.state || 'none';
	var archived = agent.archived ? 1 : 0;
	var row = $('<div class="ide_agent_row hover"></div>').attr('data-name', name).attr('data-host', host).attr('data-archived', archived ? '1' : '0').attr('data-turns', agent.turns || 0);
	if (archived) { row.addClass('archived'); }
	if (ide_agent_selected && ide_agent_selected.name === name && (ide_agent_selected.host || 'local') === host) {
		row.addClass('active');
	}
	var check = $('<input type="checkbox" class="ide_agent_row_check hover">')
		.attr('data-name', name).attr('data-host', host).attr('hint', ideAgentT('Select this conversation'));
	if (ide_agent_checked[ideAgentCheckKey(name, host)]) {
		check.prop('checked', true);
		row.addClass('checked');
	}
	row.append(check);
	// A thread gets its rail row as soon as it is started, before its first task
	// names it; the name it was handed is not a title anyone wants to read.
	var row_title = agent.title || name || '';
	if (row_title === name && !(agent.turns || 0)) { row_title = ideAgentT('Untitled conversation'); }
	row.append($('<div class="ide_agent_row_title"></div>').text(row_title));
	if (agent.preview) {
		row.append($('<div class="ide_agent_row_preview"></div>').text(agent.preview));
	}
	var meta = $('<div class="ide_agent_row_meta"></div>');
	meta.append($('<span class="ide_agent_state"></span>').attr('data-state', state).text(state));
	meta.append($('<span class="ide_agent_row_host"></span>').text(host));
	var when = ideAgentWhen(agent.updated);
	if (when) { meta.append($('<span class="ide_agent_row_updated"></span>').text(when)); }
	row.append(meta);
	// A menu on every row (also reachable by right-click / long-press), and an
	// explicit Delete inside the trash so throwing a thread away is one press.
	row.append($('<button type="button" class="ide_agent_row_menu hover" hint="Conversation menu">⋯</button>').attr('data-name', name).attr('data-host', host));
	if (archived) {
		row.append($('<button type="button" class="ide_agent_row_delete hover" hint="Delete this conversation">Delete</button>').attr('data-name', name).attr('data-host', host));
	}
	return row;
}

// The machine picker: This machine plus every peer the roster can dial. The
// list comes from /manager/agents/list, because the peer-gated host route is
// not a browser route. A selected conversation keeps the host it was stored
// with; a new conversation starts on the house's default host (the box that
// runs the nightly coding), and a value already chosen by hand is kept even if
// it is not in the roster right now, so a sleeping peer does not silently move
// the work. The default row carries a small mark so the choice is visible.
function ideHostChosenSaved() {
	try { return localStorage.getItem('ide_host_chosen') || ''; } catch (e) { return ''; }
}

// The machine picker rides the IDE toolbar, so it exists on every pill (Files,
// Agent, Claims and Land) and needs the roster in modes that do not boot the
// agent rail. The agent rail also refreshes the list on its own timer.
function ideHostPickBoot(win) {
	var w = win && $(win).length ? $(win) : $('#ide');
	if (!w.find('.ide_agent_host_pick').length) { return; }
	$.get('/manager/agents/list', function (r) {
		ideAgentHostsShow(r && r.hosts, r && r.default_host);
	});
}

function ideAgentHostsShow(hosts, defaultHost) {
	var pick = $('#ide .ide_agent_host_pick');
	if (!pick.length || !hosts || !hosts.length) { return; }
	var want;
	if (ide_agent_selected && ide_agent_selected.host) {
		// a selected conversation's stored host always wins
		want = ide_agent_selected.host;
	}
	else if (pick.data('ide_agent_host_chosen') && pick.val()) {
		want = pick.val();
	}
	else if (ideHostChosenSaved()) {
		// a hand-picked host survives the mode switch's server redraw so the
		// toolbar keeps the same machine on every pill
		want = ideHostChosenSaved();
	}
	else {
		// a new conversation starts on the nightly coding box when there is one
		want = defaultHost || pick.val() || 'local';
	}
	var sig = (defaultHost || '') + '|' + hosts.map(function (h) {
		return [h.signatorial, h.hostname, h.local, h['default']].join(':');
	}).join('|');
	if (pick.data('ide_agent_host_sig') === sig) {
		// The roster did not move: settle the value without replacing the select,
		// which would close a picker the person has open.
		var hasNow = pick.find('option').filter(function () { return $(this).val() === want; }).length;
		if (!hasNow) { pick.append($('<option></option>').val(want).text(want)); }
		pick.val(want);
		return;
	}
	pick.data('ide_agent_host_sig', sig);
	pick.empty();
	hosts.forEach(function (h) {
		var local = (h.local === 1 || h.local === '1' || h.local === true);
		var value = local ? 'local' : (h.signatorial || '');
		if (!value) { return; }
		var isDefault = (h['default'] === 1 || h['default'] === '1' || h['default'] === true)
			|| (defaultHost && value === defaultHost);
		var label = local ? ideAgentT('This machine') : (h.hostname || h.signatorial || value);
		if (isDefault) { label = label + ' · ' + ideAgentT('nightly'); }
		pick.append($('<option></option>').val(value).text(label));
	});
	var has = pick.find('option').filter(function () { return $(this).val() === want; }).length;
	if (!has) { pick.append($('<option></option>').val(want).text(want)); }
	pick.val(want);
}

// Paint the "updated" stamp in place. It is the one field that moves while a
// run streams; doing this instead of rebuilding the rail keeps a running
// conversation from re-creating every row on each five-second refresh.
function ideAgentUpdatedSync(shown) {
	var byKey = {};
	(shown || []).forEach(function (a) {
		byKey[ideAgentCheckKey(a.name, a.host || 'local')] = a;
	});
	$('#ide_agent .ide_agent_row').each(function () {
		var row = $(this);
		var a = byKey[ideAgentCheckKey(row.attr('data-name') || '', row.attr('data-host') || 'local')];
		if (!a) { return; }
		var when = ideAgentWhen(a.updated);
		var el = row.find('.ide_agent_row_updated').first();
		if (!el.length) {
			if (!when) { return; }
			el = $('<span class="ide_agent_row_updated"></span>');
			row.find('.ide_agent_row_meta').append(el);
		}
		if (el.text() !== when) { el.text(when); }
	});
}

function ideAgentRefresh() {
	var rows = $('#ide_agent .ide_agent_rows');
	// A list that is waiting on a sleeping peer must not let the 5s timer stack
	// another request on top of it; one bounded call at a time is enough.
	if (!rows.length || ide_agent_refreshing) { return; }
	ide_agent_refreshing = 1;
	$.get('/manager/agents/list', function (r) {
		rows = $('#ide_agent .ide_agent_rows');
		if (!rows.length) { return; }
		ideAgentHostsShow(r && r.hosts, r && r.default_host);
		var agents = (r && r.agents) || [];
		agents = agents.filter(function (a) { return (a.kind || 'coding') === 'coding'; });
		agents = agents.filter(function (a) { return ide_agent_trash ? !!a.archived : !a.archived; });
		agents.sort(function (a, b) {
			var ar = ideAgentIsRunning(a.state) ? 1 : 0;
			var br = ideAgentIsRunning(b.state) ? 1 : 0;
			if (ar !== br) { return br - ar; }
			return (b.updated || 0) - (a.updated || 0);
		});
		// A ticked thread that has left this view (deleted elsewhere, or the
		// trash flipped) must not haunt the count; ones past the shown window
		// stay ticked, as they are still in this list.
		var listed = {};
		$.each(agents, function (i, a) { listed[ideAgentCheckKey(a.name, a.host || 'local')] = 1; });
		$.each(Object.keys(ide_agent_checked), function (i, k) { if (!listed[k]) { delete ide_agent_checked[k]; } });
		var total = agents.length;
		// Keep the selected thread in the window even when it has slipped past it.
		if (ide_agent_selected && ide_agent_selected.name) {
			for (var si = 0; si < agents.length; si++) {
				if (agents[si].name === ide_agent_selected.name
					&& (agents[si].host || 'local') === (ide_agent_selected.host || 'local')) {
					if (si >= ide_agent_rail_limit) { ide_agent_rail_limit = si + 1; }
					break;
				}
			}
		}
		var shown = agents.slice(0, ide_agent_rail_limit);
		// The row signature deliberately leaves out the "updated" stamp: a live
		// run rewrites it every few hundred milliseconds, and rebuilding the whole
		// rail for a moving clock is wasted work. The stamp is painted in place
		// below when the list has not moved.
		var sig = (ide_agent_trash ? 't' : 'w') + ':' + ide_agent_rail_limit + ':' + total + ':'
			+ shown.map(function (a) {
				return [a.name, a.host, a.state, a.title, a.preview, a.archived ? '1' : '0'].join('\u0001');
			}).join('\n');
		if (rows.data('ide_agent_sig') === sig) { ideAgentUpdatedSync(shown); return; }
		rows.data('ide_agent_sig', sig);
		rows.empty();
		if (ide_agent_trash) {
			rows.append($('<div class="ide_agent_trash_head"></div>').text(ideAgentT('Archived conversations — Delete removes one for good.')));
		}
		if (!shown.length) {
			rows.append($('<div class="ide_agent_none"></div>').text(ide_agent_trash ? ideAgentT('The trash is empty.') : ideAgentT('No conversations yet.')));
			ideAgentSelectionSync();
			return;
		}
		shown.forEach(function (a) { rows.append(ideAgentRow(a)); });
		if (total > shown.length) {
			var more = $('<div class="ide_agent_more" style="text-align:center;padding:6px;"></div>');
			more.append($('<button type="button" class="ide_agent_more_button hover" style="padding:3px 10px;border-radius:7px;border:1px solid var(--line);background:var(--panel);color:var(--ink-muted);font-family:inherit;font-size:12px;cursor:var(--jawnos-cursor-pointer, pointer);"></button>')
				.text(ideAgentT('Show more')));
			rows.append(more);
		}
		var active = rows.find('.ide_agent_row.active').first();
		if (active.length) { ideAgentTitleShow(active.find('.ide_agent_row_title').text(), (ide_agent_selected || {}).name); }
		ideAgentSelectionSync();
	}).always(function () { ide_agent_refreshing = 0; });
}

function ideAgentEmptyShow() {
	var panel = ideAgentPanel();
	if (panel.length) {
		var polling = panel.data('coding_poll_timer');
		if (polling) { clearTimeout(polling); }
		panel.removeData('coding_poll_timer');
		panel.data('coding_running', 0);
		// Forget the conversation itself, not just its display: a lingering
		// name here re-registers (input handler) or re-saves (transcript
		// debounce) the just-deleted thread back into the rail.
		if (typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
			jawnosDraftClear(codingChatDraftKey(panel));
		}
		panel.attr('conversation', '').removeData('ide_agent_registering').removeData('ide_agent_sent');
		panel.find('.coding_chat_input').val('');
		panel.css('display', 'none');
	}
	$('#ide_agent .ide_agent_empty').show();
	ideAgentRemember(null);
}

function ideAgentTitleShow(title, fallback) {
	var panel = ideAgentPanel();
	if (panel.length) { panel.find('.ide_agent_chat_title').text(title || fallback || 'Agent'); }
}

// A prompt staged by the Claims pane for a fresh Agent conversation. It rides
// sessionStorage across the mode switch (the Agent pane is redrawn server-side
// and its own script boots a moment later), then lands in the composer as a
// draft the person sends with Enter. It is keyed by conversation so switching
// to another thread never picks it up.
var ide_agent_pending_draft_key = 'ide_agent_pending_draft';

function ideAgentPendingDraftPut(name, host, prompt) {
	name = String(name || '');
	if (!name) { return; }
	try {
		sessionStorage.setItem(ide_agent_pending_draft_key, JSON.stringify({
			name: name, host: host || 'local', prompt: String(prompt || ''), at: Date.now()
		}));
	} catch (e) { /* the composer still opens; a private store loses the text */ }
}

function ideAgentPendingDraftClear() {
	try { sessionStorage.removeItem(ide_agent_pending_draft_key); } catch (e) {}
}

// A Prompt-to-Agent conversation remembers its slice until the first send
// succeeds. The send runs through the ordinary coding chat, so this one
// mapping lets the IDE link the slice afterward (POST /claims/link) and have
// View Agent replace Send/Prompt. sessionStorage keeps it across a reload.
var ide_agent_claim_jobs_key = 'ide_agent_claim_jobs';

function ideAgentClaimJobsRead() {
	try {
		var map = JSON.parse(sessionStorage.getItem(ide_agent_claim_jobs_key) || '{}');
		return (map && typeof map === 'object') ? map : {};
	} catch (e) { return {}; }
}

function ideAgentClaimJobsWrite(map) {
	try { sessionStorage.setItem(ide_agent_claim_jobs_key, JSON.stringify(map || {})); } catch (e) {}
}

function ideAgentClaimJobSet(conversation, id) {
	conversation = String(conversation || '');
	id = String(id || '');
	if (!conversation || !id) { return; }
	var map = ideAgentClaimJobsRead();
	map[conversation] = id;
	ideAgentClaimJobsWrite(map);
}

function ideAgentClaimJobGet(conversation) {
	var map = ideAgentClaimJobsRead();
	return String(map[String(conversation || '')] || '');
}

function ideAgentClaimJobClear(conversation) {
	var map = ideAgentClaimJobsRead();
	var key = String(conversation || '');
	if (!Object.prototype.hasOwnProperty.call(map, key)) { return; }
	delete map[key];
	ideAgentClaimJobsWrite(map);
}

function ideAgentClaimJobLink(conversation, host, task) {
	conversation = String(conversation || '');
	if (!conversation) { return; }
	var job = ideAgentClaimJobGet(conversation);
	if (!job) { return; }
	$.ajax({
		url: '/manager/intelligence/claims/link',
		type: 'POST',
		dataType: 'json',
		data: { id: job, conversation: conversation, host: host || 'local', prompt: task || '' },
		success: function (r) {
			if (!r || !r.ok) { return; }
			ideAgentClaimJobClear(conversation);
			if (typeof ideClaimsNudge === 'function') { ideClaimsNudge(); }
		},
		error: function () {}
	});
}

function ideAgentPendingDraftApply(panel) {
	if (!panel || !panel.length) { return false; }
	var raw = '';
	try { raw = sessionStorage.getItem(ide_agent_pending_draft_key) || ''; } catch (e) { raw = ''; }
	if (!raw) { return false; }
	var entry = null;
	try { entry = JSON.parse(raw); } catch (e) { entry = null; }
	if (!entry || !entry.name || String(entry.name) !== (panel.attr('conversation') || '')) { return false; }
	var prompt = String(entry.prompt || '');
	ideAgentPendingDraftClear();
	if (!prompt) { return true; }
	var input = panel.find('.coding_chat_input');
	if (!input.length) { return true; }
	input.val(prompt);
	// Keep the normal draft store in step: the IndexedDB copy survives a hard
	// reload that never fires beforeunload; the beforeunload save writes the
	// sessionStorage map with the same text when the page goes normally.
	if (typeof codingChatDraftKey === 'function' && typeof jawnosDraftPut === 'function') {
		var key = codingChatDraftKey(panel);
		if (key) { jawnosDraftPut(key, prompt); }
	}
	return true;
}

// Pick a conversation: the inline panel takes that name and host, its log is
// cleared, the remembered turns are replayed, and the run (if one is going) is
// picked back up through codingChatReattach. A reload returns here because the
// selection is kept in sessionStorage.
function ideAgentSelect(name, host, title) {
	name = String(name || '');
	if (!name) { return; }
	host = host || 'local';
	var panel = ideAgentPanel();
	if (!panel.length) { return; }

	// Leaving a thread that was started but never written in (or was typed
	// in and backspaced empty) discards it: capture its state before the
	// panel is reset for the new thread below.
	var prevName = panel.attr('conversation') || '';
	if (prevName && prevName !== name) {
		var prevRow = $('#ide_agent .ide_agent_row').filter(function () {
			return ($(this).attr('data-name') || '') === prevName;
		});
		ideAgentDiscardEmpty(prevName, panel.data('coding_host') || 'local',
			panel.find('.coding_chat_input').val() || '',
			panel.data('ide_agent_sent'),
			panel.data('coding_running') || parseInt(panel.data('coding_run'), 10) > 0,
			prevRow.length ? (prevRow.attr('data-turns') === undefined ? 1 : (parseInt(prevRow.attr('data-turns'), 10) || 0)) : 0, panel);
	}

	// the previous conversation's poller must not draw into the new thread:
	// cancelling its timer is not enough, because a poll answer already in
	// flight would otherwise adopt the old run into this panel (coding_run is
	// reset to 0 below, which the apply guard read as "no owner yet") and
	// re-arm itself, pulling the person back to the running conversation on
	// its next change. Bumping the poll generation retires that chain: its
	// answer and its retry both check the generation and stop.
	panel.data('coding_poll_gen', (parseInt(panel.data('coding_poll_gen'), 10) || 0) + 1);
	panel.removeData('coding_poll_run').removeData('coding_poll_errors');
	var waiting = panel.data('coding_poll_timer');
	if (waiting) { clearTimeout(waiting); }
	var watching = panel.data('coding_push_watch');
	if (watching) { clearTimeout(watching); }
	var pushing = panel.data('coding_push_timer');
	if (pushing) { clearTimeout(pushing); }
	var retry_waiting = panel.data('ide_agent_retry_timer');
	if (retry_waiting) { clearTimeout(retry_waiting); }
	panel.removeData('coding_poll_timer')
		.removeData('coding_push_watch')
		.removeData('coding_push_timer')
		.removeData('ide_agent_retry_timer')
		.removeData('coding_trimmed_html')
		.removeData('coding_steps')
		.removeData('coding_seq')
		.removeData('coding_last_push_at');
	panel.data('coding_run', 0);
	panel.data('ide_agent_sent', 0);
	panel.data('coding_steps_shown', 0);
	panel.data('coding_queued_shown', 0);
	panel.data('coding_running', 0);
	codingChatRunNumber(panel, 0);
	codingChatRunning(panel);

	panel.attr('conversation', name).data('coding_host', host);
	panel.find('.coding_chat_log').empty();
	panel.find('.coding_chat_input').val('');
	// The inline chat changes threads in one panel; its draft is keyed by the
	// conversation, so the one typed here comes back after a reload.
	if (typeof codingChatDraftRestore === 'function') { codingChatDraftRestore(panel); }
	ideAgentPendingDraftApply(panel);
	// a fresh thread starts with an empty stats line; the reattach fills it in
	if (typeof codingChatStatsReset === 'function') { codingChatStatsReset(panel); }
	$('#ide_agent .ide_agent_empty').hide();
	panel.css('display', 'flex');
	var pick = $('#ide .ide_agent_host_pick');
	if (pick.length) {
		var has = pick.find('option').filter(function () { return $(this).val() === host; }).length;
		if (!has) { pick.append($('<option></option>').val(host).text(host)); }
		pick.val(host);
	}
	$('#ide .ide_agent_host_indicator').attr('data-host', host);

	var row = $('#ide_agent .ide_agent_row').filter(function () {
		return ($(this).attr('data-name') || '') === name;
	});
	ideAgentTitleShow(title || (row.length ? row.find('.ide_agent_row_title').text() : ''), name);
	$('#ide_agent .ide_agent_row').removeClass('active');
	row.addClass('active');
	ideAgentRemember({ name: name, host: host });
	// A phone picks a thread and goes straight into it; the rail comes back with
	// the menu button or the Conversations button on an empty pane.
	if (ideAgentSidebarNarrow()) { ideAgentSidebarSet(false); }

	$.get('/manager/agents/thread', { kind: 'coding', name: name, host: host }, function (r) {
		var p = ideAgentPanel();
		if (!p.length || (p.attr('conversation') || '') !== name) { return; }
		if (r && r.title) { ideAgentTitleShow(r.title, name); }
		if (typeof codingChatAgentNameShow === 'function') { codingChatAgentNameShow(p, (r && r.agent_name) || ''); }
		if (r && r.config) {
			// A thread reply may carry the new-conversation defaults at the
			// top level rather than nested in config; fold them in either way
			// so the apply paints the defaults row without touching this
			// thread's own controls.
			var thread_cfg = r.config;
			if (r.defaults && typeof r.defaults === 'object'
				&& !(thread_cfg.defaults && typeof thread_cfg.defaults === 'object')) {
				thread_cfg = $.extend({}, thread_cfg, { defaults: r.defaults });
			}
			ideAgentConfigApply(thread_cfg);
		}
		else if (r && r.defaults && typeof r.defaults === 'object') {
			ide_agent_defaults = r.defaults;
			ideAgentDefaultsPaint();
		}
		var transcript = (r && r.transcript) || [];
		var finish = function (shown) {
			var shownPanel = ideAgentPanel();
			if (!shownPanel.length || (shownPanel.attr('conversation') || '') !== name) { return; }
			if (!shown) { codingChatAdd('ide_agent', 'step', ideAgentT('Nothing has been asked here yet.')); }
			shownPanel.data('coding_steps_shown', 0);
			if (typeof codingChatReattach === 'function') { codingChatReattach(shownPanel); }
			shownPanel.find('.coding_chat_input').focus();
		};
		// Replay the thread through the shared renderer so each past run's
		// thinking, commands and subagents are drawn between its ask and answer.
		if (typeof codingChatThreadShow === 'function') {
			codingChatThreadShow('ide_agent', transcript, host, finish);
			return;
		}
		var shown = 0;
		transcript.forEach(function (m) {
			var role = m.role || 'user';
			var content = String(m.content || '');
			if (role === 'user') { codingChatAdd('ide_agent', 'user', content); shown++; }
			else if (role === 'assistant' && !/^\s*\{/.test(content) && content !== 'done') {
				codingChatAdd('ide_agent', 'guide', content);
				shown++;
			}
		});
		finish(shown);
	});
}

function ideAgentNew() {
	var host = $('#ide .ide_agent_host_pick').val() || 'local';
	var name = 'ide_agent_' + Date.now();
	ideAgentSelect(name, host, ideAgentT('New conversation'));
	// The thread route answers a brand-new name with the house defaults and a
	// local host; persist the host chosen beside New so the two agree.
	ideAgentConfigSave({ host: host });
	// Give the thread its row now, so it is in the rail before the first task.
	ideAgentRegister(name, host);
}

// The rail is the registry, and a conversation only gets a registry row when
// its first task is sent - so a thread started here (and a draft typed into it
// before the page is reloaded) would have no row to come back to. This gives a
// new thread its row as soon as it is started, with no turns and an Untitled
// title; the first task still names it as it always did.
function ideAgentRegister(conversation, host) {
	conversation = String(conversation || '');
	if (!conversation) { return; }
	$.ajax({
		url: '/manager/agents/open',
		type: 'POST',
		dataType: 'json',
		data: { conversation: conversation, host: host || 'local' },
		success: function (r) {
			if (!r || !r.ok) { return; }
			// The person may have moved on to another thread while this was in
			// flight; the rail still gets the row either way.
			ideAgentRefresh();
		},
		error: function () {}
	});
}

// The words go to the same route the floating panel uses; `host` is carried so
// a remote conversation reaches its own machine once the proxy exists. The
// polling and every renderer below are coding.js's.
function ideAgentSend() {
	var panel = ideAgentPanel();
	if (!panel.length) { return; }
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	var input = panel.find('.coding_chat_input');
	var task = $.trim(input.val() || '');
	if (!task) { return; }
	var host = panel.data('coding_host') || 'local';
	// /compact is a command, not a task: it folds the thread into a handoff
	// note instead of starting a run, through the same helper the button uses.
	if (/^\/compact$/i.test(task)) {
		input.val('');
		if (typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
			jawnosDraftClear(codingChatDraftKey(panel));
		}
		codingChatAdd('ide_agent', 'user', task);
		if (typeof codingChatCompact === 'function') { codingChatCompact(panel); }
		return;
	}
	input.val('');
	if (typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
		jawnosDraftClear(codingChatDraftKey(panel));
	}

	// a new ask is a new run: forget the last one's count and any poller still
	// waiting on it, so its steps never land in the new answer
	var waiting = panel.data('coding_poll_timer');
	if (waiting) { clearTimeout(waiting); }
	panel.removeData('coding_poll_timer');
	var retry_waiting = panel.data('ide_agent_retry_timer');
	if (retry_waiting) { clearTimeout(retry_waiting); }
	panel.removeData('ide_agent_retry_timer');
	panel.data('coding_run', 0);
	panel.data('coding_steps_shown', 0);
	panel.data('coding_queued_shown', 0);
	panel.removeData('coding_seq');
	codingChatRunNumber(panel, 0);
	panel.data('ide_agent_sent', 1);
	codingChatAdd('ide_agent', 'user', task);
	// A new ask starts quietly: the person's words, then the run's real steps.
	// The old placeholder ("Coding — reading and changing the repo…") said the
	// same thing on every ask and pushed the first real step down.
	// the clock and the token counts start with this ask, not the queue's reply
	if (typeof codingChatStatsBegin === 'function') { codingChatStatsBegin(panel); }
	panel.data('coding_running', 1);
	codingChatRunning(panel);

	ideAgentHealAttempt(panel, conversation, host, task, 0);
}

// One heal POST for the IDE panel, retried only when the host could not be
// reached: a `peer did not answer` / non-JSON / unreachable error, or a
// transport failure. Validation errors (no model, no task) answer at once,
// as they always have. Three retries wait 2s, 3s and 5s (~10s); the spinner
// (`coding_running`) stays up across them, and a final give-up puts the
// person's words back in the input and its draft so they can send again.
function ideAgentHealAttempt(panel, conversation, host, task, attempt) {
	var retryOrGiveUp = function (message) {
		var p = ideAgentPanel();
		if (!p.length || (p.attr('conversation') || '') !== conversation) { return; }
		if (attempt < 3) {
			var delays = [2000, 3000, 5000];
			codingChatAdd('ide_agent', 'step', ideAgentT('The coding agent did not answer, trying again ({0}/3).', attempt + 1));
			var handle = setTimeout(function () {
				var retry_panel = ideAgentPanel();
				if (!retry_panel.length || (retry_panel.attr('conversation') || '') !== conversation) { return; }
				if (!retry_panel.data('coding_running')) { return; }
				retry_panel.removeData('ide_agent_retry_timer');
				ideAgentHealAttempt(retry_panel, conversation, host, task, attempt + 1);
			}, delays[attempt]);
			p.data('ide_agent_retry_timer', handle);
			return;
		}
		codingChatAdd('ide_agent', 'guide', ideAgentT('{0} Gave up after 3 tries — your words are back in the input.', message));
		p.data('coding_running', 0);
		codingChatRunning(p);
		p.find('.coding_chat_input').val(task);
		if (typeof jawnosDraftPut === 'function' && typeof codingChatDraftKey === 'function') {
			jawnosDraftPut(codingChatDraftKey(p), task);
		}
	};
	$.ajax({
		url: '/manager/coding/heal',
		type: 'POST',
		dataType: 'json',
		data: {
			task: task,
			conversation: conversation,
			host: host,
			model: panel.data('coding_model') || '',
			thinking: panel.data('coding_thinking') || '',
			thinking_level: panel.data('coding_thinking_level') || '',
			folder: panel.data('coding_folder') || '',
			access: panel.data('coding_access') || 'sandbox',
		},
		success: function (r) {
			var p = ideAgentPanel();
			if (!p.length || (p.attr('conversation') || '') !== conversation) { return; }
			if (!r || r.error) {
				var message = (r && r.error) || ideAgentT('The coding agent failed.');
				if (r && r.error && /peer did not answer|did not return JSON|could not be reached/i.test(r.error)) {
					retryOrGiveUp(message);
					return;
				}
				codingChatAdd('ide_agent', 'guide', message);
				p.data('coding_running', 0);
				codingChatRunning(p);
				return;
			}
			ideAgentClaimJobLink(conversation, host, task);
			if (r.run) {
				p.data('coding_run', r.run);
				codingChatPoll('ide_agent', r.run);
				return;
			}
			// defensive: an older server may answer in the request instead of queueing
			codingChatStepsShow('ide_agent', r.steps || []);
			if (r.final) { codingChatAdd('ide_agent', 'guide', r.final); }
			else { codingChatAdd('ide_agent', 'guide', ideAgentT('Done — now at version {0}.', (r.version || '?'))); }
			if (r.title) { ideAgentTitleShow(r.title, conversation); }
			p.data('coding_running', 0);
			codingChatRunning(p);
			ideAgentRefresh();
		},
		error: function () {
			var p = ideAgentPanel();
			if (!p.length || (p.attr('conversation') || '') !== conversation) { return; }
			retryOrGiveUp(ideAgentT('The coding agent could not be reached.'));
		}
	});
}

function ideAgentStop() {
	var panel = ideAgentPanel();
	if (!panel.length) { return; }
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	var retry_waiting = panel.data('ide_agent_retry_timer');
	if (retry_waiting) {
		clearTimeout(retry_waiting);
		panel.removeData('ide_agent_retry_timer');
		panel.data('coding_running', 0);
		codingChatRunning(panel);
	}
	$.ajax({
		url: '/manager/coding/cancel',
		type: 'POST',
		dataType: 'json',
		data: { run: panel.data('coding_run') || 0, conversation: conversation, host: panel.data('coding_host') || 'local' },
		success: function () {},
		error: function () {}
	});
	// the server ends the running job tree at once; the poll picks up the settled run
	codingChatAdd('ide_agent', 'step', ideAgentT('Stopping now.'));
}

function ideAgentForget() {
	var panel = ideAgentPanel();
	if (!panel.length) { return; }
	var conversation = panel.attr('conversation') || '';
	if (!conversation) { return; }
	$.post('/manager/coding/forget', { conversation: conversation, host: panel.data('coding_host') || 'local' }, function () {
		var p = ideAgentPanel();
		if (!p.length) { return; }
		p.find('.coding_chat_log').empty();
		codingChatAdd('ide_agent', 'step', ideAgentT('Conversation forgotten.'));
		ideAgentRefresh();
	});
}

// ---- archive and trash ---------------------------------------------------
// Archiving keeps a thread but takes it out of the working list; Delete, only
// offered inside the trash, removes its turns for good. The menu opens on a
// right-click (or long-press) anywhere in a row and from the row's ⋯ button.
function ideAgentMenuClose() {
	if (ide_agent_menu) { ide_agent_menu.remove(); ide_agent_menu = null; }
}

function ideAgentMenuShow(x, y, name, host, archived) {
	ideAgentMenuClose();
	var menu = $('<div class="ide_agent_menu" role="menu"></div>');
	var archive = $('<button type="button" role="menuitem"></button>')
		.text(archived ? ideAgentT('Restore') : ideAgentT('Archive'))
		.on('click', function (e) {
			e.stopPropagation();
			ideAgentMenuClose();
			ideAgentArchive(name, host, !archived);
		});
	menu.append(archive);
	var del = $('<button type="button" role="menuitem" class="ide_agent_menu_danger"></button>')
		.text(ideAgentT('Delete'))
		.on('click', function (e) {
			e.stopPropagation();
			ideAgentMenuClose();
			ideAgentDelete(name, host);
		});
	menu.append(del);
	$('body').append(menu);
	var w = menu.outerWidth() || 160;
	var h = menu.outerHeight() || 80;
	var left = Math.max(6, Math.min(x, (window.innerWidth || 0) - w - 6));
	var top = Math.max(6, Math.min(y, (window.innerHeight || 0) - h - 6));
	menu.css({ left: left + 'px', top: top + 'px' });
	ide_agent_menu = menu;
}

// Take a row out of the rail now, on the server's confirmed word - the next
// refresh then agrees with what the person already sees, instead of the row
// lingering until the poll catches up (or forever, if the answer was an error
// the old success handler never read).
function ideAgentRowRemove(name, host) {
	host = host || 'local';
	$('#ide_agent .ide_agent_row').filter(function () {
		return ($(this).attr('data-name') || '') === name && ($(this).attr('data-host') || 'local') === host;
	}).remove();
	delete ide_agent_checked[ideAgentCheckKey(name, host)];
	ideAgentSelectionSync();
}

function ideAgentNoteError(r, fallback) {
	if (typeof jawnosUpdateNote !== 'function') { return; }
	jawnosUpdateNote(String((r && r.error) || fallback || 'That did not go through.'));
}

// A thread exists only once it holds writing or a sent message. Started and
// left empty - never typed in, or typed then backspaced - it is discarded on
// the way out instead of lingering as an Untitled row nobody asked for. The
// caller captures the draft/sent/running state before the panel switches.
function ideAgentDiscardEmpty(name, host, draft, sent, running, turns, panel) {
	if (!name || sent || running || turns > 0) { return; }
	if (typeof draft === 'string' && $.trim(draft).length) { return; }
	if (panel && typeof jawnosDraftClear === 'function' && typeof codingChatDraftKey === 'function') {
		jawnosDraftClear(codingChatDraftKey(panel));
	}
	$.ajax({
		url: '/manager/agents/delete', type: 'POST', dataType: 'json',
		data: { kind: 'coding', name: name, host: host || 'local' },
		success: function (r) {
			if (r && (r.ok === 0 || r.error)) { return; }
			ideAgentRowRemove(name, host);
		},
		error: function () {}
	});
	ideAgentRowRemove(name, host);
}

function ideAgentArchive(name, host, archived) {
	$.ajax({
		url: '/manager/agents/archive',
		type: 'POST',
		dataType: 'json',
		data: { kind: 'coding', name: name, host: host, archived: archived ? 1 : 0 },
		success: function (r) {
			if (r && (r.ok === 0 || r.error)) { ideAgentNoteError(r, 'That did not go through.'); return; }
			ideAgentRowRemove(name, host);
			ideAgentRefresh();
		},
		error: function () {}
	});
}

function ideAgentDelete(name, host) {
	var ask = ideAgentT('Delete this conversation for good? Its turns are removed.');
	var run = function () {
		$.ajax({
			url: '/manager/agents/delete',
			type: 'POST',
			dataType: 'json',
			data: { kind: 'coding', name: name, host: host },
			success: function (r) {
				if (r && (r.ok === 0 || r.error)) { ideAgentNoteError(r, 'That did not go through.'); return; }
				var panel = ideAgentPanel();
				if (panel.length && (panel.attr('conversation') || '') === name) { ideAgentEmptyShow(); }
				ideAgentRowRemove(name, host);
				ideAgentRefresh();
			},
			error: function () {}
		});
	};
	if (typeof jawnosConfirm === "function") { jawnosConfirm(ask, run); }
}

function ideAgentTrashToggle() {
	ide_agent_trash = ide_agent_trash ? 0 : 1;
	$('#ide_agent .ide_agent_trash').toggleClass('active', !!ide_agent_trash)
		.text(ide_agent_trash ? ideAgentT('Back') : ideAgentT('Trash'));
	// The ticks belong to the list they were made in; the other list starts clear.
	ide_agent_checked = {};
	ideAgentSelectionSync();
	ideAgentRefresh();
}

// The window roster carries the pill a window is on, so the claim board and
// landing relays target a machine whose IDE has that pane open.
function ideRosterSectionSync(mode) {
	if (mode) { $('#ide').attr('data-workspace-section', mode); }
	if (typeof jawnosWorkspaceRosterSync === 'function') { jawnosWorkspaceRosterSync(); }
}

// The switch saves the mode first, then lets the IDE's own refresh redraw the
// window. That refresh replaces the window contents without running the new
// template's script, so boot is nudged in once the agent pane is actually there.
function ideAgentBootWhenReady(mode) {
	var tries = 0;
	var timer = setInterval(function () {
		tries += 1;
		if (mode === 'agent' && $('#ide_agent').length) { clearInterval(timer); ideRosterSectionSync(mode); ideAgentBoot(); return; }
		if (mode === 'claims' && $('#ide_claims').length) { clearInterval(timer); ideRosterSectionSync(mode); if (typeof ideClaimsBoot === 'function') { ideClaimsBoot(); } return; }
		if (mode === 'files' && !$('#ide_agent').length && !$('#ide_claims').length) { clearInterval(timer); ideRosterSectionSync(mode); return; }
		if (tries > 60) { clearInterval(timer); }
	}, 100);
}

// The mode switch redraws the IDE window from the server, and the new pane can
// wait on another machine (the Claims board on a laptop pulls from the box that
// holds the checkout). Paint the chosen pill and a loading pane at once so the
// press is answered while that render is in flight; the window redraw replaces
// it. The spinner is styled in templates/ide.html.ep.
function ideModeButtonsPaint(mode, w) {
	if (!w || !w.length) { return; }
	w.find('.ide_mode_button').each(function () {
		$(this).toggleClass('active', ($(this).attr('data-mode') || '') === mode);
	});
}

function ideModeLoadingPaint(mode, win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	if (!w.length) { return w; }
	var root = w.find('#ide');
	if (!root.length) { return w; }
	ideModeButtonsPaint(mode, root);
	root.find('.ide_mode_loading').remove();
	var text = mode === 'claims' ? ideAgentT('Loading the claim board…')
		: mode === 'agent' ? ideAgentT('Loading the conversation…')
		: ideAgentT('Loading…');
	var box = $('<div class="ide_mode_loading" role="status" aria-live="polite"></div>');
	box.append($('<span class="ide_mode_loading_spinner" aria-hidden="true"></span>'));
	box.append($('<span class="ide_mode_loading_text"></span>').text(text));
	root.append(box);
	return w;
}

function ideModeLoadingClear(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	if (w.length) { w.find('.ide_mode_loading').remove(); }
}

function ideAgentModeSet(mode, win) {
	if (mode !== 'agent' && mode !== 'files' && mode !== 'claims') { return; }
	if (mode === ideAgentMode()) { return; }
	ideAgentDefaultsClose();
	if (mode !== 'claims' && typeof landQueueStop === 'function') { landQueueStop(); }
	var w = ideModeLoadingPaint(mode, win);
	if (!w || !w.length) { w = ideFrontWindow(); }
	$.ajax({
		url: '/manager/ide/mode',
		type: 'POST',
		dataType: 'json',
		data: { mode: mode },
		success: function (r) {
			if (!r || r.ok === 0) {
				// The switch did not take; put the pill back on the mode this window is on.
				ideModeLoadingClear(w);
				ideModeButtonsPaint(w.length ? (w.find('#ide').attr('data-ide-mode') || '') : '', w);
				return;
			}
			if (typeof ideFolderSelector === 'function') {
				// Redraw through the IDE's own refresh with the folder it already
				// had, so the tree's unfolded folders are not reset by the switch.
				var folder = w.length ? (w.find('#ide').attr('data-ide-folder') || '') : '';
				if (!folder) { folder = $('#ide').attr('data-ide-folder'); }
				ideFolderSelector(folder, undefined, w);
				ideAgentBootWhenReady(mode);
			}
			else { location.reload(); }
		},
		error: function () { ideModeLoadingClear(w); location.reload(); }
	});
}

// Claims mode polls the same board route the Intelligence Agents pill uses and
// swaps the partial only when its signature changes. The IDE window redraws
// server-side on a mode switch, so boot just starts the timer; the pane is
// re-found each pass because that redraw replaces its contents. The relay
// watcher pushes a changed board over the websocket (ideClaimsPushed) and a new
// message nudges it too, so the poll is only a fallback: 15 s keeps the cost of
// an idle open pane negligible instead of rendering the 950-job board every 3 s.
var ideClaimsTimer = null;
var ideClaimsBusy = false;
var ideClaimsInterval = 15000;
var ideClaimsPanel = '';
var ideClaimsPanelNames = { claims: 1, progress: 1, teams: 1, land: 1 };

// The pill chosen in the Claims pane (Progress, Claims, Teams or Land) is kept in
// this browser so a reload or a poll swap comes back to the same panel. Progress is
// the consolidated project report. Teams is the merged peasantry-and-teams view; there is no separate Peasants pill.
// Land is the developer landing queue. A saved legacy Roadmap, Graph or Audit choice lands on Progress.
function ideClaimsPanelSaved() {
	if (ideClaimsPanel && ideClaimsPanelNames[ideClaimsPanel]) { return ideClaimsPanel; }
	var saved = '';
	try { saved = localStorage.getItem('ide_claims_panel') || ''; } catch (e) {}
	if (saved === 'roadmap' || saved === 'graph' || saved === 'audit') { saved = 'progress'; }
	ideClaimsPanel = ideClaimsPanelNames[saved] ? saved : 'progress';
	return ideClaimsPanel;
}

// Collapsed projects and sub-slice groups are remembered in this browser. A
// poll swap rebuilds the board HTML, so ideClaimsCollapsedApply runs on every
// paint and restores each group's saved state; a group with no saved entry uses
// its data-collapse-default (projects open, complete groups closed).
var ideClaimsCollapsedKey = 'ide_claims_collapsed';
function ideClaimsCollapsedMap() {
	var map = {};
	try {
		var raw = localStorage.getItem(ideClaimsCollapsedKey) || '';
		var parsed = raw ? JSON.parse(raw) : {};
		if (parsed && typeof parsed === 'object') { map = parsed; }
	} catch (e) { map = {}; }
	return map;
}
function ideClaimsCollapsedSave(map) {
	try { localStorage.setItem(ideClaimsCollapsedKey, JSON.stringify(map)); } catch (e) {}
}
function ideClaimsCollapsedPaint(el, collapsed) {
	$(el).toggleClass('is_collapsed', !!collapsed);
	$(el).children('.claim_progress_project_head, .claim_progress_node_head')
		.find('.claim_progress_collapse').attr('aria-expanded', collapsed ? 'false' : 'true');
}
function ideClaimsCollapsedApply(pane) {
	var map = ideClaimsCollapsedMap();
	pane.find('[data-collapse-id]').each(function () {
		var el = $(this);
		var id = el.attr('data-collapse-id') || '';
		if (!id) { return; }
		var collapsed = Object.prototype.hasOwnProperty.call(map, id)
			? !!map[id]
			: (el.attr('data-collapse-default') === '1');
		ideClaimsCollapsedPaint(el, collapsed);
	});
}
function ideClaimsCollapsedToggle(id, pane) {
	id = String(id || '');
	if (!id) { return; }
	var map = ideClaimsCollapsedMap();
	var el = pane.find('[data-collapse-id="' + id + '"]').first();
	if (!el.length) { return; }
	var collapsed = !el.hasClass('is_collapsed');
	map[id] = collapsed ? 1 : 0;
	ideClaimsCollapsedSave(map);
	ideClaimsCollapsedPaint(el, collapsed);
}

function ideClaimsPanelPaint(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	if (!w.length) { return; }
	var pane = w.find('#ide_claims');
	if (!pane.length) { return; }
	var name = ideClaimsPanelSaved();
	pane.find('.ide_claim_pill').each(function () {
		var on = ($(this).attr('data-claim-pill') || '') === name;
		$(this).toggleClass('is_active', on).attr('aria-selected', on ? 'true' : 'false');
	});
	pane.find('.claim_panel').each(function () {
		$(this).toggleClass('is_active', ($(this).attr('data-claim-panel') || '') === name);
	});
	idePanelFiltersApply(w);
	ideClaimsCollapsedApply(pane);
	ideTeamOpenApply(pane);
	ideTeamMarkDraggable(pane);
	// Land is a Claims subpill: the roster section names the Land panel while it is
	// open so the landing queue authority keeps targeting this screen, and the
	// queue poll runs only while that subpill is in front.
	var section = (name === 'land') ? 'land' : 'claims';
	if (($('#ide').attr('data-workspace-section') || '') !== section) { ideRosterSectionSync(section); }
	if (typeof landQueueMaybeStart === 'function') { landQueueMaybeStart(w); }
	// The Message button lives in the IDE toolbar (the Files icons' slot); the
	// board partial carries the unread count for the badge after every swap.
	var unread = parseInt(String(pane.find('.claim_board_inner').first().attr('data-person-unread') || ''), 10);
	if (!isNaN(unread)) { ideClaimMessagePaintBadge(unread); }
}
function ideClaimsPanelSet(name, win) {
	if (!ideClaimsPanelNames[name]) { return; }
	ideClaimsPanel = name;
	try { localStorage.setItem('ide_claims_panel', name); } catch (e) {}
	ideClaimsPanelPaint(win);
}

function ideClaimsNudge(win) {
	if (ideClaimsBusy) { setTimeout(function () { ideClaimsRefresh(win); }, 400); return; }
	ideClaimsRefresh(win);
}

function ideClaimsStop() {
	if (ideClaimsTimer) { clearInterval(ideClaimsTimer); ideClaimsTimer = null; }
}

// ---- Claims and Progress search / filter / sort ----------------------
// The same tools the Audit panel has, in a bar on each of the other three
// panels. State lives here and is re-applied after every board poll swap
// (idePanelFiltersApply), which the poll calls beside ideAuditApply.
var idePanelFilter = {
	claims:   { q: '', status: 'all', sort: 'priority' },
	progress: { q: '', status: 'not-done', priority: 'all', sort: 'recent' }
};

function idePanelState(which) {
	if (!idePanelFilter[which]) {
		idePanelFilter[which] = { q: '', type: 'all', status: 'all', priority: 'all', sort: 'priority' };
	}
	return idePanelFilter[which];
}

function idePanelTerms(q) {
	q = (q || '').trim().toLowerCase();
	return q ? q.split(/\s+/) : [];
}

function idePanelMatch(el, state) {
	var row = $(el);
	var hay = row.attr('data-search') || '';
	var terms = idePanelTerms(state.q);
	for (var i = 0; i < terms.length; i++) {
		if (hay.indexOf(terms[i]) === -1) { return false; }
	}
	var type = state.type || 'all';
	if (type !== 'all') {
		var tokens = (row.attr('data-type') || '').split(/\s+/).filter(function (t) { return t; });
		if (type === 'other') {
			if (tokens.length) { return false; }
		} else if (tokens.indexOf(type) === -1) {
			return false;
		}
	}
	var status = state.status || 'all';
	if (status === 'not-done') {
		var g = row.attr('data-status-group') || row.attr('data-state') || '';
		if (g !== 'active' && g !== 'open') { return false; }
	} else if (status !== 'all') {
		var group = row.attr('data-status-group') || row.attr('data-state') || '';
		if (group !== status) { return false; }
	}
	var prio = state.priority || 'all';
	if (prio !== 'all') {
		var level = row.attr('data-priority-level') || 'none';
		if (level !== prio) { return false; }
	}
	return true;
}

function idePanelSortCmp(sort) {
	return function (a, b) {
		var pa = parseInt($(a).attr('data-priority'), 10); if (isNaN(pa)) { pa = 1; }
		var pb = parseInt($(b).attr('data-priority'), 10); if (isNaN(pb)) { pb = 1; }
		var da = parseInt($(a).attr('data-date'), 10) || 0;
		var db = parseInt($(b).attr('data-date'), 10) || 0;
		var ia = $(a).attr('data-sort-id') || '';
		var ib = $(b).attr('data-sort-id') || '';
		var icmp = ia < ib ? -1 : (ia > ib ? 1 : 0);
		if (sort === 'recent') {
			var ua = parseInt($(a).attr('data-updated'), 10) || 0;
			var ub = parseInt($(b).attr('data-updated'), 10) || 0;
			return (ub - ua) || (pb - pa) || icmp;
		}
		if (sort === 'job') {
			var na = parseInt(ia, 10), nb = parseInt(ib, 10);
			if (!isNaN(na) && !isNaN(nb) && na !== nb) { return na - nb; }
			return icmp;
		}
		if (sort === 'newest') { return (db - da) || (pb - pa) || icmp; }
		if (sort === 'oldest') { return (da - db) || (pb - pa) || icmp; }
		return (pb - pa) || (db - da) || icmp;
	};
}

function idePanelTextMatches(el, state) {
	var terms = idePanelTerms(state.q);
	if (!terms.length) { return true; }
	var hay = ($(el).text() || '').toLowerCase();
	for (var i = 0; i < terms.length; i++) {
		if (hay.indexOf(terms[i]) === -1) { return false; }
	}
	return true;
}

function idePanelApplyClaims(pane, w) {
	var panel = pane.find('.claim_panel[data-claim-panel="claims"]');
	if (!panel.length) { return; }
	var state = idePanelState('claims');
	var status = state.status || 'all';
	var chart = panel.find('.claim_chart');
	var rows = chart.find('.claim_row');
	var visible = 0;
	rows.each(function () {
		var show = idePanelMatch(this, state);
		$(this).toggle(show);
		if (show) { visible++; }
	});
	if (rows.length) {
		var sorted = rows.get();
		sorted.sort(idePanelSortCmp(state.sort));
		for (var i = 0; i < sorted.length; i++) { chart.append(sorted[i]); }
	}
	if (chart.length) { chart.toggle(status !== 'stale' && visible > 0); }
	var staleRows = panel.find('.claim_stale_row');
	var staleVisible = 0;
	staleRows.each(function () {
		var show = idePanelMatch(this, state);
		$(this).toggle(show);
		if (show) { staleVisible++; }
	});
	var staleBlock = panel.find('.claim_stale');
	if (staleBlock.length) { staleBlock.toggle(staleVisible > 0 && status !== 'active'); }
	panel.find('.claim_overlaps').each(function () {
		$(this).toggle(status !== 'stale' && idePanelTextMatches(this, state));
	});
	var total = rows.length + staleRows.length;
	var noMatch = panel.find('[data-panel-filter-no-match="claims"]');
	if (noMatch.length) { noMatch.prop('hidden', !(total > 0 && visible + staleVisible === 0)); }
}
// The Progress report filters and sorts its project cards; a project shows
// when it matches by status or search, or when any slice in its tree matches.
function idePanelApplyProgress(pane, w) {
	var panel = pane.find('.claim_panel[data-claim-panel="progress"]');
	if (!panel.length) { return; }
	var state = idePanelState('progress');
	var applyNode = function (node) {
		var self = idePanelMatch(node, state);
		var anyKid = false;
		var kids = $(node).children('.claim_progress_children').children('.claim_progress_children_list').children('.claim_progress_node');
		if (!kids.length) { kids = $(node).find('.claim_progress_children_list').first().children('.claim_progress_node'); }
		kids.each(function () {
			if (applyNode(this)) { anyKid = true; }
		});
		var show = self || anyKid;
		$(node).toggle(show);
		return show;
	};
	var projects = panel.find('.claim_progress_project');
	var shown = 0;
	projects.each(function () {
		var proj = $(this);
		var pself = idePanelMatch(this, state);
		var anyKid = false;
		proj.find('.claim_progress_direct').children('.claim_progress_node').each(function () {
			if (applyNode(this)) { anyKid = true; }
		});
		var show = pself || anyKid;
		if (pself && state.q && (state.status || 'all') === 'all') { proj.find('.claim_progress_node').show(); }
		proj.toggle(show);
		if (show) { shown++; }
	});
	var others = panel.find('.claim_progress_others');
	if (others.length) {
		var oAny = false;
		others.find('.claim_progress_others_list').children('.claim_progress_node').each(function () {
			if (applyNode(this)) { oAny = true; }
		});
		var filtering = !!(state.q || (state.status || 'all') !== 'all');
		others.toggle(oAny || !filtering);
		if (filtering && oAny) { others.attr('open', 'open'); }
	}
	if (projects.length) {
		var list = panel.find('.claim_progress_list');
		var anchor = list.children('.claim_progress_others');
		var current = projects.get();
		var cmp = idePanelSortCmp(state.sort);
		var sorted = current.slice().sort(cmp);
		var inOrder = true;
		for (var cj = 0; cj < sorted.length; cj++) {
			if (current[cj] !== sorted[cj]) { inOrder = false; break; }
		}
		if (!inOrder) {
			for (var i = 0; i < sorted.length; i++) {
				if (anchor.length) { anchor.before(sorted[i]); }
				else { list.append(sorted[i]); }
			}
		}
	}
	var noMatch = panel.find('[data-panel-filter-no-match="progress"]');
	if (noMatch.length) { noMatch.prop('hidden', !(projects.length > 0 && shown === 0)); }
}

function idePanelFiltersApply(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	if (!w.length) { return; }
	var pane = w.find('#ide_claims');
	if (!pane.length) { return; }
	idePanelApplyClaims(pane, w);
	idePanelApplyProgress(pane, w);
	pane.find('.claim_filter_bar').each(function () {
		var bar = $(this);
		var which = bar.attr('data-panel-filter-bar') || '';
		var state = idePanelState(which);
		bar.find('.claim_audit_chip[data-panel-filter-type]').each(function () {
			var on = ($(this).attr('data-panel-filter-type') || '') === (state.type || 'all');
			$(this).toggleClass('is_active', on).attr('aria-pressed', on ? 'true' : 'false');
		});
		bar.find('.claim_audit_chip[data-panel-filter-status]').each(function () {
			var on = ($(this).attr('data-panel-filter-status') || '') === (state.status || 'all');
			$(this).toggleClass('is_active', on).attr('aria-pressed', on ? 'true' : 'false');
		});
		bar.find('.claim_audit_chip[data-panel-filter-priority]').each(function () {
			var on = ($(this).attr('data-panel-filter-priority') || '') === (state.priority || 'all');
			$(this).toggleClass('is_active', on).attr('aria-pressed', on ? 'true' : 'false');
		});
		bar.find('.claim_audit_chip[data-panel-filter-sort]').each(function () {
			var on = ($(this).attr('data-panel-filter-sort') || '') === (state.sort || 'priority');
			$(this).toggleClass('is_active', on).attr('aria-pressed', on ? 'true' : 'false');
		});
		var input = bar.find('.claim_filter_search');
		if (input.length && input.val() !== state.q) { input.val(state.q); }
	});
}

$(document).on('input', '#ide_claims .claim_filter_search', function () {
	var which = $(this).attr('data-panel-filter-search') || '';
	if (!which) { return; }
	idePanelState(which).q = $(this).val() || '';
	idePanelFiltersApply($(this).closest('.wind'));
});
$(document).on('click', '.claim_progress_collapse', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var id = btn.attr('data-collapse-for') || '';
	ideClaimsCollapsedToggle(id, btn.closest('#ide_claims'));
});

$(document).on('click', '#ide_claims .claim_audit_chip[data-panel-filter-type]', function (e) {
	e.preventDefault();
	var which = $(this).attr('data-panel-filter-for') || '';
	if (!which) { return; }
	idePanelState(which).type = $(this).attr('data-panel-filter-type') || 'all';
	idePanelFiltersApply($(this).closest('.wind'));
});
$(document).on('click', '#ide_claims .claim_audit_chip[data-panel-filter-status]', function (e) {
	e.preventDefault();
	var which = $(this).attr('data-panel-filter-for') || '';
	if (!which) { return; }
	idePanelState(which).status = $(this).attr('data-panel-filter-status') || 'all';
	idePanelFiltersApply($(this).closest('.wind'));
});
$(document).on('click', '#ide_claims .claim_audit_chip[data-panel-filter-priority]', function (e) {
	e.preventDefault();
	var which = $(this).attr('data-panel-filter-for') || '';
	if (!which) { return; }
	idePanelState(which).priority = $(this).attr('data-panel-filter-priority') || 'all';
	idePanelFiltersApply($(this).closest('.wind'));
});
$(document).on('click', '#ide_claims .claim_audit_chip[data-panel-filter-sort]', function (e) {
	e.preventDefault();
	var which = $(this).attr('data-panel-filter-for') || '';
	if (!which) { return; }
	idePanelState(which).sort = $(this).attr('data-panel-filter-sort') || 'priority';
	idePanelFiltersApply($(this).closest('.wind'));
});

// ---- Teams pill: drag/drop conscription, reassignment and return ----------
// The merged Teams pill (peasantry in the centre, teams around the perimeter)
// lets a person drag a character token from the peasantry into a team, between
// teams, or back to the peasantry. Each drop POSTs to the claims route; the
// move is optimistic (the token updates immediately) and rolls back when the
// server refuses. The poll swap is deferred while a drag or POST is in flight.
// Clicking a team card opens its full-width detail (agents, jobs, mailbox).
// The chosen team is remembered in this browser and re-applied after each
// three-second board poll swap, so an open team stays open.
var ideTeamOpenKey = 'ide_team_open';
var ideTeamOpenShown = '';
var ideTeamOpenAnimTimer = null;
function ideTeamOpenSaved() {
	var id = '';
	try { id = localStorage.getItem(ideTeamOpenKey) || ''; } catch (e) {}
	return id;
}
function ideTeamOpenPaint(pane, id) {
	id = String(id || '');
	pane.find('.claim_team').each(function () {
		var card = $(this);
		var open = !!id && (card.attr('data-team-id') || '') === id;
		var was = card.hasClass('is_open');
		card.toggleClass('is_open', open);
		card.closest('.claim_peasantry_team_slot').toggleClass('is_open', open);
		card.find('.claim_team_open').first().attr('aria-expanded', open ? 'true' : 'false');
		if (open && !was && ideTeamOpenShown !== id) {
			ideTeamOpenShown = id;
			card.removeClass('is_closing').addClass('is_opening');
		}
		if (!open) { card.removeClass('is_closing is_opening'); }
	});
	if (ideTeamOpenAnimTimer) { clearTimeout(ideTeamOpenAnimTimer); ideTeamOpenAnimTimer = null; }
	if (id) {
		ideTeamOpenAnimTimer = setTimeout(function () {
			ideTeamOpenAnimTimer = null;
			pane.find('.claim_team.is_opening').removeClass('is_opening');
		}, 260);
	}
}
function ideTeamOpenApply(pane) {
	if (!pane || !pane.length) { pane = $('#ide_claims'); }
	if (!pane.length) { return; }
	ideTeamOpenPaint(pane, ideTeamOpenSaved());
}
function ideTeamOpenClose(pane) {
	if (!pane || !pane.length) { pane = $('#ide_claims'); }
	var open = pane.find('.claim_team.is_open');
	try { localStorage.removeItem(ideTeamOpenKey); } catch (e) {}
	ideTeamOpenShown = '';
	if (!open.length) { return; }
	open.each(function () {
		var card = $(this);
		card.removeClass('is_opening is_open').addClass('is_closing');
		card.closest('.claim_peasantry_team_slot').removeClass('is_open');
		card.find('.claim_team_open').first().attr('aria-expanded', 'false');
	});
	var finished = false;
	var done = function () {
		if (finished) { return; }
		finished = true;
		open.each(function () { $(this).removeClass('is_closing'); });
	};
	open.find('.claim_team_detail').one('animationend', done);
	setTimeout(done, 360);
}
function ideTeamOpenToggle(team, pane) {
	team = String(team || '');
	if (!team || ideTeamOpenSaved() === team) { ideTeamOpenClose(pane); return; }
	try { localStorage.setItem(ideTeamOpenKey, team); } catch (e) {}
	ideTeamOpenApply(pane);
}
$(document).on('click', '#ide_claims .claim_team_open', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	ideTeamOpenToggle(btn.attr('data-team-id') || btn.closest('.claim_team').attr('data-team-id') || '', btn.closest('#ide_claims'));
});
$(document).on('click', '#ide_claims .claim_team_head', function (e) {
	if ($(e.target).closest('button, a, input, select, textarea, form').length) { return; }
	var head = $(this);
	ideTeamOpenToggle(head.closest('.claim_team').attr('data-team-id') || '', head.closest('#ide_claims'));
});
$(document).on('click', '#ide_claims .claim_team_detail_close', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideTeamOpenToggle('', $(this).closest('#ide_claims'));
});
$(document).on('click', '#ide_claims .claim_team_detail', function (e) {
	e.stopPropagation();
});
$(document).on('click', '#ide_claims .claim_team.is_open', function (e) {
	if ($(e.target).closest('.claim_team_detail').length) { return; }
	ideTeamOpenClose($(this).closest('#ide_claims'));
});
$(document).on('keydown', function (e) {
	if (e.key !== 'Escape') { return; }
	var open = $('#ide_claims .claim_team.is_open');
	if (!open.length) { return; }
	e.preventDefault();
	ideTeamOpenClose(open.closest('#ide_claims'));
});
var ideTeamDragAgent = '';
var ideTeamDragFrom = '';
var ideTeamDragging = false;
var ideTeamMoveBusy = false;

function ideTeamDropTargets(pane) {
	pane.find('.claim_peasantry_commons, .claim_team').each(function () {
		var t = $(this);
		t.attr('data-team-drop', t.hasClass('claim_peasantry_commons') ? 'peasantry' : (t.attr('data-team-id') || ''));
	});
}

function ideTeamMarkDraggable(pane) {
	ideTeamDropTargets(pane);
	pane.find('.claim_peasant_token, .claim_team_member').each(function () {
		var el = $(this);
		var isToken = el.hasClass('claim_peasant_token');
		var team = isToken ? (el.attr('data-team-id') || '') : ((el.closest('.claim_team').attr('data-team-id')) || '');
		el.attr('draggable', 'true')
			.attr('data-drag-agent', el.attr('data-agent') || '')
			.attr('data-drag-from', team);
		if (el.find('.claim_team_sendto').length) { return; }
		var btn = $('<button type="button" class="claim_team_sendto" aria-label="Send to…" title="Send to…">→</button>');
		if (isToken) { el.find('.claim_peasant_head').first().append(btn); }
		else { var cell = el.find('td').first(); if (!cell.length) { cell = el.find('.claim_team_member_head').first(); } cell.append(btn); }
	});
}

function ideTeamNotice(pane, text, ok) {
	var box = pane.find('.claim_team_notice');
	if (!box.length) {
		box = $('<div class="claim_team_notice" role="status" aria-live="polite"></div>');
		pane.prepend(box);
	}
	box.text(text || '').toggleClass('is_error', !ok).attr('hidden', !text);
}

function ideTeamMove(agent, from, to, pane) {
	if (ideTeamMoveBusy) { return; }
	agent = String(agent || ''); to = String(to || ''); from = String(from || '');
	if (!agent || !to || from === to) { return; }
	var token = pane.find('.claim_peasant_token[data-agent], .claim_team_member[data-agent]').filter(function () {
		return ($(this).attr('data-agent') || '') === agent;
	}).first();
	var prev = null;
	if (token.length) {
		var st = token.find('.claim_peasant_status, .claim_team_status').first();
		prev = { team: token.attr('data-team-id') || '', status: st.length ? st.text() : '' };
		token.addClass('is_pending').attr('data-team-id', to === 'peasantry' ? '' : to);
		if (st.length) { st.text(ideAgentT('moving…')); }
	}
	ideTeamMoveBusy = true;
	var url = '/manager/intelligence/claims/team/move';
	var data = { agent: agent, to: to };
	if (to === 'peasantry') { url = '/manager/intelligence/claims/team/return'; data = { agent: agent, team: from }; }
	else if (!from) { url = '/manager/intelligence/claims/team/assign'; data = { agent: agent, team: to }; }
	var fail = function (msg) {
		if (token.length && prev) {
			token.removeClass('is_pending').attr('data-team-id', prev.team);
			var stp = token.find('.claim_peasant_status, .claim_team_status').first();
			if (stp.length) { stp.text(prev.status || ''); }
		}
		ideTeamNotice(pane, (msg || ideAgentT('The move was refused.')), false);
	};
	var destName = (to === 'peasantry') ? ideAgentT('peasantry') : to;
	ideTeamNotice(pane, ideAgentT('Moving ') + agent + ' → ' + destName, true);
	$.ajax({
		url: url, type: 'POST', dataType: 'json', data: data,
		success: function (r) {
			if (!r || !r.ok) { fail(r && r.error); return; }
			ideTeamNotice(pane, agent + ' → ' + destName, true);
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			fail(r && r.error);
		},
		complete: function () {
			ideTeamMoveBusy = false;
			ideClaimsRefresh(pane.closest('.wind'));
		}
	});
}

$(document).on('dragstart', '#ide_claims .claim_peasant_token, #ide_claims .claim_team_member', function (e) {
	var el = $(this);
	ideTeamDragAgent = el.attr('data-drag-agent') || el.attr('data-agent') || '';
	ideTeamDragFrom = el.attr('data-drag-from') || '';
	ideTeamDragging = true;
	if (e.originalEvent && e.originalEvent.dataTransfer) {
		e.originalEvent.dataTransfer.setData('text/plain', ideTeamDragAgent);
		e.originalEvent.dataTransfer.effectAllowed = 'move';
	}
	el.addClass('is_dragging');
});
$(document).on('dragend', '#ide_claims .claim_peasant_token, #ide_claims .claim_team_member', function () {
	$(this).removeClass('is_dragging');
	ideTeamDragging = false;
});
$(document).on('dragover', '#ide_claims .claim_peasantry_commons, #ide_claims .claim_team', function (e) {
	if (!ideTeamDragAgent) { return; }
	e.preventDefault();
	$(this).addClass('is_drop_target');
});
$(document).on('dragleave', '#ide_claims .claim_peasantry_commons, #ide_claims .claim_team', function () {
	$(this).removeClass('is_drop_target');
});
$(document).on('drop', '#ide_claims .claim_peasantry_commons, #ide_claims .claim_team', function (e) {
	e.preventDefault();
	var el = $(this);
	el.removeClass('is_drop_target');
	var agent = ideTeamDragAgent;
	var from = ideTeamDragFrom;
	var to = el.hasClass('claim_peasantry_commons') ? 'peasantry' : (el.attr('data-team-id') || '');
	ideTeamDragging = false;
	ideTeamDragAgent = '';
	if (!agent || !to || from === to) { return; }
	ideTeamMove(agent, from, to, el.closest('#ide_claims'));
});
// Keyboard / touch fallback: the → button opens a destination prompt so a
// worker can be sent without a pointer drag.
$(document).on('click', '#ide_claims .claim_team_sendto', async function (e) {
	e.preventDefault();
	e.stopPropagation();
	var el = $(this).closest('.claim_peasant_token, .claim_team_member');
	var agent = el.attr('data-drag-agent') || el.attr('data-agent') || '';
	var from = el.attr('data-drag-from') || '';
	var pane = el.closest('#ide_claims');
	var teams = [];
	pane.find('.claim_team').each(function () {
		var id = $(this).attr('data-team-id') || '';
		if (id) { teams.push(id); }
	});
	var hint = ideAgentT('Send to a team id, or "peasantry" to return:');
	var to = await new Promise(function (resolve) { jawnosPrompt(hint + ' ' + agent, teams.length ? teams[0] : 'peasantry', function (v) { resolve(v); }, { on_cancel: function () { resolve(null); } }); });
	if (to === null) { return; }
	to = String(to).trim();
	if (!to) { return; }
	ideTeamMove(agent, from, to, pane);
});

// Add team / add worker forms and the board management buttons share one POST
// helper: show a notice, refresh the board on completion and never overlap
// another team action.
function ideTeamAction(url, data, pane, sending, okMsg, onOk) {
	if (ideTeamMoveBusy) { return; }
	ideTeamMoveBusy = true;
	ideTeamNotice(pane, sending || ideAgentT('Working…'), true);
	$.ajax({
		url: url, type: 'POST', dataType: 'json', data: data,
		success: function (r) {
			if (!r || !r.ok) {
				ideTeamNotice(pane, (r && r.error) || ideAgentT('The action was refused.'), false);
				return;
			}
			ideTeamNotice(pane, okMsg || ideAgentT('Done'), true);
			if (typeof onOk === 'function') { onOk(r); }
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			ideTeamNotice(pane, (r && r.error) || ideAgentT('The action was refused.'), false);
		},
		complete: function () {
			ideTeamMoveBusy = false;
			ideClaimsRefresh(pane.closest('.wind'));
		}
	});
}

$(document).on('submit', '#ide_claims .claim_team_controls form, #ide_claims .claim_team_assign_form', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var form = $(this);
	var pane = form.closest('#ide_claims');
	var action = form.attr('data-claim-action') || '';
	var data = {};
	form.serializeArray().forEach(function (f) {
		var v = String(f.value || '').trim();
		if (v) { data[f.name] = v; }
	});
	if (action === 'team-create') {
		ideTeamAction('/manager/intelligence/claims/team/create', data, pane,
			ideAgentT('Adding team…'), ideAgentT('Team added'), function () { form[0].reset(); });
	} else if (action === 'peasant-register') {
		if (!data.agent) { ideTeamNotice(pane, ideAgentT('Add worker wants an agent.'), false); return; }
		ideTeamAction('/manager/intelligence/claims/peasant/register', data, pane,
			ideAgentT('Adding worker…'), ideAgentT('Worker added'), function () { form[0].reset(); });
	} else if (action === 'team-assign') {
		var team = form.attr('data-team-id') || '';
		if (!team) { return; }
		data.team = team;
		if (!data.worker) { ideTeamNotice(pane, ideAgentT('Assign job wants a member.'), false); return; }
		if (!data.job) { ideTeamNotice(pane, ideAgentT('Assign job wants a job id.'), false); return; }
		ideTeamAction('/manager/intelligence/claims/team/assign_job', data, pane,
			ideAgentT('Assigning…'), ideAgentT('Job assigned'), function () { form[0].reset(); });
	}
});

$(document).on('click', '#ide_claims .claim_peasant_remove', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var el = $(this).closest('.claim_peasant_token');
	var agent = el.attr('data-agent') || '';
	if (!agent) { return; }
	ideTeamAction('/manager/intelligence/claims/peasant/remove', { agent: agent },
		el.closest('#ide_claims'), ideAgentT('Removing…'), ideAgentT('Worker removed'));
});

// Team system prompt: the per-team brief saved from the team detail drawer and
// prepended to every job Play starts (and to manual assignments). The form lives
// in the team detail, outside the .claim_team_controls forms the shared
// create/assign submit handler binds, so it gets its own delegated handler.
$(document).on('submit', '#ide_claims .claim_team_prompt_form', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var form = $(this);
	var pane = form.closest('#ide_claims');
	var team = form.attr('data-team-id') || '';
	if (!team) { return; }
	var ta = form.find('textarea[name="prompt"]');
	var prompt = ta.length ? String(ta.val() || '') : '';
	ideTeamAction('/manager/intelligence/claims/team/prompt', { team: team, prompt: prompt }, pane,
		ideAgentT('Saving prompt…'), ideAgentT('Team prompt saved'),
		function () { if (ta.length) { ta.trigger('blur'); } });
});

$(document).on('click', '#ide_claims .claim_team_play', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var team = btn.attr('data-team-id') || btn.closest('.claim_team').attr('data-team-id') || '';
	if (!team) { return; }
	if (btn.data('busy')) { return; }
	btn.data('busy', 1).prop('disabled', true);
	var concInput = btn.closest('.claim_team_play_group').find('.claim_team_concurrency').first();
	var conc = parseInt(concInput.val(), 10);
	if (!(conc > 0)) { conc = 1; }
	if (conc > 50) { conc = 50; }
	var minInput = btn.closest('.claim_team_play_group').find('.claim_team_play_minutes').first();
	var mins = parseInt(minInput.val(), 10);
	if (!(mins > 0)) { mins = 0; }
	if (mins > 1440) { mins = 1440; }
	ideClaimPlayTeam(team, btn.closest('#ide_claims'), conc, mins);
	setTimeout(function () { btn.data('busy', 0).prop('disabled', false); }, 1200);
});

$(document).on('click', '#ide_claims .claim_team_stop', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var team = btn.attr('data-team-id') || btn.closest('.claim_team').attr('data-team-id') || '';
	if (!team) { return; }
	ideTeamAction('/manager/intelligence/claims/team/stop', { team: team },
		btn.closest('#ide_claims'), ideAgentT('Stopping…'), ideAgentT('Stopped'));
});

$(document).on('click', '#ide_claims .claim_team_delete', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var el = $(this).closest('.claim_team');
	var team = el.attr('data-team-id') || '';
	if (!team) { return; }
	ideTeamAction('/manager/intelligence/claims/team/delete', { team: team },
		el.closest('#ide_claims'), ideAgentT('Deleting…'), ideAgentT('Team deleted'));
});

$(document).on('click', '#ide_claims .claim_team_close', async function (e) {
	e.preventDefault();
	e.stopPropagation();
	var el = $(this).closest('.claim_team');
	var team = el.attr('data-team-id') || '';
	if (!team) { return; }
	var pane = el.closest('#ide_claims');
	var info = await new Promise(function (resolve) {
		$.ajax({
			url: '/manager/intelligence/claims/team/close_check', type: 'POST', dataType: 'json',
			data: { team: team },
			success: function (r) { resolve((r && r.ok) ? r : null); },
			error: function () { resolve(null); }
		});
	});
	var active = (info && info.active_threads) || [];
	var dirty = (info && info.uncommitted) || [];
	var claims = (info && info.claims) || [];
	var message = ideAgentT('Close this team? The team is removed, its agents retired and their claims released.');
	var box = null;
	if (active.length || dirty.length) {
		var lines = [];
		if (active.length) {
			lines.push(ideAgentT('Running threads:') + ' ' + active.length + ' (' + active.map(function (a) {
				return (a.thread || a.agent || '?') + (a.state ? ' [' + a.state + ']' : '');
			}).join(', ') + ')');
		}
		if (dirty.length) {
			lines.push(ideAgentT('Uncommitted work:') + ' ' + dirty.length + ' (' + dirty.map(function (d) {
				return (d.path || '') + (d.count ? ' (' + d.count + ')' : '');
			}).join(', ') + ')');
		}
		if (claims.length) { lines.push(ideAgentT('Claims held by this team:') + ' ' + claims.length); }
		message = ideAgentT('Close this team? The team is removed and its agents retired.') + '\n\n' + lines.join('\n');
		box = { label: ideAgentT('stop all running threads and return claims'), checked: false };
	}
	var answer = await new Promise(function (resolve) {
		jawnosConfirm(message, function (v, checked) { resolve({ ok: true, stop: !!checked }); },
			{ on_cancel: function () { resolve({ ok: false }); }, title: ideAgentT('Close team'), checkbox: box });
	});
	if (!answer.ok) { return; }
	var data = { team: team };
	if (answer.stop) { data.stop_threads = 1; }
	ideTeamAction('/manager/intelligence/claims/team/close', data, pane,
		ideAgentT('Closing…'), ideAgentT('Team closed'));
});

$(document).on('click', '#ide_claims .claim_team_ack, #ide_claims .claim_team_result', async function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var row = btn.closest('.claim_team_assignment');
	var team = btn.closest('.claim_team').attr('data-team-id') || '';
	var corr = btn.attr('data-corr') || row.attr('data-corr') || '';
	var worker = btn.attr('data-worker') || '';
	if (!team || !corr || !worker) { return; }
	var action = btn.hasClass('claim_team_result') ? 'result' : 'ack';
	var text = action === 'ack' ? 'ack' : await new Promise(function (resolve) { jawnosPrompt(ideAgentT('Result for ') + corr, '', function (v) { resolve(v); }, { on_cancel: function () { resolve(null); } }); });
	if (text === null) { return; }
	if (action === 'result' && !String(text).trim()) { return; }
	ideTeamAction('/manager/intelligence/claims/team/assignment', { team: team, agent: worker, corr: corr, action: action, text: text },
		btn.closest('#ide_claims'), ideAgentT('Sending…'), action === 'ack' ? ideAgentT('Acked') : ideAgentT('Result sent'));
});

$(document).on('click', '#ide_claims .claim_team_make_leader', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var row = $(this).closest('.claim_team_member');
	var team = row.closest('.claim_team').attr('data-team-id') || '';
	var agent = row.attr('data-agent') || '';
	if (!team || !agent) { return; }
	ideTeamAction('/manager/intelligence/claims/team/leader', { team: team, agent: agent },
		row.closest('#ide_claims'), ideAgentT('Setting leader…'), ideAgentT('Leader set to ') + agent);
});

$(document).on('click', '#ide_claims .claim_team_feedback_job', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var pane = btn.closest('#ide_claims');
	var fid = btn.attr('data-feedback-id') || '';
	if (!fid) { return; }
	var data = { feedback: fid };
	if (btn.closest('.claim_team_feedback_actions').find('.claim_team_feedback_queue_box').prop('checked')) {
		data.queue = 1;
	}
	ideTeamAction('/manager/intelligence/claims/feedback/job', data, pane,
		ideAgentT('Posting job…'), ideAgentT('Feedback job posted'), function (r) {
			if (!r || !r.job) { return; }
			if (r.queue_error) { ideTeamNotice(pane, r.queue_error, false); }
			var win = pane.closest('.wind');
			ideClaimAgentNote(ideAgentT('Reported job ') + r.job);
			if (win && win.length) {
				ideClaimsPanelSet('progress', win);
				ideClaimDetailOpen(r.job, win);
			}
		});
});

$(document).on('click', '#ide_claims .claim_team_feedback_status', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var fid = btn.attr('data-feedback-id') || '';
	var status = btn.attr('data-status') || '';
	if (!fid || !status) { return; }
	ideTeamAction('/manager/intelligence/claims/feedback/status', { feedback: fid, status: status },
		btn.closest('#ide_claims'), ideAgentT('Saving…'), ideAgentT('Feedback updated'));
});

function ideFieldSelector(el) {
	try {
		var tag = (el.tagName || '').toLowerCase();
		if (tag !== 'input' && tag !== 'textarea' && tag !== 'select') { return ''; }
		var $el = $(el);
		var name = el.name || '';
		var type = ($el.attr('type') || '').toLowerCase();
		var cls = (el.classList && el.classList[0]) || '';
		var control = tag;
		if (type) { control += '[type="' + type + '"]'; }
		if (name) { control += '[name="' + name + '"]'; }
		else if (cls) { control += '.' + cls; }
		var $form = $el.closest('form');
		if ($form.length) {
			var fcls = ($form[0].classList && $form[0].classList[0]) || '';
			var scope = 'form' + (fcls ? '.' + fcls : '');
			var fact = $form.attr('data-claim-action') || '';
			var ftid = $form.attr('data-team-id') || '';
			if (fact) { scope += '[data-claim-action="' + fact + '"]'; }
			if (ftid) { scope += '[data-team-id="' + ftid + '"]'; }
			return scope + ' ' + control;
		}
		var $team = $el.closest('.claim_team');
		if ($team.length) {
			var ttid = $team.attr('data-team-id') || $el.attr('data-team-id') || '';
			if (ttid) { return '.claim_team[data-team-id="' + ttid + '"] ' + control; }
		}
		var ownTid = $el.attr('data-team-id') || '';
		var ownKey = $el.attr('data-panel-filter-search') || '';
		if (ownTid || ownKey) {
			var selfScope = control;
			if (ownTid) { selfScope += '[data-team-id="' + ownTid + '"]'; }
			if (ownKey) { selfScope += '[data-panel-filter-search="' + ownKey + '"]'; }
			return selfScope;
		}
		return '';
	} catch (e) { return ''; }
}

// Snapshot every unsaved entry control in #ide_claims before a poll swaps the
// pane HTML. The board already preserves search boxes and team prompt
// textareas (searchHad / promptDrafts); this covers the rest - Add team, Add
// worker, team assign, play/concurrency and feedback forms - so a re-render
// cannot blank a sibling field the user already filled (e.g. leader or task).
// ideFieldSelector (landed with the focused-field draft work) gives a stable
// per-control locator that survives the swap.
function ideTeamFormDraftsCapture(target, activeEl) {
	var drafts = [];
	try {
		target.find('input, textarea, select').each(function () {
			var el = this;
			var tag = (el.tagName || '').toLowerCase();
			if (tag !== 'input' && tag !== 'textarea' && tag !== 'select') { return; }
			var $el = $(el);
			var itype = ($el.attr('type') || '').toLowerCase();
			if (itype === 'submit' || itype === 'button' || itype === 'reset' || itype === 'image') { return; }
			if ($el.is('.claim_audit_search, .claim_filter_search')) { return; }
			if ($el.is('.claim_team_prompt_form textarea[name="prompt"]')) { return; }
			if (el.disabled) { return; }
			var selector = ideFieldSelector(el);
			if (!selector) { return; }
			var isCheck = $el.is(':checkbox, :radio');
			var draft = {
				selector: selector,
				isCheck: isCheck,
				value: $el.val() == null ? '' : $el.val(),
				checked: isCheck ? !!el.checked : false,
				active: el === activeEl,
				caret: null
			};
			if (draft.active && !isCheck && typeof el.selectionStart === 'number' && el.selectionStart !== null) {
				draft.caret = { start: el.selectionStart, end: el.selectionEnd };
			}
			drafts.push(draft);
		});
	} catch (e) {}
	return drafts;
}

// Re-apply captured drafts after the pane HTML is replaced. Values/checked
// state go back onto the matching controls; the previously focused field gets
// focus and its caret restored. Radio groups share one selector, so match the
// specific input by value before setting checked.
function ideTeamFormDraftsRestore(target, drafts) {
	if (!drafts || !drafts.length) { return; }
	var activeDraft = null;
	for (var i = 0; i < drafts.length; i++) {
		var d = drafts[i];
		if (!d || !d.selector) { continue; }
		var $found;
		try { $found = target.find(d.selector); } catch (e) { continue; }
		if (!$found || !$found.length) { continue; }
		if (d.isCheck) {
			var cel = null;
			if ($found.length > 1) {
				cel = $found.filter(function () { return String($(this).val()) === String(d.value); })[0];
			} else {
				cel = $found[0];
			}
			if (cel && cel.checked !== d.checked) { cel.checked = d.checked; }
		} else {
			var el0 = $found[0];
			var dv = d.value == null ? '' : String(d.value);
			if (String($(el0).val() == null ? '' : $(el0).val()) !== dv) { $(el0).val(d.value); }
		}
		if (d.active) { activeDraft = d; }
	}
	if (activeDraft) {
		try {
			var $active = target.find(activeDraft.selector);
			var ael = $active && $active.length ? $active[0] : null;
			if (ael) {
				ael.focus();
				if (activeDraft.caret && typeof ael.setSelectionRange === 'function') {
					try { ael.setSelectionRange(activeDraft.caret.start, activeDraft.caret.end); } catch (e) {}
				}
			}
		} catch (e) {}
	}
}

function ideClaimsRefresh(win) {
	if (ideClaimsBusy || document.hidden) { return; }
	if (ideTeamDragging || ideTeamMoveBusy) { setTimeout(function () { ideClaimsRefresh(win); }, 500); return; }
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	if (!w.length) { return; }
	var box = w.find('#ide_claims');
	if (!box.length) { ideClaimsStop(); return; }
	ideClaimsBusy = true;
	$.ajax({
		url: '/manager/intelligence/claims',
		type: 'GET',
		dataType: 'json',
		data: { sig: (box.attr('data-signature') || '') },
		cache: false,
		success: function (response) {
			var target = w.find('#ide_claims');
			if (!target.length || !response || !response.ok) { return; }
			if (typeof response.html !== 'string' || !response.html) { return; }
			var sig = response.signature || '';
			if (sig && sig === (target.attr('data-signature') || '')) { return; }
			var searches = target.find('.claim_audit_search, .claim_filter_search');
			var searchHad = [];
			var scrollHad = [{ kind: 'pane', top: target[0].scrollTop, left: target[0].scrollLeft }];
			target.find('.claim_team_detail, .claim_team_scroll').each(function () {
				var node = $(this);
				var team = node.closest('.claim_team');
				var kind = node.hasClass('claim_team_detail') ? 'detail' : 'list';
				var section = node.closest('.claim_team_section');
				var list = section.hasClass('claim_team_section_agents') ? 'agents'
					: section.hasClass('claim_team_section_jobs') ? 'jobs'
					: section.hasClass('claim_team_section_mailbox') ? 'mailbox' : '';
				scrollHad.push({
					kind: kind,
					team: team.attr('data-team-id') || '',
					list: list,
					top: this.scrollTop,
					left: this.scrollLeft
				});
			});
			searches.each(function () {
				var key = $(this).attr('data-panel-filter-search') || 'audit';
				var had = document.activeElement === this;
				searchHad.push({ key: key, focus: had, caret: had ? { start: this.selectionStart, end: this.selectionEnd } : null });
			});
			var promptDrafts = {};
			var promptFocus = null;
			target.find('.claim_team_prompt_form').each(function () {
				var pf = $(this);
				var ptid = pf.attr('data-team-id') || '';
				var pta = pf.find('textarea[name="prompt"]');
				if (!ptid || !pta.length) { return; }
				var pel = pta[0];
				promptDrafts[ptid] = pta.val();
				if (document.activeElement === pel) {
					promptFocus = { team: ptid, caret: { start: pel.selectionStart, end: pel.selectionEnd } };
				}
			});
			var activeDraft = null;
			(function () {
				var el = document.activeElement;
				if (!el || el === document.body) { return; }
				var tag = (el.tagName || '').toLowerCase();
				if (tag !== 'input' && tag !== 'textarea' && tag !== 'select') { return; }
				var $el = $(el);
				if ($el.is('.claim_audit_search, .claim_filter_search')) { return; }
				if ($el.is('.claim_team_prompt_form textarea[name="prompt"]')) { return; }
				var selector = ideFieldSelector(el);
				if (!selector) { return; }
				var isCheck = $el.is(':checkbox, :radio');
				activeDraft = {
					selector: selector,
					isCheck: isCheck,
					value: isCheck ? null : ($el.val() == null ? '' : $el.val()),
					checked: isCheck ? !!el.checked : false,
					caret: (!isCheck && typeof el.selectionStart === 'number' && el.selectionStart !== null)
						? { start: el.selectionStart, end: el.selectionEnd } : null
				};
			})();
			var formDrafts = ideTeamFormDraftsCapture(target, document.activeElement);
			var landPanel = target.find('.claim_panel[data-claim-panel="land"]').first();
			var landHad = landPanel.length > 0;
			if (landHad) { landPanel.detach(); }
			target.html(response.html);
			if (landHad) {
				var landNew = target.find('.claim_panel[data-claim-panel="land"]').first();
				if (landNew.length) { landNew.replaceWith(landPanel); }
				else { target.find('.claim_board_inner').append(landPanel); }
			}
			idePanelFiltersApply(w);
			for (var si = 0; si < searchHad.length; si++) {
				if (!searchHad[si].focus) { continue; }
				var sel = searchHad[si].key === 'audit' ? '.claim_audit_search' : '.claim_filter_search[data-panel-filter-search="' + searchHad[si].key + '"]';
				var newInput = target.find(sel)[0];
				if (newInput) {
					newInput.focus();
					try { newInput.setSelectionRange(searchHad[si].caret.start, searchHad[si].caret.end); } catch (e) {}
				}
				break;
			}
			target.attr('data-signature', sig);
			ideClaimsPanelPaint(w);
			ideTeamMarkDraggable(target);
			ideTeamFormDraftsRestore(target, formDrafts);
			if (activeDraft && activeDraft.selector) {
				try {
					var draftEl = target.find(activeDraft.selector)[0];
					if (draftEl) {
						var $draftEl = $(draftEl);
						if (activeDraft.isCheck) {
							if (draftEl.checked !== activeDraft.checked) { draftEl.checked = activeDraft.checked; }
						} else {
							var dv = activeDraft.value == null ? '' : String(activeDraft.value);
							if (String($draftEl.val() == null ? '' : $draftEl.val()) !== dv) { $draftEl.val(activeDraft.value); }
						}
						draftEl.focus();
						if (activeDraft.caret && typeof draftEl.setSelectionRange === 'function') {
							try { draftEl.setSelectionRange(activeDraft.caret.start, activeDraft.caret.end); } catch (e) {}
						}
					}
				} catch (e) {}
			}
			if (promptDrafts && Object.keys(promptDrafts).length) {
				target.find('.claim_team_prompt_form').each(function () {
					var rf = $(this);
					var rtid = rf.attr('data-team-id') || '';
					var rta = rf.find('textarea[name="prompt"]');
					if (!rtid || !(rtid in promptDrafts) || !rta.length) { return; }
					var rv = promptDrafts[rtid];
					if (String(rta.val() || '') !== String(rv)) { rta.val(rv); }
				});
				if (promptFocus) {
					var rsel = '.claim_team_prompt_form[data-team-id="' + promptFocus.team + '"] textarea[name="prompt"]';
					var rel = target.find(rsel)[0];
					if (rel) {
						rel.focus();
						try { rel.setSelectionRange(promptFocus.caret.start, promptFocus.caret.end); } catch (e) {}
					}
				}
			}
			for (var spi = 0; spi < scrollHad.length; spi++) {
				var scroll = scrollHad[spi];
				var scrollEl = null;
				if (scroll.kind === 'pane') {
					scrollEl = target[0];
				} else {
					var scrollTeam = target.find('.claim_team').filter(function () {
						return ($(this).attr('data-team-id') || '') === scroll.team;
					});
					if (scroll.kind === 'detail') { scrollEl = scrollTeam.find('.claim_team_detail')[0]; }
					else if (scroll.list) { scrollEl = scrollTeam.find('.claim_team_section_' + scroll.list + ' .claim_team_scroll')[0]; }
				}
				if (scrollEl) {
					scrollEl.scrollTop = scroll.top;
					scrollEl.scrollLeft = scroll.left;
				}
			}
		},
		complete: function () { ideClaimsBusy = false; }
	});
}

function ideClaimsBoot(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	if (!w.length || !w.find('#ide_claims').length) { return; }
	if (ideClaimsTimer) { return; }
	ideClaimsPanelPaint(w);
	ideClaimsRefresh(w);
	ideClaimsTimer = setInterval(function () { ideClaimsRefresh(w); }, ideClaimsInterval);
}

function ideClaimsPushed(signature) {
	if (ideClaimsBusy) { setTimeout(function () { ideClaimsRefresh(); }, 400); return; }
	var w = ideFrontWindow();
	if (!w.length) { return; }
	var box = w.find('#ide_claims');
	if (!box.length) { return; }
	if (signature && (box.attr('data-signature') || '') === signature) { return; }
	ideClaimsRefresh(w);
}

// A new agent message arrived on the websocket (a claim or team note, a reply,
// an ack/affirm/dismiss): refresh an open Claims pane at once so the mailbox and
// the message list move without waiting for the fallback poll.
function jawnosAgentMessagePushed(msg) {
	if (typeof ideClaimsPushed === 'function') { ideClaimsPushed(''); }
	if (typeof ideClaimMessagePushed === 'function') { ideClaimMessagePushed(); }
}

// ---- Roadmap job detail drawer ---------------------------------------------
// The drawer sits beside #ide_claims, not inside it, so the board's own poll
// never wipes an open job or a nested slice tree. Every node opens its own
// detail; ancestors come from the server, not from the board payload.
var ideClaimDetailId = '';
var ideClaimDetailSeq = 0;
var ideClaimProposal = { id: '', slices: [] };

function ideClaimDetailBox(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	var box = w.find('#ide_claim_detail');
	return box.length ? box : $('#ide_claim_detail');
}

function ideClaimDetailClose(win) {
	ideClaimDetailId = '';
	ideClaimDetailSeq++;
	ideClaimProposal = { id: '', slices: [] };
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	box.attr('hidden', true).empty().removeAttr('data-job-id');
}

function ideClaimDetailOpen(id, win) {
	id = String(id || '');
	if (!id) { return; }
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	// The card is fixed to the viewport; a zoomed or clipped window contents would
	// scale and crop it, so the overlay lives on body while it is open.
	if (box.parent()[0] !== document.body) {
		$('body > #ide_claim_detail').not(box).remove();
		box.appendTo(document.body);
	}
	var seq = ++ideClaimDetailSeq;
	ideClaimDetailId = id;
	ideClaimProposal = { id: id, slices: [] };
	box.removeAttr('hidden').attr('data-job-id', id);
	if (!box.find('.claim_job_detail_inner').length) {
		box.html($('<div class="claim_job_detail_loading intelligence_sub"></div>').text(ideAgentT('Reading the roadmap item…')));
	}
	$.ajax({
		url: '/manager/intelligence/claims/job',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { id: id },
		success: function (r) {
			if (seq !== ideClaimDetailSeq || ideClaimDetailId !== id) { return; }
			if (r && r.ok && typeof r.html === 'string') {
				box.html(r.html).removeAttr('hidden');
			} else {
				box.html($('<div class="claim_job_detail_loading intelligence_sub"></div>').text((r && r.error) || ideAgentT('The job could not be read.')));
			}
		},
		error: function (xhr) {
			if (seq !== ideClaimDetailSeq || ideClaimDetailId !== id) { return; }
			var r = xhr && xhr.responseJSON;
			var err = (r && r.error) ? String(r.error) : '';
			var msg = err || ideAgentT('The job could not be read.') + (xhr && xhr.status ? ' (HTTP ' + xhr.status + ')' : '');
			if (/\bno job\b|not in a git checkout|no job script/i.test(err)) {
				msg += '\n' + ideAgentT('This list may be a relayed or stale board from another manager; its slices live on the machine that owns the job store. Refresh the board, or open this item on that manager.');
			}
			box.html($('<div class="claim_job_detail_loading intelligence_sub"></div>').text(msg).css('white-space', 'pre-line'));
		}
	});
}

// A graph card nests its subjobs, so only the nearest card to the target opens:
// a click on a subjob opens that subjob, not the roadmap root around it.
$(document).on('click', '.wb_card[data-job-detail], .claim_graph_node[data-job-detail]', function (e) {
	if ($(e.target).closest('button, a, input, select, textarea, summary, details').length) { return; }
	var card = $(e.target).closest('[data-job-detail]');
	if (card.length && card[0] !== this) { return; }
	e.preventDefault();
	ideClaimDetailOpen($(this).attr('data-job-detail'), $(this).closest('.wind'));
});
$(document).on('keydown', '.wb_card[data-job-detail], .claim_graph_node[data-job-detail]', function (e) {
	if (e.key !== 'Enter' && e.key !== ' ') { return; }
	var card = $(e.target).closest('[data-job-detail]');
	if (card.length && card[0] !== this) { return; }
	e.preventDefault();
	ideClaimDetailOpen($(this).attr('data-job-detail'), $(this).closest('.wind'));
});
$(document).on('click', '.claim_job_close', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimDetailClose($(this).closest('.wind'));
});
// A project detail is a modal overlay: a click on the backdrop (the overlay
// frame, not the inner card) and Escape both close it.
$(document).on('click', '#ide_claim_detail', function (e) {
	if (e.target !== this) { return; }
	ideClaimDetailClose($(this).closest('.wind'));
});
$(document).on('keydown', function (e) {
	if (e.key !== 'Escape') { return; }
	var open = $('#ide_claim_detail');
	if (!open.length || open.is('[hidden]')) { return; }
	e.preventDefault();
	ideClaimDetailClose(open.closest('.wind'));
});
$(document).on('click', '.claim_slice_open, .claim_job_ancestor', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimDetailOpen($(this).attr('data-job-id'), $(this).closest('.wind'));
});

// The modal's phase chips filter its slice tree: All, In progress, Open or Done.
// A slice whose own phase does not match stays visible when a matching
// descendant is shown, so the path to a matching sub-slice is kept.
function ideClaimSlicePhaseFilter(slice, filter) {
	var selfMatch = filter === 'all' || ($(slice).attr('data-phase') || 'open') === filter;
	var anyKid = false;
	$(slice).children('.claim_slice_children').children('.claim_slice').each(function () {
		if (ideClaimSlicePhaseFilter(this, filter)) { anyKid = true; }
	});
	var show = selfMatch || anyKid;
	$(slice).toggle(show);
	return show;
}
function ideClaimSliceFilterApply(box, filter) {
	filter = filter || 'all';
	box.find('.claim_job_phase_band').each(function () {
		var band = $(this);
		var any = false;
		band.children('.claim_slice_tree').children('.claim_slice').each(function () {
			if (ideClaimSlicePhaseFilter(this, filter)) { any = true; }
		});
		band.toggle(any);
	});
}
$(document).on('click', '.claim_job_filter_chip', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var box = btn.closest('#ide_claim_detail');
	if (!box.length) { return; }
	var filter = btn.attr('data-slice-filter') || 'all';
	box.find('.claim_job_filter_chip').each(function () {
		var on = ($(this).attr('data-slice-filter') || '') === filter;
		$(this).toggleClass('is_active', on).attr('aria-pressed', on ? 'true' : 'false');
	});
	ideClaimSliceFilterApply(box, filter);
});

// The selector must be assigned before the delegated binding below: a var
// hoists its declaration, not its value, so a later assignment would bind as a
// plain document handler and the menu would never open on a card.
var ide_claim_menu_sel = '.claim_graph_node[data-job-id], .claim_slice[data-job-id], .claim_job_detail_inner[data-job-id]';

// Right-click (or long-press) a Roadmap card, a Graph node/slice, an Audit row
// or a drawer slice to send it to the Agent pane. Delegated so the 3-second
// board refresh cannot drop it; only the nearest matching node answers, so a
// nested graph slice is not shadowed by its parent card. A slice already sent
// to the Agent (its data-thread) offers View Agent instead.
$(document).on('contextmenu', ide_claim_menu_sel, function (e) {
	var nearest = $(e.target).closest(ide_claim_menu_sel);
	if (nearest.length && nearest[0] !== this) { return; }
	var el = $(this);
	var id = el.attr('data-job-id') || '';
	if (!id) { return; }
	e.preventDefault();
	e.stopPropagation();
	ideClaimMenuShow(e.clientX || 0, e.clientY || 0, id, el.attr('data-thread') || '', el.attr('data-host') || '');
});

// A visible menu button on a Progress project or slice opens the same job menu
// the right-click context menu shows (Send/Prompt to Agent, Assign to team).
$(document).on('click', '.claim_progress_menu_btn', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	var row = btn.closest('[data-job-id]');
	var id = btn.attr('data-job-id') || row.attr('data-job-id') || '';
	if (!id) { return; }
	var r = this.getBoundingClientRect();
	ideClaimMenuShow(r.left, r.bottom + 2, id,
		btn.attr('data-thread') || row.attr('data-thread') || '',
		btn.attr('data-host') || row.attr('data-host') || '');
});

// Ask the coding-assistant role for child slices and show a reviewable preview;
// only the person's ticked slices are posted, through the accept route.
function ideClaimDecompose(id, win) {
	id = String(id || '');
	if (!id) { return; }
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	var target = box.find('.claim_job_proposal');
	if (!target.length) { return; }
	target.removeAttr('hidden').html($('<div class="claim_proposal_loading intelligence_sub"></div>').text(ideAgentT('Asking for slices…')));
	var btn = box.find('.claim_job_decompose');
	btn.prop('disabled', true);
	$.ajax({
		url: '/manager/intelligence/claims/decompose',
		type: 'POST',
		dataType: 'json',
		data: { id: id },
		success: function (r) {
			if (ideClaimDetailId !== id) { return; }
			if (r && r.ok && typeof r.html === 'string') {
				ideClaimProposal = { id: id, slices: (r.slices || []) };
				target.html(r.html).removeAttr('hidden');
			} else {
				ideClaimProposal = { id: id, slices: [] };
				target.html($('<div class="claim_proposal_status intelligence_sub"></div>').text((r && r.error) || ideAgentT('The slices could not be proposed.')));
			}
		},
		error: function () {
			if (ideClaimDetailId !== id) { return; }
			target.html($('<div class="claim_proposal_status intelligence_sub"></div>').text(ideAgentT('The slices could not be proposed.')));
		},
		complete: function () { btn.prop('disabled', false); }
	});
}

function ideClaimProposalAccept(id, win) {
	id = String(id || '');
	var box = ideClaimDetailBox(win);
	if (!id || !box.length) { return; }
	var target = box.find('.claim_job_proposal');
	if (ideClaimProposal.id !== id || !ideClaimProposal.slices || !ideClaimProposal.slices.length) {
		target.find('.claim_proposal_status').text(ideAgentT('No slices to add.'));
		return;
	}
	var ticked = {};
	target.find('.claim_proposal_check:checked').each(function () { ticked[$(this).attr('data-key') || ''] = 1; });
	var chosen = ideClaimProposal.slices.filter(function (s) { return s && ticked[s.key]; });
	if (!chosen.length) {
		target.find('.claim_proposal_status').text(ideAgentT('Tick at least one slice.'));
		return;
	}
	var btn = target.find('.claim_proposal_accept');
	if (btn.data('busy')) { return; }
	btn.data('busy', 1).prop('disabled', true);
	target.find('.claim_proposal_status').text(ideAgentT('Adding the selected slices…'));
	$.ajax({
		url: '/manager/intelligence/claims/decompose/accept',
		type: 'POST',
		dataType: 'json',
		data: { id: id, slices: JSON.stringify(chosen) },
		success: function (r) {
			if (r && r.ok) {
				ideClaimProposal = { id: '', slices: [] };
				ideClaimDetailOpen(id, win);
				ideClaimsNudge(win);
			} else {
				target.find('.claim_proposal_status').text((r && r.error) || ideAgentT('The slices could not be added.'));
			}
		},
		error: function () {
			target.find('.claim_proposal_status').text(ideAgentT('The slices could not be added.'));
		},
		complete: function () { btn.data('busy', 0).prop('disabled', false); }
	});
}

function ideClaimProposalCancel(win) {
	ideClaimProposal = { id: '', slices: [] };
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	box.find('.claim_job_proposal').attr('hidden', true).empty();
}

// The prompt is built server-side from the slice, shown in an editable box, and
// only Start thread posts it to the coding run queue. A source conversation's
// model/access/folder choices ride along when the IDE has one selected.
function ideClaimSourceConversation() {
	try {
		var sel = JSON.parse(sessionStorage.getItem('ide_agent_selected') || 'null');
		return (sel && sel.name) ? String(sel.name) : '';
	} catch (e) { return ''; }
}

function ideClaimPromptOpen(id, win) {
	id = String(id || '');
	if (!id) { return; }
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	var panel = box.find('.claim_job_thread_panel');
	if (!panel.length) { return; }
	var area = panel.find('.claim_job_thread_text');
	var status = panel.find('.claim_job_prompt_status');
	var btn = box.find('.claim_job_prompt_open');
	panel.removeAttr('hidden');
	area.prop('disabled', true).val('');
	status.text(ideAgentT('Building the prompt…'));
	btn.prop('disabled', true);
	$.ajax({
		url: '/manager/intelligence/claims/prompt',
		type: 'POST',
		dataType: 'json',
		data: { id: id },
		success: function (r) {
			if (ideClaimDetailId !== id) { return; }
			if (r && r.ok) {
				area.val(r.prompt || '').prop('disabled', false).focus();
				status.text('');
			} else {
				area.prop('disabled', false);
				status.text((r && r.error) || ideAgentT('The prompt could not be built.'));
			}
		},
		error: function () {
			if (ideClaimDetailId !== id) { return; }
			area.prop('disabled', false);
			status.text(ideAgentT('The prompt could not be built.'));
		},
		complete: function () { btn.prop('disabled', false); }
	});
}

function ideClaimPromptCancel(win) {
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	box.find('.claim_job_thread_panel').attr('hidden', true);
	box.find('.claim_job_thread_text').val('').prop('disabled', false);
	box.find('.claim_job_prompt_status').text('');
}

function ideClaimThreadOpen(conversation, host) {
	conversation = String(conversation || '');
	if (!conversation) { return; }
	host = String(host || 'local');
	if (typeof ideAgentRegister === 'function') { ideAgentRegister(conversation, host); }
	if (typeof ideAgentRemember === 'function') { ideAgentRemember({ name: conversation, host: host }); }
	// The Agent pane can already be live in agent mode (a split or background wind);
	// modeSet('agent') then early-returns and the old conversation stays on screen.
	// Select the started slice thread on a live panel; otherwise modeSet mounts Agent
	// mode and the boot restore opens the Remember-ed thread (ideAgentStored).
	var panelLive = (typeof ideAgentMode === 'function' && ideAgentMode() === 'agent'
		&& typeof ideAgentPanel === 'function' && ideAgentPanel().length
		&& typeof ideAgentSelect === 'function');
	if (panelLive) { ideAgentSelect(conversation, host); }
	else if (typeof ideAgentModeSet === 'function') { ideAgentModeSet('agent'); }
	else { location.reload(); }
}

function ideClaimThreadStart(id, win) {
	id = String(id || '');
	if (!id) { return; }
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	var panel = box.find('.claim_job_thread_panel');
	var area = panel.find('.claim_job_thread_text');
	var status = panel.find('.claim_job_prompt_status');
	var prompt = area.val() || '';
	if (!prompt.trim()) {
		status.text(ideAgentT('Write a prompt first.'));
		return;
	}
	var btn = panel.find('.claim_job_thread_start');
	if (btn.data('busy')) { return; }
	btn.data('busy', 1).prop('disabled', true);
	status.text(ideAgentT('Starting the coding thread…'));
	var data = { id: id, prompt: prompt };
	var source = ideClaimSourceConversation();
	if (source) { data.source = source; }
	$.ajax({
		url: '/manager/intelligence/claims/thread',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (r && r.ok && r.conversation) {
				ideClaimThreadOpen(r.conversation, r.host || 'local');
			} else {
				status.text((r && r.error) || ideAgentT('The coding thread could not be started.'));
			}
		},
		error: function () {
			status.text(ideAgentT('The coding thread could not be started.'));
		},
		complete: function () { btn.data('busy', 0).prop('disabled', false); }
	});
}

// ---- Send to Agent / Prompt to Agent from the Claims pane ---------------
// Send starts the slice thread at once through the existing thread route,
// which keeps the normal cacheable coding run (stable system prefix, carried
// window and the provider's prompt_cache_key). Prompt stages the built prompt
// in a fresh Agent conversation and waits for Enter, so pressing Enter uses the
// ordinary coding chat path and the same cacheable run. Building the prompt
// calls no model.
var ide_claim_menu = null;
var ide_claim_agent_busy = {};

function ideClaimAgentNote(text) {
	text = String(text || '');
	if (!text) { return; }
	if (typeof jawnosUpdateNote === 'function') { jawnosUpdateNote(text); }
}

function ideClaimPromptFetch(id, done) {
	id = String(id || '');
	if (!id) { return; }
	$.ajax({
		url: '/manager/intelligence/claims/prompt',
		type: 'POST',
		dataType: 'json',
		data: { id: id },
		success: function (r) {
			if (r && r.ok) { done(String(r.prompt || '')); return; }
			done('', (r && r.error) || ideAgentT('The prompt could not be built.'));
		},
		error: function () { done('', ideAgentT('The prompt could not be built.')); }
	});
}

function ideClaimSendToAgent(id, win, prompt) {
	id = String(id || '');
	if (!id) { return; }
	var key = 'send:' + id;
	if (ide_claim_agent_busy[key]) { return; }
	ide_claim_agent_busy[key] = 1;
	var data = { id: id };
	if (typeof prompt === 'string' && prompt.trim().length) { data.prompt = prompt; }
	var source = ideClaimSourceConversation();
	if (source) { data.source = source; }
	var host = $('#ide .ide_agent_host_pick').val() || '';
	if (host) { data.host = host; }
	$.ajax({
		url: '/manager/intelligence/claims/thread',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (r && r.ok && r.conversation) {
				ideClaimThreadOpen(r.conversation, r.host || 'local');
			} else {
				ideClaimAgentNote((r && r.error) || ideAgentT('The coding thread could not be started.'));
			}
		},
		error: function () { ideClaimAgentNote(ideAgentT('The coding thread could not be started.')); },
		complete: function () { delete ide_claim_agent_busy[key]; }
	});
}

// Give a brand-new conversation its host and the selected conversation's
// settings before its pane exists: the Claims pane can stage a thread and
// switch modes, and ideAgentConfigSave needs a mounted panel, which Claims
// mode does not have yet. Copying the source keeps the same model, folder,
// access and thinking slot as Start thread, so the cacheable run prefix stays
// aligned across slice threads too.
function ideClaimConfigCopy(conversation, host, done) {
	conversation = String(conversation || '');
	if (!conversation) { if (done) { done(); } return; }
	var finish = function (fields) {
		var data = { conversation: conversation, host: host || 'local' };
		if (fields) {
			$.each(['model', 'thinking', 'thinking_level', 'folder', 'access', 'auto_approve'], function (i, key) {
				if (fields[key] !== undefined && fields[key] !== null) { data[key] = fields[key]; }
			});
		}
		$.ajax({
			url: '/manager/coding/config',
			type: 'POST',
			dataType: 'json',
			data: data,
			complete: function () { if (done) { done(); } },
			error: function () {}
		});
	};
	var source = ideClaimSourceConversation();
	if (!source) { finish(null); return; }
	var stored = ideAgentStored();
	var srcHost = (stored && stored.name === source && stored.host) ? stored.host : 'local';
	$.ajax({
		url: '/manager/agents/thread',
		type: 'GET',
		dataType: 'json',
		data: { kind: 'coding', name: source, host: srcHost },
		success: function (r) { finish((r && r.config) ? r.config : null); },
		error: function () { finish(null); }
	});
}

function ideClaimPromptToAgentStage(id, prompt, win, done) {
	id = String(id || '');
	if (!id) { if (done) { done(); } return; }
	var host = $('#ide .ide_agent_host_pick').val() || 'local';
	var name = 'ide_agent_' + Date.now();
	ideClaimConfigCopy(name, host, function () {
		ideAgentClaimJobSet(name, id);
		ideAgentPendingDraftPut(name, host, prompt || '');
		ideAgentRegister(name, host);
		ideAgentRemember({ name: name, host: host });
		// Already in Agent mode (a changed mode switch or a future caller made
		// from the Agent pane): open the fresh thread directly; select applies
		// the draft.
		if (typeof ideAgentMode === 'function' && ideAgentMode() === 'agent' && ideAgentPanel().length) {
			ideAgentSelect(name, host, ideAgentT('New conversation'));
		}
		else if (typeof ideAgentModeSet === 'function') {
			ideAgentModeSet('agent', win || undefined);
		}
		else { location.reload(); }
		if (done) { done(); }
	});
}

function ideClaimPromptToAgent(id, win, prompt) {
	id = String(id || '');
	if (!id) { return; }
	var key = 'prompt:' + id;
	if (ide_claim_agent_busy[key]) { return; }
	ide_claim_agent_busy[key] = 1;
	var go = function (text, error) {
		if (error) { delete ide_claim_agent_busy[key]; ideClaimAgentNote(error); return; }
		ideClaimPromptToAgentStage(id, text, win, function () { delete ide_claim_agent_busy[key]; });
	};
	if (typeof prompt === 'string') { go(prompt); return; }
	ideClaimPromptFetch(id, go);
}

var ide_claim_submenu = null;
var ide_claim_submenu_timer = null;

function ideClaimSubmenuClose() {
	if (ide_claim_submenu_timer) { clearTimeout(ide_claim_submenu_timer); ide_claim_submenu_timer = null; }
	if (ide_claim_submenu) { ide_claim_submenu.remove(); ide_claim_submenu = null; }
}

function ideClaimMenuClose() {
	ideClaimSubmenuClose();
	if (ide_claim_menu) { ide_claim_menu.remove(); ide_claim_menu = null; }
}

// The Assign to team submenu loads every team from the claims teams route and
// opens beside the item: to the right when there is room, else mirrored to the
// left. A team click posts the job to the team's job queue; the Teams board
// Play button then runs through that queue.
function ideClaimTeamSubmenuToggle(id, anchor) {
	anchor = anchor && anchor.length ? anchor : $();
	if (ide_claim_submenu) {
		if (anchor.length && ide_claim_submenu.data('anchor') === anchor[0]) { return; }
		ideClaimSubmenuClose();
	}
	id = String(id || '');
	var sub = $('<div class="ide_claim_submenu" role="menu"></div>');
	sub.append($('<div class="ide_claim_submenu_title"></div>').text(ideAgentT('Assign to team')));
	var loading = $('<div class="ide_claim_submenu_empty"></div>').text(ideAgentT('Loading teams…'));
	sub.append(loading);
	$('body').append(sub);
	ide_claim_submenu = sub;
	sub.data('anchor', anchor.length ? anchor[0] : null);
	var place = function () {
		var a = anchor && anchor.length ? anchor[0].getBoundingClientRect() : null;
		var w = sub.outerWidth() || 190;
		var h = sub.outerHeight() || 120;
		var vw = window.innerWidth || 0;
		var vh = window.innerHeight || 0;
		var left = a ? (a.right + 2) : 0;
		if (!a || left + w > vw - 6) { left = a ? (a.left - w - 2) : 0; }
		left = Math.max(6, Math.min(left, vw - w - 6));
		var top = a ? a.top : 0;
		top = Math.max(6, Math.min(top, vh - h - 6));
		sub.css({ left: left + 'px', top: top + 'px' });
	};
	place();
	var hoverIn = function () {
		if (ide_claim_submenu_timer) { clearTimeout(ide_claim_submenu_timer); ide_claim_submenu_timer = null; }
	};
	sub.on('mouseenter', hoverIn);
	$.ajax({
		url: '/manager/intelligence/claims/teams',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function (r) {
			if (ide_claim_submenu !== sub) { return; }
			var teams = (r && r.ok && r.teams) ? r.teams : [];
			loading.remove();
			if (!teams.length) {
				sub.append($('<div class="ide_claim_submenu_empty"></div>').text(ideAgentT('No teams yet.')));
				place();
				return;
			}
			$.each(teams, function (i, t) {
				var tid = String((t && t.id) || '');
				if (!tid) { return; }
				var b = $('<button type="button" role="menuitem" class="ide_claim_submenu_team"></button>')
					.text(tid)
					.attr('title', ideAgentT('Assign to team') + ' ' + tid)
					.on('click', function (e) {
						e.preventDefault();
						e.stopPropagation();
						ideClaimMenuClose();
						ideClaimTeamQueue(tid, id);
					});
				sub.append(b);
			});
			place();
		},
		error: function () {
			if (ide_claim_submenu !== sub) { return; }
			loading.remove();
			sub.append($('<div class="ide_claim_submenu_empty"></div>').text(ideAgentT('The teams could not be read.')));
			place();
		}
	});
}

function ideClaimTeamQueue(team, id) {
	team = String(team || '');
	id = String(id || '');
	if (!team || !id) { return; }
	$.ajax({
		url: '/manager/intelligence/claims/team/queue',
		type: 'POST',
		dataType: 'json',
		data: { team: team, job: id },
		success: function (r) {
			if (r && r.ok) {
				ideClaimAgentNote(ideAgentT('Assigned job ') + id + ' → ' + team);
				ideClaimsNudge();
			} else {
				ideClaimAgentNote((r && r.error) || ideAgentT('The job could not be assigned to the team.'));
			}
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			ideClaimAgentNote((r && r.error) || ideAgentT('The job could not be assigned to the team.'));
		}
	});
}

// ---- Report a bug or request a feature ------------------------------------
// The overlay sits beside #ide_claims, outside the 3-second board swap, so an
// open form is never wiped. The report posts through the claims/report route,
// which adds an ordinary job (bug or feature plus a priority label) and queues
// it on a team when one is chosen.
function ideClaimReportBox(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	var box = w.find('#ide_claim_report');
	return box.length ? box : $('#ide_claim_report');
}
function ideClaimReportStatus(box, text, isError) {
	var st = box.find('.ide_claim_report_status');
	if (!st.length) { return; }
	st.text(text || '').toggleClass('is_error', !!isError).attr('hidden', !text);
}
function ideClaimReportTeams(box) {
	var sel = box.find('select[name="team"]');
	if (!sel.length) { return; }
	var current = sel.val() || '';
	$.ajax({
		url: '/manager/intelligence/claims/teams',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function (r) {
			var teams = (r && r.ok && r.teams) ? r.teams : [];
			sel.find('option').filter(function () { return ($(this).val() || '') !== ''; }).remove();
			$.each(teams, function (i, t) {
				var id = String((t && t.id) || '');
				if (!id) { return; }
				sel.append($('<option></option>').val(id).text(id));
			});
			if (current) { sel.val(current); }
		}
	});
}
function ideClaimReportOpen(win) {
	var box = ideClaimReportBox(win);
	if (!box.length) { return; }
	box.removeAttr('hidden');
	ideClaimReportStatus(box, '', false);
	ideClaimReportTeams(box);
	var title = box.find('input[name="title"]');
	if (title.length) { title.trigger('focus'); }
}
function ideClaimReportClose(win) {
	var box = ideClaimReportBox(win);
	if (!box.length) { return; }
	box.attr('hidden', true);
	ideClaimReportStatus(box, '', false);
}
function ideClaimReportSubmit(form) {
	form = $(form);
	var box = form.closest('#ide_claim_report');
	var title = String(form.find('input[name="title"]').val() || '').replace(/^\s+|\s+$/g, '');
	if (!title) {
		ideClaimReportStatus(box, ideAgentT('A title is required.'), true);
		form.find('input[name="title"]').trigger('focus');
		return;
	}
	var data = {
		type: form.find('input[name="type"]:checked').val() || 'bug',
		title: title,
		body: form.find('textarea[name="body"]').val() || '',
		priority: form.find('select[name="priority"]').val() || 'normal',
		team: form.find('select[name="team"]').val() || ''
	};
	var btn = form.find('.ide_claim_report_submit');
	if (btn.prop('disabled')) { return; }
	btn.prop('disabled', true);
	ideClaimReportStatus(box, ideAgentT('Reporting…'), false);
	$.ajax({
		url: '/manager/intelligence/claims/report',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (!r || !r.ok) {
				ideClaimReportStatus(box, (r && r.error) || ideAgentT('The report could not be posted.'), true);
				return;
			}
			var id = String(r.id || '');
			var win = form.closest('.wind');
			form.find('input[name="title"]').val('');
			form.find('textarea[name="body"]').val('');
			form.find('select[name="team"]').val('');
			form.find('input[name="type"][value="bug"]').prop('checked', true);
			form.find('select[name="priority"]').val('normal');
			ideClaimReportClose(win);
			if (id) {
				ideClaimAgentNote(ideAgentT('Reported job ') + id);
				ideClaimsPanelSet('progress', win);
				ideClaimsNudge(win);
				ideClaimDetailOpen(id, win);
			} else {
				ideClaimsNudge(win);
			}
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			ideClaimReportStatus(box, (r && r.error) || ideAgentT('The report could not be posted.'), true);
		},
		complete: function () { btn.prop('disabled', false); }
	});
}
$(document).on('click', '#ide_claims .ide_claim_report_btn', function (e) {
	e.preventDefault();
	ideClaimReportOpen($(this).closest('.wind'));
});
$(document).on('click', '#ide_claim_report .ide_claim_report_close, #ide_claim_report .ide_claim_report_cancel', function (e) {
	e.preventDefault();
	ideClaimReportClose($(this).closest('.wind'));
});
$(document).on('click', '#ide_claim_report', function (e) {
	if (e.target === this) { ideClaimReportClose($(this).closest('.wind')); }
});
$(document).on('submit', '#ide_claim_report form', function (e) {
	e.preventDefault();
	ideClaimReportSubmit(this);
});
$(document).on('keydown', '#ide_claim_report', function (e) {
	if (e.key === 'Escape') { e.preventDefault(); ideClaimReportClose($(this).closest('.wind')); }
});

// ---- Message running agents ------------------------------------------------
// The Message overlay sits beside #ide_claims, outside the 3-second board swap,
// like the report form. It reads the teams, agents and leaders from the board
// markup when opened, posts through claims/message and shows the result inline.
function ideClaimMessageBox(win) {
	var w = ideWind(win);
	if (!w.length) { w = ideFrontWindow(); }
	var box = w.find('#ide_claim_message');
	return box.length ? box : $('#ide_claim_message');
}
function ideClaimMessageStatus(box, text, isError) {
	var st = box.find('.ide_claim_message_status');
	if (!st.length) { return; }
	st.text(text || '').toggleClass('is_error', !!isError).attr('hidden', !text);
}
var ideClaimMessageSentTimer = null;
function ideClaimMessageAutoGrow(area) {
	var el = area && area[0];
	if (!el) { return; }
	/* Keep the box's own height: setting 'auto' first collapses it, forces a
	   layout of the whole window on every call and makes the modal jitter. */
	if (area.val() === '') { area.height(30); return; }
	var overflow = el.scrollHeight - el.clientHeight;
	if (overflow <= 1) { return; }
	var style = window.getComputedStyle(el);
	var pad = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
	var target;
	if (style.boxSizing == 'border-box') {
		target = el.getBoundingClientRect().height + overflow;
	}
	else {
		target = (parseFloat(style.height) || (el.clientHeight - pad)) + overflow;
	}
	var max = parseFloat(style.maxHeight);
	if (!isNaN(max) && max > 0) { target = Math.min(target, max); }
	el.style.height = target + 'px';
}
function ideClaimMessageResetSend(btn) {
	if (ideClaimMessageSentTimer) { clearTimeout(ideClaimMessageSentTimer); ideClaimMessageSentTimer = null; }
	if (btn && btn.length) { btn.removeClass('is_sent').prop('disabled', false).text(ideAgentT('Send')); }
}
// After a send lands: "Message sent." beside a green checkmarked Send for 4s,
// then hide the status and turn the button back to blue (Send).
function ideClaimMessageMarkSent(box, btn) {
	ideClaimMessageStatus(box, ideAgentT('Message sent.'), false);
	if (ideClaimMessageSentTimer) { clearTimeout(ideClaimMessageSentTimer); }
	if (btn && btn.length) { btn.addClass('is_sent').prop('disabled', true).text('\u2713 ' + ideAgentT('Send')); }
	ideClaimMessageSentTimer = setTimeout(function () {
		ideClaimMessageSentTimer = null;
		ideClaimMessageStatus(box, '', false);
		ideClaimMessageResetSend(btn);
	}, 4000);
}
function ideClaimMessageTargets(box) {
	var pane = box.closest('.wind').find('#ide_claims');
	if (!pane.length) { pane = $('#ide_claims'); }
	var agentSel = box.find('select[name="agent"]');
	var teamSel = box.find('select[name="team"]');
	var agents = [], seenA = {}, teams = [], seenT = {};
	var trim = function (s) { return String(s || '').replace(/^\s+|\s+$/g, ''); };
	pane.find('.claim_team[data-team-id]').each(function () {
		var card = $(this);
		var id = trim(card.attr('data-team-id'));
		if (!id || seenT[id]) { return; }
		seenT[id] = 1;
		var leader = '';
		card.find('.claim_team_member[data-role="leader"]').each(function () {
			if (!leader) { leader = trim($(this).attr('data-agent')); }
		});
		if (!leader) {
			var lt = trim(card.find('.claim_team_leader').first().text());
			var i = lt.indexOf(':');
			leader = i >= 0 ? trim(lt.slice(i + 1)) : lt;
			if (leader === '-') { leader = ''; }
		}
		teams.push({ id: id, leader: leader });
		card.find('.claim_team_member').each(function () {
			var m = $(this);
			var a = trim(m.attr('data-agent'));
			if (!a || seenA[a]) { return; }
			seenA[a] = 1;
			agents.push({ id: a, name: trim(m.find('.claim_team_member_head b').first().text()) });
		});
	});
	pane.find('.claim_peasant_token').each(function () {
		var p = $(this);
		var a = trim(p.attr('data-agent'));
		if (!a || seenA[a]) { return; }
		seenA[a] = 1;
		agents.push({ id: a, name: trim(p.find('.claim_peasant_head b').first().text()) });
	});
	var fill = function (sel, items, emptyLabel) {
		if (!sel.length) { return; }
		var cur = trim(sel.val());
		sel.empty().append($('<option></option>').val('').text(emptyLabel));
		$.each(items, function (i, it) {
			sel.append($('<option></option>').val(it.value).text(it.label));
		});
		if (cur && sel.find('option').filter(function () { return $(this).val() === cur; }).length) { sel.val(cur); }
	};
	fill(agentSel, $.map(agents, function (a) {
		return { value: a.id, label: (a.name && a.name !== a.id) ? (a.name + ' (' + a.id + ')') : a.id };
	}), ideAgentT('Choose an agent'));
	fill(teamSel, $.map(teams, function (t) {
		return { value: t.id, label: t.leader ? (t.id + ' · ' + t.leader) : t.id };
	}), ideAgentT('Choose a team'));
}
// The Conversations dropdown picks the target kind, and the active
// conversation (when one is open) overrides it: All conversations and All
// send to all agents, Individual reveals the Agent list, Team and Team leader
// reveal the Team list (the leader is the team's current one). No radio
// buttons repeat the dropdown.
function ideClaimMessageTarget(box) {
	var active = String(box.attr('data-conversation') || '');
	var convs = box.data('ide_claim_convs') || {};
	var c = active && active !== 'none' ? convs[active] : null;
	if (c) {
		return c.kind === 'agent' ? 'agent' : c.kind === 'team' ? 'team' : c.kind === 'leader' ? 'leader' : 'all';
	}
	var f = String(box.find('.ide_claim_message_filter_select').val() || 'everything');
	return (f === 'agent' || f === 'team' || f === 'leader') ? f : 'all';
}
function ideClaimMessageSync(box) {
	var target = ideClaimMessageTarget(box);
	box.find('.ide_claim_message_target_field').each(function () {
		var kinds = String($(this).attr('data-target-for') || '').split(/\s+/);
		$(this).prop('hidden', kinds.indexOf(target) < 0);
	});
}
function ideClaimMessageNewVisibility(box) {
	var token = String(box.attr('data-conversation') || '');
	var text = String(box.find('textarea[name="text"]').val() || '').replace(/^\s+|\s+$/g, '');
	box.find('.ide_claim_message_conv_new').prop('hidden', token === 'none' && !text);
}
var ideClaimMessageTimer = null;
function ideClaimMessagePaintBadge(count) {
	count = parseInt(count, 10) || 0;
	$('.ide_claim_message_btn').each(function () {
		var badge = $(this).find('.ide_claim_message_badge');
		if (!badge.length) { return; }
		badge.text(count > 99 ? '99+' : String(count));
		badge.attr('data-count', String(count));
		if (count > 0) { badge.removeAttr('hidden'); } else { badge.attr('hidden', true); }
	});
}
function ideClaimMessageWhen(time) {
	var at = parseInt(time, 10) || 0;
	if (!at) { return ''; }
	var when = new Date(at * 1000);
	if (isNaN(when.getTime())) { return ''; }
	var now = new Date();
	if (when.toDateString() === now.toDateString()) {
		return when.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
	}
	return when.toLocaleDateString([], { month: 'short', day: 'numeric' });
}
// ---- conversations ----------------------------------------------------------
// The Message modal is a small chat: every personal message belongs to one
// conversation - the broadcast to all agents, one individual agent, one team,
// or that team's leader - named by the conversation token the server stamps on
// each message (msg-<kind>-<id>). The dropdown filters the rail by kind; a
// conversation is picked by its token, and the composer follows it.
function ideClaimMessageSlug(kind, id) {
	var raw = (String(kind || 'agent') + ':' + String(id || '')).toLowerCase();
	var slug = raw.replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
	return slug ? ('msg-' + slug) : '';
}
function ideClaimMessageConvLabel(kind) {
	if (kind === 'all') { return ideAgentT('All'); }
	if (kind === 'team') { return ideAgentT('Team'); }
	if (kind === 'leader') { return ideAgentT('Team leader'); }
	return ideAgentT('Individual');
}
function ideClaimMessageConversations(messages) {
	var map = {}, order = [];
	for (var i = 0; i < messages.length; i++) {
		var m = messages[i] || {};
		var token = String(m.conversation || '');
		if (!token) { continue; }
		var c = map[token];
		if (!c) {
			c = map[token] = {
				token: token,
				kind: String(m.conversation_kind || 'agent'),
				name: String(m.conversation_name || m.from_name || m.from || token),
				team: String(m.conversation_team || ''),
				agent: String(m.conversation_agent || ''),
				last: 0, lastText: '', unread: 0
			};
			order.push(c);
		}
		if ((m.time || 0) >= c.last) {
			c.last = m.time || 0;
			c.lastText = String(m.text || '');
		}
		if (m.unread) { c.unread += 1; }
	}
	order.sort(function (a, b) {
		return (b.last - a.last) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
	});
	return { list: order, byToken: map };
}
function ideClaimMessageConvPaint(box, data) {
	var list = box.find('.ide_claim_message_conv_list');
	if (!list.length) { return; }
	var messages = (data && data.messages) || box.data('ide_claim_messages') || [];
	var convs = ideClaimMessageConversations(messages);
	box.data('ide_claim_convs', convs.byToken);
	var filter = String(box.find('.ide_claim_message_filter_select').val() || 'everything');
	var active = String(box.attr('data-conversation') || '');
	list.empty();
	var shown = 0;
	for (var i = 0; i < convs.list.length; i++) {
		var c = convs.list[i];
		if (filter !== 'everything' && c.kind !== filter) { continue; }
		shown += 1;
		var row = $('<button type="button" class="ide_claim_message_conv" role="option"></button>')
			.attr('data-conversation', c.token)
			.attr('data-kind', c.kind)
			.attr('aria-selected', c.token === active ? 'true' : 'false')
			.toggleClass('is_active', c.token === active);
		row.append($('<span class="ide_claim_message_conv_kind"></span>').text(ideClaimMessageConvLabel(c.kind)));
		var nameLine = $('<span class="ide_claim_message_conv_name"></span>').text(c.name);
		if (c.unread) {
			nameLine.append($('<span class="ide_claim_message_conv_unread"></span>').text(String(c.unread)));
		}
		row.append(nameLine);
		var snippet = String(c.lastText || '').replace(/\s+/g, ' ');
		if (snippet.length > 60) { snippet = snippet.slice(0, 59) + '\u2026'; }
		row.append($('<span class="ide_claim_message_conv_last"></span>').text(snippet));
		list.append(row);
	}
	box.find('.ide_claim_message_conv_empty')
		.prop('hidden', shown > 0)
		.text(filter === 'everything' ? ideAgentT('No conversations yet.') : ideAgentT('No conversations of that kind yet.'));
}
function ideClaimMessagePickerFromConversation(box) {
	var token = String(box.attr('data-conversation') || '');
	var convs = box.data('ide_claim_convs') || {};
	var c = token && token !== 'none' ? convs[token] : null;
	if (!c) { return; }
	var kind = c.kind === 'agent' ? 'agent' : c.kind === 'team' ? 'team' : c.kind === 'leader' ? 'leader' : 'all';
	if (kind === 'agent' && c.agent) { box.find('select[name="agent"]').val(c.agent); }
	if ((kind === 'team' || kind === 'leader') && c.team) { box.find('select[name="team"]').val(c.team); }
	ideClaimMessageSync(box);
}
function ideClaimMessageLogPaint(box, data) {
	var list = box.find('.ide_claim_message_log_list');
	if (!list.length) { return; }
	var messages = (data && data.messages) || [];
	var name = String((data && data.name) || '');
	box.data('ide_claim_messages', messages);
	box.data('ide_claim_name', name);
	box.data('ide_claim_unread', data ? data.unread : undefined);
	// Paint the rail first: a conversation named by a notice has a row to
	// highlight, and the active choice is checked against what really exists.
	ideClaimMessageConvPaint(box, data);
	var token = String(box.attr('data-conversation') || '');
	var convs = box.data('ide_claim_convs') || {};
	if (token !== 'none' && (!token || !convs[token])) {
		var sorted = ideClaimMessageConversations(messages).list;
		token = sorted.length ? sorted[0].token : '';
		box.attr('data-conversation', token);
	}
	var activeConv = token && token !== 'none' ? convs[token] : null;
	// The composer follows the conversation: sync the Send-to picker when the
	// active conversation changes, never on every poll (a manual target choice
	// stays put until another conversation is picked or a send lands).
	var lastPick = String(box.data('ide_claim_picker_conv') || 'none');
	if (token !== lastPick) {
		box.data('ide_claim_picker_conv', token);
		ideClaimMessagePickerFromConversation(box);
	}
	box.find('.ide_claim_message_conv_title').text(activeConv ? activeConv.name
		: (token === 'none' ? ideAgentT('New message') : ideAgentT('All conversations')));
	box.find('.ide_claim_message_composer_who').text(activeConv
		? (ideAgentT('Message') + ' ' + activeConv.name) : ideAgentT('New message'));
	ideClaimMessageNewVisibility(box);
	box.find('.ide_claim_message_conv_title').attr('data-conversation', token);
	var listEl = list[0];
	var oldTop = listEl ? listEl.scrollTop : 0;
	var nearBottom = listEl ? (listEl.scrollHeight - oldTop - listEl.clientHeight) < 48 : true;
	var reply = null;
	var oldReply = list.find('.ide_claim_message_reply_form').first();
	if (oldReply.length) {
		var oldArea = oldReply.find('textarea[name="reply_text"]');
		var oldEl = oldArea[0];
		reply = {
			id: oldReply.attr('data-message-id') || '',
			agent: oldReply.attr('data-agent') || '',
			text: String(oldArea.val() || ''),
			focus: !!(oldEl && document.activeElement === oldEl),
			caret: null
		};
		if (reply.focus && oldEl) {
			try { reply.caret = { start: oldEl.selectionStart, end: oldEl.selectionEnd }; } catch (e) {}
		}
	}
	list.empty();
	// Oldest first and newest at the bottom, only the active conversation's words.
	var shownRows = 0;
	for (var i = messages.length - 1; i >= 0; i--) {
		var m = messages[i] || {};
		if (token === 'none') { continue; }
		if (token && String(m.conversation || '') !== token) { continue; }
		shownRows += 1;
		var out = !!m.outgoing;
		var bubble = $('<div class="ide_claim_message_bubble"></div>').toggleClass('is_out', out);
		bubble.attr('data-message-id', m.id || '');
		if (!out && m.from) { bubble.attr('data-agent', m.from); }
		var head = $('<div class="ide_claim_message_bubble_head"></div>');
		head.append($('<b></b>').text(out ? (name || ideAgentT('You')) : (m.from_name || m.from || '?')));
		var when = ideClaimMessageWhen(m.time);
		if (when) { head.append($('<span></span>').text(when)); }
		var prio = String(m.priority || 'normal');
		if (prio === 'high' || prio === 'emergency') {
			head.append($('<span class="claim_priority_chip claim_priority_' + (prio === 'emergency' ? 'critical' : 'high') + '"></span>').text(prio));
		}
		if (!out && m.from) {
			head.append($('<button type="button" class="ide_claim_message_reply_btn"></button>')
				.text(typeof jawnosT === 'function' ? jawnosT('Reply') : 'Reply')
				.attr('hint', typeof jawnosT === 'function' ? jawnosT('Reply to this agent') : 'Reply to this agent')
				.attr('aria-label', typeof jawnosT === 'function' ? jawnosT('Reply to this agent') : 'Reply to this agent'));
		}
		bubble.append(head);
		bubble.append($('<div class="ide_claim_message_bubble_text"></div>').text(String(m.text || '')));
		list.append(bubble);
	}
	if (reply && reply.id && reply.agent) {
		list.find('.ide_claim_message_bubble').each(function () {
			var bubble = $(this);
			if (bubble.attr('data-message-id') !== reply.id || bubble.attr('data-agent') !== reply.agent) { return; }
			bubble.append(ideClaimMessageReplyForm({ id: reply.id, agent: reply.agent }, reply.text));
			if (reply.focus) {
				var area = bubble.find('textarea[name="reply_text"]');
				area.trigger('focus');
				if (reply.caret && area[0] && typeof area[0].setSelectionRange === 'function') {
					try { area[0].setSelectionRange(reply.caret.start, reply.caret.end); } catch (e) {}
				}
			}
			return false;
		});
	}
	box.find('.ide_claim_message_log_empty')
		.prop('hidden', shownRows > 0)
		.text(token === 'none' ? ideAgentT('Pick a target and type a message below.')
			: (token ? ideAgentT('No messages in this conversation yet.') : ideAgentT('No messages from agents yet.')));
	if (listEl) {
		if (!data || !data.keepScroll || nearBottom) { listEl.scrollTop = listEl.scrollHeight; }
		else { listEl.scrollTop = oldTop; }
	}
	if (data && data.unread !== undefined) { ideClaimMessagePaintBadge(data.unread); }
}
function ideClaimMessageReplyForm(message, text) {
	var form = $('<form class="ide_claim_message_reply_form"></form>');
	form.attr('data-message-id', message.id || '');
	form.attr('data-agent', message.agent || '');
	var area = $('<textarea name="reply_text" rows="2" required></textarea>')
		.attr('placeholder', typeof jawnosT === 'function' ? jawnosT('Write a reply…') : 'Write a reply…')
		.val(text || '');
	var actions = $('<div class="ide_claim_message_reply_actions"></div>');
	actions.append($('<button type="submit" class="ide_claim_message_reply_submit"></button>').text(ideAgentT('Send')));
	actions.append($('<button type="button" class="ide_claim_message_reply_cancel"></button>').text(ideAgentT('Cancel')));
	form.append(area, actions);
	return form;
}
function ideClaimMessageReplySubmit(form) {
	form = $(form);
	var box = form.closest('#ide_claim_message');
	var win = form.closest('.wind');
	var agent = String(form.attr('data-agent') || '');
	var id = String(form.attr('data-message-id') || '');
	var text = String(form.find('textarea[name="reply_text"]').val() || '').replace(/^\s+|\s+$/g, '');
	if (!agent || !id) {
		ideClaimMessageStatus(box, ideAgentT('The original agent message could not be found.'), true);
		return;
	}
	if (!text) {
		ideClaimMessageStatus(box, typeof jawnosT === 'function' ? jawnosT('A reply is required.') : 'A reply is required.', true);
		form.find('textarea[name="reply_text"]').trigger('focus');
		return;
	}
	var btn = form.find('.ide_claim_message_reply_submit');
	if (btn.prop('disabled')) { return; }
	btn.prop('disabled', true);
	ideClaimMessageStatus(box, ideAgentT('Sending…'), false);
	$.ajax({
		url: '/manager/intelligence/claims/message',
		type: 'POST',
		dataType: 'json',
		data: { target: 'agent', agent: agent, text: text, priority: 'normal', reply_to: id },
		success: function (r) {
			if (!r || !r.ok) {
				ideClaimMessageStatus(box, (r && r.error) || ideAgentT('The reply could not be sent.'), true);
				return;
			}
			form.remove();
			ideClaimAgentNote(typeof jawnosT === 'function' ? jawnosT('Sent the reply') : 'Sent the reply');
			ideClaimMessageLoad(box, { keepScroll: true });
			ideClaimsNudge(win);
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			ideClaimMessageStatus(box, (r && r.error) || ideAgentT('The reply could not be sent.'), true);
		},
		complete: function () { btn.prop('disabled', false); }
	});
}
function ideClaimMessageMarkSeen(box, data) {
	var id = String((data && data.last_incoming_id) || 'all');
	$.ajax({
		url: '/manager/intelligence/claims/person/messages/seen',
		type: 'POST',
		dataType: 'json',
		data: { id: id },
		success: function (r) {
			if (r && r.ok) {
				ideClaimMessagePaintBadge(r.unread || 0);
				var win = box.closest('.wind');
				if (win.length && typeof ideClaimsNudge === 'function') { ideClaimsNudge(win); }
			}
		}
	});
}
// One poll at a time: when the board host is slow (congestion), the fallback
// interval must not stack overlapping loads behind it (job 00001000). The
// websocket agent_message push refreshes an open Message modal at once; the
// 15s poll is only the fallback beside it, so an open modal does not pay a
// 1s relay round trip every 3s.
var THEJAWN_CLAIM_MESSAGE_POLL_MS = 15000;
var ideClaimMessageLoadBusy = false;
function ideClaimMessageLoad(box, opts) {
	opts = opts || {};
	if (!box.length || box.attr('hidden')) { return; }
	if (ideClaimMessageLoadBusy) { return; }
	ideClaimMessageLoadBusy = true;
	$.ajax({
		url: '/manager/intelligence/claims/person/messages',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function (r) {
			if (!r || !r.ok) { return; }
			if (box.attr('hidden')) { return; }
			var messages = (r.messages || []);
			var key = String(r.last_id || '') + '|' + String(r.last_incoming_id || '')
				+ '|' + messages.length + '|' + (r.unread || 0) + '|' + String(r.name || '');
			var same = !!opts.keepScroll && box.attr('data-message-key') === key;
			if (!same) {
				box.attr('data-message-key', key);
				ideClaimMessageLogPaint(box, {
					messages: messages,
					name: r.name || '',
					unread: r.unread || 0,
					keepScroll: !!opts.keepScroll
				});
			}
			if ((r.unread || 0) > 0) { ideClaimMessageMarkSeen(box, r); }
		},
		complete: function () { ideClaimMessageLoadBusy = false; }
	});
}
var ideClaimMessagePushedAt = 0;
function ideClaimMessagePushed() {
	var box = ideClaimMessageBox();
	if (!box.length || box.attr('hidden')) { return; }
	var now = Date.now();
	if (now - ideClaimMessagePushedAt < 1000) { return; }
	ideClaimMessagePushedAt = now;
	ideClaimMessageLoad(box, { keepScroll: true });
}
function ideClaimMessageOpen(win, conversation) {
	var box = ideClaimMessageBox(win);
	if (!box.length) { return; }
	if (conversation !== undefined) {
		// A notice about one conversation names it, so a press on the card
		// opens that conversation rather than the app's front door.
		box.attr('data-conversation', String(conversation || ''));
		var tries = 0, started = false;
		var timer = setInterval(function () {
			tries += 1;
			var boxNow = ideClaimMessageBox();
			if (boxNow.length && boxNow.attr('hidden') === undefined) { clearInterval(timer); ideClaimMessageOpen(undefined, conversation); return; }
			if (ideAgentMode() === 'claims' && boxNow.length) { clearInterval(timer); ideClaimMessageOpen(undefined, conversation); return; }
			if (!$('.wind[app="ide"] #ide').length && !$('#ide').length) {
				if (tries > 120) { clearInterval(timer); }
				return;
			}
			if (!started && typeof ideAgentModeSet === 'function') { started = true; ideAgentModeSet('claims'); }
			if (tries > 200) { clearInterval(timer); }
		}, 100);
	}
	box.removeAttr('hidden');
	// A narrow window folds the conversation list away; the toggle (or picking a
	// conversation) brings it back. A wide window starts with it open.
	var narrow = (window.innerWidth || 0) <= 720;
	var wantList = conversation !== undefined ? (!narrow || !String(conversation || '')) : !narrow;
	box.toggleClass('is_list_open', wantList);
	box.find('.ide_claim_message_list_toggle').attr('aria-expanded', wantList ? 'true' : 'false');
	ideClaimMessageStatus(box, '', false);
	ideClaimMessageResetSend(box.find('.ide_claim_message_submit'));
	ideClaimMessageTargets(box);
	ideClaimMessageSync(box);
	ideClaimMessageLoad(box, { keepScroll: false });
	if (ideClaimMessageTimer) { clearInterval(ideClaimMessageTimer); }
	ideClaimMessageTimer = setInterval(function () {
		var b = ideClaimMessageBox();
		if (!b.length || b.attr('hidden')) {
			clearInterval(ideClaimMessageTimer);
			ideClaimMessageTimer = null;
			return;
		}
		ideClaimMessageLoad(b, { keepScroll: true });
	}, THEJAWN_CLAIM_MESSAGE_POLL_MS);
	var text = box.find('textarea[name="text"]');
	if (text.length) { ideClaimMessageAutoGrow(text); text.trigger('focus'); }
}
function ideClaimMessageClose(win) {
	var box = ideClaimMessageBox(win);
	if (!box.length) { return; }
	box.attr('hidden', true);
	ideClaimMessageStatus(box, '', false);
	ideClaimMessageResetSend(box.find('.ide_claim_message_submit'));
	if (ideClaimMessageTimer) { clearInterval(ideClaimMessageTimer); ideClaimMessageTimer = null; }
}
// A notice that an agent sent the person a message names its conversation
// (msg-<slug>), so a press on it opens the IDE's Message modal at that
// conversation rather than the app's front door. The modal is drawn only in
// the Claims pane, so the IDE switches there first and the modal is opened
// once the pane is in the page. Returns 1 once the open was started or done.
function ideClaimMessageNotice(conversation) {
	conversation = String(conversation || '').replace(/[^A-Za-z0-9_.-]/g, '');
	if (!conversation) { return 0; }
	var tries = 0, started = false;
	var timer = setInterval(function () {
		tries += 1;
		var box = ideClaimMessageBox();
		if (ideAgentMode() === 'claims' && box.length) {
			clearInterval(timer);
			ideClaimMessageOpen(undefined, conversation);
			return;
		}
		if (!$('.wind[app="ide"] #ide').length && !$('#ide').length) {
			if (tries > 120) { clearInterval(timer); }
			return;
		}
		if (!started && typeof ideAgentModeSet === 'function') { started = true; ideAgentModeSet('claims'); }
		if (tries > 200) { clearInterval(timer); }
	}, 100);
	return 1;
}
function ideClaimMessageSubmit(form) {
	form = $(form);
	var box = form.closest('#ide_claim_message');
	var target = ideClaimMessageTarget(box);
	var text = String(box.find('textarea[name="text"]').val() || '').replace(/^\s+|\s+$/g, '');
	if (!text) {
		ideClaimMessageStatus(box, ideAgentT('A message is required.'), true);
		box.find('textarea[name="text"]').trigger('focus');
		return;
	}
	var agent = target === 'agent' ? (box.find('select[name="agent"]').val() || '') : '';
	var team = (target === 'team' || target === 'leader') ? (box.find('select[name="team"]').val() || '') : '';
	if (target === 'agent' && !agent) {
		ideClaimMessageStatus(box, ideAgentT('Choose an agent to message.'), true);
		return;
	}
	if ((target === 'team' || target === 'leader') && !team) {
		ideClaimMessageStatus(box, ideAgentT('Choose a team to message.'), true);
		return;
	}
	var data = {
		target: target,
		agent: agent,
		team: team,
		priority: box.find('select[name="priority"]').val() || 'normal',
		text: text
	};
	var btn = form.find('.ide_claim_message_submit');
	if (btn.prop('disabled')) { return; }
	ideClaimMessageResetSend(btn);
	btn.prop('disabled', true);
	ideClaimMessageStatus(box, ideAgentT('Sending…'), false);
	$.ajax({
		url: '/manager/intelligence/claims/message',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (!r || !r.ok) {
				ideClaimMessageStatus(box, (r && r.error) || ideAgentT('The message could not be sent.'), true);
				return;
			}
			var win = form.closest('.wind');
			box.find('textarea[name="text"]').val('');
			ideClaimMessageAutoGrow(box.find('textarea[name="text"]'));
			ideClaimMessageMarkSent(box, btn);
			box.find('select[name="priority"]').val('normal');
			ideClaimAgentNote(ideAgentT('Sent the message to ') + (r.count || 0) + ' ' + ideAgentT('target(s)'));
			// Stay on the conversation the message just went to.
			var sentConv = '';
			if (target === 'all') { sentConv = ideClaimMessageSlug('all', 'all'); }
			else if (target === 'agent' && agent) { sentConv = ideClaimMessageSlug('agent', agent); }
			else if ((target === 'team' || target === 'leader') && team) { sentConv = ideClaimMessageSlug(target, team); }
			if (sentConv) { box.attr('data-conversation', sentConv); }
			ideClaimMessageLoad(box, { keepScroll: false });
			ideClaimsNudge(win);
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			ideClaimMessageStatus(box, (r && r.error) || ideAgentT('The message could not be sent.'), true);
		},
		complete: function () { if (!btn.hasClass('is_sent')) { btn.prop('disabled', false); } }
	});
}
$(document).on('click', '.ide_claim_message_btn', function (e) {
	e.preventDefault();
	ideClaimMessageOpen($(this).closest('.wind'));
});
$(document).on('change', '#ide_claim_message .ide_claim_message_filter_select', function () {
	var box = $(this).closest('#ide_claim_message');
	var f = String($(this).val() || 'everything');
	var convs = box.data('ide_claim_convs') || {};
	var active = String(box.attr('data-conversation') || '');
	var c = active && active !== 'none' ? convs[active] : null;
	if (f !== 'everything' && (!c || c.kind !== f)) {
		box.attr('data-conversation', 'none');
		box.data('ide_claim_picker_conv', 'none');
	}
	ideClaimMessageSync(box);
	ideClaimMessageLogPaint(box, {
		messages: box.data('ide_claim_messages') || [],
		name: box.data('ide_claim_name') || '',
		unread: box.data('ide_claim_unread'),
		keepScroll: false
	});
});
$(document).on('click', '#ide_claim_message .ide_claim_message_conv', function () {
	var box = $(this).closest('#ide_claim_message');
	box.attr('data-conversation', $(this).attr('data-conversation') || '');
	if ((window.innerWidth || 0) <= 720) {
		box.removeClass('is_list_open');
		box.find('.ide_claim_message_list_toggle').attr('aria-expanded', 'false');
	}
	ideClaimMessagePickerFromConversation(box);
	ideClaimMessageLogPaint(box, {
		messages: box.data('ide_claim_messages') || [],
		name: box.data('ide_claim_name') || '',
		unread: box.data('ide_claim_unread'),
		keepScroll: false
	});
});
$(document).on('click', '#ide_claim_message .ide_claim_message_list_toggle', function () {
	var box = $(this).closest('#ide_claim_message');
	box.toggleClass('is_list_open');
	$(this).attr('aria-expanded', box.hasClass('is_list_open') ? 'true' : 'false');
});
$(document).on('click', '#ide_claim_message .ide_claim_message_conv_new', function () {
	var box = $(this).closest('#ide_claim_message');
	box.attr('data-conversation', 'none');
	box.find('.ide_claim_message_filter_select').val('everything');
	ideClaimMessageSync(box);
	ideClaimMessageLogPaint(box, {
		messages: box.data('ide_claim_messages') || [],
		name: box.data('ide_claim_name') || '',
		unread: box.data('ide_claim_unread'),
		keepScroll: false
	});
	box.find('textarea[name="text"]').trigger('focus');
});
$(document).on('keyup', '#ide_claim_message textarea[name="text"]', function () {
	ideClaimMessageNewVisibility($(this).closest('#ide_claim_message'));
});
$(document).on('click', '#ide_claim_message .ide_claim_message_close, #ide_claim_message .ide_claim_message_cancel', function (e) {
	e.preventDefault();
	ideClaimMessageClose($(this).closest('.wind'));
});
$(document).on('click', '#ide_claim_message', function (e) {
	if (e.target === this) { ideClaimMessageClose($(this).closest('.wind')); }
});
$(document).on('click', '#ide_claim_message .ide_claim_message_reply_btn', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var bubble = $(this).closest('.ide_claim_message_bubble');
	var box = bubble.closest('#ide_claim_message');
	box.find('.ide_claim_message_reply_form').remove();
	var form = ideClaimMessageReplyForm({
		id: bubble.attr('data-message-id') || '',
		agent: bubble.attr('data-agent') || ''
	}, '');
	bubble.append(form);
	form.find('textarea[name="reply_text"]').trigger('focus');
});
$(document).on('click', '#ide_claim_message .ide_claim_message_reply_cancel', function (e) {
	e.preventDefault();
	e.stopPropagation();
	$(this).closest('.ide_claim_message_reply_form').remove();
});
$(document).on('submit', '#ide_claim_message .ide_claim_message_reply_form', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimMessageReplySubmit(this);
});
$(document).on('submit', '#ide_claim_message form.ide_claim_message_form', function (e) {
	e.preventDefault();
	ideClaimMessageSubmit(this);
});
// Enter sends the message and Shift+Enter starts a new line, in the composer
// and in an inline reply alike; Alt, Ctrl or Meta with Enter and an IME
// composition (Enter that commits a candidate) keep the browser's own action.
// The send handlers refuse a second send while one is in flight, so a held
// Enter sends once.
$(document).on('keydown', '#ide_claim_message textarea[name="text"]', function (e) {
	if (e.key !== 'Enter' || e.shiftKey || e.altKey || e.ctrlKey || e.metaKey) { return; }
	if (e.isComposing || (e.originalEvent && e.originalEvent.isComposing) || e.keyCode === 229) { return; }
	e.preventDefault();
	ideClaimMessageSubmit($(this).closest('form.ide_claim_message_form'));
});
$(document).on('keydown', '#ide_claim_message textarea[name="reply_text"]', function (e) {
	if (e.key !== 'Enter' || e.shiftKey || e.altKey || e.ctrlKey || e.metaKey) { return; }
	if (e.isComposing || (e.originalEvent && e.originalEvent.isComposing) || e.keyCode === 229) { return; }
	e.preventDefault();
	ideClaimMessageReplySubmit($(this).closest('form.ide_claim_message_reply_form'));
});
$(document).on('keydown', '#ide_claim_message', function (e) {
	if (e.key === 'Escape') { e.preventDefault(); ideClaimMessageClose($(this).closest('.wind')); }
});

function ideClaimPlayTeam(team, pane, concurrency, minutes) {
	team = String(team || '');
	if (!team) { return; }
	var conc = parseInt(concurrency, 10);
	if (!(conc > 0)) { conc = 1; }
	if (conc > 50) { conc = 50; }
	var mins = parseInt(minutes, 10);
	if (!(mins > 0)) { mins = 0; }
	ideTeamNotice(pane, ideAgentT('Sending the team\'s assigned jobs to the coding agent…'), true);
	var data = { team: team, concurrency: conc };
	if (mins > 0) { data.minutes = mins; }
	var host = $('#ide .ide_agent_host_pick').val() || '';
	if (host) { data.host = host; }
	var source = ideClaimSourceConversation();
	if (source) { data.source = source; }
	$.ajax({
		url: '/manager/intelligence/claims/team/play',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (!r) { ideTeamNotice(pane, ideAgentT('The team could not play.'), false); return; }
			var started = (r.started || []).length;
			var skipped = (r.skipped || []).length;
			var failed = (r.failed || []);
			var msg = ideAgentT('Started ') + started + ideAgentT(' assigned job(s)');
			if (conc > 1) { msg += ' (' + ideAgentT('concurrency') + ' ' + conc + ')'; }
			if (mins > 0) { msg += ' · ' + ideAgentT('playing for') + ' ' + mins + ' ' + ideAgentT('min'); }
			if (skipped) { msg += ', ' + skipped + ' ' + ideAgentT('skipped'); }
			if (failed.length) {
				msg += ' · ' + failed.map(function (f) { return (f.id || '') + ': ' + (f.error || ''); }).join('; ');
			}
			ideTeamNotice(pane, msg, !failed.length);
			ideClaimsNudge(pane.closest('.wind'));
		},
		error: function (xhr) {
			var r = xhr && xhr.responseJSON;
			ideTeamNotice(pane, (r && r.error) || ideAgentT('The team could not play.'), false);
		}
	});
}

function ideClaimMenuButton(label, hint, handler) {
	return $('<button type="button" role="menuitem"></button>')
		.text(ideAgentT(label))
		.attr('hint', ideAgentT(hint))
		.on('click', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideClaimMenuClose();
			handler();
		});
}

function ideClaimMenuSubmenuButton(label, hint, id, handler) {
	var b = $('<button type="button" role="menuitem" class="ide_claim_submenu_item" aria-haspopup="menu" aria-expanded="false"></button>')
		.text(ideAgentT(label) + ' ▸')
		.attr('hint', ideAgentT(hint));
	b.on('mouseenter', function () { handler(id, b); });
	b.on('click', function (e) {
		e.preventDefault();
		e.stopPropagation();
		handler(id, b);
	});
	return b;
}

function ideClaimMenuShow(x, y, id, thread, host) {
	id = String(id || '');
	if (!id) { return; }
	thread = String(thread || '');
	host = String(host || 'local');
	ideClaimMenuClose();
	var menu = $('<div class="ide_claim_menu" role="menu"></div>');
	if (thread) {
		menu.append(ideClaimMenuButton('View Agent', 'Open the coding agent thread for this slice', function () { ideClaimThreadOpen(thread, host); }));
	} else {
		menu.append(ideClaimMenuButton('Send to Agent', 'Start a coding thread for this slice now', function () { ideClaimSendToAgent(id); }));
		menu.append(ideClaimMenuButton('Prompt to Agent', 'Fill a new agent conversation with this slice prompt', function () { ideClaimPromptToAgent(id); }));
	}
	menu.append(ideClaimMenuSubmenuButton('Assign to team', 'Add this job to a team\'s assigned jobs', id, function (jid, anchor) { ideClaimTeamSubmenuToggle(jid, anchor); }));
	$('body').append(menu);
	var w = menu.outerWidth() || 170;
	var h = menu.outerHeight() || 80;
	var left = Math.max(6, Math.min(x || 0, (window.innerWidth || 0) - w - 6));
	var top = Math.max(6, Math.min(y || 0, (window.innerHeight || 0) - h - 6));
	menu.css({ left: left + 'px', top: top + 'px' });
	ide_claim_menu = menu;
}

if (typeof jawnosContextMenuOn === 'function') { jawnosContextMenuOn(ide_claim_menu_sel); }

function ideClaimReadyOpen(id, win) {
	id = String(id || '');
	if (!id) { return; }
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	var target = box.find('.claim_job_ready');
	if (!target.length) { return; }
	target.removeAttr('hidden').html($('<div class="claim_ready_status intelligence_sub"></div>').text(ideAgentT('Reading ready slices…')));
	var btn = box.find('.claim_job_ready_open');
	btn.prop('disabled', true);
	$.ajax({
		url: '/manager/intelligence/claims/ready',
		type: 'POST',
		dataType: 'json',
		data: { id: id },
		success: function (r) {
			if (ideClaimDetailId !== id) { return; }
			if (r && r.ok && typeof r.html === 'string') {
				target.html(r.html).removeAttr('hidden');
			} else {
				target.html($('<div class="claim_ready_status intelligence_sub"></div>').text((r && r.error) || ideAgentT('The ready slices could not be read.')));
			}
		},
		error: function () {
			if (ideClaimDetailId !== id) { return; }
			target.html($('<div class="claim_ready_status intelligence_sub"></div>').text(ideAgentT('The ready slices could not be read.')));
		},
		complete: function () { btn.prop('disabled', false); }
	});
}

function ideClaimReadyStart(id, win) {
	id = String(id || '');
	var box = ideClaimDetailBox(win);
	if (!id || !box.length) { return; }
	var target = box.find('.claim_job_ready');
	var status = target.find('.claim_ready_status');
	var chosen = [];
	target.find('.claim_ready_check:checked').each(function () {
		var item = $(this).closest('.claim_ready_item');
		var sid = $(this).attr('data-id') || item.attr('data-slice-id') || '';
		if (!sid) { return; }
		var prompt = item.find('.claim_ready_prompt').val() || '';
		chosen.push({ id: sid, prompt: prompt });
	});
	if (!chosen.length) {
		status.text(ideAgentT('Tick at least one slice.'));
		return;
	}
	var btn = target.find('.claim_ready_start');
	if (btn.data('busy')) { return; }
	btn.data('busy', 1).prop('disabled', true);
	status.text(ideAgentT('Starting the selected threads…'));
	var data = { id: id, slices: JSON.stringify(chosen) };
	var source = ideClaimSourceConversation();
	if (source) { data.source = source; }
	$.ajax({
		url: '/manager/intelligence/claims/ready/start',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (r && r.ok) {
				ideClaimDetailOpen(id, win);
				ideClaimsNudge(win);
			} else {
				var failed = (r && r.failed) ? r.failed : [];
				var detail = failed.map(function (f) { return (f.id || '') + ': ' + (f.error || ''); }).join('; ');
				status.text(((r && r.error) || ideAgentT('The ready slices could not be started.')) + (detail ? ' — ' + detail : ''));
			}
		},
		error: function () {
			status.text(ideAgentT('The ready slices could not be started.'));
		},
		complete: function () { btn.data('busy', 0).prop('disabled', false); }
	});
}

function ideClaimReadyCancel(win) {
	var box = ideClaimDetailBox(win);
	if (!box.length) { return; }
	box.find('.claim_job_ready').attr('hidden', true).empty();
}

$(document).on('click', '.claim_job_decompose', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimDecompose($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'));
});
$(document).on('click', '.claim_job_prompt_open', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimPromptOpen($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'));
});
$(document).on('click', '.claim_job_prompt_cancel', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimPromptCancel($(this).closest('.wind'));
});
$(document).on('click', '.claim_job_thread_start', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimThreadStart($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'));
});
$(document).on('click', '.claim_job_thread_open', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimThreadOpen($(this).attr('data-conversation'), $(this).attr('data-host'));
});
$(document).on('click', '.claim_job_send_agent', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var box = ideClaimDetailBox(this);
	var panel = box.find('.claim_job_thread_panel');
	var prompt = '';
	if (panel.length && !panel.prop('hidden')) { prompt = panel.find('.claim_job_thread_text').val() || ''; }
	ideClaimSendToAgent($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'), prompt);
});
$(document).on('click', '.claim_job_prompt_agent', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var box = ideClaimDetailBox(this);
	var panel = box.find('.claim_job_thread_panel');
	var prompt = '';
	if (panel.length && !panel.prop('hidden')) { prompt = panel.find('.claim_job_thread_text').val() || ''; }
	if (prompt.trim().length) { ideClaimPromptToAgent($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'), prompt); }
	else { ideClaimPromptToAgent($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind')); }
});
$(document).on('click', '.claim_job_ready_open', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimReadyOpen($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'));
});
$(document).on('click', '.claim_ready_start', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimReadyStart($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'));
});
$(document).on('click', '.claim_ready_cancel', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimReadyCancel($(this).closest('.wind'));
});
$(document).on('click', '.claim_proposal_accept', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimProposalAccept($(this).attr('data-job-id') || ideClaimDetailId, $(this).closest('.wind'));
});
$(document).on('click', '.claim_proposal_cancel', function (e) {
	e.preventDefault();
	e.stopPropagation();
	ideClaimProposalCancel($(this).closest('.wind'));
});

$(document).on('click', '.ide_claim_pill', function (e) {
	e.preventDefault();
	ideClaimsPanelSet($(this).attr('data-claim-pill') || 'claims', $(this).closest('.wind'));
});
$(document).on('click', '.ide_claim_vote', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	if (btn.data('ide_claim_busy')) { return; }
	var id = btn.attr('data-job-id') || '';
	var want = btn.attr('data-vote') || '';
	if (!id || !want) { return; }
	var cur = btn.attr('data-current-vote') || '';
	var vote = cur === want ? 'none' : want;
	btn.data('ide_claim_busy', 1).prop('disabled', true);
	var paint = function (now) {
		var wrap = btn.closest('.claim_progress_actions, .ide_claim_actions');
		wrap.find('.ide_claim_vote').each(function () {
			var b = $(this);
			var dir = b.attr('data-vote') || '';
			var on = (dir === now);
			b.toggleClass('is_up', on && dir === 'up').toggleClass('is_down', on && dir === 'down')
				.attr('data-current-vote', now === 'none' ? '' : now)
				.attr('aria-pressed', on ? 'true' : 'false');
		});
	};
	$.ajax({
		url: '/manager/ide/claims/vote',
		type: 'POST',
		dataType: 'json',
		data: { id: id, vote: vote },
		success: function (r) {
			if (r && r.ok) { paint(r.vote || vote); ideClaimsNudge(btn.closest('.wind')); }
			else { ideAgentNoteError(r, 'could not save the vote'); }
		},
		error: function (xhr) {
			ideAgentNoteError((xhr && xhr.responseJSON) || {}, 'could not save the vote');
		},
		complete: function () {
			btn.data('ide_claim_busy', 0).prop('disabled', false);
		}
	});
});
$(document).on('click', '.ide_claim_trash', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var btn = $(this);
	if (btn.data('ide_claim_busy')) { return; }
	var id = btn.attr('data-job-id') || '';
	if (!id) { return; }
	// Keep the window, not the button: a board poll while the delete is armed or
	// running replaces the pane's HTML, so btn.closest('.wind') would be empty afterward.
	var win = btn.closest('.wind');
	var remove = function () {
		btn.data('ide_claim_busy', 1);
		btn.prop('disabled', true);
		$.ajax({
			url: '/manager/ide/claims/delete',
			type: 'POST',
			dataType: 'json',
			data: { id: id },
			success: function (r) {
				if (r && r.ok) {
					var ids = ($.isArray(r.removed) && r.removed.length) ? r.removed : [id];
					var pane = win.length ? win.find('#ide_claims') : $('#ide_claims');
					$.each(ids, function (_, rid) {
						pane.find('.claim_progress_project[data-project-id="' + rid + '"], .claim_progress_node[data-job-id="' + rid + '"]').remove();
					});
					if (ids.indexOf(ideClaimDetailId) !== -1) { ideClaimDetailClose(win); }
					ideClaimsNudge(win);
				}
				else { ideAgentNoteError(r, 'could not remove the job'); }
			},
			error: function (xhr) {
				ideAgentNoteError((xhr && xhr.responseJSON) || {}, 'could not remove the job');
			},
			complete: function () {
				btn.data('ide_claim_busy', 0).prop('disabled', false);
			}
		});
	};
	if (typeof jawnosArmDelete !== 'function') { remove(); return; }
	jawnosArmDelete(btn, remove);
});

function ideAgentBoot() {
	var root = $('#ide_agent');
	if (!root.length) { return; }
	// The template's own script and the chunk's ready handler can both land on
	// the same freshly drawn pane; doing it twice would replay a thread twice.
	if (root.data('ide_agent_booted')) { return; }
	root.data('ide_agent_booted', 1);
	if (ide_agent_timer) { clearInterval(ide_agent_timer); ide_agent_timer = null; }

	if (!root.data('ide_agent_bound')) {
		root.data('ide_agent_bound', 1);
		// Direct handlers on the pane, so the document-level coding_chat_*
		// handlers do not also fire for this panel (that is what the extra
		// ide_agent_* classes are for).
		root.on('click.ide_agent', '.ide_agent_row', function (e) {
			if ($(e.target).closest('.ide_agent_row_menu, .ide_agent_row_delete, .ide_agent_row_check').length) { return; }
			ideAgentSelect($(this).attr('data-name'), $(this).attr('data-host'));
		});
		root.on('change.ide_agent', '.ide_agent_row_check', function () {
			var box = $(this);
			var key = ideAgentCheckKey(box.attr('data-name'), box.attr('data-host') || 'local');
			if (box.prop('checked')) {
				ide_agent_checked[key] = { name: box.attr('data-name') || '', host: box.attr('data-host') || 'local' };
			}
			else { delete ide_agent_checked[key]; }
			box.closest('.ide_agent_row').toggleClass('checked', !!box.prop('checked'));
			ideAgentSelectionSync();
		});
		root.on('change.ide_agent', '.ide_agent_check_all', function () {
			var on = !!$(this).prop('checked');
			$('#ide_agent .ide_agent_row_check').each(function () {
				var box = $(this);
				box.prop('checked', on);
				var key = ideAgentCheckKey(box.attr('data-name'), box.attr('data-host') || 'local');
				if (on) {
					ide_agent_checked[key] = { name: box.attr('data-name') || '', host: box.attr('data-host') || 'local' };
				}
				else { delete ide_agent_checked[key]; }
				box.closest('.ide_agent_row').toggleClass('checked', on);
			});
			ideAgentSelectionSync();
		});
		root.on('click.ide_agent', '.ide_agent_bulk_archive', function (e) {
			e.preventDefault(); e.stopPropagation(); ideAgentBulkRun('archive', this);
		});
		root.on('click.ide_agent', '.ide_agent_bulk_restore', function (e) {
			e.preventDefault(); e.stopPropagation(); ideAgentBulkRun('restore', this);
		});
		root.on('click.ide_agent', '.ide_agent_bulk_delete', function (e) {
			e.preventDefault(); e.stopPropagation(); ideAgentBulkRun('delete', this);
		});
		root.on('click.ide_agent', '.ide_agent_bulk_clear', function (e) {
			e.preventDefault(); e.stopPropagation(); ideAgentSelectionClear();
		});
		root.on('click.ide_agent', '.ide_agent_row_menu', function (e) {
			e.preventDefault();
			e.stopPropagation();
			var r = $(this);
			var box = this.getBoundingClientRect();
			ideAgentMenuShow(box.left, box.bottom + 2, r.attr('data-name'), r.attr('data-host'), r.closest('.ide_agent_row').attr('data-archived') === '1');
		});
		root.on('contextmenu.ide_agent', '.ide_agent_row', function (e) {
			e.preventDefault();
			e.stopPropagation();
			var r = $(this);
			ideAgentMenuShow(e.clientX || 0, e.clientY || 0, r.attr('data-name'), r.attr('data-host'), r.attr('data-archived') === '1');
		});
		root.on('click.ide_agent', '.ide_agent_row_delete', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentDelete($(this).attr('data-name'), $(this).attr('data-host'));
		});
		root.on('click.ide_agent', '.ide_agent_more_button', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ide_agent_rail_limit += ide_agent_rail_step;
			ideAgentRefresh();
		});
		root.on('click.ide_agent', '.ide_agent_trash', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentTrashToggle();
		});
		root.on('click.ide_agent', '.ide_agent_empty_open', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentSidebarSet(true);
		});
		root.on('change.ide_agent', '.ide_agent_model', function () { ideAgentModelChanged(); });
		root.on('change.ide_agent', '.ide_agent_think', function () { ideAgentThinkChanged(); });
		root.on('change.ide_agent', '.ide_agent_think_level', function () { ideAgentLevelChanged(); });
		root.on('change.ide_agent', '.ide_agent_folder', function () { ideAgentFolderChanged(); });
		root.on('keydown.ide_agent', '.ide_agent_folder', function (e) {
			if (e.key === 'Enter') { e.preventDefault(); ideAgentFolderChanged(); }
		});
		root.on('click.ide_agent', '.ide_agent_config_toggle', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentConfigToggle();
		});
		root.on('click.ide_agent', '.ide_agent_project_add_toggle', function (e) {
			e.preventDefault();
			e.stopPropagation();
			var form = ideAgentPanel().find('.ide_agent_project_add_form');
			var open = form.css('display') === 'none';
			form.css('display', open ? 'block' : 'none');
			$(this).attr('aria-expanded', open ? 'true' : 'false');
		});
		root.on('click.ide_agent', '.ide_agent_project_add', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentProjectAdd({});
		});
		root.on('click.ide_agent', '.ide_agent_project_create_yes', function (e) {
			e.preventDefault();
			e.stopPropagation();
			var form = ideAgentPanel().find('.ide_agent_project_add_form');
			ideAgentProjectAdd({
				create: '1',
				cloudsync: form.find('.ide_agent_project_create_cloudsync').prop('checked') ? '1' : '0'
			});
		});
		root.on('click.ide_agent', '.ide_agent_project_create_no', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentPanel().find('.ide_agent_project_create_prompt').css('display', 'none');
		});
		root.on('click.ide_agent', '.ide_agent_new', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentNew();
		});
		root.on('click.ide_agent', '.ide_agent_send', function (e) {
			e.preventDefault();
			e.stopPropagation();
			// Send steers a live run; codingChatRunning puts the word on the button
			var p = ideAgentPanel();
			if (p.data('coding_running') && typeof codingChatSendOrSteer === 'function') {
				codingChatSendOrSteer(p);
				return;
			}
			ideAgentSend();
		});
		root.on('click.ide_agent', '.ide_agent_stop', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentStop();
		});
		root.on('click.ide_agent', '.ide_agent_forget', function (e) {
			e.preventDefault();
			e.stopPropagation();
			ideAgentForget();
		});
		root.on('keydown.ide_agent', '.ide_agent_input', function (e) {
			if (e.key === 'Enter' && !e.shiftKey) {
				e.preventDefault();
				e.stopPropagation();
				// Enter steers a live run, and asks a new one when nothing is going
				var p = ideAgentPanel();
				if (p.data('coding_running') && typeof codingChatSendOrSteer === 'function') {
					codingChatSendOrSteer(p);
					return;
				}
				ideAgentSend();
			}
		});
		// A conversation that has no rail row yet gets one the moment a prompt
		// is typed into its composer, not only when it is sent: a reload then
		// finds the thread (and its draft) instead of losing both.
		root.on('input.ide_agent', '.coding_chat_input', function () {
			var panel = ideAgentPanel();
			if (!panel.length) { return; }
			var conversation = panel.attr('conversation') || '';
			if (!conversation) { return; }
			var known = $('#ide_agent .ide_agent_row').filter(function () {
				return ($(this).attr('data-name') || '') === conversation;
			}).length;
			if (known) {
				panel.removeData('ide_agent_registering');
				return;
			}
			if (panel.data('ide_agent_registering')) { return; }
			panel.data('ide_agent_registering', 1);
			ideAgentRegister(conversation, panel.data('coding_host') || 'local');
		});
	}

	ideAgentSidebarInit();
	ideAgentRefresh();
	// The catalogue is read once per boot: the picker opens far more often than a
	// provider adds a model. A failure leaves the picker with the conversation's
	// own model, which is still usable.
	$.get('/manager/agents/models', function (r) {
		ideAgentModelsShow((r && r.models) || [], r || {});
	}).fail(function () { ideAgentModelsShow([], {}); });
	var selected = ideAgentStored();
	if (selected && selected.name) { ideAgentSelect(selected.name, selected.host || 'local'); }
	else { ideAgentEmptyShow(); }

	ide_agent_timer = setInterval(function () {
		if (!$('#ide_agent').length) {
			clearInterval(ide_agent_timer);
			ide_agent_timer = null;
			return;
		}
		if (document.hidden) { return; }
		ideAgentRefresh();
	}, 5000);
}

$(document).on('click', function (e) {
	if (ide_agent_menu && !$(e.target).closest('.ide_agent_menu').length) { ideAgentMenuClose(); }
});
$(document).on('keydown', function (e) {
	if (e.key === 'Escape' && ide_agent_menu) { ideAgentMenuClose(); }
});
$(window).on('resize', function () {
	if (ide_agent_menu) { ideAgentMenuClose(); }
	if (ide_claim_menu) { ideClaimMenuClose(); }
	ideAgentDefaultsClose();
});

$(document).on('click', function (e) {
	if (ide_claim_menu && !$(e.target).closest('.ide_claim_menu').length && !$(e.target).closest('.ide_claim_submenu').length) { ideClaimMenuClose(); }
});
$(document).on('contextmenu', function (e) {
	if (ide_claim_menu && !$(e.target).closest(ide_claim_menu_sel).length && !$(e.target).closest('.ide_claim_menu').length && !$(e.target).closest('.ide_claim_submenu').length) { ideClaimMenuClose(); }
});
$(document).on('keydown', function (e) {
	if (e.key === 'Escape' && ide_claim_menu) { ideClaimMenuClose(); }
});

$(document).on('click', '.ide_mode_button', function (e) {
	e.preventDefault();
	ideAgentModeSet($(this).attr('data-mode'), $(this).closest('.wind'));
});

// The machine picker lives on the IDE toolbar, so it is present on every pill
// (Files, Agent, Claims and Land) and outside #ide_agent's direct handlers.
$(document).on('change.ide_agent', '.ide_agent_host_pick', function () {
	var host = $(this).val() || 'local';
	$(this).data('ide_agent_host_chosen', 1);
	try { localStorage.setItem('ide_host_chosen', host); } catch (e) {}
	$('.ide_agent_host_pick').val(host).data('ide_agent_host_chosen', 1);
	var panel = ideAgentPanel();
	if (panel.length) { panel.data('coding_host', host); }
	$('.coding_chat').each(function () { $(this).data('coding_host', host); });
	if (ide_agent_selected && ide_agent_selected.name) {
		ideAgentRemember({ name: ide_agent_selected.name, host: host });
	}
	$('#ide .ide_agent_host_indicator').attr('data-host', host);
	// The host this conversation runs on is a choice of its own, saved at once
	// rather than only when the next task is sent; in the other pills there may
	// be no conversation yet, and ideAgentConfigSave returns quietly then.
	ideAgentConfigSave({ host: host });
});

// Open the IDE's Agent mode at one coding conversation - the tap target of a
// coding agent's question notice. The IDE window may still be switching mode
// and the panel is redrawn by that switch, so after the switch the panel is
// waited for and the conversation is selected once it is there. Returns 1 once
// the open was started (or done), 0 when this chunk cannot open it yet.
function ideAgentOpenConversation(name) {
	name = String(name || '').replace(/[^A-Za-z0-9_.-]/g, '');
	if (!name) { return 0; }
	var pick = function () {
		var panel = ideAgentPanel();
		if (!panel.length) { return 0; }
		var known = $('#ide_agent .ide_agent_row').filter(function () {
			return ($(this).attr('data-name') || '') === name;
		}).first();
		var host = known.length ? (known.attr('data-host') || 'local') : 'local';
		ideAgentSelect(name, host, '');
		return 1;
	};
	if (ideAgentMode() === 'agent' && ideAgentPanel().length) { pick(); return 1; }
	if (typeof ideAgentModeSet === 'function') {
		ideAgentModeSet('agent');
		var tries = 0;
		var timer = setInterval(function () {
			tries += 1;
			if (pick() || tries > 80) { clearInterval(timer); }
		}, 100);
		return 1;
	}
	return 0;
}

// A notice that names a conversation (`jawnos:open_conversation` from the
// shell's notice card or the `/manager?app=ide&conversation=` deep link) opens
// it here once this chunk has loaded: a `msg-` conversation opens the Message
// modal's chat on that conversation, any other name a coding thread in Agent
// mode.
$(document).on('jawnos:open_conversation', function (e, conversation, app) {
	conversation = String(conversation || '').replace(/[^A-Za-z0-9_.-]/g, '');
	if (!conversation) { return 0; }
	if (/^msg-/.test(conversation)) {
		return typeof ideClaimMessageNotice === 'function' && ideClaimMessageNotice(conversation) ? 1 : 0;
	}
	return typeof ideAgentOpenConversation === 'function' && ideAgentOpenConversation(conversation) ? 1 : 0;
});

// The chunk usually arrives before the IDE window, whose own script boots the
// pane; this covers a window already on the page when the chunk loads.
$(function () {
	if ($('#ide_agent').length) { ideAgentBoot(); }
	if ($('.ide_agent_host_pick').length) { ideHostPickBoot(); }
});

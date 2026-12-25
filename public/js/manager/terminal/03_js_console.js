/* JawnOS Terminal JS console (A4.10.3) ----------------------------------------
   The JS console view evaluates a line in the page's own JS runtime. Under
   jawn-web a first-party jawnjs page installs __jawn_console_eval: it returns
   JSON with the inspected value, console lines and located errors, continues
   an incomplete line (`incomplete: true`) and keeps globals between lines.
   Every other engine falls back to a plain page eval. */

var terminalJsConsoleHistory = {};

function terminalJsConsoleState(view) {
	if (!view) { return null; }
	if (!terminalJsConsoleHistory[view.id]) {
		terminalJsConsoleHistory[view.id] = { history: [], index: 0, continuing: false };
	}
	return terminalJsConsoleHistory[view.id];
}

function terminalJsConsoleFormat(value) {
	if (value === undefined) { return 'undefined'; }
	if (value === null) { return 'null'; }
	if (typeof value === 'string') { return JSON.stringify(value); }
	if (typeof value === 'number' || typeof value === 'boolean') { return String(value); }
	try { return JSON.stringify(value); } catch (e) { return String(value); }
}

function terminalJsConsoleFallback(line) {
	try {
		var value = (0, eval)(line);
		return { ok: true, incomplete: false, value: terminalJsConsoleFormat(value), console: [], dropped: 0, error: null };
	}
	catch (e) {
		return { ok: false, incomplete: false, value: null, console: [], dropped: 0,
			error: { name: (e && e.name) || 'Error', message: String((e && e.message) || e) } };
	}
}

function terminalJsConsoleEval(line) {
	if (typeof window.__jawn_console_eval === 'function') {
		try {
			return JSON.parse(String(window.__jawn_console_eval(line)));
		}
		catch (e) {
			return { ok: false, incomplete: false, value: null, console: [], dropped: 0,
				error: { name: 'Error', message: 'console host failed: ' + String((e && e.message) || e) } };
		}
	}
	return terminalJsConsoleFallback(line);
}

function terminalJsConsoleError(error) {
	if (!error) { return ''; }
	var name = error.name || 'Error';
	var text = (name === 'Error' ? '' : name + ': ') + (error.message || '');
	if (error.line != null) {
		text += ' (line ' + error.line + (error.column != null ? ', column ' + error.column : '') + ')';
	}
	return text;
}

function terminalJsConsoleAppend(box, kind, text, prompt) {
	if (!box) { return; }
	var empty = box.querySelector('.terminal_empty');
	if (empty) { empty.parentNode.removeChild(empty); }
	var atBottom = terminalNearBottom(box);
	var cls = 'terminal_entry ' + (kind === 'error' ? 'terminal_entry_error' : (kind === 'log' ? 'terminal_entry_log' : 'terminal_entry_command'));
	var html = '<div class="' + cls + '">'
		+ (prompt ? '<div class="terminal_entry_head"><span class="terminal_entry_prompt">' + terminalEscape(prompt) + '</span></div>' : '')
		+ (text != null && text !== '' ? '<div class="terminal_entry_msg">' + terminalEscape(text) + '</div>' : '')
		+ '</div>';
	box.insertAdjacentHTML('beforeend', html);
	if (atBottom) { box.scrollTop = box.scrollHeight; }
}

function terminalJsConsoleSubmit(view, line) {
	if (!view) { return; }
	terminalUse(view);
	var state = terminalJsConsoleState(view);
	var box = terminalEl('.terminal_js_output');
	var prompt = terminalEl('.terminal_js_prompt');
	var input = terminalEl('.terminal_js_input');
	var shownPrompt = prompt ? (prompt.textContent || 'js>') : 'js>';
	terminalJsConsoleAppend(box, 'command', line, shownPrompt);
	var result = terminalJsConsoleEval(line);
	if (result) {
		var lines = result.console || [];
		for (var i = 0; i < lines.length; i++) {
			var entry = lines[i] || {};
			var prefix = entry.level === 'log' ? '' : '[' + (entry.level || 'log') + '] ';
			terminalJsConsoleAppend(box, entry.level === 'error' ? 'error' : 'log', prefix + (entry.text || ''), '');
		}
		if (result.dropped) {
			terminalJsConsoleAppend(box, 'log', '[' + result.dropped + ' console line(s) dropped]', '');
		}
	}
	state.continuing = !!(result && result.incomplete);
	if (input) {
		input.setAttribute('placeholder', state.continuing
			? (typeof jawnosT === 'function' ? jawnosT('Continue the statement and press Enter') : 'Continue the statement and press Enter')
			: (typeof jawnosT === 'function' ? jawnosT('Type JavaScript and press Enter') : 'Type JavaScript and press Enter'));
	}
	if (result && result.incomplete) {
		terminalJsConsoleAppend(box, 'log', '...', '');
	}
	else if (result && result.error) {
		terminalJsConsoleAppend(box, 'error', 'Uncaught ' + terminalJsConsoleError(result.error), '');
	}
	else if (result && result.value != null) {
		terminalJsConsoleAppend(box, 'log', result.value, '');
	}
	terminalScrollList('.terminal_js_output');
}

function terminalJsConsoleReset(view) {
	var state = terminalJsConsoleState(view);
	state.continuing = false;
	state.history = [];
	state.index = 0;
	if (typeof window.__jawn_console_reset === 'function') {
		try { window.__jawn_console_reset(); } catch (e) {}
	}
}

$(document).on('keydown', '.terminal_js_input', function (e) {
	var view = terminalViewFrom(this);
	if (!view) { return; }
	terminalUse(view);
	var state = terminalJsConsoleState(view);
	if (e.key === 'Enter') {
		e.preventDefault();
		var line = $(this).val();
		$(this).val('');
		if (!state.continuing && !line) { return; }
		if (line) {
			state.history.push(line);
			state.index = state.history.length;
		}
		terminalJsConsoleSubmit(view, line);
	}
	else if (e.key === 'ArrowUp') {
		if (!state.history.length) { return; }
		e.preventDefault();
		state.index = Math.max(0, state.index - 1);
		$(this).val(state.history[state.index] || '');
	}
	else if (e.key === 'ArrowDown') {
		if (!state.history.length) { return; }
		e.preventDefault();
		state.index = Math.min(state.history.length, state.index + 1);
		$(this).val(state.history[state.index] || '');
	}
});

$(document).on('click', '.terminal_js_clear', function () {
	var view = terminalViewFrom(this);
	if (!view) { return; }
	terminalUse(view);
	var box = terminalEl('.terminal_js_output');
	if (box) {
		box.innerHTML = '<div class="terminal_empty">'
			+ terminalEscape(typeof jawnosT === 'function' ? jawnosT('Nothing has been evaluated.') : 'Nothing has been evaluated.')
			+ '</div>';
	}
	terminalJsConsoleReset(view);
	$(terminalEl('.terminal_js_input')).trigger('focus');
});

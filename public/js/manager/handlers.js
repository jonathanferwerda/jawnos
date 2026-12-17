/*
 * The markup's own actions live here, not in an on* attribute.
 *
 * A template carries the server-rendered values in data-jw-* attributes and
 * names the action once; this core script listens on document and calls the
 * same function the inline attribute used to call, with the same arguments.
 * A click is delegated because it bubbles; load/error do not bubble, so the
 * one error handler (a <track> that clears itself) is caught in the capture
 * phase instead. Keeping the calls here is what lets the later CSP drop
 * script-src 'unsafe-inline' without a page losing a button.
 */
(function () {
	'use strict';

	if (window.jawnosHandlersBound) { return; }
	window.jawnosHandlersBound = true;

	function actionNode(e, attribute) {
		var node = e.target;
		if (node && node.nodeType !== 1) { node = node.parentElement; }
		return (node && node.closest) ? node.closest('[' + attribute + ']') : null;
	}

	// Top-level bundle functions are window properties; a page that does not
	// load the app's script (the public store) simply finds no function.
	function call(name, args) {
		if (typeof window[name] === 'function') {
			return window[name].apply(window, args || []);
		}
	}

	function attr(node, name) {
		return node.hasAttribute(name) ? node.getAttribute(name) : '';
	}

	function removeMatching(selector, name, value) {
		var found = document.querySelectorAll(selector);
		for (var i = found.length - 1; i >= 0; i--) {
			if (found[i].getAttribute(name) === value && found[i].parentNode) {
				found[i].parentNode.removeChild(found[i]);
			}
		}
	}

	function byWindow(timestamp) {
		return document.getElementById('window_' + timestamp);
	}

	function setDisplay(el, display) {
		if (el) { el.style.display = display; }
	}

	function appointmentGrabberArgs(node) {
		var args = [attr(node, 'data-jw-app')];
		args.push(node.hasAttribute('data-jw-timestamp') ? attr(node, 'data-jw-timestamp') : undefined);
		if (node.hasAttribute('data-jw-source')) { args.push(attr(node, 'data-jw-source')); }
		return args;
	}

	function clickAction(node, e) {
		var action = node.getAttribute('data-jw-action');
		var app = attr(node, 'data-jw-app');
		var uuid = attr(node, 'data-jw-uuid');
		var window_id = attr(node, 'data-jw-window');
		var box;
		switch (action) {
		case 'appointment-grabber':
			call('appointmentGrabber', appointmentGrabberArgs(node));
			break;
		case 'configuration-reloader':
			call('configurationReloader', [app]);
			break;
		case 'setting-setter':
			call('settingSetter', [settingFrom(node)]);
			if (node.getAttribute('data-jw-then') === 'mail-maker') {
				setTimeout(function () { call('mailMaker'); }, 50);
			}
			break;
		case 'setting-deleter':
			call('settingDeleter', [{ app: app, setting: attr(node, 'data-jw-setting') }]);
			if (node.getAttribute('data-jw-remove') === 'main-image-config') {
				removeMatching('.main_image_config', 'app', app);
			}
			break;
		case 'studio-init':
			var data = {};
			if (node.hasAttribute('data-jw-last-song')) { data.last_song = attr(node, 'data-jw-last-song'); }
			call('studioInit', [data]);
			break;
		case 'misc-range':
			call('jawnosMiscRangeInput', [node]);
			break;
		case 'misc-colour':
			call('jawnosMiscColourInput', [node]);
			break;
		case 'internet-tab':
			call('internetTab', [attr(node, 'data-jw-tab'), node]);
			break;
		case 'internet-go':
			call('internetGo', [node]);
			break;
		case 'internet-open-web':
			call('internetOpenWeb', [node]);
			break;
		case 'internet-open-saved':
			call('internetOpenSaved', [node, attr(node, 'data-jw-mode')]);
			break;
		case 'folders-command-confirm':
			call('foldersCommandConfirm', [uuid]);
			break;
		case 'dialog-remove':
			removeMatching('[uuid]', 'uuid', uuid);
			break;
		case 'relational-tree-close':
			var matcher = document.getElementById('relational_matcher');
			var tree = document.getElementById('relational_tree_container');
			if (matcher) { matcher.style.display = ''; }
			if (tree) { tree.style.display = 'none'; }
			break;
		case 'file-information-close':
			var info = document.getElementById('file_information_' + uuid);
			if (info && info.parentNode) { info.parentNode.removeChild(info); }
			break;
		case 'window-minify':
			setDisplay(byWindow(window_id), 'none');
			setDisplay(document.getElementById('little_window_' + window_id), '');
			break;
		case 'window-maxify':
			box = byWindow(window_id);
			if (box) {
				box.style.position = 'fixed';
				box.style.height = '100%';
				box.style.width = '100%';
			}
			break;
		case 'window-close':
			var win = byWindow(window_id);
			var little = document.getElementById('little_window_' + window_id);
			if (win && win.parentNode) { win.parentNode.removeChild(win); }
			if (little && little.parentNode) { little.parentNode.removeChild(little); }
			break;
		case 'window-restore':
			setDisplay(byWindow(window_id), '');
			setDisplay(document.getElementById('little_window_' + window_id), 'none');
			break;
		case 'select-text':
			if (node.select) { node.select(); }
			break;
		case 'advertise-now':
			advertiseNow(node);
			break;
		case 'websocket-stop':
			call('websocketStop', [app]);
			break;
		case 'admin-console':
			if (window.jawnosAdminConsole) { window.jawnosAdminConsole(); }
			break;
		case 'jawn-admin-open':
			if (window.JawnAdmin && window.JawnAdmin.open) { window.JawnAdmin.open(); }
			break;
		case 'archive-toggle':
			var archive = document.getElementById('archive_restore_results');
			if (archive) {
				archive.style.display = (window.getComputedStyle(archive).display === 'none') ? '' : 'none';
			}
			break;
		case 'padlock-key':
			window.location.href = '/manager/security/padlock_key';
			break;
		case 'window-restorer':
			// A taskbar or start-menu icon opens (or toggles) the app's window.
			call('windowRestorer', [window_id, app]);
			break;
		case 'window-menu':
			// The title-bar icon opens the window's quiet controls; it needs the
			// press itself to stop the drag and the second-press toggle. The
			// function decides and calls preventDefault/stopPropagation.
			call('jawnosWindowMenuOpen', [node, e]);
			break;
		}
	}

	function settingFrom(node) {
		var setter = {
			app: attr(node, 'data-jw-app'),
			setting: attr(node, 'data-jw-setting'),
			value: node.hasAttribute('data-jw-value-from') ? node.value : attr(node, 'data-jw-value')
		};
		if (node.hasAttribute('data-jw-device')) { setter.device = attr(node, 'data-jw-device'); }
		if (node.hasAttribute('data-jw-subsetting')) { setter.subsetting = attr(node, 'data-jw-subsetting'); }
		return setter;
	}

	function advertiseNow(button) {
		button.disabled = true;
		fetch('/manager/crew/advertise', { method: 'POST' })
			.then(function (r) { return r.json(); })
			.then(function () {
				if (typeof utilityControllerReloader === 'function') { utilityControllerReloader(); }
				else { location.reload(); }
			})
			.catch(function () { button.disabled = false; });
	}

	document.addEventListener('click', function (e) {
		var node = actionNode(e, 'data-jw-action');
		if (node) { clickAction(node, e); }
	});

	document.addEventListener('change', function (e) {
		var node = actionNode(e, 'data-jw-change');
		if (!node) { return; }
		var action = node.getAttribute('data-jw-change');
		if (action === 'appointment-grabber') { call('appointmentGrabber', appointmentGrabberArgs(node)); }
		else if (action === 'configuration-reloader') { call('configurationReloader', [attr(node, 'data-jw-app')]); }
		else if (action === 'setting-setter') { call('settingSetter', [settingFrom(node)]); }
	});

	document.addEventListener('input', function (e) {
		var node = actionNode(e, 'data-jw-input');
		if (!node) { return; }
		var action = node.getAttribute('data-jw-input');
		if (action === 'misc-range') { call('jawnosMiscRangeInput', [node]); }
		else if (action === 'misc-colour') { call('jawnosMiscColourInput', [node]); }
	});

	document.addEventListener('keydown', function (e) {
		var node = actionNode(e, 'data-jw-keydown');
		if (!node || e.key !== 'Enter') { return; }
		var action = node.getAttribute('data-jw-keydown');
		if (action === 'remote-command') { call('jawnosRemoteCommand'); }
		else if (action === 'internet-go') { call('internetGo', [node]); }
	});

	// A resource error does not bubble; capture reaches it wherever the window
	// markup was inserted. The track clears its own handler after the first one.
	document.addEventListener('error', function (e) {
		var node = e.target;
		if (node && node.nodeType === 1 && node.hasAttribute && node.hasAttribute('data-jw-error-once')) {
			node.onerror = null;
			node.removeAttribute('data-jw-error-once');
		}
	}, true);
})();

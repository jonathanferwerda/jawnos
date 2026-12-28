// Model pickers: a native <select> becomes a button that opens a panel of
// providers, each an accordion section listing its models. A provider can hold
// many models (Alibaba alone has a long list), so the panel opens on the current
// model's provider and the rest stay folded. The select is the source of truth:
// choosing a row sets its value and fires `change`, so every existing saver and
// every Test button keeps working. Enhancement is progressive - without this
// script the select is an ordinary dropdown.
//
// Every model row carries a star that toggles it into the house-wide favourites
// list, and the panel draws that Favourites section first, above the providers.
// The same list is drawn under Configure -> Plat -> AI -> Provider access; the
// setting rides the `all` row so every machine sees the same stars.
( function () {
	var OPEN = null;
	var SELECTOR = 'select.jawnos_model_select, select.marker_ai_model, select.ide_agent_model, select.ide_agent_defaults_model';
	var STORAGE_KEY = 'jawnos_model_favourites';
	var FAVOURITE_SETTING = 'ai_model_favourites';
	var knownLabels = {};

	function t(text) {
		return (typeof window.jawnosT === 'function') ? window.jawnosT(text) : text;
	}

	function textOf(node) {
		return node ? (node.textContent || node.text || '').replace(/\s+/g, ' ').trim() : '';
	}

	function cleanFavourites(raw) {
		var out = [];
		var seen = {};
		if (typeof raw === 'string') {
			try { raw = JSON.parse(raw); } catch (e) { raw = []; }
		}
		if (!raw || typeof raw.length !== 'number') { return out; }
		for (var i = 0; i < raw.length; i++) {
			var value = (raw[i] == null) ? '' : String(raw[i]).replace(/^\s+|\s+$/g, '');
			if (!value || seen[value]) { continue; }
			seen[value] = 1;
			out.push(value);
		}
		return out;
	}

	function loadFavourites() {
		var raw = null;
		if (Array.isArray(window.jawnos_model_favourites)) {
			raw = window.jawnos_model_favourites;
		}
		else {
			try { raw = localStorage.getItem(STORAGE_KEY); } catch (e) { raw = null; }
		}
		var list = cleanFavourites(raw);
		window.jawnos_model_favourites = list;
		return list;
	}

	var favourites = loadFavourites();

	function favouriteHas(value) {
		return favourites.indexOf(value) >= 0;
	}

	function rememberLabel(value, label) {
		if (!value || !label) { return; }
		knownLabels[value] = label;
	}

	function rememberLabelsFromDom() {
		var rows = document.querySelectorAll ? document.querySelectorAll('#ai_fav_list .ai_fav_row') : [];
		for (var i = 0; i < rows.length; i++) {
			rememberLabel(rows[i].getAttribute('data-model') || '', rows[i].getAttribute('data-label') || textOf(rows[i].querySelector('.ai_fav_name')));
		}
	}

	function persistFavourites() {
		window.jawnos_model_favourites = favourites.slice();
		try { localStorage.setItem(STORAGE_KEY, JSON.stringify(favourites)); } catch (e) {}
		var payload = {
			app: 'mail',
			setting: FAVOURITE_SETTING,
			value: JSON.stringify(favourites),
			device: 'all',
			timestamp: Date.now()
		};
		var jq = window.jQuery || window.$;
		if (jq && typeof jq.post === 'function') {
			jq.post('/manager/setting_setter', payload);
		}
		else if (window.fetch) {
			var body = [];
			for (var k in payload) {
				if (Object.prototype.hasOwnProperty.call(payload, k)) {
					body.push(encodeURIComponent(k) + '=' + encodeURIComponent(payload[k]));
				}
			}
			window.fetch('/manager/setting_setter', {
				method: 'POST',
				headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
				body: body.join('&')
			});
		}
	}

	function updateFavouritesCard() {
		var list = document.getElementById('ai_fav_list');
		var card = document.getElementById('ai_favourites_card');
		if (!list) { return; }
		var oldLabels = {};
		var rows = list.querySelectorAll('.ai_fav_row');
		for (var i = 0; i < rows.length; i++) {
			var key = rows[i].getAttribute('data-model') || '';
			var label = rows[i].getAttribute('data-label') || textOf(rows[i].querySelector('.ai_fav_name'));
			if (key) { oldLabels[key] = label; rememberLabel(key, label); }
		}
		while (list.firstChild) { list.removeChild(list.firstChild); }
		for (var j = 0; j < favourites.length; j++) {
			var value = favourites[j];
			var row = document.createElement('div');
			row.className = 'ai_fav_row';
			row.setAttribute('data-model', value);
			var rowLabel = knownLabels[value] || oldLabels[value] || value;
			row.setAttribute('data-label', rowLabel);
			var name = document.createElement('span');
			name.className = 'ai_fav_name';
			name.textContent = rowLabel;
			var remove = document.createElement('button');
			remove.type = 'button';
			remove.className = 'button ai_fav_remove';
			remove.setAttribute('data-model', value);
			remove.title = t('Remove from favourites');
			remove.textContent = t('Remove');
			row.appendChild(name);
			row.appendChild(remove);
			list.appendChild(row);
		}
		if (card) {
			card.style.display = favourites.length ? '' : 'none';
			var empty = card.querySelector('.ai_fav_empty');
			if (empty) { empty.style.display = favourites.length ? 'none' : ''; }
		}
	}

	function setFavourite(value, on) {
		value = (value == null) ? '' : String(value);
		if (!value) { return; }
		var at = favourites.indexOf(value);
		if (on && at < 0) { favourites.push(value); }
		if (!on && at >= 0) { favourites.splice(at, 1); }
		persistFavourites();
		updateFavouritesCard();
	}

	function refreshOpenPanel() {
		if (!OPEN) { return; }
		var select = OPEN.select;
		var button = OPEN.button;
		if (!select || !button) { return; }
		open(select, button);
	}

	function labelOf(select) {
		var option = select.options[select.selectedIndex];
		return textOf(option) || select.getAttribute('data-empty-label') || 'Choose a model';
	}

	function sync(select, button) {
		if (!select || !button) { return; }
		var label = labelOf(select);
		var labelNode = button.querySelector('.model_picker_label');
		if (labelNode) { labelNode.textContent = label; }
		button.title = label;
	}

	function close() {
		if (!OPEN) { return; }
		var open = OPEN;
		OPEN = null;
		open.panel.remove();
		open.button.setAttribute('aria-expanded', 'false');
	}

	function place() {
		if (!OPEN) { return; }
		var panel = OPEN.panel;
		var button = OPEN.button;
		if (!document.documentElement.contains(button)) { close(); return; }
		var r = button.getBoundingClientRect();
		var vw = document.documentElement.clientWidth || window.innerWidth;
		var vh = document.documentElement.clientHeight || window.innerHeight;
		var margin = 8;
		var width = Math.min(Math.max(r.width, 280), vw - margin * 2);
		panel.style.width = width + 'px';
		panel.style.left = Math.max(margin, Math.min(r.left, vw - width - margin)) + 'px';
		panel.style.maxHeight = Math.max(180, Math.min(460, vh - margin * 2)) + 'px';
		var ph = panel.getBoundingClientRect().height;
		var below = r.bottom + 4;
		var above = r.top - 4 - ph;
		if (below + ph <= vh - margin) { panel.style.top = below + 'px'; }
		else if (above >= margin) { panel.style.top = above + 'px'; }
		else { panel.style.top = Math.max(margin, Math.min(below, vh - ph - margin)) + 'px'; }
	}

	// A select may name a shared catalogue instead of carrying every model
	// itself. The Pen sidebar draws one hidden list for the room editor's
	// model pickers (the room model and every character/custom row), so a
	// window does not embed the whole catalogue once per select. Finding it
	// beside the select keeps two windows' catalogues apart.
	function catalogueFor(select) {
		if (!select || !select.getAttribute || !select.getAttribute('data-model-catalogue')) { return null; }
		var root = (select.closest && (select.closest('#mail_sidebar') || select.closest('.wind'))) || document;
		return root.querySelector ? root.querySelector('select.pen_model_catalogue') : null;
	}

	function catalogueHasValue(catalogue, value) {
		if (!catalogue) { return false; }
		var options = catalogue.querySelectorAll('option');
		for (var i = 0; i < options.length; i++) {
			if (options[i].value === value) { return true; }
		}
		return false;
	}

	// Put a value on a select whose options come from the shared catalogue: the
	// native select must hold the chosen option, or `.value` (and every saver
	// reading it) silently falls back to ''. The same call is what the Pen
	// header's "model for every character" uses on each row.
	function setSelectValue(select, value, label) {
		if (!select) { return null; }
		if (value === '') { select.value = ''; return null; }
		var current = null;
		for (var i = 0; i < select.options.length; i++) {
			if (select.options[i].getAttribute('data-model-current') !== null) { current = select.options[i]; break; }
		}
		if (!current) {
			for (var j = 0; j < select.options.length; j++) {
				if (select.options[j].value === value) { select.value = value; return select.options[j]; }
			}
			current = document.createElement('option');
			current.setAttribute('data-model-current', '1');
			select.appendChild(current);
		}
		current.value = value;
		current.textContent = (label == null || label === '') ? value : label;
		select.value = value;
		return current;
	}

	// The select's options, in provider sections. A loose option (one the server
	// did not put in an optgroup: "none", "Default model", a kept model) leads as
	// its own section so it is never lost. A catalogue-backed select leads with
	// its own empty/current options and takes the providers from the catalogue.
	function sectionsOf(select) {
		var catalogue = catalogueFor(select);
		var loose = [];
		var sections = [];
		var source = catalogue || select;
		Array.prototype.forEach.call(source.children, function (node) {
			if (node.tagName === 'OPTGROUP') {
				sections.push({ label: node.label || 'Models', options: Array.prototype.slice.call(node.querySelectorAll('option')) });
			}
			else if (node.tagName === 'OPTION' && !catalogue) {
				loose.push(node);
			}
		});
		if (catalogue) {
			// The select carries the empty choice and, when set, its current
			// model. The empty choice leads; a current model the catalogue does
			// not list stays selectable in the same section.
			Array.prototype.forEach.call(select.children, function (node) {
				if (node.tagName !== 'OPTION') { return; }
				if (node.getAttribute('data-model-current') === null) { loose.push(node); }
			});
			var current = select.options[select.selectedIndex];
			if (current && current.getAttribute('data-model-current') !== null
				&& !catalogueHasValue(catalogue, current.value)) {
				loose.push(current);
			}
		}
		if (loose.length) {
			sections.unshift({ label: select.getAttribute('data-loose-label') || 'General', options: loose });
		}
		return sections;
	}

	function choose(select, button, option) {
		var changed = select.value !== option.value;
		setSelectValue(select, option.value, textOf(option));
		if (changed) {
			select.dispatchEvent(new Event('change', { bubbles: true }));
		}
		sync(select, button);
		close();
		button.focus();
	}

	function open(select, button) {
		close();
		sync(select, button);
		var panel = document.createElement('div');
		panel.className = 'model_picker_panel';
		panel.setAttribute('role', 'listbox');
		var current = select.value;
		var opened = false;
		var sections = sectionsOf(select);
		var optionByValue = {};
		var optionLabels = {};
		sections.forEach(function (section) {
			section.options.forEach(function (option) {
				if (!option.value) { return; }
				if (!optionByValue[option.value]) { optionByValue[option.value] = option; }
				optionLabels[option.value] = textOf(option) || option.value;
				rememberLabel(option.value, optionLabels[option.value]);
			});
		});
		var displaySections = [];
		if (favourites.length) {
			var favOptions = [];
			var favSeen = {};
			favourites.forEach(function (value) {
				if (favSeen[value] || !optionByValue[value]) { return; }
				favSeen[value] = 1;
				favOptions.push(optionByValue[value]);
			});
			if (favOptions.length) {
				displaySections.push({ label: t('Favourites'), options: favOptions, favourites: true });
			}
		}
		displaySections = displaySections.concat(sections);
		displaySections.forEach(function (section) {
			if (!section.options.length) { return; }
			var group = document.createElement('div');
			group.className = 'model_picker_group' + (section.favourites ? ' favourites' : '');
			var head = document.createElement('button');
			head.type = 'button';
			head.className = 'model_picker_group_head';
			head.setAttribute('aria-expanded', 'false');
			var caret = document.createElement('span');
			caret.className = 'model_picker_caret';
			caret.textContent = '\u25b8';
			var headLabel = document.createElement('span');
			headLabel.className = 'model_picker_group_label';
			headLabel.textContent = section.label;
			var count = document.createElement('span');
			count.className = 'model_picker_group_count';
			count.textContent = String(section.options.length);
			head.appendChild(caret);
			head.appendChild(headLabel);
			head.appendChild(count);
			var body = document.createElement('div');
			body.className = 'model_picker_group_body';
			var hasCurrent = false;
			section.options.forEach(function (option) {
				var row = document.createElement('div');
				row.className = 'model_picker_row';
				var item = document.createElement('button');
				item.type = 'button';
				item.className = 'model_picker_item';
				item.setAttribute('role', 'option');
				if (option.disabled) {
					item.disabled = true;
					item.classList.add('disabled');
				}
				if (option.value === current) {
					item.classList.add('selected');
					item.setAttribute('aria-selected', 'true');
					hasCurrent = true;
				}
				item.textContent = textOf(option) || option.value || '\u2014';
				item.title = item.textContent;
				if (!option.disabled) {
					item.addEventListener('click', function () { choose(select, button, option); });
				}
				row.appendChild(item);
				if (option.value) {
					var on = favouriteHas(option.value);
					var star = document.createElement('button');
					star.type = 'button';
					star.className = 'model_picker_star' + (on ? ' on' : '');
					star.textContent = on ? '\u2605' : '\u2606';
					star.setAttribute('aria-pressed', on ? 'true' : 'false');
					star.setAttribute('data-model', option.value);
					star.title = t(on ? 'Remove from favourites' : 'Add to favourites');
					star.setAttribute('aria-label', star.title);
					star.addEventListener('click', function (ev) {
						ev.preventDefault();
						ev.stopPropagation();
						rememberLabel(option.value, optionLabels[option.value] || item.textContent);
						setFavourite(option.value, !favouriteHas(option.value));
						refreshOpenPanel();
					});
					row.appendChild(star);
				}
				body.appendChild(row);
			});
			head.addEventListener('click', function () {
				var nowOpen = group.classList.toggle('open');
				head.setAttribute('aria-expanded', nowOpen ? 'true' : 'false');
			});
			// The Favourites group leads open; a provider opens when it holds the
			// current model, or the first provider opens when nothing is chosen.
			if (section.favourites || hasCurrent || (!opened && !current)) {
				group.classList.add('open');
				head.setAttribute('aria-expanded', 'true');
				opened = true;
			}
			group.appendChild(head);
			group.appendChild(body);
			panel.appendChild(group);
		});
		document.body.appendChild(panel);
		button.setAttribute('aria-expanded', 'true');
		OPEN = { select: select, button: button, panel: panel };
		place();
		var chosen = panel.querySelector('.model_picker_item.selected');
		if (chosen && chosen.scrollIntoView) { chosen.scrollIntoView({ block: 'nearest' }); }
	}

	function enhance(select) {
		if (!select || select.getAttribute('data-model-picker') === 'yes') { return; }
		select.setAttribute('data-model-picker', 'yes');
		select.classList.add('jawnos_model_select');
		select.classList.add('model_picker_native');
		var button = document.createElement('button');
		button.type = 'button';
		button.className = 'model_picker_button';
		button.setAttribute('aria-haspopup', 'listbox');
		button.setAttribute('aria-expanded', 'false');
		var hint = select.getAttribute('hint') || select.getAttribute('aria-label') || select.getAttribute('title') || '';
		if (!hint && select.id) {
			var forLabel = document.querySelector('label[for="' + select.id + '"]');
			if (forLabel) { hint = textOf(forLabel); }
		}
		button.setAttribute('aria-label', hint || 'Choose a model');
		var label = document.createElement('span');
		label.className = 'model_picker_label';
		button.appendChild(label);
		select.parentNode.insertBefore(button, select.nextSibling);
		select._modelPickerButton = button;
		sync(select, button);
		button.addEventListener('click', function (e) {
			e.preventDefault();
			sync(select, button);
			if (OPEN && OPEN.select === select) { close(); return; }
			open(select, button);
		});
		select.addEventListener('change', function () {
			sync(select, button);
			if (OPEN && OPEN.select === select) { close(); }
		});
		if (window.MutationObserver) {
			var mo = new MutationObserver(function () { sync(select, button); });
			mo.observe(select, { childList: true });
		}
	}

	function scan(root) {
		var scope = root && root.querySelectorAll ? root : document;
		var found = [];
		if (scope !== document && scope.matches && scope.matches(SELECTOR)) { found.push(scope); }
		if (scope.querySelectorAll) {
			var inside = scope.querySelectorAll(SELECTOR);
			for (var i = 0; i < inside.length; i++) { found.push(inside[i]); }
		}
		for (var j = 0; j < found.length; j++) { enhance(found[j]); }
	}

	function syncSelect(select) {
		if (!select) { return; }
		if (select._modelPickerButton) { sync(select, select._modelPickerButton); }
	}

	document.addEventListener('mousedown', function (e) {
		if (!OPEN) { return; }
		if (OPEN.panel.contains(e.target) || OPEN.button.contains(e.target)) { return; }
		close();
	}, true);
	document.addEventListener('keydown', function (e) {
		if (e.key === 'Escape' && OPEN) {
			var button = OPEN.button;
			close();
			button.focus();
		}
	});
	document.addEventListener('click', function (e) {
		var remove = e.target && e.target.closest ? e.target.closest('.ai_fav_remove') : null;
		if (!remove) { return; }
		e.preventDefault();
		setFavourite(remove.getAttribute('data-model') || '', false);
		refreshOpenPanel();
	});
	// The Blocked models box under Provider access hides its entries from every
	// picker, and the NSFW models box marks entries as allowing adult content;
	// the server reads the same house-wide settings and filters/marks the lists.
	$(document).on('change', '.ai_blocked_input, .ai_nsfw_input', function () {
		var box = $(this);
		var payload = {
			app: box.attr('app') || 'mail',
			setting: box.attr('setting') || 'ai_model_blocked',
			value: box.val(),
			device: box.attr('device') || 'all',
			timestamp: Date.now()
		};
		var jq = window.jQuery || window.$;
		if (jq && typeof jq.post === 'function') {
			jq.post('/manager/setting_setter', payload);
		}
		else if (window.fetch) {
			var body = [];
			for (var k in payload) {
				if (Object.prototype.hasOwnProperty.call(payload, k)) {
					body.push(encodeURIComponent(k) + '=' + encodeURIComponent(payload[k]));
				}
			}
			window.fetch('/manager/setting_setter', {
				method: 'POST',
				headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
				body: body.join('&')
			});
		}
	});
	window.addEventListener('storage', function (e) {
		if (e.key !== STORAGE_KEY) { return; }
		favourites = loadFavourites();
		updateFavouritesCard();
		refreshOpenPanel();
	});
	window.addEventListener('resize', function () { if (OPEN) { place(); } });
	window.addEventListener('scroll', function () { if (OPEN) { place(); } }, true);

	function syncAll() {
		if (!document.querySelectorAll) { return; }
		var list = document.querySelectorAll(SELECTOR);
		for (var i = 0; i < list.length; i++) { syncSelect(list[i]); }
	}

	function boot() {
		rememberLabelsFromDom();
		updateFavouritesCard();
		scan(document);
		window.setInterval(syncAll, 400);
		if (!window.MutationObserver) { return; }
		var mo = new MutationObserver(function (records) {
			for (var i = 0; i < records.length; i++) {
				var added = records[i].addedNodes || [];
				for (var j = 0; j < added.length; j++) {
					var node = added[j];
					if (node.nodeType !== 1) { continue; }
					if ((node.matches && node.matches(SELECTOR)) ||
						(node.querySelector && node.querySelector(SELECTOR))) {
						scan(node);
					}
				}
			}
		});
		mo.observe(document.body, { childList: true, subtree: true });
	}

	if (document.readyState === 'loading') { document.addEventListener('DOMContentLoaded', boot); }
	else { boot(); }

	window.jawnosModelPickerScan = scan;
	window.jawnosModelPickerSync = syncSelect;
	window.jawnosModelSelectSet = setSelectValue;
	window.jawnosModelFavourites = function () { return favourites.slice(); };
	window.jawnosModelFavouriteSet = setFavourite;
} )();

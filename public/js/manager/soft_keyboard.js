/* [[js-split]]
   soft_keyboard.js is part 1. The rest live in soft_keyboard/ in name order:
     01_scroll_dictate.js  - scroll, title, mode, shift, dictate and room detection
     02_ime_input.js  - IME sync, insert, backspace/repeat, enter, calc and history
     03_convert.js  - unit converter, measure picker and suggestions
     04_eval_text.js  - eval, magnify, key/char/press, sweep and text drag
     05_vault_ime.js  - vault, imeStart, window.ime* and init
     06_variants.js  - the marks a held key offers and the row that picks them
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The JawnOS on-screen keyboard.
//
// One dock serves every editable field in the manager: letters, a calculator for
// number fields, and two pages of special characters. It suppresses the platform
// keyboard with inputmode="none", so the viewport never changes shape. On a phone
// it is the default; a desk keeps its hardware keyboard, so the dock stays closed
// there (a real key press proves the keyboard) and the unit conversions ride
// above the field being typed in instead. The dock is one explicit ask away (the
// Chat keyboard button or the dock's keyboard icon).
//
// Placement: inside the Chat composer it is an ordinary block (the composer makes
// room for it); inside another window it rides the window's foot; outside a
// window it is fixed above the taskbar. The focused field is scrolled clear of it.

var jawnSoftField = null;
// On a desk the dock is an explicit ask, so once it is up it holds the input:
// another top-level window coming and going must not take the keys away. It
// stays until another field takes them or the dock is closed. A phone keeps the
// follow-the-field behaviour.
var jawnSoftSticky = false;
var jawnSoftMode = 'letters';
var jawnSoftShift = false;
var jawnSoftNumeric = false;
// A URL field's bottom row: the address bar's slash, www. and Go, instead of
// the calculator and the hide key. The field says so (an input of type url, an
// inputmode of url, or a name that reads as a site or a link); the app's input
// method adds the same fact from Android's URI variation.
var jawnSoftUrl = false;
var jawnSoftContext = '';
var jawnSoftExpr = '';
var jawnSoftSetting = false;
var jawnSoftKeyAt = 0;
var jawnSoftHideTimer = null;
var jawnSoftSlideTimer = null;
var jawnSoftSlideAt = 0;
// A floating panel (the Coding agent, the Guide associate) holding the field
// while the keys are up: the inline height/top/bottom it wore before the
// shrink, so softKbPanelFitRestore can put them back exactly. Null when no
// panel is shrunk.
var jawnSoftPanelFit = null;
// The .wind the reserve last fitted for the field. When the field moves to a
// different window while the keys stay up, the previous holder is fitted
// again first - it is no longer the holder, so windowFit hands back the
// height (and pile place) it climbed for the keys.
var jawnSoftHolderWin = null;
// The scroll positions the keys found when they scrolled the field into view:
// [{node, before, after}]. On hide each node goes back to `before` unless the
// person scrolled it themselves while the keys were up (its position then is
// no longer the `after` the keys left). Null when the keys have moved nothing.
var jawnSoftScrollSave = null;
// A drag across a field focuses it so the selection is visible; that focus is
// not a request for the keyboard, and neither is the click that ends the drag.
var jawnSoftDragFocus = false;
var jawnSoftDragClick = false;
// A desk's keyboard is the one to type with. A browser cannot enumerate input
// devices, but a fine pointer that hovers with no phone-shaped screen is a
// desk, and one trusted key press settles it. `forced` is the person asking
// for the dock in this visit (the Chat button or the dock's keyboard icon).
var jawnSoftHardware = false;
var jawnSoftForced = false;
try { jawnSoftHardware = localStorage.getItem('jawn_soft_keyboard_hw') == 'on'; } catch (err) {}
// The Android input method serves this same file on a page of its own and adds
// window.JawnIme before it parses. There is no DOM field to type into then: the
// keys commit through the bridge, and the service reports the editor's text
// back after each edit so the conversion and recommendation rows read it.
var jawnSoftIme = !!window.jawnSoftIme;
var jawnImeText = '';

// ---- layouts ---------------------------------------------------------------
// The keys a phone's own keyboard puts where. A layout is rows of tokens: a
// single character is a letter, and 'shift', 'backspace', 'enter', 'space' and
// 'sym' name the keys that edit or change layer. `extra` is a scrollable row of
// a language's accented letters (or the characters another script needs), kept
// out of the letter rows so the familiar shape stays. `lang` is what dictation
// listens for. `cased: false` marks a script with no upper case, so the layout
// carries no shift key.
var JAWN_SOFT_LAYOUTS = [
	{
		id: 'samsung', group: 'phone', name: 'Samsung (One UI)', note: 'Numbers on top', lang: 'en-US',
		rows: [
			['1','2','3','4','5','6','7','8','9','0'],
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l'],
			['shift','z','x','c','v','b','n','m','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'ios', group: 'phone', name: 'iOS', note: 'No number row', lang: 'en-US',
		rows: [
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l'],
			['shift','z','x','c','v','b','n','m','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'gboard', group: 'phone', name: 'Gboard (Pixel)', note: 'Numbers on top', lang: 'en-US',
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l'],
			['shift','z','x','c','v','b','n','m','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'qwerty', group: 'phone', name: 'QWERTY (US)', note: 'Numbers on top', lang: 'en-US',
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l',';'],
			['shift','z','x','c','v','b','n','m',',','.','/'],
			['sym','space','enter']
		]
	},
	{
		id: 'azerty', group: 'language', name: 'Français', note: 'AZERTY', lang: 'fr-FR',
		extra: ['é','è','ê','ë','à','â','ç','ô','û','î','ï','œ','ù','ÿ'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['a','z','e','r','t','y','u','i','o','p'],
			['q','s','d','f','g','h','j','k','l','m'],
			['shift','w','x','c','v','b','n',',','backspace'],
			['sym','space','.','enter']
		]
	},
	{
		id: 'qwertz', group: 'language', name: 'Deutsch', note: 'QWERTZ', lang: 'de-DE',
		extra: ['ä','ö','ü','ß','€'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','z','u','i','o','p','ü'],
			['a','s','d','f','g','h','j','k','l','ö','ä'],
			['shift','y','x','c','v','b','n','m','ß','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'spanish', group: 'language', name: 'Español', note: 'Spanish', lang: 'es-ES',
		extra: ['á','é','í','ó','ú','ü','ñ','¿','¡'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l','ñ'],
			['shift','z','x','c','v','b','n','m','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'italian', group: 'language', name: 'Italiano', note: 'Italian', lang: 'it-IT',
		extra: ['à','è','é','ì','ò','ù'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l'],
			['shift','z','x','c','v','b','n','m','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'portuguese', group: 'language', name: 'Português', note: 'Portuguese', lang: 'pt-BR',
		extra: ['á','â','ã','à','é','ê','í','ó','ô','õ','ú','ü','ç'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','y','u','i','o','p'],
			['a','s','d','f','g','h','j','k','l','ç'],
			['shift','z','x','c','v','b','n','m','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'turkish', group: 'language', name: 'Türkçe', note: 'Turkish Q', lang: 'tr-TR',
		extra: ['â','î','û','ç','ğ','ı','ö','ş','ü'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['q','w','e','r','t','y','u','ı','o','p','ğ','ü'],
			['a','s','d','f','g','h','j','k','l','ş','i'],
			['shift','z','x','c','v','b','n','m','ö','ç','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'russian', group: 'language', name: 'Русский', note: 'Cyrillic', lang: 'ru-RU',
		extra: ['ё'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['й','ц','у','к','е','н','г','ш','щ','з','х','ъ'],
			['ф','ы','в','а','п','р','о','л','д','ж','э'],
			['shift','я','ч','с','м','и','т','ь','б','ю','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'arabic', group: 'language', name: 'العربية', note: 'Arabic', lang: 'ar-SA', cased: false,
		extra: ['ً','ٌ','ٍ','َ','ُ','ِ','ّ','ْ','؟','،','؛'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['ض','ص','ث','ق','ف','غ','ع','ه','خ','ح','ج','د'],
			['ش','س','ي','ب','ل','ا','ت','ن','م','ك','ط'],
			['ئ','ء','ؤ','ر','لا','ى','ة','و','ز','ظ','backspace'],
			['sym','،','space','.','enter']
		]
	},
	{
		id: 'hindi', group: 'language', name: 'हिन्दी', note: 'Devanagari', lang: 'hi-IN', cased: false,
		extra: ['घ','ङ','छ','झ','ञ','ठ','ढ','ण','थ','ध','फ','श','ष','ह','ऱ','ॐ'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['ौ','ै','ा','ी','ू','ब','ह','ग','द','ज','ड','़'],
			['ो','े','्','ि','ु','प','र','क','त','च','ट'],
			['ॉ','ं','म','न','व','ल','स','य','अ','ख','भ','backspace'],
			['sym',',','space','.','enter']
		]
	},
	{
		id: 'bengali', group: 'language', name: 'বাংলা', note: 'Bengali', lang: 'bn-BD', cased: false,
		extra: ['অ','আ','ই','ঈ','উ','ঊ','ঋ','এ','ঐ','ও','ঔ','া','ি','ী','ু','ূ','ৃ','ে','ৈ','ো','ৌ','্','ং','ঃ','ঁ'],
		rows: [
			['1','2','3','4','5','6','7','8','9','0','backspace'],
			['ক','খ','গ','ঘ','ঙ','চ','ছ','জ','ঝ','ঞ'],
			['ট','ঠ','ড','ঢ','ণ','ত','থ','দ','ধ','ন'],
			['প','ফ','ব','ভ','ম','য','র','ল','শ','ষ'],
			['sym','স','হ','ড়','ঢ়','য়','ৎ','space','enter']
		]
	}
];

var jawnSoftLayoutId = null;
var jawnSoftListening = false;

function softKbLayoutFind(id) {
	for (var i = 0; i < JAWN_SOFT_LAYOUTS.length; i++) {
		if (JAWN_SOFT_LAYOUTS[i].id === id) { return JAWN_SOFT_LAYOUTS[i]; }
	}
	return null;
}

function softKbLayoutDefault() {
	var ua = navigator.userAgent || '';
	if (/iPhone|iPad|iPod/i.test(ua)) { return 'ios'; }
	if (/Android/i.test(ua)) { return 'samsung'; }
	return 'qwerty';
}

function softKbLayout() {
	if (jawnSoftLayoutId == null) {
		try { jawnSoftLayoutId = localStorage.getItem('jawn_soft_layout') || ''; } catch (err) { jawnSoftLayoutId = ''; }
		if (!softKbLayoutFind(jawnSoftLayoutId)) { jawnSoftLayoutId = softKbLayoutDefault(); }
	}
	return softKbLayoutFind(jawnSoftLayoutId) || JAWN_SOFT_LAYOUTS[0];
}

function softKbUpper(ch, layout) {
	try { return ch.toLocaleUpperCase(layout.lang || 'en'); }
	catch (err) { try { return ch.toUpperCase(); } catch (err2) { return ch; } }
}

function softKbHtml(text) {
	return String(text == null ? '' : text)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function softKbKeyHtml(tok, layout, shift, extra) {
	var esc = softKbHtml;
	if (tok == 'shift') {
		return '<button type="button" class="soft_kb_key soft_kb_mod' + (shift ? ' active' : '') + '" data-kb_key="shift" aria-label="' + esc(softKbLabel('Shift')) + '">⇧</button>';
	}
	if (tok == 'backspace') {
		return '<button type="button" class="soft_kb_key soft_kb_mod" data-kb_key="backspace" aria-label="' + esc(softKbLabel('Backspace')) + '">⌫</button>';
	}
	if (tok == 'enter') {
		return '<button type="button" class="soft_kb_key soft_kb_mod" data-kb_key="enter" aria-label="' + esc(softKbLabel('New line')) + '">⏎</button>';
	}
	if (tok == 'space') {
		var space_label = softKbServerLabel('space', 'Space');
		return '<button type="button" class="soft_kb_key soft_kb_space" data-kb_key="space" aria-label="' + esc(space_label) + '">' + esc(space_label) + '</button>';
	}
	if (tok == 'sym') {
		return '<button type="button" class="soft_kb_key soft_kb_mod" data-kb_mode="symbols">#+=</button>';
	}
	var label = shift ? softKbUpper(tok, layout) : tok;
	return '<button type="button" class="soft_kb_key' + (extra ? ' soft_kb_extra_key' : ' soft_kb_letter') + '" data-kb_key="' + esc(tok) + '" aria-label="' + esc(label) + '">' + esc(label) + '</button>';
}

// Draw the letters panel from the chosen layout. Shift is a re-draw rather than
// a walk over the keys, so a layout can carry its own upper-case shape.
function softKbLayoutRender() {
	var host = $('#soft_kb_letters_rows');
	if (!host.length) { return; }
	var layout = softKbLayout();
	var shift = !!jawnSoftShift && layout.cased !== false;
	var rows = [];
	if (layout.extra && layout.extra.length) { rows.push({ extra: true, keys: layout.extra }); }
	(layout.rows || []).forEach(function (r) { rows.push({ extra: false, keys: r }); });
	var html = '';
	rows.forEach(function (r) {
		html += '<div class="soft_kb_row' + (r.extra ? ' soft_kb_extra_row' : '') + '">';
		r.keys.forEach(function (tok) { html += softKbKeyHtml(tok, layout, shift, r.extra); });
		html += '</div>';
	});
	host.html(html);
}

function softKbLayoutsRender() {
	var host = $('#soft_kb_layouts_list');
	if (!host.length) { return; }
	var current = softKbLayout().id;
	var groups = [
		{ key: 'phone', label: softKbLabel('Phone keyboards') },
		{ key: 'language', label: softKbLabel('Other languages') }
	];
	var html = '';
	groups.forEach(function (g) {
		var items = JAWN_SOFT_LAYOUTS.filter(function (l) { return l.group === g.key; });
		if (!items.length) { return; }
		html += '<div class="soft_kb_layout_group"><div class="soft_kb_layout_group_label">' + softKbHtml(g.label) + '</div><div class="soft_kb_layout_grid">';
		items.forEach(function (l) {
			html += '<button type="button" class="soft_kb_layout_item' + (l.id === current ? ' active' : '') + '" data-kb_layout="' + softKbHtml(l.id) + '">'
				+ '<span class="soft_kb_layout_name">' + softKbHtml(l.name) + '</span>'
				+ '<span class="soft_kb_layout_note">' + softKbHtml(l.note ? softKbLabel(l.note) : '') + '</span></button>';
		});
		html += '</div></div>';
	});
	host.html(html);
}

function softKbLayoutsToggle(open) {
	var panel = $('#soft_kb_layouts');
	if (!panel.length) { return; }
	var show = (open == null) ? panel.prop('hidden') : !!open;
	if (show && jawnVault.open) { softKbVaultClose(); }
	if (show) { softKbLayoutsRender(); }
	panel.prop('hidden', !show);
	$('#soft_kb_layout_button').attr('aria-expanded', show ? 'true' : 'false').toggleClass('active', show);
	softKbReserve();
}

function softKbLayoutSet(id) {
	var layout = softKbLayoutFind(id);
	if (!layout) { return; }
	if (jawnSoftListening) { softKbDictateStop(); }
	jawnSoftLayoutId = id;
	try { localStorage.setItem('jawn_soft_layout', id); } catch (err) {}
	jawnSoftShift = false;
	softKbLayoutRender();
	softKbLayoutsToggle(false);
	softKbTitleUpdate();
}

// The start menu's keyboard and calculator icons open the same dock the old
// dock faces did; the menu closes behind them.
$(document).on('click', '#keyboard_toggle, #calculator_toggle', function () {
	var calc = this.id == 'calculator_toggle';
	if (typeof startMenuToggle == 'function' && $('#start_menu').is(':visible')) { startMenuToggle(); }
	softKbDockOpen(calc ? 'calc' : 'letters');
});

// The dock's keyboard and calculator icons open this dock now instead of the
// old floating panels. With a field focused it types there; with none it opens
// anyway, ready for the next field that is touched (the calculator needs no
// field at all).
function softKbDockOpen(mode) {
	var want = (mode == 'calc') ? 'calc' : 'letters';
	if (softKbVisible() && jawnSoftMode == want) { jawnSoftForced = false; softKbHide(); return; }
	softKbForce();
	jawnMeasureHide();
	var dock = $('#jawn_soft_keyboard');
	if (!dock.length) { return; }
	var field = (jawnSoftField && document.contains(jawnSoftField)) ? jawnSoftField : null;
	if (!field && document.activeElement && softKbEditable(document.activeElement)) {
		field = softKbRoot(document.activeElement);
	}
	if (field) {
		softKbShow(field);
		softKbModeSet(want);
		return;
	}
	softKbPlace(null);
	dock.prop('hidden', false).attr('aria-hidden', 'false');
	// raise the keys: removing `hidden` alone leaves them at their closed
	// translateY(100%), which hid the dock for the keyboard without showing it
	softKbSlideUp(dock);
	$('body').addClass('soft_kb_open');
	jawnSoftContext = '';
	jawnSoftNumeric = false;
	jawnSoftUrl = false;
	softKbModeSet(want);
	softKbUrlApply();
	softKbReserve();
	// the calculator needs no field: the dock itself holds the input from here
	if (softKbDesk()) { softKbStickySet(true); }
}

function softKbOn() {
	// the input method page is the keyboard, always: there is no desk to test
	if (jawnSoftIme) { return true; }
	var stored = null;
	try { stored = localStorage.getItem('jawn_soft_keyboard'); } catch (err) {}
	if (stored == 'off') { return false; }
	// The handheld controller is the house's own touch story: a gamepad and a
	// pointer, no keyboard. A key press (its Home button, a D-pad step) is not
	// evidence of one, so it neither turns the dock off nor hides it.
	if (softKbController()) { return true; }
	if (jawnSoftHardware) { return false; }
	if (jawnSoftForced) { return true; }
	// a desk with its own keyboard never raises the dock on its own, even if it
	// was left on last time; only an explicit ask (above) brings it back
	if (softKbHandheld()) { return true; }
	if (softKbDesk()) { return false; }
	return stored == 'on';
}

// The house's own answer for a screen that types through the dock. A phone and
// a tablet are Android's or the browser's touch story; the handheld controller
// is the house's, named by the server in `device` (config.json's "controller").
function softKbController() {
	return (typeof device != 'undefined') && !!device && device == 'controller';
}

function softKbHandheld() {
	if (jawnSoftIme) { return true; }
	if (typeof windowPhoneChecker == 'function' && windowPhoneChecker()) { return true; }
	// A tablet is a touch device with no hovering pointer, so the dock is its
	// keyboard exactly as it is a phone's.
	if (/Android|iPad|Tablet/i.test(navigator.userAgent || '')) { return true; }
	return softKbController();
}

// A desk, as far as the page can tell: not a phone, tablet or the handheld, and
// the device the house runs on is a computer or a server. The server's answer is
// the honest one: a touch laptop has a coarse pointer beside its trackpad and
// used to lose its floating frame and drag, even though it is a desk. The media
// query is only the fallback for a page without the device name.
function softKbDesk() {
	if (jawnSoftIme) { return false; }
	if (softKbHandheld()) { return false; }
	if (typeof device != 'undefined' && device) { return true; }
	try {
		if (window.matchMedia) {
			if (window.matchMedia('(hover: hover)').matches) { return true; }
			return window.matchMedia('(any-pointer: fine)').matches;
		}
	} catch (err) {}
	return false;
}

// Remember that a real key was typed, and put the dock away. The flag is kept
// so the next focus does not bring it straight back; a finger on a phone clears
// it again (see the touchstart handler), and an explicit ask clears it here.
// The handheld's own keys are its controls, not a keyboard: marking them would
// hide the dock on the very field the person just touched.
function softKbHardwareMark() {
	if (softKbController()) { return; }
	if (jawnSoftHardware) { return; }
	jawnSoftHardware = true;
	try { localStorage.setItem('jawn_soft_keyboard_hw', 'on'); } catch (err) {}
	if (softKbVisible()) { softKbHide(); }
}

function softKbHardwareClear() {
	jawnSoftHardware = false;
	try { localStorage.setItem('jawn_soft_keyboard_hw', 'off'); } catch (err) {}
}

function softKbForce() {
	jawnSoftForced = true;
	softKbHardwareClear();
	try { localStorage.setItem('jawn_soft_keyboard', 'on'); } catch (err) {}
}

function softKbRoot(el) {
	if (!el) { return null; }
	if (el.isContentEditable) { return el.closest('[contenteditable]') || el; }
	return el;
}

function softKbEditable(el) {
	if (!el || el.nodeType != 1) { return false; }
	if (el.disabled || el.readOnly) { return false; }
	if (el.getAttribute('data-soft_keyboard') == 'off') { return false; }
	if (el.isContentEditable) { return true; }
	var tag = el.tagName.toLowerCase();
	if (tag == 'textarea') { return true; }
	if (tag != 'input') { return false; }
	var type = (el.getAttribute('type') || 'text').toLowerCase();
	return ['text', 'search', 'email', 'url', 'password', 'tel', 'number'].indexOf(type) >= 0;
}

function softKbNumeric(el) {
	if (!el) { return false; }
	var type = (el.getAttribute('type') || '').toLowerCase();
	var mode = (el.getAttribute('inputmode') || el.getAttribute('data-soft_inputmode') || '').toLowerCase();
	return type == 'number' || mode == 'numeric' || mode == 'decimal';
}

// A field that asks for a URL: the address bar's own keys are a thumb away,
// whether the field declares it (type=url, inputmode=url) or names itself one.
function softKbUrlField(el) {
	if (!el) { return false; }
	var type = (el.getAttribute('type') || '').toLowerCase();
	var mode = (el.getAttribute('inputmode') || el.getAttribute('data-soft_inputmode') || '').toLowerCase();
	if (type == 'url' || mode == 'url') { return true; }
	var raw = [
		el.id,
		el.getAttribute('name'),
		el.getAttribute('placeholder')
	].join(' ').toLowerCase();
	return /(^|[^a-z])(url|uri|link|website|site)([^a-z]|$)/.test(raw);
}

// Swap the symbols page's bottom row to the address-bar row, and back.
function softKbUrlApply() {
	var dock = $('#jawn_soft_keyboard');
	dock.find('.soft_kb_plain_key').prop('hidden', jawnSoftUrl);
	dock.find('.soft_kb_url_key').prop('hidden', !jawnSoftUrl);
}

function softKbSuppress(el) {
	el = softKbRoot(el);
	if (!el || el.getAttribute('data-soft_inputmode') != null) { return; }
	el.setAttribute('data-soft_inputmode', el.getAttribute('inputmode') || '');
	el.setAttribute('inputmode', 'none');
	if (el.isContentEditable) { el.setAttribute('virtualkeyboardpolicy', 'manual'); }
}

function softKbRestore(el) {
	el = softKbRoot(el);
	if (!el) { return; }
	var prior = el.getAttribute('data-soft_inputmode');
	if (prior != null) {
		if (prior) { el.setAttribute('inputmode', prior); }
		else { el.removeAttribute('inputmode'); }
		el.removeAttribute('data-soft_inputmode');
	}
	if (el.isContentEditable) { el.removeAttribute('virtualkeyboardpolicy'); }
}

function softKbLabel(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

// A label the server already translated as a core interface label (the space
// bar's word is one). Parsed once from the template's own data block.
var jawnSoftServerLabels = null;
function softKbServerLabel(key, text) {
	if (jawnSoftServerLabels == null) {
		jawnSoftServerLabels = {};
		var host = document.getElementById('soft_kb_labels');
		if (host) {
			try { jawnSoftServerLabels = JSON.parse(host.textContent || '{}') || {}; }
			catch (err) { jawnSoftServerLabels = {}; }
		}
	}
	var label = jawnSoftServerLabels[key];
	return (label != null && label !== '') ? label : softKbLabel(text);
}

// What kind of field the dock is typing into, from the field's own words. The
// class, name and placeholder are the house's own conventions ("ago",
// "duration", "warranty", "schedule", "notes"), and a `time` input is a
// timestamp written in words. The input method has no element to read: the app
// names the field in a hint, and that hint goes through this same test. A
// moment ("ago", "time", "timestamp") is `when` by either road, so the
// recommendation row can offer seconds first wherever the field was met.
function softKbContextKind(raw) {
	var tokens = String(raw || '').toLowerCase().split(/[^a-z0-9]+/);
	var has = function (t) { return tokens.indexOf(t) >= 0; };
	if (has('duration')) { return 'duration'; }
	if (has('warranty')) { return 'warranty'; }
	if (has('schedule')) { return 'schedule'; }
	if (has('timestamp') || has('ago') || has('time') || has('when') || has('date')) { return 'when'; }
	if (has('notes') || has('note')) { return 'notes'; }
	return '';
}

// The kind decides both the recommendation row and whether a typed "5m" is
// minutes or metres.
function softKbContext(el) {
	if (!el) { return ''; }
	if ((el.getAttribute('type') || '').toLowerCase() == 'password') { return 'password'; }
	var raw = [
		el.id,
		el.getAttribute('name'),
		el.getAttribute('placeholder'),
		el.getAttribute('text'),
		el.getAttribute('attribute'),
		el.getAttribute('hint'),
		el.getAttribute('data-context'),
		el.className
	].join(' ');
	var kind = softKbContextKind(raw);
	if (kind) { return kind; }
	if (el.id == 'message' || $(el).closest('.chat_shell').length) { return 'chat'; }
	if (softKbNumeric(el)) { return 'number'; }
	return 'text';
}

// The dock slides its own height in from the foot of the screen. `soft_kb_up`
// is the raised position, and `hidden` is set only once it has finished going
// down, so a hide is not cut off halfway. A show that arrives while it is
// leaving clears the timer and rides it back up from wherever it is.
function softKbSlideMs() {
	try {
		if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) { return 0; }
	} catch (err) {}
	return 220;
}

function softKbSlideUp(dock) {
	clearTimeout(jawnSoftSlideTimer);
	jawnSoftSlideTimer = null;
	dock.prop('hidden', false).attr('aria-hidden', 'false');
	if (dock.hasClass('soft_kb_up')) { return; }
	// force the closed position to be laid out first, or the transition has no
	// start to run from when the element has only just left display:none
	void dock[0].offsetHeight;
	dock.addClass('soft_kb_up');
	jawnSoftSlideAt = Date.now();
	// the box is measured from the keyboard's top edge once it has settled;
	// while it rises that edge is still on its way up from the screen's foot
	setTimeout(function () {
		if (dock.prop('hidden') || !dock.hasClass('soft_kb_up')) { return; }
		softKbReserve();
	}, softKbSlideMs() + 60);
}

function softKbSlideDown(dock) {
	clearTimeout(jawnSoftSlideTimer);
	jawnSoftSlideTimer = null;
	dock.removeClass('soft_kb_up');
	if (dock.prop('hidden')) { return; }
	jawnSoftSlideTimer = setTimeout(function () {
		jawnSoftSlideTimer = null;
		// something asked for the keys again while they were leaving
		if (dock.hasClass('soft_kb_up')) { return; }
		dock.prop('hidden', true).attr('aria-hidden', 'true');
	}, softKbSlideMs() + 40);
}

function softKbShow(el) {
	if (!softKbOn()) { return; }
	el = softKbRoot(el);
	if (!softKbEditable(el)) { return; }
	var dock = $('#jawn_soft_keyboard');
	if (!dock.length) { return; }
	jawnMeasureHide();
	var changed = jawnSoftField !== el;
	jawnSoftField = el;
	if (softKbDesk()) { softKbStickySet(true); }
	jawnSoftNumeric = softKbNumeric(el);
	jawnSoftUrl = softKbUrlField(el);
	jawnSoftContext = softKbContext(el);
	if (changed) {
		jawnSoftExpr = jawnSoftNumeric ? (el.value || '') : '';
		softKbShiftSet(false);
	}
	softKbSuppress(el);
	softKbPlace(el);
	softKbSlideUp(dock);
	// the chooser is a drawer over the keys; a new field starts with it shut
	$('#soft_kb_layouts').prop('hidden', true);
	$('#soft_kb_layout_button').attr('aria-expanded', 'false').removeClass('active');
	// the search itself rises above the keys; the bar it lives in (dock or
	// taskbar) keeps whatever mode it was in
	var search_field = el.id == 'search' || $(el).closest('#search_entanglement').length > 0;
	$('body').toggleClass('soft_kb_search_field', search_field);
	$('.soft_kb_search_lifted').removeClass('soft_kb_search_lifted');
	if (search_field) { $(el).closest('#search_entanglement').addClass('soft_kb_search_lifted'); }
	$('body').addClass('soft_kb_open');
	softKbModeSet(jawnSoftNumeric ? 'calc' : 'letters');
	softKbUrlApply();
	softKbSuggestSync();
	softKbVaultSync();
	softKbReserve();
	softKbScrollField(el);
	// the search dropdown is measured against the keyboard while the keys are up
	setTimeout(function () {
		if (typeof jawnosSearchResultsPlace === 'function') { jawnosSearchResultsPlace(); }
	}, 20);
	var chat = el.id == 'message';
	$('#chat_soft_toggle').toggleClass('active', chat).attr('aria-expanded', chat ? 'true' : 'false');
}

function softKbHide() {
	softKbMagnifyHide();
	softKbHoldCancel();
	softKbRepeatStop();
	softKbDictateStop();
	softKbStickySet(false);
	$('#soft_kb_layouts').prop('hidden', true);
	$('#soft_kb_layout_button').attr('aria-expanded', 'false').removeClass('active');
	softKbSlideDown($('#jawn_soft_keyboard'));
	$('body').removeClass('soft_kb_open soft_kb_dock_field soft_kb_bar_field soft_kb_search_field');
	if (document.body && document.body.style) { document.body.style.removeProperty('--soft_kb_h'); }
	softKbPanelFitRestore();
	jawnSoftHolderWin = null;
	$('.wind.soft_kb_shrunk_full').removeClass('soft_kb_shrunk_full');
	if (typeof softKbScrollRestore == 'function') { softKbScrollRestore(); }
	$('.soft_kb_search_lifted').removeClass('soft_kb_search_lifted');
	$('.chat_shell').css('padding-bottom', '');
	$('.soft_kb_reserved').css('padding-bottom', '').removeClass('soft_kb_reserved');
	softKbConvertHide();
	$('#soft_kb_suggest').prop('hidden', true);
	softKbVaultClose();
	jawnVault.matches = [];
	jawnVault.locked = false;
	jawnVault.sheet = null;
	softKbVaultButtons();
	jawnSoftContext = '';
	jawnSoftField = null;
	if (typeof jawnosSearchResultsPlace === 'function') { setTimeout(jawnosSearchResultsPlace, 0); }
	$('#chat_soft_toggle').removeClass('active').attr('aria-expanded', 'false');
	// the band the keys took goes back to every window they shrank
	if (typeof windowFitAllSoon == 'function') { windowFitAllSoon(1); }
}

function softKbVisible() {
	return $('#jawn_soft_keyboard').is(':visible');
}

// The dock holds the input on a desk until another field claims it or it is
// put away. The stylesheet uses the class to keep the dock over any top-level
// window while it owns the keys.
function softKbStickySet(on) {
	jawnSoftSticky = !!on;
	$('#jawn_soft_keyboard').toggleClass('soft_kb_sticky', jawnSoftSticky);
}

// A window re-render replaces the field's element; keep the caret in the same
// field by finding its replacement by id rather than typing into a detached
// node (which looked like the keys had stopped working).
function softKbLiveField() {
	if (!jawnSoftField) { return null; }
	if (document.contains(jawnSoftField)) { return jawnSoftField; }
	var id = jawnSoftField.id;
	var found = id ? document.getElementById(id) : null;
	jawnSoftField = (found && softKbEditable(found)) ? found : null;
	return jawnSoftField;
}

function softKbPlace(el) {
	var dock = $('#jawn_soft_keyboard');
	// The dock always lives in the body: a window that re-renders or closes
	// cannot take the keyboard with it.
	if (!dock.parent().is('body')) { $('body').append(dock); }
	dock.removeClass('soft_kb_in_window soft_kb_inline');
	softKbFloatApply(dock);
}

// On a desk the dock is a floating panel like the older keyboard panels: a
// fixed width with its own frame and shadow, moved by the bar above the keys.
// A phone's or tablet's keyboard stays the full width of the screen, and the
// input method page is never floated (it is Android's own window).
function softKbFloatApply(dock) {
	var floating = softKbDesk();
	dock.toggleClass('soft_kb_floating', floating);
	if (!floating) {
		if (dock.hasClass('ui-draggable')) { dock.draggable('destroy'); }
		if (dock.hasClass('ui-resizable')) { dock.resizable('destroy'); }
		dock.removeClass('soft_kb_dragging').css({ position: '', left: '', top: '', bottom: '', width: '', height: '', 'max-height': '' });
		return;
	}
	// The floating panel is fixed. jQuery UI's draggable turns a box it reads as
	// static into position:relative, which would lay the panel out at the top of
	// the document instead of hanging from its floating corner; pin it first so
	// the widget sees the fixed box.
	dock.css('position', 'fixed');
	if (!dock.hasClass('ui-draggable') || !dock.hasClass('ui-resizable')) { softKbFloatDraggable(dock); }
	softKbFloatRestore(dock);
}

// Put the floating panel back where it was left on this device, at the size it
// was left, kept inside the screen if the screen has changed shape since.
function softKbFloatRestore(dock) {
	var saved = null;
	try { saved = JSON.parse(localStorage.getItem('jawn_soft_place') || 'null'); } catch (err) { saved = null; }
	var vw = $(window).width();
	var vh = $(window).height();
	var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	// the panel never grows past the room under the clothesline
	dock.css('max-height', Math.max(180, vh - limit - bar - 16) + 'px');
	if (!saved) {
		dock.css({ left: '', top: '', bottom: '', width: '', height: '' });
		return;
	}
	if (isFinite(saved.width) && saved.width > 0) {
		dock.css('width', Math.min(saved.width, Math.max(320, vw - 8)) + 'px');
	}
	if (isFinite(saved.height) && saved.height > 0) {
		dock.css('height', Math.min(saved.height, Math.max(180, vh - 8)) + 'px');
	}
	if (!isFinite(saved.left) || !isFinite(saved.top)) {
		dock.css({ left: '', top: '', bottom: '' });
		return;
	}
	var width = dock.outerWidth() || 0;
	var height = dock.outerHeight() || 0;
	if (!(width > 0)) { width = Math.min(760, vw - 24); }
	if (!(height > 0)) { height = 300; }
	var left = Math.max(0, Math.min(saved.left, Math.max(0, vw - width)));
	// the same ceiling every floating panel obeys: never above the clothesline and
	// never pushed off the foot of the screen
	var top = Math.max(limit, Math.min(saved.top, Math.max(limit, vh - height - bar)));
	dock.css({ left: left + 'px', top: top + 'px', bottom: 'auto' });
}

function softKbFloatSave(panel) {
	var width = panel.outerWidth() || 0;
	var height = panel.outerHeight() || 0;
	var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	var left = parseFloat(panel.css('left')) || 0;
	var top = parseFloat(panel.css('top')) || 0;
	left = Math.max(0, Math.min(left, Math.max(0, $(window).width() - width)));
	top = Math.max(limit, Math.min(top, Math.max(limit, $(window).height() - height - bar)));
	panel.css({ left: left + 'px', top: top + 'px' });
	var box = { left: Math.round(left), top: Math.round(top) };
	// only a size the person set by resizing is kept: a page that was merely
	// dragged must keep its own height (the calculator is shorter than the
	// letters page), so the restore never freezes the default
	var inline = panel[0].style;
	var w = parseFloat(panel.css('width'));
	var h = parseFloat(panel.css('height'));
	if (inline.width && isFinite(w) && w > 0) { box.width = Math.round(w); }
	if (inline.height && isFinite(h) && h > 0) { box.height = Math.round(h); }
	try { localStorage.setItem('jawn_soft_place', JSON.stringify(box)); } catch (err) {}
	if (typeof softKbReserve == 'function') { softKbReserve(); }
}

function softKbFloatDraggable(dock) {
	dock.draggable({
		handle: '.soft_kb_bar',
		distance: 4,
		start: function () {
			// a top/bottom pair with a fixed height would stretch the panel; the
			// drag owns the top edge from here
			var panel = $(this);
			if (panel.css('bottom') != 'auto') {
				var rect = panel[0].getBoundingClientRect();
				panel.css({ 'left': rect.left + 'px', 'top': rect.top + 'px', 'bottom': 'auto' });
			}
			panel.addClass('soft_kb_dragging');
		},
		drag: function (e, ui) {
			// the keyboard and the calculator obey the same ceiling as a window:
			// the clothesline above, the screen and the taskbar on every other edge
			var panel = $(this);
			var width = panel.outerWidth() || 0;
			var height = panel.outerHeight() || 0;
			var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
			var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
			var vw = $(window).width();
			var vh = $(window).height();
			ui.position.left = Math.max(0, Math.min(ui.position.left, Math.max(0, vw - width)));
			ui.position.top = Math.max(limit, Math.min(ui.position.top, Math.max(limit, vh - height - bar)));
		},
		stop: function () {
			softKbFloatSave($(this).removeClass('soft_kb_dragging'));
		}
	});
	if ($.fn.resizable && !dock.hasClass('ui-resizable')) {
		dock.resizable({
			handles: 'e, s, se',
			minWidth: 320,
			minHeight: 180,
			start: function () {
				var panel = $(this);
				if (panel.css('bottom') != 'auto' || panel.css('right') != 'auto') {
					var rect = panel[0].getBoundingClientRect();
					panel.css({ 'left': rect.left + 'px', 'top': rect.top + 'px', 'right': 'auto', 'bottom': 'auto' });
				}
				panel.addClass('soft_kb_dragging');
			},
			stop: function () {
				softKbFloatSave($(this).removeClass('soft_kb_dragging'));
			}
		});
	}
}

// How far the search box and the dropdown must stay off the foot of the page:
// the keyboard's own top edge. A bottom anchor makes that its height, but a
// panned page or a system bar can put the edge elsewhere, and the person sees
// the edge, not the box. While the dock is sliding its transformed box still
// starts off the screen, so its height is the honest answer then.
function softKbLift(dock) {
	dock = (dock && dock.length) ? dock : $('#jawn_soft_keyboard');
	var h = dock.outerHeight() || 0;
	var vh = window.innerHeight || $(window).height();
	var settling = (Date.now() - jawnSoftSlideAt) < (softKbSlideMs() + 40);
	if (!settling && dock[0] && dock[0].getBoundingClientRect) {
		var top = dock[0].getBoundingClientRect().top;
		if (top > 0 && top < vh) { return Math.round(vh - top); }
	}
	return Math.round(h);
}

// Put back the inline box a floating panel wore before softKbPanelShrink
// moved it: its own height, top and bottom, exactly as they were (a panel the
// person resized keeps that height; one sized by the stylesheet gets the
// stylesheet back).
function softKbPanelFitRestore() {
	var fit = jawnSoftPanelFit;
	if (!fit || !fit.el) { return; }
	jawnSoftPanelFit = null;
	var el = fit.el;
	el.style.height = fit.height;
	el.style.top = fit.top;
	el.style.bottom = fit.bottom;
}

// Shrink (or lift) a floating panel holding the field - the Coding agent and
// the Guide associate live on their own over the desk, detached to the body,
// so they are no .wind for windowFit to fit and their composer sat under the
// keys. The panel's foot is brought to the keys' top edge: a top-anchored
// panel gives up height, a bottom-anchored one is raised by its bottom edge,
// and whichever runs out of room (the 160px floor, or the top of the screen)
// hands the rest to the other. Re-entering first restores the saved box, so a
// second call after the keys change height re-measures from the panel's own
// size, never from an already-shrunk one.
function softKbPanelShrink(panel, lift) {
	softKbPanelFitRestore();
	var el = panel && panel[0];
	if (!el || !el.getBoundingClientRect || !el.style) { return; }
	var dockTop = window.innerHeight - lift;
	var rect = el.getBoundingClientRect();
	var overlap = Math.min(rect.bottom, window.innerHeight) - dockTop;
	if (!(overlap > 0)) { return; }
	var cs = window.getComputedStyle(el);
	var extra = 0;
	if (cs.boxSizing != 'border-box') {
		extra = (parseFloat(cs.paddingTop) || 0) + (parseFloat(cs.paddingBottom) || 0)
			+ (parseFloat(cs.borderTopWidth) || 0) + (parseFloat(cs.borderBottomWidth) || 0);
	}
	jawnSoftPanelFit = { el: el, height: el.style.height || '', top: el.style.top || '', bottom: el.style.bottom || '' };
	var ceiling = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
	if (!isFinite(ceiling) || ceiling < 0) { ceiling = 0; }
	var floor = 160 + extra;
	if (cs.top != 'auto') {
		// anchored by its top: give up height first, then climb
		var want = rect.height - overlap;
		var climb = 0;
		if (want < floor) { climb = floor - want; want = floor; }
		if (climb > 0 && rect.top - climb < ceiling) { climb = Math.max(0, rect.top - ceiling); }
		if (climb > 0) { el.style.top = Math.round(rect.top - climb) + 'px'; }
		el.style.height = Math.round(want - extra) + 'px';
	}
	else {
		// anchored by its bottom: rise by the bottom edge, and shrink only
		// what would otherwise run through the ceiling
		var rise = overlap;
		if (rect.top - rise < ceiling) { rise = Math.max(0, rect.top - ceiling); }
		if (rise > 0) { el.style.bottom = Math.round((parseFloat(cs.bottom) || 0) + rise) + 'px'; }
		var rest = overlap - rise;
		if (rest > 0) { el.style.height = Math.round(Math.max(floor, rect.height - rest) - extra) + 'px'; }
	}
}

// Keep the field's own scrolling area above the keys: the Chat shell gives up
// the overlap at its foot, and an appointment (or any other window) gives it up
// in its scroll area, so its lower fields and buttons stay reachable. The window
// itself keeps its shape.
function softKbReserve() {
	$('.chat_shell').css('padding-bottom', '');
	$('.soft_kb_reserved').css('padding-bottom', '').removeClass('soft_kb_reserved');
	var dock = $('#jawn_soft_keyboard');
	if (!dock.is(':visible') || !jawnSoftField) {
		// the keys are away: no window owes them room, and the notes page that
		// pads itself by the lift must get none
		if (document.body && document.body.style) { document.body.style.removeProperty('--soft_kb_h'); }
		softKbPanelFitRestore();
		return;
	}
	// the dock and taskbar rules lift themselves by this much
	var lift = softKbLift(dock);
	if (document.body && document.body.style) {
		document.body.style.setProperty('--soft_kb_h', lift + 'px');
	}
	// The window holding the field gives up the band the keys cover, so the row
	// the person types in stays above them; windowFit saves its height and
	// hands it back when the keys close. A field in a floating panel has no
	// window: the panel itself gives up the band instead.
	var holder = $(jawnSoftField).closest('.wind');
	softKbPanelFitRestore();
	if (holder.length && typeof windowFit == 'function') {
		if (jawnSoftHolderWin && jawnSoftHolderWin !== holder[0]) { windowFit($(jawnSoftHolderWin)); }
		jawnSoftHolderWin = holder[0];
		windowFit(holder);
	}
	else {
		var panel = $(jawnSoftField).closest('.coding_chat, .assistant_view');
		if (panel.length) { softKbPanelShrink(panel, lift); }
	}
	// the search dropdown lives in the space above the keys, and the keys just
	// changed height
	if (typeof jawnosSearchResultsPlace === 'function') { jawnosSearchResultsPlace(); }
	var chat = $(jawnSoftField).closest('.chat_shell');
	var scroller = chat.length ? chat : $(jawnSoftField).closest('.appointment_contents, .window_contents');
	if (!scroller.length) { return; }
	if (!chat.length && !scroller.closest('.wind').length) { return; }
	// the keyboard's own top edge, not just its height
	var dockTop = window.innerHeight - lift;
	var box = scroller[0].getBoundingClientRect();
	var bottom = Math.min(box.bottom, window.innerHeight);
	var overlap = Math.max(0, bottom - dockTop);
	if (overlap <= 0) { return; }
	if (chat.length) { chat.css('padding-bottom', overlap + 'px'); }
	else { scroller.addClass('soft_kb_reserved').css('padding-bottom', overlap + 'px'); }
}


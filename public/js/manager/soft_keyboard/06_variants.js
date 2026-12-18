// ---- the marks a held key offers -------------------------------------------
// A stock phone keyboard keeps its extra marks behind a long press, and the
// special-character pages here stand at that keyboard's height by doing the
// same. A key that owns more marks carries them in data-kb_variants; holding it
// opens the row above the finger, sliding onto one picks it, and letting go
// types it - or the key's own mark when the finger never leaves the key. A tap
// still types the key as before: the row is only opened by the hold.
var JAWN_VARIANT_HOLD = 320;
var jawnSoftHold = null;
var jawnSoftVariants = null;
var jawnSoftVariantOpen = false;
var jawnSoftVariantPick = null;

function softKbVariantsEl() {
	if (!jawnSoftVariants) {
		jawnSoftVariants = $('<div id="soft_kb_variants" class="soft_kb_variants" role="group" aria-hidden="true"></div>').appendTo('body');
	}
	if (!jawnSoftVariants.parent().length || !$.contains(document.documentElement, jawnSoftVariants[0])) {
		jawnSoftVariants.appendTo('body');
	}
	return jawnSoftVariants;
}

// The row sits above the key, like the magnified key, and never off the edge of
// the viewport. It wraps when the marks outnumber the width, so a phone with a
// narrow glass still shows every one.
function softKbVariantsOpen(b, chars) {
	if (!b || !b.length || !chars.length) { return; }
	var el = softKbVariantsEl();
	var html = '';
	chars.forEach(function (c) {
		var face = softKbHtml(c);
		html += '<button type="button" class="soft_kb_variant" data-kb_variant="' + face + '" aria-label="' + face + '">' + face + '</button>';
	});
	el.html(html).prop('hidden', false).attr('aria-hidden', 'false').removeClass('on active');
	jawnSoftVariantPick = null;

	var rect = b[0].getBoundingClientRect();
	var w = el.outerWidth() || 0;
	var h = el.outerHeight() || 0;
	var vw = window.innerWidth || $(window).width() || 0;
	var vh = window.innerHeight || $(window).height() || 0;
	var cx = rect.left + rect.width / 2;
	var left = cx - w / 2;
	if (left < 6) { left = 6; }
	if (vw && left + w > vw - 6) { left = vw - w - 6; }
	var below = (rect.top - 10 - h) < 6;
	var top = below ? (rect.bottom + 10) : (rect.top - 10 - h);
	if (vh && top < 6) { top = 6; }
	if (vh && top + h > vh - 6) { top = vh - h - 6; }
	el.toggleClass('soft_kb_variants_below', below).css({ left: Math.max(6, left) + 'px', top: top + 'px' });
	void el[0].offsetHeight;
	el.addClass('on');
	jawnSoftVariantOpen = true;
}

function softKbVariantsPoint(x, y) {
	if (!jawnSoftVariantOpen || !jawnSoftVariants) { return; }
	var pick = null;
	jawnSoftVariants.find('.soft_kb_variant').each(function () {
		var r = this.getBoundingClientRect();
		var on = x >= r.left - 3 && x <= r.right + 3 && y >= r.top - 3 && y <= r.bottom + 3;
		$(this).toggleClass('active', on);
		if (on) { pick = String($(this).attr('data-kb_variant') || ''); }
	});
	jawnSoftVariantPick = pick || null;
}

function softKbVariantsClose() {
	jawnSoftVariantOpen = false;
	jawnSoftVariantPick = null;
	if (!jawnSoftVariants) { return; }
	jawnSoftVariants.removeClass('on soft_kb_variants_below').prop('hidden', true).attr('aria-hidden', 'true');
}

// A press on a key with more marks waits for the hold. Moving away before the
// row opens is a scroll, not a long press, so it types nothing.
function softKbHoldStart(b, e) {
	var chars = String(b.attr('data-kb_variants') || '').split(/\s+/).filter(function (c) { return c.length; });
	if (!chars.length) { softKbPress(b); return; }
	// a previous hold cannot still be live, but clear one rather than leave its
	// timer to open a row over this key; the magnified key stays up
	if (jawnSoftHold) { clearTimeout(jawnSoftHold.timer); jawnSoftHold = null; }
	softKbVariantsClose();
	jawnSoftHold = {
		b: b,
		chars: chars,
		x: e.clientX || 0,
		y: e.clientY || 0,
		timer: setTimeout(function () {
			if (!jawnSoftHold) { return; }
			softKbMagnifyHide();
			softKbVariantsOpen(jawnSoftHold.b, jawnSoftHold.chars);
		}, JAWN_VARIANT_HOLD)
	};
}

function softKbHoldCancel() {
	if (jawnSoftHold) {
		clearTimeout(jawnSoftHold.timer);
		jawnSoftHold = null;
	}
	softKbVariantsClose();
	softKbMagnifyHide();
	// the press guard keeps the click that follows the release from typing again
	jawnSoftKeyAt = Date.now();
}

function softKbHoldRelease() {
	var hold = jawnSoftHold;
	if (!hold) { return false; }
	clearTimeout(hold.timer);
	jawnSoftHold = null;
	var pick = jawnSoftVariantPick;
	var was_open = jawnSoftVariantOpen;
	softKbVariantsClose();
	jawnSoftKeyAt = Date.now();
	if (was_open && pick) { softKbChar(pick); }
	else { softKbPress(hold.b); }
	return true;
}

$(document).on('pointermove', function (e) {
	if (!jawnSoftHold) { return; }
	if (!jawnSoftVariantOpen) {
		var dx = (e.clientX || 0) - jawnSoftHold.x;
		var dy = (e.clientY || 0) - jawnSoftHold.y;
		if (dx * dx + dy * dy > 144) { softKbHoldCancel(); }
		return;
	}
	softKbVariantsPoint(e.clientX || 0, e.clientY || 0);
});

$(document).on('pointerup', function (e) {
	if (!jawnSoftHold) { return; }
	if (jawnSoftVariantOpen) { softKbVariantsPoint(e.clientX || 0, e.clientY || 0); }
	softKbHoldRelease();
});

$(document).on('pointercancel', function () {
	if (jawnSoftHold) { softKbHoldCancel(); }
});

$(window).on('resize scroll blur', function () {
	if (jawnSoftHold || jawnSoftVariantOpen) { softKbHoldCancel(); }
});

// a hold is the keyboard's own gesture, not the browser's: no selection menu or
// link bubble over the key while the row is opening
$(document).on('contextmenu', '#jawn_soft_keyboard button', function (e) {
	e.preventDefault();
});

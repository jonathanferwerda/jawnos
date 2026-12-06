// --- the section pills -------------------------------------------------------
// One section at a time, scrolled sideways on a narrow window rather than
// wrapped, and the section left is remembered in this browser. The pill bar is
// redrawn with the panel (a device change reloads the window), so the restore
// runs on every render as well as on the first page load.
var embeddedPillKey = 'embedded_pill';

function embeddedPillNames() {
	var names = [];
	$('#embedded .embedded_pill').each(function() {
		var name = $(this).attr('data-pill');
		if (name) { names.push(name); }
	});
	return names;
}

function embeddedPillShow(name, remember) {
	var names = embeddedPillNames();
	if (!names.length) { return; }
	if ($.inArray(name, names) < 0) { name = names[0]; }
	$('#embedded .embedded_pill').each(function() {
		var on = $(this).attr('data-pill') == name;
		$(this).toggleClass('is-active', on).attr('aria-selected', on ? 'true' : 'false');
	});
	$('#embedded .embedded_pill_section').each(function() {
		var on = $(this).attr('data-pill') == name;
		$(this).toggleClass('is-active', on).prop('hidden', !on);
	});
	if (remember) {
		try { localStorage.setItem(embeddedPillKey, name); } catch (e) {}
	}
}

function embeddedPillRestore() {
	var name = '';
	try { name = localStorage.getItem(embeddedPillKey) || ''; } catch (e) { name = ''; }
	embeddedPillShow(name, false);
}

$(document).on('click', '#embedded .embedded_pill', function() {
	embeddedPillShow($(this).attr('data-pill'), true);
});

$(document).ready(function() { embeddedPillRestore(); });

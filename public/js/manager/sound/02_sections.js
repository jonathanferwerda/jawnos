// ---- the section pills ------------------------------------------------------
// Patchbay, IO, Profiles and Apps are one section at a time. The pills scroll
// sideways on a narrow window rather than wrapping, and the section a person
// leaves is remembered in this browser so opening Sound again lands where they
// were. The memory is per device on purpose: it is a view preference, not a
// house setting, so this machine and a phone can each keep their own. With more
// than one Sound window open the key also carries the `.wind` id, so each
// window remembers its own pill; a lone window keeps the old key and behaves
// exactly as before.

var soundSectionKey = 'sound_section';
var soundSectionDefault = 'patchbay';

function soundSectionStorageKey(win) {
	var id = soundWindowId(win);
	var many = $('.wind[app="sound"]').length > 1;
	return (many && id) ? (soundSectionKey + '_' + id) : soundSectionKey;
}

function soundSectionNames(win) {
	var names = [];
	soundPick(win, '.sound_section_pill').each(function() {
		var name = $(this).attr('data-section');
		if (name) { names.push(name); }
	});
	return names;
}

// Show one section (and mark its pill). An unknown or missing name falls back
// to the first pill, so a remembered name from an older build cannot leave the
// window blank. `remember` is off for the restore pass: re-reading the stored
// value must never write it back over itself.
function soundSectionShow(name, remember, win) {
	var w = soundResolveWindow(win);
	var names = soundSectionNames(w);
	if (!names.length) { return; }
	if ($.inArray(name, names) < 0) { name = soundSectionDefault; }
	if ($.inArray(name, names) < 0) { name = names[0]; }
	soundPick(w, '.sound_section_pill').each(function() {
		var on = $(this).attr('data-section') == name;
		$(this).toggleClass('is-active', on).attr('aria-selected', on ? 'true' : 'false');
	});
	soundPick(w, '.sound_section').each(function() {
		$(this).toggleClass('is-active', $(this).attr('data-section') == name);
	});
	// The Patchbay's live clock (engine state and graph levels) belongs to
	// its section, like the Apps pill's two-second clock.
	if (name == 'patchbay' && typeof soundPatchPoll === 'function') {
		setTimeout(function() { soundPatchPoll(w); }, 0);
	}
	// The Remote pill shares the Sound widget's machine memory, so its roster is
	// read again when the section comes into view. The player itself is one
	// shared remote, not a copy per window.
	if (name == 'remote' && typeof jawnosSoundTaskbarMusicLoad === 'function') {
		jawnosSoundTaskbarMusicLoad();
		jawnosSoundTaskbarMusicStateLoad();
		jawnosSoundTaskbarMusicQueueLoad(1);
	}
	if (remember) {
		try { localStorage.setItem(soundSectionStorageKey(w), name); } catch (e) {}
	}
}

function soundSectionRestore(win) {
	var w = soundResolveWindow(win);
	var name = '';
	try { name = localStorage.getItem(soundSectionStorageKey(w)) || ''; } catch (e) { name = ''; }
	soundSectionShow(name, false, w);
}

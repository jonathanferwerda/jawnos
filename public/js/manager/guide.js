/* The Guide pill in Intelligence: the character's place, its shuffle slot,
   the desktop companion, the cast switches and the persona editor's faces. The
   Guide used to live in the fingerprint-locked Health window; it is house
   configuration, so it moved whole to the open Intelligence app. The Health
   controller still owns the reads and the stored setting keys (health/* and
   voice/speaker_id), and this script speaks to the Intelligence routes that
   wrap those same helpers.

   This file owns only the parts that paint inside the Guide section: the pad,
   the stage's environment, the character swap and the gaze. The persona
   editor and voice recorder are their own files in this chunk. */

function guideT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function guideEsc(text) {
	return $('<div>').text(text === undefined || text === null ? '' : String(text)).html();
}

// The window an element belongs to. The Guide is one section in one app, so
// the generic .wind walk is enough; the fallbacks cover entry points handed no
// element at all (a change event on a re-rendered section).
function guideWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	return $();
}

function guideWindowFor(el) {
	var w = guideWind(el);
	if (w.length) { return w; }
	return $('.wind[app="intelligence"]').last();
}

var guideWindows = {};
var guideScratch = null;

function guideState(win) {
	var w = guideWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!guideWindows[id]) { guideWindows[id] = { healthGuidePlaceId: '', healthGuidePlaceIndex: -1 }; }
	return guideWindows[id];
}

function guideScratchState() {
	if (!guideScratch) { guideScratch = { healthGuidePlaceId: '', healthGuidePlaceIndex: -1 }; }
	return guideScratch;
}

function guideSelect(win, selector) {
	var w = guideWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') {
		return $(w[0].querySelectorAll(selector));
	}
	return w.find(selector);
}

// The Guide section's writes: one Intelligence route, one reply shape, the
// same one the Health panel's wellness route used.
function guidePost(data, done, win) {
	var w = guideWindowFor(win);
	$.extend(data, {
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	});
	$.post('/manager/intelligence/guide', data, function(r) {
		if (typeof done === 'function') { done(r || {}); }
	}, 'json');
}

// A fresh Guide section after a grant change: reload just this pill through
// the section route, so the table and the editor fields match the server.
function guideFetch(win) {
	if (typeof intelligenceSectionLoad === 'function') { intelligenceSectionLoad('guide'); }
}

// The Guide faces in Intelligence follow the pointer with their eyes, like the
// desktop companion: the nearest aim wins, and a pointer still for 2.5s lets
// the eyes glide back to centre. The 300ms poll only runs while an aim is
// fresh, so a remount or a character swap during that window lands on the
// current aim too. Idle and reduced motion keep the mood's rest gaze.
var guideGazeX = 0;
var guideGazeY = 0;
var guideGazeAt = 0;
var guideGazeTimer = null;
var guideGazeIdleMs = 2500;

function guideGazeApply() {
	if (typeof document === 'undefined' || !document.querySelectorAll) { return 0; }
	var fresh = guideGazeAt > 0 && (Date.now() - guideGazeAt) < guideGazeIdleMs;
	var faces = document.querySelectorAll('#health_guide_face svg, #health_guide_room_face svg');
	var vw = (typeof window !== 'undefined' && window.innerWidth) || 0;
	var vh = (typeof window !== 'undefined' && window.innerHeight) || 0;
	var touched = 0;
	for (var i = 0; i < faces.length; i++) {
		if (fresh) {
			if (typeof thejawnFaceAimGaze === 'function'
				&& thejawnFaceAimGaze(faces[i], guideGazeX, guideGazeY, vw, vh)) { touched++; }
		}
		else if (typeof thejawnFaceRelaxGaze === 'function' && thejawnFaceRelaxGaze(faces[i])) {
			touched++;
		}
	}
	if (!fresh && guideGazeTimer) {
		clearInterval(guideGazeTimer);
		guideGazeTimer = null;
	}
	return touched;
}

$(document).on('pointermove', function (e) {
	guideGazeX = e.clientX;
	guideGazeY = e.clientY;
	guideGazeAt = Date.now();
	if (guideGazeApply() > 0 && !guideGazeTimer) {
		guideGazeTimer = setInterval(guideGazeApply, 300);
	}
});

// The pad that belongs in a character's first place. It is drawn here rather
// than shipped as a picture so it can take the place's own palette, and it is
// sized against the drawn character: the stage sets a hard ceiling of twice
// his width and height, and each kind stays comfortably inside it.
function healthGuidePadColor(env, key, fallback) {
	var value = env && env[key];
	return (typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value)) ? value : fallback;
}

function healthGuidePadSvg(kind, env) {
	var accent = healthGuidePadColor(env, 'accent', '#ffe9a6');
	var wood = healthGuidePadColor(env, 'ground2', '#6d4728');
	var light = healthGuidePadColor(env, 'ground', '#9c6d3f');
	var sky = healthGuidePadColor(env, 'sky', '#35558a');
	var sky2 = healthGuidePadColor(env, 'sky2', '#122245');
	var ink = '#2a2118';
	if (kind === 'chair') {
		return '<svg viewBox="0 0 200 180" role="presentation" xmlns="http://www.w3.org/2000/svg">'
			+ '<rect x="42" y="24" width="116" height="78" rx="12" fill="' + wood + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="48" y="34" width="104" height="52" rx="8" fill="' + light + '" opacity="0.55"/>'
			+ '<rect x="46" y="86" width="108" height="26" rx="9" fill="' + accent + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="34" y="108" width="132" height="18" rx="7" fill="' + light + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="44" y="124" width="12" height="44" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="144" y="124" width="12" height="44" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 34 110 Q 26 118 32 128 L 44 126" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 166 110 Q 174 118 168 128 L 156 126" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '</svg>';
	}
	if (kind === 'table') {
		return '<svg viewBox="0 0 220 150" role="presentation" xmlns="http://www.w3.org/2000/svg">'
			+ '<rect x="18" y="48" width="184" height="18" rx="8" fill="' + light + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="18" y="64" width="184" height="9" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="34" y="72" width="12" height="64" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="174" y="72" width="12" height="64" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="46" y="86" width="128" height="8" rx="3" fill="' + wood + '" opacity="0.7"/>'
			+ '<rect x="132" y="26" width="28" height="22" rx="4" fill="' + accent + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 160 32 Q 172 34 168 44 Q 164 50 158 46" fill="none" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 56 42 Q 62 24 72 42 M 68 42 Q 74 28 82 42" fill="none" stroke="#5aa832" stroke-width="2.4" stroke-linecap="round"/>'
			+ '<rect x="52" y="40" width="36" height="10" rx="3" fill="' + wood + '" stroke="' + ink + '" stroke-width="2"/>'
			+ '</svg>';
	}
	if (kind === 'window') {
		return '<svg viewBox="0 0 180 200" role="presentation" xmlns="http://www.w3.org/2000/svg">'
			+ '<rect x="26" y="16" width="128" height="148" rx="9" fill="' + wood + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="38" y="28" width="104" height="124" fill="' + sky2 + '"/>'
			+ '<rect x="38" y="28" width="104" height="124" fill="url(#health_pad_sky)"/>'
			+ '<defs><linearGradient id="health_pad_sky" x1="0" y1="0" x2="0" y2="1">'
			+ '<stop offset="0" stop-color="' + sky2 + '"/><stop offset="1" stop-color="' + sky + '"/>'
			+ '</linearGradient></defs>'
			+ '<circle cx="120" cy="54" r="12" fill="' + accent + '"/>'
			+ '<path d="M 38 130 Q 66 112 90 128 Q 114 142 142 122 L 142 152 L 38 152 Z" fill="' + light + '" opacity="0.55"/>'
			+ '<rect x="87" y="28" width="6" height="124" fill="' + wood + '" stroke="' + ink + '" stroke-width="1.6"/>'
			+ '<rect x="38" y="86" width="104" height="6" fill="' + wood + '" stroke="' + ink + '" stroke-width="1.6"/>'
			+ '<rect x="16" y="158" width="148" height="12" rx="5" fill="' + light + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '</svg>';
	}
	return '';
}

function healthGuidePadApply(w, env, index) {
	var room = guideSelect(w, '#health_guide_room');
	var pad = guideSelect(w, '#health_guide_pad');
	if (!room.length || !room[0] || !pad.length) { return; }
	var on = room.attr('data-guide-pad') === '1';
	var roomHeight = room.height() || 0;
	var charH = roomHeight * 0.88;
	var charW = charH * (200 / 240);
	/* The ceiling is the character's own box, doubled. The stage keeps it as
	   CSS variables so the rule is visible in the stylesheet too. */
	room[0].style.setProperty('--guide-pad-max-w', Math.round(charW * 2) + 'px');
	room[0].style.setProperty('--guide-pad-max-h', Math.round(charH * 2) + 'px');
	if (!on || index !== 0 || !env || !env.pad || charH < 24) {
		pad.attr('hidden', 'hidden').empty();
		return;
	}
	var dims = { chair: [0.86, 0.92], table: [1.35, 0.62], window: [1.12, 1.0] }[env.pad];
	if (!dims) { pad.attr('hidden', 'hidden').empty(); return; }
	var width = Math.min(charW * dims[0], charW * 2);
	var height = Math.min(charH * dims[1], charH * 2);
	pad.removeAttr('hidden');
	pad.toggleClass('is_window', env.pad === 'window');
	pad.css({ width: Math.round(width) + 'px', height: Math.round(height) + 'px' });
	pad.html(healthGuidePadSvg(env.pad, env));
}

// Dress the Guide pill's stage as the drawn character's place: one of its
// three environments (public/js/character_environments.js, the same data
// the cartoon screensaver walks through), picked by calendar day like the
// outfits until Next place steps through them by hand. The palette becomes
// the room's CSS variables, its first props stand at the edges, and the
// window and lamp only belong to a house or a cave. Without the
// environments file the stage keeps Jawn's room. The remembered place is
// per window and per character: a character change (Shuffle's noon and
// midnight turns included) starts again at that day's place.
function healthGuideStageEnvironment(win, advance) {
	var w = guideWind(win);
	var room = guideSelect(w, '#health_guide_room');
	if (!room.length || !room[0]) { return; }
	var envFor = (typeof window !== 'undefined' && typeof window.JawnCharacterEnvironmentFor === 'function')
		? window.JawnCharacterEnvironmentFor
		: ((typeof JawnCharacterEnvironmentFor === 'function') ? JawnCharacterEnvironmentFor : null);
	if (!envFor) { return; }
	var id = guideSelect(w, '#health_guide_room_face').attr('data-character')
		|| guideSelect(w, '#health_guide_room_face svg').attr('data-character')
		|| guideSelect(w, '#health_guide_character').val() || 'jawn';
	if (id === 'shuffle') { id = 'jawn'; }
	var day = (typeof thejawnFaceDayIndex === 'function')
		? thejawnFaceDayIndex()
		: Math.floor(Date.UTC(new Date().getFullYear(), new Date().getMonth(), new Date().getDate()) / 86400000);
	var cast = (typeof window !== 'undefined' && window.JawnCharacterEnvironments)
		? (window.JawnCharacterEnvironments[id] || window.JawnCharacterEnvironments.jawn) : null;
	var count = (cast && cast.environments && cast.environments.length) ? cast.environments.length : 3;
	var st = guideState(w) || guideScratchState();
	var padOn = room.attr('data-guide-pad') === '1';
	var index = (st.healthGuidePlaceId === id && st.healthGuidePlaceIndex >= 0)
		? st.healthGuidePlaceIndex % count
		: Math.abs(Math.floor(day)) % count;
	/* The pad belongs to the first place, so switching it on puts the stage
	   there unless the person is stepping with Next place. */
	if (padOn && !advance) { index = 0; }
	if (advance) { index = (index + 1) % count; }
	var env = envFor(id, index);
	if (!env) { return; }
	st.healthGuidePlaceId = id;
	st.healthGuidePlaceIndex = index;
	var vars = {
		'--env-sky': env.sky, '--env-sky2': env.sky2 || env.sky,
		'--env-ground': env.ground, '--env-grounddeep': env.ground2 || env.ground,
		'--env-accent': env.accent
	};
	for (var name in vars) {
		var value = vars[name];
		if (value && /^#[0-9a-f]{6}$/i.test(value)) { room[0].style.setProperty(name, value); }
	}
	var kind = env.kind || 'house';
	room.attr('data-kind', kind);
	if (env.name) { room.attr('title', env.name); }
	/* The painted place: one 512x768 backdrop per environment under
	   public/images/rooms/guide/<character>/<id>.webp. When it is present
	   it replaces the synthetic window, lamp, rug and stand-in props; the
	   CSS palette below stays as the fallback while it loads or if it is
	   missing. The pad and the character still sit on top. */
	var artEl = guideSelect(w, '#health_guide_room .health_guide_room_art');
	if (env.art) {
		artEl.attr('src', env.art).removeAttr('hidden');
		room.attr('data-art', '1');
	} else {
		artEl.attr('hidden', 'hidden').removeAttr('src');
		room.removeAttr('data-art');
	}
	var winEl = guideSelect(w, '#health_guide_room .health_guide_window');
	var lampEl = guideSelect(w, '#health_guide_room .health_guide_lamp');
	if (kind === 'house') { winEl.removeAttr('hidden'); } else { winEl.attr('hidden', 'hidden'); }
	if (kind === 'house' || kind === 'cave') { lampEl.removeAttr('hidden'); } else { lampEl.attr('hidden', 'hidden'); }
	if (typeof JawnCharacterEnvironmentPropUrl === 'function' && env.props && env.props.length) {
		var left = JawnCharacterEnvironmentPropUrl(env.props[0]);
		if (left) { guideSelect(w, '#health_guide_room .health_guide_prop_left').attr('src', left); }
		var rightProp = env.props[1] || env.props[0];
		var right = JawnCharacterEnvironmentPropUrl(rightProp);
		if (right) { guideSelect(w, '#health_guide_room .health_guide_prop_right').attr('src', right); }
	}
	healthGuidePadApply(w, env, index);
}

// Next place on the stage: step the drawn character through its other
// places now, instead of waiting for the day to turn.
$(document).on('click', '#health_guide_place_next', function() {
	healthGuideStageEnvironment(guideWindowFor(this), true);
});
// The Guide pill's companion switch. The setting is house-wide, so every
// screen shows him; this tab also moves him at once, without a reload.
$(document).on('change', '#health_thejawn_companion', function() {
	var on = $(this).is(':checked');
	guidePost({ op: 'thejawn_companion', value: on ? 'on' : 'off' }, function(r) {
		if (r && r.ok && typeof thejawnCompanionSet === 'function') { thejawnCompanionSet(on); }
	}, guideWindowFor(this));
});

// How big he is drawn on the desktop. House-wide like the switch; this tab
// resizes him at once when the server accepts the size.
$(document).on('change', '#health_thejawn_size', function() {
	var size = $(this).val() || 'medium';
	guidePost({ op: 'thejawn_companion_size', value: size }, function(r) {
		if (r && r.ok && typeof thejawnCompanionSize === 'function') { thejawnCompanionSize(r.value || size); }
	}, guideWindowFor(this));
});

// How strongly the Guide mirrors the person's recent mood and voice energy.
// House-wide; the slider shows its value while it moves and saves on release.
$(document).on('input', '#health_guide_mirror_strength', function() {
	var v = $(this).val();
	guideSelect(guideWindowFor(this), '#health_guide_mirror_strength_value').text(v + '%');
});
$(document).on('change', '#health_guide_mirror_strength', function() {
	var win = guideWindowFor(this);
	var value = $(this).val() || 50;
	guidePost({ op: 'mirror_strength', value: value }, function(r) {
		if (r && r.ok && r.value !== undefined) {
			guideSelect(win, '#health_guide_mirror_strength_value').text(r.value + '%');
		}
	}, win);
});

// The Guide's clothes can follow the weather. House-wide; this tab updates
// the shell's switch and asks persona_face.js for the new garment at once.
$(document).on('change', '#health_guide_weather_clothes', function() {
	var on = $(this).is(':checked');
	guidePost({ op: 'guide_weather_clothes', value: on ? 'on' : 'off' }, function(r) {
		var value = (r && r.value === 'on') || (on && (!r || r.ok));
		window.jawnos_guide_weather = value ? 1 : 0;
		if (typeof thejawnWeatherLoad === 'function') { thejawnWeatherLoad(true); }
	}, guideWindowFor(this));
});

// A pad in each character's first place. House-wide; this tab resets the
// stage to that place so the pad is visible as soon as the switch is on.
$(document).on('change', '#health_guide_env_pad', function() {
	var on = $(this).is(':checked');
	var win = guideWindowFor(this);
	guidePost({ op: 'guide_env_pad', value: on ? 'on' : 'off' }, function(r) {
		var value = (r && r.value === 'on') || (on && (!r || r.ok));
		var w = guideWind(win);
		guideSelect(w, '#health_guide_room').attr('data-guide-pad', value ? '1' : '0');
		var st = guideState(w);
		if (st) { st.healthGuidePlaceId = ''; st.healthGuidePlaceIndex = -1; }
		healthGuideStageEnvironment(win);
	}, win);
});

// The Guide's avatar. The choice is house-wide, so this tab swaps the two
// Guide faces and the desktop companion at once; the server returns the
// rendered rig, so the swap needs no reload. Shared by the character
// picker and the Shuffle cadence picker: a reply whose resolved character
// is the one already showing only re-arms the slot watcher at the new
// cadence instead of replaying a transition to the same face.
/* The style picker only appears where switching it changes the painting,
   and each option only where that tier exists for the character on the
   glass (Cartoon always; Semi-realistic and Realistic per character). */
function guideStyleRowSync(win, hasSemi, hasReal) {
	guideSelect(win, '#health_guide_style_row').toggle(!!(hasSemi || hasReal));
	guideSelect(win, '#health_guide_character_style option').each(function() {
		var v = $(this).attr('value');
		$(this).prop('hidden', (v === 'semi-realistic' && !hasSemi) || (v === 'realistic' && !hasReal));
	});
}

function healthGuideCharacterApply(win, r) {
	if (!r || !r.ok || !r.html) { return; }
	var companion = $('#thejawn_companion');
	var swapCount = (window.__jawnosHealthFaceSwaps || 0) + 1;
	window.__jawnosHealthFaceSwaps = swapCount;
	var moodNow = guideSelect(win, '#health_guide_face svg').attr('data-mood') || 'calm';
	var minutesNow = parseFloat(guideSelect(win, '#health_guide_shuffle_minutes').val()) || r.minutes || 720;
	var transitionNow = String(guideSelect(win, '#health_guide_transition').val()
		|| r.transition || companion.attr('data-character-transition') || 'shuffle').toLowerCase();
	var fx = 'poof';
	if (typeof thejawnFaceTransitionForChoice === 'function') {
		fx = thejawnFaceTransitionForChoice(transitionNow, swapCount);
	}
	else if (transitionNow === 'none') { fx = 'none'; }
	else if (typeof THEJAWN_FACE_TRANSITIONS !== 'undefined' && THEJAWN_FACE_TRANSITIONS.length) {
		fx = THEJAWN_FACE_TRANSITIONS[swapCount % THEJAWN_FACE_TRANSITIONS.length];
	}
	var swapOpts = { mood: moodNow, daily: true, shuffle: (r.value || '') === 'shuffle', shuffleMinutes: minutesNow, transition: transitionNow };
	var faceSvgs = [];
	guideSelect(win, '#health_guide_face svg, #health_guide_room_face svg').each(function() { faceSvgs.push(this); });
	var followApp = (typeof thejawnCompanionFollowApp === 'function');
	var compSvg = companion.length ? companion.find('svg').first()[0] : null;
	/* The character style (Cartoon or Semi-realistic) is part of what is on
	   the glass: changing it re-renders the same character, so the same-id
	   shortcut below must not skip the swap. */
	var styleNow = (r.style && typeof r.style === 'string') ? r.style : '';
	var prevStyle = guideSelect(win, '#health_guide_face, #health_guide_room_face').first().attr('data-character-style') || 'cartoon';
	var styleChanged = !!(styleNow && styleNow !== prevStyle);
	var compStyle = companion.attr('data-character-style') || 'cartoon';
	var compStyleChanged = !!(styleNow && styleNow !== compStyle);
	if (companion.length) {
		companion.attr('data-character-choice', r.value || '');
		companion.attr('data-shuffle-minutes', minutesNow);
		companion.attr('data-character-transition', transitionNow);
		/* When the front app owns the companion face, leave its style
		   attribute alone: the forced follow fetch below compares the
		   server's style against that attribute to decide whether to
		   adopt, and pre-setting it here made a style-only change look
		   already adopted - the floating face kept the old painting. */
		if (styleNow && !followApp) { companion.attr('data-character-style', styleNow); }
	}
	guideSelect(win, '#health_guide_face, #health_guide_room_face').attr('data-shuffle-minutes', minutesNow);
	guideSelect(win, '#health_guide_face, #health_guide_room_face').attr('data-character-transition', transitionNow);
	if (r.transition) { guideSelect(win, '#health_guide_transition').val(String(r.transition).toLowerCase()); }
	if (r.relocate_transition !== undefined) {
		var relocateNow = r.relocate_transition ? 1 : 0;
		guideSelect(win, '#health_guide_relocate_transition').prop('checked', !!relocateNow);
		guideSelect(win, '#health_guide_face, #health_guide_room_face, #thejawn_companion').attr('data-relocate-transition', String(relocateNow));
	}
	if (styleNow) { guideSelect(win, '#health_guide_face, #health_guide_room_face').attr('data-character-style', styleNow); }
	var styleNote = guideSelect(win, '#health_guide_style_note');
	if (styleNow === 'semi-realistic') { styleNote.removeAttr('hidden'); }
	else if (styleNow) { styleNote.attr('hidden', 'hidden'); }
	/* The style picker only appears for a character that actually has
	   semi-realistic art; elsewhere switching it changed nothing. */
	if (r.has_semi !== undefined || r.has_realistic !== undefined) {
		guideStyleRowSync(win, r.has_semi, r.has_realistic);
		if (!r.has_semi && !r.has_realistic) { styleNote.attr('hidden', 'hidden'); }
	}
	if (r.id) { guideSelect(win, '#health_guide_room_face').attr('data-character', r.id); }
	if (typeof thejawnFaceSwapAndMount === 'function') {
		faceSvgs.concat((compSvg && !followApp) ? [compSvg] : []).forEach(function(svg) {
			var current = svg.getAttribute('data-character') || '';
			var sameStyle = (svg === compSvg) ? !compStyleChanged : !styleChanged;
			if (r.id && current === r.id && sameStyle && svg.__thejawnFace && svg.__thejawnFace.opts) {
				svg.__thejawnFace.opts.shuffleMinutes = minutesNow;
				if (typeof thejawnFaceShuffleSlot === 'function') {
					svg.__thejawnFace.shuffleSlot = thejawnFaceShuffleSlot(Date.now(), minutesNow);
				}
			} else {
				thejawnFaceSwapAndMount(svg, r.html, fx, swapOpts);
			}
		});
	} else {
		guideSelect(win, '#health_guide_face').html(r.html);
		guideSelect(win, '#health_guide_room_face').html(r.html);
		if (companion.length) {
			/* The canvas backend wraps the rig in .thejawn-face-canvas-host;
			   replace the whole host so no stale canvas survives the swap. */
			var oldWrap = companion.find('.thejawn-face-canvas-host').first();
			if (oldWrap.length) { oldWrap.replaceWith(r.html); }
			else {
				var oldSvg = companion.find('svg').first();
				if (oldSvg.length) { oldSvg.replaceWith(r.html); }
				else { companion.prepend(r.html); }
			}
			if (typeof thejawnCompanionMountFace === 'function') { thejawnCompanionMountFace(companion); }
			else if (typeof thejawnFaceMount === 'function') {
				var freshComp = companion.find('svg').first()[0];
				if (freshComp) {
					thejawnFaceMount(freshComp, {
						mood: moodNow, daily: true,
						shuffle: (r.value || '') === 'shuffle',
						shuffleMinutes: minutesNow,
						transition: transitionNow
					});
				}
			}
		}
		/* The fresh HTML carries a bare rig again; mount both Guide faces so
		   the canvas backend re-attaches even if the editor does not run. */
		if (typeof thejawnFaceMount === 'function') {
			guideSelect(win, '#health_guide_face svg, #health_guide_room_face svg').each(function() {
				thejawnFaceMount(this, {
					mood: moodNow, daily: true,
					shuffle: (r.value || '') === 'shuffle',
					shuffleMinutes: minutesNow,
					transition: transitionNow
				});
			});
		}
	}
	if (typeof healthGuideStageEnvironment === 'function') { healthGuideStageEnvironment(win); }
	if (!followApp && r.name && typeof thejawnCompanionApplyPersona === 'function') {
		thejawnCompanionApplyPersona({
			id: r.id || '', name: r.name, role: r.role || '',
			selfDescription: r.self_description || '',
			agenda: $.isArray(r.agenda) ? r.agenda : []
		});
	}
	else if (!followApp && companion.length && r.name) {
		companion.attr('aria-label', r.name);
		companion.find('.thejawn_persona_name').text(r.name);
		companion.find('.thejawn_bubble_input').attr('placeholder', guideT('Ask') + ' ' + r.name + '\u2026');
	}
	if (r.name) {
		guideSelect(win, '#health_guide_name').text(r.name);
		guideSelect(win, '#health_guide_speaking_name').text(r.name);
	}
	var role = guideSelect(win, '#health_guide_role');
	if (role.length) {
		if (r.role) { role.text(guideT('Helps with') + ': ' + r.role).removeAttr('hidden'); }
		else { role.text('').attr('hidden', 'hidden'); }
	}
	if (r.value === 'jawn') { guideSelect(win, '#health_guide_persona_hint').attr('hidden', 'hidden'); }
	else { guideSelect(win, '#health_guide_persona_hint').removeAttr('hidden'); }
	guideSelect(win, '#health_guide_shuffle_row').toggle(r.value === 'shuffle');
	if (typeof personaEditorFace === 'function') { personaEditorFace(moodNow); }
	if (followApp) { thejawnCompanionFollowApp(true); }
}

/* Shuffle's slot turns on its own: persona_face.js swaps the faces and
   announces the new speaking persona. The pill's name and part follow at
   once, and the stage moves to the new character's own place, exactly as the
   picker's reply does when a person chooses one by hand. */
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('jawnos:character-changed', function (e) {
		var data = e && e.detail;
		if (!data || !data.name) { return; }
		$('.wind[app="intelligence"]').each(function () {
			var win = $(this);
			if (!guideSelect(win, '#health_guide_face').length) { return; }
			guideSelect(win, '#health_guide_name').text(data.name);
			guideSelect(win, '#health_guide_speaking_name').text(data.name);
			var role = guideSelect(win, '#health_guide_role');
			if (role.length) {
				if (data.role) { role.text(guideT('Helps with') + ': ' + data.role).removeAttr('hidden'); }
				else { role.text('').attr('hidden', 'hidden'); }
			}
			if (data.id) { guideSelect(win, '#health_guide_room_face').attr('data-character', data.id); }
			if (data.hasSemi !== undefined || data.hasRealistic !== undefined) { guideStyleRowSync(win, data.hasSemi, data.hasRealistic); }
			if (typeof healthGuideStageEnvironment === 'function') { healthGuideStageEnvironment(win); }
		});
	});
}

$(document).on('change', '#health_guide_character', function() {
	var win = guideWindowFor(this);
	guidePost({ op: 'guide_character', value: $(this).val() || 'jawn' }, function(r) {
		healthGuideCharacterApply(win, r);
	}, win);
});

// The Guide's painted look: Cartoon (the storybook paintings) or
// Semi-realistic. House-wide like the character choice; the reply re-renders
// the same character in the chosen style (a character whose semi-realistic
// painting is not ready yet keeps its cartoon art) and the faces swap with
// the usual transition.
$(document).on('change', '#health_guide_character_style', function() {
	var win = guideWindowFor(this);
	var style = $(this).val() || 'cartoon';
	guidePost({ op: 'guide_character_style', value: style }, function(r) {
		if (r && r.ok) { healthGuideCharacterApply(win, r); }
	}, win);
});

// The switch that lets the front app choose the Guide's face and voice. On by
// default; turning it off hands the desktop back to the house choice at once.
$(document).on('change', '#health_guide_app_hosts', function() {
	var win = guideWindowFor(this);
	var on = $(this).is(':checked');
	guidePost({ op: 'app_hosts', value: on ? 'on' : 'off' }, function(r) {
		if (r && r.ok && typeof thejawnCompanionFollowApp === 'function') {
			thejawnCompanionFollowApp(true);
		}
	}, win);
});

// How often Shuffle changes character (5 minutes to 24 hours, house-wide).
// The reply re-renders the slot's character at the new cadence, so this
// tab swaps faces only if the cadence change already moved the slot.
$(document).on('change', '#health_guide_shuffle_minutes', function() {
	var win = guideWindowFor(this);
	guidePost({ op: 'guide_character_shuffle_minutes', value: $(this).val() || '720' }, function(r) {
		healthGuideCharacterApply(win, r);
	}, win);
});

/* Where the character-change transition comes from: Shuffle rotates the
   effects, None swaps at once, or one named effect plays every time. Stored
   house-wide, so the Guide faces, the desktop companion and the phone overlay
   all perform the same one. */
function guideTransitionApply(win, value) {
	var transition = String(value || 'shuffle').toLowerCase();
	guideSelect(win, '#health_guide_transition').val(transition);
	guideSelect(win, '#health_guide_face, #health_guide_room_face, #thejawn_companion')
		.attr('data-character-transition', transition);
	guideSelect(win, '#health_guide_face svg, #health_guide_room_face svg, #thejawn_companion svg').each(function() {
		if (this.__thejawnFace && this.__thejawnFace.opts) { this.__thejawnFace.opts.transition = transition; }
	});
	if (typeof thejawnVoiceLayoutPoke === 'function') { thejawnVoiceLayoutPoke(); }
}

$(document).on('change', '#health_guide_transition', function() {
	var win = guideWindowFor(this);
	var transition = $(this).val() || 'shuffle';
	guideTransitionApply(win, transition);
	guidePost({ op: 'guide_character_transition', value: transition }, function(r) {
		if (r && r.ok) { guideTransitionApply(win, r.value || transition); }
	}, win);
});

/* When the floating Guide moves to a new spot, play the chosen transition
   out at the old spot and in at the new one instead of gliding across. */
$(document).on('change', '#health_guide_relocate_transition', function() {
	var win = guideWindowFor(this);
	var on = $(this).is(':checked') ? 1 : 0;
	guideSelect(win, '#health_guide_face, #health_guide_room_face, #thejawn_companion')
		.attr('data-relocate-transition', String(on));
	if (typeof thejawnVoiceLayoutPoke === 'function') { thejawnVoiceLayoutPoke(); }
	guidePost({ op: 'guide_character_relocate_transition', value: on ? 'on' : 'off' }, function(r) {
		if (r && r.ok) {
			var v = r.value ? 1 : 0;
			guideSelect(win, '#health_guide_relocate_transition').prop('checked', !!v);
			guideSelect(win, '#health_guide_face, #health_guide_room_face, #thejawn_companion')
				.attr('data-relocate-transition', String(v));
			if (typeof thejawnVoiceLayoutPoke === 'function') { thejawnVoiceLayoutPoke(); }
		}
	}, win);
});


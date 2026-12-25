/* The Guide pill's editor. The panel is server-rendered; this collects the
   draft, posts it to the persona routes, and paints the reply. It never writes
   the database itself - every action goes through the Intelligence controller,
   which wraps the persona helpers. The Guide is house configuration, so the
   editor is not behind the Health media padlock; the persona's own grant check
   (the_jawn_may) still guards every write.

   The version list is embedded as JSON; a save makes a new draft, Promote makes
   one version active, and Revert activates an earlier one. The composed prompt
   block is previewed per surface, from the same resolver the Guide uses. */

var personaEditorVersions = [];
var personaEditorActive = '';

var personaEditorAxisNames = ['warmth', 'directness', 'humor', 'formality', 'verbosity', 'initiative'];

function personaEditorParseJson(id, fallback) {
	var el = document.getElementById(id);
	if (!el || !el.textContent) { return fallback; }
	try { return JSON.parse(el.textContent); } catch (e) { return fallback; }
}

function personaEditorFind(uuid) {
	if (!uuid) { return null; }
	for (var i = 0; i < personaEditorVersions.length; i++) {
		if (personaEditorVersions[i] && personaEditorVersions[i].uuid === uuid) {
			return personaEditorVersions[i];
		}
	}
	return null;
}

function personaEditorNote(text) {
	var el = $('#persona_note');
	if (el.length) { el.text(text || ''); }
}

function personaEditorFace(mood) {
	if (typeof thejawnFaceMount !== 'function') { return; }
	mood = mood || 'calm';
	/* Both Guide faces wear the chosen character's outfit: Jawn rotates one a
	   day, every other character wears one of its own (persona_face.js
	   thejawnFaceOutfitFor). The Now portrait keeps the doctor - he is with
	   the patient there. */
	var svgs = ['#health_guide_face svg', '#health_guide_room_face svg'];
	for (var i = 0; i < svgs.length; i++) {
		var svg = document.querySelector(svgs[i]);
		if (!svg) { continue; }
		var character = svg.getAttribute('data-character') || 'jawn';
		var outfit = (character === 'jawn')
			? ((typeof thejawnOutfitToday === 'function') ? thejawnOutfitToday() : 'doctor')
			: ((typeof thejawnFaceOutfitFor === 'function') ? thejawnFaceOutfitFor(svg) : (svg.getAttribute('data-default-outfit') || 'plain'));
		var choice = $(svg).closest('[data-character-choice]').attr('data-character-choice') || character;
		var shuffleMins = parseFloat($(svg).closest('[data-shuffle-minutes]').attr('data-shuffle-minutes')) || 720;
		var transition = $(svg).closest('[data-character-transition]').attr('data-character-transition') || 'shuffle';
		if (!svg.__thejawnFace) {
			thejawnFaceMount(svg, { mood: mood, outfit: outfit, daily: true, shuffle: choice === 'shuffle', shuffleMinutes: shuffleMins, transition: transition });
		} else if (svg.__thejawnFace.setMood) {
			svg.__thejawnFace.setMood(mood);
		}
		if (typeof thejawnFaceWatchShuffle === 'function') { thejawnFaceWatchShuffle(svg); }
	}
}

function personaEditorBuildSelect(wanted) {
	var sel = $('#persona_versions');
	if (!sel.length) { return; }
	var pick = wanted || personaEditorActive;
	var html = '';
	for (var i = 0; i < personaEditorVersions.length; i++) {
		var v = personaEditorVersions[i];
		if (!v || !v.uuid) { continue; }
		var status = v.status || 'draft';
		var selected = (v.uuid === pick) ? ' selected' : '';
		html += '<option value="' + guideEsc(v.uuid) + '" data-status="' + guideEsc(status) + '"' + selected + '>'
			+ 'v' + (parseInt(v.version, 10) || 0) + ' ' + guideEsc(status) + '</option>';
	}
	sel.html(html);
}

function personaEditorExamples(list) {
	var box = $('#persona_examples');
	if (!box.length) { return; }
	list = $.isArray(list) ? list : [];
	if (!list.length) { list = [ { yes: '', no: '' } ]; }
	var html = '';
	for (var i = 0; i < list.length; i++) {
		var pair = list[i] && typeof list[i] === 'object' ? list[i] : {};
		html += '<div class="health_persona_example">'
			+ '<input type="text" class="persona_example_yes" maxlength="400" placeholder="' + guideEsc(guideT('In this voice')) + '" value="' + guideEsc(pair.yes || '') + '">'
			+ '<input type="text" class="persona_example_no" maxlength="400" placeholder="' + guideEsc(guideT('Not this voice')) + '" value="' + guideEsc(pair.no || '') + '">'
			+ '</div>';
	}
	box.html(html);
}

function personaEditorFill(version) {
	if (!version || typeof version !== 'object') { return; }
	$('#persona_name').val(version.name || '');
	$('#persona_self_description').val(version.self_description || '');
	$('#persona_temperament').val(version.temperament || '');
	var axes = (version.axes && typeof version.axes === 'object') ? version.axes : {};
	for (var i = 0; i < personaEditorAxisNames.length; i++) {
		var axis = personaEditorAxisNames[i];
		var value = (typeof axes[axis] === 'number') ? axes[axis] : 0.5;
		$('#persona_axis_' + axis).val(value);
	}
	personaEditorExamples(version.examples || []);
	$('#persona_charter').val($.isArray(version.charter) ? version.charter.join('\n') : '');
	$('#persona_agenda').val($.isArray(version.agenda) ? version.agenda.join('\n') : '');
}

function personaEditorValues() {
	var values = {
		name: $.trim($('#persona_name').val() || ''),
		self_description: $('#persona_self_description').val() || '',
		temperament: $('#persona_temperament').val() || '',
		charter: $('#persona_charter').val() || '',
		agenda: $('#persona_agenda').val() || ''
	};
	var axes = {};
	for (var i = 0; i < personaEditorAxisNames.length; i++) {
		var axis = personaEditorAxisNames[i];
		var raw = parseFloat($('#persona_axis_' + axis).val());
		if (!isFinite(raw)) { raw = 0.5; }
		axes[axis] = raw;
		values['axis_' + axis] = raw;
	}
	var examples = [];
	$('#persona_examples .health_persona_example').each(function() {
		var yes = $.trim($(this).find('.persona_example_yes').val() || '');
		var no = $.trim($(this).find('.persona_example_no').val() || '');
		if (yes && no) { examples.push({ yes: yes, no: no }); }
	});
	values.examples = JSON.stringify(examples);
	return values;
}

function personaEditorPost(path, data, done) {
	data = data || {};
	data.device_uuid = (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '';
	data.browser_tab_id = (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '';
	$.post('/manager/intelligence/persona' + path, data, function(reply) {
		if (typeof done === 'function') { done(reply || {}); }
	}, 'json');
}

function personaEditorWords(state) {
	if (!state || typeof state !== 'object') { return; }
	var persona = (state.persona && typeof state.persona === 'object') ? state.persona : {};
	/* A selected character wears its own name; the editor still tunes the House
	   persona underneath it. */
	var speaking = $('#health_guide_speaking_name').text();
	if (speaking) { $('#health_guide_name').text(speaking); }
	else if (persona.name) { $('#health_guide_name').text(persona.name); }
	if (state.mood) {
		$('#health_guide_mood').text(state.mood);
		$('#health_guide_face').attr('data-mood', state.mood);
		$('#health_guide_room_face').attr('data-mood', state.mood);
		personaEditorFace(state.mood);
	}
	var doing = state.doing || persona.self_description || '';
	if (doing) { $('#health_guide_doing').text(doing); }
}

function personaEditorRefreshFrom(state, wanted) {
	if (!state || typeof state !== 'object') { return; }
	if ($.isArray(state.versions)) {
		personaEditorVersions = state.versions;
		personaEditorActive = state.active_uuid || personaEditorActive;
		personaEditorBuildSelect(wanted || personaEditorActive);
	}
	personaEditorWords(state);
}

function personaEditorShowPreview(surfaces) {
	var box = $('#persona_preview_out');
	if (!box.length) { return; }
	var order = ['guide', 'associate', 'voice', 'peer', 'wrist', 'pen_solo'];
	var labels = { pen_solo: 'Pen, one to one' };
	var html = '';
	for (var i = 0; i < order.length; i++) {
		var name = order[i];
		html += '<h4>' + guideEsc(guideT(labels[name] || name)) + '</h4>' + guideEsc((surfaces && surfaces[name]) || '');
	}
	box.html(html).removeAttr('hidden');
}

function personaEditorFillSelected() {
	var version = personaEditorFind($('#persona_versions').val() || '');
	if (version) { personaEditorFill(version); }
}

function personaEditorInit() {
	var root = $('#intelligence_guide');
	if (!root.length) { return; }
	personaEditorFace($('#health_guide_face').attr('data-mood') || 'calm');
	/* A reload of the Guide section replaces the editor markup, so every call
	   re-reads the embedded versions and refills the fields. The bindings are
	   delegated, so re-running this does not double them. */
	personaEditorVersions = personaEditorParseJson('health_persona_versions_json', []);
	if (!$.isArray(personaEditorVersions)) { personaEditorVersions = []; }
	personaEditorActive = personaEditorParseJson('health_persona_active_json', '');
	if (typeof personaEditorActive !== 'string') { personaEditorActive = ''; }
	personaEditorBuildSelect(personaEditorActive);
	var active = personaEditorFind(personaEditorActive);
	if (active) { personaEditorFill(active); }
}

$(document).on('change', '#persona_versions', function() {
	var version = personaEditorFind($(this).val() || '');
	if (version) { personaEditorFill(version); }
});

$(document).on('click', '#persona_example_add', function() {
	var html = '<div class="health_persona_example">'
		+ '<input type="text" class="persona_example_yes" maxlength="400" placeholder="' + guideEsc(guideT('In this voice')) + '" value="">'
		+ '<input type="text" class="persona_example_no" maxlength="400" placeholder="' + guideEsc(guideT('Not this voice')) + '" value="">'
		+ '</div>';
	$('#persona_examples').append(html);
});

$(document).on('click', '#persona_save', function() {
	var values = personaEditorValues();
	if (!values.name) {
		personaEditorNote(guideT('The persona needs a name.'));
		return;
	}
	personaEditorPost('/save', values, function(reply) {
		if (!reply.ok) {
			personaEditorNote(reply.error || guideT('The draft could not be saved.'));
			return;
		}
		personaEditorNote(guideT('Draft saved.'));
		personaEditorRefreshFrom(reply.state, reply.uuid || '');
		var saved = personaEditorFind(reply.uuid || '');
		if (saved) { personaEditorFill(saved); }
	});
});

$(document).on('click', '#persona_preview', function() {
	personaEditorPost('/preview', personaEditorValues(), function(reply) {
		if (!reply.ok) {
			personaEditorNote(reply.error || guideT('The preview could not be built.'));
			return;
		}
		personaEditorNote('');
		personaEditorShowPreview(reply.surfaces || {});
	});
});

$(document).on('click', '#persona_promote', function() {
	var uuid = $('#persona_versions').val() || '';
	if (!uuid) {
		personaEditorNote(guideT('Save a draft first.'));
		return;
	}
	personaEditorPost('/promote', { uuid: uuid }, function(reply) {
		if (!reply.ok) {
			personaEditorNote(reply.error || guideT('The version could not be promoted.'));
			return;
		}
		personaEditorNote(guideT('Promoted.'));
		personaEditorRefreshFrom(reply.state, reply.uuid || uuid);
		personaEditorFillSelected();
	});
});

$(document).on('click', '#persona_revert', function() {
	personaEditorPost('/revert', { uuid: $('#persona_versions').val() || '' }, function(reply) {
		if (!reply.ok) {
			personaEditorNote(reply.error || guideT('No earlier version could be restored.'));
			return;
		}
		personaEditorNote(guideT('Reverted.'));
		personaEditorRefreshFrom(reply.state, reply.uuid || '');
		personaEditorFillSelected();
	});
});

// The helper and guardian grants share the Guide route: the server checks the
// principal and the grant, saves the row and returns the active list. A section
// reload redraws the table with the grantee's name and role.
$(document).on('click', '#persona_grant_add', function() {
	if (typeof guidePost !== 'function') { return; }
	guidePost({
		op: 'persona_grant_add',
		grantee: $('#persona_grant_person').val() || '',
		role: $('#persona_grant_role').val() || 'helper'
	}, function(reply) {
		if (reply && reply.ok) {
			if (typeof guideFetch === 'function') { guideFetch(); }
		} else if (reply && reply.error) {
			personaEditorNote(reply.error);
		}
	});
});

$(document).on('click', '.persona_grant_revoke', function() {
	if (typeof guidePost !== 'function') { return; }
	guidePost({ op: 'persona_grant_revoke', uuid: $(this).attr('data-uuid') || '' }, function(reply) {
		if (reply && reply.ok && typeof guideFetch === 'function') { guideFetch(); }
	});
});

// Design projects (Studio-style library) and the two collapsible rails (slice
// for the owner layout request). A saved design project is a named document
// plus the shared Marker session it came from, stored through
// /manager/design/project/save and listed by /manager/design/projects. The
// Open dialog and the right-rail Projects group both read the same list; Open
// loads a project through /manager/design/project/load, Delete confirms through
// /manager/design/project/delete, and Save project updates the current project.

var designProjectState = {
	projects: [],
	current: '',
	busy: false,
	returnFocus: null
};

function designProjectT(text) {
	return (typeof designT === 'function') ? designT(text) : String(text || '');
}

function designProjectEscape(value) {
	if (typeof designEscape === 'function') { return designEscape(value); }
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designProjectTime(timestamp) {
	var ts = Number(timestamp);
	if (!ts || !isFinite(ts)) { return ''; }
	if (ts < 1000000000000) { ts = ts * 1000; }
	if (typeof fixedTimeString === 'function') { return fixedTimeString(ts); }
	return new Date(ts).toLocaleString();
}

function designProjectSet(uuid) {
	designProjectState.current = uuid || '';
	var input = document.getElementById('design_project');
	if (input) { input.value = designProjectState.current; }
}

function designProjectsRender() {
	var list = designProjectState.projects || [];
	var rail = document.getElementById('design_projects');
	if (rail) {
		var html = '';
		if (!list.length) {
			html = '<div class="design_hint_line">' + designProjectEscape(designProjectT('No saved design projects yet.')) + '</div>';
		}
		else {
			list.forEach(function (project) {
				var uuid = designProjectEscape(project.uuid || '');
				var name = designProjectEscape(project.name || project.uuid || '');
				html += '<div class="design_project_row" data-uuid="' + uuid + '">';
				html += '<button class="button design_project_open_button hover" data-uuid="' + uuid + '" hint="' + designProjectEscape(designProjectT('Open this design project')) + '">' + name + '</button>';
				var del_label = designProjectT('Delete this design project');
				html += '<button class="button design_project_delete hover" data-uuid="' + uuid + '" aria-label="' + designProjectEscape(del_label) + '" title="' + designProjectEscape(del_label) + '" hint="' + designProjectEscape(del_label) + '">&#10005;</button>';
				html += '</div>';
			});
		}
		rail.innerHTML = html;
	}
	var dialog_list = document.getElementById('design_projects_list');
	if (dialog_list) {
		var dhtml = '';
		if (!list.length) {
			dhtml = '<p class="design_dialog_empty">' + designProjectEscape(designProjectT('There are no saved design projects yet.')) + '</p>';
		}
		else {
			list.forEach(function (project) {
				var uuid = designProjectEscape(project.uuid || '');
				var name = designProjectEscape(project.name || project.uuid || '');
				dhtml += '<button class="button design_open_row hover" data-uuid="' + uuid + '" hint="' + designProjectEscape(designProjectT('Open this design project')) + '">';
				dhtml += '<span class="design_open_name">' + name + '</span>';
				dhtml += '<span class="design_open_time design_project_time">' + designProjectEscape(designProjectTime(project.timestamp || project.server_time)) + '</span>';
				dhtml += '</button>';
			});
		}
		dialog_list.innerHTML = dhtml;
	}
}

function designProjectsRefresh(done) {
	$.ajax({
		url: '/manager/design/projects',
		type: 'GET',
		dataType: 'json',
		success: function (response) {
			if (response && response.ok && $.isArray(response.projects)) {
				designProjectState.projects = response.projects;
			}
			designProjectsRender();
			if (typeof done === 'function') { done(response || {}); }
		},
		error: function () {
			if (typeof done === 'function') { done({ ok: 0 }); }
		}
	});
}

function designProjectsDialogShow() {
	var dialog = $('#design_projects_dialog');
	if (!dialog.length) { return; }
	designProjectState.returnFocus = document.getElementById('design_project_open');
	dialog.attr('aria-hidden', 'false').show();
	$('#design_project_open').attr('aria-expanded', 'true');
	designProjectsRefresh(function () {
		var first = dialog.find('.design_open_row').first();
		if (first.length) { first.focus(); }
		else { $('#design_projects_close').focus(); }
	});
}

function designProjectsDialogHide() {
	var dialog = $('#design_projects_dialog');
	if (!dialog.length || !dialog.is(':visible')) { return; }
	dialog.attr('aria-hidden', 'true').hide();
	$('#design_project_open').attr('aria-expanded', 'false');
	var back = designProjectState.returnFocus;
	designProjectState.returnFocus = null;
	if (back && back.focus && document.body.contains(back)) { back.focus(); }
	else { var trigger = document.getElementById('design_project_open'); if (trigger) { trigger.focus(); } }
}

function designProjectSave() {
	if (designProjectState.busy) { return; }
	var doc = designCollectDoc();
	var name = ($('#design_name').val() || doc.name || '').trim();
	if (!name) {
		if (typeof jawnosPrompt === 'function') {
			jawnosPrompt(designProjectT('Design project name'), '', function (typed) {
				if (!typed) { return; }
				$('#design_name').val(typed);
				designProjectSave();
			});
			return;
		}
		designStatus(designProjectT('Type a name for the design project first.'));
		return;
	}
	doc.name = name;
	designProjectState.busy = true;
	designStatus(designProjectT('Saving project…'));
	$.ajax({
		url: '/manager/design/project/save',
		type: 'POST',
		dataType: 'json',
		data: {
			uuid: designProjectState.current || '',
			name: name,
			document: JSON.stringify(doc),
			session_uuid: designSession(),
			timestamp: Date.now()
		},
		success: function (response) {
			designProjectState.busy = false;
			if (!response || !response.ok) {
				designStatus((response && (response.message || response.error)) || designProjectT('Could not save the project.'));
				return;
			}
			designProjectSet(response.uuid || '');
			if (response.document) { designState.doc = response.document; }
			if (response.session_uuid !== undefined || response.session !== undefined) {
				designSetSession(response.session_uuid || response.session || '');
			}
			if ($.isArray(response.projects)) {
				designProjectState.projects = response.projects;
				designProjectsRender();
			}
			else {
				designProjectsRefresh();
			}
			designSyncBar();
			designStatus(designProjectT('Project saved.'));
		},
		error: function () {
			designProjectState.busy = false;
			designStatus(designProjectT('Could not save the project.'));
		}
	});
}

function designProjectOpen(uuid) {
	if (!uuid || designProjectState.busy) { return; }
	designProjectState.busy = true;
	designStatus(designProjectT('Opening project…'));
	$.ajax({
		url: '/manager/design/project/load',
		type: 'GET',
		dataType: 'json',
		data: { uuid: uuid },
		success: function (response) {
			designProjectState.busy = false;
			if (!response || !response.ok) {
				designStatus((response && (response.message || response.error)) || designProjectT('Could not open the project.'));
				return;
			}
			designApplyLoaded({
				document: response.document,
				layers: response.layers || [],
				session: response.session_uuid || response.session || ''
			});
			designSetSession(response.session_uuid || response.session || '');
			designProjectSet(response.uuid || uuid);
			designProjectsDialogHide();
			designStatus(designProjectT('Opened project.'));
		},
		error: function () {
			designProjectState.busy = false;
			designStatus(designProjectT('Could not open the project.'));
		}
	});
}

function designProjectDelete(uuid) {
	if (!uuid) { return; }
	var run = function () {
		$.ajax({
			url: '/manager/design/project/delete',
			type: 'POST',
			dataType: 'json',
			data: { uuid: uuid },
			success: function (response) {
				if (!response || !response.ok) {
					designStatus((response && (response.message || response.error)) || designProjectT('Could not delete the project.'));
					return;
				}
				if (designProjectState.current === uuid) { designProjectSet(''); }
				if ($.isArray(response.projects)) {
					designProjectState.projects = response.projects;
					designProjectsRender();
				}
				else {
					designProjectsRefresh();
				}
				designStatus(designProjectT('Project deleted.'));
			},
			error: function () { designStatus(designProjectT('Could not delete the project.')); }
		});
	};
	if (typeof jawnosConfirm === 'function') {
		jawnosConfirm(designProjectT('Delete this design project?'), run);
	}
	else {
		run();
	}
}

function designRailHidden(rail) {
	try { return localStorage.getItem('design_rail_hidden_' + rail) === 'on'; }
	catch (e) { return false; }
}

function designRailsApply() {
	var left = designRailHidden('left');
	var right = designRailHidden('right');
	$('#design_rail').attr('data-hidden', left ? 'yes' : '');
	$('#design_toolbox_show').toggle(left);
	$('#design_toolbox_hide, #design_toolbox_show').attr('aria-expanded', left ? 'false' : 'true');
	$('#design_rail_right').attr('data-hidden', right ? 'yes' : '');
	$('#design_rail_right_show').toggle(right);
	$('#design_rail_right_hide, #design_rail_right_show').attr('aria-expanded', right ? 'false' : 'true');
	if (typeof designDrawSketch === 'function') {
		try { designDrawSketch(); } catch (e) { /* repaint on next edit */ }
	}
}

function designRailToggle(hidden, rail) {
	rail = rail || 'left';
	try { localStorage.setItem('design_rail_hidden_' + rail, hidden ? 'on' : 'off'); }
	catch (e) { /* storage unavailable */ }
	designRailsApply();
}

function designProjectsInit() {
	if (!$('#design').length) { return; }
	var current = $('#design_project').val() || '';
	designProjectSet(current);
	$('#design_project_open').attr('aria-expanded', 'false');
	$('#design_projects_dialog').attr('aria-hidden', 'true');
	designRailsApply();
	designProjectsRefresh();
}

$(document).on('click', '#design_project_save', function () { designProjectSave(); });
$(document).on('click', '#design_project_open', function (e) { e.preventDefault(); designProjectsDialogShow(); });
$(document).on('click', '#design_projects_close', function () { designProjectsDialogHide(); });
$(document).on('click', '#design_projects_dialog .design_open_row', function () {
	var uuid = $(this).attr('data-uuid');
	designProjectsDialogHide();
	if (uuid) { designProjectOpen(uuid); }
});
$(document).on('click', '.design_project_open_button', function () {
	var uuid = $(this).attr('data-uuid');
	if (uuid) { designProjectOpen(uuid); }
});
$(document).on('click', '.design_project_delete', function (e) {
	e.stopPropagation();
	designProjectDelete($(this).attr('data-uuid'));
});
$(document).on('keydown', function (e) {
	var dialog = $('#design_projects_dialog');
	var open = dialog.length && dialog.is(':visible');
	if (e.key === 'Escape' || e.keyCode === 27) {
		if (open) { e.preventDefault(); designProjectsDialogHide(); }
		return;
	}
	if (!open) { return; }
	if (e.key === 'Tab') {
		var buttons = dialog.find('button:visible').filter(function () { return !$(this).prop('disabled'); });
		if (!buttons.length) { e.preventDefault(); return; }
		var first = buttons.get(0);
		var last = buttons.get(buttons.length - 1);
		if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus(); }
		else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus(); }
		return;
	}
	if (e.key === 'ArrowDown' || e.key === 'ArrowUp' || e.key === 'Home' || e.key === 'End') {
		if (!$(document.activeElement).closest('#design_projects_dialog').length) { return; }
		var rows = dialog.find('.design_open_row:visible');
		if (!rows.length) { return; }
		e.preventDefault();
		var i = rows.index(document.activeElement);
		var next = i;
		if (e.key === 'ArrowDown') { next = i < 0 ? 0 : (i + 1) % rows.length; }
		else if (e.key === 'ArrowUp') { next = i <= 0 ? rows.length - 1 : i - 1; }
		else if (e.key === 'Home') { next = 0; }
		else { next = rows.length - 1; }
		rows.eq(next).focus();
	}
});
$(document).on('pointerdown', function (e) {
	var dialog = $('#design_projects_dialog');
	if (!dialog.length || !dialog.is(':visible')) { return; }
	if ($(e.target).closest('#design_projects_dialog, #design_project_open').length) { return; }
	designProjectsDialogHide();
});
$(document).on('click', '#design_toolbox_hide', function () { designRailToggle(true, 'left'); $('#design_toolbox_show').focus(); });
$(document).on('click', '#design_toolbox_show', function () { designRailToggle(false, 'left'); $('#design_toolbox_hide').focus(); });
$(document).on('click', '#design_rail_right_hide', function () { designRailToggle(true, 'right'); $('#design_rail_right_show').focus(); });
$(document).on('click', '#design_rail_right_show', function () { designRailToggle(false, 'right'); $('#design_rail_right_hide').focus(); });

if (typeof designInit === 'function' && !designInit.designProjectsWrapped) {
	var _designProjectsBaseInit = designInit;
	designInit = function () {
		var out = _designProjectsBaseInit.apply(this, arguments);
		designProjectsInit();
		return out;
	};
	designInit.designProjectsWrapped = true;
}
if (typeof $ === 'function') {
	$(function () { if ($('#design').length) { designProjectsInit(); } });
}

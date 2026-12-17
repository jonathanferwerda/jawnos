package JawnOS::Routes::manager_configure4;

use strict;
use warnings;

sub routes {
	return (
	[17823, 'post', '/manager/configure/packaging/save', 'action_17823'],
	[17845, 'post', '/manager/configure/packaging/suggest', 'action_17845'],
	[17880, 'post', '/manager/configure/packaging/delete', 'action_17880'],
	[18883, 'post', '/manager/configure/colour_update', 'action_18883'],
	[18904, 'get', '/manager/configure/appointment_list', 'action_18904'],
	[18905, 'post', '/manager/configure/appointment_activity', 'action_18905'],
	[18921, 'get', '/manager/configure/appointment_display', 'action_18921'],
	[18970, 'post', '/manager/configure/permissions', 'action_18970'],
	[19004, 'get', '/manager/configure', 'action_19004'],
	[19033, 'post', '/manager/configure', 'action_19033'],
	[19179, 'any', '/manager/configure/system_list', 'action_19179'],
	[19216, 'post', '/manager/configure/sys_setting', 'action_19216'],
	[19225, 'post', '/manager/configure/system_monitor', 'action_19225'],
	[19236, 'get', '/manager/configure/utility_controller', 'action_19236'],
	[19245, 'post', '/manager/configure/utility_controller/save', 'action_19245'],
	[19305, 'post', '/manager/configure/utility_pools/save', 'action_19305'],
	[19355, 'post', '/manager/configure/utility_batch_group/save', 'action_19355'],
	[19387, 'get', '/manager/configure/restore_list', 'action_19387'],
	[19400, 'post', '/manager/configure/where_audit/run', 'action_19400'],
	[19401, 'post', '/manager/configure/guide_audit/run', 'action_19401'],
	[19402, 'post', '/manager/configure/persona_audit/run', 'action_19402'],
	[19403, 'post', '/manager/configure/refresh_rate/run', 'action_19403'],
	[19404, 'post', '/manager/configure/semantic_index/run', 'action_19404'],
	[19405, 'get', '/manager/configure/semantic_index/status', 'action_19405'],
	[19407, 'post', '/manager/configure/coding_tools_audit/run', 'action_19407'],
	[19408, 'post', '/manager/configure/pen_cache/reset', 'action_19408'],
	[19422, 'post', '/manager/configure/utility_controller/peer', 'action_19422'],
	[19440, 'post', '/manager/configure/ollama_cloud', 'action_19440'],
	[19441, 'get', '/manager/configure/accessibility', 'action_19441'],
	[19442, 'post', '/manager/configure/accessibility/save', 'action_19442'],
	[19443, 'post', '/manager/configure/accessibility/peer', 'action_19443'],
	[19444, 'post', '/manager/configure/accessibility/probe', 'action_19444'],
	[19445, 'post', '/manager/configure/accessibility/open_settings', 'action_19445'],
	[19446, 'post', '/manager/configure/accessibility/read_aloud', 'action_19446'],
	[19447, 'get', '/manager/configure/accessibility/computer_sensors', 'action_19447'],
	[60001, 'post', '/manager/vacation/start', 'action_60001'],
	[60002, 'post', '/manager/vacation/end', 'action_60002'],
	[60003, 'post', '/manager/vacation/cancel', 'action_60003'],
	[60004, 'post', '/manager/vacation/detect', 'action_60004'],
	[60005, 'post', '/manager/vacation/proposal', 'action_60005'],
	[60006, 'post', '/manager/vacation/presence', 'action_60006'],
	);
}

1;

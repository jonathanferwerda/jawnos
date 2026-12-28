package JawnOS::Routes::manager_misc13;

use strict;
use warnings;

sub routes {
	return (
	[42585, 'get', '/manager/say_it', 'action_42585'],
	[42985, 'post', '/manager/teletype/enable_tty', 'action_42985'],
	[43001, 'get', '/manager/teletype/wifi_update', 'action_43001'],
	[43028, 'post', '/manager/teletype/appearance', 'action_43028'],
	[43050, 'post', '/manager/teletype/wifi_config', 'action_43050'],
	[43067, 'post', '/manager/teletype/wifi_update', 'action_43067'],
	[43851, 'post', '/manager/ble/relay', 'action_43851'],
	[44615, 'get', '/manager/past_life_recall', 'action_44615'],
	[44680, 'get', '/manager/marker', 'action_44680'],
	[44701, 'post', '/manager/snapshot_save', 'action_44701'],
	[44729, 'post', '/manager/marker/save', 'action_44729'],
	[44767, 'post', '/manager/marker/delete', 'action_44767'],
	[44779, 'get', '/manager/marker/gallery', 'action_44779'],
	[44844, 'post', '/manager/marker/session/save', 'action_44844'],
	[44850, 'post', '/manager/marker/ai/edit', 'action_44850'],
	[44851, 'post', '/manager/marker/ai/ask', 'action_44851'],
	[44852, 'get', '/manager/marker/ai/models', 'action_44852'],
	[44853, 'get', '/manager/marker/ai/toolkit', 'action_44853'],
	[44868, 'get', '/manager/marker/session/list', 'action_44868'],
	[44874, 'get', '/manager/marker/session/load', 'action_44874'],
	[44881, 'post', '/manager/marker/session/delete', 'action_44881'],
	[44889, 'post', '/manager/room_namer', 'action_44889'],
	[44905, 'get', '/manager/marker/appointments', 'action_44905'],
	[44901, 'post', '/manager/new_room', 'action_44901'],
	[44913, 'get', '/manager/update_database', 'action_44913'],
	[44922, 'get', '/manager/version', 'action_44922'],
	[45064, 'get', '/manager/health', 'action_45064'],
	[45074, 'post', '/manager/health_report', 'action_45074'],
	[45121, 'post', '/manager/available', 'action_45121'],
	[45122, 'post', '/manager/relay/hold', 'action_45122'],
	[45146, 'post', '/manager/address_report', 'action_45146'],
	[45147, 'post', '/manager/address_directory', 'action_45147'],
	[45148, 'get', '/manager/address_lookup', 'action_45148'],
	[45150, 'get', '/manager/health/page', 'action_45150'],
	[45199, 'post', '/manager/setting_setter', 'action_45199'],
	[45278, 'get', '/manager/setting_grabber', 'action_45278'],
	[1268, 'get', '/manager/settings/read', 'action_1268'],
	[45284, 'post', '/manager/setting_deleter', 'action_45284'],
	[45290, 'get', '/manager/settings_grabber', 'action_45290'],
	[45301, 'get', '/manager/shell/rooms', 'action_45301'],
	[45302, 'get', '/manager/shell/machines', 'action_45302'],
	[45303, 'get', '/manager/shell/workspace_house', 'action_45303'],
	[45304, 'post', '/manager/shell/workspace_desk', 'action_45304'],
	[45305, 'post', '/manager/shell/workspace_roster', 'action_45305'],
	[45306, 'get', '/manager/shell/workspace_status', 'action_45306'],
	[45410, 'post', '/manager/volume', 'action_45410'],
	);
}

1;

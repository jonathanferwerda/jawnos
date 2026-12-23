package JawnOS::Routes::manager_misc10;

use strict;
use warnings;

sub routes {
	return (
	[30882, 'post', '/manager/ide/folder_toggle', 'action_30882'],
	[30894, 'post', '/manager/ide/file_create', 'action_30894'],
	[30901, 'post', '/manager/ide/file_delete', 'action_30901'],
	[30917, 'get', '/manager/ide/file_open', 'action_30917'],
	[30999, 'post', '/manager/ide/file_close', 'action_30999'],
	[31008, 'post', '/manager/ide/save', 'action_31008'],
	[31017, 'get', '/manager/mailbox', 'action_31017'],
	[31030, 'get', '/manager/email', 'action_31030'],
	[31042, 'get', '/manager/chat', 'action_31042'],
	[31046, 'get', '/manager/chat/search', 'action_31046'],
	[31047, 'get', '/manager/chat/people', 'action_31047'],
	[31048, 'post', '/manager/chat/assign', 'action_31048'],
	[31062, 'get', '/manager/junderground/config', 'action_31062'],
	[31076, 'post', '/manager/junderground/config', 'action_31076'],
	[31088, 'post', '/manager/junderground/register', 'action_31088'],
	[31093, 'post', '/manager/junderground/dial', 'action_31093'],
	[31099, 'post', '/manager/junderground/room', 'action_31099'],
	[31105, 'post', '/manager/junderground/join', 'action_31105'],
	[31111, 'post', '/manager/junderground/leave', 'action_31111'],
	[31119, 'post', '/manager/junderground/friend', 'action_31119'],
	[31150, 'post', '/manager/junderground/translate', 'action_31150'],
	[32799, 'get', '/manager/apps/search', 'action_32799'],
	[32830, 'get', '/manager/home_plates', 'action_32830'],
	[34484, 'get', '/manager/handbook', 'action_34484'],
	[34485, 'get', '/manager/handbook/evaluate', 'action_34485'],
	[34525, 'post', '/manager/handbook/journal', 'action_34525'],
	[34561, 'post', '/manager/handbook/journal/forget', 'action_34561'],
	[34562, 'post', '/manager/handbook/messages/toggle', 'action_34562'],
	[34563, 'post', '/manager/handbook/messages/forget', 'action_34563'],
	[34564, 'post', '/manager/handbook/messages/learn', 'action_34564'],
	[34548, 'post', '/manager/handbook/plant', 'action_34548'],
	[34560, 'post', '/manager/handbook/device', 'action_34560'],
	[34739, 'post', '/manager/dictate', 'action_34739'],
	[34966, 'post', '/manager/translate', 'action_34966'],
	[34998, 'get', '/manager/translate/text', 'action_34998'],
	[34997, 'get', '/manager/translate/languages', 'action_34997'],
	[35584, 'get', '/manager/resolve', 'action_35584'],
	[35592, 'post', '/manager/resolve/alias', 'action_35592'],
	[35597, 'post', '/manager/resolve/alias/remove', 'action_35597'],
	[35739, 'post', '/manager/remote_command', 'action_35739'],
	[35774, 'post', '/manager/remote_command/send', 'action_35774'],
	[73801, 'get', '/manager/display/machines', 'action_73801'],
	[73802, 'post', '/manager/display/set_remote', 'action_73802'],
	[73803, 'post', '/manager/display/remote_setting', 'action_73803'],
	[92031, 'post', '/manager/activity', 'action_92031'],
	);
}

1;

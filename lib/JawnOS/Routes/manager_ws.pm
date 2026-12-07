package JawnOS::Routes::manager_ws;

use strict;
use warnings;

sub routes {
	return (
	[801, 'websocket', '/device/ws', 'action_801'],
	[47050, 'websocket', '/manager/ws', 'action_47050'],
	[47101, 'post', '/manager/device_ws', 'action_47101'],
	);
}

1;

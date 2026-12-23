package JawnOS::Routes::manager_ui;

use strict;
use warnings;

sub routes {
	return (
	[99904, 'get', '/manager/ui/state', 'action_99904'],
	[99905, 'websocket', '/manager/ui/stream', 'action_99905'],
	);
}

1;

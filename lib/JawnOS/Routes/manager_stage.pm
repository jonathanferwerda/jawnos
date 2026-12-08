package JawnOS::Routes::manager_stage;

use strict;
use warnings;

sub routes {
	return (
		[53100, 'get',  '/manager/stage',                'action_53100'],
		[53101, 'post', '/manager/stage/run',            'action_53101'],
		[53102, 'get',  '/manager/stage/scenes',         'action_53102'],
		[53103, 'post', '/manager/stage/scene',          'action_53103'],
		[53104, 'get',  '/manager/stage/devices',        'action_53104'],
		[53105, 'post', '/manager/stage/device',         'action_53105'],
		[53106, 'post', '/manager/stage/device/command', 'action_53106'],
		[53107, 'post', '/manager/stage/delete',         'action_53107'],
	);
}

1;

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
		[53108, 'get',  '/manager/stage/ir',             'action_53108'],
		[53109, 'post', '/manager/stage/ir/learn',       'action_53109'],
		[53110, 'post', '/manager/stage/ir/save',        'action_53110'],
		[53111, 'post', '/manager/stage/ir/send',        'action_53111'],
		[53112, 'post', '/manager/stage/ir/delete',      'action_53112'],
		[53113, 'get',  '/manager/stage/ir/codes',       'action_53113'],
		[53114, 'post', '/manager/stage/ir/codes/import', 'action_53114'],
		[53115, 'post', '/manager/stage/ir/codes/refresh', 'action_53115'],
		[53116, 'post', '/manager/stage/ir/codes/paste',  'action_53116'],
		[53117, 'post', '/manager/stage/ir/codes/setup',  'action_53117'],
		[53118, 'post', '/manager/stage/ir/probe',        'action_53118'],
		[53119, 'post', '/manager/stage/ir/verify',       'action_53119'],
		[53120, 'get',  '/manager/stage/rooms',           'action_53120'],
		[53121, 'post', '/manager/stage/room',            'action_53121'],
		[53122, 'get',  '/manager/stage/shows',           'action_53122'],
		[53123, 'post', '/manager/stage/show',            'action_53123'],
		[53124, 'post', '/manager/stage/show/go',         'action_53124'],
		[53125, 'post', '/manager/stage/show/back',       'action_53125'],
		[53126, 'get',  '/manager/stage/runs',            'action_53126'],
		[53127, 'get',  '/manager/stage/state',           'action_53127'],
	);
}

1;

package JawnOS::Routes::manager_sound;

use strict;
use warnings;

sub routes {
	return (
		[53020, 'get',  '/manager/sound',         'action_53020'],
		[53021, 'get',  '/manager/sound_status',  'action_53021'],
		[53022, 'post', '/manager/sound/volume',  'action_53022'],
		[53023, 'post', '/manager/sound/mute',    'action_53023'],
		[53024, 'post', '/manager/sound/default', 'action_53024'],
		[53025, 'post', '/manager/sound/level',   'action_53025'],
		[53026, 'post', '/manager/sound/profile', 'action_53026'],
		[53030, 'post', '/manager/sound/plan',    'action_53030'],
		[53031, 'get',  '/manager/sound/plan',    'action_53031'],
		[53032, 'post', '/manager/sound/manage',  'action_53032'],
		[53033, 'post', '/manager/sound/param',   'action_53033'],
		[53034, 'post', '/manager/sound/device',  'action_53034'],
		[53035, 'get',  '/manager/sound/apps',    'action_53035'],
		[53036, 'post', '/manager/sound/app',     'action_53036'],
		[53037, 'post', '/manager/sound/monitor', 'action_53037'],
		[53038, 'get',  '/manager/sound/targets', 'action_53038'],
		[53039, 'post', '/manager/sound/target',  'action_53039'],
		[53050, 'get',  '/manager/sound/wake',    'action_53050'],
		[53051, 'post', '/manager/sound/wake',    'action_53051'],
		[53052, 'post', '/manager/sound/wake/notice', 'action_53052'],
		[53053, 'post', '/manager/sound/wake/ask',    'action_53053'],
		[53054, 'get',  '/manager/sound/wake/face', 'action_53054'],
		[53055, 'get',  '/manager/sound/wake/layout', 'action_53055'],
		[53056, 'post', '/manager/sound/wake/layout', 'action_53056'],
		[53057, 'get',  '/manager/sound/wake/menu',   'action_53057'],
		[53058, 'get',  '/manager/sound/wake/companion', 'action_53058'],
		[53059, 'post', '/manager/sound/wake/surface','action_53059'],
		[53060, 'post', '/manager/sound/wake/chat',   'action_53060'],
		[53061, 'post', '/manager/sound/wake/look',   'action_53061'],
		[53062, 'post', '/manager/sound/wake/spot',   'action_53062'],
		[53063, 'post', '/manager/say/mute',          'action_53063'],
		[53064, 'post', '/manager/sound/wake/claim',  'action_53064'],
		[53065, 'get',  '/manager/sound/zones',  'action_53065'],
		[53066, 'post', '/manager/sound/zone',   'action_53066'],
	);
}

1;

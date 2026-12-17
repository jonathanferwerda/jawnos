package JawnOS::Routes::manager_phone;

use strict;
use warnings;

sub routes {
	return (
	[23201, 'get', '/manager/phone', 'action_23201'],
	[23202, 'get', '/manager/phone/recent', 'action_23202'],
	[23203, 'get', '/manager/phone/voicemail', 'action_23203'],
	[24603, 'post', '/manager/phone/dial', 'action_24603'],
	[54033, 'post', '/manager/phone/callback', 'action_54033'],
	[24636, 'post', '/manager/phone/call', 'action_24636'],
	[24755, 'get', '/manager/phone/sync', 'action_24755'],
	[24760, 'post', '/manager/phone/ivr', 'action_24760'],
	[24761, 'post', '/manager/phone/route', 'action_24761'],
	[24762, 'get', '/manager/phone/route', 'action_24762'],
	[24763, 'post', '/manager/phone/greeting', 'action_24763'],
	[24764, 'get', '/manager/phone/greeting', 'action_24764'],
	[24765, 'post', '/manager/phone/ringtone', 'action_24765'],
	[24766, 'post', '/manager/phone/greeting_peer', 'action_24766'],
	[91842, 'post', '/manager/phone/lines', 'action_91842'],
	[99840, 'get', '/manager/phone/voip_status', 'action_99840'],
	);
}

1;

package JawnOS::Routes::manager_travel;

use strict;
use warnings;

sub routes {
	return (
	[15354, 'post', '/manager/travel/delete_map', 'action_15354'],
	[32638, 'get', '/manager/travel', 'action_32638'],
	[32651, 'get', '/manager/travel/nearby', 'action_32651'],
	[32878, 'post', '/manager/travel/plate', 'action_32878'],
	[33472, 'get', '/manager/travel/continent', 'action_33472'],
	[33508, 'post', '/manager/travel/guess_gap', 'action_33508'],
	[33680, 'get', '/manager/travel/guess_image', 'action_33680'],
	[33700, 'get', '/manager/travel/viewer', 'action_33700'],
	[34017, 'get', '/manager/travel/basemap', 'action_34017'],
	[34301, 'get', '/manager/travel/world', 'action_34301'],
	[34302, 'post', '/manager/travel/libs_install', 'action_34302'],
	[54031, 'post', '/manager/travel/branches', 'action_54031'],
	[54032, 'get', '/manager/travel/branches', 'action_54032'],
	[54321, 'get', '/manager/travel/heading', 'action_54321'],
	[99839, 'get', '/manager/travel/uwb', 'action_99839'],
	[99000, 'post', '/manager/travel/look', 'action_99000'],
	[99001, 'get', '/manager/travel/look', 'action_99001'],
	[99002, 'post', '/manager/travel/ask', 'action_99002'],
	[99003, 'post', '/manager/travel/place_shape', 'action_99003'],
	[99004, 'post', '/manager/travel/plate_from_place', 'action_99004'],
	[99005, 'post', '/manager/travel/paths', 'action_99005'],
	[99006, 'get', '/manager/travel/paths', 'action_99006'],
	);
}

1;

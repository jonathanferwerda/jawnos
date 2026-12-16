package JawnOS::Routes::manager_house;

use strict;
use warnings;

# The house's small state store: laundry, room climate, the doors and the
# phone's own sensors. A sensor or a person writes a reading; the voice path
# reads it. Every route answers JSON, and the writes are named in
# perl/gb/12_voice_actions_errand.pl.
sub routes {
	return (
	[99730, 'get',  '/manager/home/laundry',      'action_99730'],
	[99731, 'post', '/manager/home/laundry',      'action_99731'],
	[99732, 'get',  '/manager/home/room_climate', 'action_99732'],
	[99733, 'post', '/manager/home/room_climate', 'action_99733'],
	[99734, 'get',  '/manager/home/door',         'action_99734'],
	[99735, 'post', '/manager/home/door',         'action_99735'],
	[99736, 'get',  '/manager/home/sensors',      'action_99736'],
	[99737, 'post', '/manager/home/sensors',      'action_99737'],
	[99738, 'post', '/manager/home/sensors/room', 'action_99738'],
	);
}

1;

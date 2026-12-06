package JawnOS::Routes::manager_watch;

use strict;
use warnings;

sub routes {
	return (
	[43926, 'post', '/manager/watch/assign', 'action_43926'],
	[43995, 'post', '/manager/watch/setting', 'action_43995'],
	[44078, 'get', '/manager/watch/diagram', 'action_44078'],
	[44096, 'post', '/manager/watch/diagram', 'action_44096'],
	[44117, 'post', '/manager/watch/measure', 'action_44117'],
	);
}

1;

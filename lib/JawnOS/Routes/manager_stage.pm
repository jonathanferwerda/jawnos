package JawnOS::Routes::manager_stage;

use strict;
use warnings;

sub routes {
	return (
		[53100, 'get',  '/manager/stage',      'action_53100'],
		[53101, 'post', '/manager/stage/run',  'action_53101'],
	);
}

1;

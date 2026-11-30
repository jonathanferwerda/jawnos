package JawnOS::Routes::manager_intelligence;

use strict;
use warnings;

sub routes {
	return (
		[92001, 'get', '/manager/intelligence', 'action_92001'],
		[92002, 'post', '/manager/intelligence/cadence', 'action_92002'],
		[92003, 'post', '/manager/intelligence/spread', 'action_92003'],
		[92005, 'get', '/manager/intelligence/cost_period', 'action_92005'],
		[92006, 'get', '/manager/intelligence/section', 'action_92006'],
		[92007, 'post', '/manager/intelligence/balance_source', 'action_92007'],
	);
}

1;

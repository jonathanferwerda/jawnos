package JawnOS::Routes::manager_agent_tools;

use strict;
use warnings;

# The agent-tools holding table's routes. Every one is a person action taken
# from the Configure -> Plat -> QA panel: the routes pass the actor `person`
# themselves and never read an actor from the request. The Guide and the Coding
# agent call the domain directly with their own actor, so a row can be proposed
# by one and built by the other without either being able to approve or merge.
sub routes {
	return (
		[86200, 'get',  '/manager/agent_tools',         'action_86200'],
		[86201, 'post', '/manager/agent_tools/request', 'action_86201'],
		[86202, 'post', '/manager/agent_tools/build',   'action_86202'],
		[86203, 'post', '/manager/agent_tools/approve', 'action_86203'],
		[86204, 'post', '/manager/agent_tools/reject',  'action_86204'],
		[86205, 'post', '/manager/agent_tools/merge',   'action_86205'],
		[86206, 'post', '/manager/agent_tools/disable', 'action_86206'],
		[86207, 'post', '/manager/agent_tools/relay',   'action_86207'],
		[86208, 'get',  '/manager/agent_tools/landing_queue', 'action_86208'],
		[86209, 'post', '/manager/agent_tools/landing_queue_peer', 'action_86209'],
	);
}

1;

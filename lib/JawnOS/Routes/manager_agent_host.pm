package JawnOS::Routes::manager_agent_host;

# The peer side of agentic mode phase 3: the routes a local Manager calls on the
# dev machine that actually owns the repo and runs the Coding agent. Every row
# here is a signed peer route (gated by peer_verify + peer_allows trusted); the
# browser never reaches them directly. Ids are unique 5-digit route numbers.
use strict;
use warnings;

sub routes {
	return (
	[41201, 'get', '/manager/agent/host/hosts', 'action_41201'],
	[41202, 'post', '/manager/agent/host/heal', 'action_41202'],
	[41203, 'get', '/manager/agent/host/run', 'action_41203'],
	[41204, 'post', '/manager/agent/host/cancel', 'action_41204'],
	[41205, 'post', '/manager/agent/host/approve', 'action_41205'],
	[41206, 'post', '/manager/agent/host/reject', 'action_41206'],
	[41207, 'post', '/manager/agent/host/forget', 'action_41207'],
	[41208, 'get', '/manager/agent/host/thread', 'action_41208'],
	[41209, 'get', '/manager/agent/host/agents', 'action_41209'],
	[41210, 'post', '/manager/agent/host/archive', 'action_41210'],
	[41211, 'post', '/manager/agent/host/delete', 'action_41211'],
	[41212, 'post', '/manager/agent/host/config', 'action_41212'],
	[41213, 'post', '/manager/agent/host/relay', 'action_41213'],
	[41214, 'post', '/manager/agent/host/land', 'action_41214'],
	[41215, 'post', '/manager/agent/host/compact', 'action_41215'],
	[41216, 'post', '/manager/agent/host/steer', 'action_41216'],
	[41217, 'post', '/manager/agent/host/exec', 'action_41217'],
	[41218, 'post', '/manager/agent/host/screen', 'action_41218'],
	[41219, 'post', '/manager/agent/host/webui', 'action_41219'],
	[41220, 'post', '/manager/agent/host/wake', 'action_41220'],
	[41221, 'post', '/manager/agent/host/claims', 'action_41221'],
	);
}

1;

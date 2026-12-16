package JawnOS::Routes::manager_budget;

use strict;
use warnings;

sub routes {
	return (
	[21514, 'get', '/manager/budget', 'action_21514'],
	[21971, 'post', '/manager/budget/edit', 'action_21971'],
	[22020, 'post', '/manager/budget/display/save', 'action_22020'],
	[22048, 'post', '/manager/budget/display/delete', 'action_22048'],
	[22060, 'post', '/manager/budget/import', 'action_22060'],
	[22088, 'post', '/manager/budget/reconcile', 'action_22088'],
	[22099, 'post', '/manager/budget/journal/rebuild', 'action_22099'],
	[22120, 'post', '/manager/budget/watch/scan', 'action_22120'],
	[22121, 'post', '/manager/budget/watch/import', 'action_22121'],
	[22122, 'post', '/manager/budget/watch/read', 'action_22122'],
	[22123, 'post', '/manager/budget/watch/toggle', 'action_22123'],
	[22124, 'post', '/manager/budget/watch/forget', 'action_22124'],
	[22125, 'post', '/manager/budget/watch/mark', 'action_22125'],
	[40002, 'get', '/manager/budget/share_pending', 'action_40002'],
	[40003, 'post', '/manager/budget/share_import', 'action_40003'],
	);
}

1;

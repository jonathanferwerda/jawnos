package JawnOS::Routes::manager_budget2;

use strict;
use warnings;

sub routes {
	return (
	[22114, 'post', '/manager/budget/payable/add', 'action_22114'],
	[22115, 'post', '/manager/budget/payable/settle', 'action_22115'],
	[22201, 'post', '/manager/budget/payable/pay', 'action_22201'],
	[22236, 'post', '/manager/budget/payable/delete', 'action_22236'],
	[22249, 'post', '/manager/budget/payable/schedule/delete', 'action_22249'],
	[22257, 'post', '/manager/budget/payable/schedule/toggle', 'action_22257'],
	[22269, 'get', '/manager/budget/current_information', 'action_22269'],
	[22542, 'get', '/manager/budget/autocalc', 'action_22542'],
	[22561, 'get', '/manager/budget/spend_summary', 'action_22561'],
	[22610, 'get', '/manager/budget/payments', 'action_22610'],
	[22579, 'get', '/manager/budget/bills_due', 'action_22579'],
	[22592, 'get', '/manager/budget/biggest_expense', 'action_22592'],
	[58315, 'get', '/manager/budget/remaining', 'action_58315'],
	[58316, 'get', '/manager/budget/rent_due', 'action_58316'],
	);
}

1;

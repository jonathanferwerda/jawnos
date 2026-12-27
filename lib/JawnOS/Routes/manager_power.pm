#!/usr/bin/perl
package JawnOS::Routes::manager_power;

use strict;
use warnings;

sub routes {
	return (
		[53010, 'get',  '/manager/power',          'action_53010'],
		[53011, 'get',  '/manager/power_status',   'action_53011'],
		[53012, 'post', '/manager/power/plan',     'action_53012'],
		[53013, 'post', '/manager/power/auto',     'action_53013'],
		[53014, 'post', '/manager/power/apply',    'action_53014'],
		[53015, 'post', '/manager/power/sleep',    'action_53015'],
		[53016, 'post', '/manager/power/sleep_now', 'action_53016'],
		[53017, 'post', '/manager/power/charge',   'action_53017'],
		[53018, 'post', '/manager/power/manage',   'action_53018'],
		[53019, 'post', '/manager/power/guard',    'action_53019'],
		[58400, 'get',  '/manager/power/history',  'action_58400'],
		[58401, 'post', '/manager/webui_latency',  'action_58401'],
		[58319, 'post', '/manager/power/thermal',  'action_58319'],
		[58320, 'post', '/manager/power/boost_watts', 'action_58320'],
		[58321, 'post', '/manager/power/brightness', 'action_58321'],
		[58322, 'post', '/manager/power/idle',    'action_58322'],
	);
}

1;

package JawnOS::Routes::manager_window_share;

use strict;
use warnings;

sub routes {
	return (
	[48601, 'get', '/manager/window_share', 'action_48601'],
	[48602, 'post', '/manager/window_share/frame', 'action_48602'],
	[48603, 'post', '/manager/window_share/input', 'action_48603'],
	[48604, 'post', '/manager/window_share/watch', 'action_48604'],
	);
}

1;

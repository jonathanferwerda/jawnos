package JawnOS::Routes::manager_pen;

use strict;
use warnings;

# Pen's own routes. The app no longer borrows the mailbox umbrella's render or
# its delete route: the window, the sidebar body, the thread, a field save, a
# conversation switch, a delete and the two voice endpoints all live here.
sub routes {
	return (
	[33100, 'get',  '/manager/pen',         'action_33100'],
	[33101, 'get',  '/manager/pen/sidebar', 'action_33101'],
	[33102, 'get',  '/manager/pen/thread',  'action_33102'],
	[33103, 'post', '/manager/pen/field',   'action_33103'],
	[33104, 'post', '/manager/pen/select',  'action_33104'],
	[33105, 'post', '/manager/pen/delete',  'action_33105'],
	[33106, 'post', '/manager/pen/ask',     'action_33106'],
	[33107, 'post', '/manager/pen/stop',    'action_33107'],
	[33108, 'get',  '/manager/pen/config',  'action_33108'],
	);
}

1;

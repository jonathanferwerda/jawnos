package JawnOS::Routes::manager_proxy;

use strict;
use warnings;

sub routes {
	return (
	[99810, 'get', '/manager/embedded/proxies', 'action_99810'],
	[99811, 'post', '/manager/embedded/proxy/save', 'action_99811'],
	[99812, 'post', '/manager/embedded/proxy/load', 'action_99812'],
	[99813, 'post', '/manager/embedded/proxy/here', 'action_99813'],
	[99814, 'post', '/manager/embedded/proxy/delete', 'action_99814'],
	[99815, 'get', '/manager/embedded/proxy/editor', 'action_99815'],
	[99816, 'post', '/manager/embedded/proxy/area', 'action_99816'],
	[99817, 'post', '/manager/embedded/proxy/follow', 'action_99817'],
	);
}

1;

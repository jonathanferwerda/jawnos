#!/usr/bin/perl
package JawnOS::Routes::manager_reading;

use strict;
use warnings;

# Reading start-menu app: PDF/EPUB shelf, reflowed reader, progress and
# activity-session endpoints. Action ids are a free high block (48001-48005);
# all rows are literal paths, so match order is unambiguous.
sub routes {
	return (
	[48001, 'get',  '/manager/reading',          'action_48001'],
	[48002, 'get',  '/manager/reading/shelf',    'action_48002'],
	[48003, 'post', '/manager/reading/open',     'action_48003'],
	[48004, 'post', '/manager/reading/progress', 'action_48004'],
	[48005, 'post', '/manager/reading/close',    'action_48005'],
	);
}

1;

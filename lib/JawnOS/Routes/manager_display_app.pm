package JawnOS::Routes::manager_display_app;

use strict;
use warnings;

# The Display app: the desk wallpaper, the screensaver and the display zoom,
# each chosen per device. The writes are its own routes so a wallpaper value and
# its opacity land in one save, and a house picture can be unlisted from the
# catalog the picker reads.
sub routes {
	return (
	[99900, 'get', '/manager/display', 'action_99900'],
	[99901, 'post', '/manager/display/save', 'action_99901'],
	[99902, 'post', '/manager/display/house_remove', 'action_99902'],
	[99903, 'get', '/manager/display/pick', 'action_99903'],
	);
}

1;

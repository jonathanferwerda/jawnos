package JawnOS::Routes::manager_health_app;

use strict;
use warnings;

# The Health app. Its app name is `health`, but it cannot live at /manager/health:
# that path is the supervisor's health probe (see manager_misc13). The page and
# its write routes therefore sit under /manager/wellness. The app is named Health
# on screen and keeps the `health` id so existing records and the padlock group
# still read.
sub routes {
	return (
	[92311, 'get', '/manager/wellness', 'action_92311'],
	# The Guide's and the companion's wellness writes use the base path; the
	# appointment op route below keeps the full dispatcher.
	[92312, 'post', '/manager/wellness', 'action_92312'],
	[92315, 'post', '/manager/wellness/experiences', 'action_92315'],
	[92319, 'post', '/manager/wellness/appearance', 'action_92319'],
	[92323, 'post', '/manager/wellness/wardrobe', 'action_92323'],
	[92327, 'get', '/manager/wellness/search', 'action_92327'],
	[92331, 'post', '/manager/wellness/appointments', 'action_92331'],
	[99835, 'get', '/manager/health/connect', 'action_99835'],
	);
}

1;

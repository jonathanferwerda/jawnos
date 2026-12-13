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
	# The Guide pill: read the persona and its versions, save a draft, preview the
	# composed block per surface, promote a version, revert to an earlier one.
	[92335, 'get', '/manager/wellness/persona', 'action_92335'],
	[92339, 'post', '/manager/wellness/persona/save', 'action_92339'],
	[92343, 'post', '/manager/wellness/persona/preview', 'action_92343'],
	[92347, 'post', '/manager/wellness/persona/promote', 'action_92347'],
	[92351, 'post', '/manager/wellness/persona/revert', 'action_92351'],
	# The Guide pill's voice profile: enrol a few seconds of the person's voice,
	# forget a profile, and the switch that stops the Guide naming anybody.
	[92355, 'post', '/manager/wellness/voice', 'action_92355'],
	);
}

1;

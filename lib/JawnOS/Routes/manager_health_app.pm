package JawnOS::Routes::manager_health_app;

use strict;
use warnings;

# The Health app. Its app name is `health`, but it cannot live at /manager/health:
# that path is the supervisor's health probe (see manager_misc13). The page and
# its one write route therefore sit under /manager/wellness.
sub routes {
	return (
	[92311, 'get', '/manager/wellness', 'action_92311'],
	[92315, 'post', '/manager/wellness/experiences', 'action_92315'],
	[92319, 'post', '/manager/wellness/appearance', 'action_92319'],
	);
}

1;

package JawnOS::Routes::manager_studio_notes;

use strict;
use warnings;

# The invisible note chart behind a recorded Studio take: the page posts the
# chart it computed when a take closes (or gives the take file for the server
# to read), the Studio AI reads the key back, and the companion route turns
# that key into a synth clip to play along. Route ids 44050-44052 are free in
# the studio block; the module is appended to Routes.pm's @NAMES so existing
# route order is untouched.
sub routes {
	return (
	[44050, 'get',  '/manager/studio/chart',     'action_44050'],
	[44051, 'post', '/manager/studio/chart',     'action_44051'],
	[44052, 'get',  '/manager/studio/companion', 'action_44052'],
	);
}

1;

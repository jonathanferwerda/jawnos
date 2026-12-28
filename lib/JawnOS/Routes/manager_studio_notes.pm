package JawnOS::Routes::manager_studio_notes;

use strict;
use warnings;

# The invisible note chart behind a recorded Studio take: the page posts the
# chart it computed when a take closes (or gives the take file for the server
# to read), the Studio AI reads the key and chord progression back, the
# companion route turns that progression into a synth clip to play along, and
# the sheet routes render the chart as staff notation, guitar chord charts and
# MusicXML. Route ids 44050-44054 are free in the studio block; the module is
# appended to Routes.pm's @NAMES so existing route order is untouched.
sub routes {
	return (
	[44050, 'get',  '/manager/studio/chart',     'action_44050'],
	[44051, 'post', '/manager/studio/chart',     'action_44051'],
	[44052, 'get',  '/manager/studio/companion', 'action_44052'],
	[44053, 'get',  '/manager/studio/sheet',     'action_44053'],
	[44054, 'post', '/manager/studio/sheet',     'action_44054'],
	);
}

1;

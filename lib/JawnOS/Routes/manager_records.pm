package JawnOS::Routes::manager_records;

use strict;
use warnings;

# The Guide's general reads. They sit under /manager/help because they are the
# same Guide surface, but they answer from the house's rows rather than from a
# topic.
sub routes {
	return (
	[37713, 'get', '/manager/help/records', 'action_37713'],
	[37714, 'get', '/manager/help/brief', 'action_37714'],
	);
}

1;

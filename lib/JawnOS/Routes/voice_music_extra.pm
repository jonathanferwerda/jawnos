package JawnOS::Routes::voice_music_extra;

use strict;
use warnings;

# Routers for voice's Music control. The browser owns the player
# (musicTransportLocal), so a transport route only names the console command;
# the controller that answers it lives in lib/JawnOS/Controller/voice_music_extra.pm.
# The other rows read the same state and write the same settings the Music
# window's own /music/* routes do, as JSON the app-action bridge can speak.
# The module name has to join JawnOS::Routes' @NAMES for the server to dispatch
# it; it is kept out of the existing groups so no other agent's file is edited.

sub routes {
	return (
	[99710, 'post', '/manager/music/transport', 'action_99710'],
	[99720, 'get', '/manager/music/transport_state', 'action_99720'],
	[99721, 'get', '/manager/music/remote_queue', 'action_99721'],
	[99722, 'post', '/manager/music/remote_setting', 'action_99722'],
	[99723, 'post', '/manager/music/remote_output', 'action_99723'],
	[99724, 'post', '/manager/music/fullscreen', 'action_99724'],
	[99725, 'get', '/manager/music/remote_outputs', 'action_99725'],
	);
}

1;

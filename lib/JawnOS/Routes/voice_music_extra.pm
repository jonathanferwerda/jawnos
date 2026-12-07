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
	[99740, 'get', '/manager/music/transport_state', 'action_99740'],
	[99741, 'get', '/manager/music/remote_queue', 'action_99741'],
	[99742, 'post', '/manager/music/remote_setting', 'action_99742'],
	[99743, 'post', '/manager/music/remote_output', 'action_99743'],
	[99744, 'post', '/manager/music/fullscreen', 'action_99744'],
	[99745, 'get', '/manager/music/remote_outputs', 'action_99745'],
	[99746, 'get', '/manager/music/remote_effects', 'action_99746'],
	[99747, 'post', '/manager/music/remote_effect', 'action_99747'],
	[99748, 'post', '/manager/music/theatre', 'action_99748'],
	[99749, 'post', '/manager/music/video_enhance', 'action_99749'],
	[99760, 'post', '/manager/music/equalizer', 'action_99760'],
	);
}

1;

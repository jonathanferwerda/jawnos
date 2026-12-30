# tests-for: engine/src/socket.rs lib/JawnOS/Audio/Engine.pm lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/05_inputs.js engine/src/patchbay.rs docs/studio-audio-roadmap.md
# covers:    P5 player source bridge (docs/studio-audio-roadmap.md, job 00000806):
#            the patchbay's `player` source is bound to a monbus ring at patch
#            start, the engine exposes a `player` push/silence command, the
#            manager forwarder (Engine.pm + POST /manager/studio/player) carries
#            the page's PCM to it, and the browser tap helper in 05_inputs.js
#            posts interleaved stereo f32 base64 blocks.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root    = "$FindBin::Bin/..";
my $socket  = read_file("$root/engine/src/socket.rs");
my $patch   = read_file("$root/engine/src/patchbay.rs");
my $engine  = read_file("$root/lib/JawnOS/Audio/Engine.pm");
my $routes  = read_file("$root/lib/JawnOS/Routes/manager_misc9.pm");
my $ctrl    = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $inputs  = read_file("$root/public/js/manager/studio/05_inputs.js");
my $doc     = read_file("$root/docs/studio-audio-roadmap.md");

# --- the patchbay's player source is still the binding seam ------------------
like($patch, qr/fn wants_player\(&self\)/, 'the patchbay still asks which player sources are routed');
like($patch, qr/fn attach_player\(&mut self, index: usize, consumer: Consumer\)/,
	'and attaches a consumer ring by source index');

# --- the engine binds a ring per routed player at patch start ---------------
like($socket, qr/for \(index, id, _lead_ms, buffer_ms\) in patchbay\.wants_player\(\)/,
	'patch start walks the routed player sources');
like($socket, qr/patchbay\.attach_player\(index, consumer\)/,
	'and attaches each consumer ring');
like($socket, qr/struct PlayerRing\b/, 'a ring is carried per player source id');
like($socket, qr/players: Vec<PlayerRing>/, 'the patch session owns the rings');
like($socket, qr/fn player_ring_frames\(/, 'the ring size follows the declared buffer');
like($socket, qr/"player" => Action::Reply\(self\.player_command\(&object\)\)/,
	'the socket dispatches a player command');
like($socket, qr/fn player_command\(&mut self, object: &Object\) -> String/,
	'with a push/silence action');
like($socket, qr/match action \{[\s\S]*?"push" =>/s, 'a push decodes PCM into the ring');
like($socket, qr/match action \{[\s\S]*?"silence" =>/s, 'a silence action pushes silence');
like($socket, qr/fn decode_base64\(/, 'base64 PCM decodes without a dependency');
like($socket, qr/bytes\.len\(\) % 8 != 0/, 'PCM that is not whole stereo f32 frames is refused by name');

# --- the manager forwarder ---------------------------------------------------
like($engine, qr/sub audio_engine_player_push \{/, 'Engine.pm has a player push forwarder');
like($engine, qr/sub audio_engine_player_silence \{/, 'and a silence forwarder');
like($engine, qr/cmd => 'player', action => 'push'/, 'the forwarder sends the player push command');
like($engine, qr/cmd => 'player', action => 'silence'/, 'and the silence command');

# --- the route and its action ------------------------------------------------
like($routes, qr/\[44059, 'post', '\/manager\/studio\/player', 'action_44059'\]/,
	'POST /manager/studio/player is registered');
like($ctrl, qr/sub action_44059 \{/, 'the controller action exists');
like($ctrl, qr/audio_engine_player_push\(\$source, \$pcm\)/, 'the action calls the forwarder');
like($ctrl, qr/audio_engine_player_silence\(\$source\)/, 'and can silence the source');
like($ctrl, qr/not base64/, 'and refuses non-base64 PCM by name');

# --- the browser tap helper --------------------------------------------------
like($inputs, qr/function studioPlayerBase64\(bytes\)/, '05_inputs.js has a base64 encoder for PCM');
like($inputs, qr/function studioPlayerTapStart\(kind, node\)/, 'and a tap starter');
like($inputs, qr/function studioPlayerTapStop\(kind\)/, 'a tap stopper');
like($inputs, qr/function studioPlayerTapChannel\(ch, app\)/, 'and a channel hook');
like($inputs, qr/url: '\/manager\/studio\/player'/, 'the tap posts to the player route');
like($inputs, qr/action: 'push', source: kind, pcm:/, 'sending the source id and base64 PCM');

# --- the roadmap records what landed and what is still open -----------------
like($doc, qr/The player wire landed \(2026-12-29, job 00000806, partial/, 'the roadmap records the partial landing');
like($doc, qr/Still open under the job: hooking the tap into the live/, 'and names what is still open');

done_testing();

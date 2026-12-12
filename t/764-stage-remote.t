# tests-for: public/js/manager/stage_remote.js lib/JawnOS/Manager/Core1_tables_hooks.pm
# covers:    The Stage Remote pill: stageRemoteInit mounts on #stage_remote,
#            reads GET /manager/stage/ir and renders one card per endpoint, and
#            learns, saves, sends and deletes through the four Stage IR routes.
#            A receiver learns; a blaster (the watch) offers a raw-code form
#            instead, because it has no receiver, and that form also takes a NEC
#            address and command built server-side. An endpoint that is not
#            configured or not reachable is a named error, and a missing
#            /manager/stage/ir route is a clear note rather than a thrown error.
#            Also pins the core-bundle entries and that the script parses.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root js_source);

my $root = repo_root();

# ------------------------------------------------------------------- the script
ok(-e "$root/public/js/manager/stage_remote.js", 'the Remote script exists');
my $js = js_source('public/js/manager/stage_remote.js');
ok(length $js, 'the Remote script has content');

like($js, qr/function stageRemoteInit\s*\(/, 'it defines stageRemoteInit');
like($js, qr/'#stage_remote'/, 'it mounts on the stage_remote container');
like($js, qr/stageRemoteReady/, 'its init is idempotent');
like($js, qr/if \(!container\.length\) \{ return; \}/,
	'it returns quietly when its container is absent');
like($js, qr/stageT/, 'it borrows the Stage label helper');
like($js, qr/jawnosT/, 'with a global fallback');
like($js, qr/stageScope/, 'and the Stage scope helper');
like($js, qr/\$\('#stage'\)/, 'with the #stage fallback');

# --------------------------------------------------------------------- the read
like($js, qr{url:\s*'/manager/stage/ir'}, 'it reads GET /manager/stage/ir');
like($js, qr/response\.endpoints/, 'it reads the endpoints array');
like($js, qr/stageRemoteCard/, 'it renders one card per endpoint');

# ------------------------------------------------------------- the handset skin
# The handset is a small skin model drawn as a moulded television remote; the
# forearm and watch stay behind it, and the keys keep their canonical names.
like($js, qr/function stageRemoteSkin\s*\(/, 'it defines a skin model for the handset');
like($js, qr/stageRemoteSkinBrands/, 'with a list of plausible brands');
like($js, qr/'Toshiba'/, 'that names Toshiba');
like($js, qr/'Polaroid'/, 'and Polaroid');
like($js, qr/stage_remote_body_tv/, 'the default face is a moulded television body');
like($js, qr/stage_remote_crown/, 'its crown carries the emitter and grille');
like($js, qr/stage_remote_emitter/, 'with a recessed IR window');
like($js, qr/stage_remote_brand_plate/, 'and an engraved brand plate');
like($js, qr/text:\s*skin\.brand/, 'the plate is named from the skin brand');
like($js, qr/wrap\.append\(stageRemoteArmSvg\(\)\)/,
	'the forearm and watch are drawn behind the handset');
like($js, qr/wrap\.append\(stageRemoteArmSvg\(\)\)[\s\S]*?stageRemoteRenderLayout\(skin\.layout/,
	'on every face, before the keys');
like($js, qr/stageRemoteSend\s*\(/, 'the keys still send through the same path');

# ------------------------------------------------------------ the device list
# The pill reads the same registry the Devices pane edits; the chosen device
# drives the face and brand while the emitter still stores and sends the codes.
like($js, qr{url:\s*'/manager/stage/devices'}, 'it reads the Stage device list once');
like($js, qr/stageRemoteCandidateDevices/, 'it offers only a remote-capable device');
like($js, qr/stageRemoteDefaultDeviceId/, 'the default device matches the emitter label, else the first');
like($js, qr/'Remote for'/, 'the handset has a Remote for selector');
like($js, qr/stage_remote_device/, 'with its own class');
like($js, qr/'Generic remote'/, 'and a generic choice');
like($js, qr/heat-pump/, 'a heat pump is a candidate kind');

# ------------------------------------------------------------- the three faces
like($js, qr/stageRemoteSkinFaces = \['tv', 'stereo', 'heatpump'\]/, 'the three faces are named');
like($js, qr/stage_remote_body_stereo/, 'the stereo face has its own body');
like($js, qr/stage_remote_body_heatpump/, 'and the heat-pump face too');
like($js, qr/stageRemoteLayout/, 'the keys come from a layout');
like($js, qr/name: 'Play'/, 'the stereo layout has Play');
like($js, qr/name: 'Pause'/, 'and Pause');
like($js, qr/name: 'Previous'/, 'Previous');
like($js, qr/name: 'Next'/, 'and Next');
like($js, qr/name: 'Mode'/, 'the heat-pump layout has Mode');
like($js, qr/name: 'Fan'/, 'Fan');
like($js, qr/name: 'Temp Up'/, 'Temp Up');
like($js, qr/name: 'Temp Down'/, 'Temp Down');
like($js, qr/name: 'Swing'/, 'Swing');
like($js, qr/name: 'Timer'/, 'and Timer');
like($js, qr/name: 'Humidity Up'/, 'Humidity Up');
like($js, qr/name: 'Humidity Down'/, 'Humidity Down');
like($js, qr/name: 'Turbo'/, 'Turbo');
like($js, qr/name: 'Eco'/, 'Eco');
like($js, qr/name: 'Sleep'/, 'and Sleep');
like($js, qr/is_humidity/, 'the humidity keys are large and marked');
like($js, qr/is_minor/, 'the Turbo, Eco and Sleep row is small');
like($js, qr/stage_remote_hp_display/, 'the heat-pump face has a display strip');

# ------------------------------------------------------------- set up remote
# One press imports the source's probable buttons, sets the device's brand and
# face and writes its remotes map; it needs a configured emitter and a device.
like($js, qr{'/manager/stage/ir/codes/setup'}, 'it posts /manager/stage/ir/codes/setup');
like($js, qr/\bdevice:\s*deviceName\b/, 'the setup names the chosen device');
like($js, qr/stage_remote_library_setup/, 'the setup button has its own class');
like($js, qr/'Set up remote'/, 'and its on-screen name');
like($js, qr/'Choose or add a device first'/, 'with a title when no device is chosen');
like($js, qr/response\.brand/, 'the device brand comes from the setup response');
like($js, qr/response\.skin/, 'and its face');
like($js, qr/response\.map/, 'and its remotes map');
like($js, qr/stageRemoteLoadDevices/, 'the device list refreshes after setup');
like($js, qr/stageRemoteProbableLabels/, 'a fetched card counts its probable buttons');
like($js, qr/stageRemoteCanonicalLabels/, 'using the canonical handset labels');

# ------------------------------------------------------- per-device remotes
like($js, qr/device\.remotes/, 'a device carries its remotes map');
like($js, qr/stageRemoteMapKey/, 'the handset key is normalized for the map');
like($js, qr{replace\(/\\s\+/g, '_'\)}, 'a space and an underscore are one key');
like($js, qr/stageRemoteMappedName/, 'the map gives the stored name');
like($js, qr/stored\[sendName\]/, 'the enabled check uses the mapped name');
like($js, qr/stageRemoteSend\(stageRemoteId\(target\), sendName/, 'and the send uses it too');

# ---------------------------------------------------------------- the four writes
like($js, qr{'/manager/stage/ir/learn'}, 'it posts /manager/stage/ir/learn');
like($js, qr{'/manager/stage/ir/save'},  'it posts /manager/stage/ir/save');
like($js, qr{'/manager/stage/ir/send'},  'it posts /manager/stage/ir/send');
like($js, qr{'/manager/stage/ir/delete'}, 'and /manager/stage/ir/delete');

# The fields the backend contract names.
like($js, qr/endpoint:\s*endpointId/, 'each write names the endpoint');
like($js, qr/\bpin:\s*pin\b/, 'learn and save carry the pin');
like($js, qr/\bms:\s*ms\b/, 'learn carries the duration');
like($js, qr/from:\s*state\.capture\.name/, 'save renames the pending capture with from');
like($js, qr/stageRemoteLearnPoll/, 'the learn bench polls for the capture');
like($js, qr/remote\.pending/, 'and looks for a pending remote');
like($js, qr/\bname:\s*name\b/, 'save, send and delete carry the remote name');

# A blaster cannot learn; it offers a raw-code form instead.
like($js, qr/stageRemoteCodeForm/, 'a blaster offers a raw-code form');
like($js, qr/endpoint\.kind === 'receiver'/, 'only a receiver shows the learn form');
like($js, qr/endpoint\.kind === 'blaster'/, 'a blaster shows the code form');
like($js, qr/'stage_remote_code'/, 'the code form has its own class');
like($js, qr/'stage_remote_code_input'/, 'with a raw-sequence field');
like($js, qr/Save code/, 'and a Save code button');
like($js, qr/\bseq:\s*seq\b/, 'the code form posts the raw sequence');

# The code form also takes a NEC address and command, built server-side.
like($js, qr/'stage_remote_code_nec'/, 'the code form has a NEC section');
like($js, qr/stage_remote_nec_address/, 'with an address field');
like($js, qr/stage_remote_nec_command/, 'a command field');
like($js, qr/stage_remote_nec_bits/, 'a bit count');
like($js, qr/stage_remote_nec_repeats/, 'and a repeat count');
like($js, qr/stage_remote_nec_bits[\s\S]{0,160}?value:\s*32/, 'bits default to 32');
like($js, qr/stage_remote_nec_repeats[\s\S]{0,160}?value:\s*1/, 'repeats default to 1');
like($js, qr/Save NEC code/, 'and a Save NEC code button');
like($js, qr/protocol:\s*'NEC'/, 'the NEC save posts its protocol');
like($js, qr/\baddress:\s*addr\b/, 'with the address');
like($js, qr/\bcommand:\s*cmd\b/, 'the command');
like($js, qr/\bbits:\s*bitsValue\b/, 'the bit count');
like($js, qr/\brepeats:\s*repeatsValue\b/, 'and the repeat count');
like($js, qr/stageRemoteWhole/, 'it checks whole numbers before posting');

# The blaster Learn search: a short list of common Power codes, stepped on the
# Remote pill, with the candidate saved when the device answers.
like($js, qr/function stageRemoteProbePanel\s*\(/, 'a blaster has a Learn search panel');
like($js, qr/function stageRemoteProbeStart\s*\(/, 'it starts a search');
like($js, qr/function stageRemoteProbeStep\s*\(/, 'it steps the candidates');
like($js, qr{url:\s*'/manager/stage/ir/probe'}, 'through the probe route');
like($js, qr/response\.candidate/, 'reading the tried candidate');
like($js, qr/That worked/, 'and a button for the code that answered');
like($js, qr/function stageRemoteProbeWorked\s*\(/, 'which saves that candidate');
like($js, qr/stageRemoteView\(\)\.probe/, 'the search state is per window');
like($js, qr/function stageRemoteVerifyPanel\s*\(/, 'a Pico verify panel exists');
like($js, qr/function stageRemoteVerifyStart\s*\(/, 'it starts a capture and a send');
like($js, qr/function stageRemoteVerifyPoll\s*\(/, 'it polls for the capture');
like($js, qr{url:\s*'/manager/stage/ir/verify'}, 'through the verify route');
like($js, qr/phase:\s*'finish'/, 'the finish phase compares the capture');
like($js, qr/capture_name:\s*capture\.name/, 'naming the captured remote');
like($js, qr/The Pico heard the watch/, 'and says when the emitter was heard');
like($js, qr/stageRemoteView\(\)\.verify/, 'the verify state is per window');
# The Remote for device is remembered per window, with a Generic sentinel.
like($js, qr/function stageRemoteDeviceRead\s*\(/, 'the chosen device is read back');
like($js, qr/function stageRemoteDeviceWrite\s*\(/, 'and written when it changes');
like($js, qr/function stageRemoteRestoreDevice\s*\(/, 'the device list restores it');
like($js, qr/stageRemoteDeviceWrite\(this,/, 'the picker saves its choice');
like($js, qr/'stage_remote_device:'/, 'through browser storage');
like($js, qr/stageRemoteGenericDevice/, 'including the Generic choice');

# The send says which road carried it, and a failure carries the preflight that
# names the stale LAN address or Bluetooth sighting.
like($js, qr/function stageRemoteRoadText\s*\(/, 'the note names the road a send took');
like($js, qr/'Sent over Bluetooth\.'/, 'Bluetooth for the relay road');
like($js, qr/'Sent over the LAN\.'/, 'the LAN for the HTTP road');
like($js, qr/function stageRemotePreflightText\s*\(/, 'a failure reads the preflight');
like($js, qr/preflight\.address_stale/, 'the stored LAN address can be flagged stale');
like($js, qr/preflight\.sighting_stale/, 'and the Bluetooth sighting too');
like($js, qr/function stageRemoteFailureText\s*\(/, 'the error and the preflight share one note');
like($js, qr/response\.via/, 'the success note reads the via field');

# --------------------------------------------------------------- honest errors
like($js, qr/endpoint\.configured/, 'an unconfigured endpoint is noticed');
like($js, qr/is not configured/, 'and reported as a named error');
like($js, qr/endpoint\.reachable === 0/, 'an unreachable endpoint is noticed');
like($js, qr/is unreachable/, 'and reported as a named error');
like($js, qr/stage_remote_error/, 'the error path has its own class');

# The route-not-there path: a 404 (or a non-ok payload) is a note, not a throw.
like($js, qr/IR routes are not available yet/, 'a missing route reads as a clear note');
like($js, qr/xhr\.status === 404/, 'a 404 is treated as the route being absent');
like($js, qr/stage_remote_unavailable/, 'the note has its own class');

# ------------------------------------------------------- held keys and the LCD
like($js, qr/function stageRemoteRepeatable\s*\(/, 'the continuous keys are named for hold-to-repeat');
like($js, qr/pointerdown/, 'holding a key starts the repeat');
like($js, qr/setInterval\(pressOnce, 160\)/, 'at a thumb\'s pace');
like($js, qr/pointerup pointerleave pointercancel/, 'and letting go stops it');
like($js, qr/stageRemoteHpPress\s*\(/, 'an accepted climate press echoes on the display');
like($js, qr/stage_remote_hp_display_hum/, 'the humidity reads on the strip too');
like($js, qr/No IR endpoints are attached/, 'with no emitter the handset still draws, keys disabled');

# ------------------------------------------------------------------ the bundle
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/stage_remote\.js}, 'the manager bundle loads the Remote script');
like($core,
	qr{/js/manager/stage\.js\s+/js/manager/stage_mixer\.js\s+/js/manager/stage_remote\.js},
	'and it sits immediately after stage.js and the Mixer');

# ------------------------------------------------------------------- the parse
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless defined $node && length $node && -x $node;
	my $output = `"$node" --check "$root/public/js/manager/stage_remote.js" 2>&1`;
	is($?, 0, 'node --check accepts the Remote script') or diag($output);
}

done_testing();

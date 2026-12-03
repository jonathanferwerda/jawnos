# tests-for: lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm templates/apps/remote.html.ep public/js/manager/remote.js public/js/manager/remote/ perl/help/topics_web.pl
# covers:    The House remote-desktop viewer: its routes, citizen lock, switch
#            room/pass start, the loopback relay, the DIVM frame decode and the
#            canonical input batch, plus its help topic.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../qa/lib", "t/lib", "qa/lib", "lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root js_source template_source help_source);
use Probe;

my $root = repo_root();

# ------------------------------------------------------------------- routes
my $routes = Probe::routes($root);
my %at = map { lc($_->{'method'}) . ' ' . $_->{'path'} => $_ } @$routes;

ok(exists $at{'get /manager/remote'}, 'the viewer page has a route');
is($at{'get /manager/remote'}{'action'}, 'action_9301', 'the page route reaches its action');
ok(exists $at{'post /manager/remote/start'}, 'the start route exists');
is($at{'post /manager/remote/start'}{'action'}, 'action_9302', 'the start route reaches its action');
ok(exists $at{'post /manager/remote/revoke'}, 'the pass revoke route exists');
is($at{'post /manager/remote/revoke'}{'action'}, 'action_9306', 'the revoke route reaches its action');
ok(exists $at{'websocket /manager/remote/ws'}, 'the loopback relay is a websocket route');
is($at{'websocket /manager/remote/ws'}{'action'}, 'action_9303', 'the relay route reaches its action');

# --------------------------------------------------------------- controller
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc2.pm");

sub action_body {
	my ($src, $name) = @_;
	my ($body) = $src =~ /(sub \Q$name\E\b.*?)(?=\nsub [A-Za-z_]\w*\b|\z)/s;
	return $body || '';
}

my $page = action_body($controller, 'action_9301');
my $start = action_body($controller, 'action_9302');
my $relay = action_body($controller, 'action_9303');
my $revoke_action = action_body($controller, 'action_9306');

like($page, qr/template => 'apps\/remote'/, 'the page renders the viewer template');
like($page, qr/window_maker/, 'the page is a manager window');
like($page, qr/session\('privilege'\) .* eq 'citizen'|privilege.*?eq 'citizen'/s, 'the page is citizen-only');
like($page, qr/guest_layouts\/denial/, 'a lower tier gets the denial page');

like($start, qr/jg_room_register/, 'Start registers a switch room');
like($start, qr/jg_room_pass/, 'Start mints the one-use pass');
like($start, qr/jg_join/, 'Start joins the room as this House');
like($start, qr/agent_ws/, 'Start returns the address the agent dials');
like($start, qr/viewer_ws/, 'Start returns the address the viewer dials');
like($start, qr/PORT_WS_PLAIN/, 'the local path prefers the plain loopback listener');
like($start, qr/mode eq 'local'/, 'the test relay has its own start mode');
like($start, qr/pass_ttl/, 'Start reads the chosen pass lifetime');
like($start, qr/revoke_id => \$revoke_id/, 'Start returns a one-use revoke id');
like($start, qr/REMOTE_PASS_TTL_OK/, 'and only accepts a listed lifetime');
like($controller, qr/REMOTE_PASS_TTL_CHOICES/, 'the lifetimes are a fixed list');

like($relay, qr/TEST PATH ONLY/, 'the relay names itself a test path');
like($relay, qr/remote_relay/, 'the relay pairs sockets by session');
like($relay, qr/\$c->on\(text/, 'the relay forwards text frames');
like($relay, qr/\$c->on\(binary/, 'the relay forwards binary frames');
like($relay, qr/remote_address/, 'the relay is loopback-only');
like($relay, qr/every_param\('grant'\)/, 'the relay accepts the local test token on both sockets');
like($revoke_action, qr/session\('privilege'\)/, 'the revoke route is citizen-only');
like($revoke_action, qr/context => 'remote_revoke'/, 'it reads the one-use revoke row');
like($revoke_action, qr/jg_room_revoke/, 'it revokes the pass at the switch');

# ----------------------------------------------------------------- template
my $template_file = "$root/templates/apps/remote.html.ep";
ok(-f $template_file, 'the viewer template exists');
my $template = template_source('apps/remote');
like($template, qr/id="remote_canvas"/, 'the template carries the picture canvas');
like($template, qr/js_script_urls\('public\/js\/manager\/remote\.js'\)/, 'the template loads the viewer script and its parts');
like($template, qr/id="remote_start_switch"/, 'the switch Start button is present');
like($template, qr/id="remote_pass_ttl"/, 'the pass lifetime is a dropdown');
like($template, qr/remote_pass_ttls/, 'the choices come from the controller');
like($template, qr/id="remote_start_local"/, 'the local relay button is present');
like($template, qr/id="remote_stop"/, 'the Stop button is present');
like($template, qr/subs::ui\(/, 'the template text goes through the translation helper');
like($template, qr/WebRTC data channel/, 'the template says the desktop rides a WebRTC data channel');
unlike($template, qr/relays signaling only, not this protocol|cannot carry this page/,
	'the template no longer claims the switch cannot carry the desktop');
like($template, qr/rendezvous only/, 'the template calls the switch the rendezvous only');

# --------------------------------------------------------------------- script
my $js = js_source('public/js/manager/remote.js');
my $part = "$root/public/js/manager/remote/01_viewer_iife.js";
ok(-f $part, 'the viewer script has its IIFE part');
my $webrtc = "$root/public/js/manager/remote/02_webrtc.js";
ok(-f $webrtc, 'the viewer has a WebRTC transport part');
like(read_file("$root/public/js/manager/remote.js"), qr/\[\[js-split\]\]/, 'the index carries a split manifest');
like(read_file("$root/public/js/manager/remote.js"), qr/01_viewer_iife\.js/, 'the manifest names the part');
like(read_file("$root/public/js/manager/remote.js"), qr/02_webrtc\.js/, 'the manifest names the WebRTC part');
like($js, qr/jawnosRemoteWebrtc/, 'the viewer calls the WebRTC transport seam');
like($js, qr/jawnos-remote/, 'the WebRTC channel is labelled jawnos-remote');

like($js, qr/FRAME_MAGIC = 0x4D564944/, 'the decoder names the DIVM little-endian magic');
like($js, qr/getUint32\(0, true\)/, 'the magic is read at offset 0, little-endian');
like($js, qr/getFloat64\(4, true\)/, 'media time is an LE f64 at offset 4');
like($js, qr/getUint32\(12, true\)/, 'seq is an LE u32 at offset 12');
like($js, qr/seq <= R\.lastSeq/, 'a stale frame is dropped');
like($js, qr/new Uint8Array\(buf, 16\)/, 'the JPEG starts after the 16-byte header');
like($js, qr/0xFF.*0xD8.*0xFF/s, 'the JPEG signature is checked');

like($js, qr/case 'hello'/, 'the viewer handles hello');
like($js, qr/type: 'welcome'/, 'the viewer answers welcome');
like($js, qr/case 'ping'/, 'the viewer handles ping');
like($js, qr/type: 'pong'/, 'the viewer answers pong');
like($js, qr/case 'stop'/, 'the viewer handles stop');
like($js, qr/type: 'ack'/, 'the viewer acknowledges frames');
like($js, qr/clipboard_get/, 'the viewer can ask for the clipboard');
like($js, qr/clipboard_set/, 'the viewer can set the clipboard');
like($js, qr/clipboardText\('paste'/, 'the viewer can paste');

like($js, qr/KEY_NAMES/, 'the canonical key-name table is present');
like($js, qr/MODIFIER_KEYS/, 'the canonical modifier table is present');
like($js, qr/Control_L/, 'a canonical modifier name is sent');
like($js, qr/KP_Enter/, 'a canonical keypad name is sent');
like($js, qr/type: 'input', events: batch/, 'input leaves as {type:"input",events:[...]}');
like($js, qr/msg\.to = R\.agentJti/, 'a batch is addressed to the agent jti');
like($js, qr/pass_ttl/, 'the viewer sends the chosen pass lifetime');
like($js, qr/function revokePass/, 'the viewer spends the revoke id');
like($js, qr/sendBeacon\('\/manager\/remote\/revoke'/, 'a pagehide uses a beacon');
like($js, qr/t: 'move', x:/, 'pointer moves are normalized fractions');
like($js, qr/t: 'wheel', dy:/, 'the wheel is sent');
like($js, qr/t: 'release'/, 'release is sent before the session ends');

# ------------------------------------------------------ consent before hello
# The agent sends a pending consent before its contract hello; the viewer must
# accept it, show the wait and start nothing, still waiting for the real hello.
like($js, qr/type !== 'hello' && type !== 'consent'/, 'the data channel accepts consent before the hello');
like($js, qr/if \(type === 'hello'\) \{ W\.welcomed = true; \}/, 'only the real hello marks the channel welcomed');
like($js, qr/case 'consent':/, 'the viewer handles the consent message');
like($js, qr/msg\.state === 'pending'/, 'a pending consent is the state the viewer shows');
like($js, qr/Waiting for the customer to allow/, 'the waiting status uses the on-screen words');

my ($consent) = $js =~ /case 'consent':(.*?)case 'join':/s;
ok($consent, 'the consent branch is followed by the join branch');
unlike($consent, qr/startDeskAppointment/, 'a consent starts no desktop row');
my ($hello) = $js =~ /function onHello\(hello\) \{(.*?)\n\t\}/s;
ok($hello, 'the viewer has an onHello');
like($hello, qr/startDeskAppointment\(\)/, 'the desktop row starts on hello, after Allow');

# ----------------------------------------------------- stale status recovery
# rxAt only moves on the room socket, so data-channel frames must refresh it and
# restore the Live status the ping timer replaced with a warning.
like($js, qr/function markRx\(\)/, 'the viewer has a markRx');
like($js, qr/R\.stale && R\.live/, 'markRx only restores a live session');
like($js, qr/function onMessage\(data\) \{\s*markRx\(\);/, 'onMessage refreshes rx at the top');
like($js, qr/function drawFrame\(buf\) \{\s*markRx\(\);/, 'drawFrame refreshes rx at the top');
like($js, qr/R\.liveStatus = T\('Live'\)[\s\S]{0,90}R\.stale = false;/, 'onHello stores the live status and clears stale');
like($js, qr/R\.stale = true;\s*setStatus\(T\('The agent stopped answering\.'\)\)/s,
	'the ping timer arms the stale flag before the warning');

# syntax, when node is available
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 4 unless $node && -x $node;
	my $part_rc = system($node, '--check', $part);
	is($part_rc, 0, 'the viewer IIFE parses');
	my $webrtc_rc = system($node, '--check', $webrtc);
	is($webrtc_rc, 0, 'the WebRTC part parses');
	my $index_rc = system($node, '--check', "$root/public/js/manager/remote.js");
	is($index_rc, 0, 'the viewer index parses');
	my $concat = read_file("$root/public/js/manager/remote.js") . "\n" . read_file($part) . "\n" . read_file($webrtc);
	my ($fh, $tmp) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh $concat;
	close $fh;
	my $all_rc = system($node, '--check', $tmp);
	is($all_rc, 0, 'the index and part parse as one script');
}

# ------------------------------------------------------- protocol conformance
# The contract's own header vector: media 12.5, seq 2, before the JPEG.
my @bytes = map { hex } split / /, '44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00';
my $magic = unpack('V', pack('C4', @bytes[0 .. 3]));
my $seq = unpack('V', pack('C4', @bytes[12 .. 15]));
is($magic, 0x4D564944, 'the conformance vector carries the DIVM magic');
is($seq, 2, 'the conformance vector carries seq 2');
like($js, qr/getUint32\(0, true\) !== FRAME_MAGIC/, 'the decoder rejects a frame whose magic does not match');

# --------------------------------------------------------------------- help
require "$root/perl/help.pl";
my $topic = $help::topic{'remote'};
ok(ref $topic eq 'HASH', 'the help registry has the remote topic');
is($topic->{'app'} // '', 'remote', 'the topic names the app page it explains');
is($topic->{'category'} // '', 'apps', 'the topic is an app topic');
ok(length($topic->{'summary'} // ''), 'the topic has a summary');
is(ref $topic->{'body'}, 'ARRAY', 'the topic has a body');
is(ref $topic->{'steps'}, 'ARRAY', 'the topic has steps');
ok($help::topic{'network'}, 'the related Network topic exists');
my $resolved = help::get('remote');
is(ref $resolved, 'HASH', 'the topic resolves through help::get');
is($resolved->{'title'}, 'Remote screen', 'the resolved title is the app name');
for my $file (@{ $topic->{'templates'} || [] }) {
	ok(-e "$root/$file", "the topic names the existing file $file");
}
like(help_source(), qr/\$topic\{'remote'\}/, 'the topic lives in a help part');
ok(grep { $_ eq 'Pass lasts' } @{ $topic->{'controls'} || [] }, 'the help lists the Pass lasts control');
like(join(' ', @{ $topic->{'body'} || [] }), qr/one minute to two hours/, 'the help names the selectable pass lifetime');
like(join(' ', @{ $topic->{'body'} || [] }), qr/revokes the pass/, 'the help says the House revokes the pass');
my $body = join(' ', @{ $topic->{'body'} || [] });
like($body, qr/WebRTC data channel/, 'the help says the desktop rides a WebRTC data channel');
like($body, qr/rendezvous only/, 'the help calls the switch the rendezvous only');
like($body, qr/local test relay/, 'the help keeps the local relay as a test path');
like($body, qr/asks the customer\'s permission/, 'the help names the agent\'s consent step');
unlike($body, qr/cannot carry this page|local test relay is the working picture path/,
	'the help no longer claims the switch cannot carry the desktop');

# ----------------------------------------------------------- screen and media
# A 16:9 desktop in a short manager window used to lose its top and bottom: the
# canvas had a fixed 70vh cap inside an overflow-hidden stage. The viewer now
# sizes the picture to the largest in-aspect box, and can go full screen or
# maximize. Sound and both cameras are controls over the same data channel.
like($template, qr/id="remote_fullscreen"/, 'the page offers full screen');
like($template, qr/id="remote_maximize"/, 'the page offers maximize');
like($template, qr/id="remote_mic"/, 'the page offers the microphone');
like($template, qr/id="remote_speaker"/, 'and the other machine\'s sound');
like($template, qr/id="remote_agent_cam"/, 'and the other machine\'s camera');
like($template, qr/id="remote_self_cam"/, 'and this device\'s camera');
like($template, qr/id="remote_agent_cam_view"/, 'with a place to draw it');
like($template, qr/id="remote_self_cam_view"/, 'and a local preview');
like($template, qr/class="remote_viewer_stage"/, 'the picture has a named stage');
unlike($template, qr/max-height:70vh/, 'the old 70vh cap is gone');
like($template, qr/\.remote_viewer_stage\.maximized/, 'the stage has a maximized form');
like($template, qr/:fullscreen/, 'and a full-screen form');

like($js, qr/function fitCanvas/, 'the viewer fits the whole screen inside the stage');
like($js, qr/scale = Math\.min\(w \/ sw, h \/ sh\)/, 'preserving the screen aspect ratio');
like($js, qr/function toggleFullscreen/, 'full screen is a viewer action');
like($js, qr/function toggleMaximize/, 'so is maximize');
like($js, qr/requestFullscreen/, 'using the browser API');
like($js, qr/function loadBranding/, 'the House mark and theme are gathered');
like($js, qr/logo: \{ w: w, h: h, rgba:/, 'the mark is sent as raw RGBA');
like($js, qr/audio: true/, 'welcome says the viewer can play audio');
like($js, qr/camera: true/, 'and show camera pictures');
like($js, qr/function playPcm/, 'the agent microphone is played here');
like($js, qr/function sendCameraFrame/, 'this camera is sent as JCAM');
like($js, qr/function drawCamera/, 'and the agent camera is drawn');
like($js, qr/CAMERA_MAGIC/, 'the JCAM magic is named');

my $web = read_file("$root/public/js/manager/remote/02_webrtc.js");
like($web, qr/KIND_CAMERA = 2/, 'chunk kind 2 is a camera frame');
like($web, qr/function sendCamera/, 'the data channel can send one');
like($web, qr/done\.kind === KIND_CAMERA/, 'and routes an incoming one to the viewer');

done_testing();

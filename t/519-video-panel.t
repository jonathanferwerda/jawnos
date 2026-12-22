# tests-for: templates/studio/markup.html.ep templates/studio/style.html.ep public/js/manager/studio/22_video_switcher.js public/js/manager/studio/21_video_engine.js perl/help/topics_apps.pl
# covers:    The Video panel: its taskbar entry and stable ids, the program canvas
#            and hidden monitor videos moved out of the transport, the source list
#            (every video take, Test pattern, Music and the engine's own Record
#            takes), the Cut/Fade/Wipe switch, the engine hooks the FX/overlay
#            parts fill, and the help topic. Structure only; pixels and a live
#            engine are not asserted.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

my $markup   = slurp("$root/templates/studio/markup.html.ep");
my $style    = slurp("$root/templates/studio/style.html.ep");
my $index    = slurp("$root/public/js/manager/studio.js");
my $engine   = slurp("$root/public/js/manager/studio/21_video_engine.js");
my $switcher = slurp("$root/public/js/manager/studio/22_video_switcher.js");

# --- the taskbar and the panel ----------------------------------------------
like($markup, qr/data-panel="video"[^\n]*<%= &subs::ui\('Video'\) %>/,
	'the taskbar carries a Video entry');
like($markup, qr/class="studio_panel_task[^"]*"[^\n]*data-panel="video"/,
	'the Video entry is a panel task');
like($markup, qr/id="studio_video_panel"[^\n]*class="studio_panel"[^\n]*data-panel="video"/,
	'the Video panel is an interior window of the studio desk');
like($markup, qr/data-studio-drag="video"/, 'the Video panel has a drag handle');
like($markup, qr/class="studio_panel_pin[^"]*"[^\n]*data-panel="video"/, 'the Video panel has a pin');
like($markup, qr/data-panel="video"[^\n]*Minimize this panel/, 'the Video panel has a Minimize button');
like($markup, qr/data-panel="video"[^\n]*Maximize or restore this panel/, 'the Video panel has a Maximize button');
like($markup, qr/data-studio-resize="video"/, 'the Video panel has a corner grip');
like($markup, qr/data-studio-bottom="video"/, 'the Video panel has a bottom grip');

# --- the stable ids the next round builds on ---------------------------------
foreach my $id (qw(
	studio_video_panel studio_video_program studio_video_engine
	studio_video_sources studio_video_switcher studio_video_fx
	studio_video_overlay studio_video_status
)) {
	like($markup, qr/id="\Q$id\E"/, "the panel carries #$id");
}
like($markup, qr/id="studio_selection_bounce"[^\n]*video board/,
	'the Bounce hint names the video board too');
like($markup, qr/id="studio_video_take_sources"/, 'the take list has its own container');
like($markup, qr/id="studio_video_engine_toggle"/, 'the engine preview button is in the panel');
like($markup, qr/id="studio_video_engine_source"/, 'the engine source selector is in the panel');
like($markup, qr/id="studio_video_switch_duration"/, 'the switch duration is in the panel');

# --- the monitor moved out of the transport ----------------------------------
my ($transport) = $markup =~ /(id="studio_transport_panel"[\s\S]*?)(?=id="studio_video_panel")/;
ok(defined $transport && length $transport, 'the transport panel was found');
unlike($transport, qr/id="studio_video_engine"/, 'the engine canvas is not in the transport row');
unlike($transport, qr/id="studio_video_monitor/, 'the monitor videos are not in the transport row');
like($transport, qr/id="studio_video_toggle"/, 'the camera record-arm stays on the transport');

my ($panel) = $markup =~ /(id="studio_video_panel"[\s\S]*?)(?=id="studio_open_dialog")/;
ok(defined $panel && length $panel, 'the Video panel markup was found');
like($panel, qr/id="studio_video_program"[\s\S]*id="studio_video_engine"/,
	'the program canvas sits inside the program box');
like($panel, qr/id="studio_video_program"[\s\S]*id="studio_video_monitor"/,
	'the hidden monitor videos sit inside the program box');
like($panel, qr/id="studio_video_monitors"[\s\S]*id="studio_video_monitor_/, 'the per-channel monitor ids survive the move');
like($panel, qr/id="studio_video_monitors"[^>]*class="studio_video_monitors"/,
	'the monitor strip is a visible container, not a hidden span');
unlike($panel, qr/id="studio_video_monitors"[^>]*style="display:none;"/,
	'the monitor strip is not hidden');
like($panel, qr/class="studio_video_monitor_tile"[^>]*data-video-channel="<%=\s*\$ch\s*%>"/,
	'each tile names its channel');
like($panel, qr/class="studio_video_monitor_label"/, 'each tile carries a label');
like($panel, qr/class="studio_video_monitor_preview[^>]*aria-pressed="false"/,
	'each tile has a Preview toggle');

# --- the sources and the switch ---------------------------------------------
like($markup, qr/data-video-kind="test"[^\n]*Test pattern/, 'the source list offers Test pattern');
like($markup, qr/data-video-kind="music"[^\n]*Music/, 'the source list offers Music');
like($markup, qr/data-video-switch="cut"/, 'the switcher has Cut');
like($markup, qr/data-video-switch="fade"/, 'the switcher has Fade');
like($markup, qr/data-video-switch="wipe"/, 'the switcher has Wipe');
like($markup, qr/id="studio_video_fx"[^>]*>\s*<\/div>/, 'the FX container starts empty');
like($markup, qr/id="studio_video_fx_home"/, 'the video rack has a home in the Video panel');
like($markup, qr/id="studio_video_fx_home"[^>]*>\s*<div id="studio_video_fx"/,
	'the video rack starts in its home');
like($markup, qr/data-board-mode="audio"[^\n]*Audio/, 'the pedalboard has an Audio mode');
like($markup, qr/data-board-mode="video"[^\n]*Video/, 'the pedalboard has a Video mode');
like($markup, qr/id="studio_video_fx_slot"/, 'the pedalboard has a slot for the video rack');
like($markup, qr/id="studio_video_fx_slot"[\s\S]*?Video effects apply to the program, not this track/,
	'the slot says the video FX apply to the program');
like($markup, qr/id="studio_video_overlay"[^>]*>\s*<\/div>/, 'the overlay container starts empty');

# --- the switcher script -----------------------------------------------------
like($switcher, qr/studioVideoSwitcherVideoTakes/, 'the switcher enumerates the song takes');
like($switcher, qr/mixer\[ch\][^\n]*media\.out|media\.out/, 'it reads each channel\'s media.out');
like($switcher, qr{/video/i\.test\(encoding\)}, 'it keeps takes whose encoding names video');
like($switcher, qr{/recording/i\.test\(encoding\)}, 'it drops a recording still in flight');
like($switcher, qr/studioMediaTakeName/, 'it labels a take with the Media sheet\'s name');
like($switcher, qr/studio_track_name\[channel/, 'it labels a take with its track name');
like($switcher, qr/take_file/, 'a recorded take file is a server-backed source');
like($switcher, qr/file_open/, 'an imported file link is a server-backed source');
like($switcher, qr/serverSrc/, 'the upload path\'s serverSrc is honoured');
like($switcher, qr/The take is still a browser blob; save or import it as a server file first/,
	'a blob take shows the manager\'s sentence');
like($switcher, qr/studioVideoSwitcherBlobText/, 'the sentence is available to the status line');
like($switcher, qr/kind: 'test'/, 'Test pattern builds a test source');
like($switcher, qr/kind: 'music'/, 'Music builds a music source');
like($switcher, qr/kind: 'take', src: src/, 'a video take builds a take source');
like($switcher, qr/source\.ch = takeCh/, 'a take source carries its channel');
like($switcher, qr/studioVideoEngineRecordings/,
	'the takes the engine recorded join the source list');
like($switcher, qr/track: 'Recording'/, 'an engine recording is labelled Recording');
like($switcher, qr/=== 'recording'\) \{ return; \}/,
	'a take still being written is not a source');
like($switcher, qr/studioVideoEngineSwitch/, 'a running switch asks the engine to switch in place');
like($switcher, qr/studioVideoEngineStop/, 'a fallback switch stops the current preview first');
like($switcher, qr/studioVideoEngineStart\(source/, 'a fallback switch starts the chosen source');
like($switcher, qr/fail: function \(\) \{ studioVideoSwitcherRestore\(hold\)/,
	'a failed fallback switch restores the last good frame');
like($switcher, qr/studioVideoEngineTransitionFrame/, 'the switcher draws its own transition');
like($switcher, qr/globalAlpha = 1 - progress/, 'Fade mixes the old frame out over the duration');
like($switcher, qr/ctx\.clip\(\)/, 'Wipe reveals the new frame through a moving clip');
like($switcher, qr/studioVideoSwitcherDuration/, 'the duration is read and bounded');
like($switcher, qr/\$\(document\)\.on\('click', '#studio_video_sources \.studio_video_source'/,
	'a source press is wired');

# --- multi-camera ------------------------------------------------------------
like($switcher, qr/function studioVideoCameras\(\)/, 'the switcher enumerates the live cameras');
like($switcher, qr/\/manager\/studio\/cameras/, 'the page asks the manager for the engine cameras');
like($switcher, qr/function studioVideoEngineCamerasLoad\(/, 'one loader fetches the native camera list');
like($switcher, qr/data-video-kind': 'engine_camera/, 'a native camera is a source kind of its own');
like($switcher, qr/kind: 'camera',/, 'a native camera source is planned as a camera');
like($switcher, qr/studioVideoEngineCameraDevice = device/, 'choosing a native camera remembers its device');
like($switcher, qr/studioVideoCameraFallback\(\)/, 'the browser camera path stays the fallback');
like($switcher, qr/media\.active[^\n]*media\.video/, 'only an active video channel is a camera');
like($switcher, qr/plug\['type'\] !== 'usermedia'/, 'a camera is a usermedia plug');
like($switcher, qr/plug\['av'\][^\n]*indexOf\('v'\)/, 'the plug must carry a video kind');
like($switcher, qr/function studioVideoCamerasRender\(\)/, 'the tiles are rendered from the live list');
like($switcher, qr/video\.srcObject = cam\.stream/, 'a tile binds the camera stream');
like($switcher, qr/data-video-displayed/, 'a tile is marked as program or preview');
like($switcher, qr/studio_video_monitor_program/, 'the program tile has its own class');
like($switcher, qr/studio_video_monitor_previewed/, 'the preview tile has its own class');
like($switcher, qr/var studioVideoDisplayed = \{ program: null, preview: null \};/,
	'the selection keeps one program and one preview');
like($switcher, qr/function studioVideoCameraSet\(kind, ch, quiet\)/, 'one helper sets the selection');
like($switcher, qr/#studio_video_monitors \.studio_video_monitor_tile/, 'a tile press is wired');
like($switcher, qr/#studio_video_monitors \.studio_video_monitor_preview/, 'the Preview toggle is wired');

# --- the plan map ------------------------------------------------------------
like($switcher, qr/studioInputStreamGrabber\(ch, 'preview'\)/, 'the selection opens a camera without an arm');
like($switcher, qr/function studioVideoCameraEnsure\(ch, on\)/, 'one helper opens and closes the selected camera');
like($switcher, qr/if \(armedOpen\) \{ return false; \}/, 'an armed track keeps its own camera');
like($switcher, qr/function studioVideoCameraPlanSources\(\)/, 'the plan map is one function');
like($switcher, qr/sources\[name\] = row/, 'each displayed camera is a source');
like($switcher, qr/displayed\.push\(name\)/, 'each displayed camera joins the displayed list');
like($switcher, qr/kind: 'publish', width: size\.width, height: size\.height, fps: size\.fps/,
	'a camera source publishes at the monitor size and 15 fps');
like($switcher, qr/studioVideoFxBuildPlan\(studioVideoFxStateFor\(ch\)\)/,
	'each camera uses its own track board');
like($switcher, qr/var STUDIO_VIDEO_CAMERA_SIZE = \{ width: 1280, height: 720, fps: 15 \}/,
	'every camera publishes at one fixed 1280x720/15 size');
like($switcher, qr/return \{ width: STUDIO_VIDEO_CAMERA_SIZE\.width, height: STUDIO_VIDEO_CAMERA_SIZE\.height, fps: STUDIO_VIDEO_CAMERA_SIZE\.fps \};/,
	'the plan and publisher share that size');
like($switcher, qr/return \{ kind: 'publish', id: 'cam' \+ ch, ch: ch \};/,
	'the program source carries the camera id and channel');

# --- the binary publisher ----------------------------------------------------
like($switcher, qr/\[u8 id_len\]\[id utf8\]\[u32 BE payload_len\]/, 'the frame header is documented');
like($switcher, qr/bytes\[0\] = id\.length/, 'the frame starts with the id length');
like($switcher, qr/setUint32\(1 \+ id\.length, image\.data\.length\)/, 'the payload length is big-endian u32');
like($switcher, qr/bytes\.set\(image\.data, header\)/, 'the RGBA pixels follow the header');
like($switcher, qr/socket\.send\(buffer\)/, 'the frame goes on the engine socket');
like($switcher, qr/function studioVideoPublisherApply\(ports\)/, 'the publisher follows publish_ports');
like($switcher, qr/studioVideoPublishPorts\[name\]/, 'a publisher needs a port for its channel');
like($switcher, qr/studioVideoDisplayedList\(\)/, 'only displayed channels are considered');
like($switcher, qr/if \(!wanted\[name\]\) \{ studioVideoPublisherStop\(name\); \}/,
	'a channel that is no longer displayed stops');

# --- the browser fallback ----------------------------------------------------
like($switcher, qr/function studioVideoCameraFallback\(\)/, 'the camera is the program without the engine');
like($switcher, qr/studio_video_program_camera/, 'the fallback uses the program-box camera');
like($switcher, qr/studioVideoFxBrowserApply\(studioVideoFxStateFor\(ch\), node\)/,
	'the fallback wears its own track board');

# --- the next-round hooks in the engine part --------------------------------
like($engine, qr/typeof studioVideoEnginePlanExtras === 'function'/,
	'the plan calls studioVideoEnginePlanExtras only when it is defined');
like($engine, qr/studioVideoEnginePlanExtras\(source\)/, 'the extras receive the resolved source');
like($engine, qr/for \(var key in extras\)/, 'the extras are merged into the plan');
like($engine, qr/typeof studioVideoEngineDrawOverlay === 'function'/,
	'the frame calls studioVideoEngineDrawOverlay only when it is defined');
like($engine, qr/putImageData[\s\S]*studioVideoEngineDrawOverlay\(ctx, width, height\)/,
	'the overlay is painted after putImageData');
like($engine, qr/studioVideoEngineTransitionFrame\(ctx, width, height\)/,
	'the frame offers the switcher its transition hook');
like($engine, qr/studioVideoEngineHandlers/, 'a failed start can notify its caller');
like($engine, qr/studioVideoEnginePlanPending/, 'the plan/start sequence guard survives');

# --- the split manifest ------------------------------------------------------
foreach my $part (qw(22_video_switcher.js 23_video_fx.js 24_video_overlay.js)) {
	like($index, qr/\Q$part\E/, "the studio index names $part");
	ok(-f "$root/public/js/manager/studio/$part", "$part exists");
}
my @named = $index =~ /\b(2[1-4]_[a-z0-9_]+\.js)\b/g;
is_deeply(\@named, [qw(21_video_engine.js 22_video_switcher.js 23_video_fx.js 24_video_overlay.js)],
	'the video parts are listed in name order');

# --- the stylesheet ----------------------------------------------------------
like($style, qr/#studio_video_panel\s*\{/, 'the panel has its own styles');
like($style, qr/#studio_video_engine\s*\{[\s\S]*?object-fit:\s*contain/, 
	'the program canvas is fitted to its box');
like($style, qr/#studio_video_program_camera\s*\{/, 'the fallback camera has its own styles');
like($style, qr/\.studio_video_monitors\s*\{[^}]*display:\s*grid/, 'the monitor tiles are a grid');
like($style, qr/\.studio_video_monitor_tile\s*\{/, 'a tile has its own styles');
like($style, qr/\.studio_video_monitor_tile\.studio_video_monitor_program\s*\{/, 'the program tile is outlined');
like($style, qr/\.studio_video_monitor_tile\.studio_video_monitor_previewed\s*\{/, 'the preview tile is outlined');
like($style, qr/\.video_fx_pedal\s*\{/, 'the stylesheet dresses the pedal case');
like($style, qr/\.video_fx_pedal_led\s*\{/, 'the stylesheet draws the pedal LED');
like($style, qr/\.video_fx_pedal:has\(input\[type="checkbox"\]:checked\) \.video_fx_pedal_led/,
	'the LED lights when the pedal is on');
like($style, qr/\.video_fx_pedal_foot\s*\{/, 'the stylesheet draws the pedal foot');
like($style, qr/\.video_fx_pedal_fields\s*\{/, 'the stylesheet lays out the fields row');
like($style, qr/\.video_fx_pedal_always \.video_fx_pedal_led\s*\{/, 'the always-on pedal LED is lit');
like($style, qr/\.video_fx_pedal_fields input:not\(\[type="checkbox"\]\)[\s\S]*?box-shadow:\s*inset/,
	'the fields row inputs read as inset pedal controls');

# --- the help topic ----------------------------------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'studio'};
ok(ref $topic eq 'HASH', 'the studio help topic exists');
my $controls = join("\n", @{ $topic->{'controls'} || [] });
like($controls, qr/Choose the video the program shows/, 'the help names the source list');
like($controls, qr/Switch to the chosen video with a hard cut/, 'the help names Cut');
like($controls, qr/Fade from the current picture to the chosen video/, 'the help names Fade');
like($controls, qr/Wipe from the current picture to the chosen video/, 'the help names Wipe');
like($controls, qr/How long a fade or wipe takes, in seconds/, 'the help names Duration');
my $body = join("\n", @{ $topic->{'body'} || [] });
like($body, qr/The Video panel holds that preview/, 'the help body explains the Video panel');
like($body, qr/Fade and Wipe keep the last frame/, 'the help body explains the client-side transition');
like($body, qr/The engine performs the switch/,
	'the help body explains the engine-side switch');
like($body, qr/browser draws a transition only as a fallback/,
	'and the browser transition is the fallback');


# --- the dedicated Bounce video door ----------------------------------------
like($markup, qr/id="studio_video_bounce"/, 'the Video panel has a Bounce video button');
like($markup, qr/Bounce video/, 'the button is labelled Bounce video');
like($markup, qr/Bounce the selected range or video take through its track/, 'its hint names the range or take');
like($switcher, qr/#studio_video_bounce/, 'the button is wired');
like($switcher, qr/studioVideoBounceSelection\(sel\)/, 'it uses the video-only selection bounce');


# --- the bounce progress line -----------------------------------------------
like($markup, qr/id="studio_video_bounce_progress"/, 'the Video panel has a bounce progress bar');
like($markup, qr/id="studio_video_bounce_status"/, 'and a bounce status line');
like($markup, qr/role="status" aria-live="polite"/, 'the status line is announced');
like($style, qr/\.studio_video_bounce_progress\s*\{/, 'the progress bar is styled');


# --- cancel the long bounce --------------------------------------------------
like($markup, qr/id="studio_video_bounce_cancel"/, 'the bounce line has a Cancel button');
like($markup, qr/Stop this bounce/, 'the button says what it does');
like($style, qr/\.studio_video_bounce_cancel\s*\{/, 'the Cancel button is styled');
like($switcher, qr/#studio_video_bounce_cancel/, 'the Cancel button is wired');
like($switcher, qr/studioVideoBounceCancelRequest/, 'and asks the bounce to stop');


# --- cancel on the selection bar too ----------------------------------------
like($markup, qr/id="studio_selection_bounce_cancel"/, 'the selection bar has a Cancel button');
like($markup, qr/id="studio_selection_bounce_cancel"[^\n]*Stop this bounce/, 'it shares the Cancel hint');
like($switcher, qr/#studio_video_bounce_cancel, #studio_selection_bounce_cancel/, 'both cancel doors share the handler');

done_testing();

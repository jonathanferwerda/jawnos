# tests-for: templates/studio/markup.html.ep public/js/manager/studio/21_video_engine.js public/js/manager/studio/01_transport.js perl/help/topics_apps.pl
# covers:    The Studio video engine preview: its hidden canvas, the green screen
#            toggle beside Camera, the Record button and its engine commands, the
#            WebSocket to /manager/studio/video that sends plan/start/stop/record
#            and paints JVID RGBA frames, and the help topic that names both
#            buttons. Structure only; pixels are not asserted.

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

my $markup = slurp("$root/templates/studio/markup.html.ep");
my $index  = slurp("$root/public/js/manager/studio.js");
my $engine = slurp("$root/public/js/manager/studio/21_video_engine.js");
my $transport = slurp("$root/public/js/manager/studio/01_transport.js");
my ($video_panel) = $markup =~ /(id="studio_video_panel"[\s\S]*?)(?=id="studio_open_dialog")/;

# --- the markup --------------------------------------------------------------
like($markup, qr/id="studio_video_engine"/, 'the markup carries the engine canvas');
like($markup, qr/id="studio_video_engine"[^\n]*class="studio_video_engine"/,
	'the canvas carries its class');
like($markup, qr/id="studio_video_engine"[^\n]*aria-label="<%= &subs::ui\('Video engine preview'\) %>"/,
	'the canvas has an accessible name');
like($markup, qr/id="studio_video_engine"[^\n]*style="display:none;"/,
	'the canvas stays hidden until the preview starts');

# --- the browser fallback camera --------------------------------------------
like($markup, qr/id="studio_video_program"[\s\S]*id="studio_video_program_camera"/,
	'the program box carries a camera fallback');
like($markup, qr/id="studio_video_program_camera"[^\n]*style="display:none;"/,
	'the fallback stays hidden until a camera is chosen');

like($markup, qr/id="studio_video_engine_toggle"/, 'the markup carries the engine toggle');
like($markup, qr/id="studio_video_engine_toggle"[^\n]*hint="<%= &subs::ui\('Preview the video engine on this channel'\) %>"/,
	'the toggle names the preview in its hint');
like($markup, qr/id="studio_video_engine_toggle"[^\n]*src="[^"]*green screen\.png/, 
	'the toggle reuses an existing icon');
like($video_panel, qr/id="studio_video_engine_toggle"/,
	'the engine toggle sits in the Video panel');
like($markup, qr/id="studio_video_toggle"[\s\S]*id="studio_video_panel"/,
	'the camera toggle stays on the transport, ahead of the Video panel');

like($markup, qr/id="studio_video_record"/, 'the markup carries the record button');
like($markup, qr/id="studio_video_record"[^\n]*class="studio_video_record hover"/,
	'the record button carries its class');
like($markup, qr/id="studio_video_record"[^\n]*aria-pressed="false"/,
	'the record button starts unpressed');
like($markup, qr/id="studio_video_record"[^\n]*Record the program to a video take/,
	'the record button names the take in its hint');
like($video_panel, qr/id="studio_video_record"/, 'the record button sits in the Video panel');

# --- the source selector -----------------------------------------------------
like($markup, qr/id="studio_video_engine_source"/, 'the markup carries the source selector');
like($markup, qr/id="studio_video_engine_source"[^\n]*hint="<%= &subs::ui\('Choose what the video engine previews'\) %>"/,
	'the selector names what it chooses in its hint');
like($markup, qr/<option value="test">.*Test pattern/,
	'the selector offers the test pattern');
like($markup, qr/<option value="take">.*Selected video take/,
	'the selector offers the selected video take');
like($markup, qr/<option value="music">.*Music file/,
	'the selector offers the Music file');
like($markup, qr/id="studio_video_engine_toggle"[\s\S]*id="studio_video_engine_source"/,
	'the selector sits beside the engine toggle');

# --- the split manifest ------------------------------------------------------
like($index, qr/21_video_engine\.js/,
	'the studio index names the engine part in its manifest');

# --- the socket and the plan -------------------------------------------------
like($engine, qr{/manager/studio/video}, 'the part opens the engine socket');
like($engine, qr/'wss:\/\/'[\s\S]*'ws:\/\/'|'ws:\/\/'[\s\S]*'wss:\/\/'/,
	'the socket follows the page protocol');
like($engine, qr/action:\s*'plan'/, 'the part sends the plan action');
like($engine, qr/action:\s*'start'/, 'the part sends the start action');
like($engine, qr/action:\s*'stop'/, 'the part sends the stop action');

# --- the source object -------------------------------------------------------
like($engine, qr/studio_video_engine_source/, 'the part reads the source selector');
like($engine, qr/studioVideoCameraMode/, 'camera mode is honoured by the source');
like($engine, qr/studioVideoEngineCameraDevice/, 'a native engine camera device is honoured by the source');
like($engine, qr/kind: 'camera',/, 'the source sends the native camera kind');
like($engine, qr/studioVideoCameraProgramSource\(\)/, 'the program camera is a source');
like($engine, qr/kind:\s*'test'/, 'the test choice builds a test source');
like($engine, qr/kind:\s*'take',\s*src:\s*src/, 'the take choice carries the selected take src');
like($engine, qr/takeSource\.ch = Number\(take\.ch\)/, 'a take source carries its channel');
like($engine, qr/kind:\s*'music'/, 'the music choice builds a music source');
like($engine, qr/\^blob:/i, 'a blob take is recognised');
like($engine, qr/browser blob; save or import it as a server file first/,
	'a blob take shows the manager\'s sentence');
like($engine, qr/action:\s*'plan',\s*source:\s*source/, 'the plan carries the resolved source');
like($engine, qr/studioVideoEnginePlanPending/, 'start waits for the plan reply');
like($engine, qr/if\s*\(studioVideoEnginePlanPending\)\s*\{[\s\S]*?action:\s*'start'/,
	'start follows a successful plan reply');

# --- the publish ports -------------------------------------------------------
like($engine, qr/reply\.publish_ports/, 'a reply may carry publish_ports');
like($engine, qr/studioVideoPublisherApply\(reply\.publish_ports\)/,
	'the publisher follows the manager\'s ports');
like($engine, qr/studioVideoPublisherStopAll\(\)/,
	'stopping the engine stops its publishers');
like($engine, qr/#studio_video_monitor, #studio_video_program_camera/,
	'the engine hides only the program camera, not the monitor tiles');

# --- the frame parser --------------------------------------------------------
like($engine, qr/'JVID'/, 'the parser checks the JVID magic');
like($engine, qr/getUint16\(4\)/, 'the parser reads the version at byte 4');
like($engine, qr/getUint32\(8\)/, 'the parser reads the width at byte 8');
like($engine, qr/getUint32\(12\)/, 'the parser reads the height at byte 12');
like($engine, qr/getUint32\(16\)/, 'the parser reads the stride at byte 16');
like($engine, qr/\b32\b/, 'the parser starts the pixels at byte 32');
like($engine, qr/byteLength\s*<\s*32/, 'the parser rejects a short frame');
like($engine, qr/putImageData/, 'the parser paints the frame');
like($engine, qr/createImageData\(width,\s*height\)/,
	'the parser builds one ImageData at the frame size');
like($engine, qr/32\s*\+\s*y\s*\*\s*stride/, 'the parser reads each visible row at its stride');

# --- the lifecycle -----------------------------------------------------------
like($engine, qr/function studioVideoEngineStart\(/, 'start is a function');
like($engine, qr/function studioVideoEngineStop\(/, 'stop is a function');
like($engine, qr/function studioVideoEngineToggle\(/, 'toggle is a function');
like($engine, qr/function studioVideoEngineFrame\(/, 'the frame parser is a function');
like($engine, qr/studioVideoEngineSeq/, 'a sequence number guards the socket');
like($engine, qr/typeof data === 'string'|typeof data == 'string'/,
	'a text reply is told from a binary frame');
like($engine, qr/\$\(document\)\.on\('click', '#studio_video_engine_toggle'/, 
	'the toggle click is wired');

like($engine, qr/function studioVideoEngineRecord\(/, 'record is a function');
like($engine, qr/studioVideoEngineRecordings = \[\]/,
	'the saved takes have a list of their own');
like($engine, qr/action: 'record', on: !!on/, 'record sends on as a boolean');
like($engine, qr/pendingRequest\.kind === 'record'/, 'the record reply has its own branch');
like($engine, qr/studioVideoEngineRecordingSaved/, 'a stopped preview keeps its take');
like($engine, qr/\$\(document\)\.on\('click', '#studio_video_record'/,
	'the record click is wired');

# --- the help topic ----------------------------------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'studio'};
ok(ref $topic eq 'HASH', 'the studio help topic exists');
my $controls = join("\n", @{ $topic->{'controls'} || [] });
like($controls, qr/Preview the video engine on this channel/,
	'the help controls name the engine preview hint');
like($controls, qr/Choose what the video engine previews/,
	'the help controls name the source selector hint');
my $body = join("\n", @{ $topic->{'body'} || [] });
like($body, qr/video engine preview/i, 'the help body explains the engine preview');
like($body, qr/test pattern/i, 'the help body says it starts with a test pattern');
like($body, qr/selected video take/i, 'the help body names the selected take choice');
like($body, qr/music file/i, 'the help body names the Music file choice');
like($controls, qr/Record the program to a video take/,
	'the help controls name the record hint');
like($body, qr/Record writes the engine's program/,
	'the help body explains what Record writes');

# --- the live replan -----------------------------------------------------------
like($engine, qr/function studioVideoEngineReplan\(extras, handlers\)/,
	'the replan helper takes the plan extras and its handlers');
like($engine, qr/action:\s*'replan'/, 'the replan sends the replan action');
like($engine, qr/kind:\s*'replan'/, 'the replan reply joins the request FIFO as a replan');
like($engine, qr/studioVideoEngineReplan\(extras, handlers\) \{[\s\S]*?studioVideoEnginePlanPending/,
	'the replan waits out a pending plan');
like($engine, qr/studioVideoEngineRequestPending\('replan'\)/,
	'and a replan already in flight');
like($engine, qr/key !== 'action'/, 'an extra never replaces the replan action');

# --- the transport drives the picture -------------------------------------------
like($transport, qr/function studioVideoTransportPlay\(pos\)/,
	'the transport has a play drive for the video preview');
like($transport, qr/function studioVideoTransportSeek\(pos\)/,
	'and a seek drive');
like($transport, qr/function studioVideoTransportPause\(\)/,
	'and a pause drive');
like($transport, qr/studioVideoEngineRunning[\s\S]*?studioVideoEngineSilentRecording/,
	'the drives run only for a running preview, never a silent bounce recording');
like($transport, qr/studioVideoEngineSeek\(at\);[\s\S]*?studioVideoEnginePause\(false\)/,
	'a transport play seeks before it resumes, like a bounce');
like($transport, qr/studioVideoEnginePause\(true\)/,
	'a transport pause/stop freezes the picture');
like($transport, qr/mixer\['time'\]\['position'\]/,
	'the position comes from the transport clock');
like($transport, qr/function studioClockStart\(pos, fromEngine\) \{[\s\S]*?if \(!fromEngine\) \{ studioVideoTransportPlay\(pos\); \}/,
	'a clock start (play, resume, seek while playing) drives the preview');
like($transport, qr/function studioEngineTransportStop\(\) \{[\s\S]*?studioVideoTransportPause\(\);/,
	'and the transport stop freezes it without stopping the preview');

done_testing();

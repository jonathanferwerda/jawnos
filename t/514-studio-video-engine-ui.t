# tests-for: templates/studio/markup.html.ep public/js/manager/studio/21_video_engine.js perl/help/topics_apps.pl
# covers:    The Studio video engine preview: its hidden canvas, the green screen
#            toggle beside Camera, the WebSocket to /manager/studio/video that
#            sends plan/start/stop and paints JVID RGBA frames, and the help topic
#            that names the button. Structure only; pixels are not asserted.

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

# --- the markup --------------------------------------------------------------
like($markup, qr/id="studio_video_engine"/, 'the markup carries the engine canvas');
like($markup, qr/id="studio_video_engine"[^\n]*class="studio_video_engine"/,
	'the canvas carries its class');
like($markup, qr/id="studio_video_engine"[^\n]*aria-label="<%= &subs::ui\('Video engine preview'\) %>"/,
	'the canvas has an accessible name');
like($markup, qr/id="studio_video_engine"[^\n]*style="display:none;"/,
	'the canvas stays hidden until the preview starts');

like($markup, qr/id="studio_video_engine_toggle"/, 'the markup carries the engine toggle');
like($markup, qr/id="studio_video_engine_toggle"[^\n]*hint="<%= &subs::ui\('Preview the video engine on this channel'\) %>"/,
	'the toggle names the preview in its hint');
like($markup, qr/id="studio_video_engine_toggle"[^\n]*src="[^"]*green screen\.png/, 
	'the toggle reuses an existing icon');
like($markup, qr/id="studio_video_toggle"[\s\S]*id="studio_video_engine_toggle"/,
	'the engine toggle sits beside the Camera toggle');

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
like($engine, qr/kind:\s*'test'[\s\S]*width:\s*320[\s\S]*height:\s*240[\s\S]*fps:\s*15[\s\S]*frames:\s*300/,
	'the plan builds the deterministic test pattern');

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

# --- the help topic ----------------------------------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'studio'};
ok(ref $topic eq 'HASH', 'the studio help topic exists');
my $controls = join("\n", @{ $topic->{'controls'} || [] });
like($controls, qr/Preview the video engine on this channel/,
	'the help controls name the engine preview hint');
my $body = join("\n", @{ $topic->{'body'} || [] });
like($body, qr/video engine preview/i, 'the help body explains the engine preview');
like($body, qr/test pattern/i, 'the help body says it starts with a test pattern');

done_testing();

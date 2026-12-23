# tests-for: perl/help.pl lib/JawnOS/Domain/GuideContract.pm lib/JawnOS/Domain/MediaVoice.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm public/js/manager/windows/02_fit.js public/js/manager/help.js public/js/manager/help/06_window_video.js public/css/manager.css public/js/chunks/console_router.js public/js/chunks/assistant.js public/js/manager/keyboard/03_editor_switcher.js
# covers:    the Guide's in-page window layout: left/right half snap, maximize,
#            restore, minimize, full screen and activate for a named JawnOS app
#            (named by its help topic or the front app) while the X11 reader
#            keeps its own names (zed, chromium); the app/window word picks the
#            whole window while "put music/video in full screen" stays the
#            player picture, and "make the video full screen" is the visible
#            video (Gallery viewer, an appointment's details or Music); the
#            contract shapes, the client action helpers, the voice console
#            branches and the video CSS.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideContract;
require JawnOS::Domain::MediaVoice;

my $root = root();
my $fit = read_file("$root/public/js/manager/windows/02_fit.js");
my $helpjs = read_file("$root/public/js/manager/help.js");
my $videojs = read_file("$root/public/js/manager/help/06_window_video.js");
my $css = read_file("$root/public/css/manager.css");
my $router = read_file("$root/public/js/chunks/console_router.js");
my $assistant = read_file("$root/public/js/chunks/assistant.js");
my $keys = read_file("$root/public/js/manager/keyboard/03_editor_switcher.js");
my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
my $mhelp = read_file("$root/lib/JawnOS/Controller/manager_help.pm");

# ------------------------------------------------------------ the intent plans
{
	my $p = help::window_intent_plan('move the intelligence app to the left side of the screen');
	is($p->{'action'} // '', 'window', 'moving an app to the left side is the in-page window action');
	is($p->{'app'} // '', 'intelligence', 'naming the intelligence app');
	is($p->{'do'} // '', 'left', 'and the left half');
	ok($p->{'final'}, 'the reply is final');
	is(help::guide_intent_plan('move the intelligence app to the right side of the screen')->{'do'} // '',
		'right', 'the full intent chain reaches the right half');

	$p = help::window_intent_plan('snap intelligence left');
	is($p->{'action'} // '', 'window', 'snapping a known app is the window action');
	is($p->{'app'} // '', 'intelligence', 'with the app name');
	is($p->{'do'} // '', 'left', 'and the side');

	$p = help::window_intent_plan('put the window on the left half');
	is($p->{'action'} // '', 'window', 'the window in front is a window action');
	is($p->{'app'} // '', '', 'with no app named');
	is($p->{'do'} // '', 'left', 'and the left half');
	is(help::window_intent_plan('move this window to the right side')->{'do'} // '', 'right',
		'this window is the front window\'s right half');
	ok(!defined help::window_intent_plan('move the chair to the left side'),
		'an unknown target is not a window action');

	$p = help::window_intent_plan('maximize the intelligence app');
	is($p->{'action'} // '', 'window', 'maximize intelligence is the in-page window action');
	is($p->{'app'} // '', 'intelligence', 'with the app name');
	is($p->{'do'} // '', 'maximize', 'and maximize');
	is(help::window_intent_plan('restore the intelligence app')->{'do'} // '', 'restore',
		'restore a known app is the in-page restore');
	is(help::window_intent_plan('minimize the intelligence app')->{'do'} // '', 'minimize',
		'minimize a known app is the in-page minimize');
	is(help::window_intent_plan('bring the intelligence app to the front')->{'do'} // '', 'activate',
		'bringing a known app to the front activates its window');
	is(help::window_intent_plan('focus the intelligence app')->{'do'} // '', 'activate',
		'focusing a known app activates its window');

	# The X11 reader keeps the names that are not JawnOS apps.
	$p = help::window_intent_plan('maximize chromium');
	is($p->{'action'} // '', 'accessibility_action', 'maximize chromium stays the X11 action');
	is($p->{'resource_id'} // '', 'chromium', 'with the X11 target');
	$p = help::window_intent_plan('maximize that.');
	is($p->{'action'} // '', 'accessibility_action', 'maximize that stays the active X11 window');
	is($p->{'resource_id'} // '', 'that', 'with that as the target');
	ok(!defined help::window_intent_plan('restore the backup'), 'an ordinary restore sentence is not a window plan');
	ok(!defined help::window_intent_plan('move email test to the left'), 'a bare move-left sentence is not guessed');

	$p = help::window_intent_plan('put the intelligence app in full screen');
	is($p->{'action'} // '', 'window', 'put the intelligence app in full screen is the window action');
	is($p->{'app'} // '', 'intelligence', 'with the app name');
	is($p->{'do'} // '', 'fullscreen', 'and full screen');
	is(help::window_intent_plan('full screen the gallery window')->{'app'} // '', 'gallery',
		'full screen the gallery window names gallery');
	is(help::window_intent_plan('take the intelligence app out of full screen')->{'do'} // '', 'exit_fullscreen',
		'taking an app out of full screen leaves it');
	is(help::window_intent_plan('full screen the window')->{'action'} // '', 'window',
		'full screen the window is the front window');
	ok(!defined help::window_intent_plan('put music in full screen'), 'put music in full screen is left to the player');
	ok(!defined help::window_intent_plan('make the video full screen'), 'make the video full screen is left to the video lane');

	# The music and voice fullscreen lanes keep the player picture.
	is(help::music_intent_plan('put music in full screen')->{'app'} // '', 'music',
		'put music in full screen stays the music app action');
	is(help::music_intent_plan('make the video fill the screen')->{'params'}->{'value'} // '', '1',
		'fill the screen stays the player fullscreen');
	ok(!defined help::music_intent_plan('put the intelligence app in full screen'),
		'music does not claim a named app window');
	ok(!defined help::music_intent_plan('put the music app in full screen'),
		'music does not claim the music app window');
	ok(!defined help::music_intent_plan('make the video full screen'),
		'music does not claim the visible video');

	$p = help::video_intent_plan('make the video full screen');
	is($p->{'action'} // '', 'video', 'make the video full screen is the video action');
	is($p->{'do'} // '', 'fullscreen', 'full screen');
	is(help::video_intent_plan('put the video in full screen')->{'do'} // '', 'fullscreen',
		'put the video in full screen');
	is(help::video_intent_plan('exit the video full screen')->{'do'} // '', 'exit_fullscreen',
		'exit the video full screen leaves');
	ok(!defined help::video_intent_plan('make the video fill the screen'),
		'fill the screen stays the player');
	ok(!defined help::video_intent_plan('put video in full screen'),
		'put video in full screen without the stays the player');
	is(help::video_intent_plan('put the video in full screen')->{'do'} // '', 'fullscreen',
		'put the video in full screen names the video');
	ok(!defined help::video_intent_plan('put music in full screen'), 'music stays the player');
	ok(!defined help::video_intent_plan('exit full screen'), 'a bare exit stays the player without a Gallery front');
	is(help::video_intent_plan('exit full screen', app => 'gallery')->{'do'} // '', 'exit_fullscreen',
		'a bare exit in Gallery leaves the Gallery viewer');

	# The full intent chain picks the right lane.
	is(help::guide_intent_plan('put the intelligence app in full screen')->{'action'} // '', 'window',
		'the chain sends the intelligence app window to full screen');
	is(help::guide_intent_plan('put the music app in full screen')->{'action'} // '', 'window',
		'the chain sends the music app window to full screen');
	is(help::guide_intent_plan('put music in full screen')->{'action'} // '', 'app',
		'the chain keeps put music in full screen as the app action');
	is(help::guide_intent_plan('put music in full screen')->{'app'} // '', 'music',
		'with the music app');
	is(help::guide_intent_plan('put video in full screen')->{'action'} // '', 'app',
		'the chain keeps put video in full screen as the player action');
	is(help::guide_intent_plan('put the video in full screen')->{'action'} // '', 'video',
		'the chain sends put the video in full screen to the video');
	is(help::guide_intent_plan('make the video full screen')->{'action'} // '', 'video',
		'the chain sends make the video full screen to the video');
	is(help::guide_intent_plan('make the video fill the screen')->{'action'} // '', 'app',
		'the chain keeps fill the screen as the player action');
	is(help::guide_intent_plan('exit full screen')->{'action'} // '', 'app',
		'the chain keeps bare exit full screen as the player action');

	# The voice fast lane declines the named window and the visible video, so
	# the Guide's intent chain above runs them.
	ok(!defined subs::_media_fullscreen('put the intelligence app in full screen', {}),
		'media fullscreen declines a named app window');
	ok(!defined subs::_media_fullscreen('put the music app in full screen', {}),
		'media fullscreen declines the named music app window');
	ok(!defined subs::_media_fullscreen('make the video full screen', {}),
		'media fullscreen declines the visible video');
	ok(!defined subs::_media_fullscreen('put the video in full screen', {}),
		'media fullscreen declines put the video in full screen');
	ok(!defined subs::_media_fullscreen('fullscreen the video', {}),
		'media fullscreen declines fullscreen the video');
}

# ------------------------------------------------------------ contract shapes
{
	my $a = subs::guide_contract_normalize({ verb => 'act', do => 'window', app => 'intelligence', action => 'left' });
	is($a->{'action'}, 'window', 'act window normalizes to the window action');
	is($a->{'app'}, 'intelligence', 'with the app');
	is($a->{'do'}, 'left', 'and the side');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'window', app => 'music', action => 'full screen' });
	is($a->{'do'}, 'fullscreen', 'full screen normalizes for a window');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'window', action => 'maximise' });
	is($a->{'action'}, 'window', 'window without an app is the front window');
	is($a->{'do'}, 'maximize', 'maximise becomes maximize');
	ok(!exists $a->{'app'}, 'and no app is invented');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'window', action => 'warp' });
	is($a->{'action'}, 'ask', 'an unknown window move asks');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'video', action => 'fullscreen' });
	is($a->{'action'}, 'video', 'act video normalizes to the video action');
	is($a->{'do'}, 'fullscreen', 'with fullscreen');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'video', action => 'leave' });
	is($a->{'do'}, 'exit_fullscreen', 'leave becomes exit_fullscreen');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'video' });
	is($a->{'do'}, 'fullscreen', 'a bare video action is fullscreen');
}

# ------------------------------------------------------------ the client and voice code
{
	like($fit, qr/function jawnosGuideWindowAction\(app, action\)/, 'the client has the window action');
	like($fit, qr/windowHalfski\(win, do_this\)/, 'left and right call the half snap');
	like($fit, qr/windowMaximizer\(win\.attr\('timestamp'\), win\.attr\('app'\)\)/, 'maximize calls the window maximizer');
	like($fit, qr/windowRestore\(win\.attr\('timestamp'\), win\.attr\('app'\)\)/, 'restore calls the window restore');
	like($fit, qr/windowFullViewportEnter\(win\)/, 'full screen calls the full viewport');
	like($fit, qr/windowFullViewportLeave\(win\)/, 'exit full screen leaves the full viewport');
	like($videojs, qr/function jawnosGuideVideoFullscreen\(on\)/, 'the client has the video full screen action');
	like($videojs, qr/function jawnosGuideVideoGallery\(\)/, 'the Gallery viewer is resolved');
	like($videojs, qr/galleryFullscreenToggle\(target\.win\)/, 'the Gallery uses its own full screen');
	like($videojs, qr/musicFullscreenSet\(1\)/, 'Music uses its player full screen');
	like($videojs, qr/function jawnosGuideGazePoint\(\)/, 'the gaze point picks the video');
	like($videojs, qr/video\.jawnos_video_fullscreen/, 'another video gets the video full screen class');
	like($helpjs, qr/if \(a\.action === 'window'\)/, 'the Guide runs the window action');
	like($helpjs, qr/if \(a\.action === 'video'\)/, 'the Guide runs the video action');
	like($css, qr/video\.jawnos_video_fullscreen\s*\{[^}]*position:\s*fixed !important/s,
		'a full-screen video is fixed over the desk');
	like($css, qr/\.wind\.window_video_full > \.top_navbar \{ display: none !important; \}/,
		'a full-screen video puts the window title bar away');
	like($css, qr/#browser\.jawnos_video_fullscreen_host \{ z-index: 40000 !important; \}/,
		'the browser layer rises over the taskbar');
	like($router, qr/guideWindowAction: function/, 'the console routes the window action');
	like($router, qr/guideVideoFullscreen: function/, 'the console routes the video action');
	like($assistant, qr/\|window\|video\|/, 'the associate speaks these as actions');
	like($keys, qr/jawnosVideoFullscreenLeave/, 'Escape leaves the video full screen');
	like($ai, qr/if \(\$a eq 'window'\)/, 'the voice runs the window action');
	like($ai, qr/if \(\$a eq 'video'\)/, 'the voice runs the video action');
	like($ai, qr/guideWindowAction/, 'the voice sends the window console command');
	like($ai, qr/guideVideoFullscreen/, 'the voice sends the video console command');
	like($ai, qr/\$verbs->\{\$_\} = 1 for qw\(remember_rule forget_rule close_windows window video\)/,
		'the voice allows the two new actions');
	like($ai, qr/window => 'apps', video => 'media'/, 'the voice groups them under apps and media');
	like($mhelp, qr/\$allowed->\{'window'\} = 1;/, 'the typed Guide allows window');
	like($mhelp, qr/\$allowed->\{'video'\} = 1;/, 'the typed Guide allows video');
}

# ------------------------------------------------------------ the JS helpers in a bare context
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the Guide helpers', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');

const windowStub = { width: 1600, height: 1000, innerWidth: 1600, innerHeight: 1000, visualViewport: null };
const documentStub = {};
const galleryWinStub = {};
let calls = [];
function chain() {
	return {
		length: 0,
		on: function () { return this; },
		closest: function () { return { length: 0 }; },
		offset: function () { return { top: 0 }; },
		width: function () { return 0; },
		height: function () { return 0; },
		each: function () { return this; },
		filter: function () { return this; },
		find: function () { return this; },
		is: function () { return false; },
		attr: function () { return ''; },
		css: function () { return 0; },
		toggleClass: function () { return this; },
		removeClass: function () { return this; },
		addClass: function () { return this; }
	};
}
function $(sel) {
	if (sel === windowStub) {
		return {
			on: function () { return this; },
			width: function () { return windowStub.width; },
			height: function () { return windowStub.height; }
		};
	}
	if (sel === documentStub) { return chain(); }
	if (sel === '#search_entanglement') { return { closest: function () { return { length: 0 }; } }; }
	if (sel === '#pseudonym_home') { return { length: 0, offset: function () { return { top: 900 }; } }; }
	if (sel === '.wind[app="gallery"]') {
		return { length: 1, each: function (fn) { fn.call(galleryWinStub); return this; } };
	}
	if (sel === '.wind') { return chain(); }
	return chain();
}
const sandbox = {
	window: windowStub,
	document: documentStub,
	navigator: { userAgent: 'test' },
	$: $,
	setTimeout: setTimeout,
	clearTimeout: clearTimeout,
	console: console,
	headerHeight: 40,
	windowBottomClearance: function () { return 0; }
};
vm.createContext(sandbox);
// Only the Guide's helper section of the window manager: the rest binds DOM handlers.
const src = fs.readFileSync(process.argv[2], 'utf8');
const start = src.indexOf('// ---- window layout and video full screen from the Guide');
const end = src.indexOf('function windowPhoneChecker()');
if (start < 0 || end < 0 || end <= start) { console.log('not ok - helper section not found'); process.exit(1); }
vm.runInContext(src.slice(start, end), sandbox);
vm.runInContext(fs.readFileSync(process.argv[3], 'utf8'), sandbox);

const win = {
	length: 1,
	0: {},
	attr: function (n) { return n === 'app' ? 'intelligence' : (n === 'timestamp' ? '123' : ''); },
	is: function () { return true; },
	show: function () {},
	closest: function () { return chain(); }
};
let found = win;
sandbox.jawnosGuideWindowFind = function () { return found; };
sandbox.topLevelNow = function () { calls.push('front'); };
sandbox.windowHalfski = function (w, side) { calls.push('half:' + side); };
sandbox.windowMaximizer = function (ts, app) { calls.push('max:' + ts + ':' + app); };
sandbox.windowRestore = function (ts, app) { calls.push('restore:' + ts + ':' + app); };
sandbox.windowMinimizer = function (ts, app) { calls.push('min:' + ts + ':' + app); };
sandbox.windowFullViewportEnter = function (w) { calls.push('fullscreen'); };
sandbox.windowFullViewportLeave = function (w) { calls.push('exit_fullscreen'); };
sandbox.windowPhoneChecker = function () { return false; };

let failures = 0;
function eq(name, got, want) {
	if (got !== want) { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
	else { console.log('ok - ' + name); }
}
function reset() { calls = []; found = win; }

let r = sandbox.jawnosGuideWindowAction('intelligence', 'left');
eq('left is ok', r.ok, true);
eq('left calls the half snap', calls.join(','), 'front,half:left');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'right');
eq('right calls the half snap', calls.join(','), 'front,half:right');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'maximize');
eq('maximize calls the maximizer', calls.join(','), 'front,max:123:intelligence');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'maximise');
eq('maximise is maximize', calls.join(','), 'front,max:123:intelligence');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'restore');
eq('restore calls restore', calls.join(','), 'front,restore:123:intelligence');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'minimize');
eq('minimize calls minimize', calls.join(','), 'front,min:123:');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'full screen');
eq('full screen calls the full viewport', calls.join(','), 'front,fullscreen');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'exit full screen');
eq('exit full screen leaves the full viewport', calls.join(','), 'front,exit_fullscreen');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'activate');
eq('activate only raises', calls.join(','), 'front');
reset(); found = { length: 0 };
r = sandbox.jawnosGuideWindowAction('intelligence', 'left');
eq('a missing window declines', r.ok, false);
eq('with a clear error', typeof r.error, 'string');
reset(); r = sandbox.jawnosGuideWindowAction('intelligence', 'sideways');
eq('an unknown move declines', r.ok, false);

// video full screen dispatch
let vcall = '';
sandbox.jawnosGuideVideoTarget = function () { return { kind: 'music' }; };
sandbox.musicFullscreenSet = function (on) { vcall = 'music:' + on; };
r = sandbox.jawnosGuideVideoFullscreen(1);
eq('music video uses the player full screen', vcall, 'music:1');
eq('music video result', r.ok, true);

vcall = '';
let gfull = false;
const gwin = { length: 1, 0: {}, closest: function () { return chain(); } };
sandbox.jawnosGuideVideoTarget = function () { return { kind: 'gallery', win: gwin }; };
sandbox.galleryIsFullscreen = function () { return gfull; };
sandbox.galleryFullscreenToggle = function () { gfull = !gfull; vcall = 'gallery'; };
r = sandbox.jawnosGuideVideoFullscreen(1);
eq('gallery video uses the gallery full screen', vcall, 'gallery');
eq('gallery is full', gfull, true);
r = sandbox.jawnosGuideVideoFullscreen(0);
eq('exit leaves gallery full screen', gfull, false);

vcall = '';
const fakeVideo = { paused: false };
sandbox.jawnosGuideVideoTarget = function () { return { kind: 'video', video: fakeVideo, app: 'notes' }; };
sandbox.jawnosVideoFullscreenEnter = function (v) { vcall = v === fakeVideo ? 'video' : 'wrong'; return true; };
r = sandbox.jawnosGuideVideoFullscreen(1);
eq('an appointment-detail video enters the video full screen', vcall, 'video');
eq('video result', r.ok, true);

sandbox.jawnosGuideVideoTarget = function () { return null; };
r = sandbox.jawnosGuideVideoFullscreen(1);
eq('no video declines', r.ok, false);

if (failures) { process.exit(1); }
JS
	close $fh;
	my $out = `$node $harness "$root/public/js/manager/windows/02_fit.js" "$root/public/js/manager/help/06_window_video.js" 2>&1`;
	my $rc = $? >> 8;
	my @notok = grep { /^not ok/ } split /\n/, ($out // '');
	is($rc, 0, 'the Guide window and video helpers pass in node')
		or diag(join("\n", @notok ? @notok[0 .. ($#notok > 9 ? 9 : $#notok)] : substr($out // '', 0, 1800)));
}

done_testing();

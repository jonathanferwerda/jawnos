# tests-for: scripts/desktop_x11.pl scripts/x11_wm_state.py lib/JawnOS/Domain/GuideDevice.pm lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/GuideContract.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm perl/help.pl perl/gb/guide_tools.jawncode perl/gb/03_engines_and_tools.pl t/2046-desktop-x11.t
# covers:    The OS-level X11 desktop reader and its Guide integration:
#            xdotool/xprop geometry and property parsing, tesseract TSV lines
#            with screen coordinates, fixture and selftest modes, and
#            GuideDevice reading the X11 window, clicking OCR nodes or matching
#            text, scrolling at the X11 window centre, typing after focusing a
#            node, and locating a described target with the Vision role when no
#            OCR text matches.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use JawnOSTest;

my $root = root();
my $script = "$root/scripts/desktop_x11.pl";
my $dir = tempdir(CLEANUP => 1);

sub run_script {
	my (@args) = @_;
	my $pid = open(my $fh, '-|', $^X, $script, @args);
	die "could not run desktop_x11.pl: $!" unless defined $pid;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	my $rc = $? >> 8;
	my $json = eval { JSON::PP::decode_json($out) };
	return ($rc, $json, $out);
}

sub write_json_file {
	my ($name, $data) = @_;
	my $path = "$dir/$name";
	open my $fh, '>:encoding(UTF-8)', $path or die "write $path: $!";
	print {$fh} JSON::PP->new->utf8->canonical->encode($data);
	close $fh;
	return $path;
}

# ---------------------------------------------------------------- script
{
	my ($rc, $json) = run_script('--selftest');
	is($rc, 0, 'the X11 reader selftest exits cleanly');
	ok(ref $json eq 'HASH' && $json->{'ok'}, 'the selftest reports ok');
	is_deeply($json->{'failed'} || [], [], 'no selftest checks failed');
	ok(($json->{'checks'} || 0) >= 8, 'the selftest ran its parser checks');
}

# The EWMH helper is a separate Python process; its argument checks need no X display.
{
	my $py = '';
	for my $dir ( split /:/, ($ENV{'PATH'} // '') ) {
		if (-x "$dir/python3") { $py = "$dir/python3"; last; }
	}
	SKIP: {
		skip 'python3 is not installed', 2 unless length $py;
		my $out = `"$py" scripts/x11_wm_state.py 2>&1`;
		is($? >> 8, 2, 'the window-state helper refuses a missing action');
		$out = `"$py" scripts/x11_wm_state.py 10 bogus 2>&1`;
		is($? >> 8, 2, 'and an unknown window action');
	}
}

my $tsv = join("\n",
	"level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext",
	"5\t1\t1\t1\t1\t1\t10\t20\t60\t20\t95\tSign",
	"5\t1\t1\t1\t1\t2\t75\t20\t30\t20\t91\tin",
	"5\t1\t1\t1\t2\t1\t10\t50\t80\t20\t88\tFeed",
	"5\t1\t1\t1\t3\t1\t10\t80\t10\t10\t5\tnoise",
) . "\n";
my $fixture = write_json_file('desktop_x11.json', {
	display => ':0',
	window => {
		id => 123, app => 'Chromium', class => 'chromium',
		title => 'Facebook - Chromium', pid => 4321,
		left => 100, top => 50, width => 1200, height => 800,
	},
	screen => { width => 1920, height => 1080 },
	ocr_tsv => $tsv,
});
{
	my ($rc, $json, $raw) = run_script('--window', '--fixture', $fixture);
	is($rc, 0, 'fixture window mode exits cleanly');
	ok($json->{'ok'}, 'fixture window mode reports ok');
	is($json->{'backend'}, 'x11', 'it reports the X11 backend');
	is($json->{'app'}, 'Chromium', 'with the window app');
	is($json->{'window_title'}, 'Facebook - Chromium', 'and title');
	is_deeply($json->{'window_bounds'}, [ 100, 50, 1300, 850 ], 'and the window bounds');
	is_deeply($json->{'screen'}, { width => 1920, height => 1080 }, 'and the screen size');
	ok(!exists $json->{'nodes'}, 'window mode runs no OCR');
}
{
	my ($rc, $json, $raw) = run_script('--read', '--fixture', $fixture);
	is($rc, 0, 'fixture read mode exits cleanly');
	ok($json->{'ok'}, 'fixture read mode reports ok');
	is($json->{'line_count'}, 2, 'OCR lines are counted');
	is($json->{'text'}, "Sign in\nFeed", 'and flattened in reading order');
	my $nodes = ref $json->{'nodes'} eq 'ARRAY' ? $json->{'nodes'} : [];
	is(scalar @{$nodes}, 2, 'two OCR nodes are returned');
	is($nodes->[0]{'name'}, 'Sign in', 'the first node is the line text');
	is($nodes->[0]{'left'}, 110, 'with the window left offset added');
	is($nodes->[0]{'top'}, 70, 'and the window top offset added');
	is($nodes->[0]{'right'}, 205, 'and the right edge');
	is($nodes->[0]{'bottom'}, 90, 'and the bottom edge');
	like($nodes->[0]{'id'}, qr/^x[0-9a-f]{8}$/, 'with a stable X11 node id');
	is_deeply($nodes->[0]{'words'}, [
		{ text => 'Sign', left => 110, top => 70, right => 170, bottom => 90 },
		{ text => 'in', left => 175, top => 70, right => 205, bottom => 90 },
	], 'each OCR word keeps its own screen box');
	unlike($json->{'text'}, qr/noise/, 'a low-confidence OCR word is dropped');
	my ($rc2, $json2) = run_script('--read', '--fixture', $fixture);
	is($json2->{'nodes'}[0]{'id'}, $nodes->[0]{'id'}, 'the same screen gives the same node id');
}

# ---------------------------------------------------------------- script windows + act
my $wins_fixture = write_json_file('desktop_windows.json', {
	windows => [
		{ id => 10, app => 'Chromium', class => 'chromium', title => 'Inbox - Chromium',
		  left => 0, top => 0, width => 1200, height => 800, active => 0 },
		{ id => 20, app => 'Zed', class => 'zed', title => 'jawnos - Zed',
		  left => 100, top => 50, width => 900, height => 700, active => 1 },
		{ id => 30, app => 'JawnOS', class => 'jawnos-desktop', title => 'JawnOS',
		  left => 0, top => 0, width => 1920, height => 1080, active => 0 },
	],
});
{
	my ($rc, $json) = run_script('--windows', '--fixture', $wins_fixture);
	is($rc, 0, 'fixture windows mode exits cleanly');
	ok($json->{'ok'}, 'fixture windows mode reports ok');
	my $wins = ref $json->{'windows'} eq 'ARRAY' ? $json->{'windows'} : [];
	is(scalar @{$wins}, 3, 'all three windows are listed');
	is($wins->[1]{'app'}, 'Zed', 'with the app name');
	is($wins->[1]{'active'}, 1, 'and its active flag');
	is_deeply($wins->[1]{'window_bounds'}, [ 100, 50, 1000, 750 ], 'and its screen bounds');

	($rc, $json) = run_script('--act', 'minimize', '--target', 'zed', '--fixture', $wins_fixture);
	is($rc, 0, 'fixture act exits cleanly');
	ok($json->{'ok'}, 'minimize zed resolves in fixture mode');
	is($json->{'action'}, 'minimize', 'naming the action');
	is($json->{'window'}{'id'}, 20, 'and the matched Zed window');
	is_deeply($json->{'commands'}, [ [ 'xdotool', 'windowminimize', 20 ] ],
		'with the xdotool command it would run');

	($rc, $json) = run_script('--act', 'minimize', '--target', 'that', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 20, 'minimize that picks the active window');
	($rc, $json) = run_script('--act', 'maximize', '--target', 'chromium', '--fixture', $wins_fixture);
	is($rc, 0, 'fixture maximize exits cleanly');
	ok($json->{'ok'}, 'maximize resolves in fixture mode');
	is($json->{'action'}, 'maximize', 'naming the maximize action');
	is($json->{'window'}{'id'}, 10, 'and matches the Chromium window');
	like(join(' ', @{ $json->{'commands'}[0] }), qr/x11_wm_state\.py 10 maximize/,
		'using the EWMH window-state helper');
	($rc, $json) = run_script('--act', 'maximize', '--target', 'that', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 20, 'maximize that picks the active window');
	($rc, $json) = run_script('--act', 'unmaximize', '--target', 'chromium', '--fixture', $wins_fixture);
	is($json->{'action'}, 'unmaximize', 'unmaximize is a named window action');
	like(join(' ', @{ $json->{'commands'}[0] }), qr/x11_wm_state\.py 10 unmaximize/,
		'through the same EWMH helper');
	($rc, $json) = run_script('--act', 'activate', '--target', 'chromium', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 10, 'activate matches a window by app name');
	is_deeply($json->{'commands'}[0], [ 'xdotool', 'windowraise', 10 ], 'raising it first');
	($rc, $json) = run_script('--act', 'activate', '--target', 'z editor', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 20, 'z editor matches the Zed window');
	($rc, $json) = run_script('--act', 'activate', '--target', 'john os', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 30, 'john os matches the JawnOS window');
	($rc, $json) = run_script('--act', 'activate', '--target', 'on the z editor', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 20, 'a target with on the still matches the Zed window');
	($rc, $json) = run_script('--act', 'minimize', '--target', 'said editor', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 20, 'said editor is heard as zed editor and matches');
	($rc, $json) = run_script('--act', 'minimize', '--target', 'said', '--fixture', $wins_fixture);
	is($json->{'window'}{'id'}, 20, 'a bare said is heard as zed and matches');
	($rc, $json) = run_script('--act', 'minimize', '--target', 'gimp', '--fixture', $wins_fixture);
	ok(!$json->{'ok'}, 'an unknown window is a failure');
	like($json->{'error'}, qr/could not find a window matching "gimp"/, 'naming the target');
}

# ---------------------------------------------------------------- GuideDevice X11 path
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/Loader.pm';
require 'JawnOS/Domain/GuideDevice.pm';
require 'JawnOS/Domain/Accessibility.pm';
require 'JawnOS/Platform/Shell.pm';
require "$root/perl/remote_input.pl";
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	guide_device_open_url guide_device_screen_read guide_device_screen_action
	accessibility_linux_capture accessibility_linux_probe device_setter
	remote_input::backend remote_input::screen_geometry remote_input::inject_batch
);

my $x11_read = {
	ok => 1, backend => 'x11', supported => 1, service_connected => 1,
	app => 'Chromium', package => 'chromium', window_title => 'Facebook',
	line_count => 2, text => "Sign in\nFeed",
	window_bounds => [ 0, 0, 1280, 800 ],
	screen => { width => 1280, height => 800 },
	nodes => [
		{ id => 'xabcdef12', role => 'text', name => 'Sign in', text => 'Sign in',
		  left => 100, top => 200, right => 300, bottom => 400,
		  words => [
			{ text => 'Sign', left => 100, top => 200, right => 140, bottom => 220 },
			{ text => 'in', left => 150, top => 200, right => 170, bottom => 220 },
		  ],
		  source => 'ocr' },
		{ id => 'x12345678', role => 'text', name => 'Feed', text => 'Feed',
		  left => 10, top => 10, right => 90, bottom => 40, source => 'ocr' },
	],
};
my $x11_window = {
	ok => 1, backend => 'x11', supported => 1, service_connected => 1,
	window_bounds => [ 0, 0, 1280, 800 ],
	window => { id => 123, left => 0, top => 0, width => 1280, height => 800 },
	app => 'Chromium', window_title => 'Facebook',
};

{
	my @captured;
	local *subs::device_setter = sub { 'computer' };
	local *subs::accessibility_linux_capture = sub {
		my ($argv, $timeout, $max) = @_;
		my $cmd = join(' ', @{ ref $argv eq 'ARRAY' ? $argv : [] });
		push @captured, $cmd;
		return { ok => 1, stdout => JSON::PP->new->utf8->canonical->encode($x11_read), status => 0 }
			unless $cmd =~ /--window/;
		return { ok => 1, stdout => JSON::PP->new->utf8->canonical->encode($x11_window), status => 0 };
	};
	local *subs::accessibility_linux_probe = sub { die 'AT-SPI should not be called when the X11 read works' };

	my $r = subs::guide_device_screen_read({});
	ok($r->{'ok'}, 'GuideDevice reads the desktop through the X11 reader');
	like($r->{'speech'}, qr/On the desktop's screen: Facebook \(Chromium\)/,
		'with the X11 window identity');
	like($r->{'speech'}, qr/\[xabcdef12\] text "Sign in"/,
		'and the OCR node id and label');
	like($captured[-1], qr/desktop_x11\.pl --read/, 'the X11 reader was invoked in read mode');

	my (@batches, @backends);
	local *remote_input::backend = sub { 'xdotool' };
	local *remote_input::screen_geometry = sub { [ 1280, 800 ] };
	local *remote_input::inject_batch = sub {
		my ($backend, $batch) = @_;
		push @backends, $backend;
		push @batches, [ map { [ @{$_} ] } @{$batch} ];
		return scalar @{$batch};
	};

	$r = subs::guide_device_screen_action({ action => 'scroll_forward' });
	ok($r->{'ok'}, 'desktop scroll_forward runs through the X11 window bounds');
	is_deeply($batches[-1], [
		[ 'move', 640, 400, 1280, 800 ],
		[ 'wheel', 3, 0 ],
	], 'moving to the X11 window centre and scrolling down');

	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'xabcdef12' });
	ok($r->{'ok'}, 'an X11 OCR node id clicks');
	is($r->{'matched'}, 'xabcdef12', 'and reports the matched node');
	is_deeply($batches[-1], [
		[ 'move', 200, 300, 1280, 800 ],
		[ 'mousedown', 'left' ], [ 'mouseup', 'left' ],
	], 'at the centre of the OCR box');

	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'Feed' });
	ok($r->{'ok'}, 'a text description matching an OCR line clicks it');
	is($r->{'matched'}, 'x12345678', 'reporting the OCR node it matched');
	is_deeply($batches[-1][0], [ 'move', 50, 25, 1280, 800 ],
		'at that line centre');

	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'Sign in' });
	ok($r->{'ok'}, 'a matched phrase inside an OCR line clicks');
	is_deeply($batches[-1][0], [ 'move', 135, 210, 1280, 800 ],
		'at the matched word span, not the whole line centre');

	$r = subs::guide_device_screen_action({ action => 'scroll_forward', amount => 6 });
	ok($r->{'ok'}, 'a scroll amount runs');
	is_deeply($batches[-1][1], [ 'wheel', 6, 0 ], 'scrolling the asked number of wheel clicks');
	$r = subs::guide_device_screen_action({ action => 'scroll_backward', amount => 1 });
	is_deeply($batches[-1][1], [ 'wheel', -1, 0 ], 'and backward by the same amount');

	$r = subs::guide_device_screen_action({ action => 'set_text', resource_id => 'xabcdef12', text => 'hello' });
	ok($r->{'ok'}, 'set_text focuses the OCR node and types');
	is_deeply($batches[-1][0], [ 'move', 200, 300, 1280, 800 ], 'at the node');
	is_deeply($batches[-1][3], [ 'type', 'hello' ], 'then types the text');
}

# ------------------------------------------------------------ Vision fallback for a picture
{
	my (@batches, $vision_reply, $grab_error);
	local *subs::device_setter = sub { 'computer' };
	local *subs::accessibility_linux_capture = sub {
		my ($argv) = @_;
		my $cmd = join(' ', @{ ref $argv eq 'ARRAY' ? $argv : [] });
		return { ok => 1, stdout => JSON::PP->new->utf8->canonical->encode($x11_window), status => 0 }
			if $cmd =~ /--window/;
		return { ok => 1, stdout => JSON::PP->new->utf8->canonical->encode($x11_read), status => 0 };
	};
	local *subs::coding_screen_grab = sub {
		return { ok => 0, error => $grab_error } if $grab_error;
		return { ok => 1, data => 'QUJD', mime => 'image/webp', width => 1024, height => 768 };
	};
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::ai_chat_role = sub { return ($vision_reply, undef) };
	local *remote_input::backend = sub { 'xdotool' };
	local *remote_input::screen_geometry = sub { [ 1280, 800 ] };
	local *remote_input::inject_batch = sub {
		my ($backend, $batch) = @_;
		push @batches, [ map { [ @{$_} ] } @{$batch} ];
		return scalar @{$batch};
	};

	$vision_reply = '{"found":true,"x":0.5,"y":0.25,"confidence":0.8}';
	my $r = subs::guide_device_screen_action({ action => 'click', resource_id => 'the picture from Joe' });
	ok($r->{'ok'}, 'a described target with no OCR text uses the Vision role');
	is_deeply($batches[-1][0], [ 'move', 640, 200, 1280, 800 ],
		'and clicks the returned screen coordinates');

	$vision_reply = '{"found":false,"reason":"not visible"}';
	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'the picture from Joe' });
	ok(!$r->{'ok'}, 'a Vision miss is a failure');
	like($r->{'error'}, qr/could not find/, 'saying it could not find the element');

	$grab_error = 'no screen capture tool';
	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'the picture from Joe' });
	ok(!$r->{'ok'}, 'a failed screenshot is a failure');
	like($r->{'error'}, qr/could not capture the screen/, 'naming the capture failure');

	$grab_error = '';
	$vision_reply = 'no json here';
	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'the picture from Joe' });
	ok(!$r->{'ok'}, 'an unreadable Vision reply is a failure');
	like($r->{'error'}, qr/location I can read/, 'with a clear message');
}

# ------------------------------------------------------------ window control
{
	my @captured;
	local *subs::device_setter = sub { 'computer' };
	local *subs::accessibility_linux_capture = sub {
		my ($argv) = @_;
		my $cmd = join(' ', @{ ref $argv eq 'ARRAY' ? $argv : [] });
		push @captured, $cmd;
		my ($action) = $cmd =~ /--act (\S+)/;
		$action ||= 'minimize';
		return { ok => 1, stdout => JSON::PP->new->utf8->canonical->encode({
			ok => 1, backend => 'x11', action => $action, target => 'zed',
			window => { id => 20, app => 'Zed', class => 'zed', title => 'jawnos - Zed' },
			commands => [ [ 'xdotool', 'windowminimize', 20 ] ], ran => 1,
		}), status => 0 };
	};
	my $r = subs::guide_device_screen_action({ action => 'minimize', resource_id => 'zed' });
	ok($r->{'ok'}, 'GuideDevice minimizes a window through the X11 script');
	is($r->{'action'}, 'minimize', 'naming the action');
	is($r->{'matched'}, 20, 'and the matched window id');
	like($captured[-1], qr/desktop_x11\.pl --act minimize .*--target zed/, 'passing the action and target');
	$r = subs::guide_device_screen_action({ action => 'maximize', resource_id => 'zed' });
	ok($r->{'ok'}, 'GuideDevice maximizes a window through the X11 script');
	is($r->{'action'}, 'maximize', 'naming maximize');
	like($captured[-1], qr/desktop_x11\.pl --act maximize .*--target zed/, 'passing the maximize action');

	local *subs::device_setter = sub { 'mobile' };
	$r = subs::guide_device_screen_action({ action => 'minimize', resource_id => 'zed' });
	ok(!$r->{'ok'}, 'window control is refused on the phone');
	like($r->{'error'}, qr/desktop only/, 'with a clear message');
}

# ------------------------------------------------------------ deterministic and contract shapes
{
	my $p = help::window_intent_plan('minimize that.');
	ok(ref $p eq 'HASH', 'minimize that becomes a deterministic plan');
	is($p->{'action'}, 'accessibility_action', 'as the screen action');
	is($p->{'do'}, 'minimize', 'with minimize');
	is($p->{'resource_id'}, 'that', 'and the active-window word');
	ok($p->{'final'}, 'and the reply is final');
	is(help::guide_intent_plan('minimize that.')->{'do'}, 'minimize', 'the full intent chain reaches it');

	$p = help::window_intent_plan('minimize zed');
	is($p->{'resource_id'}, 'zed', 'minimize zed keeps the window name');
	$p = help::window_intent_plan('maximize that.');
	ok(ref $p eq 'HASH', 'maximize that becomes a deterministic plan');
	is($p->{'do'}, 'maximize', 'with maximize');
	is($p->{'resource_id'}, 'that', 'and the active-window word');
	$p = help::window_intent_plan('maximize chromium');
	is($p->{'resource_id'}, 'chromium', 'maximize chromium keeps the window name');
	$p = help::screen_intent_plan('scroll down');
	ok(ref $p eq 'HASH', 'scroll down becomes a deterministic plan');
	is($p->{'action'}, 'accessibility_action', 'as the screen action');
	is($p->{'do'}, 'scroll_forward', 'scrolling forward');
	ok($p->{'final'}, 'with a final reply');
	is(help::guide_intent_plan('scroll down please.')->{'do'}, 'scroll_forward',
		'the full intent chain reaches scroll down');
	is(help::screen_intent_plan('scroll up')->{'do'}, 'scroll_backward', 'scroll up goes backward');
	is(help::screen_intent_plan('scroll down 200%.')->{'amount'}, 6, '200% doubles the default scroll');
	is(help::screen_intent_plan('scroll down to 200%')->{'amount'}, 6, 'and accepts the word to');
	is(help::screen_intent_plan('scroll down two pages')->{'amount'}, 12, 'two pages is twelve wheel clicks');
	is(help::screen_intent_plan('scroll down a bit')->{'amount'}, 1, 'a bit is one click');
	is(help::screen_intent_plan('scroll up 50%')->{'amount'}, 2, '50% of three clicks rounds to two');
	ok(!exists help::screen_intent_plan('scroll down')->{'amount'}, 'the default amount stays implicit');
	$p = help::screen_intent_plan('click on the "what do you think will be the next big industry"');
	is($p->{'do'}, 'click', 'click on a quoted title becomes a click plan');
	is($p->{'resource_id'}, 'what do you think will be the next big industry', 'with the quotes stripped');
	$p = help::screen_intent_plan('click on the picture from Joe');
	is($p->{'resource_id'}, 'picture from joe', 'click on a described thing keeps its words');
	$p = help::screen_intent_plan('open the link from Joe');
	is($p->{'do'}, 'click', 'open the link ... becomes a click');
	is($p->{'resource_id'}, 'link from joe', 'and keeps the link description');
	is(help::screen_intent_plan('open the link')->{'action'}, 'say', 'an unnamed link asks which one');
	ok(!defined help::screen_intent_plan('scroll the page title'), 'an unrelated scroll sentence is not a screen plan');
	$p = help::window_intent_plan('activate chromium');
	is($p->{'do'}, 'activate', 'activate names the action');
	is($p->{'resource_id'}, 'chromium', 'and the window target');
	$p = help::window_intent_plan('bring zed to the front');
	is($p->{'do'}, 'activate', 'bring ... to the front activates');
	is($p->{'resource_id'}, 'zed', 'its target');
	$p = help::window_intent_plan('focus on chromium');
	is($p->{'do'}, 'activate', 'focus on ... activates');
	is($p->{'resource_id'}, 'chromium', 'dropping the word on');
	$p = help::window_intent_plan('focus on the z editor');
	is($p->{'resource_id'}, 'z editor', 'and keeping the editor name');
	$p = help::window_intent_plan('Focus on the Z editor.');
	is($p->{'do'}, 'activate', 'a capitalized focus sentence still activates');
	is($p->{'resource_id'}, 'z editor', 'and drops on and the from the target');
	$p = help::window_intent_plan('So minimize z editor.');
	is($p->{'do'}, 'minimize', 'spoken filler before the command still parses');
	is($p->{'resource_id'}, 'z editor', 'with its window name');
	$p = help::window_intent_plan('minimize zed please.');
	is($p->{'resource_id'}, 'zed', 'trailing please is dropped from the target');
	$p = help::window_intent_plan('minimize said editor.');
	is($p->{'resource_id'}, 'said editor', 'a misheard editor name is kept for the X11 matcher');
	$p = help::window_intent_plan('Focus on John OS.');
	is($p->{'resource_id'}, 'john os', 'and john os is kept for the matcher');
	ok(!defined help::window_intent_plan('restore the backup'), 'an ordinary restore sentence is not a window plan');

	my $a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'minimize', target => 'zed' });
	is($a->{'action'}, 'accessibility_action', 'screen minimize normalizes to the screen action');
	is($a->{'do'}, 'minimize', 'with minimize');
	is($a->{'resource_id'}, 'zed', 'and the window target');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'minimize' });
	is($a->{'do'}, 'minimize', 'minimize without a target still normalizes');
	ok(!exists $a->{'resource_id'}, 'leaving the active window as the target');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'close', target => 'zed' });
	is($a->{'do'}, 'close_window', 'screen close maps to close_window');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'maximize', target => 'zed' });
	is($a->{'do'}, 'maximize', 'screen maximize normalizes');
	is($a->{'resource_id'}, 'zed', 'with the window target');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'scroll down' });
	is($a->{'do'}, 'scroll_forward', 'screen scroll down maps to scroll_forward');
	ok(subs::accessibility_action_validate({ action => 'minimize' })->{'ok'}, 'minimize validates with no node id');
	ok(subs::accessibility_action_validate({ action => 'close_window' })->{'ok'}, 'close_window validates with no node id');
	ok(subs::accessibility_action_validate({ action => 'maximize' })->{'ok'}, 'maximize validates with no node id');
	is(subs::accessibility_action_validate({ action => 'scroll_down' })->{'args'}{'action'}, 'scroll_forward',
		'scroll_down validates as scroll_forward');
	is(subs::accessibility_action_validate({ action => 'scroll_forward', amount => '200%' })->{'args'}{'amount'}, 6,
		'a 200% scroll amount validates as six wheel clicks');
	is(subs::accessibility_action_validate({ action => 'scroll_forward', amount => 4 })->{'args'}{'amount'}, 4,
		'a numeric scroll amount validates');
	is(subs::accessibility_action_validate({ action => 'scroll_forward', amount => 'lots' })->{'error'}, 'invalid_amount',
		'an unreadable scroll amount is refused');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'scroll down', amount => '200%' });
	is($a->{'amount'}, '200%', 'the screen contract carries the scroll amount');
	{
		local *subs::device_setter = sub { 'computer' };
		local *subs::guide_device_screen_action = sub { my ($a) = @_; return { ok => 1, action => $a->{'action'}, amount => $a->{'amount'} } };
		my $r = Manager::guide_verb_execute({}, { action => 'accessibility_action', do => 'scroll_forward', amount => '200%' }, { resume => 1 });
		is($r->{'speech'}, 'Done: scroll forward 6 steps on the screen.',
			'the executor validates the amount and names it in the reply');
	}
	is(subs::accessibility_action_validate({ action => 'maximise' })->{'args'}{'action'}, 'maximize',
		'maximise is accepted as maximize');
}

done_testing();

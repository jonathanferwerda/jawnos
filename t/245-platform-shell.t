# tests-for: lib/JawnOS/Platform/Shell.pm perl/remote_input.pl lib/JawnOS/Controller/manager_misc8.pm lib/JawnOS/Controller/manager_folders.pm scripts/jawnos_setup.pl
# covers:    the shell seam: the clipboard tool fallback order and argv, the
#            UTF-8 decode/encode at the clipboard edge, the safe empty answers
#            a machine with no tool gives, the xdg-open argv for a URL and a
#            path, the notify-send argv, the terminal list and the first
#            installed entry's argv, and that the four call sites ask the seam
#            instead of spelling a tool themselves.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";

use Test::More;
use File::Slurp qw(read_file);
use Time::HiRes ();
use JawnOS::Platform::Shell qw(
	clipboard_get clipboard_set clipboard_image_get clipboard_image_set
	open_url open_url_in open_path notify
	terminal_argv terminals
);

can_ok('JawnOS::Platform::Shell',
	qw(clipboard_get clipboard_set clipboard_image_get clipboard_image_set
	   open_url open_url_in open_path notify terminal_argv terminals));

# The fixture: which tools this machine "has", and what a run records. Nothing
# here starts xclip, xdg-open, notify-send or a terminal.
my %have;
my @calls;
my @answers;
my $answer = '';

local $JawnOS::Platform::Shell::TOOL_LOOKUP = sub {
	my ($name) = @_;
	return $have{$name} ? "/usr/bin/$name" : undef;
};
local $JawnOS::Platform::Shell::RUN = sub {
	my ($argv, $stdin) = @_;
	push @calls, { argv => [@{$argv}], stdin => $stdin };
	return defined $stdin ? 1 : (@answers ? shift @answers : $answer);
};
local $JawnOS::Platform::Shell::SPAWN = sub {
	my ($argv) = @_;
	push @calls, { argv => [@{$argv}], spawn => 1 };
	return 1;
};
local $JawnOS::Platform::Shell::OPEN_COMMAND = '/usr/bin/xdg-open';

my $last  = sub { return $calls[-1] };
my $clear = sub { @calls = (); @answers = (); $answer = ''; };

# ------------------------------------------------------------ the terminal list
my @terminals = terminals();
is(scalar @terminals, 8, 'the list has every terminal core_shell.py names');
is_deeply($terminals[0], ['x-terminal-emulator', ['-e']], 'x-terminal-emulator comes first');
is_deeply($terminals[1], ['kgx', ['-e']], 'kgx is second');
is_deeply($terminals[2], ['gnome-terminal', ['--']], 'gnome-terminal takes --');
is_deeply($terminals[5], ['kitty', []], 'kitty needs no flag');
is_deeply($terminals[6], ['wezterm', ['start', '--']], 'wezterm takes start --');
$terminals[0][1][0] = '-x';
is_deeply((terminals())[0], ['x-terminal-emulator', ['-e']], 'the list is a copy, not the internals');

%have = ();
is_deeply([ terminal_argv('perl', './jawn') ], [], 'no terminal answers an empty argv');

%have = (xterm => 1);
is_deeply([ terminal_argv('perl', './jawn') ], ['/usr/bin/xterm', '-e', 'perl', './jawn'],
	'xterm is run with -e');

%have = (xterm => 1, kgx => 1);
is_deeply([ terminal_argv('perl', './jawn') ], ['/usr/bin/kgx', '-e', 'perl', './jawn'],
	'the list order wins, not PATH order');

%have = (kgx => 1, 'gnome-terminal' => 1);
is_deeply([ terminal_argv('true') ], ['/usr/bin/kgx', '-e', 'true'], 'kgx beats gnome-terminal');

%have = ('gnome-terminal' => 1);
is_deeply([ terminal_argv('true') ], ['/usr/bin/gnome-terminal', '--', 'true'],
	'gnome-terminal takes -- before the command');

# ------------------------------------------------------------ the clipboard read
%have = (xclip => 1, xsel => 1, 'wl-paste' => 1);
$clear->(); $answer = "from xclip\n";
is(clipboard_get(), "from xclip\n", 'xclip answers the read');
is_deeply($last->()->{'argv'}, ['timeout', '2', 'xclip', '-selection', 'clipboard', '-o'],
	'xclip reads the clipboard selection with the 2s guard');

%have = (xsel => 1, 'wl-paste' => 1);
$clear->(); $answer = 'from xsel';
is(clipboard_get(), 'from xsel', 'xsel answers when xclip is absent');
is_deeply($last->()->{'argv'}, ['timeout', '2', 'xsel', '--clipboard', '--output'],
	'xsel reads the clipboard selection');

%have = ('wl-paste' => 1);
$clear->(); $answer = 'from wl-paste';
is(clipboard_get(), 'from wl-paste', 'wl-paste answers when both X11 tools are absent');
is_deeply($last->()->{'argv'}, ['timeout', '2', 'wl-paste', '--no-newline'],
	'wl-paste is read without its trailing newline');

%have = ();
$clear->();
is(clipboard_get(), '', 'no clipboard tool answers the empty string');
is(scalar @calls, 0, 'and starts nothing');

%have = (xclip => 1);
$clear->(); $answer = "caf\xc3\xa9";
is(clipboard_get(), "caf\x{e9}", 'the read is decoded from UTF-8 bytes');

# ------------------------------------------------------------ the clipboard write
%have = (xclip => 1, xsel => 1, 'wl-copy' => 1);
$clear->();
is(clipboard_set('hello'), 1, 'xclip answers the write');
is_deeply($last->()->{'argv'}, ['xclip', '-selection', 'clipboard'],
	'xclip writes the clipboard selection');
is($last->()->{'stdin'}, 'hello', 'and receives the text on stdin');

%have = (xsel => 1, 'wl-copy' => 1);
$clear->();
is(clipboard_set('hello'), 1, 'xsel answers when xclip is absent');
is_deeply($last->()->{'argv'}, ['xsel', '--clipboard', '--input'],
	'xsel writes the clipboard selection');

%have = ('wl-copy' => 1);
$clear->();
is(clipboard_set('hello'), 1, 'wl-copy answers when both X11 tools are absent');
is_deeply($last->()->{'argv'}, ['wl-copy'], 'wl-copy takes no flag');

%have = ();
$clear->();
is(clipboard_set('hello'), 0, 'no clipboard tool reports a failed copy');
is(scalar @calls, 0, 'and starts nothing');

%have = (xclip => 1);
$clear->();
my $utf8 = "caf\x{e9}";
utf8::upgrade($utf8);
is(clipboard_set($utf8), 1, 'a decoded string is written');
is($last->()->{'stdin'}, "caf\xc3\xa9", 'as UTF-8 bytes');

$clear->();
is(clipboard_set(undef), 1, 'undef writes an empty clipboard');
is($last->()->{'stdin'}, '', 'with no bytes');

{
	local $JawnOS::Platform::Shell::RUN = sub { return 0 };
	is(clipboard_set('hello'), 0, 'a tool that cannot be started is a failed copy');
}

# ------------------------------------------------------------ opening
$clear->();
is(open_url('https://127.0.0.1:3000/manager'), 1, 'a URL opens');
is_deeply($last->()->{'argv'}, ['/usr/bin/xdg-open', 'https://127.0.0.1:3000/manager'],
	'with xdg-open and the URL as one argument');

$clear->();
is(open_path('/tmp/a b.txt'), 1, 'a path opens');
is_deeply($last->()->{'argv'}, ['/usr/bin/xdg-open', '/tmp/a b.txt'],
	'with the path as one argument, spaces and all');

$clear->();
is(open_url(''), 0, 'an empty URL opens nothing');
is(open_path(undef), 0, 'an undef path opens nothing');
is(scalar @calls, 0, 'and launches nothing');

{
	local $JawnOS::Platform::Shell::OPEN_COMMAND = '';
	is(open_url('https://127.0.0.1:3000/manager'), 0, 'no opener means the URL is not opened');
	is(open_path('/tmp/a.txt'), 0, 'and a path is not opened');
	is(scalar @calls, 0, 'nothing is launched without an opener');
}
{
	local $JawnOS::Platform::Shell::SPAWN = sub { return 0 };
	is(open_url('https://127.0.0.1:3000/manager'), 0,
		'a launch that fails is reported as not opened');
}
{
	local $JawnOS::Platform::Shell::SPAWN = undef;
	local $JawnOS::Platform::Shell::OPEN_COMMAND = '/bin/true';
	is(open_url('https://127.0.0.1:3000/manager'), 1,
		'the real launch path forks and returns without waiting on an opener');
}

# A named browser runs directly instead of the system opener; an unknown or
# empty name falls back to xdg-open, and a missing browser fails rather than
# opening the wrong one.
{
	%have = (chromium => 1);
	$clear->();
	is(open_url_in('chromium', 'https://facebook.com'), 1, 'a named browser opens the URL');
	is_deeply($last->()->{'argv'}, ['/usr/bin/chromium', 'https://facebook.com'],
		'with the browser binary and the URL as one argument');

	%have = ('chromium-browser' => 1);
	$clear->();
	is(open_url_in('Chromium', 'https://facebook.com'), 1, 'the chromium family uses the installed binary');
	is_deeply($last->()->{'argv'}, ['/usr/bin/chromium-browser', 'https://facebook.com'],
		'chromium-browser stands in for chromium');

	%have = (chromium => 1, firefox => 1);
	$clear->();
	is(open_url_in('firefox', 'https://example.com'), 1, 'another named browser is looked up too');
	is_deeply($last->()->{'argv'}, ['/usr/bin/firefox', 'https://example.com'],
		'and runs its own binary');

	$clear->();
	is(open_url_in('brave', 'https://example.com'), 0, 'a browser that is not installed does not fall back');
	is(scalar @calls, 0, 'and launches nothing');

	$clear->();
	is(open_url_in('', 'https://example.com'), 1, 'an empty browser uses the system opener');
	is_deeply($last->()->{'argv'}, ['/usr/bin/xdg-open', 'https://example.com'],
		'through xdg-open');

	$clear->();
	is(open_url_in('default', 'https://example.com'), 1, 'default also uses the system opener');
	is_deeply($last->()->{'argv'}, ['/usr/bin/xdg-open', 'https://example.com'],
		'through xdg-open');

	$clear->();
	is(open_url_in('/usr/bin/chromium', 'https://example.com'), 0, 'a path is never run as a browser');
	is(open_url_in('chromium --no-sandbox', 'https://example.com'), 0, 'a command line is never run as a browser');
	is(scalar @calls, 0, 'and neither launches anything');

	$clear->();
	is(open_url_in('chromium', ''), 1, 'a named browser with no URL opens the browser itself');
	is_deeply($last->()->{'argv'}, ['/usr/bin/chromium'], 'with no URL argument');

	$clear->();
	is(open_url_in('', ''), 0, 'an empty URL and no named browser opens nothing');
	is(scalar @calls, 0, 'and launches nothing');

	%have = ('jawnos-browse' => 1);
	$clear->();
	is(open_url_in('jawnos-browse', 'https://facebook.com'), 1,
		'the JawnOS browser opens the URL');
	is_deeply($last->()->{'argv'},
		['/usr/bin/jawnos-browse', '--url', 'https://facebook.com'],
		'through its --url flag');

	$clear->();
	is(open_url_in('JawnOS Browser', 'https://facebook.com'), 1,
		'the spaced name reaches the JawnOS browser');
	is_deeply($last->()->{'argv'},
		['/usr/bin/jawnos-browse', '--url', 'https://facebook.com'],
		'with the same launcher');

	$clear->();
	is(open_url_in('jawnos_browse', 'https://facebook.com'), 1,
		'the underscored name reaches the JawnOS browser');
	is_deeply($last->()->{'argv'},
		['/usr/bin/jawnos-browse', '--url', 'https://facebook.com'],
		'with the same launcher');

	$clear->();
	is(open_url_in('jawnos-browse', ''), 1,
		'the JawnOS browser with no URL opens the window');
	is_deeply($last->()->{'argv'}, ['/usr/bin/jawnos-browse'],
		'with no address argument');
}

# A manager worker started from a tty service has no DISPLAY; the opener gets
# the X11 display in its own environment instead of the house process mutating.
{
	local %ENV = (%ENV);
	$ENV{'DISPLAY'} = ':9';
	delete $ENV{'WAYLAND_DISPLAY'};
	local $JawnOS::Platform::Shell::DISPLAY_ENV;
	is_deeply(JawnOS::Platform::Shell::_display_env(), {},
		'an inherited DISPLAY needs no child override');
}
{
	local $JawnOS::Platform::Shell::DISPLAY_ENV = { DISPLAY => ':7' };
	is_deeply(JawnOS::Platform::Shell::_display_env(), { DISPLAY => ':7' },
		'a discovered display is passed to the child');
}

# ------------------------------------------------------------ notifications
%have = ();
$clear->();
is(notify('JawnOS VM', 'ready'), 0, 'no notify-send means no notification');
is(scalar @calls, 0, 'and nothing is launched');

%have = ('notify-send' => 1);
$clear->();
is(notify('JawnOS VM', 'ready'), 1, 'notify-send sends the notification');
is_deeply($last->()->{'argv'}, ['/usr/bin/notify-send', 'JawnOS VM', 'ready'],
	'with the title then the body');

$clear->();
is(notify('Only a title', undef), 1, 'a missing body is still sent');
is_deeply($last->()->{'argv'}, ['/usr/bin/notify-send', 'Only a title', ''],
	'so the argv keeps its two arguments');

# ------------------------------------------------------------ remote_input.pl
require "$FindBin::Bin/../perl/remote_input.pl";
%have = ();
$clear->();
is(remote_input::clipboard_read(), '', 'remote_input reads nothing with no tool');
is(remote_input::clipboard_write('hello'), 0, 'remote_input reports the failed copy');
is(scalar @calls, 0, 'and starts nothing');

%have = (xclip => 1);
$clear->(); $answer = 'pasted';
is(remote_input::clipboard_read(), 'pasted', 'remote_input reads through the seam');
is_deeply($last->()->{'argv'}, ['timeout', '2', 'xclip', '-selection', 'clipboard', '-o'],
	'with the seam read argv');
$clear->();
is(remote_input::clipboard_write('hello'), 1, 'remote_input writes through the seam');
is_deeply($last->()->{'argv'}, ['xclip', '-selection', 'clipboard'],
	'with the seam write argv');

# A command that exits non-zero was previously reported as applied; the panel's
# applied count (and the capability report) depend on the real status.
is(remote_input::run_command({ argv => ['/bin/true'] }), 1, 'a command that exits 0 is applied');
is(remote_input::run_command({ argv => ['/bin/false'] }), 0, 'a command that fails is not');
is(remote_input::run_command({ argv => ['/bin/cat'], stdin => 'x' }), 1,
	'a fed command that exits 0 is applied');

# --- the image clipboard ---------------------------------------------------
%have = (xclip => 1);
$clear->(); @answers = ("TARGETS\nimage/png\n", 'PNGBYTES');
my $image = clipboard_image_get();
is($image->{'mime'}, 'image/png', 'the clipboard image is asked for as PNG');
is($image->{'data'}, 'PNGBYTES', 'and its bytes come back');
is_deeply($calls[-2]{'argv'},
	['timeout', '2', 'xclip', '-selection', 'clipboard', '-t', 'TARGETS', '-o'],
	'the selection types are asked first');
is_deeply($last->()->{'argv'},
	['timeout', '3', 'xclip', '-selection', 'clipboard', '-t', 'image/png', '-o'],
	'through the xclip image argv');
$clear->(); @answers = ("TARGETS\ntext/plain\n");
is(clipboard_image_get(), undef, 'a text-only clipboard is not read as an image');
is(scalar @calls, 1, 'so no image read follows the type list');
$clear->();
is(clipboard_image_set('image/png', 'PNGDATA'), 1, 'an image is written to the clipboard');
is_deeply($last->()->{'argv'},
	['xclip', '-selection', 'clipboard', '-t', 'image/png', '-i'],
	'through the xclip image write argv');
is($last->()->{'stdin'}, 'PNGDATA', 'with the bytes on stdin');
$clear->();
is(clipboard_image_set('text/html', 'x'), 0, 'an unknown image type is refused');
is(scalar @calls, 0, 'and starts nothing');
%have = ('wl-paste' => 1);
$clear->(); @answers = ("text/plain\nimage/png\n", 'WAYLANDPNG');
my $way = clipboard_image_get();
is($way->{'data'}, 'WAYLANDPNG', 'Wayland reads the image with wl-paste');
is_deeply($calls[-2]{'argv'},
	['timeout', '2', 'wl-paste', '--list-types'],
	'after asking for the offered types');
is_deeply($last->()->{'argv'},
	['timeout', '3', 'wl-paste', '--type', 'image/png', '--no-newline'],
	'through the wl-paste image argv');

# ------------------------------------------------------------ the call sites
my $remote = read_file("$FindBin::Bin/../perl/remote_input.pl");
like($remote, qr/JawnOS::Platform::Shell::clipboard_get/,
	'remote_input reads through the seam');
like($remote, qr/JawnOS::Platform::Shell::clipboard_set/,
	'remote_input writes through the seam');
unlike($remote, qr/xclip/, 'and no longer spells xclip itself');
like($remote, qr{/tmp/\.X11-unix/X0}, 'a tty worker discovers the X display');
like($remote, qr{wayland-\*}, 'and a live Wayland socket');
like($remote, qr{sway-ipc\.\*\.sock}, 'and the Sway session socket');
like($remote, qr{sub discover_wayland_env}, 'discovered before the backend or screen size is chosen');
like($remote, qr{XAUTHORITY}, 'and the login user\'s authority');
like($remote, qr/sub x_screen_geometry/, 'the X screen size is one probe, reused by X11 and XWayland');

# The held-modifier and wheel paths the remote control relies on. A backend
# that cannot do an action answers empty rather than sending a malformed
# command, so the panel can name what is missing.
is_deeply(remote_input::command_for('xdotool', 'keydown', 'Shift_L')->{'argv'},
	['xdotool', 'keydown', 'Shift_L'], 'X11 holds Shift down');
is_deeply(remote_input::command_for('xdotool', 'keyup', 'Shift_L')->{'argv'},
	['xdotool', 'keyup', 'Shift_L'], 'and lets it up');
is(remote_input::command_for('dotool', 'keydown', 'Shift_L')->{'stdin'},
	"keydown shift\n", 'dotool names the modifier it holds');
is(remote_input::command_for('dotool', 'keyup', 'Shift_L')->{'stdin'},
	"keyup shift\n", 'and releases it');
is_deeply(remote_input::command_for('wtype', 'keydown', 'Shift_L')->{'argv'},
	['wtype', '-M', 'shift'], 'wtype holds a modifier with -M');
is_deeply(remote_input::command_for('wtype', 'keyup', 'Shift_L')->{'argv'},
	['wtype', '-m', 'shift'], 'and releases it with -m');
is_deeply(remote_input::command_for('wtype', 'keydown', 'a')->{'argv'},
	['wtype', '-P', 'a'], 'a plain key is pressed with -P');
is_deeply(remote_input::command_for('wtype', 'keyup', 'a')->{'argv'},
	['wtype', '-p', 'a'], 'and released with -p');
is(remote_input::command_for('ydotool', 'keydown', 'Shift_L')->{'argv'}, undef,
	'ydotool has no key names to hold');
is(remote_input::command_for('dotool', 'key', 'Return')->{'stdin'},
	"key enter\n", 'dotool gets the Linux name for Return');
is(remote_input::command_for('dotool', 'key', 'ctrl+v')->{'stdin'},
	"key ctrl+v\n", 'and translates a combo part by part');
is(remote_input::command_for('dotool', 'key', 'F5')->{'stdin'},
	"key f5\n", 'an F-key is lower-case for dotool');
is(remote_input::command_for('dotool', 'key', 'bracketleft')->{'stdin'},
	"key leftbrace\n", 'and a punctuation keysym is its key name');
is(remote_input::command_for('dotool', 'wheel', 1, 0)->{'stdin'},
	"wheel down\n", 'dotool scrolls the wheel down');
is(remote_input::command_for('dotool', 'wheel', -1, 0)->{'stdin'},
	"wheel up\n", 'and up');
is(remote_input::command_for('dotool', 'wheel', 0, -1)->{'stdin'},
	"wheel left\n", 'and sideways');
is(remote_input::command_for('ydotool', 'wheel', 1, 0)->{'argv'}, undef,
	'ydotool cannot scroll');

# A batch resolves the backend once; the per-event scan is what let a fast
# pointer fall behind on the target.
{
	local $ENV{JAWNOS_INPUT_BACKEND} = 'dotool';
	my @ran;
	no warnings 'redefine';
	local *remote_input::run_command = sub { push @ran, $_[0]; return 1 };
	is(remote_input::inject_via('dotool', 'move_rel', 4, -2), 1,
		'a batch backend injects without rescanning for the tool');
	is($ran[0]->{'stdin'}, "mousemove 4 -2\n", 'with the resolved backend command');
}
{
	local $ENV{JAWNOS_INPUT_BACKEND} = 'xdotool';
	my @ran;
	no warnings 'redefine';
	local *remote_input::run_command = sub { push @ran, $_[0]; return 1 };
	is(remote_input::inject_via('wtype', 'move_rel', 4, -2), 1,
		'a backend that cannot move the pointer falls back to one that can');
	is_deeply($ran[0]->{'argv'}, ['xdotool', 'mousemove_relative', '--', 4, -2],
		'through the full backend scan');
}

# A frame is one backend process where the backend can take it in one call.
{
	my @runs;
	no warnings 'redefine';
	local *remote_input::run_command = sub { push @runs, $_[0]; return 1 };
	is(remote_input::inject_batch('dotool', [
		[ 'move_rel', 4, -2 ],
		[ 'key', 'a' ],
		[ 'mousedown', 'left' ],
		[ 'mouseup', 'left' ],
	]), 4, 'a dotool frame is one process');
	is(scalar @runs, 1, 'one process for the whole frame');
	is_deeply($runs[0]->{'argv'}, ['dotool'], 'through dotool stdin');
	is($runs[0]->{'stdin'}, "mousemove 4 -2\nkey a\nbuttondown left\nbuttonup left\n",
		'with every action in order');
}
{
	my @runs;
	no warnings 'redefine';
	local *remote_input::run_command = sub { push @runs, $_[0]; return 1 };
	is(remote_input::inject_batch('xdotool', [
		[ 'mousedown', 'left' ],
		[ 'move_rel', 4, -2 ],
		[ 'mouseup', 'left' ],
	]), 3, 'an X11 frame is one chained process');
	is(scalar @runs, 1, 'one process for the whole frame');
	is_deeply($runs[0]->{'argv'},
		['xdotool', 'mousedown', '1', 'mousemove_relative', '--', '4', '-2', 'mouseup', '1'],
		'with the commands chained in order');
}
{
	my @runs;
	no warnings 'redefine';
	local *remote_input::run_command = sub { push @runs, $_[0]; return 1 };
	is(remote_input::inject_batch('xdotool', [
		[ 'key', 'a' ],
		[ 'type', 'hi' ],
		[ 'key', 'b' ],
	]), 3, 'a type still applies');
	is(scalar @runs, 3, 'but a type stands alone between chained runs');
	is_deeply($runs[0]->{'argv'}, ['xdotool', 'key', 'a'], 'the key before it');
	is_deeply($runs[1]->{'argv'}, ['xdotool', 'type', '--', 'hi'], 'the type itself');
	is_deeply($runs[2]->{'argv'}, ['xdotool', 'key', 'b'], 'and the key after it');
}
{
	my @runs;
	no warnings 'redefine';
	local *remote_input::run_command = sub { push @runs, $_[0]; return 1 };
	is(remote_input::inject_batch('wtype', [
		[ 'key', 'a' ],
		[ 'type', 'hi' ],
	]), 2, 'a backend with no batch shape still applies each action');
	is(scalar @runs, 2, 'as separate processes');
}

# --- local input wins -------------------------------------------------------
# The virtual XTEST device is where xdotool writes; only the physical slaves
# count as the person using this machine.
my $xinput_list = <<'DEV';
⎡ Virtual core pointer                          id=2    [master pointer  (3)]
⎜   ↳ Virtual core XTEST pointer                id=4    [slave  pointer  (2)]
⎜   ↳ ELAN0412:00 04F3:3168 Touchpad            id=11   [slave  pointer  (2)]
⎣ Virtual core keyboard                        id=3    [master keyboard (2)]
    ↳ Virtual core XTEST keyboard               id=5    [slave  keyboard (3)]
    ↳ AT Translated Set 2 keyboard              id=10   [slave  keyboard (3)]
DEV
is_deeply([ remote_input::local_devices($xinput_list) ], [ 11, 10 ],
	'the physical slaves are watched, the XTEST devices are not');
{
	local $remote_input::local_input_at = Time::HiRes::time();
	ok(remote_input::local_input_active(0.35), 'a just-seen local event holds remote input');
	local $remote_input::local_input_at = Time::HiRes::time() - 1;
	ok(!remote_input::local_input_active(0.35), 'an idle second lets it through');
}
like($remote, qr/xinput.*test-xi2/s, 'local input is watched with xinput');
like($remote, qr/next if \$line =~ \/XTEST\/i/, 'the virtual XTEST device is not local input');
{
	local $ENV{JAWNOS_INPUT_BACKEND} = 'wtype';
	my $caps = remote_input::capabilities();
	ok(!$caps->{'move'}, 'wtype does not advertise pointer movement');
	ok(!$caps->{'pointer'}, 'so it has no pointer at all');
	ok($caps->{'key'}, 'but it can press a key');
	ok($caps->{'type'}, 'and type text');
}
{
	local $ENV{JAWNOS_INPUT_BACKEND} = 'x11';
	my $caps = remote_input::capabilities();
	ok($caps->{'move'} && $caps->{'button'} && $caps->{'wheel'} && $caps->{'keydown'},
		'X11 advertises pointer, buttons, wheel and held keys');
	ok($caps->{'pointer'}, 'and one pointer answer for the panel');
}

my $misc8 = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_misc8.pm");
like($misc8, qr/Platform::Shell::clipboard_get\(\)/, 'the clipboard getter asks the seam');
unlike($misc8, qr/xclip -o/, 'and no longer runs xclip on its own');

my $folders = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_folders.pm");
like($folders, qr/Platform::Shell::open_path\(\$path\)/, 'folders open with asks the seam');
unlike($folders, qr/my \$opener = -x/, 'and no longer probes /usr/bin itself');

my $setup = read_file("$FindBin::Bin/../scripts/jawnos_setup.pl");
like($setup, qr/Platform::Shell::open_url\(\$url\)/, 'the wizard opens its URL through the seam');
unlike($setup, qr/system\("xdg-open/, 'and no longer builds an xdg-open shell string');

done_testing();

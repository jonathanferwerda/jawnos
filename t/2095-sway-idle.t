# tests-for: desktop/jawnos_desktop/idle.py desktop/jawnos-idle desktop/tests/test_idle.py scripts/jawnos_power.pl lib/JawnOS/Domain/Power.pm lib/JawnOS/Domain/Loader.pm desktop/wayland/sway.conf desktop/install.sh perl/help/topics_apps.pl docs/desktop-wayland.md
# covers:    the Sway idle/lock policy: Power's Screen off after and Suspend +
#            Lock choices are written to idle.json, jawnos-idle keeps swayidle
#            (swaylock + DPMS off, resume DPMS on, before-sleep lock) in step,
#            Power reports the swayidle screen method on Sway, and sway.conf
#            starts the helper.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $scratch = tempdir(CLEANUP => 1);
my $bin = "$scratch/bin";
mkdir $bin;
my $state = "$scratch/state";
my $etc = "$scratch/etc";
my $sys = tempdir(CLEANUP => 1);
my $proc = tempdir(CLEANUP => 1);
my $idle_file = "$state/jawnos/idle.json";

sub fake {
	my ($name) = @_;
	my $path = "$bin/$name";
	write_file($path, "#!/bin/sh\nexit 0\n");
	chmod 0755, $path;
	return $path;
}
fake($_) for qw(systemctl swaymsg swayidle swaylock);

sub helper {
	my (@args) = @_;
	local %ENV = (
		%ENV,
		PATH => $bin,
		HOME => $scratch,
		XDG_STATE_HOME => $state,
		XDG_RUNTIME_DIR => $scratch,
		WAYLAND_DISPLAY => 'wayland-1',
		SWAYSOCK => "$scratch/sway-ipc.1.sock",
		JAWNOS_POWER_ETC => $etc,
		JAWNOS_POWER_SYSFS => $sys,
		JAWNOS_POWER_LID_STATE => "$scratch/lid.json",
		JAWNOS_POWER_DEPTH_STATE => "$scratch/depth.json",
		JAWNOS_IDLE_STATE_FILE => $idle_file,
		SUDO_USER => '',
	);
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X,
		"$root/scripts/jawnos_power.pl", @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $json = eval { JSON::PP::decode_json($stdout) };
	return $json || { ok => 0, error => 'unreadable helper answer', stdout => $stdout };
}

{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_idle.py' 2>&1};
	is($? >> 8, 0, 'the idle policy unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the idle policy suite has no failures');
}

# Screen off after 5 minutes on Sway: the helper writes the idle policy file
# (the old gsettings route would have done nothing in Sway).
{
	my $answer = helper('settings', 5, 0, 'suspend', 'suspend', 0, 'poweroff', 'shallow');
	ok($answer->{'ok'}, 'the settings helper succeeds on Sway');
	is($answer->{'screen'}{'method'}, 'swayidle', 'the screen timer uses swayidle');
	is($answer->{'screen'}{'file'}, $idle_file, 'naming the idle policy file');
	ok(-e $idle_file, 'the idle policy file is written');
	my $policy = eval { JSON::PP::decode_json(read_file($idle_file)) } || {};
	is($policy->{'screen_timeout'}, 5, 'with the screen timeout in minutes');
	is($policy->{'lock_on_sleep'}, 0, 'and no sleep lock requested');
}

# Suspend + Lock asks swayidle to lock before sleep.
{
	my $answer = helper('settings', 0, 0, 'suspend_lock', 'suspend', 0, 'suspend_lock', 'shallow');
	ok($answer->{'ok'}, 'the suspend + lock settings succeed');
	is($answer->{'lock'}{'method'}, 'swayidle', 'the lock is handed to swayidle');
	my $policy = eval { JSON::PP::decode_json(read_file($idle_file)) } || {};
	is($policy->{'screen_timeout'}, 0, 'Never is zero minutes');
	is($policy->{'lock_on_sleep'}, 1, 'and the before-sleep lock is requested');
}

my $idle = read_file("$root/desktop/jawnos_desktop/idle.py");
my $power = read_file("$root/lib/JawnOS/Domain/Power.pm");
my $sway = read_file("$root/desktop/wayland/sway.conf");
my $install = read_file("$root/desktop/install.sh");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $doc = read_file("$root/docs/desktop-wayland.md");

like($idle, qr/^def swayidle_args\(config, swayidle="swayidle", swaylock=None, swaymsg=None\):/m,
	'the pure swayidle argv builder exists with testable tools');
like($idle, qr/before-sleep/, 'a sleep lock is an swayidle event');
like($idle, qr/dpms off/, 'the screen timeout turns DPMS off');
like($idle, qr/dpms on/, 'and resume turns it back on');
like($power, qr/^sub power_sway_session \{/m, 'Power detects a live Sway session');
like($power, qr/method => 'swayidle'/, 'and reports swayidle as the screen method');
like($sway, qr{^exec --no-startup-id \$jawnos/desktop/jawnos-idle$}m,
	'the Sway session starts jawnos-idle');
like($install, qr/jawnos-idle/, 'the installer links jawnos-idle');
like($help, qr/swayidle/, 'the Power help names the Sway idle policy');
like($doc, qr/swayidle/, 'the desktop plan records the idle policy');

done_testing();

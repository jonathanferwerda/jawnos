# tests-for: desktop/jawnos_desktop/core_autostart.py desktop/jawnos_desktop/core_paths.py desktop/jawnos_desktop/cli.py desktop/install.sh desktop/README.md desktop/systemd/jawnos-usage.service.in
# covers:    the XDG autostart entry and the systemd user unit for the app/site
#            time watcher: their paths and text, the enable/disable path with
#            and without the BLE bridge, and the docs that name them.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $autostart = read_file("$root/desktop/jawnos_desktop/core_autostart.py");
my $paths = read_file("$root/desktop/jawnos_desktop/core_paths.py");
my $cli = read_file("$root/desktop/jawnos_desktop/cli.py");
my $install = read_file("$root/desktop/install.sh");
my $readme = read_file("$root/desktop/README.md");
my $systemd = read_file("$root/desktop/systemd/jawnos-usage.service.in");

# --- the pieces -------------------------------------------------------------
like($paths, qr/^def usage_path\(\):/m, 'core_paths owns the watcher path');
like($paths, qr/jawnos-usage/, 'and names the shipped watcher');
like($autostart, qr/^def usage_autostart_path\(\):/m, 'core_autostart owns the unit path');
like($autostart, qr/jawnos-usage\.desktop/, 'the unit has its own name');
like($autostart, qr/^def set_usage_autostart\(/m, 'and its own setter');
like($autostart, qr/--source auto/, 'the unit lets the watcher choose Sway or X11');
like($autostart, qr/NotShowIn=sway;/, 'and is skipped under Sway');
like($autostart, qr/set_usage_autostart\(True\)/, 'the BLE enable writes it too');
like($autostart, qr/set_usage_autostart\(False\)/, 'and the BLE disable removes it');
like($autostart, qr/IS_LINUX = sys\.platform\.startswith\("linux"\)/, 'it is Linux only');
like($cli, qr/toggle the BLE bridge and app\/site time at login/, 'the CLI help names both');
like($install, qr/BLE bridge and app\/site time at login/, 'the installer help names both');
like($readme, qr/jawnosctl autostart enable.*app\/site time/s, 'the README names the autostart path');
like($readme, qr/skipped under Sway/, 'and explains the Sway skip');

# --- the systemd user unit ---------------------------------------------------
like($systemd, qr/ExecStart=\@PYTHON\@ \@DESKTOP\@\/jawnos-usage --source auto/, 'the unit runs the watcher');
like($systemd, qr/^Restart=always$/m, 'and restarts after a crash or failed re-exec');
like($systemd, qr/^RestartPreventExitStatus=3 4$/m, 'without spinning on the lock or no source');
like($autostart, qr/^def usage_systemd_enabled\(\):/m, 'the XDG setter knows a systemd install');
like($autostart, qr/default\.target\.wants/, 'by the enable symlink');
like($systemd, qr/^WantedBy=default\.target$/m, 'it starts with the user manager');
like($systemd, qr/^PartOf=graphical-session\.target$/m, 'and follows the graphical session');
like($install, qr/jawnos-bt jawnos jawnos-watch jawnos-voice jawnos-voice-widget jawnos-usage/, 'the installer writes the unit');
like($install, qr/enable --now jawnos-usage\.service/, 'and enables it');
like($install, qr/rm -f .*jawnos-usage\.desktop/s, 'and removes the racing XDG entry');
like($readme, qr/jawnos-usage\.service.*Restart=always/s, 'the README names the systemd safety net');

# --- functional -------------------------------------------------------------
SKIP: {
	skip 'the autostart unit is Linux only', 2 unless $^O eq 'linux';
	my $dir = tempdir(CLEANUP => 1);
	my $probe = "$dir/probe.py";
	open my $fh, '>:encoding(UTF-8)', $probe or die "write $probe: $!";
	print {$fh} <<'PY';
import os
import sys

home = sys.argv[2]
os.environ['HOME'] = home
os.environ['XDG_CONFIG_HOME'] = home + '/config'
os.environ['XDG_STATE_HOME'] = home + '/state'
os.environ['XDG_DATA_HOME'] = home + '/data'
sys.path.insert(0, sys.argv[1] + '/desktop')

from jawnos_desktop import core_autostart, core_paths

fails = []

def check(cond, message):
    print(('ok ' if cond else 'FAIL ') + message)
    if not cond:
        fails.append(message)

path = core_autostart.usage_autostart_path()
check(path is not None, 'the usage unit has a path')
check(core_paths.usage_path().endswith('/desktop/jawnos-usage'), 'the watcher executable is named')
check(os.path.exists(core_paths.usage_path()), 'the watcher executable exists')
check(core_autostart.set_usage_autostart(True), 'the usage unit can be enabled')
text = open(path, encoding='utf-8').read() if path and os.path.exists(path) else ''
check('jawnos-usage' in text, 'the unit runs the watcher')
check('--source auto' in text, 'the unit leaves the source to the watcher')
check('NotShowIn=sway;' in text, 'the unit is skipped under Sway')
check(core_autostart.usage_autostart_enabled(), 'the usage unit reads back enabled')
check(core_autostart.set_usage_autostart(False), 'the usage unit can be disabled')
check(not os.path.exists(path), 'the usage unit is removed')
check(core_autostart.set_autostart(True), 'the BLE enable succeeds')
check(os.path.exists(core_autostart.autostart_path()), 'the BLE unit exists')
check(core_autostart.usage_autostart_enabled(), 'the usage unit exists beside it')
check(core_autostart.set_autostart(False), 'the BLE disable succeeds')
check(not os.path.exists(core_autostart.autostart_path()), 'the BLE unit is removed')
check(not core_autostart.usage_autostart_enabled(), 'the usage unit is removed with it')

unit = os.path.join(home, 'config', 'systemd', 'user', 'jawnos-usage.service')
wants = os.path.join(home, 'config', 'systemd', 'user', 'default.target.wants',
                     'jawnos-usage.service')
os.makedirs(os.path.dirname(wants), exist_ok=True)
open(unit, 'w').write('[Unit]\n')
open(wants, 'w').write('')
check(core_autostart.usage_systemd_enabled(), 'the systemd unit reads enabled')
check(core_autostart.set_usage_autostart(True), 'enabling with systemd succeeds')
check(not os.path.exists(path), 'the XDG usage unit is not written when systemd owns it')
check(core_autostart.usage_autostart_enabled(), 'and the watcher still reads enabled')

sys.exit(1 if fails else 0)
PY
	close $fh;
	my $out = qx{"$python" "$probe" "$root" "$dir" 2>&1};
	my $rc = $? >> 8;
	is($rc, 0, 'the autostart functional checks pass');
	unlike($out, qr/^FAIL /m, 'no autostart check failed');
}

done_testing();

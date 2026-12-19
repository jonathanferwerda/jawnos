# tests-for: desktop/jawnos-desktop
# covers:    the Qt desktop's default no-throttle Chromium flags on mains and the
#           battery / --power-saver / JAWNOS_DESKTOP_POWER path that omits them.
#           The flags are still chosen and applied before Qt WebEngine is
#           imported or probed, and an existing QTWEBENGINE_CHROMIUM_FLAGS
#           still wins.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use JSON::PP qw(decode_json);

my $root = "$FindBin::Bin/..";
my $entry = read_file("$root/desktop/jawnos-desktop");

# The default is a house view, not a battery-limited tab: the four switches keep
# a window behind another one (Zed) live so its socket beats and revision
# handling still run. A user's own value still wins through setdefault.
like($entry, qr/_CHROMIUM_FLAGS/, 'the launcher names the no-throttle flags');
like($entry, qr/--disable-background-timer-throttling/, 'keeping timers at full rate by default');
like($entry, qr/--disable-backgrounding-occluded-windows/, 'and an occluded window live by default');
like($entry, qr/--disable-renderer-backgrounding/, 'and the renderer at normal priority by default');
like($entry, qr/--disable-features=IntensiveWakeUpThrottling,CalculateNativeWinOcclusion/,
	'and with wake-up throttling and native occlusion off');

# The opt-in path exists and is parsed before the flags are chosen.
like($entry, qr/def _power_saver\(/, 'the launcher parses the power-saver choice');
like($entry, qr/--power-saver/, 'as a command-line flag');
like($entry, qr/JAWNOS_DESKTOP_POWER/, 'and as an environment switch');
like($entry, qr/def _on_battery\(/, 'a discharging battery also opts in');
like($entry, qr/status.*discharging/s, 'by reading the power_supply status');
like($entry, qr/enabled = False/, 'while an explicit 0 keeps the live path');
like($entry, qr/def _chromium_flags\(/, 'the flag decision is one helper');
like($entry, qr/None if power_saver else _CHROMIUM_FLAGS/,
	'power-saver yields no default flags');

# The decision and setdefault happen before Qt is probed or imported.
my $flags_at = index($entry, 'QTWEBENGINE_CHROMIUM_FLAGS');
my $probe_at = index($entry, 'if not _qt_available');
my $import_at = index($entry, 'from jawnos_desktop.qt_shell import main');
ok($flags_at >= 0 && $probe_at > $flags_at,
	'the flags are set before Qt WebEngine is probed');
ok($flags_at >= 0 && $import_at > $flags_at,
	'and before the Qt shell is imported');

# Exercise the real functions, not only their source.
my $python = <<'PY';
import contextlib, importlib.machinery, importlib.util, io, json, os, sys

loader = importlib.machinery.SourceFileLoader("jawnos_desktop_entry", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

def clear():
    os.environ.pop("QTWEBENGINE_CHROMIUM_FLAGS", None)
    os.environ.pop("JAWNOS_DESKTOP_POWER", None)

clear()
real_on_battery = mod._on_battery
mod._on_battery = lambda: False
default_flags = mod._chromium_flags(False)
power_flags = mod._chromium_flags(True)

clear()
plain = mod._power_saver([])
flagged = mod._power_saver(["--power-saver", "--engine", "qt"])
os.environ["JAWNOS_DESKTOP_POWER"] = "1"
env_set = mod._power_saver([])
clear()
engine = mod._engine(flagged[1])

mod._on_battery = lambda: True
clear()
battery_plain = mod._power_saver([])
os.environ["JAWNOS_DESKTOP_POWER"] = "0"
battery_off = mod._power_saver([])
os.environ["JAWNOS_DESKTOP_POWER"] = "1"
battery_env_on = mod._power_saver([])
clear()
mod._on_battery = lambda: False
mains_plain = mod._power_saver([])

import tempfile
with tempfile.TemporaryDirectory() as d:
    os.makedirs(os.path.join(d, "BAT0"))
    with open(os.path.join(d, "BAT0", "type"), "w", encoding="ascii") as fh:
        fh.write("Battery\n")
    with open(os.path.join(d, "BAT0", "status"), "w", encoding="ascii") as fh:
        fh.write("Discharging\n")
    battery_true = real_on_battery(d)
    with open(os.path.join(d, "BAT0", "status"), "w", encoding="ascii") as fh:
        fh.write("Charging\n")
    battery_false = real_on_battery(d)

clear()
mod._qt_available = lambda: False
with contextlib.redirect_stderr(io.StringIO()):
    rc_default = mod.main(["--engine", "qt"])
default_env = os.environ.get("QTWEBENGINE_CHROMIUM_FLAGS")

clear()
with contextlib.redirect_stderr(io.StringIO()):
    rc_power = mod.main(["--power-saver"])
power_env = os.environ.get("QTWEBENGINE_CHROMIUM_FLAGS")

clear()
mod._on_battery = lambda: True
with contextlib.redirect_stderr(io.StringIO()):
    rc_battery = mod.main([])
battery_env = os.environ.get("QTWEBENGINE_CHROMIUM_FLAGS")
clear()
mod._on_battery = lambda: False

clear()
os.environ["QTWEBENGINE_CHROMIUM_FLAGS"] = "--from-user"
with contextlib.redirect_stderr(io.StringIO()):
    mod.main([])
user_env = os.environ.get("QTWEBENGINE_CHROMIUM_FLAGS")

print(json.dumps({
    "default_flags": default_flags,
    "power_flags": power_flags,
    "plain": [int(plain[0]), list(plain[1])],
    "flagged": [int(flagged[0]), list(flagged[1])],
    "env": [int(env_set[0]), list(env_set[1])],
    "battery_plain": [int(battery_plain[0]), list(battery_plain[1])],
    "battery_off": [int(battery_off[0]), list(battery_off[1])],
    "battery_env_on": [int(battery_env_on[0]), list(battery_env_on[1])],
    "mains_plain": [int(mains_plain[0]), list(mains_plain[1])],
    "battery_true": int(battery_true),
    "battery_false": int(battery_false),
    "engine": list(engine),
    "rc_default": rc_default,
    "default_env": default_env,
    "rc_power": rc_power,
    "power_env": power_env,
    "rc_battery": rc_battery,
    "battery_env": battery_env,
    "user_env": user_env,
}))
PY

my $tmp = tempdir(CLEANUP => 1);
write_file("$tmp/check.py", $python);
my $out = `cd "$root" && python3 "$tmp/check.py" "$root/desktop/jawnos-desktop" 2>&1`;
my $data = eval { decode_json($out) };
ok($data, 'the launcher functions load and answer') or diag($out);

if ($data) {
	like($data->{default_flags}, qr/--disable-background-timer-throttling/,
		'default flags include background-timer keeping');
	like($data->{default_flags}, qr/--disable-backgrounding-occluded-windows/,
		'default flags include the occluded-window switch');
	like($data->{default_flags}, qr/--disable-renderer-backgrounding/,
		'default flags include renderer priority');
	like($data->{default_flags}, qr/IntensiveWakeUpThrottling,CalculateNativeWinOcclusion/,
		'default flags include the two disabled features');
	is($data->{power_flags}, undef, 'power-saver yields no default flag string');

	is_deeply($data->{plain}, [0, []], 'no flag or env and mains leaves power-saver off');
	is_deeply($data->{battery_plain}, [1, []], 'a discharging battery turns power-saver on');
	is_deeply($data->{battery_off}, [0, []], 'JAWNOS_DESKTOP_POWER=0 keeps the live path on battery');
	is_deeply($data->{battery_env_on}, [1, []], 'JAWNOS_DESKTOP_POWER=1 turns it on');
	is_deeply($data->{mains_plain}, [0, []], 'mains keeps the live path');
	is($data->{battery_true}, 1, 'a discharging Battery makes _on_battery true');
	is($data->{battery_false}, 0, 'a charging Battery is not on battery');
	is_deeply($data->{flagged}, [1, ["--engine", "qt"]],
		'--power-saver turns it on and is consumed');
	is_deeply($data->{env}, [1, []], 'JAWNOS_DESKTOP_POWER=1 turns it on');
	is_deeply($data->{engine}, ['qt', []] , 'the remaining --engine argument still parses');

	is($data->{rc_default}, 2, 'the default run reaches the Qt availability probe');
	is($data->{default_env}, $data->{default_flags},
		'and the four flags are applied to QTWEBENGINE_CHROMIUM_FLAGS');
	is($data->{rc_power}, 2, 'the power-saver run reaches the Qt availability probe too');
	is($data->{power_env}, undef,
		'but leaves QTWEBENGINE_CHROMIUM_FLAGS unset, so Chromium may throttle');
	is($data->{rc_battery}, 2, 'the battery run reaches the Qt availability probe too');
	is($data->{battery_env}, undef,
		'and a battery leaves QTWEBENGINE_CHROMIUM_FLAGS unset too');
	is($data->{user_env}, '--from-user', "a user's own QTWEBENGINE_CHROMIUM_FLAGS wins");
}

done_testing();

# tests-for: desktop/install.sh desktop/jawnos_desktop/cli.py desktop/jawnos_desktop/core.py lib/JawnOS/Domain/Git.pm desktop/jawnos_desktop/core_paths.py desktop/jawnos_desktop/core_process.py desktop/jawnos_desktop/core_secrets.py desktop/jawnos_desktop/core_autostart.py desktop/jawnos_desktop/core_shell.py desktop/systemd/jawnos-watch.service.in
# covers:    The desktop's watcher is the supervisor the house was missing: it starts a tree that is down, and restarts one whose running version is not the on-disk version; it waits while the git watcher is still restaging a pull, so the prebuild cannot be killed mid-flight

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use RepoSource;

# The desktop's watcher is the supervisor the house was missing: it starts a
# tree that is down, and restarts one whose running version is not the on-disk
# version. A systemd --user unit keeps the watcher itself alive, without taking
# the tree down when the watcher stops.

my $root = repo_root();
my $core = read_file("$root/desktop/jawnos_desktop/core.py");
my $git = read_file("$root/lib/JawnOS/Domain/Git.pm");
my $core_paths = read_file("$root/desktop/jawnos_desktop/core_paths.py");
my $core_process = read_file("$root/desktop/jawnos_desktop/core_process.py");
my $core_secrets = read_file("$root/desktop/jawnos_desktop/core_secrets.py");
my $core_autostart = read_file("$root/desktop/jawnos_desktop/core_autostart.py");
my $core_shell = read_file("$root/desktop/jawnos_desktop/core_shell.py");
my $cli = read_file("$root/desktop/jawnos_desktop/cli.py");
my $unit = read_file("$root/desktop/systemd/jawnos-watch.service.in");
my $install = read_file("$root/desktop/install.sh");

like($core, qr/return "started", "jawn was down; started it/,
	'a down tree is started, not just reported');
like($core, qr/def game_running\(\):/, 'the supervisor knows a game holds the panel');
like($core, qr/\.presence", "gou-games"/, 'and reads the same marker the launch helper writes');
like($core, qr/ok, message = start_all\(jawn_dir, with_ble=with_ble\)/,
	'it goes through the combined jawn + BLE start');
like($core_paths, qr/def is_held\(\):/, 'a deliberate stop is remembered');
like($core, qr/return "held", "stopped by request"/, 'the watcher leaves a stopped tree alone');
like($cli, qr/action in \("started", "restarted"\)/,
	'the watch cooldown covers a start');
like($cli, qr/action in \("started", "restarted", "failed", "down", "held", "blocked"\)/,
	'the watch reports a start, a hold and a blocked port');

# Up means the app answered. A listener a child inherited (a flash started
# through sudo) accepts connections and never answers, so a bare connect read as
# "up" and the supervisor left the tree down for 18 minutes (2026-11-15). The
# bound-but-silent state is now its own action instead of a start that cannot
# succeed.
like($core, qr/def port_held\(/, 'the supervisor names the bound-but-silent probe');
like($core, qr/jawn_health\(jawn_dir, timeout=1\.0, port=port\)/,
	'up is the app health answer, not a bare connect');
like($core, qr/if port_held\(port\):/, 'a held port is checked before a start');
like($core, qr/return "blocked", /, 'and is reported as its own action');
like($cli, qr/"blocked"/, 'the watcher prints a blocked port');
like($unit, qr{^ExecStart=\@DESKTOP\@/jawnosctl watch --interval 10$}m,
	'the unit runs the watcher');
like($unit, qr/^Restart=always$/m, 'systemd restarts the watcher itself');
like($unit, qr/^KillMode=process$/m, 'stopping the watcher leaves the tree running');
like($install, qr/for unit in jawnos-bt jawnos jawnos-watch/, 'the installer writes the watcher unit');
like($install, qr/enable --now jawnos-watch\.service/, 'and enables it');
like($install, qr/requires PySide6 with Qt WebEngine/,
	'the installer names Qt WebEngine as the one desktop engine');
unlike($install, qr/web[K]it2gtk|gst-inspect-1\.0|gstreamer1\.0/,
	'and no longer checks for WebKitGTK or the GStreamer stack');

# desktop/mkosi is the image build tree. A build can leave root-owned .stage or
# output files there; copying the whole desktop aborted the table's install on
# exactly those. The app's own entries are copied and mkosi is skipped.
like($install, qr/for entry in "\$DESKTOP_SRC"\/\*/, 'the installer copies the app entries');
like($install, qr/mkosi\) continue/, 'and skips the image build tree');
like($install, qr/rm -rf "\$DEST\/mkosi"/, 'an older install loses the build tree');
unlike($install, qr/cp -R "\$DESKTOP_SRC\/\." "\$DEST\/"/,
	'never copies the whole desktop including mkosi');

# The supervisor is split by platform surface: spawn/kill, paths, secrets,
# autostart and shell helpers live in their own modules, and core.py keeps the
# public names by re-exporting them so no caller changes its imports.
like($core_paths, qr/^def config_dir\(\):/m, 'paths live in core_paths');
like($core_paths, qr/^def data_dir\(\):/m, 'including the XDG data root');
like($core_paths, qr/_xdg\("XDG_DATA_HOME", "\.local\/share"\)/,
	'with XDG_DATA_HOME and the same home fallback');
like($core_paths, qr/^def default_jawn_dir\(\):/m, 'including the tree locator');
like($core_process, qr/^def spawn_detached\(/m, 'detached spawn lives in core_process');
like($core_process, qr/start_new_session=True/, 'with the same session flag');
like($core_process, qr/^def _jawn_master_pids\(\):/m, 'and the /proc master scan');
like($core_process, qr/^def start_jawn\(/m, 'and the jawn lifecycle');
like($core_secrets, qr/^def _secret_tool\(\):/m, 'the keyring store lives in core_secrets');
like($core_secrets, qr/^def _fernet\(/m, 'with the Fernet fallback');
like($core_autostart, qr/^def set_autostart\(/m, 'autostart lives in core_autostart');
like($core_autostart, qr/jawnos-bt\.desktop/, 'with the same XDG unit name');
like($core_shell, qr/^def open_console\(/m, 'the terminal launcher lives in core_shell');
like($core_shell, qr/webbrowser\.open/, 'and the browser open');
like($core, qr/from \.core_paths import/, 'core re-exports the path helpers');
like($core, qr/from \.core_process import/, 'the process helpers');
like($core, qr/from \.core_autostart import/, 'autostart');
like($core, qr/from \.core_shell import/, 'and the shell helpers');
like($core, qr/from \.core_secrets import manager_host/, 'and the ticket host');
unlike($core, qr/^def spawn_detached\(/m, 'core.py no longer defines the process primitives');
like($core_process, qr/def stop_jawn\(jawn_dir, wait=12\.0, keep_ollama=False\)/,
	'a restart can keep the model server');
like($core_process, qr/stop_jawn\(jawn_dir, keep_ollama=True\)/,
	'the restart path keeps it');
like($core_process, qr/--keep-ollama/, 'and tells the killer so');
unlike($core, qr/^def config_dir\(\):/m, 'nor the path helpers');

# A pull is not instant: the desktop's version check can fire while the watcher
# is restaging and kill the bundle prebuild, leaving the first page load to pay
# the terser build. The watcher marks the pull in flight and the desktop waits.
my $mark_at = index($git, 'git-updating');
my $bundle_at = index($git, 'prebuild_bundle.pl');
my $clear_at = index($git, 'unlink $updating_marker');
ok($mark_at >= 0, 'the git watcher marks a pull in flight');
ok($mark_at >= 0 && $bundle_at > $mark_at && $clear_at > $bundle_at,
	'the mark is set before the bundle prebuild and cleared with the restart');
like($core, qr/def git_update_in_progress\(/, 'the desktop knows the marker');
like($core, qr/if git_update_in_progress\(\):/, 'and skips the version restart while it is fresh');

my $python = qx{python3 --version 2>/dev/null};

SKIP: {
	skip 'python3 is not installed', 13 unless $python;

	my $dir = tempdir(CLEANUP => 1);
	my $state = tempdir(CLEANUP => 1);
	my $py = "$dir/probe.py";
	write_file($py, <<'PY');
import os
import sys
import time
os.environ['HOME'] = sys.argv[2]
os.environ['XDG_STATE_HOME'] = sys.argv[2]
os.environ['XDG_DATA_HOME'] = sys.argv[2] + '/data'
sys.path.insert(0, sys.argv[1] + '/desktop')
from jawnos_desktop import core
from jawnos_desktop import core_autostart, core_paths, core_process, core_secrets, core_shell

real_version_mismatch = core.version_mismatch

print('data:' + core_paths.data_dir())

print('split:' + str(
    core.config_dir is core_paths.config_dir
    and core.spawn_detached is core_process.spawn_detached
    and core.start_jawn is core_process.start_jawn
    and core.autostart_path is core_autostart.autostart_path
    and core.open_console is core_shell.open_console
    and core.manager_host is core_secrets.manager_host))

core.set_held(True)
print('held:' + str(core.is_held()))
core.version_mismatch = lambda d: None
core.jawn_up = lambda d: False
print('downheld:' + core.restart_if_stale('/x')[0])
core.set_held(False)
print('cleared:' + str(core.is_held()))

core.port_held = lambda port: False
core.start_all = lambda d, with_ble=True: (True, 'starting jawn')
print('down:' + core.restart_if_stale('/x')[0])

core.version_mismatch = real_version_mismatch
core.jawn_up = lambda d: True
core.jawn_version = lambda d: '1.1'
core.running_version = lambda d: '1.0'
marker = os.path.join(core.home(), '.president', 'git-updating')
os.makedirs(os.path.dirname(marker), exist_ok=True)
open(marker, 'w').write('x')
print('gitbusy:' + str(core.version_mismatch('/x')))
old = time.time() - 300
os.utime(marker, (old, old))
print('gitidle:' + str(core.version_mismatch('/x')))

core.version_mismatch = lambda d: ('1.0', '1.1')
core.restart_all = lambda d, with_ble=True: (True, 'restarted')
print('stale:' + core.restart_if_stale('/x')[0])

# The desktop self-update must not restart on a VERSION bump when the desktop
# tree's content did not move. A touch changes the mtime; the content stamp
# stays put, while a real edit moves it.
stamp_root = os.path.join(sys.argv[2], 'stamp_tree')
os.makedirs(stamp_root, exist_ok=True)
stamp_file = os.path.join(stamp_root, 'a.py')
open(stamp_file, 'w').write('one')
s1 = core._tree_stamp(stamp_root)
os.utime(stamp_file, None)
s2 = core._tree_stamp(stamp_root)
open(stamp_file, 'w').write('two')
s3 = core._tree_stamp(stamp_root)
print('stampsame:' + str(s1 == s2))
print('stampchange:' + str(s1 != s3))

core.repo_desktop_ready = lambda s: True
core.repo_desktop_dir = lambda s: stamp_root
core.desktop_version = lambda d: (2, '0.0.2')
core.installed_info = lambda: {'stamp': s1, 'versionCode': 1}
open(stamp_file, 'w').write('one')
os.utime(stamp_file, None)
print('autosame:' + str(core.auto_update_available({'jawn_dir': '/x'})))
open(stamp_file, 'w').write('two')
print('autochanged:' + str(core.auto_update_available({'jawn_dir': '/x'})))

# Running straight from the repo tree (house/dev machine): there is no
# separate installed copy, so the baseline is this process's first check.
# A content edit alone (no VERSION rise) must not offer a restart; a
# VERSION rise with the stamp still put must not either; both together
# offer it, applying moves the baseline, and the next check is quiet.
core.repo_desktop_ready = lambda s: False
core.DESKTOP_DIR = stamp_root
core.desktop_version = lambda d: (2, '0.0.2')
open(stamp_file, 'w').write('one')
core._startup_snapshot.clear()
print('selfbase:' + str(core.auto_update_available({'jawn_dir': '/x'})))
open(stamp_file, 'w').write('two')
print('selfedit:' + str(core.auto_update_available({'jawn_dir': '/x'})))
core.desktop_version = lambda d: (3, '0.0.3')
open(stamp_file, 'w').write('one')
print('selfbumpnostamp:' + str(core.auto_update_available({'jawn_dir': '/x'})))
open(stamp_file, 'w').write('two')
print('selfchanged:' + str(core.auto_update_available({'jawn_dir': '/x'})))
print('selfapply:' + str(core.apply_update({'jawn_dir': '/x'})))
print('selfafter:' + str(core.auto_update_available({'jawn_dir': '/x'})))
PY

	open(my $fh, '-|', 'python3', $py, $root, $state) or die "python3: $!\n";
	my $out = do { local $/; <$fh> };
	close $fh;
	like($out, qr/^held:True$/m, 'a stop is held for this boot');
	like($out, qr/^downheld:held$/m, 'the watcher does not resurrect a stopped tree');
	like($out, qr/^cleared:False$/m, 'a start clears the hold');
	like($out, qr/^down:started$/m, 'restart_if_stale starts a down tree');
	like($out, qr/^stale:restarted$/m, 'and still restarts a stale one');
	like($out, qr/^gitbusy:None$/m, 'a pull in flight is not a version restart');
	like($out, qr/^gitidle:\('1\.0', '1\.1'\)$/m, 'once the marker is stale the restart proceeds');
	like($out, qr/^data:\Q$state\E\/data$/m, 'the data root honours XDG_DATA_HOME as before');
	like($out, qr/^split:True$/m, 'core re-exports the split modules');
	like($out, qr/^stampsame:True$/m, 'a touched desktop tree keeps its content stamp');
	like($out, qr/^stampchange:True$/m, 'a real desktop edit moves the content stamp');
	like($out, qr/^autosame:None$/m, 'a VERSION bump with no desktop change does not restart the app');
	like($out, qr/^autochanged:\('0\.0\.2', 2\)$/m, 'a real desktop change is offered to the self-update');
	like($out, qr/^selfbase:None$/m, 'a repo-run copy baselines itself on its first check');
	like($out, qr/^selfedit:None$/m, 'a repo-run edit with no VERSION rise does not offer a restart');
	like($out, qr/^selfbumpnostamp:None$/m, 'a repo-run VERSION rise with no desktop change does not offer one');
	like($out, qr/^selfchanged:\('0\.0\.3', 3\)$/m, 'both together offer the repo-run copy its restart');
	like($out, qr/^selfapply:\(True, '0\.0\.3', 3\)$/m, 'applying in place needs no copy');
	like($out, qr/^selfafter:None$/m, 'and the applied baseline does not offer it again');
}

done_testing();

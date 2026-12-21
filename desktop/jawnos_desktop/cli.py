"""``jawnosctl`` -- the JawnOS desktop command line.

Everything the dashboard does is available headless here, so the same tool
covers a desktop, a server, and a script. In particular ``status`` is a cheap
liveness probe and ``ble`` drives the bridge on either machine.
"""

import argparse
import json
import os
import shutil
import socket
import subprocess
import sys
import time

from . import __version__, core


# --------------------------------------------------------------------------
# output helpers
# --------------------------------------------------------------------------

def _tick(value):
    return "running" if value else "stopped"


def _human_uptime(seconds):
    try:
        total = int(seconds)
    except (TypeError, ValueError):
        return "unknown"
    days, rem = divmod(total, 86400)
    hours, rem = divmod(rem, 3600)
    minutes = rem // 60
    if days:
        return "%dd %dh" % (days, hours)
    if hours:
        return "%dh %dm" % (hours, minutes)
    return "%dm" % minutes


def cmd_status(args):
    settings = core.load_settings()
    info = core.status(settings)
    if args.json:
        print(json.dumps(info, indent=2, sort_keys=True))
        return 0
    print("jawn:       %s   (%s)" % (_tick(info["jawn_up"]), info["jawn_dir"]))
    print("  ui port:  %d" % info["jawn_port"])
    if not info["jawn_up"] and info.get("port_held"):
        print("  port:     %d is bound but the manager does not answer" % info["jawn_port"])
        print("            (a leftover listener; a job started with sudo keeps it)")
    health = info.get("health")
    if health:
        peers = health.get("peers") or []
        print("  version:  %s   (up %s, %d peer%s)" % (
            health.get("version", "?"),
            _human_uptime(health.get("uptime")),
            len(peers), "" if len(peers) == 1 else "s"))
        disk = core.jawn_version(info["jawn_dir"])
        if disk and health.get("version") and disk != health.get("version"):
            print("  disk:     %s   (restart pending)" % disk)
    elif info["jawn_up"]:
        print("  version:  (health did not answer)")
    print("BLE bridge: %s   (127.0.0.1:%d)" % (_tick(info["ble_up"]), core.BRIDGE_PORT))
    print("autostart:  %s" % ("enabled" if info["autostart"] else "disabled"))
    return 0


def cmd_start(args):
    settings = core.load_settings()
    ok, message = core.start_all(settings["jawn_dir"], settings.get("ble_with_jawn", True))
    print(message)
    return 0 if ok else 1


def cmd_stop(args):
    settings = core.load_settings()
    ok, message = core.stop_all(settings["jawn_dir"], settings.get("ble_with_jawn", True))
    print(message)
    return 0 if ok else 1


def cmd_restart(args):
    settings = core.load_settings()
    ok, message = core.restart_all(settings["jawn_dir"], settings.get("ble_with_jawn", True))
    print(message)
    return 0 if ok else 1


def cmd_watch(args):
    """Keep the running tree up and on the on-disk version.

    A code sync writes new files (and VERSION) without touching the process,
    so a supervisor that only starts the tree once can sit on old code. This
    loop is also the liveness supervisor: when the tree is down it starts it,
    and when the running version is not the on-disk one it restarts it whole.
    """
    settings = core.load_settings()
    jawn_dir = settings["jawn_dir"]
    with_ble = settings.get("ble_with_jawn", True)
    interval = max(10, int(args.interval))
    print("watching %s every %ds (Ctrl+C to stop)" % (jawn_dir, interval), flush=True)
    last_action = None
    last_restart = 0.0
    try:
        while True:
            # a restart takes tens of seconds; do not chase a health answer from
            # the tree that is still coming down or booting
            if time.time() - last_restart >= 180:
                action, message = core.restart_if_stale(jawn_dir, with_ble=with_ble)
                if action in ("started", "restarted"):
                    last_restart = time.time()
            else:
                action, message = "waiting", "restart settling"
            if action != last_action and action in ("started", "restarted", "failed", "down", "held", "blocked"):
                print("%s %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), message), flush=True)
            last_action = action
            # The console stream is append-only and inherited by ./jawn, so a
            # long run can grow it without bound; trim it on each tick.
            core.cap_log(core.jawn_stdout_log_path())
            core.cap_log(core.ble_log_path())
            time.sleep(interval)
    except KeyboardInterrupt:
        print("stopped", flush=True)
        return 0


def cmd_start_menu(args):
    """Toggle the JawnOS start menu through the manager's console channel."""
    from . import usage
    try:
        client = usage.ManagerClient(jawn_dir=core.load_settings().get("jawn_dir"))
        answer = client.post_form("/manager/start_menu/toggle", {"toggle": 1})
    except Exception as exc:  # noqa: BLE001 - a CLI reports, never crashes
        sys.stderr.write("jawnosctl: start menu failed: %s\n" % exc)
        return 1
    if isinstance(answer, dict) and answer.get("ok"):
        return 0
    sys.stderr.write("jawnosctl: the manager did not answer the start menu\n")
    return 1


def cmd_open(args):
    # App access on Enforce refuses a plain browser. The installed app holds
    # the key, so prefer it; a headless box has no GUI and falls back to the
    # browser path (which is answered with the open-in-the-app page).
    if core.open_ui(core.load_settings()["jawn_dir"], prefer_app=True):
        return 0
    print("could not open the JawnOS app or a browser")
    return 1


def cmd_log(args):
    path = core.jawn_log_path(core.load_settings()["jawn_dir"])
    if args.follow:
        return _follow(path, args.lines)
    text = core.tail_log(path, args.lines)
    sys.stdout.write(text + ("\n" if text and not text.endswith("\n") else ""))
    return 0


def _follow(path, lines):
    import subprocess
    subprocess.run(["tail", "-n", str(lines), "-f", path])
    return 0


def cmd_dir(args):
    settings = core.load_settings()
    if not args.path:
        print(settings["jawn_dir"])
        return 0
    settings["jawn_dir"] = os.path.expanduser(args.path)
    core.save_settings(settings)
    print("jawn directory set to %s" % settings["jawn_dir"])
    return 0


def cmd_autostart(args):
    if args.action == "status":
        print("enabled" if core.autostart_enabled() else "disabled")
        return 0
    enabled = args.action == "enable"
    core.set_autostart(enabled)
    settings = core.load_settings()
    settings["autostart"] = enabled
    core.save_settings(settings)
    print("autostart %s" % ("enabled" if enabled else "disabled"))
    return 0


def _voice_unit_path():
    return os.path.join(os.path.expanduser("~/.config/systemd/user"),
                        "jawnos-voice.service")


def _voice_systemctl(*actions):
    tool = shutil.which("systemctl")
    if not tool or not os.path.isfile(_voice_unit_path()):
        return False
    try:
        done = subprocess.run([tool, "--user"] + list(actions) +
                              ["jawnos-voice.service"],
                              stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0


def cmd_voice(args):
    from . import voice

    if args.action == "status":
        info = voice.status()
        print("voice listener: %s (%s)" % (
            "running" if info["running"] else "stopped",
            "enabled" if info["enabled"] else "disabled"))
        print("  mode:   %s" % info.get("mode_label"))
        print("  listen: %s" % ("listening" if info.get("listening") else "not listening"))
        if info.get("last_heard"):
            print("  heard:  %s" % info.get("last_heard"))
        if (info.get("state") or {}).get("error"):
            print("  error:  %s" % info["state"]["error"])
        engine = info.get("engine") or {}
        if engine:
            print("  engine: %s%s" % (
                engine.get("input") or "(no patched input)",
                "  (patching)" if engine.get("patching") else "  (idle)"))
        print("  gate:   %s%s" % (
            info["helper"], "" if info["helper_ready"]
            else "  (not built: jawnosctl voice build)"))
        print("  mic:    %s (%s)" % (info.get("mic_tool") or "none",
                                     info.get("input")))
        if not info.get("mic_tool"):
            print("          install pipewire-utils, pulseaudio-utils or alsa-utils")
        print("  player: %s" % (info.get("player") or "none"))
        print("  log:    %s" % info["log"])
        return 0

    if args.action == "build":
        try:
            path = voice.build_helper(force=args.force)
        except voice.VoiceError as exc:
            print("voice: %s" % exc)
            return 1
        print("wake-word gate: %s" % path)
        return 0

    if args.action == "test":
        try:
            result = voice.test_capture(args.seconds)
        except voice.VoiceError as exc:
            print("voice: %s" % exc)
            return 1
        print("peak score over %ds: %d/255   wakes: %d" % (
            result["seconds"], result["peak"], result["fired"]))
        print("(say the wake phrase while it runs; a real 'Hey Jawn' peaks near 255)")
        return 0

    if args.action == "enable":
        settings = voice.load_settings()
        settings["enabled"] = True
        if getattr(args, "mode", None):
            settings["mode"] = args.mode
        if getattr(args, "input", None) is not None:
            settings["input"] = args.input
        if getattr(args, "cutoff", None) is not None:
            if not 0.0 < args.cutoff < 1.0:
                print("voice: --cutoff must be between 0 and 1")
                return 2
            settings["cutoff"] = args.cutoff
        if getattr(args, "voice", None):
            settings["voice"] = args.voice
        voice.save_settings(settings)
        if _voice_systemctl("enable", "--now"):
            print("voice listener enabled (systemd --user)")
        elif _voice_systemctl("start"):
            print("voice listener enabled")
        else:
            daemon = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                  os.pardir, "jawnos-voice-daemon")
            daemon = os.path.abspath(daemon)
            try:
                subprocess.Popen([sys.executable, daemon],
                                 stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL,
                                 start_new_session=True)
            except OSError as exc:
                print("voice: could not start the daemon: %s" % exc)
                return 1
            print("voice listener enabled (daemon started)")
        if not os.access(voice.helper_path(), os.X_OK):
            print("  build the gate first: jawnosctl voice build")
        return 0

    if args.action == "disable":
        settings = voice.load_settings()
        settings["enabled"] = False
        voice.save_settings(settings)
        _voice_systemctl("disable", "--now")
        pid = voice.read_pid()
        if pid:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
        print("voice listener disabled")
        return 0

    if args.action == "log":
        path = voice.log_path()
        if args.follow:
            return _follow(path, args.lines)
        text = core.tail_log(path, args.lines)
        sys.stdout.write(text + ("\n" if text and not text.endswith("\n") else ""))
        return 0

    return 0


def cmd_ticket(args):
    from . import secrets
    if args.action == "import":
        url = args.url
        if url is None:
            url = sys.stdin.read().strip()
        ok, message = secrets.store(url)
        print(message)
        return 0 if ok else 1
    if args.action == "clear":
        secrets.clear()
        print("ticket cleared")
        return 0
    if args.action == "show":
        url = secrets.load()
        print(secrets.mask(url) if url else "no ticket stored")
        return 0 if url else 1
    # status
    print(secrets.describe())
    return 0


# --------------------------------------------------------------------------
# ble passthrough: speak the bridge protocol directly
# --------------------------------------------------------------------------

def _stream(command, stop_events, timeout):
    """Send one command and print every event line until a stop event."""
    try:
        sock = socket.create_connection(("127.0.0.1", core.BRIDGE_PORT), timeout=timeout)
    except OSError:
        print("BLE bridge is not running (start it with: jawnosctl ble start)")
        return 1
    sock.settimeout(timeout)
    try:
        sock.sendall((json.dumps(command) + "\n").encode("utf-8"))
        deadline = time.time() + timeout
        buf = b""
        while time.time() < deadline:
            try:
                chunk = sock.recv(65536)
            except socket.timeout:
                break
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                try:
                    event = json.loads(line.decode("utf-8"))
                except ValueError:
                    continue
                print(json.dumps(event))
                if event.get("event") in stop_events:
                    return 0
    finally:
        sock.close()
    return 0


def cmd_ble(args):
    action = args.action
    if action in (None, "status"):
        result = _stream({"cmd": "status"}, {"status"}, 5)
        return result
    if action == "start":
        ok, message = core.start_ble()
        print(message)
        return 0 if ok else 1
    if action == "stop":
        ok, message = core.stop_ble()
        print(message)
        return 0 if ok else 1
    if action == "scan":
        return _stream({"cmd": "scan", "seconds": args.seconds}, {"scan_done", "error"}, args.seconds + 15)
    if action == "connect":
        if not args.mac:
            print("ble connect needs a mac")
            return 1
        cmd = {"cmd": "connect", "mac": args.mac}
        for key in ("service", "rx", "tx"):
            value = getattr(args, key)
            if value:
                cmd[key] = value
        if args.mtu:
            cmd["mtu"] = args.mtu
        return _stream(cmd, {"connected", "disconnected", "error"}, 30)
    if action == "disconnect":
        return _stream({"cmd": "disconnect"}, {"disconnected", "status", "error"}, 10)
    if action == "send":
        message = args.message
        if message is None:
            message = sys.stdin.read()
        message = message.rstrip()
        if not message:
            print("ble send needs a message")
            return 1
        return _stream({"cmd": "send", "message": message}, {"sent", "error"}, 30)
    print("unknown ble action: %s" % action)
    return 1


def build_parser():
    parser = argparse.ArgumentParser(prog="jawnosctl", description="Control the JawnOS desktop")
    parser.add_argument("--version", action="version", version="jawnosctl " + __version__)
    sub = parser.add_subparsers(dest="command")

    p = sub.add_parser("status", help="report jawn and BLE bridge liveness")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_status)

    sub.add_parser("start", help="start jawn (and the BLE bridge)").set_defaults(func=cmd_start)
    sub.add_parser("stop", help="stop the whole jawn tree").set_defaults(func=cmd_stop)
    sub.add_parser("restart", help="restart jawn").set_defaults(func=cmd_restart)
    p = sub.add_parser("watch", help="restart jawn when the running version is not the on-disk one")
    p.add_argument("--interval", type=int, default=60, help="seconds between checks (minimum 10)")
    p.set_defaults(func=cmd_watch)
    sub.add_parser("open", help="open the JawnOS UI (the app when installed, else a browser)").set_defaults(func=cmd_open)
    sub.add_parser("start-menu", help="toggle the JawnOS start menu (the Super key on Sway)").set_defaults(func=cmd_start_menu)

    p = sub.add_parser("log", help="show jawn's log")
    p.add_argument("-n", "--lines", type=int, default=200)
    p.add_argument("-f", "--follow", action="store_true")
    p.set_defaults(func=cmd_log)

    p = sub.add_parser("dir", help="show or set the jawn directory")
    p.add_argument("path", nargs="?")
    p.set_defaults(func=cmd_dir)

    p = sub.add_parser("autostart", help="toggle the BLE bridge and app/site time at login")
    p.add_argument("action", choices=["enable", "disable", "status"])
    p.set_defaults(func=cmd_autostart)

    p = sub.add_parser("ticket", help="import/clear the stored (encrypted) login ticket")
    p.add_argument("action", choices=["import", "show", "clear", "status"])
    p.add_argument("url", nargs="?", help="the ticket URL (or pipe it on stdin)")
    p.set_defaults(func=cmd_ticket)

    p = sub.add_parser("ble", help="drive the BLE bridge")
    p.add_argument("action", nargs="?", choices=["start", "stop", "status", "scan", "connect", "disconnect", "send"])
    p.add_argument("mac", nargs="?")
    p.add_argument("--seconds", type=int, default=8)
    p.add_argument("--service")
    p.add_argument("--rx")
    p.add_argument("--tx")
    p.add_argument("--mtu", type=int, default=0)
    p.add_argument("--message")
    p.set_defaults(func=cmd_ble, default_ble=True)

    p = sub.add_parser("voice", help="the desktop wake-word listener")
    p.add_argument("action", choices=["status", "enable", "disable", "build", "test", "log"])
    p.add_argument("--force", action="store_true", help="build even when the gate exists")
    p.add_argument("--seconds", type=int, default=4, help="seconds for test")
    p.add_argument("--mode", choices=["hey_jawn", "jawn_do", "vad"],
                   help="the gate to use on enable")
    p.add_argument("--input", help="microphone source for enable (default: system)")
    p.add_argument("--cutoff", type=float, help="model cutoff for enable (0-1)")
    p.add_argument("--voice", help="piper voice for enable (a name or .onnx path)")
    p.add_argument("-n", "--lines", type=int, default=100)
    p.add_argument("-f", "--follow", action="store_true")
    p.set_defaults(func=cmd_voice)

    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help()
        return 0
    return args.func(args) or 0


if __name__ == "__main__":
    sys.exit(main())

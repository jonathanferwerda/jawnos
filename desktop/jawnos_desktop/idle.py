"""JawnOS idle policy on Sway: DPMS and lock through swayidle.

Power's Screen off after and Suspend + Lock choices are written by
``scripts/jawnos_power.pl`` to ``$XDG_STATE_HOME/jawnos/idle.json`` as
``{"screen_timeout": <minutes>, "lock_on_sleep": 0|1}``. This helper keeps one
``swayidle`` process alive for those choices:

* ``screen_timeout`` above zero turns the display off (``swaymsg output '*'
  dpms off``) and locks the session (``swaylock -f``) after that many idle
  minutes; ``resume`` turns the display back on.
* ``lock_on_sleep`` locks before the machine suspends (swayidle's
  ``before-sleep``, fed by logind's PrepareForSleep).

The XFCE fallback session keeps its gsettings/xfconf timer. This helper polls
the file, restarts swayidle when the policy changes, and does nothing when the
policy is Never/no-lock.
"""

import argparse
import json
import logging
import os
import shutil
import signal
import subprocess
import sys
import threading

LOG = logging.getLogger("jawnos.idle")

POLL_SECONDS = 2.0
LOCK_COMMAND = "swaylock -f -c 000000"
DPMS_OFF = "%s output '*' dpms off"
DPMS_ON = "%s output '*' dpms on"


def config_path():
    """The state file jawnos_power.pl writes and this helper watches."""
    base = os.environ.get("XDG_STATE_HOME") or os.path.join(
        os.path.expanduser("~"), ".local", "state")
    return os.path.join(base, "jawnos", "idle.json")


def read_config(path=None):
    """The current idle policy, with a missing or bad file read as Never."""
    path = path or config_path()
    data = {}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            loaded = json.load(handle)
        if isinstance(loaded, dict):
            data = loaded
    except Exception:
        data = {}
    try:
        minutes = int(data.get("screen_timeout") or 0)
    except (TypeError, ValueError):
        minutes = 0
    if minutes < 0:
        minutes = 0
    return {"screen_timeout": minutes,
            "lock_on_sleep": bool(data.get("lock_on_sleep"))}


def swayidle_args(config, swayidle="swayidle", swaylock=None, swaymsg=None):
    """The swayidle argv for one policy, or None when there is nothing to run.

    Pure so the policy is testable without swayidle: commands are the shell
    strings swayidle runs, and a missing tool drops only its own event.
    """
    config = config if isinstance(config, dict) else {}
    try:
        minutes = int(config.get("screen_timeout") or 0)
    except (TypeError, ValueError):
        minutes = 0
    if minutes < 0:
        minutes = 0
    seconds = minutes * 60
    lock = swaylock if swaylock is not None else (shutil.which("swaylock") or "")
    msg = swaymsg if swaymsg is not None else (shutil.which("swaymsg") or "")
    args = [swayidle or "swayidle", "-w"]
    added = False
    if seconds > 0:
        if lock:
            args += ["timeout", str(seconds), "%s -f -c 000000" % lock]
            added = True
        if msg:
            args += ["timeout", str(seconds), DPMS_OFF % msg]
            added = True
    if config.get("lock_on_sleep") and lock:
        args += ["before-sleep", "%s -f -c 000000" % lock]
        added = True
    if seconds > 0 and msg:
        args += ["resume", DPMS_ON % msg]
        added = True
    return args if added else None


class IdleRunner:
    """Keep one swayidle aligned with the idle policy file."""

    def __init__(self, stop_event=None, interval=POLL_SECONDS, path=None,
                 popen=None, which=shutil.which, logger=None):
        self.stop = stop_event or threading.Event()
        self.interval = max(0.2, float(interval or POLL_SECONDS))
        self.path = path or config_path()
        self.popen = popen or self._popen
        self.which = which
        self.log = logger or LOG

    def _popen(self, argv):
        return subprocess.Popen(argv, stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL)

    def _desired(self):
        config = read_config(self.path)
        args = swayidle_args(
            config,
            swayidle=self.which("swayidle") or "swayidle",
            swaylock=self.which("swaylock") or "",
            swaymsg=self.which("swaymsg") or "")
        if args and not self.which("swayidle"):
            self.log.warning("swayidle is not installed; idle policy unchanged")
            return None
        return args

    def _stop_proc(self, proc):
        if proc is None:
            return
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    def run(self):
        self.log.info("watching %s", self.path)
        proc = None
        current = object()
        try:
            while not self.stop.is_set():
                args = self._desired()
                if args != current:
                    current = args
                    self._stop_proc(proc)
                    proc = None
                    if args:
                        try:
                            proc = self.popen(args)
                            self.log.info("idle policy: %s", " ".join(args[1:]))
                        except Exception as exc:
                            self.log.warning("could not start swayidle: %s", exc)
                if self.stop.wait(self.interval):
                    break
        finally:
            self._stop_proc(proc)
        return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-idle",
        description="Keep Sway's swayidle (lock + DPMS) in step with JawnOS Power's idle policy.")
    parser.add_argument("--interval", type=float, default=POLL_SECONDS,
                        help="seconds between policy file checks (default %.1f)" % POLL_SECONDS)
    parser.add_argument("--config", default="",
                        help="idle.json path (default $XDG_STATE_HOME/jawnos/idle.json)")
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="jawnos-idle: %(message)s")
    stop = threading.Event()

    def halt(*_args):
        stop.set()

    try:
        signal.signal(signal.SIGTERM, halt)
        signal.signal(signal.SIGINT, halt)
    except Exception:
        pass
    runner = IdleRunner(stop_event=stop, interval=args.interval,
                        path=args.config or None)
    return runner.run()

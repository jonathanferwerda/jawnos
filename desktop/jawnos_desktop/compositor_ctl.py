"""``jawnos-compositor-ctl`` -- the small compositor control used by jawnos-idle.

The idle helper runs on Sway and on the JawnOS compositor. Where Sway uses
``swaymsg output '*' dpms``, the compositor answers its own IPC socket; this
module is the scriptable bridge for that one action so the idle policy stays a
plain command string.
"""

import argparse
import sys

from . import compositor_ipc


def dpms(on, path=None):
    """Turn the outputs on (True) or off (False) over the compositor socket."""
    return compositor_ipc.dpms(bool(on), path=path)


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-compositor-ctl",
        description="Control the JawnOS compositor (display power).")
    sub = parser.add_subparsers(dest="command", required=True)
    power = sub.add_parser("dpms", help="turn the outputs on or off")
    power.add_argument("state", choices=("on", "off", "1", "0"))
    power.add_argument("--socket", default=None,
                       help="compositor IPC socket path")
    status = sub.add_parser("status", help="read the compositor window list")
    status.add_argument("--socket", default=None,
                        help="compositor IPC socket path")
    args = parser.parse_args(argv)

    if args.command == "dpms":
        on = args.state in ("on", "1")
        answer = dpms(on, path=args.socket)
    else:
        answer = compositor_ipc.status(path=args.socket)

    if not isinstance(answer, dict) or not answer.get("ok"):
        sys.stderr.write("jawnos-compositor-ctl: %s\n" % (
            (answer or {}).get("error", "the compositor did not answer")))
        return 1
    return 0

"""``jawnos-compositor-ctl`` -- the small compositor control used by jawnos-idle
and jawnos-display.

The idle helper runs on Sway and on the JawnOS compositor. Where Sway uses
``swaymsg output '*' dpms``, the compositor answers its own IPC socket; this
module is the scriptable bridge for that one action (and output mode lists /
changes) so the idle and display policies stay plain command strings.
"""

import argparse
import json
import sys

from . import compositor_ipc


def dpms(on, path=None):
    """Turn the outputs on (True) or off (False) over the compositor socket."""
    return compositor_ipc.dpms(bool(on), path=path)


def outputs(path=None):
    """The compositor's output rows (name, box, mode, modes, scale)."""
    return compositor_ipc.outputs(path=path)


def output_mode(name, width, height, path=None):
    """Set one output's mode over the compositor socket."""
    return compositor_ipc.output_mode(name, width, height, path=path)


def output_scale(name, scale, path=None):
    """Set one output's scale factor over the compositor socket."""
    return compositor_ipc.output_scale(name, scale, path=path)


def output_transform(name, transform, path=None):
    """Rotate or flip one output over the compositor socket."""
    return compositor_ipc.output_transform(name, transform, path=path)


def output_enable(name, enabled, path=None):
    """Enable or disable one output over the compositor socket."""
    return compositor_ipc.output_enable(name, enabled, path=path)


def window_action(con_id, name, path=None):
    """Run one window action, including compositor minimize and restore."""
    try:
        cid = int(con_id)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad window"}
    if cid <= 0:
        return {"ok": False, "error": "bad window"}
    action = str(name or "").strip().lower()
    if action in ("minimize", "restore"):
        command = "minimize %d" % cid
        if action == "restore":
            command += " 0"
        res = compositor_ipc.request(command, path=path)
        if not res.get("ok"):
            return {"ok": False,
                    "error": res.get("error") or "could not reach the window"}
        if action == "restore":
            compositor_ipc.request("focus %d" % cid, path=path)
        return {"ok": True, "id": cid, "action": action}
    answer = compositor_ipc.action(cid, action, path=path)
    if answer.get("ok"):
        answer.setdefault("action", action)
    return answer


def parse_mode(text):
    """Parse a WxH mode string; returns (width, height) or None."""
    value = str(text or "").strip().lower()
    if "x" not in value:
        return None
    left, _, right = value.partition("x")
    try:
        width = int(left)
        height = int(right)
    except (TypeError, ValueError):
        return None
    if width < 1 or height < 1:
        return None
    return width, height


def parse_scale(text):
    """Parse a scale factor 0.5..4; returns a float or None."""
    try:
        value = float(str(text or "").strip())
    except (TypeError, ValueError):
        return None
    if not (value >= 0.5 and value <= 4.0):
        return None
    return value


def parse_transform(text):
    """Parse an output transform name; returns the canonical name or None."""
    value = str(text or "").strip().lower()
    if value in compositor_ipc.OUTPUT_TRANSFORMS:
        return value
    return None


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-compositor-ctl",
        description="Control the JawnOS compositor (display power).")
    sub = parser.add_subparsers(dest="command", required=True)
    power = sub.add_parser("dpms", help="turn the outputs on or off")
    power.add_argument("state", choices=("on", "off", "1", "0"))
    power.add_argument("--socket", default=None,
                       help="compositor IPC socket path")
    bg = sub.add_parser("background", help="set the compositor background")
    bg.add_argument("kind", choices=("plain", "colour", "color", "image"))
    bg.add_argument("value", help="#RRGGBB for plain/colour, or a PPM path for image")
    bg.add_argument("paint", nargs="?", default=None,
                    help="optional #RRGGBB behind an image")
    bg.add_argument("--socket", default=None,
                    help="compositor IPC socket path")
    status = sub.add_parser("status", help="read the compositor window list")
    status.add_argument("--socket", default=None,
                        help="compositor IPC socket path")
    outs = sub.add_parser("outputs", help="list outputs and their modes")
    outs.add_argument("--json", action="store_true",
                      help="print the output rows as a JSON array")
    outs.add_argument("--socket", default=None,
                      help="compositor IPC socket path")
    out = sub.add_parser("output", help="set one output's mode, scale, transform or enable state")
    out.add_argument("name", help="output name, e.g. HDMI-1")
    out.add_argument("setting", choices=("mode", "scale", "transform", "enable", "disable"))
    out.add_argument("value", nargs="?", help="mode as WxH, scale as a number or transform name, e.g. 1366x768, 1.5 or 90")
    out.add_argument("--socket", default=None,
                     help="compositor IPC socket path")
    win = sub.add_parser("window", help="run an action on one window")
    win.add_argument("id", help="native window id")
    win.add_argument("action", choices=("focus", "close", "fullscreen",
                                       "floating", "minimize", "restore"))
    win.add_argument("--socket", default=None,
                     help="compositor IPC socket path")
    desk = sub.add_parser("desk", help="switch to a JawnOS desk")
    desk.add_argument("desk", help="desk number")
    desk.add_argument("--socket", default=None,
                      help="compositor IPC socket path")
    cycle = sub.add_parser("cycle", help="cycle the focused window")
    cycle.add_argument("direction", nargs="?", default="1",
                       choices=("1", "-1"))
    cycle.add_argument("--socket", default=None,
                       help="compositor IPC socket path")
    snap = sub.add_parser("snapshot", help="capture one window as a PPM")
    snap.add_argument("id", help="native window id")
    snap.add_argument("path", help="destination PPM path")
    snap.add_argument("scale", nargs="?", type=int, default=1,
                      help="pixel scale 1..4 (default 1)")
    snap.add_argument("--socket", default=None,
                      help="compositor IPC socket path")
    shot = sub.add_parser("screenshot", help="capture one output as a PPM")
    shot.add_argument("path", help="destination PPM path")
    shot.add_argument("output", nargs="?", default=None,
                      help="output name (default the first output)")
    shot.add_argument("--socket", default=None,
                      help="compositor IPC socket path")
    pages = sub.add_parser("pages", help="list the reported page windows")
    pages.add_argument("--json", action="store_true",
                       help="print the page rows as a JSON array")
    pages.add_argument("--socket", default=None,
                       help="compositor IPC socket path")
    page = sub.add_parser("page", help="send a page window a control action")
    page.add_argument("id", help="page window id")
    page.add_argument("action", choices=("close", "minimize", "fullscreen"))
    page.add_argument("--socket", default=None,
                      help="compositor IPC socket path")
    args = parser.parse_args(argv)

    if args.command == "outputs":
        res = compositor_ipc.request("outputs", path=args.socket)
        if not res.get("ok"):
            sys.stderr.write("jawnos-compositor-ctl: %s\n" % (
                res.get("error") or "the compositor did not answer"))
            return 1
        rows = compositor_ipc.output_rows(res)
        if args.json:
            sys.stdout.write(json.dumps(rows) + "\n")
            return 0
        if not rows:
            sys.stderr.write("jawnos-compositor-ctl: no outputs reported\n")
            return 1
        for row in rows:
            sys.stdout.write("%s %s %dx%d scale %g transform %s\n" % (
                row["name"], row["mode"] or "-",
                row["width"], row["height"],
                row["scale"], row["transform"]))
        return 0

    if args.command == "pages":
        res = compositor_ipc.request("list", path=args.socket)
        if not res.get("ok"):
            sys.stderr.write("jawnos-compositor-ctl: %s\n" % (
                res.get("error") or "the compositor did not answer"))
            return 1
        rows = compositor_ipc.page_rows_from_response(res)
        if args.json:
            sys.stdout.write(json.dumps(rows) + "\n")
            return 0
        for row in rows:
            flags = []
            if row.get("focused"):
                flags.append("focused")
            if row.get("occluded"):
                flags.append("occluded")
            if not row.get("visible", True):
                flags.append("hidden")
            sys.stdout.write("%s %s %s %dx%d%s\n" % (
                row.get("id") or "-", row.get("app") or "-",
                row.get("name") or "-", row.get("width") or 0,
                row.get("height") or 0,
                (" " + " ".join(flags)) if flags else ""))
        return 0

    if args.command == "dpms":
        on = args.state in ("on", "1")
        answer = dpms(on, path=args.socket)
    elif args.command == "background":
        if args.kind == "image":
            answer = compositor_ipc.background_image(
                args.value, args.paint, path=args.socket)
        else:
            answer = compositor_ipc.background_colour(args.value,
                                                      path=args.socket)
    elif args.command == "output":
        if args.setting == "mode":
            parsed = parse_mode(args.value)
            if parsed is None:
                sys.stderr.write("jawnos-compositor-ctl: bad mode: %s\n"
                                 % args.value)
                return 2
            answer = output_mode(args.name, parsed[0], parsed[1],
                                 path=args.socket)
        elif args.setting == "scale":
            parsed = parse_scale(args.value)
            if parsed is None:
                sys.stderr.write("jawnos-compositor-ctl: bad scale: %s\n"
                                 % args.value)
                return 2
            answer = output_scale(args.name, parsed, path=args.socket)
        elif args.setting == "transform":
            parsed = parse_transform(args.value)
            if parsed is None:
                sys.stderr.write("jawnos-compositor-ctl: bad transform: %s\n"
                                 % args.value)
                return 2
            answer = output_transform(args.name, parsed,
                                      path=args.socket)
        else:
            answer = output_enable(args.name, args.setting == "enable",
                                   path=args.socket)
    elif args.command == "window":
        answer = window_action(args.id, args.action, path=args.socket)
    elif args.command == "desk":
        answer = compositor_ipc.switch_desk(args.desk, path=args.socket)
    elif args.command == "cycle":
        answer = compositor_ipc.cycle(int(args.direction), path=args.socket)
    elif args.command == "snapshot":
        answer = compositor_ipc.snapshot(args.id, args.path, scale=args.scale,
                                         ipc_path=args.socket)
    elif args.command == "screenshot":
        answer = compositor_ipc.screenshot(args.path, output=args.output,
                                           ipc_path=args.socket)
    elif args.command == "page":
        answer = compositor_ipc.page_action(args.id, args.action,
                                            path=args.socket)
    else:
        answer = compositor_ipc.status(path=args.socket)

    if not isinstance(answer, dict) or not answer.get("ok"):
        sys.stderr.write("jawnos-compositor-ctl: %s\n" % (
            (answer or {}).get("error", "the compositor did not answer")))
        return 1
    if args.command == "output":
        if args.setting == "mode":
            sys.stdout.write("%s %s\n" % (answer.get("name", args.name),
                                           answer.get("mode", args.value)))
        elif args.setting == "scale":
            sys.stdout.write("%s scale %g\n" % (
                answer.get("name", args.name),
                float(answer.get("scale", args.value))))
        elif args.setting == "transform":
            sys.stdout.write("%s transform %s\n" % (
                answer.get("name", args.name),
                answer.get("transform", args.value)))
        else:
            sys.stdout.write("%s %s\n" % (
                answer.get("name", args.name),
                "enabled" if answer.get("enabled") else "disabled"))
    elif args.command == "window":
        sys.stdout.write("%s %s\n" % (args.action,
                                       answer.get("id", args.id)))
    elif args.command == "desk":
        sys.stdout.write("desk %s\n" % answer.get("desk", args.desk))
    elif args.command == "cycle":
        sys.stdout.write("cycled %s\n" % args.direction)
    elif args.command == "page":
        sys.stdout.write("%s %s\n" % (args.action,
                                       answer.get("id", args.id)))
    elif args.command in ("snapshot", "screenshot", "status"):
        sys.stdout.write(json.dumps(answer) + "\n")
    return 0

#!/usr/bin/env python3
"""Measure the CPU and RSS of the native-overlay process set.

This is the read-only half of the native-overlay experiment in
docs/video-overlay-spike.md. It samples /proc for a set of process names and
prints one stable table (or JSON) that can be compared between the MSE path and
the native overlay path:

    python3 scripts/native_overlay_bench.py --label mse --seconds 20
    python3 scripts/native_overlay_bench.py --label native --seconds 20

It does not start, stop, signal or reconfigure anything. It only reads
/proc/<pid>/stat, /proc/<pid>/statm and /proc/<pid>/cmdline, so it is safe to
run beside a live Music window or a running spike.

CPU is reported as a percentage of one core, so a multi-threaded decoder can
print above 100%. RSS comes from statm's resident pages, which includes shared
pages; it is a comparable number between two runs, not a private-memory
accounting.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from datetime import datetime
from typing import Any, Dict, List, Optional, Sequence, Tuple


DEFAULT_PATTERNS = [
    "jawnos-desktop",
    "QtWebEngineProcess",
    "jawn-video",
    "jawn-audio",
    "ffmpeg",
    "video_overlay_spike",
    "Xorg",
]


# --------------------------------------------------------------------------
# Pure helpers (kept importable without /proc so a test can exercise them)
# --------------------------------------------------------------------------

def parse_stat(text: str) -> Dict[str, Any]:
    """Parse one /proc/<pid>/stat line.

    The command name is inside parentheses and may itself contain spaces or
    parentheses, so the split happens at the last ')' rather than on
    whitespace. Field numbers follow proc(5): state is 3, utime 14, stime 15
    and starttime 22.
    """
    text = text.strip()
    open_paren = text.find("(")
    close_paren = text.rfind(")")
    if open_paren < 0 or close_paren < open_paren:
        raise ValueError("stat has no command name")
    try:
        pid = int(text[:open_paren].strip())
    except ValueError as error:
        raise ValueError("stat has no pid") from error
    rest = text[close_paren + 1:].split()
    if len(rest) < 20:
        raise ValueError("stat is too short")
    try:
        return {
            "pid": pid,
            "comm": text[open_paren + 1:close_paren],
            "state": rest[0],
            "utime": int(rest[11]),
            "stime": int(rest[12]),
            "starttime": int(rest[19]),
        }
    except ValueError as error:
        raise ValueError("stat has a non-numeric field") from error


def parse_statm(text: str) -> Dict[str, int]:
    """Parse /proc/<pid>/statm. The second number is resident pages."""
    parts = text.split()
    if len(parts) < 2:
        raise ValueError("statm is too short")
    try:
        return {
            "size_pages": int(parts[0]),
            "resident_pages": int(parts[1]),
        }
    except ValueError as error:
        raise ValueError("statm has a non-numeric field") from error


def cpu_percent(ticks: int, seconds: float, hz: int) -> float:
    """100 * CPU-seconds / wall-seconds; ticks are USER_HZ clock ticks."""
    if seconds <= 0 or hz <= 0:
        return 0.0
    return 100.0 * float(ticks) / float(hz) / float(seconds)


def rss_mb(pages: int, page_size: int) -> float:
    """Resident pages -> MiB."""
    if page_size <= 0:
        return 0.0
    return float(pages) * float(page_size) / (1024.0 * 1024.0)


def short_command(cmdline: str, limit: int = 80) -> str:
    """One line for the table; the JSON keeps the same shortened string."""
    command = " ".join(cmdline.replace("\0", " ").split())
    if limit > 3 and len(command) > limit:
        return command[:limit - 3] + "..."
    return command


def process_matches(patterns: Sequence[str], comm: str, argv: Sequence[str],
                    exe: str = "") -> bool:
    """Match a command name, not arbitrary text in its arguments.

    `comm` is the kernel's name (often truncated to 15 characters), `exe` is
    the /proc/<pid>/exe target, and argv[0] is the executable. A long name such
    as QtWebEngineProcess becomes "QtWebEngineProc" in comm; the executable
    symlink is the reliable full name, and a pattern that starts with a
    15-character comm is accepted as the kernel's own truncation. Matching
    basenames keeps a shell command line that merely mentions "jawn-video" out
    of the sample. A trailing ".py" is dropped so a --pattern can name the
    script directly.
    """
    if exe.endswith(" (deleted)"):
        exe = exe[:-len(" (deleted)")]
    names = {comm.lower()}
    if exe:
        base = os.path.basename(exe)
        if base:
            names.add(base.lower())
            if base.lower().endswith(".py"):
                names.add(base[:-3].lower())
    for argument in argv:
        base = os.path.basename(argument)
        if not base:
            continue
        names.add(base.lower())
        if base.lower().endswith(".py"):
            names.add(base[:-3].lower())
    wanted = {pattern.lower() for pattern in patterns if pattern}
    if names & wanted:
        return True
    # The kernel truncates comm to 15 bytes. Only trust a prefix when comm is
    # actually at the truncation limit, so a short name cannot overmatch.
    comm_name = comm.lower()
    if len(comm_name) == 15:
        for pattern in wanted:
            if len(pattern) > len(comm_name) and pattern.startswith(comm_name):
                return True
    return False


def format_table(payload: Dict[str, Any]) -> str:
    """Render the stable table from the same payload --json prints."""
    rows = payload.get("rows") or []
    total = payload.get("total") or {}
    loadavg = payload.get("loadavg") or []
    load_text = " ".join("%.2f" % value for value in loadavg) if loadavg else "n/a"
    lines = [
        "# native_overlay_bench label=%s seconds=%.1f interval=%.2f samples=%d"
        % (
            payload.get("label", ""),
            float(payload.get("seconds") or 0.0),
            float(payload.get("interval") or 0.0),
            int(payload.get("samples") or 0),
        ),
        "# nproc=%d loadavg=%s"
        % (int(payload.get("nproc") or 0), load_text),
        "%7s  %-24s %8s %9s  %s"
        % ("PID", "PROCESS", "CPU%", "RSS_MB", "COMMAND"),
    ]
    for row in rows:
        lines.append(
            "%7d  %-24.24s %8.1f %9.1f  %s"
            % (
                int(row.get("pid") or 0),
                str(row.get("process") or ""),
                float(row.get("cpu_percent") or 0.0),
                float(row.get("rss_mb") or 0.0),
                str(row.get("command") or ""),
            )
        )
    lines.append(
        "%7s  %-24s %8.1f %9.1f  %s"
        % (
            "TOTAL",
            "",
            float(total.get("cpu_percent") or 0.0),
            float(total.get("rss_mb") or 0.0),
            "%d process%s" % (
                int(total.get("processes") or 0),
                "" if int(total.get("processes") or 0) == 1 else "es",
            ),
        )
    )
    for item in payload.get("skipped") or []:
        lines.append("# skipped: %s: %s" % (_subject(item), item.get("reason", "")))
    for item in payload.get("errors") or []:
        lines.append("# error: %s: %s" % (_subject(item), item.get("reason", "")))
    return "\n".join(lines)


def _subject(item: Dict[str, Any]) -> str:
    pid = item.get("pid")
    process = item.get("process") or ""
    if pid is None:
        return "system"
    label = "pid %s" % pid
    if process:
        label += " (%s)" % process
    return label


# --------------------------------------------------------------------------
# Read-only /proc sampling
# --------------------------------------------------------------------------

class ProcUnavailable(RuntimeError):
    """Raised when /proc itself cannot be listed."""


def read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        return handle.read()


def read_cmdline(path: str) -> List[str]:
    with open(path, "rb") as handle:
        raw = handle.read(65536)
    return [
        part.decode("utf-8", "replace") for part in raw.split(b"\0") if part
    ]


def read_exe(path: str) -> str:
    """The executable behind /proc/<pid>/exe, or "" when it is not readable."""
    try:
        return os.readlink(path)
    except OSError:
        return ""


def scan_processes(proc_root: str, patterns: Sequence[str]) -> Tuple[Dict[int, Dict[str, Any]], List[Dict[str, Any]]]:
    """One snapshot of every matching process. Never signals or opens for write."""
    try:
        entries = os.listdir(proc_root)
    except OSError as error:
        raise ProcUnavailable("%s is not readable: %s" % (proc_root, error)) from error

    snapshot: Dict[int, Dict[str, Any]] = {}
    errors: List[Dict[str, Any]] = []
    for name in entries:
        if not name.isdigit():
            continue
        pid = int(name)
        if pid == os.getpid():
            continue  # never measure the bench itself
        base = os.path.join(proc_root, name)
        try:
            stat = parse_stat(read_text(os.path.join(base, "stat")))
        except FileNotFoundError:
            continue  # the process vanished between listdir and open
        except PermissionError as error:
            errors.append({"pid": pid, "process": "", "reason": "stat: %s" % error})
            continue
        except (OSError, ValueError) as error:
            errors.append({"pid": pid, "process": "", "reason": "stat: %s" % error})
            continue

        try:
            argv = read_cmdline(os.path.join(base, "cmdline"))
        except (OSError, UnicodeError):
            argv = []  # a kernel thread has no cmdline; still match on comm
        exe = read_exe(os.path.join(base, "exe"))
        if not process_matches(patterns, stat["comm"], argv, exe):
            continue

        try:
            statm = parse_statm(read_text(os.path.join(base, "statm")))
            resident_pages = statm["resident_pages"]
        except FileNotFoundError:
            continue  # vanished between stat and statm
        except PermissionError as error:
            resident_pages = 0
            errors.append({
                "pid": pid,
                "process": stat["comm"],
                "reason": "statm: %s" % error,
            })
        except (OSError, ValueError) as error:
            resident_pages = 0
            errors.append({
                "pid": pid,
                "process": stat["comm"],
                "reason": "statm: %s" % error,
            })

        snapshot[pid] = {
            "pid": pid,
            "comm": stat["comm"],
            "command": short_command(" ".join(argv)) or stat["comm"],
            "ticks": stat["utime"] + stat["stime"],
            "starttime": stat["starttime"],
            "resident_pages": resident_pages,
        }
    return snapshot, errors


def run_benchmark(
    patterns: Sequence[str],
    seconds: float,
    interval: float,
    label: str,
    proc_root: str = "/proc",
) -> Dict[str, Any]:
    """Sample for `seconds`, then return the table/JSON payload."""
    try:
        hz = int(os.sysconf("SC_CLK_TCK"))
    except (OSError, ValueError):
        hz = 100
    try:
        page_size = int(os.sysconf("SC_PAGE_SIZE"))
    except (OSError, ValueError):
        page_size = 4096
    try:
        nproc = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        nproc = os.cpu_count() or 0
    try:
        loadavg = [float(value) for value in os.getloadavg()]
    except OSError:
        loadavg = []

    payload: Dict[str, Any] = {
        "tool": "native_overlay_bench",
        "label": label,
        "started_at": datetime.now().astimezone().isoformat(timespec="seconds"),
        "seconds": float(seconds),
        "interval": float(interval),
        "samples": 0,
        "nproc": nproc,
        "loadavg": loadavg,
        "patterns": list(patterns),
        "rows": [],
        "total": {"processes": 0, "cpu_percent": 0.0, "rss_mb": 0.0},
        "skipped": [],
        "errors": [],
    }

    try:
        snapshot, scan_errors = scan_processes(proc_root, patterns)
    except ProcUnavailable as error:
        payload["errors"].append({"pid": None, "process": "", "reason": str(error)})
        return payload

    errors: Dict[Tuple[Optional[int], str], Dict[str, Any]] = {}

    def remember(items: Sequence[Dict[str, Any]]) -> None:
        for item in items:
            errors[(item.get("pid"), item.get("reason", ""))] = item

    remember(scan_errors)
    states: Dict[int, Dict[str, Any]] = {}
    for pid, info in snapshot.items():
        states[pid] = {
            "process": info["comm"],
            "command": info["command"],
            "starttime": info["starttime"],
            "last_ticks": info["ticks"],
            "ticks_accum": 0,
            "elapsed_accum": 0.0,
            "resident_pages": info["resident_pages"],
        }

    last_time = time.monotonic()
    deadline = last_time + float(seconds)
    while True:
        now = time.monotonic()
        if now >= deadline:
            break
        time.sleep(min(float(interval), deadline - now))
        now = time.monotonic()
        elapsed = now - last_time
        if elapsed <= 0:
            elapsed = 1e-9

        try:
            snapshot, scan_errors = scan_processes(proc_root, patterns)
        except ProcUnavailable as error:
            errors[(None, str(error))] = {
                "pid": None,
                "process": "",
                "reason": str(error),
            }
            break
        remember(scan_errors)
        payload["samples"] += 1
        for pid in list(states):
            if pid not in snapshot:
                payload["skipped"].append({
                    "pid": pid,
                    "process": states[pid]["process"],
                    "reason": "vanished before the sample ended",
                })
                del states[pid]

        for pid, info in snapshot.items():
            if pid not in states:
                states[pid] = {
                    "process": info["comm"],
                    "command": info["command"],
                    "starttime": info["starttime"],
                    "last_ticks": info["ticks"],
                    "ticks_accum": 0,
                    "elapsed_accum": 0.0,
                    "resident_pages": info["resident_pages"],
                }
                continue
            state = states[pid]
            if state["starttime"] != info["starttime"]:
                payload["skipped"].append({
                    "pid": pid,
                    "process": state["process"],
                    "reason": "pid was reused before the sample ended",
                })
                state.update({
                    "process": info["comm"],
                    "command": info["command"],
                    "starttime": info["starttime"],
                    "last_ticks": info["ticks"],
                    "ticks_accum": 0,
                    "elapsed_accum": 0.0,
                    "resident_pages": info["resident_pages"],
                })
                continue
            delta = info["ticks"] - state["last_ticks"]
            if delta < 0:  # counters should only grow; be defensive
                delta = 0
            state["ticks_accum"] += delta
            state["elapsed_accum"] += elapsed
            state["last_ticks"] = info["ticks"]
            state["process"] = info["comm"]
            state["command"] = info["command"]
            state["resident_pages"] = info["resident_pages"]
        last_time = now

    rows = []
    for pid, state in states.items():
        rows.append({
            "pid": pid,
            "process": state["process"],
            "command": state["command"],
            "cpu_percent": round(
                cpu_percent(state["ticks_accum"], state["elapsed_accum"], hz), 1
            ),
            "rss_mb": round(rss_mb(state["resident_pages"], page_size), 1),
            "starttime": state["starttime"],
        })
    rows.sort(key=lambda row: (-row["cpu_percent"], row["pid"]))

    payload["rows"] = rows
    payload["total"] = {
        "processes": len(rows),
        "cpu_percent": round(sum(row["cpu_percent"] for row in rows), 1),
        "rss_mb": round(sum(row["rss_mb"] for row in rows), 1),
    }
    payload["errors"] = sorted(
        errors.values(),
        key=lambda item: (item.get("pid") is not None, item.get("pid") or 0,
                          item.get("reason", "")),
    )
    return payload


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="native_overlay_bench.py",
        description=(
            "Read-only CPU/RSS sample of the native-overlay process set. "
            "Reads /proc only; never starts, stops or signals a process."
        ),
        epilog=(
            "Example A/B: run the MSE path for the sample window, then\n"
            "  python3 scripts/native_overlay_bench.py --label mse --seconds 20\n"
            "and repeat with the native overlay running and --label native.\n"
            "Patterns are literal, case-insensitive process names: a match is\n"
            "comm (including the kernel's 15-character truncation), /proc/<pid>/exe,\n"
            "an executable basename, or a script basename without .py."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--label",
        default="sample",
        help="name printed in the header (for example mse or native)",
    )
    parser.add_argument(
        "--seconds",
        type=float,
        default=10.0,
        metavar="N",
        help="sample window in seconds (default: 10)",
    )
    parser.add_argument(
        "--interval",
        type=float,
        default=1.0,
        metavar="N",
        help="seconds between samples (default: 1)",
    )
    parser.add_argument(
        "--pattern",
        action="append",
        metavar="TEXT",
        help=(
            "process name to include (comm, /proc/<pid>/exe, executable "
            "basename, or a script basename without .py); repeatable and "
            "replaces the default set (%s)"
            % ", ".join(DEFAULT_PATTERNS)
        ),
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="print the same data as one JSON object instead of the table",
    )
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.seconds <= 0:
        parser.error("--seconds must be greater than zero")
    if args.interval <= 0:
        parser.error("--interval must be greater than zero")
    patterns = args.pattern if args.pattern else list(DEFAULT_PATTERNS)
    if not any(pattern for pattern in patterns):
        parser.error("--pattern needs a non-empty string")

    payload = run_benchmark(
        patterns=patterns,
        seconds=args.seconds,
        interval=args.interval,
        label=args.label,
    )
    if args.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        print(format_table(payload))

    # A missing /proc is the only system-level failure; per-pid errors are
    # reported in the table and JSON but do not make the run itself fail.
    return 1 if any(item.get("pid") is None for item in payload["errors"]) else 0


if __name__ == "__main__":
    sys.exit(main())

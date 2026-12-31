"""Read-only jawnql client for the desktop and repo Python readers.

JawnOS desktop Python used to open local SQLite files directly with
``sqlite3.connect(..., mode=ro)`` (Chromium/WebKit storage and cookie files).
Slice 9 routes those readers through this one module:

* a jawnql query command wins when one is configured (``JAWNQL_QUERY_CMD``),
  speaking the existing one-JSON-line row-export wire: send ``{"sql": ...}``
  and read ``{"columns": [...], "rows": [[[type, value], ...], ...]}`` (plain
  values are accepted too) or ``{"pending": 1, ...}`` / ``{"error": ...}``;
* otherwise the SQLite read-only fallback (``mode=ro`` URI plus
  ``PRAGMA query_only``) answers, so the SQLite default keeps working until the
  engine row-returning query command lands (docs/jawnql.md, slice 9).

Writes are refused for the read-only client. Build-time fixture builders (the
gallery seed scripts) use :func:`connect_write`, the single place that still
holds the SQLite write connection.

Run as a small CLI (sqlite3-compatible pipe-separated rows):

    python3 desktop/jawnos_desktop/jawnql_client.py --db PATH [--json] SQL
"""
from __future__ import annotations

import json
import os
import shlex
import sqlite3
import subprocess
import sys
import urllib.parse

__all__ = [
    "ReadError",
    "ReadOnlyConnection",
    "ReadOnlyCursor",
    "Row",
    "connect",
    "connect_write",
    "query",
    "readonly_connect",
    "main",
]

# sqlite3.Row for the build-time fixture writers (kept behind this module so
# no other Python file imports sqlite3 directly).
Row = sqlite3.Row

_READ_HEADS = frozenset(("select", "with", "explain", "values", "pragma"))


class ReadError(Exception):
    """Any read-only client failure (refused SQL, backend error, I/O)."""


def _strip_leading(sql):
    text = "" if sql is None else str(sql)
    while True:
        stripped = text.lstrip()
        if stripped.startswith("--"):
            nl = stripped.find("\n")
            stripped = "" if nl < 0 else stripped[nl + 1:]
        elif stripped.startswith("/*"):
            end = stripped.find("*/")
            stripped = "" if end < 0 else stripped[end + 2:]
        else:
            text = stripped
            break
        text = stripped
    return text


def _scan_outside_quotes(sql):
    out = []
    i = 0
    n = len(sql)
    while i < n:
        ch = sql[i]
        if ch in ("'", '"', "`"):
            quote = ch
            i += 1
            while i < n:
                if sql[i] == quote:
                    if i + 1 < n and sql[i + 1] == quote:
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            out.append(" ")
            continue
        if ch == "[":
            end = sql.find("]", i + 1)
            i = n if end < 0 else end + 1
            out.append(" ")
            continue
        if ch == "-" and i + 1 < n and sql[i + 1] == "-":
            nl = sql.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
            continue
        if ch == "/" and i + 1 < n and sql[i + 1] == "*":
            end = sql.find("*/", i + 2)
            i = n if end < 0 else end + 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def readonly_statement(sql):
    """Return the statement when it is a single read statement, else raise."""
    text = _strip_leading(sql)
    if not text:
        raise ReadError("empty statement")
    scan = _scan_outside_quotes(text)
    if ";" in scan.strip().rstrip(";"):
        raise ReadError("only one statement is allowed")
    scan = scan.strip().rstrip(";").strip()
    head = ""
    for ch in scan:
        if ch.isalpha() or ch == "_":
            head += ch
        else:
            break
    head = head.lower()
    if head not in _READ_HEADS:
        raise ReadError("only a read statement is allowed")
    if head == "pragma" and "=" in scan:
        raise ReadError("a writing pragma is not allowed")
    return text


def _jawnql_words(cmd):
    if cmd is None:
        cmd = os.environ.get("JAWNQL_QUERY_CMD")
    if not cmd:
        return None
    if isinstance(cmd, (list, tuple)):
        words = [str(w) for w in cmd]
    else:
        words = shlex.split(str(cmd))
    return words or None


def _unwrap_cell(cell):
    if isinstance(cell, (list, tuple)) and len(cell) == 2 and not isinstance(cell[0], (list, tuple, dict)):
        kind, value = cell
        if isinstance(kind, str) and kind.lower() == "null":
            return None
        return value
    if isinstance(cell, (list, tuple, dict)):
        return json.dumps(cell, sort_keys=True, separators=(",", ":"))
    return cell


def _jawnql_query(path, sql, words, timeout=10.0):
    """Run the configured jawnql query command; None means fall back."""
    if not words:
        return None
    argv = list(words) + ["--db", str(path), "--json"]
    payload = json.dumps({"sql": sql}) + "\n"
    try:
        proc = subprocess.run(
            argv, input=payload, capture_output=True, text=True, timeout=timeout
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    body = (proc.stdout or "").strip()
    if not body:
        return None
    try:
        doc = json.loads(body)
    except ValueError:
        return None
    if not isinstance(doc, dict):
        return None
    if doc.get("pending") or doc.get("error") is not None:
        return None
    rows = doc.get("rows")
    if not isinstance(rows, list):
        return None
    columns = doc.get("columns") if isinstance(doc.get("columns"), list) else []
    out = []
    for row in rows:
        cells = row if isinstance(row, list) else [row]
        out.append(tuple(_unwrap_cell(c) for c in cells))
    return columns, out


class ReadOnlyCursor:
    """The small cursor surface the desktop readers use."""

    def __init__(self, columns, rows, description=None):
        self._columns = list(columns or [])
        self._rows = list(rows or [])
        self._pos = 0
        self.description = description
        self.rowcount = len(self._rows)

    def fetchone(self):
        if self._pos >= len(self._rows):
            return None
        row = self._rows[self._pos]
        self._pos += 1
        return row

    def fetchall(self):
        rows = self._rows[self._pos:]
        self._pos = len(self._rows)
        return rows

    def __iter__(self):
        while True:
            row = self.fetchone()
            if row is None:
                return
            yield row

    def close(self):
        self._rows = []
        self._pos = 0

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()
        return False


class ReadOnlyConnection:
    """A read-only connection over jawnql-first, SQLite-ro fallback."""

    def __init__(self, path, backend="auto", jawnql_cmd=None, timeout=10.0):
        self.path = str(path)
        self.backend = (backend or "auto").lower()
        if self.backend not in ("auto", "jawnql", "sqlite"):
            raise ReadError("unknown backend %r" % (backend,))
        self.jawnql_words = _jawnql_words(jawnql_cmd)
        self.timeout = timeout
        self._sqlite = None
        self._sqlite_ok = False
        self.last_backend = None

    def _sqlite_connection(self):
        if self._sqlite is None and not self._sqlite_ok:
            quoted = urllib.parse.quote(self.path)
            try:
                con = sqlite3.connect("file:%s?mode=ro" % quoted, uri=True, timeout=3)
                con.execute("PRAGMA query_only=1")
            except sqlite3.Error as exc:
                raise ReadError(str(exc)) from exc
            self._sqlite = con
            self._sqlite_ok = True
        return self._sqlite

    def execute(self, sql, params=()):
        statement = readonly_statement(sql)
        params = tuple(params or ())
        if self.backend in ("auto", "jawnql") and not params:
            got = _jawnql_query(self.path, statement, self.jawnql_words, self.timeout)
            if got is not None:
                self.last_backend = "jawnql"
                columns, rows = got
                return ReadOnlyCursor(columns, rows)
            if self.backend == "jawnql":
                raise ReadError("jawnql query command unavailable or pending for %s" % self.path)
        if self.backend == "jawnql":
            raise ReadError("jawnql query command is required for backend=jawnql")
        con = self._sqlite_connection()
        try:
            cur = con.execute(statement, params)
            rows = cur.fetchall()
            columns = [d[0] for d in (cur.description or [])]
            self.last_backend = "sqlite"
            return ReadOnlyCursor(columns, rows, description=cur.description)
        except sqlite3.Error as exc:
            raise ReadError(str(exc)) from exc

    def close(self):
        if self._sqlite is not None:
            try:
                self._sqlite.close()
            except sqlite3.Error:
                pass
            self._sqlite = None
            self._sqlite_ok = False

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()
        return False


def readonly_connect(path, backend="auto", jawnql_cmd=None, timeout=10.0):
    """Read-only connection for local storage/cookie/database files."""
    return ReadOnlyConnection(path, backend=backend, jawnql_cmd=jawnql_cmd, timeout=timeout)


# Short alias used by readers ported from sqlite3.connect.
connect = readonly_connect


def connect_write(path):
    """Build-time fixture writer (gallery seed scripts only; never house reads)."""
    return sqlite3.connect(str(path))


def query(path, sql, params=(), backend="auto", jawnql_cmd=None):
    """Run one read statement and return (columns, rows)."""
    with readonly_connect(path, backend=backend, jawnql_cmd=jawnql_cmd) as con:
        cur = con.execute(sql, params)
        columns = list(getattr(cur, "_columns", []) or [])
        rows = cur.fetchall()
    return columns, rows


def _format_value(value):
    if value is None:
        return ""
    if isinstance(value, bytes):
        try:
            return value.decode("utf-8")
        except UnicodeDecodeError:
            return value.hex()
    return str(value)


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    opts = {"db": os.environ.get("JAWNOS_DB") or "database/jawnos.db",
            "backend": "auto", "jawnql_cmd": None, "json": False,
            "header": False, "separator": "|"}
    words = []
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--db" and i + 1 < len(args):
            opts["db"] = args[i + 1]; i += 2
        elif arg.startswith("--db="):
            opts["db"] = arg.split("=", 1)[1]; i += 1
        elif arg == "--backend" and i + 1 < len(args):
            opts["backend"] = args[i + 1]; i += 2
        elif arg.startswith("--backend="):
            opts["backend"] = arg.split("=", 1)[1]; i += 1
        elif arg == "--jawnql-cmd" and i + 1 < len(args):
            opts["jawnql_cmd"] = args[i + 1]; i += 2
        elif arg == "--json":
            opts["json"] = True; i += 1
        elif arg == "--header":
            opts["header"] = True; i += 1
        elif arg == "--separator" and i + 1 < len(args):
            opts["separator"] = args[i + 1]; i += 2
        elif arg in ("-h", "--help"):
            sys.stdout.write(__doc__)
            return 0
        else:
            words.append(arg); i += 1
    sql = " ".join(words).strip()
    if not sql:
        sql = sys.stdin.read()
    if not os.path.isfile(opts["db"]):
        sys.stderr.write("jawnql_client.py: no readable database: %s\n" % opts["db"])
        return 1
    try:
        with readonly_connect(opts["db"], backend=opts["backend"],
                              jawnql_cmd=opts["jawnql_cmd"]) as con:
            cur = con.execute(sql)
            columns = list(getattr(cur, "_columns", []) or [])
            rows = cur.fetchall()
            used = con.last_backend
    except ReadError as exc:
        sys.stderr.write("jawnql_client.py: %s\n" % exc)
        return 1
    if opts["json"]:
        print(json.dumps({"backend": used, "columns": columns, "rows": rows},
                         separators=(",", ":")))
        return 0
    if opts["header"]:
        print(opts["separator"].join(str(c) for c in columns))
    for row in rows:
        print(opts["separator"].join(_format_value(v) for v in row))
    return 0


if __name__ == "__main__":
    sys.exit(main())

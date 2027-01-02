#!/usr/bin/env python3
"""Live tinyasr transcript of a call or a desktop capture.

Reads raw mono PCM16 from a FIFO (a screened call's --tee) or stdin (a desktop
capture), pipes it to `tinyasr-run --stream` and turns the session's commit /
partial / eou events into the line protocol the gateway and the desktop
listener already read:

    {"event": "ready", "engine": "tinyasr", "lang": "en"}
    {"event": "partial", "text": "may i"}
    {"event": "line", "text": "may i ask whose calling", "ms": 2400}
    {"event": "error", "message": "..."}

The caller resolves the installed pack and helper paths and passes them in;
this script only runs the engine and maps events. A commit word joins the line
with tinyasr's rule (join=true attaches without a space), a partial shows the
committed line plus the open words, and an end-of-turn with p > 0.5 closes the
line. A turn longer than 15 s closes on its own so a line never grows without
bound, and the partial text is capped. It is stdlib only, like whisper_stream.py.
"""
import argparse
import json
import os
import subprocess
import sys
import threading
import time

STOCK = {
    "thank you", "thanks", "thank you very much", "thanks for watching",
    "you", "yeah", "yep", "okay", "ok", "hmm",
}


def emit(obj):
    if isinstance(obj, dict):
        text = obj.get("text")
        if isinstance(text, str) and len(text) > 2000:
            obj = dict(obj)
            obj["text"] = text[-2000:]
    line = json.dumps(obj, ensure_ascii=False)
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def join_words(words, base=""):
    text = base
    for word in words or []:
        if not isinstance(word, dict):
            continue
        part = str(word.get("text") or "")
        if not part:
            continue
        if word.get("join") or not text:
            text += part
        else:
            text += " " + part
    return text


def clean(text):
    return " ".join(str(text or "").replace("\r", " ").replace("\n", " ").split())


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    parser = argparse.ArgumentParser(description="Live tinyasr transcript")
    parser.add_argument("--bin", required=True, help="the tinyasr-run binary")
    parser.add_argument("--model", required=True, help="the language pack (.tzf)")
    parser.add_argument("--vad", required=True, help="silero_vad.onnx")
    parser.add_argument("--para", default="", help="tinypar.tpar")
    parser.add_argument("--lang", default="en", help="a tinyasr code, or auto with --lid")
    parser.add_argument("--lid", default="", help="tinylid.bin for auto language")
    parser.add_argument("--candidates", default="", help="comma-separated auto candidates")
    parser.add_argument("--context", default="", help="names or phrases to expect")
    parser.add_argument("--threads", type=int, default=2)
    parser.add_argument("--rate", type=int, default=8000, help="input PCM rate")
    parser.add_argument("--fifo", default="", help="read the call's --tee FIFO")
    parser.add_argument("--pcm-stdin", action="store_true", help="read raw PCM from stdin")
    args = parser.parse_args()
    if not os.access(args.bin, os.X_OK):
        emit({"event": "error", "message": "tinyasr-run is not installed"})
        return 2
    if args.rate not in (8000, 16000):
        emit({"event": "error", "message": "rate must be 8000 or 16000"})
        return 2
    cmd = [args.bin, "--stream", "--model", args.model, "--vad", args.vad,
           "--lang", args.lang, "--threads", str(args.threads),
           "--rate", str(args.rate), "--stdin"]
    if args.para:
        cmd += ["--para", args.para]
    if args.context:
        cmd += ["--context", args.context]
    if args.lang == "auto":
        if not (args.lid and args.candidates):
            emit({"event": "error", "message": "auto language needs tinylid and candidates"})
            return 2
        cmd += ["--lid", args.lid, "--candidates", args.candidates]
    try:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, bufsize=0)
    except OSError as exc:
        emit({"event": "error", "message": "could not start tinyasr-run: %s" % exc})
        return 2
    emit({"event": "ready", "engine": "tinyasr", "lang": args.lang})
    lock = threading.Lock()
    state = {"words": [], "text": "", "started": None, "since": None,
             "last_partial": "", "closed": False, "stderr": ""}

    def emit_line(why=""):
        text = clean(state["text"])
        state["words"] = []
        state["text"] = ""
        state["started"] = None
        state["last_partial"] = ""
        if not text or text.lower().strip(" .!?") in STOCK:
            emit({"event": "partial", "text": ""})
            return
        t0 = state.get("since") or time.time()
        ms = int(max(0.0, (time.time() - t0) * 1000))
        state["since"] = None
        emit({"event": "line", "text": text, "ms": ms, "why": why})

    def handle(ev):
        kind = ev.get("type")
        if kind == "commit":
            if state["started"] is None:
                state["started"] = time.time()
                state["since"] = state["started"]
            words = ev.get("words") or []
            if isinstance(words, list):
                state["words"].extend(words)
                if len(state["words"]) > 500:
                    state["words"] = state["words"][-500:]
                state["text"] = join_words(state["words"])
        elif kind == "replace":
            words = ev.get("words") or []
            if isinstance(words, list):
                state["words"] = list(words[-500:])
                state["text"] = join_words(state["words"])
        elif kind == "partial":
            base = clean(state["text"])
            open_words = list(ev.get("open") or []) + list(ev.get("tail") or [])
            text = clean(join_words(open_words, base))
            if len(text) > 2000:
                text = text[-2000:]
            if text and text != state["last_partial"]:
                state["last_partial"] = text
                emit({"event": "partial", "text": text})
        elif kind == "eou":
            try:
                p = float(ev.get("p", 0) or 0)
            except (TypeError, ValueError):
                p = 0.0
            if p > 0.5:
                emit_line("eou")

    def reader():
        try:
            for raw in proc.stdout:
                line = raw.decode("utf-8", "replace").strip()
                if not line or not line.startswith("{"):
                    continue
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if isinstance(ev, dict):
                    with lock:
                        handle(ev)
        except Exception:
            pass
        finally:
            with lock:
                if not state["closed"]:
                    state["closed"] = True
                    if state["text"]:
                        emit_line("finish")

    def errreader():
        tail = b""
        try:
            while True:
                data = proc.stderr.read(4096)
                if not data:
                    break
                tail = (tail + data)[-2000:]
            state["stderr"] = tail.decode("utf-8", "replace")[-500:]
        except Exception:
            pass

    th = threading.Thread(target=reader, daemon=True)
    th.start()
    threading.Thread(target=errreader, daemon=True).start()
    try:
        src = open(args.fifo, "rb") if args.fifo else sys.stdin.buffer
    except OSError as exc:
        emit({"event": "error", "message": "could not read the audio source: %s" % exc})
        try:
            proc.kill()
        except Exception:
            pass
        return 2
    chunk = max(320, int(args.rate * 0.1) * 2)
    try:
        while True:
            data = src.read(chunk)
            if not data:
                break
            try:
                proc.stdin.write(data)
                proc.stdin.flush()
            except (BrokenPipeError, OSError, ValueError):
                break
            with lock:
                if (state["started"] is not None and state["text"]
                        and time.time() - state["started"] > 15.0):
                    emit_line("length")
    finally:
        try:
            src.close()
        except Exception:
            pass
        try:
            proc.stdin.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=5)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
            try:
                proc.wait(timeout=2)
            except Exception:
                pass
        try:
            th.join(timeout=5)
        except Exception:
            pass
        with lock:
            if not state["closed"]:
                state["closed"] = True
                if state["text"]:
                    emit_line("finish")
    if proc.returncode not in (0, None) and state["stderr"].strip():
        emit({"event": "error", "message": "tinyasr stream stopped: " + state["stderr"].strip()})
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

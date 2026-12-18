#!/usr/bin/env python3
"""whisper.cpp's command line and warm server, over the pywhispercpp wheel.

The pip wheel ships libwhisper but not the whisper-cli or whisper-server
programs. This file is both, so scripts/jawnos_deps.pl can install the engine
from a wheel with no cmake and no sudo:

    whisper_tool.py cli    -m MODEL -f FILE [-l LANG] [--output-txt] [-ovtt -of BASE]
    whisper_tool.py server -m MODEL [--host H] [--port N]

`cli` prints the transcript on stdout and takes the flags JawnOS already used
(-m, -f/--file - for stdin, -l, --output-txt). It also accepts the native
whisper.cpp decode flags: --prompt/--carry-initial-prompt, -mc/--max-context,
-bs/--beam-size, -ml/--max-len, -sow/--split-on-word, -sns/--suppress-nst,
--vad, and -vm/--vad-model. -ovtt writes a WebVTT sidecar to BASE.vtt, with the
segment times pywhispercpp reports, and -pp prints `progress = N%` on stderr.
`server` speaks the whisper.cpp HTTP shape on /inference: a multipart `file`,
an optional `language` and `response_format`, and {"text": ...} back. ffmpeg
decodes and resamples to the 16 kHz the model wants, so any container a call or
a microphone produces works.
"""

import argparse
import json
import os
import subprocess
import sys
import threading
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RATE = 16000


def installed_root():
    return os.environ.get("JAWNOS_WHISPER_DIR") or os.path.join(
        os.path.expanduser("~"), ".local/share/jawnos/whisper")


def models_dir():
    return os.environ.get("JAWNOS_WHISPER_MODELS") or os.path.join(installed_root(), "models")


def resolve_model(arg):
    """A model file, a model directory, or a bare name under the installed tree."""
    arg = arg or "base"
    if os.path.isdir(arg):
        for name in ("ggml-base.en-q5_1.bin", "ggml-base.bin", "ggml-tiny.bin"):
            path = os.path.join(arg, name)
            if os.path.isfile(path):
                return path
        for name in sorted(os.listdir(arg)):
            if name.startswith("ggml-") and name.endswith(".bin"):
                return os.path.join(arg, name)
    elif os.path.isfile(arg):
        return arg
    for base in (models_dir(), os.path.expanduser("~/whisper.cpp/models")):
        for name in (arg, "ggml-%s.bin" % arg):
            path = os.path.join(base, name)
            if os.path.isfile(path):
                return path
    raise SystemExit("whisper: no model at %s" % arg)


def load_model(path, threads=None, print_progress=False, beam=False):
    from pywhispercpp.model import Model
    return Model(
        path,
        n_threads=max(1, threads or min(4, os.cpu_count() or 1)),
        # Beam search is a sampling strategy chosen when the context is made, so
        # -bs has to land here as well as in the decode params below.
        params_sampling_strategy=1 if beam else 0,
        # None is /dev/null and was the old behaviour. -pp redirects the engine
        # logs to stderr so its own `progress = N%` lines reach the reader that
        # parses them.
        redirect_whispercpp_logs_to=sys.stderr if print_progress else None,
        print_progress=print_progress,
        print_realtime=False,
        print_timestamps=False,
    )


def decode_audio(source, data=None):
    """Any ffmpeg-readable audio to 16 kHz mono float32; bytes or a path."""
    import numpy as np
    cmd = ["ffmpeg", "-nostdin", "-loglevel", "error"]
    cmd += ["-i", "pipe:0"] if data is not None else ["-i", source]
    cmd += ["-f", "f32le", "-ar", str(RATE), "-ac", "1", "pipe:1"]
    run = subprocess.run(cmd, input=data, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, check=False)
    if run.returncode != 0:
        why = (run.stderr or b"ffmpeg failed").decode("utf-8", "replace").strip()
        raise RuntimeError(why)
    return np.frombuffer(run.stdout, dtype=np.float32)


def clean(text):
    return " ".join((text or "").replace("\r", " ").replace("\n", " ").split())


def transcribe_segments(model, audio, language=None, params=None, progress=False):
    # whisper.cpp treats 'auto' as detect; that is the house default for a call.
    kwargs = dict(params or {})
    callback = None
    if progress:
        # A segment reports its end in centiseconds. The share of the audio it
        # reaches is the honest percentage; whisper's own progress lines (now
        # enabled by -pp) do the same, and the consumer keeps the newest.
        duration = (len(audio) / float(RATE)) if audio is not None else 0.0

        def callback(segment):
            if duration <= 0:
                return
            end = float(getattr(segment, "t1", 0) or 0) / 100.0
            pct = int(round(min(100.0, max(0.0, end / duration * 100.0))))
            print("progress = %d%%" % pct, file=sys.stderr, flush=True)

    return model.transcribe(audio, language=language or "auto",
                            new_segment_callback=callback, **kwargs)


def transcribe(model, audio, language=None):
    segments = transcribe_segments(model, audio, language)
    return clean(" ".join(getattr(segment, "text", "") for segment in segments))


def vtt_stamp(centiseconds):
    """pywhispercpp reports a segment's t0/t1 in 10 ms units."""
    ms = int(round(float(centiseconds) * 10))
    hours, ms = divmod(ms, 3600000)
    minutes, ms = divmod(ms, 60000)
    seconds, ms = divmod(ms, 1000)
    return "%02d:%02d:%02d.%03d" % (hours, minutes, seconds, ms)


def write_vtt(path, segments):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("WEBVTT\n")
        for segment in segments:
            text = clean(getattr(segment, "text", ""))
            if not text:
                continue
            handle.write("\n%s --> %s\n%s\n" % (
                vtt_stamp(segment.t0), vtt_stamp(segment.t1), text))


def main_cli(argv):
    parser = argparse.ArgumentParser(prog="whisper-cli",
                                     description="whisper.cpp command line over pywhispercpp")
    parser.add_argument("-m", "--model", required=True)
    parser.add_argument("-f", "--file", default="-")
    parser.add_argument("-l", "--language", default="auto")
    parser.add_argument("-t", "--threads", type=int)
    parser.add_argument("--output-txt", action="store_true")
    parser.add_argument("-otxt", action="store_true", dest="output_txt_short")
    parser.add_argument("-nt", "--no-timestamps", action="store_true")
    parser.add_argument("-np", "--no-prints", action="store_true")
    parser.add_argument("-ovtt", "--output-vtt", action="store_true")
    parser.add_argument("-of", "--output-file")
    parser.add_argument("-pp", "--print-progress", action="store_true")
    parser.add_argument("--prompt", default=None)
    parser.add_argument("--carry-initial-prompt", action="store_true")
    parser.add_argument("-mc", "--max-context", type=int)
    parser.add_argument("-bs", "--beam-size", type=int)
    parser.add_argument("-ml", "--max-len", type=int, default=0)
    parser.add_argument("-sow", "--split-on-word", action="store_true")
    parser.add_argument("-sns", "--suppress-nst", action="store_true")
    parser.add_argument("--vad", action="store_true")
    parser.add_argument("-vm", "--vad-model", default=None)
    args, _unknown = parser.parse_known_args(argv)
    beam = bool(args.beam_size and args.beam_size > 1)
    model = load_model(resolve_model(args.model), args.threads,
                       print_progress=args.print_progress, beam=beam)
    if args.file == "-":
        audio = decode_audio(None, sys.stdin.buffer.read())
    else:
        audio = decode_audio(args.file)
    params = {}
    if args.prompt:
        params["initial_prompt"] = args.prompt
    if args.carry_initial_prompt:
        params["carry_initial_prompt"] = True
    if args.max_context is not None:
        if args.max_context <= 0:
            params["no_context"] = True
        else:
            params["no_context"] = False
            params["n_max_text_ctx"] = args.max_context
    if beam:
        params["beam_search"] = {"beam_size": args.beam_size, "patience": -1.0}
    if args.max_len:
        params["max_len"] = args.max_len
    if args.split_on_word:
        params["split_on_word"] = True
    if args.suppress_nst:
        params["suppress_nst"] = True
    if args.vad:
        params["vad"] = True
    if args.vad_model:
        params["vad_model_path"] = args.vad_model
    segments = transcribe_segments(model, audio, args.language, params, args.print_progress)
    if args.print_progress:
        print("progress = 100%", file=sys.stderr, flush=True)
    if args.output_vtt:
        base = args.output_file or ("output" if args.file == "-" else os.path.splitext(args.file)[0])
        write_vtt(base + ".vtt", segments)
        return 0
    print(clean(" ".join(getattr(segment, "text", "") for segment in segments)))
    return 0


def multipart_parts(content_type, body):
    header = ("Content-Type: %s\r\nMIME-Version: 1.0\r\n\r\n" % content_type).encode("latin-1")
    message = BytesParser(policy=policy.default).parsebytes(header + body)
    parts = {}
    for part in message.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if name:
            parts[name] = part.get_payload(decode=True) or b""
    return parts


def main_server(argv):
    parser = argparse.ArgumentParser(prog="whisper-server",
                                     description="whisper.cpp HTTP server over pywhispercpp")
    parser.add_argument("-m", "--model", required=True)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8178)
    parser.add_argument("-l", "--language", default="auto")
    parser.add_argument("-t", "--threads", type=int)
    parser.add_argument("--convert", action="store_true")
    args = parser.parse_args(argv)
    model = load_model(resolve_model(args.model), args.threads)
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *unused):
            pass

        def reply(self, code, payload, ctype="application/json"):
            body = payload if isinstance(payload, bytes) else payload.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self.reply(200, json.dumps({"status": "ok"}))

        def do_POST(self):
            if not self.path.startswith("/inference"):
                self.reply(404, json.dumps({"error": "not found"}))
                return
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            ctype = self.headers.get("Content-Type") or ""
            language = args.language
            fmt = "json"
            try:
                if ctype.startswith("multipart/form-data"):
                    parts = multipart_parts(ctype, body)
                    data = parts.get("file")
                    if not data:
                        raise RuntimeError("no file in the request")
                    language = (parts.get("language") or b"").decode("utf-8", "ignore") or language
                    fmt = (parts.get("response_format") or b"").decode("utf-8", "ignore") or fmt
                elif ctype.startswith("audio/"):
                    data = body
                else:
                    raise RuntimeError("send a multipart file")
                audio = decode_audio(None, data)
                with lock:
                    text = transcribe(model, audio, language)
                if fmt == "text":
                    self.reply(200, text, "text/plain; charset=utf-8")
                else:
                    self.reply(200, json.dumps({"text": text}, ensure_ascii=False))
            except Exception as exc:
                self.reply(500, json.dumps({"error": str(exc)}))

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print("whisper-server: %s:%d" % (args.host, args.port), file=sys.stderr, flush=True)
    server.serve_forever()
    return 0


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("cli", "server"):
        print("usage: whisper_tool.py {cli|server} ...", file=sys.stderr)
        return 2
    if sys.argv[1] == "cli":
        return main_cli(sys.argv[2:])
    return main_server(sys.argv[2:])


if __name__ == "__main__":
    sys.exit(main())

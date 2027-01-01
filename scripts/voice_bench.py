#!/usr/bin/env python3
# tests-for: scripts/voice_bench.py
"""Compare local speech-to-text engines on one corpus.

The corpus is LibriSpeech-style: .flac files beside a .trans.txt whose lines are
``<utt-id> <text>``. Three commands:

    voice_bench.py prepare --corpus DIR --out DIR [--clean N] [--noisy N] [--eightk N]
    voice_bench.py run  --work DIR --config engines.json [--out results.json]
    voice_bench.py warm --work DIR --config engines.json [--out warm-results.json]

``prepare`` converts the chosen files to 16 kHz mono WAV and writes a manifest
with the reference text. ``run`` executes each engine from the config, scores
word error rate and reports wall time and real-time factor.

The config is a JSON object::

    {"engines": [
      {"label": "vulkan-small", "kind": "whisper-cli",
       "bin": "/path/whisper-cli", "model": "/path/ggml-small.en-q5_1.bin",
       "threads": 4},
      {"label": "moonshine-tiny", "kind": "moonshine",
       "dir": "/path/sherpa-onnx-moonshine-tiny-en-int8",
       "bin": "/path/sherpa-onnx-offline", "threads": 4},
      {"label": "tinyasr", "kind": "tinyasr",
       "bin": "/path/tinyasr-run", "model": "/path/en-ru-uk.tzf",
       "vad": "/path/silero_vad.onnx", "para": "/path/tinypar.tpar",
       "lang": "en", "threads": 4}
    ]}

A warm engine (``kind: whisper-server``) is started on its ``port`` unless
``"reuse": true`` names a server already listening there. Set ``"convert": false``
when the client already sends 16 kHz mono WAV, so the server skips its own
ffmpeg pass on every request.

Only the Python standard library and ffmpeg are required.
"""

import argparse
import glob
import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.request
import wave


def run(argv, timeout=180):
    return subprocess.run(argv, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout, text=True)


def read_refs(root):
    refs = {}
    for path in glob.glob(os.path.join(root, "**", "*.trans.txt"), recursive=True):
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                parts = line.strip().split(maxsplit=1)
                if len(parts) == 2:
                    refs[parts[0]] = parts[1]
    return refs


def pick(root, count):
    files = sorted(glob.glob(os.path.join(root, "**", "*.flac"), recursive=True))
    if not files or count <= 0:
        return []
    if count >= len(files):
        return files
    step = len(files) / float(count)
    return [files[min(int(i * step), len(files) - 1)] for i in range(count)]


def to_wav(src, dst, extra=None):
    argv = ["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", src]
    if extra:
        argv += extra
    argv += ["-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", dst]
    proc = run(argv)
    if proc.returncode != 0:
        raise RuntimeError("ffmpeg failed for %s: %s" % (src, proc.stderr.strip()))


def make_noisy(src, dst):
    # White noise mixed under the speech at roughly 10 dB SNR.
    flt = ("[0:a]volume=1.0[a];anoisesrc=color=white:amplitude=0.03:c=white[n];"
           "[a][n]amix=inputs=2:duration=first:normalize=0")
    argv = ["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", src,
            "-filter_complex", flt, "-ar", "16000", "-ac", "1",
            "-c:a", "pcm_s16le", dst]
    proc = run(argv)
    if proc.returncode != 0:
        raise RuntimeError("ffmpeg noise failed for %s: %s" % (src, proc.stderr.strip()))


def make_eightk(src, dst):
    # Capture at 8 kHz, then hand the engine the 16 kHz file it expects.
    tmp = dst + ".8k.wav"
    to_wav(src, tmp, ["-ar", "8000"])
    to_wav(tmp, dst)
    os.unlink(tmp)


def duration(path):
    with wave.open(path, "rb") as fh:
        return fh.getnframes() / float(fh.getframerate())


def prepare(args):
    os.makedirs(args.out, exist_ok=True)
    refs = read_refs(args.corpus)
    clean = pick(args.corpus, args.clean)
    noisy = clean[:args.noisy]
    eight = clean[:args.eightk]
    rows = []
    for variant, files in (("clean", clean), ("noisy", noisy), ("8k", eight)):
        for src in files:
            uid = os.path.splitext(os.path.basename(src))[0]
            if uid not in refs:
                continue
            dst = os.path.join(args.out, variant + "-" + uid + ".wav")
            if variant == "clean":
                to_wav(src, dst)
            elif variant == "noisy":
                make_noisy(src, dst)
            else:
                make_eightk(src, dst)
            rows.append({"id": uid, "variant": variant, "ref": refs[uid],
                         "wav": dst, "seconds": duration(dst)})
    manifest = os.path.join(args.out, "manifest.json")
    with open(manifest, "w", encoding="utf-8") as fh:
        json.dump(rows, fh, indent=1)
    print("wrote %d clips to %s" % (len(rows), manifest))


def normalize(text):
    text = text.lower()
    text = re.sub(r"[^a-z0-9' ]+", " ", text)
    return " ".join(text.split())


def wer(ref, hyp):
    r = normalize(ref).split()
    h = normalize(hyp).split()
    if not r:
        return len(h), 0
    prev = list(range(len(h) + 1))
    for i, rw in enumerate(r, 1):
        cur = [i]
        for j, hw in enumerate(h, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (rw != hw)))
        prev = cur
    return prev[-1], len(r)


def transcript_whisper(stdout):
    lines = []
    for line in stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        if line.startswith(("whisper_", "system_info", "read_audio_data")):
            continue
        lines.append(line)
    return " ".join(lines)


def transcript_moonshine(stdout):
    for line in reversed(stdout.splitlines()):
        line = line.strip()
        if line.startswith('{"') and '"text"' in line:
            try:
                return json.loads(line).get("text", "")
            except ValueError:
                pass
    return ""


def transcript_tinyasr(stdout):
    # tinyasr-run prints one JSON object: pieces is a list of word arrays.
    for line in reversed(stdout.splitlines()):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            doc = json.loads(line)
        except ValueError:
            continue
        parts = []
        for piece in doc.get("pieces", []):
            for word in piece:
                text = word.get("text", "")
                # A word with join=true attaches to the previous one (punctuation,
                # paragraph breaks); every other word takes a leading space.
                if word.get("join"):
                    parts.append(text)
                else:
                    if parts:
                        parts.append(" ")
                    parts.append(text)
        return "".join(parts).strip()
    return ""


def run_engine(engine, row):
    start = time.perf_counter()
    if engine["kind"] == "whisper-cli":
        argv = [engine["bin"], "-m", engine["model"], "-f", row["wav"],
                "-nt", "-np", "-l", "en"]
        if engine.get("threads"):
            argv += ["-t", str(engine["threads"])]
        proc = run(argv)
        text = transcript_whisper(proc.stdout)
        err = proc.stderr.strip()
    elif engine["kind"] == "tinyasr":
        argv = [engine["bin"], "--model", engine["model"], "--vad", engine["vad"],
                "--lang", engine.get("lang", "en")]
        if engine.get("para"):
            argv += ["--para", engine["para"]]
        if engine.get("threads"):
            argv += ["--threads", str(engine["threads"])]
        if engine.get("beam"):
            argv += ["--beam", str(engine["beam"])]
        if engine.get("context"):
            argv += ["--context", engine["context"]]
        argv += ["--file", row["wav"]]
        proc = run(argv)
        text = transcript_tinyasr(proc.stdout)
        err = proc.stderr.strip()
    elif engine["kind"] in ("moonshine", "moonshine-v2"):
        d = engine["dir"]
        if engine["kind"] == "moonshine-v2":
            argv = [engine["bin"],
                    "--moonshine-encoder=" + os.path.join(d, "encoder_model.ort"),
                    "--moonshine-merged-decoder=" + os.path.join(d, "decoder_model_merged.ort"),
                    "--tokens=" + os.path.join(d, "tokens.txt"),
                    "--num-threads=" + str(engine.get("threads", 4)),
                    row["wav"]]
        else:
            argv = [engine["bin"],
                    "--moonshine-preprocessor=" + os.path.join(d, "preprocess.onnx"),
                    "--moonshine-encoder=" + os.path.join(d, "encode.int8.onnx"),
                    "--moonshine-uncached-decoder=" + os.path.join(d, "uncached_decode.int8.onnx"),
                    "--moonshine-cached-decoder=" + os.path.join(d, "cached_decode.int8.onnx"),
                    "--tokens=" + os.path.join(d, "tokens.txt"),
                    "--num-threads=" + str(engine.get("threads", 4)),
                    row["wav"]]
        proc = run(argv)
        text = transcript_moonshine(proc.stdout)
        err = proc.stderr.strip()
    else:
        raise ValueError("unknown engine kind: " + engine["kind"])
    wall = time.perf_counter() - start
    if proc.returncode != 0 and not text:
        raise RuntimeError("%s failed on %s: %s" % (engine["label"], row["id"], err[-400:]))
    return text, wall


def aggregate(rows, label):
    by_variant = {}
    for row in rows:
        if row["engine"] != label:
            continue
        v = by_variant.setdefault(row["variant"], {"edits": 0, "words": 0, "wall": [],
                                                   "rtf": [], "n": 0})
        v["edits"] += row["edits"]
        v["words"] += row["words"]
        v["wall"].append(row["wall"])
        v["rtf"].append(row["wall"] / row["seconds"] if row["seconds"] else 0)
        v["n"] += 1
    out = {}
    for variant, v in by_variant.items():
        wall = sorted(v["wall"])
        rtf = sorted(v["rtf"])
        mid = len(wall) // 2
        out[variant] = {
            "n": v["n"],
            "wer": 100.0 * v["edits"] / v["words"] if v["words"] else 0,
            "edits": v["edits"],
            "words": v["words"],
            "median_wall_s": wall[mid] if wall else 0,
            "median_rtf": rtf[mid] if rtf else 0,
        }
    return out


def run_bench(args):
    with open(args.work + "/manifest.json", encoding="utf-8") as fh:
        manifest = json.load(fh)
    with open(args.config, encoding="utf-8") as fh:
        engines = json.load(fh)["engines"]
    if args.limit:
        manifest = manifest[:args.limit]
    results = []
    for engine in engines:
        print("engine: " + engine["label"], file=sys.stderr)
        for row in manifest:
            text, wall = run_engine(engine, row)
            edits, words = wer(row["ref"], text)
            results.append({"engine": engine["label"], "variant": row["variant"],
                            "id": row["id"], "ref": row["ref"], "hyp": text,
                            "edits": edits, "words": words,
                            "seconds": row["seconds"], "wall": wall})
    report(results, engines, args.out)


def wait_port(port, timeout=90):
    end = time.time() + timeout
    while time.time() < end:
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=0.5):
                return True
        except OSError:
            time.sleep(0.2)
    return False


def start_server(engine):
    if engine.get('reuse'):
        return None
    argv = [engine['bin'], '-m', engine['model'], '--host', '127.0.0.1',
            '--port', str(engine['port'])]
    if engine.get('convert', True):
        argv += ['--convert']
    if engine.get('threads'):
        argv += ['-t', str(engine['threads'])]
    proc = subprocess.Popen(argv, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    if not wait_port(engine['port']):
        proc.terminate()
        raise RuntimeError('server did not start: ' + engine['label'])
    return proc


def post_wav(port, path):
    boundary = '----jawnos-voice-bench'
    with open(path, 'rb') as fh:
        audio = fh.read()
    head = ('--' + boundary + '\r\n'
            'Content-Disposition: form-data; name="file"; filename="clip.wav"\r\n'
            'Content-Type: audio/wav\r\n\r\n')
    tail = ('\r\n--' + boundary + '\r\n'
            'Content-Disposition: form-data; name="response_format"\r\n\r\n'
            'json\r\n--' + boundary + '--\r\n')
    body = head.encode() + audio + tail.encode()
    req = urllib.request.Request(
        'http://127.0.0.1:' + str(port) + '/inference', data=body,
        headers={'Content-Type': 'multipart/form-data; boundary=' + boundary})
    with urllib.request.urlopen(req, timeout=120) as resp:
        doc = json.loads(resp.read().decode('utf-8'))
    return doc.get('text', '')


def report(results, engines, out):
    summary = {e['label']: aggregate(results, e['label']) for e in engines}
    with open(out, 'w', encoding='utf-8') as fh:
        json.dump({'engines': summary, 'runs': results}, fh, indent=1)
    print('| engine | variant | n | WER % | median wall s | median RTF |')
    print('| --- | --- | ---: | ---: | ---: | ---: |')
    for label in summary:
        for variant in sorted(summary[label]):
            s = summary[label][variant]
            print('| %s | %s | %d | %.1f | %.2f | %.3f |'
                  % (label, variant, s['n'], s['wer'], s['median_wall_s'], s['median_rtf']))
    print('wrote ' + out)


def run_warm(args):
    with open(args.work + '/manifest.json', encoding='utf-8') as fh:
        manifest = json.load(fh)
    with open(args.config, encoding='utf-8') as fh:
        engines = json.load(fh)['engines']
    if args.limit:
        manifest = manifest[:args.limit]
    results = []
    for engine in engines:
        print('warm engine: ' + engine['label'], file=sys.stderr)
        proc = start_server(engine)
        try:
            for row in manifest:
                start = time.perf_counter()
                text = post_wav(engine['port'], row['wav'])
                wall = time.perf_counter() - start
                edits, words = wer(row['ref'], text)
                results.append({'engine': engine['label'], 'variant': row['variant'],
                                'id': row['id'], 'ref': row['ref'], 'hyp': text,
                                'edits': edits, 'words': words,
                                'seconds': row['seconds'], 'wall': wall})
        finally:
            if proc:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
    report(results, engines, args.out)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("prepare")
    p.add_argument("--corpus", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--clean", type=int, default=50)
    p.add_argument("--noisy", type=int, default=30)
    p.add_argument("--eightk", type=int, default=30)
    p.set_defaults(func=prepare)

    r = sub.add_parser("run")
    r.add_argument("--work", required=True)
    r.add_argument("--config", required=True)
    r.add_argument("--out", default="results.json")
    r.add_argument("--limit", type=int, default=0)
    r.set_defaults(func=run_bench)

    w = sub.add_parser("warm")
    w.add_argument("--work", required=True)
    w.add_argument("--config", required=True)
    w.add_argument("--out", default="warm-results.json")
    w.add_argument("--limit", type=int, default=0)
    w.set_defaults(func=run_warm)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()

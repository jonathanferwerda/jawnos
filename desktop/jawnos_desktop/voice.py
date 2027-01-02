"""The desktop wake-word listener.

The watch already has the shape this wants: a cheap microWakeWord gate that is
always on, and whisper only on the utterance after it fires. This module is the
desktop half of that design (docs/voice-inputs.md):

    mic (parec/arecord) -> jawnos-wakeword (the watch's model + front-end)
                        -> endpoint the question here
                        -> /manager/help/listen (whisper)
                        -> /manager/help/ask (the Guide, a plain answer)
                        -> piper, locally

It is stdlib only: the audio comes from PipeWire/PulseAudio/ALSA command-line
tools, the gate is a small native helper built from ~/jawnos-fw, and the manager
client is the ticket-backed one the usage reporter already uses. Nothing here
runs unless the person turns the listener on (`jawnosctl voice enable`).
"""

import errno
import json
from collections import deque
import logging
import math
import os
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from . import core, core_paths, placement, session, usage

RATE = 16000
FRAME_SAMPLES = 160
FRAME_BYTES = FRAME_SAMPLES * 2
FRAME_MS = 10
SILENCE_FRAME = b"\x00" * FRAME_BYTES
AEC_SOURCE = "jawn_voice_aec_source"
AEC_SINK = "jawn_voice_aec_sink"
# Full WebRTC AEC3 runs ~8x hotter than the mobile canceller after a playback
# stream has passed through the module (47% vs 6% of a core on the laptop), and
# its residual on the laptop speakers was no better. Pass the key with the
# `webrtc.` prefix: the PipeWire pulse wrapper only renames its own short names.
AEC_ARGS = "webrtc.mobile_mode=true"
# The built-in microphone clips over a loud speaker, and a clipped echo cannot
# be cancelled. This gain is low enough to stay linear at 100% output while a
# near-end voice still crosses the gate; the original is restored on stop.
AEC_MIC_VOLUME = 30
# The ALSA Capture control moves in 0.75 dB steps; 14 steps is 10.5 dB below
# the current level, the same 30% amplitude the PipeWire source path uses.
ALSA_AEC_CAPTURE_STEPS = 14
# Never drive a card's Capture below this index. The laptop's built-in
# microphone already runs at 47, so lowering it to 33 made the wake gate deaf
# after the engine took the mic; 47 is the level the 61-start cards are
# calibrated down to anyway.
ALSA_AEC_CAPTURE_FLOOR = 47
# The wake helper prints WAKE from its stdout a few frames after the audio that
# crossed the cutoff was fed, and the current frame may already be under the
# level gate; judge the event by whether unsuppressed audio reached the gate
# within this window.
WAKE_EVENT_WINDOW = 0.5
# How often to confirm the capture stream is still on the source it opened.
# PipeWire/PulseAudio move a stream to the default source when its own source
# disappears; the engine recreating `jawn_voice_aec` does that.
MIC_SOURCE_CHECK_SECONDS = 5.0

MODES = {
    "hey_jawn": "Hey Jawn",
    "jawn_do": "Jawn Do",
    "vad": "Any speech",
}

DEFAULTS = {
    "enabled": False,
    "mode": "hey_jawn",
    "cutoff": None,           # None: the model's own cutoff
    "input": "",              # a source/ALSA device, or "engine" for the patchbay input
    "speak": True,
    "filter_machine": True,    # ignore audio playing out of this machine's own speakers
    "only_me": False,         # the house may answer only the owner's enrolled voice
    "voice": "",              # a piper voice name or an .onnx path
    "follow_up": True,
    "follow_up_seconds": 8,
    "duck": True,
    "duck_percent": 10,
    "preference": "auto",      # auto / prefer / avoid in the house's room arbiter
    "silence_ms": 1000,
    "max_utterance_ms": 12000,
    "conversation_minutes": 5,
    "notify": True,
}

# The Guide associate's response types. Answers, questions and errors are
# spoken by default; action confirmations (music, window and screen changes,
# app writes) stay silent unless Actions is ticked in the associate's
# configuration. The server sends the live table with every /manager/sound/wake/ask
# answer, so a change in the panel takes effect on the next spoken turn.
SPEECH_KINDS = ("answer", "action", "question", "error")
SPEECH_DEFAULT_KINDS = {
    "answer": True,
    "action": False,
    "question": True,
    "error": True,
}


class VoiceError(RuntimeError):
    pass


# --------------------------------------------------------------------------
# paths and settings
# --------------------------------------------------------------------------

def settings_path():
    return os.path.join(core_paths.config_dir(), "voice.json")


def log_path():
    return os.path.join(core_paths.state_dir(), "jawnos-voice.log")


def pid_path():
    return os.path.join(core_paths.state_dir(), "jawnos-voice.pid")


def lock_path():
    return os.path.join(core_paths.state_dir(), "jawnos-voice.lock")


def helper_path():
    return os.environ.get("JAWNOS_WAKEWORD") or os.path.join(
        core_paths.state_dir(), "jawnos-wakeword")


def state_path():
    return os.path.join(core_paths.state_dir(), "voice-state.json")


def duck_state_path():
    return os.path.join(core_paths.state_dir(), "voice-duck.json")


def aec_state_path():
    """The marker that lets a crash recovery undo the echo-cancel routing."""
    return os.path.join(core_paths.state_dir(), "voice-aec.json")


def engine_mic_state_path():
    """The marker that lets a crash recovery put the engine microphone back."""
    return os.path.join(core_paths.state_dir(), "voice-engine-mic.json")


def mute_path():
    """The token file the manager writes to mute the reply now speaking."""
    return os.path.join(core_paths.state_dir(), "voice-mute")


def read_mute_token():
    try:
        with open(mute_path(), "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


_STATE_LOCK = threading.Lock()


def write_state(state):
    """The one file the Sound app and the taskbar read (0600, atomic)."""
    data = dict(state)
    data["updated"] = int(time.time())
    with _STATE_LOCK:
        os.makedirs(os.path.dirname(state_path()), exist_ok=True)
        tmp = state_path() + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, state_path())
    return data


def read_state():
    try:
        with open(state_path(), "r", encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def audio_engine_socket():
    return os.environ.get("JAWNOS_AUDIO_SOCKET") or os.path.join(
        os.path.expanduser("~"), ".president", "audio.sock")


def audio_engine_status(timeout=1.0):
    """The engine's one-line status, or None when it is not serving.

    The engine takes one client at a time and answers with one JSON object; a
    busy engine is simply "no answer" here, and the caller keeps its last
    reading rather than treating that as a stopped engine.
    """
    path = audio_engine_socket()
    if not path or not os.path.exists(path):
        return None
    sock = None
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        sock.connect(path)
        # `probe` keeps this background read out of the engine's capture lease
        # (engine/src/socket.rs): the widget asks on a timer, and a widget that
        # counted as use would hold a plan's input `parec` open for as long as
        # the desktop ran. Only a command that does audio work renews it.
        sock.sendall(b'{"cmd":"status","probe":1}\n')
        raw = b""
        while b"\n" not in raw and len(raw) < 1048576:
            chunk = sock.recv(65536)
            if not chunk:
                break
            raw += chunk
    except (OSError, ValueError):
        return None
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
    line = raw.split(b"\n", 1)[0]
    try:
        answer = json.loads(line.decode("utf-8", "replace"))
    except ValueError:
        return None
    return answer if isinstance(answer, dict) else None


def engine_voice_node(status=None):
    """The engine's published echo-cancelled source, or ''.

    A managed plan's `voice` source is the microphone the engine cancels
    against its own output and publishes as `jawn_voice_aec.monitor`. The
    listener captures that node instead of loading `module-echo-cancel`; when
    the engine is not managing this machine the plan has no voice source and
    the listener falls back to the module.
    """
    status = status if status is not None else audio_engine_status()
    plan = (status or {}).get("plan") if isinstance(status, dict) else None
    if not isinstance(plan, dict):
        return ""
    if str(plan.get("voice") or "") != "capturing":
        return ""
    source = plan.get("voice_source")
    if not isinstance(source, dict):
        return ""
    node = str(source.get("node") or "")
    if not node or node == "@DEFAULT_SOURCE@":
        return ""
    return node


def engine_input_node(status=None):
    """The patchbay's first bound input node, or ''.

    A plan's `input` source is already the microphone the engine captures; the
    wake listener can share that exact node instead of guessing at the default
    source. `@DEFAULT_SOURCE@` is the engine's own alias, not a usable parec
    device name, so it falls through to the system default.
    """
    status = status if status is not None else audio_engine_status()
    plan = (status or {}).get("plan") if isinstance(status, dict) else None
    if not isinstance(plan, dict):
        return ""
    rows = plan.get("inputs")
    if not isinstance(rows, list):
        return ""
    usable = []
    fallback = ""
    for row in rows:
        if not isinstance(row, dict):
            continue
        node = str(row.get("node") or "")
        if not node:
            continue
        if node == "@DEFAULT_SOURCE@":
            fallback = node
            continue
        usable.append((str(row.get("id") or ""), node))
    # A plan may carry the guitar first; the room microphone is the one the
    # house names mic/voice/talk, and otherwise the first bound input.
    for name, node in usable:
        if any(word in name.lower() for word in ("mic", "voice", "talk")):
            return node
    if usable:
        return usable[0][1]
    return "" if fallback else ""


def engine_usable(status):
    """True when a status answer actually describes the running engine.

    The engine serves one client at a time; a `a client is already connected`
    refusal is not an engine with no plan, so the last reading is kept.
    """
    if not isinstance(status, dict):
        return False
    if status.get("ok"):
        return True
    return "already connected" not in str(status.get("error") or "")


def engine_summary(status=None):
    status = status if status is not None else audio_engine_status()
    plan = (status or {}).get("plan") if isinstance(status, dict) else None
    plan = plan if isinstance(plan, dict) else {}
    return {
        "ok": bool(isinstance(status, dict) and status.get("ok")),
        "input": engine_input_node(status),
        "aec": bool(engine_voice_node(status)),
        "aec_node": engine_voice_node(status),
        "patching": bool(plan),
        "mode": str(plan.get("mode") or ""),
        "inputs": len(plan.get("inputs") or []) if isinstance(plan.get("inputs"), list) else 0,
        "backend": str((status or {}).get("backend") or "") if isinstance(status, dict) else "",
        "device": str((status or {}).get("device") or "") if isinstance(status, dict) else "",
        "error": str((status or {}).get("error") or "") if isinstance(status, dict) else "",
    }


def resolve_input(settings, engine=None):
    """The device the mic command should open.

    `input` may name a system source/ALSA device, be empty for the system
    default, or be `engine`, which follows the patchbay's bound input until it
    changes. When the engine publishes its echo-cancelled microphone it owns
    the machine's card and the ordinary default source may be hidden (an ALSA
    card rule), so an empty setting follows that node too rather than a source
    the sound server no longer has.
    """
    choice = str(settings.get("input") or "")
    if choice not in ("", "engine"):
        return choice
    summary = engine if isinstance(engine, dict) else engine_summary()
    aec = (str(summary.get("aec_node") or "")
           if settings.get("filter_machine", True) else "")
    if choice == "":
        return aec
    return str(aec or summary.get("input") or "")


def load_settings():
    data = dict(DEFAULTS)
    try:
        with open(settings_path(), "r", encoding="utf-8") as fh:
            stored = json.load(fh)
        if isinstance(stored, dict):
            data.update({k: v for k, v in stored.items() if k in DEFAULTS})
    except (OSError, ValueError):
        pass
    return data


def save_settings(settings):
    data = dict(DEFAULTS)
    data.update(settings)
    os.makedirs(os.path.dirname(settings_path()), exist_ok=True)
    tmp = settings_path() + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, settings_path())
    return data


# --------------------------------------------------------------------------
# small pure pieces (the tests drive these)
# --------------------------------------------------------------------------

_WAKE_PHRASE = re.compile(
    r"^\s*(?:(?:hey|ok|okay|hi)[\s,]+(?:jawn|john|jon|jahn|jaunt)"
    r"|(?:jawn|john|jon)\s+do)\b[\s,!.?:;\-]*",
    re.IGNORECASE)

# Whisper drops the "Hey" often enough that the door arrives as a bare
# "John, leave full screen." or "John. Play music.". A name with punctuation
# after it is the wake word; a name followed by a word is a person ("John
# Paul is playing"), and "John's birthday" is left alone, since an apostrophe
# is not in the separator set.
_BARE_WAKE = re.compile(
    r"^\s*(?:jawn|john|jon|jahn|jaunt)\s*[,.!?:;\-]+\s*", re.IGNORECASE)

# Whisper also hears the phrase as a short sentence about who John is ("You're
# John. Pause the music."). Only the punctuated form is the door, so "You're
# John's friend" stays a sentence.
_SENTENCE_WAKE = re.compile(
    r"^\s*(?:you'?re|you are|your|ur)\s+(?:jawn|john|jon|jahn|jaunt)"
    r"\s*[,.!?:;\-]+\s*", re.IGNORECASE)


def speech_kinds_normalize(raw=None):
    """The server's response-type table, with the house defaults for any gap."""
    table = dict(SPEECH_DEFAULT_KINDS)
    if isinstance(raw, dict):
        for kind in SPEECH_KINDS:
            if kind not in raw:
                continue
            value = raw.get(kind)
            if isinstance(value, str):
                table[kind] = value.strip().lower() not in ("", "0", "off", "no", "false")
            else:
                table[kind] = bool(value)
    return table


def speech_kind_allowed(kinds, kind):
    """Whether the associate's response-type switch speaks this kind."""
    kind = str(kind or "answer").strip().lower()
    if kind not in SPEECH_KINDS:
        kind = "answer"
    table = speech_kinds_normalize(kinds if isinstance(kinds, dict) else None)
    return bool(table.get(kind))


def strip_wake_phrase(text):
    """Drop the phrase that opened the mic; keep the question after it."""
    said = str(text or "").strip()
    said = _WAKE_PHRASE.sub("", said, count=1).strip()
    said = _SENTENCE_WAKE.sub("", said, count=1).strip()
    return _BARE_WAKE.sub("", said, count=1).strip()


def clean_transcript(text):
    """Remove the tail of a wake phrase whisper caught ("on", "and") and pauses."""
    said = str(text or "").strip()
    said = re.sub(r"^(?:on|and|uh|um|er|ah)[\s,.;:!\-]+", "", said,
                  flags=re.IGNORECASE)
    return said.strip()


# A clip that held no words still comes back with something: a lone letter, a
# breath, or one of whisper's stock silence lines. The desktop listener used to
# keep these as the turn text, so a good rolling read ("turn on the lights")
# could be replaced by "Q" at the end of the same utterance.
_FRAGMENT_WORDS = {
    "huh", "hugh", "uh", "um", "er", "ah", "queue", "cue", "q",
    "thank you", "thanks", "thanks for watching", "you", "bye", "goodbye",
}


def transcript_fragment(text):
    """True when a read holds no real words, only a letter or a stock silence."""
    said = re.sub(r"[^a-z' ]+", " ", str(text or "").lower())
    said = re.sub(r"\s+", " ", said).strip()
    if not said:
        return True
    if len(said.replace(" ", "")) <= 1:
        return True
    return said in _FRAGMENT_WORDS


def better_transcript(final, provisional):
    """The final read, unless it is a fragment the live words already bettered."""
    final = str(final or "").strip()
    provisional = str(provisional or "").strip()
    if provisional and (not final or transcript_fragment(final)):
        return provisional
    return final


def tinyasr_stream_paths():
    """The installed tinyasr tree and its streamer, or None when it is not here."""
    root = os.environ.get("JAWNOS_TINYASR_DIR") or os.path.join(
        os.path.expanduser("~"), ".local/share/jawnos/tinyasr")
    binary = os.environ.get("JAWNOS_TINYASR_RUN") or os.path.join(root, "tinyasr-run")
    models = os.environ.get("JAWNOS_TINYASR_MODELS") or os.path.join(root, "models")
    vad = os.path.join(models, "silero_vad.onnx")
    if not (os.access(binary, os.X_OK) and os.path.isfile(vad)):
        return None
    pack = ""
    lang = "en"
    try:
        with open(os.path.join(root, "packs.json"), "r", encoding="utf-8") as fh:
            state = json.load(fh)
        languages = state.get("languages") or {}
        packs = state.get("packs") or {}
        for code in ("en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh-Hans"):
            pid = languages.get(code)
            if not pid:
                continue
            info = packs.get(pid) or {}
            name = info.get("file") or (pid + ".tzf")
            path = os.path.join(models, name)
            if os.path.isfile(path):
                pack = path
                lang = code
                break
    except Exception:
        pass
    if not pack:
        return None
    streamer = os.environ.get("JAWNOS_TINYASR_STREAMER") or ""
    if not streamer:
        here = os.path.dirname(os.path.abspath(__file__))
        for cand in (os.path.join(here, "..", "..", "scripts", "tinyasr_stream.py"),
                     os.path.expanduser("~/jawnos/scripts/tinyasr_stream.py")):
            if os.path.isfile(cand):
                streamer = os.path.abspath(cand)
                break
    if not streamer or not os.path.isfile(streamer):
        return None
    para = os.path.join(models, "tinypar.tpar")
    return {"bin": binary, "model": pack, "vad": vad,
            "para": para if os.path.isfile(para) else "",
            "lang": lang, "streamer": streamer}


_WAKE_ANY = re.compile(r"\b(?:jawn|john|jahn|jaunt)\b", re.IGNORECASE)

_BYE = re.compile(
    r"^(?:bye|goodbye|good\s*night|that'?s all|that is all|we'?re done)"
    r"[,!. ]+jawn\b", re.IGNORECASE)


def is_bye(text):
    return bool(_BYE.search(str(text or "").strip()))


_NEW_TOPIC = re.compile(
    r"^(?:(?:ok|okay|alright|hey jawn|jawn) )?(?:(?:let'?s|lets) )?"
    r"(?:new (?:topic|conversation|thread)|start (?:over|fresh|again)|"
    r"fresh (?:start|conversation)|forget (?:that|this|it))"
    r"(?: (?:please|now))?$", re.IGNORECASE)


def _plain_words(text):
    said = str(text or "").lower()
    said = said.replace("\u2018", "'").replace("\u2019", "'")
    said = re.sub(r"[^a-z0-9' ]+", " ", said)
    return re.sub(r"\s+", " ", said).strip()


def is_new_topic(text):
    return bool(_NEW_TOPIC.match(_plain_words(text)))


def rms(frame):
    """Root-mean-square of one little-endian s16 frame."""
    if not frame:
        return 0.0
    count = len(frame) // 2
    if not count:
        return 0.0
    total = 0
    for (sample,) in struct.iter_unpack("<h", frame[:count * 2]):
        total += sample * sample
    return math.sqrt(total / count)


def speech_rms(frame):
    """RMS of sample-to-sample changes: steady hum and rumble vanish.

    The laptop's internal microphone sits well above the plain RMS threshold
    (a steady low-frequency noise around 1,200), so the capture never saw
    silence and every turn ran to max_utterance_ms. Speech's consonants and
    vowels change sharply from sample to sample; the hum does not.
    """
    if not frame:
        return 0.0
    sample_count = len(frame) // 2
    if sample_count < 2:
        return 0.0
    prev = None
    total = 0
    count = 0
    for (sample,) in struct.iter_unpack("<h", frame[:sample_count * 2]):
        if prev is not None:
            delta = sample - prev
            total += delta * delta
            count += 1
        prev = sample
    return math.sqrt(total / count) if count else 0.0


def envelope_correlation(a, b):
    """Pearson correlation of two equally long level envelopes."""
    n = min(len(a), len(b))
    if n < 4:
        return 0.0
    a = a[:n]
    b = b[:n]
    mean_a = sum(a) / n
    mean_b = sum(b) / n
    num = 0.0
    da = 0.0
    db = 0.0
    for i in range(n):
        x = a[i] - mean_a
        y = b[i] - mean_b
        num += x * y
        da += x * x
        db += y * y
    if da <= 0.0 or db <= 0.0:
        return 0.0
    return num / math.sqrt(da * db)


def best_envelope_lag(mic, mon, max_lag=30):
    """The lag, in 10 ms frames, where the mic best follows the monitor."""
    n = min(len(mic), len(mon))
    if n < 8:
        return 0, 0.0
    mic = mic[-n:]
    mon = mon[-n:]
    best_lag = 0
    best = -1.0
    limit = min(max_lag, n - 8)
    for lag in range(0, limit + 1):
        corr = envelope_correlation(mic[lag:], mon[:n - lag])
        if corr > best:
            best = corr
            best_lag = lag
    return best_lag, max(0.0, best)


class MachineAudioFilter:
    """Spot microphone frames that carry only the machine's own playback.

    The sound server's monitor is the same audio the speakers play, one room
    delay earlier. Comparing the two short-time envelopes every few frames
    costs almost nothing (a few thousand arithmetic ops a tick, no FFT, no
    numpy) and catches the TV show the microphone hears: the mic follows the
    monitor's envelope at a fixed lag and gain. When the person speaks over
    it, the mic level rises above that predicted bleed or the correlation
    falls, so the frame passes through. The daemon feeds silence instead of a
    suppressed frame to the wake gate and the pre-roll, so media dialog cannot
    open a capture.
    """

    def __init__(self, log=None, history=40, update_every=10,
                 min_corr=0.55, monitor_floor=120.0,
                 voice_ratio=0.35, voice_margin=250.0):
        self.log = log
        self.history = max(16, int(history))
        self.update_every = max(1, int(update_every))
        self.min_corr = float(min_corr)
        self.monitor_floor = float(monitor_floor)
        self.voice_ratio = float(voice_ratio)
        self.voice_margin = float(voice_margin)
        self.mic = []
        self.mon = []
        self.tick = 0
        self.gain = None
        self.lag = 0
        self.corr = 0.0
        self.machine_only = False
        self.suppressed = 0

    def reset(self):
        self.mic = []
        self.mon = []
        self.tick = 0
        self.gain = None
        self.lag = 0
        self.corr = 0.0
        self.machine_only = False
        self.suppressed = 0

    def feed(self, mic_frame, mon_frame):
        """Feed one paired 10 ms frame; True while it is machine-only."""
        m = speech_rms(mic_frame)
        s = speech_rms(mon_frame)
        self.mic.append(m)
        self.mon.append(s)
        if len(self.mic) > self.history:
            del self.mic[:-self.history]
        if len(self.mon) > self.history:
            del self.mon[:-self.history]
        self.tick += 1
        if (len(self.mic) >= self.history // 2
                and self.tick % self.update_every == 0):
            self._classify()
        if self.machine_only:
            self.suppressed += 1
        return self.machine_only

    def _classify(self):
        recent_mon = max(self.mon[-3:]) if self.mon else 0.0
        if recent_mon < self.monitor_floor:
            self.machine_only = False
            self.corr = 0.0
            return
        lag, corr = best_envelope_lag(self.mic, self.mon,
                                      max_lag=self.history // 2)
        self.lag = lag
        self.corr = corr
        if corr < self.min_corr:
            self.machine_only = False
            return
        idx = len(self.mon) - 1 - lag
        if idx < 0:
            self.machine_only = False
            return
        mono = self.mon[max(0, idx - 1):idx + 2]
        mon_lagged = sum(mono) / len(mono) if mono else 0.0
        if mon_lagged <= 1.0:
            self.machine_only = False
            return
        mic_recent = self.mic[-3:]
        mic_now = sum(mic_recent) / len(mic_recent)
        ratio = mic_now / mon_lagged
        if self.gain is None:
            self.gain = max(0.01, min(1.5, ratio))
        elif ratio < self.gain:
            # Drop fast so a frame of the person's voice cannot inflate the
            # bleed estimate and hide the next quiet word.
            self.gain = max(0.01, min(1.5, self.gain * 0.5 + ratio * 0.5))
        else:
            self.gain = max(0.01, min(1.5, self.gain * 0.92 + ratio * 0.08))
        predicted = self.gain * mon_lagged
        margin = max(self.voice_margin, predicted * self.voice_ratio)
        self.machine_only = bool(mic_now <= predicted + margin)


def wav_bytes(pcm, rate=RATE):
    """A 44-byte mono s16 WAV header in front of raw PCM."""
    size = len(pcm)
    return b"".join((
        b"RIFF", struct.pack("<I", 36 + size), b"WAVE",
        b"fmt ", struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16),
        b"data", struct.pack("<I", size),
    )) + pcm


def desktop_device_id():
    """The name the arbiter and the ask route use for this listener."""
    return "desktop-" + (socket.gethostname() or "local")


def ui_focused():
    """True when the manager page (or its companion) is the focused window.

    The page reports this in the layout file the floating Jawn reads, and every
    accepted layout report refreshes the separate beat file. When a beat exists
    it is the page's own report clock, using the same placement.LAYOUT_FRESH_SECONDS
    window as the widget; a layout file with no beat (an older manager) still
    falls back to its own `at` stamp with the two-minute cutoff."""
    path = os.path.join(core_paths.state_dir(), "voice-widget-layout.json")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return False
    if not isinstance(data, dict) or not data.get("focused"):
        return False
    beat = placement.layout_beat_read(core_paths.state_dir())
    if beat > 0:
        return placement.layout_report_fresh(beat, time.time())
    at = data.get("at")
    if isinstance(at, (int, float)) and at > 0:
        try:
            if abs(time.time() * 1000.0 - float(at)) > 120000.0:
                return False
        except (TypeError, ValueError, OverflowError):
            pass
    return True


_MODEL_SELECT = re.compile(
    r'id="help_model"[^>]*>(.*?)</select>', re.IGNORECASE | re.DOTALL)
_MODEL_SELECTED = re.compile(
    r'<option\s+value="([^"]*)"[^>]*\bselected\b', re.IGNORECASE)


def parse_help_model(html):
    """The Guide model the Help window has selected, or ''.

    The daemon has no browser to read #help_model from, so it reads the same
    rendered page. A page with no selection means the person has not chosen a
    model yet, which the server answers with 'No model is selected'."""
    block = _MODEL_SELECT.search(str(html or ""))
    if not block:
        return ""
    found = _MODEL_SELECTED.search(block.group(1))
    return found.group(1).strip() if found else ""


# --------------------------------------------------------------------------
# audio plumbing
# --------------------------------------------------------------------------

def media_playing():
    """True when the sound server has at least one playback stream.

    Used only to keep a conversation's follow-up mic from opening onto a film
    or a song; the wake gate itself stays armed either way.
    """
    if not shutil.which("pactl"):
        return False
    try:
        done = subprocess.run(["pactl", "list", "short", "sink-inputs"],
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=3)
    except (OSError, subprocess.SubprocessError):
        return False
    return bool(done.stdout.strip()) if done.returncode == 0 else False


def monitor_device():
    """The monitor source of this machine's default output, or ''.

    The monitor is the machine's own playback before the speakers; capturing
    it beside the microphone gives the listener a reference to tell a TV show
    or a song apart from the person. Only PulseAudio/PipeWire expose it; a
    machine without pactl simply runs without the filter.
    """
    if not shutil.which("pactl"):
        return ""
    sink = ""
    try:
        done = subprocess.run(["pactl", "get-default-sink"],
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=2)
        if done.returncode == 0:
            sink = done.stdout.decode("utf-8", "replace").strip()
    except (OSError, subprocess.SubprocessError):
        sink = ""
    if not sink:
        try:
            done = subprocess.run(["pactl", "list", "short", "sinks"],
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  timeout=2)
        except (OSError, subprocess.SubprocessError):
            return ""
        if done.returncode == 0:
            rows = []
            for line in done.stdout.decode("utf-8", "replace").splitlines():
                parts = line.split()
                if len(parts) >= 2:
                    rows.append((parts[-1].upper(), parts[1]))
            for state, name in rows:
                if state == "RUNNING":
                    sink = name
                    break
            if not sink and rows:
                sink = rows[0][1]
    if not sink:
        return ""
    return sink if sink.endswith(".monitor") else sink + ".monitor"


def monitor_commands(device):
    """Every way this machine can write its own playback to stdout."""
    device = str(device or "")
    if not device:
        return []
    cmds = []
    if shutil.which("parec"):
        cmds.append([
            "parec", "--client-name=jawn-voice-monitor",
            "--stream-name=jawn-voice-monitor",
            "--format=s16le", "--rate=%d" % RATE,
            "--channels=1", "--latency-msec=100",
            "--device=" + device,
        ])
    if shutil.which("pw-record"):
        cmds.append([
            "pw-record", "--format=s16", "--rate=%d" % RATE,
            "--channels=1", "--target", device, "-",
        ])
    return cmds


def _pactl(*args, timeout=3):
    """Run one pactl query/command and return its trimmed stdout, or ''."""
    if not shutil.which("pactl"):
        return ""
    try:
        done = subprocess.run(["pactl"] + [str(a) for a in args],
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return ""
    if done.returncode != 0:
        return ""
    return done.stdout.decode("utf-8", "replace").strip()


def _pactl_defaults():
    """(default sink, default source) from one `pactl info` call."""
    sink = source = ""
    for line in _pactl("info", timeout=2).splitlines():
        if line.startswith("Default Sink:"):
            sink = line.split(":", 1)[1].strip()
        elif line.startswith("Default Source:"):
            source = line.split(":", 1)[1].strip()
    return sink, source


def _pactl_source_names():
    names = set()
    for line in _pactl("list", "short", "sources", timeout=2).splitlines():
        parts = line.split()
        if len(parts) >= 2:
            names.add(parts[1])
    return names


def _pactl_sources_by_id():
    """id -> source name for the current sources."""
    rows = {}
    for line in _pactl("list", "short", "sources", timeout=2).splitlines():
        parts = line.split()
        if len(parts) >= 2:
            rows[parts[0]] = parts[1]
    return rows


def capture_stream_source(client_name="jawn-voice"):
    """The source name this listener's capture stream is reading right now.

    A source that goes away makes PulseAudio and PipeWire move an existing
    capture stream to the default source instead of ending it. The engine
    recreating its `jawn_voice_aec` sink on a restart or a plan change is the
    common one: `parec` keeps running and delivers the new source's silence,
    so the wake gate would stay armed but deaf. Returns '' when the stream or
    the server cannot be read, so a machine without pactl keeps its ordinary
    capture unchanged.
    """
    name = str(client_name or "")
    if not name or not shutil.which("pactl"):
        return ""
    text = _pactl("list", "source-outputs", timeout=2)
    if not text:
        return ""
    marker = 'application.name = "%s"' % name
    for block in text.split("Source Output #")[1:]:
        if marker not in block:
            continue
        match = re.search(r"^\s*Source:\s*(\d+)", block, re.M)
        if match:
            return _pactl_sources_by_id().get(match.group(1), "")
    return ""


def _pactl_sinks():
    """(id by name, name by id) for the current sinks."""
    by_name = {}
    by_id = {}
    for line in _pactl("list", "short", "sinks", timeout=2).splitlines():
        parts = line.split()
        if len(parts) >= 2:
            by_id[parts[0]] = parts[1]
            by_name[parts[1]] = parts[0]
    return by_id, by_name


def _pactl_sink_inputs():
    """(stream id, sink id-or-name) for the playing streams."""
    rows = []
    for line in _pactl("list", "short", "sink-inputs", timeout=2).splitlines():
        parts = line.split()
        if len(parts) >= 2:
            rows.append((parts[0], parts[1]))
    return rows


def _source_volume_percent(name):
    """The first channel percentage of a source, or None."""
    if not name:
        return None
    text = _pactl("get-source-volume", name, timeout=2)
    match = re.search(r"/\s*(\d+)%", text)
    return int(match.group(1)) if match else None


def _amixer(*args, timeout=2):
    """Run one amixer query or set and return its trimmed stdout, or ''."""
    if not shutil.which("amixer"):
        return ""
    try:
        done = subprocess.run(["amixer"] + [str(a) for a in args],
                              stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return ""
    if done.returncode != 0:
        return ""
    return done.stdout.decode("utf-8", "replace").strip()


def alsa_capture_level(device):
    """The card's Capture volume index for an ALSA device like hw:PCH,0, or None."""
    device = str(device or "")
    if not device:
        return None
    card = device.split(",", 1)[0]
    text = _amixer("-D", card, "sget", "Capture")
    match = re.search(r"Capture\s+(\d+)\s+\[", text)
    return int(match.group(1)) if match else None


def alsa_capture_set(device, value):
    """Set an ALSA card's Capture volume index."""
    device = str(device or "")
    if not device:
        return False
    card = device.split(",", 1)[0]
    _amixer("-D", card, "sset", "Capture", str(int(value)))
    return True


class EchoCancel:
    """WebRTC echo cancellation for the machine's own playback.

    PipeWire/PulseAudio's echo-cancel module cancels whatever is played into
    its virtual sink from the microphone. The listener moves the streams on
    the machine's default sink into that virtual sink (the module forwards
    them to the real sink, so sound is unchanged), captures the cancelled
    source, and moves the streams back and unloads the module on stop. A
    marker file lets the next start undo a session that crashed; while it is
    broken the module still forwards audio, so the show is never silenced.
    """

    def __init__(self, log=None):
        self.log = log
        self.module = ""
        self.source = AEC_SOURCE
        self.sink = AEC_SINK
        self.master_sink = ""
        self.master_source = ""
        self.follow_default_source = True
        self.source_volume = None
        self.at = 0.0
        self.sync_at = 0.0

    def active(self):
        return bool(self.module)

    def _desired(self, input_setting="", resolved_input=""):
        """(source master, follow default source, master sink, default source)."""
        if not shutil.which("pactl"):
            return "", True, "", ""
        sources = _pactl_source_names()
        master_sink, default_source = _pactl_defaults()
        if not master_sink or not sources:
            return "", True, master_sink, default_source
        prior = str(resolved_input or "")
        setting = str(input_setting or "")
        source = ""
        if prior and prior in sources:
            source = prior
        elif setting and setting != "engine" and setting in sources:
            source = setting
        follow = not bool(source)
        if not source:
            if default_source and default_source in sources:
                source = default_source
            else:
                candidates = sorted(n for n in sources
                                    if not n.endswith(".monitor"))
                source = candidates[0] if candidates else ""
        return source, follow, master_sink, default_source

    def matches(self, input_setting="", resolved_input=""):
        if not self.active():
            return False
        source, _follow, master_sink, _default = self._desired(
            input_setting, resolved_input)
        if not source or not master_sink:
            return False
        if source != self.master_source or master_sink != self.master_sink:
            return False
        return self.source in _pactl_source_names()

    def _write_marker(self):
        path = aec_state_path()
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump({"module": self.module, "source": self.source,
                           "sink": self.sink,
                           "master_sink": self.master_sink,
                           "master_source": self.master_source,
                           "source_volume": self.source_volume,
                           "at": int(time.time())}, fh)
                fh.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, path)
        except OSError as exc:
            if self.log:
                self.log.debug("could not write the echo-cancel marker: %s", exc)

    def _clear_marker(self):
        try:
            os.unlink(aec_state_path())
        except OSError:
            pass

    def _restore_streams(self, sink, master):
        target = _pactl_defaults()[0] or master
        if not target or not sink:
            return
        by_id, by_name = _pactl_sinks()
        aec_id = by_name.get(sink, "")
        for sid, sink_ref in _pactl_sink_inputs():
            name = by_id.get(sink_ref, sink_ref)
            if name == sink or (aec_id and sink_ref == aec_id):
                _pactl("move-sink-input", sid, target, timeout=2)

    def recover(self):
        """Undo a module and routing a previous daemon left behind."""
        path = aec_state_path()
        data = None
        try:
            with open(path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            data = None
        if not isinstance(data, dict):
            return
        module = str(data.get("module") or "")
        sink = str(data.get("sink") or AEC_SINK)
        master = str(data.get("master_sink") or "")
        source = str(data.get("master_source") or "")
        volume = data.get("source_volume")
        self._restore_streams(sink, master)
        if source and isinstance(volume, int) and volume > 0:
            if source in _pactl_source_names():
                _pactl("set-source-volume", source, "%d%%" % volume, timeout=2)
        if module:
            _pactl("unload-module", module, timeout=3)
        for line in _pactl("list", "short", "modules", timeout=3).splitlines():
            parts = line.split()
            if (len(parts) >= 3 and "module-echo-cancel" in parts[1]
                    and (("source_name=" + AEC_SOURCE) in line
                         or ("sink_name=" + sink) in line)):
                _pactl("unload-module", parts[0], timeout=3)
        self._clear_marker()
        if self.log:
            self.log.info("recovered a previous echo-cancel session")

    def sync_streams(self, force=False):
        """Keep playback streams on the default sink routed as AEC reference."""
        if not self.active():
            return
        now = time.monotonic()
        if not force and now - self.sync_at < 5.0:
            return
        self.sync_at = now
        by_id, by_name = _pactl_sinks()
        aec_id = by_name.get(self.sink, "")
        master_id = by_name.get(self.master_sink, "")
        if not aec_id:
            return
        for sid, sink_ref in _pactl_sink_inputs():
            name = by_id.get(sink_ref, sink_ref)
            if name == self.master_sink or (master_id and sink_ref == master_id):
                _pactl("move-sink-input", sid, self.sink, timeout=2)

    def check(self):
        """Periodic health, default-device and new-stream sync."""
        if not self.active():
            return True
        sink, source = _pactl_defaults()
        if sink and sink != self.master_sink:
            return False
        if (source and self.follow_default_source
                and self.master_source and source != self.master_source):
            return False
        if self.source not in _pactl_source_names():
            return False
        self.sync_streams(force=True)
        return True

    def start(self, input_setting="", resolved_input="", lower_source=True):
        if self.active():
            return True
        self.recover()
        source_master, follow, master_sink, _default = self._desired(
            input_setting, resolved_input)
        if not source_master or not master_sink:
            return False
        out = _pactl(
            "load-module", "module-echo-cancel",
            "use_master_format=1", "aec_method=webrtc",
            "aec_args=" + AEC_ARGS,
            "source_name=" + AEC_SOURCE, "sink_name=" + AEC_SINK,
            "source_master=" + source_master, "sink_master=" + master_sink,
            timeout=5)
        if not out.isdigit():
            if self.log:
                self.log.info("echo cancellation could not start: %s",
                              out or "no answer")
            return False
        self.module = out
        self.source = AEC_SOURCE
        self.sink = AEC_SINK
        self.master_sink = master_sink
        self.master_source = source_master
        self.follow_default_source = follow
        original = (_source_volume_percent(source_master) if lower_source
                    else None)
        self.source_volume = (original if original is not None
                              and original > AEC_MIC_VOLUME else None)
        self.at = time.monotonic()
        self.sync_at = 0.0
        self._write_marker()
        if self.source_volume is not None:
            _pactl("set-source-volume", source_master,
                   "%d%%" % AEC_MIC_VOLUME, timeout=2)
        deadline = time.monotonic() + 2.0
        ready = False
        while time.monotonic() < deadline:
            _by_id, by_name = _pactl_sinks()
            if self.sink in by_name and self.source in _pactl_source_names():
                ready = True
                break
            time.sleep(0.05)
        if not ready:
            if self.log:
                self.log.info("the echo-cancel nodes did not appear; using the monitor filter")
            self.stop()
            return False
        self.sync_streams(force=True)
        if self.log:
            self.log.info("echo cancelling machine audio from %s (module %s)",
                          source_master, self.module)
        return True

    def stop(self):
        if self.active() or self.master_sink:
            self._restore_streams(self.sink, self.master_sink)
            if (self.source_volume is not None and self.master_source
                    and self.master_source in _pactl_source_names()):
                _pactl("set-source-volume", self.master_source,
                       "%d%%" % self.source_volume, timeout=2)
            if self.module:
                _pactl("unload-module", self.module, timeout=3)
        self.module = ""
        self.at = 0.0
        self.sync_at = 0.0
        self.master_sink = ""
        self.master_source = ""
        self.source_volume = None
        self.follow_default_source = True
        self._clear_marker()


def capture_commands(device=""):
    """Every way this machine can write 16 kHz mono s16le PCM to stdout.

    More than one can be installed; a `parec` with no PulseAudio/PipeWire
    server exits at once, so the daemon tries them in order rather than
    trusting `which` alone."""
    cmds = []
    if shutil.which("parec"):
        # Name the stream so the chirp mesh treats it as a house stream it may
        # share rather than a stranger it yields to (ChirpAudio.pm's broker).
        cmd = ["parec", "--client-name=jawn-voice", "--stream-name=jawn-voice",
               "--format=s16le", "--rate=%d" % RATE,
               "--channels=1", "--latency-msec=100"]
        if device:
            cmd.append("--device=" + device)
        cmds.append(cmd)
    if shutil.which("pw-record"):
        cmd = ["pw-record", "--format=s16", "--rate=%d" % RATE,
               "--channels=1"]
        if device:
            cmd += ["--target", device]
        cmds.append(cmd + ["-"])
    if shutil.which("arecord"):
        cmd = ["arecord", "-q", "-t", "raw", "-f", "S16_LE",
               "-r", str(RATE), "-c", "1"]
        if device:
            cmd += ["-D", device]
        cmds.append(cmd)
    return cmds


def capture_command(device=""):
    """The first microphone command for this machine, or None."""
    cmds = capture_commands(device)
    return cmds[0] if cmds else None


def play_commands(rate=RATE, raw=True):
    """Every audio player that can take the reply on stdin, best first."""
    cmds = []
    if shutil.which("pw-play"):
        cmd = ["pw-play", "--channels=1"]
        if raw:
            # pw-play reads a raw stream only with --raw; without it "-" is
            # handed to libsndfile, which calls the PCM a broken audio file.
            cmd += ["--raw", "--format=s16", "--rate=%d" % rate, "-"]
        else:
            cmd += ["-"]
        cmds.append(cmd)
    if shutil.which("paplay"):
        cmd = ["paplay"]
        if raw:
            cmd += ["--raw", "--format=s16le", "--rate=%d" % rate,
                    "--channels=1"]
        cmds.append(cmd)
    if shutil.which("aplay"):
        cmd = ["aplay", "-q"]
        if raw:
            cmd += ["-t", "raw", "-f", "S16_LE", "-r", str(rate), "-c", "1"]
        cmds.append(cmd)
    return cmds


def play_command(rate=RATE, raw=True):
    """The first audio player for this machine, or None."""
    cmds = play_commands(rate, raw=raw)
    return cmds[0] if cmds else None


def play_bytes(data, rate=RATE, raw=True, log=None, cancel=None):
    cmds = play_commands(rate, raw=raw)
    if not cmds:
        if log:
            log.warning("no audio player (pw-play, paplay or aplay) found")
        return False
    for cmd in cmds:
        if cancel is not None and cancel.is_set():
            return False
        returncode = -1
        err = b""
        try:
            # Feed the player from a temporary file rather than a pipe: a large
            # spoken answer would otherwise block the write and delay noticing
            # a new wake word that wants to cut the reply off.
            with tempfile.TemporaryFile() as feed:
                feed.write(data)
                feed.seek(0)
                proc = subprocess.Popen(cmd, stdin=feed,
                                        stdout=subprocess.DEVNULL,
                                        stderr=subprocess.PIPE)
                deadline = time.monotonic() + 120
                while True:
                    if cancel is not None and cancel.is_set():
                        try:
                            proc.terminate()
                            proc.wait(timeout=1)
                        except (OSError, subprocess.SubprocessError):
                            try:
                                proc.kill()
                                proc.wait(timeout=1)
                            except (OSError, subprocess.SubprocessError):
                                pass
                        return False
                    try:
                        returncode = proc.wait(timeout=0.05)
                        break
                    except subprocess.TimeoutExpired:
                        if time.monotonic() >= deadline:
                            try:
                                proc.kill()
                                proc.wait(timeout=1)
                            except (OSError, subprocess.SubprocessError):
                                pass
                            returncode = -1
                            break
                try:
                    if proc.stderr:
                        err = proc.stderr.read()
                except (OSError, ValueError):
                    pass
        except OSError as exc:
            if log:
                log.warning("could not play the reply with %s: %s", cmd[0], exc)
            continue
        if returncode == 0:
            return True
        if log:
            log.warning("%s exited %s: %s", cmd[0], returncode,
                        err.decode("utf-8", "replace").strip())
    return False


class Speaker:
    """Piper on this machine, with espeak as the last resort."""

    def __init__(self, settings, log):
        self.settings = settings
        self.log = log
        self.jawn_dir = core.load_settings().get("jawn_dir") or ""

    def _piper(self):
        for path in (
            os.path.expanduser("~/.local/share/jawnos/piper/piper"),
            shutil.which("piper"),
            os.path.join(self.jawn_dir, "voices", "piper", "piper"),
        ):
            if path and os.access(path, os.X_OK):
                return path
        return None

    def _voice_roots(self):
        return [
            os.path.join(self.jawn_dir, "voices") if self.jawn_dir else "",
            os.path.expanduser("~/.local/share/jawnos/voices"),
        ]

    def _voice_model(self):
        pick = str(self.settings.get("voice") or "").strip()
        if pick.endswith(".onnx") and os.path.isfile(os.path.expanduser(pick)):
            return os.path.expanduser(pick)
        names = []
        if pick:
            names += [pick, "en_US-%s-medium" % pick, "en_US-%s" % pick]
        names.append("en_US-ljspeech-medium")
        for root in self._voice_roots():
            if not root:
                continue
            for name in names:
                path = os.path.join(root, name + ".onnx")
                if os.path.isfile(path):
                    return path
        return ""

    def _model_rate(self, model):
        try:
            with open(model + ".json", "r", encoding="utf-8") as fh:
                meta = json.load(fh)
            rate = int((meta.get("audio") or {}).get("sample_rate") or 0)
            return rate if 4000 < rate < 96000 else 22050
        except (OSError, ValueError, TypeError):
            return 22050

    def speak(self, text, cancel=None):
        said = str(text or "").strip()
        if not said:
            return False
        if cancel is not None and cancel.is_set():
            return False
        piper = self._piper()
        model = self._voice_model()
        if piper and model:
            rate = self._model_rate(model)
            # No -q: the pip wheel's CLI (piper1-gpl) takes unknown options as
            # the text to speak, so -q made it ignore stdin and say "-q" ("Q").
            # The 2023 bundle's only effect from -q was quieter stderr, which
            # this already captures and discards.
            cmd = [piper, "--model", model, "--output_raw"]
            try:
                done = subprocess.run(cmd, input=said.encode("utf-8"),
                                      stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, timeout=60)
            except (OSError, subprocess.SubprocessError) as exc:
                self.log.warning("piper failed: %s", exc)
                done = None
            if done and done.returncode == 0 and done.stdout:
                if cancel is not None and cancel.is_set():
                    return False
                return play_bytes(done.stdout, rate=rate, raw=True,
                                  log=self.log, cancel=cancel)
            if done:
                self.log.warning("piper said: %s",
                                 done.stderr.decode("utf-8", "replace").strip())
        if cancel is not None and cancel.is_set():
            return False
        espeak = shutil.which("espeak-ng") or shutil.which("espeak")
        if espeak:
            try:
                done = subprocess.run([espeak, "--stdout", "-s", "165", said],
                                      stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, timeout=30)
            except (OSError, subprocess.SubprocessError) as exc:
                self.log.warning("espeak failed: %s", exc)
                return False
            if done.returncode == 0 and done.stdout:
                if cancel is not None and cancel.is_set():
                    return False
                return play_bytes(done.stdout, raw=False, log=self.log,
                                  cancel=cancel)
        self.log.warning("no piper voice or espeak available to speak")
        return False


# --------------------------------------------------------------------------
# ducking the room while the question is recorded
# --------------------------------------------------------------------------

class Ducker:
    """Lower the default output for the capture, then put it back.

    A laptop microphone hears the laptop's own speakers. The show/music is
    turned down only while the question is being recorded; the reply is spoken
    at the volume the person had before.
    """

    def __init__(self, log, percent=10):
        self.log = log
        try:
            self.percent = max(0, min(100, int(percent)))
        except (TypeError, ValueError):
            self.percent = 10
        self.saved = None

    def _run(self, *args):
        try:
            return subprocess.run(args, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True,
                                  timeout=3)
        except (OSError, subprocess.SubprocessError):
            return None

    def _pactl_volume(self, sink):
        done = self._run("pactl", "get-sink-volume", sink)
        if not done or done.returncode != 0:
            return None, False
        found = re.search(r"(\d+)%", done.stdout or "")
        volume = int(found.group(1)) if found else None
        mute = self._run("pactl", "get-sink-mute", sink)
        muted = bool(mute and mute.returncode == 0
                     and "yes" in (mute.stdout or "").lower())
        return volume, muted

    def _marker(self, backend, sink, volume, muted):
        try:
            os.makedirs(os.path.dirname(duck_state_path()), exist_ok=True)
            tmp = duck_state_path() + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump({"backend": backend, "sink": sink, "volume": volume,
                           "muted": bool(muted), "at": int(time.time())}, fh)
            os.chmod(tmp, 0o600)
            os.replace(tmp, duck_state_path())
        except OSError:
            pass

    def _clear_marker(self):
        try:
            os.unlink(duck_state_path())
        except OSError:
            pass

    @classmethod
    def recover(cls, log):
        """Put back a volume a crashed daemon left ducked."""
        try:
            with open(duck_state_path(), "r", encoding="utf-8") as fh:
                saved = json.load(fh)
        except (OSError, ValueError):
            return False
        if not isinstance(saved, dict):
            cls._clear_marker(cls)
            return False
        age = time.time() - int(saved.get("at") or 0)
        cls._clear_marker(cls)
        if age > 300:
            return False
        volume = int(saved.get("volume") or 0)
        backend = str(saved.get("backend") or "")
        sink = str(saved.get("sink") or "")
        muted = bool(saved.get("muted"))
        if backend == "pactl" and shutil.which("pactl"):
            subprocess.run(["pactl", "set-sink-volume", sink or "@DEFAULT_SINK@",
                            "%d%%" % volume], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=3)
            if muted:
                subprocess.run(["pactl", "set-sink-mute", sink or "@DEFAULT_SINK@", "1"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=3)
        elif backend == "wpctl" and shutil.which("wpctl"):
            subprocess.run(["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@",
                            "%.2f" % (volume / 100.0)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=3)
            if muted:
                subprocess.run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "1"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=3)
        else:
            return False
        log.info("restored a volume left ducked by an earlier run")
        return True

    def duck(self):
        if self.saved is not None:
            return True
        if shutil.which("pactl"):
            sink = self._run("pactl", "get-default-sink")
            sink = (sink.stdout or "").strip() if sink and sink.returncode == 0 else ""
            sink = sink or "@DEFAULT_SINK@"
            volume, muted = self._pactl_volume(sink)
            if volume is not None:
                target = min(volume, self.percent)
                if target < volume:
                    done = self._run("pactl", "set-sink-volume", sink,
                                     "%d%%" % target)
                    if done and done.returncode == 0:
                        self.saved = ("pactl", sink, volume, muted)
                        self._marker("pactl", sink, volume, muted)
                        self.log.info("ducked %s to %d%% while capturing",
                                      sink, target)
                        return True
                else:
                    self.saved = ("pactl", sink, volume, muted)
                    self._marker("pactl", sink, volume, muted)
                    return True
        if shutil.which("wpctl"):
            done = self._run("wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@")
            if done and done.returncode == 0:
                found = re.search(r"Volume:\s*([0-9.]+)", done.stdout or "")
                if found:
                    volume = max(0, min(100, int(round(float(found.group(1)) * 100))))
                    muted = "[MUTED]" in (done.stdout or "")
                    target = min(volume, self.percent) / 100.0
                    if target < volume / 100.0:
                        setter = self._run("wpctl", "set-volume",
                                           "@DEFAULT_AUDIO_SINK@", "%.2f" % target)
                        if setter and setter.returncode == 0:
                            self.saved = ("wpctl", "", volume, muted)
                            self._marker("wpctl", "", volume, muted)
                            self.log.info("ducked the output to %d%% while capturing",
                                          int(round(target * 100)))
                            return True
                    else:
                        self.saved = ("wpctl", "", volume, muted)
                        self._marker("wpctl", "", volume, muted)
                        return True
        return False

    def restore(self):
        if self.saved is None:
            return
        kind, sink, volume, muted = self.saved
        self.saved = None
        if kind == "pactl":
            self._run("pactl", "set-sink-volume", sink, "%d%%" % volume)
            if muted:
                self._run("pactl", "set-sink-mute", sink, "1")
        else:
            self._run("wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@",
                      "%.2f" % (volume / 100.0))
            if muted:
                self._run("wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "1")
        self._clear_marker()
        self.log.info("restored the output volume")


# --------------------------------------------------------------------------
# the wake gate
# --------------------------------------------------------------------------

class WakeGate:
    """The native helper, spoken to over stdin/stdout."""

    def __init__(self, path, mode, cutoff, log):
        self.path = path
        self.mode = mode
        self.cutoff = cutoff
        self.log = log
        self.proc = None
        self.ready = threading.Event()
        self.events = []
        self.prob = 0
        self._read_thread = None
        self._err_thread = None

    def start(self):
        cmd = [self.path, "--mode", self.mode]
        if self.cutoff is not None:
            cmd += ["--cutoff", "%.3f" % float(self.cutoff)]
        self.proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, bufsize=0)
        self._read_thread = threading.Thread(target=self._read, daemon=True)
        self._read_thread.start()
        self._err_thread = threading.Thread(target=self._drain_errors, daemon=True)
        self._err_thread.start()
        if not self.ready.wait(5.0):
            self.stop()
            raise VoiceError("the wake-word helper did not become ready")
        return True

    def _read(self):
        for raw in self.proc.stdout:
            line = raw.decode("utf-8", "replace").strip()
            if not line:
                continue
            parts = line.split()
            if parts[0] == "READY":
                self.ready.set()
            elif parts[0] == "PROB" and len(parts) > 1:
                try:
                    self.prob = int(parts[1])
                except ValueError:
                    pass
            elif parts[0] == "WAKE" and len(parts) > 1:
                try:
                    self.events.append(int(parts[1]))
                except ValueError:
                    self.events.append(0)
            elif parts[0] == "ERROR":
                self.log.error("wake gate: %s", line[6:])
        self.ready.clear()

    def _drain_errors(self):
        for raw in self.proc.stderr:
            text = raw.decode("utf-8", "replace").strip()
            if text:
                self.log.warning("wake gate: %s", text)

    def feed(self, frame):
        if not self.proc or self.proc.poll() is not None:
            return False
        try:
            self.proc.stdin.write(frame)
            return True
        except (OSError, ValueError):
            return False

    def alive(self):
        return bool(self.proc and self.proc.poll() is None)

    def stop(self):
        proc = self.proc
        self.proc = None
        if not proc:
            return
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except (OSError, subprocess.SubprocessError):
            try:
                proc.kill()
            except OSError:
                pass


# --------------------------------------------------------------------------
# the daemon
# --------------------------------------------------------------------------

class Daemon:
    def __init__(self, log=None):
        self.log = log or logging.getLogger("jawnos.voice")
        self.stop_event = threading.Event()
        self.settings = load_settings()
        self.client = usage.ManagerClient(logger=self.log)
        self.gate = None
        self.mic = None
        self.floor = None
        self.level_smooth = None
        self.pre_roll = []
        # Rolling provisional reads while a question is captured: the same
        # listen route the browser uses, marked provisional, so the words reach
        # the floating Jawn while the person is still talking instead of only
        # after the clip ends.
        self.partial_client = None
        self.partial_lock = threading.Lock()
        self.partial_inflight = False
        self.partial_pending = None
        self.partial_text = ""
        self.partial_audio_s = 0.0
        self.partial_done_at = 0.0
        self.partial_next_at = 0.0
        self.partial_tail = False
        # Optional local tinyasr streaming partials: a persistent session paints
        # the bubble faster than the rolling HTTP read; without an installed
        # tinyasr tree or if the stream fails, the HTTP read carries on.
        self.tiny_stream = None
        self.tiny_paths = None
        self.tiny_disabled_until = 0.0
        # A read belongs to the capture it was taken from; a slow answer must
        # not paint words from one question into the next one's bubble.
        self.capture_seq = 0
        self.speech_run = 0
        self.capture = None
        self.capture_reason = ""
        self.claim_client = None
        self.claim_state = "idle"
        self.claim_result = None
        self.claim_gen = 0
        self.claim_wait_finish = False
        self.capture_started = 0.0
        self.capture_speech = False
        self.capture_silence = 0.0
        self.busy = False
        self.speaking = False
        self.turn_seq = 0
        self.speak_cancel = None
        self.speech_kinds = dict(SPEECH_DEFAULT_KINDS)
        self.mute_token = read_mute_token()
        self.mute_checked = 0.0
        self.mute_client = None
        self.follow_until = 0.0
        self.follow_not_before = 0.0
        self.conversation = "help"
        self.conversation_active = False
        self.last_turn = 0.0
        self.last_reply = ""
        self.model = ""
        self.model_at = 0.0
        self.settings_mtime = self._settings_mtime()
        self.announced = False
        self.notified_on = False
        self.ducker = None
        self.duck_started = 0.0
        self.resolved_input = ""
        self.engine = {}
        self.engine_at = 0.0
        self.monitor = None
        self._monitor_buf = b""
        self.monitor_queue = deque(maxlen=24)
        self.monitor_last = None
        self.monitor_failed = False
        self.machine_filter = MachineAudioFilter(self.log)
        self.aec = EchoCancel(self.log)
        self.engine_aec = False
        self.engine_mic_gain = None
        self.aec_check_at = 0.0
        self.mic_source_at = 0.0
        self.gate_audio_at = 0.0
        self.state_at = 0.0
        self.state = {
            "ok": True, "running": False, "enabled": False, "mode": "",
            "input": "", "input_setting": "", "gate_ready": False,
            "listening": False, "prob": 0, "engine": {},
            "last_wake": 0, "last_heard": "", "last_reply": "", "error": "",
            "error_at": 0,
        }
        self._lock = threading.Lock()

    # ---- lifecycle -------------------------------------------------------

    def _settings_mtime(self):
        try:
            return os.path.getmtime(settings_path())
        except OSError:
            return 0.0

    def _reload(self):
        self.settings = load_settings()
        self.settings_mtime = self._settings_mtime()
        if self.settings.get("enabled"):
            self.log.info("voice listener on (%s)",
                          MODES.get(self.settings.get("mode"), self.settings.get("mode")))
        else:
            self.log.info("voice listener off")

    def _publish(self, **changes):
        """Write the state the Sound app and taskbar read."""
        if "error" in changes:
            # A fresh failure gets a timestamp so the ring can turn red for a
            # few seconds and then settle back on its own.
            text = str(changes.get("error") or "").strip()
            changes["error_at"] = time.time() if text else 0
        self.state.update(changes)
        self.state.update({
            "ok": True,
            "running": True,
            "pid": os.getpid(),
            "enabled": bool(self.settings.get("enabled")),
            "mode": str(self.settings.get("mode") or ""),
            "input": self.resolved_input,
            "input_setting": str(self.settings.get("input") or ""),
            "gate_ready": bool(self.gate and self.gate.alive()),
            "listening": bool(self.settings.get("enabled")
                              and self.gate and self.gate.alive()),
            "prob": self.gate.prob if self.gate else 0,
            "engine": self.engine or {},
            "busy": bool(self.busy),
            "capturing": self.capture is not None,
            "speaking": bool(self.speaking),
            "conversation_active": bool(self.conversation_active),
            "filter": ("echo" if self._echo_active()
                       else ("monitor" if self.monitor else "")),
        })
        try:
            self.state = write_state(self.state)
        except OSError as exc:
            self.log.debug("could not write the voice state: %s", exc)

    def run(self):
        for sig in (signal.SIGTERM, signal.SIGINT):
            try:
                signal.signal(sig, lambda *_: self.stop_event.set())
            except (OSError, ValueError):
                pass
        # The listener is part of the desktop-app session. The app's marker is
        # written before this process starts; if that pid goes away, the
        # microphone must not outlive it.
        threading.Thread(target=self._watch_desktop, daemon=True).start()
        self.log.info("voice daemon starting")
        Ducker.recover(self.log)
        self.aec.recover()
        self._engine_mic_recover()
        self._publish(running=True, error="")
        while not self.stop_event.is_set():
            if not self.settings.get("enabled"):
                self._stop_aec()
                self._close_audio()
                if self.notified_on:
                    self.notified_on = False
                    self._notice("off", "Jawn is not listening.", persistent=False)
                self._publish(gate_ready=False, listening=False,
                              enabled=False, error="")
                if not self._wait(1.0):
                    break
                continue
            try:
                self._ensure_audio()
                self._loop()
                self._close_audio()
                if not self._wait(0.5):
                    break
            except VoiceError as exc:
                self.log.error("%s", exc)
                self._notice("error", str(exc), persistent=True)
                self._publish(error=str(exc), gate_ready=False, listening=False)
                self._close_audio()
                if not self._wait(3.0):
                    break
            except Exception as exc:
                self.log.exception("voice daemon stumbled; restarting the audio")
                self._notice("error", str(exc), persistent=False)
                self._publish(error=str(exc), gate_ready=False, listening=False)
                self._close_audio()
                if not self._wait(3.0):
                    break
        self._unduck()
        self._stop_aec()
        self._close_audio()
        self._publish(running=False, listening=False, gate_ready=False)
        if self.notified_on:
            self.notified_on = False
            self._notice("off", "Jawn is not listening.", persistent=False)
        self.log.info("voice daemon stopped")

    def _watch_desktop(self):
        """Stop when the desktop app that owns this session is gone."""
        while not self.stop_event.wait(2.0):
            if session.app_left():
                self.log.info("the desktop app left; stopping the voice listener")
                self.stop_event.set()
                return

    def _wait(self, seconds):
        """Sleep a little, reloading the setting so enable/disable is live."""
        if self.stop_event.wait(seconds * 0.25):
            return False
        if self._settings_mtime() != self.settings_mtime:
            self._reload()
        if self.stop_event.wait(seconds * 0.75):
            return False
        return True

    def _open_microphone(self, device):
        candidates = capture_commands(device)
        if not candidates:
            return False, ("no microphone tool found (install pipewire-utils, "
                           "pulseaudio-utils or alsa-utils)")
        for cmd in candidates:
            self.log.info("listening on %s", cmd[0])
            mic = subprocess.Popen(
                cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                bufsize=0)
            try:
                ready, _, _ = select.select([mic.stdout], [], [], 1.5)
            except (OSError, ValueError):
                ready = []
            if ready:
                # A `parec` with no server writes nothing and exits; give
                # the status a beat to settle before trusting the handle.
                time.sleep(0.02)
            if ready and mic.poll() is None:
                self.mic = mic
                threading.Thread(target=self._drain_mic_errors,
                                 daemon=True).start()
                return True, ""
            self.log.warning("%s produced no audio; trying the next input",
                             cmd[0])
            try:
                mic.terminate()
                mic.wait(timeout=2)
            except (OSError, subprocess.SubprocessError):
                mic.kill()
        return False, ("no microphone produced audio; check the input setting "
                       "(`jawnosctl voice status`)")

    def _echo_active(self):
        """True when this listener's microphone is already echo-cancelled.

        Either the PipeWire module owns the canceller or the managed engine
        published an AEC source; both mean no monitor fallback and the echo
        residue gate.
        """
        return bool(self.aec.active() or self.engine_aec)

    def _ensure_aec(self):
        self.engine_aec = False
        if not self.settings.get("filter_machine", True):
            self._stop_aec()
            return
        engine_aec = (str(self.engine.get("aec_node") or "")
                      if self.resolved_input
                      == str(self.engine.get("aec_node") or "") else "")
        if engine_aec:
            self.engine_aec = True
            self._engine_mic_lower(str(self.engine.get("input") or ""))
            setting = self.settings.get("input") or ""
            # The engine's canceller already removes most of its own output.
            # A WebRTC stage over its cleaned source removes the residual echo
            # the fast room filter leaves, so a song's speech cannot wake the
            # gate; the engine has already lowered the microphone, so this
            # stage does not lower the source again.
            if (self.aec.active()
                    and self.aec.matches(setting, self.resolved_input)):
                self.log.info("listening through the engine's echo-cancelled microphone (WebRTC residual stage)")
                return
            if self.aec.active():
                self.aec.stop()
            if self.aec.start(setting, self.resolved_input, lower_source=False):
                self.log.info("listening through the engine's echo-cancelled microphone (WebRTC residual stage)")
            else:
                self.log.info("listening through the engine's echo-cancelled microphone")
            return
        self._engine_mic_restore()
        setting = self.settings.get("input") or ""
        if self.aec.active() and self.aec.matches(setting, self.resolved_input):
            return
        if self.aec.active():
            self._stop_aec()
        if self.aec.start(setting, self.resolved_input):
            self.log.info("listening through the echo-cancelled microphone")
        else:
            self.log.info("echo cancellation unavailable; using the monitor envelope filter")

    def _engine_mic_lower(self, node):
        """Hold the engine's microphone source at the same low gain the module
        path uses, so a loud speaker cannot clip the captured echo before the
        canceller sees it. Restored by `_engine_mic_restore` on stop."""
        if not node:
            self._engine_alsa_mic_lower()
            return
        if (self.engine_mic_gain and self.engine_mic_gain[0] == "node"
                and self.engine_mic_gain[1] == node):
            return
        self._engine_mic_restore()
        original = _source_volume_percent(node)
        if original is not None and original > AEC_MIC_VOLUME:
            self._write_engine_mic_state({"kind": "node", "node": node,
                                          "source_volume": original})
            _pactl("set-source-volume", node, "%d%%" % AEC_MIC_VOLUME, timeout=2)
            self.engine_mic_gain = ("node", node, original)

    def _engine_alsa_mic_lower(self):
        """The ALSA card has no PipeWire source volume to lower: hold its own
        Capture control at the same lower gain, or a loud speaker clips the
        hardware capture and the Rust canceller cannot remove the echo."""
        if str(self.engine.get("backend") or "") != "alsa":
            return
        device = str(self.engine.get("device") or "")
        if not device:
            return
        if (self.engine_mic_gain and self.engine_mic_gain[0] == "card"
                and self.engine_mic_gain[1] == device):
            return
        self._engine_mic_restore()
        original = alsa_capture_level(device)
        if original is None or original <= 0:
            return
        target = max(ALSA_AEC_CAPTURE_FLOOR,
                     original - ALSA_AEC_CAPTURE_STEPS)
        if target >= original:
            return
        self._write_engine_mic_state({"kind": "card", "device": device,
                                      "capture": original})
        alsa_capture_set(device, target)
        self.engine_mic_gain = ("card", device, original)

    def _write_engine_mic_state(self, data):
        path = engine_mic_state_path()
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(data, fh)
                fh.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, path)
        except OSError:
            pass

    def _engine_mic_restore(self):
        if not self.engine_mic_gain:
            return
        kind, key, original = self.engine_mic_gain
        self.engine_mic_gain = None
        if kind == "node":
            if key in _pactl_source_names():
                _pactl("set-source-volume", key, "%d%%" % original, timeout=2)
        elif kind == "card":
            alsa_capture_set(key, original)
        try:
            os.unlink(engine_mic_state_path())
        except OSError:
            pass

    def _engine_mic_recover(self):
        """Undo a lowered engine microphone a crashed listener left behind."""
        path = engine_mic_state_path()
        data = None
        try:
            with open(path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            data = None
        if isinstance(data, dict):
            if str(data.get("kind") or "") == "card":
                device = str(data.get("device") or "")
                capture = data.get("capture")
                if device and isinstance(capture, int) and capture > 0:
                    alsa_capture_set(device, capture)
            else:
                node = str(data.get("node") or "")
                volume = data.get("source_volume")
                if node and isinstance(volume, int) and volume > 0:
                    if node in _pactl_source_names():
                        _pactl("set-source-volume", node, "%d%%" % volume, timeout=2)
        try:
            os.unlink(path)
        except OSError:
            pass

    def _stop_aec(self):
        self.engine_aec = False
        self._engine_mic_restore()
        if self.aec.active():
            self.aec.stop()
            self.log.info("echo cancellation stopped; audio routing restored")

    def _reopen_if_mic_moved(self, now):
        """Reopen the capture when the sound server moved it to another source.

        A source that disappears (the engine unloading and recreating its
        `jawn_voice_aec` sink on a backend change or restart) makes PipeWire
        move the running `parec` stream to the default source; the handle stays
        alive and delivers that source's silence, so the wake gate stays armed
        but deaf. Reopen the capture on the source the settings resolve to.
        """
        if now - self.mic_source_at < MIC_SOURCE_CHECK_SECONDS:
            return False
        self.mic_source_at = now
        expected = str((self.aec.source if self.aec.active()
                        else self.resolved_input) or "")
        if not expected or expected == "@DEFAULT_SOURCE@":
            return False
        actual = capture_stream_source("jawn-voice")
        if not actual or actual == expected:
            return False
        self.log.warning("the microphone stream moved to %s; reopening %s",
                         actual, expected)
        self._close_audio()
        return True

    def _ensure_audio(self):
        if self.mic is not None and self.mic.poll() is not None:
            self.mic = None
        if self.mic is None:
            status = audio_engine_status()
            if engine_usable(status):
                self.engine = engine_summary(status)
            self.engine_at = time.monotonic()
            self.resolved_input = resolve_input(self.settings, self.engine)
            self._ensure_aec()
            device = self.aec.source if self.aec.active() else self.resolved_input
            ok, error = self._open_microphone(device)
            if not ok and self.aec.active():
                self.log.warning(
                    "the echo-cancelled source did not open (%s); falling back "
                    "to the microphone", error)
                self._stop_aec()
                ok, error = self._open_microphone(self.resolved_input)
            if not ok and self.engine_aec:
                self.log.warning(
                    "the engine's echo-cancelled source did not open (%s); "
                    "falling back to the module canceller", error)
                self.engine_aec = False
                self.engine = dict(self.engine)
                self.engine["aec"] = False
                self.engine["aec_node"] = ""
                self.resolved_input = str(self.engine.get("input") or "")
                self._ensure_aec()
                device = (self.aec.source if self.aec.active()
                          else self.resolved_input)
                ok, error = self._open_microphone(device)
            if not ok:
                raise VoiceError(error)
        if self.gate is None or not self.gate.alive():
            if self.gate is not None:
                self.gate.stop()
                self.gate = None
            path = helper_path()
            if not os.access(path, os.X_OK):
                raise VoiceError(
                    "the wake-word helper is not built; run "
                    "`jawnosctl voice build`")
            cutoff = self.settings.get("cutoff")
            self.gate = WakeGate(path, self.settings.get("mode", "hey_jawn"),
                                 cutoff, self.log)
            self.gate.start()
            self.log.info("wake gate ready (%s, input %s)",
                          self.settings.get("mode"),
                          self.resolved_input or "(system default)")
            self._publish(gate_ready=True, listening=True, error="")
            if not self.announced:
                self.announced = True
                self.notified_on = True
                self._notice("listening", 'Listening for "%s".' % MODES.get(
                    self.settings.get("mode"), "the wake word"), persistent=True)
        if self._echo_active():
            self._close_monitor()
        elif self.settings.get("filter_machine", True):
            self._ensure_monitor()

    def _ensure_monitor(self):
        if not self.settings.get("filter_machine", True):
            self._close_monitor()
            return
        if self.monitor is not None and self.monitor.poll() is not None:
            self.monitor = None
        if self.monitor is not None:
            return
        device = monitor_device()
        if not device:
            self.monitor_failed = True
            self.log.info("no machine-output monitor found; machine audio is not filtered")
            return
        for cmd in monitor_commands(device):
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, bufsize=0)
            try:
                ready, _, _ = select.select([proc.stdout], [], [], 1.0)
            except (OSError, ValueError):
                ready = []
            if ready and proc.poll() is None:
                self.monitor = proc
                self._monitor_buf = b""
                self.monitor_queue.clear()
                self.monitor_last = None
                self.machine_filter.reset()
                self.log.info("filtering machine audio from %s", device)
                return
            try:
                proc.terminate()
                proc.wait(timeout=2)
            except (OSError, subprocess.SubprocessError):
                try:
                    proc.kill()
                except OSError:
                    pass
        self.monitor_failed = True
        self.log.info("the machine-output monitor could not be opened; machine audio is not filtered")

    def _close_monitor(self):
        mon, self.monitor = self.monitor, None
        self._monitor_buf = b""
        self.monitor_queue.clear()
        self.monitor_last = None
        self.monitor_failed = False
        self.machine_filter.reset()
        if mon:
            try:
                mon.terminate()
                mon.wait(timeout=2)
            except (OSError, subprocess.SubprocessError):
                try:
                    mon.kill()
                except OSError:
                    pass

    def _drain_mic_errors(self):
        mic = self.mic
        if not mic or not mic.stderr:
            return
        for raw in mic.stderr:
            text = raw.decode("utf-8", "replace").strip()
            if text:
                self.log.debug("mic: %s", text)

    def _close_audio(self):
        self._unduck()
        gate, self.gate = self.gate, None
        if gate:
            gate.stop()
        self._close_monitor()
        mic, self.mic = self.mic, None
        if mic:
            try:
                mic.terminate()
                mic.wait(timeout=2)
            except (OSError, subprocess.SubprocessError):
                try:
                    mic.kill()
                except OSError:
                    pass
        if self.state.get("gate_ready"):
            self._publish(gate_ready=False, listening=False)

    # ---- the frame loop --------------------------------------------------

    def _loop(self):
        buf = b""
        while not self.stop_event.is_set():
            if not self.settings.get("enabled"):
                return
            if self._settings_mtime() != self.settings_mtime:
                before = (self.settings.get("mode"), self.settings.get("input"),
                          self.settings.get("cutoff"), self.settings.get("enabled"),
                          self.settings.get("filter_machine"))
                self._reload()
                after = (self.settings.get("mode"), self.settings.get("input"),
                         self.settings.get("cutoff"), self.settings.get("enabled"),
                         self.settings.get("filter_machine"))
                if before != after:
                    self._close_audio()
                    return
            if self.gate is None or not self.gate.alive():
                self.log.warning("the wake gate stopped; restarting it")
                return
            now = time.monotonic()
            if now - self.mute_checked >= 0.2:
                self.mute_checked = now
                self._poll_mute_signal()
            if now - self.state_at >= 5.0:
                self.state_at = now
                self._publish()
            if self.aec.active() and now - self.aec_check_at >= 5.0:
                self.aec_check_at = now
                if not self.aec.check():
                    self.log.info("the echo-cancel route changed; reopening audio")
                    self._close_audio()
                    return
            if (str(self.settings.get("input") or "") in ("", "engine")
                    and now - self.engine_at >= 5.0):
                self.engine_at = now
                status = audio_engine_status()
                if engine_usable(status):
                    summary = engine_summary(status)
                    node = resolve_input(self.settings, summary)
                    want_aec = (bool(summary.get("aec"))
                                if self.settings.get("filter_machine", True)
                                else False)
                    had_aec = bool(self.engine.get("aec"))
                    if node != self.resolved_input or want_aec != had_aec:
                        self.log.info("the engine's input changed to %s; reopening the mic",
                                      node or "(system default)")
                        self.engine = summary
                        self._close_audio()
                        return
                    self.engine = summary
            if self._reopen_if_mic_moved(now):
                return
            fds = [self.mic.stdout]
            if self.monitor is not None:
                if self.monitor.poll() is not None:
                    self.log.warning("the machine-output monitor ended; filtering stops")
                    self._close_monitor()
                    self.monitor_failed = True
                else:
                    fds.append(self.monitor.stdout)
            try:
                ready, _, _ = select.select(fds, [], [], 0.5)
            except (OSError, ValueError):
                return
            if not ready:
                if self.stop_event.is_set():
                    return
                continue
            if (self.monitor is not None
                    and self.monitor.stdout in ready):
                self._read_monitor()
            if self.mic.stdout not in ready:
                continue
            try:
                chunk = os.read(self.mic.stdout.fileno(), FRAME_BYTES - len(buf))
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EINTR):
                    continue
                self.log.warning("microphone read failed: %s", exc)
                return
            if not chunk:
                self.log.warning("the microphone stream ended")
                return
            buf += chunk
            if len(buf) < FRAME_BYTES:
                continue
            frame, buf = buf[:FRAME_BYTES], buf[FRAME_BYTES:]
            mon_frame = None
            if self.monitor_queue:
                mon_frame = self.monitor_queue.popleft()
                self.monitor_last = mon_frame
            else:
                mon_frame = self.monitor_last
            self._on_frame(frame, mon_frame)

    def _read_monitor(self):
        """Read ready monitor bytes and queue whole 10 ms frames."""
        mon = self.monitor
        if mon is None:
            return
        try:
            chunk = os.read(mon.stdout.fileno(), FRAME_BYTES)
        except OSError as exc:
            if exc.errno in (errno.EAGAIN, errno.EINTR):
                return
            self.log.warning("machine-output monitor read failed: %s", exc)
            self._close_monitor()
            self.monitor_failed = True
            return
        if not chunk:
            self._close_monitor()
            self.monitor_failed = True
            return
        self._monitor_buf += chunk
        while len(self._monitor_buf) >= FRAME_BYTES:
            self.monitor_queue.append(self._monitor_buf[:FRAME_BYTES])
            self._monitor_buf = self._monitor_buf[FRAME_BYTES:]
        if len(self._monitor_buf) > FRAME_BYTES * 8:
            self._monitor_buf = self._monitor_buf[-FRAME_BYTES:]

    def _on_frame(self, frame, mon_frame=None):
        # A claim that resolved in its worker thread is applied here, on the
        # audio loop, so the capture state and the duck stay single-threaded.
        pending_claim = self.claim_result
        if pending_claim is not None:
            self.claim_result = None
            decision, answer, gen = pending_claim
            self._apply_claim(decision, answer, gen)
        # A capture or a turn that has wedged must not leave the show quiet.
        if self.ducker is not None and time.monotonic() - self.duck_started > 25.0:
            self.log.warning("the capture overran; putting the volume back")
            self._unduck()
        suppressed = False
        echo_active = self._echo_active()
        # The output-monitor envelope filter is the no-canceller fallback.
        # When an echo canceller owns this microphone (the jawn-audio engine's
        # AEC node or the WebRTC module) it must not run on top of that cleaned
        # source: a late or stale monitor frame while music plays would classify
        # the canceller's residual as machine-only and silence the wake gate for
        # the whole song. The echo-active residue gate below is that path.
        if (mon_frame is not None
                and self.settings.get("filter_machine", True)
                and not echo_active):
            suppressed = self.machine_filter.feed(frame, mon_frame)
        elif echo_active and self.capture is None:
            # The echo canceller leaves a quiet residual of the show; the VAD
            # feature front-end normalises that residue to full scale, so keep
            # anything under the room/echo floor out of the gate and pre-roll.
            # Once a capture is open the person's speech is the clip: zeroing
            # its quiet syllables corrupts the transcript and the endpoint (the
            # canceller already removes the show).
            floor = self.floor if self.floor is not None else 0.0
            threshold = max(60.0, floor * 3.0)
            suppressed = speech_rms(frame) < threshold
        heard_frame = SILENCE_FRAME if suppressed else frame
        level = self._audio_level(heard_frame)
        self._learn_floor(level)
        self._remember(heard_frame)
        if self.gate:
            if not suppressed:
                self.gate_audio_at = time.monotonic()
            self.gate.feed(heard_frame)
            if self.gate.events:
                probs = list(self.gate.events)
                self.gate.events.clear()
                stale = (suppressed and time.monotonic() - self.gate_audio_at
                         > WAKE_EVENT_WINDOW)
                if stale:
                    # The event belongs to audio fed before the level gate
                    # closed, which only the show's own residue does; the
                    # helper's WAKE line lags the phrase by a few frames.
                    pass
                elif str(self.settings.get("mode") or "") == "vad" and self.speaking:
                    # Any-speech mode would hear its own reply; wait until the
                    # words finish instead of interrupting itself.
                    pass
                elif self.capture is None:
                    # A fresh wake word supersedes a turn still thinking or a
                    # reply already playing: stop it and listen for the new
                    # command at once. The mute request also stops a reply the
                    # server or the page is speaking.
                    self._request_speech_mute()
                    if self.busy or self.speaking:
                        self._interrupt_turn()
                    peak = max(probs) if probs else self.gate.prob
                    self._start_wake_capture(peak)
                    return
        if self.capture is not None:
            self._capture_frame(frame, level, suppressed=suppressed)
            return
        if self.busy or self.speaking:
            return
        now = time.monotonic()
        if self.conversation_active and now - self.last_turn > self._conversation_seconds():
            self.conversation_active = False
        if self.follow_until and now < self.follow_until and now >= self.follow_not_before:
            if self._speech(level):
                self.speech_run += 1
                if self.speech_run >= 5:
                    self._start_capture("follow")
            else:
                self.speech_run = 0
        else:
            self.speech_run = 0
        if self.follow_until and now >= self.follow_until:
            self.follow_until = 0.0

    def _conversation_seconds(self):
        try:
            return max(60, int(self.settings.get("conversation_minutes") or 5) * 60)
        except (TypeError, ValueError):
            return 300

    def _audio_level(self, frame):
        """The high-pass level, smoothed over about 30 ms of frames."""
        instant = speech_rms(frame)
        if self.level_smooth is None:
            self.level_smooth = instant
        else:
            self.level_smooth += (instant - self.level_smooth) * 0.3
        return self.level_smooth

    def _learn_floor(self, level):
        if self.capture is not None or self.busy or self.speaking:
            return
        if self.floor is None:
            self.floor = float(level)
        elif level < self.floor:
            # Follow a quieter room on a short lag, not one quiet frame: a
            # single gap in media or a microphone dropout used to drop the
            # threshold below the hum and keep every later capture to the max.
            self.floor += (level - self.floor) * 0.05
        else:
            self.floor += (level - self.floor) * 0.005

    def _speech(self, level):
        floor = self.floor if self.floor is not None else 0.0
        if self._echo_active():
            # The echo-cancelled microphone runs at a lower gain so a loud
            # speaker cannot clip it; the residual is gated out anyway, so the
            # endpoint threshold must follow the quieter voice or a sentence
            # gets cut off between syllables.
            return level > floor + max(150.0, floor * 2.0)
        return level > floor + max(900.0, floor * 1.5)

    def _remember(self, frame):
        # The gate fires on a five-window average, roughly half a second after
        # the phrase starts; half a second of pre-roll then cut the opening
        # words (and the phrase itself, which whisper read as "Q"). A little
        # over a second carries the whole "Hey Jawn" and a command said in the
        # same breath, and the phrase is stripped after the read.
        self.pre_roll.append(frame)
        if len(self.pre_roll) > 120:
            del self.pre_roll[:-120]

    # ---- capture and endpointing ----------------------------------------

    def _claim_client(self):
        # Its own client: a claim must not wait behind a slow turn or a rolling
        # read (ManagerClient serializes on one lock).
        if self.claim_client is None:
            self.claim_client = usage.ManagerClient(logger=self.log)
        return self.claim_client

    def _start_wake_capture(self, prob):
        # Record and show the listening ring at once (the pre-roll already holds
        # the phrase and the first command word); the claim runs in its own
        # thread and a yield cancels the capture and puts the room back.
        self._start_capture_buffer("wake")
        self._announce_capture()
        self.claim_gen += 1
        gen = self.claim_gen
        self.claim_state = "pending"
        self.claim_result = None
        self.claim_wait_finish = False
        level = self.level_smooth if self.level_smooth is not None else 0.0
        floor = self.floor if self.floor is not None else 0.0
        threading.Thread(target=self._claim_wake,
                         args=(gen, prob, level, floor), daemon=True).start()

    def _claim_wake(self, gen, prob, level, floor):
        confidence = max(0.0, min(1.0, float(prob or 0) / 255.0))
        snr = 0.0
        try:
            if floor and floor > 0:
                snr = max(0.0, min(50.0, float(level) / float(floor)))
        except (TypeError, ValueError, ZeroDivisionError):
            snr = 0.0
        form = {
            "action": "claim",
            "device": desktop_device_id(),
            "kind": "desktop",
            "group": "",
            "onset_ms": str(int(time.time() * 1000)),
            "confidence": "%.3f" % confidence,
            "snr": "%.2f" % snr,
            "ui_focused": "1" if ui_focused() else "0",
            "preference": str(self.settings.get("preference") or "auto"),
            "transport": "http",
        }
        decision = "go"
        answer = {}
        try:
            # The listening feedback is already up; a slow hub must not hold the
            # turn, so give up after a beat and proceed optimistically (the ask
            # route and the ingest guard catch a duplicate).
            found = self._claim_client().post_form(
                "/manager/sound/wake/claim", form, timeout=1.5)
            if isinstance(found, dict):
                answer = found
                if str(found.get("decision") or "") == "yield":
                    decision = "yield"
        except Exception as exc:
            self.log.debug("claim failed; proceeding locally: %s", exc)
        self.claim_result = (decision, answer, gen)

    def _apply_claim(self, decision, answer, gen):
        if gen != self.claim_gen or self.capture is None:
            return
        if decision == "yield":
            self.claim_state = "yielded"
            self.log.info("wake yielded to %s",
                          (answer or {}).get("holder") or "another listener")
            self.claim_wait_finish = False
            self._cancel_capture()
            return
        self.claim_state = "granted"
        if self.claim_wait_finish:
            self.claim_wait_finish = False
            self._finish_capture()

    def _start_capture_buffer(self, reason):
        self.capture = bytearray()
        for frame in self.pre_roll:
            self.capture.extend(frame)
        self.capture_reason = reason
        self.capture_started = time.monotonic()
        self.capture_speech = False
        self.capture_silence = 0.0
        # The wake phrase rides in the pre-roll; any-speech (vad) and follow-up
        # captures have no phrase to wait out, so a short command counts at once.
        vad = str(self.settings.get("mode") or "") == "vad"
        grace = 0.9 if reason == "wake" and not vad else 0.0
        self.capture_phrase_until = self.capture_started + grace
        self.speech_run = 0
        self.follow_until = 0.0
        with self.partial_lock:
            self.partial_pending = None
            self.partial_text = ""
            self.partial_audio_s = 0.0
            self.partial_done_at = 0.0
            self.capture_seq += 1
        self.partial_next_at = self.capture_started + (0.45 if grace == 0.0 else 0.9)
        self.partial_tail = False
        self.log.info("capture started (%s)", reason)

    def _announce_capture(self):
        self._duck()
        self._notice("wake", "Listening…", persistent=True)
        self._publish(last_wake=int(time.time()), error="")

    def _fail(self, message):
        """A listen that heard nothing, or an error: the ring turns red."""
        text = str(message or "I did not catch that.").strip()
        if not text:
            text = "I did not catch that."
        self.log.info("listen failed: %s", text)
        self._publish(error=text)
        self._notice("error", text, persistent=False)

    def _cancel_capture(self, error=""):
        self.capture = None
        self.capture_reason = ""
        self._tiny_stream_stop()
        with self.partial_lock:
            self.partial_pending = None
        self._unduck()
        if error:
            self._fail(error)
        else:
            self._notice("listening", 'Listening for "%s".' % MODES.get(
                self.settings.get("mode"), "the wake word"), persistent=True)
        self._publish()

    def _start_capture(self, reason):
        self._start_capture_buffer(reason)
        self.claim_state = "granted"
        self._announce_capture()

    def _capture_frame(self, frame, level, suppressed=False):
        if self.claim_wait_finish:
            return
        self.capture.extend(SILENCE_FRAME if suppressed else frame)
        now = time.monotonic()
        elapsed = now - self.capture_started
        # The wake phrase itself rides in the pre-roll. Give its tail a moment
        # to pass before counting speech, or "hey jawn" alone would look like a
        # command and the pause before the real question would end the clip.
        # Any-speech and follow-up captures have no phrase and count immediately.
        if now >= self.capture_phrase_until:
            if self._speech(level):
                self.capture_speech = True
                self.capture_silence = 0.0
                # A breath mid-sentence is not the pause that ends the turn:
                # the next pause gets its own whole-clip read.
                self.partial_tail = False
            else:
                self.capture_silence += FRAME_MS / 1000.0
        silence = max(200, int(self.settings.get("silence_ms") or 1000)) / 1000.0
        longest = max(2000, int(self.settings.get("max_utterance_ms") or 12000)) / 1000.0
        self._tiny_feed(SILENCE_FRAME if suppressed else frame)
        if self.capture_speech:
            if not self.partial_inflight and now >= self.partial_next_at:
                self._partial_kick(self.capture)
                self.partial_next_at = now + 1.25
            # The pause that will end the turn is also the best moment to read
            # the whole thing: every word is in and the endpoint is still
            # waiting out its silence, so this read can stand as the turn's own
            # text. It fires before the endpoint whatever the silence setting.
            tail_at = min(0.30, max(0.10, silence * 0.35))
            if self.capture_silence >= tail_at and not self.partial_tail:
                self.partial_tail = True
                self._partial_kick(self.capture, tail=True)
        if self.capture_speech and self.capture_silence >= silence:
            self._finish_capture()
        elif elapsed >= longest:
            self._finish_capture()
        elif not self.capture_speech and elapsed >= 2.5:
            if self.claim_state == "pending":
                self.claim_wait_finish = True
                return
            self.log.info("no speech after the gate; dropping the capture")
            self._cancel_capture("I did not hear anything.")

    def _tiny_stream_start(self):
        if self.tiny_stream is not None or time.monotonic() < self.tiny_disabled_until:
            return
        if self.tiny_paths is None:
            self.tiny_paths = tinyasr_stream_paths() or {}
        paths = self.tiny_paths
        if not paths:
            return
        cmd = [sys.executable or "python3", paths["streamer"], "--pcm-stdin",
               "--rate", str(RATE), "--bin", paths["bin"],
               "--model", paths["model"], "--vad", paths["vad"],
               "--lang", paths["lang"], "--threads", "2"]
        if paths.get("para"):
            cmd += ["--para", paths["para"]]
        try:
            proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, bufsize=0)
        except Exception as exc:
            self.log.debug("tinyasr stream start failed: %s", exc)
            self.tiny_disabled_until = time.monotonic() + 300.0
            return
        seq = self.capture_seq
        self.tiny_stream = proc
        self.tiny_started = time.monotonic()
        threading.Thread(target=self._tiny_reader, args=(proc, seq), daemon=True).start()

    def _tiny_reader(self, proc, seq):
        try:
            for raw in proc.stdout:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("{"):
                    continue
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(event, dict):
                    continue
                if event.get("event") not in ("partial", "line"):
                    continue
                text = str(event.get("text") or "").strip()
                if not text:
                    continue
                text = clean_transcript(strip_wake_phrase(text))
                if not text or transcript_fragment(text):
                    continue
                keep = False
                with self.partial_lock:
                    keep = (seq == self.capture_seq
                            and (self.capture is not None or self.busy))
                    if keep:
                        self.partial_text = text
                        self.partial_done_at = time.monotonic()
                if keep and self.capture is not None:
                    self._publish(last_heard=text)
                    self._notice("partial", text, persistent=False)
        except Exception as exc:
            self.log.debug("tinyasr stream read failed: %s", exc)
        finally:
            if self.tiny_stream is proc:
                self.tiny_stream = None
                if time.monotonic() - getattr(self, "tiny_started", 0.0) < 5.0:
                    self.tiny_disabled_until = time.monotonic() + 300.0

    def _tiny_stream_reap(self, proc):
        try:
            proc.stdin.close()
        except Exception:
            pass
        try:
            proc.terminate()
        except Exception:
            pass
        try:
            proc.wait(timeout=1)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
            try:
                proc.wait(timeout=1)
            except Exception:
                pass

    def _tiny_stream_stop(self):
        proc = self.tiny_stream
        self.tiny_stream = None
        if proc is not None:
            threading.Thread(target=self._tiny_stream_reap, args=(proc,), daemon=True).start()

    def _tiny_stream_abandon(self):
        self.tiny_disabled_until = time.monotonic() + 300.0
        self._tiny_stream_stop()

    def _tiny_feed(self, frame):
        if not self.capture_speech:
            return False
        if self.tiny_stream is None:
            self._tiny_stream_start()
        proc = self.tiny_stream
        if proc is None:
            return False
        try:
            ready, _, _ = select.select([], [proc.stdin], [], 0)
            if not ready:
                self.log.debug("tinyasr stream is not reading; falling back")
                self._tiny_stream_abandon()
                return False
            proc.stdin.write(frame)
            return True
        except Exception as exc:
            self.log.debug("tinyasr stream write failed: %s", exc)
            self._tiny_stream_abandon()
            return False

    def _partial_client(self):
        # Its own client: the turn's listen request must not wait behind a
        # rolling read (the manager client serializes requests on one lock).
        if self.partial_client is None:
            self.partial_client = usage.ManagerClient(logger=self.log)
        return self.partial_client

    def _partial_kick(self, pcm, tail=False):
        if self.tiny_stream is not None:
            return
        if not self.capture_speech or len(pcm) < int(RATE * 0.8) * 2:
            return
        with self.partial_lock:
            # Only the newest snapshot is worth sending; a tail read replaces a
            # periodic one that has not started yet.
            self.partial_pending = (bytes(pcm), bool(tail), self.capture_seq)
            if self.partial_inflight:
                return
            self.partial_inflight = True
            job = self.partial_pending
            self.partial_pending = None
        threading.Thread(target=self._partial_work, args=job, daemon=True).start()

    def _partial_work(self, pcm, tail, seq):
        text = ""
        self.log.debug("rolling read (%s, %.1fs)", "tail" if tail else "live",
                       len(pcm) / 2.0 / RATE)
        try:
            answer = self._partial_client().post_bytes(
                "/manager/help/listen?provisional=1", wav_bytes(pcm), timeout=12)
            if answer and answer.get("text"):
                text = clean_transcript(strip_wake_phrase(str(answer.get("text") or "")))
        except Exception as exc:
            self.log.debug("partial read failed: %s", exc)
        finally:
            with self.partial_lock:
                self.partial_inflight = False
        keep = False
        if text and not transcript_fragment(text):
            with self.partial_lock:
                keep = (seq == self.capture_seq
                        and (self.capture is not None or self.busy))
                if keep:
                    self.partial_text = text
                    self.partial_audio_s = len(pcm) / 2.0 / RATE
                    self.partial_done_at = time.monotonic()
        if keep and self.capture is not None:
            # The bubble carries the words while the person is still talking;
            # `partial` is a status line, not the turn's heard card. A read that
            # lands after the turn began is kept for the fallback only, so it
            # never paints over the turn's own heard line.
            self._publish(last_heard=text)
            self._notice("partial", text, persistent=False)
        with self.partial_lock:
            job = self.partial_pending if (self.capture is not None and not self.busy) else None
            self.partial_pending = None
            if job is not None:
                self.partial_inflight = True
        if job is not None:
            threading.Thread(target=self._partial_work, args=job, daemon=True).start()

    def _finish_capture(self):
        if self.claim_state == "pending":
            self.claim_wait_finish = True
            return
        if self.claim_state == "yielded":
            self.capture = None
            self.capture_reason = ""
            return
        pcm = bytes(self.capture or b"")
        if len(pcm) < RATE // 4 or not self.capture_speech:
            self.log.info("capture too short; nothing to send")
            self._cancel_capture("I did not hear anything.")
            return
        self.capture = None
        self.capture_reason = ""
        self._tiny_stream_stop()
        with self.partial_lock:
            self.partial_pending = None
        self._unduck()
        self.log.info("capture finished (%.1f s); sending the question",
                      len(pcm) / 2.0 / RATE)
        self.turn_seq += 1
        seq = self.turn_seq
        self.busy = True
        self._publish()
        threading.Thread(target=self._turn, args=(pcm, seq), daemon=True).start()

    # ---- one turn --------------------------------------------------------

    def _latest_live(self, total_s, wait=0.0, speech_s=None):
        """The newest rolling read that covers the words, waiting for one if asked."""
        if speech_s is None:
            speech_s = total_s
        if wait and self.partial_inflight:
            deadline = time.monotonic() + wait
            while time.monotonic() < deadline:
                with self.partial_lock:
                    if not self.partial_inflight:
                        break
                time.sleep(0.02)
        with self.partial_lock:
            live = self.partial_text
            at = self.partial_done_at
            seconds = self.partial_audio_s
        if (live and at and time.monotonic() - at < 5.0
                and seconds >= speech_s - 0.2):
            return live
        return ""

    def _gate_clip(self, pcm):
        """Ask the house whether this clip's speaker is the owner (only-me)."""
        wav = wav_bytes(pcm)
        answer = self.client.post_bytes("/manager/help/listen?gate_only=1", wav, timeout=60)
        if answer is None:
            self.client.reset_session()
            answer = self.client.post_bytes("/manager/help/listen?gate_only=1", wav, timeout=60)
        return bool(isinstance(answer, dict) and answer.get("allowed"))

    def _prosody_only(self, pcm):
        """The clip's acoustic half, off the turn's critical path."""
        try:
            self._partial_client().post_bytes(
                "/manager/help/listen?prosody=1", wav_bytes(pcm), timeout=60)
        except Exception as exc:
            self.log.debug("prosody read failed: %s", exc)

    def _turn_stale(self, seq):
        return seq is not None and seq != self.turn_seq

    def _interrupt_turn(self):
        """Invalidate the turn in flight and stop its reply from playing."""
        with self._lock:
            self.turn_seq += 1
            cancel, self.speak_cancel = self.speak_cancel, None
            if cancel is not None:
                cancel.set()
            self.busy = False
            self.speaking = False
            self.follow_until = 0.0
            self.speech_run = 0
        if cancel is not None:
            self.log.info("new wake word: interrupted the turn in progress")

    def _speech_allowed(self, kind):
        return speech_kind_allowed(getattr(self, "speech_kinds", None), kind)

    def _mute_client(self):
        if self.mute_client is None:
            self.mute_client = usage.ManagerClient(logger=self.log)
        return self.mute_client

    def _request_speech_mute(self):
        """Ask the manager to stop the reply speaking now (server or page)."""
        def work():
            try:
                self._mute_client().post_form("/manager/say/mute", {}, timeout=5)
            except Exception as exc:
                self.log.debug("mute request failed: %s", exc)
        threading.Thread(target=work, daemon=True).start()

    def _poll_mute_signal(self):
        token = read_mute_token()
        if not token or token == self.mute_token:
            return
        self.mute_token = token
        self._mute_speech()

    def _mute_speech(self):
        """Stop the reply playing now without cancelling the turn itself."""
        with self._lock:
            cancel, self.speak_cancel = self.speak_cancel, None
            was = self.speaking
            if cancel is not None:
                cancel.set()
            self.speaking = False
        if cancel is not None or was:
            self.log.info("reply muted")
            self._publish()

    def _turn(self, pcm, seq=None):
        if seq is None:
            seq = self.turn_seq
        turn_started = time.monotonic()
        try:
            total_s = len(pcm) / 2.0 / RATE
            # The silence that ended the clip is not speech; a read that
            # reaches the last word is complete even if it stopped there.
            speech_s = max(0.0, total_s - max(0.0, self.capture_silence))
            # The pause read is whisper on the whole utterance. If it landed,
            # it *is* the turn: the brain starts at the endpoint instead of
            # waiting for a second full decode of the same audio.
            text = self._latest_live(total_s, wait=0.9, speech_s=speech_s)
            if text:
                self.log.info("turn: listen %.0fms (pause read)",
                              (time.monotonic() - turn_started) * 1000)
                threading.Thread(target=self._prosody_only, args=(pcm,), daemon=True).start()
            else:
                wav = wav_bytes(pcm)
                answer = self.client.post_bytes("/manager/help/listen", wav, timeout=90)
                if answer is None:
                    # The manager restarted while the listener kept running, so the
                    # cached session cookie now answers with the gate page instead
                    # of JSON. Re-mint it from the stored ticket once, as _ask does,
                    # rather than drop the turn and leave "hey jawn" mute.
                    self.client.reset_session()
                    answer = self.client.post_bytes("/manager/help/listen", wav, timeout=90)
                if not answer or not answer.get("text"):
                    # The rolling read is the same engine on nearly the same clip:
                    # a failed final read must not throw the person's sentence away.
                    text = self._latest_live(total_s, wait=1.2, speech_s=speech_s)
                    if text:
                        self.log.info("listen failed; using the rolling read: %s", text)
                    else:
                        error = (answer or {}).get("error") or "no transcript"
                        self.log.info("listen: %s", error)
                        if not self._turn_stale(seq):
                            said = str(error)
                            if said == "no transcript" or not said:
                                said = "I could not make out any words."
                            self._fail(said)
                        return
                else:
                    final_text = clean_transcript(strip_wake_phrase(
                        str(answer.get("text") or "")))
                    if final_text and not transcript_fragment(final_text):
                        text = final_text
                    else:
                        # Only a weak final read waits for the pause read: this is
                        # the "Q" case, and the wait keeps a sentence already shown.
                        text = better_transcript(
                            final_text,
                            self._latest_live(total_s, wait=1.2, speech_s=speech_s))
                        if text and text != final_text:
                            self.log.info("the final read was a fragment; keeping the rolling read")
                self.log.info("turn: listen %.0fms", (time.monotonic() - turn_started) * 1000)
            if self._turn_stale(seq):
                self.log.info("turn superseded while listening")
                return
            if not text:
                # The phrase is the door, not the question. Keep the mic open
                # for the command rather than making the person say it again.
                self.conversation_active = True
                self.last_turn = time.monotonic()
                self.log.info("heard only the wake phrase; listening for the command")
                return
            if transcript_fragment(text):
                self.log.info("ignored a fragment: %s", text)
                return
            if self.settings.get("only_me") and not self._gate_clip(pcm):
                self.log.info("only-me gate refused this voice")
                return
            self.log.info("heard: %s", text)
            self._notice("heard", "Heard: " + text, persistent=False)
            self._publish(last_heard=text, error="")
            if is_bye(text):
                self.conversation_active = False
                self.follow_until = 0.0
                self._say("Okay.", seq)
                return
            if is_new_topic(text):
                self.conversation = "voice-" + uuid.uuid4().hex[:8]
                self.conversation_active = True
                self.last_turn = time.monotonic()
                self.log.info("new voice conversation %s", self.conversation)
                return
            self.conversation_active = True
            self.last_turn = time.monotonic()
            ask_at = time.monotonic()
            result = self._ask(text)
            self.log.info("turn: brain %.0fms", (time.monotonic() - ask_at) * 1000)
            if isinstance(result, dict) and result.get("yielded"):
                return
            if self._turn_stale(seq):
                self.log.info("turn superseded while the Guide was thinking")
                return
            if isinstance(result, dict):
                reply = str(result.get("text") or "")
                kind = str(result.get("kind") or "answer")
            else:
                reply = str(result or "")
                kind = "answer"
            if reply:
                allow = self._speech_allowed(kind)
                self.last_reply = reply
                # Tell the widget (and the Sound app) the moment the answer
                # starts playing, so the floating face's mouth moves with it.
                if self.settings.get("speak") and allow:
                    with self._lock:
                        if not self._turn_stale(seq):
                            self.speaking = True
                if kind == "error":
                    self._publish(last_reply=reply, error=reply)
                    self._notice("error", reply, persistent=False)
                else:
                    self._publish(last_reply=reply)
                    self._notice("reply", reply, persistent=False)
                if allow:
                    self._say(reply, seq)
                else:
                    self.log.info("reply not spoken (response type %s is off)", kind)
            else:
                self.log.info("the Guide had no spoken answer")
        finally:
            if not self._turn_stale(seq):
                with self._lock:
                    self.busy = False
                    if (self.settings.get("follow_up") and self.conversation_active
                            and not self.stop_event.is_set()
                            and not media_playing()):
                        seconds = max(2, int(self.settings.get("follow_up_seconds") or 8))
                        self.follow_until = time.monotonic() + seconds
                        self.follow_not_before = time.monotonic() + 0.8
                        self.speech_run = 0
                        self._notice("listening", "Listening for your follow-up.",
                                     persistent=True)
                    elif self.settings.get("enabled"):
                        self._notice("listening", 'Listening for "%s".' % MODES.get(
                            self.settings.get("mode"), "the wake word"),
                            persistent=True)
                    self._publish()

    def _help_model(self):
        now = time.monotonic()
        if self.model and now - self.model_at < 60:
            return self.model
        html = self.client.get_text("/manager/help", timeout=30)
        self.model = parse_help_model(html)
        self.model_at = now
        return self.model

    def _ask(self, text):
        # A pause/stop while a show or song is playing is the player's
        # transport, not a search: "pause Star Trek" must not play 92 matches.
        fast = self._transport_intent(text)
        if fast is not None:
            return {"text": fast, "kind": "action"}
        # The spoken Guide's brain is the same one the watch and the Pen page
        # use: it can act (play, pause, make an appointment) and ask its own
        # confirmation, with the answer returned here instead of played on a
        # device. The Help window's act loop is the fallback for a question the
        # spoken brain does not claim.
        brain = self.client.post_form("/manager/sound/wake/ask",
                                      {"text": text,
                                       "device": desktop_device_id(),
                                       "group": ""}, timeout=180)
        if brain is None:
            # The manager may have restarted while the listener kept running.
            self.client.reset_session()
            brain = self.client.post_form("/manager/sound/wake/ask",
                                          {"text": text,
                                           "device": desktop_device_id(),
                                           "group": ""}, timeout=180)
        if brain:
            if brain.get("yielded"):
                self.log.info("turn yielded to another listener (%s)",
                              brain.get("holder") or "")
                return {"text": "", "kind": "answer", "yielded": True}
            kinds = brain.get("kinds")
            if isinstance(kinds, dict):
                self.speech_kinds = speech_kinds_normalize(kinds)
            said = str(brain.get("said") or "").strip()
            kind = str(brain.get("kind") or "answer")
            if said:
                self.log.info("brain action: %s (%s)",
                              brain.get("action") or "say", kind)
                return {"text": said, "kind": kind}
            if brain.get("handled"):
                return {"text": "Done.", "kind": "action"}
        return self._ask_help(text)

    def _transport_intent(self, text):
        # Pause is the one command the media tools kept turning into a search
        # ("pause Star Trek" played 92 matches). It is the player's transport
        # regardless of how the film was started; "stop" stays with the Guide
        # because it can also mean an app.
        match = re.match(r"^pause\b", str(text or "").strip(), re.I)
        if not match:
            return None
        answer = self.client.post_form("/manager/music/transport",
                                       {"action": "pause"}, timeout=30)
        if isinstance(answer, dict) and answer.get("ok"):
            return "Paused."
        return None

    def _ask_help(self, text):
        # A question the spoken brain did not claim is a plain Guide answer, not
        # an action. The acting loop cannot run here (there is no window to
        # execute its actions), and asking it would leave a guide_turn open with
        # no result and no outcome; /manager/help/ask records the answer and
        # closes the turn.
        model = self._help_model()
        if not model:
            return "Choose a model in the Guide window first."
        form = {
            "question": text,
            "context": "{}",
            "topic": "",
            "conversation": "thejawn_bubble",
            "model": model,
        }
        answer = self.client.post_form("/manager/help/ask", form, timeout=120)
        if not answer:
            self.log.warning("the Guide did not answer (manager unreachable?)")
            return {"text": "", "kind": "answer"}
        if answer.get("error"):
            return {"text": str(answer.get("error")), "kind": "error"}
        return {"text": str(answer.get("answer") or "").strip(), "kind": "answer"}

    def _say(self, text, seq=None):
        if not text or not self.settings.get("speak"):
            return
        if self._turn_stale(seq):
            return
        cancel = threading.Event()
        with self._lock:
            if self._turn_stale(seq):
                return
            self.speak_cancel = cancel
            if not self.speaking:
                self.speaking = True
                self._publish()
        try:
            Speaker(self.settings, self.log).speak(text, cancel=cancel)
        finally:
            with self._lock:
                if self.speak_cancel is cancel:
                    self.speak_cancel = None
                if not self._turn_stale(seq):
                    self.speaking = False
                    self._publish()

    def _notice(self, kind, text, persistent=False, title="Jawn"):
        """A listening/answer card over the desk and a system notification."""
        if not self.settings.get("notify") and kind not in ("wake", "error"):
            return
        body = re.sub(r"\s+", " ", str(text or "")).strip()
        if not body:
            return
        threading.Thread(target=self._notice_once,
                         args=(kind, title, body, persistent),
                         daemon=True).start()

    def _notice_once(self, kind, title, body, persistent):
        if len(body) > 240:
            body = body[:237] + "..."
        # The floating Jawn is the indicator now; no OS notification card.
        try:
            self.client.post_form("/manager/sound/wake/notice",
                                  {"title": title, "text": body, "kind": kind},
                                  timeout=5)
        except Exception:
            pass

    def _duck(self):
        if not self.settings.get("duck") or self.ducker is not None:
            return
        self.ducker = Ducker(self.log, self.settings.get("duck_percent", 10))
        self.ducker.duck()
        self.duck_started = time.monotonic()

    def _unduck(self):
        ducker, self.ducker = self.ducker, None
        self.duck_started = 0.0
        if ducker is not None:
            ducker.restore()


# --------------------------------------------------------------------------
# entry points used by the CLI
# --------------------------------------------------------------------------

def status():
    settings = load_settings()
    pid = read_pid()
    state = read_state()
    helper = helper_path()
    return {
        "enabled": bool(settings.get("enabled")),
        "running": pid is not None,
        "pid": pid,
        "mode": settings.get("mode"),
        "mode_label": MODES.get(settings.get("mode"), settings.get("mode")),
        "input": settings.get("input") or "(default)",
        "helper": helper,
        "helper_ready": os.access(helper, os.X_OK),
        "mic_tool": (capture_command(settings.get("input") or "") or [None])[0],
        "player": (play_command() or [None])[0],
        "settings": settings_path(),
        "log": log_path(),
        "state": state,
        "listening": bool(state.get("listening")),
        "last_heard": state.get("last_heard") or "",
        "last_reply": state.get("last_reply") or "",
        "engine": state.get("engine") or {},
    }


def read_pid():
    try:
        with open(pid_path(), "r", encoding="utf-8") as fh:
            pid = int(fh.read().strip())
    except (OSError, ValueError):
        return None
    try:
        os.kill(pid, 0)
    except OSError as exc:
        if exc.errno == errno.EPERM:
            return pid
        return None
    # A stale pid file must not make `voice disable` signal whatever reused the
    # number. The daemon's own command line names it.
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as fh:
            cmdline = fh.read()
        if b"jawnos-voice" not in cmdline and b"jawnos_desktop.voice" not in cmdline:
            return None
    except OSError:
        pass
    return pid


def write_pid():
    os.makedirs(os.path.dirname(pid_path()), exist_ok=True)
    with open(pid_path(), "w", encoding="utf-8") as fh:
        fh.write(str(os.getpid()) + "\n")
    os.chmod(pid_path(), 0o600)


def clear_pid():
    try:
        os.unlink(pid_path())
    except OSError:
        pass


def build_helper(force=False):
    """Build the native gate from the watch's model and front-end."""
    out = helper_path()
    if os.access(out, os.X_OK) and not force:
        return out
    script = os.path.join(os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))), "wakeword", "build.sh")
    if not os.path.isfile(script):
        raise VoiceError("wakeword/build.sh is missing from the desktop tree")
    env = dict(os.environ)
    try:
        jawn_dir = str(core.load_settings().get("jawn_dir") or "")
        if jawn_dir:
            env.setdefault("JAWNOS_DIR", jawn_dir)
    except Exception:
        pass
    done = subprocess.run([script, "--out", out], env=env)
    if done.returncode != 0 or not os.access(out, os.X_OK):
        raise VoiceError("the wake-word gate did not build")
    return out


def test_capture(seconds=4):
    """Read the mic for a few seconds and report the gate's highest score."""
    settings = load_settings()
    helper = helper_path()
    if not os.access(helper, os.X_OK):
        raise VoiceError("the wake-word helper is not built; run `jawnosctl voice build`")
    engine = engine_summary(audio_engine_status())
    device = resolve_input(settings, engine)
    candidates = capture_commands(device)
    if not candidates:
        raise VoiceError("no microphone tool found")
    gate = WakeGate(helper, settings.get("mode", "hey_jawn"),
                    settings.get("cutoff"), logging.getLogger("jawnos.voice"))
    mic = None
    for cmd in candidates:
        probe = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, bufsize=0)
        try:
            ready, _, _ = select.select([probe.stdout], [], [], 1.5)
        except (OSError, ValueError):
            ready = []
        if ready:
            time.sleep(0.02)
        if ready and probe.poll() is None:
            mic = probe
            break
        try:
            probe.terminate()
            probe.wait(timeout=2)
        except (OSError, subprocess.SubprocessError):
            probe.kill()
    if mic is None:
        raise VoiceError("no microphone produced audio")
    try:
        gate.start()
        peak = 0
        fired = 0
        deadline = time.monotonic() + max(1, seconds)
        buf = b""
        while time.monotonic() < deadline:
            ready, _, _ = select.select([mic.stdout], [], [], 0.5)
            if not ready:
                continue
            chunk = os.read(mic.stdout.fileno(), FRAME_BYTES)
            if not chunk:
                break
            buf += chunk
            while len(buf) >= FRAME_BYTES:
                frame, buf = buf[:FRAME_BYTES], buf[FRAME_BYTES:]
                gate.feed(frame)
                peak = max(peak, gate.prob)
                fired += len(gate.events)
                gate.events.clear()
        return {"peak": peak, "fired": fired, "seconds": seconds}
    finally:
        gate.stop()
        try:
            mic.terminate()
            mic.wait(timeout=2)
        except (OSError, subprocess.SubprocessError):
            mic.kill()


def main(argv=None):
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S")
    log = logging.getLogger("jawnos.voice")
    os.makedirs(core_paths.state_dir(), exist_ok=True)
    core.cap_log(log_path())
    fh = logging.FileHandler(log_path(), encoding="utf-8")
    fh.setFormatter(logging.Formatter(
        "%(asctime)s %(levelname)s %(message)s", "%Y-%m-%d %H:%M:%S"))
    log.addHandler(fh)

    # One daemon: the lock is held for the process's life.
    lock = None
    try:
        import fcntl
    except ImportError:
        if read_pid() and read_pid() != os.getpid():
            log.info("voice daemon is already running (pid %s)", read_pid())
            return 0
    else:
        lock = open(lock_path(), "w")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            log.info("voice daemon is already running (pid %s)", read_pid())
            lock.close()
            return 0

    write_pid()
    try:
        Daemon(log).run()
    finally:
        clear_pid()
        if lock:
            lock.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
